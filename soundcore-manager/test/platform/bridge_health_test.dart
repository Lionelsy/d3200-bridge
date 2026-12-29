// Bridge health: the helper's stderr is the only evidence the app has about
// 「soundcore Work」. These tests pin the three-axis model (engine / TCP / readback),
// the shutdown/retry edge cases that must not misreport, and the settings row
// that renders the reason and the next step instead of a bare 「正常」.

import 'dart:io';

import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/platform/bridge_service.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import '../support/settings_surface_isolation.dart';

/// A service that never spawns anything: these tests inject helper lines.
BridgeService _service() => BridgeService.forTesting(logSink: (_) {});

BridgeHealth _health(BridgeService service) => service.health.value;

/// Folds helper lines through the real stateful interpreter without a process.
BridgeHealth _fold(List<String> lines) {
  var health = const BridgeHealth.starting();
  for (final line in lines) {
    health = nextBridgeHealth(health, line);
  }
  return health;
}

const _profile = '[Bridge] audio profile=shirt';
const _engineReady =
    'pcm2blackhole ready: soundcore Work id=42 out=48000Hz/2ch';
const _monitorListening =
    '[Bridge] monitor listening on soundcore Work 48000.0Hz/2ch';
const _connected = '[Bridge] connected to 127.0.0.1:17890';
const _couldNotConnect = '[Bridge] could not connect to 127.0.0.1:17890';

/// The four lines the helper needs to prove every axis, in one order.
const _fullGreen = [_profile, _engineReady, _monitorListening, _connected];

/// Every ordering of [lines]; the merge must be order-independent.
Iterable<List<String>> _permutations(List<String> lines) sync* {
  if (lines.length <= 1) {
    yield List<String>.of(lines);
    return;
  }
  for (var i = 0; i < lines.length; i++) {
    final rest = List<String>.of(lines)..removeAt(i);
    for (final tail in _permutations(rest)) {
      yield [lines[i], ...tail];
    }
  }
}

BridgeHealth _ready({
  BridgeAxisState engine = BridgeAxisState.unknown,
  BridgeAxisState tcp = BridgeAxisState.unknown,
  BridgeAxisState readback = BridgeAxisState.unknown,
  String? detail,
  bool degraded = false,
  String? reason,
  String? nextStep,
}) => BridgeHealth.ready(
  detail: detail,
  degraded: degraded,
  engineAxis: engine,
  tcpAxis: tcp,
  readbackAxis: readback,
  reason: reason,
  nextStep: nextStep,
);

Future<void> _pumpSettings(
  WidgetTester tester,
  RecorderController controller, {
  Size size = const Size(720, 1600),
  double textScale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: controller,
      child: MaterialApp(
        theme: AppTheme.light,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: const SettingsScreen(
          initialCategory: SettingsCategory.audioDevice,
        ),
      ),
    ),
  );
  await tester.pump();
}

Finder _reasonText() => find.byKey(const ValueKey('settings-bridge-reason'));
Finder _nextStepText() =>
    find.byKey(const ValueKey('settings-bridge-next-step'));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  group('three-axis model', () {
    test('starting proves no axis; surfaces still suppress its cause', () {
      const health = BridgeHealth.starting();
      expect(health.state, BridgeState.starting);
      expect(health.engineAxis, BridgeAxisState.unknown);
      expect(health.tcpAxis, BridgeAxisState.unknown);
      expect(health.readbackAxis, BridgeAxisState.unknown);
      expect(health.endToEndReady, isFalse);
      // The public cause/action contract is non-null whenever the
      // bridge is not end-to-end ready. `needsExplanation` is the surface
      // gate and stays false for a cold start, so no page shows a warning.
      expect(health.reason, '桥接启动中');
      expect(health.nextStep, '等待桥接启动后重试');
      expect(health.needsExplanation, isFalse, reason: '冷启动不提示');
      expect(health.label, '启动中');
    });

    test('ready() defaults every axis to unknown (fail-closed)', () {
      const health = BridgeHealth.ready();
      expect(health.endToEndReady, isFalse);
      expect(health.label, '未就绪');
      expect(health.reason, '音频引擎未就绪');
      expect(health.nextStep, '等待桥接启动后重试');
      expect(health.needsExplanation, isTrue);
      expect(health.isDegraded, isFalse);
      expect(health.permissionSticky, isFalse);

      // The historical detail cannot make an unconfirmed bridge look healthy.
      const withDetail = BridgeHealth.ready(detail: '回读正常');
      expect(withDetail.endToEndReady, isFalse);
      expect(withDetail.label, '未就绪');
    });

    test('endToEndReady requires engine and TCP up and readback up or idle', () {
      final full = _ready(
        engine: BridgeAxisState.up,
        tcp: BridgeAxisState.up,
        readback: BridgeAxisState.up,
      );
      expect(full.endToEndReady, isTrue);
      expect(full.needsExplanation, isFalse);
      expect(full.reason, isNull);
      expect(full.nextStep, isNull);
      expect(full.label, '正常');

      // Two of three is still not green.
      final partial = _ready(
        engine: BridgeAxisState.up,
        tcp: BridgeAxisState.up,
      );
      expect(partial.endToEndReady, isFalse);
      expect(partial.label, '未就绪');
      expect(partial.reason, '回读检测未就绪');

      // An intentionally sleeping readback monitor is accepted end to end.
      final idle = _fold([..._fullGreen, '[Bridge] monitor sleeping']);
      expect(idle.endToEndReady, isTrue);
      expect(idle.needsExplanation, isFalse);
      expect(idle.reason, isNull);
      expect(idle.nextStep, isNull);
      expect(idle.label, '正常（空闲）');
    });

    test('axis-only differences compare unequal and notify once', () {
      final up = BridgeHealth.failed(
        detail: '音频引擎重启失败，正在重试',
        engineAxis: BridgeAxisState.up,
      );
      final down = BridgeHealth.failed(
        detail: '音频引擎重启失败，正在重试',
        engineAxis: BridgeAxisState.down,
      );
      expect(up, isNot(down));
      expect(up.hashCode, isNot(down.hashCode));

      final controller = RecorderController(loadPersistedState: false);
      addTearDown(controller.dispose);
      var notifications = 0;
      controller.addListener(() => notifications++);

      controller.updateBridgeHealth(up);
      expect(notifications, 1);
      controller.updateBridgeHealth(up);
      expect(notifications, 1, reason: 'identical health must not rebuild');
      controller.updateBridgeHealth(down);
      expect(notifications, 2, reason: 'an axis-only change must notify');
    });

    test('failed keeps detail as reason and a retry next step', () {
      const health = BridgeHealth.failed(detail: '音频引擎启动失败，正在重试');
      expect(health.state, BridgeState.failed);
      expect(health.label, '异常');
      expect(health.isFailed, isTrue);
      expect(health.reason, '音频引擎启动失败，正在重试');
      expect(health.nextStep, '查看桥接日志后重试');
      expect(health.needsExplanation, isTrue);
      expect(health.endToEndReady, isFalse);
    });

    test('axisSummary names engine, link and readback', () {
      final health = _ready(
        engine: BridgeAxisState.up,
        tcp: BridgeAxisState.unknown,
        readback: BridgeAxisState.degraded,
      );
      expect(health.axisSummary, '引擎：正常 · 链路：未确认 · 回读：受限');
    });
  });

  group('stderr → health', () {
    test('starts as starting; the helper profile line is not end-to-end ready', () {
      final service = _service();
      expect(_health(service).state, BridgeState.starting);
      expect(_health(service).label, '启动中');

      service.handleLogLineForTesting(_profile);

      final health = _health(service);
      expect(health.state, BridgeState.ready);
      expect(health.isFailed, isFalse);
      // profile= is written before the device is resolved: it proves nothing,
      // so it must not read as 「正常」.
      expect(health.label, '未就绪');
      expect(health.endToEndReady, isFalse);
      expect(health.engineAxis, BridgeAxisState.unknown);
      expect(health.tcpAxis, BridgeAxisState.unknown);
      expect(health.readbackAxis, BridgeAxisState.unknown);
      expect(health.reason, '音频引擎未就绪');
      expect(health.nextStep, isNotNull);
      expect(health.lastError, isNull);
    });

    test('the four proof lines reach end-to-end ready in any order', () {
      var seen = 0;
      for (final order in _permutations(_fullGreen)) {
        seen++;
        final health = _fold(order);
        expect(
          health.endToEndReady,
          isTrue,
          reason: 'order ${order.join(' | ')}',
        );
        expect(health.label, '正常');
        expect(health.reason, isNull);
        expect(health.nextStep, isNull);
      }
      expect(seen, 24);
    });

    test('profile / engine / monitor never claim a link that has not connected', () {
      final profileOnly = _fold([_profile]);
      expect(profileOnly.state, BridgeState.ready);
      expect(profileOnly.endToEndReady, isFalse);
      expect(profileOnly.label, '未就绪');

      final engineOnly = _fold([_profile, _engineReady]);
      expect(engineOnly.engineAxis, BridgeAxisState.up);
      expect(engineOnly.tcpAxis, BridgeAxisState.unknown);
      expect(engineOnly.readbackAxis, BridgeAxisState.unknown);
      expect(engineOnly.endToEndReady, isFalse);
      expect(engineOnly.label, '未就绪');
      expect(engineOnly.reason, '音频通道尚未接通');

      // monitor listening alone must not stand in for the TCP link.
      final monitorNoTcp = _fold([_profile, _engineReady, _monitorListening]);
      expect(monitorNoTcp.engineAxis, BridgeAxisState.up);
      expect(monitorNoTcp.readbackAxis, BridgeAxisState.up);
      expect(monitorNoTcp.tcpAxis, BridgeAxisState.unknown);
      expect(monitorNoTcp.endToEndReady, isFalse);
      expect(monitorNoTcp.label, '未就绪');
      expect(monitorNoTcp.reason, '音频通道尚未接通');
    });

    test('the connected line alone proves only TCP', () {
      final health = _fold([_connected]);
      expect(health.state, BridgeState.ready);
      expect(health.tcpAxis, BridgeAxisState.up);
      expect(health.engineAxis, BridgeAxisState.unknown);
      expect(health.readbackAxis, BridgeAxisState.unknown);
      expect(health.endToEndReady, isFalse);
      expect(health.label, '未就绪');
      expect(health.reason, '音频引擎未就绪');
    });

    test('engine + monitor + connected is the first end-to-end ready state', () {
      final health = _fold([
        _profile,
        _engineReady,
        _monitorListening,
        _connected,
      ]);
      expect(health.endToEndReady, isTrue);
      expect(health.reason, isNull);
      expect(health.nextStep, isNull);
      expect(health.label, '正常');
    });

    test('a missing soundcore Work fails with a driver hint and the raw line', () {
      final service = _service()
        ..handleLogLineForTesting('device not found: soundcore Work');

      final health = _health(service);
      expect(health.state, BridgeState.failed);
      expect(health.label, '异常');
      expect(health.detail, contains('soundcore Work'));
      expect(health.detail, contains('驱动'));
      expect(health.reason, health.detail);
      expect(health.nextStep, isNotNull);
      expect(health.lastError, 'device not found: soundcore Work');
      expect(health.engineAxis, BridgeAxisState.down);
      expect(health.failureKind, BridgeFailureKind.driver);
    });

    test('a device that cannot be bound fails', () {
      final service = _service()
        ..handleLogLineForTesting(
          'setDeviceID failed: Error Domain=NSOSStatusErrorDomain',
        );

      final health = _health(service);
      expect(health.isFailed, isTrue);
      expect(health.detail, contains('虚拟声卡'));
      expect(health.lastError, startsWith('setDeviceID failed'));
      expect(health.failureKind, BridgeFailureKind.deviceId);
      expect(health.reason, isNot(contains('Error Domain')));
    });

    test('engine start failure fails and keeps the raw line', () {
      const line =
          'engine start failed: Error Domain=com.apple.coreaudio.avfaudio '
          'Code=-10851 "(null)"';
      final service = _service()..handleLogLineForTesting(line);

      final health = _health(service);
      expect(health.isFailed, isTrue);
      expect(health.detail, contains('引擎'));
      expect(health.lastError, line);
      expect(health.failureKind, BridgeFailureKind.engineStart);
      expect(health.reason, isNot(contains('Error Domain')));
      expect(health.reason, isNot(contains('Code=')));
    });

    test('engine start failure keeps its cause across the exit', () {
      const line =
          'engine start failed: Error Domain=com.apple.coreaudio.avfaudio '
          'Code=-10851 "(null)"';
      final health = _fold([line, '[Bridge] helper exited (code 1) after 0s']);

      expect(health.isFailed, isTrue);
      expect(health.failureKind, BridgeFailureKind.engineStart);
      expect(health.detail, contains('引擎'));
      expect(health.detail, contains('正在重试'));
      expect(health.detail, isNot(contains('桥接进程已退出')));
      expect(health.lastError, line);
    });

    test('a helper exit fails and says it is retrying', () {
      final service = _service()
        ..handleLogLineForTesting(_profile)
        ..handleLogLineForTesting('[Bridge] helper exited (code 1) after 3s');

      final health = _health(service);
      expect(health.isFailed, isTrue);
      expect(health.detail, contains('重试'));
      expect(health.lastError, contains('helper exited (code 1)'));
      expect(health.failureKind, BridgeFailureKind.exit);
      expect(health.reason, health.detail);
      expect(health.nextStep, isNotNull);
    });

    test('an exit before the first ready line also fails', () {
      final service = _service()
        ..handleLogLineForTesting('[Bridge] helper exited (code 139) after 0s');

      expect(_health(service).isFailed, isTrue);
    });

    test('a failed readback monitor is degraded ready, not a device failure', () {
      final service = _service()
        ..handleLogLineForTesting(_profile)
        ..handleLogLineForTesting(_engineReady)
        ..handleLogLineForTesting(
          '[Bridge] monitor start failed: Error Domain=AVFoundationErrorDomain',
        );

      final health = _health(service);
      expect(
        health.isReady,
        isTrue,
        reason: 'the output engine is already running; only readback is lost',
      );
      expect(health.isFailed, isFalse);
      expect(health.detail, contains('回读'));
      expect(
        health.isDegraded,
        isTrue,
        reason: 'the output is up but the readback watchdog is gone',
      );
      expect(health.readbackAxis, BridgeAxisState.degraded);
      expect(health.readbackCause, ReadbackCause.monitorIssue);
      expect(health.engineAxis, BridgeAxisState.up);
      expect(health.endToEndReady, isFalse);
      expect(health.reason, contains('回读'));
      expect(health.reason, isNot(contains('没有输出')));
      expect(health.reason, isNot(contains('无声')));
    });

    test('engine + TCP up with readback degraded reads 正常（受限） but not green', () {
      final health = _fold([
        _profile,
        _engineReady,
        _connected,
        '[Bridge] monitor start failed: Error Domain=AVFoundationErrorDomain',
      ]);

      expect(health.isDegraded, isTrue);
      expect(health.label, '正常（受限）');
      expect(health.endToEndReady, isFalse);
      expect(health.engineAxis, BridgeAxisState.up);
      expect(health.tcpAxis, BridgeAxisState.up);
      expect(health.readbackAxis, BridgeAxisState.degraded);
      expect(health.reason, contains('回读'));
    });

    test('a failed engine restart is visible until the retry recovers', () {
      const failure =
          '[Bridge] engine restart failed (stage=engine start '
          'domain=com.apple.coreaudio.avfaudio code=-10851)';
      final failed = _fold([
        _profile,
        _engineReady,
        _monitorListening,
        _connected,
        failure,
      ]);

      expect(failed.isFailed, isTrue);
      expect(failed.detail, contains('重启'));
      expect(failed.lastError, failure);
      expect(failed.engineAxis, BridgeAxisState.down);
      expect(failed.failureKind, BridgeFailureKind.engineRestart);

      final recovered = nextBridgeHealth(
        failed,
        '[Bridge] engine restart succeeded',
      );
      expect(recovered.isReady, isTrue);
      expect(recovered.detail, '音频引擎已恢复');
      expect(recovered.isDegraded, isFalse);
      expect(recovered.engineAxis, BridgeAxisState.up);
      expect(recovered.tcpAxis, BridgeAxisState.up);
      expect(recovered.readbackAxis, BridgeAxisState.up);
      expect(recovered.endToEndReady, isTrue);
      expect(recovered.label, '正常');
    });

    test('engine restart success never revives driver, TCP or exit failures', () {
      final cases = <String, String>{
        'device not found: soundcore Work': BridgeFailureKind.driver.name,
        _couldNotConnect: BridgeFailureKind.tcpConnect.name,
        '[Bridge] helper exited (code 1) after 0s':
            BridgeFailureKind.exit.name,
        '[Bridge] start failed: boom': BridgeFailureKind.spawn.name,
        '[Bridge] helper not bundled; auto-start skipped':
            BridgeFailureKind.notBundled.name,
      };
      cases.forEach((line, kind) {
        final health = _fold([line, '[Bridge] engine restart succeeded']);
        expect(health.isFailed, isTrue, reason: 'after $line');
        expect(health.failureKind.name, kind);
        expect(health.lastError, line);
      });
    });

    test('normal shutdown chatter never fails a healthy bridge', () {
      final service = _service();
      for (final line in _fullGreen) {
        service.handleLogLineForTesting(line);
      }
      final before = _health(service);
      expect(before.endToEndReady, isTrue);

      service
        ..handleLogLineForTesting('[Bridge] stop: helper exited')
        ..handleLogLineForTesting('[Bridge] stop: idle');

      expect(_health(service), before);
      expect(_health(service).endToEndReady, isTrue);
      expect(_health(service).detail, '回读正常');
    });

    test('a live profile switch cannot resurrect a failed bridge', () {
      final service = _service()
        ..handleLogLineForTesting('device not found: soundcore Work')
        ..handleLogLineForTesting('[Bridge] audio profile=far (live)');

      expect(_health(service).isFailed, isTrue);
    });

    test(
      'a missing soundcore Work keeps its driver reason when the helper exits',
      () {
        final service = _service()
          ..handleLogLineForTesting('device not found: soundcore Work')
          ..handleLogLineForTesting('[Bridge] helper exited (code 1) after 0s');

        final health = _health(service);
        expect(health.isFailed, isTrue);
        expect(health.detail, '未找到虚拟声卡 soundcore Work，请检查驱动（正在重试）');
        expect(health.detail, contains('驱动'));
        expect(health.detail, contains('正在重试'));
        expect(health.failureKind, BridgeFailureKind.driver);
        expect(
          health.lastError,
          'device not found: soundcore Work',
          reason: 'the raw helper line stays available for diagnosis',
        );
      },
    );

    test('a setDeviceID failure keeps its reinstall action across the exit', () {
      const driverLine =
          'setDeviceID failed: Error Domain=NSOSStatusErrorDomain Code=-10851';
      final service = _service()
        ..handleLogLineForTesting(driverLine)
        ..handleLogLineForTesting('[Bridge] helper exited (code 139) after 2s');

      final health = _health(service);
      expect(health.isFailed, isTrue);
      expect(health.detail, '无法绑定虚拟声卡 soundcore Work，请重装驱动（正在重试）');
      expect(health.lastError, driverLine);
      expect(
        health.detail,
        isNot(contains('Error Domain')),
        reason: 'the OSStatus line is for the log, not the settings row',
      );
      expect(health.detail, isNot(contains('Code=')));
    });

    test('repeated driver attempts do not stack the retry suffix', () {
      final service = _service()
        ..handleLogLineForTesting('device not found: soundcore Work')
        ..handleLogLineForTesting('[Bridge] helper exited (code 1) after 0s')
        ..handleLogLineForTesting('device not found: soundcore Work')
        ..handleLogLineForTesting('[Bridge] helper exited (code 1) after 0s');

      final detail = _health(service).detail!;
      expect(detail, endsWith('（正在重试）'));
      expect(detail, isNot(contains('（正在重试）（正在重试）')));
      expect(detail, '未找到虚拟声卡 soundcore Work，请检查驱动（正在重试）');
    });

    test('the respawned helper startup line clears the driver failure', () {
      final service = _service()
        ..handleLogLineForTesting('device not found: soundcore Work')
        ..handleLogLineForTesting('[Bridge] helper exited (code 1) after 0s')
        ..handleLogLineForTesting(_profile);

      final health = _health(service);
      expect(health.isReady, isTrue);
      expect(health.detail, isNull);
      expect(health.lastError, isNull);
      expect(health.failureKind, BridgeFailureKind.none);
      // A new process re-proves every axis.
      expect(health.engineAxis, BridgeAxisState.unknown);
      expect(health.tcpAxis, BridgeAxisState.unknown);
      expect(health.readbackAxis, BridgeAxisState.unknown);
      expect(health.endToEndReady, isFalse);
    });

    test('a respawned helper must re-prove every axis after a green session', () {
      var health = _fold(_fullGreen);
      expect(health.endToEndReady, isTrue);

      health = nextBridgeHealth(
        health,
        '[Bridge] helper exited (code 1) after 0s',
      );
      expect(health.isFailed, isTrue);

      // App-side spawn boundary: nothing from the old process survives.
      health = nextBridgeHealth(health, '[Bridge] profile=shirt');
      expect(health.state, BridgeState.starting);
      expect(health.engineAxis, BridgeAxisState.unknown);
      expect(health.tcpAxis, BridgeAxisState.unknown);
      expect(health.readbackAxis, BridgeAxisState.unknown);
      expect(health.endToEndReady, isFalse);

      // The new process's profile line only proves it started.
      health = nextBridgeHealth(health, _profile);
      expect(health.state, BridgeState.ready);
      expect(health.endToEndReady, isFalse);
      expect(health.label, '未就绪');
    });

    test('could not connect fails the TCP axis and survives the exit', () {
      final service = _service()
        ..handleLogLineForTesting(_couldNotConnect);

      final failed = _health(service);
      expect(failed.isFailed, isTrue);
      expect(failed.tcpAxis, BridgeAxisState.down);
      expect(failed.failureKind, BridgeFailureKind.tcpConnect);
      expect(failed.reason, contains('音频通道'));
      expect(failed.nextStep, contains('17890'));
      expect(failed.endToEndReady, isFalse);

      service.handleLogLineForTesting('[Bridge] helper exited (code 1) after 0s');

      final health = _health(service);
      expect(health.isFailed, isTrue);
      expect(health.failureKind, BridgeFailureKind.tcpConnect);
      expect(
        health.reason,
        contains('音频通道'),
        reason: 'the exit must not degrade to 「桥接进程已退出」',
      );
      expect(health.reason, isNot(contains('桥接进程已退出')));
      expect(health.endToEndReady, isFalse);
      expect(health.detail, endsWith('（正在重试）'));
      expect(health.reason, endsWith('（正在重试）'));
      expect(health.lastError, _couldNotConnect);

      // The next retry repeats the same line; the suffix must not stack.
      service.handleLogLineForTesting(_couldNotConnect);
      final retried = _health(service);
      expect(retried.reason, endsWith('（正在重试）'));
      expect(retried.reason, isNot(contains('（正在重试）（正在重试）')));
      expect(retried.lastError, _couldNotConnect);
    });

    test('a later connected line clears a could-not-connect failure', () {
      final health = _fold([
        _couldNotConnect,
        '[Bridge] helper exited (code 1) after 0s',
        _connected,
      ]);

      expect(health.isReady, isTrue);
      expect(health.tcpAxis, BridgeAxisState.up);
      expect(health.endToEndReady, isFalse, reason: 'engine/readback unknown');
      expect(health.reason, '音频引擎未就绪');
    });

    test('monitor watchdog lines limit readback without claiming silence', () {
      const causes = <String, ReadbackCause>{
        '[Bridge] monitor stopped -> restart': ReadbackCause.monitorIssue,
        '[Bridge] monitor tap has not delivered; rebuilding monitor':
            ReadbackCause.monitorIssue,
        // The stale-tap verdict is recovered by the engine restart it
        // requests, not by a new `monitor listening` line.
        '[Bridge] watchdog: monitor tap stale -> restart':
            ReadbackCause.monitorStale,
      };
      for (final entry in causes.entries) {
        final line = entry.key;
        final health = _fold([..._fullGreen, line]);
        expect(health.isFailed, isFalse, reason: line);
        expect(health.readbackAxis, BridgeAxisState.degraded, reason: line);
        expect(health.readbackCause, entry.value, reason: line);
        expect(health.endToEndReady, isFalse, reason: line);
        expect(health.reason, contains('回读'), reason: line);
        expect(
          health.reason,
          isNot(contains('没有输出')),
          reason: '$line is a monitor fault, not a silent device',
        );
        expect(health.reason, isNot(contains('无声')), reason: line);
      }
    });

    test('a stale monitor tap recovers on the restart it requested', () {
      final limited = _fold([
        ..._fullGreen,
        '[Bridge] watchdog: monitor tap stale -> restart',
      ]);
      expect(limited.readbackCause, ReadbackCause.monitorStale);
      expect(limited.endToEndReady, isFalse);

      final recovered = nextBridgeHealth(
        limited,
        '[Bridge] engine restart succeeded',
      );
      expect(recovered.isReady, isTrue);
      expect(recovered.readbackAxis, BridgeAxisState.up);
      expect(recovered.readbackCause, ReadbackCause.none);
      expect(recovered.endToEndReady, isTrue);
      expect(recovered.label, '正常');
      expect(recovered.reason, isNull);
    });

    test('output silent is the only no-output evidence and recovers on restart', () {
      final silent = _fold([
        ..._fullGreen,
        '[Bridge] watchdog: output silent at device -> restart',
      ]);
      expect(silent.readbackAxis, BridgeAxisState.down);
      expect(silent.readbackCause, ReadbackCause.outputSilent);
      expect(silent.endToEndReady, isFalse);
      expect(silent.reason, contains('未检测到虚拟麦克风输出'));
      expect(silent.label, '未就绪');

      final recovered = nextBridgeHealth(
        silent,
        '[Bridge] engine restart succeeded',
      );
      expect(recovered.engineAxis, BridgeAxisState.up);
      expect(recovered.readbackAxis, BridgeAxisState.up);
      expect(recovered.endToEndReady, isTrue);
      expect(recovered.label, '正常');
      expect(recovered.reason, isNull);
    });

    test('output silent stays down until a real recovery line', () {
      final silent = _fold([
        ..._fullGreen,
        '[Bridge] watchdog: output silent at device -> restart',
      ]);
      expect(silent.endToEndReady, isFalse);

      // Queue/profile chatter is not recovery evidence.
      final quiet = nextBridgeHealth(
        silent,
        '[Bridge] queue 0/0 dsp=xrun=0',
      );
      expect(quiet.endToEndReady, isFalse);
      expect(quiet.readbackAxis, BridgeAxisState.down);
      expect(quiet.readbackCause, ReadbackCause.outputSilent);
    });

    test('engine restart success does not re-arm a broken monitor', () {
      final limited = _fold([
        _profile,
        _engineReady,
        _connected,
        '[Bridge] monitor start failed: boom',
      ]);
      expect(limited.readbackAxis, BridgeAxisState.degraded);

      final afterRestart = nextBridgeHealth(
        limited,
        '[Bridge] engine restart succeeded',
      );
      expect(afterRestart.isReady, isTrue);
      expect(afterRestart.engineAxis, BridgeAxisState.up);
      expect(afterRestart.readbackAxis, BridgeAxisState.degraded);
      expect(afterRestart.readbackCause, ReadbackCause.monitorIssue);
      expect(afterRestart.endToEndReady, isFalse);
      expect(afterRestart.reason, contains('回读'));
    });

    test('a failed monitor start recovers on a later monitor listening', () {
      final limited = _fold([
        _profile,
        _engineReady,
        _connected,
        '[Bridge] monitor start failed: boom',
      ]);
      expect(limited.readbackAxis, BridgeAxisState.degraded);
      expect(limited.readbackCause, ReadbackCause.monitorIssue);
      expect(limited.endToEndReady, isFalse);

      final recovered = nextBridgeHealth(limited, _monitorListening);
      expect(recovered.readbackAxis, BridgeAxisState.up);
      expect(recovered.readbackCause, ReadbackCause.none);
      expect(recovered.endToEndReady, isTrue);
      expect(recovered.label, '正常');
    });

    test('monitor issues recover on the next monitor listening', () {
      final limited = _fold([
        ..._fullGreen,
        '[Bridge] watchdog: monitor tap stale -> restart',
      ]);
      expect(limited.endToEndReady, isFalse);

      final recovered = nextBridgeHealth(limited, _monitorListening);
      expect(recovered.readbackAxis, BridgeAxisState.up);
      expect(recovered.readbackCause, ReadbackCause.none);
      expect(recovered.endToEndReady, isTrue);
      expect(recovered.label, '正常');
    });

    test('a stale permission line cannot clear an active failure', () {
      final failed = _fold([
        _profile,
        'device not found: soundcore Work',
        '[Bridge] microphone permission denied; no-hear watchdog disabled',
      ]);
      expect(failed.isFailed, isTrue);
      expect(failed.failureKind, BridgeFailureKind.driver);
      expect(failed.engineAxis, BridgeAxisState.down);
      expect(failed.reason, contains('虚拟声卡'));
      expect(failed.reason, isNot(microphonePermissionReason));
    });

    test(
      'missing microphone permission is degraded, with one system action',
      () {
        final service = _service()
          ..handleLogLineForTesting(
            '[Bridge] microphone permission denied; no-hear watchdog disabled',
          );

        final health = _health(service);
        expect(
          health.isReady,
          isTrue,
          reason: 'audio still flows; only the silent-output detector is off',
        );
        expect(health.isDegraded, isTrue);
        expect(health.permissionSticky, isTrue);
        expect(health.readbackAxis, BridgeAxisState.degraded);
        expect(health.readbackCause, ReadbackCause.permission);
        expect(health.detail, microphonePermissionDetail);
        expect(health.detail, contains('麦克风权限'));
        expect(health.detail, contains('系统设置'));
        expect(health.detail, isNot(contains('watchdog')));
        // The short copy is what every surface renders; it must fit the menu
        // bar's two-line budget even with the prefix and next step.
        expect(health.reason, microphonePermissionReason);
        expect(health.nextStep, microphonePermissionNextStep);
        expect(health.endToEndReady, isFalse);
      },
    );

    test('an undetermined permission after 10s is also degraded', () {
      final service = _service()
        ..handleLogLineForTesting(
          '[Bridge] microphone permission still undetermined after 10s; '
          'no-hear watchdog disabled',
        );

      final health = _health(service);
      expect(health.isDegraded, isTrue);
      expect(health.detail, microphonePermissionDetail);
      expect(health.reason, microphonePermissionReason);
    });

    test('monitor listening cannot hide the permission warning', () {
      final service = _service()
        ..handleLogLineForTesting(
          '[Bridge] microphone permission denied; no-hear watchdog disabled',
        )
        ..handleLogLineForTesting(_monitorListening)
        ..handleLogLineForTesting('[Bridge] engine restart succeeded');

      final health = _health(service);
      expect(health.isDegraded, isTrue);
      expect(health.detail, microphonePermissionDetail);
      expect(health.reason, microphonePermissionReason);
      expect(health.readbackAxis, BridgeAxisState.degraded);
      expect(health.readbackCause, ReadbackCause.permission);
    });

    test('permission with engine and TCP up reads 正常（受限）, never green', () {
      final health = _fold([
        _profile,
        _engineReady,
        _connected,
        '[Bridge] microphone permission denied; no-hear watchdog disabled',
      ]);
      expect(health.engineAxis, BridgeAxisState.up);
      expect(health.tcpAxis, BridgeAxisState.up);
      expect(health.readbackAxis, BridgeAxisState.degraded);
      expect(health.label, '正常（受限）');
      expect(health.endToEndReady, isFalse);
      expect(health.reason, microphonePermissionReason);
      expect(health.nextStep, microphonePermissionNextStep);
    });

    test('permission before TCP merges later TCP and engine evidence', () {
      final permissionFirst = _fold([
        _profile,
        '[Bridge] microphone permission denied; no-hear watchdog disabled',
      ]);
      expect(permissionFirst.readbackCause, ReadbackCause.permission);
      expect(permissionFirst.readbackAxis, BridgeAxisState.degraded);

      final withTcp = nextBridgeHealth(permissionFirst, _connected);
      expect(withTcp.tcpAxis, BridgeAxisState.up);
      expect(withTcp.engineAxis, BridgeAxisState.unknown);
      expect(withTcp.readbackAxis, BridgeAxisState.degraded);
      expect(withTcp.readbackCause, ReadbackCause.permission);
      expect(withTcp.detail, microphonePermissionDetail);
      expect(withTcp.reason, microphonePermissionReason);
      expect(withTcp.nextStep, microphonePermissionNextStep);
      expect(withTcp.endToEndReady, isFalse);
      expect(withTcp.label, '未就绪');

      final withEngine = nextBridgeHealth(withTcp, _engineReady);
      expect(withEngine.engineAxis, BridgeAxisState.up);
      expect(withEngine.tcpAxis, BridgeAxisState.up);
      expect(withEngine.readbackAxis, BridgeAxisState.degraded);
      expect(withEngine.readbackCause, ReadbackCause.permission);
      expect(withEngine.detail, microphonePermissionDetail);
      expect(withEngine.reason, microphonePermissionReason);
      expect(withEngine.nextStep, microphonePermissionNextStep);
      expect(withEngine.endToEndReady, isFalse);
      expect(withEngine.label, '正常（受限）');
      expect(withEngine.needsExplanation, isTrue);
    });

    test('sleeping and monitor listening cannot clear the permission warning', () {
      final sleeping = _fold([
        _profile,
        _engineReady,
        _connected,
        '[Bridge] microphone permission denied; no-hear watchdog disabled',
        '[Bridge] monitor sleeping',
      ]);
      expect(sleeping.readbackCause, ReadbackCause.permission);
      expect(sleeping.readbackAxis, BridgeAxisState.degraded);
      expect(sleeping.endToEndReady, isFalse);
      expect(sleeping.label, '正常（受限）');
      expect(sleeping.reason, microphonePermissionReason);
      expect(sleeping.nextStep, microphonePermissionNextStep);

      final woke = nextBridgeHealth(sleeping, _monitorListening);
      expect(woke.readbackCause, ReadbackCause.permission);
      expect(woke.readbackAxis, BridgeAxisState.degraded);
      expect(woke.endToEndReady, isFalse);
      expect(woke.label, '正常（受限）');
      expect(woke.reason, microphonePermissionReason);
      expect(woke.nextStep, microphonePermissionNextStep);
    });

    test('the app-side spawn boundary clears the permission warning', () {
      final service = _service()
        ..handleLogLineForTesting(
          '[Bridge] microphone permission denied; no-hear watchdog disabled',
        )
        ..handleLogLineForTesting('[Bridge] profile=shirt');

      final health = _health(service);
      expect(health.state, BridgeState.starting);
      expect(health.isDegraded, isFalse);
      expect(health.detail, isNull);
      expect(health.permissionSticky, isFalse);
      expect(health.readbackAxis, BridgeAxisState.unknown);
    });

    test('an unrelated helper line leaves the health unchanged', () {
      final service = _service()..handleLogLineForTesting(_profile);
      final before = _health(service);

      service.handleLogLineForTesting('[Bridge] queue 0/0 dsp=xruns=0');

      expect(_health(service), before);
    });

    test('a reinstall hint when the bundled helper is missing', () async {
      final temp = Directory.systemTemp.createTempSync('soundcore_bridge_hp_');
      addTearDown(() {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      });
      final service = BridgeService.forTesting(
        logSink: (_) {},
        profileFile: File('${temp.path}/audio_profile.json'),
        helperPath: '${temp.path}/missing/pcm2blackhole',
      );

      service.start();
      // The missing-helper branch is synchronous up to its first await.
      expect(_health(service).isFailed, isTrue);
      expect(_health(service).detail, contains('内置桥接'));
      expect(_health(service).lastError, contains('helper not bundled'));
      expect(_health(service).reason, isNotNull);
      expect(_health(service).nextStep, contains('重新安装'));

      await service.stop();
    }, skip: Platform.isMacOS ? false : 'macOS-only bridge');
  });

  group('copy contract', () {
    const failingLines = [
      'device not found: soundcore Work',
      'setDeviceID failed: Error Domain=NSOSStatusErrorDomain Code=-10851',
      'engine start failed: Error Domain=com.apple.coreaudio.avfaudio '
          'Code=-10851 "(null)"',
      '[Bridge] engine restart failed (stage=engine start '
          'domain=com.apple.coreaudio.avfaudio code=-10851)',
      '[Bridge] start failed: Permission denied',
      '[Bridge] helper not bundled at /Applications',
      '[Bridge] helper exited (code 1) after 0s',
      _couldNotConnect,
      '[Bridge] monitor start failed: Error Domain=AVFoundationErrorDomain',
      '[Bridge] monitor stopped -> restart',
      '[Bridge] monitor tap has not delivered; rebuilding monitor',
      '[Bridge] watchdog: monitor tap stale -> restart',
      '[Bridge] watchdog: output silent at device -> restart',
    ];

    test('every parsed limited state has a reason and a next step', () {
      for (final line in failingLines) {
        final health = _fold([line]);
        expect(health.reason, isNotNull, reason: line);
        expect(health.nextStep, isNotNull, reason: line);
        expect(health.endToEndReady, isFalse, reason: line);
      }
    });

    test('parser copy never exposes raw OS or helper text', () {
      const forbidden = [
        'Error Domain',
        'Code=',
        'NSOSStatus',
        'AVFoundationErrorDomain',
        'com.apple',
        'device not found',
        'setDeviceID failed',
      ];
      for (final line in failingLines) {
        final health = _fold([line]);
        for (final token in forbidden) {
          expect(health.reason, isNot(contains(token)), reason: '$line → reason');
          expect(
            health.nextStep,
            isNot(contains(token)),
            reason: '$line → nextStep',
          );
        }
        if (health.lastError != null) {
          expect(
            health.reason,
            isNot(health.lastError),
            reason: '$line: lastError is diagnosis data, not UI copy',
          );
        }
      }
    });
  });

  group('RecorderController.updateBridgeHealth', () {
    test('dedupes identical health and notifies on a real change', () {
      final controller = RecorderController(loadPersistedState: false);
      addTearDown(controller.dispose);

      var notifications = 0;
      controller.addListener(() => notifications++);

      const starting = BridgeHealth.starting();
      controller.updateBridgeHealth(starting);
      expect(notifications, 0, reason: 'the default is already starting');

      controller.updateBridgeHealth(_ready(engine: BridgeAxisState.up));
      expect(notifications, 1);
      expect(controller.bridgeHealth.engineAxis, BridgeAxisState.up);

      controller.updateBridgeHealth(_ready(engine: BridgeAxisState.up));
      expect(notifications, 1, reason: 'identical health must not rebuild');
    });
  });

  testWidgets('settings explains every unconfirmed axis and never shows a bare 正常', (
    tester,
  ) async {
    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);

    await _pumpSettings(tester, controller);

    expect(find.text('桥接状态'), findsOneWidget);
    final row = find.byKey(const ValueKey('settings-bridge-status'));

    // Negative matrix: no single-axis evidence may read as 「正常」.
    for (final lines in const <List<String>>[
      [_profile],
      [_profile, _engineReady],
      [_profile, _engineReady, _monitorListening],
      [_connected],
    ]) {
      controller.updateBridgeHealth(_fold(lines));
      await tester.pump();
      expect(controller.bridgeHealth.endToEndReady, isFalse, reason: '$lines');
      expect(
        find.descendant(of: row, matching: find.text('正常')),
        findsNothing,
        reason: '$lines',
      );
      expect(
        find.descendant(of: row, matching: find.text('正常（受限）')),
        findsNothing,
        reason: '$lines',
      );
      expect(_reasonText(), findsOneWidget, reason: '$lines');
      expect(_nextStepText(), findsOneWidget, reason: '$lines');
    }

    // engine + readback up, TCP never connected: the exact partial state the
    // old model reported as 「正常」.
    controller.updateBridgeHealth(
      _fold([_profile, _engineReady, _monitorListening]),
    );
    await tester.pump();

    expect(
      find.descendant(of: row, matching: find.text('未就绪')),
      findsOneWidget,
    );

    expect(
      tester.widget<Text>(find.byKey(const ValueKey('settings-bridge-axes'))).data,
      '引擎：正常 · 链路：未确认 · 回读：正常',
    );
    final reason = tester.widget<Text>(_reasonText()).data!;
    expect(reason, '音频通道尚未接通');
    expect(tester.widget<Text>(_reasonText()).style?.color, AppColors.warning);
    final nextStep = tester.widget<Text>(_nextStepText()).data!;
    expect(nextStep, '确认 17890 端口空闲后重试');
    expect(tester.widget<Text>(_nextStepText()).style?.color, AppColors.warning);
    expect(tester.widget<Text>(_reasonText()).maxLines, isNull);

    // Adding the TCP line is the only thing that turns it green.
    controller.updateBridgeHealth(
      nextBridgeHealth(controller.bridgeHealth, _connected),
    );
    await tester.pump();
    expect(
      find.descendant(of: row, matching: find.text('正常')),
      findsOneWidget,
    );
    expect(_reasonText(), findsNothing);
    expect(_nextStepText(), findsNothing);
    expect(find.byKey(const ValueKey('settings-bridge-axes')), findsNothing);

    // Engine + TCP up, readback degraded: 「正常（受限）」 with a warning.
    controller.updateBridgeHealth(
      _fold([..._fullGreen, '[Bridge] monitor start failed: boom']),
    );
    await tester.pump();
    expect(
      find.descendant(of: row, matching: find.text('正常（受限）')),
      findsOneWidget,
    );
    expect(
      tester.widget<Text>(_reasonText()).data,
      '回读检测未就绪，请检查麦克风权限',
    );
    expect(tester.widget<Text>(_reasonText()).style?.color, AppColors.warning);
    expect(
      find.descendant(of: row, matching: find.text('正常')),
      findsNothing,
    );

    // A failure turns the same row into a danger message.
    controller.updateBridgeHealth(
      _fold(['device not found: soundcore Work']),
    );
    await tester.pump();
    expect(
      find.descendant(of: row, matching: find.text('异常')),
      findsOneWidget,
    );
    final failure = find.text('未找到虚拟声卡 soundcore Work，请检查驱动');
    expect(failure, findsOneWidget);
    expect(tester.widget<Text>(failure).style?.color, AppColors.dangerText);
    expect(
      tester.widget<Text>(failure).maxLines,
      isNull,
      reason: 'long failure text must wrap, not ellipsize',
    );
    expect(find.textContaining('device not found'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'settings shows the short permission cause and never the raw helper text',
    (tester) async {
      final controller = RecorderController(loadPersistedState: false);
      addTearDown(controller.dispose);

      controller.updateBridgeHealth(
        _fold([
          _profile,
          _engineReady,
          _connected,
          '[Bridge] microphone permission denied; no-hear watchdog disabled',
        ]),
      );
      await _pumpSettings(tester, controller);

      final row = find.byKey(const ValueKey('settings-bridge-status'));
      expect(
        find.descendant(of: row, matching: find.text('正常（受限）')),
        findsOneWidget,
      );
      expect(tester.widget<Text>(_reasonText()).data, microphonePermissionReason);
      expect(
        tester.widget<Text>(_nextStepText()).data,
        microphonePermissionNextStep,
      );
      expect(
        tester.widget<Text>(_reasonText()).style?.color,
        AppColors.warning,
      );
      // The legacy long detail is diagnostic only.
      expect(find.text(microphonePermissionDetail), findsNothing);
      expect(find.textContaining('watchdog'), findsNothing);
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('settings-bridge-axes'))).data,
        contains('回读：受限'),
      );

      controller.updateBridgeHealth(
        _fold([
          'device not found: soundcore Work',
          '[Bridge] helper exited (code 1) after 0s',
        ]),
      );
      await tester.pump();

      expect(
        find.descendant(of: row, matching: find.text('异常')),
        findsOneWidget,
      );
      expect(find.textContaining('正在重试'), findsOneWidget);
      expect(
        find.textContaining('device not found'),
        findsNothing,
        reason: 'lastError is diagnosis data, not settings copy',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'settings never lets the legacy detail mask an unconfirmed axis',
    (tester) async {
      final controller = RecorderController(loadPersistedState: false);
      addTearDown(controller.dispose);
      controller.updateBridgeHealth(
        const BridgeHealth.ready(
          detail: '回读正常',
          reason: '音频通道尚未接通',
          engineAxis: BridgeAxisState.up,
        ),
      );

      await _pumpSettings(tester, controller);

      expect(
        find.descendant(
          of: find.byKey(const ValueKey('settings-bridge-status')),
          matching: find.text('未就绪'),
        ),
        findsOneWidget,
      );
      expect(tester.widget<Text>(_reasonText()).data, '音频通道尚未接通');
      expect(find.text('回读正常'), findsNothing);
      expect(tester.takeException(), isNull);

      // detail-only partial: the row must derive the cause from the axes and
      // never echo the old detail.
      controller.updateBridgeHealth(
        const BridgeHealth.ready(
          detail: '回读正常',
          engineAxis: BridgeAxisState.up,
          tcpAxis: BridgeAxisState.up,
        ),
      );
      await tester.pump();
      expect(tester.widget<Text>(_reasonText()).data, '回读检测未就绪');
      expect(find.text('回读正常'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('520×1600 @2.0×: a partial bridge reason wraps without overflow', (
    tester,
  ) async {
    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);
    controller.updateBridgeHealth(
      _fold([_profile, _engineReady, _monitorListening]),
    );

    await _pumpSettings(
      tester,
      controller,
      size: const Size(520, 1600),
      textScale: 2,
    );
    // The always-rendered join-mode row makes the diagnostics section a
    // little taller at 2x; scroll it into view and assert it wraps cleanly.
    final list = find.byType(ListView).first;
    for (var i = 0; i < 12 && _reasonText().evaluate().isEmpty; i++) {
      await tester.drag(list, const Offset(0, -200));
      await tester.pump();
    }

    expect(_reasonText(), findsOneWidget);
    expect(_nextStepText(), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('settings-bridge-status')),
        matching: find.text('未就绪'),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
}
