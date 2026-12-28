// Public API contract for transcription destination identity.
//
// Covers the pure destination value type builders, canonical option
// signatures, equality, localized descriptions and change fragments, the
// AsrService destination getter and its credential serial bumps, the ready
// local-transcription client destination, and the additive outcome/status/
// pending shapes. Every test is offline and uses temporary directories only.
import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_destination.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_provider_registry.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_secret_bundle_store.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/platform/transcription_engine_service.dart';
import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:anker_recorder/platform/transcription_model_store.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/asr_profile_transaction.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

final AppLocalizations _zh = lookupAppLocalizations(const Locale('zh'));
final AppLocalizations _en = lookupAppLocalizations(const Locale('en'));

const MethodChannel _keychainChannel = MethodChannel(
  KeychainAsrSecretStore.channelName,
);

const String _baseUrl = 'http://127.0.0.1:8390';

void _ignoreLog(String message) {}

AsrProfile _profile({
  String id = 'p_one',
  String label = 'Label One',
  String provider = AsrProviderIds.openAi,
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
  String id = AsrLocalEngineOptions.profileId,
  String label = 'Local engine',
  String? modelId = TranscriptionModelCatalog.defaultModelId,
  String? offlineModelId,
  String baseUrl = '',
  String language = '',
  AsrMode mode = AsrMode.batch,
  Map<String, Object?> extraOptions = const <String, Object?>{},
  String? secretRef,
}) => AsrProfile(
  id: id,
  label: label,
  provider: AsrProviderIds.inference,
  baseUrl: baseUrl,
  model: '',
  language: language,
  mode: mode,
  options: <String, Object?>{
    AsrLocalEngineOptions.optionEngine: AsrLocalEngineOptions.enginePcm2text,
    AsrLocalEngineOptions.optionModelId: ?modelId,
    AsrLocalEngineOptions.optionOfflineModelId: ?offlineModelId,
    ...extraOptions,
  },
  secretRef: secretRef,
);

TranscriptionDestination _dest({
  String profileId = 'p_matrix',
  String provider = AsrProviderIds.openAi,
  String mode = 'auto',
  String scheme = 'https',
  String host = 'api.example.com',
  int port = 443,
  String basePath = '/v1',
  String model = 'whisper-1',
  String engineKind = '',
  String optionsSignature = '',
  String credentialScope = 'p_matrix|memory:p_matrix',
  int credentialVersion = 0,
  String? label = 'Matrix',
}) => TranscriptionDestination(
  profileId: profileId,
  provider: provider,
  mode: mode,
  scheme: scheme,
  host: host,
  port: port,
  basePath: basePath,
  model: model,
  engineKind: engineKind,
  optionsSignature: optionsSignature,
  credentialScope: credentialScope,
  credentialVersion: credentialVersion,
  label: label,
);

class _RecordingBundleStore implements AsrSecretBundleStore {
  _RecordingBundleStore(this.inner);

  final MemoryAsrSecretBundleStore inner;
  final List<String> ops = <String>[];

  @override
  AsrSecretBackend get backend => inner.backend;

  @override
  Future<bool> exists() {
    ops.add('exists');
    return inner.exists();
  }

  @override
  Future<AsrSecretProbe> probe() {
    ops.add('probe');
    return inner.probe();
  }

  @override
  Future<AsrSecretBundle?> read() {
    ops.add('read');
    return inner.read();
  }

  @override
  Future<bool> write(AsrSecretBundle bundle) {
    ops.add('write');
    return inner.write(bundle);
  }

  @override
  Future<void> delete() {
    ops.add('delete');
    return inner.delete();
  }
}

class _AlwaysFailWriteStore implements AsrSecretBundleStore {
  _AlwaysFailWriteStore();

  final MemoryAsrSecretBundleStore _inner = MemoryAsrSecretBundleStore();
  bool failWrites = true;

  @override
  AsrSecretBackend get backend => _inner.backend;

  @override
  Future<bool> exists() => _inner.exists();

  @override
  Future<AsrSecretProbe> probe() => _inner.probe();

  @override
  Future<AsrSecretBundle?> read() => _inner.read();

  @override
  Future<bool> write(AsrSecretBundle bundle) async =>
      failWrites ? false : _inner.write(bundle);

  @override
  Future<void> delete() => _inner.delete();
}

class _FailOnceSaveProfileStore extends AsrProfileStore {
  _FailOnceSaveProfileStore({
    required super.fileResolver,
    required super.legacyFileResolver,
    super.journal,
  });

  bool _failedOnce = false;

  @override
  Future<bool> save(AsrProfilesDocument doc) async {
    if (!_failedOnce) {
      _failedOnce = true;
      return false;
    }
    return super.save(doc);
  }
}

class _FailOnceClearJournal extends AsrSecretSaveJournal {
  bool _failed = false;

  @override
  Future<bool> clear() async {
    if (!_failed) {
      _failed = true;
      return false;
    }
    return super.clear();
  }
}

class _ControlledSaver {
  bool failNext = false;
  int calls = 0;
  final List<AsrSettings> saved = <AsrSettings>[];

  Future<void> call(AsrSettings settings) async {
    calls++;
    if (failNext) {
      failNext = false;
      throw StateError('settings save failed');
    }
    saved.add(settings);
  }
}

class _ForbiddenHttpClient extends AsrHttpClient {
  int calls = 0;

  @override
  Future<AsrHttpResult> get(
    Uri uri, {
    String? bearer,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    calls++;
    throw StateError('unexpected HTTP GET');
  }

  @override
  Future<AsrHttpResult> send(
    AsrBatchRequest request, {
    Duration timeout = const Duration(seconds: 15),
    Duration? inactivityTimeout,
    AsrRequestAbort? abort,
  }) async {
    calls++;
    throw StateError('unexpected HTTP request');
  }
}

class _FakeKeychain {
  final List<MethodCall> calls = <MethodCall>[];
  String? stored;
  bool available = true;

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_keychainChannel, (call) async {
          calls.add(call);
          switch (call.method) {
            case 'probe':
              return <String, Object?>{'available': available};
            case 'get':
              return stored;
            case 'set':
              final args = call.arguments;
              final value = args is Map ? args['value'] : null;
              if (value is String && value.isNotEmpty) {
                stored = value;
                return true;
              }
              return false;
            case 'delete':
              stored = null;
              return null;
            case 'exists':
              return stored != null;
            default:
              return null;
          }
        });
  }

  void dispose() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_keychainChannel, null);
  }
}

class _ReadyModelStore extends TranscriptionModelStore {
  _ReadyModelStore(this.modelDir);

  final String modelDir;

  @override
  Future<void> refresh() async {}

  @override
  TranscriptionModelState stateFor(String modelId) => TranscriptionModelState(
    modelId: modelId,
    status: TranscriptionModelStatus.ready,
    downloadedBytes: 1,
    totalBytes: 1,
  );

  @override
  bool isReady(String modelId) => true;

  @override
  Future<Directory?> readyDirectory(TranscriptionModel model) async =>
      Directory(modelDir);
}

class _StubEngineService extends TranscriptionEngineService {
  _StubEngineService() : super.forTesting(logSink: _ignoreLog);

  int ensureCalls = 0;
  int stopCalls = 0;
  final List<int> ports = <int>[41001, 41002, 41003];
  final List<String> tokens = <String>['token-alpha', 'token-beta', 'token-gamma'];

  @override
  Future<TranscriptionEngineEndpoint> ensureReady({
    required String modelId,
    required String modelPath,
    String language = 'auto',
    int idleTimeoutSeconds = 120,
    String? context,
    int? maxSeconds,
  }) async {
    final index = ensureCalls < ports.length ? ensureCalls : ports.length - 1;
    ensureCalls++;
    return TranscriptionEngineEndpoint(
      baseUrl: Uri.parse('http://127.0.0.1:${ports[index]}'),
      token: tokens[index],
    );
  }

  @override
  Future<void> stop({Duration grace = const Duration(milliseconds: 300)}) async {
    stopCalls++;
  }

  @override
  Future<void> dispose() async {}
}

class _RequiresBaseUrlAdapter implements AsrProviderAdapter {
  static const String providerId = 'testRequiresBaseUrl';

  @override
  String get id => providerId;

  @override
  AsrProviderCapabilities get capabilities =>
      const AsrProviderCapabilities(requiresBaseUrl: true);

  @override
  AsrSecretSchema get secretSchema => const AsrSecretSchema(
    modes: <String, AsrSecretMode>{'none': AsrSecretMode()},
    defaultMode: 'none',
  );

  @override
  AsrPreparationPlan plan(AsrProfile profile) => AsrPreparationPlan.none;

  @override
  AsrBatchRequest buildBatch(
    AsrProfile profile,
    AsrSecretBundle secret, {
    required Uint8List wav16k,
    AsrRequestPriority priority = AsrRequestPriority.offline,
  }) => throw UnimplementedError();

  @override
  String parseBatchResponse(
    int status,
    Map<String, String> headers,
    String body,
  ) => throw UnimplementedError();

  @override
  AsrStreamSession openStream(
    AsrProfile profile,
    AsrSecretBundle secret,
    AsrStreamOutput out,
  ) => throw UnimplementedError();
}

class _NoopBle extends FakeBleServiceBase {
  _NoopBle() : super(connectedFlag: false);
}

class _Env {
  _Env({
    required this.dir,
    required this.profileFile,
    required this.journalFile,
    required this.store,
    required this.journal,
    required this.memory,
    required this.fileStore,
    required this.http,
    required this.saver,
    required this.logs,
    required this.service,
  });

  final Directory dir;
  final File profileFile;
  final File journalFile;
  final AsrProfileStore store;
  final AsrSecretSaveJournal journal;
  final MemoryAsrSecretBundleStore memory;
  final FileAsrSecretStore fileStore;
  final _ForbiddenHttpClient http;
  final _ControlledSaver saver;
  final List<String> logs;
  final AsrService service;
  bool _disposed = false;

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await service.dispose();
    await AsrProfileStore.debugDrainPendingWrites();
    if (AsrSecretSaveJournal.debugFileOverride?.path == journalFile.path) {
      AsrSecretSaveJournal.debugFileOverride = null;
    }
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {
      // Best effort cleanup.
    }
  }
}

Future<_Env> _boot({
  AsrProfilesDocument? document,
  String? rawProfileJson,
  AsrSecretBundle? initialBundle,
  AsrSecretBundleStore? profileSecretStore,
  AsrSecretSaveJournal? journal,
  AsrSecretStore? secretStore,
  AsrSettingsLoader? settingsLoader,
  bool profiles = true,
  bool failFirstProfileSave = false,
  TranscriptionEngineService? engine,
  TranscriptionModelStore? modelStore,
}) async {
  if ((engine == null) != (modelStore == null)) {
    throw ArgumentError('engine and modelStore must be supplied together');
  }
  final dir = await Directory.systemTemp.createTemp('anker_dest_api_');
  final journalFile = File(p.join(dir.path, 'asr_secret_save.json'));
  AsrSecretSaveJournal.debugFileOverride = journalFile;
  final j = journal ?? const AsrSecretSaveJournal();
  final profileFile = File(p.join(dir.path, 'asr_profiles.json'));
  File profileFileResolver() => profileFile;
  Future<File> legacyResolver() async =>
      File(p.join(dir.path, 'asr_settings.json'));

  final seedStore = AsrProfileStore(
    fileResolver: () async => profileFileResolver(),
    legacyFileResolver: legacyResolver,
    journal: j,
  );
  if (rawProfileJson != null) {
    await profileFile.writeAsString(rawProfileJson, flush: true);
  } else if (document != null) {
    final seeded = await seedStore.save(document);
    if (!seeded) throw StateError('failed to seed the profiles document');
  }
  final store = failFirstProfileSave
      ? _FailOnceSaveProfileStore(
          fileResolver: () async => profileFileResolver(),
          legacyFileResolver: legacyResolver,
          journal: j,
        )
      : seedStore;
  final memory = MemoryAsrSecretBundleStore(initial: initialBundle);
  final fileStore = FileAsrSecretStore(
    fileResolver: () async => File(p.join(dir.path, 'asr_api_key')),
  );
  final http = _ForbiddenHttpClient();
  final saver = _ControlledSaver();
  final logs = <String>[];
  final service = AsrService.forTesting(
    settingsLoader: settingsLoader ?? () async => const AsrSettings(),
    settingsSaver: saver.call,
    secretStore: secretStore,
    httpClient: http,
    pcmPort: 0,
    profileStore: profiles ? store : null,
    profileTransaction: profiles
        ? AsrProfileTransaction(profileStore: store, journal: j)
        : null,
    profileSecretStore: profiles ? (profileSecretStore ?? memory) : null,
    saveJournal: j,
    logSink: logs.add,
    keychainChannel: _keychainChannel,
    fileStore: fileStore,
    transcriptionEngineService: engine,
    transcriptionModelStore: modelStore,
  );
  final env = _Env(
    dir: dir,
    profileFile: profileFile,
    journalFile: journalFile,
    store: store,
    journal: j,
    memory: memory,
    fileStore: fileStore,
    http: http,
    saver: saver,
    logs: logs,
    service: service,
  );
  addTearDown(env.dispose);
  return env;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late AppTestRoot root;
  late _FakeKeychain keychain;

  setUpAll(() async {
    root = await installAppTestRoot('anker_dest_api_');
  });

  tearDownAll(() async {
    await AsrProfileStore.debugDrainPendingWrites();
    await removeAppTestRoot(root);
  });

  setUp(() {
    keychain = _FakeKeychain()..install();
    AsrSecretSaveJournal.debugFileOverride = null;
    AsrProviderRegistry.resetBuiltIns();
  });

  tearDown(() {
    keychain.dispose();
    AsrProviderRegistry.resetBuiltIns();
    AsrSecretSaveJournal.debugFileOverride = null;
  });

  group('builders', () {
    test('profile builder normalizes every provider identity', () {
      final inference = _profile(
        id: 'p_infer',
        label: 'Inference',
        provider: AsrProviderIds.inference,
        baseUrl: 'http://127.0.0.1:8080/',
        model: 'whisper-1',
        mode: AsrMode.batch,
        secretRef: 'memory:p_infer',
      );
      final inferenceDest = transcriptionDestinationForProfile(
        inference,
        credentialVersion: 3,
      )!;
      expect(inferenceDest.profileId, 'p_infer');
      expect(inferenceDest.provider, AsrProviderIds.inference);
      expect(inferenceDest.mode, 'batch');
      expect(inferenceDest.scheme, 'http');
      expect(inferenceDest.host, '127.0.0.1');
      expect(inferenceDest.port, 8080);
      expect(inferenceDest.basePath, '');
      expect(inferenceDest.model, 'whisper-1');
      expect(inferenceDest.engineKind, '');
      expect(inferenceDest.optionsSignature, '');
      expect(inferenceDest.credentialScope, 'p_infer|memory:p_infer');
      expect(inferenceDest.credentialVersion, 3);
      expect(inferenceDest.label, 'Inference');
      expect(inferenceDest.isLocalEngine, isFalse);
      expect(inferenceDest.hostLabel, '127.0.0.1:8080');

      final openAi = _profile(
        id: 'p_openai',
        label: 'OpenAI',
        provider: AsrProviderIds.openAi,
        baseUrl: 'HTTPS://API.Example.COM:8443/v1/',
        model: 'whisper-large',
        mode: AsrMode.stream,
        options: const <String, Object?>{
          'fieldProfile': 'openai',
          'languageField': 'languages[]',
        },
        secretRef: 'memory:p_openai',
      );
      final openAiDest = transcriptionDestinationForProfile(
        openAi,
        credentialVersion: 1,
      )!;
      expect(openAiDest.provider, AsrProviderIds.openAi);
      expect(openAiDest.mode, 'stream');
      expect(openAiDest.scheme, 'https');
      expect(openAiDest.host, 'api.example.com');
      expect(openAiDest.port, 8443);
      expect(openAiDest.basePath, '/v1');
      expect(openAiDest.model, 'whisper-large');
      expect(openAiDest.engineKind, '');
      expect(openAiDest.optionsSignature, '');
      expect(openAiDest.credentialScope, 'p_openai|memory:p_openai');
      expect(openAiDest.credentialVersion, 1);
      expect(openAiDest.label, 'OpenAI');
      expect(openAiDest.isLocalEngine, isFalse);
      expect(openAiDest.hostLabel, 'api.example.com:8443');

      final doubao = _profile(
        id: 'p_doubao',
        label: 'Doubao',
        provider: AsrProviderIds.doubaoStream,
        baseUrl: 'https://ark.example.com/api/v3',
        mode: AsrMode.stream,
        options: const <String, Object?>{
          'resourceId': 'volc.seedasr.sauc.duration',
          'authMode': 'appKey',
          'uid': 'ignored',
        },
        secretRef: 'memory:p_doubao',
      );
      final doubaoDest = transcriptionDestinationForProfile(
        doubao,
        credentialVersion: 0,
      )!;
      expect(doubaoDest.provider, AsrProviderIds.doubaoStream);
      expect(doubaoDest.mode, 'stream');
      expect(doubaoDest.scheme, 'https');
      expect(doubaoDest.host, 'ark.example.com');
      expect(doubaoDest.port, 443);
      expect(doubaoDest.basePath, '/api/v3');
      expect(doubaoDest.model, '');
      expect(doubaoDest.engineKind, '');
      expect(
        doubaoDest.optionsSignature,
        'authMode="appKey";resourceId="volc.seedasr.sauc.duration";',
      );
      expect(doubaoDest.hostLabel, 'ark.example.com');

      final lfasr = _profile(
        id: 'p_lfasr',
        label: 'LFASR',
        provider: AsrProviderIds.xfyunLfasr,
        baseUrl: 'https://lfasr.example.com:9443',
        model: 'ignored',
        mode: AsrMode.batch,
        options: const <String, Object?>{
          'fileMode': 'iat',
          'iatBaseUrl': 'https://iat.example.com',
          'fileName': 'ignored',
        },
        secretRef: 'memory:p_lfasr',
      );
      final lfasrDest = transcriptionDestinationForProfile(
        lfasr,
        credentialVersion: 0,
      )!;
      expect(lfasrDest.provider, AsrProviderIds.xfyunLfasr);
      expect(lfasrDest.mode, 'batch');
      expect(lfasrDest.scheme, 'https');
      expect(lfasrDest.host, 'lfasr.example.com');
      expect(lfasrDest.port, 9443);
      expect(lfasrDest.basePath, '');
      expect(lfasrDest.model, 'ignored');
      expect(
        lfasrDest.optionsSignature,
        'fileMode="iat";iatBaseUrl="https://iat.example.com";',
      );
      expect(lfasrDest.hostLabel, 'lfasr.example.com:9443');

      final iat = _profile(
        id: 'p_iat',
        label: 'IAT',
        provider: AsrProviderIds.xfyunIat,
        baseUrl: 'wss://iat.example.com:8443/path/',
        mode: AsrMode.stream,
        options: const <String, Object?>{'accent': 'mandarin', 'dwa': '1'},
        secretRef: 'memory:p_iat',
      );
      final iatDest = transcriptionDestinationForProfile(
        iat,
        credentialVersion: 0,
      )!;
      expect(iatDest.provider, AsrProviderIds.xfyunIat);
      expect(iatDest.mode, 'stream');
      expect(iatDest.scheme, 'wss');
      expect(iatDest.host, 'iat.example.com');
      expect(iatDest.port, 8443);
      expect(iatDest.basePath, '/path');
      expect(iatDest.model, '');
      expect(iatDest.engineKind, '');
      expect(iatDest.optionsSignature, '');
      expect(iatDest.isLocalEngine, isFalse);
      expect(iatDest.hostLabel, 'iat.example.com:8443');
    });

    test('local engine builder ignores runtime address and token', () {
      final configured = _localProfile(
        label: 'Local engine',
        modelId: 'qwen3-asr-0.6b-8bit',
        offlineModelId: 'qwen3-asr-1.7b-8bit',
        extraOptions: const <String, Object?>{'idleTimeoutSeconds': 120},
      );
      final dest = transcriptionDestinationForProfile(
        configured,
        credentialVersion: 2,
      )!;
      expect(dest.profileId, AsrLocalEngineOptions.profileId);
      expect(dest.provider, AsrProviderIds.inference);
      expect(dest.mode, 'batch');
      expect(dest.scheme, 'local-engine');
      expect(dest.host, '');
      expect(dest.port, -1);
      expect(dest.basePath, '');
      expect(dest.model, 'qwen3-asr-1.7b-8bit');
      expect(dest.engineKind, AsrLocalEngineOptions.enginePcm2text);
      expect(
        dest.optionsSignature,
        'engine="${AsrLocalEngineOptions.enginePcm2text}";'
        'modelId="qwen3-asr-0.6b-8bit";'
        'offlineModelId="qwen3-asr-1.7b-8bit";',
      );
      expect(dest.credentialVersion, 2);
      expect(dest.label, 'Local engine');
      expect(dest.isLocalEngine, isTrue);

      final runtimeCopy = _profile(
        id: configured.id,
        label: configured.label,
        provider: configured.provider,
        baseUrl: 'http://127.0.0.1:59999',
        model: configured.model,
        language: configured.language,
        mode: configured.mode,
        chunkSeconds: configured.chunkSeconds,
        timeoutMs: configured.timeoutMs,
        options: <String, Object?>{
          ...configured.options,
          AsrLocalEngineOptions.optionLocalEngineToken: 'runtime-token-abc',
        },
        secretRef: configured.secretRef,
      );
      final runtimeDest = transcriptionDestinationForProfile(
        runtimeCopy,
        credentialVersion: 2,
      )!;
      expect(runtimeDest, dest);
      expect(runtimeDest.hashCode, dest.hashCode);
      expect(runtimeDest.scheme, 'local-engine');
      expect(runtimeDest.host, '');
      expect(runtimeDest.port, -1);
      expect(runtimeDest.model, 'qwen3-asr-1.7b-8bit');

      // Without a dedicated offline model the configured primary model wins.
      final primaryOnly = _localProfile(modelId: 'qwen3-asr-1.7b-8bit');
      expect(
        transcriptionDestinationForProfile(
          primaryOnly,
          credentialVersion: 0,
        )!.model,
        'qwen3-asr-1.7b-8bit',
      );
      // A profile without modelId falls back to the catalog default.
      final defaultModel = _localProfile(modelId: null);
      expect(
        transcriptionDestinationForProfile(
          defaultModel,
          credentialVersion: 0,
        )!.model,
        TranscriptionModelCatalog.defaultModelId,
      );
    });

    test('profile builder defaults use provider-default scheme and standard ports', () {
      final providerDefault = transcriptionDestinationForProfile(
        _profile(provider: AsrProviderIds.openAi),
        credentialVersion: 0,
      )!;
      expect(providerDefault.scheme, 'provider-default');
      expect(providerDefault.host, '');
      expect(providerDefault.port, -1);
      expect(providerDefault.basePath, '');
      expect(providerDefault.model, '');
      expect(providerDefault.engineKind, '');
      expect(providerDefault.optionsSignature, '');

      final whitespace = transcriptionDestinationForProfile(
        _profile(provider: AsrProviderIds.openAi, baseUrl: '   '),
        credentialVersion: 0,
      )!;
      expect(whitespace.scheme, 'provider-default');
      expect(whitespace.host, '');
      expect(whitespace.port, -1);

      final httpsDefault = transcriptionDestinationForProfile(
        _profile(
          provider: AsrProviderIds.openAi,
          baseUrl: 'https://api.example.com/',
        ),
        credentialVersion: 0,
      )!;
      expect(httpsDefault.scheme, 'https');
      expect(httpsDefault.host, 'api.example.com');
      expect(httpsDefault.port, 443);
      expect(httpsDefault.basePath, '');
      expect(httpsDefault.hostLabel, 'api.example.com');

      final httpDefault = transcriptionDestinationForProfile(
        _profile(
          provider: AsrProviderIds.openAi,
          baseUrl: 'http://api.example.com/base/',
        ),
        credentialVersion: 0,
      )!;
      expect(httpDefault.scheme, 'http');
      expect(httpDefault.host, 'api.example.com');
      expect(httpDefault.port, 80);
      expect(httpDefault.basePath, '/base');
      expect(httpDefault.hostLabel, 'api.example.com');
    });

    test('profile builder rejects invalid and unsupported base URLs', () {
      for (final raw in <String>[
        'not a url',
        'ftp://api.example.com',
        'http://user:pass@api.example.com',
        'https://api.example.com/v1?token=1',
        'https://api.example.com/v1#frag',
        'http://',
      ]) {
        expect(
          transcriptionDestinationForProfile(
            _profile(provider: AsrProviderIds.openAi, baseUrl: raw),
            credentialVersion: 0,
          ),
          isNull,
          reason: 'invalid base URL must yield no destination: $raw',
        );
      }
    });

    test('legacy builder normalizes endpoint and credential scope', () {
      const httpsSettings = AsrSettings(
        baseUrl: 'https://asr.example.com/v1/',
        model: 'm',
        mode: AsrMode.batch,
        apiKeyRef: AsrSettings.apiKeyRefKeychain,
      );
      final endpoint = AsrEndpoint.tryParse(httpsSettings.baseUrl)!;
      final dest = transcriptionDestinationForLegacy(
        httpsSettings,
        endpoint,
        credentialVersion: 2,
      )!;
      expect(dest.provider, AsrProviderIds.openAi);
      expect(dest.scheme, 'https');
      expect(dest.host, 'asr.example.com');
      expect(dest.port, 443);
      expect(dest.basePath, '/v1');
      expect(dest.model, 'm');
      expect(dest.engineKind, '');
      expect(dest.credentialScope, 'legacy|keychain');
      expect(dest.credentialVersion, 2);
      expect(dest.isLocalEngine, isFalse);
      expect(dest.hostLabel, 'asr.example.com');
      expect(
        dest,
        transcriptionDestinationForLegacy(
          httpsSettings,
          AsrEndpoint.tryParse(httpsSettings.baseUrl),
          credentialVersion: 2,
        ),
      );
      expect(dest.hashCode, dest.hashCode);

      const fileSettings = AsrSettings(
        baseUrl: 'http://127.0.0.1:8390',
        model: 'm2',
        language: 'zh',
        mode: AsrMode.stream,
        protocol: AsrApiProtocol.inference,
        apiKeyRef: AsrSettings.apiKeyRefFile,
      );
      final inference = transcriptionDestinationForLegacy(
        fileSettings,
        AsrEndpoint.tryParse(fileSettings.baseUrl),
        credentialVersion: 0,
      )!;
      expect(inference.provider, AsrProviderIds.inference);
      expect(inference.scheme, 'http');
      expect(inference.host, '127.0.0.1');
      expect(inference.port, 8390);
      expect(inference.basePath, '');
      expect(inference.model, 'm2');
      expect(inference.credentialScope, 'legacy|file0600');
      expect(inference.hostLabel, '127.0.0.1:8390');
      expect(inference.isLocalEngine, isFalse);
      expect(inference.mode, isNotEmpty);
      expect(
        transcriptionDestinationForLegacy(
          fileSettings.copyWith(protocol: AsrApiProtocol.openAi),
          AsrEndpoint.tryParse(fileSettings.baseUrl),
          credentialVersion: 0,
        )!.mode,
        isNot(inference.mode),
      );
    });
  });

  group('optionsSignature', () {
    test('is canonical, sorted and ignores non-allowlisted options', () {
      final first = _profile(
        id: 'p_doubao_sig',
        provider: AsrProviderIds.doubaoStream,
        baseUrl: 'https://ark.example.com',
        secretRef: 'memory:p_doubao_sig',
        options: const <String, Object?>{
          'resourceId': 'volc.a',
          'authMode': 'appKey',
          'uid': 'ignored',
        },
      );
      final second = _profile(
        id: 'p_doubao_sig',
        provider: AsrProviderIds.doubaoStream,
        baseUrl: 'https://ark.example.com',
        secretRef: 'memory:p_doubao_sig',
        options: const <String, Object?>{
          'uid': 'other',
          'authMode': 'appKey',
          'resourceId': 'volc.a',
        },
      );
      final firstDest = transcriptionDestinationForProfile(
        first,
        credentialVersion: 0,
      )!;
      final secondDest = transcriptionDestinationForProfile(
        second,
        credentialVersion: 0,
      )!;
      expect(
        firstDest.optionsSignature,
        'authMode="appKey";resourceId="volc.a";',
      );
      expect(secondDest.optionsSignature, firstDest.optionsSignature);
      expect(secondDest, firstDest);
      expect(secondDest.hashCode, firstDest.hashCode);

      // Absent and null are identical.
      final absent = _profile(
        id: 'p_doubao_absent',
        provider: AsrProviderIds.doubaoStream,
        baseUrl: 'https://ark.example.com',
        secretRef: 'memory:p_doubao_absent',
        options: const <String, Object?>{'resourceId': 'volc.a'},
      );
      final withNull = _profile(
        id: 'p_doubao_absent',
        provider: AsrProviderIds.doubaoStream,
        baseUrl: 'https://ark.example.com',
        secretRef: 'memory:p_doubao_absent',
        options: const <String, Object?>{'resourceId': 'volc.a', 'authMode': null},
      );
      final absentDest = transcriptionDestinationForProfile(
        absent,
        credentialVersion: 0,
      )!;
      final nullDest = transcriptionDestinationForProfile(
        withNull,
        credentialVersion: 0,
      )!;
      expect(absentDest.optionsSignature, 'resourceId="volc.a";');
      expect(nullDest.optionsSignature, absentDest.optionsSignature);
      expect(nullDest, absentDest);

      // Providers without an allowlist always produce an empty signature.
      final openAi = _profile(
        id: 'p_openai_sig',
        provider: AsrProviderIds.openAi,
        baseUrl: 'https://api.example.com',
        secretRef: 'memory:p_openai_sig',
        options: const <String, Object?>{
          'fieldProfile': 'openai',
          'languageField': 'languages[]',
        },
      );
      expect(
        transcriptionDestinationForProfile(
          openAi,
          credentialVersion: 0,
        )!.optionsSignature,
        '',
      );
      final iat = _profile(
        id: 'p_iat_sig',
        provider: AsrProviderIds.xfyunIat,
        baseUrl: 'https://iat.example.com',
        secretRef: 'memory:p_iat_sig',
        options: const <String, Object?>{'accent': 'mandarin', 'dwa': '1'},
      );
      expect(
        transcriptionDestinationForProfile(
          iat,
          credentialVersion: 0,
        )!.optionsSignature,
        '',
      );
      final inference = _profile(
        id: 'p_infer_sig',
        provider: AsrProviderIds.inference,
        baseUrl: 'http://127.0.0.1:8080',
        secretRef: 'memory:p_infer_sig',
        options: const <String, Object?>{'authMode': 'none'},
      );
      expect(
        transcriptionDestinationForProfile(
          inference,
          credentialVersion: 0,
        )!.optionsSignature,
        '',
      );
    });

    test('distinguishes string and boolean values and every allowlisted change', () {
      final stringValue = _profile(
        id: 'p_lfasr_sig',
        provider: AsrProviderIds.xfyunLfasr,
        baseUrl: 'https://lfasr.example.com',
        secretRef: 'memory:p_lfasr_sig',
        options: const <String, Object?>{'fileMode': 'off'},
      );
      final boolValue = _profile(
        id: 'p_lfasr_sig',
        provider: AsrProviderIds.xfyunLfasr,
        baseUrl: 'https://lfasr.example.com',
        secretRef: 'memory:p_lfasr_sig',
        options: const <String, Object?>{'fileMode': false},
      );
      final stringDest = transcriptionDestinationForProfile(
        stringValue,
        credentialVersion: 0,
      )!;
      final boolDest = transcriptionDestinationForProfile(
        boolValue,
        credentialVersion: 0,
      )!;
      expect(stringDest.optionsSignature, 'fileMode="off";');
      expect(boolDest.optionsSignature, 'fileMode=false;');
      expect(boolDest, isNot(equals(stringDest)));

      // resourceId change on doubao.
      AsrProfile doubao(String resourceId) => _profile(
        id: 'p_doubao_change',
        provider: AsrProviderIds.doubaoStream,
        baseUrl: 'https://ark.example.com',
        secretRef: 'memory:p_doubao_change',
        options: <String, Object?>{'resourceId': resourceId, 'authMode': 'appKey'},
      );
      final doubaoA = transcriptionDestinationForProfile(
        doubao('volc.a'),
        credentialVersion: 0,
      )!;
      final doubaoB = transcriptionDestinationForProfile(
        doubao('volc.b'),
        credentialVersion: 0,
      )!;
      expect(doubaoB.optionsSignature, isNot(doubaoA.optionsSignature));
      expect(doubaoB, isNot(equals(doubaoA)));

      // fileMode change on lfasr.
      AsrProfile lfasr(String fileMode) => _profile(
        id: 'p_lfasr_change',
        provider: AsrProviderIds.xfyunLfasr,
        baseUrl: 'https://lfasr.example.com',
        secretRef: 'memory:p_lfasr_change',
        options: <String, Object?>{'fileMode': fileMode},
      );
      final lfasrA = transcriptionDestinationForProfile(
        lfasr('auto'),
        credentialVersion: 0,
      )!;
      final lfasrB = transcriptionDestinationForProfile(
        lfasr('iat'),
        credentialVersion: 0,
      )!;
      expect(lfasrB.optionsSignature, isNot(lfasrA.optionsSignature));
      expect(lfasrB, isNot(equals(lfasrA)));

      // modelId change on the local engine keeps the model but changes identity.
      AsrProfile localModel(String modelId) => _localProfile(
        modelId: modelId,
        offlineModelId: 'qwen3-asr-1.7b-8bit',
        secretRef: 'memory:${AsrLocalEngineOptions.profileId}',
      );
      final localA = transcriptionDestinationForProfile(
        localModel('qwen3-asr-0.6b-8bit'),
        credentialVersion: 0,
      )!;
      final localB = transcriptionDestinationForProfile(
        localModel('whisper-large-v3-asr-8bit'),
        credentialVersion: 0,
      )!;
      expect(localA.model, 'qwen3-asr-1.7b-8bit');
      expect(localB.model, 'qwen3-asr-1.7b-8bit');
      expect(localB.optionsSignature, isNot(localA.optionsSignature));
      expect(localB, isNot(equals(localA)));

      // engine change on the inference provider changes the identity.
      final localEngine = _localProfile(
        baseUrl: 'http://127.0.0.1:8080',
        secretRef: 'memory:${AsrLocalEngineOptions.profileId}',
      );
      final otherEngine = _profile(
        id: localEngine.id,
        label: localEngine.label,
        provider: AsrProviderIds.inference,
        baseUrl: 'http://127.0.0.1:8080',
        mode: localEngine.mode,
        options: const <String, Object?>{'engine': 'other'},
        secretRef: localEngine.secretRef,
      );
      final localEngineDest = transcriptionDestinationForProfile(
        localEngine,
        credentialVersion: 0,
      )!;
      final otherEngineDest = transcriptionDestinationForProfile(
        otherEngine,
        credentialVersion: 0,
      )!;
      expect(localEngineDest.optionsSignature, isNot(otherEngineDest.optionsSignature));
      expect(localEngineDest, isNot(equals(otherEngineDest)));
    });
  });

  group('identity and equality', () {
    test('identity ignores label and non-identity profile fields', () {
      final base = _profile(
        id: 'p_identity',
        label: 'Label A',
        provider: AsrProviderIds.openAi,
        baseUrl: 'https://api.example.com/v1',
        model: 'm',
        language: 'zh',
        mode: AsrMode.stream,
        chunkSeconds: 6,
        timeoutMs: 10000,
        secretRef: 'memory:p_identity',
        verifiedAt: '2026-01-01T00:00:00Z',
        options: const <String, Object?>{
          'fieldProfile': 'openai',
          'languageField': 'language',
        },
      );
      final variant = _profile(
        id: 'p_identity',
        label: 'Label B',
        provider: AsrProviderIds.openAi,
        baseUrl: 'https://api.example.com/v1',
        model: 'm',
        language: 'en',
        mode: AsrMode.stream,
        chunkSeconds: 30,
        timeoutMs: 45000,
        secretRef: 'memory:p_identity',
        verifiedAt: '2026-02-02T00:00:00Z',
        options: const <String, Object?>{
          'fieldProfile': 'minimal',
          'languageField': 'languages[]',
        },
      );
      final baseDest = transcriptionDestinationForProfile(
        base,
        credentialVersion: 4,
      )!;
      final variantDest = transcriptionDestinationForProfile(
        variant,
        credentialVersion: 4,
      )!;
      expect(variantDest, baseDest);
      expect(variantDest.hashCode, baseDest.hashCode);
      expect(baseDest.label, 'Label A');
      expect(variantDest.label, 'Label B');

      final localBase = _localProfile(
        label: 'Local A',
        secretRef: 'memory:${AsrLocalEngineOptions.profileId}',
        extraOptions: const <String, Object?>{
          'idleTimeoutSeconds': 120,
          'mirrorUrl': 'https://mirror.example.com',
          'downloadSource': 'auto',
          'context': 'alpha',
        },
      );
      final localVariant = _profile(
        id: localBase.id,
        label: 'Local B',
        provider: localBase.provider,
        mode: localBase.mode,
        options: <String, Object?>{
          ...localBase.options,
          'idleTimeoutSeconds': 60,
          'mirrorUrl': '',
          'downloadSource': 'modelscope',
          'context': 'beta',
          'verifiedAtNote': 'ignored',
        },
        secretRef: localBase.secretRef,
        verifiedAt: '2026-03-03T00:00:00Z',
      );
      final localBaseDest = transcriptionDestinationForProfile(
        localBase,
        credentialVersion: 0,
      )!;
      final localVariantDest = transcriptionDestinationForProfile(
        localVariant,
        credentialVersion: 0,
      )!;
      expect(localVariantDest, localBaseDest);
      expect(localVariantDest.hashCode, localBaseDest.hashCode);
      expect(localBaseDest.label, 'Local A');
      expect(localVariantDest.label, 'Local B');
    });

    test('each identity field alone breaks equality while label does not', () {
      final base = _dest();
      final variants = <String, TranscriptionDestination>{
        'profileId': _dest(profileId: 'p_other'),
        'provider': _dest(provider: AsrProviderIds.xfyunIat),
        'mode': _dest(mode: 'batch'),
        'scheme': _dest(scheme: 'http'),
        'host': _dest(host: 'other.example.com'),
        'port': _dest(port: 8443),
        'basePath': _dest(basePath: '/v2'),
        'model': _dest(model: 'whisper-2'),
        'engineKind': _dest(engineKind: AsrLocalEngineOptions.enginePcm2text),
        'optionsSignature': _dest(optionsSignature: 'authMode="appKey";'),
        'credentialScope': _dest(credentialScope: 'p_matrix|memory:p_other'),
        'credentialVersion': _dest(credentialVersion: 1),
      };
      for (final entry in variants.entries) {
        expect(
          entry.value,
          isNot(equals(base)),
          reason: 'changing ${entry.key} must change identity',
        );
      }
      final sameA = _dest(label: 'Label A');
      final sameB = _dest(label: 'Label B');
      expect(sameA, base);
      expect(sameB, base);
      expect(sameA, sameB);
      expect(sameA.hashCode, base.hashCode);
      expect(sameB.hashCode, base.hashCode);
      expect(<TranscriptionDestination>{base, sameA, sameB}, hasLength(1));
      expect(_dest(), base);
      expect(_dest().hashCode, base.hashCode);
      expect(_dest(model: 'other'), isNot(equals(base)));
    });

    test('hostLabel omits default ports and shows explicit ones', () {
      expect(_dest(scheme: 'https', host: 'api.example.com', port: 443).hostLabel,
          'api.example.com');
      expect(_dest(scheme: 'http', host: 'api.example.com', port: 80).hostLabel,
          'api.example.com');
      expect(
        _dest(scheme: 'https', host: 'api.example.com', port: 8443).hostLabel,
        'api.example.com:8443',
      );
      expect(
        _dest(scheme: 'http', host: '127.0.0.1', port: 8080).hostLabel,
        '127.0.0.1:8080',
      );
      expect(
        _dest(scheme: 'https', host: 'api.example.com', port: 80).hostLabel,
        'api.example.com:80',
      );
    });

    test('isLocalEngine and toString never expose the credential scope', () {
      final local = _dest(
        provider: AsrProviderIds.inference,
        scheme: 'local-engine',
        host: '',
        port: -1,
        engineKind: AsrLocalEngineOptions.enginePcm2text,
        credentialScope: 'p_trace|memory:trace-scope-value',
      );
      expect(local.isLocalEngine, isTrue);
      expect(local.toString(), isNot(contains('trace-scope-value')));
      expect(local.toString(), isNot(contains('memory:')));
      expect(local.toString(), isNot(contains('p_trace|memory:trace-scope-value')));

      final remote = _dest(credentialScope: 'p_trace|memory:trace-scope-value');
      expect(remote.isLocalEngine, isFalse);
      expect(remote.toString(), isNot(contains('trace-scope-value')));
      expect(remote.toString(), isNot(contains('memory:')));
      expect(
        _dest(scheme: 'provider-default', host: '', port: -1).isLocalEngine,
        isFalse,
      );
    });
  });

  group('localized descriptions', () {
    test('describeTranscriptionDestination covers null states and hosts in both locales', () {
      final cloud = _dest(
        label: '  My Cloud  ',
        host: 'api.example.com',
        port: 443,
        scheme: 'https',
        credentialScope: 'p_trace|memory:describe-secret',
      );
      for (final l in <AppLocalizations>[_zh, _en]) {
        expect(
          describeTranscriptionDestination(l, null, off: true),
          l.libraryAsrDestinationOff,
        );
        expect(
          describeTranscriptionDestination(l, null, off: false),
          l.libraryAsrDestinationUnavailable,
        );
        final out = describeTranscriptionDestination(l, cloud, off: false);
        expect(
          out,
          l.libraryAsrDestinationWithHost('My Cloud', 'api.example.com'),
        );
        expect(out, contains('My Cloud'));
        expect(out, contains('api.example.com'));
        expect(out, isNot(contains('describe-secret')));
        expect(out, isNot(contains('memory:')));
        expect(out, isNot(contains('p_trace')));

        expect(
          describeTranscriptionDestination(
            l,
            _dest(label: 'My Cloud', host: 'api.example.com', port: 8443),
            off: false,
          ),
          l.libraryAsrDestinationWithHost('My Cloud', 'api.example.com:8443'),
        );
        expect(
          describeTranscriptionDestination(
            l,
            _dest(
              label: null,
              provider: AsrProviderIds.openAi,
              host: 'api.example.com',
              port: 443,
            ),
            off: false,
          ),
          l.libraryAsrDestinationWithHost(
            AsrProviderIds.openAi,
            'api.example.com',
          ),
        );
        expect(
          describeTranscriptionDestination(
            l,
            _dest(
              label: '   ',
              provider: AsrProviderIds.xfyunIat,
              host: 'api.example.com',
              port: 443,
            ),
            off: false,
          ),
          l.libraryAsrDestinationWithHost(
            AsrProviderIds.xfyunIat,
            'api.example.com',
          ),
        );
        expect(
          describeTranscriptionDestination(
            l,
            _dest(
              provider: AsrProviderIds.inference,
              scheme: 'local-engine',
              host: '',
              port: -1,
              engineKind: AsrLocalEngineOptions.enginePcm2text,
              label: null,
              model: 'm',
            ),
            off: false,
          ),
          l.libraryAsrDestinationWithHost(
            l.settingsAsrLocalProfileLabel,
            l.libraryAsrDestinationLocalHost,
          ),
        );
        expect(
          describeTranscriptionDestination(
            l,
            _dest(
              provider: AsrProviderIds.inference,
              scheme: 'local-engine',
              host: '',
              port: -1,
              engineKind: AsrLocalEngineOptions.enginePcm2text,
              label: 'Local Box',
            ),
            off: false,
          ),
          l.libraryAsrDestinationWithHost(
            'Local Box',
            l.libraryAsrDestinationLocalHost,
          ),
        );
        expect(
          describeTranscriptionDestination(
            l,
            _dest(
              provider: AsrProviderIds.openAi,
              scheme: 'provider-default',
              host: '',
              port: -1,
              label: null,
            ),
            off: false,
          ),
          l.libraryAsrDestinationWithHost(
            AsrProviderIds.openAi,
            l.libraryAsrDestinationDefaultHost,
          ),
        );
        expect(
          describeTranscriptionDestination(
            l,
            _dest(label: 'Plain', scheme: 'http', host: 'api.example.com', port: 80),
            off: false,
          ),
          l.libraryAsrDestinationWithHost('Plain', 'api.example.com'),
        );
      }
      expect(
        describeTranscriptionDestination(_zh, cloud, off: false),
        isNot(describeTranscriptionDestination(_en, cloud, off: false)),
      );
    });

    test('describeTranscriptionDestinationChange orders fragments and falls back in both locales', () {
      final base = _dest();
      final settingsVariants = <TranscriptionDestination>[
        _dest(provider: AsrProviderIds.inference),
        _dest(scheme: 'http'),
        _dest(host: 'other.example.com'),
        _dest(port: 8443),
        _dest(basePath: '/v2'),
        _dest(engineKind: AsrLocalEngineOptions.enginePcm2text),
        _dest(optionsSignature: 'authMode="appKey";'),
      ];
      final allFourNext = _dest(
        model: 'whisper-2',
        mode: 'batch',
        credentialVersion: 9,
        host: 'other.example.com',
      );
      for (final l in <AppLocalizations>[_zh, _en]) {
        String join(String first, String second) =>
            l.libraryAsrDestinationChangeJoin(first, second);
        final model = l.libraryAsrDestinationChangeModel;
        final mode = l.libraryAsrDestinationChangeMode;
        final credentials = l.libraryAsrDestinationChangeCredentials;
        final settings = l.libraryAsrDestinationChangeSettings;

        expect(
          describeTranscriptionDestinationChange(l, base, _dest(model: 'm2')),
          model,
        );
        expect(
          describeTranscriptionDestinationChange(l, base, _dest(mode: 'batch')),
          mode,
        );
        expect(
          describeTranscriptionDestinationChange(
            l,
            base,
            _dest(credentialScope: 'p_matrix|memory:p_other'),
          ),
          credentials,
        );
        expect(
          describeTranscriptionDestinationChange(
            l,
            base,
            _dest(credentialVersion: 7),
          ),
          credentials,
        );
        for (final next in settingsVariants) {
          expect(
            describeTranscriptionDestinationChange(l, base, next),
            settings,
            reason: 'single settings fragment: $next',
          );
        }
        expect(
          describeTranscriptionDestinationChange(
            l,
            base,
            _dest(model: 'm2', host: 'other.example.com'),
          ),
          join(model, settings),
        );
        expect(
          describeTranscriptionDestinationChange(
            l,
            base,
            _dest(
              mode: 'batch',
              credentialScope: 'p_matrix|memory:p_other',
            ),
          ),
          join(mode, credentials),
        );
        expect(
          describeTranscriptionDestinationChange(
            l,
            base,
            _dest(model: 'm2', mode: 'batch', host: 'other.example.com'),
          ),
          join(join(model, mode), settings),
        );
        expect(
          describeTranscriptionDestinationChange(l, base, allFourNext),
          join(join(join(model, mode), credentials), settings),
        );
        expect(
          describeTranscriptionDestinationChange(l, base, _dest(label: 'Other')),
          settings,
        );
        expect(
          describeTranscriptionDestinationChange(l, base, _dest()),
          settings,
        );
      }
      expect(
        describeTranscriptionDestinationChange(_zh, base, allFourNext),
        isNot(describeTranscriptionDestinationChange(_en, base, allFourNext)),
      );
    });
  });

  group('service getter', () {
    test('legacy destination follows the endpoint and stays side-effect free', () async {
      var loaded = const AsrSettings(
        baseUrl: _baseUrl,
        model: 'm',
        mode: AsrMode.batch,
      );
      final env = await _boot(
        profiles: false,
        settingsLoader: () async => loaded,
      );
      final events = <AsrEvent>[];
      final sub = env.service.events.listen(events.add);
      addTearDown(sub.cancel);

      expect(env.service.profilesEnabled, isFalse);
      expect(env.service.localTranscriptionDestination, isNull);
      expect(env.service.health.value, AsrServiceHealth.unknown);
      expect(env.http.calls, 0);

      await env.service.loadSettings();
      final healthAfterLoad = env.service.health.value;
      final dest = env.service.localTranscriptionDestination;
      expect(dest, isNotNull);
      expect(
        dest,
        transcriptionDestinationForLegacy(
          env.service.settings,
          AsrEndpoint.tryParse(env.service.settings.baseUrl),
          credentialVersion: 0,
        ),
      );
      expect(dest!.host, '127.0.0.1');
      expect(dest.port, 8390);
      expect(dest.model, 'm');

      for (var i = 0; i < 3; i++) {
        expect(env.service.localTranscriptionDestination, dest);
      }
      expect(env.service.health.value, healthAfterLoad);
      expect(env.http.calls, 0);
      expect(env.saver.calls, 0);
      expect(events, isEmpty);

      // Clearing the base URL removes the endpoint and the destination.
      final cleared = await env.service.applySettings(const AsrSettings());
      expect(cleared.ok, isTrue, reason: cleared.message);
      expect(env.service.localTranscriptionDestination, isNull);

      // Saving a valid URL restores a destination.
      final restored = await env.service.applySettings(
        const AsrSettings(baseUrl: _baseUrl, model: 'm'),
      );
      expect(restored.ok, isTrue, reason: restored.message);
      expect(env.service.localTranscriptionDestination, isNotNull);

      // A non-empty but unparseable stored URL has no endpoint.
      loaded = const AsrSettings(baseUrl: 'not a valid url', model: 'm');
      await env.service.loadSettings();
      expect(env.service.localTranscriptionDestination, isNull);
      expect(env.http.calls, 0);
      expect(events, isEmpty);
    });

    test('legacy destination version tracks only stored key changes', () async {
      final env = await _boot(
        profiles: false,
        secretStore: MemoryAsrSecretStore(),
        settingsLoader: () async => const AsrSettings(
          baseUrl: _baseUrl,
          model: 'm',
          mode: AsrMode.batch,
          apiKeyRef: AsrSettings.apiKeyRefMemory,
        ),
      );
      await env.service.loadSettings();
      final initial = env.service.localTranscriptionDestination!;
      expect(initial.credentialScope, 'legacy|memory');
      expect(initial.credentialVersion, 0);

      const candidate = AsrSettings(
        enabled: true,
        baseUrl: _baseUrl,
        model: 'm',
        mode: AsrMode.batch,
        apiKeyRef: AsrSettings.apiKeyRefMemory,
      );

      final first = await env.service.applySettings(
        candidate,
        apiKey: 'sk-legacy-1',
      );
      expect(first.ok, isTrue, reason: first.message);
      var dest = env.service.localTranscriptionDestination!;
      expect(dest.credentialScope, 'legacy|memory');
      expect(dest.credentialVersion, 1);

      // Re-saving the identical key does not change the stored key.
      final same = await env.service.applySettings(
        candidate,
        apiKey: 'sk-legacy-1',
      );
      expect(same.ok, isTrue, reason: same.message);
      dest = env.service.localTranscriptionDestination!;
      expect(dest.credentialVersion, 1);

      final second = await env.service.applySettings(
        candidate,
        apiKey: 'sk-legacy-2',
      );
      expect(second.ok, isTrue, reason: second.message);
      dest = env.service.localTranscriptionDestination!;
      expect(dest.credentialVersion, 2);

      final nonKey = await env.service.applySettings(
        candidate.copyWith(model: 'm2', timeoutMs: 20000),
      );
      expect(nonKey.ok, isTrue, reason: nonKey.message);
      dest = env.service.localTranscriptionDestination!;
      expect(dest.credentialVersion, 2);
      expect(dest.model, 'm2');

      env.saver.failNext = true;
      final failed = await env.service.applySettings(
        candidate.copyWith(model: 'm2'),
        apiKey: 'sk-legacy-3',
      );
      expect(failed.ok, isFalse);
      dest = env.service.localTranscriptionDestination!;
      expect(dest.credentialVersion, 2);

      final invalid = await env.service.applySettings(
        candidate.copyWith(model: 'm2'),
        apiKey: 'bad key',
      );
      expect(invalid.ok, isFalse);
      dest = env.service.localTranscriptionDestination!;
      expect(dest.credentialVersion, 2);

      final cleared = await env.service.applySettings(
        candidate.copyWith(model: 'm2'),
        clearKey: true,
      );
      expect(cleared.ok, isTrue, reason: cleared.message);
      dest = env.service.localTranscriptionDestination!;
      expect(dest.credentialVersion, 3);
      expect(dest.model, 'm2');
    });

    test('profile destination is null before profiles load', () async {
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: 'p_profile',
          profiles: <AsrProfile>[
            _profile(
              id: 'p_profile',
              provider: AsrProviderIds.openAi,
              baseUrl: _baseUrl,
              model: 'm',
              options: const <String, Object?>{'authMode': 'none'},
            ),
          ],
        ),
      );
      expect(env.service.profilesEnabled, isTrue);
      expect(env.service.profilesLoaded, isFalse);
      expect(env.service.localTranscriptionDestination, isNull);
      expect(env.service.profilesLoaded, isFalse);
      expect(env.service.health.value, AsrServiceHealth.unknown);
      expect(env.http.calls, 0);
    });

    test('profile destination is null for a corrupt profile document', () async {
      final env = await _boot(rawProfileJson: '{not valid json');
      await env.service.loadProfiles(publishHealth: false);
      expect(env.service.profilesCorrupt, isTrue);
      expect(env.service.localTranscriptionDestination, isNull);
    });

    test('profile destination is null for an unsupported profile schema', () async {
      final env = await _boot(
        rawProfileJson: '{"schema": 3, "profiles": []}',
      );
      await env.service.loadProfiles(publishHealth: false);
      expect(env.service.profilesUnsupportedSchema, isTrue);
      expect(env.service.localTranscriptionDestination, isNull);
    });

    test('profile destination is null when no profile is active', () async {
      final env = await _boot(
        document: AsrProfilesDocument(
          profiles: <AsrProfile>[
            _profile(
              id: 'p_profile',
              provider: AsrProviderIds.openAi,
              baseUrl: _baseUrl,
              options: const <String, Object?>{'authMode': 'none'},
            ),
          ],
        ),
      );
      await env.service.loadProfiles(publishHealth: false);
      expect(env.service.activeProfile, isNull);
      expect(env.service.localTranscriptionDestination, isNull);
    });

    test('profile destination is null for an unknown adapter', () async {
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: 'p_profile',
          profiles: <AsrProfile>[
            _profile(
              id: 'p_profile',
              provider: 'removedProvider',
              baseUrl: _baseUrl,
            ),
          ],
        ),
      );
      await env.service.loadProfiles(publishHealth: false);
      expect(env.service.localTranscriptionDestination, isNull);
    });

    test('profile destination is null when an adapter requires a base URL', () async {
      AsrProviderRegistry.register(_RequiresBaseUrlAdapter());
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: 'p_needs_url',
          profiles: <AsrProfile>[
            _profile(
              id: 'p_needs_url',
              provider: _RequiresBaseUrlAdapter.providerId,
            ),
            _profile(
              id: 'p_has_url',
              provider: _RequiresBaseUrlAdapter.providerId,
              baseUrl: _baseUrl,
            ),
          ],
        ),
      );
      await env.service.loadProfiles(publishHealth: false);
      expect(env.service.localTranscriptionDestination, isNull);

      expect(await env.service.setActiveProfile('p_has_url'), isTrue);
      final withUrl = env.service.localTranscriptionDestination;
      expect(withUrl, isNotNull);
      expect(withUrl!.scheme, 'http');
      expect(withUrl.host, '127.0.0.1');
      expect(withUrl.port, 8390);

      expect(await env.service.setActiveProfile('p_needs_url'), isTrue);
      expect(env.service.localTranscriptionDestination, isNull);
    });

    test('profile destination is null for an unparseable non-empty base URL', () async {
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: 'p_bad_url',
          profiles: <AsrProfile>[
            _profile(
              id: 'p_bad_url',
              provider: AsrProviderIds.openAi,
              baseUrl: 'not a valid url',
              options: const <String, Object?>{'authMode': 'none'},
            ),
          ],
        ),
      );
      await env.service.loadProfiles(publishHealth: false);
      expect(env.service.localTranscriptionDestination, isNull);
    });

    test('blocked profile state hides the destination', () async {
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: 'p_blocked',
          profiles: <AsrProfile>[
            _profile(
              id: 'p_blocked',
              provider: AsrProviderIds.openAi,
              baseUrl: _baseUrl,
              options: const <String, Object?>{'authMode': 'none'},
            ),
          ],
        ),
      );
      await env.journal.mark(op: AsrSecretSaveRecord.opWrite);
      await env.service.loadProfiles(publishHealth: false);
      expect(env.service.profilesLoaded, isTrue);
      expect(env.service.profilesBlocked, isTrue);
      expect(env.service.localTranscriptionDestination, isNull);
    });

    test('pending secret save hides the destination until resolved', () async {
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: 'p_pending',
          profiles: <AsrProfile>[
            _profile(
              id: 'p_pending',
              provider: AsrProviderIds.openAi,
              baseUrl: _baseUrl,
              model: 'm',
              options: const <String, Object?>{'authMode': 'none'},
            ),
          ],
        ),
        journal: _FailOnceClearJournal(),
      );
      await env.service.loadProfiles(publishHealth: false);
      expect(env.service.localTranscriptionDestination, isNotNull);
      env.saver.failNext = true;
      final result = await env.service.applySettings(
        const AsrSettings(
          enabled: true,
          baseUrl: _baseUrl,
          model: 'm',
          mode: AsrMode.batch,
          apiKeyRef: AsrSettings.apiKeyRefMemory,
        ),
        apiKey: 'sk-pending-1',
      );
      expect(result.ok, isFalse);
      expect(env.service.profilesBlocked, isFalse);
      expect(env.service.localTranscriptionDestination, isNull);

      final discarded = await env.service.discardPendingProfileTransaction();
      expect(discarded.ok, isTrue, reason: discarded.message);
      expect(env.service.profilesBlocked, isFalse);
      expect(env.service.localTranscriptionDestination, isNotNull);
    });

    test('loaded profile destination does not touch network, health, events or secrets', () async {
      final recordingStore = _RecordingBundleStore(
        MemoryAsrSecretBundleStore(),
      );
      final profile = _profile(
        id: 'p_loaded',
        provider: AsrProviderIds.openAi,
        baseUrl: _baseUrl,
        model: 'm',
        options: const <String, Object?>{'authMode': 'none'},
      );
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: profile.id,
          profiles: <AsrProfile>[profile],
        ),
        profileSecretStore: recordingStore,
      );
      final events = <AsrEvent>[];
      final sub = env.service.events.listen(events.add);
      addTearDown(sub.cancel);

      await env.service.loadProfiles(publishHealth: false);
      final healthBefore = env.service.health.value;
      final opsBefore = List<String>.of(recordingStore.ops);
      final expected = transcriptionDestinationForProfile(
        profile,
        credentialVersion: 0,
      );
      expect(expected, isNotNull);

      final first = env.service.localTranscriptionDestination;
      expect(first, expected);
      for (var i = 0; i < 4; i++) {
        expect(env.service.localTranscriptionDestination, first);
      }
      expect(env.service.health.value, healthBefore);
      expect(recordingStore.ops, opsBefore);
      expect(env.http.calls, 0);
      expect(env.saver.calls, 0);
      expect(events, isEmpty);
      expect(env.service.localTranscriptionDestination!.label, profile.label);

      await env.service.loadSettings();
      expect(env.service.localTranscriptionDestination, first);
      expect(recordingStore.ops, opsBefore);
      expect(env.http.calls, 0);
      expect(events, isEmpty);
    });
  });

  group('credential serial bumps', () {
    test('scoped secret write bumps only that profile version', () async {
      final profileA = _profile(
        id: 'p_scope_a',
        label: 'A',
        provider: AsrProviderIds.openAi,
        baseUrl: _baseUrl,
        model: 'm',
        secretRef: 'memory:p_scope_a',
      );
      final profileB = _profile(
        id: 'p_scope_b',
        label: 'B',
        provider: AsrProviderIds.openAi,
        baseUrl: _baseUrl,
        model: 'm',
        secretRef: 'memory:p_scope_b',
      );
      final profileL = _profile(
        id: 'p_scope_legacy',
        label: 'L',
        provider: AsrProviderIds.openAi,
        baseUrl: _baseUrl,
        model: 'm',
        secretRef: AsrSecretRefs.legacyKeychain,
      );
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: profileA.id,
          profiles: <AsrProfile>[profileA, profileB, profileL],
        ),
        initialBundle: const AsrSecretBundle(apiKey: 'sk-initial'),
      );
      await env.service.loadProfiles(publishHealth: false);

      final beforeA = env.service.localTranscriptionDestination!;
      expect(beforeA.credentialScope, 'p_scope_a|memory:p_scope_a');
      expect(beforeA.credentialVersion, 0);

      final saved = await env.service.saveProfile(
        profile: profileA,
        secretFields: const AsrSecretBundle(apiKey: 'sk-a-2'),
        keepExistingSecret: false,
      );
      expect(saved.ok, isTrue, reason: saved.message);
      final afterA = env.service.localTranscriptionDestination!;
      expect(afterA.credentialScope, beforeA.credentialScope);
      expect(afterA.credentialVersion, 1);
      expect(afterA, transcriptionDestinationForProfile(profileA, credentialVersion: 1));

      expect(await env.service.setActiveProfile(profileB.id), isTrue);
      final destB = env.service.localTranscriptionDestination!;
      expect(destB.credentialScope, 'p_scope_b|memory:p_scope_b');
      expect(destB.credentialVersion, 0);
      expect(destB, transcriptionDestinationForProfile(profileB, credentialVersion: 0));

      expect(await env.service.setActiveProfile(profileL.id), isTrue);
      final destL = env.service.localTranscriptionDestination!;
      expect(destL.credentialScope, 'p_scope_legacy|legacy-keychain');
      expect(destL.credentialVersion, 0);
      expect(destL, transcriptionDestinationForProfile(profileL, credentialVersion: 0));
    });

    test('active local engine secret write bumps on non-launch and launch edits', () async {
      final engine = _StubEngineService();
      final modelStore = _ReadyModelStore(
        Directory(p.join(root.root.path, 'local-model')).path,
      );
      final local = _localProfile(
        secretRef: 'memory:${AsrLocalEngineOptions.profileId}',
        extraOptions: const <String, Object?>{'idleTimeoutSeconds': 120},
      );
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: local.id,
          profiles: <AsrProfile>[local],
        ),
        initialBundle: const AsrSecretBundle(apiKey: 'sk-local-old'),
        engine: engine,
        modelStore: modelStore,
      );
      await env.service.loadProfiles(publishHealth: false);
      final before = env.service.localTranscriptionDestination!;
      expect(before.isLocalEngine, isTrue);
      expect(before.credentialScope, '${local.id}|memory:${local.id}');
      expect(before.credentialVersion, 0);

      // Non-launch edit keeps the runtime path but still bumps the version.
      final nonLaunch = await env.service.saveProfile(
        profile: local,
        secretFields: const AsrSecretBundle(apiKey: 'sk-local-1'),
        keepExistingSecret: false,
      );
      expect(nonLaunch.ok, isTrue, reason: nonLaunch.message);
      final afterNonLaunch = env.service.localTranscriptionDestination!;
      expect(afterNonLaunch.credentialScope, before.credentialScope);
      expect(afterNonLaunch.credentialVersion, 1);
      expect(
        afterNonLaunch,
        transcriptionDestinationForProfile(local, credentialVersion: 1),
      );

      // A launch parameter edit also bumps exactly once.
      final launchEdited = local.copyWith(
        options: <String, Object?>{
          ...local.options,
          AsrLocalEngineOptions.optionIdleTimeoutSeconds: 60,
        },
      );
      final launchChange = await env.service.saveProfile(
        profile: launchEdited,
        secretFields: const AsrSecretBundle(apiKey: 'sk-local-2'),
        keepExistingSecret: false,
      );
      expect(launchChange.ok, isTrue, reason: launchChange.message);
      final afterLaunch = env.service.localTranscriptionDestination!;
      expect(afterLaunch.credentialScope, before.credentialScope);
      expect(afterLaunch.credentialVersion, 2);
      expect(
        afterLaunch,
        transcriptionDestinationForProfile(launchEdited, credentialVersion: 2),
      );

      // Clearing the secret on the active local engine profile is also a
      // non-launch edit: it commits without restarting the engine and detaches
      // the credential scope.
      final cleared = await env.service.saveProfile(
        profile: launchEdited,
        clearSecret: true,
      );
      expect(cleared.ok, isTrue, reason: cleared.message);
      expect(env.service.profilesBlocked, isFalse);
      final afterClear = env.service.localTranscriptionDestination;
      expect(afterClear, isNotNull);
      expect(afterClear!.isLocalEngine, isTrue);
      expect(afterClear.credentialScope, isNot(afterLaunch.credentialScope));
      expect(afterClear.model, afterLaunch.model);
      expect(afterClear.host, afterLaunch.host);
      expect(engine.stopCalls, 1);
    });

    test('committed delete bumps the scope before a same-id recreation', () async {
      final profileA = _profile(
        id: 'p_del_a',
        label: 'A',
        provider: AsrProviderIds.openAi,
        baseUrl: _baseUrl,
        model: 'm',
        secretRef: 'memory:p_del_a',
      );
      final profileB = _profile(
        id: 'p_del_b',
        label: 'B',
        provider: AsrProviderIds.openAi,
        baseUrl: _baseUrl,
        model: 'm',
        secretRef: 'memory:p_del_b',
      );
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: profileA.id,
          profiles: <AsrProfile>[profileA, profileB],
        ),
        initialBundle: const AsrSecretBundle(apiKey: 'sk-old'),
      );
      await env.service.loadProfiles(publishHealth: false);
      expect(env.service.localTranscriptionDestination!.credentialVersion, 0);

      final deleted = await env.service.deleteProfile(profileA.id);
      expect(deleted.ok, isTrue, reason: deleted.message);
      expect(env.service.localTranscriptionDestination, isNull);

      expect(await env.service.setActiveProfile(profileB.id), isTrue);
      expect(env.service.localTranscriptionDestination!.credentialVersion, 0);

      final recreated = await env.service.saveProfile(
        profile: _profile(
          id: profileA.id,
          label: 'A',
          provider: AsrProviderIds.openAi,
          baseUrl: _baseUrl,
          model: 'm',
        ),
        secretFields: const AsrSecretBundle(apiKey: 'sk-a-2'),
        keepExistingSecret: false,
      );
      expect(recreated.ok, isTrue, reason: recreated.message);
      expect(await env.service.setActiveProfile(profileA.id), isTrue);
      final after = env.service.localTranscriptionDestination!;
      expect(after.credentialScope, 'p_del_a|memory:p_del_a');
      // One bump at delete, one at the committed re-save.
      expect(after.credentialVersion, 2);
    });

    test('configFailed save leaves the destination version unchanged', () async {
      final profile = _profile(
        id: 'p_cfg_fail',
        provider: AsrProviderIds.openAi,
        baseUrl: _baseUrl,
        model: 'm',
        secretRef: 'memory:p_cfg_fail',
      );
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: profile.id,
          profiles: <AsrProfile>[profile],
        ),
        initialBundle: const AsrSecretBundle(apiKey: 'sk-old'),
        failFirstProfileSave: true,
      );
      await env.service.loadProfiles(publishHealth: false);
      final before = env.service.localTranscriptionDestination!;
      expect(before.credentialVersion, 0);

      final failed = await env.service.saveProfile(
        profile: profile,
        secretFields: const AsrSecretBundle(apiKey: 'sk-new'),
        keepExistingSecret: false,
      );
      expect(failed.ok, isFalse);
      expect(failed.failure, AsrProfileSaveFailure.configFailed);
      expect(env.service.profilesBlocked, isFalse);
      final after = env.service.localTranscriptionDestination;
      expect(after, isNotNull);
      expect(after!.credentialVersion, 0);
      expect(after, before);
      expect(env.memory.value, const AsrSecretBundle(apiKey: 'sk-old'));
    });

    test('retry committing a pending secret write bumps exactly once', () async {
      final profile = _profile(
        id: 'p_retry_target',
        provider: AsrProviderIds.openAi,
        baseUrl: _baseUrl,
        model: 'm',
        secretRef: 'memory:p_retry_target',
      );
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: profile.id,
          profiles: <AsrProfile>[profile],
        ),
        initialBundle: const AsrSecretBundle(apiKey: 'sk-old'),
        journal: _FailOnceClearJournal(),
      );
      await env.service.loadProfiles(publishHealth: false);
      final before = env.service.localTranscriptionDestination!;
      expect(before.credentialVersion, 0);

      final failed = await env.service.saveProfile(
        profile: profile,
        secretFields: const AsrSecretBundle(apiKey: 'sk-new'),
        keepExistingSecret: false,
      );
      expect(failed.ok, isFalse);
      expect(failed.failure, AsrProfileSaveFailure.journalClearFailed);
      expect(env.service.profilesBlocked, isTrue);
      expect(env.service.localTranscriptionDestination, isNull);

      final retried = await env.service.retryPendingProfileTransaction();
      expect(retried.ok, isTrue, reason: retried.message);
      expect(env.service.profilesBlocked, isFalse);
      final after = env.service.localTranscriptionDestination!;
      expect(after.credentialScope, before.credentialScope);
      expect(after.credentialVersion, 1);
      expect(after, transcriptionDestinationForProfile(profile, credentialVersion: 1));
    });

    test('discarding a failed secret write bumps once without counting the failure', () async {
      final profile = _profile(
        id: 'p_discard_write',
        provider: AsrProviderIds.openAi,
        baseUrl: _baseUrl,
        model: 'm',
        secretRef: 'memory:p_discard_write',
      );
      final secretStore = _AlwaysFailWriteStore();
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: profile.id,
          profiles: <AsrProfile>[profile],
        ),
        profileSecretStore: secretStore,
      );
      await env.service.loadProfiles(publishHealth: false);
      final before = env.service.localTranscriptionDestination!;
      expect(before.credentialVersion, 0);

      final failed = await env.service.saveProfile(
        profile: profile,
        secretFields: const AsrSecretBundle(apiKey: 'sk-discard'),
        keepExistingSecret: false,
      );
      expect(failed.ok, isFalse);
      expect(failed.failure, AsrProfileSaveFailure.secretUnconfirmed);
      expect(env.service.profilesBlocked, isTrue);
      expect(env.service.localTranscriptionDestination, isNull);

      secretStore.failWrites = false;
      final discarded = await env.service.discardPendingProfileTransaction();
      expect(discarded.ok, isTrue, reason: discarded.message);
      expect(env.service.profilesBlocked, isFalse);
      final after = env.service.localTranscriptionDestination!;
      expect(after.credentialScope, before.credentialScope);
      // The failed save did not bump; the committed discard bumps once.
      expect(after.credentialVersion, 1);
    });

    test('discarding a rolled-back pending clear bumps once', () async {
      final profile = _profile(
        id: 'p_discard_clear',
        provider: AsrProviderIds.openAi,
        baseUrl: _baseUrl,
        model: 'm',
        secretRef: 'memory:p_discard_clear',
      );
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: profile.id,
          profiles: <AsrProfile>[profile],
        ),
        initialBundle: const AsrSecretBundle(apiKey: 'sk-old'),
        journal: _FailOnceClearJournal(),
        failFirstProfileSave: true,
      );
      await env.service.loadProfiles(publishHealth: false);
      final before = env.service.localTranscriptionDestination!;
      expect(before.credentialScope, 'p_discard_clear|memory:p_discard_clear');
      expect(before.credentialVersion, 0);

      final failed = await env.service.saveProfile(
        profile: profile,
        clearSecret: true,
      );
      expect(failed.ok, isFalse);
      expect(failed.failure, AsrProfileSaveFailure.configFailed);
      expect(env.service.profilesBlocked, isTrue);
      expect(env.service.localTranscriptionDestination, isNull);

      final discarded = await env.service.discardPendingProfileTransaction();
      expect(discarded.ok, isTrue, reason: discarded.message);
      expect(env.service.profilesBlocked, isFalse);
      final after = env.service.localTranscriptionDestination!;
      expect(after.credentialScope, before.credentialScope);
      expect(after.credentialVersion, 1);
      expect(after, transcriptionDestinationForProfile(profile, credentialVersion: 1));
    });

    test('legacy key change bumps a migrated legacy-file profile with the same scope', () async {
      final profile = _profile(
        id: AsrProfileStoreLimits.legacyProfileId,
        label: 'OpenAI',
        provider: AsrProviderIds.openAi,
        baseUrl: _baseUrl,
        model: 'm',
        mode: AsrMode.batch,
        secretRef: AsrSecretRefs.legacyFile,
      );
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: profile.id,
          profiles: <AsrProfile>[profile],
        ),
      );
      await env.service.loadProfiles(publishHealth: false);
      final before = env.service.localTranscriptionDestination!;
      expect(before.credentialScope, '${profile.id}|${AsrSecretRefs.legacyFile}');
      expect(before.credentialVersion, 0);

      const candidate = AsrSettings(
        enabled: true,
        baseUrl: _baseUrl,
        model: 'm',
        mode: AsrMode.batch,
        apiKeyRef: AsrSettings.apiKeyRefFile,
      );
      final saved = await env.service.applySettings(
        candidate,
        apiKey: 'sk-migrated-1',
      );
      expect(saved.ok, isTrue, reason: saved.message);
      var after = env.service.localTranscriptionDestination!;
      expect(after.credentialScope, before.credentialScope);
      expect(after.credentialVersion, 1);
      expect(after.provider, before.provider);
      expect(after.host, before.host);
      expect(after.port, before.port);
      expect(after.model, before.model);

      final nonKey = await env.service.applySettings(
        candidate.copyWith(timeoutMs: 30000),
      );
      expect(nonKey.ok, isTrue, reason: nonKey.message);
      after = env.service.localTranscriptionDestination!;
      expect(after.credentialScope, before.credentialScope);
      expect(after.credentialVersion, 1);

      env.saver.failNext = true;
      final failed = await env.service.applySettings(
        candidate,
        apiKey: 'sk-migrated-2',
      );
      expect(failed.ok, isFalse);
      after = env.service.localTranscriptionDestination!;
      expect(after.credentialVersion, 1);

      final second = await env.service.applySettings(
        candidate,
        apiKey: 'sk-migrated-2',
      );
      expect(second.ok, isTrue, reason: second.message);
      after = env.service.localTranscriptionDestination!;
      expect(after.credentialScope, before.credentialScope);
      expect(after.credentialVersion, 2);

      final cleared = await env.service.applySettings(candidate, clearKey: true);
      expect(cleared.ok, isTrue, reason: cleared.message);
      after = env.service.localTranscriptionDestination!;
      expect(after.credentialScope, isNot(before.credentialScope));
      expect(after, isNot(equals(before)));
    });

    test('legacy key change bumps a migrated legacy-keychain profile with the same scope', () async {
      final profile = _profile(
        id: AsrProfileStoreLimits.legacyProfileId,
        label: 'OpenAI',
        provider: AsrProviderIds.openAi,
        baseUrl: _baseUrl,
        model: 'm',
        mode: AsrMode.batch,
        secretRef: AsrSecretRefs.legacyKeychain,
      );
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: profile.id,
          profiles: <AsrProfile>[profile],
        ),
      );
      await env.service.loadProfiles(publishHealth: false);
      final before = env.service.localTranscriptionDestination!;
      expect(
        before.credentialScope,
        '${profile.id}|${AsrSecretRefs.legacyKeychain}',
      );
      expect(before.credentialVersion, 0);

      const candidate = AsrSettings(
        enabled: true,
        baseUrl: _baseUrl,
        model: 'm',
        mode: AsrMode.batch,
        apiKeyRef: AsrSettings.apiKeyRefKeychain,
      );
      final first = await env.service.applySettings(
        candidate,
        apiKey: 'sk-keychain-1',
      );
      expect(first.ok, isTrue, reason: first.message);
      expect(keychain.stored, 'sk-keychain-1');
      var after = env.service.localTranscriptionDestination!;
      expect(after.credentialScope, before.credentialScope);
      expect(after.credentialVersion, 1);

      final second = await env.service.applySettings(
        candidate,
        apiKey: 'sk-keychain-2',
      );
      expect(second.ok, isTrue, reason: second.message);
      after = env.service.localTranscriptionDestination!;
      expect(after.credentialScope, before.credentialScope);
      expect(after.credentialVersion, 2);
    });

    test('legacy key change leaves scoped and empty-ref profiles unchanged', () async {
      final scoped = _profile(
        id: 'p_scoped_legacy_sync',
        provider: AsrProviderIds.openAi,
        baseUrl: _baseUrl,
        model: 'm',
        mode: AsrMode.batch,
        secretRef: 'memory:p_scoped_legacy_sync',
      );
      final emptyRef = _profile(
        id: 'p_empty_ref',
        provider: AsrProviderIds.openAi,
        baseUrl: _baseUrl,
        model: 'm',
        mode: AsrMode.batch,
      );
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: scoped.id,
          profiles: <AsrProfile>[scoped, emptyRef],
        ),
        initialBundle: const AsrSecretBundle(apiKey: 'sk-initial'),
      );
      await env.service.loadProfiles(publishHealth: false);
      final scopedBefore = env.service.localTranscriptionDestination!;
      expect(scopedBefore.credentialScope, 'p_scoped_legacy_sync|memory:p_scoped_legacy_sync');
      expect(scopedBefore.credentialVersion, 0);

      const candidate = AsrSettings(
        enabled: true,
        baseUrl: _baseUrl,
        model: 'm',
        mode: AsrMode.batch,
        apiKeyRef: AsrSettings.apiKeyRefFile,
      );
      final first = await env.service.applySettings(
        candidate,
        apiKey: 'sk-sync-1',
      );
      expect(first.ok, isTrue, reason: first.message);
      final scopedAfter = env.service.localTranscriptionDestination!;
      expect(scopedAfter.credentialVersion, 0);
      expect(scopedAfter, scopedBefore);

      expect(await env.service.setActiveProfile(emptyRef.id), isTrue);
      final emptyBefore = env.service.localTranscriptionDestination!;
      expect(emptyBefore.credentialVersion, 0);
      expect(emptyBefore.model, 'm');

      final second = await env.service.applySettings(
        candidate,
        apiKey: 'sk-sync-2',
      );
      expect(second.ok, isTrue, reason: second.message);
      final emptyAfter = env.service.localTranscriptionDestination!;
      expect(emptyAfter.credentialVersion, 0);
      expect(emptyAfter, emptyBefore);
    });

    test('saveProfile write or clear on a legacy-ref profile changes its destination scope', () async {
      final legacyWrite = _profile(
        id: 'p_legacy_write',
        label: 'Write',
        provider: AsrProviderIds.openAi,
        baseUrl: _baseUrl,
        model: 'm',
        options: const <String, Object?>{},
        secretRef: AsrSecretRefs.legacyFile,
      );
      final legacyClear = _profile(
        id: 'p_legacy_clear',
        label: 'Clear',
        provider: AsrProviderIds.openAi,
        baseUrl: _baseUrl,
        model: 'm',
        options: const <String, Object?>{},
        secretRef: AsrSecretRefs.legacyFile,
      );
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: legacyWrite.id,
          profiles: <AsrProfile>[legacyWrite, legacyClear],
        ),
      );
      await env.service.loadProfiles(publishHealth: false);

      final beforeWrite = env.service.localTranscriptionDestination!;
      expect(
        beforeWrite.credentialScope,
        'p_legacy_write|${AsrSecretRefs.legacyFile}',
      );
      final written = await env.service.saveProfile(
        profile: legacyWrite,
        secretFields: const AsrSecretBundle(apiKey: 'sk-legacy-write'),
        keepExistingSecret: false,
      );
      expect(written.ok, isTrue, reason: written.message);
      final afterWrite = env.service.localTranscriptionDestination!;
      expect(afterWrite.credentialScope, isNot(beforeWrite.credentialScope));
      expect(afterWrite.credentialScope, 'p_legacy_write|memory:p_legacy_write');
      expect(afterWrite, isNot(equals(beforeWrite)));

      expect(await env.service.setActiveProfile(legacyClear.id), isTrue);
      final beforeClear = env.service.localTranscriptionDestination!;
      expect(
        beforeClear.credentialScope,
        'p_legacy_clear|${AsrSecretRefs.legacyFile}',
      );
      final cleared = await env.service.saveProfile(
        profile: legacyClear,
        clearSecret: true,
      );
      expect(cleared.ok, isTrue, reason: cleared.message);
      final afterClear = env.service.localTranscriptionDestination!;
      expect(afterClear.credentialScope, isNot(beforeClear.credentialScope));
      expect(afterClear, isNot(equals(beforeClear)));
      expect(afterClear.model, beforeClear.model);
      expect(afterClear.host, beforeClear.host);
    });
  });

  group('ready clients and open errors', () {
    test('openLocalTranscription ready client carries the getter destination for a profile', () async {
      final profile = _profile(
        id: 'p_open_client',
        provider: AsrProviderIds.openAi,
        baseUrl: 'http://127.0.0.1:9',
        model: 'm',
        options: const <String, Object?>{'authMode': 'none'},
      );
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: profile.id,
          profiles: <AsrProfile>[profile],
        ),
      );
      await env.service.loadProfiles(publishHealth: false);
      final dest = env.service.localTranscriptionDestination;
      expect(dest, isNotNull);
      final open = await env.service.openLocalTranscription();
      expect(open.isReady, isTrue, reason: open.unavailableReason);
      expect(open.client!.destination, isNotNull);
      expect(open.client!.destination, dest);
      expect(open.client!.destination, transcriptionDestinationForProfile(profile, credentialVersion: 0));
      expect(env.http.calls, 0);
    });

    test('openLocalTranscription ready client carries the getter destination for plain inference', () async {
      final profile = _profile(
        id: 'p_infer_client',
        label: 'Plain inference',
        provider: AsrProviderIds.inference,
        baseUrl: 'http://127.0.0.1:9',
        mode: AsrMode.batch,
      );
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: profile.id,
          profiles: <AsrProfile>[profile],
        ),
      );
      await env.service.loadProfiles(publishHealth: false);
      final dest = env.service.localTranscriptionDestination;
      expect(dest, isNotNull);
      expect(dest!.provider, AsrProviderIds.inference);
      final open = await env.service.openLocalTranscription();
      expect(open.isReady, isTrue, reason: open.unavailableReason);
      expect(open.client!.destination, dest);
      expect(env.http.calls, 0);
    });

    test('openLocalTranscription ready client carries the getter destination in legacy mode', () async {
      final env = await _boot(
        profiles: false,
        settingsLoader: () async =>
            const AsrSettings(baseUrl: 'http://127.0.0.1:9', model: 'm'),
      );
      await env.service.loadSettings();
      final dest = env.service.localTranscriptionDestination;
      expect(dest, isNotNull);
      final open = await env.service.openLocalTranscription();
      expect(open.isReady, isTrue, reason: open.unavailableReason);
      expect(open.client!.destination, dest);
      expect(env.http.calls, 0);
    });

    test('local engine open clients keep the configured identity across engine restarts', () async {
      final engine = _StubEngineService();
      final modelDir = Directory(p.join(root.root.path, 'engine-model'));
      await modelDir.create(recursive: true);
      final modelStore = _ReadyModelStore(modelDir.path);
      final profile = _localProfile(
        baseUrl: '',
        secretRef: null,
      );
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: profile.id,
          profiles: <AsrProfile>[profile],
        ),
        engine: engine,
        modelStore: modelStore,
      );
      await env.service.loadProfiles(publishHealth: false);
      final configured = env.service.localTranscriptionDestination!;
      expect(configured.isLocalEngine, isTrue);
      expect(configured.scheme, 'local-engine');
      expect(configured.host, '');
      expect(configured.port, -1);
      expect(configured.credentialVersion, 0);

      final first = await env.service.openLocalTranscription();
      expect(first.isReady, isTrue, reason: first.unavailableReason);
      expect(first.client!.destination, configured);
      expect(env.service.localTranscriptionDestination, configured);

      final second = await env.service.openLocalTranscription();
      expect(second.isReady, isTrue, reason: second.unavailableReason);
      expect(second.client!.destination, configured);
      expect(env.service.localTranscriptionDestination, configured);
      expect(second.client!.destination, first.client!.destination);
      expect(engine.ensureCalls, 2);
      expect(env.service.activeProfile!.baseUrl, isEmpty);
      expect(
        env.service.activeProfile!.options
            .containsKey(AsrLocalEngineOptions.optionLocalEngineToken),
        isFalse,
      );
    });

    test('openLocalTranscription reports an unparseable active-profile base URL', () async {
      final invalid = _profile(
        id: 'p_bad_open',
        provider: AsrProviderIds.openAi,
        baseUrl: 'not a valid url',
        options: const <String, Object?>{'authMode': 'none'},
      );
      final valid = _profile(
        id: 'p_valid_open',
        provider: AsrProviderIds.openAi,
        baseUrl: 'http://127.0.0.1:9',
        model: 'm',
        options: const <String, Object?>{'authMode': 'none'},
      );
      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: invalid.id,
          profiles: <AsrProfile>[invalid, valid],
        ),
      );
      await env.service.loadProfiles(publishHealth: false);
      expect(env.service.localTranscriptionDestination, isNull);
      final failed = await env.service.openLocalTranscription();
      expect(failed.isReady, isFalse);
      expect(failed.unavailableReason, _zh.asrHealthInvalidUrl);
      expect(env.http.calls, 0);

      expect(await env.service.setActiveProfile(valid.id), isTrue);
      final dest = env.service.localTranscriptionDestination;
      expect(dest, isNotNull);
      final open = await env.service.openLocalTranscription();
      expect(open.isReady, isTrue, reason: open.unavailableReason);
      expect(open.client!.destination, dest);
    });

    test('legacy invalid or empty endpoints keep the baseline unavailable reasons', () async {
      var loaded = const AsrSettings(baseUrl: 'http://127.0.0.1:9', model: 'm');
      final env = await _boot(
        profiles: false,
        settingsLoader: () async => loaded,
      );
      await env.service.loadSettings();
      final ready = await env.service.openLocalTranscription();
      expect(ready.isReady, isTrue, reason: ready.unavailableReason);
      expect(ready.client!.destination, env.service.localTranscriptionDestination);

      loaded = const AsrSettings(baseUrl: 'not a valid url', model: 'm');
      await env.service.loadSettings();
      expect(env.service.localTranscriptionDestination, isNull);
      final invalid = await env.service.openLocalTranscription();
      expect(invalid.isReady, isFalse);
      expect(invalid.unavailableReason, _zh.asrHealthInvalidUrl);

      loaded = const AsrSettings();
      await env.service.loadSettings();
      expect(env.service.localTranscriptionDestination, isNull);
      final empty = await env.service.openLocalTranscription();
      expect(empty.isReady, isFalse);
      expect(empty.unavailableReason, _zh.asrHealthNotConfigured);
    });
  });

  group('outcome, status and pending shapes', () {
    test('local, batch and pending shapes default to the unchanged behavior', () async {
      final before = _dest();
      final after = _dest(host: 'other.example.com');

      const done = LocalTranscriptionOutcome(
        status: LocalTranscriptionStatus.done,
        message: 'done',
      );
      expect(done.text, '');
      expect(done.destinationChanged, isFalse);
      expect(done.destinationOff, isFalse);
      expect(done.previousDestination, isNull);
      expect(done.newDestination, isNull);
      expect(done.remainingPaths, isEmpty);

      final doneFactory = LocalTranscriptionOutcome.done('text');
      expect(doneFactory.status, LocalTranscriptionStatus.done);
      expect(doneFactory.text, 'text');
      expect(doneFactory.destinationChanged, isFalse);
      expect(doneFactory.destinationOff, isFalse);
      expect(doneFactory.previousDestination, isNull);
      expect(doneFactory.newDestination, isNull);
      expect(doneFactory.remainingPaths, isEmpty);

      final paused = LocalTranscriptionOutcome(
        status: LocalTranscriptionStatus.destinationChanged,
        message: 'paused',
        destinationChanged: true,
        destinationOff: false,
        previousDestination: before,
        newDestination: after,
        remainingPaths: const <String>['/tmp/one.wav', '/tmp/two.wav'],
      );
      expect(paused.status, LocalTranscriptionStatus.destinationChanged);
      expect(paused.destinationChanged, isTrue);
      expect(paused.destinationOff, isFalse);
      expect(paused.previousDestination, before);
      expect(paused.newDestination, after);
      expect(paused.remainingPaths, <String>['/tmp/one.wav', '/tmp/two.wav']);

      final pausedOff = LocalTranscriptionOutcome(
        status: LocalTranscriptionStatus.destinationChanged,
        message: 'off',
        destinationChanged: true,
        destinationOff: true,
        previousDestination: before,
        newDestination: null,
        remainingPaths: const <String>['/tmp/one.wav'],
      );
      expect(pausedOff.destinationOff, isTrue);
      expect(pausedOff.newDestination, isNull);
      expect(pausedOff.previousDestination, before);

      const batchDone = BatchTranscriptionOutcome(
        transcribed: 0,
        skipped: 0,
        failed: <BatchTranscriptionFailure>[],
        remainingPaths: <String>[],
        cancelled: false,
      );
      expect(batchDone.destinationChanged, isFalse);
      expect(batchDone.destinationOff, isFalse);
      expect(batchDone.previousDestination, isNull);
      expect(batchDone.newDestination, isNull);

      final batchPaused = BatchTranscriptionOutcome(
        transcribed: 1,
        skipped: 2,
        failed: const <BatchTranscriptionFailure>[],
        remainingPaths: const <String>['/tmp/two.wav'],
        cancelled: false,
        destinationChanged: true,
        destinationOff: false,
        previousDestination: before,
        newDestination: after,
      );
      expect(batchPaused.destinationChanged, isTrue);
      expect(batchPaused.destinationOff, isFalse);
      expect(batchPaused.previousDestination, before);
      expect(batchPaused.newDestination, after);
      expect(batchPaused.transcribed, 1);
      expect(batchPaused.skipped, 2);

      final pending = PendingTranscriptionApproval(
        remainingPaths: const <String>['/tmp/one.wav', '/tmp/two.wav'],
        overwriteExisting: true,
        previousDestination: before,
        newDestination: null,
        destinationOff: true,
      );
      expect(
        pending.remainingPaths,
        <String>['/tmp/one.wav', '/tmp/two.wav'],
      );
      expect(pending.overwriteExisting, isTrue);
      expect(pending.previousDestination, before);
      expect(pending.newDestination, isNull);
      expect(pending.destinationOff, isTrue);

      final nullable = PendingTranscriptionApproval(
        remainingPaths: const <String>['/tmp/one.wav'],
        overwriteExisting: false,
        previousDestination: null,
        newDestination: null,
        destinationOff: false,
      );
      expect(nullable.previousDestination, isNull);
      expect(nullable.newDestination, isNull);
      expect(nullable.destinationOff, isFalse);
      expect(nullable.overwriteExisting, isFalse);
    });

    test('constructors add no required parameters and controllers start without pending approval', () async {
      final bare = AsrService.forTesting();
      addTearDown(bare.dispose);
      expect(bare.profilesEnabled, isFalse);
      expect(bare.localTranscriptionDestination, isNull);

      final legacy = AsrService.forTesting(
        settingsLoader: () async => const AsrSettings(),
        settingsSaver: (_) async {},
        secretStore: MemoryAsrSecretStore(),
        pcmPort: 0,
        logSink: _ignoreLog,
      );
      addTearDown(legacy.dispose);
      expect(legacy.localTranscriptionDestination, isNull);

      final env = await _boot(
        document: AsrProfilesDocument(
          activeProfileId: 'p_ctrl',
          profiles: <AsrProfile>[
            _profile(
              id: 'p_ctrl',
              provider: AsrProviderIds.openAi,
              baseUrl: _baseUrl,
              model: 'm',
              options: const <String, Object?>{'authMode': 'none'},
            ),
          ],
        ),
      );
      await env.service.loadProfiles(publishHealth: false);
      final ble = _NoopBle();
      addTearDown(ble.dispose);
      final controller = RecorderController(
        ble: ble,
        loadPersistedState: false,
        asrService: env.service,
        persistedDeviceLoader: () async =>
            (bound: false, device: null, info: null),
        audioProfileSink: (_) async {},
        opusSampleProbe: (_) async => OpusSampleVerdict.ok,
      );
      addTearDown(controller.dispose);
      await pumpEventQueue();
      expect(controller.pendingTranscriptionApproval, isNull);
      expect(await controller.approvePendingTranscriptionDestination(), isNull);
      expect(controller.cancelPendingTranscriptionDestination(), isEmpty);
    });
  });
}
