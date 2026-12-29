// Adversarial tests: an automatic device delete must never be sent on one
// recorder's link for a candidate, claim or local copy that belongs to
// another recorder. A same file id with the same byte count on the connected
// recorder is not evidence for the other recorder's take.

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
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

const String _macAOwner = 'mac:00:7f:1d:3e:5b:97';
const String _macB = '11:22:33:44:55:66';
const String _macBOwner = 'mac:11:22:33:44:55:66';

late AppTestRoot _root;
final List<RecorderController> _controllers = <RecorderController>[];
final List<_DeleteBle> _bles = <_DeleteBle>[];
final List<ExportProvenanceIndex> _indexes = <ExportProvenanceIndex>[];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_auto_delete_owner_');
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

  test('a pending delete candidate from a first recorder is dropped when a '
      'second recorder connects and lists the same id', () async {
    final index = await _loadedIndex();
    final fileId = _newFileId();
    final path = _writeOpus(fileId, frames: 3);
    _recordFile(index, path, deviceId: 'raw-a');
    await index.flush();

    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      persistedDeviceLoader: () async =>
          (bound: true, device: _device('raw-a', bound: true), info: null),
    );
    await _until(
      () => c.activeDevice?.id == 'raw-a',
      reason: 'first recorder installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    ble.connectedFlag = true;
    c
      ..connected = true
      ..encryptReady = true
      ..phase = AppPhase.ready;

    c.seedPendingDeviceDeleteForTesting(
      fileId: fileId,
      opusPath: path,
      deviceId: 'raw-a',
      bytesReceived: 480,
    );
    expect(c.pendingDeviceDeleteIds, <int>[fileId]);

    // The second recorder has its own MAC and reports the same file id with
    // the same byte count.
    ble.setFiles(<int, int>{fileId: 60});
    unawaited(c.connect(_device('raw-b', mac: _macB)));
    await _until(
      () => c.connected && c.activeDevice?.id == 'raw-b',
      timeout: const Duration(seconds: 12),
      reason: 'second recorder connected',
    );
    await c.settleOwnershipMigrationsForTesting();
    await _pump();
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await _pump();

    expect(
      c.pendingDeviceDeleteIds,
      isEmpty,
      reason: 'the first recorder candidate is dropped on the switch',
    );
    expect(ble.deleteFrames, isEmpty);
    expect(ble.deleteCount(fileId), 0);
    expect(c.deviceDeleteStatusForFileId(fileId), isNull);
    expect(File(path).lengthSync(), 480);
    expect(
      index.recordFor(path)?.deviceId,
      'raw-a',
      reason: 'the first recorder local copy record is untouched',
    );
  });

  test('candidates and claims owned by another recorder never send a delete on '
      'the connected link', () async {
    final index = await _loadedIndex();
    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      persistedDeviceLoader: () async =>
          (bound: true, device: _device('raw-b', mac: _macB), info: null),
    );
    await _until(
      () => c.activeDevice?.id == 'raw-b',
      reason: 'recorder installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    ble.connectedFlag = true;
    c
      ..connected = true
      ..encryptReady = true
      ..phase = AppPhase.ready;

    final fRaw = _newFileId();
    final fMac = _newFileId();
    final fOwn = _newFileId();
    final pRaw = _writeOpus(fRaw, frames: 3);
    final pMac = _writeOpus(fMac, frames: 3);
    final pOwn = _writeOpus(fOwn, frames: 3);
    _recordFile(index, pRaw, deviceId: 'raw-a');
    _recordFile(index, pMac, deviceId: _macAOwner);
    _recordFile(index, pOwn, deviceId: _macBOwner);
    await index.flush();

    ble.setFiles(<int, int>{fRaw: 60, fMac: 60, fOwn: 60});
    c.files = [_entry(fRaw), _entry(fMac), _entry(fOwn)];
    await c.listFiles();
    await _until(() => c.deviceLibraryLoaded, reason: 'inventory completed');

    c.seedPendingDeviceDeleteForTesting(
      fileId: fRaw,
      opusPath: pRaw,
      deviceId: 'raw-a',
      bytesReceived: 480,
    );
    c.seedPendingDeviceDeleteForTesting(
      fileId: fMac,
      opusPath: pMac,
      deviceId: _macAOwner,
      bytesReceived: 480,
    );
    // Control: a candidate of the connected recorder is deletable in this
    // exact setup.
    c.seedPendingDeviceDeleteForTesting(
      fileId: fOwn,
      opusPath: pOwn,
      bytesReceived: 480,
    );

    await c.retryPendingDeviceDeletes();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await _pump();
    expect(c.pendingDeviceDeleteIds, isEmpty);

    expect(
      ble.deleteCount(fOwn),
      1,
      reason: 'the connected recorder own candidate is deleted',
    );
    expect(ble.deleteCount(fRaw), 0);
    expect(ble.deleteCount(fMac), 0);
    expect(ble.deleteFrames, hasLength(1));
    expect(
      c.deviceDeleteStatusForFileId(fOwn)?.stage,
      DeviceDeleteStage.deleted,
    );
    expect(c.deviceDeleteStatusForFileId(fRaw), isNull);
    expect(c.deviceDeleteStatusForFileId(fMac), isNull);
    expect(File(pRaw).lengthSync(), 480);
    expect(File(pMac).lengthSync(), 480);

    // A claim owned by another recorder is dropped without a delete, under
    // its raw id and under its canonical key alike.
    final fClaim = _newFileId();
    final fClaimMac = _newFileId();
    final pClaim = _writeOpus(fClaim, frames: 3);
    final pClaimMac = _writeOpus(fClaimMac, frames: 3);
    ble.deviceFiles
      ..[fClaim] = 60
      ..[fClaimMac] = 60;
    c.seedOfflineDeleteClaimForTesting(
      fileId: fClaim,
      opusPath: pClaim,
      manifestBytes: 480,
      deviceId: 'raw-a',
    );
    c.seedOfflineDeleteClaimForTesting(
      fileId: fClaimMac,
      opusPath: pClaimMac,
      manifestBytes: 480,
      deviceId: _macAOwner,
    );
    expect(c.offlineDeleteClaimCount, 2);
    await c.completeOfflineDeleteClaimsForTesting(<int>{fClaim, fClaimMac});
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await _pump();
    expect(
      c.offlineDeleteClaimCount,
      0,
      reason: 'both foreign claims are dropped, not left for a later pass',
    );
    expect(c.pendingDeviceDeleteIds, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
    expect(ble.deleteCount(fClaim), 0);
    expect(ble.deleteCount(fClaimMac), 0);
    expect(ble.deleteFrames, hasLength(1));
    expect(File(pClaim).lengthSync(), 480);
    expect(File(pClaimMac).lengthSync(), 480);
  });

  test(
    'a matching manifest does not authorize deleting a file whose local copy '
    'belongs to another recorder',
    () async {
      final index = await _loadedIndex();
      final fileId = _newFileId();
      final path = _writeOpus(fileId, frames: 3);
      _recordFile(index, path, deviceId: _macAOwner);
      await index.flush();

      final ble = _newBle();
      final c = _controller(
        ble: ble,
        index: index,
        persistedDeviceLoader: () async =>
            (bound: true, device: _device('raw-b', mac: _macB), info: null),
      );
      await _until(
        () => c.activeDevice?.id == 'raw-b',
        reason: 'recorder installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      ble.connectedFlag = true;
      c
        ..connected = true
        ..encryptReady = true
        ..phase = AppPhase.ready;

      final entry = _entry(fileId);
      c.files = [entry];
      ble.setFiles(<int, int>{fileId: 60});
      await c.listFiles();
      await _until(() => c.deviceLibraryLoaded, reason: 'inventory completed');
      expect(
        await c.localExportCopyProblemForTesting(entry, path),
        isNotNull,
        reason: 'the local copy belongs to another recorder',
      );

      c.seedPendingDeviceDeleteForTesting(
        fileId: fileId,
        opusPath: path,
        bytesReceived: 480,
      );
      await c.retryPendingDeviceDeletes();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await _pump();

      expect(
        ble.deleteCount(fileId),
        0,
        reason:
            'the device file is kept because the local copy is not owned by '
            'the current recorder',
      );
      expect(ble.deleteFrames, isEmpty);
      expect(File(path).lengthSync(), 480);
    },
  );
}

// ── helpers ──────────────────────────────────────────────────────────────

int _fileIdCounter = 0;

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 9000 + _fileIdCounter++;
}

OfflineFileEntry _entry(int fileId) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: 3 * OfflineFileEntry.listUnitsPerFrame,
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

_DeleteBle _newBle() {
  final ble = _DeleteBle();
  _bles.add(ble);
  return ble;
}

Future<ExportProvenanceIndex> _loadedIndex() async {
  final index = ExportProvenanceIndex(
    enabled: true,
    debugFile: File(
      p.join(
        _root.root.path,
        AppPaths.appDirName,
        'export_provenance_auto_delete.json',
      ),
    ),
  );
  _indexes.add(index);
  await index.load();
  return index;
}

RecorderController _controller({
  required _DeleteBle ble,
  required ExportProvenanceIndex index,
  required PersistedDeviceLoader persistedDeviceLoader,
}) {
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    exportProvenance: index,
    audioProfileSink: (_) async {},
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    persistedDeviceLoader: persistedDeviceLoader,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeletePreStartWait: const Duration(milliseconds: 50),
    deviceDeleteFlushDelay: const Duration(milliseconds: 10),
    deviceDeleteRetryDelays: const [
      Duration(milliseconds: 40),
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

Future<void> _tearDownScenario() async {
  for (final c in List<RecorderController>.of(_controllers)) {
    _controllers.remove(c);
    try {
      c.dispose();
    } catch (_) {}
  }
  await _pump();
  await ExportProvenanceIndex.debugDrainPendingWrites();
  for (final ble in List<_DeleteBle>.of(_bles)) {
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
  await _pump();
  try {
    final dir = Directory(p.join(_root.root.path, AppPaths.appDirName));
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

String _writeOpus(int fileId, {required int frames}) {
  final dir = _root.exportsDir..createSync(recursive: true);
  final path = p.join(dir.path, '$fileId.opus');
  File(path).writeAsBytesSync(
    List<int>.filled(frames * OfflineFileEntry.payloadBytesPerFrame, 0x44),
    flush: true,
  );
  return path;
}

void _recordFile(
  ExportProvenanceIndex index,
  String path, {
  required String? deviceId,
}) {
  final length = File(path).lengthSync();
  final fp = LocalFileFingerprint.capture(path, expectedLength: length);
  if (fp == null) fail('could not fingerprint $path');
  index.recordVerified(
    path: path,
    role: ExportFileRole.opus,
    origin: ExportOrigin.ble,
    identity: index.allocateIdentity(),
    sourceVersion: 1,
    sourceBytes: fp.length,
    deviceId: deviceId,
    bytes: fp.length,
    modifiedUs: fp.modifiedUs,
    changedUs: fp.changedUs,
    sampleDigest: fp.sampleDigest,
  );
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

class _DeleteBle extends FakeBleServiceBase {
  _DeleteBle() : super(connectedFlag: false);

  final StreamController<List<ScannedDevice>> _scanResults =
      StreamController<List<ScannedDevice>>.broadcast();
  final List<List<int>> writes = <List<int>>[];
  final DeviceCrypto ecdhDevice = DeviceCrypto();
  final Set<int> keptOnDelete = <int>{};
  final Map<int, int> deviceFiles = <int, int>{};
  int _rx = 0;

  void setFiles(Map<int, int> files) {
    deviceFiles
      ..clear()
      ..addAll(files);
  }

  bool _closed = false;

  List<List<int>> get deleteFrames => writes
      .where(
        (frame) => frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x10,
      )
      .toList();

  int deleteCount(int fileId) => deleteFrames.where((frame) {
    if (frame.length < 13) return false;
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
        _emitListPage(Map<int, int>.of(deviceFiles));
      });
      return;
    }
    if (frame.length >= 13 && type == 0x1A && id == 0x10) {
      final fileId = readU32Le(Uint8List.fromList(frame), 9);
      if (!keptOnDelete.contains(fileId)) deviceFiles.remove(fileId);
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
