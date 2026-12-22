// ASR section copy: quick presets, form labels and hints, API Key hints and
// the validation snack templates in Chinese and English.
//
// Preset buttons render by stable `AsrPreset.id`: only `local` takes
// localized copy (`presetLabelLocal`); project-name presets keep
// `AsrPreset.label`, and `AsrPreset.note` is never rendered. The English
// assertions read `lookupAppLocalizations(const Locale('en'))`.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/platform/transcription_presets.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/app_test_root.dart';
import '../support/localized_app.dart';
import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';

late AppTestRoot _root;

class _AsrLocaleController extends SettingsControlsController {
  _AsrLocaleController(this._asrSettings);

  final AsrSettings _asrSettings;

  @override
  Future<AsrSettings> loadAsrSettings() async => _asrSettings;
}

Future<void> _settle(
  WidgetTester tester,
  bool Function() done, {
  required String reason,
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump(const Duration(milliseconds: 20));
  }
  await tester.pump();
}

Future<void> _pump(
  WidgetTester tester,
  AppLocale locale, {
  AsrSettings asrSettings = const AsrSettings(),
  AsrProfilesDocument? profilesDocument,
  String readyKey = 'settings-asr-base-url',
}) async {
  final c = _AsrLocaleController(asrSettings);
  if (profilesDocument != null) c.profilesDocument = profilesDocument;
  addTearDown(c.dispose);
  await pumpLocalized(
    tester,
    SettingsScreen(key: UniqueKey()),
    locale: locale,
    size: const Size(720, 6000),
    controller: c,
  );
  await _settle(
    tester,
    () =>
        find
            .byKey(const ValueKey('settings-notify-master'))
            .evaluate()
            .isNotEmpty &&
        find.byKey(ValueKey(readyKey)).evaluate().isNotEmpty,
    reason: 'ASR form rendered',
  );
}

String? _hintOf(WidgetTester tester, String key) {
  final field = tester.widget<TextField>(
    find.descendant(
      of: find.byKey(ValueKey(key)),
      matching: find.byType(TextField),
    ),
  );
  return field.decoration?.hintText;
}

Future<void> _enterField(WidgetTester tester, Key key, String text) async {
  final field = find.descendant(
    of: find.byKey(key),
    matching: find.byType(TextField),
  );
  await tester.ensureVisible(field);
  await tester.pump();
  await tester.enterText(field, text);
  await tester.pump();
}

List<String> _snackTexts(WidgetTester tester) => tester
    .widgetList<Text>(
      find.descendant(of: find.byType(SnackBar), matching: find.byType(Text)),
    )
    .map((text) => text.data ?? text.textSpan?.toPlainText() ?? '')
    .toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_settings_asr_locale_');
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() {
    installSettingsSurfaceIsolation();
    AppSettingsStore.debugFileOverride = null;
  });

  tearDown(() {
    AppSettingsStore.debugFileOverride = null;
    clearSettingsSurfaceIsolation();
  });

  testWidgets('zh: presets keep project labels, local label comes from ARB, '
      'notes are never rendered', (tester) async {
    final zh = lookupAppLocalizations(const Locale('zh'));
    await _pump(tester, AppLocale.zh);

    expect(zh.presetLabelLocal, '本地服务');
    expect(find.text('本地服务'), findsOneWidget);
    for (final preset in asrPresets) {
      final label = preset.id == 'local' ? zh.presetLabelLocal : preset.label;
      expect(
        find.descendant(
          of: find.byKey(ValueKey('settings-asr-preset-${preset.id}')),
          matching: find.text(label),
        ),
        findsOneWidget,
        reason: preset.id,
      );
      expect(
        find.text(preset.note),
        findsNothing,
        reason: 'preset note is never rendered: ${preset.id}',
      );
    }
    expect(find.text(zh.asrSettingsPresetHint), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('en: local preset label is localized while project names stay '
      'verbatim', (tester) async {
    final zh = lookupAppLocalizations(const Locale('zh'));
    final en = lookupAppLocalizations(const Locale('en'));
    await _pump(tester, AppLocale.en);

    expect(en.presetLabelLocal, 'Local service');
    expect(find.text(en.presetLabelLocal), findsOneWidget);
    expect(find.text(zh.presetLabelLocal), findsNothing);
    for (final preset in asrPresets) {
      final label = preset.id == 'local' ? en.presetLabelLocal : preset.label;
      expect(
        find.descendant(
          of: find.byKey(ValueKey('settings-asr-preset-${preset.id}')),
          matching: find.text(label),
        ),
        findsOneWidget,
        reason: preset.id,
      );
      expect(
        find.text(preset.note),
        findsNothing,
        reason: 'preset note is never rendered: ${preset.id}',
      );
    }
    expect(find.text(en.asrSettingsPresetHint), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('zh: ASR labels, hints and validation templates keep the '
      'Chinese bytes', (tester) async {
    final zh = lookupAppLocalizations(const Locale('zh'));
    await _pump(tester, AppLocale.zh);

    expect(
      zh.asrSettingsTimeoutRangeError(1000, 120000, 15000),
      '请求超时需为 1000–120000 毫秒（即 1–120 秒，默认 15000）',
    );
    expect(
      zh.asrSettingsChunkRangeError(1, 60, 6),
      '批量分块需为 1–60 的整数秒（默认 6）',
    );
    expect(zh.asrSettingsUnsavedSnack('x'), '未保存：x');
    expect(zh.asrSettingsNotTestedSnack('x'), '未实测：x');

    expect(find.text(zh.settingsSectionAsr), findsOneWidget);
    expect(find.text(zh.asrSettingsSwitchTitle), findsOneWidget);
    expect(find.text(zh.asrSettingsSubtitleUnconfigured), findsOneWidget);
    expect(find.text(zh.asrSettingsConfigureFirstHint), findsOneWidget);
    expect(find.text(zh.asrSettingsBaseUrlLabel), findsOneWidget);
    expect(find.text(zh.asrSettingsModelLabel), findsOneWidget);
    expect(find.text(zh.asrSettingsLanguageLabel), findsOneWidget);
    expect(find.text(zh.asrSettingsChunkLabel), findsOneWidget);
    expect(find.text(zh.asrSettingsTimeoutLabel), findsOneWidget);
    expect(find.text(zh.asrSettingsTestAction), findsOneWidget);
    expect(find.text(zh.asrSettingsSaveAction), findsOneWidget);
    expect(find.text(zh.asrSettingsBodyNote), findsOneWidget);
    expect(_hintOf(tester, 'settings-asr-model'), zh.asrSettingsModelHint);
    expect(_hintOf(tester, 'settings-asr-language'), zh.asrSettingsLanguageHint);
    expect(_hintOf(tester, 'settings-asr-chunk-seconds'), '默认 6');
    expect(_hintOf(tester, 'settings-asr-timeout-ms'), '默认 15000');
    expect(_hintOf(tester, 'settings-asr-api-key'), '未设置（服务端未启用鉴权时可留空）');
    expect(find.text(zh.asrSettingsClearSavedKey), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('en: ASR labels, hints and actions use generated copy', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));
    await _pump(tester, AppLocale.en);

    // The section label and the switch title share the same English copy.
    expect(find.text(en.settingsSectionAsr), findsNWidgets(2));
    expect(find.text(en.asrSettingsSwitchTitle), findsNWidgets(2));
    for (final text in <String>[
      en.asrSettingsSubtitleUnconfigured,
      en.asrSettingsConfigureFirstHint,
      en.asrSettingsBaseUrlLabel,
      en.asrSettingsModelLabel,
      en.asrSettingsLanguageLabel,
      en.asrSettingsChunkLabel,
      en.asrSettingsTimeoutLabel,
      en.asrSettingsTestAction,
      en.asrSettingsSaveAction,
      en.asrSettingsBodyNote,
    ]) {
      expect(find.text(text), findsOneWidget, reason: text);
    }
    expect(_hintOf(tester, 'settings-asr-model'), en.asrSettingsModelHint);
    expect(_hintOf(tester, 'settings-asr-language'), en.asrSettingsLanguageHint);
    expect(
      _hintOf(tester, 'settings-asr-chunk-seconds'),
      en.asrSettingsDefaultHint(AsrSettings.defaultChunkSeconds),
    );
    expect(
      _hintOf(tester, 'settings-asr-timeout-ms'),
      en.asrSettingsDefaultHint(AsrSettings.defaultTimeoutMs),
    );
    expect(_hintOf(tester, 'settings-asr-api-key'), en.asrSettingsKeyHintNone);
    expect(find.text(en.asrSettingsClearSavedKey), findsNothing);
    expect(tester.takeException(), isNull);
  });

  final hintCases = <(String, String?, String Function(AppLocalizations))>[
    ('none', null, (l) => l.asrSettingsKeyHintNone),
    (
      'keychain',
      AsrSettings.apiKeyRefKeychain,
      (l) => l.asrSettingsKeyHintKeychain,
    ),
    (
      'file',
      AsrSettings.apiKeyRefFile,
      (l) => l.asrSettingsKeyHintFile,
    ),
    (
      'memory',
      AsrSettings.apiKeyRefMemory,
      (l) => l.asrSettingsKeyHintMemory,
    ),
  ];
  for (final (name, ref, expected) in hintCases) {
    testWidgets('en: API Key hint ($name) uses the generated copy', (
      tester,
    ) async {
      final en = lookupAppLocalizations(const Locale('en'));
      await _pump(tester, AppLocale.en, asrSettings: AsrSettings(apiKeyRef: ref));

      expect(_hintOf(tester, 'settings-asr-api-key'), expected(en));
      expect(
        find.text(en.asrSettingsClearSavedKey),
        ref == null ? findsNothing : findsOneWidget,
      );
      if (ref == AsrSettings.apiKeyRefFile) {
        expect(find.text(en.asrSettingsKeyStorageFileNote), findsOneWidget);
      } else {
        expect(find.text(en.asrSettingsKeyStorageFileNote), findsNothing);
      }
      if (ref == AsrSettings.apiKeyRefMemory) {
        expect(find.text(en.asrSettingsKeyStorageMemoryNote), findsOneWidget);
      } else {
        expect(find.text(en.asrSettingsKeyStorageMemoryNote), findsNothing);
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('en: invalid chunk and timeout show generated snack copy', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));
    await _pump(tester, AppLocale.en);

    await _enterField(
      tester,
      const ValueKey('settings-asr-chunk-seconds'),
      '0',
    );
    await _enterField(
      tester,
      const ValueKey('settings-asr-timeout-ms'),
      '900',
    );
    final save = find.byKey(const ValueKey('settings-asr-save'));
    await tester.ensureVisible(save);
    await tester.pump();
    await tester.tap(save);
    await tester.pump();
    final unsaved = en.asrSettingsUnsavedSnack(
      en.asrSettingsChunkRangeError(
        AsrSettings.minChunkSeconds,
        AsrSettings.maxChunkSeconds,
        AsrSettings.defaultChunkSeconds,
      ),
    );
    await _settle(
      tester,
      () => _snackTexts(tester).contains(unsaved),
      reason: 'unsaved validation snack',
    );

    await _enterField(
      tester,
      const ValueKey('settings-asr-chunk-seconds'),
      '10',
    );
    await _enterField(
      tester,
      const ValueKey('settings-asr-timeout-ms'),
      '900',
    );
    final testButton = find.byKey(const ValueKey('settings-asr-test'));
    await tester.ensureVisible(testButton);
    await tester.pump();
    await tester.tap(testButton);
    await tester.pump();
    final notTested = en.asrSettingsNotTestedSnack(
      en.asrSettingsTimeoutRangeError(
        AsrSettings.minTimeoutMs,
        AsrSettings.maxTimeoutMs,
        AsrSettings.defaultTimeoutMs,
      ),
    );
    await _settle(
      tester,
      () => _snackTexts(tester).contains(notTested),
      reason: 'not-tested validation snack',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('en: invalid API key shows generated field error and snack', (
    tester,
  ) async {
    final zh = lookupAppLocalizations(const Locale('zh'));
    final en = lookupAppLocalizations(const Locale('en'));
    await _pump(tester, AppLocale.en);

    String? apiKeyError() => tester
        .widget<TextField>(
          find.descendant(
            of: find.byKey(const ValueKey('settings-asr-api-key')),
            matching: find.byType(TextField),
          ),
        )
        .decoration
        ?.errorText;

    await _enterField(tester, const ValueKey('settings-asr-api-key'), 'bad key');
    final save = find.byKey(const ValueKey('settings-asr-save'));
    await tester.ensureVisible(save);
    await tester.pump();
    await tester.tap(save);
    await tester.pump();
    await _settle(
      tester,
      () => _snackTexts(tester).contains(
        en.asrSettingsUnsavedSnack(en.asrSecretInvalidKeyFormat),
      ),
      reason: 'en invalid API Key save snack',
    );
    expect(apiKeyError(), en.asrSecretInvalidKeyFormat);
    expect(apiKeyError(), isNot(zh.asrSecretInvalidKeyFormat));
    expect(apiKeyError(), isNot(asrInvalidKeyMessage));

    final testButton = find.byKey(const ValueKey('settings-asr-test'));
    await tester.ensureVisible(testButton);
    await tester.pump();
    await tester.tap(testButton);
    await tester.pump();
    await _settle(
      tester,
      () => _snackTexts(tester).contains(
        en.asrSettingsNotTestedSnack(en.asrSecretInvalidKeyFormat),
      ),
      reason: 'en invalid API Key test snack',
    );
    expect(apiKeyError(), en.asrSecretInvalidKeyFormat);
    expect(find.text(asrInvalidKeyMessage), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('zh: invalid chunk and timeout show the Chinese snack copy', (
    tester,
  ) async {
    await _pump(tester, AppLocale.zh);

    await _enterField(
      tester,
      const ValueKey('settings-asr-chunk-seconds'),
      '0',
    );
    final save = find.byKey(const ValueKey('settings-asr-save'));
    await tester.ensureVisible(save);
    await tester.pump();
    await tester.tap(save);
    await tester.pump();
    final expected = lookupAppLocalizations(
      const Locale('zh'),
    ).asrSettingsUnsavedSnack('批量分块需为 1–60 的整数秒（默认 6）');
    await _settle(
      tester,
      () => _snackTexts(tester).contains(expected),
      reason: 'zh unsaved validation snack',
    );
    expect(tester.takeException(), isNull);
  });

  for (final entry in <(String, AppLocale, Locale)>[
    ('zh', AppLocale.zh, const Locale('zh')),
    ('en', AppLocale.en, const Locale('en')),
  ]) {
    final (localeName, locale, flutterLocale) = entry;
    final other = lookupAppLocalizations(
      locale == AppLocale.zh ? const Locale('en') : const Locale('zh'),
    );

    testWidgets(
      '$localeName: local engine tier, files and context copy uses generated ARB',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        await _pump(tester, locale);
        await _settle(
          tester,
          () =>
              find
                  .byKey(const ValueKey('settings-asr-local-group'))
                  .evaluate()
                  .isNotEmpty &&
              find
                  .byKey(const ValueKey('settings-asr-local-context'))
                  .evaluate()
                  .isNotEmpty,
          reason: 'local engine group rendered',
        );

        for (final expected in <String>[
          l.settingsAsrLocalTierLightweight,
          l.settingsAsrLocalTierDefault,
          l.settingsAsrLocalTierFlagship,
          l.settingsAsrLocalTierDialect,
          l.settingsAsrLocalTierMultilingual,
        ]) {
          expect(find.text(expected), findsOneWidget, reason: expected);
        }
        final defaultCard = find.byKey(
          const ValueKey('settings-asr-local-model-qwen3-asr-0.6b-8bit'),
        );
        expect(defaultCard, findsOneWidget);
        expect(
          find.descendant(
            of: defaultCard,
            matching: find.text(l.settingsAsrLocalTierDefault),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: defaultCard,
            matching: find.text(l.settingsAsrLocalFilesLine(9)),
          ),
          findsOneWidget,
        );
        expect(find.text(l.settingsAsrLocalContextLabel), findsOneWidget);
        expect(find.text(l.settingsAsrLocalContextHelp), findsOneWidget);
        expect(
          _hintOf(tester, 'settings-asr-local-context'),
          l.settingsAsrLocalContextHint,
        );
        for (final forbidden in <String>{
          other.settingsAsrLocalTierLightweight,
          other.settingsAsrLocalTierDefault,
          other.settingsAsrLocalTierFlagship,
          other.settingsAsrLocalTierDialect,
          other.settingsAsrLocalTierMultilingual,
          other.settingsAsrLocalFilesLine(9),
          other.settingsAsrLocalContextLabel,
          other.settingsAsrLocalContextHint,
          other.settingsAsrLocalContextHelp,
        }) {
          expect(
            find.text(forbidden),
            findsNothing,
            reason: 'other locale copy leaked: $forbidden',
          );
        }
        expect(
          find.byKey(const ValueKey('settings-asr-local-model-upgraded')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '$localeName: legacy local profile shows the localized upgrade hint',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        await _pump(
          tester,
          locale,
          readyKey: 'settings-asr-local-model-upgraded',
          profilesDocument: AsrProfilesDocument(
            activeProfileId: AsrLocalEngineOptions.profileId,
            profiles: <AsrProfile>[
              AsrProfile(
                id: AsrLocalEngineOptions.profileId,
                label: 'Local',
                provider: AsrProviderIds.inference,
                mode: AsrMode.batch,
                options: const <String, Object?>{
                  AsrLocalEngineOptions.optionEngine:
                      AsrLocalEngineOptions.enginePcm2text,
                  AsrLocalEngineOptions.optionModelId: 'qwen3-asr-0.6b-q4km',
                },
              ),
            ],
          ),
        );
        await _settle(
          tester,
          () =>
              find
                  .byKey(const ValueKey('settings-asr-local-model-upgraded'))
                  .evaluate()
                  .isNotEmpty,
          reason: 'upgrade hint rendered',
        );
        final hint = find.byKey(
          const ValueKey('settings-asr-local-model-upgraded'),
        );
        expect(hint, findsOneWidget);
        expect(tester.widget<Text>(hint).data, l.settingsAsrLocalModelUpgraded);
        expect(find.text(other.settingsAsrLocalModelUpgraded), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
