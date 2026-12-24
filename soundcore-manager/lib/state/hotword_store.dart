import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../platform/app_paths.dart';
import '../platform/asr_service/local_stream_segmenter.dart'
    show localStreamContextMaxBytes, truncateUtf8ToBytes;

/// One custom hotword dictionary entry.
@immutable
class HotwordEntry {
  const HotwordEntry({
    required this.id,
    required this.term,
    this.note = '',
    this.enabled = true,
  });

  final String id;
  final String term;
  final String note;
  final bool enabled;

  String get normalizedTerm => term.trim();
  String get normalizedNote => note.trim();

  HotwordEntry copyWith({
    String? id,
    String? term,
    String? note,
    bool? enabled,
  }) => HotwordEntry(
    id: id ?? this.id,
    term: term ?? this.term,
    note: note ?? this.note,
    enabled: enabled ?? this.enabled,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'term': term,
    'note': note,
    'enabled': enabled,
  };

  static HotwordEntry? tryDecode(Object? value) {
    if (value is! Map) return null;
    final rawId = value['id'];
    final rawTerm = value['term'];
    if (rawTerm is! String) return null;
    final term = rawTerm.trim();
    if (term.isEmpty) return null;
    final id = rawId is String && rawId.trim().isNotEmpty
        ? rawId.trim()
        : newHotwordId();
    final note = value['note'] is String ? (value['note'] as String).trim() : '';
    final enabled = value['enabled'] is bool
        ? value['enabled'] as bool
        : true;
    return HotwordEntry(id: id, term: term, note: note, enabled: enabled);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is HotwordEntry &&
          other.id == id &&
          other.term == term &&
          other.note == note &&
          other.enabled == enabled;

  @override
  int get hashCode => Object.hash(id, term, note, enabled);

  @override
  String toString() =>
      'HotwordEntry(id: $id, term: $term, note: $note, enabled: $enabled)';
}

int _hotwordIdSequence = 0;

/// Generates a unique, persistence-safe entry id without extra dependencies.
String newHotwordId() {
  _hotwordIdSequence++;
  return 'hw_${DateTime.now().microsecondsSinceEpoch}_$_hotwordIdSequence';
}

/// Result of composing enabled hotwords + optional manual context.
@immutable
class HotwordContextBudget {
  const HotwordContextBudget({
    required this.context,
    required this.usedBytes,
    required this.maxBytes,
    required this.includedCount,
    required this.droppedCount,
  });

  final String context;
  final int usedBytes;
  final int maxBytes;
  final int includedCount;
  final int droppedCount;

  bool get isOverLimit => droppedCount > 0;

  double get usageFraction =>
      maxBytes <= 0 ? 0 : (usedBytes / maxBytes).clamp(0.0, 1.0).toDouble();

  Map<String, Object?> toJson() => <String, Object?>{
    'context': context,
    'usedBytes': usedBytes,
    'maxBytes': maxBytes,
    'includedCount': includedCount,
    'droppedCount': droppedCount,
  };
}

/// Composes enabled hotwords (deduplicated in entry order, case-insensitive)
/// and the optional manual context into the local engine's `context` string,
/// strictly within [maxBytes] UTF-8 bytes. The manual context is preserved
/// when it fits; overflowing hotword terms are dropped and counted.
HotwordContextBudget composeHotwordContext(
  List<HotwordEntry> entries, {
  String manualContext = '',
  int maxBytes = localStreamContextMaxBytes,
}) {
  final limit = maxBytes <= 0 ? 0 : maxBytes;
  final manual = manualContext.trim();
  final uniqueTerms = <String>[];
  final seen = <String>{};
  for (final entry in entries) {
    if (!entry.enabled) continue;
    final term = entry.term.trim();
    if (term.isEmpty) continue;
    final key = term.toLowerCase();
    if (!seen.add(key)) continue;
    uniqueTerms.add(term);
  }
  final manualBytes = utf8.encode(manual).length;
  if (limit == 0) {
    return HotwordContextBudget(
      context: '',
      usedBytes: 0,
      maxBytes: limit,
      includedCount: 0,
      droppedCount: uniqueTerms.length,
    );
  }
  if (manualBytes >= limit) {
    final clipped = truncateUtf8ToBytes(manual, limit);
    return HotwordContextBudget(
      context: clipped,
      usedBytes: utf8.encode(clipped).length,
      maxBytes: limit,
      includedCount: 0,
      droppedCount: uniqueTerms.length,
    );
  }
  final suffix = manual.isEmpty ? '' : ' $manual';
  final suffixBytes = utf8.encode(suffix).length;
  final included = <String>[];
  var dropped = 0;
  var used = 0;
  for (final term in uniqueTerms) {
    final addition = included.isEmpty ? term : ' $term';
    final additionBytes = utf8.encode(addition).length;
    if (used + additionBytes + suffixBytes <= limit) {
      included.add(term);
      used += additionBytes;
    } else {
      dropped++;
    }
  }
  final context = included.isEmpty
      ? manual
      : '${included.join(' ')}$suffix';
  return HotwordContextBudget(
    context: context,
    usedBytes: utf8.encode(context).length,
    maxBytes: limit,
    includedCount: included.length,
    droppedCount: dropped,
  );
}

/// Persistence and in-memory snapshot for the custom hotword dictionary.
///
/// The dictionary lives at `<Documents>/AnkerRecorder/hotwords.json` inside
/// the App sandbox. [currentEntries] is refreshed by [load]/[save]; request
/// builders call [ensureLoaded] before reading it.
class HotwordStore {
  HotwordStore._();

  static const String fileName = 'hotwords.json';

  static Future<void> _pendingSave = Future<void>.value();
  static List<HotwordEntry> _cache = const <HotwordEntry>[];
  static bool _loaded = false;
  static String? _cacheRootKey;

  static String _currentRootKey() => AppPaths.testRootKey ?? 'production';

  /// Synchronous snapshot for request builders. Cleared automatically when
  /// the test root changes so suites cannot leak entries across roots.
  static List<HotwordEntry> get currentEntries {
    final key = _currentRootKey();
    if (_cacheRootKey != key) {
      _cache = const <HotwordEntry>[];
      _loaded = false;
      _cacheRootKey = key;
    }
    return _cache;
  }

  static bool get isLoaded =>
      _loaded && _cacheRootKey == _currentRootKey();

  @visibleForTesting
  static Future<void> debugDrainPendingWrites() => _pendingSave;

  @visibleForTesting
  static void debugResetForTesting() {
    _cache = const <HotwordEntry>[];
    _loaded = false;
    _cacheRootKey = null;
  }

  static Future<File> _file() => AppPaths.documentsFile(fileName);

  /// Loads entries from disk. Missing or corrupt files yield an empty list
  /// (never throw), keeping the dictionary usable.
  static Future<List<HotwordEntry>> load() async {
    final key = _currentRootKey();
    try {
      final file = await _file();
      if (!await file.exists()) {
        _cache = const <HotwordEntry>[];
        _loaded = true;
        _cacheRootKey = key;
        return _cache;
      }
      final text = await file.readAsString();
      final decoded = decode(jsonDecode(text));
      _cache = List<HotwordEntry>.unmodifiable(decoded);
      _loaded = true;
      _cacheRootKey = key;
      return _cache;
    } catch (error) {
      debugPrint('[HotwordStore] load failed: $error');
      _cache = const <HotwordEntry>[];
      _loaded = true;
      _cacheRootKey = key;
      return _cache;
    }
  }

  /// Loads once unless the current root has not been read yet.
  static Future<List<HotwordEntry>> ensureLoaded() async {
    final key = _currentRootKey();
    if (_loaded && _cacheRootKey == key) return _cache;
    return load();
  }

  /// Persists [entries] atomically and updates [currentEntries] immediately
  /// so subsequent requests use the new dictionary without a restart.
  static Future<void> save(List<HotwordEntry> entries) {
    final key = _currentRootKey();
    final copy = List<HotwordEntry>.unmodifiable(entries);
    _cache = copy;
    _loaded = true;
    _cacheRootKey = key;
    final operation = _pendingSave.then((_) => _write(copy));
    _pendingSave = operation.catchError((Object _) {});
    return operation;
  }

  static Future<void> _write(List<HotwordEntry> entries) async {
    final file = await _file();
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(
      const JsonEncoder.withIndent('  ').convert(encode(entries)),
      flush: true,
    );
    await temporary.rename(file.path);
  }

  static Map<String, dynamic> encode(List<HotwordEntry> entries) =>
      <String, dynamic>{
        'version': 1,
        'entries': [
          for (final entry in entries)
            if (entry.term.trim().isNotEmpty) entry.toJson(),
        ],
      };

  static List<HotwordEntry> decode(Object? json) {
    if (json is! Map) return const <HotwordEntry>[];
    final raw = json['entries'];
    if (raw is! List) return const <HotwordEntry>[];
    final output = <HotwordEntry>[];
    final seenIds = <String>{};
    for (final item in raw) {
      final entry = HotwordEntry.tryDecode(item);
      if (entry == null) continue;
      var id = entry.id;
      while (!seenIds.add(id)) {
        id = newHotwordId();
      }
      output.add(
        id == entry.id ? entry : entry.copyWith(id: id),
      );
    }
    return output;
  }

  static HotwordContextBudget composeContext({
    required List<HotwordEntry> entries,
    String manualContext = '',
    int maxBytes = localStreamContextMaxBytes,
  }) => composeHotwordContext(
    entries,
    manualContext: manualContext,
    maxBytes: maxBytes,
  );
}
