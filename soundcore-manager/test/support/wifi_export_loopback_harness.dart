// Shared loopback harness for Wi-Fi export service tests.
//
// Everything here is synthetic and local: protocol frames are built in memory
// and the fake device listens on an ephemeral port on 127.0.0.1 only (port 0,
// assigned by the OS). No real recorder, SoftAP, fixed port, shared temp tree
// or credentials are involved.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';

/// RX frame: `09 FF 00 00 | status | type | id | len u16 | payload | csum`.
Uint8List rxFrame(
  int cmdType,
  int cmdId,
  List<int> payload, {
  int status = 0x01,
}) {
  final totalLength = 10 + payload.length;
  final bytes = <int>[
    ...ProtocolFrame.rxMagic,
    status & 0xFF,
    cmdType & 0xFF,
    cmdId & 0xFF,
    totalLength & 0xFF,
    (totalLength >> 8) & 0xFF,
    ...payload,
  ];
  bytes.add(ProtocolFrame.checksum(bytes));
  return Uint8List.fromList(bytes);
}

/// 17 B short head: fileId @0 and transport size @4 (payload-relative).
Uint8List shortHeadPayload(int fileId, int fileSize) {
  final payload = Uint8List(17);
  _writeU32(payload, 0, fileId);
  _writeU32(payload, 4, fileSize);
  return payload;
}

/// 97 B keyed head. Payload offsets: fileId 0, fileSize 4, nonce 8,
/// encryptedFileKey 24, sessionNonce 70, errorCode 86.
Uint8List keyedHeadPayload({
  required int fileId,
  required int fileSize,
  required Uint8List nonce,
  required Uint8List encryptedFileKey,
  required Uint8List sessionNonce,
  int errorCode = 0,
}) {
  if (nonce.length != 16) {
    throw ArgumentError.value(nonce.length, 'nonce', 'must be 16 bytes');
  }
  if (encryptedFileKey.length != 46) {
    throw ArgumentError.value(
      encryptedFileKey.length,
      'encryptedFileKey',
      'must be 46 bytes',
    );
  }
  if (sessionNonce.length != 16) {
    throw ArgumentError.value(
      sessionNonce.length,
      'sessionNonce',
      'must be 16 bytes',
    );
  }
  final payload = Uint8List(97);
  _writeU32(payload, 0, fileId);
  _writeU32(payload, 4, fileSize);
  payload.setRange(8, 24, nonce);
  payload.setRange(24, 70, encryptedFileKey);
  payload.setRange(70, 86, sessionNonce);
  payload[86] = errorCode & 0xFF;
  return payload;
}

/// One 166 B plaintext slice: seq u32 LE, flags, 160 B data, trailing pad.
///
/// The data starts at payload byte 5 with [marker] (the Opus TOC marker in
/// plaintext mode) followed by 159 copies of [fill] (default `seq + 1`).
Uint8List plainSlicePayload(int seq, {int? fill, int marker = 0xbc}) {
  final payload = Uint8List(166);
  _writeU32(payload, 0, seq);
  payload[4] = 0;
  payload[5] = marker & 0xFF;
  payload.fillRange(6, 165, (fill ?? seq + 1) & 0xFF);
  return payload;
}

/// One 166 B encrypted slice: seq u32 LE, flags, 160 B [ciphertext], pad.
///
/// [ciphertext] is copied verbatim; it is never transformed or padded here.
Uint8List encryptedSlicePayload(int seq, Uint8List ciphertext) {
  if (ciphertext.length != 160) {
    throw ArgumentError.value(
      ciphertext.length,
      'ciphertext',
      'must be 160 bytes',
    );
  }
  final payload = Uint8List(166);
  _writeU32(payload, 0, seq);
  payload[4] = 0;
  payload.setRange(5, 165, ciphertext);
  return payload;
}

/// 1A/05 success frame echoing [ip] and [port] in raw bytes 9..14.
DecodedPacket wifiConfigReadyPacket({
  required int port,
  String ip = '192.168.4.1',
}) {
  final octets = ip.split('.').map(int.parse).toList(growable: false);
  if (octets.length != 4 || octets.any((octet) => octet < 0 || octet > 255)) {
    throw ArgumentError.value(ip, 'ip', 'must be an IPv4 address');
  }
  if (port <= 0 || port > 65535) {
    throw ArgumentError.value(port, 'port', 'must be in 1..65535');
  }
  final payload = <int>[
    octets[3],
    octets[2],
    octets[1],
    octets[0],
    port & 0xFF,
    (port >> 8) & 0xFF,
  ];
  final frame = rxFrame(RxCmd.transportType, RxCmd.wifiConfigId, payload);
  return DecodedPacket.fromBytes(frame);
}

void _writeU32(Uint8List target, int offset, int value) {
  target[offset] = value & 0xFF;
  target[offset + 1] = (value >> 8) & 0xFF;
  target[offset + 2] = (value >> 16) & 0xFF;
  target[offset + 3] = (value >> 24) & 0xFF;
}

/// Callback invoked when the fake device receives a file request.
typedef WifiTestRequestHandler =
    FutureOr<void> Function(WifiTestSession session, int fileId);

/// Session handle passed to a [WifiTestRequestHandler].
class WifiTestSession {
  WifiTestSession(this._socket);

  final WebSocket _socket;

  bool get isOpen => _socket.readyState == WebSocket.open;

  /// Sends a binary frame ([List<int>]) or a text frame ([String]).
  void send(Object frame) {
    if (_socket.readyState != WebSocket.open) return;
    if (frame is String) {
      _socket.add(frame);
    } else if (frame is List<int>) {
      _socket.add(frame);
    } else {
      throw ArgumentError.value(frame, 'frame', 'must be String or List<int>');
    }
  }

  void sendText(String text) => send(text);

  Future<void> close() async {
    try {
      await _socket.close().timeout(const Duration(seconds: 1));
    } catch (_) {}
  }
}

/// Loopback WebSocket device that speaks the recorder's head/slice/done
/// wire format. Binds `127.0.0.1:0` only.
class ScriptedWifiDevice {
  ScriptedWifiDevice._(this._server, this.endpoint);

  final HttpServer _server;
  final WifiEndpoint endpoint;
  final List<WebSocket> _sockets = [];
  final List<int> requestedFileIds = [];
  int connections = 0;
  bool _closed = false;

  static Future<ScriptedWifiDevice> start({
    WifiTestRequestHandler? onRequest,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final device = ScriptedWifiDevice._(
      server,
      WifiEndpoint(
        ssid: 'test',
        password: 'test',
        ip: '127.0.0.1',
        port: server.port,
      ),
    );
    server.listen((request) {
      device.connections++;
      unawaited(() async {
        try {
          final socket = await WebSocketTransformer.upgrade(request);
          if (device._closed) {
            await socket.close();
            return;
          }
          device._sockets.add(socket);
          socket.listen(
            (message) {
              if (device._closed || message is! String) return;
              final fileId = _requestFileId(message);
              if (fileId == null) return;
              device.requestedFileIds.add(fileId);
              final handler = onRequest ?? _serveDefaultFile;
              unawaited(() async {
                try {
                  await handler(WifiTestSession(socket), fileId);
                } catch (_) {
                  // The peer can close before a scripted response is sent.
                }
              }());
            },
            onError: (Object _) {},
            cancelOnError: false,
          );
        } catch (_) {
          // The peer may close before the upgrade finishes.
        }
      }());
    });
    return device;
  }

  Future<void> close() async {
    _closed = true;
    for (final socket in _sockets) {
      try {
        await socket.close().timeout(const Duration(seconds: 1));
      } catch (_) {}
    }
    _sockets.clear();
    await _server.close(force: true);
  }
}

/// Default script: one 160 B plaintext frame announced by the head, followed
/// by the device's 1A/0A done frame.
Future<void> _serveDefaultFile(WifiTestSession session, int fileId) async {
  session
    ..send(rxFrame(
      RxCmd.transportType,
      RxCmd.fileHeadId,
      shortHeadPayload(fileId, 166),
    ))
    ..send(rxFrame(
      RxCmd.transportType,
      RxCmd.fileSliceId,
      plainSlicePayload(0),
    ))
    ..send(rxFrame(RxCmd.transportType, RxCmd.fileDoneId, const []));
}

int? _requestFileId(String message) {
  final cleaned = message.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
  if (cleaned.length != 36) return null;
  final bytes = <int>[
    for (var i = 0; i < 18; i++)
      int.parse(cleaned.substring(i * 2, i * 2 + 2), radix: 16),
  ];
  if (bytes[5] != RxCmd.transportType || bytes[6] != RxCmd.fileHeadId) {
    return null;
  }
  return bytes[13] | (bytes[14] << 8) | (bytes[15] << 16) | (bytes[16] << 24);
}

/// HTTP server that rejects every request with HTTP 400 and closes keep-alive
/// so a bounded client retry loop can never leave idle connections behind.
class RejectingHttpServer {
  RejectingHttpServer._(this._server, this.endpoint);

  final HttpServer _server;
  final WifiEndpoint endpoint;
  int connections = 0;

  Future<void> close() async {
    await _server.close(force: true);
  }
}

Future<RejectingHttpServer> startRejectingHttpServer() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final rejecting = RejectingHttpServer._(
    server,
    WifiEndpoint(
      ssid: 'test',
      password: 'test',
      ip: '127.0.0.1',
      port: server.port,
    ),
  );
  server.listen((request) async {
    rejecting.connections++;
    request.response
      ..statusCode = HttpStatus.badRequest
      ..persistentConnection = false;
    try {
      await request.response.close();
    } catch (_) {}
  });
  return rejecting;
}
