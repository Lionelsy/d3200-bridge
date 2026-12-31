import 'dart:async';
import 'dart:ui' show PointerDeviceKind;

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/storage_summary.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/widgets/audio_wave.dart';
import 'package:anker_recorder/ui/widgets/scan_sheet.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpFiles(
    WidgetTester tester,
    RecorderController controller, {
    Size size = const Size(390, 844),
    double scale = 1,
    bool disableAnimations = false,
    ValueChanged<RecordingReference>? onSelect,
    RecordingReference? highlightReference,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: controller,
        child: MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale),
              disableAnimations: disableAnimations,
            ),
            child: child!,
          ),
          home: Scaffold(
            body: FilesBody(
              onSelect: onSelect,
              highlightReference: highlightReference,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Finder row(String path) => find.byKey(ValueKey('recording-row-$path'));
  Finder deviceRow(int id) => find.byKey(ValueKey('device-recording-row-$id'));

  Checkbox checkboxIn(WidgetTester tester, Finder rowFinder) =>
      tester.widget<Checkbox>(
        find.descendant(of: rowFinder, matching: find.byType(Checkbox)),
      );

  void expectVerticalOrder(WidgetTester tester, List<Finder> order) {
    final offsets = [for (final finder in order) tester.getTopLeft(finder).dy];
    final sorted = [...offsets]..sort();
    expect(offsets, orderedEquals(sorted));
  }

  testWidgets('local search filters by title, path and transcript', (
    tester,
  ) async {
    const meeting = '/tmp/1783917051_团队会议.wav';
    const lunch = '/tmp/1783917052_午餐.wav';
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [lunch, meeting];
    c.transcriptsByPath[lunch] = '讨论季度预算';
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    final field = find.byKey(const ValueKey('local-recording-search'));
    await tester.enterText(field, '预算');
    await tester.pump();
    expect(row(lunch), findsOneWidget);
    expect(row(meeting), findsNothing);

    await tester.enterText(field, '团队');
    await tester.pump();
    expect(row(meeting), findsOneWidget);
    expect(row(lunch), findsNothing);

    await tester.enterText(field, '1783917052');
    await tester.pump();
    expect(row(lunch), findsOneWidget);
  });

  testWidgets('search field shows a 2 px focus ring and reverts on blur', (
    tester,
  ) async {
    const path = '/tmp/1783917051_会议.wav';
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    final box = find.byKey(const ValueKey('local-recording-search-box'));
    Border border() {
      final container = tester.widget<Container>(box);
      final decoration = container.foregroundDecoration! as BoxDecoration;
      return decoration.border! as Border;
    }

    double boxHeight() => tester.getSize(box).height;
    final fillDecoration =
        tester.widget<Container>(box).decoration! as BoxDecoration;

    expect(fillDecoration.color, AppColors.surfaceAlt);
    expect(fillDecoration.borderRadius, AppRadius.controlBorder);
    expect(boxHeight(), closeTo(AppLayout.searchFieldMinHeight, 0.5));
    expect(border().top.width, 1);
    expect(border().top.color, AppColors.border);

    await tester.tap(find.byKey(const ValueKey('local-recording-search')));
    await tester.pump();
    expect(boxHeight(), closeTo(AppLayout.searchFieldMinHeight, 0.5));
    expect(border().top.width, 2);
    expect(border().top.color, AppColors.focus);

    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    expect(boxHeight(), closeTo(AppLayout.searchFieldMinHeight, 0.5));
    expect(border().top.width, 1);
    expect(border().top.color, AppColors.border);
    expect(tester.takeException(), isNull);
  });

  testWidgets('local sort menu reorders rows', (tester) async {
    const alpha = '/tmp/1783917051_Alpha.wav';
    const beta = '/tmp/1783917052_Beta.wav';
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [alpha, beta];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    expectVerticalOrder(tester, [row(beta), row(alpha)]);

    await tester.tap(find.byKey(const ValueKey('local-recording-sort')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('名称'));
    await tester.pumpAndSettle();
    expectVerticalOrder(tester, [row(alpha), row(beta)]);

    await tester.tap(find.byKey(const ValueKey('local-recording-sort')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('最早优先'));
    await tester.pumpAndSettle();
    expectVerticalOrder(tester, [row(alpha), row(beta)]);
  });

  testWidgets(
    'local and device separators skip both edges of the current row',
    (tester) async {
      final ids = [1783917054, 1783917053, 1783917052, 1783917051];
      final c = RecorderController(loadPersistedState: false)
        ..connected = true
        ..exportedPaths = [for (final id in ids) '/tmp/$id.opus']
        ..files = [
          for (final id in ids)
            OfflineFileEntry(fileId: id, sizeBytes: 2515000),
        ];
      addTearDown(c.dispose);
      await pumpFiles(
        tester,
        c,
        highlightReference: RecordingReference(
          fileId: ids[1],
          path: c.exportedPaths[1],
        ),
      );
      void expectLine(Finder previous, Finder next) {
        final line = find.byWidgetPredicate(
          (w) => w is Divider && w.indent == 56 && w.endIndent == 8,
        );
        expect(line, findsOneWidget);
        final divider = tester.widget<Divider>(line);
        expect(divider.color, AppColors.border);
        expect(divider.thickness, 1);
        expect(tester.getRect(line).top, tester.getRect(previous).bottom);
        expect(tester.getRect(line).bottom, tester.getRect(next).top);
      }

      expectLine(row(c.exportedPaths[2]), row(c.exportedPaths[3]));
      await tester.tap(find.byType(Tab).last);
      await tester.pumpAndSettle();
      expect(find.text('41:55'), findsNWidgets(4));
      expectLine(deviceRow(ids[2]), deviceRow(ids[3]));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('idle local list does not resolve selectability for every row', (
    tester,
  ) async {
    // 200 catalog-ordered rows: the default newest view reuses that order and
    // must not run the batch-selectability scan over all of them on every
    // build. Only the rows actually laid out may resolve a recording view.
    final paths = [
      for (var i = 200; i >= 1; i--)
        '/tmp/1783917${i.toString().padLeft(3, '0')}_第$i段.wav',
    ];
    final c = _CountingViewController()..exportedPaths = paths;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    expect(row(paths.first), findsOneWidget);
    expect(c.views, lessThan(60));
  });

  testWidgets('local empty search shows the no-match hint and clears', (
    tester,
  ) async {
    const path = '/tmp/1783917051_会议.wav';
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.enterText(
      find.byKey(const ValueKey('local-recording-search')),
      '不存在',
    );
    await tester.pump();
    expect(find.text('没有匹配的录音'), findsOneWidget);
    expect(find.text('暂无本地录音'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('clear-local-search')));
    await tester.pump();
    expect(row(path), findsOneWidget);
    expect(find.text('没有匹配的录音'), findsNothing);
    final field = tester.widget<TextField>(
      find.byKey(const ValueKey('local-recording-search')),
    );
    expect(field.controller?.text, isEmpty);
  });

  testWidgets('device search filters and shows the no-match hint', (
    tester,
  ) async {
    final first = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final second = OfflineFileEntry(fileId: 1700000100, sizeBytes: 160);
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..files = [second, first];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (2)'));
    await tester.pumpAndSettle();

    final field = find.byKey(const ValueKey('device-recording-search'));
    await tester.enterText(field, '${second.fileId}');
    await tester.pump();
    expect(deviceRow(second.fileId), findsOneWidget);
    expect(deviceRow(first.fileId), findsNothing);

    await tester.enterText(field, 'no such recording');
    await tester.pump();
    expect(find.text('没有匹配的录音'), findsOneWidget);
    expect(find.text('设备上暂无录音'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('clear-device-search')));
    await tester.pump();
    expect(deviceRow(second.fileId), findsOneWidget);
    expect(deviceRow(first.fileId), findsOneWidget);
  });

  testWidgets('local select-all replaces the selection with filtered rows', (
    tester,
  ) async {
    const alpha = '/tmp/1783917051_Alpha.wav';
    const beta = '/tmp/1783917052_Beta.wav';
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [alpha, beta];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.longPress(row(alpha));
    await tester.pumpAndSettle();
    expect(checkboxIn(tester, row(alpha)).value, isTrue);

    final field = find.byKey(const ValueKey('local-recording-search'));
    await tester.enterText(field, 'Beta');
    await tester.pump();
    expect(row(alpha), findsNothing);

    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    expect(checkboxIn(tester, row(beta)).value, isTrue);

    await tester.enterText(field, '');
    await tester.pump();
    expect(checkboxIn(tester, row(alpha)).value, isFalse);
    expect(checkboxIn(tester, row(beta)).value, isTrue);
  });

  testWidgets('device select-all replaces the selection with filtered rows', (
    tester,
  ) async {
    final first = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final second = OfflineFileEntry(fileId: 1700000100, sizeBytes: 160);
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..files = [second, first];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (2)'));
    await tester.pumpAndSettle();

    await tester.longPress(deviceRow(first.fileId));
    await tester.pumpAndSettle();
    expect(c.selectedFileIds, {first.fileId});

    await tester.enterText(
      find.byKey(const ValueKey('device-recording-search')),
      '${second.fileId}',
    );
    await tester.pump();
    expect(deviceRow(first.fileId), findsNothing);

    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    expect(c.selectedFileIds, {second.fileId});
  });

  testWidgets('search and sort survive a tab switch', (tester) async {
    const path = '/tmp/1783917051_会议.wav';
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    final localFieldKey = const ValueKey('local-recording-search');
    final deviceFieldKey = const ValueKey('device-recording-search');
    await tester.enterText(find.byKey(localFieldKey), '会');
    await tester.pump();

    await tester.tap(find.text('设备端'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(deviceFieldKey), '设备');
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byKey(deviceFieldKey)).controller?.text,
      '设备',
    );

    await tester.tap(find.text('本地 (1)'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byKey(localFieldKey)).controller?.text,
      '会',
    );
    expect(row(path), findsOneWidget);

    await tester.tap(find.text('设备端'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byKey(deviceFieldKey)).controller?.text,
      '设备',
    );
  });

  testWidgets('device row shows a disabled spinner while deleting', (
    tester,
  ) async {
    final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..files = [file];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();

    c.deletingDeviceFileIds.add(file.fileId);
    c.notifyListeners();
    await tester.pump();

    expect(find.byTooltip('正在删除'), findsOneWidget);
    expect(find.byTooltip('在设备上删除'), findsNothing);
    final button = tester.widget<IconButton>(
      find.byWidgetPredicate(
        (widget) => widget is IconButton && widget.tooltip == '正在删除',
      ),
    );
    expect(button.onPressed, isNull);
    expect(
      find.descendant(
        of: deviceRow(file.fileId),
        matching: find.byType(CircularProgressIndicator),
      ),
      findsOneWidget,
    );
  });

  testWidgets('local delete confirmation explains sidecar metadata', (
    tester,
  ) async {
    const path = '/tmp/1783917051_会议.wav';
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.longPress(row(path));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('删除所选'));
    await tester.pumpAndSettle();
    // A long-press batch delete of one row still states the sidecar copies
    // every local delete removes: .wav/.opus/.ogg/.opus.bin of the same take.
    expect(find.text('删除所选录音？'), findsOneWidget);
    expect(
      find.text(
        '将永久删除所选的 1 个本地录音，以及对应的文字稿/说话人姓名/翻译；'
        '同一录音的 .wav/.opus/.ogg/.opus.bin 副本会一并删除。此操作无法撤销。',
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  testWidgets('storage card shows summary values and retries pending deletes', (
    tester,
  ) async {
    final c = _FixedSummaryController(
      const StorageSummary(
        deviceUsedKb: 1258291,
        deviceTotalKb: 8388608,
        localCount: 3,
        localBytes: 1572864,
        pendingDeletes: 2,
        autoDeleteEnabled: false,
      ),
    );
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    expect(find.text('设备存储 1.2 GB / 8.0 GB'), findsOneWidget);
    expect(find.text('本地 3 个 · 1.5 MB'), findsOneWidget);
    expect(find.text('待自动删除 2'), findsOneWidget);
    // Same policy name as Settings → 录音存储与保留 and the one-time notice.
    expect(find.text('用完自动清理设备录音：关'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('retry-pending-deletes')));
    await tester.pump();
    expect(c.retries, 1);
  });

  testWidgets('storage card hides retry when disconnected or empty', (
    tester,
  ) async {
    final c = _FixedSummaryController(
      const StorageSummary(
        deviceUsedKb: null,
        deviceTotalKb: null,
        localCount: 0,
        localBytes: 0,
        pendingDeletes: 2,
        autoDeleteEnabled: true,
      ),
      connected: false,
    );
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    expect(find.text('设备存储 —'), findsOneWidget);
    expect(find.byKey(const ValueKey('retry-pending-deletes')), findsNothing);
    expect(find.text('用完自动清理设备录音：开'), findsOneWidget);
  });

  testWidgets('storage strip WAV action ends on the content edge at 32 pt', (
    tester,
  ) async {
    final c = _FixedSummaryController(
      const StorageSummary(
        deviceUsedKb: 1258291,
        deviceTotalKb: 8388608,
        localCount: 3,
        localBytes: 1572864,
        pendingDeletes: 0,
        autoDeleteEnabled: false,
        wav: WavStorageBreakdown(
          count: 3,
          bytes: 5848,
          reclaimableCount: 1,
          reclaimableBytes: 3884,
        ),
      ),
    );
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    final storage = find.byKey(const ValueKey('storage-overview'));
    final wav = find.byKey(const ValueKey('wav-storage-details'));
    expect(tester.widget(storage), isA<Column>());
    expect(tester.getSize(wav).height, AppLayout.controlMd);
    // The trailing action ends on the same content edge as the strip itself;
    // the old card inset every action 8 pt to the left.
    expect(tester.getTopRight(wav).dx, tester.getTopRight(storage).dx);
    expect(tester.takeException(), isNull);
  });

  testWidgets('pending delete retry stays left of the 32 pt WAV action', (
    tester,
  ) async {
    final c = _FixedSummaryController(
      const StorageSummary(
        deviceUsedKb: 1258291,
        deviceTotalKb: 8388608,
        localCount: 3,
        localBytes: 1572864,
        pendingDeletes: 2,
        autoDeleteEnabled: false,
        wav: WavStorageBreakdown(
          count: 3,
          bytes: 5848,
          reclaimableCount: 1,
          reclaimableBytes: 3884,
        ),
      ),
    );
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    final storage = find.byKey(const ValueKey('storage-overview'));
    final retry = find.byKey(const ValueKey('retry-pending-deletes'));
    final wav = find.byKey(const ValueKey('wav-storage-details'));
    expect(tester.getSize(retry).height, AppLayout.controlMd);
    expect(tester.getSize(wav).height, AppLayout.controlMd);
    expect(
      tester.getTopLeft(wav).dx,
      greaterThanOrEqualTo(tester.getTopRight(retry).dx),
    );
    // Retry sits to the left of the WAV action, and the WAV action is
    // still the row's trailing control on the content edge when the policy
    // text wraps.
    expect(tester.getTopRight(wav).dx, tester.getTopRight(storage).dx);
    expect(tester.takeException(), isNull);
  });

  testWidgets('storage strip wraps its long Chinese policy at 320 / 2x', (
    tester,
  ) async {
    final c = _FixedSummaryController(
      const StorageSummary(
        deviceUsedKb: 1258291,
        deviceTotalKb: 8388608,
        localCount: 3,
        localBytes: 1572864,
        pendingDeletes: 2,
        autoDeleteEnabled: false,
        wav: WavStorageBreakdown(
          count: 3,
          bytes: 5848,
          reclaimableCount: 1,
          reclaimableBytes: 3884,
        ),
      ),
    );
    addTearDown(c.dispose);
    await pumpFiles(tester, c, size: const Size(320, 740), scale: 2);

    final storage = find.byKey(const ValueKey('storage-overview'));
    final wav = find.byKey(const ValueKey('wav-storage-details'));
    // The full Chinese policy stays rendered (wrapped, not truncated).
    expect(find.text('用完自动清理设备录音：关'), findsOneWidget);
    expect(find.text('待自动删除 2'), findsOneWidget);
    expect(
      tester.getSize(wav).height,
      greaterThanOrEqualTo(AppLayout.controlMd),
    );
    expect(tester.getTopRight(wav).dx, tester.getTopRight(storage).dx);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a long local title keeps a manual tooltip and a flush date', (
    tester,
  ) async {
    const stamp = 1704067199;
    const label = '一段很长很长的录音名称用于检查标题省略与日期列';
    const path = '/tmp/${stamp}_$label.wav';
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    final row = find.byKey(const ValueKey('recording-row-$path'));
    expect(tester.getSize(row).height, AppLayout.localRowHeight);
    final tooltip = tester.widget<Tooltip>(
      find.descendant(of: row, matching: find.byType(Tooltip)).first,
    );
    // Manual trigger leaves the platform long-press gesture for selection;
    // mouse hover still reveals the full name (asserted below).
    expect(tooltip.message, label);
    expect(tooltip.triggerMode, TooltipTriggerMode.manual);

    final title = find.descendant(of: row, matching: find.text(label));
    final titleText = tester.widget<Text>(title.first);
    expect(titleText.maxLines, 1);
    final titleStyle = titleText.style!;
    expect(titleStyle.fontSize, AppType.rowTitle.fontSize);
    expect(titleStyle.fontWeight, AppType.rowTitle.fontWeight);
    expect(titleStyle.color, AppColors.textPrimary);

    final date = find.byKey(const ValueKey('recording-date-$path'));
    final dateText = tester.widget<Text>(date);
    expect(dateText.textAlign, TextAlign.end);
    final dateStyle = dateText.style!;
    expect(dateStyle.fontSize, AppType.meta.fontSize);
    expect(dateStyle.fontWeight, AppType.meta.fontWeight);
    expect(dateStyle.color, AppColors.textMuted);
    final chevron = find.descendant(
      of: row,
      matching: find.byIcon(Icons.chevron_right_rounded),
    );
    expect(chevron, findsNothing);
    expect(
      tester.getTopRight(row).dx - tester.getTopRight(date).dx,
      AppSpacing.md,
    );
    final clock = find.descendant(of: row, matching: find.text('--:--'));
    expect(tester.getTopRight(clock).dx, tester.getTopRight(date).dx);
    expect(tester.getCenter(clock).dy, lessThan(tester.getCenter(date).dy));

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(title.first));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text(label), findsNWidgets(2));

    await mouse.moveTo(const Offset(5, 5));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.longPress(title.first);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsOneWidget,
    );
    expect(find.byType(Checkbox), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a long local title keeps two lines and the date at 320 / 2x', (
    tester,
  ) async {
    const stamp = 1704067199;
    const label = '一段很长很长的录音名称用于检查标题省略与日期列';
    const path = '/tmp/${stamp}_$label.wav';
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c, size: const Size(320, 740), scale: 2);

    final row = find.byKey(const ValueKey('recording-row-$path'));
    expect(
      tester.getSize(row).height,
      greaterThanOrEqualTo(AppLayout.localRowHeight),
    );
    final title = tester.widget<Text>(
      find.descendant(of: row, matching: find.text(label)),
    );
    expect(title.maxLines, 2);
    final date = find.byKey(const ValueKey('recording-date-$path'));
    final dateText = tester.widget<Text>(date);
    expect(dateText.textAlign, TextAlign.end);
    final chevron = find.descendant(
      of: row,
      matching: find.byIcon(Icons.chevron_right_rounded),
    );
    expect(chevron, findsNothing);
    expect(
      tester.getTopRight(row).dx - tester.getTopRight(date).dx,
      AppSpacing.md,
    );
    final clock = find.descendant(of: row, matching: find.text('--:--'));
    expect(tester.getTopRight(clock).dx, tester.getTopRight(date).dx);
    expect(tester.getCenter(clock).dy, lessThan(tester.getCenter(date).dy));
    expect(tester.takeException(), isNull);
  });

  testWidgets('selection count survives search changes on both tabs', (
    tester,
  ) async {
    const alpha = '/tmp/1783917051_Alpha.wav';
    const beta = '/tmp/1783917052_Beta.wav';
    final first = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final second = OfflineFileEntry(fileId: 1700000100, sizeBytes: 160);
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..exportedPaths = [alpha, beta]
      ..files = [second, first];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.longPress(row(alpha));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('local-recording-search')),
      'Beta',
    );
    await tester.pump();
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(checkboxIn(tester, row(beta)).value, isFalse);

    await tester.tap(find.byTooltip('取消选择'));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsNothing);

    await tester.tap(find.text('设备端 (2)'));
    await tester.pumpAndSettle();
    await tester.longPress(deviceRow(first.fileId));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('device-recording-search')),
      '${second.fileId}',
    );
    await tester.pump();
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(c.selectedFileIds, {first.fileId});
    expect(
      tester
          .widget<Checkbox>(
            find.descendant(
              of: deviceRow(second.fileId),
              matching: find.byType(Checkbox),
            ),
          )
          .value,
      isFalse,
    );
  });

  testWidgets('local search matches the shown date title and fileId text', (
    tester,
  ) async {
    const path = '/tmp/1783917051.wav';
    final date = DateTime.fromMillisecondsSinceEpoch(1783917051 * 1000);
    String pad(int value) => value.toString().padLeft(2, '0');
    final dateText = '${date.year}/${pad(date.month)}/${pad(date.day)}';
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path];
    c.transcriptsByFileId[1783917051] = '设备端转写片段';
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    expect(find.textContaining(dateText), findsOneWidget);

    final field = find.byKey(const ValueKey('local-recording-search'));
    await tester.enterText(field, dateText);
    await tester.pump();
    expect(row(path), findsOneWidget);

    await tester.enterText(field, '设备端转写片段');
    await tester.pump();
    expect(row(path), findsOneWidget);
  });

  testWidgets('device sort menu reorders rows and survives a tab switch', (
    tester,
  ) async {
    const local = '/tmp/1783917051_本地.wav';
    final short = OfflineFileEntry(fileId: 1700000100, sizeBytes: 1000);
    final long = OfflineFileEntry(fileId: 1700000000, sizeBytes: 5000);
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..files = [short, long]
      ..exportedPaths = [local];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (2)'));
    await tester.pumpAndSettle();
    expectVerticalOrder(tester, [
      deviceRow(short.fileId),
      deviceRow(long.fileId),
    ]);

    await tester.tap(find.byKey(const ValueKey('device-recording-sort')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('时长'));
    await tester.pumpAndSettle();
    expectVerticalOrder(tester, [
      deviceRow(long.fileId),
      deviceRow(short.fileId),
    ]);

    await tester.tap(find.text('本地 (1)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('设备端 (2)'));
    await tester.pumpAndSettle();
    expectVerticalOrder(tester, [
      deviceRow(long.fileId),
      deviceRow(short.fileId),
    ]);
  });

  testWidgets('device batch delete confirms and reports partial failure', (
    tester,
  ) async {
    final first = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final second = OfflineFileEntry(fileId: 1700000100, sizeBytes: 160);
    final c =
        _BatchDeleteController(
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
          )
          ..connected = true
          ..selecting = true
          ..files = [first, second];
    c.selectedFileIds.addAll([first.fileId, second.fileId]);
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (2)'));
    await tester.pumpAndSettle();

    expect(find.text('已选 2 项'), findsOneWidget);
    await tester.tap(find.byTooltip('删除所选'));
    await tester.pumpAndSettle();
    expect(find.text('删除设备端录音？'), findsOneWidget);
    expect(
      find.text('将删除设备上的 2 个录音；其中 2 个尚未保存到本地，删除后无法恢复。本地已保存的 0 个不受影响。'),
      findsOneWidget,
    );

    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(c.batchDeleteCalls, 1);
    expect(find.text('已删除 1 条，1 条尚未确认'), findsOneWidget);
    expect(find.text('重试未确认项'), findsOneWidget);
  });

  testWidgets('device batch delete cancel skips the controller and success '
      'reports the full count', (tester) async {
    final first = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final second = OfflineFileEntry(fileId: 1700000100, sizeBytes: 160);
    final c =
        _BatchDeleteController(
            DeviceDeleteBatchOutcome(
              deleted: 2,
              failed: const [],
              results: [
                DeviceDeleteOutcome(fileId: first.fileId, deleted: true),
                DeviceDeleteOutcome(fileId: second.fileId, deleted: true),
              ],
            ),
          )
          ..connected = true
          ..selecting = true
          ..files = [first, second];
    c.selectedFileIds.addAll([first.fileId, second.fileId]);
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (2)'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('删除所选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(c.batchDeleteCalls, 0);
    expect(find.text('删除设备端录音？'), findsNothing);

    await tester.tap(find.byTooltip('删除所选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(c.batchDeleteCalls, 1);
    expect(find.text('已删除 2 条设备录音'), findsOneWidget);
  });

  testWidgets('storage card reads device usage from the controller info', (
    tester,
  ) async {
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..info = DeviceInfoModel(
        totalMemoryKb: 8388608,
        freeMemoryKb: 8388608 - 1258291,
      );
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    expect(find.text('设备存储 1.2 GB / 8.0 GB'), findsOneWidget);
  });

  testWidgets('local empty state starts a take and reveals the device tab', (
    tester,
  ) async {
    final c = _EmptyActionsController(connected: true);
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    expect(find.text('暂无本地录音'), findsOneWidget);
    final startAction = find.byKey(const ValueKey('empty-start-record'));
    final deviceAction = find.byKey(const ValueKey('empty-show-device'));
    expect(tester.getSize(startAction).height, AppLayout.controlMd);
    expect(tester.getSize(deviceAction).height, AppLayout.controlMd);
    await tester.tap(startAction);
    expect(c.startCalls, 1);

    await tester.tap(deviceAction);
    await tester.pumpAndSettle();
    expect(find.text('设备上暂无录音'), findsOneWidget);

    final refresh = find.byKey(const ValueKey('refresh-device-list'));
    expect(tester.getSize(refresh).height, AppLayout.controlMd);
    await tester.tap(refresh);
    expect(c.deviceRefreshes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('empty state actions stay at least 32 pt at 320 / 2x', (
    tester,
  ) async {
    final c = _EmptyActionsController(connected: true);
    addTearDown(c.dispose);
    await pumpFiles(tester, c, size: const Size(320, 740), scale: 2);

    final start = find.byKey(const ValueKey('empty-start-record'));
    final device = find.byKey(const ValueKey('empty-show-device'));
    expect(
      tester.getSize(start).height,
      greaterThanOrEqualTo(AppLayout.controlMd),
    );
    expect(
      tester.getSize(device).height,
      greaterThanOrEqualTo(AppLayout.controlMd),
    );
    await tester.tap(device);
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byKey(const ValueKey('refresh-device-list'))).height,
      greaterThanOrEqualTo(AppLayout.controlMd),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('selected rows show an Apple rounded selection fill on both tabs', (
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

    BoxDecoration? fillOf(String key) {
      final finder = find.byKey(ValueKey(key));
      if (finder.evaluate().isEmpty) return null;
      return tester.widget<DecoratedBox>(finder).decoration as BoxDecoration;
    }

      final localBarKey = 'recording-row-selection-bar-$path';
      final localFillKey = 'recording-row-selection-fill-$path';
      final localBar = find.byKey(ValueKey(localBarKey));
      final localIcon = find
          .ancestor(
            of: find.descendant(
              of: row(path),
              matching: find.byWidgetPredicate(
                (w) => w is CustomPaint && w.painter is AudioWavePainter,
              ),
            ),
            matching: find.byType(Container),
          )
          .first;
      expect(tester.getSize(localIcon), const Size.square(34));
      final badge = find.byKey(ValueKey('audio-wave-$path'));
      expect(tester.getSize(badge), const Size(27, 26));
      final wave =
          tester.widget<CustomPaint>(badge).painter! as AudioWavePainter;
      expect(wave.envelope.heights, hasLength(10));
      expect(wave.idle, AppColors.textSecondary);
      final iconSurface =
          tester.widget<Container>(localIcon).decoration as BoxDecoration;
      expect(iconSurface.color, AppColors.surface);
      expect(iconSurface.borderRadius, AppRadius.controlBorder);
      expect(
        tester.widget<Container>(localBar).foregroundDecoration,
        isNull,
        reason: 'macOS list rows do not paint a 3 px left accent bar',
      );
      expect(fillOf(localFillKey), isNull);
      expect(
        tester.getTopLeft(localIcon).dx - tester.getTopLeft(localBar).dx,
        12,
      );
      final localHeight = tester.getSize(row(path)).height;

    await tester.longPress(row(path));
    await tester.pumpAndSettle();
    expect(fillOf(localFillKey)?.color, AppColors.selected);
    expect(fillOf(localFillKey)?.borderRadius, AppRadius.rowBorder);
    expect(tester.getSize(row(path)).height, localHeight);

      await tester.tap(find.text('设备端 (1)'));
      await tester.pumpAndSettle();
      final deviceBarKey = 'device-recording-row-selection-bar-${file.fileId}';
      final deviceFillKey =
          'device-recording-row-selection-fill-${file.fileId}';
      final deviceBar = find.byKey(ValueKey(deviceBarKey));
      final deviceBlock = find
          .ancestor(
            of: find.descendant(
              of: deviceRow(file.fileId),
              matching: find.byWidgetPredicate(
                (w) => w is CustomPaint && w.painter is AudioWavePainter,
              ),
            ),
            matching: find.byType(Container),
          )
          .first;
      expect(tester.getSize(deviceBlock), const Size.square(34));
      expect(tester.widget<Container>(deviceBar).foregroundDecoration, isNull);
      expect(fillOf(deviceFillKey), isNull);
      expect(
        tester.getTopLeft(deviceBlock).dx - tester.getTopLeft(deviceBar).dx,
        12,
      );

      await tester.longPress(deviceRow(file.fileId));
      await tester.pumpAndSettle();
      expect(fillOf(deviceFillKey)?.color, AppColors.selected);
      expect(fillOf(deviceFillKey)?.borderRadius, AppRadius.rowBorder);
      final selectedIcon = tester.widget<Container>(deviceBlock);
      expect(
        (selectedIcon.decoration as BoxDecoration).color,
        AppColors.segmentThumb,
      );
      final selectedPaint = tester.widget<CustomPaint>(
        find.byKey(ValueKey('audio-wave-${file.fileId}')),
      );
      final selectedWave = selectedPaint.painter! as AudioWavePainter;
      expect(selectedWave.idle, AppColors.accent);
      expect(selectedWave.envelope.heights, hasLength(10));
      final deviceHeight = tester.getSize(deviceRow(file.fileId)).height;

    // Entering selection mode hides the per-row actions, so compare toggling
    // inside the same mode: only the fill may change, not the height.
    await tester.tap(deviceRow(file.fileId));
    await tester.pumpAndSettle();
    expect(fillOf(deviceFillKey), isNull);
    expect(tester.getSize(deviceRow(file.fileId)).height, deviceHeight);

    await tester.tap(deviceRow(file.fileId));
    await tester.pumpAndSettle();
    expect(fillOf(deviceFillKey)?.color, AppColors.selected);
    expect(tester.getSize(deviceRow(file.fileId)).height, deviceHeight);
    expect(tester.takeException(), isNull);
  });

  testWidgets('search clear and sort keep a 40 pt hit target', (tester) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    expect(
      tester.getSize(find.byKey(const ValueKey('local-recording-sort'))),
      const Size(40, 40),
    );

    await tester.enterText(
      find.byKey(const ValueKey('local-recording-search')),
      'lunch',
    );
    await tester.pump();
    expect(tester.getSize(find.byTooltip('清除搜索')), const Size(40, 40));
    expect(
      tester
          .getSize(find.byKey(const ValueKey('local-recording-search-box')))
          .height,
      closeTo(AppLayout.searchFieldMinHeight, 0.5),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('search controls keep a 40 pt hit target at 2x', (tester) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c, scale: 2.0);

    expect(
      tester.getSize(find.byKey(const ValueKey('local-recording-sort'))),
      const Size(40, 40),
    );

    await tester.enterText(
      find.byKey(const ValueKey('local-recording-search')),
      'lunch',
    );
    await tester.pump();
    final clear = tester.getSize(find.byTooltip('清除搜索'));
    expect(clear.width, greaterThanOrEqualTo(40));
    expect(clear.height, greaterThanOrEqualTo(40));
    expect(tester.takeException(), isNull);
  });

  testWidgets('selection toolbar sits below the search row on both tabs', (
    tester,
  ) async {
    final c = _DownloadableLibraryController();
    addTearDown(c.dispose);
    // The reported 900x640 device-tab window: the download-all action is
    // visible, so its disappearance used to shift the search row.
    await pumpFiles(tester, c, size: const Size(900, 640));

    final localBox = find.byKey(const ValueKey('local-recording-search-box'));
    final localBefore = tester.getTopLeft(localBox);
    await tester.tap(find.byKey(const ValueKey('local-select-toggle')));
    await tester.pumpAndSettle();
    final localToolbar = find.byKey(
      const ValueKey('recording-selection-toolbar'),
    );
    expect(localToolbar, findsOneWidget);
    // The bar is row 2, so entering selection never moves the field.
    expect(tester.getTopLeft(localBox), localBefore);
    expect(
      tester.getTopLeft(localToolbar).dy,
      greaterThanOrEqualTo(tester.getBottomLeft(localBox).dy),
    );
    expectVerticalOrder(tester, [localBox, localToolbar]);

    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();
    final deviceBox = find.byKey(const ValueKey('device-recording-search-box'));
    // The device tab does have a downloadable row, so 「通过 Wi-Fi 下载全部」
    // sits above the field. Hiding it in selection mode must keep its box (and
    // therefore the search row) in place.
    final wifi = find.widgetWithText(OutlinedButton, '通过 Wi-Fi 下载全部');
    expect(wifi, findsOneWidget);
    final wifiSize = tester.getSize(wifi);
    expect(wifiSize.height, greaterThan(0));
    final deviceBefore = tester.getTopLeft(deviceBox);
    await tester.tap(find.byKey(const ValueKey('device-select-toggle')));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(deviceBox), deviceBefore);
    expect(
      tester.getSize(find.widgetWithText(OutlinedButton, '通过 Wi-Fi 下载全部')),
      wifiSize,
      reason: 'the download-all box must hold its space while selecting',
    );
    expect(
      tester.getTopLeft(localToolbar).dy,
      greaterThanOrEqualTo(tester.getBottomLeft(deviceBox).dy),
    );
    expectVerticalOrder(tester, [deviceBox, localToolbar]);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'local rows show a right-aligned recording date for named files',
    (tester) async {
      final now = DateTime.now();
      final sameYear = DateTime(now.year, 3, 5, 9, 7);
      final named = '/tmp/${sameYear.millisecondsSinceEpoch ~/ 1000}_团队会议.wav';
      final old = DateTime(2024, 6, 1, 8, 30);
      final olderNamed = '/tmp/${old.millisecondsSinceEpoch ~/ 1000}_旧录音.wav';
      final unnamed = '/tmp/${old.millisecondsSinceEpoch ~/ 1000 + 1}.wav';
      final c = RecorderController(loadPersistedState: false)
        ..exportedPaths = [named, olderNamed, unnamed];
      addTearDown(c.dispose);
      await pumpFiles(tester, c);

      // Same-year rows use MM-DD HH:mm so the month/day read inline.
      final sameYearDate = tester.widget<Text>(
        find.byKey(ValueKey('recording-date-$named')),
      );
      expect(sameYearDate.data, '03-05 09:07');
      expect(sameYearDate.textAlign, TextAlign.end);

      // Cross-year rows keep the year; a bare yyyy-MM-dd cannot be confused
      // with this year's date.
      expect(
        tester.widget<Text>(find.byKey(ValueKey('recording-date-$olderNamed'))),
        isA<Text>().having((text) => text.data, 'data', '2024-06-01'),
      );

      // An unnamed row's title already *is* the recording time: no duplicate.
      expect(find.byKey(ValueKey('recording-date-$unnamed')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  for (final variant in [
    (const Size(390, 844), 1.3),
    (const Size(320, 740), 1.5),
    (const Size(320, 740), 2.0),
  ]) {
    testWidgets(
      'the date column survives ${variant.$1} at ${variant.$2}x with a long title',
      (tester) async {
        final stamp = DateTime(2024, 12, 31, 23, 59);
        final path =
            '/tmp/${stamp.millisecondsSinceEpoch ~/ 1000}_一段很长很长的录音名称用于检查日期列.wav';
        final c = RecorderController(loadPersistedState: false)
          ..exportedPaths = [path];
        addTearDown(c.dispose);
        await pumpFiles(tester, c, size: variant.$1, scale: variant.$2);

        // The date is not squeezed to zero/ellipsized away by the long
        // duration+status on the left: both columns keep a positive width.
        final date = find.byKey(ValueKey('recording-date-$path'));
        expect(date, findsOneWidget);
        expect(tester.getSize(date).width, greaterThan(0));
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('a failed local reload keeps a persistent stale strip', (
    tester,
  ) async {
    const path = '/tmp/1783917051_会议.wav';
    final c = _StaleLibraryController()..exportedPaths = [path];
    c.localLibraryLoadFailed = true;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    final strip = find.byKey(const ValueKey('local-list-stale'));
    expect(strip, findsOneWidget);
    expect(find.text('刷新本地列表失败，列表可能不是最新'), findsOneWidget);
    expect(row(path), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('retry-local-list-stale')));
    await tester.pump();
    expect(c.refreshes, 1);
    expect(find.text('正在重新读取本地库…'), findsOneWidget);
    expect(find.byKey(const ValueKey('retry-local-list-stale')), findsNothing);

    c.reload.complete();
    await tester.pump();
    expect(find.text('刷新本地列表失败，列表可能不是最新'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'the workbench detail row is marked without entering selection mode',
    (tester) async {
      const alpha = '/tmp/1783917051_Alpha.wav';
      const beta = '/tmp/1783917052_Beta.wav';
      final c = RecorderController(loadPersistedState: false)
        ..connected = true
        ..exportedPaths = [alpha, beta]
        ..files = [OfflineFileEntry(fileId: 1783917051, sizeBytes: 160)];
      addTearDown(c.dispose);
      await pumpFiles(
        tester,
        c,
        highlightReference: const RecordingReference(
          fileId: 1783917051,
          path: alpha,
        ),
      );

      BoxDecoration? localFill(String path) {
        final finder = find.byKey(ValueKey('recording-row-selection-fill-$path'));
        if (finder.evaluate().isEmpty) return null;
        return tester.widget<DecoratedBox>(finder).decoration as BoxDecoration;
      }

      expect(localFill(alpha)?.color, AppColors.selected);
      expect(localFill(alpha)?.borderRadius, AppRadius.rowBorder);
      expect(localFill(beta), isNull);

      // Display-only: the detail marker never becomes a checkbox/selection.
      expect(
        find.descendant(of: row(alpha), matching: find.byType(Checkbox)),
        findsNothing,
      );
      expect(find.text('已选 1 项'), findsNothing);

      // The device tab gets the same marker from the shared reference's id.
      await tester.tap(find.text('设备端 (1)'));
      await tester.pumpAndSettle();
      BoxDecoration? deviceFill() {
        final finder = find.byKey(
          const ValueKey('device-recording-row-selection-fill-1783917051'),
        );
        if (finder.evaluate().isEmpty) return null;
        return tester.widget<DecoratedBox>(finder).decoration as BoxDecoration;
      }

      expect(deviceFill()?.color, AppColors.selected);
      expect(deviceFill()?.borderRadius, AppRadius.rowBorder);
      expect(
        find.descendant(
          of: deviceRow(1783917051),
          matching: find.byType(Checkbox),
        ),
        findsNothing,
      );
      await tester.tap(find.text('本地 (2)'));
      await tester.pumpAndSettle();

      // Selection mode suppresses the marker unless the row is actually
      // checked, so it can never read as a second, stale selection.
      await tester.tap(find.byKey(const ValueKey('local-select-toggle')));
      await tester.pumpAndSettle();
      expect(localFill(alpha), isNull);
      expect(
        find.descendant(of: row(alpha), matching: find.byType(Checkbox)),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('loading skeleton shimmers and goes static for reduce motion', (
    tester,
  ) async {
    final c = RecorderController(loadPersistedState: false)
      ..localLibraryLoaded = false;
    addTearDown(c.dispose);

    await pumpFiles(tester, c);
    expect(
      find.byKey(const ValueKey('library-skeleton-shimmer')),
      findsNWidgets(3),
    );

    LinearGradient gradient() {
      final container = tester.widget<Container>(
        find
            .descendant(
              of: find.byKey(const ValueKey('library-skeleton-shimmer')).first,
              matching: find.byWidgetPredicate(
                (widget) =>
                    widget is Container &&
                    widget.decoration is BoxDecoration &&
                    (widget.decoration! as BoxDecoration).gradient
                        is LinearGradient,
              ),
            )
            .first,
      );
      return (container.decoration! as BoxDecoration).gradient!
          as LinearGradient;
    }

    final before = gradient().begin;
    await tester.pump(const Duration(milliseconds: 300));
    expect(gradient().begin, isNot(before));

    await pumpFiles(tester, c, disableAnimations: true);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('library-skeleton-static')),
      findsNWidgets(3),
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('library-skeleton-static')).first,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Container &&
              widget.decoration is BoxDecoration &&
              (widget.decoration! as BoxDecoration).gradient != null,
        ),
      ),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'empty start action is disabled when the controller cannot start',
    (tester) async {
      final c = _EmptyActionsController(connected: true, startAllowed: false);
      addTearDown(c.dispose);
      await pumpFiles(tester, c);

      final button = tester.widget<FilledButton>(
        find.byKey(const ValueKey('empty-start-record')),
      );
      expect(button.onPressed, isNull);
      expect(c.startCalls, 0);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'FilesBody onSelect intercepts rows, while null keeps the detail push',
    (tester) async {
      const localPath = '/tmp/1783917051_回调.wav';
      final file = OfflineFileEntry(fileId: 1783917052, sizeBytes: 160);
      final c = RecorderController(loadPersistedState: false)
        ..connected = true
        ..exportedPaths = [localPath]
        ..files = [file];
      addTearDown(c.dispose);

      RecordingReference? selected;
      await pumpFiles(tester, c, onSelect: (reference) => selected = reference);
      await tester.tap(row(localPath));
      await tester.pumpAndSettle();
      expect(selected?.fileId, 1783917051);
      expect(selected?.path, localPath);
      expect(find.byType(RecordingDetailScreen), findsNothing);

      selected = null;
      await tester.tap(find.text('设备端 (1)'));
      await tester.pumpAndSettle();
      await tester.tap(deviceRow(file.fileId));
      await tester.pumpAndSettle();
      expect(selected?.fileId, file.fileId);
      expect(selected?.path, isNull);
      expect(find.byType(RecordingDetailScreen), findsNothing);

      // Without the wide/medium hook, the row keeps its own route push.
      await pumpFiles(tester, c);
      await tester.tap(find.text('本地 (1)'));
      await tester.pumpAndSettle();
      await tester.tap(row(localPath));
      await tester.pumpAndSettle();
      expect(find.byType(RecordingDetailScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('delete status stays on the detail page, not in file rows', (
    tester,
  ) async {
    const localPath = '/tmp/1700000000.wav';
    final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final c = _StatusProbeController()
      ..files = [file]
      ..exportedPaths = [localPath];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();

    final rowFinder = deviceRow(file.fileId);
    expect(rowFinder, findsOneWidget);
    final rowCopy = tester
        .widgetList<Text>(
          find.descendant(of: rowFinder, matching: find.byType(Text)),
        )
        .map((text) => text.data ?? '')
        .join('\n');
    // The detail page is the only surface that renders the decision; the list
    // keeps its existing row status and never duplicates the status copy.
    expect(rowCopy, isNot(contains('本地副本')));
    expect(rowCopy, isNot(contains('设备文件待删除')));
    expect(rowCopy, isNot(contains('设备录音已保留')));
    expect(rowCopy, isNot(contains('/tmp/')));
    expect(
      c.statusReads,
      0,
      reason: 'FilesBody must not read the detail-only delete projection',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a local row exposes one row-level semantics label', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    const path = '/tmp/1783917051_团队会议.wav';
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path]
      ..transcriptsByPath[path] = '讨论季度预算';
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    try {
      final node = tester.getSemantics(
        find.byKey(const ValueKey('local-row-semantics-$path')),
      );
      expect(node.label, contains('团队会议'));
      expect(node.label, contains('有文字稿'));
      expect(node.label, contains('--:--'));
    } finally {
      semantics.dispose();
    }
  });

  // ── Disconnected device empty state / device stale strip ─────────────

  testWidgets('the disconnected device tab offers an in-place scan entry', (
    tester,
  ) async {
    final c = _DeviceScanController()..connected = false;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端'));
    await tester.pumpAndSettle();

    expect(find.text('未连接设备'), findsOneWidget);
    final scan = find.byKey(const ValueKey('device-empty-scan'));
    expect(scan, findsOneWidget);
    expect(tester.widget<ButtonStyleButton>(scan).onPressed, isNotNull);
    expect(
      tester.getSize(scan).height,
      greaterThanOrEqualTo(AppLayout.controlMd),
    );
    // Rendering the empty state must not start a BLE scan on its own; only an
    // explicit tap may open the sheet (which restarts the ladder itself).
    expect(c.scanCalls, 0);

    await tester.tap(scan);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(c.scanCalls, greaterThanOrEqualTo(1));
    expect(find.byType(ScanDevicesSheet), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the device scan entry disables while connecting', (
    tester,
  ) async {
    final c = _DeviceScanController()..connected = false;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端'));
    await tester.pumpAndSettle();
    final scan = find.byKey(const ValueKey('device-empty-scan'));

    c
      ..phase = AppPhase.connecting
      ..notifyListeners();
    await tester.pump();
    expect(tester.widget<ButtonStyleButton>(scan).onPressed, isNull);

    // The sheet the button opens is the scan-results surface, so a scan in
    // flight keeps the entry live (same contract as the device page).
    c
      ..phase = AppPhase.scanning
      ..notifyListeners();
    await tester.pump();
    expect(tester.widget<ButtonStyleButton>(scan).onPressed, isNotNull);
    expect(find.text('未连接设备'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the device scan entry keeps a 32 pt target at 320 / 2x', (
    tester,
  ) async {
    final c = _DeviceScanController()..connected = false;
    addTearDown(c.dispose);
    await pumpFiles(tester, c, size: const Size(320, 740), scale: 2);
    await tester.tap(find.text('设备端'));
    await tester.pumpAndSettle();

    expect(find.text('未连接设备'), findsOneWidget);
    expect(
      tester.getSize(find.byKey(const ValueKey('device-empty-scan'))).height,
      greaterThanOrEqualTo(AppLayout.controlMd),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a connected empty device tab keeps refresh, not scan', (
    tester,
  ) async {
    final c = _EmptyActionsController(connected: true);
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端'));
    await tester.pumpAndSettle();

    // The sheet's own title is「扫描设备」; before opening it the connected
    // empty state must not advertise a scan entry at all.
    expect(find.text('扫描设备'), findsNothing);
    expect(find.text('设备上暂无录音'), findsOneWidget);
    final refresh = find.byKey(const ValueKey('refresh-device-list'));
    expect(refresh, findsOneWidget);
    expect(
      tester.getSize(refresh).height,
      greaterThanOrEqualTo(AppLayout.controlMd),
    );
    await tester.tap(refresh);
    expect(c.deviceRefreshes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a disconnected device tab never renders cached rows or a strip', (
    tester,
  ) async {
    final c = RecorderController(loadPersistedState: false)
      ..connected = false
      ..deviceLibraryLoadFailed = true
      ..files = [
        for (var i = 0; i < 20; i++)
          OfflineFileEntry(fileId: 1700000000 + i, sizeBytes: 160),
      ];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (20)'));
    await tester.pumpAndSettle();

    // Fail closed: a cached inventory is never shown over a dead link, and
    // the stale strip must not read as "these rows may be old" either.
    expect(find.text('未连接设备'), findsOneWidget);
    expect(find.byKey(const ValueKey('device-empty-scan')), findsOneWidget);
    expect(find.byKey(const ValueKey('device-list-stale')), findsNothing);
    for (var i = 0; i < 20; i++) {
      expect(deviceRow(1700000000 + i), findsNothing);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a failed device reload keeps every cached row and shows a stale strip',
    (tester) async {
      final c = _DeviceStaleController()
        ..connected = true
        ..files = [
          for (var i = 0; i < 20; i++)
            OfflineFileEntry(fileId: 1700000000 + i, sizeBytes: 160),
        ];
      addTearDown(c.dispose);
      // Tall enough that all 20 rows are built (the list is lazy).
      await pumpFiles(tester, c, size: const Size(390, 2600));
      await tester.tap(find.text('设备端 (20)'));
      await tester.pumpAndSettle();
      for (var i = 0; i < 20; i++) {
        expect(deviceRow(1700000000 + i), findsOneWidget);
      }

      c
        ..errorMessage = '刷新超时，请下拉重试'
        ..deviceLibraryLoadFailed = true
        ..notifyListeners();
      await tester.pump();

      for (var i = 0; i < 20; i++) {
        expect(deviceRow(1700000000 + i), findsOneWidget);
      }
      expect(find.text('设备端 (20)'), findsOneWidget);
      // The reason stays in the header banner; the strip only says the list
      // may be stale. Neither may claim the list is empty/unavailable.
      expect(find.byKey(const ValueKey('files-error-banner')), findsOneWidget);
      expect(find.text('刷新超时，请下拉重试'), findsOneWidget);
      expect(find.byKey(const ValueKey('device-list-stale')), findsOneWidget);
      expect(find.text('刷新设备列表失败，列表可能不是最新'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('retry-device-list-stale')),
        findsOneWidget,
      );
      // The strip explains staleness; the empty-list failure copy belongs to
      // the empty branch only (files_screen_test.dart pins it there).
      expect(find.text('无法获取录音列表'), findsNothing);

      // The strip lives below the tab bar and above the first device row, not
      // inside the scrollable header.
      final strip = find.byKey(const ValueKey('device-list-stale'));
      expect(
        tester.getTopLeft(strip).dy,
        greaterThan(tester.getBottomLeft(find.byType(TabBar)).dy),
      );
      expect(
        tester.getTopLeft(strip).dy,
        lessThan(tester.getTopLeft(deviceRow(1700000019)).dy),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a failed device reload keeps the search, the selection and the scroll',
    (tester) async {
      final c = _DeviceStaleController()
        ..connected = true
        ..files = [
          for (var i = 0; i < 20; i++)
            OfflineFileEntry(fileId: 1700000000 + i, sizeBytes: 160),
        ];
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await tester.tap(find.text('设备端 (20)'));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const ValueKey('device-recording-search')),
        '17000000',
      );
      await tester.pump();
      await tester.longPress(deviceRow(1700000019));
      await tester.pumpAndSettle();
      expect(find.text('已选 1 项'), findsOneWidget);
      expect(c.selectedFileIds, {1700000019});

      Finder listScrollable() => find
          .descendant(
            of: find.byKey(const ValueKey('device-recordings-refresh')),
            matching: find.byType(Scrollable),
          )
          .first;
      final scrollable = tester.state<ScrollableState>(listScrollable());
      scrollable.position.jumpTo(200);
      await tester.pump();
      final before = scrollable.position.pixels;

      c.setLoadFailed(true);
      await tester.pump();

      final after = tester
          .state<ScrollableState>(listScrollable())
          .position
          .pixels;
      expect((after - before).abs(), lessThanOrEqualTo(0.5));
      expect(
        tester
            .widget<TextField>(
              find.byKey(const ValueKey('device-recording-search')),
            )
            .controller
            ?.text,
        '17000000',
      );
      expect(c.selectedFileIds, {1700000019});
      expect(find.text('已选 1 项'), findsOneWidget);
      expect(find.text('设备端 (20)'), findsOneWidget);
      expect(find.byKey(const ValueKey('device-list-stale')), findsOneWidget);

      // The strip is anchored outside the scrollable list: scrolling the rows
      // must not carry it away, and it must not auto-hide on a timer.
      final strip = find.byKey(const ValueKey('device-list-stale'));
      final stripTop = tester.getTopLeft(strip).dy;
      tester
          .state<ScrollableState>(listScrollable())
          .position
          .jumpTo(after + 120);
      await tester.pump();
      expect(tester.getTopLeft(strip).dy, closeTo(stripTop, 0.5));
      await tester.pump(const Duration(seconds: 10));
      expect(strip, findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('the device stale strip retries once and reports progress', (
    tester,
  ) async {
    final c = _DeviceStaleController()
      ..connected = true
      ..files = [
        for (var i = 0; i < 3; i++)
          OfflineFileEntry(fileId: 1700000000 + i, sizeBytes: 160),
      ];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (3)'));
    await tester.pumpAndSettle();

    c.setLoadFailed(true);
    await tester.pump();
    expect(find.byKey(const ValueKey('device-list-stale')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('retry-device-list-stale')));
    await tester.pump();
    expect(c.deviceRefreshes, 1);
    expect(find.text('正在重新读取设备列表…'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('retry-device-list-stale')),
      findsNothing,
    );
    expect(find.text('刷新设备列表失败，列表可能不是最新'), findsNothing);

    // The controller only clears the flag on a successful publish; a finished
    // retry that still reports failure keeps the strip.
    c.reload.complete();
    await tester.pump();
    expect(find.byKey(const ValueKey('device-list-stale')), findsOneWidget);
    expect(find.text('刷新设备列表失败，列表可能不是最新'), findsOneWidget);

    c.setLoadFailed(false);
    await tester.pump();
    expect(find.byKey(const ValueKey('device-list-stale')), findsNothing);

    c.setLoadFailed(true);
    await tester.pump();
    expect(find.byKey(const ValueKey('device-list-stale')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('retry-device-list-stale')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('retry-device-list-stale')));
    await tester.pump();
    expect(c.deviceRefreshes, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an empty device list keeps its retryable hint, not a strip', (
    tester,
  ) async {
    final c = _EmptyActionsController(connected: true)
      ..deviceLibraryLoadFailed = true;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('device-list-stale')), findsNothing);
    expect(find.text('无法获取录音列表'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('retry-device-list')));
    expect(c.deviceRefreshes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('pulling the device list shows the stale-strip progress', (
    tester,
  ) async {
    final c = _DeviceStaleController()
      ..connected = true
      ..files = [
        for (var i = 0; i < 3; i++)
          OfflineFileEntry(fileId: 1700000000 + i, sizeBytes: 160),
      ];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (3)'));
    await tester.pumpAndSettle();

    await tester.drag(
      find.byKey(const ValueKey('device-recordings-refresh')),
      const Offset(0, 350),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(c.deviceRefreshes, 1);
    expect(find.byKey(const ValueKey('device-list-stale')), findsOneWidget);
    expect(find.text('正在重新读取设备列表…'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('retry-device-list-stale')),
      findsNothing,
    );

    c.reload.complete();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('device-list-stale')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the device stale strip fits 320 / 2x', (tester) async {
    final c = _DeviceStaleController()
      ..connected = true
      ..files = [
        for (var i = 0; i < 3; i++)
          OfflineFileEntry(fileId: 1700000000 + i, sizeBytes: 160),
      ];
    addTearDown(c.dispose);
    await pumpFiles(tester, c, size: const Size(320, 740), scale: 2);
    await tester.tap(find.text('设备端 (3)'));
    await tester.pumpAndSettle();

    c.setLoadFailed(true);
    await tester.pump();
    expect(find.byKey(const ValueKey('device-list-stale')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a device stale retry blocked by an active export is disabled and explained',
    (tester) async {
      final c = _DeviceStaleController()
        ..connected = true
        // `isExporting` is true for any non-idle/done/error/awaitJoin phase;
        // the controller's refreshDeviceFiles() returns immediately here.
        ..exportProgress = ExportProgress(phase: ExportPhase.transferring)
        ..files = [
          for (var i = 0; i < 3; i++)
            OfflineFileEntry(fileId: 1700000000 + i, sizeBytes: 160),
        ];
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await tester.tap(find.text('设备端 (3)'));
      await tester.pumpAndSettle();

      c.setLoadFailed(true);
      await tester.pump();

      expect(find.byKey(const ValueKey('device-list-stale')), findsOneWidget);
      expect(find.text('正在导出或下载，完成后再刷新列表'), findsOneWidget);
      final retry = find.byKey(const ValueKey('retry-device-list-stale'));
      expect(retry, findsOneWidget);
      expect(
        tester.widget<TextButton>(retry).onPressed,
        isNull,
        reason: 'a suppressed refresh must not leave a live 重试 button',
      );
      await tester.tap(retry, warnIfMissed: false);
      await tester.pump();
      expect(c.deviceRefreshes, 0);

      // Pull-to-refresh reaches the same guard; it explains instead of
      // silently doing nothing. Call the indicator callback directly so the
      // assertion is about the guard, not gesture thresholds.
      await tester
          .widget<RefreshIndicator>(
            find.byKey(const ValueKey('device-recordings-refresh')),
          )
          .onRefresh();
      await tester.pump();
      expect(c.deviceRefreshes, 0);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.text('正在导出或下载，完成后可刷新设备列表'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  // ── Local stale strip persistence / state retention ─────────────────

  testWidgets(
    'a failed local reload keeps the stale strip and never uses a SnackBar',
    (tester) async {
      final paths = [
        for (var i = 0; i < 20; i++) '/tmp/${1783917051 + i}_会议${i + 1}.wav',
      ];
      final c = _StaleLibraryController()..exportedPaths = paths;
      c.localLibraryLoadFailed = true;
      addTearDown(c.dispose);
      await pumpFiles(tester, c);

      final strip = find.byKey(const ValueKey('local-list-stale'));
      expect(strip, findsOneWidget);
      expect(find.text('刷新本地列表失败，列表可能不是最新'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('retry-local-list-stale')),
        findsOneWidget,
      );
      expect(find.text('本地 (20)'), findsOneWidget);
      expect(row(paths.last), findsOneWidget);

      // Persistent, not a one-shot toast: 10 s later it still says the list
      // may be stale, and no SnackBar was ever used to report the failure.
      await tester.pump(const Duration(seconds: 10));
      expect(strip, findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);

      await tester.tap(find.byKey(const ValueKey('retry-local-list-stale')));
      await tester.pump();
      expect(c.refreshes, 1);
      expect(find.text('正在重新读取本地库…'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('retry-local-list-stale')),
        findsNothing,
      );

      c.reload.complete();
      await tester.pump();
      expect(find.text('刷新本地列表失败，列表可能不是最新'), findsOneWidget);
      expect(strip, findsOneWidget);

      // The controller clears the flag on a successful scan and publishes the
      // new catalog: only then may the strip disappear.
      const added = '/tmp/1783917071_新录音.wav';
      c
        ..localLibraryLoadFailed = false
        ..exportedPaths.add(added)
        ..notifyListeners();
      await tester.pump();
      expect(strip, findsNothing);
      expect(find.text('本地 (21)'), findsOneWidget);
      expect(row(added), findsOneWidget);
      expect(row(paths.last), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a failed local reload keeps the query, selection and scroll', (
    tester,
  ) async {
    final paths = [
      for (var i = 0; i < 20; i++) '/tmp/${1783917051 + i}_会议${i + 1}.wav',
    ];
    final c = _LocalFailingRefreshController()..exportedPaths = paths;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.enterText(
      find.byKey(const ValueKey('local-recording-search')),
      '会议1',
    );
    await tester.pump();
    await tester.longPress(row(paths[18]));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);

    Finder listScrollable() => find
        .descendant(
          of: find.byKey(const ValueKey('local-recordings-refresh')),
          matching: find.byType(Scrollable),
        )
        .first;
    final scrollable = tester.state<ScrollableState>(listScrollable());
    scrollable.position.jumpTo(160);
    await tester.pump();
    final before = scrollable.position.pixels;

    await c.refreshLocalFiles();
    await tester.pump();

    final after = tester
        .state<ScrollableState>(listScrollable())
        .position
        .pixels;
    expect((after - before).abs(), lessThanOrEqualTo(0.5));
    expect(
      tester
          .widget<TextField>(
            find.byKey(const ValueKey('local-recording-search')),
          )
          .controller
          ?.text,
      '会议1',
    );
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(find.byKey(const ValueKey('local-list-stale')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a successful local pull never shows the stale strip', (
    tester,
  ) async {
    const path = '/tmp/1783917051_会议.wav';
    final c = _LocalRefreshController()..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await tester.drag(
      find.byKey(const ValueKey('local-recordings-refresh')),
      const Offset(0, 350),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();

    expect(c.localRefreshes, 1);
    expect(find.byKey(const ValueKey('local-list-stale')), findsNothing);
    expect(row(path), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('search field uses 13 pt hint/input and 6 pt vertical padding', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    final field = tester.widget<TextField>(
      find.byKey(const ValueKey('local-recording-search')),
    );
    expect(field.style?.fontSize, 13);
    expect(field.decoration?.hintStyle?.fontSize, 13);
    expect(field.decoration?.hintStyle?.color, AppColors.textMuted);
    expect(
      field.decoration?.contentPadding,
      const EdgeInsets.symmetric(
        vertical: AppLayout.searchFieldVerticalPadding,
      ),
    );
    expect(
      tester
          .getSize(find.byKey(const ValueKey('local-recording-search-box')))
          .height,
      closeTo(AppLayout.searchFieldMinHeight, 0.5),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('search field grows at 320 / 2x without clipping', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Alpha.wav';
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path];
    addTearDown(c.dispose);
    await pumpFiles(tester, c, size: const Size(320, 740), scale: 2.0);

    final box = find.byKey(const ValueKey('local-recording-search-box'));
    expect(
      tester.getSize(box).height,
      greaterThan(AppLayout.searchFieldMinHeight),
    );
    final field = tester.widget<TextField>(
      find.byKey(const ValueKey('local-recording-search')),
    );
    expect(
      field.decoration?.contentPadding,
      const EdgeInsets.symmetric(
        vertical: AppLayout.searchFieldVerticalPadding,
      ),
    );
    expect(field.style?.fontSize, 13);
    expect(field.decoration?.hintStyle?.fontSize, 13);
    expect(tester.takeException(), isNull);
  });

  for (final width in const [640.0, 764.0]) {
    testWidgets(
      'sort status label shows at ${width.toInt()} and follows menu selection',
      (tester) async {
        const alpha = '/tmp/1783917051_Alpha.wav';
        const beta = '/tmp/1783917052_Beta.wav';
        final c = RecorderController(loadPersistedState: false)
          ..exportedPaths = [alpha, beta];
        addTearDown(c.dispose);
        await pumpFiles(tester, c, size: Size(width, 700));

        final sortKey = find.byKey(const ValueKey('local-recording-sort'));
        expect(sortKey, findsOneWidget);
        expect(find.text('按时间 · 新→旧'), findsOneWidget);
        expect(find.byTooltip('排序'), findsOneWidget);

        await tester.tap(sortKey);
        await tester.pumpAndSettle();
        await tester.tap(find.text('名称'));
        await tester.pumpAndSettle();
        expect(find.text('按名称'), findsOneWidget);
        expect(find.text('按时间 · 新→旧'), findsNothing);

        await tester.tap(sortKey);
        await tester.pumpAndSettle();
        await tester.tap(find.text('最早优先'));
        await tester.pumpAndSettle();
        expect(find.text('按时间 · 旧→新'), findsOneWidget);
        expect(find.text('按名称'), findsNothing);

        await tester.tap(sortKey);
        await tester.pumpAndSettle();
        await tester.tap(find.text('时长'));
        await tester.pumpAndSettle();
        expect(find.text('按时长'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final variant in const [
    (Size(390, 844), 1.0),
    (Size(320, 740), 1.0),
    (Size(320, 740), 2.0),
  ]) {
    testWidgets(
      'narrow sort trigger collapses to a 40 pt icon with a sort tooltip '
      'at ${variant.$1.width.toInt()} / ${variant.$2}x',
      (tester) async {
        const alpha = '/tmp/1783917051_Alpha.wav';
        const beta = '/tmp/1783917052_Beta.wav';
        final c = RecorderController(loadPersistedState: false)
          ..exportedPaths = [alpha, beta];
        addTearDown(c.dispose);
        await pumpFiles(
          tester,
          c,
          size: variant.$1,
          scale: variant.$2,
        );

        final sortKey = find.byKey(const ValueKey('local-recording-sort'));
        expect(tester.getSize(sortKey), const Size(40, 40));
        expect(find.text('按时间 · 新→旧'), findsNothing);
        expect(find.byTooltip('排序：按时间 · 新→旧'), findsOneWidget);

        await tester.tap(sortKey);
        await tester.pumpAndSettle();
        await tester.tap(find.text('名称'));
        await tester.pumpAndSettle();
        expect(tester.getSize(sortKey), const Size(40, 40));
        expect(find.byTooltip('排序：按名称'), findsOneWidget);
        expect(find.byTooltip('排序：按时间 · 新→旧'), findsNothing);
        expect(find.text('按名称'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }
}

class _DeviceScanController extends RecorderController {
  _DeviceScanController() : super(loadPersistedState: false);

  int scanCalls = 0;

  /// Counts only: the real scan owns a 30 s timeout timer and the BLE stack.
  @override
  Future<void> startScan() async {
    scanCalls++;
  }
}

class _DeviceStaleController extends RecorderController {
  _DeviceStaleController() : super(loadPersistedState: false);

  final Completer<void> reload = Completer<void>();
  int deviceRefreshes = 0;

  @override
  Future<void> refreshDeviceFiles() {
    deviceRefreshes++;
    return reload.future;
  }

  void setLoadFailed(bool value) {
    deviceLibraryLoadFailed = value;
    notifyListeners();
  }
}

class _LocalFailingRefreshController extends RecorderController {
  _LocalFailingRefreshController() : super(loadPersistedState: false);

  int localRefreshes = 0;

  @override
  Future<void> refreshLocalFiles() async {
    localRefreshes++;
    localLibraryLoadFailed = true;
    notifyListeners();
  }
}

class _LocalRefreshController extends RecorderController {
  _LocalRefreshController() : super(loadPersistedState: false);

  int localRefreshes = 0;

  @override
  Future<void> refreshLocalFiles() async {
    localRefreshes++;
  }
}

class _StaleLibraryController extends RecorderController {
  _StaleLibraryController() : super(loadPersistedState: false);

  final Completer<void> reload = Completer<void>();
  int refreshes = 0;

  @override
  Future<void> refreshLocalFiles() {
    refreshes++;
    return reload.future;
  }
}

/// Device tab with a downloadable row, so「通过 Wi-Fi 下载全部」is mounted
/// above the search field and must keep the field's position while selecting.
class _DownloadableLibraryController extends RecorderController {
  _DownloadableLibraryController() : super(loadPersistedState: false) {
    connected = true;
    exportedPaths = ['/tmp/1783917051_Alpha.wav'];
    files = [OfflineFileEntry(fileId: 1783917051, sizeBytes: 160)];
  }
}

class _StatusProbeController extends RecorderController {
  _StatusProbeController() : super(loadPersistedState: false) {
    connected = true;
  }

  int statusReads = 0;

  @override
  DeviceDeleteStatus? deviceDeleteStatusForFileId(int? fileId) {
    statusReads++;
    return const DeviceDeleteStatus(
      stage: DeviceDeleteStage.pending,
      reason: DeviceDeleteReason.manifestPending,
      localCopyConfirmed: true,
    );
  }
}

class _BatchDeleteController extends RecorderController {
  _BatchDeleteController(this._outcome) : super(loadPersistedState: false);

  final DeviceDeleteBatchOutcome _outcome;
  int batchDeleteCalls = 0;
  List<int>? lastFileIds;

  @override
  Future<DeviceDeleteBatchOutcome> deleteDeviceFilesConfirmed(
    Iterable<int> fileIds,
  ) async {
    batchDeleteCalls++;
    lastFileIds = fileIds.toList(growable: false);
    return _outcome;
  }
}

class _FixedSummaryController extends RecorderController {
  _FixedSummaryController(this._summary, {bool connected = true})
    : super(loadPersistedState: false) {
    this.connected = connected;
  }

  final StorageSummary _summary;
  int retries = 0;

  @override
  StorageSummary get storageSummary => _summary;

  @override
  Future<void> retryPendingDeviceDeletes() async {
    retries++;
  }
}

class _CountingViewController extends RecorderController {
  _CountingViewController() : super(loadPersistedState: false);

  int views = 0;

  @override
  RecordingViewData recordingView(RecordingReference ref) {
    views++;
    return RecordingViewData(
      reference: ref,
      title: 'Recording',
      text: '',
      path: ref.path,
    );
  }
}

class _EmptyActionsController extends RecorderController {
  _EmptyActionsController({bool connected = false, this.startAllowed = true})
    : super(loadPersistedState: false) {
    this.connected = connected;
  }

  final bool startAllowed;
  int startCalls = 0;
  int deviceRefreshes = 0;

  @override
  bool get canStartRecording => startAllowed;

  @override
  Future<bool> startRecord() async {
    startCalls++;
    return true;
  }

  @override
  Future<void> refreshDeviceFiles() async {
    deviceRefreshes++;
  }
}
