// Reachability polling for the device SoftAP.
//
// All probes are injected fakes; no test touches a real network interface.
// Timing assertions use real timers with millisecond-scale budgets, and the
// loopback transfer checks bind an ephemeral port on 127.0.0.1.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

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

WifiEndpoint _endpoint() => WifiEndpoint(
  ssid: 'test-softap',
  password: 'test-password',
  ip: '192.168.4.1',
  port: 4433,
);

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

ZoneSpecification _trackTimers(List<_TrackedTimer> timers) =>
    ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        final timer = _TrackedTimer(parent.createTimer(zone, duration, callback));
        timers.add(timer);
        return timer;
      },
    );

class _LoopbackDevice {
  _LoopbackDevice._(this._server, this.endpoint);

  final HttpServer _server;
  final WifiEndpoint endpoint;
  final List<WebSocket> _sockets = [];
  bool _closed = false;

  static Future<_LoopbackDevice> start({required bool serve}) async {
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
              if (device._closed || !serve || message is! String) return;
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
          // The peer may close before the upgrade completes.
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

WifiExportService _service() => WifiExportService(
  blePackets: const Stream<DecodedPacket>.empty(),
  bleWrite: (_) async {},
  fileDoneGrace: Duration.zero,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_probe_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    HttpOverrides.global = null;
    await _clearRoot();
  });

  test('probe cadence and budget constants are bounded', () {
    expect(
      WifiExportService.softApProbeInterval,
      greaterThanOrEqualTo(const Duration(milliseconds: 1000)),
    );
    expect(
      WifiExportService.softApProbeInterval,
      lessThanOrEqualTo(const Duration(milliseconds: 2000)),
    );
    expect(WifiExportService.softApProbeTimeout, greaterThan(Duration.zero));
    expect(WifiExportService.softApProbeTimeout.isNegative, isFalse);
    expect(
      WifiExportService.softApProbeTimeout,
      greaterThanOrEqualTo(const Duration(seconds: 30)),
    );
    expect(
      WifiExportService.softApProbeTimeout,
      lessThanOrEqualTo(const Duration(minutes: 10)),
    );
  });

  test('a probe that is already true returns immediately', () async {
    final service = _service();
    addTearDown(service.dispose);
    final endpoint = _endpoint();
    var calls = 0;
    final watch = Stopwatch()..start();
    final ok = await service.waitForSoftApNetwork(
      endpoint: endpoint,
      interval: const Duration(milliseconds: 5),
      timeout: const Duration(seconds: 1),
      probe: (probed) async {
        calls++;
        expect(probed, same(endpoint));
        return true;
      },
    );
    watch.stop();
    expect(ok, isTrue);
    expect(calls, 1);
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 500)));
  });

  test('polling returns true when a later probe succeeds', () async {
    final service = _service();
    addTearDown(service.dispose);
    var calls = 0;
    final ok = await service.waitForSoftApNetwork(
      endpoint: _endpoint(),
      interval: const Duration(milliseconds: 5),
      timeout: const Duration(seconds: 1),
      probe: (probed) async {
        calls++;
        return calls >= 3;
      },
    );
    expect(ok, isTrue);
    expect(calls, 3);
  });

  test('a never-ready probe returns false at the timeout bound', () async {
    final service = _service();
    addTearDown(service.dispose);
    var calls = 0;
    final watch = Stopwatch()..start();
    final ok = await service.waitForSoftApNetwork(
      endpoint: _endpoint(),
      interval: const Duration(milliseconds: 5),
      timeout: const Duration(milliseconds: 60),
      probe: (probed) async {
        calls++;
        return false;
      },
    );
    watch.stop();
    expect(ok, isFalse);
    expect(calls, greaterThanOrEqualTo(1));
    expect(watch.elapsed, greaterThanOrEqualTo(const Duration(milliseconds: 60)));
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
  });

  test('probe exceptions are treated as false and never escape', () async {
    final service = _service();
    addTearDown(service.dispose);
    final syncOk = await service.waitForSoftApNetwork(
      endpoint: _endpoint(),
      interval: const Duration(milliseconds: 5),
      timeout: const Duration(milliseconds: 30),
      probe: (probed) => throw StateError('sync probe failure'),
    );
    expect(syncOk, isFalse);

    final asyncOk = await service.waitForSoftApNetwork(
      endpoint: _endpoint(),
      interval: const Duration(milliseconds: 5),
      timeout: const Duration(milliseconds: 30),
      probe: (probed) async => throw StateError('async probe failure'),
    );
    expect(asyncOk, isFalse);
  });

  test('a hanging probe is bounded by timeout and leaves no active timers',
      () async {
    final service = _service();
    addTearDown(service.dispose);
    var calls = 0;
    final timers = <_TrackedTimer>[];
    final watch = Stopwatch()..start();
    final ok = await runZoned(
      () => service.waitForSoftApNetwork(
        endpoint: _endpoint(),
        interval: const Duration(milliseconds: 5),
        timeout: const Duration(milliseconds: 60),
        probe: (probed) {
          calls++;
          return Completer<bool>().future;
        },
      ),
      zoneSpecification: _trackTimers(timers),
    );
    watch.stop();
    expect(ok, isFalse);
    expect(calls, greaterThanOrEqualTo(1));
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    expect(
      timers.where((timer) => timer.isActive),
      isEmpty,
      reason: 'probe cap and wait timers must be cancelled before returning',
    );
  });

  test('cancel while a probe is pending returns false immediately', () async {
    final service = _service();
    addTearDown(service.dispose);
    var calls = 0;
    final timers = <_TrackedTimer>[];
    late Future<bool> waitFuture;
    runZoned(() {
      waitFuture = service.waitForSoftApNetwork(
        endpoint: _endpoint(),
        interval: const Duration(milliseconds: 100),
        timeout: const Duration(seconds: 10),
        probe: (probed) {
          calls++;
          return Completer<bool>().future;
        },
      );
    }, zoneSpecification: _trackTimers(timers));
    await _waitUntil(
      () => calls >= 1 && timers.any((timer) => timer.isActive),
      reason: 'probe pending with an active cap timer',
    );

    final watch = Stopwatch()..start();
    await service.cancel();
    final ok = await waitFuture.timeout(const Duration(seconds: 1));
    watch.stop();
    expect(ok, isFalse);
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 500)));
    expect(timers.where((timer) => timer.isActive), isEmpty);
  });

  test('cancel during the interval wait returns false and cancels the timer',
      () async {
    final service = _service();
    addTearDown(service.dispose);
    var calls = 0;
    final timers = <_TrackedTimer>[];
    late Future<bool> waitFuture;
    runZoned(() {
      waitFuture = service.waitForSoftApNetwork(
        endpoint: _endpoint(),
        interval: const Duration(seconds: 5),
        timeout: const Duration(seconds: 10),
        probe: (probed) async {
          calls++;
          return false;
        },
      );
    }, zoneSpecification: _trackTimers(timers));
    await _waitUntil(
      () => calls >= 1 && timers.any((timer) => timer.isActive),
      reason: 'waiting between probes with an active interval timer',
    );

    final watch = Stopwatch()..start();
    await service.cancel();
    final ok = await waitFuture.timeout(const Duration(seconds: 1));
    watch.stop();
    expect(ok, isFalse);
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 500)));
    expect(timers.where((timer) => timer.isActive), isEmpty);
  });

  test('a transfer in progress stops the soft AP probe early', () async {
    final device = await _LoopbackDevice.start(serve: false);
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);

    final transfer = service.transferFiles(
      endpoint: device.endpoint,
      files: [OfflineFileEntry(fileId: 1714000001, sizeBytes: 20)],
      useSsl: false,
    );
    await _waitUntil(
      () => service.current.phase == ExportPhase.transferring,
      reason: 'transfer reached the transferring phase',
    );

    final watch = Stopwatch()..start();
    final ok = await service.waitForSoftApNetwork(
      endpoint: device.endpoint,
      interval: const Duration(milliseconds: 5),
      timeout: const Duration(seconds: 5),
      probe: (probed) async => true,
    );
    watch.stop();
    expect(ok, isFalse);
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 500)));

    await service.cancel();
    await transfer.timeout(const Duration(seconds: 6));
  });

  test('a completed transfer phase stops the soft AP probe early', () async {
    final device = await _LoopbackDevice.start(serve: true);
    addTearDown(device.close);
    final service = _service();
    addTearDown(service.dispose);
    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [OfflineFileEntry(fileId: 1714000002, sizeBytes: 20)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));
    expect(saved, [_root.exportPath(1714000002)]);
    expect(service.current.phase, ExportPhase.done);

    final watch = Stopwatch()..start();
    final ok = await service.waitForSoftApNetwork(
      endpoint: device.endpoint,
      interval: const Duration(milliseconds: 5),
      timeout: const Duration(seconds: 5),
      probe: (probed) async => true,
    );
    watch.stop();
    expect(ok, isFalse);
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 500)));
  });
}
