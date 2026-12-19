// Regression test for the pending Wi-Fi export resume entry's missing
// in-flight interlock.
//
// `continuePendingWifiExport()` yields to the event loop before it sets any
// visible export phase (reading the journal, loading settings and possibly
// establishing the encryption session). Two overlapping manual continues in
// that window must not both reach `openSoftAp` and run two sessions; and
// `discardPendingWifiExport()` racing an in-flight continue must not leave
// the caller opening the hotspot against a plan that was just discarded and
// ending in a failed export.
//
// The fake service snapshots its journal plan before the gated await, the
// same way the real `pendingBatch()` reads the journal at call time, and
// `continuePendingBatch()` re-reads the journal (returning no files once it
// was discarded).

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

late Directory _root;
late File _settingsFile;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await Directory.systemTemp.createTemp('anker_wifi_continue_');
    AppPaths.debugRootOverride = _root;
    _settingsFile = File(
      p.join(_root.path, AppPaths.appDirName, 'app_settings.json'),
    );
    AppSettingsStore.debugFileOverride = _settingsFile;
  });

  tearDownAll(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    AppSettingsStore.debugFileOverride = null;
    if (p.equals(AppPaths.debugRootOverride?.path ?? '', _root.path)) {
      AppPaths.debugRootOverride = null;
    }
    try {
      if (await _root.exists()) await _root.delete(recursive: true);
    } catch (_) {}
  });

  late _ControlledWifi wifi;
  late _ResumeBle ble;
  late List<String> events;

  setUp(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    for (final path in [
      _settingsFile.path,
      '${_settingsFile.path}.tmp',
      '${_settingsFile.path}.legacy.bak',
      '${_settingsFile.path}.corrupt.bak',
    ]) {
      try {
        final file = File(path);
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
    events = <String>[];
    wifi = _ControlledWifi(events);
    ble = _ResumeBle(events);
  });

  tearDown(() async {
    await wifi.close();
    await ble.dispose();
    final exports = Directory(
      p.join(_root.path, AppPaths.appDirName, 'exports'),
    );
    if (await exports.exists()) await exports.delete(recursive: true);
  });

  RecorderController controller() {
    final c = RecorderController(
      loadPersistedState: false,
      ble: ble,
      wifi: wifi,
      audioProfileSink: (_) async {},
      persistedDeviceLoader: () async =>
          (bound: false, device: null, info: null),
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

  WifiExportPlan planFor(int fileId, int bytes) => WifiExportPlan(
    targetDir: p.join(_root.path, AppPaths.appDirName, 'exports'),
    items: [WifiExportPlanItem(fileId: fileId, payloadBytes: bytes)],
  );

  Future<String> writeTarget(int fileId, int bytes) async {
    final dir = Directory(
      p.join(_root.path, AppPaths.appDirName, 'exports'),
    );
    await dir.create(recursive: true);
    final file = File(p.join(dir.path, '$fileId.opus'));
    await file.writeAsBytes(List<int>.filled(bytes, 7), flush: true);
    return file.path;
  }

  test('overlapping continuePendingWifiExport calls must not open two SoftAP '
      'sessions or fail the export', () async {
    final c = controller();
    final id = 1784921001;
    final path = await writeTarget(id, 160);
    wifi.nextPlan = planFor(id, 160);
    wifi.rawPaths = [path];
    wifi.waitResult = true;
    final gate = Completer<void>();
    wifi.pendingBatchGateOn = 1;
    wifi.pendingBatchGate = gate;

    final first = c.continuePendingWifiExport();
    await _until(
      () => wifi.pendingBatchCalls == 1,
      reason: 'first continue parked in pendingBatch',
    );

    // A second manual continue arrives while the first is still in flight and
    // has not yet set any export phase. It must return without adding a second
    // session.
    final second = c.continuePendingWifiExport();
    await second;

    gate.complete();
    await first;
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(
      wifi.openCalls,
      1,
      reason: 'a second concurrent continue must not open the SoftAP again',
    );
    expect(wifi.waitCalls, 1);
    expect(wifi.continuePendingBatchCalls, 1);
    expect(wifi.nextPlan, isNull);
    expect(c.errorMessage, isNull);
    expect(c.exportProgress.phase, ExportPhase.done);
    expect(c.exportProgress.error, isNull);
    expect(c.wifiExportSavedPaths, [path]);
  });

  test('discardPendingWifiExport racing an in-flight continue must not leave '
      'the hotspot opening against a discarded plan', () async {
    final c = controller();
    final id = 1784921101;
    final path = await writeTarget(id, 160);
    wifi.nextPlan = planFor(id, 160);
    wifi.rawPaths = [path];
    wifi.waitResult = true;
    await c.refreshPendingWifiExportForTesting();
    expect(c.hasPendingWifiExport, isTrue);
    final gate = Completer<void>();
    wifi.pendingBatchGateOn = 2;
    wifi.pendingBatchGate = gate;

    final pending = c.continuePendingWifiExport();
    await _until(
      () => wifi.pendingBatchCalls == 2,
      reason: 'continue parked in pendingBatch',
    );

    // Discard arrives while a continue is in flight (no export phase set yet).
    Object? discardError;
    try {
      await c.discardPendingWifiExport();
    } catch (e) {
      discardError = e;
    }
    final discarded = wifi.nextPlan == null;

    gate.complete();
    await pending;
    await Future<void>.delayed(const Duration(milliseconds: 30));

    if (discarded) {
      expect(
        wifi.openCalls,
        0,
        reason: 'after the journal was discarded the in-flight continue must '
            'not open the hotspot',
      );
      expect(wifi.waitCalls, 0);
      expect(wifi.continuePendingBatchCalls, 0);
      expect(c.exportProgress.phase, isNot(ExportPhase.error));
      expect(c.errorMessage, isNull);
    } else {
      // Refusing the discard keeps the plan intact, so the in-flight continue
      // must still finish successfully.
      expect(discardError, isNull);
      expect(wifi.discardCalls, 0);
      expect(wifi.openCalls, 1);
      expect(wifi.continuePendingBatchCalls, 1);
      expect(c.errorMessage, isNull);
      expect(c.exportProgress.phase, ExportPhase.done);
      expect(c.wifiExportSavedPaths, [path]);
    }
  });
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
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {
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

class _ControlledWifi extends WifiExportService {
  _ControlledWifi(this.events)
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
  int? pendingBatchGateOn;
  Completer<void>? pendingBatchGate;
  int pendingBatchCalls = 0;
  int openCalls = 0;
  int waitCalls = 0;
  int continuePendingBatchCalls = 0;
  int discardCalls = 0;

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  Future<void> close() => _progress.close();

  @override
  Future<WifiExportPlan?> pendingBatch() async {
    pendingBatchCalls++;
    events.add('pendingBatch');
    // The real pendingBatch reads the journal when called, before any await.
    final snapshot = nextPlan;
    if (pendingBatchGateOn == pendingBatchCalls) {
      final gate = pendingBatchGate;
      if (gate != null) await gate.future;
    }
    return snapshot;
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
        phase: ExportPhase.openingSoftAp,
        message: '正在开启设备 SoftAP…',
        ssid: endpoint.ssid,
        password: endpoint.password,
      ),
    );
    await Future<void>.delayed(Duration.zero);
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

  @override
  Future<List<String>> continuePendingBatch() async {
    continuePendingBatchCalls++;
    events.add('continuePendingBatch');
    // The real method re-reads the journal; after a discard there is no plan.
    if (nextPlan == null) return const <String>[];
    final paths = rawPaths;
    nextPlan = null;
    return paths;
  }

  @override
  Future<void> discardPendingBatch() async {
    discardCalls++;
    events.add('discardPendingBatch');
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
    return waitResult;
  }
}
