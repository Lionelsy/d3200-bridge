// The adapter stores private fields, so its constructor cannot use public
// initializing formals without exposing underscore-prefixed parameter names.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';

import 'package:flutter/foundation.dart';

/// The shutdown flow only depends on this narrow view of the recorder.
///
/// The real `RecorderController` binds TCP 17890 from its constructor, so unit
/// tests must never instantiate it; they provide a fake [ShutdownTarget]
/// instead. Everything here is wired with tear-offs in `main.dart`.
abstract interface class ShutdownTarget {
  /// True while the device still holds a take open (recording or paused).
  bool get isRecordingOrPaused;

  /// Send `0x18/0x82 payload 00` and suppress device-side deletes.
  Future<void> stopRecording();

  /// Leave BLE without letting the reconnect path scan again.
  Future<void> disconnect();

  /// Fast hotspot shutdown hook: disconnect immediately if still on the
  /// device hotspot. The journal is kept for the next launch.
  Future<void> leaveDeviceHotspot();

  /// Wait until [isRecordingOrPaused] clears.
  ///
  /// Returns `true` when the cleared state was observed before [timeout],
  /// `false` when the wait ended without observing it.
  Future<bool> waitUntilStopped(Duration timeout);
}

/// What the coordinator actually did. Kept for logging and for tests; it is
/// never used to gate termination (a failed cleanup must not block quitting).
@immutable
class ShutdownOutcome {
  const ShutdownOutcome({
    required this.wasRecordingOrPaused,
    required this.stopRequested,
    required this.stopConfirmed,
    required this.timedOut,
    required this.errors,
    required this.elapsed,
  });

  final bool wasRecordingOrPaused;
  final bool stopRequested;

  /// True only when the stop was requested *and* the cleared state was
  /// observed before the wait budget ran out.
  final bool stopConfirmed;

  /// Names of steps that hit their time cap (`stop`, `wait`, `disconnect`,
  /// `hotspot`, `bridge`, `asr`); a step reported as not cleared is also listed.
  final List<String> timedOut;

  /// `name: error` entries for steps that threw.
  final List<String> errors;

  final Duration elapsed;

  bool get ok => timedOut.isEmpty && errors.isEmpty;

  String get summary =>
      '[Shutdown] wasRecording=$wasRecordingOrPaused '
      'stopRequested=$stopRequested stopConfirmed=$stopConfirmed '
      'elapsed=${elapsed.inMilliseconds}ms '
      'timedOut=$timedOut errors=$errors';
}

/// Runs the end-of-session sequence once, in a fixed order:
/// stop record → wait for the state to clear → disconnect → stop bridge.
///
/// Every step is time-capped and every failure is recorded and skipped over;
/// the sequence never throws, so the native side can always reply `true`.
class AppShutdownCoordinator {
  AppShutdownCoordinator({
    required this.target,
    required this.stopBridge,
    this.log,
    this.totalBudget = const Duration(milliseconds: 2600),
    this.maxStopWait = const Duration(seconds: 2),
    this.stopCap = const Duration(milliseconds: 500),
    this.disconnectCap = const Duration(milliseconds: 300),
    this.hotspotCap = const Duration(milliseconds: 300),
    this.bridgeCap = const Duration(milliseconds: 350),
    this.reserve = const Duration(milliseconds: 1300),
    this.stopAsr,
  });

  /// Method sent by `applicationShouldTerminate` on the native side.
  static const String shutdownMethod = 'prepareForTermination';

  final ShutdownTarget target;
  final Future<void> Function() stopBridge;

  /// Optional ASR service teardown. Null in tests that don't own the service;
  /// production wires `AsrService.instance.stop`.
  final Future<void> Function()? stopAsr;
  final void Function(String message)? log;

  /// Hard budget for the whole sequence. The native hook waits 3 s.
  final Duration totalBudget;

  /// Upper bound for observing `recording|paused` clearing after a stop.
  final Duration maxStopWait;

  final Duration stopCap;
  final Duration disconnectCap;
  final Duration hotspotCap;
  final Duration bridgeCap;

  /// Time kept back for disconnect + hotspot + bridge + ASR when sizing the
  /// stop wait.
  ///
  /// Must cover `disconnectCap + hotspotCap + bridgeCap` and the ASR step,
  /// which is capped with `bridgeCap` too: each of those steps still has to
  /// run after the wait and must not be squeezed out of the total budget.
  final Duration reserve;

  Future<ShutdownOutcome>? _finished;

  /// Executes the sequence at most once; concurrent/repeat callers share the
  /// same future (and therefore the same side effects).
  Future<ShutdownOutcome> run() => _finished ??= _execute();

  /// Production entry point used by the MethodChannel and the lifecycle
  /// listener. Always resolves to `true`: cleanup failures must not leave the
  /// native side waiting (it replies `true` on its own timeout anyway).
  Future<bool> handleShutdownCall() async {
    try {
      await run();
    } catch (error) {
      // `run()` should never throw; keep the last-resort guard anyway.
      log?.call('[Shutdown] fatal: $error');
    }
    return true;
  }

  Future<ShutdownOutcome> _execute() async {
    final stopwatch = Stopwatch()..start();
    final timedOut = <String>[];
    final errors = <String>[];

    bool probe() {
      try {
        return target.isRecordingOrPaused;
      } catch (error) {
        // A probe failure is safer treated as "still recording": a redundant
        // stop is harmless (stopRecord() self-guards), a missing one is not.
        log?.call('[Shutdown] probe failed: $error; assuming recording');
        return true;
      }
    }

    Duration remaining() {
      final left = totalBudget - stopwatch.elapsed;
      return left.isNegative ? Duration.zero : left;
    }

    Duration capped(Duration stepCap) {
      final left = remaining();
      return stepCap < left ? stepCap : left;
    }

    final wasRecording = probe();
    var stopRequested = false;
    var stopConfirmed = false;

    if (wasRecording) {
      stopRequested = true;
      await _step(
        'stop',
        capped(stopCap),
        () async {
          await target.stopRecording();
          return true;
        },
        timedOut: timedOut,
        errors: errors,
      );
      // Keep enough room for disconnect + bridge before waiting on the state.
      final waitLeft = remaining() - reserve;
      final waitCap = waitLeft.isNegative
          ? Duration.zero
          : (maxStopWait < waitLeft ? maxStopWait : waitLeft);
      final waitResult = await _step(
        'wait',
        waitCap,
        () => target.waitUntilStopped(waitCap),
        timedOut: timedOut,
        errors: errors,
      );
      if (waitResult == _StepResult.returnedFalse) {
        // The target finished waiting without observing the cleared state.
        timedOut.add('wait');
        log?.call(
          '[Shutdown] wait: state did not clear within '
          '${waitCap.inMilliseconds}ms',
        );
      }
      // Only the wait's observation decides whether the take was actually
      // closed; a stop step that timed out or threw was already recorded.
      final stopped = waitResult == _StepResult.returnedTrue;
      // Re-probe: the wait may have returned before the controller applied
      // the status-0 frame.
      stopConfirmed = stopped && !probe();
    }

    await _step(
      'disconnect',
      capped(disconnectCap),
      () async {
        await target.disconnect();
        return true;
      },
      timedOut: timedOut,
      errors: errors,
    );

    await _step(
      'hotspot',
      capped(hotspotCap),
      () async {
        await target.leaveDeviceHotspot();
        return true;
      },
      timedOut: timedOut,
      errors: errors,
    );

    await _step(
      'bridge',
      capped(bridgeCap),
      () async {
        await stopBridge();
        return true;
      },
      timedOut: timedOut,
      errors: errors,
    );

    final stopAsr = this.stopAsr;
    if (stopAsr != null) {
      await _step(
        'asr',
        capped(bridgeCap),
        () async {
          await stopAsr();
          return true;
        },
        timedOut: timedOut,
        errors: errors,
      );
    }

    stopwatch.stop();
    final outcome = ShutdownOutcome(
      wasRecordingOrPaused: wasRecording,
      stopRequested: stopRequested,
      stopConfirmed: stopConfirmed,
      timedOut: List<String>.unmodifiable(timedOut),
      errors: List<String>.unmodifiable(errors),
      elapsed: stopwatch.elapsed,
    );
    log?.call(outcome.summary);
    return outcome;
  }

  /// Runs one step with a cap. Never throws; a late timer or a future that
  /// completes after the cap only finds an already-completed [Completer].
  Future<_StepResult> _step(
    String name,
    Duration cap,
    Future<bool> Function() operation, {
    required List<String> timedOut,
    required List<String> errors,
  }) async {
    final completer = Completer<_StepResult>();
    final timer = Timer(cap, () {
      if (completer.isCompleted) return;
      timedOut.add(name);
      log?.call('[Shutdown] $name timed out after ${cap.inMilliseconds}ms');
      completer.complete(_StepResult.timedOut);
    });

    Future<bool> pending;
    try {
      pending = operation();
    } catch (error) {
      timer.cancel();
      errors.add('$name: $error');
      log?.call('[Shutdown] $name failed: $error');
      return _StepResult.failed;
    }

    pending.then(
      (ok) {
        if (completer.isCompleted) return;
        timer.cancel();
        completer.complete(
          ok ? _StepResult.returnedTrue : _StepResult.returnedFalse,
        );
      },
      onError: (Object error, StackTrace _) {
        if (completer.isCompleted) return;
        timer.cancel();
        errors.add('$name: $error');
        log?.call('[Shutdown] $name failed: $error');
        completer.complete(_StepResult.failed);
      },
    );

    final result = await completer.future;
    // Harmless when the timer already fired; keeps the zone timer-free on the
    // normal path.
    timer.cancel();
    return result;
  }
}

/// Adapter around the existing `RecorderController` public API.
///
/// This is the only place that knows the controller's member names; the
/// coordinator stays controller-agnostic. `recorder_controller.dart` is not
/// modified.
class RecorderShutdownTarget implements ShutdownTarget {
  RecorderShutdownTarget({
    required bool Function() isRecordingOrPaused,
    required Future<void> Function() stopRecord,
    required Future<void> Function() disconnect,
    required Future<void> Function() stopScan,
    required void Function() enterConnectingPhase,
    required bool Function() isConnected,
    required Listenable changes,
    required bool Function() autoDeleteEnabled,
    required void Function(bool enabled) setAutoDeleteEnabled,
    Future<void> Function()? leaveDeviceHotspot,
    void Function(String message)? log,
  }) : _isRecordingOrPaused = isRecordingOrPaused,
       _stopRecord = stopRecord,
       _disconnect = disconnect,
       _stopScan = stopScan,
       _enterConnectingPhase = enterConnectingPhase,
       _isConnected = isConnected,
       _changes = changes,
       _autoDeleteEnabled = autoDeleteEnabled,
       _setAutoDeleteEnabled = setAutoDeleteEnabled,
       _leaveDeviceHotspot = leaveDeviceHotspot,
       _log = log;

  final bool Function() _isRecordingOrPaused;
  final Future<void> Function() _stopRecord;
  final Future<void> Function() _disconnect;
  final Future<void> Function() _stopScan;
  final void Function() _enterConnectingPhase;
  final bool Function() _isConnected;
  final Listenable _changes;
  final bool Function() _autoDeleteEnabled;
  final void Function(bool enabled) _setAutoDeleteEnabled;
  final Future<void> Function()? _leaveDeviceHotspot;
  final void Function(String message)? _log;

  bool _deletesSuppressed = false;

  @override
  bool get isRecordingOrPaused => _isRecordingOrPaused();

  @override
  Future<void> stopRecording() {
    // Must be the first, synchronous statement: the status-0 frame that the
    // stop triggers can arrive on the very next BLE event and would otherwise
    // queue a device delete.
    _suppressDeviceDeletes();
    return _stopRecord();
  }

  @override
  Future<void> disconnect() {
    _suppressDeviceDeletes();
    return _disconnectAndQuiesce();
  }

  @override
  Future<void> leaveDeviceHotspot() async {
    final hook = _leaveDeviceHotspot;
    if (hook == null) return;
    await hook();
  }

  /// Memory-only suppression window. The field is assigned directly (the
  /// setter on the controller clears pending ids and persists settings); the
  /// flag is never restored because the process is about to end.
  void _suppressDeviceDeletes() {
    if (!_deletesSuppressed && _autoDeleteEnabled()) {
      _setAutoDeleteEnabled(false);
      _log?.call('[Shutdown] device deletes suppressed for this process');
    }
    _deletesSuppressed = true;
  }

  Future<void> _disconnectAndQuiesce() async {
    await _quiesce();
    if (_isConnected()) {
      // BleService emits a second `connection=false` for one disconnect; a
      // fresh connect phase makes the listener's reconnect branch bail out.
      await _quiesce();
    }
  }

  Future<void> _quiesce() async {
    // Re-enter the connect phase before every disconnect so the connection
    // listener does not schedule a rescan/reconnect during shutdown.
    _enterConnectingPhase();
    await _disconnect();
    await _stopScan();
  }

  @override
  Future<bool> waitUntilStopped(Duration timeout) async {
    if (!_isRecordingOrPaused()) return true;
    final completer = Completer<bool>();
    void check() {
      if (completer.isCompleted) return;
      if (!_isRecordingOrPaused()) completer.complete(true);
    }

    _changes.addListener(check);
    final timer = Timer(timeout, () {
      if (completer.isCompleted) return;
      // Re-probe at the deadline: the last notification may have raced the
      // timer. `false` means "cleared state was not observed".
      completer.complete(!_isRecordingOrPaused());
    });
    try {
      // Re-check after subscribing: state may have cleared in between.
      check();
      return await completer.future;
    } finally {
      timer.cancel();
      _changes.removeListener(check);
    }
  }
}

enum _StepResult { returnedTrue, returnedFalse, failed, timedOut }
