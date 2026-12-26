import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../platform/app_paths.dart';
import '../platform/startup_timeline.dart';
import 'recording.dart';

typedef TranscriptStoreData = ({
  Map<String, String> byPath,
  Map<int, String> byFileId,
  Map<String, Map<String, String>> aliasesByPath,
  Map<int, Map<String, String>> aliasesByFileId,
  Map<String, TranscriptMetadata> metadata,
  Map<String, RecordingTranslation> translations,
  Map<String, List<TranscriptSegment>> segmentsByPath,
  Map<int, List<TranscriptSegment>> segmentsByFileId,
});

/// Persists completed per-recording transcripts on the app device.
class TranscriptStore {
  TranscriptStore._();

  static const _fileName = 'transcripts.json';
  static const int _enoent = 2;
  static Future<void> _pendingSave = Future<void>.value();

  static Future<bool> _confirmedMissing(File file) async {
    try {
      final handle = await file.open();
      await handle.close();
      return false;
    } on FileSystemException catch (error) {
      return error.osError?.errorCode == _enoent;
    } catch (_) {
      return false;
    }
  }

  static Future<File> _file() => AppPaths.documentsFile(_fileName);

  /// Test seam: when set, [loadResult] waits for this completer before it
  /// reads the file. Lets a test hold the startup load open and prove that a
  /// caller which reads path-keyed transcripts waits for it.
  @visibleForTesting
  static Completer<void>? debugLoadGate;

  /// Test seam: resolves once every queued save has settled, so a test can
  /// delete its per-file root without a late write recreating it.
  @visibleForTesting
  static Future<void> debugDrainPendingWrites() => _pendingSave;

  /// Diagnostic sink for the cold-start transcript measurement.
  ///
  /// Production sets this once in `main()`; it only records an in-memory
  /// timeline mark and performs no disk I/O, so awaiting the load can never be
  /// delayed by logging. Left null in tests that do not measure startup.
  static TranscriptLoadTimingSink? loadTimingSink;

  static TranscriptStoreData _emptyData() => (
    byPath: <String, String>{},
    byFileId: <int, String>{},
    aliasesByPath: <String, Map<String, String>>{},
    aliasesByFileId: <int, Map<String, String>>{},
    metadata: <String, TranscriptMetadata>{},
    translations: <String, RecordingTranslation>{},
    segmentsByPath: <String, List<TranscriptSegment>>{},
    segmentsByFileId: <int, List<TranscriptSegment>>{},
  );

  static Future<TranscriptStoreData> load() async =>
      (await loadResult()).data;

  /// Like [load], but tells the caller whether the file was actually adopted.
  ///
  /// A missing file is a success: a fresh install has no transcripts yet.
  /// An unreadable file, invalid JSON, or a root that is not a JSON object is
  /// a failure — returning the empty table as if it were the stored state
  /// would let a later save overwrite bytes the app never read. Callers that
  /// must not operate on an unknown transcript table (WAV cleanup) use [ok] to
  /// fail closed.
  static Future<({TranscriptStoreData data, bool ok})> loadResult() async {
    if (kDebugMode) {
      final gate = debugLoadGate;
      if (gate != null) await gate.future;
    }
    // Timing is diagnostic only; the ok/data semantics below are unchanged.
    final totalWatch = Stopwatch()..start();
    var read = Duration.zero;
    var decodeTime = Duration.zero;
    var bytes = 0;
    var ok = true;
    try {
      final file = await _file();
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        if (await _confirmedMissing(file)) {
          return (data: _emptyData(), ok: true);
        }
        debugPrint(
          '[TranscriptStore] load failed: path could not be confirmed missing '
          '(${file.path})',
        );
        ok = false;
        return (data: _emptyData(), ok: false);
      }
      if (type != FileSystemEntityType.file) {
        debugPrint(
          '[TranscriptStore] load failed: path is $type, not a regular file '
          '(${file.path})',
        );
        ok = false;
        return (data: _emptyData(), ok: false);
      }
      bytes = await file.length();
      final readWatch = Stopwatch()..start();
      final rawBytes = await file.readAsBytes();
      final text = utf8.decode(rawBytes);
      read = readWatch.elapsed;
      final decodeWatch = Stopwatch()..start();
      try {
        final decoded = await compute(_decodeOffThread, text);
        if (!decoded.ok) {
          debugPrint('[TranscriptStore] load failed: ${decoded.failure}');
          ok = false;
          return (data: _emptyData(), ok: false);
        }
        return (data: decoded.data, ok: true);
      } finally {
        decodeTime = decodeWatch.elapsed;
      }
    } catch (e) {
      debugPrint('[TranscriptStore] load failed: $e');
      ok = false;
      return (data: _emptyData(), ok: false);
    } finally {
      totalWatch.stop();
      final sink = loadTimingSink;
      if (sink != null) {
        try {
          sink(
            TranscriptLoadTiming(
              total: totalWatch.elapsed,
              read: read,
              decode: decodeTime,
              bytes: bytes,
              ok: ok,
            ),
          );
        } catch (_) {
          // Reporting must never change the load result.
        }
      }
    }
  }

  @visibleForTesting
  static TranscriptStoreData decode(Object? json) {
    if (json is! Map) return _emptyData();

    final byPath = <String, String>{};
    final paths = json['byPath'];
    if (paths is Map) {
      for (final entry in paths.entries) {
        final text = entry.value;
        if (text is String && text.isNotEmpty) {
          byPath['${entry.key}'] = text;
        }
      }
    }

    final byFileId = <int, String>{};
    final ids = json['byFileId'];
    if (ids is Map) {
      for (final entry in ids.entries) {
        final id = int.tryParse('${entry.key}');
        final text = entry.value;
        if (id != null && text is String && text.isNotEmpty) {
          byFileId[id] = text;
        }
      }
    }

    final aliasesByPath = _decodeAliases<String>(
      json['aliasesByPath'],
      (key) => '$key',
    );
    final aliasesByFileId = _decodeAliases<int>(
      json['aliasesByFileId'],
      (key) => int.tryParse('$key'),
    );
    return (
      byPath: byPath,
      byFileId: byFileId,
      aliasesByPath: aliasesByPath,
      aliasesByFileId: aliasesByFileId,
      metadata: _decodeMetadata(json['metadata']),
      translations: _decodeTranslations(json['translations']),
      segmentsByPath: _decodeSegments<String>(
        json['segmentsByPath'],
        (key) => '$key',
      ),
      segmentsByFileId: _decodeSegments<int>(
        json['segmentsByFileId'],
        (key) => int.tryParse('$key'),
      ),
    );
  }

  static Map<String, TranscriptMetadata> _decodeMetadata(Object? value) {
    if (value is! Map) return {};
    return {
      for (final entry in value.entries)
        if (entry.key is String && entry.value is Map)
          entry.key as String: TranscriptMetadata.fromJson(entry.value as Map),
    };
  }

  static Map<String, RecordingTranslation> _decodeTranslations(Object? value) {
    final output = <String, RecordingTranslation>{};
    if (value is Map) {
      for (final entry in value.entries) {
        final translation = RecordingTranslation.decode(entry.value);
        if (entry.key is String && translation != null) {
          output[entry.key as String] = translation;
        }
      }
    }
    return output;
  }

  static Map<K, Map<String, String>> _decodeAliases<K>(
    Object? json,
    K? Function(Object? key) parseKey,
  ) {
    final decoded = <K, Map<String, String>>{};
    if (json is! Map) return decoded;
    for (final entry in json.entries) {
      final key = parseKey(entry.key);
      final rawAliases = entry.value;
      if (key == null || rawAliases is! Map) continue;
      final aliases = <String, String>{};
      for (final aliasEntry in rawAliases.entries) {
        final id = '${aliasEntry.key}'.trim();
        final alias = aliasEntry.value;
        if (id.isNotEmpty && alias is String && alias.trim().isNotEmpty) {
          aliases[id] = alias.trim();
        }
      }
      if (aliases.isNotEmpty) decoded[key] = aliases;
    }
    return decoded;
  }

  static Future<void> save({
    required Map<String, String> byPath,
    required Map<int, String> byFileId,
    required Map<String, Map<String, String>> aliasesByPath,
    required Map<int, Map<String, String>> aliasesByFileId,
    Map<String, TranscriptMetadata> metadata = const {},
    Map<String, RecordingTranslation> translations = const {},
    Map<String, List<TranscriptSegment>> segmentsByPath = const {},
    Map<int, List<TranscriptSegment>> segmentsByFileId = const {},
    bool strict = false,
  }) {
    final paths = Map<String, String>.from(byPath);
    final ids = Map<int, String>.from(byFileId);
    final pathAliases = _copyAliases(aliasesByPath);
    final idAliases = _copyAliases(aliasesByFileId);
    final meta = Map<String, TranscriptMetadata>.from(metadata);
    final translated = Map<String, RecordingTranslation>.from(translations);
    final pathSegments = _copySegments(segmentsByPath);
    final idSegments = _copySegments(segmentsByFileId);
    final operation = _pendingSave.then(
      (_) => _write(
        paths,
        ids,
        pathAliases,
        idAliases,
        meta,
        translated,
        pathSegments,
        idSegments,
        strict,
      ),
    );
    _pendingSave = operation.catchError((Object _) {});
    return operation;
  }

  static Map<K, List<TranscriptSegment>> _copySegments<K>(
    Map<K, List<TranscriptSegment>> source,
  ) => source.map(
    (key, segments) => MapEntry(key, List<TranscriptSegment>.from(segments)),
  );

  static Map<K, Map<String, String>> _copyAliases<K>(
    Map<K, Map<String, String>> source,
  ) => source.map(
    (key, aliases) => MapEntry(key, Map<String, String>.from(aliases)),
  );

  @visibleForTesting
  static Map<String, dynamic> encode({
    required Map<String, String> byPath,
    required Map<int, String> byFileId,
    required Map<String, Map<String, String>> aliasesByPath,
    required Map<int, Map<String, String>> aliasesByFileId,
    Map<String, TranscriptMetadata> metadata = const {},
    Map<String, RecordingTranslation> translations = const {},
    Map<String, List<TranscriptSegment>> segmentsByPath = const {},
    Map<int, List<TranscriptSegment>> segmentsByFileId = const {},
  }) => <String, dynamic>{
    'version': 2,
    'byPath': byPath,
    'byFileId': byFileId.map((id, text) => MapEntry('$id', text)),
    'aliasesByPath': aliasesByPath,
    'aliasesByFileId': aliasesByFileId.map(
      (id, aliases) => MapEntry('$id', aliases),
    ),
    'metadata': metadata.map((key, value) => MapEntry(key, value.toJson())),
    'translations': translations.map(
      (key, value) => MapEntry(key, value.toJson()),
    ),
    if (segmentsByPath.isNotEmpty)
      'segmentsByPath': segmentsByPath.map(
        (key, segments) => MapEntry(
          key,
          segments.map((segment) => segment.toJson()).toList(),
        ),
      ),
    if (segmentsByFileId.isNotEmpty)
      'segmentsByFileId': segmentsByFileId.map(
        (id, segments) => MapEntry(
          '$id',
          segments.map((segment) => segment.toJson()).toList(),
        ),
      ),
  };

  static Map<K, List<TranscriptSegment>> _decodeSegments<K>(
    Object? json,
    K? Function(Object? key) parseKey,
  ) {
    final decoded = <K, List<TranscriptSegment>>{};
    if (json is! Map) return decoded;
    for (final entry in json.entries) {
      final key = parseKey(entry.key);
      if (key == null) continue;
      final segments = TranscriptSegment.decodeList(entry.value);
      if (segments.isNotEmpty) decoded[key] = segments;
    }
    return decoded;
  }

  static Future<void> _write(
    Map<String, String> byPath,
    Map<int, String> byFileId,
    Map<String, Map<String, String>> aliasesByPath,
    Map<int, Map<String, String>> aliasesByFileId,
    Map<String, TranscriptMetadata> metadata,
    Map<String, RecordingTranslation> translations,
    Map<String, List<TranscriptSegment>> segmentsByPath,
    Map<int, List<TranscriptSegment>> segmentsByFileId,
    bool strict,
  ) async {
    try {
      final file = await _file();
      final json = encode(
        byPath: byPath,
        byFileId: byFileId,
        aliasesByPath: aliasesByPath,
        aliasesByFileId: aliasesByFileId,
        metadata: metadata,
        translations: translations,
        segmentsByPath: segmentsByPath,
        segmentsByFileId: segmentsByFileId,
      );
      await compute(_writeEncodedOffThread, (path: file.path, json: json));
    } catch (e) {
      debugPrint('[TranscriptStore] save failed: $e');
      if (strict) rethrow;
    }
  }
}

/// Worker-isolate entry point for [TranscriptStore.loadResult]: decodes [text]
/// and reports a sendable failure description instead of printing or touching
/// caller-only state.
({TranscriptStoreData data, bool ok, String? failure}) _decodeOffThread(
  String text,
) {
  try {
    final json = jsonDecode(text);
    if (json is! Map) {
      return (
        data: TranscriptStore._emptyData(),
        ok: false,
        failure: 'root is not a JSON object',
      );
    }
    return (data: TranscriptStore.decode(json), ok: true, failure: null);
  } catch (error) {
    return (
      data: TranscriptStore._emptyData(),
      ok: false,
      failure: '$error',
    );
  }
}

/// Worker-isolate entry point for [TranscriptStore.save]: pretty-encodes the
/// map, writes `<path>.tmp` and renames it over [path].
Future<void> _writeEncodedOffThread(
  ({String path, Map<String, dynamic> json}) job,
) async {
  final temporary = File('${job.path}.tmp');
  await temporary.writeAsString(
    const JsonEncoder.withIndent('  ').convert(job.json),
    flush: true,
  );
  await temporary.rename(job.path);
}
