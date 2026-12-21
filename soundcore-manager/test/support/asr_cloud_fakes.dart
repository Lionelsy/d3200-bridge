// Loopback WebSocket fake for cloud ASR adapter contract tests.
//
// Binds an ephemeral port on 127.0.0.1 (never a fixed port), upgrades with
// `WebSocketTransformer`, and records the handshake query/headers plus every
// client message so tests can assert exact wire shapes without sleeping.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

class FakeCloudWsConnection {
  FakeCloudWsConnection({
    required this.index,
    required this.uri,
    required this.headers,
    required this.socket,
  });

  final int index;
  final Uri uri;
  final Map<String, List<String>> headers;
  final WebSocket socket;
  final List<Object?> messages = <Object?>[];
  final Completer<void> _closed = Completer<void>();
  final StreamController<Object?> _incoming =
      StreamController<Object?>(); // broadcasts through listen
  bool _closedFlag = false;

  void attach() {
    socket.listen(
      (data) {
        messages.add(data);
        if (!_incoming.isClosed) _incoming.add(data);
      },
      onError: (Object error) {
        if (!_incoming.isClosed) _incoming.addError(error);
      },
      onDone: () {
        _closedFlag = true;
        if (!_incoming.isClosed) _incoming.close();
        if (!_closed.isCompleted) _closed.complete();
      },
      cancelOnError: false,
    );
  }

  Stream<Object?> get incoming => _incoming.stream;

  Future<void> sendText(Object message) async {
    if (_closedFlag) return;
    socket.add(message is String ? message : jsonEncode(message));
  }

  Future<void> sendBytes(List<int> bytes) async {
    if (_closedFlag) return;
    socket.add(bytes);
  }

  Future<void> close([int code = 1000, String reason = '']) async {
    if (_closedFlag) return;
    await socket.close(code, reason);
  }

  Future<void> waitClosed() => _closed.future;
}

class FakeCloudWsServer {
  FakeCloudWsServer._(
    this._server,
    this._handler,
    this._rejectStatus,
    this._beforeUpgrade,
  );

  static Future<FakeCloudWsServer> start(
    void Function(FakeCloudWsConnection connection)? handler, {
    int? rejectStatus,
    Future<void> Function(HttpRequest request)? beforeUpgrade,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fake = FakeCloudWsServer._(
      server,
      handler,
      rejectStatus,
      beforeUpgrade,
    );
    server.listen(fake._handle, onError: (_) {});
    return fake;
  }

  final HttpServer _server;
  final void Function(FakeCloudWsConnection connection)? _handler;
  final int? _rejectStatus;
  final Future<void> Function(HttpRequest request)? _beforeUpgrade;
  final List<FakeCloudWsConnection> connections = <FakeCloudWsConnection>[];
  bool _closed = false;

  int get port => _server.port;
  String get wsBase => 'ws://127.0.0.1:$port';

  Future<void> _handle(HttpRequest request) async {
    if (_rejectStatus != null || !WebSocketTransformer.isUpgradeRequest(request)) {
      request.response.statusCode = _rejectStatus ?? HttpStatus.badRequest;
      request.response.persistentConnection = false;
      await request.response.close();
      return;
    }
    final beforeUpgrade = _beforeUpgrade;
    if (beforeUpgrade != null) await beforeUpgrade(request);
    final ws = await WebSocketTransformer.upgrade(request);
    final headers = <String, List<String>>{};
    request.headers.forEach((name, values) {
      headers[name.toLowerCase()] = List<String>.from(values);
    });
    final connection = FakeCloudWsConnection(
      index: connections.length,
      uri: request.uri,
      headers: headers,
      socket: ws,
    );
    connections.add(connection);
    connection.attach();
    _handler?.call(connection);
  }

  Future<void> waitForConnections(
    int count, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (connections.length < count) {
      if (DateTime.now().isAfter(deadline)) {
        fail(
          'timed out waiting for $count WebSocket connection(s); '
          'got ${connections.length}',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final connection in connections) {
      try {
        await connection.close();
      } catch (_) {}
    }
    await _server.close(force: true);
  }
}

Future<void> waitForCondition(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}
