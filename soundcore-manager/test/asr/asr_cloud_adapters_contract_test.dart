import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_provider_registry.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_service/adapters/cloud_adapter_support.dart';
import 'package:anker_recorder/platform/asr_service/adapters/dashscope_paraformer_adapter.dart';
import 'package:anker_recorder/platform/asr_service/adapters/dashscope_qwen_adapter.dart';
import 'package:anker_recorder/platform/asr_service/adapters/deepgram_nova_adapter.dart';
import 'package:anker_recorder/platform/asr_service/adapters/elevenlabs_scribe_adapter.dart';
import 'package:anker_recorder/platform/asr_service/adapters/together_realtime_adapter.dart';
import 'package:anker_recorder/platform/asr_service/adapters/xfyun_rtasr_adapter.dart';
import 'package:anker_recorder/platform/transcription_provider_catalog.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/asr_cloud_fakes.dart';

AsrProfile _profile({
  required String id,
  required String provider,
  String baseUrl = '',
  String model = '',
  String language = '',
  Map<String, Object?> options = const <String, Object?>{},
}) => AsrProfile(
  id: id,
  label: provider,
  provider: provider,
  baseUrl: baseUrl,
  model: model,
  language: language,
  options: options,
);

class _StreamSink {
  final List<String> partials = <String>[];
  final List<String> finals = <String>[];
  final List<AsrProviderError> errors = <AsrProviderError>[];
  final Completer<void> ready = Completer<void>();
  final Completer<void> finished = Completer<void>();
  final Completer<void> failed = Completer<void>();

  AsrStreamOutput get output => AsrStreamOutput(
    onReady: () {
      if (!ready.isCompleted) ready.complete();
    },
    onPartial: partials.add,
    onFinal: (text) {
      finals.add(text);
      if (!finished.isCompleted) finished.complete();
    },
    onError: (error) {
      errors.add(error);
      if (!failed.isCompleted) failed.complete();
    },
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('cloud adapter registry and presets', () {
    test('all six cloud adapters are registered with plan none', () {
      expect(AsrProviderRegistry.all, hasLength(11));
      expect(
        AsrProviderRegistry.byId(AsrProviderIds.xfyunRtasr),
        isA<AsrXfyunRtasrAdapter>(),
      );
      expect(
        AsrProviderRegistry.byId(AsrProviderIds.dashscopeParaformer),
        isA<AsrDashscopeParaformerAdapter>(),
      );
      expect(
        AsrProviderRegistry.byId(AsrProviderIds.dashscopeQwenAsr),
        isA<AsrDashscopeQwenAsrAdapter>(),
      );
      expect(
        AsrProviderRegistry.byId(AsrProviderIds.deepgramNova),
        isA<AsrDeepgramNovaAdapter>(),
      );
      expect(
        AsrProviderRegistry.byId(AsrProviderIds.elevenLabsScribe),
        isA<AsrElevenLabsScribeAdapter>(),
      );
      expect(
        AsrProviderRegistry.byId(AsrProviderIds.togetherRealtime),
        isA<AsrTogetherRealtimeAdapter>(),
      );
      for (final id in <String>[
        AsrProviderIds.xfyunRtasr,
        AsrProviderIds.dashscopeParaformer,
        AsrProviderIds.dashscopeQwenAsr,
        AsrProviderIds.deepgramNova,
        AsrProviderIds.elevenLabsScribe,
        AsrProviderIds.togetherRealtime,
      ]) {
        final adapter = AsrProviderRegistry.requireAdapter(id);
        expect(adapter.plan(_profile(id: 'p_testplan', provider: id)),
            AsrPreparationPlan.none);
      }
    });

    test('streaming-only cloud adapters fail closed for local files', () {
      for (final id in <String>[
        AsrProviderIds.xfyunRtasr,
        AsrProviderIds.dashscopeParaformer,
        AsrProviderIds.deepgramNova,
        AsrProviderIds.togetherRealtime,
      ]) {
        final capabilities = AsrProviderRegistry.requireAdapter(id).capabilities;
        expect(capabilities.supportsStream, isTrue, reason: id);
        expect(capabilities.fileViaStream, isFalse, reason: id);
      }
      expect(
        AsrProviderRegistry.requireAdapter(AsrProviderIds.dashscopeParaformer)
            .capabilities
            .requiresBaseUrl,
        isTrue,
      );
      expect(
        AsrProviderRegistry.requireAdapter(AsrProviderIds.xfyunRtasr)
            .capabilities
            .requiresBaseUrl,
        isFalse,
      );
    });

    test('catalog exposes 17 presets with privacy links and new cloud entries', () {
      expect(transcriptionProviderCatalog, hasLength(17));
      final byId = {
        for (final entry in transcriptionProviderCatalog) entry.id: entry,
      };
      for (final id in <String>[
        'xfyunRtasr',
        'dashscopeParaformer',
        'dashscopeQwenAsr',
        'deepgramNova',
        'elevenLabsScribe',
        'togetherRealtime',
      ]) {
        expect(byId[id], isNotNull, reason: id);
        expect(byId[id]!.privacyUrl, isNotEmpty, reason: id);
      }
      expect(byId['xfyunRtasr']!.providerId, AsrProviderIds.xfyunRtasr);
      expect(byId['xfyunRtasr']!.mode, AsrMode.stream);
      expect(byId['dashscopeParaformer']!.providerId,
          AsrProviderIds.dashscopeParaformer);
      expect(byId['dashscopeParaformer']!.baseUrl, isEmpty);
      expect(byId['dashscopeParaformer']!.model, 'paraformer-realtime-v2');
      expect(byId['dashscopeQwenAsr']!.mode, AsrMode.batch);
      expect(byId['dashscopeQwenAsr']!.model, 'qwen3-asr-flash');
      expect(byId['dashscopeQwenAsr']!.baseUrl,
          'https://dashscope.aliyuncs.com/compatible-mode/v1');
      expect(byId['deepgramNova']!.model, 'nova-3');
      expect(byId['deepgramNova']!.language, 'zh-CN');
      expect(byId['deepgramNova']!.mode, AsrMode.stream);
      expect(byId['elevenLabsScribe']!.baseUrl, 'https://api.elevenlabs.io');
      expect(byId['elevenLabsScribe']!.model, 'scribe_v3');
      expect(byId['elevenLabsScribe']!.mode, AsrMode.batch);
      expect(byId['togetherRealtime']!.mode, AsrMode.stream);
      expect(findAsrProviderPreset('xfyunRtasr'), isNotNull);
    });
  });

  group('xfyunRtasr', () {
    test('signature matches the documented HMAC-SHA1 vector', () {
      expect(
        xfyunRtasrSigna(
          appId: 'app-rtasr',
          apiKey: 'key-rtasr',
          timestampSeconds: 1700000000,
        ),
        '8TOwwOvWTuGOqaTqtroV1fmpoLo=',
      );
    });

    test('signs the URL, streams raw PCM, parses partial/final and ends', () async {
      final receivedBinary = BytesBuilder(copy: false);
      final endFrames = <Map<String, dynamic>>[];
      final ws = await FakeCloudWsServer.start((connection) {
        connection.incoming.listen((data) async {
          if (data is String) {
            final decoded = jsonDecode(data) as Map<String, dynamic>;
            endFrames.add(decoded);
            if (decoded['end'] == true) {
              final payload = jsonEncode(<String, Object?>{
                'cn': <String, Object?>{
                  'st': <String, Object?>{
                    'rt': <Object?>[
                      <String, Object?>{
                        'type': 0,
                        'ws': <Object?>[
                          <String, Object?>{
                            'cw': <Object?>[
                              <String, Object?>{'w': '终稿'},
                            ],
                          },
                        ],
                      },
                    ],
                  },
                },
              });
              await connection.sendText(<String, Object?>{
                'action': 'result',
                'code': '0',
                'data': payload,
              });
              await connection.close();
            }
            return;
          }
          final bytes = data is Uint8List
              ? data
              : Uint8List.fromList((data as List).cast<int>());
          receivedBinary.add(bytes);
          if (endFrames.isEmpty) {
            final payload = jsonEncode(<String, Object?>{
              'cn': <String, Object?>{
                'st': <String, Object?>{
                  'rt': <Object?>[
                    <String, Object?>{
                      'type': 1,
                      'ws': <Object?>[
                        <String, Object?>{
                          'cw': <Object?>[
                            <String, Object?>{'w': '草稿'},
                          ],
                        },
                      ],
                    },
                  ],
                },
              },
            });
            await connection.sendText(<String, Object?>{
              'action': 'result',
              'code': '0',
              'data': payload,
            });
          }
        });
      });
      addTearDown(ws.close);

      final sink = _StreamSink();
      final adapter = AsrXfyunRtasrAdapter(
        now: () => DateTime.fromMillisecondsSinceEpoch(1700000000000),
      );
      final profile = _profile(
        id: 'p_testrtasr',
        provider: AsrProviderIds.xfyunRtasr,
        baseUrl: '${ws.wsBase}/v1/ws',
      );
      const secret = AsrSecretBundle(appId: 'app-rtasr', apiKey: 'key-rtasr');
      final session = adapter.openStream(profile, secret, sink.output);
      addTearDown(session.close);
      await ws.waitForConnections(1);
      await sink.ready.future.timeout(const Duration(seconds: 3));
      final uri = ws.connections.single.uri;
      expect(uri.queryParameters['appid'], 'app-rtasr');
      expect(uri.queryParameters['ts'], '1700000000');
      expect(uri.queryParameters['signa'], '8TOwwOvWTuGOqaTqtroV1fmpoLo=');

      final pcm = Uint8List.fromList(<int>[1, 2, 3, 4, 5, 6, 7, 8]);
      session.sendPcm16(pcm);
      await waitForCondition(
        () => sink.partials.contains('草稿'),
        reason: 'RTASR partial result',
      );
      await waitForCondition(
        () => receivedBinary.length == pcm.length,
        reason: 'RTASR raw PCM bytes received',
      );
      expect(receivedBinary.takeBytes(), pcm);

      await session.close().timeout(const Duration(seconds: 3));
      expect(sink.finals, <String>['终稿']);
      expect(sink.errors, isEmpty);
      expect(endFrames.any((frame) => frame['end'] == true), isTrue);
    });

    test('error action maps iFlytek not-enabled code without leaking body', () async {
      final ws = await FakeCloudWsServer.start((connection) {
        unawaited(
          connection.sendText(<String, Object?>{
            'action': 'error',
            'code': '10105',
            'desc': 'not enabled sk-secret',
          }),
        );
        connection.incoming.listen((_) {});
      });
      addTearDown(ws.close);
      final sink = _StreamSink();
      final adapter = const AsrXfyunRtasrAdapter();
      final session = adapter.openStream(
        _profile(
          id: 'p_testrtasrerr',
          provider: AsrProviderIds.xfyunRtasr,
          baseUrl: '${ws.wsBase}/v1/ws',
        ),
        const AsrSecretBundle(appId: 'app-e', apiKey: 'key-e'),
        sink.output,
      );
      addTearDown(session.close);
      await sink.failed.future.timeout(const Duration(seconds: 3));
      expect(sink.errors.single.kind, AsrProviderErrorKind.notEnabled);
      expect(sink.errors.single.toString(), isNot(contains('sk-secret')));
      expect(sink.finals, isEmpty);
    });

    test('server closing mid-take surfaces a retryable network error', () async {
      final ws = await FakeCloudWsServer.start((connection) {
        var closed = false;
        connection.incoming.listen((data) async {
          if (closed || data is String) return;
          closed = true;
          await connection.close();
        });
      });
      addTearDown(ws.close);
      final sink = _StreamSink();
      const adapter = AsrXfyunRtasrAdapter();
      final session = adapter.openStream(
        _profile(
          id: 'p_testrtasrclose',
          provider: AsrProviderIds.xfyunRtasr,
          baseUrl: '${ws.wsBase}/v1/ws',
        ),
        const AsrSecretBundle(appId: 'app-c', apiKey: 'key-c'),
        sink.output,
      );
      addTearDown(session.close);
      await ws.waitForConnections(1);
      await sink.ready.future.timeout(const Duration(seconds: 3));
      session.sendPcm16(Uint8List.fromList(<int>[1, 2, 3, 4]));
      await sink.failed.future.timeout(const Duration(seconds: 3));
      expect(sink.errors.single.kind, AsrProviderErrorKind.network);
      expect(sink.errors.single.retryable, isTrue);
      expect(sink.finals, isEmpty);
    });
  });

  group('dashscopeParaformer', () {
    test('requires workspace baseUrl and model', () {
      const adapter = AsrDashscopeParaformerAdapter();
      expect(
        () => adapter.openStream(
          _profile(
            id: 'p_para_missing',
            provider: AsrProviderIds.dashscopeParaformer,
            model: 'paraformer-realtime-v2',
          ),
          const AsrSecretBundle(apiKey: 'key'),
          const AsrStreamOutput(),
        ),
        throwsA(
          isA<AsrProviderException>().having(
            (error) => error.error.userMessageKey,
            'userMessageKey',
            AsrErrorKeys.providerNotConfigured,
          ),
        ),
      );
      expect(
        () => adapter.openStream(
          _profile(
            id: 'p_para_nomodel',
            provider: AsrProviderIds.dashscopeParaformer,
            baseUrl: 'ws://127.0.0.1:1/api-ws/v1/inference',
          ),
          const AsrSecretBundle(apiKey: 'key'),
          const AsrStreamOutput(),
        ),
        throwsA(isA<AsrProviderException>()),
      );
    });

    test('runs task, sends 100 ms PCM frames, finishes with action and final', () async {
      final clientMessages = <Map<String, dynamic>>[];
      final audio = BytesBuilder(copy: false);
      final ws = await FakeCloudWsServer.start((connection) {
        connection.incoming.listen((data) async {
          if (data is String) {
            final map = jsonDecode(data) as Map<String, dynamic>;
            clientMessages.add(map);
            final header = map['header'] as Map?;
            if (header?['action'] == 'run-task') {
              await connection.sendText(<String, Object?>{
                'header': <String, Object?>{
                  'event': 'task-started',
                  'task_id': header?['task_id'],
                },
                'payload': <String, Object?>{},
              });
            } else if (header?['action'] == 'finish-task') {
              await connection.sendText(<String, Object?>{
                'header': <String, Object?>{
                  'event': 'result-generated',
                  'task_id': header?['task_id'],
                },
                'payload': <String, Object?>{
                  'output': <String, Object?>{
                    'sentence': <String, Object?>{
                      'sentence_id': 2,
                      'text': '世界',
                    },
                  },
                },
              });
              await connection.sendText(<String, Object?>{
                'header': <String, Object?>{
                  'event': 'task-finished',
                  'task_id': header?['task_id'],
                },
                'payload': <String, Object?>{},
              });
            }
            return;
          }
          final bytes = data is Uint8List
              ? data
              : Uint8List.fromList((data as List).cast<int>());
          audio.add(bytes);
          if (audio.length == 3200) {
            await connection.sendText(<String, Object?>{
              'header': <String, Object?>{'event': 'result-generated'},
              'payload': <String, Object?>{
                'output': <String, Object?>{
                  'sentence': <String, Object?>{
                    'sentence_id': 1,
                    'text': '你好',
                  },
                },
              },
            });
          }
        });
      });
      addTearDown(ws.close);
      final sink = _StreamSink();
      const adapter = AsrDashscopeParaformerAdapter();
      final session = adapter.openStream(
        _profile(
          id: 'p_testpara',
          provider: AsrProviderIds.dashscopeParaformer,
          baseUrl: '${ws.wsBase}/api-ws/v1/inference',
          model: 'paraformer-realtime-v2',
          language: 'zh-CN',
        ),
        const AsrSecretBundle(apiKey: 'key-para'),
        sink.output,
      );
      addTearDown(session.close);
      await sink.ready.future.timeout(const Duration(seconds: 3));
      final pcm = Uint8List(6400);
      session.sendPcm16(pcm);
      await waitForCondition(
        () => sink.partials.contains('你好'),
        reason: 'first sentence partial',
      );
      await waitForCondition(
        () => audio.length == 6400,
        reason: 'two 100 ms frames sent',
      );
      await session.close().timeout(const Duration(seconds: 3));
      expect(sink.finals, <String>['你好世界']);
      expect(sink.errors, isEmpty);
      expect(audio.takeBytes(), pcm);

      expect(clientMessages, hasLength(2));
      final runTask = clientMessages.first;
      final runHeader = runTask['header'] as Map;
      final runPayload = runTask['payload'] as Map;
      expect(runHeader['action'], 'run-task');
      expect(runHeader['streaming'], 'duplex');
      expect(runHeader.containsKey('event'), isFalse);
      expect(runHeader['task_id'], isNotEmpty);
      expect(runPayload['model'], 'paraformer-realtime-v2');
      expect(runPayload['task_group'], 'audio');
      expect(runPayload['task'], 'asr');
      final params = runPayload['parameters'] as Map;
      expect(params['format'], 'pcm');
      expect(params['sample_rate'], 16000);
      expect(params['language_hints'], <String>['zh-CN']);
      final finishHeader =
          clientMessages.last['header'] as Map<String, dynamic>;
      expect(finishHeader['action'], 'finish-task');
      expect(finishHeader['task_id'], runHeader['task_id']);
    });

    test('task-failed maps throttling to quota and never leaks body', () {
      final error = mapDashscopeError(
        code: 'Throttling.RateQuota',
        message: 'secret echo',
      );
      expect(error.kind, AsrProviderErrorKind.quota);
      expect(error.retryable, isTrue);
      expect(error.providerCode, 'Throttling.RateQuota');
      expect(error.toString(), isNot(contains('secret echo')));

      final rateLimited = mapDashscopeError(
        status: 429,
        code: 'rate_limit_exceeded',
        message: 'slow down secret echo',
      );
      expect(rateLimited.kind, AsrProviderErrorKind.quota);
      expect(rateLimited.retryable, isTrue);
      expect(rateLimited.toString(), isNot(contains('secret echo')));

      final bad = mapDashscopeError(
        status: 400,
        code: 'InvalidParameter',
        message: 'bad secret echo',
      );
      expect(bad.kind, AsrProviderErrorKind.invalidRequest);
      expect(bad.retryable, isFalse);
    });

    test('server closing mid-take surfaces a retryable network error', () async {
      final ws = await FakeCloudWsServer.start((connection) {
        connection.incoming.listen((data) async {
          if (data is String) {
            final map = jsonDecode(data) as Map<String, dynamic>;
            final header = map['header'] as Map?;
            if (header?['action'] == 'run-task') {
              await connection.sendText(<String, Object?>{
                'header': <String, Object?>{
                  'event': 'task-started',
                  'task_id': header?['task_id'],
                },
                'payload': <String, Object?>{},
              });
            }
            return;
          }
          await connection.close();
        });
      });
      addTearDown(ws.close);
      final sink = _StreamSink();
      const adapter = AsrDashscopeParaformerAdapter();
      final session = adapter.openStream(
        _profile(
          id: 'p_testparaclose',
          provider: AsrProviderIds.dashscopeParaformer,
          baseUrl: '${ws.wsBase}/api-ws/v1/inference',
          model: 'paraformer-realtime-v2',
        ),
        const AsrSecretBundle(apiKey: 'key-para-close'),
        sink.output,
      );
      addTearDown(session.close);
      await ws.waitForConnections(1);
      await sink.ready.future.timeout(const Duration(seconds: 3));
      session.sendPcm16(Uint8List(3200));
      await sink.failed.future.timeout(const Duration(seconds: 3));
      expect(sink.errors.single.kind, AsrProviderErrorKind.network);
      expect(sink.errors.single.retryable, isTrue);
      expect(sink.finals, isEmpty);
    });
  });

  group('dashscopeQwenAsr', () {
    test('builds chat completions request with base64 audio and parses text', () async {
      const adapter = AsrDashscopeQwenAsrAdapter();
      final wav = Uint8List.fromList(<int>[0, 1, 2, 3, 4]);
      final request = adapter.buildBatch(
        _profile(
          id: 'p_testqwen',
          provider: AsrProviderIds.dashscopeQwenAsr,
          baseUrl: AsrDashscopeQwenAsrAdapter.defaultBaseUrl,
          model: 'qwen3-asr-flash',
          language: 'zh',
        ),
        const AsrSecretBundle(apiKey: 'key-qwen'),
        wav16k: wav,
      );
      expect(request.method, 'POST');
      expect(request.uri.toString(),
          '${AsrDashscopeQwenAsrAdapter.defaultBaseUrl}/chat/completions');
      expect(request.headers['Authorization'], 'Bearer key-qwen');
      expect(request.contentType, 'application/json');
      final body = jsonDecode(utf8.decode(request.bodyBytes)) as Map;
      expect(body['model'], 'qwen3-asr-flash');
      expect(body['stream'], false);
      expect(body['asr_options'], <String, Object?>{'language': 'zh'});
      final messages = body['messages'] as List;
      final userContent = (messages[1] as Map)['content'] as List;
      final inputAudio = (userContent.single as Map)['input_audio'] as Map;
      expect(
        inputAudio['data'],
        'data:audio/wav;base64,${base64Encode(wav)}',
      );

      expect(
        adapter.parseBatchResponse(
          200,
          const <String, String>{},
          jsonEncode(<String, Object?>{
            'choices': <Object?>[
              <String, Object?>{
                'message': <String, Object?>{'content': ' 你好世界 '},
              },
            ],
          }),
        ),
        '你好世界',
      );
      expect(
        adapter.parseBatchResponse(
          200,
          const <String, String>{},
          jsonEncode(<String, Object?>{
            'choices': <Object?>[
              <String, Object?>{
                'message': <String, Object?>{
                  'content': <Object?>[
                    <String, Object?>{'text': '分'},
                    <String, Object?>{'text': '段'},
                  ],
                },
              },
            ],
          }),
        ),
        '分段',
      );
      expect(
        () => adapter.parseBatchResponse(
          401,
          const <String, String>{},
          '{"error":{"code":"InvalidApiKey","message":"echo sk-qwen-leak"}}',
        ),
        throwsA(
          isA<AsrProviderException>().having(
            (e) => e.error.userMessageKey,
            'userMessageKey',
            AsrErrorKeys.auth,
          ),
        ),
      );
      expect(
        () => adapter.buildBatch(
          _profile(
            id: 'p_testqwen_nomodel',
            provider: AsrProviderIds.dashscopeQwenAsr,
          ),
          const AsrSecretBundle(apiKey: 'key'),
          wav16k: wav,
        ),
        throwsA(isA<AsrProviderException>()),
      );
    });
  });

  group('deepgramNova', () {
    test('streams raw PCM with Token auth, KeepAlive and CloseStream final', () async {
      final received = BytesBuilder(copy: false);
      final textMessages = <Map<String, dynamic>>[];
      final ws = await FakeCloudWsServer.start((connection) {
        connection.incoming.listen((data) async {
          if (data is String) {
            final map = jsonDecode(data) as Map<String, dynamic>;
            textMessages.add(map);
            if (map['type'] == 'CloseStream') {
              await connection.sendText(<String, Object?>{
                'type': 'Results',
                'is_final': true,
                'channel': <String, Object?>{
                  'alternatives': <Object?>[
                    <String, Object?>{'transcript': '第二段'},
                  ],
                },
              });
              await connection.close();
            }
            return;
          }
          final bytes = data is Uint8List
              ? data
              : Uint8List.fromList((data as List).cast<int>());
          received.add(bytes);
          if (received.length == 3200) {
            await connection.sendText(<String, Object?>{
              'type': 'Results',
              'is_final': false,
              'channel': <String, Object?>{
                'alternatives': <Object?>[
                  <String, Object?>{'transcript': '中间'},
                ],
              },
            });
          }
          if (received.length == 6400) {
            await connection.sendText(<String, Object?>{
              'type': 'Results',
              'is_final': true,
              'channel': <String, Object?>{
                'alternatives': <Object?>[
                  <String, Object?>{'transcript': '第一段'},
                ],
              },
            });
          }
        });
      });
      addTearDown(ws.close);
      final sink = _StreamSink();
      final adapter = const AsrDeepgramNovaAdapter(
        keepAliveInterval: Duration(milliseconds: 25),
      );
      final session = adapter.openStream(
        _profile(
          id: 'p_testdg',
          provider: AsrProviderIds.deepgramNova,
          baseUrl: '${ws.wsBase}/v1/listen',
          model: 'nova-3',
          language: 'zh-CN',
        ),
        const AsrSecretBundle(apiKey: 'key-dg'),
        sink.output,
      );
      addTearDown(session.close);
      await ws.waitForConnections(1);
      await sink.ready.future.timeout(const Duration(seconds: 3));
      final connection = ws.connections.single;
      expect(connection.headers['authorization'], <String>['Token key-dg']);
      final query = connection.uri.queryParameters;
      expect(query['model'], 'nova-3');
      expect(query['language'], 'zh-CN');
      expect(query['encoding'], 'linear16');
      expect(query['sample_rate'], '16000');
      expect(query['interim_results'], 'true');

      final pcm = Uint8List.fromList(List<int>.filled(6400, 7));
      session.sendPcm16(pcm);
      await waitForCondition(
        () => sink.partials.contains('中间'),
        reason: 'Deepgram interim partial',
      );
      await waitForCondition(
        () => sink.partials.contains('第一段'),
        reason: 'Deepgram final partial',
      );
      await waitForCondition(
        () => textMessages.any((map) => map['type'] == 'KeepAlive'),
        reason: 'Deepgram KeepAlive',
      );
      await waitForCondition(
        () => received.length == 6400,
        reason: 'Deepgram frames received',
      );
      expect(received.takeBytes(), pcm);
      await session.close().timeout(const Duration(seconds: 3));
      expect(sink.finals, <String>['第一段 第二段']);
      expect(sink.errors, isEmpty);
      expect(
        textMessages.where((map) => map['type'] == 'CloseStream'),
        hasLength(1),
      );
    });

    test('server closing mid-take surfaces a retryable network error', () async {
      final ws = await FakeCloudWsServer.start((connection) {
        var closed = false;
        connection.incoming.listen((data) async {
          if (closed || data is String) return;
          closed = true;
          await connection.close();
        });
      });
      addTearDown(ws.close);
      final sink = _StreamSink();
      const adapter = AsrDeepgramNovaAdapter();
      final session = adapter.openStream(
        _profile(
          id: 'p_testdgclose',
          provider: AsrProviderIds.deepgramNova,
          baseUrl: '${ws.wsBase}/v1/listen',
          model: 'nova-3',
          language: 'zh-CN',
        ),
        const AsrSecretBundle(apiKey: 'key-dg-close'),
        sink.output,
      );
      addTearDown(session.close);
      await ws.waitForConnections(1);
      await sink.ready.future.timeout(const Duration(seconds: 3));
      session.sendPcm16(Uint8List(3200));
      await sink.failed.future.timeout(const Duration(seconds: 3));
      expect(sink.errors.single.kind, AsrProviderErrorKind.network);
      expect(sink.errors.single.retryable, isTrue);
      expect(sink.finals, isEmpty);
    });

    test('CloseStream keeps collecting trailing finals until server close or tail window', () async {
      final ws = await FakeCloudWsServer.start((connection) {
        connection.incoming.listen((data) async {
          if (data is! String) return;
          final map = jsonDecode(data) as Map<String, dynamic>;
          if (map['type'] != 'CloseStream') return;
          await connection.sendText(<String, Object?>{
            'type': 'Results',
            'is_final': true,
            'channel': <String, Object?>{
              'alternatives': <Object?>[
                <String, Object?>{'transcript': '第一部分'},
              ],
            },
          });
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await connection.sendText(<String, Object?>{
            'type': 'Results',
            'is_final': true,
            'channel': <String, Object?>{
              'alternatives': <Object?>[
                <String, Object?>{'transcript': '第二部分'},
              ],
            },
          });
        });
      });
      addTearDown(ws.close);
      final sink = _StreamSink();
      const adapter = AsrDeepgramNovaAdapter(
        closeTailWindow: Duration(milliseconds: 80),
      );
      final session = adapter.openStream(
        _profile(
          id: 'p_testdgtail',
          provider: AsrProviderIds.deepgramNova,
          baseUrl: '${ws.wsBase}/v1/listen',
          model: 'nova-3',
        ),
        const AsrSecretBundle(apiKey: 'key-dg-tail'),
        sink.output,
      );
      addTearDown(session.close);
      await ws.waitForConnections(1);
      await sink.ready.future.timeout(const Duration(seconds: 3));
      session.sendPcm16(Uint8List(3200));
      final watch = Stopwatch()..start();
      await session.close().timeout(const Duration(seconds: 3));
      watch.stop();
      expect(sink.finals, <String>['第一部分 第二部分']);
      expect(sink.errors, isEmpty);
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    });
  });

  group('elevenLabsScribe', () {
    test('multipart uses xi-api-key and required model_id, no Authorization', () {
      const adapter = AsrElevenLabsScribeAdapter();
      final wav = Uint8List.fromList(<int>[10, 20, 30, 40]);
      final request = adapter.buildBatch(
        _profile(
          id: 'p_testel',
          provider: AsrProviderIds.elevenLabsScribe,
          baseUrl: 'https://api.elevenlabs.io',
          model: 'scribe_v3',
          language: 'zh',
        ),
        const AsrSecretBundle(apiKey: 'xi-secret'),
        wav16k: wav,
      );
      expect(request.method, 'POST');
      expect(request.uri.path, '/v1/speech-to-text');
      expect(request.headers['xi-api-key'], 'xi-secret');
      expect(request.headers.containsKey('Authorization'), isFalse);
      expect(request.contentType, startsWith('multipart/form-data; boundary='));
      final body = latin1.decode(request.bodyBytes);
      expect(body, contains('name="file"; filename="chunk.wav"'));
      expect(body, contains('Content-Type: audio/wav'));
      expect(body, contains('name="model_id"\r\n\r\nscribe_v3\r\n'));
      expect(body, contains('name="language_code"\r\n\r\nzh\r\n'));
      expect(
        adapter.parseBatchResponse(
          200,
          const <String, String>{},
          '{"text":" 文件转写 "}',
        ),
        '文件转写',
      );
      expect(
        () => adapter.parseBatchResponse(
          401,
          const <String, String>{},
          '{"error":"echo xi-leak-secret"}',
        ),
        throwsA(
          isA<AsrProviderException>().having(
            (error) => error.error.kind,
            'kind',
            AsrProviderErrorKind.auth,
          ),
        ),
      );
      expect(
        () => adapter.buildBatch(
          _profile(
            id: 'p_testel_nomodel',
            provider: AsrProviderIds.elevenLabsScribe,
          ),
          const AsrSecretBundle(apiKey: 'xi-secret'),
          wav16k: wav,
        ),
        throwsA(isA<AsrProviderException>()),
      );
    });
  });

  group('togetherRealtime', () {
    test('uses OpenAI Realtime events, base64 append, and close commit final', () async {
      final clientMessages = <Map<String, dynamic>>[];
      final appended = BytesBuilder(copy: false);
      final ws = await FakeCloudWsServer.start((connection) {
        connection.incoming.listen((data) async {
          if (data is! String) return;
          final map = jsonDecode(data) as Map<String, dynamic>;
          clientMessages.add(map);
          if (map['type'] == 'input_audio_buffer.append') {
            final audio = map['audio'];
            if (audio is String) appended.add(base64Decode(audio));
            await connection.sendText(<String, Object?>{
              'type': 'conversation.item.input_audio_transcription.delta',
              'delta': '你好',
            });
            await connection.sendText(<String, Object?>{
              'type': 'conversation.item.input_audio_transcription.completed',
              'transcript': '你好世界',
            });
          } else if (map['type'] == 'input_audio_buffer.commit') {
            await connection.sendText(<String, Object?>{
              'type': 'conversation.item.input_audio_transcription.completed',
              'transcript': '再见',
            });
            await connection.close();
          }
        });
      });
      addTearDown(ws.close);
      final sink = _StreamSink();
      const adapter = AsrTogetherRealtimeAdapter();
      final session = adapter.openStream(
        _profile(
          id: 'p_testtogether',
          provider: AsrProviderIds.togetherRealtime,
          baseUrl: '${ws.wsBase}/v1/realtime',
          model: 'realtime-test-model',
        ),
        const AsrSecretBundle(apiKey: 'key-together'),
        sink.output,
      );
      addTearDown(session.close);
      await ws.waitForConnections(1);
      await sink.ready.future.timeout(const Duration(seconds: 3));
      final connection = ws.connections.single;
      expect(connection.uri.queryParameters['model'], 'realtime-test-model');
      expect(
        connection.uri.queryParameters['input_audio_format'],
        'pcm_s16le_16000',
      );
      expect(connection.headers['authorization'], <String>['Bearer key-together']);
      expect(connection.headers['openai-beta'], <String>['realtime=v1']);

      final pcm = Uint8List.fromList(List<int>.filled(3200, 3));
      session.sendPcm16(pcm);
      await waitForCondition(
        () => sink.partials.contains('你好'),
        reason: 'Together delta partial',
      );
      await waitForCondition(
        () => sink.partials.contains('你好世界'),
        reason: 'Together completed partial',
      );
      await waitForCondition(
        () => appended.length == 3200,
        reason: 'Together base64 audio append',
      );
      expect(appended.takeBytes(), pcm);

      await session.close().timeout(const Duration(seconds: 3));
      expect(sink.finals, <String>['你好世界 再见']);
      expect(sink.errors, isEmpty);
      expect(clientMessages.first['type'], 'session.update');
      final updateSession =
          (clientMessages.first['session'] as Map<String, dynamic>);
      expect(
        AsrTogetherRealtimeAdapter.inputAudioFormat,
        'pcm_s16le_16000',
      );
      expect(updateSession['input_audio_format'], 'pcm_s16le_16000');
      expect(
        (updateSession['input_audio_transcription'] as Map)['model'],
        'realtime-test-model',
      );
      expect(updateSession['turn_detection'], isNull);
      expect(
        clientMessages.where(
          (map) => map['type'] == 'input_audio_buffer.commit',
        ),
        hasLength(1),
      );
    });


    test('server closing mid-take surfaces a retryable network error', () async {
      final ws = await FakeCloudWsServer.start((connection) {
        var closed = false;
        connection.incoming.listen((data) async {
          if (closed || data is! String) return;
          final map = jsonDecode(data) as Map<String, dynamic>;
          if (map['type'] != 'input_audio_buffer.append') return;
          closed = true;
          await connection.close();
        });
      });
      addTearDown(ws.close);
      final sink = _StreamSink();
      const adapter = AsrTogetherRealtimeAdapter();
      final session = adapter.openStream(
        _profile(
          id: 'p_testtogetherclose',
          provider: AsrProviderIds.togetherRealtime,
          baseUrl: '${ws.wsBase}/v1/realtime',
          model: 'realtime-test-model',
        ),
        const AsrSecretBundle(apiKey: 'key-together-close'),
        sink.output,
      );
      addTearDown(session.close);
      await ws.waitForConnections(1);
      await sink.ready.future.timeout(const Duration(seconds: 3));
      session.sendPcm16(Uint8List(3200));
      await sink.failed.future.timeout(const Duration(seconds: 3));
      expect(sink.errors.single.kind, AsrProviderErrorKind.network);
      expect(sink.errors.single.retryable, isTrue);
      expect(sink.finals, isEmpty);
    });

    test('error classifier maps auth and quota without raw text', () {
      final auth = mapTogetherRealtimeError(
        code: 'authentication_error',
        message: 'echo secret',
      );
      expect(auth.kind, AsrProviderErrorKind.auth);
      expect(auth.toString(), isNot(contains('echo secret')));
      final quota = mapTogetherRealtimeError(code: 'rate_limit_exceeded');
      expect(quota.kind, AsrProviderErrorKind.quota);
      expect(quota.retryable, isTrue);
    });
  });

  group('CloudPcmQueue', () {
    test('keeps offset order and drops oldest bytes past maxBytes', () {
      final queue = CloudPcmQueue(maxBytes: 6);
      final drop1 = queue.add(Uint8List.fromList(<int>[1, 2, 3, 4]));
      final drop2 = queue.add(Uint8List.fromList(<int>[5, 6, 7, 8]));
      expect(drop1, 0);
      expect(drop2, 2);
      expect(queue.length, 6);
      expect(queue.take(3), <int>[3, 4, 5]);
      expect(queue.length, 3);
      queue.add(Uint8List.fromList(<int>[9, 10, 11]));
      expect(queue.length, 6);
      expect(queue.takeRemaining(), <int>[6, 7, 8, 9, 10, 11]);
      expect(queue.isEmpty, isTrue);
      expect(queue.take(4), isEmpty);
    });

    test('take across chunk boundaries compacts without losing bytes', () {
      final queue = CloudPcmQueue();
      for (var i = 0; i < 80; i++) {
        queue.add(Uint8List.fromList(<int>[i, i + 1]));
      }
      expect(queue.length, 160);
      final first = queue.take(100);
      expect(first, hasLength(100));
      expect(first.first, 0);
      expect(first.last, 50);
      expect(queue.takeRemaining(), hasLength(60));
      expect(queue.isEmpty, isTrue);
    });
  });
}
