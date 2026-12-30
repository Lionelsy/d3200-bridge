// Theme sync between the app's ThemeMode and the native menu-bar popover.
//
// The popover follows the workbench appearance (`system` / `light` / `dark`)
// over the `soundcore/menubar` channel method `updateThemeMode`. The sync is
// driven by the controller, not by a rendered frame: it pushes the current
// mode once at mount, every changed mode afterwards, and never pushes from
// build or for a same-mode notification.

import 'dart:io';

import 'package:anker_recorder/l10n/menu_bar_localization.dart';
import 'package:anker_recorder/main.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/settings_surface_isolation.dart';

const MethodChannel _menubarChannel = MethodChannel('soundcore/menubar');

class _ThemeTestController extends RecorderController {
  _ThemeTestController(this._mode) : super(loadPersistedState: false);

  ThemeMode _mode;

  @override
  ThemeMode get themeMode => _mode;

  void switchTo(ThemeMode mode) {
    _mode = mode;
    notifyListeners();
  }

  void notifyUnchanged() => notifyListeners();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  late List<MethodCall> calls;

  void mockMenubar({String? failMethod}) {
    calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_menubarChannel, (call) async {
          calls.add(call);
          if (call.method == failMethod) {
            throw PlatformException(code: 'boom', message: 'channel down');
          }
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_menubarChannel, null),
    );
  }

  List<Object?> themeCalls() => calls
      .where((call) => call.method == 'updateThemeMode')
      .map((call) => call.arguments)
      .toList();

  List<String> captureDebugPrint() {
    final logs = <String>[];
    final original = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    addTearDown(() => debugPrint = original);
    return logs;
  }

  group('channel helpers', () {
    test('menuBarThemeModeName maps every ThemeMode to its wire name', () {
      expect(menuBarThemeModeName(ThemeMode.system), 'system');
      expect(menuBarThemeModeName(ThemeMode.light), 'light');
      expect(menuBarThemeModeName(ThemeMode.dark), 'dark');
    });

    test('pushMenuBarThemeMode sends updateThemeMode with the mode', () async {
      mockMenubar();

      await pushMenuBarThemeMode('dark');

      expect(calls, hasLength(1));
      expect(calls.single.method, 'updateThemeMode');
      expect(calls.single.arguments, 'dark');
    });

    test('a failing channel is swallowed and logged', () async {
      mockMenubar(failMethod: 'updateThemeMode');
      final logs = captureDebugPrint();

      await expectLater(pushMenuBarThemeMode('light'), completes);

      expect(calls, hasLength(1));
      expect(calls.single.method, 'updateThemeMode');
      expect(calls.single.arguments, 'light');
      expect(logs.join('\n'), contains('boom'));
    });
  });

  group('SoundcoreManagerApp theme sync', () {
    setUp(resetMenuBarLocalizationPushState);
    tearDown(resetMenuBarLocalizationPushState);

    testWidgets('startup pushes the current mode once', (tester) async {
      mockMenubar();
      final controller = _ThemeTestController(ThemeMode.dark);
      addTearDown(controller.dispose);

      await tester.pumpWidget(SoundcoreManagerApp(controller: controller));
      await tester.pump();

      expect(themeCalls(), ['dark']);

      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump();
      expect(themeCalls(), ['dark'], reason: 'startup pushes exactly once');
      expect(tester.takeException(), isNull);
    });

    testWidgets('a theme switch pushes the new mode name', (tester) async {
      mockMenubar();
      final controller = _ThemeTestController(ThemeMode.system);
      addTearDown(controller.dispose);

      await tester.pumpWidget(SoundcoreManagerApp(controller: controller));
      await tester.pump();
      expect(themeCalls(), ['system']);

      controller.switchTo(ThemeMode.dark);
      await tester.pump();
      expect(themeCalls(), ['system', 'dark']);

      controller.switchTo(ThemeMode.light);
      await tester.pump();
      expect(themeCalls(), ['system', 'dark', 'light']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('same-mode notifications do not push again', (tester) async {
      mockMenubar();
      final controller = _ThemeTestController(ThemeMode.system);
      addTearDown(controller.dispose);

      await tester.pumpWidget(SoundcoreManagerApp(controller: controller));
      await tester.pump();
      expect(themeCalls(), ['system']);

      controller.notifyUnchanged();
      await tester.pump();
      controller.notifyUnchanged();
      controller.switchTo(ThemeMode.system);
      await tester.pump();

      expect(themeCalls(), ['system']);

      controller.switchTo(ThemeMode.dark);
      await tester.pump();
      controller.notifyUnchanged();
      controller.switchTo(ThemeMode.dark);
      await tester.pump();
      expect(themeCalls(), ['system', 'dark']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a failing theme channel is swallowed', (tester) async {
      mockMenubar(failMethod: 'updateThemeMode');
      final logs = captureDebugPrint();
      final controller = _ThemeTestController(ThemeMode.dark);
      addTearDown(controller.dispose);

      await tester.pumpWidget(SoundcoreManagerApp(controller: controller));
      await tester.pump();

      expect(themeCalls(), ['dark']);
      expect(tester.takeException(), isNull);

      controller.switchTo(ThemeMode.light);
      await tester.pump();

      expect(themeCalls(), ['dark', 'light']);
      expect(tester.takeException(), isNull);
      expect(logs.join('\n'), contains('boom'));
    });

    testWidgets('the sync does not push from build on unrelated rebuilds', (
      tester,
    ) async {
      mockMenubar();
      final controller = _ThemeTestController(ThemeMode.dark);
      addTearDown(controller.dispose);

      await tester.pumpWidget(SoundcoreManagerApp(controller: controller));
      await tester.pump();
      expect(themeCalls(), ['dark']);

      await tester.pumpWidget(SoundcoreManagerApp(controller: controller));
      await tester.pump();
      expect(themeCalls(), [
        'dark',
      ], reason: 'rebuilding the root must not trigger a second push');
      expect(tester.takeException(), isNull);
    });

    testWidgets('a replaced controller is followed instead of the old one', (
      tester,
    ) async {
      mockMenubar();
      final first = _ThemeTestController(ThemeMode.system);
      final second = _ThemeTestController(ThemeMode.dark);
      addTearDown(first.dispose);
      addTearDown(second.dispose);

      await tester.pumpWidget(SoundcoreManagerApp(controller: first));
      await tester.pump();
      expect(themeCalls(), ['system']);

      await tester.pumpWidget(SoundcoreManagerApp(controller: second));
      await tester.pump();
      expect(themeCalls(), ['system', 'dark']);

      first.switchTo(ThemeMode.light);
      await tester.pump();
      expect(themeCalls(), [
        'system',
        'dark',
      ], reason: 'the old controller listener must be removed on replacement');

      second.switchTo(ThemeMode.light);
      await tester.pump();
      expect(themeCalls(), ['system', 'dark', 'light']);
      expect(tester.takeException(), isNull);
    });
  });

  test('the sync lives inside the provider and pushes outside build', () {
    final main = File('lib/main.dart').readAsStringSync();
    final stateStart = main.indexOf('class _MenuBarThemeSyncState');
    expect(stateStart, greaterThanOrEqualTo(0));
    final state = main.substring(stateStart);
    final didChange = state.indexOf('void didChangeDependencies()');
    final build = state.indexOf('Widget build(BuildContext context)');
    expect(didChange, greaterThanOrEqualTo(0));
    expect(build, greaterThan(didChange));

    final nextClass = state.indexOf('\nclass MenuBarLiveLevelForwarder');
    final syncState = nextClass < 0 ? state : state.substring(0, nextClass);
    final lifecycle = syncState.substring(didChange, build);
    expect(lifecycle, contains('context.read<RecorderController>()'));
    expect(lifecycle, contains('addListener('));
    expect(lifecycle, contains('pushMenuBarThemeMode('));

    final buildBody = syncState.substring(build);
    expect(buildBody, isNot(contains('pushMenuBarThemeMode')));
    expect(buildBody, isNot(contains('menuBarThemeModeName')));

    final appState = main.substring(
      main.indexOf('class _SoundcoreManagerAppState'),
    );
    expect(
      RegExp(
        r'ChangeNotifierProvider(?:\.value)?\([\s\S]*?'
        r'_MenuBarThemeSync\(child: app\)',
      ).hasMatch(appState),
      isTrue,
      reason: 'the sync must wrap the app inside the ChangeNotifierProvider',
    );
  });
}
