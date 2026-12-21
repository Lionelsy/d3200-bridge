import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/generated/app_localizations_en.dart';
import 'package:anker_recorder/l10n/generated/app_localizations_zh.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Deliberately no setUp(): the first test must observe the pristine static
  // default before any code calls AppL10n.apply. Later tests rely on the
  // initial zh default and the tearDown restore below.
  tearDown(() {
    AppL10n.apply(const Locale('zh'));
  });

  test('defaults to Chinese before any explicit switch', () {
    expect(AppL10n.locale, const Locale('zh'));
    expect(AppL10n.isZh, isTrue);
    expect(AppL10n.current, isA<AppLocalizationsZh>());
    expect(AppL10n.current.localeName, 'zh');
    expect(AppL10n.current.settingsLanguageSystem, '跟随系统');
    expect(AppL10n.current.settingsLanguageTitle, '语言 / Language');
  });

  test('apply switches the current strings and reports whether it changed', () {
    // Explicitly establish the documented start state for this test.
    AppL10n.apply(const Locale('zh'));
    expect(AppL10n.apply(const Locale('zh')), isFalse);
    expect(AppL10n.apply(const Locale('en')), isTrue);
    expect(AppL10n.locale, const Locale('en'));
    expect(AppL10n.isZh, isFalse);
    expect(AppL10n.current, isA<AppLocalizationsEn>());
    expect(AppL10n.current.localeName, 'en');
    expect(AppL10n.current.settingsLanguageSystem, 'Follow system');
    expect(AppL10n.current.settingsLanguageTitle, '语言 / Language');

    // Repeating the same language is a no-op.
    expect(AppL10n.apply(const Locale('en')), isFalse);
    expect(AppL10n.apply(const Locale('en', 'US')), isFalse);
    expect(AppL10n.locale, const Locale('en'));

    expect(AppL10n.apply(const Locale('zh')), isTrue);
    expect(AppL10n.locale, const Locale('zh'));
    expect(AppL10n.isZh, isTrue);
    expect(AppL10n.current.settingsLanguageSystem, '跟随系统');
  });

  test('normalizes regional Chinese locales to zh', () {
    expect(AppL10n.apply(const Locale('en')), isTrue);
    expect(AppL10n.apply(const Locale('zh', 'CN')), isTrue);
    expect(AppL10n.locale, const Locale('zh'));
    expect(AppL10n.current, isA<AppLocalizationsZh>());

    expect(AppL10n.apply(const Locale('en')), isTrue);
    expect(AppL10n.apply(const Locale('zh', 'TW')), isTrue);
    expect(AppL10n.locale, const Locale('zh'));
    expect(AppL10n.current, isA<AppLocalizationsZh>());
  });

  test('unknown languages normalize to English', () {
    expect(AppL10n.apply(const Locale('fr', 'FR')), isTrue);
    expect(AppL10n.locale, const Locale('en'));
    expect(AppL10n.isZh, isFalse);
    expect(AppL10n.current, isA<AppLocalizationsEn>());
    expect(AppL10n.current.settingsLanguageSystem, 'Follow system');

    // An unknown language when already in English is still a no-op.
    expect(AppL10n.apply(const Locale('de', 'DE')), isFalse);
    expect(AppL10n.locale, const Locale('en'));
  });

  test('notifies listeners once per real change and not on repeats', () {
    final observed = <Locale>[];
    void listener() => observed.add(AppL10n.locale);
    AppL10n.addListener(listener);
    addTearDown(() => AppL10n.removeListener(listener));

    expect(AppL10n.apply(const Locale('zh')), isFalse);
    expect(observed, isEmpty);

    expect(AppL10n.apply(const Locale('en')), isTrue);
    expect(observed, const <Locale>[Locale('en')]);

    expect(AppL10n.apply(const Locale('en')), isFalse);
    expect(AppL10n.apply(const Locale('fr')), isFalse);
    expect(observed, const <Locale>[Locale('en')]);

    expect(AppL10n.apply(const Locale('zh', 'CN')), isTrue);
    expect(observed, const <Locale>[Locale('en'), Locale('zh')]);

    AppL10n.removeListener(listener);
    expect(AppL10n.apply(const Locale('en')), isTrue);
    expect(observed, const <Locale>[
      Locale('en'),
      Locale('zh'),
    ], reason: 'a removed listener must not receive further notifications');
  });

  test(
    'delegates expose AppLocalizations and synchronous Material delegates',
    () async {
      expect(AppL10n.supportedLocales, const <Locale>[
        Locale('zh'),
        Locale('en'),
      ]);
      expect(AppL10n.delegates, contains(AppLocalizations.delegate));
      expect(AppL10n.delegates, contains(GlobalMaterialLocalizations.delegate));
      expect(
        AppL10n.delegates,
        containsAll(GlobalMaterialLocalizations.delegates),
      );
      expect(
        AppL10n.delegates.length,
        1 + GlobalMaterialLocalizations.delegates.length,
        reason: 'the app delegate is followed by the Material suite delegates',
      );

      for (final locale in AppL10n.supportedLocales) {
        expect(AppLocalizations.delegate.isSupported(locale), isTrue);
        final future = AppLocalizations.delegate.load(locale);
        expect(
          future,
          isA<SynchronousFuture<AppLocalizations>>(),
          reason: 'loading $locale must be synchronous to avoid a flash',
        );
        final loaded = await future;
        expect(loaded.localeName, locale.languageCode);
        expect(loaded.settingsLanguageTitle, '语言 / Language');
      }

      final zhFuture = AppLocalizations.delegate.load(const Locale('zh'));
      final enFuture = AppLocalizations.delegate.load(const Locale('en'));
      final zh = await zhFuture;
      final en = await enFuture;
      expect(zh, isA<AppLocalizationsZh>());
      expect(en, isA<AppLocalizationsEn>());
      expect(zh.settingsLanguageSystem, '跟随系统');
      expect(en.settingsLanguageSystem, 'Follow system');

      for (final locale in AppL10n.supportedLocales) {
        expect(
          GlobalMaterialLocalizations.delegate.isSupported(locale),
          isTrue,
        );
        final future = GlobalMaterialLocalizations.delegate.load(locale);
        expect(
          future,
          isA<SynchronousFuture>(),
          reason: 'Material localizations for $locale must load synchronously',
        );
        expect(await future, isA<MaterialLocalizations>());
      }
    },
  );

  test('lookupAppLocalizations returns the generated class per language', () {
    expect(
      lookupAppLocalizations(const Locale('zh')),
      isA<AppLocalizationsZh>(),
    );
    expect(
      lookupAppLocalizations(const Locale('en')),
      isA<AppLocalizationsEn>(),
    );
    expect(lookupAppLocalizations(const Locale('zh', 'CN')).localeName, 'zh');
    expect(lookupAppLocalizations(const Locale('en', 'US')).localeName, 'en');
  });

  testWidgets('context.l10n falls back to AppL10n.current without a delegate', (
    tester,
  ) async {
    AppL10n.apply(const Locale('en'));
    AppLocalizations? seen;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Builder(
          builder: (context) {
            seen = context.l10n;
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    expect(seen, isNotNull);
    expect(seen, same(AppL10n.current));
    expect(seen!.settingsLanguageSystem, 'Follow system');

    // A live change of the global locale is picked up by the next build.
    AppL10n.apply(const Locale('zh'));
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Builder(
          builder: (context) {
            seen = context.l10n;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    expect(seen!.settingsLanguageSystem, '跟随系统');
  });
}
