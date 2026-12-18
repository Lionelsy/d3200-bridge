// Boundary states of the local self-test runner.
//
// These cases pin the fail-closed edges that the happy-path suite does not
// reach:
//   * cancelling while a start is still in flight (both when the queued start
//     is dropped and when the start itself returns false);
//   * an abandoned queued start after the user already cancelled;
//   * every `onStartFailed` guard (refusal, cancel, existing token, other
//     attempt);
//   * the transport ending before or during measurement, including events for
//     another take token;
//   * the 12 s start timeout and a late start answer that must not revive the
//     failed run.
//
// Everything runs under `testWidgets` for its fake clock; no real wall-clock
// wait is asserted and every runner is disposed before the fake-async body
// ends so no timer is left pending.

import 'dart:async';
import 'dart:typed_data';

import 'package:anker_recorder/audio/live_level_meter.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/state/self_test.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _Stop = ({int attempt, int takeToken});

/// PCM16 little-endian bytes for [count] identical [amplitude] samples.
Uint8List _const(int count, int amplitude) {
  final data = ByteData(count * 2);
  for (var i = 0; i < count; i++) {
    data.setInt16(i * 2, amplitude, Endian.little);
  }
  return data.buffer.asUint8List();
}

class _Fake {
  final List<int> starts = [];
  final List<int> cancels = [];
  final List<_Stop> stops = [];

  /// When set, `start` stays in flight until the test completes it.
  Completer<bool>? startGate;
  bool startValue = true;
  bool cancelQueuedResult = false;

  Future<bool> start(int attempt) {
    starts.add(attempt);
    final gate = startGate;
    if (gate != null) return gate.future;
    return Future<bool>.value(startValue);
  }

  Future<void> stopTake(int attempt, int takeToken) async {
    stops.add((attempt: attempt, takeToken: takeToken));
  }

  bool cancelQueuedStart(int attempt) {
    cancels.add(attempt);
    return cancelQueuedResult;
  }
}

/// Runners that have not been disposed yet, so a test can dispose inside the
/// fake-async body (before the binding's pending-timer invariant) and the
/// teardown still covers an early failure without disposing twice.
final Set<SelfTestRunner> _live = <SelfTestRunner>{};

SelfTestRunner _runner(
  _Fake fake,
  LiveLevelMeter meter, {
  void Function(int attempt)? onStartTimeout,
}) {
  final runner = SelfTestRunner(
    start: fake.start,
    stopTake: fake.stopTake,
    cancelQueuedStart: fake.cancelQueuedStart,
    meter: meter,
    onStartTimeout: onStartTimeout,
  );
  _live.add(runner);
  addTearDown(meter.dispose);
  addTearDown(() => _close(runner));
  return runner;
}

void _close(SelfTestRunner runner) {
  if (_live.remove(runner)) runner.dispose();
}

Future<int> _begin(SelfTestRunner runner, _Fake fake) async {
  await runner.start();
  final attempt = runner.debugAttempt;
  expect(attempt, isNotNull);
  return attempt!;
}

Future<void> _pumpSeconds(WidgetTester tester, int seconds) async {
  for (var i = 0; i < seconds; i++) {
    await tester.pump(const Duration(seconds: 1));
  }
}

void main() {
  testWidgets(
    'cancel while the start is in flight and the start returns false ends '
    'the run cleanly without stopping a take',
    (tester) async {
      final fake = _Fake()..cancelQueuedResult = false;
      final meter = LiveLevelMeter();
      final runner = _runner(fake, meter);

      final gate = Completer<bool>();
      fake.startGate = gate;
      final pending = runner.start();
      await tester.pump();
      final attempt = runner.debugAttempt!;

      await runner.cancel();
      expect(fake.cancels, [attempt]);
      expect(
        runner.state.value.phase,
        SelfTestPhase.starting,
        reason: 'the queued start could not be dropped, so the start is still '
            'in flight',
      );

      gate.complete(false);
      await pending;
      await tester.pump();

      expect(runner.state.value.phase, SelfTestPhase.done);
      expect(runner.state.value.verdict, SelfTestVerdict.none);
      expect(
        fake.stops,
        isEmpty,
        reason: 'no take token was ever proven, so nothing may be stopped',
      );
      expect(runner.debugHasActiveTimer, isFalse);
      _close(runner);
    },
  );

  testWidgets(
    'cancel while the start is in flight and the queued start is dropped '
    'ignores a late true answer',
    (tester) async {
      final fake = _Fake()..cancelQueuedResult = true;
      final meter = LiveLevelMeter();
      final runner = _runner(fake, meter);

      final gate = Completer<bool>();
      fake.startGate = gate;
      final pending = runner.start();
      await tester.pump();
      final attempt = runner.debugAttempt!;

      await runner.cancel();
      expect(fake.cancels, [attempt]);
      expect(
        runner.state.value.phase,
        SelfTestPhase.done,
        reason: 'dropping the queued start finishes the cancelled run',
      );
      expect(runner.state.value.verdict, SelfTestVerdict.none);

      gate.complete(true);
      await pending;
      await tester.pump();

      expect(
        runner.state.value.phase,
        SelfTestPhase.done,
        reason: 'a start answer arriving after the run finished must not '
            'revive it',
      );
      expect(runner.state.value.verdict, SelfTestVerdict.none);
      expect(fake.stops, isEmpty);
      expect(runner.debugHasActiveTimer, isFalse);
      _close(runner);
    },
  );

  testWidgets(
    'an abandoned queued start after cancel finishes with no verdict and '
    'ignores a late start',
    (tester) async {
      final fake = _Fake()..cancelQueuedResult = false;
      final meter = LiveLevelMeter();
      final runner = _runner(fake, meter);

      final gate = Completer<bool>();
      fake.startGate = gate;
      final pending = runner.start();
      await tester.pump();
      final attempt = runner.debugAttempt!;

      await runner.cancel();
      expect(
        runner.state.value.phase,
        SelfTestPhase.starting,
        reason: 'the in-flight start keeps the run in starting until it '
            'settles',
      );

      runner.onAttemptAbandoned(attempt);
      expect(runner.state.value.phase, SelfTestPhase.done);
      expect(runner.state.value.verdict, SelfTestVerdict.none);
      expect(
        fake.stops,
        isEmpty,
        reason: 'a dropped queued start owns no take token',
      );

      gate.complete(true);
      await pending;
      await tester.pump();

      expect(runner.state.value.phase, SelfTestPhase.done);
      expect(runner.state.value.verdict, SelfTestVerdict.none);
      expect(fake.stops, isEmpty);
      _close(runner);
    },
  );

  testWidgets('onStartFailed covers refusal, cancel, token and attempt '
      'guards', (tester) async {
    // Normal refusal: fails startRefused, nothing to stop.
    final refusedFake = _Fake();
    final refusedMeter = LiveLevelMeter();
    final refused = _runner(refusedFake, refusedMeter);
    final refusedAttempt = await _begin(refused, refusedFake);
    refused.onStartFailed(refusedAttempt);
    expect(refused.state.value.phase, SelfTestPhase.failed);
    expect(refused.state.value.failure, SelfTestFailure.startRefused);
    expect(refusedFake.stops, isEmpty);
    expect(refused.debugHasActiveTimer, isFalse);
    _close(refused);

    // Already cancelled: the run finishes with no verdict instead of failing.
    final cancelFake = _Fake()..cancelQueuedResult = false;
    final cancelMeter = LiveLevelMeter();
    final cancelled = _runner(cancelFake, cancelMeter);
    final cancelGate = Completer<bool>();
    cancelFake.startGate = cancelGate;
    final cancelPending = cancelled.start();
    await tester.pump();
    final cancelAttempt = cancelled.debugAttempt!;
    await cancelled.cancel();
    cancelled.onStartFailed(cancelAttempt);
    expect(cancelled.state.value.phase, SelfTestPhase.done);
    expect(cancelled.state.value.verdict, SelfTestVerdict.none);
    expect(cancelFake.stops, isEmpty);
    cancelGate.complete(false);
    await cancelPending;
    await tester.pump();
    expect(cancelled.state.value.phase, SelfTestPhase.done);
    _close(cancelled);

    // A token is already bound: a late start failure is ignored.
    final boundFake = _Fake();
    final boundMeter = LiveLevelMeter();
    final bound = _runner(boundFake, boundMeter);
    final boundAttempt = await _begin(bound, boundFake);
    bound.onTakeToken(7, attempt: boundAttempt);
    expect(bound.state.value.phase, SelfTestPhase.waiting);
    bound.onStartFailed(boundAttempt);
    expect(
      bound.state.value.phase,
      SelfTestPhase.waiting,
      reason: 'once the take token is proven, a start callback failure cannot '
          'retract it',
    );
    expect(bound.state.value.failure, SelfTestFailure.none);
    expect(bound.debugHasActiveTimer, isTrue);
    expect(boundFake.stops, isEmpty);
    _close(bound);

    // Another attempt id: ignored, the run keeps waiting.
    final otherFake = _Fake();
    final otherMeter = LiveLevelMeter();
    final other = _runner(otherFake, otherMeter);
    final otherAttempt = await _begin(other, otherFake);
    other.onStartFailed(otherAttempt + 1);
    expect(other.state.value.phase, SelfTestPhase.waiting);
    expect(other.state.value.failure, SelfTestFailure.none);
    expect(other.debugHasActiveTimer, isTrue);
    _close(other);
  });

  testWidgets(
    'the transport ending early classifies waiting versus recording and '
    'ignores other take tokens',
    (tester) async {
      // Waiting, no audio: the take ended before any signal -> noSignal.
      final waitingFake = _Fake();
      final waitingMeter = LiveLevelMeter();
      final waiting = _runner(waitingFake, waitingMeter);
      final waitingAttempt = await _begin(waiting, waitingFake);
      waiting.onTakeToken(7, attempt: waitingAttempt);
      waiting.onRealtimeState(
        const RealtimeStreamState(active: false, takeToken: 7),
      );
      expect(waiting.state.value.phase, SelfTestPhase.failed);
      expect(waiting.state.value.failure, SelfTestFailure.noSignal);
      expect(
        waitingFake.stops,
        [(attempt: waitingAttempt, takeToken: 7)],
        reason: 'the no-signal take still belonged to the run, so it is '
            'stopped once',
      );
      expect(waiting.debugHasActiveTimer, isFalse);
      _close(waiting);

      // Recording inside the 3 s window: interrupted, never stopped again.
      final recordingFake = _Fake();
      final recordingMeter = LiveLevelMeter();
      final recording = _runner(recordingFake, recordingMeter);
      final recordingAttempt = await _begin(recording, recordingFake);
      recording.onTakeToken(7, attempt: recordingAttempt);
      recordingMeter.addPcm16(_const(4800, 16384));
      expect(recording.state.value.phase, SelfTestPhase.recording);
      recording.onRealtimeState(
        const RealtimeStreamState(active: false, takeToken: 7),
      );
      expect(recording.state.value.phase, SelfTestPhase.failed);
      expect(recording.state.value.failure, SelfTestFailure.interrupted);
      expect(
        recordingFake.stops,
        isEmpty,
        reason: 'the transport already ended; a stop command must not be '
            'added',
      );
      expect(recording.debugHasActiveTimer, isFalse);
      _close(recording);

      // A different take token ending is none of this run's business.
      final otherFake = _Fake();
      final otherMeter = LiveLevelMeter();
      final other = _runner(otherFake, otherMeter);
      final otherAttempt = await _begin(other, otherFake);
      other.onTakeToken(7, attempt: otherAttempt);
      other.onRealtimeState(
        const RealtimeStreamState(active: false, takeToken: 8),
      );
      expect(other.state.value.phase, SelfTestPhase.waiting);
      expect(otherFake.stops, isEmpty);
      _close(other);
    },
  );

  testWidgets(
    'the start timeout fails the run, reports the attempt and ignores a late '
    'start answer',
    (tester) async {
      final fake = _Fake();
      final meter = LiveLevelMeter();
      final timedOut = <int>[];
      final runner = _runner(
        fake,
        meter,
        onStartTimeout: timedOut.add,
      );

      final gate = Completer<bool>();
      fake.startGate = gate;
      final pending = runner.start();
      await tester.pump();
      final attempt = runner.debugAttempt!;
      expect(runner.state.value.phase, SelfTestPhase.starting);
      expect(runner.debugHasActiveTimer, isTrue);

      await _pumpSeconds(tester, 12);

      expect(runner.state.value.phase, SelfTestPhase.failed);
      expect(runner.state.value.failure, SelfTestFailure.startTimeout);
      expect(
        timedOut,
        [attempt],
        reason: 'the controller must be told which attempt to abandon',
      );
      expect(
        fake.stops,
        isEmpty,
        reason: 'no take token was ever proven, so nothing may be stopped',
      );
      expect(
        runner.debugHasActiveTimer,
        isFalse,
        reason: 'a timed-out run leaves no timer behind',
      );

      gate.complete(true);
      await pending;
      await tester.pump();

      expect(
        runner.state.value.phase,
        SelfTestPhase.failed,
        reason: 'the late start answer must not revive the timed-out run',
      );
      expect(runner.state.value.failure, SelfTestFailure.startTimeout);
      expect(fake.stops, isEmpty);
      _close(runner);
    },
  );
}
