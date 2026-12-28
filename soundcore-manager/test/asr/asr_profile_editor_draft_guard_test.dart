// ASR profile editor draft isolation: every configuration or credential edit
// advances the edit version and clears the shown test result immediately, a
// response for an older edit version is dropped, inputs are locked while a
// save is in flight, and the editor reports whether a tested response is still
// current for the unchanged saved configuration.
//
// The settings screen runs on the shared fake controller (no disk writes, no
// network, no engine process, no Keychain); the controller subclass records
// the draft passed to testAsrProfile and the response guard value.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/model_transfer.dart';
import 'package:anker_recorder/platform/transcription_engine_service.dart';
import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:anker_recorder/platform/transcription_model_store.dart';
import 'package:anker_recorder/state/hotword_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/settings_controls_fakes.dart';
import '../support/settings_surface_isolation.dart';

late AppTestRoot _root;

void _ignoreLog(String message) {}

class _StubTransferPlatform implements ModelTransferPlatform {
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

class _StubModelStore extends TranscriptionModelStore {
  _StubModelStore() : super(platform: _StubTransferPlatform());

  final Map<String, TranscriptionModelState> _states =
      <String, TranscriptionModelState>{};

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

  @override
  Future<void> download(
    TranscriptionModel model, {
    String? mirrorUrl,
    TranscriptionModelDownloadSource downloadSource =
        TranscriptionModelDownloadSource.auto,
    bool preferModelScope = false,
  }) async {}

  @override
  Future<void> cancel(String modelId) async {}

  @override
  Future<void> deleteModel(String modelId) async {}
}

class _StubEngineService extends TranscriptionEngineService {
  _StubEngineService()
    : _health = ValueNotifier<TranscriptionEngineHealth>(
        const TranscriptionEngineHealth(
          state: TranscriptionEngineState.stopped,
        ),
      ),
      super.forTesting(logSink: _ignoreLog);

  final ValueNotifier<TranscriptionEngineHealth> _health;

  @override
  ValueListenable<TranscriptionEngineHealth> get health => _health;

  @override
  Future<void> releaseNow() async {
    _health.value = const TranscriptionEngineHealth(
      state: TranscriptionEngineState.stopped,
    );
  }
}

const AsrTranscriptionTestResult _okResult = AsrTranscriptionTestResult(
  kind: AsrTranscriptionTestKind.success,
  message: 'ok',
  text: 'ok',
);

AsrTranscriptionTestResult _successText(String text) =>
    AsrTranscriptionTestResult(
      kind: AsrTranscriptionTestKind.success,
      message: 'ok',
      text: text,
    );

/// Fake controller that records the drafts and guard value of every test and
/// save call, and can hold either call behind a gate.
class _EditorController extends SettingsControlsController {
  Completer<void>? saveGate;
  Completer<AsrTranscriptionTestResult>? testGate;
  bool failSave = false;
  int saveCalls = 0;
  int testCalls = 0;
  bool _disposed = false;

  final List<AsrProfile> testedProfiles = <AsrProfile>[];
  final List<AsrSecretBundle?> testedSecretFields = <AsrSecretBundle?>[];
  final List<bool> testedSavedProfile = <bool>[];
  final List<bool?> testedGuardValues = <bool?>[];
  final List<AsrProfile> savedProfileInputs = <AsrProfile>[];
  final List<AsrSecretBundle?> savedSecretFields = <AsrSecretBundle?>[];
  final List<bool> savedClearSecret = <bool>[];

  AsrProfile? get lastTestedProfile =>
      testedProfiles.isEmpty ? null : testedProfiles.last;
  bool? get lastSavedProfile =>
      testedSavedProfile.isEmpty ? null : testedSavedProfile.last;
  bool? get lastGuardValue =>
      testedGuardValues.isEmpty ? null : testedGuardValues.last;
  AsrSecretBundle? get lastSaveSecretFields =>
      savedSecretFields.isEmpty ? null : savedSecretFields.last;

  @override
  Future<AsrTranscriptionTestResult> testAsrProfile(
    AsrProfile profile, {
    AsrSecretBundle? secretFields,
    bool savedProfile = true,
  }) async {
    testCalls++;
    testedProfiles.add(profile);
    testedSecretFields.add(secretFields);
    testedSavedProfile.add(savedProfile);
    final gate = testGate;
    final AsrTranscriptionTestResult result;
    if (gate != null) {
      result = await gate.future;
    } else if (_disposed) {
      result = _okResult;
    } else {
      result = await super.testAsrProfile(
        profile,
        secretFields: secretFields,
        savedProfile: savedProfile,
      );
    }
    // The guard closure reads the editor's live edit state, so it can only be
    // sampled after the hold point is released, still inside this call.
    testedGuardValues.add(asrTestResponseGuard?.call());
    return result;
  }

  @override
  Future<AsrProfileSaveResult> saveAsrProfile({
    required AsrProfile profile,
    AsrSecretBundle? secretFields,
    bool clearSecret = false,
  }) async {
    saveCalls++;
    savedProfileInputs.add(profile);
    savedSecretFields.add(secretFields);
    savedClearSecret.add(clearSecret);
    final gate = saveGate;
    if (gate != null) await gate.future;
    if (failSave || _disposed) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.configFailed,
        message: 'save failed',
        document: profilesDocument,
        profile: profile,
      );
    }
    return super.saveAsrProfile(
      profile: profile,
      secretFields: secretFields,
      clearSecret: clearSecret,
    );
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

AsrProfile _openAiProfile({
  String id = 'p_groq001',
  String label = 'Groq',
  String baseUrl = 'https://api.groq.com/openai',
  String model = 'whisper-large-v3-turbo',
  AsrMode mode = AsrMode.batch,
  Map<String, Object?> options = const <String, Object?>{
    'fieldProfile': 'openai',
  },
}) => AsrProfile(
  id: id,
  label: label,
  provider: AsrProviderIds.openAi,
  baseUrl: baseUrl,
  model: model,
  mode: mode,
  options: options,
  secretRef: 'memory:$id',
);

AsrProfile _doubaoProfile({
  String id = 'p_doubao1',
  String label = 'Doubao',
  AsrMode mode = AsrMode.stream,
  Map<String, Object?> options = const <String, Object?>{
    'resourceId': 'volc.seedasr.sauc.duration',
    'authMode': 'appKey',
  },
}) => AsrProfile(
  id: id,
  label: label,
  provider: AsrProviderIds.doubaoStream,
  mode: mode,
  options: options,
  secretRef: 'memory:$id',
);

AsrProfile _lfasrProfile({
  String id = 'p_lfasr1',
  String label = 'iFlytek LFASR',
  AsrMode mode = AsrMode.batch,
  Map<String, Object?> options = const <String, Object?>{'fileMode': 'auto'},
}) => AsrProfile(
  id: id,
  label: label,
  provider: AsrProviderIds.xfyunLfasr,
  mode: mode,
  options: options,
  secretRef: 'memory:$id',
);

_EditorController _controllerWith(List<AsrProfile> profiles) {
  final c = _EditorController();
  c.profilesDocument = AsrProfilesDocument(
    activeProfileId: profiles.first.id,
    profiles: profiles,
  );
  for (final profile in profiles) {
    c.profileCredentials[profile.id] = AsrProfileCredentialStatus.complete;
  }
  return c;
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

Future<_EditorController> _pumpScreen(
  WidgetTester tester, {
  required _EditorController controller,
  AppLocale locale = AppLocale.zh,
  Size size = const Size(720, 3600),
  double textScale = 1,
  bool disableAnimations = true,
  _StubModelStore? modelStore,
  _StubEngineService? engineService,
}) async {
  installSettingsSurfaceIsolation();
  addTearDown(clearSettingsSurfaceIsolation);
  final c = controller;
  addTearDown(c.dispose);
  final store = modelStore ?? _StubModelStore();
  final engine = engineService ?? _StubEngineService();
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
        theme: AppTheme.light,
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

Finder _dialogTextFields() => find.descendant(
  of: find.byKey(const ValueKey('settings-asr-profile-dialog')),
  matching: find.byType(TextField),
  skipOffstage: false,
);

String _fieldText(WidgetTester tester, Key key) =>
    tester.widget<TextField>(_textField(key)).controller!.text;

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

Future<void> _tapAdvancedHeader(WidgetTester tester) async {
  final l = lookupAppLocalizations(const Locale('zh'));
  final header = find.descendant(
    of: find.byKey(const ValueKey('settings-asr-advanced-toggle')),
    matching: find.text(l.settingsAsrAdvancedSettings),
  );
  expect(header, findsOneWidget, reason: 'advanced section header');
  await tester.ensureVisible(header);
  await tester.pump();
  await tester.tap(header);
  await tester.pumpAndSettle();
}

Future<void> _expandEditorAdvanced(WidgetTester tester) async {
  await _tapAdvancedHeader(tester);
}

Future<void> _showResult(WidgetTester tester) async {
  await _tapKey(tester, 'settings-asr-test');
  await tester.pump();
  expect(
    find.byKey(const ValueKey('settings-asr-test-result')),
    findsOneWidget,
    reason: 'a successful test shows its result',
  );
}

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

Future<void> _selectSegment(
  WidgetTester tester,
  String key,
  String label,
) async {
  final control = find.byKey(ValueKey(key));
  await tester.ensureVisible(control);
  await tester.pump();
  final segment = find.descendant(of: control, matching: find.text(label));
  expect(segment, findsOneWidget, reason: 'segment label $label');
  await tester.tap(segment);
  await tester.pumpAndSettle();
}

/// Shows a result, edits [fieldKey] to [firstValue] and expects the result to
/// vanish immediately; then edits the same field to [secondValue] while a test
/// is pending and expects the stale response to be dropped.
Future<void> _expectTextEditClearsAndStales(
  WidgetTester tester,
  _EditorController c,
  Key fieldKey,
  String firstValue,
  String secondValue,
) async {
  await _showResult(tester);
  await _enterField(tester, fieldKey, firstValue);
  expect(
    find.byKey(const ValueKey('settings-asr-test-result')),
    findsNothing,
    reason: 'editing $fieldKey clears the shown result immediately',
  );

  final gate = Completer<AsrTranscriptionTestResult>();
  c.testGate = gate;
  addTearDown(() {
    if (!gate.isCompleted) gate.complete(_successText('late'));
  });
  await _tapKey(tester, 'settings-asr-test');
  await _enterField(tester, fieldKey, secondValue);
  expect(
    _fieldText(tester, fieldKey),
    secondValue,
    reason: 'the edited field stays editable while a test is pending',
  );
  gate.complete(_successText('stale-$fieldKey'));
  c.testGate = null;
  await tester.pumpAndSettle();
  expect(
    find.byKey(const ValueKey('settings-asr-test-result')),
    findsNothing,
    reason: 'a response for an older edit version is dropped',
  );
  expect(
    c.lastGuardValue,
    isFalse,
    reason: 'the response guard reports the edited draft as stale',
  );
  expect(c.asrTestResponseGuard, isNull);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_asr_profile_editor_');
    // Initialize HotwordStore's static chain in the root zone so widget tests
    // running in FakeAsync never poison subsequent root-zone loads.
    await HotwordStore.load();
  });

  tearDownAll(() async {
    await HotwordStore.debugDrainPendingWrites();
    HotwordStore.debugResetForTesting();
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

  testWidgets(
    'replacing a non-empty key with another non-empty key clears the result immediately',
    (tester) async {
      final c = _controllerWith(<AsrProfile>[_openAiProfile()]);
      await _pumpScreen(tester, controller: c);
      await _openEditor(tester, 'p_groq001');

      await _enterField(tester, const ValueKey('settings-asr-api-key'), 'a');
      await _showResult(tester);
      await _enterField(tester, const ValueKey('settings-asr-api-key'), 'b');
      expect(
        find.byKey(const ValueKey('settings-asr-test-result')),
        findsNothing,
        reason: 'replacing a non-empty key clears the shown result',
      );
      expect(_fieldText(tester, const ValueKey('settings-asr-api-key')), 'b');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('every text and advanced edit clears the result', (tester) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    final c = _controllerWith(<AsrProfile>[
      _openAiProfile(),
      _doubaoProfile(),
      _lfasrProfile(),
    ]);
    await _pumpScreen(tester, controller: c);

    // OpenAI-compatible profile: label, model, base URL, language, chunk,
    // timeout.
    await _openEditor(tester, 'p_groq001');
    await _expandEditorAdvanced(tester);
    await _expectTextEditClearsAndStales(
      tester,
      c,
      const ValueKey('settings-asr-label'),
      'Renamed Groq',
      'Renamed Again',
    );
    await _expectTextEditClearsAndStales(
      tester,
      c,
      const ValueKey('settings-asr-model'),
      'edited-model',
      'edited-model-2',
    );
    await _expectTextEditClearsAndStales(
      tester,
      c,
      const ValueKey('settings-asr-base-url'),
      'https://api.example.com/v1',
      'https://api.example.com/v2',
    );
    await _expectTextEditClearsAndStales(
      tester,
      c,
      const ValueKey('settings-asr-language'),
      'zh',
      'en',
    );
    await _expectTextEditClearsAndStales(
      tester,
      c,
      const ValueKey('settings-asr-chunk-seconds'),
      '12',
      '15',
    );
    await _expectTextEditClearsAndStales(
      tester,
      c,
      const ValueKey('settings-asr-timeout-ms'),
      '30000',
      '45000',
    );
    await _tapKey(tester, 'settings-asr-dialog-close');

    // Doubao streaming profile: resource id, app id, access token.
    await _openEditor(tester, 'p_doubao1');
    await _expandEditorAdvanced(tester);
    await _expectTextEditClearsAndStales(
      tester,
      c,
      const ValueKey('settings-asr-option-resourceId'),
      'volc.seedasr.sauc.duration.v2',
      'volc.seedasr.sauc.duration.v3',
    );
    await _expectTextEditClearsAndStales(
      tester,
      c,
      const ValueKey('settings-asr-secret-app-id'),
      'app-id-edited',
      'app-id-edited-2',
    );
    await _expectTextEditClearsAndStales(
      tester,
      c,
      const ValueKey('settings-asr-secret-access-token'),
      'token-edited',
      'token-edited-2',
    );
    await _tapKey(tester, 'settings-asr-dialog-close');

    // iFlytek file transcription profile: api secret, fileMode option.
    await _openEditor(tester, 'p_lfasr1');
    await _expandEditorAdvanced(tester);
    await _expectTextEditClearsAndStales(
      tester,
      c,
      const ValueKey('settings-asr-secret-api-secret'),
      'secret-edited',
      'secret-edited-2',
    );
    await _showResult(tester);
    await _selectDropdown(
      tester,
      'settings-asr-option-fileMode',
      l.settingsAsrOptionFileModeIat,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-test-result')),
      findsNothing,
      reason: 'changing the file mode option clears the shown result',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('programmatic controls clear the result', (tester) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    final autoProfile = _openAiProfile(
      id: 'p_auto001',
      label: 'OpenAI Auto',
      baseUrl: 'https://api.openai.com',
      model: 'gpt-transcribe',
      mode: AsrMode.auto,
    );
    final c = _controllerWith(<AsrProfile>[
      _openAiProfile(),
      autoProfile,
      _doubaoProfile(),
    ]);
    await _pumpScreen(tester, controller: c);

    // Vendor preset switch: groq -> openai.
    await _openEditor(tester, 'p_groq001');
    await _showResult(tester);
    await _tapKey(tester, 'settings-asr-vendor');
    final openAiPreset = find.byKey(
      const ValueKey('settings-asr-preset-openai'),
    );
    expect(openAiPreset, findsOneWidget);
    await tester.tap(openAiPreset);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('settings-asr-test-result')),
      findsNothing,
      reason: 'switching the vendor preset clears the shown result',
    );
    expect(
      _fieldText(tester, const ValueKey('settings-asr-label')),
      l.settingsAsrProviderOpenAi,
    );
    await _tapKey(tester, 'settings-asr-dialog-close');

    // Protocol segmented control: openAi -> inference.
    await _openEditor(tester, 'p_groq001');
    await _expandEditorAdvanced(tester);
    await _showResult(tester);
    await _selectSegment(
      tester,
      'settings-asr-protocol',
      l.asrConfigProtocolInference,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-test-result')),
      findsNothing,
      reason: 'changing the protocol clears the shown result',
    );
    expect(find.byKey(const ValueKey('settings-asr-base-url')), findsOneWidget);
    await _tapKey(tester, 'settings-asr-dialog-close');

    // Mode segmented control: auto -> stream.
    await _openEditor(tester, 'p_auto001');
    await _expandEditorAdvanced(tester);
    await _showResult(tester);
    await _selectSegment(tester, 'settings-asr-mode', l.asrConfigModeStream);
    expect(
      find.byKey(const ValueKey('settings-asr-test-result')),
      findsNothing,
      reason: 'changing the mode clears the shown result',
    );
    expect(
      tester
          .widget<SegmentedButton<AsrMode>>(
            find.byKey(const ValueKey('settings-asr-mode')),
          )
          .selected,
      <AsrMode>{AsrMode.stream},
    );
    await _tapKey(tester, 'settings-asr-dialog-close');

    // No-auth switch.
    await _openEditor(tester, 'p_groq001');
    await _expandEditorAdvanced(tester);
    await _showResult(tester);
    await _tapKey(tester, 'settings-asr-option-authNone');
    expect(
      find.byKey(const ValueKey('settings-asr-test-result')),
      findsNothing,
      reason: 'toggling the no-auth switch clears the shown result',
    );
    expect(find.byKey(const ValueKey('settings-asr-api-key')), findsNothing);
    await _tapKey(tester, 'settings-asr-dialog-close');

    // fieldProfile option dropdown.
    await _openEditor(tester, 'p_groq001');
    await _expandEditorAdvanced(tester);
    await _showResult(tester);
    await _selectDropdown(
      tester,
      'settings-asr-option-fieldProfile',
      l.settingsAsrOptionFieldProfileMinimal,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-test-result')),
      findsNothing,
      reason: 'changing an option dropdown clears the shown result',
    );
    await _tapKey(tester, 'settings-asr-dialog-close');

    // authMode option dropdown on the Doubao streaming profile.
    await _openEditor(tester, 'p_doubao1');
    await _expandEditorAdvanced(tester);
    await _showResult(tester);
    await _selectDropdown(
      tester,
      'settings-asr-option-authMode',
      l.settingsAsrOptionAuthModeSingle,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-test-result')),
      findsNothing,
      reason: 'changing the auth mode option clears the shown result',
    );
    expect(find.byKey(const ValueKey('settings-asr-api-key')), findsOneWidget);
    await _tapKey(tester, 'settings-asr-dialog-close');

    // Clear saved key and its cancel.
    await _openEditor(tester, 'p_groq001');
    await _showResult(tester);
    await _tapKey(tester, 'settings-asr-clear-key');
    expect(
      find.byKey(const ValueKey('settings-asr-clear-key-pending')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-test-result')),
      findsNothing,
      reason: 'requesting the saved key clear clears the shown result',
    );
    await _showResult(tester);
    await _tapKey(tester, 'settings-asr-clear-key-cancel');
    expect(
      find.byKey(const ValueKey('settings-asr-clear-key')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('settings-asr-test-result')),
      findsNothing,
      reason: 'cancelling the saved key clear clears the shown result',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('visibility toggle keeps the result', (tester) async {
    final c = _controllerWith(<AsrProfile>[_openAiProfile()]);
    await _pumpScreen(tester, controller: c);
    await _openEditor(tester, 'p_groq001');
    await _showResult(tester);

    final keyField = _textField(const ValueKey('settings-asr-api-key'));
    expect(tester.widget<TextField>(keyField).obscureText, isTrue);
    await _tapKey(tester, 'settings-asr-api-key-visibility');
    expect(tester.widget<TextField>(keyField).obscureText, isFalse);
    expect(
      find.byKey(const ValueKey('settings-asr-test-result')),
      findsOneWidget,
      reason: 'the visibility toggle is not a draft edit',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a response arriving after an edit is dropped and a new test shows its own result',
    (tester) async {
      final c = _controllerWith(<AsrProfile>[_openAiProfile()]);
      await _pumpScreen(tester, controller: c);
      await _openEditor(tester, 'p_groq001');
      await _expandEditorAdvanced(tester);

      final edits = <(Key, String)>[
        (const ValueKey('settings-asr-model'), 'edited-model'),
        (const ValueKey('settings-asr-base-url'), 'https://api.example.com/v1'),
        (const ValueKey('settings-asr-api-key'), 'sk-edited-key'),
      ];

      for (var i = 0; i < edits.length; i++) {
        final (fieldKey, editedValue) = edits[i];
        final firstGate = Completer<AsrTranscriptionTestResult>();
        c.testGate = firstGate;
        addTearDown(() {
          if (!firstGate.isCompleted) firstGate.complete(_successText('late'));
        });
        await _tapKey(tester, 'settings-asr-test');
        expect(c.testCalls, i * 2 + 1, reason: 'first test for $fieldKey');
        await _enterField(tester, fieldKey, editedValue);
        expect(
          _fieldText(tester, fieldKey),
          editedValue,
          reason: 'the field stays editable while the test is pending',
        );
        expect(
          tester.widget<TextField>(_textField(fieldKey)).enabled,
          isNot(false),
          reason: 'text fields stay editable while testing',
        );
        firstGate.complete(_successText('stale-$i'));
        c.testGate = null;
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('settings-asr-test-result')),
          findsNothing,
          reason: 'a response for an earlier edit version is dropped',
        );
        expect(
          c.lastGuardValue,
          isFalse,
          reason: 'the stale response guard reports false',
        );
        expect(
          c.asrTestResponseGuard,
          isNull,
          reason: 'the guard is cleared after the call',
        );

        final secondGate = Completer<AsrTranscriptionTestResult>();
        c.testGate = secondGate;
        addTearDown(() {
          if (!secondGate.isCompleted) {
            secondGate.complete(_successText('late-$i-b'));
          }
        });
        await _tapKey(tester, 'settings-asr-test');
        expect(c.testCalls, i * 2 + 2);
        secondGate.complete(_successText('fresh-result-$i'));
        c.testGate = null;
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('settings-asr-test-result')),
          findsOneWidget,
          reason: 'a test without edits shows its own result',
        );
        expect(find.textContaining('fresh-result-$i'), findsOneWidget);
        expect(
          c.lastGuardValue,
          isTrue,
          reason: 'the current response guard reports true',
        );
        expect(
          c.asrTestResponseGuard,
          isNull,
          reason: 'the guard is cleared after the call',
        );
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'edits during a pending test never send the edited draft to testAsrProfile',
    (tester) async {
      final c = _controllerWith(<AsrProfile>[_openAiProfile()]);
      await _pumpScreen(tester, controller: c);
      await _openEditor(tester, 'p_groq001');

      final existingGate = Completer<AsrTranscriptionTestResult>();
      c.testGate = existingGate;
      addTearDown(() {
        if (!existingGate.isCompleted) existingGate.complete(_okResult);
      });
      await _tapKey(tester, 'settings-asr-test');
      await _enterField(
        tester,
        const ValueKey('settings-asr-model'),
        'edited-model',
      );
      expect(
        _fieldText(tester, const ValueKey('settings-asr-model')),
        'edited-model',
      );
      existingGate.complete(_successText('existing'));
      c.testGate = null;
      await tester.pumpAndSettle();
      expect(
        c.lastTestedProfile?.model,
        'whisper-large-v3-turbo',
        reason:
            'the existing profile test keeps the draft captured at tap time',
      );
      expect(c.lastTestedProfile?.baseUrl, 'https://api.groq.com/openai');
      expect(c.lastSavedProfile, isTrue);
      expect(
        c.lastGuardValue,
        isFalse,
        reason: 'the response guard reports the edited draft as stale',
      );
      await _tapKey(tester, 'settings-asr-dialog-close');

      // A new profile passes savedProfile: false while still sending the
      // tap-time draft.
      await _tapKey(tester, 'settings-asr-add');
      expect(
        find.byKey(const ValueKey('settings-asr-profile-dialog')),
        findsOneWidget,
      );
      final newGate = Completer<AsrTranscriptionTestResult>();
      c.testGate = newGate;
      addTearDown(() {
        if (!newGate.isCompleted) newGate.complete(_okResult);
      });
      await _tapKey(tester, 'settings-asr-test');
      await _enterField(
        tester,
        const ValueKey('settings-asr-model'),
        'new-edited-model',
      );
      expect(
        _fieldText(tester, const ValueKey('settings-asr-model')),
        'new-edited-model',
      );
      newGate.complete(_successText('new'));
      c.testGate = null;
      await tester.pumpAndSettle();
      expect(
        c.lastTestedProfile?.model,
        'gpt-transcribe',
        reason: 'the new profile test keeps the draft captured at tap time',
      );
      expect(c.lastSavedProfile, isFalse);
      expect(c.lastGuardValue, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'save in flight locks every input and keeps the tap-time values',
    (tester) async {
      final c = _controllerWith(<AsrProfile>[_openAiProfile()]);
      await _pumpScreen(tester, controller: c);
      await _openEditor(tester, 'p_groq001');
      await _expandEditorAdvanced(tester);

      await _enterField(
        tester,
        const ValueKey('settings-asr-label'),
        'Tap Label',
      );
      await _enterField(
        tester,
        const ValueKey('settings-asr-model'),
        'tap-model',
      );
      await _enterField(
        tester,
        const ValueKey('settings-asr-api-key'),
        'sk-tap-key',
      );
      await _enterField(
        tester,
        const ValueKey('settings-asr-base-url'),
        'https://tap.example/v1',
      );
      await _enterField(tester, const ValueKey('settings-asr-language'), 'zh');
      await _enterField(
        tester,
        const ValueKey('settings-asr-chunk-seconds'),
        '12',
      );
      await _enterField(
        tester,
        const ValueKey('settings-asr-timeout-ms'),
        '30000',
      );

      final gate = Completer<void>();
      c.saveGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      await _tapKey(tester, 'settings-asr-save');
      expect(c.saveCalls, 1);
      expect(
        find.byKey(const ValueKey('settings-asr-profile-dialog')),
        findsOneWidget,
      );

      final fields = _dialogTextFields();
      expect(fields, findsNWidgets(7));
      for (final field in tester.widgetList<TextField>(fields)) {
        expect(
          field.enabled,
          isFalse,
          reason: 'every text field is locked while saving',
        );
      }
      expect(
        tester
            .widget<IconButton>(
              find.byKey(const ValueKey('settings-asr-api-key-visibility')),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<DropdownButton<String>>(
              find.byKey(const ValueKey('settings-asr-vendor')),
            )
            .onChanged,
        isNull,
      );
      expect(
        tester
            .widget<DropdownButton<String>>(
              find.byKey(
                const ValueKey('settings-asr-option-fieldProfile'),
                skipOffstage: false,
              ),
            )
            .onChanged,
        isNull,
      );
      expect(
        tester
            .widget<SegmentedButton<AsrApiProtocol>>(
              find.byKey(
                const ValueKey('settings-asr-protocol'),
                skipOffstage: false,
              ),
            )
            .onSelectionChanged,
        isNull,
      );
      expect(
        tester
            .widget<SegmentedButton<AsrMode>>(
              find.byKey(
                const ValueKey('settings-asr-mode'),
                skipOffstage: false,
              ),
            )
            .onSelectionChanged,
        isNull,
      );
      expect(
        tester
            .widget<SwitchListTile>(
              find.byKey(
                const ValueKey('settings-asr-option-authNone'),
                skipOffstage: false,
              ),
            )
            .onChanged,
        isNull,
      );
      expect(
        tester
            .widget<IconButton>(
              find.byKey(const ValueKey('settings-asr-dialog-close')),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<ButtonStyleButton>(
              find.byKey(const ValueKey('settings-asr-test')),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<ButtonStyleButton>(
              find.byKey(const ValueKey('settings-asr-save')),
            )
            .onPressed,
        isNull,
      );

      // Typing into a locked field does not change the text held at tap time.
      await _enterField(
        tester,
        const ValueKey('settings-asr-label'),
        'changed-label',
      );
      await _enterField(
        tester,
        const ValueKey('settings-asr-model'),
        'changed-model',
      );
      await _enterField(
        tester,
        const ValueKey('settings-asr-api-key'),
        'sk-changed',
      );
      await _enterField(
        tester,
        const ValueKey('settings-asr-base-url'),
        'https://changed.example/v1',
      );
      await _enterField(tester, const ValueKey('settings-asr-language'), 'en');
      await _enterField(
        tester,
        const ValueKey('settings-asr-chunk-seconds'),
        '20',
      );
      await _enterField(
        tester,
        const ValueKey('settings-asr-timeout-ms'),
        '60000',
      );
      expect(
        _fieldText(tester, const ValueKey('settings-asr-label')),
        'Tap Label',
      );
      expect(
        _fieldText(tester, const ValueKey('settings-asr-model')),
        'tap-model',
      );
      expect(
        _fieldText(tester, const ValueKey('settings-asr-api-key')),
        'sk-tap-key',
      );
      expect(
        _fieldText(tester, const ValueKey('settings-asr-base-url')),
        'https://tap.example/v1',
      );
      expect(_fieldText(tester, const ValueKey('settings-asr-language')), 'zh');
      expect(
        _fieldText(tester, const ValueKey('settings-asr-chunk-seconds')),
        '12',
      );
      expect(
        _fieldText(tester, const ValueKey('settings-asr-timeout-ms')),
        '30000',
      );

      gate.complete();
      c.saveGate = null;
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('settings-asr-profile-dialog')),
        findsNothing,
      );
      expect(c.savedProfiles, hasLength(1));
      final saved = c.savedProfiles.single;
      expect(saved.label, 'Tap Label');
      expect(saved.model, 'tap-model');
      expect(saved.baseUrl, 'https://tap.example/v1');
      expect(saved.language, 'zh');
      expect(saved.chunkSeconds, 12);
      expect(saved.timeoutMs, 30000);
      expect(c.lastSaveSecretFields?.apiKey, 'sk-tap-key');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('clear saved key actions are disabled while saving', (
    tester,
  ) async {
    final c = _controllerWith(<AsrProfile>[_openAiProfile()]);
    await _pumpScreen(tester, controller: c);
    await _openEditor(tester, 'p_groq001');
    expect(
      find.byKey(const ValueKey('settings-asr-clear-key')),
      findsOneWidget,
    );

    final firstGate = Completer<void>();
    c.saveGate = firstGate;
    addTearDown(() {
      if (!firstGate.isCompleted) firstGate.complete();
    });
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    await _tapKey(tester, 'settings-asr-save');
    expect(c.saveCalls, 1);
    final clear = find.byKey(const ValueKey('settings-asr-clear-key'));
    expect(clear, findsOneWidget);
    expect(
      tester.widget<TextButton>(clear).onPressed,
      isNull,
      reason: 'clear saved key is disabled while saving',
    );
    firstGate.complete();
    c.saveGate = null;
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('settings-asr-profile-dialog')),
      findsNothing,
    );

    // Cancel of a pending clear is also disabled while saving.
    await _openEditor(tester, 'p_groq001');
    await _tapKey(tester, 'settings-asr-clear-key');
    final cancel = find.byKey(const ValueKey('settings-asr-clear-key-cancel'));
    expect(cancel, findsOneWidget);
    final secondGate = Completer<void>();
    c.saveGate = secondGate;
    addTearDown(() {
      if (!secondGate.isCompleted) secondGate.complete();
    });
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    await _tapKey(tester, 'settings-asr-save');
    expect(c.saveCalls, 2);
    expect(cancel, findsOneWidget);
    expect(
      tester.widget<TextButton>(cancel).onPressed,
      isNull,
      reason: 'clear saved key cancel is disabled while saving',
    );
    secondGate.complete();
    c.saveGate = null;
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('settings-asr-profile-dialog')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('failing save re-enables fields and keeps the text', (
    tester,
  ) async {
    final c = _controllerWith(<AsrProfile>[_openAiProfile()]);
    c.failSave = true;
    await _pumpScreen(tester, controller: c);
    await _openEditor(tester, 'p_groq001');
    await _enterField(
      tester,
      const ValueKey('settings-asr-label'),
      'Before Failure',
    );
    await _enterField(
      tester,
      const ValueKey('settings-asr-model'),
      'before-model',
    );
    await _enterField(
      tester,
      const ValueKey('settings-asr-api-key'),
      'sk-before',
    );

    final gate = Completer<void>();
    c.saveGate = gate;
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    await _tapKey(tester, 'settings-asr-save');
    expect(c.saveCalls, 1);
    for (final field in tester.widgetList<TextField>(_dialogTextFields())) {
      expect(
        field.enabled,
        isFalse,
        reason: 'fields are locked while the save is pending',
      );
    }
    await _enterField(
      tester,
      const ValueKey('settings-asr-label'),
      'Changed While Saving',
    );
    expect(
      _fieldText(tester, const ValueKey('settings-asr-label')),
      'Before Failure',
    );

    gate.complete();
    c.saveGate = null;
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('settings-asr-profile-dialog')),
      findsOneWidget,
      reason: 'a failed save keeps the dialog open',
    );
    expect(c.savedProfiles, isEmpty);
    for (final field in tester.widgetList<TextField>(_dialogTextFields())) {
      expect(
        field.enabled,
        isNot(false),
        reason: 'fields are editable again after a failed save',
      );
    }
    expect(
      _fieldText(tester, const ValueKey('settings-asr-label')),
      'Before Failure',
    );
    expect(
      _fieldText(tester, const ValueKey('settings-asr-model')),
      'before-model',
    );
    expect(
      _fieldText(tester, const ValueKey('settings-asr-api-key')),
      'sk-before',
    );

    // Tapping the re-enabled field first lets a new text entry through.
    final labelField = _textField(const ValueKey('settings-asr-label'));
    await tester.tap(labelField);
    await tester.pump();
    await _enterField(
      tester,
      const ValueKey('settings-asr-label'),
      'After Failure',
    );
    expect(
      _fieldText(tester, const ValueKey('settings-asr-label')),
      'After Failure',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('advanced tile stays usable while saving', (tester) async {
    final c = _controllerWith(<AsrProfile>[_openAiProfile()]);
    await _pumpScreen(tester, controller: c);
    await _openEditor(tester, 'p_groq001');
    expect(
      find.byKey(const ValueKey('settings-asr-language')),
      findsNothing,
      reason: 'advanced fields are collapsed at first',
    );

    final gate = Completer<void>();
    c.saveGate = gate;
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    await _tapKey(tester, 'settings-asr-save');
    expect(c.saveCalls, 1);

    await _tapAdvancedHeader(tester);
    expect(
      find.byKey(const ValueKey('settings-asr-language')),
      findsOneWidget,
      reason: 'the advanced section expands while a save is in flight',
    );
    await _tapAdvancedHeader(tester);
    expect(
      find.byKey(const ValueKey('settings-asr-language')),
      findsNothing,
      reason: 'the advanced section collapses while a save is in flight',
    );

    gate.complete();
    c.saveGate = null;
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('settings-asr-profile-dialog')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'unchanged form shows its result and passes the saved draft with savedProfile true',
    (tester) async {
      final saved = _openAiProfile();
      final c = _controllerWith(<AsrProfile>[saved]);
      await _pumpScreen(tester, controller: c);
      await _openEditor(tester, 'p_groq001');

      await _showResult(tester);
      expect(c.testCalls, 1);
      expect(
        c.testedProfiles.single,
        saved,
        reason: 'the unchanged editor form tests the saved configuration',
      );
      expect(c.lastSavedProfile, isTrue);
      expect(
        c.lastGuardValue,
        isTrue,
        reason: 'the response guard is current for an unchanged form',
      );
      expect(c.asrTestResponseGuard, isNull);
      expect(
        find.byKey(const ValueKey('settings-asr-test-result')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
