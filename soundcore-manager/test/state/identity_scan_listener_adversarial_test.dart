// Adversarial tests for the scan-listener ownership migration triggers
// (scan-listener migration trigger and the documented fallback).
//
// Each scenario drives the real RecorderController with a fake BLE service:
//   (a) rotated same-MAC advertisement with an armed saved serial - a timeout
//       restores and keeps the saved unit persisted;
//   (c) repeated scan batches - bounded journal reads and no sticky no-op
//       dedupe key;
//   (d) explicit-disconnect window with a scan batch in flight;
//   (e) an unbound saved unit leaves the listener inert;
//   (f) a non-rotated advertisement keeps the existing listener behaviour;
//   (g) an armed serial with a same-id first-MAC advertisement must not strand
//       the unit's own raw-id records.
//
// Everything is offline and lives under an isolated test root.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

const String _oldId = 'uuid-old';
const String _newId = 'uuid-new';
const String _macUpper = '00:7F:1D:3E:5B:97';
const String _macOwner = 'mac:00:7f:1d:3e:5b:97';

late AppTestRoot _root;
final List<RecorderController> _controllers = <RecorderController>[];
final List<_ProbeBle> _bles = <_ProbeBle>[];
final List<ExportProvenanceIndex> _indexes = <ExportProvenanceIndex>[];
final List<TakeIdentityStore> _stores = <TakeIdentityStore>[];
final List<Completer<void>> _gates = <Completer<void>>[];

Directory _appDir() => Directory(p.join(_root.root.path, AppPaths.appDirName));

File get _provenanceFile =>
    File(p.join(_appDir().path, 'export_provenance.json'));

File get _takeFile => File(p.join(_appDir().path, 'take_identity.json'));

File get _journalFile =>
    File(p.join(_appDir().path, WifiExportJournalStore.fileName));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_identity_scan_adv_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
    DeviceStore.debugFileOverride = _root.deviceFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    DeviceStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await _tearDownScenario();
  });

  tearDown(() async {
    await _tearDownScenario();
  });

  test('armed serial + rotated advert + device_info timeout restores and keeps the saved unit persisted', () async {
    final saved = _device(_oldId, mac: _macUpper, bound: true);
    final rotated = _device(_newId, mac: _macUpper, bound: true);
    final info = DeviceInfoModel(
      serialNumber: 'SN-A',
      firmwareVersion: '01.23',
      battery: 50,
    );
    await _seedBoundDevice(saved, info);
    final provId = _newFileId();
    final provPath = _writeLocalOpus(provId, fill: 0x61);
    const token = 190301;
    final journalId = _newFileId();

    final ble = _newBle();
    final index = _newIndex();
    await index.load();
    final store = _newStore();
    await store.load();
    final c = _controller(
      ble: ble,
      index: index,
      store: store,
      reconnectSerialVerifyTimeout: const Duration(milliseconds: 100),
      persistedDeviceLoader: DeviceStore.load,
    );
    await _until(
      () => c.activeDevice?.id == _oldId,
      reason: 'persisted device installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    await _pump();

    // Seed after the startup settle so only an in-session trigger could
    // move these rows.
    _recordFile(index, provPath, identity: 1, deviceId: _oldId);
    await index.flush();
    store.record(_takeRow(token: token, fileId: provId, deviceSerial: _oldId));
    await store.flush();
    await _seedJournal(fileId: journalId, deviceId: _oldId);
    final provBytes = _provenanceFile.readAsBytesSync();
    final takeBytes = _takeFile.readAsBytesSync();
    final journalBytes = _journalFile.readAsBytesSync();

    ble
      ..infoSerialNumber = 'SN-A'
      ..suppressDeviceInfo = true;
    ble.emitScan(<ScannedDevice>[rotated]);
    await _until(
      () => ble.getInfoWrites == 1,
      reason: 'getDeviceInfo sent after the serial-gate hold',
    );
    expect(
      c.lastKnownDevice?.id,
      _oldId,
      reason: 'an unverified rotated ad must not replace the saved unit',
    );
    await _until(
      () => c.phase == AppPhase.idle && !c.connected,
      reason: 'serial verification timed out and settled to idle',
    );
    await _pump();
    await c.devicePersistenceIdle;
    await _pump();

    expect(c.connected, isFalse);
    expect(
      c.activeDevice?.id,
      _oldId,
      reason: 'a timeout restores the saved unit as the active device',
    );
    expect(c.lastKnownDevice?.id, _oldId);
    expect(c.lastKnownDevice?.macAddress, _macUpper);
    expect(c.infoForDevice(_oldId)?.serialNumber, 'SN-A');

    final decoded = _readJson(_root.deviceFile);
    expect(decoded?['bound'], isTrue);
    final rawDevice = decoded?['device'];
    expect(
      rawDevice is Map ? rawDevice['id'] : null,
      _oldId,
      reason: 'bound_device.json keeps the saved raw id after a timeout',
    );
    expect(rawDevice is Map ? rawDevice['macAddress'] : null, _macUpper);
    expect(
      decoded?['infoDeviceId'],
      _oldId,
      reason: 'bound_device.json keeps the saved info owner',
    );
    final rawInfo = decoded?['info'];
    expect(
      rawInfo is Map ? rawInfo['serialNumber'] : null,
      'SN-A',
      reason: 'bound_device.json keeps the saved serial',
    );

    // Nothing migrated and no store was rewritten by the rejected attempt.
    expect(index.recordFor(provPath)?.deviceId, _oldId);
    expect(store.identityForToken(token)?.deviceSerial, _oldId);
    expect(_provenanceFile.readAsBytesSync(), equals(provBytes));
    expect(_takeFile.readAsBytesSync(), equals(takeBytes));
    expect(_journalFile.readAsBytesSync(), equals(journalBytes));
    await _dropController(c);
  });

  test('repeated scan batches of rotated adverts keep journal reads bounded and release no-op dedupe keys', () async {
    final saved = _device(_oldId, mac: _macUpper, bound: true);
    final rotatedA = _device('uuid-a', mac: _macUpper, bound: true);
    final rotatedB = _device('uuid-b', mac: _macUpper, bound: true);
    final rotatedC = _device('uuid-c', mac: _macUpper, bound: true);
    final ble = _newBle();
    final index = _newIndex();
    await index.load();
    final journal = _CountingJournalStore();
    final wifi = WifiExportService(
      blePackets: ble.packets,
      bleWrite: (_) async {},
      journal: journal,
      fileDoneGrace: Duration.zero,
    );
    final c = _controller(
      ble: ble,
      index: index,
      wifi: wifi,
      persistedDeviceLoader: () async =>
          (bound: true, device: saved, info: null),
    );
    await _until(
      () => c.activeDevice?.id == _oldId,
      reason: 'persisted device installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    await _pump();

    // Hang the auto-connect so only trigger A runs per batch.
    final gate = Completer<void>();
    _gates.add(gate);
    ble.connectGate = gate;

    Future<int> emit(List<ScannedDevice> list) async {
      final before = journal.loads;
      ble.emitScan(list);
      await _pump();
      await c.settleOwnershipMigrationsForTesting();
      return journal.loads - before;
    }

    final first = await emit(<ScannedDevice>[rotatedA]);
    // The first rotated advert starts both raw-id migrations and moves the
    // active slot (one pending-batch probe). Record the measured cost.
    expect(
      first,
      lessThanOrEqualTo(3),
      reason: 'bounded first-batch journal cost, got $first',
    );
    // Re-advertising the now last-known unit is not a rotation: no storm.
    final repeated = <int>[
      await emit(<ScannedDevice>[rotatedA]),
      await emit(<ScannedDevice>[rotatedA]),
      await emit(<ScannedDevice>[rotatedA]),
    ];
    expect(
      repeated.every((n) => n == 0),
      isTrue,
      reason: 'repeated identical batches must not read the journal: $repeated',
    );
    // Alternating rotated adverts of the same unit keep exercising the
    // no-op migration path; the per-batch cost stays flat.
    final alternating = <int>[
      await emit(<ScannedDevice>[rotatedB]),
      await emit(<ScannedDevice>[rotatedA]),
      await emit(<ScannedDevice>[rotatedB]),
      await emit(<ScannedDevice>[rotatedA]),
    ];
    debugPrint(
      'PROBE journal reads: first=$first repeated=$repeated '
      'alternating=$alternating',
    );
    expect(
      alternating.every((n) => n <= 2),
      isTrue,
      reason: 'bounded journal reads per alternating batch, got $alternating',
    );
    expect(
      alternating.skip(1).every((n) => n == alternating.first),
      isTrue,
      reason: 'no growth in journal reads across batches: $alternating',
    );

    // A no-op attempt releases its dedupe key: a row seeded under the
    // rotated raw id afterwards is migrated by a later rotated batch.
    final fileId = _newFileId();
    final path = _writeLocalOpus(fileId, fill: 0x62);
    _recordFile(index, path, identity: 1, deviceId: 'uuid-a');
    await index.flush();
    await emit(<ScannedDevice>[rotatedC]);
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await _pump();
    expect(
      index.recordFor(path)?.deviceId,
      _macOwner,
      reason: 'a no-op attempt must not keep the dedupe key sticky',
    );
    await _dropController(c);
    gate.complete();
    await _pump();
  });

  test('explicit disconnect window: an in-flight rotated scan batch neither connects, adopts nor migrates', () async {
    final saved = _device(_oldId, mac: _macUpper, bound: true);
    final rotated = _device(_newId, mac: _macUpper, bound: true);
    final info = DeviceInfoModel(
      serialNumber: 'SN-A',
      firmwareVersion: '01.23',
      battery: 50,
    );
    await _seedBoundDevice(saved, info);
    final provId = _newFileId();
    final provPath = _writeLocalOpus(provId, fill: 0x63);
    final index = _newIndex();
    await index.load();
    final store = _newStore();
    await store.load();
    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      store: store,
      persistedDeviceLoader: DeviceStore.load,
    );
    await _until(
      () => c.activeDevice?.id == _oldId,
      reason: 'persisted device installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    _recordFile(index, provPath, identity: 1, deviceId: _newId);
    await index.flush();

    await c.forceDisconnect();
    await _pump();
    expect(c.explicitDisconnectForTesting, isTrue);
    await c.devicePersistenceIdle;
    final connectsBefore = ble.connectCalls;

    ble.emitScan(<ScannedDevice>[rotated]);
    await _pump();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await _pump();
    ble.emitScan(<ScannedDevice>[rotated]);
    await _pump();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await _pump();

    expect(
      ble.connectCalls,
      connectsBefore,
      reason: 'no auto-connect inside the explicit-disconnect window',
    );
    expect(c.connected, isFalse);
    expect(c.explicitDisconnectForTesting, isTrue);
    expect(
      c.activeDevice?.id,
      _oldId,
      reason: 'the saved unit stays the active device',
    );
    expect(
      c.lastKnownDevice?.id,
      _oldId,
      reason: 'the saved unit stays the last-known device',
    );
    expect(
      index.recordFor(provPath)?.deviceId,
      _newId,
      reason:
          'an in-flight scan batch in the disconnect window migrates nothing',
    );
    await c.devicePersistenceIdle;
    await _pump();
    final decoded = _readJson(_root.deviceFile);
    final rawDevice = decoded?['device'];
    expect(rawDevice is Map ? rawDevice['id'] : null, _oldId);
    expect(decoded?['infoDeviceId'], _oldId);
    await _dropController(c);
  });

  test('an unbound saved unit leaves the scan listener inert', () async {
    final saved = _device(_oldId, mac: _macUpper);
    final rotated = _device(_newId, mac: _macUpper);
    final provId = _newFileId();
    final provPath = _writeLocalOpus(provId, fill: 0x64);
    final ble = _newBle();
    final index = _newIndex();
    await index.load();
    final c = _controller(
      ble: ble,
      index: index,
      persistedDeviceLoader: () async => (
        bound: false,
        device: saved,
        info: DeviceInfoModel(
          serialNumber: 'SN-A',
          firmwareVersion: '01.23',
          battery: 50,
        ),
      ),
    );
    await _until(
      () => c.activeDevice?.id == _oldId,
      reason: 'persisted device installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    _recordFile(index, provPath, identity: 1, deviceId: _oldId);
    await index.flush();

    ble.emitScan(<ScannedDevice>[rotated]);
    await _pump();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await _pump();

    expect(ble.connectCalls, 0, reason: 'an unbound unit never auto-connects');
    expect(
      c.activeDevice?.id,
      _oldId,
      reason:
          'the listener must not adopt an advertisement for an unbound unit',
    );
    expect(
      c.lastKnownDevice?.id,
      _oldId,
      reason: 'lastKnownDevice stays on the unbound saved unit',
    );
    expect(c.lastKnownDevice?.macAddress, _macUpper);
    expect(c.phase, AppPhase.idle);
    expect(
      index.recordFor(provPath)?.deviceId,
      _oldId,
      reason: 'no migration starts for an unbound saved unit',
    );
    await _dropController(c);
  });

  test(
    'a non-rotated advertisement keeps the existing listener behaviour',
    () async {
      final saved = _device(_oldId, mac: _macUpper, bound: true);
      final same = _device(_oldId, mac: _macUpper, bound: true, rssi: -33);
      final ble = _newBle();
      final index = _newIndex();
      await index.load();
      final journal = _CountingJournalStore();
      final wifi = WifiExportService(
        blePackets: ble.packets,
        bleWrite: (_) async {},
        journal: journal,
        fileDoneGrace: Duration.zero,
      );
      final c = _controller(
        ble: ble,
        index: index,
        wifi: wifi,
        persistedDeviceLoader: () async => (
          bound: true,
          device: saved,
          info: DeviceInfoModel(
            serialNumber: 'SN-A',
            firmwareVersion: '01.23',
            battery: 50,
          ),
        ),
      );
      await _until(
        () => c.activeDevice?.id == _oldId,
        reason: 'persisted device installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      await _pump();
      // Pretend the link is up so auto-connect stays out of the way.
      ble.connectedFlag = true;
      c
        ..connected = true
        ..encryptReady = true
        ..phase = AppPhase.ready;
      final loadsBefore = journal.loads;

      ble.emitScan(<ScannedDevice>[same]);
      await _pump();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await _pump();

      expect(
        c.lastKnownDevice?.rssi,
        -33,
        reason: 'the ad refreshes lastKnown',
      );
      expect(c.lastKnownDevice?.id, _oldId);
      expect(c.lastKnownDevice?.macAddress, _macUpper);
      expect(
        c.activeDevice?.rssi,
        -40,
        reason: 'a connected listener never steals the active slot',
      );
      expect(c.activeDevice?.id, _oldId);
      expect(c.infoForDevice(_oldId)?.serialNumber, 'SN-A');
      expect(ble.connectCalls, 0);
      expect(
        journal.loads,
        loadsBefore,
        reason: 'a same-id same-MAC advertisement starts no migration',
      );

      // A MAC-less re-advertisement under the same raw id keeps the remembered
      // MAC (carried forward from the previous id).
      ble.emitScan(<ScannedDevice>[_device(_oldId, bound: true)]);
      await _pump();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await _pump();
      expect(c.lastKnownDevice?.macAddress, _macUpper);
      expect(c.activeDevice?.macAddress, _macUpper);
      await _dropController(c);
    },
  );

  test('armed serial: a same-id advertisement revealing the first MAC migrates the saved raw id', () async {
    Future<bool> run({required bool armed}) async {
      await _tearDownScenario();
      final saved = _device('uuid-x'); // saved without any MAC
      final learned = _device('uuid-x', mac: _macUpper);
      final fileId = _newFileId();
      final path = _writeLocalOpus(fileId, fill: 0x65);
      final ble = _newBle();
      final index = _newIndex();
      await index.load();
      final c = _controller(
        ble: ble,
        index: index,
        persistedDeviceLoader: () async => (
          bound: true,
          device: saved,
          info: armed
              ? DeviceInfoModel(
                  serialNumber: 'SN-A',
                  firmwareVersion: '01.23',
                  battery: 50,
                )
              : null,
        ),
      );
      await _until(
        () => c.activeDevice?.id == 'uuid-x',
        reason: 'persisted device installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      _recordFile(index, path, identity: 1, deviceId: 'uuid-x');
      await index.flush();
      final entry = OfflineFileEntry(
        fileId: fileId,
        sizeBytes: OfflineFileEntry.listUnitsPerFrame,
      );
      c.files = [entry];
      c.exportedPaths = [path];
      c.localPathsByFileId[fileId] = path;
      expect(
        c.localCopyView().statusFor(fileId),
        LocalCopyStatus.exact,
        reason: 'before the MAC is learned the raw id owns the record',
      );

      // The link is already up (connected while the unit advertised without
      // msd); the next advertisement carries the MAC.
      ble.connectedFlag = true;
      c
        ..connected = true
        ..encryptReady = true
        ..phase = AppPhase.ready;
      ble.emitScan(<ScannedDevice>[learned]);
      await _pump();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await _pump();
      await c.settleOwnershipMigrationsForTesting();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      expect(c.lastKnownDevice?.macAddress, _macUpper);
      final owned =
          await c.localExportCopyProblemForTesting(entry, path) == null &&
          c.localCopyView().statusFor(fileId) == LocalCopyStatus.exact;
      await _dropController(c);
      return owned;
    }

    expect(
      await run(armed: false),
      isTrue,
      reason: 'control: without an armed serial trigger A migrates',
    );
    expect(
      await run(armed: true),
      isTrue,
      reason:
          'with an armed serial the same raw id revealing its first MAC flips '
          'the ownership key to mac: and must migrate its own raw-id rows '
          '(residue limitation of the startup migration)',
    );
  });
}

// ── helpers ──────────────────────────────────────────────────────────────

int _fileIdCounter = 0;

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 5000 + _fileIdCounter++;
}

ScannedDevice _device(
  String id, {
  String? mac,
  bool bound = false,
  int rssi = -40,
}) => ScannedDevice(
  id: id,
  name: 'soundcore Work',
  rssi: rssi,
  macAddress: mac,
  productCode: 'D3200',
  isBoundAdvertised: bound,
  isD3200: true,
);

Future<void> _seedBoundDevice(
  ScannedDevice device,
  DeviceInfoModel info,
) async {
  await _root.deviceFile.parent.create(recursive: true);
  await DeviceStore.save(
    bound: true,
    device: device,
    info: info,
    infoDeviceId: device.id,
  );
}

_ProbeBle _newBle() {
  final ble = _ProbeBle();
  _bles.add(ble);
  return ble;
}

ExportProvenanceIndex _newIndex() {
  final index = ExportProvenanceIndex(
    enabled: true,
    debugFile: _provenanceFile,
  );
  _indexes.add(index);
  return index;
}

TakeIdentityStore _newStore() {
  final store = TakeIdentityStore(enabled: true, debugFile: _takeFile);
  _stores.add(store);
  return store;
}

RecorderController _controller({
  required _ProbeBle ble,
  required ExportProvenanceIndex index,
  TakeIdentityStore? store,
  WifiExportService? wifi,
  required PersistedDeviceLoader persistedDeviceLoader,
  Duration reconnectSerialVerifyTimeout = const Duration(seconds: 6),
}) {
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    wifi:
        wifi ??
        WifiExportService(
          blePackets: ble.packets,
          bleWrite: (_) async {},
          journal: _CountingJournalStore(),
          fileDoneGrace: Duration.zero,
        ),
    exportProvenance: index,
    takeIdentityStore: store,
    audioProfileSink: (_) async {},
    persistedDeviceLoader: persistedDeviceLoader,
    reconnectSerialVerifyTimeout: reconnectSerialVerifyTimeout,
    deviceStartProbeTimeout: const Duration(milliseconds: 60),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
  );
  c.autoRealtime = false;
  _controllers.add(c);
  return c;
}

Future<void> _dropController(RecorderController c) async {
  _controllers.remove(c);
  try {
    c.dispose();
  } catch (_) {}
  await _pump();
  await ExportProvenanceIndex.debugDrainPendingWrites();
  await TakeIdentityStore.debugDrainPendingWrites();
  await _pump();
}

Future<void> _tearDownScenario() async {
  for (final gate in _gates) {
    if (!gate.isCompleted) gate.complete();
  }
  _gates.clear();
  for (final c in List<RecorderController>.of(_controllers)) {
    _controllers.remove(c);
    try {
      c.dispose();
    } catch (_) {}
  }
  await _pump();
  await ExportProvenanceIndex.debugDrainPendingWrites();
  await TakeIdentityStore.debugDrainPendingWrites();
  for (final ble in List<_ProbeBle>.of(_bles)) {
    try {
      await ble.dispose();
    } catch (_) {}
  }
  _bles.clear();
  for (final index in List<ExportProvenanceIndex>.of(_indexes)) {
    try {
      await index.close();
    } catch (_) {}
  }
  _indexes.clear();
  for (final store in List<TakeIdentityStore>.of(_stores)) {
    try {
      await store.close();
    } catch (_) {}
  }
  _stores.clear();
  await _pump();
  try {
    final dir = _appDir();
    if (await dir.exists()) await dir.delete(recursive: true);
  } catch (_) {}
}

Future<void> _pump() async {
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 8),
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

TakeIdentity _takeRow({
  required int token,
  required int fileId,
  required String? deviceSerial,
  TakePhase phase = TakePhase.finalized,
}) {
  final at = DateTime.utc(2026, 1, 1, 12);
  return TakeIdentity(
    token: token,
    fileId: fileId,
    owner: TakeOwner.app,
    phase: phase,
    startedAt: at,
    updatedAt: at,
    deviceSerial: deviceSerial,
  );
}

String _writeLocalOpus(int fileId, {int fill = 0x11}) {
  final dir = _root.exportsDir..createSync(recursive: true);
  final path = p.join(dir.path, '$fileId.opus');
  File(path).writeAsBytesSync(
    List<int>.filled(OfflineFileEntry.payloadBytesPerFrame, fill),
    flush: true,
  );
  return path;
}

ExportProvenanceRecord _recordFile(
  ExportProvenanceIndex index,
  String path, {
  required int identity,
  required String? deviceId,
  ExportOrigin origin = ExportOrigin.ble,
  ExportFileRole role = ExportFileRole.opus,
}) {
  final length = File(path).lengthSync();
  final fp = LocalFileFingerprint.capture(path, expectedLength: length);
  if (fp == null) fail('could not fingerprint $path');
  return index.recordVerified(
    path: path,
    role: role,
    origin: origin,
    identity: identity,
    sourceVersion: 1,
    sourceBytes: fp.length,
    deviceId: deviceId,
    bytes: fp.length,
    modifiedUs: fp.modifiedUs,
    changedUs: fp.changedUs,
    sampleDigest: fp.sampleDigest,
  );
}

Future<void> _seedJournal({
  required int fileId,
  required String? deviceId,
  int payloadBytes = 160,
}) async {
  final file = _journalFile;
  await file.parent.create(recursive: true);
  final payload = <String, Object?>{
    'version': WifiExportJournalStore.schemaVersion,
    'updatedAt': '2026-01-01T00:00:00.000Z',
    'targetDir': _root.exportsDir.path,
    'items': [
      WifiExportPlanItem(fileId: fileId, payloadBytes: payloadBytes).toJson(),
    ],
    'deviceId': ?deviceId,
  };
  await file.writeAsString(jsonEncode(payload), flush: true);
}

Map<String, Object?>? _readJson(File file) {
  try {
    if (!file.existsSync()) return null;
    final decoded = jsonDecode(file.readAsStringSync());
    if (decoded is Map) return decoded.cast<String, Object?>();
  } catch (_) {}
  return null;
}

Uint8List _deviceInfoRaw({
  required String serialNumber,
  int batteryRaw = 8,
  bool recording = false,
}) {
  final raw = Uint8List(66);
  raw[9] = 0;
  raw[10] = batteryRaw & 0xFF;
  raw[11] = 1;
  raw.setRange(12, 17, ascii.encode('01.23'));
  final sn = ascii.encode(serialNumber.toLowerCase());
  final snLength = sn.length > 16 ? 16 : sn.length;
  raw.setRange(17, 17 + snLength, sn.sublist(0, snLength));
  raw[59] = recording ? 1 : 0;
  return raw;
}

/// Counts journal loads so the probe can bound the scan listener's no-op cost.
class _CountingJournalStore extends WifiExportJournalStore {
  int loads = 0;

  @override
  Future<WifiExportPlan?> load() {
    loads++;
    return super.load();
  }
}

class _ProbeBle extends FakeBleServiceBase {
  _ProbeBle() : super(connectedFlag: false);

  final StreamController<List<ScannedDevice>> _scanResults =
      StreamController<List<ScannedDevice>>.broadcast();

  int _rx = 0;
  bool _closed = false;

  final List<List<int>> writes = <List<int>>[];
  final DeviceCrypto ecdhDevice = DeviceCrypto();

  String infoSerialNumber = '';
  bool deviceRecording = false;
  bool answerDeviceInfo = true;
  bool suppressDeviceInfo = false;
  Completer<void>? deviceInfoGate;
  Completer<void>? connectGate;
  bool failConnect = false;
  bool answerListRequests = true;

  int connectCalls = 0;
  int disconnectCalls = 0;
  String? connectedId;
  int getInfoWrites = 0;

  @override
  Stream<List<ScannedDevice>> get scanResults => _scanResults.stream;

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnecting => false;

  @override
  int get rxSeq => _rx;

  @override
  Future<bool> isD3200ConnectedToSystem(String remoteId) async => false;

  @override
  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {
    connectCalls++;
    connectedId = remoteId;
    final gate = connectGate;
    if (gate != null && !gate.isCompleted) await gate.future;
    if (failConnect) throw StateError('unreachable recorder');
    connectedFlag = true;
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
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
    if (_closed) return;
    writes.add(List<int>.from(frame));
    final type = frame.length >= 7 ? frame[5] & 0xFF : -1;
    final id = frame.length >= 7 ? frame[6] & 0xFF : -1;
    if (type == 0x2E && id == 0x01) {
      final devicePublic = ecdhDevice.ensureKeyPair();
      final appPublicKey = Uint8List.fromList(frame.sublist(9, 74));
      final shared = ecdhDevice.computeEcdhShared(appPublicKey);
      if (shared == null) throw StateError('bad ECDH key');
      final raw = Uint8List(106);
      raw.setRange(9, 74, devicePublic);
      raw.setRange(74, 106, shared);
      scheduleMicrotask(() {
        if (_closed || packetController.isClosed) return;
        _emit(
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
    if (type == RxCmd.deviceInfoType && id == RxCmd.deviceInfoId) {
      getInfoWrites++;
      if (suppressDeviceInfo || !answerDeviceInfo) return;
      unawaited(() async {
        final gate = deviceInfoGate;
        if (gate != null && !gate.isCompleted) await gate.future;
        await Future<void>.delayed(Duration.zero);
        if (_closed || packetController.isClosed || !connectedFlag) return;
        emitDeviceInfo();
      }());
      return;
    }
    if (type == RxCmd.audioType && id == RxCmd.audioControlId) return;
    if (type == RxCmd.transportTypeAlt && id == RxCmd.fileListId) {
      if (!answerListRequests) return;
      Timer.run(() {
        if (_closed || packetController.isClosed) return;
        emitEmptyListPage(alternate: true);
      });
      return;
    }
    if (type == RxCmd.transportType && id == RxCmd.fileListId) {
      if (!answerListRequests) return;
      Timer.run(() {
        if (_closed || packetController.isClosed) return;
        emitEmptyListPage(alternate: false);
      });
      return;
    }
  }

  void emitScan(List<ScannedDevice> devices) {
    if (_closed || _scanResults.isClosed) return;
    _scanResults.add(devices);
  }

  void emitDeviceInfo() {
    _emit(
      DecodedPacket(
        raw: _deviceInfoRaw(
          serialNumber: infoSerialNumber,
          recording: deviceRecording,
        ),
        statusByte: 1,
        cmdType: RxCmd.deviceInfoType,
        cmdId: RxCmd.deviceInfoId,
        payload: Uint8List(0),
      ),
    );
  }

  void emitEmptyListPage({bool alternate = true}) {
    final data = ByteData(2 + 8);
    data.setUint16(0, 0, Endian.little);
    data.setUint32(2, 0, Endian.little);
    data.setUint32(6, 0, Endian.little);
    _emit(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: alternate ? RxCmd.transportTypeAlt : RxCmd.transportType,
        cmdId: RxCmd.fileListId,
        payload: data.buffer.asUint8List(),
      ),
    );
  }

  void _emit(DecodedPacket packet) {
    if (_closed || packetController.isClosed) return;
    packetController.add(packet.withRxSeq(++_rx));
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await packetController.close();
    await connectionController.close();
    if (!_scanResults.isClosed) await _scanResults.close();
  }
}
