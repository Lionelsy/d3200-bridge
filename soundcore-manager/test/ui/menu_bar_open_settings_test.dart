// Menu-bar gear -> workbench Settings tab.
//
// The native popover sends `openSettings` over `soundcore/menubar`. The Dart
// handler forwards it to a `ShellNavigationRequests` notifier that the shell
// follows: it switches to the Settings tab (popping any open detail route),
// defers to the post-frame callback while a frame is being produced, and
// honours a request that arrived before the shell mounted.

import 'dart:io';

import 'package:anker_recorder/main.dart';
import 'package:anker_recorder/platform/app_shutdown.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/home_screen.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/framework_test_controller.dart';
import '../support/settings_surface_isolation.dart';

const _localPath = '/tmp/1783917052_meeting.wav';
const _localFileId = 1783917052;

class _NoopShutdownTarget implements ShutdownTarget {
  @override
  bool get isRecordingOrPaused => false;

  @override
  Future<void> stopRecording() async {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> leaveDeviceHotspot() async {}

  @override
  Future<bool> waitUntilStopped(Duration timeout) async => true;
}

AppShutdownCoordinator _coordinator() => AppShutdownCoordinator(
  target: _NoopShutdownTarget(),
  stopBridge: () async {},
);

Future<dynamic> Function(MethodCall call) _handler({
  void Function()? openSettings,
}) => buildMenuBarCallHandler(
  startRecording: () async {},
  pauseRecording: () async {},
  stopRecording: () async {},
  setAudioProfile: (_) {},
  shutdown: _coordinator(),
  openSettings: openSettings,
);

Future<FrameworkTestController> _pumpShell(
  WidgetTester tester, {
  ShellNavigationRequests? requests,
  Size size = const Size(1180, 760),
  void Function(FrameworkTestController controller)? seed,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final controller = FrameworkTestController();
  addTearDown(controller.dispose);
  seed?.call(controller);
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: controller,
      child: MaterialApp(
        theme: AppTheme.light,
        home: AppShell(requests: requests),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return controller;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  group('ShellNavigationRequests', () {
    test(
      'exposes the Settings tab index and bumps the revision on request',
      () {
        final requests = ShellNavigationRequests();
        addTearDown(requests.dispose);

        expect(ShellNavigationRequests.settingsTabIndex, 2);
        expect(requests.settingsRevision, 0);

        var notifications = 0;
        requests.addListener(() => notifications++);

        requests.openSettings();
        expect(requests.settingsRevision, 1);
        expect(notifications, 1);

        requests.openSettings();
        expect(requests.settingsRevision, 2);
        expect(notifications, 2);
      },
    );
  });

  group('menu bar openSettings arm', () {
    test('calls the callback and returns a Future<void>', () async {
      var opens = 0;
      final handler = _handler(openSettings: () => opens++);

      final reply = handler(const MethodCall('openSettings'));
      expect(reply, isA<Future<void>>());
      expect(opens, 1, reason: 'the callback runs synchronously in the arm');

      await reply;
      expect(opens, 1);
    });

    test('a throwing callback fails the returned future', () async {
      final handler = _handler(
        openSettings: () => throw StateError('openSettings failed'),
      );

      final reply = handler(const MethodCall('openSettings'));
      expect(reply, isA<Future<void>>());
      await expectLater(reply, throwsA(isA<StateError>()));
    });

    test('without a callback the arm is a resolving no-op', () async {
      final handler = _handler();

      final reply = handler(const MethodCall('openSettings'));
      expect(reply, isA<Future<void>>());
      await expectLater(reply, completes);
    });
  });

  group('AppShell navigation requests', () {
    testWidgets('switches from another tab to the Settings tab', (
      tester,
    ) async {
      final requests = ShellNavigationRequests();
      addTearDown(requests.dispose);
      await _pumpShell(tester, requests: requests);
      expect(find.byType(HomeScreen), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('nav-device')));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsNothing);
      expect(find.byType(HomeScreen), findsNothing);

      requests.openSettings();
      await tester.pumpAndSettle();

      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(find.byType(HomeScreen), findsNothing);
      expect(requests.settingsRevision, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a later request works again after the user leaves Settings', (
      tester,
    ) async {
      final requests = ShellNavigationRequests();
      addTearDown(requests.dispose);
      await _pumpShell(tester, requests: requests);

      requests.openSettings();
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('nav-home')));
      await tester.pumpAndSettle();
      expect(find.byType(HomeScreen), findsOneWidget);

      requests.openSettings();
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(requests.settingsRevision, 2);
      expect(tester.takeException(), isNull);
    });

    testWidgets('pops an open detail route when opening Settings', (
      tester,
    ) async {
      final requests = ShellNavigationRequests();
      addTearDown(requests.dispose);
      await _pumpShell(
        tester,
        requests: requests,
        size: const Size(390, 844),
        seed: (controller) {
          controller.exportedPaths.add(_localPath);
          controller.views['file:$_localFileId'] = RecordingViewData(
            reference: const RecordingReference(
              fileId: _localFileId,
              path: _localPath,
            ),
            path: _localPath,
            title: 'Meeting take',
            text: '',
          );
        },
      );

      await tester.tap(find.byKey(const ValueKey('recording-row-$_localPath')));
      await tester.pumpAndSettle();
      expect(find.byType(RecordingDetailScreen), findsOneWidget);

      requests.openSettings();
      await tester.pumpAndSettle();

      expect(find.byType(RecordingDetailScreen), findsNothing);
      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a request raised inside a frame is applied post-frame', (
      tester,
    ) async {
      final requests = ShellNavigationRequests();
      addTearDown(requests.dispose);
      final controller = FrameworkTestController();
      addTearDown(controller.dispose);
      tester.view.physicalSize = const Size(1180, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late StateSetter rebuildHarness;
      var fireDuringBuild = false;
      await tester.pumpWidget(
        ChangeNotifierProvider<RecorderController>.value(
          value: controller,
          child: MaterialApp(
            theme: AppTheme.light,
            home: StatefulBuilder(
              builder: (context, setState) {
                rebuildHarness = setState;
                if (fireDuringBuild) {
                  // Raised while the framework is in its persistentCallbacks
                  // phase: applying the tab synchronously here would call
                  // setState during build.
                  requests.openSettings();
                }
                return AppShell(requests: requests);
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(HomeScreen), findsOneWidget);

      fireDuringBuild = true;
      rebuildHarness(() {});
      await tester.pump();

      expect(
        tester.takeException(),
        isNull,
        reason: 'the in-frame request must not call setState during build',
      );
      expect(
        find.byType(HomeScreen),
        findsOneWidget,
        reason:
            'the tab switches through the post-frame callback, not mid-frame',
      );

      await tester.pump();
      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(find.byType(HomeScreen), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a request made before mount is honoured on mount', (
      tester,
    ) async {
      final requests = ShellNavigationRequests();
      addTearDown(requests.dispose);
      requests.openSettings();
      expect(requests.settingsRevision, 1);

      await _pumpShell(tester, requests: requests);

      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(find.byType(HomeScreen), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('no requests object keeps the shell on the Home tab', (
      tester,
    ) async {
      await _pumpShell(tester);

      expect(find.byType(HomeScreen), findsOneWidget);
      expect(find.byType(SettingsScreen), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a fresh requests object does not replay the old request', (
      tester,
    ) async {
      final first = ShellNavigationRequests();
      final second = ShellNavigationRequests();
      addTearDown(first.dispose);
      addTearDown(second.dispose);
      final controller = FrameworkTestController();
      addTearDown(controller.dispose);
      tester.view.physicalSize = const Size(1180, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      Widget build(ShellNavigationRequests requests) =>
          ChangeNotifierProvider<RecorderController>.value(
            value: controller,
            child: MaterialApp(
              theme: AppTheme.light,
              home: AppShell(requests: requests),
            ),
          );

      await tester.pumpWidget(build(first));
      await tester.pumpAndSettle();
      first.openSettings();
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('nav-home')));
      await tester.pumpAndSettle();
      expect(find.byType(HomeScreen), findsOneWidget);

      await tester.pumpWidget(build(second));
      await tester.pumpAndSettle();
      expect(find.byType(HomeScreen), findsOneWidget);
      expect(find.byType(SettingsScreen), findsNothing);

      second.openSettings();
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('SoundcoreManagerApp forwards shellRequests to the shell', (
      tester,
    ) async {
      final requests = ShellNavigationRequests();
      addTearDown(requests.dispose);
      final controller = FrameworkTestController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        SoundcoreManagerApp(controller: controller, shellRequests: requests),
      );
      await tester.pump();
      expect(find.byType(HomeScreen), findsOneWidget);

      requests.openSettings();
      await tester.pumpAndSettle();

      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(find.byType(HomeScreen), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('main.dart wiring', () {
    test('main() creates one ShellNavigationRequests for channel and app', () {
      final main = File('lib/main.dart').readAsStringSync();
      final created = main.indexOf(
        'final shellRequests = ShellNavigationRequests();',
      );
      final register = main.indexOf(
        '_registerMenuBarChannel(controller, shutdown, shellRequests);',
      );
      final passed = main.indexOf('shellRequests: shellRequests,');
      expect(created, greaterThanOrEqualTo(0));
      expect(register, greaterThan(created));
      expect(passed, greaterThan(register));

      final registerFn = main.substring(
        main.indexOf('void _registerMenuBarChannel('),
      );
      expect(registerFn, contains('openSettings: shellRequests.openSettings,'));
    });
  });
}
