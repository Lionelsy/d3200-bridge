// Transcription Hub mode panels, auto-transcribe availability, modal profile
// editor validation/spinners and compatibility banners.
//
// The screen reads `AsrService.instance.health` directly, so tests seed the
// isolated per-test AppPaths root with the schema-2 profile document and call
// `loadProfiles()` before pumping. Controllers, model store and engine service
// are deterministic fakes: no network, no real process, no Keychain.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/model_transfer.dart';
import 'package:anker_recorder/platform/transcription_engine_service.dart';
import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:anker_recorder/platform/transcription_model_store.dart';
import 'package:anker_recorder/state/hotword_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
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

  void setReady(String modelId, {bool ready = true}) {
    final model = TranscriptionModelCatalog.byId(modelId);
    _states[modelId] = TranscriptionModelState(
      modelId: modelId,
      status: ready
          ? TranscriptionModelStatus.ready
          : TranscriptionModelStatus.notDownloaded,
      totalBytes: model?.bytes ?? 0,
    );
    notifyListeners();
  }

  void setModelState(TranscriptionModelState state) {
    _states[state.modelId] = state;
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
  bool isReady(String modelId) => stateFor(modelId).isReady;

  @override
  Future<Directory?> readyDirectory(TranscriptionModel model) async => null;

  final List<
    ({
      String modelId,
      String? mirrorUrl,
      TranscriptionModelDownloadSource downloadSource,
      bool preferModelScope,
    })
  >
  recordedDownloads =
      <
        ({
          String modelId,
          String? mirrorUrl,
          TranscriptionModelDownloadSource downloadSource,
          bool preferModelScope,
        })
      >[];

  @override
  Future<void> download(
    TranscriptionModel model, {
    String? mirrorUrl,
    TranscriptionModelDownloadSource downloadSource =
        TranscriptionModelDownloadSource.auto,
    bool preferModelScope = false,
  }) async {
    recordedDownloads.add((
      modelId: model.id,
      mirrorUrl: mirrorUrl,
      downloadSource: downloadSource,
      preferModelScope: preferModelScope,
    ));
  }

  @override
  Future<void> cancel(String modelId) async {}

  @override
  Future<void> deleteModel(String modelId) async {
    setReady(modelId, ready: false);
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

  @override
  Future<void> releaseNow() async {
    releaseCalls++;
    _health.value = const TranscriptionEngineHealth(
      state: TranscriptionEngineState.stopped,
    );
  }
}

class _ScreenController extends SettingsControlsController {
  @override
  AppLocale get appLocale => AppLocale.en;

  final List<bool> toggleValues = <bool>[];
  Completer<void>? saveGate;
  Completer<AsrTranscriptionTestResult>? testGate;
  VoidCallback? onProbe;
  bool clearFailedOnTestSuccess = false;
  int saveCalls = 0;
  int testCalls = 0;

  @override
  Future<void> probeAsrEnvironment() async {
    onProbe?.call();
    await super.probeAsrEnvironment();
  }

  @override
  Future<void> setAsrEnabled(bool value) async {
    toggleValues.add(value);
    asrEnabled = value;
    notifyListeners();
  }

  @override
  Future<AsrProfileSaveResult> saveAsrProfile({
    required AsrProfile profile,
    AsrSecretBundle? secretFields,
    bool clearSecret = false,
  }) async {
    saveCalls++;
    final gate = saveGate;
    if (gate != null) await gate.future;
    return super.saveAsrProfile(
      profile: profile,
      secretFields: secretFields,
      clearSecret: clearSecret,
    );
  }

  @override
  Future<AsrProfileSaveResult> saveAsrProfileAndActivate({
    required AsrProfile profile,
    AsrSecretBundle? secretFields,
    bool clearSecret = false,
  }) async {
    saveCalls++;
    final gate = saveGate;
    if (gate != null) await gate.future;
    return super.saveAsrProfileAndActivate(
      profile: profile,
      secretFields: secretFields,
      clearSecret: clearSecret,
    );
  }

  @override
  Future<AsrTranscriptionTestResult> testAsrProfile(
    AsrProfile profile, {
    AsrSecretBundle? secretFields,
    bool savedProfile = true,
  }) async {
    testCalls++;
    final gate = testGate;
    final result = gate != null
        ? await gate.future
        : await super.testAsrProfile(
            profile,
            secretFields: secretFields,
            savedProfile: savedProfile,
          );
    if (clearFailedOnTestSuccess &&
        result.kind == AsrTranscriptionTestKind.success) {
      AsrService.instance.clearFailedHealthForProfile(profile.id);
    }
    return result;
  }
}

AsrProfile _cloudProfile({
  String id = 'p_groq001',
  String provider = AsrProviderIds.openAi,
  String baseUrl = 'https://api.groq.com/openai',
  String model = 'whisper-large-v3-turbo',
  Map<String, Object?> options = const <String, Object?>{
    'fieldProfile': 'openai',
  },
  String? secretRef = 'memory:p_groq001',
}) => AsrProfile(
  id: id,
  label: 'Groq',
  provider: provider,
  baseUrl: baseUrl,
  model: model,
  mode: AsrMode.batch,
  options: options,
  secretRef: secretRef,
);

AsrProfile _localProfile({
  String? modelId,
  String? offlineModelId,
  String? downloadSource,
  String? mirrorUrl,
}) {
  final options = <String, Object?>{
    AsrLocalEngineOptions.optionEngine: AsrLocalEngineOptions.enginePcm2text,
  };
  if (modelId != null) {
    options[AsrLocalEngineOptions.optionModelId] = modelId;
  }
  if (offlineModelId != null) {
    options[AsrLocalEngineOptions.optionOfflineModelId] = offlineModelId;
  }
  if (downloadSource != null) {
    options[AsrLocalEngineOptions.optionDownloadSource] = downloadSource;
  }
  if (mirrorUrl != null) {
    options[AsrLocalEngineOptions.optionMirrorUrl] = mirrorUrl;
  }
  return AsrProfile(
    id: AsrLocalEngineOptions.profileId,
    label: 'Built-in local engine',
    provider: AsrProviderIds.inference,
    mode: AsrMode.batch,
    options: options,
  );
}

_ScreenController _controllerWith(
  AsrProfilesDocument document, {
  bool asrEnabled = false,
  AsrProfileCredentialStatus credential = AsrProfileCredentialStatus.complete,
}) {
  final c = _ScreenController();
  c.asrEnabled = asrEnabled;
  c.profilesDocument = document;
  for (final profile in document.profiles) {
    c.profileCredentials[profile.id] = credential;
  }
  return c;
}

Future<void> _seedService(AsrProfilesDocument document) async {
  final file = await AppPaths.documentsFile('asr_profiles.json');
  await file.parent.create(recursive: true);
  await file.writeAsString(jsonEncode(document.toJson()), flush: true);
  await AsrService.instance.stop();
  await AsrService.instance.loadProfiles();
}

Future<void> _settleHub(WidgetTester tester) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (find.byKey(const ValueKey('settings-asr-hub')).evaluate().isEmpty) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ASR hub');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump(const Duration(milliseconds: 5));
  }
  await tester.pump();
}

Future<_ScreenController> _pumpScreen(
  WidgetTester tester, {
  _ScreenController? controller,
  AppLocale locale = AppLocale.zh,
  Size size = const Size(720, 3600),
  double textScale = 1,
  bool disableAnimations = false,
  bool dark = false,
  _FakeModelStore? modelStore,
  _FakeEngineService? engineService,
}) async {
  installSettingsSurfaceIsolation();
  addTearDown(clearSettingsSurfaceIsolation);
  final c = controller ?? _controllerWith(AsrProfilesDocument.empty);
  addTearDown(c.dispose);
  final store = modelStore ?? _FakeModelStore();
  final engine = engineService ?? _FakeEngineService();
  final resolved = AppLocaleResolver.resolve(
    locale,
    AppLocaleResolver.systemLocales,
  );
  AppL10n.apply(resolved);
  addTearDown(() => AppL10n.apply(const Locale('zh')));
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: c,
      child: MaterialApp(
        theme: dark ? AppTheme.dark : AppTheme.light,
        locale: resolved,
        supportedLocales: AppL10n.supportedLocales,
        localizationsDelegates: AppL10n.delegates,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
            disableAnimations: disableAnimations,
          ),
          child: child!,
        ),
        home: SettingsScreen(
          key: UniqueKey(),
          initialCategory: SettingsCategory.speech,
          transcriptionModelStore: store,
          transcriptionEngineService: engine,
        ),
      ),
    ),
  );
  await _settleHub(tester);
  return c;
}

Finder _textField(Key key) =>
    find.descendant(of: find.byKey(key), matching: find.byType(TextField));

Future<void> _enterField(WidgetTester tester, Key key, String text) async {
  final field = _textField(key);
  await tester.ensureVisible(field);
  await tester.pump();
  await tester.enterText(field, text);
  await tester.pump();
}

Future<void> _tapKey(WidgetTester tester, String key) async {
  final finder = find.byKey(ValueKey(key));
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _openEditor(WidgetTester tester, [String id = 'p_groq001']) async {
  final edit = find.byKey(ValueKey('settings-asr-profile-edit-$id'));
  expect(edit, findsOneWidget, reason: 'profile edit action for $id');
  await tester.ensureVisible(edit);
  await tester.pump();
  await tester.tap(edit);
  await tester.pumpAndSettle();
  expect(
    find.byKey(const ValueKey('settings-asr-profile-dialog')),
    findsOneWidget,
  );
}

Future<void> _expandEditorAdvanced(WidgetTester tester) async {
  await _tapKey(tester, 'settings-asr-advanced-toggle');
}

String _snackText(WidgetTester tester) => tester
    .widgetList<Text>(
      find.descendant(of: find.byType(SnackBar), matching: find.byType(Text)),
    )
    .map((text) => text.data ?? text.textSpan?.toPlainText() ?? '')
    .join(' ');

Future<void> _waitSnack(WidgetTester tester, String expected) async {
  for (var i = 0; i < 40; i++) {
    if (_snackText(tester).contains(expected)) return;
    await tester.pump(const Duration(milliseconds: 50));
  }
  fail('snack "$expected" not shown; saw "${_snackText(tester)}"');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_asr_settings_screen_');
    // Initialize HotwordStore's lazy static save chain in the root zone so
    // widget tests running in FakeAsync never poison subsequent root-zone loads.
    await HotwordStore.load();
  });

  tearDownAll(() async {
    await AsrService.instance.stop();
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    for (final name in <String>[
      'asr_profiles.json',
      'asr_profiles.json.tmp',
      'asr_profiles.json.corrupt',
      'asr_secret_save.json',
      'asr_secret_save.json.tmp',
    ]) {
      final file = File('${_root.root.path}/${AppPaths.appDirName}/$name');
      if (await file.exists()) await file.delete();
    }
    await AsrService.instance.loadProfiles();
  });

  testWidgets('off mode hides the auto switch and turning off clears active profile and asrEnabled', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    final doc = AsrProfilesDocument(
      activeProfileId: 'p_groq001',
      profiles: <AsrProfile>[_cloudProfile()],
    );
    final c = _controllerWith(doc, asrEnabled: true);
    await tester.runAsync(() => _seedService(doc));
    await _pumpScreen(tester, controller: c);

    expect(
      find.byKey(const ValueKey('settings-asr-auto-switch')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<Switch>(
            find.descendant(
              of: find.byKey(const ValueKey('settings-asr-auto-switch')),
              matching: find.byType(Switch),
            ),
          )
          .value,
      isTrue,
    );
    await tester.tap(find.text(l.settingsAsrModeOff));
    await tester.pumpAndSettle();
    expect(c.activeAsrProfileId, isNull);
    expect(c.asrEnabled, isFalse, reason: 'off must clear auto-transcribe');
    expect(c.activeProfileSets, contains(null));
    expect(
      find.byKey(const ValueKey('settings-asr-off-note')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-auto-switch')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-cloud-panel')),
      findsNothing,
    );
    expect(c.toggleValues, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('local mode creates the fixed local profile and opens the compact panel and model manager', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    final c = _controllerWith(AsrProfilesDocument.empty);
    final store = _FakeModelStore();
    await _pumpScreen(tester, controller: c, modelStore: store);

    await tester.tap(find.text(l.settingsAsrModeLocal));
    await tester.pumpAndSettle();
    expect(c.activeAsrProfileId, AsrLocalEngineOptions.profileId);
    final saved = c.savedProfiles.last;
    expect(saved.id, AsrLocalEngineOptions.profileId);
    expect(saved.provider, AsrProviderIds.inference);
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
      find.byKey(const ValueKey('settings-asr-local-download-recommended')),
      findsOneWidget,
    );
    expect(
      find.text(l.settingsAsrManageModels(0, 3)),
      findsOneWidget,
    );
    final release = find.byKey(const ValueKey('settings-asr-local-release'));
    expect(tester.widget<ButtonStyleButton>(release).onPressed, isNull);
    expect(
      find.byKey(const ValueKey('settings-asr-auto-switch')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<Switch>(
            find.descendant(
              of: find.byKey(const ValueKey('settings-asr-auto-switch')),
              matching: find.byType(Switch),
            ),
          )
          .onChanged,
      isNull,
      reason: 'auto-transcribe is disabled while no model is ready',
    );

    await _tapKey(tester, 'settings-asr-manage-models');
    expect(
      find.byKey(const ValueKey('settings-asr-local-models-dialog')),
      findsOneWidget,
    );
    for (final model in TranscriptionModelCatalog.models) {
      expect(
        find.byKey(ValueKey('settings-asr-local-model-${model.id}')),
        findsOneWidget,
        reason: model.id,
      );
    }
    expect(TranscriptionModelCatalog.models, hasLength(3));
    await _tapKey(tester, 'settings-asr-local-models-done');
    expect(
      find.byKey(const ValueKey('settings-asr-local-models-dialog')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('auto switch exposes a clear disabled reason for missing credentials', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    final doc = AsrProfilesDocument(
      activeProfileId: 'p_groq001',
      profiles: <AsrProfile>[_cloudProfile()],
    );
    final c = _controllerWith(
      doc,
      credential: AsrProfileCredentialStatus.missing,
    );
    await tester.runAsync(() => _seedService(doc));
    await _pumpScreen(tester, controller: c);

    final sw = tester.widget<Switch>(
      find.descendant(
        of: find.byKey(const ValueKey('settings-asr-auto-switch')),
        matching: find.byType(Switch),
      ),
    );
    expect(sw.onChanged, isNull);
    expect(sw.value, isFalse);
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('settings-asr-auto-reason')))
          .data,
      l.settingsAsrAutoCredentialMissing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('already enabled auto switch can always be turned off and a ready switch turns on', (
    tester,
  ) async {
    final doc = AsrProfilesDocument(
      activeProfileId: 'p_groq001',
      profiles: <AsrProfile>[_cloudProfile()],
    );
    await tester.runAsync(() => _seedService(doc));

    final missing = _controllerWith(
      doc,
      asrEnabled: true,
      credential: AsrProfileCredentialStatus.missing,
    );
    await _pumpScreen(tester, controller: missing);
    final onSwitch = find.descendant(
      of: find.byKey(const ValueKey('settings-asr-auto-switch')),
      matching: find.byType(Switch),
    );
    expect(tester.widget<Switch>(onSwitch).onChanged, isNotNull);
    await tester.tap(onSwitch);
    await tester.pump();
    expect(missing.toggleValues, <bool>[false]);
    expect(missing.asrEnabled, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();

    final ready = _controllerWith(
      doc,
      credential: AsrProfileCredentialStatus.complete,
    );
    await _pumpScreen(tester, controller: ready);
    final offSwitch = find.descendant(
      of: find.byKey(const ValueKey('settings-asr-auto-switch')),
      matching: find.byType(Switch),
    );
    expect(tester.widget<Switch>(offSwitch).onChanged, isNotNull);
    expect(tester.widget<Switch>(offSwitch).value, isFalse);
    await tester.tap(offSwitch);
    await tester.pump();
    expect(ready.toggleValues, <bool>[true]);
    expect(ready.asrEnabled, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unsupported legacy provider profile is visible, badged and cannot enable auto switch', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    final legacy = _cloudProfile(
      provider: 'deepgramNova',
      baseUrl: 'https://api.deepgram.com',
      model: 'nova-3',
      options: const <String, Object?>{},
      secretRef: 'memory:p_groq001',
    );
    final doc = AsrProfilesDocument(
      activeProfileId: legacy.id,
      profiles: <AsrProfile>[legacy],
    );
    final c = _controllerWith(doc);
    await tester.runAsync(() => _seedService(doc));
    await _pumpScreen(tester, controller: c);

    expect(
      tester
          .widget<Text>(
            find.byKey(
              const ValueKey('settings-asr-profile-status-p_groq001'),
            ),
          )
          .data,
      l.settingsAsrUnsupportedProfile,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-profile-test-p_groq001')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-profile-edit-p_groq001')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-profile-delete-p_groq001')),
      findsOneWidget,
    );
    final sw = tester.widget<Switch>(
      find.descendant(
        of: find.byKey(const ValueKey('settings-asr-auto-switch')),
        matching: find.byType(Switch),
      ),
    );
    expect(sw.onChanged, isNull);
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('settings-asr-auto-reason')))
          .data,
      l.settingsAsrUnsupportedProfile,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('local auto switch requires a ready supported model and warns on removed model', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    final doc = AsrProfilesDocument(
      activeProfileId: AsrLocalEngineOptions.profileId,
      profiles: <AsrProfile>[_localProfile()],
    );
    await tester.runAsync(() => _seedService(doc));
    final store = _FakeModelStore();
    final c = _controllerWith(doc);
    await _pumpScreen(tester, controller: c, modelStore: store);

    Switch autoSwitch() => tester.widget<Switch>(
      find.descendant(
        of: find.byKey(const ValueKey('settings-asr-auto-switch')),
        matching: find.byType(Switch),
      ),
    );
    expect(autoSwitch().onChanged, isNull);
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('settings-asr-auto-reason')))
          .data,
      l.settingsAsrAutoNoLocalModel,
    );
    store.setReady(TranscriptionModelCatalog.defaultModelId);
    await tester.pump();
    expect(autoSwitch().onChanged, isNotNull);
    expect(
      find.byKey(const ValueKey('settings-asr-auto-reason')),
      findsNothing,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();

    final legacyDoc = AsrProfilesDocument(
      activeProfileId: AsrLocalEngineOptions.profileId,
      profiles: <AsrProfile>[
        _localProfile(modelId: 'cohere-transcribe-2.0-nano-8bit'),
      ],
    );
    await tester.runAsync(() => _seedService(legacyDoc));
    final legacy = _controllerWith(legacyDoc);
    final readyStore = _FakeModelStore()
      ..setReady(TranscriptionModelCatalog.defaultModelId);
    await _pumpScreen(
      tester,
      controller: legacy,
      modelStore: readyStore,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-local-model-upgraded')),
      findsOneWidget,
    );
    expect(autoSwitch().onChanged, isNull);
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('settings-asr-auto-reason')))
          .data,
      l.settingsAsrLocalModelUpgraded,
    );
    await _tapKey(tester, 'settings-asr-local-switch-default');
    expect(legacy.savedProfiles, isNotEmpty);
    expect(
      legacy.savedProfiles.last.options[AsrLocalEngineOptions.optionModelId],
      TranscriptionModelCatalog.defaultModelId,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-local-model-upgraded')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('corrupt and unsupported profile documents show banners without crashing', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    final corrupt = _controllerWith(
      AsrProfilesDocument(corrupt: true),
    );
    await _pumpScreen(tester, controller: corrupt);
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey('settings-asr-profiles-corrupt')),
          )
          .data,
      l.settingsAsrProfileCorrupt,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-off-note')),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();

    final unsupported = _controllerWith(
      AsrProfilesDocument(schema: 3, unsupportedSchema: true),
    );
    await _pumpScreen(tester, controller: unsupported);
    expect(
      tester
          .widget<Text>(
            find.byKey(const ValueKey('settings-asr-profiles-unsupported')),
          )
          .data,
      l.settingsAsrProfileUnsupportedSchema,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('profile editor validates chunk and timeout before saving and persists legal bounds', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    final doc = AsrProfilesDocument(
      activeProfileId: 'p_groq001',
      profiles: <AsrProfile>[_cloudProfile()],
    );
    final c = _controllerWith(doc);
    await _pumpScreen(tester, controller: c);
    await _openEditor(tester, 'p_groq001');
    await _expandEditorAdvanced(tester);

    await _enterField(tester, const ValueKey('settings-asr-chunk-seconds'), '999');
    await _tapKey(tester, 'settings-asr-save');
    expect(c.saveCalls, 0);
    expect(
      tester
          .widget<TextField>(
            _textField(const ValueKey('settings-asr-chunk-seconds')),
          )
          .decoration
          ?.errorText,
      contains('批量分块'),
    );
    await _waitSnack(tester, l.asrSettingsUnsavedSnack(''));

    await _enterField(tester, const ValueKey('settings-asr-chunk-seconds'), '6');
    await _enterField(tester, const ValueKey('settings-asr-timeout-ms'), '999');
    await _tapKey(tester, 'settings-asr-save');
    expect(c.saveCalls, 0);
    expect(
      tester
          .widget<TextField>(
            _textField(const ValueKey('settings-asr-timeout-ms')),
          )
          .decoration
          ?.errorText,
      isNotNull,
    );

    await _enterField(tester, const ValueKey('settings-asr-chunk-seconds'), '1');
    await _enterField(
      tester,
      const ValueKey('settings-asr-timeout-ms'),
      '120000',
    );
    await _tapKey(tester, 'settings-asr-save');
    expect(c.saveCalls, 1);
    expect(c.savedProfiles, hasLength(1));
    expect(c.savedProfiles.single.chunkSeconds, 1);
    expect(c.savedProfiles.single.timeoutMs, 120000);
    expect(
      find.byKey(const ValueKey('settings-asr-profile-dialog')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('profile editor API key visibility, clear-saved-key cancellation and input revoke', (
    tester,
  ) async {
    final doc = AsrProfilesDocument(
      activeProfileId: 'p_groq001',
      profiles: <AsrProfile>[_cloudProfile()],
    );
    final c = _controllerWith(doc);
    await _pumpScreen(tester, controller: c);
    await _openEditor(tester, 'p_groq001');

    final keyField = _textField(const ValueKey('settings-asr-api-key'));
    expect(tester.widget<TextField>(keyField).obscureText, isTrue);
    await _enterField(tester, const ValueKey('settings-asr-api-key'), 'abc');
    expect(tester.widget<TextField>(keyField).controller!.text, 'abc');
    await tester.tap(
      find.byKey(const ValueKey('settings-asr-api-key-visibility')),
    );
    await tester.pump();
    expect(tester.widget<TextField>(keyField).obscureText, isFalse);
    expect(tester.widget<TextField>(keyField).controller!.text, 'abc');
    await _enterField(tester, const ValueKey('settings-asr-api-key'), '');
    await tester.pump();

    expect(find.byKey(const ValueKey('settings-asr-clear-key')), findsOneWidget);
    await _tapKey(tester, 'settings-asr-clear-key');
    expect(
      find.byKey(const ValueKey('settings-asr-clear-key-pending')),
      findsOneWidget,
    );
    await _tapKey(tester, 'settings-asr-clear-key-cancel');
    expect(find.byKey(const ValueKey('settings-asr-clear-key')), findsOneWidget);

    await _tapKey(tester, 'settings-asr-clear-key');
    await _enterField(tester, const ValueKey('settings-asr-api-key'), 'sk-new');
    await tester.pump();
    expect(
      find.byKey(const ValueKey('settings-asr-clear-key-pending')),
      findsNothing,
    );
    await _tapKey(tester, 'settings-asr-save');
    expect(c.savedProfiles, hasLength(1));
    expect(c.savedProfiles.single.secretRef, 'memory:p_groq001');
    expect(tester.takeException(), isNull);
  });

  testWidgets('clearing the stored secret saves clearSecret and removes the secret reference', (
    tester,
  ) async {
    final doc = AsrProfilesDocument(
      activeProfileId: 'p_groq001',
      profiles: <AsrProfile>[_cloudProfile()],
    );
    final c = _controllerWith(doc);
    await _pumpScreen(tester, controller: c);
    await _openEditor(tester, 'p_groq001');
    await _tapKey(tester, 'settings-asr-clear-key');
    await _tapKey(tester, 'settings-asr-save');
    expect(c.savedProfiles, hasLength(1));
    expect(c.savedProfiles.single.secretRef, isNull);
    expect(
      c.profileCredentials['p_groq001'],
      AsrProfileCredentialStatus.missing,
    );
    expect(tester.takeException(), isNull);
  });

  for (final disableAnimations in <bool>[true, false]) {
    final mode = disableAnimations ? 'reduced motion' : 'normal motion';
    testWidgets('profile save spinner ($mode) disables actions and schedules frames correctly', (
      tester,
    ) async {
      final doc = AsrProfilesDocument(
        activeProfileId: 'p_groq001',
        profiles: <AsrProfile>[_cloudProfile()],
      );
      final c = _controllerWith(doc);
      final gate = Completer<void>();
      c.saveGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      await _pumpScreen(
        tester,
        controller: c,
        disableAnimations: disableAnimations,
      );
      await _openEditor(tester, 'p_groq001');
      await _enterField(
        tester,
        const ValueKey('settings-asr-api-key'),
        'sk-valid-key',
      );
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      final save = find.byKey(const ValueKey('settings-asr-save'));
      await tester.ensureVisible(save);
      await tester.pump();
      await tester.tap(save);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump(const Duration(milliseconds: 100));
      expect(c.saveCalls, 1);
      expect(
        find.descendant(
          of: save,
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      expect(tester.widget<ButtonStyleButton>(save).onPressed, isNull);
      expect(
        tester
            .widget<ButtonStyleButton>(
              find.byKey(const ValueKey('settings-asr-test')),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester.binding.hasScheduledFrame,
        disableAnimations ? isFalse : isTrue,
        reason: 'spinner ticker follows disableAnimations',
      );
      gate.complete();
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('settings-asr-profile-dialog')),
        findsNothing,
      );
      expect(c.savedProfiles, hasLength(1));
      expect(tester.takeException(), isNull);
    });

    testWidgets('profile test spinner ($mode) disables actions and shows the result', (
      tester,
    ) async {
      final doc = AsrProfilesDocument(
        activeProfileId: 'p_groq001',
        profiles: <AsrProfile>[_cloudProfile()],
      );
      final c = _controllerWith(doc);
      final gate = Completer<AsrTranscriptionTestResult>();
      c.testGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) {
          gate.complete(
            const AsrTranscriptionTestResult(
              kind: AsrTranscriptionTestKind.success,
              message: 'ok',
              text: 'done',
            ),
          );
        }
      });
      await _pumpScreen(
        tester,
        controller: c,
        disableAnimations: disableAnimations,
      );
      await _openEditor(tester, 'p_groq001');
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      final test = find.byKey(const ValueKey('settings-asr-test'));
      await tester.ensureVisible(test);
      await tester.pump();
      await tester.tap(test);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump(const Duration(milliseconds: 100));
      expect(c.testCalls, 1);
      expect(
        find.descendant(of: test, matching: find.byType(CircularProgressIndicator)),
        findsOneWidget,
      );
      expect(tester.widget<ButtonStyleButton>(test).onPressed, isNull);
      expect(
        tester
            .widget<ButtonStyleButton>(
              find.byKey(const ValueKey('settings-asr-save')),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester.binding.hasScheduledFrame,
        disableAnimations ? isFalse : isTrue,
        reason: 'test spinner ticker follows disableAnimations',
      );
      gate.complete(
        const AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.success,
          message: 'ok',
          text: 'done',
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('settings-asr-profile-dialog')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('settings-asr-test-result')),
        findsOneWidget,
      );
      expect(find.textContaining('done'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'profile editor privacy row wraps without overflow at narrow 2x width',
    (tester) async {
      final doc = AsrProfilesDocument(
        activeProfileId: 'p_groq001',
        profiles: <AsrProfile>[_cloudProfile()],
      );
      final c = _controllerWith(doc);
      await _pumpScreen(
        tester,
        controller: c,
        locale: AppLocale.en,
        size: const Size(720, 3600),
        textScale: 2,
      );
      await _tapKey(tester, 'settings-asr-add');
      expect(
        find.byKey(const ValueKey('settings-asr-profile-dialog')),
        findsOneWidget,
      );
      tester.view.physicalSize = const Size(320, 740);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const ValueKey('settings-asr-privacy')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('settings-asr-privacy-link')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'turning off auto-transcribe keeps Local mode active and switch re-enableable, while Off mode shows transcript-preservation note',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final doc = AsrProfilesDocument(
        activeProfileId: AsrLocalEngineOptions.profileId,
        autoTranscribe: true,
        profiles: <AsrProfile>[_localProfile()],
      );
      await tester.runAsync(() => _seedService(doc));
      final store = _FakeModelStore()
        ..setReady(TranscriptionModelCatalog.defaultModelId);
      final c = _controllerWith(doc, asrEnabled: true);
      await _pumpScreen(tester, controller: c, modelStore: store);

      final autoSwitchFinder = find.descendant(
        of: find.byKey(const ValueKey('settings-asr-auto-switch')),
        matching: find.byType(Switch),
      );
      expect(tester.widget<Switch>(autoSwitchFinder).value, isTrue);

      await tester.tap(autoSwitchFinder);
      await tester.pumpAndSettle();
      expect(c.asrEnabled, isFalse);
      expect(
        c.activeAsrProfileId,
        AsrLocalEngineOptions.profileId,
        reason: 'turning off auto-transcribe keeps local mode selected',
      );
      expect(
        find.byKey(const ValueKey('settings-asr-local-panel')),
        findsOneWidget,
      );
      expect(
        tester.widget<Switch>(autoSwitchFinder).onChanged,
        isNotNull,
        reason: 'switch stays enabled so user can turn it back on',
      );

      // Switching to Mode Off shows the updated note assuring saved
      // transcripts stay intact.
      await tester.tap(find.text(l.settingsAsrModeOff));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('settings-asr-off-note')), findsOneWidget);
      expect(find.text(l.settingsAsrOffNote), findsOneWidget);
      expect(l.settingsAsrOffNote, contains('不受影响'));
      expect(
        lookupAppLocalizations(const Locale('en')).settingsAsrOffNote,
        contains('stay intact'),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'local panel download source selector persists choice, gates mirror URL, and forwards source to downloads',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final doc = AsrProfilesDocument(
        activeProfileId: AsrLocalEngineOptions.profileId,
        profiles: <AsrProfile>[_localProfile()],
      );
      await tester.runAsync(() => _seedService(doc));
      final store = _FakeModelStore();
      final c = _controllerWith(doc);
      await _pumpScreen(tester, controller: c, modelStore: store);

      // Default auto hides custom mirror URL field and shows auto hint.
      expect(
        find.byKey(const ValueKey('settings-asr-local-download-source')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('settings-asr-local-download-source-hint')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('settings-asr-local-mirror-url')),
        findsNothing,
      );

      // One-click download in zh locale sends auto + preferModelScope=true.
      await _tapKey(tester, 'settings-asr-local-download-recommended');
      expect(store.recordedDownloads, hasLength(1));
      expect(
        store.recordedDownloads.last.downloadSource,
        TranscriptionModelDownloadSource.auto,
      );
      expect(store.recordedDownloads.last.preferModelScope, isTrue);
      expect(store.recordedDownloads.last.mirrorUrl, isNull);

      // Switch download source to ModelScope -> persists downloadSource='modelscope'.
      await _tapKey(tester, 'settings-asr-local-download-source');
      await tester.tap(find.text(l.settingsAsrLocalDownloadSourceModelScope).last);
      await tester.pumpAndSettle();
      expect(
        c.savedProfiles.last.options[AsrLocalEngineOptions.optionDownloadSource],
        'modelscope',
      );
      await _tapKey(tester, 'settings-asr-local-download-recommended');
      expect(
        store.recordedDownloads.last.downloadSource,
        TranscriptionModelDownloadSource.modelScope,
      );

      // Open Manage Models dialog: shows dual channels & active source selector.
      await _tapKey(tester, 'settings-asr-manage-models');
      expect(
        find.byKey(const ValueKey('settings-asr-local-models-download-source')),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey('settings-asr-local-channels-whisper-large-v3-asr-8bit'),
        ),
        findsOneWidget,
      );
      // Switch to Auto inside the dialog and verify dual channels show both.
      await _tapKey(tester, 'settings-asr-local-models-download-source');
      await tester.tap(find.text(l.settingsAsrLocalDownloadSourceAuto).last);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Text>(
              find.byKey(
                const ValueKey(
                  'settings-asr-local-channels-whisper-large-v3-asr-8bit',
                ),
              ),
            )
            .data,
        contains('ModelScope / Hugging Face'),
      );
      await _tapKey(tester, 'settings-asr-local-models-done');

      // Switch to Custom mirror -> mirror URL field appears and saves cleanly.
      await _tapKey(tester, 'settings-asr-local-download-source');
      await tester.tap(find.text(l.settingsAsrLocalDownloadSourceMirror).last);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('settings-asr-local-mirror-url')),
        findsOneWidget,
      );
      await _enterField(
        tester,
        const ValueKey('settings-asr-local-mirror-url'),
        'https://mirror.example/models',
      );
      await _tapKey(tester, 'settings-asr-local-save-mirror');
      expect(
        c.savedProfiles.last.options[AsrLocalEngineOptions.optionDownloadSource],
        'mirror',
      );
      expect(
        c.savedProfiles.last.options[AsrLocalEngineOptions.optionMirrorUrl],
        'https://mirror.example/models',
      );
      expect(tester.takeException(), isNull);
    },
  );

  for (final locale in [AppLocale.zh, AppLocale.en]) {
    for (final dark in [false, true]) {
      testWidgets(
        'ASR controls render regular body text and reflow by card width '
        '(${locale.name}, dark: $dark)',
        (tester) async {
          final doc = AsrProfilesDocument(
            activeProfileId: AsrLocalEngineOptions.profileId,
            profiles: <AsrProfile>[_localProfile()],
          );
          await tester.runAsync(() => _seedService(doc));
          final colors = dark ? AppThemeColors.dark : AppThemeColors.light;
          final l = lookupAppLocalizations(Locale(locale.name));
          void expectRenderedValue(Finder finder) {
            final paragraph = tester.renderObject<RenderParagraph>(finder);
            final style = paragraph.text.style!;
            expect(style.fontSize, 13);
            expect(style.height, 19 / 13);
            expect(style.fontWeight, FontWeight.w400);
            expect(style.color, colors.textBody);
          }

          const sizes = [
            Size(480, 400),
            // 24 pt page inset on each side, right at the card breakpoint.
            Size(527, 560),
            Size(528, 560),
            Size(720, 560),
            Size(1024, 768),
            Size(1440, 900),
          ];
          for (final size in sizes) {
            for (final scale in [1.0, 1.3, 2.0]) {
              await _pumpScreen(
                tester,
                controller: _controllerWith(doc),
                modelStore: _FakeModelStore()..setReady('qwen3-asr-0.6b-8bit'),
                size: size,
                textScale: scale,
                locale: locale,
                dark: dark,
                disableAnimations: true,
              );
              final group = tester.getRect(
                find.byKey(const ValueKey('settings-asr-group')),
              );
              final wide = group.width >= 480 && scale == 1;
              for (final (key, label, value) in [
                (
                  'settings-asr-local-model-selector',
                  l.settingsAsrLocalCurrentBadge,
                  'Qwen3-ASR-0.6B',
                ),
                (
                  'settings-asr-local-offline-model-selector',
                  l.settingsAsrLocalOfflineModelLabel,
                  l.settingsAsrLocalOfflineModelFollow,
                ),
                (
                  'settings-asr-local-download-source',
                  l.settingsAsrLocalDownloadSourceLabel,
                  l.settingsAsrLocalDownloadSourceAuto,
                ),
              ]) {
                final button = find.byKey(ValueKey(key));
                final title = find.text(label);
                final labelStyle = tester.widget<Text>(title).style!;
                expect(labelStyle.fontSize, 13);
                expect(labelStyle.height, 18 / 13);
                expect(labelStyle.fontWeight, FontWeight.w500);
                final controlRect = tester.getRect(button);
                final titleRect = tester.getRect(title);
                expect(titleRect.left, group.left + 16);
                expect(controlRect.right, group.right - 16);
                if (wide) {
                  expect(titleRect.width, 144);
                  expect(controlRect.width, 225);
                  expect(controlRect.height, 30);
                  expect(controlRect.left - titleRect.right, greaterThanOrEqualTo(16));
                  expect(controlRect.center.dy, titleRect.center.dy);
                } else {
                  expect(controlRect.left, titleRect.left);
                  expect(controlRect.top - titleRect.bottom, 4);
                }
                final plate = tester.widget<Material>(
                  find.ancestor(of: button, matching: find.byType(Material)).first,
                );
                expect(plate.color, colors.segmentThumb);
                final shape = plate.shape! as RoundedRectangleBorder;
                expect(shape.side, BorderSide(color: colors.border));
                expect(shape.borderRadius, BorderRadius.circular(6));
                expectRenderedValue(
                  find.descendant(of: button, matching: find.text(value)),
                );
              }
              expect(tester.takeException(), isNull, reason: '$size at $scale');
            }
          }

          // The overlay follows a separate Material route. Check its actual
          // text style too, including an option that is not selected.
          await _tapKey(tester, 'settings-asr-local-offline-model-selector');
          expectRenderedValue(find.text(l.settingsAsrLocalOfflineModelFollow).last);
          expectRenderedValue(find.text('Qwen3-ASR-0.6B').last);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets('ASR reflow preserves an active edit and its selection', (
    tester,
  ) async {
    final doc = AsrProfilesDocument(
      activeProfileId: AsrLocalEngineOptions.profileId,
      profiles: <AsrProfile>[_localProfile()],
    );
    await tester.runAsync(() => _seedService(doc));
    await _pumpScreen(
      tester,
      controller: _controllerWith(doc),
      modelStore: _FakeModelStore()..setReady('qwen3-asr-0.6b-8bit'),
      size: const Size(528, 900),
    );
    await _tapKey(tester, 'settings-asr-local-advanced-toggle');
    const key = ValueKey('settings-asr-local-idle-seconds');
    await _enterField(tester, key, '123');
    final field = _textField(key);
    final original = tester.state(find.descendant(
      of: field,
      matching: find.byType(EditableText),
    ));
    const selection = TextSelection(baseOffset: 1, extentOffset: 2);
    tester.widget<TextField>(field).controller!.selection = selection;
    await tester.pump();
    final width = tester.getSize(field).width;

    tester.view.physicalSize = const Size(527, 900);
    await tester.pumpAndSettle();
    expect(tester.getSize(field).width, greaterThan(width));
    final edited = tester.widget<TextField>(field);
    expect(original.mounted, isTrue);
    expect(edited.focusNode!.hasFocus, isTrue);
    expect(edited.controller!.text, '123');
    expect(edited.controller!.selection, selection);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'local panel offline file model dropdown persists dedicated offlineModelId and resets to follow active model',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final doc = AsrProfilesDocument(
        activeProfileId: AsrLocalEngineOptions.profileId,
        profiles: <AsrProfile>[_localProfile()],
      );
      await tester.runAsync(() => _seedService(doc));
      final store = _FakeModelStore()
        ..setReady('qwen3-asr-0.6b-8bit')
        ..setReady('whisper-large-v3-asr-8bit');
      final c = _controllerWith(doc);
      await _pumpScreen(tester, controller: c, modelStore: store);

      expect(
        find.byKey(const ValueKey('settings-asr-local-offline-model-selector')),
        findsOneWidget,
      );
      expect(
        find.text(l.settingsAsrLocalOfflineModelFollow),
        findsOneWidget,
      );

      // Pick Whisper large-v3 as dedicated offline file model.
      await _tapKey(tester, 'settings-asr-local-offline-model-selector');
      await tester.tap(find.text('Whisper large-v3').last);
      await tester.pumpAndSettle();
      expect(
        c.savedProfiles.last.options[AsrLocalEngineOptions.optionOfflineModelId],
        'whisper-large-v3-asr-8bit',
      );
      expect(
        c.savedProfiles.last.options[AsrLocalEngineOptions.optionModelId],
        'qwen3-asr-0.6b-8bit',
        reason: 'picking an offline model keeps the primary live model unchanged',
      );

      // Switch back to Follow active model -> removes optionOfflineModelId.
      await _tapKey(tester, 'settings-asr-local-offline-model-selector');
      await tester.tap(find.text(l.settingsAsrLocalOfflineModelFollow).last);
      await tester.pumpAndSettle();
      expect(
        c.savedProfiles.last.options.containsKey(
          AsrLocalEngineOptions.optionOfflineModelId,
        ),
        isFalse,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'removed whisper-large-v3-turbo-asr-8bit triggers upgrade warning in local panel',
    (tester) async {
      final legacyDoc = AsrProfilesDocument(
        activeProfileId: AsrLocalEngineOptions.profileId,
        profiles: <AsrProfile>[
          _localProfile(modelId: 'whisper-large-v3-turbo-asr-8bit'),
        ],
      );
      await tester.runAsync(() => _seedService(legacyDoc));
      final store = _FakeModelStore()
        ..setReady(TranscriptionModelCatalog.defaultModelId);
      final c = _controllerWith(legacyDoc);
      await _pumpScreen(tester, controller: c, modelStore: store);

      expect(
        find.byKey(const ValueKey('settings-asr-local-model-upgraded')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  // ── Item 2: Auto-transcribe recovery after probe failure ─────────────

  testWidgets(
    'failed/unavailable probe shows Recheck service button, keeps toggle actionable on failed, and recovers via Recheck, Toggle, or Test Audio',
    (tester) async {
      final profile = _cloudProfile();
      final doc = AsrProfilesDocument(
        activeProfileId: profile.id,
        profiles: <AsrProfile>[profile],
      );
      await tester.runAsync(() => _seedService(doc));
      AsrService.instance.restoreProbeFailure(
        AsrServiceHealth.failed,
        'connection refused',
      );
      final c = _controllerWith(doc)..clearFailedOnTestSuccess = true;
      await _pumpScreen(tester, controller: c);

      // 1) Inline Recheck service button renders next to auto-reason and switch stays enabled on failed.
      final recheckBtn = find.byKey(
        const ValueKey('settings-asr-recheck-service'),
      );
      expect(recheckBtn, findsOneWidget);
      final switchFinder = find.descendant(
        of: find.byKey(const ValueKey('settings-asr-auto-switch')),
        matching: find.byType(Switch),
      );
      expect(
        tester.widget<Switch>(switchFinder).onChanged,
        isNotNull,
        reason: 'failed health must NOT lock the auto-transcribe switch permanently',
      );

      // 2) Tapping the switch ON re-runs setAsrEnabled(true).
      await tester.tap(switchFinder);
      await tester.pumpAndSettle();
      expect(c.toggleValues, [true]);

      // 3) Tapping Recheck service invokes probeAsrEnvironment and clears failed health.
      c.onProbe = () => AsrService.instance.clearFailedHealthForProfile(profile.id);
      await tester.tap(recheckBtn);
      await tester.pumpAndSettle();
      expect(c.asrProbeCalls, greaterThanOrEqualTo(1));
      expect(recheckBtn, findsNothing);

      // 4) Unavailable state also exposes Recheck service button.
      AsrService.instance.restoreProbeFailure(
        AsrServiceHealth.unavailable,
        'offline',
      );
      await tester.pump();
      expect(recheckBtn, findsOneWidget);

      // 5) Failed state also recovers when Test Audio succeeds.
      AsrService.instance.restoreProbeFailure(
        AsrServiceHealth.failed,
        'timeout',
      );
      await tester.pump();
      expect(recheckBtn, findsOneWidget);
      await _tapKey(tester, 'settings-asr-profile-test-${profile.id}');
      expect(c.testCalls, 1);
      expect(recheckBtn, findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  // ── Item 5: Wide dialog constraints override 440 pt global cap ───────

  testWidgets(
    'Manage Models and Profile Editor dialogs render wider than 440 pt at 980 pt viewport',
    (tester) async {
      final profile = _cloudProfile();
      final doc = AsrProfilesDocument(
        activeProfileId: AsrLocalEngineOptions.profileId,
        profiles: <AsrProfile>[_localProfile(), profile],
      );
      await tester.runAsync(() => _seedService(doc));
      final store = _FakeModelStore()..setReady(TranscriptionModelCatalog.defaultModelId);
      final c = _controllerWith(doc);
      await _pumpScreen(
        tester,
        controller: c,
        modelStore: store,
        size: const Size(980, 900),
      );

      // Manage Models dialog: maxWidth 640 (> 440).
      await _tapKey(tester, 'settings-asr-manage-models');
      final modelsDialog = find.byKey(
        const ValueKey('settings-asr-local-models-dialog'),
      );
      expect(modelsDialog, findsOneWidget);
      final modelsSurface = find
          .descendant(of: modelsDialog, matching: find.byType(Material))
          .first;
      final modelsWidth = tester.getSize(modelsSurface).width;
      expect(modelsWidth, greaterThan(440));
      expect(modelsWidth, lessThanOrEqualTo(640));
      await _tapKey(tester, 'settings-asr-local-models-done');

      // Switch to Cloud mode and open Profile Editor dialog: maxWidth 560 (> 440).
      final l = lookupAppLocalizations(const Locale('zh'));
      await tester.tap(find.text(l.settingsAsrModeCloud));
      await tester.pumpAndSettle();
      await _tapKey(tester, 'settings-asr-profile-edit-${profile.id}');
      final editorDialog = find.byKey(
        const ValueKey('settings-asr-profile-dialog'),
      );
      expect(editorDialog, findsOneWidget);
      final editorSurface = find
          .descendant(of: editorDialog, matching: find.byType(Material))
          .first;
      final editorWidth = tester.getSize(editorSurface).width;
      expect(editorWidth, greaterThan(440));
      expect(editorWidth, lessThanOrEqualTo(560));
      expect(tester.takeException(), isNull);
    },
  );

  // ── Item 6: Settings hotword badge updates immediately on first edit ──

  testWidgets(
    'Settings hotwords enabled count badge updates immediately on the very first edit',
    (tester) async {
      await tester.runAsync(() async {
        HotwordStore.debugResetForTesting();
        final file = await AppPaths.documentsFile(HotwordStore.fileName);
        if (await file.exists()) await file.delete();
        await HotwordStore.load();
      });
      addTearDown(HotwordStore.debugResetForTesting);

      final doc = AsrProfilesDocument(
        activeProfileId: AsrLocalEngineOptions.profileId,
        profiles: <AsrProfile>[_localProfile()],
      );
      await tester.runAsync(() => _seedService(doc));
      final store = _FakeModelStore()..setReady(TranscriptionModelCatalog.defaultModelId);
      final c = _controllerWith(doc);
      await _pumpScreen(
        tester,
        controller: c,
        modelStore: store,
        size: const Size(980, 1400),
      );

      final hotwordsRow = find.byKey(
        const ValueKey('settings-asr-manage-hotwords'),
      );
      expect(hotwordsRow, findsOneWidget);
      expect(find.textContaining('管理热词词典（已启用 0 条）'), findsOneWidget);

      Future<void> waitUntil(
        bool Function() predicate, {
        required String reason,
      }) async {
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (!predicate()) {
          if (DateTime.now().isAfter(deadline)) {
            fail('timed out waiting for $reason');
          }
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump();
        }
      }

      await tester.ensureVisible(hotwordsRow);
      await tester.tap(hotwordsRow);
      await tester.pump();
      // The dialog must finish its first asynchronous read before any write is
      // possible: wait for the spinner to go and the Add button to enable.
      await waitUntil(
        () {
          final add = find.byKey(const ValueKey('hotwords-add-button'));
          if (add.evaluate().isEmpty) return false;
          final loading = find.descendant(
            of: find.byKey(const ValueKey('hotwords-dialog')),
            matching: find.byType(CircularProgressIndicator),
          );
          return loading.evaluate().isEmpty &&
              tester.widget<FilledButton>(add).onPressed != null;
        },
        reason: 'hotwords dialog loaded',
      );

      await tester.enterText(
        find.byKey(const ValueKey('hotwords-add-term')),
        'soundcore Work',
      );
      await tester.tap(find.byKey(const ValueKey('hotwords-add-button')));
      await waitUntil(
        () => find.textContaining('管理热词词典（已启用 1 条）').evaluate().isNotEmpty,
        reason: 'settings hotword count badge updated immediately',
      );

      await tester.tap(find.byKey(const ValueKey('hotwords-dialog-close')));
      await tester.pumpAndSettle();

      expect(
        find.textContaining('管理热词词典（已启用 1 条）'),
        findsOneWidget,
        reason: 'onChanged must fire AFTER HotwordStore.save completes so count is never stale by 1 edit',
      );
      expect(tester.takeException(), isNull);

      // Re-anchor HotwordStore's static save chain back to the root zone so
      // subsequent widget tests do not deadlock awaiting a FakeAsync future.
      var drained = false;
      unawaited(HotwordStore.debugDrainPendingWrites().then((_) => drained = true));
      await waitUntil(() => drained, reason: 'drain HotwordStore writes');
      await tester.runAsync(
        () => Zone.root.run(
          () => HotwordStore.save(
            const <HotwordEntry>[],
            allowOverwriteCorrupt: true,
          ),
        ),
      );
    },
  );

  // ── Item 8: Model Manager dialog & offline model UX ──────────────────

  testWidgets(
    'Manage Models dialog persists custom mirror URL via Save or Download, validates inline, hides Delete for 0-byte notDownloaded, and gates Set Active on ready',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final doc = AsrProfilesDocument(
        activeProfileId: AsrLocalEngineOptions.profileId,
        profiles: <AsrProfile>[_localProfile()],
      );
      await tester.runAsync(() => _seedService(doc));
      final store = _FakeModelStore()
        ..setReady('qwen3-asr-0.6b-8bit')
        ..setModelState(
          const TranscriptionModelState(
            modelId: 'qwen3-asr-1.7b-8bit',
            status: TranscriptionModelStatus.failed,
            downloadedBytes: 1024,
            totalBytes: 2048,
          ),
        );
      // whisper-large-v3-asr-8bit stays notDownloaded with 0 downloadedBytes.
      final c = _controllerWith(doc);
      await _pumpScreen(
        tester,
        controller: c,
        modelStore: store,
        size: const Size(980, 1200),
      );

      await _tapKey(tester, 'settings-asr-manage-models');

      // (c) Delete button hidden on notDownloaded with 0 bytes, shown on ready & failed.
      expect(
        find.byKey(
          const ValueKey('settings-asr-local-delete-whisper-large-v3-asr-8bit'),
        ),
        findsNothing,
      );
      expect(
        find.byKey(
          const ValueKey('settings-asr-local-delete-qwen3-asr-0.6b-8bit'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey('settings-asr-local-delete-qwen3-asr-1.7b-8bit'),
        ),
        findsOneWidget,
      );

      // (d) "设为当前" disabled when model is not ready, with Tooltip.
      final unreadySelect = find.byKey(
        const ValueKey('settings-asr-local-select-whisper-large-v3-asr-8bit'),
      );
      expect(unreadySelect, findsOneWidget);
      expect(tester.widget<TextButton>(unreadySelect).onPressed, isNull);
      expect(
        find.ancestor(of: unreadySelect, matching: find.byType(Tooltip)),
        findsOneWidget,
      );

      // (a) Switch download source to Custom mirror inside dialog: invalid URL shows inline errorText.
      await _tapKey(tester, 'settings-asr-local-models-download-source');
      await tester.tap(find.text(l.settingsAsrLocalDownloadSourceMirror).last);
      await tester.pumpAndSettle();
      final mirrorFieldKey = const ValueKey('settings-asr-local-models-mirror-url');
      expect(find.byKey(mirrorFieldKey), findsOneWidget);

      await _enterField(tester, mirrorFieldKey, 'ftp://bad.mirror');
      await _tapKey(tester, 'settings-asr-local-models-save-mirror');
      expect(
        tester.widget<TextField>(_textField(mirrorFieldKey)).decoration?.errorText,
        isNotNull,
      );

      // Valid mirror URL saves via Save button.
      await _enterField(tester, mirrorFieldKey, 'https://mirror-a.example/repo');
      await _tapKey(tester, 'settings-asr-local-models-save-mirror');
      expect(
        c.savedProfiles.last.options[AsrLocalEngineOptions.optionDownloadSource],
        'mirror',
      );
      expect(
        c.savedProfiles.last.options[AsrLocalEngineOptions.optionMirrorUrl],
        'https://mirror-a.example/repo',
      );

      // Updating mirror URL and immediately tapping Download auto-persists & forwards it.
      await _enterField(tester, mirrorFieldKey, 'https://mirror-b.example/repo');
      await _tapKey(
        tester,
        'settings-asr-local-download-whisper-large-v3-asr-8bit',
      );
      expect(
        c.savedProfiles.last.options[AsrLocalEngineOptions.optionMirrorUrl],
        'https://mirror-b.example/repo',
      );
      expect(
        store.recordedDownloads.last.mirrorUrl,
        'https://mirror-b.example/repo',
      );
      expect(
        store.recordedDownloads.last.downloadSource,
        TranscriptionModelDownloadSource.customMirror,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'changing active/offline model succeeds despite uncommitted invalid mirror draft and preserves persisted settings',
    (tester) async {
      final doc = AsrProfilesDocument(
        activeProfileId: AsrLocalEngineOptions.profileId,
        profiles: <AsrProfile>[
          _localProfile(
            modelId: 'qwen3-asr-0.6b-8bit',
            downloadSource: 'mirror',
            mirrorUrl: 'https://saved.mirror/models',
          ),
        ],
      );
      await tester.runAsync(() => _seedService(doc));
      final store = _FakeModelStore()
        ..setReady('qwen3-asr-0.6b-8bit')
        ..setReady('whisper-large-v3-asr-8bit');
      final c = _controllerWith(doc);
      await _pumpScreen(tester, controller: c, modelStore: store);

      // Type an uncommitted invalid mirror URL into the main panel field.
      await _enterField(
        tester,
        const ValueKey('settings-asr-local-mirror-url'),
        'not-a-url',
      );

      // Selecting an offline model must NOT be blocked by the invalid mirror draft
      // AND must preserve the persisted mirrorUrl!
      await _tapKey(tester, 'settings-asr-local-offline-model-selector');
      await tester.tap(find.text('Whisper large-v3').last);
      await tester.pumpAndSettle();

      expect(
        c.savedProfiles.last.options[AsrLocalEngineOptions.optionOfflineModelId],
        'whisper-large-v3-asr-8bit',
      );
      expect(
        c.savedProfiles.last.options[AsrLocalEngineOptions.optionDownloadSource],
        'mirror',
      );
      expect(
        c.savedProfiles.last.options[AsrLocalEngineOptions.optionMirrorUrl],
        'https://saved.mirror/models',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'missing active non-default model and missing offlineModelId show explicit missing state with direct Download and Reset actions',
    (tester) async {
      final doc = AsrProfilesDocument(
        activeProfileId: AsrLocalEngineOptions.profileId,
        profiles: <AsrProfile>[
          _localProfile(
            modelId: 'qwen3-asr-1.7b-8bit',
            offlineModelId: 'whisper-large-v3-asr-8bit',
          ),
        ],
      );
      await tester.runAsync(() => _seedService(doc));
      final store = _FakeModelStore()..setReady('qwen3-asr-0.6b-8bit');
      // Both active (1.7B) and offline (Whisper large-v3) are NOT downloaded on disk.
      final c = _controllerWith(doc);
      await _pumpScreen(tester, controller: c, modelStore: store);

      // Missing active model shows its name + direct Download button.
      final activeMissing = find.byKey(
        const ValueKey('settings-asr-local-active-missing'),
      );
      expect(activeMissing, findsOneWidget);
      final expectedActiveName =
          TranscriptionModelCatalog.byId('qwen3-asr-1.7b-8bit')!.displayName;
      expect(
        tester.widget<Text>(activeMissing).data,
        contains(expectedActiveName),
      );
      final activeDownloadBtn = find.byKey(
        const ValueKey('settings-asr-local-download-active-qwen3-asr-1.7b-8bit'),
      );
      expect(activeDownloadBtn, findsOneWidget);
      await _tapKey(
        tester,
        'settings-asr-local-download-active-qwen3-asr-1.7b-8bit',
      );
      expect(store.recordedDownloads.last.modelId, 'qwen3-asr-1.7b-8bit');

      // Missing offlineModelId is NOT masked as "跟随实时模型": shows missing notice,
      // direct Download button, and one-click Reset button.
      expect(
        find.byKey(const ValueKey('settings-asr-local-offline-missing-notice')),
        findsOneWidget,
      );
      expect(find.textContaining('Whisper large-v3（未下载）'), findsOneWidget);
      await _tapKey(
        tester,
        'settings-asr-local-offline-download-whisper-large-v3-asr-8bit',
      );
      expect(store.recordedDownloads.last.modelId, 'whisper-large-v3-asr-8bit');

      // One-click Reset clears offlineModelId cleanly.
      await _tapKey(tester, 'settings-asr-local-offline-reset');
      expect(
        c.savedProfiles.last.options.containsKey(
          AsrLocalEngineOptions.optionOfflineModelId,
        ),
        isFalse,
      );
      expect(
        find.byKey(const ValueKey('settings-asr-local-offline-missing-notice')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
