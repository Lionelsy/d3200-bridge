// Pending Wi-Fi resume state across the persisted-device load and device
// switches.
//
// A persisted resume record that is bound to one recorder may only be offered
// for that recorder. The controller therefore has to wait for the persisted
// device to settle before it probes the resume journal, bind the Wi-Fi service
// to the current device before every probe, and probe again whenever the
// active device changes. A legacy record that names no device keeps its old
// behaviour.
//
// Everything here is offline: a real WifiExportService reads a real journal
// file under an isolated test root, a scripted BLE service stands in for the
// radio, and no socket or port is used.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

late AppTestRoot _root;

const String _deviceA = 'device-A';
const String _deviceB = 'device-B';

ScannedDevice _device(String id) =>
    ScannedDevice(id: id, name: 'Recorder $id', rssi: -40);

Directory _documentsDir() =>
    Directory(p.join(_root.root.path, 'AnkerRecorder'));

File _journalFile() =>
    File(p.join(_documentsDir().path, WifiExportJournalStore.fileName));

/// Writes a resume journal with the on-disk envelope the app persists:
/// `version`, `updatedAt`, `targetDir`, an optional `deviceId` and `items`.
/// A missing [deviceId] is the legacy, unbound shape.
Future<void> _seedJournal({
  required int fileId,
  required int payloadBytes,
  String? deviceId,
}) async {
  final file = _journalFile();
  await file.parent.create(recursive: true);
  final payload = <String, Object?>{
    'version': WifiExportJournalStore.schemaVersion,
    'updatedAt': '2026-01-01T00:00:00.000Z',
    'targetDir': _root.exportsDir.path,
    'items': [
      WifiExportPlanItem(fileId: fileId, payloadBytes: payloadBytes).toJson(),
    ],
  };
  if (deviceId != null) payload['deviceId'] = deviceId;
  await file.writeAsString(jsonEncode(payload), flush: true);
}

Future<Map<String, Object?>> _readJournal() async =>
    (jsonDecode(await _journalFile().readAsString()) as Map)
        .cast<String, Object?>();

/// Counts the journal operations the real service performs so a test can prove
/// no resume probe (or worse, a clear) ran before the persisted device was
/// known.
class _CountingJournalStore extends WifiExportJournalStore {
  int loadCalls = 0;
  int writeCalls = 0;
  int clearCalls = 0;

  @override
  Future<WifiExportPlan?> load() {
    loadCalls++;
    return super.load();
  }

  @override
  Future<void> write(WifiExportPlan plan) {
    writeCalls++;
    return super.write(plan);
  }

  @override
  Future<void> clear() {
    clearCalls++;
    return super.clear();
  }
}

/// Real Wi-Fi service over [journal] that counts every `pendingBatch()` probe
/// the controller issues. The service itself decides whether the journal is
/// resumable for the device it is currently bound to.
class _CountingWifi extends WifiExportService {
  _CountingWifi({required WifiExportJournalStore journal})
    : super(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
        journal: journal,
        fileDoneGrace: Duration.zero,
      );

  int pendingBatchCalls = 0;

  @override
  Future<WifiExportPlan?> pendingBatch() {
    pendingBatchCalls++;
    return super.pendingBatch();
  }
}

/// Scripted BLE service for the connect paths: `connect` can be held open by
/// [connectGate] and then fails, so a test observes the state while another
/// recorder is the active device and again after the attempt is restored.
/// With [ecdhDevice] set, the fake also answers the device-info probe and the
/// ECDH handshake so a connect can complete end to end.
class _FakeBle extends FakeBleServiceBase {
  _FakeBle() : super(connectedFlag: false);

  final _scanResults = StreamController<List<ScannedDevice>>.broadcast();

  Completer<void>? connectGate;
  bool failConnect = false;

  /// When set, `0x2E/01` is answered with this device's ECDH public key and
  /// shared secret (real secp256r1 math).
  DeviceCrypto? ecdhDevice;

  @override
  Stream<List<ScannedDevice>> get scanResults => _scanResults.stream;

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnecting => false;

  @override
  int get rxSeq => 0;

  @override
  Future<bool> isD3200ConnectedToSystem(String remoteId) async => false;

  @override
  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {
    final gate = connectGate;
    if (gate != null) await gate.future;
    if (failConnect) throw StateError('unreachable recorder');
    connectedFlag = true;
  }

  @override
  Future<void> disconnect() async {
    connectedFlag = false;
  }

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('not connected');
    final type = frame.length >= 7 ? frame[5] & 0xFF : -1;
    final id = frame.length >= 7 ? frame[6] & 0xFF : -1;
    if (type == 0x2E && id == 0x01) {
      final device = ecdhDevice;
      if (device == null) return;
      final devicePublic = device.ensureKeyPair();
      final appPublicKey = Uint8List.fromList(frame.sublist(9, 74));
      final shared = device.computeEcdhShared(appPublicKey);
      if (shared == null) throw StateError('bad app ECDH public key');
      final raw = Uint8List(106);
      raw.setRange(9, 74, devicePublic);
      raw.setRange(74, 106, shared);
      scheduleMicrotask(() {
        if (packetController.isClosed) return;
        packetController.add(
          DecodedPacket(
            raw: raw,
            statusByte: 1,
            cmdType: 0x2E,
            cmdId: 0x01,
            payload: Uint8List(0),
          ),
        );
      });
      return;
    }
    if (type == 0x01 && id == 0x01) {
      scheduleMicrotask(() {
        if (packetController.isClosed) return;
        final raw = Uint8List(66);
        raw[9] = 0; // connect status
        raw[10] = 8; // battery bucket
        raw[11] = 1; // charging
        raw[59] = 0; // not recording
        packetController.add(
          DecodedPacket(
            raw: raw,
            statusByte: 1,
            cmdType: 0x01,
            cmdId: 0x01,
            payload: Uint8List(0),
          ),
        );
      });
    }
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
    await _scanResults.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_pending_refresh_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
    DeviceStore.debugFileOverride = _root.deviceFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    DeviceStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    final dir = _documentsDir();
    if (await dir.exists()) await dir.delete(recursive: true);
    await dir.create(recursive: true);
    if (!await _root.exportsDir.exists()) {
      await _root.exportsDir.create(recursive: true);
    }
  });

  test(
    'a pending resume record bound to the persisted device stays hidden '
    'until the persisted device loader settles',
    () async {
      const fileId = 1718300001;
      await _seedJournal(fileId: fileId, payloadBytes: 160, deviceId: _deviceA);

      final journal = _CountingJournalStore();
      final wifi = _CountingWifi(journal: journal);
      final ble = _FakeBle();
      final deviceGate = Completer<PersistedDeviceState>();
      final c = RecorderController(
        loadPersistedState: true,
        ble: ble,
        wifi: wifi,
        audioProfileSink: (_) async {},
        persistedDeviceLoader: () => deviceGate.future,
      );
      addTearDown(() async {
        if (!deviceGate.isCompleted) {
          deviceGate.complete(
            (bound: true, device: _device(_deviceA), info: null),
          );
        }
        await pumpEventQueue();
        c.dispose();
        await pumpEventQueue();
        await wifi.dispose();
        await ble.dispose();
      });

      // The settings load finishes while the persisted device is still pending.
      await _until(() => c.settingsReady, reason: 'persisted settings load');
      await pumpEventQueue();
      expect(
        wifi.pendingBatchCalls,
        0,
        reason: 'the pending resume probe must wait for the persisted device',
      );
      expect(
        journal.loadCalls,
        0,
        reason: 'no resume journal read may start before the device is known',
      );
      expect(
        c.hasPendingWifiExport,
        isFalse,
        reason: 'a device-bound pending batch stays hidden until its device is known',
      );

      deviceGate.complete((bound: true, device: _device(_deviceA), info: null));
      await _until(
        () => c.hasPendingWifiExport,
        reason: 'the pending batch for the persisted device becomes visible',
      );
      expect(
        wifi.pendingBatchCalls,
        greaterThanOrEqualTo(1),
        reason: 'the settled persisted device triggers a resume probe',
      );
      // The journal is bound to device-A, so a non-null answer proves the
      // probe was made with the service bound to the current device.
      expect(
        await _journalFile().exists(),
        isTrue,
        reason: 'a matching pending record is kept for resume',
      );
      expect((await _readJournal())['deviceId'], _deviceA);
      expect(
        journal.clearCalls,
        0,
        reason: 'the pending record must not be cleared',
      );
      expect(
        journal.writeCalls,
        0,
        reason: 'a read-only probe never writes the journal',
      );
    },
  );

  test(
    'switching the active device to another recorder hides the pending batch '
    'and restoring the first recorder shows it again',
    () async {
      const fileId = 1718300002;
      await _seedJournal(fileId: fileId, payloadBytes: 160, deviceId: _deviceA);

      final journal = _CountingJournalStore();
      final wifi = _CountingWifi(journal: journal);
      final ble = _FakeBle();
      final c = RecorderController(
        loadPersistedState: false,
        ble: ble,
        wifi: wifi,
        audioProfileSink: (_) async {},
        persistedDeviceLoader: () async =>
            (bound: false, device: _device(_deviceA), info: null),
      );
      final connectGate = Completer<void>();
      addTearDown(() async {
        ble.failConnect = true;
        ble.connectGate = null;
        if (!connectGate.isCompleted) connectGate.complete();
        await pumpEventQueue();
        c.dispose();
        await pumpEventQueue();
        await wifi.dispose();
        await ble.dispose();
      });

      // Establish the visible state for the persisted device.
      await c.refreshPendingWifiExportForTesting();
      await _until(
        () => c.hasPendingWifiExport,
        reason: 'the pending batch for device A is visible for its own device',
      );
      expect(c.activeDevice?.id, _deviceA);
      expect(journal.clearCalls, 0);

      final callsBeforeSwitch = wifi.pendingBatchCalls;
      ble
        ..connectGate = connectGate
        ..failConnect = true;
      final connecting = c.connect(_device(_deviceB));
      await _until(
        () => c.activeDevice?.id == _deviceB,
        reason: 'the connect attempt makes device B the active device',
      );
      await pumpEventQueue();
      expect(
        wifi.pendingBatchCalls,
        greaterThan(callsBeforeSwitch),
        reason: 'changing the active device re-probes the pending resume record',
      );
      await _until(
        () => !c.hasPendingWifiExport,
        reason:
            'a pending batch bound to device A is hidden while device B is active',
      );
      expect(
        await _journalFile().exists(),
        isTrue,
        reason: 'hiding the batch for another device must not clear its record',
      );
      expect((await _readJournal())['deviceId'], _deviceA);
      expect(
        journal.clearCalls,
        0,
        reason: 'a foreign-device probe never clears the journal',
      );

      // The attempt fails and the controller restores the previous device.
      final callsBeforeRestore = wifi.pendingBatchCalls;
      ble.failConnect = true;
      connectGate.complete();
      await connecting;
      await _until(
        () => c.activeDevice?.id == _deviceA,
        reason: 'a failed connect restores the last-known device',
      );
      await pumpEventQueue();
      expect(
        wifi.pendingBatchCalls,
        greaterThan(callsBeforeRestore),
        reason: 'restoring the previous device re-probes the pending resume record',
      );
      await _until(
        () => c.hasPendingWifiExport,
        reason: 'the pending batch bound to device A is visible again',
      );
      expect(journal.clearCalls, 0);
    },
  );

  test(
    'the pending resume probe is bound to the current device on every refresh',
    () async {
      const fileId = 1718300003;
      await _seedJournal(fileId: fileId, payloadBytes: 160, deviceId: _deviceA);

      final journal = _CountingJournalStore();
      final wifi = _CountingWifi(journal: journal);
      final ble = _FakeBle();
      final c = RecorderController(
        loadPersistedState: false,
        ble: ble,
        wifi: wifi,
        audioProfileSink: (_) async {},
      );
      addTearDown(() async {
        c.dispose();
        await pumpEventQueue();
        await wifi.dispose();
        await ble.dispose();
      });
      expect(c.hasPendingWifiExport, isFalse);

      c.activeDevice = _device(_deviceA);
      await c.refreshPendingWifiExportForTesting();
      expect(
        c.hasPendingWifiExport,
        isTrue,
        reason: 'the resume record is offered to the device it is bound to',
      );
      expect(wifi.pendingBatchCalls, greaterThanOrEqualTo(1));

      c.activeDevice = _device(_deviceB);
      await c.refreshPendingWifiExportForTesting();
      expect(
        c.hasPendingWifiExport,
        isFalse,
        reason: 'the probe must not report a record bound to device A for device B',
      );
      expect(
        await _journalFile().exists(),
        isTrue,
        reason: 'a foreign-device probe keeps the journal on disk',
      );
      expect((await _readJournal())['deviceId'], _deviceA);
      expect(journal.clearCalls, 0);
      expect(journal.writeCalls, 0);

      c.activeDevice = _device(_deviceA);
      await c.refreshPendingWifiExportForTesting();
      expect(
        c.hasPendingWifiExport,
        isTrue,
        reason: 'the record is offered again once its own device is current',
      );

      c.activeDevice = null;
      await c.refreshPendingWifiExportForTesting();
      expect(
        c.hasPendingWifiExport,
        isFalse,
        reason: 'a device-bound record is not resumable while no device is known',
      );
      expect(await _journalFile().exists(), isTrue);

      c.lastKnownDevice = _device(_deviceA);
      await c.refreshPendingWifiExportForTesting();
      expect(
        c.hasPendingWifiExport,
        isTrue,
        reason: 'the last-known device answers when no active device is set',
      );

      c.lastKnownDevice = _device(_deviceB);
      await c.refreshPendingWifiExportForTesting();
      expect(
        c.hasPendingWifiExport,
        isFalse,
        reason: 'the probe follows the last-known device too',
      );
      expect(await _journalFile().exists(), isTrue);
      expect(journal.clearCalls, 0);
      expect(journal.writeCalls, 0);
    },
  );

  test(
    'a successful connect to another recorder binds the pending resume probe '
    'to it and reconnecting to the first recorder shows its record again',
    () async {
      const fileId = 1718300005;
      await _seedJournal(fileId: fileId, payloadBytes: 160, deviceId: _deviceA);

      final journal = _CountingJournalStore();
      final wifi = _CountingWifi(journal: journal);
      final ble = _FakeBle()..ecdhDevice = DeviceCrypto();
      final c = RecorderController(
        loadPersistedState: false,
        ble: ble,
        wifi: wifi,
        audioProfileSink: (_) async {},
        persistedDeviceLoader: () async =>
            (bound: false, device: _device(_deviceA), info: null),
      );
      addTearDown(() async {
        c.dispose();
        await pumpEventQueue();
        await wifi.dispose();
        await ble.dispose();
      });

      // Establish the visible state for the persisted first recorder.
      await c.refreshPendingWifiExportForTesting();
      await _until(
        () => c.hasPendingWifiExport,
        reason: 'the pending batch for device A is visible for its own device',
      );
      expect(c.activeDevice?.id, _deviceA);
      expect(journal.clearCalls, 0);

      // A resume record written by the second recorder waits on disk. When
      // that recorder connects successfully it becomes the last-known device
      // and its pending batch is offered.
      await _seedJournal(fileId: fileId, payloadBytes: 160, deviceId: _deviceB);
      final callsBeforeConnect = wifi.pendingBatchCalls;
      await c.connect(_device(_deviceB));
      await pumpEventQueue();
      expect(c.connected, isTrue);
      expect(c.activeDevice?.id, _deviceB);
      expect(c.lastKnownDevice?.id, _deviceB);
      expect(
        wifi.pendingBatchCalls,
        greaterThan(callsBeforeConnect),
        reason: 'a successful connect re-probes the pending resume record',
      );
      await _until(
        () => c.hasPendingWifiExport,
        reason: 'the pending batch bound to the connected recorder is shown',
      );
      expect(
        await _journalFile().exists(),
        isTrue,
        reason: 'showing the batch for its own device must not clear its record',
      );
      expect((await _readJournal())['deviceId'], _deviceB);
      expect(journal.clearCalls, 0);
      expect(journal.writeCalls, 0);

      // A record bound to the first recorder stays hidden while device B is
      // the current device.
      await _seedJournal(fileId: fileId, payloadBytes: 160, deviceId: _deviceA);
      final callsBeforeHide = wifi.pendingBatchCalls;
      await c.refreshPendingWifiExportForTesting();
      expect(
        wifi.pendingBatchCalls,
        greaterThan(callsBeforeHide),
        reason: 'each refresh probes the pending resume record',
      );
      await _until(
        () => !c.hasPendingWifiExport,
        reason:
            'a pending batch bound to device A stays hidden while device B '
            'is the current device',
      );
      expect(await _journalFile().exists(), isTrue);
      expect((await _readJournal())['deviceId'], _deviceA);
      expect(journal.clearCalls, 0);
      expect(journal.writeCalls, 0);

      // Reconnecting to the first recorder shows its pending record again.
      final callsBeforeRestore = wifi.pendingBatchCalls;
      await c.connect(_device(_deviceA));
      await pumpEventQueue();
      expect(c.connected, isTrue);
      expect(c.activeDevice?.id, _deviceA);
      expect(c.lastKnownDevice?.id, _deviceA);
      expect(
        wifi.pendingBatchCalls,
        greaterThan(callsBeforeRestore),
        reason:
            'restoring the first recorder re-probes the pending resume record',
      );
      await _until(
        () => c.hasPendingWifiExport,
        reason: 'the pending batch bound to device A is visible again',
      );
      expect((await _readJournal())['deviceId'], _deviceA);
      expect(journal.clearCalls, 0);
      expect(journal.writeCalls, 0);
    },
  );

  test(
    'positive control: a legacy resume record bound to no device stays '
    'resumable',
    () async {
      const fileId = 1718300004;
      await _seedJournal(fileId: fileId, payloadBytes: 160);

      final journal = _CountingJournalStore();
      final wifi = _CountingWifi(journal: journal);
      final ble = _FakeBle();
      final c = RecorderController(
        loadPersistedState: false,
        ble: ble,
        wifi: wifi,
        audioProfileSink: (_) async {},
      );
      addTearDown(() async {
        c.dispose();
        await pumpEventQueue();
        await wifi.dispose();
        await ble.dispose();
      });

      c.activeDevice = _device(_deviceA);
      await c.refreshPendingWifiExportForTesting();
      expect(
        c.hasPendingWifiExport,
        isTrue,
        reason: 'an unbound legacy pending record stays visible with a known device',
      );

      c.activeDevice = null;
      await c.refreshPendingWifiExportForTesting();
      expect(
        c.hasPendingWifiExport,
        isTrue,
        reason: 'an unbound legacy pending record stays visible without a device',
      );
      expect(await _journalFile().exists(), isTrue);
      expect(journal.clearCalls, 0);
      expect(journal.writeCalls, 0);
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
