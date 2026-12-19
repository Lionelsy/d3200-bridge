// The settings page, the workbench and the menu-bar snapshot must all
// explain a bridge that is not end-to-end ready with the *same* reason and
// next step. These tests drive one controller through one stderr sequence and
// compare the rendered strings, not paraphrases.

import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/home_screen.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import '../support/settings_surface_isolation.dart';

const _profile = '[Bridge] audio profile=shirt';
const _engineReady = 'pcm2blackhole ready: soundcore Work id=42 out=48000Hz/2ch';
const _monitorListening =
    '[Bridge] monitor listening on soundcore Work 48000.0Hz/2ch';
const _connected = '[Bridge] connected to 127.0.0.1:17890';
const _fullGreen = [_profile, _engineReady, _monitorListening, _connected];

/// A controller that never touches the real library directory but still uses
/// the production [BridgeHealth] projection.
class _SurfacesController extends RecorderController {
  _SurfacesController() : super(loadPersistedState: false) {
    connected = true;
  }

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  bool get shouldShowAutoDeleteNotice => false;
}

/// Feeds lines through the production stateful interpreter, like the wiring in
/// main.dart does with `BridgeService.health`.
void _feed(RecorderController controller, List<String> lines) {
  var health = controller.bridgeHealth;
  for (final line in lines) {
    health = nextBridgeHealth(health, line);
  }
  controller.updateBridgeHealth(health);
}

Future<void> _pumpSettings(
  WidgetTester tester,
  RecorderController controller,
) async {
  tester.view.physicalSize = const Size(720, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: controller,
      child: MaterialApp(
        theme: AppTheme.light,
        home: const SettingsScreen(),
      ),
    ),
  );
  await tester.pump();
}

Future<void> _pumpHome(
  WidgetTester tester,
  RecorderController controller,
) async {
  tester.view.physicalSize = const Size(800, 700);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: controller,
      child: MaterialApp(theme: AppTheme.light, home: const HomeScreen()),
    ),
  );
  await tester.pump();
}

String _settingsReason(WidgetTester tester) =>
    tester
        .widget<Text>(find.byKey(const ValueKey('settings-bridge-reason')))
        .data!;

String _settingsNextStep(WidgetTester tester) =>
    tester
        .widget<Text>(find.byKey(const ValueKey('settings-bridge-next-step')))
        .data!;

InlineBanner _homeNotice(WidgetTester tester) =>
    tester.widget<InlineBanner>(
      find.byKey(const ValueKey('workbench-bridge-notice')),
    );

void _expectSettingsCause(
  WidgetTester tester,
  RecorderController controller, {
  required String status,
  required String reason,
  required String nextStep,
}) {
  expect(controller.errorMessage, isNull);
  expect(controller.bridgeHealth.endToEndReady, isFalse);
  expect(
    find.descendant(
      of: find.byKey(const ValueKey('settings-bridge-status')),
      matching: find.text(status),
    ),
    findsOneWidget,
  );
  expect(_settingsReason(tester), reason);
  expect(_settingsNextStep(tester), nextStep);
  expect(
    find.descendant(
      of: find.byKey(const ValueKey('settings-bridge-status')),
      matching: find.text('正常'),
    ),
    findsNothing,
  );
}

void _expectMenuAndHomeAgree(
  WidgetTester tester,
  RecorderController controller, {
  required String menuPrefix,
  required String reason,
  required String nextStep,
}) {
  expect(controller.errorMessage, isNull);
  expect(controller.bridgeHealth.endToEndReady, isFalse);

  // Menu-bar snapshot (the same string the popover error row renders).
  final snapshot = MenuBarSnapshot.fromController(controller);
  expect(snapshot.error, '$menuPrefix：$reason；$nextStep');
  expect(snapshot.error, contains(reason));
  expect(snapshot.error, contains(nextStep));
  expect(snapshot.toJson()['error'], snapshot.error);
  expect(snapshot.toJson().keys, hasLength(25));

  // Home workbench.
  final notice = _homeNotice(tester);
  expect(notice.title, reason);
  expect(notice.message, nextStep);
  expect(
    find.descendant(
      of: find.byKey(const ValueKey('workbench-bridge-notice')),
      matching: find.text(reason),
    ),
    findsOneWidget,
  );
  expect(
    find.descendant(
      of: find.byKey(const ValueKey('workbench-bridge-notice')),
      matching: find.text(nextStep),
    ),
    findsOneWidget,
  );
  // The default-input notice is not a fourth bridge axis: with an
  // unknown audio-input status the bridge cause must stay the only banner.
  expect(
    find.byKey(const ValueKey('workbench-default-input-notice')),
    findsNothing,
    reason: 'an unknown default-input status must stay silent on Home',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  testWidgets('engine + monitor without TCP: one cause, three surfaces', (
    tester,
  ) async {
    final c = _SurfacesController();
    addTearDown(c.dispose);
    _feed(c, [_profile, _engineReady, _monitorListening]);

    await _pumpSettings(tester, c);
    _expectSettingsCause(
      tester,
      c,
      status: '未就绪',
      reason: '音频通道尚未接通',
      nextStep: '确认 17890 端口空闲后重试',
    );

    await _pumpHome(tester, c);
    _expectMenuAndHomeAgree(
      tester,
      c,
      menuPrefix: '桥接未就绪',
      reason: '音频通道尚未接通',
      nextStep: '确认 17890 端口空闲后重试',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('engine + TCP without readback: one cause, three surfaces', (
    tester,
  ) async {
    final c = _SurfacesController();
    addTearDown(c.dispose);
    _feed(c, [_profile, _engineReady, _connected]);

    await _pumpSettings(tester, c);
    _expectSettingsCause(
      tester,
      c,
      status: '未就绪',
      reason: '回读检测未就绪',
      nextStep: '检查麦克风权限后重试',
    );

    await _pumpHome(tester, c);
    _expectMenuAndHomeAgree(
      tester,
      c,
      menuPrefix: '桥接未就绪',
      reason: '回读检测未就绪',
      nextStep: '检查麦克风权限后重试',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('permission degradation: the short cause reaches all surfaces', (
    tester,
  ) async {
    final c = _SurfacesController();
    addTearDown(c.dispose);
    _feed(c, [
      _profile,
      _engineReady,
      _connected,
      '[Bridge] microphone permission denied; no-hear watchdog disabled',
    ]);

    await _pumpSettings(tester, c);
    _expectSettingsCause(
      tester,
      c,
      status: '正常（受限）',
      reason: microphonePermissionReason,
      nextStep: microphonePermissionNextStep,
    );

    await _pumpHome(tester, c);
    _expectMenuAndHomeAgree(
      tester,
      c,
      menuPrefix: '桥接未就绪',
      reason: microphonePermissionReason,
      nextStep: microphonePermissionNextStep,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a helper exit: all three surfaces show the same retry cause', (
    tester,
  ) async {
    final c = _SurfacesController();
    addTearDown(c.dispose);
    _feed(c, [..._fullGreen, '[Bridge] helper exited (code 1) after 0s']);

    await _pumpSettings(tester, c);
    _expectSettingsCause(
      tester,
      c,
      status: '异常',
      reason: '桥接进程已退出，正在重试',
      nextStep: '等待桥接自动重试，或查看桥接日志',
    );

    await _pumpHome(tester, c);
    _expectMenuAndHomeAgree(
      tester,
      c,
      menuPrefix: '桥接异常',
      reason: '桥接进程已退出，正在重试',
      nextStep: '等待桥接自动重试，或查看桥接日志',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a failure appears and clears on all surfaces together', (
    tester,
  ) async {
    final c = _SurfacesController();
    addTearDown(c.dispose);
    _feed(c, _fullGreen);
    expect(c.bridgeHealth.endToEndReady, isTrue);

    await _pumpSettings(tester, c);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('settings-bridge-status')),
        matching: find.text('正常'),
      ),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('settings-bridge-reason')), findsNothing);
    await _pumpHome(tester, c);
    expect(find.byKey(const ValueKey('workbench-bridge-notice')), findsNothing);
    expect(MenuBarSnapshot.fromController(c).error, isNull);

    // A helper exit must surface the same cause everywhere.
    _feed(c, ['[Bridge] helper exited (code 1) after 0s']);
    await _pumpSettings(tester, c);
    _expectSettingsCause(
      tester,
      c,
      status: '异常',
      reason: '桥接进程已退出，正在重试',
      nextStep: '等待桥接自动重试，或查看桥接日志',
    );
    await _pumpHome(tester, c);
    _expectMenuAndHomeAgree(
      tester,
      c,
      menuPrefix: '桥接异常',
      reason: '桥接进程已退出，正在重试',
      nextStep: '等待桥接自动重试，或查看桥接日志',
    );

    // A respawn re-proves all three axes: the notices disappear together.
    _feed(c, [
      '[Bridge] profile=shirt',
      _profile,
      _engineReady,
      _monitorListening,
      _connected,
    ]);
    expect(c.bridgeHealth.endToEndReady, isTrue);

    await _pumpSettings(tester, c);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('settings-bridge-status')),
        matching: find.text('正常'),
      ),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('settings-bridge-reason')), findsNothing);
    expect(find.byKey(const ValueKey('settings-bridge-next-step')), findsNothing);
    await _pumpHome(tester, c);
    expect(find.byKey(const ValueKey('workbench-bridge-notice')), findsNothing);
    expect(MenuBarSnapshot.fromController(c).error, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('engine-unknown partial: Settings and Home explain, menu stays compact', (
    tester,
  ) async {
    final c = _SurfacesController();
    addTearDown(c.dispose);
    // `audio profile=` alone: the helper has spoken, but no axis is proven.
    _feed(c, [_profile]);

    await _pumpSettings(tester, c);
    _expectSettingsCause(
      tester,
      c,
      status: '未就绪',
      reason: '音频引擎未就绪',
      nextStep: '等待桥接启动后重试',
    );

    await _pumpHome(tester, c);
    final notice = _homeNotice(tester);
    expect(notice.title, '音频引擎未就绪');
    expect(notice.message, '等待桥接启动后重试');
    // The menu bar deliberately keeps its engine-axis-up rule: a 300 pt
    // popover must not flash a cold-start line before the engine is proven.
    expect(MenuBarSnapshot.fromController(c).error, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a cold start stays silent on Home and in the menu bar', (
    tester,
  ) async {
    final c = _SurfacesController();
    addTearDown(c.dispose);
    expect(c.bridgeHealth.state, BridgeState.starting);

    await _pumpSettings(tester, c);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('settings-bridge-status')),
        matching: find.text('启动中'),
      ),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('settings-bridge-reason')), findsNothing);

    await _pumpHome(tester, c);
    expect(find.byKey(const ValueKey('workbench-bridge-notice')), findsNothing);
    expect(MenuBarSnapshot.fromController(c).error, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'idle readback is quiet on Settings, Home and the menu bar',
    (tester) async {
      final c = _SurfacesController();
      addTearDown(c.dispose);
      _feed(c, [..._fullGreen, '[Bridge] monitor sleeping']);
      expect(c.bridgeHealth.endToEndReady, isTrue);
      expect(c.bridgeHealth.reason, isNull);
      expect(c.bridgeHealth.nextStep, isNull);

      await _pumpSettings(tester, c);
      final row = find.byKey(const ValueKey('settings-bridge-status'));
      expect(
        find.descendant(of: row, matching: find.text('正常（空闲）')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: row, matching: find.text('正常')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('settings-bridge-reason')), findsNothing);
      expect(
        find.byKey(const ValueKey('settings-bridge-next-step')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('settings-bridge-axes')), findsNothing);

      await _pumpHome(tester, c);
      expect(find.byKey(const ValueKey('workbench-bridge-notice')), findsNothing);
      expect(
        find.byKey(const ValueKey('workbench-default-input-notice')),
        findsNothing,
      );
      final snapshot = MenuBarSnapshot.fromController(c);
      expect(snapshot.error, isNull);
      expect(snapshot.toJson().keys, hasLength(25));

      // Waking the monitor returns the same row to the plain ready label.
      _feed(c, [_monitorListening]);
      await _pumpSettings(tester, c);
      expect(
        find.descendant(of: row, matching: find.text('正常')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: row, matching: find.text('正常（空闲）')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('settings-bridge-reason')), findsNothing);
      expect(
        find.byKey(const ValueKey('settings-bridge-next-step')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
