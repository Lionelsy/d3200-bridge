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
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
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
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/hotword_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/asr_profile_transaction.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';
import '../support/fake_ble_service_base.dart';

const String _testToken = 'local-engine-test-token-0123456789abcdef';
const String _fakeModelDirectory = '/tmp/d3200-fake-model/model';
const String _localProfileId = AsrLocalEngineOptions.profileId;

final _zh = lookupAppLocalizations(const Locale('zh'));

void _ignoreLog(String message) {}

Uint8List _speechPcm({int milliseconds = 1000, int amplitude = 1000}) =>
    pcm16(milliseconds, amplitude: amplitude);

int _peakPcm16(Uint8List pcm) {
  final data = ByteData.sublistView(pcm);
  var peak = 0;
  for (var offset = 0; offset + 1 < pcm.length; offset += 2) {
    final sample = data.getInt16(offset, Endian.little);
    final magnitude = sample < 0 ? -sample : sample;
    if (magnitude > peak) peak = magnitude;
  }
  return peak;
}

class _FakeProcess implements Process {
  _FakeProcess() {
    _stdin.stream.listen(stdinBytes.addAll, onDone: _stdinDone);
  }

  @override
  final int pid = 4343;

  final StreamController<List<int>> _stdout = StreamController<List<int>>();
  final StreamController<List<int>> _stderr = StreamController<List<int>>();
  final StreamController<List<int>> _stdin = StreamController<List<int>>();
  final Completer<int> _exitCode = Completer<int>();
  final List<ProcessSignal> kills = <ProcessSignal>[];
  final List<int> stdinBytes = <int>[];
  bool stdinClosed = false;
  late final IOSink _stdinSink = IOSink(_stdin.sink);
  void _stdinDone() {
    stdinClosed = true;
  }

  String get stdinText => utf8.decode(stdinBytes, allowMalformed: true);

  @override
  Stream<List<int>> get stdout => _stdout.stream;

  @override
  Stream<List<int>> get stderr => _stderr.stream;

  @override
  IOSink get stdin => _stdinSink;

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
    List<int>? ports,
    List<String>? tokens,
    Duration readyTimeout = const Duration(seconds: 3),
    Duration? readyDelay,
    Future<void>? readyGate,
    bool emitReady = true,
    List<bool>? emitReadySequence,
    bool spawnFails = false,
    int maxRestartAttempts = 5,
    Duration retryBase = const Duration(milliseconds: 1),
    Duration inFlightSwitchGrace =
        TranscriptionEngineService.defaultInFlightSwitchGrace,
    Future<void> Function(int launchIndex, List<String> args)? onLaunch,
  }) : platform = _FakePlatform() {
    var tokenIndex = 0;
    engine = TranscriptionEngineService.forTesting(
      launcher: (args) async {
        final launchIndex = launches.length;
        launches.add(List<String>.of(args));
        if (onLaunch != null) await onLaunch(launchIndex, args);
        if (spawnFails) throw StateError('spawn failed');
        if (readyGate != null) await readyGate;
        final delay = readyDelay;
        if (delay != null) await Future<void>.delayed(delay);
        final process = _FakeProcess();
        processes.add(process);
        final readyThisRun = emitReadySequence == null
            ? emitReady
            : (launchIndex < emitReadySequence.length
                  ? emitReadySequence[launchIndex]
                  : emitReadySequence.last);
        if (readyThisRun) {
          final launchPort = ports == null
              ? port
              : ports[launchIndex < ports.length
                    ? launchIndex
                    : ports.length - 1];
          process.emit('pcm2text starting');
          process.emit('pcm2text model-loading');
          process.emit('pcm2text ready {"port":$launchPort}');
        }
        return process;
      },
      platform: platform,
      retryBase: retryBase,
      readyTimeout: readyTimeout,
      stableRun: const Duration(seconds: 30),
      maxRestartAttempts: maxRestartAttempts,
      inFlightSwitchGrace: inFlightSwitchGrace,
      logSink: logs.add,
      tokenFactory: () {
        if (tokens == null) return token;
        final index = tokenIndex < tokens.length
            ? tokenIndex
            : tokens.length - 1;
        tokenIndex++;
        return tokens[index];
      },
    );
  }

  final _FakePlatform platform;
  final List<List<String>> launches = <List<String>>[];
  final List<_FakeProcess> processes = <_FakeProcess>[];
  final List<String> logs = <String>[];
  late final TranscriptionEngineService engine;
}

class _FakeModelStore extends TranscriptionModelStore {
  _FakeModelStore({this.readyDirectoryPath}) {
    if (readyDirectoryPath != null) {
      readyIds.add(TranscriptionModelCatalog.defaultModelId);
    }
  }

  String? readyDirectoryPath;
  final Map<String, String> readyPaths = <String, String>{};
  final Set<String> readyIds = <String>{};
  final List<String> requestedIds = <String>[];
  bool enforceReadyIds = false;
  int refreshCount = 0;

  @override
  Future<void> refresh() async {
    refreshCount++;
  }

  void markReady(String modelId, {String? path}) {
    readyIds.add(modelId);
    if (path != null) {
      readyPaths[modelId] = path;
      readyDirectoryPath = path;
    } else {
      readyDirectoryPath ??= _fakeModelDirectory;
    }
    notifyListeners();
  }

  @override
  TranscriptionModelState stateFor(String modelId) {
    final model = TranscriptionModelCatalog.byId(modelId);
    final ready = readyDirectoryPath != null && readyIds.contains(modelId);
    return TranscriptionModelState(
      modelId: modelId,
      status: ready
          ? TranscriptionModelStatus.ready
          : TranscriptionModelStatus.notDownloaded,
      downloadedBytes: ready ? model?.bytes ?? 0 : 0,
      totalBytes: model?.bytes ?? 0,
    );
  }

  @override
  TranscriptionModelState stateOf(TranscriptionModel model) =>
      stateFor(model.id);

  @override
  bool isReady(String modelId) => stateFor(modelId).isReady;

  @override
  Future<Directory?> readyDirectory(TranscriptionModel model) async {
    requestedIds.add(model.id);
    if (enforceReadyIds && !readyIds.contains(model.id)) return null;
    final path = readyPaths[model.id] ?? readyDirectoryPath;
    return path == null ? null : Directory(path);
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
    String? context,
    int? maxSeconds,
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
  int chunkSeconds = AsrSettings.defaultChunkSeconds,
  Map<String, Object?> extraOptions = const <String, Object?>{},
}) => AsrProfile(
  id: id,
  label: 'Local engine',
  provider: AsrProviderIds.inference,
  mode: AsrMode.batch,
  language: language,
  chunkSeconds: chunkSeconds,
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
  Future<void>? engineReadyGate,
  bool emitEngineReady = true,
  List<bool>? engineEmitReadySequence,
  bool engineSpawnFails = false,
  int engineMaxRestartAttempts = 5,
  Duration localEngineReadyTimeout = AsrService.defaultLocalEngineReadyTimeout,
  Duration tailDrain = Duration.zero,
  Duration finalTimeout = const Duration(seconds: 3),
  String token = _testToken,
  List<int>? enginePorts,
  List<String>? engineTokens,
  AsrRetryPolicy retryPolicy = const AsrRetryPolicy(),
  int maxStreamBufferBytes = AsrService.defaultMaxStreamBufferBytes,
  int localEngineWholeFileMaxBytes =
      AsrService.defaultLocalEngineWholeFileMaxBytes,
  Duration engineRetryBase = const Duration(milliseconds: 1),
  Duration inFlightSwitchGrace =
      TranscriptionEngineService.defaultInFlightSwitchGrace,
  Future<void> Function(int launchIndex, List<String> args)? onEngineLaunch,
  AsrHttpClient? httpClient,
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
      : _FakeModelStore(
          readyDirectoryPath: modelReady ? _fakeModelDirectory : null,
        );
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
      ports: enginePorts,
      tokens: engineTokens,
      readyTimeout: engineReadyTimeout,
      readyDelay: engineReadyDelay,
      readyGate: engineReadyGate,
      emitReady: emitEngineReady,
      emitReadySequence: engineEmitReadySequence,
      spawnFails: engineSpawnFails,
      maxRestartAttempts: engineMaxRestartAttempts,
      retryBase: engineRetryBase,
      inFlightSwitchGrace: inFlightSwitchGrace,
      onLaunch: onEngineLaunch,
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
    retryPolicy: retryPolicy,
    maxStreamBufferBytes: maxStreamBufferBytes,
    logSink: logs.add,
    transcriptionEngineService: engine,
    transcriptionModelStore: modelStore,
    localEngineReadyTimeout: localEngineReadyTimeout,
    localEngineWholeFileMaxBytes: localEngineWholeFileMaxBytes,
    httpClient: httpClient,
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

class _ThrowingSendHttpClient extends AsrHttpClient {
  _ThrowingSendHttpClient();

  int sendCalls = 0;

  @override
  Future<AsrHttpResult> send(
    AsrBatchRequest request, {
    Duration timeout = const Duration(seconds: 15),
    Duration? inactivityTimeout,
    AsrRequestAbort? abort,
  }) async {
    sendCalls++;
    throw StateError('unexpected non-transport failure');
  }
}

class _AbortAwareHttpClient extends AsrHttpClient {
  _AbortAwareHttpClient();

  final List<AsrRequestAbort> aborts = <AsrRequestAbort>[];
  final Completer<void> aborted = Completer<void>();
  int sendCalls = 0;

  @override
  Future<AsrHttpResult> send(
    AsrBatchRequest request, {
    Duration timeout = const Duration(seconds: 15),
    Duration? inactivityTimeout,
    AsrRequestAbort? abort,
  }) async {
    sendCalls++;
    final active = abort ?? AsrRequestAbort();
    aborts.add(active);
    final done = Completer<AsrHttpResult>();
    active.whenAborted.then((_) {
      if (!aborted.isCompleted) aborted.complete();
      if (!done.isCompleted) {
        done.completeError(const AsrRequestCancelledException());
      }
    });
    return done.future;
  }
}

class _PriorityTrackingHttpClient extends AsrHttpClient {
  _PriorityTrackingHttpClient();

  final List<AsrBatchRequest> requests = <AsrBatchRequest>[];
  int activeDrafts = 0;
  int maxActiveDrafts = 0;
  int draftSends = 0;
  int liveSends = 0;

  @override
  Future<AsrHttpResult> send(
    AsrBatchRequest request, {
    Duration timeout = const Duration(seconds: 15),
    Duration? inactivityTimeout,
    AsrRequestAbort? abort,
  }) async {
    requests.add(request);
    final priority = request.headers[AsrPriorityHeader.name];
    if (priority == AsrPriorityHeader.draft) {
      draftSends++;
      activeDrafts++;
      if (activeDrafts > maxActiveDrafts) maxActiveDrafts = activeDrafts;
    } else if (priority == AsrPriorityHeader.live) {
      liveSends++;
    }
    try {
      return await super.send(
        request,
        timeout: timeout,
        inactivityTimeout: inactivityTimeout,
        abort: abort,
      );
    } finally {
      if (priority == AsrPriorityHeader.draft) {
        activeDrafts--;
      }
    }
  }
}

String _argValue(List<String> args, String flag) {
  final index = args.indexOf(flag);
  expect(index, isNonNegative, reason: 'missing $flag in $args');
  expect(index + 1, lessThan(args.length), reason: 'missing value for $flag');
  return args[index + 1];
}

Map<String, Object?> _modelManifest(
  TranscriptionModel model,
) => <String, Object?>{
  'schema': 2,
  'modelId': model.id,
  'catalogVersion': TranscriptionModelCatalog.catalogVersion,
  'repo': model.repo,
  'revision': model.revision,
  'license': model.license,
  'source': 'huggingface',
  'downloadedAt': '2026-12-22T00:00:00Z',
  'fileCount': model.files.length,
  'bytes': model.bytes,
  'files': <Map<String, Object?>>[
    for (final file in model.files)
      <String, Object?>{
        'path': file.path,
        'bytes': file.bytes,
        'sha256': file.sha256,
      },
  ],
  'entry': <String, Object?>{'family': model.family, 'config': 'config.json'},
};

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

    test(
      'exposes context capability, effective context and launch-param identity',
      () {
        final qwen = _localProfile(
          extraOptions: const <String, Object?>{
            AsrLocalEngineOptions.optionContext: '  热词A 术语B  ',
          },
        );
        expect(AsrLocalEngineProfile.supportsContext(qwen), isTrue);
        expect(AsrLocalEngineProfile.contextOf(qwen), '热词A 术语B');
        expect(
          AsrLocalEngineProfile.sameLaunchParams(
            qwen,
            _localProfile(
              extraOptions: const <String, Object?>{
                AsrLocalEngineOptions.optionContext: '热词A 术语B',
              },
            ),
          ),
          isTrue,
        );
        expect(
          AsrLocalEngineProfile.sameLaunchParams(qwen, _localProfile()),
          isTrue,
          reason: 'context is request-scoped and not a launch parameter',
        );
        expect(
          AsrLocalEngineProfile.sameLaunchParams(
            qwen,
            _localProfile(language: 'en'),
          ),
          isFalse,
        );
        expect(
          AsrLocalEngineProfile.sameLaunchParams(
            qwen,
            _localProfile(modelId: 'whisper-large-v3-asr-8bit'),
          ),
          isFalse,
        );

        final whisper = _localProfile(
          modelId: 'whisper-large-v3-asr-8bit',
          extraOptions: const <String, Object?>{
            AsrLocalEngineOptions.optionContext: 'ignored',
          },
        );
        expect(AsrLocalEngineProfile.supportsContext(whisper), isFalse);
        expect(AsrLocalEngineProfile.contextOf(whisper), '');
        expect(
          AsrLocalEngineProfile.sameLaunchParams(
            whisper,
            _localProfile(modelId: 'whisper-large-v3-asr-8bit'),
          ),
          isTrue,
        );
        expect(
          AsrLocalEngineProfile.supportsContext(
            _localProfile(modelId: 'not-a-catalog-model'),
          ),
          isFalse,
        );
      },
    );
  });

  group('probe and cold start', () {
    test('AsrService initialization triggers a model store refresh', () async {
      final env = await _boot();
      addTearDown(env.dispose);

      expect(env.fakeModel!.refreshCount, 1);
    });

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
      expect(_argValue(args, '--model'), _fakeModelDirectory);
      expect(_argValue(args, '--language'), 'auto');
      expect(_argValue(args, '--idle-timeout'), '120');
      expect(args, contains('--token-stdin'));
      expect(args, isNot(contains('--token')));
      expect(args.any((arg) => arg.contains(_testToken)), isFalse);
      await waitUntil(
        () =>
            env.rig!.processes.single.stdinClosed &&
            env.rig!.processes.single.stdinText == '$_testToken\n',
        reason: 'token written to helper stdin and closed',
      );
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
        final modelDir = Directory(p.join(dir.path, 'model'));
        await modelDir.create(recursive: true);
        final first = model.files.first;
        final content = File(
          p.joinAll(<String>[modelDir.path, ...first.path.split('/')]),
        );
        await content.parent.create(recursive: true);
        await content.writeAsBytes(<int>[1, 2, 3, 4], flush: true);
        await File(p.join(dir.path, 'manifest.json'))
            .writeAsString(jsonEncode(_modelManifest(model)));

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

  group('model directory, context and language semantics', () {
    test('profile resolution uses readyDirectory and passes the directory as --model', () async {
      final env = await _boot();
      addTearDown(env.dispose);

      final availability = await env.service.probe();
      expect(availability.available, isTrue);
      expect(env.fakeModel!.requestedIds, [
        TranscriptionModelCatalog.defaultModelId,
      ]);
      final args = env.rig!.launches.single;
      expect(_argValue(args, '--model'), _fakeModelDirectory);
      expect(args, isNot(contains('--threads')));
      expect(args, isNot(contains('--lib-dir')));
      expect(args, isNot(contains('--context')));
      expect(args, isNot(contains('--max-seconds')));
    });

    test('Qwen3 context option stays out of helper argv', () async {
      final env = await _boot(
        profile: _localProfile(
          extraOptions: const <String, Object?>{
            AsrLocalEngineOptions.optionContext: '  项目X 术语表  ',
          },
        ),
      );
      addTearDown(env.dispose);

      expect((await env.service.probe()).available, isTrue);
      final args = env.rig!.launches.single;
      expect(_argValue(args, '--model'), _fakeModelDirectory);
      expect(args, isNot(contains('--context')));
      expect(args, isNot(contains('项目X 术语表')));
      expect(args, isNot(contains('--threads')));
      expect(args, isNot(contains('--lib-dir')));
      expect(args, isNot(contains('--max-seconds')));
    });

    test(
      'context changes reuse the Qwen helper; Whisper ignores context',
      () async {
        final env = await _boot(
          profile: _localProfile(
            extraOptions: const <String, Object?>{
              AsrLocalEngineOptions.optionContext: '旧热词',
            },
          ),
        );
        addTearDown(env.dispose);
        expect((await env.service.probe()).available, isTrue);
        final first = env.rig!.processes.single;
        final firstLaunch = env.rig!.launches.single;
        expect(firstLaunch, isNot(contains('--context')));
        expect(firstLaunch, isNot(contains('旧热词')));

        final same = await env.service.saveProfile(
          profile: _localProfile(
            extraOptions: const <String, Object?>{
              AsrLocalEngineOptions.optionContext: ' 旧热词 ',
            },
          ),
        );
        expect(same.ok, isTrue);
        expect(env.engine.health.value.state, TranscriptionEngineState.ready);
        expect(first.kills, isEmpty);

        final changed = await env.service.saveProfile(
          profile: _localProfile(
            extraOptions: const <String, Object?>{
              AsrLocalEngineOptions.optionContext: '新热词',
            },
          ),
        );
        expect(changed.ok, isTrue);
        expect(env.engine.health.value.state, TranscriptionEngineState.ready);
        expect(first.kills, isEmpty);
        expect(env.rig!.launches, hasLength(1));
        expect(env.rig!.processes.single, isA<_FakeProcess>());
        expect(identical(env.rig!.processes.single, first), isTrue);

        final whisper = TranscriptionModelCatalog.byId(
          'whisper-large-v3-asr-8bit',
        )!;
        final whisperEnv = await _boot(
          profile: _localProfile(
            modelId: whisper.id,
            language: 'zh',
            extraOptions: const <String, Object?>{
              AsrLocalEngineOptions.optionContext: 'ignored',
            },
          ),
        );
        addTearDown(whisperEnv.dispose);
        whisperEnv.fakeModel!.markReady(whisper.id);
        expect((await whisperEnv.service.probe()).available, isTrue);
        final whisperArgs = whisperEnv.rig!.launches.single;
        expect(_argValue(whisperArgs, '--model'), _fakeModelDirectory);
        expect(_argValue(whisperArgs, '--language'), 'zh');
        expect(whisperArgs, isNot(contains('--context')));
        final whisperSame = await whisperEnv.service.saveProfile(
          profile: _localProfile(
            modelId: whisper.id,
            language: 'zh',
            extraOptions: const <String, Object?>{
              AsrLocalEngineOptions.optionContext: 'different ignored',
            },
          ),
        );
        expect(whisperSame.ok, isTrue);
        expect(
          whisperEnv.engine.health.value.state,
          TranscriptionEngineState.ready,
        );
        expect(whisperEnv.rig!.launches, hasLength(1));
        expect(whisperEnv.rig!.processes.single.kills, isEmpty);
      },
    );

    test(
      'invalid language token fails closed before spawning',
      () async {
        final whisper = TranscriptionModelCatalog.byId(
          'whisper-large-v3-asr-8bit',
        )!;
        final env = await _boot(
          profile: _localProfile(modelId: whisper.id, language: 'zh;rm'),
        );
        addTearDown(env.dispose);
        env.fakeModel!.markReady(whisper.id);

        final availability = await env.service.probe();
        expect(availability.available, isFalse);
        expect(availability.reason, _zh.settingsAsrErrorLocalEngineStartFailed);
        expect(env.rig!.launches, isEmpty);
        expect(env.server.requests, isEmpty);
        expect(env.logs.join('\n'), isNot(contains(_testToken)));
      },
    );

    test('HTTP 400 language rejection is a terminal invalid-request result and keeps the helper ready', () async {
      final whisper = TranscriptionModelCatalog.byId(
        'whisper-large-v3-asr-8bit',
      )!;
      final profile = _localProfile(modelId: whisper.id, language: 'zh');
      final env = await _boot(profile: profile);
      addTearDown(env.dispose);
      env.fakeModel!.markReady(whisper.id);
      env.server.transcriptionStatus = 400;
      await env.service.loadSettings();

      final result = await env.service.testProfile(profile);
      expect(result.kind, AsrTranscriptionTestKind.httpFailure);
      expect(result.statusCode, 400);
      expect(result.message, _zh.asrTestHttp400);
      expect(env.server.inferenceRequests, 1);
      expect(env.rig!.launches, hasLength(1));
      final args = env.rig!.launches.single;
      expect(_argValue(args, '--language'), 'zh');
      expect(_argValue(args, '--model'), _fakeModelDirectory);
      expect(args, isNot(contains('--context')));
      expect(env.engine.health.value.state, TranscriptionEngineState.ready);
      expect(env.rig!.processes.single.kills, isEmpty);
      expect(env.logs.join('\n'), isNot(contains(_testToken)));
      final upload = env.server.inferenceBatches.single;
      expect(upload.headers['x-d3200-token'], [_testToken]);
    });

    test('HTTP 400 language rejection during a live take is terminal without retry or crash', () async {
      final tap = await FakePcmTap.start();
      final whisper = TranscriptionModelCatalog.byId(
        'whisper-large-v3-asr-8bit',
      )!;
      final profile = _localProfile(modelId: whisper.id, language: 'zh');
      final env = await _boot(
        profile: profile,
        tap: tap,
        tailDrain: Duration.zero,
        finalTimeout: const Duration(seconds: 5),
        retryPolicy: const AsrRetryPolicy(maxAttempts: 3),
      );
      addTearDown(env.dispose);
      env.fakeModel!.markReady(whisper.id);
      env.server.transcriptionStatus = 400;
      await env.service.loadSettings();
      env.service.startLocalEngineOnDemand();
      final events = <AsrEvent>[];
      final sub = env.service.events.listen(events.add);
      addTearDown(sub.cancel);
      final errorFuture = env.service.events
          .firstWhere(
            (event) =>
                event.takeToken == 311 &&
                event.isError &&
                event.code == AsrErrorKeys.invalidRequest,
          )
          .timeout(const Duration(seconds: 5));

      env.service.startTake(311, fileId: 311);
      await tap.waitForClients(1);
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'take session ready',
      );
      await tap.write(_speechPcm());
      await tap.drainAndWaitForReconnect();
      env.service.stopTake(311);

      final error = await errorFuture;
      expect(error.code, AsrErrorKeys.invalidRequest);
      await waitUntil(
        () => !env.engine.keepReadyDuringRecording,
        reason: 'take finished and released keep-ready',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        events.where((event) => event.takeToken == 311 && event.isFinal),
        isEmpty,
        reason: 'a rejected local take must never emit a normal final',
      );
      expect(
        env.server.inferenceRequests,
        1,
        reason: 'invalidRequest is terminal and must not be retried',
      );
      expect(env.server.sawStreamRequest, isFalse);
      expect(env.rig!.launches, hasLength(1));
      expect(env.engine.health.value.state, TranscriptionEngineState.ready);
      expect(env.rig!.processes.single.kills, isEmpty);
      expect(env.service.health.value, AsrServiceHealth.failed);
      expect(
        env.service.healthDetail.value,
        contains(_zh.settingsAsrErrorInvalidRequest),
      );
      expect(env.logs.join('\n'), isNot(contains(_testToken)));
      final args = env.rig!.launches.single;
      expect(_argValue(args, '--language'), 'zh');
      expect(_argValue(args, '--model'), _fakeModelDirectory);
    });

    test('switching to another ready catalog model stops the old helper and restarts with the new directory', () async {
      final env = await _boot();
      addTearDown(env.dispose);
      expect((await env.service.probe()).available, isTrue);
      final other = TranscriptionModelCatalog.byId(
        'whisper-large-v3-asr-8bit',
      )!;
      env.fakeModel!.markReady(
        other.id,
        path: '/tmp/d3200-fake-model/whisper-model',
      );
      final saved = await env.service.saveProfile(
        profile: _localProfile(modelId: other.id, language: 'zh'),
      );
      expect(saved.ok, isTrue);
      expect(env.engine.health.value.state, TranscriptionEngineState.stopped);
      expect(env.rig!.processes.single.kills, contains(ProcessSignal.sigterm));
      expect(env.rig!.launches, hasLength(1));

      final availability = await env.service.probe();
      expect(availability.available, isTrue);
      expect(env.rig!.launches, hasLength(2));
      final nextArgs = env.rig!.launches[1];
      expect(
        _argValue(nextArgs, '--model'),
        '/tmp/d3200-fake-model/whisper-model',
      );
      expect(_argValue(nextArgs, '--language'), 'zh');
      expect(nextArgs, isNot(contains('--threads')));
      expect(nextArgs, isNot(contains('--lib-dir')));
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
    test('local profile legacy settings keep baseUrl empty and never fall back to :8080', () async {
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
    });

    test('startLocalEngineOnDemand arms idle and the first live take starts the engine', () async {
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
      await tap.write(_speechPcm());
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
    });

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
          profile: _localProfile(
            extraOptions: const <String, Object?>{
              AsrLocalEngineOptions.optionContext: '  本地热词 术语表  ',
            },
          ),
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
        await tap.write(_speechPcm());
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
        expect(upload.fields['context'], '本地热词 术语表');
        expect(upload.wav, isNotNull);
        expect(upload.wav!.sampleRate, 16000);
        expect(upload.wav!.channels, 1);
        expect(upload.wav!.bitsPerSample, 16);
        expect(
          env.rig!.launches,
          hasLength(2),
          reason: 'live take switches an idle-mode helper to keep-ready idle=0',
        );
        expect(_argValue(env.rig!.launches[0], '--idle-timeout'), '120');
        expect(_argValue(env.rig!.launches[1], '--idle-timeout'), '0');
        expect(env.rig!.launches[0], isNot(contains('--context')));
        expect(env.rig!.launches[1], isNot(contains('--context')));
        expect(env.rig!.launches[1], isNot(contains('本地热词')));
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

  group('local engine recovery regressions', () {
    test('idle-exit mid-take re-resolves a fresh port and token and retries the chunk', () async {
      final tap = await FakePcmTap.start();
      final oldServer = await FakeAsrServer.start();
      addTearDown(oldServer.close);
      final newServer = await FakeAsrServer.start();
      const token1 = 'local-engine-token-one-0123456789abcdef';
      const token2 = 'local-engine-token-two-0123456789abcdef';
      final env = await _boot(
        tap: tap,
        server: newServer,
        tailDrain: Duration.zero,
        finalTimeout: const Duration(seconds: 5),
        enginePorts: <int>[oldServer.port, newServer.port],
        engineTokens: const <String>[token1, token2],
        retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
      );
      addTearDown(env.dispose);
      oldServer.transcriptionDropConnection = (_) => true;
      newServer.transcriptionText = (_) => '新端点继续';
      await env.service.loadSettings();
      env.service.startLocalEngineOnDemand();
      final events = <AsrEvent>[];
      final sub = env.service.events.listen(events.add);
      addTearDown(sub.cancel);
      final finalFuture = env.service.events
          .firstWhere((event) => event.isFinal && event.takeToken == 301)
          .timeout(const Duration(seconds: 5));

      env.service.startTake(301, fileId: 1);
      await tap.waitForClients(1);
      await waitUntil(
        () =>
            env.rig!.launches.length == 1 &&
            env.engine.health.value.state == TranscriptionEngineState.ready,
        reason: 'initial helper ready',
      );
      expect(env.engine.keepReadyDuringRecording, isTrue);
      expect(_argValue(env.rig!.launches.single, '--idle-timeout'), '0');
      await tap.write(_speechPcm());
      await tap.drainAndWaitForReconnect();

      final first = env.rig!.processes.single;
      first.emit('pcm2text idle-exit');
      first.finish(0);
      await waitUntil(
        () => env.engine.health.value.state == TranscriptionEngineState.stopped,
        reason: 'helper idle-exited before the tail chunk',
      );

      env.service.stopTake(301);
      final finalEvent = await finalFuture;

      expect(finalEvent.text, '新端点继续');
      expect(env.rig!.launches, hasLength(2));
      expect(oldServer.inferenceRequests, 1);
      expect(newServer.inferenceRequests, 1);
      expect(
        newServer.inferenceBatches.single.headers['x-d3200-token'],
        <String>[token2],
      );
      await waitUntil(
        () =>
            env.rig!.processes.length == 2 &&
            env.rig!.processes[1].stdinClosed &&
            env.rig!.processes[1].stdinText == '$token2\n',
        reason: 'new helper received the fresh token on stdin',
      );
      expect(
        _argValue(env.rig!.launches[1], '--idle-timeout'),
        '0',
        reason: 'keep-ready stays armed for the active take',
      );
      await waitUntil(
        () => !env.engine.keepReadyDuringRecording,
        reason: 'keep-ready released after take end',
      );

      await env.engine.releaseNow();
      expect(env.engine.health.value.state, TranscriptionEngineState.stopped);
      final availability = await env.service.probe();
      expect(availability.available, isTrue);
      expect(env.rig!.launches, hasLength(3));
      expect(
        _argValue(env.rig!.launches[2], '--idle-timeout'),
        '120',
        reason: 'after the take, new spawns use the configured idle timeout',
      );
      expect(
        events.where((event) => event.takeToken == 301 && event.isError),
        isEmpty,
      );
    });

    test('crash and backoff restart switches the live take to the new port and token', () async {
      final tap = await FakePcmTap.start();
      final oldServer = await FakeAsrServer.start();
      addTearDown(oldServer.close);
      final newServer = await FakeAsrServer.start();
      const token1 = 'local-engine-token-one-0123456789abcdef';
      const token2 = 'local-engine-token-two-0123456789abcdef';
      final env = await _boot(
        tap: tap,
        server: newServer,
        tailDrain: Duration.zero,
        finalTimeout: const Duration(seconds: 5),
        enginePorts: <int>[oldServer.port, newServer.port],
        engineTokens: const <String>[token1, token2],
        engineRetryBase: const Duration(milliseconds: 2),
        retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
      );
      addTearDown(env.dispose);
      oldServer.transcriptionDropConnection = (_) => true;
      newServer.transcriptionText = (_) => '重启后继续';
      await env.service.loadSettings();
      env.service.startLocalEngineOnDemand();
      final finalFuture = env.service.events
          .firstWhere((event) => event.isFinal && event.takeToken == 302)
          .timeout(const Duration(seconds: 5));

      env.service.startTake(302, fileId: 2);
      await tap.waitForClients(1);
      await waitUntil(
        () =>
            env.rig!.launches.length == 1 &&
            env.engine.health.value.state == TranscriptionEngineState.ready,
        reason: 'initial helper ready',
      );
      await tap.write(_speechPcm());
      await tap.drainAndWaitForReconnect();

      env.rig!.processes.single.finish(1);
      await waitUntil(
        () =>
            env.rig!.launches.length == 2 &&
            env.rig!.processes.length == 2 &&
            env.engine.health.value.state == TranscriptionEngineState.ready,
        reason: 'backoff restart reached ready on the new port',
      );
      expect(
        _argValue(env.rig!.launches[1], '--idle-timeout'),
        '0',
        reason: 'keep-ready applies to the restarted helper too',
      );

      env.service.stopTake(302);
      final finalEvent = await finalFuture;

      expect(finalEvent.text, '重启后继续');
      expect(oldServer.inferenceRequests, 1);
      expect(newServer.inferenceRequests, 1);
      expect(
        newServer.inferenceBatches.single.headers['x-d3200-token'],
        <String>[token2],
      );
      await waitUntil(
        () =>
            env.rig!.processes[1].stdinClosed &&
            env.rig!.processes[1].stdinText == '$token2\n',
        reason: 'restarted helper received the fresh token on stdin',
      );
      await waitUntil(() => !env.engine.keepReadyDuringRecording);
    });

    test('a final chunk failure reports transcription incomplete instead of emitting a normal final', () async {
      final tap = await FakePcmTap.start();
      final env = await _boot(
        tap: tap,
        tailDrain: Duration.zero,
        finalTimeout: const Duration(seconds: 5),
        retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
      );
      addTearDown(env.dispose);
      env.server.transcriptionStatus = 500;
      await env.service.loadSettings();
      env.service.startLocalEngineOnDemand();
      final events = <AsrEvent>[];
      final sub = env.service.events.listen(events.add);
      addTearDown(sub.cancel);
      final incompleteFuture = env.service.events
          .firstWhere(
            (event) =>
                event.takeToken == 303 &&
                event.isError &&
                event.code == AsrErrorKeys.localTranscriptionIncomplete,
          )
          .timeout(const Duration(seconds: 5));

      env.service.startTake(303, fileId: 3);
      await tap.waitForClients(1);
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'take session ready',
      );
      await tap.write(_speechPcm());
      await tap.drainAndWaitForReconnect();
      env.service.stopTake(303);

      final incomplete = await incompleteFuture;
      expect(incomplete.code, AsrErrorKeys.localTranscriptionIncomplete);
      await waitUntil(
        () => !env.engine.keepReadyDuringRecording,
        reason: 'take finished and released keep-ready',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        events.where((event) => event.takeToken == 303 && event.isFinal),
        isEmpty,
        reason: 'an incomplete local take must never emit a normal final',
      );
      expect(
        events
            .where(
              (event) =>
                  event.takeToken == 303 &&
                  event.code == AsrErrorKeys.localTranscriptionIncomplete,
            )
            .length,
        1,
      );
      expect(env.service.health.value, AsrServiceHealth.failed);
      expect(
        env.service.healthDetail.value,
        contains(_zh.settingsAsrErrorLocalTranscriptionIncomplete),
      );
      expect(env.rig!.launches, hasLength(1));
      expect(env.server.inferenceRequests, 2);
    });

    test('missing model failure recovers when the model becomes ready and the next take transcribes', () async {
      final tap = await FakePcmTap.start();
      final env = await _boot(
        tap: tap,
        modelReady: false,
        tailDrain: Duration.zero,
        finalTimeout: const Duration(seconds: 5),
      );
      addTearDown(env.dispose);
      await env.service.loadSettings();
      env.service.startLocalEngineOnDemand();
      final firstError = env.service.events
          .firstWhere((event) => event.takeToken == 401 && event.isError)
          .timeout(const Duration(seconds: 5));

      env.service.startTake(401, fileId: 1);
      final error = await firstError;
      expect(error.code, AsrErrorKeys.localModelMissing);
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.failed,
        reason: 'missing-model take failed',
      );
      await waitUntil(
        () => tap.clientCount == 0,
        reason: 'aborted session closed its PcmTap client',
      );
      expect(env.rig!.launches, isEmpty);
      expect(env.server.requests, isEmpty);

      env.fakeModel!.markReady(TranscriptionModelCatalog.defaultModelId);
      expect(env.service.health.value, AsrServiceHealth.stopped);

      env.server.transcriptionText = (_) => '模型就绪后转写';
      final finalFuture = env.service.events
          .firstWhere((event) => event.isFinal && event.takeToken == 402)
          .timeout(const Duration(seconds: 5));
      env.service.startTake(402, fileId: 2);
      await tap.waitForClients(1);
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'second take session ready',
      );
      await tap.write(_speechPcm());
      await tap.drainAndWaitForReconnect();
      env.service.stopTake(402);
      final finalEvent = await finalFuture;

      expect(finalEvent.text, '模型就绪后转写');
      expect(env.rig!.launches, hasLength(1));
      expect(env.server.inferenceRequests, 1);
      expect(
        env.server.inferenceBatches.single.headers['x-d3200-token'],
        <String>[_testToken],
      );
      await waitUntil(() => !env.engine.keepReadyDuringRecording);
    });

    test(
      'releaseNow resets a failed local-engine health back to stopped',
      () async {
        final env = await _boot();
        addTearDown(env.dispose);
        env.server.healthStatus = 500;
        final availability = await env.service.probe();
        expect(availability.available, isFalse);
        expect(env.service.health.value, AsrServiceHealth.failed);
        expect(env.engine.health.value.state, TranscriptionEngineState.ready);

        await env.engine.releaseNow();
        expect(env.engine.health.value.state, TranscriptionEngineState.stopped);
        expect(env.service.health.value, AsrServiceHealth.stopped);
      },
    );

    test(
      'idle-exit resets an unavailable local-engine health back to stopped',
      () async {
        final env = await _boot();
        addTearDown(env.dispose);
        env.server.healthStatus = 401;
        final availability = await env.service.probe();
        expect(availability.available, isFalse);
        expect(env.service.health.value, AsrServiceHealth.unavailable);
        expect(env.engine.health.value.state, TranscriptionEngineState.ready);

        final process = env.rig!.processes.single;
        process.emit('pcm2text idle-exit');
        process.finish(0);
        await waitUntil(
          () => env.service.health.value == AsrServiceHealth.stopped,
          reason: 'idle-exit reset local-engine health',
        );
      },
    );
  });

  group('local engine buffering and upload regressions', () {
    test('cold-start prelude keeps more than 1 MiB of 16 kHz audio while the engine starts', () async {
      expect(AsrService.localEnginePreludeBufferBytes, 2 * 1024 * 1024);
      final tap = await FakePcmTap.start();
      final gate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final env = await _boot(
        tap: tap,
        engineReadyGate: gate.future,
        tailDrain: Duration.zero,
        finalTimeout: const Duration(seconds: 10),
        maxStreamBufferBytes: 1024,
        retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
      );
      addTearDown(env.dispose);
      env.server.transcriptionText = (_) => '冷启动完整';
      await env.service.loadSettings();
      env.service.startLocalEngineOnDemand();
      final finalFuture = env.service.events
          .firstWhere((event) => event.isFinal && event.takeToken == 501)
          .timeout(const Duration(seconds: 15));

      env.service.startTake(501, fileId: 1);
      await tap.waitForClients(1);
      await tap.write(_speechPcm(milliseconds: 45000));
      await tap.drainAndWaitForReconnect();
      expect(env.service.health.value, isNot(AsrServiceHealth.ready));
      gate.complete();
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'engine ready after buffered prelude',
      );
      env.service.stopTake(501);
      final finalEvent = await finalFuture;

      expect(finalEvent.text, contains('冷启动完整'));
      final uploads = env.server.inferenceBatches;
      expect(uploads.length, greaterThan(1));
      var uploadedAudioBytes = 0;
      for (final upload in uploads) {
        expect(upload.wav, isNotNull);
        expect(upload.headers['x-d3200-priority'], <String>['live']);
        uploadedAudioBytes += upload.wav!.dataLength;
      }
      expect(
        uploadedAudioBytes,
        greaterThan(1350 * 1024),
        reason: '2 MiB prelude must retain >1 MiB of 16 kHz pre-roll audio',
      );
      expect(env.logs.join('\n'), isNot(contains('流式缓冲超过')));
    });

    test(
      'probe success flushes a take queued while probe was starting',
      () async {
        final tap = await FakePcmTap.start();
        final env = await _boot(
          tap: tap,
          engineReadyDelay: const Duration(milliseconds: 150),
          tailDrain: Duration.zero,
          finalTimeout: const Duration(seconds: 5),
        );
        addTearDown(env.dispose);
        env.server.transcriptionText = (_) => '探测后补发';
        await env.service.loadSettings();
        env.service.startLocalEngineOnDemand();
        final probeFuture = env.service.probe();
        await waitUntil(
          () => env.service.health.value == AsrServiceHealth.starting,
          reason: 'probe entered starting',
        );
        final finalFuture = env.service.events
            .firstWhere((event) => event.isFinal && event.takeToken == 601)
            .timeout(const Duration(seconds: 5));

        env.service.startTake(601, fileId: 1);
        expect(env.service.health.value, AsrServiceHealth.starting);
        final availability = await probeFuture;
        expect(availability.available, isTrue);
        await tap.waitForClients(1);
        await waitUntil(
          () => env.service.health.value == AsrServiceHealth.ready,
          reason: 'queued take started after probe success',
        );
        await tap.write(_speechPcm());
        await tap.drainAndWaitForReconnect();
        env.service.stopTake(601);
        final finalEvent = await finalFuture;

        expect(finalEvent.text, '探测后补发');
        expect(env.server.inferenceRequests, 1);
      },
    );

    test(
      'start success flushes a take queued while the service was starting',
      () async {
        final tap = await FakePcmTap.start();
        final env = await _boot(
          tap: tap,
          engineReadyDelay: const Duration(milliseconds: 120),
          tailDrain: Duration.zero,
          finalTimeout: const Duration(seconds: 5),
        );
        addTearDown(env.dispose);
        env.server.transcriptionText = (_) => '启动后补发';
        await env.service.loadSettings();
        final finalFuture = env.service.events
            .firstWhere((event) => event.isFinal && event.takeToken == 602)
            .timeout(const Duration(seconds: 5));

        env.service.start();
        expect(env.service.health.value, AsrServiceHealth.starting);
        env.service.startTake(602, fileId: 2);
        await tap.waitForClients(1);
        await waitUntil(
          () => env.service.health.value == AsrServiceHealth.ready,
          reason: 'queued take started after start success',
        );
        await tap.write(_speechPcm());
        await tap.drainAndWaitForReconnect();
        env.service.stopTake(602);
        final finalEvent = await finalFuture;

        expect(finalEvent.text, '启动后补发');
        expect(env.server.inferenceRequests, 1);
      },
    );

    test(
      'local file transcription uploads a 35 s file as one whole-file request',
      () async {
        final env = await _boot(
          retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
        );
        addTearDown(env.dispose);
        env.server.transcriptionText = (_) => '整段上传';
        await env.service.loadSettings();
        final open = await env.service.openLocalTranscription();
        expect(open.isReady, isTrue);
        final pcm = pcm16(35000, sampleRate: 16000);
        final notices = <String>[];
        final progress = <double>[];
        final text = await open.client!.transcribePcm16k(
          pcm,
          AsrLocalPcmCallbacks(
            onProgress: progress.add,
            isCancelled: () => false,
            verifyUnchanged: () async {},
            onNotice: notices.add,
          ),
        );

        expect(text, '整段上传');
        expect(notices, isEmpty);
        expect(progress.first, 0);
        expect(progress.last, 1);
        expect(env.server.inferenceRequests, 1);
        final upload = env.server.inferenceBatches.single;
        expect(upload.wav, isNotNull);
        expect(upload.headers['x-d3200-priority'], <String>['offline']);
        expect(upload.wav!.dataLength, pcm.length);
        expect(
          upload.wav!.duration,
          greaterThanOrEqualTo(const Duration(seconds: 34)),
        );
      },
    );

    test(
      'long local file chunk failure is marked and later chunks still upload',
      () async {
        final env = await _boot(
          profile: _localProfile(chunkSeconds: 30),
          localEngineWholeFileMaxBytes: 1000,
          retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
        );
        addTearDown(env.dispose);
        env.server.transcriptionStatusFor = (upload) =>
            upload.index == 1 ? 500 : 200;
        var served = 0;
        env.server.transcriptionText = (_) => '段${served++}';
        await env.service.loadSettings();
        final open = await env.service.openLocalTranscription();
        expect(open.isReady, isTrue);
        final pcm = pcm16(65000, sampleRate: 16000);
        final notices = <String>[];
        final progress = <double>[];
        final marker = _zh.settingsAsrLocalPartialFailedSegment;
        final text = await open.client!.transcribePcm16k(
          pcm,
          AsrLocalPcmCallbacks(
            onProgress: progress.add,
            isCancelled: () => false,
            verifyUnchanged: () async {},
            onNotice: notices.add,
          ),
        );

        expect(text, contains('段0'));
        expect(text, contains(marker));
        expect(text, contains('段1'));
        expect(notices, <String>['settingsAsrLocalPartialNotice']);
        expect(progress.first, 0);
        expect(progress.last, 1);
        expect(env.server.inferenceRequests, 3);
        expect(
          env.server.inferenceBatches[0].wav!.duration >=
              const Duration(seconds: 29),
          isTrue,
        );
        expect(
          env.server.inferenceBatches[1].wav!.duration >=
              const Duration(seconds: 29),
          isTrue,
        );
      },
    );

    test(
      'local file transcription asks for timestamps and returns parsed segments with hotword context',
      () async {
        await HotwordStore.save([
          const HotwordEntry(id: 'h1', term: 'Anker'),
          const HotwordEntry(id: 'h2', term: 'soundcore'),
          const HotwordEntry(id: 'h3', term: 'disabled', enabled: false),
        ]);
        addTearDown(() async {
          await HotwordStore.save(const <HotwordEntry>[]);
          await HotwordStore.debugDrainPendingWrites();
          HotwordStore.debugResetForTesting();
        });
        final env = await _boot(
          profile: _localProfile(
            extraOptions: const <String, Object?>{
              AsrLocalEngineOptions.optionContext: 'manual context',
            },
          ),
          retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
        );
        addTearDown(env.dispose);
        env.server.transcriptionJson = (_) => <String, Object?>{
          'text': '第一句 第二句',
          'segments': <Object?>[
            <String, Object?>{
              'start_ms': 500,
              'end_ms': 1500,
              'text': '第一句',
            },
            <String, Object?>{
              'start_ms': 3000,
              'end_ms': 4200,
              'text': '第二句',
            },
          ],
        };
        await env.service.loadSettings();
        final open = await env.service.openLocalTranscription();
        expect(open.isReady, isTrue);
        final pcm = pcm16(35000, sampleRate: 16000);
        List<TranscriptSegment>? segments;
        final text = await open.client!.transcribePcm16k(
          pcm,
          AsrLocalPcmCallbacks(
            onProgress: (_) {},
            isCancelled: () => false,
            verifyUnchanged: () async {},
            onNotice: (_) {},
            onSegments: (value) => segments = value,
          ),
        );

        expect(text, '第一句 第二句');
        expect(env.server.inferenceBatches, hasLength(1));
        final upload = env.server.inferenceBatches.single;
        expect(upload.fields['timestamps'], '1');
        expect(upload.fields['context'], 'Anker soundcore manual context');
        expect(segments, [
          TranscriptSegment(startMs: 500, endMs: 1500, text: '第一句'),
          TranscriptSegment(startMs: 3000, endMs: 4200, text: '第二句'),
        ]);
      },
    );

    test(
      'chunked local transcription shifts segment offsets per chunk',
      () async {
        final env = await _boot(
          profile: _localProfile(chunkSeconds: 30),
          localEngineWholeFileMaxBytes: 1000,
          retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
        );
        addTearDown(env.dispose);
        env.server.transcriptionJson = (upload) => <String, Object?>{
          'text': '段${upload.index}',
          'segments': <Object?>[
            <String, Object?>{
              'start_ms': 100,
              'end_ms': 500,
              'text': '段${upload.index}',
            },
            <String, Object?>{
              'start_ms': 10000,
              'end_ms': 12000,
              'text': '尾${upload.index}',
            },
          ],
        };
        await env.service.loadSettings();
        final open = await env.service.openLocalTranscription();
        expect(open.isReady, isTrue);
        final pcm = pcm16(65000, sampleRate: 16000);
        List<TranscriptSegment>? segments;
        final text = await open.client!.transcribePcm16k(
          pcm,
          AsrLocalPcmCallbacks(
            onProgress: (_) {},
            isCancelled: () => false,
            verifyUnchanged: () async {},
            onNotice: (_) {},
            onSegments: (value) => segments = value,
          ),
        );

        expect(text, '段0段1段2');
        expect(env.server.inferenceBatches, hasLength(3));
        for (final upload in env.server.inferenceBatches) {
          expect(upload.fields['timestamps'], '1');
        }
        expect(segments!.map((segment) => segment.startMs), [
          100,
          10000,
          30100,
          40000,
          60100,
          70000,
        ]);
        expect(segments!.map((segment) => segment.endMs), [
          500,
          12000,
          30500,
          42000,
          60500,
          72000,
        ]);
      },
    );

    test(
      'live local take emits timestamped segments and draft text events',
      () async {
        final tap = await FakePcmTap.start();
        final env = await _boot(
          tap: tap,
          tailDrain: Duration.zero,
          finalTimeout: const Duration(seconds: 5),
          retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
        );
        addTearDown(env.dispose);
        env.server.transcriptionText = (upload) {
          final priority = upload.headers['x-d3200-priority']?.first;
          return priority == 'draft' ? '草稿' : '第一段';
        };
        await env.service.loadSettings();
        env.service.startLocalEngineOnDemand();
        final events = <AsrEvent>[];
        final sub = env.service.events.listen(events.add);
        addTearDown(sub.cancel);
        final finalFuture = env.service.events
            .firstWhere(
              (event) => event.isFinal && event.takeToken == 713,
            )
            .timeout(const Duration(seconds: 6));

        env.service.startTake(713, fileId: 71);
        await tap.waitForClients(1);
        await waitUntil(
          () => env.service.health.value == AsrServiceHealth.ready,
          reason: 'local live take ready',
        );
        await tap.write(pcm16(4500, amplitude: 12000));
        await waitUntil(
          () => env.server.inferenceBatches.isNotEmpty,
          timeout: const Duration(seconds: 5),
          reason: 'draft upload arrives',
        );
        await waitUntil(
          () => events.any(
            (event) =>
                event.takeToken == 713 &&
                event.isPartial &&
                event.draftText == '草稿',
          ),
          timeout: const Duration(seconds: 5),
          reason: 'draft partial event carries draftText',
        );
        await tap.write(pcm16(760, amplitude: 0));
        await waitUntil(
          () => env.server.inferenceBatches.length >= 2,
          timeout: const Duration(seconds: 5),
          reason: 'committed live upload arrives after pause',
        );
        env.service.stopTake(713);
        final finalEvent = await finalFuture;

        expect(finalEvent.text, '第一段');
        expect(finalEvent.segments, hasLength(1));
        final segment = finalEvent.segments!.single;
        expect(segment.text, '第一段');
        expect(segment.startMs, 0);
        expect(segment.endMs, 4680);
        final partialWithSegments = events.where(
          (event) =>
              event.takeToken == 713 &&
              event.isPartial &&
              (event.segments?.isNotEmpty ?? false),
        );
        expect(partialWithSegments, isNotEmpty);
        expect(partialWithSegments.first.segments!.single.text, '第一段');
      },
    );

    test('whole-file local transcription failure throws AsrLocalProfileException instead of returning failure marker', () async {
      final env = await _boot(
        retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
      );
      addTearDown(env.dispose);
      env.server.transcriptionStatus = 500;
      await env.service.loadSettings();
      final open = await env.service.openLocalTranscription();
      expect(open.isReady, isTrue);
      final notices = <String>[];
      final progress = <double>[];
      await expectLater(
        () => open.client!.transcribePcm16k(
          pcm16(5000, sampleRate: 16000),
          AsrLocalPcmCallbacks(
            onProgress: progress.add,
            isCancelled: () => false,
            verifyUnchanged: () async {},
            onNotice: notices.add,
          ),
        ),
        throwsA(isA<AsrLocalProfileException>()),
      );

      expect(notices, isEmpty);
      expect(env.server.inferenceRequests, 1);
    });
  });

  group('local engine round-2 regressions', () {
    test('failed health from an incomplete take admits the next take without a reset hook', () async {
      final tap = await FakePcmTap.start();
      final env = await _boot(
        tap: tap,
        tailDrain: Duration.zero,
        finalTimeout: const Duration(seconds: 5),
        retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
      );
      addTearDown(env.dispose);
      env.server.transcriptionStatus = 500;
      await env.service.loadSettings();
      env.service.startLocalEngineOnDemand();
      final events = <AsrEvent>[];
      final sub = env.service.events.listen(events.add);
      addTearDown(sub.cancel);

      env.service.startTake(701, fileId: 1);
      await tap.waitForClients(1);
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'first take ready',
      );
      await tap.write(_speechPcm());
      await tap.drainAndWaitForReconnect();
      env.service.stopTake(701);
      await waitUntil(
        () => events.any(
          (event) =>
              event.takeToken == 701 &&
              event.isError &&
              event.code == AsrErrorKeys.localTranscriptionIncomplete,
        ),
        reason: 'incomplete take surfaced',
      );
      await waitUntil(
        () => !env.engine.keepReadyDuringRecording,
        reason: 'keep-ready released after incomplete take',
      );
      await waitUntil(
        () => tap.clientCount == 0,
        reason: 'first take closed its PcmTap client',
      );
      expect(env.service.health.value, AsrServiceHealth.failed);
      // The helper and model stayed ready and no reset hook fired; the
      // failed state itself must admit the next take (E-P1-2).
      expect(env.engine.health.value.state, TranscriptionEngineState.ready);
      expect(env.fakeModel!.readyDirectoryPath, isNotNull);

      env.server.transcriptionStatus = 200;
      env.server.transcriptionText = (_) => '失败后继续';
      final secondFinal = env.service.events
          .firstWhere((event) => event.isFinal && event.takeToken == 702)
          .timeout(const Duration(seconds: 5));
      env.service.startTake(702, fileId: 2);
      await tap.waitForClients(1);
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'second take ready from failed state',
      );
      await tap.write(_speechPcm());
      await tap.drainAndWaitForReconnect();
      env.service.stopTake(702);
      final finalEvent = await secondFinal;

      expect(finalEvent.text, '失败后继续');
      expect(env.rig!.launches, hasLength(1));
      expect(
        events.where((event) => event.takeToken == 701 && event.isFinal),
        isEmpty,
      );
      expect(
        events
            .where(
              (event) =>
                  event.takeToken == 701 &&
                  event.code == AsrErrorKeys.localTranscriptionIncomplete,
            )
            .length,
        1,
      );
      await waitUntil(() => !env.engine.keepReadyDuringRecording);
    });

    test('queued local speech segments are not dropped behind a slow upload', () async {
      final tap = await FakePcmTap.start();
      final env = await _boot(
        tap: tap,
        profile: _localProfile(chunkSeconds: 1),
        tailDrain: Duration.zero,
        finalTimeout: const Duration(seconds: 5),
        retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
      );
      addTearDown(env.dispose);
      final gate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      env.server.transcriptionGate = (upload) async {
        if (upload.index == 0) await gate.future;
      };
      var served = 0;
      env.server.transcriptionText = (_) => 'seg${served++}';
      await env.service.loadSettings();
      env.service.startLocalEngineOnDemand();
      final events = <AsrEvent>[];
      final sub = env.service.events.listen(events.add);
      addTearDown(sub.cancel);
      final finalFuture = env.service.events
          .firstWhere(
            (event) => event.isFinal && event.takeToken == 711,
          )
          .timeout(const Duration(seconds: 5));

      env.service.startTake(711, fileId: 1);
      await tap.waitForClients(1);
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'take ready',
      );
      final cycle = Uint8List.fromList(<int>[
        ..._speechPcm(),
        ...pcm16(760, amplitude: 0),
      ]);
      for (var index = 0; index < 3; index++) {
        await tap.write(cycle);
      }
      await tap.drainAndWaitForReconnect();
      await waitUntil(
        () => env.server.inferenceRequests == 1,
        timeout: const Duration(seconds: 3),
        reason: 'first committed segment reached the slow upload',
      );
      gate.complete();
      await waitUntil(
        () => env.server.inferenceRequests == 3,
        timeout: const Duration(seconds: 5),
        reason: 'all queued segments drained without drops',
      );
      for (final upload in env.server.inferenceBatches) {
        expect(upload.headers['x-d3200-priority'], <String>['live']);
      }
      env.service.stopTake(711);
      final finalEvent = await finalFuture;
      expect(finalEvent.text, 'seg0 seg1 seg2');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        events.where(
          (event) =>
              event.takeToken == 711 &&
              event.code == AsrErrorKeys.localTranscriptionIncomplete,
        ),
        isEmpty,
      );
    });

    test(
      'stop timeout with an empty tail buffer marks a local take incomplete',
      () async {
        final tap = await FakePcmTap.start();
        final env = await _boot(
          tap: tap,
          profile: _localProfile(chunkSeconds: 1),
          tailDrain: Duration.zero,
          finalTimeout: const Duration(milliseconds: 150),
          retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
        );
        addTearDown(env.dispose);
        env.server.transcriptionDelay = const Duration(seconds: 1);
        await env.service.loadSettings();
        env.service.startLocalEngineOnDemand();
        final events = <AsrEvent>[];
        final sub = env.service.events.listen(events.add);
        addTearDown(sub.cancel);

        env.service.startTake(712, fileId: 1);
        await tap.waitForClients(1);
        await waitUntil(
          () => env.service.health.value == AsrServiceHealth.ready,
          reason: 'take ready',
        );
        await tap.write(
          Uint8List.fromList(<int>[
            ..._speechPcm(),
            ...pcm16(760, amplitude: 0),
          ]),
        );
        await waitUntil(
          () => env.server.inferenceRequests == 1,
          timeout: const Duration(seconds: 4),
          reason: 'natural pause dispatched the first segment upload',
        );
        // No tail audio is buffered: stop must wait on the in-flight segment
        // chain alone and mark the local take incomplete when it times out.
        env.service.stopTake(712);
        await waitUntil(
          () => events.any(
            (event) =>
                event.takeToken == 712 &&
                event.isError &&
                event.code == AsrErrorKeys.localTranscriptionIncomplete,
          ),
          timeout: const Duration(seconds: 3),
          reason: 'first local stream stop timeout marked incomplete',
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(
          events.where((event) => event.takeToken == 712 && event.isFinal),
          isEmpty,
        );
      },
    );

    test('tail chunk timeout marks a local take incomplete', () async {
      final tap = await FakePcmTap.start();
      final env = await _boot(
        tap: tap,
        tailDrain: Duration.zero,
        finalTimeout: const Duration(milliseconds: 150),
        retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
      );
      addTearDown(env.dispose);
      env.server.transcriptionDelay = const Duration(seconds: 1);
      await env.service.loadSettings();
      env.service.startLocalEngineOnDemand();
      final events = <AsrEvent>[];
      final sub = env.service.events.listen(events.add);
      addTearDown(sub.cancel);

      env.service.startTake(713, fileId: 1);
      await tap.waitForClients(1);
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'take ready',
      );
      await tap.write(_speechPcm());
      await tap.drainAndWaitForReconnect();
      env.service.stopTake(713);
      await waitUntil(
        () => events.any(
          (event) =>
              event.takeToken == 713 &&
              event.isError &&
              event.code == AsrErrorKeys.localTranscriptionIncomplete,
        ),
        timeout: const Duration(seconds: 3),
        reason: 'tail timeout marked incomplete',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        events.where((event) => event.takeToken == 713 && event.isFinal),
        isEmpty,
      );
    });

    test(
      'transport failure on a local chunk marks the take incomplete',
      () async {
        final tap = await FakePcmTap.start();
        final env = await _boot(
          tap: tap,
          tailDrain: Duration.zero,
          finalTimeout: const Duration(seconds: 5),
          retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
        );
        addTearDown(env.dispose);
        env.server.transcriptionDropConnection = (_) => true;
        await env.service.loadSettings();
        env.service.startLocalEngineOnDemand();
        final events = <AsrEvent>[];
        final sub = env.service.events.listen(events.add);
        addTearDown(sub.cancel);

        env.service.startTake(714, fileId: 1);
        await tap.waitForClients(1);
        await waitUntil(
          () => env.service.health.value == AsrServiceHealth.ready,
          reason: 'take ready',
        );
        await tap.write(_speechPcm());
        await tap.drainAndWaitForReconnect();
        env.service.stopTake(714);
        await waitUntil(
          () => events.any(
            (event) =>
                event.takeToken == 714 &&
                event.isError &&
                event.code == AsrErrorKeys.localTranscriptionIncomplete,
          ),
          timeout: const Duration(seconds: 5),
          reason: 'transport failure marked incomplete',
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(
          events.where((event) => event.takeToken == 714 && event.isFinal),
          isEmpty,
        );
        // Initial attempt plus the single re-resolve retry (the helper was
        // still ready, so both attempts hit the same endpoint).
        expect(env.server.inferenceRequests, 2);
      },
    );

    test('unexpected chunk exception marks the take incomplete and aborts nothing it should not', () async {
      final tap = await FakePcmTap.start();
      final client = _ThrowingSendHttpClient();
      final env = await _boot(
        tap: tap,
        tailDrain: Duration.zero,
        finalTimeout: const Duration(seconds: 5),
        retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
        httpClient: client,
      );
      addTearDown(env.dispose);
      await env.service.loadSettings();
      env.service.startLocalEngineOnDemand();
      final events = <AsrEvent>[];
      final sub = env.service.events.listen(events.add);
      addTearDown(sub.cancel);

      env.service.startTake(715, fileId: 1);
      await tap.waitForClients(1);
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'take ready',
      );
      await tap.write(_speechPcm());
      await tap.drainAndWaitForReconnect();
      env.service.stopTake(715);
      await waitUntil(
        () => events.any(
          (event) =>
              event.takeToken == 715 &&
              event.isError &&
              event.code == AsrErrorKeys.localTranscriptionIncomplete,
        ),
        timeout: const Duration(seconds: 3),
        reason: 'generic exception marked incomplete',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(client.sendCalls, 1);
      expect(
        events.where((event) => event.takeToken == 715 && event.isFinal),
        isEmpty,
      );
    });

    test('incomplete stop aborts the in-flight chunk request', () async {
      final tap = await FakePcmTap.start();
      final client = _AbortAwareHttpClient();
      final env = await _boot(
        tap: tap,
        tailDrain: Duration.zero,
        finalTimeout: const Duration(milliseconds: 150),
        retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
        httpClient: client,
      );
      addTearDown(env.dispose);
      await env.service.loadSettings();
      env.service.startLocalEngineOnDemand();
      final events = <AsrEvent>[];
      final sub = env.service.events.listen(events.add);
      addTearDown(sub.cancel);

      env.service.startTake(716, fileId: 1);
      await tap.waitForClients(1);
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'take ready',
      );
      await tap.write(_speechPcm());
      await tap.drainAndWaitForReconnect();
      env.service.stopTake(716);
      await waitUntil(
        () => events.any(
          (event) =>
              event.takeToken == 716 &&
              event.isError &&
              event.code == AsrErrorKeys.localTranscriptionIncomplete,
        ),
        timeout: const Duration(seconds: 3),
        reason: 'incomplete stop reported',
      );
      await client.aborted.future.timeout(const Duration(seconds: 2));
      expect(client.sendCalls, 1);
      expect(client.aborts.single.isAborted, isTrue);
      expect(
        events.where((event) => event.takeToken == 716 && event.isFinal),
        isEmpty,
      );
    });

    test(
      're-resolve retry makes one attempt under the default retry policy',
      () async {
        final tap = await FakePcmTap.start();
        final oldServer = await FakeAsrServer.start();
        addTearDown(oldServer.close);
        final newServer = await FakeAsrServer.start();
        addTearDown(newServer.close);
        const token1 = 'local-engine-token-one-0123456789abcdef';
        const token2 = 'local-engine-token-two-0123456789abcdef';
        final env = await _boot(
          tap: tap,
          server: newServer,
          tailDrain: Duration.zero,
          finalTimeout: const Duration(seconds: 5),
          enginePorts: <int>[oldServer.port, newServer.port],
          engineTokens: const <String>[token1, token2],
          engineRetryBase: const Duration(milliseconds: 2),
          retryPolicy: const AsrRetryPolicy(
            maxAttempts: 3,
            baseDelay: Duration(milliseconds: 5),
            maxDelay: Duration(milliseconds: 10),
          ),
        );
        addTearDown(env.dispose);
        oldServer.transcriptionDropConnection = (_) => true;
        var newServerSeen = 0;
        newServer.transcriptionDropConnection = (_) => newServerSeen++ == 0;
        newServer.transcriptionText = (_) => '不应成功';
        await env.service.loadSettings();
        env.service.startLocalEngineOnDemand();
        final events = <AsrEvent>[];
        final sub = env.service.events.listen(events.add);
        addTearDown(sub.cancel);

        env.service.startTake(717, fileId: 1);
        await tap.waitForClients(1);
        await waitUntil(
          () =>
              env.rig!.launches.length == 1 &&
              env.engine.health.value.state == TranscriptionEngineState.ready,
          reason: 'initial helper ready',
        );
        await tap.write(_speechPcm());
        await tap.drainAndWaitForReconnect();

        env.rig!.processes.single.finish(1);
        await waitUntil(
          () =>
              env.rig!.launches.length == 2 &&
              env.rig!.processes.length == 2 &&
              env.engine.health.value.state == TranscriptionEngineState.ready,
          reason: 'backoff restart reached ready on the new port',
        );

        env.service.stopTake(717);
        await waitUntil(
          () => events.any(
            (event) =>
                event.takeToken == 717 &&
                event.isError &&
                event.code == AsrErrorKeys.localTranscriptionIncomplete,
          ),
          timeout: const Duration(seconds: 5),
          reason: 'single retry failure marked incomplete',
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(
          oldServer.inferenceRequests,
          3,
          reason: 'default retry policy applies before re-resolve',
        );
        expect(
          newServer.inferenceRequests,
          1,
          reason: 'after re-resolve the chunk is attempted exactly once',
        );
        expect(
          events.where((event) => event.takeToken == 717 && event.isFinal),
          isEmpty,
        );
      },
    );

    test(
      'probe failure drops takes queued while starting without opening PcmTap',
      () async {
        final tap = await FakePcmTap.start();
        final env = await _boot(
          tap: tap,
          engineReadyDelay: const Duration(milliseconds: 100),
          tailDrain: Duration.zero,
          finalTimeout: const Duration(seconds: 5),
        );
        addTearDown(env.dispose);
        env.server.healthStatus = 500;
        env.server.modelsStatus = 500;
        await env.service.loadSettings();
        env.service.startLocalEngineOnDemand();
        final events = <AsrEvent>[];
        final sub = env.service.events.listen(events.add);
        addTearDown(sub.cancel);

        final probeFuture = env.service.probe();
        await waitUntil(
          () => env.service.health.value == AsrServiceHealth.starting,
          reason: 'probe entered starting',
        );
        env.service.startTake(721, fileId: 1);
        expect(tap.clientCount, 0, reason: 'take queued while starting');

        final availability = await probeFuture;
        expect(availability.available, isFalse);
        await waitUntil(
          () => events.any(
            (event) =>
                event.takeToken == 721 &&
                event.isError &&
                event.code == 'probe_failed',
          ),
          reason: 'queued take notified of probe failure',
        );
        await waitUntil(
          () => env.engine.health.value.state == TranscriptionEngineState.ready,
          reason: 'helper still ready',
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(
          tap.clientCount,
          0,
          reason: 'dropped queued take never opens PcmTap',
        );

        env.server.healthStatus = 200;
        env.server.modelsStatus = 200;
        env.server.transcriptionText = (_) => '恢复后转写';
        final secondFinal = env.service.events
            .firstWhere((event) => event.isFinal && event.takeToken == 722)
            .timeout(const Duration(seconds: 5));
        env.service.startTake(722, fileId: 2);
        await tap.waitForClients(1);
        expect(
          tap.clientCount,
          1,
          reason: 'only the new take owns a PcmTap client',
        );
        await waitUntil(
          () => env.service.health.value == AsrServiceHealth.ready,
          reason: 'second take ready',
        );
        await tap.write(_speechPcm());
        await tap.drainAndWaitForReconnect();
        env.service.stopTake(722);
        final finalEvent = await secondFinal;

        expect(finalEvent.text, '恢复后转写');
        expect(
          events.where((event) => event.takeToken == 721 && event.isFinal),
          isEmpty,
        );
        await waitUntil(() => !env.engine.keepReadyDuringRecording);
      },
    );

    test(
      'keep-ready release keeps the warm helper reusable without respawning',
      () async {
        final tap = await FakePcmTap.start();
        final env = await _boot(
          tap: tap,
          tailDrain: Duration.zero,
          finalTimeout: const Duration(seconds: 5),
        );
        addTearDown(env.dispose);
        env.server.transcriptionText = (_) => '复用热引擎';
        await env.service.loadSettings();
        env.service.startLocalEngineOnDemand();

        for (final token in <int>[731, 732]) {
          final finalFuture = env.service.events
              .firstWhere((event) => event.isFinal && event.takeToken == token)
              .timeout(const Duration(seconds: 5));
          env.service.startTake(token, fileId: token);
          await tap.waitForClients(1);
          await waitUntil(
            () => env.service.health.value == AsrServiceHealth.ready,
            reason: 'take $token ready',
          );
          await tap.write(_speechPcm());
          await tap.drainAndWaitForReconnect();
          env.service.stopTake(token);
          await finalFuture;
          await waitUntil(
            () => !env.engine.keepReadyDuringRecording,
            reason: 'keep-ready released after take $token',
          );
          await waitUntil(
            () => tap.clientCount == 0,
            reason: 'take $token closed its PcmTap client',
          );
        }
        expect(
          env.rig!.launches,
          hasLength(1),
          reason: 'released idle=0 helper stays warm for the next take',
        );
        expect(env.engine.health.value.state, TranscriptionEngineState.ready);
      },
    );
  });

  group('local MLX streaming segmentation', () {
    test('skips silence and uploads pre-roll with a natural pause segment', () async {
      final tap = await FakePcmTap.start();
      final env = await _boot(
        tap: tap,
        tailDrain: Duration.zero,
        finalTimeout: const Duration(seconds: 5),
      );
      addTearDown(env.dispose);
      env.server.transcriptionText = (_) => '自然停顿';
      await env.service.loadSettings();
      env.service.startLocalEngineOnDemand();
      final finalFuture = env.service.events
          .firstWhere((event) => event.isFinal && event.takeToken == 801)
          .timeout(const Duration(seconds: 5));

      env.service.startTake(801, fileId: 1);
      await tap.waitForClients(1);
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'take ready',
      );

      // Pure silence never calls the backend.
      await tap.write(pcm16(2000));
      await tap.drainAndWaitForReconnect();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(env.server.inferenceRequests, 0);

      // 500 ms silence pre-roll + 1 s speech + 760 ms silence commits at the
      // natural pause, before stop is called, and includes 200 ms pre-roll.
      await tap.write(
        Uint8List.fromList(<int>[
          ...pcm16(500),
          ..._speechPcm(),
          ...pcm16(760, amplitude: 0),
        ]),
      );
      await waitUntil(
        () => env.server.inferenceRequests == 1,
        timeout: const Duration(seconds: 4),
        reason: 'natural pause submitted the segment immediately',
      );
      final upload = env.server.inferenceBatches.single;
      expect(upload.headers['x-d3200-priority'], <String>['live']);
      expect(upload.headers['x-d3200-token'], <String>[_testToken]);
      expect(upload.wav, isNotNull);
      expect(upload.wav!.duration.inMilliseconds, inInclusiveRange(1250, 1420));
      env.service.stopTake(801);
      final finalEvent = await finalFuture;
      expect(finalEvent.text, '自然停顿');
      expect(env.server.inferenceRequests, 1);
    });

    test('draft previews are single-slot latest-wins and replaced on commit without duplication', () async {
      final tap = await FakePcmTap.start();
      final client = _PriorityTrackingHttpClient();
      final env = await _boot(
        tap: tap,
        tailDrain: Duration.zero,
        finalTimeout: const Duration(seconds: 5),
        retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
        httpClient: client,
      );
      addTearDown(env.dispose);
      final firstDraftGate = Completer<void>();
      addTearDown(() {
        if (!firstDraftGate.isCompleted) firstDraftGate.complete();
      });
      var draftCount = 0;
      env.server.transcriptionGate = (upload) async {
        if (upload.headers['x-d3200-priority']?.first !=
            AsrPriorityHeader.draft) {
          return;
        }
        draftCount++;
        if (draftCount == 1) await firstDraftGate.future;
      };
      env.server.transcriptionText = (upload) {
        final priority = upload.headers['x-d3200-priority']?.first;
        if (priority == AsrPriorityHeader.draft) {
          return upload.index == 0 ? 'draft-old' : 'draft-new';
        }
        return 'live-formatted';
      };
      await env.service.loadSettings();
      env.service.startLocalEngineOnDemand();
      final events = <AsrEvent>[];
      final sub = env.service.events.listen(events.add);
      addTearDown(sub.cancel);
      final finalFuture = env.service.events
          .firstWhere((event) => event.isFinal && event.takeToken == 802)
          .timeout(const Duration(seconds: 6));

      env.service.startTake(802, fileId: 2);
      await tap.waitForClients(1);
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'take ready',
      );

      await tap.write(_speechPcm(milliseconds: 4000));
      await waitUntil(
        () => env.server.inferenceRequests == 1,
        timeout: const Duration(seconds: 4),
        reason: '4 s speech requested the first draft',
      );
      expect(client.activeDrafts, 1);

      // 3 s more speech triggers a newer draft while the first is still in
      // flight: the old draft is aborted, latest wins, at most one draft runs.
      await tap.write(_speechPcm(milliseconds: 3000));
      await waitUntil(
        () => env.server.inferenceRequests == 2,
        timeout: const Duration(seconds: 4),
        reason: 'latest draft request reached the server',
      );
      await waitUntil(
        () => events.any(
          (event) =>
              event.takeToken == 802 &&
              event.isPartial &&
              event.text == 'draft-new',
        ),
        timeout: const Duration(seconds: 4),
        reason: 'latest draft preview emitted',
      );
      expect(client.maxActiveDrafts, 1);
      expect(client.draftSends, 2);
      firstDraftGate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(
        events.any(
          (event) =>
              event.takeToken == 802 &&
              event.isPartial &&
              event.text == 'draft-old',
        ),
        isFalse,
        reason: 'stale draft response must be ignored',
      );

      // Natural pause commits the full segment: draft is replaced by committed
      // text, never appended or duplicated.
      await tap.write(pcm16(760, amplitude: 0));
      await waitUntil(
        () => events.any(
          (event) =>
              event.takeToken == 802 &&
              event.isPartial &&
              event.text == 'live-formatted',
        ),
        timeout: const Duration(seconds: 4),
        reason: 'formal segment replaced the draft preview',
      );
      final partials = events
          .where((event) => event.takeToken == 802 && event.isPartial)
          .map((event) => event.text)
          .toList();
      expect(partials.where((text) => text == 'draft-new').length, 1);
      expect(partials.where((text) => text == 'live-formatted').length, 1);
      expect(
        partials.any(
          (text) => text!.contains('draft-new') && text.contains('live-formatted'),
        ),
        isFalse,
        reason: 'draft text is never appended into committed text',
      );
      final liveUpload = env.server.inferenceBatches.firstWhere(
        (upload) => upload.headers['x-d3200-priority']?.first == 'live',
      );
      expect(liveUpload.wav!.duration.inMilliseconds, greaterThan(6900));
      expect(client.liveSends, 1);

      env.service.stopTake(802);
      final finalEvent = await finalFuture;
      expect(finalEvent.text, 'live-formatted');
    });

    test('Qwen3 requests append previous committed tail to capped context', () async {
      final tap = await FakePcmTap.start();
      final env = await _boot(
        tap: tap,
        profile: _localProfile(
          extraOptions: const <String, Object?>{
            AsrLocalEngineOptions.optionContext: '  术语  热词  ',
          },
        ),
        tailDrain: Duration.zero,
        finalTimeout: const Duration(seconds: 5),
        retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
      );
      addTearDown(env.dispose);
      var calls = 0;
      env.server.transcriptionText = (upload) {
        calls++;
        return calls == 1 ? '第一句结尾ABC' : '第二句';
      };
      await env.service.loadSettings();
      env.service.startLocalEngineOnDemand();
      final finalFuture = env.service.events
          .firstWhere((event) => event.isFinal && event.takeToken == 803)
          .timeout(const Duration(seconds: 6));

      env.service.startTake(803, fileId: 3);
      await tap.waitForClients(1);
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'take ready',
      );
      final cycle = Uint8List.fromList(<int>[
        ..._speechPcm(),
        ...pcm16(760, amplitude: 0),
      ]);
      await tap.write(cycle);
      await waitUntil(
        () => env.server.inferenceRequests == 1,
        timeout: const Duration(seconds: 4),
      );
      await tap.write(cycle);
      await waitUntil(
        () => env.server.inferenceRequests == 2,
        timeout: const Duration(seconds: 4),
      );
      env.service.stopTake(803);
      final finalEvent = await finalFuture;

      final first = env.server.inferenceBatches[0];
      final second = env.server.inferenceBatches[1];
      expect(first.fields['context'], '术语  热词');
      expect(second.fields['context'], contains('术语  热词'));
      expect(second.fields['context'], endsWith('第一句结尾ABC'));
      expect(first.headers['x-d3200-priority'], <String>['live']);
      expect(second.headers['x-d3200-priority'], <String>['live']);
      expect(finalEvent.text, '第一句结尾ABC第二句');
    });

    test('context stays within UTF-8 cap and non-context models omit it', () async {
      final tap = await FakePcmTap.start();
      final env = await _boot(
        tap: tap,
        profile: _localProfile(
          extraOptions: <String, Object?>{
            AsrLocalEngineOptions.optionContext: '热词' * 400,
          },
        ),
        tailDrain: Duration.zero,
        finalTimeout: const Duration(seconds: 5),
        retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
      );
      addTearDown(env.dispose);
      var calls = 0;
      env.server.transcriptionText = (upload) {
        calls++;
        return calls == 1 ? '${'x' * 60}末尾' : '后续';
      };
      await env.service.loadSettings();
      env.service.startLocalEngineOnDemand();
      final finalFuture = env.service.events
          .firstWhere((event) => event.isFinal && event.takeToken == 804)
          .timeout(const Duration(seconds: 6));
      env.service.startTake(804, fileId: 4);
      await tap.waitForClients(1);
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'take ready',
      );
      final cycle = Uint8List.fromList(<int>[
        ..._speechPcm(),
        ...pcm16(760, amplitude: 0),
      ]);
      await tap.write(cycle);
      await waitUntil(
        () => env.server.inferenceRequests == 1,
        timeout: const Duration(seconds: 4),
      );
      await tap.write(cycle);
      await waitUntil(
        () => env.server.inferenceRequests == 2,
        timeout: const Duration(seconds: 4),
      );
      env.service.stopTake(804);
      await finalFuture;
      for (final upload in env.server.inferenceBatches) {
        final context = upload.fields['context'] ?? '';
        expect(
          utf8.encode(context).length,
          lessThanOrEqualTo(AsrLocalEngineOptions.maxContextBytes),
        );
      }
      final secondContext = env.server.inferenceBatches[1].fields['context']!;
      expect(secondContext, endsWith('末尾'));
      expect(utf8.decode(utf8.encode(secondContext)), secondContext);

      final whisperTap = await FakePcmTap.start();
      final whisper = TranscriptionModelCatalog.byId(
        'whisper-large-v3-asr-8bit',
      )!;
      final whisperEnv = await _boot(
        tap: whisperTap,
        profile: _localProfile(
          modelId: whisper.id,
          extraOptions: const <String, Object?>{
            AsrLocalEngineOptions.optionContext: 'ignored context',
          },
        ),
        tailDrain: Duration.zero,
        finalTimeout: const Duration(seconds: 5),
        retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
      );
      addTearDown(whisperEnv.dispose);
      whisperEnv.fakeModel!.markReady(whisper.id);
      whisperEnv.server.transcriptionText = (_) => '无上下文';
      await whisperEnv.service.loadSettings();
      whisperEnv.service.startLocalEngineOnDemand();
      final whisperFinal = whisperEnv.service.events
          .firstWhere((event) => event.isFinal && event.takeToken == 805)
          .timeout(const Duration(seconds: 6));
      whisperEnv.service.startTake(805, fileId: 5);
      await whisperTap.waitForClients(1);
      await waitUntil(
        () => whisperEnv.service.health.value == AsrServiceHealth.ready,
        reason: 'whisper take ready',
      );
      await whisperTap.write(
        Uint8List.fromList(<int>[
          ..._speechPcm(),
          ...pcm16(760, amplitude: 0),
        ]),
      );
      await waitUntil(
        () => whisperEnv.server.inferenceRequests == 1,
        timeout: const Duration(seconds: 4),
      );
      whisperEnv.service.stopTake(805);
      await whisperFinal;
      final upload = whisperEnv.server.inferenceBatches.single;
      expect(upload.fields.containsKey('context'), isFalse);
      expect(upload.headers['x-d3200-priority'], <String>['live']);
    });

    test('本地 MLX live 与 draft WAV 对低音量 D3200 电平做温和峰值归一化', () async {
      final tap = await FakePcmTap.start();
      final env = await _boot(
        tap: tap,
        tailDrain: Duration.zero,
        finalTimeout: const Duration(seconds: 5),
        retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
      );
      addTearDown(env.dispose);
      env.server.transcriptionText = (_) => '低音量测试';
      await env.service.loadSettings();
      env.service.startLocalEngineOnDemand();
      final finalFuture = env.service.events
          .firstWhere((event) => event.isFinal && event.takeToken == 951)
          .timeout(const Duration(seconds: 6));

      env.service.startTake(951, fileId: 51);
      await tap.waitForClients(1);
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'take ready',
      );
      // Real D3200 low-level PCM: peak ≈ 368/32768 ≈ 0.011 FS,
      // RMS ≈ 0.0065 FS. 4.5 s triggers the 4 s draft; 760 ms of silence then
      // commits the live segment through the VAD. The segments are written in
      // two steps because committing drops/aborts any in-flight draft.
      await tap.write(pcm16(4500, amplitude: 23));
      await waitUntil(
        () => env.server.inferenceBatches.isNotEmpty,
        timeout: const Duration(seconds: 5),
        reason: 'draft local upload arrives',
      );
      await tap.write(pcm16(760, amplitude: 0));
      await waitUntil(
        () => env.server.inferenceBatches.length >= 2,
        timeout: const Duration(seconds: 5),
        reason: 'live local upload arrives after natural pause',
      );
      env.service.stopTake(951);
      await finalFuture;

      final uploads = env.server.inferenceBatches;
      final priorities = uploads
          .map((upload) => upload.headers['x-d3200-priority']?.first)
          .toSet();
      expect(
        priorities,
        containsAll(<String>['draft', 'live']),
        reason: 'both draft and committed live segments are uploaded',
      );
      for (final upload in uploads) {
        final wav = upload.wav;
        expect(wav, isNotNull);
        expect(wav!.sampleRate, 16000);
        final payload = upload.wavBytes.sublist(44);
        final peak = _peakPcm16(payload);
        expect(
          peak,
          inInclusiveRange(2500, 5500),
          reason:
              'low 0.011 FS peak is amplified by the 10x cap '
              '(priority=${upload.headers['x-d3200-priority']})',
        );
        expect(peak / 32768.0, lessThan(0.35));
      }
    });

    test('RTF backpressure pauses drafts and relaxes pause cadence', () async {
      final tap = await FakePcmTap.start();
      final env = await _boot(
        tap: tap,
        tailDrain: Duration.zero,
        finalTimeout: const Duration(seconds: 5),
        retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
      );
      addTearDown(env.dispose);
      env.server.transcriptionDelay = const Duration(milliseconds: 900);
      var calls = 0;
      env.server.transcriptionText = (_) => '段${calls++}';
      await env.service.loadSettings();
      env.service.startLocalEngineOnDemand();
      final events = <AsrEvent>[];
      final sub = env.service.events.listen(events.add);
      addTearDown(sub.cancel);
      final finalFuture = env.service.events
          .firstWhere((event) => event.isFinal && event.takeToken == 806)
          .timeout(const Duration(seconds: 8));
      env.service.startTake(806, fileId: 6);
      await tap.waitForClients(1);
      await waitUntil(
        () => env.service.health.value == AsrServiceHealth.ready,
        reason: 'take ready',
      );

      await tap.write(
        Uint8List.fromList(<int>[
          ..._speechPcm(),
          ...pcm16(760, amplitude: 0),
        ]),
      );
      await waitUntil(
        () => events.any(
          (event) =>
              event.takeToken == 806 &&
              event.isPartial &&
              event.text == '段0',
        ),
        timeout: const Duration(seconds: 4),
        reason: 'first slow segment completed and raised RTF',
      );
      expect(env.server.inferenceRequests, 1);

      // Long speech would normally emit drafts, but RTF >= 0.65 suppresses
      // them; no draft reaches the backend.
      await tap.write(_speechPcm(milliseconds: 4000));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(env.server.inferenceRequests, 1);
      expect(
        env.server.inferenceBatches
            .where((upload) => upload.headers['x-d3200-priority']?.first == 'draft'),
        isEmpty,
      );

      // 720 ms pause is below the relaxed 1000 ms commit cadence.
      await tap.write(pcm16(720, amplitude: 0));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(env.server.inferenceRequests, 1);
      // Reaching 1000 ms commits the formal segment.
      await tap.write(pcm16(300, amplitude: 0));
      await waitUntil(
        () => env.server.inferenceRequests == 2,
        timeout: const Duration(seconds: 4),
        reason: 'relaxed pause committed the formal segment',
      );
      env.service.stopTake(806);
      final finalEvent = await finalFuture;
      expect(finalEvent.text, '段0段1');
      expect(env.server.inferenceBatches.every(
        (upload) => upload.headers['x-d3200-priority']?.first == 'live',
      ), isTrue);
    });
  });

  group('local engine lifecycle regressions', () {
    test(
      'switching the active profile away from local stops the helper',
      () async {
        final env = await _boot();
        addTearDown(env.dispose);
        expect((await env.service.probe()).available, isTrue);
        expect(env.engine.health.value.state, TranscriptionEngineState.ready);
        final plain = _plainInferenceProfile(
          'http://127.0.0.1:${env.server.port}',
        );
        final saved = await env.service.saveProfile(profile: plain);
        expect(saved.ok, isTrue);
        expect(
          env.engine.health.value.state,
          TranscriptionEngineState.ready,
          reason:
              'saving another profile must not stop the active local helper',
        );

        final switched = await env.service.setActiveProfile(plain.id);
        expect(switched, isTrue);
        expect(env.service.activeProfile!.id, plain.id);
        expect(env.engine.health.value.state, TranscriptionEngineState.stopped);
        expect(
          env.rig!.processes.single.kills,
          contains(ProcessSignal.sigterm),
        );
      },
    );

    test(
      'disabling ASR stops the local helper while preserving activeProfile',
      () async {
        final env = await _boot();
        addTearDown(env.dispose);
        expect((await env.service.probe()).available, isTrue);
        expect(env.engine.health.value.state, TranscriptionEngineState.ready);
        await env.service.setEnabled(false);
        expect(
          env.service.activeProfile?.id,
          AsrLocalEngineOptions.profileId,
          reason: 'disabling auto-transcribe keeps the local profile active',
        );
        expect(env.service.profilesDocument.autoTranscribe, isFalse);
        expect(env.service.settings.enabled, isFalse);
        expect(env.engine.health.value.state, TranscriptionEngineState.stopped);
        expect(env.rig!.processes.single.kills, contains(ProcessSignal.sigterm));
      },
    );

    test(
      'changing the active local model stops the old helper before restarting',
      () async {
        final env = await _boot();
        addTearDown(env.dispose);
        expect((await env.service.probe()).available, isTrue);
        expect(env.engine.health.value.state, TranscriptionEngineState.ready);
        final other = TranscriptionModelCatalog.models.firstWhere(
          (model) => model.id != TranscriptionModelCatalog.defaultModelId,
        );
        final result = await env.service.saveProfile(
          profile: _localProfile(modelId: other.id),
        );
        expect(result.ok, isTrue);
        expect(env.engine.health.value.state, TranscriptionEngineState.stopped);
        expect(
          env.rig!.processes.single.kills,
          contains(ProcessSignal.sigterm),
        );
      },
    );

    test('stopping AsrService closes the local helper', () async {
      final env = await _boot();
      addTearDown(env.dispose);
      expect((await env.service.probe()).available, isTrue);
      expect(env.engine.health.value.state, TranscriptionEngineState.ready);
      await env.service.stop();
      expect(env.engine.health.value.state, TranscriptionEngineState.stopped);
      expect(env.rig!.processes.single.kills, contains(ProcessSignal.sigterm));
    });
  });

  group('dedicated offline model and download source options', () {
    test(
      'AsrLocalEngineProfile parses downloadSource and offlineModelId cleanly',
      () {
        final plain = _localProfile();
        expect(
          AsrLocalEngineProfile.downloadSourceOf(plain),
          TranscriptionModelDownloadSource.auto,
        );
        expect(AsrLocalEngineProfile.offlineModelIdOf(plain), isNull);
        expect(
          AsrLocalEngineProfile.effectiveOfflineModelIdOf(plain),
          TranscriptionModelCatalog.defaultModelId,
        );

        final legacyMirror = _localProfile(
          extraOptions: const <String, Object?>{
            AsrLocalEngineOptions.optionMirrorUrl: 'https://mirror.example/root',
          },
        );
        expect(
          AsrLocalEngineProfile.downloadSourceOf(legacyMirror),
          TranscriptionModelDownloadSource.customMirror,
        );

        final explicitAutoWithMirror = _localProfile(
          extraOptions: const <String, Object?>{
            AsrLocalEngineOptions.optionMirrorUrl: 'https://mirror.example/root',
            AsrLocalEngineOptions.optionDownloadSource: 'auto',
          },
        );
        expect(
          AsrLocalEngineProfile.downloadSourceOf(explicitAutoWithMirror),
          TranscriptionModelDownloadSource.auto,
        );

        final sameOffline = _localProfile(
          modelId: 'qwen3-asr-0.6b-8bit',
          extraOptions: const <String, Object?>{
            AsrLocalEngineOptions.optionOfflineModelId: 'qwen3-asr-0.6b-8bit',
          },
        );
        expect(AsrLocalEngineProfile.offlineModelIdOf(sameOffline), isNull);
        expect(
          AsrLocalEngineProfile.effectiveOfflineModelIdOf(sameOffline),
          'qwen3-asr-0.6b-8bit',
        );

        final dedicatedOffline = _localProfile(
          modelId: 'qwen3-asr-0.6b-8bit',
          extraOptions: const <String, Object?>{
            AsrLocalEngineOptions.optionOfflineModelId:
                'whisper-large-v3-asr-8bit',
            AsrLocalEngineOptions.optionDownloadSource: 'modelscope',
          },
        );
        expect(
          AsrLocalEngineProfile.downloadSourceOf(dedicatedOffline),
          TranscriptionModelDownloadSource.modelScope,
        );
        expect(
          AsrLocalEngineProfile.offlineModelIdOf(dedicatedOffline),
          'whisper-large-v3-asr-8bit',
        );
        expect(
          AsrLocalEngineProfile.effectiveOfflineModelIdOf(dedicatedOffline),
          'whisper-large-v3-asr-8bit',
        );
      },
    );

    test(
      'openLocalTranscription uses dedicated offlineModelId when idle and matches its context capability',
      () async {
        final env = await _boot(
          profile: _localProfile(
            modelId: 'qwen3-asr-0.6b-8bit',
            extraOptions: const <String, Object?>{
              AsrLocalEngineOptions.optionOfflineModelId:
                  'whisper-large-v3-asr-8bit',
              AsrLocalEngineOptions.optionContext: '热词A 热词B',
            },
          ),
        );
        addTearDown(env.dispose);
        env.fakeModel!.enforceReadyIds = true;
        env.fakeModel!.markReady(
          'qwen3-asr-0.6b-8bit',
          path: '/tmp/d3200-fake-model/qwen-0.6b',
        );
        env.fakeModel!.markReady(
          'whisper-large-v3-asr-8bit',
          path: '/tmp/d3200-fake-model/whisper-large-v3',
        );
        env.server.transcriptionText = (_) => '离线高精转写';

        // Probe first starts the primary model (qwen3-asr-0.6b-8bit).
        expect((await env.service.probe()).available, isTrue);
        expect(env.rig!.launches, hasLength(1));
        expect(
          _argValue(env.rig!.launches[0], '--model'),
          '/tmp/d3200-fake-model/qwen-0.6b',
        );

        // Idle offline transcription switches to whisper-large-v3-asr-8bit
        // and omits Qwen-only context.
        final open = await env.service.openLocalTranscription();
        expect(open.isReady, isTrue);
        final text = await open.client!.upload(
          buildWav16k(buildAsrTestPcm16k()),
        );
        expect(text, '离线高精转写');
        expect(env.rig!.launches, hasLength(2));
        expect(
          _argValue(env.rig!.launches[1], '--model'),
          '/tmp/d3200-fake-model/whisper-large-v3',
        );
        final upload = env.server.inferenceBatches.single;
        expect(upload.fields.containsKey('context'), isFalse);
        expect(upload.fields['timestamps'], '1');
        expect(upload.headers['x-d3200-priority'], <String>['offline']);

        // Subsequent live probe cleanly restarts back on the primary model.
        expect((await env.service.probe()).available, isTrue);
        expect(env.rig!.launches, hasLength(3));
        expect(
          _argValue(env.rig!.launches[2], '--model'),
          '/tmp/d3200-fake-model/qwen-0.6b',
        );
      },
    );

    test(
      'openLocalTranscription fails closed when dedicated offlineModelId is not downloaded while idle',
      () async {
        final env = await _boot(
          profile: _localProfile(
            modelId: 'qwen3-asr-0.6b-8bit',
            extraOptions: const <String, Object?>{
              AsrLocalEngineOptions.optionOfflineModelId: 'qwen3-asr-1.7b-8bit',
            },
          ),
        );
        addTearDown(env.dispose);
        env.fakeModel!.enforceReadyIds = true;
        env.fakeModel!.markReady(
          'qwen3-asr-0.6b-8bit',
          path: '/tmp/d3200-fake-model/qwen-0.6b',
        );

        final open = await env.service.openLocalTranscription();
        expect(open.isReady, isFalse);
        expect(open.unavailableReason, _zh.settingsAsrErrorLocalModelMissing);
        expect(env.rig!.launches, isEmpty);
      },
    );

    test(
      'openLocalTranscription keeps active live model during live take without killing helper',
      () async {
        final tap = await FakePcmTap.start();
        final env = await _boot(
          tap: tap,
          profile: _localProfile(
            modelId: 'qwen3-asr-0.6b-8bit',
            extraOptions: const <String, Object?>{
              AsrLocalEngineOptions.optionOfflineModelId:
                  'whisper-large-v3-asr-8bit',
              AsrLocalEngineOptions.optionContext: '热词测试',
            },
          ),
          tailDrain: Duration.zero,
          finalTimeout: const Duration(seconds: 5),
        );
        addTearDown(env.dispose);
        env.fakeModel!.enforceReadyIds = true;
        env.fakeModel!.markReady(
          'qwen3-asr-0.6b-8bit',
          path: '/tmp/d3200-fake-model/qwen-0.6b',
        );
        env.fakeModel!.markReady(
          'whisper-large-v3-asr-8bit',
          path: '/tmp/d3200-fake-model/whisper-large-v3',
        );
        env.server.transcriptionText = (_) => '实时与离线共存';
        await env.service.loadSettings();
        env.service.startLocalEngineOnDemand();

        final finalFuture = env.service.events
            .firstWhere((event) => event.isFinal && event.takeToken == 910)
            .timeout(const Duration(seconds: 5));
        env.service.startTake(910, fileId: 910);
        await tap.waitForClients(1);
        await waitUntil(
          () => env.service.health.value == AsrServiceHealth.ready,
          reason: 'live take helper started',
        );
        expect(env.rig!.launches, hasLength(1));
        expect(
          _argValue(env.rig!.launches.single, '--model'),
          '/tmp/d3200-fake-model/qwen-0.6b',
        );

        // Trigger offline transcription while the live take holds the engine:
        // must reuse the live model without restarting or killing pcm2text.
        final open = await env.service.openLocalTranscription();
        expect(open.isReady, isTrue);
        final offlineText = await open.client!.upload(
          buildWav16k(buildAsrTestPcm16k()),
        );
        expect(offlineText, '实时与离线共存');
        expect(
          env.rig!.launches,
          hasLength(1),
          reason: 'must not restart helper while live recording is active',
        );
        expect(env.rig!.processes.single.kills, isEmpty);
        // Because it stayed on qwen3-asr-0.6b-8bit, Qwen context still matches.
        expect(env.server.inferenceBatches.single.fields['context'], '热词测试');

        // Live take completes normally afterwards.
        await tap.write(_speechPcm());
        await tap.drainAndWaitForReconnect();
        env.service.stopTake(910);
        final finalEvent = await finalFuture;
        expect(finalEvent.text, '实时与离线共存');
        expect(env.rig!.launches, hasLength(1));
      },
    );
  });

  group('Wave 2 regressions (Items 1, 2, 4, 6, 14)', () {
    test(
      'Item 1 (pause flush): pauseTake flushes buffered speech immediately and stopTake releases keepReady',
      () async {
        final tap = await FakePcmTap.start();
        final env = await _boot(
          tap: tap,
          tailDrain: Duration.zero,
          finalTimeout: const Duration(seconds: 5),
        );
        addTearDown(env.dispose);
        env.server.transcriptionText = (_) => '暂停前最后一句';
        await env.service.loadSettings();
        env.service.startLocalEngineOnDemand();

        final events = <AsrEvent>[];
        final sub = env.service.events.listen(events.add);
        addTearDown(sub.cancel);

        env.service.startTake(1001, fileId: 1001);
        await tap.waitForClients(1);
        await waitUntil(
          () => env.service.health.value == AsrServiceHealth.ready,
          reason: 'live take helper started',
        );
        expect(env.engine.keepReadyDuringRecording, isTrue);

        // Write 1.5 s of speech (below normal segmenter commit threshold so it
        // sits buffered until pauseTake flushes _localSegmenter).
        await tap.write(_speechPcm(milliseconds: 1500));
        await Future<void>.delayed(const Duration(milliseconds: 60));

        env.service.pauseTake(1001);
        await waitUntil(
          () => events.any(
            (e) =>
                e.takeToken == 1001 &&
                e.isPartial &&
                (e.text?.contains('暂停前最后一句') ?? false),
          ),
          reason: 'pauseTake must flush _localSegmenter so pre-pause speech is transcribed',
        );
        expect(env.server.inferenceBatches, isNotEmpty);

        env.service.stopTake(1001);
        await waitUntil(
          () => !env.engine.keepReadyDuringRecording,
          reason: 'stopTake releases keepReadyDuringRecording',
        );
      },
    );

    test(
      'Item 2 (multi-chunk): all-chunk failure throws AsrLocalProfileException while partial-chunk failure keeps marker + notice',
      () async {
        // Force multi-chunk by capping whole-file limit below 35 s PCM
        // (minLocalChunkSeconds is 30 s, so 35 s splits into 30 s + 5 s = 2 chunks).
        final env = await _boot(
          retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
          localEngineWholeFileMaxBytes: 32000,
          profile: _localProfile(chunkSeconds: 30),
        );
        addTearDown(env.dispose);
        await env.service.loadSettings();

        // 1) All chunks fail -> throws AsrLocalProfileException, zero notices.
        env.server.transcriptionStatus = 500;
        final openAllFail = await env.service.openLocalTranscription();
        expect(openAllFail.isReady, isTrue);
        final allFailNotices = <String>[];
        await expectLater(
          () => openAllFail.client!.transcribePcm16k(
            pcm16(35000, sampleRate: 16000),
            AsrLocalPcmCallbacks(
              onProgress: (_) {},
              isCancelled: () => false,
              verifyUnchanged: () async {},
              onNotice: allFailNotices.add,
            ),
          ),
          throwsA(isA<AsrLocalProfileException>()),
        );
        expect(allFailNotices, isEmpty);

        // 2) First chunk succeeds, remaining fail -> keeps failedMarker + notice.
        env.server.transcriptionStatus = null;
        var chunkIndex = 0;
        env.server.transcriptionStatusFor = (_) => ++chunkIndex == 1 ? 200 : 500;
        env.server.transcriptionText = (_) => '第一分块成功';
        final openPartial = await env.service.openLocalTranscription();
        expect(openPartial.isReady, isTrue);
        final partialNotices = <String>[];
        final partialText = await openPartial.client!.transcribePcm16k(
          pcm16(35000, sampleRate: 16000),
          AsrLocalPcmCallbacks(
            onProgress: (_) {},
            isCancelled: () => false,
            verifyUnchanged: () async {},
            onNotice: partialNotices.add,
          ),
        );
        expect(partialText, contains('第一分块成功'));
        expect(partialText, contains(_zh.settingsAsrLocalPartialFailedSegment));
        expect(partialNotices, <String>['settingsAsrLocalPartialNotice']);
      },
    );

    test(
      'Item 4a: offline ensureReady on dedicated offlineModelId retries once against primaryModelId when superseded by live take',
      () async {
        final tap = await FakePcmTap.start();
        final whisperLaunchStarted = Completer<void>();
        final releaseWhisperLaunch = Completer<void>();
        final env = await _boot(
          tap: tap,
          profile: _localProfile(
            modelId: 'qwen3-asr-0.6b-8bit',
            extraOptions: const <String, Object?>{
              AsrLocalEngineOptions.optionOfflineModelId:
                  'whisper-large-v3-asr-8bit',
            },
          ),
          onEngineLaunch: (index, args) async {
            if (_argValue(args, '--model') ==
                '/tmp/d3200-fake-model/whisper-large-v3') {
              if (!whisperLaunchStarted.isCompleted) {
                whisperLaunchStarted.complete();
              }
              await releaseWhisperLaunch.future;
            }
          },
          tailDrain: Duration.zero,
          finalTimeout: const Duration(seconds: 5),
        );
        addTearDown(env.dispose);
        env.fakeModel!.enforceReadyIds = true;
        env.fakeModel!.markReady(
          'qwen3-asr-0.6b-8bit',
          path: '/tmp/d3200-fake-model/qwen-0.6b',
        );
        env.fakeModel!.markReady(
          'whisper-large-v3-asr-8bit',
          path: '/tmp/d3200-fake-model/whisper-large-v3',
        );
        env.server.transcriptionText = (_) => '回退主模型离线成功';
        await env.service.loadSettings();
        env.service.startLocalEngineOnDemand();

        // Start offline open on Whisper; pause it mid-launch.
        final offlineOpenFuture = env.service.openLocalTranscription();
        await whisperLaunchStarted.future;

        // Live take starts and claims the engine on primaryModelId (superseding
        // the pending Whisper cold-start).
        env.service.startTake(1004, fileId: 1004);
        await tap.waitForClients(1);
        releaseWhisperLaunch.complete();

        final open = await offlineOpenFuture;
        expect(
          open.isReady,
          isTrue,
          reason: 'superseded offline open must retry once against primaryModelId',
        );
        final text = await open.client!.upload(
          buildWav16k(buildAsrTestPcm16k()),
        );
        expect(text, '回退主模型离线成功');
        expect(
          _argValue(env.rig!.launches.last, '--model'),
          '/tmp/d3200-fake-model/qwen-0.6b',
        );

        env.service.stopTake(1004);
        await waitUntil(() => !env.engine.keepReadyDuringRecording);
      },
    );

    test(
      'Item 4b: live take waits up to inFlightSwitchGrace for active offline request, or preempts cleanly as cancelled when grace expires',
      () async {
        // Part 1: Offline finishes within inFlightSwitchGrace -> succeeds cleanly
        // before helper switches to live model.
        final tap1 = await FakePcmTap.start();
        final env1 = await _boot(
          tap: tap1,
          inFlightSwitchGrace: const Duration(milliseconds: 500),
          profile: _localProfile(
            modelId: 'qwen3-asr-0.6b-8bit',
            extraOptions: const <String, Object?>{
              AsrLocalEngineOptions.optionOfflineModelId:
                  'whisper-large-v3-asr-8bit',
            },
          ),
          tailDrain: Duration.zero,
          finalTimeout: const Duration(seconds: 5),
        );
        addTearDown(env1.dispose);
        env1.fakeModel!.enforceReadyIds = true;
        env1.fakeModel!.markReady(
          'qwen3-asr-0.6b-8bit',
          path: '/tmp/d3200-fake-model/qwen-0.6b',
        );
        env1.fakeModel!.markReady(
          'whisper-large-v3-asr-8bit',
          path: '/tmp/d3200-fake-model/whisper-large-v3',
        );
        final offlineHit = Completer<void>();
        final releaseOffline = Completer<void>();
        env1.server.transcriptionGate = (upload) async {
          if (upload.headers['x-d3200-priority']?.contains('offline') == true) {
            if (!offlineHit.isCompleted) offlineHit.complete();
            await releaseOffline.future;
          }
        };
        env1.server.transcriptionText = (_) => '宽限期内完成';
        await env1.service.loadSettings();
        env1.service.startLocalEngineOnDemand();

        final open1 = await env1.service.openLocalTranscription();
        expect(open1.isReady, isTrue);
        final offlineFuture = open1.client!.transcribePcm16k(
          pcm16(2000, sampleRate: 16000),
          AsrLocalPcmCallbacks(
            onProgress: (_) {},
            isCancelled: () => false,
            verifyUnchanged: () async {},
            onNotice: (_) {},
          ),
        );
        await offlineHit.future;
        expect(env1.engine.inFlightRequests, 1);

        // Live take starts while Whisper offline request is in flight.
        env1.service.startTake(1005, fileId: 1005);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        // Still waiting inside grace window: Whisper process not killed yet.
        expect(env1.rig!.processes.first.kills, isEmpty);

        // Release offline response within grace -> succeeds cleanly, then live switches!
        releaseOffline.complete();
        expect(await offlineFuture, '宽限期内完成');
        await waitUntil(
          () => env1.rig!.launches.length == 2,
          reason: 'helper switches to live primary model after offline drains',
        );
        expect(
          _argValue(env1.rig!.launches.last, '--model'),
          '/tmp/d3200-fake-model/qwen-0.6b',
        );
        env1.service.stopTake(1005);
        await waitUntil(() => !env1.engine.keepReadyDuringRecording);

        // Part 2: Offline exceeds short inFlightSwitchGrace -> preempted cleanly
        // as AsrRequestCancelledException (NOT error) before killing helper.
        final tap2 = await FakePcmTap.start();
        final env2 = await _boot(
          tap: tap2,
          inFlightSwitchGrace: const Duration(milliseconds: 60),
          profile: _localProfile(
            modelId: 'qwen3-asr-0.6b-8bit',
            extraOptions: const <String, Object?>{
              AsrLocalEngineOptions.optionOfflineModelId:
                  'whisper-large-v3-asr-8bit',
            },
          ),
          tailDrain: Duration.zero,
          finalTimeout: const Duration(seconds: 5),
        );
        addTearDown(env2.dispose);
        env2.fakeModel!.enforceReadyIds = true;
        env2.fakeModel!.markReady(
          'qwen3-asr-0.6b-8bit',
          path: '/tmp/d3200-fake-model/qwen-0.6b',
        );
        env2.fakeModel!.markReady(
          'whisper-large-v3-asr-8bit',
          path: '/tmp/d3200-fake-model/whisper-large-v3',
        );
        final stalledHit = Completer<void>();
        final releaseStalled = Completer<void>();
        addTearDown(() {
          if (!releaseStalled.isCompleted) releaseStalled.complete();
        });
        env2.server.transcriptionGate = (upload) async {
          if (upload.headers['x-d3200-priority']?.contains('offline') == true) {
            if (!stalledHit.isCompleted) stalledHit.complete();
            await releaseStalled.future;
          }
        };
        await env2.service.loadSettings();
        env2.service.startLocalEngineOnDemand();

        final open2 = await env2.service.openLocalTranscription();
        expect(open2.isReady, isTrue);
        final stalledFuture = open2.client!.transcribePcm16k(
          pcm16(2000, sampleRate: 16000),
          AsrLocalPcmCallbacks(
            onProgress: (_) {},
            isCancelled: () => false,
            verifyUnchanged: () async {},
            onNotice: (_) {},
          ),
        );
        await stalledHit.future;
        env2.service.startTake(1006, fileId: 1006);

        await expectLater(
          stalledFuture,
          throwsA(isA<AsrRequestCancelledException>()),
        );
        await waitUntil(
          () => env2.rig!.launches.length == 2,
          reason: 'helper switches cleanly to primaryModelId after preemption',
        );
        env2.service.stopTake(1006);
        await waitUntil(() => !env2.engine.keepReadyDuringRecording);
      },
    );

    test(
      'Item 6: setAsrEnabled(true) for local MLX fails closed when model missing and spawns once with idle=0 when live recording active',
      () async {
        // 1) Missing model -> fails closed without launching pcm2text.
        final missingEnv = await _boot(modelReady: false);
        addTearDown(missingEnv.dispose);
        final bleMissing = _MinimalBle();
        final cMissing = RecorderController(
          ble: bleMissing,
          loadPersistedState: false,
          asrService: missingEnv.service,
          persistedDeviceLoader: () async =>
              (bound: false, device: null, info: null),
          audioProfileSink: (_) async {},
          opusSampleProbe: (_) async => OpusSampleVerdict.ok,
        );
        addTearDown(cMissing.dispose);
        await cMissing.loadAsrProfiles();

        await cMissing.setAsrEnabled(true);
        expect(cMissing.asrEnabled, isFalse);
        expect(
          missingEnv.rig!.launches,
          isEmpty,
          reason: 'must fail closed without spawning helper when model missing',
        );

        // 2) Ready model + active live recording -> single spawn with --idle-timeout 0.
        final tap = await FakePcmTap.start();
        final readyEnv = await _boot(
          tap: tap,
          modelReady: true,
          tailDrain: Duration.zero,
          finalTimeout: const Duration(seconds: 5),
        );
        addTearDown(readyEnv.dispose);
        final bleReady = _MinimalBle();
        final cReady = RecorderController(
          ble: bleReady,
          loadPersistedState: false,
          asrService: readyEnv.service,
          persistedDeviceLoader: () async =>
              (bound: false, device: null, info: null),
          audioProfileSink: (_) async {},
          opusSampleProbe: (_) async => OpusSampleVerdict.ok,
        );
        addTearDown(cReady.dispose);
        await cReady.loadAsrProfiles();
        cReady
          ..connected = true
          ..encryptReady = true;
        expect(await cReady.startRecord(), isTrue);
        expect(cReady.recording, isTrue);

        await cReady.setAsrEnabled(true);
        expect(cReady.asrEnabled, isTrue);
        await tap.waitForClients(1);
        await waitUntil(
          () => readyEnv.service.health.value == AsrServiceHealth.ready,
          reason: 'local engine ready for live take',
        );
        expect(
          readyEnv.rig!.launches,
          hasLength(1),
          reason: 'must spawn pcm2text ONCE, never double-spawn 120 then 0',
        );
        expect(
          _argValue(readyEnv.rig!.launches.single, '--idle-timeout'),
          '0',
          reason: 'live take spawn uses --idle-timeout 0 directly',
        );
        await cReady.setAsrEnabled(false);
      },
    );

    test(
      'Item 14: editing non-launch local options (context / offlineModelId / downloadSource) mid-recording updates in-place without aborting live session',
      () async {
        final tap = await FakePcmTap.start();
        final env = await _boot(
          tap: tap,
          profile: _localProfile(
            modelId: 'qwen3-asr-0.6b-8bit',
            extraOptions: const <String, Object?>{
              AsrLocalEngineOptions.optionContext: '初始热词',
            },
          ),
          tailDrain: Duration.zero,
          finalTimeout: const Duration(seconds: 5),
        );
        addTearDown(env.dispose);
        env.server.transcriptionText = (_) => '实时文本';
        await env.service.loadSettings();
        env.service.startLocalEngineOnDemand();

        env.service.startTake(1014, fileId: 1014);
        await tap.waitForClients(1);
        await waitUntil(
          () => env.service.health.value == AsrServiceHealth.ready,
          reason: 'live take ready',
        );
        expect(env.rig!.launches, hasLength(1));

        // Edit non-launch options mid-recording.
        final edited = env.service.activeProfile!.copyWith(
          options: const <String, Object?>{
            AsrLocalEngineOptions.optionEngine:
                AsrLocalEngineOptions.enginePcm2text,
            AsrLocalEngineOptions.optionModelId: 'qwen3-asr-0.6b-8bit',
            AsrLocalEngineOptions.optionIdleTimeoutSeconds:
                AsrLocalEngineOptions.defaultIdleTimeoutSeconds,
            AsrLocalEngineOptions.optionContext: '更新后的热词',
            AsrLocalEngineOptions.optionOfflineModelId: 'qwen3-asr-1.7b-8bit',
            AsrLocalEngineOptions.optionDownloadSource: 'modelscope',
          },
        );
        final saved = await env.service.saveProfile(profile: edited);
        expect(saved.ok, isTrue);
        expect(
          env.rig!.launches,
          hasLength(1),
          reason: 'non-launch edit must NOT restart pcm2text',
        );
        expect(env.rig!.processes.single.kills, isEmpty);
        expect(env.engine.keepReadyDuringRecording, isTrue);

        // Next speech segment uses updated context without losing the session.
        final finalFuture = env.service.events
            .firstWhere((e) => e.isFinal && e.takeToken == 1014)
            .timeout(const Duration(seconds: 5));
        await tap.write(_speechPcm());
        await tap.drainAndWaitForReconnect();
        env.service.stopTake(1014);
        final finalEvent = await finalFuture;
        expect(finalEvent.text, '实时文本');
        expect(env.rig!.launches, hasLength(1));
        expect(
          env.server.inferenceBatches.last.fields['context'],
          '更新后的热词',
        );
      },
    );

    test(
      'Item 15 (partial notice end-to-end): transcribeLocalExports propagates partialNoticeCount and firstNotice from multi-chunk local MLX failure',
      () async {
        final appRoot = await installAppTestRoot('anker_item15_partial_');
        addTearDown(() => removeAppTestRoot(appRoot));
        await appRoot.exportsDir.create(recursive: true);
        final env = await _boot(
          retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
          localEngineWholeFileMaxBytes: 32000,
          profile: _localProfile(chunkSeconds: 30),
        );
        addTearDown(env.dispose);
        var chunkIndex = 0;
        env.server.transcriptionStatusFor = (_) => ++chunkIndex == 1 ? 200 : 500;
        env.server.transcriptionText = (_) => '首块成功文本';

        final wavPath = p.join(appRoot.exportsDir.path, '9501_partial.wav');
        await File(wavPath).writeAsBytes(
          buildWav16k(pcm16(35000, sampleRate: 16000)),
          flush: true,
        );

        final c = RecorderController(
          ble: _MinimalBle(),
          loadPersistedState: false,
          asrService: env.service,
          persistedDeviceLoader: () async =>
              (bound: false, device: null, info: null),
          audioProfileSink: (_) async {},
          opusSampleProbe: (_) async => OpusSampleVerdict.ok,
        );
        addTearDown(c.dispose);
        await c.loadAsrProfiles();
        c.exportedPaths = [wavPath];
        c.localPathsByFileId[9501] = wavPath;

        final outcome = await c.transcribeLocalExports([wavPath]);
        expect(outcome.transcribed, 1);
        expect(outcome.unpersisted, 0);
        expect(outcome.failed, isEmpty);
        expect(outcome.partialNoticeCount, 1);
        expect(outcome.firstNotice, isNotNull);
        expect(outcome.firstNotice, isNotEmpty);
      },
    );
  });
}

class _MinimalBle extends FakeBleServiceBase {
  _MinimalBle() : super(connectedFlag: true);

  @override
  Future<void> writeCommand(List<int> frame) async {
    final getInfo = DeviceCommands.getDeviceInfo();
    if (frame.length == getInfo.length) {
      var same = true;
      for (var i = 0; i < frame.length; i++) {
        if (frame[i] != getInfo[i]) {
          same = false;
          break;
        }
      }
      if (same) {
        Timer.run(() {
          if (packetController.isClosed) return;
          final raw = Uint8List(66);
          raw[10] = 8;
          raw[59] = 0; // idle
          packetController.add(
            DecodedPacket(
              raw: raw,
              statusByte: 1,
              cmdType: RxCmd.deviceInfoType,
              cmdId: RxCmd.deviceInfoId,
              payload: Uint8List(0),
            ),
          );
        });
      }
    }
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}
