import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../platform/app_paths.dart';
import '../protocol/models.dart';

/// One file in a resumable batch export plan.
class WifiExportPlanItem {
  const WifiExportPlanItem({
    required this.fileId,
    required this.payloadBytes,
    this.committedBytes,
  });

  final int fileId;

  /// The exact payload length required by the manifest when the plan was made.
  final int payloadBytes;

  /// Length actually written and recorded at commit time, or null if pending.
  final int? committedBytes;

  /// Only an exact match against the manifest length proves completeness.
  bool get isCommitted => committedBytes != null && committedBytes == payloadBytes;

  /// Manifest entry that reproduces [payloadBytes] from the device list units.
  OfflineFileEntry get entry => OfflineFileEntry(
    fileId: fileId,
    sizeBytes:
        payloadBytes ~/
        OfflineFileEntry.payloadBytesPerFrame *
        OfflineFileEntry.listUnitsPerFrame,
  );

  WifiExportPlanItem committed(int bytes) => WifiExportPlanItem(
    fileId: fileId,
    payloadBytes: payloadBytes,
    committedBytes: bytes,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'fileId': fileId,
    'payloadBytes': payloadBytes,
    if (committedBytes != null) 'committedBytes': committedBytes,
  };

  static WifiExportPlanItem? fromJson(Object? json) {
    if (json is! Map) return null;
    final fileId = json['fileId'];
    final payloadBytes = json['payloadBytes'];
    if (fileId is! int || fileId <= 0) return null;
    if (payloadBytes is! int || payloadBytes <= 0) return null;
    if (payloadBytes % OfflineFileEntry.payloadBytesPerFrame != 0) return null;
    int? committedBytes;
    if (json.containsKey('committedBytes')) {
      final value = json['committedBytes'];
      if (value is! int || value <= 0) return null;
      committedBytes = value;
    }
    return WifiExportPlanItem(
      fileId: fileId,
      payloadBytes: payloadBytes,
      committedBytes: committedBytes,
    );
  }
}

/// A batch export plan: target directory plus ordered file states.
class WifiExportPlan {
  const WifiExportPlan({required this.targetDir, required this.items});

  final String targetDir;
  final List<WifiExportPlanItem> items;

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

  WifiExportPlan withCommitted(int fileId, int bytes) {
    var replaced = false;
    final next = <WifiExportPlanItem>[];
    for (final item in items) {
      if (item.fileId == fileId) {
        next.add(item.committed(bytes));
        replaced = true;
      } else {
        next.add(item);
      }
    }
    return WifiExportPlan(
      targetDir: targetDir,
      items: replaced ? next : items,
    );
  }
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
/// ports; the only path it records is the export target directory.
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
  /// Missing, unreadable, corrupt, version-mismatched, or foreign-target
  /// journals return null. Corrupt, version-mismatched, and foreign-target
  /// files are removed on a best-effort basis; a transient read or target
  /// resolution failure leaves the journal untouched so a later retry can
  /// still resume it. Loading never creates directories or writes files.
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
      final payload = <String, Object?>{
        'version': schemaVersion,
        'updatedAt': DateTime.now().toUtc().toIso8601String(),
        'targetDir': plan.targetDir,
        'items': [for (final item in plan.items) item.toJson()],
      };
      await tmp.writeAsString(jsonEncode(payload), flush: true);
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
    return WifiExportPlan(targetDir: targetDir, items: items);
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
