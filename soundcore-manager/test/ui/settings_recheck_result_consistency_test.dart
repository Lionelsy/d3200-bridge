// 设备副本复核弹窗：初始状态统一称呼「设备副本」，执行结果出现后不再同时显示
// 旧状态；「保留：…」结果中的原因不重复“保留”且不混用“设备文件/设备录音”。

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
    _root = await installAppTestRoot('anker_recheck_consistency_');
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

  SettingsControlsController newController() {
    final c = SettingsControlsController();
    addTearDown(c.dispose);
    return c;
  }

  Future<void> pumpSettings(
    WidgetTester tester,
    SettingsControlsController controller,
  ) async {
    tester.view.physicalSize = const Size(720, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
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
  }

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

  Future<void> settleControls(WidgetTester tester) async {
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
      reason: '设置页异步加载完成',
    );
  }

  Future<void> openRecheckDialog(WidgetTester tester) async {
    final entry = find.byKey(const ValueKey('settings-device-recheck'));
    await tester.ensureVisible(entry);
    await tester.pump();
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
  }

  Future<void> confirmRun(WidgetTester tester, int fileId) async {
    final run = find.byKey(ValueKey('device-recheck-run-$fileId'));
    await tester.ensureVisible(run);
    await tester.pump();
    await tester.tap(run);
    await tester.pumpAndSettle();
    expect(find.text('确认删除设备副本？'), findsOneWidget);
    final confirmDialog = find.ancestor(
      of: find.text('确认删除设备副本？'),
      matching: find.byType(AlertDialog),
    );
    await tester.tap(
      find.descendant(
        of: confirmDialog,
        matching: find.text('确认删除'),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    await tester.pump();
    expect(find.text('确认删除设备副本？'), findsNothing);
  }

  String resultTextOf(WidgetTester tester, int fileId) {
    final text = tester.widget<Text>(
      find.byKey(ValueKey('device-recheck-result-$fileId')),
    );
    return text.data ?? text.textSpan?.toPlainText() ?? '';
  }

  TextButton runButtonOf(WidgetTester tester, int fileId) => tester
      .widget<TextButton>(find.byKey(ValueKey('device-recheck-run-$fileId')));

  Finder rowOf(int fileId) => find.byKey(ValueKey('device-recheck-row-$fileId'));

  testWidgets('复核弹窗初始状态标签统一使用设备副本', (tester) async {
    final c = newController();
    final cases = <(int, String, DeviceDeleteStatus, String)>[
      (
        1783917051,
        '本地不完整',
        deleteStatus(
          DeviceDeleteStage.kept,
          DeviceDeleteReason.localIncomplete,
        ),
        '本地副本未确认 · 设备副本已保留',
      ),
      (
        1783917052,
        '状态未知',
        deleteStatus(
          DeviceDeleteStage.unknown,
          DeviceDeleteReason.awaitingConfirmation,
        ),
        '删除状态未知 · 设备副本可能仍在',
      ),
      (
        1783917053,
        '暂停过',
        deleteStatus(DeviceDeleteStage.kept, DeviceDeleteReason.pausedTake),
        '本次录音包含暂停 · 设备副本已保留',
      ),
      (
        1783917054,
        '清单不一致',
        deleteStatus(
          DeviceDeleteStage.kept,
          DeviceDeleteReason.manifestMismatch,
          localCopyConfirmed: true,
        ),
        '本地副本已确认 · 设备副本与本地不一致，已保留',
      ),
      (
        1783917055,
        '清单已过期',
        deleteStatus(
          DeviceDeleteStage.kept,
          DeviceDeleteReason.manifestStale,
        ),
        '设备副本在结束录音后发生变化 · 已保留',
      ),
      (
        1783917056,
        '设备仍在',
        deleteStatus(DeviceDeleteStage.kept, DeviceDeleteReason.stillPresent),
        '设备上仍有该设备副本 · 可重试删除',
      ),
      (
        1783917057,
        '已被新录音取代',
        deleteStatus(
          DeviceDeleteStage.kept,
          DeviceDeleteReason.supersededByNewTake,
        ),
        '已开始新录音 · 上一条设备副本已保留',
      ),
      (
        1783917058,
        '编号已变化',
        deleteStatus(DeviceDeleteStage.kept, DeviceDeleteReason.fileIdReused),
        '设备副本编号已变化 · 已保留',
      ),
      (
        1783917059,
        '未开启删除',
        deleteStatus(
          DeviceDeleteStage.kept,
          DeviceDeleteReason.autoDeleteDisabled,
        ),
        '未开启用完删除 · 设备副本已保留',
      ),
      (
        1783917060,
        '设备拒绝',
        deleteStatus(DeviceDeleteStage.kept, DeviceDeleteReason.ackRejected),
        '设备拒绝了删除请求 · 设备副本已保留',
      ),
    ];
    c.exportedPaths = [
      for (final entry in cases) '/tmp/${entry.$1}_${entry.$2}.opus',
    ];
    for (final entry in cases) {
      c.deleteStatusById[entry.$1] = entry.$3;
    }

    await pumpSettings(tester, c);
    await settleControls(tester);
    await openRecheckDialog(tester);

    for (final entry in cases) {
      final row = rowOf(entry.$1);
      expect(row, findsOneWidget, reason: '条目 ${entry.$1} 应展示');
      expect(
        find.descendant(of: row, matching: find.text(entry.$4)),
        findsOneWidget,
        reason: '条目 ${entry.$1} 初始状态文案精确匹配：${entry.$4}',
      );
    }

    final dialogTexts = tester
        .widgetList<Text>(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(Text),
          ),
        )
        .map((text) => text.data ?? text.textSpan?.toPlainText() ?? '')
        .toList();
    expect(dialogTexts, isNotEmpty);
    for (final text in dialogTexts) {
      expect(
        text,
        isNot(contains('设备文件')),
        reason: '弹窗文案不得混用「设备文件」：$text',
      );
      expect(
        text,
        isNot(contains('设备录音')),
        reason: '弹窗文案不得混用「设备录音」：$text',
      );
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('结果出现后不再显示初始状态标签', (tester) async {
    final c = newController();
    const deletedId = 1783917061;
    const keptId = 1783917062;
    const unavailableId = 1783917063;
    const deletedInitial = '本地副本未确认 · 设备副本已保留';
    const keptInitial = '删除状态未知 · 设备副本可能仍在';
    const unavailableInitial = '本次录音包含暂停 · 设备副本已保留';

    c.exportedPaths = const [
      '/tmp/1783917061_待删.opus',
      '/tmp/1783917062_将保留.opus',
      '/tmp/1783917063_不可用.opus',
    ];
    c.deleteStatusById[deletedId] = deleteStatus(
      DeviceDeleteStage.kept,
      DeviceDeleteReason.localIncomplete,
    );
    c.deleteStatusById[keptId] = deleteStatus(
      DeviceDeleteStage.unknown,
      DeviceDeleteReason.awaitingConfirmation,
    );
    c.deleteStatusById[unavailableId] = deleteStatus(
      DeviceDeleteStage.kept,
      DeviceDeleteReason.pausedTake,
    );
    c.recheckResultById[deletedId] = const DeviceDeleteRecheckResult.deleted();
    c.recheckResultById[keptId] = const DeviceDeleteRecheckResult.kept(
      DeviceDeleteReason.pausedTake,
    );
    c.recheckResultById[unavailableId] =
        const DeviceDeleteRecheckResult.unavailable();

    await pumpSettings(tester, c);
    await settleControls(tester);
    await openRecheckDialog(tester);

    for (final (id, initial) in const [
      (deletedId, deletedInitial),
      (keptId, keptInitial),
      (unavailableId, unavailableInitial),
    ]) {
      expect(
        find.descendant(of: rowOf(id), matching: find.text(initial)),
        findsOneWidget,
        reason: '执行前显示初始状态：$id',
      );
      expect(
        find.byKey(ValueKey('device-recheck-result-$id')),
        findsNothing,
        reason: '执行前不显示结果：$id',
      );
      expect(runButtonOf(tester, id).onPressed, isNotNull);
    }

    await confirmRun(tester, deletedId);
    expect(resultTextOf(tester, deletedId), '已删除设备副本');
    expect(
      find.descendant(
        of: rowOf(deletedId),
        matching: find.text(deletedInitial),
      ),
      findsNothing,
      reason: 'deleted 结果出现后不再显示旧状态标签',
    );
    expect(
      runButtonOf(tester, deletedId).onPressed,
      isNull,
      reason: '已删除后按钮禁用',
    );

    await confirmRun(tester, keptId);
    expect(resultTextOf(tester, keptId), '保留：本次录音包含暂停');
    expect(
      find.descendant(of: rowOf(keptId), matching: find.text(keptInitial)),
      findsNothing,
      reason: 'kept 结果出现后不再显示旧状态标签',
    );
    expect(
      runButtonOf(tester, keptId).onPressed,
      isNotNull,
      reason: '保留结果仍可重新校验',
    );

    await confirmRun(tester, unavailableId);
    expect(
      resultTextOf(tester, unavailableId),
      '不可用：当前无法确认。请先连接设备、开启「用完删除设备录音」，并等待录音、导出或清理结束后重试',
    );
    expect(
      find.descendant(
        of: rowOf(unavailableId),
        matching: find.text(unavailableInitial),
      ),
      findsNothing,
      reason: 'unavailable 结果出现后不再显示旧状态标签',
    );
    expect(
      runButtonOf(tester, unavailableId).onPressed,
      isNotNull,
      reason: '不可用结果仍可重新校验',
    );
    expect(c.recheckCalls, [deletedId, keptId, unavailableId]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('保留结果统一称呼且不重复保留', (tester) async {
    final c = newController();
    final cases = <(int, DeviceDeleteReason, String)>[
      (1783917071, DeviceDeleteReason.pausedTake, '保留：本次录音包含暂停'),
      (
        1783917072,
        DeviceDeleteReason.supersededByNewTake,
        '保留：已开始新录音，上一条不再删除',
      ),
      (
        1783917073,
        DeviceDeleteReason.manifestMismatch,
        '保留：设备副本与本地副本不一致',
      ),
      (
        1783917074,
        DeviceDeleteReason.manifestStale,
        '保留：设备副本在结束录音后发生变化',
      ),
      (
        1783917075,
        DeviceDeleteReason.fileIdReused,
        '保留：设备副本编号发生变化',
      ),
      (
        1783917076,
        DeviceDeleteReason.autoDeleteDisabled,
        '保留：未开启「用完删除设备录音」',
      ),
    ];
    c.exportedPaths = [
      for (final entry in cases) '/tmp/${entry.$1}_记录.opus',
    ];
    for (final entry in cases) {
      c.deleteStatusById[entry.$1] = deleteStatus(
        DeviceDeleteStage.kept,
        DeviceDeleteReason.localIncomplete,
      );
      c.recheckResultById[entry.$1] = DeviceDeleteRecheckResult.kept(entry.$2);
    }

    await pumpSettings(tester, c);
    await settleControls(tester);
    await openRecheckDialog(tester);

    for (final (id, reason, expected) in cases) {
      await confirmRun(tester, id);
      final result = resultTextOf(tester, id);
      expect(result, expected, reason: '${reason.name} 结果文案精确匹配');
      expect(
        '保留'.allMatches(result).length,
        1,
        reason: '${reason.name} 结果中「保留」只出现一次：$result',
      );
      expect(
        result,
        isNot(contains('设备文件')),
        reason: '${reason.name} 结果不得使用「设备文件」：$result',
      );
      if (reason == DeviceDeleteReason.autoDeleteDisabled) {
        expect(
          result,
          contains('用完删除设备录音'),
          reason: '保留设置名原样引用',
        );
      } else {
        expect(
          result,
          isNot(contains('设备录音')),
          reason: '${reason.name} 结果不得使用「设备录音」：$result',
        );
      }
      expect(
        find.descendant(
          of: rowOf(id),
          matching: find.text('本地副本未确认 · 设备副本已保留'),
        ),
        findsNothing,
        reason: '${reason.name} 结果出现后不显示旧状态',
      );
    }
    expect(c.recheckCalls, [for (final entry in cases) entry.$1]);
    expect(tester.takeException(), isNull);
  });
}
