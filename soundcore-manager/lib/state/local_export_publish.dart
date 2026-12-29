import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../ble/realtime_stream.dart' show quarantinedExportFileName;
import 'export_catalog.dart';
import 'export_provenance.dart';
import 'local_file_fingerprint.dart';

/// What a publish did to the target path.
enum LocalExportPublishAction {
  created,
  replacedIdentical,
  repairedFragment,
  preservedThenCreated,
}

/// Why a publish was refused. Every failure leaves the old target untouched.
enum LocalExportPublishFailure {
  verifyFailed,
  targetUnsafe,
  targetChanged,
  preserveFailed,
  renameFailed,
}

class LocalExportPublishException implements Exception {
  const LocalExportPublishException(this.kind, this.message, [this.cause]);

  final LocalExportPublishFailure kind;
  final String message;
  final Object? cause;

  @override
  String toString() => 'LocalExportPublishException(${kind.name}): $message';
}

/// The caller's guard failed at the commit point. The old target and the
/// staged file are both untouched.
class LocalExportPublishCancelled implements Exception {
  const LocalExportPublishCancelled();

  @override
  String toString() => 'LocalExportPublishCancelled';
}

/// Describes one committed publish to a synchronous listener.
class ExportPublishEvent {
  const ExportPublishEvent({
    required this.targetPath,
    required this.fileId,
    required this.identity,
    required this.action,
    required this.record,
    required this.oldTargetPath,
    required this.preservedTargetPath,
    required this.oldWavPath,
    required this.preservedWavPath,
    required this.oldRecord,
    required this.oldTargetMoved,
  });

  final String targetPath;
  final int fileId;
  final int identity;
  final LocalExportPublishAction action;
  final ExportProvenanceRecord record;

  /// The previous target, non-null exactly when [oldTargetMoved] is true.
  final String? oldTargetPath;
  final String? preservedTargetPath;

  /// The companion `<id>.wav` and its preserved path, when it was moved.
  final String? oldWavPath;
  final String? preservedWavPath;

  /// The target's record before the publish, when it still matched the bytes.
  final ExportProvenanceRecord? oldRecord;
  final bool oldTargetMoved;
}

typedef ExportPublishHook = void Function(ExportPublishEvent event);

class LocalExportPublishResult {
  const LocalExportPublishResult({
    required this.path,
    required this.record,
    required this.action,
    required this.preservedPath,
    required this.preservedWavPath,
  });

  final String path;
  final ExportProvenanceRecord record;
  final LocalExportPublishAction action;
  final String? preservedPath;
  final String? preservedWavPath;
}

/// One shared atomic publish entry for verified offline exports.
///
/// A fully written staged file is verified, the target is classified against
/// the recorded provenance, and the decision plus the rename plus the record
/// happen in a single synchronous commit turn after [stillValid] is checked.
/// Different-content old bytes are never overwritten: they are moved into
/// `<target dir>/.quarantine/` first (and rolled back if the publish fails).
class LocalExportPublisher {
  LocalExportPublisher({
    required this.index,
    this.onPublished,
    @visibleForTesting this.beforeCommitSeam,
    this.resolveDeviceId,
  });

  static const int _compareChunkBytes = 64 * 1024;

  final ExportProvenanceIndex index;
  final ExportPublishHook? onPublished;
  final void Function()? beforeCommitSeam;

  /// Resolves a captured [publish] owner key to its canonical recorder key at
  /// publish time. A transport captures its owner when it starts; a
  /// same-raw-id MAC learn can move that key to `mac:<M>` before the commit.
  final String? Function(String? deviceId)? resolveDeviceId;

  Future<LocalExportPublishResult> publish({
    required String stagedPath,
    required String targetPath,
    required int expectedBytes,
    required ExportOrigin origin,
    required String? deviceId,
    required bool Function() stillValid,
    int? liveToken,
  }) async {
    // (1) Programmer errors are rejected before any I/O or mutation.
    if (expectedBytes <= 0) {
      throw ArgumentError.value(
        expectedBytes,
        'expectedBytes',
        'must be positive',
      );
    }
    final resolve = resolveDeviceId;
    String? resolveOwner(String? key) => resolve == null ? key : resolve(key);
    final normalizedStaged = p.normalize(p.absolute(stagedPath));
    final normalizedTarget = p.normalize(p.absolute(targetPath));
    if (normalizedStaged == normalizedTarget) {
      throw ArgumentError.value(
        stagedPath,
        'stagedPath',
        'must differ from targetPath',
      );
    }
    final fileId = ExportCatalog.fileIdFromPath(normalizedTarget);
    if (fileId == null) {
      throw ArgumentError.value(
        targetPath,
        'targetPath',
        'must name a file id',
      );
    }

    // (2) Async pre-verification: the staged file must be a complete regular
    // file of the expected length and the target a regular entry or absent.
    if (FileSystemEntity.typeSync(normalizedStaged, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const LocalExportPublishException(
        LocalExportPublishFailure.verifyFailed,
        'staged file is not a regular file',
      );
    }
    final stagedFp = LocalFileFingerprint.capture(
      normalizedStaged,
      expectedLength: expectedBytes,
    );
    if (stagedFp == null) {
      throw const LocalExportPublishException(
        LocalExportPublishFailure.verifyFailed,
        'staged file could not be verified',
      );
    }

    final snapshotType =
        FileSystemEntity.typeSync(normalizedTarget, followLinks: false);
    _TargetSnapshot snapshot;
    if (snapshotType == FileSystemEntityType.notFound) {
      snapshot = const _TargetSnapshot.absent();
    } else if (snapshotType == FileSystemEntityType.file) {
      FileStat stat;
      try {
        stat = FileStat.statSync(normalizedTarget);
      } catch (error) {
        throw LocalExportPublishException(
          LocalExportPublishFailure.targetUnsafe,
          'target stat failed',
          error,
        );
      }
      if (stat.type != FileSystemEntityType.file) {
        throw const LocalExportPublishException(
          LocalExportPublishFailure.targetUnsafe,
          'target is not a regular file',
        );
      }
      snapshot = _TargetSnapshot.regular(
        length: stat.size,
        modifiedUs: stat.modified.microsecondsSinceEpoch,
        changedUs: stat.changed.microsecondsSinceEpoch,
      );
    } else {
      throw const LocalExportPublishException(
        LocalExportPublishFailure.targetUnsafe,
        'target is not a regular file',
      );
    }

    // (3) Async decision; nothing is mutated yet.
    ExportProvenanceRecord? oldRec;
    if (snapshot.present) {
      final candidate = index.recordFor(normalizedTarget);
      if (candidate != null &&
          candidate.role == ExportFileRole.opus &&
          candidate.bytes == snapshot.length) {
        var matches = candidate.modifiedUs == snapshot.modifiedUs;
        if (!matches) {
          final fp = LocalFileFingerprint.capture(
            normalizedTarget,
            expectedLength: snapshot.length,
          );
          matches = fp != null && fp.sampleDigest == candidate.sampleDigest;
        }
        if (matches) oldRec = candidate;
      }
    }

    // Resolve the captured owner key at the moment of the classification: a
    // same-raw-id MAC learn can move that key to `mac:<M>` while a transfer is
    // in flight. The stored record's owner goes through the same resolver so
    // its own record still compares equal while another recorder's does not.
    final owner = resolveOwner(deviceId);
    final LocalExportPublishAction action;
    if (!snapshot.present) {
      action = LocalExportPublishAction.created;
    } else {
      var identical = false;
      var prefix = false;
      if (snapshot.length == expectedBytes) {
        identical = await _sameContent(
          normalizedStaged,
          normalizedTarget,
          expectedBytes,
        );
      } else if (oldRec != null &&
          resolveOwner(oldRec.deviceId) == owner &&
          snapshot.length < expectedBytes) {
        prefix = await _prefixMatches(
          prefixPath: normalizedTarget,
          fullPath: normalizedStaged,
          prefixLength: snapshot.length,
        );
      }
      if (identical) {
        action = LocalExportPublishAction.replacedIdentical;
      } else if (prefix) {
        action = LocalExportPublishAction.repairedFragment;
      } else {
        action = LocalExportPublishAction.preservedThenCreated;
      }
    }

    // (4) Synchronous commit. Nothing below may await: the guard, the target
    // recheck, the optional preservation, the rename and the record form one
    // atomic turn, so a late cancellation can never change a byte of the old
    // target.
    beforeCommitSeam?.call();
    if (!stillValid()) {
      throw const LocalExportPublishCancelled();
    }

    final currentType =
        FileSystemEntity.typeSync(normalizedTarget, followLinks: false);
    if (snapshot.present) {
      if (currentType == FileSystemEntityType.notFound) {
        throw const LocalExportPublishException(
          LocalExportPublishFailure.targetChanged,
          'target disappeared before commit',
        );
      }
      if (currentType != FileSystemEntityType.file) {
        throw const LocalExportPublishException(
          LocalExportPublishFailure.targetUnsafe,
          'target became a non-regular entry',
        );
      }
      FileStat stat;
      try {
        stat = FileStat.statSync(normalizedTarget);
      } catch (error) {
        throw LocalExportPublishException(
          LocalExportPublishFailure.targetChanged,
          'target stat failed before commit',
          error,
        );
      }
      if (stat.type != FileSystemEntityType.file ||
          stat.size != snapshot.length ||
          stat.modified.microsecondsSinceEpoch != snapshot.modifiedUs ||
          stat.changed.microsecondsSinceEpoch != snapshot.changedUs) {
        throw const LocalExportPublishException(
          LocalExportPublishFailure.targetChanged,
          'target changed before commit',
        );
      }
    } else if (currentType != FileSystemEntityType.notFound) {
      if (currentType == FileSystemEntityType.file) {
        throw const LocalExportPublishException(
          LocalExportPublishFailure.targetChanged,
          'target appeared before commit',
        );
      }
      throw const LocalExportPublishException(
        LocalExportPublishFailure.targetUnsafe,
        'a non-regular entry appeared at the target',
      );
    }

    final directory = p.dirname(normalizedTarget);
    final quarantineDir = p.join(directory, '.quarantine');
    final wavPath = p.join(directory, '$fileId.wav');

    String? preservedTarget;
    String? preservedWav;
    String? movedWavPath;
    var createdQuarantineDir = false;
    final movedPairs = <({String original, String preserved})>[];

    void rollbackPreserved() {
      for (final pair in movedPairs.reversed) {
        try {
          File(pair.preserved).renameSync(pair.original);
        } catch (_) {
          // Best effort: the old bytes stay where they are rather than vanish.
        }
      }
      if (createdQuarantineDir) {
        try {
          final dir = Directory(quarantineDir);
          if (dir.existsSync() && dir.listSync().isEmpty) dir.deleteSync();
        } catch (_) {
          // Never remove a directory that is not provably empty and ours.
        }
      }
    }

    String freeQuarantinePath(String sourcePath, int startMicros) {
      final base = p.basename(sourcePath);
      var micros = startMicros;
      while (true) {
        final candidate = p.join(
          quarantineDir,
          quarantinedExportFileName(base, null, micros),
        );
        if (FileSystemEntity.typeSync(candidate, followLinks: false) ==
            FileSystemEntityType.notFound) {
          return candidate;
        }
        micros++;
      }
    }

    void ensureQuarantineDir() {
      final type = FileSystemEntity.typeSync(quarantineDir, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        Directory(quarantineDir).createSync(recursive: true);
        createdQuarantineDir = true;
      } else if (type != FileSystemEntityType.directory) {
        throw const LocalExportPublishException(
          LocalExportPublishFailure.preserveFailed,
          'quarantine directory is blocked',
        );
      }
    }

    void moveCompanionWav(int micros) {
      final wavType = FileSystemEntity.typeSync(wavPath, followLinks: false);
      if (wavType == FileSystemEntityType.notFound) return;
      movedWavPath = wavPath;
      if (wavType != FileSystemEntityType.file) {
        throw const LocalExportPublishException(
          LocalExportPublishFailure.preserveFailed,
          'companion wav is not a regular file',
        );
      }
      final preserved = freeQuarantinePath(wavPath, micros);
      File(wavPath).renameSync(preserved);
      preservedWav = preserved;
      movedPairs.add((original: wavPath, preserved: preserved));
    }

    final preserveTarget =
        action == LocalExportPublishAction.preservedThenCreated;
    final checkCompanionWav =
        preserveTarget || action == LocalExportPublishAction.created;
    if (preserveTarget || checkCompanionWav) {
      try {
        final hasWav = checkCompanionWav &&
            FileSystemEntity.typeSync(wavPath, followLinks: false) !=
                FileSystemEntityType.notFound;
        if (preserveTarget || hasWav) {
          ensureQuarantineDir();
          final micros = DateTime.now().microsecondsSinceEpoch;
          if (preserveTarget) {
            final preserved = freeQuarantinePath(normalizedTarget, micros);
            File(normalizedTarget).renameSync(preserved);
            preservedTarget = preserved;
            movedPairs.add((original: normalizedTarget, preserved: preserved));
          }
          // The canonical WAV of a previous recording of this id belongs with
          // the bytes it was converted from.
          if (checkCompanionWav) moveCompanionWav(micros);
        }
      } on LocalExportPublishException {
        rollbackPreserved();
        rethrow;
      } catch (error) {
        rollbackPreserved();
        throw LocalExportPublishException(
          LocalExportPublishFailure.preserveFailed,
          'preserving the previous export failed',
          error,
        );
      }
    }

    try {
      File(normalizedStaged).renameSync(normalizedTarget);
    } catch (error) {
      rollbackPreserved();
      throw LocalExportPublishException(
        LocalExportPublishFailure.renameFailed,
        'publishing the staged file failed',
        error,
      );
    }

    // The target rename is the commit point: from here nothing is rolled back.
    final movedWav = movedWavPath;
    if (preserveTarget) {
      index.forget(normalizedTarget);
      index.forget(wavPath);
    } else if (movedWav != null) {
      index.forget(movedWav);
    }

    // Re-resolve the owner at the commit turn: the raw-id-to-MAC mapping may
    // have learned the recorder's MAC while the files were compared above.
    // The identity decision and the committed record use this owner.
    final commitOwner = resolveOwner(deviceId);
    var identity = 0;
    var sourceVersion = 1;
    switch (action) {
      case LocalExportPublishAction.created:
        identity = index.allocateIdentity();
      case LocalExportPublishAction.replacedIdentical:
        if (oldRec != null && resolveOwner(oldRec.deviceId) == commitOwner) {
          identity = oldRec.identity;
          sourceVersion = oldRec.sourceVersion;
        } else {
          identity = index.allocateIdentity();
        }
      case LocalExportPublishAction.repairedFragment:
        if (oldRec != null &&
            resolveOwner(oldRec.deviceId) == commitOwner &&
            oldRec.identity >= 1) {
          identity = oldRec.identity;
          sourceVersion = oldRec.sourceVersion + 1;
        } else {
          identity = index.allocateIdentity();
        }
      case LocalExportPublishAction.preservedThenCreated:
        identity = index.allocateIdentity();
    }

    var modifiedUs = 0;
    var changedUs = 0;
    try {
      final stat = FileStat.statSync(normalizedTarget);
      if (stat.type == FileSystemEntityType.file) {
        modifiedUs = stat.modified.microsecondsSinceEpoch;
        changedUs = stat.changed.microsecondsSinceEpoch;
      }
    } catch (_) {
      // An unreadable stat leaves the record uncheckpointed; ownership then
      // falls back to the content digest.
    }

    final record = index.recordVerified(
      path: normalizedTarget,
      role: ExportFileRole.opus,
      origin: origin,
      identity: identity,
      sourceVersion: sourceVersion,
      sourceBytes: expectedBytes,
      deviceId: commitOwner,
      bytes: expectedBytes,
      modifiedUs: modifiedUs,
      changedUs: changedUs,
      sampleDigest: stagedFp.sampleDigest,
      liveToken: liveToken,
    );

    final event = ExportPublishEvent(
      targetPath: normalizedTarget,
      fileId: fileId,
      identity: identity,
      action: action,
      record: record,
      oldTargetPath: preservedTarget == null ? null : normalizedTarget,
      preservedTargetPath: preservedTarget,
      oldWavPath: movedWavPath,
      preservedWavPath: preservedWav,
      oldRecord: oldRec,
      oldTargetMoved: preservedTarget != null,
    );
    final hook = onPublished;
    if (hook != null) {
      try {
        hook(event);
      } catch (_) {
        // A committed publish never fails because of a listener.
        debugPrint('[ExportPublish] publish hook failed');
      }
    }

    return LocalExportPublishResult(
      path: normalizedTarget,
      record: record,
      action: action,
      preservedPath: preservedTarget,
      preservedWavPath: preservedWav,
    );
  }

  /// Whether [first] and [second] hold the same [length] bytes. Any read
  /// failure answers `false`: suspect bytes are preserved, never overwritten.
  static Future<bool> _sameContent(
    String first,
    String second,
    int length,
  ) async {
    RandomAccessFile? a;
    RandomAccessFile? b;
    try {
      a = await File(first).open();
      b = await File(second).open();
      if (await a.length() != length || await b.length() != length) {
        return false;
      }
      var remaining = length;
      while (remaining > 0) {
        final want =
            remaining < _compareChunkBytes ? remaining : _compareChunkBytes;
        final left = await a.read(want);
        final right = await b.read(want);
        if (left.length != want || right.length != want) return false;
        for (var i = 0; i < want; i++) {
          if (left[i] != right[i]) return false;
        }
        remaining -= want;
      }
      return true;
    } catch (_) {
      return false;
    } finally {
      try {
        await a?.close();
      } catch (_) {}
      try {
        await b?.close();
      } catch (_) {}
    }
  }

  /// Whether the file at [prefixPath] is exactly the first [prefixLength]
  /// bytes of the file at [fullPath].
  static Future<bool> _prefixMatches({
    required String prefixPath,
    required String fullPath,
    required int prefixLength,
  }) async {
    RandomAccessFile? prefix;
    RandomAccessFile? full;
    try {
      prefix = await File(prefixPath).open();
      full = await File(fullPath).open();
      if (await prefix.length() != prefixLength ||
          await full.length() < prefixLength) {
        return false;
      }
      var remaining = prefixLength;
      while (remaining > 0) {
        final want =
            remaining < _compareChunkBytes ? remaining : _compareChunkBytes;
        final left = await prefix.read(want);
        final right = await full.read(want);
        if (left.length != want || right.length != want) return false;
        for (var i = 0; i < want; i++) {
          if (left[i] != right[i]) return false;
        }
        remaining -= want;
      }
      return true;
    } catch (_) {
      return false;
    } finally {
      try {
        await prefix?.close();
      } catch (_) {}
      try {
        await full?.close();
      } catch (_) {}
    }
  }
}

class _TargetSnapshot {
  const _TargetSnapshot.absent()
      : present = false,
        length = 0,
        modifiedUs = 0,
        changedUs = 0;

  const _TargetSnapshot.regular({
    required this.length,
    required this.modifiedUs,
    required this.changedUs,
  }) : present = true;

  final bool present;
  final int length;
  final int modifiedUs;
  final int changedUs;
}
