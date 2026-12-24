// The scan sheet must mark only the actual D3200 target, keep
// RSSI comparable, use the app-wide 充电盒 wording, and keep long BLE errors
// readable/dismissible instead of truncating them permanently.

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/widgets/scan_sheet.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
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
    bool disableAnimations = false,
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
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale),
              disableAnimations: disableAnimations,
            ),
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

  Future<void> pumpSheetViaRoute(
    WidgetTester tester,
    _ScanPresentationController controller, {
    Size size = const Size(390, 844),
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
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                key: const ValueKey('open-scan-sheet-route'),
                onPressed: () => showModalBottomSheet<void>(
                  context: context,
                  isScrollControlled: true,
                  useSafeArea: true,
                  builder: (_) => ChangeNotifierProvider<RecorderController>.value(
                    value: controller,
                    child: const ScanDevicesSheet(),
                  ),
                ),
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('open-scan-sheet-route')));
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

    // The design's 320x740 prototype width must not overflow at 2x. Before the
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

  testWidgets('the error details dialog is scrollable at 720x560 / 2x', (
    tester,
  ) async {
    final longError = List.filled(12, '蓝牙连接失败：设备未响应，请靠近后重试。').join();
    final c = _ScanPresentationController()
      ..devices = [d3200()]
      ..errorMessage = longError;
    addTearDown(c.dispose);

    await pumpSheet(tester, c, size: const Size(720, 560), scale: 2);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('详情'));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsOneWidget);
    final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
    expect(dialog.scrollable, isTrue);
    expect(tester.takeException(), isNull);

    final details = tester.widget<SelectableText>(
      find.byKey(const ValueKey('scan-error-details')),
    );
    expect(details.data, longError);
    final innerScroll = find.byKey(
      const ValueKey('scan-error-details-scroll'),
    );
    expect(innerScroll, findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(SingleChildScrollView),
      ),
      findsWidgets,
    );

    final close = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.text('关闭'),
    );
    expect(close, findsOneWidget);
    expect(close.hitTestable(), findsOneWidget);
    expect(tester.getRect(close).bottom, lessThan(560));

    final scrollableState = tester.state<ScrollableState>(
      find
          .descendant(of: innerScroll, matching: find.byType(Scrollable))
          .first,
    );
    expect(scrollableState.position.maxScrollExtent, greaterThan(0));
    await tester.drag(innerScroll, const Offset(0, -120));
    await tester.pump();
    expect(scrollableState.position.pixels, greaterThan(0));
    expect(tester.takeException(), isNull);

    await tester.tap(close);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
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
    final titleStyle = tester.widget<Text>(title).style!;
    expect(titleStyle.fontSize, AppType.sectionTitle.fontSize);
    expect(titleStyle.fontWeight, AppType.sectionTitle.fontWeight);
    expect(titleStyle.color, AppColors.textPrimary);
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
    final guideTitleStyle =
        tester.widget<Text>(find.text('将麦克风放入充电盒')).style!;
    expect(guideTitleStyle.fontSize, AppType.sectionTitle.fontSize);
    expect(guideTitleStyle.fontWeight, AppType.sectionTitle.fontWeight);
    expect(guideTitleStyle.color, AppColors.textPrimary);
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

  testWidgets('long device name and subtitle expose hover tooltips without '
      'changing the row layout', (tester) async {
    final handle = tester.ensureSemantics();
    final longName = List.filled(8, '很长的设备名称 ABC 123 ').join();
    final longCode = List.filled(6, 'D3200-CODE-').join();
    final target = ScannedDevice(
      id: 'd3200-long',
      name: longName,
      rssi: -72,
      productCode: longCode,
      macAddress: 'AA:BB:CC:DD:EE:FF',
      isD3200: true,
    );
    final subtitle = target.subtitle;
    final c = _ScanPresentationController()..devices = [target];
    addTearDown(c.dispose);

    await pumpSheet(tester, c, size: const Size(320, 740), scale: 2);

    expect(tester.takeException(), isNull);
    final name = find.text(longName);
    final subtitleText = find.text(subtitle);
    expect(name, findsOneWidget);
    expect(subtitleText, findsOneWidget);
    final nameWidget = tester.widget<Text>(name);
    expect(nameWidget.maxLines, 1);
    expect(nameWidget.overflow, TextOverflow.ellipsis);
    expect(
      tester.renderObject<RenderParagraph>(name).didExceedMaxLines,
      isTrue,
    );
    final subtitleWidget = tester.widget<Text>(subtitleText);
    expect(subtitleWidget.maxLines, 1);
    expect(subtitleWidget.overflow, TextOverflow.ellipsis);
    expect(
      tester.renderObject<RenderParagraph>(subtitleText).didExceedMaxLines,
      isTrue,
    );
    expect(tester.getSize(name).width, greaterThanOrEqualTo(120));

    final nameTipFinder = find.byWidgetPredicate(
      (widget) => widget is Tooltip && widget.message == longName,
    );
    expect(nameTipFinder, findsOneWidget);
    final nameTip = tester.widget<Tooltip>(nameTipFinder);
    expect(nameTip.message, longName);
    expect(nameTip.excludeFromSemantics, isTrue);
    final nameData = tester.getSemantics(name).getSemanticsData();
    expect(nameData.label, contains(longName));
    expect(nameData.tooltip, isEmpty);

    final subtitleTipFinder = find.byWidgetPredicate(
      (widget) => widget is Tooltip && widget.message == subtitle,
    );
    expect(subtitleTipFinder, findsOneWidget);
    final subtitleTip = tester.widget<Tooltip>(subtitleTipFinder);
    expect(subtitleTip.message, subtitle);
    expect(subtitleTip.excludeFromSemantics, isTrue);
    final subtitleData = tester.getSemantics(subtitleText).getSemanticsData();
    expect(subtitleData.label, contains(subtitle));
    expect(subtitleData.tooltip, isEmpty);
    handle.dispose();
  });

  testWidgets('a connecting row shows the connecting tooltip instead of the '
      'old subtitle', (tester) async {
    final target = d3200();
    final c = _ScanPresentationController()
      ..devices = [target]
      ..activeDevice = target
      ..phase = AppPhase.connecting;
    addTearDown(c.dispose);

    await pumpSheet(tester, c);

    final tipFinder = find.byWidgetPredicate(
      (widget) => widget is Tooltip && widget.message == '正在连接…',
    );
    expect(tipFinder, findsOneWidget);
    final tip = tester.widget<Tooltip>(tipFinder);
    expect(tip.message, '正在连接…');
    expect(tip.excludeFromSemantics, isTrue);
    expect(
      find.byWidgetPredicate(
        (widget) => widget is Tooltip && widget.message == target.subtitle,
      ),
      findsNothing,
    );
    expect(find.text('正在连接…'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('scanning guide spinner exists but stops scheduling frames '
      'under reduce motion', (tester) async {
    final reduced = _ScanPresentationController()..phase = AppPhase.scanning;
    addTearDown(reduced.dispose);
    await pumpSheet(tester, reduced, disableAnimations: true);

    expect(find.text('正在等待设备广播…'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.binding.hasScheduledFrame, isFalse);

    final animated = _ScanPresentationController()..phase = AppPhase.scanning;
    addTearDown(animated.dispose);
    await pumpSheet(tester, animated);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.binding.hasScheduledFrame, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('connecting row spinner exists but stops scheduling frames '
      'under reduce motion', (tester) async {
    final target = d3200();
    final reduced = _ScanPresentationController()
      ..devices = [target]
      ..activeDevice = target
      ..phase = AppPhase.connecting;
    addTearDown(reduced.dispose);
    await pumpSheet(tester, reduced, disableAnimations: true);

    expect(find.text('连接中'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.binding.hasScheduledFrame, isFalse);

    final animated = _ScanPresentationController()
      ..devices = [target]
      ..activeDevice = target
      ..phase = AppPhase.connecting;
    addTearDown(animated.dispose);
    await pumpSheet(tester, animated);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.binding.hasScheduledFrame, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('found-devices keyboard order follows the header, details, '
      'dismiss, rows and rescan', (tester) async {
    final handle = tester.ensureSemantics();
    final target = d3200();
    final c = _ScanPresentationController()
      ..devices = [target]
      ..errorMessage = List.filled(8, '蓝牙连接失败：设备未响应，请靠近后重试。').join();
    addTearDown(c.dispose);
    await pumpSheet(tester, c, size: const Size(390, 900));

    final headerClose = find.byTooltip('关闭').first;
    expect(find.byTooltip('关闭'), findsNWidgets(2));
    final headerData = tester.getSemantics(headerClose).getSemanticsData();
    expect(headerData.tooltip, '关闭');
    expect(headerData.flagsCollection.isButton, isTrue);
    final banner = find.byKey(const ValueKey('scan-found-devices-error'));
    final details = find.descendant(
      of: banner,
      matching: find.ancestor(
        of: find.text('详情'),
        matching: find.byType(TextButton),
      ),
    );
    final bannerClose = find.descendant(
      of: banner,
      matching: find.byTooltip('关闭'),
    );
    final row = find.ancestor(
      of: find.text(target.displayName),
      matching: find.byType(SurfaceCard),
    );
    final rescan = rescanTextButton();

    expect(details, findsOneWidget);
    expect(bannerClose, findsOneWidget);
    expect(row, findsOneWidget);
    expect(rescan, findsOneWidget);
    for (final button in tester.widgetList<IconButton>(
      find.byType(IconButton),
    )) {
      expect(button.tooltip?.trim(), isNotEmpty);
    }

    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    final order = await _collectFocusOrder(tester, {
      'headerClose': headerClose,
      'details': details,
      'bannerClose': bannerClose,
      'row': row,
      'rescan': rescan,
    });
    // Reading order follows geometry: the banner's top-right dismiss icon sits
    // above the details action under the capped message.
    expect(order, [
      'headerClose',
      'bannerClose',
      'details',
      'row',
      'rescan',
    ]);

    // The details dialog is reachable by keyboard and closes from its action.
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    await _tabTo(tester, details);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    final dialogClose = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.widgetWithText(TextButton, '关闭'),
    );
    expect(dialogClose, findsOneWidget);
    await _tabTo(tester, dialogClose);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);

    // Activating a row starts the connection attempt once.
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    await _tabTo(tester, row);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    await tester.pump();
    expect(c.connectCalls, 1);
    expect(c.lastConnected?.id, target.id);
    expect(tester.takeException(), isNull);
    handle.dispose();
  });

  testWidgets('guide panel keyboard order follows the header, rescan and '
      'error dismiss', (tester) async {
    final c = _ScanPresentationController()
      ..errorMessage = List.filled(6, '扫描失败：蓝牙不可用。').join();
    addTearDown(c.dispose);
    await pumpSheet(tester, c);

    final headerClose = find.byTooltip('关闭').first;
    final rescan = find.ancestor(
      of: find.text('重新扫描'),
      matching: find.byWidgetPredicate((w) => w is TextButton),
    );
    final banner = find.byKey(const ValueKey('scan-guide-error'));
    final bannerClose = find.descendant(
      of: banner,
      matching: find.byTooltip('关闭'),
    );
    expect(find.byTooltip('关闭'), findsNWidgets(2));
    expect(rescan, findsOneWidget);
    expect(bannerClose, findsOneWidget);

    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    final order = await _collectFocusOrder(tester, {
      'headerClose': headerClose,
      'rescan': rescan,
      'bannerClose': bannerClose,
    });
    expect(order, ['headerClose', 'rescan', 'bannerClose']);

    final scansBefore = c.scanCalls;
    final resetsBefore = c.resetCalls;
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    await _tabTo(tester, rescan);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    await tester.pump();
    expect(c.scanCalls, scansBefore + 1);
    expect(c.resetCalls, resetsBefore + 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('header close button is keyboard activatable in a routed sheet', (
    tester,
  ) async {
    final c = _ScanPresentationController()..devices = [d3200()];
    addTearDown(c.dispose);
    await pumpSheetViaRoute(tester, c);

    final headerClose = find.byTooltip('关闭');
    expect(headerClose, findsOneWidget);
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    await _tabTo(tester, headerClose);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();

    expect(find.byType(ScanDevicesSheet), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

bool _focusWithin(Finder finder) {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return false;
  if (finder.evaluate().contains(context)) return true;
  var found = false;
  context.visitAncestorElements((element) {
    if (finder.evaluate().contains(element)) {
      found = true;
      return false;
    }
    return true;
  });
  return found;
}

Future<void> _tabTo(WidgetTester tester, Finder target, {int max = 40}) async {
  for (var i = 0; i < max; i++) {
    if (_focusWithin(target)) return;
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
  }
  fail('focus never reached $target within $max Tab presses');
}

Future<List<String>> _collectFocusOrder(
  WidgetTester tester,
  Map<String, Finder> targets, {
  int max = 40,
}) async {
  final seen = <String>[];
  for (var i = 0; i < max && seen.length < targets.length; i++) {
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    for (final entry in targets.entries) {
      if (!seen.contains(entry.key) && _focusWithin(entry.value)) {
        seen.add(entry.key);
      }
    }
  }
  return seen;
}

class _ScanPresentationController extends RecorderController {
  _ScanPresentationController() : super(loadPersistedState: false);

  int connectCalls = 0;
  int scanCalls = 0;
  int resetCalls = 0;
  ScannedDevice? lastConnected;

  @override
  void resetScanBackoff() {
    resetCalls++;
  }

  @override
  Future<void> startScan() async {
    scanCalls++;
  }

  @override
  Future<void> connect(ScannedDevice d) async {
    connectCalls++;
    lastConnected = d;
  }

  @override
  void clearError(String message) {
    if (errorMessage != message) return;
    errorMessage = null;
    notifyListeners();
  }
}
