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

  /// Decodes one persisted entry.
  ///
  /// [fallbackId] replaces a missing or blank raw id so decoding the same
  /// bytes twice yields identical entries; without it a fresh id is minted.
  static HotwordEntry? tryDecode(Object? value, {String? fallbackId}) {
    if (value is! Map) return null;
    final rawId = value['id'];
    final rawTerm = value['term'];
    if (rawTerm is! String) return null;
    final term = rawTerm.trim();
    if (term.isEmpty) return null;
    final trimmedId = rawId is String ? rawId.trim() : '';
    final String id;
    if (trimmedId.isNotEmpty) {
      id = trimmedId;
    } else if (fallbackId != null && fallbackId.isNotEmpty) {
      id = fallbackId;
    } else {
      id = newHotwordId();
    }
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

/// Why a revisioned [HotwordStore.save] refused to write.
enum HotwordStoreConflictReason {
  /// The caller's expected revision no longer matches the committed revision
  /// (another save or reset happened, or nothing has been committed yet).
  staleRevision,

  /// The dictionary file on disk no longer matches the committed state this
  /// store last loaded or saved.
  diskChanged,
}

/// Raised when a revisioned [HotwordStore.save] is refused without writing.
class HotwordStoreConflictException implements Exception {
  const HotwordStoreConflictException(this.reason);

  final HotwordStoreConflictReason reason;

  @override
  String toString() => 'HotwordStoreConflictException($reason)';
}

/// Persistence and in-memory snapshot for the custom hotword dictionary.
///
/// The dictionary lives at `<Documents>/AnkerRecorder/hotwords.json` inside
/// the App sandbox. [currentEntries] is refreshed by [load]/[save]; request
/// builders call [ensureLoaded] before reading it.
class HotwordStore {
  HotwordStore._();

  static const String fileName = 'hotwords.json';
  static const String _corruptBackupSuffix = '.corrupt.bak';
  static const int _enoent = 2;

  // One zone-safe FIFO queue for every load and save. The chain is built and
  // run in the root zone so an operation started inside a widget test's
  // fake-async zone can never wedge later operations (futures only, no timers).
  static Future<void> _queue = Zone.root.run(() => Future<void>.value());
  static List<HotwordEntry> _cache = const <HotwordEntry>[];
  static List<HotwordEntry> _persistedCache = const <HotwordEntry>[];
  static bool _loaded = false;
  static bool _persistedLoaded = false;
  static bool _lastLoadCorrupt = false;
  static bool _persistedCorrupt = false;
  static String? _cacheRootKey;
  static int _mutationGeneration = 0;
  static int _revision = 0;

  static String _currentRootKey() => AppPaths.testRootKey ?? 'production';

  static void _syncRoot(String key) {
    if (_cacheRootKey != key) {
      _cache = const <HotwordEntry>[];
      _persistedCache = const <HotwordEntry>[];
      _loaded = false;
      _persistedLoaded = false;
      _lastLoadCorrupt = false;
      _persistedCorrupt = false;
      _cacheRootKey = key;
      _revision = 0;
      _mutationGeneration++;
    }
  }

  /// Monotonic revision of the committed dictionary state for the current
  /// root. Starts at 0, advances by one on every committed load that changes
  /// the persisted state and on every successful save, and resets to 0 when
  /// the root changes or [debugResetForTesting] runs.
  static int get revision {
    _syncRoot(_currentRootKey());
    return _revision;
  }

  /// Synchronous snapshot for request builders. Cleared automatically when
  /// the test root changes so suites cannot leak entries across roots.
  static List<HotwordEntry> get currentEntries {
    _syncRoot(_currentRootKey());
    return _cache;
  }

  static bool get isLoaded =>
      _loaded && _cacheRootKey == _currentRootKey();

  /// Whether the most recent load for the current root encountered a corrupt,
  /// non-regular, or unreadable `hotwords.json`.
  ///
  /// When true, [save] refuses to silently overwrite the damaged file unless
  /// `allowOverwriteCorrupt: true` is passed explicitly.
  static bool get lastLoadCorrupt {
    _syncRoot(_currentRootKey());
    return _lastLoadCorrupt;
  }

  @visibleForTesting
  static Future<void> debugDrainPendingWrites() => _queue;

  @visibleForTesting
  static void debugResetForTesting() {
    _cache = const <HotwordEntry>[];
    _persistedCache = const <HotwordEntry>[];
    _loaded = false;
    _persistedLoaded = false;
    _lastLoadCorrupt = false;
    _persistedCorrupt = false;
    _cacheRootKey = null;
    _revision = 0;
    _mutationGeneration++;
  }

  static Future<T> _enqueue<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _queue = Zone.root.run(() {
      final result = _queue.then((_) async {
        try {
          final value = await Zone.root.run(action);
          completer.complete(value);
        } catch (error, stackTrace) {
          completer.completeError(error, stackTrace);
        }
      });
      return result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    });
    return completer.future;
  }

  static Future<File> _file() => AppPaths.documentsFile(fileName);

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

  static Future<void> _backupCorrupt(File file) async {
    try {
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type != FileSystemEntityType.file) return;
      final backup = File('${file.path}$_corruptBackupSuffix');
      await file.copy(backup.path);
      debugPrint('[HotwordStore] kept damaged hotwords at ${backup.path}');
    } catch (error) {
      debugPrint('[HotwordStore] corrupt hotwords backup failed: $error');
    }
  }

  /// Classifies the dictionary file without touching in-memory state.
  ///
  /// [asLoad] keeps the load path's diagnostics and enables the best-effort
  /// corrupt backup on read/decode failures; the revisioned save's disk check
  /// runs with `asLoad: false` and stays side-effect free (no backup, no cache
  /// commit).
  static Future<({bool trusted, List<HotwordEntry> entries})> _classifyDisk(
    File file, {
    required bool asLoad,
  }) async {
    FileSystemEntityType type;
    try {
      type = await FileSystemEntity.type(file.path, followLinks: false);
    } catch (error) {
      debugPrint(
        asLoad
            ? '[HotwordStore] load stat failed: $error'
            : '[HotwordStore] disk check failed: stat ${error.runtimeType}',
      );
      return (trusted: false, entries: const <HotwordEntry>[]);
    }
    if (type == FileSystemEntityType.notFound) {
      if (await _confirmedMissing(file)) {
        return (trusted: true, entries: const <HotwordEntry>[]);
      }
      debugPrint(
        asLoad
            ? '[HotwordStore] load failed: path could not be confirmed missing '
                  '(${file.path})'
            : '[HotwordStore] disk check failed: path could not be confirmed '
                  'missing',
      );
      return (trusted: false, entries: const <HotwordEntry>[]);
    }
    if (type != FileSystemEntityType.file) {
      debugPrint(
        asLoad
            ? '[HotwordStore] load failed: path is $type, not a regular file '
                  '(${file.path})'
            : '[HotwordStore] disk check failed: path is $type, not a regular '
                  'file',
      );
      return (trusted: false, entries: const <HotwordEntry>[]);
    }
    try {
      final bytes = await file.readAsBytes();
      final text = utf8.decode(bytes);
      final rawJson = jsonDecode(text);
      if (rawJson is! Map || rawJson['entries'] is! List) {
        throw FormatException(
          'hotwords root is ${rawJson.runtimeType}, expected a JSON object '
          'with an entries list',
        );
      }
      final decoded = List<HotwordEntry>.unmodifiable(decode(rawJson));
      return (trusted: true, entries: decoded);
    } catch (error) {
      debugPrint(
        asLoad
            ? '[HotwordStore] load failed: $error'
            : '[HotwordStore] disk check failed: '
                  'read-or-decode ${error.runtimeType}',
      );
      if (asLoad) {
        await _backupCorrupt(file);
      }
      return (trusted: false, entries: const <HotwordEntry>[]);
    }
  }

  /// Loads entries from disk, reporting whether the file was trusted (`ok`)
  /// and the committed revision after the read.
  ///
  /// Every load and save runs on one serialized queue. The mutation generation
  /// is captured at call time so a read superseded by a newer save or reset
  /// never overwrites in-memory state; it returns the current snapshot and
  /// revision instead. Missing files (confirmed ENOENT) yield an empty list
  /// with `ok: true`; corrupt, non-regular, or unreadable files are copied
  /// best-effort to `hotwords.json.corrupt.bak` and yield `ok: false`
  /// ([lastLoadCorrupt]). Never throws.
  static Future<({List<HotwordEntry> entries, bool ok, int revision})>
  loadResult() {
    final key = _currentRootKey();
    _syncRoot(key);
    final generation = _mutationGeneration;
    return _enqueue(() async {
      if (_currentRootKey() != key || _cacheRootKey != key) {
        _syncRoot(_currentRootKey());
        return (
          entries: const <HotwordEntry>[],
          ok: false,
          revision: _revision,
        );
      }
      var ok = false;
      var entries = const <HotwordEntry>[];
      try {
        final file = await _file();
        final classified = await _classifyDisk(file, asLoad: true);
        ok = classified.trusted;
        entries = classified.entries;
      } catch (error) {
        debugPrint('[HotwordStore] load failed: $error');
      }
      if (_currentRootKey() != key || _cacheRootKey != key) {
        _syncRoot(_currentRootKey());
        return (entries: entries, ok: ok, revision: _revision);
      }
      if (_mutationGeneration != generation) {
        // A newer save or reset superseded this read; never overwrite `_cache`
        // with stale disk state.
        return (entries: _cache, ok: !_lastLoadCorrupt, revision: _revision);
      }
      final committedChanged =
          !_persistedLoaded ||
          (!ok) != _persistedCorrupt ||
          !listEquals(entries, decode(encode(_persistedCache)));
      _cache = entries;
      _persistedCache = entries;
      _loaded = true;
      _persistedLoaded = true;
      _lastLoadCorrupt = !ok;
      _persistedCorrupt = !ok;
      _cacheRootKey = key;
      if (committedChanged) _revision++;
      return (entries: _cache, ok: ok, revision: _revision);
    });
  }

  /// Loads entries from disk. Missing or corrupt files yield an empty list
  /// (never throw), keeping the dictionary usable while exposing corruption
  /// through [lastLoadCorrupt] and [loadResult].
  static Future<List<HotwordEntry>> load() async =>
      (await loadResult()).entries;

  /// Loads once unless the current root has not been read yet.
  static Future<List<HotwordEntry>> ensureLoaded() async {
    final key = _currentRootKey();
    _syncRoot(key);
    if (_loaded && _cacheRootKey == key) return _cache;
    return load();
  }

  /// Persists [entries] atomically and updates [currentEntries] immediately
  /// so subsequent requests use the new dictionary without a restart.
  ///
  /// When [lastLoadCorrupt] is true and [allowOverwriteCorrupt] is false, this
  /// throws a [FileSystemException] without overwriting the damaged file. If
  /// the disk write fails, [currentEntries] is rolled back to the last
  /// confirmed persisted snapshot and any temporary sibling is cleaned up.
  ///
  /// With [expectedRevision] (the [revision] returned by [loadResult] or a
  /// previous [save]) the queued write first requires a committed revision
  /// that still matches and a file on disk that still matches the committed
  /// state; otherwise it writes nothing and throws
  /// [HotwordStoreConflictException]. Returns the revision after a successful
  /// commit. Without [expectedRevision] the write replaces the file
  /// unconditionally.
  static Future<int> save(
    List<HotwordEntry> entries, {
    bool allowOverwriteCorrupt = false,
    int? expectedRevision,
  }) {
    final key = _currentRootKey();
    _syncRoot(key);
    if (_lastLoadCorrupt && !allowOverwriteCorrupt) {
      return Future<int>.error(
        const FileSystemException(
          'refusing to overwrite corrupt hotwords file',
          fileName,
        ),
      );
    }
    final copy = List<HotwordEntry>.unmodifiable(entries);
    final generation = ++_mutationGeneration;
    _cache = copy;
    _loaded = true;
    _lastLoadCorrupt = false;
    _cacheRootKey = key;
    return _enqueue(() async {
      try {
        if (_currentRootKey() != key || _cacheRootKey != key) {
          throw const HotwordStoreConflictException(
            HotwordStoreConflictReason.staleRevision,
          );
        }
        if (expectedRevision == null) {
          await _write(copy);
        } else {
          if (!_persistedLoaded ||
              expectedRevision == 0 ||
              expectedRevision != _revision) {
            throw const HotwordStoreConflictException(
              HotwordStoreConflictReason.staleRevision,
            );
          }
          ({bool trusted, List<HotwordEntry> entries}) classified;
          try {
            final file = await _file();
            classified = await _classifyDisk(file, asLoad: false);
          } catch (error) {
            debugPrint(
              '[HotwordStore] disk check failed: ${error.runtimeType}',
            );
            classified = (trusted: false, entries: const <HotwordEntry>[]);
          }
          final persistedTrusted = !_persistedCorrupt;
          final persistedNormalized = decode(encode(_persistedCache));
          if (classified.trusted != persistedTrusted ||
              !listEquals(classified.entries, persistedNormalized)) {
            throw const HotwordStoreConflictException(
              HotwordStoreConflictReason.diskChanged,
            );
          }
          if (_persistedCorrupt && !allowOverwriteCorrupt) {
            throw const FileSystemException(
              'refusing to overwrite corrupt hotwords file',
              fileName,
            );
          }
          await _write(copy);
        }
        if (_cacheRootKey == key && _currentRootKey() == key) {
          _persistedCache = copy;
          _persistedLoaded = true;
          _persistedCorrupt = false;
          _revision++;
        }
        return _revision;
      } catch (_) {
        if (_cacheRootKey == key &&
            _currentRootKey() == key &&
            _mutationGeneration == generation) {
          _cache = _persistedCache;
          _loaded = _persistedLoaded;
          _lastLoadCorrupt = _persistedCorrupt;
        }
        rethrow;
      }
    });
  }

  static Future<void> _write(List<HotwordEntry> entries) async {
    final file = await _file();
    await file.parent.create(recursive: true);
    final temporary = File('${file.path}.tmp');
    try {
      await temporary.writeAsString(
        const JsonEncoder.withIndent('  ').convert(encode(entries)),
        flush: true,
      );
      await temporary.rename(file.path);
    } catch (_) {
      try {
        if (await temporary.exists()) {
          await temporary.delete();
        }
      } catch (_) {
        // Best-effort cleanup of temp file.
      }
      rethrow;
    }
  }

  static Map<String, dynamic> encode(List<HotwordEntry> entries) =>
      <String, dynamic>{
        'version': 1,
        'entries': [
          for (final entry in entries)
            if (entry.term.trim().isNotEmpty) entry.toJson(),
        ],
      };

  /// Decodes persisted entries deterministically so identical bytes always
  /// yield equal entries: a missing id becomes `hw_missing_<index>` and a
  /// duplicate id becomes `<id>_<index>` (then `<id>_<index>_2`, `_3`, ...).
  static List<HotwordEntry> decode(Object? json) {
    if (json is! Map) return const <HotwordEntry>[];
    final raw = json['entries'];
    if (raw is! List) return const <HotwordEntry>[];
    final output = <HotwordEntry>[];
    final seenIds = <String>{};
    for (var i = 0; i < raw.length; i++) {
      final entry = HotwordEntry.tryDecode(raw[i], fallbackId: 'hw_missing_$i');
      if (entry == null) continue;
      var id = entry.id;
      if (!seenIds.add(id)) {
        final base = entry.id;
        var candidate = '${base}_$i';
        var suffix = 1;
        while (!seenIds.add(candidate)) {
          suffix++;
          candidate = '${base}_${i}_$suffix';
        }
        id = candidate;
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
