// 原生 `/inference` 协议的服务级测试：探测、批量 take、实测与本地文件上传。
//
// 与 `asr_inference_contract_test.dart` 的线路级契约互补：
//   * 原生协议探测只走 `/health`：2xx 直接选批量并视为可用，不访问
//     `/v1/models`、不握手 `/v1/stream`（无论 mode 是 auto/stream/batch）；
//   * 401/403 走既有 config/unavailable 路径；其它非 2xx / 网络错误归
//     failed，reason 包含 `/health: ...`；
//   * 假 `/inference` 端到端批量 take 只上传 `file/response_format/language`；
//   * `testTranscription(protocol: inference)` 与 `AsrLocalClient.upload`
//     选择 `/inference` 且不传 model；
//   * OpenAI 兼容（默认）探测/流式/批量行为保持不变。
//
// 不连真实 127.0.0.1:17890：PcmTap 用 port 0 的假服务，HTTP 用假服务端或
// 注入客户端。
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/asr_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('原生 /health-only 探测', () {
    for (final mode in AsrMode.values) {
      test(
        'protocol=inference mode=${mode.name}：只访问 /health，强制批量且不握手 WS',
        () async {
          final h = await _boot(
            protocol: AsrApiProtocol.inference,
            mode: mode,
            probe: false,
            start: false,
          );
          addTearDown(h.dispose);
          // 若实现错误地去探测 /v1/models 或 WS，这两个开关会让它失败。
          h.server.modelsStatus = 401;
          h.server.wsRejectStatus = 401;

          final availability = await h.service.probe();
          expect(availability.available, isTrue);
          expect(h.server.getPaths, ['/health']);
          expect(h.server.sawStreamRequest, isFalse);
          expect(h.server.streamAttempts, 0);
          expect(h.server.totalTranscriptionRequests, 0);
          expect(h.service.health.value, AsrServiceHealth.stopped);
          expect(h.service.healthDetail.value, contains('ASR 服务可用（批量）'));

          h.service.start();
          await h.waitHealth(AsrServiceHealth.ready);
          expect(h.service.healthDetail.value, contains('ASR 服务已就绪（批量）'));
          expect(h.server.getPaths, ['/health']);
          expect(h.server.sawStreamRequest, isFalse);

          // 即使表单选了 stream，原生协议的 take 也只能走批量 /inference。
          h.server.transcriptionText = (upload) => '原生批量';
          h.service.startTake(2100 + mode.index, fileId: 7);
          await h.tap.waitForClients(1);
          await h.tap.write(pcm16(200));
          await h.tap.drainAndWaitForReconnect();
          final finalEvent = h.nextFinal();
          h.service.stopTake(2100 + mode.index);
          final result = await finalEvent;

          expect(h.server.sawStreamRequest, isFalse, reason: '原生协议绝不握手 WS');
          expect(h.server.inferenceRequests, 1);
          expect(h.server.openAiTranscriptionRequests, 0);
          expect(h.server.batches.single.uri.path, '/inference');
          expect(result.text, '原生批量');
        },
      );
    }

    test('原生探测 2xx 不访问 /v1/models：即使它 401 也仍判可用', () async {
      final h = await _boot(
        protocol: AsrApiProtocol.inference,
        mode: AsrMode.auto,
        probe: false,
        start: false,
      );
      addTearDown(h.dispose);
      h.server.modelsStatus = 401;

      final availability = await h.service.probe();

      expect(availability.available, isTrue);
      expect(h.server.getPaths, ['/health']);
      expect(h.server.getPaths, isNot(contains('/v1/models')));
      expect(h.server.sawStreamRequest, isFalse);
      expect(h.service.health.value, AsrServiceHealth.stopped);
    });

    test('原生探测 401/403：既有鉴权失败路径（config/unavailable），不再探测其它端点', () async {
      for (final status in const [401, 403]) {
        final h = await _boot(
          protocol: AsrApiProtocol.inference,
          probe: false,
          start: false,
        );
        addTearDown(h.dispose);
        h.server.healthStatus = status;

        final availability = await h.service.probe();

        expect(availability.available, isFalse);
        expect(availability.reason, contains('鉴权失败（HTTP $status）'));
        expect(h.service.health.value, AsrServiceHealth.unavailable);
        expect(h.server.getPaths, ['/health']);
        expect(h.server.sawStreamRequest, isFalse);
        expect(h.server.totalTranscriptionRequests, 0);
        expect(
          h.errors,
          isEmpty,
          reason: '鉴权失败属于配置类错误：health=unavailable，不发运行时 probe_failed 事件',
        );
      }
    });

    test('原生探测其它非 2xx（500）：failed，reason 包含 /health: HTTP 500', () async {
      final h = await _boot(
        protocol: AsrApiProtocol.inference,
        probe: false,
        start: false,
      );
      addTearDown(h.dispose);
      h.server.healthStatus = 500;

      final availability = await h.service.probe();

      expect(availability.available, isFalse);
      expect(h.service.health.value, AsrServiceHealth.failed);
      final detail = h.service.healthDetail.value ?? '';
      expect(detail, contains('/health: HTTP 500'));
      expect(
        detail,
        isNot(contains('/v1/models')),
        reason: '原生协议不探测 /v1/models，失败原因也不得提它',
      );
      expect(h.server.getPaths, ['/health']);
      expect(h.server.sawStreamRequest, isFalse);
      await waitUntil(() => h.errors.isNotEmpty, reason: 'probe_failed 事件');
      expect(h.errors.single.code, 'probe_failed');
    });

    test('原生探测网络错误/超时：failed，reason 包含 /health: <已脱敏原因>', () async {
      for (final failure in [
        (
          kind: AsrTransportFailure.network,
          message: '无法连接 ASR 服务：Connection refused',
        ),
        (kind: AsrTransportFailure.timeout, message: 'ASR 服务连接超时'),
      ]) {
        final client = RecordingHttpClient(
          onGet: (uri, bearer) =>
              throw AsrTransportException(failure.kind, failure.message),
        );
        final h = await _boot(
          protocol: AsrApiProtocol.inference,
          httpClient: client,
          probe: false,
          start: false,
        );
        addTearDown(h.dispose);

        final availability = await h.service.probe();

        expect(availability.available, isFalse);
        expect(h.service.health.value, AsrServiceHealth.failed);
        expect(
          h.service.healthDetail.value,
          allOf(
            contains('/health: ${failure.message}'),
            isNot(contains('/v1/models')),
          ),
        );
        expect(client.gets.map((get) => get.uri.path).toList(), ['/health']);
        expect(h.server.getPaths, isEmpty);
        expect(h.server.sawStreamRequest, isFalse);
        await waitUntil(() => h.errors.isNotEmpty, reason: 'probe_failed 事件');
        expect(h.errors.single.code, 'probe_failed');
      }
    });

    test('OpenAI 兼容（默认）探测仍访问 /health 与 /v1/models 并握手 WS', () async {
      final h = await _boot(
        protocol: AsrApiProtocol.openAi,
        mode: AsrMode.auto,
        probe: false,
        start: false,
      );
      addTearDown(h.dispose);

      final availability = await h.service.probe();

      expect(availability.available, isTrue);
      expect(
        h.server.getPaths,
        containsAllInOrder(const ['/health', '/v1/models']),
      );
      expect(h.server.sawStreamRequest, isTrue);
      expect(h.service.health.value, AsrServiceHealth.stopped);
      expect(h.service.healthDetail.value, contains('ASR 服务可用（流式）'));
    });

    test('保存配置从 OpenAI 切到原生后重连：只再探测 /health 并进入批量', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      final saved = <AsrSettings>[];
      final service = AsrService.forTesting(
        pcmPort: 0,
        settingsLoader: () async => AsrSettings(
          enabled: true,
          baseUrl: server.baseUrl,
          mode: AsrMode.auto,
          timeoutMs: 3000,
        ),
        settingsSaver: (settings) async => saved.add(settings),
        secretStore: MemoryAsrSecretStore(),
        streamProbe: probeAsrWebSocket,
        logSink: (_) {},
      );
      addTearDown(service.dispose);

      final initial = await service.probe();
      expect(initial.available, isTrue);
      service.start();
      await waitUntil(
        () => service.health.value == AsrServiceHealth.ready,
        reason: 'OpenAI 配置先就绪',
      );
      expect(
        server.getPaths,
        containsAllInOrder(const ['/health', '/v1/models']),
      );
      final streamAttemptsBefore = server.streamAttempts;
      int countPath(String path) =>
          server.requests.where((uri) => uri.path == path).length;
      final healthBefore = countPath('/health');
      final modelsBefore = countPath('/v1/models');

      final applied = await service.applySettings(
        AsrSettings(
          enabled: true,
          baseUrl: server.baseUrl,
          mode: AsrMode.stream,
          protocol: AsrApiProtocol.inference,
          timeoutMs: 3000,
        ),
      );
      expect(applied.ok, isTrue);
      expect(applied.settings.protocol, AsrApiProtocol.inference);
      expect(saved.single.protocol, AsrApiProtocol.inference);

      await waitUntil(
        () =>
            service.health.value == AsrServiceHealth.ready &&
            (service.healthDetail.value ?? '').contains('ASR 服务已就绪（批量）'),
        reason: '重连后进入原生批量',
      );
      expect(countPath('/health'), healthBefore + 1);
      expect(
        countPath('/v1/models'),
        modelsBefore,
        reason: '切到原生后不再探测 /v1/models',
      );
      expect(
        server.streamAttempts,
        streamAttemptsBefore,
        reason: '即使表单留着 stream，原生协议也不握手 WS',
      );
    });
  });

  group('原生 /inference 批量 take', () {
    test('假 /inference 端到端：multipart 无 model、WAV 16k、final 含尾块', () async {
      final h = await _boot(
        protocol: AsrApiProtocol.inference,
        mode: AsrMode.auto,
        chunkSeconds: 1,
        finalTimeout: const Duration(seconds: 5),
      );
      addTearDown(h.dispose);
      h.server.transcriptionText = (upload) => upload.index == 0 ? '前半段' : '尾块';

      h.service.startTake(1101, fileId: 71);
      await h.tap.waitForClients(1);
      await h.tap.write(pcm16(500));
      await h.tap.drainAndWaitForReconnect();
      await waitUntil(
        () => h.server.batches.length == 1,
        timeout: const Duration(seconds: 5),
        reason: '第一块上传到 /inference',
      );

      await h.tap.write(pcm16(400));
      await h.tap.drainAndWaitForReconnect();
      final finalEvent = h.nextFinal(timeout: const Duration(seconds: 6));
      h.service.stopTake(1101);
      final result = await finalEvent;

      expect(h.server.getPaths, ['/health']);
      expect(h.server.sawStreamRequest, isFalse, reason: '原生协议绝不握手 WS');
      expect(h.server.openAiTranscriptionRequests, 0);
      expect(h.server.inferenceRequests, 2);
      expect(h.server.batches, hasLength(2));
      for (final upload in h.server.batches) {
        expect(upload.uri.path, '/inference');
        expect(upload.parts.map((part) => part.name).toList(), [
          'file',
          'response_format',
          'language',
        ]);
        expect(
          upload.fields.containsKey('model'),
          isFalse,
          reason: '原生 /inference 不发送 model（表单里的值也不发）',
        );
        expect(upload.fields['response_format'], 'json');
        expect(upload.fields['language'], 'zh');
        expect(upload.authorization, isNull, reason: '匿名配置不带 Authorization');
        expect(upload.headers['transfer-encoding'], isNull);
        expect(upload.headers['content-length']?.single, isNotEmpty);

        final wav = upload.wav;
        expect(wav, isNotNull, reason: 'file 段必须是可解析 WAV');
        expect(wav!.riff, 'RIFF');
        expect(wav.wave, 'WAVE');
        expect(wav.sampleRate, 16000);
        expect(wav.channels, 1);
        expect(wav.bitsPerSample, 16);
      }
      expect(result.takeToken, 1101);
      expect(result.text, '前半段尾块');
      expect(h.server.streams, isEmpty);
    });

    test('原生批量 401：终止本 take（auth_failed），不重试、不发 final', () async {
      final h = await _boot(
        protocol: AsrApiProtocol.inference,
        mode: AsrMode.batch,
        chunkSeconds: 1,
      );
      addTearDown(h.dispose);
      h.server.transcriptionStatus = 401;

      h.service.startTake(1102);
      await h.tap.waitForClients(1);
      await h.tap.write(pcm16(300));
      await h.tap.drainAndWaitForReconnect();

      final error = await h.nextError();
      expect(error.code, 'auth_failed');
      expect(error.takeToken, 1102);
      await h.waitHealth(AsrServiceHealth.failed);
      expect(h.finals, isEmpty, reason: '鉴权失败不发布 final');
      expect(h.server.batches, hasLength(1), reason: '401 不可重试');
      expect(h.server.batches.single.uri.path, '/inference');
      expect(h.server.openAiTranscriptionRequests, 0);

      h.service.stopTake(1102);
      await Future<void>.delayed(Duration.zero);
      expect(h.finals, isEmpty);
    });
  });

  group('原生 testTranscription（发送测试音频）', () {
    test('端到端：走 /inference、无 model、匿名免 Key、只 POST 一次且不触碰健康/配置', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      final service = AsrService.forTesting(
        pcmPort: 0,
        settingsLoader: () async => const AsrSettings(),
        secretStore: MemoryAsrSecretStore(),
        logSink: (_) {},
      );
      addTearDown(service.dispose);
      await service.loadSettings();
      final events = <AsrEvent>[];
      final subscription = service.events.listen(events.add);
      addTearDown(subscription.cancel);
      final healthBefore = service.health.value;
      final detailBefore = service.healthDetail.value;

      final result = await service.testTranscription(
        baseUrl: server.baseUrl,
        model: 'ignored-model',
        language: 'zh',
        timeoutMs: 3000,
        protocol: AsrApiProtocol.inference,
      );

      expect(result.kind, AsrTranscriptionTestKind.success);
      expect(result.text, '默认转写');
      expect(server.getPaths, isEmpty, reason: '实测不探测 /health 或 /v1/models');
      expect(server.sawStreamRequest, isFalse, reason: '实测不握手流式');
      expect(server.openAiTranscriptionRequests, 0);
      expect(server.inferenceRequests, 1);
      final upload = server.batches.single;
      expect(upload.uri.path, '/inference');
      expect(upload.parts.map((part) => part.name).toList(), [
        'file',
        'response_format',
        'language',
      ]);
      expect(upload.fields.containsKey('model'), isFalse);
      expect(upload.fields['response_format'], 'json');
      expect(upload.fields['language'], 'zh');
      expect(upload.authorization, isNull, reason: '无已存 Key 的匿名服务必须免 Key 发送');
      final wav = upload.wav;
      expect(wav, isNotNull);
      expect(wav!.sampleRate, 16000);
      expect(wav.channels, 1);
      expect(wav.bitsPerSample, 16);
      expect(wav.dataLength, 48000, reason: '1.5 s × 16 kHz × 2 B');
      expect(service.settings, const AsrSettings(), reason: '实测不得写配置');
      expect(service.health.value, healthBefore, reason: '实测不得改 health');
      expect(service.healthDetail.value, detailBefore);
      expect(events, isEmpty, reason: '实测不得发任何 AsrEvent');
    });

    test('端到端：表单 Key 走 Bearer，空 language 省略，仍不发 model', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      final service = AsrService.forTesting(
        pcmPort: 0,
        settingsLoader: () async => const AsrSettings(),
        secretStore: MemoryAsrSecretStore(),
        logSink: (_) {},
      );
      addTearDown(service.dispose);
      await service.loadSettings();

      final result = await service.testTranscription(
        baseUrl: server.baseUrl,
        model: 'ignored-model',
        language: ' ',
        timeoutMs: 3000,
        apiKey: 'form-native-key',
        protocol: AsrApiProtocol.inference,
      );

      expect(result.kind, AsrTranscriptionTestKind.success);
      expect(server.openAiTranscriptionRequests, 0);
      final upload = server.batches.single;
      expect(upload.uri.path, '/inference');
      expect(upload.parts.map((part) => part.name).toList(), [
        'file',
        'response_format',
      ]);
      expect(upload.fields.containsKey('language'), isFalse);
      expect(upload.fields.containsKey('model'), isFalse);
      expect(upload.authorization, 'Bearer form-native-key');
    });

    test('注入客户端：选择 transcribeInferenceWav，不调用 OpenAI transcribeWav', () async {
      final recording = RecordingHttpClient(
        onTranscribeInference: (uri, wav, bearer, language) async => '好的',
      );
      final service = AsrService.forTesting(httpClient: recording);
      addTearDown(service.dispose);

      final result = await service.testTranscription(
        baseUrl: 'http://127.0.0.1:8390',
        model: 'ignored-model',
        language: 'zh',
        timeoutMs: 5000,
        apiKey: 'k',
        protocol: AsrApiProtocol.inference,
      );

      expect(result.kind, AsrTranscriptionTestKind.success);
      expect(result.text, '好的');
      expect(
        recording.uploads,
        isEmpty,
        reason: '原生协议不得调用 OpenAI 的 transcribeWav',
      );
      expect(recording.inferenceUploads, hasLength(1));
      final upload = recording.inferenceUploads.single;
      expect(upload.uri.toString(), 'http://127.0.0.1:8390/inference');
      expect(upload.bearer, 'k');
      expect(upload.language, 'zh');
      expect(
        WavProbe.tryParse(Uint8List.fromList(upload.wav))!.sampleRate,
        16000,
      );
    });

    test('错误分类沿用既有映射：401/400/超时/网络', () async {
      final cases =
          <
            ({
              AsrTransportException error,
              AsrTranscriptionTestKind kind,
              int? status,
            })
          >[
            (
              error: const AsrTransportException(
                AsrTransportFailure.auth,
                '鉴权',
                statusCode: 401,
              ),
              kind: AsrTranscriptionTestKind.authFailed,
              status: 401,
            ),
            (
              error: const AsrTransportException(
                AsrTransportFailure.http,
                'HTTP',
                statusCode: 400,
              ),
              kind: AsrTranscriptionTestKind.httpFailure,
              status: 400,
            ),
            (
              error: const AsrTransportException(
                AsrTransportFailure.timeout,
                '超时',
              ),
              kind: AsrTranscriptionTestKind.timeout,
              status: null,
            ),
            (
              error: const AsrTransportException(
                AsrTransportFailure.network,
                '网络',
              ),
              kind: AsrTranscriptionTestKind.network,
              status: null,
            ),
          ];
      for (final item in cases) {
        final recording = RecordingHttpClient(
          onTranscribeInference: (uri, wav, bearer, language) async {
            throw item.error;
          },
        );
        final service = AsrService.forTesting(httpClient: recording);
        final result = await service.testTranscription(
          baseUrl: 'http://127.0.0.1:1',
          model: 'ignored-model',
          language: '',
          timeoutMs: 5000,
          apiKey: 'k',
          protocol: AsrApiProtocol.inference,
        );
        expect(
          result.kind,
          item.kind,
          reason: '${item.error.kind} 必须映射为 ${item.kind}',
        );
        if (item.status != null) {
          expect(result.statusCode, item.status);
        }
        expect(recording.inferenceUploads, hasLength(1));
        expect(recording.uploads, isEmpty);
        await service.dispose();
      }
    });

    test('原生实测重入返回 busy，只发生一次上传', () async {
      final gate = Completer<String>();
      final recording = RecordingHttpClient(
        onTranscribeInference: (uri, wav, bearer, language) => gate.future,
      );
      final service = AsrService.forTesting(httpClient: recording);
      addTearDown(service.dispose);

      final first = service.testTranscription(
        baseUrl: 'http://127.0.0.1:8390',
        model: 'ignored-model',
        language: 'zh',
        timeoutMs: 5000,
        apiKey: 'k',
        protocol: AsrApiProtocol.inference,
      );
      final second = await service.testTranscription(
        baseUrl: 'http://127.0.0.1:8390',
        model: 'ignored-model',
        language: 'zh',
        timeoutMs: 5000,
        apiKey: 'k',
        protocol: AsrApiProtocol.inference,
      );
      expect(second.kind, AsrTranscriptionTestKind.busy);
      expect(recording.inferenceUploads, hasLength(1));

      gate.complete('好的');
      final firstResult = await first;
      expect(firstResult.kind, AsrTranscriptionTestKind.success);
      expect(firstResult.text, '好的');
      expect(recording.inferenceUploads, hasLength(1));
    });

    test('原生实测在凭据变更后返回 stale（不把旧配置的结果当成功）', () async {
      final gate = Completer<String>();
      final recording = RecordingHttpClient(
        onTranscribeInference: (uri, wav, bearer, language) => gate.future,
      );
      final service = AsrService.forTesting(
        httpClient: recording,
        settingsSaver: (_) async {},
      );
      addTearDown(service.dispose);

      final first = service.testTranscription(
        baseUrl: 'http://127.0.0.1:8390',
        model: 'ignored-model',
        language: 'zh',
        timeoutMs: 5000,
        apiKey: 'k',
        protocol: AsrApiProtocol.inference,
      );
      await waitUntil(
        () => recording.inferenceUploads.isNotEmpty,
        reason: '原生实测上传已发出',
      );
      final applied = service.applySettings(
        const AsrSettings(baseUrl: 'http://127.0.0.1:8390'),
      );
      gate.complete('迟到文本');
      final result = await first;
      expect(result.kind, AsrTranscriptionTestKind.stale);
      expect(result.message, isNotEmpty);
      await applied;
    });
  });

  group('AsrLocalClient 原生上传', () {
    test('按 settings.protocol 选择 /inference 并转发 abort 与准确 WAV', () async {
      final recording = RecordingHttpClient(
        onTranscribeInference: (uri, wav, bearer, language) async => '你好',
      );
      final service = AsrService.forTesting(
        pcmPort: 0,
        settingsLoader: () async => const AsrSettings(
          baseUrl: 'http://127.0.0.1:9',
          apiKeyRef: AsrSettings.apiKeyRefKeychain,
          model: 'ignored-model',
          language: 'zh',
          protocol: AsrApiProtocol.inference,
        ),
        secretStore: RecordingSecretStore(initial: 'stored-key'),
        httpClient: recording,
        logSink: (_) {},
      );
      addTearDown(service.dispose);
      await service.loadSettings();

      final open = await service.openLocalTranscription();
      expect(open.isReady, isTrue, reason: open.unavailableReason ?? '');
      expect(
        open.client!.endpoint.inferenceUri.toString(),
        'http://127.0.0.1:9/inference',
      );
      final abort = AsrRequestAbort();
      final wav = Uint8List.fromList([1, 2, 3, 4, 5]);
      final text = await open.client!.upload(wav, abort: abort);

      expect(text, '你好');
      expect(recording.uploads, isEmpty, reason: '原生协议不得调用 OpenAI 上传');
      expect(recording.inferenceUploads, hasLength(1));
      final upload = recording.inferenceUploads.single;
      expect(upload.uri.toString(), 'http://127.0.0.1:9/inference');
      expect(upload.bearer, 'stored-key');
      expect(upload.language, 'zh');
      expect(upload.wav, wav);
      expect(recording.lastInferenceAbort, same(abort));
    });

    test('OpenAI 兼容配置仍走 /v1/audio/transcriptions 并发送 model', () async {
      final recording = RecordingHttpClient(
        onTranscribe: (_, _, _, _, _) async => '你好',
      );
      final service = AsrService.forTesting(
        pcmPort: 0,
        settingsLoader: () async => const AsrSettings(
          baseUrl: 'http://127.0.0.1:9',
          apiKeyRef: AsrSettings.apiKeyRefKeychain,
          model: 'openai-model',
          language: 'zh',
        ),
        secretStore: RecordingSecretStore(initial: 'stored-key'),
        httpClient: recording,
        logSink: (_) {},
      );
      addTearDown(service.dispose);
      await service.loadSettings();

      final open = await service.openLocalTranscription();
      expect(open.isReady, isTrue, reason: open.unavailableReason ?? '');
      final text = await open.client!.upload(Uint8List(44));

      expect(text, '你好');
      expect(recording.inferenceUploads, isEmpty);
      expect(recording.uploads, hasLength(1));
      expect(recording.uploads.single.model, 'openai-model');
      expect(recording.uploads.single.language, 'zh');
    });
  });
}

// ── 测试脚手架 ──────────────────────────────────────────────────────────

class _Harness {
  _Harness(this.service, this.server, this.tap, this.logs) {
    _eventsSub = service.events.listen(events.add);
    service.health.addListener(_recordHealth);
    service.healthDetail.addListener(_recordDetail);
  }

  final AsrService service;
  final FakeAsrServer server;
  final FakePcmTap tap;
  final List<String> logs;
  final List<AsrEvent> events = <AsrEvent>[];
  final List<AsrServiceHealth> healthValues = <AsrServiceHealth>[];
  final List<String?> details = <String?>[];
  late final StreamSubscription<AsrEvent> _eventsSub;

  List<AsrEvent> get finals =>
      events.where((event) => event.isFinal).toList(growable: false);
  List<AsrEvent> get errors =>
      events.where((event) => event.isError).toList(growable: false);

  Future<AsrEvent> nextFinal({Duration timeout = const Duration(seconds: 6)}) =>
      service.events.firstWhere((event) => event.isFinal).timeout(timeout);

  Future<AsrEvent> nextError({Duration timeout = const Duration(seconds: 6)}) =>
      service.events.firstWhere((event) => event.isError).timeout(timeout);

  Future<void> waitHealth(AsrServiceHealth value) => waitUntil(
    () => service.health.value == value,
    reason:
        'health=$value（当前 ${service.health.value} / ${service.healthDetail.value}）',
  );

  void _recordHealth() => healthValues.add(service.health.value);

  void _recordDetail() => details.add(service.healthDetail.value);

  Future<void> dispose() async {
    service.health.removeListener(_recordHealth);
    service.healthDetail.removeListener(_recordDetail);
    await _eventsSub.cancel();
    await service.dispose();
    await tap.close();
    await server.close();
  }
}

Future<_Harness> _boot({
  AsrApiProtocol protocol = AsrApiProtocol.inference,
  AsrMode mode = AsrMode.auto,
  AsrSettings? settings,
  FakeAsrServer? server,
  AsrHttpClient? httpClient,
  AsrSecretStore? secretStore,
  int chunkSeconds = 60,
  Duration finalTimeout = const Duration(seconds: 2),
  bool probe = true,
  bool start = true,
}) async {
  final fakeServer = server ?? await FakeAsrServer.start();
  final tap = await FakePcmTap.start();
  final logs = <String>[];
  final effective =
      settings ??
      AsrSettings(
        enabled: true,
        baseUrl: fakeServer.baseUrl,
        mode: mode,
        protocol: protocol,
        model: 'ignored-model',
        language: 'zh',
        chunkSeconds: chunkSeconds,
        timeoutMs: 3000,
      );
  final service = AsrService.forTesting(
    settingsLoader: () async => effective,
    settingsSaver: (_) async {},
    secretStore: secretStore ?? MemoryAsrSecretStore(),
    httpClient: httpClient,
    pcmPort: tap.port,
    tailDrain: Duration.zero,
    finalTimeout: finalTimeout,
    retryPolicy: const AsrRetryPolicy(
      maxAttempts: 2,
      baseDelay: Duration(milliseconds: 10),
      maxDelay: Duration(milliseconds: 20),
    ),
    streamProbe: probeAsrWebSocket,
    logSink: logs.add,
  );
  final harness = _Harness(service, fakeServer, tap, logs);
  if (probe) {
    final availability = await service.probe();
    if (start && availability.available) {
      service.start();
      await harness.waitHealth(AsrServiceHealth.ready);
    }
  }
  return harness;
}
