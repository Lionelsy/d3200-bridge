// Device BLE batch download: selection-bar menu, confirmation, serial
// progress/stop and the partial-failure retry contract.
//
// The widget tests use a real [RecorderController] for selection/catalog
// behaviour with only the network call, the cheap "has a local copy" check and
// the exact completeness check overridden, so the toolbar sees the production
// `selectedFiles` + exact-filter semantics without touching a device.

import 'dart:async';

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Finder menuKey() => find.byKey(const ValueKey('device-download-menu'));

  Future<void> pumpFiles(
    WidgetTester tester,
    RecorderController controller, {
    Size size = const Size(390, 844),
    double scale = 1,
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
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: const Scaffold(body: FilesBody()),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> showDeviceTab(WidgetTester tester) async {
    await tester.tap(find.text('设备端 (2)'));
    await tester.pumpAndSettle();
  }

  Future<void> openDownloadMenu(WidgetTester tester) async {
    expect(menuKey(), findsOneWidget);
    await tester.tap(menuKey());
    await tester.pumpAndSettle();
  }

  PopupMenuItem<dynamic> bleMenuItem(WidgetTester tester) =>
      tester.widget<PopupMenuItem<dynamic>>(
        find.byWidgetPredicate(
          (widget) => widget is PopupMenuItem && widget.value == 'ble',
        ),
      );

  Future<void> confirmBatch(WidgetTester tester, {required int count}) async {
    expect(find.textContaining('将逐个下载所选的 $count 个录音'), findsOneWidget);
    await tester.tap(find.text('开始下载'));
    await tester.pumpAndSettle();
  }

  testWidgets('BLE menu submits exactly the selected unexported ids', (
    tester,
  ) async {
    final c = _BatchDownloadController()
      ..localCopies.add(101)
      ..outcomes.add(_success(downloaded: 1));
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await showDeviceTab(tester);

    await openDownloadMenu(tester);
    expect(bleMenuItem(tester).enabled, isTrue);
    await tester.tap(find.text('通过蓝牙逐个下载…'));
    await tester.pumpAndSettle();
    await confirmBatch(tester, count: 1);

    expect(c.calls, [
      [102],
    ], reason: '101 already has a complete local copy');
    expect(c.selecting, isFalse, reason: 'all success exits selection');
  });

  Future<void> expectBleMenuDisabled(
    _BatchDownloadController c,
    WidgetTester tester,
    String reason,
  ) async {
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await showDeviceTab(tester);
    await openDownloadMenu(tester);
    expect(bleMenuItem(tester).enabled, isFalse);
    expect(find.text(reason), findsOneWidget);
    // Close the menu so nothing leaks into the next frame.
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
  }

  testWidgets('busy fills the BLE item subtitle and disables it', (
    tester,
  ) async {
    final busy = _BatchDownloadController()..phase = AppPhase.busy;
    await expectBleMenuDisabled(busy, tester, '当前传输结束后再下载');
  });

  testWidgets('the Wi-Fi download-all button names why it is disabled', (
    tester,
  ) async {
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..files = [OfflineFileEntry(fileId: 1700000000, sizeBytes: 160)];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();

    final wifi = find.widgetWithText(OutlinedButton, '通过 Wi-Fi 下载全部');
    expect(wifi, findsOneWidget);
    expect(tester.widget<OutlinedButton>(wifi).onPressed, isNotNull);

    // A transfer in flight closes the batch export; the button must say so
    // instead of silently greying out (the BLE menu item already does).
    c.downloadingFileId = 999;
    c.notifyListeners();
    await tester.pump();
    expect(tester.widget<OutlinedButton>(wifi).onPressed, isNull);
    expect(find.byTooltip('当前传输结束后再下载'), findsOneWidget);

    c.downloadingFileId = null;
    c.connected = false;
    c.notifyListeners();
    await tester.pump();
    expect(tester.widget<OutlinedButton>(wifi).onPressed, isNull);
    expect(find.byTooltip('请先连接设备'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the Wi-Fi download-all action keeps 8 pt from the search row', (
    tester,
  ) async {
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..files = [OfflineFileEntry(fileId: 1700000000, sizeBytes: 160)];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();

    final wifi = find.widgetWithText(OutlinedButton, '通过 Wi-Fi 下载全部');
    // The search row is a 40 pt strip (its 34 pt min-height field is centred
    // inside it), so measure the row itself via its trailing 40 pt sort action.
    final searchRow = find.byKey(const ValueKey('device-recording-sort'));
    expect(wifi, findsOneWidget);
    expect(searchRow, findsOneWidget);
    // Two stacked actions need their own breathing room; without it the 32 pt
    // button sits flush against the search row.
    expect(
      tester.getTopLeft(searchRow).dy - tester.getBottomLeft(wifi).dy,
      closeTo(AppSpacing.sm, 0.5),
      reason: 'the download-all button and the search row stay 8 pt apart',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('unknown take disables the BLE item', (tester) async {
    final unknown = _BatchDownloadController()..unknownTakeFlag = true;
    await expectBleMenuDisabled(unknown, tester, '录音状态待确认，请先结束录音');
  });

  testWidgets('a locked selected row disables the BLE item', (tester) async {
    final locked = _BatchDownloadController()..lockedFirst = true;
    await expectBleMenuDisabled(locked, tester, '录音保存后再下载');
  });

  testWidgets('progress, stop and 320 / 2.0x layout', (tester) async {
    final c = _BatchDownloadController()
      ..progress = const BatchProgress(
        kind: BatchProgressKind.bleDownload,
        index: 1,
        total: 2,
        label: '2026-11-20 10:32',
        canCancel: true,
      );
    addTearDown(c.dispose);
    await pumpFiles(tester, c, size: const Size(320, 844), scale: 2);
    await showDeviceTab(tester);

    expect(
      find.byKey(const ValueKey('device-download-progress')),
      findsOneWidget,
    );
    expect(find.textContaining('正在下载 1/2…'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('device-download-stop')));
    expect(c.cancelCalls, 1);
    // Stop is between items: the row-level cancel (which aborts the in-flight
    // pull) must never be wired to this button.
    expect(c.singleCancelCalls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a batch that owns the link closes Wi-Fi/delete before the first progress',
    (tester) async {
      // The controller sets the flag synchronously, before its preparation
      // await; there is no [BatchProgress] yet in that window.
      final c = _BatchDownloadController()..batchActive = true;
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await showDeviceTab(tester);

      final save = tester.widget<IconButton>(
        find.widgetWithIcon(IconButton, Icons.save_alt_rounded),
      );
      expect(save.onPressed, isNull, reason: 'Wi-Fi export must not start');
      final delete = tester.widget<IconButton>(
        find.widgetWithIcon(IconButton, Icons.delete_outline_rounded),
      );
      expect(delete.onPressed, isNull, reason: 'device delete must not start');

      await openDownloadMenu(tester);
      expect(bleMenuItem(tester).enabled, isFalse);
      expect(find.text('正在批量下载'), findsOneWidget);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
    },
  );

  testWidgets('the preparation window already offers the batch stop entry', (
    tester,
  ) async {
    // `bleBatchDownloadActive` is set synchronously, before the controller's
    // preparation awaits; the first [BatchProgress] only arrives with the
    // first item. Without `batchActive` this whole window had no visible
    // feedback and no stop entry.
    final c = _BatchDownloadController()..batchActive = true;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await showDeviceTab(tester);

    expect(
      find.byKey(const ValueKey('device-download-progress')),
      findsOneWidget,
    );
    expect(find.text('正在准备批量下载…'), findsOneWidget);
    expect(
      find.textContaining('正在下载'),
      findsNothing,
      reason: 'no fake 0/N progress before the first item exists',
    );
    final stop = tester.widget<TextButton>(
      find.byKey(const ValueKey('device-download-stop')),
    );
    expect(stop.onPressed, isNotNull);

    await tester.tap(find.byKey(const ValueKey('device-download-stop')));
    await tester.pump();
    expect(c.cancelCalls, 1);
    expect(
      c.singleCancelCalls,
      0,
      reason: 'preparation stop must not abort the in-flight pull',
    );
    // The stop was accepted: the label reports the pending stop and the
    // button can no longer send a second request.
    expect(find.text('正在停止批量下载…'), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(
            find.byKey(const ValueKey('device-download-stop')),
          )
          .onPressed,
      isNull,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('stopping while preparing reports a cancelled batch', (
    tester,
  ) async {
    final c = _BatchDownloadController()
      ..pendingOutcome = Completer<BatchDownloadOutcome>();
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await showDeviceTab(tester);

    await openDownloadMenu(tester);
    await tester.tap(find.text('通过蓝牙逐个下载…'));
    await tester.pumpAndSettle();
    await confirmBatch(tester, count: 2);

    // The fake publishes `batchActive` from inside the call, like the
    // controller's synchronous reservation before its first await.
    expect(c.calls.single, [101, 102]);
    expect(find.text('正在准备批量下载…'), findsOneWidget);
    final stopKey = const ValueKey('device-download-stop');
    expect(tester.widget<TextButton>(find.byKey(stopKey)).onPressed, isNotNull);

    await tester.tap(find.byKey(stopKey));
    await tester.pump();
    expect(c.cancelCalls, 1);
    expect(c.singleCancelCalls, 0);
    expect(
      tester.widget<TextButton>(find.byKey(stopKey)).onPressed,
      isNull,
      reason: 'a second stop must not be sent while preparing',
    );

    // The fake resets `batchActive`/`cancelRequested` before the outcome is
    // delivered, like the controller's `finally`; the UI then reports the
    // cancellation with nothing downloaded.
    c.pendingOutcome!.complete(
      const BatchDownloadOutcome(
        downloaded: 0,
        skipped: 0,
        failed: [],
        remainingIds: [101, 102],
        cancelled: true,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('已停止批量下载；已下载 0 个'), findsOneWidget);
    expect(find.text('重试未完成'), findsNothing);
    expect(find.textContaining('未完成'), findsNothing);
    expect(c.selectedFileIds, {
      101,
      102,
    }, reason: 'every row that was never pulled stays selected for retry');
    expect(c.selecting, isTrue);
  });

  testWidgets('a truncated local copy is still offered for BLE download', (
    tester,
  ) async {
    // The device tab's cheap「已下载」gate is the single `unexportedFiles`
    // scan (overridden below); a truncated copy is reported as unexported, so
    // the exact async check must keep only the truncated one in the batch —
    // that is the row the controller will actually re-pull.
    final c = _BatchDownloadController()
      ..localCopies.addAll(const [101, 102])
      ..truncatedCopies.add(101)
      ..outcomes.add(_success(downloaded: 1));
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await showDeviceTab(tester);

    await openDownloadMenu(tester);
    expect(bleMenuItem(tester).enabled, isTrue);
    await tester.tap(find.text('通过蓝牙逐个下载…'));
    await tester.pumpAndSettle();
    await confirmBatch(tester, count: 1);

    expect(c.calls, [
      [101],
    ], reason: '102 is exactly complete; 101 is truncated and needs repair');
  });

  testWidgets('a selection of exact local copies does not start a batch', (
    tester,
  ) async {
    final c = _BatchDownloadController()..localCopies.addAll(const [101, 102]);
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await showDeviceTab(tester);

    await openDownloadMenu(tester);
    // The exact check is async, so the item stays enabled and the action
    // reports the no-op instead of pretending the selection is missing.
    expect(bleMenuItem(tester).enabled, isTrue);
    await tester.tap(find.text('通过蓝牙逐个下载…'));
    await tester.pumpAndSettle();

    expect(find.textContaining('将逐个下载所选的'), findsNothing);
    expect(find.text('所选录音均已有完整本地副本'), findsOneWidget);
    expect(c.calls, isEmpty);
    expect(
      c.selecting,
      isTrue,
      reason: 'a no-op must not leave selection mode',
    );
    expect(c.selectedFileIds, {101, 102});
  });

  testWidgets('partial failure keeps remaining selected and retries only it', (
    tester,
  ) async {
    final c = _BatchDownloadController()
      ..outcomes.add(
        const BatchDownloadOutcome(
          downloaded: 1,
          skipped: 0,
          failed: [(fileId: 102, reason: '下载失败')],
          remainingIds: [102],
          cancelled: false,
        ),
      )
      ..outcomes.add(_success(downloaded: 1));
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await showDeviceTab(tester);

    await openDownloadMenu(tester);
    await tester.tap(find.text('通过蓝牙逐个下载…'));
    await tester.pumpAndSettle();
    await confirmBatch(tester, count: 2);

    expect(c.calls.first, [101, 102]);
    expect(c.selectedFileIds, {102});
    expect(c.selecting, isTrue);
    expect(find.text('已下载 1 个；1 个未完成'), findsOneWidget);

    await tester.tap(find.text('重试未完成'));
    await tester.pumpAndSettle();

    expect(c.calls, [
      [101, 102],
      [102],
    ]);
    expect(c.selecting, isFalse);
  });

  testWidgets('a stopped batch keeps the remaining ids selected for retry', (
    tester,
  ) async {
    final c = _BatchDownloadController()
      ..outcomes.add(
        const BatchDownloadOutcome(
          downloaded: 1,
          skipped: 0,
          failed: [],
          remainingIds: [102],
          cancelled: true,
        ),
      );
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await showDeviceTab(tester);

    await openDownloadMenu(tester);
    await tester.tap(find.text('通过蓝牙逐个下载…'));
    await tester.pumpAndSettle();
    await confirmBatch(tester, count: 2);

    expect(c.calls.single, [101, 102]);
    expect(c.selectedFileIds, {102});
    expect(c.selecting, isTrue);
    // A cancellation with no failed item is neither reported as a failure nor
    // as an unfinished-item list.
    expect(find.text('已停止批量下载；已下载 1 个'), findsOneWidget);
    expect(find.textContaining('未完成'), findsNothing);
    expect(find.text('重试未完成'), findsNothing);
  });

  testWidgets('a stopped batch still names the failures from before the stop', (
    tester,
  ) async {
    // 102 fails, 101 is on the wire when the user stops. The controller now
    // reports `cancelled: true` even though a failed item keeps
    // `remainingIds` non-empty; it also clears `errorMessage`, so this
    // SnackBar is the only place the reason can still be shown.
    final c = _BatchDownloadController()
      ..outcomes.add(
        const BatchDownloadOutcome(
          downloaded: 1,
          skipped: 0,
          failed: [(fileId: 102, reason: '下载失败')],
          remainingIds: [102],
          cancelled: true,
        ),
      );
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await showDeviceTab(tester);

    await openDownloadMenu(tester);
    await tester.tap(find.text('通过蓝牙逐个下载…'));
    await tester.pumpAndSettle();
    await confirmBatch(tester, count: 2);

    expect(c.calls.single, [101, 102]);
    expect(
      find.text('已停止批量下载；已下载 1 个；1 个失败（下载失败）'),
      findsOneWidget,
      reason: 'the stop must not hide the failure that happened before it',
    );
    expect(
      find.text('已停止批量下载；已下载 1 个'),
      findsNothing,
      reason: 'a failed item changes the cancellation message',
    );
    expect(find.textContaining('未完成'), findsNothing);
    expect(
      find.text('重试未完成'),
      findsNothing,
      reason: 'row selection is the retry entry for a cancelled batch',
    );
    expect(c.selectedFileIds, {102});
    expect(c.selecting, isTrue);
  });

  testWidgets('cancelling before the first item reports zero downloaded', (
    tester,
  ) async {
    final c = _BatchDownloadController()
      ..outcomes.add(
        const BatchDownloadOutcome(
          downloaded: 0,
          skipped: 0,
          failed: [],
          remainingIds: [101, 102],
          cancelled: true,
        ),
      );
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await showDeviceTab(tester);

    await openDownloadMenu(tester);
    await tester.tap(find.text('通过蓝牙逐个下载…'));
    await tester.pumpAndSettle();
    await confirmBatch(tester, count: 2);

    expect(find.text('已停止批量下载；已下载 0 个'), findsOneWidget);
    expect(find.text('重试未完成'), findsNothing);
    expect(c.selectedFileIds, {101, 102});
    expect(c.selecting, isTrue, reason: 'the user may still retry explicitly');
  });

  testWidgets('skipped copies are not reported as unfinished', (tester) async {
    final c = _BatchDownloadController()
      ..outcomes.add(
        const BatchDownloadOutcome(
          downloaded: 0,
          skipped: 1,
          failed: [],
          remainingIds: [],
          cancelled: false,
        ),
      );
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await showDeviceTab(tester);

    await openDownloadMenu(tester);
    await tester.tap(find.text('通过蓝牙逐个下载…'));
    await tester.pumpAndSettle();
    await confirmBatch(tester, count: 2);

    expect(find.text('已下载 0 个；1 个已有本地副本'), findsOneWidget);
    expect(find.textContaining('未完成'), findsNothing);
  });

  // ── single-row cancel (C) ───────────────────────────────────────────
  Finder rowCancel(int id) =>
      find.byKey(ValueKey('device-cancel-download-$id'));

  testWidgets('the active device row swaps its action for cancel', (
    tester,
  ) async {
    final c = _BatchDownloadController()
      ..selecting = false
      ..downloadingFileId = 101
      ..canCancelFlag = true;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await showDeviceTab(tester);

    expect(
      rowCancel(101),
      findsOneWidget,
      reason: 'only the in-flight row may be cancelled',
    );
    expect(rowCancel(102), findsNothing);
    await tester.tap(rowCancel(101));
    expect(c.singleCancelCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a download that cannot be cancelled keeps the plain action', (
    tester,
  ) async {
    // `canCancelBleDownload` is false once the pull has accepted a cancel or
    // the row is only part of an automatic transfer.
    final c = _BatchDownloadController()
      ..selecting = false
      ..downloadingFileId = 101;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    // The row shows an indeterminate spinner, so the tab cannot settle.
    await tester.tap(find.text('设备端 (2)'));
    await tester.pump();
    // Finish the tab transition without waiting for the spinner to stop.
    await tester.pump(const Duration(milliseconds: 400));

    expect(rowCancel(101), findsNothing);
    expect(find.byTooltip('正在下载'), findsOneWidget);
  });
}

class _BatchDownloadController extends RecorderController {
  _BatchDownloadController() : super(loadPersistedState: false) {
    connected = true;
    files = [
      OfflineFileEntry(fileId: 101, sizeBytes: 160),
      OfflineFileEntry(fileId: 102, sizeBytes: 160),
    ];
    selecting = true;
    selectedFileIds.addAll(const [101, 102]);
  }

  final List<List<int>> calls = [];
  final List<BatchDownloadOutcome> outcomes = [];
  final Set<int> localCopies = {};

  /// Copies that exist but fail the exact length check; the production
  /// controller re-downloads these even though a cheap local-copy check would
  /// call them saved. They stay in [unexportedFiles].
  final Set<int> truncatedCopies = {};
  BatchProgress? progress;
  bool batchActive = false;
  bool cancelRequested = false;

  /// When set, [downloadFilesOverBle] publishes `batchActive` and waits for
  /// the test to complete the outcome, so the preparation window can be held
  /// open deterministically.
  Completer<BatchDownloadOutcome>? pendingOutcome;
  bool unknownTakeFlag = false;
  bool lockedFirst = false;
  bool canCancelFlag = false;
  int cancelCalls = 0;
  int singleCancelCalls = 0;

  @override
  bool get canCancelBleDownload => canCancelFlag;

  @override
  void cancelBleDownload() {
    singleCancelCalls++;
  }

  @override
  bool get deviceTakeMayBeOpen => unknownTakeFlag;

  @override
  bool get autoTransferActive => false;

  @override
  bool get bleBatchDownloadActive => batchActive || progress != null;

  @override
  bool get bleBatchDownloadCancelRequested => cancelRequested;

  @override
  BatchProgress? get batchProgress => progress;

  /// The device tab's one exactness scan per build. The production getter
  /// stats every candidate path; here membership in [localCopies] stands in
  /// for it, and [truncatedCopies] are the rows the exact async check must
  /// still offer for a download.
  @override
  List<OfflineFileEntry> get unexportedFiles => files
      .where(
        (file) =>
            !localCopies.contains(file.fileId) ||
            truncatedCopies.contains(file.fileId),
      )
      .toList();

  @override
  Future<bool> hasCompleteLocalExportCopy(int fileId) async =>
      localCopies.contains(fileId) && !truncatedCopies.contains(fileId);

  @override
  RecordingViewData recordingView(RecordingReference ref) {
    if (lockedFirst && ref.fileId == 101) {
      return RecordingViewData(
        reference: ref,
        title: 'Locked',
        text: '',
        audioLocked: true,
      );
    }
    return super.recordingView(ref);
  }

  @override
  Future<BatchDownloadOutcome> downloadFilesOverBle(Iterable<int> fileIds) {
    calls.add(fileIds.toList(growable: false));
    final gate = pendingOutcome;
    if (gate != null) {
      // Like the controller's synchronous reservation before its first await.
      batchActive = true;
      notifyListeners();
      return gate.future.whenComplete(() {
        // Mirror the controller's `finally`: the batch no longer owns the
        // link once the outcome is returned.
        batchActive = false;
        cancelRequested = false;
        notifyListeners();
      });
    }
    if (outcomes.isNotEmpty) {
      return Future.value(outcomes.removeAt(0));
    }
    return Future.value(_success(downloaded: calls.last.length));
  }

  @override
  void cancelBleBatchDownload() {
    cancelCalls++;
    cancelRequested = true;
    notifyListeners();
  }
}

BatchDownloadOutcome _success({required int downloaded, int skipped = 0}) =>
    BatchDownloadOutcome(
      downloaded: downloaded,
      skipped: skipped,
      failed: const [],
      remainingIds: const [],
      cancelled: false,
    );
