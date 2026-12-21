// Localized copy for the scan devices sheet and its connect guide.
//
// Chinese stays byte-identical to the existing UI; English assertions read the
// generated localization catalog instead of hard-coding translated copy.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/widgets/scan_sheet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/localized_app.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final en = lookupAppLocalizations(const Locale('en'));

  ScannedDevice d3200() => ScannedDevice(
    id: 'd3200-1',
    name: 'soundcore Work',
    rssi: -72,
    productCode: 'D3200',
    isD3200: true,
  );

  Future<void> pumpSheet(
    WidgetTester tester,
    _ScanLocaleController controller, {
    required AppLocale locale,
  }) {
    return pumpLocalized(
      tester,
      const Scaffold(body: ScanDevicesSheet()),
      locale: locale,
      size: const Size(390, 844),
      theme: AppTheme.light,
      controller: controller,
    );
  }

  testWidgets('connect guide keeps the Chinese copy', (tester) async {
    final c = _ScanLocaleController();
    addTearDown(c.dispose);
    await pumpSheet(tester, c, locale: AppLocale.zh);
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('扫描设备'), findsOneWidget);
    expect(find.byTooltip('关闭'), findsOneWidget);
    expect(find.text('将麦克风放入充电盒'), findsOneWidget);
    expect(find.text('短按充电盒下方按钮完成连接'), findsOneWidget);
    expect(find.text('重新扫描'), findsOneWidget);
    expect(find.textContaining('已见'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('connect guide renders the generated English copy', (
    tester,
  ) async {
    final c = _ScanLocaleController()
      ..phase = AppPhase.scanning
      ..adsSeenCount = 3;
    addTearDown(c.dispose);
    await pumpSheet(tester, c, locale: AppLocale.en);
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text(en.libraryScanDevices), findsOneWidget);
    expect(find.byTooltip(en.commonClose), findsOneWidget);
    expect(find.text(en.scanGuideTitle), findsOneWidget);
    expect(find.text(en.scanGuideBody), findsOneWidget);
    expect(find.text(en.scanWaitingBroadcast), findsOneWidget);
    expect(find.text(en.scanAdsSeen(3)), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ads-seen diagnostic line keeps the Chinese copy', (
    tester,
  ) async {
    final c = _ScanLocaleController()
      ..phase = AppPhase.scanning
      ..adsSeenCount = 5;
    addTearDown(c.dispose);
    await pumpSheet(tester, c, locale: AppLocale.zh);
    await tester.pump(const Duration(milliseconds: 400));

    expect(
      find.text('已见 5 台 BLE 设备，无匹配 D3200 — 请重启录音豆后重试'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('found devices panel keeps the Chinese copy', (tester) async {
    final c = _ScanLocaleController()..devices = [d3200()];
    addTearDown(c.dispose);
    await pumpSheet(tester, c, locale: AppLocale.zh);
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('扫描设备'), findsOneWidget);
    expect(find.text('发现设备，点选连接'), findsOneWidget);
    expect(find.text('-72 dBm'), findsOneWidget);
    expect(find.text('重新扫描'), findsOneWidget);
    expect(find.text('soundcore Work'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('found devices panel renders the generated English copy', (
    tester,
  ) async {
    final c = _ScanLocaleController()
      ..devices = [d3200()]
      ..phase = AppPhase.scanning;
    addTearDown(c.dispose);
    await pumpSheet(tester, c, locale: AppLocale.en);
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text(en.libraryScanDevices), findsOneWidget);
    expect(find.text(en.scanFoundDevices), findsOneWidget);
    expect(find.text(en.scanScanningMore), findsOneWidget);
    expect(find.text(en.wavCleanupRescan), findsOneWidget);
    expect(find.text('-72 dBm'), findsOneWidget);
    expect(find.text('soundcore Work'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('connecting row pill and subtitle render the English copy', (
    tester,
  ) async {
    final target = d3200();
    final c = _ScanLocaleController()
      ..devices = [target]
      ..activeDevice = target
      ..phase = AppPhase.connecting;
    addTearDown(c.dispose);
    await pumpSheet(tester, c, locale: AppLocale.en);
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text(en.scanConnectingPill), findsOneWidget);
    expect(find.text(en.menuStateConnecting), findsNWidgets(2));
    expect(find.text('-72 dBm'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('error details dialog keeps the Chinese copy', (tester) async {
    const error = 'BLE connection timed out';
    final c = _ScanLocaleController()
      ..devices = [d3200()]
      ..errorMessage = error;
    addTearDown(c.dispose);
    await pumpSheet(tester, c, locale: AppLocale.zh);
    await tester.pump();

    await tester.tap(find.text('详情'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('错误详情'), findsOneWidget);
    final detail = tester.widget<SelectableText>(
      find.byKey(const ValueKey('scan-error-details')),
    );
    expect(detail.data, error);
    expect(find.widgetWithText(TextButton, '关闭'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('error details dialog renders the generated English copy', (
    tester,
  ) async {
    const error = 'BLE connection timed out';
    final c = _ScanLocaleController()
      ..devices = [d3200()]
      ..errorMessage = error;
    addTearDown(c.dispose);
    await pumpSheet(tester, c, locale: AppLocale.en);
    await tester.pump();

    expect(find.text(en.commonDetails), findsOneWidget);
    await tester.tap(find.text(en.commonDetails));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text(en.libraryErrorDetailsTitle), findsOneWidget);
    final detail = tester.widget<SelectableText>(
      find.byKey(const ValueKey('scan-error-details')),
    );
    expect(detail.data, error);
    expect(
      find.widgetWithText(TextButton, en.commonClose),
      findsOneWidget,
    );
    await tester.tap(find.widgetWithText(TextButton, en.commonClose));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

class _ScanLocaleController extends RecorderController {
  _ScanLocaleController() : super(loadPersistedState: false);

  int adsSeenCount = 0;

  @override
  int get adsSeen => adsSeenCount;

  @override
  void resetScanBackoff() {}

  @override
  Future<void> startScan() async {}

  @override
  Future<void> connect(ScannedDevice d) async {}

  @override
  void clearError(String message) {
    if (errorMessage != message) return;
    errorMessage = null;
    notifyListeners();
  }
}
