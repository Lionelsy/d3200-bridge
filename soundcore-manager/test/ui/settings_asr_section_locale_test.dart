// ASR settings Hub copy in Chinese and English: mode switch and off note,
// local panel, models dialog and advanced options, cloud profile rows, the
// add/edit profile modal (required fields, advanced section, privacy line,
// vendor switch, secret visibility), auto-transcribe switch and validation
// messages. English assertions read `lookupAppLocalizations(const Locale('en'))`.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/model_transfer.dart';
import 'package:anker_recorder/platform/transcription_engine_service.dart';
import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:anker_recorder/platform/transcription_model_store.dart';
import 'package:anker_recorder/platform/transcription_provider_catalog.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/app_test_root.dart';
import '../support/localized_app.dart';
import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';

late AppTestRoot _root;

void _ignoreLog(String message) {}

class _FakeTransferPlatform implements ModelTransferPlatform {
  @override
  Future<int> availableDiskBytes(String path) async => 8 * 1024 * 1024 * 1024;

  @override
  Future<Map<String, Object?>> systemProxySettings() async =>
      const <String, Object?>{};

  @override
  Future<int> beginActivity(String reason) async => 1;

  @override
  Future<void> endActivity(int id) async {}
}

class _FakeModelStore extends TranscriptionModelStore {
  _FakeModelStore() : super(platform: _FakeTransferPlatform());

  final Map<String, TranscriptionModelState> _states =
      <String, TranscriptionModelState>{};

  void setModelState(
    String modelId,
    TranscriptionModelStatus status, {
    int downloaded = 0,
    int? total,
    String? error,
  }) {
    final model = TranscriptionModelCatalog.byId(modelId);
    _states[modelId] = TranscriptionModelState(
      modelId: modelId,
      status: status,
      downloadedBytes: downloaded,
      totalBytes: total ?? model?.bytes ?? 0,
      error: error,
    );
    notifyListeners();
  }

  @override
  Future<void> refresh() async {}

  @override
  TranscriptionModelState stateFor(String modelId) {
    final existing = _states[modelId];
    if (existing != null) return existing;
    final model = TranscriptionModelCatalog.byId(modelId);
    return TranscriptionModelState(
      modelId: modelId,
      status: TranscriptionModelStatus.notDownloaded,
      totalBytes: model?.bytes ?? 0,
    );
  }

  @override
  TranscriptionModelState stateOf(TranscriptionModel model) =>
      stateFor(model.id);

  @override
  Future<void> download(TranscriptionModel model, {String? mirrorUrl}) async {}

  @override
  Future<void> cancel(String modelId) async {}

  @override
  Future<void> deleteModel(String modelId) async {
    setModelState(modelId, TranscriptionModelStatus.notDownloaded);
  }
}

class _FakeEngineService extends TranscriptionEngineService {
  _FakeEngineService()
    : _health = ValueNotifier<TranscriptionEngineHealth>(
        const TranscriptionEngineHealth(
          state: TranscriptionEngineState.stopped,
        ),
      ),
      super.forTesting(logSink: _ignoreLog);

  final ValueNotifier<TranscriptionEngineHealth> _health;
  int releaseCalls = 0;

  @override
  ValueListenable<TranscriptionEngineHealth> get health => _health;

  void emit(TranscriptionEngineState state) {
    _health.value = TranscriptionEngineHealth(
      state: state,
      port: state == TranscriptionEngineState.ready ? 43210 : null,
    );
  }

  @override
  Future<void> releaseNow() async {
    releaseCalls++;
    _health.value = const TranscriptionEngineHealth(
      state: TranscriptionEngineState.stopped,
    );
  }
}

AsrProfile _profile({
  required String id,
  required String label,
  required String provider,
  String baseUrl = '',
  String model = '',
  String language = '',
  AsrMode mode = AsrMode.auto,
  int chunkSeconds = 6,
  int timeoutMs = 15000,
  Map<String, Object?> options = const <String, Object?>{},
  String? secretRef,
  String? verifiedAt,
}) => AsrProfile(
  id: id,
  label: label,
  provider: provider,
  baseUrl: baseUrl,
  model: model,
  language: language,
  mode: mode,
  chunkSeconds: chunkSeconds,
  timeoutMs: timeoutMs,
  options: options,
  secretRef: secretRef,
  verifiedAt: verifiedAt,
);

AsrProfile _localProfile({
  String? modelId,
  Map<String, Object?> extraOptions = const <String, Object?>{},
}) => _profile(
  id: AsrLocalEngineOptions.profileId,
  label: 'Built-in local engine',
  provider: AsrProviderIds.inference,
  mode: AsrMode.batch,
  options: <String, Object?>{
    AsrLocalEngineOptions.optionEngine: AsrLocalEngineOptions.enginePcm2text,
    AsrLocalEngineOptions.optionModelId:
        modelId ?? TranscriptionModelCatalog.defaultModelId,
    ...extraOptions,
  },
);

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

Future<SettingsControlsController> _pump(
  WidgetTester tester,
  AppLocale locale, {
  List<AsrProfile> profiles = const <AsrProfile>[],
  String? activeProfileId,
  Map<String, AsrProfileCredentialStatus> credentials =
      const <String, AsrProfileCredentialStatus>{},
  bool asrEnabled = false,
  _FakeModelStore? modelStore,
  _FakeEngineService? engineService,
}) async {
  final c = SettingsControlsController();
  c.profilesDocument = AsrProfilesDocument(
    activeProfileId: activeProfileId,
    profiles: profiles,
  );
  c.profileCredentials = Map<String, AsrProfileCredentialStatus>.of(
    credentials,
  );
  c.asrEnabled = asrEnabled;
  addTearDown(c.dispose);
  await pumpLocalized(
    tester,
    SettingsScreen(
      key: UniqueKey(),
      transcriptionModelStore: modelStore ?? _FakeModelStore(),
      transcriptionEngineService: engineService ?? _FakeEngineService(),
    ),
    locale: locale,
    size: const Size(720, 6000),
    controller: c,
  );
  await _settle(
    tester,
    () => find.byKey(const ValueKey('settings-asr-hub')).evaluate().isNotEmpty,
    reason: 'ASR Hub rendered',
  );
  return c;
}

Finder _textFieldFinder(Key key) =>
    find.descendant(of: find.byKey(key), matching: find.byType(TextField));

String _fieldText(WidgetTester tester, Key key) =>
    tester.widget<TextField>(_textFieldFinder(key)).controller!.text;

String? _hintOf(WidgetTester tester, String key) {
  final field = tester.widget<TextField>(_textFieldFinder(ValueKey(key)));
  return field.decoration?.hintText;
}

String? _errorOf(WidgetTester tester, String key) {
  final field = tester.widget<TextField>(_textFieldFinder(ValueKey(key)));
  return field.decoration?.errorText;
}

Future<void> _enterField(WidgetTester tester, Key key, String text) async {
  final field = _textFieldFinder(key);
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

String _expectedModelSize(int bytes) {
  const int mib = 1024 * 1024;
  const int gib = 1024 * mib;
  if (bytes >= gib) {
    return '${(bytes / gib).toStringAsFixed(2)} GiB';
  }
  return '${(bytes / mib).round()} MiB';
}

String? _tierLabel(String tier, AppLocalizations l) {
  return switch (tier.trim().toLowerCase()) {
    'default' => l.settingsAsrLocalTierDefault,
    'flagship' => l.settingsAsrLocalTierFlagship,
    'multilingual' => l.settingsAsrLocalTierMultilingual,
    _ => null,
  };
}

String _catalogLabel(AsrProviderCatalogEntry entry, AppLocalizations l) {
  return switch (entry.id) {
    'openai' => l.settingsAsrProviderOpenAi,
    'groq' => l.settingsAsrProviderGroq,
    'siliconflow' => l.settingsAsrProviderSiliconflow,
    'together' => l.settingsAsrProviderTogether,
    'mistral' => l.settingsAsrProviderMistral,
    'custom' => l.settingsAsrProviderCustom,
    'local' => l.presetLabelLocal,
    'dashscope' => l.settingsAsrProviderBailian,
    'doubao' => l.settingsAsrProviderDoubao,
    'xfyunIat' => l.settingsAsrProviderXfyunIat,
    'xfyunLfasr' => l.settingsAsrProviderXfyunLfasr,
    'xfyunRtasr' => l.settingsAsrProviderXfyunRtasr,
    _ => entry.label,
  };
}

Future<void> _tapKey(WidgetTester tester, String key) async {
  final finder = find.byKey(ValueKey(key));
  expect(finder, findsOneWidget, reason: key);
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _tapAction(WidgetTester tester, String key) async {
  final finder = find.byKey(ValueKey(key));
  expect(finder, findsOneWidget, reason: key);
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pump();
}

Future<void> _tapMode(WidgetTester tester, String label) async {
  final control = find.byKey(const ValueKey('settings-asr-mode-choice'));
  expect(control, findsOneWidget, reason: 'ASR mode control');
  final segmentedOption = find.descendant(
    of: control,
    matching: find.text(label),
  );
  if (segmentedOption.evaluate().isNotEmpty) {
    await tester.ensureVisible(segmentedOption);
    await tester.pump();
    await tester.tap(segmentedOption);
  } else {
    await tester.tap(control);
    await tester.pumpAndSettle();
    await tester.tap(find.text(label).last);
  }
  await tester.pumpAndSettle();
}

Future<void> _chooseVendor(WidgetTester tester, String presetId) async {
  final vendor = find.byKey(const ValueKey('settings-asr-vendor'));
  await tester.ensureVisible(vendor);
  await tester.pump();
  await tester.tap(vendor);
  await tester.pumpAndSettle();
  final preset = find.byKey(ValueKey('settings-asr-preset-$presetId'));
  expect(preset, findsOneWidget, reason: 'preset $presetId in vendor menu');
  await tester.ensureVisible(preset);
  await tester.pump();
  await tester.tap(preset);
  await tester.pumpAndSettle();
}

Future<void> _clearSnack(WidgetTester tester) async {
  await tester.pumpAndSettle();
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
  expect(_snackTexts(tester), isEmpty, reason: 'snackbar dismissed');
}

Finder _inDialog(String key) => find.descendant(
  of: find.byKey(const ValueKey('settings-asr-profile-dialog')),
  matching: find.byKey(ValueKey(key)),
);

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

  for (final entry in <(AppLocale, Locale)>[
    (AppLocale.zh, const Locale('zh')),
    (AppLocale.en, const Locale('en')),
  ]) {
    final locale = entry.$1;
    final flutterLocale = entry.$2;
    final localeName = locale == AppLocale.zh ? 'zh' : 'en';
    final other = lookupAppLocalizations(
      locale == AppLocale.zh ? const Locale('en') : const Locale('zh'),
    );

    testWidgets('$localeName: off mode shows localized mode labels and note', (
      tester,
    ) async {
      final l = lookupAppLocalizations(flutterLocale);
      if (locale == AppLocale.zh) {
        expect(l.settingsAsrModeOff, '关闭');
        expect(l.settingsAsrModeLocal, '本地模型');
        expect(l.settingsAsrModeCloud, '云端 / 自定义');
        expect(
          l.settingsAsrOffNote,
          '语音转文字已关闭；可随时开启，或继续仅把录音豆当作虚拟麦克风使用。',
        );
      } else {
        expect(l.settingsAsrModeOff, 'Off');
        expect(l.settingsAsrModeLocal, 'Local');
        expect(l.settingsAsrModeCloud, 'Cloud');
        expect(
          l.settingsAsrOffNote,
          'Transcription is off. Enable it anytime, or keep using the device '
          'as a microphone.',
        );
      }
      await _pump(tester, locale);

      expect(find.byKey(const ValueKey('settings-asr-hub')), findsOneWidget);
      final modeControl = find.byKey(
        const ValueKey('settings-asr-mode-choice'),
      );
      expect(modeControl, findsOneWidget);
      for (final text in <String>[
        l.settingsAsrModeOff,
        l.settingsAsrModeLocal,
        l.settingsAsrModeCloud,
      ]) {
        expect(
          find.descendant(of: modeControl, matching: find.text(text)),
          findsOneWidget,
          reason: text,
        );
      }
      expect(find.text(l.settingsSectionAsr), findsOneWidget);
      final offNote = find.byKey(const ValueKey('settings-asr-off-note'));
      expect(offNote, findsOneWidget);
      expect(tester.widget<Text>(offNote).data, l.settingsAsrOffNote);
      expect(find.byKey(const ValueKey('settings-asr-local-panel')), findsNothing);
      expect(find.byKey(const ValueKey('settings-asr-cloud-panel')), findsNothing);
      expect(find.byKey(const ValueKey('settings-asr-auto-switch')), findsNothing);
      for (final forbidden in <String>[
        other.settingsAsrModeOff,
        other.settingsAsrModeLocal,
        other.settingsAsrModeCloud,
        other.settingsAsrOffNote,
      ]) {
        expect(
          find.text(forbidden),
          findsNothing,
          reason: 'other locale copy leaked: $forbidden',
        );
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      '$localeName: local mode creates localized profile and shows panel/auto copy',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final store = _FakeModelStore();
        final engine = _FakeEngineService();
        final c = await _pump(
          tester,
          locale,
          modelStore: store,
          engineService: engine,
        );

        await _tapMode(tester, l.settingsAsrModeLocal);
        expect(c.activeAsrProfileId, AsrLocalEngineOptions.profileId);
        expect(c.savedProfiles, hasLength(1));
        final saved = c.savedProfiles.single;
        expect(saved.label, l.settingsAsrLocalProfileLabel);
        expect(
          saved.options[AsrLocalEngineOptions.optionEngine],
          AsrLocalEngineOptions.enginePcm2text,
        );
        expect(
          saved.options[AsrLocalEngineOptions.optionModelId],
          TranscriptionModelCatalog.defaultModelId,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-panel')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-cloud-panel')),
          findsNothing,
        );

        final defaultModel = TranscriptionModelCatalog.byId(
          TranscriptionModelCatalog.defaultModelId,
        )!;
        final download = find.byKey(
          const ValueKey('settings-asr-local-download-recommended'),
        );
        expect(download, findsOneWidget);
        final downloadLabel = l.settingsAsrLocalDownloadRecommended(
          defaultModel.displayName,
          _expectedModelSize(defaultModel.bytes),
        );
        expect(
          find.descendant(of: download, matching: find.text(downloadLabel)),
          findsOneWidget,
        );
        final manage = find.byKey(const ValueKey('settings-asr-manage-models'));
        expect(manage, findsOneWidget);
        expect(
          find.descendant(
            of: manage,
            matching: find.text(
              l.settingsAsrManageModels(
                0,
                TranscriptionModelCatalog.models.length,
              ),
            ),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(
              const ValueKey('settings-asr-local-advanced-toggle'),
            ),
            matching: find.text(l.settingsAsrAdvancedOptions),
          ),
          findsOneWidget,
        );
        final engineStatus = find.byKey(
          const ValueKey('settings-asr-local-engine-status'),
        );
        expect(
          tester.widget<Text>(engineStatus).data,
          l.settingsAsrLocalEngineStatus(l.settingsAsrLocalEngineStateStopped),
        );
        final release = find.byKey(const ValueKey('settings-asr-local-release'));
        expect(
          find.descendant(
            of: release,
            matching: find.text(l.settingsAsrLocalReleaseNow),
          ),
          findsOneWidget,
        );
        expect(tester.widget<OutlinedButton>(release).onPressed, isNull);

        final auto = find.byKey(const ValueKey('settings-asr-auto-switch'));
        expect(auto, findsOneWidget);
        expect(
          find.descendant(of: auto, matching: find.text(l.asrSettingsSwitchTitle)),
          findsOneWidget,
        );
        expect(
          find.descendant(of: auto, matching: find.text(l.settingsAsrAutoSubtitle)),
          findsOneWidget,
        );
        final autoSwitch = tester.widget<Switch>(
          find.descendant(of: auto, matching: find.byType(Switch)),
        );
        expect(autoSwitch.onChanged, isNull);
        expect(autoSwitch.value, isFalse);
        final reason = find.byKey(const ValueKey('settings-asr-auto-reason'));
        expect(
          tester.widget<Text>(reason).data,
          l.settingsAsrAutoNoLocalModel,
        );

        for (final forbidden in <String>[
          other.settingsAsrModeOff,
          other.settingsAsrModeLocal,
          other.settingsAsrOffNote,
          other.settingsAsrLocalProfileLabel,
          other.settingsAsrLocalDownloadRecommended(
            defaultModel.displayName,
            _expectedModelSize(defaultModel.bytes),
          ),
          other.settingsAsrManageModels(
            0,
            TranscriptionModelCatalog.models.length,
          ),
          other.settingsAsrLocalEngineStatus(
            other.settingsAsrLocalEngineStateStopped,
          ),
          other.settingsAsrLocalReleaseNow,
          other.settingsAsrAutoSubtitle,
          other.settingsAsrAutoNoLocalModel,
        ]) {
          expect(
            find.text(forbidden),
            findsNothing,
            reason: 'other locale copy leaked: $forbidden',
          );
        }

        engine.emit(TranscriptionEngineState.ready);
        await tester.pump();
        expect(
          tester.widget<Text>(engineStatus).data,
          l.settingsAsrLocalEngineStatus(l.settingsAsrLocalEngineStateReady),
        );
        expect(tester.widget<OutlinedButton>(release).onPressed, isNotNull);
        expect(tester.widget<Text>(engineStatus).data, isNot(other.settingsAsrLocalEngineStatus(other.settingsAsrLocalEngineStateReady)));
        await _tapKey(tester, 'settings-asr-local-release');
        expect(engine.releaseCalls, 1);
        await _settle(
          tester,
          () => _snackTexts(tester).contains(l.settingsAsrLocalReleaseDone),
          reason: 'local release snack',
        );
        expect(find.text(other.settingsAsrLocalReleaseDone), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '$localeName: local models dialog, advanced options and validation use generated copy',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final store = _FakeModelStore();
        final engine = _FakeEngineService();
        final c = await _pump(
          tester,
          locale,
          profiles: <AsrProfile>[_localProfile()],
          activeProfileId: AsrLocalEngineOptions.profileId,
          credentials: <String, AsrProfileCredentialStatus>{
            AsrLocalEngineOptions.profileId: AsrProfileCredentialStatus.complete,
          },
          modelStore: store,
          engineService: engine,
        );

        await _tapKey(tester, 'settings-asr-manage-models');
        expect(
          find.byKey(const ValueKey('settings-asr-local-models-dialog')),
          findsOneWidget,
        );
        expect(find.text(l.settingsAsrManageModelsTitle), findsOneWidget);
        expect(find.text(other.settingsAsrManageModelsTitle), findsNothing);
        final privacyNote = find.byKey(
          const ValueKey('settings-asr-local-privacy-note'),
        );
        expect(tester.widget<Text>(privacyNote).data, l.settingsAsrLocalPrivacyNote);
        expect(find.text(other.settingsAsrLocalPrivacyNote), findsNothing);
        for (final model in TranscriptionModelCatalog.models) {
          final card = find.byKey(
            ValueKey('settings-asr-local-model-${model.id}'),
          );
          expect(card, findsOneWidget, reason: model.id);
          expect(
            find.descendant(of: card, matching: find.text(model.displayName)),
            findsOneWidget,
            reason: model.id,
          );
          final tier = _tierLabel(model.tier, l);
          if (tier != null) {
            expect(
              find.descendant(of: card, matching: find.text(tier)),
              findsOneWidget,
              reason: '${model.id} tier',
            );
            expect(
              find.byKey(ValueKey('settings-asr-local-tier-${model.id}')),
              findsOneWidget,
              reason: '${model.id} tier badge',
            );
          }
          expect(
            find.descendant(
              of: card,
              matching: find.text(l.settingsAsrLocalFilesLine(model.files.length)),
            ),
            findsOneWidget,
            reason: '${model.id} files',
          );
          expect(
            find.descendant(
              of: card,
              matching: find.text(l.settingsAsrStatusNotDownloaded),
            ),
            findsOneWidget,
            reason: '${model.id} status',
          );
          expect(
            find.byKey(ValueKey('settings-asr-local-recommended-${model.id}')),
            model.recommended ? findsOneWidget : findsNothing,
            reason: '${model.id} recommended badge',
          );
          if (model.recommended) {
            expect(
              find.descendant(
                of: card,
                matching: find.text(l.settingsAsrLocalRecommendedBadge),
              ),
              findsOneWidget,
            );
          }
          final otherTier = _tierLabel(model.tier, other);
          if (otherTier != null && otherTier != tier) {
            expect(
              find.descendant(of: card, matching: find.text(otherTier)),
              findsNothing,
              reason: '${model.id} other locale tier leaked',
            );
          }
        }
        await _tapKey(tester, 'settings-asr-local-models-done');
        expect(
          find.byKey(const ValueKey('settings-asr-local-models-dialog')),
          findsNothing,
        );

        await _tapKey(tester, 'settings-asr-local-advanced-toggle');
        expect(find.text(l.settingsAsrLocalMirrorLabel), findsOneWidget);
        expect(_hintOf(tester, 'settings-asr-local-mirror-url'), l.settingsAsrLocalMirrorHint);
        expect(find.text(l.settingsAsrLocalMirrorHelp), findsOneWidget);
        expect(find.text(l.settingsAsrLocalIdleLabel), findsOneWidget);
        expect(
          _hintOf(tester, 'settings-asr-local-idle-seconds'),
          l.asrSettingsDefaultHint(AsrLocalEngineOptions.defaultIdleTimeoutSeconds),
        );
        expect(find.text(l.settingsAsrLocalContextLabel), findsOneWidget);
        expect(
          _hintOf(tester, 'settings-asr-local-context'),
          l.settingsAsrLocalContextHint,
        );
        final contextHelp = find.byKey(
          const ValueKey('settings-asr-local-context-help'),
        );
        expect(tester.widget<Text>(contextHelp).data, l.settingsAsrLocalContextHelp);
        expect(find.text(l.settingsAsrLocalSaveSettings), findsOneWidget);
        for (final forbidden in <String>[
          other.settingsAsrLocalMirrorLabel,
          other.settingsAsrLocalMirrorHelp,
          other.settingsAsrLocalIdleLabel,
          other.settingsAsrLocalContextLabel,
          other.settingsAsrLocalContextHint,
          other.settingsAsrLocalContextHelp,
          other.settingsAsrLocalSaveSettings,
          other.asrSettingsDefaultHint(
            AsrLocalEngineOptions.defaultIdleTimeoutSeconds,
          ),
        ]) {
          expect(
            find.text(forbidden),
            findsNothing,
            reason: 'other locale copy leaked: $forbidden',
          );
        }

        final idleError = l.settingsAsrLocalIdleRangeError(
          AsrLocalEngineOptions.minIdleTimeoutSeconds,
          AsrLocalEngineOptions.maxIdleTimeoutSeconds,
          AsrLocalEngineOptions.defaultIdleTimeoutSeconds,
        );
        await _enterField(
          tester,
          const ValueKey('settings-asr-local-idle-seconds'),
          '1',
        );
        await _tapAction(tester, 'settings-asr-local-save-settings');
        await _settle(
          tester,
          () => _snackTexts(tester).contains(l.asrSettingsUnsavedSnack(idleError)),
          reason: 'local idle range snack',
        );
        expect(_errorOf(tester, 'settings-asr-local-idle-seconds'), idleError);
        expect(_errorOf(tester, 'settings-asr-local-mirror-url'), isNull);
        expect(c.savedProfiles, isEmpty);
        await _clearSnack(tester);

        await _enterField(
          tester,
          const ValueKey('settings-asr-local-idle-seconds'),
          '${AsrLocalEngineOptions.defaultIdleTimeoutSeconds}',
        );
        await _enterField(
          tester,
          const ValueKey('settings-asr-local-mirror-url'),
          'not a url',
        );
        await _tapAction(tester, 'settings-asr-local-save-settings');
        await _settle(
          tester,
          () => _snackTexts(tester).contains(
            l.asrSettingsUnsavedSnack(l.settingsAsrLocalErrorInvalidMirrorUrl),
          ),
          reason: 'local mirror error snack',
        );
        expect(
          _errorOf(tester, 'settings-asr-local-mirror-url'),
          l.settingsAsrLocalErrorInvalidMirrorUrl,
        );
        expect(_errorOf(tester, 'settings-asr-local-idle-seconds'), isNull);
        expect(c.savedProfiles, isEmpty);

        await _enterField(
          tester,
          const ValueKey('settings-asr-local-mirror-url'),
          '',
        );
        await _tapKey(tester, 'settings-asr-local-save-settings');
        expect(c.savedProfiles, hasLength(1));
        await _settle(
          tester,
          () => _snackTexts(tester).contains(l.settingsAsrLocalSettingsSaved),
          reason: 'local settings saved snack',
        );
        expect(find.text(other.settingsAsrLocalSettingsSaved), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '$localeName: legacy local profile shows localized upgrade hint and auto reason',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        await _pump(
          tester,
          locale,
          profiles: <AsrProfile>[
            _localProfile(modelId: 'qwen3-asr-0.6b-q4km'),
          ],
          activeProfileId: AsrLocalEngineOptions.profileId,
          credentials: <String, AsrProfileCredentialStatus>{
            AsrLocalEngineOptions.profileId: AsrProfileCredentialStatus.complete,
          },
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-panel')),
          findsOneWidget,
        );
        final hint = find.byKey(
          const ValueKey('settings-asr-local-model-upgraded'),
        );
        expect(hint, findsOneWidget);
        expect(tester.widget<Text>(hint).data, l.settingsAsrLocalModelUpgraded);
        expect(find.text(other.settingsAsrLocalModelUpgraded), findsNothing);
        final reason = find.byKey(const ValueKey('settings-asr-auto-reason'));
        expect(tester.widget<Text>(reason).data, l.settingsAsrLocalModelUpgraded);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('$localeName: cloud panel lists profiles, badges, tooltips and add copy', (
      tester,
    ) async {
      final l = lookupAppLocalizations(flutterLocale);
      final c = await _pump(
        tester,
        locale,
        profiles: <AsrProfile>[
          _profile(
            id: 'p_one',
            label: 'Primary',
            provider: AsrProviderIds.openAi,
            baseUrl: 'https://api.openai.com',
            model: 'gpt-transcribe',
            options: const <String, Object?>{'fieldProfile': 'openai'},
            secretRef: 'memory:p_one',
            verifiedAt: '2026-12-20T10:00:00Z',
          ),
          _profile(
            id: 'p_two',
            label: 'Secondary',
            provider: AsrProviderIds.openAi,
            baseUrl: 'https://api.openai.com',
            model: 'gpt-transcribe',
            secretRef: 'memory:p_two',
          ),
          _profile(
            id: 'p_three',
            label: 'Missing key',
            provider: AsrProviderIds.openAi,
            baseUrl: 'https://api.openai.com',
            model: 'gpt-transcribe',
          ),
          _profile(
            id: 'p_legacy',
            label: 'Legacy service',
            provider: 'dashscopeParaformer',
            model: 'paraformer-realtime-v2',
            secretRef: 'memory:p_legacy',
          ),
        ],
        activeProfileId: 'p_one',
        credentials: <String, AsrProfileCredentialStatus>{
          'p_one': AsrProfileCredentialStatus.complete,
          'p_two': AsrProfileCredentialStatus.complete,
          'p_three': AsrProfileCredentialStatus.missing,
          'p_legacy': AsrProfileCredentialStatus.complete,
        },
      );
      expect(c.activeAsrProfileId, 'p_one');
      expect(
        find.byKey(const ValueKey('settings-asr-cloud-panel')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('settings-asr-profile-list')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('settings-asr-local-panel')),
        findsNothing,
      );
      final expectedBadges = <String, String>{
        'p_one': l.settingsAsrStatusVerified,
        'p_two': l.settingsAsrStatusUnverified,
        'p_three': l.settingsAsrStatusCredentialMissing,
        'p_legacy': l.settingsAsrUnsupportedProfile,
      };
      for (final entry in expectedBadges.entries) {
        expect(
          find.byKey(ValueKey('settings-asr-profile-${entry.key}')),
          findsOneWidget,
          reason: entry.key,
        );
        final badge = tester.widget<Text>(
          find.byKey(ValueKey('settings-asr-profile-status-${entry.key}')),
        );
        expect(badge.data, entry.value, reason: entry.key);
      }
      for (final forbidden in <String>[
        other.settingsAsrStatusVerified,
        other.settingsAsrStatusUnverified,
        other.settingsAsrStatusCredentialMissing,
        other.settingsAsrUnsupportedProfile,
      ]) {
        expect(
          find.text(forbidden),
          findsNothing,
          reason: 'other locale badge leaked: $forbidden',
        );
      }

      final selectedSelect = tester.widget<IconButton>(
        find.byKey(const ValueKey('settings-asr-profile-select-p_one')),
      );
      expect(selectedSelect.tooltip, l.settingsAsrProfileSelectedTooltip);
      expect(
        selectedSelect.tooltip,
        isNot(other.settingsAsrProfileSelectedTooltip),
      );
      final unselectedSelect = tester.widget<IconButton>(
        find.byKey(const ValueKey('settings-asr-profile-select-p_two')),
      );
      expect(unselectedSelect.tooltip, l.settingsAsrProfileSelectTooltip);
      expect(
        unselectedSelect.tooltip,
        isNot(other.settingsAsrProfileSelectTooltip),
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('settings-asr-profile-p_one')),
          matching: find.text(l.asrSettingsTestAction),
        ),
        findsOneWidget,
      );
      final testButton = tester.widget<IconButton>(
        find.byKey(const ValueKey('settings-asr-profile-test-p_two')),
      );
      expect(testButton.tooltip, l.settingsAsrProfileTestTooltip);
      expect(testButton.tooltip, isNot(other.settingsAsrProfileTestTooltip));
      final editButton = tester.widget<IconButton>(
        find.byKey(const ValueKey('settings-asr-profile-edit-p_two')),
      );
      expect(editButton.tooltip, l.settingsAsrProfileEditTooltip);
      expect(editButton.tooltip, isNot(other.settingsAsrProfileEditTooltip));
      final deleteButton = tester.widget<IconButton>(
        find.byKey(const ValueKey('settings-asr-profile-delete-p_two')),
      );
      expect(deleteButton.tooltip, l.settingsAsrProfileDeleteTooltip);
      expect(deleteButton.tooltip, isNot(other.settingsAsrProfileDeleteTooltip));

      final add = find.byKey(const ValueKey('settings-asr-add'));
      expect(add, findsOneWidget);
      expect(
        find.descendant(of: add, matching: find.text(l.settingsAsrAddProfile)),
        findsOneWidget,
      );
      expect(find.text(other.settingsAsrAddProfile), findsNothing);

      final auto = find.byKey(const ValueKey('settings-asr-auto-switch'));
      expect(auto, findsOneWidget);
      expect(
        find.descendant(of: auto, matching: find.text(l.asrSettingsSwitchTitle)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: auto, matching: find.text(l.settingsAsrAutoSubtitle)),
        findsOneWidget,
      );
      final autoSwitch = tester.widget<Switch>(
        find.descendant(of: auto, matching: find.byType(Switch)),
      );
      expect(autoSwitch.onChanged, isNull);
      final reason = find.byKey(const ValueKey('settings-asr-auto-reason'));
      expect(tester.widget<Text>(reason).data, l.asrSettingsLoadingConfig);
      expect(find.text(other.asrSettingsLoadingConfig), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      '$localeName: unsupported active profile shows badge, disabled actions and delete copy',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final c = await _pump(
          tester,
          locale,
          profiles: <AsrProfile>[
            _profile(
              id: 'p_legacy',
              label: 'Legacy service',
              provider: 'dashscopeParaformer',
              model: 'paraformer-realtime-v2',
            ),
          ],
          activeProfileId: 'p_legacy',
          credentials: <String, AsrProfileCredentialStatus>{
            'p_legacy': AsrProfileCredentialStatus.complete,
          },
        );
        final row = find.byKey(const ValueKey('settings-asr-profile-p_legacy'));
        expect(row, findsOneWidget);
        final badge = tester.widget<Text>(
          find.byKey(const ValueKey('settings-asr-profile-status-p_legacy')),
        );
        expect(badge.data, l.settingsAsrUnsupportedProfile);
        expect(find.text(other.settingsAsrUnsupportedProfile), findsNothing);
        final select = tester.widget<IconButton>(
          find.byKey(const ValueKey('settings-asr-profile-select-p_legacy')),
        );
        expect(select.onPressed, isNull);
        expect(
          find.byKey(const ValueKey('settings-asr-profile-edit-p_legacy')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-profile-test-p_legacy')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-profile-delete-p_legacy')),
          findsOneWidget,
        );
        final reason = find.byKey(const ValueKey('settings-asr-auto-reason'));
        expect(tester.widget<Text>(reason).data, l.settingsAsrUnsupportedProfile);
        final autoSwitch = tester.widget<Switch>(
          find.descendant(
            of: find.byKey(const ValueKey('settings-asr-auto-switch')),
            matching: find.byType(Switch),
          ),
        );
        expect(autoSwitch.onChanged, isNull);

        await _tapKey(tester, 'settings-asr-profile-delete-p_legacy');
        final dialog = find.byKey(const ValueKey('settings-asr-delete-dialog'));
        expect(dialog, findsOneWidget);
        expect(
          find.descendant(of: dialog, matching: find.text(l.settingsAsrDeleteTitle)),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: dialog,
            matching: find.text(l.settingsAsrDeleteBody('Legacy service')),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(of: dialog, matching: find.text(l.commonCancel)),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: dialog,
            matching: find.text(l.settingsAsrDeleteConfirmAction),
          ),
          findsOneWidget,
        );
        expect(find.text(other.settingsAsrDeleteTitle), findsNothing);
        expect(find.text(other.settingsAsrDeleteConfirmAction), findsNothing);
        await tester.tap(
          find.descendant(of: dialog, matching: find.text(l.commonCancel)),
        );
        await tester.pumpAndSettle();
        expect(dialog, findsNothing);
        expect(row, findsOneWidget);
        expect(c.deletedProfileIds, isEmpty);

        await _tapKey(tester, 'settings-asr-profile-delete-p_legacy');
        await _tapKey(tester, 'settings-asr-delete-confirm');
        expect(c.deletedProfileIds, <String>['p_legacy']);
        expect(row, findsNothing);
        expect(
          find.byKey(const ValueKey('settings-asr-off-note')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-auto-switch')),
          findsNothing,
        );
        await _settle(
          tester,
          () => _snackTexts(tester).contains(l.settingsAsrProfileDeleted),
          reason: 'profile deleted snack',
        );
        expect(find.text(other.settingsAsrProfileDeleted), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '$localeName: auto-transcribe reason covers credential and unavailable copy',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        await _pump(
          tester,
          locale,
          profiles: <AsrProfile>[
            _profile(
              id: 'p_missing',
              label: 'Missing key',
              provider: AsrProviderIds.openAi,
              baseUrl: 'https://api.openai.com',
              model: 'gpt-transcribe',
            ),
          ],
          activeProfileId: 'p_missing',
          credentials: <String, AsrProfileCredentialStatus>{
            'p_missing': AsrProfileCredentialStatus.missing,
          },
        );
        var reason = find.byKey(const ValueKey('settings-asr-auto-reason'));
        expect(
          tester.widget<Text>(reason).data,
          l.settingsAsrAutoCredentialMissing,
        );
        expect(find.text(other.settingsAsrAutoCredentialMissing), findsNothing);
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('settings-asr-profile-status-p_missing')),
              )
              .data,
          l.settingsAsrStatusCredentialMissing,
        );

        await _pump(
          tester,
          locale,
          profiles: <AsrProfile>[
            _profile(
              id: 'p_bad_url',
              label: 'Bad URL',
              provider: AsrProviderIds.openAi,
              baseUrl: 'ftp://invalid.example',
              model: 'gpt-transcribe',
            ),
          ],
          activeProfileId: 'p_bad_url',
          credentials: <String, AsrProfileCredentialStatus>{
            'p_bad_url': AsrProfileCredentialStatus.complete,
          },
        );
        reason = find.byKey(const ValueKey('settings-asr-auto-reason'));
        expect(
          tester.widget<Text>(reason).data,
          l.asrSettingsSubtitleUnavailable,
        );
        expect(find.text(other.asrSettingsSubtitleUnavailable), findsNothing);
        final autoSwitch = tester.widget<Switch>(
          find.descendant(
            of: find.byKey(const ValueKey('settings-asr-auto-switch')),
            matching: find.byType(Switch),
          ),
        );
        expect(autoSwitch.onChanged, isNull);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '$localeName: profile editor modal keeps required fields up front and options in advanced',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        await _pump(
          tester,
          locale,
          profiles: <AsrProfile>[
            _profile(
              id: 'p_edit',
              label: 'My OpenAI',
              provider: AsrProviderIds.openAi,
              baseUrl: 'https://api.openai.com',
              model: 'gpt-transcribe',
              options: const <String, Object?>{'fieldProfile': 'openai'},
              secretRef: 'memory:p_edit',
              verifiedAt: '2026-12-20T10:00:00Z',
            ),
          ],
          activeProfileId: 'p_edit',
          credentials: <String, AsrProfileCredentialStatus>{
            'p_edit': AsrProfileCredentialStatus.complete,
          },
        );
        await _tapKey(tester, 'settings-asr-profile-edit-p_edit');
        final dialog = find.byKey(const ValueKey('settings-asr-profile-dialog'));
        expect(dialog, findsOneWidget);
        expect(
          find.descendant(
            of: dialog,
            matching: find.text(l.settingsAsrEditProfileTitle),
          ),
          findsOneWidget,
        );
        expect(find.text(other.settingsAsrEditProfileTitle), findsNothing);

        expect(_fieldText(tester, const ValueKey('settings-asr-label')), 'My OpenAI');
        expect(find.text(l.settingsAsrProfileLabel), findsOneWidget);
        expect(_hintOf(tester, 'settings-asr-label'), l.settingsAsrProfileLabelHint);
        expect(find.text(l.settingsAsrProviderLabel), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('settings-asr-vendor')),
            matching: find.text(l.settingsAsrProviderOpenAi),
          ),
          findsOneWidget,
        );

        final apiKeyField = _textFieldFinder(const ValueKey('settings-asr-api-key'));
        expect(find.text(l.settingsAsrSecretKey), findsOneWidget);
        expect(_hintOf(tester, 'settings-asr-api-key'), l.settingsAsrSecretStored);
        expect(tester.widget<TextField>(apiKeyField).obscureText, isTrue);
        final visibility = find.byKey(
          const ValueKey('settings-asr-api-key-visibility'),
        );
        expect(
          tester.widget<IconButton>(visibility).tooltip,
          l.asrSettingsShowKeyTooltip,
        );
        expect(
          tester.widget<IconButton>(visibility).tooltip,
          isNot(other.asrSettingsShowKeyTooltip),
        );
        await tester.tap(visibility);
        await tester.pump();
        expect(
          tester.widget<IconButton>(visibility).tooltip,
          l.asrSettingsHideKeyTooltip,
        );
        expect(tester.widget<TextField>(apiKeyField).obscureText, isFalse);
        await tester.tap(visibility);
        await tester.pump();
        expect(
          tester.widget<IconButton>(visibility).tooltip,
          l.asrSettingsShowKeyTooltip,
        );
        expect(tester.widget<TextField>(apiKeyField).obscureText, isTrue);
        final clearKey = find.byKey(const ValueKey('settings-asr-clear-key'));
        expect(clearKey, findsOneWidget);
        expect(
          find.descendant(
            of: clearKey,
            matching: find.text(l.asrSettingsClearSavedKey),
          ),
          findsOneWidget,
        );
        expect(find.text(other.asrSettingsClearSavedKey), findsNothing);

        expect(find.text(l.asrSettingsModelLabel), findsOneWidget);
        expect(
          _fieldText(tester, const ValueKey('settings-asr-model')),
          'gpt-transcribe',
        );
        expect(_hintOf(tester, 'settings-asr-model'), l.asrSettingsModelHint);

        for (final key in <String>[
          'settings-asr-base-url',
          'settings-asr-language',
          'settings-asr-chunk-seconds',
          'settings-asr-timeout-ms',
          'settings-asr-protocol',
          'settings-asr-mode',
        ]) {
          expect(
            _inDialog(key),
            findsNothing,
            reason: 'advanced field $key hidden before expanding',
          );
        }

        final privacy = find.byKey(const ValueKey('settings-asr-privacy'));
        expect(privacy, findsOneWidget);
        expect(
          find.descendant(
            of: privacy,
            matching: find.text(l.settingsAsrPrivacyShort('api.openai.com')),
          ),
          findsOneWidget,
        );
        expect(find.text(other.settingsAsrPrivacyShort('api.openai.com')), findsNothing);
        final privacyLink = find.byKey(
          const ValueKey('settings-asr-privacy-link'),
        );
        expect(
          find.descendant(
            of: privacyLink,
            matching: find.text(l.settingsAsrPrivacyPolicyLink),
          ),
          findsOneWidget,
        );
        expect(find.text(other.settingsAsrPrivacyPolicyLink), findsNothing);
        expect(
          find.byKey(const ValueKey('settings-asr-privacy-audio')),
          findsNothing,
        );

        expect(
          find.descendant(
            of: dialog,
            matching: find.text(l.asrSettingsTestAction),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: dialog,
            matching: find.text(l.asrSettingsSaveAction),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('settings-asr-advanced-toggle')),
            matching: find.text(l.settingsAsrAdvancedSettings),
          ),
          findsOneWidget,
        );

        await _tapKey(tester, 'settings-asr-advanced-toggle');
        expect(find.text(l.asrSettingsBaseUrlLabel), findsOneWidget);
        expect(
          _fieldText(tester, const ValueKey('settings-asr-base-url')),
          'https://api.openai.com',
        );
        expect(
          _hintOf(tester, 'settings-asr-base-url'),
          'https://api.openai.com',
        );
        expect(find.text(l.asrSettingsLanguageLabel), findsOneWidget);
        expect(
          _hintOf(tester, 'settings-asr-language'),
          l.asrSettingsLanguageHint,
        );
        expect(find.text(l.asrSettingsChunkLabel), findsOneWidget);
        expect(
          _hintOf(tester, 'settings-asr-chunk-seconds'),
          l.asrSettingsDefaultHint(AsrSettings.defaultChunkSeconds),
        );
        expect(find.text(l.asrSettingsTimeoutLabel), findsOneWidget);
        expect(
          _hintOf(tester, 'settings-asr-timeout-ms'),
          l.asrSettingsDefaultHint(AsrSettings.defaultTimeoutMs),
        );
        expect(
          find.byKey(const ValueKey('settings-asr-protocol')),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey('settings-asr-mode')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('settings-asr-protocol-hint')),
          findsNothing,
        );
        expect(find.text(l.settingsAsrOptionNoAuth), findsOneWidget);
        expect(find.text(l.settingsAsrOptionFieldProfile), findsOneWidget);
        for (final forbidden in <String>[
          other.asrSettingsBaseUrlLabel,
          other.asrSettingsLanguageLabel,
          other.asrSettingsLanguageHint,
          other.asrSettingsChunkLabel,
          other.asrSettingsTimeoutLabel,
          other.asrSettingsDefaultHint(AsrSettings.defaultChunkSeconds),
          other.asrSettingsDefaultHint(AsrSettings.defaultTimeoutMs),
          other.settingsAsrOptionNoAuth,
          other.settingsAsrOptionFieldProfile,
        ]) {
          expect(
            find.text(forbidden),
            findsNothing,
            reason: 'other locale copy leaked: $forbidden',
          );
        }

        final protocolControl = find.byKey(
          const ValueKey('settings-asr-protocol'),
        );
        await tester.tap(
          find.descendant(
            of: protocolControl,
            matching: find.text(l.asrConfigProtocolInference),
          ),
        );
        await tester.pumpAndSettle();
        final protocolHint = find.byKey(
          const ValueKey('settings-asr-protocol-hint'),
        );
        expect(protocolHint, findsOneWidget);
        expect(
          tester.widget<Text>(protocolHint).data,
          l.asrSettingsProtocolHint,
        );
        expect(find.text(other.asrSettingsProtocolHint), findsNothing);

        await _tapKey(tester, 'settings-asr-dialog-close');
        expect(dialog, findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '$localeName: add dialog switches vendor presets and shows the right secret fields',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        await _pump(tester, locale);
        await _tapMode(tester, l.settingsAsrModeCloud);
        final dialog = find.byKey(const ValueKey('settings-asr-profile-dialog'));
        expect(dialog, findsOneWidget);
        expect(
          find.descendant(
            of: dialog,
            matching: find.text(l.settingsAsrAddProfile),
          ),
          findsOneWidget,
        );
        expect(find.text(other.settingsAsrAddProfile), findsNothing);
        expect(
          _fieldText(tester, const ValueKey('settings-asr-label')),
          l.settingsAsrProviderOpenAi,
        );
        expect(_hintOf(tester, 'settings-asr-label'), l.settingsAsrProfileLabelHint);
        expect(_hintOf(tester, 'settings-asr-api-key'), l.settingsAsrSecretHintNew);
        expect(
          find.byKey(const ValueKey('settings-asr-clear-key')),
          findsNothing,
        );
        expect(find.text(l.asrSettingsModelLabel), findsOneWidget);
        expect(
          find.byKey(const ValueKey('settings-asr-base-url')),
          findsNothing,
        );
        expect(
          find.text(l.settingsAsrPrivacyShort('api.openai.com')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-privacy-link')),
          findsOneWidget,
        );

        final vendor = find.byKey(const ValueKey('settings-asr-vendor'));
        await tester.ensureVisible(vendor);
        await tester.pump();
        await tester.tap(vendor);
        await tester.pumpAndSettle();
        for (final entry in transcriptionProviderCatalog) {
          final matches = find
              .byKey(ValueKey('settings-asr-preset-${entry.id}'))
              .evaluate();
          expect(matches, isNotEmpty, reason: entry.id);
          for (final element in matches) {
            final widget = element.widget;
            expect(widget, isA<Text>(), reason: entry.id);
            expect(
              (widget as Text).data,
              _catalogLabel(entry, l),
              reason: entry.id,
            );
          }
        }
        final xfyunIatPreset = find.byKey(
          const ValueKey('settings-asr-preset-xfyunIat'),
        );
        await tester.ensureVisible(xfyunIatPreset);
        await tester.tap(xfyunIatPreset);
        await tester.pumpAndSettle();

        expect(
          _fieldText(tester, const ValueKey('settings-asr-label')),
          l.settingsAsrProviderXfyunIat,
        );
        expect(find.text(l.settingsAsrSecretKey), findsOneWidget);
        expect(find.text(l.settingsAsrSecretAppId), findsOneWidget);
        expect(find.text(l.settingsAsrSecretApiSecret), findsOneWidget);
        expect(
          _hintOf(tester, 'settings-asr-secret-app-id'),
          l.settingsAsrSecretHintNew,
        );
        expect(
          _hintOf(tester, 'settings-asr-secret-api-secret'),
          l.settingsAsrSecretHintNew,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-secret-access-token')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-model')),
          findsNothing,
        );
        expect(
          find.text(l.settingsAsrPrivacyShort('iat-api.xfyun.cn')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-privacy-link')),
          findsOneWidget,
        );

        await _chooseVendor(tester, 'doubao');
        expect(
          _fieldText(tester, const ValueKey('settings-asr-label')),
          l.settingsAsrProviderDoubao,
        );
        expect(find.text(l.settingsAsrSecretAppId), findsOneWidget);
        expect(find.text(l.settingsAsrSecretAccessToken), findsOneWidget);
        expect(
          find.byKey(const ValueKey('settings-asr-api-key')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-secret-api-secret')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-base-url')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-option-authMode')),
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

        await _chooseVendor(tester, 'custom');
        expect(
          _fieldText(tester, const ValueKey('settings-asr-label')),
          l.settingsAsrProviderCustom,
        );
        expect(find.byKey(const ValueKey('settings-asr-api-key')), findsOneWidget);
        expect(find.byKey(const ValueKey('settings-asr-model')), findsOneWidget);
        final baseUrl = find.byKey(const ValueKey('settings-asr-base-url'));
        expect(baseUrl, findsOneWidget);
        expect(find.text(l.asrSettingsBaseUrlLabel), findsOneWidget);
        expect(_hintOf(tester, 'settings-asr-base-url'), 'https://api.openai.com');
        expect(find.text(other.settingsAsrProviderCustom), findsNothing);

        await _tapKey(tester, 'settings-asr-advanced-toggle');
        expect(find.text(l.asrSettingsLanguageLabel), findsOneWidget);
        expect(find.text(l.settingsAsrOptionFieldProfile), findsOneWidget);
        expect(find.text(l.settingsAsrOptionNoAuth), findsOneWidget);
        expect(find.byKey(const ValueKey('settings-asr-mode')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('settings-asr-protocol')),
          findsOneWidget,
        );

        await _tapKey(tester, 'settings-asr-dialog-close');
        expect(dialog, findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '$localeName: profile editor validation errors use generated copy',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final c = await _pump(tester, locale);
        await _tapMode(tester, l.settingsAsrModeCloud);
        final dialog = find.byKey(const ValueKey('settings-asr-profile-dialog'));
        expect(dialog, findsOneWidget);

        await _enterField(
          tester,
          const ValueKey('settings-asr-api-key'),
          'bad key',
        );
        await _tapAction(tester, 'settings-asr-save');
        await _settle(
          tester,
          () => _snackTexts(tester).contains(l.settingsAsrProfileInvalidSecret),
          reason: 'invalid secret save snack',
        );
        expect(dialog, findsOneWidget);
        expect(c.savedProfiles, isEmpty);
        expect(find.text(other.settingsAsrProfileInvalidSecret), findsNothing);
        await _clearSnack(tester);

        await _tapAction(tester, 'settings-asr-test');
        await _settle(
          tester,
          () => _snackTexts(tester).contains(l.settingsAsrProfileInvalidSecret),
          reason: 'invalid secret test snack',
        );
        expect(c.testedProfileIds, isEmpty);
        expect(dialog, findsOneWidget);
        await _clearSnack(tester);

        await _tapKey(tester, 'settings-asr-advanced-toggle');
        final chunkError = l.asrSettingsChunkRangeError(
          AsrSettings.minChunkSeconds,
          AsrSettings.maxChunkSeconds,
          AsrSettings.defaultChunkSeconds,
        );
        final timeoutError = l.asrSettingsTimeoutRangeError(
          AsrSettings.minTimeoutMs,
          AsrSettings.maxTimeoutMs,
          AsrSettings.defaultTimeoutMs,
        );
        if (locale == AppLocale.zh) {
          expect(chunkError, '批量分块需为 1–60 的整数秒（默认 6）');
          expect(
            timeoutError,
            '请求超时需为 1000–120000 毫秒（即 1–120 秒，默认 15000）',
          );
        } else {
          expect(
            chunkError,
            'Batch chunk must be an integer from 1-60 s (default 6)',
          );
          expect(
            timeoutError,
            'Request timeout must be 1000-120000 ms (1-120 s, default 15000)',
          );
        }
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
        await _tapAction(tester, 'settings-asr-save');
        await _settle(
          tester,
          () => _snackTexts(tester).contains(
            l.asrSettingsUnsavedSnack(chunkError),
          ),
          reason: 'chunk range save snack',
        );
        expect(
          tester
              .widget<TextField>(
                _textFieldFinder(const ValueKey('settings-asr-chunk-seconds')),
              )
              .decoration
              ?.errorText,
          chunkError,
        );
        expect(
          tester
              .widget<TextField>(
                _textFieldFinder(const ValueKey('settings-asr-timeout-ms')),
              )
              .decoration
              ?.errorText,
          timeoutError,
        );
        expect(c.savedProfiles, isEmpty);
        expect(find.text(other.asrSettingsChunkRangeError(
          AsrSettings.minChunkSeconds,
          AsrSettings.maxChunkSeconds,
          AsrSettings.defaultChunkSeconds,
        )), findsNothing);
        await _clearSnack(tester);

        await _enterField(
          tester,
          const ValueKey('settings-asr-chunk-seconds'),
          '10',
        );
        await _tapAction(tester, 'settings-asr-test');
        await _settle(
          tester,
          () => _snackTexts(tester).contains(
            l.asrSettingsNotTestedSnack(timeoutError),
          ),
          reason: 'timeout range test snack',
        );
        expect(
          tester
              .widget<TextField>(
                _textFieldFinder(const ValueKey('settings-asr-chunk-seconds')),
              )
              .decoration
              ?.errorText,
          isNull,
        );
        expect(
          tester
              .widget<TextField>(
                _textFieldFinder(const ValueKey('settings-asr-timeout-ms')),
              )
              .decoration
              ?.errorText,
          timeoutError,
        );
        expect(c.testedProfileIds, isEmpty);
        await _clearSnack(tester);

        await _enterField(
          tester,
          const ValueKey('settings-asr-timeout-ms'),
          '${AsrSettings.defaultTimeoutMs}',
        );
        await _enterField(
          tester,
          const ValueKey('settings-asr-api-key'),
          'sk-valid-key',
        );
        await _tapAction(tester, 'settings-asr-test');
        await _settle(
          tester,
          () => find
              .byKey(const ValueKey('settings-asr-test-result'))
              .evaluate()
              .isNotEmpty,
          reason: 'test result panel',
        );
        expect(c.testedProfileIds, hasLength(1));
        final resultPanel = find.byKey(
          const ValueKey('settings-asr-test-result'),
        );
        final recognized = tester.widget<SelectableText>(
          find.descendant(
            of: resultPanel,
            matching: find.byType(SelectableText),
          ),
        );
        expect(recognized.data, 'ok');
        expect(
          find.descendant(
            of: resultPanel,
            matching: find.text(l.asrSettingsTestResultHint),
          ),
          findsOneWidget,
        );
        expect(find.text(other.asrSettingsTestResultHint), findsNothing);

        await _chooseVendor(tester, 'custom');
        await _enterField(
          tester,
          const ValueKey('settings-asr-base-url'),
          'ftp://invalid.example',
        );
        await _tapAction(tester, 'settings-asr-save');
        await _settle(
          tester,
          () => _snackTexts(tester).contains(l.asrErrorInvalidUrl),
          reason: 'invalid url save snack',
        );
        expect(dialog, findsOneWidget);
        expect(c.savedProfiles, isEmpty);
        expect(find.text(other.asrErrorInvalidUrl), findsNothing);
        await _clearSnack(tester);
        await _tapKey(tester, 'settings-asr-dialog-close');
        expect(dialog, findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
