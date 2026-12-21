import 'package:material_ui/material_ui.dart';

import 'generated/app_localizations.dart';

export 'generated/app_localizations.dart';

/// Persisted language preference. [persistedName] is the ASCII wire/JSON value
/// and is never translated.
enum AppLocale {
  system('system'),
  zh('zh'),
  en('en');

  const AppLocale(this.persistedName);

  final String persistedName;

  /// Unknown, damaged, or wrong-typed values fall back to the documented
  /// default, and the original file is left untouched.
  static AppLocale parse(Object? raw) {
    for (final value in values) {
      if (value.persistedName == raw) return value;
    }
    return AppLocale.system;
  }

  /// The explicit locale for [flutterLocale], or null when following the
  /// system.
  Locale? get flutterLocale => switch (this) {
    AppLocale.system => null,
    AppLocale.zh => const Locale('zh'),
    AppLocale.en => const Locale('en'),
  };
}

/// Resolves "follow system" to a runtime locale. Pure beyond
/// [systemLocales].
abstract final class AppLocaleResolver {
  /// Test-process pin: the shared test config sets this to Chinese so widget
  /// tests that build production roots keep the default Chinese UI.
  @visibleForTesting
  static List<Locale>? debugSystemLocalesOverride;

  static List<Locale> get systemLocales =>
      debugSystemLocalesOverride ??
      WidgetsBinding.instance.platformDispatcher.locales;

  static Locale resolve(AppLocale preference, List<Locale> systemLocales) {
    final forced = preference.flutterLocale;
    if (forced != null) return forced;
    for (final locale in systemLocales) {
      if (_isSimplifiedChinese(locale)) return const Locale('zh');
      if (locale.languageCode == 'en') return const Locale('en');
    }
    return const Locale('en');
  }

  /// Traditional Chinese (Hant / TW / HK / MO) does not count as simplified:
  /// skip it and keep looking at the next preferred language.
  static bool _isSimplifiedChinese(Locale l) =>
      l.languageCode == 'zh' &&
      l.scriptCode != 'Hant' &&
      !const {'TW', 'HK', 'MO'}.contains(l.countryCode);
}

/// Single source of truth for the runtime locale outside widget trees.
abstract final class AppL10n {
  static const List<Locale> supportedLocales = <Locale>[
    Locale('zh'),
    Locale('en'),
  ];

  /// Uses the [GlobalMaterialLocalizations] exported by `material_ui`; app
  /// code must not import `package:flutter_localizations` directly, because
  /// both packages export a class with the same name.
  static const List<LocalizationsDelegate<dynamic>> delegates =
      <LocalizationsDelegate<dynamic>>[
        AppLocalizations.delegate,
        ...GlobalMaterialLocalizations.delegates,
      ];

  static final _AppL10nNotifier _notifier = _AppL10nNotifier();
  static Locale _locale = const Locale('zh');
  static AppLocalizations _current = lookupAppLocalizations(const Locale('zh'));

  /// The only lookup entry point for non-widget layers.
  static AppLocalizations get current => _current;

  static Locale get locale => _locale;

  static bool get isZh => _locale.languageCode == 'zh';

  static void addListener(VoidCallback l) => _notifier.addListener(l);

  static void removeListener(VoidCallback l) => _notifier.removeListener(l);

  /// Switches the runtime locale; repeating the same language is a no-op.
  /// Returns whether the locale actually changed.
  static bool apply(Locale locale) {
    final next = locale.languageCode == 'zh'
        ? const Locale('zh')
        : const Locale('en');
    if (next == _locale) return false;
    _locale = next;
    _current = lookupAppLocalizations(next);
    _notifier.notify();
    return true;
  }
}

class _AppL10nNotifier extends ChangeNotifier {
  void notify() => notifyListeners();
}

extension AppL10nContextX on BuildContext {
  /// Widget-side lookup. Uses the tree's [AppLocalizations] when present and
  /// falls back to [AppL10n.current] for bare test MaterialApps without the
  /// delegate. Call from build or callbacks, not initState.
  AppLocalizations get l10n => AppLocalizations.of(this) ?? AppL10n.current;
}
