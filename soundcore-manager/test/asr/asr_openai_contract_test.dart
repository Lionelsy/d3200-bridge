// OpenAI 兼容 ASR 服务的线路级契约。
//
// 目标不是重复 asr_service_test.dart 的会话语义，而是把「公开服务真正看到的
// 请求形状」钉死，防止客户端在重构时悄悄偏离 OpenAI 兼容约定：
//
//   * POST 精确路径 /v1/audio/transcriptions（baseUrl 不负责拼 /v1）；
//   * multipart 段顺序 file → response_format → model/language；
//   * 空 model/language 省略且每个字段只出现一次；
//   * Content-Type 的 boundary 与 body 实际分隔符一致；
//   * 显式 Content-Length（不发 chunked）；有 key 发 Bearer、无 key 不发头；
//   * 302 不跟随；401/403 归 auth 且只请求一次；429/500 归 http 且带状态码；
//   * WS 固定 sample_rate=48000、Bearer 走握手头；401 只握手一次。
//
// 全部走真实 loopback：FakeAsrServer 记录原始 multipart 段与请求头。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/asr_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // flutter_test 默认把 HttpClient 换成「永远 400」的 mock；本套要真实 loopback。
  HttpOverrides.global = null;

  Future<FakeAsrServer> startServer() async {
    final server = await FakeAsrServer.start();
    addTearDown(server.close);
    return server;
  }

  AsrEndpoint endpointOf(FakeAsrServer server) =>
      AsrEndpoint.tryParse(server.baseUrl)!;

  Uint8List testWav() => buildWav16k(pcm16(200, sampleRate: 16000));

  group('批量 POST（OpenAI 兼容线路形状）', () {
    test('精确路径 + 有序 part + boundary/Content-Length 一致 + Bearer', () async {
      final server = await startServer();
      final client = AsrHttpClient();
      addTearDown(client.close);
      final wav = testWav();

      final text = await client.transcribeWav(
        endpointOf(server).transcriptionsUri,
        wavBytes: wav,
        bearer: 'sk-contract',
        model: 'whisper-1',
        language: 'zh',
      );

      expect(text, '默认转写', reason: '服务端 JSON text 被原样取回');
      expect(server.methods, ['POST']);
      expect(
        server.requests.single.path,
        '/v1/audio/transcriptions',
        reason: '客户端只拼一次 /v1；baseUrl 不得再带 /v1',
      );

      final upload = server.batches.single;
      expect(upload.method, 'POST');
      expect(upload.uri.path, '/v1/audio/transcriptions');
      expect(
        upload.parts.map((part) => part.name).toList(),
        ['file', 'response_format', 'model', 'language'],
        reason:
            'OpenAI multipart 契约：file 在前，response_format 恒发，model/language 随后',
      );
      for (final name in ['file', 'response_format', 'model', 'language']) {
        expect(
          upload.parts.where((part) => part.name == name),
          hasLength(1),
          reason: '$name 段必须恰好出现一次',
        );
      }

      final file = upload.parts.first;
      expect(file.filename, 'chunk.wav');
      expect(file.contentType, 'audio/wav');
      expect(file.body, wav, reason: 'file 段必须是原始 WAV 字节，不截断/不转码');
      expect(file.headers['content-disposition'], contains('name="file"'));
      expect(
        upload.parts
            .where((part) => part.name != 'file')
            .every((part) => part.filename == null),
        isTrue,
        reason: '文本字段不得带 filename',
      );

      expect(
        upload.parts.firstWhere((part) => part.name == 'response_format').body,
        'json'.codeUnits,
        reason: 'App 恒发 response_format=json',
      );
      expect(
        upload.parts.firstWhere((part) => part.name == 'model').body,
        'whisper-1'.codeUnits,
      );
      expect(
        upload.parts.firstWhere((part) => part.name == 'language').body,
        'zh'.codeUnits,
      );

      final boundary = upload.boundary;
      expect(boundary, isNotNull, reason: 'Content-Type 必须携带 boundary');
      expect(
        upload.rawContentType,
        startsWith('multipart/form-data; boundary=$boundary'),
      );
      final body = latin1.decode(upload.bodyBytes);
      expect(
        body.startsWith('--$boundary\r\n'),
        isTrue,
        reason: 'body 的实际分隔符必须与 Content-Type 的 boundary 一致',
      );
      expect(
        body.endsWith('--$boundary--\r\n'),
        isTrue,
        reason: 'multipart 必须以 closing boundary 结束',
      );
      expect(
        RegExp('--${RegExp.escape(boundary!)}').allMatches(body).length,
        5,
        reason: '4 个 part 各一个前导 boundary + 1 个 closing boundary',
      );

      expect(
        upload.contentLength,
        upload.bodyBytes.length,
        reason: '显式 Content-Length 必须等于实际 body 长度',
      );
      expect(
        upload.headers['content-length']?.single,
        '${upload.bodyBytes.length}',
        reason: '服务端应能直接从请求头读到 Content-Length',
      );
      expect(
        upload.headers['transfer-encoding'],
        isNull,
        reason: '有 Content-Length 时不得再用 chunked',
      );
      expect(
        upload.authorization,
        'Bearer sk-contract',
        reason: '有 key 时只走 Authorization: Bearer',
      );
      expect(upload.headers['authorization'], ['Bearer sk-contract']);
      expect(upload.uri.query, isEmpty, reason: 'key 绝不进 URL query（日志会泄漏）');
    });

    test('无 key 不发 Authorization；空 model/language 直接省略', () async {
      final server = await startServer();
      final client = AsrHttpClient();
      addTearDown(client.close);

      await client.transcribeWav(
        endpointOf(server).transcriptionsUri,
        wavBytes: testWav(),
        model: '',
        language: '',
      );

      final upload = server.batches.single;
      expect(upload.parts.map((part) => part.name).toList(), [
        'file',
        'response_format',
      ], reason: '空 model/language 不产生空字段；response_format 仍恒发一次');
      expect(upload.fields.containsKey('model'), isFalse);
      expect(upload.fields.containsKey('language'), isFalse);
      expect(upload.fields['response_format'], 'json');
      expect(upload.authorization, isNull);
      expect(upload.headers.containsKey('authorization'), isFalse);
    });

    test('302 不跟随：客户端只发一次 POST，Location 不被访问', () async {
      final server = await startServer();
      server.transcriptionStatus = 302;
      server.transcriptionLocation = '/redirected';
      final client = AsrHttpClient();
      addTearDown(client.close);

      await expectLater(
        client.transcribeWav(
          endpointOf(server).transcriptionsUri,
          wavBytes: testWav(),
          model: 'whisper-1',
          language: '',
        ),
        throwsA(
          isA<AsrTransportException>()
              .having((error) => error.kind, 'kind', AsrTransportFailure.http)
              .having((error) => error.statusCode, 'statusCode', 302),
        ),
        reason: 'followRedirects=false：3xx 必须回到调用方，不能静默换地址',
      );

      expect(server.requests.map((uri) => uri.path).toList(), [
        '/v1/audio/transcriptions',
      ], reason: '不得向 Location 再发请求');
      expect(server.batches, hasLength(1));
    });

    test('401/403 归 auth 且恰好请求一次', () async {
      for (final status in [401, 403]) {
        final server = await startServer();
        server.transcriptionStatus = status;
        final client = AsrHttpClient();
        addTearDown(client.close);

        await expectLater(
          client.transcribeWav(
            endpointOf(server).transcriptionsUri,
            wavBytes: testWav(),
            bearer: 'sk-bad',
            model: 'whisper-1',
            language: '',
          ),
          throwsA(
            isA<AsrTransportException>()
                .having((error) => error.kind, 'kind', AsrTransportFailure.auth)
                .having((error) => error.statusCode, 'statusCode', status),
          ),
          reason: '$status 是鉴权失败，不是可重试的传输错误',
        );
        expect(
          server.transcriptionRequests,
          1,
          reason: '$status 不得自动重试（否则会放大错误 key 的请求）',
        );
        expect(server.batches, hasLength(1));
      }
    });

    test('429/500 归 http（非 auth），状态码透传', () async {
      for (final status in [429, 500]) {
        final server = await startServer();
        server.transcriptionStatus = status;
        final client = AsrHttpClient();
        addTearDown(client.close);

        await expectLater(
          client.transcribeWav(
            endpointOf(server).transcriptionsUri,
            wavBytes: testWav(),
            model: 'whisper-1',
            language: '',
          ),
          throwsA(
            isA<AsrTransportException>()
                .having((error) => error.kind, 'kind', AsrTransportFailure.http)
                .having((error) => error.statusCode, 'statusCode', status),
          ),
          reason: '$status 不是鉴权失败；调用方据此发 batch_failed，不终止 take',
        );
      }
    });

    test('响应读取超时：本地 timeout 生效，不依赖服务端头', () async {
      // 服务端收下请求但永不响应；客户端必须在注入的 timeout 后放弃。
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        await request.drain<void>();
      });
      final client = AsrHttpClient();
      addTearDown(client.close);
      final endpoint = AsrEndpoint.tryParse('http://127.0.0.1:${server.port}')!;

      await expectLater(
        client.transcribeWav(
          endpoint.transcriptionsUri,
          wavBytes: testWav(),
          model: 'whisper-1',
          language: '',
          timeout: const Duration(milliseconds: 150),
        ),
        throwsA(
          isA<AsrTransportException>().having(
            (error) => error.kind,
            'kind',
            AsrTransportFailure.timeout,
          ),
        ),
        reason: '超时是客户端本地策略；OpenAI 兼容协议没有专门的超时头',
      );
    });
  });

  group('WebSocket /v1/stream 握手', () {
    test('sample_rate=48000、Bearer 走握手头、标准升级头', () async {
      final server = await startServer();
      final uri = endpointOf(server).streamUri(model: 'qwen', language: 'zh');

      final connection = await AsrWebSocketConnection.connect(
        uri,
        bearer: 'sk-stream',
      );
      addTearDown(connection.close);

      final session = server.streams.single;
      expect(
        session.uri.queryParameters,
        containsPair('sample_rate', '48000'),
        reason: '音频契约固定 48 kHz；客户端不重采样',
      );
      expect(session.uri.queryParameters['model'], 'qwen');
      expect(session.uri.queryParameters['language'], 'zh');
      expect(
        session.authorization,
        'Bearer sk-stream',
        reason: 'WS 鉴权只走握手 Authorization 头，不进 query',
      );
      expect(session.headers['sec-websocket-version'], ['13']);
      expect(session.headers['sec-websocket-key']?.single, isNotEmpty);
      expect(session.headers['upgrade']?.single.toLowerCase(), 'websocket');
      expect(
        session.headers['connection']?.single.toLowerCase(),
        contains('upgrade'),
      );
      expect(connection.isOpen, isTrue);
    });

    test('握手 401：归 auth 且只尝试一次', () async {
      final server = await startServer();
      server.maxStreamSessions = 0;
      server.wsRejectStatus = 401;
      final uri = endpointOf(server).streamUri(model: '', language: '');

      await expectLater(
        AsrWebSocketConnection.connect(uri, bearer: 'sk-bad'),
        throwsA(
          isA<AsrTransportException>()
              .having((error) => error.kind, 'kind', AsrTransportFailure.auth)
              .having((error) => error.statusCode, 'statusCode', 401),
        ),
        reason: 'WS 401 不得被当成断线重连',
      );
      expect(server.streamAttempts, 1, reason: '鉴权失败只握手一次，不重试');
    });
  });
}
