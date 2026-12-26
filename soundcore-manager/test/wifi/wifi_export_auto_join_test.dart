// Capability-gated SoftAP auto-join and network restoration.
//
// The service only talks to the narrow auto-joiner interface and fake BLE
// packets; all WebSocket transfers use an ephemeral loopback port. No real
// Wi-Fi association, network interface or platform channel is touched.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/wifi/wifi_auto_join.dart';
import 'package:anker_recorder/wifi/wifi_export_error.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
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

Future<void> _pump() => pumpEventQueue(times: 30);

const _stillRunning = _PendingOutcome();

class _PendingOutcome {
  const _PendingOutcome();
}

Future<Object?> _outcomeOf(Future<List<String>> future, Duration limit) {
  final result = Completer<Object?>();
  future.then<void>(
    (saved) {
      if (!result.isCompleted) result.complete(saved);
    },
    onError: (Object error) {
      if (!result.isCompleted) result.complete(error);
    },
  );
  return result.future.timeout(limit, onTimeout: () => _stillRunning);
}

class _FakeJoiner implements WifiAutoJoiner {
  _FakeJoiner({this.canAutoJoinHandler, this.joinHandler});

  Future<bool> Function()? canAutoJoinHandler;
  Future<WifiAutoJoinStatus> Function(String ssid, String password)?
      joinHandler;
  Future<WifiLeaveResult> Function()? leaveHandler;
  Future<void> Function()? restoreHandler;
  int canAutoJoinCalls = 0;
  int joinCalls = 0;
  int leaveCalls = 0;
  int restoreCalls = 0;
  final List<({String ssid, String password})> joinRequests = [];

  @override
  Future<bool> get canAutoJoin {
    canAutoJoinCalls++;
    final handler = canAutoJoinHandler;
    if (handler == null) return Future.value(true);
    return handler();
  }

  @override
  Future<WifiAutoJoinStatus> joinHidden({
    required String ssid,
    required String password,
    Future<bool> Function()? confirmOnHotspot,
  }) {
    joinCalls++;
    joinRequests.add((ssid: ssid, password: password));
    final handler = joinHandler;
    if (handler == null) return Future.value(WifiAutoJoinStatus.joined);
    return handler(ssid, password);
  }

  @override
  Future<WifiRestoreResult> restorePrevious({
    Future<bool> Function()? isOnHotspot,
  }) async {
    restoreCalls++;
    final handler = restoreHandler;
    if (handler != null) await handler();
    return WifiRestoreResult.restored;
  }

  @override
  Future<WifiPrepareResult> prepareSession({
    required String targetSsid,
    required String deviceIp,
  }) async => const WifiPrepareResult.unknown();

  @override
  Future<WifiLeaveResult> leave({
    Future<bool> Function()? isOnHotspot,
  }) async {
    leaveCalls++;
    final handler = leaveHandler;
    if (handler != null) return handler();
    return WifiLeaveResult.left;
  }

  @override
  Future<void> clearSession() async {}

  @override
  Future<void> leaveForShutdown() async {}

  @override
  Future<WifiRecoveryResult> recoverInterruptedSession({
    Future<bool> Function()? isOnHotspot,
  }) async => const WifiRecoveryResult(WifiRecoveryOutcome.none);
}

class _FakeBlePackets {
  static const int replyPort = 4433;

  final StreamController<DecodedPacket> _controller =
      StreamController<DecodedPacket>.broadcast(sync: true);

  Stream<DecodedPacket> get stream => _controller.stream;
  bool get hasListener => _controller.hasListener;

  Future<void> dispose() => _controller.close();

  Future<void> write(List<int> frame) async {
    if (frame.length < 7) return;
    if (frame[5] != RxCmd.transportType || frame[6] != RxCmd.wifiConfigId) {
      return;
    }
    if (!_controller.isClosed) {
      _controller.add(_wifiConfigReply(success: true));
    }
  }
}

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

class _FailingJournalStore extends WifiExportJournalStore {
  @override
  Future<WifiExportPlan?> load() async {
    throw StateError('journal read failed');
  }

  @override
  Future<void> write(WifiExportPlan plan) async {
    throw StateError('journal write failed');
  }

  @override
  Future<void> clear() async {
    throw StateError('journal clear failed');
  }
}

class _LoopbackDevice {
  _LoopbackDevice._(this._server, this.endpoint);

  final HttpServer _server;
  final WifiEndpoint endpoint;
  final List<WebSocket> _sockets = [];
  int connections = 0;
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
      device.connections++;
      unawaited(() async {
        try {
          final ws = await WebSocketTransformer.upgrade(request);
          device._sockets.add(ws);
          ws.listen(
            (message) {
              if (device._closed || message is! String) return;
              final fileId = _requestFileId(message);
              if (fileId == null) return;
              ws.add(
                _rxFrame(0x1A, 0x07, _shortHeadPayload(fileId, 166)),
              );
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

WifiExportService _autoService({
  required _FakeBlePackets ble,
  required _FakeJoiner joiner,
  bool autoJoinHotspot = true,
  Duration autoJoinTimeout = const Duration(seconds: 2),
  Duration autoJoinCapabilityTimeout = const Duration(seconds: 2),
  Duration autoJoinRestoreTimeout = const Duration(seconds: 2),
  WifiExportJournalStore? journal,
  Future<void> Function(List<int> frame)? bleWrite,
  void Function(bool needed)? onHotspotAttentionChanged,
}) => WifiExportService(
  blePackets: ble.stream,
  bleWrite: bleWrite ?? ble.write,
  journal: journal,
  autoJoiner: joiner,
  autoJoinHotspot: autoJoinHotspot,
  autoJoinTimeout: autoJoinTimeout,
  autoJoinCapabilityTimeout: autoJoinCapabilityTimeout,
  autoJoinRestoreTimeout: autoJoinRestoreTimeout,
  fileDoneGrace: Duration.zero,
  onHotspotAttentionChanged: onHotspotAttentionChanged,
);

Future<WifiEndpoint> _open(
  WifiExportService service, {
  String ssid = 'WiFi-auto-test',
  String password = 'pw-auto-test',
  Duration startupDelay = Duration.zero,
  Future<void> Function()? onConfigured,
}) => service.openSoftAp(
  ssid: ssid,
  password: password,
  timeout: const Duration(seconds: 2),
  startupDelay: startupDelay,
  onConfigured: onConfigured,
);

Matcher _cancelledStateError() => isA<StateError>().having(
  (error) => error.message,
  'message',
  '已取消 Wi-Fi 导出',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_auto_join_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    HttpOverrides.global = null;
    await _clearRoot();
  });

  test('default manual message is unchanged without joiner or with join off',
      () async {
    final ble1 = _FakeBlePackets();
    addTearDown(ble1.dispose);
    final noJoiner = WifiExportService(
      blePackets: ble1.stream,
      bleWrite: ble1.write,
      autoJoinHotspot: true,
    );
    addTearDown(noJoiner.dispose);
    final ep1 = await _open(noJoiner, ssid: 'WiFi-default-1');
    await _pump();
    expect(ep1.ip, '192.168.4.1');
    expect(noJoiner.current.phase, ExportPhase.awaitJoin);
    expect(noJoiner.current.message, '设备热点已就绪，请加入「WiFi-default-1」');

    final ble2 = _FakeBlePackets();
    addTearDown(ble2.dispose);
    final joiner = _FakeJoiner();
    final disabled = WifiExportService(
      blePackets: ble2.stream,
      bleWrite: ble2.write,
      autoJoiner: joiner,
    );
    addTearDown(disabled.dispose);
    final ep2 = await _open(disabled, ssid: 'WiFi-default-2');
    await _pump();
    expect(ep2.ip, '192.168.4.1');
    expect(joiner.canAutoJoinCalls, 0);
    expect(joiner.joinCalls, 0);
    expect(joiner.restoreCalls, 0);
    expect(disabled.current.phase, ExportPhase.awaitJoin);
    expect(disabled.current.message, '设备热点已就绪，请加入「WiFi-default-2」');
  });

  test('autoJoinHotspot can be switched on after construction', () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final joiner = _FakeJoiner();
    final service = WifiExportService(
      blePackets: ble.stream,
      bleWrite: ble.write,
      autoJoiner: joiner,
      autoJoinTimeout: const Duration(seconds: 2),
      autoJoinCapabilityTimeout: const Duration(seconds: 2),
      autoJoinRestoreTimeout: const Duration(seconds: 2),
      fileDoneGrace: Duration.zero,
    );
    addTearDown(service.dispose);
    expect(service.autoJoinHotspot, isFalse);
    service.autoJoinHotspot = true;
    expect(service.autoJoinHotspot, isTrue);

    await _open(service, ssid: 'WiFi-mutable');
    await _pump();
    expect(joiner.joinCalls, 1);
    expect(service.current.message, '已连接设备热点「WiFi-mutable」');
  });

  test('default path cancel during startup delay throws and emits no manual',
      () async {
    final configs = <({_FakeJoiner? joiner, bool hotspot})>[
      (joiner: null, hotspot: true),
      (joiner: _FakeJoiner(), hotspot: false),
    ];
    for (var i = 0; i < configs.length; i++) {
      final config = configs[i];
      final ble = _FakeBlePackets();
      addTearDown(ble.dispose);
      final service = WifiExportService(
        blePackets: ble.stream,
        bleWrite: ble.write,
        autoJoiner: config.joiner,
        autoJoinHotspot: config.hotspot,
        autoJoinTimeout: const Duration(seconds: 2),
        autoJoinCapabilityTimeout: const Duration(seconds: 2),
        autoJoinRestoreTimeout: const Duration(seconds: 2),
        fileDoneGrace: Duration.zero,
      );
      addTearDown(service.dispose);
      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);

      final ssid = 'WiFi-cancel-delay-$i';
      final started = Completer<void>();
      final future = service.openSoftAp(
        ssid: ssid,
        password: 'pw',
        timeout: const Duration(seconds: 2),
        startupDelay: const Duration(seconds: 5),
        onConfigured: () async {
          if (!started.isCompleted) started.complete();
        },
      );
      final expectation = expectLater(future, throwsA(_cancelledStateError()));
      await started.future.timeout(const Duration(seconds: 2));
      final watch = Stopwatch()..start();
      await service.cancel();
      await expectation;
      watch.stop();
      await _pump();
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(config.joiner?.canAutoJoinCalls ?? 0, 0);
      expect(config.joiner?.joinCalls ?? 0, 0);
      expect(config.joiner?.restoreCalls ?? 0, 0);
      expect(
        events.where((e) => e.message == '设备热点已就绪，请加入「$ssid」'),
        isEmpty,
      );
      final idleIndex = events.lastIndexWhere(
        (e) => e.phase == ExportPhase.idle,
      );
      expect(idleIndex, isNot(-1));
      expect(events.sublist(idleIndex + 1), isEmpty);
    }
  });

  test('default path cancel at the startup boundary throws without manual',
      () async {
    final configs = <({_FakeJoiner? joiner, bool hotspot})>[
      (joiner: null, hotspot: true),
      (joiner: _FakeJoiner(), hotspot: false),
    ];
    for (var i = 0; i < configs.length; i++) {
      final config = configs[i];
      final ble = _FakeBlePackets();
      addTearDown(ble.dispose);
      final service = WifiExportService(
        blePackets: ble.stream,
        bleWrite: ble.write,
        autoJoiner: config.joiner,
        autoJoinHotspot: config.hotspot,
        autoJoinTimeout: const Duration(seconds: 2),
        autoJoinCapabilityTimeout: const Duration(seconds: 2),
        autoJoinRestoreTimeout: const Duration(seconds: 2),
        fileDoneGrace: Duration.zero,
      );
      addTearDown(service.dispose);
      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);

      final ssid = 'WiFi-cancel-boundary-$i';
      final future = service.openSoftAp(
        ssid: ssid,
        password: 'pw',
        timeout: const Duration(seconds: 2),
        startupDelay: Duration.zero,
        onConfigured: () async {
          unawaited(service.cancel());
        },
      );
      await expectLater(future, throwsA(_cancelledStateError()));
      await _pump();
      expect(service.current.phase, ExportPhase.idle);
      expect(events.where((e) => e.message.contains('设备热点已就绪')), isEmpty);
      expect(events.where((e) => e.phase == ExportPhase.idle), hasLength(1));
      expect(config.joiner?.joinCalls ?? 0, 0);
    }
  });

  test('cancelling while canAutoJoin is pending fails fast and ignores late false',
      () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final can = Completer<bool>();
    final joiner = _FakeJoiner(canAutoJoinHandler: () => can.future);
    final service = _autoService(
      ble: ble,
      joiner: joiner,
      autoJoinCapabilityTimeout: const Duration(seconds: 5),
    );
    addTearDown(service.dispose);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final future = _open(service, ssid: 'WiFi-cap-1');
    final expectation = expectLater(future, throwsA(_cancelledStateError()));
    await _waitUntil(
      () => joiner.canAutoJoinCalls == 1,
      reason: 'canAutoJoin queried',
    );
    final watch = Stopwatch()..start();
    await service.cancel();
    await expectation;
    watch.stop();
    await _pump();
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 500)));
    expect(joiner.joinCalls, 0);
    final idleIndex = events.lastIndexWhere((e) => e.phase == ExportPhase.idle);
    expect(idleIndex, isNot(-1));
    final countBeforeLate = events.length;

    can.complete(false);
    await _pump();
    expect(
      events.length,
      countBeforeLate,
      reason: 'late capability result must not emit manual guidance',
    );
    expect(events.where((e) => e.message.contains('设备热点已就绪')), isEmpty);
  });

  test('cancelling while entry restore hangs fails fast and ignores late restore',
      () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final restoreGate = Completer<void>();
    final joiner = _FakeJoiner();
    final service = _autoService(
      ble: ble,
      joiner: joiner,
      autoJoinRestoreTimeout: const Duration(seconds: 5),
    );
    addTearDown(service.dispose);

    final first = await _open(service, ssid: 'WiFi-restore-1');
    expect(first.ip, '192.168.4.1');
    expect(joiner.joinCalls, 1);
    expect(joiner.restoreCalls, 0);

    joiner.restoreHandler = () => restoreGate.future;
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);
    final second = _open(service, ssid: 'WiFi-restore-2');
    final expectation = expectLater(second, throwsA(_cancelledStateError()));
    await _waitUntil(
      () => joiner.restoreCalls == 1,
      reason: 'entry restore requested',
    );
    final watch = Stopwatch()..start();
    await service.cancel();
    await expectation;
    watch.stop();
    await _pump();
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 500)));
    final countBeforeLate = events.length;

    restoreGate.complete();
    await _pump();
    expect(events.length, countBeforeLate);
    expect(joiner.joinCalls, 1);
    expect(events.where((e) => e.message.contains('设备热点已就绪')), isEmpty);
    expect(service.current.phase, ExportPhase.idle);
  });

  group('capability gating falls back to manual guidance', () {
    Future<void> expectManual(
      _FakeJoiner joiner, {
      Duration capabilityTimeout = const Duration(seconds: 2),
      bool expectTimeoutDelay = false,
    }) async {
      final ble = _FakeBlePackets();
      addTearDown(ble.dispose);
      final service = _autoService(
        ble: ble,
        joiner: joiner,
        autoJoinCapabilityTimeout: capabilityTimeout,
      );
      addTearDown(service.dispose);
      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);

      final watch = Stopwatch()..start();
      final ep = await _open(service, ssid: 'WiFi-manual');
      watch.stop();
      await _pump();
      expect(ep.ip, '192.168.4.1');
      expect(joiner.canAutoJoinCalls, 1);
      expect(joiner.joinCalls, 0);
      expect(joiner.restoreCalls, 0);
      expect(service.current.phase, ExportPhase.awaitJoin);
      expect(service.current.message, '设备热点已就绪，请加入「WiFi-manual」');
      expect(service.current.error, isNull);
      expect(events.where((e) => e.message.contains('正在自动连接')), isEmpty);
      if (expectTimeoutDelay) {
        expect(
          watch.elapsed,
          greaterThanOrEqualTo(const Duration(milliseconds: 30)),
        );
      }
    }

    test('canAutoJoin false falls back to manual', () async {
      await expectManual(
        _FakeJoiner(canAutoJoinHandler: () async => false),
      );
    });

    test('canAutoJoin throwing asynchronously falls back to manual', () async {
      await expectManual(
        _FakeJoiner(
          canAutoJoinHandler: () async => throw StateError('capability failed'),
        ),
      );
    });

    test('canAutoJoin throwing synchronously falls back to manual', () async {
      await expectManual(
        _FakeJoiner(
          canAutoJoinHandler: () {
            throw StateError('capability sync failure');
          },
        ),
      );
    });

    test('canAutoJoin timeout falls back to manual', () async {
      await expectManual(
        _FakeJoiner(canAutoJoinHandler: () => Completer<bool>().future),
        capabilityTimeout: const Duration(milliseconds: 60),
        expectTimeoutDelay: true,
      );
    });
  });

  test('cancellation wins over a simultaneous false capability result',
      () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    late WifiExportService service;
    final can = Completer<bool>();
    final joiner = _FakeJoiner();
    joiner.canAutoJoinHandler = () {
      unawaited(service.cancel());
      can.complete(false);
      return can.future;
    };
    service = _autoService(
      ble: ble,
      joiner: joiner,
      autoJoinCapabilityTimeout: const Duration(seconds: 5),
    );
    addTearDown(service.dispose);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    await expectLater(
      _open(service, ssid: 'WiFi-priority-1'),
      throwsA(_cancelledStateError()),
    );
    await _pump();
    expect(joiner.joinCalls, 0);
    expect(events.where((e) => e.message.contains('设备热点已就绪')), isEmpty);
    expect(events.where((e) => e.message.contains('正在自动连接')), isEmpty);
  });

  test('cancellation wins when it lands with a capability timeout', () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final joiner = _FakeJoiner(
      canAutoJoinHandler: () => Completer<bool>().future,
    );
    const capabilityTimeout = Duration(milliseconds: 80);
    final service = _autoService(
      ble: ble,
      joiner: joiner,
      autoJoinCapabilityTimeout: capabilityTimeout,
    );
    addTearDown(service.dispose);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    var injected = false;
    var matchingTimers = 0;
    // The prepare step creates the first bounded wait with the same timeout
    // (it is cancelled once prepareSession resolves immediately). The second
    // matching timer is the canAutoJoin capability timeout.
    await runZoned(() async {
      await expectLater(
        _open(service, ssid: 'WiFi-priority-2'),
        throwsA(_cancelledStateError()),
      );
    }, zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        if (duration == capabilityTimeout && !injected) {
          matchingTimers++;
          if (matchingTimers == 2) {
            injected = true;
            return parent.createTimer(zone, duration, () {
              unawaited(service.cancel());
              callback();
            });
          }
        }
        return parent.createTimer(zone, duration, callback);
      },
    ));
    expect(injected, isTrue);
    await _pump();
    expect(joiner.joinCalls, 0);
    expect(events.where((e) => e.message.contains('设备热点已就绪')), isEmpty);
  });

  test('a synchronous joinHidden throw falls back to manual guidance',
      () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final joiner = _FakeJoiner(
      joinHandler: (ssid, password) {
        throw StateError('sync join failure');
      },
    );
    final service = _autoService(ble: ble, joiner: joiner);
    addTearDown(service.dispose);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final ep = await _open(service, ssid: 'WiFi-sync-throw');
    await _pump();
    expect(ep.ip, '192.168.4.1');
    expect(joiner.joinCalls, 1);
    expect(service.current.phase, ExportPhase.awaitJoin);
    expect(
      service.current.message,
      '未能自动连接设备热点，请手动加入「WiFi-sync-throw」',
    );
    expect(service.current.error, isNull);
    expect(events.where((e) => e.message.contains('已连接设备热点')), isEmpty);
  });

  test('cancellation wins over a join result arriving in the same turn',
      () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final join = Completer<WifiAutoJoinStatus>();
    final joiner = _FakeJoiner(
      canAutoJoinHandler: () async => true,
      joinHandler: (ssid, password) => join.future,
    );
    final service = _autoService(
      ble: ble,
      joiner: joiner,
      autoJoinTimeout: const Duration(seconds: 5),
    );
    addTearDown(service.dispose);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final future = _open(service, ssid: 'WiFi-join-cancel');
    final expectation = expectLater(future, throwsA(_cancelledStateError()));
    await _waitUntil(() => joiner.joinCalls == 1, reason: 'join started');
    unawaited(service.cancel());
    join.complete(WifiAutoJoinStatus.failed);
    await expectation;
    await _pump();
    expect(events.where((e) => e.message.contains('未能自动连接')), isEmpty);
    expect(events.where((e) => e.message.contains('设备热点已就绪')), isEmpty);
  });

  test('joined auto join emits progress and teardown restores once', () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final joiner = _FakeJoiner();
    final service = _autoService(ble: ble, joiner: joiner);
    addTearDown(service.dispose);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final ep = await _open(
      service,
      ssid: 'WiFi-joined-1',
      password: 'pw-joined-1',
    );
    await _pump();
    expect(ep.ip, '192.168.4.1');
    expect(joiner.canAutoJoinCalls, 1);
    expect(joiner.joinCalls, 1);
    expect(joiner.joinRequests.single.ssid, 'WiFi-joined-1');
    expect(joiner.joinRequests.single.password, 'pw-joined-1');
    expect(joiner.restoreCalls, 0);
    expect(service.current.phase, ExportPhase.awaitJoin);
    expect(service.current.message, '已连接设备热点「WiFi-joined-1」');

    final connecting = events
        .where((e) => e.message == '正在自动连接设备热点「WiFi-joined-1」…')
        .toList();
    final joined = events
        .where((e) => e.message == '已连接设备热点「WiFi-joined-1」')
        .toList();
    expect(connecting, hasLength(1));
    expect(joined, hasLength(1));
    expect(connecting.single.phase, ExportPhase.awaitJoin);
    expect(joined.single.phase, ExportPhase.awaitJoin);
    expect(events.indexOf(connecting.single), lessThan(events.indexOf(joined.single)));

    final device = await _LoopbackDevice.start();
    addTearDown(device.close);
    final saved = await service
        .transferFiles(
          endpoint: device.endpoint,
          files: [OfflineFileEntry(fileId: 1713000001, sizeBytes: 20)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));
    expect(saved, [_root.exportPath(1713000001)]);
    expect(joiner.restoreCalls, 1);
  });

  test('non-joined statuses fall back and restore after teardown', () async {
    final device = await _LoopbackDevice.start();
    addTearDown(device.close);
    const statuses = [
      WifiAutoJoinStatus.notCapable,
      WifiAutoJoinStatus.permissionDenied,
      WifiAutoJoinStatus.failed,
      WifiAutoJoinStatus.timeout,
    ];
    for (var i = 0; i < statuses.length; i++) {
      final status = statuses[i];
      final ble = _FakeBlePackets();
      addTearDown(ble.dispose);
      final joiner = _FakeJoiner(
        canAutoJoinHandler: () async => true,
        joinHandler: (ssid, password) async => status,
      );
      final service = _autoService(ble: ble, joiner: joiner);
      addTearDown(service.dispose);
      final ssid = 'WiFi-status-${status.name}';
      final ep = await _open(service, ssid: ssid, password: 'pw');
      await _pump();
      expect(ep.ip, '192.168.4.1');
      expect(service.current.phase, ExportPhase.awaitJoin);
      expect(
        service.current.message,
        '未能自动连接设备热点，请手动加入「$ssid」',
      );
      expect(service.current.error, isNull);
      expect(joiner.joinCalls, 1);
      expect(joiner.restoreCalls, 0);

      final fileId = 1713000010 + i;
      final saved = await service
          .transferFiles(
            endpoint: device.endpoint,
            files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
            useSsl: false,
          )
          .timeout(const Duration(seconds: 8));
      expect(saved, [_root.exportPath(fileId)]);
      expect(joiner.restoreCalls, 1);
    }
  });

  test('cancel then late joined join triggers a second restore', () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final join = Completer<WifiAutoJoinStatus>();
    final joiner = _FakeJoiner(
      canAutoJoinHandler: () async => true,
      joinHandler: (ssid, password) => join.future,
    );
    final service = _autoService(
      ble: ble,
      joiner: joiner,
      autoJoinTimeout: const Duration(seconds: 5),
    );
    addTearDown(service.dispose);
    final events = <ExportProgress>[];
    final sub = service.progress.listen(events.add);
    addTearDown(sub.cancel);

    final future = _open(service, ssid: 'WiFi-late-cancel');
    final expectation = expectLater(future, throwsA(_cancelledStateError()));
    await _waitUntil(() => joiner.joinCalls == 1, reason: 'join started');
    await service.cancel();
    await expectation;
    await _waitUntil(
      () => joiner.restoreCalls >= 1,
      reason: 'cancel restore',
    );
    expect(joiner.restoreCalls, 1);

    join.complete(WifiAutoJoinStatus.joined);
    await _waitUntil(
      () => joiner.restoreCalls >= 2,
      reason: 'late joined join restore',
    );
    expect(joiner.restoreCalls, 2);
    expect(events.where((e) => e.message.contains('设备热点已就绪')), isEmpty);
  });

  test('cancel then late failed join does not restore again', () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final join = Completer<WifiAutoJoinStatus>();
    final joiner = _FakeJoiner(
      canAutoJoinHandler: () async => true,
      joinHandler: (ssid, password) => join.future,
    );
    final service = _autoService(
      ble: ble,
      joiner: joiner,
      autoJoinTimeout: const Duration(seconds: 5),
    );
    addTearDown(service.dispose);

    final future = _open(service, ssid: 'WiFi-late-failed');
    final expectation = expectLater(future, throwsA(_cancelledStateError()));
    await _waitUntil(() => joiner.joinCalls == 1, reason: 'join started');
    await service.cancel();
    await expectation;
    await _waitUntil(
      () => joiner.restoreCalls >= 1,
      reason: 'cancel restore',
    );
    expect(joiner.restoreCalls, 1);

    join.complete(WifiAutoJoinStatus.failed);
    await _pump();
    expect(joiner.restoreCalls, 1);
  });

  test('a late joined result after timeout triggers restore', () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final join = Completer<WifiAutoJoinStatus>();
    final joiner = _FakeJoiner(
      canAutoJoinHandler: () async => true,
      joinHandler: (ssid, password) => join.future,
    );
    final service = _autoService(
      ble: ble,
      joiner: joiner,
      autoJoinTimeout: const Duration(milliseconds: 80),
    );
    addTearDown(service.dispose);

    final ep = await _open(service, ssid: 'WiFi-timeout-late');
    await _pump();
    expect(ep.ip, '192.168.4.1');
    expect(service.current.phase, ExportPhase.awaitJoin);
    expect(
      service.current.message,
      '未能自动连接设备热点，请手动加入「WiFi-timeout-late」',
    );
    expect(joiner.joinCalls, 1);
    expect(joiner.restoreCalls, 0);

    join.complete(WifiAutoJoinStatus.joined);
    await _waitUntil(
      () => joiner.restoreCalls >= 1,
      reason: 'late join restore after timeout',
    );
    expect(joiner.restoreCalls, 1);
  });

  test('a join completing at the timeout boundary still triggers restore',
      () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final join = Completer<WifiAutoJoinStatus>();
    final joiner = _FakeJoiner(
      canAutoJoinHandler: () async => true,
      joinHandler: (ssid, password) => join.future,
    );
    const timeout = Duration(milliseconds: 100);
    final service = _autoService(
      ble: ble,
      joiner: joiner,
      autoJoinTimeout: timeout,
    );
    addTearDown(service.dispose);

    var injected = false;
    late WifiEndpoint ep;
    await runZoned(() async {
      ep = await _open(service, ssid: 'WiFi-timeout-boundary');
    }, zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        if (duration == timeout && !injected) {
          injected = true;
          return parent.createTimer(zone, duration, () {
            if (!join.isCompleted) join.complete(WifiAutoJoinStatus.joined);
            callback();
          });
        }
        return parent.createTimer(zone, duration, callback);
      },
    ));
    expect(injected, isTrue);
    expect(ep.ip, '192.168.4.1');
    expect(
      service.current.message,
      '未能自动连接设备热点，请手动加入「WiFi-timeout-boundary」',
    );
    await _waitUntil(
      () => joiner.restoreCalls >= 1,
      reason: 'boundary late join restore',
    );
  });

  test('a late join from an older generation does not restore a newer one',
      () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final join1 = Completer<WifiAutoJoinStatus>();
    final join2 = Completer<WifiAutoJoinStatus>();
    late _FakeJoiner joiner;
    joiner = _FakeJoiner(
      canAutoJoinHandler: () async => true,
      joinHandler: (ssid, password) =>
          joiner.joinCalls == 1 ? join1.future : join2.future,
    );
    final service = _autoService(
      ble: ble,
      joiner: joiner,
      autoJoinTimeout: const Duration(milliseconds: 60),
    );
    addTearDown(service.dispose);

    final first = await _open(service, ssid: 'WiFi-gen-1');
    await _pump();
    expect(first.ip, '192.168.4.1');
    expect(
      service.current.message,
      '未能自动连接设备热点，请手动加入「WiFi-gen-1」',
    );
    expect(joiner.joinCalls, 1);
    expect(joiner.restoreCalls, 0);

    final secondFuture = _open(service, ssid: 'WiFi-gen-2');
    await _waitUntil(
      () => joiner.joinCalls == 2,
      reason: 'second generation join started',
    );
    expect(joiner.restoreCalls, 1);

    join1.complete(WifiAutoJoinStatus.joined);
    await _pump();
    expect(
      joiner.restoreCalls,
      1,
      reason: 'old generation join must not restore again',
    );

    join2.complete(WifiAutoJoinStatus.failed);
    final second = await secondFuture.timeout(const Duration(seconds: 3));
    await _pump();
    expect(second.ip, '192.168.4.1');
    expect(
      service.current.message,
      '未能自动连接设备热点，请手动加入「WiFi-gen-2」',
    );
    expect(joiner.restoreCalls, 1);
  });

  test('an older attempt giving up while a new join is active does not restore',
      () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final join1 = Completer<WifiAutoJoinStatus>();
    final join2 = Completer<WifiAutoJoinStatus>();
    late _FakeJoiner joiner;
    joiner = _FakeJoiner(
      canAutoJoinHandler: () async => true,
      joinHandler: (ssid, password) =>
          joiner.joinCalls == 1 ? join1.future : join2.future,
    );
    const timeout = Duration(milliseconds: 120);
    final service = _autoService(
      ble: ble,
      joiner: joiner,
      autoJoinTimeout: timeout,
    );
    addTearDown(service.dispose);

    var injected = false;
    late Future<WifiEndpoint> round1;
    runZoned(() {
      round1 = _open(service, ssid: 'WiFi-old-1');
    }, zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        if (duration == timeout && !injected) {
          injected = true;
          return parent.createTimer(zone, duration, () {
            if (!join1.isCompleted) join1.complete(WifiAutoJoinStatus.joined);
            callback();
          });
        }
        return parent.createTimer(zone, duration, callback);
      },
    ));
    await _waitUntil(
      () => joiner.joinCalls == 1,
      reason: 'first join started',
    );
    final round2 = _open(service, ssid: 'WiFi-new-2');
    await _waitUntil(
      () => joiner.joinCalls == 2,
      reason: 'second join started',
    );
    expect(joiner.restoreCalls, 1);

    join2.complete(WifiAutoJoinStatus.failed);
    final ep2 = await round2.timeout(const Duration(seconds: 3));
    expect(ep2.ip, '192.168.4.1');
    final ep1 = await round1.timeout(const Duration(seconds: 3));
    expect(ep1.ip, '192.168.4.1');
    expect(injected, isTrue);
    await _pump();
    expect(
      joiner.restoreCalls,
      1,
      reason: 'old attempt must not restore the newer session network',
    );
  });

  test('cancel returns fast and keeps BLE close before leave/restore',
      () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final blocked = Completer<void>();
    addTearDown(() {
      if (!blocked.isCompleted) blocked.complete();
    });
    var closeRequested = false;
    final joiner = _FakeJoiner();
    final service = _autoService(
      ble: ble,
      joiner: joiner,
      autoJoinRestoreTimeout: const Duration(seconds: 2),
      bleWrite: (frame) {
        if (frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x02) {
          closeRequested = true;
          return blocked.future;
        }
        return ble.write(frame);
      },
    );
    addTearDown(service.dispose);

    final ep = await _open(service, ssid: 'WiFi-ble-block');
    expect(ep.ip, '192.168.4.1');
    expect(joiner.restoreCalls, 0);

    final watch = Stopwatch()..start();
    await service.cancel().timeout(const Duration(seconds: 1));
    watch.stop();
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    await _waitUntil(
      () => closeRequested,
      reason: 'cancel teardown sends closeWifiMode',
      timeout: const Duration(seconds: 2),
    );
    await _pump();
    expect(
      joiner.restoreCalls,
      0,
      reason: 'leave and restore wait for the BLE close step',
    );
    expect(service.lastLeaveOutcome, isNull);
    expect(service.lastRestoreOutcome, isNull);
    if (!blocked.isCompleted) blocked.complete();
    await _waitUntil(
      () => service.lastRestoreOutcome != null,
      reason: 'cleanup completes after BLE close returns',
      timeout: const Duration(seconds: 2),
    );
    expect(service.lastLeaveOutcome, WifiLeaveResult.left);
    expect(service.lastRestoreOutcome, WifiRestoreResult.restored);
    expect(joiner.restoreCalls, 1);
    await _pump();
  });

  test('transferFiles waits for BLE close before restore even when it hangs',
      () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final blocked = Completer<void>();
    addTearDown(() {
      if (!blocked.isCompleted) blocked.complete();
    });
    var closeRequested = false;
    final joiner = _FakeJoiner();
    final service = _autoService(
      ble: ble,
      joiner: joiner,
      autoJoinRestoreTimeout: const Duration(seconds: 2),
      bleWrite: (frame) {
        if (frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x02) {
          closeRequested = true;
          return blocked.future;
        }
        return ble.write(frame);
      },
    );
    addTearDown(service.dispose);
    await _open(service, ssid: 'WiFi-transfer-block');
    expect(joiner.restoreCalls, 0);

    final device = await _LoopbackDevice.start();
    addTearDown(device.close);
    final transfer = service.transferFiles(
      endpoint: device.endpoint,
      files: [OfflineFileEntry(fileId: 1713000021, sizeBytes: 20)],
      useSsl: false,
    );
    await _waitUntil(
      () => closeRequested,
      reason: 'transfer teardown sends closeWifiMode',
      timeout: const Duration(seconds: 5),
    );
    await _pump();
    expect(
      joiner.restoreCalls,
      0,
      reason: 'restore runs only after the BLE close step returns',
    );
    if (!blocked.isCompleted) blocked.complete();
    final saved = await transfer.timeout(const Duration(seconds: 5));
    expect(saved, [_root.exportPath(1713000021)]);
    await _pump();
    expect(joiner.restoreCalls, 1);
    expect(service.current.phase, ExportPhase.done);
    expect(service.current.autoJoinStage, WifiAutoJoinStage.restored);
  });

  test('restorePrevious errors and hangs stay silent and do not alter result',
      () async {
    final device = await _LoopbackDevice.start();
    addTearDown(device.close);

    final ble1 = _FakeBlePackets();
    addTearDown(ble1.dispose);
    final joiner1 = _FakeJoiner();
    final service1 = _autoService(
      ble: ble1,
      joiner: joiner1,
      autoJoinRestoreTimeout: const Duration(milliseconds: 200),
    );
    addTearDown(service1.dispose);
    await _open(service1, ssid: 'WiFi-restore-throw');
    joiner1.restoreHandler = () async {
      throw StateError('restore failed');
    };
    final saved1 = await service1
        .transferFiles(
          endpoint: device.endpoint,
          files: [OfflineFileEntry(fileId: 1713000031, sizeBytes: 20)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 8));
    expect(saved1, [_root.exportPath(1713000031)]);
    expect(service1.current.phase, ExportPhase.done);
    expect(service1.current.error, isNull);
    expect(joiner1.restoreCalls, 1);

    final ble2 = _FakeBlePackets();
    addTearDown(ble2.dispose);
    final joiner2 = _FakeJoiner();
    final service2 = _autoService(
      ble: ble2,
      joiner: joiner2,
      autoJoinRestoreTimeout: const Duration(milliseconds: 120),
    );
    addTearDown(service2.dispose);
    await _open(service2, ssid: 'WiFi-restore-hang');
    final restoreGate = Completer<void>();
    joiner2.restoreHandler = () => restoreGate.future;
    final watch = Stopwatch()..start();
    final saved2 = await service2
        .transferFiles(
          endpoint: device.endpoint,
          files: [OfflineFileEntry(fileId: 1713000032, sizeBytes: 20)],
          useSsl: false,
        )
        .timeout(const Duration(seconds: 5));
    watch.stop();
    expect(saved2, [_root.exportPath(1713000032)]);
    expect(service2.current.phase, ExportPhase.done);
    expect(service2.current.error, isNull);
    expect(joiner2.restoreCalls, 1);
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    restoreGate.complete();
    await _pump();
  });

  test('transferFiles failure still restores previous network', () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final joiner = _FakeJoiner();
    final service = _autoService(
      ble: ble,
      joiner: joiner,
      journal: _FailingJournalStore(),
    );
    addTearDown(service.dispose);

    final ep = await _open(service, ssid: 'WiFi-restore-failure');
    expect(joiner.restoreCalls, 0);
    final outcome = await _outcomeOf(
      service.transferFiles(
        endpoint: ep,
        files: [OfflineFileEntry(fileId: 1713000041, sizeBytes: 20)],
        useSsl: false,
      ),
      const Duration(seconds: 3),
    );
    expect(outcome, isNot(same(_stillRunning)));
    expect(outcome, isA<WifiExportFailure>());
    expect(wifiExportErrorText(outcome), wifiExportGenericText);
    expect(service.current.phase, ExportPhase.error);
    expect(service.current.error, wifiExportGenericText);
    expect(joiner.restoreCalls, 1);
  });

  test('openSoftAp restores an unrecovered active join before joining again',
      () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final joiner = _FakeJoiner();
    final service = _autoService(ble: ble, joiner: joiner);
    addTearDown(service.dispose);

    await _open(service, ssid: 'WiFi-entry-1');
    expect(joiner.joinCalls, 1);
    expect(joiner.restoreCalls, 0);

    await _open(service, ssid: 'WiFi-entry-2');
    await _pump();
    expect(joiner.joinCalls, 2);
    expect(joiner.restoreCalls, 1);
    expect(service.current.message, '已连接设备热点「WiFi-entry-2」');

    await _open(service, ssid: 'WiFi-entry-3');
    await _pump();
    expect(joiner.joinCalls, 3);
    expect(joiner.restoreCalls, 2);
  });

  test(
    'continuePendingBatchTo cleans up hotspot when pendingBatch returns null',
    () async {
      final ble = _FakeBlePackets();
      addTearDown(ble.dispose);
      final joiner = _FakeJoiner();
      var closeSent = 0;
      final service = _autoService(
        ble: ble,
        joiner: joiner,
        journal: _FailingJournalStore(),
        bleWrite: (frame) {
          if (frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x02) {
            closeSent++;
          }
          return ble.write(frame);
        },
      );
      addTearDown(service.dispose);

      final ep = await _open(service, ssid: 'WiFi-resume-empty');
      expect(joiner.leaveCalls, 0);
      expect(joiner.restoreCalls, 0);
      expect(closeSent, 0);

      final saved = await service
          .continuePendingBatchTo(ep, useSsl: false)
          .timeout(const Duration(seconds: 5));
      expect(saved, isEmpty);
      expect(
        closeSent,
        greaterThanOrEqualTo(1),
        reason: 'early exit on null plan must close device Wi-Fi over BLE',
      );
      expect(
        joiner.leaveCalls,
        1,
        reason: 'early exit on null plan must leave the offline SoftAP',
      );
      expect(
        joiner.restoreCalls,
        1,
        reason: 'early exit on null plan must restore the previous Wi-Fi',
      );
      expect(service.lastLeaveOutcome, WifiLeaveResult.left);
      expect(service.lastRestoreOutcome, WifiRestoreResult.restored);
    },
  );

  test(
    'cleanup skips restorePrevious and reports attention when leave fails',
    () async {
      final device = await _LoopbackDevice.start();
      addTearDown(device.close);
      final ble = _FakeBlePackets();
      addTearDown(ble.dispose);
      final joiner = _FakeJoiner()
        ..leaveHandler = () async => WifiLeaveResult.stillOnHotspot;
      final attentionEvents = <bool>[];
      final service = _autoService(
        ble: ble,
        joiner: joiner,
        onHotspotAttentionChanged: attentionEvents.add,
      );
      addTearDown(service.dispose);

      await _open(service, ssid: 'WiFi-leave-fails');
      final saved = await service
          .transferFiles(
            endpoint: device.endpoint,
            files: [OfflineFileEntry(fileId: 1713000051, sizeBytes: 20)],
            useSsl: false,
          )
          .timeout(const Duration(seconds: 8));
      expect(saved, [_root.exportPath(1713000051)]);
      expect(joiner.leaveCalls, 1);
      expect(
        joiner.restoreCalls,
        0,
        reason: 'must not run restorePrevious when leave() did not leave',
      );
      expect(service.lastLeaveOutcome, WifiLeaveResult.stillOnHotspot);
      expect(service.lastRestoreOutcome, WifiRestoreResult.failed);
      expect(service.current.autoJoinStage, WifiAutoJoinStage.attention);
      expect(attentionEvents, contains(true));
    },
  );

  test(
    'entry restore skips restorePrevious and reports attention when leave fails',
    () async {
      final ble = _FakeBlePackets();
      addTearDown(ble.dispose);
      final joiner = _FakeJoiner()
        ..leaveHandler = () async => WifiLeaveResult.failed;
      final attentionEvents = <bool>[];
      final service = _autoService(
        ble: ble,
        joiner: joiner,
        onHotspotAttentionChanged: attentionEvents.add,
      );
      addTearDown(service.dispose);

      await _open(service, ssid: 'WiFi-entry-leave-1');
      expect(joiner.leaveCalls, 0);
      expect(joiner.restoreCalls, 0);

      // Second openSoftAp triggers _restoreAutoJoin -> _leaveAndRestoreNow.
      await _open(service, ssid: 'WiFi-entry-leave-2');
      await _pump();
      expect(joiner.leaveCalls, 1);
      expect(
        joiner.restoreCalls,
        0,
        reason: '_leaveAndRestoreNow must not call restorePrevious after failed leave',
      );
      expect(service.lastLeaveOutcome, WifiLeaveResult.failed);
      expect(service.lastRestoreOutcome, WifiRestoreResult.failed);
      expect(attentionEvents, contains(true));
    },
  );
}
