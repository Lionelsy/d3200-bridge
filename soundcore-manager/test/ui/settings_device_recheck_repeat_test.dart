// 设备副本重校验弹窗：某行显示「已删除设备副本」后，行内「重新校验」按钮
// 不得再次打开删除确认弹窗或重复调用 controller，成功结果也不得被覆盖为不可用。

import 'dart:io';

import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_recheck_repeat_');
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

  testWidgets('已删除的行不得再次弹出确认并覆盖成功结果', (tester) async {
    const fileId = 1783917051;
    final c = SettingsControlsController();
    addTearDown(c.dispose);
    c.exportedPaths = const ['/tmp/1783917051_周会.opus'];
    c.deleteStatusById[fileId] = deleteStatus(
      DeviceDeleteStage.kept,
      DeviceDeleteReason.localIncomplete,
    );
    c.recheckResultById[fileId] = const DeviceDeleteRecheckResult.deleted();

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
            bridgeLogFile: _bridgeLogFile,
          ),
        ),
      ),
    );
    await tester.pump();
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (find
        .byKey(const ValueKey('settings-device-recheck'))
        .evaluate()
        .isEmpty) {
      if (DateTime.now().isAfter(deadline)) fail('设置页异步加载超时');
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.pump();
    }
    await tester.pump();

    final entry = find.byKey(const ValueKey('settings-device-recheck'));
    await tester.ensureVisible(entry);
    await tester.pump();
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);

    final row = find.byKey(const ValueKey('device-recheck-row-$fileId'));
    const initialStatus = '本地副本未确认 · 设备副本已保留';
    expect(
      find.descendant(of: row, matching: find.text(initialStatus)),
      findsOneWidget,
      reason: '打开弹窗时显示条目当前状态',
    );

    Finder confirmDialogFinder() => find.ancestor(
      of: find.text('确认删除设备副本？'),
      matching: find.byType(AlertDialog),
    );

    final run = find.byKey(const ValueKey('device-recheck-run-$fileId'));
    await tester.ensureVisible(run);
    await tester.pump();
    await tester.tap(run);
    await tester.pumpAndSettle();
    expect(find.text('确认删除设备副本？'), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: confirmDialogFinder(),
        matching: find.text('确认删除'),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    await tester.pump();

    expect(c.recheckCalls, [fileId]);
    final resultFinder = find.byKey(
      const ValueKey('device-recheck-result-$fileId'),
    );
    expect(resultFinder, findsOneWidget);
    String resultText() {
      final text = tester.widget<Text>(resultFinder);
      return text.data ?? text.textSpan?.toPlainText() ?? '';
    }

    expect(resultText(), '已删除设备副本');
    expect(
      find.descendant(of: row, matching: find.text(initialStatus)),
      findsNothing,
      reason: '结果出现后不再同时显示旧的初始状态标签',
    );

    // Mirror the real controller: the successful recheck records the stage as
    // `deleted`, so any later call returns `unavailable`.
    c.recheckResultById[fileId] = const DeviceDeleteRecheckResult.unavailable();

    // Pressing the row action again must not open another destructive
    // confirmation dialog or call the controller again.
    final runAgain = find.byKey(const ValueKey('device-recheck-run-$fileId'));
    if (runAgain.evaluate().isNotEmpty) {
      await tester.ensureVisible(runAgain);
      await tester.pump();
      await tester.tap(runAgain, warnIfMissed: false);
      await tester.pumpAndSettle();
    }
    expect(
      find.text('确认删除设备副本？'),
      findsNothing,
      reason: '已删除的行不应再次弹出删除确认',
    );
    expect(c.recheckCalls, [fileId], reason: '已删除的行不应再次调用重新校验');
    expect(resultFinder, findsOneWidget);
    expect(resultText(), '已删除设备副本');
    expect(
      find.descendant(of: row, matching: find.text(initialStatus)),
      findsNothing,
      reason: '结果持久显示时仍不出现旧的初始状态标签',
    );
    expect(tester.takeException(), isNull);
  });
}
