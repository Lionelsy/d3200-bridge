// Adversarial capability-gated SoftAP auto-join timing cases.
//
// The service talks only to the narrow auto-joiner interface, fake BLE
// packets and an ephemeral loopback WebSocket device. These tests attack
// cancellation idempotency, independent late-join restoration, timer cleanup,
// unexpected joiner failures, residual active joins when the feature is
// switched off, and generation races while a newer open has not joined yet.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/wifi/wifi_auto_join.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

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
);

class _AdversarialJoiner implements WifiAutoJoiner {
  _AdversarialJoiner({this.canAutoJoinHandler, this.joinHandler});

  Future<bool> Function()? canAutoJoinHandler;
  Future<WifiAutoJoinStatus> Function(String ssid, String password)?
  joinHandler;
  Future<void> Function()? restoreHandler;
  int canAutoJoinCalls = 0;
  int joinCalls = 0;
  int restoreCalls = 0;
  final List<({String ssid, String password})> joinRequests = [];

  @override
  Future<bool> get canAutoJoin {
    canAutoJoinCalls++;
    final handler = canAutoJoinHandler;
    if (handler == null) return Future<bool>.value(true);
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
    if (handler == null) {
      return Future<WifiAutoJoinStatus>.value(WifiAutoJoinStatus.joined);
    }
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
  }) async => WifiLeaveResult.left;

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

WifiExportService _autoService({
  required _FakeBlePackets ble,
  required WifiAutoJoiner joiner,
  bool autoJoinHotspot = true,
  Duration autoJoinTimeout = const Duration(seconds: 2),
  Duration autoJoinCapabilityTimeout = const Duration(seconds: 2),
  Duration autoJoinRestoreTimeout = const Duration(seconds: 2),
}) => WifiExportService(
  blePackets: ble.stream,
  bleWrite: ble.write,
  autoJoiner: joiner,
  autoJoinHotspot: autoJoinHotspot,
  autoJoinTimeout: autoJoinTimeout,
  autoJoinCapabilityTimeout: autoJoinCapabilityTimeout,
  autoJoinRestoreTimeout: autoJoinRestoreTimeout,
  fileDoneGrace: Duration.zero,
);

Future<WifiEndpoint> _open(
  WifiExportService service, {
  String ssid = 'WiFi-auto-adv',
  String password = 'pw-auto-adv',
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
    _root = await installAppTestRoot('anker_wifi_auto_join_adv_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    HttpOverrides.global = null;
    await _clearRoot();
  });

  test(
    'completed, default and cancelled auto-joins leave no active timers',
    () async {
      final defaultTimers = <_TrackedTimer>[];
      final defaultBle = _FakeBlePackets();
      addTearDown(defaultBle.dispose);
      final defaultService = WifiExportService(
        blePackets: defaultBle.stream,
        bleWrite: defaultBle.write,
        fileDoneGrace: Duration.zero,
      );
      addTearDown(defaultService.dispose);
      final defaultEp = await runZoned(
        () => _open(defaultService, ssid: 'WiFi-timer-default'),
        zoneSpecification: _trackTimers(defaultTimers),
      );
      expect(defaultEp.ip, '192.168.4.1');
      expect(defaultTimers.where((timer) => timer.isActive), isEmpty);

      final joinedTimers = <_TrackedTimer>[];
      final joinedBle = _FakeBlePackets();
      addTearDown(joinedBle.dispose);
      final joiner = _AdversarialJoiner();
      final joinedService = _autoService(
        ble: joinedBle,
        joiner: joiner,
        autoJoinTimeout: const Duration(seconds: 10),
      );
      addTearDown(joinedService.dispose);
      final joinedEp = await runZoned(
        () => _open(joinedService, ssid: 'WiFi-timer-joined'),
        zoneSpecification: _trackTimers(joinedTimers),
      );
      expect(joinedEp.ip, '192.168.4.1');
      expect(joinedTimers.where((timer) => timer.isActive), isEmpty);

      final cancelTimers = <_TrackedTimer>[];
      final cancelBle = _FakeBlePackets();
      addTearDown(cancelBle.dispose);
      final join = Completer<WifiAutoJoinStatus>();
      final cancelJoiner = _AdversarialJoiner(
        joinHandler: (ssid, password) => join.future,
      );
      await runZoned(() async {
        final cancelService = _autoService(
          ble: cancelBle,
          joiner: cancelJoiner,
          autoJoinTimeout: const Duration(seconds: 10),
        );
        addTearDown(cancelService.dispose);
        final future = _open(cancelService, ssid: 'WiFi-timer-cancel');
        final expectation = expectLater(
          future,
          throwsA(_cancelledStateError()),
        );
        await _waitUntil(
          () => cancelJoiner.joinCalls == 1,
          reason: 'auto-join started',
        );
        await cancelService.cancel();
        await expectation;
        await _pump();
      }, zoneSpecification: _trackTimers(cancelTimers));
      expect(
        cancelTimers.where((timer) => timer.isActive),
        isEmpty,
        reason: 'cancelling a pending join must cancel its timeout timer',
      );
    },
  );

  test(
    'cancel is idempotent while a restore hangs and late join restores again',
    () async {
      final ble = _FakeBlePackets();
      addTearDown(ble.dispose);
      final join = Completer<WifiAutoJoinStatus>();
      final joiner = _AdversarialJoiner(
        joinHandler: (ssid, password) => join.future,
      );
      final service = _autoService(
        ble: ble,
        joiner: joiner,
        autoJoinTimeout: const Duration(seconds: 5),
        autoJoinRestoreTimeout: const Duration(seconds: 5),
      );
      addTearDown(service.dispose);

      final openFuture = _open(service, ssid: 'WiFi-late-restore');
      final expectation = expectLater(
        openFuture,
        throwsA(_cancelledStateError()),
      );
      await _waitUntil(() => joiner.joinCalls == 1, reason: 'join started');

      final firstRestoreGate = Completer<void>();
      var restoreInvocations = 0;
      joiner.restoreHandler = () {
        restoreInvocations++;
        return restoreInvocations == 1
            ? firstRestoreGate.future
            : Future<void>.value();
      };

      final watch = Stopwatch()..start();
      await service.cancel();
      await expectation;
      watch.stop();
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      await _waitUntil(
        () => joiner.restoreCalls >= 1,
        reason: 'cancel restore invoked',
      );
      expect(joiner.restoreCalls, 1);

      await service.cancel();
      await _pump();
      expect(
        joiner.restoreCalls,
        1,
        reason: 'a second cancel with no active join must not restore again',
      );

      join.complete(WifiAutoJoinStatus.joined);
      await _waitUntil(
        () => joiner.restoreCalls >= 2,
        reason: 'late joined restore runs independently of the hung restore',
        timeout: const Duration(milliseconds: 500),
      );
      expect(joiner.restoreCalls, 2);

      firstRestoreGate.complete();
      await _pump();
      expect(joiner.restoreCalls, 2);
    },
  );

  test(
    'an asynchronous join error falls back, restores and leaks no error',
    () async {
      final ble = _FakeBlePackets();
      addTearDown(ble.dispose);
      final joiner = _AdversarialJoiner(
        joinHandler: (ssid, password) =>
            Future<WifiAutoJoinStatus>.error(StateError('join exploded')),
      );
      final service = _autoService(ble: ble, joiner: joiner);
      addTearDown(service.dispose);
      final device = await _LoopbackDevice.start();
      addTearDown(device.close);

      final uncaught = <Object>[];
      late WifiEndpoint ep;
      late String messageBeforeTransfer;
      late List<String> saved;
      await runZonedGuarded(
        () async {
          ep = await _open(service, ssid: 'WiFi-async-error');
          await _pump();
          messageBeforeTransfer = service.current.message;
          saved = await service
              .transferFiles(
                endpoint: device.endpoint,
                files: [OfflineFileEntry(fileId: 1718000001, sizeBytes: 20)],
                useSsl: false,
              )
              .timeout(const Duration(seconds: 8));
          await _pump();
        },
        (error, stack) {
          uncaught.add(error);
        },
      );

      expect(uncaught, isEmpty);
      expect(ep.ip, '192.168.4.1');
      expect(messageBeforeTransfer, '未能自动连接设备热点，请手动加入「WiFi-async-error」');
      expect(service.current.phase, ExportPhase.done);
      expect(service.current.error, isNull);
      expect(joiner.joinCalls, 1);
      expect(joiner.restoreCalls, 1);
      expect(saved, [_root.exportPath(1718000001)]);
    },
  );

  test(
    'synchronous restore throws are swallowed on teardown and cancel',
    () async {
      final device = await _LoopbackDevice.start();
      addTearDown(device.close);

      final ble1 = _FakeBlePackets();
      addTearDown(ble1.dispose);
      final joiner1 = _AdversarialJoiner();
      final service1 = _autoService(ble: ble1, joiner: joiner1);
      addTearDown(service1.dispose);
      await _open(service1, ssid: 'WiFi-sync-restore-transfer');
      joiner1.restoreHandler = () {
        throw StateError('sync restore failure');
      };

      final uncaught1 = <Object>[];
      late List<String> saved1;
      await runZonedGuarded(
        () async {
          saved1 = await service1
              .transferFiles(
                endpoint: device.endpoint,
                files: [OfflineFileEntry(fileId: 1718000011, sizeBytes: 20)],
                useSsl: false,
              )
              .timeout(const Duration(seconds: 8));
          await _pump();
        },
        (error, stack) {
          uncaught1.add(error);
        },
      );
      expect(uncaught1, isEmpty);
      expect(saved1, [_root.exportPath(1718000011)]);
      expect(service1.current.phase, ExportPhase.done);
      expect(service1.current.error, isNull);
      expect(joiner1.restoreCalls, 1);

      final ble2 = _FakeBlePackets();
      addTearDown(ble2.dispose);
      final joiner2 = _AdversarialJoiner();
      final service2 = _autoService(ble: ble2, joiner: joiner2);
      addTearDown(service2.dispose);
      await _open(service2, ssid: 'WiFi-sync-restore-cancel');
      joiner2.restoreHandler = () {
        throw StateError('sync restore failure on cancel');
      };
      final uncaught2 = <Object>[];
      await runZonedGuarded(
        () async {
          await service2.cancel();
          await _pump();
        },
        (error, stack) {
          uncaught2.add(error);
        },
      );
      expect(uncaught2, isEmpty);
      expect(joiner2.restoreCalls, 1);
    },
  );

  test(
    'switching auto-join off still restores a residual active join',
    () async {
      final ble = _FakeBlePackets();
      addTearDown(ble.dispose);
      final joiner = _AdversarialJoiner();
      final service = _autoService(ble: ble, joiner: joiner);
      addTearDown(service.dispose);

      final ep1 = await _open(service, ssid: 'WiFi-off-1');
      await _pump();
      expect(ep1.ip, '192.168.4.1');
      expect(joiner.joinCalls, 1);
      expect(joiner.restoreCalls, 0);

      service.autoJoinHotspot = false;
      final ep2 = await _open(service, ssid: 'WiFi-off-2');
      await _pump();
      expect(ep2.ip, '192.168.4.1');
      expect(joiner.restoreCalls, 1);
      expect(joiner.canAutoJoinCalls, 1);
      expect(joiner.joinCalls, 1);
      expect(service.current.message, '设备热点已就绪，请加入「WiFi-off-2」');

      await _open(service, ssid: 'WiFi-off-3');
      await _pump();
      expect(joiner.restoreCalls, 1);
      expect(joiner.canAutoJoinCalls, 1);
      expect(joiner.joinCalls, 1);
      expect(service.current.message, '设备热点已就绪，请加入「WiFi-off-3」');
    },
  );

  test('an old join completing while a new open reads capability does not restore or pollute it', () async {
    final ble = _FakeBlePackets();
    addTearDown(ble.dispose);
    final join1 = Completer<WifiAutoJoinStatus>();
    final join2 = Completer<WifiAutoJoinStatus>();
    final can2 = Completer<bool>();
    late _AdversarialJoiner joiner;
    joiner = _AdversarialJoiner(
      canAutoJoinHandler: () =>
          joiner.canAutoJoinCalls == 1 ? Future<bool>.value(true) : can2.future,
      joinHandler: (ssid, password) =>
          joiner.joinCalls == 1 ? join1.future : join2.future,
    );
    final service = _autoService(
      ble: ble,
      joiner: joiner,
      autoJoinTimeout: const Duration(milliseconds: 250),
      autoJoinRestoreTimeout: const Duration(seconds: 2),
    );
    addTearDown(service.dispose);

    final ep1 = await _open(service, ssid: 'WiFi-gen-old');
    await _pump();
    expect(ep1.ip, '192.168.4.1');
    expect(service.current.message, '未能自动连接设备热点，请手动加入「WiFi-gen-old」');
    expect(joiner.joinCalls, 1);
    expect(joiner.restoreCalls, 0);

    final secondOpen = _open(service, ssid: 'WiFi-gen-new');
    await _waitUntil(
      () => joiner.canAutoJoinCalls == 2 && joiner.restoreCalls == 1,
      reason: 'new open waiting in capability after entry restore',
    );
    expect(joiner.joinCalls, 1);

    join1.complete(WifiAutoJoinStatus.joined);
    await _pump();
    expect(
      joiner.restoreCalls,
      1,
      reason: 'an old generation late join must not restore while the newer '
          'session owns the Wi-Fi link',
    );

    can2.complete(true);
    await _waitUntil(
      () => joiner.joinCalls == 2,
      reason: 'second join started',
    );
    join2.complete(WifiAutoJoinStatus.failed);
    final ep2 = await secondOpen.timeout(const Duration(seconds: 3));
    await _pump();
    expect(ep2.ip, '192.168.4.1');
    expect(service.current.message, '未能自动连接设备热点，请手动加入「WiFi-gen-new」');
    expect(joiner.restoreCalls, 1);
    await service.cancel();
    await _pump();
  });

  test(
    'cancel during startup delay restores a residual active join once',
    () async {
      final ble = _FakeBlePackets();
      addTearDown(ble.dispose);
      final joiner = _AdversarialJoiner();
      final service = _autoService(ble: ble, joiner: joiner);
      addTearDown(service.dispose);

      await _open(service, ssid: 'WiFi-residual-1');
      expect(joiner.joinCalls, 1);
      expect(joiner.restoreCalls, 0);
      final events = <ExportProgress>[];
      final sub = service.progress.listen(events.add);
      addTearDown(sub.cancel);

      final configured = Completer<void>();
      final future = service.openSoftAp(
        ssid: 'WiFi-residual-2',
        password: 'pw',
        timeout: const Duration(seconds: 2),
        startupDelay: const Duration(seconds: 5),
        onConfigured: () async {
          if (!configured.isCompleted) configured.complete();
        },
      );
      final expectation = expectLater(future, throwsA(_cancelledStateError()));
      await configured.future.timeout(const Duration(seconds: 2));
      await service.cancel();
      await expectation;
      await _waitUntil(
        () => joiner.restoreCalls >= 1,
        reason: 'cancel restores residual active join',
      );
      await _pump();
      expect(joiner.restoreCalls, 1);
      expect(joiner.joinCalls, 1);
      final idleIndex = events.lastIndexWhere(
        (event) => event.phase == ExportPhase.idle,
      );
      expect(idleIndex, isNot(-1));
      expect(events.sublist(idleIndex + 1), isEmpty);
    },
  );

  test(
    'dispose while a join is active restores once and keeps the journal',
    () async {
      final ble = _FakeBlePackets();
      addTearDown(ble.dispose);
      final joiner = _AdversarialJoiner();
      final service = _autoService(ble: ble, joiner: joiner);
      addTearDown(() async {
        try {
          await service.dispose();
        } catch (_) {}
      });
      await _open(service, ssid: 'WiFi-dispose-restore');
      expect(joiner.joinCalls, 1);
      expect(joiner.restoreCalls, 0);

      final journalDir = Directory(p.join(_root.root.path, 'AnkerRecorder'));
      final journal = File(
        p.join(journalDir.path, WifiExportJournalStore.fileName),
      );
      await WifiExportJournalStore().write(
        WifiExportPlan(
          targetDir: _root.exportsDir.path,
          items: const [
            WifiExportPlanItem(fileId: 1718000021, payloadBytes: 160),
          ],
        ),
      );
      expect(await journal.exists(), isTrue);

      await service.dispose().timeout(const Duration(seconds: 2));
      await _waitUntil(
        () => joiner.restoreCalls >= 1,
        reason: 'dispose restores an active join',
      );
      await _pump();
      expect(joiner.restoreCalls, 1);
      expect(await journal.exists(), isTrue);
      await WifiExportJournalStore().clear();
    },
  );
}
