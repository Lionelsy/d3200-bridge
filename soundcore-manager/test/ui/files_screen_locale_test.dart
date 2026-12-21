import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/storage_summary.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/localized_app.dart';
import '../support/notification_isolation.dart';

class _FixedSummaryController extends RecorderController {
  _FixedSummaryController(this._summary) : super(loadPersistedState: false);

  final StorageSummary _summary;

  @override
  StorageSummary get storageSummary => _summary;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late String alphaPath;

  setUp(() {
    installNotificationIsolation();
    root = Directory.systemTemp.createTempSync('files_screen_locale_');
    alphaPath = '${root.path}/1783917051_Alpha.wav';
  });

  tearDown(() {
    clearNotificationIsolation();
    try {
      if (root.existsSync()) root.deleteSync(recursive: true);
    } catch (_) {
      // Best effort cleanup of the unique per-test directory.
    }
  });

  Future<void> pumpFiles(
    WidgetTester tester,
    RecorderController controller, {
    required AppLocale locale,
  }) async {
    // Mount a fresh page for each locale so selection or search state from a
    // previous locale cannot leak into the next set of assertions.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await pumpLocalized(
      tester,
      const Scaffold(body: FilesBody()),
      locale: locale,
      size: const Size(800, 900),
      controller: controller,
    );
    await tester.pump();
  }

  testWidgets('local empty state and search hint follow the locale', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));
    final c = RecorderController(loadPersistedState: false);
    addTearDown(c.dispose);

    await pumpFiles(tester, c, locale: AppLocale.zh);
    expect(find.text('本地'), findsOneWidget);
    expect(find.text('设备端'), findsOneWidget);
    expect(find.text('搜索标题或文字稿'), findsOneWidget);
    expect(find.text('暂无本地录音'), findsOneWidget);
    expect(find.text('用设备开始录音，或在「设备端」下载已有录音。'), findsOneWidget);
    expect(find.text('开始录音'), findsOneWidget);
    expect(find.text('查看设备端'), findsOneWidget);
    expect(find.text('按时间 · 新→旧'), findsOneWidget);

    await pumpFiles(tester, c, locale: AppLocale.en);
    expect(en.libraryTabLocal, isNot('本地'));
    expect(find.text(en.libraryTabLocal), findsOneWidget);
    expect(find.text(en.libraryTabDevice), findsOneWidget);
    expect(find.text(en.librarySearchLocalHint), findsOneWidget);
    expect(find.text(en.libraryLocalEmptyTitle), findsOneWidget);
    expect(find.text(en.libraryLocalEmptyBody), findsOneWidget);
    expect(find.text(en.menuStartRecording), findsOneWidget);
    expect(find.text(en.libraryViewDeviceTab), findsOneWidget);
    expect(find.text(en.librarySortStatusNewest), findsOneWidget);
  });

  testWidgets('tab counts and the selection toolbar follow the locale', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [alphaPath];
    addTearDown(c.dispose);

    await pumpFiles(tester, c, locale: AppLocale.zh);
    expect(find.text('本地 (1)'), findsOneWidget);
    expect(find.text('选择'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('local-select-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('完成'), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('recording-row-$alphaPath')));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(find.text('全选'), findsOneWidget);
    expect(find.text('清空'), findsOneWidget);
    expect(find.byTooltip('重命名'), findsOneWidget);
    expect(find.byTooltip('删除所选'), findsOneWidget);
    expect(find.byTooltip('取消选择'), findsOneWidget);
    expect(find.byTooltip('保存所选'), findsOneWidget);

    await pumpFiles(tester, c, locale: AppLocale.en);
    expect(find.text(en.libraryTabLocalCount(1)), findsOneWidget);
    expect(find.text(en.librarySelect), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('local-select-toggle')));
    await tester.pumpAndSettle();
    expect(find.text(en.libraryDone), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('recording-row-$alphaPath')));
    await tester.pumpAndSettle();
    expect(find.text(en.librarySelectedCount(1)), findsOneWidget);
    expect(find.text(en.librarySelectAll), findsOneWidget);
    expect(find.text(en.libraryClearSelection), findsOneWidget);
    expect(find.byTooltip(en.libraryRename), findsOneWidget);
    expect(find.byTooltip(en.libraryDeleteSelected), findsOneWidget);
    expect(find.byTooltip(en.libraryCancelSelection), findsOneWidget);
    expect(find.byTooltip(en.librarySaveSelected), findsOneWidget);
  });

  testWidgets('sort menu items and status label follow the locale', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [alphaPath];
    addTearDown(c.dispose);

    await pumpFiles(tester, c, locale: AppLocale.en);
    expect(find.text(en.librarySortStatusNewest), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('local-recording-sort')));
    await tester.pumpAndSettle();
    expect(find.text(en.librarySortNewest), findsOneWidget);
    expect(find.text(en.librarySortOldest), findsOneWidget);
    expect(find.text(en.librarySortName), findsOneWidget);
    expect(find.text(en.librarySortDuration), findsOneWidget);
    await tester.tap(find.text(en.librarySortOldest));
    await tester.pumpAndSettle();
    expect(find.text(en.librarySortStatusOldest), findsOneWidget);
  });

  testWidgets('storage strip templates follow the locale', (tester) async {
    final en = lookupAppLocalizations(const Locale('en'));
    final c = _FixedSummaryController(
      const StorageSummary(
        deviceUsedKb: 1258291,
        deviceTotalKb: 8388608,
        localCount: 3,
        localBytes: 1572864,
        pendingDeletes: 2,
        autoDeleteEnabled: true,
      ),
    );
    addTearDown(c.dispose);

    await pumpFiles(tester, c, locale: AppLocale.zh);
    expect(find.text('设备存储 1.2 GB / 8.0 GB'), findsOneWidget);
    expect(find.text('本地 3 个 · 1.5 MB'), findsOneWidget);
    expect(find.text('待自动删除 2'), findsOneWidget);
    expect(find.text('用完删除设备录音：开'), findsOneWidget);

    await pumpFiles(tester, c, locale: AppLocale.en);
    final summary = c.storageSummary;
    expect(
      find.text(en.libraryStorageDevice(summary.deviceLabel)),
      findsOneWidget,
    );
    expect(
      find.text(en.libraryStorageLocal(summary.localLabel)),
      findsOneWidget,
    );
    expect(find.text(summary.pendingLabel), findsOneWidget);
    expect(find.text(en.libraryAutoDeleteEnabled), findsOneWidget);
    expect(find.text(en.libraryAutoDeleteDisabled), findsNothing);
  });

  testWidgets('device tab empty and failed states follow the locale', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));

    final disconnected = RecorderController(loadPersistedState: false);
    addTearDown(disconnected.dispose);
    await pumpFiles(tester, disconnected, locale: AppLocale.zh);
    await tester.tap(find.text('设备端'));
    await tester.pumpAndSettle();
    expect(find.text('未连接设备'), findsOneWidget);
    expect(find.text('扫描附近的 soundcore Work（D3200）并连接，即可列出设备端录音。'), findsOneWidget);
    expect(find.text('扫描设备'), findsOneWidget);
    expect(find.text('搜索录音'), findsOneWidget);

    await pumpFiles(tester, disconnected, locale: AppLocale.en);
    await tester.tap(find.text(en.libraryTabDevice));
    await tester.pumpAndSettle();
    expect(find.text(en.commonNoDeviceConnected), findsOneWidget);
    expect(find.text(en.libraryDeviceDisconnectedBody), findsOneWidget);
    expect(find.text(en.libraryScanDevices), findsOneWidget);
    expect(find.text(en.librarySearchDeviceHint), findsOneWidget);

    final connected = RecorderController(loadPersistedState: false)
      ..connected = true;
    addTearDown(connected.dispose);
    await pumpFiles(tester, connected, locale: AppLocale.en);
    await tester.tap(find.text(en.libraryTabDevice));
    await tester.pumpAndSettle();
    expect(find.text(en.libraryDeviceEmptyTitle), findsOneWidget);
    expect(find.text(en.libraryDeviceEmptyBody), findsOneWidget);
    expect(find.text(en.libraryRefresh), findsOneWidget);

    final failed = RecorderController(loadPersistedState: false)
      ..connected = true
      ..deviceLibraryLoadFailed = true;
    addTearDown(failed.dispose);
    await pumpFiles(tester, failed, locale: AppLocale.zh);
    await tester.tap(find.text('设备端'));
    await tester.pumpAndSettle();
    expect(find.text('无法获取录音列表'), findsOneWidget);
    expect(find.text('请检查设备连接后重试，或下拉刷新。'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    await pumpFiles(tester, failed, locale: AppLocale.en);
    await tester.tap(find.text(en.libraryTabDevice));
    await tester.pumpAndSettle();
    expect(find.text(en.libraryDeviceLoadFailedTitle), findsOneWidget);
    expect(find.text(en.libraryDeviceLoadFailedBody), findsOneWidget);
    expect(find.text(en.libraryRetry), findsOneWidget);
  });

  testWidgets('local failure and no-match states follow the locale', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));

    final failed = RecorderController(loadPersistedState: false)
      ..localLibraryLoadFailed = true;
    addTearDown(failed.dispose);
    await pumpFiles(tester, failed, locale: AppLocale.zh);
    expect(find.text('无法读取本地录音'), findsOneWidget);
    expect(find.text('本地目录暂时不可用，请重试。'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    await pumpFiles(tester, failed, locale: AppLocale.en);
    expect(find.text(en.libraryLocalLoadFailedTitle), findsOneWidget);
    expect(find.text(en.libraryLocalLoadFailedBody), findsOneWidget);
    expect(find.text(en.libraryRetry), findsOneWidget);

    final withRow = RecorderController(loadPersistedState: false)
      ..exportedPaths = [alphaPath];
    addTearDown(withRow.dispose);
    await pumpFiles(tester, withRow, locale: AppLocale.zh);
    await tester.enterText(
      find.byKey(const ValueKey('local-recording-search')),
      '不存在',
    );
    await tester.pump();
    expect(find.text('没有匹配的录音'), findsOneWidget);
    expect(find.text('换个关键词试试，或清除搜索。'), findsOneWidget);
    expect(find.text('清除搜索'), findsOneWidget);

    await pumpFiles(tester, withRow, locale: AppLocale.en);
    await tester.enterText(
      find.byKey(const ValueKey('local-recording-search')),
      'no such recording',
    );
    await tester.pump();
    expect(find.text(en.libraryNoMatchesTitle), findsOneWidget);
    expect(find.text(en.libraryNoMatchesBody), findsOneWidget);
    expect(find.text(en.libraryClearSearch), findsOneWidget);
  });
}
