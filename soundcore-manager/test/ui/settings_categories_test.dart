// Four-category settings navigation: wide rail / narrow bar switching, each
// category's content, reduced-motion transition, and the theme selector.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';

late AppTestRoot _root;
late File _settingsFile;
late File _bridgeLog;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_settings_categories_');
    _settingsFile = await appTestSettingsFile();
    _bridgeLog = File('${_root.root.path}/bridge.log');
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    installSettingsSurfaceIsolation();
    AppSettingsStore.debugFileOverride = null;
    if (await _settingsFile.exists()) await _settingsFile.delete();
  });

  tearDown(() {
    AppSettingsStore.debugFileOverride = null;
    clearSettingsSurfaceIsolation();
  });

  SettingsControlsController newController() {
    final c = SettingsControlsController();
    addTearDown(c.dispose);
    return c;
  }

  Future<void> pumpSettings(
    WidgetTester tester,
    SettingsControlsController c, {
    required Size size,
    bool disableAnimations = false,
    Future<Directory> Function()? exportsDirectory,
    Future<bool> Function(String path)? openDirectoryPath,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: c,
        child: MaterialApp(
          theme: AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              disableAnimations: disableAnimations,
            ),
            child: child!,
          ),
          home: SettingsScreen(
            key: UniqueKey(),
            bridgeLogFile: _bridgeLog,
            exportsDirectory: exportsDirectory,
            openDirectoryPath: openDirectoryPath,
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> settleCategory(
    WidgetTester tester,
    SettingsCategory category,
  ) async {
    final readyKey = switch (category) {
      SettingsCategory.general => 'settings-notify-master',
      SettingsCategory.audioDevice => 'settings-fix-default-input',
      SettingsCategory.speech => 'settings-asr-hub',
      SettingsCategory.storageDiagnostics => 'settings-open-exports-directory',
    };
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (true) {
      final ready =
          find.byKey(ValueKey(readyKey)).evaluate().isNotEmpty &&
          find.text('正在读取服务配置…').evaluate().isEmpty;
      if (ready) break;
      if (DateTime.now().isAfter(deadline)) {
        fail('timed out waiting for category ${category.name}');
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 160));
  }

  Future<void> goCategory(
    WidgetTester tester,
    SettingsCategory category,
  ) async {
    final nav = find.byKey(ValueKey('settings-nav-${category.name}'));
    expect(nav, findsOneWidget);
    await tester.ensureVisible(nav);
    await tester.tap(nav);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 160));
    await settleCategory(tester, category);
    expect(
      find.byKey(ValueKey('settings-content-${category.name}')),
      findsOneWidget,
      reason: 'category ${category.name} must show its own content',
    );
  }

  void expectCategoryContent(SettingsCategory category) {
    const expectedByCategory = <SettingsCategory, List<String>>{
      SettingsCategory.general: [
        'settings-general-group',
        'settings-startup-group',
        'settings-notifications-group',
      ],
      SettingsCategory.audioDevice: [
        'settings-audio-profile-group',
        'settings-audio-pipeline-group',
        'settings-transfer-group',
      ],
      SettingsCategory.speech: ['settings-asr-group'],
      SettingsCategory.storageDiagnostics: [
        'settings-storage-group',
        'settings-diagnostics-group',
      ],
    };
    for (final key in expectedByCategory[category]!) {
      expect(
        find.byKey(ValueKey(key)),
        findsOneWidget,
        reason: '${category.name} must contain $key',
      );
    }
    if (category == SettingsCategory.audioDevice) {
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('settings-audio-profile-group')),
          matching: find.byKey(const ValueKey('settings-self-test')),
        ),
        findsOneWidget,
        reason: 'self-test belongs to the audio/sound-field category',
      );
    } else {
      expect(
        find.byKey(const ValueKey('settings-self-test')),
        findsNothing,
        reason: 'self-test must not appear in ${category.name}',
      );
    }
    if (category != SettingsCategory.general) {
      expect(find.byKey(const ValueKey('settings-general-group')), findsNothing);
    }
    if (category != SettingsCategory.speech) {
      expect(find.byKey(const ValueKey('settings-asr-group')), findsNothing);
    }
    if (category != SettingsCategory.storageDiagnostics) {
      expect(
        find.byKey(const ValueKey('settings-storage-group')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('settings-diagnostics-group')),
        findsNothing,
      );
    }
  }

  testWidgets('wide window uses rail and switches across four categories', (
    tester,
  ) async {
    final c = newController();
    await pumpSettings(tester, c, size: const Size(900, 1000));
    await settleCategory(tester, SettingsCategory.general);

    final rail = find.byKey(const ValueKey('settings-category-rail'));
    expect(rail, findsOneWidget);
    expect(tester.getSize(rail).width, closeTo(180, 0.01));
    expect(find.byKey(const ValueKey('settings-category-bar')), findsNothing);
    for (final category in SettingsCategory.values) {
      expect(
        find.descendant(
          of: rail,
          matching: find.byKey(ValueKey('settings-nav-${category.name}')),
        ),
        findsOneWidget,
      );
    }
    expectCategoryContent(SettingsCategory.general);

    for (final category in const <SettingsCategory>[
      SettingsCategory.audioDevice,
      SettingsCategory.speech,
      SettingsCategory.storageDiagnostics,
      SettingsCategory.general,
    ]) {
      await goCategory(tester, category);
      expectCategoryContent(category);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('content scrolls independently of the category rail', (
    tester,
  ) async {
    final c = newController();
    await pumpSettings(tester, c, size: const Size(900, 760));
    await settleCategory(tester, SettingsCategory.general);

    Finder contentScrollable(SettingsCategory category) => find
        .descendant(
          of: find.byKey(ValueKey('settings-content-${category.name}')),
          matching: find.byType(Scrollable),
        )
        .first;
    ScrollPosition positionOf(SettingsCategory category) => tester
        .state<ScrollableState>(contentScrollable(category))
        .position;
    final rail = find.byKey(const ValueKey('settings-category-rail'));
    final railRect = tester.getRect(rail);

    await tester.drag(
      contentScrollable(SettingsCategory.general),
      const Offset(0, -320),
    );
    await tester.pumpAndSettle();
    expect(positionOf(SettingsCategory.general).pixels, greaterThan(0));
    expect(
      tester.getRect(rail),
      railRect,
      reason: 'content scrolling must not move the category rail',
    );

    await goCategory(tester, SettingsCategory.audioDevice);
    expect(
      positionOf(SettingsCategory.audioDevice).pixels,
      0,
      reason: 'another category starts with its own scroll state',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('narrow window uses top capsule bar and switches categories', (
    tester,
  ) async {
    final c = newController();
    await pumpSettings(tester, c, size: const Size(600, 1000));
    await settleCategory(tester, SettingsCategory.general);

    final bar = find.byKey(const ValueKey('settings-category-bar'));
    expect(bar, findsOneWidget);
    expect(find.byKey(const ValueKey('settings-category-rail')), findsNothing);
    for (final category in SettingsCategory.values) {
      expect(
        find.descendant(
          of: bar,
          matching: find.byKey(ValueKey('settings-nav-${category.name}')),
        ),
        findsOneWidget,
      );
    }
    expectCategoryContent(SettingsCategory.general);

    for (final category in const <SettingsCategory>[
      SettingsCategory.audioDevice,
      SettingsCategory.speech,
      SettingsCategory.storageDiagnostics,
      SettingsCategory.general,
    ]) {
      await goCategory(tester, category);
      expectCategoryContent(category);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('720 boundary switches between rail and top bar', (tester) async {
    final c = newController();
    await pumpSettings(tester, c, size: const Size(720, 900));
    await settleCategory(tester, SettingsCategory.general);
    expect(find.byKey(const ValueKey('settings-category-rail')), findsOneWidget);
    expect(find.byKey(const ValueKey('settings-category-bar')), findsNothing);

    await pumpSettings(tester, c, size: const Size(719, 900));
    await settleCategory(tester, SettingsCategory.general);
    expect(find.byKey(const ValueKey('settings-category-rail')), findsNothing);
    expect(find.byKey(const ValueKey('settings-category-bar')), findsOneWidget);
  });

  testWidgets('category transition is 120ms and respects reduced motion', (
    tester,
  ) async {
    final c = newController();
    await pumpSettings(
      tester,
      c,
      size: const Size(900, 900),
      disableAnimations: false,
    );
    await settleCategory(tester, SettingsCategory.general);
    AnimatedSwitcher switcher() => tester.widget<AnimatedSwitcher>(
      find
          .ancestor(
            of: find.byKey(const ValueKey('settings-content-general')),
            matching: find.byType(AnimatedSwitcher),
          )
          .first,
    );
    expect(switcher().duration, const Duration(milliseconds: 120));

    await pumpSettings(
      tester,
      c,
      size: const Size(900, 900),
      disableAnimations: true,
    );
    await settleCategory(tester, SettingsCategory.general);
    expect(switcher().duration, Duration.zero);
    await goCategory(tester, SettingsCategory.audioDevice);
    expect(
      find.byKey(const ValueKey('settings-content-audioDevice')),
      findsOneWidget,
    );
  });

  testWidgets('theme selector applies and persists system/light/dark', (
    tester,
  ) async {
    final c = newController();
    await pumpSettings(
      tester,
      c,
      size: const Size(900, 1000),
      disableAnimations: true,
    );
    await settleCategory(tester, SettingsCategory.general);

    final themeControl = find.byKey(const ValueKey('settings-app-theme'));
    expect(themeControl, findsOneWidget);
    expect(
      tester.widget<SegmentedButton<AppThemeMode>>(themeControl).selected,
      {AppThemeMode.system},
    );
    final l = AppL10n.current;

    Future<Map<String, dynamic>> readSettings() async {
      final raw = await tester.runAsync(() async {
        if (!await _settingsFile.exists()) return <String, dynamic>{};
        return jsonDecode(await _settingsFile.readAsString())
            as Map<String, dynamic>;
      });
      return raw ?? <String, dynamic>{};
    }

    Future<void> waitForSetting(
      bool Function(Map<String, dynamic>) predicate,
      String reason,
    ) async {
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!predicate(await readSettings())) {
        if (DateTime.now().isAfter(deadline)) {
          fail('timed out waiting for $reason');
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 2)),
        );
        await tester.pump();
      }
    }

    Future<void> choose(String label, AppThemeMode expected) async {
      await tester.tap(
        find.descendant(of: themeControl, matching: find.text(label)),
      );
      await tester.pump();
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (c.appThemeMode != expected ||
          tester
                  .widget<SegmentedButton<AppThemeMode>>(themeControl)
                  .selected
                  .single !=
              expected) {
        if (DateTime.now().isAfter(deadline)) {
          fail('timed out waiting for theme mode ${expected.name}');
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 2)),
        );
        await tester.pump();
      }
      await tester.pump();
    }

    await choose(l.settingsThemeDark, AppThemeMode.dark);
    await waitForSetting(
      (json) => json['appThemeMode'] == 'dark',
      'dark theme persisted',
    );

    await choose(l.settingsThemeLight, AppThemeMode.light);
    await waitForSetting(
      (json) => json['appThemeMode'] == 'light',
      'light theme persisted',
    );

    await choose(l.settingsThemeSystem, AppThemeMode.system);
    await waitForSetting(
      (json) => !json.containsKey('appThemeMode'),
      'system theme key removed',
    );
    expect(tester.takeException(), isNull);
  });
}
