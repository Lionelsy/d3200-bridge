import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

/// Classified transport failure. The service maps these onto health and error
/// events; nothing in here ever blocks the recording path.
enum AsrTransportFailure { network, timeout, http, auth }

class AsrTransportException implements Exception {
  const AsrTransportException(this.kind, this.message, {this.statusCode});

  final AsrTransportFailure kind;
  final String message;
  final int? statusCode;

  bool get isAuth => kind == AsrTransportFailure.auth;

  @override
  String toString() => 'AsrTransportException($kind, $statusCode): $message';
}

/// One HTTP response. Non-2xx statuses are returned rather than thrown so the
/// probe can distinguish `/health` 404 (fallback to `/v1/models`) from a
/// network failure.
@immutable
class AsrHttpResult {
  const AsrHttpResult({required this.statusCode, required this.body});

  final int statusCode;
  final Uint8List body;

  bool get isSuccess => statusCode >= 200 && statusCode < 300;

  String get text {
    try {
      return utf8.decode(body);
    } catch (_) {
      return utf8.decode(body, allowMalformed: true);
    }
  }

  Map<String, dynamic>? get json {
    try {
      final decoded = jsonDecode(text);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }
}

/// Small HTTP client used only by the ASR service.
///
/// Uses `dart:io` directly (no third-party dependency). Every request sets
/// `Authorization: Bearer` and an explicit `Content-Length` on bodies; the key
/// is never placed in a URL query string.
class AsrHttpClient {
  AsrHttpClient({HttpClient? client, this.maxResponseBytes = 8 * 1024 * 1024})
    : _client =
          client ??
          (HttpClient()..connectionTimeout = const Duration(seconds: 10));

  final HttpClient _client;
  final int maxResponseBytes;
  bool _closed = false;

  Future<AsrHttpResult> get(
    Uri uri, {
    String? bearer,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final request = await _open('GET', uri, bearer: bearer, timeout: timeout);
    final response = await _closeRequest(request, timeout);
    final body = await _readBody(response, timeout);
    return AsrHttpResult(statusCode: response.statusCode, body: body);
  }

  /// POSTs one 16 kHz mono WAV chunk as multipart/form-data.
  ///
  /// Returns the recognized text. A 401/403 is surfaced as
  /// [AsrTransportFailure.auth] so the caller never retries it.
  Future<String> transcribeWav(
    Uri uri, {
    required List<int> wavBytes,
    String? bearer,
    required String model,
    required String language,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final boundary =
        '----anker-asr-${DateTime.now().microsecondsSinceEpoch}-'
        '${Random().nextInt(1 << 32).toRadixString(16)}';
    final fields = <String, String>{
      'response_format': 'json',
      if (model.trim().isNotEmpty) 'model': _sanitizeField(model),
      if (language.trim().isNotEmpty) 'language': _sanitizeField(language),
    };
    final body = _buildMultipart(boundary, wavBytes, fields);

    final request = await _open(
      'POST',
      uri,
      bearer: bearer,
      timeout: timeout,
      contentType: 'multipart/form-data; boundary=$boundary',
    );
    request.contentLength = body.length;
    try {
      request.add(body);
      await request.flush().timeout(timeout);
    } on TimeoutException {
      request.abort();
      throw const AsrTransportException(
        AsrTransportFailure.timeout,
        'ASR 批量请求超时',
      );
    } on SocketException catch (error) {
      request.abort();
      throw AsrTransportException(
        AsrTransportFailure.network,
        'ASR 批量请求失败：${error.message}',
      );
    } on IOException catch (error) {
      request.abort();
      throw AsrTransportException(
        AsrTransportFailure.network,
        'ASR 批量请求失败：$error',
      );
    }

    final response = await _closeRequest(request, timeout);
    final responseBody = await _readBody(response, timeout);
    final result = AsrHttpResult(
      statusCode: response.statusCode,
      body: responseBody,
    );
    if (!result.isSuccess) {
      final kind = result.statusCode == 401 || result.statusCode == 403
          ? AsrTransportFailure.auth
          : AsrTransportFailure.http;
      throw AsrTransportException(
        kind,
        'ASR 批量请求返回 HTTP ${result.statusCode}',
        statusCode: result.statusCode,
      );
    }
    final decoded = result.json;
    if (decoded != null && decoded['text'] is String) {
      return (decoded['text'] as String).trim();
    }
    // Tolerate servers that answer with plain text despite response_format.
    return result.text.trim();
  }

  Future<HttpClientRequest> _open(
    String method,
    Uri uri, {
    String? bearer,
    required Duration timeout,
    String? contentType,
  }) async {
    if (_closed) {
      throw const AsrTransportException(
        AsrTransportFailure.network,
        'ASR HTTP 客户端已关闭',
      );
    }
    try {
      final request = await _client.openUrl(method, uri).timeout(timeout);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (bearer != null && bearer.isNotEmpty) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearer');
      }
      if (contentType != null) {
        request.headers.set(HttpHeaders.contentTypeHeader, contentType);
      }
      return request;
    } on TimeoutException {
      throw const AsrTransportException(
        AsrTransportFailure.timeout,
        'ASR 服务连接超时',
      );
    } on SocketException catch (error) {
      throw AsrTransportException(
        AsrTransportFailure.network,
        '无法连接 ASR 服务：${error.message}',
      );
    } on HttpException catch (error) {
      throw AsrTransportException(
        AsrTransportFailure.network,
        'ASR 服务 HTTP 错误：${error.message}',
      );
    } on IOException catch (error) {
      // HandshakeException / TlsException (self-signed cert, protocol error)
      // and every other dart:io failure must leave this layer classified, never
      // as a raw exception the UI could see.
      throw AsrTransportException(
        AsrTransportFailure.network,
        'ASR 服务连接失败：$error',
      );
    }
  }

  Future<HttpClientResponse> _closeRequest(
    HttpClientRequest request,
    Duration timeout,
  ) async {
    try {
      return await request.close().timeout(timeout);
    } on TimeoutException {
      request.abort();
      throw const AsrTransportException(
        AsrTransportFailure.timeout,
        'ASR 服务响应超时',
      );
    } on SocketException catch (error) {
      throw AsrTransportException(
        AsrTransportFailure.network,
        'ASR 服务连接中断：${error.message}',
      );
    } on HttpException catch (error) {
      throw AsrTransportException(
        AsrTransportFailure.network,
        'ASR 服务响应失败：${error.message}',
      );
    } on IOException catch (error) {
      // The TLS handshake can fail here on HTTPS endpoints; keep it classified.
      throw AsrTransportException(
        AsrTransportFailure.network,
        'ASR 服务响应失败：$error',
      );
    }
  }

  Future<Uint8List> _readBody(
    HttpClientResponse response,
    Duration timeout,
  ) async {
    final builder = BytesBuilder(copy: false);
    var total = 0;
    try {
      await for (final chunk in response.timeout(timeout)) {
        total += chunk.length;
        if (total > maxResponseBytes) {
          throw const AsrTransportException(
            AsrTransportFailure.http,
            'ASR 服务响应过大',
          );
        }
        builder.add(chunk);
      }
    } on TimeoutException {
      throw const AsrTransportException(
        AsrTransportFailure.timeout,
        'ASR 服务响应读取超时',
      );
    } on SocketException catch (error) {
      throw AsrTransportException(
        AsrTransportFailure.network,
        'ASR 服务响应读取失败：${error.message}',
      );
    } on IOException catch (error) {
      // A broken or undecryptable TLS stream also surfaces as an IOException
      // subtype (TlsException); contain it here.
      throw AsrTransportException(
        AsrTransportFailure.network,
        'ASR 服务响应读取失败：$error',
      );
    }
    return builder.takeBytes();
  }

  static String _sanitizeField(String value) =>
      value.replaceAll(RegExp(r'[\r\n]'), ' ').trim();

  static Uint8List _buildMultipart(
    String boundary,
    List<int> wavBytes,
    Map<String, String> fields,
  ) {
    final builder = BytesBuilder(copy: false);
    void text(String value) => builder.add(utf8.encode(value));

    text('--$boundary\r\n');
    text(
      'Content-Disposition: form-data; name="file"; filename="chunk.wav"\r\n',
    );
    text('Content-Type: audio/wav\r\n\r\n');
    builder.add(wavBytes);
    text('\r\n');
    for (final entry in fields.entries) {
      text('--$boundary\r\n');
      text('Content-Disposition: form-data; name="${entry.key}"\r\n\r\n');
      text('${entry.value}\r\n');
    }
    text('--$boundary--\r\n');
    return builder.takeBytes();
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _client.close(force: true);
  }
}

/// A hand-upgraded WebSocket.
///
/// `dart:io`'s `WebSocket.connect` hides the HTTP status of a failed upgrade,
/// but the design requires 401/403 to be classified and never retried. Doing
/// the RFC 6455 handshake manually lets us read the status before detaching the
/// socket and handing it to [WebSocket.fromUpgradedSocket].
class AsrWebSocketConnection {
  AsrWebSocketConnection._(this._socket, this._webSocket, this._client);

  final HttpClient _client;
  final Socket _socket;
  final WebSocket _webSocket;
  bool _closed = false;

  Stream<Object?> get messages => _webSocket;

  bool get isOpen => !_closed;

  static Future<AsrWebSocketConnection> connect(
    Uri uri, {
    String? bearer,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final client = HttpClient()..connectionTimeout = timeout;
    HttpClientRequest? request;
    try {
      // `HttpClient` only speaks http/https; perform the RFC 6455 handshake as
      // a plain HTTP request on the equivalent scheme and then adopt the
      // upgraded socket.
      final handshakeUri = switch (uri.scheme) {
        'ws' => uri.replace(scheme: 'http'),
        'wss' => uri.replace(scheme: 'https'),
        _ => uri,
      };
      request = await client.openUrl('GET', handshakeUri).timeout(timeout);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.connectionHeader, 'Upgrade');
      request.headers.set(HttpHeaders.upgradeHeader, 'websocket');
      request.headers.set('Sec-WebSocket-Version', '13');
      request.headers.set('Sec-WebSocket-Key', _webSocketKey());
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (bearer != null && bearer.isNotEmpty) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearer');
      }
      final response = await request.close().timeout(timeout);
      if (response.statusCode != HttpStatus.switchingProtocols) {
        // Never read the response body: an untrusted server may echo the
        // Authorization header (API key) back. Only the status code is safe to
        // surface to health details, error events and the reconnect log.
        // Closing the client below discards any unread body.
        final code = response.statusCode;
        final kind = code == 401 || code == 403
            ? AsrTransportFailure.auth
            : AsrTransportFailure.http;
        throw AsrTransportException(
          kind,
          'ASR WebSocket 握手返回 HTTP $code',
          statusCode: code,
        );
      }
      final socket = await response.detachSocket().timeout(timeout);
      final webSocket = WebSocket.fromUpgradedSocket(
        socket,
        serverSide: false,
        compression: CompressionOptions.compressionOff,
      );
      return AsrWebSocketConnection._(socket, webSocket, client);
    } on TimeoutException {
      request?.abort();
      client.close(force: true);
      throw const AsrTransportException(
        AsrTransportFailure.timeout,
        'ASR WebSocket 握手超时',
      );
    } on SocketException catch (error) {
      client.close(force: true);
      throw AsrTransportException(
        AsrTransportFailure.network,
        '无法连接 ASR WebSocket：${error.message}',
      );
    } on HttpException catch (error) {
      client.close(force: true);
      throw AsrTransportException(
        AsrTransportFailure.network,
        'ASR WebSocket 握手失败：${error.message}',
      );
    } on IOException catch (error) {
      // Self-signed/untrusted wss certificates surface as HandshakeException
      // (a TlsException/IOException), not SocketException.
      client.close(force: true);
      throw AsrTransportException(
        AsrTransportFailure.network,
        'ASR WebSocket 握手失败：$error',
      );
    } catch (_) {
      client.close(force: true);
      rethrow;
    }
  }

  static String _webSocketKey() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    return base64Encode(bytes);
  }

  void sendText(Map<String, Object?> message) {
    if (_closed) return;
    _webSocket.add(jsonEncode(message));
  }

  void sendBytes(List<int> bytes) {
    if (_closed || bytes.isEmpty) return;
    _webSocket.add(bytes);
  }

  Future<void> close([int code = 1000, String reason = '']) async {
    if (_closed) return;
    _closed = true;
    try {
      await _webSocket.close(code, reason).timeout(const Duration(seconds: 2));
    } catch (_) {
      // Peer already gone; the socket is torn down below.
    }
    try {
      await _socket.close().timeout(const Duration(seconds: 1));
    } catch (_) {
      try {
        _socket.destroy();
      } catch (_) {}
    }
    _client.close(force: true);
  }
}

/// Injectable WebSocket reachability probe used by the preparation step.
typedef AsrStreamProbe = Future<void> Function(
  Uri uri, {
  String? bearer,
  required Duration timeout,
});

/// Handshake-only probe for `/v1/stream`: connect (expect 101), then close.
///
/// Never sends `{type:start}`, never touches PcmTap, never retries. [timeout]
/// caps each connect stage (`openUrl` / response / detach), so a successful
/// handshake cannot leak a timer. Close is bounded; the transport's own
/// `HttpClient` is force-closed even if the peer stalls.
///
/// A 101 response is the whole success criterion: the probe does not upload
/// audio or verify a transcription.
Future<void> probeAsrWebSocket(
  Uri uri, {
  String? bearer,
  required Duration timeout,
}) async {
  AsrWebSocketConnection connection;
  try {
    connection = await AsrWebSocketConnection.connect(
      uri,
      bearer: bearer,
      timeout: timeout,
    );
  } on AsrTransportException {
    rethrow;
  } catch (error) {
    // Keep the failure classified; never surface a raw exception to the UI.
    throw AsrTransportException(
      AsrTransportFailure.network,
      'ASR WebSocket 握手失败：$error',
    );
  }
  try {
    // A 101 response is the whole success criterion; send nothing. Closing
    // releases the adopted socket and the internal HttpClient.
    await connection.close().timeout(const Duration(seconds: 3));
  } catch (_) {
    // Bounded best effort: connect() force-closes its HttpClient on failure,
    // and close() force-closes it after the socket attempts.
  }
}

/// Parsed server → client JSON message from `/v1/stream`.
@immutable
class AsrServerMessage {
  const AsrServerMessage({
    required this.type,
    this.token,
    this.text,
    this.code,
    this.gaps,
  });

  final String type;
  final int? token;
  final String? text;
  final String? code;
  final int? gaps;

  static AsrServerMessage? tryParse(Object? decoded) {
    if (decoded is! Map) return null;
    final type = decoded['type'];
    if (type is! String || type.isEmpty) return null;
    final token = decoded['token'];
    final text = decoded['text'];
    final code = decoded['code'];
    final gaps = decoded['gaps'];
    return AsrServerMessage(
      type: type,
      token: token is int ? token : null,
      text: text is String ? text : null,
      code: code is String ? code : null,
      gaps: gaps is int ? gaps : null,
    );
  }
}

/// 48 kHz → 16 kHz conversion for the batch path: causal windowed-sinc
/// low-pass followed by exactly 1-in-3 decimation.
///
/// Streaming mode forwards the untouched 48 kHz PCM. Batch mode has to build
/// 16 kHz WAV chunks because the upload endpoint expects a standard speech WAV.
/// State is retained across chunks so chunk boundaries do not restart the
/// filter.
class AsrDownsampler48to16 {
  AsrDownsampler48to16({this.taps = 31, double cutoffHz = 7000})
    : _coefficients = _buildCoefficients(taps, cutoffHz),
      _history = Float64List(taps);

  final int taps;
  final List<double> _coefficients;
  final Float64List _history;
  int _writeIndex = 0;
  int _samplesSeen = 0;
  int? _oddByte;

  Uint8List process(List<int> pcm48Bytes) {
    if (pcm48Bytes.isEmpty && _oddByte == null) return Uint8List(0);
    final input = BytesBuilder(copy: false);
    if (_oddByte != null) input.addByte(_oddByte!);
    input.add(pcm48Bytes);
    final bytes = input.takeBytes();
    final usable = bytes.length - (bytes.length % 2);
    _oddByte = usable == bytes.length ? null : bytes[usable];

    final output = BytesBuilder(copy: false);
    for (var i = 0; i < usable; i += 2) {
      var sample = bytes[i] | (bytes[i + 1] << 8);
      if (sample >= 0x8000) sample -= 0x10000;
      _history[_writeIndex] = sample.toDouble();
      _writeIndex = (_writeIndex + 1) % taps;
      _samplesSeen++;
      if (_samplesSeen % 3 != 0) continue;

      var accumulator = 0.0;
      for (var tap = 0; tap < taps; tap++) {
        var index = _writeIndex - 1 - tap;
        if (index < 0) index += taps;
        accumulator += _coefficients[tap] * _history[index];
      }
      final value = accumulator.round().clamp(-32768, 32767);
      output.addByte(value & 0xff);
      output.addByte((value >> 8) & 0xff);
    }
    return output.takeBytes();
  }

  void reset() {
    _history.fillRange(0, _history.length, 0);
    _writeIndex = 0;
    _samplesSeen = 0;
    _oddByte = null;
  }

  static List<double> _buildCoefficients(int taps, double cutoffHz) {
    const sampleRate = 48000.0;
    final fc = cutoffHz / sampleRate;
    final middle = (taps - 1) / 2.0;
    final coefficients = List<double>.filled(taps, 0);
    var sum = 0.0;
    for (var i = 0; i < taps; i++) {
      final n = i - middle;
      final sinc = n == 0 ? 2 * fc : sin(2 * pi * fc * n) / (pi * n);
      // Blackman window.
      final window =
          0.42 -
          0.5 * cos(2 * pi * i / (taps - 1)) +
          0.08 * cos(4 * pi * i / (taps - 1));
      coefficients[i] = sinc * window;
      sum += coefficients[i];
    }
    if (sum != 0) {
      for (var i = 0; i < taps; i++) {
        coefficients[i] /= sum;
      }
    }
    return List<double>.unmodifiable(coefficients);
  }
}

/// 44-byte RIFF/WAVE header + PCM16 LE mono 16 kHz payload.
Uint8List buildWav16k(List<int> pcm16kBytes) {
  final usable = pcm16kBytes.length - (pcm16kBytes.length % 2);
  final dataLength = usable;
  final header = ByteData(44);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      header.setUint8(offset + i, value.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  header.setUint32(4, 36 + dataLength, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little); // PCM
  header.setUint16(22, 1, Endian.little); // mono
  header.setUint32(24, 16000, Endian.little);
  header.setUint32(28, 32000, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  header.setUint32(40, dataLength, Endian.little);

  final result = Uint8List(44 + dataLength);
  result.setRange(0, 44, header.buffer.asUint8List());
  result.setRange(44, 44 + dataLength, pcm16kBytes);
  return result;
}
