import 'dart:typed_data';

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
  final List<({int attempt, int takeToken})> stops = [];
  bool startValue = true;

  Future<bool> start(int attempt) {
    starts.add(attempt);
    return Future<bool>.value(startValue);
  }

  Future<void> stopTake(int attempt, int takeToken) async {
    stops.add((attempt: attempt, takeToken: takeToken));
  }

  bool cancelQueuedStart(int attempt) => false;
}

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
  addTearDown(() {
    if (_live.remove(runner)) runner.dispose();
  });
  return runner;
}

void main() {
  test('state defaults and equality include both readings', () {
    const base = SelfTestState();
    expect(base.maxRmsDb, LiveLevel.floorDb);
    expect(base.maxPeakDb, LiveLevel.floorDb);

    const quiet = SelfTestState(
      phase: SelfTestPhase.done,
      verdict: SelfTestVerdict.ok,
      maxRmsDb: -30.0,
      maxPeakDb: -12.0,
    );
    const quieter = SelfTestState(
      phase: SelfTestPhase.done,
      verdict: SelfTestVerdict.ok,
      maxRmsDb: -31.0,
      maxPeakDb: -12.0,
    );
    const softerPeak = SelfTestState(
      phase: SelfTestPhase.done,
      verdict: SelfTestVerdict.ok,
      maxRmsDb: -30.0,
      maxPeakDb: -13.0,
    );
    const same = SelfTestState(
      phase: SelfTestPhase.done,
      verdict: SelfTestVerdict.ok,
      maxRmsDb: -30.0,
      maxPeakDb: -12.0,
    );

    expect(quiet, same);
    expect(quiet.hashCode, same.hashCode);
    expect(quiet, isNot(quieter));
    expect(quiet, isNot(softerPeak));
    expect(quiet, isNot(base));
    expect(quiet.toString(), isNot(quieter.toString()));
    expect(quiet.toString(), isNot(softerPeak.toString()));
  });

  testWidgets('readings stay at floor until done and publish the measured max',
      (tester) async {
    final fake = _Fake();
    final meter = LiveLevelMeter();
    final runner = _runner(fake, meter);

    final seen = <SelfTestState>[];
    runner.state.addListener(() => seen.add(runner.state.value));

    await runner.start();
    final attempt = runner.debugAttempt!;
    runner.onTakeToken(7, attempt: attempt);
    expect(runner.state.value.phase, SelfTestPhase.waiting);
    expect(runner.state.value.maxRmsDb, LiveLevel.floorDb);
    expect(runner.state.value.maxPeakDb, LiveLevel.floorDb);

    final amplitudes = <int>[2000, 8000, 5000];
    var expectedMaxRms = LiveLevel.floorDb;
    var expectedMaxPeak = LiveLevel.floorDb;
    for (final amplitude in amplitudes) {
      meter.addPcm16(_const(LiveLevelMeter.windowSamples, amplitude));
      final level = meter.value;
      if (level.rmsDb > expectedMaxRms) expectedMaxRms = level.rmsDb;
      if (level.peakDb > expectedMaxPeak) expectedMaxPeak = level.peakDb;
      await tester.pump(const Duration(seconds: 1));
      if (runner.state.value.phase == SelfTestPhase.recording ||
          runner.state.value.phase == SelfTestPhase.stopping) {
        expect(
          runner.state.value.maxRmsDb,
          LiveLevel.floorDb,
          reason: 'recording phase must not publish measured readings',
        );
        expect(runner.state.value.maxPeakDb, LiveLevel.floorDb);
      }
    }
    for (
      var i = 0;
      i < 10 && runner.state.value.phase == SelfTestPhase.recording;
      i++
    ) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(runner.state.value.phase, SelfTestPhase.stopping);
    expect(runner.state.value.maxRmsDb, LiveLevel.floorDb);
    expect(runner.state.value.maxPeakDb, LiveLevel.floorDb);

    runner.onRealtimeState(
      RealtimeStreamState(active: false, takeToken: 7),
    );
    final done = runner.state.value;
    expect(done.phase, SelfTestPhase.done);
    expect(done.maxRmsDb, closeTo(expectedMaxRms, 1e-9));
    expect(done.maxPeakDb, closeTo(expectedMaxPeak, 1e-9));
    expect(done.maxRmsDb, greaterThan(LiveLevel.floorDb));
    expect(done.maxPeakDb, greaterThan(LiveLevel.floorDb));
    expect(
      seen.where((s) => s.phase != SelfTestPhase.done &&
          (s.maxRmsDb != LiveLevel.floorDb ||
              s.maxPeakDb != LiveLevel.floorDb)),
      isEmpty,
      reason: 'only the done snapshot carries readings',
    );
    if (_live.remove(runner)) runner.dispose();
  });

  testWidgets('failed runs keep the floor readings', (tester) async {
    final fake = _Fake()..startValue = false;
    final meter = LiveLevelMeter();
    final runner = _runner(fake, meter);

    await runner.start();
    await tester.pump();
    expect(runner.state.value.phase, SelfTestPhase.failed);
    expect(runner.state.value.failure, SelfTestFailure.startRefused);
    expect(runner.state.value.maxRmsDb, LiveLevel.floorDb);
    expect(runner.state.value.maxPeakDb, LiveLevel.floorDb);
    if (_live.remove(runner)) runner.dispose();
  });
}
