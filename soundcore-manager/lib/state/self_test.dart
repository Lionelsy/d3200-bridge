import 'dart:async';

import 'package:flutter/foundation.dart';

import '../audio/live_level_meter.dart';
import '../ble/realtime_stream.dart';

/// Where the local self-test currently is.
enum SelfTestPhase {
  idle,
  starting,
  waiting,
  recording,
  stopping,
  done,
  failed,
}

/// What the measured input sounded like.
enum SelfTestVerdict { none, ok, tooQuiet, clipping }

/// Why a self-test did not produce a verdict.
enum SelfTestFailure {
  none,
  startRefused,
  startTimeout,
  noSignal,
  interrupted,
  superseded,
  stopTimeout,
  disconnected,
  error,
}

/// Immutable snapshot published by [SelfTestRunner.state].
@immutable
class SelfTestState {
  const SelfTestState({
    this.phase = SelfTestPhase.idle,
    this.verdict = SelfTestVerdict.none,
    this.failure = SelfTestFailure.none,
    this.maxRmsDb = LiveLevel.floorDb,
    this.maxPeakDb = LiveLevel.floorDb,
  });

  final SelfTestPhase phase;
  final SelfTestVerdict verdict;
  final SelfTestFailure failure;

  /// Loudest RMS reading of the measured window, published only in `done`.
  final double maxRmsDb;

  /// Loudest peak reading of the measured window, published only in `done`.
  final double maxPeakDb;

  /// True while the self-test owns (or is trying to own) a take.
  bool get running =>
      phase == SelfTestPhase.starting ||
      phase == SelfTestPhase.waiting ||
      phase == SelfTestPhase.recording ||
      phase == SelfTestPhase.stopping;

  @override
  bool operator ==(Object other) =>
      other is SelfTestState &&
      other.phase == phase &&
      other.verdict == verdict &&
      other.failure == failure &&
      other.maxRmsDb == maxRmsDb &&
      other.maxPeakDb == maxPeakDb;

  @override
  int get hashCode => Object.hash(phase, verdict, failure, maxRmsDb, maxPeakDb);

  @override
  String toString() =>
      'SelfTestState(phase: $phase, verdict: $verdict, failure: $failure, '
      'maxRmsDb: $maxRmsDb, maxPeakDb: $maxPeakDb)';
}

/// Controller-owned state machine for the local 「试音自检」.
///
/// The settings page only opens a dialog; this runner lives as long as the
/// controller, so a recycled settings row or a tab switch cannot lose the
/// state. It starts an **ordinary App take** and never guesses a token:
/// [onTakeToken] receives the token the controller minted for this run's own
/// start attempt (identified by an opaque attempt id), so a queued self-test
/// that a normal start takes over can never stop the user's take.
///
/// Timers: 12 s start, 8 s no-signal, 3 s measurement (anchored on the first
/// non-silent 100 ms window, never on the optimistic `recording == true`), and
/// 12 s stop.
class SelfTestRunner {
  SelfTestRunner({
    required Future<bool> Function(int attempt) start,
    required this.stopTake,
    required this.cancelQueuedStart,
    required this.meter,
    this.onStartTimeout,
  }) : _startTake = start;

  /// Starts a take for [attempt] and reports whether the press was accepted.
  final Future<bool> Function(int attempt) _startTake;

  /// Stops the self-test's own take. Must be a no-op unless the controller
  /// still owns [takeToken].
  final Future<void> Function(int attempt, int takeToken) stopTake;

  /// Drops a queued start that belongs to [attempt]; true when it was found.
  final bool Function(int attempt) cancelQueuedStart;

  /// Called when the start window closes before a token was proven: the
  /// in-flight controller start for [attempt] must abandon any late `01` /
  /// token registration. Optional for direct/test constructions.
  final void Function(int attempt)? onStartTimeout;

  /// The narrow level signal the controller feeds from the realtime path.
  final LiveLevelMeter meter;

  static const Duration measureWindow = Duration(seconds: 3);
  static const Duration startTimeout = Duration(seconds: 12);
  static const Duration noSignalTimeout = Duration(seconds: 8);
  static const Duration stopTimeout = Duration(seconds: 12);

  /// A window quieter than this is “no signal” for measurement purposes.
  static const double noSignalDb = -60;

  /// Below both thresholds the take is classified as too quiet.
  static const double tooQuietRmsDb = -45;
  static const double tooQuietPeakDb = -30;

  /// A peak at or above this level is clipped.
  static const double clippingPeakDb = -1;

  final ValueNotifier<SelfTestState> _state = ValueNotifier(
    const SelfTestState(),
  );

  ValueListenable<SelfTestState> get state => _state;

  int _attemptSeq = 0;
  int? _attempt;
  int? _expectedToken;
  int? _stopSentToken;
  bool _cancelRequested = false;
  bool _disposed = false;
  SelfTestVerdict _measuredVerdict = SelfTestVerdict.none;
  double _maxRmsDb = LiveLevel.floorDb;
  double _maxPeakDb = LiveLevel.floorDb;

  Timer? _startTimer;
  Timer? _noSignalTimer;
  Timer? _measureTimer;
  Timer? _stopTimer;

  /// The controller decodes for the level while the runner needs windows.
  bool get needsLevel =>
      _state.value.phase == SelfTestPhase.starting ||
      _state.value.phase == SelfTestPhase.waiting ||
      _state.value.phase == SelfTestPhase.recording;

  @visibleForTesting
  int? get debugAttempt => _attempt;

  @visibleForTesting
  bool get debugHasActiveTimer =>
      _startTimer != null ||
      _noSignalTimer != null ||
      _measureTimer != null ||
      _stopTimer != null;

  /// Presses 「开始试音」. No-op while a run is already in flight.
  Future<void> start() async {
    if (_disposed || _state.value.running) return;
    final attempt = ++_attemptSeq;
    _attempt = attempt;
    _expectedToken = null;
    _stopSentToken = null;
    _cancelRequested = false;
    _measuredVerdict = SelfTestVerdict.none;
    _maxRmsDb = LiveLevel.floorDb;
    _maxPeakDb = LiveLevel.floorDb;
    meter.reset();
    meter.addListener(_onLevel);
    _startTimer?.cancel();
    _startTimer = Timer(startTimeout, _onStartTimeout);
    _publish(SelfTestPhase.starting);
    final ok = await _startTake(attempt);
    // A timeout/disconnect may have ended this run while the start was in
    // flight; its late answer must not revive it.
    if (_disposed || _attempt != attempt) return;
    if (!ok) {
      if (_cancelRequested) {
        _finish(SelfTestVerdict.none);
      } else {
        _fail(SelfTestFailure.startRefused);
      }
      return;
    }
    if (_cancelRequested) {
      _requestStop();
      return;
    }
    if (_state.value.phase == SelfTestPhase.starting) {
      _publish(SelfTestPhase.waiting);
    }
  }

  /// Presses 「取消」/ closes the dialog: stop only a take we can prove ours.
  Future<void> cancel() async {
    if (_disposed) return;
    final phase = _state.value.phase;
    if (!_state.value.running || phase == SelfTestPhase.stopping) return;
    _cancelRequested = true;
    _requestStop();
  }

  /// The controller minted [takeToken] for this run's own start attempt.
  ///
  /// Ignored unless the runner is still in `starting`/`waiting` *and* the
  /// attempt id matches, so a normal recording's token can never be adopted.
  void onTakeToken(int takeToken, {required int attempt}) {
    if (_disposed) return;
    final phase = _state.value.phase;
    if (phase != SelfTestPhase.starting && phase != SelfTestPhase.waiting) {
      return;
    }
    if (_attempt != attempt) return;
    if (_expectedToken != null) return;
    _expectedToken = takeToken;
    _startTimer?.cancel();
    _startTimer = null;
    _noSignalTimer?.cancel();
    _noSignalTimer = Timer(noSignalTimeout, _onNoSignal);
    if (phase == SelfTestPhase.starting) _publish(SelfTestPhase.waiting);
    if (_cancelRequested) {
      // Never re-enter the start flow synchronously: this callback runs inside
      // `_startRecordCheckedInner`.
      scheduleMicrotask(() {
        if (!_disposed) _requestStop();
      });
    }
  }

  /// A take boundary (a new live session / device token) was observed.
  void onTakeBoundary(int? takeToken) {
    if (_disposed) return;
    final expected = _expectedToken;
    // Before the token arrives the self-test's own `_resetTakeScopedLatches`
    // is the only boundary there is; it must not fail the run.
    if (expected == null) return;
    if (takeToken == expected) return;
    if (_state.value.phase == SelfTestPhase.stopping) return;
    // The boundary names another take. This run owns `expected`, and stopping
    // it here would cut off whatever the user is recording now.
    _expectedToken = null;
    _fail(SelfTestFailure.interrupted, stopTake: false);
  }

  /// The controller dropped the queued start that belonged to [attempt].
  void onAttemptAbandoned(int attempt) {
    if (_disposed || _attempt != attempt) return;
    final phase = _state.value.phase;
    if (!_state.value.running || phase == SelfTestPhase.stopping) return;
    // Nothing was ever sent for this attempt (a queued start owns no take), so
    // there is nothing to stop.
    _expectedToken = null;
    if (_cancelRequested) {
      _finish(SelfTestVerdict.none);
    } else {
      _fail(SelfTestFailure.superseded, stopTake: false);
    }
  }

  /// The controller's queued start for [attempt] failed to run.
  void onStartFailed(int attempt) {
    if (_disposed || _attempt != attempt) return;
    if (_expectedToken != null) return;
    if (_cancelRequested) {
      _finish(SelfTestVerdict.none);
    } else {
      _fail(SelfTestFailure.startRefused);
    }
  }

  /// The realtime transport state changed.
  void onRealtimeState(RealtimeStreamState s) {
    if (_disposed || !_state.value.running) return;
    final expected = _expectedToken;
    if (s.active) {
      // An active edge only confirms our own take; it never starts a timer.
      // Any other take becoming active is none of this run's business.
      return;
    }
    if (expected == null) return;
    if (s.takeToken != null && s.takeToken != expected) return;
    final phase = _state.value.phase;
    if (phase == SelfTestPhase.stopping) {
      _finish(_measuredVerdict);
    } else if (phase == SelfTestPhase.recording) {
      // The transport ended before the 3 s window did; there is nothing left
      // to stop.
      _fail(SelfTestFailure.interrupted, stopTake: false);
    } else {
      _fail(SelfTestFailure.noSignal);
    }
  }

  /// The BLE link went away: fail closed and leave no timer behind.
  void onDisconnected() {
    if (_disposed || !_state.value.running) return;
    _fail(SelfTestFailure.disconnected, stopTake: false);
  }

  /// Best-effort stop when the controller is disposed.
  ///
  /// Only the callback is guaranteed; whether the BLE `0x18/82 00` actually
  /// reaches the device before the process exits is *not* promised (the wire
  /// may already be disposed).
  void bestEffortStopBeforeDispose() {
    if (_disposed) return;
    if (_state.value.running) _requestStop();
    _cleanup();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _cleanup();
    _state.dispose();
  }

  // ── internals ────────────────────────────────────────────────────────

  void _onStartTimeout() {
    _startTimer = null;
    if (_disposed || !_state.value.running) return;
    final attempt = _attempt;
    // No token means no take was proven ours; nothing to stop. Tell the
    // controller to abandon any in-flight start before failing the run.
    if (attempt != null) onStartTimeout?.call(attempt);
    _fail(SelfTestFailure.startTimeout);
  }

  void _onNoSignal() {
    _noSignalTimer = null;
    if (_disposed || _state.value.phase != SelfTestPhase.waiting) return;
    _fail(SelfTestFailure.noSignal);
  }

  void _onStopTimeout() {
    _stopTimer = null;
    if (_disposed || _state.value.phase != SelfTestPhase.stopping) return;
    // `_stopSentToken` already owns this token; the retry must not repeat it.
    _fail(SelfTestFailure.stopTimeout);
  }

  void _onLevel() {
    if (_disposed || _expectedToken == null || !_state.value.running) return;
    final LiveLevel level = meter.value;
    if (level.rmsDb <= noSignalDb) return;
    _noSignalTimer?.cancel();
    _noSignalTimer = null;
    final phase = _state.value.phase;
    if (phase == SelfTestPhase.waiting) {
      // The 3 s window is anchored on the first real audio window, not on the
      // optimistic `recording == true` (the device→App path adds ~1–1.5 s and
      // the start flow itself can take seconds). That first window is measured
      // too: a very short run may only deliver this one.
      _publish(SelfTestPhase.recording);
      _maxRmsDb = level.rmsDb;
      _maxPeakDb = level.peakDb;
      _measureTimer?.cancel();
      _measureTimer = Timer(measureWindow, _onMeasureDone);
    } else if (phase == SelfTestPhase.recording) {
      if (level.rmsDb > _maxRmsDb) _maxRmsDb = level.rmsDb;
      if (level.peakDb > _maxPeakDb) _maxPeakDb = level.peakDb;
    }
  }

  void _onMeasureDone() {
    _measureTimer = null;
    if (_disposed || _state.value.phase != SelfTestPhase.recording) return;
    if (_maxPeakDb >= clippingPeakDb) {
      _measuredVerdict = SelfTestVerdict.clipping;
    } else if (_maxRmsDb < tooQuietRmsDb && _maxPeakDb < tooQuietPeakDb) {
      _measuredVerdict = SelfTestVerdict.tooQuiet;
    } else {
      _measuredVerdict = SelfTestVerdict.ok;
    }
    _requestStop();
  }

  /// Stops the run's own take, or drops its queued start when no token exists.
  void _requestStop() {
    if (_disposed) return;
    final attempt = _attempt;
    if (attempt == null) return;
    final token = _expectedToken;
    if (token != null) {
      if (_stopSentToken == token) return;
      _stopSentToken = token;
      _publish(SelfTestPhase.stopping);
      // The measurement is over: stop decoding for a level nobody reads.
      meter.removeListener(_onLevel);
      _stopTimer?.cancel();
      _stopTimer = Timer(stopTimeout, _onStopTimeout);
      unawaited(stopTake(attempt, token));
      return;
    }
    if (cancelQueuedStart(attempt)) {
      _finish(SelfTestVerdict.none);
    }
    // Otherwise the start is still in flight; its return (or the token) will
    // call `_requestStop` again. `startTimeout` bounds the wait.
  }

  void _publish(SelfTestPhase phase) {
    if (_disposed) return;
    _state.value = SelfTestState(phase: phase);
  }

  void _finish(SelfTestVerdict verdict) {
    if (_disposed) return;
    _cleanup();
    _attempt = null;
    _expectedToken = null;
    _state.value = SelfTestState(
      phase: SelfTestPhase.done,
      verdict: verdict,
      maxRmsDb: _maxRmsDb,
      maxPeakDb: _maxPeakDb,
    );
  }

  /// Ends the run in `failed`; [stopTake] is false when the take is already
  /// gone or never belonged to this run.
  void _fail(SelfTestFailure failure, {bool stopTake = true}) {
    if (_disposed) return;
    final attempt = _attempt;
    final token = _expectedToken;
    _attempt = null;
    _expectedToken = null;
    _cleanup();
    _state.value = SelfTestState(phase: SelfTestPhase.failed, failure: failure);
    if (stopTake &&
        attempt != null &&
        token != null &&
        _stopSentToken != token) {
      // Best effort: the controller re-checks that it still owns the token.
      _stopSentToken = token;
      unawaited(this.stopTake(attempt, token));
    }
  }

  void _cleanup() {
    _startTimer?.cancel();
    _startTimer = null;
    _noSignalTimer?.cancel();
    _noSignalTimer = null;
    _measureTimer?.cancel();
    _measureTimer = null;
    _stopTimer?.cancel();
    _stopTimer = null;
    meter.removeListener(_onLevel);
  }
}
