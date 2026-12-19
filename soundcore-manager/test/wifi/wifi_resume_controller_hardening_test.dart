// Boundary branches of the pending Wi-Fi export resume entry.
//
// The main controller suite covers the busy/preparing refusal gates and the
// discard races. These cases pin the remaining branches:
//   * a continue with no persisted plan only refreshes the pending flag and
//     leaves phase, status and listeners untouched;
//   * a failed encryption handshake still opens the SoftAP, shows the retry
//     copy, runs the resume transfer and releases the busy phase afterwards;
//   * `continueWifiExport()` with no endpoint reports the documented error on
//     both `errorMessage` and `exportProgress`, and notifies;
//   * `continueWifiExport()` with an endpoint but no selected targets reports
//     the empty-selection error and keeps the endpoint.
//
// All BLE, Wi-Fi and file state is a local fake over a private temp root; no
// real network, device or production port is touched.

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
import '../support/notification_isolation.dart';

late AppTestRoot _root;
late _PendingWifi _wifi;
late _PendingBle _ble;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installNotificationIsolation);
  tearDown(clearNotificationIsolation);

  setUpAll(() async {
    _root = await installAppTestRoot('wifi_resume_hardening_');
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
        final file = File(path);
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
    if (await _root.exportsDir.exists()) {
      await _root.exportsDir.delete(recursive: true);
    }
    _wifi = _PendingWifi();
    _ble = _PendingBle();
  });

  tearDown(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    await _wifi.close();
    await _ble.dispose();
    if (await _root.exportsDir.exists()) {
      await _root.exportsDir.delete(recursive: true);
    }
  });

  _PendingController makeController({bool encryptReady = true}) {
    final c = _PendingController(ble: _ble, wifi: _wifi);
    c
      ..connected = true
      ..encryptReady = encryptReady
      ..bound = true
      ..autoRealtime = false
      ..phase = AppPhase.ready;
    addTearDown(c.dispose);
    return c;
  }

  WifiExportPlan planFor(int fileId, [int payloadBytes = 160]) =>
      WifiExportPlan(
        targetDir: _root.exportsDir.path,
        items: [
          WifiExportPlanItem(fileId: fileId, payloadBytes: payloadBytes),
        ],
      );

  test('a continue with no persisted plan only refreshes and changes '
      'nothing', () async {
    final c = makeController()
      ..statusMessage = '保持现状';
    var notifies = 0;
    c.addListener(() => notifies++);
    expect(_wifi.nextPlan, isNull);

    await c.continuePendingWifiExport();

    expect(
      _wifi.pendingBatchCalls,
      2,
      reason: 'one journal read at the entry and one refresh in the no-plan '
          'branch',
    );
    expect(_wifi.openCalls, 0, reason: 'no SoftAP is opened without a plan');
    expect(c.hasPendingWifiExport, isFalse);
    expect(c.phase, AppPhase.ready);
    expect(c.statusMessage, '保持现状');
    expect(notifies, 0, reason: 'a no-op refresh must not notify the UI');
  });

  test('a failed handshake still opens the SoftAP, runs the resume and '
      'releases busy', () async {
    const id = 1784929001;
    final c = makeController(encryptReady: false);
    _wifi
      ..nextPlan = planFor(id)
      ..waitResult = true
      ..rawPaths = const <String>[];
    _ble.encryptNotifyError = StateError('synthetic key exchange failure');
    await c.refreshPendingWifiExportForTesting();
    expect(c.hasPendingWifiExport, isTrue);

    final mutedStatuses = <String?>[];
    c.addListener(() => mutedStatuses.add(c.statusMessage));

    await c.continuePendingWifiExport();

    expect(
      mutedStatuses,
      contains('录音暂时无法解密，请重新连接设备后重试'),
      reason: 'the failed decrypt session is surfaced during the resume',
    );
    expect(
      _wifi.openCalls,
      1,
      reason: 'the resume still opens the SoftAP after the handshake failure',
    );
    expect(_wifi.waitCalls, 1);
    expect(_wifi.continuePendingBatchCalls, 1);
    expect(
      _wifi.nextPlan,
      isNull,
      reason: 'a completed resume consumes the persisted plan',
    );
    expect(c.hasPendingWifiExport, isFalse);
    expect(
      c.phase,
      isNot(AppPhase.busy),
      reason: 'the resume cleanup must not leave the busy phase behind',
    );
  });

  test('continueWifiExport without an endpoint reports the not-ready error on '
      'both surfaces', () async {
    final c = makeController();
    expect(c.exportProgress.endpoint, isNull);
    var notifies = 0;
    c.addListener(() => notifies++);

    final paths = await c.continueWifiExport();

    const msg = '设备 Wi‑Fi 未就绪，请重新开始导出';
    expect(paths, isEmpty);
    expect(c.errorMessage, msg);
    expect(c.exportProgress.error, msg);
    expect(c.exportProgress.phase, ExportPhase.error);
    expect(c.exportProgress.endpoint, isNull);
    expect(notifies, greaterThanOrEqualTo(1));
    expect(_wifi.transferFilesCalls, 0);
  });

  test('continueWifiExport with an endpoint but no targets reports the empty '
      'selection error', () async {
    final c = makeController();
    c.exportProgress = ExportProgress(
      phase: ExportPhase.awaitJoin,
      endpoint: _wifi.endpoint,
      ssid: _wifi.endpoint.ssid,
      password: _wifi.endpoint.password,
    );
    var notifies = 0;
    c.addListener(() => notifies++);

    final paths = await c.continueWifiExport();

    const msg = '未选择文件';
    expect(paths, isEmpty);
    expect(c.errorMessage, msg);
    expect(c.exportProgress.error, msg);
    expect(c.exportProgress.phase, ExportPhase.error);
    expect(
      c.exportProgress.endpoint,
      _wifi.endpoint,
      reason: 'the error keeps the endpoint so a retry can still use it',
    );
    expect(notifies, greaterThanOrEqualTo(1));
    expect(_wifi.transferFilesCalls, 0);
  });
}

class _PendingController extends RecorderController {
  _PendingController({
    required BleService ble,
    required WifiExportService wifi,
  }) : super(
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

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> startScan() async {}

  @override
  Future<void> stopScan() async {}
}

class _PendingBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  bool connectedFlag = true;
  Object? encryptNotifyError;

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
    if (frame.length > 6 && frame[5] == 0x2E && frame[6] == 0x01) {
      final failure = encryptNotifyError;
      if (failure != null) throw failure;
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

class _PendingWifi extends WifiExportService {
  _PendingWifi()
    : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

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
  bool emitProgress = true;
  bool callOnConfigured = true;
  Object? continuePendingBatchError;
  final Map<int, Completer<void>> pendingBatchGates = {};
  int pendingBatchCalls = 0;
  int openCalls = 0;
  int waitCalls = 0;
  int transferFilesCalls = 0;
  int continuePendingBatchCalls = 0;
  int discardCalls = 0;
  int cancelCalls = 0;

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  Future<void> close() => _progress.close();

  @override
  Future<WifiExportPlan?> pendingBatch() async {
    pendingBatchCalls++;
    final gate = pendingBatchGates.remove(pendingBatchCalls);
    if (gate != null) await gate.future;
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
    if (emitProgress) {
      _progress.add(
        ExportProgress(
          phase: ExportPhase.openingSoftAp,
          message: '正在开启设备 SoftAP…',
          ssid: ssid ?? endpoint.ssid,
          password: password ?? endpoint.password,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      _progress.add(
        ExportProgress(
          phase: ExportPhase.awaitJoin,
          message: '设备热点启动中…',
          ssid: ssid ?? endpoint.ssid,
          password: password ?? endpoint.password,
          endpoint: endpoint,
        ),
      );
      await Future<void>.delayed(Duration.zero);
    }
    if (callOnConfigured && onConfigured != null) await onConfigured();
    return endpoint;
  }

  @override
  Future<List<String>> transferFiles({
    required WifiEndpoint endpoint,
    required List<OfflineFileEntry> files,
    bool useSsl = true,
  }) async {
    transferFilesCalls++;
    return rawPaths;
  }

  @override
  Future<List<String>> continuePendingBatch() async {
    continuePendingBatchCalls++;
    final failure = continuePendingBatchError;
    if (failure != null) throw failure;
    if (nextPlan == null) return const <String>[];
    final paths = rawPaths;
    nextPlan = null;
    return paths;
  }

  @override
  Future<void> discardPendingBatch() async {
    discardCalls++;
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
    return waitResult;
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
    _progress.add(
      ExportProgress(phase: ExportPhase.idle, message: '已取消导出'),
    );
  }
}
