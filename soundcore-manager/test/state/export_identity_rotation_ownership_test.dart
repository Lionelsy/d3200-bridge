// In-session same-MAC CoreBluetooth UUID rotation and recording ownership.
//
// Recording ownership is keyed by the recorder's canonical identity
// (`mac:<normalised MAC>`). A historical provenance record written under a
// pre-fix raw peripheral UUID (`uuid-old`) is migrated when the same physical
// recorder reappears under a new UUID (`uuid-new`) on a serial-verified
// connect; a record that belongs to another MAC is never claimed or rewritten
// by that rotation.
//
// Every file lives under a per-suite temporary app root; the fake BLE has no
// platform channel, device or network.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:anker_recorder/state/wifi_export_outcome.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

const String _macAddress = '00:7F:1D:3E:5B:97';
const String _canonicalOwner = 'mac:00:7f:1d:3e:5b:97';
const String _oldId = 'uuid-old';
const String _newId = 'uuid-new';
const String _otherOwner = 'mac:11:22:33:44:55:66';

late AppTestRoot _root;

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

int _fileIdSeed = 0;

/// A file id well after "now" so timestamp-shaped gates accept it.
int _nextFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 4000 + _fileIdSeed++;
}

/// Writes an exact 160 B `.opus` (one 20 ms frame) for [fileId].
String _writeExactOpus(int fileId, {int fill = 0x11}) {
  final dir = _root.exportsDir..createSync(recursive: true);
  final path = p.join(dir.path, '$fileId.opus');
  File(path).writeAsBytesSync(List<int>.filled(160, fill), flush: true);
  return path;
}

ExportProvenanceRecord _seedRecord(
  ExportProvenanceIndex index, {
  required String path,
  required String deviceId,
}) {
  final fingerprint = LocalFileFingerprint.capture(path, expectedLength: 160);
  if (fingerprint == null) {
    throw StateError('seeded file could not be fingerprinted: $path');
  }
  return index.recordVerified(
    path: path,
    role: ExportFileRole.opus,
    origin: ExportOrigin.wifi,
    identity: index.allocateIdentity(),
    sourceVersion: 1,
    sourceBytes: 160,
    deviceId: deviceId,
    bytes: 160,
    modifiedUs: fingerprint.modifiedUs,
    changedUs: fingerprint.changedUs,
    sampleDigest: fingerprint.sampleDigest,
  );
}

class _FakeBle extends FakeBleServiceBase {
  _FakeBle() : super(connectedFlag: false);

  final DeviceCrypto _ecdhDevice = DeviceCrypto();

  @override
  bool get isConnecting => false;

  @override
  Future<bool> isD3200ConnectedToSystem(String remoteId) async => false;

  @override
  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {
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
    if (frame.length >= 9 &&
        (frame[5] & 0xFF) == RxCmd.encryptType &&
        (frame[6] & 0xFF) == RxCmd.encryptHandshakeId) {
      final devicePublic = _ecdhDevice.ensureKeyPair();
      final appPublicKey = Uint8List.fromList(frame.sublist(9, 74));
      final shared = _ecdhDevice.computeEcdhShared(appPublicKey);
      if (shared == null) throw StateError('bad ECDH key');
      final raw = Uint8List(106);
      raw.setRange(9, 74, devicePublic);
      raw.setRange(74, 106, shared);
      scheduleMicrotask(() {
        if (packetController.isClosed) return;
        packetController.add(
          DecodedPacket(
            raw: raw,
            statusByte: 1,
            cmdType: RxCmd.encryptType,
            cmdId: RxCmd.encryptHandshakeId,
            payload: Uint8List(0),
          ),
        );
      });
    }
  }

  Future<void> close() async {
    if (!packetController.isClosed) await packetController.close();
    if (!connectionController.isClosed) await connectionController.close();
  }

  @override
  Future<void> dispose() => close();
}

class _RotationHarness {
  _RotationHarness({
    required this.ble,
    required this.index,
    required this.controller,
  });

  final _FakeBle ble;
  final ExportProvenanceIndex index;
  final RecorderController controller;

  Future<void> close() async {
    try {
      await controller.devicePersistenceIdle.timeout(
        const Duration(seconds: 2),
      );
    } catch (_) {}
    controller.dispose();
    await ble.close();
  }
}

Future<_RotationHarness> _startController() async {
  final ble = _FakeBle();
  final index = ExportProvenanceIndex(
    enabled: true,
    debugFile: File(
      p.join(_root.root.path, AppPaths.appDirName, 'export_provenance.json'),
    ),
  );
  final controller = RecorderController(
    loadPersistedState: false,
    ble: ble,
    exportProvenance: index,
    audioProfileSink: (_) async {},
    persistedDeviceLoader: () async =>
        (bound: false, device: _oldDevice, info: null),
  );
  await _until(
    () => controller.activeDevice?.id == _oldId,
    reason: 'persisted device installed',
  );
  await controller.settleOwnershipMigrationsForTesting();
  await _until(() => index.isLoaded, reason: 'provenance index loaded');
  await _drainStores();
  return _RotationHarness(ble: ble, index: index, controller: controller);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_export_rotation_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await _drainStores();
    final exported = _root.exportsDir;
    if (await exported.exists()) await exported.delete(recursive: true);
    final provenance = File(
      p.join(_root.root.path, AppPaths.appDirName, 'export_provenance.json'),
    );
    for (final suffix in const ['', '.bak', '.tmp', '.corrupt']) {
      final file = File('${provenance.path}$suffix');
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
    try {
      if (await _root.settingsFile.exists()) await _root.settingsFile.delete();
    } catch (_) {}
  });

  tearDown(() async {
    await _drainStores();
  });

  test('an in-session same-MAC rotation migrates the old-UUID record and owns '
      'the file on memory and disk paths', () async {
    final h = await _startController();
    try {
      final index = h.index;
      final c = h.controller;

      // Seeded AFTER the startup settle, so only the in-session rotation
      // trigger can move it: a no-op startup migration cannot mask a missing
      // in-session trigger.
      final id = _nextFileId();
      final entry = OfflineFileEntry(fileId: id, sizeBytes: 20);
      final path = _writeExactOpus(id);
      _seedRecord(index, path: path, deviceId: _oldId);
      c
        ..exportedPaths = [path]
        ..localPathsByFileId[id] = path
        ..files = [entry];

      // The persisted device carries the MAC, so the canonical owner is
      // already mac:<M> while the seeded historical record is uuid-old.
      expect(index.recordFor(path)?.deviceId, _oldId);
      expect(
        c.localCopyView().statusFor(id),
        isNot(LocalCopyStatus.exact),
        reason:
            'a record of the old raw UUID is not owned once the unit is '
            'identified by its MAC',
      );
      expect(c.hasLocalExportCopyFresh(id), isFalse);
      expect(
        await c.localExportCopyProblemForTesting(entry, path),
        WifiExportFileStatus.ownershipUnconfirmed,
        reason: 'byte-exact bytes owned by uuid-old, not by mac:<M>',
      );

      // Real in-session trigger: connect to the same MAC under a new UUID.
      unawaited(c.connect(_rotatedDevice));
      await _until(() => c.connected, reason: 'rotated unit connected');
      await c.settleOwnershipMigrationsForTesting();
      await ExportProvenanceIndex.debugDrainPendingWrites();

      expect(
        index.recordFor(path)?.deviceId,
        _canonicalOwner,
        reason: 'the old-UUID record moves to the canonical MAC owner',
      );
      expect(c.localCopyView().statusFor(id), LocalCopyStatus.exact);
      expect(c.hasLocalExportCopy(id), isTrue);
      expect(c.hasLocalExportCopyFresh(id), isTrue);
      expect(
        await c.localExportCopyProblemForTesting(entry, path),
        isNull,
        reason: 'the migrated record matches the bytes on disk',
      );

      // Clearing the cached facts forces a fresh disk read; the earlier
      // not-owned verdict must not pin the migrated record.
      c.invalidateLocalFileFactsForTesting();
      expect(c.localCopyView().statusFor(id), LocalCopyStatus.exact);
      expect(c.hasLocalExportCopyFresh(id), isTrue);
      expect(await c.localExportCopyProblemForTesting(entry, path), isNull);
    } finally {
      await h.close();
      await _drainStores();
    }
  });

  test(
    'a different-MAC device record stays unowned after the rotation',
    () async {
      final h = await _startController();
      try {
        final index = h.index;
        final c = h.controller;

        final ownId = _nextFileId();
        final ownEntry = OfflineFileEntry(fileId: ownId, sizeBytes: 20);
        final ownPath = _writeExactOpus(ownId);
        _seedRecord(index, path: ownPath, deviceId: _oldId);

        final otherId = _nextFileId();
        final otherEntry = OfflineFileEntry(fileId: otherId, sizeBytes: 20);
        final otherPath = _writeExactOpus(otherId, fill: 0x22);
        _seedRecord(index, path: otherPath, deviceId: _otherOwner);

        c
          ..exportedPaths = [ownPath, otherPath]
          ..localPathsByFileId[ownId] = ownPath
          ..localPathsByFileId[otherId] = otherPath
          ..files = [ownEntry, otherEntry];

        unawaited(c.connect(_rotatedDevice));
        await _until(() => c.connected, reason: 'rotated unit connected');
        await c.settleOwnershipMigrationsForTesting();
        await ExportProvenanceIndex.debugDrainPendingWrites();

        expect(
          c.localCopyView().statusFor(otherId),
          isNot(LocalCopyStatus.exact),
          reason: "another MAC recorder's record is never this recorder's copy",
        );
        expect(
          await c.localExportCopyProblemForTesting(otherEntry, otherPath),
          WifiExportFileStatus.ownershipUnconfirmed,
          reason: 'the file is byte-exact but belongs to another recorder',
        );
        expect(
          index.recordFor(otherPath)?.deviceId,
          _otherOwner,
          reason: "a rotation never rewrites another MAC recorder's record",
        );
      } finally {
        await h.close();
        await _drainStores();
      }
    },
  );
}
