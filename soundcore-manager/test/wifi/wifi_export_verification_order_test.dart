// Same-MAC CoreBluetooth UUID drift during a Wi-Fi export teardown.
//
// macOS CoreBluetooth gives the same physical recorder (same MAC) a new
// peripheral UUID after it leaves the device SoftAP and reconnects. The real
// WifiExportService runs against a loopback ScriptedWifiDevice on an ephemeral
// port; during teardown its BLE reconnect rotates the controller's active
// device from `uuid-old` to `uuid-new` (same MAC). Every intact file must
// still pass verification, be registered under the canonical `mac:<MAC>`
// owner and be an exact local copy; verification must also complete before
// the teardown reconnects BLE and sends the close-WiFi write.
//
// Everything is synthetic: the fake device binds 127.0.0.1:0, frames are built
// in memory, and every file lives under a per-suite temporary app root.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_export_publish.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:anker_recorder/state/wifi_export_outcome.dart';
import 'package:anker_recorder/wifi/wifi_auto_join.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';
import '../support/wifi_export_loopback_harness.dart';

const String _macAddress = '00:7F:1D:3E:5B:97';
const String _canonicalOwner = 'mac:00:7f:1d:3e:5b:97';
const String _oldId = 'uuid-old';
const String _newId = 'uuid-new';
const int _firstFileId = 1700000000;
const int _secondFileId = 1700000001;

late AppTestRoot _root;
HttpOverrides? _previousHttpOverrides;

final ScannedDevice _oldDevice = ScannedDevice(
  id: _oldId,
  name: 'soundcore Work',
  rssi: -50,
  macAddress: _macAddress,
);

final ScannedDevice _rotatedDevice = ScannedDevice(
  id: _newId,
  name: 'soundcore Work',
  rssi: -50,
  macAddress: _macAddress,
);

Future<void> _clearRoot() async {
  if (!await _root.root.exists()) return;
  await for (final entity in _root.root.list(followLinks: false)) {
    await entity.delete(recursive: true);
  }
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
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

Future<void> _drainStores() async {
  try {
    await ExportProvenanceIndex.debugDrainPendingWrites();
  } catch (_) {}
  try {
    await TakeIdentityStore.debugDrainPendingWrites();
  } catch (_) {}
  try {
    await AppSettingsStore.debugDrainPendingWrites();
  } catch (_) {}
}

/// Test-only subclass: shortens the SoftAP startup delay and pins the plain
/// WebSocket scheme for the loopback device. The controller calls
/// `transferFiles(endpoint:, files:)` without `useSsl`, and the scripted
/// loopback server is a plain `HttpServer` (the real service otherwise uses
/// `wss` against the device).
class _FastService extends WifiExportService {
  _FastService({
    required super.blePackets,
    required super.bleWrite,
    super.fileDoneGrace,
    super.publisher,
    super.autoJoiner,
    super.autoJoinHotspot,
    super.reconnectBleForClose,
  });

  @override
  Future<WifiEndpoint> openSoftAp({
    String? ssid,
    String? password,
    Duration timeout = const Duration(seconds: 45),
    Duration startupDelay = WifiExportService.softApStartupDelay,
    Future<void> Function()? onConfigured,
  }) {
    return super.openSoftAp(
      ssid: ssid,
      password: password,
      timeout: timeout,
      startupDelay: Duration.zero,
      onConfigured: onConfigured,
    );
  }

  @override
  Future<List<String>> transferFiles({
    required WifiEndpoint endpoint,
    required List<OfflineFileEntry> files,
    bool useSsl = true,
    BeforeTeardownHook? beforeTeardown,
  }) {
    return super.transferFiles(
      endpoint: endpoint,
      files: files,
      useSsl: false,
      beforeTeardown: beforeTeardown,
    );
  }
}

class _DriftBle extends FakeBleServiceBase {
  _DriftBle(this.events, {required this.port}) : super(connectedFlag: true);

  final List<String> events;
  final int port;
  final List<List<int>> writtenFrames = [];
  RecorderController Function()? controller;

  @override
  bool get isConnected => true;

  @override
  bool get isConnecting => false;

  @override
  Future<bool> isD3200ConnectedToSystem(String remoteId) async => false;

  @override
  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> writeCommand(List<int> frame) async {
    writtenFrames.add(List<int>.of(frame));
    if (frame.length < 7) return;
    final type = frame[5] & 0xFF;
    final id = frame[6] & 0xFF;
    if (type == RxCmd.transportType && id == RxCmd.wifiConfigId) {
      scheduleMicrotask(() {
        if (packetController.isClosed) return;
        packetController.add(
          wifiConfigReadyPacket(port: port, ip: '127.0.0.1'),
        );
      });
    } else if (type == RxCmd.transportType && id == RxCmd.wifiCloseId) {
      final c = controller?.call();
      events.add(
        'close-wifi verified=${c?.wifiExportVerified} '
        'active=${c?.activeDevice?.id}',
      );
    }
  }

  Future<void> close() async {
    if (!packetController.isClosed) await packetController.close();
    if (!connectionController.isClosed) await connectionController.close();
  }

  @override
  Future<void> dispose() => close();
}

class _RecordingJoiner implements WifiAutoJoiner {
  _RecordingJoiner(this.events);

  final List<String> events;

  @override
  Future<bool> get canAutoJoin async => true;

  @override
  Future<WifiPrepareResult> prepareSession({
    required String targetSsid,
    required String deviceIp,
  }) async => const WifiPrepareResult.unknown();

  @override
  Future<WifiAutoJoinStatus> joinHidden({
    required String ssid,
    required String password,
    Future<bool> Function()? confirmOnHotspot,
  }) async => WifiAutoJoinStatus.joined;

  @override
  Future<WifiLeaveResult> leave({Future<bool> Function()? isOnHotspot}) async {
    events.add('leave');
    return WifiLeaveResult.left;
  }

  @override
  Future<WifiRestoreResult> restorePrevious({
    Future<bool> Function()? isOnHotspot,
  }) async {
    events.add('restore');
    return WifiRestoreResult.restored;
  }

  @override
  Future<void> clearSession() async {}

  @override
  Future<void> leaveForShutdown() async {}

  @override
  Future<WifiRecoveryResult> recoverInterruptedSession({
    Future<bool> Function()? isOnHotspot,
  }) async => const WifiRecoveryResult(WifiRecoveryOutcome.none);
}

class _DriftHarness {
  _DriftHarness({
    required this.events,
    required this.index,
    required this.ble,
    required this.service,
    required this.controller,
    required this.progressSub,
    required this.device,
  });

  final List<String> events;
  final ExportProvenanceIndex index;
  final _DriftBle ble;
  final _FastService service;
  final RecorderController controller;
  final StreamSubscription<ExportProgress> progressSub;
  final ScriptedWifiDevice device;

  Future<void> close() async {
    await progressSub.cancel();
    controller.dispose();
    await ble.close();
    await device.close();
  }
}

Future<_DriftHarness> _startHarness({required bool withJoiner}) async {
  final events = <String>[];
  final index = ExportProvenanceIndex(
    enabled: true,
    debugFile: File(
      p.join(_root.root.path, AppPaths.appDirName, 'export_provenance.json'),
    ),
  );
  final publisher = LocalExportPublisher(
    index: index,
    onPublished: (_) => events.add('published'),
  );
  final device = await ScriptedWifiDevice.start(
    onRequest: (session, fileId) async {
      // One 160 B plaintext frame (short 17 B head selects plaintext mode; the
      // first payload byte is the 0xbc Opus marker) followed by the 1A/0A done.
      session
        ..send(
          rxFrame(
            RxCmd.transportType,
            RxCmd.fileHeadId,
            shortHeadPayload(fileId, OfflineFileEntry.transportBytesPerFrame),
          ),
        )
        ..send(
          rxFrame(RxCmd.transportType, RxCmd.fileSliceId, plainSlicePayload(0)),
        )
        ..send(rxFrame(RxCmd.transportType, RxCmd.fileDoneId, const []));
    },
  );
  final ble = _DriftBle(events, port: device.endpoint.port);
  final joiner = withJoiner ? _RecordingJoiner(events) : null;
  late final RecorderController controller;
  final service = _FastService(
    blePackets: ble.packets,
    bleWrite: ble.writeCommand,
    fileDoneGrace: Duration.zero,
    publisher: publisher,
    autoJoiner: joiner,
    autoJoinHotspot: withJoiner,
    reconnectBleForClose: () async {
      events.add(
        'reconnect verified=${controller.wifiExportVerified} '
        'saved=${controller.wifiExportSavedPaths.length} '
        'owner=${index.recordFor(_root.exportPath(_firstFileId))?.deviceId} '
        'active=${controller.activeDevice?.id}',
      );
      controller.activeDevice = _rotatedDevice;
      controller.lastKnownDevice = _rotatedDevice;
      return true;
    },
  );
  ble.controller = () => controller;
  controller = RecorderController(
    loadPersistedState: false,
    ble: ble,
    wifi: service,
    exportProvenance: index,
    audioProfileSink: (_) async {},
    persistedDeviceLoader: () async => (bound: false, device: null, info: null),
  );
  controller
    ..connected = true
    ..encryptReady = true
    ..autoRealtime = false
    ..phase = AppPhase.ready
    ..activeDevice = _oldDevice
    ..lastKnownDevice = _oldDevice
    ..files = [
      OfflineFileEntry(fileId: _firstFileId, sizeBytes: 20),
      OfflineFileEntry(fileId: _secondFileId, sizeBytes: 20),
    ];
  final progressSub = service.progress.listen((progress) {
    events.add(
      'progress:${progress.phase.name}:${progress.autoJoinStage?.name}:'
      '${controller.wifiExportVerified}',
    );
  });
  await _until(() => index.isLoaded, reason: 'provenance index loaded');
  return _DriftHarness(
    events: events,
    index: index,
    ble: ble,
    service: service,
    controller: controller,
    progressSub: progressSub,
    device: device,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_drift_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    _previousHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    await _drainStores();
    await _clearRoot();
  });

  tearDown(() async {
    HttpOverrides.global = _previousHttpOverrides;
    await _drainStores();
  });

  test(
    'same-MAC UUID rotation during teardown does not reject intact files',
    () async {
      final h = await _startHarness(withJoiner: false);
      try {
        expect(await h.controller.beginWifiExport(), isNotNull);
        final paths = await h.controller.continueWifiExport();
        await pumpEventQueue();

        final c = h.controller;
        final index = h.index;
        final firstPath = _root.exportPath(_firstFileId);
        final secondPath = _root.exportPath(_secondFileId);

        expect(paths.length, 2, reason: 'both intact files must be verified');
        expect(paths, [firstPath, secondPath]);
        expect(c.wifiExportSavedPaths, paths);
        expect(c.wifiExportRejectedPaths, isEmpty);
        expect(c.wifiExportFileOutcomes, isEmpty);
        expect(c.wifiExportResultSummary.kind, WifiExportResultKind.allSaved);
        expect(c.exportProgress.phase, ExportPhase.done);

        final entries = <OfflineFileEntry>[
          OfflineFileEntry(fileId: _firstFileId, sizeBytes: 20),
          OfflineFileEntry(fileId: _secondFileId, sizeBytes: 20),
        ];
        for (final entry in entries) {
          final path = _root.exportPath(entry.fileId);
          expect(c.localPathFor(entry.fileId), path);
          expect(c.exportedPaths, contains(path));
          expect(
            c.hasLocalExportCopy(entry.fileId),
            isTrue,
            reason: 'the exported file is an exact local copy after rotation',
          );
          expect(c.hasLocalExportCopyFresh(entry.fileId), isTrue);
          expect(
            c.localCopyView().statusFor(entry.fileId),
            LocalCopyStatus.exact,
          );
          expect(
            await c.localExportCopyProblemForTesting(entry, path),
            isNull,
            reason: 'byte-exact and owned by the canonical MAC owner',
          );
          expect(
            index.recordFor(path)?.deviceId,
            _canonicalOwner,
            reason: 'records are owned by mac:<normalised MAC>',
          );
        }
        expect(index.knownDeviceIds, isNot(contains(_oldId)));
        expect(index.knownDeviceIds, isNot(contains(_newId)));
      } finally {
        await h.close();
        await _drainStores();
      }
    },
  );

  test(
    'verification completes before teardown reconnect and close-WiFi write',
    () async {
      final h = await _startHarness(withJoiner: true);
      try {
        expect(await h.controller.beginWifiExport(), isNotNull);
        final paths = await h.controller.continueWifiExport();
        await pumpEventQueue();

        final events = h.events;
        const reconnectEntry =
            'reconnect verified=true saved=2 owner=$_canonicalOwner '
            'active=$_oldId';
        const closeWifiEntry = 'close-wifi verified=true active=$_newId';

        final published = events.indexOf('published');
        final rawDone = events.indexOf('progress:done:null:false');
        final reconnect = events.indexOf(reconnectEntry);
        final closeWifi = events.indexOf(closeWifiEntry);
        final leave = events.indexOf('leave');
        final restore = events.indexOf('restore');
        final finalDone = events.lastIndexOf('progress:done:restored:true');

        expect(published, isNonNegative, reason: 'events: $events');
        expect(rawDone, isNonNegative, reason: 'events: $events');
        expect(
          reconnect,
          isNonNegative,
          reason: 'expected "$reconnectEntry" in $events',
        );
        expect(
          closeWifi,
          isNonNegative,
          reason: 'expected "$closeWifiEntry" in $events',
        );
        expect(leave, isNonNegative, reason: 'expected "leave" in $events');
        expect(restore, isNonNegative, reason: 'expected "restore" in $events');
        expect(
          finalDone,
          isNonNegative,
          reason: 'expected the final "progress:done:restored:true" in $events',
        );

        expect(
          published,
          lessThan(rawDone),
          reason: 'files publish before the service emits its raw done',
        );
        expect(
          rawDone,
          lessThan(reconnect),
          reason: 'verification finishes before teardown reconnects BLE',
        );
        expect(
          reconnect,
          lessThan(closeWifi),
          reason: 'the BLE reconnect precedes the close-WiFi write',
        );
        expect(
          closeWifi,
          lessThan(leave),
          reason: 'the hotspot is closed before leaving it',
        );
        expect(
          leave,
          lessThan(restore),
          reason: 'the previous network is restored after leaving',
        );
        expect(
          restore,
          lessThan(finalDone),
          reason: 'the final done carries the restored network stage',
        );
        expect(events.last, 'progress:done:restored:true');
        expect(paths.length, 2);
      } finally {
        await h.close();
        await _drainStores();
      }
    },
  );
}
