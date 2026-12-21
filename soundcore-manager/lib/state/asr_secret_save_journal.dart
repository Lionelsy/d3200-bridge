import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../platform/app_paths.dart';
import '../platform/asr_profile.dart';

/// One durable record of an in-flight ASR secret save.
///
/// The record names the operation and the backend ref it targets, never the
/// key itself. A missing marker means "nothing in flight"; a corrupt or
/// unreadable marker is surfaced as a record with `targetRef: null`, so
/// callers fail closed instead of guessing which backend to clear.
@immutable
class AsrSecretSaveRecord {
  const AsrSecretSaveRecord({
    required this.op,
    this.targetRef,
    this.version = 1,
    this.profileId,
  });

  static const String opWrite = 'write';
  static const String opClear = 'clear';
  static const String opDelete = 'delete';
  static const int legacyVersion = 1;
  static const int profilesVersion = 2;

  /// `write`, `clear` or `delete` (v2 only).
  final String op;

  /// Backend ref the operation targets (`keychain`, `file0600`, `memory`,
  /// or a profile-scoped `keychain:<id>` / `file0600:<id>` reference). Null
  /// when the record is corrupt/unreadable or the operation had no ref.
  final String? targetRef;

  /// Marker format version: 1 for legacy settings, 2 for profile operations.
  final int version;

  /// Profile id for v2 records (`p_...`), null for v1 legacy records.
  final String? profileId;

  bool get isWrite => op == opWrite;
  bool get isClear => op == opClear;
  bool get isDelete => op == opDelete;
  bool get isV2 => version == profilesVersion;

  Map<String, Object?> toJson() {
    if (version == profilesVersion) {
      return <String, Object?>{
        'version': 2,
        'op': op,
        'profileId': profileId,
        'targetRef': targetRef,
      };
    }
    return <String, Object?>{
      'version': 1,
      'op': op,
      'targetRef': targetRef,
    };
  }

  @override
  bool operator ==(Object other) =>
      other is AsrSecretSaveRecord &&
      other.op == op &&
      other.targetRef == targetRef &&
      other.version == version &&
      other.profileId == profileId;

  @override
  int get hashCode => Object.hash(op, targetRef, version, profileId);

  @override
  String toString() => version == profilesVersion
      ? 'AsrSecretSaveRecord(v2, op: $op, profileId: $profileId, '
            'targetRef: $targetRef)'
      : 'AsrSecretSaveRecord(op: $op, targetRef: $targetRef)';
}

/// Alias for callers that prefer the longer, class-qualified name.
typedef AsrSecretSaveJournalRecord = AsrSecretSaveRecord;

/// Durable "secret save in flight" marker for the ASR settings page.
///
/// `AsrService.applySettings` writes `asr_settings.json` *before* touching the
/// API key backend. If the process dies, or the Keychain call times out after
/// the item was already written, the settings file and the key backend can
/// disagree. The key itself must never be recoverable from this marker, so the
/// file only records the operation and its target backend, e.g.
/// `{"version":1,"op":"clear","targetRef":"file0600"}`.
///
/// Fail-closed rules:
///  * [read] returns `null` only for a confirmed missing marker. Read/parse
///    failures return a record with `targetRef: null`, so a damaged state still
///    blocks ASR preparation and cannot be used to guess a clear target.
///  * [exists] returns `true` when the marker cannot be inspected (I/O error,
///    unexpected entity type), so a damaged state still blocks preparation.
///  * [mark] returns `false` when the atomic write cannot be confirmed; callers
///    must not touch the key or settings on `false`.
///  * [clear] returns `true` only when every marker path is confirmed gone
///    (including "was never there"). A missing file is success; any other
///    file-system error (EACCES, EISDIR, …) is `false`.
class AsrSecretSaveJournal {
  const AsrSecretSaveJournal();

  /// File name under `<support>/AnkerRecorder`.
  static const String fileName = 'asr_secret_save.json';

  /// Test seam: isolates a test process from the real marker.
  @visibleForTesting
  static File? debugFileOverride;

  static Future<File> _defaultFile() => AppPaths.supportFile(fileName);

  Future<File> _file() async => debugFileOverride ?? await _defaultFile();

  static const AsrSecretSaveRecord _unreadableRecord = AsrSecretSaveRecord(
    op: AsrSecretSaveRecord.opWrite,
  );

  /// Reads the pending record, or `null` when the marker is confirmed absent.
  ///
  /// A corrupt/unreadable marker is reported as a pending record with a null
  /// `targetRef`; callers must keep preparation blocked and, for a clear,
  /// refuse to guess which backend to delete.
  Future<AsrSecretSaveRecord?> read() async {
    final File file;
    try {
      file = await _file();
    } catch (_) {
      return _unreadableRecord;
    }
    final String raw;
    try {
      raw = await file.readAsString();
    } on PathNotFoundException {
      return null;
    } on FileSystemException {
      return _unreadableRecord;
    } catch (_) {
      return _unreadableRecord;
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        final version = decoded['version'];
        final op = decoded['op'];
        final target = decoded['targetRef'];
        final validTarget = target == null || target is String;
        if (version == 1) {
          final validOp =
              op == AsrSecretSaveRecord.opWrite ||
              op == AsrSecretSaveRecord.opClear;
          if (validOp && validTarget) {
            final ref = target is String && target.isNotEmpty ? target : null;
            return AsrSecretSaveRecord(op: op as String, targetRef: ref);
          }
        } else if (version == 2) {
          final profileId = decoded['profileId'];
          final validOp =
              op == AsrSecretSaveRecord.opWrite ||
              op == AsrSecretSaveRecord.opClear ||
              op == AsrSecretSaveRecord.opDelete;
          if (validOp &&
              validTarget &&
              profileId is String &&
              AsrSecretRefs.isValidProfileId(profileId)) {
            final ref = target is String && target.isNotEmpty ? target : null;
            return AsrSecretSaveRecord(
              op: op as String,
              targetRef: ref,
              version: 2,
              profileId: profileId,
            );
          }
        }
      }
    } catch (_) {
      // Fall through to the fail-closed record.
    }
    return _unreadableRecord;
  }

  /// Whether a save may still be in flight.
  ///
  /// Any read/stat failure counts as "pending": the caller must assume the
  /// settings/key pair is unresolved rather than probe with a possibly stale
  /// credential.
  Future<bool> exists() async {
    try {
      final file = await _file();
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type != FileSystemEntityType.notFound) return true;
      // `FileSystemEntity.type` collapses access errors (EACCES) into
      // `notFound`. Opening the path separates a real absence (ENOENT) from
      // "cannot be inspected", which must stay fail-closed.
      try {
        final handle = await file.open();
        await handle.close();
        return true;
      } on FileSystemException catch (error) {
        return error.osError?.errorCode != _enoent;
      }
    } catch (_) {
      return true;
    }
  }

  static const int _enoent = 2;

  /// Atomically records an in-flight key operation (tmp + rename).
  ///
  /// [op] must be [AsrSecretSaveRecord.opWrite] or
  /// [AsrSecretSaveRecord.opClear]; [targetRef] is the backend ref the
  /// operation targets (never the key). Returns `false` without touching the
  /// previous marker when the write cannot be confirmed.
  Future<bool> mark({required String op, String? targetRef}) async {
    if (op != AsrSecretSaveRecord.opWrite &&
        op != AsrSecretSaveRecord.opClear) {
      return false;
    }
    final normalizedRef = targetRef == null || targetRef.isEmpty
        ? null
        : targetRef;
    return _writeRecord(
      AsrSecretSaveRecord(op: op, targetRef: normalizedRef),
    );
  }

  /// Atomically records an in-flight v2 profile operation (`write`, `clear`
  /// or `delete`) naming the profile id and its scoped secret ref.
  Future<bool> markProfile({
    required String op,
    required String profileId,
    String? targetRef,
  }) async {
    final validOp = op == AsrSecretSaveRecord.opWrite ||
        op == AsrSecretSaveRecord.opClear ||
        op == AsrSecretSaveRecord.opDelete;
    if (!validOp || !AsrSecretRefs.isValidProfileId(profileId)) return false;
    final normalizedRef = targetRef == null || targetRef.isEmpty
        ? null
        : targetRef;
    return _writeRecord(
      AsrSecretSaveRecord(
        op: op,
        targetRef: normalizedRef,
        version: 2,
        profileId: profileId,
      ),
    );
  }

  Future<bool> _writeRecord(AsrSecretSaveRecord record) async {
    File? temporary;
    try {
      final file = await _file();
      await file.parent.create(recursive: true);
      temporary = File('${file.path}.tmp');
      await temporary.writeAsString(
        jsonEncode(record.toJson()),
        flush: true,
      );
      await temporary.rename(file.path);
      return true;
    } catch (_) {
      try {
        await temporary?.delete();
      } catch (_) {
        // Best effort: a leftover tmp cannot be mistaken for the marker,
        // because [read]/[exists] only inspect the final path.
      }
      return false;
    }
  }

  /// Removes the marker (and any half-written tmp).
  ///
  /// Only [PathNotFoundException] counts as success for an individual path:
  /// "already gone" is the desired end state. Every other file-system error is
  /// a failed clear, even when the path is inaccessible rather than absent
  /// (`File.exists()` would collapse EACCES into `false` and hide the failure).
  ///
  /// Dart's `File.delete` also reports [PathNotFoundException] when the parent
  /// directory denies search (the runtime's pre-check collapses EACCES into
  /// "not found"). A deletion that throws `PathNotFoundException` is therefore
  /// confirmed with an `open()`: ENOENT is success, EACCES is a failed clear.
  Future<bool> clear() async {
    final File file;
    try {
      file = await _file();
    } catch (_) {
      return false;
    }
    var ok = true;
    for (final path in <String>[file.path, '${file.path}.tmp']) {
      try {
        await File(path).delete();
      } on PathNotFoundException {
        if (!await _confirmedMissing(File(path))) ok = false;
      } on FileSystemException {
        ok = false;
      } catch (_) {
        ok = false;
      }
    }
    return ok;
  }

  /// True only when [file] is confirmed absent (ENOENT), not merely
  /// uninspectable (EACCES/EISDIR/…).
  Future<bool> _confirmedMissing(File file) async {
    try {
      final handle = await file.open();
      await handle.close();
      // The delete threw "not found" but the file is still there.
      return false;
    } on PathNotFoundException {
      return true;
    } on FileSystemException {
      return false;
    } catch (_) {
      return false;
    }
  }
}
