// Reproduction: `continuePendingWifiExport` clobbers a resume transfer that
// started while it was waiting for the SoftAP network.
//
// `continuePendingWifiExport` stores `_wifiResumePlan` before awaiting
// `waitForSoftApNetwork`. A concurrent `continueWifiExport()` sees that plan
// and starts the resume transfer (`connectingWs`/`transferring`). The real
// service's `waitForSoftApNetwork` returns false once the progress phase leaves
// the join wait (`_softApWaitPhaseEnded`), so the pending wait returns false;
// the controller's `if (!ready)` branch then unconditionally overwrites
// `statusMessage` with the manual-join failure copy and `exportProgress.phase`
// with `awaitJoin` — even though the transfer is still running or already done.
//
// The fake below models the real service's progress/phase behavior and lets
// the test deterministically release the wait after the transfer has moved
// past `awaitJoin`.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';

late AppTestRoot _root;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _GateWifi wifi;
  late _ResumeBle ble;
  late List<String> events;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_race_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    for (final path in [
      _root.settingsFile.path,
      '${_root.settingsFile.path}.tmp',
      '${_root.settingsFile.path}.legacy.bak',
      '${_root.settingsFile.path}.corrupt.bak',
    ]) {
      try {
        if (await File(path).exists()) await File(path).delete();
      } catch (_) {}
    }
    events = <String>[];
    wifi = _GateWifi(events);
    ble = _ResumeBle(events);
  });

  tearDown(() async {
    await wifi.close();
    await ble.dispose();
    final dir = _root.exportsDir;
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  RecorderController controller() {
    final c = RecorderController(
      loadPersistedState: false,
      ble: ble,
      wifi: wifi,
      audioProfileSink: (_) async {},
      deviceStartProbeTimeout: const Duration(milliseconds: 30),
      fileListQuietWindow: const Duration(milliseconds: 10),
      fileListPageTimeout: const Duration(milliseconds: 100),
      fileListRunTimeout: const Duration(milliseconds: 200),
    );
    c
      ..connected = true
      ..encryptReady = true
      ..bound = true
      ..autoRealtime = false
      ..phase = AppPhase.ready;
    addTearDown(c.dispose);
    return c;
  }

  WifiExportPlan planFor(int id) => WifiExportPlan(
    targetDir: _root.exportsDir.path,
    items: [WifiExportPlanItem(fileId: id, payloadBytes: 160)],
  );

  Future<String> writeTarget(int fileId) async {
    final dir = _root.exportsDir;
    await dir.create(recursive: true);
    final file = File('${dir.path}/$fileId.opus');
    await file.writeAsBytes(List<int>.filled(160, 7), flush: true);
    return file.path;
  }

  test(
    'a manual continue during the SoftAP wait must not be overwritten to '
    'awaitJoin while its transfer is still running',
    () async {
      final c = controller();
      final id = 1783931001;
      final path = await writeTarget(id);
      wifi.nextPlan = planFor(id);
      wifi.rawPaths = [path];
      wifi.waitGate = Completer<bool>();
      wifi.continuePendingBatchGate = Completer<void>();

      final pending = c.continuePendingWifiExport();
      await _until(() => wifi.waitCalls == 1, reason: 'network wait in flight');

      // The join panel's probe/manual action calls the public continue entry
      // while the automatic wait is still pending.
      final manual = c.continueWifiExport();
      await _until(
        () =>
            wifi.continuePendingBatchCalls == 1 &&
            c.exportProgress.phase == ExportPhase.transferring,
        reason: 'manual resume transfer running',
      );

      // Real waitForSoftApNetwork returns false once the transfer leaves the
      // awaitJoin phase (`_softApWaitPhaseEnded`).
      wifi.waitGate!.complete(false);
      await pending;

      expect(
        c.exportProgress.phase,
        isNot(ExportPhase.awaitJoin),
        reason:
            'the pending wait must not overwrite the running transfer phase',
      );
      expect(c.needsWifiJoin, isFalse);
      expect(
        c.exportProgress.phase,
        anyOf(ExportPhase.connectingWs, ExportPhase.transferring),
      );
      expect(
        c.statusMessage,
        isNot(contains('未能自动连接设备热点')),
        reason: 'the manual-join failure message is stale for a running '
            'transfer',
      );

      wifi.continuePendingBatchGate!.complete();
      final paths = await manual;
      expect(paths, [path]);
      expect(c.exportProgress.phase, ExportPhase.done);
      expect(c.wifiExportVerified, isTrue);
      expect(c.wifiExportSavedPaths, [path]);
    },
  );

  test(
    'a manual continue that finishes before the SoftAP wait returns false '
    'keeps the done state',
    () async {
      final c = controller();
      final id = 1783931002;
      final path = await writeTarget(id);
      wifi.nextPlan = planFor(id);
      wifi.rawPaths = [path];
      wifi.waitGate = Completer<bool>();

      final pending = c.continuePendingWifiExport();
      await _until(() => wifi.waitCalls == 1, reason: 'network wait in flight');

      final paths = await c.continueWifiExport();
      expect(paths, [path]);
      expect(c.exportProgress.phase, ExportPhase.done);
      expect(c.wifiExportVerified, isTrue);
      final completedStatus = c.statusMessage;

      // The wait only observes that the phase left awaitJoin after the
      // transfer already completed.
      wifi.waitGate!.complete(false);
      await pending;

      expect(c.exportProgress.phase, ExportPhase.done,
          reason: 'a stale wait result must not rewind a completed export');
      expect(c.needsWifiJoin, isFalse);
      expect(c.statusMessage, completedStatus);
      expect(c.statusMessage, isNot(contains('未能自动连接设备热点')));
      expect(c.wifiExportVerified, isTrue);
      expect(c.wifiExportSavedPaths, [path]);
    },
  );
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 3),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

class _ResumeBle extends BleService {
  _ResumeBle(this.events);

  final List<String> events;
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  bool connectedFlag = true;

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
  Future<void> writeCommand(List<int> frame) async {}

  @override
  Future<void> disconnect() async {
    events.add('disconnect');
    connectedFlag = false;
    if (!_connection.isClosed) _connection.add(false);
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }

  @override
  Future<void> startScan({Duration timeout = const Duration(seconds: 30)}) async {
    events.add('startScan');
  }

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connection.close();
  }
}

class _GateWifi extends WifiExportService {
  _GateWifi(this.events)
    : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final List<String> events;
  final endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );
  final _progress = StreamController<ExportProgress>.broadcast();

  WifiExportPlan? nextPlan;
  List<String> rawPaths = const [];
  bool waitResult = true;
  Completer<void>? continuePendingBatchGate;
  Completer<bool>? waitGate;
  int pendingBatchCalls = 0;
  int openCalls = 0;
  int waitCalls = 0;
  int continuePendingBatchCalls = 0;
  int continuePendingBatchToCalls = 0;
  final List<WifiEndpoint> waitEndpoints = [];

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  Future<void> close() => _progress.close();

  @override
  Future<WifiExportPlan?> pendingBatch() async {
    pendingBatchCalls++;
    events.add('pendingBatch');
    return nextPlan;
  }

  @override
  Future<WifiEndpoint> openSoftAp({
    String? ssid,
    String? password,
    Duration timeout = const Duration(seconds: 45),
    Duration startupDelay = WifiExportService.softApStartupDelay,
    Future<void> Function()? onConfigured,
  }) async {
    openCalls++;
    events.add('openSoftAp');
    _progress.add(
      ExportProgress(
        phase: ExportPhase.awaitJoin,
        message: '设备热点启动中…',
        ssid: endpoint.ssid,
        password: endpoint.password,
        endpoint: endpoint,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    if (onConfigured != null) await onConfigured();
    return endpoint;
  }

  Future<List<String>> _runTransfer() async {
    // The real service emits these phases before its first await, which is
    // what makes `waitForSoftApNetwork` observe `_softApWaitPhaseEnded`.
    _progress.add(
      ExportProgress(
        phase: ExportPhase.connectingWs,
        message: '正在连接 WebSocket ${endpoint.displayEndpoint}…',
        endpoint: endpoint,
        totalFiles: 1,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    _progress.add(
      ExportProgress(
        phase: ExportPhase.transferring,
        message: '正在传输…',
        endpoint: endpoint,
        totalFiles: 1,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    final gate = continuePendingBatchGate;
    if (gate != null) await gate.future;
    final paths = rawPaths;
    nextPlan = null;
    return paths;
  }

  @override
  Future<List<String>> transferFiles({
    required WifiEndpoint endpoint,
    required List<OfflineFileEntry> files,
    bool useSsl = true,
  }) async {
    events.add('transferFiles');
    return _runTransfer();
  }

  @override
  Future<List<String>> continuePendingBatch() async {
    continuePendingBatchCalls++;
    events.add('continuePendingBatch');
    return _runTransfer();
  }

  @override
  Future<List<String>> continuePendingBatchTo(
    WifiEndpoint endpoint, {
    bool useSsl = true,
  }) async {
    continuePendingBatchToCalls++;
    return _runTransfer();
  }

  @override
  Future<void> discardPendingBatch() async {
    nextPlan = null;
  }

  @override
  Future<bool> waitForSoftApNetwork({
    required WifiEndpoint endpoint,
    Duration interval = WifiExportService.softApProbeInterval,
    Duration timeout = WifiExportService.softApProbeTimeout,
    Future<bool> Function(WifiEndpoint endpoint)? probe,
  }) async {
    waitCalls++;
    events.add('waitForSoftApNetwork');
    waitEndpoints.add(endpoint);
    final gate = waitGate;
    if (gate != null) return gate.future;
    return waitResult;
  }

  @override
  Future<void> cancel() async {
    events.add('cancel');
    _progress.add(ExportProgress(phase: ExportPhase.idle, message: '已取消导出'));
  }
}
