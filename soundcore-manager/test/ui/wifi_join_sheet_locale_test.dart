import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/localized_app.dart';
import '../support/notification_isolation.dart';

class _JoinController extends RecorderController {
  _JoinController() : super(loadPersistedState: false) {
    connected = true;
    files = [OfflineFileEntry(fileId: 1700000000, sizeBytes: 160)];
  }

  final endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );

  bool awaitResult = false;
  bool rejectAll = false;
  bool rejectNoError = false;
  bool disconnectOnContinue = false;
  bool transferringOnOpen = false;
  bool emptyBeginMessage = false;
  int beginTotalFiles = 0;
  int beginCurrentIndex = 0;
  int beginBytesReceived = 0;
  int beginBytesExpected = 0;
  List<String> rejected = const [];
  int awaitCalls = 0;
  int continueCalls = 0;

  @override
  Future<WifiEndpoint?> beginWifiExport() async {
    exportProgress = ExportProgress(
      phase: transferringOnOpen
          ? ExportPhase.transferring
          : ExportPhase.awaitJoin,
      message: emptyBeginMessage
          ? ''
          : '请连接 Wi-Fi「${endpoint.ssid}」，然后点「继续导出」',
      ssid: endpoint.ssid,
      password: endpoint.password,
      endpoint: endpoint,
      currentFileIndex: beginCurrentIndex,
      totalFiles: beginTotalFiles,
      bytesReceived: beginBytesReceived,
      bytesExpected: beginBytesExpected,
    );
    notifyListeners();
    return endpoint;
  }

  @override
  Future<bool> isOnSoftApNetwork() async => false;

  @override
  Future<bool> awaitSoftApNetwork() async {
    awaitCalls++;
    return awaitResult;
  }

  @override
  Future<List<String>> continueWifiExport() async {
    continueCalls++;
    if (disconnectOnContinue) connected = false;
    if (rejectNoError) {
      wifiExportVerified = true;
      wifiExportSavedPaths = const [];
      wifiExportRejectedPaths = rejected;
      exportProgress = exportProgress.copyWith(
        phase: ExportPhase.error,
        message: '导出未完成',
        savedPaths: const [],
        clearError: true,
      );
      notifyListeners();
      return const [];
    }
    if (rejectAll) {
      wifiExportVerified = true;
      wifiExportSavedPaths = const [];
      wifiExportRejectedPaths = const ['1700000000.opus.bin'];
      exportProgress = exportProgress.copyWith(
        phase: ExportPhase.error,
        message: '导出完成但没有完整文件',
        savedPaths: const [],
        error: '没有可用的导出文件，请重试',
      );
      notifyListeners();
      return const [];
    }
    wifiExportVerified = true;
    wifiExportSavedPaths = const ['/tmp/1700000000.wav'];
    wifiExportRejectedPaths = const [];
    exportProgress = exportProgress.copyWith(
      phase: ExportPhase.done,
      message: '已导出 1 个完整文件',
      savedPaths: wifiExportSavedPaths,
      clearError: true,
    );
    notifyListeners();
    return wifiExportSavedPaths;
  }
}

List<String> _installClipboardMock(WidgetTester tester) {
  final copied = <String>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add((call.arguments as Map)['text'] as String);
      }
      return null;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
  return copied;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(installNotificationIsolation);
  tearDown(clearNotificationIsolation);

  Future<void> openSheet(
    WidgetTester tester,
    _JoinController controller, {
    required AppLocale locale,
  }) async {
    final l = lookupAppLocalizations(
      Locale(locale == AppLocale.zh ? 'zh' : 'en'),
    );
    // A failed attempt leaves its sheet open; drop the previous tree so a
    // leftover modal route cannot intercept the next scenario's taps.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await pumpLocalized(
      tester,
      const Scaffold(body: FilesBody()),
      locale: locale,
      size: const Size(800, 1200),
      controller: controller,
    );
    await tester.pump();
    await tester.tap(find.text(l.libraryTabDeviceCount(1)));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l.libraryDownloadAllOverWifi));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
  }

  testWidgets('wifi join sheet copy and credential clipboard follow zh', (
    tester,
  ) async {
    final c = _JoinController();
    addTearDown(c.dispose);
    final copied = _installClipboardMock(tester);

    await openSheet(tester, c, locale: AppLocale.zh);

    // The Files page stays mounted behind the non-opaque sheet, so scope all
    // sheet-copy assertions to the BottomSheet itself.
    final sheet = find.byType(BottomSheet);
    expect(sheet, findsOneWidget);
    Finder inSheet(Finder matching) =>
        find.descendant(of: sheet, matching: matching);

    expect(inSheet(find.text('Wi\u2011Fi 导出')), findsOneWidget);
    expect(inSheet(find.text('设备已应答热点（IP 已就绪）')), findsOneWidget);
    expect(inSheet(find.text('手动加入热点（可能隐藏）')), findsOneWidget);
    expect(inSheet(find.text('传输并保存到本机')), findsOneWidget);
    expect(
      inSheet(find.text('请连接 Wi-Fi「WiFi-test」，然后点「继续导出」')),
      findsOneWidget,
    );
    expect(
      inSheet(find.textContaining('SSID「WiFi-test」是发给录音豆的热点名')),
      findsOneWidget,
    );
    expect(inSheet(find.text('SSID')), findsOneWidget);
    expect(inSheet(find.text('密码')), findsOneWidget);
    expect(inSheet(find.text('端点')), findsOneWidget);
    expect(inSheet(find.text('WiFi-test')), findsOneWidget);
    expect(inSheet(find.text('12345678')), findsOneWidget);
    expect(inSheet(find.text('192.168.4.1:4433')), findsOneWidget);
    expect(inSheet(find.byTooltip('复制 SSID')), findsOneWidget);
    expect(inSheet(find.byTooltip('复制密码')), findsOneWidget);
    expect(inSheet(find.byTooltip('复制端点')), findsOneWidget);
    expect(inSheet(find.text('打开 Wi\u2011Fi 设置')), findsOneWidget);
    expect(inSheet(find.text('复制凭证')), findsOneWidget);
    expect(
      inSheet(
        find.text(
          '检测到设备热点网络后会自动开始导出；若未检测到，可手动加入热点后点下方按钮继续。检测仅检查本机网络，不会提前占用设备的 WebSocket 端口。',
        ),
      ),
      findsOneWidget,
    );
    expect(inSheet(find.text('我已加入 Wi\u2011Fi \u2014 继续')), findsOneWidget);
    expect(inSheet(find.text('取消导出')), findsOneWidget);

    await tester.tap(inSheet(find.text('复制凭证')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      copied.last,
      '网络名称：WiFi-test\n密码：12345678\n（若列表里找不到，用「其他…」手动加入，可能为隐藏网络）',
    );
    expect(find.text('已复制 SSID 与密码'), findsOneWidget);

    await tester.tap(inSheet(find.byTooltip('复制 SSID')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(copied.last, 'WiFi-test');
    expect(find.text('已复制 SSID'), findsOneWidget);

    await tester.tap(inSheet(find.byTooltip('复制密码')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(copied.last, '12345678');
    expect(find.text('已复制 密码'), findsOneWidget);

    await tester.tap(inSheet(find.byTooltip('复制端点')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(copied.last, '192.168.4.1:4433');
    expect(find.text('已复制 端点'), findsOneWidget);
  });

  testWidgets('wifi join sheet copy and credential clipboard follow en', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));
    final c = _JoinController();
    addTearDown(c.dispose);
    final copied = _installClipboardMock(tester);

    await openSheet(tester, c, locale: AppLocale.en);

    final sheet = find.byType(BottomSheet);
    expect(sheet, findsOneWidget);
    Finder inSheet(Finder matching) =>
        find.descendant(of: sheet, matching: matching);

    expect(inSheet(find.text(en.wifiSheetTitle)), findsOneWidget);
    expect(inSheet(find.text(en.wifiSheetStep1Title)), findsOneWidget);
    expect(inSheet(find.text(en.wifiSheetStep2Manual)), findsOneWidget);
    expect(inSheet(find.text(en.wifiSheetStep3Title)), findsOneWidget);
    expect(
      inSheet(find.text(en.wifiSheetHotspotInfoCard('WiFi-test'))),
      findsOneWidget,
    );
    expect(inSheet(find.text('SSID')), findsOneWidget);
    expect(inSheet(find.text(en.wifiSheetPasswordLabel)), findsOneWidget);
    expect(inSheet(find.text(en.wifiSheetEndpointLabel)), findsOneWidget);
    expect(inSheet(find.text('WiFi-test')), findsOneWidget);
    expect(inSheet(find.text('12345678')), findsOneWidget);
    expect(inSheet(find.text('192.168.4.1:4433')), findsOneWidget);
    expect(
      inSheet(find.byTooltip(en.wifiSheetCopySsidTooltip)),
      findsOneWidget,
    );
    expect(
      inSheet(find.byTooltip(en.wifiSheetCopyPasswordTooltip)),
      findsOneWidget,
    );
    expect(
      inSheet(find.byTooltip(en.wifiSheetCopyEndpointTooltip)),
      findsOneWidget,
    );
    expect(inSheet(find.text(en.wifiSheetOpenWifiSettings)), findsOneWidget);
    expect(inSheet(find.text(en.wifiSheetCopyCredentials)), findsOneWidget);
    expect(inSheet(find.text(en.wifiSheetAutoDetectNote)), findsOneWidget);
    expect(inSheet(find.text(en.wifiSheetJoinedWifiContinue)), findsOneWidget);
    expect(inSheet(find.text(en.wifiSheetCancelExport)), findsOneWidget);

    await tester.tap(inSheet(find.text(en.wifiSheetCopyCredentials)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      copied.last,
      en.wifiSheetJoinHintClipboard('WiFi-test', '12345678'),
    );
    expect(find.text(en.wifiSheetCopiedCredentials), findsOneWidget);

    await tester.tap(inSheet(find.byTooltip(en.wifiSheetCopySsidTooltip)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(copied.last, 'WiFi-test');
    expect(find.text(en.wifiSheetCopiedSsid), findsOneWidget);

    await tester.tap(inSheet(find.byTooltip(en.wifiSheetCopyPasswordTooltip)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(copied.last, '12345678');
    expect(find.text(en.wifiSheetCopiedPassword), findsOneWidget);

    await tester.tap(inSheet(find.byTooltip(en.wifiSheetCopyEndpointTooltip)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(copied.last, '192.168.4.1:4433');
    expect(find.text(en.wifiSheetCopiedEndpoint), findsOneWidget);
  });

  testWidgets('wifi join saved and failure feedback follow the locale', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));

    final savedZh = _JoinController()..awaitResult = true;
    addTearDown(savedZh.dispose);
    await openSheet(tester, savedZh, locale: AppLocale.zh);
    await tester.pumpAndSettle();
    expect(savedZh.continueCalls, 1);
    expect(find.text('已保存 1 个文件'), findsOneWidget);
    expect(find.text('Wi\u2011Fi 导出'), findsNothing);
    expect(find.byType(BottomSheet), findsNothing);

    final savedEn = _JoinController()..awaitResult = true;
    addTearDown(savedEn.dispose);
    await openSheet(tester, savedEn, locale: AppLocale.en);
    await tester.pumpAndSettle();
    expect(find.text(en.wifiSheetSavedCount(1)), findsOneWidget);
    expect(find.text(en.wifiSheetTitle), findsNothing);

    final savedBle = _JoinController()
      ..awaitResult = true
      ..disconnectOnContinue = true;
    addTearDown(savedBle.dispose);
    await openSheet(tester, savedBle, locale: AppLocale.en);
    await tester.pumpAndSettle();
    expect(find.text(en.wifiSheetSavedCountBle(1)), findsOneWidget);
    expect(find.text(en.wifiSheetSavedCount(1)), findsNothing);

    final failedZh = _JoinController()
      ..awaitResult = true
      ..rejectNoError = true
      ..rejected = const ['a.opus', 'b.opus'];
    addTearDown(failedZh.dispose);
    await openSheet(tester, failedZh, locale: AppLocale.zh);
    await tester.pumpAndSettle();
    expect(failedZh.continueCalls, 1);
    final failedSheetZh = find.byType(BottomSheet);
    expect(failedSheetZh, findsOneWidget);
    expect(
      find.descendant(
        of: failedSheetZh,
        matching: find.text('导出未完成，没有可用的本地文件。'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: failedSheetZh,
        matching: find.text('未通过完整性校验：a.opus、b.opus'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: failedSheetZh, matching: find.text('关闭')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('wifi-export-close')), findsOneWidget);

    final failedEn = _JoinController()
      ..awaitResult = true
      ..rejectNoError = true
      ..rejected = const ['a.opus', 'b.opus'];
    addTearDown(failedEn.dispose);
    await openSheet(tester, failedEn, locale: AppLocale.en);
    await tester.pumpAndSettle();
    final failedSheetEn = find.byType(BottomSheet);
    expect(failedSheetEn, findsOneWidget);
    expect(
      find.descendant(
        of: failedSheetEn,
        matching: find.text(en.wifiSheetExportFailedNoFiles),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: failedSheetEn,
        matching: find.text(en.wifiSheetIntegrityFailed('a.opus, b.opus')),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: failedSheetEn, matching: find.text(en.commonClose)),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('wifi-export-close')), findsOneWidget);
  });

  testWidgets('wifi join transferring state and progress follow the locale', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));
    final c = _JoinController()
      ..transferringOnOpen = true
      ..emptyBeginMessage = true
      ..beginTotalFiles = 4
      ..beginCurrentIndex = 1
      ..beginBytesReceived = 512
      ..beginBytesExpected = 1024;
    addTearDown(c.dispose);

    await openSheet(tester, c, locale: AppLocale.en);
    final sheet = find.byType(BottomSheet);
    expect(sheet, findsOneWidget);
    Finder inSheet(Finder matching) =>
        find.descendant(of: sheet, matching: matching);

    // The English title and the primary button intentionally share the same
    // "Exporting…" copy, so both appear inside the sheet.
    expect(inSheet(find.text(en.wifiSheetTitleTransferring)), findsNWidgets(2));
    expect(inSheet(find.text(en.wifiSheetStep2Manual)), findsOneWidget);
    expect(inSheet(find.text(en.wifiSheetStep3TransferringFallback)), findsOneWidget);
    expect(
      inSheet(find.text(en.libraryFileProgressWithBytes(2, 4, '0.5', '1.0'))),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('wifi-export-primary')),
        matching: find.text(en.wifiSheetExportingButton),
      ),
      findsOneWidget,
    );
    expect(inSheet(find.text(en.wifiSheetCancelExport)), findsOneWidget);
    expect(find.byKey(const ValueKey('wifi-join-status')), findsNothing);
  });
}
