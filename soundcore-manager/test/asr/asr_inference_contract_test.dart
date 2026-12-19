// 原生 `/inference` 协议（非 OpenAI 兼容）的线路级契约。
//
// 钉死客户端实际发到线上的请求形状：
//   * POST 精确路径 /inference（baseUrl 不负责拼路径）；
//   * multipart 段顺序固定 file → response_format=json → language；
//   * 不发 model 字段；空 language 省略；
//   * 显式 Content-Length（不发 chunked）、不跟随重定向；
//   * 有 key 发 Authorization: Bearer，匿名时不发该头；
//   * 401/403 归 auth 且只请求一次；429/500 归 http、保留状态码与 Retry-After；
//   * 客户端超时与 abort 取消生效；JSON text 提取与纯文本兜底保持。
//
// 全部走真实 loopback：FakeAsrServer 记录原始 multipart 段与请求头。
import 'dart:async';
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

  group('原生 /inference POST 线路形状', () {
    test(
      '精确路径 + 有序 part 且无 model + boundary/Content-Length 一致 + Bearer',
      () async {
        final server = await startServer();
        final client = AsrHttpClient();
        addTearDown(client.close);
        final wav = testWav();

        final text = await client.transcribeInferenceWav(
          endpointOf(server).inferenceUri,
          wavBytes: wav,
          bearer: 'sk-native-contract',
          language: 'zh',
        );

        expect(text, '默认转写', reason: '服务端 JSON text 被原样取回');
        expect(server.methods, ['POST']);
        expect(
          server.requests.single.path,
          '/inference',
          reason: '原生协议只打根路径 /inference',
        );

        final upload = server.batches.single;
        expect(upload.method, 'POST');
        expect(upload.uri.path, '/inference');
        expect(
          upload.parts.map((part) => part.name).toList(),
          ['file', 'response_format', 'language'],
          reason: '原生 multipart 契约：file → response_format → language，不发 model',
        );
        for (final name in ['file', 'response_format', 'language']) {
          expect(
            upload.parts.where((part) => part.name == name),
            hasLength(1),
            reason: '$name 段必须恰好出现一次',
          );
        }
        expect(
          upload.fields.containsKey('model'),
          isFalse,
          reason: '原生 /inference 不发送 model 字段（即使表单里填过）',
        );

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
          upload.parts
              .firstWhere((part) => part.name == 'response_format')
              .body,
          'json'.codeUnits,
          reason: '客户端恒发 response_format=json',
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
          4,
          reason: '3 个 part 各一个前导 boundary + 1 个 closing boundary',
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
          'Bearer sk-native-contract',
          reason: '有 key 时只走 Authorization: Bearer',
        );
        expect(upload.headers['authorization'], ['Bearer sk-native-contract']);
        expect(upload.uri.query, isEmpty, reason: 'key 绝不进 URL query（日志会泄漏）');
      },
    );

    test('匿名不上传 Authorization；空 language 直接省略；无 model', () async {
      final server = await startServer();
      final client = AsrHttpClient();
      addTearDown(client.close);

      await client.transcribeInferenceWav(
        endpointOf(server).inferenceUri,
        wavBytes: testWav(),
        language: '   ',
      );

      final upload = server.batches.single;
      expect(upload.parts.map((part) => part.name).toList(), [
        'file',
        'response_format',
      ], reason: '空 language 不产生空字段；response_format 仍恒发一次');
      expect(upload.fields.containsKey('language'), isFalse);
      expect(upload.fields.containsKey('model'), isFalse);
      expect(upload.fields['response_format'], 'json');
      expect(upload.authorization, isNull);
      expect(
        upload.headers.containsKey('authorization'),
        isFalse,
        reason: '匿名服务不得凭空造出 Authorization 头',
      );
    });

    test('302 不跟随：客户端只发一次 POST，Location 不被访问', () async {
      final server = await startServer();
      server.transcriptionStatus = 302;
      server.transcriptionLocation = '/redirected';
      final client = AsrHttpClient();
      addTearDown(client.close);

      await expectLater(
        client.transcribeInferenceWav(
          endpointOf(server).inferenceUri,
          wavBytes: testWav(),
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
        '/inference',
      ], reason: '不得向 Location 再发请求');
      expect(server.batches, hasLength(1));
    });

    test('401/403 归 auth 且恰好请求一次，错误文案不回显 key', () async {
      for (final status in [401, 403]) {
        final server = await startServer();
        server.transcriptionStatus = status;
        final client = AsrHttpClient();
        addTearDown(client.close);

        await expectLater(
          client.transcribeInferenceWav(
            endpointOf(server).inferenceUri,
            wavBytes: testWav(),
            bearer: 'sk-native-bad-secret',
            language: '',
          ),
          throwsA(
            isA<AsrTransportException>()
                .having((error) => error.kind, 'kind', AsrTransportFailure.auth)
                .having((error) => error.statusCode, 'statusCode', status)
                .having(
                  (error) => error.message,
                  'message',
                  isNot(contains('sk-native-bad-secret')),
                )
                .having((error) => error.isRetryable, 'isRetryable', isFalse),
          ),
          reason: '$status 是鉴权失败，不是可重试的传输错误',
        );
        expect(
          server.inferenceRequests,
          1,
          reason: '$status 不得自动重试（否则会放大错误 key 的请求）',
        );
        expect(server.batches, hasLength(1));
        expect(server.openAiTranscriptionRequests, 0);
      }
    });

    test('429/500 归 http（非 auth），状态码与 Retry-After 透传', () async {
      for (final status in [429, 500]) {
        final server = await startServer();
        server.transcriptionStatus = status;
        if (status == 429) server.transcriptionRetryAfter = '2';
        final client = AsrHttpClient();
        addTearDown(client.close);

        await expectLater(
          client.transcribeInferenceWav(
            endpointOf(server).inferenceUri,
            wavBytes: testWav(),
            language: '',
          ),
          throwsA(
            isA<AsrTransportException>()
                .having((error) => error.kind, 'kind', AsrTransportFailure.http)
                .having((error) => error.statusCode, 'statusCode', status)
                .having(
                  (error) => error.retryAfter,
                  'retryAfter',
                  status == 429 ? const Duration(seconds: 2) : isNull,
                ),
          ),
          reason: '$status 不是鉴权失败；调用方据此发 batch_failed，不终止 take',
        );
        expect(server.inferenceRequests, 1);
      }
    });

    test('响应读取超时：本地 timeout 生效，不依赖服务端头', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        await request.drain<void>();
      });
      final client = AsrHttpClient();
      addTearDown(client.close);
      final endpoint = AsrEndpoint.tryParse('http://127.0.0.1:${server.port}')!;

      await expectLater(
        client.transcribeInferenceWav(
          endpoint.inferenceUri,
          wavBytes: testWav(),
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
        reason: '超时是客户端本地策略；原生协议没有专门的超时头',
      );
    });

    test('abort 取消：预取消零请求，在途取消立即抛取消异常', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var requests = 0;
      final received = Completer<void>();
      server.listen((request) async {
        requests++;
        if (!received.isCompleted) received.complete();
        // 刻意不响应：请求挂起直到客户端 abort 关闭连接。
      });
      final client = AsrHttpClient();
      addTearDown(client.close);
      final endpoint = AsrEndpoint.tryParse('http://127.0.0.1:${server.port}')!;

      final preAborted = AsrRequestAbort()..abort();
      await expectLater(
        client.transcribeInferenceWav(
          endpoint.inferenceUri,
          wavBytes: testWav(),
          language: '',
          abort: preAborted,
        ),
        throwsA(isA<AsrRequestCancelledException>()),
      );
      expect(requests, 0, reason: '预取消不得发任何请求');

      final abort = AsrRequestAbort();
      final pending = client.transcribeInferenceWav(
        endpoint.inferenceUri,
        wavBytes: testWav(),
        language: '',
        timeout: const Duration(seconds: 30),
        abort: abort,
      );
      await received.future.timeout(const Duration(seconds: 3));
      abort.abort();
      await expectLater(
        pending.timeout(const Duration(seconds: 3)),
        throwsA(isA<AsrRequestCancelledException>()),
        reason: '在途请求被 abort 后必须归类为取消，而不是超时/网络错误',
      );
      expect(requests, 1);
    });

    test('JSON text 提取与纯文本兜底；响应大小限制仍生效', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        await request.drain<void>();
        request.response.persistentConnection = false;
        if (request.uri.path == '/plain') {
          request.response.statusCode = 200;
          request.response.write('  纯文本结果  ');
        } else if (request.uri.path == '/json') {
          request.response.statusCode = 200;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode({'text': '  JSON 结果  '}));
        } else {
          request.response.statusCode = 200;
          request.response.write('x' * 4096);
        }
        await request.response.close();
      });
      final base = 'http://127.0.0.1:${server.port}';
      final client = AsrHttpClient(maxResponseBytes: 512);
      addTearDown(client.close);

      expect(
        await client.transcribeInferenceWav(
          Uri.parse('$base/json'),
          wavBytes: testWav(),
          language: '',
        ),
        'JSON 结果',
      );
      expect(
        await client.transcribeInferenceWav(
          Uri.parse('$base/plain'),
          wavBytes: testWav(),
          language: '',
        ),
        '纯文本结果',
      );
      await expectLater(
        client.transcribeInferenceWav(
          Uri.parse('$base/too-large'),
          wavBytes: testWav(),
          language: '',
        ),
        throwsA(
          isA<AsrTransportException>()
              .having((error) => error.kind, 'kind', AsrTransportFailure.http)
              .having((error) => error.message, 'message', contains('响应过大')),
        ),
        reason: '原生路径共享既有响应大小上限',
      );
    });
  });
}
