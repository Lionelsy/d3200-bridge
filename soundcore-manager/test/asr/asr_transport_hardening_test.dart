// Hardening tests for the ASR transport layer.
//
// Covers the edges not pinned by the request-control suite: one total deadline
// shared by `get` headers and a slow-drip body, a declared Content-Length that
// closes early, plain-text 2xx bodies, malformed UTF-8 text fallback, the
// per-stage exception classification matrix (open / flush / close / body) with
// passthrough of already-classified errors, injected connection-refusal and
// silent WebSocket handshake classification, downsampler reset parity and the
// default retry delay path.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeHeaders implements HttpHeaders {
  final Map<String, List<String>> values = <String, List<String>>{};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    values[name.toLowerCase()] = <String>[value.toString()];
  }

  @override
  List<String>? operator [](String name) => values[name.toLowerCase()];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeResponse extends Stream<List<int>> implements HttpClientResponse {
  _FakeResponse({
    this.statusCode = 200,
    this.contentLength = -1,
    Stream<List<int>>? body,
  }) : _body = body ?? const Stream<List<int>>.empty();

  @override
  final int statusCode;

  @override
  final int contentLength;

  final Stream<List<int>> _body;
  final _FakeHeaders _headers = _FakeHeaders();

  @override
  HttpHeaders get headers => _headers;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return _body.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  Stream<List<int>> timeout(
    Duration timeLimit, {
    void Function(EventSink<List<int>>)? onTimeout,
  }) {
    return _body.timeout(timeLimit, onTimeout: onTimeout);
  }

  @override
  Future<Socket> detachSocket({bool writeHeaders = true}) async =>
      throw StateError('no socket');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeRequest implements HttpClientRequest {
  _FakeRequest({this.onFlush, this.onClose});

  final Future<void> Function()? onFlush;
  final Future<HttpClientResponse> Function()? onClose;
  final _FakeHeaders _headers = _FakeHeaders();
  bool aborted = false;

  @override
  bool followRedirects = true;

  @override
  int contentLength = -1;

  @override
  HttpHeaders get headers => _headers;

  @override
  void add(List<int> data) {}

  @override
  Future<void> flush() => onFlush?.call() ?? Future<void>.value();

  @override
  Future<HttpClientResponse> close() =>
      onClose?.call() ?? Future<HttpClientResponse>.value(_FakeResponse());

  @override
  void abort([Object? exception, StackTrace? stackTrace]) {
    aborted = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClient implements HttpClient {
  _FakeHttpClient(this.onOpenUrl);

  final Future<HttpClientRequest> Function(String method, Uri url) onOpenUrl;
  bool closed = false;

  // `AsrWebSocketConnection.connect` sets `connectionTimeout` on the client it
  // creates before opening the request, so the fake must expose the field
  // instead of falling through to `noSuchMethod`.
  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      onOpenUrl(method, url);

  @override
  void close({bool force = false}) {
    closed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Returns a client whose `openUrl` fails immediately with a connection-refused
/// [SocketException], without touching the OS at all.
///
/// This replaces the old `bind(0) -> close -> connect` port probe, which had a
/// TOCTOU window: another process could bind the returned port before the
/// connect happened, turning the expected refusal into a hang. Injecting the
/// refusal at the `HttpClient` boundary creates no socket, binds and closes no
/// port, and cannot be influenced by proxy settings. Note that `port 0` is not
/// an alternative: Dart's `HttpClient` maps `uri.port == 0` to
/// `defaultHttpPort` (80) / `defaultHttpsPort` (443)
/// (`lib/_http/http_impl.dart`), so it would try to reach a live port.
_FakeHttpClient _refusingHttpClient() => _FakeHttpClient(
  (String _, Uri _) => Future<HttpClientRequest>.error(
    const SocketException('Connection refused'),
  ),
);

/// Runs [body] with every `HttpClient()` created through [HttpOverrides]
/// resolving to [_refusingHttpClient], so `AsrWebSocketConnection.connect`
/// (`HttpClient()..connectionTimeout = timeout`) fails at `openUrl` the same
/// race-free way as an injected [AsrHttpClient] client.
Future<T> _refusingHttp<T>(Future<T> Function() body) =>
    HttpOverrides.runZoned<Future<T>>(
      body,
      createHttpClient: (SecurityContext? _) => _refusingHttpClient(),
    );

AsrHttpClient _clientForRequest(_FakeRequest request) => AsrHttpClient(
  client: _FakeHttpClient((String _, Uri _) async => request),
);

Future<String> _transcribe(AsrHttpClient client, Uri uri) => client
    .transcribeWav(
      uri,
      wavBytes: buildWav16k(Uint8List(320)),
      model: 'model',
      language: 'zh',
      timeout: const Duration(seconds: 2),
    )
    .timeout(const Duration(seconds: 3));

Future<Object> _captureError(Future<void> Function() run) async {
  try {
    await run();
  } catch (error) {
    return error;
  }
  fail('expected an error');
}

final class _StageCase {
  const _StageCase(this.name, this.error, this.check);

  final String name;
  final Object error;
  final void Function(Object error) check;
}

/// Real `dart:io` clients with proxies disabled, so loopback tests never
/// depend on a proxy that happens to be configured in the environment.
class _DirectHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)..findProxy = (Uri _) => 'DIRECT';
}

Future<T> _directHttp<T>(Future<T> Function() body) =>
    HttpOverrides.runZoned<Future<T>>(
      body,
      createHttpClient: _DirectHttpOverrides().createHttpClient,
    );

/// A plain [IOException] that is not a socket/TLS/HTTP exception, so the
/// generic `on IOException` branch of every stage classifier is reachable.
class _PlainIOException implements IOException {
  const _PlainIOException(this.message);

  final String message;

  @override
  String toString() => 'IOException: $message';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // The test binding installs an HTTP override that answers 400 for every real
  // request; these tests use real loopback sockets and a fake HttpClient.
  HttpOverrides.global = null;

  final Uri dummyUri = Uri.parse('http://127.0.0.1:1/v1/audio/transcriptions');

  group('AsrHttpResult text fallback', () {
    test('invalid UTF-8 decodes with replacement instead of throwing', () {
      final body = Uint8List.fromList(<int>[0xC3, 0x28, 0x41]);
      expect(() => utf8.decode(body), throwsFormatException);

      final result = AsrHttpResult(statusCode: 200, body: body);
      final text = result.text;
      expect(text, contains('\uFFFD'));
      expect(text, contains('A'));
      expect(result.json, isNull);
    });
  });

  group('real loopback HTTP GET', () {
    test('delayed headers and a slow drip body share one total deadline',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async => server.close(force: true));
      server.listen((HttpRequest request) async {
        request.response.bufferOutput = false;
        request.response.persistentConnection = false;
        await Future<void>.delayed(const Duration(milliseconds: 200));
        request.response.headers.contentLength = 1000;
        request.response.write('{');
        await request.response.flush();
        for (var i = 0; i < 20; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 40));
          try {
            request.response.write(' ');
            await request.response.flush();
          } catch (_) {
            break;
          }
        }
      });

      final client = AsrHttpClient();
      addTearDown(client.close);
      final stopwatch = Stopwatch()..start();
      final error = await _directHttp(() async {
        return _captureError(() async {
          await client
              .get(
                Uri.parse('http://127.0.0.1:${server.port}/health'),
                timeout: const Duration(milliseconds: 350),
              )
              .timeout(const Duration(seconds: 2));
        });
      });
      stopwatch.stop();

      expect(
        error,
        isA<AsrTransportException>()
            .having((e) => e.kind, 'kind', AsrTransportFailure.timeout)
            .having((e) => e.message, 'message', contains('响应读取超时')),
      );
      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 1200)));
    });

    test('declared Content-Length closed early classifies as network', () async {
      final request = _FakeRequest(
        onClose: () async => _FakeResponse(
          statusCode: 200,
          contentLength: 100,
          body: Stream<List<int>>.value(const <int>[1, 2, 3, 4, 5]),
        ),
      );
      final client = _clientForRequest(request);
      addTearDown(client.close);

      final error = await _captureError(() async {
        await client
            .get(Uri.parse('http://127.0.0.1:1/health'))
            .timeout(const Duration(seconds: 2));
      });

      expect(
        error,
        isA<AsrTransportException>()
            .having((e) => e.kind, 'kind', AsrTransportFailure.network)
            .having(
              (e) => e.message,
              'message',
              'ASR 服务响应读取失败：连接提前关闭',
            )
            .having((e) => e.permanent, 'permanent', isFalse),
      );
    });

    test('a 2xx plain-text upload body is tolerated as the transcript',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async => server.close(force: true));
      server.listen((HttpRequest request) async {
        await request.drain<void>();
        request.response.statusCode = 200;
        request.response.headers.contentType = ContentType.text;
        request.response.persistentConnection = false;
        request.response.write('  plain transcript  ');
        await request.response.close();
      });

      final client = AsrHttpClient();
      addTearDown(client.close);
      final text = await _directHttp(() => client
          .transcribeWav(
            Uri.parse('http://127.0.0.1:${server.port}/v1/audio/transcriptions'),
            wavBytes: buildWav16k(Uint8List(320)),
            model: 'model',
            language: 'zh',
            timeout: const Duration(seconds: 3),
          )
          .timeout(const Duration(seconds: 4)));

      expect(text, 'plain transcript');
    });
  });

  group('stage exception classification matrix', () {
    List<_StageCase> casesFor(String stage) {
      final classified = const AsrTransportException(
        AsrTransportFailure.http,
        'already classified',
        statusCode: 400,
      );
      final cancelled = const AsrRequestCancelledException();
      final expectedTimeoutMessage = switch (stage) {
        'open' => 'ASR 服务连接超时',
        'flush' => 'ASR 批量请求超时',
        'close' => 'ASR 服务响应超时',
        _ => 'ASR 服务响应读取超时',
      };
      return <_StageCase>[
        _StageCase(
          'TimeoutException',
          TimeoutException('slow stage'),
          (error) => expect(
            error,
            isA<AsrTransportException>()
                .having((e) => e.kind, 'kind', AsrTransportFailure.timeout)
                .having((e) => e.permanent, 'permanent', isFalse)
                .having((e) => e.message, 'message', expectedTimeoutMessage),
          ),
        ),
        _StageCase(
          'SocketException',
          const SocketException('refused'),
          (error) => expect(
            error,
            isA<AsrTransportException>()
                .having((e) => e.kind, 'kind', AsrTransportFailure.network)
                .having((e) => e.permanent, 'permanent', isFalse),
          ),
        ),
        _StageCase(
          'HttpException',
          const HttpException('malformed response'),
          (error) => expect(
            error,
            isA<AsrTransportException>()
                .having((e) => e.kind, 'kind', AsrTransportFailure.network)
                .having((e) => e.permanent, 'permanent', isFalse),
          ),
        ),
        _StageCase(
          'IOException',
          const _PlainIOException('io failure'),
          (error) => expect(
            error,
            isA<AsrTransportException>()
                .having((e) => e.kind, 'kind', AsrTransportFailure.network)
                .having((e) => e.permanent, 'permanent', isFalse),
          ),
        ),
        _StageCase(
          'HandshakeException',
          const HandshakeException('bad certificate'),
          (error) => expect(
            error,
            isA<AsrTransportException>()
                .having((e) => e.kind, 'kind', AsrTransportFailure.network)
                .having((e) => e.permanent, 'permanent', isTrue),
          ),
        ),
        _StageCase(
          'TlsException',
          const TlsException('tls failure'),
          (error) => expect(
            error,
            isA<AsrTransportException>()
                .having((e) => e.kind, 'kind', AsrTransportFailure.network)
                .having((e) => e.permanent, 'permanent', isTrue),
          ),
        ),
        _StageCase('generic exception', StateError('bug'), (error) {
          if (stage == 'body') {
            expect(
              error,
              isA<AsrTransportException>()
                  .having((e) => e.kind, 'kind', AsrTransportFailure.network)
                  .having((e) => e.permanent, 'permanent', isFalse),
            );
          } else {
            expect(error, isA<StateError>());
            expect((error as StateError).message, 'bug');
          }
        }),
        _StageCase('classified transport error', classified, (error) {
          expect(error, same(classified));
        }),
        _StageCase('cancelled request', cancelled, (error) {
          expect(error, same(cancelled));
        }),
      ];
    }

    Future<Object> runOpen(Object error) async {
      final client = AsrHttpClient(
        client: _FakeHttpClient(
          (String _, Uri _) => Future<HttpClientRequest>.error(error),
        ),
      );
      addTearDown(client.close);
      return _captureError(() async {
        await client
            .get(Uri.parse('http://127.0.0.1:1/health'))
            .timeout(const Duration(seconds: 2));
      });
    }

    Future<Object> runFlush(Object error) async {
      final request = _FakeRequest(
        onFlush: () => Future<void>.error(error),
        onClose: () async => _FakeResponse(
          body: Stream<List<int>>.value(utf8.encode('{"text":"ok"}')),
        ),
      );
      final client = _clientForRequest(request);
      addTearDown(client.close);
      return _captureError(() async {
        await _transcribe(client, dummyUri);
      });
    }

    Future<Object> runClose(Object error) async {
      final request = _FakeRequest(
        onClose: () => Future<HttpClientResponse>.error(error),
      );
      final client = _clientForRequest(request);
      addTearDown(client.close);
      return _captureError(() async {
        await _transcribe(client, dummyUri);
      });
    }

    Future<Object> runBody(Object error) async {
      final request = _FakeRequest(
        onClose: () async => _FakeResponse(
          contentLength: -1,
          body: Stream<List<int>>.error(error),
        ),
      );
      final client = _clientForRequest(request);
      addTearDown(client.close);
      return _captureError(() async {
        await _transcribe(client, dummyUri);
      });
    }

    test('open stage classifies each error and passes classified errors',
        () async {
      for (final c in casesFor('open')) {
        final error = await runOpen(c.error);
        c.check(error);
      }
    });

    test('flush stage classifies each error and passes classified errors',
        () async {
      for (final c in casesFor('flush')) {
        final error = await runFlush(c.error);
        c.check(error);
      }
    });

    test('close stage classifies each error and passes classified errors',
        () async {
      for (final c in casesFor('close')) {
        final error = await runClose(c.error);
        c.check(error);
      }
    });

    test('body stage classifies async errors and passes classified errors',
        () async {
      for (final c in casesFor('body')) {
        final error = await runBody(c.error);
        c.check(error);
      }
    });

  });

  group('connection refusal and silent WebSocket handshake', () {
    test('refused connection classifies get, transcribeWav and WS connect as network',
        () async {
      // The fake client fails inside `openUrl` with `Connection refused`; the
      // URI is only a placeholder and is never dialed. See
      // [_refusingHttpClient] for why this is race-free and why port 0 cannot
      // be used instead.
      final client = AsrHttpClient(client: _refusingHttpClient());
      addTearDown(client.close);

      final getError = await _captureError(() async {
        await client
            .get(Uri.parse('http://127.0.0.1:1/health'))
            .timeout(const Duration(seconds: 3));
      });
      expect(
        getError,
        isA<AsrTransportException>()
            .having((e) => e.kind, 'kind', AsrTransportFailure.network)
            .having((e) => e.permanent, 'permanent', isFalse),
      );

      final uploadError = await _captureError(() async {
        await _transcribe(
          client,
          Uri.parse('http://127.0.0.1:1/v1/audio/transcriptions'),
        );
      });
      expect(
        uploadError,
        isA<AsrTransportException>()
            .having((e) => e.kind, 'kind', AsrTransportFailure.network)
            .having((e) => e.permanent, 'permanent', isFalse),
      );

      final wsError = await _refusingHttp(() async {
        return _captureError(() async {
          await AsrWebSocketConnection.connect(
            // Still a `ws://` URI so connect() runs its ws -> http rewrite
            // before `openUrl` refuses.
            Uri.parse('ws://127.0.0.1:1/v1/stream'),
            timeout: const Duration(seconds: 2),
          );
        });
      });
      expect(
        wsError,
        isA<AsrTransportException>()
            .having((e) => e.kind, 'kind', AsrTransportFailure.network)
            .having((e) => e.permanent, 'permanent', isFalse)
            .having(
              (e) => e.message,
              'message',
              contains('无法连接 ASR WebSocket'),
            ),
      );
    });

    test('silent acceptor classifies the WebSocket handshake as timeout',
        () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final sockets = <Socket>[];
      server.listen(sockets.add, onError: (Object _) {});
      addTearDown(() async {
        for (final socket in sockets) {
          socket.destroy();
        }
        await server.close();
      });

      final stopwatch = Stopwatch()..start();
      final error = await _directHttp(() async {
        return _captureError(() async {
          await AsrWebSocketConnection.connect(
            Uri.parse('ws://127.0.0.1:${server.port}/v1/stream'),
            timeout: const Duration(milliseconds: 250),
          );
        });
      });
      stopwatch.stop();

      expect(
        error,
        isA<AsrTransportException>()
            .having((e) => e.kind, 'kind', AsrTransportFailure.timeout)
            .having((e) => e.message, 'message', 'ASR WebSocket 握手超时')
            .having((e) => e.permanent, 'permanent', isFalse),
      );
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
    });
  });

  group('downsampler and retry policy', () {
    test('reset makes the downsampler identical to a fresh instance and clears carry',
        () {
      final input = Uint8List.fromList(
        List<int>.generate(301, (int i) => (i * 37) & 0xFF),
      );
      final fresh = AsrDownsampler48to16();
      final reused = AsrDownsampler48to16();
      // Feed unrelated state plus an odd byte so both filter history and the
      // unpaired-byte carry would differ from a new instance.
      reused.process(Uint8List.fromList(<int>[1, 2, 3, 4, 5]));
      reused.process(const <int>[9]);
      reused.reset();

      expect(reused.process(input), fresh.process(input));

      // Carry is cleared: an odd trailing byte left before reset must not be
      // prepended after reset.
      final carried = AsrDownsampler48to16();
      carried.process(const <int>[1, 2, 3, 4, 5, 6, 7]);
      carried.reset();
      final reference = AsrDownsampler48to16();
      expect(
        carried.process(const <int>[8, 9, 10, 11]),
        reference.process(const <int>[8, 9, 10, 11]),
      );
    });

    test('run without an injected sleep uses the default delay and still retries',
        () async {
      const policy = AsrRetryPolicy(
        maxAttempts: 2,
        baseDelay: Duration(milliseconds: 1),
      );
      var attempts = 0;
      final delays = <Duration>[];
      final stopwatch = Stopwatch()..start();
      final result = await policy.run<String>(() async {
        attempts++;
        if (attempts == 1) {
          throw const AsrTransportException(
            AsrTransportFailure.network,
            'transient',
          );
        }
        return 'done';
      }, onRetry: (_, int _, Duration delay) => delays.add(delay));
      stopwatch.stop();

      expect(result, 'done');
      expect(attempts, 2);
      expect(delays, const <Duration>[Duration(milliseconds: 1)]);
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
    });
  });
}
