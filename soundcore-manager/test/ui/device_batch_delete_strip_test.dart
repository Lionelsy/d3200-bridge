// Device tab batch delete strip: two-phase progress, terminal feedback,
// snapshot retry, pinned layout and the BLE batch download SnackBar boundary.
//
// The controller publication contract (preparing / running / verifying /
// terminal) is exercised through a fake controller whose delete method
// publishes the same active snapshots the real controller does, while the tab
// owns the preparing and terminal views.

import 'dart:async';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

const _stripKey = ValueKey('device-delete-task-strip');
const _downloadStripKey = ValueKey('device-download-progress');
const _titleKey = ValueKey('batch-task-strip-title');
const _counterKey = ValueKey('batch-task-strip-counter');
const _barKey = ValueKey('batch-task-strip-bar');
const _retryKey = ValueKey('batch-task-strip-retry');
const _dismissKey = ValueKey('batch-task-strip-dismiss');
const _downloadStopKey = ValueKey('device-download-stop');
const _selectionToolbarKey = ValueKey('recording-selection-toolbar');
const _deviceListKey = ValueKey('device-recordings-refresh');

const _zhPartialHint = '已保留未确认项';
const _zhFailedTitle = '未能删除设备录音';
const _zhPartialTitle = '已删除 1 条，1 条尚未确认';
const _zhSucceededTwo = '已删除 2 条设备录音';
const _zhSucceededOne = '已删除 1 条设备录音';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Finder deviceRow(int id) => find.byKey(ValueKey('device-recording-row-$id'));
  Finder selectToggle() => find.byKey(const ValueKey('device-select-toggle'));

  Tooltip selectTooltip(WidgetTester tester) => tester.widget<Tooltip>(
    find.ancestor(of: selectToggle(), matching: find.byType(Tooltip)),
  );

  String? titleText(WidgetTester tester) =>
      tester.widget<Text>(find.byKey(_titleKey)).data;

  String? counterText(WidgetTester tester) =>
      tester.widget<Text>(find.byKey(_counterKey)).data;

  double? barValue(WidgetTester tester) =>
      tester.widget<LinearProgressIndicator>(find.byKey(_barKey)).value;

  Finder stripIcon(IconData icon) =>
      find.descendant(of: find.byKey(_stripKey), matching: find.byIcon(icon));

  Future<void> pumpFiles(
    WidgetTester tester,
    RecorderController controller, {
    Size size = const Size(900, 700),
    double scale = 1,
    Locale locale = const Locale('zh'),
    Brightness brightness = Brightness.light,
    bool disableAnimations = false,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    AppL10n.apply(locale);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
        child: MaterialApp(
          theme: brightness == Brightness.dark ? AppTheme.dark : AppTheme.light,
          locale: locale,
          supportedLocales: AppL10n.supportedLocales,
          localizationsDelegates: AppL10n.delegates,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale),
              disableAnimations: disableAnimations,
            ),
            child: child!,
          ),
          home: const Scaffold(body: FilesBody()),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openDeviceTab(
    WidgetTester tester,
    int count, {
    String? label,
  }) async {
    await tester.tap(find.text(label ?? '设备端 ($count)'));
    await tester.pumpAndSettle();
  }

  Future<void> openDeleteDialog(WidgetTester tester) async {
    await tester.tap(find.byTooltip('删除所选'));
    await tester.pumpAndSettle();
    expect(find.text('删除设备端录音？'), findsOneWidget);
  }

  Future<void> confirmDelete(WidgetTester tester, {String label = '删除'}) async {
    await tester.tap(find.text(label));
    await tester.pump();
  }

  /// Advances a phase switch (120 ms fade) without settling an indeterminate
  /// progress bar.
  Future<void> advancePhase(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 160));
    await tester.pump();
  }

  /// Lets the confirm dialog close and an immediately returning delete paint
  /// its terminal strip.
  Future<void> settleAfterConfirm(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pump();
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  }

  int fullyVisibleDeviceRows(WidgetTester tester) {
    final viewport = tester.getRect(find.byKey(_deviceListKey));
    final rows = find.byWidgetPredicate((widget) {
      final key = widget.key;
      return key is ValueKey<String> &&
          RegExp(r'^device-recording-row-\d+$').hasMatch(key.value);
    });
    var count = 0;
    for (final element in rows.evaluate()) {
      final rect = tester.getRect(
        find.byElementPredicate((candidate) => candidate == element),
      );
      if (rect.top >= viewport.top - 0.5 &&
          rect.bottom <= viewport.bottom + 0.5) {
        count++;
      }
    }
    return count;
  }

  OfflineFileEntry entry(int fileId) =>
      OfflineFileEntry(fileId: fileId, sizeBytes: 160);

  List<int> idsOf(List<OfflineFileEntry> files) => [
    for (final file in files) file.fileId,
  ];

  DeviceDeleteBatchOutcome succeededOutcome(List<int> fileIds) =>
      DeviceDeleteBatchOutcome(
        deleted: fileIds.length,
        failed: const <int>[],
        results: [
          for (final id in fileIds)
            DeviceDeleteOutcome(fileId: id, deleted: true),
        ],
      );

  DeviceDeleteBatchOutcome partialOutcome(int deletedId, int failedId) =>
      DeviceDeleteBatchOutcome(
        deleted: 1,
        failed: [failedId],
        results: [
          DeviceDeleteOutcome(fileId: deletedId, deleted: true),
          DeviceDeleteOutcome(
            fileId: failedId,
            deleted: false,
            failure: DeviceDeleteFailure.notConfirmed,
          ),
        ],
      );

  DeviceDeleteBatchOutcome failedOutcome(
    List<int> fileIds,
    DeviceDeleteFailure failure,
  ) => DeviceDeleteBatchOutcome(
    deleted: 0,
    failed: fileIds,
    results: [
      for (final id in fileIds)
        DeviceDeleteOutcome(fileId: id, deleted: false, failure: failure),
    ],
  );

  testWidgets('device batch walks preparing running verifying and succeeded', (
    tester,
  ) async {
    final first = entry(1700000000);
    final second = entry(1700000100);
    final preparing = Completer<void>();
    final firstItem = Completer<void>();
    final secondItem = Completer<void>();
    final verifying = Completer<void>();
    final c =
        _DeviceTaskController(
            onDelete: (controller, requested) async {
              // Preparing is the tab-owned view until the controller publishes
              // its first active snapshot.
              await preparing.future;
              controller.publishTask(
                const BatchTaskSnapshot(
                  kind: BatchTaskKind.deviceDelete,
                  phase: BatchTaskPhase.running,
                  index: 1,
                  total: 2,
                ),
              );
              await firstItem.future;
              controller.publishTask(
                const BatchTaskSnapshot(
                  kind: BatchTaskKind.deviceDelete,
                  phase: BatchTaskPhase.running,
                  index: 2,
                  total: 2,
                ),
              );
              await secondItem.future;
              controller.publishTask(
                const BatchTaskSnapshot(
                  kind: BatchTaskKind.deviceDelete,
                  phase: BatchTaskPhase.verifying,
                ),
              );
              await verifying.future;
              return succeededOutcome(requested);
            },
          )
          ..connected = true
          ..files = [first, second]
          ..selecting = true
          ..selectedFileIds.addAll(idsOf([first, second]));
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await openDeviceTab(tester, 2);

    await openDeleteDialog(tester);
    await confirmDelete(tester);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    // Preparing: tab-owned, indeterminate and never claiming a deletion.
    expect(find.byKey(_stripKey), findsOneWidget);
    expect(titleText(tester), '正在准备删除设备录音…');
    expect(find.byKey(_counterKey), findsNothing);
    expect(barValue(tester), isNull);
    expect(find.byKey(_retryKey), findsNothing);
    expect(find.byKey(_dismissKey), findsNothing);
    expect(find.byKey(_downloadStopKey), findsNothing);
    expect(find.textContaining('已删除'), findsNothing);
    expect(c.deleteCalls, [
      [first.fileId, second.fileId],
    ]);
    expect(find.byTooltip('删除中…'), findsOneWidget);

    // Running: index / total counts the item being processed; the in-flight
    // item never counts as already deleted.
    preparing.complete();
    await advancePhase(tester);
    expect(titleText(tester), '正在删除设备录音');
    expect(counterText(tester), '1 / 2');
    expect(barValue(tester), 0.0);
    expect(stripIcon(Icons.check_rounded), findsNothing);
    expect(stripIcon(Icons.warning_amber_rounded), findsNothing);
    expect(stripIcon(Icons.error_outline_rounded), findsNothing);
    expect(find.textContaining('已删除'), findsNothing);
    expect(find.byKey(_downloadStopKey), findsNothing);
    expect(find.byKey(_retryKey), findsNothing);
    expect(find.byKey(_dismissKey), findsNothing);
    expect(find.byTooltip('删除中…'), findsOneWidget);

    firstItem.complete();
    await advancePhase(tester);
    expect(titleText(tester), '正在删除设备录音');
    expect(counterText(tester), '2 / 2');
    expect(barValue(tester), 0.5);
    expect(find.textContaining('已删除'), findsNothing);

    // Verifying: an indeterminate pass over the fresh device inventory.
    secondItem.complete();
    await advancePhase(tester);
    expect(titleText(tester), '正在核对设备录音清单…');
    expect(find.byKey(_counterKey), findsNothing);
    expect(barValue(tester), isNull);
    expect(find.textContaining('已删除'), findsNothing);
    expect(find.byKey(_retryKey), findsNothing);
    expect(find.byKey(_dismissKey), findsNothing);

    // Succeeded: the check result dwells for four seconds, fades and then
    // dismisses itself.
    verifying.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 160));
    await tester.pump();
    expect(find.byKey(_stripKey), findsOneWidget);
    expect(titleText(tester), _zhSucceededTwo);
    expect(stripIcon(Icons.check_rounded), findsOneWidget);
    expect(find.byKey(_barKey), findsNothing);
    expect(find.byKey(_counterKey), findsNothing);
    expect(find.byKey(_retryKey), findsNothing);
    expect(find.byKey(_dismissKey), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    expect(c.selecting, isFalse);
    expect(c.selectedFileIds, isEmpty);
    expect(c.deleteCalls.single, [first.fileId, second.fileId]);
    expect(c.refreshAfterDeleteCalls, 1);

    await tester.pump(const Duration(milliseconds: 3839));
    expect(
      find.byKey(_stripKey),
      findsOneWidget,
      reason: 'the succeeded strip stays for the full four second dwell',
    );
    AnimatedOpacity opacity() => tester.widget<AnimatedOpacity>(
      find.descendant(
        of: find.byKey(_stripKey),
        matching: find.byType(AnimatedOpacity),
      ),
    );
    expect(opacity().opacity, 1.0);

    await tester.pump(const Duration(milliseconds: 1));
    expect(opacity().opacity, 0.0);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 60));
    expect(
      find.byKey(_stripKey),
      findsOneWidget,
      reason: 'the fade has not reported completion yet',
    );
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(
      find.byKey(_stripKey),
      findsNothing,
      reason: 'the succeeded strip auto dismisses after the fade',
    );
    expect(tester.takeException(), isNull);
    await unmount(tester);
  });

  testWidgets(
    'succeeded strip stays visible after all rows are gone and selection exited',
    (tester) async {
      final first = entry(1700000000);
      final second = entry(1700000100);
      final c =
          _DeviceTaskController(
              onDelete: (controller, requested) async {
                // The fresh inventory after a full delete is empty.
                controller.files = const <OfflineFileEntry>[];
                return succeededOutcome(requested);
              },
            )
            ..connected = true
            ..files = [first, second]
            ..selecting = true
            ..selectedFileIds.addAll(idsOf([first, second]));
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await openDeviceTab(tester, 2);

      await openDeleteDialog(tester);
      await confirmDelete(tester);
      await settleAfterConfirm(tester);

      expect(c.files, isEmpty);
      expect(c.selecting, isFalse);
      expect(c.selectedFileIds, isEmpty);
      expect(find.byKey(_stripKey), findsOneWidget);
      expect(titleText(tester), _zhSucceededTwo);
      expect(stripIcon(Icons.check_rounded), findsOneWidget);
      expect(find.byKey(_retryKey), findsNothing);
      expect(find.byKey(_selectionToolbarKey), findsNothing);
      expect(find.text('设备上暂无录音'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);

      // The strip is independent of the row list and of selection mode: it
      // sits above the now-empty list and survives well into its dwell window.
      final stripRect = tester.getRect(find.byKey(_stripKey));
      final listRect = tester.getRect(find.byKey(_deviceListKey));
      expect(stripRect.bottom, lessThanOrEqualTo(listRect.top + 0.5));
      await tester.pump(const Duration(milliseconds: 3000));
      expect(find.byKey(_stripKey), findsOneWidget);
      expect(titleText(tester), _zhSucceededTwo);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(_dismissKey));
      await tester.pump();
      expect(find.byKey(_stripKey), findsNothing);
      await unmount(tester);
    },
  );

  testWidgets(
    'tapping done during a device delete exits selection and keeps the task running',
    (tester) async {
      final first = entry(1700000000);
      final second = entry(1700000100);
      final gate = Completer<void>();
      final c =
          _DeviceTaskController(
              onDelete: (controller, requested) async {
                controller.publishTask(
                  const BatchTaskSnapshot(
                    kind: BatchTaskKind.deviceDelete,
                    phase: BatchTaskPhase.running,
                    index: 1,
                    total: 2,
                  ),
                );
                await gate.future;
                return succeededOutcome(requested);
              },
            )
            ..connected = true
            ..files = [first, second]
            ..selecting = true
            ..selectedFileIds.addAll(idsOf([first, second]));
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await openDeviceTab(tester, 2);

      await openDeleteDialog(tester);
      await confirmDelete(tester);
      await settleAfterConfirm(tester);
      expect(find.byKey(_stripKey), findsOneWidget);
      expect(titleText(tester), '正在删除设备录音');
      expect(counterText(tester), '1 / 2');
      expect(c.selecting, isTrue);
      expect(find.byKey(_selectionToolbarKey), findsOneWidget);

      // Leaving selection mode must not cancel or hide the running task.
      await tester.tap(selectToggle());
      await tester.pump();
      expect(c.selecting, isFalse);
      expect(c.selectedFileIds, isEmpty);
      expect(find.byKey(_selectionToolbarKey), findsNothing);
      expect(find.text('选择'), findsOneWidget);
      expect(find.byKey(_stripKey), findsOneWidget);
      expect(titleText(tester), '正在删除设备录音');
      expect(counterText(tester), '1 / 2');
      expect(find.byKey(_downloadStopKey), findsNothing);
      expect(c.deleteCalls, hasLength(1));
      expect(c.cancelBleCalls, 0);

      gate.complete();
      await advancePhase(tester);
      expect(find.byKey(_stripKey), findsOneWidget);
      expect(titleText(tester), _zhSucceededTwo);
      expect(c.selecting, isFalse);
      expect(c.selectedFileIds, isEmpty);
      expect(find.byKey(_selectionToolbarKey), findsNothing);
      expect(find.byKey(_retryKey), findsNothing);
      expect(find.byType(SnackBar), findsNothing);

      await tester.tap(find.byKey(_dismissKey));
      await tester.pump();
      expect(find.byKey(_stripKey), findsNothing);
      expect(tester.takeException(), isNull);
      await unmount(tester);
    },
  );

  testWidgets(
    'device partial failure offers retry of the snapshot only and folds selection',
    (tester) async {
      final first = entry(1700000000);
      final second = entry(1700000100);
      final late = entry(1700000200);
      final c =
          _DeviceTaskController(
              onDelete: (controller, requested) async {
                if (controller.deleteCalls.length == 1) {
                  return partialOutcome(first.fileId, second.fileId);
                }
                return succeededOutcome(requested);
              },
            )
            ..connected = true
            ..files = [first, second, late]
            ..selecting = true
            ..selectedFileIds.addAll(idsOf([first, second]));
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await openDeviceTab(tester, 3);

      await openDeleteDialog(tester);
      await confirmDelete(tester);
      await settleAfterConfirm(tester);

      expect(c.deleteCalls, [
        [first.fileId, second.fileId],
      ]);
      expect(c.refreshAfterDeleteCalls, 1);
      expect(find.byKey(_stripKey), findsOneWidget);
      expect(titleText(tester), _zhPartialTitle);
      expect(find.text(_zhPartialHint), findsOneWidget);
      expect(stripIcon(Icons.warning_amber_rounded), findsOneWidget);
      expect(find.byKey(_barKey), findsNothing);
      expect(find.byKey(_dismissKey), findsOneWidget);
      expect(find.byKey(_downloadStopKey), findsNothing);
      final retry = find.byKey(_retryKey);
      expect(retry, findsOneWidget);
      expect(
        find.descendant(of: retry, matching: find.text('重试未确认项')),
        findsOneWidget,
      );
      expect(find.byType(SnackBar), findsNothing);
      // The controller folds confirmed ids out of the selection, so only the
      // unconfirmed row stays selected.
      expect(c.selectedFileIds, {second.fileId});
      expect(c.selecting, isTrue);
      expect(find.byKey(_selectionToolbarKey), findsOneWidget);
      expect(find.text('已选 1 项'), findsOneWidget);
      expect(deviceRow(second.fileId), findsOneWidget);

      // A row checked after the failure must never join the retry snapshot.
      await tester.tap(deviceRow(late.fileId));
      await tester.pump();
      expect(c.selectedFileIds, {second.fileId, late.fileId});
      expect(find.text('已选 2 项'), findsOneWidget);

      await tester.tap(retry);
      await advancePhase(tester);
      expect(c.deleteCalls, hasLength(2));
      expect(c.deleteCalls[1], [
        second.fileId,
      ], reason: 'retry only submits the unconfirmed snapshot');
      expect(c.refreshAfterDeleteCalls, 2);
      expect(find.byKey(_stripKey), findsOneWidget);
      expect(titleText(tester), _zhSucceededOne);
      expect(stripIcon(Icons.check_rounded), findsOneWidget);
      expect(find.byKey(_retryKey), findsNothing);
      expect(find.byKey(_dismissKey), findsOneWidget);
      // The late selection survives the retry untouched.
      expect(c.selectedFileIds, {late.fileId});
      expect(c.selecting, isTrue);
      expect(find.text('已选 1 项'), findsOneWidget);
      expect(deviceRow(late.fileId), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);

      await tester.tap(find.byKey(_dismissKey));
      await tester.pump();
      expect(find.byKey(_stripKey), findsNothing);
      expect(tester.takeException(), isNull);
      await unmount(tester);
    },
  );

  testWidgets(
    'device failure explains the reason and hides retry when disconnected or rows are gone',
    (tester) async {
      // Every dominant failure reason maps to its own explanation.
      const hints = <DeviceDeleteFailure, String>{
        DeviceDeleteFailure.notConnected: '设备未连接或连接已中断，删除结果未知',
        DeviceDeleteFailure.disconnected: '设备未连接或连接已中断，删除结果未知',
        DeviceDeleteFailure.locked: '有录音仍在保存或状态未明，请稍后再试',
        DeviceDeleteFailure.notConfirmed: '设备未确认删除，录音仍保留在设备上',
        DeviceDeleteFailure.ackRejected: '设备未确认删除，录音仍保留在设备上',
        DeviceDeleteFailure.busy: '设备忙，未删除任何录音，请稍后重试',
      };
      for (final reason in hints.entries) {
        final file = entry(1700000000);
        final c =
            _DeviceTaskController(
                onDelete: (controller, requested) async =>
                    failedOutcome(requested, reason.key),
              )
              ..connected = true
              ..files = [file]
              ..selecting = true
              ..selectedFileIds.add(file.fileId);
        addTearDown(c.dispose);
        await pumpFiles(tester, c);
        await openDeviceTab(tester, 1);
        await openDeleteDialog(tester);
        await confirmDelete(tester);
        await settleAfterConfirm(tester);

        expect(find.byKey(_stripKey), findsOneWidget, reason: '${reason.key}');
        expect(titleText(tester), _zhFailedTitle);
        expect(
          tester.widget<Text>(find.byKey(_titleKey)).style!.color,
          AppThemeColors.light.dangerText,
        );
        expect(stripIcon(Icons.error_outline_rounded), findsOneWidget);
        expect(find.byKey(_barKey), findsNothing);
        expect(find.text(reason.value), findsOneWidget);
        expect(find.byKey(_retryKey), findsOneWidget);
        expect(
          find.descendant(of: find.byKey(_retryKey), matching: find.text('重试')),
          findsOneWidget,
        );
        expect(find.byKey(_dismissKey), findsOneWidget);
        expect(find.byType(SnackBar), findsNothing);
        expect(c.refreshAfterDeleteCalls, 0, reason: 'nothing was deleted');
        expect(tester.takeException(), isNull);
        await unmount(tester);
      }

      // Retry depends on live state: a dropped link or vanished rows hide it
      // for both partial and failed terminals while the explanation remains.
      Future<void> expectRetryHides({required bool partial}) async {
        final first = entry(1700000000);
        final second = entry(1700000100);
        final c =
            _DeviceTaskController(
                onDelete: (controller, requested) async => partial
                    ? partialOutcome(first.fileId, second.fileId)
                    : failedOutcome(requested, DeviceDeleteFailure.locked),
              )
              ..connected = true
              ..files = [first, second]
              ..selecting = true
              ..selectedFileIds.addAll(idsOf([first, second]));
        addTearDown(c.dispose);
        await pumpFiles(tester, c);
        await openDeviceTab(tester, 2);
        await openDeleteDialog(tester);
        await confirmDelete(tester);
        await settleAfterConfirm(tester);

        final title = partial ? _zhPartialTitle : _zhFailedTitle;
        final hint = partial ? _zhPartialHint : '有录音仍在保存或状态未明，请稍后再试';
        expect(find.byKey(_stripKey), findsOneWidget);
        expect(titleText(tester), title);
        expect(find.text(hint), findsOneWidget);
        expect(find.byKey(_retryKey), findsOneWidget);

        c.connected = false;
        c.notifyListeners();
        await tester.pump();
        expect(find.byKey(_stripKey), findsOneWidget);
        expect(titleText(tester), title);
        expect(find.text(hint), findsOneWidget);
        expect(
          find.byKey(_retryKey),
          findsNothing,
          reason: 'a dropped link cannot retry a device delete',
        );

        c.connected = true;
        c.notifyListeners();
        await tester.pump();
        expect(
          find.byKey(_retryKey),
          findsOneWidget,
          reason: 'reconnecting re-enables retry while the rows remain',
        );

        c.files = const <OfflineFileEntry>[];
        c.notifyListeners();
        await tester.pump();
        expect(find.byKey(_stripKey), findsOneWidget);
        expect(titleText(tester), title);
        expect(find.text(hint), findsOneWidget);
        expect(
          find.byKey(_retryKey),
          findsNothing,
          reason: 'retry is hidden once the failed rows are gone',
        );
        expect(find.byKey(_dismissKey), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.tap(find.byKey(_dismissKey));
        await tester.pump();
        expect(find.byKey(_stripKey), findsNothing);
        await unmount(tester);
      }

      await expectRetryHides(partial: true);
      await expectRetryHides(partial: false);
    },
  );

  testWidgets(
    'device strip stays pinned and one row remains visible at 720x560 and 480x400',
    (tester) async {
      final files = [for (var i = 0; i < 8; i++) entry(1700000000 + i * 100)];

      Future<void> checkRowVisibleCase({
        required Size size,
        required double scale,
        required Brightness brightness,
        required bool partial,
      }) async {
        final c =
            _DeviceTaskController(
                onDelete: (controller, requested) async =>
                    partialOutcome(requested.first, requested[1]),
              )
              ..connected = true
              ..files = files
              ..selecting = true
              ..selectedFileIds.addAll(idsOf([files[0], files[1]]));
        addTearDown(c.dispose);
        if (!partial) {
          c.publishTask(
            const BatchTaskSnapshot(
              kind: BatchTaskKind.deviceDelete,
              phase: BatchTaskPhase.running,
              index: 1,
              total: 8,
            ),
          );
        }
        await pumpFiles(
          tester,
          c,
          size: size,
          scale: scale,
          brightness: brightness,
        );
        await openDeviceTab(tester, 8);
        if (partial) {
          await openDeleteDialog(tester);
          await confirmDelete(tester);
          await settleAfterConfirm(tester);
          expect(find.text(_zhPartialTitle), findsOneWidget);
        }

        final label =
            '${size.width.toInt()}x${size.height.toInt()} ${scale}x '
            '${brightness.name} partial=$partial';
        expect(tester.takeException(), isNull, reason: '$label: no overflow');
        final viewport = tester.getRect(find.byType(TabBarView));
        final strip = find.byKey(_stripKey);
        expect(strip, findsOneWidget, reason: label);
        final stripRect = tester.getRect(strip);
        expect(
          stripRect.top,
          greaterThanOrEqualTo(viewport.top - 0.5),
          reason: '$label: strip top inside the tab',
        );
        expect(
          stripRect.bottom,
          lessThanOrEqualTo(viewport.bottom + 0.5),
          reason: '$label: strip bottom inside the tab',
        );
        expect(
          strip.hitTestable(),
          findsOneWidget,
          reason: '$label: the strip is visible',
        );
        final list = find.byKey(_deviceListKey);
        expect(list, findsOneWidget, reason: label);
        final listRect = tester.getRect(list);
        expect(
          stripRect.bottom,
          lessThanOrEqualTo(listRect.top + 0.5),
          reason: '$label: the strip sits above the list',
        );
        expect(
          fullyVisibleDeviceRows(tester),
          greaterThanOrEqualTo(1),
          reason: '$label: at least one full device row stays visible',
        );

        // Scrolling the list leaves the pinned strip in place.
        final scrollable = tester.state<ScrollableState>(
          find.descendant(of: list, matching: find.byType(Scrollable)).first,
        );
        final before = scrollable.position.pixels;
        scrollable.position.jumpTo(before + 40);
        await tester.pump();
        expect(scrollable.position.pixels, greaterThan(before), reason: label);
        expect(
          tester.getRect(strip),
          stripRect,
          reason: '$label: the strip does not scroll with the list',
        );
        expect(
          tester.getRect(strip).bottom,
          lessThanOrEqualTo(tester.getRect(list).top + 0.5),
          reason: '$label: the strip stays above the scrolled list',
        );
        expect(tester.takeException(), isNull, reason: label);

        await unmount(tester);
      }

      // Window sizes and scales named by the layout contract: 720x560 keeps a
      // row at 1.0 and 1.3, and at 2.0 for a one-line zh strip; 480x400 keeps
      // a row at 1.0 for short zh strips, including a partial result.
      await checkRowVisibleCase(
        size: const Size(720, 560),
        scale: 1.0,
        brightness: Brightness.light,
        partial: false,
      );
      await checkRowVisibleCase(
        size: const Size(720, 560),
        scale: 1.3,
        brightness: Brightness.dark,
        partial: false,
      );
      await checkRowVisibleCase(
        size: const Size(720, 560),
        scale: 2.0,
        brightness: Brightness.light,
        partial: false,
      );
      await checkRowVisibleCase(
        size: const Size(480, 400),
        scale: 1.0,
        brightness: Brightness.light,
        partial: false,
      );
      await checkRowVisibleCase(
        size: const Size(480, 400),
        scale: 1.0,
        brightness: Brightness.dark,
        partial: true,
      );

      // At 480x400 / 2.0x the English partial and failed strips still fit the
      // tab viewport: the slot shrink-wraps without clamping and the header
      // keeps a small slice. The narrower 320x400 case after this loop makes
      // the strip taller than the viewport and exercises the clamp.
      final en = lookupAppLocalizations(const Locale('en'));
      for (final partial in const [false, true]) {
        for (final brightness in Brightness.values) {
          final enFiles = files.take(3).toList();
          final c =
              _DeviceTaskController(
                  onDelete: (controller, requested) async => partial
                      ? DeviceDeleteBatchOutcome(
                          deleted: 1,
                          failed: [requested[1]],
                          results: [
                            DeviceDeleteOutcome(
                              fileId: requested[0],
                              deleted: true,
                            ),
                            DeviceDeleteOutcome(
                              fileId: requested[1],
                              deleted: false,
                              failure: DeviceDeleteFailure.notConfirmed,
                            ),
                          ],
                        )
                      : failedOutcome(requested, DeviceDeleteFailure.locked),
                )
                ..connected = true
                ..files = enFiles
                ..selecting = true
                ..selectedFileIds.addAll(idsOf([enFiles[0], enFiles[1]]));
          addTearDown(c.dispose);
          await pumpFiles(
            tester,
            c,
            size: const Size(480, 400),
            scale: 2.0,
            locale: const Locale('en'),
            brightness: brightness,
          );
          await openDeviceTab(tester, 3, label: 'On device (3)');
          await tester.ensureVisible(find.byTooltip('Delete selected'));
          await tester.pump();
          await tester.tap(find.byTooltip('Delete selected'));
          await tester.pumpAndSettle();
          expect(find.text('Delete device recordings?'), findsOneWidget);
          await confirmDelete(tester, label: 'Delete');
          await settleAfterConfirm(tester);

          final label = '480x400 2.0 en partial=$partial ${brightness.name}';
          expect(tester.takeException(), isNull, reason: '$label: no overflow');
          final strip = find.byKey(_stripKey);
          expect(strip, findsOneWidget, reason: label);
          expect(
            titleText(tester),
            partial
                ? en.batchTaskDeviceDeletePartial(1, 1)
                : en.batchTaskDeviceDeleteFailed,
            reason: label,
          );
          expect(
            find.text(
              partial
                  ? en.batchTaskDeviceDeletePartialHint
                  : en.batchTaskDeviceDeleteFailedLocked,
            ),
            findsOneWidget,
            reason: label,
          );
          expect(
            find.descendant(
              of: find.byKey(_retryKey),
              matching: find.text(
                partial ? en.libraryRetryUnconfirmed : en.libraryRetry,
              ),
            ),
            findsOneWidget,
            reason: '$label: retry stays in the tree',
          );
          expect(find.byKey(_dismissKey), findsOneWidget, reason: label);
          expect(find.byType(SnackBar), findsNothing, reason: label);

          final viewport = tester.getRect(find.byType(TabBarView));
          expect(
            viewport.bottom,
            lessThanOrEqualTo(400.5),
            reason: '$label: the tab stays inside the window',
          );
          final slot = find.ancestor(
            of: strip,
            matching: find.byType(SingleChildScrollView),
          );
          expect(slot, findsOneWidget, reason: label);
          final slotRect = tester.getRect(slot);
          expect(
            slotRect.top,
            greaterThanOrEqualTo(viewport.top - 0.5),
            reason: '$label: clamped slot starts inside the viewport',
          );
          expect(
            slotRect.bottom,
            lessThanOrEqualTo(viewport.bottom + 0.5),
            reason: '$label: clamped slot ends inside the viewport',
          );
          final stripRect = tester.getRect(strip);
          expect(
            stripRect.top,
            greaterThanOrEqualTo(viewport.top - 0.5),
            reason: '$label: the strip starts inside the viewport',
          );
          final titleRect = tester.getRect(find.byKey(_titleKey));
          expect(
            titleRect.top,
            greaterThanOrEqualTo(viewport.top - 0.5),
            reason: '$label: the title starts inside the viewport',
          );
          expect(
            titleRect.bottom,
            lessThanOrEqualTo(viewport.bottom + 0.5),
            reason: '$label: the title stays visible',
          );
          // The strip fits the viewport at this size, so the slot shrink-wraps
          // around it without clamping or scrolling.
          expect(
            stripRect.height,
            lessThanOrEqualTo(slotRect.height + 0.5),
            reason: '$label: the strip fits without clamping',
          );
          final slotScrollable = tester.state<ScrollableState>(
            find.descendant(of: slot, matching: find.byType(Scrollable)),
          );
          expect(
            slotScrollable.position.maxScrollExtent,
            lessThanOrEqualTo(0.5),
            reason: '$label: an unclamped slot does not scroll',
          );
          expect(tester.takeException(), isNull, reason: '$label: no overflow');
          await unmount(tester);
        }
      }
    },
  );

  testWidgets(
    'device strip clamps to the viewport at 320x400 2.0 and scrolls inside its slot',
    (tester) async {
      final en = lookupAppLocalizations(const Locale('en'));
      final files = [for (var i = 0; i < 3; i++) entry(1700000000 + i * 100)];
      for (final partial in const [false, true]) {
        for (final brightness in Brightness.values) {
          final c =
              _DeviceTaskController(
                  onDelete: (controller, requested) async => partial
                      ? partialOutcome(requested[0], requested[1])
                      : failedOutcome(requested, DeviceDeleteFailure.locked),
                )
                ..connected = true
                ..files = files
                ..selecting = true
                ..selectedFileIds.addAll(idsOf([files[0], files[1]]));
          addTearDown(c.dispose);
          await pumpFiles(
            tester,
            c,
            size: const Size(320, 400),
            scale: 2.0,
            locale: const Locale('en'),
            brightness: brightness,
          );
          await openDeviceTab(tester, 3, label: 'On device (3)');
          await tester.ensureVisible(find.byTooltip('Delete selected'));
          await tester.pump();
          await tester.tap(find.byTooltip('Delete selected'));
          await tester.pumpAndSettle();
          expect(find.text('Delete device recordings?'), findsOneWidget);
          await confirmDelete(tester, label: 'Delete');
          await settleAfterConfirm(tester);

          final label = '320x400 2.0 en partial=$partial ${brightness.name}';
          expect(tester.takeException(), isNull, reason: '$label: no overflow');
          final strip = find.byKey(_stripKey);
          expect(strip, findsOneWidget, reason: label);
          expect(
            titleText(tester),
            partial
                ? en.batchTaskDeviceDeletePartial(1, 1)
                : en.batchTaskDeviceDeleteFailed,
            reason: label,
          );
          expect(
            find.text(
              partial
                  ? en.batchTaskDeviceDeletePartialHint
                  : en.batchTaskDeviceDeleteFailedLocked,
            ),
            findsOneWidget,
            reason: label,
          );
          expect(
            find.descendant(
              of: find.byKey(_retryKey),
              matching: find.text(
                partial ? en.libraryRetryUnconfirmed : en.libraryRetry,
              ),
            ),
            findsOneWidget,
            reason: '$label: retry stays in the tree',
          );
          expect(find.byKey(_dismissKey), findsOneWidget, reason: label);
          expect(find.byType(SnackBar), findsNothing, reason: label);

          final viewport = tester.getRect(find.byType(TabBarView));
          expect(
            viewport.bottom,
            lessThanOrEqualTo(400.5),
            reason: '$label: the tab stays inside the window',
          );
          final slot = find.ancestor(
            of: strip,
            matching: find.byType(SingleChildScrollView),
          );
          expect(slot, findsOneWidget, reason: label);
          final slotRect = tester.getRect(slot);
          expect(
            slotRect.top,
            greaterThanOrEqualTo(viewport.top - 0.5),
            reason: '$label: clamped slot starts inside the viewport',
          );
          expect(
            slotRect.bottom,
            lessThanOrEqualTo(viewport.bottom + 0.5),
            reason: '$label: clamped slot ends inside the viewport',
          );
          // The 2.0x English terminal strip is taller than the narrow tab
          // viewport: the slot clamps to the tab height and the strip scrolls
          // inside it instead of overflowing the column.
          final stripRect = tester.getRect(strip);
          expect(
            stripRect.height,
            greaterThan(slotRect.height + 0.5),
            reason: '$label: the strip is taller than the clamped slot',
          );
          expect(
            slotRect.height + 2 * AppSpacing.xs,
            closeTo(viewport.height, 0.5),
            reason: '$label: the clamped slot block fills the viewport',
          );
          final slotScrollable = tester.state<ScrollableState>(
            find.descendant(of: slot, matching: find.byType(Scrollable)),
          );
          expect(
            slotScrollable.position.maxScrollExtent,
            greaterThan(0),
            reason: '$label: the clipped strip scrolls inside its slot',
          );
          final titleRect = tester.getRect(find.byKey(_titleKey));
          expect(
            titleRect.top,
            greaterThanOrEqualTo(viewport.top - 0.5),
            reason: '$label: the title starts inside the viewport',
          );
          expect(
            titleRect.bottom,
            lessThanOrEqualTo(viewport.bottom + 0.5),
            reason: '$label: the title stays visible',
          );
          // The clamped strip owns the whole tab viewport, so the header and
          // the list get no height at all.
          expect(
            tester
                .getSize(find.byKey(const ValueKey('device-header-scroll')))
                .height,
            closeTo(0, 0.01),
            reason: '$label: the header gets no height under the strip',
          );
          expect(
            tester.getRect(find.byKey(_deviceListKey)).height,
            closeTo(0, 0.01),
            reason: '$label: the list gets no height under the strip',
          );
          expect(tester.takeException(), isNull, reason: '$label: no overflow');
          await unmount(tester);
        }
      }
    },
  );

  testWidgets('a throwing controller clears the strip and retry snapshot', (
    tester,
  ) async {
    final first = entry(1700000000);
    final second = entry(1700000100);
    final c =
        _DeviceTaskController(
            onDelete: (controller, requested) async {
              switch (controller.deleteCalls.length) {
                case 1:
                  return partialOutcome(first.fileId, second.fileId);
                case 2:
                  throw StateError('device batch delete failed');
                default:
                  return succeededOutcome(requested);
              }
            },
          )
          ..connected = true
          ..files = [first, second]
          ..selecting = true
          ..selectedFileIds.addAll(idsOf([first, second]));
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await openDeviceTab(tester, 2);

    await openDeleteDialog(tester);
    await confirmDelete(tester);
    await settleAfterConfirm(tester);
    expect(find.byKey(_stripKey), findsOneWidget);
    expect(find.byKey(_retryKey), findsOneWidget);
    expect(c.selectedFileIds, {second.fileId});

    // Retry throws: the run must be caught, the strip and its retry snapshot
    // cleared, and the selection left alone.
    await tester.tap(find.byKey(_retryKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 160));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(c.deleteCalls, hasLength(2));
    expect(c.deleteCalls[1], [second.fileId]);
    expect(find.byKey(_stripKey), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    expect(c.selecting, isTrue);
    expect(c.selectedFileIds, {second.fileId});
    expect(find.byTooltip('删除所选'), findsOneWidget);

    // The tab is not stuck: a fresh delete starts again and shows its strip.
    await openDeleteDialog(tester);
    await confirmDelete(tester);
    await settleAfterConfirm(tester);
    expect(c.deleteCalls, hasLength(3));
    expect(find.byKey(_stripKey), findsOneWidget);
    expect(titleText(tester), _zhSucceededOne);
    expect(c.selecting, isFalse);
    expect(tester.takeException(), isNull);
    await unmount(tester);
  });

  testWidgets(
    'task continues tooltip appears on the selecting capsule while a device task runs',
    (tester) async {
      final first = entry(1700000000);
      final second = entry(1700000100);
      final gate = Completer<void>();
      final c =
          _DeviceTaskController(
              onDelete: (controller, requested) async {
                controller.publishTask(
                  const BatchTaskSnapshot(
                    kind: BatchTaskKind.deviceDelete,
                    phase: BatchTaskPhase.running,
                    index: 1,
                    total: 2,
                  ),
                );
                await gate.future;
                return succeededOutcome(requested);
              },
            )
            ..connected = true
            ..files = [first, second]
            ..selecting = true
            ..selectedFileIds.addAll(idsOf([first, second]));
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await openDeviceTab(tester, 2);

      // Selecting without a running task: plain exit-selection tooltip.
      expect(selectTooltip(tester).message, '退出选择');
      expect(find.byKey(const ValueKey('select-capsule-pill')), findsOneWidget);

      // A task owned by the other tab (local delete) does not count here.
      c.publishTask(
        const BatchTaskSnapshot(
          kind: BatchTaskKind.localDelete,
          phase: BatchTaskPhase.running,
          index: 1,
          total: 2,
        ),
      );
      await tester.pump();
      expect(find.byKey(_stripKey), findsNothing);
      expect(selectTooltip(tester).message, '退出选择');
      c.publishTask(null);
      await tester.pump();

      await openDeleteDialog(tester);
      await confirmDelete(tester);
      await settleAfterConfirm(tester);
      expect(titleText(tester), '正在删除设备录音');
      expect(selectTooltip(tester).message, '退出选择，任务将继续');
      expect(find.byKey(const ValueKey('select-capsule-pill')), findsOneWidget);
      expect(find.byTooltip('退出选择，任务将继续'), findsOneWidget);

      // Leaving selection keeps the task running and restores the idle
      // tooltip.
      await tester.tap(selectToggle());
      await tester.pump();
      expect(c.selecting, isFalse);
      expect(selectTooltip(tester).message, '选择');
      expect(find.byKey(const ValueKey('select-capsule-pill')), findsNothing);
      expect(
        find.byKey(const ValueKey('select-capsule-focus-ring')),
        findsOneWidget,
      );
      expect(find.byKey(_stripKey), findsOneWidget);
      expect(titleText(tester), '正在删除设备录音');
      expect(counterText(tester), '1 / 2');

      gate.complete();
      await advancePhase(tester);
      expect(titleText(tester), _zhSucceededTwo);
      expect(selectTooltip(tester).message, '选择');
      expect(find.byKey(_stripKey), findsOneWidget);
      expect(tester.takeException(), isNull);
      await unmount(tester);
    },
  );

  testWidgets(
    'batch download keeps its terminal SnackBar while the strip shows progress',
    (tester) async {
      final first = entry(1700000000);
      final second = entry(1700000100);
      final gate = Completer<void>();
      final c =
          _DeviceTaskController(
              onDelete: (controller, requested) async =>
                  succeededOutcome(requested),
            )
            ..connected = true
            ..files = [first, second]
            ..selecting = true
            ..selectedFileIds.addAll(idsOf([first, second]))
            ..bleDownloadGate = gate
            ..bleOutcome = BatchDownloadOutcome(
              downloaded: 2,
              skipped: 0,
              failed: const [],
              remainingIds: const [],
              cancelled: false,
            );
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await openDeviceTab(tester, 2);

      await tester.tap(find.byKey(const ValueKey('device-download-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('通过蓝牙逐个下载…'));
      await tester.pumpAndSettle();
      expect(find.text('通过蓝牙逐个下载'), findsOneWidget);

      await tester.tap(find.text('开始下载'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();

      expect(c.bleDownloadCalls, [
        [first.fileId, second.fileId],
      ]);
      expect(find.byKey(_stripKey), findsNothing);
      expect(find.byKey(_downloadStripKey), findsOneWidget);
      expect(titleText(tester), '正在下载… First');
      expect(counterText(tester), '1 / 2');
      expect(barValue(tester), 0.5);
      expect(find.byKey(_downloadStopKey), findsOneWidget);
      expect(find.byKey(_retryKey), findsNothing);
      expect(find.byKey(_dismissKey), findsNothing);
      expect(
        find.byType(SnackBar),
        findsNothing,
        reason: 'an active batch download reports progress only in the strip',
      );

      // The stop button is wired to the controller's batch cancel.
      await tester.tap(find.byKey(_downloadStopKey));
      await tester.pump();
      expect(c.cancelBleCalls, 1);
      expect(c.bleCancelRequested, isTrue);
      await tester.pump(const Duration(milliseconds: 160));
      await tester.pump();
      expect(titleText(tester), '正在停止…（当前项完成后停止）');
      expect(
        tester.widget<TextButton>(find.byKey(_downloadStopKey)).onPressed,
        isNull,
        reason: 'a stop already requested cannot be requested again',
      );

      gate.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(find.byKey(_downloadStripKey), findsNothing);
      expect(find.byKey(_stripKey), findsNothing);
      final snackBar = find.byType(SnackBar);
      expect(snackBar, findsOneWidget);
      expect(
        find.descendant(of: snackBar, matching: find.text('已下载 2 个')),
        findsOneWidget,
      );
      expect(c.selecting, isFalse);
      expect(find.byKey(_selectionToolbarKey), findsNothing);
      expect(tester.takeException(), isNull);
      await unmount(tester);
    },
  );

  testWidgets(
    'starting a BLE batch download clears a visible terminal delete strip for good',
    (tester) async {
      final first = entry(1700000000);
      final second = entry(1700000100);
      final gate = Completer<void>();
      final c =
          _DeviceTaskController(
              onDelete: (controller, requested) async =>
                  partialOutcome(first.fileId, second.fileId),
            )
            ..connected = true
            ..files = [first, second]
            ..selecting = true
            ..selectedFileIds.addAll(idsOf([first, second]))
            ..bleDownloadGate = gate
            ..bleOutcome = const BatchDownloadOutcome(
              downloaded: 1,
              skipped: 0,
              failed: [],
              remainingIds: [],
              cancelled: false,
            );
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await openDeviceTab(tester, 2);

      // A partial failure leaves its strip and retry on screen.
      await openDeleteDialog(tester);
      await confirmDelete(tester);
      await settleAfterConfirm(tester);
      expect(find.byKey(_stripKey), findsOneWidget);
      expect(titleText(tester), _zhPartialTitle);
      expect(find.byKey(_retryKey), findsOneWidget);

      // A batch download starts while that failure strip is still visible.
      await tester.tap(find.byKey(const ValueKey('device-download-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('通过蓝牙逐个下载…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('开始下载'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();

      expect(c.bleDownloadCalls, [
        [second.fileId],
      ]);
      expect(find.byKey(_downloadStripKey), findsOneWidget);
      expect(find.byKey(_stripKey), findsNothing);
      expect(find.byKey(_retryKey), findsNothing);
      expect(find.text(_zhPartialTitle), findsNothing);

      // Once the download settles the stale delete strip and its retry must
      // not return beside the download result.
      gate.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(find.byKey(_downloadStripKey), findsNothing);
      expect(find.byKey(_stripKey), findsNothing);
      expect(find.byKey(_retryKey), findsNothing);
      expect(find.text(_zhPartialTitle), findsNothing);
      expect(find.text(_zhPartialHint), findsNothing);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(tester.takeException(), isNull);
      await unmount(tester);
    },
  );

  testWidgets(
    'device terminal strip survives leaving selection and its retry still uses the snapshot',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final first = entry(1700000000);
      final second = entry(1700000100);
      final third = entry(1700000200);
      var attempt = 0;
      final c =
          _DeviceTaskController(
              onDelete: (controller, requested) async {
                attempt++;
                final outcome = attempt == 1
                    ? partialOutcome(first.fileId, second.fileId)
                    : succeededOutcome(requested);
                controller.files = controller.files
                    .where(
                      (file) => !outcome.results.any(
                        (result) =>
                            result.fileId == file.fileId && result.deleted,
                      ),
                    )
                    .toList();
                return outcome;
              },
            )
            ..connected = true
            ..files = [first, second, third]
            ..selecting = true
            ..selectedFileIds.addAll(idsOf([first, second]));
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await openDeviceTab(tester, 3);

      await openDeleteDialog(tester);
      await confirmDelete(tester);
      await settleAfterConfirm(tester);
      expect(find.byKey(_stripKey), findsOneWidget);
      expect(titleText(tester), _zhPartialTitle);
      expect(find.byKey(_retryKey), findsOneWidget);
      expect(find.byKey(_selectionToolbarKey), findsOneWidget);
      expect(c.selectedFileIds, {second.fileId});

      // Both ways out of selection close the toolbar only: the result, its
      // retry and its close button stay above the list.
      final toolbarCancel = find.descendant(
        of: find.byKey(_selectionToolbarKey),
        matching: find.byTooltip(l.libraryCancelSelection),
      );
      expect(toolbarCancel, findsOneWidget);
      await tester.tap(toolbarCancel);
      await tester.pump();
      expect(c.selecting, isFalse);
      expect(c.selectedFileIds, isEmpty);
      expect(find.byKey(_selectionToolbarKey), findsNothing);
      expect(find.byKey(_stripKey), findsOneWidget);
      expect(titleText(tester), _zhPartialTitle);
      expect(find.byKey(_retryKey), findsOneWidget);
      expect(find.byKey(_dismissKey), findsOneWidget);
      expect(selectTooltip(tester).message, l.librarySelect);

      // Re-entering selection, checking another row and leaving through the
      // capsule changes nothing for the retry either.
      await tester.tap(selectToggle());
      await tester.pump();
      await tester.tap(deviceRow(third.fileId));
      await tester.pump();
      expect(c.selectedFileIds, {third.fileId});
      await tester.tap(selectToggle());
      await tester.pump();
      expect(c.selecting, isFalse);
      expect(c.selectedFileIds, isEmpty);
      expect(find.byKey(_selectionToolbarKey), findsNothing);
      expect(find.byKey(_stripKey), findsOneWidget);
      expect(titleText(tester), _zhPartialTitle);
      expect(find.byKey(_retryKey), findsOneWidget);

      // Only the failed row goes.
      await tester.tap(find.byKey(_retryKey));
      await settleAfterConfirm(tester);

      expect(c.deleteCalls, hasLength(2));
      expect(c.deleteCalls[1], [second.fileId]);
      expect(idsOf(c.files), [third.fileId]);
      expect(find.byKey(_stripKey), findsOneWidget);
      expect(titleText(tester), _zhSucceededOne);
      expect(find.byKey(_retryKey), findsNothing);
      expect(deviceRow(third.fileId), findsOneWidget);
      expect(c.selecting, isFalse);
      expect(c.selectedFileIds, isEmpty);
      expect(find.byKey(_selectionToolbarKey), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);
      await unmount(tester);
    },
  );

  testWidgets(
    'a task of the local tab does not keep a finished device strip when a download starts',
    (tester) async {
      final first = entry(1700000000);
      final second = entry(1700000100);
      final gate = Completer<void>();
      final c =
          _DeviceTaskController(
              onDelete: (controller, requested) async =>
                  partialOutcome(first.fileId, second.fileId),
            )
            ..connected = true
            ..files = [first, second]
            ..selecting = true
            ..selectedFileIds.addAll(idsOf([first, second]))
            ..bleDownloadGate = gate
            ..bleOutcome = const BatchDownloadOutcome(
              downloaded: 1,
              skipped: 0,
              failed: [],
              remainingIds: [],
              cancelled: false,
            );
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await openDeviceTab(tester, 2);

      // A partial failure leaves its strip and retry on screen.
      await openDeleteDialog(tester);
      await confirmDelete(tester);
      await settleAfterConfirm(tester);
      expect(find.byKey(_stripKey), findsOneWidget);
      expect(titleText(tester), _zhPartialTitle);
      expect(find.byKey(_retryKey), findsOneWidget);

      // The local tab runs a task in the background. It never owned this
      // strip and must not keep a finished one alive.
      c.publishTask(
        const BatchTaskSnapshot(
          kind: BatchTaskKind.localDelete,
          phase: BatchTaskPhase.running,
          index: 1,
          total: 2,
        ),
      );
      await tester.pump();
      expect(find.byKey(_stripKey), findsOneWidget);
      expect(titleText(tester), _zhPartialTitle);

      await tester.tap(find.byKey(const ValueKey('device-download-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('通过蓝牙逐个下载…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('开始下载'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();

      expect(c.bleDownloadCalls, hasLength(1));
      expect(
        find.byKey(_stripKey),
        findsNothing,
        reason: 'the download replaces the finished device strip',
      );
      expect(find.text(_zhPartialTitle), findsNothing);
      expect(find.byKey(_retryKey), findsNothing);

      // The local task ends while the download still runs: the download's own
      // progress shows and the old strip does not come back.
      c.publishTask(null);
      await tester.pump();
      expect(find.byKey(_downloadStripKey), findsOneWidget);
      expect(find.byKey(_stripKey), findsNothing);

      gate.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(find.byKey(_downloadStripKey), findsNothing);
      expect(find.byKey(_stripKey), findsNothing);
      expect(find.byKey(_retryKey), findsNothing);
      expect(find.text(_zhPartialTitle), findsNothing);
      expect(find.text(_zhPartialHint), findsNothing);
      expect(tester.takeException(), isNull);
      await unmount(tester);
    },
  );

  testWidgets(
    'the download retry SnackBar action does not discard an in-flight device delete',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final first = entry(1700000000);
      final second = entry(1700000100);
      final gate = Completer<void>();
      final c =
          _DeviceTaskController(
              onDelete: (controller, requested) async {
                controller.publishTask(
                  const BatchTaskSnapshot(
                    kind: BatchTaskKind.deviceDelete,
                    phase: BatchTaskPhase.running,
                    index: 1,
                    total: 1,
                  ),
                );
                await gate.future;
                return failedOutcome(
                  requested,
                  DeviceDeleteFailure.notConfirmed,
                );
              },
            )
            ..connected = true
            ..files = [first, second]
            ..selecting = true
            ..selectedFileIds.addAll(idsOf([first, second]))
            ..bleOutcome = BatchDownloadOutcome(
              downloaded: 1,
              skipped: 0,
              failed: [(fileId: second.fileId, reason: 'timeout')],
              remainingIds: [second.fileId],
              cancelled: false,
            )
            ..refuseBleDownloadDuringDelete = true;
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await openDeviceTab(tester, 2);

      // A batch download with one unfinished row leaves its retry SnackBar
      // and keeps that row selected.
      await tester.tap(find.byKey(const ValueKey('device-download-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('通过蓝牙逐个下载…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('开始下载'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(c.bleDownloadCalls, hasLength(1));
      expect(c.selectedFileIds, {second.fileId});
      final retryAction = find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(l.libraryRetryUnfinished),
      );
      expect(retryAction, findsOneWidget);

      // The unfinished row is deleted; the delete is in flight.
      await openDeleteDialog(tester);
      await confirmDelete(tester);
      await advancePhase(tester);
      expect(c.deleteCalls, hasLength(1));
      expect(c.deleteCalls.single, [second.fileId]);
      expect(find.byKey(_stripKey), findsOneWidget);
      expect(titleText(tester), '正在删除设备录音');
      expect(counterText(tester), '1 / 1');

      // The retry action outlived its download. The controller refuses the
      // batch during the delete, and the delete keeps its task state.
      expect(retryAction, findsOneWidget);
      await tester.tap(retryAction);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        c.bleRefusedCalls,
        1,
        reason: 'a retry during a delete is refused',
      );
      expect(c.bleDownloadCalls, hasLength(1));
      expect(c.deleteCalls, hasLength(1));
      expect(find.byKey(_stripKey), findsOneWidget);
      expect(titleText(tester), '正在删除设备录音');

      // The delete ends in a failure that can be retried from the strip.
      gate.complete();
      await advancePhase(tester);
      expect(find.byKey(_stripKey), findsOneWidget);
      expect(titleText(tester), _zhFailedTitle);
      expect(find.byKey(_retryKey), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(_retryKey),
          matching: find.text(l.libraryRetry),
        ),
        findsOneWidget,
      );
      expect(idsOf(c.files), [first.fileId, second.fileId]);

      // The retry snapshot survived: Retry deletes only the failed row.
      await tester.tap(find.byKey(_retryKey));
      await settleAfterConfirm(tester);
      expect(c.deleteCalls, hasLength(2));
      expect(c.deleteCalls[1], [second.fileId]);
      expect(tester.takeException(), isNull);
      await unmount(tester);
    },
  );
}

// ── controllable device task controller ──────────────────────────────────

typedef _DeviceDeleteRunner = Future<DeviceDeleteBatchOutcome> Function(
  _DeviceTaskController controller,
  List<int> requested,
);

class _DeviceTaskController extends RecorderController {
  _DeviceTaskController({this.onDelete}) : super(loadPersistedState: false);

  final _DeviceDeleteRunner? onDelete;
  final List<List<int>> deleteCalls = <List<int>>[];
  final List<List<int>> bleDownloadCalls = <List<int>>[];
  int refreshAfterDeleteCalls = 0;

  BatchTaskSnapshot? _task;

  /// A published snapshot overlaps the base folding of the virtual progress
  /// getters, mirroring the controller's stored-task precedence.
  @override
  BatchTaskSnapshot? get batchTask => _task ?? super.batchTask;

  void publishTask(BatchTaskSnapshot? task) {
    _task = task;
    notifyListeners();
  }

  @override
  Future<bool> refreshDeviceStorageAfterDelete() async {
    refreshAfterDeleteCalls++;
    return true;
  }

  void _foldSelection(DeviceDeleteBatchOutcome outcome) {
    final deleted = outcome.results
        .where((result) => result.deleted)
        .map((result) => result.fileId);
    selectedFileIds.removeAll(deleted);
    selecting = selectedFileIds.isNotEmpty;
  }

  @override
  Future<DeviceDeleteBatchOutcome> deleteDeviceFilesConfirmed(
    Iterable<int> fileIds,
  ) async {
    final requested = fileIds.toSet().toList()..sort();
    deleteCalls.add(requested);
    deletingDeviceFileIds.addAll(requested);
    notifyListeners();
    try {
      final runner = onDelete;
      if (runner == null) {
        throw StateError('no delete runner configured');
      }
      final outcome = await runner(this, requested);
      _foldSelection(outcome);
      return outcome;
    } finally {
      // The controller clears its active snapshot and in-flight ids before the
      // outcome reaches the tab.
      _task = null;
      deletingDeviceFileIds.removeAll(requested);
      notifyListeners();
    }
  }

  // BLE batch download surface.
  BatchProgress? bleProgress;
  bool bleActive = false;

  /// Mirrors the production guard: while a device delete is in flight a batch
  /// download is refused before it starts.
  bool refuseBleDownloadDuringDelete = false;
  int bleRefusedCalls = 0;
  bool bleCancelRequested = false;
  int cancelBleCalls = 0;
  Completer<void>? bleDownloadGate;
  BatchDownloadOutcome bleOutcome = const BatchDownloadOutcome(
    downloaded: 0,
    skipped: 0,
    failed: [],
    remainingIds: [],
    cancelled: false,
  );

  @override
  BatchProgress? get batchProgress => bleProgress;

  @override
  bool get bleBatchDownloadActive => bleActive;

  @override
  bool get bleBatchDownloadCancelRequested => bleCancelRequested;

  @override
  void cancelBleBatchDownload() {
    cancelBleCalls++;
    bleCancelRequested = true;
    notifyListeners();
  }

  @override
  Future<bool> hasCompleteLocalExportCopy(int fileId) async => false;

  @override
  Future<BatchDownloadOutcome> downloadFilesOverBle(
    Iterable<int> fileIds,
  ) async {
    final requested = fileIds.toList(growable: false);
    if (refuseBleDownloadDuringDelete && deletingDeviceFileIds.isNotEmpty) {
      bleRefusedCalls++;
      return BatchDownloadOutcome(
        downloaded: 0,
        skipped: 0,
        failed: [
          for (final id in requested) (fileId: id, reason: 'transfer busy'),
        ],
        remainingIds: requested,
        cancelled: false,
      );
    }
    bleDownloadCalls.add(requested);
    bleActive = true;
    bleCancelRequested = false;
    bleProgress = BatchProgress(
      kind: BatchProgressKind.bleDownload,
      index: 1,
      total: requested.length,
      label: 'First',
      canCancel: true,
    );
    notifyListeners();
    await bleDownloadGate?.future;
    bleProgress = null;
    bleActive = false;
    notifyListeners();
    return bleOutcome;
  }
}
