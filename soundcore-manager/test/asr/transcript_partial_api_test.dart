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
import 'package:anker_recorder/platform/asr_service/adapters/openai_adapter.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/platform/transcription_engine_service.dart';
import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:anker_recorder/platform/transcription_model_store.dart';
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

final _zh = lookupAppLocalizations(const Locale('zh'));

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

AsrProfile _openAiProfile(String baseUrl) => AsrProfile(
  id: 'p_openai_parse',
  label: 'OpenAI',
  provider: AsrProviderIds.openAi,
  baseUrl: baseUrl,
  model: 'gpt-transcribe',
  mode: AsrMode.batch,
  chunkSeconds: 6,
  secretRef: 'memory:p_openai_parse',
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
  final tempDir = await Directory.systemTemp.createTemp('anker_partial_api_');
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

late AppTestRoot _root;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_partial_api_');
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

  group('AsrInferenceReply parse matrix', () {
    const adapter = AsrInferenceAdapter();

    test('decodes text, segments, truncated and notice from one reply', () {
      final reply = adapter.parseBatchReply(
        200,
        const <String, String>{'content-type': 'application/json'},
        jsonEncode(<String, Object?>{
          'text': '  hello world  ',
          'segments': <Object?>[
            <String, Object?>{'start_ms': 0, 'end_ms': 1200, 'text': 'hello'},
            <String, Object?>{
              'startMs': 1200,
              'endMs': 2500,
              'text': '  world  ',
            },
            <String, Object?>{'start_ms': 9999, 'end_ms': 1, 'text': 'bad'},
          ],
          'truncated': true,
          'notice': '  output-truncated  ',
        }),
      );
      expect(reply.text, 'hello world');
      expect(reply.truncated, isTrue);
      expect(reply.notice, 'output-truncated');
      expect(reply.segments, hasLength(2));
      expect(
        reply.segments[0],
        TranscriptSegment(startMs: 0, endMs: 1200, text: 'hello'),
      );
      expect(
        reply.segments[1],
        TranscriptSegment(startMs: 1200, endMs: 2500, text: 'world'),
      );
    });

    test('keeps the raw text fallback for plain and non-string payloads', () {
      final plain = adapter.parseBatchReply(
        200,
        const <String, String>{},
        '  plain words\n',
      );
      expect(plain.text, 'plain words');
      expect(plain.segments, isEmpty);
      expect(plain.truncated, isFalse);
      expect(plain.notice, isNull);

      final rawJson = adapter.parseBatchReply(
        200,
        const <String, String>{},
        '{"ok":true}',
      );
      expect(rawJson.text, '{"ok":true}');
      expect(rawJson.segments, isEmpty);
      expect(rawJson.truncated, isFalse);

      final nonString = adapter.parseBatchReply(
        200,
        const <String, String>{},
        jsonEncode(<String, Object?>{'text': 42}),
      );
      expect(nonString.text, '{"text":42}');
    });

    test('maps non-2xx statuses exactly like mapOpenAiHttpError', () {
      const body = '{"error":{"code":"bad_key","message":"echo sk-secret"}}';
      for (final status in <int>[401, 403, 413, 429, 500]) {
        AsrProviderException? caught;
        try {
          adapter.parseBatchReply(status, const <String, String>{}, body);
        } on AsrProviderException catch (error) {
          caught = error;
        }
        expect(caught, isNotNull, reason: '$status');
        expect(
          caught!.error,
          mapOpenAiHttpError(status: status, body: body),
          reason: '$status',
        );
      }
    });

    test('treats only JSON true as truncated', () {
      for (final value in <Object?>[
        'true',
        1,
        'false',
        false,
        null,
        <String, Object?>{},
      ]) {
        final reply = adapter.parseBatchReply(
          200,
          const <String, String>{},
          jsonEncode(<String, Object?>{'text': 't', 'truncated': value}),
        );
        expect(reply.truncated, isFalse, reason: 'truncated=$value');
      }
      final explicit = adapter.parseBatchReply(
        200,
        const <String, String>{},
        jsonEncode(<String, Object?>{'text': 't', 'truncated': true}),
      );
      expect(explicit.truncated, isTrue);
    });

    test('trims notices and drops blank or non-string values', () {
      final trimmed = adapter.parseBatchReply(
        200,
        const <String, String>{},
        jsonEncode(<String, Object?>{'text': 't', 'notice': '  keep me  '}),
      );
      expect(trimmed.notice, 'keep me');
      for (final value in <Object?>[
        '',
        '   ',
        42,
        true,
        <String, Object?>{},
        <Object?>[],
      ]) {
        final reply = adapter.parseBatchReply(
          200,
          const <String, String>{},
          jsonEncode(<String, Object?>{'text': 't', 'notice': value}),
        );
        expect(reply.notice, isNull, reason: 'notice=$value');
      }
      final missing = adapter.parseBatchReply(
        200,
        const <String, String>{},
        '{"text":"t"}',
      );
      expect(missing.notice, isNull);
    });

    test('degrades malformed segments to an empty list', () {
      for (final value in <Object?>[
        'nope',
        5,
        <String, Object?>{'start_ms': 0},
        <Object?>[
          1,
          'x',
          <String, Object?>{'start_ms': -1, 'end_ms': 5, 'text': 'bad'},
        ],
      ]) {
        final reply = adapter.parseBatchReply(
          200,
          const <String, String>{},
          jsonEncode(<String, Object?>{'text': 't', 'segments': value}),
        );
        expect(reply.segments, isEmpty, reason: 'segments=$value');
      }
    });

    test(
      'parseBatchResponse and parseSegments remain text-only views of the same decode',
      () {
        final body = jsonEncode(<String, Object?>{
          'text': ' shared ',
          'segments': <Object?>[
            <String, Object?>{'start_ms': 0, 'end_ms': 1000, 'text': 'part'},
          ],
          'truncated': true,
          'notice': 'output-truncated',
        });
        final reply = adapter.parseBatchReply(
          200,
          const <String, String>{},
          body,
        );
        expect(
          adapter.parseBatchResponse(200, const <String, String>{}, body),
          reply.text,
        );
        expect(
          adapter.parseBatchResponse(200, const <String, String>{}, body),
          'shared',
        );
        expect(adapter.parseSegments(body), reply.segments);
        expect(adapter.parseSegments(' plain '), isEmpty);
        expect(
          adapter.parseBatchResponse(200, const <String, String>{}, ' plain '),
          'plain',
        );
      },
    );

    test('AsrInferenceReply defaults are empty, complete and without a notice', () {
      final reply = AsrInferenceReply(text: 'only');
      expect(reply.text, 'only');
      expect(reply.segments, isEmpty);
      expect(reply.truncated, isFalse);
      expect(reply.notice, isNull);
    });
  });

  group('Additive defaults and persistence', () {
    test('AsrEvent.resultPartial defaults to false and can be set', () {
      final plain = AsrEvent(type: 'partial', takeToken: 1);
      expect(plain.resultPartial, isFalse);
      final marked = AsrEvent(
        type: 'final',
        takeToken: 2,
        fileId: 7,
        text: 'x',
        resultPartial: true,
      );
      expect(marked.resultPartial, isTrue);
      expect(marked.isFinal, isTrue);
      expect(marked.fileId, 7);
    });

    test(
      'TranscriptMetadata partial JSON is omitted when false and round-trips when true',
      () {
        const complete = TranscriptMetadata(
          provider: 'inference',
          sourceLanguage: 'zh',
          revision: 2,
        );
        expect(complete.partial, isFalse);
        expect(complete.toJson().containsKey('partial'), isFalse);
        const partial = TranscriptMetadata(
          provider: 'inference',
          sourceLanguage: 'zh',
          revision: 2,
          partial: true,
        );
        expect(partial.partial, isTrue);
        expect(partial.toJson()['partial'], isTrue);
        expect(TranscriptMetadata.fromJson(partial.toJson()).partial, isTrue);
        final old = TranscriptMetadata.fromJson(<String, Object?>{
          'provider': 'inference',
          'sourceLanguage': 'zh',
          'revision': 2,
        });
        expect(old.partial, isFalse);
        for (final value in <Object?>['true', 1, <String, Object?>{}]) {
          final decoded = TranscriptMetadata.fromJson(<String, Object?>{
            'provider': 'inference',
            'revision': 2,
            'partial': value,
          });
          expect(decoded.partial, isFalse, reason: 'partial=$value');
        }
      },
    );

    test('LocalTranscriptionOutcome partial defaults and done constructor', () {
      const plain = LocalTranscriptionOutcome(
        status: LocalTranscriptionStatus.done,
        message: 'ok',
      );
      expect(plain.partial, isFalse);
      const marked = LocalTranscriptionOutcome(
        status: LocalTranscriptionStatus.done,
        message: 'ok',
        partial: true,
      );
      expect(marked.partial, isTrue);
      final done = LocalTranscriptionOutcome.done(
        'text',
        notice: 'n',
        noticeKey: 'k',
      );
      expect(done.partial, isFalse);
      expect(done.status, LocalTranscriptionStatus.done);
      expect(done.text, 'text');
      expect(done.notice, 'n');
      expect(done.noticeKey, 'k');
      final partialDone = LocalTranscriptionOutcome.done(
        'text',
        notice: 'n',
        noticeKey: 'k',
        partial: true,
      );
      expect(partialDone.partial, isTrue);
      expect(partialDone.status, LocalTranscriptionStatus.done);
      expect(partialDone.text, 'text');
      expect(partialDone.notice, 'n');
      expect(partialDone.noticeKey, 'k');
      const failed = LocalTranscriptionOutcome.failed('boom');
      expect(failed.partial, isFalse);
      expect(failed.status, LocalTranscriptionStatus.failed);
    });

    test('LocalTranscriptionStatus exposes keptExisting', () {
      expect(LocalTranscriptionStatus.keptExisting.name, 'keptExisting');
      expect(
        LocalTranscriptionStatus.values,
        contains(LocalTranscriptionStatus.keptExisting),
      );
    });

    test('BatchTranscriptionOutcome keptExisting defaults to zero', () {
      const plain = BatchTranscriptionOutcome(
        transcribed: 1,
        skipped: 0,
        failed: <BatchTranscriptionFailure>[],
        remainingPaths: <String>[],
        cancelled: false,
      );
      expect(plain.keptExisting, 0);
      const kept = BatchTranscriptionOutcome(
        transcribed: 0,
        skipped: 0,
        failed: <BatchTranscriptionFailure>[],
        remainingPaths: <String>[],
        cancelled: false,
        keptExisting: 2,
      );
      expect(kept.keptExisting, 2);
    });

    test('RecordingViewData partial defaults to false', () {
      const reference = RecordingReference(fileId: 7);
      const plain = RecordingViewData(
        reference: reference,
        title: 't',
        text: 'x',
      );
      expect(plain.partial, isFalse);
      const marked = RecordingViewData(
        reference: reference,
        title: 't',
        text: 'x',
        partial: true,
      );
      expect(marked.partial, isTrue);
    });
  });

  group('Notice selector and parse seam through the controller', () {
    test(
      'local engine profile parses structured replies through the shared inference parse',
      () async {
        final env = await _boot();
        addTearDown(env.dispose);
        env.server.transcriptionJson = (_) => <String, Object?>{
          'text': 'engine text',
          'segments': <Object?>[
            <String, Object?>{'start_ms': 0, 'end_ms': 1000, 'text': 'seg'},
          ],
          'truncated': true,
          'notice': 'output-truncated',
        };
        final c = _controller(env.service);
        await c.loadAsrProfiles();
        const id = 9951;
        final path = p.join(_root.exportsDir.path, '$id.wav');
        await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);

        final outcome = await c.transcribeLocalExport(path);

        expect(outcome.status, LocalTranscriptionStatus.done);
        expect(outcome.text, 'engine text');
        expect(outcome.partial, isTrue);
        expect(outcome.noticeKey, 'settingsAsrLocalTruncatedNotice');
        expect(outcome.notice, _zh.settingsAsrLocalTruncatedNotice);
        final segments = c.transcriptSegmentsByFileId[id];
        expect(segments, hasLength(1));
        expect(
          segments![0],
          TranscriptSegment(startMs: 0, endMs: 1000, text: 'seg'),
        );
        expect(c.transcriptForPath(path), 'engine text');
        expect(env.server.inferenceRequests, 1);
      },
    );

    test(
      'open ai profile ignores structured truncation fields from a non-inference adapter',
      () async {
        final server = await FakeAsrServer.start();
        addTearDown(server.close);
        server.transcriptionJson = (_) => <String, Object?>{
          'text': 'plain text',
          'segments': <Object?>[
            <String, Object?>{'start_ms': 0, 'end_ms': 100, 'text': 'plain'},
          ],
          'truncated': true,
          'notice': 'output-truncated',
        };
        final env = await _boot(
          server: server,
          profile: _openAiProfile(server.baseUrl),
        );
        addTearDown(env.dispose);
        final c = _controller(env.service);
        await c.loadAsrProfiles();
        const id = 9952;
        final path = p.join(_root.exportsDir.path, '$id.wav');
        await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);

        final outcome = await c.transcribeLocalExport(path);

        expect(outcome.status, LocalTranscriptionStatus.done);
        expect(outcome.text, 'plain text');
        expect(outcome.partial, isFalse);
        expect(outcome.noticeKey, isNull);
        expect(outcome.notice, isNull);
        expect(c.transcriptSegmentsByFileId[id], isNull);
        expect(server.openAiTranscriptionRequests, 1);
        expect(server.inferenceRequests, 0);
      },
    );

    test(
      'notice selector prioritizes the truncated key over an earlier native notice',
      () async {
        final env = await _boot(
          profile: _localProfile(chunkSeconds: 30),
          localEngineWholeFileMaxBytes: 1000,
          retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
        );
        addTearDown(env.dispose);
        env.server.transcriptionJson = (upload) => upload.index == 0
            ? <String, Object?>{'text': 'part0', 'notice': 'output-repetition'}
            : <String, Object?>{
                'text': 'part1',
                'truncated': true,
                'notice': 'output-truncated',
              };
        final c = _controller(env.service);
        await c.loadAsrProfiles();
        const id = 9953;
        final path = p.join(_root.exportsDir.path, '$id.wav');
        await _writeWavIncremental(
          path,
          sampleRate: 16000,
          dataBytes: 31000 * 32,
        );

        final outcome = await c.transcribeLocalExport(path);

        expect(env.server.inferenceRequests, 2);
        expect(outcome.status, LocalTranscriptionStatus.done);
        expect(outcome.text, 'part0 part1');
        expect(outcome.noticeKey, 'settingsAsrLocalTruncatedNotice');
        expect(outcome.notice, _zh.settingsAsrLocalTruncatedNotice);
        expect(outcome.partial, isTrue);
      },
    );

    test(
      'notice selector prioritizes the failed-segment key over an earlier native notice',
      () async {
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
          'notice': 'output-repetition',
        };
        final c = _controller(env.service);
        await c.loadAsrProfiles();
        const id = 9954;
        final path = p.join(_root.exportsDir.path, '$id.wav');
        await _writeWavIncremental(
          path,
          sampleRate: 16000,
          dataBytes: 31000 * 32,
        );

        final outcome = await c.transcribeLocalExport(path);

        expect(env.server.inferenceRequests, 2);
        expect(outcome.status, LocalTranscriptionStatus.done);
        expect(outcome.text, contains('alpha'));
        expect(outcome.noticeKey, 'settingsAsrLocalPartialNotice');
        expect(outcome.notice, _zh.settingsAsrLocalPartialNotice);
        expect(outcome.partial, isTrue);
      },
    );

    test(
      'notice selector prioritizes the truncated key over the failed-segment key',
      () async {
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
        final c = _controller(env.service);
        await c.loadAsrProfiles();
        const id = 9958;
        final path = p.join(_root.exportsDir.path, '$id.wav');
        await _writeWavIncremental(
          path,
          sampleRate: 16000,
          dataBytes: 31000 * 32,
        );

        final outcome = await c.transcribeLocalExport(path);

        expect(env.server.inferenceRequests, 2);
        expect(outcome.status, LocalTranscriptionStatus.done);
        expect(outcome.noticeKey, 'settingsAsrLocalTruncatedNotice');
        expect(outcome.notice, _zh.settingsAsrLocalTruncatedNotice);
        expect(outcome.partial, isTrue);
      },
    );

    test(
      'notice selector prefers a mapped notice over an earlier unknown native notice',
      () async {
        final env = await _boot(
          profile: _localProfile(chunkSeconds: 30),
          localEngineWholeFileMaxBytes: 1000,
          retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
        );
        addTearDown(env.dispose);
        env.server.transcriptionJson = (upload) => upload.index == 0
            ? <String, Object?>{'text': 'part0', 'notice': 'output-repetition'}
            : <String, Object?>{
                'text': 'part1',
                'notice': 'settingsAsrFallbackIatNotice',
              };
        final c = _controller(env.service);
        await c.loadAsrProfiles();
        const id = 9955;
        final path = p.join(_root.exportsDir.path, '$id.wav');
        await _writeWavIncremental(
          path,
          sampleRate: 16000,
          dataBytes: 31000 * 32,
        );

        final outcome = await c.transcribeLocalExport(path);

        expect(env.server.inferenceRequests, 2);
        expect(outcome.status, LocalTranscriptionStatus.done);
        expect(outcome.text, 'part0 part1');
        expect(outcome.noticeKey, 'settingsAsrFallbackIatNotice');
        expect(outcome.notice, _zh.settingsAsrFallbackIatNotice);
        expect(outcome.partial, isFalse);
      },
    );

    test(
      'notice selector falls back to the first unknown native notice without a partial mark',
      () async {
        final env = await _boot();
        addTearDown(env.dispose);
        env.server.transcriptionJson = (_) => <String, Object?>{
          'text': 'native words',
          'notice': 'output-repetition',
        };
        final c = _controller(env.service);
        await c.loadAsrProfiles();
        const id = 9956;
        final path = p.join(_root.exportsDir.path, '$id.wav');
        await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);

        final outcome = await c.transcribeLocalExport(path);

        expect(outcome.status, LocalTranscriptionStatus.done);
        expect(outcome.text, 'native words');
        expect(outcome.noticeKey, 'output-repetition');
        expect(outcome.notice, isNull);
        expect(outcome.partial, isFalse);
      },
    );

    test(
      'notice selector returns null when a complete reply carries no notice',
      () async {
        final env = await _boot();
        addTearDown(env.dispose);
        env.server.transcriptionJson = (_) => <String, Object?>{
          'text': 'complete words',
        };
        final c = _controller(env.service);
        await c.loadAsrProfiles();
        const id = 9957;
        final path = p.join(_root.exportsDir.path, '$id.wav');
        await _writeWavIncremental(path, sampleRate: 16000, dataBytes: 32000);

        final outcome = await c.transcribeLocalExport(path);

        expect(outcome.status, LocalTranscriptionStatus.done);
        expect(outcome.text, 'complete words');
        expect(outcome.noticeKey, isNull);
        expect(outcome.notice, isNull);
        expect(outcome.partial, isFalse);
        expect(outcome.message, _zh.asrLocalDone);
      },
    );
  });
}
