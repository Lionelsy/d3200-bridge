// Adversarial tests for the in-memory raw-id to MAC mapping.
//
// A same-MAC advertisement that fails the saved serial check must not merge
// the peripheral's rows into the saved recorder, and a MAC change reported on
// the same raw id must not move the previous key's rows or let its pending
// delete candidate act on the new key.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/export_catalog.dart';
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

const String _macA = '00:7F:1D:3E:5B:97';
const String _macAOwner = 'mac:00:7f:1d:3e:5b:97';
const String _macB = '11:22:33:44:55:66';
const String _macBOwner = 'mac:11:22:33:44:55:66';

late AppTestRoot _root;
final List<RecorderController> _controllers = <RecorderController>[];
final List<_MacBle> _bles = <_MacBle>[];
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
    _root = await installAppTestRoot('anker_remembered_mac_');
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

  test(
    'a rejected same-MAC peripheral with another serial neither merges its '
    'rows into the saved recorder nor changes the persisted device',
    () async {
      final aPath = _writeOpus(_newFileId(), fill: 0x61);
      final xPath = _writeOpus(_newFileId(), fill: 0x62);
      final index = _newIndex();
      await index.load();
      _recordFile(index, aPath, identity: 1, deviceId: 'raw-a');
      _recordFile(index, xPath, identity: 2, deviceId: 'raw-x');
      await index.flush();
      final store = _newStore();
      await store.load();
      store.record(
        _takeRow(token: 193001, fileId: _fileIdOf(aPath), serial: 'raw-a'),
      );
      store.record(
        _takeRow(token: 193002, fileId: _fileIdOf(xPath), serial: 'raw-x'),
      );
      await store.flush();
      await _seedJournal(fileId: _newFileId(), deviceId: 'raw-x');

      final xRecordBefore = _provRecordOnDisk(xPath);
      final xTakeBefore = _takeOnDisk(193002);
      final journalBefore = _journalFile.readAsBytesSync();

      final ble = _newBle()..infoSerialNumber = 'sn-imposter-0002';
      final saved = _device('raw-a', mac: _macA, bound: true);
      final c = _controller(
        ble: ble,
        index: index,
        store: store,
        persistedDeviceLoader: () async => (
          bound: true,
          device: saved,
          info: DeviceInfoModel(
            serialNumber: 'sn-own-0001',
            firmwareVersion: '01.23',
            battery: 50,
          ),
        ),
      );
      await _until(
        () => c.bound && c.lastKnownDevice?.id == 'raw-a',
        reason: 'saved recorder installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      await _drain();

      expect(_provRecordOnDisk(aPath)?['deviceId'], _macAOwner);
      expect(_provRecordOnDisk(xPath), equals(xRecordBefore));

      // The peripheral advertises the same MAC under another raw id and
      // carries a different serial number.
      ble.emitScan(<ScannedDevice>[_device('raw-x', mac: _macA, bound: true)]);
      await _until(
        () => ble.disconnectCalls >= 1 && ble.getInfoWrites >= 1,
        reason:
            'the serial check rejected the peripheral and tore the link down',
      );
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await _pump();
      await c.settleOwnershipMigrationsForTesting();
      await _drain();

      expect(c.connected, isFalse);
      expect(c.lastKnownDevice?.id, 'raw-a');
      expect(c.activeDevice?.id, 'raw-a');
      expect(
        _provRecordOnDisk(xPath),
        equals(xRecordBefore),
        reason: 'the rejected peripheral rows are never merged into MAC A',
      );
      expect(_takeOnDisk(193002), equals(xTakeBefore));
      expect(_journalFile.readAsBytesSync(), equals(journalBefore));
      expect(_provRecordOnDisk(aPath)?['deviceId'], _macAOwner);
      expect(
        ble.writes.where((f) => f.length >= 7 && f[5] == 0x1A && f[6] == 0x10),
        isEmpty,
      );

      // The persisted device stays the saved recorder, not the rejected ad.
      final persisted = await DeviceStore.load();
      expect(persisted.device?.id, 'raw-a');
      expect(persisted.device?.macAddress?.toUpperCase(), _macA);
      expect(persisted.info?.serialNumber, 'sn-own-0001');
      await _dropController(c);

      // A fresh controller started from the persisted store migrates nothing
      // under the rejected raw id.
      final ble2 = _newBle();
      final c2 = _controller(
        ble: ble2,
        index: index,
        store: store,
        persistedDeviceLoader: DeviceStore.load,
      );
      await _until(
        () => c2.lastKnownDevice?.id == 'raw-a',
        reason: 'saved recorder reloaded',
      );
      await c2.settleOwnershipMigrationsForTesting();
      await _drain();
      expect(_provRecordOnDisk(xPath), equals(xRecordBefore));
      expect(_journalFile.readAsBytesSync(), equals(journalBefore));
      expect(index.debugValidateDerivedState, returnsNormally);
      expect(index.knownDeviceIds, isNot(contains('raw-a')));
    },
  );

  test('a MAC change reported on the same raw id keeps the old key rows and '
      'never lets its delete candidate act on the new key', () async {
    final aPath = _writeOpus(_newFileId(), fill: 0x71);
    final bPath = _writeOpus(_newFileId(), fill: 0x72);
    final fileId = _newFileId();
    final candidatePath = _writeOpus(fileId, frames: 3);
    final index = _newIndex();
    await index.load();
    _recordFile(index, aPath, identity: 1, deviceId: 'raw-x');
    _recordFile(index, bPath, identity: 2, deviceId: _macBOwner);
    _recordFile(index, candidatePath, identity: 3, deviceId: _macAOwner);
    await index.flush();

    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      persistedDeviceLoader: () async => (
        bound: true,
        device: _device('raw-x', mac: _macA, bound: true),
        info: null,
      ),
    );
    await _until(
      () => c.lastKnownDevice?.id == 'raw-x',
      reason: 'saved recorder installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    await _drain();
    expect(_provRecordOnDisk(aPath)?['deviceId'], _macAOwner);
    final aRecordBefore = _provRecordOnDisk(aPath);
    final bRecordBefore = _provRecordOnDisk(bPath);

    final entryA = _entry(_fileIdOf(aPath));
    final entryB = _entry(_fileIdOf(bPath));
    c
      ..files = [entryA, entryB]
      ..exportedPaths = [aPath, bPath]
      ..localPathsByFileId[_fileIdOf(aPath)] = aPath
      ..localPathsByFileId[_fileIdOf(bPath)] = bPath
      ..seedPendingDeviceDeleteForTesting(
        fileId: fileId,
        opusPath: candidatePath,
        deviceId: _macAOwner,
        bytesReceived: 480,
      );
    expect(c.pendingDeviceDeleteIds, <int>[fileId]);

    // The same raw id now reports the other recorder's MAC; the connected
    // device is then known as that MAC and lists the same file id.
    ble.setFiles(<int, int>{fileId: 60});
    ble.emitScan(<ScannedDevice>[_device('raw-x', mac: _macB, bound: true)]);
    await _until(
      () => c.connected && ble.connectCalls >= 1,
      timeout: const Duration(seconds: 12),
      reason: 'the re-advertised recorder connected',
    );
    await _until(
      () => !c.pendingDeviceDeleteIds.contains(fileId),
      timeout: const Duration(seconds: 8),
      reason: 'the old-key candidate settled',
    );
    await c.settleOwnershipMigrationsForTesting();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await _pump();

    expect(
      _provRecordOnDisk(aPath),
      equals(aRecordBefore),
      reason: 'the old MAC key rows are not migrated to the new MAC key',
    );
    expect(_provRecordOnDisk(bPath), equals(bRecordBefore));
    expect(
      ble.deleteCount(fileId),
      0,
      reason: 'the candidate of the old key never deletes on the new link',
    );
    expect(c.pendingDeviceDeleteIds, isNot(contains(fileId)));

    // Reads follow the new key only; the old key copy is not owned here.
    c.files = [entryA, entryB];
    expect(
      await c.localExportCopyProblemForTesting(entryA, aPath),
      WifiExportFileStatus.ownershipUnconfirmed,
    );
    expect(await c.localExportCopyProblemForTesting(entryB, bPath), isNull);
    expect(
      c.localCopyView().statusFor(_fileIdOf(bPath)),
      LocalCopyStatus.exact,
    );
    expect(
      c.localCopyView().statusFor(_fileIdOf(aPath)),
      isNot(LocalCopyStatus.exact),
    );
    expect(c.hasLocalExportCopyFresh(_fileIdOf(aPath)), isFalse);
    expect(c.hasLocalExportCopyFresh(_fileIdOf(bPath)), isTrue);
    expect(index.debugValidateDerivedState, returnsNormally);
    expect(index.knownDeviceIds, containsAll(<String>[_macAOwner, _macBOwner]));
  });
}

// ── helpers ──────────────────────────────────────────────────────────────

int _fileIdCounter = 0;

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 11000 + _fileIdCounter++;
}

int _fileIdOf(String path) => ExportCatalog.fileIdFromPath(path)!;

OfflineFileEntry _entry(int fileId, {int frames = 1}) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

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

_MacBle _newBle() {
  final ble = _MacBle();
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
  required _MacBle ble,
  required ExportProvenanceIndex index,
  TakeIdentityStore? store,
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
    wifi: wifi,
    exportProvenance: index,
    takeIdentityStore: store,
    audioProfileSink: (_) async {},
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    persistedDeviceLoader: persistedDeviceLoader,
    reconnectSerialVerifyTimeout: const Duration(seconds: 3),
    deviceStartProbeTimeout: const Duration(milliseconds: 60),
    deviceDeletePreStartWait: const Duration(milliseconds: 50),
    deviceDeleteFlushDelay: const Duration(milliseconds: 10),
    deviceDeleteRetryDelays: const [
      Duration(milliseconds: 40),
      Duration(milliseconds: 40),
    ],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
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
  for (final c in List<RecorderController>.of(_controllers)) {
    _controllers.remove(c);
    try {
      c.dispose();
    } catch (_) {}
  }
  await _pump();
  await ExportProvenanceIndex.debugDrainPendingWrites();
  await TakeIdentityStore.debugDrainPendingWrites();
  for (final ble in List<_MacBle>.of(_bles)) {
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
  try {
    final exports = _root.exportsDir;
    if (await exports.exists()) await exports.delete(recursive: true);
  } catch (_) {}
  try {
    if (_root.deviceFile.existsSync()) _root.deviceFile.deleteSync();
  } catch (_) {}
}

Future<void> _pump() async {
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<void> _drain() async {
  await _pump();
  await ExportProvenanceIndex.debugDrainPendingWrites();
  await TakeIdentityStore.debugDrainPendingWrites();
  await _pump();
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
  required String? serial,
}) {
  final at = DateTime.utc(2026, 1, 1, 12);
  return TakeIdentity(
    token: token,
    fileId: fileId,
    owner: TakeOwner.app,
    phase: TakePhase.finalized,
    startedAt: at,
    updatedAt: at,
    deviceSerial: serial,
  );
}

String _writeOpus(int fileId, {int fill = 0x11, int frames = 1}) {
  final dir = _root.exportsDir..createSync(recursive: true);
  final path = p.join(dir.path, '$fileId.opus');
  File(path).writeAsBytesSync(
    List<int>.filled(frames * OfflineFileEntry.payloadBytesPerFrame, fill),
    flush: true,
  );
  return path;
}

void _recordFile(
  ExportProvenanceIndex index,
  String path, {
  required int identity,
  required String? deviceId,
}) {
  final length = File(path).lengthSync();
  final fp = LocalFileFingerprint.capture(path, expectedLength: length);
  if (fp == null) fail('could not fingerprint $path');
  index.recordVerified(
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

Map<String, Object?>? _readJson(File file) {
  try {
    if (!file.existsSync()) return null;
    final decoded = jsonDecode(file.readAsStringSync());
    if (decoded is Map) return decoded.cast<String, Object?>();
  } catch (_) {}
  return null;
}

Map<String, Object?>? _provRecordOnDisk(String path) {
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

Map<String, Object?>? _takeOnDisk(int token) {
  final doc = _readJson(_takeFile);
  final takes = doc?['takes'];
  if (takes is! List) return null;
  for (final entry in takes) {
    if (entry is! Map) continue;
    if (entry['token'] == token) return entry.cast<String, Object?>();
  }
  return null;
}

Uint8List _deviceInfoRaw(String serialNumber) {
  final raw = Uint8List(66);
  raw[9] = 0;
  raw[10] = 8;
  raw[11] = 1;
  raw.setRange(12, 17, ascii.encode('01.23'));
  final sn = ascii.encode(serialNumber.toLowerCase());
  final snLength = sn.length > 16 ? 16 : sn.length;
  raw.setRange(17, 17 + snLength, sn.sublist(0, snLength));
  raw[59] = 0;
  return raw;
}

class _MacBle extends FakeBleServiceBase {
  _MacBle() : super(connectedFlag: false);

  final StreamController<List<ScannedDevice>> _scanResults =
      StreamController<List<ScannedDevice>>.broadcast();
  final List<List<int>> writes = <List<int>>[];
  final DeviceCrypto ecdhDevice = DeviceCrypto();
  final Map<int, int> deviceFiles = <int, int>{};
  String infoSerialNumber = '';
  int getInfoWrites = 0;
  int connectCalls = 0;
  int disconnectCalls = 0;
  int _rx = 0;
  bool _closed = false;

  void setFiles(Map<int, int> files) {
    deviceFiles
      ..clear()
      ..addAll(files);
  }

  int deleteCount(int fileId) => writes.where((frame) {
    if (frame.length < 13 || frame[5] != 0x1A || frame[6] != 0x10) {
      return false;
    }
    return readU32Le(Uint8List.fromList(frame), 9) == fileId;
  }).length;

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
      scheduleMicrotask(() {
        if (_closed || packetController.isClosed || !connectedFlag) return;
        _emit(
          DecodedPacket(
            raw: _deviceInfoRaw(infoSerialNumber),
            statusByte: 1,
            cmdType: RxCmd.deviceInfoType,
            cmdId: RxCmd.deviceInfoId,
            payload: Uint8List(0),
          ),
        );
      });
      return;
    }
    if (type == RxCmd.audioType && id == RxCmd.audioControlId) return;
    if ((type == RxCmd.transportType || type == RxCmd.transportTypeAlt) &&
        id == RxCmd.fileListId) {
      Timer.run(() {
        if (_closed || packetController.isClosed) return;
        _emitListPage(Map<int, int>.of(deviceFiles));
      });
      return;
    }
    if (frame.length >= 13 && type == 0x1A && id == 0x10) {
      final fileId = readU32Le(Uint8List.fromList(frame), 9);
      deviceFiles.remove(fileId);
      Timer.run(() {
        if (_closed || packetController.isClosed) return;
        _emit(
          DecodedPacket(
            raw: Uint8List(0),
            statusByte: 1,
            cmdType: 0x1A,
            cmdId: 0x10,
            payload: Uint8List(0),
          ),
        );
      });
    }
  }

  void emitScan(List<ScannedDevice> devices) {
    if (_closed || _scanResults.isClosed) return;
    _scanResults.add(devices);
  }

  void _emitListPage(Map<int, int> entries) {
    final data = ByteData(2 + entries.length * 12 + 8);
    data.setUint16(0, entries.length, Endian.little);
    var offset = 2;
    for (final entry in entries.entries) {
      data.setUint32(offset, entry.key, Endian.little);
      offset += 4;
      data.setUint32(offset, entry.key + 1, Endian.little);
      offset += 4;
      data.setUint32(offset, entry.value, Endian.little);
      offset += 4;
    }
    _emit(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: RxCmd.transportTypeAlt,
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
