// 侧栏设备卡电量行在截断时提供完整 Tooltip，并保持未连接/读取中态的文案与布局。

import 'dart:ui' show PointerDeviceKind;

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/navigation/app_sidebar.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

class _SidebarController extends RecorderController {
  _SidebarController() : super(loadPersistedState: false);

  DeviceInfoModel? infoValue;
  String? infoOwnerId;

  @override
  DeviceInfoModel? infoForDevice(String? deviceId) =>
      infoOwnerId == deviceId ? infoValue : null;

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {}
}

const _deviceName = 'soundcore Work';
const _batteryLine = '麦克风 82% · 充电盒 64%';

_SidebarController _controller() {
  final controller = _SidebarController();
  addTearDown(controller.dispose);
  return controller;
}

void _setSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(1180, 760);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _pumpSidebar(
  WidgetTester tester,
  _SidebarController controller, {
  required double scale,
}) async {
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: controller,
      child: MaterialApp(
        theme: AppTheme.light,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: Scaffold(
          body: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [AppSidebar(index: 0, onSelect: (_) {})],
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _sidebar() => find.byKey(const ValueKey('app-sidebar'));

Finder _inSidebar(Finder finder) =>
    find.descendant(of: _sidebar(), matching: finder);

Finder _deviceCard() => find.descendant(
  of: _sidebar(),
  matching: find.byWidgetPredicate(
    (widget) =>
        widget is Container &&
        widget.constraints == const BoxConstraints(minHeight: 56),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final scale in [1.5, 2.0]) {
    testWidgets('connected battery line exposes full Tooltip at ${scale}x', (
      tester,
    ) async {
      final controller = _controller()
        ..connected = true
        ..activeDevice = ScannedDevice(
          id: 'A',
          name: _deviceName,
          rssi: -40,
          isD3200: true,
        )
        ..infoValue = DeviceInfoModel(battery: 82, boxBattery: 64)
        ..infoOwnerId = 'A';
      _setSurface(tester);
      await _pumpSidebar(tester, controller, scale: scale);

      expect(tester.takeException(), isNull);
      expect(tester.getSize(_sidebar()).width, 200);

      final batteryFinder = _inSidebar(find.text(_batteryLine));
      expect(batteryFinder, findsOneWidget);
      final batteryText = tester.widget<Text>(batteryFinder);
      expect(batteryText.maxLines, 1);
      expect(batteryText.overflow, TextOverflow.ellipsis);
      final batteryParagraph = tester.renderObject<RenderParagraph>(
        batteryFinder,
      );
      expect(
        batteryParagraph.didExceedMaxLines,
        isTrue,
        reason: 'the full battery line ellipsizes at ${scale}x',
      );

      final batteryTooltipFinder = find.ancestor(
        of: batteryFinder,
        matching: find.byType(Tooltip),
      );
      expect(batteryTooltipFinder, findsOneWidget);
      final batteryTooltip = tester.widget<Tooltip>(batteryTooltipFinder);

      final nameFinder = _inSidebar(find.text(_deviceName));
      expect(nameFinder, findsOneWidget);
      final nameTooltipFinder = find.ancestor(
        of: nameFinder,
        matching: find.byType(Tooltip),
      );
      expect(nameTooltipFinder, findsOneWidget);
      final nameTooltip = tester.widget<Tooltip>(nameTooltipFinder);

      expect(nameTooltip.message, _deviceName);
      expect(batteryTooltip.message, _batteryLine);
      expect(
        batteryTooltip.excludeFromSemantics,
        nameTooltip.excludeFromSemantics,
        reason: 'battery Tooltip matches the device-name Tooltip semantics',
      );

      final gesture = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
      );
      await gesture.addPointer(location: Offset.zero);
      var pointerRemoved = false;
      try {
        await tester.pump();
        await gesture.moveTo(tester.getCenter(batteryFinder));
        await tester.pump();
        // TooltipTheme.waitDuration is 500 ms; fade-in is 150 ms.
        await tester.pump(const Duration(milliseconds: 600));
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.text(_batteryLine), findsNWidgets(2));
        final overlayText = find.byWidgetPredicate(
          (widget) =>
              widget is Text &&
              widget.data == null &&
              widget.textSpan?.toPlainText() == _batteryLine,
        );
        expect(overlayText, findsOneWidget);
        final tooltipRect = tester.getRect(overlayText);
        expect(tooltipRect.left, greaterThanOrEqualTo(0));
        expect(tooltipRect.right, lessThanOrEqualTo(1180));
        expect(tester.takeException(), isNull);

        await gesture.moveTo(const Offset(5, 5));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text(_batteryLine), findsOneWidget);
        expect(tester.takeException(), isNull);

        await gesture.removePointer();
        pointerRemoved = true;
      } finally {
        if (!pointerRemoved) {
          await gesture.moveTo(const Offset(5, 5));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          await tester.pump(const Duration(milliseconds: 100));
          await gesture.removePointer();
        }
      }
    });
  }

  testWidgets('disconnected with a remembered device shows device name and 上次连接', (
    tester,
  ) async {
    final controller = _controller()
      ..connected = false
      ..activeDevice = null
      ..lastKnownDevice = ScannedDevice(
        id: 'A',
        name: _deviceName,
        rssi: -60,
        isD3200: true,
      )
      ..infoValue = DeviceInfoModel(battery: 90, boxBattery: 80)
      ..infoOwnerId = null;
    _setSurface(tester);
    await _pumpSidebar(tester, controller, scale: 1);

    expect(tester.takeException(), isNull);
    expect(_inSidebar(find.text(_deviceName)), findsOneWidget);
    expect(_inSidebar(find.text('上次连接')), findsOneWidget);
    expect(_inSidebar(find.text('未连接设备')), findsNothing);
    expect(_inSidebar(find.text('未连接')), findsOneWidget);
    expect(_inSidebar(find.textContaining('麦克风')), findsNothing);
    expect(_inSidebar(find.textContaining('90%')), findsNothing);

    final card = _deviceCard();
    expect(card, findsOneWidget);
    expect(tester.getSize(card).width, 200);
    expect(tester.getSize(card).height, 56);
    final nameFinder = _inSidebar(find.text(_deviceName));
    final batteryFinder = _inSidebar(find.text('上次连接'));
    expect(
      tester.getTopLeft(batteryFinder).dy -
          tester.getBottomLeft(nameFinder).dy,
      AppSpacing.xs,
    );
    expect(tester.takeException(), isNull);

    await _pumpSidebar(tester, controller, scale: 2);
    expect(tester.takeException(), isNull);
    expect(_inSidebar(find.text(_deviceName)), findsOneWidget);
    expect(_inSidebar(find.text('上次连接')), findsOneWidget);
    expect(_inSidebar(find.text('未连接设备')), findsNothing);
    expect(_inSidebar(find.text('未连接')), findsOneWidget);
    expect(_inSidebar(find.textContaining('麦克风')), findsNothing);
    expect(_inSidebar(find.textContaining('90%')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('disconnected without a remembered device shows 未连接设备 and 未连接', (
    tester,
  ) async {
    final controller = _controller()
      ..connected = false
      ..activeDevice = null
      ..lastKnownDevice = null;
    _setSurface(tester);
    await _pumpSidebar(tester, controller, scale: 1);

    expect(tester.takeException(), isNull);
    expect(_inSidebar(find.text('未连接设备')), findsOneWidget);
    final unconnected = _inSidebar(find.text('未连接'));
    expect(unconnected, findsNWidgets(2));
    expect(_inSidebar(find.text('上次连接')), findsNothing);
    expect(_inSidebar(find.text('读取中…')), findsNothing);

    final card = _deviceCard();
    expect(card, findsOneWidget);
    expect(tester.getSize(card).width, 200);
    expect(tester.getSize(card).height, 56);
    final nameFinder = _inSidebar(find.text('未连接设备'));
    final batteryFinder = unconnected.last;
    expect(
      tester.getTopLeft(batteryFinder).dy -
          tester.getBottomLeft(nameFinder).dy,
      AppSpacing.xs,
    );
    expect(tester.takeException(), isNull);

    await _pumpSidebar(tester, controller, scale: 2);
    expect(tester.takeException(), isNull);
    expect(_inSidebar(find.text('未连接设备')), findsOneWidget);
    expect(_inSidebar(find.text('未连接')), findsNWidgets(2));
    expect(_inSidebar(find.text('上次连接')), findsNothing);
    expect(_inSidebar(find.text('读取中…')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('connected without owner-scoped info shows 读取中… and no stale battery', (
    tester,
  ) async {
    final controller = _controller()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: _deviceName,
        rssi: -40,
        isD3200: true,
      )
      ..infoValue = DeviceInfoModel(battery: 82, boxBattery: 64)
      ..infoOwnerId = 'B';
    _setSurface(tester);
    await _pumpSidebar(tester, controller, scale: 1);

    expect(tester.takeException(), isNull);
    expect(_inSidebar(find.text(_deviceName)), findsOneWidget);
    expect(_inSidebar(find.text('读取中…')), findsOneWidget);
    expect(_inSidebar(find.textContaining('麦克风 82')), findsNothing);
    expect(_inSidebar(find.textContaining('82%')), findsNothing);
    expect(_inSidebar(find.text('上次连接')), findsNothing);

    final card = _deviceCard();
    expect(card, findsOneWidget);
    expect(tester.getSize(card).width, 200);
    expect(tester.getSize(card).height, 56);
    final nameFinder = _inSidebar(find.text(_deviceName));
    final batteryFinder = _inSidebar(find.text('读取中…'));
    expect(
      tester.getTopLeft(batteryFinder).dy -
          tester.getBottomLeft(nameFinder).dy,
      AppSpacing.xs,
    );
    expect(tester.takeException(), isNull);

    await _pumpSidebar(tester, controller, scale: 2);
    expect(tester.takeException(), isNull);
    expect(_inSidebar(find.text(_deviceName)), findsOneWidget);
    expect(_inSidebar(find.text('读取中…')), findsOneWidget);
    expect(_inSidebar(find.textContaining('麦克风 82')), findsNothing);
    expect(_inSidebar(find.textContaining('82%')), findsNothing);
    expect(_inSidebar(find.text('上次连接')), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
