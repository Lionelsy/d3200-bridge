// Adversarial reachability polling cases for the device SoftAP.
//
// All probes are injected fakes; no test touches a real network interface.
// The cases attack cancellation that races a new session clearing the
// session-level flag, timeout budgets shorter than the probe interval,
// timers left active after success/timeout/cancel, a probe that fails after
// the deadline, phase transitions during a wait and concurrent waits.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';

late AppTestRoot _root;

Future<void> _clearRoot() async {
  if (!await _root.root.exists()) return;
  await for (final entity in _root.root.list(followLinks: false)) {
    await entity.delete(recursive: true);
  }
}

Future<void> _waitUntil(
  bool Function() condition, {
  required String reason,
  Duration timeout = const Duration(seconds: 5),
}) async {
  if (condition()) return;
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

WifiEndpoint _endpoint() => WifiEndpoint(
  ssid: 'test-softap',
  password: 'test-password',
  ip: '192.168.4.1',
  port: 4433,
);

WifiExportService _service({
  Stream<DecodedPacket>? packets,
  Future<void> Function(List<int> frame)? bleWrite,
}) => WifiExportService(
  blePackets: packets ?? const Stream<DecodedPacket>.empty(),
  bleWrite: bleWrite ?? (_) async {},
  fileDoneGrace: Duration.zero,
);

class _TrackedTimer implements Timer {
  _TrackedTimer(this._inner);

  final Timer _inner;

  @override
  void cancel() => _inner.cancel();

  @override
  bool get isActive => _inner.isActive;

  @override
  int get tick => _inner.tick;
}

ZoneSpecification _trackTimers(List<_TrackedTimer> timers) => ZoneSpecification(
  createTimer: (self, parent, zone, duration, callback) {
    final timer = _TrackedTimer(parent.createTimer(zone, duration, callback));
    timers.add(timer);
    return timer;
  },
  createPeriodicTimer: (self, parent, zone, period, callback) {
    final timer = _TrackedTimer(
      parent.createPeriodicTimer(zone, period, callback),
    );
    timers.add(timer);
    return timer;
  },
);

class _FakeBlePackets {
  static const int replyPort = 4433;

  final StreamController<DecodedPacket> _controller =
      StreamController<DecodedPacket>.broadcast(sync: true);

  Stream<DecodedPacket> get stream => _controller.stream;

  Future<void> dispose() => _controller.close();

  Future<void> write(List<int> frame) async {
    if (frame.length < 7) return;
    if (frame[5] != RxCmd.transportType || frame[6] != RxCmd.wifiConfigId) {
      return;
    }
    if (!_controller.isClosed) {
      final raw = Uint8List(17);
      raw[4] = 0x01;
      raw[5] = RxCmd.transportType;
      raw[6] = RxCmd.wifiConfigId;
      raw[9] = 1;
      raw[10] = 4;
      raw[11] = 168;
      raw[12] = 192;
      raw[13] = replyPort & 0xFF;
      raw[14] = (replyPort >> 8) & 0xFF;
      _controller.add(
        DecodedPacket(
          raw: raw,
          statusByte: 0x01,
          cmdType: RxCmd.transportType,
          cmdId: RxCmd.wifiConfigId,
          payload: Uint8List(0),
        ),
      );
    }
  }
}

class _LoopbackDevice {
  _LoopbackDevice._(this._server, this.endpoint);

  final HttpServer _server;
  final WifiEndpoint endpoint;
  final List<WebSocket> _sockets = [];
  bool _closed = false;

  static Future<_LoopbackDevice> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final device = _LoopbackDevice._(
      server,
      WifiEndpoint(
        ssid: 'test',
        password: 'test',
        ip: '127.0.0.1',
        port: server.port,
      ),
    );
    server.listen((request) {
      unawaited(() async {
        try {
          final ws = await WebSocketTransformer.upgrade(request);
          device._sockets.add(ws);
          ws.listen(
            (message) {
              if (device._closed || message is! String) return;
              final fileId = _requestFileId(message);
              if (fileId == null) return;
              ws.add(_rxFrame(0x1A, 0x07, _shortHeadPayload(fileId, 166)));
              ws.add(_rxFrame(0x1A, 0x08, _plainSlicePayload(0)));
              ws.add(_rxFrame(0x1A, 0x0A, const []));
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
        await socket.close();
      } catch (_) {}
    }
    await _server.close(force: true);
  }
}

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

Uint8List _shortHeadPayload(int fileId, int fileSize) {
  final payload = Uint8List(17);
  _writeU32(payload, 0, fileId);
  _writeU32(payload, 4, fileSize);
  return payload;
}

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_probe_adv_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    HttpOverrides.global = null;
    await _clearRoot();
  });

  test(
    'cancel then a new session clearing the flag still stops the wait',
    () async {
      final ble = _FakeBlePackets();
      addTearDown(ble.dispose);
      final service = _service(packets: ble.stream, bleWrite: ble.write);
      addTearDown(service.dispose);
      final probeGate = Completer<bool>();
      var calls = 0;

      final waitFuture = service.waitForSoftApNetwork(
        endpoint: _endpoint(),
        interval: const Duration(milliseconds: 50),
        timeout: const Duration(seconds: 5),
        probe: (probed) {
          calls++;
          if (calls == 1) return probeGate.future;
          return Future<bool>.value(true);
        },
      );
      await _waitUntil(() => calls == 1, reason: 'first probe pending');

      // Do not await cancel: the synchronous part of openSoftAp clears the
      // session-level cancellation flag before the wait coroutine resumes.
      final cancelFuture = service.cancel();
      final openFuture = service.openSoftAp(
        ssid: 'WiFi-probe-epoch',
        password: 'pw',
        timeout: const Duration(seconds: 2),
        startupDelay: Duration.zero,
      );
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 20), () {
          if (!probeGate.isCompleted) probeGate.complete(false);
        }),
      );

      final ok = await waitFuture.timeout(const Duration(seconds: 1));
      expect(ok, isFalse);
      await cancelFuture.timeout(const Duration(milliseconds: 500));
      final ep = await openFuture.timeout(const Duration(seconds: 2));
      expect(ep.ip, '192.168.4.1');
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(
        calls,
        1,
        reason: 'a new openSoftAp must not revive a cancelled wait loop',
      );
    },
  );

  test(
    'a timeout shorter than the probe interval stays bounded with no timers',
    () async {
      final service = _service();
      addTearDown(service.dispose);

      final timers = <_TrackedTimer>[];
      final watch = Stopwatch()..start();
      final ok = await runZoned(
        () => service.waitForSoftApNetwork(
          endpoint: _endpoint(),
          interval: const Duration(seconds: 5),
          timeout: const Duration(milliseconds: 80),
          probe: (probed) async => false,
        ),
        zoneSpecification: _trackTimers(timers),
      );
      watch.stop();
      expect(ok, isFalse);
      expect(
        watch.elapsed,
        greaterThanOrEqualTo(const Duration(milliseconds: 50)),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(timers.where((timer) => timer.isActive), isEmpty);

      final hangTimers = <_TrackedTimer>[];
      var hangCalls = 0;
      final hangWatch = Stopwatch()..start();
      final hangOk = await runZoned(
        () => service.waitForSoftApNetwork(
          endpoint: _endpoint(),
          interval: const Duration(seconds: 5),
          timeout: const Duration(milliseconds: 80),
          probe: (probed) {
            hangCalls++;
            return Completer<bool>().future;
          },
        ),
        zoneSpecification: _trackTimers(hangTimers),
      );
      hangWatch.stop();
      expect(hangOk, isFalse);
      expect(hangCalls, greaterThanOrEqualTo(1));
      expect(hangWatch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(hangTimers.where((timer) => timer.isActive), isEmpty);
    },
  );

  test(
    'successful waits cancel their long interval and timeout timers',
    () async {
      final service = _service();
      addTearDown(service.dispose);

      final firstTimers = <_TrackedTimer>[];
      final firstOk = await runZoned(
        () => service.waitForSoftApNetwork(
          endpoint: _endpoint(),
          interval: const Duration(seconds: 5),
          timeout: const Duration(seconds: 10),
          probe: (probed) async => true,
        ),
        zoneSpecification: _trackTimers(firstTimers),
      );
      expect(firstOk, isTrue);
      expect(firstTimers.where((timer) => timer.isActive), isEmpty);

      final secondTimers = <_TrackedTimer>[];
      var calls = 0;
      final secondOk = await runZoned(
        () => service.waitForSoftApNetwork(
          endpoint: _endpoint(),
          interval: const Duration(milliseconds: 20),
          timeout: const Duration(seconds: 10),
          probe: (probed) async {
            calls++;
            return calls >= 2;
          },
        ),
        zoneSpecification: _trackTimers(secondTimers),
      );
      expect(secondOk, isTrue);
      expect(calls, 2);
      expect(secondTimers.where((timer) => timer.isActive), isEmpty);
    },
  );

  test('a probe failure arriving after the deadline is swallowed', () async {
    final service = _service();
    addTearDown(service.dispose);
    final gate = Completer<bool>();
    final uncaught = <Object>[];
    bool? ok;
    await runZonedGuarded(
      () async {
        ok = await service.waitForSoftApNetwork(
          endpoint: _endpoint(),
          interval: const Duration(milliseconds: 20),
          timeout: const Duration(milliseconds: 50),
          probe: (probed) => gate.future,
        );
        gate.completeError(StateError('late probe failure'));
        await Future<void>.delayed(const Duration(milliseconds: 30));
      },
      (error, stack) {
        uncaught.add(error);
      },
    );
    expect(ok, isFalse);
    expect(uncaught, isEmpty);
  });

  test(
    'a phase change during the wait stops polling before the timeout',
    () async {
      final device = await _LoopbackDevice.start();
      addTearDown(device.close);
      final service = _service();
      addTearDown(service.dispose);
      var calls = 0;

      final waitFuture = service.waitForSoftApNetwork(
        endpoint: _endpoint(),
        interval: const Duration(milliseconds: 30),
        timeout: const Duration(seconds: 3),
        probe: (probed) async {
          calls++;
          return false;
        },
      );
      await _waitUntil(() => calls >= 1, reason: 'first probe ran');

      final watch = Stopwatch()..start();
      final saved = await service
          .transferFiles(
            endpoint: device.endpoint,
            files: [OfflineFileEntry(fileId: 1719000001, sizeBytes: 20)],
            useSsl: false,
          )
          .timeout(const Duration(seconds: 8));
      final ok = await waitFuture.timeout(const Duration(seconds: 2));
      watch.stop();

      expect(saved, [_root.exportPath(1719000001)]);
      expect(ok, isFalse);
      expect(watch.elapsed, lessThan(const Duration(milliseconds: 1500)));
      expect(calls, lessThan(5));
    },
  );

  test('two concurrent waits resolve independently', () async {
    final service = _service();
    addTearDown(service.dispose);
    final gate = Completer<bool>();

    final fast = service.waitForSoftApNetwork(
      endpoint: _endpoint(),
      interval: const Duration(milliseconds: 10),
      timeout: const Duration(seconds: 1),
      probe: (probed) async => true,
    );
    final pending = service.waitForSoftApNetwork(
      endpoint: _endpoint(),
      interval: const Duration(milliseconds: 10),
      timeout: const Duration(milliseconds: 60),
      probe: (probed) => gate.future,
    );

    final fastResult = await fast.timeout(const Duration(seconds: 1));
    final pendingResult = await pending.timeout(const Duration(seconds: 1));
    expect(fastResult, isTrue);
    expect(pendingResult, isFalse);
    if (!gate.isCompleted) gate.complete(true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
  });
}
