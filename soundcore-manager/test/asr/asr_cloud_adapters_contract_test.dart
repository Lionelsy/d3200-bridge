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
    test('retained adapters are registered; removed cloud adapters are not', () {
      expect(AsrProviderRegistry.all, hasLength(6));
      expect(
        AsrProviderRegistry.byId(AsrProviderIds.xfyunRtasr),
        isA<AsrXfyunRtasrAdapter>(),
      );
      expect(
        AsrProviderRegistry.requireAdapter(AsrProviderIds.xfyunRtasr).plan(
          _profile(id: 'p_testplan', provider: AsrProviderIds.xfyunRtasr),
        ),
        AsrPreparationPlan.none,
      );
      for (final removed in const <String>[
        'dashscopeParaformer',
        'dashscopeQwenAsr',
        'deepgramNova',
        'elevenLabsScribe',
        'togetherRealtime',
      ]) {
        expect(AsrProviderRegistry.byId(removed), isNull, reason: removed);
        expect(
          () => AsrProviderRegistry.requireAdapter(removed),
          throwsA(isA<AsrProviderException>()),
          reason: removed,
        );
      }
    });

    test('streaming-only cloud adapters fail closed for local files', () {
      final capabilities =
          AsrProviderRegistry.requireAdapter(AsrProviderIds.xfyunRtasr)
              .capabilities;
      expect(capabilities.supportsStream, isTrue);
      expect(capabilities.fileViaStream, isFalse);
      expect(capabilities.requiresBaseUrl, isFalse);
    });

    test('catalog exposes 13 presets including the Bailian compatible entry', () {
      expect(transcriptionProviderCatalog, hasLength(13));
      final byId = {
        for (final entry in transcriptionProviderCatalog) entry.id: entry,
      };
      for (final removed in const <String>[
        'dashscopeParaformer',
        'dashscopeQwenAsr',
        'deepgramNova',
        'elevenLabsScribe',
        'togetherRealtime',
      ]) {
        expect(byId[removed], isNull, reason: removed);
      }
      final rtasr = byId['xfyunRtasr']!;
      expect(rtasr.providerId, AsrProviderIds.xfyunRtasr);
      expect(rtasr.mode, AsrMode.stream);
      expect(rtasr.privacyUrl, isNotEmpty);
      final bailian = byId['dashscope']!;
      expect(bailian.providerId, AsrProviderIds.openAi);
      expect(bailian.mode, AsrMode.batch);
      expect(bailian.model, 'qwen3-asr-flash');
      expect(
        bailian.baseUrl,
        'https://dashscope.aliyuncs.com/compatible-mode',
      );
      expect(bailian.options['fieldProfile'], 'openai');
      expect(bailian.privacyUrl, isNotEmpty);
      expect(findAsrProviderPreset('xfyunRtasr'), isNotNull);
      expect(findAsrProviderPreset('dashscope'), isNotNull);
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
