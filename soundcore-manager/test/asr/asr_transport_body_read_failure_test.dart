// Regression tests for AsrHttpClient body-read error delivery.
//
// A body read failure (synchronous throw while arming the response listener,
// request already aborted before the body is read, or total deadline already
// expired before the body is read) must be delivered once through the Future
// returned by `get` / `transcribeWav`; it must not also escape as an uncaught
// zone error.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeHeaders implements HttpHeaders {
  final Map<String, List<String>> _values = <String, List<String>>{};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _values[name.toLowerCase()] = <String>[value.toString()];
  }

  @override
  List<String>? operator [](String name) => _values[name.toLowerCase()];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ThrowingResponse extends Stream<List<int>>
    implements HttpClientResponse {
  _ThrowingResponse({required this.throwInTimeout});

  final bool throwInTimeout;

  @override
  int get statusCode => 200;

  @override
  int get contentLength => -1;

  @override
  HttpHeaders get headers => _FakeHeaders();

  @override
  Stream<List<int>> timeout(
    Duration timeLimit, {
    void Function(EventSink<List<int>>)? onTimeout,
  }) {
    if (throwInTimeout) {
      throw StateError('synchronous timeout failure');
    }
    return this;
  }

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    throw StateError('synchronous listen failure');
  }

  @override
  Future<Socket> detachSocket({bool writeHeaders = true}) async =>
      throw StateError('no socket');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SilentResponse extends Stream<List<int>> implements HttpClientResponse {
  _SilentResponse({this.onStatusRead});

  final void Function()? onStatusRead;
  int _statusReads = 0;

  @override
  int get statusCode {
    _statusReads++;
    if (_statusReads == 1) onStatusRead?.call();
    return 200;
  }

  @override
  int get contentLength => -1;

  @override
  HttpHeaders get headers => _FakeHeaders();

  @override
  Stream<List<int>> timeout(
    Duration timeLimit, {
    void Function(EventSink<List<int>>)? onTimeout,
  }) => this;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return const Stream<List<int>>.empty().listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  Future<Socket> detachSocket({bool writeHeaders = true}) async =>
      throw StateError('no socket');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeRequest implements HttpClientRequest {
  _FakeRequest({required this.onClose});

  final Future<HttpClientResponse> Function() onClose;

  @override
  bool followRedirects = true;

  @override
  int contentLength = -1;

  @override
  HttpHeaders get headers => _FakeHeaders();

  @override
  void add(List<int> data) {}

  @override
  Future<void> flush() async {}

  @override
  Future<HttpClientResponse> close() => onClose();

  @override
  void abort([Object? exception, StackTrace? stackTrace]) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClient implements HttpClient {
  _FakeHttpClient(this._request);

  final HttpClientRequest _request;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async => _request;

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<({Object? error, List<Object> uncaught})> _captureGuarded(
  Future<void> Function() action,
) async {
  final uncaught = <Object>[];
  Object? error;
  await runZonedGuarded(
    () async {
      try {
        await action().timeout(const Duration(seconds: 3));
      } catch (caught) {
        error = caught;
      }
    },
    (Object zoneError, StackTrace stack) {
      uncaught.add(zoneError);
    },
  );
  // Let any error scheduled inside the guarded zone surface before asserting.
  await Future<void>.delayed(const Duration(milliseconds: 50));
  return (error: error, uncaught: uncaught);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final uri = Uri.parse('http://asr.invalid/v1/audio/transcriptions');

  test(
    'synchronous throw from response.timeout() surfaces only via the Future',
    () async {
      final request = _FakeRequest(
        onClose: () async => _ThrowingResponse(throwInTimeout: true),
      );
      final client = AsrHttpClient(client: _FakeHttpClient(request));
      addTearDown(client.close);

      final result = await _captureGuarded(() async {
        await client.get(
          Uri.parse('http://asr.invalid/health'),
          timeout: const Duration(seconds: 2),
        );
      });

      expect(
        result.error,
        isA<AsrTransportException>().having(
          (e) => e.kind,
          'kind',
          AsrTransportFailure.network,
        ),
      );
      expect(
        result.uncaught,
        isEmpty,
        reason:
            'body read failure escaped as uncaught zone error: '
            '${result.uncaught}',
      );
    },
  );

  test(
    'synchronous throw from response.listen() surfaces only via the Future',
    () async {
      final request = _FakeRequest(
        onClose: () async => _ThrowingResponse(throwInTimeout: false),
      );
      final client = AsrHttpClient(client: _FakeHttpClient(request));
      addTearDown(client.close);

      final result = await _captureGuarded(() async {
        await client.transcribeWav(
          uri,
          wavBytes: buildWav16k(Uint8List(320)),
          model: 'model',
          language: 'zh',
          timeout: const Duration(seconds: 2),
        );
      });

      expect(
        result.error,
        isA<AsrTransportException>().having(
          (e) => e.kind,
          'kind',
          AsrTransportFailure.network,
        ),
      );
      expect(
        result.uncaught,
        isEmpty,
        reason:
            'body read failure escaped as uncaught zone error: '
            '${result.uncaught}',
      );
    },
  );

  test(
    'request aborted before body read surfaces only via the Future',
    () async {
      final abort = AsrRequestAbort();
      // Abort after the response has been accepted but before the body reader
      // starts listening.
      final response = _SilentResponse(onStatusRead: abort.abort);
      final request = _FakeRequest(onClose: () async => response);
      final client = AsrHttpClient(client: _FakeHttpClient(request));
      addTearDown(client.close);

      final result = await _captureGuarded(() async {
        await client.transcribeWav(
          uri,
          wavBytes: buildWav16k(Uint8List(320)),
          model: 'model',
          language: 'zh',
          timeout: const Duration(seconds: 2),
          abort: abort,
        );
      });

      expect(result.error, isA<AsrRequestCancelledException>());
      expect(
        result.uncaught,
        isEmpty,
        reason:
            'cancellation escaped as uncaught zone error: ${result.uncaught}',
      );
    },
  );

  test(
    'request over total deadline before body read surfaces only via the Future',
    () async {
      final request = _FakeRequest(
        onClose: () {
          // Block the event loop so the close stage resolves through microtasks
          // before its timeout timer can fire, while the shared stopwatch
          // passes the total deadline.
          final busy = Stopwatch()..start();
          while (busy.elapsedMilliseconds < 60) {}
          return Future<HttpClientResponse>.value(_SilentResponse());
        },
      );
      final client = AsrHttpClient(client: _FakeHttpClient(request));
      addTearDown(client.close);

      final result = await _captureGuarded(() async {
        await client.get(
          Uri.parse('http://asr.invalid/health'),
          timeout: const Duration(milliseconds: 10),
        );
      });

      expect(
        result.error,
        isA<AsrTransportException>().having(
          (e) => e.kind,
          'kind',
          AsrTransportFailure.timeout,
        ),
      );
      expect(
        result.uncaught,
        isEmpty,
        reason:
            'body read timeout escaped as uncaught zone error: '
            '${result.uncaught}',
      );
    },
  );
}
