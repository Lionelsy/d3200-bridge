// Settings 「语音转文字」 local engine panel: compact local mode panel,
// manage-models modal, advanced settings, catalog data, engine release and
// model-store integration.
//
// Every test runs offline: the fake model store never touches the network or
// the app container, the fake engine supervisor never spawns a helper, and the
// one real-store integration case talks only to a loopback port 0 server with
// `persistentConnection = false` whose short body fails the pinned
// content-length check.
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/model_transfer.dart';
import 'package:anker_recorder/platform/transcription_engine_service.dart';
import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:anker_recorder/platform/transcription_model_store.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/asr_hub_test_helpers.dart';
import '../support/localized_app.dart';
import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';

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

class _LocalEngineController extends SettingsControlsController {
  _LocalEngineController(this.locale);

  final AppLocale locale;

  @override
  AppLocale get appLocale => locale;
}

class _FakeModelStore extends TranscriptionModelStore {
  _FakeModelStore() : super(platform: _FakeTransferPlatform());

  final Map<String, TranscriptionModelState> _states =
      <String, TranscriptionModelState>{};
  int refreshCount = 0;
  final List<String> downloadIds = <String>[];
  final List<String?> downloadMirrorUrls = <String?>[];
  final List<String> cancelledIds = <String>[];
  final List<String> deletedIds = <String>[];
  bool failDelete = false;

  bool get debugHasListeners => hasListeners;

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
  Future<void> refresh() async {
    refreshCount++;
  }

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
  bool isReady(String modelId) => stateFor(modelId).isReady;

  @override
  Future<Directory?> readyDirectory(TranscriptionModel model) async => null;

  @override
  Future<void> download(TranscriptionModel model, {String? mirrorUrl}) async {
    downloadIds.add(model.id);
    downloadMirrorUrls.add(mirrorUrl);
  }

  @override
  Future<void> cancel(String modelId) async {
    cancelledIds.add(modelId);
  }

  @override
  Future<void> deleteModel(String modelId) async {
    deletedIds.add(modelId);
    if (failDelete) {
      setModelState(
        modelId,
        TranscriptionModelStatus.failed,
        error: TranscriptionModelErrors.deleteFailed,
      );
      return;
    }
    setModelState(modelId, TranscriptionModelStatus.notDownloaded);
  }
}

class _TrackedHealthNotifier extends ValueNotifier<TranscriptionEngineHealth> {
  _TrackedHealthNotifier(super.value);

  bool get debugHasListeners => hasListeners;
}

class _FakeEngineService extends TranscriptionEngineService {
  _FakeEngineService()
    : _health = _TrackedHealthNotifier(
        const TranscriptionEngineHealth(
          state: TranscriptionEngineState.stopped,
        ),
      ),
      super.forTesting(logSink: _ignoreLog);

  final _TrackedHealthNotifier _health;
  int releaseCalls = 0;

  @override
  ValueListenable<TranscriptionEngineHealth> get health => _health;

  bool get debugHasListeners => _health.debugHasListeners;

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

Future<void> _pumpLocalEngine(
  WidgetTester tester, {
  required AppLocale locale,
  required SettingsControlsController controller,
  required TranscriptionModelStore store,
  required TranscriptionEngineService engine,
  Size size = const Size(720, 5600),
  double textScale = 1,
}) async {
  installSettingsSurfaceIsolation();
  addTearDown(clearSettingsSurfaceIsolation);
  addTearDown(controller.dispose);
  await pumpLocalized(
    tester,
    SettingsScreen(
      key: UniqueKey(),
      transcriptionModelStore: store,
      transcriptionEngineService: engine,
    ),
    locale: locale,
    size: size,
    textScale: textScale,
    controller: controller,
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 20));
  if (find.byKey(const ValueKey('settings-asr-hub')).evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('settings-asr-hub')),
      400,
      scrollable: find.byType(Scrollable).first,
      maxScrolls: 120,
    );
    await tester.pump();
  }
  await settleAsrHub(tester);
  await tester.pump();
}

SettingsControlsController _controllerWith({
  required AppLocale locale,
  Map<String, Object?>? localOptions,
  String? activeProfileId,
  String localLanguage = '',
  List<AsrProfile> extraProfiles = const <AsrProfile>[],
}) {
  final controller = _LocalEngineController(locale);
  final profiles = <AsrProfile>[...extraProfiles];
  if (localOptions != null) {
    profiles.add(
      AsrProfile(
        id: AsrLocalEngineOptions.profileId,
        label: 'Built-in local engine',
        provider: AsrProviderIds.inference,
        language: localLanguage,
        mode: AsrMode.batch,
        options: localOptions,
      ),
    );
  }
  controller.profilesDocument = AsrProfilesDocument(
    activeProfileId: activeProfileId,
    profiles: profiles,
  );
  for (final profile in profiles) {
    controller.profileCredentials[profile.id] =
        AsrProfileCredentialStatus.complete;
  }
  return controller;
}

SettingsControlsController _activeLocal({
  required AppLocale locale,
  String modelId = TranscriptionModelCatalog.defaultModelId,
  String language = '',
  int? idleTimeoutSeconds,
  String? mirrorUrl,
  String? context,
  List<AsrProfile> extraProfiles = const <AsrProfile>[],
}) {
  return _controllerWith(
    locale: locale,
    activeProfileId: AsrLocalEngineOptions.profileId,
    localLanguage: language,
    extraProfiles: extraProfiles,
    localOptions: <String, Object?>{
      AsrLocalEngineOptions.optionEngine: AsrLocalEngineOptions.enginePcm2text,
      AsrLocalEngineOptions.optionModelId: modelId,
      AsrLocalEngineOptions.optionIdleTimeoutSeconds: ?idleTimeoutSeconds,
      AsrLocalEngineOptions.optionMirrorUrl: ?mirrorUrl,
      AsrLocalEngineOptions.optionContext: ?context,
    },
  );
}

void _expectLocalProfile(
  AsrProfile profile, {
  required String modelId,
  required AppLocalizations l,
  int idleTimeoutSeconds =
      AsrLocalEngineOptions.defaultIdleTimeoutSeconds,
  String? mirrorUrl,
  String? context,
  String language = '',
}) {
  expect(profile.id, AsrLocalEngineOptions.profileId);
  expect(profile.label, l.settingsAsrLocalProfileLabel);
  expect(profile.provider, AsrProviderIds.inference);
  expect(profile.baseUrl, isEmpty);
  expect(profile.model, isEmpty);
  expect(profile.mode, AsrMode.batch);
  expect(profile.secretRef, isNull);
  expect(profile.language, language);
  expect(
    profile.options[AsrLocalEngineOptions.optionEngine],
    AsrLocalEngineOptions.enginePcm2text,
  );
  expect(profile.options[AsrLocalEngineOptions.optionModelId], modelId);
  expect(
    profile.options[AsrLocalEngineOptions.optionIdleTimeoutSeconds],
    idleTimeoutSeconds,
  );
  if (mirrorUrl == null) {
    expect(
      profile.options.containsKey(AsrLocalEngineOptions.optionMirrorUrl),
      isFalse,
    );
  } else {
    expect(
      profile.options[AsrLocalEngineOptions.optionMirrorUrl],
      mirrorUrl,
    );
  }
  if (context == null) {
    expect(
      profile.options.containsKey(AsrLocalEngineOptions.optionContext),
      isFalse,
    );
  } else {
    expect(profile.options[AsrLocalEngineOptions.optionContext], context);
  }
  expect(
    profile.options.containsKey(AsrLocalEngineOptions.optionLocalEngineToken),
    isFalse,
  );
}

Finder _textField(Key key) =>
    find.descendant(of: find.byKey(key), matching: find.byType(TextField));

Future<void> _enter(WidgetTester tester, Key key, String text) async {
  final field = _textField(key);
  await tester.ensureVisible(field);
  await tester.pump();
  await tester.enterText(field, text);
  await tester.pump();
}

Future<void> _pumpTransitions(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump(const Duration(milliseconds: 300));
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await _pumpTransitions(tester);
}

Finder _dialogFinder() =>
    find.byKey(const ValueKey('settings-asr-local-models-dialog'));

Finder _inDialog(Finder matching) =>
    find.descendant(of: _dialogFinder(), matching: matching);

Finder _panelFinder() =>
    find.byKey(const ValueKey('settings-asr-local-panel'));

Finder _inPanel(Finder matching) =>
    find.descendant(of: _panelFinder(), matching: matching);

Finder _cardFinder(String modelId) =>
    _inDialog(find.byKey(ValueKey('settings-asr-local-model-$modelId')));

Finder _modeChoiceText(AppLocalizations l, String label) => find.descendant(
  of: find.byKey(const ValueKey('settings-asr-mode-choice')),
  matching: find.text(label),
);

Future<void> _openModelsDialog(WidgetTester tester) async {
  await _tap(tester, find.byKey(const ValueKey('settings-asr-manage-models')));
  expect(_dialogFinder(), findsOneWidget);
}

Future<void> _closeModelsDialog(
  WidgetTester tester, {
  bool viaDone = false,
}) async {
  await _tap(
    tester,
    find.byKey(
      ValueKey(
        viaDone
            ? 'settings-asr-local-models-done'
            : 'settings-asr-local-models-close',
      ),
    ),
  );
  expect(_dialogFinder(), findsNothing);
}

Future<void> _expandAdvanced(WidgetTester tester) async {
  await _tap(
    tester,
    find.byKey(const ValueKey('settings-asr-local-advanced-toggle')),
  );
  expect(find.byKey(const ValueKey('settings-asr-local-settings')), findsOneWidget);
}

Future<void> _ensureAdvancedExpanded(WidgetTester tester) async {
  if (find.byKey(const ValueKey('settings-asr-local-settings')).evaluate().isEmpty) {
    await _expandAdvanced(tester);
  }
}

void _expectSnack(WidgetTester tester, String text) {
  expect(
    find.descendant(of: find.byType(SnackBar), matching: find.text(text)),
    findsOneWidget,
  );
}

String _expectedSize(int bytes) {
  const int mib = 1024 * 1024;
  const int gib = 1024 * mib;
  if (bytes >= gib) return '${(bytes / gib).toStringAsFixed(2)} GiB';
  return '${(bytes / mib).round()} MiB';
}

String? _expectedTierLabel(String tier, AppLocalizations l) {
  return switch (tier.trim().toLowerCase()) {
    'default' => l.settingsAsrLocalTierDefault,
    'flagship' => l.settingsAsrLocalTierFlagship,
    'multilingual' => l.settingsAsrLocalTierMultilingual,
    _ => null,
  };
}

String _expectedChecksumTooltip(TranscriptionModel model) =>
    model.files.map((file) => '${file.path}  ${file.sha256}').join('\n');

String _expectedSourceTooltip(TranscriptionModel model) {
  final revision = model.revision.length > 12
      ? model.revision.substring(0, 12)
      : model.revision;
  return '${model.repo}@$revision';
}

List<(String, String)> _errorCases(AppLocalizations l) => <(String, String)>[
  (
    TranscriptionModelErrors.invalidModel,
    l.settingsAsrLocalErrorInvalidModel,
  ),
  (
    TranscriptionModelErrors.invalidSource,
    l.settingsAsrLocalErrorInvalidSource,
  ),
  (
    TranscriptionModelErrors.invalidMirrorUrl,
    l.settingsAsrLocalErrorInvalidMirrorUrl,
  ),
  (TranscriptionModelErrors.noSource, l.settingsAsrLocalErrorNoSource),
  (
    TranscriptionModelErrors.diskCheckFailed,
    l.settingsAsrLocalErrorDiskCheckFailed,
  ),
  (
    TranscriptionModelErrors.insufficientDiskSpace,
    l.settingsAsrLocalErrorInsufficientDiskSpace,
  ),
  (
    TranscriptionModelErrors.networkFailed,
    l.settingsAsrLocalErrorNetwork,
  ),
  (TranscriptionModelErrors.ioFailed, l.settingsAsrLocalErrorIo),
  (
    '${TranscriptionModelErrors.httpStatusPrefix}404',
    l.settingsAsrLocalErrorHttpStatus(404),
  ),
  (
    TranscriptionModelErrors.contentLengthMismatch,
    l.settingsAsrLocalErrorContentLength,
  ),
  (
    TranscriptionModelErrors.sizeMismatch,
    l.settingsAsrLocalErrorSizeMismatch,
  ),
  (
    TranscriptionModelErrors.checksumMismatch,
    l.settingsAsrLocalErrorChecksum,
  ),
  (
    TranscriptionModelErrors.invalidModelDir,
    l.settingsAsrLocalErrorInvalidFile,
  ),
  (
    TranscriptionModelErrors.missingFile,
    l.settingsAsrLocalErrorInvalidFile,
  ),
  (
    TranscriptionModelErrors.manifestWriteFailed,
    l.settingsAsrLocalErrorManifest,
  ),
  (
    TranscriptionModelErrors.proxyUnsupported,
    l.settingsAsrLocalErrorProxy,
  ),
  (
    TranscriptionModelErrors.deleteFailed,
    l.settingsAsrLocalErrorDelete,
  ),
  ('unexpected-code', l.settingsAsrLocalErrorGeneric),
];

typedef _ExpectedModel = ({
  String displayName,
  String repo,
  String revision,
  String family,
  String quant,
  String license,
  bool supportsContext,
  bool isoLanguageCodes,
  bool needsPunctuationFix,
  int minRamMb,
  String tier,
  bool recommended,
  List<String> languages,
  int totalBytes,
  List<(String, int, String)> files,
});

const Map<String, _ExpectedModel> _expectedCatalog = <String, _ExpectedModel>{
  'qwen3-asr-0.6b-8bit': (
    displayName: 'Qwen3-ASR-0.6B',
    repo: 'mlx-community/Qwen3-ASR-0.6B-8bit',
    revision: '89e96d92ba34aca20b3e29fb10cc284097d1219f',
    family: 'qwen3_asr',
    quant: '8bit',
    license: 'Apache-2.0',
    supportsContext: true,
    isoLanguageCodes: false,
    needsPunctuationFix: false,
    minRamMb: 2048,
    tier: 'default',
    recommended: true,
    languages: <String>['30 languages', '22 Chinese dialects'],
    totalBytes: 1010771234,
    files: <(String, int, String)>[
      (
        'model.safetensors',
        1006229426,
        'b5bfe4abc1b4c6e58b633096682ec2b6297298add1527119936107d211adf0e8',
      ),
      (
        'model.safetensors.index.json',
        71815,
        'caa32ece76c395ba241533eb4aceb0efbc72488ef3d8d2fd3c677ce068dad57d',
      ),
      (
        'config.json',
        7187,
        '5d104a945fed08728ab010f12bf3ce5ab4d0794bba276d81bff5bd83ae9d2be0',
      ),
      (
        'tokenizer_config.json',
        12487,
        '4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c',
      ),
      (
        'vocab.json',
        2776833,
        'ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910',
      ),
      (
        'merges.txt',
        1671853,
        '8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5',
      ),
      (
        'preprocessor_config.json',
        330,
        '45e120a4eda2c20c5d7f2ea9354e63536bf35e27aa573fb7cdf78017b378770d',
      ),
      (
        'generation_config.json',
        142,
        '1da527824d81e07118facff437e03f2e24a23311e3bdeb2368973fe77e5f275c',
      ),
      (
        'chat_template.json',
        1161,
        '75a8cfca24f00de72d796fbfed6858fc9614ef3dabd8696684cc3bc03a9c58ff',
      ),
    ],
  ),
  'qwen3-asr-1.7b-8bit': (
    displayName: 'Qwen3-ASR-1.7B',
    repo: 'mlx-community/Qwen3-ASR-1.7B-8bit',
    revision: 'a8379a2e2f9e313c9292cdf1af4055ab56d50d55',
    family: 'qwen3_asr',
    quant: '8bit',
    license: 'Apache-2.0',
    supportsContext: true,
    isoLanguageCodes: false,
    needsPunctuationFix: false,
    minRamMb: 4096,
    tier: 'flagship',
    recommended: false,
    languages: <String>['30 languages', '22 Chinese dialects'],
    totalBytes: 2467856503,
    files: <(String, int, String)>[
      (
        'model.safetensors',
        2463307541,
        'bf304b009cc7eca79283056f787b44c952d24ac22cec787b39732bba3c23c13c',
      ),
      (
        'model.safetensors.index.json',
        78968,
        '0a5d0ec11188602242ff81a9969883d0fdeb98cd5d85cd1413089d897c201af5',
      ),
      (
        'config.json',
        7188,
        '1b76b3b6c655fc54595da025f7a96474ad9fa86363303fbdd61a7d8483ccfaf7',
      ),
      (
        'tokenizer_config.json',
        12487,
        '4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c',
      ),
      (
        'vocab.json',
        2776833,
        'ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910',
      ),
      (
        'merges.txt',
        1671853,
        '8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5',
      ),
      (
        'preprocessor_config.json',
        330,
        '45e120a4eda2c20c5d7f2ea9354e63536bf35e27aa573fb7cdf78017b378770d',
      ),
      (
        'generation_config.json',
        142,
        '1da527824d81e07118facff437e03f2e24a23311e3bdeb2368973fe77e5f275c',
      ),
      (
        'chat_template.json',
        1161,
        '75a8cfca24f00de72d796fbfed6858fc9614ef3dabd8696684cc3bc03a9c58ff',
      ),
    ],
  ),
  'whisper-large-v3-turbo-asr-8bit': (
    displayName: 'Whisper large-v3-turbo',
    repo: 'mlx-community/whisper-large-v3-turbo-asr-8bit',
    revision: 'f0fca477e0a885ef4a61088d6cbbc8fc25e53268',
    family: 'whisper',
    quant: '8bit',
    license: 'MIT',
    supportsContext: false,
    isoLanguageCodes: false,
    needsPunctuationFix: true,
    minRamMb: 2048,
    tier: 'multilingual',
    recommended: false,
    languages: <String>['99 languages'],
    totalBytes: 868345830,
    files: <(String, int, String)>[
      (
        'model.safetensors',
        863658987,
        '9564a6a5d66637e9207234f6c17ea583162c4edc35fd44a087e37768bf5ffc5b',
      ),
      (
        'model.safetensors.index.json',
        68118,
        'e7e2059e00a17e2964de92c47aaf1475bdc9edab8937a578bc21cb6a6f01d37a',
      ),
      (
        'tokenizer.json',
        2710337,
        '297b13372ac43916285644fb9687add3cc62ee2a1adb60da3dc25cc94c1871fd',
      ),
      (
        'vocab.json',
        1036558,
        'e2aa043ef015641d363d8288e7c241c85e36a5c761fb303598e0710233344387',
      ),
      (
        'merges.txt',
        493869,
        '2df2990a395e35e8dfbc7511e08c12d56018d8d04691e0133e5d63b21e154dc6',
      ),
      (
        'normalizer.json',
        52666,
        'bf1c507dc8724ca9cf9903640dacfb69dae2f00edee4f21ceba106a7392f26dd',
      ),
      (
        'added_tokens.json',
        34648,
        '3c51f66c4c21f9e126970078f11ae77a78c74aee8df606ee9daba86e467108e0',
      ),
      (
        'config.json',
        1506,
        '9a0fa244c2ddc59048da5da250655c20cdc5c161204feaae7298d98e9ed838bb',
      ),
      (
        'generation_config.json',
        3772,
        'cce11bfe3aaa6ae9e072ea2637caaec8795e68d9b67e655a5af16ee509681a4c',
      ),
      (
        'special_tokens_map.json',
        2186,
        'baea4ea09372eb4fca86b4e4346139fd73cb807d5087e9de0948e971739c3e74',
      ),
      (
        'tokenizer_config.json',
        282843,
        '844b642c73a91359722f47b35705f7174686df33d252695d8572cf9ac03a6389',
      ),
      (
        'preprocessor_config.json',
        340,
        '7ccc62c6f2765af1f3b46c00c9b5894426835a05021c8b9c01eecb6dfb542711',
      ),
    ],
  ),
};

void main() {
  for (final entry in <(AppLocale, Locale)>[
    (AppLocale.zh, const Locale('zh')),
    (AppLocale.en, const Locale('en')),
  ]) {
    final locale = entry.$1;
    final flutterLocale = entry.$2;
    final localeName = locale == AppLocale.zh ? 'zh' : 'en';

    testWidgets(
      '$localeName: local mode renders the compact panel and creates the fixed local profile',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final other = lookupAppLocalizations(
          locale == AppLocale.zh ? const Locale('en') : const Locale('zh'),
        );
        final controller = _LocalEngineController(locale);
        final store = _FakeModelStore();
        final engine = _FakeEngineService();
        await _pumpLocalEngine(
          tester,
          locale: locale,
          controller: controller,
          store: store,
          engine: engine,
        );

        expect(
          find.byKey(const ValueKey('settings-asr-mode-choice')),
          findsOneWidget,
        );
        expect(_modeChoiceText(l, l.settingsAsrModeOff), findsOneWidget);
        expect(_modeChoiceText(l, l.settingsAsrModeLocal), findsOneWidget);
        expect(_modeChoiceText(l, l.settingsAsrModeCloud), findsOneWidget);
        expect(_modeChoiceText(l, other.settingsAsrModeLocal), findsNothing);
        expect(find.byKey(const ValueKey('settings-asr-off-note')), findsOneWidget);
        expect(find.text(l.settingsAsrOffNote), findsOneWidget);
        expect(find.text(other.settingsAsrOffNote), findsNothing);
        expect(_panelFinder(), findsNothing);
        expect(find.byKey(const ValueKey('settings-asr-cloud-panel')), findsNothing);

        await _tap(
          tester,
          _modeChoiceText(l, l.settingsAsrModeLocal),
        );
        expect(controller.savedProfiles, hasLength(1));
        final saved = controller.savedProfiles.single;
        expect(saved.id, AsrLocalEngineOptions.profileId);
        expect(saved.label, l.settingsAsrLocalProfileLabel);
        expect(saved.provider, AsrProviderIds.inference);
        expect(saved.baseUrl, isEmpty);
        expect(saved.model, isEmpty);
        expect(saved.mode, AsrMode.batch);
        expect(saved.secretRef, isNull);
        expect(
          saved.options[AsrLocalEngineOptions.optionEngine],
          AsrLocalEngineOptions.enginePcm2text,
        );
        expect(
          saved.options[AsrLocalEngineOptions.optionModelId],
          TranscriptionModelCatalog.defaultModelId,
        );
        expect(
          saved.options[AsrLocalEngineOptions.optionIdleTimeoutSeconds],
          AsrLocalEngineOptions.defaultIdleTimeoutSeconds,
        );
        expect(
          saved.options.containsKey(AsrLocalEngineOptions.optionMirrorUrl),
          isFalse,
        );
        expect(
          saved.options.containsKey(
            AsrLocalEngineOptions.optionLocalEngineToken,
          ),
          isFalse,
        );
        expect(controller.activeProfileSets, <String?>[
          AsrLocalEngineOptions.profileId,
        ]);
        expect(controller.activeAsrProfileId, AsrLocalEngineOptions.profileId);
        final defaultModel = TranscriptionModelCatalog.byId(
          TranscriptionModelCatalog.defaultModelId,
        )!;
        _expectSnack(
          tester,
          l.settingsAsrLocalModelSelected(defaultModel.displayName),
        );

        expect(_panelFinder(), findsOneWidget);
        expect(find.byKey(const ValueKey('settings-asr-off-note')), findsNothing);
        expect(find.byKey(const ValueKey('settings-asr-cloud-panel')), findsNothing);
        expect(find.byKey(const ValueKey('settings-asr-group-local')), findsNothing);
        expect(find.byKey(const ValueKey('settings-asr-local-group')), findsNothing);
        expect(find.byKey(const ValueKey('settings-asr-local-reserved')), findsNothing);
        expect(find.byKey(const ValueKey('settings-asr-local-empty')), findsNothing);
        expect(
          find.byKey(const ValueKey('settings-asr-local-download-recommended')),
          findsOneWidget,
        );
        final downloadButton = find.descendant(
          of: _inPanel(
            find.byKey(const ValueKey('settings-asr-local-download-recommended')),
          ),
          matching: find.text(
            l.settingsAsrLocalDownloadRecommended(
              defaultModel.displayName,
              _expectedSize(defaultModel.bytes),
            ),
          ),
        );
        expect(downloadButton, findsOneWidget);
        expect(
          find.text(
            other.settingsAsrLocalDownloadRecommended(
              defaultModel.displayName,
              _expectedSize(defaultModel.bytes),
            ),
          ),
          findsNothing,
        );
        for (final model in TranscriptionModelCatalog.models) {
          expect(
            find.byKey(ValueKey('settings-asr-local-model-${model.id}')),
            findsNothing,
            reason: '${model.id}: cards live in the manage-models dialog',
          );
        }
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('settings-asr-local-engine-status')),
              )
              .data,
          l.settingsAsrLocalEngineStatus(
            l.settingsAsrLocalEngineStateStopped,
          ),
        );
        final release = tester.widget<OutlinedButton>(
          find.byKey(const ValueKey('settings-asr-local-release')),
        );
        expect(release.onPressed, isNull);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('settings-asr-local-release')),
            matching: find.text(l.settingsAsrLocalReleaseNow),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('settings-asr-manage-models')),
            matching: find.text(l.settingsAsrManageModels(0, 3)),
          ),
          findsOneWidget,
        );
        expect(find.text(other.settingsAsrManageModels(0, 3)), findsNothing);
        expect(
          find.byKey(const ValueKey('settings-asr-local-advanced-toggle')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-settings')),
          findsNothing,
          reason: 'advanced settings start collapsed',
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-save-settings')),
          findsNothing,
        );
        expect(store.refreshCount, 1);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '$localeName: manage-models modal lists all three catalog models with details and badges',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final other = lookupAppLocalizations(
          locale == AppLocale.zh ? const Locale('en') : const Locale('zh'),
        );
        final controller = _activeLocal(locale: locale);
        final store = _FakeModelStore();
        final engine = _FakeEngineService();
        await _pumpLocalEngine(
          tester,
          locale: locale,
          controller: controller,
          store: store,
          engine: engine,
        );
        expect(TranscriptionModelCatalog.models, hasLength(3));
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('settings-asr-manage-models')),
            matching: find.text(l.settingsAsrManageModels(0, 3)),
          ),
          findsOneWidget,
        );
        for (final model in TranscriptionModelCatalog.models) {
          expect(
            find.byKey(ValueKey('settings-asr-local-model-${model.id}')),
            findsNothing,
            reason: '${model.id}: compact panel hides the card list',
          );
        }

        await _openModelsDialog(tester);
        expect(_dialogFinder(), findsOneWidget);
        expect(
          _inDialog(find.text(l.settingsAsrManageModelsTitle)),
          findsOneWidget,
        );
        expect(
          _inDialog(find.text(other.settingsAsrManageModelsTitle)),
          findsNothing,
        );
        expect(
          _inDialog(
            find.byKey(const ValueKey('settings-asr-local-models-close')),
          ),
          findsOneWidget,
        );
        final closeButton = tester.widget<IconButton>(
          _inDialog(
            find.byKey(const ValueKey('settings-asr-local-models-close')),
          ),
        );
        expect(closeButton.tooltip, l.commonClose);
        final done = _inDialog(
          find.byKey(const ValueKey('settings-asr-local-models-done')),
        );
        expect(done, findsOneWidget);
        expect(
          find.descendant(of: done, matching: find.text(l.commonClose)),
          findsOneWidget,
        );
        final privacy = _inDialog(
          find.byKey(const ValueKey('settings-asr-local-privacy-note')),
        );
        expect(privacy, findsOneWidget);
        expect(
          tester.widget<Text>(privacy).data,
          l.settingsAsrLocalPrivacyNote,
        );
        expect(find.text(other.settingsAsrLocalPrivacyNote), findsNothing);

        for (final model in TranscriptionModelCatalog.models) {
          final card = _cardFinder(model.id);
          expect(card, findsOneWidget, reason: model.id);
          final name = _inDialog(
            find.byKey(ValueKey('settings-asr-local-name-${model.id}')),
          );
          expect(tester.widget<Text>(name).data, model.displayName, reason: model.id);
          final tierLabel = _expectedTierLabel(model.tier, l);
          expect(tierLabel, isNotNull, reason: '${model.id}: supported tier');
          expect(
            find.descendant(
              of: _inDialog(
                find.byKey(ValueKey('settings-asr-local-tier-${model.id}')),
              ),
              matching: find.text(tierLabel!),
            ),
            findsOneWidget,
            reason: '${model.id}: tier badge',
          );
          expect(
            find.descendant(
              of: card,
              matching: find.text(l.settingsAsrLocalQuantSizeLine(
                model.quant,
                _expectedSize(model.bytes),
              )),
            ),
            findsOneWidget,
            reason: model.id,
          );
          expect(
            find.descendant(
              of: card,
              matching: find.text(l.settingsAsrLocalLicenseLine(model.license)),
            ),
            findsOneWidget,
            reason: model.id,
          );
          expect(
            find.descendant(
              of: card,
              matching: find.text(l.settingsAsrLocalMemoryLine(model.minRamMb)),
            ),
            findsOneWidget,
            reason: model.id,
          );
          final primaryFile = model.files.first;
          expect(
            find.descendant(
              of: card,
              matching: find.text(
                l.settingsAsrLocalChecksumLine(
                  primaryFile.sha256.substring(0, 12),
                ),
              ),
            ),
            findsOneWidget,
            reason: model.id,
          );
          expect(
            find.descendant(
              of: card,
              matching: find.text(l.settingsAsrLocalSourceLine(model.repo)),
            ),
            findsOneWidget,
            reason: model.id,
          );
          expect(
            find.descendant(
              of: card,
              matching: find.byTooltip(_expectedChecksumTooltip(model)),
            ),
            findsOneWidget,
            reason: '${model.id}: full per-file checksum tooltip',
          );
          expect(
            find.descendant(
              of: card,
              matching: find.byTooltip(_expectedSourceTooltip(model)),
            ),
            findsOneWidget,
            reason: '${model.id}: repo@revision tooltip',
          );
          expect(
            find.descendant(of: card, matching: find.text(primaryFile.path)),
            findsOneWidget,
            reason: model.id,
          );
          expect(
            find.descendant(
              of: card,
              matching: find.text(l.settingsAsrLocalFilesLine(model.files.length)),
            ),
            findsOneWidget,
            reason: model.id,
          );
          expect(
            _inDialog(
              find.byKey(ValueKey('settings-asr-local-mirror-${model.id}')),
            ),
            findsNothing,
            reason: '${model.id}: no mirror line without a saved mirror',
          );
          expect(
            _inDialog(
              find.byKey(ValueKey('settings-asr-local-recommended-${model.id}')),
            ),
            model.recommended ? findsOneWidget : findsNothing,
            reason: model.id,
          );
          expect(
            find.descendant(
              of: card,
              matching: find.text(l.settingsAsrLocalRecommendedBadge),
            ),
            model.recommended ? findsOneWidget : findsNothing,
            reason: model.id,
          );
          final isDefault =
              model.id == TranscriptionModelCatalog.defaultModelId;
          expect(
            _inDialog(
              find.byKey(ValueKey('settings-asr-local-current-${model.id}')),
            ),
            isDefault ? findsOneWidget : findsNothing,
            reason: model.id,
          );
          expect(
            find.descendant(
              of: card,
              matching: find.text(l.settingsAsrLocalCurrentBadge),
            ),
            isDefault ? findsNWidgets(2) : findsNothing,
            reason: '${model.id}: badge and active select label',
          );
          final status = _inDialog(
            find.byKey(ValueKey('settings-asr-local-status-${model.id}')),
          );
          expect(tester.widget<Text>(status).data, l.settingsAsrStatusNotDownloaded);
          expect(
            _inDialog(
              find.byKey(ValueKey('settings-asr-local-download-${model.id}')),
            ),
            findsOneWidget,
            reason: model.id,
          );
          expect(
            _inDialog(
              find.byKey(ValueKey('settings-asr-local-resume-${model.id}')),
            ),
            findsNothing,
            reason: model.id,
          );
          expect(
            _inDialog(
              find.byKey(ValueKey('settings-asr-local-cancel-${model.id}')),
            ),
            findsNothing,
            reason: model.id,
          );
          expect(
            _inDialog(
              find.byKey(ValueKey('settings-asr-local-delete-${model.id}')),
            ),
            findsOneWidget,
            reason: model.id,
          );
          final select = _inDialog(
            find.byKey(ValueKey('settings-asr-local-select-${model.id}')),
          );
          final selectButton = tester.widget<TextButton>(select);
          expect(selectButton.onPressed, isDefault ? isNull : isNotNull);
          expect(
            find.descendant(
              of: select,
              matching: find.text(
                isDefault
                    ? l.settingsAsrLocalCurrentBadge
                    : l.settingsAsrLocalActionSetActive,
              ),
            ),
            findsOneWidget,
            reason: model.id,
          );
        }
        expect(
          _inDialog(find.text(l.settingsAsrLocalActionDownload)),
          findsNWidgets(TranscriptionModelCatalog.models.length),
        );
        expect(
          _inDialog(find.text(l.settingsAsrLocalActionDelete)),
          findsNWidgets(TranscriptionModelCatalog.models.length),
        );
        expect(
          _inDialog(find.text(other.settingsAsrLocalPrivacyNote)),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-models-dialog')),
          findsOneWidget,
        );

        await _closeModelsDialog(tester);
        expect(_dialogFinder(), findsNothing);
        for (final model in TranscriptionModelCatalog.models) {
          expect(
            find.byKey(ValueKey('settings-asr-local-model-${model.id}')),
            findsNothing,
          );
        }
        await _openModelsDialog(tester);
        await _closeModelsDialog(tester, viaDone: true);
        expect(_dialogFinder(), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '$localeName: model states update badges, progress, actions and errors',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final controller = _activeLocal(locale: locale);
        final store = _FakeModelStore();
        final engine = _FakeEngineService();
        await _pumpLocalEngine(
          tester,
          locale: locale,
          controller: controller,
          store: store,
          engine: engine,
        );
        final defaultModel = TranscriptionModelCatalog.byId(
          TranscriptionModelCatalog.defaultModelId,
        )!;
        final defaultId = defaultModel.id;
        expect(
          find.byKey(const ValueKey('settings-asr-local-download-recommended')),
          findsOneWidget,
        );
        expect(
          find.byKey(ValueKey('settings-asr-local-status-$defaultId')),
          findsNothing,
        );
        expect(
          find.byKey(ValueKey('settings-asr-local-progress-$defaultId')),
          findsNothing,
        );
        expect(
          find.byKey(ValueKey('settings-asr-local-cancel-$defaultId')),
          findsNothing,
        );

        final defaultQuarter = (defaultModel.bytes * 25 + 99) ~/ 100;
        store.setModelState(
          defaultId,
          TranscriptionModelStatus.downloading,
          downloaded: defaultQuarter,
          total: defaultModel.bytes,
        );
        await tester.pump();
        expect(
          tester
              .widget<Text>(
                _inPanel(
                  find.byKey(ValueKey('settings-asr-local-status-$defaultId')),
                ),
              )
              .data,
          l.settingsAsrLocalStatusDownloading(25),
        );
        final panelProgress = _inPanel(
          find.byKey(ValueKey('settings-asr-local-progress-$defaultId')),
        );
        expect(
          tester.widget<LinearProgressIndicator>(panelProgress).value,
          closeTo(0.25, 0.001),
        );
        expect(
          _inPanel(
            find.byKey(ValueKey('settings-asr-local-cancel-$defaultId')),
          ),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-download-recommended')),
          findsNothing,
        );
        final semantics = tester.ensureSemantics();
        await tester.pump();
        expect(
          tester.getSemantics(panelProgress).label,
          contains(l.settingsAsrLocalStatusDownloading(25)),
        );
        semantics.dispose();
        await _tap(
          tester,
          _inPanel(
            find.byKey(ValueKey('settings-asr-local-cancel-$defaultId')),
          ),
        );
        expect(store.cancelledIds, <String>[defaultId]);

        store.setModelState(
          defaultId,
          TranscriptionModelStatus.verifying,
          downloaded: defaultModel.bytes,
          total: defaultModel.bytes,
        );
        await tester.pump();
        expect(
          tester
              .widget<Text>(
                _inPanel(
                  find.byKey(ValueKey('settings-asr-local-status-$defaultId')),
                ),
              )
              .data,
          l.settingsAsrLocalStatusVerifying,
        );
        final verifyingProgress = _inPanel(
          find.byKey(ValueKey('settings-asr-local-progress-$defaultId')),
        );
        expect(verifyingProgress, findsOneWidget);
        expect(
          tester.widget<LinearProgressIndicator>(verifyingProgress).value,
          closeTo(1.0, 0.001),
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-download-recommended')),
          findsNothing,
        );
        expect(
          _inPanel(
            find.byKey(ValueKey('settings-asr-local-cancel-$defaultId')),
          ),
          findsOneWidget,
        );

        store.setModelState(
          defaultId,
          TranscriptionModelStatus.failed,
          error: TranscriptionModelErrors.insufficientDiskSpace,
        );
        await tester.pump();
        expect(
          find.byKey(const ValueKey('settings-asr-local-download-recommended')),
          findsOneWidget,
        );
        expect(
          tester
              .widget<Text>(
                _inPanel(
                  find.byKey(ValueKey('settings-asr-local-error-$defaultId')),
                ),
              )
              .data,
          l.settingsAsrLocalErrorInsufficientDiskSpace,
        );
        expect(
          _inPanel(
            find.byKey(ValueKey('settings-asr-local-progress-$defaultId')),
          ),
          findsNothing,
        );
        expect(
          _inPanel(
            find.byKey(ValueKey('settings-asr-local-cancel-$defaultId')),
          ),
          findsNothing,
        );

        store.setModelState(
          defaultId,
          TranscriptionModelStatus.ready,
          downloaded: defaultModel.bytes,
          total: defaultModel.bytes,
        );
        await tester.pump();
        expect(
          find.byKey(const ValueKey('settings-asr-local-download-recommended')),
          findsNothing,
        );
        final selector = find.byKey(
          const ValueKey('settings-asr-local-model-selector'),
        );
        expect(_inPanel(selector), findsOneWidget);
        expect(
          tester.widget<DropdownButton<String>>(selector).value,
          defaultId,
        );
        expect(
          tester
              .widget<Text>(
                _inPanel(
                  find.byKey(const ValueKey('settings-asr-local-ready-status')),
                ),
              )
              .data,
          l.settingsAsrLocalStatusReady,
        );
        expect(
          _inPanel(find.text(l.settingsAsrManageModels(1, 3))),
          findsOneWidget,
        );

        await _openModelsDialog(tester);
        expect(
          tester
              .widget<Text>(
                _inDialog(
                  find.byKey(ValueKey('settings-asr-local-status-$defaultId')),
                ),
              )
              .data,
          l.settingsAsrLocalStatusReady,
        );
        final target = TranscriptionModelCatalog.byId(
          'qwen3-asr-1.7b-8bit',
        )!;
        final id = target.id;

        final quarterBytes = (target.bytes * 25 + 99) ~/ 100;
        store.setModelState(
          id,
          TranscriptionModelStatus.downloading,
          downloaded: quarterBytes,
          total: target.bytes,
        );
        await tester.pump();
        expect(
          tester
              .widget<Text>(
                _inDialog(
                  find.byKey(ValueKey('settings-asr-local-status-$id')),
                ),
              )
              .data,
          l.settingsAsrLocalStatusDownloading(25),
        );
        final progress = _inDialog(
          find.byKey(ValueKey('settings-asr-local-progress-$id')),
        );
        expect(progress, findsOneWidget);
        expect(
          tester.widget<LinearProgressIndicator>(progress).value,
          closeTo(0.25, 0.001),
        );
        expect(
          _inDialog(find.byKey(ValueKey('settings-asr-local-download-$id'))),
          findsNothing,
        );
        expect(
          _inDialog(find.byKey(ValueKey('settings-asr-local-resume-$id'))),
          findsNothing,
        );
        expect(
          _inDialog(find.byKey(ValueKey('settings-asr-local-delete-$id'))),
          findsNothing,
        );
        expect(
          _inDialog(find.byKey(ValueKey('settings-asr-local-cancel-$id'))),
          findsOneWidget,
        );
        final selectTarget = _inDialog(
          find.byKey(ValueKey('settings-asr-local-select-$id')),
        );
        expect(tester.widget<TextButton>(selectTarget).onPressed, isNotNull);
        final dialogSemantics = tester.ensureSemantics();
        await tester.pump();
        expect(
          tester.getSemantics(progress).label,
          contains(l.settingsAsrLocalStatusDownloading(25)),
        );
        dialogSemantics.dispose();
        expect(
          _inPanel(find.text(l.settingsAsrManageModels(1, 3))),
          findsOneWidget,
        );

        final halfBytes = (target.bytes * 50 + 99) ~/ 100;
        store.setModelState(
          id,
          TranscriptionModelStatus.downloading,
          downloaded: halfBytes,
          total: target.bytes,
        );
        await tester.pump();
        expect(
          tester
              .widget<Text>(
                _inDialog(
                  find.byKey(ValueKey('settings-asr-local-status-$id')),
                ),
              )
              .data,
          l.settingsAsrLocalStatusDownloading(50),
        );

        store.setModelState(
          id,
          TranscriptionModelStatus.verifying,
          downloaded: target.bytes,
          total: target.bytes,
        );
        await tester.pump();
        expect(
          tester
              .widget<Text>(
                _inDialog(
                  find.byKey(ValueKey('settings-asr-local-status-$id')),
                ),
              )
              .data,
          l.settingsAsrLocalStatusVerifying,
        );
        expect(
          _inDialog(find.byKey(ValueKey('settings-asr-local-progress-$id'))),
          findsNothing,
        );
        expect(
          _inDialog(find.byKey(ValueKey('settings-asr-local-cancel-$id'))),
          findsOneWidget,
        );

        store.setModelState(
          id,
          TranscriptionModelStatus.ready,
          downloaded: target.bytes,
          total: target.bytes,
        );
        await tester.pump();
        expect(
          tester
              .widget<Text>(
                _inDialog(
                  find.byKey(ValueKey('settings-asr-local-status-$id')),
                ),
              )
              .data,
          l.settingsAsrLocalStatusReady,
        );
        expect(
          _inDialog(find.byKey(ValueKey('settings-asr-local-download-$id'))),
          findsNothing,
        );
        expect(
          _inDialog(find.byKey(ValueKey('settings-asr-local-delete-$id'))),
          findsOneWidget,
        );
        expect(
          _inDialog(find.byKey(ValueKey('settings-asr-local-cancel-$id'))),
          findsNothing,
        );
        expect(tester.widget<TextButton>(selectTarget).onPressed, isNotNull);
        expect(
          _inPanel(find.text(l.settingsAsrManageModels(2, 3))),
          findsOneWidget,
        );

        for (final (code, expected) in _errorCases(l)) {
          store.setModelState(id, TranscriptionModelStatus.failed, error: code);
          await tester.pump();
          expect(
            tester
                .widget<Text>(
                  _inDialog(
                    find.byKey(ValueKey('settings-asr-local-status-$id')),
                  ),
                )
                .data,
            l.settingsAsrLocalStatusFailed,
            reason: code,
          );
          final errorText = _inDialog(
            find.byKey(ValueKey('settings-asr-local-error-$id')),
          );
          expect(errorText, findsOneWidget, reason: code);
          expect(
            tester.widget<Text>(errorText).data,
            expected,
            reason: code,
          );
          expect(
            _inDialog(find.byKey(ValueKey('settings-asr-local-download-$id'))),
            findsOneWidget,
            reason: code,
          );
          expect(
            _inDialog(find.byKey(ValueKey('settings-asr-local-resume-$id'))),
            findsNothing,
            reason: code,
          );
          expect(
            _inDialog(find.byKey(ValueKey('settings-asr-local-delete-$id'))),
            findsOneWidget,
            reason: code,
          );
          expect(tester.widget<TextButton>(selectTarget).onPressed, isNotNull);
        }

        store.setModelState(id, TranscriptionModelStatus.failed);
        await tester.pump();
        expect(
          tester
              .widget<Text>(
                _inDialog(find.byKey(ValueKey('settings-asr-local-error-$id'))),
              )
              .data,
          l.settingsAsrLocalErrorGeneric,
        );

        store.setModelState(
          id,
          TranscriptionModelStatus.failed,
          downloaded: 2048,
          error: TranscriptionModelErrors.networkFailed,
        );
        await tester.pump();
        expect(
          _inDialog(find.byKey(ValueKey('settings-asr-local-resume-$id'))),
          findsOneWidget,
          reason: 'a failed download with a .part prefix offers resume',
        );
        expect(
          _inDialog(find.byKey(ValueKey('settings-asr-local-download-$id'))),
          findsNothing,
        );

        store.setModelState(
          id,
          TranscriptionModelStatus.notDownloaded,
          downloaded: 4096,
        );
        await tester.pump();
        expect(
          tester
              .widget<Text>(
                _inDialog(
                  find.byKey(ValueKey('settings-asr-local-status-$id')),
                ),
              )
              .data,
          l.settingsAsrStatusNotDownloaded,
        );
        final resume = _inDialog(
          find.byKey(ValueKey('settings-asr-local-resume-$id')),
        );
        expect(resume, findsOneWidget);
        expect(
          find.descendant(
            of: resume,
            matching: find.text(l.settingsAsrLocalActionResume),
          ),
          findsOneWidget,
        );
        expect(
          _inDialog(find.byKey(ValueKey('settings-asr-local-download-$id'))),
          findsNothing,
        );
        expect(
          _inDialog(find.byKey(ValueKey('settings-asr-local-delete-$id'))),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '$localeName: download, cancel, resume and delete confirmation flow in the modal',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final controller = _activeLocal(locale: locale);
        final store = _FakeModelStore();
        final engine = _FakeEngineService();
        await _pumpLocalEngine(
          tester,
          locale: locale,
          controller: controller,
          store: store,
          engine: engine,
        );
        final model = TranscriptionModelCatalog.byId(
          TranscriptionModelCatalog.defaultModelId,
        )!;
        final id = model.id;
        const mirror = 'http://127.0.0.1:45678/file';
        await _expandAdvanced(tester);
        await _enter(
          tester,
          const ValueKey('settings-asr-local-mirror-url'),
          'https://user:secret@mirror.example/file',
        );
        await _openModelsDialog(tester);
        await _tap(
          tester,
          _inDialog(find.byKey(ValueKey('settings-asr-local-download-$id'))),
        );
        expect(
          store.downloadIds,
          isEmpty,
          reason: 'mirror URLs with userinfo must be rejected before download',
        );
        _expectSnack(tester, l.settingsAsrLocalErrorInvalidMirrorUrl);
        expect(
          _inDialog(find.byKey(ValueKey('settings-asr-local-download-$id'))),
          findsOneWidget,
        );
        await _closeModelsDialog(tester, viaDone: true);

        await _enter(
          tester,
          const ValueKey('settings-asr-local-mirror-url'),
          mirror,
        );
        await _openModelsDialog(tester);
        await _tap(
          tester,
          _inDialog(find.byKey(ValueKey('settings-asr-local-download-$id'))),
        );
        expect(store.downloadIds, <String>[id]);
        expect(store.downloadMirrorUrls, <String?>[mirror]);

        store.setModelState(
          id,
          TranscriptionModelStatus.downloading,
          downloaded: model.bytes ~/ 10,
        );
        await tester.pump();
        expect(
          _inDialog(find.byKey(ValueKey('settings-asr-local-cancel-$id'))),
          findsOneWidget,
        );
        expect(
          _inDialog(find.byKey(ValueKey('settings-asr-local-delete-$id'))),
          findsNothing,
        );
        await _tap(
          tester,
          _inDialog(find.byKey(ValueKey('settings-asr-local-cancel-$id'))),
        );
        expect(store.cancelledIds, <String>[id]);

        store.setModelState(
          id,
          TranscriptionModelStatus.notDownloaded,
          downloaded: 4096,
        );
        await tester.pump();
        final resume = _inDialog(
          find.byKey(ValueKey('settings-asr-local-resume-$id')),
        );
        expect(resume, findsOneWidget);
        expect(
          find.descendant(
            of: resume,
            matching: find.text(l.settingsAsrLocalActionResume),
          ),
          findsOneWidget,
        );
        await _tap(tester, resume);
        expect(store.downloadIds, <String>[id, id]);
        expect(store.downloadMirrorUrls.last, mirror);

        store.setModelState(
          id,
          TranscriptionModelStatus.ready,
          downloaded: model.bytes,
        );
        await tester.pump();
        expect(
          tester
              .widget<Text>(
                _inDialog(find.byKey(ValueKey('settings-asr-local-status-$id'))),
              )
              .data,
          l.settingsAsrLocalStatusReady,
        );

        await _tap(
          tester,
          _inDialog(find.byKey(ValueKey('settings-asr-local-delete-$id'))),
        );
        final deleteDialog = find.byKey(
          const ValueKey('settings-asr-local-delete-dialog'),
        );
        expect(deleteDialog, findsOneWidget);
        expect(
          find.descendant(
            of: deleteDialog,
            matching: find.text(l.settingsAsrLocalDeleteTitle),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: deleteDialog,
            matching: find.text(
              l.settingsAsrLocalDeleteBody(model.displayName, _expectedSize(model.bytes)),
            ),
          ),
          findsOneWidget,
        );
        final inUseWarning = find.byKey(
          const ValueKey('settings-asr-local-delete-in-use-warning'),
        );
        expect(inUseWarning, findsOneWidget);
        expect(
          tester.widget<Text>(inUseWarning).data,
          l.settingsAsrLocalDeleteInUseWarning(model.displayName),
        );
        await _tap(
          tester,
          find.byKey(const ValueKey('settings-asr-local-delete-cancel')),
        );
        expect(find.byKey(const ValueKey('settings-asr-local-delete-dialog')), findsNothing);
        expect(store.deletedIds, isEmpty);
        expect(engine.releaseCalls, 0);
        expect(_cardFinder(id), findsOneWidget);

        final flagship = TranscriptionModelCatalog.byId('qwen3-asr-1.7b-8bit')!;
        store.setModelState(
          flagship.id,
          TranscriptionModelStatus.ready,
          downloaded: flagship.bytes,
        );
        await tester.pump();
        await _tap(
          tester,
          _inDialog(
            find.byKey(ValueKey('settings-asr-local-delete-${flagship.id}')),
          ),
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-delete-dialog')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-delete-in-use-warning')),
          findsNothing,
        );
        expect(
          find.text(
            l.settingsAsrLocalDeleteBody(
              flagship.displayName,
              _expectedSize(flagship.bytes),
            ),
          ),
          findsOneWidget,
        );
        await _tap(
          tester,
          find.byKey(const ValueKey('settings-asr-local-delete-confirm')),
        );
        expect(store.deletedIds, <String>[flagship.id]);
        expect(
          engine.releaseCalls,
          0,
          reason: 'deleting a non-current model must not release the helper',
        );
        _expectSnack(tester, l.settingsAsrLocalDeleted(flagship.displayName));
        expect(
          tester
              .widget<Text>(
                _inDialog(
                  find.byKey(ValueKey('settings-asr-local-status-${flagship.id}')),
                ),
              )
              .data,
          l.settingsAsrStatusNotDownloaded,
        );
        expect(_cardFinder(id), findsOneWidget);

        store.failDelete = true;
        await _tap(
          tester,
          _inDialog(find.byKey(ValueKey('settings-asr-local-delete-$id'))),
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-delete-in-use-warning')),
          findsOneWidget,
        );
        await _tap(
          tester,
          find.byKey(const ValueKey('settings-asr-local-delete-confirm')),
        );
        expect(store.deletedIds, contains(id));
        expect(
          engine.releaseCalls,
          1,
          reason: 'deleting the in-use model actively releases the helper',
        );
        _expectSnack(tester, l.settingsAsrLocalErrorDelete);
        expect(
          tester
              .widget<Text>(
                _inDialog(find.byKey(ValueKey('settings-asr-local-error-$id'))),
              )
              .data,
          l.settingsAsrLocalErrorDelete,
        );
        expect(
          tester
              .widget<Text>(
                _inDialog(find.byKey(ValueKey('settings-asr-local-status-$id'))),
              )
              .data,
          l.settingsAsrLocalStatusFailed,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '$localeName: selecting a ready model saves and activates the fixed local profile',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final cloud = AsrProfile(
          id: 'p_groq001',
          label: 'Groq',
          provider: AsrProviderIds.openAi,
          baseUrl: 'https://api.groq.com/openai',
          model: 'whisper-large-v3-turbo',
          mode: AsrMode.batch,
          options: const <String, Object?>{'fieldProfile': 'openai'},
          secretRef: 'memory:p_groq001',
        );
        final controller = _activeLocal(
          locale: locale,
          extraProfiles: <AsrProfile>[cloud],
        );
        final store = _FakeModelStore();
        final defaultModel = TranscriptionModelCatalog.byId(
          TranscriptionModelCatalog.defaultModelId,
        )!;
        final flagship = TranscriptionModelCatalog.byId(
          'qwen3-asr-1.7b-8bit',
        )!;
        store.setModelState(
          defaultModel.id,
          TranscriptionModelStatus.ready,
          downloaded: defaultModel.bytes,
        );
        store.setModelState(
          flagship.id,
          TranscriptionModelStatus.ready,
          downloaded: flagship.bytes,
        );
        final engine = _FakeEngineService();
        await _pumpLocalEngine(
          tester,
          locale: locale,
          controller: controller,
          store: store,
          engine: engine,
        );
        final selector = find.byKey(
          const ValueKey('settings-asr-local-model-selector'),
        );
        expect(_inPanel(selector), findsOneWidget);
        expect(
          tester.widget<DropdownButton<String>>(selector).value,
          defaultModel.id,
        );
        expect(
          tester
              .widget<Text>(
                _inPanel(
                  find.byKey(const ValueKey('settings-asr-local-ready-status')),
                ),
              )
              .data,
          l.settingsAsrLocalStatusReady,
        );
        expect(
          _inPanel(find.text(l.settingsAsrManageModels(2, 3))),
          findsOneWidget,
        );

        await _openModelsDialog(tester);
        expect(
          _inDialog(
            find.byKey(ValueKey('settings-asr-local-current-${defaultModel.id}')),
          ),
          findsOneWidget,
        );
        expect(
          _inDialog(
            find.byKey(ValueKey('settings-asr-local-current-${flagship.id}')),
          ),
          findsNothing,
        );
        final flagshipSelect = _inDialog(
          find.byKey(ValueKey('settings-asr-local-select-${flagship.id}')),
        );
        expect(tester.widget<TextButton>(flagshipSelect).onPressed, isNotNull);
        await _tap(tester, flagshipSelect);

        expect(controller.savedProfiles, hasLength(1));
        final saved = controller.savedProfiles.single;
        _expectLocalProfile(saved, modelId: flagship.id, l: l);
        expect(controller.activeProfileSets, <String?>[
          AsrLocalEngineOptions.profileId,
        ]);
        expect(controller.activeAsrProfileId, AsrLocalEngineOptions.profileId);
        expect(
          controller.profilesDocument.profiles.map((profile) => profile.id),
          containsAll(<String>[AsrLocalEngineOptions.profileId, 'p_groq001']),
        );
        _expectSnack(
          tester,
          l.settingsAsrLocalModelSelected(flagship.displayName),
        );
        expect(
          _inDialog(
            find.byKey(ValueKey('settings-asr-local-current-${flagship.id}')),
          ),
          findsOneWidget,
        );
        expect(
          _inDialog(
            find.byKey(ValueKey('settings-asr-local-current-${defaultModel.id}')),
          ),
          findsNothing,
        );
        final selectedFlagship = tester.widget<TextButton>(
          _inDialog(
            find.byKey(ValueKey('settings-asr-local-select-${flagship.id}')),
          ),
        );
        expect(selectedFlagship.onPressed, isNull);
        expect(
          find.descendant(
            of: flagshipSelect,
            matching: find.text(l.settingsAsrLocalCurrentBadge),
          ),
          findsOneWidget,
        );
        final defaultSelect = _inDialog(
          find.byKey(ValueKey('settings-asr-local-select-${defaultModel.id}')),
        );
        expect(tester.widget<TextButton>(defaultSelect).onPressed, isNotNull);
        expect(
          find.descendant(
            of: defaultSelect,
            matching: find.text(l.settingsAsrLocalActionSetActive),
          ),
          findsOneWidget,
        );
        expect(
          tester
              .widget<Text>(
                _inDialog(
                  find.byKey(
                    ValueKey('settings-asr-local-status-${flagship.id}'),
                  ),
                ),
              )
              .data,
          l.settingsAsrLocalStatusReady,
        );
        await _closeModelsDialog(tester);

        expect(
          tester.widget<DropdownButton<String>>(selector).value,
          flagship.id,
        );
        expect(
          tester
              .widget<Text>(
                _inPanel(
                  find.byKey(const ValueKey('settings-asr-local-ready-status')),
                ),
              )
              .data,
          l.settingsAsrLocalStatusReady,
        );
        await _ensureAdvancedExpanded(tester);
        expect(
          find.byKey(const ValueKey('settings-asr-local-context')),
          findsOneWidget,
        );

        await _tap(tester, selector);
        await _tap(tester, find.text(defaultModel.displayName).last);
        expect(controller.savedProfiles, hasLength(2));
        _expectLocalProfile(
          controller.savedProfiles.last,
          modelId: defaultModel.id,
          l: l,
        );
        expect(controller.activeProfileSets, <String?>[
          AsrLocalEngineOptions.profileId,
          AsrLocalEngineOptions.profileId,
        ]);
        expect(controller.activeAsrProfileId, AsrLocalEngineOptions.profileId);
        _expectSnack(
          tester,
          l.settingsAsrLocalModelSelected(defaultModel.displayName),
        );
        expect(
          tester.widget<DropdownButton<String>>(selector).value,
          defaultModel.id,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '$localeName: mirror URL and idle timeout validate under advanced and save with one button',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final other = lookupAppLocalizations(
          locale == AppLocale.zh ? const Locale('en') : const Locale('zh'),
        );
        final controller = _activeLocal(locale: locale);
        final store = _FakeModelStore();
        final engine = _FakeEngineService();
        await _pumpLocalEngine(
          tester,
          locale: locale,
          controller: controller,
          store: store,
          engine: engine,
        );
        const idleKey = ValueKey('settings-asr-local-idle-seconds');
        const mirrorKey = ValueKey('settings-asr-local-mirror-url');
        const saveKey = ValueKey('settings-asr-local-save-settings');
        expect(find.byKey(idleKey), findsNothing);
        expect(find.byKey(mirrorKey), findsNothing);
        expect(find.byKey(saveKey), findsNothing);

        await _expandAdvanced(tester);
        expect(find.byKey(saveKey), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(saveKey),
            matching: find.text(l.settingsAsrLocalSaveSettings),
          ),
          findsOneWidget,
        );
        expect(find.text(other.settingsAsrLocalSaveSettings), findsNothing);
        expect(
          tester.widget<TextField>(_textField(idleKey)).controller!.text,
          '120',
        );
        expect(
          tester.widget<TextField>(_textField(mirrorKey)).controller!.text,
          isEmpty,
        );
        expect(
          tester
              .widget<TextField>(_textField(idleKey))
              .decoration
              ?.hintText,
          l.asrSettingsDefaultHint(
            AsrLocalEngineOptions.defaultIdleTimeoutSeconds,
          ),
        );
        expect(
          tester
              .widget<TextField>(_textField(mirrorKey))
              .decoration
              ?.hintText,
          l.settingsAsrLocalMirrorHint,
        );
        expect(find.text(l.settingsAsrLocalMirrorHelp), findsOneWidget);
        expect(find.text(other.settingsAsrLocalMirrorHelp), findsNothing);
        expect(
          find.byKey(const ValueKey('settings-asr-local-context')),
          findsOneWidget,
        );

        final rangeError = l.settingsAsrLocalIdleRangeError(
          AsrLocalEngineOptions.minIdleTimeoutSeconds,
          AsrLocalEngineOptions.maxIdleTimeoutSeconds,
          AsrLocalEngineOptions.defaultIdleTimeoutSeconds,
        );
        await _enter(tester, idleKey, '29');
        await _tap(tester, find.byKey(saveKey));
        expect(controller.savedProfiles, isEmpty);
        expect(
          tester.widget<TextField>(_textField(idleKey)).decoration?.errorText,
          rangeError,
        );
        _expectSnack(tester, l.asrSettingsUnsavedSnack(rangeError));
        expect(controller.activeProfileSets, isEmpty);

        await _enter(tester, idleKey, '1801');
        await _tap(tester, find.byKey(saveKey));
        expect(controller.savedProfiles, isEmpty);
        expect(
          tester.widget<TextField>(_textField(idleKey)).decoration?.errorText,
          rangeError,
        );
        _expectSnack(tester, l.asrSettingsUnsavedSnack(rangeError));

        await _enter(tester, idleKey, '240');
        await _enter(tester, mirrorKey, 'ftp://mirror.example/file');
        await _tap(tester, find.byKey(saveKey));
        expect(controller.savedProfiles, isEmpty);
        expect(
          tester.widget<TextField>(_textField(mirrorKey)).decoration?.errorText,
          l.settingsAsrLocalErrorInvalidMirrorUrl,
        );
        expect(
          tester.widget<TextField>(_textField(idleKey)).decoration?.errorText,
          isNull,
        );
        _expectSnack(
          tester,
          l.asrSettingsUnsavedSnack(l.settingsAsrLocalErrorInvalidMirrorUrl),
        );

        await _enter(
          tester,
          mirrorKey,
          'https://user:secret@mirror.example/file',
        );
        await _tap(tester, find.byKey(saveKey));
        expect(controller.savedProfiles, isEmpty);
        expect(
          tester.widget<TextField>(_textField(mirrorKey)).decoration?.errorText,
          l.settingsAsrLocalErrorInvalidMirrorUrl,
        );
        _expectSnack(
          tester,
          l.asrSettingsUnsavedSnack(l.settingsAsrLocalErrorInvalidMirrorUrl),
        );

        await _enter(tester, mirrorKey, 'https://mirror.example/file');
        await _tap(tester, find.byKey(saveKey));
        expect(controller.savedProfiles, hasLength(1));
        final saved = controller.savedProfiles.single;
        _expectLocalProfile(
          saved,
          modelId: TranscriptionModelCatalog.defaultModelId,
          idleTimeoutSeconds: 240,
          mirrorUrl: 'https://mirror.example/file',
          l: l,
        );
        expect(
          tester.widget<TextField>(_textField(idleKey)).decoration?.errorText,
          isNull,
        );
        expect(
          tester.widget<TextField>(_textField(mirrorKey)).decoration?.errorText,
          isNull,
        );
        _expectSnack(tester, l.settingsAsrLocalSettingsSaved);
        expect(
          controller.activeProfileSets,
          isEmpty,
          reason: 'saving engine settings must not switch the active profile',
        );

        await _enter(tester, mirrorKey, '');
        await _enter(tester, idleKey, '1800');
        await _tap(tester, find.byKey(saveKey));
        expect(controller.savedProfiles, hasLength(2));
        _expectLocalProfile(
          controller.savedProfiles.last,
          modelId: TranscriptionModelCatalog.defaultModelId,
          idleTimeoutSeconds: 1800,
          l: l,
        );
        expect(controller.activeProfileSets, isEmpty);
        expect(
          tester.widget<TextField>(_textField(mirrorKey)).decoration?.errorText,
          isNull,
        );
        _expectSnack(tester, l.settingsAsrLocalSettingsSaved);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '$localeName: hotword context follows supportsContext and saves',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final other = lookupAppLocalizations(
          locale == AppLocale.zh ? const Locale('en') : const Locale('zh'),
        );
        final controller = _activeLocal(locale: locale);
        final store = _FakeModelStore();
        final engine = _FakeEngineService();
        await _pumpLocalEngine(
          tester,
          locale: locale,
          controller: controller,
          store: store,
          engine: engine,
        );
        const contextKey = ValueKey('settings-asr-local-context');
        const contextHelpKey = ValueKey('settings-asr-local-context-help');
        await _expandAdvanced(tester);
        expect(find.byKey(contextKey), findsOneWidget);
        expect(find.byKey(contextHelpKey), findsOneWidget);
        expect(find.text(l.settingsAsrLocalContextLabel), findsOneWidget);
        expect(find.text(l.settingsAsrLocalContextHelp), findsOneWidget);
        expect(find.text(other.settingsAsrLocalContextLabel), findsNothing);
        expect(find.text(other.settingsAsrLocalContextHelp), findsNothing);
        expect(
          tester
              .widget<TextField>(_textField(contextKey))
              .decoration
              ?.hintText,
          l.settingsAsrLocalContextHint,
        );

        await _enter(tester, contextKey, '  Apple, Vision Pro  ');
        await _tap(
          tester,
          find.byKey(const ValueKey('settings-asr-local-save-settings')),
        );
        expect(controller.savedProfiles, hasLength(1));
        _expectLocalProfile(
          controller.savedProfiles.single,
          modelId: TranscriptionModelCatalog.defaultModelId,
          context: 'Apple, Vision Pro',
          l: l,
        );
        _expectSnack(tester, l.settingsAsrLocalSettingsSaved);
        expect(
          tester.widget<TextField>(_textField(contextKey)).controller!.text,
          'Apple, Vision Pro',
        );

        final whisper = TranscriptionModelCatalog.byId(
          'whisper-large-v3-turbo-asr-8bit',
        )!;
        await _openModelsDialog(tester);
        await _tap(
          tester,
          _inDialog(
            find.byKey(ValueKey('settings-asr-local-select-${whisper.id}')),
          ),
        );
        expect(controller.savedProfiles, hasLength(2));
        final savedWhisper = controller.savedProfiles.last;
        expect(
          savedWhisper.options[AsrLocalEngineOptions.optionModelId],
          whisper.id,
        );
        expect(AsrLocalEngineProfile.supportsContext(savedWhisper), isFalse);
        expect(AsrLocalEngineProfile.contextOf(savedWhisper), isEmpty);
        _expectSnack(
          tester,
          l.settingsAsrLocalModelSelected(whisper.displayName),
        );
        expect(
          _inDialog(
            find.byKey(ValueKey('settings-asr-local-current-${whisper.id}')),
          ),
          findsOneWidget,
        );
        expect(find.byKey(contextKey), findsNothing);
        expect(find.byKey(contextHelpKey), findsNothing);
        await _closeModelsDialog(tester, viaDone: true);
        expect(find.byKey(contextKey), findsNothing);
        expect(find.byKey(contextHelpKey), findsNothing);
        expect(find.text(l.settingsAsrLocalContextLabel), findsNothing);
        expect(
          find.byKey(const ValueKey('settings-asr-local-download-recommended')),
          findsOneWidget,
        );

        final flagship = TranscriptionModelCatalog.byId(
          'qwen3-asr-1.7b-8bit',
        )!;
        await _openModelsDialog(tester);
        await _tap(
          tester,
          _inDialog(
            find.byKey(ValueKey('settings-asr-local-select-${flagship.id}')),
          ),
        );
        expect(controller.savedProfiles, hasLength(3));
        final savedFlagship = controller.savedProfiles.last;
        expect(
          savedFlagship.options[AsrLocalEngineOptions.optionModelId],
          flagship.id,
        );
        expect(AsrLocalEngineProfile.supportsContext(savedFlagship), isTrue);
        expect(
          AsrLocalEngineProfile.contextOf(savedFlagship),
          'Apple, Vision Pro',
        );
        _expectSnack(
          tester,
          l.settingsAsrLocalModelSelected(flagship.displayName),
        );
        expect(
          _inDialog(
            find.byKey(ValueKey('settings-asr-local-current-${flagship.id}')),
          ),
          findsOneWidget,
        );
        await _closeModelsDialog(tester, viaDone: true);
        expect(find.byKey(contextKey), findsOneWidget);
        expect(find.byKey(contextHelpKey), findsOneWidget);
        expect(
          tester.widget<TextField>(_textField(contextKey)).controller!.text,
          'Apple, Vision Pro',
        );

        await _enter(tester, contextKey, '   ');
        await _tap(
          tester,
          find.byKey(const ValueKey('settings-asr-local-save-settings')),
        );
        expect(controller.savedProfiles, hasLength(4));
        _expectLocalProfile(
          controller.savedProfiles.last,
          modelId: flagship.id,
          l: l,
        );
        expect(
          tester.widget<TextField>(_textField(contextKey)).controller!.text,
          isEmpty,
        );
        _expectSnack(tester, l.settingsAsrLocalSettingsSaved);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('$localeName: engine health states and release action', (
      tester,
    ) async {
      final l = lookupAppLocalizations(flutterLocale);
      final controller = _activeLocal(locale: locale);
      final store = _FakeModelStore();
      final engine = _FakeEngineService();
      await _pumpLocalEngine(
        tester,
        locale: locale,
        controller: controller,
        store: store,
        engine: engine,
      );
      expect(engine.debugHasListeners, isTrue);
      final release = find.byKey(const ValueKey('settings-asr-local-release'));
      final status = find.byKey(
        const ValueKey('settings-asr-local-engine-status'),
      );
      expect(
        tester.widget<Text>(status).data,
        l.settingsAsrLocalEngineStatus(l.settingsAsrLocalEngineStateStopped),
      );
      expect(tester.widget<OutlinedButton>(release).onPressed, isNull);

      engine.emit(TranscriptionEngineState.starting);
      await tester.pump();
      expect(
        tester.widget<Text>(status).data,
        l.settingsAsrLocalEngineStatus(l.settingsAsrLocalEngineStateStarting),
      );
      expect(tester.widget<OutlinedButton>(release).onPressed, isNotNull);

      engine.emit(TranscriptionEngineState.ready);
      await tester.pump();
      expect(
        tester.widget<Text>(status).data,
        l.settingsAsrLocalEngineStatus(l.settingsAsrLocalEngineStateReady),
      );
      await _tap(tester, release);
      expect(engine.releaseCalls, 1);
      _expectSnack(tester, l.settingsAsrLocalReleaseDone);
      await tester.pump();
      expect(
        tester.widget<Text>(status).data,
        l.settingsAsrLocalEngineStatus(l.settingsAsrLocalEngineStateStopped),
      );
      expect(tester.widget<OutlinedButton>(release).onPressed, isNull);

      engine.emit(TranscriptionEngineState.failed);
      await tester.pump();
      expect(
        tester.widget<Text>(status).data,
        l.settingsAsrLocalEngineStatus(l.settingsAsrLocalEngineStateFailed),
      );
      expect(tester.widget<OutlinedButton>(release).onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      '$localeName: legacy local model shows the upgrade warning and switches to the default',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final other = lookupAppLocalizations(
          locale == AppLocale.zh ? const Locale('en') : const Locale('zh'),
        );
        final controller = _activeLocal(
          locale: locale,
          modelId: 'qwen3-asr-0.6b-q4km',
        );
        final store = _FakeModelStore();
        final defaultModel = TranscriptionModelCatalog.byId(
          TranscriptionModelCatalog.defaultModelId,
        )!;
        store.setModelState(
          defaultModel.id,
          TranscriptionModelStatus.ready,
          downloaded: defaultModel.bytes,
        );
        final engine = _FakeEngineService();
        await _pumpLocalEngine(
          tester,
          locale: locale,
          controller: controller,
          store: store,
          engine: engine,
        );
        final hint = find.byKey(
          const ValueKey('settings-asr-local-model-upgraded'),
        );
        expect(hint, findsOneWidget);
        expect(tester.widget<Text>(hint).data, l.settingsAsrLocalModelUpgraded);
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('settings-asr-auto-reason')),
              )
              .data,
          l.settingsAsrLocalModelUpgraded,
        );
        expect(find.text(l.settingsAsrLocalModelUpgraded), findsNWidgets(2));
        expect(find.text(other.settingsAsrLocalModelUpgraded), findsNothing);
        expect(
          find.byKey(const ValueKey('settings-asr-local-download-recommended')),
          findsNothing,
        );
        final switchDefault = find.byKey(
          const ValueKey('settings-asr-local-switch-default'),
        );
        expect(switchDefault, findsOneWidget);
        expect(
          find.descendant(
            of: switchDefault,
            matching: find.text(l.settingsAsrLocalSwitchDefault),
          ),
          findsOneWidget,
        );
        final selector = find.byKey(
          const ValueKey('settings-asr-local-model-selector'),
        );
        expect(selector, findsOneWidget);
        expect(tester.widget<DropdownButton<String>>(selector).value, isNull);
        expect(find.text(l.settingsAsrLocalSelectModelHint), findsOneWidget);
        expect(
          find.byKey(const ValueKey('settings-asr-local-ready-status')),
          findsNothing,
        );
        await _expandAdvanced(tester);
        expect(
          find.byKey(const ValueKey('settings-asr-local-context')),
          findsNothing,
          reason: 'unknown legacy model does not support context',
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-mirror-url')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-idle-seconds')),
          findsOneWidget,
        );

        await _openModelsDialog(tester);
        for (final model in TranscriptionModelCatalog.models) {
          expect(
            _inDialog(
              find.byKey(ValueKey('settings-asr-local-current-${model.id}')),
            ),
            findsNothing,
            reason: '${model.id}: legacy id must not mark a model current',
          );
          final select = _inDialog(
            find.byKey(ValueKey('settings-asr-local-select-${model.id}')),
          );
          expect(
            tester.widget<TextButton>(select).onPressed,
            isNotNull,
            reason: '${model.id}: stays selectable for recovery',
          );
        }
        await _closeModelsDialog(tester, viaDone: true);

        await _tap(tester, switchDefault);
        expect(controller.savedProfiles, hasLength(1));
        _expectLocalProfile(
          controller.savedProfiles.single,
          modelId: defaultModel.id,
          l: l,
        );
        expect(controller.activeProfileSets, <String?>[
          AsrLocalEngineOptions.profileId,
        ]);
        expect(controller.activeAsrProfileId, AsrLocalEngineOptions.profileId);
        _expectSnack(
          tester,
          l.settingsAsrLocalModelSelected(defaultModel.displayName),
        );
        expect(hint, findsNothing);
        expect(switchDefault, findsNothing);
        expect(
          find.byKey(const ValueKey('settings-asr-local-download-recommended')),
          findsNothing,
        );
        expect(tester.widget<DropdownButton<String>>(selector).value, defaultModel.id);
        expect(
          tester
              .widget<Text>(
                _inPanel(
                  find.byKey(const ValueKey('settings-asr-local-ready-status')),
                ),
              )
              .data,
          l.settingsAsrLocalStatusReady,
        );
        await _ensureAdvancedExpanded(tester);
        expect(
          find.byKey(const ValueKey('settings-asr-local-context')),
          findsOneWidget,
        );
        await _openModelsDialog(tester);
        expect(
          _inDialog(
            find.byKey(ValueKey('settings-asr-local-current-${defaultModel.id}')),
          ),
          findsOneWidget,
        );
        expect(
          tester
              .widget<TextButton>(
                _inDialog(
                  find.byKey(
                    ValueKey('settings-asr-local-select-${defaultModel.id}'),
                  ),
                ),
              )
              .onPressed,
          isNull,
        );
        await _closeModelsDialog(tester, viaDone: true);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '$localeName: removed local model falls back through the recommended download',
      (tester) async {
        final l = lookupAppLocalizations(flutterLocale);
        final controller = _activeLocal(
          locale: locale,
          modelId: 'glm-asr-nano-2512-4bit',
        );
        final store = _FakeModelStore();
        final defaultModel = TranscriptionModelCatalog.byId(
          TranscriptionModelCatalog.defaultModelId,
        )!;
        final engine = _FakeEngineService();
        await _pumpLocalEngine(
          tester,
          locale: locale,
          controller: controller,
          store: store,
          engine: engine,
        );
        final hint = find.byKey(
          const ValueKey('settings-asr-local-model-upgraded'),
        );
        expect(hint, findsOneWidget);
        expect(tester.widget<Text>(hint).data, l.settingsAsrLocalModelUpgraded);
        expect(
          find.byKey(const ValueKey('settings-asr-local-switch-default')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-model-selector')),
          findsNothing,
        );
        final downloadRecommended = find.byKey(
          const ValueKey('settings-asr-local-download-recommended'),
        );
        expect(downloadRecommended, findsOneWidget);
        expect(
          find.descendant(
            of: downloadRecommended,
            matching: find.text(
              l.settingsAsrLocalDownloadRecommended(
                defaultModel.displayName,
                _expectedSize(defaultModel.bytes),
              ),
            ),
          ),
          findsOneWidget,
        );
        await _expandAdvanced(tester);
        expect(
          find.byKey(const ValueKey('settings-asr-local-context')),
          findsNothing,
        );

        await _tap(tester, downloadRecommended);
        expect(controller.savedProfiles, hasLength(1));
        _expectLocalProfile(
          controller.savedProfiles.single,
          modelId: defaultModel.id,
          l: l,
        );
        expect(controller.activeProfileSets, <String?>[
          AsrLocalEngineOptions.profileId,
        ]);
        expect(controller.activeAsrProfileId, AsrLocalEngineOptions.profileId);
        expect(store.downloadIds, <String>[defaultModel.id]);
        expect(store.downloadMirrorUrls, <String?>[null]);
        expect(find.byType(SnackBar), findsNothing);
        expect(hint, findsNothing);
        expect(downloadRecommended, findsOneWidget);
        await _ensureAdvancedExpanded(tester);
        expect(
          find.byKey(const ValueKey('settings-asr-local-context')),
          findsOneWidget,
        );
        await _openModelsDialog(tester);
        expect(
          _inDialog(
            find.byKey(ValueKey('settings-asr-local-current-${defaultModel.id}')),
          ),
          findsOneWidget,
        );
        expect(
          tester
              .widget<TextButton>(
                _inDialog(
                  find.byKey(
                    ValueKey('settings-asr-local-select-${defaultModel.id}'),
                  ),
                ),
              )
              .onPressed,
          isNull,
        );
        expect(
          tester
              .widget<Text>(
                _inDialog(
                  find.byKey(
                    ValueKey('settings-asr-local-status-${defaultModel.id}'),
                  ),
                ),
              )
              .data,
          l.settingsAsrStatusNotDownloaded,
        );
        await _closeModelsDialog(tester, viaDone: true);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'saved local model without an active local profile is not current until local mode is selected',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      const savedModelId = 'qwen3-asr-1.7b-8bit';
      final controller = _controllerWith(
        locale: AppLocale.zh,
        activeProfileId: null,
        localOptions: const <String, Object?>{
          AsrLocalEngineOptions.optionEngine:
              AsrLocalEngineOptions.enginePcm2text,
          AsrLocalEngineOptions.optionModelId: savedModelId,
        },
      );
      final store = _FakeModelStore();
      final engine = _FakeEngineService();
      await _pumpLocalEngine(
        tester,
        locale: AppLocale.zh,
        controller: controller,
        store: store,
        engine: engine,
      );
      expect(find.byKey(const ValueKey('settings-asr-off-note')), findsOneWidget);
      expect(_panelFinder(), findsNothing);
      expect(
        find.byKey(const ValueKey('settings-asr-local-model-upgraded')),
        findsNothing,
      );
      for (final model in TranscriptionModelCatalog.models) {
        expect(
          find.byKey(ValueKey('settings-asr-local-current-${model.id}')),
          findsNothing,
          reason: '${model.id}: local engine is not active yet',
        );
      }

      await _tap(
        tester,
        _modeChoiceText(l, l.settingsAsrModeLocal),
      );
      expect(
        controller.savedProfiles,
        isEmpty,
        reason: 'activating the saved local profile must not rewrite it',
      );
      expect(controller.activeProfileSets, <String?>[
        AsrLocalEngineOptions.profileId,
      ]);
      expect(controller.activeAsrProfileId, AsrLocalEngineOptions.profileId);
      expect(_panelFinder(), findsOneWidget);
      expect(
        find.byKey(const ValueKey('settings-asr-local-model-upgraded')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('settings-asr-local-download-recommended')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('settings-asr-local-model-selector')),
        findsNothing,
      );

      await _openModelsDialog(tester);
      final savedModel = TranscriptionModelCatalog.byId(savedModelId)!;
      expect(
        _inDialog(
          find.byKey(ValueKey('settings-asr-local-current-$savedModelId')),
        ),
        findsOneWidget,
      );
      expect(
        _inDialog(
          find.byKey(
            ValueKey(
              'settings-asr-local-current-'
              '${TranscriptionModelCatalog.defaultModelId}',
            ),
          ),
        ),
        findsNothing,
      );
      final savedSelect = _inDialog(
        find.byKey(ValueKey('settings-asr-local-select-$savedModelId')),
      );
      expect(tester.widget<TextButton>(savedSelect).onPressed, isNull);
      expect(
        find.descendant(
          of: savedSelect,
          matching: find.text(l.settingsAsrLocalCurrentBadge),
        ),
        findsOneWidget,
      );
      final defaultSelect = _inDialog(
        find.byKey(
          ValueKey(
            'settings-asr-local-select-'
            '${TranscriptionModelCatalog.defaultModelId}',
          ),
        ),
      );
      expect(tester.widget<TextButton>(defaultSelect).onPressed, isNotNull);
      expect(
        find.descendant(
          of: defaultSelect,
          matching: find.text(l.settingsAsrLocalActionSetActive),
        ),
        findsOneWidget,
      );
      for (final model in TranscriptionModelCatalog.models) {
        expect(
          _inDialog(
            find.byKey(ValueKey('settings-asr-local-mirror-${model.id}')),
          ),
          findsNothing,
          reason: '${model.id}: no saved source/mirror',
        );
        expect(
          tester
              .widget<Text>(
                _inDialog(
                  find.byKey(ValueKey('settings-asr-local-status-${model.id}')),
                ),
              )
              .data,
          l.settingsAsrStatusNotDownloaded,
          reason: model.id,
        );
      }
      expect(
        tester
            .widget<Text>(
              _inDialog(
                find.byKey(
                  ValueKey('settings-asr-local-status-$savedModelId'),
                ),
              ),
            )
            .data,
        l.settingsAsrStatusNotDownloaded,
      );
      expect(savedModel.id, savedModelId);
      await _closeModelsDialog(tester, viaDone: true);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('existing local profile options prefill the engine group', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    const savedModelId = 'qwen3-asr-1.7b-8bit';
    const mirror = 'https://mirror.example/file';
    final controller = _activeLocal(
      locale: AppLocale.zh,
      modelId: savedModelId,
      language: 'zh',
      idleTimeoutSeconds: 300,
      mirrorUrl: mirror,
      context: 'Apple, Vision Pro',
    );
    final store = _FakeModelStore();
    final engine = _FakeEngineService();
    await _pumpLocalEngine(
      tester,
      locale: AppLocale.zh,
      controller: controller,
      store: store,
      engine: engine,
    );
    await _expandAdvanced(tester);
    expect(
      tester
          .widget<TextField>(
            _textField(const ValueKey('settings-asr-local-idle-seconds')),
          )
          .controller!
          .text,
      '300',
    );
    expect(
      tester
          .widget<TextField>(
            _textField(const ValueKey('settings-asr-local-mirror-url')),
          )
          .controller!
          .text,
      mirror,
    );
    expect(
      tester
          .widget<TextField>(
            _textField(const ValueKey('settings-asr-local-context')),
          )
          .controller!
          .text,
      'Apple, Vision Pro',
    );
    expect(
      find.byKey(const ValueKey('settings-asr-local-model-upgraded')),
      findsNothing,
    );
    await _openModelsDialog(tester);
    for (final model in TranscriptionModelCatalog.models) {
      final card = _cardFinder(model.id);
      final mirrorLine = _inDialog(
        find.byKey(ValueKey('settings-asr-local-mirror-${model.id}')),
      );
      expect(mirrorLine, findsOneWidget, reason: model.id);
      expect(
        tester.widget<Text>(mirrorLine).data,
        l.settingsAsrLocalMirrorLine(mirror),
        reason: model.id,
      );
      expect(
        find.descendant(of: card, matching: find.byTooltip(mirror)),
        findsOneWidget,
        reason: model.id,
      );
    }
    expect(
      _inDialog(find.byKey(const ValueKey('settings-asr-local-current-$savedModelId'))),
      findsOneWidget,
    );
    expect(
      _inDialog(
        find.byKey(
          ValueKey(
            'settings-asr-local-current-'
            '${TranscriptionModelCatalog.defaultModelId}',
          ),
        ),
      ),
      findsNothing,
    );
    final savedSelect = _inDialog(
      find.byKey(const ValueKey('settings-asr-local-select-$savedModelId')),
    );
    expect(tester.widget<TextButton>(savedSelect).onPressed, isNull);
    expect(
      find.descendant(
        of: savedSelect,
        matching: find.text(l.settingsAsrLocalCurrentBadge),
      ),
      findsOneWidget,
    );
    final defaultSelect = _inDialog(
      find.byKey(
        ValueKey(
          'settings-asr-local-select-'
          '${TranscriptionModelCatalog.defaultModelId}',
        ),
      ),
    );
    expect(tester.widget<TextButton>(defaultSelect).onPressed, isNotNull);
    expect(
      find.descendant(
        of: defaultSelect,
        matching: find.text(l.settingsAsrLocalActionSetActive),
      ),
      findsOneWidget,
    );
    expect(
      find.byKey(
        ValueKey('settings-asr-profile-${AsrLocalEngineOptions.profileId}'),
      ),
      findsNothing,
    );
    await _closeModelsDialog(tester, viaDone: true);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'local engine profile language selection survives option and model saves',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final controller = _activeLocal(
        locale: AppLocale.zh,
        language: 'zh',
        idleTimeoutSeconds: 300,
      );
      final store = _FakeModelStore();
      final engine = _FakeEngineService();
      await _pumpLocalEngine(
        tester,
        locale: AppLocale.zh,
        controller: controller,
        store: store,
        engine: engine,
      );
      await _expandAdvanced(tester);
      await _enter(
        tester,
        const ValueKey('settings-asr-local-idle-seconds'),
        '240',
      );
      await _enter(
        tester,
        const ValueKey('settings-asr-local-context'),
        'Apple, Vision Pro',
      );
      await _tap(
        tester,
        find.byKey(const ValueKey('settings-asr-local-save-settings')),
      );
      expect(controller.savedProfiles, hasLength(1));
      _expectLocalProfile(
        controller.savedProfiles.last,
        modelId: TranscriptionModelCatalog.defaultModelId,
        idleTimeoutSeconds: 240,
        context: 'Apple, Vision Pro',
        language: 'zh',
        l: l,
      );
      expect(controller.activeProfileSets, isEmpty);
      _expectSnack(tester, l.settingsAsrLocalSettingsSaved);

      const flagshipId = 'qwen3-asr-1.7b-8bit';
      final flagship = TranscriptionModelCatalog.byId(flagshipId)!;
      await _openModelsDialog(tester);
      await _tap(
        tester,
        _inDialog(
          find.byKey(ValueKey('settings-asr-local-select-$flagshipId')),
        ),
      );
      expect(controller.savedProfiles, hasLength(2));
      final selected = controller.savedProfiles.last;
      _expectLocalProfile(
        selected,
        modelId: flagshipId,
        idleTimeoutSeconds: 240,
        context: 'Apple, Vision Pro',
        language: 'zh',
        l: l,
      );
      expect(controller.activeProfileSets, <String?>[
        AsrLocalEngineOptions.profileId,
      ]);
      _expectSnack(
        tester,
        l.settingsAsrLocalModelSelected(flagship.displayName),
      );
      await _closeModelsDialog(tester, viaDone: true);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('unknown local model ids are not shown as the current model', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    final controller = _activeLocal(
      locale: AppLocale.zh,
      modelId: 'not-a-catalog-model',
    );
    final store = _FakeModelStore();
    final engine = _FakeEngineService();
    await _pumpLocalEngine(
      tester,
      locale: AppLocale.zh,
      controller: controller,
      store: store,
      engine: engine,
    );
    final hint = find.byKey(
      const ValueKey('settings-asr-local-model-upgraded'),
    );
    expect(hint, findsOneWidget);
    expect(tester.widget<Text>(hint).data, l.settingsAsrLocalModelUpgraded);
    expect(
      find.byKey(const ValueKey('settings-asr-local-download-recommended')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-local-model-selector')),
      findsNothing,
    );
    await _expandAdvanced(tester);
    expect(
      find.byKey(const ValueKey('settings-asr-local-context')),
      findsNothing,
    );

    await _openModelsDialog(tester);
    for (final model in TranscriptionModelCatalog.models) {
      expect(
        _inDialog(
          find.byKey(ValueKey('settings-asr-local-current-${model.id}')),
        ),
        findsNothing,
        reason: '${model.id} must not be marked current for an unknown id',
      );
      final select = _inDialog(
        find.byKey(ValueKey('settings-asr-local-select-${model.id}')),
      );
      expect(
        tester.widget<TextButton>(select).onPressed,
        isNotNull,
        reason: '${model.id} stays selectable so the user can recover',
      );
    }
    final defaultModel = TranscriptionModelCatalog.byId(
      TranscriptionModelCatalog.defaultModelId,
    )!;
    await _tap(
      tester,
      _inDialog(
        find.byKey(
          ValueKey('settings-asr-local-select-${defaultModel.id}'),
        ),
      ),
    );
    expect(controller.savedProfiles, hasLength(1));
    _expectLocalProfile(
      controller.savedProfiles.single,
      modelId: defaultModel.id,
      l: l,
    );
    expect(controller.activeProfileSets, <String?>[
      AsrLocalEngineOptions.profileId,
    ]);
    _expectSnack(
      tester,
      l.settingsAsrLocalModelSelected(defaultModel.displayName),
    );
    expect(hint, findsNothing);
    expect(
      _inDialog(
        find.byKey(ValueKey('settings-asr-local-current-${defaultModel.id}')),
      ),
      findsOneWidget,
    );
    expect(
      tester
          .widget<TextButton>(
            _inDialog(
              find.byKey(
                ValueKey('settings-asr-local-select-${defaultModel.id}'),
              ),
            ),
          )
          .onPressed,
      isNull,
    );
    await _closeModelsDialog(tester, viaDone: true);
    await _ensureAdvancedExpanded(tester);
    expect(
      find.byKey(const ValueKey('settings-asr-local-context')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('leaving the page unsubscribes store and engine listeners', (
    tester,
  ) async {
    final controller = _activeLocal(locale: AppLocale.zh);
    final store = _FakeModelStore();
    final engine = _FakeEngineService();
    await _pumpLocalEngine(
      tester,
      locale: AppLocale.zh,
      controller: controller,
      store: store,
      engine: engine,
    );
    expect(store.debugHasListeners, isTrue);
    expect(engine.debugHasListeners, isTrue);
    await _openModelsDialog(tester);
    expect(store.debugHasListeners, isTrue);
    await _closeModelsDialog(tester, viaDone: true);
    expect(store.debugHasListeners, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(store.debugHasListeners, isFalse);
    expect(engine.debugHasListeners, isFalse);
    store.setModelState(
      TranscriptionModelCatalog.defaultModelId,
      TranscriptionModelStatus.ready,
    );
    engine.emit(TranscriptionEngineState.ready);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'local panel and models dialog have no overflow at narrow widths and 2x',
    (tester) async {
      for (final size in const <Size>[Size(520, 2200), Size(320, 2200)]) {
        final controller = _activeLocal(locale: AppLocale.en);
        final store = _FakeModelStore();
        final defaultModel = TranscriptionModelCatalog.byId(
          TranscriptionModelCatalog.defaultModelId,
        )!;
        store.setModelState(
          defaultModel.id,
          TranscriptionModelStatus.ready,
          downloaded: defaultModel.bytes,
        );
        store.setModelState(
          'qwen3-asr-1.7b-8bit',
          TranscriptionModelStatus.failed,
          error: TranscriptionModelErrors.insufficientDiskSpace,
        );
        final whisper = TranscriptionModelCatalog.byId(
          'whisper-large-v3-turbo-asr-8bit',
        )!;
        store.setModelState(
          whisper.id,
          TranscriptionModelStatus.downloading,
          downloaded: 123456,
        );
        final engine = _FakeEngineService()
          ..emit(TranscriptionEngineState.ready);
        await _pumpLocalEngine(
          tester,
          locale: AppLocale.en,
          controller: controller,
          store: store,
          engine: engine,
          size: size,
          textScale: 2,
        );
        expect(tester.takeException(), isNull, reason: '$size');
        expect(_panelFinder(), findsOneWidget, reason: '$size');
        expect(
          find.byKey(const ValueKey('settings-asr-local-model-selector')),
          findsOneWidget,
          reason: '$size',
        );
        final panelRect = tester.getRect(_panelFinder());
        expect(panelRect.width, greaterThan(0), reason: '$size');
        expect(panelRect.height, greaterThan(0), reason: '$size');
        expect(panelRect.left, greaterThanOrEqualTo(0), reason: '$size');
        expect(
          panelRect.right,
          lessThanOrEqualTo(size.width + 0.5),
          reason: '$size',
        );
        final groupWidth = tester
            .getSize(find.byKey(const ValueKey('settings-asr-group')))
            .width;
        expect(
          panelRect.width,
          lessThanOrEqualTo(groupWidth + 0.5),
          reason: '$size',
        );

        await _expandAdvanced(tester);
        expect(tester.takeException(), isNull, reason: '$size advanced');
        await tester.ensureVisible(
          find.byKey(const ValueKey('settings-asr-local-save-settings')),
        );
        await tester.pump();
        expect(
          tester.takeException(),
          isNull,
          reason: '$size advanced scrolled',
        );

        await _openModelsDialog(tester);
        expect(tester.takeException(), isNull, reason: '$size dialog');
        expect(
          _inDialog(
            find.byKey(const ValueKey('settings-asr-local-privacy-note')),
          ),
          findsOneWidget,
        );
        for (final model in TranscriptionModelCatalog.models) {
          final card = _cardFinder(model.id);
          expect(card, findsOneWidget, reason: '${model.id} @ $size');
          final rect = tester.getRect(card);
          expect(
            rect.width,
            greaterThan(0),
            reason: '${model.id} @ $size',
          );
          expect(
            rect.height,
            greaterThan(0),
            reason: '${model.id} @ $size',
          );
          expect(
            rect.left,
            greaterThanOrEqualTo(0),
            reason: '${model.id} @ $size',
          );
          expect(
            rect.right,
            lessThanOrEqualTo(size.width + 0.5),
            reason: '${model.id} @ $size',
          );
        }
        await tester.ensureVisible(_cardFinder(whisper.id));
        await tester.pump();
        expect(
          tester.takeException(),
          isNull,
          reason: '$size dialog scrolled',
        );
        await _closeModelsDialog(tester, viaDone: true);
        expect(tester.takeException(), isNull, reason: '$size closed');
      }
    },
  );

  testWidgets(
    'local panel ready status does not overflow when selected model is still downloading',
    (tester) async {
      for (final size in const <Size>[Size(520, 2200), Size(320, 2200)]) {
        final controller = _activeLocal(locale: AppLocale.en);
        final store = _FakeModelStore();
        final defaultModel = TranscriptionModelCatalog.byId(
          TranscriptionModelCatalog.defaultModelId,
        )!;
        store.setModelState(
          defaultModel.id,
          TranscriptionModelStatus.downloading,
          downloaded: 0,
        );
        final whisper = TranscriptionModelCatalog.byId(
          'whisper-large-v3-turbo-asr-8bit',
        )!;
        store.setModelState(
          whisper.id,
          TranscriptionModelStatus.ready,
          downloaded: whisper.bytes,
        );
        final engine = _FakeEngineService()
          ..emit(TranscriptionEngineState.stopped);
        await _pumpLocalEngine(
          tester,
          locale: AppLocale.en,
          controller: controller,
          store: store,
          engine: engine,
          size: size,
          textScale: 2,
        );
        expect(tester.takeException(), isNull, reason: '$size');
        expect(
          find.byKey(const ValueKey('settings-asr-local-model-selector')),
          findsOneWidget,
          reason: '$size',
        );
        expect(
          find.byKey(const ValueKey('settings-asr-local-ready-status')),
          findsOneWidget,
          reason: '$size',
        );
        final status = tester.widget<Text>(
          find.byKey(const ValueKey('settings-asr-local-ready-status')),
        );
        expect(status.overflow, TextOverflow.ellipsis, reason: '$size');
        expect(status.maxLines, 1, reason: '$size');
      }
    },
  );

  testWidgets(
    'real store uses the custom local mirror and surfaces a mismatch offline',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('en'));
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previousOverrides);

      final tempDir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('anker_local_engine_mirror_'),
      );
      expect(tempDir, isNotNull);
      final server = await tester.runAsync(
        () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      );
      expect(server, isNotNull);
      final requests = <String>[];
      server!.listen((request) {
        requests.add(request.uri.path);
        request.response.persistentConnection = false;
        request.response.statusCode = HttpStatus.ok;
        request.response.headers.contentLength = 4;
        request.response.add(const <int>[0x01, 0x02, 0x03, 0x04]);
        request.response.close();
      });
      addTearDown(() async {
        await server.close(force: true);
      });
      addTearDown(() async {
        try {
          if (await tempDir!.exists()) await tempDir.delete(recursive: true);
        } catch (_) {}
      });

      final store = TranscriptionModelStore(
        platform: _FakeTransferPlatform(),
        rootOverride: tempDir,
      );
      final controller = _activeLocal(locale: AppLocale.en);
      final engine = _FakeEngineService();
      await _pumpLocalEngine(
        tester,
        locale: AppLocale.en,
        controller: controller,
        store: store,
        engine: engine,
      );
      final model = TranscriptionModelCatalog.models.first;
      final id = model.id;
      final mirrorUrl = 'http://127.0.0.1:${server.port}/mirror';
      final allowedPaths = <String>{
        for (final file in model.files.take(3)) '/mirror/${file.path}',
      };
      await _expandAdvanced(tester);
      await _enter(
        tester,
        const ValueKey('settings-asr-local-mirror-url'),
        mirrorUrl,
      );
      await _openModelsDialog(tester);
      await _tap(
        tester,
        _inDialog(find.byKey(ValueKey('settings-asr-local-download-$id'))),
      );
      for (var i = 0; i < 300; i++) {
        if (store.stateFor(id).status == TranscriptionModelStatus.failed) {
          break;
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 10));
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(requests, isNotEmpty);
      expect(requests.length, lessThanOrEqualTo(3));
      expect(requests.toSet().length, requests.length);
      expect(
        requests.every(allowedPaths.contains),
        isTrue,
        reason:
            'mirror root URL must be joined with each relative file path: '
            '$requests',
      );
      final state = store.stateFor(id);
      expect(state.status, TranscriptionModelStatus.failed);
      expect(state.error, TranscriptionModelErrors.contentLengthMismatch);
      expect(
        tester
            .widget<Text>(
              _inDialog(find.byKey(ValueKey('settings-asr-local-status-$id'))),
            )
            .data,
        l.settingsAsrLocalStatusFailed,
      );
      expect(
        tester
            .widget<Text>(
              _inDialog(find.byKey(ValueKey('settings-asr-local-error-$id'))),
            )
            .data,
        l.settingsAsrLocalErrorContentLength,
      );
      await _closeModelsDialog(tester, viaDone: true);
      expect(
        tester
            .widget<Text>(
              _inPanel(find.byKey(ValueKey('settings-asr-local-error-$id'))),
            )
            .data,
        l.settingsAsrLocalErrorContentLength,
      );
      expect(
        find.byKey(const ValueKey('settings-asr-local-download-recommended')),
        findsOneWidget,
      );
      final dir = Directory('${tempDir!.path}${Platform.pathSeparator}$id');
      final entries = await tester.runAsync(
        () async =>
            dir.existsSync() ? dir.listSync() : const <FileSystemEntity>[],
      );
      expect(entries, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  test('catalog lists exactly the three MLX models with Qwen3-ASR default', () {
    expect(TranscriptionModelCatalog.catalogVersion, '2');
    expect(TranscriptionModelCatalog.defaultModelId, 'qwen3-asr-0.6b-8bit');
    expect(
      TranscriptionModelCatalog.models.map((model) => model.id).toList(),
      const <String>[
        'qwen3-asr-0.6b-8bit',
        'qwen3-asr-1.7b-8bit',
        'whisper-large-v3-turbo-asr-8bit',
      ],
    );
    for (final removedId in const <String>[
      'cohere-transcribe-2.0-nano-8bit',
      'glm-asr-nano-2512-4bit',
      'qwen3-asr-0.6b-q4km',
      'missing',
      '',
    ]) {
      expect(
        TranscriptionModelCatalog.byId(removedId),
        isNull,
        reason: removedId,
      );
    }
    expect(
      TranscriptionModelCatalog.models.map((model) => model.family).toSet(),
      <String>{'qwen3_asr', 'whisper'},
    );
    final defaultModel = TranscriptionModelCatalog.byId(
      TranscriptionModelCatalog.defaultModelId,
    )!;
    expect(defaultModel.recommended, isTrue);
    expect(defaultModel.displayName, 'Qwen3-ASR-0.6B');
    expect(
      TranscriptionModelCatalog.models
          .where((model) => model.recommended)
          .map((model) => model.id)
          .toList(),
      <String>[TranscriptionModelCatalog.defaultModelId],
    );
    expect(
      TranscriptionModelCatalog.models.map((model) => model.id).toSet(),
      _expectedCatalog.keys.toSet(),
    );

    final sha256 = RegExp(r'^[0-9a-f]{64}$');
    final revision = RegExp(r'^[0-9a-f]{40}$');
    for (final model in TranscriptionModelCatalog.models) {
      final entry = _expectedCatalog[model.id]!;
      expect(model.displayName, entry.displayName, reason: model.id);
      expect(model.displayName.trim(), isNotEmpty, reason: model.id);
      expect(model.family, entry.family, reason: model.id);
      expect(model.quant, entry.quant, reason: model.id);
      expect(model.license, entry.license, reason: model.id);
      expect(model.supportsContext, entry.supportsContext, reason: model.id);
      expect(model.isoLanguageCodes, entry.isoLanguageCodes, reason: model.id);
      expect(
        model.needsPunctuationFix,
        entry.needsPunctuationFix,
        reason: model.id,
      );
      expect(model.minRamMb, entry.minRamMb, reason: model.id);
      expect(model.minRamMb, greaterThan(0), reason: model.id);
      expect(model.tier, entry.tier, reason: model.id);
      expect(model.tier.trim(), isNotEmpty, reason: model.id);
      expect(model.recommended, entry.recommended, reason: model.id);
      expect(model.languages, entry.languages, reason: model.id);
      expect(model.languages, isNotEmpty, reason: model.id);
      expect(model.repo, entry.repo, reason: model.id);
      expect(model.repo, startsWith('mlx-community/'), reason: model.id);
      expect(model.revision, entry.revision, reason: model.id);
      expect(revision.hasMatch(model.revision), isTrue, reason: model.id);
      expect(model.files, isNotEmpty, reason: model.id);
      expect(
        model.fileCount,
        entry.files.length,
        reason: model.id,
      );
      expect(model.bytes, entry.totalBytes, reason: model.id);
      expect(
        model.files
            .map((file) => (file.path, file.bytes, file.sha256))
            .toList(),
        entry.files,
        reason: model.id,
      );
      expect(
        model.files.map((file) => file.path).toSet().length,
        model.files.length,
        reason: '${model.id}: unique relative paths',
      );
      var total = 0;
      for (final file in model.files) {
        expect(file.path.trim(), isNotEmpty, reason: model.id);
        expect(file.path.contains('..'), isFalse, reason: model.id);
        expect(file.path.startsWith('/'), isFalse, reason: model.id);
        expect(file.bytes, greaterThan(0), reason: '${model.id}/${file.path}');
        expect(
          sha256.hasMatch(file.sha256),
          isTrue,
          reason: '${model.id}/${file.path}',
        );
        expect(file.required, isTrue, reason: '${model.id}/${file.path}');
        total += file.bytes;
      }
      expect(model.bytes, total, reason: model.id);
      final source = model.sources.single;
      expect(source.kind, TranscriptionModelSourceKind.huggingFace);
      expect(source.repo, model.repo);
      expect(source.revision, model.revision);
      expect(model.sourceUrls.length, model.files.length);
      expect(
        model.sourceUrls,
        <String>[
          for (final file in model.files)
            'https://huggingface.co/${model.repo}/resolve/${model.revision}/${file.path}',
        ],
        reason: model.id,
      );
      expect(TranscriptionModelCatalog.byId(model.id), same(model));
    }
  });

  test('catalog language capabilities match qwen3 and whisper families', () {
    for (final (id, tier, minRamMb) in const <(String, String, int)>[
      ('qwen3-asr-0.6b-8bit', 'default', 2048),
      ('qwen3-asr-1.7b-8bit', 'flagship', 4096),
    ]) {
      final model = TranscriptionModelCatalog.byId(id)!;
      expect(model.family, 'qwen3_asr');
      expect(model.quant, '8bit');
      expect(model.license, 'Apache-2.0');
      expect(model.tier, tier);
      expect(model.minRamMb, minRamMb);
      expect(model.languages, const <String>[
        '30 languages',
        '22 Chinese dialects',
      ]);
      expect(model.isoLanguageCodes, isFalse);
      expect(model.needsPunctuationFix, isFalse);
      expect(model.supportsContext, isTrue);
      expect(model.files, hasLength(9));
    }

    final whisper = TranscriptionModelCatalog.byId(
      'whisper-large-v3-turbo-asr-8bit',
    )!;
    expect(whisper.family, 'whisper');
    expect(whisper.quant, '8bit');
    expect(whisper.license, 'MIT');
    expect(whisper.tier, 'multilingual');
    expect(whisper.minRamMb, 2048);
    expect(whisper.languages, const <String>['99 languages']);
    expect(whisper.isoLanguageCodes, isFalse);
    expect(whisper.needsPunctuationFix, isTrue);
    expect(whisper.supportsContext, isFalse);
    expect(whisper.files, hasLength(12));

    expect(
      TranscriptionModelCatalog.models
          .where((model) => model.supportsContext)
          .map((model) => model.id)
          .toList(),
      const <String>['qwen3-asr-0.6b-8bit', 'qwen3-asr-1.7b-8bit'],
    );
    expect(
      TranscriptionModelCatalog.models.any(
        (model) =>
            model.family == 'cohere_asr_v2' ||
            model.family == 'glmasr' ||
            model.id.contains('cohere') ||
            model.id.contains('glm'),
      ),
      isFalse,
    );
  });

  test(
    'AsrLocalEngineProfile gates context on supportsContext and tracks language',
    () {
      AsrProfile local({
        required String modelId,
        String language = '',
        Map<String, Object?> options = const <String, Object?>{},
      }) => AsrProfile(
        id: AsrLocalEngineOptions.profileId,
        label: 'Local',
        provider: AsrProviderIds.inference,
        language: language,
        mode: AsrMode.batch,
        options: <String, Object?>{
          AsrLocalEngineOptions.optionEngine:
              AsrLocalEngineOptions.enginePcm2text,
          AsrLocalEngineOptions.optionModelId: modelId,
          ...options,
        },
      );

      final qwen = local(
        modelId: 'qwen3-asr-0.6b-8bit',
        language: 'zh',
        options: const <String, Object?>{
          AsrLocalEngineOptions.optionContext: '  Apple, Vision Pro  ',
        },
      );
      expect(AsrLocalEngineProfile.supportsContext(qwen), isTrue);
      expect(AsrLocalEngineProfile.contextOf(qwen), 'Apple, Vision Pro');

      final whisper = local(
        modelId: 'whisper-large-v3-turbo-asr-8bit',
        options: const <String, Object?>{
          AsrLocalEngineOptions.optionContext: 'ignored terms',
        },
      );
      expect(AsrLocalEngineProfile.supportsContext(whisper), isFalse);
      expect(AsrLocalEngineProfile.contextOf(whisper), isEmpty);

      final unknown = local(modelId: 'not-a-catalog-model');
      expect(AsrLocalEngineProfile.supportsContext(unknown), isFalse);
      expect(AsrLocalEngineProfile.contextOf(unknown), isEmpty);

      final qwenNoContext = local(modelId: 'qwen3-asr-0.6b-8bit');
      expect(AsrLocalEngineProfile.contextOf(qwenNoContext), isEmpty);
      expect(AsrLocalEngineProfile.sameLaunchParams(qwen, qwen), isTrue);
      expect(
        AsrLocalEngineProfile.sameLaunchParams(
          qwenNoContext,
          qwenNoContext.copyWith(language: 'en'),
        ),
        isFalse,
        reason: 'changing language restarts the helper',
      );
      expect(
        AsrLocalEngineProfile.sameLaunchParams(
          qwen,
          qwen.copyWith(
            options: <String, Object?>{
              ...qwen.options,
              AsrLocalEngineOptions.optionContext: 'different',
            },
          ),
        ),
        isTrue,
        reason: 'context is request-scoped and does not restart the helper',
      );
      expect(
        AsrLocalEngineProfile.sameLaunchParams(
          whisper,
          local(
            modelId: 'whisper-large-v3-turbo-asr-8bit',
            options: const <String, Object?>{
              AsrLocalEngineOptions.optionContext: 'different',
            },
          ),
        ),
        isTrue,
        reason: 'models without context ignore the context option',
      );
    },
  );
}
