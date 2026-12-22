// RecorderController and main.dart wiring for the local transcription engine.
//
// Verifies `asrConfigured` recognizes catalog-backed local profiles (and fails
// closed for unknown model ids), deleting the active local profile stops the
// engine runtime and disables ASR, and the app shutdown hook stops both
// AsrService and TranscriptionEngineService.
//
// Uses a recording engine service fake and a loopback port 0 HTTP fake: no
// helper process start, no real PcmTap, no external network.
import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_secret_bundle_store.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/transcription_engine_service.dart';
import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:anker_recorder/platform/transcription_model_store.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/asr_profile_transaction.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/asr_fakes.dart';

const String _testToken = 'local-engine-test-token-0123456789abcdef';

void _ignoreLog(String message) {}

class _FakeModelStore extends TranscriptionModelStore {
  _FakeModelStore(this.readyPath);

  final String? readyPath;

  @override
  Future<Directory?> readyDirectory(TranscriptionModel model) async {
    final path = readyPath;
    return path == null ? null : Directory(path);
  }
}

class _RecordingEngineService extends TranscriptionEngineService {
  _RecordingEngineService(this.endpoint)
    : super.forTesting(logSink: _ignoreLog);

  final TranscriptionEngineEndpoint endpoint;
  int ensureCalls = 0;
  int stopCalls = 0;

  final List<String> modelPaths = <String>[];
  final List<String?> contexts = <String?>[];

  @override
  Future<TranscriptionEngineEndpoint> ensureReady({
    required String modelId,
    required String modelPath,
    String language = 'auto',
    int idleTimeoutSeconds = 120,
    String? context,
    int? maxSeconds,
  }) async {
    ensureCalls++;
    modelPaths.add(modelPath);
    contexts.add(context);
    return endpoint;
  }

  @override
  Future<void> stop({
    Duration grace = const Duration(milliseconds: 300),
  }) async {
    stopCalls++;
  }
}

class _NoopBle extends BleService {
  @override
  Stream<DecodedPacket> get packets => const Stream.empty();

  @override
  Stream<bool> get connectionState => const Stream.empty();

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => false;

  @override
  Future<void> writeCommand(List<int> frame) async {}
}

class _ControllerEnv {
  _ControllerEnv({
    required this.tempDir,
    required this.server,
    required this.service,
    required this.engine,
    required this.controller,
    required this.logs,
  });

  final Directory tempDir;
  final FakeAsrServer server;
  final AsrService service;
  final _RecordingEngineService engine;
  final RecorderController controller;
  final List<String> logs;

  Future<void> dispose() async {
    controller.dispose();
    await service.dispose();
    await engine.dispose();
    await server.close();
    await AsrProfileStore.debugDrainPendingWrites();
    AsrSecretSaveJournal.debugFileOverride = null;
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  }
}

AsrProfile _localProfile({
  String id = AsrLocalEngineOptions.profileId,
  String? modelId = TranscriptionModelCatalog.defaultModelId,
  bool omitModelId = false,
}) => AsrProfile(
  id: id,
  label: 'Local engine',
  provider: AsrProviderIds.inference,
  mode: AsrMode.batch,
  options: <String, Object?>{
    AsrLocalEngineOptions.optionEngine: AsrLocalEngineOptions.enginePcm2text,
    if (!omitModelId && modelId != null)
      AsrLocalEngineOptions.optionModelId: modelId,
  },
);

Future<_ControllerEnv> _bootController({
  required AsrProfile profile,
  String? readyModelPath = '/tmp/d3200-fake-model/model',
  bool loadPersistedState = false,
}) async {
  final tempDir = await Directory.systemTemp.createTemp(
    'anker_asr_local_engine_ctrl_',
  );
  AsrSecretSaveJournal.debugFileOverride = File(
    p.join(tempDir.path, 'asr_secret_save.json'),
  );
  final server = await FakeAsrServer.start();
  final store = AsrProfileStore(
    fileResolver: () async => File(p.join(tempDir.path, 'asr_profiles.json')),
    legacyFileResolver: () async =>
        File(p.join(tempDir.path, 'asr_settings.json')),
  );
  await store.save(
    AsrProfilesDocument(
      activeProfileId: profile.id,
      profiles: <AsrProfile>[profile],
    ),
  );
  final memory = MemoryAsrSecretBundleStore();
  final endpoint = TranscriptionEngineEndpoint(
    baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
    token: _testToken,
  );
  final engine = _RecordingEngineService(endpoint);
  final logs = <String>[];
  final journal = const AsrSecretSaveJournal();
  final service = AsrService.forTesting(
    settingsLoader: () async => const AsrSettings(),
    settingsSaver: (_) async {},
    secretStore: MemoryAsrSecretStore(),
    profileStore: store,
    profileTransaction: AsrProfileTransaction(
      profileStore: store,
      journal: journal,
    ),
    profileSecretStore: memory,
    saveJournal: journal,
    pcmPort: 0,
    logSink: logs.add,
    transcriptionEngineService: engine,
    transcriptionModelStore: _FakeModelStore(readyModelPath),
  );
  final controller = RecorderController(
    ble: _NoopBle(),
    loadPersistedState: loadPersistedState,
    asrService: service,
    persistedDeviceLoader: () async => (bound: false, device: null, info: null),
    audioProfileSink: (_) async {},
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
  );
  return _ControllerEnv(
    tempDir: tempDir,
    server: server,
    service: service,
    engine: engine,
    controller: controller,
    logs: logs,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'asrConfigured follows local catalog model readiness with empty baseUrl',
    () async {
      final valid = await _bootController(profile: _localProfile());
      addTearDown(valid.dispose);
      await valid.controller.loadAsrProfiles();
      expect(
        valid.controller.activeAsrProfileId,
        AsrLocalEngineOptions.profileId,
      );
      expect(valid.controller.asrConfigured, isTrue);

      final invalid = await _bootController(
        profile: _localProfile(
          id: 'p_bad_local',
          modelId: 'not-a-catalog-model',
        ),
      );
      addTearDown(invalid.dispose);
      await invalid.controller.loadAsrProfiles();
      expect(invalid.controller.activeAsrProfileId, 'p_bad_local');
      expect(
        invalid.controller.asrConfigured,
        isFalse,
        reason: 'unknown local model ids fail closed',
      );
    },
  );

  test(
    'startup restore arms the local engine on demand without probing or spawning',
    () async {
      final env = await _bootController(
        profile: _localProfile(),
        loadPersistedState: true,
      );
      addTearDown(env.dispose);
      await waitUntil(
        () => env.controller.asrEnabled,
        reason: 'persisted local profile restored as enabled',
      );
      // Give any accidental probe/start a chance to run.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(env.engine.ensureCalls, 0);
      expect(env.server.requests, isEmpty);
      expect(env.service.health.value, AsrServiceHealth.stopped);
      expect(env.controller.asrConfigured, isTrue);
    },
  );

  test('deleting the active local profile stops the engine runtime and disables ASR', () async {
    final env = await _bootController(profile: _localProfile());
    addTearDown(env.dispose);
    await env.controller.loadAsrProfiles();
    await env.controller.setAsrEnabled(true);
    expect(env.controller.asrEnabled, isTrue);
    await waitUntil(
      () => env.service.health.value == AsrServiceHealth.ready,
      reason: 'service ready after enabling local profile',
    );
    expect(env.engine.ensureCalls, greaterThanOrEqualTo(1));
    expect(env.engine.stopCalls, 0);
    expect(env.server.getPaths, contains('/health'));
    expect(env.server.requestHeaders.first['x-d3200-token'], [_testToken]);
    expect(env.controller.asrConfigured, isTrue);

    final deleted = await env.controller.deleteAsrProfile(
      AsrLocalEngineOptions.profileId,
    );

    expect(deleted.ok, isTrue);
    expect(env.controller.activeAsrProfileId, isNull);
    expect(env.controller.asrEnabled, isFalse);
    expect(env.controller.asrConfigured, isFalse);
    expect(env.engine.stopCalls, 1);
    final raw = await File(p.join(env.tempDir.path, 'asr_profiles.json'))
        .readAsString();
    expect(raw, isNot(contains(_testToken)));
    expect(raw, isNot(contains('localEngineToken')));
  });

  test(
    'enabling a local profile passes readyDirectory path and Qwen context to ensureReady',
    () async {
      final profile = AsrProfile(
        id: AsrLocalEngineOptions.profileId,
        label: 'Local engine',
        provider: AsrProviderIds.inference,
        mode: AsrMode.batch,
        options: const <String, Object?>{
          AsrLocalEngineOptions.optionEngine:
              AsrLocalEngineOptions.enginePcm2text,
          AsrLocalEngineOptions.optionModelId: 'qwen3-asr-0.6b-8bit',
          AsrLocalEngineOptions.optionContext: '  热词提示  ',
        },
      );
      final env = await _bootController(profile: profile);
      addTearDown(env.dispose);
      await env.controller.loadAsrProfiles();
      await env.controller.setAsrEnabled(true);
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'local profile ready after enabling',
      );
      expect(env.engine.modelPaths, ['/tmp/d3200-fake-model/model']);
      expect(env.engine.contexts, ['热词提示']);
    },
  );

  test(
    'main stopAsr stops AsrService and TranscriptionEngineService together',
    () {
      final source = File('lib/main.dart').readAsStringSync();
      expect(
        source,
        contains("import 'platform/transcription_engine_service.dart';"),
      );
      final start = source.indexOf('stopAsr:');
      expect(start, isNonNegative, reason: 'missing stopAsr in main.dart');
      final end = source.indexOf('log:', start);
      expect(end, greaterThan(start));
      final block = source.substring(start, end);
      expect(block, contains('AsrService.instance.stop()'));
      expect(block, contains('TranscriptionEngineService.instance.stop()'));
    },
  );
}
