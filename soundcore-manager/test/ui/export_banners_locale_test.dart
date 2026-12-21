import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/localized_app.dart';
import '../support/notification_isolation.dart';

class _BannerTestException implements Exception {
  const _BannerTestException(this.text);

  final String text;

  @override
  String toString() => text;
}

class _BannerController extends RecorderController {
  _BannerController() : super(loadPersistedState: false) {
    connected = true;
  }

  bool pendingFlag = true;
  bool continueRejects = false;
  bool manualRejects = false;
  bool discardThrows = false;
  bool discardNoop = false;
  bool cancelThrows = false;

  @override
  bool get hasPendingWifiExport => pendingFlag;

  @override
  Future<void> continuePendingWifiExport() async {
    if (continueRejects) return;
    phase = AppPhase.busy;
    notifyListeners();
  }

  @override
  Future<List<String>> continueWifiExport() async {
    if (manualRejects) return const [];
    wifiExportVerified = true;
    return const ['/tmp/1700000000.opus'];
  }

  @override
  Future<void> discardPendingWifiExport() async {
    if (discardThrows) throw const _BannerTestException('discard failed');
    if (discardNoop) return;
    pendingFlag = false;
    notifyListeners();
  }

  @override
  Future<void> cancelWifiExport() async {
    if (cancelThrows) throw const _BannerTestException('cancel failed');
    exportProgress = const ExportProgress(phase: ExportPhase.idle);
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(installNotificationIsolation);
  tearDown(clearNotificationIsolation);

  Future<void> pumpBanner(
    WidgetTester tester,
    RecorderController controller, {
    required AppLocale locale,
  }) async {
    await pumpLocalized(
      tester,
      const Scaffold(body: FilesBody()),
      locale: locale,
      size: const Size(800, 900),
      controller: controller,
    );
    await tester.pump();
  }

  ExportProgress manualWaitProgress() => ExportProgress(
    phase: ExportPhase.awaitJoin,
    message: '未能自动连接设备热点，请手动加入「WiFi-test」',
    ssid: 'WiFi-test',
    password: '12345678',
    endpoint: WifiEndpoint(
      ssid: 'WiFi-test',
      password: '12345678',
      ip: '192.168.4.1',
      port: 4433,
    ),
  );

  testWidgets('pending export banner title, body and actions follow the locale', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));
    final c = _BannerController();
    addTearDown(c.dispose);

    await pumpBanner(tester, c, locale: AppLocale.zh);
    expect(find.text('上次导出未完成'), findsOneWidget);
    expect(find.text('继续会重新开启设备热点并传输剩余文件；丢弃不会删除已导出的文件。'), findsOneWidget);
    expect(find.text('继续'), findsOneWidget);
    expect(find.text('丢弃'), findsOneWidget);

    await pumpBanner(tester, c, locale: AppLocale.en);
    expect(find.text(en.libraryPendingExportTitle), findsOneWidget);
    expect(find.text(en.libraryPendingExportBody), findsOneWidget);
    expect(find.text(en.libraryContinue), findsOneWidget);
    expect(find.text(en.libraryDiscard), findsOneWidget);
  });

  testWidgets('pending export blocked reasons and manual credentials follow the locale', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));
    final c = _BannerController()..connected = false;
    addTearDown(c.dispose);

    await pumpBanner(tester, c, locale: AppLocale.zh);
    expect(find.text('请先连接设备后再继续导出'), findsOneWidget);

    await pumpBanner(tester, c, locale: AppLocale.en);
    expect(find.text(en.libraryContinueBlockedNotConnected), findsOneWidget);

    c
      ..connected = true
      ..phase = AppPhase.busy
      ..notifyListeners();
    await tester.pump();
    expect(find.text(en.libraryContinueBlockedDeviceBusy), findsOneWidget);

    c
      ..phase = AppPhase.ready
      ..exportProgress = manualWaitProgress()
      ..notifyListeners();
    await tester.pump();
    expect(find.text('未能自动连接设备热点，请手动加入「WiFi-test」'), findsOneWidget);
    expect(find.text(en.libraryPendingSsidValue('WiFi-test')), findsOneWidget);
    expect(find.text(en.libraryPendingPasswordValue('12345678')), findsOneWidget);
  });

  testWidgets('pending export actions render structured failures in the active locale', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));

    final continueFailed = _BannerController()..continueRejects = true;
    addTearDown(continueFailed.dispose);
    await pumpBanner(tester, continueFailed, locale: AppLocale.zh);
    await tester.tap(
      find.byKey(const ValueKey('files-pending-export-continue')),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('未能开始继续导出：请确认设备已连接，且当前没有录音或传输。'), findsOneWidget);

    await pumpBanner(tester, continueFailed, locale: AppLocale.en);
    await tester.tap(
      find.byKey(const ValueKey('files-pending-export-continue')),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text(en.libraryPendingContinueFailed), findsOneWidget);

    final manualFailed = _BannerController()
      ..manualRejects = true
      ..exportProgress = manualWaitProgress();
    addTearDown(manualFailed.dispose);
    await pumpBanner(tester, manualFailed, locale: AppLocale.en);
    await tester.tap(
      find.byKey(const ValueKey('files-pending-export-continue')),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text(en.libraryPendingManualContinueFailed), findsOneWidget);

    final discardFailed = _BannerController()..discardThrows = true;
    addTearDown(discardFailed.dispose);
    await pumpBanner(tester, discardFailed, locale: AppLocale.zh);
    await tester.tap(find.byKey(const ValueKey('files-pending-export-discard')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(find.text('未能丢弃续传计划：discard failed'), findsOneWidget);

    final discardNoop = _BannerController()..discardNoop = true;
    addTearDown(discardNoop.dispose);
    await pumpBanner(tester, discardNoop, locale: AppLocale.en);
    await tester.tap(find.byKey(const ValueKey('files-pending-export-discard')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(find.text(en.libraryPendingDiscardFailed), findsOneWidget);

    final cancelFailed = _BannerController()
      ..cancelThrows = true
      ..exportProgress = const ExportProgress(
        phase: ExportPhase.transferring,
        message: '正在传输 会议…',
        currentFileIndex: 1,
        totalFiles: 4,
        bytesReceived: 512,
        bytesExpected: 1024,
      );
    addTearDown(cancelFailed.dispose);
    await pumpBanner(tester, cancelFailed, locale: AppLocale.en);
    expect(
      find.text(en.libraryFileProgressWithBytes(2, 4, '0.5', '1.0')),
      findsOneWidget,
    );
    expect(find.text(en.commonCancel), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('files-pending-export-cancel')));
    await tester.pump();
    await tester.pump();
    expect(find.text(en.libraryCancelExportFailed('cancel failed')), findsOneWidget);
  });

  testWidgets('export banner states and progress lines follow the locale', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));
    final c = _BannerController()..pendingFlag = false;
    addTearDown(c.dispose);

    c
      ..exportProgress = const ExportProgress(
        phase: ExportPhase.done,
        message: '正在校验文件完整性…',
      )
      ..notifyListeners();
    await pumpBanner(tester, c, locale: AppLocale.zh);
    expect(find.text('正在校验文件完整性…'), findsOneWidget);
    expect(find.byTooltip('关闭'), findsOneWidget);

    await pumpBanner(tester, c, locale: AppLocale.en);
    expect(find.text(en.libraryVerifyingIntegrity), findsOneWidget);
    expect(find.byTooltip(en.commonClose), findsOneWidget);

    c
      ..exportProgress = const ExportProgress(
        phase: ExportPhase.error,
        message: '导出完成但没有完整文件',
        error: '没有可用的导出文件，请重试',
      )
      ..notifyListeners();
    await tester.pump();
    expect(find.text(en.libraryExportIncomplete), findsOneWidget);
    expect(find.text('没有可用的导出文件，请重试'), findsOneWidget);

    c
      ..exportProgress = const ExportProgress(
        phase: ExportPhase.transferring,
        message: '正在传输 会议…',
        currentFileIndex: 1,
        totalFiles: 4,
        bytesReceived: 512,
        bytesExpected: 1024,
      )
      ..notifyListeners();
    await tester.pump();
    expect(find.text('正在传输 会议…'), findsOneWidget);
    expect(
      find.text(en.libraryFileProgressWithBytes(2, 4, '0.5', '1.0')),
      findsOneWidget,
    );
    expect(find.text(en.commonCancel), findsOneWidget);

    c
      ..wifiExportVerified = true
      ..wifiExportSavedPaths = const [
        '/tmp/a.opus',
        '/tmp/b.opus',
        '/tmp/c.opus',
        '/tmp/d.opus',
      ]
      ..exportProgress = const ExportProgress(
        phase: ExportPhase.done,
        message: '已导出 4 个完整文件',
        savedPaths: ['/tmp/a.opus', '/tmp/b.opus', '/tmp/c.opus', '/tmp/d.opus'],
      )
      ..notifyListeners();
    await tester.pump();
    final savedText = tester.widget<Text>(
      find.text(en.libraryExportSavedPathsMore('a.opus, b.opus, c.opus', 4)),
    ).data!;
    expect(savedText, contains('a.opus, b.opus, c.opus'));
    expect(
      savedText,
      contains('4 files in total'),
      reason: 'the count is the total number of saved files, not the remainder',
    );
    expect(
      savedText,
      isNot(contains('more')),
      reason: 'three names are already listed; “4 more” would imply seven files',
    );
  });
}
