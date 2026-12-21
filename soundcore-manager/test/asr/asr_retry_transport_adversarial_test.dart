// Adversarial transport and retry coverage:
//   * retry policy boundaries: Retry-After cap adjacency, zero delays,
//     cancellation exceptions, non-retryable errors carrying Retry-After,
//     attempt limits and exponential delay capping;
//   * abort token idempotence and multiple waiters;
//   * HTTP cancellation races during open/flush/close and while waiting for
//     response headers, closed-client permanent failures, half-interrupted
//     bodies, inactivity timer resets on slow-but-live bodies, response size
//     boundaries, chunked responses, Retry-After date/invalid/zero headers and
//     multipart field sanitization.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/asr_fakes.dart' show FakeAsrServer, waitUntil;

// ── Minimal raw HTTP server used to control frame timing ────────────────

class _RawRequest {
  const _RawRequest({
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

class _RawConnection {
  _RawConnection(this._socket) {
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
  final Completer<_RawRequest> _request = Completer<_RawRequest>();
  final Completer<void> _closed = Completer<void>();
  bool _closedMarked = false;

  Future<_RawRequest> get request => _request.future;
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

  void _onData(Uint8List chunk) {
    if (_request.isCompleted) return;
    _buffer.addAll(chunk);
    final headerEnd = _findHeaderEnd(_buffer);
    if (headerEnd < 0) return;
    final lines = latin1.decode(_buffer.sublist(0, headerEnd)).split('\r\n');
    if (lines.isEmpty) return;
    final first = lines.first.split(' ');
    if (first.length < 2) return;
    final headers = <String, String>{};
    for (final line in lines.skip(1)) {
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      headers[line.substring(0, colon).trim().toLowerCase()] = line
          .substring(colon + 1)
          .trim();
    }
    final contentLength = int.tryParse(headers['content-length'] ?? '') ?? 0;
    final bodyStart = headerEnd + 4;
    if (_buffer.length < bodyStart + contentLength) return;
    _request.complete(
      _RawRequest(
        method: first[0],
        path: first[1],
        headers: headers,
        body: Uint8List.fromList(
          _buffer.sublist(bodyStart, bodyStart + contentLength),
        ),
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

  Future<void> writeBytes(List<int> bytes) async {
    if (isClosed) return;
    try {
      _socket.add(bytes);
      await _socket.flush();
    } catch (_) {
      _markClosed();
    }
  }

  Future<void> writeText(String text) => writeBytes(latin1.encode(text));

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
    Future<void> Function(_RawConnection connection, _RawRequest request);

class _RawServer {
  _RawServer._(this._server, this._handler) {
    _server.listen(_accept, onError: (Object _) {});
  }

  static Future<_RawServer> start(_RawHandler handler) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    return _RawServer._(server, handler);
  }

  final ServerSocket _server;
  final _RawHandler _handler;
  final List<_RawConnection> connections = <_RawConnection>[];
  final List<_RawRequest> requests = <_RawRequest>[];
  final List<Future<void>> _tasks = <Future<void>>[];

  int get port => _server.port;
  Uri uri(String path) => Uri.parse('http://127.0.0.1:$port$path');

  void _accept(Socket socket) {
    final connection = _RawConnection(socket);
    connections.add(connection);
    _tasks.add(_serve(connection));
  }

  Future<void> _serve(_RawConnection connection) async {
    try {
      final request = await connection.request;
      requests.add(request);
      await _handler(connection, request);
    } catch (_) {
      // The client may close while a simulated hang is in progress.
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
  500 => 'Internal Server Error',
  _ => 'Status',
};

Future<void> _writeHead(
  _RawConnection connection,
  int status, {
  Map<String, String> headers = const <String, String>{},
  int? contentLength,
}) async {
  final buffer = StringBuffer('HTTP/1.1 $status ${_reason(status)}\r\n');
  headers.forEach((name, value) => buffer.write('$name: $value\r\n'));
  if (contentLength != null) {
    buffer.write('Content-Length: $contentLength\r\n');
  }
  buffer.write('Connection: close\r\n\r\n');
  await connection.writeText(buffer.toString());
}

Uint8List _tinyWav() => buildWav16k(Uint8List(320));

// ── Fake HttpClient for phase-level abort races ─────────────────────────

class _FakeHeaders implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeRequest implements HttpClientRequest {
  _FakeRequest({this.flushGate, this.closeGate});

  final Completer<void>? flushGate;
  final Completer<HttpClientResponse>? closeGate;
  final Completer<void> flushStarted = Completer<void>();
  final Completer<void> closeStarted = Completer<void>();
  bool aborted = false;
  @override
  bool followRedirects = true;
  @override
  int contentLength = -1;
  final _FakeHeaders _headers = _FakeHeaders();

  @override
  HttpHeaders get headers => _headers;

  @override
  void abort([Object? exception, StackTrace? stackTrace]) {
    aborted = true;
  }

  @override
  void add(List<int> data) {}

  @override
  Future<void> flush() {
    if (!flushStarted.isCompleted) flushStarted.complete();
    return flushGate?.future ?? Future<void>.value();
  }

  @override
  Future<HttpClientResponse> close() {
    if (!closeStarted.isCompleted) closeStarted.complete();
    return closeGate?.future ?? Completer<HttpClientResponse>().future;
  }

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

Uint8List _jsonBodyOfLength(int length) {
  const prefix = '{"text":"';
  const suffix = '"}';
  final payload = 'a' * (length - prefix.length - suffix.length);
  final body = '$prefix$payload$suffix';
  final bytes = utf8.encode(body);
  expect(bytes.length, length);
  return bytes;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('retry policy adversarial boundaries', () {
    test('Retry-After just above maxRetryAfter fails once without sleeping or onRetry', () async {
      final sleeps = <Duration>[];
      var retries = 0;
      var attempts = 0;
      const error = AsrTransportException(
        AsrTransportFailure.http,
        'HTTP 429',
        statusCode: 429,
        retryAfter: Duration(seconds: 10, milliseconds: 1),
      );
      await expectLater(
        const AsrRetryPolicy(
          maxRetryAfter: Duration(seconds: 10),
        ).run<String>(
          () async {
            attempts++;
            throw error;
          },
          onRetry: (_, _, _) => retries++,
          sleep: (delay) async => sleeps.add(delay),
        ),
        throwsA(same(error)),
      );
      expect(attempts, 1);
      expect(retries, 0);
      expect(sleeps, isEmpty);
    });

    test('Retry-After zero is bounded by the policy base backoff', () async {
      final sleeps = <Duration>[];
      var attempts = 0;
      final text = await const AsrRetryPolicy().run<String>(
        () async {
          attempts++;
          if (attempts == 1) {
            throw const AsrTransportException(
              AsrTransportFailure.http,
              'HTTP 429',
              statusCode: 429,
              retryAfter: Duration.zero,
            );
          }
          return 'ok';
        },
        sleep: (delay) async => sleeps.add(delay),
      );
      expect(text, 'ok');
      expect(attempts, 2);
      expect(sleeps, [const Duration(milliseconds: 300)]);
    });

    test('a cancellation exception thrown by the attempt is not retried', () async {
      final sleeps = <Duration>[];
      var attempts = 0;
      await expectLater(
        const AsrRetryPolicy().run<String>(
          () async {
            attempts++;
            throw const AsrRequestCancelledException();
          },
          sleep: (delay) async => sleeps.add(delay),
        ),
        throwsA(isA<AsrRequestCancelledException>()),
      );
      expect(attempts, 1);
      expect(sleeps, isEmpty);
    });

    test('non-retryable errors with Retry-After still fail immediately', () async {
      final sleeps = <Duration>[];
      var attempts = 0;
      const error = AsrTransportException(
        AsrTransportFailure.auth,
        'auth',
        statusCode: 401,
        retryAfter: Duration(seconds: 1),
      );
      await expectLater(
        const AsrRetryPolicy().run<String>(
          () async {
            attempts++;
            throw error;
          },
          sleep: (delay) async => sleeps.add(delay),
        ),
        throwsA(same(error)),
      );
      expect(attempts, 1);
      expect(sleeps, isEmpty);
    });

    test('maxAttempts one and two bound the retry count exactly', () async {
      const error = AsrTransportException(
        AsrTransportFailure.http,
        'HTTP 500',
        statusCode: 500,
      );
      for (final limit in const [1, 2]) {
        final sleeps = <Duration>[];
        var attempts = 0;
        await expectLater(
          AsrRetryPolicy(
            maxAttempts: limit,
            baseDelay: const Duration(milliseconds: 1),
            maxDelay: const Duration(milliseconds: 2),
          ).run<String>(
            () async {
              attempts++;
              throw error;
            },
            sleep: (delay) async => sleeps.add(delay),
          ),
          throwsA(same(error)),
        );
        expect(attempts, limit, reason: 'maxAttempts=$limit');
        expect(sleeps, hasLength(limit - 1), reason: 'maxAttempts=$limit');
      }
    });

    test('exponential delays stay capped across many attempts', () async {
      final sleeps = <Duration>[];
      var attempts = 0;
      final text = await const AsrRetryPolicy(
        maxAttempts: 6,
        baseDelay: Duration(milliseconds: 100),
        maxDelay: Duration(milliseconds: 250),
      ).run<String>(
        () async {
          attempts++;
          if (attempts < 6) {
            throw const AsrTransportException(
              AsrTransportFailure.http,
              'HTTP 502',
              statusCode: 502,
            );
          }
          return 'done';
        },
        sleep: (delay) async => sleeps.add(delay),
      );
      expect(text, 'done');
      expect(attempts, 6);
      expect(sleeps, const [
        Duration(milliseconds: 100),
        Duration(milliseconds: 200),
        Duration(milliseconds: 250),
        Duration(milliseconds: 250),
        Duration(milliseconds: 250),
      ]);
    });

    test('shouldStop flipped inside the attempt prevents another call', () async {
      final sleeps = <Duration>[];
      var attempts = 0;
      var stopped = false;
      await expectLater(
        const AsrRetryPolicy(
          baseDelay: Duration(milliseconds: 1),
          maxDelay: Duration(milliseconds: 2),
        ).run<String>(
          () async {
            attempts++;
            stopped = true;
            throw const AsrTransportException(
              AsrTransportFailure.http,
              'HTTP 500',
              statusCode: 500,
            );
          },
          shouldStop: () => stopped,
          sleep: (delay) async => sleeps.add(delay),
        ),
        throwsA(isA<AsrRequestCancelledException>()),
      );
      expect(attempts, 1);
    });
  });

  group('abort token semantics', () {
    test('abort is idempotent and wakes every waiter', () async {
      final abort = AsrRequestAbort();
      expect(abort.isAborted, isFalse);
      var first = false;
      var second = false;
      unawaited(abort.whenAborted.then((_) => first = true));
      unawaited(abort.whenAborted.then((_) => second = true));
      await Future<void>.delayed(Duration.zero);
      expect(first, isFalse);
      expect(second, isFalse);

      abort.abort();
      abort.abort();
      expect(abort.isAborted, isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(first, isTrue);
      expect(second, isTrue);
      await abort.whenAborted.timeout(const Duration(seconds: 1));
    });
  });

  group('client cancellation and failure edges', () {
    test('abort while opening returns promptly and aborts the late request', () async {
      final openGate = Completer<HttpClientRequest>();
      final openEntered = Completer<void>();
      final lateRequest = _FakeRequest();
      final fake = _FakeHttpClient((method, uri) {
        if (!openEntered.isCompleted) openEntered.complete();
        return openGate.future;
      });
      final client = AsrHttpClient(client: fake);
      addTearDown(client.close);
      final abort = AsrRequestAbort();
      final future = client.transcribeWav(
        Uri.parse('http://127.0.0.1:1/v1/audio/transcriptions'),
        wavBytes: _tinyWav(),
        model: 'm',
        language: 'zh',
        timeout: const Duration(seconds: 5),
        abort: abort,
      );
      await openEntered.future.timeout(const Duration(seconds: 1));

      final stopwatch = Stopwatch()..start();
      abort.abort();
      await expectLater(
        future.timeout(const Duration(seconds: 1)),
        throwsA(isA<AsrRequestCancelledException>()),
      );
      stopwatch.stop();
      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 500)));

      openGate.complete(lateRequest);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        lateRequest.aborted,
        isTrue,
        reason: 'a request arriving after cancellation must be aborted',
      );
    });

    test('abort while flushing aborts the request and swallows late errors', () async {
      final flushGate = Completer<void>();
      final request = _FakeRequest(flushGate: flushGate);
      final fake = _FakeHttpClient((method, uri) async => request);
      final client = AsrHttpClient(client: fake);
      addTearDown(client.close);
      final abort = AsrRequestAbort();
      final future = client.transcribeWav(
        Uri.parse('http://127.0.0.1:1/v1/audio/transcriptions'),
        wavBytes: _tinyWav(),
        model: 'm',
        language: 'zh',
        timeout: const Duration(seconds: 5),
        abort: abort,
      );
      await request.flushStarted.future.timeout(const Duration(seconds: 1));

      final stopwatch = Stopwatch()..start();
      abort.abort();
      await expectLater(
        future.timeout(const Duration(seconds: 1)),
        throwsA(isA<AsrRequestCancelledException>()),
      );
      stopwatch.stop();
      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 500)));
      expect(request.aborted, isTrue);

      flushGate.completeError(StateError('late flush failure'));
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });

    test('abort while waiting for response headers aborts the request', () async {
      final closeGate = Completer<HttpClientResponse>();
      final request = _FakeRequest(closeGate: closeGate);
      final fake = _FakeHttpClient((method, uri) async => request);
      final client = AsrHttpClient(client: fake);
      addTearDown(client.close);
      final abort = AsrRequestAbort();
      final future = client.transcribeWav(
        Uri.parse('http://127.0.0.1:1/v1/audio/transcriptions'),
        wavBytes: _tinyWav(),
        model: 'm',
        language: 'zh',
        timeout: const Duration(seconds: 5),
        abort: abort,
      );
      await request.closeStarted.future.timeout(const Duration(seconds: 1));

      final stopwatch = Stopwatch()..start();
      abort.abort();
      await expectLater(
        future.timeout(const Duration(seconds: 1)),
        throwsA(isA<AsrRequestCancelledException>()),
      );
      stopwatch.stop();
      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 500)));
      expect(request.aborted, isTrue);

      closeGate.completeError(StateError('late close failure'));
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });

    test('a closed client fails permanently without opening a connection', () async {
      final fake = _FakeHttpClient((method, uri) async {
        throw StateError('openUrl must not be called after close');
      });
      final client = AsrHttpClient(client: fake);
      client.close();

      try {
        await client
            .transcribeWav(
              Uri.parse('http://127.0.0.1:1/v1/audio/transcriptions'),
              wavBytes: _tinyWav(),
              model: 'm',
              language: 'zh',
              timeout: const Duration(seconds: 1),
            )
            .timeout(const Duration(seconds: 1));
        fail('expected a permanent network exception');
      } on AsrTransportException catch (error) {
        expect(error.kind, AsrTransportFailure.network);
        expect(error.permanent, isTrue);
        expect(error.isRetryable, isFalse);
      }
      expect(fake.openCalls, 0);

      try {
        await client
            .get(
              Uri.parse('http://127.0.0.1:1/health'),
              timeout: const Duration(seconds: 1),
            )
            .timeout(const Duration(seconds: 1));
        fail('expected a permanent network exception');
      } on AsrTransportException catch (error) {
        expect(error.kind, AsrTransportFailure.network);
        expect(error.permanent, isTrue);
        expect(error.isRetryable, isFalse);
      }
      expect(fake.openCalls, 0);
    });
  });

  group('loopback response timing edges', () {
    test('abort while waiting for response headers closes the socket promptly', () async {
      final server = await _RawServer.start((connection, request) async {
        await connection.closed;
      });
      addTearDown(server.close);
      final client = AsrHttpClient();
      addTearDown(client.close);
      final abort = AsrRequestAbort();

      final future = client.transcribeWav(
        server.uri('/v1/audio/transcriptions'),
        wavBytes: _tinyWav(),
        model: 'm',
        language: 'zh',
        timeout: const Duration(seconds: 5),
        inactivityTimeout: const Duration(seconds: 5),
        abort: abort,
      );
      await waitUntil(
        () => server.requests.isNotEmpty,
        timeout: const Duration(seconds: 2),
        reason: 'request reached the server',
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));

      final stopwatch = Stopwatch()..start();
      abort.abort();
      await expectLater(
        future.timeout(const Duration(seconds: 2)),
        throwsA(isA<AsrRequestCancelledException>()),
      );
      stopwatch.stop();
      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 500)));
      await server.connections.single.closed.timeout(
        const Duration(seconds: 1),
      );
    });

    test('slow but live body resets the inactivity timer on each event', () async {
      final body = utf8.encode('{"text":"ok"}');
      final server = await _RawServer.start((connection, request) async {
        await _writeHead(
          connection,
          200,
          headers: const <String, String>{'Content-Type': 'application/json'},
          contentLength: body.length,
        );
        for (var offset = 0; offset < body.length; offset += 4) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          final end = offset + 4 > body.length ? body.length : offset + 4;
          await connection.writeBytes(body.sublist(offset, end));
        }
      });
      addTearDown(server.close);
      final client = AsrHttpClient();
      addTearDown(client.close);

      final stopwatch = Stopwatch()..start();
      final text = await client
          .transcribeWav(
            server.uri('/v1/audio/transcriptions'),
            wavBytes: _tinyWav(),
            model: 'm',
            language: 'zh',
            timeout: const Duration(seconds: 3),
            inactivityTimeout: const Duration(milliseconds: 250),
          )
          .timeout(const Duration(seconds: 2));
      stopwatch.stop();

      expect(text, 'ok');
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('connection dropped mid-body maps to a retryable network error without body leak', () async {
      final server = await _RawServer.start((connection, request) async {
        await _writeHead(
          connection,
          200,
          headers: const <String, String>{'Content-Type': 'application/json'},
          contentLength: 1000,
        );
        await connection.writeText('{"text":"partial');
        await Future<void>.delayed(const Duration(milliseconds: 20));
        connection.destroy();
      });
      addTearDown(server.close);
      final client = AsrHttpClient();
      addTearDown(client.close);

      try {
        final text = await client
            .transcribeWav(
              server.uri('/v1/audio/transcriptions'),
              wavBytes: _tinyWav(),
              model: 'm',
              language: 'zh',
              timeout: const Duration(seconds: 5),
              inactivityTimeout: const Duration(seconds: 5),
            )
            .timeout(const Duration(seconds: 2));
        fail('expected a transport exception, got "$text"');
      } on AsrTransportException catch (error) {
        expect(error.kind, AsrTransportFailure.network);
        expect(error.isRetryable, isTrue);
        expect(error.message, isNot(contains('partial')));
      }
    });

    test('response body size boundary: exact limit succeeds, one byte more fails and closes', () async {
      var body = _jsonBodyOfLength(64);
      final server = await _RawServer.start((connection, request) async {
        final bytes = body;
        await _writeHead(
          connection,
          200,
          headers: const <String, String>{'Content-Type': 'application/json'},
          contentLength: bytes.length,
        );
        await connection.writeBytes(bytes);
      });
      addTearDown(server.close);
      final client = AsrHttpClient(maxResponseBytes: 64);
      addTearDown(client.close);

      final text = await client.transcribeWav(
        server.uri('/v1/audio/transcriptions'),
        wavBytes: _tinyWav(),
        model: 'm',
        language: 'zh',
        timeout: const Duration(seconds: 5),
        inactivityTimeout: const Duration(seconds: 5),
      );
      expect(text, 'a' * 53);

      body = _jsonBodyOfLength(65);
      await expectLater(
        client
            .transcribeWav(
              server.uri('/v1/audio/transcriptions'),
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
      await waitUntil(
        () => server.connections.length >= 2,
        timeout: const Duration(seconds: 1),
        reason: 'second request accepted',
      );
      await server.connections[1].closed.timeout(const Duration(seconds: 1));
    });

    test('chunked response body is assembled from split events', () async {
      final server = await _RawServer.start((connection, request) async {
        await connection.writeText(
          'HTTP/1.1 200 OK\r\n'
          'Content-Type: application/json\r\n'
          'Transfer-Encoding: chunked\r\n'
          'Connection: close\r\n\r\n',
        );
        for (final piece in const ['{"te', 'xt":"ch', 'unked"}']) {
          await connection.writeText('${piece.length.toRadixString(16)}\r\n');
          await connection.writeText(piece);
          await connection.writeText('\r\n');
        }
        await connection.writeText('0\r\n\r\n');
      });
      addTearDown(server.close);
      final client = AsrHttpClient();
      addTearDown(client.close);

      final text = await client.transcribeWav(
        server.uri('/v1/audio/transcriptions'),
        wavBytes: _tinyWav(),
        model: 'm',
        language: 'zh',
        timeout: const Duration(seconds: 5),
        inactivityTimeout: const Duration(seconds: 5),
      );
      expect(text, 'chunked');
    });
  });

  group('header and multipart edges', () {
    test('Retry-After HTTP-date, invalid and zero values are classified', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      final client = AsrHttpClient();
      addTearDown(client.close);
      final endpoint = AsrEndpoint.tryParse(server.baseUrl)!;
      server.transcriptionStatus = 429;

      final futureDate = DateTime.now()
          .toUtc()
          .add(const Duration(seconds: 30));
      server.transcriptionRetryAfter = HttpDate.format(futureDate);
      await expectLater(
        client.transcribeWav(
          endpoint.transcriptionsUri,
          wavBytes: _tinyWav(),
          model: 'm',
          language: 'zh',
          timeout: const Duration(seconds: 5),
        ),
        throwsA(
          isA<AsrTransportException>()
              .having((e) => e.statusCode, 'statusCode', 429)
              .having((e) => e.isRetryable, 'isRetryable', isTrue)
              .having(
                (e) => e.retryAfter,
                'retryAfter',
                allOf(
                  greaterThanOrEqualTo(const Duration(seconds: 25)),
                  lessThanOrEqualTo(const Duration(seconds: 35)),
                ),
              ),
        ),
      );

      server.transcriptionRetryAfter = '0';
      await expectLater(
        client.transcribeWav(
          endpoint.transcriptionsUri,
          wavBytes: _tinyWav(),
          model: 'm',
          language: 'zh',
          timeout: const Duration(seconds: 5),
        ),
        throwsA(
          isA<AsrTransportException>().having(
            (e) => e.retryAfter,
            'retryAfter',
            Duration.zero,
          ),
        ),
      );

      server.transcriptionRetryAfter = 'not-a-delay';
      await expectLater(
        client.transcribeWav(
          endpoint.transcriptionsUri,
          wavBytes: _tinyWav(),
          model: 'm',
          language: 'zh',
          timeout: const Duration(seconds: 5),
        ),
        throwsA(
          isA<AsrTransportException>()
              .having((e) => e.statusCode, 'statusCode', 429)
              .having((e) => e.retryAfter, 'retryAfter', isNull)
              .having((e) => e.isRetryable, 'isRetryable', isTrue),
        ),
      );
      expect(server.transcriptionRequests, 3);
    });

    test('multipart field newlines are sanitized and cannot inject headers or parts', () async {
      final server = await FakeAsrServer.start();
      addTearDown(server.close);
      final client = AsrHttpClient();
      addTearDown(client.close);
      final endpoint = AsrEndpoint.tryParse(server.baseUrl)!;

      final text = await client.transcribeWav(
        endpoint.transcriptionsUri,
        wavBytes: _tinyWav(),
        model: 'model\r\nX-Injected: 1',
        language: 'zh\n--evil',
        timeout: const Duration(seconds: 5),
      );

      expect(text, '默认转写');
      final upload = server.batches.single;
      expect(upload.parts, hasLength(4));
      expect(upload.fields['model'], isNotNull);
      expect(upload.fields['model']!, isNot(contains('\r')));
      expect(upload.fields['model']!, isNot(contains('\n')));
      expect(upload.fields['language'], isNotNull);
      expect(upload.fields['language']!, isNot(contains('\r')));
      expect(upload.fields['language']!, isNot(contains('\n')));
      expect(upload.headers.containsKey('x-injected'), isFalse);
    });
  });
}
