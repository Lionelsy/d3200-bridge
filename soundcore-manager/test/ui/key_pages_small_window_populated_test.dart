// Small-window settings page with populated groups at 2.0x text.
//
// Scrolls to each lazily-built settings group in a 720x560 and a 320x740
// window, waits for that group's own asynchronous load before asserting, and
// proves no layout overflow occurs along the way.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';

late AppTestRoot _root;
late File _settingsFile;
late File _bridgeLogFile;

const _settingsJson = <String, Object?>{
  'monitorSleepWhenIdle': false,
  'wifiJoinMode': 'auto',
  'alertSoundEnabled': false,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_settings_small_window_');
    _settingsFile = await appTestSettingsFile();
    _bridgeLogFile = File('${_root.root.path}/bridge.log');
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    installSettingsSurfaceIsolation();
    AppSettingsStore.debugFileOverride = null;
    if (await _settingsFile.exists()) await _settingsFile.delete();
    if (await _bridgeLogFile.exists()) await _bridgeLogFile.delete();
  });

  tearDown(() {
    AppSettingsStore.debugFileOverride = null;
    clearSettingsSurfaceIsolation();
  });

  Finder switchOf(String key) => find.descendant(
    of: find.byKey(ValueKey(key)),
    matching: find.byType(Switch),
  );

  Future<void> pumpUntil(
    WidgetTester tester,
    bool Function() done, {
    required String reason,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (!done()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('timed out waiting for $reason');
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.pump();
    }
    await tester.pump();
  }

  Future<void> scrollGroupIntoView(
    WidgetTester tester,
    String groupKey, {
    required String label,
  }) async {
    expect(tester.takeException(), isNull);
    final target = find.byKey(ValueKey(groupKey));
    final list = find.byType(ListView).first;
    for (var i = 0; i < 100 && target.evaluate().isEmpty; i++) {
      await tester.drag(list, const Offset(0, -300));
      await tester.pump();
      expect(tester.takeException(), isNull);
    }
    expect(target, findsOneWidget, reason: '设置页必须能滚到「$label」分组');
    await tester.ensureVisible(target);
    await tester.pump();
    expect(tester.takeException(), isNull);
  }

  Future<void> runScenario(WidgetTester tester, Size size) async {
    await tester.runAsync(() async {
      await _settingsFile.parent.create(recursive: true);
      await _settingsFile.writeAsString(jsonEncode(_settingsJson));
      await _bridgeLogFile.writeAsString('[Bridge] ready: test fixture\n');
    });

    final c = SettingsControlsController(
      loginItemService: SilentLoginItemService(),
    );
    addTearDown(c.dispose);

    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: c,
        child: MaterialApp(
          theme: AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(2)),
            child: child!,
          ),
          home: SettingsScreen(
            key: UniqueKey(),
            bridgeLogFile: _bridgeLogFile,
            canAutoJoinProbe: () async => true,
          ),
        ),
      ),
    );
    await tester.pump();

    // 1. Transfer group: auto-join capability probe + async settings load.
    await scrollGroupIntoView(tester, 'settings-transfer-group', label: '传输');
    await pumpUntil(
      tester,
      () => find
          .byKey(const ValueKey('settings-auto-join-softap'))
          .evaluate()
          .isNotEmpty,
      reason: '自动连接热点开关渲染',
    );
    final autoJoin = find.byKey(const ValueKey('settings-auto-join-softap'));
    expect(autoJoin, findsOneWidget);
    final joinMode = find.byKey(const ValueKey('settings-wifi-join-mode'));
    expect(joinMode, findsOneWidget);
    final joinWidget = tester.widget(joinMode);
    if (joinWidget is SegmentedButton<WifiJoinMode>) {
      expect(joinWidget.selected, {WifiJoinMode.auto});
    } else if (joinWidget is PopupMenuButton<WifiJoinMode>) {
      expect(joinWidget.initialValue, WifiJoinMode.auto);
    } else {
      fail('unexpected join mode control: ${joinWidget.runtimeType}');
    }
    final transfer = find.byKey(const ValueKey('settings-transfer-group'));
    expect(
      tester.getRect(joinMode).right,
      lessThanOrEqualTo(tester.getRect(transfer).right + 0.5),
      reason: 'join mode control stays inside the content column',
    );
    expect(tester.takeException(), isNull);

    // 2. Diagnostics group: monitor-sleep async echo + bridge log actions.
    await scrollGroupIntoView(
      tester,
      'settings-diagnostics-group',
      label: '诊断',
    );
    await pumpUntil(
      tester,
      () => find
          .byKey(const ValueKey('settings-monitor-idle-sleep'))
          .evaluate()
          .isNotEmpty,
      reason: '空闲时暂停回读监听行加载',
    );
    expect(
      tester.widget<Switch>(switchOf('settings-monitor-idle-sleep')).value,
      isFalse,
      reason: 'preloaded monitorSleepWhenIdle=false must echo back',
    );
    final logCopy = find.byKey(const ValueKey('settings-bridge-log-copy'));
    final logOpen = find.byKey(const ValueKey('settings-bridge-log-open'));
    expect(logCopy, findsOneWidget);
    expect(logOpen, findsOneWidget);
    expect(tester.widget<TextButton>(logCopy).onPressed, isNotNull);
    expect(tester.widget<TextButton>(logOpen).onPressed, isNotNull);
    expect(tester.takeException(), isNull);

    // 3. Notifications group: master default on + alert sound async echo.
    await scrollGroupIntoView(
      tester,
      'settings-notifications-group',
      label: '提醒',
    );
    await pumpUntil(
      tester,
      () => find
          .byKey(const ValueKey('settings-notify-master'))
          .evaluate()
          .isNotEmpty,
      reason: '提醒设置异步加载',
    );
    final master = tester.widget<Switch>(
      switchOf('settings-notify-master'),
    );
    expect(master.value, isTrue);
    expect(master.onChanged, isNotNull);
    expect(
      tester.widget<Switch>(switchOf('settings-alert-sound')).value,
      isFalse,
      reason: 'preloaded alertSoundEnabled=false must echo back',
    );
    expect(tester.takeException(), isNull);

    // 4. Startup group: launch-at-login reachable and hit-testable.
    await scrollGroupIntoView(
      tester,
      'settings-startup-group',
      label: '启动与窗口',
    );
    final launch = find.byKey(const ValueKey('settings-launch-at-login'));
    await tester.ensureVisible(launch);
    await tester.pump();
    await pumpUntil(
      tester,
      () => find.text('登录时自动启动').hitTestable().evaluate().isNotEmpty,
      reason: '登录时自动启动进入可点击视口',
    );
    expect(launch, findsOneWidget);
    expect(find.byKey(const ValueKey('settings-silent-start')), findsOneWidget);
    expect(find.byKey(const ValueKey('settings-hide-on-close')), findsOneWidget);
    expect(tester.takeException(), isNull);
  }

  testWidgets(
    'Settings 720x560 at 2.0x exposes auto-join, diagnostics, '
    'notifications and startup without overflow',
    (tester) async {
      await runScenario(tester, const Size(720, 560));
    },
  );

  testWidgets(
    'Settings 320x740 at 2.0x exposes auto-join, diagnostics, '
    'notifications and startup without overflow',
    (tester) async {
      await runScenario(tester, const Size(320, 740));
    },
  );
}
