// Destination lock for batch local transcription.
//
// A batch that already started must keep the destination identity it was
// authorized to use. When the active profile, its protocol / address / model /
// key changes, or ASR is turned off mid-batch, the remaining queue pauses
// before any request reaches the new destination, the outcome carries the
// previous and new destination, and the user decides whether to continue on
// the new destination or cancel the remaining items. Non-identity edits,
// turning ASR on, an unobserved switch away and back, and a local engine
// restart are negative controls that must keep running on the original
// destination.
//
// Every test is offline: loopback fake endpoints on port 0, temporary
// directories, and a recording HTTP client that refuses non-loopback hosts.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_destination.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_secret_bundle_store.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/platform/model_transfer.dart';
import 'package:anker_recorder/platform/transcription_engine_service.dart';
import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:anker_recorder/platform/transcription_model_store.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/asr_profile_transaction.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:anker_recorder/state/export_catalog.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';
import '../support/fake_ble_service_base.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;
late Directory _exports;
late Directory _settingsDir;

final _zh = lookupAppLocalizations(const Locale('zh'));

const String _fakeModelDirectory = '/tmp/d3200-fake-model/model';

Future<void> _resetLocalState() async {
  final type = FileSystemEntity.typeSync(_root.transcriptsFile.path);
  if (type == FileSystemEntityType.directory) {
    Directory(_root.transcriptsFile.path).deleteSync(recursive: true);
  } else if (type == FileSystemEntityType.file) {
    File(_root.transcriptsFile.path).deleteSync();
  }
  final tmp = File('${_root.transcriptsFile.path}.tmp');
  if (tmp.existsSync()) tmp.deleteSync();
  if (_exports.existsSync()) _exports.deleteSync(recursive: true);
  _exports.createSync(recursive: true);
}

String _writeWav(int fileId, {int frames = 2}) {
  final path = p.join(_exports.path, '$fileId.wav');
  File(path).writeAsBytesSync(wavForOpus(frames * opusFrameBytes), flush: true);
  return path;
}

class _NoopBle extends FakeBleServiceBase {
  _NoopBle() : super(connectedFlag: false);

  @override
  Future<void> writeCommand(List<int> frame) async {}

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}

/// Records every request per endpoint. Loopback requests delegate to the real
/// transport (`send` for profile clients, `transcribeInferenceWav` /
/// `transcribeWav` for legacy uploads); non-loopback hosts are refused and
/// recorded. An optional [beforeForward] hook can hold a request before it is
/// forwarded.
class _RecordingHttpClient extends AsrHttpClient {
  final List<Uri> requests = <Uri>[];
  final List<Uri> forwarded = <Uri>[];
  final List<Uri> completed = <Uri>[];
  final List<Uri> refused = <Uri>[];
  final List<Uri> aborted = <Uri>[];

  Future<void> Function(Uri uri, AsrRequestAbort? abort)? beforeForward;

  Iterable<Uri> get loopbackRequests =>
      requests.where((uri) => uri.host == '127.0.0.1' || uri.host == 'localhost');

  int requestsTo(int port) => requests.where((u) => u.port == port).length;

  int forwardedTo(int port) => forwarded.where((u) => u.port == port).length;

  int completedTo(int port) => completed.where((u) => u.port == port).length;

  Future<T> _guard<T>(
    Uri uri,
    Future<T> Function() forward,
    AsrRequestAbort? abort,
  ) async {
    requests.add(uri);
    if (uri.host != '127.0.0.1' && uri.host != 'localhost') {
      refused.add(uri);
      throw const AsrTransportException(
        AsrTransportFailure.network,
        'non-loopback destination refused by the test client',
      );
    }
    var recorded = false;
    void recordAbort() {
      if (recorded) return;
      recorded = true;
      aborted.add(uri);
    }

    abort?.whenAborted.then((_) => recordAbort());
    try {
      final hook = beforeForward;
      if (hook != null) await hook(uri, abort);
      forwarded.add(uri);
      final result = await forward();
      if (abort?.isAborted ?? false) {
        recordAbort();
        throw const AsrRequestCancelledException();
      }
      completed.add(uri);
      return result;
    } finally {
      if (abort != null && abort.isAborted) recordAbort();
    }
  }

  @override
  Future<AsrHttpResult> send(
    AsrBatchRequest request, {
    Duration timeout = const Duration(seconds: 15),
    Duration? inactivityTimeout,
    AsrRequestAbort? abort,
  }) => _guard(
    request.uri,
    () => super.send(
      request,
      timeout: timeout,
      inactivityTimeout: inactivityTimeout,
      abort: abort,
    ),
    abort,
  );

  @override
  Future<String> transcribeWav(
    Uri uri, {
    required List<int> wavBytes,
    String? bearer,
    required String model,
    required String language,
    Duration timeout = const Duration(seconds: 15),
    Duration? inactivityTimeout,
    AsrRequestAbort? abort,
  }) => _guard(
    uri,
    () => super.transcribeWav(
      uri,
      wavBytes: wavBytes,
      bearer: bearer,
      model: model,
      language: language,
      timeout: timeout,
      inactivityTimeout: inactivityTimeout,
      abort: abort,
    ),
    abort,
  );

  @override
  Future<String> transcribeInferenceWav(
    Uri uri, {
    required List<int> wavBytes,
    String? bearer,
    required String language,
    Duration timeout = const Duration(seconds: 15),
    Duration? inactivityTimeout,
    AsrRequestAbort? abort,
  }) => _guard(
    uri,
    () => super.transcribeInferenceWav(
      uri,
      wavBytes: wavBytes,
      bearer: bearer,
      language: language,
      timeout: timeout,
      inactivityTimeout: inactivityTimeout,
      abort: abort,
    ),
    abort,
  );
}

/// Holds the first batch response received by [server] until released.
class _FirstUploadGate {
  _FirstUploadGate(this.server) {
    server.transcriptionGate = _gate;
  }

  final FakeAsrServer server;
  final Completer<void> entered = Completer<void>();
  final Completer<void> release = Completer<void>();
  bool _used = false;

  Future<void> _gate(FakeBatchUpload upload) async {
    if (_used) return;
    _used = true;
    if (!entered.isCompleted) entered.complete();
    await release.future;
  }

  void releaseNow() {
    if (!release.isCompleted) release.complete();
  }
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

  @override
  Stream<List<int>> get stdout => _stdout.stream;

  @override
  Stream<List<int>> get stderr => _stderr.stream;

  @override
  IOSink get stdin => _stdinSink;

  @override
  Future<int> get exitCode => _exitCode.future;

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
    String token = 'local-engine-token-0123456789abcdef',
    List<int>? ports,
    List<String>? tokens,
  }) : platform = _FakePlatform() {
    var tokenIndex = 0;
    engine = TranscriptionEngineService.forTesting(
      launcher: (args) async {
        final launchIndex = launches.length;
        launches.add(List<String>.of(args));
        final process = _FakeProcess();
        processes.add(process);
        final launchPort = ports == null
            ? port
            : ports[launchIndex < ports.length ? launchIndex : ports.length - 1];
        process.emit('pcm2text starting');
        process.emit('pcm2text model-loading');
        process.emit('pcm2text ready {"port":$launchPort}');
        return process;
      },
      platform: platform,
      retryBase: const Duration(milliseconds: 1),
      readyTimeout: const Duration(seconds: 3),
      stableRun: const Duration(seconds: 30),
      maxRestartAttempts: 5,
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

  void finishAll() {
    for (final process in processes) {
      process.finish(-15);
    }
  }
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

  @override
  Future<void> refresh() async {}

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
    final path = readyPaths[model.id] ?? readyDirectoryPath;
    return path == null ? null : Directory(path);
  }
}

class _Env {
  _Env({
    required this.service,
    required this.http,
    required this.servers,
    required this.tempDir,
    this.engine,
    this.rig,
  });

  final AsrService service;
  final _RecordingHttpClient http;
  final List<FakeAsrServer> servers;
  final Directory tempDir;
  final TranscriptionEngineService? engine;
  final _EngineRig? rig;

  Future<void> dispose() async {
    try {
      await service.dispose();
    } catch (_) {}
    try {
      await engine?.dispose();
    } catch (_) {}
    rig?.finishAll();
    for (final server in servers) {
      try {
        await server.close();
      } catch (_) {}
    }
    http.close();
    await AsrProfileStore.debugDrainPendingWrites();
    AsrSecretSaveJournal.debugFileOverride = null;
    try {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    } catch (_) {}
  }
}

AsrProfile _inferenceProfile({
  String id = 'p_a',
  String label = 'Service A',
  required String baseUrl,
  String model = '',
  AsrMode mode = AsrMode.batch,
  Map<String, Object?> options = const <String, Object?>{},
}) => AsrProfile(
  id: id,
  label: label,
  provider: AsrProviderIds.inference,
  baseUrl: baseUrl,
  model: model,
  language: 'zh',
  mode: mode,
  options: options,
  secretRef: AsrSecretRefs.memory(id),
);

AsrProfile _openAiProfile({
  String id = 'p_a',
  String label = 'Service A',
  required String baseUrl,
  String model = 'model-a',
  AsrMode mode = AsrMode.batch,
  Map<String, Object?> options = const <String, Object?>{},
}) => AsrProfile(
  id: id,
  label: label,
  provider: AsrProviderIds.openAi,
  baseUrl: baseUrl,
  model: model,
  language: 'zh',
  mode: mode,
  options: options,
  secretRef: AsrSecretRefs.memory(id),
);

AsrProfile _localEngineProfile() => AsrProfile(
  id: AsrLocalEngineOptions.profileId,
  label: 'Local engine',
  provider: AsrProviderIds.inference,
  language: 'zh',
  mode: AsrMode.batch,
  options: <String, Object?>{
    AsrLocalEngineOptions.optionEngine: AsrLocalEngineOptions.enginePcm2text,
    AsrLocalEngineOptions.optionModelId: TranscriptionModelCatalog.defaultModelId,
  },
);

Future<_Env> _boot({
  required List<AsrProfile> profiles,
  required String? activeProfileId,
  required _RecordingHttpClient http,
  List<FakeAsrServer> servers = const <FakeAsrServer>[],
  _EngineRig? rig,
  TranscriptionModelStore? modelStore,
}) async {
  final tempDir = await Directory.systemTemp.createTemp('anker_dest_lock_');
  final journal = const AsrSecretSaveJournal();
  AsrSecretSaveJournal.debugFileOverride = File(
    p.join(tempDir.path, 'asr_secret_save.json'),
  );
  final store = AsrProfileStore(
    fileResolver: () async => File(p.join(tempDir.path, 'asr_profiles.json')),
    legacyFileResolver: () async =>
        File(p.join(tempDir.path, 'legacy_asr_settings.json')),
  );
  await store.save(
    AsrProfilesDocument(
      activeProfileId: activeProfileId,
      autoTranscribe: false,
      profiles: profiles,
    ),
  );
  final memory = MemoryAsrSecretBundleStore();
  await memory.write(const AsrSecretBundle(apiKey: 'sk-profile'));
  final service = AsrService.forTesting(
    settingsLoader: () async => const AsrSettings(),
    settingsSaver: (_) async {},
    secretStore: MemoryAsrSecretStore(),
    httpClient: http,
    profileStore: store,
    profileTransaction: AsrProfileTransaction(
      profileStore: store,
      journal: journal,
    ),
    profileSecretStore: memory,
    saveJournal: journal,
    pcmPort: 0,
    retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
    logSink: (_) {},
    transcriptionEngineService: rig?.engine,
    transcriptionModelStore: modelStore,
  );
  final env = _Env(
    service: service,
    http: http,
    servers: servers,
    tempDir: tempDir,
    engine: rig?.engine,
    rig: rig,
  );
  addTearDown(env.dispose);
  return env;
}

RecorderController _controller(AsrService asr, {bool autoDispose = true}) {
  final c = RecorderController(
    ble: _NoopBle(),
    loadPersistedState: false,
    asrService: asr,
    persistedDeviceLoader: () async => (bound: false, device: null, info: null),
    audioProfileSink: (_) async {},
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
  );
  if (autoDispose) addTearDown(c.dispose);
  return c;
}

Future<void> _prepare(
  RecorderController c, {
  required List<String> paths,
}) async {
  await c.loadAsrSettings();
  await c.loadAsrProfiles();
  c.exportedPaths = paths;
  for (final path in paths) {
    final id = ExportCatalog.fileIdFromPath(path);
    if (id != null) c.localPathsByFileId[id] = path;
  }
}

void _expectPausedOutcome(
  BatchTranscriptionOutcome outcome, {
  required TranscriptionDestination? previous,
  required TranscriptionDestination? next,
  required List<String> remaining,
  bool destinationOff = false,
  int transcribed = 0,
}) {
  expect(outcome.destinationChanged, isTrue);
  expect(outcome.destinationOff, destinationOff);
  expect(outcome.previousDestination, previous);
  expect(outcome.newDestination, next);
  expect(outcome.transcribed, transcribed);
  expect(outcome.failed, isEmpty);
  expect(outcome.cancelled, isFalse);
  expect(outcome.remainingPaths, remaining);
}

PendingTranscriptionApproval _expectPending(
  RecorderController c, {
  required List<String> remaining,
  required TranscriptionDestination? previous,
  required TranscriptionDestination? next,
  bool destinationOff = false,
}) {
  final pending = c.pendingTranscriptionApproval;
  expect(pending, isNotNull);
  expect(pending!.remainingPaths, remaining);
  expect(pending.overwriteExisting, isFalse);
  expect(pending.previousDestination, previous);
  expect(pending.newDestination, next);
  expect(pending.destinationOff, destinationOff);
  return pending;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_batch_destination_');
    _settingsDir = await Directory.systemTemp.createTemp(
      'anker_batch_destination_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await _settingsDir.delete(recursive: true);
    } catch (_) {}
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    _exports = _root.exportsDir;
    await _resetLocalState();
  });

  tearDown(() async {
    AsrSecretSaveJournal.debugFileOverride = null;
    await AsrProfileStore.debugDrainPendingWrites();
  });

  test('batch started before profiles load still loads profiles and locks the destination', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    serverB.transcriptionText = (_) => 'from-b';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final profileA = _inferenceProfile(baseUrl: serverA.baseUrl);
    final profileB = _openAiProfile(
      id: 'p_b',
      label: 'Service B',
      baseUrl: serverB.baseUrl,
      model: 'model-b',
    );
    final env = await _boot(
      profiles: [profileA, profileB],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3001);
    final pathB = _writeWav(3002);
    // Deliberately no loadAsrSettings / loadAsrProfiles before the batch.
    c.exportedPaths = [pathA, pathB];
    c.localPathsByFileId[3001] = pathA;
    c.localPathsByFileId[3002] = pathB;
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    final destA = env.service.localTranscriptionDestination;
    expect(destA, isNotNull);
    expect(await c.setActiveAsrProfile('p_b'), isTrue);
    final destB = env.service.localTranscriptionDestination;
    expect(destB, isNotNull);
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(http.requestsTo(serverB.port), 0);
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: destB,
      remaining: [pathA, pathB],
    );
    _expectPending(
      c,
      remaining: [pathA, pathB],
      previous: destA,
      next: destB,
    );
    expect(c.transcriptForPath(pathA), isNull);
    expect(c.transcriptForPath(pathB), isNull);
    final stored = await TranscriptStore.load();
    expect(stored.byPath[pathA], isNull);
    expect(stored.byPath[pathB], isNull);
  });

  test('inference profile to openAi profile switch mid-batch pauses without contacting the new service', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    serverB.transcriptionText = (_) => 'from-b';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final profileA = _inferenceProfile(baseUrl: serverA.baseUrl);
    final profileB = _openAiProfile(
      id: 'p_b',
      label: 'Service B',
      baseUrl: serverB.baseUrl,
      model: 'model-b',
    );
    final env = await _boot(
      profiles: [profileA, profileB],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3011);
    final pathB = _writeWav(3012);
    await _prepare(c, paths: [pathA, pathB]);
    final destA = env.service.localTranscriptionDestination!;
    expect(destA, transcriptionDestinationForProfile(profileA, credentialVersion: 0));
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    expect(await c.setActiveAsrProfile('p_b'), isTrue);
    final destB = env.service.localTranscriptionDestination!;
    expect(destB, transcriptionDestinationForProfile(profileB, credentialVersion: 0));
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(http.requestsTo(serverA.port), 1);
    expect(http.requestsTo(serverB.port), 0);
    expect(http.requests.map((u) => u.host), isNot(contains('cloud.invalid')));
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: destB,
      remaining: [pathA, pathB],
    );
    _expectPending(
      c,
      remaining: [pathA, pathB],
      previous: destA,
      next: destB,
    );
    expect(c.transcriptForPath(pathA), isNull);
    expect(c.transcriptForPath(pathB), isNull);
    final stored = await TranscriptStore.load();
    expect(stored.byPath[pathA], isNull);
    expect(stored.byPath[pathB], isNull);
    expect(stored.byFileId[3011], isNull);
    expect(stored.byFileId[3012], isNull);
  });

  test('non-loopback new destination is never contacted when the active profile switches mid-batch', () async {
    final serverA = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final profileA = _openAiProfile(
      id: 'p_a',
      label: 'Service A',
      baseUrl: serverA.baseUrl,
      model: 'model-a',
    );
    final profileB = _openAiProfile(
      id: 'p_b',
      label: 'Service B',
      baseUrl: 'http://cloud.invalid',
      model: 'model-b',
    );
    final env = await _boot(
      profiles: [profileA, profileB],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3021);
    final pathB = _writeWav(3022);
    await _prepare(c, paths: [pathA, pathB]);
    final destA = env.service.localTranscriptionDestination!;
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    expect(await c.setActiveAsrProfile('p_b'), isTrue);
    final destB = env.service.localTranscriptionDestination!;
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    expect(destB.host, 'cloud.invalid');
    expect(http.refused, isEmpty);
    expect(http.requests.any((u) => u.host == 'cloud.invalid'), isFalse);
    expect(serverA.totalTranscriptionRequests, 1);
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: destB,
      remaining: [pathA, pathB],
    );
    _expectPending(
      c,
      remaining: [pathA, pathB],
      previous: destA,
      next: destB,
    );
    expect(c.transcriptForPath(pathA), isNull);
    expect(c.transcriptForPath(pathB), isNull);
  });

  test('two cloud profiles on loopback switch mid-batch pauses before the second request', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    serverB.transcriptionText = (_) => 'from-b';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final profileA = _openAiProfile(
      id: 'p_a',
      label: 'Service A',
      baseUrl: serverA.baseUrl,
      model: 'model-a',
    );
    final profileB = _openAiProfile(
      id: 'p_b',
      label: 'Service B',
      baseUrl: serverB.baseUrl,
      model: 'model-b',
    );
    final env = await _boot(
      profiles: [profileA, profileB],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3031);
    final pathB = _writeWav(3032);
    await _prepare(c, paths: [pathA, pathB]);
    final destA = env.service.localTranscriptionDestination!;
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    expect(await c.setActiveAsrProfile('p_b'), isTrue);
    final destB = env.service.localTranscriptionDestination!;
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(http.requestsTo(serverA.port), 1);
    expect(http.requestsTo(serverB.port), 0);
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: destB,
      remaining: [pathA, pathB],
    );
    _expectPending(
      c,
      remaining: [pathA, pathB],
      previous: destA,
      next: destB,
    );
    expect(destA.model, 'model-a');
    expect(destB.model, 'model-b');
    expect(c.transcriptForPath(pathA), isNull);
    expect(c.transcriptForPath(pathB), isNull);
  });

  test('editing the active profile base URL to another server mid-batch pauses', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    serverB.transcriptionText = (_) => 'from-b';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final profileA = _openAiProfile(
      id: 'p_a',
      label: 'Service A',
      baseUrl: serverA.baseUrl,
      model: 'model-a',
    );
    final env = await _boot(
      profiles: [profileA],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3041);
    final pathB = _writeWav(3042);
    await _prepare(c, paths: [pathA, pathB]);
    final destA = env.service.localTranscriptionDestination!;
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    final saved = await c.saveAsrProfile(
      profile: profileA.copyWith(baseUrl: serverB.baseUrl),
    );
    expect(saved.ok, isTrue, reason: saved.message);
    final destAfter = env.service.localTranscriptionDestination!;
    expect(destAfter, isNot(equals(destA)));
    expect(destAfter.port, serverB.port);
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(http.requestsTo(serverB.port), 0);
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: destAfter,
      remaining: [pathA, pathB],
    );
    _expectPending(
      c,
      remaining: [pathA, pathB],
      previous: destA,
      next: destAfter,
    );
    expect(c.transcriptForPath(pathA), isNull);
    expect(c.transcriptForPath(pathB), isNull);
  });

  test('turning ASR off mid-batch pauses the armed batch with destination off', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    serverB.transcriptionText = (_) => 'from-b';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final profileA = _inferenceProfile(baseUrl: serverA.baseUrl);
    final profileB = _openAiProfile(
      id: 'p_b',
      label: 'Service B',
      baseUrl: serverB.baseUrl,
      model: 'model-b',
    );
    final env = await _boot(
      profiles: [profileA, profileB],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3051);
    final pathB = _writeWav(3052);
    await _prepare(c, paths: [pathA, pathB]);
    await c.setAsrEnabled(true);
    expect(c.asrEnabled, isTrue);
    final destA = env.service.localTranscriptionDestination!;
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    await c.setAsrEnabled(false);
    expect(c.asrEnabled, isFalse);
    expect(env.service.localTranscriptionDestination, destA);
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: null,
      remaining: [pathA, pathB],
      destinationOff: true,
    );
    _expectPending(
      c,
      remaining: [pathA, pathB],
      previous: destA,
      next: null,
      destinationOff: true,
    );
    expect(
      describeTranscriptionDestination(
        _zh,
        outcome.newDestination,
        off: outcome.destinationOff,
      ),
      _zh.libraryAsrDestinationOff,
    );
    expect(c.transcriptForPath(pathA), isNull);
    expect(c.transcriptForPath(pathB), isNull);
  });

  test('cancelling remaining items from a paused batch clears the pending approval', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    serverB.transcriptionText = (_) => 'from-b';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final profileA = _openAiProfile(
      id: 'p_a',
      label: 'Service A',
      baseUrl: serverA.baseUrl,
      model: 'model-a',
    );
    final profileB = _openAiProfile(
      id: 'p_b',
      label: 'Service B',
      baseUrl: serverB.baseUrl,
      model: 'model-b',
    );
    final env = await _boot(
      profiles: [profileA, profileB],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3061);
    final pathB = _writeWav(3062);
    await _prepare(c, paths: [pathA, pathB]);
    final destA = env.service.localTranscriptionDestination!;
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    expect(await c.setActiveAsrProfile('p_b'), isTrue);
    final destB = env.service.localTranscriptionDestination!;
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: destB,
      remaining: [pathA, pathB],
    );
    _expectPending(
      c,
      remaining: [pathA, pathB],
      previous: destA,
      next: destB,
    );
    expect(c.cancelPendingTranscriptionDestination(), [pathA, pathB]);
    expect(c.pendingTranscriptionApproval, isNull);
    expect(c.cancelPendingTranscriptionDestination(), isEmpty);
    await pumpEventQueue();
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(http.requestsTo(serverB.port), 0);
    expect(c.batchTranscriptionActive, isFalse);
    expect(c.transcriptForPath(pathA), isNull);
    expect(c.transcriptForPath(pathB), isNull);

    // An explicit new batch after cancelling runs normally on the active
    // profile and needs no pending approval.
    final retry = await c.transcribeLocalExports([pathA, pathB]);
    expect(retry.transcribed, 2);
    expect(retry.failed, isEmpty);
    expect(retry.destinationChanged, isFalse);
    expect(retry.remainingPaths, isEmpty);
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 2);
    expect(c.transcriptForPath(pathA), 'from-b');
    expect(c.transcriptForPath(pathB), 'from-b');
    expect(c.pendingTranscriptionApproval, isNull);
  });

  test('approving the pending destination sends the remaining items once to the new service', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    serverB.transcriptionText = (_) => 'from-b';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final profileA = _openAiProfile(
      id: 'p_a',
      label: 'Service A',
      baseUrl: serverA.baseUrl,
      model: 'model-a',
    );
    final profileB = _openAiProfile(
      id: 'p_b',
      label: 'Service B',
      baseUrl: serverB.baseUrl,
      model: 'model-b',
    );
    final env = await _boot(
      profiles: [profileA, profileB],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3071);
    final pathB = _writeWav(3072);
    await _prepare(c, paths: [pathA, pathB]);
    final destA = env.service.localTranscriptionDestination!;
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    expect(await c.setActiveAsrProfile('p_b'), isTrue);
    final destB = env.service.localTranscriptionDestination!;
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: destB,
      remaining: [pathA, pathB],
    );
    _expectPending(
      c,
      remaining: [pathA, pathB],
      previous: destA,
      next: destB,
    );
    final resumed = await c.approvePendingTranscriptionDestination();
    expect(resumed, isNotNull);
    expect(resumed!.transcribed, 2);
    expect(resumed.failed, isEmpty);
    expect(resumed.cancelled, isFalse);
    expect(resumed.destinationChanged, isFalse);
    expect(resumed.destinationOff, isFalse);
    expect(resumed.remainingPaths, isEmpty);
    expect(c.pendingTranscriptionApproval, isNull);
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 2);
    expect(http.requestsTo(serverA.port), 1);
    expect(http.requestsTo(serverB.port), 2);
    // The first item's aborted result from A is absent: both transcripts come
    // from B.
    expect(c.transcriptForPath(pathA), 'from-b');
    expect(c.transcriptForPath(pathB), 'from-b');
    expect(c.transcriptForPath(pathA), isNot('from-a'));
    final stored = await TranscriptStore.load();
    expect(stored.byPath[pathA], 'from-b');
    expect(stored.byPath[pathB], 'from-b');
  });

  test('changing the destination again before approval keeps the original as previous destination', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    final serverC = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    serverB.transcriptionText = (_) => 'from-b';
    serverC.transcriptionText = (_) => 'from-c';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final profileA = _openAiProfile(
      id: 'p_a',
      label: 'Service A',
      baseUrl: serverA.baseUrl,
      model: 'model-a',
    );
    final profileB = _openAiProfile(
      id: 'p_b',
      label: 'Service B',
      baseUrl: serverB.baseUrl,
      model: 'model-b',
    );
    final profileC = _openAiProfile(
      id: 'p_c',
      label: 'Service C',
      baseUrl: serverC.baseUrl,
      model: 'model-c',
    );
    final env = await _boot(
      profiles: [profileA, profileB, profileC],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB, serverC],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3081);
    final pathB = _writeWav(3082);
    await _prepare(c, paths: [pathA, pathB]);
    final destA = env.service.localTranscriptionDestination!;
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    expect(await c.setActiveAsrProfile('p_b'), isTrue);
    final destB = env.service.localTranscriptionDestination!;
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: destB,
      remaining: [pathA, pathB],
    );
    expect(await c.setActiveAsrProfile('p_c'), isTrue);
    final destC = env.service.localTranscriptionDestination!;
    final again = await c.approvePendingTranscriptionDestination();
    expect(again, isNotNull);
    _expectPausedOutcome(
      again!,
      previous: destA,
      next: destC,
      remaining: [pathA, pathB],
    );
    _expectPending(
      c,
      remaining: [pathA, pathB],
      previous: destA,
      next: destC,
    );
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(serverC.totalTranscriptionRequests, 0);
    expect(http.requests, hasLength(1));
    final resumed = await c.approvePendingTranscriptionDestination();
    expect(resumed, isNotNull);
    expect(resumed!.transcribed, 2);
    expect(resumed.failed, isEmpty);
    expect(resumed.destinationChanged, isFalse);
    expect(resumed.remainingPaths, isEmpty);
    expect(c.pendingTranscriptionApproval, isNull);
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(serverC.totalTranscriptionRequests, 2);
    expect(c.transcriptForPath(pathA), 'from-c');
    expect(c.transcriptForPath(pathB), 'from-c');
  });

  test('returning to the original destination after a second change approves on it without re-prompt', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    final serverC = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    serverB.transcriptionText = (_) => 'from-b';
    serverC.transcriptionText = (_) => 'from-c';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final profileA = _openAiProfile(
      id: 'p_a',
      label: 'Service A',
      baseUrl: serverA.baseUrl,
      model: 'model-a',
    );
    final profileB = _openAiProfile(
      id: 'p_b',
      label: 'Service B',
      baseUrl: serverB.baseUrl,
      model: 'model-b',
    );
    final profileC = _openAiProfile(
      id: 'p_c',
      label: 'Service C',
      baseUrl: serverC.baseUrl,
      model: 'model-c',
    );
    final env = await _boot(
      profiles: [profileA, profileB, profileC],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB, serverC],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3091);
    final pathB = _writeWav(3092);
    await _prepare(c, paths: [pathA, pathB]);
    final destA = env.service.localTranscriptionDestination!;
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    expect(await c.setActiveAsrProfile('p_b'), isTrue);
    final destB = env.service.localTranscriptionDestination!;
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: destB,
      remaining: [pathA, pathB],
    );
    expect(await c.setActiveAsrProfile('p_c'), isTrue);
    final destC = env.service.localTranscriptionDestination!;
    final again = await c.approvePendingTranscriptionDestination();
    expect(again, isNotNull);
    _expectPausedOutcome(
      again!,
      previous: destA,
      next: destC,
      remaining: [pathA, pathB],
    );
    expect(await c.setActiveAsrProfile('p_a'), isTrue);
    final approved = await c.approvePendingTranscriptionDestination();
    expect(approved, isNotNull);
    expect(approved!.transcribed, 2);
    expect(approved.failed, isEmpty);
    expect(approved.destinationChanged, isFalse);
    expect(approved.remainingPaths, isEmpty);
    expect(c.pendingTranscriptionApproval, isNull);
    expect(serverA.totalTranscriptionRequests, 3);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(serverC.totalTranscriptionRequests, 0);
    expect(c.transcriptForPath(pathA), 'from-a');
    expect(c.transcriptForPath(pathB), 'from-a');
  });

  test('switching away and back before approval runs the remaining items on the original destination', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    serverB.transcriptionText = (_) => 'from-b';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final profileA = _openAiProfile(
      id: 'p_a',
      label: 'Service A',
      baseUrl: serverA.baseUrl,
      model: 'model-a',
    );
    final profileB = _openAiProfile(
      id: 'p_b',
      label: 'Service B',
      baseUrl: serverB.baseUrl,
      model: 'model-b',
    );
    final env = await _boot(
      profiles: [profileA, profileB],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3101);
    final pathB = _writeWav(3102);
    await _prepare(c, paths: [pathA, pathB]);
    final destA = env.service.localTranscriptionDestination!;
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    expect(await c.setActiveAsrProfile('p_b'), isTrue);
    final destB = env.service.localTranscriptionDestination!;
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: destB,
      remaining: [pathA, pathB],
    );
    expect(await c.setActiveAsrProfile('p_a'), isTrue);
    final approved = await c.approvePendingTranscriptionDestination();
    expect(approved, isNotNull);
    expect(approved!.transcribed, 2);
    expect(approved.failed, isEmpty);
    expect(approved.destinationChanged, isFalse);
    expect(approved.destinationOff, isFalse);
    expect(approved.remainingPaths, isEmpty);
    expect(c.pendingTranscriptionApproval, isNull);
    expect(serverA.totalTranscriptionRequests, 3);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(http.requestsTo(serverB.port), 0);
    expect(c.transcriptForPath(pathA), 'from-a');
    expect(c.transcriptForPath(pathB), 'from-a');
  });

  test('non-identity profile edits mid-batch complete on the original destination', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final profileA = _inferenceProfile(baseUrl: serverA.baseUrl);
    final profileB = _openAiProfile(
      id: 'p_b',
      label: 'Service B',
      baseUrl: serverB.baseUrl,
      model: 'model-b',
    );
    final env = await _boot(
      profiles: [profileA, profileB],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3111);
    final pathB = _writeWav(3112);
    await _prepare(c, paths: [pathA, pathB]);
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    final edits = <AsrProfile>[
      profileA.copyWith(timeoutMs: 45000),
      profileA.copyWith(timeoutMs: 45000, chunkSeconds: 12),
      profileA.copyWith(timeoutMs: 45000, chunkSeconds: 12, language: 'en'),
      profileA.copyWith(
        timeoutMs: 45000,
        chunkSeconds: 12,
        language: 'en',
        label: 'Renamed A',
      ),
    ];
    for (final next in edits) {
      final saved = await c.saveAsrProfile(profile: next);
      expect(saved.ok, isTrue, reason: saved.message);
    }
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    expect(outcome.transcribed, 2);
    expect(outcome.failed, isEmpty);
    expect(outcome.remainingPaths, isEmpty);
    expect(outcome.destinationChanged, isFalse);
    expect(outcome.destinationOff, isFalse);
    expect(c.pendingTranscriptionApproval, isNull);
    expect(serverA.totalTranscriptionRequests, 2);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(http.requestsTo(serverB.port), 0);
    expect(http.aborted, isEmpty);
    expect(c.transcriptForPath(pathA), 'from-a');
    expect(c.transcriptForPath(pathB), 'from-a');
  });

  test('non-active profile edit mid-batch completes on the original destination', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final profileB = _openAiProfile(
      id: 'p_b',
      label: 'Service B',
      baseUrl: serverB.baseUrl,
      model: 'model-b',
    );
    final env = await _boot(
      profiles: [_inferenceProfile(baseUrl: serverA.baseUrl), profileB],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3121);
    final pathB = _writeWav(3122);
    await _prepare(c, paths: [pathA, pathB]);
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    final saved = await c.saveAsrProfile(
      profile: profileB.copyWith(label: 'Edited B', model: 'other-model'),
    );
    expect(saved.ok, isTrue, reason: saved.message);
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    expect(outcome.transcribed, 2);
    expect(outcome.failed, isEmpty);
    expect(outcome.remainingPaths, isEmpty);
    expect(outcome.destinationChanged, isFalse);
    expect(c.pendingTranscriptionApproval, isNull);
    expect(serverA.totalTranscriptionRequests, 2);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(http.aborted, isEmpty);
  });

  test('turning ASR on mid-batch completes on the original destination', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final env = await _boot(
      profiles: [
        _inferenceProfile(baseUrl: serverA.baseUrl),
        _openAiProfile(
          id: 'p_b',
          label: 'Service B',
          baseUrl: serverB.baseUrl,
          model: 'model-b',
        ),
      ],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3131);
    final pathB = _writeWav(3132);
    await _prepare(c, paths: [pathA, pathB]);
    expect(c.asrEnabled, isFalse);
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    await c.setAsrEnabled(true);
    expect(c.asrEnabled, isTrue);
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    expect(outcome.transcribed, 2);
    expect(outcome.failed, isEmpty);
    expect(outcome.remainingPaths, isEmpty);
    expect(outcome.destinationChanged, isFalse);
    expect(outcome.destinationOff, isFalse);
    expect(c.pendingTranscriptionApproval, isNull);
    expect(serverA.totalTranscriptionRequests, 2);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(c.transcriptForPath(pathA), 'from-a');
    expect(c.transcriptForPath(pathB), 'from-a');
  });

  test('switching profile away and back while a request is held completes on the original destination', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    final http = _RecordingHttpClient();
    final holdEntered = Completer<void>();
    final holdRelease = Completer<void>();
    var held = false;
    addTearDown(() {
      if (!holdRelease.isCompleted) holdRelease.complete();
    });
    http.beforeForward = (uri, abort) async {
      if (uri.port != serverA.port || held) return;
      held = true;
      if (!holdEntered.isCompleted) holdEntered.complete();
      await holdRelease.future;
    };
    final env = await _boot(
      profiles: [
        _openAiProfile(
          id: 'p_a',
          label: 'Service A',
          baseUrl: serverA.baseUrl,
          model: 'model-a',
        ),
        _openAiProfile(
          id: 'p_b',
          label: 'Service B',
          baseUrl: serverB.baseUrl,
          model: 'model-b',
        ),
      ],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3141);
    final pathB = _writeWav(3142);
    await _prepare(c, paths: [pathA, pathB]);
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await holdEntered.future.timeout(const Duration(seconds: 5));
    expect(await c.setActiveAsrProfile('p_b'), isTrue);
    expect(await c.setActiveAsrProfile('p_a'), isTrue);
    holdRelease.complete();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    expect(outcome.transcribed, 2);
    expect(outcome.failed, isEmpty);
    expect(outcome.remainingPaths, isEmpty);
    expect(outcome.destinationChanged, isFalse);
    expect(outcome.destinationOff, isFalse);
    expect(c.pendingTranscriptionApproval, isNull);
    expect(serverA.totalTranscriptionRequests, 2);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(http.requestsTo(serverB.port), 0);
    expect(http.aborted, isEmpty);
    expect(c.transcriptForPath(pathA), 'from-a');
    expect(c.transcriptForPath(pathB), 'from-a');
  });

  test('observed round trip pauses on the original destination and approves without re-prompt', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (upload) =>
        upload.index == 0 ? 'from-a-first' : 'from-a-again';
    serverB.transcriptionText = (_) => 'from-b';
    final holdEntered = Completer<void>();
    final holdRelease = Completer<void>();
    var held = false;
    addTearDown(() {
      if (!holdRelease.isCompleted) holdRelease.complete();
    });
    final http = _RecordingHttpClient();
    http.beforeForward = (uri, abort) async {
      if (uri.port != serverA.port || held) return;
      if (http.forwardedTo(serverA.port) != 1) return;
      held = true;
      if (!holdEntered.isCompleted) holdEntered.complete();
      final cancelled = Completer<void>();
      abort?.whenAborted.then((_) {
        if (!cancelled.isCompleted) cancelled.complete();
      });
      await Future.any<void>([cancelled.future, holdRelease.future]);
      if (abort?.isAborted ?? false) {
        throw const AsrRequestCancelledException();
      }
    };
    final env = await _boot(
      profiles: [
        _openAiProfile(
          id: 'p_a',
          label: 'Service A',
          baseUrl: serverA.baseUrl,
          model: 'model-a',
        ),
        _openAiProfile(
          id: 'p_b',
          label: 'Service B',
          baseUrl: serverB.baseUrl,
          model: 'model-b',
        ),
      ],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3151);
    final pathB = _writeWav(3152);
    await _prepare(c, paths: [pathA, pathB]);
    final destA = env.service.localTranscriptionDestination!;
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await holdEntered.future.timeout(const Duration(seconds: 5));
    expect(await c.setActiveAsrProfile('p_b'), isTrue);
    final destB = env.service.localTranscriptionDestination!;
    try {
      await waitUntil(
        () => http.aborted.isNotEmpty,
        timeout: const Duration(seconds: 5),
        reason: 'in-flight request abort after destination change',
      );
    } catch (_) {
      // Drain the held request so the failure is reported cleanly.
      await c.setActiveAsrProfile('p_a');
      if (!holdRelease.isCompleted) holdRelease.complete();
      await batch.timeout(const Duration(seconds: 10));
      fail('expected the in-flight request to abort after the destination change');
    }
    expect(await c.setActiveAsrProfile('p_a'), isTrue);
    holdRelease.complete();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: destB,
      remaining: [pathB],
      transcribed: 1,
    );
    expect(http.forwardedTo(serverA.port), 1);
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(http.requestsTo(serverB.port), 0);
    expect(c.transcriptForPath(pathA), 'from-a-first');
    expect(c.transcriptForPath(pathB), isNull);
    _expectPending(
      c,
      remaining: [pathB],
      previous: destA,
      next: destB,
    );
    final resumed = await c.approvePendingTranscriptionDestination();
    expect(resumed, isNotNull);
    expect(resumed!.transcribed, 1);
    expect(resumed.failed, isEmpty);
    expect(resumed.destinationChanged, isFalse);
    expect(resumed.remainingPaths, isEmpty);
    expect(c.pendingTranscriptionApproval, isNull);
    expect(serverA.totalTranscriptionRequests, 2);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(http.forwardedTo(serverA.port), 2);
    expect(c.transcriptForPath(pathA), 'from-a-first');
    expect(c.transcriptForPath(pathB), 'from-a-again');
  });

  test('local engine restart during a batch does not pause and uses the new runtime', () async {
    final engineServer1 = await FakeAsrServer.start();
    final engineServer2 = await FakeAsrServer.start();
    final gate = _FirstUploadGate(engineServer1);
    addTearDown(gate.releaseNow);
    const tokenOne = 'token-one-0123456789';
    const tokenTwo = 'token-two-0123456789';
    final rig = _EngineRig(
      port: engineServer1.port,
      ports: [engineServer1.port, engineServer2.port],
      tokens: [tokenOne, tokenTwo],
    );
    final modelStore = _FakeModelStore(readyDirectoryPath: _fakeModelDirectory);
    final http = _RecordingHttpClient();
    final env = await _boot(
      profiles: [_localEngineProfile()],
      activeProfileId: AsrLocalEngineOptions.profileId,
      http: http,
      servers: [engineServer1, engineServer2],
      rig: rig,
      modelStore: modelStore,
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3161);
    final pathB = _writeWav(3162);
    await _prepare(c, paths: [pathA, pathB]);
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    expect(rig.processes, isNotEmpty);
    rig.processes.first.finish(1);
    await waitUntil(
      () =>
          rig.processes.length >= 2 &&
          rig.engine.health.value.state == TranscriptionEngineState.ready,
      timeout: const Duration(seconds: 5),
      reason: 'restarted stub engine ready',
    );
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 15));
    expect(rig.launches.length, greaterThanOrEqualTo(2));
    expect(outcome.transcribed, 2);
    expect(outcome.failed, isEmpty);
    expect(outcome.remainingPaths, isEmpty);
    expect(outcome.destinationChanged, isFalse);
    expect(outcome.destinationOff, isFalse);
    expect(c.pendingTranscriptionApproval, isNull);
    expect(engineServer1.inferenceRequests, 1);
    expect(engineServer2.inferenceRequests, 1);
    final tokenHeader = AsrLocalEngineOptions.tokenHeader.toLowerCase();
    expect(engineServer1.inferenceBatches.single.headers[tokenHeader], [
      tokenOne,
    ]);
    expect(engineServer2.inferenceBatches.single.headers[tokenHeader], [
      tokenTwo,
    ]);
  });

  test('model edit mid-batch pauses with the new model as destination', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final profileA = _openAiProfile(
      id: 'p_a',
      label: 'Service A',
      baseUrl: serverA.baseUrl,
      model: 'model-one',
    );
    final env = await _boot(
      profiles: [
        profileA,
        _openAiProfile(
          id: 'p_b',
          label: 'Service B',
          baseUrl: serverB.baseUrl,
          model: 'model-b',
        ),
      ],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3171);
    final pathB = _writeWav(3172);
    await _prepare(c, paths: [pathA, pathB]);
    final destA = env.service.localTranscriptionDestination!;
    expect(destA.model, 'model-one');
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    final saved = await c.saveAsrProfile(
      profile: profileA.copyWith(model: 'model-two'),
    );
    expect(saved.ok, isTrue, reason: saved.message);
    final destAfter = env.service.localTranscriptionDestination!;
    expect(destAfter.model, 'model-two');
    expect(destAfter, isNot(equals(destA)));
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: destAfter,
      remaining: [pathA, pathB],
    );
    _expectPending(
      c,
      remaining: [pathA, pathB],
      previous: destA,
      next: destAfter,
    );
    expect(
      describeTranscriptionDestination(_zh, destA, off: false),
      describeTranscriptionDestination(_zh, destAfter, off: false),
    );
    expect(
      describeTranscriptionDestinationChange(_zh, destA, destAfter),
      _zh.libraryAsrDestinationChangeModel,
    );
    expect(c.transcriptForPath(pathA), isNull);
    expect(c.transcriptForPath(pathB), isNull);
  });

  test('mode edit mid-batch pauses the batch', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final profileA = _inferenceProfile(baseUrl: serverA.baseUrl);
    final env = await _boot(
      profiles: [
        profileA,
        _openAiProfile(
          id: 'p_b',
          label: 'Service B',
          baseUrl: serverB.baseUrl,
          model: 'model-b',
        ),
      ],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3181);
    final pathB = _writeWav(3182);
    await _prepare(c, paths: [pathA, pathB]);
    final destA = env.service.localTranscriptionDestination!;
    expect(destA.mode, 'batch');
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    final saved = await c.saveAsrProfile(
      profile: profileA.copyWith(mode: AsrMode.auto),
    );
    expect(saved.ok, isTrue, reason: saved.message);
    final destAfter = env.service.localTranscriptionDestination!;
    expect(destAfter.mode, 'auto');
    expect(destAfter, isNot(equals(destA)));
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: destAfter,
      remaining: [pathA, pathB],
    );
    _expectPending(
      c,
      remaining: [pathA, pathB],
      previous: destA,
      next: destAfter,
    );
    expect(
      describeTranscriptionDestination(_zh, destA, off: false),
      describeTranscriptionDestination(_zh, destAfter, off: false),
    );
    expect(
      describeTranscriptionDestinationChange(_zh, destA, destAfter),
      _zh.libraryAsrDestinationChangeMode,
    );
  });

  test('protocol edit mid-batch pauses before the new protocol is used', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final profileA = _inferenceProfile(baseUrl: serverA.baseUrl);
    final env = await _boot(
      profiles: [
        profileA,
        _openAiProfile(
          id: 'p_b',
          label: 'Service B',
          baseUrl: serverB.baseUrl,
          model: 'model-b',
        ),
      ],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3191);
    final pathB = _writeWav(3192);
    await _prepare(c, paths: [pathA, pathB]);
    final destA = env.service.localTranscriptionDestination!;
    expect(destA.provider, AsrProviderIds.inference);
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    final saved = await c.saveAsrProfile(
      profile: profileA.copyWith(provider: AsrProviderIds.openAi),
    );
    expect(saved.ok, isTrue, reason: saved.message);
    final destAfter = env.service.localTranscriptionDestination!;
    expect(destAfter.provider, AsrProviderIds.openAi);
    expect(destAfter, isNot(equals(destA)));
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    expect(serverA.inferenceRequests, 1);
    expect(serverA.openAiTranscriptionRequests, 0);
    expect(serverB.totalTranscriptionRequests, 0);
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: destAfter,
      remaining: [pathA, pathB],
    );
    _expectPending(
      c,
      remaining: [pathA, pathB],
      previous: destA,
      next: destAfter,
    );
    expect(
      describeTranscriptionDestination(_zh, destA, off: false),
      describeTranscriptionDestination(_zh, destAfter, off: false),
    );
    expect(
      describeTranscriptionDestinationChange(_zh, destA, destAfter),
      _zh.libraryAsrDestinationChangeSettings,
    );
  });

  test('key write on the active profile mid-batch pauses the batch', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final profileA = _openAiProfile(
      id: 'p_a',
      label: 'Service A',
      baseUrl: serverA.baseUrl,
      model: 'model-a',
    );
    final env = await _boot(
      profiles: [
        profileA,
        _openAiProfile(
          id: 'p_b',
          label: 'Service B',
          baseUrl: serverB.baseUrl,
          model: 'model-b',
        ),
      ],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3201);
    final pathB = _writeWav(3202);
    await _prepare(c, paths: [pathA, pathB]);
    final destA = env.service.localTranscriptionDestination!;
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    const rotatedKey = 'sk-rotated-key-123';
    final saved = await c.saveAsrProfile(
      profile: profileA,
      secretFields: const AsrSecretBundle(apiKey: rotatedKey),
    );
    expect(saved.ok, isTrue, reason: saved.message);
    final destAfter = env.service.localTranscriptionDestination!;
    expect(destAfter, isNot(equals(destA)));
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: destAfter,
      remaining: [pathA, pathB],
    );
    _expectPending(
      c,
      remaining: [pathA, pathB],
      previous: destA,
      next: destAfter,
    );
    expect(destAfter.credentialScope, destA.credentialScope);
    expect(destAfter.credentialScope, 'p_a|memory:p_a');
    expect(destAfter.credentialVersion, destA.credentialVersion + 1);
    expect(
      destAfter,
      transcriptionDestinationForProfile(profileA, credentialVersion: 1),
    );
    expect(
      describeTranscriptionDestination(_zh, destA, off: false),
      describeTranscriptionDestination(_zh, destAfter, off: false),
    );
    expect(
      describeTranscriptionDestinationChange(_zh, destA, destAfter),
      _zh.libraryAsrDestinationChangeCredentials,
    );
    final rendered = describeTranscriptionDestination(
      _zh,
      destAfter,
      off: false,
    );
    expect(rendered, isNot(contains('sk-')));
    expect(rendered, isNot(contains('memory:')));
    expect(destAfter.toString(), isNot(contains('sk-')));
    expect(destAfter.toString(), isNot(contains('memory:')));
    expect(destAfter.toString(), isNot(contains('p_a|')));
    expect(c.transcriptForPath(pathA), isNull);
    expect(c.transcriptForPath(pathB), isNull);
  });

  test('key clear on the active profile mid-batch pauses the batch', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final profileA = _openAiProfile(
      id: 'p_a',
      label: 'Service A',
      baseUrl: serverA.baseUrl,
      model: 'model-a',
    );
    final env = await _boot(
      profiles: [
        profileA,
        _openAiProfile(
          id: 'p_b',
          label: 'Service B',
          baseUrl: serverB.baseUrl,
          model: 'model-b',
        ),
      ],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3211);
    final pathB = _writeWav(3212);
    await _prepare(c, paths: [pathA, pathB]);
    final destA = env.service.localTranscriptionDestination!;
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    final saved = await c.saveAsrProfile(profile: profileA, clearSecret: true);
    expect(saved.ok, isTrue, reason: saved.message);
    final destAfter = env.service.localTranscriptionDestination;
    expect(destAfter, isNotNull);
    expect(destAfter, isNot(equals(destA)));
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: destAfter,
      remaining: [pathA, pathB],
    );
    _expectPending(
      c,
      remaining: [pathA, pathB],
      previous: destA,
      next: destAfter,
    );
    expect(
      destAfter!.credentialScope,
      isNot(destA.credentialScope),
    );
    expect(
      describeTranscriptionDestination(_zh, destA, off: false),
      describeTranscriptionDestination(_zh, destAfter, off: false),
    );
    expect(
      describeTranscriptionDestinationChange(_zh, destA, destAfter),
      _zh.libraryAsrDestinationChangeCredentials,
    );
    expect(c.transcriptForPath(pathA), isNull);
    expect(c.transcriptForPath(pathB), isNull);
  });

  test('deleting the active profile mid-batch pauses an unarmed batch as unavailable', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final env = await _boot(
      profiles: [
        _inferenceProfile(baseUrl: serverA.baseUrl),
        _openAiProfile(
          id: 'p_b',
          label: 'Service B',
          baseUrl: serverB.baseUrl,
          model: 'model-b',
        ),
      ],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3221);
    final pathB = _writeWav(3222);
    await _prepare(c, paths: [pathA, pathB]);
    expect(c.asrEnabled, isFalse);
    final destA = env.service.localTranscriptionDestination!;
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    final deleted = await c.deleteAsrProfile('p_a');
    expect(deleted.ok, isTrue, reason: deleted.message);
    expect(env.service.localTranscriptionDestination, isNull);
    expect(c.asrEnabled, isFalse);
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: null,
      remaining: [pathA, pathB],
    );
    _expectPending(
      c,
      remaining: [pathA, pathB],
      previous: destA,
      next: null,
    );
    expect(
      describeTranscriptionDestination(
        _zh,
        outcome.newDestination,
        off: outcome.destinationOff,
      ),
      _zh.libraryAsrDestinationUnavailable,
    );
    expect(c.transcriptForPath(pathA), isNull);
    expect(c.transcriptForPath(pathB), isNull);
  });

  test('deleting the active profile mid-batch pauses an armed batch as destination off', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final env = await _boot(
      profiles: [
        _inferenceProfile(baseUrl: serverA.baseUrl),
        _openAiProfile(
          id: 'p_b',
          label: 'Service B',
          baseUrl: serverB.baseUrl,
          model: 'model-b',
        ),
      ],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3231);
    final pathB = _writeWav(3232);
    await _prepare(c, paths: [pathA, pathB]);
    await c.setAsrEnabled(true);
    expect(c.asrEnabled, isTrue);
    final destA = env.service.localTranscriptionDestination!;
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    final deleted = await c.deleteAsrProfile('p_a');
    expect(deleted.ok, isTrue, reason: deleted.message);
    expect(env.service.localTranscriptionDestination, isNull);
    expect(c.asrEnabled, isFalse);
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: null,
      remaining: [pathA, pathB],
      destinationOff: true,
    );
    _expectPending(
      c,
      remaining: [pathA, pathB],
      previous: destA,
      next: null,
      destinationOff: true,
    );
    expect(
      describeTranscriptionDestination(
        _zh,
        outcome.newDestination,
        off: outcome.destinationOff,
      ),
      _zh.libraryAsrDestinationOff,
    );
    expect(c.transcriptForPath(pathA), isNull);
    expect(c.transcriptForPath(pathB), isNull);
  });

  test('disposing a paused controller clears the pending approval and a new controller does not resume', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    serverB.transcriptionText = (_) => 'from-b';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final env = await _boot(
      profiles: [
        _openAiProfile(
          id: 'p_a',
          label: 'Service A',
          baseUrl: serverA.baseUrl,
          model: 'model-a',
        ),
        _openAiProfile(
          id: 'p_b',
          label: 'Service B',
          baseUrl: serverB.baseUrl,
          model: 'model-b',
        ),
      ],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service, autoDispose: false);
    addTearDown(c.dispose);
    final pathA = _writeWav(3241);
    final pathB = _writeWav(3242);
    await _prepare(c, paths: [pathA, pathB]);
    final destA = env.service.localTranscriptionDestination!;
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    expect(await c.setActiveAsrProfile('p_b'), isTrue);
    final destB = env.service.localTranscriptionDestination!;
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: destB,
      remaining: [pathA, pathB],
    );
    _expectPending(
      c,
      remaining: [pathA, pathB],
      previous: destA,
      next: destB,
    );
    c.dispose();
    expect(c.pendingTranscriptionApproval, isNull);

    final c2 = _controller(env.service);
    await c2.loadAsrSettings();
    await c2.loadAsrProfiles();
    expect(c2.pendingTranscriptionApproval, isNull);
    expect(c2.cancelPendingTranscriptionDestination(), isEmpty);
    await pumpEventQueue();
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(http.requests, hasLength(1));
    expect(c2.batchTranscriptionActive, isFalse);
    expect(c2.localTranscription.value, isNull);
    expect(c2.transcriptForPath(pathA), isNull);
    expect(c2.transcriptForPath(pathB), isNull);
  });

  test('local engine profile to cloud profile switch pauses before any cloud request', () async {
    final engineServer = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    engineServer.transcriptionText = (_) => 'from-engine';
    serverB.transcriptionText = (_) => 'from-b';
    final gate = _FirstUploadGate(engineServer);
    addTearDown(gate.releaseNow);
    final rig = _EngineRig(port: engineServer.port);
    final modelStore = _FakeModelStore(readyDirectoryPath: _fakeModelDirectory);
    final http = _RecordingHttpClient();
    final profileB = _openAiProfile(
      id: 'p_b',
      label: 'Service B',
      baseUrl: serverB.baseUrl,
      model: 'model-b',
    );
    final env = await _boot(
      profiles: [_localEngineProfile(), profileB],
      activeProfileId: AsrLocalEngineOptions.profileId,
      http: http,
      servers: [engineServer, serverB],
      rig: rig,
      modelStore: modelStore,
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3251);
    final pathB = _writeWav(3252);
    await _prepare(c, paths: [pathA, pathB]);
    final destA = env.service.localTranscriptionDestination!;
    expect(destA.isLocalEngine, isTrue);
    expect(destA.scheme, 'local-engine');
    expect(destA.engineKind, AsrLocalEngineOptions.enginePcm2text);
    expect(destA.host, '');
    expect(destA.port, -1);
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    expect(await c.setActiveAsrProfile('p_b'), isTrue);
    final destB = env.service.localTranscriptionDestination!;
    expect(destB, transcriptionDestinationForProfile(profileB, credentialVersion: 0));
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 15));
    expect(engineServer.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(http.requestsTo(engineServer.port), 1);
    expect(http.requestsTo(serverB.port), 0);
    expect(http.requests.map((u) => u.host), isNot(contains('cloud.invalid')));
    _expectPausedOutcome(
      outcome,
      previous: destA,
      next: destB,
      remaining: [pathA, pathB],
    );
    _expectPending(
      c,
      remaining: [pathA, pathB],
      previous: destA,
      next: destB,
    );
    expect(c.transcriptForPath(pathA), isNull);
    expect(c.transcriptForPath(pathB), isNull);
  });

  test('failed item before a paused batch stays in remaining and re-approval resends all three', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    serverB.transcriptionText = (_) => 'from-b';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final http = _RecordingHttpClient();
    final env = await _boot(
      profiles: [
        _inferenceProfile(baseUrl: serverA.baseUrl),
        _openAiProfile(
          id: 'p_b',
          label: 'Service B',
          baseUrl: serverB.baseUrl,
          model: 'model-b',
        ),
      ],
      activeProfileId: 'p_a',
      http: http,
      servers: [serverA, serverB],
    );
    final c = _controller(env.service);
    final pathA = _writeWav(3261);
    final pathB = _writeWav(3262);
    final missingPath = p.join(_exports.path, '3260_removed.wav');
    await _prepare(c, paths: [pathA, pathB]);
    final destA = env.service.localTranscriptionDestination!;
    final batch = c.transcribeLocalExports([missingPath, pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    expect(await c.setActiveAsrProfile('p_b'), isTrue);
    final destB = env.service.localTranscriptionDestination!;
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(outcome.destinationChanged, isTrue);
    expect(outcome.destinationOff, isFalse);
    expect(outcome.previousDestination, destA);
    expect(outcome.newDestination, destB);
    expect(outcome.transcribed, 0);
    expect(outcome.failed, hasLength(1));
    expect(outcome.failed.single.path, missingPath);
    expect(outcome.cancelled, isFalse);
    expect(outcome.remainingPaths, [missingPath, pathA, pathB]);
    _expectPending(
      c,
      remaining: [missingPath, pathA, pathB],
      previous: destA,
      next: destB,
    );
    expect(c.transcriptForPath(pathA), isNull);
    expect(c.transcriptForPath(pathB), isNull);

    final resumed = await c.approvePendingTranscriptionDestination();
    expect(resumed, isNotNull);
    expect(resumed!.transcribed, 2);
    expect(resumed.failed, hasLength(1));
    expect(resumed.failed.single.path, missingPath);
    expect(resumed.destinationChanged, isFalse);
    expect(resumed.remainingPaths, [missingPath]);
    expect(c.pendingTranscriptionApproval, isNull);
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 2);
    expect(c.transcriptForPath(pathA), 'from-b');
    expect(c.transcriptForPath(pathB), 'from-b');
  });
}
