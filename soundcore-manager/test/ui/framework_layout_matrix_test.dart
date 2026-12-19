import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/framework_test_controller.dart';
import '../support/settings_surface_isolation.dart';

Future<void> _pumpShell(
  WidgetTester tester,
  FrameworkTestController controller, {
  required Size size,
  required double scale,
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
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: const AppShell(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Material _nearestMaterial(WidgetTester tester, Finder finder) {
  Material? result;
  tester.element(finder).visitAncestorElements((element) {
    final widget = element.widget;
    if (widget is Material) {
      result = widget;
      return false;
    }
    return true;
  });
  return result!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  const scenarios = <(String, Size, double)>[
    ('320x740@2x', Size(320, 740), 2),
    ('390x844@2x', Size(390, 844), 2),
    ('520x720', Size(520, 720), 1),
    ('720x560', Size(720, 560), 1),
    ('720x560@2x', Size(720, 560), 2),
    ('899x560', Size(899, 560), 1),
    ('899x560@2x', Size(899, 560), 2),
    ('900x560', Size(900, 560), 1),
    ('900x560@2x', Size(900, 560), 2),
    ('1119x560', Size(1119, 560), 1),
    ('1119x560@2x', Size(1119, 560), 2),
    ('1120x560', Size(1120, 560), 1),
    ('1120x560@2x', Size(1120, 560), 2),
  ];

  testWidgets('layout matrix stays overflow-free in the empty state', (
    tester,
  ) async {
    for (final (name, size, scale) in scenarios) {
      final c = FrameworkTestController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: size, scale: scale);
      expect(tester.takeException(), isNull, reason: name);

      final mode = AppBreakpoints.navigationModeFor(size.width);
      expect(
        find.byKey(const ValueKey('app-sidebar')),
        mode == AppNavigationMode.sidebar ? findsOneWidget : findsNothing,
        reason: name,
      );
      expect(
        find.byKey(const ValueKey('app-navigation-rail')),
        mode == AppNavigationMode.rail ? findsOneWidget : findsNothing,
        reason: name,
      );
      expect(
        find.byKey(const ValueKey('bottom-navigation-bar')),
        mode == AppNavigationMode.bottom ? findsOneWidget : findsNothing,
        reason: name,
      );
      for (final key in const ['nav-home', 'nav-device', 'nav-settings']) {
        expect(find.byKey(ValueKey(key)), findsOneWidget, reason: '$name $key');
      }

      expect(
        tester.getSize(find.byKey(const ValueKey('workbench-header'))).height,
        68,
        reason: '$name header height',
      );

      if (mode == AppNavigationMode.bottom) {
        expect(
          tester.getSize(find.byKey(const ValueKey('bottom-navigation-bar'))).height,
          greaterThanOrEqualTo(AppLayout.bottomNavHeight),
          reason: name,
        );
      } else {
        expect(
          tester.getSize(find.byKey(const ValueKey('workbench-list-pane'))).width,
          AppLayout.listWidth,
          reason: name,
        );
        expect(
          tester.getSize(find.byKey(const ValueKey('workbench-detail-pane'))).width,
          greaterThanOrEqualTo(AppLayout.detailMinWidth),
          reason: name,
        );
        expect(
          find.byKey(const ValueKey('workbench-pane-divider')),
          findsOneWidget,
          reason: name,
        );
      }
    }
  });

  testWidgets('layout matrix keeps the combined dock stable', (tester) async {
    for (final (name, size, scale) in scenarios) {
      final c = FrameworkTestController()
        ..connected = true
        ..activeDevice = ScannedDevice(
          id: 'A',
          name: 'soundcore Work',
          rssi: -40,
          isD3200: true,
        )
        ..playingPath = '/tmp/1783917051_音频.opus'
        ..showTake(live: true);
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: size, scale: scale);
      expect(tester.takeException(), isNull, reason: '$name initial');

      final mode = AppBreakpoints.navigationModeFor(size.width);
      if (mode == AppNavigationMode.bottom) {
        final bar = find.byKey(const ValueKey('active-recording-bar'));
        final player = find.byKey(const ValueKey('compact-player'));
        final nav = find.byKey(const ValueKey('bottom-navigation-bar'));
        expect(bar, findsOneWidget, reason: name);
        expect(player, findsOneWidget, reason: name);
        expect(nav, findsOneWidget, reason: name);
        expect(
          identical(_nearestMaterial(tester, bar), _nearestMaterial(tester, nav)),
          isTrue,
          reason: '$name dock rows share one surface',
        );
        expect(
          identical(
            _nearestMaterial(tester, player),
            _nearestMaterial(tester, nav),
          ),
          isTrue,
          reason: '$name compact player shares the dock surface',
        );
      } else {
        // Wide/medium Home embeds the live take in the detail pane, so open
        // Device to keep the shared active bar and compact player visible.
        await tester.tap(find.byKey(const ValueKey('nav-device')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('active-recording-bar')),
          findsOneWidget,
          reason: name,
        );
        expect(
          find.byKey(const ValueKey('compact-player')),
          findsOneWidget,
          reason: name,
        );
        expect(
          find.byKey(const ValueKey('bottom-navigation-bar')),
          findsNothing,
          reason: name,
        );
      }
      expect(tester.takeException(), isNull, reason: '$name combined');
    }
  });
}
