// Wi-Fi export: an unexpected WebSocket disconnect must fail the export fast.
//
// While a file is in flight the device is expected to keep sending 1A/08
// slices until the announced byte count and then 1A/0A. If the SoftAP link or
// the WebSocket dies mid-transfer, the per-file wait deadline
// (`30 + size/8000` seconds, at least 40 s for a small file) is the only
// remaining escape unless the closed channel aborts the wait. These tests
// drive the real service against a loopback WebSocket device on an ephemeral
// port and pin the contract:
//  - a close, an abrupt transport abort, or a protocol-level failure ends the
//    transfer in well under a second, removes only this attempt's `.part`, and
//    keeps files that were already committed;
//  - a file whose bytes are already complete is still committed when the
//    device closes right after the last slice, while the rest of the batch
//    fails fast;
//  - a normal completion and an explicit cancel are never reported as a link
//    loss.
//
// Note on error delivery: Dart's WebSocket client reports a protocol
// violation or a TCP reset as a closed stream with close code 1002 / 1006, not
// as a stream error. The tests therefore exercise those observable forms of
// "the connection failed"; both callbacks must share the same fast-failure
// contract.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/wifi/wifi_export_error.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart';

import '../support/app_test_root.dart';

late AppTestRoot _testRoot;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_wifi_link_loss_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_testRoot);
  });

  setUp(() {
    // flutter_test installs a mock HttpClient that answers every request with
    // HTTP 400. These tests talk to their own loopback WebSocket, so restore
    // the real client for the duration of the test.
    HttpOverrides.global = null;
  });

  test(
    'a mid-transfer WebSocket close fails fast and keeps committed files',
    () async {
      const first = 1700000601;
      const second = 1700000602;
      final firstPath = await appTestExportPath(first);
      final secondPath = await appTestExportPath(second);
      addTearDown(() async {
        await _deleteIfExists(firstPath);
        await _deleteIfExists('$firstPath.part');
        await _deleteIfExists(secondPath);
        await _deleteIfExists('$secondPath.part');
      });

      final device = await _LoopbackWsDevice.start((conn, text) async {
        final fileId = _requestFileId(text);
        if (fileId == first) {
          // The first file completes normally before the link dies.
          conn.send(_rxFrame(0x1A, 0x07, _shortHeadPayload(first, 166)));
          conn.send(_rxFrame(0x1A, 0x08, _plainSlicePayload(0)));
          conn.send(_rxFrame(0x1A, 0x0A, const []));
        } else if (fileId == second) {
          // One of two announced frames, then a clean close with no 1A/0A.
          conn.send(_rxFrame(0x1A, 0x07, _shortHeadPayload(second, 332)));
          conn.send(_rxFrame(0x1A, 0x08, _plainSlicePayload(0)));
          await conn.flush();
          await Future<void>.delayed(const Duration(milliseconds: 40));
          await conn.closeGracefully();
        }
      });
      addTearDown(device.close);

      final service = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
      );
      addTearDown(service.dispose);

      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);

      final watch = Stopwatch()..start();
      final outcome = await _outcomeOf(
        service.transferFiles(
          endpoint: device.endpoint,
          files: [
            OfflineFileEntry(fileId: first, sizeBytes: 20),
            OfflineFileEntry(fileId: second, sizeBytes: 40),
          ],
          useSsl: false,
        ),
        const Duration(seconds: 3),
      );
      watch.stop();
      await _settleProgress();

      final failure = _expectFastFailure(outcome, watch);
      _expectActionableCopy(wifiExportErrorText(failure));
      expect(service.current.phase, ExportPhase.error);
      expect(service.current.error, wifiExportErrorText(failure));

      // The first file was complete before the link died: it stays
      // byte-identical and is reported as saved alongside the error.
      expect(await File(firstPath).readAsBytes(), [
        0xbc,
        ...List<int>.filled(159, 1),
      ]);
      expect(await File('$firstPath.part').exists(), isFalse);
      expect(service.current.savedPaths, [firstPath]);
      // The second file was never complete: no `.opus`, no stale `.part`.
      expect(await File(secondPath).exists(), isFalse);
      expect(await File('$secondPath.part').exists(), isFalse);
      expect(events.where((e) => e.phase == ExportPhase.done), isEmpty);
      expect(events.where((e) => e.savedPaths.contains(secondPath)), isEmpty);
    },
  );

  test('an abrupt transport abort mid-transfer fails fast', () async {
    const fileId = 1700000603;
    final exportPath = await appTestExportPath(fileId);
    addTearDown(() async {
      await _deleteIfExists(exportPath);
      await _deleteIfExists('$exportPath.part');
    });

    final device = await _LoopbackWsDevice.start((conn, text) async {
      if (_requestFileId(text) != fileId) return;
      conn.send(_rxFrame(0x1A, 0x07, _shortHeadPayload(fileId, 332)));
      conn.send(_rxFrame(0x1A, 0x08, _plainSlicePayload(0)));
      await conn.flush();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      conn.abort();
    });
    addTearDown(device.close);

    final service = WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
    );
    addTearDown(service.dispose);

    final watch = Stopwatch()..start();
    final outcome = await _outcomeOf(
      service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 40)],
        useSsl: false,
      ),
      const Duration(seconds: 3),
    );
    watch.stop();
    await _settleProgress();

    final failure = _expectFastFailure(outcome, watch);
    _expectActionableCopy(wifiExportErrorText(failure));
    expect(service.current.phase, ExportPhase.error);
    expect(await File(exportPath).exists(), isFalse);
    expect(await File('$exportPath.part').exists(), isFalse);
  });

  test('a protocol-level WebSocket failure mid-transfer fails fast', () async {
    const fileId = 1700000604;
    final exportPath = await appTestExportPath(fileId);
    addTearDown(() async {
      await _deleteIfExists(exportPath);
      await _deleteIfExists('$exportPath.part');
    });

    final device = await _LoopbackWsDevice.start((conn, text) async {
      if (_requestFileId(text) != fileId) return;
      conn.send(_rxFrame(0x1A, 0x07, _shortHeadPayload(fileId, 332)));
      conn.send(_rxFrame(0x1A, 0x08, _plainSlicePayload(0)));
      await conn.flush();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      await conn.protocolFailure();
    });
    addTearDown(device.close);

    final service = WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
    );
    addTearDown(service.dispose);

    final watch = Stopwatch()..start();
    final outcome = await _outcomeOf(
      service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 40)],
        useSsl: false,
      ),
      const Duration(seconds: 3),
    );
    watch.stop();
    await _settleProgress();

    final failure = _expectFastFailure(outcome, watch);
    _expectActionableCopy(
      wifiExportErrorText(failure),
      requireLinkReason: true,
    );
    expect(service.current.phase, ExportPhase.error);
    expect(await File(exportPath).exists(), isFalse);
    expect(await File('$exportPath.part').exists(), isFalse);
  });

  test(
    'a close while waiting for the file head fails fast and leaves no .part',
    () async {
      const fileId = 1700000605;
      final exportPath = await appTestExportPath(fileId);
      addTearDown(() async {
        await _deleteIfExists(exportPath);
        await _deleteIfExists('$exportPath.part');
      });

      final device = await _LoopbackWsDevice.start((conn, text) async {
        if (_requestFileId(text) != fileId) return;
        // The device never answers 1A/07; the head wait would otherwise run
        // its full 20 s timeout and then the per-file deadline.
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await conn.closeGracefully();
      });
      addTearDown(device.close);

      final service = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
      );
      addTearDown(service.dispose);

      final watch = Stopwatch()..start();
      final outcome = await _outcomeOf(
        service.transferFiles(
          endpoint: device.endpoint,
          files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
          useSsl: false,
        ),
        const Duration(seconds: 3),
      );
      watch.stop();
      await _settleProgress();

      final failure = _expectFastFailure(outcome, watch);
      // Zero bytes were received, so the copy may name the missing hotspot
      // instead of the dropped link; either way it must stay actionable.
      _expectActionableCopy(
        wifiExportErrorText(failure),
        requireLinkReason: false,
      );
      expect(service.current.phase, ExportPhase.error);
      expect(await File(exportPath).exists(), isFalse);
      expect(await File('$exportPath.part').exists(), isFalse);
    },
  );

  test(
    'a close after the last byte still commits the complete file, then fails '
    'fast for the missing one',
    () async {
      const received = 1700000606;
      const pending = 1700000607;
      final receivedPath = await appTestExportPath(received);
      final pendingPath = await appTestExportPath(pending);
      addTearDown(() async {
        await _deleteIfExists(receivedPath);
        await _deleteIfExists('$receivedPath.part');
        await _deleteIfExists(pendingPath);
        await _deleteIfExists('$pendingPath.part');
      });

      final device = await _LoopbackWsDevice.start((conn, text) async {
        if (_requestFileId(text) != received) return;
        // The announced byte count arrives, but the device closes before its
        // 1A/0A. The bytes are already complete and verified: the close must
        // not throw that file away.
        conn.send(_rxFrame(0x1A, 0x07, _shortHeadPayload(received, 166)));
        conn.send(_rxFrame(0x1A, 0x08, _plainSlicePayload(0)));
        await conn.flush();
        await Future<void>.delayed(const Duration(milliseconds: 40));
        await conn.closeGracefully();
      });
      addTearDown(device.close);

      final service = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
        // Longer than the test: only the close can end the 1A/0A grace wait.
        fileDoneGrace: const Duration(seconds: 3),
      );
      addTearDown(service.dispose);

      final watch = Stopwatch()..start();
      final outcome = await _outcomeOf(
        service.transferFiles(
          endpoint: device.endpoint,
          files: [
            OfflineFileEntry(fileId: received, sizeBytes: 20),
            OfflineFileEntry(fileId: pending, sizeBytes: 40),
          ],
          useSsl: false,
        ),
        const Duration(seconds: 3),
      );
      watch.stop();
      await _settleProgress();

      final failure = _expectFastFailure(outcome, watch);
      _expectActionableCopy(wifiExportErrorText(failure));
      expect(await File(receivedPath).readAsBytes(), [
        0xbc,
        ...List<int>.filled(159, 1),
      ]);
      expect(await File('$receivedPath.part').exists(), isFalse);
      expect(service.current.savedPaths, [receivedPath]);
      expect(await File(pendingPath).exists(), isFalse);
      expect(await File('$pendingPath.part').exists(), isFalse);
    },
  );

  test('a close after the batch completed is not a failure', () async {
    const fileId = 1700000608;
    final exportPath = await appTestExportPath(fileId);
    addTearDown(() async {
      await _deleteIfExists(exportPath);
      await _deleteIfExists('$exportPath.part');
    });

    final device = await _LoopbackWsDevice.start((conn, text) async {
      final requested = _requestFileId(text);
      if (requested == fileId) {
        conn.send(_rxFrame(0x1A, 0x07, _shortHeadPayload(fileId, 166)));
        conn.send(_rxFrame(0x1A, 0x08, _plainSlicePayload(0)));
        conn.send(_rxFrame(0x1A, 0x0A, const []));
        return;
      }
      if (text == 'FINISH') {
        // The device drops the link as soon as the session is finished; every
        // file was already received, so this is not an export failure.
        await conn.closeGracefully();
      }
    });
    addTearDown(device.close);

    final service = WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
    );
    addTearDown(service.dispose);

    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 10));
    await _settleProgress();

    expect(saved, [exportPath]);
    expect(await File(exportPath).length(), 160);
    expect(service.current.phase, ExportPhase.done);
    expect(service.current.error, isNull);
    expect(events.where((e) => e.phase == ExportPhase.error), isEmpty);
    expect(await File('$exportPath.part').exists(), isFalse);
  });

  test('a cancel is not overridden by the WebSocket closing', () async {
    const first = 1700000609;
    const second = 1700000610;
    final firstPath = await appTestExportPath(first);
    final secondPath = await appTestExportPath(second);
    addTearDown(() async {
      await _deleteIfExists(firstPath);
      await _deleteIfExists('$firstPath.part');
      await _deleteIfExists(secondPath);
      await _deleteIfExists('$secondPath.part');
    });

    final device = await _LoopbackWsDevice.start((conn, text) async {
      final fileId = _requestFileId(text);
      if (fileId == first) {
        conn.send(_rxFrame(0x1A, 0x07, _shortHeadPayload(first, 166)));
        conn.send(_rxFrame(0x1A, 0x08, _plainSlicePayload(0)));
        conn.send(_rxFrame(0x1A, 0x0A, const []));
      } else if (fileId == second) {
        // Enough to commit nothing of the second file; no 1A/0A, no close.
        conn.send(_rxFrame(0x1A, 0x07, _shortHeadPayload(second, 332)));
        conn.send(_rxFrame(0x1A, 0x08, _plainSlicePayload(0)));
      }
    });
    addTearDown(device.close);

    final service = WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
      fileDoneGrace: const Duration(seconds: 3),
    );
    addTearDown(service.dispose);

    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final transfer = service.transferFiles(
      endpoint: device.endpoint,
      files: [
        OfflineFileEntry(fileId: first, sizeBytes: 20),
        OfflineFileEntry(fileId: second, sizeBytes: 40),
      ],
      useSsl: false,
    );
    // The result is awaited below; this only prevents an unhandled-error
    // window if the transfer fails before that point.
    transfer.ignore();

    await _waitForProgress(
      service,
      (p) => p.currentFileId == second && p.bytesReceived >= 160,
      label: 'file $second to report its 160 B',
    );

    final watch = Stopwatch()..start();
    await service.cancel();
    final saved = await transfer.timeout(const Duration(seconds: 6));
    watch.stop();
    // Let the cancel-triggered teardown close the channel: an onDone arriving
    // after the cancel must not replace the cancel state with an error.
    await Future<void>.delayed(const Duration(milliseconds: 300));

    expect(saved, [firstPath]);
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    expect(await File(firstPath).readAsBytes(), [
      0xbc,
      ...List<int>.filled(159, 1),
    ]);
    expect(await File('$firstPath.part').exists(), isFalse);
    expect(await File(secondPath).exists(), isFalse);
    expect(await File('$secondPath.part').exists(), isFalse);
    expect(service.current.phase, ExportPhase.idle);
    expect(service.current.message, '已取消导出');
    expect(service.current.error, isNull);
    expect(events.where((e) => e.phase == ExportPhase.error), isEmpty);
    expect(events.where((e) => e.phase == ExportPhase.done), isEmpty);
    expect(events.where((e) => e.savedPaths.contains(secondPath)), isEmpty);
  });
}

// ── failure assertions ────────────────────────────────────────────────────

/// Marker returned when the transfer is still running at the test deadline.
const _noResultYet = _PendingOutcome();

class _PendingOutcome {
  const _PendingOutcome();
}

Future<Object?> _outcomeOf(Future<List<String>> transfer, Duration limit) {
  final result = Completer<Object?>();
  transfer.then<void>(
    (saved) {
      if (!result.isCompleted) result.complete(saved);
    },
    onError: (Object error) {
      if (!result.isCompleted) result.complete(error);
    },
  );
  return result.future.timeout(limit, onTimeout: () => _noResultYet);
}

/// Asserts the transfer failed on its own, fast, and returns the thrown error.
Object _expectFastFailure(Object? outcome, Stopwatch watch) {
  expect(
    outcome,
    isNot(same(_noResultYet)),
    reason:
        'a lost WebSocket must fail the export instead of waiting for the '
        'per-file deadline',
  );
  expect(
    outcome,
    isNot(isA<List<String>>()),
    reason: 'an unfinished transfer must throw, not return saved paths',
  );
  expect(outcome, isNotNull);
  expect(
    watch.elapsed,
    lessThan(const Duration(seconds: 1)),
    reason: 'a dropped link must fail well before the 40 s+ per-file deadline',
  );
  return outcome!;
}

/// The text the user would see: one reason + one action, no raw exception.
void _expectActionableCopy(String text, {bool requireLinkReason = true}) {
  for (final marker in const <String>[
    'PlatformException',
    'Error Domain=',
    'Code=',
    'errno',
    '.dart:',
    '#0',
    'Instance of',
    'Bad state',
    'StateError',
    'TimeoutException',
    'SocketException',
    'WebSocketException',
    'HandshakeException',
    'closeCode',
  ]) {
    expect(
      text,
      isNot(contains(marker)),
      reason: 'raw exception marker $marker',
    );
  }
  expect(
    RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]').hasMatch(text),
    isTrue,
    reason: 'the status must be written in Chinese',
  );
  expect(
    text,
    anyOf(contains('重新导出'), contains('重试'), contains('重新开始'), contains('请确认')),
    reason: 'the status must tell the user what to do next',
  );
  expect(
    text,
    isNot(wifiExportGenericText),
    reason: 'a dropped link needs its own reason, not the generic fallback',
  );
  if (requireLinkReason) {
    expect(
      text,
      anyOf(
        contains('断开'),
        contains('中断'),
        contains('掉线'),
        contains('关闭'),
        contains('连接'),
      ),
      reason: 'the reason must name the lost connection',
    );
  }
}

// ── loopback WebSocket device ─────────────────────────────────────────────

typedef _OnDeviceText = Future<void> Function(_DeviceConn conn, String text);

/// A minimal RFC 6455 server on an ephemeral loopback port.
///
/// It is raw-socket on purpose: the tests need a close frame, a protocol
/// violation, and an abrupt TCP abort, which a `WebSocket` object cannot all
/// produce.
class _LoopbackWsDevice {
  _LoopbackWsDevice._(this._server, this.endpoint);

  final ServerSocket _server;
  final WifiEndpoint endpoint;
  final _connections = <_DeviceConn>[];
  bool _closed = false;

  static Future<_LoopbackWsDevice> start(_OnDeviceText onText) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final device = _LoopbackWsDevice._(
      server,
      WifiEndpoint(
        ssid: 'test',
        password: 'test',
        ip: '127.0.0.1',
        port: server.port,
      ),
    );
    server.listen((socket) {
      _DeviceConn.accept(socket)
          .then((conn) {
            device._connections.add(conn);
            conn.texts.listen((text) {
              if (device._closed) return;
              unawaited(
                onText(conn, text).catchError((Object _) {
                  // A scripted send after the peer closed is expected here.
                }),
              );
            });
          })
          .catchError((Object _) {
            // The handshake failed; the service will retry and fail on its own.
          });
    });
    return device;
  }

  Future<void> close() async {
    _closed = true;
    for (final conn in _connections) {
      conn.abort();
    }
    await _server.close();
  }
}

class _DeviceConn {
  _DeviceConn._(this._socket);

  static Future<_DeviceConn> accept(Socket socket) {
    final conn = _DeviceConn._(socket);
    final ready = Completer<_DeviceConn>();
    conn._ready = ready;
    socket.listen(
      (data) {
        try {
          conn._onData(data);
        } catch (_) {
          conn._finish();
        }
      },
      onError: (Object _) => conn._finish(),
      onDone: () => conn._finish(),
    );
    return ready.future;
  }

  final Socket _socket;
  late final Completer<_DeviceConn> _ready;
  final _pending = <int>[];
  // A single-subscriber controller buffers text that arrives before the
  // device's script subscribes.
  final _texts = StreamController<String>();
  bool _upgraded = false;
  bool _closedSocket = false;

  Stream<String> get texts => _texts.stream;

  void _onData(List<int> data) {
    _pending.addAll(data);
    if (!_upgraded) {
      final headerEnd = _headerEnd();
      if (headerEnd < 0) return;
      final request = utf8.decode(
        _pending.sublist(0, headerEnd),
        allowMalformed: true,
      );
      _pending.removeRange(0, headerEnd + 4);
      _upgraded = true;
      _writeUpgrade(request);
      if (!_ready.isCompleted) _ready.complete(this);
    }
    _parseFrames();
  }

  int _headerEnd() {
    for (var i = 0; i + 3 < _pending.length; i++) {
      if (_pending[i] == 13 &&
          _pending[i + 1] == 10 &&
          _pending[i + 2] == 13 &&
          _pending[i + 3] == 10) {
        return i;
      }
    }
    return -1;
  }

  void _writeUpgrade(String request) {
    final key = RegExp(
      r'sec-websocket-key:\s*(\S+)',
      caseSensitive: false,
    ).firstMatch(request)?.group(1);
    if (key == null) throw StateError('missing Sec-WebSocket-Key');
    final digest = SHA1Digest().process(
      Uint8List.fromList(
        utf8.encode('${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11'),
      ),
    );
    _socket.write(
      'HTTP/1.1 101 Switching Protocols\r\n'
      'Upgrade: websocket\r\n'
      'Connection: Upgrade\r\n'
      'Sec-WebSocket-Accept: ${base64Encode(digest)}\r\n\r\n',
    );
    unawaited(_socket.flush().catchError((Object _) {}));
  }

  void _parseFrames() {
    while (_pending.length >= 2) {
      final first = _pending[0];
      final second = _pending[1];
      final opcode = first & 0x0F;
      final masked = (second & 0x80) != 0;
      var length = second & 0x7F;
      var offset = 2;
      if (length == 126) {
        if (_pending.length < 4) return;
        length = (_pending[2] << 8) | _pending[3];
        offset = 4;
      } else if (length == 127) {
        if (_pending.length < 10) return;
        length = 0;
        for (var i = 0; i < 8; i++) {
          length = (length << 8) | _pending[2 + i];
        }
        offset = 10;
      }
      final maskLength = masked ? 4 : 0;
      if (_pending.length < offset + maskLength + length) return;
      final mask = masked
          ? _pending.sublist(offset, offset + 4)
          : const <int>[];
      final payload = _pending.sublist(
        offset + maskLength,
        offset + maskLength + length,
      );
      if (masked) {
        for (var i = 0; i < payload.length; i++) {
          payload[i] ^= mask[i % 4];
        }
      }
      _pending.removeRange(0, offset + maskLength + length);
      if (opcode == 0x1) {
        if (!_texts.isClosed) {
          _texts.add(utf8.decode(payload, allowMalformed: true));
        }
      } else if (opcode == 0x8) {
        _replyClose();
      }
    }
  }

  void _replyClose() {
    if (_closedSocket) return;
    _closedSocket = true;
    _socket.add(_serverFrame(0x8, const [0x03, 0xE8]));
    unawaited(
      _socket.close().catchError((Object _) {
        return _socket;
      }),
    );
    if (!_texts.isClosed) _texts.close();
  }

  /// Sends one binary message (an already framed device packet).
  void send(List<int> frame) {
    if (_closedSocket) return;
    _socket.add(_serverFrame(0x2, frame));
  }

  Future<void> flush() async {
    if (_closedSocket) return;
    try {
      await _socket.flush();
    } catch (_) {}
  }

  /// A normal WebSocket close frame, then TCP close.
  Future<void> closeGracefully() async {
    if (_closedSocket) return;
    _closedSocket = true;
    _socket.add(_serverFrame(0x8, const [0x03, 0xE8]));
    try {
      await _socket.flush();
    } catch (_) {}
    unawaited(
      _socket.close().catchError((Object _) {
        return _socket;
      }),
    );
    if (!_texts.isClosed) _texts.close();
  }

  /// Drops the TCP connection without a close handshake.
  void abort() {
    if (_closedSocket) return;
    _closedSocket = true;
    _socket.destroy();
    if (!_texts.isClosed) _texts.close();
  }

  /// Sends a frame with RSV1 set, which is a protocol violation (close 1002).
  Future<void> protocolFailure() async {
    if (_closedSocket) return;
    _closedSocket = true;
    _socket.add(const [0xC1, 0x02, 0x68, 0x69]);
    try {
      await _socket.flush();
    } catch (_) {}
    await Future<void>.delayed(const Duration(milliseconds: 30));
    _socket.destroy();
    if (!_texts.isClosed) _texts.close();
  }

  void _finish() {
    if (!_ready.isCompleted) {
      _ready.completeError(StateError('handshake failed'));
    }
    if (!_texts.isClosed) _texts.close();
    _socket.destroy();
  }
}

/// Server-side (unmasked) WebSocket frame.
List<int> _serverFrame(int opcode, List<int> payload) {
  final out = <int>[0x80 | opcode];
  final length = payload.length;
  if (length < 126) {
    out.add(length);
  } else if (length <= 0xFFFF) {
    out
      ..add(126)
      ..add((length >> 8) & 0xFF)
      ..add(length & 0xFF);
  } else {
    out.add(127);
    for (var shift = 56; shift >= 0; shift -= 8) {
      out.add((length >> shift) & 0xFF);
    }
  }
  out.addAll(payload);
  return out;
}

// ── polling helpers ───────────────────────────────────────────────────────

Future<void> _waitForProgress(
  WifiExportService service,
  bool Function(ExportProgress progress) predicate, {
  required String label,
  Duration timeout = const Duration(seconds: 5),
}) async {
  final stopwatch = Stopwatch()..start();
  while (!predicate(service.current)) {
    if (stopwatch.elapsed > timeout) {
      throw TestFailure(
        'timed out after ${timeout.inMilliseconds} ms waiting for $label; '
        'current: ${_describeProgress(service.current)}',
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

String _describeProgress(ExportProgress p) =>
    'phase=${p.phase} file=${p.currentFileId} '
    'received=${p.bytesReceived}/${p.bytesExpected} '
    'message="${p.message}" error=${p.error}';

/// Lets broadcast progress events queued right before a future completed be
/// delivered before assertions inspect the collected list.
Future<void> _settleProgress() => Future<void>.delayed(Duration.zero);

// ── frame builders ────────────────────────────────────────────────────────

int? _requestFileId(String message) {
  final cleaned = message.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
  if (cleaned.length != 36) return null;
  final bytes = <int>[
    for (var i = 0; i < 18; i++)
      int.parse(cleaned.substring(i * 2, i * 2 + 2), radix: 16),
  ];
  if (bytes[5] != 0x1A || bytes[6] != 0x07) return null;
  return bytes[13] | (bytes[14] << 8) | (bytes[15] << 16) | (bytes[16] << 24);
}

/// RX framing: `09 FF 00 00 | status | type | id | len u16 | payload | csum`.
Uint8List _rxFrame(int cmdType, int cmdId, List<int> payload) {
  final totalLength = 10 + payload.length;
  final bytes = <int>[
    0x09,
    0xFF,
    0x00,
    0x00,
    0x01,
    cmdType,
    cmdId,
    totalLength & 0xFF,
    (totalLength >> 8) & 0xFF,
    ...payload,
  ];
  var sum = 0;
  for (final b in bytes) {
    sum = (sum + (b & 0xFF)) & 0xFF;
  }
  bytes.add(sum);
  return Uint8List.fromList(bytes);
}

/// 17 B head: fileId @0, size @4 (both relative to the payload).
Uint8List _shortHeadPayload(int fileId, int fileSize) {
  final payload = Uint8List(17);
  _writeU32(payload, 0, fileId);
  _writeU32(payload, 4, fileSize);
  return payload;
}

/// One 160 B plaintext Opus frame in the 166 B transport unit:
/// seq(4) + flags(1) + data(160) + pad(1), data starts with the 0xbc TOC.
Uint8List _plainSlicePayload(int seq) {
  final payload = Uint8List(166);
  _writeU32(payload, 0, seq);
  payload[4] = 0;
  payload[5] = 0xbc;
  payload.fillRange(6, 166, seq + 1);
  return payload;
}

void _writeU32(Uint8List target, int offset, int value) {
  target[offset] = value & 0xFF;
  target[offset + 1] = (value >> 8) & 0xFF;
  target[offset + 2] = (value >> 16) & 0xFF;
  target[offset + 3] = (value >> 24) & 0xFF;
}

Future<void> _deleteIfExists(String path) async {
  try {
    final file = File(path);
    if (await file.exists()) await file.delete();
  } catch (_) {}
}
