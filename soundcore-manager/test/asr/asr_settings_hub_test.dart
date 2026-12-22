// Settings 「转写服务」 Hub + profile editor + privacy disclosure.
//
// The widget tests use the fake controller (no disk/Keychain/network) and the
// generated ARB copy for both Chinese and English. Each locale runs the full
// list/selection/add/delete/badge flow.
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:anker_recorder/platform/transcription_provider_catalog.dart';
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
  final item = find.text(visibleLabel).last;
  await tester.tap(item);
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
      '$localeName: Hub lists profiles, badges, privacy and actions',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final c = _hubController();
        await pumpAsrHub(tester, controller: c, locale: locale);

        expect(find.byKey(const ValueKey('settings-asr-hub')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('settings-asr-profile-list')),
          findsOneWidget,
        );
        expect(find.text(l.settingsAsrHubTitle), findsOneWidget);
        expect(find.text(l.settingsAsrOptionOff), findsOneWidget);
        expect(find.text(l.settingsAsrGroupCloud), findsOneWidget);
        expect(find.text(l.settingsAsrGroupLocal), findsOneWidget);

        // All profiles from the document appear with localized badges.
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
        expect(
          tester
              .widget<Text>(
                find.byKey(
                  const ValueKey('settings-asr-profile-status-p_local01'),
                ),
              )
              .data,
          l.settingsAsrStatusUnverified,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-group')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-reserved')),
          findsNothing,
        );
        expect(TranscriptionModelCatalog.models, hasLength(5));
        expect(
          TranscriptionModelCatalog.defaultModelId,
          'qwen3-asr-0.6b-8bit',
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
        expect(
          find.byKey(
            const ValueKey('settings-asr-local-model-qwen3-asr-0.6b-q4km'),
          ),
          findsNothing,
          reason: 'the removed GGUF catalog id is no longer rendered',
        );
        expect(find.text(l.settingsAsrLocalPrivacyNote), findsOneWidget);

        // Radio selection only writes the active profile id: zero probes.
        await tester.ensureVisible(
          find.byKey(const ValueKey('settings-asr-profile-select-p_groq001')),
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey('settings-asr-profile-select-p_groq001')),
        );
        await tester.pump();
        expect(c.activeProfileSets, <String?>['p_groq001']);
        expect(c.activeAsrProfileId, 'p_groq001');
        expect(c.asrProbeCalls, 0, reason: 'switching must not probe');

        await tester.ensureVisible(
          find.byKey(const ValueKey('settings-asr-profile-select-off')),
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey('settings-asr-profile-select-off')),
        );
        await tester.pump();
        expect(c.activeProfileSets, <String?>['p_groq001', null]);
        expect(c.activeAsrProfileId, isNull);
        expect(c.asrProbeCalls, 0);

        // Testing a saved profile updates its verified badge.
        await tester.tap(
          find.byKey(const ValueKey('settings-asr-profile-test-p_groq001')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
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
        await tester.tap(
          find.byKey(const ValueKey('settings-asr-profile-delete-p_xfyun01')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('settings-asr-delete-dialog')),
          findsOneWidget,
        );
        expect(find.text(l.settingsAsrDeleteBody('讯飞听写')), findsOneWidget);
        final cancelInDialog = find.descendant(
          of: find.byKey(const ValueKey('settings-asr-delete-dialog')),
          matching: find.text(l.commonCancel),
        );
        await tester.tap(cancelInDialog);
        await tester.pumpAndSettle();
        expect(c.deletedProfileIds, isEmpty);
        expect(
          find.byKey(const ValueKey('settings-asr-profile-p_xfyun01')),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const ValueKey('settings-asr-profile-delete-p_xfyun01')),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('settings-asr-delete-confirm')),
        );
        await tester.pumpAndSettle();
        expect(c.deletedProfileIds, <String>['p_xfyun01']);
        expect(
          find.byKey(const ValueKey('settings-asr-profile-p_xfyun01')),
          findsNothing,
        );
      },
    );

    testWidgets(
      '$localeName: profile editor renders dynamic credentials, options, and privacy',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final c = _hubController();
        await pumpAsrHub(tester, controller: c, locale: locale);

        // Edit an OpenAI-compatible profile: existing values prefilled, key
        // field shown, privacy card names the configured host, no local-only
        // notice in place of cloud disclosure.
        await openProfileEditor(tester, 'p_groq001');
        expect(
          _fieldText(tester, const ValueKey('settings-asr-label')),
          'Groq',
        );
        expect(
          _fieldText(tester, const ValueKey('settings-asr-base-url')),
          'https://api.groq.com/openai',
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
          find.byKey(const ValueKey('settings-asr-option-fieldProfile')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-clear-key')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-privacy')),
          findsOneWidget,
        );
        expect(
          find.text(l.settingsAsrPrivacyBody('api.groq.com')),
          findsOneWidget,
        );
        expect(find.text(l.settingsAsrPrivacyAudio), findsOneWidget);
        expect(find.text(l.settingsAsrPrivacyWhen), findsOneWidget);
        expect(find.text(l.settingsAsrPrivacyCredentials), findsOneWidget);
        expect(
          find.text(l.settingsAsrPrivacyRetention(l.settingsAsrProviderOpenAi)),
          findsOneWidget,
        );

        // Local profile editor has no cloud privacy card.
        await openProfileEditor(tester, 'p_local01');
        expect(
          find.byKey(const ValueKey('settings-asr-privacy')),
          findsNothing,
        );

        // Add service: picker lists catalog presets, selecting Doubao enters the
        // editor with provider-specific fields/options and disclosure.
        final add = find.byKey(const ValueKey('settings-asr-add'));
        await tester.ensureVisible(add);
        await tester.pump();
        await tester.tap(add);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('settings-asr-add-dialog')),
          findsOneWidget,
        );
        for (final entry in transcriptionProviderCatalog) {
          expect(
            find.byKey(ValueKey('settings-asr-preset-${entry.id}')),
            findsOneWidget,
            reason: entry.id,
          );
        }
        await tester.tap(
          find.byKey(const ValueKey('settings-asr-preset-doubao')),
        );
        await tester.pumpAndSettle();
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
          find.byKey(const ValueKey('settings-asr-option-authMode')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-option-resourceId')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-privacy')),
          findsOneWidget,
        );
        expect(
          find.text(l.settingsAsrPrivacyBody('openspeech.bytedance.com')),
          findsOneWidget,
        );

        // Switching Doubao auth mode swaps the credential fields.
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

        // Save a new profile and verify it appears in the Hub with a badge.
        await tester.enterText(
          _textField(const ValueKey('settings-asr-label')),
          'My Doubao',
        );
        await tester.enterText(
          _textField(const ValueKey('settings-asr-api-key')),
          'sk-test-doubao',
        );
        final save = find.byKey(const ValueKey('settings-asr-save'));
        await tester.ensureVisible(save);
        await tester.pump();
        await tester.tap(save);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));
        expect(c.savedProfiles, hasLength(1));
        final saved = c.savedProfiles.single;
        expect(saved.label, 'My Doubao');
        expect(saved.provider, AsrProviderIds.doubaoStream);
        expect(saved.options['authMode'], 'apiKey');
        expect(saved.options['resourceId'], 'volc.seedasr.sauc.duration');
        expect(saved.verifiedAt, isNull);
        expect(
          find.text('My Doubao'),
          findsWidgets,
          reason: 'saved profile listed in Hub',
        );

        // iFlytek presets show their own credential fields and fileMode option.
        await tester.ensureVisible(add);
        await tester.pump();
        await tester.tap(add);
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('settings-asr-preset-xfyunLfasr')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('settings-asr-secret-app-id')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-secret-api-secret')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-option-fileMode')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-privacy')),
          findsOneWidget,
        );
        expect(
          find.text(
            l.settingsAsrPrivacyRetention(l.settingsAsrProviderXfyunLfasr),
          ),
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
    final add = find.byKey(const ValueKey('settings-asr-add'));
    await tester.ensureVisible(add);
    await tester.pump();
    await tester.tap(add);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('settings-asr-preset-openai')));
    await tester.pumpAndSettle();
    await tester.enterText(
      _textField(const ValueKey('settings-asr-api-key')),
      'sk-openai',
    );
    final save = find.byKey(const ValueKey('settings-asr-save'));
    await tester.ensureVisible(save);
    await tester.pump();
    await tester.tap(save);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(c.savedProfiles, hasLength(1));
    final saved = c.savedProfiles.single;
    expect(saved.provider, AsrProviderIds.openAi);
    expect(saved.options['fieldProfile'], 'openai');
    expect(saved.options['languageField'], 'languages[]');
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
    expect(find.text(l.settingsAsrProfileBlocked), findsOneWidget);
    final retry = find.byKey(
      const ValueKey('settings-asr-profiles-blocked-retry'),
    );
    await tester.ensureVisible(retry);
    await tester.tap(retry);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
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
    final discard = find.byKey(
      const ValueKey('settings-asr-profiles-blocked-discard'),
    );
    await tester.ensureVisible(discard);
    await tester.tap(discard);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(c.discardPendingCalls, 1);
    expect(
      find.byKey(const ValueKey('settings-asr-profiles-blocked')),
      findsNothing,
    );
  });

}
