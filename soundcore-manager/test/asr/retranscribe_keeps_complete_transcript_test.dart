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
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/platform/transcription_engine_service.dart';
import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:anker_recorder/platform/transcription_model_store.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/asr_profile_transaction.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_cloud_fakes.dart';
import '../support/asr_fakes.dart';
import '../support/fake_ble_service_base.dart';
import '../support/localized_app.dart';

const String _testToken = 'local-engine-test-token-0123456789abcdef';

final _zh = lookupAppLocalizations(const Locale('zh'));

/// Reads a Chinese template value by key without depending on a generated
/// getter that older revisions do not carry yet.
String? _zhArb(String key) {
  try {
    final decoded = jsonDecode(
      File(p.join('lib', 'l10n', 'app_zh.arb')).readAsStringSync(),
    );
    if (decoded is Map && decoded[key] is String) {
      return decoded[key] as String;
    }
  } on Object {
    // Missing template: the caller's assertion fails with a clear value.
  }
  return null;
}

/// Reads an additive outcome/view flag that does not exist on the unchanged
/// tree, so this file compiles before and after the field is introduced.
bool? _partialOf(Object? value) {
  if (value == null) return null;
  try {
    final dynamic dynamicValue = value;
    final result = dynamicValue.partial;
    return result is bool ? result : null;
  } on Object {
    return null;
  }
}

int? _keptExistingOf(Object? value) {
  if (value == null) return null;
  try {
    final dynamic dynamicValue = value;
    final result = dynamicValue.keptExisting;
    return result is int ? result : null;
  } on Object {
    return null;
  }
}

class _StubEngine extends TranscriptionEngineService {
  _StubEngine(this.port) : super.forTesting(logSink: (_) {});
  final int port;

  @override
  Future<TranscriptionEngineEndpoint> ensureReady({
    required String modelId,
    required String modelPath,
    String language = 'auto',
    int idleTimeoutSeconds = 120,
    String? context,
    int? maxSeconds,
  }) async => TranscriptionEngineEndpoint(
    baseUrl: Uri.parse('http://127.0.0.1:$port'),
    token: _testToken,
  );
}

class _StubModelStore extends TranscriptionModelStore {
  _StubModelStore(this.directory);
  final Directory directory;

  @override
  Future<void> refresh() async {}

  @override
  TranscriptionModelState stateFor(String modelId) => TranscriptionModelState(
    modelId: modelId,
    status: TranscriptionModelStatus.ready,
    downloadedBytes: 1,
    totalBytes: 1,
  );

  @override
  TranscriptionModelState stateOf(TranscriptionModel model) =>
      stateFor(model.id);

  @override
  bool isReady(String modelId) => true;

  @override
  Future<Directory?> readyDirectory(TranscriptionModel model) async =>
      directory;
}

class _NoopBle extends FakeBleServiceBase {
  _NoopBle() : super(connectedFlag: false);

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}

AsrProfile _localProfile({int chunkSeconds = AsrSettings.defaultChunkSeconds}) =>
    AsrProfile(
      id: AsrLocalEngineOptions.profileId,
      label: 'Local engine',
      provider: AsrProviderIds.inference,
      mode: AsrMode.batch,
      language: '',
      chunkSeconds: chunkSeconds,
      options: <String, Object?>{
        AsrLocalEngineOptions.optionEngine: AsrLocalEngineOptions.enginePcm2text,
        AsrLocalEngineOptions.optionModelId:
            TranscriptionModelCatalog.defaultModelId,
      },
    );

class _Env {
  _Env({
    required this.tempDir,
    required this.server,
    required this.service,
    required this.engine,
    required this.logs,
  });

  final Directory tempDir;
  final FakeAsrServer server;
  final AsrService service;
  final _StubEngine engine;
  final List<String> logs;

  Future<void> dispose() async {
    await service.dispose();
    await engine.dispose();
    await server.close();
    await AsrProfileStore.debugDrainPendingWrites();
    AsrSecretSaveJournal.debugFileOverride = null;
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  }
}

Future<_Env> _boot({
  AsrProfile? profile,
  AsrSecretBundle secret = const AsrSecretBundle(apiKey: 'sk-profile'),
  FakeAsrServer? server,
  int localEngineWholeFileMaxBytes =
      AsrService.defaultLocalEngineWholeFileMaxBytes,
  AsrRetryPolicy retryPolicy = const AsrRetryPolicy(),
}) async {
  final tempDir = await Directory.systemTemp.createTemp('anker_retranscribe_');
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
  await memory.write(secret);
  final activeProfile = profile ?? _localProfile();
  await store.save(
    AsrProfilesDocument(
      activeProfileId: activeProfile.id,
      profiles: <AsrProfile>[activeProfile],
    ),
  );
  final modelDir = Directory(p.join(tempDir.path, 'model'))
    ..createSync(recursive: true);
  final engine = _StubEngine(fakeServer.port);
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
    pcmPort: 0,
    retryPolicy: retryPolicy,
    logSink: logs.add,
    transcriptionEngineService: engine,
    transcriptionModelStore: _StubModelStore(modelDir),
    localEngineWholeFileMaxBytes: localEngineWholeFileMaxBytes,
  );
  return _Env(
    tempDir: tempDir,
    server: fakeServer,
    service: service,
    engine: engine,
    logs: logs,
  );
}

RecorderController _controller(
  AsrService asr, {
  bool loadPersistedState = false,
  bool autoDispose = true,
}) {
  final c = RecorderController(
    ble: _NoopBle(),
    loadPersistedState: loadPersistedState,
    asrService: asr,
    persistedDeviceLoader: () async => (bound: false, device: null, info: null),
    audioProfileSink: (_) async {},
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
  );
  if (autoDispose) addTearDown(c.dispose);
  return c;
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
  int Function(int index)? byteAt,
}) async {
  final sink = await File(path).open(mode: FileMode.write);
  try {
    await sink.writeFrom(_wavHeader(sampleRate, dataBytes));
    var written = 0;
    while (written < dataBytes) {
      final n = math.min(65536, dataBytes - written);
      final chunk = Uint8List(n);
      if (byteAt != null) {
        for (var i = 0; i < n; i++) {
          chunk[i] = byteAt(written + i);
        }
      } else {
        for (var i = 0; i < n; i++) {
          chunk[i] = (written + i) & 0xFF;
        }
      }
      await sink.writeFrom(chunk);
      written += n;
    }
  } finally {
    await sink.close();
  }
}

Map<String, Object?> _completeMetadata(int revision) => <String, Object?>{
  'provider': 'inference',
  'sourceLanguage': 'zh',
  'revision': revision,
};

Map<String, Object?> _partialMetadata(int revision) => <String, Object?>{
  'provider': 'inference',
  'sourceLanguage': 'zh',
  'revision': revision,
  'partial': true,
};

List<Map<String, Object?>> _oldSegments() => <Map<String, Object?>>[
  <String, Object?>{'startMs': 0, 'endMs': 1000, 'text': 'old seg'},
];

Future<void> _seedTranscripts({
  required String path,
  required int fileId,
  required String text,
  bool includeFileId = true,
  Map<String, Object?>? metadata,
  String? translationText,
  int translationRevision = 1,
  List<Map<String, Object?>>? segments,
}) async {
  final metadataKey = 'file:$fileId';
  final metadataJson = <String, Object?>{};
  if (metadata != null) metadataJson[metadataKey] = metadata;
  final translationsJson = <String, Object?>{};
  if (translationText != null) {
    translationsJson[metadataKey] = <String, Object?>{
      'text': translationText,
      'sourceLanguage': 'zh',
      'targetLanguage': 'en',
      'provider': 'apple',
      'sourceRevision': translationRevision,
    };
  }
  final json = <String, Object?>{
    'version': 2,
    'byPath': <String, Object?>{path: text},
    'byFileId': includeFileId
        ? <String, Object?>{'$fileId': text}
        : <String, Object?>{},
    'aliasesByPath': <String, Object?>{},
    'aliasesByFileId': <String, Object?>{},
    'metadata': metadataJson,
    'translations': translationsJson,
    if (segments != null) ...<String, Object?>{
      'segmentsByPath': <String, Object?>{path: segments},
      'segmentsByFileId': <String, Object?>{'$fileId': segments},
    },
  };
  await _root.transcriptsFile.writeAsString(jsonEncode(json), flush: true);
}

class _FakeLfasrHttp {
  _FakeLfasrHttp._(this._server);

  static Future<_FakeLfasrHttp> start({
    required String uploadJson,
    required List<String> resultJsonSequence,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fake = _FakeLfasrHttp._(server);
    var resultIndex = 0;
    server.listen((request) async {
      final body = await request.fold<List<int>>(<int>[], (acc, chunk) {
        acc.addAll(chunk);
        return acc;
      });
      fake.requests.add((
        method: request.method,
        uri: request.uri,
        contentType: request.headers.contentType?.mimeType,
        bodyBytes: Uint8List.fromList(body),
      ));
      try {
        request.response.persistentConnection = false;
        request.response.headers.contentType = ContentType.json;
        if (request.uri.path == '/v2/api/upload') {
          request.response.write(uploadJson);
        } else if (request.uri.path == '/v2/api/getResult') {
          final index = resultIndex < resultJsonSequence.length
              ? resultIndex
              : resultJsonSequence.length - 1;
          resultIndex++;
          request.response.write(resultJsonSequence[index]);
        } else {
          request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      } catch (_) {
        // The client may abort while the response is gated or closed.
      }
    });
    return fake;
  }

  final HttpServer _server;
  final List<
    ({String method, Uri uri, String? contentType, Uint8List bodyBytes})
  >
  requests =
      <({String method, Uri uri, String? contentType, Uint8List bodyBytes})>[];
  int get port => _server.port;
  Future<void> close() => _server.close(force: true);
}

late AppTestRoot _root;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_retranscribe_');
  });
  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });
  setUp(() async {
    if (_root.transcriptsFile.existsSync()) _root.transcriptsFile.deleteSync();
    if (_root.exportsDir.existsSync()) {
      _root.exportsDir.deleteSync(recursive: true);
    }
    await _root.exportsDir.create(recursive: true);
  });

  test('single truncated retranscription keeps an existing complete transcript', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    env.server.transcriptionJson = (_) => <String, Object?>{
      'text': 'truncated new',
      'segments': <Object?>[
        <String, Object?>{'start_ms': 0, 'end_ms': 500, 'text': 'new seg'},
      ],
      'truncated': true,
      'notice': 'output-truncated',
    };
    const id = 9901;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);
    await _seedTranscripts(
      path: path,
      fileId: id,
      text: 'existing complete',
      metadata: _completeMetadata(3),
      translationText: 'existing translation',
      translationRevision: 3,
      segments: _oldSegments(),
    );
    final c = _controller(env.service, loadPersistedState: true);
    await c.loadAsrProfiles();
    await c.transcriptsReady;
    final ref = RecordingReference(fileId: id, path: path);
    expect(c.transcriptForPath(path), 'existing complete');
    expect(c.transcriptForFileId(id), 'existing complete');
    expect(c.recordingView(ref).translation?.text, 'existing translation');

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status.name, 'keptExisting');
    expect(outcome.text, '');
    expect(_partialOf(outcome), isTrue);
    expect(outcome.noticeKey, 'settingsAsrLocalTruncatedNotice');
    expect(outcome.notice, isNotNull);
    expect(outcome.notice, isNotEmpty);
    expect(outcome.message, isNotEmpty);
    expect(outcome.message, endsWith(outcome.notice!));
    expect(outcome.message, contains('\n'));
    final keptPrefix = _zhArb('asrLocalKeptExistingTranscript');
    expect(keptPrefix, isNotNull);
    expect(outcome.message, '$keptPrefix\n${outcome.notice}');
    expect(env.server.inferenceRequests, 1);

    expect(c.transcriptForPath(path), 'existing complete');
    expect(c.transcriptForFileId(id), 'existing complete');
    final view = c.recordingView(ref);
    expect(view.translation?.text, 'existing translation');
    expect(_partialOf(view), isFalse);
    final viewSegments = c.transcriptSegmentsByFileId[id];
    expect(viewSegments, hasLength(1));
    expect(
      viewSegments![0],
      TranscriptSegment(startMs: 0, endMs: 1000, text: 'old seg'),
    );

    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], 'existing complete');
    expect(stored.byFileId[id], 'existing complete');
    expect(stored.metadata['file:$id']?.revision, 3);
    expect(stored.metadata['file:$id']?.sourceLanguage, 'zh');
    expect(stored.metadata['file:$id']?.providerId, 'inference');
    expect(_partialOf(stored.metadata['file:$id']), isFalse);
    expect(stored.translations['file:$id']?.text, 'existing translation');
    expect(stored.translations['file:$id']?.sourceRevision, 3);
    final storedSegments = stored.segmentsByFileId[id];
    expect(storedSegments, hasLength(1));
    expect(
      storedSegments![0],
      TranscriptSegment(startMs: 0, endMs: 1000, text: 'old seg'),
    );
    expect(stored.segmentsByPath[path], hasLength(1));
  });

  test('batch overwrite with a truncated result keeps the existing complete transcript', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    env.server.transcriptionJson = (upload) => upload.index == 0
        ? <String, Object?>{'text': 'truncated batch', 'truncated': true}
        : <String, Object?>{'text': 'fresh second'};
    const idA = 9902;
    const idB = 9903;
    final pathA = p.join(_root.exportsDir.path, '$idA.wav');
    final pathB = p.join(_root.exportsDir.path, '$idB.wav');
    await _writeWavIncremental(pathA, sampleRate: 16000, dataBytes: 32000);
    await _writeWavIncremental(pathB, sampleRate: 16000, dataBytes: 32000);
    await _seedTranscripts(
      path: pathA,
      fileId: idA,
      text: 'existing complete A',
      metadata: _completeMetadata(3),
      translationText: 'existing translation A',
      translationRevision: 3,
      segments: _oldSegments(),
    );
    final c = _controller(env.service, loadPersistedState: true);
    await c.loadAsrProfiles();
    await c.transcriptsReady;
    c.exportedPaths = <String>[pathA, pathB];
    c.localPathsByFileId.addAll(<int, String>{idA: pathA, idB: pathB});

    final batch = await c.transcribeLocalExports(
      <String>[pathA, pathB],
      overwriteExisting: true,
    );

    expect(_keptExistingOf(batch), 1);
    expect(batch.transcribed, 1);
    expect(batch.skipped, 0);
    expect(batch.failed, isEmpty);
    expect(batch.remainingPaths, isEmpty);
    expect(batch.cancelled, isFalse);
    expect(batch.partialNoticeCount, 1);
    expect(batch.firstNotice, isNotNull);
    expect(batch.firstNotice, isNotEmpty);
    expect(env.server.inferenceRequests, 2);
    expect(c.transcriptForPath(pathA), 'existing complete A');
    expect(c.transcriptForFileId(idA), 'existing complete A');
    expect(c.transcriptForPath(pathB), 'fresh second');
    expect(c.transcriptForFileId(idB), 'fresh second');
    final stored = await TranscriptStore.load();
    expect(stored.byPath[pathA], 'existing complete A');
    expect(stored.byFileId[idA], 'existing complete A');
    expect(stored.metadata['file:$idA']?.revision, 3);
    expect(_partialOf(stored.metadata['file:$idA']), isFalse);
    expect(stored.translations['file:$idA']?.text, 'existing translation A');
    expect(stored.segmentsByFileId[idA], hasLength(1));
    expect(stored.byPath[pathB], 'fresh second');
    expect(stored.byFileId[idB], 'fresh second');
    expect(_partialOf(stored.metadata['file:$idB']), isNot(true));
  });

  test('failed-segment partial retranscription keeps an existing complete transcript', () async {
    final env = await _boot(
      profile: _localProfile(chunkSeconds: 30),
      localEngineWholeFileMaxBytes: 1000,
      retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
    );
    addTearDown(env.dispose);
    env.server.transcriptionStatusFor = (upload) =>
        upload.index == 1 ? 500 : 200;
    env.server.transcriptionText = (_) => 'alpha';
    const id = 9904;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    await _writeWavIncremental(
      path,
      sampleRate: 16000,
      dataBytes: 31000 * 32,
    );
    await _seedTranscripts(
      path: path,
      fileId: id,
      text: 'existing complete',
      metadata: _completeMetadata(5),
      translationText: 'existing translation',
      translationRevision: 5,
      segments: _oldSegments(),
    );
    final c = _controller(env.service, loadPersistedState: true);
    await c.loadAsrProfiles();
    await c.transcriptsReady;

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status.name, 'keptExisting');
    expect(_partialOf(outcome), isTrue);
    expect(outcome.text, '');
    expect(outcome.noticeKey, 'settingsAsrLocalPartialNotice');
    expect(outcome.notice, _zh.settingsAsrLocalPartialNotice);
    expect(outcome.message, endsWith(outcome.notice!));
    expect(outcome.message, contains('\n'));
    final keptPrefix = _zhArb('asrLocalKeptExistingTranscript');
    expect(keptPrefix, isNotNull);
    expect(outcome.message, '$keptPrefix\n${outcome.notice}');
    expect(env.server.inferenceRequests, 2);
    expect(c.transcriptForPath(path), 'existing complete');
    expect(c.transcriptForFileId(id), 'existing complete');
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], 'existing complete');
    expect(stored.metadata['file:$id']?.revision, 5);
    expect(_partialOf(stored.metadata['file:$id']), isFalse);
    expect(stored.translations['file:$id']?.text, 'existing translation');
    expect(stored.segmentsByFileId[id], hasLength(1));
  });

  test('empty truncated retranscription keeps an existing complete transcript', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    env.server.transcriptionJson = (_) => <String, Object?>{
      'text': '',
      'truncated': true,
    };
    const id = 9905;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);
    await _seedTranscripts(
      path: path,
      fileId: id,
      text: 'existing complete',
      metadata: _completeMetadata(2),
      translationText: 'existing translation',
      translationRevision: 2,
      segments: _oldSegments(),
    );
    final c = _controller(env.service, loadPersistedState: true);
    await c.loadAsrProfiles();
    await c.transcriptsReady;

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status.name, 'keptExisting');
    expect(_partialOf(outcome), isTrue);
    expect(outcome.text, '');
    expect(outcome.noticeKey, 'settingsAsrLocalTruncatedNotice');
    expect(outcome.notice, isNotNull);
    expect(outcome.notice, _zhArb('settingsAsrLocalTruncatedNotice'));
    expect(outcome.message, contains('\n'));
    expect(env.server.inferenceRequests, 1);
    expect(c.transcriptForPath(path), 'existing complete');
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], 'existing complete');
    expect(stored.metadata['file:$id']?.revision, 2);
    expect(_partialOf(stored.metadata['file:$id']), isFalse);
    expect(stored.translations['file:$id']?.text, 'existing translation');
    expect(stored.segmentsByFileId[id], hasLength(1));
  });

  test('legacy metadata without partial is treated as complete and kept', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    env.server.transcriptionJson = (_) => <String, Object?>{
      'text': 'truncated new',
      'truncated': true,
    };
    const id = 9906;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);
    await _seedTranscripts(
      path: path,
      fileId: id,
      text: 'legacy complete',
      metadata: <String, Object?>{
        'provider': 'inference',
        'sourceLanguage': 'zh',
        'revision': 2,
      },
      translationText: 'legacy translation',
      translationRevision: 2,
      segments: _oldSegments(),
    );
    final c = _controller(env.service, loadPersistedState: true);
    await c.loadAsrProfiles();
    await c.transcriptsReady;
    final ref = RecordingReference(fileId: id, path: path);

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status.name, 'keptExisting');
    expect(_partialOf(outcome), isTrue);
    expect(outcome.text, '');
    expect(outcome.noticeKey, 'settingsAsrLocalTruncatedNotice');
    expect(outcome.notice, isNotNull);
    expect(env.server.inferenceRequests, 1);
    expect(c.transcriptForPath(path), 'legacy complete');
    final view = c.recordingView(ref);
    expect(view.translation?.text, 'legacy translation');
    expect(_partialOf(view), isFalse);
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], 'legacy complete');
    expect(stored.metadata['file:$id']?.revision, 2);
    expect(_partialOf(stored.metadata['file:$id']), isFalse);
    expect(stored.translations['file:$id']?.text, 'legacy translation');
    expect(stored.translations['file:$id']?.sourceRevision, 2);
    expect(stored.segmentsByFileId[id], hasLength(1));
  });

  test('existing transcript without metadata is kept when a truncated result arrives', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    env.server.transcriptionJson = (_) => <String, Object?>{
      'text': 'truncated new',
      'truncated': true,
    };
    const id = 9907;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);
    await _seedTranscripts(
      path: path,
      fileId: id,
      text: 'legacy path only',
      includeFileId: false,
    );
    final c = _controller(env.service, loadPersistedState: true);
    await c.loadAsrProfiles();
    await c.transcriptsReady;
    expect(c.transcriptForPath(path), 'legacy path only');

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status.name, 'keptExisting');
    expect(_partialOf(outcome), isTrue);
    expect(outcome.text, '');
    expect(outcome.noticeKey, 'settingsAsrLocalTruncatedNotice');
    expect(outcome.notice, isNotNull);
    expect(env.server.inferenceRequests, 1);
    expect(c.transcriptForPath(path), 'legacy path only');
    expect(c.transcriptForFileId(id), isNull);
    final view = c.recordingView(RecordingReference(fileId: id, path: path));
    expect(view.text, 'legacy path only');
    expect(_partialOf(view), isFalse);
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], 'legacy path only');
    expect(stored.byFileId[id], isNull);
    expect(stored.metadata['file:$id'], isNull);
  });

  test('existing partial transcript is replaced and marked by a partial result', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    env.server.transcriptionJson = (_) => <String, Object?>{
      'text': 'new partial',
      'segments': <Object?>[
        <String, Object?>{'start_ms': 0, 'end_ms': 500, 'text': 'new seg'},
      ],
      'truncated': true,
    };
    const id = 9908;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);
    await _seedTranscripts(
      path: path,
      fileId: id,
      text: 'old partial',
      metadata: _partialMetadata(1),
      translationText: 'existing translation',
      translationRevision: 1,
      segments: _oldSegments(),
    );
    final c = _controller(env.service, loadPersistedState: true);
    await c.loadAsrProfiles();
    await c.transcriptsReady;
    final ref = RecordingReference(fileId: id, path: path);

    final outcome = await c.transcribeLocalExport(path);

    expect(_partialOf(outcome), isTrue);
    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, 'new partial');
    expect(outcome.noticeKey, 'settingsAsrLocalTruncatedNotice');
    expect(outcome.notice, isNotNull);
    expect(env.server.inferenceRequests, 1);
    expect(c.transcriptForPath(path), 'new partial');
    expect(c.transcriptForFileId(id), 'new partial');
    final view = c.recordingView(ref);
    expect(_partialOf(view), isTrue);
    expect(view.translation, isNull);
    final viewSegments = c.transcriptSegmentsByFileId[id];
    expect(viewSegments, hasLength(1));
    expect(
      viewSegments![0],
      TranscriptSegment(startMs: 0, endMs: 500, text: 'new seg'),
    );
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], 'new partial');
    expect(stored.byFileId[id], 'new partial');
    expect(stored.metadata['file:$id']?.revision, 2);
    expect(_partialOf(stored.metadata['file:$id']), isTrue);
    expect(stored.metadata['file:$id']?.providerId, 'inference');
    expect(stored.translations['file:$id']?.text, 'existing translation');
    expect(stored.translations['file:$id']?.sourceRevision, 1);
    expect(stored.segmentsByFileId[id], hasLength(1));
  });

  test('existing partial transcript is replaced by a complete result and loses the mark', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    env.server.transcriptionJson = (_) => <String, Object?>{
      'text': 'fresh complete',
    };
    const id = 9909;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);
    await _seedTranscripts(
      path: path,
      fileId: id,
      text: 'old partial',
      metadata: _partialMetadata(1),
      translationText: 'existing translation',
      translationRevision: 1,
      segments: _oldSegments(),
    );
    final c = _controller(env.service, loadPersistedState: true);
    await c.loadAsrProfiles();
    await c.transcriptsReady;
    final ref = RecordingReference(fileId: id, path: path);

    final outcome = await c.transcribeLocalExport(path);

    expect(_partialOf(outcome), isFalse);
    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, 'fresh complete');
    expect(outcome.noticeKey, isNull);
    expect(outcome.notice, isNull);
    expect(env.server.inferenceRequests, 1);
    expect(c.transcriptForPath(path), 'fresh complete');
    expect(c.transcriptForFileId(id), 'fresh complete');
    final view = c.recordingView(ref);
    expect(_partialOf(view), isFalse);
    expect(view.translation, isNull);
    expect(c.transcriptSegmentsByFileId[id], isNull);
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], 'fresh complete');
    expect(stored.byFileId[id], 'fresh complete');
    expect(stored.metadata['file:$id']?.revision, 2);
    expect(_partialOf(stored.metadata['file:$id']), isFalse);
    expect(stored.segmentsByFileId[id], isNull);
    expect(stored.translations['file:$id']?.text, 'existing translation');
  });

  test('complete retranscription still overwrites and bumps the revision', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    env.server.transcriptionJson = (_) => <String, Object?>{
      'text': 'fresh complete',
    };
    const id = 9910;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);
    await _seedTranscripts(
      path: path,
      fileId: id,
      text: 'existing complete',
      metadata: _completeMetadata(3),
      translationText: 'existing translation',
      translationRevision: 3,
      segments: _oldSegments(),
    );
    final c = _controller(env.service, loadPersistedState: true);
    await c.loadAsrProfiles();
    await c.transcriptsReady;
    final ref = RecordingReference(fileId: id, path: path);

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, 'fresh complete');
    expect(outcome.message, _zh.asrLocalDone);
    expect(outcome.noticeKey, isNull);
    expect(outcome.notice, isNull);
    expect(env.server.inferenceRequests, 1);
    expect(c.transcriptForPath(path), 'fresh complete');
    expect(c.transcriptForFileId(id), 'fresh complete');
    final view = c.recordingView(ref);
    expect(_partialOf(view), isNot(true));
    expect(view.translation, isNull);
    expect(c.transcriptSegmentsByFileId[id], isNull);
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], 'fresh complete');
    expect(stored.byFileId[id], 'fresh complete');
    expect(stored.metadata['file:$id']?.revision, 4);
    expect(_partialOf(stored.metadata['file:$id']), isNot(true));
    expect(stored.segmentsByFileId[id], isNull);
    expect(stored.translations['file:$id']?.text, 'existing translation');
    expect(stored.translations['file:$id']?.sourceRevision, 3);
  });

  test('fallback dictation notice does not block a complete retranscription', () async {
    final ws = await FakeCloudWsServer.start((connection) {
      connection.incoming.listen((data) async {
        if (data is! String) return;
        final map = jsonDecode(data) as Map<String, dynamic>;
        final dataMap = map['data'];
        if (dataMap is Map && dataMap['status'] == 2) {
          await connection.sendText(<String, Object?>{
            'code': 0,
            'data': <String, Object?>{
              'status': 2,
              'result': <String, Object?>{
                'sn': 1,
                'ls': true,
                'ws': <Object?>[
                  <String, Object?>{
                    'cw': <Object?>[
                      <String, Object?>{'w': 'fallback${connection.index}'},
                    ],
                  },
                ],
              },
            },
          });
        }
      });
    });
    addTearDown(ws.close);
    final http = await _FakeLfasrHttp.start(
      uploadJson: '{"code":"10105","message":"not enabled"}',
      resultJsonSequence: const <String>[],
    );
    addTearDown(http.close);
    final profile = AsrProfile(
      id: 'p_fallback_retranscribe',
      label: 'lfasr',
      provider: AsrProviderIds.xfyunLfasr,
      baseUrl: 'http://127.0.0.1:${http.port}',
      timeoutMs: 10000,
      chunkSeconds: 6,
      options: <String, Object?>{
        'fileMode': 'auto',
        'iatBaseUrl': '${ws.wsBase}/v2/iat',
      },
      secretRef: 'memory:p_fallback_retranscribe',
    );
    final env = await _boot(
      profile: profile,
      secret: const AsrSecretBundle(
        appId: 'app-fallback',
        apiKey: 'key-fallback',
        apiSecret: 'secret-fallback',
      ),
    );
    addTearDown(env.dispose);
    const id = 9911;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    await _writeWavIncremental(
      path,
      sampleRate: 16000,
      dataBytes: 60 * 32000,
      byteAt: (_) => 0,
    );
    await _seedTranscripts(
      path: path,
      fileId: id,
      text: 'existing complete',
      metadata: _completeMetadata(2),
      translationText: 'existing translation',
      translationRevision: 2,
      segments: _oldSegments(),
    );
    final c = _controller(env.service, loadPersistedState: true);
    await c.loadAsrProfiles();
    await c.transcriptsReady;
    final ref = RecordingReference(fileId: id, path: path);

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.noticeKey, 'settingsAsrFallbackIatNotice');
    expect(outcome.notice, _zh.settingsAsrFallbackIatNotice);
    expect(
      outcome.message,
      '${_zh.asrLocalDone}\n${_zh.settingsAsrFallbackIatNotice}',
    );
    expect(_partialOf(outcome), isNot(true));
    expect(outcome.text, contains('fallback0'));
    expect(outcome.text, contains('fallback1'));
    expect(http.requests.map((request) => request.uri.path).toList(), <String>[
      '/v2/api/upload',
    ]);
    expect(ws.connections.length, 2);
    expect(c.transcriptForPath(path), outcome.text);
    expect(c.transcriptForFileId(id), outcome.text);
    final view = c.recordingView(ref);
    expect(_partialOf(view), isNot(true));
    expect(view.translation, isNull);
    expect(c.transcriptSegmentsByFileId[id], isNull);
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], outcome.text);
    expect(stored.byFileId[id], outcome.text);
    expect(stored.metadata['file:$id']?.revision, 3);
    expect(_partialOf(stored.metadata['file:$id']), isNot(true));
    expect(stored.translations['file:$id']?.text, 'existing translation');
    expect(stored.translations['file:$id']?.sourceRevision, 2);
  });

  test('restart loads the persisted partial mark into the recording view', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    env.server.transcriptionJson = (_) => <String, Object?>{
      'text': 'partial transcript',
      'truncated': true,
      'notice': 'output-truncated',
    };
    const id = 9912;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);
    final first = _controller(env.service);
    await first.loadAsrProfiles();
    final outcome = await first.transcribeLocalExport(path);
    expect(outcome.text, 'partial transcript');
    expect(first.transcriptForPath(path), 'partial transcript');
    first.dispose();

    final restarted = _controller(env.service, loadPersistedState: true);
    await restarted.transcriptsReady;
    final view = restarted.recordingView(RecordingReference(fileId: id));
    expect(view.text, 'partial transcript');
    expect(_partialOf(view), isTrue);
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], 'partial transcript');
    expect(stored.byFileId[id], 'partial transcript');
    expect(_partialOf(stored.metadata['file:$id']), isTrue);
  });

  testWidgets('restarted partial transcript shows the detail notice', (
    tester,
  ) async {
    late _Env env;
    RecorderController? first;
    RecorderController? restarted;
    addTearDown(() {
      first?.dispose();
      restarted?.dispose();
    });
    const id = 9913;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    late String firstOutcomeText;
    await tester.runAsync(() async {
      await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);
      env = await _boot();
      env.server.transcriptionJson = (_) => <String, Object?>{
        'text': 'partial transcript',
        'truncated': true,
        'notice': 'output-truncated',
      };
      first = _controller(env.service, autoDispose: false);
      await first!.loadAsrProfiles();
      final outcome = await first!.transcribeLocalExport(path);
      firstOutcomeText = outcome.text;
      first!.dispose();
      restarted = _controller(
        env.service,
        loadPersistedState: true,
        autoDispose: false,
      );
      await restarted!.transcriptsReady;
      await restarted!.loadAsrProfiles();
    });
    try {
      expect(firstOutcomeText, 'partial transcript');
      final ref = RecordingReference(fileId: id);
      final view = restarted!.recordingView(ref);
      expect(view.text, 'partial transcript');
      expect(_partialOf(view), isTrue);
      await pumpLocalized(
        tester,
        Scaffold(body: RecordingDetailScreen(reference: ref, embedded: true)),
        locale: AppLocale.zh,
        size: const Size(700, 600),
        theme: AppTheme.light,
        controller: restarted,
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('transcript-partial-notice')),
        findsOneWidget,
      );
      final decoded = jsonDecode(
        File(p.join('lib', 'l10n', 'app_zh.arb')).readAsStringSync(),
      );
      final expectedText =
          (decoded as Map<String, dynamic>)['detailTranscriptPartialNotice'];
      expect(expectedText, isA<String>());
      expect(find.text(expectedText as String), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.runAsync(() async {
        restarted?.dispose();
        first?.dispose();
        await env.dispose();
      });
    }
  });

  test('old persisted transcript without partial decodes complete', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    const id = 9914;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);
    await _seedTranscripts(
      path: path,
      fileId: id,
      text: 'old complete',
      metadata: <String, Object?>{
        'provider': 'inference',
        'sourceLanguage': 'zh',
        'revision': 1,
      },
    );
    final c = _controller(env.service, loadPersistedState: true);
    await c.loadAsrProfiles();
    await c.transcriptsReady;
    final view = c.recordingView(RecordingReference(fileId: id));
    expect(view.text, 'old complete');
    expect(_partialOf(view), isFalse);
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], 'old complete');
    expect(stored.metadata['file:$id']?.revision, 1);
    expect(_partialOf(stored.metadata['file:$id']), isFalse);
  });
}
