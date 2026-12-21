import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AppLocaleResolver.resolve', () {
    test('explicit zh forces Chinese regardless of the system locales', () {
      for (final system in const <List<Locale>>[
        <Locale>[],
        <Locale>[Locale('en', 'US')],
        <Locale>[Locale('zh', 'TW')],
        <Locale>[Locale('fr', 'FR'), Locale('en', 'GB')],
        <Locale>[Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant')],
      ]) {
        expect(
          AppLocaleResolver.resolve(AppLocale.zh, system),
          const Locale('zh'),
          reason: 'preference zh must win over $system',
        );
      }
    });

    test('explicit en forces English regardless of the system locales', () {
      for (final system in const <List<Locale>>[
        <Locale>[],
        <Locale>[Locale('zh', 'CN')],
        <Locale>[Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans')],
        <Locale>[Locale('zh', 'CN'), Locale('zh', 'TW')],
      ]) {
        expect(
          AppLocaleResolver.resolve(AppLocale.en, system),
          const Locale('en'),
          reason: 'preference en must win over $system',
        );
      }
    });

    test('follow system resolves Simplified Chinese variants to zh', () {
      for (final locale in const <Locale>[
        Locale('zh'),
        Locale('zh', 'CN'),
        Locale('zh', 'SG'),
        Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
        Locale.fromSubtags(
          languageCode: 'zh',
          scriptCode: 'Hans',
          countryCode: 'CN',
        ),
        Locale.fromSubtags(
          languageCode: 'zh',
          scriptCode: 'Hans',
          countryCode: 'SG',
        ),
      ]) {
        expect(
          AppLocaleResolver.resolve(AppLocale.system, <Locale>[locale]),
          const Locale('zh'),
          reason: 'Simplified Chinese locale $locale must resolve to zh',
        );
      }
    });

    test('follow system treats Traditional Chinese as unsupported', () {
      for (final locale in const <Locale>[
        Locale('zh', 'TW'),
        Locale('zh', 'HK'),
        Locale('zh', 'MO'),
        Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
        Locale.fromSubtags(
          languageCode: 'zh',
          scriptCode: 'Hant',
          countryCode: 'TW',
        ),
        Locale.fromSubtags(
          languageCode: 'zh',
          scriptCode: 'Hant',
          countryCode: 'HK',
        ),
        Locale.fromSubtags(
          languageCode: 'zh',
          scriptCode: 'Hant',
          countryCode: 'MO',
        ),
      ]) {
        expect(
          AppLocaleResolver.resolve(AppLocale.system, <Locale>[locale]),
          const Locale('en'),
          reason: 'Traditional Chinese locale $locale must not resolve to zh',
        );
      }
    });

    test(
      'skips Traditional Chinese and keeps scanning preferred languages',
      () {
        expect(
          AppLocaleResolver.resolve(AppLocale.system, const <Locale>[
            Locale('zh', 'TW'),
            Locale('en', 'US'),
          ]),
          const Locale('en'),
        );
        expect(
          AppLocaleResolver.resolve(AppLocale.system, const <Locale>[
            Locale('zh', 'TW'),
            Locale('zh', 'CN'),
          ]),
          const Locale('zh'),
        );
        expect(
          AppLocaleResolver.resolve(AppLocale.system, const <Locale>[
            Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
            Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
          ]),
          const Locale('zh'),
        );
        expect(
          AppLocaleResolver.resolve(AppLocale.system, const <Locale>[
            Locale('zh', 'HK'),
            Locale('fr', 'FR'),
            Locale('en', 'GB'),
          ]),
          const Locale('en'),
        );
      },
    );

    test('walks preferred languages in order and prefers a supported one', () {
      expect(
        AppLocaleResolver.resolve(AppLocale.system, const <Locale>[
          Locale('fr', 'FR'),
          Locale('zh', 'CN'),
        ]),
        const Locale('zh'),
      );
      expect(
        AppLocaleResolver.resolve(AppLocale.system, const <Locale>[
          Locale('fr', 'FR'),
          Locale('en', 'GB'),
        ]),
        const Locale('en'),
      );
      expect(
        AppLocaleResolver.resolve(AppLocale.system, const <Locale>[
          Locale('en', 'US'),
          Locale('zh', 'CN'),
        ]),
        const Locale('en'),
        reason: 'the first supported preferred language wins',
      );
      expect(
        AppLocaleResolver.resolve(AppLocale.system, const <Locale>[
          Locale('fr', 'FR'),
          Locale('ja', 'JP'),
          Locale('de', 'DE'),
        ]),
        const Locale('en'),
        reason: 'no supported language falls back to English',
      );
      expect(
        AppLocaleResolver.resolve(AppLocale.system, const <Locale>[]),
        const Locale('en'),
        reason: 'an empty preference list falls back to English',
      );
    });

    test('malformed or unknown subtags never throw', () {
      for (final locale in const <Locale>[
        Locale('zh-Hant'),
        Locale('und'),
        Locale('x'),
        Locale('not-a-locale'),
        Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Zzzz'),
        Locale.fromSubtags(
          languageCode: 'en',
          scriptCode: 'Zzzz',
          countryCode: 'ZZ',
        ),
        Locale.fromSubtags(languageCode: 'zh', countryCode: 'XX'),
        Locale.fromSubtags(languageCode: 'zz', countryCode: 'ZZ'),
      ]) {
        expect(
          () => AppLocaleResolver.resolve(AppLocale.system, <Locale>[locale]),
          returnsNormally,
          reason: '$locale must not trigger an exception',
        );
      }

      // `zh-Hant` is not a valid BCP-47 language subtag, so it is treated as
      // an unsupported language rather than Simplified Chinese.
      expect(
        AppLocaleResolver.resolve(AppLocale.system, const <Locale>[
          Locale('zh-Hant'),
        ]),
        const Locale('en'),
      );
      expect(
        AppLocaleResolver.resolve(AppLocale.system, const <Locale>[
          Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Zzzz'),
        ]),
        const Locale('zh'),
        reason: 'unknown script is not Hant, so the zh language matches',
      );
    });
  });

  group('AppLocaleResolver.systemLocales', () {
    late List<Locale>? previousOverride;

    setUp(() {
      previousOverride = AppLocaleResolver.debugSystemLocalesOverride;
    });

    tearDown(() {
      AppLocaleResolver.debugSystemLocalesOverride = previousOverride;
    });

    test('the debug override wins over platform locales', () {
      AppLocaleResolver.debugSystemLocalesOverride = const <Locale>[
        Locale('zh', 'CN'),
      ];
      expect(AppLocaleResolver.systemLocales, const <Locale>[
        Locale('zh', 'CN'),
      ]);

      AppLocaleResolver.debugSystemLocalesOverride = const <Locale>[
        Locale('fr', 'FR'),
      ];
      expect(AppLocaleResolver.systemLocales, const <Locale>[
        Locale('fr', 'FR'),
      ]);
    });

    test('without an override it reads the platform dispatcher locales', () {
      AppLocaleResolver.debugSystemLocalesOverride = null;
      expect(
        AppLocaleResolver.systemLocales,
        WidgetsBinding.instance.platformDispatcher.locales,
      );
    });

    test('an override also drives follow-system resolution', () {
      AppLocaleResolver.debugSystemLocalesOverride = const <Locale>[
        Locale('zh', 'CN'),
      ];
      expect(
        AppLocaleResolver.resolve(
          AppLocale.system,
          AppLocaleResolver.systemLocales,
        ),
        const Locale('zh'),
      );

      AppLocaleResolver.debugSystemLocalesOverride = const <Locale>[
        Locale('en', 'US'),
      ];
      expect(
        AppLocaleResolver.resolve(
          AppLocale.system,
          AppLocaleResolver.systemLocales,
        ),
        const Locale('en'),
      );
    });
  });

  group('AppLocale', () {
    test('persisted names are ASCII and parse round-trips', () {
      expect(AppLocale.system.persistedName, 'system');
      expect(AppLocale.zh.persistedName, 'zh');
      expect(AppLocale.en.persistedName, 'en');
      for (final value in AppLocale.values) {
        expect(AppLocale.parse(value.persistedName), value);
      }
    });

    test('unknown, damaged, or wrong-typed values fall back to system', () {
      for (final raw in <Object?>[
        null,
        '',
        'fr',
        'ZH',
        'EN',
        'en-US',
        'zh_CN',
        ' system ',
        1,
        0,
        true,
        false,
        <String, dynamic>{},
        <Object?>['en'],
      ]) {
        expect(
          AppLocale.parse(raw),
          AppLocale.system,
          reason: 'raw value $raw must fall back to the documented default',
        );
      }
    });

    test(
      'flutterLocale maps system to null and explicit values to a Locale',
      () {
        expect(AppLocale.system.flutterLocale, isNull);
        expect(AppLocale.zh.flutterLocale, const Locale('zh'));
        expect(AppLocale.en.flutterLocale, const Locale('en'));
      },
    );
  });
}
