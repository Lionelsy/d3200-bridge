// Regression tests for the ASR transport response-body error delivery.
//
// A response-body failure that happens before the body reader can attach a
// listener — the request is already aborted, the shared deadline has already
// elapsed, or response.timeout()/listen() throws synchronously — must be
// delivered only through the returned Future (and classified as before),
// leaving no uncaught zone error.

import 'dart:async';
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
    this.onStatusRead,
    this.throwOnTimeout = false,
    this.throwOnListen = false,
    Stream<List<int>>? body,
  }) : _body = body ?? const Stream<List<int>>.empty();

  final void Function()? onStatusRead;
  final bool throwOnTimeout;
  final bool throwOnListen;
  final Stream<List<int>> _body;
  final _FakeHeaders _headers = _FakeHeaders();

  @override
  HttpHeaders get headers => _headers;

  @override
  int get statusCode {
    onStatusRead?.call();
    return 200;
  }

  @override
  int get contentLength => -1;

  @override
  Stream<List<int>> timeout(
    Duration timeLimit, {
    void Function(EventSink<List<int>>)? onTimeout,
  }) {
    if (throwOnTimeout) {
      throw StateError('synchronous timeout failure');
    }
    if (throwOnListen) {
      // Return this stream so `.listen(...)` reaches the throwing override
      // below instead of a plain timed wrapper stream.
      return this;
    }
    return _body.timeout(timeLimit, onTimeout: onTimeout);
  }

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    if (throwOnListen) {
      throw StateError('synchronous listen failure');
    }
    return _body.listen(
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
  _FakeRequest(this._onClose);

  final Future<HttpClientResponse> Function() _onClose;
  final _FakeHeaders _headers = _FakeHeaders();

  @override
  bool followRedirects = true;

  @override
  int contentLength = -1;

  @override
  HttpHeaders get headers => _headers;

  @override
  void add(List<int> data) {}

  @override
  Future<void> flush() async {}

  @override
  Future<HttpClientResponse> close() => _onClose();

  @override
  void abort([Object? exception, StackTrace? stackTrace]) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClient implements HttpClient {
  _FakeHttpClient(this._request);

  final _FakeRequest _request;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async => _request;

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

AsrHttpClient _clientWith(_FakeRequest request) =>
    AsrHttpClient(client: _FakeHttpClient(request));

final Uri _uploadUri = Uri.parse('http://127.0.0.1:9/v1/audio/transcriptions');

Future<String> _transcribe(
  AsrHttpClient client, {
  AsrRequestAbort? abort,
  Duration timeout = const Duration(seconds: 2),
}) => client
    .transcribeWav(
      _uploadUri,
      wavBytes: buildWav16k(Uint8List(320)),
      model: 'model',
      language: 'zh',
      timeout: timeout,
      abort: abort,
    )
    .timeout(const Duration(seconds: 3));

Future<({List<Object> uncaught, Object? caught})> _captureGuarded(
  Future<void> Function() body,
) async {
  final uncaught = <Object>[];
  Object? caught;
  await runZonedGuarded(() async {
    try {
      await body();
    } catch (error) {
      caught = error;
    }
    // Give any deferred error delivery a chance to surface while the guarded
    // zone is still active.
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }, (Object error, StackTrace stack) {
    uncaught.add(error);
  });
  return (uncaught: uncaught, caught: caught);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'a synchronous listen failure reaches the caller only through the returned Future',
    () async {
      final request = _FakeRequest(
        () => Future.value(_FakeResponse(throwOnListen: true)),
      );
      final result = await _captureGuarded(() async {
        await _transcribe(_clientWith(request));
      });

      expect(
        result.caught,
        isA<AsrTransportException>()
            .having((e) => e.kind, 'kind', AsrTransportFailure.network)
            .having((e) => e.message, 'message', contains('响应读取失败')),
      );
      expect(
        result.uncaught,
        isEmpty,
        reason: 'error escaped as an uncaught zone error: ${result.uncaught}',
      );
    },
  );

  test(
    'a synchronous timeout setup failure reaches the caller only through the returned Future',
    () async {
      final request = _FakeRequest(
        () => Future.value(_FakeResponse(throwOnTimeout: true)),
      );
      final result = await _captureGuarded(() async {
        await _transcribe(_clientWith(request));
      });

      expect(
        result.caught,
        isA<AsrTransportException>()
            .having((e) => e.kind, 'kind', AsrTransportFailure.network)
            .having((e) => e.message, 'message', contains('响应读取失败')),
      );
      expect(
        result.uncaught,
        isEmpty,
        reason: 'error escaped as an uncaught zone error: ${result.uncaught}',
      );
    },
  );

  test(
    'an already-expired total deadline reports timeout only through the returned Future',
    () async {
      final request = _FakeRequest(() {
        // Block past the shared deadline before handing back the response so
        // _readBody starts with no time remaining, while the stage timer cannot
        // fire because the event loop is blocked synchronously.
        sleep(const Duration(milliseconds: 120));
        return Future.value(_FakeResponse());
      });
      final result = await _captureGuarded(() async {
        await _clientWith(request)
            .get(
              Uri.parse('http://127.0.0.1:9/health'),
              timeout: const Duration(milliseconds: 40),
            )
            .timeout(const Duration(seconds: 3));
      });

      expect(
        result.caught,
        isA<AsrTransportException>()
            .having((e) => e.kind, 'kind', AsrTransportFailure.timeout)
            .having((e) => e.message, 'message', contains('响应读取超时')),
      );
      expect(
        result.uncaught,
        isEmpty,
        reason: 'error escaped as an uncaught zone error: ${result.uncaught}',
      );
    },
  );

  test(
    'an abort requested after the response arrives fails only through the returned Future',
    () async {
      final abort = AsrRequestAbort();
      final response = _FakeResponse(onStatusRead: abort.abort);
      final request = _FakeRequest(() => Future.value(response));
      final result = await _captureGuarded(() async {
        await _transcribe(_clientWith(request), abort: abort);
      });

      expect(result.caught, isA<AsrRequestCancelledException>());
      expect(
        result.uncaught,
        isEmpty,
        reason: 'error escaped as an uncaught zone error: ${result.uncaught}',
      );
    },
  );
}
