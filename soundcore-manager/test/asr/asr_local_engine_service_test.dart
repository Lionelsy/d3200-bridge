// AsrService local transcription engine integration.
//
// Covers the built-in `pcm2text` profile: model readiness fail-closed,
// on-demand supervisor startup and 60 s cold-start ceiling, the in-memory-only
// runtime endpoint/token injection, `X-D3200-Token` on `/health` and
// `/inference`, `testProfile` / `openLocalTranscription` / live batch take
// routing, token redaction, profile deletion stopping the runtime, and the
// unchanged plain inference profile behavior.
//
// Every test is offline: the engine supervisor runs against a fake Process
// and loopback port 0 HTTP/PcmTap fakes; no helper binary or external network
// is used.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_secret_bundle_store.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/platform/model_transfer.dart';
import 'package:anker_recorder/platform/transcription_engine_service.dart';
import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:anker_recorder/platform/transcription_model_store.dart';
import 'package:anker_recorder/platform/transcription_presets.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/asr_profile_transaction.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

import '../support/asr_fakes.dart';

const String _testToken = 'local-engine-test-token-0123456789abcdef';
const String _fakeModelPath = '/tmp/d3200-fake-model-path';
const String _localProfileId = AsrLocalEngineOptions.profileId;

final _zh = lookupAppLocalizations(const Locale('zh'));

void _ignoreLog(String message) {}

class _FakeProcess implements Process {
  @override
  final int pid = 4343;

  final StreamController<List<int>> _stdout = StreamController<List<int>>();
  final StreamController<List<int>> _stderr = StreamController<List<int>>();
  final Completer<int> _exitCode = Completer<int>();
  final List<ProcessSignal> kills = <ProcessSignal>[];
  IOSink? _stdin;

  @override
  Stream<List<int>> get stdout => _stdout.stream;

  @override
  Stream<List<int>> get stderr => _stderr.stream;

  @override
  IOSink get stdin => _stdin ??= IOSink(StreamController<List<int>>().sink);

  @override
  Future<int> get exitCode => _exitCode.future;

  bool get isFinished => _exitCode.isCompleted;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    kills.add(signal);
    if (signal == ProcessSignal.sigterm) {
      finish(-15);
    } else if (signal == ProcessSignal.sigkill) {
      finish(-9);
    }
    return true;
  }

  void emit(String line) {
    if (_stderr.isClosed) return;
    _stderr.add(utf8.encode('$line\n'));
  }

  void finish(int code) {
    if (_exitCode.isCompleted) return;
    _exitCode.complete(code);
    if (!_stderr.isClosed) _stderr.close();
    if (!_stdout.isClosed) _stdout.close();
  }
}

class _FakePlatform implements ModelTransferPlatform {
  @override
  Future<int> beginActivity(String reason) async => 1;

  @override
  Future<void> endActivity(int id) async {}

  @override
  Future<int> availableDiskBytes(String path) async => 1 << 30;

  @override
  Future<Map<String, Object?>> systemProxySettings() async =>
      const <String, Object?>{};
}

class _EngineRig {
  _EngineRig({
    required int port,
    String token = _testToken,
    Duration readyTimeout = const Duration(seconds: 3),
    Duration? readyDelay,
    bool emitReady = true,
    bool spawnFails = false,
    int maxRestartAttempts = 5,
  }) : platform = _FakePlatform() {
    engine = TranscriptionEngineService.forTesting(
      launcher: (args) async {
        launches.add(List<String>.of(args));
        if (spawnFails) throw StateError('spawn failed');
        final delay = readyDelay;
        if (delay != null) await Future<void>.delayed(delay);
        final process = _FakeProcess();
        processes.add(process);
        if (emitReady) {
          process.emit('pcm2text starting');
          process.emit('pcm2text model-loading');
          process.emit('pcm2text ready {"port":$port}');
        }
        return process;
      },
      platform: platform,
      retryBase: const Duration(milliseconds: 1),
      readyTimeout: readyTimeout,
      stableRun: const Duration(seconds: 30),
      maxRestartAttempts: maxRestartAttempts,
      logSink: logs.add,
      tokenFactory: () => token,
    );
  }

  final _FakePlatform platform;
  final List<List<String>> launches = <List<String>>[];
  final List<_FakeProcess> processes = <_FakeProcess>[];
  final List<String> logs = <String>[];
  late final TranscriptionEngineService engine;
}

class _FakeModelStore extends TranscriptionModelStore {
  _FakeModelStore({this.readyPath});

  String? readyPath;
  final List<String> requestedIds = <String>[];

  @override
  Future<File?> readyFile(TranscriptionModel model) async {
    requestedIds.add(model.id);
    final path = readyPath;
    return path == null ? null : File(path);
  }
}

class _ThrowingEngineService extends TranscriptionEngineService {
  _ThrowingEngineService(this.error) : super.forTesting(logSink: _ignoreLog);

  final Object error;
  int ensureCalls = 0;

  @override
  Future<TranscriptionEngineEndpoint> ensureReady({
    required String modelId,
    required String modelPath,
    String language = 'auto',
    int idleTimeoutSeconds = 120,
    int threads = 0,
  }) async {
    ensureCalls++;
    throw error;
  }
}

class _ServiceEnv {
  _ServiceEnv({
    required this.tempDir,
    required this.server,
    required this.store,
    required this.memory,
    required this.service,
    required this.engine,
    required this.rig,
    required this.fakeModel,
    required this.logs,
    required this.profileFile,
    required this.modelRoot,
    required this.tap,
  });

  final Directory tempDir;
  final FakeAsrServer server;
  final AsrProfileStore store;
  final MemoryAsrSecretBundleStore memory;
  final AsrService service;
  final TranscriptionEngineService engine;
  final _EngineRig? rig;
  final _FakeModelStore? fakeModel;
  final List<String> logs;
  final File profileFile;
  final Directory modelRoot;
  final FakePcmTap? tap;

  Future<void> dispose() async {
    await service.dispose();
    await engine.dispose();
    final activeRig = rig;
    if (activeRig != null) {
      for (final process in activeRig.processes) {
        process.finish(-15);
      }
    }
    await tap?.close();
    await server.close();
    await AsrProfileStore.debugDrainPendingWrites();
    AsrSecretSaveJournal.debugFileOverride = null;
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  }
}

AsrProfile _localProfile({
  String id = _localProfileId,
  String? modelId = TranscriptionModelCatalog.defaultModelId,
  bool omitModelId = false,
  Object? idleTimeoutSeconds = AsrLocalEngineOptions.defaultIdleTimeoutSeconds,
  bool omitIdleTimeout = false,
  String language = '',
  Map<String, Object?> extraOptions = const <String, Object?>{},
}) => AsrProfile(
  id: id,
  label: 'Local engine',
  provider: AsrProviderIds.inference,
  mode: AsrMode.batch,
  language: language,
  options: <String, Object?>{
    AsrLocalEngineOptions.optionEngine: AsrLocalEngineOptions.enginePcm2text,
    if (!omitModelId && modelId != null)
      AsrLocalEngineOptions.optionModelId: modelId,
    if (!omitIdleTimeout)
      AsrLocalEngineOptions.optionIdleTimeoutSeconds: idleTimeoutSeconds,
    ...extraOptions,
  },
);

AsrProfile _plainInferenceProfile(String baseUrl) => AsrProfile(
  id: 'p_infer01',
  label: 'Plain inference',
  provider: AsrProviderIds.inference,
  baseUrl: baseUrl,
  model: 'ignored-model',
  language: 'zh',
  mode: AsrMode.batch,
);

Future<_ServiceEnv> _boot({
  AsrProfile? profile,
  FakeAsrServer? server,
  FakePcmTap? tap,
  bool modelReady = true,
  bool useRealModelStore = false,
  TranscriptionEngineService? engineOverride,
  Duration engineReadyTimeout = const Duration(seconds: 3),
  Duration? engineReadyDelay,
  bool emitEngineReady = true,
  bool engineSpawnFails = false,
  int engineMaxRestartAttempts = 5,
  Duration localEngineReadyTimeout = AsrService.defaultLocalEngineReadyTimeout,
  Duration tailDrain = Duration.zero,
  Duration finalTimeout = const Duration(seconds: 3),
  String token = _testToken,
}) async {
  final tempDir = await Directory.systemTemp.createTemp(
    'anker_asr_local_engine_',
  );
  AsrSecretSaveJournal.debugFileOverride = File(
    p.join(tempDir.path, 'asr_secret_save.json'),
  );
  final fakeServer = server ?? await FakeAsrServer.start();
  final profileFile = File(p.join(tempDir.path, 'asr_profiles.json'));
  final store = AsrProfileStore(
    fileResolver: () async => profileFile,
    legacyFileResolver: () async =>
        File(p.join(tempDir.path, 'asr_settings.json')),
  );
  final memory = MemoryAsrSecretBundleStore();
  final activeProfile = profile ?? _localProfile();
  await store.save(
    AsrProfilesDocument(
      activeProfileId: activeProfile.id,
      profiles: <AsrProfile>[activeProfile],
    ),
  );
  final modelRoot = Directory(p.join(tempDir.path, 'models'));
  final fakeModel = useRealModelStore
      ? null
      : _FakeModelStore(readyPath: modelReady ? _fakeModelPath : null);
  final modelStore = useRealModelStore
      ? TranscriptionModelStore(rootOverride: modelRoot)
      : fakeModel!;
  _EngineRig? rig;
  final TranscriptionEngineService engine;
  if (engineOverride != null) {
    engine = engineOverride;
  } else {
    rig = _EngineRig(
      port: fakeServer.port,
      token: token,
      readyTimeout: engineReadyTimeout,
      readyDelay: engineReadyDelay,
      emitReady: emitEngineReady,
      spawnFails: engineSpawnFails,
      maxRestartAttempts: engineMaxRestartAttempts,
    );
    engine = rig.engine;
  }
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
    pcmPort: tap?.port ?? 0,
    tailDrain: tailDrain,
    finalTimeout: finalTimeout,
    logSink: logs.add,
    transcriptionEngineService: engine,
    transcriptionModelStore: modelStore,
    localEngineReadyTimeout: localEngineReadyTimeout,
  );
  return _ServiceEnv(
    tempDir: tempDir,
    server: fakeServer,
    store: store,
    memory: memory,
    service: service,
    engine: engine,
    rig: rig,
    fakeModel: fakeModel,
    logs: logs,
    profileFile: profileFile,
    modelRoot: modelRoot,
    tap: tap,
  );
}

String _argValue(List<String> args, String flag) {
  final index = args.indexOf(flag);
  expect(index, isNonNegative, reason: 'missing $flag in $args');
  expect(index + 1, lessThan(args.length), reason: 'missing value for $flag');
  return args[index + 1];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('AsrLocalEngineProfile recognition', () {
    test(
      'recognizes inference + options.engine=pcm2text and normalizes options',
      () {
        final local = _localProfile();
        expect(AsrLocalEngineProfile.matches(local), isTrue);
        expect(
          AsrLocalEngineProfile.modelIdOf(local),
          TranscriptionModelCatalog.defaultModelId,
        );
        expect(
          AsrLocalEngineProfile.modelIdOf(_localProfile(omitModelId: true)),
          TranscriptionModelCatalog.defaultModelId,
        );
        expect(AsrLocalEngineProfile.idleTimeoutSecondsOf(local), 120);
        expect(
          AsrLocalEngineProfile.idleTimeoutSecondsOf(
            _localProfile(idleTimeoutSeconds: 5),
          ),
          30,
        );
        expect(
          AsrLocalEngineProfile.idleTimeoutSecondsOf(
            _localProfile(idleTimeoutSeconds: 5000),
          ),
          1800,
        );
        expect(
          AsrLocalEngineProfile.idleTimeoutSecondsOf(
            _localProfile(idleTimeoutSeconds: '45'),
          ),
          45,
        );
        expect(
          AsrLocalEngineProfile.idleTimeoutSecondsOf(
            _localProfile(omitIdleTimeout: true),
          ),
          AsrLocalEngineOptions.defaultIdleTimeoutSeconds,
        );
        expect(AsrLocalEngineProfile.hasCatalogModel(local), isTrue);
        expect(
          AsrLocalEngineProfile.hasCatalogModel(
            _localProfile(modelId: 'not-a-catalog-model'),
          ),
          isFalse,
        );
        expect(
          AsrLocalEngineProfile.matches(_plainInferenceProfile('http://x')),
          isFalse,
        );
        expect(
          AsrLocalEngineProfile.matches(
            AsrProfile(
              id: 'p_other01',
              label: 'Other engine',
              provider: AsrProviderIds.inference,
              mode: AsrMode.batch,
              options: const <String, Object?>{'engine': 'other'},
            ),
          ),
          isFalse,
        );
        expect(AsrLocalEngineProfile.tokenOf(local), isNull);
        expect(
          AsrLocalEngineProfile.tokenOf(
            _localProfile(
              extraOptions: const <String, Object?>{
                AsrLocalEngineOptions.optionLocalEngineToken: 'token-1234',
              },
            ),
          ),
          'token-1234',
        );
      },
    );
  });

  group('probe and cold start', () {
    test('probe cold-starts the engine, waits for ready, and probes /health with X-D3200-Token', () async {
      final env = await _boot(
        engineReadyDelay: const Duration(milliseconds: 50),
      );
      addTearDown(env.dispose);

      final sw = Stopwatch()..start();
      final availability = await env.service.probe();
      sw.stop();

      expect(availability.available, isTrue);
      expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(30));
      expect(env.rig!.launches, hasLength(1));
      final args = env.rig!.launches.single;
      expect(_argValue(args, '--model'), _fakeModelPath);
      expect(_argValue(args, '--language'), 'auto');
      expect(_argValue(args, '--idle-timeout'), '120');
      expect(_argValue(args, '--token'), _testToken);
      expect(_argValue(args, '--port'), '0');
      expect(int.tryParse(_argValue(args, '--parent-pid')), isNotNull);
      expect(env.fakeModel!.requestedIds, [
        TranscriptionModelCatalog.defaultModelId,
      ]);

      expect(env.service.health.value, AsrServiceHealth.stopped);
      expect(env.server.getPaths, ['/health']);
      expect(env.server.requestHeaders, hasLength(1));
      expect(env.server.requestHeaders.single['x-d3200-token'], [_testToken]);
      expect(env.server.requestHeaders.single['authorization'], isNull);
      expect(env.server.sawStreamRequest, isFalse);
      expect(env.server.totalTranscriptionRequests, 0);

      expect(env.service.healthDetail.value, isNot(contains(_testToken)));
      expect(env.logs.join('\n'), isNot(contains(_testToken)));
      expect(env.service.activeProfile!.baseUrl, isEmpty);
      expect(
        env.service.activeProfile!.options.containsKey(
          AsrLocalEngineOptions.optionLocalEngineToken,
        ),
        isFalse,
      );
      final persisted = await env.profileFile.readAsString();
      expect(persisted, isNot(contains(_testToken)));
      expect(persisted, isNot(contains('localEngineToken')));
    });

    test('start without a prior probe cold-starts the engine', () async {
      final env = await _boot();
      addTearDown(env.dispose);

      env.service.start();
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'service ready after cold start',
      );

      expect(env.rig!.launches, hasLength(1));
      expect(env.server.getPaths, ['/health']);
      expect(env.server.requestHeaders.single['x-d3200-token'], [_testToken]);
      expect(env.service.healthDetail.value, contains(_zh.asrConfigModeBatch));
      await env.service.stop();
    });

    test('cold-start timeout is capped at 60 s and fails closed', () async {
      expect(
        AsrService.defaultLocalEngineReadyTimeout,
        const Duration(seconds: 60),
      );
      final env = await _boot(
        emitEngineReady: false,
        engineReadyTimeout: const Duration(seconds: 5),
        localEngineReadyTimeout: const Duration(milliseconds: 80),
      );
      addTearDown(env.dispose);

      final sw = Stopwatch()..start();
      final availability = await env.service.probe();
      sw.stop();

      expect(availability.available, isFalse);
      expect(availability.reason, _zh.settingsAsrErrorLocalEngineStartFailed);
      expect(env.service.health.value, AsrServiceHealth.failed);
      expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(60));
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
      expect(env.server.requests, isEmpty);
      expect(env.rig!.launches, hasLength(1));
      expect(env.logs.join('\n'), contains('local engine ready timeout'));
      expect(env.logs.join('\n'), isNot(contains(_testToken)));
    });

    test('start cold-start timeout fails closed without fallback', () async {
      final env = await _boot(
        emitEngineReady: false,
        engineReadyTimeout: const Duration(seconds: 5),
        localEngineReadyTimeout: const Duration(milliseconds: 80),
      );
      addTearDown(env.dispose);

      env.service.start();
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.failed,
        reason: 'start timeout health failed',
      );

      expect(
        env.service.healthDetail.value,
        contains(_zh.settingsAsrErrorLocalEngineStartFailed),
      );
      expect(env.server.requests, isEmpty);
      expect(env.rig!.launches, hasLength(1));
      await env.service.stop();
    });
  });

  group('model readiness fail-closed', () {
    test(
      'missing model fails closed before spawning the engine or networking',
      () async {
        final env = await _boot(useRealModelStore: true);
        addTearDown(env.dispose);

        final availability = await env.service.probe();
        expect(availability.available, isFalse);
        expect(availability.reason, _zh.settingsAsrErrorLocalModelMissing);
        expect(env.service.health.value, AsrServiceHealth.unavailable);
        expect(env.rig!.launches, isEmpty);
        expect(env.server.requests, isEmpty);

        final tested = await env.service.testProfile(_localProfile());
        expect(tested.kind, AsrTranscriptionTestKind.network);
        expect(tested.message, _zh.settingsAsrErrorLocalModelMissing);
        expect(env.rig!.launches, isEmpty);
        expect(env.server.requests, isEmpty);

        final open = await env.service.openLocalTranscription();
        expect(open.isReady, isFalse);
        expect(open.unavailableReason, _zh.settingsAsrErrorLocalModelMissing);
        expect(env.rig!.launches, isEmpty);
        expect(env.server.requests, isEmpty);
      },
    );

    test(
      'model with a mismatched file length fails closed as missing',
      () async {
        final env = await _boot(useRealModelStore: true);
        addTearDown(env.dispose);
        final model = TranscriptionModelCatalog.byId(
          TranscriptionModelCatalog.defaultModelId,
        )!;
        final dir = Directory(p.join(env.modelRoot.path, model.id));
        await dir.create(recursive: true);
        await File(p.join(dir.path, model.fileName))
            .writeAsBytes(<int>[1, 2, 3, 4], flush: true);
        await File(p.join(dir.path, 'manifest.json')).writeAsString(
          jsonEncode(<String, Object?>{
            'modelId': model.id,
            'sha256': model.sha256,
            'bytes': model.bytes,
            'source': 'https://example.invalid/model',
            'license': model.license,
            'downloadedAt': '2026-12-22T00:00:00Z',
            'catalogVersion': TranscriptionModelCatalog.catalogVersion,
          }),
        );

        final availability = await env.service.probe();
        expect(availability.available, isFalse);
        expect(availability.reason, _zh.settingsAsrErrorLocalModelMissing);
        expect(env.rig!.launches, isEmpty);
        expect(env.server.requests, isEmpty);
      },
    );

    test('unknown catalog model id fails closed as missing', () async {
      final env = await _boot(
        profile: _localProfile(modelId: 'no-such-catalog-model'),
      );
      addTearDown(env.dispose);

      final availability = await env.service.probe();
      expect(availability.available, isFalse);
      expect(availability.reason, _zh.settingsAsrErrorLocalModelMissing);
      expect(env.rig!.launches, isEmpty);
      expect(env.fakeModel!.requestedIds, isEmpty);
      expect(env.server.requests, isEmpty);
    });
  });

  group('runtime token handling', () {
    test(
      'token stays in memory and never persists, logs, or leaks into errors',
      () async {
        final env = await _boot();
        addTearDown(env.dispose);
        env.server.transcriptionText = (_) => '本地转写';

        expect((await env.service.probe()).available, isTrue);
        expect(env.rig!.launches, hasLength(1));
        expect(env.service.activeProfile!.baseUrl, isEmpty);
        expect(
          env.service.activeProfile!.options.containsKey(
            AsrLocalEngineOptions.optionLocalEngineToken,
          ),
          isFalse,
        );

        final tested = await env.service.testProfile(
          _localProfile(),
          persistVerification: true,
        );
        expect(tested.isSuccess, isTrue);
        expect(tested.text, '本地转写');
        expect(tested.message, isNot(contains(_testToken)));
        expect(env.rig!.launches, hasLength(1));

        final open = await env.service.openLocalTranscription();
        expect(open.isReady, isTrue);
        expect(open.client!.supportsWholeFilePcm, isTrue);
        expect(open.client!.secretValues, contains(_testToken));
        final text = await open.client!.upload(
          buildWav16k(buildAsrTestPcm16k()),
        );
        expect(text, '本地转写');
        expect(env.rig!.launches, hasLength(1));

        final raw = await env.profileFile.readAsString();
        expect(raw, isNot(contains(_testToken)));
        expect(raw, isNot(contains('localEngineToken')));
        expect(raw, contains('pcm2text'));
        final savedDoc = env.service.profilesDocument.profiles.single;
        expect(savedDoc.baseUrl, isEmpty);
        expect(savedDoc.verifiedAt, isNotNull);

        // Defensive strip: a runtime copy accidentally passed to saveProfile
        // must never reach disk or the in-memory document.
        final dirty = env.service.activeProfile!.copyWith(
          baseUrl: 'http://127.0.0.1:${env.server.port}',
          options: <String, Object?>{
            ...env.service.activeProfile!.options,
            AsrLocalEngineOptions.optionLocalEngineToken: _testToken,
          },
        );
        final saved = await env.service.saveProfile(profile: dirty);
        expect(saved.ok, isTrue);
        expect(saved.profile, isNotNull);
        expect(
          saved.profile!.options.containsKey(
            AsrLocalEngineOptions.optionLocalEngineToken,
          ),
          isFalse,
        );
        expect(saved.profile!.baseUrl, isEmpty);
        final rawAfter = await env.profileFile.readAsString();
        expect(rawAfter, isNot(contains(_testToken)));
        expect(rawAfter, isNot(contains('localEngineToken')));

        // An auth failure detail must not echo the runtime token.
        env.server.healthStatus = 401;
        final bad = await env.service.probe();
        expect(bad.available, isFalse);
        expect(bad.reason, isNot(contains(_testToken)));
        expect(env.service.healthDetail.value, isNot(contains(_testToken)));

        expect(env.logs.join('\n'), isNot(contains(_testToken)));
        expect(env.rig!.logs.join('\n'), isNot(contains(_testToken)));
      },
    );

    test('engine exceptions map to the three ARB errors without leaking reason or token', () async {
      final cases = <(TranscriptionEngineException, String)>[
        (
          const TranscriptionEngineException(
            'helper unavailable',
            key: TranscriptionEngineErrorKeys.unavailable,
          ),
          _zh.settingsAsrErrorLocalEngineUnavailable,
        ),
        (
          const TranscriptionEngineException(
            'spawn failed',
            key: TranscriptionEngineErrorKeys.startFailed,
          ),
          _zh.settingsAsrErrorLocalEngineStartFailed,
        ),
        (
          const TranscriptionEngineException(
            'model missing',
            key: TranscriptionEngineErrorKeys.modelMissing,
          ),
          _zh.settingsAsrErrorLocalModelMissing,
        ),
        (
          TranscriptionEngineException('echo $_testToken'),
          _zh.settingsAsrErrorLocalEngineUnavailable,
        ),
      ];
      for (final item in cases) {
        final engine = _ThrowingEngineService(item.$1);
        final env = await _boot(engineOverride: engine);
        addTearDown(env.dispose);

        final availability = await env.service.probe();
        expect(availability.available, isFalse, reason: '${item.$1}');
        expect(availability.reason, item.$2, reason: '${item.$1}');
        expect(engine.ensureCalls, 1);
        expect(env.server.requests, isEmpty);
        expect(env.logs.join('\n'), isNot(contains(_testToken)));
        expect(env.service.healthDetail.value, isNot(contains(_testToken)));
      }
    });

    test(
      'spawn failures exhaust bounded retries and surface start-failed',
      () async {
        final env = await _boot(
          engineSpawnFails: true,
          engineMaxRestartAttempts: 1,
          engineReadyTimeout: const Duration(seconds: 1),
        );
        addTearDown(env.dispose);

        final availability = await env.service.probe();
        expect(availability.available, isFalse);
        expect(availability.reason, _zh.settingsAsrErrorLocalEngineStartFailed);
        expect(env.service.health.value, AsrServiceHealth.failed);
        expect(env.server.requests, isEmpty);
        expect(env.rig!.launches, hasLength(2));
        expect(env.engine.health.value.state, TranscriptionEngineState.failed);
        expect(env.rig!.logs.join('\n'), isNot(contains(_testToken)));
        expect(env.logs.join('\n'), isNot(contains(_testToken)));
      },
    );
  });

  group('runtime endpoint routing', () {
    test(
      'local profile legacy settings keep baseUrl empty and never fall back to :8080',
      () async {
        final env = await _boot(
          engineReadyDelay: const Duration(milliseconds: 50),
        );
        addTearDown(env.dispose);

        final settings = await env.service.loadSettings();
        expect(settings.enabled, isTrue);
        expect(settings.baseUrl, isEmpty);
        expect(settings.hasBaseUrl, isFalse);
        expect(env.rig!.launches, isEmpty);

        final probeFuture = env.service.probe();
        await waitUntil(
          () => env.rig!.launches.isNotEmpty,
          reason: 'engine launched for explicit probe',
        );
        // A settings-page profile reload racing the prepare must not replace
        // the runtime endpoint with the legacy inference default.
        await env.service.loadProfiles();

        final availability = await probeFuture;
        expect(availability.available, isTrue);
        expect(env.server.getPaths, ['/health']);
        expect(env.server.requestHeaders.single['x-d3200-token'], [_testToken]);
        expect(env.server.requestHeaders.single['authorization'], isNull);
      },
    );

    test(
      'startLocalEngineOnDemand arms idle and the first live take starts the engine',
      () async {
        final tap = await FakePcmTap.start();
        final env = await _boot(
          tap: tap,
          tailDrain: Duration.zero,
          finalTimeout: const Duration(seconds: 5),
        );
        addTearDown(env.dispose);
        env.server.transcriptionText = (_) => '按需本地';

        final settings = await env.service.loadSettings();
        expect(settings.enabled, isTrue);
        expect(env.rig!.launches, isEmpty);

        env.service.startLocalEngineOnDemand();
        expect(env.service.health.value, AsrServiceHealth.stopped);
        expect(env.rig!.launches, isEmpty);
        expect(env.fakeModel!.requestedIds, isEmpty);
        expect(env.server.requests, isEmpty);

        final finalFuture = env.service.events
            .firstWhere((event) => event.isFinal && event.takeToken == 88)
            .timeout(const Duration(seconds: 5));
        env.service.startTake(88, fileId: 12);
        await tap.waitForClients(1);
        await waitUntil(
          () => env.service.health.value == AsrServiceHealth.ready,
          reason: 'lazy live take session ready',
        );
        expect(env.rig!.launches, hasLength(1));
        expect(env.fakeModel!.requestedIds, [
          TranscriptionModelCatalog.defaultModelId,
        ]);
        await tap.write(pcm16(200));
        await tap.drainAndWaitForReconnect();
        env.service.stopTake(88);
        final finalEvent = await finalFuture;

        expect(finalEvent.text, '按需本地');
        expect(env.rig!.launches, hasLength(1));
        expect(env.server.getPaths, isEmpty, reason: 'take skips /health probe');
        expect(env.server.sawStreamRequest, isFalse);
        expect(env.server.inferenceRequests, 1);
        final upload = env.server.inferenceBatches.single;
        expect(upload.uri.path, '/inference');
        expect(upload.headers['x-d3200-token'], [_testToken]);
        expect(upload.authorization, isNull);
        expect(env.logs.join('\n'), isNot(contains(_testToken)));
      },
    );

    test('testProfile uses the runtime endpoint and token, and persists verification only', () async {
      final env = await _boot();
      addTearDown(env.dispose);
      env.server.transcriptionText = (_) => '实测通过';
      await env.service.loadSettings();

      final result = await env.service.testProfile(
        _localProfile(),
        persistVerification: true,
      );

      expect(result.kind, AsrTranscriptionTestKind.success);
      expect(result.text, '实测通过');
      expect(env.server.getPaths, isEmpty);
      expect(env.server.sawStreamRequest, isFalse);
      expect(env.server.inferenceRequests, 1);
      final upload = env.server.inferenceBatches.single;
      expect(upload.uri.path, '/inference');
      expect(upload.headers['x-d3200-token'], [_testToken]);
      expect(upload.authorization, isNull);
      expect(upload.fields.containsKey('model'), isFalse);
      expect(upload.fields['response_format'], 'json');
      expect(env.rig!.launches, hasLength(1));

      final persisted = env.service.profilesDocument.profiles.single;
      expect(persisted.verifiedAt, isNotNull);
      expect(persisted.baseUrl, isEmpty);
      final raw = await env.profileFile.readAsString();
      expect(raw, isNot(contains(_testToken)));
      expect(raw, isNot(contains('localEngineToken')));
      expect(env.logs.join('\n'), isNot(contains(_testToken)));
    });

    test(
      'testProfile surfaces local engine errors without HTTP or fallback',
      () async {
        final env = await _boot(
          engineOverride: _ThrowingEngineService(
            const TranscriptionEngineException(
              'not ready',
              key: TranscriptionEngineErrorKeys.unavailable,
            ),
          ),
        );
        addTearDown(env.dispose);

        final result = await env.service.testProfile(_localProfile());
        expect(result.kind, AsrTranscriptionTestKind.network);
        expect(result.message, _zh.settingsAsrErrorLocalEngineUnavailable);
        expect(env.server.requests, isEmpty);
      },
    );

    test(
      'openLocalTranscription uploads through the runtime endpoint with token',
      () async {
        final env = await _boot();
        addTearDown(env.dispose);
        env.server.transcriptionText = (_) => '文件转写';
        await env.service.loadSettings();

        final open = await env.service.openLocalTranscription();
        expect(open.isReady, isTrue);
        expect(open.client!.supportsWholeFilePcm, isTrue);
        expect(open.client!.secretValues, contains(_testToken));
        final text = await open.client!.upload(
          buildWav16k(buildAsrTestPcm16k()),
        );

        expect(text, '文件转写');
        expect(env.server.getPaths, isEmpty);
        expect(env.server.inferenceRequests, 1);
        final upload = env.server.inferenceBatches.single;
        expect(upload.uri.path, '/inference');
        expect(upload.headers['x-d3200-token'], [_testToken]);
        expect(upload.authorization, isNull);
        expect(upload.fields.containsKey('model'), isFalse);
        expect(env.rig!.launches, hasLength(1));
        expect(env.logs.join('\n'), isNot(contains(_testToken)));
      },
    );

    test(
      'openLocalTranscription fails closed for missing model and engine errors',
      () async {
        final missingEnv = await _boot(useRealModelStore: true);
        addTearDown(missingEnv.dispose);
        final missing = await missingEnv.service.openLocalTranscription();
        expect(missing.isReady, isFalse);
        expect(
          missing.unavailableReason,
          _zh.settingsAsrErrorLocalModelMissing,
        );
        expect(missingEnv.rig!.launches, isEmpty);
        expect(missingEnv.server.requests, isEmpty);

        final failingEnv = await _boot(
          engineOverride: _ThrowingEngineService(
            const TranscriptionEngineException(
              'spawn failed',
              key: TranscriptionEngineErrorKeys.startFailed,
            ),
          ),
        );
        addTearDown(failingEnv.dispose);
        final failed = await failingEnv.service.openLocalTranscription();
        expect(failed.isReady, isFalse);
        expect(
          failed.unavailableReason,
          _zh.settingsAsrErrorLocalEngineStartFailed,
        );
        expect(failingEnv.server.requests, isEmpty);
      },
    );

    test(
      'live batch take resolves the runtime endpoint and sends X-D3200-Token',
      () async {
        final tap = await FakePcmTap.start();
        final env = await _boot(
          tap: tap,
          tailDrain: Duration.zero,
          finalTimeout: const Duration(seconds: 5),
        );
        addTearDown(env.dispose);
        env.server.transcriptionText = (_) => '本地批量';
        await env.service.loadSettings();

        final availability = await env.service.probe();
        expect(availability.available, isTrue);
        env.service.start();
        await waitUntil(
          () => env.service.health.value == AsrServiceHealth.ready,
          reason: 'service ready for live batch take',
        );

        final finalFuture = env.service.events
            .firstWhere((event) => event.isFinal && event.takeToken == 77)
            .timeout(const Duration(seconds: 5));
        env.service.startTake(77, fileId: 12);
        await tap.waitForClients(1);
        await tap.write(pcm16(200));
        await tap.drainAndWaitForReconnect();
        env.service.stopTake(77);
        final finalEvent = await finalFuture;

        expect(finalEvent.text, '本地批量');
        expect(env.server.getPaths, ['/health']);
        expect(env.server.sawStreamRequest, isFalse);
        expect(env.server.openAiTranscriptionRequests, 0);
        expect(env.server.inferenceRequests, 1);
        final upload = env.server.inferenceBatches.single;
        expect(upload.uri.path, '/inference');
        expect(upload.headers['x-d3200-token'], [_testToken]);
        expect(upload.authorization, isNull);
        expect(upload.fields.containsKey('model'), isFalse);
        expect(upload.fields['response_format'], 'json');
        expect(upload.wav, isNotNull);
        expect(upload.wav!.sampleRate, 16000);
        expect(upload.wav!.channels, 1);
        expect(upload.wav!.bitsPerSample, 16);
        expect(
          env.rig!.launches,
          hasLength(1),
          reason: 'live take reuses the already-ready engine',
        );
        expect(env.logs.join('\n'), isNot(contains(_testToken)));
        expect(
          env.service.activeProfile!.options.containsKey(
            AsrLocalEngineOptions.optionLocalEngineToken,
          ),
          isFalse,
        );
      },
    );
  });

  group('lifecycle and regressions', () {
    test('deleting the local profile stops the engine runtime', () async {
      final env = await _boot();
      addTearDown(env.dispose);

      expect((await env.service.probe()).available, isTrue);
      expect(env.engine.health.value.state, TranscriptionEngineState.ready);

      final deleted = await env.service.deleteProfile(_localProfileId);
      expect(deleted.ok, isTrue);
      expect(env.service.activeProfile, isNull);
      expect(env.service.profilesDocument.profiles, isEmpty);
      expect(env.engine.health.value.state, TranscriptionEngineState.stopped);
      expect(env.rig!.processes.single.kills, contains(ProcessSignal.sigterm));
      final raw = await env.profileFile.readAsString();
      expect(raw, isNot(contains(_testToken)));
      expect(raw, isNot(contains('localEngineToken')));

      final requestsBefore = env.server.requests.length;
      final open = await env.service.openLocalTranscription();
      expect(open.isReady, isFalse);
      expect(env.rig!.launches, hasLength(1));
      expect(env.server.requests.length, requestsBefore);
    });

    test('plain inference profiles keep /health-only probe and no local-engine token', () async {
      final server = await FakeAsrServer.start();
      final env = await _boot(
        server: server,
        profile: _plainInferenceProfile(server.baseUrl),
      );
      addTearDown(env.dispose);
      env.server.transcriptionText = (_) => '普通推理';

      final availability = await env.service.probe();
      expect(availability.available, isTrue);
      expect(env.rig!.launches, isEmpty);
      expect(env.fakeModel!.requestedIds, isEmpty);
      expect(env.server.getPaths, ['/health']);
      expect(
        env.server.requestHeaders.single.containsKey('x-d3200-token'),
        isFalse,
      );
      expect(env.server.requestHeaders.single['authorization'], isNull);

      final tested = await env.service.testProfile(
        _plainInferenceProfile(server.baseUrl),
      );
      expect(tested.isSuccess, isTrue);
      final testUpload = env.server.inferenceBatches.last;
      expect(testUpload.headers.containsKey('x-d3200-token'), isFalse);
      expect(testUpload.authorization, isNull);
      expect(testUpload.uri.path, '/inference');

      final open = await env.service.openLocalTranscription();
      expect(open.isReady, isTrue);
      expect(open.client!.supportsWholeFilePcm, isFalse);
      expect(open.client!.secretValues, isEmpty);
      final text = await open.client!.upload(buildWav16k(buildAsrTestPcm16k()));
      expect(text, '普通推理');
      expect(env.server.inferenceBatches, hasLength(2));
      expect(
        env.server.batches.every(
          (upload) => !upload.headers.containsKey('x-d3200-token'),
        ),
        isTrue,
      );
      expect(env.rig!.launches, isEmpty);
      expect(env.fakeModel!.requestedIds, isEmpty);
    });
  });
}
