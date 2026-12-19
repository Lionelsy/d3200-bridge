// 设置页「音频链路」组：守护开关前的分隔线与上方「设为默认输入」按钮、
// 下方开关标题之间都应留出至少 8 pt 的纵向间距，不能被 1 pt 分隔线直接贴住。

import 'dart:io';

import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';

const _pipelineGroup = ValueKey('settings-audio-pipeline-group');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppTestRoot root;
  late File settingsFile;
  late File bridgeLogFile;

  setUpAll(() async {
    root = await installAppTestRoot('anker_settings_pipeline_spacing_');
    settingsFile = await appTestSettingsFile();
    bridgeLogFile = File('${root.root.path}/bridge.log');
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(root);
  });

  setUp(() async {
    installSettingsSurfaceIsolation();
    AppSettingsStore.debugFileOverride = null;
    if (await settingsFile.exists()) await settingsFile.delete();
    if (await bridgeLogFile.exists()) await bridgeLogFile.delete();
  });

  tearDown(() {
    AppSettingsStore.debugFileOverride = null;
    clearSettingsSurfaceIsolation();
  });

  Future<void> settle(
    WidgetTester tester,
    bool Function() done, {
    required String reason,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (!done()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('等待超时：$reason');
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.pump();
    }
    await tester.pump();
  }

  testWidgets('「音频链路」守护开关前的分隔线与上下内容各留至少 8 pt 间距', (
    tester,
  ) async {
    final c = SettingsControlsController();
    addTearDown(c.dispose);
    tester.view.physicalSize = const Size(720, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: c,
        child: MaterialApp(
          theme: AppTheme.light,
          home: SettingsScreen(
            key: UniqueKey(),
            bridgeLogFile: bridgeLogFile,
          ),
        ),
      ),
    );
    await tester.pump();
    await settle(
      tester,
      () =>
          find
              .byKey(const ValueKey('settings-notify-master'))
              .evaluate()
              .isNotEmpty &&
          find
              .byKey(const ValueKey('settings-monitor-idle-sleep'))
              .evaluate()
              .isNotEmpty &&
          find.text('正在读取服务配置…').evaluate().isEmpty,
      reason: '设置页异步行加载完成',
    );

    final pipeline = find.byKey(_pipelineGroup);
    final dividers = find.descendant(
      of: pipeline,
      matching: find.byType(Divider),
    );
    expect(
      dividers,
      findsNWidgets(7),
      reason: '六个既有信息行分隔线 + 守护开关前的 1 条分隔线',
    );

    // 组内最后一条分隔线位于「设为默认输入」按钮与守护开关之间。
    final dividerFinder = dividers.at(dividers.evaluate().length - 1);
    final divider = tester.widget<Divider>(dividerFinder);
    final theme = DividerTheme.of(tester.element(dividerFinder));
    final thickness = divider.thickness ?? theme.thickness ?? 0.0;
    final dividerBox = tester.getRect(dividerFinder);
    // 分隔线画在 Divider 盒子的垂直中心；height 可能是 1，也可能是带间距的 32。
    final hairlineTop = dividerBox.center.dy - thickness / 2;
    final hairlineBottom = dividerBox.center.dy + thickness / 2;

    final button = find.byKey(const ValueKey('settings-fix-default-input'));
    expect(button, findsOneWidget);
    final buttonBottom = tester.getRect(button).bottom;

    final switchTitle = find.descendant(
      of: find.byKey(const ValueKey('settings-auto-restore-input')),
      matching: find.text('防止蓝牙耳机抢走麦克风'),
    );
    expect(switchTitle, findsOneWidget);
    final switchTitleTop = tester.getRect(switchTitle).top;

    final gapAbove = hairlineTop - buttonBottom;
    expect(
      gapAbove,
      greaterThanOrEqualTo(AppSpacing.sm - 0.5),
      reason:
          '「设为默认输入」按钮底边到分隔线应留至少 ${AppSpacing.sm} pt，'
          '当前仅 $gapAbove pt',
    );
    final gapBelow = switchTitleTop - hairlineBottom;
    expect(
      gapBelow,
      greaterThanOrEqualTo(AppSpacing.sm - 0.5),
      reason:
          '分隔线到「防止蓝牙耳机抢走麦克风」标题顶边应留至少 ${AppSpacing.sm} pt，'
          '当前仅 $gapBelow pt',
    );
    expect(tester.takeException(), isNull);
  });
}
