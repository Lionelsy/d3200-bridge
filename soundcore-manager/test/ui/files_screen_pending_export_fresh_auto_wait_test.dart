// After an accepted pending-export continue finishes with the journal still
// pending (for example, the resumed transfer reaches `done` while remaining
// journal entries keep `hasPendingWifiExport == true`), the pending banner's
// accepted-continue state must not leak into a later, brand-new export.
//
// When the user starts a fresh Wi‑Fi export and its `openSoftAp` is still in
// the automatic hotspot-startup wait (`phase == awaitJoin`,
// `message == '设备热点启动中…'`, endpoint present), the pending banner must
// treat that wait as an active auto-join wait: 「继续」 stays disabled and
// 「取消」 stays available. It must not mistake the new wait for the stale
// manual-wait residue of the previous pending continue, which would enable
// 「继续」 and let it start a concurrent transfer before the startup delay
// (and automatic join) finished.
import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/notification_isolation.dart';

const _bannerKey = 'files-pending-export-banner';
const _continueKey = 'files-pending-export-continue';
const _cancelKey = 'files-pending-export-cancel';

late AppTestRoot _root;
late _TestWifi _wifi;
late _ResumeBle _ble;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installNotificationIsolation);
  tearDown(clearNotificationIsolation);

  setUpAll(() async {
    _root = await installAppTestRoot('pending_fresh_export_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    try {
      if (await _root.settingsFile.exists()) {
        await _root.settingsFile.delete();
      }
    } catch (_) {}
    final exports = _root.exportsDir;
    if (await exports.exists()) await exports.delete(recursive: true);
    _wifi = _TestWifi();
    _ble = _ResumeBle();
  });

  tearDown(() async {
    await _wifi.close();
    await _ble.dispose();
    await AppSettingsStore.debugDrainPendingWrites();
    final exports = _root.exportsDir;
    try {
      if (await exports.exists()) await exports.delete(recursive: true);
    } catch (_) {}
  });

  Future<String> writeTarget(WidgetTester tester, int fileId) async {
    final path = _root.exportPath(fileId);
    await tester.runAsync(() async {
      await Directory(_root.exportsDir.path).create(recursive: true);
      await File(path).writeAsBytes(List<int>.filled(160, 7), flush: true);
    });
    return path;
  }

  Future<void> pumpFiles(WidgetTester tester, RecorderController c) async {
    tester.view.physicalSize = const Size(900, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: c,
        child: const MaterialApp(
          home: Scaffold(body: FilesBody()),
        ),
      ),
    );
    await tester.pump();
  }

  bool actionPresent(WidgetTester tester, String key) =>
      find.byKey(ValueKey(key)).evaluate().isNotEmpty;

  bool actionEnabled(WidgetTester tester, String key) {
    final finder = find.byKey(ValueKey(key));
    expect(finder, findsOneWidget, reason: 'missing action $key');
    final widget = tester.widget(finder);
    if (widget is AccentButton) return widget.onPressed != null;
    if (widget is ButtonStyleButton) return widget.onPressed != null;
    if (widget is IconButton) return widget.onPressed != null;
    if (widget is InkWell) return widget.onTap != null;
    fail('unsupported action widget ${widget.runtimeType} for $key');
  }

  Future<void> tapAction(WidgetTester tester, String key) async {
    final finder = find.byKey(ValueKey(key));
    expect(finder, findsOneWidget, reason: 'missing action $key');
    await tester.ensureVisible(finder);
    await tester.pump();
    await tester.tap(finder);
    await tester.pump();
  }

  Future<void> pumpRealUntil(
    WidgetTester tester,
    bool Function() predicate, {
    int maxRounds = 600,
    String? reason,
  }) async {
    for (var i = 0; i < maxRounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.pump(const Duration(milliseconds: 1));
      if (predicate()) {
        await tester.pump();
        return;
      }
    }
    fail('timed out waiting for ${reason ?? 'condition'}');
  }

  Future<void> settleReal(WidgetTester tester, {int rounds = 12}) async {
    for (var i = 0; i < rounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.pump(const Duration(milliseconds: 1));
    }
    await tester.pump();
  }

  _ResumeTestController makeController() {
    final c = _ResumeTestController(ble: _ble, wifi: _wifi);
    c
      ..connected = true
      ..encryptReady = true
      ..bound = true
      ..autoRealtime = false
      ..phase = AppPhase.ready;
    addTearDown(c.dispose);
    return c;
  }

  testWidgets(
    'fresh export auto hotspot wait stays an active auto wait after an accepted pending continue',
    (tester) async {
      const pendingId = 1783922101;
      const freshId = 1783922102;
      final pendingPath = await writeTarget(tester, pendingId);
      _wifi
        ..nextPlan = WifiExportPlan(
          targetDir: _root.exportsDir.path,
          items: [
            WifiExportPlanItem(fileId: pendingId, payloadBytes: 160),
          ],
        )
        ..rawPaths = [pendingPath]
        ..awaitJoinMessage = '设备热点启动中…'
        ..waitResult = true;
      final c = makeController();
      await c.refreshPendingWifiExportForTesting();
      expect(c.hasPendingWifiExport, isTrue);
      await pumpFiles(tester, c);
      expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);

      // An accepted pending continue finishes with `done` while the remaining
      // journal keeps the pending banner mounted.
      await tapAction(tester, _continueKey);
      await pumpRealUntil(
        tester,
        () =>
            _wifi.continuePendingBatchCalls == 1 &&
            c.exportProgress.phase == ExportPhase.done &&
            c.wifiExportVerified &&
            c.hasPendingWifiExport &&
            actionPresent(tester, _bannerKey),
        reason: 'accepted continue finishes done with pending journal remaining',
      );
      await settleReal(tester, rounds: 12);
      expect(c.hasPendingWifiExport, isTrue);
      expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);

      // The device reconnects with a new recording, so the user can start a
      // brand-new Wi-Fi export from the device tab.
      _ble.connectedFlag = true;
      c
        ..connected = true
        ..phase = AppPhase.ready
        ..files = [OfflineFileEntry(fileId: freshId, sizeBytes: 20)];
      c.notifyListeners();
      await tester.pump();

      await tester.tap(find.text('设备端 (1)'));
      await tester.pumpAndSettle();
      final wifiButton = find.widgetWithText(OutlinedButton, '通过 Wi-Fi 下载全部');
      expect(wifiButton, findsOneWidget);
      expect(tester.widget<OutlinedButton>(wifiButton).onPressed, isNotNull);
      await tester.ensureVisible(wifiButton);
      await tester.pump();

      final openingGate = Completer<void>();
      final startupGate = Completer<void>();
      _wifi
        ..afterOpening = openingGate
        ..openGate = startupGate
        ..awaitJoinMessage = '设备热点启动中…';
      await tester.tap(wifiButton);
      await tester.pump();

      // Let the fresh openSoftAp publish openingSoftAp first, as the real
      // BLE round-trip does before the hotspot-startup awaitJoin event.
      await pumpRealUntil(
        tester,
        () =>
            _wifi.openCalls == 2 &&
            c.exportProgress.phase == ExportPhase.openingSoftAp,
        reason: 'fresh export publishes openingSoftAp',
      );
      await settleReal(tester, rounds: 4);
      openingGate.complete();
      await pumpRealUntil(
        tester,
        () =>
            _wifi.openCalls == 2 &&
            c.exportProgress.phase == ExportPhase.awaitJoin &&
            c.exportProgress.message == '设备热点启动中…' &&
            c.exportProgress.endpoint != null,
        reason: 'fresh export publishes hotspot-starting awaitJoin',
      );
      await settleReal(tester, rounds: 4);

      // A fresh export is still inside openSoftAp's startup wait: the pending
      // banner must keep this as an active auto wait, not treat it as the
      // previous continue's stale manual wait.
      final continueEnabled = actionEnabled(tester, _continueKey);
      final cancelPresent = actionPresent(tester, _cancelKey);
      expect(
        (continueEnabled, cancelPresent),
        (false, true),
        reason:
            'fresh export auto hotspot startup must keep Continue disabled '
            'and Cancel available; observed (continueEnabled=$continueEnabled, '
            'cancelPresent=$cancelPresent)',
      );
      expect(actionEnabled(tester, _cancelKey), isTrue);
      expect(tester.takeException(), isNull);

      // Unmount before releasing the parked openSoftAp so the export sheet is
      // not pushed after the test completes.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      if (!openingGate.isCompleted) openingGate.complete();
      if (!startupGate.isCompleted) startupGate.complete();
      await settleReal(tester, rounds: 4);
    },
  );

  testWidgets(
    'control: fresh export auto hotspot wait without a prior accepted continue keeps Continue disabled and Cancel available',
    (tester) async {
      const pendingId = 1783922111;
      const freshId = 1783922112;
      _wifi.nextPlan = WifiExportPlan(
        targetDir: _root.exportsDir.path,
        items: [WifiExportPlanItem(fileId: pendingId, payloadBytes: 160)],
      );
      final c = makeController();
      await c.refreshPendingWifiExportForTesting();
      expect(c.hasPendingWifiExport, isTrue);
      await pumpFiles(tester, c);
      expect(find.byKey(const ValueKey(_bannerKey)), findsOneWidget);

      _ble.connectedFlag = true;
      c
        ..connected = true
        ..phase = AppPhase.ready
        ..files = [OfflineFileEntry(fileId: freshId, sizeBytes: 20)];
      c.notifyListeners();
      await tester.pump();

      await tester.tap(find.text('设备端 (1)'));
      await tester.pumpAndSettle();
      final wifiButton = find.widgetWithText(OutlinedButton, '通过 Wi-Fi 下载全部');
      expect(wifiButton, findsOneWidget);
      expect(tester.widget<OutlinedButton>(wifiButton).onPressed, isNotNull);
      await tester.ensureVisible(wifiButton);
      await tester.pump();

      final openingGate = Completer<void>();
      final startupGate = Completer<void>();
      _wifi
        ..afterOpening = openingGate
        ..openGate = startupGate
        ..awaitJoinMessage = '设备热点启动中…';
      await tester.tap(wifiButton);
      await tester.pump();

      await pumpRealUntil(
        tester,
        () =>
            _wifi.openCalls == 1 &&
            c.exportProgress.phase == ExportPhase.openingSoftAp,
        reason: 'fresh export publishes openingSoftAp',
      );
      await settleReal(tester, rounds: 4);
      openingGate.complete();
      await pumpRealUntil(
        tester,
        () =>
            _wifi.openCalls == 1 &&
            c.exportProgress.phase == ExportPhase.awaitJoin &&
            c.exportProgress.message == '设备热点启动中…' &&
            c.exportProgress.endpoint != null,
        reason: 'fresh export publishes hotspot-starting awaitJoin',
      );
      await settleReal(tester, rounds: 4);

      expect(actionEnabled(tester, _continueKey), isFalse);
      expect(actionPresent(tester, _cancelKey), isTrue);
      expect(actionEnabled(tester, _cancelKey), isTrue);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      if (!openingGate.isCompleted) openingGate.complete();
      if (!startupGate.isCompleted) startupGate.complete();
      await settleReal(tester, rounds: 4);
    },
  );
}

class _ResumeTestController extends RecorderController {
  _ResumeTestController({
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

class _ResumeBle extends BleService {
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

class _TestWifi extends WifiExportService {
  _TestWifi() : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );
  final _progress = StreamController<ExportProgress>.broadcast();

  WifiExportPlan? nextPlan;
  List<String> rawPaths = const [];
  String awaitJoinMessage = '设备热点启动中…';
  WifiAutoJoinStage? awaitJoinStage = WifiAutoJoinStage.starting;
  bool waitResult = true;
  Completer<void>? afterOpening;
  Completer<void>? openGate;
  int pendingBatchCalls = 0;
  int openCalls = 0;
  int waitCalls = 0;
  int continuePendingBatchCalls = 0;
  int transferFilesCalls = 0;
  int discardCalls = 0;
  int cancelCalls = 0;

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  Future<void> close() => _progress.close();

  @override
  Future<WifiExportPlan?> pendingBatch() async {
    pendingBatchCalls++;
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
    _progress.add(
      ExportProgress(
        phase: ExportPhase.openingSoftAp,
        message: '正在开启设备 SoftAP…',
        ssid: endpoint.ssid,
        password: endpoint.password,
      ),
    );
    final opening = afterOpening;
    if (opening != null) await opening.future;
    _progress.add(
      ExportProgress(
        phase: ExportPhase.awaitJoin,
        message: awaitJoinMessage,
        ssid: endpoint.ssid,
        password: endpoint.password,
        endpoint: endpoint,
        autoJoinStage: awaitJoinStage,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    final gate = openGate;
    if (gate != null) await gate.future;
    if (onConfigured != null) await onConfigured();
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
    return rawPaths;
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
