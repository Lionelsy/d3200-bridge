// Adversarial state boundaries for self-test readings and profile thresholds.
//
// Readings may only appear in the `done` snapshot, must reset to the floor on
// every new run (even after a prior loud run), must not leak from a failed
// mid-measurement run, and must ignore another take's transport edges. The
// recommendation boundary values are checked at every threshold edge.

import 'dart:async';
import 'dart:typed_data';

import 'package:anker_recorder/audio/audio_profile.dart';
import 'package:anker_recorder/audio/live_level_meter.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/state/self_test.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _const(int count, int amplitude) {
  final data = ByteData(count * 2);
  for (var i = 0; i < count; i++) {
    data.setInt16(i * 2, amplitude, Endian.little);
  }
  return data.buffer.asUint8List();
}

class _Fake {
  final List<int> starts = [];
  bool startValue = true;
  Completer<bool>? startGate;

  Future<bool> start(int attempt) async {
    starts.add(attempt);
    final gate = startGate;
    if (gate != null) return gate.future;
    return startValue;
  }

  Future<void> stopTake(int attempt, int takeToken) async {}

  bool cancelQueuedStart(int attempt) => false;
}

SelfTestRunner _runner(_Fake fake, LiveLevelMeter meter) {
  final runner = SelfTestRunner(
    start: fake.start,
    stopTake: fake.stopTake,
    cancelQueuedStart: fake.cancelQueuedStart,
    meter: meter,
  );
  addTearDown(meter.dispose);
  addTearDown(runner.dispose);
  return runner;
}

void main() {
  test('recommendation thresholds treat the floor before rms/peak and let '
      'peak win at -6', () {
    expect(selfTestFloorDb, LiveLevel.floorDb);
    expect(selfTestFloorDb, -96.0);

    expect(
      recommendProfileForSelfTest(rmsDb: -96.0, peakDb: -96.0),
      isNull,
      reason: 'both at/below the floor means no measurement',
    );
    expect(
      recommendProfileForSelfTest(rmsDb: -96.0001, peakDb: -96.0),
      isNull,
    );
    expect(
      recommendProfileForSelfTest(rmsDb: -96.0, peakDb: -95.999),
      AudioProfile.far,
      reason: 'a non-floor peak leaves the floor rule and rms is <= -36',
    );

    expect(
      recommendProfileForSelfTest(rmsDb: -96.0, peakDb: -6.0),
      AudioProfile.close,
      reason: 'peak >= -6 wins before the rms rule',
    );
    expect(
      recommendProfileForSelfTest(rmsDb: -60.0, peakDb: -5.999999),
      AudioProfile.close,
    );
    expect(
      recommendProfileForSelfTest(rmsDb: -36.0, peakDb: -6.000001),
      AudioProfile.far,
    );
    expect(
      recommendProfileForSelfTest(rmsDb: -36.000001, peakDb: -5.999999),
      AudioProfile.close,
    );
    expect(
      recommendProfileForSelfTest(rmsDb: -36.0, peakDb: -50.0),
      AudioProfile.far,
    );
    expect(
      recommendProfileForSelfTest(rmsDb: -35.999999, peakDb: -50.0),
      isNull,
    );
    expect(
      recommendProfileForSelfTest(rmsDb: -30.0, peakDb: -35.0),
      isNull,
    );
  });

  test('state equality and hash include both readings and a changed peak only',
      () {
    const a = SelfTestState(
      phase: SelfTestPhase.done,
      verdict: SelfTestVerdict.ok,
      maxRmsDb: -30.0,
      maxPeakDb: -12.0,
    );
    const b = SelfTestState(
      phase: SelfTestPhase.done,
      verdict: SelfTestVerdict.ok,
      maxRmsDb: -30.0,
      maxPeakDb: -11.999,
    );
    const copy = SelfTestState(
      phase: SelfTestPhase.done,
      verdict: SelfTestVerdict.ok,
      maxRmsDb: -30.0,
      maxPeakDb: -12.0,
    );
    expect(a, copy);
    expect(a.hashCode, copy.hashCode);
    expect(a, isNot(b));
    expect(a.hashCode, isNot(b.hashCode));
    expect(a.toString(), isNot(b.toString()));
  });

  testWidgets('a second run resets readings to the floor and reports only the '
      'new run maxima', (tester) async {
    final fake = _Fake();
    final meter = LiveLevelMeter();
    final runner = _runner(fake, meter);

    // Run 1: loud input.
    await runner.start();
    var attempt = runner.debugAttempt!;
    runner.onTakeToken(7, attempt: attempt);
    meter.addPcm16(_const(LiveLevelMeter.windowSamples, 20000));
    expect(runner.state.value.phase, SelfTestPhase.recording);
    await tester.pump(const Duration(seconds: 3, milliseconds: 10));
    expect(runner.state.value.phase, SelfTestPhase.stopping);
    runner.onRealtimeState(
      RealtimeStreamState(active: false, takeToken: 7),
    );
    final loud = runner.state.value;
    expect(loud.phase, SelfTestPhase.done);
    expect(loud.maxRmsDb, greaterThan(-20));
    expect(loud.maxPeakDb, greaterThan(-20));

    // Run 2: the new run immediately starts at the floor, before any signal.
    final seen = <SelfTestState>[];
    runner.state.addListener(() => seen.add(runner.state.value));
    final startGate = Completer<bool>();
    fake.startGate = startGate;
    final pendingStart = runner.start();
    expect(runner.state.value.phase, SelfTestPhase.starting);
    expect(runner.state.value.maxRmsDb, LiveLevel.floorDb,
        reason: 'a new run must not inherit the previous run max');
    expect(runner.state.value.maxPeakDb, LiveLevel.floorDb);
    startGate.complete(true);
    await pendingStart;
    fake.startGate = null;
    attempt = runner.debugAttempt!;
    expect(runner.state.value.phase, SelfTestPhase.waiting,
        reason: 'a successful start moves to waiting; the take is not live yet');
    expect(runner.state.value.maxRmsDb, LiveLevel.floorDb);
    expect(runner.state.value.maxPeakDb, LiveLevel.floorDb);
    runner.onTakeToken(8, attempt: attempt);
    expect(runner.state.value.maxRmsDb, LiveLevel.floorDb);
    expect(runner.state.value.maxPeakDb, LiveLevel.floorDb);

    // A much quieter input produces lower maxima than run 1.
    meter.addPcm16(_const(LiveLevelMeter.windowSamples, 250));
    await tester.pump(const Duration(seconds: 3, milliseconds: 10));
    expect(runner.state.value.phase, SelfTestPhase.stopping);
    runner.onRealtimeState(
      RealtimeStreamState(active: false, takeToken: 8),
    );
    final quiet = runner.state.value;
    expect(quiet.phase, SelfTestPhase.done);
    expect(quiet.maxRmsDb, isNot(loud.maxRmsDb));
    expect(quiet.maxRmsDb, lessThan(loud.maxRmsDb));
    expect(quiet.maxPeakDb, lessThan(loud.maxPeakDb));
    expect(quiet.maxRmsDb, greaterThan(LiveLevel.floorDb));
    expect(
      seen.where(
        (state) =>
            state.phase != SelfTestPhase.done &&
            (state.maxRmsDb != LiveLevel.floorDb ||
                state.maxPeakDb != LiveLevel.floorDb),
      ),
      isEmpty,
      reason: 'non-done snapshots always carry floor readings',
    );
  });

  testWidgets('a failed run after a loud completed run keeps floor readings '
      'and a disconnect mid-measurement does not leak maxima', (tester) async {
    final fake = _Fake();
    final meter = LiveLevelMeter();
    final runner = _runner(fake, meter);

    await runner.start();
    runner.onTakeToken(11, attempt: runner.debugAttempt!);
    meter.addPcm16(_const(LiveLevelMeter.windowSamples, 12000));
    await tester.pump(const Duration(seconds: 3, milliseconds: 10));
    runner.onRealtimeState(
      RealtimeStreamState(active: false, takeToken: 11),
    );
    expect(runner.state.value.phase, SelfTestPhase.done);
    expect(runner.state.value.maxRmsDb, greaterThan(LiveLevel.floorDb));

    // Start refused on the next run: floor readings, not prior maxima.
    fake.startValue = false;
    await runner.start();
    await tester.pump();
    expect(runner.state.value.phase, SelfTestPhase.failed);
    expect(runner.state.value.failure, SelfTestFailure.startRefused);
    expect(runner.state.value.maxRmsDb, LiveLevel.floorDb);
    expect(runner.state.value.maxPeakDb, LiveLevel.floorDb);

    // Disconnect while measuring: partial maxima must not be published.
    fake.startValue = true;
    await runner.start();
    runner.onTakeToken(12, attempt: runner.debugAttempt!);
    meter.addPcm16(_const(LiveLevelMeter.windowSamples, 12000));
    expect(runner.state.value.phase, SelfTestPhase.recording);
    expect(runner.state.value.maxRmsDb, LiveLevel.floorDb);
    runner.onDisconnected();
    expect(runner.state.value.phase, SelfTestPhase.failed);
    expect(runner.state.value.failure, SelfTestFailure.disconnected);
    expect(runner.state.value.maxRmsDb, LiveLevel.floorDb);
    expect(runner.state.value.maxPeakDb, LiveLevel.floorDb);
  });

  testWidgets('another take transport end during stopping is ignored until '
      'the own token ends', (tester) async {
    final fake = _Fake();
    final meter = LiveLevelMeter();
    final runner = _runner(fake, meter);

    await runner.start();
    runner.onTakeToken(21, attempt: runner.debugAttempt!);
    meter.addPcm16(_const(LiveLevelMeter.windowSamples, 6000));
    await tester.pump(const Duration(seconds: 3, milliseconds: 10));
    expect(runner.state.value.phase, SelfTestPhase.stopping);

    runner.onRealtimeState(
      RealtimeStreamState(active: false, takeToken: 22),
    );
    expect(runner.state.value.phase, SelfTestPhase.stopping,
        reason: 'a different take ending must not finish this run');
    expect(runner.state.value.maxRmsDb, LiveLevel.floorDb);

    runner.onRealtimeState(
      RealtimeStreamState(active: false, takeToken: 21),
    );
    expect(runner.state.value.phase, SelfTestPhase.done);
    expect(runner.state.value.maxRmsDb, greaterThan(LiveLevel.floorDb));
    expect(runner.state.value.maxPeakDb, greaterThan(LiveLevel.floorDb));
  });
}
