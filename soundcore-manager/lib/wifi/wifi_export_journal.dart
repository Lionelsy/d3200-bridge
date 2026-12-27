import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../platform/app_paths.dart';
import '../protocol/models.dart';
import 'wifi_export_digest.dart';

/// Publish state of one item in a resumable export plan.
///
/// [written] means the staged file was fully written and recorded, but the
/// target was not provably renamed yet; only [published] counts as committed.
/// [legacyPublished] describes an old journal item that has a committed length
/// without an explicit state and is never emitted as a `state` value.
enum WifiExportItemState { pending, written, published, legacyPublished }

final RegExp _contentDigestPattern = RegExp(r'^[0-9a-f]{32}$');

bool _isContentDigest(Object? value) =>
    value is String &&
    value.length == wifiExportContentDigestHexLength &&
    _contentDigestPattern.hasMatch(value);

/// One file in a resumable batch export plan.
class WifiExportPlanItem {
  const WifiExportPlanItem({
    required this.fileId,
    required this.payloadBytes,
    this.committedBytes,
    this.state,
    this.contentDigest,
    this.identity,
    this.sourceVersion,
    this.targetModifiedUs,
    this.targetChangedUs,
  });

  final int fileId;

  /// The exact payload length required by the manifest when the plan was made.
  final int payloadBytes;

  /// Length actually written and recorded at commit time, or null if pending.
  final int? committedBytes;

  /// Explicit publish state, or null for the legacy state-less JSON shape.
  final WifiExportItemState? state;

  /// Full-content digest of the staged bytes, lower-case 32 hex chars.
  final String? contentDigest;

  /// Provenance binding of a published item (both present or both null).
  final int? identity;
  final int? sourceVersion;

  /// Target file stat taken before the publishing rename (both or neither).
  final int? targetModifiedUs;
  final int? targetChangedUs;

  WifiExportItemState get publishState =>
      state ??
      (committedBytes == null
          ? WifiExportItemState.pending
          : WifiExportItemState.legacyPublished);

  /// Only a provably published item at the exact manifest length is committed.
  bool get isCommitted =>
      (publishState == WifiExportItemState.published ||
          publishState == WifiExportItemState.legacyPublished) &&
      committedBytes == payloadBytes;

  /// Manifest entry that reproduces [payloadBytes] from the device list units.
  OfflineFileEntry get entry => OfflineFileEntry(
    fileId: fileId,
    sizeBytes:
        payloadBytes ~/
        OfflineFileEntry.payloadBytesPerFrame *
        OfflineFileEntry.listUnitsPerFrame,
  );

  /// Legacy committed shape: an exact three-key item with no explicit state.
  WifiExportPlanItem committed(int bytes) => WifiExportPlanItem(
    fileId: fileId,
    payloadBytes: payloadBytes,
    committedBytes: bytes,
  );

  /// Legacy rewrite: null clears the committed length, otherwise an exact
  /// three-key item. Never carries an explicit state or new fields.
  WifiExportPlanItem withCommitted(int? bytes) => WifiExportPlanItem(
    fileId: fileId,
    payloadBytes: payloadBytes,
    committedBytes: bytes,
  );

  WifiExportPlanItem withWritten({
    required int bytes,
    required String contentDigest,
    int? targetModifiedUs,
    int? targetChangedUs,
  }) {
    final hasStats = targetModifiedUs != null && targetChangedUs != null;
    return WifiExportPlanItem(
      fileId: fileId,
      payloadBytes: payloadBytes,
      committedBytes: bytes,
      state: WifiExportItemState.written,
      contentDigest: contentDigest,
      targetModifiedUs: hasStats ? targetModifiedUs : null,
      targetChangedUs: hasStats ? targetChangedUs : null,
    );
  }

  WifiExportPlanItem withPublished({
    required int bytes,
    required String contentDigest,
    int? identity,
    int? sourceVersion,
    int? targetModifiedUs,
    int? targetChangedUs,
  }) {
    final hasStats = targetModifiedUs != null && targetChangedUs != null;
    final hasBinding =
        identity != null &&
        sourceVersion != null &&
        identity >= 1 &&
        sourceVersion >= 1;
    return WifiExportPlanItem(
      fileId: fileId,
      payloadBytes: payloadBytes,
      committedBytes: bytes,
      state: WifiExportItemState.published,
      contentDigest: contentDigest,
      identity: hasBinding ? identity : null,
      sourceVersion: hasBinding ? sourceVersion : null,
      targetModifiedUs: hasStats ? targetModifiedUs : null,
      targetChangedUs: hasStats ? targetChangedUs : null,
    );
  }

  Map<String, Object?> toJson() {
    final value = state;
    if (value == null || value == WifiExportItemState.legacyPublished) {
      return <String, Object?>{
        'fileId': fileId,
        'payloadBytes': payloadBytes,
        if (committedBytes != null) 'committedBytes': committedBytes,
      };
    }
    if (value == WifiExportItemState.pending) {
      return <String, Object?>{'fileId': fileId, 'payloadBytes': payloadBytes};
    }
    final written = value == WifiExportItemState.written;
    return <String, Object?>{
      'fileId': fileId,
      'payloadBytes': payloadBytes,
      'state': written ? 'written' : 'published',
      if (committedBytes != null) 'committedBytes': committedBytes,
      if (contentDigest != null) 'contentDigest': contentDigest,
      if (targetModifiedUs != null && targetChangedUs != null) ...{
        'targetModifiedUs': targetModifiedUs,
        'targetChangedUs': targetChangedUs,
      },
      if (!written && identity != null && sourceVersion != null) ...{
        'identity': identity,
        'sourceVersion': sourceVersion,
      },
    };
  }

  static WifiExportPlanItem? fromJson(Object? json) {
    if (json is! Map) return null;
    final fileId = json['fileId'];
    final payloadBytes = json['payloadBytes'];
    if (fileId is! int || fileId <= 0) return null;
    if (payloadBytes is! int || payloadBytes <= 0) return null;
    if (payloadBytes % OfflineFileEntry.payloadBytesPerFrame != 0) return null;

    final hasState = json.containsKey('state');
    WifiExportItemState? state;
    if (hasState) {
      switch (json['state']) {
        case 'pending':
          state = WifiExportItemState.pending;
        case 'written':
          state = WifiExportItemState.written;
        case 'published':
          state = WifiExportItemState.published;
        default:
          return null;
      }
    }

    final hasCommitted = json.containsKey('committedBytes');
    final hasDigest = json.containsKey('contentDigest');
    final hasIdentity = json.containsKey('identity');
    final hasSourceVersion = json.containsKey('sourceVersion');
    final hasTargetModified = json.containsKey('targetModifiedUs');
    final hasTargetChanged = json.containsKey('targetChangedUs');
    final hasNewFields =
        hasDigest ||
        hasIdentity ||
        hasSourceVersion ||
        hasTargetModified ||
        hasTargetChanged;

    if (state == null || state == WifiExportItemState.pending) {
      // Absent state is the legacy shape; explicit pending is stored
      // state-less. Neither may carry any of the publish-state fields.
      if (hasNewFields) return null;
      if (state == WifiExportItemState.pending && hasCommitted) return null;
      int? committedBytes;
      if (hasCommitted) {
        final value = json['committedBytes'];
        if (value is! int || value <= 0) return null;
        committedBytes = value;
      }
      return WifiExportPlanItem(
        fileId: fileId,
        payloadBytes: payloadBytes,
        committedBytes: committedBytes,
        state: state,
      );
    }

    // written / published require a positive committed length and a content
    // digest; both target stats or neither; identity/sourceVersion only on
    // published items, both-or-neither and at least one.
    if (!hasCommitted) return null;
    final committedBytes = json['committedBytes'];
    if (committedBytes is! int || committedBytes <= 0) return null;
    if (!hasDigest) return null;
    final digest = json['contentDigest'];
    if (!_isContentDigest(digest)) return null;
    int? targetModifiedUs;
    int? targetChangedUs;
    if (hasTargetModified || hasTargetChanged) {
      if (!hasTargetModified || !hasTargetChanged) return null;
      final modified = json['targetModifiedUs'];
      final changed = json['targetChangedUs'];
      if (modified is! int || changed is! int) return null;
      targetModifiedUs = modified;
      targetChangedUs = changed;
    }
    int? identity;
    int? sourceVersion;
    if (state == WifiExportItemState.written) {
      if (hasIdentity || hasSourceVersion) return null;
    } else if (hasIdentity || hasSourceVersion) {
      if (!hasIdentity || !hasSourceVersion) return null;
      final rawIdentity = json['identity'];
      final rawVersion = json['sourceVersion'];
      if (rawIdentity is! int || rawVersion is! int) return null;
      if (rawIdentity < 1 || rawVersion < 1) return null;
      identity = rawIdentity;
      sourceVersion = rawVersion;
    }
    return WifiExportPlanItem(
      fileId: fileId,
      payloadBytes: payloadBytes,
      committedBytes: committedBytes,
      state: state,
      contentDigest: digest as String,
      identity: identity,
      sourceVersion: sourceVersion,
      targetModifiedUs: targetModifiedUs,
      targetChangedUs: targetChangedUs,
    );
  }
}

/// Reconciles one journal item against the target directory on disk.
///
/// Only a target that provably matches what this plan wrote counts as
/// committed; a missing, non-regular or differing target maps back to a plain
/// pending item so the batch re-downloads it. Never writes or deletes files.
Future<WifiExportPlanItem> reconcileWifiExportItem(
  WifiExportPlanItem item,
  String targetDir,
) async {
  final pending = WifiExportPlanItem(
    fileId: item.fileId,
    payloadBytes: item.payloadBytes,
  );
  final state = item.publishState;
  if (state == WifiExportItemState.pending) return pending;
  final targetPath = p.join(targetDir, '${item.fileId}.opus');
  try {
    if (FileSystemEntity.typeSync(targetPath, followLinks: false) !=
        FileSystemEntityType.file) {
      return pending;
    }
    final stat = FileStat.statSync(targetPath);
    final committed = item.committedBytes;
    if (committed == null || committed != item.payloadBytes) return pending;
    if (stat.size != committed) return pending;
    switch (state) {
      case WifiExportItemState.legacyPublished:
        // A state-less length match is all an old journal can prove.
        return item;
      case WifiExportItemState.published:
        final expected = item.contentDigest;
        if (expected == null) return pending;
        final actual = await wifiExportContentDigest(File(targetPath));
        return actual == expected ? item : pending;
      case WifiExportItemState.written:
        final expected = item.contentDigest;
        if (expected == null) return pending;
        // The pre-rename target stat proves whether this run's rename
        // happened: identical untouched bytes keep the old stat and must not
        // be promoted.
        if (item.targetModifiedUs != null &&
            stat.modified.microsecondsSinceEpoch == item.targetModifiedUs &&
            stat.changed.microsecondsSinceEpoch == item.targetChangedUs) {
          return pending;
        }
        final actual = await wifiExportContentDigest(File(targetPath));
        if (actual != expected) return pending;
        return item.withPublished(
          bytes: committed,
          contentDigest: expected,
          identity: item.identity,
          sourceVersion: item.sourceVersion,
          targetModifiedUs: item.targetModifiedUs,
          targetChangedUs: item.targetChangedUs,
        );
      case WifiExportItemState.pending:
        return pending;
    }
  } catch (_) {
    return pending;
  }
}

/// A batch export plan: target directory, optional bound device and ordered
/// file states.
class WifiExportPlan {
  const WifiExportPlan({
    required this.targetDir,
    required this.items,
    this.deviceId,
  });

  final String targetDir;
  final List<WifiExportPlanItem> items;

  /// Device the batch is bound to, or null for a legacy/unbound plan.
  final String? deviceId;

  int get totalFiles => items.length;

  int get committedCount => items.where((item) => item.isCommitted).length;

  int get remainingCount => totalFiles - committedCount;

  List<WifiExportPlanItem> get remainingItems => [
    for (final item in items)
      if (!item.isCommitted) item,
  ];

  /// Paths of completed files in plan order.
  List<String> get committedPaths => [
    for (final item in items)
      if (item.isCommitted) pathFor(item.fileId),
  ];

  String pathFor(int fileId) => p.join(targetDir, '$fileId.opus');

  WifiExportPlan withCommitted(int fileId, int bytes) => _rebuild(
    fileId,
    (item) => item.committed(bytes),
  );

  WifiExportPlan withWritten(
    int fileId, {
    required int bytes,
    required String contentDigest,
    int? targetModifiedUs,
    int? targetChangedUs,
  }) => _rebuild(
    fileId,
    (item) => item.withWritten(
      bytes: bytes,
      contentDigest: contentDigest,
      targetModifiedUs: targetModifiedUs,
      targetChangedUs: targetChangedUs,
    ),
  );

  WifiExportPlan withPublished(
    int fileId, {
    required int bytes,
    required String contentDigest,
    int? identity,
    int? sourceVersion,
    int? targetModifiedUs,
    int? targetChangedUs,
  }) => _rebuild(
    fileId,
    (item) => item.withPublished(
      bytes: bytes,
      contentDigest: contentDigest,
      identity: identity,
      sourceVersion: sourceVersion,
      targetModifiedUs: targetModifiedUs,
      targetChangedUs: targetChangedUs,
    ),
  );

  WifiExportPlan _rebuild(
    int fileId,
    WifiExportPlanItem Function(WifiExportPlanItem item) update,
  ) {
    var replaced = false;
    final next = <WifiExportPlanItem>[];
    for (final item in items) {
      if (item.fileId == fileId) {
        next.add(update(item));
        replaced = true;
      } else {
        next.add(item);
      }
    }
    return WifiExportPlan(
      targetDir: targetDir,
      items: replaced ? next : items,
      deviceId: deviceId,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'targetDir': targetDir,
    'items': [for (final item in items) item.toJson()],
    if (deviceId != null && deviceId!.isNotEmpty) 'deviceId': deviceId,
  };
}

int _journalWriteSequence = 0;

/// Tail of the serialized commit turns used by [WifiExportJournalStore.write].
///
/// Temporary files may be written in parallel, but the final sequence check and
/// rename must not overlap between writers: otherwise a stale writer could pass
/// the check and rename after a newer writer already committed.
Future<void> _journalCommitTail = Future<void>.value();

Future<T> _withCommitTurn<T>(Future<T> Function() action) {
  final previous = _journalCommitTail;
  final turn = Completer<void>();
  _journalCommitTail = turn.future;
  return () async {
    try {
      await previous;
      return await action();
    } finally {
      turn.complete();
    }
  }();
}

/// Normalized paths of temporary siblings currently being written by [write].
///
/// A concurrent [load] must leave these alone: deleting an active writer's
/// temporary file makes its atomic rename fail and aborts a transfer that was
/// never cancelled.
final Set<String> _activeWriteTemporaries = <String>{};

/// Atomic file store for [WifiExportPlan].
///
/// The journal is a regenerable cache of what has been committed so far, so it
/// has no backup sidecar: a damaged or stale file is discarded and the batch
/// simply starts over. It never stores hotspot credentials, IP addresses or
/// ports; the only path it records is the export target directory, plus the
/// optional bound device id and per-item publish state (see [WifiExportPlan]).
class WifiExportJournalStore {
  WifiExportJournalStore({
    Future<File> Function()? resolveFile,
    Future<Directory> Function()? resolveTargetDir,
  }) : _resolveFile = resolveFile ?? _defaultResolveFile,
       _resolveTargetDir = resolveTargetDir ?? _defaultResolveTargetDir;

  static const int schemaVersion = 1;
  static const String fileName = 'wifi_export_journal.json';

  final Future<File> Function() _resolveFile;
  final Future<Directory> Function() _resolveTargetDir;

  static Future<File> _defaultResolveFile() async {
    final dir = await AppPaths.appDocumentsDirectory();
    return File(p.join(dir.path, fileName));
  }

  static Future<Directory> _defaultResolveTargetDir() =>
      AppPaths.exportsDirectory();

  /// Load the persisted plan.
  ///
  /// Missing, unreadable, corrupt, version-mismatched, invalid publish state,
  /// or foreign-target journals return null. Corrupt, version-mismatched,
  /// invalid and foreign-target files are removed on a best-effort basis; a
  /// transient read or target resolution failure leaves the journal untouched
  /// so a later retry can still resume it. Loading never creates directories
  /// or writes files.
  Future<WifiExportPlan?> load() async {
    File file;
    try {
      file = await _resolveFile();
    } catch (e) {
      _logFailure('resolve', e);
      return null;
    }
    await _sweepTemporaries(file);
    try {
      if (!await file.exists()) return null;
    } catch (e) {
      _logFailure('load', e);
      return null;
    }
    List<int> bytes;
    try {
      bytes = await file.readAsBytes();
    } catch (e) {
      _logFailure('load', e);
      return null;
    }
    String raw;
    try {
      raw = utf8.decode(bytes);
    } on FormatException catch (e) {
      // Malformed text encoding is corrupt content, not a transient IO error.
      _logFailure('load', e);
      await _clearQuiet(file);
      return null;
    }
    WifiExportPlan? plan;
    try {
      plan = _parsePlan(jsonDecode(raw));
    } catch (_) {
      plan = null;
    }
    if (plan == null) {
      _log('Export journal rejected: invalid or unsupported content');
      await _clearQuiet(file);
      return null;
    }
    String expectedPath;
    try {
      expectedPath = (await _resolveTargetDir()).path;
    } catch (e) {
      // Resolving the target is an environment lookup, not journal content;
      // a transient failure must not destroy a resumable plan.
      _logFailure('load', e);
      return null;
    }
    if (!p.equals(plan.targetDir, expectedPath)) {
      _log('Export journal rejected: target directory changed');
      await _clearQuiet(file);
      return null;
    }
    return plan;
  }

  /// Persist [plan] atomically: write a uniquely named temporary sibling,
  /// flush it, then rename it over the journal path.
  ///
  /// An older write that finishes after a newer one has started discards its
  /// own temporary file instead of replacing the newer plan. No temporary file
  /// is left behind on success or failure.
  Future<void> write(WifiExportPlan plan) async {
    final seq = ++_journalWriteSequence;
    final file = await _resolveFile();
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.$seq.tmp');
    final tmpKey = p.normalize(tmp.path);
    _activeWriteTemporaries.add(tmpKey);
    try {
      final payload = plan.toJson();
      await tmp.writeAsString(
        jsonEncode(<String, Object?>{
          'version': schemaVersion,
          'updatedAt': DateTime.now().toUtc().toIso8601String(),
          ...payload,
        }),
        flush: true,
      );
      await _withCommitTurn(() async {
        if (seq != _journalWriteSequence) {
          await _deleteQuiet(tmp);
          return;
        }
        await tmp.rename(file.path);
      });
    } catch (e) {
      await _deleteQuiet(tmp);
      rethrow;
    } finally {
      _activeWriteTemporaries.remove(tmpKey);
    }
  }

  /// Remove the journal file; a missing journal is not an error.
  ///
  /// Advances [_journalWriteSequence] synchronously and serializes deletion
  /// through [_withCommitTurn] so an earlier stalled [write] can never rename
  /// its temporary file over a cleared journal.
  Future<void> clear() async {
    final seq = ++_journalWriteSequence;
    final file = await _resolveFile();
    await _withCommitTurn(() async {
      if (seq != _journalWriteSequence) return;
      try {
        if (await file.exists()) await file.delete();
      } on PathNotFoundException {
        // A concurrent clear or sweep removed it first; missing is not an error.
      }
    });
  }

  WifiExportPlan? _parsePlan(Object? decoded) {
    if (decoded is! Map) return null;
    final version = decoded['version'];
    if (version is! int || version != schemaVersion) return null;
    final targetDir = decoded['targetDir'];
    if (targetDir is! String) return null;
    String? deviceId;
    if (decoded.containsKey('deviceId')) {
      final rawDeviceId = decoded['deviceId'];
      if (rawDeviceId is! String || rawDeviceId.isEmpty) return null;
      deviceId = rawDeviceId;
    }
    final rawItems = decoded['items'];
    if (rawItems is! List) return null;
    final items = <WifiExportPlanItem>[];
    final seen = <int>{};
    for (final raw in rawItems) {
      final item = WifiExportPlanItem.fromJson(raw);
      if (item == null) return null;
      if (!seen.add(item.fileId)) return null;
      items.add(item);
    }
    return WifiExportPlan(
      targetDir: targetDir,
      items: items,
      deviceId: deviceId,
    );
  }

  Future<void> _sweepTemporaries(File journal) async {
    try {
      final parent = journal.parent;
      if (!await parent.exists()) return;
      await for (final entity in parent.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (!name.startsWith('$fileName.') || !name.endsWith('.tmp')) continue;
        if (_activeWriteTemporaries.contains(p.normalize(entity.path))) {
          continue;
        }
        await _deleteQuiet(entity);
      }
    } catch (_) {}
  }

  Future<void> _clearQuiet(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  Future<void> _deleteQuiet(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  void _log(String message) => debugPrint('[WiFiExport] $message');

  void _logFailure(String operation, Object error) =>
      _log('Export journal $operation failed: ${error.runtimeType}');
}
