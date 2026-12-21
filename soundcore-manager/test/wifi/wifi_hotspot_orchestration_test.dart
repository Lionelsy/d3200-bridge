// Export-service orchestration for one-click hotspot cleanup: L order
// (close hotspot over BLE before disassociate), exactly one cleanup per
// session, auto-join retry, attention callback and bounded background BLE
// retry, and startup-recovery retry. No real network is touched.

import 'dart:async';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/wifi/wifi_auto_join.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _waitUntil(
  bool Function() condition, {
  required String reason,
  Duration timeout = const Duration(seconds: 4),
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

class _FakeJoiner implements WifiAutoJoiner {
  _FakeJoiner(this.log, {this.leaveHandler, this.restoreHandler});

  final List<String> log;
  Future<WifiLeaveResult> Function()? leaveHandler;
  Future<WifiRestoreResult> Function()? restoreHandler;
  Future<WifiAutoJoinStatus> Function(String ssid)? joinHandler;
  WifiPrepareResult? prepareResult;
  WifiRecoveryResult recoveryResult = const WifiRecoveryResult(
    WifiRecoveryOutcome.none,
  );

  int canAutoJoinCalls = 0;
  int prepareCalls = 0;
  int joinCalls = 0;
  int leaveCalls = 0;
  int restoreCalls = 0;
  int clearCalls = 0;
  int shutdownCalls = 0;
  int recoveryCalls = 0;
  List<WifiLeaveResult> leaveResults = <WifiLeaveResult>[];
  List<WifiRestoreResult> restoreResults = <WifiRestoreResult>[];

  @override
  Future<bool> get canAutoJoin async {
    canAutoJoinCalls++;
    return true;
  }

  @override
  Future<WifiPrepareResult> prepareSession({
    required String targetSsid,
    required String deviceIp,
  }) async {
    prepareCalls++;
    log.add('prepare');
    final configured = prepareResult;
    if (configured != null) return configured;
    return const WifiPrepareResult(
      admitted: true,
      status: WifiNetworkStatus(
        supported: true,
        poweredOn: true,
        ssidState: WifiSsidState.known,
        ssid: 'Home',
        canDisassociate: true,
      ),
      previous: WifiPreviousNetwork.named('Home'),
    );
  }

  @override
  Future<WifiAutoJoinStatus> joinHidden({
    required String ssid,
    required String password,
    Future<bool> Function()? confirmOnHotspot,
  }) async {
    joinCalls++;
    log.add('join');
    final handler = joinHandler;
    if (handler != null) return handler(ssid);
    return WifiAutoJoinStatus.joined;
  }

  @override
  Future<WifiLeaveResult> leave({Future<bool> Function()? isOnHotspot}) async {
    leaveCalls++;
    log.add('leave');
    final handler = leaveHandler;
    if (handler != null) return handler();
    if (leaveResults.isNotEmpty) return leaveResults.removeAt(0);
    return WifiLeaveResult.left;
  }

  @override
  Future<WifiRestoreResult> restorePrevious({
    Future<bool> Function()? isOnHotspot,
  }) async {
    restoreCalls++;
    log.add('restore');
    final handler = restoreHandler;
    if (handler != null) return handler();
    if (restoreResults.isNotEmpty) return restoreResults.removeAt(0);
    return WifiRestoreResult.restored;
  }

  @override
  Future<void> clearSession() async {
    clearCalls++;
    log.add('clear');
  }

  @override
  Future<void> leaveForShutdown() async {
    shutdownCalls++;
    log.add('shutdown');
  }

  @override
  Future<WifiRecoveryResult> recoverInterruptedSession({
    Future<bool> Function()? isOnHotspot,
  }) async {
    recoveryCalls++;
    log.add('recover');
    return recoveryResult;
  }
}

class _FakeBle {
  _FakeBle(this.log);

  static const int replyPort = 4433;
  final List<String> log;
  final StreamController<DecodedPacket> _controller =
      StreamController<DecodedPacket>.broadcast(sync: true);

  Stream<DecodedPacket> get stream => _controller.stream;
  Future<void> dispose() => _controller.close();

  Future<void> write(List<int> frame) async {
    if (frame.length < 7) return;
    if (frame[5] == RxCmd.transportType && frame[6] == 0x02) {
      log.add('ble-close');
    } else {
      log.add('ble-write');
    }
    if (frame[5] != RxCmd.transportType || frame[6] != RxCmd.wifiConfigId) {
      return;
    }
    if (!_controller.isClosed) {
      _controller.add(_wifiConfigReply());
    }
  }
}

DecodedPacket _wifiConfigReply() {
  final raw = Uint8List(17);
  raw[4] = 0x01;
  raw[5] = RxCmd.transportType;
  raw[6] = RxCmd.wifiConfigId;
  raw[9] = 1;
  raw[10] = 4;
  raw[11] = 168;
  raw[12] = 192;
  raw[13] = _FakeBle.replyPort & 0xFF;
  raw[14] = (_FakeBle.replyPort >> 8) & 0xFF;
  return DecodedPacket(
    raw: raw,
    statusByte: 0x01,
    cmdType: RxCmd.transportType,
    cmdId: RxCmd.wifiConfigId,
    payload: Uint8List(0),
  );
}

WifiExportService _service({
  required _FakeBle ble,
  required _FakeJoiner joiner,
  Future<bool> Function()? reconnect,
  List<bool>? attention,
  Duration autoJoinTimeout = const Duration(seconds: 2),
  Duration bleCloseRetryInterval = const Duration(seconds: 5),
  Duration bleCloseRetryWindow = const Duration(seconds: 60),
}) => WifiExportService(
  blePackets: ble.stream,
  bleWrite: ble.write,
  autoJoiner: joiner,
  autoJoinHotspot: true,
  autoJoinTimeout: autoJoinTimeout,
  autoJoinCapabilityTimeout: const Duration(seconds: 2),
  autoJoinRestoreTimeout: const Duration(seconds: 2),
  autoJoinLeaveTimeout: const Duration(seconds: 2),
  bleReconnectBudget: const Duration(milliseconds: 50),
  bleCloseRetryInterval: bleCloseRetryInterval,
  bleCloseRetryWindow: bleCloseRetryWindow,
  reconnectBleForClose: reconnect,
  onHotspotAttentionChanged: attention?.add,
  fileDoneGrace: Duration.zero,
);

Future<WifiEndpoint> _open(WifiExportService service, {String ssid = 'WiFi-orch'}) =>
    service.openSoftAp(
      ssid: ssid,
      password: 'pw',
      timeout: const Duration(seconds: 2),
      startupDelay: Duration.zero,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('cancel cleanup closes the device hotspot before leave and restore',
      () async {
    final log = <String>[];
    final ble = _FakeBle(log);
    addTearDown(ble.dispose);
    final joiner = _FakeJoiner(log);
    final service = _service(ble: ble, joiner: joiner);
    addTearDown(service.dispose);

    await _open(service);
    expect(joiner.joinCalls, 1);
    expect(joiner.leaveCalls, 0);

    await service.cancel();
    await service.cancel();
    await _waitUntil(
      () => joiner.leaveCalls >= 1 && joiner.restoreCalls >= 1,
      reason: 'cancel cleanup L then R',
    );
    await pumpEventQueue();

    expect(joiner.leaveCalls, 1);
    expect(joiner.restoreCalls, 1);
    expect(log.where((e) => e == 'ble-close'), hasLength(1));
    final closeIndex = log.indexOf('ble-close');
    final leaveIndex = log.indexOf('leave');
    final restoreIndex = log.indexOf('restore');
    expect(closeIndex, greaterThanOrEqualTo(0));
    expect(leaveIndex, greaterThan(closeIndex));
    expect(restoreIndex, greaterThan(leaveIndex));
  });

  test('retryAutoJoin issues a fresh join without a leave/restore round',
      () async {
    final log = <String>[];
    final ble = _FakeBle(log);
    addTearDown(ble.dispose);
    var joins = 0;
    final joiner = _FakeJoiner(log)
      ..joinHandler = (ssid) async {
        joins++;
        return joins == 1
            ? WifiAutoJoinStatus.failed
            : WifiAutoJoinStatus.joined;
      };
    final service = _service(ble: ble, joiner: joiner);
    addTearDown(service.dispose);

    final ep = await _open(service, ssid: 'WiFi-retry');
    expect(ep.ip, '192.168.4.1');
    expect(joiner.joinCalls, 1);
    expect(service.current.phase, ExportPhase.awaitJoin);
    expect(service.current.autoJoinStage, isNull);

    await service.retryAutoJoin();

    expect(joiner.joinCalls, 2);
    expect(joiner.leaveCalls, 0);
    expect(joiner.restoreCalls, 0);
    expect(service.current.phase, ExportPhase.awaitJoin);
    expect(service.current.autoJoinStage, WifiAutoJoinStage.connected);
    expect(service.current.message, '已连接设备热点「WiFi-retry」');
  });

  test('attention starts bounded background BLE-close retries and dispose stops them',
      () async {
    final log = <String>[];
    final ble = _FakeBle(log);
    addTearDown(ble.dispose);
    final joiner = _FakeJoiner(
      log,
      leaveHandler: () async => WifiLeaveResult.stillOnHotspot,
      restoreHandler: () async => WifiRestoreResult.failed,
    );
    final attention = <bool>[];
    var reconnects = 0;
    final retried = Completer<void>();
    final service = _service(
      ble: ble,
      joiner: joiner,
      attention: attention,
      bleCloseRetryInterval: const Duration(milliseconds: 8),
      bleCloseRetryWindow: const Duration(milliseconds: 180),
      reconnect: () async {
        reconnects++;
        if (!retried.isCompleted) retried.complete();
        return true;
      },
    );
    addTearDown(service.dispose);

    await _open(service);
    await service.cancel();
    await _waitUntil(
      () => joiner.leaveCalls >= 1 && joiner.restoreCalls >= 1,
      reason: 'cleanup reaches attention',
    );
    expect(attention, contains(true));
    await retried.future.timeout(const Duration(seconds: 1));
    expect(reconnects, greaterThanOrEqualTo(1));

    await service.dispose();
    final afterDispose = reconnects;
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(reconnects, afterDispose);
  });

  test('startup recovery retry closes BLE, refuses R after failed leave and reports attention',
      () async {
    final log = <String>[];
    final ble = _FakeBle(log);
    addTearDown(ble.dispose);
    final joiner = _FakeJoiner(log)
      ..leaveResults = <WifiLeaveResult>[
        WifiLeaveResult.stillOnHotspot,
        WifiLeaveResult.left,
      ];
    final attention = <bool>[];
    var reconnects = 0;
    final service = _service(
      ble: ble,
      joiner: joiner,
      attention: attention,
      bleCloseRetryInterval: const Duration(seconds: 30),
      reconnect: () async {
        reconnects++;
        return true;
      },
    );
    addTearDown(service.dispose);

    expect(await service.retryStartupHotspotRecovery(), WifiRestoreResult.failed);
    expect(joiner.leaveCalls, 1);
    expect(joiner.restoreCalls, 0);
    expect(reconnects, 1);
    expect(attention, [true]);
    expect(service.lastLeaveOutcome, WifiLeaveResult.stillOnHotspot);

    expect(await service.retryStartupHotspotRecovery(), WifiRestoreResult.restored);
    expect(joiner.leaveCalls, 2);
    expect(joiner.restoreCalls, 1);
    expect(reconnects, 2);
    expect(attention.last, isFalse);
    expect(service.lastLeaveOutcome, WifiLeaveResult.left);
    expect(service.lastRestoreOutcome, WifiRestoreResult.restored);
  });

  test('recovery attention reports attention and a fresh session clears it',
      () async {
    final log = <String>[];
    final ble = _FakeBle(log);
    addTearDown(ble.dispose);
    final joiner = _FakeJoiner(log)
      ..recoveryResult = const WifiRecoveryResult(WifiRecoveryOutcome.attention);
    final attention = <bool>[];
    final service = _service(
      ble: ble,
      joiner: joiner,
      attention: attention,
      bleCloseRetryInterval: const Duration(seconds: 30),
    );
    addTearDown(service.dispose);

    final recovery = await service.recoverHotspotSession();
    expect(recovery.outcome, WifiRecoveryOutcome.attention);
    expect(attention, [true]);

    await _open(service);
    await service.cancel();
    await _waitUntil(
      () => joiner.leaveCalls >= 1,
      reason: 'cancel cleanup',
    );
    await pumpEventQueue();
    expect(attention.last, isFalse);
  });

  test('a slow join that lands after autoJoinTimeout runs one ordered cleanup',
      () async {
    final log = <String>[];
    final ble = _FakeBle(log);
    addTearDown(ble.dispose);
    final gate = Completer<WifiAutoJoinStatus>();
    final joiner = _FakeJoiner(log)..joinHandler = (ssid) => gate.future;
    joiner.leaveHandler = () async {
      log.add('disassociate');
      return WifiLeaveResult.left;
    };
    var reconnects = 0;
    final service = _service(
      ble: ble,
      joiner: joiner,
      autoJoinTimeout: const Duration(milliseconds: 20),
      bleCloseRetryInterval: const Duration(seconds: 30),
      reconnect: () async {
        reconnects++;
        return true;
      },
    );
    addTearDown(service.dispose);

    await _open(service, ssid: 'WiFi-slow');
    expect(joiner.joinCalls, 1);
    expect(joiner.leaveCalls, 0);
    expect(joiner.restoreCalls, 0);

    gate.complete(WifiAutoJoinStatus.joined);
    await _waitUntil(
      () => joiner.restoreCalls >= 1,
      reason: 'late join cleanup L then R',
    );
    await pumpEventQueue();
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(joiner.leaveCalls, 1);
    expect(joiner.restoreCalls, 1);
    expect(reconnects, 1, reason: 'BLE reconnect runs before disassociate');
    expect(log.where((e) => e == 'ble-close'), hasLength(1));
    final closeIndex = log.indexOf('ble-close');
    final disassociateIndex = log.indexOf('disassociate');
    final restoreIndex = log.indexOf('restore');
    expect(closeIndex, greaterThanOrEqualTo(0));
    expect(disassociateIndex, greaterThan(closeIndex));
    expect(restoreIndex, greaterThan(disassociateIndex));
  });

  test('prepared admin-required capability refuses auto-join without L/R',
      () async {
    final log = <String>[];
    final ble = _FakeBle(log);
    addTearDown(ble.dispose);
    final joiner = _FakeJoiner(log)
      ..prepareResult = const WifiPrepareResult(
        admitted: true,
        status: WifiNetworkStatus(
          supported: true,
          poweredOn: true,
          ssidState: WifiSsidState.known,
          ssid: 'Home',
          canDisassociate: true,
        ),
        previous: WifiPreviousNetwork.named('Home'),
        adminRequiredForAssociation: true,
      );
    final service = _service(ble: ble, joiner: joiner);
    addTearDown(service.dispose);

    await _open(service, ssid: 'WiFi-admin');

    expect(joiner.joinCalls, 0);
    expect(joiner.leaveCalls, 0);
    expect(joiner.restoreCalls, 0);
    expect(
      service.current.message,
      '系统要求管理员授权，无法自动加入设备热点，请手动加入并打开 Wi‑Fi 设置。',
    );
    expect(service.current.autoJoinStage, isNull);
  });

  test('startup retry treats noPreviousNetwork as resolved and clears attention',
      () async {
    final log = <String>[];
    final ble = _FakeBle(log);
    addTearDown(ble.dispose);
    final joiner = _FakeJoiner(log)
      ..recoveryResult = const WifiRecoveryResult(WifiRecoveryOutcome.attention)
      ..restoreResults = <WifiRestoreResult>[
        WifiRestoreResult.noPreviousNetwork,
      ];
    final attention = <bool>[];
    final service = _service(
      ble: ble,
      joiner: joiner,
      attention: attention,
      bleCloseRetryInterval: const Duration(seconds: 30),
    );
    addTearDown(service.dispose);

    final recovery = await service.recoverHotspotSession();
    expect(recovery.outcome, WifiRecoveryOutcome.attention);
    expect(attention, [true]);

    expect(
      await service.retryStartupHotspotRecovery(),
      WifiRestoreResult.noPreviousNetwork,
    );
    expect(service.lastRestoreOutcome, WifiRestoreResult.noPreviousNetwork);
    expect(attention, [true, false]);
  });

  test('BLE close retry defaults to a 5 s interval over a 60 s window and stops',
      () async {
    final defaultsLog = <String>[];
    final defaultsBle = _FakeBle(defaultsLog);
    addTearDown(defaultsBle.dispose);
    final defaults = _service(
      ble: defaultsBle,
      joiner: _FakeJoiner(defaultsLog),
    );
    addTearDown(defaults.dispose);
    expect(defaults.bleCloseRetryInterval, const Duration(seconds: 5));
    expect(defaults.bleCloseRetryWindow, const Duration(seconds: 60));

    final log = <String>[];
    final ble = _FakeBle(log);
    addTearDown(ble.dispose);
    final joiner = _FakeJoiner(
      log,
      leaveHandler: () async => WifiLeaveResult.stillOnHotspot,
      restoreHandler: () async => WifiRestoreResult.failed,
    );
    var reconnects = 0;
    final service = _service(
      ble: ble,
      joiner: joiner,
      bleCloseRetryInterval: const Duration(milliseconds: 10),
      bleCloseRetryWindow: const Duration(milliseconds: 40),
      reconnect: () async {
        reconnects++;
        return true;
      },
    );
    addTearDown(service.dispose);

    await _open(service);
    await service.cancel();
    await _waitUntil(
      () => joiner.leaveCalls >= 1 && joiner.restoreCalls >= 1,
      reason: 'cleanup reaches attention',
    );
    await _waitUntil(
      () => reconnects >= 1,
      reason: 'first bounded BLE close retry',
    );
    await Future<void>.delayed(const Duration(milliseconds: 120));
    final settled = reconnects;
    expect(settled, lessThanOrEqualTo(8));
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(reconnects, settled, reason: 'retries stop after the window');
  });
}
