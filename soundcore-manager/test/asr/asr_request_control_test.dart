// HTTP transport control tests over real loopback sockets:
//   * one total deadline across open/write/flush/close/body plus inactivity
//     timeout, and connection cleanup on every early exit;
//   * non-2xx upload responses read Retry-After without draining the body and
//     close the connection instead of leaking a paused response;
//   * `get` keeps returning non-2xx bodies and only fails on transport limits;
//   * abort during the body phase returns cancellation promptly and closes the
//     connection; late open failures/requests are contained;
//   * streaming multipart uses exact UTF-8 content length without copying the
//     whole WAV into one buffer.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/asr_fakes.dart';
import '../support/timer_probe.dart';

class _RawHttpRequest {
  const _RawHttpRequest({
    required this.method,
    required this.path,
    required this.headers,
    required this.body,
  });

  final String method;
  final String path;
  final Map<String, String> headers;
  final Uint8List body;
}

class _RawHttpConnection {
  _RawHttpConnection(this._socket) {
    _subscription = _socket.listen(
      _onData,
      onError: (Object _) => _markClosed(),
      onDone: _markClosed,
      cancelOnError: false,
    );
    unawaited(
      _socket.done.then(
        (_) => _markClosed(),
        onError: (Object _) => _markClosed(),
      ),
    );
  }

  final Socket _socket;
  late final StreamSubscription<Uint8List> _subscription;
  final List<int> _buffer = <int>[];
  final Completer<_RawHttpRequest> _request = Completer<_RawHttpRequest>();
  final Completer<void> _closed = Completer<void>();
  bool _closedMarked = false;

  Future<_RawHttpRequest> get request => _request.future;
  Future<void> get closed => _closed.future;
  bool get isClosed => _closed.isCompleted;

  void _markClosed() {
    if (_closedMarked) return;
    _closedMarked = true;
    if (!_request.isCompleted) {
      _request.completeError(
        const SocketException('connection closed before request'),
      );
    }
    if (!_closed.isCompleted) _closed.complete();
  }

  void _onData(Uint8List data) {
    if (_request.isCompleted) return;
    _buffer.addAll(data);
    final headerEnd = _findHeaderEnd(_buffer);
    if (headerEnd < 0) return;
    final headerText = latin1.decode(_buffer.sublist(0, headerEnd));
    final lines = headerText.split('\r\n');
    if (lines.isEmpty) return;
    final requestLine = lines.first.split(' ');
    if (requestLine.length < 2) return;
    final headers = <String, String>{};
    for (final line in lines.skip(1)) {
      final separator = line.indexOf(':');
      if (separator <= 0) continue;
      headers[line.substring(0, separator).trim().toLowerCase()] = line
          .substring(separator + 1)
          .trim();
    }
    final contentLength = int.tryParse(headers['content-length'] ?? '') ?? 0;
    final bodyStart = headerEnd + 4;
    if (_buffer.length < bodyStart + contentLength) return;
    final body = Uint8List.fromList(
      _buffer.sublist(bodyStart, bodyStart + contentLength),
    );
    _request.complete(
      _RawHttpRequest(
        method: requestLine[0],
        path: requestLine[1],
        headers: headers,
        body: body,
      ),
    );
  }

  static int _findHeaderEnd(List<int> bytes) {
    for (var i = 0; i + 3 < bytes.length; i++) {
      if (bytes[i] == 13 &&
          bytes[i + 1] == 10 &&
          bytes[i + 2] == 13 &&
          bytes[i + 3] == 10) {
        return i;
      }
    }
    return -1;
  }

  Future<void> write(List<int> bytes) async {
    if (isClosed) return;
    try {
      _socket.add(bytes);
      await _socket.flush();
    } catch (_) {
      _markClosed();
    }
  }

  Future<void> writeText(String text) => write(latin1.encode(text));

  void destroy() {
    try {
      _socket.destroy();
    } catch (_) {}
    try {
      unawaited(_subscription.cancel());
    } catch (_) {}
  }
}

typedef _RawHandler =
    Future<void> Function(_RawHttpConnection connection, _RawHttpRequest request);

class _RawHttpServer {
  _RawHttpServer._(this._server, this._handler) {
    _server.listen(_accept, onError: (Object _) {});
  }

  static Future<_RawHttpServer> start(_RawHandler handler) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    return _RawHttpServer._(server, handler);
  }

  final ServerSocket _server;
  final _RawHandler _handler;
  final List<_RawHttpConnection> connections = <_RawHttpConnection>[];
  final List<_RawHttpRequest> requests = <_RawHttpRequest>[];
  final List<Future<void>> _tasks = <Future<void>>[];

  int get port => _server.port;

  Uri uri(String path) => Uri.parse('http://127.0.0.1:$port$path');

  void _accept(Socket socket) {
    final connection = _RawHttpConnection(socket);
    connections.add(connection);
    _tasks.add(_serve(connection));
  }

  Future<void> _serve(_RawHttpConnection connection) async {
    try {
      final request = await connection.request;
      requests.add(request);
      await _handler(connection, request);
    } catch (_) {
      // The client may close while the simulated hang is in progress.
    }
  }

  Future<void> close() async {
    for (final connection in connections) {
      connection.destroy();
    }
    await _server.close();
    for (final task in _tasks) {
      try {
        await task.timeout(const Duration(seconds: 1));
      } catch (_) {}
    }
  }
}

String _reason(int status) => switch (status) {
  200 => 'OK',
  302 => 'Found',
  401 => 'Unauthorized',
  403 => 'Forbidden',
  429 => 'Too Many Requests',
  500 => 'Internal Server Error',
  _ => 'Status',
};

Future<void> _writeHead(
  _RawHttpConnection connection,
  int status, {
  Map<String, String> headers = const <String, String>{},
  int? contentLength,
}) async {
  final buffer = StringBuffer('HTTP/1.1 $status ${_reason(status)}\r\n');
  headers.forEach((name, value) => buffer.write('$name: $value\r\n'));
  if (contentLength != null) {
    buffer.write('Content-Length: $contentLength\r\n');
  }
  buffer.write('\r\n');
  await connection.writeText(buffer.toString());
}

Uint8List _tinyWav() => buildWav16k(Uint8List(320));

Matcher _isTimeout() => isA<AsrTransportException>().having(
  (error) => error.kind,
  'kind',
  AsrTransportFailure.timeout,
);

class _FakeHttpHeaders implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClientRequest implements HttpClientRequest {
  _FakeHttpClientRequest({this.flushGate, this.closeGate});

  final Completer<void>? flushGate;
  final Completer<HttpClientResponse>? closeGate;
  bool aborted = false;
  @override
  bool followRedirects = true;
  @override
  int contentLength = -1;
  final _FakeHttpHeaders _headers = _FakeHttpHeaders();

  @override
  HttpHeaders get headers => _headers;

  @override
  void abort([Object? exception, StackTrace? stackTrace]) {
    aborted = true;
  }

  @override
  void add(List<int> data) {}

  @override
  Future<void> flush() => flushGate?.future ?? Future<void>.value();

  @override
  Future<HttpClientResponse> close() =>
      closeGate?.future ?? Completer<HttpClientResponse>().future;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClient implements HttpClient {
  _FakeHttpClient(this.onOpenUrl);

  final Future<HttpClientRequest> Function(String method, Uri url) onOpenUrl;
  int openCalls = 0;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    openCalls++;
    return onOpenUrl(method, url);
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  Uri uploadUri(_RawHttpServer server) =>
      server.uri('/v1/audio/transcriptions');

  group('deadline and timeout cleanup', () {
    test('total deadline covers delayed headers plus stalled body', () async {
      final server = await _RawHttpServer.start((connection, request) async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await _writeHead(connection, 200, contentLength: 1000);
        await connection.writeText('{');
        await connection.closed;
      });
      addTearDown(server.close);
      final client = AsrHttpClient();
      addTearDown(client.close);

      final stopwatch = Stopwatch()..start();
      await expectLater(
        client
            .transcribeWav(
              uploadUri(server),
              wavBytes: _tinyWav(),
              model: 'm',
              language: 'zh',
              timeout: const Duration(milliseconds: 500),
              inactivityTimeout: const Duration(seconds: 10),
            )
            .timeout(const Duration(seconds: 2)),
        throwsA(_isTimeout()),
      );
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
      await server.connections.single.closed.timeout(
        const Duration(seconds: 1),
      );
    });

    test('stalled body after headers uses total deadline, not inactivity', () async {
      final server = await _RawHttpServer.start((connection, request) async {
        await _writeHead(connection, 200, contentLength: 1000);
        await connection.writeText('{');
        await connection.closed;
      });
      addTearDown(server.close);
      final client = AsrHttpClient();
      addTearDown(client.close);

      final stopwatch = Stopwatch()..start();
      await expectLater(
        client
            .transcribeWav(
              uploadUri(server),
              wavBytes: _tinyWav(),
              model: 'm',
              language: 'zh',
              timeout: const Duration(milliseconds: 300),
              inactivityTimeout: const Duration(seconds: 10),
            )
            .timeout(const Duration(seconds: 2)),
        throwsA(_isTimeout()),
      );
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
      await server.connections.single.closed.timeout(
        const Duration(seconds: 1),
      );
    });

    test('completely silent server times out within the total deadline and closes', () async {
      final server = await _RawHttpServer.start((connection, request) async {
        await connection.closed;
      });
      addTearDown(server.close);
      final client = AsrHttpClient();
      addTearDown(client.close);

      final stopwatch = Stopwatch()..start();
      await expectLater(
        client
            .transcribeWav(
              uploadUri(server),
              wavBytes: _tinyWav(),
              model: 'm',
              language: 'zh',
              timeout: const Duration(milliseconds: 300),
            )
            .timeout(const Duration(seconds: 2)),
        throwsA(_isTimeout()),
      );
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
      await server.connections.single.closed.timeout(
        const Duration(seconds: 1),
      );
    });

    test('inactivity timeout fires when bytes trickle slower than the limit', () async {
      final server = await _RawHttpServer.start((connection, request) async {
        await _writeHead(connection, 200, contentLength: 1000);
        await connection.writeText('{');
        await connection.closed;
      });
      addTearDown(server.close);
      final client = AsrHttpClient();
      addTearDown(client.close);

      final stopwatch = Stopwatch()..start();
      await expectLater(
        client
            .transcribeWav(
              uploadUri(server),
              wavBytes: _tinyWav(),
              model: 'm',
              language: 'zh',
              timeout: const Duration(seconds: 5),
              inactivityTimeout: const Duration(milliseconds: 200),
            )
            .timeout(const Duration(seconds: 2)),
        throwsA(_isTimeout()),
      );
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
      await server.connections.single.closed.timeout(
        const Duration(seconds: 1),
      );
    });

    test('slow drip respects total deadline rather than resetting per byte', () async {
      final server = await _RawHttpServer.start((connection, request) async {
        await _writeHead(connection, 200, contentLength: 1000000);
        for (var i = 0; i < 20 && !connection.isClosed; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (connection.isClosed) break;
          await connection.write(const <int>[0x20]);
        }
        await connection.closed;
      });
      addTearDown(server.close);
      final client = AsrHttpClient();
      addTearDown(client.close);

      final stopwatch = Stopwatch()..start();
      await expectLater(
        client
            .transcribeWav(
              uploadUri(server),
              wavBytes: _tinyWav(),
              model: 'm',
              language: 'zh',
              timeout: const Duration(milliseconds: 400),
              inactivityTimeout: const Duration(seconds: 10),
            )
            .timeout(const Duration(seconds: 2)),
        throwsA(_isTimeout()),
      );
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 1500)));
      await server.connections.single.closed.timeout(
        const Duration(seconds: 1),
      );
    });

    test('constructor defaultInactivityTimeout applies when no override is passed', () async {
      final server = await _RawHttpServer.start((connection, request) async {
        await _writeHead(connection, 200, contentLength: 1000);
        await connection.writeText('{');
        await connection.closed;
      });
      addTearDown(server.close);
      final client = AsrHttpClient(
        defaultInactivityTimeout: const Duration(milliseconds: 200),
      );
      addTearDown(client.close);

      final stopwatch = Stopwatch()..start();
      await expectLater(
        client
            .transcribeWav(
              uploadUri(server),
              wavBytes: _tinyWav(),
              model: 'm',
              language: 'zh',
              timeout: const Duration(seconds: 5),
            )
            .timeout(const Duration(seconds: 2)),
        throwsA(_isTimeout()),
      );
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
      await server.connections.single.closed.timeout(
        const Duration(seconds: 1),
      );
    });

    test('body larger than maxResponseBytes fails and closes the connection', () async {
      final server = await _RawHttpServer.start((connection, request) async {
        await _writeHead(connection, 200, contentLength: 1000);
        await connection.write(List<int>.filled(64, 0x20));
        await connection.closed;
      });
      addTearDown(server.close);
      final client = AsrHttpClient(maxResponseBytes: 16);
      addTearDown(client.close);

      final stopwatch = Stopwatch()..start();
      await expectLater(
        client
            .transcribeWav(
              uploadUri(server),
              wavBytes: _tinyWav(),
              model: 'm',
              language: 'zh',
              timeout: const Duration(seconds: 5),
              inactivityTimeout: const Duration(seconds: 5),
            )
            .timeout(const Duration(seconds: 2)),
        throwsA(
          isA<AsrTransportException>().having(
            (error) => error.kind,
            'kind',
            AsrTransportFailure.http,
          ),
        ),
      );
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
      await server.connections.single.closed.timeout(
        const Duration(seconds: 1),
      );
    });
  });

  group('response cleanup after headers', () {
    test('429 with large Content-Length fails fast and closes each connection', () async {
      final server = await _RawHttpServer.start((connection, request) async {
        await _writeHead(
          connection,
          429,
          headers: const <String, String>{
            'Retry-After': '1',
            'Content-Type': 'application/json',
          },
          contentLength: 1000000,
        );
        await connection.closed;
      });
      addTearDown(server.close);
      final client = AsrHttpClient();
      addTearDown(client.close);

      for (var i = 0; i < 3; i++) {
        final before = server.connections.length;
        final stopwatch = Stopwatch()..start();
        await expectLater(
          client
              .transcribeWav(
                uploadUri(server),
                wavBytes: _tinyWav(),
                model: 'm',
                language: 'zh',
                timeout: const Duration(seconds: 5),
              )
              .timeout(const Duration(seconds: 2)),
          throwsA(
            isA<AsrTransportException>()
                .having((e) => e.kind, 'kind', AsrTransportFailure.http)
                .having((e) => e.statusCode, 'statusCode', 429)
                .having(
                  (e) => e.retryAfter,
                  'retryAfter',
                  const Duration(seconds: 1),
                )
                .having((e) => e.isRetryable, 'isRetryable', isTrue),
          ),
        );
        stopwatch.stop();
        expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 500)));
        await waitUntil(
          () => server.connections.length == before + 1,
          reason: 'request #${i + 1} accepted',
        );
        await server.connections[before].closed.timeout(
          const Duration(seconds: 1),
        );
      }
      expect(server.connections, hasLength(3));
      expect(server.connections.every((connection) => connection.isClosed), isTrue);
    });

    test('500 with a partial body fails fast without reading it', () async {
      final server = await _RawHttpServer.start((connection, request) async {
        await _writeHead(connection, 500, contentLength: 1000000);
        await connection.writeText('{"error":"partial');
        await connection.closed;
      });
      addTearDown(server.close);
      final client = AsrHttpClient();
      addTearDown(client.close);

      final stopwatch = Stopwatch()..start();
      await expectLater(
        client
            .transcribeWav(
              uploadUri(server),
              wavBytes: _tinyWav(),
              model: 'm',
              language: 'zh',
              timeout: const Duration(seconds: 5),
            )
            .timeout(const Duration(seconds: 2)),
        throwsA(
          isA<AsrTransportException>()
              .having((e) => e.kind, 'kind', AsrTransportFailure.http)
              .having((e) => e.statusCode, 'statusCode', 500),
        ),
      );
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 500)));
      await server.connections.single.closed.timeout(
        const Duration(seconds: 1),
      );
    });

    test('401/403/302 classify and close without following redirects', () async {
      for (final status in const [401, 403, 302]) {
        late final _RawHttpServer server;
        server = await _RawHttpServer.start((connection, request) async {
          await _writeHead(
            connection,
            status,
            headers: status == 302
                ? <String, String>{
                    'Location': 'http://127.0.0.1:${server.port}/redirected',
                  }
                : const <String, String>{},
            contentLength: 1000000,
          );
          await connection.closed;
        });
        addTearDown(server.close);
        final client = AsrHttpClient();
        addTearDown(client.close);

        final stopwatch = Stopwatch()..start();
        await expectLater(
          client
              .transcribeWav(
                uploadUri(server),
                wavBytes: _tinyWav(),
                model: 'm',
                language: 'zh',
                timeout: const Duration(seconds: 5),
              )
              .timeout(const Duration(seconds: 2)),
          throwsA(
            isA<AsrTransportException>()
                .having(
                  (e) => e.kind,
                  'kind',
                  status == 401 || status == 403
                      ? AsrTransportFailure.auth
                      : AsrTransportFailure.http,
                )
                .having((e) => e.statusCode, 'statusCode', status),
          ),
        );
        stopwatch.stop();

        expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 500)));
        await server.connections.single.closed.timeout(
          const Duration(seconds: 1),
        );
        expect(server.requests, hasLength(1));
        expect(server.requests.single.path, '/v1/audio/transcriptions');
      }
    });
  });

  group('body abort and discarded responses', () {
    test('abort while reading body cancels quickly and closes the connection', () async {
      final partialSent = Completer<void>();
      final server = await _RawHttpServer.start((connection, request) async {
        await _writeHead(connection, 200, contentLength: 1000);
        await connection.writeText('{"te');
        if (!partialSent.isCompleted) partialSent.complete();
        await connection.closed;
      });
      addTearDown(server.close);
      final client = AsrHttpClient();
      addTearDown(client.close);
      final abort = AsrRequestAbort();
      final probe = TimerProbe();
      addTearDown(probe.cancelAll);
      final future = probe.run(
        () => client.transcribeWav(
          uploadUri(server),
          wavBytes: _tinyWav(),
          model: 'm',
          language: 'zh',
          timeout: const Duration(seconds: 5),
          inactivityTimeout: const Duration(seconds: 10),
          abort: abort,
        ),
      );
      final expectation = expectLater(
        future.timeout(const Duration(seconds: 2)),
        throwsA(isA<AsrRequestCancelledException>()),
      );
      await partialSent.future.timeout(const Duration(seconds: 1));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final stopwatch = Stopwatch()..start();
      abort.abort();
      await expectation;
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 500)));
      expect(probe.activeTimers, isEmpty, reason: 'body wait timer must be cancelled');
      await server.connections.single.closed.timeout(
        const Duration(seconds: 1),
      );
    });

    test('pre-aborted request throws cancellation without opening a connection', () async {
      final fake = _FakeHttpClient(
        (method, uri) async => _FakeHttpClientRequest(),
      );
      final client = AsrHttpClient(client: fake);
      addTearDown(client.close);
      final abort = AsrRequestAbort()..abort();

      await expectLater(
        client.transcribeWav(
          Uri.parse('http://127.0.0.1:1/v1/audio/transcriptions'),
          wavBytes: _tinyWav(),
          model: 'm',
          language: 'zh',
          abort: abort,
        ),
        throwsA(isA<AsrRequestCancelledException>()),
      );
      expect(fake.openCalls, 0);
    });

    test('flush timeout aborts the request and reports timeout', () async {
      final request = _FakeHttpClientRequest(
        flushGate: Completer<void>(),
      );
      final fake = _FakeHttpClient((method, uri) async => request);
      final client = AsrHttpClient(client: fake);
      addTearDown(client.close);

      await expectLater(
        client.transcribeWav(
          Uri.parse('http://127.0.0.1:1/v1/audio/transcriptions'),
          wavBytes: _tinyWav(),
          model: 'm',
          language: 'zh',
          timeout: const Duration(milliseconds: 80),
        ),
        throwsA(_isTimeout()),
      );
      expect(request.aborted, isTrue);
    });

    test('close timeout aborts the request and reports timeout', () async {
      final request = _FakeHttpClientRequest(
        closeGate: Completer<HttpClientResponse>(),
      );
      final fake = _FakeHttpClient((method, uri) async => request);
      final client = AsrHttpClient(client: fake);
      addTearDown(client.close);

      await expectLater(
        client.transcribeWav(
          Uri.parse('http://127.0.0.1:1/v1/audio/transcriptions'),
          wavBytes: _tinyWav(),
          model: 'm',
          language: 'zh',
          timeout: const Duration(milliseconds: 80),
        ),
        throwsA(_isTimeout()),
      );
      expect(request.aborted, isTrue);
    });

    test('late open request after timeout is aborted and late errors are swallowed', () async {
      final lateRequest = _FakeHttpClientRequest();
      final requestClient = _FakeHttpClient((method, uri) async {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        return lateRequest;
      });
      final client = AsrHttpClient(client: requestClient);
      addTearDown(client.close);

      final stopwatch = Stopwatch()..start();
      await expectLater(
        client.transcribeWav(
          Uri.parse('http://127.0.0.1:1/v1/audio/transcriptions'),
          wavBytes: _tinyWav(),
          model: 'm',
          language: 'zh',
          timeout: const Duration(milliseconds: 50),
        ),
        throwsA(_isTimeout()),
      );
      stopwatch.stop();
      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 500)));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(lateRequest.aborted, isTrue);
      expect(requestClient.openCalls, 1);

      final errorClient = _FakeHttpClient((method, uri) async {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        throw const SocketException('late open failure');
      });
      final errorHttp = AsrHttpClient(client: errorClient);
      addTearDown(errorHttp.close);
      await expectLater(
        errorHttp.transcribeWav(
          Uri.parse('http://127.0.0.1:1/v1/audio/transcriptions'),
          wavBytes: _tinyWav(),
          model: 'm',
          language: 'zh',
          timeout: const Duration(milliseconds: 50),
        ),
        throwsA(_isTimeout()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(errorClient.openCalls, 1);
    });
  });

  group('get retains non-2xx body results', () {
    test('get returns 404 and 500 bodies instead of throwing', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      server.healthStatus = 404;
      server.modelsStatus = 500;
      final client = AsrHttpClient();
      addTearDown(client.close);

      final notFound = await client.get(Uri.parse('${server.baseUrl}/health'));
      expect(notFound.statusCode, 404);
      expect(notFound.isSuccess, isFalse);
      expect(notFound.text, contains('"status"'));

      final failed = await client.get(Uri.parse('${server.baseUrl}/v1/models'));
      expect(failed.statusCode, 500);
      expect(failed.isSuccess, isFalse);
      expect(failed.text, contains('"object"'));
    });

    test('get body limit, timeout and default inactivity close the connection', () async {
      final tooLargeServer = await _RawHttpServer.start((
        connection,
        request,
      ) async {
        await _writeHead(connection, 200, contentLength: 1000);
        await connection.write(List<int>.filled(64, 0x20));
        await connection.closed;
      });
      addTearDown(tooLargeServer.close);
      final limitedClient = AsrHttpClient(maxResponseBytes: 16);
      addTearDown(limitedClient.close);
      await expectLater(
        limitedClient
            .get(tooLargeServer.uri('/v1/models'), timeout: const Duration(seconds: 5))
            .timeout(const Duration(seconds: 2)),
        throwsA(
          isA<AsrTransportException>().having(
            (error) => error.kind,
            'kind',
            AsrTransportFailure.http,
          ),
        ),
      );
      await tooLargeServer.connections.single.closed.timeout(
        const Duration(seconds: 1),
      );

      final silentServer = await _RawHttpServer.start((
        connection,
        request,
      ) async {
        await connection.closed;
      });
      addTearDown(silentServer.close);
      final client = AsrHttpClient();
      addTearDown(client.close);
      final stopwatch = Stopwatch()..start();
      await expectLater(
        client
            .get(silentServer.uri('/health'), timeout: const Duration(milliseconds: 300))
            .timeout(const Duration(seconds: 2)),
        throwsA(_isTimeout()),
      );
      stopwatch.stop();
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
      await silentServer.connections.single.closed.timeout(
        const Duration(seconds: 1),
      );

      final hangingServer = await _RawHttpServer.start((
        connection,
        request,
      ) async {
        await _writeHead(connection, 200, contentLength: 1000);
        await connection.writeText('{');
        await connection.closed;
      });
      addTearDown(hangingServer.close);
      final shortClient = AsrHttpClient(
        defaultInactivityTimeout: const Duration(milliseconds: 200),
      );
      addTearDown(shortClient.close);
      final inactivityWatch = Stopwatch()..start();
      await expectLater(
        shortClient
            .get(hangingServer.uri('/health'), timeout: const Duration(seconds: 5))
            .timeout(const Duration(seconds: 2)),
        throwsA(_isTimeout()),
      );
      inactivityWatch.stop();
      expect(inactivityWatch.elapsed, lessThan(const Duration(seconds: 1)));
      await hangingServer.connections.single.closed.timeout(
        const Duration(seconds: 1),
      );
    });
  });

  group('multipart streaming and Retry-After pass-through', () {
    test('512 KiB WAV with non-ASCII fields streams with exact UTF-8 length', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      final client = AsrHttpClient();
      addTearDown(client.close);
      final wav = buildWav16k(Uint8List(512 * 1024 - 44));
      const language = 'zh-CN-中文';
      const model = '测试模型';
      final endpoint = AsrEndpoint.tryParse(server.baseUrl)!;

      final text = await client.transcribeWav(
        endpoint.transcriptionsUri,
        wavBytes: wav,
        bearer: 'sk-contract-123',
        model: model,
        language: language,
        timeout: const Duration(seconds: 5),
      );

      expect(text, '默认转写');
      final upload = server.batches.single;
      expect(upload.contentLength, upload.bodyBytes.length);
      expect(upload.headers.containsKey('transfer-encoding'), isFalse);
      expect(upload.parts.map((part) => part.name).toList(), [
        'file',
        'response_format',
        'model',
        'language',
      ]);
      expect(upload.wavBytes, wav);
      expect(upload.fields['response_format'], 'json');
      expect(upload.fields['model'], model);
      expect(upload.fields['language'], language);
    });

    test('429 Retry-After is surfaced and each status sends exactly one request', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      final client = AsrHttpClient();
      addTearDown(client.close);
      final endpoint = AsrEndpoint.tryParse(server.baseUrl)!;
      final wav = _tinyWav();

      server.transcriptionStatus = 429;
      server.transcriptionRetryAfter = '1';
      await expectLater(
        client.transcribeWav(
          endpoint.transcriptionsUri,
          wavBytes: wav,
          model: 'm',
          language: 'zh',
        ),
        throwsA(
          isA<AsrTransportException>()
              .having((e) => e.kind, 'kind', AsrTransportFailure.http)
              .having((e) => e.statusCode, 'statusCode', 429)
              .having((e) => e.retryAfter, 'retryAfter', const Duration(seconds: 1))
              .having((e) => e.isRetryable, 'isRetryable', isTrue),
        ),
      );
      expect(server.transcriptionRequests, 1);

      for (final status in const [401, 403, 429, 500, 302]) {
        server.transcriptionStatus = status;
        server.transcriptionRetryAfter = null;
        server.transcriptionLocation = status == 302 ? '/redirected' : null;
        final before = server.transcriptionRequests;
        await expectLater(
          client.transcribeWav(
            endpoint.transcriptionsUri,
            wavBytes: wav,
            model: 'm',
            language: 'zh',
          ),
          throwsA(
            isA<AsrTransportException>()
                .having((e) => e.statusCode, 'statusCode', status)
                .having(
                  (e) => e.kind,
                  'kind',
                  status == 401 || status == 403
                      ? AsrTransportFailure.auth
                      : AsrTransportFailure.http,
                ),
          ),
        );
        expect(
          server.transcriptionRequests,
          before + 1,
          reason: 'transport must not retry status $status',
        );
      }
      expect(
        server.requests.where((uri) => uri.path == '/redirected'),
        isEmpty,
        reason: '302 must not be followed',
      );
    });
  });
}
