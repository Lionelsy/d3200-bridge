// WindowDragArea & macOS titlebar clearance / NotificationBannerHost regression
// tests (Items 1 & 3):
//   * MethodChannelWindowPreferencesService.startWindowDrag / titlebarDoubleClick
//     channel contract and graceful fallbacks;
//   * WindowDragArea triggers drag/double-click on macOS while keeping child
//     interactive buttons clickable;
//   * AppShell (wide/medium/narrow) and RecordingDetailScreen expose draggable
//     titlebar surfaces wired to soundcore/window;
//   * AppLayout.railWidth clears macOS traffic lights (80 pt > 69 pt) and
//     NotificationBannerHost sits below AppLayout.titlebarClearance on macOS.

import 'package:anker_recorder/platform/window_preferences_service.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/home/notification_banner.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/ui/widgets/window_drag_area.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/notification_isolation.dart';
import '../support/settings_surface_isolation.dart';

const MethodChannel _windowChannel = MethodChannel(
  MethodChannelWindowPreferencesService.channelName,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installNotificationIsolation();
    installSettingsSurfaceIsolation();
    WindowPreferencesService.debugResetInstance();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_windowChannel, null);
    WindowPreferencesService.debugResetInstance();
    clearSettingsSurfaceIsolation();
    clearNotificationIsolation();
  });

  group('MethodChannelWindowPreferencesService window drag & double-click', () {
    test('invokes startWindowDrag and titlebarDoubleClick on macOS', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final methods = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_windowChannel, (call) async {
            methods.add(call.method);
            return true;
          });

      final service = MethodChannelWindowPreferencesService();
      expect(await service.startWindowDrag(), isTrue);
      expect(await service.titlebarDoubleClick(), isTrue);
      expect(methods, const <String>[
        MethodChannelWindowPreferencesService.startWindowDragMethod,
        MethodChannelWindowPreferencesService.titlebarDoubleClickMethod,
      ]);
    });

    test('returns false on MissingPluginException and PlatformException', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final service = MethodChannelWindowPreferencesService();

      // No mock handler -> MissingPluginException.
      expect(await service.startWindowDrag(), isFalse);
      expect(await service.titlebarDoubleClick(), isFalse);

      // PlatformException -> graceful false.
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_windowChannel, (call) async {
            throw PlatformException(code: 'NO_WINDOW', message: 'missing');
          });
      expect(await service.startWindowDrag(), isFalse);
      expect(await service.titlebarDoubleClick(), isFalse);
    });
  });

  group('WindowDragArea widget', () {
    testWidgets(
      'triggers startWindowDrag on drag and titlebarDoubleClick on double-tap without blocking child buttons',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final methods = <String>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_windowChannel, (call) async {
              methods.add(call.method);
              return true;
            });

        var buttonTaps = 0;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light,
            home: Scaffold(
              body: WindowDragArea(
                key: const ValueKey('test-drag-area'),
                child: SizedBox(
                  width: 300,
                  height: 48,
                  child: Row(
                    children: [
                      const Expanded(child: SizedBox.expand()),
                      TextButton(
                        key: const ValueKey('test-child-button'),
                        onPressed: () => buttonTaps++,
                        child: const Text('Click'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );

        // Interactive child button stays clickable.
        await tester.tap(find.byKey(const ValueKey('test-child-button')));
        await tester.pump();
        expect(buttonTaps, 1);

        // Drag on empty strip triggers startWindowDrag.
        final emptyPoint = tester.getTopLeft(
          find.byKey(const ValueKey('test-drag-area')),
        ) + const Offset(20, 24);
        await tester.dragFrom(emptyPoint, const Offset(40, 0));
        await tester.pumpAndSettle();
        expect(methods, contains('startWindowDrag'));

        // Double-tap on empty strip triggers titlebarDoubleClick.
        methods.clear();
        await tester.tapAt(emptyPoint);
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tapAt(emptyPoint);
        await tester.pumpAndSettle();
        expect(methods, contains('titlebarDoubleClick'));
      },
    );
  });

  group('AppShell & RecordingDetailScreen titlebar drag and traffic lights', () {
    Future<RecorderController> pumpShell(
      WidgetTester tester,
      Size size,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final controller = RecorderController(loadPersistedState: false);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        ChangeNotifierProvider<RecorderController>.value(
          value: controller,
          child: MaterialApp(
            key: ValueKey('shell-${size.width.toInt()}'),
            theme: AppTheme.light,
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: child!,
            ),
            home: const AppShell(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return controller;
    }

    testWidgets(
      'AppShell exposes WindowDragArea across wide/medium/narrow and offsets NotificationBannerHost below titlebar on macOS',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final methods = <String>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_windowChannel, (call) async {
              methods.add(call.method);
              return true;
            });

        // Wide (1200x760): sidebar + workbench header drag areas + banner below titlebar.
        await pumpShell(tester, const Size(1200, 760));
        expect(
          find.byKey(const ValueKey('window-drag-sidebar')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('window-drag-workbench-header')),
          findsOneWidget,
        );
        final wideBannerRect = tester.getRect(
          find.byType(NotificationBannerHost),
        );
        expect(wideBannerRect.top, AppLayout.titlebarClearance);
        expect(wideBannerRect.top, greaterThanOrEqualTo(32));

        // Drag sidebar header -> startWindowDrag; double-tap -> titlebarDoubleClick.
        final sidebarDragCenter = tester.getCenter(
          find.byKey(const ValueKey('window-drag-sidebar')),
        );
        await tester.dragFrom(sidebarDragCenter, const Offset(30, 0));
        await tester.pumpAndSettle();
        expect(methods, contains('startWindowDrag'));
        methods.clear();
        await tester.tapAt(sidebarDragCenter);
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tapAt(sidebarDragCenter);
        await tester.pumpAndSettle();
        expect(methods, contains('titlebarDoubleClick'));

        // Interactive nav remains clickable -> Settings page exposes page AppBar drag area.
        await tester.tap(find.byKey(const ValueKey('nav-settings')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('window-drag-page-appbar')),
          findsOneWidget,
        );

        // Medium (900x760): 80 pt rail clears macOS traffic lights (x=9..69) + drag area + banner offset.
        await pumpShell(tester, const Size(900, 760));
        final rail = find.byKey(const ValueKey('app-navigation-rail'));
        expect(tester.getSize(rail).width, 80);
        expect(tester.getSize(rail).width, greaterThan(69));
        expect(find.byKey(const ValueKey('window-drag-rail')), findsOneWidget);
        expect(
          tester.getRect(find.byType(NotificationBannerHost)).top,
          AppLayout.titlebarClearance,
        );
        expect(tester.takeException(), isNull);

        // Narrow (420x760): narrow titlebar drag spacer + banner offset below traffic lights.
        await pumpShell(tester, const Size(420, 760));
        expect(
          find.byKey(const ValueKey('window-drag-narrow-home')),
          findsOneWidget,
        );
        expect(
          tester.getRect(find.byType(NotificationBannerHost)).top,
          AppLayout.titlebarClearance,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'RecordingDetailScreen exposes WindowDragArea on embedded and standalone headers without blocking actions',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final methods = <String>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_windowChannel, (call) async {
              methods.add(call.method);
              return true;
            });

        const reference = RecordingReference(fileId: 101, path: '/tmp/101.wav');
        final controller = RecorderController(loadPersistedState: false);
        addTearDown(controller.dispose);

        // Embedded header.
        await tester.pumpWidget(
          ChangeNotifierProvider<RecorderController>.value(
            value: controller,
            child: MaterialApp(
              theme: AppTheme.light,
              home: const Scaffold(
                body: RecordingDetailScreen(
                  reference: reference,
                  embedded: true,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final embeddedHeader = find.byKey(
          const ValueKey('window-drag-detail-header'),
        );
        expect(embeddedHeader, findsOneWidget);
        await tester.dragFrom(
          tester.getCenter(embeddedHeader),
          const Offset(30, 0),
        );
        await tester.pumpAndSettle();
        expect(methods, contains('startWindowDrag'));

        // Standalone AppBar.
        methods.clear();
        await tester.pumpWidget(
          ChangeNotifierProvider<RecorderController>.value(
            value: controller,
            child: MaterialApp(
              theme: AppTheme.light,
              home: const RecordingDetailScreen(reference: reference),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final standaloneBar = find.byKey(
          const ValueKey('window-drag-detail-appbar'),
        );
        expect(standaloneBar, findsOneWidget);
        final barPoint = tester.getCenter(standaloneBar);
        await tester.tapAt(barPoint);
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tapAt(barPoint);
        await tester.pumpAndSettle();
        expect(methods, contains('titlebarDoubleClick'));
        expect(tester.takeException(), isNull);
      },
    );
  });
}
