// Theme mode persistence/fallback, Linen Cobalt light and dark palette
// contract, WCAG contrast of the themed surfaces, and a dark-theme render
// smoke test.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:anker_recorder/platform/window_preferences_service.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppTestRoot root;
  setUpAll(() async {
    root = await installAppTestRoot('anker_theme_render_');
  });
  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(root);
  });

  group('AppThemeMode settings', () {
    test('defaults to system and keeps the three-key default JSON', () {
      const settings = AppSettings();
      expect(settings.appThemeMode, AppThemeMode.system);
      final json = settings.toJson();
      expect(json.keys.toSet(), const <String>{
        'autoRealtime',
        'audioProfile',
        'autoDeleteDeviceRecordings',
      });
      expect(json.containsKey('appThemeMode'), isFalse);
      expect(settings.copyWith(audioProfile: 'far').appThemeMode, AppThemeMode.system);
    });

    test('explicit light and dark round-trip through JSON and copyWith', () {
      for (final value in const <AppThemeMode>[
        AppThemeMode.light,
        AppThemeMode.dark,
      ]) {
        final settings = AppSettings(appThemeMode: value);
        final json = settings.toJson();
        expect(json['appThemeMode'], value.persistedName);
        expect(AppSettings.fromJson(json).appThemeMode, value);
        expect(settings.copyWith(audioProfile: 'far').appThemeMode, value);
      }
      const dark = AppSettings(appThemeMode: AppThemeMode.dark);
      expect(
        dark.copyWith(appThemeMode: AppThemeMode.system).toJson().containsKey(
          'appThemeMode',
        ),
        isFalse,
      );
    });

    test('unknown or wrong-typed values fall back to system', () {
      for (final raw in <Object?>[
        null,
        '',
        'system',
        'Dark',
        'LIGHT',
        'auto',
        0,
        1,
        2,
        1.5,
        true,
        false,
        <String, dynamic>{},
        <Object?>['dark'],
      ]) {
        expect(
          AppSettings.fromJson(<String, dynamic>{'appThemeMode': raw})
              .appThemeMode,
          AppThemeMode.system,
          reason: 'raw appThemeMode "$raw" must fall back to system',
        );
        expect(AppThemeMode.parse(raw), AppThemeMode.system);
      }
    });

    test('AppSettingsStore file writes, clears and falls back on bad values', () async {
      final directory = await Directory.systemTemp.createTemp('anker_theme_');
      addTearDown(() async {
        AppSettingsStore.debugFileOverride = null;
        await AppSettingsStore.debugDrainPendingWrites();
        if (await directory.exists()) await directory.delete(recursive: true);
      });
      final file = File('${directory.path}/app_settings.json');
      AppSettingsStore.debugFileOverride = file;

      await AppSettingsStore.update(
        (current) => current.copyWith(appThemeMode: AppThemeMode.dark),
      );
      var json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(json['appThemeMode'], 'dark');
      expect((await AppSettingsStore.load()).appThemeMode, AppThemeMode.dark);

      await AppSettingsStore.update(
        (current) => current.copyWith(appThemeMode: AppThemeMode.system),
      );
      json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(json.containsKey('appThemeMode'), isFalse);
      expect((await AppSettingsStore.load()).appThemeMode, AppThemeMode.system);

      final invalid = '{"appThemeMode":"neon","autoRealtime":false}';
      await file.writeAsString(invalid);
      expect((await AppSettingsStore.load()).appThemeMode, AppThemeMode.system);
      expect(await file.readAsString(), invalid);
    });
  });

  group('RecorderController theme mode', () {
    late Directory directory;
    late File file;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('anker_theme_ctrl_');
      file = File('${directory.path}/app_settings.json');
      AppSettingsStore.debugFileOverride = file;
    });

    tearDown(() async {
      AppSettingsStore.debugFileOverride = null;
      await AppSettingsStore.debugDrainPendingWrites();
      if (await directory.exists()) await directory.delete(recursive: true);
    });

    RecorderController newController({
      bool loadPersistedState = false,
      WindowPreferencesService? windowPreferences,
    }) {
      final c = RecorderController(
        loadPersistedState: loadPersistedState,
        audioProfileSink: (_) async {},
        persistedDeviceLoader: loadPersistedState
            ? () async => (bound: false, device: null, info: null)
            : null,
        loginItemService: SilentLoginItemService(),
        windowPreferencesService:
            windowPreferences ?? _FakeWindowPreferencesService(),
        audioInputService: RecordingAudioInputService(),
        deviceStartProbeTimeout: const Duration(milliseconds: 30),
        fileListQuietWindow: const Duration(milliseconds: 10),
        fileListPageTimeout: const Duration(milliseconds: 100),
        fileListRunTimeout: const Duration(milliseconds: 200),
      );
      addTearDown(c.dispose);
      return c;
    }

    test('fresh controller defaults to system ThemeMode.system', () {
      final c = newController();
      expect(c.appThemeMode, AppThemeMode.system);
      expect(c.themeMode, ThemeMode.system);
    });

    test('adopts a persisted dark theme when settings load', () async {
      await file.writeAsString(
        jsonEncode(const <String, Object?>{'appThemeMode': 'dark'}),
      );
      final c = newController(loadPersistedState: true);
      await _until(() => c.settingsReady, reason: 'settings load completes');
      expect(c.appThemeMode, AppThemeMode.dark);
      expect(c.themeMode, ThemeMode.dark);
    });

    test('setThemeMode applies, persists, and maps to ThemeMode', () async {
      final window = _FakeWindowPreferencesService();
      final c = newController(windowPreferences: window);
      var notifications = 0;
      c.addListener(() => notifications++);

      final dark = await c.setThemeMode(AppThemeMode.dark);
      expect(dark.ok, isTrue);
      expect(c.appThemeMode, AppThemeMode.dark);
      expect(c.themeMode, ThemeMode.dark);
      expect(notifications, 1);
      var json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(json['appThemeMode'], 'dark');

      final repeat = await c.setThemeMode(AppThemeMode.dark);
      expect(repeat.ok, isTrue);
      expect(notifications, 1, reason: 'same value is a no-op');
      json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(json['appThemeMode'], 'dark');

      final light = await c.setThemeMode(AppThemeMode.light);
      expect(light.ok, isTrue);
      expect(c.appThemeMode, AppThemeMode.light);
      expect(c.themeMode, ThemeMode.light);
      expect(notifications, 2);

      final system = await c.setThemeMode(AppThemeMode.system);
      expect(system.ok, isTrue);
      expect(c.appThemeMode, AppThemeMode.system);
      expect(c.themeMode, ThemeMode.system);
      expect(notifications, 3);
      json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(json.containsKey('appThemeMode'), isFalse);
      expect(window.calls, isEmpty);
    });

    test('setThemeMode rolls back and notifies when strict save fails', () async {
      final c = newController();
      final initial = await c.setThemeMode(AppThemeMode.dark);
      expect(initial.ok, isTrue);
      final saved =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(saved['appThemeMode'], 'dark');

      var notifications = 0;
      c.addListener(() => notifications++);
      AppSettingsStore.debugFileOverride = File(
        '${directory.path}/missing-dir/app_settings.json',
      );

      final result = await c.setThemeMode(AppThemeMode.light);
      expect(result.ok, isFalse);
      expect(result.message, isNotNull);
      expect(c.appThemeMode, AppThemeMode.dark, reason: 'memory rolls back');
      expect(c.themeMode, ThemeMode.dark);
      expect(notifications, 2, reason: 'optimistic set and rollback notify');
      AppSettingsStore.debugFileOverride = file;
      final after =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(after['appThemeMode'], 'dark');
    });
  });

  testWidgets(
    'macOS uses the system face and CJK fallbacks at every theme weight',
    (tester) async {
      for (final theme in [AppTheme.light, AppTheme.dark]) {
        for (final style in [
          theme.textTheme.titleLarge,
          theme.textTheme.bodyMedium,
          theme.textTheme.labelSmall,
        ]) {
          expect(style!.fontFamily, '.AppleSystemUIFont');
          expect(style.fontFamilyFallback, AppType.fallbacks);
        }
      }
      for (final style in [AppType.pageTitle, AppType.timer, AppType.meta]) {
        expect(
          style.fontFeatures,
          contains(const FontFeature.tabularFigures()),
        );
        expect(style.fontFamily, AppType.macFamily);
        expect(style.fontFamilyFallback, contains('PingFang SC'));
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  group('Linen Cobalt palette', () {
    test('dark values match the approved palette and contain no pure black', () {
      const dark = AppThemeColors.dark;
      expect(dark.bgWindow, const Color(0xFF1A1815));
      expect(dark.bgSidebar, const Color(0xFF26231F));
      expect(dark.bgList, const Color(0xFF211E1A));
      expect(dark.surface, const Color(0xFF26231F));
      expect(dark.surfaceAlt, const Color(0xFF312D28));
      expect(dark.hover, const Color(0xFF312D28));
      expect(dark.selected, const Color(0xFF30394F));
      expect(dark.border, const Color(0xFF3A352F));
      expect(dark.borderStrong, const Color(0xFF4A443D));
      expect(dark.borderInput, const Color(0xFF5A534B));
      expect(dark.textPrimary, const Color(0xFFF3EDE4));
      expect(dark.textSecondary, const Color(0xFFA39C92));
      expect(dark.textMuted, const Color(0xFFA39C92));
      expect(dark.iconMuted, const Color(0xFF655E56));
      expect(dark.accent, const Color(0xFF86A4FF));
      expect(dark.accentHover, const Color(0xFFA2BAFF));
      expect(dark.accentSoft, const Color(0xFF30394F));
      expect(dark.focus, const Color(0xFF86A4FF));
      expect(dark.onAccent, const Color(0xFF10182D));
      expect(dark.record, const Color(0xFFFF7060));
      expect(dark.onRecord, const Color(0xFF1F0505));
      expect(dark.recordFill, const Color(0xFF3B211E));
      expect(dark.success, const Color(0xFF75D4A2));
      expect(dark.successFill, const Color(0xFF193526));
      expect(dark.warning, const Color(0xFFFFC479));
      expect(dark.warningFill, const Color(0xFF3A2B16));
      expect(dark.danger, const Color(0xFFFF7060));
      expect(dark.dangerFill, const Color(0xFF3B211E));
      expect(dark.live, const Color(0xFF86A4FF));
      expect(dark.waveIdle, const Color(0xFF655E56));
      expect(dark.wavePlayed, const Color(0xFF86A4FF));
      expect(dark.grid, const Color(0xFF3A352F));
      expect(dark.hero, const Color(0xFF26231F));
      expect(dark.onHero, const Color(0xFFF3EDE4));
      expect(dark.onHeroMuted, const Color(0xFFA39C92));
      expect(dark.waveOnHero, const Color(0xFF86A4FF));
      expect(dark.liveHeroBg, const Color(0xFF26231F));
      expect(dark.liveHeroBorder, const Color(0xFF3A352F));
      expect(dark.onLiveHero, const Color(0xFFF3EDE4));
      expect(dark.onLiveHeroMuted, const Color(0xFFA39C92));
      expect(dark.waveOnLiveHero, const Color(0xFF86A4FF));
      expect(dark.waveIdleOnLiveHero, const Color(0xFF655E56));
      expect(dark.liveHeroActionBg, const Color(0xFF1A1815));
      expect(dark.liveHeroActionFg, const Color(0xFFFF8273));

      expect(dark.segmentTrack, const Color(0xFF191714));
      expect(dark.segmentThumb, const Color(0xFF453F39));
      expect(dark.readingHighlight, const Color(0xFF25293A));
      expect(dark.textBody, const Color(0xFFDDD6CC));
      expect(dark.stopAction, const Color(0xFFFF8273));
      expect(dark.gradientBottom, const Color(0xFF1A1815));

      for (final color in _allColors(dark)) {
        expect(
          color,
          isNot(const Color(0xFF000000)),
          reason: 'Dark Linen Cobalt must never use pure black',
        );
      }
    });

    test('light colors match the Linen Cobalt palette', () {
      const light = AppThemeColors.light;
      expect(light.bgWindow, const Color(0xFFFBF4EC));
      expect(light.bgSidebar, const Color(0xFFF1E7DE));
      expect(light.bgList, const Color(0xFFF7EEE5));
      expect(light.surface, const Color(0xFFF1E7DE));
      expect(light.surfaceAlt, const Color(0xFFE9DFD5));
      expect(light.segmentTrack, const Color(0xFFE6DBD0));
      expect(light.segmentThumb, const Color(0xFFFFFBF6));
      expect(light.hover, const Color(0xFFE9DFD5));
      expect(light.selected, const Color(0xFFDFE4F1));
      expect(light.readingHighlight, const Color(0xFFEDEBF0));
      expect(light.border, const Color(0xFFE2D7CB));
      expect(light.borderStrong, const Color(0xFFD5C8BA));
      expect(light.borderInput, const Color(0xFFC7B8A8));
      expect(light.textPrimary, const Color(0xFF1E1C19));
      expect(light.textBody, const Color(0xFF3A3631));
      expect(light.textSecondary, const Color(0xFF686057));
      expect(light.textMuted, const Color(0xFF686057));
      expect(light.iconMuted, const Color(0xFFB8ADA2));
      expect(light.accent, const Color(0xFF2E5AD8));
      expect(light.accentHover, const Color(0xFF254FC1));
      expect(light.accentSoft, const Color(0xFFDFE4F1));
      expect(light.focus, const Color(0xFF2E5AD8));
      expect(light.onAccent, const Color(0xFFFFFFFF));
      expect(light.record, const Color(0xFFC54635));
      expect(light.onRecord, const Color(0xFFFFFFFF));
      expect(light.recordFill, const Color(0xFFFBEAE7));
      expect(light.stopAction, const Color(0xFFB53729));
      expect(light.success, const Color(0xFF23734B));
      expect(light.successFill, const Color(0xFFE5F2EB));
      expect(light.warning, const Color(0xFF92520E));
      expect(light.warningFill, const Color(0xFFFDF0DE));
      expect(light.danger, const Color(0xFFC54635));
      expect(light.dangerFill, const Color(0xFFFBEAE7));
      expect(light.live, const Color(0xFF2E5AD8));
      expect(light.waveIdle, const Color(0xFFB8ADA2));
      expect(light.wavePlayed, const Color(0xFF2E5AD8));
      expect(light.grid, const Color(0xFFE2D7CB));
      expect(light.hero, const Color(0xFFF1E7DE));
      expect(light.onHero, const Color(0xFF1E1C19));
      expect(light.onHeroMuted, const Color(0xFF686057));
      expect(light.waveOnHero, const Color(0xFF2E5AD8));
      expect(light.gradientBottom, const Color(0xFFFBF4EC));
      expect(light.liveHeroBg, const Color(0xFFF1E7DE));
      expect(light.liveHeroBorder, const Color(0xFFE2D7CB));
      expect(light.onLiveHero, const Color(0xFF1E1C19));
      expect(light.onLiveHeroMuted, const Color(0xFF686057));
      expect(light.waveOnLiveHero, const Color(0xFF2E5AD8));
      expect(light.waveIdleOnLiveHero, const Color(0xFFB8ADA2));
      expect(light.liveHeroActionBg, const Color(0xFFFBF4EC));
      expect(light.liveHeroActionFg, const Color(0xFFB53729));
    });

    test('light extension preserves every frozen AppColors value', () {
      const light = AppThemeColors.light;
      expect(light.bgWindow, AppColors.bgWindow);
      expect(light.bgSidebar, AppColors.bgSidebar);
      expect(light.bgList, AppColors.bgList);
      expect(light.surface, AppColors.surface);
      expect(light.surfaceAlt, AppColors.surfaceAlt);
      expect(light.hover, AppColors.hover);
      expect(light.selected, AppColors.selected);
      expect(light.border, AppColors.border);
      expect(light.borderStrong, AppColors.borderStrong);
      expect(light.borderInput, AppColors.borderInput);
      expect(light.textPrimary, AppColors.textPrimary);
      expect(light.textSecondary, AppColors.textSecondary);
      expect(light.textMuted, AppColors.textMuted);
      expect(light.iconMuted, AppColors.iconMuted);
      expect(light.accent, AppColors.accent);
      expect(light.accentHover, AppColors.accentHover);
      expect(light.accentSoft, AppColors.accentSoft);
      expect(light.focus, AppColors.focus);
      expect(light.record, AppColors.record);
      expect(light.recordFill, AppColors.recordFill);
      expect(light.success, AppColors.success);
      expect(light.successFill, AppColors.successFill);
      expect(light.warning, AppColors.warning);
      expect(light.warningFill, AppColors.warningFill);
      expect(light.danger, AppColors.danger);
      expect(light.dangerFill, AppColors.dangerFill);
      expect(light.live, AppColors.live);
      expect(light.waveIdle, AppColors.waveIdle);
      expect(light.wavePlayed, AppColors.wavePlayed);
      expect(light.grid, AppColors.grid);
      expect(light.hero, AppColors.hero);
      expect(light.onHero, AppColors.onHero);
      expect(light.onHeroMuted, AppColors.onHeroMuted);
      expect(light.waveOnHero, AppColors.waveOnHero);
    });

    test('copyWith and lerp stay theme-aware and finite', () {
      final dark = AppThemeColors.dark;
      final custom = dark.copyWith(textPrimary: const Color(0xFFABCDEF));
      expect(custom.textPrimary, const Color(0xFFABCDEF));
      expect(custom.surface, dark.surface);
      final mid = dark.lerp(AppThemeColors.light, 0.5);
      expect(mid.surface, Color.lerp(dark.surface, AppThemeColors.light.surface, 0.5));
      expect(dark.lerp(null, 0.5), dark);
    });

    test('light and dark themes register their extension and component colors', () {
      expect(AppTheme.light.brightness, Brightness.light);
      expect(AppTheme.dark.brightness, Brightness.dark);
      expect(AppTheme.light.extension<AppThemeColors>(), same(AppThemeColors.light));
      expect(AppTheme.dark.extension<AppThemeColors>(), same(AppThemeColors.dark));
      expect(AppTheme.light.scaffoldBackgroundColor, AppPalette.bgWindow);
      expect(AppTheme.dark.scaffoldBackgroundColor, AppThemeColors.dark.bgWindow);
      expect(
        AppTheme.dark.scaffoldBackgroundColor,
        isNot(AppTheme.light.scaffoldBackgroundColor),
      );
      expect(
        AppTheme.dark.colorScheme.surface,
        isNot(AppTheme.light.colorScheme.surface),
      );

      for (final (theme, colors) in <(ThemeData, AppThemeColors)>[
        (AppTheme.light, AppThemeColors.light),
        (AppTheme.dark, AppThemeColors.dark),
      ]) {
        expect(theme.dialogTheme.backgroundColor, colors.surface);
        expect(theme.dialogTheme.titleTextStyle?.color, colors.textPrimary);
        expect(theme.dialogTheme.contentTextStyle?.color, colors.textSecondary);
        expect(theme.bottomSheetTheme.backgroundColor, colors.surface);
        expect(theme.bottomSheetTheme.modalBackgroundColor, colors.surface);
        expect(theme.popupMenuTheme.color, colors.surface);
        expect(
          theme.popupMenuTheme.labelTextStyle?.resolve(const <WidgetState>{}),
          AppType.body.copyWith(color: colors.textPrimary),
        );
        expect(
          theme.dropdownMenuTheme.textStyle,
          AppType.body.copyWith(color: colors.textBody),
        );
        expect(
          theme.dropdownMenuTheme.menuStyle?.backgroundColor?.resolve(
            const <WidgetState>{},
          ),
          colors.segmentThumb,
        );
        expect(theme.inputDecorationTheme.fillColor, colors.segmentThumb);
        expect(theme.appBarTheme.titleTextStyle?.color, colors.textPrimary);
        expect(theme.colorScheme.primary, colors.accent);
        expect(theme.colorScheme.onPrimary, colors.onAccent);
      }
    });

    test('reading, recording and segmented controls keep their contrast', () {
      for (final c in [AppThemeColors.light, AppThemeColors.dark]) {
        expect(_contrastRatio(c.textBody, c.reader), greaterThan(10));
        for (final bg in [c.reader, c.readingHighlight]) {
          expect(_contrastRatio(c.textBody, bg), greaterThan(9.9));
          expect(_contrastRatio(c.textSecondary, bg), greaterThanOrEqualTo(4.5));
          expect(_contrastRatio(c.accent, bg), greaterThanOrEqualTo(4.5));
        }
        // The lamp and destructive outlines use signal red. Small text
        // uses its darker ink variant on linen, tested separately at 4.5.
        for (final (fg, bg) in [
          (c.record, c.recordFill),
          (c.danger, c.surface),
          (c.danger, c.dangerFill),
          (c.danger, c.recordFill),
        ]) {
          expect(_contrastRatio(fg, bg), greaterThanOrEqualTo(3));
        }
        expect(_contrastRatio(c.textPrimary, c.segmentThumb), greaterThan(8));
        expect(_contrastRatio(c.textSecondary, c.segmentTrack), greaterThanOrEqualTo(4.5));
      }
      const dark = AppThemeColors.dark;
      expect(_contrastRatio(dark.textBody, dark.reader), greaterThan(11));
      expect(dark.segmentThumb.computeLuminance(), greaterThan(dark.segmentTrack.computeLuminance()));
      expect(_contrastRatio(dark.segmentThumb, dark.segmentTrack), greaterThan(1.7));
    });

    test('desktop type scale uses precise leading, weights and tracking', () {
      for (final (style, size, line, weight) in [
        (AppType.display, 24, 30, FontWeight.w600),
        (AppType.pageTitle, 20, 26, FontWeight.w600),
        (AppType.sectionTitle, 15, 20, FontWeight.w600),
        (AppType.overline, 13, 18, FontWeight.w600),
        (AppType.rowTitle, 13, 18, FontWeight.w500),
        (AppType.button, 13, 18, FontWeight.w500),
        (AppType.body, 13, 19, FontWeight.w400),
        (AppType.secondary, 12, 17, FontWeight.w400),
        (AppType.meta, 12, 16, FontWeight.w400),
        (AppType.caption, 11, 14, FontWeight.w500),
        (AppType.transcript, 16, 26, FontWeight.w400),
        (AppType.timer, 28, 32, FontWeight.w500),
      ]) {
        expect(style.fontSize, size);
        expect(style.height, line / size);
        expect(style.fontWeight, weight);
        expect(style.letterSpacing, size >= 20 && size <= 24 ? -0.20 : 0);
      }
      for (final style in [AppType.meta, AppType.timer]) {
        expect(style.fontFeatures, contains(const FontFeature.tabularFigures()));
      }
    });

    test('dark and light text/surface pairs meet WCAG AA 4.5:1', () {
      final dark = AppThemeColors.dark;
      final light = AppThemeColors.light;
      final darkPairs = <(String, Color, Color)>[
        ('textPrimary/bgWindow', dark.textPrimary, dark.bgWindow),
        ('textPrimary/surface', dark.textPrimary, dark.surface),
        ('textPrimary/surfaceAlt', dark.textPrimary, dark.surfaceAlt),
        ('textSecondary/surface', dark.textSecondary, dark.surface),
        ('textSecondary/bgWindow', dark.textSecondary, dark.bgWindow),
        ('textSecondary/surfaceAlt', dark.textSecondary, dark.surfaceAlt),
        ('textMuted/bgWindow', dark.textMuted, dark.bgWindow),
        ('textMuted/bgSidebar', dark.textMuted, dark.bgSidebar),
        ('textMuted/bgList', dark.textMuted, dark.bgList),
        ('textMuted/surface', dark.textMuted, dark.surface),
        ('textMuted/surfaceAlt', dark.textMuted, dark.surfaceAlt),
        ('accent/surface', dark.accent, dark.surface),
        ('accent/accentSoft', dark.accent, dark.accentSoft),
        ('accent/selected', dark.accent, dark.selected),
        ('onAccent/accent', dark.onAccent, dark.accent),
        ('onRecord/record', dark.onRecord, dark.record),
        ('record/recordFill', dark.record, dark.recordFill),
        ('success/surface', dark.success, dark.surface),
        ('success/successFill', dark.success, dark.successFill),
        ('warning/surface', dark.warning, dark.surface),
        ('warning/warningFill', dark.warning, dark.warningFill),
        ('danger/surface', dark.danger, dark.surface),
        ('danger/dangerFill', dark.danger, dark.dangerFill),
        ('danger/recordFill', dark.danger, dark.recordFill),
        ('onLiveHero/liveHeroBg', dark.onLiveHero, dark.liveHeroBg),
        ('onLiveHeroMuted/liveHeroBg', dark.onLiveHeroMuted, dark.liveHeroBg),
        ('waveOnLiveHero/liveHeroBg', dark.waveOnLiveHero, dark.liveHeroBg),
        ('liveHeroActionFg/liveHeroActionBg', dark.liveHeroActionFg, dark.liveHeroActionBg),
      ];
      for (final (name, fg, bg) in darkPairs) {
        expect(
          _contrastRatio(fg, bg),
          greaterThanOrEqualTo(4.5),
          reason: 'dark pair $name must meet WCAG AA',
        );
      }
      final lightPairs = <(String, Color, Color)>[
        ('textPrimary/surface', light.textPrimary, light.surface),
        ('textPrimary/bgWindow', light.textPrimary, light.bgWindow),
        ('textSecondary/surface', light.textSecondary, light.surface),
        ('textSecondary/bgSidebar', light.textSecondary, light.bgSidebar),
        ('textMuted/surface', light.textMuted, light.surface),
        ('textMuted/bgWindow', light.textMuted, light.bgWindow),
        ('textMuted/bgSidebar', light.textMuted, light.bgSidebar),
        ('textMuted/bgList', light.textMuted, light.bgList),
        ('textMuted/surfaceAlt', light.textMuted, light.surfaceAlt),
        ('accent/surface', light.accent, light.surface),
        ('accent/accentSoft', light.accent, light.accentSoft),
        ('accent/selected', light.accent, light.selected),
        ('onAccent/accent', light.onAccent, light.accent),
        ('onRecord/record', light.onRecord, light.record),
        ('recordText/recordFill', light.recordText, light.recordFill),
        ('success/surface', light.success, light.surface),
        ('success/successFill', light.success, light.successFill),
        ('warning/surface', light.warning, light.surface),
        ('warning/warningFill', light.warning, light.warningFill),
        ('dangerText/surface', light.dangerText, light.surface),
        ('dangerText/dangerFill', light.dangerText, light.dangerFill),
        ('dangerText/recordFill', light.dangerText, light.recordFill),
        ('onLiveHero/liveHeroBg', light.onLiveHero, light.liveHeroBg),
        ('onLiveHeroMuted/liveHeroBg', light.onLiveHeroMuted, light.liveHeroBg),
        ('waveOnLiveHero/liveHeroBg', light.waveOnLiveHero, light.liveHeroBg),
        ('liveHeroActionFg/liveHeroActionBg', light.liveHeroActionFg, light.liveHeroActionBg),
      ];
      for (final (name, fg, bg) in lightPairs) {
        expect(
          _contrastRatio(fg, bg),
          greaterThanOrEqualTo(4.5),
          reason: 'light pair $name must meet WCAG AA',
        );
      }
    });
  });

  testWidgets('AppTheme.dark renders settings with dark surfaces and no errors', (
    tester,
  ) async {
    AppSettingsStore.debugFileOverride = null;
    installSettingsSurfaceIsolation();
    addTearDown(clearSettingsSurfaceIsolation);

    final c = SettingsControlsController();
    addTearDown(c.dispose);

    tester.view.physicalSize = const Size(900, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: c,
        child: MaterialApp(
          theme: AppTheme.light,
          darkTheme: AppTheme.dark,
          themeMode: ThemeMode.dark,
          home: SettingsScreen(
            bridgeLogFile: File('${root.root.path}/bridge.log'),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(tester.takeException(), isNull);
    final group = find.byKey(const ValueKey('settings-general-group'));
    expect(group, findsOneWidget);
    final context = tester.element(group);
    expect(Theme.of(context).brightness, Brightness.dark);
    expect(context.appColors, same(AppThemeColors.dark));
    expect(
      Theme.of(context).scaffoldBackgroundColor,
      AppThemeColors.dark.bgWindow,
    );
    expect(
      Theme.of(context).colorScheme.surface,
      isNot(AppThemeColors.light.surface),
    );
    expect(
      tester.widget<AppBar>(find.byType(AppBar)).titleTextStyle?.color,
      AppThemeColors.dark.textPrimary,
    );
    final cardMaterial = tester.widget<Material>(
      find.descendant(of: group, matching: find.byType(Material)).first,
    );
    expect(cardMaterial.color, AppThemeColors.dark.surface);
    final shape = cardMaterial.shape as RoundedRectangleBorder;
    expect(shape.borderRadius, AppRadius.panelBorder);
    expect(shape.side.color, Colors.transparent);
    expect(cardMaterial.elevation, 0);
  });

  testWidgets(
    'StatusPill resolves opaque semantic fills with WCAG AA >= 4.5:1 in Light and Dark themes',
    (tester) async {
      for (final (label, theme, colors) in <(String, ThemeData, AppThemeColors)>[
        ('light', AppTheme.light, AppThemeColors.light),
        ('dark', AppTheme.dark, AppThemeColors.dark),
      ]) {
        final specs = <(String, Color, Color)>[
          ('success', colors.success, colors.successFill),
          ('warning', colors.warning, colors.warningFill),
          ('accent', colors.accent, colors.accentSoft),
          ('danger', colors.danger, colors.dangerFill),
          ('record', colors.record, colors.recordFill),
          ('muted', colors.textMuted, colors.surfaceAlt),
        ];

        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('pill-app-$label'),
            theme: theme,
            home: Scaffold(
              body: Column(
                children: [
                  for (final (name, fg, _) in specs)
                    StatusPill(
                      key: ValueKey('pill-$label-$name'),
                      label: name,
                      color: fg,
                    ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();

        for (final (name, fg, expectedFill) in specs) {
          final pill = find.byKey(ValueKey('pill-$label-$name'));
          final container = tester.widget<Container>(
            find.descendant(of: pill, matching: find.byType(Container)).first,
          );
          final decoration = container.decoration! as BoxDecoration;
          expect(
            decoration.color,
            expectedFill,
            reason: '$label StatusPill($name) must use opaque semantic fill',
          );
          expect(
            decoration.color!.a,
            1.0,
            reason: '$label StatusPill($name) background must be opaque',
          );
          final text = tester.widget<Text>(
            find.descendant(of: pill, matching: find.text(name)),
          );
          final ink = text.style!.color!;
          expect(ink, fg == colors.record ? colors.recordText : fg);
          final ratio = _contrastRatio(ink, decoration.color!);
          expect(
            ratio,
            greaterThanOrEqualTo(4.5),
            reason: '$label StatusPill($name) contrast ${ratio.toStringAsFixed(2)} < 4.5',
          );
        }
      }
    },
  );

  testWidgets(
    'Wi-Fi join sheet result error text meets WCAG AA >= 4.5:1 in Light and Dark',
    (tester) async {
      for (final (label, theme, colors) in <(String, ThemeData, AppThemeColors)>[
        ('light', AppTheme.light, AppThemeColors.light),
        ('dark', AppTheme.dark, AppThemeColors.dark),
      ]) {
        final c = _FailingWifiExportController();
        addTearDown(c.dispose);
        await tester.pumpWidget(
          ChangeNotifierProvider<RecorderController>.value(
            value: c,
            child: MaterialApp(
              key: ValueKey('wifi-app-$label'),
              theme: theme,
              home: Scaffold(
                body: Builder(
                  builder: (context) => TextButton(
                    key: ValueKey('open-wifi-$label'),
                    onPressed: () => startWifiExport(context, c),
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.byKey(ValueKey('open-wifi-$label')));
        await tester.pumpAndSettle();

        expect(find.byType(SnackBar), findsNothing);
        final reason = find.descendant(
          of: find.byType(BottomSheet),
          matching: find.text('Wi-Fi 导出失败'),
        );
        expect(reason, findsOneWidget);
        final contentText = tester.widget<Text>(reason);
        expect(contentText.style?.color, colors.textSecondary);
        final ratio = _contrastRatio(colors.textSecondary, colors.bgElevated);
        expect(
          ratio,
          greaterThanOrEqualTo(4.5),
          reason:
              '$label Wi-Fi error text contrast ${ratio.toStringAsFixed(2)} < 4.5',
        );
      }
    },
  );
}

Future<void> _until(bool Function() done, {required String reason}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

Iterable<Color> _allColors(AppThemeColors c) sync* {
  yield c.bgWindow;
  yield c.segmentTrack;
  yield c.segmentThumb;
  yield c.readingHighlight;
  yield c.textBody;
  yield c.stopAction;
  yield c.bgSidebar;
  yield c.bgList;
  yield c.surface;
  yield c.surfaceAlt;
  yield c.hover;
  yield c.selected;
  yield c.gradientBottom;
  yield c.border;
  yield c.borderStrong;
  yield c.borderInput;
  yield c.textPrimary;
  yield c.textSecondary;
  yield c.textMuted;
  yield c.iconMuted;
  yield c.accent;
  yield c.accentHover;
  yield c.accentSoft;
  yield c.focus;
  yield c.onAccent;
  yield c.record;
  yield c.onRecord;
  yield c.recordFill;
  yield c.success;
  yield c.successFill;
  yield c.warning;
  yield c.warningFill;
  yield c.danger;
  yield c.dangerFill;
  yield c.live;
  yield c.waveIdle;
  yield c.wavePlayed;
  yield c.grid;
  yield c.hero;
  yield c.onHero;
  yield c.onHeroMuted;
  yield c.waveOnHero;
  yield c.liveHeroBg;
  yield c.liveHeroBorder;
  yield c.onLiveHero;
  yield c.onLiveHeroMuted;
  yield c.waveOnLiveHero;
  yield c.waveIdleOnLiveHero;
  yield c.liveHeroActionBg;
  yield c.liveHeroActionFg;
}

double _relativeLuminance(Color color) {
  double linear(double channel) => channel <= 0.04045
      ? channel / 12.92
      : math.pow((channel + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * linear(color.r) +
      0.7152 * linear(color.g) +
      0.0722 * linear(color.b);
}

double _contrastRatio(Color a, Color b) {
  final la = _relativeLuminance(a);
  final lb = _relativeLuminance(b);
  final lighter = la > lb ? la : lb;
  final darker = la > lb ? lb : la;
  return (lighter + 0.05) / (darker + 0.05);
}

class _FakeWindowPreferencesService implements WindowPreferencesService {
  final List<({bool silentStart, bool hideOnClose, bool initial})> calls = [];

  @override
  Future<void> apply({
    required bool silentStart,
    required bool hideOnClose,
    required bool initial,
  }) async {
    calls.add((
      silentStart: silentStart,
      hideOnClose: hideOnClose,
      initial: initial,
    ));
  }

  @override
  Future<bool> startWindowDrag() async => false;

  @override
  Future<bool> titlebarDoubleClick() async => false;
}

class _FailingWifiExportController extends RecorderController {
  _FailingWifiExportController() : super(loadPersistedState: false);

  final WifiEndpoint _ep = WifiEndpoint(
    ssid: 'WiFi-Test',
    password: 'secret',
    ip: '192.168.1.1',
    port: 8080,
  );

  @override
  Future<WifiEndpoint?> beginWifiExport() async {
    exportProgress = ExportProgress(
      phase: ExportPhase.awaitJoin,
      ssid: _ep.ssid,
      password: _ep.password,
      endpoint: _ep,
    );
    notifyListeners();
    return _ep;
  }

  @override
  Future<bool> awaitSoftApNetwork() async => true;

  @override
  Future<List<String>> continueWifiExport() async {
    exportProgress = ExportProgress(
      phase: ExportPhase.error,
      ssid: _ep.ssid,
      password: _ep.password,
      endpoint: _ep,
      error: 'Wi-Fi 导出失败',
    );
    errorMessage = 'Wi-Fi 导出失败';
    notifyListeners();
    return const <String>[];
  }
}
