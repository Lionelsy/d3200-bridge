// Local engine request parity and streaming seam.
//
// Parity controls pin the observable local-engine request behavior through the
// controller: one request per whole file, buildBatch-equivalent multipart
// fields and WAV bytes, chunked lengths and shifted segment offsets, and the
// failure marker with its partial notice. The streaming seam case asserts the
// offline local-engine request no longer materializes the whole multipart body
// on the main isolate.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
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


/// Deterministic synthetic byte at [index] for [seed].
int _byteAt(int index, int seed) =>
    (index * 29 + seed * 17 + (index >> 5)) & 0xFF;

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

Uint8List _expected16k(int sampleRate, int dataBytes, int seed) {
  final raw = Uint8List(dataBytes);
  for (var i = 0; i < raw.length; i++) {
    raw[i] = _byteAt(i, seed);
  }
  if (sampleRate == 16000) return raw;
  final down = AsrDownsampler48to16();
  final out = BytesBuilder(copy: false);
  for (var offset = 0; offset < raw.length; offset += 65536) {
    final end = math.min(offset + 65536, raw.length);
    out.add(down.process(Uint8List.sublistView(raw, offset, end)));
  }
  return out.takeBytes();
}

bool _bytesEqual(List<int> left, List<int> right) {
  if (left.length != right.length) return false;
  for (var i = 0; i < left.length; i++) {
    if (left[i] != right[i]) return false;
  }
  return true;
}

({Map<String, String> fields, Uint8List file}) _parseMultipartBody(
  List<int> body,
  String boundary,
) {
  final text = String.fromCharCodes(body);
  final fields = <String, String>{};
  var file = Uint8List(0);
  for (final raw in text.split('--$boundary')) {
    if (raw.startsWith('--')) continue;
    var segment = raw;
    if (segment.startsWith('\r\n')) segment = segment.substring(2);
    if (segment.endsWith('\r\n')) {
      segment = segment.substring(0, segment.length - 2);
    }
    if (segment.isEmpty) continue;
    final headerEnd = segment.indexOf('\r\n\r\n');
    if (headerEnd < 0) continue;
    final headerBlock = segment.substring(0, headerEnd);
    final nameMatch = RegExp(r'name="([^"]*)"').firstMatch(headerBlock);
    if (nameMatch == null) continue;
    final bytes = segment
        .substring(headerEnd + 4)
        .codeUnits
        .map((unit) => unit & 0xFF)
        .toList(growable: false);
    if (nameMatch.group(1) == 'file') {
      file = Uint8List.fromList(bytes);
    } else {
      fields[nameMatch.group(1)!] = String.fromCharCodes(bytes);
    }
  }
  return (fields: fields, file: file);
}

String _boundaryOf(String contentType) {
  final match = RegExp(r'boundary=([^;]+)').firstMatch(contentType);
  expect(match, isNotNull);
  return match!.group(1)!;
}

class _RequestRecord {
  const _RequestRecord({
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
/// implementation, which owns the streaming body.
class _RecordingHttpClient extends AsrHttpClient {
  final List<_RequestRecord> records = <_RequestRecord>[];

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
      _RequestRecord(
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
    _root = await installAppTestRoot('anker_streaming_request_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(_resetLocalState);

  test('single local engine request matches buildBatch fields, WAV bytes and priority for 16k and 48k WAVs', () async {
    final env = await _boot(retryPolicy: const AsrRetryPolicy(maxAttempts: 1));
    addTearDown(env.dispose);
    env.server.transcriptionText = (upload) => 'text-${upload.index}';
    final controller = _controller(env.service);
    await controller.loadAsrProfiles();
    final cases = <({int ms, int sampleRate, int id, int seed})>[
      (ms: 7000, sampleRate: 16000, id: 9101, seed: 101),
      (ms: 7000, sampleRate: 48000, id: 9102, seed: 102),
      (ms: 35000, sampleRate: 16000, id: 9103, seed: 103),
      (ms: 35000, sampleRate: 48000, id: 9104, seed: 104),
    ];
    for (final item in cases) {
      final label = '${item.sampleRate} Hz / ${item.ms} ms';
      final dataBytes = item.sampleRate * 2 * item.ms ~/ 1000;
      final path = p.join(_root.exportsDir.path, '${item.id}_whole.wav');
      await _writeWavIncremental(
        path,
        sampleRate: item.sampleRate,
        dataBytes: dataBytes,
        byteAt: (i) => _byteAt(i, item.seed),
      );
      final before = env.server.inferenceBatches.length;
      final outcome = await controller.transcribeLocalExport(path);
      final expectedPcm = _expected16k(item.sampleRate, dataBytes, item.seed);
      final syncRequest = const AsrInferenceAdapter().buildBatch(
        _localProfile(),
        const AsrSecretBundle(),
        wav16k: buildWav16k(expectedPcm),
      );
      final syncParsed = _parseMultipartBody(
        syncRequest.bodyBytes,
        _boundaryOf(syncRequest.contentType!),
      );

      expect(outcome.status, LocalTranscriptionStatus.done, reason: label);
      expect(outcome.text, 'text-$before', reason: label);
      expect(controller.transcriptsByFileId[item.id], 'text-$before', reason: label);
      expect(controller.transcriptsByPath[path], 'text-$before', reason: label);
      expect(env.server.inferenceBatches.length, before + 1, reason: label);
      final upload = env.server.inferenceBatches.last;
      expect(upload.method, 'POST', reason: label);
      expect(upload.uri.path, '/inference', reason: label);
      expect(upload.headers['x-d3200-priority'], <String>['offline'], reason: label);
      expect(upload.headers['x-d3200-token'], <String>[_testToken], reason: label);
      expect(
        upload.rawContentType,
        startsWith('multipart/form-data; boundary='),
        reason: label,
      );
      expect(upload.contentLength, upload.bodyBytes.length, reason: label);
      expect(upload.fields, syncParsed.fields, reason: '$label fields must match buildBatch');
      expect(upload.fields['timestamps'], '1', reason: label);
      expect(upload.wavBytes.length, 44 + expectedPcm.length, reason: label);
      expect(upload.wav, isNotNull, reason: label);
      expect(upload.wav!.dataLength, expectedPcm.length, reason: label);
      expect(upload.wav!.sampleRate, 16000, reason: label);
      expect(
        _bytesEqual(upload.wavBytes, syncParsed.file),
        isTrue,
        reason: '$label WAV bytes must match buildBatch',
      );
      expect(
        _bytesEqual(upload.wavBytes.sublist(44), expectedPcm),
        isTrue,
        reason: '$label uploaded PCM must be the downsampled source',
      );
    }
  });

  test('local engine request uses a streaming body without a materialized whole-file buffer', () async {
    final http = _RecordingHttpClient();
    addTearDown(http.close);
    final env = await _boot(
      httpClient: http,
      retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
    );
    addTearDown(env.dispose);
    env.server.transcriptionText = (_) => 'streamed text';
    final controller = _controller(env.service);
    await controller.loadAsrProfiles();
    const id = 9110;
    const ms = 7000;
    final dataBytes = 16000 * 2 * ms ~/ 1000;
    final path = p.join(_root.exportsDir.path, '${id}_stream.wav');
    await _writeWavIncremental(
      path,
      sampleRate: 16000,
      dataBytes: dataBytes,
      byteAt: (i) => _byteAt(i, 110),
    );
    final outcome = await controller.transcribeLocalExport(path);
    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, 'streamed text');
    expect(controller.transcriptsByFileId[id], 'streamed text');
    expect(http.records, hasLength(1));

    final record = http.records.single;
    final pcm = _expected16k(16000, dataBytes, 110);
    final expectedLength = buildAsrMultipart(
      wavBytes: buildWav16k(pcm),
      fields: const <String, String>{
        'response_format': 'json',
        'timestamps': '1',
      },
      boundary: '----anker-asr-${'0' * 32}',
    ).bodyBytes.length;
    expect(
      record.bodyBytesLength,
      0,
      reason: 'the whole multipart body must not be materialized on the main isolate',
    );
    expect(
      record.hasStreamingBody,
      isTrue,
      reason: 'the local engine request must carry a streaming body',
    );
    expect(record.contentLength, expectedLength);
    expect(record.streamingContentLength, expectedLength);
    expect(env.server.inferenceRequests, 1);
  });

  test('lowered whole-file threshold sends three chunks with exact lengths and shifted segments', () async {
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
    final controller = _controller(env.service);
    await controller.loadAsrProfiles();
    const id = 9120;
    final path = p.join(_root.exportsDir.path, '${id}_chunked.wav');
    await _writeWavIncremental(
      path,
      sampleRate: 16000,
      dataBytes: 65000 * 32,
      byteAt: (i) => _byteAt(i, 120),
    );
    final fractions = <double>[];
    controller.localTranscription.addListener(() {
      final value = controller.localTranscription.value;
      if (value != null) fractions.add(value.fraction);
    });

    final outcome = await controller.transcribeLocalExport(path);
    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, 'part0 part1 part2');
    expect(env.server.inferenceRequests, 3);
    final uploads = env.server.inferenceBatches;
    expect(uploads, hasLength(3));
    const chunkBytes = 30 * 32000;
    final expectedDataLengths = <int>[chunkBytes, chunkBytes, 5 * 32000];
    for (var i = 0; i < 3; i++) {
      final upload = uploads[i];
      final expectedLength = 44 + expectedDataLengths[i];
      expect(upload.wavBytes.length, expectedLength, reason: 'chunk $i WAV length');
      expect(upload.contentLength, upload.bodyBytes.length, reason: 'chunk $i contentLength');
      expect(upload.wav!.dataLength, expectedDataLengths[i], reason: 'chunk $i dataLength');
      expect(
        upload.fields,
        const <String, String>{'response_format': 'json', 'timestamps': '1'},
        reason: 'chunk $i fields',
      );
      expect(upload.headers['x-d3200-priority'], <String>['offline'], reason: 'chunk $i priority');
      final expectedMultipart = buildAsrMultipart(
        wavBytes: Uint8List(expectedLength),
        fields: upload.fields,
        boundary: upload.boundary!,
      );
      expect(
        upload.contentLength,
        expectedMultipart.bodyBytes.length,
        reason: 'chunk $i exact multipart length',
      );
    }

    final segments = controller.transcriptSegmentsByFileId[id];
    expect(segments, isNotNull);
    expect(segments!.map((segment) => segment.startMs).toList(), <int>[0, 30000, 60000]);
    expect(segments.map((segment) => segment.endMs).toList(), <int>[1000, 31000, 61000]);
    expect(segments.map((segment) => segment.text).toList(), <String>['seg0', 'seg1', 'seg2']);
    expect(segments[1].startMs, 30000, reason: 'second chunk first segment starts at 30000 ms');
    expect(fractions.first, 0.0);
    expect(fractions.last, 1.0);
    expect(controller.localTranscription.value, isNull);
  });

  test('chunk failure is marked and reported as a partial notice', () async {
    final env = await _boot(
      profile: _localProfile(chunkSeconds: 30),
      localEngineWholeFileMaxBytes: 1000,
      retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
    );
    addTearDown(env.dispose);
    env.server.transcriptionStatusFor = (upload) => upload.index == 1 ? 500 : 200;
    env.server.transcriptionText = (upload) =>
        <String>['alpha', 'beta', 'gamma'][upload.index % 3];
    final controller = _controller(env.service);
    await controller.loadAsrProfiles();
    const id = 9130;
    final path = p.join(_root.exportsDir.path, '${id}_marker.wav');
    await _writeWavIncremental(
      path,
      sampleRate: 16000,
      dataBytes: 65000 * 32,
      byteAt: (i) => _byteAt(i, 130),
    );

    final outcome = await controller.transcribeLocalExport(path);
    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(env.server.inferenceRequests, 3);
    expect(outcome.noticeKey, 'settingsAsrLocalPartialNotice');
    expect(outcome.notice, _zh.settingsAsrLocalPartialNotice);
    final marker = _zh.settingsAsrLocalPartialFailedSegment;
    expect(outcome.text, contains('alpha'));
    expect(outcome.text, contains(marker));
    expect(outcome.text, contains('gamma'));
    expect(controller.transcriptsByFileId[id], outcome.text);
    expect(controller.transcriptsByPath[path], outcome.text);
    expect(
      controller.transcriptSegmentsByFileId[id],
      isNull,
      reason: 'incomplete segments are never committed',
    );
    expect(controller.localTranscription.value, isNull);
  });
}
