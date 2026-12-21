// Shell navigation localization across all three responsive forms:
// AppBottomNav (bottom), AppNavigationRail (rail) and AppSidebar (sidebar)
// render the active locale's nav labels, brand and device status.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/device_screen.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/framework_test_controller.dart';
import '../support/localized_app.dart';
import '../support/settings_surface_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  Future<void> pumpShell(
    WidgetTester tester,
    FrameworkTestController controller, {
    required AppLocale locale,
    required Size size,
  }) async {
    // Unmount the previous tree so the nested shell Navigator does not keep
    // a route or selection from the other locale's run.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await pumpLocalized(
      tester,
      const AppShell(),
      locale: locale,
      size: size,
      theme: AppTheme.light,
      controller: controller,
    );
    await tester.pumpAndSettle();
  }

  const navHome = ValueKey('nav-home');
  const navDevice = ValueKey('nav-device');
  const navSettings = ValueKey('nav-settings');

  void expectNavLabels(
    WidgetTester tester,
    Finder container,
    AppLocalizations l,
  ) {
    for (final (key, label) in [
      (navHome, l.navHome),
      (navDevice, l.navDevice),
      (navSettings, l.navSettings),
    ]) {
      final item = find.descendant(
        of: container,
        matching: find.byKey(key),
      );
      expect(item, findsOneWidget, reason: '$key in ${l.localeName}');
      expect(
        find.descendant(of: item, matching: find.text(label)),
        findsOneWidget,
        reason: '$key label ${l.localeName}',
      );
    }
  }

  for (final (name, size, containerKey) in [
    ('bottom', const Size(800, 900), const ValueKey('bottom-navigation-bar')),
    ('rail', const Size(1024, 760), const ValueKey('app-navigation-rail')),
    ('sidebar', const Size(1180, 760), const ValueKey('app-sidebar')),
  ]) {
    testWidgets('$name navigation renders zh and en labels', (tester) async {
      final c = FrameworkTestController();
      addTearDown(c.dispose);

      await pumpShell(tester, c, locale: AppLocale.zh, size: size);
      final container = find.byKey(containerKey);
      expect(container, findsOneWidget, reason: name);
      expectNavLabels(tester, container, zh);
      expect(
        find.descendant(of: container, matching: find.text(en.navHome)),
        findsNothing,
      );

      await pumpShell(tester, c, locale: AppLocale.en, size: size);
      expect(container, findsOneWidget, reason: name);
      expectNavLabels(tester, container, en);
      expect(
        find.descendant(of: container, matching: find.text(zh.navHome)),
        findsNothing,
      );
      expect(
        find.descendant(of: container, matching: find.text(zh.navDevice)),
        findsNothing,
      );
      expect(
        find.descendant(of: container, matching: find.text(zh.navSettings)),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('sidebar header and device card follow zh and en', (tester) async {
    final c = FrameworkTestController();
    addTearDown(c.dispose);
    final sidebar = find.byKey(const ValueKey('app-sidebar'));

    await pumpShell(tester, c, locale: AppLocale.zh, size: const Size(1180, 760));
    expect(find.descendant(of: sidebar, matching: find.text(zh.navBrand)), findsOneWidget);
    expect(
      find.descendant(of: sidebar, matching: find.text(zh.menuStateDisconnected)),
      findsNWidgets(2),
      reason: 'header status and device card both read disconnected',
    );
    expect(
      find.descendant(of: sidebar, matching: find.text(zh.commonNoDeviceConnected)),
      findsOneWidget,
    );

    await pumpShell(tester, c, locale: AppLocale.en, size: const Size(1180, 760));
    expect(find.descendant(of: sidebar, matching: find.text(en.navBrand)), findsOneWidget);
    expect(
      find.descendant(of: sidebar, matching: find.text(en.menuStateDisconnected)),
      findsNWidgets(2),
    );
    expect(
      find.descendant(of: sidebar, matching: find.text(en.commonNoDeviceConnected)),
      findsOneWidget,
    );
    expect(find.descendant(of: sidebar, matching: find.text(zh.navBrand)), findsNothing);
    expect(
      find.descendant(of: sidebar, matching: find.text(zh.commonNoDeviceConnected)),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('rail record control tooltip follows the active locale', (
    tester,
  ) async {
    final c = FrameworkTestController();
    addTearDown(c.dispose);

    await pumpShell(tester, c, locale: AppLocale.en, size: const Size(1024, 760));
    final rail = find.byKey(const ValueKey('app-navigation-rail'));
    expect(
      find.descendant(of: rail, matching: find.byTooltip(en.menuStartRecording)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: rail, matching: find.byTooltip(zh.menuStartRecording)),
      findsNothing,
    );

    await pumpShell(tester, c, locale: AppLocale.zh, size: const Size(1024, 760));
    expect(
      find.descendant(of: rail, matching: find.byTooltip(zh.menuStartRecording)),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('shell navigation switches pages and renders English page copy', (
    tester,
  ) async {
    final c = FrameworkTestController();
    addTearDown(c.dispose);
    await pumpShell(tester, c, locale: AppLocale.en, size: const Size(800, 900));

    final nav = find.byKey(const ValueKey('bottom-navigation-bar'));
    await tester.tap(find.descendant(of: nav, matching: find.byKey(navDevice)));
    await tester.pumpAndSettle();
    expect(find.byType(DeviceScreen), findsOneWidget);
    expect(find.text(en.navDevice), findsWidgets);

    await tester.tap(find.descendant(of: nav, matching: find.byKey(navSettings)));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsScreen), findsOneWidget);
    expect(find.text(en.settingsPageTitle), findsOneWidget);

    await tester.tap(find.descendant(of: nav, matching: find.byKey(navHome)));
    await tester.pumpAndSettle();
    expect(find.text(en.homeWorkbenchTitle), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
