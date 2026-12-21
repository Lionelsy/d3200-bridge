// Detail-page local file transcription through the RecorderController
// and active cloud profiles.
//
// Covers:
//   * Doubao ≤10 min silence-split fast-push segments (>10 min file opens two
//     streaming sessions and joins their finals);
//   * Doubao failure maps to the explicit realtime-only hint without leaking
//     provider body/credentials;
//   * xfyunLfasr `fileMode=auto`: ≤55 s routes to signed IAT only, >55 s uploads
//     and polls LFASR, and 10105/11200 falls back to segmented IAT with the
//     localized notice preserved in `LocalTranscriptionOutcome`;
//   * xfyunIat file segmentation at 55 s.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_secret_bundle_store.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_service/adapters/doubao_protocol.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/protocol/frame.dart';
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
import '../support/asr_cloud_fakes.dart';
import '../support/asr_fakes.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;
late Directory _exports;
late Directory _settingsDir;
late Directory _tempDir;

final _zh = lookupAppLocalizations(const Locale('zh'));

Uint8List _doubaoServerFrame({
  int messageType = DoubaoMessageType.serverFullResponse,
  int flags = DoubaoFlags.posSequence,
  int? sequence,
  int? errorCode,
  required Map<String, Object?> payload,
}) {
  final encoded = utf8.encode(jsonEncode(payload));
  final body = gzip.encode(encoded);
  final builder = BytesBuilder(copy: false)
    ..add(<int>[
      0x11,
      ((messageType & 0xf) << 4) | (flags & 0xf),
      (0x1 << 4) | 1,
      0x00,
    ]);
  if (flags & DoubaoFlags.posSequence != 0) {
    final bytes = Uint8List(4);
    ByteData.sublistView(bytes).setInt32(0, sequence ?? 1, Endian.big);
    builder.add(bytes);
  }
  if (messageType == DoubaoMessageType.serverErrorResponse) {
    final code = Uint8List(4);
    ByteData.sublistView(code).setInt32(0, errorCode ?? 45000081, Endian.big);
    final size = Uint8List(4);
    ByteData.sublistView(size).setUint32(0, body.length, Endian.big);
    builder
      ..add(code)
      ..add(size)
      ..add(body);
  } else {
    final size = Uint8List(4);
    ByteData.sublistView(size).setUint32(0, body.length, Endian.big);
    builder
      ..add(size)
      ..add(body);
  }
  return builder.takeBytes();
}

class _FakeLfasrHttp {
  _FakeLfasrHttp._(this._server);

  static Future<_FakeLfasrHttp> start({
    required String uploadJson,
    required List<String> resultJsonSequence,
    Completer<void>? responseGate,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fake = _FakeLfasrHttp._(server);
    var resultIndex = 0;
    server.listen((request) async {
      final body = await request.fold<List<int>>(<int>[], (acc, chunk) {
        acc.addAll(chunk);
        return acc;
      });
      fake.requests.add(
        (
          method: request.method,
          uri: request.uri,
          contentType: request.headers.contentType?.mimeType,
          bodyBytes: Uint8List.fromList(body),
        ),
      );
      if (responseGate != null) await responseGate.future;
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
        // The client aborted or timed out while the response was gated.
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

Future<void> _resetLocalState() async {
  final type = FileSystemEntity.typeSync(_root.transcriptsFile.path);
  if (type == FileSystemEntityType.directory) {
    Directory(_root.transcriptsFile.path).deleteSync(recursive: true);
  } else if (type == FileSystemEntityType.file) {
    File(_root.transcriptsFile.path).deleteSync();
  }
  final temporary = File('${_root.transcriptsFile.path}.tmp');
  if (temporary.existsSync()) temporary.deleteSync();
  if (_exports.existsSync()) _exports.deleteSync(recursive: true);
  _exports.createSync(recursive: true);
}

String _writeWav16k(int fileId, int seconds, {bool speech = false}) {
  final path = p.join(_exports.path, '$fileId.wav');
  final bytes = Uint8List(16000 * 2 * seconds);
  if (speech) {
    final view = ByteData.sublistView(bytes);
    for (var i = 0; i < bytes.length ~/ 2; i++) {
      view.setInt16(i * 2, i.isEven ? 1000 : -1000, Endian.little);
    }
  }
  File(path).writeAsBytesSync(buildWav16k(bytes), flush: true);
  return path;
}

String _writeWav48k(int fileId, {int frames = 2}) {
  final path = p.join(_exports.path, '$fileId.wav');
  File(path).writeAsBytesSync(wavForOpus(frames * opusFrameBytes), flush: true);
  return path;
}

AsrProfile _profile({
  required String id,
  required String provider,
  String baseUrl = '',
  String model = '',
  int timeoutMs = 10000,
  int chunkSeconds = 6,
  Map<String, Object?> options = const <String, Object?>{},
}) => AsrProfile(
  id: id,
  label: provider,
  provider: provider,
  baseUrl: baseUrl,
  model: model,
  timeoutMs: timeoutMs,
  chunkSeconds: chunkSeconds,
  options: options,
  secretRef: 'memory:$id',
);

Future<AsrService> _serviceFor({
  required AsrProfile profile,
  required AsrSecretBundle secret,
  AsrHttpClient? httpClient,
  AsrRetryPolicy retryPolicy = const AsrRetryPolicy(),
}) async {
  final store = AsrProfileStore(
    fileResolver: () async =>
        File(p.join(_tempDir.path, 'profiles_${profile.id}.json')),
    legacyFileResolver: () async =>
        File(p.join(_tempDir.path, 'legacy_${profile.id}.json')),
  );
  final memory = MemoryAsrSecretBundleStore();
  await memory.write(secret);
  await store.save(
    AsrProfilesDocument(
      activeProfileId: profile.id,
      profiles: <AsrProfile>[profile],
    ),
  );
  final service = AsrService.forTesting(
    settingsLoader: () async => const AsrSettings(),
    settingsSaver: (_) async {},
    secretStore: MemoryAsrSecretStore(),
    httpClient: httpClient,
    profileStore: store,
    profileTransaction: AsrProfileTransaction(profileStore: store),
    profileSecretStore: memory,
    pcmPort: 0,
    retryPolicy: retryPolicy,
    logSink: (_) {},
  );
  addTearDown(service.dispose);
  return service;
}

RecorderController _controller(AsrService asr) {
  final controller = RecorderController(
    ble: _NoopBle(),
    loadPersistedState: false,
    asrService: asr,
    persistedDeviceLoader: () async =>
        (bound: false, device: null, info: null),
    audioProfileSink: (_) async {},
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
  );
  addTearDown(controller.dispose);
  return controller;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_profile_local_');
    _settingsDir = await Directory.systemTemp.createTemp(
      'anker_profile_local_settings_',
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
    _tempDir = await Directory.systemTemp.createTemp(
      'anker_profile_local_store_',
    );
    AsrSecretSaveJournal.debugFileOverride = File(
      p.join(_tempDir.path, 'asr_secret_save.json'),
    );
  });

  tearDown(() async {
    AsrSecretSaveJournal.debugFileOverride = null;
    await AsrProfileStore.debugDrainPendingWrites();
    try {
      if (await _tempDir.exists()) await _tempDir.delete(recursive: true);
    } catch (_) {}
  });

  test('doubaoStream local file >10 min splits fast-push segments and joins finals', () async {
    final framesByConnection = <int, List<Map<String, Object?>>>{};
    final ws = await FakeCloudWsServer.start((connection) {
      framesByConnection[connection.index] = <Map<String, Object?>>[];
      connection.incoming.listen((data) async {
        if (data is! List<int>) return;
        final bytes = data is Uint8List ? data : Uint8List.fromList(data);
        if (bytes.length < 4) return;
        final header = DoubaoHeader.parse(bytes);
        if (header.messageType == DoubaoMessageType.clientFullRequest) {
          return;
        }
        final isLast = (header.flags & DoubaoFlags.negSequence) != 0;
        framesByConnection[connection.index]!.add(<String, Object?>{
          'flags': header.flags,
          'last': isLast,
        });
        if (isLast) {
          await connection.sendBytes(
            _doubaoServerFrame(
              flags: DoubaoFlags.posSequence | DoubaoFlags.negSequence,
              sequence: 99,
              payload: <String, Object?>{
                'result': <String, Object?>{'text': '段${connection.index}'},
              },
            ),
          );
        }
      });
    });
    addTearDown(ws.close);

    const fileId = 3001;
    final path = _writeWav16k(fileId, 601);
    final asr = await _serviceFor(
      profile: _profile(
        id: 'p_doubao_long',
        provider: AsrProviderIds.doubaoStream,
        baseUrl: ws.wsBase,
        timeoutMs: 20000,
        options: const <String, Object?>{
          'resourceId': 'volc.seedasr.sauc.duration',
          'authMode': 'appKey',
        },
      ),
      secret: const AsrSecretBundle(
        appId: 'app-long',
        accessToken: 'token-long',
      ),
    );
    final c = _controller(asr);
    final fractions = <double>[];
    void onProgress() {
      final job = c.localTranscription.value;
      if (job != null) fractions.add(job.fraction);
    }

    c.localTranscription.addListener(onProgress);
    addTearDown(() => c.localTranscription.removeListener(onProgress));
    await c.loadAsrSettings();

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, '段0段1');
    expect(outcome.message, _zh.asrLocalDone);
    expect(outcome.noticeKey, isNull);
    expect(c.transcriptForPath(path), '段0段1');
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], '段0段1');
    expect(stored.byFileId[fileId], '段0段1');
    expect(ws.connections, hasLength(2), reason: '601 s -> 600 s + 1 s');
    final first = framesByConnection[0]!;
    final second = framesByConnection[1]!;
    expect(
      first.where((frame) => frame['last'] == false).length,
      3000,
      reason: '600 s @ 16 kHz = 3000 × 6400-byte frames',
    );
    expect(
      second.where((frame) => frame['last'] == false).length,
      5,
      reason: '1 s @ 16 kHz = 5 × 6400-byte frames',
    );
    expect(first.where((frame) => frame['last'] == true), hasLength(1));
    expect(second.where((frame) => frame['last'] == true), hasLength(1));
    expect(fractions.any((fraction) => fraction == 1.0), isTrue);
    expect(c.localTranscription.value, isNull);
  });

  test('doubaoStream local failure surfaces the realtime-only hint without secret leak', () async {
    final ws = await FakeCloudWsServer.start((connection) {
      connection.incoming.listen((data) async {
        if (data is! List<int>) return;
        final bytes = data is Uint8List ? data : Uint8List.fromList(data);
        if (bytes.length < 4) return;
        final header = DoubaoHeader.parse(bytes);
        if (header.messageType == DoubaoMessageType.clientFullRequest) {
          await connection.sendBytes(
            _doubaoServerFrame(
              messageType: DoubaoMessageType.serverErrorResponse,
              flags: 0,
              errorCode: 45000081,
              payload: const <String, Object?>{
                'message': 'raw body token-file should-not-leak',
              },
            ),
          );
        }
      });
    });
    addTearDown(ws.close);

    const fileId = 3002;
    // 48 kHz WAV exercises the 48k→16k downsampling branch of the whole-file
    // reader as well.
    final path = _writeWav48k(fileId);
    final asr = await _serviceFor(
      profile: _profile(
        id: 'p_doubao_fail',
        provider: AsrProviderIds.doubaoStream,
        baseUrl: ws.wsBase,
        timeoutMs: 3000,
        options: const <String, Object?>{
          'resourceId': 'volc.seedasr.sauc.duration',
          'authMode': 'appKey',
        },
      ),
      secret: const AsrSecretBundle(
        appId: 'app-file',
        accessToken: 'token-file',
      ),
    );
    final c = _controller(asr);
    await c.loadAsrSettings();

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.failed);
    expect(outcome.message, contains(_zh.settingsAsrErrorKeepAudio));
    expect(outcome.message, contains(_zh.settingsAsrErrorFileRealtimeOnly));
    expect(outcome.message, isNot(contains('token-file')));
    expect(outcome.message, isNot(contains('app-file')));
    expect(outcome.message, isNot(contains('raw body')));
    expect(outcome.message, isNot(contains('should-not-leak')));
    expect(c.transcriptForPath(path), isNull);
    expect(c.localTranscription.value, isNull);
  });

  test('openAi-compatible local transcript uses fieldProfile multipart, chunks, and retries 429', () async {
    final server = await FakeAsrServer.start();
    addTearDown(server.close);
    server.transcriptionStatusFor = (upload) =>
        upload.index == 0 ? 429 : 200;
    server.transcriptionRetryAfter = '0';
    server.transcriptionText = (upload) => '块${upload.index}';

    const fileId = 3003;
    final path = _writeWav16k(fileId, 7);
    final asr = await _serviceFor(
      profile: _profile(
        id: 'p_openai_local',
        provider: AsrProviderIds.openAi,
        baseUrl: server.baseUrl,
        model: 'FunAudioLLM/SenseVoiceSmall',
        options: const <String, Object?>{'fieldProfile': 'minimal'},
      ),
      secret: const AsrSecretBundle(apiKey: 'sk-local-profile'),
      retryPolicy: const AsrRetryPolicy(
        baseDelay: Duration(milliseconds: 5),
        maxDelay: Duration(milliseconds: 5),
      ),
    );
    final c = _controller(asr);
    await c.loadAsrSettings();

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, '块1块2');
    expect(server.openAiBatches, hasLength(3));
    for (final upload in server.openAiBatches) {
      expect(upload.fields.keys.toSet(), <String>{'model'});
      expect(upload.fields['model'], 'FunAudioLLM/SenseVoiceSmall');
      expect(upload.authorization, 'Bearer sk-local-profile');
    }
    expect(server.openAiBatches[0].wavBytes.length, 44 + 6 * 32000);
    expect(server.openAiBatches[1].wavBytes.length, 44 + 6 * 32000);
    expect(server.openAiBatches[2].wavBytes.length, 44 + 1 * 32000);
  });

  test('local profile transcription cancel maps to cancelled, not failed', () async {
    final server = await FakeAsrServer.start();
    addTearDown(server.close);
    server.transcriptionDelay = const Duration(milliseconds: 500);
    server.transcriptionText = (_) => '不应到达';

    const fileId = 3004;
    final path = _writeWav16k(fileId, 1);
    final asr = await _serviceFor(
      profile: _profile(
        id: 'p_openai_cancel',
        provider: AsrProviderIds.openAi,
        baseUrl: server.baseUrl,
        model: 'gpt-transcribe',
      ),
      secret: const AsrSecretBundle(apiKey: 'sk-cancel-profile'),
    );
    final c = _controller(asr);
    await c.loadAsrSettings();

    final future = c.transcribeLocalExport(path);
    await waitUntil(
      () => c.localTranscription.value != null,
      reason: 'local transcription started',
    );
    await waitUntil(
      () => server.openAiTranscriptionRequests >= 1,
      reason: 'upload in flight',
    );
    c.cancelLocalTranscription();
    final outcome = await future.timeout(const Duration(seconds: 3));
    expect(outcome.status, LocalTranscriptionStatus.cancelled);
    expect(c.localTranscription.value, isNull);
  });

  test('xfyunLfasr fileMode=auto routes <=55 s files to signed IAT only', () async {
    final ws = await FakeCloudWsServer.start((connection) {
      connection.incoming.listen((data) async {
        if (data is! String) return;
        final map = jsonDecode(data) as Map<String, dynamic>;
        final dataMap = map['data'];
        if (dataMap is Map && dataMap['status'] == 2) {
          await connection.sendText(<String, Object?>{
            'code': 0,
            'sid': 's-short',
            'data': <String, Object?>{
              'status': 2,
              'result': <String, Object?>{
                'sn': 1,
                'ls': true,
                'ws': <Object?>[
                  <String, Object?>{
                    'cw': <Object?>[
                      <String, Object?>{'w': '短文件听写'},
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
      uploadJson: '{"code":"000000","data":"should-not-be-used"}',
      resultJsonSequence: const <String>[],
    );
    addTearDown(http.close);

    const fileId = 3010;
    final path = _writeWav16k(fileId, 5);
    final asr = await _serviceFor(
      profile: _profile(
        id: 'p_lfasr_short',
        provider: AsrProviderIds.xfyunLfasr,
        baseUrl: 'http://127.0.0.1:${http.port}',
        timeoutMs: 5000,
        options: <String, Object?>{
          'fileMode': 'auto',
          'iatBaseUrl': '${ws.wsBase}/v2/iat',
        },
      ),
      secret: const AsrSecretBundle(
        appId: 'app-files',
        apiKey: 'key-files',
        apiSecret: 'secret-files',
      ),
    );
    final c = _controller(asr);
    await c.loadAsrSettings();

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, '短文件听写');
    expect(outcome.message, _zh.asrLocalDone);
    expect(outcome.noticeKey, isNull);
    expect(http.requests, isEmpty);
    expect(ws.connections, hasLength(1));
    final connection = ws.connections.single;
    expect(connection.uri.path, '/v2/iat');
    expect(connection.uri.queryParameters['host'], '127.0.0.1:${ws.port}');
    expect(connection.uri.queryParameters['authorization'], isNotEmpty);
    expect(
      utf8.decode(
        base64.decode(connection.uri.queryParameters['authorization']!),
      ),
      contains('api_key="key-files"'),
    );
  });

  test('xfyunLfasr fileMode=auto routes >55 s files to LFASR upload/poll', () async {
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
                      <String, Object?>{'w': '不应走听写'},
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
      uploadJson: '{"code":"000000","data":"order-long"}',
      resultJsonSequence: <String>[
        jsonEncode(<String, Object?>{
          'code': '000000',
          'data': <String, Object?>{
            'orderInfo': <String, Object?>{'status': 4},
            'orderResult': <String, Object?>{
              'st': <String, Object?>{
                'rt': <Object?>[
                  <String, Object?>{
                    'ws': <Object?>[
                      <String, Object?>{
                        'cw': <Object?>[
                          <String, Object?>{'w': '长文件批量'},
                        ],
                      },
                    ],
                  },
                ],
              },
            },
          },
        }),
      ],
    );
    addTearDown(http.close);

    const fileId = 3011;
    final path = _writeWav16k(fileId, 60);
    final asr = await _serviceFor(
      profile: _profile(
        id: 'p_lfasr_long',
        provider: AsrProviderIds.xfyunLfasr,
        baseUrl: 'http://127.0.0.1:${http.port}',
        timeoutMs: 5000,
        options: <String, Object?>{
          'fileMode': 'auto',
          'iatBaseUrl': '${ws.wsBase}/v2/iat',
        },
      ),
      secret: const AsrSecretBundle(
        appId: 'app-files',
        apiKey: 'key-files',
        apiSecret: 'secret-files',
      ),
    );
    final c = _controller(asr);
    await c.loadAsrSettings();

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, '长文件批量');
    expect(outcome.message, _zh.asrLocalDone);
    expect(outcome.noticeKey, isNull);
    expect(ws.connections, isEmpty);
    expect(http.requests.map((request) => request.uri.path).toList(), [
      '/v2/api/upload',
      '/v2/api/getResult',
    ]);
    final upload = http.requests.first;
    expect(upload.method, 'POST');
    expect(upload.contentType, 'application/octet-stream');
    expect(upload.uri.queryParameters['duration'], '60000');
    expect(upload.uri.queryParameters['audioMode'], 'fileStream');
    expect(upload.bodyBytes.length, 44 + 16000 * 2 * 60);
    expect(http.requests[1].uri.queryParameters['orderId'], 'order-long');
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], '长文件批量');
    expect(stored.byFileId[fileId], '长文件批量');
  });

  test('xfyunLfasr slow upload timeout maps to failure instead of hanging', () async {
    final gate = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    final http = await _FakeLfasrHttp.start(
      uploadJson: '{"code":"000000","data":"order-slow"}',
      resultJsonSequence: const <String>[],
      responseGate: gate,
    );
    addTearDown(http.close);

    const fileId = 3012;
    final path = _writeWav16k(fileId, 60);
    final asr = await _serviceFor(
      profile: _profile(
        id: 'p_lfasr_slow',
        provider: AsrProviderIds.xfyunLfasr,
        baseUrl: 'http://127.0.0.1:${http.port}',
        timeoutMs: 1000,
        options: const <String, Object?>{'fileMode': 'lfasr'},
      ),
      secret: const AsrSecretBundle(
        appId: 'app-slow',
        apiSecret: 'secret-slow',
      ),
      retryPolicy: const AsrRetryPolicy(maxAttempts: 1),
    );
    final c = _controller(asr);
    await c.loadAsrSettings();

    final stopwatch = Stopwatch()..start();
    final outcome = await c.transcribeLocalExport(path).timeout(
      const Duration(seconds: 4),
    );

    expect(outcome.status, LocalTranscriptionStatus.failed);
    expect(outcome.message, isNotEmpty);
    expect(outcome.text, isEmpty);
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 3)));
    expect(http.requests, hasLength(1));
    expect(http.requests.single.uri.path, '/v2/api/upload');
  });

  test('xfyunLfasr slow upload cancellation returns cancelled promptly', () async {
    final gate = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    final http = await _FakeLfasrHttp.start(
      uploadJson: '{"code":"000000","data":"order-cancel"}',
      resultJsonSequence: const <String>[],
      responseGate: gate,
    );
    addTearDown(http.close);

    const fileId = 3013;
    final path = _writeWav16k(fileId, 60);
    final asr = await _serviceFor(
      profile: _profile(
        id: 'p_lfasr_cancel',
        provider: AsrProviderIds.xfyunLfasr,
        baseUrl: 'http://127.0.0.1:${http.port}',
        timeoutMs: 5000,
        options: const <String, Object?>{'fileMode': 'lfasr'},
      ),
      secret: const AsrSecretBundle(
        appId: 'app-cancel',
        apiSecret: 'secret-cancel',
      ),
    );
    final c = _controller(asr);
    await c.loadAsrSettings();

    final future = c.transcribeLocalExport(path);
    await waitUntil(
      () => http.requests.any((request) => request.uri.path == '/v2/api/upload'),
      reason: 'LFASR upload reached gated server',
    );
    final stopwatch = Stopwatch()..start();
    c.cancelLocalTranscription();
    final outcome = await future.timeout(const Duration(seconds: 2));

    expect(outcome.status, LocalTranscriptionStatus.cancelled);
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
    expect(http.requests, hasLength(1));
    gate.complete();
  });

  test('xfyunLfasr auto 10105/11200 falls back to segmented IAT and surfaces notice', () async {
    for (final code in <String>['10105', '11200']) {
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
                        <String, Object?>{'w': '回退${connection.index}'},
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
        uploadJson: '{"code":"$code","message":"not enabled"}',
        resultJsonSequence: const <String>[],
      );
      addTearDown(http.close);

      final suffix = code == '10105' ? '10105' : '11200';
      final fileId = code == '10105' ? 3021 : 3022;
      final path = _writeWav16k(fileId, 60);
      final profile = _profile(
        id: 'p_fallback_$suffix',
        provider: AsrProviderIds.xfyunLfasr,
        baseUrl: 'http://127.0.0.1:${http.port}',
        timeoutMs: 10000,
        options: <String, Object?>{
          'fileMode': 'auto',
          'iatBaseUrl': '${ws.wsBase}/v2/iat',
        },
      );
      expect(profile.id, matches(RegExp(r'^p_[a-z0-9_]{1,32}$')));
      final asr = await _serviceFor(
        profile: profile,
        secret: const AsrSecretBundle(
          appId: 'app-fallback',
          apiKey: 'key-fallback',
          apiSecret: 'secret-fallback',
        ),
      );
      final c = _controller(asr);
      await c.loadAsrSettings();

      final outcome = await c.transcribeLocalExport(path);

      expect(outcome.status, LocalTranscriptionStatus.done, reason: code);
      expect(outcome.text, '回退0回退1', reason: code);
      expect(outcome.noticeKey, 'settingsAsrFallbackIatNotice', reason: code);
      expect(outcome.notice, _zh.settingsAsrFallbackIatNotice, reason: code);
      expect(
        outcome.message,
        '${_zh.asrLocalDone}\n${_zh.settingsAsrFallbackIatNotice}',
        reason: code,
      );
      expect(
        http.requests.map((request) => request.uri.path).toList(),
        <String>['/v2/api/upload'],
        reason: code,
      );
      expect(ws.connections.length, 2, reason: '$code: 60 s -> 55 s + 5 s');
      final stored = await TranscriptStore.load();
      expect(stored.byPath[path], '回退0回退1', reason: code);
      expect(stored.byFileId[fileId], '回退0回退1', reason: code);
      expect(c.transcriptForPath(path), '回退0回退1', reason: code);
    }
  });

  test('delete active profile disables asrEnabled and stops the service', () async {
    final profile = _profile(
      id: 'p_ctrl_del',
      provider: AsrProviderIds.doubaoStream,
      options: const <String, Object?>{
        'resourceId': 'volc.seedasr.sauc.duration',
        'authMode': 'appKey',
      },
    );
    final asr = await _serviceFor(
      profile: profile,
      secret: const AsrSecretBundle(appId: 'app-del', accessToken: 'token-del'),
    );
    final c = _controller(asr);
    await c.loadAsrSettings();
    await c.loadAsrProfiles();
    await c.setAsrEnabled(true);
    expect(c.asrEnabled, isTrue);
    await waitUntil(
      () => asr.health.value == AsrServiceHealth.ready,
      reason: 'service ready after enabling',
    );

    final deleted = await c.deleteAsrProfile(profile.id);
    expect(deleted.ok, isTrue);
    expect(c.activeAsrProfileId, isNull);
    expect(c.asrEnabled, isFalse);
    await waitUntil(
      () => asr.health.value != AsrServiceHealth.ready,
      reason: 'service stopped after deleting the active profile',
    );
  });

  test('paraformer without baseUrl is unconfigured in the controller', () async {
    final profile = _profile(
      id: 'p_ctrl_para',
      provider: AsrProviderIds.dashscopeParaformer,
      model: 'paraformer-realtime-v2',
    );
    final asr = await _serviceFor(
      profile: profile,
      secret: const AsrSecretBundle(apiKey: 'key-para-ctrl'),
    );
    final c = _controller(asr);
    await c.loadAsrSettings();
    await c.loadAsrProfiles();
    expect(c.asrConfigured, isFalse);
    final saved = await c.saveAsrProfile(
      profile: AsrProfile(
        id: 'p_ctrl_para2',
        label: 'Paraformer 2',
        provider: AsrProviderIds.dashscopeParaformer,
        model: 'paraformer-realtime-v2',
      ),
      secretFields: const AsrSecretBundle(apiKey: 'key-para-ctrl2'),
    );
    expect(saved.ok, isFalse);
    expect(saved.failure, AsrProfileSaveFailure.invalidProfile);
    expect(saved.message, _zh.settingsAsrProfileBaseUrlRequired);
  });

  test('streaming-only cloud profiles fail closed for local file transcription', () async {
    final ws = await FakeCloudWsServer.start((connection) {
      connection.incoming.listen((_) {});
    });
    addTearDown(ws.close);
    final providers = <({String provider, String baseUrl, String model})>[
      (
        provider: AsrProviderIds.xfyunRtasr,
        baseUrl: '${ws.wsBase}/v1/ws',
        model: '',
      ),
      (
        provider: AsrProviderIds.dashscopeParaformer,
        baseUrl: '${ws.wsBase}/api-ws/v1/inference',
        model: 'paraformer-realtime-v2',
      ),
      (
        provider: AsrProviderIds.deepgramNova,
        baseUrl: '${ws.wsBase}/v1/listen',
        model: 'nova-3',
      ),
      (
        provider: AsrProviderIds.togetherRealtime,
        baseUrl: '${ws.wsBase}/v1/realtime',
        model: 'realtime-test-model',
      ),
    ];
    var fileId = 3040;
    for (final entry in providers) {
      fileId++;
      final path = _writeWav16k(fileId, 1);
      final suffix = fileId;
      final asr = await _serviceFor(
        profile: _profile(
          id: 'p_nofile_$suffix',
          provider: entry.provider,
          baseUrl: entry.baseUrl,
          model: entry.model,
          timeoutMs: 2000,
        ),
        secret: const AsrSecretBundle(
          appId: 'app-nofile',
          apiKey: 'key-nofile',
          apiSecret: 'secret-nofile',
        ),
      );
      final c = _controller(asr);
      await c.loadAsrSettings();

      final outcome = await c.transcribeLocalExport(path);

      expect(
        outcome.status,
        LocalTranscriptionStatus.failed,
        reason: entry.provider,
      );
      expect(outcome.text, isEmpty, reason: entry.provider);
      expect(
        outcome.message,
        contains(_zh.settingsAsrErrorFileNotSupported),
        reason: entry.provider,
      );
    }
    expect(ws.connections, isEmpty);
  });

  test('xfyunIat local file splits >55 s into multiple signed sessions', () async {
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
                      <String, Object?>{'w': '听写${connection.index}'},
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

    const fileId = 3031;
    final path = _writeWav16k(fileId, 56);
    final asr = await _serviceFor(
      profile: _profile(
        id: 'p_iat_long',
        provider: AsrProviderIds.xfyunIat,
        baseUrl: '${ws.wsBase}/v2/iat',
        timeoutMs: 15000,
      ),
      secret: const AsrSecretBundle(
        appId: 'app-iat',
        apiKey: 'key-iat',
        apiSecret: 'secret-iat',
      ),
    );
    final c = _controller(asr);
    await c.loadAsrSettings();

    final outcome = await c.transcribeLocalExport(path);

    expect(outcome.status, LocalTranscriptionStatus.done);
    expect(outcome.text, '听写0听写1');
    expect(outcome.message, _zh.asrLocalDone);
    expect(ws.connections.length, 2, reason: '56 s -> 55 s + 1 s');
    for (final connection in ws.connections) {
      expect(connection.uri.path, '/v2/iat');
      expect(connection.uri.queryParameters['authorization'], isNotEmpty);
    }
    final stored = await TranscriptStore.load();
    expect(stored.byPath[path], '听写0听写1');
    expect(stored.byFileId[fileId], '听写0听写1');
  });
}

class _NoopBle extends BleService {
  @override
  Stream<DecodedPacket> get packets => const Stream.empty();

  @override
  Stream<bool> get connectionState => const Stream.empty();

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => false;

  @override
  Future<void> writeCommand(List<int> frame) async {}
}
