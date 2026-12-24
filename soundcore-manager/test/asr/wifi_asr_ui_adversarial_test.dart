// Adversarial regression coverage for Wi-Fi export session isolation, ASR
// credential/settings failure paths and recording-detail UI state scoping.
//
// Every check is offline and deterministic: loopback fakes use port 0, real
// device operations are never invoked, and all files live under an isolated
// test root.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/audio_input_service.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/platform/diagnostics_export.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:anker_recorder/state/asr_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/widgets/inline_player.dart';
import 'package:anker_recorder/wifi/wifi_auto_join.dart';
import 'package:anker_recorder/wifi/wifi_export_error.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';
import '../support/fake_ble_service_base.dart';
import '../support/settings_surface_isolation.dart';

late AppTestRoot _root;
late File _settingsFile;
late File _journalFile;
late File _appKeyFile;
int _testIndex = 0;

const ValueKey<String> _asrUrlKey = ValueKey('settings-asr-base-url');
const ValueKey<String> _asrApiKeyKey = ValueKey('settings-asr-api-key');
const ValueKey<String> _asrSaveKey = ValueKey('settings-asr-save');
const ValueKey<String> _asrTestKey = ValueKey('settings-asr-test');
const ValueKey<String> _asrChunkKey = ValueKey('settings-asr-chunk-seconds');

const String _legalKey = 'sk-legal_123.abc-XYZ~+/=';
const String _headMarker = 'DIAGHEAD';
const String _tailMarker = 'DIAGTAIL';

Future<Object?> _captureError(Future<void> Function() action) async {
  try {
    await action();
    return null;
  } catch (error) {
    return error;
  }
}

void _expectSanitized(String text, Iterable<String> markers) {
  for (final marker in markers) {
    expect(text, isNot(contains(marker)), reason: 'leaked "$marker"');
  }
  expect(text, isNot(contains('Bearer')), reason: 'leaked Bearer scheme');
  expect(
    text,
    isNot(contains('FormatException')),
    reason: 'leaked raw FormatException',
  );
  expect(
    text,
    isNot(contains('Invalid HTTP header field value')),
    reason: 'leaked raw header validation message',
  );
  expect(text, isNot(contains('sk-')), reason: 'leaked key prefix');
}

void _expectDiagnosticsRedacted(String text, Iterable<String> markers) {
  for (final marker in markers) {
    expect(text, isNot(contains(marker)), reason: 'leaked "$marker"');
  }
  expect(text, isNot(contains('Bearer')), reason: 'raw Bearer leaked');
  expect(text, isNot(contains('sk-')), reason: 'raw key prefix leaked');
  expect(
    text,
    isNot(contains('Invalid HTTP header field value: "')),
    reason: 'raw JSON header value leaked',
  );
  expect(
    text,
    isNot(contains('Invalid HTTP header field value: \\"')),
    reason: 'raw escaped header value leaked',
  );
  expect(text, isNot(contains('^')), reason: 'caret source line leaked');
}

Future<String> _realHeaderFormatException(String key) async {
  final server = await FakeAsrServer.start();
  final client = HttpClient();
  try {
    final request = await client.openUrl(
      'GET',
      Uri.parse('${server.baseUrl}/health'),
    );
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $key');
    fail('expected HttpHeaders.set to reject key containing control chars');
  } on FormatException catch (error) {
    return error.toString();
  } finally {
    client.close(force: true);
    await server.close();
  }
}

Future<void> _deleteFileQuiet(File file) async {
  for (final candidate in [file, File('${file.path}.tmp')]) {
    try {
      if (await candidate.exists()) await candidate.delete();
    } catch (_) {}
  }
}

Future<void> _deleteDirectoryQuiet(Directory dir) async {
  try {
    if (await dir.exists()) await dir.delete(recursive: true);
  } catch (_) {}
}

Future<void> _cleanupBetweenTests() async {
  try {
    await AppSettingsStore.debugDrainPendingWrites().timeout(
      const Duration(seconds: 2),
    );
  } catch (_) {}
  try {
    await AsrSettingsStore.debugDrainPendingWrites().timeout(
      const Duration(seconds: 2),
    );
  } catch (_) {}
  await _deleteFileQuiet(_settingsFile);
  await _deleteFileQuiet(_journalFile);
  await _deleteFileQuiet(_appKeyFile);
  await _deleteFileQuiet(
    File(p.join(_root.root.path, AppPaths.appDirName, 'take_identity_$_testIndex.json')),
  );
  for (final name in [
    'take_identity.json',
    'wifi_export_journal.json',
    'asr_settings.json',
    'asr_profiles.json',
    'asr_profiles.json.tmp',
    'asr_profiles.json.corrupt',
    'asr_secret_save.json',
  ]) {
    await _deleteFileQuiet(
      File(p.join(_root.root.path, AppPaths.appDirName, name)),
    );
  }
  await _deleteDirectoryQuiet(_root.exportsDir);
  await _deleteDirectoryQuiet(Directory(p.join(_root.root.path, 'Library')));
}

/// Disk-backed settings saver with deterministic gates and failure injection.
class _DiskAsr {
  _DiskAsr(this.disk);

  AsrSettings disk;
  final List<AsrSettings> saved = <AsrSettings>[];
  final Map<int, Completer<void>> gates = <int, Completer<void>>{};
  final Set<int> failOn = <int>{};
  int started = 0;
  int active = 0;
  int maxActive = 0;

  Future<AsrSettings> load() async => disk;

  Future<void> save(AsrSettings next) async {
    final call = ++started;
    active++;
    if (active > maxActive) maxActive = active;
    try {
      final gate = gates[call];
      if (gate != null) await gate.future;
      if (failOn.contains(call)) {
        throw StateError('settings write failed');
      }
      disk = next;
      saved.add(next);
    } finally {
      active--;
    }
  }

  void releaseAll() {
    for (final gate in gates.values) {
      if (!gate.isCompleted) gate.complete();
    }
  }
}

Future<void> _settleSaves(_DiskAsr disk) async {
  for (var i = 0; i < 20; i++) {
    await pumpEventQueue(times: 10);
    if (disk.active == 0) {
      await pumpEventQueue(times: 10);
      if (disk.active == 0) return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

class _AsrUiController extends RecorderController {
  _AsrUiController({bool initialEnabled = false})
    : super(loadPersistedState: false) {
    asrEnabled = initialEnabled;
    profilesDocument = AsrProfilesDocument(
      activeProfileId: _profileId,
      profiles: <AsrProfile>[_savedProfile],
    );
  }

  static const String _profileId = 'p_ui00001';
  static final AsrProfile _savedProfile = AsrProfile(
    id: _profileId,
    label: 'UI test',
    provider: AsrProviderIds.openAi,
    baseUrl: 'https://asr.example/v1',
    model: 'test-model',
    mode: AsrMode.batch,
    options: const <String, Object?>{'fieldProfile': 'openai'},
    secretRef: 'memory:$_profileId',
  );

  AsrProfilesDocument profilesDocument = AsrProfilesDocument.empty;
  Completer<void>? saveGate;
  final List<bool> toggleValues = <bool>[];
  final List<
    ({
      AsrProfile profile,
      AsrSecretBundle? secretFields,
      bool clearSecret,
    })
  >
  saveCalls =
      <
        ({
          AsrProfile profile,
          AsrSecretBundle? secretFields,
          bool clearSecret,
        })
      >[];
  final List<
    ({
      String baseUrl,
      String model,
      String language,
      int timeoutMs,
      String? apiKey,
    })
  >
  testCalls =
      <
        ({
          String baseUrl,
          String model,
          String language,
          int timeoutMs,
          String? apiKey,
        })
      >[];

  @override
  List<AsrProfile> get asrProfiles => profilesDocument.profiles;

  @override
  String? get activeAsrProfileId => profilesDocument.activeProfileId;

  @override
  Future<AsrProfilesDocument> loadAsrProfiles() async => profilesDocument;

  @override
  AsrProfileCredentialStatus asrProfileCredentialStatusFor(String profileId) =>
      AsrProfileCredentialStatus.complete;

  @override
  Future<AsrProfileSaveResult> saveAsrProfile({
    required AsrProfile profile,
    AsrSecretBundle? secretFields,
    bool clearSecret = false,
  }) async {
    saveCalls.add((
      profile: profile,
      secretFields: secretFields,
      clearSecret: clearSecret,
    ));
    final gate = saveGate;
    if (gate != null) await gate.future;
    final saved = profile.copyWith(
      secretRef: (secretFields != null && secretFields.isNotEmpty)
          ? 'memory:${profile.id}'
          : (clearSecret ? null : profile.secretRef),
    );
    profilesDocument = profilesDocument.copyWith(
      profiles: <AsrProfile>[
        for (final existing in profilesDocument.profiles)
          if (existing.id == saved.id) saved else existing,
        if (profilesDocument.profileById(saved.id) == null) saved,
      ],
    );
    notifyListeners();
    return AsrProfileSaveResult.ok(
      message: '已保存。',
      document: profilesDocument,
      profile: saved,
    );
  }

  @override
  Future<AsrProfileSaveResult> saveAsrProfileAndActivate({
    required AsrProfile profile,
    AsrSecretBundle? secretFields,
    bool clearSecret = false,
  }) async {
    final result = await saveAsrProfile(
      profile: profile,
      secretFields: secretFields,
      clearSecret: clearSecret,
    );
    if (!result.ok) return result;
    profilesDocument = profilesDocument.copyWith(activeProfileId: profile.id);
    notifyListeners();
    return result;
  }

  @override
  Future<void> setAsrEnabled(bool value) async {
    toggleValues.add(value);
    asrEnabled = value;
    notifyListeners();
  }

  @override
  Future<AsrTranscriptionTestResult> testAsrProfile(
    AsrProfile profile, {
    AsrSecretBundle? secretFields,
    bool savedProfile = true,
  }) async {
    testCalls.add((
      baseUrl: profile.baseUrl,
      model: profile.model,
      language: profile.language,
      timeoutMs: profile.timeoutMs,
      apiKey: secretFields?.apiKey,
    ));
    return const AsrTranscriptionTestResult(
      kind: AsrTranscriptionTestKind.success,
      message: '实测成功',
      text: 'example text',
    );
  }

  @override
  Future<AsrTranscriptionTestResult> testAsrTranscription({
    required String baseUrl,
    required String model,
    required String language,
    required int timeoutMs,
    String? apiKey,
    AsrApiProtocol protocol = AsrApiProtocol.openAi,
  }) async {
    testCalls.add((
      baseUrl: baseUrl,
      model: model,
      language: language,
      timeoutMs: timeoutMs,
      apiKey: apiKey,
    ));
    return const AsrTranscriptionTestResult(
      kind: AsrTranscriptionTestKind.success,
      message: '实测成功',
      text: 'example text',
    );
  }
}

Finder _textFieldIn(Key key) => find.descendant(
  of: find.byKey(key),
  matching: find.byType(TextField),
);

String _snackBarText(WidgetTester tester) {
  final finder = find.descendant(
    of: find.byType(SnackBar),
    matching: find.byType(Text),
  );
  return tester
      .widgetList<Text>(finder)
      .map((widget) => widget.data ?? '')
      .join(' ');
}

Future<_AsrUiController> _pumpAsrSettings(
  WidgetTester tester, {
  bool asrEnabled = false,
}) async {
  final controller = _AsrUiController(initialEnabled: asrEnabled);
  addTearDown(controller.dispose);
  tester.view.physicalSize = const Size(720, 3200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: controller,
      child: MaterialApp(
        theme: AppTheme.light,
        home: SettingsScreen(key: UniqueKey()),
      ),
    ),
  );
  const editKey = ValueKey('settings-asr-profile-edit-p_ui00001');
  for (var i = 0; i < 40 && find.byKey(editKey).evaluate().isEmpty; i++) {
    await tester.pump(const Duration(milliseconds: 5));
  }
  expect(find.byKey(editKey), findsOneWidget);
  await tester.ensureVisible(find.byKey(editKey));
  await tester.pump();
  await tester.tap(find.byKey(editKey));
  await tester.pumpAndSettle();
  expect(
    find.byKey(const ValueKey('settings-asr-profile-dialog')),
    findsOneWidget,
  );
  expect(find.byKey(_asrUrlKey), findsOneWidget);
  expect(find.byKey(_asrApiKeyKey), findsOneWidget);
  return controller;
}

Future<void> _expandEditorAdvanced(WidgetTester tester) async {
  final toggle = find.byKey(const ValueKey('settings-asr-advanced-toggle'));
  await tester.ensureVisible(toggle);
  await tester.pump();
  await tester.tap(toggle);
  await tester.pumpAndSettle();
}

File _writeLocalWav(String name) {
  final file = File(p.join(_root.root.path, name));
  file.writeAsBytesSync(buildWav16k(List<int>.filled(1600 * 2, 0)));
  return file;
}

RecordingHttpClient _okAsrHttpClient() => RecordingHttpClient(
  onGet: (uri, bearer) async => AsrHttpResult(
    statusCode: 200,
    body: Uint8List.fromList(utf8.encode('{"ok":true}')),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_asr_ui_adv_');
    _settingsFile = File(
      p.join(_root.root.path, AppPaths.appDirName, 'asr_settings.json'),
    );
    _journalFile = File(
      p.join(_root.root.path, AppPaths.appDirName, 'asr_secret_save.json'),
    );
    _appKeyFile = File(
      p.join(
        _root.root.path,
        AppPaths.appDirName,
        FileAsrSecretStore.keyFileName,
      ),
    );
    AsrSettingsStore.debugFileOverride = _settingsFile;
    AsrSecretSaveJournal.debugFileOverride = _journalFile;
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AsrSettingsStore.debugFileOverride = null;
    AsrSecretSaveJournal.debugFileOverride = null;
    AppSettingsStore.debugFileOverride = null;
    TakeIdentityStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    installSettingsSurfaceIsolation();
    _testIndex++;
    TakeIdentityStore.debugFileOverride = File(
      p.join(
        _root.root.path,
        AppPaths.appDirName,
        'take_identity_$_testIndex.json',
      ),
    );
    await _cleanupBetweenTests();
  });

  tearDown(() async {
    clearSettingsSurfaceIsolation();
    await _cleanupBetweenTests();
  });

  group('ASR credential validation and leak prevention', () {
    test('HTTP transport rejects unsafe bearer keys before sending a request', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      final client = AsrHttpClient();
      addTearDown(client.close);
      final cases = <String, List<String>>{
        'sk-$_headMarker\n$_tailMarker': [_headMarker, _tailMarker],
        'sk-$_headMarker\r$_tailMarker': [_headMarker, _tailMarker],
        'sk-NUL\x00TAIL': ['NUL', 'TAIL'],
        'sk-中文MARK': ['中文', 'MARK'],
        'sk-emoji-😀': ['😀'],
      };
      for (final entry in cases.entries) {
        final error = await _captureError(() async {
          await client.get(
            Uri.parse('${server.baseUrl}/health'),
            bearer: entry.key,
          );
        });
        expect(
          error,
          isA<AsrTransportException>(),
          reason: 'GET with unsafe key ${entry.value} must be classified safely',
        );
        final transportError = error! as AsrTransportException;
        _expectSanitized(
          '${transportError.message}\n$transportError',
          entry.value,
        );
        expect(
          transportError.message,
          matches(RegExp(r'API Key|密钥|Key', caseSensitive: false)),
        );

        final uploadError = await _captureError(() async {
          await client.transcribeWav(
            Uri.parse('${server.baseUrl}/v1/audio/transcriptions'),
            wavBytes: const <int>[1, 2, 3, 4],
            bearer: entry.key,
            model: 'test-model',
            language: 'zh',
          );
        });
        expect(
          uploadError,
          isA<AsrTransportException>(),
          reason: 'upload with unsafe key ${entry.value} must be classified safely',
        );
        final uploadTransport = uploadError! as AsrTransportException;
        _expectSanitized(
          '${uploadTransport.message}\n$uploadTransport',
          entry.value,
        );
        expect(
          uploadTransport.message,
          matches(RegExp(r'API Key|密钥|Key', caseSensitive: false)),
        );
      }
      expect(server.requests, isEmpty);
      expect(server.transcriptionRequests, isZero);
    });

    test('WebSocket handshake and probe reject unsafe bearer keys safely', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      final badKey = 'sk-$_headMarker\n$_tailMarker';
      final uri = Uri.parse('${server.wsBaseUrl}/v1/stream');

      final connectError = await _captureError(() async {
        final connection = await AsrWebSocketConnection.connect(
          uri,
          bearer: badKey,
          timeout: const Duration(seconds: 2),
        );
        await connection.close();
      });
      expect(
        connectError,
        isA<AsrTransportException>(),
        reason: 'unsafe key must fail as a classified error',
      );
      final connectTransport = connectError! as AsrTransportException;
      _expectSanitized(
        '${connectTransport.message}\n$connectTransport',
        [_headMarker, _tailMarker],
      );
      expect(
        connectTransport.message,
        matches(RegExp(r'API Key|密钥|Key', caseSensitive: false)),
      );

      final probeError = await _captureError(() async {
        await probeAsrWebSocket(
          uri,
          bearer: badKey,
          timeout: const Duration(seconds: 2),
        );
      });
      expect(
        probeError,
        isA<AsrTransportException>(),
        reason: 'probe must fail as a classified error',
      );
      final probeTransport = probeError! as AsrTransportException;
      _expectSanitized(
        '${probeTransport.message}\n$probeTransport',
        [_headMarker, _tailMarker],
      );
      expect(server.streamAttempts, 0);
    });

    test('legal visible-ASCII bearer keys remain intact on HTTP and WebSocket', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      final client = AsrHttpClient();
      addTearDown(client.close);

      final result = await client.transcribeWav(
        Uri.parse('${server.baseUrl}/v1/audio/transcriptions'),
        wavBytes: const <int>[1, 2, 3, 4],
        bearer: _legalKey,
        model: 'test-model',
        language: 'zh',
      );
      expect(result, '默认转写');
      expect(server.batches.single.authorization, 'Bearer $_legalKey');

      await probeAsrWebSocket(
        Uri.parse('${server.wsBaseUrl}/v1/stream'),
        bearer: _legalKey,
        timeout: const Duration(seconds: 2),
      );
      expect(server.streamAttempts, 1);
      expect(server.streams.single.authorization, 'Bearer $_legalKey');
    });

    test('saving settings rejects API keys with header-breaking characters', () async {
      const invalidKeys = <String, List<String>>{
        'sk-LINEHEAD\nLINETAIL': ['LINEHEAD', 'LINETAIL'],
        'sk-CRHEAD\rCRTAIL': ['CRHEAD', 'CRTAIL'],
        'sk-NUL\x00TAIL': ['NUL', 'TAIL'],
        'sk-DEL\x7fTAIL': ['DEL'],
        'sk-SPACE HEAD': ['SPACE', 'HEAD'],
        'sk-TAB\tHEAD': ['TAB', 'HEAD'],
        'sk-中文LEAK': ['中文', 'LEAK'],
        'sk-EMOJI-😀': ['😀'],
      };
      for (final entry in invalidKeys.entries) {
        await _deleteFileQuiet(_journalFile);
        final disk = _DiskAsr(const AsrSettings());
        final store = RecordingSecretStore(
          backendValue: AsrSecretBackend.memory,
          initial: null,
        );
        final service = AsrService.forTesting(
          settingsLoader: disk.load,
          settingsSaver: disk.save,
          secretStore: store,
          pcmPort: 0,
          logSink: (_) {},
        );
        final result = await service.applySettings(
          const AsrSettings(
            enabled: true,
            baseUrl: 'https://asr.example/v1',
            apiKeyRef: AsrSettings.apiKeyRefMemory,
            model: 'test-model',
            mode: AsrMode.batch,
          ),
          apiKey: entry.key,
        );
        expect(
          result.ok,
          isFalse,
          reason: 'unsafe key ${entry.value} must be rejected',
        );
        expect(
          disk.started,
          0,
          reason: 'unsafe key must not reach settingsSaver',
        );
        expect(
          store.writeCalls,
          0,
          reason: 'unsafe key must not reach the secret store',
        );
        expect(
          await _journalFile.exists(),
          isFalse,
          reason: 'rejected save must not create a journal marker',
        );
        expect(service.settings.baseUrl, isEmpty);
        expect(service.settings.enabled, isFalse);
        expect(
          result.message,
          matches(RegExp(r'API Key|密钥|Key', caseSensitive: false)),
        );
        _expectSanitized('${result.message}\n${service.healthDetail.value ?? ''}', entry.value);
        await service.dispose();
      }
    });

    test('saving settings accepts a trimmed legal key', () async {
      final disk = _DiskAsr(const AsrSettings());
      final store = RecordingSecretStore(
        backendValue: AsrSecretBackend.memory,
        initial: null,
      );
      final service = AsrService.forTesting(
        settingsLoader: disk.load,
        settingsSaver: disk.save,
        secretStore: store,
        pcmPort: 0,
        logSink: (_) {},
      );
      final result = await service.applySettings(
        const AsrSettings(
          enabled: true,
          baseUrl: 'https://asr.example/v1',
          apiKeyRef: AsrSettings.apiKeyRefMemory,
          mode: AsrMode.batch,
        ),
        apiKey: '  $_legalKey  ',
      );
      expect(result.ok, isTrue, reason: result.message);
      expect(store.written, [_legalKey]);
      expect(service.settings.enabled, isTrue);
      expect(service.settings.baseUrl, 'https://asr.example/v1');
      await service.dispose();
    });

    test('stored unsafe keys are sanitized on probe, local open and start', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      final settings = AsrSettings(
        enabled: true,
        baseUrl: server.baseUrl,
        apiKeyRef: AsrSettings.apiKeyRefMemory,
        model: 'test-model',
        mode: AsrMode.batch,
      );
      const badKey = 'sk-$_headMarker\n$_tailMarker';

      final probeLogs = <String>[];
      final probeService = AsrService.forTesting(
        settingsLoader: () async => settings,
        settingsSaver: (_) async {},
        secretStore: RecordingSecretStore(
          backendValue: AsrSecretBackend.memory,
          initial: badKey,
        ),
        pcmPort: 0,
        logSink: probeLogs.add,
      );
      final availability = await probeService.probe();
      expect(availability.available, isFalse);
      final detail = probeService.healthDetail.value ?? '';
      _expectSanitized(
        '${availability.reason ?? ''}\n$detail\n${probeLogs.join('\n')}',
        [_headMarker, _tailMarker],
      );
      expect(
        detail,
        matches(RegExp(r'API Key|密钥|Key', caseSensitive: false)),
      );
      final open = await probeService.openLocalTranscription();
      expect(open.isReady, isFalse);
      _expectSanitized(
        '${open.unavailableReason ?? ''}\n${probeLogs.join('\n')}',
        [_headMarker, _tailMarker],
      );
      expect(
        open.unavailableReason ?? '',
        matches(RegExp(r'API Key|密钥|Key', caseSensitive: false)),
      );
      await probeService.dispose();

      final startLogs = <String>[];
      final startService = AsrService.forTesting(
        settingsLoader: () async => settings,
        settingsSaver: (_) async {},
        secretStore: RecordingSecretStore(
          backendValue: AsrSecretBackend.memory,
          initial: badKey,
        ),
        pcmPort: 0,
        logSink: startLogs.add,
      );
      addTearDown(startService.dispose);
      startService.start();
      await waitUntil(
        () => startService.health.value != AsrServiceHealth.starting,
        timeout: const Duration(seconds: 5),
        reason: 'start settles',
      );
      final startDetail = startService.healthDetail.value ?? '';
      _expectSanitized('$startDetail\n${startLogs.join('\n')}', [
        _headMarker,
        _tailMarker,
      ]);
      expect(startService.health.value, isNot(AsrServiceHealth.ready));
      expect(
        startDetail,
        matches(RegExp(r'API Key|密钥|Key', caseSensitive: false)),
      );
      await startService.stop();
      expect(server.requests, isEmpty);
    });

    test('stored and form unsafe keys are rejected by the transcription test', () async {
      const badKey = 'sk-中文-$_headMarker';
      final client = RecordingHttpClient(
        onTranscribe: (uri, wav, bearer, model, language) async =>
            'unexpected success',
        onGet: (uri, bearer) async => AsrHttpResult(
          statusCode: 200,
          body: Uint8List.fromList(utf8.encode('{}')),
        ),
      );
      final logs = <String>[];
      final service = AsrService.forTesting(
        settingsLoader: () async => const AsrSettings(
          baseUrl: 'https://asr.example/v1',
          apiKeyRef: AsrSettings.apiKeyRefMemory,
          mode: AsrMode.batch,
        ),
        settingsSaver: (_) async {},
        secretStore: RecordingSecretStore(
          backendValue: AsrSecretBackend.memory,
          initial: badKey,
        ),
        httpClient: client,
        pcmPort: 0,
        logSink: logs.add,
      );
      addTearDown(service.dispose);

      final storedResult = await service.testTranscription(
        baseUrl: 'https://asr.example/v1',
        model: 'test-model',
        language: 'zh',
        timeoutMs: 15000,
      );
      expect(storedResult.isSuccess, isFalse);
      expect(storedResult.kind, AsrTranscriptionTestKind.keyUnavailable);
      expect(
        storedResult.message,
        matches(RegExp(r'API Key|密钥|Key', caseSensitive: false)),
      );
      _expectSanitized(
        '${storedResult.message}\n${logs.join('\n')}',
        ['中文', _headMarker],
      );
      expect(client.uploads, isEmpty);

      final formResult = await service.testTranscription(
        baseUrl: 'https://asr.example/v1',
        model: 'test-model',
        language: 'zh',
        timeoutMs: 15000,
        apiKey: badKey,
      );
      expect(formResult.isSuccess, isFalse);
      expect(
        formResult.message,
        matches(RegExp(r'API Key|密钥|Key', caseSensitive: false)),
      );
      _expectSanitized(
        '${formResult.message}\n${logs.join('\n')}',
        ['中文', _headMarker],
      );
      expect(client.uploads, isEmpty);
    });

    test('stream probe failures with a legal key are sanitized in health detail and logs', () async {
      for (final mode in [AsrMode.auto, AsrMode.stream]) {
        final logs = <String>[];
        final client = RecordingHttpClient(
          onGet: (uri, bearer) async => AsrHttpResult(
            statusCode: 200,
            body: Uint8List.fromList(utf8.encode('{"ok":true}')),
          ),
        );
        final service = AsrService.forTesting(
          settingsLoader: () async => AsrSettings(
            baseUrl: 'https://asr.example/v1',
            apiKeyRef: AsrSettings.apiKeyRefMemory,
            mode: mode,
          ),
          settingsSaver: (_) async {},
          secretStore: RecordingSecretStore(
            backendValue: AsrSecretBackend.memory,
            initial: _legalKey,
          ),
          httpClient: client,
          pcmPort: 0,
          logSink: logs.add,
          streamProbe: (uri, {String? bearer, required Duration timeout}) async {
            throw FormatException(
              'Invalid HTTP header field value: "Bearer $_legalKey" '
              '(at character 10)\nBearer $_legalKey\n          ^',
            );
          },
        );
        final availability = await service.probe();
        final detail = service.healthDetail.value ?? '';
        final combined = '${availability.reason ?? ''}\n$detail\n${logs.join('\n')}';
        _expectSanitized(combined, [_legalKey, 'legal_123']);
        if (mode == AsrMode.auto) {
          expect(availability.available, isTrue);
          expect(detail, contains('已降级为批量'));
        } else {
          expect(availability.available, isFalse);
          expect(detail, contains('批量模式'));
        }
        await service.dispose();
      }
    });

    test('local transcription failure messages never expose the key or FormatException block', () async {
      final wavPath = _writeLocalWav('local_transcribe_failure.wav');
      final settings = const AsrSettings(
        chunkSeconds: AsrSettings.minChunkSeconds,
        timeoutMs: 3000,
        mode: AsrMode.batch,
      );
      final service = LocalTranscriptionService();
      final fe = await _realHeaderFormatException(
        'sk-$_headMarker\n$_tailMarker',
      );
      final failures = <String>[
        'ASR WebSocket 握手失败：Authorization: Bearer $_legalKey',
        'ASR WebSocket 握手失败：$fe',
      ];
      for (final rawMessage in failures) {
        Object? thrown;
        try {
          await service.transcribe(
            path: wavPath.path,
            settings: settings,
            upload: (wav) async {
              throw AsrTransportException(
                AsrTransportFailure.auth,
                rawMessage,
              );
            },
          );
        } catch (error) {
          thrown = error;
        }
        expect(thrown, isA<LocalTranscriptionFailure>());
        final message = (thrown! as LocalTranscriptionFailure).message;
        _expectSanitized(message, [
          _legalKey,
          _headMarker,
          _tailMarker,
          'legal_123',
        ]);
        expect(message, isNotEmpty);
      }
    });

    test('diagnostics redaction removes FormatException blocks and unsafe bearer forms', () async {
      const home = '/home/example-user';
      final newlineBlock = await _realHeaderFormatException(
        'sk-$_headMarker\n$_tailMarker',
      );
      final quotedBlock = await _realHeaderFormatException(
        'sk-"DIAGQ" \\ $_headMarker\n$_tailMarker',
      );
      final chineseBlock = await _realHeaderFormatException('sk-中文MARK\nTAILMARK');

      final cases = <({String input, List<String> markers})>[
        (
          input: 'before\n$newlineBlock\nafter\n',
          markers: [_headMarker, _tailMarker, 'sk-'],
        ),
        (
          input: 'before\n$quotedBlock\nafter\n',
          markers: ['DIAGQ', _headMarker, _tailMarker, 'sk-'],
        ),
        (
          input: 'before\n$chineseBlock\nafter\n',
          markers: ['中文', 'MARK', 'TAILMARK', 'sk-'],
        ),
        (
          input:
              'before\nFormatException: Invalid HTTP header field value: '
              '\\"Bearer sk-DOUBLEHEAD\\nDOUBLETAIL\\" (at character 12)\n'
              'after\n',
          markers: ['DOUBLEHEAD', 'DOUBLETAIL', 'sk-'],
        ),
        (
          input:
              'before\nFormatException: Invalid HTTP header field value: '
              '"Bearer sk-LINEHEAD\\nLINETAIL" (at line 2, character 7)\n'
              'Bearer sk-LINEHEAD\n'
              '       ^\n'
              'after\n',
          markers: ['LINEHEAD', 'LINETAIL', 'sk-'],
        ),
      ];
      for (final entry in cases) {
        final first = redactDiagnosticsText(entry.input, homeDirectory: home);
        _expectDiagnosticsRedacted(first.text, entry.markers);
        expect(first.text, contains('before'));
        expect(first.text, contains('after'));
        expect(first.text, contains('<redacted>'));
        expect(
          first.replacements,
          greaterThan(0),
          reason: 'a redaction must be counted for ${entry.markers}',
        );
        final second = redactDiagnosticsText(first.text, homeDirectory: home);
        expect(second.text, first.text, reason: 'redaction must be idempotent');
        expect(second.replacements, 0, reason: 'second pass must be a no-op');
      }

      final authQuoted = redactDiagnosticsText(
        'Authorization: Bearer "AUTHHEAD AUTHTAIL"\nnext\n',
        homeDirectory: home,
      );
      expect(authQuoted.text, 'Authorization: Bearer <redacted>\nnext\n');
      expect(authQuoted.replacements, 1);
      expect(
        redactDiagnosticsText(authQuoted.text, homeDirectory: home).replacements,
        0,
      );

      final bearerQuoted = redactDiagnosticsText(
        'Bearer "AUTHHEAD AUTHTAIL"\nnext\n',
        homeDirectory: home,
      );
      expect(bearerQuoted.text, 'Bearer <redacted>\nnext\n');
      expect(bearerQuoted.replacements, 1);
      expect(
        redactDiagnosticsText(bearerQuoted.text, homeDirectory: home).replacements,
        0,
      );

      final lineStart = redactDiagnosticsText(
        'Bearer HEADMARK TAILMARK\n',
        homeDirectory: home,
      );
      expect(lineStart.text, 'Bearer <redacted>\n');
      expect(lineStart.replacements, 1);
      expect(
        redactDiagnosticsText(lineStart.text, homeDirectory: home).replacements,
        0,
      );

      const shortBearer = 'short Bearer abc tail\n';
      final untouched = redactDiagnosticsText(
        shortBearer,
        homeDirectory: home,
      );
      expect(untouched.text, shortBearer);
      expect(untouched.replacements, 0);
    });

    test('diagnostics export bundle redacts header FormatException blocks from the ASR log', () async {
      final newlineBlock = await _realHeaderFormatException(
        'sk-$_headMarker\n$_tailMarker',
      );
      final quotedBlock = await _realHeaderFormatException(
        'sk-"DIAGQ" \\ $_headMarker\n$_tailMarker',
      );
      final dir = Directory(
        p.join(_root.root.path, 'diag_export_${_testIndex}_${DateTime.now().microsecondsSinceEpoch}'),
      );
      addTearDown(() => _deleteDirectoryQuiet(dir));
      await dir.create(recursive: true);
      final bridgeLog = File(p.join(dir.path, 'soundcore-bridge.log'))
        ..writeAsStringSync(
          '2026-12-15T08:00:00.000Z [Startup] origin=cold-start\n',
          flush: true,
        );
      final asrLog = File(p.join(dir.path, 'soundcore-asr.log'))
        ..writeAsStringSync(
          'before-export\n$newlineBlock\n$quotedBlock\nafter-export\n',
          flush: true,
        );
      final destination = p.join(dir.path, 'bundle.txt');
      final exporter = DiagnosticsExporter(
        bridgeLogFile: bridgeLog,
        asrLogFile: asrLog,
        audioInputSnapshot: () async => const AudioInputStatus.unknown(),
        homeDirectory: '/home/example-user',
        clock: () => DateTime(2026, 12, 15, 9, 8, 7),
      );

      final result = await exporter.exportBundle(destinationPath: destination);
      expect(result.sections, ['startup', 'audioInput', 'bridgeLog', 'asrLog']);
      expect(result.redactions, greaterThan(0));
      final content = File(result.path).readAsStringSync();
      _expectDiagnosticsRedacted(
        content,
        [_headMarker, _tailMarker, 'DIAGQ', 'sk-'],
      );
      expect(content, contains('before-export'));
      expect(content, contains('after-export'));
      expect(content, contains('<redacted>'));
      expect(File('$destination.tmp').existsSync(), isFalse);
    });

    testWidgets('settings page rejects unsafe API keys on save and test without calling backend', (
      tester,
    ) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final controller = await _pumpAsrSettings(tester);
      const badKey = 'sk-非法KEY';
      await tester.enterText(_textFieldIn(_asrApiKeyKey), badKey);
      await tester.pump();
      await tester.ensureVisible(find.byKey(_asrSaveKey));
      await tester.pump();
      await tester.tap(find.byKey(_asrSaveKey));
      await tester.pump();

      expect(
        controller.saveCalls,
        isEmpty,
        reason: 'invalid API key must be rejected before saveAsrProfile',
      );
      final saveSnack = _snackBarText(tester);
      expect(saveSnack, contains(l.settingsAsrProfileInvalidSecret));
      expect(saveSnack, isNot(contains('非法KEY')));
      expect(saveSnack, isNot(contains('Bearer')));

      await tester.ensureVisible(find.byKey(_asrTestKey));
      await tester.pump();
      await tester.tap(find.byKey(_asrTestKey));
      await tester.pump();
      expect(
        controller.testCalls,
        isEmpty,
        reason: 'invalid API key must be rejected before testAsrProfile',
      );
      final testSnack = _snackBarText(tester);
      expect(testSnack, contains(l.settingsAsrProfileInvalidSecret));
      expect(testSnack, isNot(contains('非法KEY')));
      expect(
        find.byKey(const ValueKey('settings-asr-profile-dialog')),
        findsOneWidget,
        reason: 'validation failure keeps the editor open',
      );
    });

    testWidgets('settings page clears the API key error after legal input and saves', (
      tester,
    ) async {
      final controller = await _pumpAsrSettings(tester);
      await tester.enterText(_textFieldIn(_asrApiKeyKey), 'sk-非法KEY');
      await tester.pump();
      await tester.ensureVisible(find.byKey(_asrSaveKey));
      await tester.pump();
      await tester.tap(find.byKey(_asrSaveKey));
      await tester.pump();
      expect(controller.saveCalls, isEmpty);

      await tester.enterText(_textFieldIn(_asrApiKeyKey), _legalKey);
      await tester.pump();
      await tester.ensureVisible(find.byKey(_asrSaveKey));
      await tester.pump();
      await tester.tap(find.byKey(_asrSaveKey));
      await tester.pumpAndSettle();
      expect(controller.saveCalls, hasLength(1));
      expect(controller.saveCalls.single.secretFields, isNotNull);
      expect(controller.saveCalls.single.secretFields!.apiKey, _legalKey);
      expect(controller.saveCalls.single.clearSecret, isFalse);
      expect(
        find.byKey(const ValueKey('settings-asr-profile-dialog')),
        findsNothing,
      );
    });

    testWidgets('settings page keeps chunk validation ahead of API key validation', (
      tester,
    ) async {
      final controller = await _pumpAsrSettings(tester);
      await _expandEditorAdvanced(tester);
      await tester.enterText(_textFieldIn(_asrChunkKey), '999');
      await tester.enterText(_textFieldIn(_asrApiKeyKey), 'sk-非法KEY');
      await tester.pump();
      await tester.ensureVisible(find.byKey(_asrSaveKey));
      await tester.pump();
      await tester.tap(find.byKey(_asrSaveKey));
      await tester.pump();
      expect(controller.saveCalls, isEmpty);
      final snack = _snackBarText(tester);
      expect(snack, contains('未保存'));
      expect(snack, contains('批量分块'));
      final chunkField = tester.widget<TextField>(_textFieldIn(_asrChunkKey));
      expect(chunkField.decoration?.errorText, contains('批量分块'));
    });
  });

  group('Wi-Fi export session isolation', () {
    test('cancel teardown does not cancel a newer SoftAP config subscription', () async {
      final ble = _ManualBle();
      final service = WifiExportService(
        blePackets: ble.stream,
        bleWrite: ble.write,
        fileDoneGrace: Duration.zero,
      );
      addTearDown(ble.dispose);
      addTearDown(service.dispose);
      final closeGate = Completer<void>();
      final closeEntered = Completer<void>();
      ble
        ..closeGate = closeGate
        ..closeEntered = closeEntered;

      final oldOpen = service.openSoftAp(
        ssid: 'WiFi-old',
        password: 'pw-old',
        timeout: const Duration(seconds: 2),
        startupDelay: Duration.zero,
      );
      final oldOutcome = oldOpen.then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      await waitUntil(
        () => ble.configWrites == 1 && ble.hasListener,
        reason: 'old session waiting for 1A05',
      );

      final cancelFuture = service.cancel();
      await closeEntered.future.timeout(const Duration(seconds: 2));
      final oldResult = await oldOutcome.timeout(const Duration(seconds: 2));
      expect(oldResult, isA<StateError>());

      final newOpen = service.openSoftAp(
        ssid: 'WiFi-new',
        password: 'pw-new',
        timeout: const Duration(seconds: 2),
        startupDelay: Duration.zero,
      );
      final newOutcome = newOpen.then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      await waitUntil(
        () => ble.configWrites == 2 && ble.hasListener,
        reason: 'new session subscribed to 1A05',
      );
      expect(service.current.phase, ExportPhase.openingSoftAp);

      closeGate.complete();
      await cancelFuture.timeout(const Duration(seconds: 2));
      await pumpEventQueue(times: 50);
      final listenerAfterOldTeardown = ble.hasListener;
      final phaseAfterOldTeardown = service.current.phase;
      final closeWritesAfterOldTeardown = ble.closeWrites;

      if (listenerAfterOldTeardown) {
        ble.replyReady();
      } else {
        unawaited(service.cancel());
      }
      final newResult = await newOutcome.timeout(const Duration(seconds: 2));

      expect(
        listenerAfterOldTeardown,
        isTrue,
        reason: 'old cancel teardown must not cancel the new 1A05 subscription',
      );
      expect(phaseAfterOldTeardown, ExportPhase.openingSoftAp);
      expect(closeWritesAfterOldTeardown, 1);
      expect(newResult, isA<WifiEndpoint>());
      expect((newResult! as WifiEndpoint).ssid, 'WiFi-new');
    });

    test('stale SoftAP completion cannot overwrite a newer session or run its callback', () async {
      final ble = _ManualBle()..autoReplyReady = true;
      final service = WifiExportService(
        blePackets: ble.stream,
        bleWrite: ble.write,
        fileDoneGrace: Duration.zero,
      );
      addTearDown(ble.dispose);
      addTearDown(service.dispose);
      final configuredGate = Completer<void>();
      var oldConfiguredCalls = 0;
      var newConfiguredCalls = 0;

      final oldOpen = service.openSoftAp(
        ssid: 'WiFi-old',
        password: 'pw-old',
        timeout: const Duration(seconds: 2),
        startupDelay: Duration.zero,
        onConfigured: () async {
          oldConfiguredCalls++;
          await configuredGate.future;
        },
      );
      final oldOutcome = oldOpen.then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      await waitUntil(
        () => oldConfiguredCalls == 1,
        reason: 'old session entered onConfigured',
      );

      ble.autoReplyReady = false;
      final newOpen = service.openSoftAp(
        ssid: 'WiFi-new',
        password: 'pw-new',
        timeout: const Duration(seconds: 2),
        startupDelay: Duration.zero,
        onConfigured: () async {
          newConfiguredCalls++;
        },
      );
      final newOutcome = newOpen.then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      await waitUntil(
        () => ble.configWrites == 2 && ble.hasListener,
        reason: 'new session waiting for 1A05',
      );

      configuredGate.complete();
      final oldResult = await oldOutcome.timeout(const Duration(seconds: 2));
      await pumpEventQueue(times: 30);
      final messageAfterOld = service.current.message;
      final ssidAfterOld = service.current.ssid;
      final passwordAfterOld = service.current.password;
      final phaseAfterOld = service.current.phase;
      final listenerAfterOld = ble.hasListener;

      if (listenerAfterOld) {
        ble.replyReady();
      } else {
        unawaited(service.cancel());
      }
      final newResult = await newOutcome.timeout(const Duration(seconds: 2));

      expect(
        oldResult,
        isA<StateError>(),
        reason: 'stale open must abort after a newer session claimed the link',
      );
      expect(messageAfterOld, isNot(contains('WiFi-old')));
      expect(ssidAfterOld, 'WiFi-new');
      expect(passwordAfterOld, 'pw-new');
      expect(phaseAfterOld, ExportPhase.openingSoftAp);
      expect(listenerAfterOld, isTrue);
      expect(newConfiguredCalls, 1);
      expect(newResult, isA<WifiEndpoint>());
      expect((newResult! as WifiEndpoint).ssid, 'WiFi-new');
    });

    test('stale SoftAP timeout does not publish an error over newer progress', () async {
      final ble = _ManualBle();
      final service = WifiExportService(
        blePackets: ble.stream,
        bleWrite: ble.write,
        fileDoneGrace: Duration.zero,
      );
      addTearDown(ble.dispose);
      addTearDown(service.dispose);

      final oldOpen = service.openSoftAp(
        ssid: 'WiFi-old',
        password: 'pw-old',
        timeout: const Duration(milliseconds: 150),
        startupDelay: Duration.zero,
      );
      final oldOutcome = oldOpen.then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      await waitUntil(
        () => ble.configWrites == 1 && ble.hasListener,
        reason: 'old session waiting for 1A05',
      );

      final newOpen = service.openSoftAp(
        ssid: 'WiFi-new',
        password: 'pw-new',
        timeout: const Duration(seconds: 2),
        startupDelay: Duration.zero,
      );
      final newOutcome = newOpen.then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      await waitUntil(
        () => ble.configWrites == 2 && ble.hasListener,
        reason: 'new session waiting for 1A05',
      );

      final oldResult = await oldOutcome.timeout(const Duration(seconds: 2));
      await pumpEventQueue(times: 20);
      final phaseAfterOld = service.current.phase;
      final errorAfterOld = service.current.error;
      final messageAfterOld = service.current.message;
      final listenerAfterOld = ble.hasListener;

      if (listenerAfterOld) {
        ble.replyReady();
      } else {
        unawaited(service.cancel());
      }
      final newResult = await newOutcome.timeout(const Duration(seconds: 2));

      expect(oldResult, isA<WifiExportFailure>());
      expect(phaseAfterOld, ExportPhase.openingSoftAp);
      expect(errorAfterOld, isNull);
      expect(messageAfterOld, isNot(contains('超时')));
      expect(listenerAfterOld, isTrue);
      expect(newResult, isA<WifiEndpoint>());
    });

    test('stale transfer failure does not overwrite newer progress or close device Wi-Fi', () async {
      final ble = _ManualBle()..autoReplyReady = true;
      final service = WifiExportService(
        blePackets: ble.stream,
        bleWrite: ble.write,
        fileDoneGrace: Duration.zero,
      );
      addTearDown(ble.dispose);
      addTearDown(service.dispose);
      final device = await _GatedLoopbackDevice.start()
        ..closeOnRequest = true;
      addTearDown(device.close);

      final transferOutcome = service
          .transferFiles(
            endpoint: device.endpoint,
            files: [OfflineFileEntry(fileId: 1718000602, sizeBytes: 20)],
            useSsl: false,
          )
          .then<Object?>(
            (value) => value,
            onError: (Object error) => error,
          );
      await device.requestSeen.future.timeout(const Duration(seconds: 2));

      final newOpen = service.openSoftAp(
        ssid: 'WiFi-new',
        password: 'pw-new',
        timeout: const Duration(seconds: 2),
        startupDelay: Duration.zero,
      );
      final newOutcome = newOpen.then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      final newResult = await newOutcome.timeout(const Duration(seconds: 2));
      expect(newResult, isA<WifiEndpoint>());
      await waitUntil(
        () => service.current.phase == ExportPhase.awaitJoin,
        reason: 'new session reached awaitJoin',
      );

      device.responseGate.complete();
      await transferOutcome.timeout(const Duration(seconds: 3));
      await pumpEventQueue(times: 30);

      expect(service.current.phase, ExportPhase.awaitJoin);
      expect(service.current.error, isNull);
      expect(service.current.ssid, 'WiFi-new');
      expect(ble.closeWrites, 0);
    });

    test('stale transfer cleanup cannot restore old auto-join or cancel the new session', () async {
      final joiner = _RecordingJoiner();
      final ble = _ManualBle()..autoReplyReady = true;
      final device = await _GatedLoopbackDevice.start();
      addTearDown(device.close);
      addTearDown(ble.dispose);
      final service = WifiExportService(
        blePackets: ble.stream,
        bleWrite: ble.write,
        autoJoiner: joiner,
        autoJoinHotspot: true,
        autoJoinTimeout: const Duration(seconds: 2),
        autoJoinCapabilityTimeout: const Duration(seconds: 2),
        autoJoinRestoreTimeout: const Duration(seconds: 2),
        fileDoneGrace: Duration.zero,
      );
      addTearDown(service.dispose);

      final epA = await service.openSoftAp(
        ssid: 'WiFi-auto-A',
        password: 'pw-a',
        timeout: const Duration(seconds: 2),
        startupDelay: Duration.zero,
      );
      expect(epA.ssid, 'WiFi-auto-A');
      expect(joiner.joinCalls, 1);
      expect(joiner.restoreCalls, 0);

      final transferOutcome = service
          .transferFiles(
            endpoint: device.endpoint,
            files: [OfflineFileEntry(fileId: 1718000601, sizeBytes: 20)],
            useSsl: false,
          )
          .then<Object?>(
            (value) => value,
            onError: (Object error) => error,
          );
      await device.requestSeen.future.timeout(const Duration(seconds: 2));

      ble.autoReplyReady = false;
      final openB = service.openSoftAp(
        ssid: 'WiFi-auto-B',
        password: 'pw-b',
        timeout: const Duration(seconds: 2),
        startupDelay: Duration.zero,
      );
      final openBOutcome = openB.then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      await waitUntil(
        () => ble.configWrites == 2 && ble.hasListener,
        reason: 'new session waiting for 1A05',
      );

      device.responseGate.complete();
      await transferOutcome.timeout(const Duration(seconds: 4));
      await pumpEventQueue(times: 30);
      final restoreAfterOld = joiner.restoreCalls;
      final closeWritesAfterOld = ble.closeWrites;
      final listenerAfterOld = ble.hasListener;
      final phaseAfterOld = service.current.phase;

      if (listenerAfterOld) {
        ble.replyReady();
      } else {
        unawaited(service.cancel());
      }
      final bResult = await openBOutcome.timeout(const Duration(seconds: 3));

      expect(
        restoreAfterOld,
        0,
        reason: 'stale transfer must not restore auto-join after a newer session claimed',
      );
      expect(
        closeWritesAfterOld,
        0,
        reason: 'stale transfer must not send closeWifiMode',
      );
      expect(
        listenerAfterOld,
        isTrue,
        reason: 'stale transfer teardown must not cancel the newer 1A05 subscription',
      );
      expect(phaseAfterOld, ExportPhase.openingSoftAp);
      expect(bResult, isA<WifiEndpoint>());
      expect((bResult! as WifiEndpoint).ssid, 'WiFi-auto-B');
      expect(
        joiner.restoreCalls,
        1,
        reason: 'the new session restores the residual auto-join exactly once',
      );
      expect(joiner.joinCalls, 2);
      expect(joiner.joinSsids, ['WiFi-auto-A', 'WiFi-auto-B']);
    });

    test('stale controller cancel completion cannot overwrite a newer export session', () async {
      final ble = _RaceBle();
      final wifi = _RaceWifi();
      final cancelGate = Completer<void>();
      wifi.cancelGate = cancelGate;
      final c = _TestWifiController(ble: ble, wifi: wifi)
        ..connected = true
        ..bound = true
        ..encryptReady = true
        ..phase = AppPhase.ready
        ..files = [OfflineFileEntry(fileId: 1718000610, sizeBytes: 20)];
      addTearDown(() {
        if (!cancelGate.isCompleted) cancelGate.complete();
      });
      addTearDown(c.dispose);
      addTearDown(wifi.dispose);
      addTearDown(ble.dispose);

      final first = await c.beginWifiExport();
      expect(first, isNotNull);
      expect(c.needsWifiJoin, isTrue);
      expect(c.statusMessage, contains('WiFi-1'));

      final cancelFuture = c.cancelWifiExport();
      final cancelOutcome = cancelFuture.then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      await pumpEventQueue(times: 10);
      final second = await c.beginWifiExport();
      expect(second, isNotNull);
      expect(c.phase, AppPhase.busy);
      expect(c.statusMessage, contains('WiFi-2'));
      expect(c.exportProgress.endpoint?.ssid, 'WiFi-2');

      cancelGate.complete();
      await cancelOutcome.timeout(const Duration(seconds: 2));
      await pumpEventQueue(times: 20);

      expect(
        c.phase,
        AppPhase.busy,
        reason: 'stale cancel must not reset the newer export phase',
      );
      expect(c.statusMessage, contains('WiFi-2'));
      expect(c.statusMessage, isNot(contains('已取消导出')));
      expect(c.exportProgress.phase, ExportPhase.awaitJoin);
      expect(c.exportProgress.endpoint?.ssid, 'WiFi-2');
      expect(c.needsWifiJoin, isTrue);
    });

    test('stale SoftAP waiting for 1A05 fails promptly and never overrides the newer session', () async {
      final ble = _ManualBle();
      final service = WifiExportService(
        blePackets: ble.stream,
        bleWrite: ble.write,
        fileDoneGrace: Duration.zero,
      );
      addTearDown(ble.dispose);
      addTearDown(service.dispose);
      var oldConfiguredCalls = 0;
      var newConfiguredCalls = 0;

      final oldOpen = service.openSoftAp(
        ssid: 'WiFi-old-1a05',
        password: 'pw-old',
        timeout: const Duration(milliseconds: 900),
        startupDelay: Duration.zero,
        onConfigured: () async {
          oldConfiguredCalls++;
        },
      );
      final oldOutcome = oldOpen.then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      await waitUntil(
        () => ble.configWrites == 1 && ble.hasListener,
        reason: 'old session waiting for 1A05',
      );

      final newOpen = service.openSoftAp(
        ssid: 'WiFi-new-1a05',
        password: 'pw-new',
        timeout: const Duration(seconds: 2),
        startupDelay: Duration.zero,
        onConfigured: () async {
          newConfiguredCalls++;
        },
      );
      final newOutcome = newOpen.then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      await waitUntil(
        () => ble.configWrites == 2 && ble.hasListener,
        reason: 'new session waiting for 1A05',
      );

      final watch = Stopwatch()..start();
      final oldResult = await oldOutcome.timeout(const Duration(seconds: 2));
      watch.stop();
      final phaseAfterOld = service.current.phase;
      final ssidAfterOld = service.current.ssid;
      final errorAfterOld = service.current.error;
      final listenerAfterOld = ble.hasListener;

      Object? newResult;
      if (listenerAfterOld) {
        ble.replyReady();
        newResult = await newOutcome.timeout(const Duration(seconds: 2));
      } else {
        await service.cancel().timeout(const Duration(seconds: 2));
        newResult = await newOutcome.timeout(const Duration(seconds: 2));
      }

      expect(
        oldResult,
        anyOf(isA<StateError>(), isA<WifiExportFailure>()),
        reason: 'a superseded 1A05 wait must abort instead of returning an endpoint',
      );
      expect(oldResult, isNot(isA<WifiEndpoint>()));
      expect(
        watch.elapsed,
        lessThan(const Duration(milliseconds: 400)),
        reason: 'a newer session must wake the stale 1A05 wait instead of leaving it until its own timeout',
      );
      expect(
        oldConfiguredCalls,
        0,
        reason: 'a stale 1A05/onConfigured completion must not run its callback',
      );
      expect(phaseAfterOld, ExportPhase.openingSoftAp);
      expect(ssidAfterOld, 'WiFi-new-1a05');
      expect(errorAfterOld, isNull);
      expect(listenerAfterOld, isTrue);
      expect(newResult, isA<WifiEndpoint>());
      expect((newResult! as WifiEndpoint).ssid, 'WiFi-new-1a05');
      expect(newConfiguredCalls, 1);
      expect(oldConfiguredCalls, 0);
    });

    test('stale pendingBatch completion cannot clear a newer session journal', () async {
      final targetDir = _root.exportsDir.path;
      await _root.exportsDir.create(recursive: true);
      const committedId = 1718000660;
      final committedPath = p.join(targetDir, '$committedId.opus');
      await File(committedPath).writeAsBytes(List<int>.filled(20, 7), flush: true);
      addTearDown(() => _deleteFileQuiet(File(committedPath)));
      final oldPlan = WifiExportPlan(
        targetDir: targetDir,
        items: [
          for (var i = 0; i < 400; i++)
            const WifiExportPlanItem(
              fileId: committedId,
              payloadBytes: 20,
              committedBytes: 20,
            ),
        ],
      );
      final journal = _GatedJournalStore(oldPlan);
      journal.firstLoadGate = Completer<void>();
      final ble = _ManualBle();
      final device = await _GatedLoopbackDevice.start();
      addTearDown(device.close);
      addTearDown(ble.dispose);
      final service = WifiExportService(
        blePackets: ble.stream,
        bleWrite: ble.write,
        journal: journal,
        autoJoinHotspot: false,
        fileDoneGrace: Duration.zero,
      );
      addTearDown(service.dispose);

      final oldPending = service.pendingBatch();
      final oldOutcome = oldPending.then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      await journal.firstLoadEntered.future.timeout(const Duration(seconds: 2));

      const newFileId = 1718000661;
      final transferOutcome = service
          .transferFiles(
            endpoint: device.endpoint,
            files: [OfflineFileEntry(fileId: newFileId, sizeBytes: 20)],
            useSsl: false,
          )
          .then<Object?>(
            (value) => value,
            onError: (Object error) => error,
          );
      journal.firstLoadGate!.complete();
      await journal.newWriteDone.future.timeout(const Duration(seconds: 2));
      final written = journal.current;
      expect(written, isNotNull);
      expect(written!.items.single.fileId, newFileId);

      final oldResult = await oldOutcome.timeout(const Duration(seconds: 2));
      expect(oldResult, isNull);
      expect(
        journal.clearCalls,
        0,
        reason: 'old pendingBatch must not clear the newer session journal',
      );
      expect(journal.current, isNotNull);
      expect(journal.current!.items.single.fileId, newFileId);
      expect(journal.events, isNot(contains('clear')));

      await service.cancel().timeout(const Duration(seconds: 2));
      await transferOutcome.timeout(const Duration(seconds: 2));
    });
  });

  group('pending Wi-Fi resume mutual exclusion', () {
    test('pending resume keeps busy across a successful shared handshake while waiting for 1A05', () async {
      final ble = _ProbeBle();
      final openGate = Completer<void>();
      final wifi = _ContinueWifi(plan: _pendingPlan(1718000701))
        ..waitNetworkResult = false
        ..openGate = openGate;
      final c = _ContinueController(ble: ble, wifi: wifi)
        ..connected = true
        ..bound = true
        ..phase = AppPhase.ready
        ..encryptReady = false;
      addTearDown(() {
        if (!openGate.isCompleted) openGate.complete();
      });
      addTearDown(c.dispose);
      addTearDown(wifi.dispose);
      addTearDown(ble.dispose);

      final continueFuture = c.continuePendingWifiExport();
      final continueOutcome = continueFuture.then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      await wifi.openEntered.future.timeout(const Duration(seconds: 2));
      final phaseWhileWaiting = c.phase;
      final canStartWhileWaiting = c.canStartRecording;
      final startResult = await c.startRecord().timeout(
        const Duration(seconds: 2),
      );
      final startWrites = ble.startWrites;
      final copy = '${c.errorMessage ?? ''} ${c.statusMessage ?? ''}';

      openGate.complete();
      await continueOutcome.timeout(const Duration(seconds: 2));

      expect(phaseWhileWaiting, AppPhase.busy);
      expect(canStartWhileWaiting, isFalse);
      expect(startResult, isFalse);
      expect(startWrites, 0);
      expect(copy, contains('导出'));
      expect(copy, isNot(contains('设备已在录音')));
    });

    test('pending resume keeps recording entry blocked while the shared handshake publishes ready and fails', () async {
      final ble = _ProbeBle();
      final handshakeGate = Completer<void>();
      final wifi = _ContinueWifi(plan: _pendingPlan(1718000702))
        ..waitNetworkResult = false;
      final c = _ContinueController(
        ble: ble,
        wifi: wifi,
        handshakeResult: false,
      )..handshakeGate = handshakeGate
       ..connected = true
       ..bound = true
       ..phase = AppPhase.ready
       ..encryptReady = false;
      addTearDown(() {
        if (!handshakeGate.isCompleted) handshakeGate.complete();
      });
      addTearDown(c.dispose);
      addTearDown(wifi.dispose);
      addTearDown(ble.dispose);

      final continueFuture = c.continuePendingWifiExport();
      final continueOutcome = continueFuture.then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      await waitUntil(
        () => c.handshakeCalls == 1 && c.phase == AppPhase.ready,
        reason: 'shared handshake published ready while pending resume waits',
      );
      final phaseWhileReady = c.phase;
      final canStartWhileReady = c.canStartRecording;
      final startResult = await c.startRecord().timeout(
        const Duration(seconds: 2),
      );
      final startWrites = ble.startWrites;
      final copy = '${c.errorMessage ?? ''} ${c.statusMessage ?? ''}';

      handshakeGate.complete();
      await continueOutcome.timeout(const Duration(seconds: 2));

      expect(phaseWhileReady, AppPhase.ready);
      expect(canStartWhileReady, isFalse);
      expect(startResult, isFalse);
      expect(startWrites, 0);
      expect(copy, contains('导出'));
      expect(copy, isNot(contains('设备已在录音')));
    });

    test('pending resume keeps ready phase but blocks recording during the early journal window', () async {
      final ble = _ProbeBle();
      final pendingGate = Completer<void>();
      final wifi = _ContinueWifi(plan: null)..pendingGate = pendingGate;
      final c = _ContinueController(ble: ble, wifi: wifi)
        ..connected = true
        ..bound = true
        ..phase = AppPhase.ready
        ..encryptReady = true;
      addTearDown(() {
        if (!pendingGate.isCompleted) pendingGate.complete();
      });
      addTearDown(c.dispose);
      addTearDown(wifi.dispose);
      addTearDown(ble.dispose);

      final continueFuture = c.continuePendingWifiExport();
      final continueOutcome = continueFuture.then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      await waitUntil(
        () => wifi.pendingEntered,
        reason: 'pendingBatch check is in progress',
      );
      final phaseWhilePending = c.phase;
      final canStartWhilePending = c.canStartRecording;
      final startResult = await c.startRecord().timeout(
        const Duration(seconds: 2),
      );
      final startWrites = ble.startWrites;
      final copy = '${c.errorMessage ?? ''} ${c.statusMessage ?? ''}';

      pendingGate.complete();
      await continueOutcome.timeout(const Duration(seconds: 2));

      expect(phaseWhilePending, AppPhase.ready);
      expect(canStartWhilePending, isFalse);
      expect(startResult, isFalse);
      expect(startWrites, 0);
      expect(copy, contains('导出'));
      expect(c.canStartRecording, isTrue);
      expect(c.phase, AppPhase.ready);
    });

    test('fresh export preparation keeps busy across an unrelated interactive write', () async {
      final ble = _ProbeBle();
      final openGate = Completer<void>();
      final wifi = _ContinueWifi()
        ..waitNetworkResult = false
        ..openGate = openGate;
      final c = _ContinueController(ble: ble, wifi: wifi)
        ..connected = true
        ..bound = true
        ..phase = AppPhase.ready
        ..encryptReady = true
        ..files = [OfflineFileEntry(fileId: 1718000710, sizeBytes: 20)];
      addTearDown(() {
        if (!openGate.isCompleted) openGate.complete();
      });
      addTearDown(c.dispose);
      addTearDown(wifi.dispose);
      addTearDown(ble.dispose);

      final beginFuture = c.beginWifiExport();
      final beginOutcome = beginFuture.then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      await wifi.openEntered.future.timeout(const Duration(seconds: 2));
      expect(c.phase, AppPhase.busy);

      await c.refreshInfo().timeout(const Duration(seconds: 2));
      final phaseAfterRefresh = c.phase;
      final canStartAfterRefresh = c.canStartRecording;

      openGate.complete();
      final beginResult = await beginOutcome.timeout(
        const Duration(seconds: 2),
      );

      expect(
        phaseAfterRefresh,
        AppPhase.busy,
        reason: 'unrelated write completion must not release export preparation busy',
      );
      expect(canStartAfterRefresh, isFalse);
      expect(beginResult, isA<WifiEndpoint>());
    });

    test('start aborts with export-specific copy when Wi-Fi claims busy during the idle probe', () async {
      final ble = _ProbeBle()..infoAutoReply = false;
      final probeGate = Completer<void>();
      ble.infoGate = probeGate;
      final openGate = Completer<void>();
      final wifi = _ContinueWifi()
        ..waitNetworkResult = false
        ..openGate = openGate;
      final c = _ContinueController(ble: ble, wifi: wifi)
        ..connected = true
        ..bound = true
        ..phase = AppPhase.ready
        ..encryptReady = true
        ..files = [OfflineFileEntry(fileId: 1718000711, sizeBytes: 20)];
      addTearDown(() {
        if (!probeGate.isCompleted) probeGate.complete();
        if (!openGate.isCompleted) openGate.complete();
      });
      addTearDown(c.dispose);
      addTearDown(wifi.dispose);
      addTearDown(ble.dispose);

      final startFuture = c.startRecord();
      final startOutcome = startFuture.then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      await waitUntil(
        () => ble.infoWrites == 1,
        reason: 'start probe requested device_info',
      );

      final beginFuture = c.beginWifiExport();
      final beginOutcome = beginFuture.then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      await wifi.openEntered.future.timeout(const Duration(seconds: 2));

      ble.releaseInfo(false);
      final started = await startOutcome.timeout(const Duration(seconds: 3));
      final startWritesAfter = ble.startWrites;
      final recordingAfter = c.recording;
      final copy = '${c.errorMessage ?? ''} ${c.statusMessage ?? ''}';

      openGate.complete();
      await beginOutcome.timeout(const Duration(seconds: 2));

      expect(started, isFalse);
      expect(startWritesAfter, 0);
      expect(recordingAfter, isFalse);
      expect(copy, contains('导出'));
      expect(copy, isNot(contains('设备已在录音')));
    });
  });

  group('detail unknown-take scoping and library build cost', () {
    testWidgets('unrelated historical detail stays playable, timed and deletable during a global unknown take', (
      tester,
    ) async {
      const historyPath = '/tmp/history/456.opus';
      final historyRef = RecordingReference(
        sessionId: 'session-history',
        fileId: 456,
        path: historyPath,
      );
      final currentRef = RecordingReference(
        sessionId: 'session-current',
        fileId: 123,
        path: '/tmp/current/123.opus',
      );
      final c = _DetailFakeController()
        ..connected = true
        ..unknownTake = true
        ..current = currentRef
        ..localDurations[historyPath] = const Duration(seconds: 42);
      c.views[historyRef.key] = RecordingViewData(
        reference: historyRef,
        path: historyPath,
        title: '历史录音',
        text: '历史正文',
      );
      addTearDown(c.dispose);
      await _pumpDetail(tester, c, historyRef);

      expect(find.text('录音状态待确认'), findsNothing);
      expect(find.text('录音状态确认后即可播放'), findsNothing);
      expect(find.byType(InlinePlayer), findsOneWidget);
      expect(find.textContaining('00:42'), findsWidgets);

      _detailFocusFor(tester, historyRef).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(c.playCalls, [historyPath]);
      expect(c.playFileIds, [456]);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(
        c.seeks,
        const [Duration(seconds: -5), Duration(seconds: 5)],
      );

      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      expect(_menuItemEnabled(tester, '删除…'), isTrue);
    });

    testWidgets('detail scopes unknown state by session id before file id or path', (
      tester,
    ) async {
      const historyPath = '/tmp/shared/123.opus';
      final currentRef = RecordingReference(
        sessionId: 'session-current',
        fileId: 123,
        path: historyPath,
      );
      final otherSessionRef = RecordingReference(
        sessionId: 'session-other',
        fileId: 123,
        path: historyPath,
      );
      final c = _DetailFakeController()
        ..connected = true
        ..unknownTake = true
        ..current = currentRef
        ..localDurations[historyPath] = const Duration(seconds: 7);
      c.views[otherSessionRef.key] = RecordingViewData(
        reference: otherSessionRef,
        path: historyPath,
        title: '其他会话',
        text: '',
      );
      addTearDown(c.dispose);
      await _pumpDetail(tester, c, otherSessionRef);

      expect(find.text('录音状态待确认'), findsNothing);
      expect(find.byType(InlinePlayer), findsOneWidget);
      expect(find.textContaining('00:07'), findsWidgets);

      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      expect(_menuItemEnabled(tester, '删除…'), isTrue);
    });

    testWidgets('detail scopes unknown state by path or file id when sessions are absent', (
      tester,
    ) async {
      final currentRef = RecordingReference(
        fileId: 123,
        path: '/tmp/session-a/123.opus',
      );
      final otherPathRef = RecordingReference(
        fileId: 123,
        path: '/tmp/session-b/123.opus',
      );
      final c = _DetailFakeController()
        ..connected = true
        ..unknownTake = true
        ..current = currentRef
        ..localDurations[otherPathRef.path!] = const Duration(seconds: 9);
      c.views[otherPathRef.key] = RecordingViewData(
        reference: otherPathRef,
        path: otherPathRef.path,
        title: '另一个路径',
        text: '',
      );
      addTearDown(c.dispose);
      await _pumpDetail(tester, c, otherPathRef);

      expect(find.text('录音状态待确认'), findsNothing);
      expect(find.byType(InlinePlayer), findsOneWidget);
      expect(find.textContaining('00:09'), findsWidgets);

      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      expect(_menuItemEnabled(tester, '删除…'), isTrue);
    });

    testWidgets('matching current reference stays unknown and refuses playback or delete', (
      tester,
    ) async {
      const path = '/tmp/current/123.opus';
      final currentRef = RecordingReference(
        sessionId: 'session-current',
        fileId: 123,
        path: path,
      );
      final c = _DetailFakeController()
        ..connected = true
        ..unknownTake = true
        ..current = currentRef;
      c.views[currentRef.key] = RecordingViewData(
        reference: currentRef,
        path: path,
        title: '当前录音',
        text: '',
      );
      addTearDown(c.dispose);
      await _pumpDetail(tester, c, currentRef);

      expect(find.text('录音状态待确认'), findsWidgets);
      expect(find.text('录音状态确认后即可播放'), findsOneWidget);
      expect(find.byType(InlinePlayer), findsNothing);

      _detailFocusFor(tester, currentRef).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(c.playCalls, isEmpty);

      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      expect(_menuItemEnabled(tester, '删除…'), isFalse);
    });

    testWidgets('null current reference never marks historical detail unknown', (
      tester,
    ) async {
      const path = '/tmp/history/789.opus';
      final ref = RecordingReference(
        sessionId: 'session-history',
        fileId: 789,
        path: path,
      );
      final c = _DetailFakeController()
        ..connected = true
        ..unknownTake = true
        ..localDurations[path] = const Duration(seconds: 15);
      c.views[ref.key] = RecordingViewData(
        reference: ref,
        path: path,
        title: '无当前会话',
        text: '',
      );
      addTearDown(c.dispose);
      await _pumpDetail(tester, c, ref);

      expect(find.text('录音状态待确认'), findsNothing);
      expect(find.byType(InlinePlayer), findsOneWidget);
      expect(find.textContaining('00:15'), findsWidgets);
      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      expect(_menuItemEnabled(tester, '删除…'), isTrue);
    });

    testWidgets('non-selecting library adds no full-list scans when unknown take is active', (
      tester,
    ) async {
      const count = 200;
      final paths = <String>[
        for (var i = 0; i < count; i++)
          p.join(_root.root.path, 'library_${i.toString().padLeft(3, '0')}.wav'),
      ];
      final first = paths.first;
      final last = paths.last;
      final c = _CountFilesController()
        ..exportedPaths = paths
        ..transcriptsByPath[first] = '第一段'
        ..transcriptsByPath[last] = '最后一段';
      addTearDown(c.dispose);
      await _pumpFilesBody(tester, c);
      final firstKey = ValueKey('recording-row-$first');
      final lastKey = ValueKey('recording-row-$last');
      expect(find.byKey(firstKey), findsOneWidget);
      expect(
        find.byKey(lastKey),
        findsNothing,
        reason: 'the tail row must be off-screen so a full-list scan would be visible',
      );
      expect(
        find.byKey(const ValueKey('recording-selection-toolbar')),
        findsNothing,
      );
      expect(
        c.recordingViews,
        lessThan(count),
        reason: 'the non-selecting list must render only visible rows',
      );

      c.resetViews();
      c.notifyListeners();
      await tester.pump();
      final baseline = c.recordingViews;
      final baselinePaths = Set<String?>.of(c.viewedPaths);
      expect(baseline, greaterThan(0));
      expect(baseline, lessThan(count));
      expect(baselinePaths, isNot(contains(last)));

      c
        ..unknownTake = true
        ..resetViews()
        ..notifyListeners();
      await tester.pump();
      expect(
        c.recordingViews,
        baseline,
        reason: 'unknown-take row scoping must not add selection-style full-list scans',
      );
      expect(
        c.viewedPaths,
        baselinePaths,
        reason: 'scoping must touch the same visible rows and no hidden path',
      );
      expect(c.viewedPaths, isNot(contains(last)));
      expect(find.byKey(firstKey), findsOneWidget);
      expect(find.byKey(lastKey), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(firstKey),
          matching: find.textContaining('录音状态待确认'),
        ),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('recording-selection-toolbar')),
        findsNothing,
      );
    });
  });

  group('ASR settings concurrency and rollback', () {
    test('service serializes applySettings with a later setEnabled and persists the latest state', () async {
      final disk = _DiskAsr(
        const AsrSettings(
          enabled: true,
          baseUrl: 'https://old.example/v1',
          apiKeyRef: AsrSettings.apiKeyRefMemory,
          model: 'old-model',
          mode: AsrMode.batch,
        ),
      );
      final gate = Completer<void>();
      disk.gates[1] = gate;
      addTearDown(disk.releaseAll);
      final logs = <String>[];
      final service = AsrService.forTesting(
        settingsLoader: disk.load,
        settingsSaver: disk.save,
        secretStore: MemoryAsrSecretStore(initial: 'sk-test-123456'),
        pcmPort: 0,
        logSink: logs.add,
      );
      addTearDown(service.dispose);
      await service.loadSettings();

      final applyFuture = service.applySettings(
        const AsrSettings(
          enabled: true,
          baseUrl: 'https://new.example/v1',
          apiKeyRef: AsrSettings.apiKeyRefMemory,
          model: 'new-model',
          mode: AsrMode.batch,
        ),
      );
      await waitUntil(
        () => disk.started == 1,
        reason: 'apply settings entered the saver',
      );
      final toggleFuture = service.setEnabled(false);
      await pumpEventQueue(times: 20);
      gate.complete();

      final result = await applyFuture.timeout(const Duration(seconds: 2));
      await toggleFuture.timeout(const Duration(seconds: 2));
      await waitUntil(
        () => disk.started >= 2 && disk.active == 0,
        timeout: const Duration(seconds: 2),
        reason: 'both serialized settings saves settled',
      );

      expect(result.ok, isTrue, reason: result.message);
      expect(disk.maxActive, 1, reason: 'settings writes must not overlap');
      expect(disk.saved.map((setting) => setting.enabled), [true, false]);
      expect(service.settings.enabled, isFalse);
      expect(service.settings.baseUrl, 'https://new.example/v1');
      expect(service.settings.model, 'new-model');
      expect(disk.disk.enabled, isFalse);
      expect(disk.disk.baseUrl, 'https://new.example/v1');
      expect(disk.disk.model, 'new-model');
    });

    test('service preserves the latest toggle intent over a stale apply candidate', () async {
      final disk = _DiskAsr(
        const AsrSettings(
          enabled: false,
          baseUrl: 'https://old.example/v1',
          apiKeyRef: AsrSettings.apiKeyRefMemory,
          model: 'old-model',
          mode: AsrMode.batch,
        ),
      );
      final gate = Completer<void>();
      disk.gates[1] = gate;
      addTearDown(disk.releaseAll);
      final service = AsrService.forTesting(
        settingsLoader: disk.load,
        settingsSaver: disk.save,
        secretStore: MemoryAsrSecretStore(initial: 'sk-test-123456'),
        pcmPort: 0,
        logSink: (_) {},
      );
      addTearDown(service.dispose);
      await service.loadSettings();

      final toggleFuture = service.setEnabled(true);
      await waitUntil(
        () => disk.started == 1,
        reason: 'toggle save entered the saver',
      );
      final applyFuture = service.applySettings(
        const AsrSettings(
          enabled: false,
          baseUrl: 'https://new.example/v1',
          apiKeyRef: AsrSettings.apiKeyRefMemory,
          model: 'new-model',
          mode: AsrMode.batch,
        ),
      );
      await pumpEventQueue(times: 20);
      gate.complete();

      await toggleFuture.timeout(const Duration(seconds: 2));
      final result = await applyFuture.timeout(const Duration(seconds: 2));
      await waitUntil(
        () => disk.started >= 2 && disk.active == 0,
        timeout: const Duration(seconds: 2),
        reason: 'stale apply save settled',
      );

      expect(result.ok, isTrue, reason: result.message);
      expect(disk.maxActive, 1, reason: 'settings writes must not overlap');
      expect(service.settings.enabled, isTrue);
      expect(service.settings.baseUrl, 'https://new.example/v1');
      expect(service.settings.model, 'new-model');
      expect(disk.disk.enabled, isTrue);
      expect(disk.disk.baseUrl, 'https://new.example/v1');
      expect(disk.disk.model, 'new-model');

      await service.setEnabled(false);
      await _settleSaves(disk);
      expect(service.settings.enabled, isFalse);
      expect(service.settings.baseUrl, 'https://new.example/v1');
      expect(disk.disk.enabled, isFalse);
      expect(disk.disk.baseUrl, 'https://new.example/v1');
    });

    test('service rolls back setEnabled when the settings write fails', () async {
      final disk = _DiskAsr(
        const AsrSettings(
          enabled: false,
          baseUrl: 'https://old.example/v1',
          apiKeyRef: AsrSettings.apiKeyRefMemory,
          mode: AsrMode.batch,
        ),
      );
      disk.failOn.add(1);
      final service = AsrService.forTesting(
        settingsLoader: disk.load,
        settingsSaver: disk.save,
        secretStore: MemoryAsrSecretStore(initial: 'sk-test-123456'),
        pcmPort: 0,
        logSink: (_) {},
      );
      addTearDown(service.dispose);
      await service.loadSettings();

      await service.setEnabled(true).timeout(const Duration(seconds: 2));
      await _settleSaves(disk);
      expect(service.settings.enabled, isFalse);
      expect(disk.disk.enabled, isFalse);
      expect(disk.saved, isEmpty);
      expect(disk.maxActive, 1);

      await service.setEnabled(false);
      expect(
        disk.started,
        1,
        reason: 'after rollback the state is already disabled, so setEnabled(false) is a no-op',
      );
    });

    test('service setEnabled is a no-op when the effective state does not change', () async {
      final disk = _DiskAsr(const AsrSettings());
      final service = AsrService.forTesting(
        settingsLoader: disk.load,
        settingsSaver: disk.save,
        secretStore: MemoryAsrSecretStore(initial: 'sk-test-123456'),
        pcmPort: 0,
        logSink: (_) {},
      );
      addTearDown(service.dispose);
      await service.loadSettings();
      await service.setEnabled(true);
      await service.setEnabled(false);
      expect(disk.started, 0);
      expect(disk.maxActive, 0);
      expect(service.settings.enabled, isFalse);
    });

    test('controller serializes saveAsrSettings with a later toggle and rolls final state forward', () async {
      final disk = _DiskAsr(
        const AsrSettings(
          enabled: true,
          baseUrl: 'https://old.example/v1',
          apiKeyRef: AsrSettings.apiKeyRefMemory,
          model: 'old-model',
          mode: AsrMode.batch,
        ),
      );
      final gate = Completer<void>();
      disk.gates[1] = gate;
      addTearDown(disk.releaseAll);
      final service = AsrService.forTesting(
        settingsLoader: disk.load,
        settingsSaver: disk.save,
        secretStore: MemoryAsrSecretStore(initial: 'sk-test-123456'),
        httpClient: _okAsrHttpClient(),
        pcmPort: 0,
        logSink: (_) {},
      );
      addTearDown(service.dispose);
      await service.loadSettings();
      final ble = _ProbeBle();
      final wifi = _RaceWifi();
      final c = _TestWifiController(
        ble: ble,
        wifi: wifi,
        asrService: service,
      )..connected = true
       ..bound = true
       ..phase = AppPhase.ready
       ..asrEnabled = true;
      addTearDown(c.dispose);
      addTearDown(wifi.dispose);
      addTearDown(ble.dispose);

      final saveFuture = c.saveAsrSettings(
        const AsrSettings(
          enabled: true,
          baseUrl: 'https://new.example/v1',
          apiKeyRef: AsrSettings.apiKeyRefMemory,
          model: 'new-model',
          mode: AsrMode.batch,
        ),
      );
      await waitUntil(
        () => disk.started == 1,
        reason: 'controller save entered the saver',
      );
      final toggleFuture = c.setAsrEnabled(false);
      await pumpEventQueue(times: 20);
      expect(
        c.asrEnabled,
        isTrue,
        reason: 'a queued toggle must not commit its runtime state before the in-flight save finishes',
      );
      expect(
        disk.started,
        1,
        reason: 'the queued toggle must not enter the saver while the save is in flight',
      );
      gate.complete();

      final saveResult = await saveFuture.timeout(const Duration(seconds: 2));
      await toggleFuture.timeout(const Duration(seconds: 2));
      await _settleSaves(disk);

      expect(saveResult.ok, isTrue, reason: saveResult.message);
      expect(disk.maxActive, 1, reason: 'controller settings saves must not overlap');
      expect(c.asrEnabled, isFalse);
      expect(service.settings.enabled, isFalse);
      expect(service.settings.baseUrl, 'https://new.example/v1');
      expect(service.settings.model, 'new-model');
      expect(disk.disk.enabled, isFalse);
      expect(disk.disk.baseUrl, 'https://new.example/v1');
      expect(disk.disk.model, 'new-model');
    });

    test('controller preserves a latest toggle-on over a stale save candidate', () async {
      final disk = _DiskAsr(
        const AsrSettings(
          enabled: false,
          baseUrl: 'https://old.example/v1',
          apiKeyRef: AsrSettings.apiKeyRefMemory,
          model: 'old-model',
          mode: AsrMode.batch,
        ),
      );
      final gate = Completer<void>();
      disk.gates[1] = gate;
      addTearDown(disk.releaseAll);
      final service = AsrService.forTesting(
        settingsLoader: disk.load,
        settingsSaver: disk.save,
        secretStore: MemoryAsrSecretStore(initial: 'sk-test-123456'),
        httpClient: _okAsrHttpClient(),
        pcmPort: 0,
        logSink: (_) {},
      );
      addTearDown(service.dispose);
      await service.loadSettings();
      final ble = _ProbeBle();
      final wifi = _RaceWifi();
      final c = _TestWifiController(
        ble: ble,
        wifi: wifi,
        asrService: service,
      )..connected = true
       ..bound = true
       ..phase = AppPhase.ready;
      addTearDown(c.dispose);
      addTearDown(wifi.dispose);
      addTearDown(ble.dispose);

      final toggleFuture = c.setAsrEnabled(true);
      await waitUntil(
        () => disk.started >= 1,
        reason: 'toggle-on persistence entered the saver',
      );
      final saveFuture = c.saveAsrSettings(
        const AsrSettings(
          enabled: false,
          baseUrl: 'https://new.example/v1',
          apiKeyRef: AsrSettings.apiKeyRefMemory,
          model: 'new-model',
          mode: AsrMode.batch,
        ),
      );
      await pumpEventQueue(times: 20);
      expect(
        c.asrEnabled,
        isFalse,
        reason: 'a queued toggle-on must not publish its runtime state before persistence completes',
      );
      expect(
        disk.started,
        1,
        reason: 'a save queued behind an in-flight toggle must not enter the saver first',
      );
      gate.complete();

      await toggleFuture.timeout(const Duration(seconds: 2));
      final saveResult = await saveFuture.timeout(const Duration(seconds: 2));
      await _settleSaves(disk);

      expect(saveResult.ok, isTrue, reason: saveResult.message);
      expect(disk.maxActive, 1, reason: 'controller settings saves must not overlap');
      expect(c.asrEnabled, isTrue);
      expect(service.settings.enabled, isTrue);
      expect(service.settings.baseUrl, 'https://new.example/v1');
      expect(service.settings.model, 'new-model');
      expect(disk.disk.enabled, isTrue);
      expect(disk.disk.baseUrl, 'https://new.example/v1');
      expect(disk.disk.model, 'new-model');
    });

    test('controller rolls back asrEnabled when the queued toggle save fails', () async {
      final disk = _DiskAsr(
        const AsrSettings(
          enabled: false,
          baseUrl: 'https://old.example/v1',
          apiKeyRef: AsrSettings.apiKeyRefMemory,
          mode: AsrMode.batch,
        ),
      );
      disk.failOn.add(1);
      final service = AsrService.forTesting(
        settingsLoader: disk.load,
        settingsSaver: disk.save,
        secretStore: MemoryAsrSecretStore(initial: 'sk-test-123456'),
        httpClient: _okAsrHttpClient(),
        pcmPort: 0,
        logSink: (_) {},
      );
      addTearDown(service.dispose);
      await service.loadSettings();
      final ble = _ProbeBle();
      final wifi = _RaceWifi();
      final c = _TestWifiController(
        ble: ble,
        wifi: wifi,
        asrService: service,
      )..connected = true
       ..bound = true
       ..phase = AppPhase.ready;
      addTearDown(c.dispose);
      addTearDown(wifi.dispose);
      addTearDown(ble.dispose);

      await c.setAsrEnabled(true).timeout(const Duration(seconds: 2));
      await _settleSaves(disk);

      expect(disk.started, 1);
      expect(c.asrEnabled, isFalse);
      expect(service.settings.enabled, isFalse);
      expect(disk.disk.enabled, isFalse);
      expect(disk.maxActive, 1);
    });

    testWidgets('settings page keeps save consistent while save is in flight and the auto switch interactive', (
      tester,
    ) async {
      final controller = await _pumpAsrSettings(tester, asrEnabled: true);
      final gate = Completer<void>();
      controller.saveGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      await tester.enterText(_textFieldIn(_asrApiKeyKey), _legalKey);
      await tester.pump();
      final saveFinder = find.byKey(_asrSaveKey);
      await tester.ensureVisible(saveFinder);
      await tester.pump();
      await tester.tap(saveFinder);
      await tester.pump();
      expect(controller.saveCalls, hasLength(1));
      expect(
        tester.widget<ButtonStyleButton>(saveFinder).onPressed,
        isNull,
        reason: 'save must be disabled while the profile save is in flight',
      );
      expect(
        tester.widget<ButtonStyleButton>(find.byKey(_asrTestKey)).onPressed,
        isNull,
        reason: 'test must be disabled while the profile save is in flight',
      );
      await tester.tap(saveFinder, warnIfMissed: false);
      await tester.pump();
      expect(
        controller.saveCalls,
        hasLength(1),
        reason: 'repeated taps must not start a second profile save',
      );

      gate.complete();
      await tester.pumpAndSettle();
      expect(controller.saveCalls, hasLength(1));
      expect(controller.saveCalls.single.secretFields!.apiKey, _legalKey);
      expect(
        find.byKey(const ValueKey('settings-asr-profile-dialog')),
        findsNothing,
      );

      final switchFinder = find.byKey(
        const ValueKey('settings-asr-auto-switch'),
      );
      await tester.ensureVisible(switchFinder);
      await tester.pump();
      final switchWidget = tester.widget<Switch>(
        find.descendant(of: switchFinder, matching: find.byType(Switch)),
      );
      expect(
        switchWidget.onChanged,
        isNotNull,
        reason: 'an enabled auto switch can always be turned off',
      );
      await tester.tap(
        find.descendant(of: switchFinder, matching: find.byType(Switch)),
      );
      await tester.pump();
      expect(controller.toggleValues, <bool>[false]);
      expect(controller.asrEnabled, isFalse);
      expect(tester.takeException(), isNull);
    });
  });

  group('ASR production log sanitization', () {
    test('production service probe and log file sanitize a stored unsafe key', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      const badKey = 'sk-$_headMarker\n$_tailMarker';
      await _settingsFile.parent.create(recursive: true);
      await _settingsFile.writeAsString(
        jsonEncode(<String, Object?>{
          'enabled': true,
          'baseUrl': server.baseUrl,
          'apiKeyRef': AsrSettings.apiKeyRefFile,
          'model': 'test-model',
          'mode': AsrMode.batch.name,
        }),
      );
      await _appKeyFile.parent.create(recursive: true);
      await _appKeyFile.writeAsString(badKey, flush: true);

      final service = AsrService.instance;
      final availability = await service.probe().timeout(
        const Duration(seconds: 5),
      );
      expect(availability.available, isFalse);
      final detail = service.healthDetail.value ?? '';
      _expectSanitized(
        '${availability.reason ?? ''}\n$detail',
        [_headMarker, _tailMarker],
      );
      expect(
        detail,
        matches(RegExp(r'API Key|密钥|Key', caseSensitive: false)),
      );
      final logFile = File(AppPaths.logsPath('soundcore-asr.log'));
      expect(
        await logFile.exists(),
        isTrue,
        reason: 'a failed probe must be logged to soundcore-asr.log',
      );
      final logText = await logFile.readAsString();
      _expectSanitized(logText, [_headMarker, _tailMarker]);
      expect(logText, contains('[ASR]'));
      await service.dispose().timeout(const Duration(seconds: 3));
    });
  });
}

/// Deterministic journal store: gates the first load and records writes/clears
/// so a stale pendingBatch clear can be ordered against a newer session write.
class _GatedJournalStore extends WifiExportJournalStore {
  _GatedJournalStore(this.oldPlan);

  final WifiExportPlan oldPlan;
  Completer<void>? firstLoadGate;
  final Completer<void> firstLoadEntered = Completer<void>();
  final Completer<void> newWriteDone = Completer<void>();
  WifiExportPlan? current;
  int loadCalls = 0;
  int writeCalls = 0;
  int clearCalls = 0;
  final List<String> events = <String>[];

  @override
  Future<WifiExportPlan?> load() async {
    loadCalls++;
    final call = loadCalls;
    events.add('load-$call');
    if (call == 1) {
      if (!firstLoadEntered.isCompleted) firstLoadEntered.complete();
      final gate = firstLoadGate;
      if (gate != null) await gate.future;
    }
    return oldPlan;
  }

  @override
  Future<void> write(WifiExportPlan plan) async {
    writeCalls++;
    events.add('write');
    current = plan;
    if (!newWriteDone.isCompleted) newWriteDone.complete();
  }

  @override
  Future<void> clear() async {
    clearCalls++;
    events.add('clear');
    current = null;
  }
}

class _ManualBle {
  final StreamController<DecodedPacket> _controller =
      StreamController<DecodedPacket>.broadcast(sync: true);
  final List<List<int>> writes = <List<int>>[];
  bool autoReplyReady = false;
  int configWrites = 0;
  int closeWrites = 0;
  Completer<void>? closeGate;
  Completer<void>? closeEntered;

  Stream<DecodedPacket> get stream => _controller.stream;
  bool get hasListener => _controller.hasListener;

  Future<void> write(List<int> frame) async {
    writes.add(List<int>.from(frame));
    if (frame.length < 7) return;
    if (frame[5] == RxCmd.transportType && frame[6] == RxCmd.wifiConfigId) {
      configWrites++;
      if (autoReplyReady) replyReady();
      return;
    }
    if (frame[5] == RxCmd.transportType && frame[6] == RxCmd.wifiCloseId) {
      closeWrites++;
      final gate = closeGate;
      if (gate != null) {
        final entered = closeEntered;
        if (entered != null && !entered.isCompleted) entered.complete();
        await gate.future;
      }
    }
  }

  void replyReady() {
    if (_controller.isClosed) return;
    _controller.add(_wifiConfigReply(success: true));
  }

  Future<void> dispose() => _controller.close();
}

const int _replyWifiPort = 4433;

DecodedPacket _wifiConfigReply({required bool success}) {
  final raw = Uint8List(17);
  final status = success ? 0x01 : 0x00;
  raw[4] = status;
  raw[5] = RxCmd.transportType;
  raw[6] = RxCmd.wifiConfigId;
  raw[9] = 1;
  raw[10] = 4;
  raw[11] = 168;
  raw[12] = 192;
  raw[13] = _replyWifiPort & 0xFF;
  raw[14] = (_replyWifiPort >> 8) & 0xFF;
  return DecodedPacket(
    raw: raw,
    statusByte: status,
    cmdType: RxCmd.transportType,
    cmdId: RxCmd.wifiConfigId,
    payload: Uint8List(0),
  );
}

class _RecordingJoiner implements WifiAutoJoiner {
  int joinCalls = 0;
  int restoreCalls = 0;
  final List<String> joinSsids = <String>[];

  @override
  Future<bool> get canAutoJoin async => true;

  @override
  Future<WifiAutoJoinStatus> joinHidden({
    required String ssid,
    required String password,
    Future<bool> Function()? confirmOnHotspot,
  }) async {
    joinCalls++;
    joinSsids.add(ssid);
    return WifiAutoJoinStatus.joined;
  }

  @override
  Future<WifiRestoreResult> restorePrevious({
    Future<bool> Function()? isOnHotspot,
  }) async {
    restoreCalls++;
    return WifiRestoreResult.restored;
  }

  @override
  Future<WifiPrepareResult> prepareSession({
    required String targetSsid,
    required String deviceIp,
  }) async => const WifiPrepareResult.unknown();

  @override
  Future<WifiLeaveResult> leave({
    Future<bool> Function()? isOnHotspot,
  }) async => WifiLeaveResult.left;

  @override
  Future<void> clearSession() async {}

  @override
  Future<void> leaveForShutdown() async {}

  @override
  Future<WifiRecoveryResult> recoverInterruptedSession({
    Future<bool> Function()? isOnHotspot,
  }) async => const WifiRecoveryResult(WifiRecoveryOutcome.none);
}

class _GatedLoopbackDevice {
  _GatedLoopbackDevice._(this._server, this.endpoint);

  final HttpServer _server;
  final WifiEndpoint endpoint;
  final List<WebSocket> _sockets = <WebSocket>[];
  final Completer<void> responseGate = Completer<void>();
  final Completer<void> requestSeen = Completer<void>();
  bool closeOnRequest = false;
  bool _closed = false;

  static Future<_GatedLoopbackDevice> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final device = _GatedLoopbackDevice._(
      server,
      WifiEndpoint(
        ssid: 'test',
        password: 'test',
        ip: '127.0.0.1',
        port: server.port,
      ),
    );
    server.listen((request) {
      unawaited(() async {
        try {
          final ws = await WebSocketTransformer.upgrade(request);
          device._sockets.add(ws);
          ws.listen(
            (message) {
              if (device._closed || message is! String) return;
              final fileId = _requestFileId(message);
              if (fileId == null) return;
              if (!device.requestSeen.isCompleted) {
                device.requestSeen.complete();
              }
              unawaited(() async {
                await device.responseGate.future;
                if (device._closed) return;
                if (device.closeOnRequest) {
                  try {
                    await ws.close(1011, 'simulated link failure');
                  } catch (_) {}
                  return;
                }
                ws.add(_rxFrame(0x1A, 0x07, _shortHeadPayload(fileId, 166)));
                ws.add(_rxFrame(0x1A, 0x08, _plainSlicePayload(0)));
                ws.add(_rxFrame(0x1A, 0x0A, const <int>[]));
              }());
            },
            onError: (Object _) {},
            cancelOnError: false,
          );
        } catch (_) {}
      }());
    });
    return device;
  }

  Future<void> close() async {
    _closed = true;
    if (!responseGate.isCompleted) responseGate.complete();
    for (final socket in _sockets) {
      try {
        await socket.close();
      } catch (_) {}
    }
    await _server.close(force: true);
  }
}

int? _requestFileId(String message) {
  final cleaned = message.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
  if (cleaned.length != 36) return null;
  final bytes = <int>[
    for (var i = 0; i < 18; i++)
      int.parse(cleaned.substring(i * 2, i * 2 + 2), radix: 16),
  ];
  if (bytes[5] != 0x1A || bytes[6] != 0x07) return null;
  return bytes[13] | (bytes[14] << 8) | (bytes[15] << 16) | (bytes[16] << 24);
}

Uint8List _rxFrame(int cmdType, int cmdId, List<int> payload) {
  final totalLength = 10 + payload.length;
  final bytes = <int>[
    0x09,
    0xFF,
    0x00,
    0x00,
    0x01,
    cmdType,
    cmdId,
    totalLength & 0xFF,
    (totalLength >> 8) & 0xFF,
    ...payload,
  ];
  var sum = 0;
  for (final b in bytes) {
    sum = (sum + (b & 0xFF)) & 0xFF;
  }
  bytes.add(sum);
  return Uint8List.fromList(bytes);
}

Uint8List _shortHeadPayload(int fileId, int fileSize) {
  final payload = Uint8List(17);
  _writeU32(payload, 0, fileId);
  _writeU32(payload, 4, fileSize);
  return payload;
}

Uint8List _plainSlicePayload(int seq) {
  final payload = Uint8List(166);
  _writeU32(payload, 0, seq);
  payload[4] = 0;
  payload[5] = 0xbc;
  payload.fillRange(6, 166, seq + 1);
  return payload;
}

void _writeU32(Uint8List target, int offset, int value) {
  target[offset] = value & 0xFF;
  target[offset + 1] = (value >> 8) & 0xFF;
  target[offset + 2] = (value >> 16) & 0xFF;
  target[offset + 3] = (value >> 24) & 0xFF;
}

class _RaceBle extends FakeBleServiceBase {
  _RaceBle() : super(connectedFlag: true);

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {}

  @override
  Future<void> disconnect() async {
    connectedFlag = false;
    if (!connectionController.isClosed) connectionController.add(false);
  }

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}

class _RaceWifi extends WifiExportService {
  _RaceWifi() : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final StreamController<ExportProgress> _progress =
      StreamController<ExportProgress>.broadcast();
  int openCalls = 0;
  int cancelCalls = 0;
  bool invokeOnConfigured = false;
  Completer<void>? cancelGate;

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  @override
  Future<WifiEndpoint> openSoftAp({
    String? ssid,
    String? password,
    Duration timeout = const Duration(seconds: 45),
    Duration startupDelay = WifiExportService.softApStartupDelay,
    Future<void> Function()? onConfigured,
  }) async {
    openCalls++;
    final index = openCalls;
    final ep = WifiEndpoint(
      ssid: 'WiFi-$index',
      password: 'pw-$index',
      ip: '192.168.4.$index',
      port: 4433 + index,
    );
    _progress.add(
      ExportProgress(
        phase: ExportPhase.openingSoftAp,
        message: '正在开启设备 SoftAP…',
        ssid: ep.ssid,
        password: ep.password,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    _progress.add(
      ExportProgress(
        phase: ExportPhase.awaitJoin,
        message: '设备热点启动中…',
        ssid: ep.ssid,
        password: ep.password,
        endpoint: ep,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    if (invokeOnConfigured && onConfigured != null) await onConfigured();
    return ep;
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
    _progress.add(
      ExportProgress(phase: ExportPhase.idle, message: '已取消导出'),
    );
    final gate = cancelGate;
    if (gate != null) await gate.future;
  }

  @override
  Future<WifiExportPlan?> pendingBatch() async => null;

  @override
  Future<List<String>> transferFiles({
    required WifiEndpoint endpoint,
    required List<OfflineFileEntry> files,
    bool useSsl = true,
  }) async => const <String>[];

  @override
  Future<void> discardPendingBatch() async {}

  @override
  Future<bool> waitForSoftApNetwork({
    required WifiEndpoint endpoint,
    Duration interval = WifiExportService.softApProbeInterval,
    Duration timeout = WifiExportService.softApProbeTimeout,
    Future<bool> Function(WifiEndpoint endpoint)? probe,
  }) async => true;

  @override
  Future<void> dispose() async {
    if (!_progress.isClosed) await _progress.close();
  }
}

class _TestWifiController extends RecorderController {
  _TestWifiController({
    required BleService ble,
    required WifiExportService wifi,
    super.asrService,
    Duration probeTimeout = const Duration(milliseconds: 60),
  }) : super(
         loadPersistedState: false,
         ble: ble,
         wifi: wifi,
         audioProfileSink: (_) async {},
         persistedDeviceLoader: () async =>
             (bound: false, device: null, info: null),
         fileListQuietWindow: const Duration(milliseconds: 10),
         fileListPageTimeout: const Duration(milliseconds: 100),
         fileListRunTimeout: const Duration(milliseconds: 200),
         deviceStartProbeTimeout: probeTimeout,
       );

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> startScan() async {}

  @override
  Future<void> stopScan() async {}
}


class _ProbeBle extends FakeBleServiceBase {
  _ProbeBle() : super(connectedFlag: true);

  final List<List<int>> writes = <List<int>>[];
  Completer<void>? infoGate;
  bool infoAutoReply = true;
  bool infoRecording = false;
  int _rxSeq = 0;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  int get rxSeq => _rxSeq;

  int get infoWrites => writes.where(_isDeviceInfoFrame).length;
  int get startWrites => writes.where(_isStartFrame).length;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    if (_isDeviceInfoFrame(frame)) {
      final gate = infoGate;
      if (gate != null) await gate.future;
      if (identical(infoGate, gate)) infoGate = null;
      if (infoAutoReply) {
        _rxSeq++;
        final raw = Uint8List(66);
        raw[9] = 0;
        raw[10] = 8;
        raw[11] = 1;
        raw[59] = infoRecording ? 1 : 0;
        packetController.add(
          DecodedPacket(
            raw: raw,
            statusByte: 1,
            cmdType: 0x01,
            cmdId: 0x01,
            payload: Uint8List(0),
            rxSeq: _rxSeq,
          ),
        );
      }
    }
  }

  void releaseInfo(bool recording) {
    infoRecording = recording;
    infoAutoReply = true;
    final gate = infoGate;
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  @override
  Future<void> disconnect() async {
    connectedFlag = false;
    if (!connectionController.isClosed) connectionController.add(false);
  }

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}

bool _isDeviceInfoFrame(List<int> frame) =>
    frame.length > 6 && frame[5] == 0x01 && frame[6] == 0x01;

bool _isStartFrame(List<int> frame) =>
    frame.length > 9 && frame[5] == 0x18 && frame[6] == 0x82 && frame[9] == 0x01;

WifiExportPlan _pendingPlan(int fileId) => WifiExportPlan(
  targetDir: _root.exportsDir.path,
  items: [WifiExportPlanItem(fileId: fileId, payloadBytes: 160)],
);

class _ContinueWifi extends WifiExportService {
  _ContinueWifi({this.plan})
    : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final WifiExportPlan? plan;
  final StreamController<ExportProgress> _progress =
      StreamController<ExportProgress>.broadcast();
  Completer<void>? pendingGate;
  bool pendingEntered = false;
  Completer<void>? openGate;
  final Completer<void> openEntered = Completer<void>();
  int pendingCalls = 0;
  int openCalls = 0;
  bool waitNetworkResult = true;
  List<String> continuePaths = const <String>[];

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  @override
  Future<WifiExportPlan?> pendingBatch() async {
    pendingCalls++;
    pendingEntered = true;
    final gate = pendingGate;
    if (gate != null) await gate.future;
    return plan;
  }

  @override
  Future<WifiEndpoint> openSoftAp({
    String? ssid,
    String? password,
    Duration timeout = const Duration(seconds: 45),
    Duration startupDelay = WifiExportService.softApStartupDelay,
    Future<void> Function()? onConfigured,
  }) async {
    openCalls++;
    if (!openEntered.isCompleted) openEntered.complete();
    final ep = WifiEndpoint(
      ssid: 'WiFi-continue-$openCalls',
      password: 'pw-continue',
      ip: '192.168.4.1',
      port: 4433,
    );
    _progress.add(
      ExportProgress(
        phase: ExportPhase.openingSoftAp,
        message: '正在开启设备 SoftAP…',
        ssid: ep.ssid,
        password: ep.password,
      ),
    );
    final gate = openGate;
    if (gate != null) await gate.future;
    _progress.add(
      ExportProgress(
        phase: ExportPhase.awaitJoin,
        message: '设备热点启动中…',
        ssid: ep.ssid,
        password: ep.password,
        endpoint: ep,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    return ep;
  }

  @override
  Future<bool> waitForSoftApNetwork({
    required WifiEndpoint endpoint,
    Duration interval = WifiExportService.softApProbeInterval,
    Duration timeout = WifiExportService.softApProbeTimeout,
    Future<bool> Function(WifiEndpoint endpoint)? probe,
  }) async => waitNetworkResult;

  @override
  Future<List<String>> continuePendingBatch() async => continuePaths;

  @override
  Future<void> discardPendingBatch() async {}

  @override
  Future<void> cancel() async {
    _progress.add(
      ExportProgress(phase: ExportPhase.idle, message: '已取消导出'),
    );
  }

  @override
  Future<void> dispose() async {
    if (!_progress.isClosed) await _progress.close();
  }
}

class _ContinueController extends _TestWifiController {
  _ContinueController({
    required super.ble,
    required super.wifi,
    this.handshakeResult = true,
  });

  bool handshakeResult;
  int handshakeCalls = 0;
  Completer<void>? handshakeGate;

  @override
  Future<bool> establishEncryptSession({
    Duration timeout = const Duration(seconds: 12),
  }) async {
    handshakeCalls++;
    // Shared handshake publishes ready on success, failure and timeout.
    phase = AppPhase.ready;
    encryptReady = false;
    notifyListeners();
    final gate = handshakeGate;
    if (gate != null) await gate.future;
    encryptReady = handshakeResult;
    return handshakeResult;
  }
}


class _DetailFakeController extends RecorderController {
  _DetailFakeController() : super(loadPersistedState: false);

  final Map<String, RecordingViewData> views = <String, RecordingViewData>{};
  final Map<String, Duration?> localDurations = <String, Duration?>{};
  RecordingReference? current;
  bool unknownTake = false;
  final List<String> playCalls = <String>[];
  final List<int?> playFileIds = <int?>[];
  final List<Duration> seeks = <Duration>[];
  final List<Duration> seeksTo = <Duration>[];

  @override
  RecordingReference? get currentRecordingReference => current;

  @override
  bool get deviceTakeMayBeOpen => unknownTake;

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);

  @override
  Duration? localDurationForPath(String path) => localDurations[path];

  @override
  Future<void> playExported(String path, {int? fileId}) async {
    playCalls.add(path);
    playFileIds.add(fileId);
    if (playingPath == path) {
      isPlaying = !isPlaying;
    } else {
      playingPath = path;
      isPlaying = true;
      position = Duration.zero;
      duration = const Duration(minutes: 1);
    }
    notifyListeners();
  }

  @override
  Future<void> seekBy(Duration delta) async {
    seeks.add(delta);
  }

  @override
  Future<void> seekTo(Duration target) async {
    seeksTo.add(target);
  }

  @override
  bool get asrConfigured => false;

  @override
  bool get isExporting => false;

  @override
  bool get isWifiExportSession => false;

  @override
  bool get autoTransferActive => false;

  @override
  bool get canDownloadOverBle => false;

  @override
  BleDownloadProgress? get bleDownloadProgress => null;

  @override
  int? get activeBleDownloadFileId => null;
}

class _CountFilesController extends RecorderController {
  _CountFilesController() : super(loadPersistedState: false);

  bool unknownTake = false;
  int recordingViews = 0;
  final Set<String?> viewedPaths = <String?>{};

  void resetViews() {
    recordingViews = 0;
    viewedPaths.clear();
  }

  @override
  bool get deviceTakeMayBeOpen => unknownTake;

  @override
  RecordingReference? get currentRecordingReference => null;

  @override
  RecordingViewData recordingView(RecordingReference reference) {
    recordingViews++;
    viewedPaths.add(reference.path);
    return super.recordingView(reference);
  }
}

Future<void> _pumpDetail(
  WidgetTester tester,
  RecorderController controller,
  RecordingReference reference,
) async {
  tester.view.physicalSize = const Size(700, 600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: controller,
      child: MaterialApp(
        theme: AppTheme.light,
        home: Scaffold(
          body: RecordingDetailScreen(
            reference: reference,
            embedded: true,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

FocusNode _detailFocusFor(WidgetTester tester, RecordingReference reference) {
  return Focus.of(
    tester.element(find.byKey(ValueKey('recording-detail-${reference.key}'))),
  );
}

Finder _menuItemFinder(String label) => find.ancestor(
  of: find.text(label),
  matching: find.byWidgetPredicate(
    (widget) => widget is PopupMenuItem<String>,
  ),
);

bool _menuItemEnabled(WidgetTester tester, String label) {
  final finder = _menuItemFinder(label);
  expect(finder, findsOneWidget);
  return tester.widget<PopupMenuItem<String>>(finder).enabled;
}

Future<void> _pumpFilesBody(
  WidgetTester tester,
  RecorderController controller,
) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: controller,
      child: MaterialApp(
        theme: AppTheme.light,
        home: const Scaffold(body: FilesBody()),
      ),
    ),
  );
  await tester.pump();
}
