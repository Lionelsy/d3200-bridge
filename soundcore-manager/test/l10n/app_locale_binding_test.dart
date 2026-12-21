import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_locale_binding.dart';
import 'package:anker_recorder/l10n/generated/app_localizations_en.dart';
import 'package:anker_recorder/l10n/generated/app_localizations_zh.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/settings_controls_fakes.dart';

Future<AppLocale> _loadPersistedPreference() async =>
    (await AppSettingsStore.load()).appLocale;

class _BindingController extends RecorderController {
  _BindingController({
    bool settingsReady = true,
    AppLocale initialLocale = AppLocale.system,
  }) : _ready = settingsReady,
       _locale = initialLocale,
       super(
         loadPersistedState: false,
         loginItemService: SilentLoginItemService(),
         audioInputService: RecordingAudioInputService(),
       );

  bool _ready;
  AppLocale _locale;

  @override
  AppLocale get appLocale => _locale;

  @override
  bool get settingsReady => _ready;

  void changeAppLocale(AppLocale value) {
    _locale = value;
    notifyListeners();
  }

  /// Mirrors the end of the controller's settings load: the persisted
  /// preference is adopted and readiness flips in the same notification.
  void completeSettingsLoad(AppLocale persisted) {
    _locale = persisted;
    _ready = true;
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    AppL10n.apply(const Locale('zh'));
  });

  tearDown(() {
    AppL10n.apply(const Locale('zh'));
  });

  testWidgets(
    'switching controller.appLocale rebuilds the app and changes context.l10n',
    (tester) async {
      final controller = _BindingController();
      addTearDown(controller.dispose);
      final applied = <Locale>[];
      final builderLocales = <Locale>[];
      AppLocalizations? observed;

      await tester.pumpWidget(
        ChangeNotifierProvider<RecorderController>.value(
          value: controller,
          child: AppLocaleBinding(
            onLocaleApplied: applied.add,
            builder: (context, locale) {
              builderLocales.add(locale);
              return MaterialApp(
                locale: locale,
                supportedLocales: AppL10n.supportedLocales,
                localizationsDelegates: AppL10n.delegates,
                home: Builder(
                  builder: (context) {
                    observed = context.l10n;
                    return Text(context.l10n.settingsLanguageSystem);
                  },
                ),
              );
            },
          ),
        ),
      );
      await tester.pump();

      expect(builderLocales.last, const Locale('zh'));
      expect(observed, isA<AppLocalizationsZh>());
      expect(find.text('跟随系统'), findsOneWidget);
      expect(applied, const <Locale>[
        Locale('zh'),
      ], reason: 'the first effective locale is reported after mount');

      controller.changeAppLocale(AppLocale.en);
      await _pumpUntil(
        tester,
        () =>
            AppL10n.locale == const Locale('en') &&
            builderLocales.last == const Locale('en'),
      );

      expect(controller.appLocale, AppLocale.en);
      expect(AppL10n.locale, const Locale('en'));
      expect(observed, isA<AppLocalizationsEn>());
      expect(find.text('Follow system'), findsOneWidget);
      expect(applied, const <Locale>[Locale('zh'), Locale('en')]);
      expect(tester.takeException(), isNull);

      // Re-notifying with the same preference must not apply twice.
      controller.changeAppLocale(AppLocale.en);
      await tester.pump();
      await tester.pump();
      expect(applied, const <Locale>[Locale('zh'), Locale('en')]);
      expect(observed, isA<AppLocalizationsEn>());

      controller.changeAppLocale(AppLocale.zh);
      await _pumpUntil(
        tester,
        () =>
            AppL10n.locale == const Locale('zh') &&
            builderLocales.last == const Locale('zh'),
      );
      expect(observed, isA<AppLocalizationsZh>());
      expect(find.text('跟随系统'), findsOneWidget);
      expect(applied, const <Locale>[Locale('zh'), Locale('en'), Locale('zh')]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('follow-system preference reacts to platform locale changes', (
    tester,
  ) async {
    final previousOverride = AppLocaleResolver.debugSystemLocalesOverride;
    addTearDown(() {
      AppLocaleResolver.debugSystemLocalesOverride = previousOverride;
      tester.binding.platformDispatcher.clearLocalesTestValue();
      AppL10n.apply(const Locale('zh'));
    });
    AppLocaleResolver.debugSystemLocalesOverride = null;
    tester.binding.platformDispatcher.localesTestValue = const <Locale>[
      Locale('zh', 'CN'),
    ];

    final controller = _BindingController();
    addTearDown(controller.dispose);
    var builderLocale = AppL10n.locale;

    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
        child: AppLocaleBinding(
          builder: (context, locale) {
            builderLocale = locale;
            return MaterialApp(
              locale: locale,
              supportedLocales: AppL10n.supportedLocales,
              localizationsDelegates: AppL10n.delegates,
              home: Builder(
                builder: (context) => Text(context.l10n.settingsLanguageSystem),
              ),
            );
          },
        ),
      ),
    );
    await tester.pump();

    expect(controller.appLocale, AppLocale.system);
    expect(builderLocale, const Locale('zh'));
    expect(find.text('跟随系统'), findsOneWidget);

    // The test platform dispatcher notifies WidgetsBinding observers, which
    // triggers didChangeLocales on the binding.
    tester.binding.platformDispatcher.localesTestValue = const <Locale>[
      Locale('en', 'US'),
    ];
    await _pumpUntil(
      tester,
      () =>
          AppL10n.locale == const Locale('en') &&
          builderLocale == const Locale('en'),
    );

    expect(builderLocale, const Locale('en'));
    expect(find.text('Follow system'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('bootstrapAppL10n applies the persisted explicit preference', () async {
    final directory = await Directory.systemTemp.createTemp('anker_l10n_boot_');
    addTearDown(() async {
      AppSettingsStore.debugFileOverride = null;
      await AppSettingsStore.debugDrainPendingWrites();
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    });
    final file = File('${directory.path}/app_settings.json');
    await file.writeAsString(
      jsonEncode(const <String, Object?>{'appLocale': 'en'}),
    );
    AppSettingsStore.debugFileOverride = file;

    await bootstrapAppL10n(loadPreference: _loadPersistedPreference);
    expect(AppL10n.locale, const Locale('en'));
    expect(AppL10n.current, isA<AppLocalizationsEn>());
  });

  test(
    'bootstrapAppL10n falls back to the system locale when no file exists',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'anker_l10n_boot_',
      );
      addTearDown(() async {
        AppSettingsStore.debugFileOverride = null;
        await AppSettingsStore.debugDrainPendingWrites();
        if (await directory.exists()) {
          await directory.delete(recursive: true);
        }
      });
      AppSettingsStore.debugFileOverride = File(
        '${directory.path}/missing/app_settings.json',
      );

      await bootstrapAppL10n(loadPreference: _loadPersistedPreference);
      // The shared test config pins the system locales to zh-CN.
      expect(AppL10n.locale, const Locale('zh'));
      expect(AppL10n.current, isA<AppLocalizationsZh>());
    },
  );

  testWidgets(
    'bootstrap locale survives until settings load and is reported once ready',
    (tester) async {
      await _bootstrapPersistedEnglish(tester);
      expect(AppL10n.locale, const Locale('en'));

      // Mirror the production startup order: bootstrap already applied the
      // persisted English while the controller still reports its initial
      // `system` default and has not finished loading settings.
      final controller = _BindingController(settingsReady: false);
      addTearDown(controller.dispose);
      final applied = <Locale>[];
      final builderLocales = <Locale>[];

      await tester.pumpWidget(
        ChangeNotifierProvider<RecorderController>.value(
          value: controller,
          child: AppLocaleBinding(
            onLocaleApplied: applied.add,
            builder: (context, locale) {
              builderLocales.add(locale);
              return MaterialApp(
                locale: locale,
                supportedLocales: AppL10n.supportedLocales,
                localizationsDelegates: AppL10n.delegates,
                home: Builder(
                  builder: (context) =>
                      Text(context.l10n.settingsLanguageSystem),
                ),
              );
            },
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(
        AppL10n.locale,
        const Locale('en'),
        reason: 'the unresolved system default must not override bootstrap',
      );
      expect(builderLocales, everyElement(const Locale('en')));
      expect(applied, isEmpty);
      expect(find.text('Follow system'), findsOneWidget);

      controller.completeSettingsLoad(AppLocale.en);
      await _pumpUntil(
        tester,
        () =>
            controller.settingsReady &&
            applied.contains(const Locale('en')) &&
            builderLocales.last == const Locale('en'),
      );

      expect(AppL10n.locale, const Locale('en'));
      expect(builderLocales, everyElement(const Locale('en')));
      expect(applied, const <Locale>[Locale('en')]);
      expect(find.text('Follow system'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'mounting after settings load reports the already-applied bootstrap locale',
    (tester) async {
      await _bootstrapPersistedEnglish(tester);
      expect(AppL10n.locale, const Locale('en'));

      // The controller is already ready and agrees with bootstrap, so no
      // locale change occurs; the callback must still see the effective locale
      // once so the native menu table can catch up.
      final controller = _BindingController(initialLocale: AppLocale.en);
      addTearDown(controller.dispose);
      final applied = <Locale>[];
      final builderLocales = <Locale>[];

      await tester.pumpWidget(
        ChangeNotifierProvider<RecorderController>.value(
          value: controller,
          child: AppLocaleBinding(
            onLocaleApplied: applied.add,
            builder: (context, locale) {
              builderLocales.add(locale);
              return MaterialApp(
                locale: locale,
                supportedLocales: AppL10n.supportedLocales,
                localizationsDelegates: AppL10n.delegates,
                home: Builder(
                  builder: (context) =>
                      Text(context.l10n.settingsLanguageSystem),
                ),
              );
            },
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(AppL10n.locale, const Locale('en'));
      expect(builderLocales, everyElement(const Locale('en')));
      expect(applied, const <Locale>[Locale('en')]);
      expect(find.text('Follow system'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}

/// Writes a persisted `appLocale: en` settings file and runs the startup
/// bootstrap against it, leaving the system locale pinned to zh-CN by the
/// shared test config.
Future<void> _bootstrapPersistedEnglish(WidgetTester tester) async {
  final directory = (await tester.runAsync(
    () => Directory.systemTemp.createTemp('anker_l10n_bind_'),
  ))!;
  final file = File('${directory.path}/app_settings.json');
  await tester.runAsync(
    () => file.writeAsString(
      jsonEncode(const <String, Object?>{'appLocale': 'en'}),
    ),
  );
  AppSettingsStore.debugFileOverride = file;
  addTearDown(() async {
    AppSettingsStore.debugFileOverride = null;
    await AppSettingsStore.debugDrainPendingWrites();
    if (await directory.exists()) {
      await directory.delete(recursive: true);
    }
  });
  await tester.runAsync(
    () => bootstrapAppL10n(loadPreference: _loadPersistedPreference),
  );
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() done, {
  int maxPumps = 20,
}) async {
  for (var i = 0; i < maxPumps; i++) {
    if (done()) return;
    await tester.pump();
  }
  if (!done()) {
    fail('condition did not become true within $maxPumps pumps');
  }
}
