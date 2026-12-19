import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/device_screen.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import '../support/settings_surface_isolation.dart';

/// Phase 1 contract: the shell picks sidebar >=1120, rail 900–1119 and the
/// bottom bar below 900, none of the target windows overflow, and the page
/// header shares the centred body column at every width.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  Future<void> pumpShell(
    WidgetTester tester, {
    required Size size,
    double scale = 1,
    RecorderController? controller,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final c = controller ?? _TestController();
    addTearDown(c.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: c,
        child: MaterialApp(
          theme: AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: const AppShell(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  const sidebarKey = ValueKey('app-sidebar');
  const railKey = ValueKey('app-navigation-rail');
  const bottomKey = ValueKey('bottom-navigation-bar');

  for (final scenario in <(String, Size, double, AppNavigationMode)>[
    ('1180x760', const Size(1180, 760), 1, AppNavigationMode.sidebar),
    ('900x600', const Size(900, 600), 1, AppNavigationMode.rail),
    ('720x560', const Size(720, 560), 1, AppNavigationMode.bottom),
    ('520x720', const Size(520, 720), 1, AppNavigationMode.bottom),
    ('760x560@2x', const Size(760, 560), 2, AppNavigationMode.bottom),
  ]) {
    testWidgets('${scenario.$1} builds without overflow', (tester) async {
      await pumpShell(tester, size: scenario.$2, scale: scenario.$3);

      expect(tester.takeException(), isNull);
      switch (scenario.$4) {
        case AppNavigationMode.sidebar:
          expect(find.byKey(sidebarKey), findsOneWidget);
          expect(find.byKey(railKey), findsNothing);
          expect(find.byKey(bottomKey), findsNothing);
          expect(
            tester.getSize(find.byKey(sidebarKey)).width,
            AppLayout.sidebarWidth,
          );
        case AppNavigationMode.rail:
          expect(find.byKey(railKey), findsOneWidget);
          expect(find.byKey(sidebarKey), findsNothing);
          expect(find.byKey(bottomKey), findsNothing);
          expect(
            tester.getSize(find.byKey(railKey)).width,
            AppLayout.railWidth,
          );
        case AppNavigationMode.bottom:
          expect(find.byKey(bottomKey), findsOneWidget);
          expect(find.byKey(sidebarKey), findsNothing);
          expect(find.byKey(railKey), findsNothing);
      }
      // All three navigation keys stay unique in every mode.
      for (final key in const ['nav-home', 'nav-device', 'nav-settings']) {
        expect(find.byKey(ValueKey(key)), findsOneWidget);
      }
    });
  }

  testWidgets('resizing swaps sidebar -> rail -> bottom', (tester) async {
    await pumpShell(tester, size: const Size(1180, 760));
    expect(find.byKey(sidebarKey), findsOneWidget);

    tester.view.physicalSize = const Size(1024, 760);
    await tester.pumpAndSettle();
    expect(find.byKey(sidebarKey), findsNothing);
    expect(find.byKey(railKey), findsOneWidget);
    expect(find.byKey(bottomKey), findsNothing);

    tester.view.physicalSize = const Size(760, 760);
    await tester.pumpAndSettle();
    expect(find.byKey(railKey), findsNothing);
    expect(find.byKey(bottomKey), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  // The breakpoints are hard edges, not fuzzy buckets: 899 keeps the bottom
  // bar, 900 must already be the rail, 1119 stays rail and 1120 must render
  // the sidebar. The pure function test below pins the numbers; this one pins
  // the widget wiring, which is what users see while resizing.
  for (final (width, mode) in const [
    (899.0, AppNavigationMode.bottom),
    (900.0, AppNavigationMode.rail),
    (1119.0, AppNavigationMode.rail),
    (1120.0, AppNavigationMode.sidebar),
  ]) {
    testWidgets('${width.toInt()} px renders ${mode.name} navigation', (
      tester,
    ) async {
      await pumpShell(tester, size: Size(width, 760));
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(bottomKey),
        mode == AppNavigationMode.bottom ? findsOneWidget : findsNothing,
      );
      expect(
        find.byKey(railKey),
        mode == AppNavigationMode.rail ? findsOneWidget : findsNothing,
      );
      expect(
        find.byKey(sidebarKey),
        mode == AppNavigationMode.sidebar ? findsOneWidget : findsNothing,
      );
      for (final key in const ['nav-home', 'nav-device', 'nav-settings']) {
        expect(find.byKey(ValueKey(key)), findsOneWidget);
      }
    });
  }

  for (final (name, size, scale) in const [
    ('1180 sidebar', Size(1180, 760), 1.0),
    ('1024 rail', Size(1024, 760), 1.0),
    ('720 bottom', Size(720, 560), 1.0),
    ('520 bottom', Size(520, 720), 1.0),
    ('760 bottom@2x', Size(760, 560), 2.0),
  ]) {
    testWidgets('$name settings title aligns with the body column', (
      tester,
    ) async {
      await pumpShell(tester, size: size, scale: scale);
      await tester.tap(find.byKey(const ValueKey('nav-settings')));
      await tester.pumpAndSettle();

      final settings = find.byType(SettingsScreen);
      final title = find.descendant(of: settings, matching: find.text('偏好设置'));
      final section = find.descendant(of: settings, matching: find.text('传输'));
      expect(title, findsOneWidget);
      expect(section, findsOneWidget);
      expect(
        tester.getTopLeft(title).dx,
        closeTo(tester.getTopLeft(section).dx, 0.5),
        reason: 'the page title must share the centred body column left edge',
      );
      final appBar = tester.widget<AppBar>(
        find.descendant(of: settings, matching: find.byType(AppBar)),
      );
      expect(appBar.titleSpacing, 0);
      expect(appBar.titleTextStyle?.fontSize, AppType.pageTitle.fontSize);
      // The AppBar bypasses the theme's font family; the page title must keep
      // a CJK fallback so «偏好设置» is readable even when the primary font
      // (e.g. the headless test font) has no Chinese glyphs.
      expect(
        appBar.titleTextStyle?.fontFamilyFallback,
        contains('PingFang SC'),
      );

      // The trailing switch is the right edge of the content column at every
      // breakpoint: 40 × 24 slot, flush with the group hairline, never a few
      // points short of it.
      final group = find.byKey(const ValueKey('settings-transfer-group'));
      final slot = find.descendant(of: group, matching: find.byType(AppSwitch));
      expect(slot, findsOneWidget);
      expect(
        tester.getSize(slot),
        const Size(AppLayout.switchSlotWidth, AppLayout.switchSlotHeight),
      );
      expect(
        tester.getTopRight(slot).dx,
        closeTo(tester.getTopRight(group).dx, 0.5),
        reason: 'row-end controls share the group right edge',
      );
      expect(tester.takeException(), isNull);
    });
  }

  for (final (name, size) in const [
    ('1180 sidebar', Size(1180, 760)),
    ('1024 rail', Size(1024, 760)),
    ('720 bottom', Size(720, 560)),
  ]) {
    testWidgets('$name device header actions end at the body column edge', (
      tester,
    ) async {
      final controller = _TestController(connected: true);
      await pumpShell(tester, size: size, controller: controller);
      await tester.tap(find.byKey(const ValueKey('nav-device')));
      await tester.pumpAndSettle();

      final device = find.byType(DeviceScreen);
      final title = find.descendant(of: device, matching: find.text('设备'));
      final batterySection = find.byKey(
        const ValueKey('device-battery-section'),
      );
      expect(title, findsOneWidget);
      expect(batterySection, findsOneWidget);
      expect(
        tester.getTopLeft(title).dx,
        closeTo(tester.getTopLeft(batterySection).dx, 0.5),
        reason: 'the 720 pt body column and the title share one left edge',
      );

      final disconnectButton = find.ancestor(
        of: find.descendant(of: device, matching: find.byTooltip('断开连接')),
        matching: find.byType(IconButton),
      );
      expect(disconnectButton, findsOneWidget);
      expect(
        tester.getTopRight(disconnectButton).dx,
        closeTo(tester.getTopRight(batterySection).dx, 0.5),
        reason: 'AppBar actionsPadding must mirror the body content edge',
      );
      expect(tester.takeException(), isNull);
    });
  }

  test('breakpoint boundaries are exactly 1120 / 900', () {
    expect(AppBreakpoints.wide, 1120);
    expect(AppBreakpoints.medium, 900);
    expect(AppBreakpoints.navigationModeFor(1119), AppNavigationMode.rail);
    expect(AppBreakpoints.navigationModeFor(1120), AppNavigationMode.sidebar);
    expect(AppBreakpoints.navigationModeFor(899), AppNavigationMode.bottom);
    expect(AppBreakpoints.navigationModeFor(900), AppNavigationMode.rail);
  });
}

class _TestController extends RecorderController {
  _TestController({bool connected = false}) : super(loadPersistedState: false) {
    if (connected) {
      this.connected = true;
      activeDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        isD3200: true,
      );
    }
  }

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {}
}
