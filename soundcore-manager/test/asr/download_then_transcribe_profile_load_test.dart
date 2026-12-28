// Download-then-transcribe before the profile document is loaded.
//
// The download-then-transcribe entry point must load the profile document on
// demand, exactly like the batch and single-file entries, before it decides
// whether ASR is configured or snapshots the authorized destination. A fresh
// controller whose settings page has never run must still download the file,
// transcribe it once against the configured active profile, and keep the
// destination lock.
//
// Offline: loopback fake endpoint on port 0, temporary directories, and a
// recording HTTP client that refuses non-loopback hosts.
import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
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
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/asr_profile_transaction.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';
import '../support/fake_ble_service_base.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;
late Directory _exports;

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
  final List<Uri> refused = <Uri>[];

  Future<T> _guard<T>(Uri uri, Future<T> Function() forward) async {
    requests.add(uri);
    if (uri.host != '127.0.0.1' && uri.host != 'localhost') {
      refused.add(uri);
      throw const AsrTransportException(
        AsrTransportFailure.network,
        'non-loopback destination refused by the test client',
      );
    }
    return forward();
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
  );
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

Future<_Env> _boot({
  required List<AsrProfile> profiles,
  required String? activeProfileId,
  required _RecordingHttpClient http,
  required List<FakeAsrServer> servers,
}) async {
  final tempDir = await Directory.systemTemp.createTemp('anker_dtt_load_');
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

  int downloadCalls = 0;
  Future<String?> Function(OfflineFileEntry file)? onDownloadFile;

  @override
  Future<void> downloadFileOverBle(OfflineFileEntry file) async {
    downloadCalls++;
    final produced = await onDownloadFile?.call(file);
    if (produced != null) {
      localPathsByFileId[file.fileId] = produced;
      if (!exportedPaths.contains(produced)) {
        exportedPaths = [produced, ...exportedPaths];
      }
      errorMessage = null;
      markManualPullSucceededForTesting();
    } else {
      errorMessage = 'download failed';
    }
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_dtt_profile_load_');
  });

  tearDownAll(() async {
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

  test('download-then-transcribe before profiles load loads profiles on demand', () async {
    final serverA = await FakeAsrServer.start();
    serverA.transcriptionText = (_) => 'from-a';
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
      servers: [serverA],
    );
    final c = _DownloadTestableController(asrService: env.service);
    addTearDown(c.dispose);
    // Deliberately no loadAsrSettings / loadAsrProfiles before the task.
    expect(env.service.profilesLoaded, isFalse);
    const fileId = 4201;
    final entry = OfflineFileEntry(fileId: fileId, sizeBytes: 160);
    c
      ..connected = true
      ..files = [entry];
    c.onDownloadFile = (file) async => _writeWav(file.fileId, frames: 8);
    final outcome = await c
        .downloadAndTranscribeDeviceFile(entry)
        .timeout(const Duration(seconds: 10));
    final localPath = p.join(_exports.path, '$fileId.wav');
    expect(
      outcome.status,
      LocalTranscriptionStatus.done,
      reason:
          'download-then-transcribe must load profiles on demand before '
          'checking asrConfigured; got message: ${outcome.message}',
    );
    expect(
      env.service.profilesLoaded,
      isTrue,
      reason: 'the entry point must load the profile document on demand',
    );
    expect(outcome.destinationChanged, isFalse);
    expect(outcome.destinationOff, isFalse);
    expect(outcome.text, 'from-a');
    expect(outcome.remainingPaths, isEmpty);
    expect(outcome.previousDestination, isNull);
    expect(outcome.newDestination, isNull);
    expect(
      env.service.localTranscriptionDestination,
      transcriptionDestinationForProfile(profileA, credentialVersion: 0),
    );
    expect(c.downloadCalls, 1);
    expect(serverA.totalTranscriptionRequests, 1);
    expect(http.requests, hasLength(1));
    expect(http.refused, isEmpty);
    expect(File(localPath).existsSync(), isTrue);
    expect(c.localPathsByFileId[fileId], localPath);
    expect(c.exportedPaths, contains(localPath));
    expect(c.transcriptForPath(localPath), 'from-a');
    expect(c.transcriptForFileId(fileId), 'from-a');
    expect((await TranscriptStore.load()).byPath[localPath], 'from-a');
    expect(c.pendingTranscriptionApproval, isNull);
  });
}
