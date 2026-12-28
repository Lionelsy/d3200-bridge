// Local engine bounded streaming API.
//
// Exercises the bounded PCM source and streaming request API end to end: client
// capability flags, streaming body/contentLength, fixed-length boundaries and
// multipart parity with the synchronous builder, a five-minute 48 kHz WAV on
// the loopback server, retry reopening, unchanged-source failures, mid-stream
// abort, and chunked segment offsets / notices through the bounded run.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_packaging.dart';
import 'package:anker_recorder/platform/asr_pcm_source.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_secret_bundle_store.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_service/adapters/inference_adapter.dart';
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
import 'package:anker_recorder/state/transcript_store.dart';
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


int _byteAt(int index, int seed) =>
    (index * 29 + seed * 17 + (index >> 5)) & 0xFF;

Uint8List _bytesFromSeed(int length, int seed) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = _byteAt(i, seed);
  }
  return out;
}

Uint8List _wavHeader(int sampleRate, int dataBytes) {
  final header = ByteData(44);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      header.setUint8(offset + i, value.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  header.setUint32(4, 36 + dataBytes, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little);
  header.setUint16(22, 1, Endian.little);
  header.setUint32(24, sampleRate, Endian.little);
  header.setUint32(28, sampleRate * 2, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  header.setUint32(40, dataBytes, Endian.little);
  return header.buffer.asUint8List();
}

/// Writes a 44-byte header plus payload in at most 64 KiB writes.
Future<void> _writeWavIncremental(
  String path, {
  required int sampleRate,
  required int dataBytes,
  required int Function(int index) byteAt,
}) async {
  final sink = await File(path).open(mode: FileMode.write);
  try {
    await sink.writeFrom(_wavHeader(sampleRate, dataBytes));
    var written = 0;
    while (written < dataBytes) {
      final n = math.min(65536, dataBytes - written);
      final chunk = Uint8List(n);
      for (var i = 0; i < n; i++) {
        chunk[i] = byteAt(written + i);
      }
      await sink.writeFrom(chunk);
      written += n;
    }
  } finally {
    await sink.close();
  }
}

bool _bytesEqual(List<int> left, List<int> right) {
  if (left.length != right.length) return false;
  for (var i = 0; i < left.length; i++) {
    if (left[i] != right[i]) return false;
  }
  return true;
}

/// Downsample helper: expected 16 kHz bytes computed from the raw file payload.
Future<Uint8List> _expectedDownsampledFromFile(
  String path,
  int dataBytes,
) async {
  final handle = await File(path).open();
  try {
    await handle.setPosition(44);
    final down = AsrDownsampler48to16();
    final out = BytesBuilder(copy: false);
    var remaining = dataBytes;
    while (remaining > 0) {
      final raw = await handle.read(math.min(65536, remaining));
      if (raw.isEmpty) {
        fail('unexpected short read while reading synthetic WAV payload');
      }
      remaining -= raw.length;
      out.add(down.process(raw));
    }
    return out.takeBytes();
  } finally {
    await handle.close();
  }
}

Future<({List<Uint8List> chunks, Uint8List bytes})> _drainStreamingBody(
  AsrStreamingBody body,
) async {
  final attempt = await body.open();
  final chunks = <Uint8List>[];
  final builder = BytesBuilder(copy: false);
  try {
    while (true) {
      final chunk = await attempt.next();
      if (chunk == null) break;
      final bytes = Uint8List.fromList(chunk);
      chunks.add(bytes);
      builder.add(bytes);
    }
  } finally {
    await attempt.close();
  }
  return (chunks: chunks, bytes: builder.takeBytes());
}

Future<String> _runClientBounded(
  AsrLocalClient client,
  String path, {
  List<TranscriptSegment>? segments,
  List<String>? notices,
  List<double>? fractions,
}) {
  return const LocalTranscriptionService().transcribeBounded(
    path: path,
    run: (file, callbacks) => client.transcribeBounded(
      file,
      AsrLocalPcmCallbacks(
        onProgress: callbacks.onProgress,
        isCancelled: callbacks.isCancelled,
        verifyUnchanged: callbacks.verifyUnchanged,
        onNotice: callbacks.onNotice,
        onSegments: segments == null
            ? null
            : (value) => segments.addAll(value),
      ),
    ),
    onProgress: (uploaded, fraction) => fractions?.add(fraction),
    isCancelled: () => false,
    onNotice: (key) => notices?.add(key),
  );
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

class _ThrowOnOpenBody implements AsrStreamingBody {
  _ThrowOnOpenBody({required this.contentLength, required this.error});

  @override
  final int contentLength;
  final Object error;
  int opens = 0;

  @override
  Future<AsrStreamingBodyAttempt> open() async {
    opens++;
    throw error;
  }
}

class _ThrowOnNextAttempt implements AsrStreamingBodyAttempt {
  _ThrowOnNextAttempt(this._body);

  final _ThrowOnNextBody _body;
  int calls = 0;

  @override
  Future<List<int>?> next() async {
    calls++;
    if (calls == 1) return Uint8List(8);
    throw _body.error;
  }

  @override
  Future<void> close() async {}
}

class _ThrowOnNextBody implements AsrStreamingBody {
  _ThrowOnNextBody({required this.contentLength, required this.error});

  @override
  final int contentLength;
  final Object error;
  int opens = 0;

  @override
  Future<AsrStreamingBodyAttempt> open() async {
    opens++;
    return _ThrowOnNextAttempt(this);
  }
}

class _CountingStreamingBody implements AsrStreamingBody {
  _CountingStreamingBody({required this.contentLength, required this.chunkSize});

  @override
  final int contentLength;
  final int chunkSize;
  int chunksServed = 0;
  int bytesServed = 0;

  @override
  Future<AsrStreamingBodyAttempt> open() async => _CountingAttempt(this);
}

class _CountingAttempt implements AsrStreamingBodyAttempt {
  _CountingAttempt(this._body);

  final _CountingStreamingBody _body;

  @override
  Future<List<int>?> next() async {
    if (_body.bytesServed >= _body.contentLength) return null;
    final n = math.min(
      _body.chunkSize,
      _body.contentLength - _body.bytesServed,
    );
    _body.bytesServed += n;
    _body.chunksServed++;
    return Uint8List(n)..fillRange(0, n, 0x5A);
  }

  @override
  Future<void> close() async {}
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
    _root = await installAppTestRoot('anker_streaming_api_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(_resetLocalState);

  test('supportsBoundedPcm is true for profile clients and false for the legacy client', () async {
    final env = await _boot(retryPolicy: const AsrRetryPolicy(maxAttempts: 1));
    addTearDown(env.dispose);
    final open = await env.service.openLocalTranscription();
    expect(open.isReady, isTrue);
    final client = open.client;
    expect(client, isNotNull);
    expect(client!.supportsWholeFilePcm, isTrue);
    expect(client.supportsBoundedPcm, isTrue);

    final legacy = AsrService.forTesting(
      pcmPort: 0,
      settingsLoader: () async => const AsrSettings(baseUrl: 'http://127.0.0.1:9'),
      secretStore: MemoryAsrSecretStore(),
      httpClient: RecordingHttpClient(),
      logSink: (_) {},
    );
    addTearDown(legacy.dispose);
    await legacy.loadSettings();
    final legacyOpen = await legacy.openLocalTranscription();
    expect(legacyOpen.isReady, isTrue);
    final legacyClient = legacyOpen.client;
    expect(legacyClient, isNotNull);
    expect(legacyClient!.supportsWholeFilePcm, isFalse);
    expect(legacyClient.supportsBoundedPcm, isFalse);
  });

  test('buildStreamingBatch streams exact multipart bytes with a fixed-length boundary and buildBatch parity', () async {
    const sampleRate = 16000;
    const dataBytes = 96000;
    final path = p.join(_root.exportsDir.path, '9301_stream_batch.wav');
    await _writeWavIncremental(
      path,
      sampleRate: sampleRate,
      dataBytes: dataBytes,
      byteAt: (i) => _byteAt(i, 11),
    );
    final pcm = _bytesFromSeed(dataBytes, 11);
    final file = await LocalPcm16File.open(path);
    expect(await file.pcm16Bytes(), dataBytes);
    final profile = _localProfile(
      language: 'zh',
      extraOptions: const <String, Object?>{
        AsrLocalEngineOptions.optionRuntimeRequestContext: 'ctx value',
        AsrLocalEngineOptions.optionLocalEngineToken: 'tok-secret-123',
      },
    );
    const secret = AsrSecretBundle(apiKey: 'sk-stream-secret-123');
    const adapter = AsrInferenceAdapter();
    final sync = adapter.buildBatch(profile, secret, wav16k: buildWav16k(pcm));
    final request = adapter.buildStreamingBatch(
      profile,
      secret,
      file: file,
      wavDataBytes: dataBytes,
      priority: AsrRequestPriority.offline,
    );

    expect(request.method, 'POST');
    expect(request.uri, sync.uri);
    expect(request.uri.toString(), 'http://127.0.0.1:8080/inference');
    expect(request.headers, sync.headers);
    expect(request.headers['Authorization'], 'Bearer sk-stream-secret-123');
    expect(request.headers['X-D3200-Token'], 'tok-secret-123');
    expect(request.headers['X-D3200-Priority'], 'offline');
    expect(request.bodyBytes, isEmpty);
    final body = request.streamingBody;
    expect(body, isNotNull);
    expect(body!.contentLength, request.contentLength);
    final match = RegExp(
      r'^multipart/form-data; boundary=(----anker-asr-[0-9a-fA-F]{32})$',
    ).firstMatch(request.contentType!);
    expect(match, isNotNull, reason: 'fixed-length boundary expected');
    final boundary = match!.group(1)!;
    expect(boundary.length, 46);

    final streamed = await _drainStreamingBody(body);
    expect(streamed.chunks.length, greaterThan(1));
    for (final chunk in streamed.chunks) {
      expect(chunk.length, lessThanOrEqualTo(65536));
      expect(chunk, isNotEmpty);
    }
    const fields = <String, String>{
      'response_format': 'json',
      'language': 'zh',
      'context': 'ctx value',
      'timestamps': '1',
    };
    final expected = buildAsrMultipart(
      wavBytes: buildWav16k(pcm),
      fields: fields,
      boundary: boundary,
    );
    expect(request.contentType, expected.contentType);
    expect(request.contentLength, expected.bodyBytes.length);
    expect(streamed.bytes.length, request.contentLength);
    expect(
      _bytesEqual(streamed.bytes, expected.bodyBytes),
      isTrue,
      reason: 'streamed multipart bytes must equal the synchronous builder',
    );
  });

  test('buildBatchFromMultipart attaches headers on the main isolate and keeps secrets out of the packaged body', () async {
    const dataBytes = 544000;
    final pcm = _bytesFromSeed(dataBytes, 41);
    const boundary = '----anker-asr-0123456789abcdef0123456789abcdef';
    const fields = <String, String>{
      'response_format': 'json',
      'language': 'zh',
      'context': 'ctx value',
      'timestamps': '1',
    };
    final payload = await buildWavMultipartBounded(
      pcm,
      fields,
      boundary: boundary,
    );
    expect(payload.boundary, boundary);
    expect(payload.contentType, 'multipart/form-data; boundary=$boundary');
    final syncPayload = buildAsrMultipart(
      wavBytes: buildWav16k(pcm),
      fields: fields,
      boundary: boundary,
    );
    expect(_bytesEqual(payload.bodyBytes, syncPayload.bodyBytes), isTrue);
    final bodyText = String.fromCharCodes(payload.bodyBytes);
    expect(bodyText.contains('sk-secret-xyz'), isFalse);
    expect(bodyText.contains('tok-secret-123'), isFalse);
    expect(bodyText.contains('Authorization'), isFalse);
    expect(bodyText.contains('Bearer'), isFalse);

    final profile = _localProfile(
      language: 'zh',
      extraOptions: const <String, Object?>{
        AsrLocalEngineOptions.optionRuntimeRequestContext: 'ctx value',
        AsrLocalEngineOptions.optionLocalEngineToken: 'tok-secret-123',
      },
    );
    const secret = AsrSecretBundle(apiKey: 'sk-secret-xyz');
    const adapter = AsrInferenceAdapter();
    final request = adapter.buildBatchFromMultipart(
      profile,
      secret,
      boundary: boundary,
      bodyBytes: payload.bodyBytes,
      priority: AsrRequestPriority.offline,
    );
    expect(request.streamingBody, isNull);
    expect(request.bodyBytes.length, payload.bodyBytes.length);
    expect(_bytesEqual(request.bodyBytes, payload.bodyBytes), isTrue);
    expect(request.contentLength, payload.bodyBytes.length);
    expect(request.contentType, payload.contentType);
    expect(request.headers['Authorization'], 'Bearer sk-secret-xyz');
    expect(request.headers['X-D3200-Token'], 'tok-secret-123');
    expect(request.headers['X-D3200-Priority'], 'offline');
    final sync = adapter.buildBatch(profile, secret, wav16k: buildWav16k(pcm));
    expect(request.uri, sync.uri);
    expect(request.headers, sync.headers);
  });

  test('five-minute 48k WAV bounded run streams through the loopback server with exact content length', () async {
    final env = await _boot(retryPolicy: const AsrRetryPolicy(maxAttempts: 1));
    addTearDown(env.dispose);
    env.server.transcriptionJson = (_) => <String, Object?>{
      'text': 'five minute result',
      'segments': <Object?>[
        <String, Object?>{
          'start_ms': 0,
          'end_ms': 1000,
          'text': 'five',
        },
      ],
    };
    final open = await env.service.openLocalTranscription();
    expect(open.isReady, isTrue, reason: open.unavailableReason ?? '');
    final client = open.client!;
    expect(client.supportsBoundedPcm, isTrue);

    const sampleRate = 48000;
    const ms = 300000;
    const dataBytes = sampleRate * 2 * ms ~/ 1000; // 28,800,000
    const expectedPcm = 9600000;
    final path = p.join(_root.exportsDir.path, '9304_five_minutes.wav');
    await _writeWavIncremental(
      path,
      sampleRate: sampleRate,
      dataBytes: dataBytes,
      byteAt: (i) => _byteAt(i, 71),
    );
    final file = await LocalPcm16File.open(path);
    expect(file.path, path);
    expect(file.sampleRate, 48000);
    expect(file.inputBytes, dataBytes);
    expect(file.isEmptyAudio, isFalse);
    expect(file.knownPcm16Bytes, expectedPcm);
    expect(await file.pcm16Bytes(), expectedPcm);
    await file.verifyUnchanged();
    final source = await file.open();
    expect(source.inputBytes, dataBytes);
    final first = await source.read(maxBytes: 4096);
    expect(first, isNotNull);
    expect(first!.length, 4096);
    await source.close();

    final fractions = <double>[];
    final notices = <String>[];
    final text = await _runClientBounded(
      client,
      path,
      fractions: fractions,
      notices: notices,
    );
    expect(text, 'five minute result');
    expect(notices, isEmpty);
    expect(fractions, isNotEmpty);
    expect(fractions.first, 0.0);
    expect(fractions.last, 1.0);
    for (var i = 1; i < fractions.length; i++) {
      expect(fractions[i], greaterThanOrEqualTo(fractions[i - 1]));
      expect(fractions[i], inInclusiveRange(0.0, 1.0));
    }

    expect(env.server.inferenceRequests, 1);
    final upload = env.server.inferenceBatches.single;
    expect(upload.method, 'POST');
    expect(upload.uri.path, '/inference');
    expect(upload.headers['x-d3200-priority'], <String>['offline']);
    expect(upload.headers['transfer-encoding'], isNull);
    expect(upload.contentLength, upload.bodyBytes.length);
    expect(upload.fields, const <String, String>{
      'response_format': 'json',
      'timestamps': '1',
    });
    expect(upload.boundary, isNotNull);
    expect(upload.boundary!.length, 46);
    expect(upload.boundary, startsWith('----anker-asr-'));
    final fixedBoundary = '----anker-asr-${'0' * 32}';
    final overhead = buildAsrMultipart(
      wavBytes: const <int>[],
      fields: const <String, String>{
        'response_format': 'json',
        'timestamps': '1',
      },
      boundary: fixedBoundary,
    ).bodyBytes.length;
    expect(upload.contentLength, overhead + 44 + expectedPcm);
    expect(upload.wavBytes.length, 44 + expectedPcm);
    expect(upload.wav, isNotNull);
    expect(upload.wav!.sampleRate, 16000);
    expect(upload.wav!.dataLength, expectedPcm);
    expect(
      _bytesEqual(
        Uint8List.sublistView(upload.wavBytes, 0, 44),
        buildWav16kHeader(expectedPcm),
      ),
      isTrue,
      reason: 'WAV header must come from buildWav16kHeader',
    );
    final expected = await _expectedDownsampledFromFile(path, dataBytes);
    expect(expected.length, expectedPcm);
    expect(
      _bytesEqual(Uint8List.sublistView(upload.wavBytes, 44), expected),
      isTrue,
      reason: 'uploaded PCM must equal the downsampled source',
    );
    await file.verifyUnchanged();
    await File(path).delete();
  });

  test('retry after a 500 response re-opens the streaming body and sends an identical payload', () async {
    final env = await _boot(
      retryPolicy: const AsrRetryPolicy(
        maxAttempts: 2,
        baseDelay: Duration(milliseconds: 1),
      ),
    );
    addTearDown(env.dispose);
    env.server.transcriptionStatusFor = (upload) =>
        upload.index == 0 ? 500 : 200;
    env.server.transcriptionText = (_) => 'retried result';
    final open = await env.service.openLocalTranscription();
    expect(open.isReady, isTrue, reason: open.unavailableReason ?? '');
    final client = open.client!;

    const dataBytes = 64000;
    final path = p.join(_root.exportsDir.path, '9305_retry.wav');
    await _writeWavIncremental(
      path,
      sampleRate: 16000,
      dataBytes: dataBytes,
      byteAt: (i) => _byteAt(i, 51),
    );
    final text = await _runClientBounded(client, path);
    expect(text, 'retried result');
    expect(env.server.inferenceRequests, 2);
    final uploads = env.server.inferenceBatches;
    expect(uploads, hasLength(2));
    for (final upload in uploads) {
      expect(upload.contentLength, upload.bodyBytes.length);
      expect(upload.boundary, isNotNull);
      expect(upload.boundary!.length, 46);
      expect(upload.fields, const <String, String>{
        'response_format': 'json',
        'timestamps': '1',
      });
      expect(upload.wavBytes.length, 44 + dataBytes);
      expect(upload.headers['transfer-encoding'], isNull);
    }
    expect(uploads[0].contentLength, uploads[1].contentLength);
    expect(uploads[0].boundary, uploads[1].boundary);
    expect(uploads[0].fields, uploads[1].fields);
    expect(
      _bytesEqual(uploads[0].bodyBytes, uploads[1].bodyBytes),
      isTrue,
      reason: 'both attempts must send the identical full multipart payload',
    );
    expect(_bytesEqual(uploads[0].wavBytes, uploads[1].wavBytes), isTrue);
  });

  test('a file changed before the retry attempt fails permanently with the unchanged-file message and persists nothing', () async {
    final env = await _boot(
      retryPolicy: const AsrRetryPolicy(
        maxAttempts: 2,
        baseDelay: Duration(milliseconds: 1),
      ),
    );
    addTearDown(env.dispose);
    const id = 9306;
    final path = p.join(_root.exportsDir.path, '${id}_changed_before_retry.wav');
    await _writeWavIncremental(
      path,
      sampleRate: 16000,
      dataBytes: 64000,
      byteAt: (i) => _byteAt(i, 52),
    );
    env.server.transcriptionStatusFor = (upload) {
      if (upload.index == 0) {
        final raf = File(path).openSync(mode: FileMode.append);
        raf.writeFromSync(Uint8List.fromList(List<int>.filled(64, 7)));
        raf.closeSync();
        return 500;
      }
      return 200;
    };
    env.server.transcriptionText = (_) => 'must not be stored';
    final controller = _controller(env.service);
    await controller.loadAsrProfiles();

    final outcome = await controller.transcribeLocalExport(path);
    expect(outcome.status, LocalTranscriptionStatus.failed);
    expect(outcome.message, _zh.asrLocalFileChanged);
    expect(outcome.text, isEmpty);
    expect(env.server.inferenceRequests, 1);
    expect(controller.transcriptsByFileId[id], isNull);
    expect(controller.transcriptsByPath[path], isNull);
    expect(controller.transcriptSegmentsByFileId[id], isNull);
    expect(controller.transcriptSegmentsByPath[path], isNull);
    expect(controller.localTranscription.value, isNull);
    final stored = await TranscriptStore.load();
    expect(stored.byFileId, isEmpty);
    expect(stored.byPath, isEmpty);
    expect(stored.segmentsByFileId, isEmpty);
    expect(stored.segmentsByPath, isEmpty);
  });

  test('streaming source failures become permanent transport errors carrying only the failure message', () async {
    final server = await FakeAsrServer.start();
    addTearDown(server.close);
    final client = AsrHttpClient();
    addTearDown(client.close);
    final uri = Uri.parse(
      'http://127.0.0.1:${server.port}/inference?token=secret-query-xyz',
    );
    const headers = <String, String>{
      'Authorization': 'Bearer sk-secret-abc',
      'X-D3200-Token': 'tok-secret-999',
      'X-D3200-Priority': 'offline',
    };
    const contentType = 'multipart/form-data; boundary=----bk';

    Future<Object?> sendExpectingError(
      AsrStreamingBody body,
      Uri target,
    ) async {
      final request = AsrBatchRequest(
        method: 'POST',
        uri: target,
        headers: headers,
        contentType: contentType,
        bodyBytes: Uint8List(0),
        streamingBody: body,
      );
      try {
        await client.send(request, timeout: const Duration(seconds: 5));
      } catch (error) {
        return error;
      }
      return null;
    }

    final changedText = _zh.asrLocalFileChanged;
    final openBody = _ThrowOnOpenBody(
      contentLength: 1024,
      error: LocalTranscriptionFailure(changedText),
    );
    final openCaught = await sendExpectingError(openBody, uri);
    expect(openCaught, isA<AsrTransportException>());
    final openFailure = openCaught as AsrTransportException;
    expect(openFailure.kind, AsrTransportFailure.network);
    expect(openFailure.permanent, isTrue);
    expect(openFailure.isRetryable, isFalse);
    expect(openFailure.message, changedText);
    expect(openFailure.message, isNot(contains('127.0.0.1')));
    expect(openFailure.message, isNot(contains('secret-query-xyz')));
    expect(openFailure.message, isNot(contains('sk-secret-abc')));
    expect(openFailure.message, isNot(contains('tok-secret-999')));
    expect(openFailure.message, isNot(contains('http')));
    expect(server.inferenceRequests, 0);

    final decodeText = _zh.asrLocalOpusDecodeFailed;
    final nextBody = _ThrowOnNextBody(
      contentLength: 1024,
      error: LocalTranscriptionFailure(decodeText),
    );
    final nextCaught = await sendExpectingError(nextBody, uri);
    expect(nextCaught, isA<AsrTransportException>());
    final nextFailure = nextCaught as AsrTransportException;
    expect(nextFailure.kind, AsrTransportFailure.network);
    expect(nextFailure.permanent, isTrue);
    expect(nextFailure.isRetryable, isFalse);
    expect(nextFailure.message, decodeText);
    expect(nextFailure.message, isNot(contains('127.0.0.1')));
    expect(nextFailure.message, isNot(contains('secret-query-xyz')));
    expect(nextFailure.message, isNot(contains('sk-secret-abc')));
    expect(server.inferenceRequests, 0);

    final retryBody = _ThrowOnOpenBody(
      contentLength: 1024,
      error: LocalTranscriptionFailure(changedText),
    );
    final retryRequest = AsrBatchRequest(
      method: 'POST',
      uri: uri,
      headers: headers,
      contentType: contentType,
      bodyBytes: Uint8List(0),
      streamingBody: retryBody,
    );
    Object? retryCaught;
    try {
      await client.sendWithRetry(
        retryRequest,
        policy: const AsrRetryPolicy(
          maxAttempts: 3,
          baseDelay: Duration(milliseconds: 1),
        ),
        timeout: const Duration(seconds: 5),
      );
    } catch (error) {
      retryCaught = error;
    }
    expect(retryCaught, isA<AsrTransportException>());
    expect((retryCaught as AsrTransportException).permanent, isTrue);
    expect(retryCaught.message, changedText);
    expect(retryBody.opens, 1, reason: 'permanent source failures are never retried');
    expect(server.inferenceRequests, 0);
  });

  test('abort mid-stream closes the request before the full content length is sent', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    Socket? accepted;
    StreamSubscription<List<int>>? subscription;
    var received = 0;
    final sawBytes = Completer<void>();
    final paused = Completer<void>();
    final finished = Completer<int>();
    addTearDown(() async {
      accepted?.destroy();
      await server.close();
    });
    server.listen((socket) {
      accepted = socket;
      subscription = socket.listen(
        (data) {
          received += data.length;
          if (!sawBytes.isCompleted && received >= 4096) {
            sawBytes.complete();
            subscription?.pause();
            paused.complete();
          }
        },
        onError: (Object _) {
          if (!finished.isCompleted) finished.complete(received);
        },
        onDone: () {
          if (!finished.isCompleted) finished.complete(received);
        },
        cancelOnError: false,
      );
    });

    final client = AsrHttpClient();
    addTearDown(client.close);
    final abort = AsrRequestAbort();
    const contentLength = 16 * 1024 * 1024;
    final body = _CountingStreamingBody(
      contentLength: contentLength,
      chunkSize: 65536,
    );
    final request = AsrBatchRequest(
      method: 'POST',
      uri: Uri.parse('http://127.0.0.1:${server.port}/inference'),
      headers: const <String, String>{'X-D3200-Priority': 'offline'},
      contentType: 'multipart/form-data; boundary=----bk',
      bodyBytes: Uint8List(0),
      streamingBody: body,
    );
    final sending = client.send(
      request,
      timeout: const Duration(seconds: 30),
      abort: abort,
    );
    await sawBytes.future.timeout(const Duration(seconds: 10));
    await paused.future.timeout(const Duration(seconds: 5));
    abort.abort();
    Object? error;
    try {
      await sending;
    } catch (caught) {
      error = caught;
    }
    expect(error, isA<AsrRequestCancelledException>());
    subscription?.resume();
    final total = await finished.future.timeout(const Duration(seconds: 10));
    expect(total, greaterThanOrEqualTo(4096));
    expect(total, lessThan(contentLength));
    expect(
      body.chunksServed,
      lessThan(contentLength ~/ 65536),
      reason: 'backpressure must stop the body before the whole payload is read',
    );
  });

  test('chunked bounded run keeps segment offsets and progress through the client', () async {
    final env = await _boot(
      profile: _localProfile(chunkSeconds: 30),
      localEngineWholeFileMaxBytes: 1000,
      retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
    );
    addTearDown(env.dispose);
    env.server.transcriptionJson = (upload) => <String, Object?>{
      'text': 'part${upload.index}',
      'segments': <Object?>[
        <String, Object?>{
          'start_ms': 0,
          'end_ms': 1000,
          'text': 'seg${upload.index}',
        },
      ],
    };
    final open = await env.service.openLocalTranscription();
    expect(open.isReady, isTrue, reason: open.unavailableReason ?? '');
    final client = open.client!;
    const dataBytes = 65000 * 32;
    final path = p.join(_root.exportsDir.path, '9309_chunked.wav');
    await _writeWavIncremental(
      path,
      sampleRate: 16000,
      dataBytes: dataBytes,
      byteAt: (i) => _byteAt(i, 91),
    );
    final file = await LocalPcm16File.open(path);
    expect(file.knownPcm16Bytes, dataBytes);
    expect(await file.pcm16Bytes(), dataBytes);

    final segments = <TranscriptSegment>[];
    final notices = <String>[];
    final fractions = <double>[];
    final text = await _runClientBounded(
      client,
      path,
      segments: segments,
      notices: notices,
      fractions: fractions,
    );
    expect(text, 'part0 part1 part2');
    expect(env.server.inferenceRequests, 3);
    final uploads = env.server.inferenceBatches;
    expect(uploads, hasLength(3));
    const expectedData = <int>[30 * 32000, 30 * 32000, 5 * 32000];
    for (var i = 0; i < 3; i++) {
      expect(uploads[i].contentLength, uploads[i].bodyBytes.length);
      expect(uploads[i].wavBytes.length, 44 + expectedData[i]);
      expect(uploads[i].wav!.dataLength, expectedData[i]);
      expect(uploads[i].fields, const <String, String>{
        'response_format': 'json',
        'timestamps': '1',
      });
    }
    expect(segments.map((segment) => segment.startMs).toList(), <int>[0, 30000, 60000]);
    expect(segments.map((segment) => segment.endMs).toList(), <int>[1000, 31000, 61000]);
    expect(segments.map((segment) => segment.text).toList(), <String>['seg0', 'seg1', 'seg2']);
    expect(notices, isEmpty);
    expect(fractions.first, 0.0);
    expect(fractions.last, 1.0);
  });

  test('partial chunk failure still delivers the partial notice through the bounded run', () async {
    final env = await _boot(
      profile: _localProfile(chunkSeconds: 30),
      localEngineWholeFileMaxBytes: 1000,
      retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
    );
    addTearDown(env.dispose);
    env.server.transcriptionStatusFor = (upload) =>
        upload.index == 1 ? 500 : 200;
    env.server.transcriptionText = (upload) =>
        <String>['alpha', 'beta', 'gamma'][upload.index % 3];
    final open = await env.service.openLocalTranscription();
    expect(open.isReady, isTrue, reason: open.unavailableReason ?? '');
    final client = open.client!;
    final path = p.join(_root.exportsDir.path, '9310_partial_notice.wav');
    await _writeWavIncremental(
      path,
      sampleRate: 16000,
      dataBytes: 65000 * 32,
      byteAt: (i) => _byteAt(i, 92),
    );
    final segments = <TranscriptSegment>[];
    final notices = <String>[];
    final fractions = <double>[];
    final text = await _runClientBounded(
      client,
      path,
      segments: segments,
      notices: notices,
      fractions: fractions,
    );
    expect(text, contains('alpha'));
    expect(text, contains(_zh.settingsAsrLocalPartialFailedSegment));
    expect(text, contains('gamma'));
    expect(notices, <String>['settingsAsrLocalPartialNotice']);
    expect(segments, isEmpty);
    expect(env.server.inferenceRequests, 3);
    expect(fractions.first, 0.0);
    expect(fractions.last, 1.0);
  });
}
