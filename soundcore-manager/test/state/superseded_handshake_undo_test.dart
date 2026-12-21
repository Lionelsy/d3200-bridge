// A cancelled/discarded pending Wi-Fi resume may still share an in-flight
// encryption handshake. When that handshake finishes late, its status/error
// publication must be undone back to the cancel/discard outcome snapshot.

import 'dart:async';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';
import '../support/notification_isolation.dart';

late AppTestRoot _root;

class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  bool connectedFlag = true;
  int writeCalls = 0;
  Completer<void>? writeGate;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<bool> get connectionState => _connection.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => connectedFlag;

  @override
  bool get isConnecting => false;

  @override
  Future<void> writeCommand(List<int> frame) async {
    writeCalls++;
    if (frame.length > 6 && frame[5] == 0x2E && frame[6] == 0x01) {
      final gate = writeGate;
      if (gate != null) await gate.future;
    }
  }

  @override
  Future<void> disconnect() async {
    connectedFlag = false;
    if (!_connection.isClosed) _connection.add(false);
  }

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connection.close();
  }
}

class _FakeWifi extends WifiExportService {
  _FakeWifi() : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final _progress = StreamController<ExportProgress>.broadcast();
  WifiExportPlan? nextPlan;
  int pendingBatchCalls = 0;
  int cancelCalls = 0;
  int discardCalls = 0;

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  @override
  Future<WifiExportPlan?> pendingBatch() async {
    pendingBatchCalls++;
    return nextPlan;
  }

  @override
  Future<void> discardPendingBatch() async {
    discardCalls++;
    nextPlan = null;
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
  }

  @override
  Future<void> dispose() async {
    await _progress.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('superseded_handshake_undo_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(installNotificationIsolation);
  tearDown(clearNotificationIsolation);

  WifiExportPlan planFor(int fileId) => WifiExportPlan(
    targetDir: _root.exportsDir.path,
    items: [WifiExportPlanItem(fileId: fileId, payloadBytes: 160)],
  );

  ({RecorderController controller, _FakeBle ble, _FakeWifi wifi}) makeHarness({
    required WifiExportPlan plan,
  }) {
    final ble = _FakeBle();
    final wifi = _FakeWifi()..nextPlan = plan;
    final c = RecorderController(
      loadPersistedState: false,
      ble: ble,
      wifi: wifi,
      audioProfileSink: (_) async {},
      persistedDeviceLoader: () async =>
          (bound: false, device: null, info: null),
      fileListQuietWindow: const Duration(milliseconds: 10),
      fileListPageTimeout: const Duration(milliseconds: 100),
      fileListRunTimeout: const Duration(milliseconds: 200),
    );
    c
      ..connected = true
      ..encryptReady = false
      ..bound = true
      ..autoRealtime = false
      ..phase = AppPhase.ready;
    addTearDown(() async {
      c.dispose();
      await ble.dispose();
      await wifi.dispose();
    });
    return (controller: c, ble: ble, wifi: wifi);
  }

  test('cancel during the pending resume restores the cancel outcome after a '
      'late handshake failure', () async {
    final h = makeHarness(plan: planFor(1784925101));
    final c = h.controller;
    await c.refreshPendingWifiExportForTesting();
    expect(c.hasPendingWifiExport, isTrue);

    final gate = Completer<void>();
    h.ble.writeGate = gate;
    var notifies = 0;
    c.addListener(() => notifies++);

    final pending = c.continuePendingWifiExport();
    await _until(
      () =>
          h.ble.writeCalls >= 1 &&
          c.phase == AppPhase.busy &&
          c.statusMessage == '正在准备设备…',
      reason: 'continue parked at the encryption handshake write',
    );
    expect(c.isWifiExportSession, isFalse);
    expect(c.isExporting, isFalse);

    await c.cancelWifiExport();
    await pumpEventQueue(times: 3);
    expect(c.statusMessage, '已取消导出');
    expect(c.errorMessage, isNull);
    expect(h.ble.writeCalls, 1);
    expect(h.wifi.cancelCalls, 1);

    final beforeLate = notifies;
    gate.completeError(StateError('publish key write failed'));
    await _until(
      () => notifies > beforeLate,
      reason: 'late handshake failure published',
    );
    await pumpEventQueue(times: 5);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await pending;

    expect(
      c.errorMessage,
      isNull,
      reason: 'the late shared-handshake failure must be compensated back to '
          'the cancel outcome error',
    );
    expect(
      c.statusMessage,
      '已取消导出',
      reason: 'the cancel outcome status must survive the late handshake '
          'failure',
    );
    expect(c.phase, isNot(AppPhase.busy));
    expect(h.wifi.cancelCalls, 1);
    expect(
      h.wifi.nextPlan,
      isNotNull,
      reason: 'cancel keeps the persisted resume plan',
    );
  });

  test('direct discard during the pending resume restores the empty outcome '
      'after a late handshake failure', () async {
    final h = makeHarness(plan: planFor(1784925201));
    final c = h.controller;
    await c.refreshPendingWifiExportForTesting();
    expect(c.hasPendingWifiExport, isTrue);

    final gate = Completer<void>();
    h.ble.writeGate = gate;
    final pending = c.continuePendingWifiExport();
    await _until(
      () =>
          h.ble.writeCalls >= 1 &&
          c.phase == AppPhase.busy &&
          c.statusMessage == '正在准备设备…',
      reason: 'continue parked at the encryption handshake write',
    );

    await c.discardPendingWifiExport().timeout(const Duration(seconds: 1));
    expect(h.wifi.discardCalls, 1);
    expect(c.hasPendingWifiExport, isFalse);
    expect(h.wifi.nextPlan, isNull);
    expect(c.phase, isNot(AppPhase.busy));
    expect(c.statusMessage, isNull);
    expect(c.errorMessage, isNull);

    gate.completeError(StateError('publish key write failed'));
    await pending;
    await pumpEventQueue(times: 5);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(
      c.errorMessage,
      isNull,
      reason: 'the late shared-handshake failure must not surface after a '
          'direct discard',
    );
    expect(c.statusMessage, isNull);
    expect(c.phase, isNot(AppPhase.busy));
    expect(c.hasPendingWifiExport, isFalse);
    expect(h.wifi.cancelCalls, 0);
  });

  test('a newer outcome owner suppresses the scheduled late undo', () async {
    final h = makeHarness(plan: planFor(1784925401));
    final c = h.controller;
    await c.refreshPendingWifiExportForTesting();

    final gate = Completer<void>();
    h.ble.writeGate = gate;
    final pending = c.continuePendingWifiExport();
    await _until(
      () =>
          h.ble.writeCalls >= 1 &&
          c.phase == AppPhase.busy &&
          c.statusMessage == '正在准备设备…',
      reason: 'continue parked at the encryption handshake write',
    );

    await c.cancelWifiExport();
    await pumpEventQueue(times: 3);
    expect(c.statusMessage, '已取消导出');
    expect(c.errorMessage, isNull);

    // A newer Wi-Fi outcome owner (manual continue) takes over before the
    // handshake settles; it advances the outcome epoch.
    final paths = await c.continueWifiExport();
    expect(paths, isEmpty);
    expect(c.errorMessage, '设备 Wi‑Fi 未就绪，请重新开始导出');

    gate.completeError(StateError('publish key write failed'));
    await pending;
    await pumpEventQueue(times: 5);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // The scheduled undo is skipped once the epoch moved on: the handshake
    // failure's publication stays in place instead of being rolled back to
    // the older cancel snapshot (whose error was null).
    expect(c.errorMessage, '设备通信中断，请重新连接');
    expect(c.errorMessage, isNotNull);
    expect(c.statusMessage, '已取消导出');
  });
}

Future<void> _until(
  bool Function() condition, {
  required String reason,
  Duration timeout = const Duration(seconds: 3),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}
