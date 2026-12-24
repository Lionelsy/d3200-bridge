// Settings 「语音转文字」 cloud/custom Hub, mode switch, profile editor modal
// and privacy disclosure. Uses the fake controller and generated ARB copy.
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/asr_hub_test_helpers.dart';
import '../support/settings_controls_fakes.dart';

AsrProfile _profile({
  required String id,
  required String label,
  required String provider,
  String baseUrl = '',
  String model = '',
  AsrMode mode = AsrMode.auto,
  Map<String, Object?> options = const <String, Object?>{},
  String? secretRef,
  String? verifiedAt,
}) => AsrProfile(
  id: id,
  label: label,
  provider: provider,
  baseUrl: baseUrl,
  model: model,
  mode: mode,
  options: options,
  secretRef: secretRef,
  verifiedAt: verifiedAt,
);

SettingsControlsController _hubController() {
  final c = SettingsControlsController();
  c.profilesDocument = AsrProfilesDocument(
    activeProfileId: 'p_doubao1',
    profiles: <AsrProfile>[
      _profile(
        id: 'p_doubao1',
        label: '豆包流式',
        provider: AsrProviderIds.doubaoStream,
        mode: AsrMode.stream,
        options: const <String, Object?>{
          'resourceId': 'volc.seedasr.sauc.duration',
          'authMode': 'appKey',
        },
        secretRef: 'memory:p_doubao1',
        verifiedAt: '2026-12-20T10:00:00Z',
      ),
      _profile(
        id: 'p_groq001',
        label: 'Groq',
        provider: AsrProviderIds.openAi,
        baseUrl: 'https://api.groq.com/openai',
        model: 'whisper-large-v3-turbo',
        mode: AsrMode.batch,
        options: const <String, Object?>{'fieldProfile': 'openai'},
        secretRef: 'memory:p_groq001',
      ),
      _profile(
        id: 'p_xfyun01',
        label: '讯飞听写',
        provider: AsrProviderIds.xfyunIat,
        mode: AsrMode.stream,
        secretRef: 'memory:p_xfyun01',
      ),
      _profile(
        id: 'p_local01',
        label: '本地推理',
        provider: AsrProviderIds.inference,
        baseUrl: 'http://127.0.0.1:8080',
        mode: AsrMode.batch,
      ),
    ],
  );
  c.profileCredentials = <String, AsrProfileCredentialStatus>{
    'p_doubao1': AsrProfileCredentialStatus.complete,
    'p_groq001': AsrProfileCredentialStatus.complete,
    'p_xfyun01': AsrProfileCredentialStatus.missing,
    'p_local01': AsrProfileCredentialStatus.complete,
  };
  return c;
}

Finder _textField(Key key) =>
    find.descendant(of: find.byKey(key), matching: find.byType(TextField));

String _fieldText(WidgetTester tester, Key key) =>
    tester.widget<TextField>(_textField(key)).controller!.text;

Future<void> _selectDropdown(
  WidgetTester tester,
  String key,
  String visibleLabel,
) async {
  final finder = find.byKey(ValueKey(key));
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pumpAndSettle();
  await tester.tap(find.text(visibleLabel).last);
  await tester.pumpAndSettle();
}

Future<void> _chooseVendor(WidgetTester tester, String presetId) async {
  final vendor = find.byKey(const ValueKey('settings-asr-vendor'));
  await tester.ensureVisible(vendor);
  await tester.tap(vendor);
  await tester.pumpAndSettle();
  final preset = find.byKey(ValueKey('settings-asr-preset-$presetId'));
  expect(preset, findsOneWidget, reason: 'preset $presetId exists');
  await tester.tap(preset);
  await tester.pumpAndSettle();
}

Future<void> _tapKey(WidgetTester tester, String key) async {
  final finder = find.byKey(ValueKey(key));
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  for (final entry in <(AppLocale, Locale)>[
    (AppLocale.zh, const Locale('zh')),
    (AppLocale.en, const Locale('en')),
  ]) {
    final locale = entry.$1;
    final flutterLocale = entry.$2;
    final localeName = locale == AppLocale.zh ? 'zh' : 'en';

    testWidgets(
      '$localeName: cloud mode lists profiles, badges and actions',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final c = _hubController();
        c.asrEnabled = true;
        await pumpAsrHub(tester, controller: c, locale: locale);

        expect(find.byKey(const ValueKey('settings-asr-hub')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('settings-asr-mode-choice')),
          findsOneWidget,
        );
        expect(find.text(l.settingsAsrModeOff), findsOneWidget);
        expect(find.text(l.settingsAsrModeLocal), findsOneWidget);
        expect(find.text(l.settingsAsrModeCloud), findsOneWidget);
        expect(
          find.byKey(const ValueKey('settings-asr-cloud-panel')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-panel')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-profile-list')),
          findsOneWidget,
        );
        for (final id in <String>[
          'p_doubao1',
          'p_groq001',
          'p_xfyun01',
          'p_local01',
        ]) {
          expect(
            find.byKey(ValueKey('settings-asr-profile-$id')),
            findsOneWidget,
            reason: id,
          );
        }
        expect(
          tester
              .widget<Text>(
                find.byKey(
                  const ValueKey('settings-asr-profile-status-p_doubao1'),
                ),
              )
              .data,
          l.settingsAsrStatusVerified,
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(
                  const ValueKey('settings-asr-profile-status-p_groq001'),
                ),
              )
              .data,
          l.settingsAsrStatusUnverified,
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(
                  const ValueKey('settings-asr-profile-status-p_xfyun01'),
                ),
              )
              .data,
          l.settingsAsrStatusCredentialMissing,
        );
        expect(find.text(l.settingsAsrAutoSubtitle), findsOneWidget);
        expect(
          find.byKey(const ValueKey('settings-asr-auto-switch')),
          findsOneWidget,
        );
        expect(find.text(l.settingsAsrAddProfile), findsOneWidget);

        // Selecting a supported profile only writes the active id; zero probes.
        await _tapKey(tester, 'settings-asr-profile-select-p_groq001');
        expect(c.activeProfileSets, <String?>['p_groq001']);
        expect(c.activeAsrProfileId, 'p_groq001');
        expect(c.asrProbeCalls, 0, reason: 'switching must not probe');

        // Testing a saved profile updates its verified badge.
        await _tapKey(tester, 'settings-asr-profile-test-p_groq001');
        expect(c.testedProfileIds, <String>['p_groq001']);
        expect(
          tester
              .widget<Text>(
                find.byKey(
                  const ValueKey('settings-asr-profile-status-p_groq001'),
                ),
              )
              .data,
          l.settingsAsrStatusVerified,
        );

        // Delete requires confirmation; cancel preserves the profile.
        await _tapKey(tester, 'settings-asr-profile-delete-p_xfyun01');
        expect(
          find.byKey(const ValueKey('settings-asr-delete-dialog')),
          findsOneWidget,
        );
        expect(find.text(l.settingsAsrDeleteBody('讯飞听写')), findsOneWidget);
        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('settings-asr-delete-dialog')),
            matching: find.text(l.commonCancel),
          ),
        );
        await tester.pumpAndSettle();
        expect(c.deletedProfileIds, isEmpty);
        expect(
          find.byKey(const ValueKey('settings-asr-profile-p_xfyun01')),
          findsOneWidget,
        );
        await _tapKey(tester, 'settings-asr-profile-delete-p_xfyun01');
        await _tapKey(tester, 'settings-asr-delete-confirm');
        expect(c.deletedProfileIds, <String>['p_xfyun01']);
        expect(
          find.byKey(const ValueKey('settings-asr-profile-p_xfyun01')),
          findsNothing,
        );

        // Off mode shows only the short note and hides auto-transcribe; it
        // turns off an already enabled switch as well.
        await tester.tap(find.text(l.settingsAsrModeOff));
        await tester.pumpAndSettle();
        expect(c.activeAsrProfileId, isNull);
        expect(c.asrEnabled, isFalse);
        expect(
          find.byKey(const ValueKey('settings-asr-off-note')),
          findsOneWidget,
        );
        expect(find.text(l.settingsAsrOffNote), findsOneWidget);
        expect(
          find.byKey(const ValueKey('settings-asr-cloud-panel')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-auto-switch')),
          findsNothing,
        );
      },
    );

    testWidgets(
      '$localeName: profile editor modal keeps required fields up front and options in advanced',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final c = _hubController();
        await pumpAsrHub(tester, controller: c, locale: locale);

        await openProfileEditor(tester, 'p_groq001');
        expect(
          find.byKey(const ValueKey('settings-asr-profile-dialog')),
          findsOneWidget,
        );
        expect(
          _fieldText(tester, const ValueKey('settings-asr-label')),
          'Groq',
        );
        expect(
          _fieldText(tester, const ValueKey('settings-asr-model')),
          'whisper-large-v3-turbo',
        );
        expect(
          find.byKey(const ValueKey('settings-asr-api-key')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-base-url')),
          findsNothing,
          reason: 'optional endpoint sits under advanced settings',
        );
        expect(
          find.byKey(const ValueKey('settings-asr-option-fieldProfile')),
          findsNothing,
          reason: 'protocol/profile options sit under advanced settings',
        );
        expect(
          find.byKey(const ValueKey('settings-asr-privacy')),
          findsOneWidget,
        );
        expect(
          find.text(l.settingsAsrPrivacyShort('api.groq.com')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-privacy-link')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-privacy-audio')),
          findsNothing,
          reason: 'legacy multi-line privacy card is gone',
        );

        await _tapKey(tester, 'settings-asr-advanced-toggle');
        expect(
          _fieldText(tester, const ValueKey('settings-asr-base-url')),
          'https://api.groq.com/openai',
        );
        expect(
          find.byKey(const ValueKey('settings-asr-option-fieldProfile')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-language')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-chunk-seconds')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-timeout-ms')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-clear-key')),
          findsOneWidget,
        );
        await _tapKey(tester, 'settings-asr-dialog-close');

        // A native /inference profile shows the required address up front.
        await openProfileEditor(tester, 'p_local01');
        expect(
          _fieldText(tester, const ValueKey('settings-asr-base-url')),
          'http://127.0.0.1:8080',
        );
        expect(
          find.byKey(const ValueKey('settings-asr-model')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-privacy')),
          findsOneWidget,
        );
        expect(
          find.text(l.settingsAsrPrivacyShort('127.0.0.1')),
          findsOneWidget,
        );
        await _tapKey(tester, 'settings-asr-dialog-close');
      },
    );

    testWidgets(
      '$localeName: add service dialog switches vendor preset and saves/activates',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final c = _hubController();
        await pumpAsrHub(tester, controller: c, locale: locale);

        await _tapKey(tester, 'settings-asr-add');
        expect(
          find.byKey(const ValueKey('settings-asr-profile-dialog')),
          findsOneWidget,
        );
        expect(
          _fieldText(tester, const ValueKey('settings-asr-label')),
          l.settingsAsrProviderOpenAi,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-api-key')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-model')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-base-url')),
          findsNothing,
        );
        expect(
          find.text(l.settingsAsrPrivacyShort('api.openai.com')),
          findsOneWidget,
        );

        await _chooseVendor(tester, 'doubao');
        expect(
          _fieldText(tester, const ValueKey('settings-asr-label')),
          l.settingsAsrProviderDoubao,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-secret-app-id')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-secret-access-token')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-api-key')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-model')),
          findsNothing,
        );
        expect(
          find.text(l.settingsAsrPrivacyShort('openspeech.bytedance.com')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-privacy-link')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-option-authMode')),
          findsNothing,
        );
        await _tapKey(tester, 'settings-asr-advanced-toggle');
        expect(
          find.byKey(const ValueKey('settings-asr-option-authMode')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-option-resourceId')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-base-url')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-language')),
          findsOneWidget,
        );
        await _selectDropdown(
          tester,
          'settings-asr-option-authMode',
          l.settingsAsrOptionAuthModeSingle,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-api-key')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-secret-app-id')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-secret-access-token')),
          findsNothing,
        );

        await tester.enterText(
          _textField(const ValueKey('settings-asr-label')),
          'My Doubao',
        );
        await tester.enterText(
          _textField(const ValueKey('settings-asr-api-key')),
          'sk-test-doubao',
        );
        await _tapKey(tester, 'settings-asr-save');
        expect(c.savedProfiles, hasLength(1));
        final saved = c.savedProfiles.single;
        expect(saved.label, 'My Doubao');
        expect(saved.provider, AsrProviderIds.doubaoStream);
        expect(saved.options['authMode'], 'apiKey');
        expect(saved.options['resourceId'], 'volc.seedasr.sauc.duration');
        expect(saved.verifiedAt, isNull);
        expect(c.activeAsrProfileId, saved.id);
        expect(
          find.byKey(const ValueKey('settings-asr-profile-dialog')),
          findsNothing,
        );
        expect(find.text('My Doubao'), findsWidgets);

        // iFlytek file transcription shows its own credentials and fileMode.
        await _tapKey(tester, 'settings-asr-add');
        await _chooseVendor(tester, 'xfyunLfasr');
        expect(
          find.byKey(const ValueKey('settings-asr-secret-app-id')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-secret-api-secret')),
          findsOneWidget,
        );
        expect(
          find.text(l.settingsAsrPrivacyShort('raasr.xfyun.cn')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-option-fileMode')),
          findsNothing,
        );
        await _tapKey(tester, 'settings-asr-advanced-toggle');
        expect(
          find.byKey(const ValueKey('settings-asr-option-fileMode')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('OpenAI preset editor saves the languages[] languageField option', (
    tester,
  ) async {
    final c = _hubController();
    await pumpAsrHub(tester, controller: c, locale: AppLocale.zh);
    await _tapKey(tester, 'settings-asr-add');
    await tester.enterText(
      _textField(const ValueKey('settings-asr-api-key')),
      'sk-openai',
    );
    await _tapKey(tester, 'settings-asr-save');
    expect(c.savedProfiles, hasLength(1));
    final saved = c.savedProfiles.single;
    expect(saved.provider, AsrProviderIds.openAi);
    expect(saved.options['fieldProfile'], 'openai');
    expect(saved.options['languageField'], 'languages[]');
    expect(c.activeAsrProfileId, saved.id);
  });

  testWidgets('unsupported legacy provider profile is visible and deletable', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    final c = _hubController();
    c.profilesDocument = c.profilesDocument.copyWith(
      profiles: <AsrProfile>[
        ...c.profilesDocument.profiles,
        _profile(
          id: 'p_legacy1',
          label: '旧版百炼',
          provider: 'dashscopeParaformer',
          model: 'paraformer-realtime-v2',
          secretRef: 'memory:p_legacy1',
        ),
      ],
    );
    await pumpAsrHub(tester, controller: c, locale: AppLocale.zh);
    expect(
      find.byKey(const ValueKey('settings-asr-profile-p_legacy1')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<Text>(
            find.byKey(
              const ValueKey('settings-asr-profile-status-p_legacy1'),
            ),
          )
          .data,
      l.settingsAsrUnsupportedProfile,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-profile-edit-p_legacy1')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-profile-test-p_legacy1')),
      findsNothing,
    );
    final select = tester.widget<IconButton>(
      find.byKey(const ValueKey('settings-asr-profile-select-p_legacy1')),
    );
    expect(select.onPressed, isNull);
    await _tapKey(tester, 'settings-asr-profile-delete-p_legacy1');
    await _tapKey(tester, 'settings-asr-delete-confirm');
    expect(c.deletedProfileIds, <String>['p_legacy1']);
    expect(
      find.byKey(const ValueKey('settings-asr-profile-p_legacy1')),
      findsNothing,
    );
  });

  testWidgets('local mode creates the local profile and opens the models dialog', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    final c = _hubController();
    await pumpAsrHub(tester, controller: c, locale: AppLocale.zh);
    // Start from off so selecting local creates the fixed local profile.
    await tester.tap(find.text(l.settingsAsrModeOff));
    await tester.pumpAndSettle();
    expect(c.activeAsrProfileId, isNull);
    await tester.tap(find.text(l.settingsAsrModeLocal));
    await tester.pumpAndSettle();
    expect(c.activeAsrProfileId, AsrLocalEngineOptions.profileId);
    expect(
      c.savedProfiles.single.provider,
      AsrProviderIds.inference,
    );
    expect(
      c.savedProfiles.single.options[AsrLocalEngineOptions.optionEngine],
      AsrLocalEngineOptions.enginePcm2text,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-local-panel')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-cloud-panel')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-local-download-recommended')),
      findsOneWidget,
    );
    expect(
      find.text(l.settingsAsrManageModels(0, 3)),
      findsOneWidget,
    );
    expect(TranscriptionModelCatalog.models, hasLength(3));
    expect(
      find.byKey(const ValueKey('settings-asr-local-advanced-toggle')),
      findsOneWidget,
    );
    await _tapKey(tester, 'settings-asr-manage-models');
    expect(
      find.byKey(const ValueKey('settings-asr-local-models-dialog')),
      findsOneWidget,
    );
    for (final model in TranscriptionModelCatalog.models) {
      final card = find.byKey(
        ValueKey('settings-asr-local-model-${model.id}'),
      );
      expect(card, findsOneWidget, reason: model.id);
      expect(
        find.descendant(
          of: card,
          matching: find.text(l.settingsAsrLocalRecommendedBadge),
        ),
        model.recommended ? findsOneWidget : findsNothing,
        reason: model.id,
      );
    }
    expect(find.text(l.settingsAsrLocalPrivacyNote), findsOneWidget);
    await _tapKey(tester, 'settings-asr-local-models-done');
    expect(
      find.byKey(const ValueKey('settings-asr-local-models-dialog')),
      findsNothing,
    );
  });

  testWidgets('blocked transaction banner exposes retry and discard actions', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    final c = _hubController();
    c.asrProfilesBlocked = true;
    await pumpAsrHub(tester, controller: c, locale: AppLocale.zh);

    expect(
      find.byKey(const ValueKey('settings-asr-profiles-blocked')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey('settings-asr-profiles-blocked')),
          )
          .data,
      l.settingsAsrProfileBlocked,
    );
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey('settings-asr-auto-reason')),
          )
          .data,
      l.settingsAsrProfileBlocked,
    );
    await _tapKey(tester, 'settings-asr-profiles-blocked-retry');
    expect(c.retryPendingCalls, 1);
    expect(
      find.byKey(const ValueKey('settings-asr-profiles-blocked')),
      findsNothing,
    );
  });

  testWidgets('blocked transaction banner discard action calls the controller', (
    tester,
  ) async {
    final c = _hubController();
    c.asrProfilesBlocked = true;
    await pumpAsrHub(tester, controller: c, locale: AppLocale.zh);
    await _tapKey(tester, 'settings-asr-profiles-blocked-discard');
    expect(c.discardPendingCalls, 1);
    expect(
      find.byKey(const ValueKey('settings-asr-profiles-blocked')),
      findsNothing,
    );
  });
}
