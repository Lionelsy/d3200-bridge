// Local engine bounded preemption.
//
// The control case runs one offline local-engine transcription with no live
// take and expects it to complete with a single helper launch. The preemption
// case gates the offline request in flight, starts a live take so the engine
// preempts the offline run, and expects a cancellation outcome with no error
// event while the helper is not restarted mid-stream. The offline request
// must also use the streaming body seam.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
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
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/asr_profile_transaction.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';
import '../support/fake_ble_service_base.dart';

const String _testToken = 'local-engine-test-token-0123456789abcdef';
const String _fakeModelDirectory = '/tmp/d3200-fake-model/model';
const String _localProfileId = AsrLocalEngineOptions.profileId;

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


class _SeamRecord {
  const _SeamRecord({
    required this.bodyBytesLength,
    required this.contentLength,
    required this.hasStreamingBody,
    required this.streamingContentLength,
  });

  final int bodyBytesLength;
  final int contentLength;
  final bool hasStreamingBody;
  final int? streamingContentLength;
}

/// [AsrHttpClient] that records the request shape and forwards to the base
/// implementation, which owns any streaming body.
class _SeamRecordingHttpClient extends AsrHttpClient {
  final List<_SeamRecord> records = <_SeamRecord>[];

  @override
  Future<AsrHttpResult> send(
    AsrBatchRequest request, {
    Duration timeout = const Duration(seconds: 15),
    Duration? inactivityTimeout,
    AsrRequestAbort? abort,
  }) {
    Object? streamingBody;
    try {
      streamingBody = (request as dynamic).streamingBody;
    } catch (_) {
      streamingBody = null;
    }
    int? streamingContentLength;
    if (streamingBody != null) {
      try {
        streamingContentLength =
            (streamingBody as dynamic).contentLength as int;
      } catch (_) {}
    }
    records.add(
      _SeamRecord(
        bodyBytesLength: request.bodyBytes.length,
        contentLength: request.contentLength,
        hasStreamingBody: streamingBody != null,
        streamingContentLength: streamingContentLength,
      ),
    );
    return super.send(
      request,
      timeout: timeout,
      inactivityTimeout: inactivityTimeout,
      abort: abort,
    );
  }
}

RecorderController _controller(AsrService asr) {
  final controller = RecorderController(
    ble: _MinimalBle(),
    loadPersistedState: false,
    asrService: asr,
    persistedDeviceLoader: () async => (bound: false, device: null, info: null),
    audioProfileSink: (_) async {},
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
  );
  addTearDown(controller.dispose);
  return controller;
}

/// Writes a minimal 16 kHz mono PCM16 WAV in small pieces.
Future<void> _writeShortWav(String path, Uint8List pcm16k) async {
  final header = ByteData(44);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      header.setUint8(offset + i, value.codeUnitAt(i));
    }
  }

  final dataBytes = pcm16k.length;
  ascii(0, 'RIFF');
  header.setUint32(4, 36 + dataBytes, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little);
  header.setUint16(22, 1, Endian.little);
  header.setUint32(24, 16000, Endian.little);
  header.setUint32(28, 32000, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  header.setUint32(40, dataBytes, Endian.little);
  final sink = await File(path).open(mode: FileMode.write);
  try {
    await sink.writeFrom(header.buffer.asUint8List());
    await sink.writeFrom(pcm16k);
  } finally {
    await sink.close();
  }
}

const String _liveModelId = 'qwen3-asr-0.6b-8bit';
const String _offlineModelId = 'whisper-large-v3-asr-8bit';

AsrProfile _preemptProfile() => _localProfile(
  modelId: _liveModelId,
  extraOptions: const <String, Object?>{
    AsrLocalEngineOptions.optionOfflineModelId: _offlineModelId,
  },
);

void _markBothModelsReady(_ServiceEnv env) {
  env.fakeModel!.enforceReadyIds = true;
  env.fakeModel!.markReady(
    _liveModelId,
    path: '/tmp/d3200-fake-model/qwen-0.6b',
  );
  env.fakeModel!.markReady(
    _offlineModelId,
    path: '/tmp/d3200-fake-model/whisper-v3',
  );
}

late AppTestRoot _root;

Future<void> _resetLocalState() async {
  final transcripts = _root.transcriptsFile;
  if (transcripts.existsSync()) transcripts.deleteSync();
  final temporary = File('${transcripts.path}.tmp');
  if (temporary.existsSync()) temporary.deleteSync();
  if (_root.exportsDir.existsSync()) {
    _root.exportsDir.deleteSync(recursive: true);
  }
  await _root.exportsDir.create(recursive: true);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_preemption_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(_resetLocalState);

  test('offline local-engine transcription completes with one launch and no kill when not preempted', () async {
    final env = await _boot(
      profile: _preemptProfile(),
      tailDrain: Duration.zero,
      finalTimeout: const Duration(seconds: 5),
    );
    addTearDown(env.dispose);
    _markBothModelsReady(env);
    env.server.transcriptionText = (_) => 'offline control text';
    final controller = _controller(env.service);
    await controller.loadAsrProfiles();
    const id = 9710;
    final path = p.join(_root.exportsDir.path, '${id}_control.wav');
    await _writeShortWav(path, pcm16(2000, sampleRate: 16000));
    env.service.startLocalEngineOnDemand();
    final events = <AsrEvent>[];
    final sub = env.service.events.listen(events.add);
    addTearDown(sub.cancel);

    final outcome = await controller
        .transcribeLocalExport(path)
        .timeout(const Duration(seconds: 10));
    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, 'offline control text');
    expect(controller.transcriptsByFileId[id], 'offline control text');
    expect(controller.transcriptsByPath[path], 'offline control text');
    expect(controller.localTranscription.value, isNull);
    expect(env.rig!.launches, hasLength(1));
    expect(env.rig!.processes, hasLength(1));
    expect(env.rig!.processes.single.kills, isEmpty);
    expect(env.server.inferenceRequests, 1);
    expect(env.engine.inFlightRequests, 0);
    expect(events.where((event) => event.isError), isEmpty);
    expect(events.where((event) => event.isFinal), isEmpty);
  });

  test('live take preempts the gated offline bounded run with no error event and a streaming request', () async {
    final http = _SeamRecordingHttpClient();
    addTearDown(http.close);
    final tap = await FakePcmTap.start();
    final env = await _boot(
      tap: tap,
      httpClient: http,
      inFlightSwitchGrace: const Duration(milliseconds: 60),
      profile: _preemptProfile(),
      tailDrain: Duration.zero,
      finalTimeout: const Duration(seconds: 5),
    );
    addTearDown(env.dispose);
    _markBothModelsReady(env);
    final offlineHit = Completer<void>();
    final releaseOffline = Completer<void>();
    addTearDown(() {
      if (!releaseOffline.isCompleted) releaseOffline.complete();
    });
    env.server.transcriptionGate = (upload) async {
      if (upload.headers['x-d3200-priority']?.contains('offline') == true) {
        if (!offlineHit.isCompleted) offlineHit.complete();
        await releaseOffline.future;
      }
    };
    env.server.transcriptionText = (_) => 'offline text';

    final controller = _controller(env.service);
    await controller.loadAsrProfiles();
    const id = 9711;
    final path = p.join(_root.exportsDir.path, '${id}_preempt.wav');
    await _writeShortWav(path, pcm16(2000, sampleRate: 16000));
    env.service.startLocalEngineOnDemand();
    final events = <AsrEvent>[];
    final sub = env.service.events.listen(events.add);
    addTearDown(sub.cancel);

    final run = controller.transcribeLocalExport(path);
    await offlineHit.future.timeout(const Duration(seconds: 10));
    expect(http.records, hasLength(1));
    final offlineRecord = http.records.single;
    expect(
      env.engine.inFlightRequests,
      1,
      reason: 'the gated offline run must be tracked as in flight',
    );
    expect(env.rig!.launches, hasLength(1));
    expect(env.rig!.processes, hasLength(1));
    expect(
      env.rig!.processes.single.kills,
      isEmpty,
      reason: 'the helper must not be restarted mid-stream',
    );
    expect(env.server.inferenceRequests, 1);

    env.service.startTake(1006, fileId: 1006);
    final outcome = await run.timeout(const Duration(seconds: 10));
    expect(outcome.status, LocalTranscriptionStatus.cancelled);
    expect(outcome.text, isEmpty);
    expect(
      events.where((event) => event.isError),
      isEmpty,
      reason: 'preemption is a cancellation, not an error event',
    );
    expect(events.where((event) => event.isFinal), isEmpty);
    expect(controller.transcriptsByFileId[id], isNull);
    expect(controller.transcriptsByPath[path], isNull);
    expect(controller.transcriptSegmentsByFileId[id], isNull);
    expect(controller.localTranscription.value, isNull);
    expect(env.engine.inFlightRequests, 0);
    await waitUntil(
      () => env.rig!.launches.length == 2,
      timeout: const Duration(seconds: 10),
      reason: 'live take switches the helper to the live model after preemption',
    );
    expect(env.engine.inFlightRequests, 0);
    env.service.stopTake(1006);
    await waitUntil(() => !env.engine.keepReadyDuringRecording);

    final offlineUploads = env.server.inferenceBatches
        .where(
          (upload) =>
              upload.headers['x-d3200-priority']?.contains('offline') == true,
        )
        .toList();
    expect(offlineUploads, hasLength(1));
    final upload = offlineUploads.single;
    expect(upload.headers['transfer-encoding'], isNull);
    expect(upload.fields, const <String, String>{
      'response_format': 'json',
      'timestamps': '1',
    });
    expect(upload.wavBytes.length, 44 + 64000);
    final expectedLength = buildAsrMultipart(
      wavBytes: buildWav16k(pcm16(2000, sampleRate: 16000)),
      fields: const <String, String>{
        'response_format': 'json',
        'timestamps': '1',
      },
      boundary: '----anker-asr-${'0' * 32}',
    ).bodyBytes.length;
    final record = offlineRecord;
    expect(
      record.bodyBytesLength,
      0,
      reason: 'the offline local engine request must stream its multipart body',
    );
    expect(
      record.hasStreamingBody,
      isTrue,
      reason: 'the offline local engine request must carry a streaming body',
    );
    expect(record.contentLength, expectedLength);
    expect(record.streamingContentLength, expectedLength);
  });
}
