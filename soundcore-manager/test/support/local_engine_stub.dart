// Shared local-engine test support.
//
// Offline: no helper process is spawned, no model files are read, and every
// socket stays on loopback port 0 (FakeAsrServer, FakePcmTap). The engine is
// an in-memory TranscriptionEngineService subclass that reports the fake
// server endpoint.
//
// Holding the engine "not ready": give [LocalEngineStub.readyGate] (or the
// `readyGate` constructor argument) a future and complete it when the engine
// should become ready; set [LocalEngineStub.failure] first to make
// `ensureReady` throw instead. `ensureReadyCalls`, `launches`,
// `keepReadyCalls`, `stopCalls`, `releaseNowCalls` and `trackRequestCalls`
// record what the service asked the engine to do.
import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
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
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'asr_fakes.dart';

/// [TranscriptionModelStore] whose every catalog model reports ready.
///
/// `readyDirectory` returns a synthetic path (no files are read); the fake
/// engine never inspects the directory.
class LocalEngineModelStore extends TranscriptionModelStore {
  LocalEngineModelStore({String? readyPath})
    : readyPath = readyPath ?? '/tmp/d3200-local-engine-stub/model';

  final String readyPath;
  final List<String> readyDirectoryRequests = <String>[];
  int refreshCount = 0;

  @override
  Future<void> refresh() async {
    refreshCount++;
  }

  @override
  TranscriptionModelState stateFor(String modelId) {
    final model = TranscriptionModelCatalog.byId(modelId);
    final bytes = model?.bytes ?? 0;
    return TranscriptionModelState(
      modelId: modelId,
      status: TranscriptionModelStatus.ready,
      downloadedBytes: bytes,
      totalBytes: bytes,
    );
  }

  @override
  TranscriptionModelState stateOf(TranscriptionModel model) =>
      stateFor(model.id);

  @override
  bool isReady(String modelId) => true;

  @override
  Future<Directory?> readyDirectory(TranscriptionModel model) async {
    readyDirectoryRequests.add(model.id);
    return Directory(readyPath);
  }
}

/// In-memory [TranscriptionEngineService]: no process, no model files.
///
/// `ensureReady` awaits [readyGate] when set, throws [failure] when set, and
/// otherwise resolves to [baseUrl] with [token]. Concurrent calls share one
/// start attempt; a settled ready engine reuses its endpoint until [stop] or
/// [releaseNow] resets it. The optional gate/failure hooks are how a test
/// holds the engine not-ready and releases it on demand.
class LocalEngineStub extends TranscriptionEngineService {
  LocalEngineStub({
    required this.baseUrl,
    this.token = defaultToken,
    this.readyGate,
    this.failure,
    void Function(String message)? logSink,
  }) : super.forTesting(logSink: logSink ?? _ignoreLog);

  /// Builds a stub pointing at a loopback [FakeAsrServer].
  factory LocalEngineStub.forServer(
    FakeAsrServer server, {
    String token = defaultToken,
    Future<void>? readyGate,
    Object? failure,
    void Function(String message)? logSink,
  }) => LocalEngineStub(
    baseUrl: Uri.parse(server.baseUrl),
    token: token,
    readyGate: readyGate,
    failure: failure,
    logSink: logSink,
  );

  static const String defaultToken =
      'local-engine-stub-token-0123456789abcdef';

  static void _ignoreLog(String message) {}

  final Uri baseUrl;
  final String token;

  /// Optional gate awaited before the engine reports ready. Complete it (or
  /// replace it with a completed future) to release a held engine.
  Future<void>? readyGate;

  /// Optional error thrown after [readyGate] resolves. Use a
  /// [TranscriptionEngineException] to exercise ARB-key error mapping.
  Object? failure;

  /// Stub-owned engine health. Starts `stopped`, moves to `starting` while a
  /// start waits on [readyGate], then `ready` or `failed`.
  @override
  final ValueNotifier<TranscriptionEngineHealth> health =
      ValueNotifier<TranscriptionEngineHealth>(
        const TranscriptionEngineHealth(
          state: TranscriptionEngineState.stopped,
        ),
      );

  int ensureReadyCalls = 0;
  final List<
    ({
      String modelId,
      String modelPath,
      String language,
      int idleTimeoutSeconds,
    })
  >
  ensureReadyRequests =
      <
        ({
          String modelId,
          String modelPath,
          String language,
          int idleTimeoutSeconds,
        })
      >[];
  final List<bool> keepReadyCalls = <bool>[];
  final List<String> launches = <String>[];
  int trackRequestCalls = 0;
  int releaseNowCalls = 0;
  int stopCalls = 0;
  int disposeCalls = 0;

  bool _ready = false;
  bool _keepReady = false;
  int _inFlight = 0;
  Future<TranscriptionEngineEndpoint>? _start;

  @override
  bool get keepReadyDuringRecording => _keepReady;

  @override
  int get inFlightRequests => _inFlight;

  @override
  Future<TranscriptionEngineEndpoint> ensureReady({
    required String modelId,
    required String modelPath,
    String language = 'auto',
    int idleTimeoutSeconds = 120,
    String? context,
    int? maxSeconds,
  }) {
    ensureReadyCalls++;
    ensureReadyRequests.add((
      modelId: modelId,
      modelPath: modelPath,
      language: language,
      idleTimeoutSeconds: idleTimeoutSeconds,
    ));
    final pendingStart = _start;
    if (pendingStart != null) return pendingStart;
    if (_ready) {
      return Future<TranscriptionEngineEndpoint>.value(
        TranscriptionEngineEndpoint(baseUrl: baseUrl, token: token),
      );
    }
    return _startOnce(modelId);
  }

  Future<TranscriptionEngineEndpoint> _startOnce(String modelId) {
    final completer = Completer<TranscriptionEngineEndpoint>();
    final future = completer.future;
    _start = future;
    launches.add(modelId);
    health.value = const TranscriptionEngineHealth(
      state: TranscriptionEngineState.starting,
    );
    unawaited(_finishStart(completer, future));
    return future;
  }

  Future<void> _finishStart(
    Completer<TranscriptionEngineEndpoint> completer,
    Future<TranscriptionEngineEndpoint> future,
  ) async {
    try {
      final gate = readyGate;
      if (gate != null) await gate;
      final error = failure;
      if (error != null) throw error;
      _ready = true;
      health.value = TranscriptionEngineHealth(
        state: TranscriptionEngineState.ready,
        port: baseUrl.hasPort ? baseUrl.port : null,
      );
      if (!completer.isCompleted) {
        completer.complete(
          TranscriptionEngineEndpoint(baseUrl: baseUrl, token: token),
        );
      }
    } catch (error, stack) {
      _ready = false;
      final engineError = error is TranscriptionEngineException ? error : null;
      health.value = TranscriptionEngineHealth(
        state: TranscriptionEngineState.failed,
        reason: engineError?.reason ?? 'engine-failed',
        nextStep: engineError?.nextStep,
      );
      if (!completer.isCompleted) completer.completeError(error, stack);
    } finally {
      if (identical(_start, future)) _start = null;
    }
  }

  @override
  Future<T> trackRequest<T>(
    Future<T> Function() action, {
    VoidCallback? onPreempt,
  }) async {
    trackRequestCalls++;
    _inFlight++;
    try {
      return await action();
    } finally {
      _inFlight--;
    }
  }

  @override
  void setKeepReadyDuringRecording(bool keep) {
    _keepReady = keep;
    keepReadyCalls.add(keep);
  }

  @override
  Future<void> releaseNow() async {
    releaseNowCalls++;
    _resetToStopped();
  }

  @override
  Future<void> stop({Duration grace = const Duration(milliseconds: 300)}) async {
    stopCalls++;
    _resetToStopped();
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
    _resetToStopped();
  }

  void _resetToStopped() {
    _ready = false;
    if (health.value.state != TranscriptionEngineState.stopped) {
      health.value = const TranscriptionEngineHealth(
        state: TranscriptionEngineState.stopped,
      );
    }
  }
}

/// Profile shaped like the built-in local transcription engine profile.
AsrProfile localEngineTestProfile({
  String id = AsrLocalEngineOptions.profileId,
  String? modelId = TranscriptionModelCatalog.defaultModelId,
  String language = '',
  int chunkSeconds = AsrSettings.defaultChunkSeconds,
  Map<String, Object?> extraOptions = const <String, Object?>{},
}) {
  final options = <String, Object?>{
    AsrLocalEngineOptions.optionEngine: AsrLocalEngineOptions.enginePcm2text,
    AsrLocalEngineOptions.optionIdleTimeoutSeconds:
        AsrLocalEngineOptions.defaultIdleTimeoutSeconds,
    ...extraOptions,
  };
  if (modelId != null) {
    options[AsrLocalEngineOptions.optionModelId] = modelId;
  }
  return AsrProfile(
    id: id,
    label: 'Local engine',
    provider: AsrProviderIds.inference,
    mode: AsrMode.batch,
    language: language,
    chunkSeconds: chunkSeconds,
    options: options,
  );
}

/// Plain batch-mode inference profile pointing at [baseUrl].
AsrProfile plainInferenceTestProfile(
  String baseUrl, {
  String id = 'p_infer01',
  String language = 'zh',
  int chunkSeconds = AsrSettings.defaultChunkSeconds,
}) => AsrProfile(
  id: id,
  label: 'Plain inference',
  provider: AsrProviderIds.inference,
  baseUrl: baseUrl,
  model: 'ignored-model',
  language: language,
  mode: AsrMode.batch,
  chunkSeconds: chunkSeconds,
);

/// Self-contained offline environment around an [AsrService] whose local
/// engine is a [LocalEngineStub] talking to a loopback [FakeAsrServer].
///
/// Everything lives inside a per-boot temporary directory and is released by
/// [dispose].
class LocalEngineHarness {
  LocalEngineHarness._({
    required this.tempDir,
    required this.server,
    required this.tap,
    required this.stub,
    required this.modelStore,
    required this.profileStore,
    required this.memory,
    required this.service,
    required this.logs,
    required this.profileFile,
    required this.localEngineStopWaitTimeout,
  });

  final Directory tempDir;
  final FakeAsrServer server;
  final FakePcmTap tap;
  final LocalEngineStub stub;
  final LocalEngineModelStore modelStore;
  final AsrProfileStore profileStore;
  final MemoryAsrSecretBundleStore memory;
  final AsrService service;
  final List<String> logs;
  final File profileFile;

  /// Optional stop-wait budget forwarded to the additive
  /// `AsrService.forTesting(localEngineStopWaitTimeout: ...)` parameter.
  ///
  /// The named argument is applied through `Function.apply`; while
  /// `AsrService.forTesting` does not declare the parameter the harness
  /// retries without it, so the same test body still runs against the
  /// service defaults.
  final Duration? localEngineStopWaitTimeout;

  static Future<LocalEngineHarness> boot({
    AsrProfile? profile,
    FakeAsrServer? server,
    FakePcmTap? tap,
    Future<void>? readyGate,
    Object? ensureReadyFailure,
    Duration localEngineReadyTimeout = AsrService.defaultLocalEngineReadyTimeout,
    Duration? localEngineStopWaitTimeout,
    Duration tailDrain = Duration.zero,
    Duration finalTimeout = const Duration(seconds: 5),
    AsrRetryPolicy retryPolicy = const AsrRetryPolicy(maxAttempts: 1),
    int localEngineWholeFileMaxBytes =
        AsrService.defaultLocalEngineWholeFileMaxBytes,
    AsrHttpClient? httpClient,
  }) async {
    final tempDir = await Directory.systemTemp.createTemp(
      'anker_local_engine_stub_',
    );
    AsrSecretSaveJournal.debugFileOverride = File(
      p.join(tempDir.path, 'asr_secret_save.json'),
    );
    final fakeServer = server ?? await FakeAsrServer.start();
    final pcmTap = tap ?? await FakePcmTap.start();
    final profileFile = File(p.join(tempDir.path, 'asr_profiles.json'));
    final store = AsrProfileStore(
      fileResolver: () async => profileFile,
      legacyFileResolver: () async =>
          File(p.join(tempDir.path, 'asr_settings.json')),
    );
    final memory = MemoryAsrSecretBundleStore();
    final activeProfile = profile ?? localEngineTestProfile();
    await store.save(
      AsrProfilesDocument(
        activeProfileId: activeProfile.id,
        profiles: <AsrProfile>[activeProfile],
      ),
    );
    final modelStore = LocalEngineModelStore(
      readyPath: p.join(tempDir.path, 'models'),
    );
    final stub = LocalEngineStub.forServer(
      fakeServer,
      readyGate: readyGate,
      failure: ensureReadyFailure,
    );
    final logs = <String>[];
    final journal = const AsrSecretSaveJournal();
    final service = _createHarnessService(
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
      pcmPort: pcmTap.port,
      tailDrain: tailDrain,
      finalTimeout: finalTimeout,
      retryPolicy: retryPolicy,
      logSink: logs.add,
      transcriptionEngineService: stub,
      transcriptionModelStore: modelStore,
      localEngineReadyTimeout: localEngineReadyTimeout,
      localEngineWholeFileMaxBytes: localEngineWholeFileMaxBytes,
      httpClient: httpClient,
      localEngineStopWaitTimeout: localEngineStopWaitTimeout,
    );
    return LocalEngineHarness._(
      tempDir: tempDir,
      server: fakeServer,
      tap: pcmTap,
      stub: stub,
      modelStore: modelStore,
      profileStore: store,
      memory: memory,
      service: service,
      logs: logs,
      profileFile: profileFile,
      localEngineStopWaitTimeout: localEngineStopWaitTimeout,
    );
  }

  Future<void> dispose() async {
    await service.dispose();
    await stub.dispose();
    await tap.close();
    await server.close();
    await AsrProfileStore.debugDrainPendingWrites();
    AsrSecretSaveJournal.debugFileOverride = null;
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  }
}

/// Builds the harness [AsrService] with named arguments applied through
/// `Function.apply`, so the additive `localEngineStopWaitTimeout` parameter
/// can be forwarded whether or not `AsrService.forTesting` declares it yet.
///
/// When the constructor rejects that one name (`NoSuchMethodError` naming it)
/// the harness retries without it and the service keeps its default budget.
AsrService _createHarnessService({
  required AsrSettingsLoader settingsLoader,
  required AsrSettingsSaver settingsSaver,
  required AsrSecretStore secretStore,
  required AsrProfileStore profileStore,
  required AsrProfileTransaction profileTransaction,
  required AsrSecretBundleStore profileSecretStore,
  required AsrSecretSaveJournal saveJournal,
  required int pcmPort,
  required Duration tailDrain,
  required Duration finalTimeout,
  required AsrRetryPolicy retryPolicy,
  required void Function(String message) logSink,
  required TranscriptionEngineService transcriptionEngineService,
  required TranscriptionModelStore transcriptionModelStore,
  required Duration localEngineReadyTimeout,
  required int localEngineWholeFileMaxBytes,
  required AsrHttpClient? httpClient,
  required Duration? localEngineStopWaitTimeout,
}) {
  final args = <Symbol, Object?>{
    #settingsLoader: settingsLoader,
    #settingsSaver: settingsSaver,
    #secretStore: secretStore,
    #profileStore: profileStore,
    #profileTransaction: profileTransaction,
    #profileSecretStore: profileSecretStore,
    #saveJournal: saveJournal,
    #pcmPort: pcmPort,
    #tailDrain: tailDrain,
    #finalTimeout: finalTimeout,
    #retryPolicy: retryPolicy,
    #logSink: logSink,
    #transcriptionEngineService: transcriptionEngineService,
    #transcriptionModelStore: transcriptionModelStore,
    #localEngineReadyTimeout: localEngineReadyTimeout,
    #localEngineWholeFileMaxBytes: localEngineWholeFileMaxBytes,
    #httpClient: httpClient,
  };
  if (localEngineStopWaitTimeout != null) {
    args[#localEngineStopWaitTimeout] = localEngineStopWaitTimeout;
  }
  try {
    return Function.apply(AsrService.forTesting, const <Object?>[], args)
        as AsrService;
  } on NoSuchMethodError catch (error) {
    if (localEngineStopWaitTimeout == null ||
        !'$error'.contains('localEngineStopWaitTimeout')) {
      rethrow;
    }
    args.remove(#localEngineStopWaitTimeout);
    return Function.apply(
          AsrService.forTesting,
          const <Object?>[],
          args,
        )
        as AsrService;
  }
}
