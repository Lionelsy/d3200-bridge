// Adversarial cancellation, disposal and failure races for resuming a Wi-Fi
// export from its journal.
//
// The controller must never open the hotspot or transfer after dispose/cancel,
// must keep the journal on transfer/network failure, must not double-run a
// concurrent manual continue, and must validate every plan item's own
// manifest instead of trusting raw filenames.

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
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _root;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _GateWifi wifi;
  late _ResumeBle ble;
  late List<String> events;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_resume_adv_');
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

  RecorderController controller({
    bool load = false,
    bool registerTeardown = true,
  }) {
    final c = RecorderController(
      loadPersistedState: load,
      ble: ble,
      wifi: wifi,
      audioProfileSink: (_) async {},
      persistedDeviceLoader: load
          ? () async => (bound: false, device: null, info: null)
          : null,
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
    if (registerTeardown) addTearDown(c.dispose);
    return c;
  }

  WifiExportPlan planFor(List<({int id, int bytes})> items) => WifiExportPlan(
    targetDir: _root.exportsDir.path,
    items: [
      for (final item in items)
        WifiExportPlanItem(fileId: item.id, payloadBytes: item.bytes),
    ],
  );

  Future<String> writeFile(int id, int bytes, {int? fill}) async {
    final dir = _root.exportsDir;
    await dir.create(recursive: true);
    final file = File('${dir.path}/$id.opus');
    await file.writeAsBytes(List<int>.filled(bytes, fill ?? 7), flush: true);
    return file.path;
  }

  test('refresh completing after dispose publishes nothing and later '
      'refreshes stay no-ops', () async {
    final c = controller(registerTeardown: false);
    var disposed = false;
    addTearDown(() {
      if (!disposed) c.dispose();
    });
    final id = 1783921001;
    wifi.nextPlan = planFor([(id: id, bytes: 160)]);
    wifi.pendingBatchGate = Completer<void>();

    final pending = c.refreshPendingWifiExportForTesting();
    await _until(() => wifi.pendingBatchCalls == 1, reason: 'probe in flight');
    c.dispose();
    disposed = true;
    wifi.pendingBatchGate!.complete();
    await pending;

    expect(c.hasPendingWifiExport, isFalse);
    expect(wifi.pendingBatchCalls, 1);

    final before = wifi.pendingBatchCalls;
    await c.refreshPendingWifiExportForTesting();
    await c.refreshPendingWifiExportForTesting();
    expect(wifi.pendingBatchCalls, before);
  });

  test('disposing while pendingBatch is in flight never opens the hotspot or '
      'transfers', () async {
    final c = controller(registerTeardown: false);
    var disposed = false;
    addTearDown(() {
      if (!disposed) c.dispose();
    });
    final id = 1783921011;
    await writeFile(id, 160);
    wifi.nextPlan = planFor([(id: id, bytes: 160)]);
    wifi.rawPaths = [p.join(_root.exportsDir.path, '$id.opus')];
    wifi.pendingBatchGate = Completer<void>();

    final pending = c.continuePendingWifiExport();
    await _until(() => wifi.pendingBatchCalls == 1, reason: 'pendingBatch');
    c.dispose();
    disposed = true;
    wifi.pendingBatchGate!.complete();
    await pending;
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(wifi.openCalls, 0);
    expect(wifi.continuePendingBatchCalls, 0);
    expect(ble.startScanCalls, 0);
    expect(wifi.nextPlan, isNotNull,
        reason: 'dispose must not discard the journal plan');
  });

  test('disposing while waiting for the SoftAP network skips the transfer',
      () async {
    final c = controller(registerTeardown: false);
    var disposed = false;
    addTearDown(() {
      if (!disposed) c.dispose();
    });
    final id = 1783921021;
    await writeFile(id, 160);
    wifi.nextPlan = planFor([(id: id, bytes: 160)]);
    wifi.rawPaths = [p.join(_root.exportsDir.path, '$id.opus')];
    wifi.waitResult = true;
    wifi.waitGate = Completer<bool>();

    final pending = c.continuePendingWifiExport();
    await _until(() => wifi.waitCalls == 1, reason: 'network wait in flight');
    c.dispose();
    disposed = true;
    wifi.waitGate!.complete(true);
    await pending;
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(wifi.continuePendingBatchCalls, 0);
    expect(wifi.continuePendingBatchToCalls, 0);
    expect(wifi.nextPlan, isNotNull);
  });

  test('cancelling while waiting for the SoftAP network skips the transfer '
      'and keeps the journal plan', () async {
    final c = controller();
    final id = 1783921031;
    final path = await writeFile(id, 160);
    wifi.nextPlan = planFor([(id: id, bytes: 160)]);
    wifi.rawPaths = [path];
    wifi.waitResult = true;
    wifi.waitGate = Completer<bool>();

    final pending = c.continuePendingWifiExport();
    await _until(() => wifi.waitCalls == 1, reason: 'network wait in flight');
    await c.cancelWifiExport();
    wifi.waitGate!.complete(true);
    await pending;
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(wifi.continuePendingBatchCalls, 0);
    expect(wifi.discardCalls, 0);
    expect(wifi.cancelCalls, 1);
    expect(wifi.nextPlan, isNotNull,
        reason: 'cancel keeps the persisted resume plan');
    await c.refreshPendingWifiExportForTesting();
    expect(c.hasPendingWifiExport, isTrue);
    expect(File(path).existsSync(), isTrue);
  });

  test('a concurrent second manual continue returns empty while the first '
      'transfer runs', () async {
    final c = controller();
    final id = 1783921041;
    final path = await writeFile(id, 160);
    wifi.nextPlan = planFor([(id: id, bytes: 160)]);
    wifi.rawPaths = [path];
    wifi.waitResult = false;

    await c.continuePendingWifiExport();
    expect(c.exportProgress.phase, ExportPhase.awaitJoin);
    expect(c.hasPendingWifiExport, isTrue);
    expect(wifi.continuePendingBatchCalls, 0);

    wifi.waitResult = true;
    wifi.continuePendingBatchGate = Completer<void>();
    final scansBeforeManual = ble.startScanCalls;
    final pendingBeforeManual = wifi.pendingBatchCalls;
    final first = c.continueWifiExport();
    final second = c.continueWifiExport();
    await _until(
      () => wifi.continuePendingBatchCalls == 1,
      reason: 'first manual transfer in flight',
    );
    wifi.continuePendingBatchGate!.complete();
    final results = await Future.wait([first, second]);

    expect(results[0], [path]);
    expect(results[1], isEmpty,
        reason: 'the later caller must not start a second transfer');
    expect(ble.startScanCalls, scansBeforeManual + 1,
        reason: 'only the transfer owner reconnects BLE; the late caller must '
            'not start a scan');
    expect(wifi.pendingBatchCalls, pendingBeforeManual + 1,
        reason: 'only the transfer owner refreshes the pending state');
    expect(wifi.continuePendingBatchCalls, 1);
    expect(wifi.continuePendingBatchToCalls, 0);
    expect(c.wifiExportSavedPaths, [path]);
    expect(c.wifiExportVerified, isTrue);
    expect(c.exportProgress.phase, ExportPhase.done);
    await c.refreshPendingWifiExportForTesting();
    expect(c.hasPendingWifiExport, isFalse);
    expect(wifi.nextPlan, isNull);
  });

  test('a transfer failure sets error state, keeps the journal plan and '
      'reconnects BLE', () async {
    final c = controller();
    final id = 1783921051;
    final path = await writeFile(id, 160);
    wifi.nextPlan = planFor([(id: id, bytes: 160)]);
    wifi.rawPaths = [path];
    wifi.waitResult = true;
    wifi.continueError = StateError('ws failed');

    await c.continuePendingWifiExport();

    expect(c.exportProgress.phase, ExportPhase.error);
    expect(c.phase, isNot(AppPhase.busy));
    expect(c.statusMessage, '导出失败');
    expect(c.wifiExportVerified, isFalse);
    expect(c.wifiExportSavedPaths, isEmpty);
    expect(wifi.nextPlan, isNotNull,
        reason: 'a failed transfer must keep the journal for retry');
    expect(c.hasPendingWifiExport, isTrue,
        reason: 'the finally refresh probes the still-pending journal');
    expect(ble.disconnectCalls, 1);
    expect(ble.startScanCalls, 1,
        reason: 'BLE reconnect is attempted after the Wi-Fi failure');
    expect(File(path).existsSync(), isTrue);
  });

  test('a SoftAP network wait failure follows the same error and reconnect '
      'path without transferring', () async {
    final c = controller();
    final id = 1783921061;
    await writeFile(id, 160);
    wifi.nextPlan = planFor([(id: id, bytes: 160)]);
    wifi.rawPaths = [p.join(_root.exportsDir.path, '$id.opus')];
    wifi.waitError = StateError('probe failed');

    await c.continuePendingWifiExport();

    expect(c.exportProgress.phase, ExportPhase.error);
    expect(c.phase, isNot(AppPhase.busy));
    expect(c.statusMessage, '导出失败');
    expect(wifi.continuePendingBatchCalls, 0);
    expect(wifi.nextPlan, isNotNull);
    expect(c.hasPendingWifiExport, isTrue);
    expect(ble.startScanCalls, 1);
  });

  test('manifest validation uses each plan item and rejects a truncated '
      'file while saving the exact one', () async {
    final c = controller();
    final goodId = 1783921071;
    final truncatedId = 1783921072;
    final good = await writeFile(goodId, 160);
    final truncated = await writeFile(truncatedId, 160);
    wifi.nextPlan = planFor([
      (id: goodId, bytes: 160),
      (id: truncatedId, bytes: 320),
    ]);
    wifi.rawPaths = [good, truncated];
    wifi.waitResult = true;
    wifi.emitAwaitJoin = true;

    await c.continuePendingWifiExport();

    expect(c.wifiExportVerified, isTrue);
    expect(c.wifiExportSavedPaths, [good]);
    expect(c.wifiExportRejectedPaths, [p.basename(truncated)]);
    expect(c.errorMessage, '未通过完整性校验，请重新导出。');
    expect(c.exportProgress.phase, ExportPhase.done);
    expect(c.exportedPaths, contains(good));
    expect(c.exportedPaths, isNot(contains(truncated)));
    expect(c.hasPendingWifiExport, isFalse);
    expect(wifi.nextPlan, isNull);
  });

  test('corrupt settings force auto-join off even when the service flag was '
      'stale true', () async {
    await _root.settingsFile.parent.create(recursive: true);
    await _root.settingsFile.writeAsString('{"autoJoinSoftAp":true,', flush: true);
    final c = controller();
    final id = 1783921081;
    final path = await writeFile(id, 160);
    wifi.nextPlan = planFor([(id: id, bytes: 160)]);
    wifi.rawPaths = [path];
    wifi.waitResult = true;
    wifi.autoJoinHotspot = true;

    await c.continuePendingWifiExport();

    expect(wifi.openCalls, 1);
    expect(wifi.openAutoJoinHotspot, isFalse,
        reason: 'a damaged settings file falls back to fail-closed defaults');
    expect(c.wifiExportSavedPaths, [path]);
  });

  test('awaitSoftApNetwork returns false without an endpoint and after '
      'dispose', () async {
    final c = controller(registerTeardown: false);
    var disposed = false;
    addTearDown(() {
      if (!disposed) c.dispose();
    });
    wifi.waitResult = true;
    expect(await c.awaitSoftApNetwork(), isFalse);
    expect(wifi.waitCalls, 0);

    c.dispose();
    disposed = true;
    expect(await c.awaitSoftApNetwork(), isFalse);
    expect(wifi.waitCalls, 0);
  });
}

// ── fixtures ────────────────────────────────────────────────────────────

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
  int disconnectCalls = 0;
  int startScanCalls = 0;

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
    disconnectCalls++;
    events.add('disconnect');
    connectedFlag = false;
    if (!_connection.isClosed) _connection.add(false);
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }

  @override
  Future<void> startScan({Duration timeout = const Duration(seconds: 30)}) async {
    startScanCalls++;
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
  Object? pendingBatchError;
  Object? continueError;
  Object? waitError;
  Object? discardError;
  List<String> rawPaths = const [];
  bool emitAwaitJoin = true;
  bool waitResult = true;
  bool openAutoJoinHotspot = false;
  void Function()? onWait;
  Completer<void>? pendingBatchGate;
  Completer<void>? continuePendingBatchGate;
  Completer<bool>? waitGate;
  int pendingBatchCalls = 0;
  int openCalls = 0;
  int waitCalls = 0;
  int continuePendingBatchCalls = 0;
  int continuePendingBatchToCalls = 0;
  int discardCalls = 0;
  int cancelCalls = 0;
  final List<WifiEndpoint> waitEndpoints = [];

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  Future<void> close() => _progress.close();

  @override
  Future<WifiExportPlan?> pendingBatch() async {
    pendingBatchCalls++;
    events.add('pendingBatch');
    final gate = pendingBatchGate;
    if (gate != null) await gate.future;
    final failure = pendingBatchError;
    if (failure != null) throw failure;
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
    openAutoJoinHotspot = autoJoinHotspot;
    if (emitAwaitJoin) {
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
    }
    if (onConfigured != null) await onConfigured();
    return endpoint;
  }

  @override
  Future<List<String>> transferFiles({
    required WifiEndpoint endpoint,
    required List<OfflineFileEntry> files,
    bool useSsl = true,
  }) async {
    return rawPaths;
  }

  @override
  Future<List<String>> continuePendingBatch() async {
    continuePendingBatchCalls++;
    events.add('continuePendingBatch');
    final gate = continuePendingBatchGate;
    if (gate != null) await gate.future;
    final failure = continueError;
    if (failure != null) throw failure;
    final paths = rawPaths;
    nextPlan = null;
    return paths;
  }

  @override
  Future<List<String>> continuePendingBatchTo(
    WifiEndpoint endpoint, {
    bool useSsl = true,
  }) async {
    continuePendingBatchToCalls++;
    return rawPaths;
  }

  @override
  Future<void> discardPendingBatch() async {
    discardCalls++;
    final failure = discardError;
    if (failure != null) throw failure;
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
    onWait?.call();
    final gate = waitGate;
    if (gate != null) return gate.future;
    final failure = waitError;
    if (failure != null) throw failure;
    return waitResult;
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
    events.add('cancel');
    _progress.add(ExportProgress(phase: ExportPhase.idle, message: '已取消导出'));
  }
}
