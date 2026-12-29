// Workflow 2A: explicit multi-select entry, per-tab selection retention,
// hidden-selection warnings and partial batch-delete safety.
//
// The widget tests use a real [RecorderController] with either a fake
// [BleService] (device inventory/delete) or a tiny local-delete override; the
// controller contract itself is exercised through the production methods.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/export_catalog.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../support/fake_ble_service_base.dart';
import '../support/wav_cleanup_fixtures.dart';
import '../support/notification_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installNotificationIsolation();
  });
  tearDown(clearNotificationIsolation);

  late Directory tempDir;
  late Directory settingsDir;

  setUpAll(() async {
    settingsDir = await Directory.systemTemp.createTemp('w2a_settings_');
    AppSettingsStore.debugFileOverride = File(
      p.join(settingsDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await settingsDir.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('w2a_files_');
  });

  tearDown(() async {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  });

  Finder row(String path) => find.byKey(ValueKey('recording-row-$path'));
  Finder deviceRow(int id) => find.byKey(ValueKey('device-recording-row-$id'));
  Finder selectToggle(String tab) => find.byKey(ValueKey('$tab-select-toggle'));

  Finder toggleLabel(String tab, String label) => find.descendant(
    of: find.byKey(ValueKey('$tab-select-toggle')),
    matching: find.text(label),
  );

  Checkbox checkboxIn(WidgetTester tester, Finder rowFinder) =>
      tester.widget<Checkbox>(
        find.descendant(of: rowFinder, matching: find.byType(Checkbox)),
      );

  Future<void> pumpFiles(
    WidgetTester tester,
    RecorderController controller, {
    Size size = const Size(390, 844),
    double scale = 1,
    ThemeData? theme,
    bool reduceMotion = false,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: controller,
        child: MaterialApp(
          theme: theme,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale),
              disableAnimations: reduceMotion,
            ),
            child: child!,
          ),
          home: const Scaffold(body: FilesBody()),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('the explicit entry toggles selection on both tabs', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..exportedPaths = [path]
      ..files = [file];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsNothing,
    );
    expect(toggleLabel('local', '选择'), findsOneWidget);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsOneWidget,
    );
    expect(toggleLabel('local', '完成'), findsOneWidget);
    expect(checkboxIn(tester, row(path)).value, isFalse);

    await tester.tap(row(path));
    await tester.pumpAndSettle();
    expect(checkboxIn(tester, row(path)).value, isTrue);
    expect(find.text('已选 1 项'), findsOneWidget);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsNothing,
    );
    expect(toggleLabel('local', '选择'), findsOneWidget);

    // Re-entering after an exit must start from an empty selection.
    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    expect(find.text('已选 0 项'), findsOneWidget);
    expect(checkboxIn(tester, row(path)).value, isFalse);

    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();
    expect(toggleLabel('device', '选择'), findsOneWidget);
    await tester.tap(selectToggle('device'));
    await tester.pumpAndSettle();
    expect(c.selecting, isTrue);
    expect(toggleLabel('device', '完成'), findsOneWidget);

    await tester.tap(deviceRow(file.fileId));
    await tester.pumpAndSettle();
    expect(c.selectedFileIds, {file.fileId});
    expect(find.text('已选 1 项'), findsOneWidget);

    await tester.tap(selectToggle('device'));
    await tester.pumpAndSettle();
    expect(c.selecting, isFalse);
    expect(c.selectedFileIds, isEmpty);
    expect(toggleLabel('device', '选择'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsNothing,
    );
  });

  testWidgets(
    'selection toolbar is a 48 pt surfaceAlt strip with right-aligned actions',
    (tester) async {
      const alpha = '/tmp/1783917051_Alpha.wav';
      const beta = '/tmp/1783917052_Beta.wav';
      final c = RecorderController(loadPersistedState: false)
        ..exportedPaths = [alpha, beta];
      addTearDown(c.dispose);
      await pumpFiles(tester, c);

      await tester.tap(selectToggle('local'));
      await tester.pumpAndSettle();

      final bar = find.byKey(const ValueKey('recording-selection-toolbar'));
      expect(tester.getSize(bar).height, AppLayout.selectionBarHeight);
      // The strip spans the same list column as the rows below it.
      expect(tester.getTopLeft(bar).dx, tester.getTopLeft(row(alpha)).dx);
      expect(tester.getTopRight(bar).dx, tester.getTopRight(row(alpha)).dx);
      final container = tester.widget<Container>(bar);
      expect(container.color, AppColors.surfaceAlt);
      final foreground = container.foregroundDecoration! as BoxDecoration;
      final border = foreground.border! as Border;
      expect(border.bottom.color, AppColors.border);
      expect(border.bottom.width, 1);

      final count = find.text('已选 0 项');
      final countStyle = tester.widget<Text>(count).style!;
      expect(countStyle.fontSize, AppType.rowTitle.fontSize);
      expect(countStyle.fontWeight, AppType.rowTitle.fontWeight);
      expect(countStyle.color, AppColors.textPrimary);
      expect(
        tester.getTopLeft(count).dx,
        tester.getTopLeft(bar).dx + AppSpacing.sm,
      );

      final selectAll = find.widgetWithText(TextButton, '全选');
      final clear = find.widgetWithText(TextButton, '清空');
      expect(tester.getSize(selectAll), const Size(44, AppLayout.controlMd));
      expect(tester.getSize(clear), const Size(44, AppLayout.controlMd));
      final selectAllStyle = tester.widget<TextButton>(selectAll).style!;
      final selectAllText = selectAllStyle.textStyle!.resolve({})!;
      expect(selectAllText.fontSize, AppType.secondary.fontSize);
      expect(selectAllText.fontWeight, AppType.secondary.fontWeight);
      expect(selectAllText.color, AppColors.textSecondary);
      expect(
        selectAllStyle.foregroundColor!.resolve({}),
        AppColors.textSecondary,
      );

      Finder iconAction(String tooltip) => find.byWidgetPredicate(
        (widget) => widget is IconButton && widget.tooltip == tooltip,
      );
      for (final tooltip in const ['保存所选', '删除所选', '取消选择']) {
        expect(
          tester.getSize(iconAction(tooltip)),
          const Size.square(AppLayout.selectionBarHeight),
          reason: '$tooltip keeps its 48 pt hit target',
        );
      }
      // The trailing ✕ is the row's last control and ends on the bar edge.
      expect(
        tester.getTopRight(iconAction('取消选择')).dx,
        tester.getTopRight(bar).dx,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'selection toolbar keeps text actions at the 340 pt content boundary',
    (tester) async {
      const path = '/tmp/1783917051_Alpha.wav';
      final c = RecorderController(loadPersistedState: false)
        ..exportedPaths = [path];
      addTearDown(c.dispose);
      // FilesBody insets 20 pt per side, so a 380 pt window is exactly the
      // 340 pt content width where the `< 340` compact branch is still false.
      await pumpFiles(tester, c, size: const Size(380, 844));

      await tester.tap(selectToggle('local'));
      await tester.pumpAndSettle();
      expect(find.text('已选 0 项'), findsOneWidget);
      expect(find.widgetWithText(TextButton, '全选'), findsOneWidget);
      expect(find.byTooltip('全选'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('selection toolbar compacts below 340 pt of content', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c, size: const Size(379, 844));

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    expect(find.text('0 项'), findsOneWidget);
    expect(find.text('已选 0 项'), findsNothing);
    expect(find.byTooltip('全选'), findsOneWidget);
    expect(find.text('全选'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('selection toolbar also compacts for large text at 390', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c, size: const Size(390, 844), scale: 1.3);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    // 14 × 1.3 = 18.2 > 18: the text-scale arm of the compact condition.
    expect(find.text('0 项'), findsOneWidget);
    expect(find.byTooltip('全选'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '全选'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'device selection keeps a 24 × 48 BLE chevron inside the 48 pt bar',
    (tester) async {
      const alpha = '/tmp/1783917051_Alpha.wav';
      final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
      final c = RecorderController(loadPersistedState: false)
        ..connected = true
        ..exportedPaths = [alpha]
        ..files = [file];
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await tester.tap(find.text('设备端 (1)'));
      await tester.pumpAndSettle();
      await tester.tap(selectToggle('device'));
      await tester.pumpAndSettle();
      await tester.tap(deviceRow(file.fileId));
      await tester.pumpAndSettle();

      final bar = find.byKey(const ValueKey('recording-selection-toolbar'));
      final chevron = find.byKey(const ValueKey('device-download-menu'));
      expect(tester.getSize(bar).height, AppLayout.selectionBarHeight);
      expect(
        tester.getSize(chevron),
        const Size(24, AppLayout.selectionBarHeight),
      );
      expect(
        tester.getTopRight(chevron).dx,
        lessThanOrEqualTo(tester.getTopRight(bar).dx),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('both tabs keep their own selection across a tab switch', (
    tester,
  ) async {
    const alpha = '/tmp/1783917051_Alpha.wav';
    const beta = '/tmp/1783917052_Beta.wav';
    final first = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final second = OfflineFileEntry(fileId: 1700000100, sizeBytes: 160);
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..exportedPaths = [alpha, beta]
      ..files = [first, second];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(alpha));
    await tester.tap(row(beta));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);

    await tester.tap(find.text('设备端 (2)'));
    await tester.pumpAndSettle();
    await tester.tap(selectToggle('device'));
    await tester.pumpAndSettle();
    await tester.tap(deviceRow(first.fileId));
    await tester.pumpAndSettle();
    // Counts are per tab: this tab has one selected row, not three.
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(find.text('已选 3 项'), findsNothing);

    await tester.tap(find.text('本地 (2)'));
    await tester.pumpAndSettle();
    expect(checkboxIn(tester, row(alpha)).value, isTrue);
    expect(checkboxIn(tester, row(beta)).value, isTrue);
    expect(find.text('已选 2 项'), findsOneWidget);
    // The device selection is still owned by the controller.
    expect(c.selecting, isTrue);
    expect(c.selectedFileIds, {first.fileId});

    await tester.tap(find.text('设备端 (2)'));
    await tester.pumpAndSettle();
    expect(c.selectedFileIds, contains(first.fileId));
    expect(checkboxIn(tester, deviceRow(first.fileId)).value, isTrue);
    expect(find.text('已选 1 项'), findsOneWidget);
  });

  testWidgets('hidden selections show a warning and stay selected', (
    tester,
  ) async {
    const alpha = '/tmp/1783917051_Alpha.wav';
    const beta = '/tmp/1783917052_Beta.wav';
    final first = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final second = OfflineFileEntry(fileId: 1700000100, sizeBytes: 160);
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..exportedPaths = [alpha, beta]
      ..files = [first, second];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(alpha));
    await tester.tap(row(beta));
    await tester.pumpAndSettle();

    final localSearch = find.byKey(const ValueKey('local-recording-search'));
    await tester.enterText(localSearch, 'Alpha');
    await tester.pump();
    expect(
      find.byKey(const ValueKey('local-hidden-selection')),
      findsOneWidget,
    );
    expect(find.text('其中 1 项不在当前搜索结果中（已一并选中）'), findsOneWidget);
    expect(find.text('已选 2 项'), findsOneWidget);
    final localHint = tester.getSize(
      find.byKey(const ValueKey('local-hidden-selection')),
    );
    expect(localHint.height, 28);
    // Search → toolbar → hidden-selection hint; the hint follows the bar
    // so the search field keeps its position in every selection state.
    final localToolbar = find.byKey(
      const ValueKey('recording-selection-toolbar'),
    );
    final localHidden = find.byKey(const ValueKey('local-hidden-selection'));
    expect(
      tester.getTopLeft(localToolbar).dy,
      lessThan(tester.getTopLeft(localHidden).dy),
    );
    expect(
      tester
          .getTopLeft(find.byKey(const ValueKey('local-recording-search-box')))
          .dy,
      lessThan(tester.getTopLeft(localToolbar).dy),
    );

    await tester.enterText(localSearch, '');
    await tester.pump();
    expect(find.byKey(const ValueKey('local-hidden-selection')), findsNothing);
    expect(find.text('已选 2 项'), findsOneWidget);

    await tester.tap(find.text('设备端 (2)'));
    await tester.pumpAndSettle();
    await tester.tap(selectToggle('device'));
    await tester.pumpAndSettle();
    await tester.tap(deviceRow(first.fileId));
    await tester.tap(deviceRow(second.fileId));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);

    final deviceSearch = find.byKey(const ValueKey('device-recording-search'));
    await tester.enterText(deviceSearch, '${second.fileId}');
    await tester.pump();
    expect(
      find.byKey(const ValueKey('device-hidden-selection')),
      findsOneWidget,
    );
    expect(find.text('其中 1 项不在当前搜索结果中（已一并选中）'), findsOneWidget);
    expect(c.selectedFileIds, {first.fileId, second.fileId});
    expect(
      tester
          .getSize(find.byKey(const ValueKey('device-hidden-selection')))
          .height,
      28,
    );

    await tester.enterText(deviceSearch, '');
    await tester.pump();
    expect(find.byKey(const ValueKey('device-hidden-selection')), findsNothing);
  });

  testWidgets(
    'local delete confirmation includes and deletes the hidden selection',
    (tester) async {
      const alpha = '/tmp/1783917051_Alpha.wav';
      const beta = '/tmp/1783917052_Beta.wav';
      final c = _LocalDeleteController(failFirstPath: null)
        ..exportedPaths = [alpha, beta];
      addTearDown(c.dispose);
      await pumpFiles(tester, c);

      await tester.tap(selectToggle('local'));
      await tester.pumpAndSettle();
      await tester.tap(row(alpha));
      await tester.tap(row(beta));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('local-recording-search')),
        'Alpha',
      );
      await tester.pump();

      await tester.tap(find.byTooltip('删除所选'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          '将永久删除所选的 2 个本地录音，以及对应的文字稿/说话人姓名/翻译；'
          '同一录音的 .wav/.opus/.ogg/.opus.bin 副本会一并删除。此操作无法撤销。\n'
          '其中 1 项不在当前搜索结果中，已一并选中。',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();

      expect(c.calls, hasLength(1));
      expect(c.calls.single.toSet(), {alpha, beta});
      expect(c.exportedPaths, isEmpty);
    },
  );

  testWidgets('local partial delete keeps failures selected and retries them', (
    tester,
  ) async {
    const ok = '/tmp/1783917051_Alpha.wav';
    const failed = '/tmp/1783917052_Beta.wav';
    final c = _LocalDeleteController(failFirstPath: failed)
      ..exportedPaths = [ok, failed];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(ok));
    await tester.tap(row(failed));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);

    await tester.tap(find.byTooltip('删除所选'));
    await tester.pumpAndSettle();
    expect(
      find.text(
        '将永久删除所选的 2 个本地录音，以及对应的文字稿/说话人姓名/翻译；'
        '同一录音的 .wav/.opus/.ogg/.opus.bin 副本会一并删除。此操作无法撤销。',
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(c.calls, hasLength(1));
    expect(c.calls.single.toSet(), {ok, failed});
    expect(find.text('已删除 1 个录音，1 个失败'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    // Still selecting, only the failed item remains.
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsOneWidget,
    );
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(checkboxIn(tester, row(failed)).value, isTrue);
    expect(row(ok), findsNothing);

    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(c.calls, hasLength(2));
    expect(c.calls[1], [failed]);
    expect(find.text('已删除 1 个录音'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsNothing,
    );
    expect(toggleLabel('local', '选择'), findsOneWidget);
    expect(c.exportedPaths, isEmpty);
  });

  testWidgets('local retry ignores selections added after the failure', (
    tester,
  ) async {
    const ok = '/tmp/1783917051_Alpha.wav';
    const failed = '/tmp/1783917052_Beta.wav';
    const extra = '/tmp/1783917053_Gamma.wav';
    final c = _LocalDeleteController(failFirstPath: failed)
      ..exportedPaths = [ok, failed, extra];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(ok));
    await tester.tap(row(failed));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('删除所选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(c.calls, hasLength(1));
    expect(c.calls.single.toSet(), {ok, failed});
    expect(find.text('已选 1 项'), findsOneWidget);

    // Check a row after the failure: it was never part of the confirmed
    // call, so 「重试」 must not delete it.
    await tester.tap(row(extra));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);

    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(c.calls, hasLength(2));
    expect(c.calls[1], [failed]);
    expect(c.exportedPaths, isNot(contains(failed)));
    expect(c.exportedPaths, contains(extra));
    // The late selection stays selected instead of being swept into the
    // retry or cleared by it.
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(checkboxIn(tester, row(extra)).value, isTrue);
  });

  testWidgets('a fully successful local delete exits and clears selection', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final c = _LocalDeleteController(failFirstPath: null)
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(path));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('删除所选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(c.calls, hasLength(1));
    expect(find.text('已删除 1 个录音'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsNothing,
    );
    expect(toggleLabel('local', '选择'), findsOneWidget);
  });

  testWidgets('device partial delete reports unconfirmed and retries them', (
    tester,
  ) async {
    final first = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final second = OfflineFileEntry(fileId: 1700000100, sizeBytes: 160);
    final c =
        _DeviceBatchController([
            DeviceDeleteBatchOutcome(
              deleted: 1,
              failed: [second.fileId],
              results: [
                DeviceDeleteOutcome(fileId: first.fileId, deleted: true),
                DeviceDeleteOutcome(
                  fileId: second.fileId,
                  deleted: false,
                  failure: DeviceDeleteFailure.notConfirmed,
                ),
              ],
            ),
            DeviceDeleteBatchOutcome(
              deleted: 1,
              failed: const [],
              results: [
                DeviceDeleteOutcome(fileId: second.fileId, deleted: true),
              ],
            ),
          ])
          ..connected = true
          ..files = [first, second]
          ..selecting = true;
    c.selectedFileIds.addAll([first.fileId, second.fileId]);
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (2)'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('删除所选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(c.batchCalls, hasLength(1));
    expect(c.batchCalls.single.toSet(), {first.fileId, second.fileId});
    expect(find.text('已删除 1 项，1 项未确认'), findsOneWidget);
    expect(find.text('重试未确认项'), findsOneWidget);
    expect(c.selectedFileIds, {second.fileId});
    expect(c.selecting, isTrue);

    await tester.tap(find.text('重试未确认项'));
    await tester.pumpAndSettle();
    expect(c.batchCalls, hasLength(2));
    expect(c.batchCalls[1], [second.fileId]);
    expect(find.text('已删除 1 个设备端录音'), findsOneWidget);
    expect(c.selectedFileIds, isEmpty);
    expect(c.selecting, isFalse);
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsNothing,
    );
  });

  testWidgets('device retry ignores selections added after the failure', (
    tester,
  ) async {
    final first = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final second = OfflineFileEntry(fileId: 1700000100, sizeBytes: 160);
    final late = OfflineFileEntry(fileId: 1700000200, sizeBytes: 160);
    final c =
        _DeviceBatchController([
            DeviceDeleteBatchOutcome(
              deleted: 1,
              failed: [second.fileId],
              results: [
                DeviceDeleteOutcome(fileId: first.fileId, deleted: true),
                DeviceDeleteOutcome(
                  fileId: second.fileId,
                  deleted: false,
                  failure: DeviceDeleteFailure.notConfirmed,
                ),
              ],
            ),
            DeviceDeleteBatchOutcome(
              deleted: 1,
              failed: const [],
              results: [
                DeviceDeleteOutcome(fileId: second.fileId, deleted: true),
              ],
            ),
          ])
          ..connected = true
          ..files = [first, second, late]
          ..selecting = true;
    c.selectedFileIds.addAll([first.fileId, second.fileId]);
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (3)'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('删除所选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(c.batchCalls, hasLength(1));
    expect(c.batchCalls.single.toSet(), {first.fileId, second.fileId});
    expect(find.text('已选 1 项'), findsOneWidget);

    // Check a row after the failure: it was never part of the confirmed
    // call, so 「重试未确认项」 must not delete it.
    await tester.tap(deviceRow(late.fileId));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);

    await tester.tap(find.text('重试未确认项'));
    await tester.pumpAndSettle();
    expect(c.batchCalls, hasLength(2));
    expect(c.batchCalls[1], [second.fileId]);
    expect(c.selectedFileIds, {late.fileId});
    expect(c.selecting, isTrue);
    expect(find.text('已选 1 项'), findsOneWidget);
  });

  testWidgets(
    'device delete confirms hidden rows and sends them in the batch',
    (tester) async {
      final first = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
      final second = OfflineFileEntry(fileId: 1700000100, sizeBytes: 160);
      final localCopy = File(p.join(tempDir.path, '${first.fileId}.wav'));
      // The confirmation counts a real local copy, i.e. the exact rule: this
      // WAV must parse to the manifest's 160 ms, not just exist.
      localCopy.writeAsBytesSync(wavForOpus(first.payloadBytes));
      final c =
          _DeviceBatchController([
              DeviceDeleteBatchOutcome(
                deleted: 2,
                failed: const [],
                results: [
                  DeviceDeleteOutcome(fileId: first.fileId, deleted: true),
                  DeviceDeleteOutcome(fileId: second.fileId, deleted: true),
                ],
              ),
            ])
            ..connected = true
            ..files = [first, second]
            ..selecting = true;
      c.selectedFileIds.addAll([first.fileId, second.fileId]);
      c.localPathsByFileId[first.fileId] = localCopy.path;
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await tester.tap(find.text('设备端 (2)'));
      await tester.pumpAndSettle();

      // Unfiltered first: the confirmation has no hidden suffix.
      await tester.tap(find.byTooltip('删除所选'));
      await tester.pumpAndSettle();
      expect(
        find.text('将删除设备上的 2 个录音；其中 1 个尚未保存到本地，删除后无法恢复。本地已保存的 1 个不受影响。'),
        findsOneWidget,
      );
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // Filter one row out: the hidden row is still counted and deleted.
      await tester.enterText(
        find.byKey(const ValueKey('device-recording-search')),
        '${second.fileId}',
      );
      await tester.pump();
      await tester.tap(find.byTooltip('删除所选'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          '将删除设备上的 2 个录音；其中 1 个尚未保存到本地，删除后无法恢复。本地已保存的 1 个不受影响。\n'
          '其中 1 项不在当前搜索结果中，已一并选中。',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();

      expect(c.batchCalls, hasLength(1));
      expect(c.batchCalls.single.toSet(), {first.fileId, second.fileId});
    },
  );

  test(
    'device batch delete keeps unconfirmed ids until a retry confirms',
    () async {
      final ble = _FakeBle()
        ..deviceFiles[100] = 60
        ..deviceFiles[101] = 60
        ..retainOnDelete.add(101);
      final c = _controller(ble)
        ..files = [_entry(100), _entry(101)]
        ..selectedFileIds.addAll(const [100, 101])
        ..selecting = true;

      final partial = await c.deleteSelectedDeviceFilesConfirmed();

      expect(partial.deleted, 1);
      expect(partial.failed, [101]);
      expect(c.selectedFileIds, {101});
      expect(c.selecting, isTrue);

      ble.retainOnDelete.clear();
      final full = await c.deleteSelectedDeviceFilesConfirmed();

      expect(full.deleted, 1);
      expect(full.failed, isEmpty);
      expect(c.selectedFileIds, isEmpty);
      expect(c.selecting, isFalse);
    },
  );

  test(
    'device retry by ids leaves rows selected after the failure alone',
    () async {
      final ble = _FakeBle()
        ..deviceFiles[100] = 60
        ..deviceFiles[101] = 60
        ..deviceFiles[102] = 60
        ..retainOnDelete.add(101);
      final c = _controller(ble)
        ..files = [_entry(100), _entry(101), _entry(102)]
        ..selectedFileIds.addAll(const [100, 101])
        ..selecting = true;

      final partial = await c.deleteSelectedDeviceFilesConfirmed();
      expect(partial.deleted, 1);
      expect(partial.failed, [101]);
      expect(c.selectedFileIds, {101});

      // The user checks another row before tapping retry. The explicit-id API
      // must only touch the failed snapshot and leave 102 selected.
      c.selectedFileIds.add(102);
      c.selecting = true;
      ble.retainOnDelete.clear();

      final retry = await c.deleteDeviceFilesConfirmed([101]);

      expect(retry.deleted, 1);
      expect(retry.failed, isEmpty);
      expect(ble.deviceFiles.containsKey(102), isTrue);
      expect(c.files.map((f) => f.fileId), contains(102));
      expect(c.selectedFileIds, {102});
      expect(c.selecting, isTrue);
    },
  );

  test('canDeleteDeviceFile refuses an unbound paused take', () async {
    final ble = _FakeBle()..deviceInfoRecording = false;
    final c = _controller(ble)..files = [_entry(100)];

    expect(c.canDeleteDeviceFile(100), isTrue);
    c.deletingDeviceFileIds.add(100);
    expect(c.canDeleteDeviceFile(100), isFalse);
    c.deletingDeviceFileIds.remove(100);

    await c.startRecord();
    await c.pauseRecord();
    ble.emitStatus(2);
    await _until(() => c.recordingPaused, reason: 'paused before binding');

    expect(
      c.canDeleteDeviceFile(100),
      isFalse,
      reason: 'a paused take without a bound fileId locks every row',
    );
    // Let the App-start auto-realtime list request finish before teardown.
    await Future<void>.delayed(const Duration(milliseconds: 80));
  });

  test(
    'canDeleteDeviceFile refuses a take whose device state is unknown',
    () async {
      final ble = _FakeBle()..deviceInfoRecording = false;
      final c = _controller(ble)..files = [_entry(100)];

      await c.startRecord();
      expect(c.recording, isTrue);
      ble.emitConnection(false);
      await _until(
        () => !c.connected && c.deviceTakeMayBeOpen,
        reason: 'the live take dropped',
      );

      expect(
        c.canDeleteDeviceFile(100),
        isFalse,
        reason:
            'an unknown take may own any row, so the batch must stay locked',
      );
      // Let the App-start timers settle before teardown.
      await Future<void>.delayed(const Duration(milliseconds: 80));
    },
  );

  testWidgets('the select entry fits a 320 wide list at 2.0x', (tester) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c, size: const Size(320, 740), scale: 2.0);

    expect(tester.takeException(), isNull);
    expect(selectToggle('local'), findsOneWidget);
    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(toggleLabel('local', '完成'), findsOneWidget);
  });

  testWidgets(
    'a locked row leaves the count without mutating the selection in build',
    (tester) async {
      const alpha = '/tmp/1783917061_Alpha.wav';
      const beta = '/tmp/1783917062_Beta.wav';
      final c = _LockableSelectionController()..exportedPaths = [alpha, beta];
      addTearDown(c.dispose);
      await pumpFiles(tester, c);

      await tester.tap(selectToggle('local'));
      await tester.pumpAndSettle();
      await tester.tap(row(alpha));
      await tester.pumpAndSettle();
      await tester.tap(row(beta));
      await tester.pumpAndSettle();
      expect(find.text('已选 2 项'), findsOneWidget);

      // Simulate the take starting to write `beta`: the derived selection
      // excludes it, and build must not remove it from the raw set.
      c.lockedPaths.add(beta);
      c.notifyListeners();
      await tester.pump();
      expect(find.text('已选 1 项'), findsOneWidget);
      expect(checkboxIn(tester, row(beta)).value, isFalse);
      expect(tester.takeException(), isNull);

      // Unlocking restores the still-selected row; the old build-time
      // removeWhere would have lost it permanently.
      c.lockedPaths.remove(beta);
      c.notifyListeners();
      await tester.pump();
      expect(find.text('已选 2 项'), findsOneWidget);
      expect(checkboxIn(tester, row(beta)).value, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('only the local selection toolbar exposes rename', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..exportedPaths = [path]
      ..files = [file];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(path));
    await tester.pumpAndSettle();
    final localToolbar = find.ancestor(
      of: find.byTooltip('保存所选'),
      matching: find.byKey(const ValueKey('recording-selection-toolbar')),
    );
    expect(
      find.descendant(
        of: localToolbar,
        matching: find.byKey(const ValueKey('local-rename-selected')),
      ),
      findsOneWidget,
    );
    expect(
      tester
          .widget<IconButton>(
            find.byKey(const ValueKey('local-rename-selected')),
          )
          .tooltip,
      '重命名',
    );

    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();
    await tester.tap(selectToggle('device'));
    await tester.pumpAndSettle();
    await tester.tap(deviceRow(file.fileId));
    await tester.pumpAndSettle();
    final deviceToolbar = find.ancestor(
      of: find.byTooltip('下载所选'),
      matching: find.byKey(const ValueKey('recording-selection-toolbar')),
    );
    expect(
      find.descendant(
        of: deviceToolbar,
        matching: find.byKey(const ValueKey('local-rename-selected')),
      ),
      findsNothing,
    );
  });

  testWidgets('rename is disabled for empty, locked and busy selections', (
    tester,
  ) async {
    const alpha = '/tmp/1783917061_Alpha.wav';
    const beta = '/tmp/1783917062_Beta.wav';
    final c = _LockableSelectionController()..exportedPaths = [alpha, beta];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();

    IconButton renameButton() => tester.widget<IconButton>(
      find.byKey(const ValueKey('local-rename-selected')),
    );

    expect(renameButton().onPressed, isNull, reason: 'nothing selected');

    await tester.tap(row(alpha));
    await tester.pumpAndSettle();
    expect(renameButton().onPressed, isNotNull);

    // A locked row keeps raw selection but is excluded from the count; the
    // rename entry must still be disabled while the selection contains it.
    c.lockedPaths.add(alpha);
    c.notifyListeners();
    await tester.pump();
    expect(renameButton().onPressed, isNull);

    c.lockedPaths.remove(alpha);
    c.notifyListeners();
    await tester.pump();
    expect(renameButton().onPressed, isNotNull);

    c.downloadingFileId = 999;
    c.notifyListeners();
    await tester.pump();
    expect(renameButton().onPressed, isNull);

    c.downloadingFileId = null;
    c.notifyListeners();
    await tester.pump();
    expect(renameButton().onPressed, isNotNull);
  });

  testWidgets('successful batch rename exits selection and shows a snackbar', (
    tester,
  ) async {
    final first = File(p.join(tempDir.path, '1783917071_Alpha.wav'))
      ..writeAsStringSync('alpha');
    final second = File(p.join(tempDir.path, '1783917072_Beta.wav'))
      ..writeAsStringSync('beta');
    final c = _LocalRenameController()
      ..exportedPaths = [first.path, second.path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(first.path));
    await tester.tap(row(second.path));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('local-rename-selected')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsOneWidget);
    await tester.enterText(
      find.byKey(ValueKey('batch-rename-field-${first.path}')),
      'Alpha Two',
    );
    await tester.enterText(
      find.byKey(ValueKey('batch-rename-field-${second.path}')),
      'Beta Two',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch-rename-submit')));
    await tester.pumpAndSettle();

    expect(c.calls, hasLength(1));
    // The dialog follows the visible list order (newest file id first).
    expect(c.calls.single.map((item) => item.path), [second.path, first.path]);
    expect(c.calls.single.map((item) => item.label), ['Beta Two', 'Alpha Two']);
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
    expect(find.text('已重命名 2 个录音'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsNothing,
    );
    expect(toggleLabel('local', '选择'), findsOneWidget);
    expect(
      File(p.join(tempDir.path, '1783917071_Alpha Two.wav')).existsSync(),
      isTrue,
    );
    expect(
      File(p.join(tempDir.path, '1783917072_Beta Two.wav')).existsSync(),
      isTrue,
    );
  });

  testWidgets('partial rename keeps only failed rows selected', (tester) async {
    final first = File(p.join(tempDir.path, '1783917081_Alpha.wav'))
      ..writeAsStringSync('alpha');
    final second = File(p.join(tempDir.path, '1783917082_Beta.wav'))
      ..writeAsStringSync('beta');
    final c = _LocalRenameController(failPaths: {second.path})
      ..exportedPaths = [first.path, second.path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    await tester.tap(row(first.path));
    await tester.tap(row(second.path));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('local-rename-selected')));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(ValueKey('batch-rename-field-${first.path}')),
      'Alpha Two',
    );
    await tester.enterText(
      find.byKey(ValueKey('batch-rename-field-${second.path}')),
      'Beta Two',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch-rename-submit')));
    await tester.pumpAndSettle();

    // A partial failure keeps the dialog open with per-item reasons.
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsOneWidget);
    expect(find.byKey(const ValueKey('batch-rename-result')), findsOneWidget);
    expect(find.textContaining('录音正在使用'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
    expect(find.text('已重命名 1 个录音，1 个失败'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsOneWidget,
    );
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(checkboxIn(tester, row(second.path)).value, isTrue);
    expect(row(first.path), findsNothing);
    expect(
      c.exportedPaths.any((path) => path.endsWith('1783917081_Alpha Two.wav')),
      isTrue,
    );
  });

  for (final variant in [
    (const Size(390, 844), 1.0),
    (const Size(320, 740), 2.0),
  ]) {
    testWidgets('a non-current tab shows a selection pill at '
        '${variant.$1.width.toInt()} / ${variant.$2}x', (tester) async {
      const alpha = '/tmp/1783917091_Alpha.wav';
      const beta = '/tmp/1783917092_Beta.wav';
      final file = OfflineFileEntry(fileId: 1700000300, sizeBytes: 160);
      final c = RecorderController(loadPersistedState: false)
        ..connected = true
        ..exportedPaths = [alpha, beta]
        ..files = [file];
      addTearDown(c.dispose);
      await pumpFiles(tester, c, size: variant.$1, scale: variant.$2);

      final localPill = find.byKey(
        const ValueKey('tab-local-selection-indicator'),
      );
      final devicePill = find.byKey(
        const ValueKey('tab-device-selection-indicator'),
      );
      expect(localPill, findsNothing);

      await tester.tap(selectToggle('local'));
      await tester.pumpAndSettle();
      // Select both visible rows via the toolbar; at 320 / 2.0x the second
      // row can sit below the fold, while 全选 is always reachable.
      final compact = variant.$2 > 1;
      await tester.tap(compact ? find.byTooltip('全选') : find.text('全选'));
      await tester.pumpAndSettle();
      if (compact) {
        final badge = find.byKey(
          const ValueKey('recording-selection-count-badge'),
        );
        expect(badge, findsOneWidget);
        expect(
          find.descendant(of: badge, matching: find.text('2')),
          findsOneWidget,
        );
      } else {
        expect(find.text('已选 2 项'), findsOneWidget);
      }
      // The current tab never shows its own count pill.
      expect(localPill, findsNothing);

      await tester.tap(find.text('设备端 (1)'));
      await tester.pumpAndSettle();
      expect(localPill, findsOneWidget);
      expect(
        find.descendant(of: localPill, matching: find.text('2')),
        findsOneWidget,
      );
      expect(devicePill, findsNothing);
      expect(find.text('本地 (2)'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // The local selection survives the switch.
      await tester.tap(find.text('本地 (2)'));
      await tester.pumpAndSettle();
      expect(localPill, findsNothing);
      expect(checkboxIn(tester, row(alpha)).value, isTrue);
      expect(checkboxIn(tester, row(beta)).value, isTrue);

      await tester.tap(find.text('设备端 (1)'));
      await tester.pumpAndSettle();
      await tester.tap(selectToggle('device'));
      await tester.pumpAndSettle();
      await tester.tap(deviceRow(file.fileId));
      await tester.pumpAndSettle();
      expect(c.selecting, isTrue);
      expect(c.selectedFileIds, {file.fileId});

      await tester.tap(find.text('本地 (2)'));
      await tester.pumpAndSettle();
      expect(devicePill, findsOneWidget);
      expect(
        find.descendant(of: devicePill, matching: find.text('1')),
        findsOneWidget,
      );
      expect(localPill, findsNothing);
      expect(tester.takeException(), isNull);

      // Both selections stay intact when switching back and forth.
      await tester.tap(find.text('设备端 (1)'));
      await tester.pumpAndSettle();
      expect(checkboxIn(tester, deviceRow(file.fileId)).value, isTrue);
      expect(c.selectedFileIds, {file.fileId});
      await tester.tap(find.text('本地 (2)'));
      await tester.pumpAndSettle();
      expect(checkboxIn(tester, row(alpha)).value, isTrue);
      expect(checkboxIn(tester, row(beta)).value, isTrue);
      expect(devicePill, findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('selection checkboxes keep a 24 pt footprint on both tabs', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final file = OfflineFileEntry(fileId: 1783917051, sizeBytes: 160);
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..exportedPaths = [path]
      ..files = [file];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    // The 48 pt Material padded box used to push the local title from x=44 to
    // x=60 and grow the device row from 56 to 64.
    expect(
      tester.getSize(
        find.descendant(of: row(path), matching: find.byType(Checkbox)),
      ),
      const Size(24, 24),
    );
    expect(tester.getSize(row(path)).height, greaterThanOrEqualTo(72));
    expect(tester.getSize(row(path)).height, lessThan(82));

    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();
    await tester.tap(selectToggle('device'));
    await tester.pumpAndSettle();
    expect(
      tester.getSize(
        find.descendant(
          of: deviceRow(file.fileId),
          matching: find.byType(Checkbox),
        ),
      ),
      const Size(24, 24),
    );
    expect(
      tester.getSize(deviceRow(file.fileId)).height,
      AppLayout.deviceRowHeight,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a locked row still shows its lock while selecting', (
    tester,
  ) async {
    const path = '/tmp/1783917061_Locked.wav';
    final file = OfflineFileEntry(fileId: 1783917061, sizeBytes: 160);
    final c = _LockableSelectionController()
      ..exportedPaths = [path]
      ..connected = true
      ..files = [file]
      ..localPathsByFileId[file.fileId] = path
      ..lockedPaths.add(path);
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    expect(checkboxIn(tester, row(path)).onChanged, isNull);
    // The reason must stay visible exactly when the checkbox is dead; the
    // lock used to live only in the non-selecting branch.
    expect(
      find.descendant(
        of: row(path),
        matching: find.byIcon(Icons.lock_outline_rounded),
      ),
      findsOneWidget,
    );
    expect(find.byTooltip('录音保存后可选择'), findsOneWidget);

    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();
    await tester.tap(selectToggle('device'));
    await tester.pumpAndSettle();
    expect(checkboxIn(tester, deviceRow(file.fileId)).onChanged, isNull);
    expect(
      find.descendant(
        of: deviceRow(file.fileId),
        matching: find.byIcon(Icons.lock_outline_rounded),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a busy device selection still exits from the search bar', (
    tester,
  ) async {
    final file = OfflineFileEntry(fileId: 1783917062, sizeBytes: 160);
    final c = _LockableSelectionController()
      ..connected = true
      ..files = [file];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();
    await tester.tap(selectToggle('device'));
    await tester.pumpAndSettle();
    await tester.tap(deviceRow(file.fileId));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);

    // Any transfer/busy window used to disable both exits, stranding the
    // selection with no way out (the automatic transfer has no cancel).
    c.downloadingFileId = 999;
    c.notifyListeners();
    await tester.pump();

    expect(
      tester
          .widget<IconButton>(
            find.byWidgetPredicate(
              (widget) => widget is IconButton && widget.tooltip == '取消选择',
            ),
          )
          .onPressed,
      isNull,
    );
    expect(
      find.byKey(const ValueKey('device-selection-busy-hint')),
      findsOneWidget,
    );
    expect(find.text('正在处理，可用搜索行的「完成」退出选择'), findsOneWidget);

    final toggle = tester.widget<TextButton>(selectToggle('device'));
    expect(toggle.onPressed, isNotNull);
    await tester.tap(selectToggle('device'));
    await tester.pumpAndSettle();
    expect(c.selecting, isFalse);
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsNothing,
    );
    expect(toggleLabel('device', '选择'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final variant in const [
    (Size(320, 740), 1.5),
    (Size(320, 740), 2.0),
  ]) {
    testWidgets(
      'hidden selection hint wraps and grows at ${variant.$2}x without truncation',
      (tester) async {
        const alpha = '/tmp/1783917051_Alpha.wav';
        const beta = '/tmp/1783917052_Beta.wav';
        final c = RecorderController(loadPersistedState: false)
          ..exportedPaths = [alpha, beta];
        addTearDown(c.dispose);
        await pumpFiles(tester, c, size: variant.$1, scale: variant.$2);

        await tester.tap(selectToggle('local'));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('全选'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('local-recording-search')),
          'Alpha',
        );
        await tester.pump();

        final hint = find.byKey(const ValueKey('local-hidden-selection'));
        expect(hint, findsOneWidget);
        expect(tester.getSize(hint).height, greaterThan(28));
        final paragraph = tester.renderObject<RenderParagraph>(
          find.descendant(
            of: hint,
            matching: find.textContaining('其中 1 项不在当前搜索结果中'),
          ),
        );
        expect(paragraph.didExceedMaxLines, isFalse);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'library tab bar is a 36 pt macOS segmented track with 2 pt thumb inset',
    (tester) async {
      const path = '/tmp/1783917051_Alpha.wav';
      final c = RecorderController(loadPersistedState: false)
        ..exportedPaths = [path];
      addTearDown(c.dispose);
      await pumpFiles(tester, c);

      expect(tester.getSize(find.byType(TabBar)).height, AppLayout.tabBarHeight);
      final tabBar = tester.widget<TabBar>(find.byType(TabBar));
      expect(tabBar.indicatorPadding, const EdgeInsets.all(AppSpacing.xxs));
      final thumb = tabBar.indicator! as BoxDecoration;
      expect(thumb.color, AppThemeColors.light.segmentThumb);
      expect(thumb.borderRadius, AppRadius.segmentThumbBorder);
      expect(tabBar.labelColor, AppColors.textPrimary);
      expect(tabBar.unselectedLabelColor, AppColors.textSecondary);

      final trackDecorations = tester
          .widgetList<DecoratedBox>(
            find.ancestor(
              of: find.byType(TabBar),
              matching: find.byType(DecoratedBox),
            ),
          )
          .map((box) => box.decoration)
          .whereType<BoxDecoration>()
          .toList();
      expect(
        trackDecorations.any(
          (decoration) =>
              decoration.color == AppThemeColors.light.segmentTrack &&
              decoration.borderRadius == AppRadius.controlBorder,
        ),
        isTrue,
        reason: 'the segmented track uses a rounded 8 pt segmentTrack well',
      );
      expect(tester.takeException(), isNull);
    },
  );

  for (final (scale, reduced) in [(1.0, false), (1.3, true), (2.0, false)]) {
    testWidgets(
      'dark library tabs center labels, respect motion and remain clickable at ${scale}x',
      (tester) async {
        final c = RecorderController(loadPersistedState: false)
          ..connected = true;
        addTearDown(c.dispose);
        await pumpFiles(
          tester,
          c,
          scale: scale,
          theme: AppTheme.dark,
          reduceMotion: reduced,
        );
        final bar = find.byType(TabBar);
        final track = tester.getRect(bar);
        final tabs = tester.widget<TabBar>(bar);
        final controller = tabs.controller!;
        expect(track.height, scale > 1.3 ? 48 : 36);
        expect(tabs.indicatorPadding, const EdgeInsets.all(2));
        expect(
          (tabs.indicator! as BoxDecoration).color,
          AppThemeColors.dark.segmentThumb,
        );
        expect(tabs.labelStyle, AppType.button);
        expect(tabs.unselectedLabelStyle!.fontWeight, FontWeight.w400);
        expect(
          controller.animationDuration,
          reduced ? Duration.zero : const Duration(milliseconds: 120),
        );
        for (final i in [1, 0]) {
          final button = find
              .descendant(of: bar, matching: find.byType(InkWell))
              .at(i);
          final text = find.descendant(of: button, matching: find.byType(Text));
          final hit = tester.getRect(button);
          expect(hit.width, closeTo(track.width / 2, 1));
          expect(
            (tester.getCenter(text) - hit.center).distance,
            lessThanOrEqualTo(1),
          );
          await tester.tapAt(
            Offset(i == 0 ? hit.left + 3 : hit.right - 3, hit.center.dy),
          );
          await tester.pump();
          expect(controller.index, i);
          if (reduced) {
            expect(controller.animation!.value, i);
          } else {
            await tester.pump(const Duration(milliseconds: 60));
            final progress = Curves.easeOut.transform(0.5);
            expect(
              controller.animation!.value,
              closeTo(i == 1 ? progress : 1 - progress, 0.01),
            );
          }
          await tester.pumpAndSettle();
          expect(selectToggle(i == 0 ? 'local' : 'device'), findsOneWidget);
        }
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final variant in const [
    (Size(390, 844), 1.0),
    (Size(320, 740), 2.0),
  ]) {
    testWidgets(
      'a two-digit tab selection badge expands as a pill at '
      '${variant.$1.width.toInt()} / ${variant.$2}x',
      (tester) async {
        final paths = [
          for (var i = 0; i < 12; i++)
            '/tmp/${1783917051 + i}_会议${i + 1}.wav',
        ];
        final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
        final c = RecorderController(loadPersistedState: false)
          ..connected = true
          ..exportedPaths = paths
          ..files = [file];
        addTearDown(c.dispose);
        await pumpFiles(
          tester,
          c,
          size: variant.$1,
          scale: variant.$2,
        );

        final compact = variant.$2 > 1;
        await tester.tap(selectToggle('local'));
        await tester.pumpAndSettle();
        await tester.tap(
          compact ? find.byTooltip('全选') : find.text('全选'),
        );
        await tester.pumpAndSettle();
        if (compact) {
          final badge = find.byKey(
            const ValueKey('recording-selection-count-badge'),
          );
          expect(badge, findsOneWidget);
          expect(
            find.descendant(of: badge, matching: find.text('12')),
            findsOneWidget,
          );
        } else {
          expect(find.text('已选 12 项'), findsOneWidget);
        }

        await tester.tap(find.text('设备端 (1)'));
        await tester.pumpAndSettle();
        final pill = find.byKey(
          const ValueKey('tab-local-selection-indicator'),
        );
        expect(pill, findsOneWidget);
        expect(
          tester.getSize(pill).width,
          greaterThan(AppLayout.selectionBadgeMinWidth),
        );
        expect(tester.getSize(pill).height, 16);
        final badgeText = find.descendant(of: pill, matching: find.text('12'));
        expect(badgeText, findsOneWidget);
        final textWidget = tester.widget<Text>(badgeText);
        expect(textWidget.maxLines, 1);
        expect(textWidget.textScaler, TextScaler.noScaling);
        final paragraph = tester.renderObject<RenderParagraph>(badgeText);
        expect(paragraph.didExceedMaxLines, isFalse);
        expect(
          find.byWidgetPredicate(
            (widget) =>
                widget is Semantics &&
                widget.properties.label == '已选 12 项',
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final showTranscribe in const [false, true]) {
    testWidgets(
      'narrow 300 pt English selection toolbar renders clean "10" badge without truncating to "1…" (showTranscribe=$showTranscribe)',
      (tester) async {
        final previousLocale = AppL10n.locale;
        AppL10n.apply(const Locale('en'));
        addTearDown(() => AppL10n.apply(previousLocale));

        final paths = [
          for (var i = 0; i < 10; i++) '/tmp/${1783917901 + i}_Take$i.wav',
        ];
        final c = _AsrToggleableSelectionController(
          asrConfiguredValue: showTranscribe,
        )..exportedPaths = paths;
        addTearDown(c.dispose);

        tester.view.physicalSize = const Size(300, 740);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(
          ChangeNotifierProvider<RecorderController>.value(
            value: c,
            child: MaterialApp(
              locale: const Locale('en'),
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              theme: AppTheme.light,
              home: const Scaffold(
                body: FilesBody(padding: EdgeInsets.fromLTRB(16, 8, 16, 0)),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(selectToggle('local'));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Select all'));
        await tester.pumpAndSettle();

        final badge = find.byKey(
          const ValueKey('recording-selection-count-badge'),
        );
        expect(badge, findsOneWidget);
        final countText = find.descendant(
          of: badge,
          matching: find.text('10'),
        );
        expect(countText, findsOneWidget);
        final paragraph = tester.renderObject<RenderParagraph>(countText);
        expect(paragraph.didExceedMaxLines, isFalse);
        expect(
          find.byWidgetPredicate(
            (widget) =>
                widget is Tooltip && widget.message == 'Selected: 10',
          ),
          findsOneWidget,
        );
        expect(
          find.byWidgetPredicate(
            (widget) =>
                widget is Semantics && widget.properties.label == 'Selected: 10',
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }
}

// ── lockable selection fake ──────────────────────────────────────────────

class _LockableSelectionController extends RecorderController {
  _LockableSelectionController() : super(loadPersistedState: false);

  final Set<String> lockedPaths = {};

  @override
  RecordingViewData recordingView(RecordingReference ref) => RecordingViewData(
    reference: ref,
    title: 'Recording',
    text: '',
    path: ref.path,
    audioLocked: ref.path != null && lockedPaths.contains(ref.path),
  );
}

class _AsrToggleableSelectionController extends RecorderController {
  _AsrToggleableSelectionController({required this.asrConfiguredValue})
    : super(loadPersistedState: false);

  final bool asrConfiguredValue;

  @override
  bool get asrConfigured => asrConfiguredValue;
}

// ── local delete fake ────────────────────────────────────────────────────

/// Removes every selected path except [failFirstPath]; the first call fails
/// that one and keeps it in [exportedPaths], a retry succeeds.
class _LocalDeleteController extends RecorderController {
  _LocalDeleteController({required this.failFirstPath})
    : super(loadPersistedState: false);

  final String? failFirstPath;
  final List<List<String>> calls = [];
  bool _failedOnce = false;

  @override
  Future<({int deleted, List<String> failed})> deleteLocalExports(
    Iterable<String> paths,
  ) async {
    final selected = paths.toList(growable: false);
    calls.add(selected);
    final fail = !_failedOnce ? failFirstPath : null;
    final failed = selected.where((path) => path == fail).toList();
    _failedOnce = true;
    final removed = selected.where((path) => !failed.contains(path)).toSet();
    exportedPaths = exportedPaths
        .where((path) => !removed.contains(path))
        .toList();
    notifyListeners();
    return (
      deleted: removed.length,
      failed: failed.map((path) => '$path：无法删除').toList(),
    );
  }
}

// ── local rename fake ────────────────────────────────────────────────────

/// Renames real files synchronously and updates [exportedPaths] like the
/// production batch does, while optionally failing a fixed path.
class _LocalRenameController extends RecorderController {
  _LocalRenameController({this.failPaths = const {}})
    : super(loadPersistedState: false);

  final Set<String> failPaths;
  final List<List<({String path, String label})>> calls = [];

  @override
  Future<BatchRenameOutcome> renameLocalExports(
    List<({String path, String label})> items, {
    void Function(int done, int total)? onProgress,
  }) async {
    final submitted = items.toList(growable: false);
    calls.add(submitted);
    var renamed = 0;
    var unchanged = 0;
    final failed = <BatchRenameFailure>[];
    final newPaths = <String>[];
    final renames = <String, String>{};
    for (var index = 0; index < submitted.length; index++) {
      final item = submitted[index];
      if (failPaths.contains(item.path)) {
        failed.add(
          BatchRenameFailure(
            path: item.path,
            label: item.label,
            reason: '录音正在使用',
          ),
        );
      } else {
        final name = ExportCatalog.renamedFileName(item.path, item.label);
        final target = p.join(p.dirname(item.path), name);
        if (target == item.path) {
          unchanged++;
        } else {
          File(item.path).renameSync(target);
          renamed++;
          newPaths.add(target);
          renames[item.path] = target;
        }
      }
      onProgress?.call(index + 1, submitted.length);
    }
    exportedPaths = [for (final path in exportedPaths) renames[path] ?? path];
    statusMessage = failed.isEmpty
        ? '已重命名 $renamed 个录音'
        : '已重命名 $renamed 个录音，${failed.length} 个失败';
    notifyListeners();
    return BatchRenameOutcome(
      renamed: renamed,
      unchanged: unchanged,
      failed: failed,
      newPaths: newPaths,
    );
  }
}

// ── device batch fake ────────────────────────────────────────────────────
/// Mirrors the production selection contract: confirmed ids leave the
/// selection, unconfirmed ids stay and keep the toolbar open.
class _DeviceBatchController extends RecorderController {
  _DeviceBatchController(this._outcomes) : super(loadPersistedState: false);

  final List<DeviceDeleteBatchOutcome> _outcomes;
  final List<List<int>> batchCalls = [];

  @override
  Future<DeviceDeleteBatchOutcome> deleteDeviceFilesConfirmed(
    Iterable<int> fileIds,
  ) async {
    batchCalls.add(fileIds.toList(growable: false));
    final outcome = _outcomes[batchCalls.length - 1];
    final deleted = outcome.results
        .where((result) => result.deleted)
        .map((result) => result.fileId);
    selectedFileIds.removeAll(deleted);
    selecting = selectedFileIds.isNotEmpty;
    notifyListeners();
    return outcome;
  }
}

// ── controller / fake BLE helpers ────────────────────────────────────────

RecorderController _controller(
  _FakeBle ble, {
  Duration ackQuietWindow = const Duration(milliseconds: 300),
  Duration fileListQuietWindow = const Duration(milliseconds: 20),
}) {
  final controller = RecorderController(
    loadPersistedState: false,
    ble: ble,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteAckQuietWindow: ackQuietWindow,
    fileListQuietWindow: fileListQuietWindow,
    fileListPageTimeout: const Duration(seconds: 8),
    fileListRunTimeout: const Duration(seconds: 20),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const [
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
    ],
  );
  controller.encryptReady = true;
  controller.connected = true;
  controller.autoRealtime = false;
  addTearDown(controller.dispose);
  return controller;
}

OfflineFileEntry _entry(int fileId) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: 3 * OfflineFileEntry.listUnitsPerFrame,
);

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 4),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

class _FakeBle extends FakeBleServiceBase {
  final List<List<int>> writes = [];

  /// Device-side inventory answered for each `1B/0E` request.
  final Map<int, int> deviceFiles = {};

  /// Ids that stay in the list even after a successful delete ACK.
  final Set<int> retainOnDelete = {};

  bool? deviceInfoRecording = false;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    if (_sameFrame(frame, DeviceCommands.getDeviceInfo())) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        Timer.run(() => emitDeviceInfo(recording));
      }
      return;
    }
    if (_isListRequest(frame)) {
      final snapshot = Map<int, int>.of(deviceFiles);
      Future<void>.delayed(const Duration(milliseconds: 5), () {
        if (connectedFlag) emitListPage(snapshot);
      });
      return;
    }
    if (_isDelete(frame)) {
      final id = _deleteFileId(frame);
      Future<void>.delayed(const Duration(milliseconds: 20), () {
        if (!connectedFlag) return;
        if (!retainOnDelete.contains(id)) deviceFiles.remove(id);
        emitDeleteAck(success: true);
      });
    }
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }

  void emitDeviceInfo(bool recording) {
    final raw = Uint8List(66);
    raw[9] = 0;
    raw[10] = 8;
    raw[11] = 1;
    raw[59] = recording ? 1 : 0;
    packetController.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: 0x01,
        cmdId: 0x01,
        payload: Uint8List(0),
      ),
    );
  }

  void emitStatus(int status) {
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x18,
        cmdId: 0x82,
        payload: Uint8List.fromList([status]),
      ),
    );
  }

  void emitDeleteAck({required bool success}) {
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: success ? 1 : 0,
        cmdType: 0x1A,
        cmdId: 0x10,
        payload: Uint8List(0),
      ),
    );
  }

  void emitListPage(Map<int, int> entries) {
    final data = ByteData(2 + entries.length * 12 + 8);
    data.setUint16(0, entries.length, Endian.little);
    var o = 2;
    for (final entry in entries.entries) {
      data.setUint32(o, entry.key, Endian.little);
      o += 4;
      data.setUint32(o, entry.key + 1, Endian.little);
      o += 4;
      data.setUint32(o, entry.value, Endian.little);
      o += 4;
    }
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1B,
        cmdId: 0x0E,
        payload: data.buffer.asUint8List(),
      ),
    );
  }
}

bool _isListRequest(List<int> frame) =>
    frame.length >= 7 && frame[5] == 0x1B && frame[6] == 0x0E;

bool _isDelete(List<int> frame) =>
    frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x10;

int _deleteFileId(List<int> frame) =>
    frame[9] | (frame[10] << 8) | (frame[11] << 16) | (frame[12] << 24);

bool _sameFrame(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
