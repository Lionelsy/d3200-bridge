// A1-13 red-phase regression: a single helper stderr line — most importantly
// `[Bridge] audio profile=` — must never project as 「正常」. The earlier
// ready-only model treated any `ready` projection as green, so profile-only and
// engine+readback-without-TCP both read 「正常」.
//
// Deliberately uses only the older public API
// (label / isReady / isFailed / detail / lastError / state, and the two
// parser entry points), so this exact file can run against that earlier
// implementation to record the historic false positive. The full three-axis
// matrix lives in test/bridge_health_test.dart and needs BridgeAxisState /
// endToEndReady, which the earlier model cannot compile.
//
// R1–R4 are the red cases (fail on the earlier model), G1–G2 are guards that
// must stay green on both implementations.

import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:flutter_test/flutter_test.dart';

const _profile = '[Bridge] audio profile=shirt';
const _engineReady = 'pcm2blackhole ready: soundcore Work id=42 out=48000Hz/2ch';
const _monitorListening =
    '[Bridge] monitor listening on soundcore Work 48000.0Hz/2ch';
const _connected = '[Bridge] connected to 127.0.0.1:17890';
const _watchdogOutputSilent =
    '[Bridge] watchdog: output silent at device -> restart';

/// Folds helper lines through the stateful interpreter, starting cold.
BridgeHealth _fold(List<String> lines) {
  var health = const BridgeHealth.starting();
  for (final line in lines) {
    health = nextBridgeHealth(health, line);
  }
  return health;
}

void main() {
  group('A1-13 partial readiness (old-API red proof)', () {
    test('R1: profile= alone must not read 正常', () {
      final health = _fold([_profile]);
      expect(health.isReady, isTrue);
      expect(
        health.label,
        '未就绪',
        reason:
            'profile= is written before the device/engine is resolved; it '
            'proves no axis and must not claim 正常',
      );
    });

    test('R2: engine + monitor without TCP must not read 正常', () {
      final health = _fold([_profile, _engineReady, _monitorListening]);
      expect(health.isReady, isTrue);
      expect(
        health.label,
        '未就绪',
        reason:
            'engine and readback without the 17890 TCP line is exactly the '
            'partial state the old model reported as 正常',
      );
    });

    test('R3: the connected line is parsed and proves ready', () {
      final health = bridgeHealthFromLogLine(_connected);
      expect(
        health,
        isNotNull,
        reason: 'the TCP proof line must be interpreted, not ignored',
      );
      expect(health!.isReady, isTrue);
    });

    test('R4: the output-silent watchdog line is parsed and proves ready', () {
      final health = bridgeHealthFromLogLine(_watchdogOutputSilent);
      expect(
        health,
        isNotNull,
        reason: 'the watchdog verdict must reach the UI as a degraded ready',
      );
      expect(health!.isReady, isTrue);
      expect(health.isFailed, isFalse);
    });

    test('G1: all four proof lines read 正常', () {
      final health = _fold([
        _profile,
        _engineReady,
        _connected,
        _monitorListening,
      ]);
      expect(health.isReady, isTrue);
      expect(health.isFailed, isFalse);
      expect(health.label, '正常');
    });

    test('G2: a driver failure keeps its cause across the generic exit', () {
      final health = _fold([
        'device not found: soundcore Work',
        '[Bridge] helper exited (code 1) after 0s',
      ]);
      expect(health.isFailed, isTrue);
      expect(health.label, '异常');
      expect(health.detail, contains('未找到虚拟声卡'));
      expect(health.lastError, startsWith('device not found:'));
    });
  });
}
