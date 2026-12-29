// Owner resolution in the shared publish entry and on the controller's real
// BLE pull path.
//
// A transport captures its owner key when it starts. The same raw device id
// can reveal its MAC while the transfer is in flight, so the publisher
// resolves the captured key at classification and again at the commit turn,
// and compares a stored record's owner through the same resolver. The last
// test drives the controller's own publisher through a real BLE pull: the MAC
// is revealed after the pull request goes out and before the publish commits.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_export_publish.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

const String _rawId = 'dev-a';
const String _macAddress = '00:7F:1D:3E:5B:97';
const String _ownerA = 'mac:00:7f:1d:3e:5b:97';
const String _ownerB = 'mac:11:22:33:44:55:66';

late AppTestRoot _root;
int _caseCounter = 0;
int _fileIdCounter = 0;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_publish_owner_resolution_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
    DeviceStore.debugFileOverride = _root.deviceFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    DeviceStore.debugFileOverride = null;
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await ExportProvenanceIndex.debugDrainPendingWrites();
  });

  group('shared publish entry owner resolution', () {
    test('a new file published by a raw id whose MAC is known is committed '
        'under the resolved owner', () async {
      final index = await _newIndex();
      final dir = _caseDir();
      final fileId = _newFileId();
      final target = p.join(dir.path, '$fileId.opus');
      final staged = _write(
        p.join(dir.path, '$fileId.opus.part'),
        List<int>.filled(160, 0x11),
      );
      final publisher = LocalExportPublisher(
        index: index,
        resolveDeviceId: (id) => id == _rawId ? _ownerA : id,
      );
      final result = await publisher.publish(
        stagedPath: staged,
        targetPath: target,
        expectedBytes: 160,
        origin: ExportOrigin.ble,
        deviceId: _rawId,
        stillValid: () => true,
      );
      expect(result.action, LocalExportPublishAction.created);
      expect(result.record.deviceId, _ownerA);
      expect(index.recordFor(target)?.deviceId, _ownerA);
    });

    test('an identical file owned by the resolved owner keeps its identity '
        'and version', () async {
      final index = await _newIndex();
      final dir = _caseDir();
      final fileId = _newFileId();
      final bytes = List<int>.filled(160, 0x11);
      final target = _write(p.join(dir.path, '$fileId.opus'), bytes);
      final old = _record(
        index,
        target,
        deviceId: _ownerA,
        identity: 5,
        sourceVersion: 2,
      );
      final staged = _write(p.join(dir.path, '$fileId.opus.part'), bytes);
      final publisher = LocalExportPublisher(
        index: index,
        resolveDeviceId: (id) => id == _rawId ? _ownerA : id,
      );
      final result = await publisher.publish(
        stagedPath: staged,
        targetPath: target,
        expectedBytes: 160,
        origin: ExportOrigin.wifi,
        deviceId: _rawId,
        stillValid: () => true,
      );
      expect(result.action, LocalExportPublishAction.replacedIdentical);
      expect(result.record.identity, old.identity);
      expect(result.record.sourceVersion, old.sourceVersion);
      expect(result.record.deviceId, _ownerA);
      expect(index.recordFor(target)?.deviceId, _ownerA);
    });

    test('a shorter prefix owned by the resolved owner is repaired with its '
        'identity', () async {
      final index = await _newIndex();
      final dir = _caseDir();
      final fileId = _newFileId();
      final target = _write(
        p.join(dir.path, '$fileId.opus'),
        List<int>.filled(160, 0x11),
      );
      final old = _record(
        index,
        target,
        deviceId: _ownerA,
        identity: 5,
        sourceVersion: 2,
      );
      final staged = _write(p.join(dir.path, '$fileId.opus.part'), <int>[
        ...List<int>.filled(160, 0x11),
        ...List<int>.filled(160, 0x22),
      ]);
      final publisher = LocalExportPublisher(
        index: index,
        resolveDeviceId: (id) => id == _rawId ? _ownerA : id,
      );
      final result = await publisher.publish(
        stagedPath: staged,
        targetPath: target,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _rawId,
        stillValid: () => true,
      );
      expect(result.action, LocalExportPublishAction.repairedFragment);
      expect(result.record.identity, old.identity);
      expect(result.record.sourceVersion, old.sourceVersion + 1);
      expect(result.preservedPath, isNull);
      expect(result.record.deviceId, _ownerA);
      expect(index.recordFor(target)?.deviceId, _ownerA);
      expect(Directory(p.join(dir.path, '.quarantine')).existsSync(), isFalse);
    });

    test('a shorter prefix owned by another recorder is preserved and gets a '
        'fresh identity', () async {
      final index = await _newIndex();
      final dir = _caseDir();
      final fileId = _newFileId();
      final oldBytes = List<int>.filled(160, 0x11);
      final target = _write(p.join(dir.path, '$fileId.opus'), oldBytes);
      final old = _record(
        index,
        target,
        deviceId: _ownerB,
        identity: 5,
        sourceVersion: 2,
      );
      final newBytes = <int>[...oldBytes, ...List<int>.filled(160, 0x22)];
      final staged = _write(p.join(dir.path, '$fileId.opus.part'), newBytes);
      final publisher = LocalExportPublisher(
        index: index,
        resolveDeviceId: (id) => id == _rawId ? _ownerA : id,
      );
      final result = await publisher.publish(
        stagedPath: staged,
        targetPath: target,
        expectedBytes: newBytes.length,
        origin: ExportOrigin.ble,
        deviceId: _rawId,
        stillValid: () => true,
      );
      expect(result.action, LocalExportPublishAction.preservedThenCreated);
      expect(result.record.identity, isNot(old.identity));
      expect(result.record.deviceId, _ownerA);
      expect(result.preservedPath, isNotNull);
      expect(File(result.preservedPath!).readAsBytesSync(), oldBytes);
      expect(File(target).readAsBytesSync(), newBytes);
    });

    test(
      'a MAC learned while identical files owned under the resolved key '
      'are compared keeps identity and commits the canonical owner',
      () async {
        final index = await _newIndex();
        final dir = _caseDir();
        final fileId = _newFileId();
        final bytes = List<int>.filled(160, 0x11);
        final target = _write(p.join(dir.path, '$fileId.opus'), bytes);
        final old = _record(
          index,
          target,
          deviceId: _ownerA,
          identity: 5,
          sourceVersion: 2,
        );
        final staged = _write(p.join(dir.path, '$fileId.opus.part'), bytes);
        var macKnown = false;
        final publisher = LocalExportPublisher(
          index: index,
          resolveDeviceId: (id) => id == _rawId && macKnown ? _ownerA : id,
        );
        scheduleMicrotask(() => macKnown = true);
        final result = await publisher.publish(
          stagedPath: staged,
          targetPath: target,
          expectedBytes: 160,
          origin: ExportOrigin.wifi,
          deviceId: _rawId,
          stillValid: () => true,
        );
        expect(macKnown, isTrue);
        expect(result.action, LocalExportPublishAction.replacedIdentical);
        expect(result.record.identity, old.identity);
        expect(result.record.sourceVersion, old.sourceVersion);
        expect(result.record.deviceId, _ownerA);
        expect(index.recordFor(target)?.deviceId, _ownerA);
      },
    );

    test('a MAC learned while identical files owned under the raw id are '
        'compared keeps identity and commits the canonical owner', () async {
      final index = await _newIndex();
      final dir = _caseDir();
      final fileId = _newFileId();
      final bytes = List<int>.filled(160, 0x11);
      final target = _write(p.join(dir.path, '$fileId.opus'), bytes);
      final old = _record(
        index,
        target,
        deviceId: _rawId,
        identity: 5,
        sourceVersion: 2,
      );
      final staged = _write(p.join(dir.path, '$fileId.opus.part'), bytes);
      var macKnown = false;
      final publisher = LocalExportPublisher(
        index: index,
        resolveDeviceId: (id) => id == _rawId && macKnown ? _ownerA : id,
      );
      scheduleMicrotask(() => macKnown = true);
      final result = await publisher.publish(
        stagedPath: staged,
        targetPath: target,
        expectedBytes: 160,
        origin: ExportOrigin.wifi,
        deviceId: _rawId,
        stillValid: () => true,
      );
      expect(macKnown, isTrue);
      expect(result.action, LocalExportPublishAction.replacedIdentical);
      expect(result.record.identity, old.identity);
      expect(result.record.sourceVersion, old.sourceVersion);
      expect(result.record.deviceId, _ownerA);
      expect(index.recordFor(target)?.deviceId, _ownerA);
    });

    test('a MAC learned after the prefix comparison keeps identity and version '
        'continuity and commits the canonical owner', () async {
      final index = await _newIndex();
      final dir = _caseDir();
      final fileId = _newFileId();
      final target = _write(
        p.join(dir.path, '$fileId.opus'),
        List<int>.filled(160, 0x11),
      );
      final old = _record(
        index,
        target,
        deviceId: _rawId,
        identity: 5,
        sourceVersion: 2,
      );
      final staged = _write(p.join(dir.path, '$fileId.opus.part'), <int>[
        ...List<int>.filled(160, 0x11),
        ...List<int>.filled(160, 0x22),
      ]);
      var macKnown = false;
      final publisher = LocalExportPublisher(
        index: index,
        resolveDeviceId: (id) => id == _rawId && macKnown ? _ownerA : id,
        beforeCommitSeam: () => macKnown = true,
      );
      final result = await publisher.publish(
        stagedPath: staged,
        targetPath: target,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _rawId,
        stillValid: () => true,
      );
      expect(macKnown, isTrue);
      expect(result.action, LocalExportPublishAction.repairedFragment);
      expect(result.record.identity, old.identity);
      expect(result.record.sourceVersion, old.sourceVersion + 1);
      expect(result.record.deviceId, _ownerA);
      expect(index.recordFor(target)?.deviceId, _ownerA);
      expect(result.preservedPath, isNull);
      expect(Directory(p.join(dir.path, '.quarantine')).existsSync(), isFalse);
    });

    test('a prefix owned by a recorder that maps away before the commit does '
        'not inherit its identity', () async {
      final index = await _newIndex();
      final dir = _caseDir();
      final fileId = _newFileId();
      final target = _write(
        p.join(dir.path, '$fileId.opus'),
        List<int>.filled(160, 0x11),
      );
      final old = _record(
        index,
        target,
        deviceId: _ownerA,
        identity: 5,
        sourceVersion: 2,
      );
      final staged = _write(p.join(dir.path, '$fileId.opus.part'), <int>[
        ...List<int>.filled(160, 0x11),
        ...List<int>.filled(160, 0x22),
      ]);
      var currentOwner = _ownerA;
      final publisher = LocalExportPublisher(
        index: index,
        resolveDeviceId: (id) => id == _rawId ? currentOwner : id,
        beforeCommitSeam: () => currentOwner = _ownerB,
      );
      final result = await publisher.publish(
        stagedPath: staged,
        targetPath: target,
        expectedBytes: 320,
        origin: ExportOrigin.ble,
        deviceId: _rawId,
        stillValid: () => true,
      );
      expect(result.action, LocalExportPublishAction.repairedFragment);
      expect(result.record.deviceId, _ownerB);
      expect(
        result.record.identity,
        isNot(old.identity),
        reason: 'the committed owner is not the record owner',
      );
      expect(result.record.sourceVersion, 1);
      expect(result.preservedPath, isNull);
    });
  });

  test('the controller publisher resolves a raw owner on a real BLE pull and '
      'repairs the recorder own shorter prefix', () async {
    final index = await _newIndex();
    final id = _newFileId();
    final path = _root.exportPath(id);
    File(path).parent.createSync(recursive: true);
    File(path).writeAsBytesSync(_plainPayload(0), flush: true);
    final old = _record(
      index,
      path,
      deviceId: _ownerA,
      identity: 5,
      sourceVersion: 1,
    );

    late RecorderController c;
    final ble = _PullBle(() => c)..responseFrames = 2;
    addTearDown(ble.close);
    final held = Completer<PersistedDeviceState>();
    c = RecorderController(
      loadPersistedState: false,
      ble: ble,
      wifi: _SilentWifi(),
      exportProvenance: index,
      audioProfileSink: (_) async {},
      wavConverter: (path) async => path,
      persistedDeviceLoader: () => held.future,
      deviceStartProbeTimeout: const Duration(milliseconds: 40),
      fileListQuietWindow: const Duration(milliseconds: 10),
      fileListPageTimeout: const Duration(milliseconds: 100),
      fileListRunTimeout: const Duration(milliseconds: 200),
    );
    addTearDown(() {
      try {
        c.dispose();
      } catch (_) {}
    });
    c
      ..autoRealtime = false
      ..connected = true
      ..encryptReady = true
      ..phase = AppPhase.ready
      ..bound = true
      ..lastKnownDevice = _device(_rawId)
      ..activeDevice = _device(_rawId);

    final entry = OfflineFileEntry(fileId: id, sizeBytes: 40);
    await c.downloadFileOverBle(entry);
    await ExportProvenanceIndex.debugDrainPendingWrites();

    expect(ble.downloads, [id]);
    expect(
      ble.scanRevealed,
      isTrue,
      reason: 'the MAC was revealed while the pull was in flight',
    );
    expect(File(path).lengthSync(), 320);

    final after = index.recordFor(path);
    expect(after, isNotNull);
    expect(
      after!.deviceId,
      _ownerA,
      reason: 'the controller publisher resolves the captured raw owner',
    );
    expect(
      after.identity,
      old.identity,
      reason: 'the shorter prefix belongs to the same recorder',
    );
    expect(after.sourceVersion, old.sourceVersion + 1);
    expect(
      Directory(p.join(_root.exportsDir.path, '.quarantine')).existsSync(),
      isFalse,
      reason: 'nothing of the same recorder is quarantined',
    );
    expect(c.localPathFor(id), path);
    expect(
      await c.localExportCopyProblemForTesting(entry, path),
      isNull,
      reason: 'the downloaded copy is exact and owned by the recorder',
    );
  });
}

// ── helpers ──────────────────────────────────────────────────────────────

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 17000 + _fileIdCounter++;
}

Directory _caseDir() {
  final dir = Directory(p.join(_root.root.path, 'case_${_caseCounter++}'));
  dir.createSync(recursive: true);
  return dir;
}

Future<ExportProvenanceIndex> _newIndex() async {
  final index = ExportProvenanceIndex(
    enabled: true,
    debugFile: File(p.join(_root.root.path, 'prov_${_caseCounter++}.json')),
  );
  await index.load();
  return index;
}

String _write(String path, List<int> bytes) {
  File(path).parent.createSync(recursive: true);
  File(path).writeAsBytesSync(bytes, flush: true);
  return path;
}

ExportProvenanceRecord _record(
  ExportProvenanceIndex index,
  String path, {
  required String? deviceId,
  required int identity,
  required int sourceVersion,
}) {
  final fp = LocalFileFingerprint.capture(
    path,
    expectedLength: File(path).lengthSync(),
  );
  if (fp == null) fail('could not fingerprint $path');
  return index.recordVerified(
    path: path,
    role: ExportFileRole.opus,
    origin: ExportOrigin.ble,
    identity: identity,
    sourceVersion: sourceVersion,
    sourceBytes: fp.length,
    deviceId: deviceId,
    bytes: fp.length,
    modifiedUs: fp.modifiedUs,
    changedUs: fp.changedUs,
    sampleDigest: fp.sampleDigest,
  );
}

ScannedDevice _device(String id, {String? mac}) => ScannedDevice(
  id: id,
  name: 'soundcore Work',
  rssi: -50,
  macAddress: mac,
  productCode: 'D3200',
  isD3200: true,
);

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

Uint8List _sliceFrame(int seq, Uint8List payload) {
  final raw = Uint8List(175);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw.setRange(14, 174, payload);
  return raw;
}

// One plaintext payload accepted by the short-head path: byte 0 is the 0xbc
// marker and byte 1 carries the sequence so ordering mistakes are visible.
Uint8List _plainPayload(int seq) {
  final payload = Uint8List(160);
  payload[0] = 0xbc;
  payload[1] = (seq + 1) & 0xFF;
  payload.fillRange(2, 160, 0x5a);
  return payload;
}

Uint8List _plainFrame(int seq) => _sliceFrame(seq, _plainPayload(seq));

class _PullBle extends FakeBleServiceBase {
  _PullBle(this.controller) : super(connectedFlag: true);

  final RecorderController Function() controller;
  final StreamController<List<ScannedDevice>> _scanResults =
      StreamController<List<ScannedDevice>>.broadcast();
  final List<int> downloads = <int>[];
  int responseFrames = 1;
  bool scanRevealed = false;
  bool _closed = false;

  @override
  Stream<List<ScannedDevice>> get scanResults => _scanResults.stream;

  @override
  Stream<String> get logs => const Stream.empty();

  void _emit(int id, Uint8List raw) {
    if (_closed || packetController.isClosed) return;
    packetController.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: RxCmd.transportType,
        cmdId: id,
        payload: Uint8List(0),
      ),
    );
  }

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (_closed) return;
    if (frame.length <= 8 ||
        frame[5] != RxCmd.transportType ||
        frame[6] != RxCmd.fileHeadId) {
      return;
    }
    final raw = Uint8List.fromList(frame);
    final id = readU32Le(raw, 13);
    downloads.add(id);
    // Reveal the recorder MAC while the pull is in flight: after the request
    // went out and before any slice or the publish commit.
    if (!_scanResults.isClosed) {
      _scanResults.add([_device(_rawId, mac: _macAddress)]);
    }
    await _until(
      () => controller().devices.any(
        (d) => d.id == _rawId && d.macAddress == _macAddress,
      ),
      reason: 'scan revealed the MAC',
    );
    scanRevealed = true;
    _emit(RxCmd.fileHeadId, Uint8List(10));
    for (var seq = 0; seq < responseFrames; seq++) {
      _emit(RxCmd.fileSliceId, _plainFrame(seq));
    }
    _emit(RxCmd.fileDoneId, Uint8List(10));
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await packetController.close();
    await connectionController.close();
    if (!_scanResults.isClosed) await _scanResults.close();
  }

  @override
  Future<void> dispose() => close();
}

class _SilentWifi extends WifiExportService {
  _SilentWifi()
    : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  @override
  Future<WifiExportPlan?> pendingBatch() async => null;
}
