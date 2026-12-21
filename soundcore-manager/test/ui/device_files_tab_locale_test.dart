import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/localized_app.dart';
import '../support/notification_isolation.dart';

class _DeviceTabController extends RecorderController {
  _DeviceTabController({List<OfflineFileEntry>? initialFiles})
    : super(loadPersistedState: false) {
    connected = true;
    files =
        initialFiles ?? [OfflineFileEntry(fileId: 1700000000, sizeBytes: 160)];
  }

  bool fakeTakeMayBeOpen = false;
  bool fakeBatchActive = false;
  BatchDownloadOutcome? nextOutcome;
  final List<List<int>> downloadCalls = [];

  @override
  bool get deviceTakeMayBeOpen => fakeTakeMayBeOpen;

  @override
  bool get bleBatchDownloadActive => fakeBatchActive;

  @override
  List<OfflineFileEntry> get unexportedFiles => files;

  @override
  bool hasLocalExportCopyFresh(int fileId) => false;

  @override
  Future<bool> hasCompleteLocalExportCopy(int fileId) async => false;

  @override
  Future<BatchDownloadOutcome> downloadFilesOverBle(
    Iterable<int> fileIds,
  ) async {
    final ids = fileIds.toList(growable: false);
    downloadCalls.add(ids);
    return nextOutcome ??
        BatchDownloadOutcome(
          downloaded: ids.length,
          skipped: 0,
          failed: const [],
          remainingIds: const [],
          cancelled: false,
        );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(installNotificationIsolation);
  tearDown(clearNotificationIsolation);

  Future<void> pumpDeviceTab(
    WidgetTester tester,
    _DeviceTabController controller, {
    required AppLocale locale,
  }) async {
    final l = lookupAppLocalizations(
      Locale(locale == AppLocale.zh ? 'zh' : 'en'),
    );
    await pumpLocalized(
      tester,
      const Scaffold(body: FilesBody()),
      locale: locale,
      size: const Size(800, 1000),
      controller: controller,
    );
    await tester.pump();
    await tester.tap(
      find.text(
        controller.files.isEmpty
            ? l.libraryTabDevice
            : l.libraryTabDeviceCount(controller.files.length),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> selectAllInDeviceTab(
    WidgetTester tester,
    AppLocalizations l,
  ) async {
    await tester.tap(find.byKey(const ValueKey('device-select-toggle')));
    await tester.pumpAndSettle();
    expect(find.text(l.librarySelectAll), findsOneWidget);
    await tester.tap(find.text(l.librarySelectAll));
    await tester.pumpAndSettle();
  }

  Future<void> openDownloadMenu(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('device-download-menu')));
    await tester.pumpAndSettle();
  }

  Future<void> closeDownloadMenu(WidgetTester tester) async {
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
  }

  PopupMenuItem<dynamic> bleMenuItem(WidgetTester tester) =>
      tester.widget<PopupMenuItem<dynamic>>(
        find.byWidgetPredicate(
          (widget) => widget is PopupMenuItem && widget.value == 'ble',
        ),
      );

  Future<void> runBatchSnackBarCase(
    WidgetTester tester, {
    required AppLocale locale,
    required BatchDownloadOutcome outcome,
    required void Function(AppLocalizations l) verify,
  }) async {
    final l = lookupAppLocalizations(
      Locale(locale == AppLocale.zh ? 'zh' : 'en'),
    );
    final c = _DeviceTabController()..nextOutcome = outcome;
    addTearDown(c.dispose);
    await pumpDeviceTab(tester, c, locale: locale);
    await selectAllInDeviceTab(tester, l);
    await openDownloadMenu(tester);
    expect(bleMenuItem(tester).enabled, isTrue);
    await tester.tap(find.text(l.libraryBleDownloadOneByOne));
    await tester.pumpAndSettle();
    expect(find.text(l.libraryBleDownloadDialogTitle), findsOneWidget);
    expect(find.text(l.libraryBleDownloadDialogBody(1)), findsOneWidget);
    expect(find.text(l.commonCancel), findsOneWidget);
    expect(find.text(l.libraryStartDownload), findsOneWidget);
    await tester.tap(find.text(l.libraryStartDownload));
    await tester.pumpAndSettle();
    expect(c.downloadCalls, [
      [1700000000],
    ]);
    verify(l);
  }

  testWidgets('device tab disconnected, empty and failed states follow the locale', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));

    final disconnectedZh = _DeviceTabController(initialFiles: const [])
      ..connected = false;
    addTearDown(disconnectedZh.dispose);
    await pumpDeviceTab(tester, disconnectedZh, locale: AppLocale.zh);
    expect(find.text('未连接设备'), findsOneWidget);
    expect(
      find.text('扫描附近的 soundcore Work（D3200）并连接，即可列出设备端录音。'),
      findsOneWidget,
    );
    expect(find.text('扫描设备'), findsOneWidget);
    expect(find.text('搜索录音'), findsOneWidget);

    final disconnectedEn = _DeviceTabController(initialFiles: const [])
      ..connected = false;
    addTearDown(disconnectedEn.dispose);
    await pumpDeviceTab(tester, disconnectedEn, locale: AppLocale.en);
    expect(find.text(en.commonNoDeviceConnected), findsOneWidget);
    expect(find.text(en.libraryDeviceDisconnectedBody), findsOneWidget);
    expect(find.text(en.libraryScanDevices), findsOneWidget);
    expect(find.text(en.librarySearchDeviceHint), findsOneWidget);

    final emptyZh = _DeviceTabController(initialFiles: const []);
    addTearDown(emptyZh.dispose);
    await pumpDeviceTab(tester, emptyZh, locale: AppLocale.zh);
    expect(find.text('设备上暂无录音'), findsOneWidget);
    expect(find.text('下拉刷新录音列表。'), findsOneWidget);
    expect(find.text('刷新'), findsOneWidget);

    final emptyEn = _DeviceTabController(initialFiles: const []);
    addTearDown(emptyEn.dispose);
    await pumpDeviceTab(tester, emptyEn, locale: AppLocale.en);
    expect(find.text(en.libraryDeviceEmptyTitle), findsOneWidget);
    expect(find.text(en.libraryDeviceEmptyBody), findsOneWidget);
    expect(find.text(en.libraryRefresh), findsOneWidget);

    final failedZh = _DeviceTabController(initialFiles: const [])
      ..deviceLibraryLoadFailed = true;
    addTearDown(failedZh.dispose);
    await pumpDeviceTab(tester, failedZh, locale: AppLocale.zh);
    expect(find.text('无法获取录音列表'), findsOneWidget);
    expect(find.text('请检查设备连接后重试，或下拉刷新。'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    final failedEn = _DeviceTabController(initialFiles: const [])
      ..deviceLibraryLoadFailed = true;
    addTearDown(failedEn.dispose);
    await pumpDeviceTab(tester, failedEn, locale: AppLocale.en);
    expect(find.text(en.libraryDeviceLoadFailedTitle), findsOneWidget);
    expect(find.text(en.libraryDeviceLoadFailedBody), findsOneWidget);
    expect(find.text(en.libraryRetry), findsOneWidget);

    final staleZh = _DeviceTabController()..deviceLibraryLoadFailed = true;
    addTearDown(staleZh.dispose);
    await pumpDeviceTab(tester, staleZh, locale: AppLocale.zh);
    expect(find.text('刷新设备列表失败，列表可能不是最新'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    final staleEn = _DeviceTabController()..deviceLibraryLoadFailed = true;
    addTearDown(staleEn.dispose);
    await pumpDeviceTab(tester, staleEn, locale: AppLocale.en);
    expect(find.text(en.libraryDeviceListStale), findsOneWidget);
    expect(find.text(en.libraryRetry), findsOneWidget);
  });

  testWidgets('device tab unknown-take banner and blocked reasons follow zh', (
    tester,
  ) async {
    final zh = lookupAppLocalizations(const Locale('zh'));

    final unknown = _DeviceTabController()..fakeTakeMayBeOpen = true;
    addTearDown(unknown.dispose);
    await pumpDeviceTab(tester, unknown, locale: AppLocale.zh);
    expect(
      find.text('录音状态待确认：请先结束录音，确认设备状态后再下载或删除设备端录音。'),
      findsOneWidget,
    );
    expect(find.byTooltip('录音状态待确认，请先结束录音'), findsOneWidget);
    await selectAllInDeviceTab(tester, zh);
    await openDownloadMenu(tester);
    expect(bleMenuItem(tester).enabled, isFalse);
    expect(find.text('录音状态待确认，请先结束录音'), findsOneWidget);
    await closeDownloadMenu(tester);

    final noSelection = _DeviceTabController();
    addTearDown(noSelection.dispose);
    await pumpDeviceTab(tester, noSelection, locale: AppLocale.zh);
    await tester.tap(find.byKey(const ValueKey('device-select-toggle')));
    await tester.pump();
    expect(find.byTooltip('所选已下载'), findsOneWidget);
    await openDownloadMenu(tester);
    expect(bleMenuItem(tester).enabled, isFalse);
    expect(find.text('请先选择录音'), findsOneWidget);
    await closeDownloadMenu(tester);

    final batchActive = _DeviceTabController()
      ..fakeBatchActive = true
      ..selecting = true
      ..selectedFileIds.addAll(const [1700000000]);
    addTearDown(batchActive.dispose);
    await pumpDeviceTab(tester, batchActive, locale: AppLocale.zh);
    await openDownloadMenu(tester);
    expect(bleMenuItem(tester).enabled, isFalse);
    expect(find.text('正在批量下载'), findsOneWidget);
    await closeDownloadMenu(tester);

    final busy = _DeviceTabController()
      ..phase = AppPhase.busy
      ..selecting = true
      ..selectedFileIds.addAll(const [1700000000]);
    addTearDown(busy.dispose);
    await pumpDeviceTab(tester, busy, locale: AppLocale.zh);
    expect(find.text('正在处理，可用搜索行的「完成」退出选择'), findsOneWidget);
    await openDownloadMenu(tester);
    expect(bleMenuItem(tester).enabled, isFalse);
    expect(find.text('当前传输结束后再下载'), findsOneWidget);
    await closeDownloadMenu(tester);
  });

  testWidgets('device tab unknown-take banner and blocked reasons follow en', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));

    final unknown = _DeviceTabController()..fakeTakeMayBeOpen = true;
    addTearDown(unknown.dispose);
    await pumpDeviceTab(tester, unknown, locale: AppLocale.en);
    expect(find.text(en.libraryUnknownTakeBanner), findsOneWidget);
    expect(find.byTooltip(en.libraryBlockedTakeUnknown), findsOneWidget);
    await selectAllInDeviceTab(tester, en);
    await openDownloadMenu(tester);
    expect(bleMenuItem(tester).enabled, isFalse);
    expect(find.text(en.libraryBlockedTakeUnknown), findsOneWidget);
    await closeDownloadMenu(tester);

    final noSelection = _DeviceTabController();
    addTearDown(noSelection.dispose);
    await pumpDeviceTab(tester, noSelection, locale: AppLocale.en);
    await tester.tap(find.byKey(const ValueKey('device-select-toggle')));
    await tester.pump();
    expect(
      find.byTooltip(en.librarySelectedAlreadyDownloaded),
      findsOneWidget,
    );
    await openDownloadMenu(tester);
    expect(bleMenuItem(tester).enabled, isFalse);
    expect(find.text(en.libraryBlockedNoSelection), findsOneWidget);
    await closeDownloadMenu(tester);

    final batchActive = _DeviceTabController()
      ..fakeBatchActive = true
      ..selecting = true
      ..selectedFileIds.addAll(const [1700000000]);
    addTearDown(batchActive.dispose);
    await pumpDeviceTab(tester, batchActive, locale: AppLocale.en);
    await openDownloadMenu(tester);
    expect(bleMenuItem(tester).enabled, isFalse);
    expect(find.text(en.libraryBlockedBatchDownloading), findsOneWidget);
    await closeDownloadMenu(tester);

    final busy = _DeviceTabController()
      ..phase = AppPhase.busy
      ..selecting = true
      ..selectedFileIds.addAll(const [1700000000]);
    addTearDown(busy.dispose);
    await pumpDeviceTab(tester, busy, locale: AppLocale.en);
    expect(find.text(en.libraryDeviceSelectionBusyHint), findsOneWidget);
    await openDownloadMenu(tester);
    expect(bleMenuItem(tester).enabled, isFalse);
    expect(find.text(en.libraryBlockedTransferBusy), findsOneWidget);
    await closeDownloadMenu(tester);
  });

  testWidgets('device batch download SnackBar templates follow zh', (
    tester,
  ) async {
    await runBatchSnackBarCase(
      tester,
      locale: AppLocale.zh,
      outcome: const BatchDownloadOutcome(
        downloaded: 1,
        skipped: 0,
        failed: [],
        remainingIds: [],
        cancelled: false,
      ),
      verify: (_) {
        expect(find.text('已下载 1 个'), findsOneWidget);
        expect(find.text('重试未完成'), findsNothing);
      },
    );

    await runBatchSnackBarCase(
      tester,
      locale: AppLocale.zh,
      outcome: const BatchDownloadOutcome(
        downloaded: 0,
        skipped: 1,
        failed: [],
        remainingIds: [],
        cancelled: false,
      ),
      verify: (_) {
        expect(find.text('已下载 0 个；1 个已有本地副本'), findsOneWidget);
        expect(find.text('重试未完成'), findsNothing);
      },
    );

    await runBatchSnackBarCase(
      tester,
      locale: AppLocale.zh,
      outcome: const BatchDownloadOutcome(
        downloaded: 0,
        skipped: 0,
        failed: [],
        remainingIds: [1700000000],
        cancelled: false,
      ),
      verify: (_) {
        expect(find.text('已下载 0 个；1 个未完成'), findsOneWidget);
        expect(find.text('重试未完成'), findsOneWidget);
      },
    );

    await runBatchSnackBarCase(
      tester,
      locale: AppLocale.zh,
      outcome: const BatchDownloadOutcome(
        downloaded: 0,
        skipped: 2,
        failed: [],
        remainingIds: [1700000000],
        cancelled: false,
      ),
      verify: (_) {
        expect(
          find.text('已下载 0 个；2 个已有本地副本；1 个未完成'),
          findsOneWidget,
        );
        expect(find.text('重试未完成'), findsOneWidget);
      },
    );

    await runBatchSnackBarCase(
      tester,
      locale: AppLocale.zh,
      outcome: const BatchDownloadOutcome(
        downloaded: 0,
        skipped: 0,
        failed: [],
        remainingIds: [1700000000],
        cancelled: true,
      ),
      verify: (_) {
        expect(find.text('已停止批量下载；已下载 0 个'), findsOneWidget);
        expect(find.text('重试未完成'), findsNothing);
      },
    );

    await runBatchSnackBarCase(
      tester,
      locale: AppLocale.zh,
      outcome: const BatchDownloadOutcome(
        downloaded: 1,
        skipped: 0,
        failed: [(fileId: 1700000000, reason: '下载失败')],
        remainingIds: [1700000000],
        cancelled: true,
      ),
      verify: (_) {
        expect(
          find.text('已停止批量下载；已下载 1 个；1 个失败（下载失败）'),
          findsOneWidget,
        );
        expect(find.text('重试未完成'), findsNothing);
      },
    );
  });

  testWidgets('device batch download SnackBar templates follow en', (
    tester,
  ) async {
    await runBatchSnackBarCase(
      tester,
      locale: AppLocale.en,
      outcome: const BatchDownloadOutcome(
        downloaded: 1,
        skipped: 0,
        failed: [],
        remainingIds: [],
        cancelled: false,
      ),
      verify: (l) {
        expect(find.text(l.libraryBatchDownloadedCount(1)), findsOneWidget);
        expect(find.text(l.libraryRetryUnfinished), findsNothing);
      },
    );

    await runBatchSnackBarCase(
      tester,
      locale: AppLocale.en,
      outcome: const BatchDownloadOutcome(
        downloaded: 0,
        skipped: 1,
        failed: [],
        remainingIds: [],
        cancelled: false,
      ),
      verify: (l) {
        expect(
          find.text(l.libraryBatchDownloadedSkipped(0, 1)),
          findsOneWidget,
        );
        expect(find.text(l.libraryRetryUnfinished), findsNothing);
      },
    );

    await runBatchSnackBarCase(
      tester,
      locale: AppLocale.en,
      outcome: const BatchDownloadOutcome(
        downloaded: 1,
        skipped: 0,
        failed: [],
        remainingIds: [1700000000],
        cancelled: false,
      ),
      verify: (l) {
        expect(
          find.text(l.libraryBatchDownloadedPending(1, 1)),
          findsOneWidget,
        );
        expect(find.text(l.libraryRetryUnfinished), findsOneWidget);
      },
    );

    await runBatchSnackBarCase(
      tester,
      locale: AppLocale.en,
      outcome: const BatchDownloadOutcome(
        downloaded: 0,
        skipped: 2,
        failed: [],
        remainingIds: [1700000000],
        cancelled: false,
      ),
      verify: (l) {
        expect(
          find.text(l.libraryBatchDownloadedSkippedPending(0, 2, 1)),
          findsOneWidget,
        );
        expect(find.text(l.libraryRetryUnfinished), findsOneWidget);
      },
    );

    await runBatchSnackBarCase(
      tester,
      locale: AppLocale.en,
      outcome: const BatchDownloadOutcome(
        downloaded: 0,
        skipped: 0,
        failed: [],
        remainingIds: [1700000000],
        cancelled: true,
      ),
      verify: (l) {
        expect(find.text(l.libraryBatchStoppedSummary(0)), findsOneWidget);
        expect(find.text(l.libraryRetryUnfinished), findsNothing);
      },
    );

    await runBatchSnackBarCase(
      tester,
      locale: AppLocale.en,
      outcome: const BatchDownloadOutcome(
        downloaded: 1,
        skipped: 0,
        failed: [(fileId: 1700000000, reason: 'link dropped')],
        remainingIds: [1700000000],
        cancelled: true,
      ),
      verify: (l) {
        expect(
          find.text(l.libraryBatchStoppedWithFailure(1, 1, 'link dropped')),
          findsOneWidget,
        );
        expect(find.text(l.libraryRetryUnfinished), findsNothing);
      },
    );
  });
}
