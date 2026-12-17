// The private fields keep the public named parameters readable; naming them
// `_source`/`_sink` would leak underscore names into the API.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../state/menu_bar_snapshot.dart';

/// Delivers one encoded snapshot to the native menu.
typedef MenuBarSnapshotSink =
    Future<void> Function(Map<String, Object?> json);

/// Structural equality for two snapshot payloads.
///
/// Maps compare by key set and value, not by insertion order: the same content
/// with re-ordered keys is the same payload, which an encoded string cannot
/// express. Lists compare element by element; every other value must share its
/// runtime type and be `==`, so `1` and `1.0` stay different exactly as they
/// are in JSON.
bool _payloadEquals(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a is Map<Object?, Object?> && b is Map<Object?, Object?>) {
    if (a.length != b.length) return false;
    for (final key in a.keys) {
      if (!b.containsKey(key)) return false;
      if (!_payloadEquals(a[key], b[key])) return false;
    }
    return true;
  }
  if (a is List<Object?> && b is List<Object?>) {
    if (a.length != b.length) return false;
    for (var index = 0; index < a.length; index++) {
      if (!_payloadEquals(a[index], b[index])) return false;
    }
    return true;
  }
  return a.runtimeType == b.runtimeType && a == b;
}

/// Throttles controller state into `updateSnapshot` calls.
///
/// The presenter owns no `MethodChannel`: [main.dart] injects the sink. It is
/// deliberately lossless — a change that arrives while a push is in flight is
/// remembered in `_pending` and pushed again from the in-flight `finally`, so
/// the native menu can never be left on a stale state.
class MenuBarPresenter {
  MenuBarPresenter({
    required Listenable source,
    required MenuBarSnapshot Function() snapshot,
    required MenuBarSnapshotSink sink,
    Duration throttle = const Duration(milliseconds: 200),
  }) : _source = source,
       _snapshot = snapshot,
       _sink = sink,
       _throttle = throttle;

  final Listenable _source;
  final MenuBarSnapshot Function() _snapshot;
  final MenuBarSnapshotSink _sink;
  final Duration _throttle;

  static const Duration _clockInterval = Duration(seconds: 1);

  bool _started = false;
  bool _disposed = false;
  Timer? _throttleTimer;
  Timer? _retryTimer;
  Timer? _clockTimer;
  bool _inFlight = false;
  bool _pending = false;
  int _changeRevision = 0;
  int _retries = 0;
  /// The last payload the sink accepted. Compared structurally, never as an
  /// encoded string, so a key-order-only difference is not a new state.
  Map<String, Object?>? _lastDelivered;
  Future<void>? _inFlightFuture;

  /// Starts listening and pushes the current snapshot immediately (attempt 1).
  /// Idempotent: a second call neither re-adds the listener nor pushes again.
  void start() {
    if (_started || _disposed) return;
    _started = true;
    _source.addListener(_onChange);
    unawaited(_emit());
  }

  void _onChange() {
    if (_disposed) return;
    _pending = true;
    _changeRevision++;
    _retries = 0;
    // An in-flight push (or an armed throttle timer) already owns the tail.
    if (_inFlight || _throttleTimer != null) return;
    _scheduleThrottle();
  }

  void _scheduleThrottle() {
    if (_disposed || _throttleTimer != null) return;
    _throttleTimer = Timer(_throttle, () {
      _throttleTimer = null;
      unawaited(_emit());
    });
  }

  void _cancelThrottle() {
    _throttleTimer?.cancel();
    _throttleTimer = null;
  }

  /// Keeps the elapsed clock moving while a take is live.
  ///
  /// Controller notifications are state edges, so a quiet take would freeze
  /// «已录 mm:ss». The timer lives here (not in the controller) and every tick
  /// re-reads the snapshot, which also lets a stop cancel it without relying on
  /// a final notification.
  void _syncClock({required bool live}) {
    if (!live) {
      _clockTimer?.cancel();
      _clockTimer = null;
      return;
    }
    _clockTimer ??= Timer.periodic(_clockInterval, (_) => _onClockTick());
  }

  /// A tick only re-reads the snapshot; a state change still owns the
  /// throttle/retry tail and must not be raced by the clock.
  void _onClockTick() {
    if (_disposed) return;
    if (_inFlight || _throttleTimer != null || _retryTimer != null) return;
    unawaited(_emit());
  }

  Future<void> _emit() async {
    if (_disposed) return;
    if (_inFlight) {
      // Never drop a change: the running attempt re-schedules the tail.
      _pending = true;
      return;
    }
    _inFlight = true;
    final attempt = _attemptDelivery();
    _inFlightFuture = attempt;
    try {
      await attempt;
    } finally {
      _inFlight = false;
      if (identical(_inFlightFuture, attempt)) _inFlightFuture = null;
      if (_pending && !_disposed) {
        _pending = false;
        _scheduleThrottle();
      }
    }
  }

  Future<void> _attemptDelivery() async {
    final revision = _changeRevision;
    Map<String, Object?> json;
    try {
      final snapshot = _snapshot();
      _syncClock(live: snapshot.recording || snapshot.paused);
      json = snapshot.toJson();
    } catch (error) {
      debugPrint('[MenuBar] snapshot push failed: $error');
      _settlePending(revision);
      _scheduleRetry();
      return;
    }
    // Only the last *delivered* payload suppresses a push; a failed attempt
    // leaves `_lastDelivered` untouched so the retry re-sends (a fresh
    // snapshot, not a replay). The comparison is structural, so the same
    // content with a different key order is not pushed again.
    if (_payloadEquals(json, _lastDelivered)) {
      _settlePending(revision);
      _retries = 0;
      _retryTimer?.cancel();
      _retryTimer = null;
      return;
    }
    try {
      await _sink(json);
      // Held as the delivered baseline: the sink (and the channel encoder it
      // feeds) must not mutate the map in place.
      _lastDelivered = json;
      _retries = 0;
      _settlePending(revision);
      _retryTimer?.cancel();
      _retryTimer = null;
    } catch (error) {
      debugPrint('[MenuBar] snapshot push failed: $error');
      // This attempt already covered the change that scheduled it; only the
      // 500 ms retry timer owns the next try. A change during `await _sink`
      // keeps `_pending`, and the in-flight `finally` pushes it.
      _settlePending(revision);
      _scheduleRetry();
    }
  }

  /// Clears `_pending` only if no state change arrived since [revision].
  /// Clearing it unconditionally used to lose changes that landed while a
  /// push was in flight.
  void _settlePending(int revision) {
    if (revision == _changeRevision) _pending = false;
  }

  /// First attempt + at most three retries at fixed 500 ms steps
  /// (0 / 500 / 1000 / 1500 ms), then wait for the next state change. During a
  /// live take the 1 Hz clock still ticks, so a permanently failing sink is
  /// retried by that clock at most once per second (never at 50 Hz).
  void _scheduleRetry() {
    if (_disposed || _retries >= 3) return;
    _retries++;
    _retryTimer?.cancel();
    _retryTimer = Timer(const Duration(milliseconds: 500), () {
      _retryTimer = null;
      unawaited(_emit());
    });
  }

  /// Pushes the latest snapshot now (tests / before shutdown). Waits for an
  /// in-flight push first, then re-checks once if that push left a tail.
  Future<void> flush() async {
    _cancelThrottle();
    if (_disposed) return;
    final inFlight = _inFlightFuture;
    if (inFlight != null) {
      try {
        await inFlight;
      } catch (_) {
        // The attempt logs its own failure; flush still pushes the latest.
      }
      _cancelThrottle();
    }
    await _emit();
    if (_pending && !_disposed) {
      _cancelThrottle();
      await _emit();
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (_started) _source.removeListener(_onChange);
    _cancelThrottle();
    _retryTimer?.cancel();
    _retryTimer = null;
    _clockTimer?.cancel();
    _clockTimer = null;
  }
}
