// Residue under an unrelated old raw id is never merged into the canonical
// ownership key.
//
// Pre-fix provenance records, take-journal rows and Wi-Fi journal entries that
// were written under some *other* raw CoreBluetooth UUID (not the raw id of a
// known MAC-carrying device at a verified migration trigger) are residue: they
// keep their old owner, never own the file for the current recorder, keep
// single-known-device legacy adoption fail-closed, fail closed on a take
// serial mismatch and are not resumable. A new export still publishes under
// the canonical `mac:<normalized>` owner with a fresh identity.
//
// Everything here is offline: a fake BLE service and a fake file pull stand in
// for the transport; all files live under an isolated test root.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:anker_recorder/state/wifi_export_outcome.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

const String _oldId = 'uuid-old';
const String _olderId = 'uuid-older';
const String _macUpper = '00:7F:1D:3E:5B:97';
const String _macOwner = 'mac:00:7f:1d:3e:5b:97';

late AppTestRoot _root;
final List<RecorderController> _controllers = <RecorderController>[];
final List<_ResidueBle> _bles = <_ResidueBle>[];
final List<ExportProvenanceIndex> _indexes = <ExportProvenanceIndex>[];
final List<TakeIdentityStore> _stores = <TakeIdentityStore>[];

Directory _appDir() => Directory(p.join(_root.root.path, AppPaths.appDirName));

File get _provenanceFile =>
    File(p.join(_appDir().path, 'export_provenance.json'));

File get _takeFile => File(p.join(_appDir().path, 'take_identity.json'));

File get _journalFile =>
    File(p.join(_appDir().path, WifiExportJournalStore.fileName));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_identity_residue_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await _tearDownScenario();
  });

  tearDown(() async {
    await _tearDownScenario();
  });

  test('records under an unrelated old raw id are not migrated and never own the file', () async {
    final residueId = _newFileId();
    final residuePath = _writeLocalOpus(residueId, fill: 0x41);
    const residueToken = 190201;
    final journalId = _newFileId();

    final index = _newIndex();
    await index.load();
    _recordFile(index, residuePath, identity: 3, deviceId: _olderId);
    await index.flush();
    final store = _newStore();
    await store.load();
    store.record(
      _takeRow(
        token: residueToken,
        fileId: residueId,
        deviceSerial: _olderId,
        phase: TakePhase.paused,
      ),
    );
    await store.flush();
    await _seedJournal(fileId: journalId, deviceId: _olderId);

    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      store: store,
      persistedDeviceLoader: () async =>
          (bound: false, device: _device(_oldId, mac: _macUpper), info: null),
    );
    await _until(
      () => c.activeDevice?.id == _oldId,
      reason: 'persisted device installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await TakeIdentityStore.debugDrainPendingWrites();

    expect(
      index.recordFor(residuePath)?.deviceId,
      _olderId,
      reason: 'a record under an unrelated old raw id is never migrated',
    );
    expect(_provenanceOwnerOnDisk(residuePath), _olderId);
    expect(store.identityForToken(residueToken)?.deviceSerial, _olderId);
    expect(_journalOwnerOnDisk(), _olderId);

    final entry = OfflineFileEntry(
      fileId: residueId,
      sizeBytes: OfflineFileEntry.listUnitsPerFrame,
    );
    c.files = [entry];
    c.exportedPaths = [residuePath];
    c.localPathsByFileId[residueId] = residuePath;
    expect(
      c.localCopyView().statusFor(residueId),
      isNot(LocalCopyStatus.exact),
      reason: 'the residue record never owns the file',
    );

    final otherId = _newFileId();
    c.autoDeleteDeviceRecordings = true;
    c.seedPendingDeviceDeleteForTesting(
      fileId: otherId,
      opusPath: _root.exportPath(otherId),
      deleteWritten: true,
    );
    final pendingBefore = c.pendingDeviceDeleteIds;
    expect(pendingBefore, <int>[otherId]);

    expect(
      await c.localExportCopyProblemForTesting(entry, residuePath),
      WifiExportFileStatus.ownershipUnconfirmed,
      reason:
          'the residue file is ownership-unconfirmed for the current device',
    );
    expect(
      c.localPathFor(residueId),
      residuePath,
      reason: 'the residue file stays listed and playable',
    );
    expect(c.exportedPaths, contains(residuePath));
    expect(c.hasLocalExportCopy(residueId), isFalse);
    expect(
      c.pendingDeviceDeleteIds,
      pendingBefore,
      reason: 'the residue record is never delete evidence',
    );
    expect(c.pendingDeviceDeleteIds, isNot(contains(residueId)));
  });

  test(
    'a residue id keeps single-known-device legacy adoption fail-closed',
    () async {
      final ownId = _newFileId();
      final ownPath = _writeLocalOpus(ownId, fill: 0x42);
      final residueId = _newFileId();
      final residuePath = _writeLocalOpus(residueId, fill: 0x43);
      const residueToken = 190211;
      final journalId = _newFileId();

      final index = _newIndex();
      await index.load();
      _recordFile(index, ownPath, identity: 1, deviceId: _oldId);
      _recordFile(index, residuePath, identity: 2, deviceId: _olderId);
      await index.flush();
      final store = _newStore();
      await store.load();
      store.record(
        _takeRow(
          token: residueToken,
          fileId: residueId,
          deviceSerial: _olderId,
        ),
      );
      await store.flush();
      await _seedJournal(fileId: journalId, deviceId: _olderId);

      final ble = _newBle();
      final c = _controller(
        ble: ble,
        index: index,
        store: store,
        persistedDeviceLoader: () async =>
            (bound: false, device: _device(_oldId, mac: _macUpper), info: null),
      );
      await _until(
        () => c.activeDevice?.id == _oldId,
        reason: 'persisted device installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await TakeIdentityStore.debugDrainPendingWrites();

      final legacyId = _newFileId();
      final legacyPath = _writeLocalOpus(legacyId, fill: 0x44);
      final ownEntry = OfflineFileEntry(
        fileId: ownId,
        sizeBytes: OfflineFileEntry.listUnitsPerFrame,
      );
      final residueEntry = OfflineFileEntry(
        fileId: residueId,
        sizeBytes: OfflineFileEntry.listUnitsPerFrame,
      );
      final legacyEntry = OfflineFileEntry(
        fileId: legacyId,
        sizeBytes: OfflineFileEntry.listUnitsPerFrame,
      );
      c.files = [ownEntry, residueEntry, legacyEntry];
      c.exportedPaths = [ownPath, residuePath, legacyPath];
      c.localPathsByFileId[ownId] = ownPath;
      c.localPathsByFileId[residueId] = residuePath;
      c.localPathsByFileId[legacyId] = legacyPath;

      expect(
        c.localCopyView().statusFor(legacyId),
        isNot(LocalCopyStatus.exact),
        reason: 'an unrecorded file is not owned while a residue id is known',
      );
      expect(
        await c.localExportCopyProblemForTesting(legacyEntry, legacyPath),
        WifiExportFileStatus.ownershipUnconfirmed,
        reason: 'a residue known device id keeps single-known-device legacy adoption fail-closed',
      );

      // The known unit own record migrated at startup, so the known id set is
      // exactly the canonical owner plus the residue id.
      expect(
        _provenanceOwnerOnDisk(ownPath),
        _macOwner,
        reason: 'the known unit own record migrates to the canonical owner',
      );
      expect(index.recordFor(ownPath)?.deviceId, _macOwner);
      expect(c.localCopyView().statusFor(ownId), LocalCopyStatus.exact);
      expect(index.recordFor(residuePath)?.deviceId, _olderId);
      expect(index.knownDeviceIds, containsAll(<String>[_macOwner, _olderId]));
      expect(index.knownDeviceIds, isNot(contains(_oldId)));
    },
  );

  test('a new export records the file under the canonical owner', () async {
    final residueId = _newFileId();
    final residuePath = _writeLocalOpus(residueId, fill: 0x45);
    const residueIdentity = 3;
    const residueToken = 190221;
    final journalId = _newFileId();

    final index = _newIndex();
    await index.load();
    _recordFile(
      index,
      residuePath,
      identity: residueIdentity,
      deviceId: _olderId,
    );
    await index.flush();
    final store = _newStore();
    await store.load();
    store.record(
      _takeRow(token: residueToken, fileId: residueId, deviceSerial: _olderId),
    );
    await store.flush();
    await _seedJournal(fileId: journalId, deviceId: _olderId);

    final newId = _newFileId();
    final newPath = _root.exportPath(newId);
    final pull = _FakePull(
      onPull: (file) async {
        await _root.exportsDir.create(recursive: true);
        File(newPath)
            .writeAsBytesSync(List<int>.filled(160, 0x46), flush: true);
        return newPath;
      },
    );
    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      store: store,
      blePull: pull,
      persistedDeviceLoader: () async =>
          (bound: false, device: _device(_oldId, mac: _macUpper), info: null),
    );
    await _until(
      () => c.activeDevice?.id == _oldId,
      reason: 'persisted device installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    await ExportProvenanceIndex.debugDrainPendingWrites();

    ble.connectedFlag = true;
    c
      ..connected = true
      ..encryptReady = true
      ..phase = AppPhase.ready;
    final entry = OfflineFileEntry(
      fileId: newId,
      sizeBytes: OfflineFileEntry.listUnitsPerFrame,
    );
    c.files = [entry];
    await c.downloadFileOverBle(entry);
    await ExportProvenanceIndex.debugDrainPendingWrites();

    expect(
      c.localPathFor(newId),
      newPath,
      reason: 'the new export is registered locally',
    );
    expect(
      index.recordFor(newPath)?.deviceId,
      _macOwner,
      reason: 'a new export records the file under the canonical owner',
    );
    expect(_provenanceOwnerOnDisk(newPath), _macOwner);
    expect(
      index.recordFor(newPath)!.identity,
      greaterThan(residueIdentity),
      reason: 'the new export gets a fresh identity',
    );
    expect(
      index.recordFor(residuePath)?.deviceId,
      _olderId,
      reason: 'the old residue record is untouched',
    );
    expect(_provenanceOwnerOnDisk(residuePath), _olderId);
    expect(store.identityForToken(residueToken)?.deviceSerial, _olderId);
    expect(_journalOwnerOnDisk(), _olderId);
  });

  test(
    'residue take rows fail closed and the residue journal is not resumable',
    () async {
      final fileIdOld = _newFileId();
      final fileIdOlder = _newFileId();
      const tokenOld = 190231;
      const tokenOlder = 190232;
      final journalId = _newFileId();
      final residueId = _newFileId();
      final residuePath = _writeLocalOpus(residueId, fill: 0x47);

      final index = _newIndex();
      await index.load();
      _recordFile(index, residuePath, identity: 1, deviceId: _olderId);
      await index.flush();
      final store = _newStore();
      await store.load();
      store.record(
        _takeRow(
          token: tokenOld,
          fileId: fileIdOld,
          deviceSerial: _oldId,
          phase: TakePhase.paused,
        ),
      );
      store.record(
        _takeRow(
          token: tokenOlder,
          fileId: fileIdOlder,
          deviceSerial: _olderId,
          phase: TakePhase.paused,
        ),
      );
      await store.flush();
      await _seedJournal(fileId: journalId, deviceId: _olderId);

      final ble = _newBle();
      final c = _controller(
        ble: ble,
        index: index,
        store: store,
        persistedDeviceLoader: () async =>
            (bound: false, device: _device(_oldId, mac: _macUpper), info: null),
      );
      await _until(
        () => c.activeDevice?.id == _oldId,
        reason: 'persisted device installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await TakeIdentityStore.debugDrainPendingWrites();

      expect(
        store.identityForToken(tokenOld)?.deviceSerial,
        _macOwner,
        reason: 'the known raw-id take row migrates to the canonical owner',
      );
      expect(_takeSerialOnDisk(tokenOld), _macOwner);
      expect(
        store.identityForToken(tokenOlder)?.deviceSerial,
        _olderId,
        reason: 'a residue take row keeps its unknown serial and fails closed',
      );
      expect(_takeSerialOnDisk(tokenOlder), _olderId);
      expect(
        _journalOwnerOnDisk(),
        _olderId,
        reason: 'the residue journal is not rebound',
      );
      expect(index.recordFor(residuePath)?.deviceId, _olderId);
      expect(
        await _pendingBatchFor(_macOwner),
        isNull,
        reason: 'the residue journal is not resumable for the canonical owner',
      );
    },
  );
}

// ── helpers ──────────────────────────────────────────────────────────────

int _fileIdCounter = 0;

/// A file id well after "now" so timestamp-shaped gates accept it.
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 3000 + _fileIdCounter++;
}

ScannedDevice _device(String id, {String? mac, bool bound = false}) =>
    ScannedDevice(
      id: id,
      name: 'soundcore Work',
      rssi: -40,
      macAddress: mac,
      productCode: 'D3200',
      isBoundAdvertised: bound,
      isD3200: true,
    );

_ResidueBle _newBle() {
  final ble = _ResidueBle();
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
  required _ResidueBle ble,
  required ExportProvenanceIndex index,
  TakeIdentityStore? store,
  BleFilePull? blePull,
  required PersistedDeviceLoader persistedDeviceLoader,
}) {
  final wifi = WifiExportService(
    blePackets: ble.packets,
    bleWrite: (_) async {},
    journal: WifiExportJournalStore(),
    fileDoneGrace: Duration.zero,
  );
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    blePull: blePull,
    wifi: wifi,
    exportProvenance: index,
    takeIdentityStore: store,
    audioProfileSink: (_) async {},
    persistedDeviceLoader: persistedDeviceLoader,
    deviceStartProbeTimeout: const Duration(milliseconds: 60),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
  );
  c.autoRealtime = false;
  _controllers.add(c);
  return c;
}

Future<void> _tearDownScenario() async {
  for (final c in List<RecorderController>.of(_controllers)) {
    _controllers.remove(c);
    try {
      c.dispose();
    } catch (_) {}
  }
  await _pump();
  await ExportProvenanceIndex.debugDrainPendingWrites();
  await TakeIdentityStore.debugDrainPendingWrites();
  for (final ble in List<_ResidueBle>.of(_bles)) {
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

/// Writes one 160-byte payload frame to `<exports>/<fileId>.opus`.
String _writeLocalOpus(int fileId, {int fill = 0x11}) {
  final dir = _root.exportsDir..createSync(recursive: true);
  final path = p.join(dir.path, '$fileId.opus');
  File(path).writeAsBytesSync(
    List<int>.filled(OfflineFileEntry.payloadBytesPerFrame, fill),
    flush: true,
  );
  return path;
}

/// Records [path] in [index] with the fingerprint of the bytes on disk.
ExportProvenanceRecord _recordFile(
  ExportProvenanceIndex index,
  String path, {
  required int identity,
  required String? deviceId,
}) {
  final length = File(path).lengthSync();
  final fp = LocalFileFingerprint.capture(path, expectedLength: length);
  if (fp == null) fail('could not fingerprint $path');
  return index.recordVerified(
    path: path,
    role: ExportFileRole.opus,
    origin: ExportOrigin.ble,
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

Future<WifiExportPlan?> _pendingBatchFor(String owner) async {
  final probe = WifiExportService(
    blePackets: const Stream<DecodedPacket>.empty(),
    bleWrite: (_) async {},
    journal: WifiExportJournalStore(),
    fileDoneGrace: Duration.zero,
  );
  try {
    probe.deviceId = owner;
    return await probe.pendingBatch();
  } finally {
    await probe.dispose();
  }
}

Map<String, Object?>? _readJson(File file) {
  try {
    if (!file.existsSync()) return null;
    final decoded = jsonDecode(file.readAsStringSync());
    if (decoded is Map) return decoded.cast<String, Object?>();
  } catch (_) {}
  return null;
}

Map<String, Object?>? _provenanceRecordOnDisk(String path) {
  final doc = _readJson(_provenanceFile);
  final records = doc?['records'];
  if (records is! List) return null;
  final wanted = p.normalize(p.absolute(path));
  for (final entry in records) {
    if (entry is! Map) continue;
    final raw = entry['path'];
    if (raw is String && p.normalize(p.absolute(raw)) == wanted) {
      return entry.cast<String, Object?>();
    }
  }
  return null;
}

String? _provenanceOwnerOnDisk(String path) =>
    _provenanceRecordOnDisk(path)?['deviceId'] as String?;

String? _takeSerialOnDisk(int token) {
  final doc = _readJson(_takeFile);
  final takes = doc?['takes'];
  if (takes is! List) return null;
  for (final entry in takes) {
    if (entry is! Map) continue;
    if (entry['token'] == token) return entry['deviceSerial'] as String?;
  }
  return null;
}

String? _journalOwnerOnDisk() =>
    _readJson(_journalFile)?['deviceId'] as String?;

// ── fakes ────────────────────────────────────────────────────────────────

/// Minimal `BleService` stand-in for the residue scenarios: no scan, no
/// device; the connected flag is set directly by each test.
class _ResidueBle extends FakeBleServiceBase {
  _ResidueBle() : super(connectedFlag: false);

  bool _closed = false;

  @override
  Stream<List<ScannedDevice>> get scanResults =>
      const Stream<List<ScannedDevice>>.empty();

  @override
  Stream<String> get logs => const Stream.empty();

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
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await packetController.close();
    await connectionController.close();
  }
}

/// A `BleFilePull` whose pull writes the staged file itself and returns the
/// final path, like the test seam the controller already supports.
class _FakePull extends BleFilePull {
  _FakePull({required this.onPull})
    : super(
        packets: const Stream<DecodedPacket>.empty(),
        write: (_) async {},
        crypto: DeviceCrypto(),
      );

  final Future<String> Function(OfflineFileEntry file) onPull;

  @override
  Future<String> pullFile(
    OfflineFileEntry file, {
    Duration timeout = const Duration(seconds: 90),
    void Function(int received, int expected)? onProgress,
    void Function()? onTransportStart,
    bool Function()? stillValid,
  }) async {
    onTransportStart?.call();
    final path = await onPull(file);
    onProgress?.call(file.payloadBytes, file.payloadBytes);
    return path;
  }

  @override
  void cancel() {}
}
