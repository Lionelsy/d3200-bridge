// ASR 客户端测试的共享假件（只服务测试，不进 lib/）。
//
// 三层替身：
//   * [FakePcmTap]     —— 127.0.0.1 上的假 PcmTap（真实 TCP，测试自己推送 PCM）；
//   * [FakeAsrServer]  —— 假「OpenAI 兼容」ASR 服务：/health、/v1/models、
//                          multipart /v1/audio/transcriptions、WS /v1/stream；
//   * [RecordingHttpClient] —— 注入式失败/记录用 HTTP 客户端（超时、网络不可达）。
//
// 断言原则：不 sleep 赌时序。等待一律是「条件 + 截止时间」（[waitUntil]）或
// 事件流 firstWhere；传输层的超时/重连时长由被测代码的注入参数控制。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:flutter_test/flutter_test.dart';

/// Waits for [condition] without assuming *when* it becomes true.
///
/// This is a condition wait, not a fixed sleep: the loop yields to the event
/// loop (2 ms) and fails with [reason] only after [timeout].
Future<void> waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
  String? reason,
}) async {
  if (condition()) return;
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

/// PCM16 LE mono helper: [milliseconds] of near-silence with a small ramp.
///
/// The ASR service never interprets the samples (stream mode forwards them,
/// batch mode downsamples), so the content only needs a stable byte length.
Uint8List pcm16(int milliseconds, {int sampleRate = 48000, int amplitude = 0}) {
  final samples = sampleRate * milliseconds ~/ 1000;
  final bytes = Uint8List(samples * 2);
  final view = ByteData.sublistView(bytes);
  for (var i = 0; i < samples; i++) {
    final value = amplitude == 0 ? 0 : ((i % 32) - 16) * amplitude;
    view.setInt16(i * 2, value, Endian.little);
  }
  return bytes;
}

/// One accepted PcmTap client connection (a fake audio source).
class FakePcmTap {
  FakePcmTap._(this._server) {
    _server.listen(_accept);
  }

  static Future<FakePcmTap> start() async =>
      FakePcmTap._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  final ServerSocket _server;
  final List<Socket> _clients = <Socket>[];
  int _accepted = 0;

  int get port => _server.port;
  int get clientCount => _clients.length;

  /// Monotonic accept count (a reconnect increases it even when the previous
  /// socket is already gone).
  int get acceptedCount => _accepted;

  void _accept(Socket socket) {
    _accepted++;
    _clients.add(socket);
    socket.setOption(SocketOption.tcpNoDelay, true);
    // The ASR session only reads; drain anything the peer might send so the
    // socket never back-pressures the test.
    socket.listen(
      (_) {},
      onError: (_) {},
      onDone: () {
        _clients.remove(socket);
      },
      cancelOnError: false,
    );
    unawaited(
      socket.done.then((_) => _clients.remove(socket), onError: (Object _) {}),
    );
  }

  Future<void> waitForClients(
    int count, {
    Duration timeout = const Duration(seconds: 5),
  }) {
    return waitUntil(
      () => _clients.length >= count,
      timeout: timeout,
      reason: 'PcmTap client #$count',
    );
  }

  /// Pushes [bytes] to every connected client and waits for the kernel buffer
  /// to accept them.
  Future<void> write(List<int> bytes) async {
    final targets = _clients.toList(growable: false);
    for (final client in targets) {
      try {
        client.add(bytes);
      } catch (_) {
        // The session destroys its socket at stop; a late write is harmless.
      }
    }
    for (final client in targets) {
      try {
        await client.flush();
      } catch (_) {
        // Same as above.
      }
    }
  }

  Future<void> close() async {
    for (final client in _clients.toList(growable: false)) {
      try {
        client.destroy();
      } catch (_) {}
    }
    _clients.clear();
    await _server.close();
  }

  /// Deterministic barrier proving the session consumed every byte written so
  /// far.
  ///
  /// The fake tap half-closes each connection (FIN queued *after* the PCM).
  /// TCP orders bytes before the FIN, and the session's socket stream delivers
  /// `_onAudioData` before `onDone`, so once the session's automatic reconnect
  /// is accepted, the PCM is guaranteed to be in its buffer. This removes any
  /// "sleep and hope the reader caught up" from the batch tests.
  Future<void> drainAndWaitForReconnect({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final target = _accepted + 1;
    for (final client in _clients.toList(growable: false)) {
      try {
        await client.close();
      } catch (_) {}
    }
    _clients.clear();
    await waitUntil(
      () => _accepted >= target,
      timeout: timeout,
      reason: 'PcmTap reconnect after FIN（证明尾字节已被会话读取）',
    );
  }
}

/// Parsed RIFF/WAVE header, enough to pin the batch audio contract.
class WavProbe {
  const WavProbe({
    required this.riff,
    required this.wave,
    required this.channels,
    required this.sampleRate,
    required this.bitsPerSample,
    required this.byteRate,
    required this.blockAlign,
    required this.dataLength,
    required this.payloadLength,
  });

  final String riff;
  final String wave;
  final int channels;
  final int sampleRate;
  final int bitsPerSample;
  final int byteRate;
  final int blockAlign;
  final int dataLength;
  final int payloadLength;

  int get sampleCount => dataLength ~/ (channels * (bitsPerSample ~/ 8));

  Duration get duration =>
      Duration(microseconds: sampleCount * 1000000 ~/ sampleRate);

  static WavProbe? tryParse(Uint8List bytes) {
    if (bytes.length < 44) return null;
    final view = ByteData.sublistView(bytes);
    String ascii(int offset, int length) =>
        String.fromCharCodes(bytes.sublist(offset, offset + length));
    return WavProbe(
      riff: ascii(0, 4),
      wave: ascii(8, 4),
      channels: view.getUint16(22, Endian.little),
      sampleRate: view.getUint32(24, Endian.little),
      byteRate: view.getUint32(28, Endian.little),
      blockAlign: view.getUint16(32, Endian.little),
      bitsPerSample: view.getUint16(34, Endian.little),
      // 'data' must directly follow the fmt chunk in buildWav16k.
      dataLength: view.getUint32(40, Endian.little),
      payloadLength: bytes.length - 44,
    );
  }
}

/// One multipart/form-data part in wire order.
class FakeMultipartPart {
  const FakeMultipartPart({
    required this.name,
    this.filename,
    this.contentType,
    required this.headers,
    required this.body,
  });

  /// `Content-Disposition: form-data; name="…"` value.
  final String name;
  final String? filename;
  final String? contentType;

  /// Raw part headers (lower-cased names), excluding the blank separator line.
  final Map<String, String> headers;

  /// Part body bytes (WAV payload for the `file` part).
  final Uint8List body;
}

/// One multipart batch upload as received by [FakeAsrServer].
class FakeBatchUpload {
  FakeBatchUpload({
    required this.index,
    required this.method,
    required this.uri,
    required this.contentType,
    required this.contentLength,
    required this.authorization,
    required this.headers,
    required this.bodyBytes,
    required this.parts,
    required this.fields,
    required this.wavBytes,
  });

  final int index;
  final String method;
  final Uri uri;
  final String contentType;
  final int contentLength;
  final String? authorization;

  /// Raw request headers (lower-cased names, values in wire order).
  final Map<String, List<String>> headers;

  /// Exact multipart body the client put on the wire.
  final Uint8List bodyBytes;

  /// Parts in wire order (the contract fixes file → response_format → …).
  final List<FakeMultipartPart> parts;

  final Map<String, String> fields;
  final Uint8List wavBytes;

  WavProbe? get wav => WavProbe.tryParse(wavBytes);

  bool get hasFilePart => wav != null;

  /// Full `Content-Type` header including parameters. [contentType] is Dart's
  /// parsed media type (`multipart/form-data`), which drops the boundary.
  String get rawContentType => headers['content-type']?.single ?? contentType;

  /// Boundary from the raw `Content-Type`, without surrounding quotes.
  String? get boundary {
    final match = RegExp(
      r'boundary="?([^";]+)"?',
      caseSensitive: false,
    ).firstMatch(rawContentType);
    return match?.group(1);
  }

  @override
  String toString() =>
      'FakeBatchUpload(#$index, ${wavBytes.length} bytes, $fields)';
}

/// Server side of one `/v1/stream` WebSocket session.
class FakeStreamSession {
  FakeStreamSession._(
    this._ws,
    this.index,
    this.uri,
    this.authorization,
    this.headers,
  ) {
    _ws.listen(
      _onData,
      onError: (Object _) {},
      onDone: () {
        closed = true;
      },
      cancelOnError: false,
    );
  }

  final WebSocket _ws;
  final int index;
  final Uri uri;

  /// `Authorization` header of the handshake (Bearer contract).
  final String? authorization;

  /// Raw handshake headers (lower-cased names, values in wire order).
  final Map<String, List<String>> headers;

  /// Ordered protocol log: `start:<token>`, `bytes:<n>`, `stop:<token>`,
  /// plus test-visible markers.
  final List<String> log = <String>[];

  /// Parsed client → server JSON messages.
  final List<Map<String, dynamic>> messages = <Map<String, dynamic>>[];

  int? startToken;
  int? startFileId;
  int receivedBytes = 0;
  int? bytesAtStop;
  bool closed = false;
  bool readySent = false;

  /// Resolves when the client's `{type:start}` arrives.
  final Completer<void> started = Completer<void>();

  /// Resolves when the client's `{type:stop}` arrives.
  final Completer<void> stopped = Completer<void>();

  FakeAsrServer? _server;

  bool get isOpen => !closed;

  void _onData(Object? data) {
    if (data is String) {
      Map<String, dynamic> decoded;
      try {
        final parsed = jsonDecode(data);
        if (parsed is! Map<String, dynamic>) return;
        decoded = parsed;
      } catch (_) {
        return;
      }
      messages.add(decoded);
      switch (decoded['type']) {
        case 'start':
          startToken = decoded['token'] as int?;
          startFileId = decoded['fileId'] as int?;
          log.add('start:$startToken');
          if (!started.isCompleted) started.complete();
          unawaited(_server?._onClientStart(this) ?? Future<void>.value());
        case 'stop':
          bytesAtStop = receivedBytes;
          log.add('stop:${decoded['token']}');
          if (!stopped.isCompleted) stopped.complete();
          _server?._onClientStop(this);
      }
      return;
    }
    if (data is List<int>) {
      receivedBytes += data.length;
      log.add('bytes:${data.length}');
    }
  }

  void sendText(Map<String, Object?> message) {
    if (closed) return;
    _ws.add(jsonEncode(message));
  }

  void sendPartial(String text, {int? token}) {
    sendText({'type': 'partial', 'token': token ?? startToken, 'text': text});
  }

  void sendFinal(String text, {int? token}) {
    sendText({'type': 'final', 'token': token ?? startToken, 'text': text});
  }

  void sendError(String code, {int? token}) {
    sendText({'type': 'error', 'token': token ?? startToken, 'code': code});
  }

  void sendReady() {
    readySent = true;
    sendText({'type': 'ready', 'token': startToken});
  }

  /// Closes like a server that goes away (client sees a normal close frame and
  /// is expected to reconnect).
  Future<void> close() async {
    if (closed) return;
    closed = true;
    try {
      await _ws.close(1000, 'server bye').timeout(const Duration(seconds: 2));
    } catch (_) {}
  }
}

/// In-process fake ASR service: HTTP probe, multipart batch, WS stream.
class FakeAsrServer {
  FakeAsrServer._(this._server) {
    _server.listen(_handle, onError: (Object _) {});
  }

  static Future<FakeAsrServer> start() async =>
      FakeAsrServer._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _server;

  int get port => _server.port;
  String get baseUrl => 'http://127.0.0.1:$port';
  String get wsBaseUrl => 'ws://127.0.0.1:$port';

  // ── Configurable behaviour ───────────────────────────────────────────
  int healthStatus = 200;
  int modelsStatus = 200;

  /// Handshake answer when the WS is rejected (not an upgrade).
  int wsRejectStatus = 401;

  /// Builds the body of a rejected WS handshake from the request's
  /// `Authorization` header. Null keeps the historical `stream rejected`
  /// body. Tests use it to simulate a proxy that echoes the credential back
  /// in the error response, proving the client never surfaces that body.
  String Function(String? authorization)? wsRejectBodyBuilder;

  /// Last body written for a rejected WS handshake. Test-visible proof that
  /// the credential really was on the wire even though the client only
  /// reported the status code.
  String? lastWsRejectBody;

  /// The first N stream sessions are accepted; later handshakes are rejected
  /// with [wsRejectStatus]. Used for the reconnect-exhaustion case.
  int maxStreamSessions = 1000;

  bool sendReadyOnStart = false;

  /// When set, every accepted stream session receives a partial carrying this
  /// token right after `start` (cross-take isolation probe).
  int? staleTokenOnStart;
  String staleTokenText = '旧 take 的草稿';

  /// Partials pushed by the server right after `start` (same take).
  final List<String> partialsOnStart = <String>[];

  bool sendFinalOnStop = true;

  /// Builds the final text from the session so a test can prove the tail
  /// audio actually arrived before `stop`.
  String Function(FakeStreamSession session)? finalTextBuilder;

  /// Batch answer status; 200 by default. 401/403 are classified as auth by
  /// the real client.
  int? transcriptionStatus;

  /// Per-upload override: lets a test fail the *second* chunk while the first
  /// one succeeds (「分块失败不阻塞 stop」).
  int? Function(FakeBatchUpload upload)? transcriptionStatusFor;
  String Function(FakeBatchUpload upload)? transcriptionText;

  /// Optional full JSON response body for a successful batch transcription.
  /// When set it takes precedence over [transcriptionText], allowing tests to
  /// return extra fields such as `segments`.
  Map<String, Object?> Function(FakeBatchUpload upload)? transcriptionJson;

  /// Optional `Retry-After` header sent with a non-200 transcription response.
  String? transcriptionRetryAfter;

  /// Drops the TCP connection for matching uploads before any response is
  /// written, simulating a connection reset.
  bool Function(FakeBatchUpload upload)? transcriptionDropConnection;

  /// Delays the batch response (does not affect the WAV that was uploaded).
  Duration transcriptionDelay = Duration.zero;

  /// Optional async gate awaited before any batch response (after the upload
  /// is recorded and before [transcriptionDelay]).
  Future<void> Function(FakeBatchUpload upload)? transcriptionGate;

  /// When [transcriptionStatus] (or the per-upload override) is 3xx, this
  /// `Location` is sent so a test can prove the client does not follow it.
  String? transcriptionLocation;

  // ── Recorded traffic ─────────────────────────────────────────────────
  final List<Uri> requests = <Uri>[];
  final List<String> methods = <String>[];
  final List<Map<String, List<String>>> requestHeaders =
      <Map<String, List<String>>>[];
  final List<String> getPaths = <String>[];
  final List<FakeStreamSession> streams = <FakeStreamSession>[];
  final List<FakeBatchUpload> batches = <FakeBatchUpload>[];

  bool get sawStreamRequest => requests.any((u) => u.path == '/v1/stream');

  /// Handshake attempts, including rejected ones (401/403/503).
  int get streamAttempts =>
      requests.where((u) => u.path == '/v1/stream').length;

  /// OpenAI-compatible batch requests (`/v1/audio/transcriptions` only),
  /// including non-2xx and redirects. Kept OpenAI-only so existing OpenAI
  /// tests fail if uploads are misrouted to `/inference`.
  int get transcriptionRequests => openAiTranscriptionRequests;

  /// Batch requests on either protocol (`/v1/audio/transcriptions` or
  /// `/inference`), including non-2xx and redirects.
  int get totalTranscriptionRequests => requests
      .where(
        (u) => u.path == '/v1/audio/transcriptions' || u.path == '/inference',
      )
      .length;

  /// OpenAI-compatible batch requests only.
  int get openAiTranscriptionRequests =>
      requests.where((u) => u.path == '/v1/audio/transcriptions').length;

  /// Native `/inference` batch requests only.
  int get inferenceRequests =>
      requests.where((u) => u.path == '/inference').length;

  bool get sawInferenceRequest => inferenceRequests > 0;

  /// Uploads received on the native `/inference` endpoint.
  List<FakeBatchUpload> get inferenceBatches => batches
      .where((upload) => upload.uri.path == '/inference')
      .toList(growable: false);

  /// Alias for [inferenceBatches].
  List<FakeBatchUpload> get inferenceUploads => inferenceBatches;

  /// Uploads received on `/v1/audio/transcriptions`.
  List<FakeBatchUpload> get openAiBatches => batches
      .where((upload) => upload.uri.path == '/v1/audio/transcriptions')
      .toList(growable: false);

  Future<void> _handle(HttpRequest request) async {
    requests.add(request.uri);
    methods.add(request.method);
    requestHeaders.add(_headersOf(request));
    try {
      switch (request.uri.path) {
        case '/health':
          getPaths.add(request.uri.path);
          await _respondJson(request, healthStatus, const {'status': 'ok'});
        case '/v1/models':
          getPaths.add(request.uri.path);
          await _respondJson(request, modelsStatus, const {
            'object': 'list',
            'data': <Object>[],
          });
        case '/v1/audio/transcriptions':
          await _handleUpload(request);
        case '/inference':
          await _handleUpload(request);
        case '/v1/stream':
          await _handleStream(request);
        default:
          await _respondJson(request, 404, const {'error': 'not found'});
      }
    } catch (_) {
      // A client may close the connection without reading the response (for
      // example after a non-2xx upload status); late socket errors are expected.
    }
  }

  static Map<String, List<String>> _headersOf(HttpRequest request) {
    final headers = <String, List<String>>{};
    request.headers.forEach((name, values) {
      headers[name.toLowerCase()] = List<String>.unmodifiable(values);
    });
    return Map<String, List<String>>.unmodifiable(headers);
  }

  Future<void> _respondJson(
    HttpRequest request,
    int status,
    Object body,
  ) async {
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    // Close the connection once the response is written. With keep-alive the
    // client parks an idle connection with a 15 s timer; inside a widget test
    // (FakeAsync) that timer outlives the test and trips "A Timer is still
    // pending". A proxy taken from the environment hides the leak because it
    // closes plain HTTP connections itself, so without this line the widget
    // suite only passes on machines that export http_proxy.
    request.response.persistentConnection = false;
    try {
      request.response.write(jsonEncode(body));
      await request.response.close();
    } catch (_) {
      // The client may have closed the connection without reading this body.
    }
  }

  Future<void> _handleStream(HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request) ||
        streams.length >= maxStreamSessions) {
      request.response.statusCode = wsRejectStatus;
      final authorization = request.headers.value(
        HttpHeaders.authorizationHeader,
      );
      final body =
          wsRejectBodyBuilder?.call(authorization) ?? 'stream rejected';
      lastWsRejectBody = body;
      request.response.write(body);
      await request.response.close();
      return;
    }
    final WebSocket ws;
    try {
      ws = await WebSocketTransformer.upgrade(request);
    } catch (_) {
      request.response.statusCode = HttpStatus.badRequest;
      await request.response.close();
      return;
    }
    final session = FakeStreamSession._(
      ws,
      streams.length,
      request.uri,
      request.headers.value(HttpHeaders.authorizationHeader),
      _headersOf(request),
    ).._server = this;
    streams.add(session);
  }

  Future<void> _onClientStart(FakeStreamSession session) async {
    if (sendReadyOnStart) {
      session.sendReady();
    }
    final stale = staleTokenOnStart;
    if (stale != null) {
      session.sendPartial(staleTokenText, token: stale);
    }
    for (final text in partialsOnStart) {
      session.sendPartial(text);
    }
  }

  void _onClientStop(FakeStreamSession session) {
    if (!sendFinalOnStop) return;
    final builder = finalTextBuilder;
    final text = builder != null
        ? builder(session)
        : '收到 ${session.receivedBytes} 字节';
    session.sendFinal(text);
  }

  Future<void> _handleUpload(HttpRequest request) async {
    final bytes = await _readAll(request);
    final boundary = request.headers.contentType?.parameters['boundary'];
    final parsed = boundary == null
        ? (
            fields: <String, String>{},
            file: Uint8List(0),
            parts: <FakeMultipartPart>[],
          )
        : _parseMultipart(bytes, boundary);
    final upload = FakeBatchUpload(
      index: batches.length,
      method: request.method,
      uri: request.uri,
      contentType: request.headers.contentType?.value ?? '',
      contentLength: request.contentLength,
      authorization: request.headers.value(HttpHeaders.authorizationHeader),
      headers: _headersOf(request),
      bodyBytes: bytes,
      parts: parsed.parts,
      fields: parsed.fields,
      wavBytes: parsed.file,
    );
    batches.add(upload);

    if (transcriptionDropConnection?.call(upload) ?? false) {
      try {
        final socket = await request.response.detachSocket(
          writeHeaders: false,
        );
        socket.destroy();
      } catch (_) {
        // Client already went away.
      }
      return;
    }

    final gate = transcriptionGate;
    if (gate != null) await gate(upload);
    if (transcriptionDelay > Duration.zero) {
      await Future<void>.delayed(transcriptionDelay);
    }
    final status =
        transcriptionStatusFor?.call(upload) ?? transcriptionStatus ?? 200;
    if (status != 200 && transcriptionRetryAfter != null) {
      request.response.headers.set(
        HttpHeaders.retryAfterHeader,
        transcriptionRetryAfter!,
      );
    }
    if (status >= 300 && status < 400 && transcriptionLocation != null) {
      request.response.headers.set(
        HttpHeaders.locationHeader,
        transcriptionLocation!,
      );
    }
    if (status != 200) {
      await _respondJson(request, status, const {'error': 'failed'});
      return;
    }
    final jsonBuilder = transcriptionJson;
    if (jsonBuilder != null) {
      await _respondJson(request, 200, jsonBuilder(upload));
      return;
    }
    final builder = transcriptionText;
    final text = builder != null ? builder(upload) : '默认转写';
    await _respondJson(request, 200, {'text': text});
  }

  static Future<Uint8List> _readAll(HttpRequest request) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in request) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  /// Minimal multipart/form-data split. Latin-1 round-trips every byte 1:1,
  /// so the WAV payload survives unchanged.
  ///
  /// Returns every part in wire order (not just a name→value map) so contract
  /// tests can pin the field sequence the public OpenAI API requires.
  static ({
    Map<String, String> fields,
    Uint8List file,
    List<FakeMultipartPart> parts,
  })
  _parseMultipart(List<int> body, String boundary) {
    final text = latin1.decode(body);
    final fields = <String, String>{};
    var file = Uint8List(0);
    final parts = <FakeMultipartPart>[];
    for (final raw in text.split('--$boundary')) {
      if (raw.startsWith('--')) continue; // closing delimiter
      var segment = raw;
      if (segment.startsWith('\r\n')) segment = segment.substring(2);
      if (segment.endsWith('\r\n')) {
        segment = segment.substring(0, segment.length - 2);
      }
      if (segment.isEmpty) continue;
      final headerEnd = segment.indexOf('\r\n\r\n');
      if (headerEnd < 0) continue;
      final headerBlock = segment.substring(0, headerEnd);
      final nameMatch = RegExp(r'name="([^"]*)"').firstMatch(headerBlock);
      if (nameMatch == null) continue;
      final filenameMatch = RegExp(r'filename="([^"]*)"')
          .firstMatch(headerBlock);
      final contentTypeMatch = RegExp(
        r'^Content-Type:\s*(.+)$',
        caseSensitive: false,
        multiLine: true,
      ).firstMatch(headerBlock);
      final name = nameMatch.group(1)!;
      final bytes = Uint8List.fromList(
        latin1.encode(segment.substring(headerEnd + 4)),
      );
      final headers = <String, String>{};
      for (final line in headerBlock.split('\r\n')) {
        final separator = line.indexOf(':');
        if (separator <= 0) continue;
        headers[line.substring(0, separator).trim().toLowerCase()] = line
            .substring(separator + 1)
            .trim();
      }
      parts.add(
        FakeMultipartPart(
          name: name,
          filename: filenameMatch?.group(1),
          contentType: contentTypeMatch?.group(1)?.trim(),
          headers: Map<String, String>.unmodifiable(headers),
          body: bytes,
        ),
      );
      if (name == 'file') {
        file = bytes;
      } else {
        fields[name] = utf8.decode(bytes, allowMalformed: true);
      }
    }
    return (fields: fields, file: file, parts: parts);
  }

  Future<void> close() async {
    for (final session in streams.toList(growable: false)) {
      await session.close();
    }
    await _server.close(force: true);
  }
}

/// Injectable [AsrHttpClient]: records probes and can fail with classified
/// transport errors instead of using the network.
class RecordingHttpClient extends AsrHttpClient {
  RecordingHttpClient({
    this.onGet,
    this.onTranscribe,
    this.onTranscribeInference,
  });

  final List<({Uri uri, String? bearer})> gets =
      <({Uri uri, String? bearer})>[];
  final List<({String? bearer, String model, String language, List<int> wav})>
  uploads =
      <({String? bearer, String model, String language, List<int> wav})>[];

  final List<({Uri uri, String? bearer, String language, List<int> wav})>
  inferenceUploads =
      <({Uri uri, String? bearer, String language, List<int> wav})>[];

  /// Alias for [inferenceUploads].
  List<({Uri uri, String? bearer, String language, List<int> wav})>
  get nativeUploads => inferenceUploads;

  /// Observed abort tokens / inactivity overrides for the latest OpenAI upload.
  final List<Object?> aborts = <Object?>[];
  final List<Duration?> inactivityTimeouts = <Duration?>[];
  Object? lastAbort;
  Duration? lastInactivityTimeout;

  /// Observed abort tokens / inactivity overrides for the latest native
  /// `/inference` upload.
  final List<Object?> inferenceAborts = <Object?>[];
  final List<Duration?> inferenceInactivityTimeouts = <Duration?>[];
  Object? lastInferenceAbort;
  Duration? lastInferenceInactivityTimeout;

  /// Returns the response for a GET; throw [AsrTransportException] to
  /// simulate timeout/network failure.
  Future<AsrHttpResult> Function(Uri uri, String? bearer)? onGet;

  /// Returns the recognized text; throw [AsrTransportException] to simulate a
  /// failed upload.
  Future<String> Function(
    Uri uri,
    List<int> wav,
    String? bearer,
    String model,
    String language,
  )?
  onTranscribe;

  /// Returns the recognized text for the native `/inference` endpoint; throw
  /// [AsrTransportException] to simulate a failed upload.
  Future<String> Function(
    Uri uri,
    List<int> wav,
    String? bearer,
    String language,
  )?
  onTranscribeInference;

  @override
  Future<AsrHttpResult> get(
    Uri uri, {
    String? bearer,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    gets.add((uri: uri, bearer: bearer));
    final handler = onGet;
    if (handler == null) {
      throw const AsrTransportException(
        AsrTransportFailure.network,
        'RecordingHttpClient: no onGet handler',
      );
    }
    return handler(uri, bearer);
  }

  @override
  Future<String> transcribeWav(
    Uri uri, {
    required List<int> wavBytes,
    String? bearer,
    required String model,
    required String language,
    Duration timeout = const Duration(seconds: 15),
    Duration? inactivityTimeout,
    Object? abort,
  }) async {
    uploads.add((
      bearer: bearer,
      model: model,
      language: language,
      wav: wavBytes,
    ));
    aborts.add(abort);
    inactivityTimeouts.add(inactivityTimeout);
    lastAbort = abort;
    lastInactivityTimeout = inactivityTimeout;
    final handler = onTranscribe;
    if (handler == null) {
      throw const AsrTransportException(
        AsrTransportFailure.network,
        'RecordingHttpClient: no onTranscribe handler',
      );
    }
    return handler(uri, wavBytes, bearer, model, language);
  }

  @override
  Future<String> transcribeInferenceWav(
    Uri uri, {
    required List<int> wavBytes,
    String? bearer,
    required String language,
    Duration timeout = const Duration(seconds: 15),
    Duration? inactivityTimeout,
    AsrRequestAbort? abort,
  }) async {
    inferenceUploads.add((
      uri: uri,
      bearer: bearer,
      language: language,
      wav: wavBytes,
    ));
    inferenceAborts.add(abort);
    inferenceInactivityTimeouts.add(inactivityTimeout);
    lastInferenceAbort = abort;
    lastInferenceInactivityTimeout = inactivityTimeout;
    final handler = onTranscribeInference;
    if (handler == null) {
      throw const AsrTransportException(
        AsrTransportFailure.network,
        'RecordingHttpClient: no onTranscribeInference handler',
      );
    }
    return handler(uri, wavBytes, bearer, language);
  }

  @override
  void close() {}
}

/// Secret store that records every call and can be made to fail.
class RecordingSecretStore implements AsrSecretStore {
  RecordingSecretStore({
    this.backendValue = AsrSecretBackend.keychain,
    this.probeResult = const AsrSecretProbe.available(),
    this.writeResult = true,
    String? initial,
  }) : _secret = initial;

  final AsrSecretBackend backendValue;
  AsrSecretProbe probeResult;
  bool writeResult;
  String? _secret;

  int probeCalls = 0;
  int readCalls = 0;
  int writeCalls = 0;
  int deleteCalls = 0;
  final List<String> written = <String>[];

  String? get secret => _secret;

  @override
  AsrSecretBackend get backend => backendValue;

  @override
  Future<AsrSecretProbe> probe() async {
    probeCalls++;
    return probeResult;
  }

  @override
  Future<String?> read() async {
    readCalls++;
    return _secret;
  }

  @override
  Future<bool> write(String secret) async {
    writeCalls++;
    if (!writeResult || secret.isEmpty) return false;
    _secret = secret;
    written.add(secret);
    return true;
  }

  @override
  Future<void> delete() async {
    deleteCalls++;
    _secret = null;
  }
}
