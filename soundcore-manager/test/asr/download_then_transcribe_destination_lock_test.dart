// Destination lock for download-then-transcribe.
//
// A download-then-transcribe task snapshots its authorized destination when
// it starts. If the active profile, its address, or the ASR on/off state
// changes during the BLE download, during the local-copy check, or while the
// first upload is in flight, the task pauses without contacting the new
// destination, keeps the downloaded file, and reports the previous and new
// destination. A batch started while the task is yielding keeps the single
// transcription job and the task fails busy instead of starting a second job.
//
// Every test is offline: loopback fake endpoints on port 0, temporary
// directories, and a recording HTTP client that refuses non-loopback hosts.
import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_destination.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_secret_bundle_store.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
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
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;
late Directory _exports;
late Directory _settingsDir;

final _zh = lookupAppLocalizations(const Locale('zh'));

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

String _writeWav(int fileId, {int frames = 8}) {
  final path = p.join(_exports.path, '$fileId.wav');
  File(path).writeAsBytesSync(wavForOpus(frames * opusFrameBytes), flush: true);
  return path;
}

class _NoopBle extends FakeBleServiceBase {
  _NoopBle({super.connectedFlag = false});

  @override
  Future<void> writeCommand(List<int> frame) async {}

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}

class _RecordingHttpClient extends AsrHttpClient {
  final List<Uri> requests = <Uri>[];
  final List<Uri> completed = <Uri>[];
  final List<Uri> refused = <Uri>[];
  final List<Uri> aborted = <Uri>[];

  int requestsTo(int port) => requests.where((u) => u.port == port).length;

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

class _Env {
  _Env({
    required this.service,
    required this.http,
    required this.servers,
    required this.tempDir,
  });

  final AsrService service;
  final _RecordingHttpClient http;
  final List<FakeAsrServer> servers;
  final Directory tempDir;

  Future<void> dispose() async {
    try {
      await service.dispose();
    } catch (_) {}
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

AsrProfile _openAiProfile({
  String id = 'p_a',
  String label = 'Service A',
  required String baseUrl,
  String model = 'model-a',
  AsrMode mode = AsrMode.batch,
}) => AsrProfile(
  id: id,
  label: label,
  provider: AsrProviderIds.openAi,
  baseUrl: baseUrl,
  model: model,
  language: 'zh',
  mode: mode,
  secretRef: AsrSecretRefs.memory(id),
);

Future<_Env> _boot({
  required List<AsrProfile> profiles,
  required String? activeProfileId,
  required _RecordingHttpClient http,
  required List<FakeAsrServer> servers,
}) async {
  final tempDir = await Directory.systemTemp.createTemp('anker_dtt_lock_');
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
  );
  final env = _Env(
    service: service,
    http: http,
    servers: servers,
    tempDir: tempDir,
  );
  addTearDown(env.dispose);
  return env;
}

class _DownloadTestableController extends RecorderController {
  _DownloadTestableController({
    required AsrService asrService,
    _NoopBle? ble,
  }) : super(
         ble: ble ?? _NoopBle(connectedFlag: true),
         loadPersistedState: false,
         asrService: asrService,
         persistedDeviceLoader: () async =>
             (bound: false, device: null, info: null),
         audioProfileSink: (_) async {},
         opusSampleProbe: (_) async => OpusSampleVerdict.ok,
       );

  bool canDownloadOverride = true;
  bool markPullResult = true;
  int downloadCalls = 0;
  Future<String?> Function(OfflineFileEntry file)? onDownloadFile;
  Future<void> Function(OfflineFileEntry file)? onBeforeDownloadFile;
  Future<void> Function()? onBeforeHasCompleteLocalExportCopy;

  @override
  bool get canDownloadOverBle => canDownloadOverride;

  @override
  Future<void> downloadFileOverBle(OfflineFileEntry file) async {
    downloadCalls++;
    final before = onBeforeDownloadFile;
    if (before != null) await before(file);
    final produced = await onDownloadFile?.call(file);
    if (produced != null) {
      localPathsByFileId[file.fileId] = produced;
      if (!exportedPaths.contains(produced)) {
        exportedPaths = [produced, ...exportedPaths];
      }
      errorMessage = null;
      if (markPullResult) {
        markManualPullSucceededForTesting();
      }
    } else {
      errorMessage = 'download failed';
    }
    notifyListeners();
  }

  @override
  Future<bool> hasCompleteLocalExportCopy(int fileId) async {
    final before = onBeforeHasCompleteLocalExportCopy;
    if (before != null) await before();
    return super.hasCompleteLocalExportCopy(fileId);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_dtt_destination_');
    _settingsDir = await Directory.systemTemp.createTemp(
      'anker_dtt_destination_settings_',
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

  test('destination change during BLE download pauses and keeps the downloaded file', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    serverB.transcriptionText = (_) => 'from-b';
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
    final c = _DownloadTestableController(asrService: env.service);
    addTearDown(c.dispose);
    await c.loadAsrSettings();
    await c.loadAsrProfiles();
    const fileId = 4101;
    final entry = OfflineFileEntry(fileId: fileId, sizeBytes: 160);
    c
      ..connected = true
      ..files = [entry];
    final downloadStarted = Completer<void>();
    final releaseDownload = Completer<void>();
    addTearDown(() {
      if (!releaseDownload.isCompleted) releaseDownload.complete();
    });
    c.onDownloadFile = (file) async {
      if (!downloadStarted.isCompleted) downloadStarted.complete();
      await releaseDownload.future;
      return _writeWav(file.fileId, frames: 8);
    };
    final destA = env.service.localTranscriptionDestination!;
    final future = c.downloadAndTranscribeDeviceFile(entry);
    await downloadStarted.future.timeout(const Duration(seconds: 5));
    expect(await c.setActiveAsrProfile('p_b'), isTrue);
    final destB = env.service.localTranscriptionDestination!;
    releaseDownload.complete();
    final outcome = await future.timeout(const Duration(seconds: 10));
    final localPath = p.join(_exports.path, '$fileId.wav');
    expect(outcome.status, LocalTranscriptionStatus.destinationChanged);
    expect(outcome.destinationChanged, isTrue);
    expect(outcome.destinationOff, isFalse);
    expect(outcome.text, isEmpty);
    expect(outcome.remainingPaths, [localPath]);
    expect(outcome.previousDestination, destA);
    expect(outcome.newDestination, destB);
    expect(
      outcome.previousDestination,
      transcriptionDestinationForProfile(profileA, credentialVersion: 0),
    );
    expect(
      outcome.newDestination,
      transcriptionDestinationForProfile(profileB, credentialVersion: 0),
    );
    expect(outcome.message, isNotEmpty);
    expect(outcome.message, contains(profileB.label));
    expect(outcome.message, isNot(contains('sk-')));
    expect(http.requests, isEmpty);
    expect(serverA.totalTranscriptionRequests, 0);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(c.downloadCalls, 1);
    expect(File(localPath).existsSync(), isTrue);
    expect(c.localPathsByFileId[fileId], localPath);
    expect(c.exportedPaths, contains(localPath));
    expect(c.transcriptForPath(localPath), isNull);
    expect(c.transcriptForFileId(fileId), isNull);
    expect(c.pendingTranscriptionApproval, isNull);
    final stored = await TranscriptStore.load();
    expect(stored.byPath[localPath], isNull);
    expect(stored.byFileId[fileId], isNull);
  });

  test('turning ASR off during BLE download pauses with destination off', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    serverB.transcriptionText = (_) => 'from-b';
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
    final c = _DownloadTestableController(asrService: env.service);
    addTearDown(c.dispose);
    await c.loadAsrSettings();
    await c.loadAsrProfiles();
    await c.setAsrEnabled(true);
    expect(c.asrEnabled, isTrue);
    const fileId = 4102;
    final entry = OfflineFileEntry(fileId: fileId, sizeBytes: 160);
    c
      ..connected = true
      ..files = [entry];
    final downloadStarted = Completer<void>();
    final releaseDownload = Completer<void>();
    addTearDown(() {
      if (!releaseDownload.isCompleted) releaseDownload.complete();
    });
    c.onDownloadFile = (file) async {
      if (!downloadStarted.isCompleted) downloadStarted.complete();
      await releaseDownload.future;
      return _writeWav(file.fileId, frames: 8);
    };
    final destA = env.service.localTranscriptionDestination!;
    final future = c.downloadAndTranscribeDeviceFile(entry);
    await downloadStarted.future.timeout(const Duration(seconds: 5));
    await c.setAsrEnabled(false);
    expect(c.asrEnabled, isFalse);
    releaseDownload.complete();
    final outcome = await future.timeout(const Duration(seconds: 10));
    final localPath = p.join(_exports.path, '$fileId.wav');
    expect(outcome.status, LocalTranscriptionStatus.destinationChanged);
    expect(outcome.destinationChanged, isTrue);
    expect(outcome.destinationOff, isTrue);
    expect(outcome.text, isEmpty);
    expect(outcome.remainingPaths, [localPath]);
    expect(outcome.previousDestination, destA);
    expect(outcome.newDestination, isNull);
    expect(outcome.message, contains(_zh.libraryAsrDestinationOff));
    expect(
      outcome.message,
      isNot(contains(_zh.libraryAsrDestinationUnavailable)),
    );
    expect(http.requests, isEmpty);
    expect(serverA.totalTranscriptionRequests, 0);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(c.downloadCalls, 1);
    expect(File(localPath).existsSync(), isTrue);
    expect(c.localPathsByFileId[fileId], localPath);
    expect(c.exportedPaths, contains(localPath));
    expect(c.transcriptForPath(localPath), isNull);
    expect(c.transcriptForFileId(fileId), isNull);
    expect(c.pendingTranscriptionApproval, isNull);
  });

  test('destination change during the upload phase after the pull pauses', () async {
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
    final c = _DownloadTestableController(asrService: env.service);
    addTearDown(c.dispose);
    await c.loadAsrSettings();
    await c.loadAsrProfiles();
    const fileId = 4103;
    final entry = OfflineFileEntry(fileId: fileId, sizeBytes: 160);
    c
      ..connected = true
      ..files = [entry];
    c.onDownloadFile = (file) async => _writeWav(file.fileId, frames: 8);
    final destA = env.service.localTranscriptionDestination!;
    final future = c.downloadAndTranscribeDeviceFile(entry);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    expect(await c.setActiveAsrProfile('p_b'), isTrue);
    final destB = env.service.localTranscriptionDestination!;
    gate.releaseNow();
    final outcome = await future.timeout(const Duration(seconds: 10));
    final localPath = p.join(_exports.path, '$fileId.wav');
    expect(outcome.status, LocalTranscriptionStatus.destinationChanged);
    expect(outcome.destinationChanged, isTrue);
    expect(outcome.destinationOff, isFalse);
    expect(outcome.text, isEmpty);
    expect(outcome.remainingPaths, [localPath]);
    expect(outcome.previousDestination, destA);
    expect(outcome.newDestination, destB);
    expect(
      outcome.newDestination,
      transcriptionDestinationForProfile(profileB, credentialVersion: 0),
    );
    expect(outcome.message, contains(profileB.label));
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(http.requestsTo(serverA.port), 1);
    expect(http.requestsTo(serverB.port), 0);
    expect(c.downloadCalls, 1);
    expect(File(localPath).existsSync(), isTrue);
    expect(c.localPathsByFileId[fileId], localPath);
    expect(c.exportedPaths, contains(localPath));
    expect(c.transcriptForPath(localPath), isNull);
    expect(c.transcriptForFileId(fileId), isNull);
    expect(c.pendingTranscriptionApproval, isNull);
  });

  test('destination change during the local-copy shortcut pauses', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    serverB.transcriptionText = (_) => 'from-b';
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
    final c = _DownloadTestableController(
      asrService: env.service,
      ble: _NoopBle(connectedFlag: false),
    );
    addTearDown(c.dispose);
    await c.loadAsrSettings();
    await c.loadAsrProfiles();
    const fileId = 4104;
    final entry = OfflineFileEntry(fileId: fileId, sizeBytes: 160);
    final wavPath = _writeWav(fileId, frames: 8);
    c
      ..connected = false
      ..files = [entry]
      ..exportedPaths = [wavPath]
      ..localPathsByFileId[fileId] = wavPath;
    final copyStarted = Completer<void>();
    final releaseCopy = Completer<void>();
    addTearDown(() {
      if (!releaseCopy.isCompleted) releaseCopy.complete();
    });
    c.onBeforeHasCompleteLocalExportCopy = () async {
      if (!copyStarted.isCompleted) copyStarted.complete();
      await releaseCopy.future;
    };
    final destA = env.service.localTranscriptionDestination!;
    final future = c.downloadAndTranscribeDeviceFile(entry);
    await copyStarted.future.timeout(const Duration(seconds: 5));
    expect(await c.setActiveAsrProfile('p_b'), isTrue);
    final destB = env.service.localTranscriptionDestination!;
    releaseCopy.complete();
    final outcome = await future.timeout(const Duration(seconds: 10));
    expect(outcome.status, LocalTranscriptionStatus.destinationChanged);
    expect(outcome.destinationChanged, isTrue);
    expect(outcome.destinationOff, isFalse);
    expect(outcome.text, isEmpty);
    expect(outcome.remainingPaths, [wavPath]);
    expect(outcome.previousDestination, destA);
    expect(outcome.newDestination, destB);
    expect(
      outcome.previousDestination,
      transcriptionDestinationForProfile(profileA, credentialVersion: 0),
    );
    expect(outcome.message, contains(profileB.label));
    expect(http.requests, isEmpty);
    expect(serverA.totalTranscriptionRequests, 0);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(c.downloadCalls, 0);
    expect(File(wavPath).existsSync(), isTrue);
    expect(c.transcriptForPath(wavPath), isNull);
    expect(c.transcriptForFileId(fileId), isNull);
    expect(c.pendingTranscriptionApproval, isNull);
  });

  test('turning ASR off during the local-copy shortcut pauses with destination off', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    serverB.transcriptionText = (_) => 'from-b';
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
    final c = _DownloadTestableController(
      asrService: env.service,
      ble: _NoopBle(connectedFlag: false),
    );
    addTearDown(c.dispose);
    await c.loadAsrSettings();
    await c.loadAsrProfiles();
    await c.setAsrEnabled(true);
    const fileId = 4105;
    final entry = OfflineFileEntry(fileId: fileId, sizeBytes: 160);
    final wavPath = _writeWav(fileId, frames: 8);
    c
      ..connected = false
      ..files = [entry]
      ..exportedPaths = [wavPath]
      ..localPathsByFileId[fileId] = wavPath;
    final copyStarted = Completer<void>();
    final releaseCopy = Completer<void>();
    addTearDown(() {
      if (!releaseCopy.isCompleted) releaseCopy.complete();
    });
    c.onBeforeHasCompleteLocalExportCopy = () async {
      if (!copyStarted.isCompleted) copyStarted.complete();
      await releaseCopy.future;
    };
    final destA = env.service.localTranscriptionDestination!;
    final future = c.downloadAndTranscribeDeviceFile(entry);
    await copyStarted.future.timeout(const Duration(seconds: 5));
    await c.setAsrEnabled(false);
    releaseCopy.complete();
    final outcome = await future.timeout(const Duration(seconds: 10));
    expect(outcome.status, LocalTranscriptionStatus.destinationChanged);
    expect(outcome.destinationChanged, isTrue);
    expect(outcome.destinationOff, isTrue);
    expect(outcome.text, isEmpty);
    expect(outcome.remainingPaths, [wavPath]);
    expect(outcome.previousDestination, destA);
    expect(outcome.newDestination, isNull);
    expect(outcome.message, contains(_zh.libraryAsrDestinationOff));
    expect(
      outcome.message,
      isNot(contains(_zh.libraryAsrDestinationUnavailable)),
    );
    expect(http.requests, isEmpty);
    expect(serverA.totalTranscriptionRequests, 0);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(c.downloadCalls, 0);
    expect(File(wavPath).existsSync(), isTrue);
    expect(c.transcriptForPath(wavPath), isNull);
    expect(c.pendingTranscriptionApproval, isNull);
  });

  test('unchanged configuration downloads and transcribes once', () async {
    final serverA = await FakeAsrServer.start();
    final serverB = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
    serverB.transcriptionText = (_) => 'from-b';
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
    final c = _DownloadTestableController(asrService: env.service);
    addTearDown(c.dispose);
    await c.loadAsrSettings();
    await c.loadAsrProfiles();
    const fileId = 4106;
    final entry = OfflineFileEntry(fileId: fileId, sizeBytes: 160);
    c
      ..connected = true
      ..files = [entry];
    c.onDownloadFile = (file) async => _writeWav(file.fileId, frames: 8);
    final outcome = await c.downloadAndTranscribeDeviceFile(entry);
    final localPath = p.join(_exports.path, '$fileId.wav');
    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.destinationChanged, isFalse);
    expect(outcome.destinationOff, isFalse);
    expect(outcome.text, 'from-a');
    expect(outcome.remainingPaths, isEmpty);
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(http.requests, hasLength(1));
    expect(c.downloadCalls, 1);
    expect(c.transcriptForPath(localPath), 'from-a');
    expect((await TranscriptStore.load()).byPath[localPath], 'from-a');
    expect(c.pendingTranscriptionApproval, isNull);
  });

  test('batch started during the local-copy copy check keeps the single job and is not interrupted', () async {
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
    final c = _DownloadTestableController(
      asrService: env.service,
      ble: _NoopBle(connectedFlag: false),
    );
    addTearDown(c.dispose);
    await c.loadAsrSettings();
    await c.loadAsrProfiles();
    const fileId = 4110;
    final entry = OfflineFileEntry(fileId: fileId, sizeBytes: 160);
    final wavPath = _writeWav(fileId, frames: 8);
    c
      ..connected = false
      ..files = [entry]
      ..exportedPaths = [wavPath]
      ..localPathsByFileId[fileId] = wavPath;
    final copyStarted = Completer<void>();
    final releaseCopy = Completer<void>();
    addTearDown(() {
      if (!releaseCopy.isCompleted) releaseCopy.complete();
    });
    c.onBeforeHasCompleteLocalExportCopy = () async {
      if (!copyStarted.isCompleted) copyStarted.complete();
      await releaseCopy.future;
    };
    final dttFuture = c.downloadAndTranscribeDeviceFile(entry);
    await copyStarted.future.timeout(const Duration(seconds: 5));
    final otherPath = _writeWav(4111, frames: 8);
    c.exportedPaths = [wavPath, otherPath];
    c.localPathsByFileId[4111] = otherPath;
    final batchFuture = c.transcribeLocalExports([otherPath]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    final del = await c.deleteLocalExports([otherPath]);
    Object? renameError;
    try {
      await c.renameLocalExport(otherPath, 'renamed');
    } catch (error) {
      renameError = error;
    }
    expect(del.deleted, 0);
    expect(del.failed, hasLength(1));
    expect(del.failed.single, contains(_zh.errorTranscriptionInProgress));
    expect(renameError, isA<StateError>());
    expect(
      (renameError! as StateError).message,
      contains(_zh.errorTranscriptionInProgress),
    );
    expect(c.batchTranscriptionActive, isTrue);
    expect(c.localTranscription.value, isNotNull);
    releaseCopy.complete();
    final dttOutcome = await dttFuture.timeout(const Duration(seconds: 10));
    expect(dttOutcome.status, LocalTranscriptionStatus.failed);
    expect(dttOutcome.message, _zh.errorTranscriptionBusy);
    expect(dttOutcome.destinationChanged, isFalse);
    expect(c.batchTranscriptionActive, isTrue);
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(http.requests, hasLength(1));
    expect(c.transcriptForPath(wavPath), isNull);
    expect(c.transcriptForFileId(fileId), isNull);
    gate.releaseNow();
    final batchOutcome = await batchFuture.timeout(const Duration(seconds: 10));
    expect(batchOutcome.transcribed, 1);
    expect(batchOutcome.failed, isEmpty);
    expect(batchOutcome.remainingPaths, isEmpty);
    expect(c.localTranscription.value, isNull);
    expect(c.transcriptForPath(otherPath), 'from-a');
    expect(c.transcriptForPath(wavPath), isNull);
    expect(serverA.totalTranscriptionRequests, 1);
    expect(http.requests, hasLength(1));
  });

  test('batch started during the BLE download keeps the single job and is not interrupted', () async {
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
    final c = _DownloadTestableController(asrService: env.service);
    addTearDown(c.dispose);
    await c.loadAsrSettings();
    await c.loadAsrProfiles();
    const fileId = 4120;
    final entry = OfflineFileEntry(fileId: fileId, sizeBytes: 160);
    c
      ..connected = true
      ..files = [entry];
    final downloadStarted = Completer<void>();
    final releaseDownload = Completer<void>();
    addTearDown(() {
      if (!releaseDownload.isCompleted) releaseDownload.complete();
    });
    c.onBeforeDownloadFile = (file) async {
      if (!downloadStarted.isCompleted) downloadStarted.complete();
      await releaseDownload.future;
    };
    c.onDownloadFile = (file) async => _writeWav(file.fileId, frames: 8);
    final dttFuture = c.downloadAndTranscribeDeviceFile(entry);
    await downloadStarted.future.timeout(const Duration(seconds: 5));
    final otherPath = _writeWav(4121, frames: 8);
    c.exportedPaths = [otherPath];
    c.localPathsByFileId[4121] = otherPath;
    final batchFuture = c.transcribeLocalExports([otherPath]);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    final del = await c.deleteLocalExports([otherPath]);
    Object? renameError;
    try {
      await c.renameLocalExport(otherPath, 'renamed');
    } catch (error) {
      renameError = error;
    }
    expect(del.deleted, 0);
    expect(del.failed, hasLength(1));
    expect(del.failed.single, contains(_zh.errorTranscriptionInProgress));
    expect(renameError, isA<StateError>());
    expect(c.batchTranscriptionActive, isTrue);
    expect(c.localTranscription.value, isNotNull);
    releaseDownload.complete();
    final dttOutcome = await dttFuture.timeout(const Duration(seconds: 10));
    final localPath = p.join(_exports.path, '$fileId.wav');
    expect(dttOutcome.status, LocalTranscriptionStatus.failed);
    expect(dttOutcome.message, _zh.errorTranscriptionBusy);
    expect(dttOutcome.destinationChanged, isFalse);
    expect(c.downloadCalls, 1);
    expect(File(localPath).existsSync(), isTrue);
    expect(c.localPathsByFileId[fileId], localPath);
    expect(c.exportedPaths, contains(localPath));
    expect(serverA.totalTranscriptionRequests, 1);
    expect(serverB.totalTranscriptionRequests, 0);
    expect(http.requests, hasLength(1));
    expect(c.transcriptForPath(localPath), isNull);
    gate.releaseNow();
    final batchOutcome = await batchFuture.timeout(const Duration(seconds: 10));
    expect(batchOutcome.transcribed, 1);
    expect(batchOutcome.failed, isEmpty);
    expect(batchOutcome.remainingPaths, isEmpty);
    expect(c.localTranscription.value, isNull);
    expect(c.transcriptForPath(otherPath), 'from-a');
    expect(c.transcriptForPath(localPath), isNull);
  });
}
