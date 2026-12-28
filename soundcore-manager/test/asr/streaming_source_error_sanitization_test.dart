// Streaming source failures must never surface raw I/O details.
//
// Source and decode failures raised by AsrStreamingBody.open()/next() are
// wrapped as permanent network transport errors carrying no path, URL or
// credential, so runners map them to localized failure text and sendWithRetry
// does not retry a deterministic source failure. The new API tests cover
// LocalTranscriptionFailure; these cases cover other errors that a real file
// source can throw (FileSystemException on a permission or I/O error) and any
// unexpected source error.
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/asr_fakes.dart';

const String _querySecret = 'secret-query-xyz';
const String _headerSecret = 'Bearer sk-secret-abc';

AsrBatchRequest _request(AsrStreamingBody body, Uri uri) => AsrBatchRequest(
  method: 'POST',
  uri: uri,
  headers: const <String, String>{
    'Authorization': _headerSecret,
    'X-D3200-Priority': 'offline',
  },
  contentType: 'multipart/form-data; boundary=----sanitized',
  bodyBytes: Uint8List(0),
  streamingBody: body,
);

Future<Object?> _sendExpectingError(
  AsrHttpClient client,
  AsrStreamingBody body,
  Uri uri,
) async {
  try {
    await client.send(
      _request(body, uri),
      timeout: const Duration(seconds: 5),
    );
  } catch (error) {
    return error;
  }
  return null;
}

class _FailingOpenBody implements AsrStreamingBody {
  _FailingOpenBody({required this.contentLength, required this.error});

  @override
  final int contentLength;
  final Object error;
  int opens = 0;

  @override
  Future<AsrStreamingBodyAttempt> open() async {
    opens++;
    throw error;
  }
}

class _FailingNextAttempt implements AsrStreamingBodyAttempt {
  _FailingNextAttempt(this._body);

  final _FailingNextBody _body;
  int calls = 0;

  @override
  Future<List<int>?> next() async {
    calls++;
    if (calls == 1) return Uint8List(8);
    throw _body.error;
  }

  @override
  Future<void> close() async {}
}

class _FailingNextBody implements AsrStreamingBody {
  _FailingNextBody({required this.contentLength, required this.error});

  @override
  final int contentLength;
  final Object error;
  int opens = 0;

  @override
  Future<AsrStreamingBodyAttempt> open() async {
    opens++;
    return _FailingNextAttempt(this);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('FileSystemException from a streaming source is permanent and path-free', () async {
    final sourcePath = p.join(
      Directory.systemTemp.path,
      'private_source_name.wav',
    );
    final error = FileSystemException(
      'Cannot open file',
      sourcePath,
      const OSError('Permission denied', 13),
    );
    final client = AsrHttpClient();
    addTearDown(client.close);
    final uri = Uri.parse('http://127.0.0.1:9/inference?token=$_querySecret');

    final body = _FailingOpenBody(contentLength: 1024, error: error);
    final caught = await _sendExpectingError(client, body, uri);
    expect(caught, isA<AsrTransportException>());
    final failure = caught as AsrTransportException;
    expect(failure.kind, AsrTransportFailure.network);
    expect(failure.permanent, isTrue);
    expect(failure.isRetryable, isFalse);
    expect(failure.message.trim(), isNotEmpty);
    expect(failure.message, isNot(contains(sourcePath)));
    expect(failure.message, isNot(contains('private_source_name')));
    expect(failure.message, isNot(contains(_querySecret)));
    expect(failure.message, isNot(contains('sk-secret-abc')));
    expect(failure.message, isNot(contains('127.0.0.1')));

    final retryBody = _FailingOpenBody(contentLength: 1024, error: error);
    Object? retried;
    try {
      await client.sendWithRetry(
        _request(retryBody, uri),
        policy: const AsrRetryPolicy(
          maxAttempts: 3,
          baseDelay: Duration(milliseconds: 1),
        ),
        timeout: const Duration(seconds: 5),
      );
    } catch (retryError) {
      retried = retryError;
    }
    expect(retried, isA<AsrTransportException>());
    final retryFailure = retried as AsrTransportException;
    expect(retryFailure.permanent, isTrue);
    expect(retryBody.opens, 1, reason: 'permanent source failures are not retried');
    expect(retryFailure.message, isNot(contains(sourcePath)));
  });

  test('unexpected source errors are wrapped as permanent network failures', () async {
    final server = await FakeAsrServer.start();
    addTearDown(server.close);
    final client = AsrHttpClient();
    addTearDown(client.close);
    final uri = Uri.parse('${server.baseUrl}/inference?token=$_querySecret');
    final body = _FailingNextBody(
      contentLength: 1024,
      error: StateError('unexpected source state'),
    );

    final caught = await _sendExpectingError(client, body, uri);
    expect(caught, isA<AsrTransportException>());
    final failure = caught as AsrTransportException;
    expect(failure.kind, AsrTransportFailure.network);
    expect(failure.permanent, isTrue);
    expect(failure.isRetryable, isFalse);
    expect(failure.message.trim(), isNotEmpty);
    expect(failure.message, isNot(contains(_querySecret)));
    expect(failure.message, isNot(contains('sk-secret-abc')));
    expect(failure.message, isNot(contains('127.0.0.1')));

    final retryBody = _FailingNextBody(
      contentLength: 1024,
      error: StateError('unexpected source state'),
    );
    Object? retried;
    try {
      await client.sendWithRetry(
        _request(retryBody, uri),
        policy: const AsrRetryPolicy(
          maxAttempts: 3,
          baseDelay: Duration(milliseconds: 1),
        ),
        timeout: const Duration(seconds: 5),
      );
    } catch (retryError) {
      retried = retryError;
    }
    expect(retried, isA<AsrTransportException>());
    expect((retried as AsrTransportException).permanent, isTrue);
    expect(retryBody.opens, 1);
  });
}
