import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_auto_join.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';

late AppTestRoot _root;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeWifi wifi;
  late _ResumeBle ble;
  late List<String> events;

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_resume_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    try {
      if (await _root.settingsFile.exists()) await _root.settingsFile.delete();
    } catch (_) {}
    events = <String>[];
    wifi = _FakeWifi(events);
    ble = _ResumeBle(events);
  });

  tearDown(() async {
    await wifi.close();
    await ble.dispose();
    final dir = _root.exportsDir;
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  RecorderController controller({bool load = false}) {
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
    addTearDown(c.dispose);
    return c;
  }

  WifiExportPlan planFor(int fileId) => WifiExportPlan(
    targetDir: _root.exportsDir.path,
    items: [WifiExportPlanItem(fileId: fileId, payloadBytes: 160)],
  );

  Future<String> writeTarget(int fileId) async {
    final dir = _root.exportsDir;
    await dir.create(recursive: true);
    final file = File('${dir.path}/$fileId.opus');
    await file.writeAsBytes(List<int>.filled(160, 7), flush: true);
    return file.path;
  }

  test('refresh reports pending state only on changes and ignores failures',
      () async {
    final c = controller();
    var notifies = 0;
    c.addListener(() => notifies++);
    expect(c.hasPendingWifiExport, isFalse);

    final id = 1783919001;
    wifi.nextPlan = planFor(id);
    await c.refreshPendingWifiExportForTesting();
    expect(c.hasPendingWifiExport, isTrue);
    expect(wifi.pendingBatchCalls, 1);
    expect(notifies, 1);

    await c.refreshPendingWifiExportForTesting();
    expect(wifi.pendingBatchCalls, 2);
    expect(notifies, 1, reason: 'unchanged pending state does not notify');

    wifi.pendingBatchError = StateError('read failed');
    await c.refreshPendingWifiExportForTesting();
    expect(c.hasPendingWifiExport, isFalse);
    expect(wifi.discardCalls, 0);
    expect(wifi.nextPlan, isNotNull, reason: 'a failed probe keeps the plan');

    wifi.pendingBatchError = null;
    await c.refreshPendingWifiExportForTesting();
    expect(c.hasPendingWifiExport, isTrue);
  });

  test('refresh after dispose is a no-op', () async {
    final c = RecorderController(
      loadPersistedState: false,
      ble: ble,
      wifi: wifi,
      audioProfileSink: (_) async {},
    );
    c.dispose();
    final before = wifi.pendingBatchCalls;
    await c.refreshPendingWifiExportForTesting();
    await c.refreshPendingWifiExportForTesting();
    expect(wifi.pendingBatchCalls, before);
  });

  test('continue entry opens the hotspot, waits for the network, applies the '
      'plan targets and reconnects BLE', () async {
    final c = controller();
    final id = 1783919101;
    final path = await writeTarget(id);
    wifi.nextPlan = planFor(id);
    wifi.rawPaths = [path];
    wifi.emitAwaitJoin = true;
    wifi.waitResult = true;
    wifi.autoJoinHotspot = false; // entry must refresh from settings (auto)
    String? waitingStatus;
    wifi.onWait = () {
      waitingStatus = c.statusMessage;
    };
    final before = events.length;
    await c.continuePendingWifiExport();

    expect(waitingStatus, '请连接 Wi-Fi「WiFi-test」，等待网络就绪…');
    expect(wifi.openCalls, 1);
    expect(wifi.openAutoJoinHotspot, isTrue);
    expect(wifi.waitEndpoints, [wifi.endpoint]);
    expect(wifi.continuePendingBatchCalls, 1);
    expect(wifi.continuePendingBatchToCalls, 0);
    expect(ble.disconnectCalls, 1);
    expect(ble.startScanCalls, 1);
    final tail = events.sublist(before);
    int indexOf(String name) => tail.indexOf(name);
    expect(indexOf('pendingBatch'), 0);
    expect(indexOf('openSoftAp'), greaterThan(indexOf('pendingBatch')));
    expect(indexOf('disconnect'), greaterThan(indexOf('openSoftAp')));
    expect(indexOf('waitForSoftApNetwork'),
        greaterThan(indexOf('disconnect')));
    expect(indexOf('continuePendingBatch'),
        greaterThan(indexOf('waitForSoftApNetwork')));
    expect(indexOf('startScan'),
        greaterThan(indexOf('continuePendingBatch')));
    expect(indexOf('pendingBatch'), 0);
    expect(tail.lastIndexOf('pendingBatch'),
        greaterThan(indexOf('startScan')));

    expect(c.wifiExportVerified, isTrue);
    expect(c.wifiExportSavedPaths, [path]);
    expect(c.wifiExportRejectedPaths, isEmpty);
    expect(c.exportProgress.phase, ExportPhase.done);
    expect(c.exportProgress.savedPaths, [path]);
    expect(c.exportedPaths, contains(path));
    expect(c.hasPendingWifiExport, isFalse);
    expect(c.phase, isNot(AppPhase.busy), reason: 'the export run released busy');
  });

  test('openSoftAp returning without progress still waits with the returned '
      'endpoint', () async {
    final c = controller();
    final id = 1783919201;
    final path = await writeTarget(id);
    wifi.nextPlan = planFor(id);
    wifi.rawPaths = [path];
    wifi.emitAwaitJoin = false;
    wifi.waitResult = true;
    WifiEndpoint? progressEndpoint;
    wifi.onWait = () {
      progressEndpoint = c.exportProgress.endpoint;
    };

    await c.continuePendingWifiExport();

    expect(progressEndpoint, isNull,
        reason: 'the fake never published an awaitJoin progress');
    expect(wifi.waitEndpoints, [wifi.endpoint]);
    expect(c.wifiExportSavedPaths, [path]);
    expect(c.wifiExportVerified, isTrue);
  });

  test('an unreachable network keeps awaitJoin and manual continue resumes the '
      'stored plan', () async {
    final c = controller();
    final id = 1783919301;
    final path = await writeTarget(id);
    wifi.nextPlan = planFor(id);
    wifi.rawPaths = [path];
    wifi.emitAwaitJoin = true;
    wifi.waitResult = false;

    await c.continuePendingWifiExport();
    expect(wifi.continuePendingBatchCalls, 0);
    expect(c.exportProgress.phase, ExportPhase.awaitJoin);
    expect(c.exportProgress.endpoint, wifi.endpoint);
    expect(c.exportProgress.ssid, wifi.endpoint.ssid);
    expect(c.exportProgress.password, wifi.endpoint.password);
    expect(c.statusMessage, '未能自动连接设备热点，请手动加入后点「继续导出」');
    expect(c.hasPendingWifiExport, isTrue);

    wifi.waitResult = true;
    final paths = await c.continueWifiExport();
    expect(paths, [path]);
    expect(wifi.continuePendingBatchCalls, 1);
    expect(wifi.continuePendingBatchToCalls, 0);
    expect(c.wifiExportSavedPaths, [path]);
    expect(c.exportProgress.phase, ExportPhase.done);
    await c.refreshPendingWifiExportForTesting();
    expect(c.hasPendingWifiExport, isFalse);
  });

  test('refusal gates return before touching the service or phase', () async {
    final c = controller();
    final id = 1783919401;
    wifi.nextPlan = planFor(id);
    c.phase = AppPhase.ready;
    ble.connectedFlag = false;
    c.connected = false;
    await c.continuePendingWifiExport();
    expect(wifi.openCalls, 0);
    expect(wifi.pendingBatchCalls, 0);
    expect(c.phase, AppPhase.ready);

    ble.connectedFlag = true;
    c.connected = true;
    c.exportProgress = ExportProgress(
      phase: ExportPhase.awaitJoin,
      endpoint: wifi.endpoint,
    );
    c.phase = AppPhase.ready;
    await c.continuePendingWifiExport();
    expect(wifi.openCalls, 0);
    expect(wifi.pendingBatchCalls, 0);
    expect(c.phase, AppPhase.ready);
  });

  test('discard failures surface, success clears the plan and keeps local '
      'files', () async {
    final c = controller();
    final id = 1783919501;
    final path = await writeTarget(id);
    wifi.nextPlan = planFor(id);
    await c.refreshPendingWifiExportForTesting();
    expect(c.hasPendingWifiExport, isTrue);

    wifi.discardError = StateError('discard failed');
    await expectLater(c.discardPendingWifiExport(), throwsStateError);
    expect(wifi.discardCalls, 1);
    expect(File(path).existsSync(), isTrue);

    wifi.discardError = null;
    await c.discardPendingWifiExport();
    expect(wifi.discardCalls, 2);
    expect(c.hasPendingWifiExport, isFalse);
    expect(File(path).existsSync(), isTrue,
        reason: 'discarding a plan never deletes local exports');

    c.exportProgress = ExportProgress(
      phase: ExportPhase.awaitJoin,
      endpoint: wifi.endpoint,
    );
    await c.discardPendingWifiExport();
    expect(wifi.discardCalls, 2,
        reason: 'discard is refused during a Wi-Fi export session');
  });

  test('cancel keeps the journal and clears the resume plan', () async {
    final c = controller();
    final id = 1783919601;
    wifi.nextPlan = planFor(id);
    await c.refreshPendingWifiExportForTesting();
    expect(c.hasPendingWifiExport, isTrue);

    await c.cancelWifiExport();
    expect(wifi.cancelCalls, 1);
    expect(wifi.discardCalls, 0);
    expect(wifi.nextPlan, isNotNull);
    await c.refreshPendingWifiExportForTesting();
    expect(c.hasPendingWifiExport, isTrue,
        reason: 'cancel keeps the persisted resume plan');
  });

  test('a fresh export cancel auto-refreshes the pending journal state',
      () async {
    final c = controller();
    final id = 1783919602;
    c.files = [OfflineFileEntry(fileId: id, sizeBytes: 20)];
    wifi.nextPlan = null;
    expect(c.hasPendingWifiExport, isFalse);
    expect(await c.beginWifiExport(), isNotNull);
    expect(c.hasPendingWifiExport, isFalse);

    // The fresh transfer seeded the journal before the user cancelled; there
    // is no resume plan yet and the cached flag was still false.
    wifi.nextPlan = planFor(id);
    final before = wifi.pendingBatchCalls;
    await c.cancelWifiExport();
    await _until(
      () => c.hasPendingWifiExport,
      reason: 'cancel refreshes the pending journal state',
    );
    expect(wifi.pendingBatchCalls, before + 1);
    expect(wifi.cancelCalls, 1);
    expect(wifi.nextPlan, isNotNull);
  });

  test('awaitSoftApNetwork forwards the current endpoint only', () async {
    final c = controller();
    wifi.waitResult = true;
    expect(await c.awaitSoftApNetwork(), isFalse);
    expect(wifi.waitCalls, 0);

    c.exportProgress = ExportProgress(endpoint: wifi.endpoint);
    expect(await c.awaitSoftApNetwork(), isTrue);
    expect(wifi.waitCalls, 1);
    expect(wifi.waitEndpoints, [wifi.endpoint]);

    wifi.waitResult = false;
    expect(await c.awaitSoftApNetwork(), isFalse);
    expect(wifi.waitCalls, 2);
  });

  test('settings load and export entry synchronize autoJoinHotspot', () async {
    await AppSettingsStore.save(const AppSettings(wifiJoinMode: WifiJoinMode.auto));
    final c = controller(load: true);
    await _until(() => c.settingsReady, reason: 'settings load');
    await _until(() => wifi.autoJoinHotspot, reason: 'auto-join sync on load');

    await AppSettingsStore.update(
      (current) => current.copyWith(wifiJoinMode: WifiJoinMode.manual),
      strict: true,
    );
    final id = 1783919701;
    c.files = [OfflineFileEntry(fileId: id, sizeBytes: 20)];
    wifi.emitAwaitJoin = false;
    final ep = await c.beginWifiExport();
    expect(ep, isNotNull);
    expect(wifi.openAutoJoinHotspot, isFalse,
        reason: 'beginWifiExport reads the current setting');
  });

  test('the platform auto-join adapter maps all join results and falls back '
      'to failed on errors without logging credentials', () async {
    final logs = <String>[];
    final originalDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    addTearDown(() => debugPrint = originalDebugPrint);

    const ssid = 'DeviceHotspot';
    const password = 'secret-password';
    const expected = <WifiJoinResult, WifiAutoJoinStatus>{
      WifiJoinResult.joined: WifiAutoJoinStatus.joined,
      WifiJoinResult.notCapable: WifiAutoJoinStatus.notCapable,
      WifiJoinResult.wifiOff: WifiAutoJoinStatus.wifiOff,
      WifiJoinResult.permissionDenied: WifiAutoJoinStatus.permissionDenied,
      WifiJoinResult.adminRequired: WifiAutoJoinStatus.adminRequired,
      WifiJoinResult.notFound: WifiAutoJoinStatus.notFound,
      WifiJoinResult.failed: WifiAutoJoinStatus.failed,
    };
    expect(expected.keys.toSet(), WifiJoinResult.values.toSet());
    for (final result in WifiJoinResult.values) {
      final joiner = platformWifiAutoJoinerForTesting(
        joinHidden: ({required String ssid, required String password}) async =>
            result,
      );
      final status = await joiner.joinHidden(ssid: ssid, password: password);
      expect(
        status,
        expected[result],
        reason: '${result.name} must map to the matching status',
      );
      expect(status, isNot(WifiAutoJoinStatus.timeout));
    }

    final throwingJoiner = platformWifiAutoJoinerForTesting(
      joinHidden: ({required String ssid, required String password}) async =>
          throw StateError('platform failure'),
    );
    expect(
      await throwingJoiner.joinHidden(ssid: ssid, password: password),
      WifiAutoJoinStatus.failed,
      reason: 'adapter exceptions must fall back to failed',
    );

    final restoreFailures = platformWifiAutoJoinerForTesting(
      restorePrevious: () async => WifiRestoreResult.failed,
    );
    await restoreFailures.restorePrevious();
    expect(logs, contains('[Wifi] restore result: failed'));

    final restoreThrows = platformWifiAutoJoinerForTesting(
      restorePrevious: () async => throw StateError('restore failure'),
    );
    await restoreThrows.restorePrevious();
    expect(logs, contains('[Wifi] restore adapter failed: StateError'));
    expect(logs, contains('[Wifi] join adapter failed: StateError'));
    for (final line in logs) {
      expect(line, isNot(contains(ssid)));
      expect(line, isNot(contains(password)));
    }

    final source = _controllerSource();
    final start = source.indexOf('class _PlatformWifiAutoJoiner');
    expect(start, greaterThanOrEqualTo(0));
    expect(source.substring(start), contains('WifiNetworkService.instance'));
  });
  test('startup hotspot recovery surfaces attention and retry clears it',
      () async {
    wifi.recoveryResult =
        const WifiRecoveryResult(WifiRecoveryOutcome.attention);
    final c = controller(load: true);
    await _until(
      () => wifi.recoverCalls == 1,
      reason: 'startup journal recovery',
    );
    await _until(
      () => c.wifiHotspotNeedsAttention,
      reason: 'attention from startup recovery',
    );

    wifi.retryResult = WifiRestoreResult.restored;
    await c.retryWifiHotspotCleanup();
    await pumpEventQueue();
    expect(wifi.retryStartupCalls, 1);
    expect(c.wifiHotspotNeedsAttention, isFalse);
    expect(c.wifiHotspotRecoveryNotice, WifiHotspotRecoveryNotice.restored);
  });

  test('startup retry treats noPreviousNetwork as resolved and clears attention',
      () async {
    wifi.recoveryResult =
        const WifiRecoveryResult(WifiRecoveryOutcome.attention);
    final c = controller(load: true);
    await _until(
      () => c.wifiHotspotNeedsAttention,
      reason: 'attention from startup recovery',
    );

    wifi.retryResult = WifiRestoreResult.noPreviousNetwork;
    await c.retryWifiHotspotCleanup();
    await pumpEventQueue();
    expect(c.wifiHotspotNeedsAttention, isFalse);
    expect(
      c.wifiHotspotRecoveryNotice,
      isNull,
      reason: 'no network left to restore must not claim success',
    );
  });

  test('startup hotspot recovery restored surfaces a dismissible notice',
      () async {
    wifi.recoveryResult =
        const WifiRecoveryResult(WifiRecoveryOutcome.restored);
    final c = controller(load: true);
    await _until(
      () => c.wifiHotspotRecoveryNotice == WifiHotspotRecoveryNotice.restored,
      reason: 'restored startup recovery notice',
    );
    expect(c.wifiHotspotNeedsAttention, isFalse);
    var notifies = 0;
    c.addListener(() => notifies++);
    c.dismissWifiHotspotRecoveryNotice();
    expect(c.wifiHotspotRecoveryNotice, isNull);
    expect(notifies, 1);
    c.dismissWifiHotspotRecoveryNotice();
    expect(notifies, 1, reason: 'dismissing an absent notice is a no-op');
  });

  test('startup hotspot recovery left and corrupt journal surface left notice',
      () async {
    for (final outcome in const [
      WifiRecoveryOutcome.left,
      WifiRecoveryOutcome.corruptDisconnected,
    ]) {
      wifi.recoveryResult = WifiRecoveryResult(outcome);
      final c = controller(load: true);
      await _until(
        () => c.wifiHotspotRecoveryNotice == WifiHotspotRecoveryNotice.left,
        reason: 'left startup recovery notice for $outcome',
      );
      expect(c.wifiHotspotNeedsAttention, isFalse);
    }
  });

  test('startup recovery that did not run L leaves no success notice',
      () async {
    wifi.recoveryResult =
        const WifiRecoveryResult(WifiRecoveryOutcome.notOnHotspot);
    final c = controller(load: true);
    await _until(() => wifi.recoverCalls == 1, reason: 'recovery probe');
    await pumpEventQueue();
    expect(c.wifiHotspotNeedsAttention, isFalse);
    expect(c.wifiHotspotRecoveryNotice, isNull);
  });

  test('new Wi-Fi export progress clears a startup recovery notice', () async {
    wifi.recoveryResult =
        const WifiRecoveryResult(WifiRecoveryOutcome.restored);
    final c = controller(load: true);
    await _until(
      () => c.wifiHotspotRecoveryNotice == WifiHotspotRecoveryNotice.restored,
      reason: 'restored startup recovery notice',
    );
    wifi.emit(const ExportProgress(phase: ExportPhase.openingSoftAp));
    await pumpEventQueue();
    expect(c.wifiHotspotRecoveryNotice, isNull);
  });

  test('progress attention edges drive wifiHotspotNeedsAttention', () async {
    final c = controller();
    expect(c.wifiHotspotNeedsAttention, isFalse);
    wifi.emit(
      const ExportProgress(
        phase: ExportPhase.done,
        autoJoinStage: WifiAutoJoinStage.attention,
      ),
    );
    await pumpEventQueue();
    expect(c.wifiHotspotNeedsAttention, isTrue);

    wifi.emit(
      const ExportProgress(
        phase: ExportPhase.done,
        autoJoinStage: WifiAutoJoinStage.restored,
      ),
    );
    await pumpEventQueue();
    expect(c.wifiHotspotNeedsAttention, isFalse);
  });

  test('retryWifiAutoJoin is forwarded to the export service', () async {
    final c = controller();
    wifi.emitAwaitJoin = false;
    c.exportProgress = ExportProgress(
      phase: ExportPhase.awaitJoin,
      endpoint: wifi.endpoint,
    );
    await c.retryWifiAutoJoin();
    expect(wifi.joinRetryCalls, 1);
  });

}

/// Reads the controller library: the parent file plus every part in
/// `lib/state/recorder_controller/`, joined in deterministic order (parent
/// first, then parts sorted by path).
String _controllerSource() {
  final parts = Directory('lib/state/recorder_controller')
      .listSync()
      .whereType<File>()
      .where((file) => file.path.endsWith('.dart'))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  return [
    'lib/state/recorder_controller.dart',
    ...parts.map((file) => file.path),
  ].map((path) => File(path).readAsStringSync()).join('\n');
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

class _FakeWifi extends WifiExportService {
  _FakeWifi(this.events)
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
  Object? discardError;
  List<String> rawPaths = const [];
  bool emitAwaitJoin = true;
  bool waitResult = true;
  bool openAutoJoinHotspot = false;
  void Function()? onWait;
  int pendingBatchCalls = 0;
  int openCalls = 0;
  int waitCalls = 0;
  int continuePendingBatchCalls = 0;
  int continuePendingBatchToCalls = 0;
  int discardCalls = 0;
  int cancelCalls = 0;
  int recoverCalls = 0;
  int retryStartupCalls = 0;
  int joinRetryCalls = 0;
  final List<WifiEndpoint> waitEndpoints = [];
  WifiRecoveryResult recoveryResult =
      const WifiRecoveryResult(WifiRecoveryOutcome.none);
  WifiRestoreResult retryResult = WifiRestoreResult.restored;

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  Future<void> close() => _progress.close();

  @override
  Future<WifiExportPlan?> pendingBatch() async {
    pendingBatchCalls++;
    events.add('pendingBatch');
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
    BeforeTeardownHook? beforeTeardown,
  }) async {
    return rawPaths;
  }

  @override
  Future<List<String>> continuePendingBatch({
    BeforeTeardownHook? beforeTeardown,
  }) async {
    continuePendingBatchCalls++;
    events.add('continuePendingBatch');
    final paths = rawPaths;
    nextPlan = null;
    return paths;
  }

  @override
  Future<List<String>> continuePendingBatchTo(
    WifiEndpoint endpoint, {
    bool useSsl = true,
    BeforeTeardownHook? beforeTeardown,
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
    return waitResult;
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
    events.add('cancel');
    _progress.add(ExportProgress(phase: ExportPhase.idle, message: '已取消导出'));
  }

  @override
  Future<WifiRecoveryResult> recoverHotspotSession() async {
    recoverCalls++;
    events.add('recoverHotspotSession');
    return recoveryResult;
  }

  @override
  Future<WifiRestoreResult> retryStartupHotspotRecovery() async {
    retryStartupCalls++;
    events.add('retryStartupHotspotRecovery');
    return retryResult;
  }

  @override
  Future<void> retryAutoJoin() async {
    joinRetryCalls++;
  }

  void emit(ExportProgress progress) => _progress.add(progress);
}
