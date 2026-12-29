// Adversarial tests for a pair of recorders without usable MAC addresses.
// Their raw BLE ids are the whole ownership key, and every local-copy read,
// the Wi-Fi resume journal and a restart must keep the two strictly apart.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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

late AppTestRoot _root;
final List<RecorderController> _controllers = <RecorderController>[];
final List<_PairBle> _bles = <_PairBle>[];

Directory _appDir() => Directory(p.join(_root.root.path, AppPaths.appDirName));
File get _provenanceFile =>
    File(p.join(_appDir().path, 'export_provenance.json'));
File get _takeFile => File(p.join(_appDir().path, 'take_identity.json'));
File get _journalFile =>
    File(p.join(_appDir().path, WifiExportJournalStore.fileName));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_ownership_pair_');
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

  test('two MAC-less recorders stay isolated across switch, restart and every '
      'local-copy read', () async {
    final idA = _newFileId();
    final idB = _newFileId();
    final aPath = _writeOpus(idA, fill: 0x51);
    final bPath = _writeOpus(idB, fill: 0x52);
    final entryA = _entry(idA);
    final entryB = _entry(idB);

    final seedIndex = _newIndex();
    await seedIndex.load();
    _recordFile(seedIndex, aPath, identity: 1, deviceId: 'raw-a');
    _recordFile(seedIndex, bPath, identity: 2, deviceId: 'raw-b');
    await seedIndex.flush();
    final aRecord = _provRecordOnDisk(aPath);
    final bRecord = _provRecordOnDisk(bPath);
    final seedStore = _newStore();
    await seedStore.load();
    seedStore.record(_takeRow(token: 192001, fileId: idA, serial: 'raw-a'));
    seedStore.record(_takeRow(token: 192002, fileId: idB, serial: 'raw-b'));
    await seedStore.flush();
    await _seedJournal(fileId: _newFileId(), deviceId: 'raw-a');
    final journalBytes = _journalFile.readAsBytesSync();
    // Close the seeding stores; every controller opens its own.
    await seedIndex.close();
    await seedStore.close();

    final first = await _openController(persisted: _device('raw-a'));
    await first.settleOwnershipMigrationsForTesting();
    await first.refreshPendingWifiExportForTesting();
    _wireFiles(first, [entryA, entryB], [aPath, bPath]);

    expect(first.localCopyView().statusFor(idA), LocalCopyStatus.exact);
    expect(first.localCopyView().statusFor(idB), isNot(LocalCopyStatus.exact));
    expect(first.hasLocalExportCopy(idA), isTrue);
    expect(first.hasLocalExportCopy(idB), isFalse);
    expect(first.hasLocalExportCopyFresh(idA), isTrue);
    expect(first.hasLocalExportCopyFresh(idB), isFalse);
    expect(first.unexportedFiles.map((f) => f.fileId), <int>[idB]);
    first.selectFiles([idA, idB]);
    expect(first.selectedUnexportedFiles.map((f) => f.fileId), <int>[idB]);
    first.clearSelection();
    expect(await first.hasCompleteLocalExportCopy(idA), isTrue);
    expect(await first.hasCompleteLocalExportCopy(idB), isFalse);
    expect(await first.localExportCopyProblemForTesting(entryA, aPath), isNull);
    expect(
      await first.localExportCopyProblemForTesting(entryB, bPath),
      WifiExportFileStatus.ownershipUnconfirmed,
    );
    expect(
      await first.localExportCopyProblemForTesting(
        entryB,
        bPath,
        device: (id: 'raw-b'),
      ),
      isNull,
    );
    expect(
      await first.localExportCopyProblemForTesting(
        entryA,
        aPath,
        device: (id: 'raw-b'),
      ),
      WifiExportFileStatus.ownershipUnconfirmed,
    );
    expect(first.hasPendingWifiExport, isTrue);

    // Switch to the other MAC-less recorder.
    unawaited(first.connect(_device('raw-b')));
    await _until(
      () => first.connected && first.activeDevice?.id == 'raw-b',
      timeout: const Duration(seconds: 12),
      reason: 'second MAC-less recorder connected',
    );
    await first.settleOwnershipMigrationsForTesting();
    await first.refreshPendingWifiExportForTesting();
    await _pump();

    expect(first.localCopyView().statusFor(idB), LocalCopyStatus.exact);
    expect(first.localCopyView().statusFor(idA), isNot(LocalCopyStatus.exact));
    expect(first.hasLocalExportCopy(idA), isFalse);
    expect(first.hasLocalExportCopyFresh(idA), isFalse);
    expect(first.hasLocalExportCopyFresh(idB), isTrue);
    expect(first.unexportedFiles.map((f) => f.fileId), <int>[idA]);
    expect(await first.hasCompleteLocalExportCopy(idA), isFalse);
    expect(
      await first.localExportCopyProblemForTesting(entryA, aPath),
      WifiExportFileStatus.ownershipUnconfirmed,
    );
    expect(await first.localExportCopyProblemForTesting(entryB, bPath), isNull);
    expect(
      first.hasPendingWifiExport,
      isFalse,
      reason: 'the journal bound to the first recorder is not resumable here',
    );
    expect(_provRecordOnDisk(aPath), equals(aRecord));
    expect(_provRecordOnDisk(bPath), equals(bRecord));
    expect(_journalFile.readAsBytesSync(), equals(journalBytes));

    // Back to the first recorder.
    unawaited(first.connect(_device('raw-a')));
    await _until(
      () => first.connected && first.activeDevice?.id == 'raw-a',
      timeout: const Duration(seconds: 12),
      reason: 'first MAC-less recorder connected again',
    );
    await first.settleOwnershipMigrationsForTesting();
    await first.refreshPendingWifiExportForTesting();
    await _pump();

    expect(first.localCopyView().statusFor(idA), LocalCopyStatus.exact);
    expect(first.localCopyView().statusFor(idB), isNot(LocalCopyStatus.exact));
    expect(first.unexportedFiles.map((f) => f.fileId), <int>[idB]);
    expect(first.hasPendingWifiExport, isTrue);
    expect(_provRecordOnDisk(aPath), equals(aRecord));
    expect(_provRecordOnDisk(bPath), equals(bRecord));
    expect(_journalFile.readAsBytesSync(), equals(journalBytes));
    await _dropController(first);

    // Restart with the second recorder persisted.
    final second = await _openController(persisted: _device('raw-b'));
    await second.settleOwnershipMigrationsForTesting();
    await second.refreshPendingWifiExportForTesting();
    _wireFiles(second, [entryA, entryB], [aPath, bPath]);

    expect(second.activeDevice?.id, 'raw-b');
    expect(second.localCopyView().statusFor(idB), LocalCopyStatus.exact);
    expect(second.localCopyView().statusFor(idA), isNot(LocalCopyStatus.exact));
    expect(second.hasLocalExportCopy(idA), isFalse);
    expect(second.hasLocalExportCopyFresh(idB), isTrue);
    expect(second.unexportedFiles.map((f) => f.fileId), <int>[idA]);
    expect(
      await second.localExportCopyProblemForTesting(entryA, aPath),
      WifiExportFileStatus.ownershipUnconfirmed,
    );
    expect(
      await second.localExportCopyProblemForTesting(entryB, bPath),
      isNull,
    );
    expect(second.hasPendingWifiExport, isFalse);
    expect(_provRecordOnDisk(aPath), equals(aRecord));
    expect(_provRecordOnDisk(bPath), equals(bRecord));
    expect(_journalFile.readAsBytesSync(), equals(journalBytes));
    expect(second.indexForTest.debugValidateDerivedState, returnsNormally);
    await _dropController(second);
  });
}

// ── helpers ──────────────────────────────────────────────────────────────

int _fileIdCounter = 0;
final List<_PairController> _handles = <_PairController>[];

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 10000 + _fileIdCounter++;
}

OfflineFileEntry _entry(int fileId) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: OfflineFileEntry.listUnitsPerFrame,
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

_PairBle _newBle() {
  final ble = _PairBle();
  _bles.add(ble);
  return ble;
}

ExportProvenanceIndex _newIndex() {
  final index = ExportProvenanceIndex(
    enabled: true,
    debugFile: _provenanceFile,
  );
  return index;
}

TakeIdentityStore _newStore() {
  return TakeIdentityStore(enabled: true, debugFile: _takeFile);
}

Future<_PairController> _openController({
  required ScannedDevice persisted,
}) async {
  final index = _newIndex();
  final store = _newStore();
  final ble = _newBle();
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
    persistedDeviceLoader: () async =>
        (bound: true, device: persisted, info: null),
    deviceStartProbeTimeout: const Duration(milliseconds: 60),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
  );
  c.autoRealtime = false;
  _controllers.add(c);
  final handle = _PairController(c, index, store);
  _handles.add(handle);
  await _until(
    () => c.activeDevice?.id == persisted.id,
    reason: 'persisted recorder ${persisted.id} installed',
  );
  return handle;
}

/// Test-only accessors carried alongside the controller so the test can read
/// its provenance index.
class _PairController {
  _PairController(this.c, this.index, this.store);
  final RecorderController c;
  final ExportProvenanceIndex index;
  final TakeIdentityStore store;

  ExportProvenanceIndex get indexForTest => index;

  Future<void> settleOwnershipMigrationsForTesting() =>
      c.settleOwnershipMigrationsForTesting();
  Future<void> refreshPendingWifiExportForTesting() =>
      c.refreshPendingWifiExportForTesting();
  bool get hasPendingWifiExport => c.hasPendingWifiExport;
  ScannedDevice? get activeDevice => c.activeDevice;
  bool get connected => c.connected;
  Future<void> connect(ScannedDevice d) => c.connect(d);
  LocalCopyView localCopyView() => c.localCopyView();
  bool hasLocalExportCopy(int id) => c.hasLocalExportCopy(id);
  bool hasLocalExportCopyFresh(int id) => c.hasLocalExportCopyFresh(id);
  List<OfflineFileEntry> get unexportedFiles => c.unexportedFiles;
  void selectFiles(Iterable<int> ids) => c.selectFiles(ids);
  List<OfflineFileEntry> get selectedUnexportedFiles =>
      c.selectedUnexportedFiles;
  void clearSelection() => c.clearSelection();
  Future<bool> hasCompleteLocalExportCopy(int id) =>
      c.hasCompleteLocalExportCopy(id);
  Future<WifiExportFileStatus?> localExportCopyProblemForTesting(
    OfflineFileEntry f,
    String path, {
    ({String? id})? device,
  }) => c.localExportCopyProblemForTesting(f, path, device: device);
}

void _wireFiles(
  _PairController h,
  List<OfflineFileEntry> files,
  List<String> paths,
) {
  final c = h.c;
  c
    ..files = files
    ..exportedPaths = paths
    ..localPathsByFileId.clear();
  for (final f in files) {
    final path = paths.firstWhere(
      (x) => ExportCatalog.fileIdFromPath(x) == f.fileId,
    );
    c.localPathsByFileId[f.fileId] = path;
  }
}

Future<void> _dropController(_PairController h) async {
  _handles.remove(h);
  _controllers.remove(h.c);
  try {
    h.c.dispose();
  } catch (_) {}
  await _pump();
  await ExportProvenanceIndex.debugDrainPendingWrites();
  await TakeIdentityStore.debugDrainPendingWrites();
  try {
    await h.index.close();
  } catch (_) {}
  try {
    await h.store.close();
  } catch (_) {}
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
  for (final h in List<_PairController>.of(_handles)) {
    try {
      await h.index.close();
    } catch (_) {}
    try {
      await h.store.close();
    } catch (_) {}
  }
  _handles.clear();
  for (final ble in List<_PairBle>.of(_bles)) {
    try {
      await ble.dispose();
    } catch (_) {}
  }
  _bles.clear();
  await _pump();
  try {
    final dir = _appDir();
    if (await dir.exists()) await dir.delete(recursive: true);
  } catch (_) {}
  try {
    final exports = _root.exportsDir;
    if (await exports.exists()) await exports.delete(recursive: true);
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

String _writeOpus(int fileId, {int fill = 0x11}) {
  final dir = _root.exportsDir..createSync(recursive: true);
  final path = p.join(dir.path, '$fileId.opus');
  File(path).writeAsBytesSync(
    List<int>.filled(OfflineFileEntry.payloadBytesPerFrame, fill),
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

Uint8List _deviceInfoRaw() {
  final raw = Uint8List(66);
  raw[9] = 0;
  raw[10] = 8;
  raw[11] = 1;
  raw.setRange(12, 17, ascii.encode('01.23'));
  raw[59] = 0;
  return raw;
}

class _PairBle extends FakeBleServiceBase {
  _PairBle() : super(connectedFlag: false);

  final StreamController<List<ScannedDevice>> _scanResults =
      StreamController<List<ScannedDevice>>.broadcast();
  final DeviceCrypto ecdhDevice = DeviceCrypto();
  final List<List<int>> writes = <List<int>>[];
  int _rx = 0;
  bool _closed = false;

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
      scheduleMicrotask(() {
        if (_closed || packetController.isClosed || !connectedFlag) return;
        _emit(
          DecodedPacket(
            raw: _deviceInfoRaw(),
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
        final data = ByteData(2 + 8);
        data.setUint16(0, 0, Endian.little);
        data.setUint32(2, 0, Endian.little);
        data.setUint32(6, 0, Endian.little);
        _emit(
          DecodedPacket(
            raw: Uint8List(0),
            statusByte: 1,
            cmdType: RxCmd.transportTypeAlt,
            cmdId: RxCmd.fileListId,
            payload: data.buffer.asUint8List(),
          ),
        );
      });
    }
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
