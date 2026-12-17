// Idle readback health semantics.
//
// These tests fold synthetic helper stderr lines through the real
// `nextBridgeHealth` interpreter; no process is spawned, no socket is bound
// and no device is touched.
//
// After the helper has proven engine, TCP and readback up
// (`[Bridge] monitor listening on`), a `[Bridge] monitor sleeping` line means
// the readback monitor was intentionally put to sleep for an idle stream — not
// a failure. The readback axis must become `idle` (not stay `up` and not
// degrade), end-to-end readiness must still hold, the label must read
// 「正常（空闲）」, the axis summary must contain 「回读：空闲」, and reason /
// nextStep must stay null. A following `[Bridge] monitor listening on` wakes
// it back to `up` / 「正常」. Fail-closed guards: sleeping must not invent an
// armed readback (unknown stays unknown), must not clear a degraded/down
// axis, must not override the sticky microphone-permission state, and must
// not revive a failed or still-starting bridge.

import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:flutter_test/flutter_test.dart';

const String _profile = '[Bridge] audio profile=shirt';
const String _engineReady =
    'pcm2blackhole ready: soundcore Work id=42 out=48000Hz/2ch';
const String _monitorListening =
    '[Bridge] monitor listening on soundcore Work 48000.0Hz/2ch';
const String _connected = '[Bridge] connected to 127.0.0.1:17890';
const String _monitorSleeping = '[Bridge] monitor sleeping';
const String _monitorStartFailed =
    '[Bridge] monitor start failed: The operation could not be completed';
const String _outputSilent =
    '[Bridge] watchdog: output silent at device -> restart';
const String _permissionDenied =
    '[Bridge] microphone permission denied; readback watchdog disabled';

const List<String> _fullGreen = [
  _profile,
  _engineReady,
  _monitorListening,
  _connected,
];

const List<String> _diagnosticLines = [
  '[Bridge] monitor pre-roll dropped 120ms',
  '[Bridge] monitor pre-roll timeout; releasing buffered audio',
  '[Bridge] monitor pre-roll cap reached; releasing buffered audio',
  '[Bridge] monitor idle self-check: readback ok',
  '[Bridge] monitor idle self-check: no tap callback',
  '[Bridge] monitor wake failed; sleep disabled for this helper',
  '[Bridge] monitor wake timed out; sleep disabled for this helper',
];

BridgeHealth _fold(List<String> lines) {
  var health = const BridgeHealth.starting();
  for (final line in lines) {
    health = nextBridgeHealth(health, line);
  }
  return health;
}

void main() {
  test('monitor sleeping moves a fully green readback axis to idle', () {
    final health = _fold([..._fullGreen, _monitorSleeping]);

    expect(health.state, BridgeState.ready);
    expect(health.engineAxis, BridgeAxisState.up);
    expect(health.tcpAxis, BridgeAxisState.up);
    expect(
      health.readbackAxis.name,
      'idle',
      reason: 'a sleeping monitor must report the idle readback axis, not up',
    );
    expect(health.endToEndReady, isTrue);
    expect(health.label, '正常（空闲）');
    expect(health.axisSummary, contains('回读：空闲'));
    expect(health.reason, isNull);
    expect(health.nextStep, isNull);
    expect(health.needsExplanation, isFalse);
  });

  test('monitor listening on wakes the idle readback axis back to up', () {
    final sleeping = _fold([..._fullGreen, _monitorSleeping]);
    expect(sleeping.readbackAxis.name, 'idle');

    final woke = nextBridgeHealth(sleeping, _monitorListening);
    expect(woke.readbackAxis, BridgeAxisState.up);
    expect(woke.endToEndReady, isTrue);
    expect(woke.label, '正常');
    expect(woke.axisSummary, contains('回读：正常'));
    expect(woke.reason, isNull);
    expect(woke.nextStep, isNull);
  });

  test('readbackIdle reports true only for a ready idle readback', () {
    final idle = _fold([..._fullGreen, _monitorSleeping]);
    expect((idle as dynamic).readbackIdle, isTrue);

    expect((_fold(_fullGreen) as dynamic).readbackIdle, isFalse);
    expect((const BridgeHealth.starting() as dynamic).readbackIdle, isFalse);
    expect(
      (const BridgeHealth.failed(detail: '未找到虚拟声卡') as dynamic).readbackIdle,
      isFalse,
    );
    expect(
      (_fold([..._fullGreen, _monitorStartFailed]) as dynamic).readbackIdle,
      isFalse,
    );
    expect(
      (_fold([..._fullGreen, _outputSilent]) as dynamic).readbackIdle,
      isFalse,
    );
  });

  test('sleeping cannot invent an armed readback when it was never up', () {
    final health = _fold([
      _profile,
      _engineReady,
      _connected,
      _monitorSleeping,
    ]);

    expect(health.readbackAxis, BridgeAxisState.unknown);
    expect(health.endToEndReady, isFalse);
    expect(health.label, '未就绪');
  });

  test('sleeping does not clear a degraded readback axis', () {
    final health = _fold([
      ..._fullGreen,
      _monitorStartFailed,
      _monitorSleeping,
    ]);

    expect(health.readbackAxis, BridgeAxisState.degraded);
    expect(health.endToEndReady, isFalse);
    expect(health.label, '正常（受限）');
  });

  test('sleeping does not clear a down readback axis', () {
    final health = _fold([..._fullGreen, _outputSilent, _monitorSleeping]);

    expect(health.readbackAxis, BridgeAxisState.down);
    expect(health.readbackCause, ReadbackCause.outputSilent);
    expect(health.endToEndReady, isFalse);
    expect(health.label, '未就绪');
  });

  test('sleeping does not override the sticky microphone permission state', () {
    final health = _fold([..._fullGreen, _permissionDenied, _monitorSleeping]);

    expect(health.readbackCause, ReadbackCause.permission);
    expect(health.readbackAxis.name, isNot('idle'));
    expect(health.readbackAxis, BridgeAxisState.degraded);
    expect(health.endToEndReady, isFalse);
    expect(health.label, isNot('正常（空闲）'));
    expect(health.label, '正常（受限）');

    final woke = nextBridgeHealth(health, _monitorListening);
    expect(woke.readbackCause, ReadbackCause.permission);
    expect(woke.readbackAxis, BridgeAxisState.degraded);
    expect(woke.endToEndReady, isFalse);
    expect(woke.label, '正常（受限）');
  });

  test('sleeping leaves starting and failed bridges untouched', () {
    final starting = nextBridgeHealth(
      const BridgeHealth.starting(),
      _monitorSleeping,
    );
    expect(starting.state, BridgeState.starting);
    expect(starting.readbackAxis, BridgeAxisState.unknown);
    expect(starting.label, '启动中');

    const failure = BridgeHealth.failed(detail: '未找到虚拟声卡');
    final failed = nextBridgeHealth(failure, _monitorSleeping);
    expect(failed.state, BridgeState.failed);
    expect(failed.readbackAxis, BridgeAxisState.unknown);
    expect(failed, failure);
  });

  test('repeated sleeping lines are idempotent', () {
    final once = _fold([..._fullGreen, _monitorSleeping]);
    final twice = nextBridgeHealth(once, _monitorSleeping);

    expect(once.readbackAxis.name, 'idle');
    expect(twice.readbackAxis.name, 'idle');
    expect(twice.endToEndReady, isTrue);
    expect(twice.label, '正常（空闲）');
    expect(twice, once);
  });

  test('a new helper process clears the idle readback state', () {
    final idle = _fold([..._fullGreen, _monitorSleeping]);
    expect(idle.readbackAxis.name, 'idle');

    final respawned = nextBridgeHealth(idle, '[Bridge] profile=shirt');
    expect(respawned.state, BridgeState.starting);
    expect(respawned.readbackAxis, BridgeAxisState.unknown);
    expect(respawned.endToEndReady, isFalse);
    expect(respawned.label, '启动中');
  });

  test(
    'sleeping does not change a partial bridge without engine and TCP up',
    () {
      final readbackUnknown = _fold([_profile, _engineReady, _connected]);
      expect(readbackUnknown.readbackAxis, BridgeAxisState.unknown);
      final afterUnknown = nextBridgeHealth(readbackUnknown, _monitorSleeping);
      expect(afterUnknown, readbackUnknown);
      expect(afterUnknown.readbackAxis, BridgeAxisState.unknown);

      final noTcp = _fold([_profile, _engineReady, _monitorListening]);
      expect(noTcp.tcpAxis, BridgeAxisState.unknown);
      expect(noTcp.readbackAxis, BridgeAxisState.up);
      final afterNoTcp = nextBridgeHealth(noTcp, _monitorSleeping);
      expect(afterNoTcp, noTcp);
      expect(afterNoTcp.readbackAxis, BridgeAxisState.up);

      final noEngine = _fold([_profile, _connected, _monitorListening]);
      expect(noEngine.engineAxis, BridgeAxisState.unknown);
      expect(noEngine.readbackAxis, BridgeAxisState.up);
      final afterNoEngine = nextBridgeHealth(noEngine, _monitorSleeping);
      expect(afterNoEngine, noEngine);
      expect(afterNoEngine.readbackAxis, BridgeAxisState.up);
    },
  );

  test('monitor sleeping is a cross-line health event, not a single line', () {
    expect(bridgeHealthFromLogLine(_monitorSleeping), isNull);
  });

  test('diagnostic monitor lines parse to null and never change health', () {
    final green = _fold(_fullGreen);
    for (final line in _diagnosticLines) {
      expect(bridgeHealthFromLogLine(line), isNull, reason: line);
      expect(nextBridgeHealth(green, line), green, reason: line);
    }
  });
}
