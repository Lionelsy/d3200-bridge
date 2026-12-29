// Adversarial test: the pending-export continue flow verifies the resumed
// batch inside the pre-teardown hook with the canonical ownership key bound
// for the run, publishes the structured result once (the hook result is
// reused after return) and separates the network-recovery stage from the
// recording result.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/wifi_export_outcome.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

const String _macAddress = '00:7F:1D:3E:5B:97';
const String _canonicalOwner = 'mac:00:7f:1d:3e:5b:97';

late AppTestRoot _root;
int _fileIdCounter = 0;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_pending_resume_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    final exported = _root.exportsDir;
    if (await exported.exists()) await exported.delete(recursive: true);
  });

  test('continuePendingWifiExport verifies the resumed batch before teardown '
      'against the bound canonical owner and publishes one result', () async {
    final id = _newFileId();
    final path = p.join(_root.exportsDir.path, '$id.opus');
    final index = ExportProvenanceIndex(
      enabled: true,
      debugFile: File(
        p.join(_root.root.path, AppPaths.appDirName, 'export_provenance.json'),
      ),
    );
    await index.load();
    final ble = _SilentBle();
    final wifi = _ResumeWifi(
      plan: WifiExportPlan(
        targetDir: _root.exportsDir.path,
        items: [WifiExportPlanItem(fileId: id, payloadBytes: 160)],
        deviceId: _canonicalOwner,
      ),
      rawPaths: [path],
      onWrite: () {
        _root.exportsDir.createSync(recursive: true);
        File(path).writeAsBytesSync(List<int>.filled(160, 0x44), flush: true);
      },
    );
    final device = ScannedDevice(
      id: 'uuid-old',
      name: 'soundcore Work',
      rssi: -50,
      macAddress: _macAddress,
    );
    final c = RecorderController(
      loadPersistedState: false,
      ble: ble,
      wifi: wifi,
      exportProvenance: index,
      audioProfileSink: (_) async {},
      wavConverter: (path) async => path,
      persistedDeviceLoader: () async =>
          (bound: true, device: device, info: null),
    );
    addTearDown(() async {
      c.dispose();
      await wifi.dispose();
      await ble.dispose();
      await index.close();
      await ExportProvenanceIndex.debugDrainPendingWrites();
    });
    c.autoRealtime = false;
    await _until(
      () => c.activeDevice?.id == 'uuid-old',
      reason: 'persisted device installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    await c.refreshPendingWifiExportForTesting();
    expect(c.hasPendingWifiExport, isTrue);
    c
      ..connected = true
      ..encryptReady = true
      ..phase = AppPhase.ready;
    wifi.onHookStart = () {
      wifi.verifyingAtHookStart = c.wifiExportVerifying;
      wifi.verifyingIntegrityAtHookStart = c.exportProgress.verifyingIntegrity;
      wifi.phaseAtHookStart = c.exportProgress.phase;
    };

    await c.continuePendingWifiExport();
    await pumpEventQueue();
    await ExportProvenanceIndex.debugDrainPendingWrites();

    final events = wifi.events;
    int at(String event) => events.indexOf(event);
    expect(at('continuePendingBatch'), greaterThanOrEqualTo(0));
    expect(
      at('hook-start'),
      greaterThan(at('continuePendingBatch')),
      reason: 'the hook runs inside the transfer before cleanup returns',
    );
    expect(
      at('teardown'),
      greaterThan(at('hook-start')),
      reason: 'the local verification finishes before the network teardown',
    );
    expect(
      wifi.verifyingAtHookStart,
      isTrue,
      reason: 'the sheet state reports verifying while the hook is pending',
    );
    expect(wifi.verifyingIntegrityAtHookStart, isTrue);
    expect(wifi.phaseAtHookStart, ExportPhase.done);
    expect(
      wifi.deviceIdsSeen,
      everyElement(_canonicalOwner),
      reason: 'the journal probe and the transfer bind the canonical owner',
    );

    expect(c.wifiExportVerificationPassCountForTesting, 1);
    expect(c.wifiExportVerified, isTrue);
    expect(c.wifiExportSavedPaths, [path]);
    expect(c.wifiExportFileOutcomes, isEmpty);
    expect(c.wifiExportRejectedPaths, isEmpty);
    expect(c.wifiExportResultSummary.kind, WifiExportResultKind.allSaved);
    expect(c.wifiExportResultSummary.errorToken, isNull);
    expect(
      c.wifiExportResultSummary.networkStage,
      WifiAutoJoinStage.restored,
      reason: 'the network stage is carried separately from the save result',
    );
    expect(c.exportProgress.phase, ExportPhase.done);
    expect(c.exportProgress.verifyingIntegrity, isFalse);
    expect(c.wifiExportVerifying, isFalse);
    expect(c.hasPendingWifiExport, isFalse);
    expect(index.recordFor(path)?.deviceId, _canonicalOwner);
  });
}

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 6000 + _fileIdCounter++;
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 8),
  String? reason,
}) async {
  if (predicate()) return;
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

class _SilentBle extends FakeBleServiceBase {
  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}

/// Wi-Fi service stand-in for a pending resume: returns one pending plan,
/// commits its file while reporting the raw done, runs the hook and then
/// reports the restored network before returning the committed paths.
class _ResumeWifi extends WifiExportService {
  _ResumeWifi({
    required this.plan,
    required this.rawPaths,
    required this.onWrite,
  }) : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final WifiExportPlan plan;
  final List<String> rawPaths;
  final void Function() onWrite;
  final WifiEndpoint endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );
  final StreamController<ExportProgress> _progress =
      StreamController<ExportProgress>.broadcast();
  final List<String> events = <String>[];
  final List<String?> deviceIdsSeen = <String?>[];
  bool _resumed = false;

  bool? verifyingAtHookStart;
  bool? verifyingIntegrityAtHookStart;
  ExportPhase? phaseAtHookStart;
  void Function()? onHookStart;

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  void _emit(ExportProgress p) {
    if (!_progress.isClosed) _progress.add(p);
  }

  @override
  Future<WifiExportPlan?> pendingBatch() async {
    deviceIdsSeen.add(deviceId);
    events.add('pendingBatch');
    return _resumed ? null : plan;
  }

  @override
  Future<WifiEndpoint> openSoftAp({
    String? ssid,
    String? password,
    Duration timeout = const Duration(seconds: 45),
    Duration startupDelay = WifiExportService.softApStartupDelay,
    Future<void> Function()? onConfigured,
  }) async {
    events.add('openSoftAp');
    _emit(
      ExportProgress(
        phase: ExportPhase.awaitJoin,
        message: '设备热点启动中…',
        ssid: endpoint.ssid,
        password: endpoint.password,
        endpoint: endpoint,
      ),
    );
    return endpoint;
  }

  @override
  Future<bool> waitForSoftApNetwork({
    required WifiEndpoint endpoint,
    Duration interval = WifiExportService.softApProbeInterval,
    Duration timeout = WifiExportService.softApProbeTimeout,
    Future<bool> Function(WifiEndpoint endpoint)? probe,
  }) async {
    events.add('waitForNetwork');
    return true;
  }

  @override
  Future<List<String>> continuePendingBatch({
    BeforeTeardownHook? beforeTeardown,
  }) async {
    deviceIdsSeen.add(deviceId);
    events.add('continuePendingBatch');
    _resumed = true;
    onWrite();
    _emit(
      ExportProgress(
        phase: ExportPhase.done,
        message: '导出完成',
        savedPaths: List.unmodifiable(rawPaths),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    events.add('hook-start');
    onHookStart?.call();
    if (beforeTeardown != null) {
      await beforeTeardown(List<String>.unmodifiable(rawPaths));
    }
    events.add('teardown');
    _emit(
      ExportProgress(
        phase: ExportPhase.done,
        message: '导出完成',
        savedPaths: List.unmodifiable(rawPaths),
        autoJoinStage: WifiAutoJoinStage.restored,
      ),
    );
    return rawPaths;
  }

  @override
  Future<void> dispose() async {
    if (!_progress.isClosed) await _progress.close();
    await super.dispose();
  }
}
