// Cross-line bridge health transitions around the idle readback monitor:
// sleeping/waking, watchdog and monitor failures, permission stickiness over
// engine/TCP failures, and fail-closed handling of a hand-built idle state.

import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:flutter_test/flutter_test.dart';

const String _profile = '[Bridge] audio profile=shirt';
const String _engineReady =
    'pcm2blackhole ready: soundcore Work id=42 out=48000Hz/2ch';
const String _monitorListening =
    '[Bridge] monitor listening on soundcore Work 48000.0Hz/2ch';
const String _connected = '[Bridge] connected to 127.0.0.1:17890';
const String _couldNotConnect = '[Bridge] could not connect to 127.0.0.1:17890';
const String _monitorSleeping = '[Bridge] monitor sleeping';
const String _monitorStartFailed =
    '[Bridge] monitor start failed: The operation could not be completed';
const String _outputSilent =
    '[Bridge] watchdog: output silent at device -> restart';
const String _engineRestartFailed =
    '[Bridge] engine restart failed: AudioUnit error';
const String _engineRestartSucceeded = '[Bridge] engine restart succeeded';
const String _permissionDenied =
    '[Bridge] microphone permission denied; no-hear watchdog disabled';

const List<String> _fullGreen = <String>[
  _profile,
  _engineReady,
  _monitorListening,
  _connected,
];

BridgeHealth _fold(List<String> lines) {
  var health = const BridgeHealth.starting();
  for (final line in lines) {
    health = nextBridgeHealth(health, line);
  }
  return health;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'idle monitor wakes through output-silent watchdog failure and engine restart recovery',
    () {
      var h = _fold(_fullGreen);
      expect(h.endToEndReady, isTrue);
      expect(h.label, '正常');
      expect(h.reason, isNull);
      expect(h.nextStep, isNull);
      expect(h.needsExplanation, isFalse);
      expect(h.axisSummary, '引擎：正常 · 链路：正常 · 回读：正常');

      h = nextBridgeHealth(h, _monitorSleeping);
      expect(h.state, BridgeState.ready);
      expect(h.engineAxis, BridgeAxisState.up);
      expect(h.tcpAxis, BridgeAxisState.up);
      expect(h.readbackAxis, BridgeAxisState.idle);
      expect(h.readbackCause, ReadbackCause.none);
      expect(h.readbackIdle, isTrue);
      expect(h.endToEndReady, isTrue);
      expect(h.label, '正常（空闲）');
      expect(h.reason, isNull);
      expect(h.nextStep, isNull);
      expect(h.axisSummary, '引擎：正常 · 链路：正常 · 回读：空闲');
      expect(h.needsExplanation, isFalse);

      h = nextBridgeHealth(h, _outputSilent);
      expect(h.state, BridgeState.ready);
      expect(h.engineAxis, BridgeAxisState.up);
      expect(h.tcpAxis, BridgeAxisState.up);
      expect(h.readbackAxis, BridgeAxisState.down);
      expect(h.readbackCause, ReadbackCause.outputSilent);
      expect(h.degraded, isTrue);
      expect(h.readbackIdle, isFalse);
      expect(h.endToEndReady, isFalse);
      expect(h.label, '未就绪');
      expect(h.reason, '未检测到虚拟麦克风输出，正在恢复');
      expect(h.nextStep, '等待桥接自动恢复，或查看桥接日志');
      expect(h.axisSummary, '引擎：正常 · 链路：正常 · 回读：未就绪');
      expect(h.needsExplanation, isTrue);

      h = nextBridgeHealth(h, _engineRestartSucceeded);
      expect(h.state, BridgeState.ready);
      expect(h.engineAxis, BridgeAxisState.up);
      expect(h.tcpAxis, BridgeAxisState.up);
      expect(h.readbackAxis, BridgeAxisState.up);
      expect(h.readbackCause, ReadbackCause.none);
      expect(h.degraded, isFalse);
      expect(h.endToEndReady, isTrue);
      expect(h.label, '正常');
      expect(h.reason, isNull);
      expect(h.nextStep, isNull);
      expect(h.axisSummary, '引擎：正常 · 链路：正常 · 回读：正常');
      expect(h.needsExplanation, isFalse);
    },
  );

  test(
    'monitor start failed stays degraded through engine restart and recovers on monitor listening',
    () {
      var h = _fold(<String>[..._fullGreen, _monitorSleeping]);
      expect(h.readbackIdle, isTrue);

      h = nextBridgeHealth(h, _monitorStartFailed);
      expect(h.state, BridgeState.ready);
      expect(h.engineAxis, BridgeAxisState.up);
      expect(h.tcpAxis, BridgeAxisState.up);
      expect(h.readbackAxis, BridgeAxisState.degraded);
      expect(h.readbackCause, ReadbackCause.monitorIssue);
      expect(h.degraded, isTrue);
      expect(h.detail, '回读检测未就绪，请检查麦克风权限');
      expect(h.reason, '回读检测未就绪，请检查麦克风权限');
      expect(h.nextStep, '检查麦克风权限后重试');
      expect(h.endToEndReady, isFalse);
      expect(h.label, '正常（受限）');
      expect(h.axisSummary, '引擎：正常 · 链路：正常 · 回读：受限');
      expect(h.needsExplanation, isTrue);
      expect(h.readbackIdle, isFalse);

      h = nextBridgeHealth(h, _engineRestartSucceeded);
      expect(h.state, BridgeState.ready);
      expect(h.readbackAxis, BridgeAxisState.degraded);
      expect(
        h.readbackCause,
        ReadbackCause.monitorIssue,
        reason: 'engine restart must not clear a monitor rebuild issue',
      );
      expect(h.degraded, isTrue);
      expect(h.reason, '回读检测中断，正在恢复');
      expect(h.nextStep, '等待桥接自动恢复，或查看桥接日志');
      expect(h.endToEndReady, isFalse);
      expect(h.label, '正常（受限）');
      expect(h.axisSummary, '引擎：正常 · 链路：正常 · 回读：受限');
      expect(h.needsExplanation, isTrue);

      h = nextBridgeHealth(h, _monitorListening);
      expect(h.state, BridgeState.ready);
      expect(h.engineAxis, BridgeAxisState.up);
      expect(h.tcpAxis, BridgeAxisState.up);
      expect(h.readbackAxis, BridgeAxisState.up);
      expect(h.readbackCause, ReadbackCause.none);
      expect(h.degraded, isFalse);
      expect(h.endToEndReady, isTrue);
      expect(h.label, '正常');
      expect(h.reason, isNull);
      expect(h.nextStep, isNull);
      expect(h.axisSummary, '引擎：正常 · 链路：正常 · 回读：正常');
      expect(h.needsExplanation, isFalse);
    },
  );

  test('permission denied is sticky from idle and monitor lines cannot clear it', () {
    var h = _fold(<String>[..._fullGreen, _monitorSleeping]);
    expect(h.readbackIdle, isTrue);

    h = nextBridgeHealth(h, _permissionDenied);
    expect(h.state, BridgeState.ready);
    expect(h.engineAxis, BridgeAxisState.up);
    expect(h.tcpAxis, BridgeAxisState.up);
    expect(h.readbackAxis, BridgeAxisState.degraded);
    expect(h.readbackCause, ReadbackCause.permission);
    expect(h.permissionSticky, isTrue);
    expect(h.degraded, isTrue);
    expect(h.readbackIdle, isFalse);
    expect(h.detail, microphonePermissionDetail);
    expect(h.reason, microphonePermissionReason);
    expect(h.nextStep, microphonePermissionNextStep);
    expect(h.endToEndReady, isFalse);
    expect(h.label, '正常（受限）');
    expect(h.axisSummary, '引擎：正常 · 链路：正常 · 回读：受限');
    expect(h.needsExplanation, isTrue);

    final afterSleep = nextBridgeHealth(h, _monitorSleeping);
    expect(afterSleep, h, reason: 'sleeping cannot erase permission degradation');
    expect(afterSleep.readbackAxis, BridgeAxisState.degraded);
    expect(afterSleep.readbackCause, ReadbackCause.permission);
    expect(afterSleep.readbackIdle, isFalse);
    expect(afterSleep.endToEndReady, isFalse);
    expect(afterSleep.label, '正常（受限）');
    expect(afterSleep.axisSummary, '引擎：正常 · 链路：正常 · 回读：受限');
    expect(afterSleep.needsExplanation, isTrue);

    final afterListen = nextBridgeHealth(h, _monitorListening);
    expect(afterListen.state, BridgeState.ready);
    expect(afterListen.engineAxis, BridgeAxisState.up);
    expect(afterListen.tcpAxis, BridgeAxisState.up);
    expect(afterListen.readbackAxis, BridgeAxisState.degraded);
    expect(afterListen.readbackCause, ReadbackCause.permission);
    expect(afterListen.permissionSticky, isTrue);
    expect(afterListen.degraded, isTrue);
    expect(afterListen.detail, microphonePermissionDetail);
    expect(afterListen.reason, microphonePermissionReason);
    expect(afterListen.nextStep, microphonePermissionNextStep);
    expect(afterListen.endToEndReady, isFalse);
    expect(afterListen.label, '正常（受限）');
    expect(afterListen.axisSummary, '引擎：正常 · 链路：正常 · 回读：受限');
    expect(afterListen.needsExplanation, isTrue);
  });

  test(
    'permission cause survives engine restart failure and returns with the recovered ready state',
    () {
      var h = _fold(<String>[..._fullGreen, _permissionDenied]);
      expect(h.readbackCause, ReadbackCause.permission);

      h = nextBridgeHealth(h, _engineRestartFailed);
      expect(h.state, BridgeState.failed);
      expect(h.isFailed, isTrue);
      expect(h.failureKind, BridgeFailureKind.engineRestart);
      expect(h.engineAxis, BridgeAxisState.down);
      expect(h.tcpAxis, BridgeAxisState.up);
      expect(h.readbackAxis, BridgeAxisState.degraded);
      expect(h.readbackCause, ReadbackCause.permission);
      expect(h.permissionSticky, isTrue);
      expect(h.lastError, _engineRestartFailed);
      expect(h.reason, '音频引擎重启失败，正在重试');
      expect(h.nextStep, '等待桥接自动重试，或查看桥接日志');
      expect(h.endToEndReady, isFalse);
      expect(h.label, '异常');
      expect(h.axisSummary, '引擎：未就绪 · 链路：正常 · 回读：受限');
      expect(h.needsExplanation, isTrue);

      h = nextBridgeHealth(h, _engineRestartSucceeded);
      expect(h.state, BridgeState.ready);
      expect(h.engineAxis, BridgeAxisState.up);
      expect(h.tcpAxis, BridgeAxisState.up);
      expect(h.readbackAxis, BridgeAxisState.degraded);
      expect(h.readbackCause, ReadbackCause.permission);
      expect(h.permissionSticky, isTrue);
      expect(h.degraded, isTrue);
      expect(h.reason, microphonePermissionReason);
      expect(h.nextStep, microphonePermissionNextStep);
      expect(h.endToEndReady, isFalse);
      expect(h.label, '正常（受限）');
      expect(h.axisSummary, '引擎：正常 · 链路：正常 · 回读：受限');
      expect(h.needsExplanation, isTrue);
      expect(h.readbackIdle, isFalse);
    },
  );

  test(
    'permission cause survives TCP connect failure and returns when connected recovers',
    () {
      var h = _fold(<String>[..._fullGreen, _permissionDenied]);
      expect(h.readbackCause, ReadbackCause.permission);

      h = nextBridgeHealth(h, _couldNotConnect);
      expect(h.state, BridgeState.failed);
      expect(h.isFailed, isTrue);
      expect(h.failureKind, BridgeFailureKind.tcpConnect);
      expect(h.engineAxis, BridgeAxisState.up);
      expect(h.tcpAxis, BridgeAxisState.down);
      expect(h.readbackAxis, BridgeAxisState.degraded);
      expect(h.readbackCause, ReadbackCause.permission);
      expect(h.permissionSticky, isTrue);
      expect(h.lastError, _couldNotConnect);
      expect(h.reason, '无法连接 App 的音频通道，请检查端口是否被占用');
      expect(h.nextStep, '释放 17890 端口再试');
      expect(h.endToEndReady, isFalse);
      expect(h.label, '异常');
      expect(h.axisSummary, '引擎：正常 · 链路：未就绪 · 回读：受限');
      expect(h.needsExplanation, isTrue);

      h = nextBridgeHealth(h, _connected);
      expect(h.state, BridgeState.ready);
      expect(h.engineAxis, BridgeAxisState.up);
      expect(h.tcpAxis, BridgeAxisState.up);
      expect(h.readbackAxis, BridgeAxisState.degraded);
      expect(h.readbackCause, ReadbackCause.permission);
      expect(h.permissionSticky, isTrue);
      expect(h.degraded, isTrue);
      expect(h.reason, microphonePermissionReason);
      expect(h.nextStep, microphonePermissionNextStep);
      expect(h.endToEndReady, isFalse);
      expect(h.label, '正常（受限）');
      expect(h.axisSummary, '引擎：正常 · 链路：正常 · 回读：受限');
      expect(h.needsExplanation, isTrue);
      expect(h.readbackIdle, isFalse);
    },
  );

  test('monitor sleeping leaves a manually built idle state without engine or TCP proof unchanged', () {
    const manual = BridgeHealth.ready(
      engineAxis: BridgeAxisState.unknown,
      tcpAxis: BridgeAxisState.unknown,
      readbackAxis: BridgeAxisState.idle,
    );
    expect(manual.endToEndReady, isFalse);
    expect(manual.readbackIdle, isTrue);
    expect(manual.label, '正常（空闲）');
    expect(manual.axisSummary, '引擎：未确认 · 链路：未确认 · 回读：空闲');
    expect(manual.reason, '音频引擎未就绪');
    expect(manual.nextStep, '等待桥接启动后重试');
    expect(manual.needsExplanation, isTrue);

    final after = nextBridgeHealth(manual, _monitorSleeping);
    expect(after, manual);
    expect(after.state, BridgeState.ready);
    expect(after.engineAxis, BridgeAxisState.unknown);
    expect(after.tcpAxis, BridgeAxisState.unknown);
    expect(after.readbackAxis, BridgeAxisState.idle);
    expect(after.readbackCause, ReadbackCause.none);
    expect(after.endToEndReady, isFalse);
    expect(after.label, '正常（空闲）');
    expect(after.axisSummary, '引擎：未确认 · 链路：未确认 · 回读：空闲');
    expect(after.needsExplanation, isTrue);
  });
}
