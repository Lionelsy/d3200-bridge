import '../audio/opus_sample_probe.dart';

/// Short-lived memory of failed bounded Opus probes, keyed by disk identity.
///
/// The auto-delete / WAV-cleanup paths re-decide the same files every pass.
/// Without a memory a corrupted `.opus` would be decoded again on every
/// inventory settle. The memory is deliberately *not* a permanent block:
///
/// * the key contains `path + length + mtime`, so a re-download, conversion or
///   repair (any byte or timestamp change) retries immediately;
/// * every entry expires after [ttl] (5 min by default);
/// * [maxEntries] bounds the map.
///
/// [OpusSampleVerdict.unavailable] is not stored per file: libopus availability
/// is process-wide, so it only arms a short [unavailableBackoff] and clears on
/// the next successful probe.
class OpusSampleMemory {
  OpusSampleMemory({
    DateTime Function()? now,
    this.ttl = const Duration(minutes: 5),
    this.maxEntries = 64,
    this.unavailableBackoff = const Duration(seconds: 30),
  }) : _now = now ?? DateTime.now;

  final DateTime Function() _now;
  final Duration ttl;
  final int maxEntries;
  final Duration unavailableBackoff;

  final Map<String, _OpusSampleFailure> _failures = {};
  DateTime? _unavailableUntil;

  /// Number of remembered file failures (for tests and diagnostics).
  int get length => _failures.length;

  /// Identity of the bytes the verdict was produced for.
  static String keyFor({
    required int fileId,
    required String path,
    required int length,
    required int mtimeMs,
  }) => '$fileId|$path|$length|$mtimeMs';

  /// The remembered failure for exactly these bytes, or null when the file
  /// changed, never failed, or the entry expired.
  OpusSampleVerdict? failureFor({
    required int fileId,
    required String path,
    required int length,
    required int mtimeMs,
  }) {
    final key = keyFor(
      fileId: fileId,
      path: path,
      length: length,
      mtimeMs: mtimeMs,
    );
    final entry = _failures[key];
    if (entry == null) return null;
    if (_now().difference(entry.recordedAt) >= ttl) {
      _failures.remove(key);
      return null;
    }
    return entry.verdict;
  }

  /// True while a libopus-unavailable verdict is still backing off.
  bool get unavailableBackoffActive {
    final until = _unavailableUntil;
    return until != null && _now().isBefore(until);
  }

  void rememberFailure({
    required int fileId,
    required String path,
    required int length,
    required int mtimeMs,
    required OpusSampleVerdict verdict,
  }) {
    if (verdict == OpusSampleVerdict.ok ||
        verdict == OpusSampleVerdict.unavailable) {
      return;
    }
    _pruneExpired();
    final key = keyFor(
      fileId: fileId,
      path: path,
      length: length,
      mtimeMs: mtimeMs,
    );
    _failures.remove(key);
    while (_failures.length >= maxEntries) {
      _failures.remove(_failures.keys.first);
    }
    _failures[key] = _OpusSampleFailure(verdict: verdict, recordedAt: _now());
  }

  void rememberUnavailable() {
    _unavailableUntil = _now().add(unavailableBackoff);
  }

  void clearUnavailableBackoff() {
    _unavailableUntil = null;
  }

  void forget({
    required int fileId,
    required String path,
    required int length,
    required int mtimeMs,
  }) {
    _failures.remove(
      keyFor(fileId: fileId, path: path, length: length, mtimeMs: mtimeMs),
    );
  }

  void clear() {
    _failures.clear();
    _unavailableUntil = null;
  }

  void _pruneExpired() {
    final now = _now();
    _failures.removeWhere(
      (_, entry) => now.difference(entry.recordedAt) >= ttl,
    );
  }
}

class _OpusSampleFailure {
  const _OpusSampleFailure({required this.verdict, required this.recordedAt});

  final OpusSampleVerdict verdict;
  final DateTime recordedAt;
}
