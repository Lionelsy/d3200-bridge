// The local self-test state machine.
//
// `SelfTestRunner` is a controller-owned state machine, never a widget: the
// settings page only opens a dialog and pushes narrow signals. The runner
// starts an ordinary App take, waits for the first non-silent 100 ms level
// window (the optimistic `recording == true` is *not* audio), measures for
// 3 s, stops **only its own** take once, and classifies the result as
// ok / tooQuiet / clipping.
//
// These tests run under `testWidgets` for its fake clock: every timeout is
// advanced in 1 s steps so a periodic timer can never make the assertions
// depend on how many times `pump` happened to run. The transport edge that
// ends the take is injected with `RealtimeStreamState`, exactly like the real
// BLE stream would deliver it.

import 'dart:async';
import 'dart:typed_data';

import 'package:anker_recorder/audio/live_level_meter.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/state/self_test.dart';
import 'package:flutter_test/flutter_test.dart';

/// One `stopTake(attempt, takeToken)` call.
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
/// teardown can still cover the early-failure path without disposing twice.
final Set<SelfTestRunner> _live = <SelfTestRunner>{};

SelfTestRunner _runner(_Fake fake, LiveLevelMeter meter) {
  final runner = SelfTestRunner(
    start: fake.start,
    stopTake: fake.stopTake,
    cancelQueuedStart: fake.cancelQueuedStart,
    meter: meter,
  );
  _live.add(runner);
  addTearDown(meter.dispose);
  addTearDown(() => _close(runner));
  return runner;
}

/// Disposes [runner] once. A run that ends in `stopping`/`waiting` still owns
/// an armed timeout timer, and a pending `Timer` fails `testWidgets` even when
/// every assertion passed.
void _close(SelfTestRunner runner) {
  if (_live.remove(runner)) runner.dispose();
}

/// Starts a run and reports the attempt id minted for it.
Future<int> _begin(SelfTestRunner runner, _Fake fake) async {
  await runner.start();
  expect(fake.starts, hasLength(1));
  final attempt = runner.debugAttempt;
  expect(attempt, isNotNull, reason: 'a running self-test owns an attempt id');
  return attempt!;
}

/// Advances the fake clock by [seconds] in 1 s steps.
Future<void> _pumpSeconds(WidgetTester tester, int seconds) async {
  for (var i = 0; i < seconds; i++) {
    await tester.pump(const Duration(seconds: 1));
  }
}

/// Runs a complete measurement and returns the finished verdict.
///
/// [amplitudes] are fed one 100 ms window per second, so a run is insensitive
/// to whether the transition window itself is included in the statistics.
Future<SelfTestVerdict> _measure(
  WidgetTester tester, {
  required List<int> amplitudes,
  int token = 7,
}) async {
  final fake = _Fake();
  final meter = LiveLevelMeter();
  final runner = _runner(fake, meter);

  final attempt = await _begin(runner, fake);
  runner.onTakeToken(token, attempt: attempt);

  for (final amplitude in amplitudes) {
    meter.addPcm16(_const(4800, amplitude));
    await tester.pump(const Duration(seconds: 1));
  }
  // The measure timer is armed by the first non-silent window. Step until it
  // fires, but never more than a bound: a state machine that never stops must
  // fail the explicit phase assertion instead of hanging the suite.
  for (
    var i = 0;
    i < 10 && runner.state.value.phase == SelfTestPhase.recording;
    i++
  ) {
    await tester.pump(const Duration(seconds: 1));
  }
  expect(
    runner.state.value.phase,
    SelfTestPhase.stopping,
    reason: 'the 3 s measure window ends and the runner stops its own take',
  );
  expect(fake.stops, [(attempt: attempt, takeToken: token)]);

  runner.onRealtimeState(
    RealtimeStreamState(active: false, takeToken: token),
  );
  expect(runner.state.value.phase, SelfTestPhase.done);
  final verdict = runner.state.value.verdict;
  _close(runner);
  return verdict;
}

void main() {
  testWidgets('the 3 s window starts at the first non-silent level window', (
    tester,
  ) async {
    final fake = _Fake();
    final meter = LiveLevelMeter();
    final runner = _runner(fake, meter);

    final attempt = await _begin(runner, fake);
    runner.onTakeToken(7, attempt: attempt);
    expect(runner.state.value.phase, SelfTestPhase.waiting);

    // Two silent seconds: no level window, so the measurement must not start
    // and nothing may be stopped.
    await _pumpSeconds(tester, 2);
    expect(
      fake.stops,
      isEmpty,
      reason: 'the 3 s window is anchored on audio, not on wall clock',
    );

    meter.addPcm16(_const(4800, 16384)); // -6.02 dBFS, well above -60.
    expect(runner.state.value.phase, SelfTestPhase.recording);

    await _pumpSeconds(tester, 2);
    expect(
      fake.stops,
      isEmpty,
      reason: '2 of the 3 measured seconds have elapsed',
    );

    await _pumpSeconds(tester, 1);
    expect(fake.stops, [(attempt: attempt, takeToken: 7)]);
    expect(runner.state.value.phase, SelfTestPhase.stopping);
    _close(runner);
  });

  testWidgets('start refusal fails without calling stop', (tester) async {
    final fake = _Fake()..startValue = false;
    final meter = LiveLevelMeter();
    final runner = _runner(fake, meter);

    await runner.start();

    expect(runner.state.value.phase, SelfTestPhase.failed);
    expect(runner.state.value.failure, SelfTestFailure.startRefused);
    expect(fake.starts, hasLength(1));
    expect(fake.stops, isEmpty);
    _close(runner);
  });

  testWidgets('no audio fails after the no-signal timeout and stops the '
      'take', (tester) async {
    final fake = _Fake();
    final meter = LiveLevelMeter();
    final runner = _runner(fake, meter);

    final attempt = await _begin(runner, fake);
    runner.onTakeToken(7, attempt: attempt);

    await _pumpSeconds(tester, 8);

    expect(runner.state.value.phase, SelfTestPhase.failed);
    expect(runner.state.value.failure, SelfTestFailure.noSignal);
    expect(
      fake.stops,
      [(attempt: attempt, takeToken: 7)],
      reason: 'a self-test that never heard audio must still end its take',
    );
    _close(runner);
  });

  testWidgets('cancel during an in-flight start stops once the start returns '
      'true', (tester) async {
    final fake = _Fake();
    final meter = LiveLevelMeter();
    final runner = _runner(fake, meter);

    final gate = Completer<bool>();
    fake.startGate = gate;
    unawaited(runner.start());
    await tester.pump();
    final attempt = runner.debugAttempt!;

    await runner.cancel();
    expect(
      runner.state.value.phase,
      SelfTestPhase.starting,
      reason: 'nothing can be stopped or cancelled until the start returns',
    );
    expect(fake.stops, isEmpty, reason: 'no token is known yet');

    gate.complete(true);
    await tester.pump();
    runner.onTakeToken(9, attempt: attempt);
    await tester.pump();

    expect(
      fake.stops,
      [(attempt: attempt, takeToken: 9)],
      reason: 'the cancelled run stops its own take exactly once',
    );
    expect(runner.state.value.phase, SelfTestPhase.stopping);
    _close(runner);
  });

  testWidgets('cancel before the App token is known never stops an unknown '
      'take', (tester) async {
    final fake = _Fake()..cancelQueuedResult = true;
    final meter = LiveLevelMeter();
    final runner = _runner(fake, meter);

    final attempt = await _begin(runner, fake);
    await runner.cancel();

    expect(fake.cancels, [attempt], reason: 'only the queued start is dropped');
    expect(runner.state.value.phase, SelfTestPhase.done);
    expect(runner.state.value.verdict, SelfTestVerdict.none);
    expect(fake.stops, isEmpty);

    // A token that arrives afterwards belongs to whatever take the user
    // started next; the finished run must not adopt or stop it.
    runner.onTakeToken(8, attempt: attempt);
    await tester.pump();
    expect(fake.stops, isEmpty);
    expect(runner.state.value.phase, SelfTestPhase.done);
    _close(runner);
  });

  testWidgets('cancel after onTakeToken stops the App take once it becomes '
      'active', (tester) async {
    final fake = _Fake();
    final meter = LiveLevelMeter();
    final runner = _runner(fake, meter);

    final attempt = await _begin(runner, fake);
    runner.onTakeToken(7, attempt: attempt);

    await runner.cancel();
    expect(fake.stops, [(attempt: attempt, takeToken: 7)]);
    expect(runner.state.value.phase, SelfTestPhase.stopping);

    runner.onRealtimeState(
      const RealtimeStreamState(active: true, takeToken: 7),
    );
    runner.onRealtimeState(
      const RealtimeStreamState(active: true, takeToken: 8),
    );
    await tester.pump();
    expect(
      fake.stops,
      [(attempt: attempt, takeToken: 7)],
      reason: 'another take becoming active must never be stopped',
    );
    _close(runner);
  });

  testWidgets('a different take token fails and never stops the other take', (
    tester,
  ) async {
    final fake = _Fake();
    final meter = LiveLevelMeter();
    final runner = _runner(fake, meter);

    final attempt = await _begin(runner, fake);
    runner.onTakeToken(7, attempt: attempt);

    // A new take boundary means the device is recording something else; the
    // self-test's token is stale.
    runner.onTakeBoundary(8);

    expect(runner.state.value.phase, SelfTestPhase.failed);
    expect(runner.state.value.failure, SelfTestFailure.interrupted);
    expect(
      fake.stops,
      isEmpty,
      reason:
          'the self-test owns token 7, not the boundary token 8; stopping '
          'token 7 would cut off a take the user is recording',
    );
    expect(fake.stops.any((s) => s.takeToken == 8), isFalse);
    _close(runner);
  });

  testWidgets('the self-test start does not fail on its own take boundary', (
    tester,
  ) async {
    final fake = _Fake();
    final meter = LiveLevelMeter();
    final runner = _runner(fake, meter);

    final attempt = await _begin(runner, fake);
    runner.onTakeToken(7, attempt: attempt);

    // `_beginNewLiveSession -> _resetTakeScopedLatches` fires for the
    // self-test's own start; it must be ignored.
    runner.onTakeBoundary(7);

    expect(runner.state.value.phase, SelfTestPhase.waiting);
    expect(fake.stops, isEmpty);
    _close(runner);
  });

  testWidgets('a stop that never ends fails after the stop timeout', (
    tester,
  ) async {
    final fake = _Fake();
    final meter = LiveLevelMeter();
    final runner = _runner(fake, meter);

    final attempt = await _begin(runner, fake);
    runner.onTakeToken(7, attempt: attempt);
    meter.addPcm16(_const(4800, 16384));
    await _pumpSeconds(tester, 3);
    expect(runner.state.value.phase, SelfTestPhase.stopping);
    expect(fake.stops, [(attempt: attempt, takeToken: 7)]);

    await _pumpSeconds(tester, 12);

    expect(runner.state.value.phase, SelfTestPhase.failed);
    expect(runner.state.value.failure, SelfTestFailure.stopTimeout);
    expect(
      fake.stops,
      [(attempt: attempt, takeToken: 7)],
      reason: 'the retry must not send a second stop for the same token',
    );
    _close(runner);
  });

  testWidgets('disconnect clears the timers', (tester) async {
    final fake = _Fake();
    final meter = LiveLevelMeter();
    final runner = _runner(fake, meter);

    final attempt = await _begin(runner, fake);
    runner.onTakeToken(7, attempt: attempt);
    expect(runner.debugHasActiveTimer, isTrue);

    runner.onDisconnected();

    expect(runner.state.value.phase, SelfTestPhase.failed);
    expect(runner.state.value.failure, SelfTestFailure.disconnected);
    expect(
      runner.debugHasActiveTimer,
      isFalse,
      reason: 'a dead link leaves no timer to fire into the next session',
    );
    _close(runner);
  });

  testWidgets('the meter listener is removed when the run ends', (
    tester,
  ) async {
    final fake = _Fake();
    final meter = LiveLevelMeter();
    final runner = _runner(fake, meter);

    final attempt = await _begin(runner, fake);
    expect(
      meter.hasObservers,
      isTrue,
      reason: 'the runner needs level windows while it waits for audio',
    );
    runner.onTakeToken(7, attempt: attempt);
    meter.addPcm16(_const(4800, 16384));
    await _pumpSeconds(tester, 3);
    runner.onRealtimeState(
      const RealtimeStreamState(active: false, takeToken: 7),
    );

    expect(runner.state.value.phase, SelfTestPhase.done);
    expect(
      meter.hasObservers,
      isFalse,
      reason:
          'a finished run must not keep every later recording decoding for '
          'the level',
    );
    _close(runner);
  });

  testWidgets('dispose makes a best-effort stop request before disposal', (
    tester,
  ) async {
    final fake = _Fake();
    final meter = LiveLevelMeter();
    final runner = _runner(fake, meter);

    final attempt = await _begin(runner, fake);
    runner.onTakeToken(7, attempt: attempt);

    runner.bestEffortStopBeforeDispose();

    expect(
      fake.stops,
      [(attempt: attempt, takeToken: 7)],
      reason:
          'only the callback is asserted here; whether the BLE 00 really '
          'reaches the device before process exit needs a real device',
    );
    expect(runner.debugHasActiveTimer, isFalse);
    _close(runner);
  });

  testWidgets('a token that arrives after the run is ignored', (
    tester,
  ) async {
    final fake = _Fake();
    final meter = LiveLevelMeter();
    final runner = _runner(fake, meter);

    final attempt = await _begin(runner, fake);
    runner.onTakeToken(7, attempt: attempt);
    meter.addPcm16(_const(4800, 16384));
    await _pumpSeconds(tester, 3);
    runner.onRealtimeState(
      const RealtimeStreamState(active: false, takeToken: 7),
    );
    expect(runner.state.value.phase, SelfTestPhase.done);
    expect(runner.state.value.verdict, SelfTestVerdict.ok);
    final stopsBefore = List<_Stop>.of(fake.stops);

    runner.onTakeToken(8, attempt: attempt);
    await tester.pump();

    expect(runner.state.value.phase, SelfTestPhase.done);
    expect(runner.state.value.verdict, SelfTestVerdict.ok);
    expect(fake.stops, stopsBefore);
    _close(runner);
  });

  testWidgets('verdict thresholds classify ok/too quiet/clipping', (
    tester,
  ) async {
    // 2000 / 32768 = -24.3 dBFS: loud enough and far from clipping.
    expect(
      await _measure(tester, amplitudes: const [2000, 2000, 2000]),
      SelfTestVerdict.ok,
    );

    // 100 / 32768 = -50.3 dBFS: below -45 RMS and -30 peak.
    expect(
      await _measure(tester, amplitudes: const [100, 100, 100]),
      SelfTestVerdict.tooQuiet,
    );

    // One full-scale sample reaches about 0 dBFS: at/over the -1 dBFS clip
    // threshold even though the RMS stays moderate.
    expect(
      await _measure(tester, amplitudes: const [2000, 32767, 2000]),
      SelfTestVerdict.clipping,
    );
  });
}
