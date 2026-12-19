// Wi-Fi 导出服务的资源生命周期与取消代次契约。
//
// 覆盖三类只靠「导出成功」用例看不见的缺陷：
//  1. `openSoftAp` 的任何失败退出路径（等待 1A05 超时、设备拒绝、BLE 写失败）都必须
//     释放对 `blePackets` 的订阅，否则服务对象被丢弃后仍挂着监听、再次导出还会收到
//     重复事件；
//  2. 取消是一次性事件，而「取消标志」会被下一次 `openSoftAp` 清空：旧协程必须按它
//     启动时捕获的代次判断，不能因为新会话清空了标志就继续重试连接、把资源（UDP 保活
//     定时器）泄漏到新会话里；
//  3. 写 `.part` 失败（磁盘满/写入异常）必须快速失败，只清理本次尝试自己的产物，绝不
//     触碰已提交的 `.opus`，也不能让导出挂到文件级 30 s+ 截止。
//
// 所有本地端口都用 port 0（系统分配），不连真实的 127.0.0.1:17890。

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/commands.dart';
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
    _testRoot = await installAppTestRoot('anker_wifi_lifecycle_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_testRoot);
  });

  setUp(() {
    // flutter_test 默认把所有 HttpClient 换成「永远 400」的 mock；本文件要
    // 连自己的 loopback 假设备，恢复真实实现。
    HttpOverrides.global = null;
  });

  group('openSoftAp 释放 BLE 订阅', () {
    test('等待 1A05 超时：取消订阅，不留下永久监听', () async {
      final ble = _FakeBlePackets();
      final service = WifiExportService(
        blePackets: ble.stream,
        bleWrite: (_) async {},
      );
      // 超时路径上 1A05 的 completer 永远没有结果；dispose() 会给它补一个
      // 无人接收的错误（与本用例无关的既有行为），所以这里只关闭假 BLE 通道。
      addTearDown(ble.dispose);

      await expectLater(
        service.openSoftAp(
          ssid: 'WiFi-lifecycle-1',
          password: 'p',
          timeout: const Duration(milliseconds: 120),
          startupDelay: Duration.zero,
        ),
        throwsA(isA<WifiExportFailure>()),
      );

      expect(
        ble.hasListener,
        isFalse,
        reason: '超时退出后必须取消对 blePackets 的订阅（否则服务对象被丢弃也仍在监听）',
      );
    });

    test('设备拒绝 1A05：取消订阅', () async {
      final ble = _FakeBlePackets(reply: _FakeWifiReply.rejected);
      final service = WifiExportService(
        blePackets: ble.stream,
        bleWrite: ble.write,
      );
      addTearDown(service.dispose);

      await expectLater(
        service.openSoftAp(
          ssid: 'WiFi-lifecycle-2',
          password: 'p',
          timeout: const Duration(seconds: 2),
          startupDelay: Duration.zero,
        ),
        throwsA(isA<StateError>()),
      );

      expect(ble.hasListener, isFalse, reason: '设备拒绝也是一次失败退出，同样不得泄漏订阅');
      await ble.dispose();
    });

    test('BLE 写失败：取消订阅', () async {
      final ble = _FakeBlePackets();
      final service = WifiExportService(
        blePackets: ble.stream,
        bleWrite: (_) async => throw StateError('BLE 写失败'),
      );
      // 同超时路径：completer 没有结果，不调用会补发错误的 dispose()。
      addTearDown(ble.dispose);

      await expectLater(
        service.openSoftAp(
          ssid: 'WiFi-lifecycle-3',
          password: 'p',
          timeout: const Duration(seconds: 2),
          startupDelay: Duration.zero,
        ),
        throwsA(isA<StateError>()),
      );

      expect(ble.hasListener, isFalse, reason: '发送 1A05 失败时也必须释放订阅');
    });

    test('成功路径：返回设备给的 IP:port，且不留订阅', () async {
      final ble = _FakeBlePackets(reply: _FakeWifiReply.ready);
      final service = WifiExportService(
        blePackets: ble.stream,
        bleWrite: ble.write,
      );
      addTearDown(service.dispose);

      final endpoint = await service.openSoftAp(
        ssid: 'WiFi-lifecycle-4',
        password: 'p',
        timeout: const Duration(seconds: 2),
        startupDelay: Duration.zero,
      );

      expect(endpoint.ip, '192.168.4.1');
      expect(endpoint.port, _FakeBlePackets.replyPort);
      expect(ble.hasListener, isFalse, reason: '拿到 1A05 回包后即可停止监听，等待期间只有这一次订阅');
      await ble.dispose();
    });
  });

  group('取消代次', () {
    test('取消后新会话清空取消标志，旧连接不再重试', () async {
      final badServer = await _BadUpgradeServer.start();
      addTearDown(badServer.close);
      final ble = _FakeBlePackets(reply: _FakeWifiReply.ready);
      final service = WifiExportService(
        blePackets: ble.stream,
        bleWrite: ble.write,
      );
      addTearDown(service.dispose);

      final timers = <_TrackedTimer>[];
      late Future<List<String>> transfer;
      late List<String> saved;
      Object? failure;
      await runZoned(
        () async {
          transfer = service.transferFiles(
            endpoint: WifiEndpoint(
              ssid: 'WiFi-lifecycle-5',
              password: 'p',
              ip: '127.0.0.1',
              port: badServer.port,
            ),
            files: [OfflineFileEntry(fileId: 1700000801, sizeBytes: 20)],
            useSsl: false,
          );
          try {
            // 第一次连接尝试必定失败（对端回 400，不升级协议）。旧协程会在这里
            // 进入 500 ms 的重试等待。
            await waitUntil(
              () => badServer.connections >= 1,
              reason: '第一次 WebSocket 连接尝试到达假设备',
            );
            await service.cancel();
            // 新一次导出开始：openSoftAp 会清空「本会话已取消」标志。
            final endpoint = await service.openSoftAp(
              ssid: 'WiFi-lifecycle-5',
              password: 'p',
              timeout: const Duration(seconds: 2),
              startupDelay: Duration.zero,
            );
            expect(endpoint.port, _FakeBlePackets.replyPort);
            // 旧协程必须按自己的代次立刻退出，而不是再试第 2、3 次。
            // 预算按最坏情况留足：每次失败尝试的 sink.close() 各带 1 s 上限。
            saved = await transfer.timeout(const Duration(seconds: 8));
          } catch (error) {
            failure = error;
          }
        },
        zoneSpecification: ZoneSpecification(
          createPeriodicTimer:
              (
                Zone self,
                ZoneDelegate parent,
                Zone zone,
                Duration period,
                void Function(Timer) callback,
              ) {
                final tracked = _TrackedTimer(
                  parent.createPeriodicTimer(zone, period, callback),
                );
                timers.add(tracked);
                return tracked;
              },
        ),
      );

      expect(failure, isNull, reason: '取消应以空结果结束，而不是抛异常：$failure');
      expect(saved, isEmpty, reason: '取消的导出不得返回任何已保存路径');
      expect(badServer.connections, 1, reason: '取消后即使新会话清空了取消标志，旧连接也不得再发起重试');
      expect(
        service.current.phase,
        ExportPhase.awaitJoin,
        reason: '旧取消协程收尾不得改写新会话已发布的进度',
      );
      expect(service.current.error, isNull, reason: '取消不是错误');
      expect(
        timers.where((timer) => !timer.cancelled),
        isEmpty,
        reason: '旧协程退出后不得残留 UDP 保活等周期定时器',
      );
    });
  });

  group('写入失败', () {
    test('写 .part 失败：快速失败、保留已提交 .opus、不动别人的 .part', () async {
      const fileId = 1700000802;
      final exportPath = await appTestExportPath(fileId);
      final partPath = '$exportPath.part';
      final committed = File(exportPath);
      final partDirectory = Directory(partPath);
      addTearDown(() async {
        await _deleteRecursively(partPath);
        await _deleteRecursively(exportPath);
      });

      // 已有一份完整的导出（上一次成功的结果），本次失败的重试绝不能碰它。
      final sentinel = List<int>.generate(64, (index) => index);
      await committed.parent.create(recursive: true);
      await committed.writeAsBytes(sentinel);
      // 用目录占住 `.part` 路径：写盘必然失败，且它不是本次尝试创建的文件。
      await partDirectory.create(recursive: true);

      final device = await _LoopbackWsDevice.start((conn, text) async {
        if (_requestFileId(text) != fileId) return;
        conn.send(_rxFrame(0x1A, 0x07, _shortHeadPayload(fileId, 166)));
        conn.send(_rxFrame(0x1A, 0x08, _plainSlicePayload(0)));
        await conn.flush();
      });
      addTearDown(device.close);

      final service = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
        fileDoneGrace: Duration.zero,
      );
      addTearDown(service.dispose);

      final watch = Stopwatch()..start();
      final outcome = await _outcomeOf(
        service.transferFiles(
          endpoint: device.endpoint,
          files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
          useSsl: false,
        ),
        const Duration(seconds: 8),
      );
      watch.stop();

      expect(
        outcome,
        isNot(same(_stillRunning)),
        reason: '写盘失败必须让导出结束，不能挂在 flush()/close() 上等文件级截止',
      );
      expect(outcome, isNot(isA<List<String>>()), reason: '写盘失败必须让导出失败，不能当成成功');
      expect(
        watch.elapsed,
        lessThan(const Duration(seconds: 8)),
        reason: '必须在文件级 30 s+ 截止之前快速失败',
      );
      expect(service.current.phase, ExportPhase.error);
      expect(service.current.error, wifiExportGenericText);
      expect(
        await committed.readAsBytes(),
        sentinel,
        reason: '失败的重试不得覆盖、截断或删除已提交的 .opus',
      );
      expect(
        await partDirectory.exists(),
        isTrue,
        reason: '本次尝试只能清理自己的 .part 文件，不得删除/重命名别人的条目',
      );
      expect(service.current.savedPaths, isEmpty);
    });
  });

  group('UDP 保活定时器', () {
    test('正常导出结束后周期定时器被取消', () async {
      const fileId = 1700000803;
      final exportPath = await appTestExportPath(fileId);
      addTearDown(() async {
        await _deleteRecursively('$exportPath.part');
        await _deleteRecursively(exportPath);
      });

      final device = await _LoopbackWsDevice.start((conn, text) async {
        if (_requestFileId(text) == fileId) {
          conn.send(_rxFrame(0x1A, 0x07, _shortHeadPayload(fileId, 166)));
          conn.send(_rxFrame(0x1A, 0x08, _plainSlicePayload(0)));
          conn.send(_rxFrame(0x1A, 0x0A, const []));
          return;
        }
        if (text == 'FINISH') {
          await conn.closeGracefully();
        }
      });
      addTearDown(device.close);

      final service = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
      );
      addTearDown(service.dispose);

      final timers = <_TrackedTimer>[];
      final saved = await runZoned(
        () => service.transferFiles(
          endpoint: device.endpoint,
          files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
          useSsl: false,
        ),
        zoneSpecification: ZoneSpecification(
          createPeriodicTimer:
              (
                Zone self,
                ZoneDelegate parent,
                Zone zone,
                Duration period,
                void Function(Timer) callback,
              ) {
                final tracked = _TrackedTimer(
                  parent.createPeriodicTimer(zone, period, callback),
                );
                timers.add(tracked);
                return tracked;
              },
        ),
      );

      expect(saved, [exportPath]);
      expect(timers, isNotEmpty, reason: '导出会话会启动 UDP 保活');
      expect(
        timers.where((timer) => !timer.cancelled),
        isEmpty,
        reason: '导出结束后必须取消保活定时器，不得每秒向 32003 持续发包',
      );
    });
  });
}

// ── 假 BLE 通道 ──────────────────────────────────────────────────────────

enum _FakeWifiReply { none, ready, rejected }

/// 同步广播的假 `blePackets`：`bleWrite` 里直接回包，没有可竞争的投递窗口。
class _FakeBlePackets {
  _FakeBlePackets({this.reply = _FakeWifiReply.none});

  static const int replyPort = 4433;

  final _FakeWifiReply reply;
  final StreamController<DecodedPacket> _controller =
      StreamController<DecodedPacket>.broadcast(sync: true);

  Stream<DecodedPacket> get stream => _controller.stream;
  bool get hasListener => _controller.hasListener;

  Future<void> dispose() => _controller.close();

  Future<void> write(List<int> frame) async {
    // TX 帧布局：magic[0..4] | cmdType[5] | cmdId[6] | …
    if (frame.length < 7) return;
    if (frame[5] != RxCmd.transportType || frame[6] != RxCmd.wifiConfigId) {
      return;
    }
    switch (reply) {
      case _FakeWifiReply.none:
        return;
      case _FakeWifiReply.ready:
        _controller.add(_wifiConfigReply(success: true));
      case _FakeWifiReply.rejected:
        _controller.add(_wifiConfigReply(success: false));
    }
  }
}

/// `1A/05` 回包：IP 192.168.4.1、port 4433（raw[9..14]）。
DecodedPacket _wifiConfigReply({required bool success}) {
  final raw = Uint8List(17);
  final status = success ? 0x01 : 0x00;
  raw[4] = status;
  raw[5] = RxCmd.transportType;
  raw[6] = RxCmd.wifiConfigId;
  raw[9] = 1;
  raw[10] = 4;
  raw[11] = 168;
  raw[12] = 192;
  raw[13] = _FakeBlePackets.replyPort & 0xFF;
  raw[14] = (_FakeBlePackets.replyPort >> 8) & 0xFF;
  return DecodedPacket(
    raw: raw,
    statusByte: status,
    cmdType: RxCmd.transportType,
    cmdId: RxCmd.wifiConfigId,
    payload: Uint8List(0),
  );
}

// ── 周期定时器跟踪（检测 UDP 保活泄漏） ─────────────────────────────────

class _TrackedTimer implements Timer {
  _TrackedTimer(this._inner);

  final Timer _inner;
  bool cancelled = false;

  @override
  void cancel() {
    cancelled = true;
    _inner.cancel();
  }

  @override
  bool get isActive => _inner.isActive;

  @override
  int get tick => _inner.tick;
}

// ── 只回 400、永不升级的假 WS 设备 ───────────────────────────────────────

/// 接受 TCP 连接后立刻回 `HTTP/1.1 400`，让每次连接尝试都快速失败。
class _BadUpgradeServer {
  _BadUpgradeServer._(this._server) {
    _server.listen((socket) {
      connections++;
      socket.write(
        'HTTP/1.1 400 Bad Request\r\n'
        'Content-Length: 0\r\n'
        'Connection: close\r\n'
        '\r\n',
      );
      unawaited(
        socket
            .flush()
            .then<void>((_) => socket.destroy(), onError: (Object _) {})
            .catchError((Object _) {}),
      );
    });
  }

  final ServerSocket _server;
  int connections = 0;

  int get port => _server.port;

  static Future<_BadUpgradeServer> start() async => _BadUpgradeServer._(
    await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
  );

  Future<void> close() => _server.close();
}

// ── loopback WebSocket 假设备（最小 RFC 6455 服务端） ────────────────────

typedef _OnDeviceText = Future<void> Function(_DeviceConn conn, String text);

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
                  // 对端已关闭时脚本化的发送是预期情况。
                }),
              );
            });
          })
          .catchError((Object _) {
            // 握手失败：被测服务会自行重试并失败。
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
    unawaited(_socket.close().catchError((Object _) => _socket));
    if (!_texts.isClosed) _texts.close();
  }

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

  Future<void> closeGracefully() async {
    if (_closedSocket) return;
    _closedSocket = true;
    _socket.add(_serverFrame(0x8, const [0x03, 0xE8]));
    try {
      await _socket.flush();
    } catch (_) {}
    unawaited(_socket.close().catchError((Object _) => _socket));
    if (!_texts.isClosed) _texts.close();
  }

  void abort() {
    if (_closedSocket) return;
    _closedSocket = true;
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

// ── 帧构造 ───────────────────────────────────────────────────────────────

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

/// RX 帧：`09 FF 00 00 | status | type | id | len u16 | payload | csum`。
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

/// 17 B 文件头：fileId @0、size @4（相对 payload）。
Uint8List _shortHeadPayload(int fileId, int fileSize) {
  final payload = Uint8List(17);
  _writeU32(payload, 0, fileId);
  _writeU32(payload, 4, fileSize);
  return payload;
}

/// 一个 160 B 明文 Opus 帧，放在 166 B 传输单元里：
/// seq(4) + flags(1) + data(160) + pad(1)，data 以 0xbc TOC 开头。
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

Future<void> _deleteRecursively(String path) async {
  try {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.directory) {
      await Directory(path).delete(recursive: true);
    } else if (type != FileSystemEntityType.notFound) {
      await File(path).delete();
    }
  } catch (_) {}
}

// ── 条件等待（不 sleep 赌时序） ──────────────────────────────────────────

/// 竞速占位：超过预算仍未结束。
const _stillRunning = _PendingOutcome();

class _PendingOutcome {
  const _PendingOutcome();
}

/// 有界等待一个导出结果（成功路径或异常），超时返回 [_stillRunning]。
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
  return result.future.timeout(limit, onTimeout: () => _stillRunning);
}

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
