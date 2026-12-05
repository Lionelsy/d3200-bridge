// CP-18 / CP-19: the scan sheet must mark only the actual D3200 target, keep
// RSSI comparable, use the app-wide 充电盒 wording, and keep long BLE errors
// readable/dismissible instead of truncating them permanently.

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/widgets/scan_sheet.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpSheet(
    WidgetTester tester,
    _ScanPresentationController controller, {
    Size size = const Size(390, 844),
    double scale = 1,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
        child: MaterialApp(
          theme: AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: const Scaffold(body: ScanDevicesSheet()),
        ),
      ),
    );
    // The guide panel pulses forever, so fixed pumps replace pumpAndSettle.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  /// Mounts the sheet with loose height constraints so the test can observe
  /// its content-driven height instead of the Scaffold body's tight 844 pt.
  Future<void> pumpSheetLoose(
    WidgetTester tester,
    _ScanPresentationController controller, {
    Size size = const Size(390, 760),
    double scale = 1,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
        child: MaterialApp(
          theme: AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: const Scaffold(
            body: Align(
              alignment: Alignment.topCenter,
              child: ScanDevicesSheet(),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  Finder rescanTextButton() => find.ancestor(
    of: find.text('重新扫描'),
    matching: find.byWidgetPredicate((widget) => widget is TextButton),
  );

  ScannedDevice d3200({int rssi = -72}) => ScannedDevice(
    id: 'd3200-1',
    name: 'soundcore Work',
    rssi: rssi,
    productCode: 'D3200',
    isD3200: true,
  );

  // Matches `looksLikeSoundcore` through its product code, but it is not the
  // scan target (no `isD3200`).
  ScannedDevice otherSoundcore({int rssi = -50}) => ScannedDevice(
    id: 'other-1',
    name: 'soundcore Speaker',
    rssi: rssi,
    productCode: 'SOUNDCORE',
  );

  testWidgets('only the D3200 row gets the product image and accent border', (
    tester,
  ) async {
    final target = d3200();
    final other = otherSoundcore();
    final c = _ScanPresentationController()..devices = [target, other];
    addTearDown(c.dispose);

    await pumpSheet(tester, c);

    final targetRow = find.ancestor(
      of: find.text(target.displayName),
      matching: find.byType(SurfaceCard),
    );
    final otherRow = find.ancestor(
      of: find.text(other.displayName),
      matching: find.byType(SurfaceCard),
    );
    expect(targetRow, findsOneWidget);
    expect(otherRow, findsOneWidget);

    expect(
      tester.widget<SurfaceCard>(targetRow).borderColor,
      AppColors.accent.withValues(alpha: 0.3),
    );
    expect(
      tester.widget<SurfaceCard>(otherRow).borderColor,
      isNull,
      reason: 'a soundcore-named non-D3200 advertisement is not the target',
    );

    expect(
      find.descendant(of: targetRow, matching: find.byType(Image)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: otherRow, matching: find.byType(Image)),
      findsNothing,
    );
    expect(
      find.descendant(
        of: otherRow,
        matching: find.byIcon(Icons.bluetooth_rounded),
      ),
      findsOneWidget,
    );

    // RSSI stays visible on both rows so a multi-device list can be compared.
    expect(find.text('-72 dBm'), findsOneWidget);
    expect(find.text('-50 dBm'), findsOneWidget);
    expect(find.text('D3200'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a connecting row keeps the 连接中 pill instead of RSSI', (
    tester,
  ) async {
    final target = d3200();
    final other = otherSoundcore();
    final c = _ScanPresentationController()
      ..devices = [target, other]
      ..activeDevice = target
      ..phase = AppPhase.connecting;
    addTearDown(c.dispose);

    await pumpSheet(tester, c);

    expect(find.text('连接中'), findsOneWidget);
    expect(find.text('-72 dBm'), findsNothing);
    expect(find.text('-50 dBm'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('320 pt at 2x keeps the name visible and stacks the RSSI pill', (
    tester,
  ) async {
    final target = d3200();
    final other = otherSoundcore();
    final c = _ScanPresentationController()..devices = [target, other];
    addTearDown(c.dispose);

    await pumpSheet(tester, c, size: const Size(320, 740), scale: 2);

    // The design's P0 320x740 width must not overflow at 2x. Before the
    // responsive stack the RSSI pill pushed the Row past the card and the
    // device name's Expanded collapsed to zero width.
    expect(tester.takeException(), isNull);
    expect(find.text(target.displayName), findsOneWidget);
    final nameSize = tester.getSize(find.text(target.displayName));
    expect(
      nameSize.width,
      greaterThanOrEqualTo(120),
      reason: 'the device name must keep a readable width on the 320 pt sheet',
    );

    // Both RSSI values remain visible; on the cramped layout the pill moves
    // below the name instead of sharing its line.
    expect(find.text('-72 dBm'), findsOneWidget);
    expect(find.text('-50 dBm'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('-72 dBm')).dy,
      greaterThanOrEqualTo(
        tester.getBottomLeft(find.text(target.displayName)).dy,
      ),
    );
  });

  testWidgets('a long found-devices error still fits at 2x text', (
    tester,
  ) async {
    final longError = List.filled(12, '蓝牙连接失败：设备未响应，请靠近后重试。').join();
    final c = _ScanPresentationController()
      ..devices = [d3200()]
      ..errorMessage = longError;
    addTearDown(c.dispose);

    await pumpSheet(tester, c, scale: 2);
    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey('scan-found-devices-error')),
      findsOneWidget,
    );
    // The detail action stays reachable on the cramped layout.
    await tester.tap(find.text('详情'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('scan-error-details')), findsOneWidget);
  });

  testWidgets('the found-devices error opens the full reason and dismisses', (
    tester,
  ) async {
    final longError = List.filled(12, '蓝牙连接失败：设备未响应，请靠近后重试。').join();
    final c = _ScanPresentationController()
      ..devices = [d3200()]
      ..errorMessage = longError;
    addTearDown(c.dispose);

    await pumpSheet(tester, c);

    final banner = find.byKey(const ValueKey('scan-found-devices-error'));
    expect(banner, findsOneWidget);
    final inline = tester.widget<InlineBanner>(banner);
    expect(inline.maxLines, 3);

    // The banner is capped; 「详情」 must expose the complete message.
    await tester.tap(find.text('详情'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    final details = tester.widget<SelectableText>(
      find.byKey(const ValueKey('scan-error-details')),
    );
    expect(details.data, longError);
    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('关闭')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);

    // The banner's own close clears the controller error.
    final dismiss = find.descendant(of: banner, matching: find.byTooltip('关闭'));
    expect(dismiss, findsOneWidget);
    await tester.tap(dismiss);
    await tester.pump();
    expect(c.errorMessage, isNull);
    expect(
      find.byKey(const ValueKey('scan-found-devices-error')),
      findsNothing,
    );
  });

  testWidgets('the guide panel uses 充电盒 and a full, dismissible error', (
    tester,
  ) async {
    final longError = List.filled(12, '扫描失败：蓝牙不可用，请检查系统权限。').join();
    final c = _ScanPresentationController()..errorMessage = longError;
    addTearDown(c.dispose);

    await pumpSheet(tester, c);

    expect(find.text('将麦克风放入充电盒'), findsOneWidget);
    expect(find.text('短按充电盒下方按钮完成连接'), findsOneWidget);
    expect(find.textContaining('充电仓'), findsNothing);

    final banner = find.byKey(const ValueKey('scan-guide-error'));
    expect(banner, findsOneWidget);
    final inline = tester.widget<InlineBanner>(banner);
    // The guide panel scrolls, so the full reason is rendered in place.
    expect(inline.maxLines, isNull);
    expect(find.text(longError), findsOneWidget);
    // No 「详情」 row is needed when the text is not capped.
    expect(find.text('详情'), findsNothing);

    await tester.tap(
      find.descendant(of: banner, matching: find.byTooltip('关闭')),
    );
    await tester.pump();
    expect(c.errorMessage, isNull);
    expect(find.byKey(const ValueKey('scan-guide-error')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('header keeps title and close on one 24 pt content row', (
    tester,
  ) async {
    final target = d3200();
    final c = _ScanPresentationController()..devices = [target];
    addTearDown(c.dispose);
    await pumpSheetLoose(tester, c);

    final sheet = tester.getRect(find.byType(ScanDevicesSheet));
    final title = find.text('扫描设备');
    expect(tester.widget<Text>(title).style, AppType.sectionTitle);
    expect(tester.getTopLeft(title).dx, AppSpacing.xl);

    final close = find.byTooltip('关闭');
    expect(close, findsOneWidget);
    expect(tester.getSize(close), const Size(40, 40));
    expect(tester.getTopRight(close).dx, sheet.right - AppSpacing.xl);
    // The title and the close icon share the same header row; the old sheet
    // put close on its own line above the title.
    expect(
      tester.getCenter(close).dy,
      closeTo(tester.getCenter(title).dy, 0.5),
    );

    final card = find.ancestor(
      of: find.text(target.displayName),
      matching: find.byType(SurfaceCard),
    );
    expect(tester.getTopLeft(card).dx, AppSpacing.xl);
    expect(tester.getTopRight(card).dx, sheet.right - AppSpacing.xl);
  });

  testWidgets('guide keeps its 82% height and the compact type ramp', (
    tester,
  ) async {
    final c = _ScanPresentationController()..phase = AppPhase.scanning;
    addTearDown(c.dispose);
    await pumpSheetLoose(tester, c);

    expect(
      tester.getSize(find.byType(ScanDevicesSheet)).height,
      closeTo(760 * 0.82, 0.1),
    );
    expect(
      tester.widget<Text>(find.text('将麦克风放入充电盒')).style,
      AppType.sectionTitle,
    );
    expect(
      tester.widget<Text>(find.text('短按充电盒下方按钮完成连接')).style,
      AppType.body.copyWith(color: AppColors.textSecondary),
    );
    expect(
      tester.widget<Text>(find.text('正在等待设备广播…')).style,
      AppType.secondary.copyWith(color: AppColors.textMuted),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a one-device list is content-driven with rescan 8 pt below', (
    tester,
  ) async {
    final target = d3200();
    final c = _ScanPresentationController()..devices = [target];
    addTearDown(c.dispose);
    await pumpSheetLoose(tester, c);

    final sheet = tester.getRect(find.byType(ScanDevicesSheet));
    // The list state must not inherit the guide's fixed 82% page height; the
    // single row keeps the rescan action right below it.
    expect(sheet.height, lessThan(760 * 0.82 - 100));
    final card = find.ancestor(
      of: find.text(target.displayName),
      matching: find.byType(SurfaceCard),
    );
    final rescan = rescanTextButton();
    expect(rescan, findsOneWidget);
    expect(
      tester.getTopLeft(rescan).dy - tester.getBottomLeft(card).dy,
      AppSpacing.sm,
    );
    expect(sheet.bottom - tester.getBottomLeft(rescan).dy, AppSpacing.lg);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an empty connecting sheet is content-driven, not 82% tall', (
    tester,
  ) async {
    final c = _ScanPresentationController()..phase = AppPhase.connecting;
    addTearDown(c.dispose);
    await pumpSheetLoose(tester, c);

    final sheet = tester.getRect(find.byType(ScanDevicesSheet));
    expect(find.text('正在连接…'), findsOneWidget);
    expect(sheet.height, lessThan(760 * 0.82 - 100));
    final rescan = rescanTextButton();
    expect(rescan, findsOneWidget);
    expect(sheet.bottom - tester.getBottomLeft(rescan).dy, AppSpacing.lg);
    expect(tester.takeException(), isNull);
  });

  testWidgets('eight devices cap at 82% and the list scrolls', (tester) async {
    final c = _ScanPresentationController()
      ..devices = [for (var i = 0; i < 8; i++) d3200(rssi: -60 - i)];
    addTearDown(c.dispose);
    await pumpSheetLoose(tester, c);

    final sheet = find.byType(ScanDevicesSheet);
    expect(tester.getSize(sheet).height, closeTo(760 * 0.82, 0.1));
    final list = find.descendant(of: sheet, matching: find.byType(ListView));
    expect(list, findsOneWidget);
    expect(tester.getSize(list).height, lessThan(tester.getSize(sheet).height));
    await tester.drag(list, const Offset(0, -300));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}

class _ScanPresentationController extends RecorderController {
  _ScanPresentationController() : super(loadPersistedState: false);

  @override
  void resetScanBackoff() {}

  @override
  Future<void> startScan() async {}

  @override
  void clearError(String message) {
    if (errorMessage != message) return;
    errorMessage = null;
    notifyListeners();
  }
}
