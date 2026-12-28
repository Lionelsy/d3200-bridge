// Turning transcription off while an armed batch is running must pause as
// "destination off" even when the active profile's shutdown takes longer than
// the cancellation poll. Deleting the active local engine profile, selecting
// Off, or deleting a cloud profile whose credential status check is slow all
// clear the configured destination before the controller records that ASR is
// off; the paused outcome, the pending approval, and the approval result must
// still classify the pause as destination off and never run the remaining
// items while ASR is off.
//
// Every test is offline: loopback fake endpoints on port 0, temporary
// directories and a fake engine process.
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

/// Fake engine process that ignores SIGTERM and SIGKILL so the supervisor
/// runs both shutdown waits before stopping it (a helper whose shutdown
/// hangs). It is finished by the test environment teardown.
class _SlowStopProcess implements Process {
  _SlowStopProcess() {
    _stdin.stream.listen(stdinBytes.addAll);
  }

  @override
  final int pid = 4343;

  final StreamController<List<int>> _stdout = StreamController<List<int>>();
  final StreamController<List<int>> _stderr = StreamController<List<int>>();
  final StreamController<List<int>> _stdin = StreamController<List<int>>();
  final Completer<int> _exitCode = Completer<int>();
  final List<ProcessSignal> kills = <ProcessSignal>[];
  final List<int> stdinBytes = <int>[];
  late final IOSink _stdinSink = IOSink(_stdin.sink);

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
  _EngineRig({required int port}) : platform = _FakePlatform() {
    engine = TranscriptionEngineService.forTesting(
      launcher: (args) async {
        final process = _SlowStopProcess();
        processes.add(process);
        process.emit('pcm2text starting');
        process.emit('pcm2text model-loading');
        process.emit('pcm2text ready {"port":$port}');
        return process;
      },
      platform: platform,
      retryBase: const Duration(milliseconds: 1),
      readyTimeout: const Duration(seconds: 3),
      stableRun: const Duration(seconds: 30),
      maxRestartAttempts: 5,
      logSink: (_) {},
      tokenFactory: () => 'local-engine-token-0123456789abcdef',
    );
  }

  final _FakePlatform platform;
  final List<_SlowStopProcess> processes = <_SlowStopProcess>[];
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
    final path = readyPaths[model.id] ?? readyDirectoryPath;
    return path == null ? null : Directory(path);
  }
}

/// Bundle store whose existence check is slower than the 100 ms cancellation
/// poll, like a Keychain query that blocks behind the system daemon.
class _SlowExistsBundleStore extends MemoryAsrSecretBundleStore {
  @override
  Future<bool> exists() async {
    await Future<void>.delayed(const Duration(milliseconds: 150));
    return super.exists();
  }
}

class _Env {
  _Env({
    required this.service,
    required this.servers,
    required this.tempDir,
    this.engine,
    this.rig,
  });

  final AsrService service;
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
    await AsrProfileStore.debugDrainPendingWrites();
    AsrSecretSaveJournal.debugFileOverride = null;
    try {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    } catch (_) {}
  }
}

AsrProfile _openAiProfile({
  String id = 'p_a',
  String label = 'Service A',
  required String baseUrl,
  String model = 'model-a',
}) => AsrProfile(
  id: id,
  label: label,
  provider: AsrProviderIds.openAi,
  baseUrl: baseUrl,
  model: model,
  language: 'zh',
  mode: AsrMode.batch,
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
  List<FakeAsrServer> servers = const <FakeAsrServer>[],
  _EngineRig? rig,
  TranscriptionModelStore? modelStore,
  AsrSecretBundleStore? profileSecretStore,
}) async {
  final tempDir = await Directory.systemTemp.createTemp('anker_off_pause_');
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
  final memory = profileSecretStore ?? MemoryAsrSecretBundleStore();
  await memory.write(const AsrSecretBundle(apiKey: 'sk-profile'));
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
    retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
    logSink: (_) {},
    transcriptionEngineService: rig?.engine,
    transcriptionModelStore: modelStore,
  );
  final env = _Env(
    service: service,
    servers: servers,
    tempDir: tempDir,
    engine: rig?.engine,
    rig: rig,
  );
  addTearDown(env.dispose);
  return env;
}

RecorderController _controller(AsrService asr) {
  final c = RecorderController(
    ble: _NoopBle(),
    loadPersistedState: false,
    asrService: asr,
    persistedDeviceLoader: () async => (bound: false, device: null, info: null),
    audioProfileSink: (_) async {},
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
  );
  addTearDown(c.dispose);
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

Future<void> _expectOffPauseAndApproval(
  RecorderController c,
  BatchTranscriptionOutcome outcome,
  AsrService service,
  FakeAsrServer serverA,
  FakeAsrServer serverB,
  String pathA,
  String pathB,
  TranscriptionDestination destA,
) async {
  expect(serverA.totalTranscriptionRequests, 1);
  expect(serverB.totalTranscriptionRequests, 0);
  expect(outcome.destinationChanged, isTrue);
  expect(
    outcome.destinationOff,
    isTrue,
    reason: 'turning transcription off must pause as destination off',
  );
  expect(outcome.previousDestination, destA);
  expect(outcome.newDestination, isNull);
  expect(outcome.transcribed, 0);
  expect(outcome.failed, isEmpty);
  expect(outcome.remainingPaths, [pathA, pathB]);
  expect(c.transcriptForPath(pathA), isNull);
  expect(c.transcriptForPath(pathB), isNull);
  expect(
    describeTranscriptionDestination(
      _zh,
      outcome.newDestination,
      off: outcome.destinationOff,
    ),
    _zh.libraryAsrDestinationOff,
  );
  final pending = c.pendingTranscriptionApproval;
  expect(pending, isNotNull);
  expect(pending!.destinationOff, isTrue);
  expect(pending.previousDestination, destA);
  expect(pending.newDestination, isNull);
  expect(pending.remainingPaths, [pathA, pathB]);
  expect(c.asrEnabled, isFalse);
  final approved = await c.approvePendingTranscriptionDestination();
  expect(approved, isNotNull);
  expect(approved!.destinationChanged, isTrue);
  expect(approved.destinationOff, isTrue);
  expect(approved.transcribed, 0);
  expect(
    approved.failed,
    isEmpty,
    reason: 'approving an off pause cannot run the remaining items',
  );
  expect(approved.remainingPaths, [pathA, pathB]);
  expect(c.pendingTranscriptionApproval, isNotNull);
  expect(serverA.totalTranscriptionRequests, 1);
  expect(serverB.totalTranscriptionRequests, 0);
  expect(service.localTranscriptionDestination, isNull);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_off_pause_');
    _settingsDir = await Directory.systemTemp.createTemp(
      'anker_off_pause_settings_',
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

  test('armed delete of the active local engine profile pauses as destination off', () async {
    final engineServer = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    engineServer.transcriptionText = (_) => 'from-engine';
    serverB.transcriptionText = (_) => 'from-b';
    final gate = _FirstUploadGate(engineServer);
    addTearDown(gate.releaseNow);
    final rig = _EngineRig(port: engineServer.port);
    final modelStore = _FakeModelStore(
      readyDirectoryPath: _fakeModelDirectory,
    );
    final env = await _boot(
      profiles: [
        _localEngineProfile(),
        _openAiProfile(
          id: 'p_b',
          label: 'Service B',
          baseUrl: serverB.baseUrl,
          model: 'model-b',
        ),
      ],
      activeProfileId: AsrLocalEngineOptions.profileId,
      servers: [engineServer, serverB],
      rig: rig,
      modelStore: modelStore,
    );
    final c = _controller(env.service);
    final pathA = _writeWav(4401);
    final pathB = _writeWav(4402);
    await _prepare(c, paths: [pathA, pathB]);
    await c.setAsrEnabled(true);
    expect(c.asrEnabled, isTrue);
    final destA = env.service.localTranscriptionDestination!;
    expect(destA.isLocalEngine, isTrue);
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));

    final deleted = await c.deleteAsrProfile(
      AsrLocalEngineOptions.profileId,
    );
    expect(deleted.ok, isTrue, reason: deleted.message);
    expect(env.service.localTranscriptionDestination, isNull);
    expect(c.asrEnabled, isFalse);
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    await _expectOffPauseAndApproval(
      c,
      outcome,
      env.service,
      engineServer,
      serverB,
      pathA,
      pathB,
      destA,
    );
  });

  test('armed Off selection on the active local engine profile pauses as destination off', () async {
    final engineServer = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    engineServer.transcriptionText = (_) => 'from-engine';
    serverB.transcriptionText = (_) => 'from-b';
    final gate = _FirstUploadGate(engineServer);
    addTearDown(gate.releaseNow);
    final rig = _EngineRig(port: engineServer.port);
    final modelStore = _FakeModelStore(
      readyDirectoryPath: _fakeModelDirectory,
    );
    final env = await _boot(
      profiles: [
        _localEngineProfile(),
        _openAiProfile(
          id: 'p_b',
          label: 'Service B',
          baseUrl: serverB.baseUrl,
          model: 'model-b',
        ),
      ],
      activeProfileId: AsrLocalEngineOptions.profileId,
      servers: [engineServer, serverB],
      rig: rig,
      modelStore: modelStore,
    );
    final c = _controller(env.service);
    final pathA = _writeWav(4411);
    final pathB = _writeWav(4412);
    await _prepare(c, paths: [pathA, pathB]);
    await c.setAsrEnabled(true);
    expect(c.asrEnabled, isTrue);
    final destA = env.service.localTranscriptionDestination!;
    final batch = c.transcribeLocalExports([pathA, pathB]);
    await gate.entered.future.timeout(const Duration(seconds: 5));

    expect(await c.setActiveAsrProfile(null), isTrue);
    expect(env.service.localTranscriptionDestination, isNull);
    expect(c.asrEnabled, isFalse);
    gate.releaseNow();
    final outcome = await batch.timeout(const Duration(seconds: 10));
    await _expectOffPauseAndApproval(
      c,
      outcome,
      env.service,
      engineServer,
      serverB,
      pathA,
      pathB,
      destA,
    );
  });

  test('armed delete of the active cloud profile pauses as destination off when credential status is slow', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    serverB.transcriptionText = (_) => 'from-b';
    final gate = _FirstUploadGate(serverA);
    addTearDown(gate.releaseNow);
    final env = await _boot(
      profiles: [
        _openAiProfile(baseUrl: serverA.baseUrl, model: 'model-a'),
        _openAiProfile(
          id: 'p_b',
          label: 'Service B',
          baseUrl: serverB.baseUrl,
          model: 'model-b',
        ),
      ],
      activeProfileId: 'p_a',
      servers: [serverA, serverB],
      profileSecretStore: _SlowExistsBundleStore(),
    );
    final c = _controller(env.service);
    final pathA = _writeWav(4421);
    final pathB = _writeWav(4422);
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
    await _expectOffPauseAndApproval(
      c,
      outcome,
      env.service,
      serverA,
      serverB,
      pathA,
      pathB,
      destA,
    );
  });
}
