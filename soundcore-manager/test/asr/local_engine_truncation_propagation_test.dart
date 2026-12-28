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
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';
import '../support/fake_ble_service_base.dart';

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
  FakeAsrServer? server,
  int localEngineWholeFileMaxBytes =
      AsrService.defaultLocalEngineWholeFileMaxBytes,
  AsrRetryPolicy retryPolicy = const AsrRetryPolicy(),
}) async {
  final tempDir = await Directory.systemTemp.createTemp('anker_truncation_');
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
  await memory.write(const AsrSecretBundle(apiKey: 'sk-profile'));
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
}) {
  final c = RecorderController(
    ble: _NoopBle(),
    loadPersistedState: loadPersistedState,
    asrService: asr,
    persistedDeviceLoader: () async => (bound: false, device: null, info: null),
    audioProfileSink: (_) async {},
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
  );
  addTearDown(c.dispose);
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
}) async {
  final sink = await File(path).open(mode: FileMode.write);
  try {
    await sink.writeFrom(_wavHeader(sampleRate, dataBytes));
    var written = 0;
    while (written < dataBytes) {
      final n = math.min(65536, dataBytes - written);
      final chunk = Uint8List(n);
      for (var i = 0; i < n; i++) {
        chunk[i] = (written + i) & 0xFF;
      }
      await sink.writeFrom(chunk);
      written += n;
    }
  } finally {
    await sink.close();
  }
}

Future<void> _seedCompleteTranscript({
  required String path,
  required int fileId,
  required String text,
  required int revision,
  String? translation,
  List<Map<String, Object?>>? segments,
}) async {
  final metadataKey = 'file:$fileId';
  final json = <String, Object?>{
    'version': 2,
    'byPath': <String, Object?>{path: text},
    'byFileId': <String, Object?>{'$fileId': text},
    'aliasesByPath': <String, Object?>{},
    'aliasesByFileId': <String, Object?>{},
    'metadata': <String, Object?>{
      metadataKey: <String, Object?>{
        'provider': 'inference',
        'sourceLanguage': 'zh',
        'revision': revision,
      },
    },
    'translations': <String, Object?>{
      if (translation != null)
        metadataKey: <String, Object?>{
          'text': translation,
          'sourceLanguage': 'zh',
          'targetLanguage': 'en',
          'provider': 'apple',
          'sourceRevision': revision,
        },
    },
    if (segments != null) ...<String, Object?>{
      'segmentsByPath': <String, Object?>{path: segments},
      'segmentsByFileId': <String, Object?>{'$fileId': segments},
    },
  };
  await _root.transcriptsFile.writeAsString(jsonEncode(json), flush: true);
}

late AppTestRoot _root;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_truncation_');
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

  test('whole-file truncated reply forwards the truncated notice and the native notice once', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    env.server.transcriptionJson = (_) => <String, Object?>{
      'text': 'incomplete',
      'truncated': true,
      'notice': 'output-truncated',
    };
    await env.service.loadSettings();
    final open = await env.service.openLocalTranscription();
    expect(open.isReady, isTrue);
    final notices = <String>[];
    final text = await open.client!.transcribePcm16k(
      pcm16(1000, sampleRate: 16000),
      AsrLocalPcmCallbacks(
        onProgress: (_) {},
        isCancelled: () => false,
        verifyUnchanged: () async {},
        onNotice: notices.add,
      ),
    );
    expect(
      notices.where((key) => key == 'settingsAsrLocalTruncatedNotice').length,
      1,
    );
    expect(notices.where((key) => key == 'output-truncated').length, 1);
    expect(text, 'incomplete');
    expect(env.server.inferenceRequests, 1);
  });

  test('whole-file truncated outcome reports the truncated notice and stores the kept text', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    env.server.transcriptionJson = (_) => <String, Object?>{
      'text': 'incomplete',
      'segments': <Object?>[
        <String, Object?>{'start_ms': 0, 'end_ms': 1000, 'text': 'one'},
        <String, Object?>{'start_ms': 1000, 'end_ms': 2000, 'text': 'two'},
      ],
      'truncated': true,
      'notice': 'output-truncated',
    };
    final c = _controller(env.service);
    await c.loadAsrProfiles();
    const id = 9801;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.noticeKey, 'settingsAsrLocalTruncatedNotice');
    expect(outcome.notice, isNotNull);
    expect(outcome.notice, isNotEmpty);
    expect(outcome.notice, _zhArb('settingsAsrLocalTruncatedNotice'));
    expect(_partialOf(outcome), isTrue);
    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, 'incomplete');
    expect(outcome.message, '${_zh.asrLocalDone}\n${outcome.notice}');
    expect(c.transcriptForPath(path), 'incomplete');
    expect(c.transcriptForFileId(id), 'incomplete');
    final segments = c.transcriptSegmentsByFileId[id];
    expect(segments, isNotNull);
    expect(segments, hasLength(2));
    expect(segments![0], TranscriptSegment(startMs: 0, endMs: 1000, text: 'one'));
    expect(
      segments[1],
      TranscriptSegment(startMs: 1000, endMs: 2000, text: 'two'),
    );
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], 'incomplete');
    expect(stored.byFileId[id], 'incomplete');
    expect(_partialOf(stored.metadata['file:$id']), isTrue);
    expect(stored.segmentsByFileId[id], hasLength(2));
    expect(env.server.inferenceRequests, 1);
  });

  test('untruncated reply carrying a native notice is forwarded once and is not partial', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    env.server.transcriptionJson = (_) => <String, Object?>{
      'text': 'native complete',
      'notice': 'output-repetition',
    };
    await env.service.loadSettings();
    final open = await env.service.openLocalTranscription();
    expect(open.isReady, isTrue);
    final notices = <String>[];
    final text = await open.client!.transcribePcm16k(
      pcm16(1000, sampleRate: 16000),
      AsrLocalPcmCallbacks(
        onProgress: (_) {},
        isCancelled: () => false,
        verifyUnchanged: () async {},
        onNotice: notices.add,
      ),
    );
    expect(notices.where((key) => key == 'output-repetition').length, 1);
    expect(
      notices.where((key) => key == 'settingsAsrLocalTruncatedNotice'),
      isEmpty,
    );
    expect(
      notices.where((key) => key == 'settingsAsrLocalPartialNotice'),
      isEmpty,
    );
    expect(text, 'native complete');
    expect(env.server.inferenceRequests, 1);
  });

  test('controller outcome forwards an untruncated native notice without a partial mark', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    env.server.transcriptionJson = (_) => <String, Object?>{
      'text': 'native complete',
      'notice': 'output-repetition',
    };
    final c = _controller(env.service);
    await c.loadAsrProfiles();
    const id = 9802;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.noticeKey, 'output-repetition');
    expect(outcome.notice, isNull);
    expect(_partialOf(outcome), isNot(true));
    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, 'native complete');
    expect(c.transcriptForPath(path), 'native complete');
    final view = c.recordingView(RecordingReference(fileId: id, path: path));
    expect(_partialOf(view), isNot(true));
    expect(env.server.inferenceRequests, 1);
  });

  test('timestamped truncated reply emits segments, notice and text together', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    env.server.transcriptionJson = (_) => <String, Object?>{
      'text': 'segmented text',
      'segments': <Object?>[
        <String, Object?>{'start_ms': 0, 'end_ms': 1000, 'text': 'one'},
        <String, Object?>{'start_ms': 1000, 'end_ms': 2500, 'text': '  two  '},
      ],
      'truncated': true,
      'notice': 'output-truncated',
    };
    await env.service.loadSettings();
    final open = await env.service.openLocalTranscription();
    expect(open.isReady, isTrue);
    final notices = <String>[];
    final segments = <TranscriptSegment>[];
    final text = await open.client!.transcribePcm16k(
      pcm16(1000, sampleRate: 16000),
      AsrLocalPcmCallbacks(
        onProgress: (_) {},
        isCancelled: () => false,
        verifyUnchanged: () async {},
        onNotice: notices.add,
        onSegments: segments.addAll,
      ),
    );
    expect(
      notices.where((key) => key == 'settingsAsrLocalTruncatedNotice').length,
      1,
    );
    expect(notices.where((key) => key == 'output-truncated').length, 1);
    expect(text, 'segmented text');
    expect(segments, hasLength(2));
    expect(segments[0], TranscriptSegment(startMs: 0, endMs: 1000, text: 'one'));
    expect(
      segments[1],
      TranscriptSegment(startMs: 1000, endMs: 2500, text: 'two'),
    );
    expect(env.server.inferenceRequests, 1);
  });

  test('chunked run with one truncated chunk reports three requests, one notice and joined text', () async {
    final env = await _boot(
      profile: _localProfile(chunkSeconds: 30),
      localEngineWholeFileMaxBytes: 1000,
      retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
    );
    addTearDown(env.dispose);
    env.server.transcriptionJson = (upload) => upload.index == 1
        ? <String, Object?>{'text': 'part1', 'truncated': true}
        : <String, Object?>{'text': 'part${upload.index}'};
    final c = _controller(env.service);
    await c.loadAsrProfiles();
    const id = 9803;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    await _writeWavIncremental(
      path,
      sampleRate: 16000,
      dataBytes: 65000 * 32,
    );

    final outcome = await c.transcribeLocalExport(path);

    expect(env.server.inferenceRequests, 3);
    expect(outcome.noticeKey, 'settingsAsrLocalTruncatedNotice');
    expect(outcome.notice, isNotNull);
    expect(outcome.notice, _zhArb('settingsAsrLocalTruncatedNotice'));
    expect(_partialOf(outcome), isTrue);
    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, 'part0 part1 part2');
    final marker = _zh.settingsAsrLocalPartialFailedSegment;
    expect(outcome.text, isNot(contains(marker)));
    expect(outcome.message, isNot(contains(marker)));
    expect(c.transcriptForPath(path), 'part0 part1 part2');
    expect(c.transcriptForFileId(id), 'part0 part1 part2');
  });

  test('chunked run with two truncated chunks emits the truncated notice once per run', () async {
    final env = await _boot(
      profile: _localProfile(chunkSeconds: 30),
      localEngineWholeFileMaxBytes: 1000,
      retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
    );
    addTearDown(env.dispose);
    env.server.transcriptionJson = (upload) => <String, Object?>{
      'text': upload.index == 0 ? 'alpha' : 'beta',
      'truncated': true,
    };
    await env.service.loadSettings();
    final open = await env.service.openLocalTranscription();
    expect(open.isReady, isTrue);
    final notices = <String>[];
    final text = await open.client!.transcribePcm16k(
      pcm16(31000, sampleRate: 16000),
      AsrLocalPcmCallbacks(
        onProgress: (_) {},
        isCancelled: () => false,
        verifyUnchanged: () async {},
        onNotice: notices.add,
      ),
    );
    expect(env.server.inferenceRequests, 2);
    expect(
      notices.where((key) => key == 'settingsAsrLocalTruncatedNotice').length,
      1,
    );
    expect(
      notices.where((key) => key == 'settingsAsrLocalPartialNotice'),
      isEmpty,
    );
    expect(text, 'alpha beta');
  });

  test('truncated and failed chunks surface both notices', () async {
    final env = await _boot(
      profile: _localProfile(chunkSeconds: 30),
      localEngineWholeFileMaxBytes: 1000,
      retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
    );
    addTearDown(env.dispose);
    env.server.transcriptionStatusFor = (upload) =>
        upload.index == 1 ? 500 : 200;
    env.server.transcriptionJson = (_) => <String, Object?>{
      'text': 'alpha',
      'truncated': true,
    };
    await env.service.loadSettings();
    final open = await env.service.openLocalTranscription();
    expect(open.isReady, isTrue);
    final notices = <String>[];
    final text = await open.client!.transcribePcm16k(
      pcm16(31000, sampleRate: 16000),
      AsrLocalPcmCallbacks(
        onProgress: (_) {},
        isCancelled: () => false,
        verifyUnchanged: () async {},
        onNotice: notices.add,
      ),
    );
    expect(env.server.inferenceRequests, 2);
    expect(
      notices.where((key) => key == 'settingsAsrLocalTruncatedNotice').length,
      1,
    );
    expect(
      notices.where((key) => key == 'settingsAsrLocalPartialNotice').length,
      1,
    );
    expect(text, contains('alpha'));
    expect(text, contains(_zh.settingsAsrLocalPartialFailedSegment));
  });

  test('chunked controller outcome prefers the truncated notice over the failed-chunk notice', () async {
    final env = await _boot(
      profile: _localProfile(chunkSeconds: 30),
      localEngineWholeFileMaxBytes: 1000,
      retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
    );
    addTearDown(env.dispose);
    env.server.transcriptionStatusFor = (upload) =>
        upload.index == 2 ? 500 : 200;
    env.server.transcriptionJson = (upload) => upload.index == 1
        ? <String, Object?>{'text': 'part1', 'truncated': true}
        : <String, Object?>{'text': 'part${upload.index}'};
    final c = _controller(env.service);
    await c.loadAsrProfiles();
    const id = 9804;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    await _writeWavIncremental(
      path,
      sampleRate: 16000,
      dataBytes: 65000 * 32,
    );

    final outcome = await c.transcribeLocalExport(path);

    expect(env.server.inferenceRequests, 3);
    expect(outcome.noticeKey, 'settingsAsrLocalTruncatedNotice');
    expect(outcome.notice, _zhArb('settingsAsrLocalTruncatedNotice'));
    expect(_partialOf(outcome), isTrue);
    expect(outcome.status, LocalTranscriptionStatus.done);
    final marker = _zh.settingsAsrLocalPartialFailedSegment;
    expect(outcome.text, contains('part0'));
    expect(outcome.text, contains('part1'));
    expect(outcome.text, contains(marker));
    expect(outcome.message, '${_zh.asrLocalDone}\n${outcome.notice}');
  });

  test('complete reply is stored without a partial mark or notice', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    env.server.transcriptionJson = (_) => <String, Object?>{
      'text': 'complete words',
    };
    final c = _controller(env.service);
    await c.loadAsrProfiles();
    const id = 9805;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, 'complete words');
    expect(outcome.noticeKey, isNull);
    expect(outcome.notice, isNull);
    expect(outcome.message, _zh.asrLocalDone);
    expect(_partialOf(outcome), isNot(true));
    expect(c.transcriptForPath(path), 'complete words');
    expect(c.transcriptForFileId(id), 'complete words');
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], 'complete words');
    expect(_partialOf(stored.metadata['file:$id']), isNot(true));
    expect(env.server.inferenceRequests, 1);
  });

  test('empty truncated reply without an existing transcript fails with the empty transcription message', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    env.server.transcriptionJson = (_) => <String, Object?>{
      'text': '   ',
      'truncated': true,
    };
    final c = _controller(env.service);
    await c.loadAsrProfiles();
    const id = 9806;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.failed);
    expect(outcome.message, _zh.errorTranscriptionEmpty);
    expect(outcome.text, '');
    expect(c.transcriptForPath(path), isNull);
    expect(c.transcriptForFileId(id), isNull);
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], isNull);
    expect(stored.byFileId[id], isNull);
    expect(env.server.inferenceRequests, 1);
  });

  test('empty truncated reply keeps an existing complete transcript', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    env.server.transcriptionJson = (_) => <String, Object?>{
      'text': '',
      'truncated': true,
    };
    const id = 9807;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);
    await _seedCompleteTranscript(
      path: path,
      fileId: id,
      text: 'existing complete',
      revision: 2,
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
    expect(outcome.notice, isNotEmpty);
    expect(c.transcriptForPath(path), 'existing complete');
    expect(c.transcriptForFileId(id), 'existing complete');
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], 'existing complete');
    expect(stored.metadata['file:$id']?.revision, 2);
    expect(_partialOf(stored.metadata['file:$id']), isNot(true));
    expect(env.server.inferenceRequests, 1);
  });

  test('batch statistics count a truncated item as transcribed with a partial notice', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    env.server.transcriptionJson = (upload) => upload.index == 0
        ? <String, Object?>{'text': 'partial first', 'truncated': true}
        : <String, Object?>{'text': 'complete second'};
    final c = _controller(env.service);
    await c.loadAsrProfiles();
    const id0 = 9808;
    const id1 = 9809;
    final path0 = p.join(_root.exportsDir.path, '$id0.wav');
    final path1 = p.join(_root.exportsDir.path, '$id1.wav');
    await _writeWavIncremental(path0, sampleRate: 16000, dataBytes: 32000);
    await _writeWavIncremental(path1, sampleRate: 16000, dataBytes: 32000);
    c.exportedPaths = <String>[path0, path1];
    c.localPathsByFileId.addAll(<int, String>{id0: path0, id1: path1});

    final batch = await c.transcribeLocalExports(<String>[path0, path1]);

    expect(batch.transcribed, 2);
    expect(batch.skipped, 0);
    expect(batch.failed, isEmpty);
    expect(batch.remainingPaths, isEmpty);
    expect(batch.cancelled, isFalse);
    expect(batch.partialNoticeCount, 1);
    expect(batch.firstNotice, isNotNull);
    expect(batch.firstNotice, isNotEmpty);
    expect(batch.firstNotice, _zhArb('settingsAsrLocalTruncatedNotice'));
    expect(c.transcriptForFileId(id0), 'partial first');
    expect(c.transcriptForFileId(id1), 'complete second');
    final view0 = c.recordingView(RecordingReference(fileId: id0, path: path0));
    final view1 = c.recordingView(RecordingReference(fileId: id1, path: path1));
    expect(_partialOf(view0), isTrue);
    expect(_partialOf(view1), isFalse);
    final stored = await TranscriptStore.load();
    expect(_partialOf(stored.metadata['file:$id0']), isTrue);
    expect(_partialOf(stored.metadata['file:$id1']), isFalse);
    expect(env.server.inferenceRequests, 2);
  });

  test('batch overwrite of an existing complete transcript is counted as kept existing', () async {
    final env = await _boot();
    addTearDown(env.dispose);
    env.server.transcriptionJson = (_) => <String, Object?>{
      'text': 'truncated batch',
      'truncated': true,
    };
    const id = 9810;
    final path = p.join(_root.exportsDir.path, '$id.wav');
    await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);
    await _seedCompleteTranscript(
      path: path,
      fileId: id,
      text: 'existing complete',
      revision: 3,
      translation: 'existing translation',
      segments: <Map<String, Object?>>[
        <String, Object?>{'startMs': 0, 'endMs': 1000, 'text': 'old seg'},
      ],
    );
    final c = _controller(env.service, loadPersistedState: true);
    await c.loadAsrProfiles();
    await c.transcriptsReady;
    c.exportedPaths = <String>[path];
    c.localPathsByFileId[id] = path;

    final batch = await c.transcribeLocalExports(
      <String>[path],
      overwriteExisting: true,
    );

    expect(_keptExistingOf(batch), 1);
    expect(batch.transcribed, 0);
    expect(batch.skipped, 0);
    expect(batch.failed, isEmpty);
    expect(batch.remainingPaths, isEmpty);
    expect(batch.cancelled, isFalse);
    expect(batch.partialNoticeCount, 1);
    expect(batch.firstNotice, isNotNull);
    expect(batch.firstNotice, isNotEmpty);
    expect(batch.firstNotice, _zhArb('settingsAsrLocalTruncatedNotice'));
    expect(c.transcriptForPath(path), 'existing complete');
    expect(c.transcriptForFileId(id), 'existing complete');
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], 'existing complete');
    expect(stored.byFileId[id], 'existing complete');
    expect(stored.metadata['file:$id']?.revision, 3);
    expect(_partialOf(stored.metadata['file:$id']), isNot(true));
    expect(stored.translations['file:$id']?.text, 'existing translation');
    expect(stored.segmentsByFileId[id], hasLength(1));
    expect(env.server.inferenceRequests, 1);
  });
}
