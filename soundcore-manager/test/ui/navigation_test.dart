import 'dart:ui' show Tristate;

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/device_screen.dart';
import 'package:anker_recorder/ui/screens/home_screen.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import '../support/settings_surface_isolation.dart';

/// Navigation contract: 390 bottom, 1024 rail, 1180 sidebar; the three
/// navigation keys keep their names, labels, icons and selected semantics in
/// every mode, and the sidebar only shows owner-scoped battery data.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  Future<void> pumpShell(
    WidgetTester tester,
    Size size, {
    _TestController? controller,
    double scale = 1,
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

  const navHome = ValueKey('nav-home');
  const navDevice = ValueKey('nav-device');
  const navSettings = ValueKey('nav-settings');
  const navKeys = [navHome, navDevice, navSettings];
  final navLabels = {navHome: '首页', navDevice: '设备', navSettings: '设置'};
  final navIcons = {
    navHome: Icons.home_rounded,
    navDevice: Icons.devices_rounded,
    navSettings: Icons.settings_rounded,
  };

  const modes = <(String, Size, AppNavigationMode)>[
    ('bottom', Size(390, 844), AppNavigationMode.bottom),
    ('rail', Size(1024, 760), AppNavigationMode.rail),
    ('sidebar', Size(1180, 760), AppNavigationMode.sidebar),
  ];

  Future<void> expectKeysInside(WidgetTester tester, Key container) async {
    for (final key in navKeys) {
      expect(find.byKey(key), findsOneWidget);
      expect(
        find.descendant(of: find.byKey(container), matching: find.byKey(key)),
        findsOneWidget,
      );
    }
  }

  Future<void> driveTabs(WidgetTester tester) async {
    await tester.tap(find.byKey(navSettings));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsScreen), findsOneWidget);
    expect(find.text('启动与窗口'), findsOneWidget);

    await tester.tap(find.byKey(navDevice));
    await tester.pumpAndSettle();
    expect(find.byType(DeviceScreen), findsOneWidget);

    await tester.tap(find.byKey(navHome));
    await tester.pumpAndSettle();
    expect(find.byType(HomeScreen), findsOneWidget);
  }

  testWidgets('390 uses the bottom bar and keeps nav keys', (tester) async {
    await pumpShell(tester, const Size(390, 844));

    expect(find.byKey(const ValueKey('bottom-navigation-bar')), findsOneWidget);
    // 8 pt container + 8 pt item padding + 20 icon + 4 + 14 label + 4 + 2
    // indicator = 60. The bottomNavHeight token stays the minimum height.
    expect(
      tester
          .getSize(find.byKey(const ValueKey('bottom-navigation-bar')))
          .height,
      60,
    );
    expect(find.byKey(const ValueKey('app-sidebar')), findsNothing);
    expect(find.byKey(const ValueKey('app-navigation-rail')), findsNothing);
    await expectKeysInside(tester, const ValueKey('bottom-navigation-bar'));
    expect(find.text('首页'), findsOneWidget);
    expect(find.text('设备'), findsOneWidget);
    expect(find.text('设置'), findsOneWidget);

    await driveTabs(tester);
  });

  testWidgets('1024 uses the rail and keeps nav keys', (tester) async {
    await pumpShell(tester, const Size(1024, 760));

    expect(find.byKey(const ValueKey('app-navigation-rail')), findsOneWidget);
    expect(find.byKey(const ValueKey('bottom-navigation-bar')), findsNothing);
    expect(find.byKey(const ValueKey('app-sidebar')), findsNothing);
    await expectKeysInside(tester, const ValueKey('app-navigation-rail'));
    // The rail owns the one recording entry; it is icon-only, so its tooltip
    // is the accessible name. The Home page also has a start control, so scope
    // this to the rail itself.
    final rail = find.byKey(const ValueKey('app-navigation-rail'));
    expect(
      find.descendant(
        of: rail,
        matching: find.byKey(const ValueKey('rail-record-control')),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: rail, matching: find.byTooltip('开始录音')),
      findsOneWidget,
    );

    await driveTabs(tester);
  });

  testWidgets('1180 uses the sidebar and keeps nav keys', (tester) async {
    await pumpShell(tester, const Size(1180, 760));

    expect(find.byKey(const ValueKey('app-sidebar')), findsOneWidget);
    expect(find.byKey(const ValueKey('app-navigation-rail')), findsNothing);
    expect(find.byKey(const ValueKey('bottom-navigation-bar')), findsNothing);
    await expectKeysInside(tester, const ValueKey('app-sidebar'));
    expect(find.text('首页'), findsOneWidget);
    expect(find.text('设备'), findsOneWidget);
    expect(find.text('设置'), findsOneWidget);

    await driveTabs(tester);
  });

  for (final (name, size, mode) in modes) {
    testWidgets('$name navigation keeps the same labels, icons and selection', (
      tester,
    ) async {
      await pumpShell(tester, size);

      for (final key in navKeys) {
        final label = navLabels[key]!;
        expect(
          find.descendant(of: find.byKey(key), matching: find.text(label)),
          findsOneWidget,
          reason: '$name $key must show its label',
        );
        expect(
          find.descendant(
            of: find.byKey(key),
            matching: find.byIcon(navIcons[key]!),
          ),
          findsOneWidget,
          reason: '$name $key must keep its icon',
        );
        final semantics = navItemSemantics(tester, key);
        expect(semantics.properties.label, label);
        expect(semantics.properties.button, isTrue);
        expect(
          semantics.properties.selected,
          key == navHome,
          reason: '$name $label starts selected only on Home',
        );
      }

      expect(navIconColor(tester, navHome), AppColors.accent);
      expect(navIconColor(tester, navDevice), AppColors.textSecondary);
      expect(navIconColor(tester, navSettings), AppColors.textSecondary);

      switch (mode) {
        case AppNavigationMode.bottom:
          expect(
            find.byKey(const ValueKey('active-tab-indicator')),
            findsOneWidget,
          );
          expect(
            indicatorCenterX(tester),
            closeTo(tester.getCenter(navLabel(navHome, '首页')).dx, 1),
            reason: 'the indicator belongs to the selected label',
          );
          expect(
            tester
                .getTopLeft(find.byKey(const ValueKey('active-tab-indicator')))
                .dy,
            greaterThanOrEqualTo(
              tester.getBottomLeft(navLabel(navHome, '首页')).dy,
            ),
            reason: 'the indicator sits below the selected label',
          );
        case AppNavigationMode.rail:
          expect(navSurfaceColor(tester, navHome), AppColors.accentSoft);
          expect(navSurfaceColor(tester, navDevice), Colors.transparent);
          expect(leadingAccentBar(tester, navHome)?.color, AppColors.accent);
          expect(leadingAccentBar(tester, navHome)?.width, 3);
          expect(
            leadingAccentBar(tester, navDevice)?.color,
            Colors.transparent,
          );
          expect(
            find.byKey(const ValueKey('active-tab-indicator')),
            findsNothing,
          );
        case AppNavigationMode.sidebar:
          expect(navSurfaceColor(tester, navHome), AppColors.selected);
          expect(navSurfaceColor(tester, navDevice), Colors.transparent);
          expect(leadingAccentBar(tester, navHome)?.color, AppColors.accent);
          expect(leadingAccentBar(tester, navHome)?.width, 3);
          expect(
            leadingAccentBar(tester, navDevice)?.color,
            Colors.transparent,
          );
          expect(
            find.byKey(const ValueKey('active-tab-indicator')),
            findsNothing,
          );
      }

      // Switching tabs moves the selection visual in this same mode.
      await tester.tap(find.byKey(navSettings));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(navSelected(tester, navSettings), isTrue);
      expect(navSelected(tester, navHome), isFalse);
      expect(navIconColor(tester, navSettings), AppColors.accent);
      expect(navIconColor(tester, navHome), AppColors.textSecondary);
      switch (mode) {
        case AppNavigationMode.bottom:
          expect(
            indicatorCenterX(tester),
            closeTo(tester.getCenter(navLabel(navSettings, '设置')).dx, 1),
          );
        case AppNavigationMode.rail:
          expect(navSurfaceColor(tester, navSettings), AppColors.accentSoft);
          expect(
            leadingAccentBar(tester, navSettings)?.color,
            AppColors.accent,
          );
        case AppNavigationMode.sidebar:
          expect(navSurfaceColor(tester, navSettings), AppColors.selected);
          expect(
            leadingAccentBar(tester, navSettings)?.color,
            AppColors.accent,
          );
      }
      expect(tester.takeException(), isNull);
    });
  }

  // Spec §4.5 geometry: bottom 56 / rail 64 / sidebar 200, the item internals
  // (icon and label sizes, 2 pt inner gaps) and the trailing content edge of
  // every navigation form. These numbers are what makes the three shells feel
  // like one system; a regression here is a visual one, not a functional one.
  testWidgets('the bottom bar gives three equal items 12 pt side insets', (
    tester,
  ) async {
    await pumpShell(tester, const Size(390, 844));

    final bar = find.byKey(const ValueKey('bottom-navigation-bar'));
    expect(tester.getSize(bar).height, 60);

    final itemWidth = (390 - AppSpacing.md * 2) / 3;
    expect(tester.getTopLeft(find.byKey(navHome)).dx, AppSpacing.md);
    expect(tester.getTopRight(find.byKey(navSettings)).dx, 390 - AppSpacing.md);
    for (final key in navKeys) {
      expect(
        tester.getSize(find.byKey(key)).width,
        closeTo(itemWidth, 0.5),
        reason: '$key must share the narrow bar equally',
      );
    }
    expect(
      tester.getTopLeft(find.byKey(navDevice)).dx,
      closeTo(tester.getTopRight(find.byKey(navHome)).dx, 0.5),
    );

    // Icon 20 / label 11 sit on a 4 pt rhythm; the selected label is the 600
    // cut and the unselected one is 500.
    final homeIcon = find.descendant(
      of: find.byKey(navHome),
      matching: find.byType(Icon),
    );
    expect(tester.widget<Icon>(homeIcon).size, 20);
    final homeLabelFinder = find.descendant(
      of: find.byKey(navHome),
      matching: find.text('首页'),
    );
    final homeLabel = tester.widget<Text>(homeLabelFinder);
    expect(homeLabel.style?.fontSize, AppType.meta.fontSize);
    expect(homeLabel.style?.fontWeight, FontWeight.w600);
    final deviceLabel = tester.widget<Text>(
      find.descendant(of: find.byKey(navDevice), matching: find.text('设备')),
    );
    expect(deviceLabel.style?.fontWeight, FontWeight.w500);
    final homeIconRect = tester.getRect(homeIcon);
    final homeLabelRect = tester.getRect(homeLabelFinder);
    expect(
      homeLabelRect.top - homeIconRect.bottom,
      closeTo(AppSpacing.xs, 0.5),
      reason: 'the icon and label are 4 pt apart',
    );

    // Symmetric vertical spacing: 8 pt above the icon and 8 pt below the
    // 2 pt indicator, so the 60 pt bar keeps the 52 pt item block centred.
    expect(
      tester.getTopLeft(homeIcon).dy,
      closeTo(tester.getTopLeft(bar).dy + AppSpacing.sm, 0.5),
    );
    final indicator = find.byKey(const ValueKey('active-tab-indicator'));
    expect(tester.getSize(indicator).width, 22);
    expect(tester.getSize(indicator).height, 2);
    expect(
      tester.getTopLeft(indicator).dy - homeLabelRect.bottom,
      closeTo(AppSpacing.xs, 0.5),
      reason: 'the label and indicator are 4 pt apart',
    );
    expect(
      tester.getBottomLeft(indicator).dy,
      closeTo(tester.getBottomLeft(bar).dy - AppSpacing.sm, 0.5),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('the 64 pt rail stacks 56 pt items and a 36 pt record entry', (
    tester,
  ) async {
    await pumpShell(tester, const Size(1024, 760));

    final rail = find.byKey(const ValueKey('app-navigation-rail'));
    expect(tester.getSize(rail).width, AppLayout.railWidth);

    final home = tester.getRect(find.byKey(navHome));
    final device = tester.getRect(find.byKey(navDevice));
    final settings = tester.getRect(find.byKey(navSettings));
    // The rail opens with one 8 pt gap and stacks 56 pt targets 4 pt apart.
    // Each target spans the whole 64 pt column, so the selected fill and its
    // 3 pt accent bar meet the rail's leading edge and the hit area is 64 pt
    // wide instead of a centred ~26 pt pill.
    expect(home.top, AppSpacing.sm);
    expect(home.height, 56);
    expect(home.left, 0);
    expect(home.width, AppLayout.railWidth);
    expect(tester.getCenter(find.byKey(navHome)).dx, closeTo(32, 0.5));
    expect(device.top - home.bottom, AppSpacing.xs);
    expect(settings.top - device.bottom, AppSpacing.xs);

    // The selected surface, its 3 pt accent bar and the tap target all fill
    // the item's full-width rect.
    final selectedMaterial = find.descendant(
      of: find.byKey(navHome),
      matching: find.byType(Material),
    );
    expect(tester.getRect(selectedMaterial), home);
    expect(
      tester.widget<Material>(selectedMaterial).color,
      AppColors.accentSoft,
    );
    final selectionShape = find.descendant(
      of: find.byKey(navHome),
      matching: find.byType(AnimatedContainer),
    );
    expect(tester.getRect(selectionShape), home);
    final selectionBorder =
        (tester.widget<AnimatedContainer>(selectionShape).decoration
                    as BoxDecoration)
                .border
            as Border;
    expect(selectionBorder.left.width, 3);
    expect(selectionBorder.left.color, AppColors.accent);
    final hitTarget = find.descendant(
      of: find.byKey(navHome),
      matching: find.byType(InkWell),
    );
    expect(tester.getRect(hitTarget), home);

    final icon = find.descendant(
      of: find.byKey(navHome),
      matching: find.byType(Icon),
    );
    expect(tester.widget<Icon>(icon).size, 20);
    final labelFinder = find.descendant(
      of: find.byKey(navHome),
      matching: find.text('首页'),
    );
    final label = tester.widget<Text>(labelFinder);
    expect(label.style?.fontSize, AppType.meta.fontSize);
    // 20 pt icon + 4 + 14 pt label = 38, centred in the 56 pt target (9 pt).
    expect(
      tester.getTopLeft(icon).dy,
      closeTo(home.top + 9, 0.5),
    );
    expect(
      tester.getTopLeft(labelFinder).dy - tester.getBottomLeft(icon).dy,
      closeTo(AppSpacing.xs, 0.5),
      reason: 'the rail icon and label are 4 pt apart',
    );

    final record = find.byKey(const ValueKey('rail-record-control'));
    expect(tester.getSize(record), const Size.square(36));
    expect(tester.getBottomLeft(record).dy, closeTo(760 - AppSpacing.lg, 0.5));
    expect(tester.getCenter(record).dx, closeTo(32, 0.5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('the 200 pt sidebar insets 36 pt rows by 8 and ends at 192', (
    tester,
  ) async {
    await pumpShell(tester, const Size(1180, 760));

    final sidebar = find.byKey(const ValueKey('app-sidebar'));
    expect(tester.getSize(sidebar).width, AppLayout.sidebarWidth);

    // The navigation list has 8 pt horizontal padding, so a row spans
    // 8 .. 192 and the trailing edge never touches the sidebar edge.
    final homeMaterial = find.descendant(
      of: find.byKey(navHome),
      matching: find.byType(Material),
    );
    final deviceMaterial = find.descendant(
      of: find.byKey(navDevice),
      matching: find.byType(Material),
    );
    final home = tester.getRect(homeMaterial);
    final device = tester.getRect(deviceMaterial);
    expect(home.left, AppSpacing.sm);
    expect(home.right, AppLayout.sidebarWidth - AppSpacing.sm);
    expect(home.height, AppLayout.navItemMinHeight);
    expect(device.top - home.bottom, AppSpacing.xs);

    final icon = find.descendant(
      of: find.byKey(navHome),
      matching: find.byType(Icon),
    );
    expect(tester.widget<Icon>(icon).size, 18);
    final label = tester.widget<Text>(
      find.descendant(of: find.byKey(navHome), matching: find.text('首页')),
    );
    expect(label.style?.fontSize, AppType.rowTitle.fontSize);

    // Header brand and the bottom device card share the same 16 pt rail; the
    // card owns the last 56 pt of the column with one hairline.
    final brandIcon = find.descendant(
      of: sidebar,
      matching: find.byIcon(Icons.graphic_eq_rounded),
    );
    expect(tester.getTopLeft(brandIcon).dx, AppSpacing.lg);
    final brand = find.descendant(of: sidebar, matching: find.text('录音豆'));
    // 18 pt glyph + 8 pt gap: the wordmark starts one icon slot in.
    expect(tester.getTopLeft(brand).dx, AppSpacing.lg + 18 + AppSpacing.sm);
    final card = find.descendant(
      of: sidebar,
      matching: find.byWidgetPredicate(
        (widget) => widget is Container && widget.constraints?.minHeight == 56,
      ),
    );
    expect(card, findsOneWidget);
    final cardRect = tester.getRect(card);
    expect(cardRect.height, 56);
    expect(cardRect.width, AppLayout.sidebarWidth);
    expect(cardRect.bottom, 760);
    final cardDecoration =
        tester.widget<Container>(card).decoration! as BoxDecoration;
    final cardBorder = cardDecoration.border! as Border;
    expect(cardBorder.top.width, 1);
    expect(cardBorder.top.color, AppColors.border);
    final cardName = find.descendant(
      of: card,
      matching: find.text('未连接设备'),
    );
    final cardBattery = find.descendant(
      of: card,
      matching: find.text('未连接'),
    );
    expect(cardName, findsOneWidget);
    expect(cardBattery, findsOneWidget);
    expect(
      tester.getTopLeft(cardBattery).dy - tester.getBottomLeft(cardName).dy,
      closeTo(AppSpacing.xs, 0.5),
      reason: 'the device card name and battery line are 4 pt apart',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('the selected tab survives sidebar -> rail -> bottom swaps', (
    tester,
  ) async {
    await pumpShell(tester, const Size(1180, 760));
    await tester.tap(find.byKey(navDevice));
    await tester.pumpAndSettle();
    expect(find.byType(DeviceScreen), findsOneWidget);
    expect(navSelected(tester, navDevice), isTrue);

    tester.view.physicalSize = const Size(1024, 760);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('app-navigation-rail')), findsOneWidget);
    expect(navSelected(tester, navDevice), isTrue);
    expect(navIconColor(tester, navDevice), AppColors.accent);

    tester.view.physicalSize = const Size(760, 760);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('bottom-navigation-bar')), findsOneWidget);
    expect(navSelected(tester, navDevice), isTrue);
    expect(
      indicatorCenterX(tester),
      closeTo(tester.getCenter(navLabel(navDevice, '设备')).dx, 1),
    );
    expect(find.byType(DeviceScreen), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('every navigation item paints a 2 px focus ring', (tester) async {
    final handle = tester.ensureSemantics();

    for (final (name, size, _) in modes) {
      await pumpShell(tester, size);

      // Each item declares one labelled, selectable button. The nested
      // Navigator used to scope rail/sidebar items out of the computed tree;
      // the shell now wraps it in an explicit semantics container, so every
      // form must expose the same reachable button node.
      final semantics = navItemSemantics(tester, navHome);
      expect(semantics.properties.label, '首页');
      expect(semantics.properties.button, isTrue);
      expect(semantics.properties.selected, isTrue);

      final data = tester
          .getSemantics(
            find.descendant(
              of: find.byKey(navHome),
              matching: find.byWidgetPredicate(
                (widget) =>
                    widget is Semantics &&
                    widget.properties.button == true &&
                    widget.properties.label != null,
              ),
            ),
          )
          .getSemanticsData();
      expect(data.label, contains('首页'));
      expect(data.flagsCollection.isButton, isTrue);
      expect(data.flagsCollection.isSelected, Tristate.isTrue);

      // And the accessibility traversal must actually reach all three items,
      // with the visible Text excluded so labels are not duplicated.
      final traversalLabels = tester.semantics
          .simulatedAccessibilityTraversal()
          .map((node) => node.getSemanticsData().label)
          .toList();
      for (final label in navLabels.values) {
        expect(
          traversalLabels,
          contains(label),
          reason: '$name navigation must expose $label to assistive tech',
        );
      }

      final ringFinder = find.descendant(
        of: find.byKey(navHome),
        matching: find.byType(AppFocusRing),
      );
      expect(
        ringFinder,
        findsOneWidget,
        reason: '$name nav items must use the shared focus ring',
      );
      expect(tester.widget<AppFocusRing>(ringFinder).focused, isFalse);

      final inkFinder = find.descendant(
        of: find.byKey(navHome),
        matching: find.byType(InkWell),
      );
      expect(inkFinder, findsOneWidget);
      tester.widget<InkWell>(inkFinder).onFocusChange!(true);
      await tester.pumpAndSettle();

      expect(tester.widget<AppFocusRing>(ringFinder).focused, isTrue);
      final paintedRings = tester
          .widgetList<DecoratedBox>(
            find.descendant(
              of: find.byKey(navHome),
              matching: find.byType(DecoratedBox),
            ),
          )
          .where((box) {
            final decoration = box.decoration;
            if (decoration is! BoxDecoration) return false;
            final border = decoration.border;
            return border is Border &&
                border.top.width == 2 &&
                border.top.color == AppColors.focus;
          });
      expect(
        paintedRings,
        hasLength(1),
        reason: '$name focus ring must be a 2 px AppColors.focus border',
      );
    }
    handle.dispose();
  });

  testWidgets('the sidebar shows owner-scoped battery only while connected', (
    tester,
  ) async {
    final c = _TestController()
      // A stale snapshot survives a disconnect; it must not be presented as a
      // current battery, and an owner mismatch must not leak it either.
      ..lastKnownInfo = DeviceInfoModel(battery: 90, boxBattery: 80)
      ..lastKnownDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -60,
        isD3200: true,
      );
    await pumpShell(tester, const Size(1180, 760), controller: c);

    final sidebar = find.byKey(const ValueKey('app-sidebar'));
    Finder inSidebar(Finder finder) =>
        find.descendant(of: sidebar, matching: finder);

    // Offline: status pill and device card both say so, no battery.
    expect(inSidebar(find.text('未连接')), findsOneWidget);
    expect(inSidebar(find.text('上次连接')), findsOneWidget);
    expect(inSidebar(find.text('90%')), findsNothing);
    expect(inSidebar(find.textContaining('麦克风')), findsNothing);

    // Connected with the owner's info: mic and case batteries are labelled.
    final longName = List.filled(6, '超长设备名称').join();
    c
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: longName,
        rssi: -40,
        isD3200: true,
      )
      ..infoValue = DeviceInfoModel(battery: 82, boxBattery: 64)
      ..infoOwnerId = 'A'
      ..notifyListeners();
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(inSidebar(find.text('已连接')), findsOneWidget);
    expect(inSidebar(find.text('82%')), findsOneWidget);
    expect(inSidebar(find.text('麦克风 82% · 充电盒 64%')), findsOneWidget);
    expect(inSidebar(find.text('上次连接')), findsNothing);
    final nameParagraph = tester.renderObject<RenderParagraph>(
      inSidebar(find.text(longName)),
    );
    expect(
      nameParagraph.didExceedMaxLines,
      isTrue,
      reason: 'a long device name ellipsizes inside the 200 pt sidebar',
    );

    // Another device's packet must not become this card's battery.
    c
      ..infoOwnerId = 'B'
      ..notifyListeners();
    await tester.pump();
    expect(inSidebar(find.text('读取中…')), findsOneWidget);
    expect(inSidebar(find.text('82%')), findsNothing);
    expect(inSidebar(find.textContaining('麦克风 82')), findsNothing);

    // No remembered unit: the card never claims a previous connection.
    c
      ..connected = false
      ..activeDevice = null
      ..lastKnownDevice = null
      ..notifyListeners();
    await tester.pump();
    expect(inSidebar(find.text('未连接设备')), findsOneWidget);
    expect(inSidebar(find.text('未连接')), findsNWidgets(2));
    expect(inSidebar(find.text('读取中…')), findsNothing);
    expect(inSidebar(find.text('上次连接')), findsNothing);
  });

  testWidgets('sidebar rows grow with 2x text instead of clipping', (
    tester,
  ) async {
    // Connected with an owner-scoped battery is the widest status pill: at 2x
    // it must wrap (not overflow) inside the 200 pt sidebar.
    final c = _TestController()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        isD3200: true,
      )
      ..infoValue = DeviceInfoModel(battery: 82, boxBattery: 64)
      ..infoOwnerId = 'A';
    await pumpShell(tester, const Size(1180, 760), scale: 2, controller: c);

    expect(tester.takeException(), isNull);
    final sidebar = find.byKey(const ValueKey('app-sidebar'));
    expect(
      find.descendant(of: sidebar, matching: find.text('已连接')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: sidebar, matching: find.text('82%')),
      findsOneWidget,
    );
    for (final key in navKeys) {
      final labelFinder = find.descendant(
        of: sidebar,
        matching: find.text(navLabels[key]!),
      );
      expect(labelFinder, findsOneWidget);
      final paragraph = tester.renderObject<RenderParagraph>(labelFinder);
      expect(
        paragraph.didExceedMaxLines,
        isFalse,
        reason: '${navLabels[key]} must stay on one line at 2x',
      );
      expect(
        tester.getSize(find.byKey(key)).height,
        greaterThan(AppLayout.navItemMinHeight),
        reason: 'the row must grow past the 36 pt minimum for 2x text',
      );
    }
  });

  testWidgets('the bottom bar keeps every label at 2x on 320 pt', (
    tester,
  ) async {
    await pumpShell(tester, const Size(320, 740), scale: 2);

    expect(tester.takeException(), isNull);
    final bar = find.byKey(const ValueKey('bottom-navigation-bar'));
    expect(
      tester.getSize(bar).height,
      greaterThanOrEqualTo(AppLayout.bottomNavHeight),
    );
    for (final key in navKeys) {
      final label = navLabels[key]!;
      final labelFinder = find.descendant(of: bar, matching: find.text(label));
      expect(labelFinder, findsOneWidget);
      final paragraph = tester.renderObject<RenderParagraph>(labelFinder);
      expect(
        paragraph.didExceedMaxLines,
        isFalse,
        reason: '$label must stay on one line at 2x in a 320 pt window',
      );
      expect(
        find.descendant(of: find.byKey(key), matching: find.text(label)),
        findsOneWidget,
      );
    }
    final indicator = find.byKey(const ValueKey('active-tab-indicator'));
    expect(indicator, findsOneWidget);
    expect(
      tester.getCenter(indicator).dx,
      closeTo(tester.getCenter(navLabel(navHome, '首页')).dx, 1),
    );
    expect(
      tester.getTopLeft(indicator).dy,
      greaterThanOrEqualTo(tester.getBottomLeft(navLabel(navHome, '首页')).dy),
    );
  });

  testWidgets('wide navigation leaves a detail route before switching tabs', (
    tester,
  ) async {
    await pumpShell(tester, const Size(1180, 760));

    final homeContext = tester.element(find.byType(HomeScreen));
    Navigator.of(homeContext).push(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('detail-route')),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('detail-route'), findsOneWidget);

    await tester.tap(find.byKey(navSettings));
    await tester.pumpAndSettle();

    expect(find.text('detail-route'), findsNothing);
    expect(find.byType(SettingsScreen), findsOneWidget);
  });
}

/// The explicit button [Semantics] owned by one navigation item.
Semantics navItemSemantics(WidgetTester tester, Key key) {
  final finder = find.descendant(
    of: find.byKey(key),
    matching: find.byWidgetPredicate(
      (widget) =>
          widget is Semantics &&
          widget.properties.button == true &&
          widget.properties.label != null,
    ),
  );
  expect(finder, findsOneWidget, reason: '$key owns one button Semantics');
  return tester.widget<Semantics>(finder);
}

bool? navSelected(WidgetTester tester, Key key) =>
    navItemSemantics(tester, key).properties.selected;

Finder navLabel(Key key, String label) =>
    find.descendant(of: find.byKey(key), matching: find.text(label));

double indicatorCenterX(WidgetTester tester) =>
    tester.getCenter(find.byKey(const ValueKey('active-tab-indicator'))).dx;

Color? navIconColor(WidgetTester tester, Key key) {
  final finder = find.descendant(
    of: find.byKey(key),
    matching: find.byType(Icon),
  );
  expect(finder, findsOneWidget);
  return tester.widget<Icon>(finder).color;
}

Color? navSurfaceColor(WidgetTester tester, Key key) {
  final finder = find.descendant(
    of: find.byKey(key),
    matching: find.byType(Material),
  );
  expect(finder, findsOneWidget);
  return tester.widget<Material>(finder).color;
}

BorderSide? leadingAccentBar(WidgetTester tester, Key key) {
  final containers = tester.widgetList<AnimatedContainer>(
    find.descendant(
      of: find.byKey(key),
      matching: find.byType(AnimatedContainer),
    ),
  );
  for (final container in containers) {
    final decoration = container.decoration;
    if (decoration is! BoxDecoration || decoration.border is! Border) continue;
    final border = decoration.border! as Border;
    if (border.left.width == 3) return border.left;
  }
  return null;
}

class _TestController extends RecorderController {
  _TestController() : super(loadPersistedState: false);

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
