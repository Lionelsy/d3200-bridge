// Adversarial tests for the automatic device-delete local-copy gate at the
// three places it must hold: the enqueue point of a realtime take, the
// offline-completion decision for a finalize tail, and the synchronous wire
// guard before `1A/10`. A provenance record naming another recorder (or no
// longer matching the disk) keeps the device file and writes no delete frame.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_policy.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

const String _macUpperB = '11:22:33:44:55:66';
const String _ownerA = 'mac:00:7f:1d:3e:5b:97';
const String _ownerB = 'mac:11:22:33:44:55:66';
const String _rawB = 'dev-b';

const int _frameBytes = 160;
const int _takeBytes = 3 * _frameBytes;
const int _takeUnits = 3 * OfflineFileEntry.listUnitsPerFrame;

final DateTime _fixedNow = DateTime.now();

late AppTestRoot _root;
final List<RecorderController> _controllers = <RecorderController>[];
final List<_GateBle> _bles = <_GateBle>[];
final List<ExportProvenanceIndex> _indexes = <ExportProvenanceIndex>[];
int _indexCounter = 0;
int _fileIdCounter = 0;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_delete_local_paths_');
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
    await _tearDownScenario();
  });

  tearDown(() async {
    await _tearDownScenario();
  });

  test('a foreign provenance record at the checkpoint path keeps the '
      'candidate from being queued', () async {
    final index = await _loadedIndex();
    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      flushDelay: const Duration(seconds: 10),
      loader: () async =>
          (bound: true, device: _device(_rawB, mac: _macUpperB), info: null),
    );
    await _until(
      () => c.activeDevice?.id == _rawB,
      reason: 'recorder installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    final fileId = _newFileId();
    ble.deviceFiles[fileId] = _takeUnits;
    final seeded = await _seedActiveOnly(c, ble, fileId);
    _rewriteOwner(index, seeded.path, _ownerA);

    _postDone(c, seeded, fileId);
    await _until(
      () => c.deviceDeleteStatusForFileId(fileId) != null,
      reason: 'decision recorded',
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));

    expect(
      c.pendingDeviceDeleteIds,
      isEmpty,
      reason: 'a foreign record at the checkpoint path blocks enqueueing',
    );
    expect(c.pendingDeviceDeleteCount, 0);
    expect(ble.deleteFrames, isEmpty);
    expect(ble.deleteCount(fileId), 0);
    final status = c.deviceDeleteStatusForFileId(fileId);
    expect(status, isNotNull);
    expect(status!.stage, DeviceDeleteStage.kept);
    expect(status.reason, DeviceDeleteReason.localIncomplete);
    expect(status.localCopyConfirmed, isFalse);
    expect(File(seeded.path).existsSync(), isTrue);
  });

  test('a foreign record with a longer device manifest does not start an '
      'offline completion pull', () async {
    const policy = DeviceDeletePolicy();
    DeviceDeleteFacts facts({required bool owned}) => DeviceDeleteFacts(
      autoDeleteEnabled: true,
      hasAppTake: true,
      appStopRequested: true,
      takePaused: false,
      takeInterrupted: false,
      takeFileId: 42,
      finalFileId: 42,
      bytesReceived: _takeBytes,
      sequenceGaps: 0,
      resumedSession: false,
      integritySuspect: false,
      opusExists: true,
      opusLength: _takeBytes,
      devicePayloadBytes: _takeBytes + _frameBytes,
      currentlyRecording: false,
      realtimeActive: false,
      localCopyOwned: owned,
    );
    expect(
      policy.needsOfflineCompletion(facts(owned: false)),
      isFalse,
      reason: 'a foreign local copy never authorizes an offline completion',
    );
    expect(
      policy.needsOfflineCompletion(facts(owned: true)),
      isTrue,
      reason: 'an owned copy with a finalize tail requests the pull',
    );

    final index = await _loadedIndex();
    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      loader: () async =>
          (bound: true, device: _device(_rawB, mac: _macUpperB), info: null),
      flushDelay: const Duration(seconds: 10),
    );
    await _until(
      () => c.activeDevice?.id == _rawB,
      reason: 'recorder installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    c.autoRealtime = false;
    final fileId = _newFileId();
    final seeded = await _seedSeamTake(c, ble, fileId, index);
    expect(seeded.record.deviceId, _ownerB);

    _rewriteOwner(index, seeded.path, _ownerA);
    // A finalize tail makes the device manifest longer than the live mirror.
    ble.deviceFiles[fileId] = _takeUnits + OfflineFileEntry.listUnitsPerFrame;
    await c.listFiles();
    await _until(() => c.deviceLibraryLoaded, reason: 'inventory completed');
    await c.retryPendingDeviceDeletes();
    await Future<void>.delayed(const Duration(milliseconds: 250));

    expect(
      c.offlineDeleteClaimCount,
      0,
      reason: 'no offline completion is started for a foreign local copy',
    );
    expect(c.pendingDeviceDeleteCount, 0);
    expect(ble.deleteFrames, isEmpty);
    expect(ble.deleteCount(fileId), 0);
    expect(ble.pullRequests(fileId), 0);
    final status = c.deviceDeleteStatusForFileId(fileId);
    expect(status, isNotNull);
    expect(status!.stage, DeviceDeleteStage.kept);
    expect(status.reason, DeviceDeleteReason.localIncomplete);
    expect(status.localCopyConfirmed, isFalse);
  });

  test('a candidate whose record becomes another recorder own before the '
      'permit check is refused at the wire guard', () async {
    final index = await _loadedIndex();
    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      flushDelay: const Duration(milliseconds: 20),
      loader: () async =>
          (bound: true, device: _device(_rawB, mac: _macUpperB), info: null),
    );
    await _until(
      () => c.activeDevice?.id == _rawB,
      reason: 'recorder installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    final fileId = _newFileId();
    ble.deviceInfoRecording = false;
    expect(await c.startRecord(), isTrue);
    final takeToken = _takeTokenFor(ble);
    final path = _root.exportPath(fileId);
    File(path).parent.createSync(recursive: true);
    File(path)
        .writeAsBytesSync(List<int>.filled(_takeBytes, 0x11), flush: true);
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: fileId,
        path: path,
        bytesReceived: _takeBytes,
        takeToken: takeToken,
      ),
    );
    await c.stopRecord();
    ble.deviceFiles[fileId] = _takeUnits;
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'device confirmed stop');
    await _awaitInventoryQuiet(c, ble);

    // A second inventory page keeps the wire busy while the delete frame
    // is queued behind the held page write.
    for (var i = 0; i < 11; i++) {
      ble.deviceFiles[_newFileId()] = _takeUnits;
    }
    final gate = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    ble.listWriteGate = gate;
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        fileId: fileId,
        path: path,
        bytesReceived: _takeBytes,
        finalizeReason: 'done',
        takeToken: takeToken,
      ),
    );
    await _until(
      () => ble.heldListWrites >= 1,
      reason: 'the post-done inventory write is held open',
    );
    await _until(
      () => c.pendingWireWrites >= 2 || ble.deleteCount(fileId) > 0,
      timeout: const Duration(seconds: 4),
      reason: 'the delete frame is queued behind the held inventory write',
    );
    expect(
      ble.deleteCount(fileId),
      0,
      reason: 'the delete frame has not reached the platform write yet',
    );
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 1);

    final record = index.recordFor(path);
    expect(record, isNotNull);
    expect(record!.deviceId, _ownerB);
    index.recordVerified(
      path: path,
      role: record.role,
      origin: record.origin,
      identity: record.identity,
      sourceVersion: record.sourceVersion,
      sourceBytes: record.sourceBytes,
      deviceId: _ownerA,
      bytes: record.bytes,
      modifiedUs: record.modifiedUs,
      changedUs: record.changedUs,
      sampleDigest: record.sampleDigest,
      liveToken: record.liveToken,
    );

    gate.complete();
    await _until(
      () => c.pendingWireWrites == 0 && c.pendingDeviceDeleteCount == 0,
      timeout: const Duration(seconds: 5),
      reason: 'the refused delete settled',
    );
    await Future<void>.delayed(const Duration(milliseconds: 120));

    expect(
      ble.deleteCount(fileId),
      0,
      reason: 'the wire guard refused the delete after the owner changed',
    );
    expect(ble.deleteFrames, isEmpty);
    expect(File(path).existsSync(), isTrue);
    final status = c.deviceDeleteStatusForFileId(fileId);
    expect(status, isNotNull);
    expect(status!.stage, DeviceDeleteStage.kept);
    expect(status.reason, DeviceDeleteReason.localIncomplete);
    expect(status.localCopyConfirmed, isFalse);
  });

  test('a link loss after the record becomes another recorder own reports '
      'the candidate as not confirmed', () async {
    final index = await _loadedIndex();
    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      flushDelay: const Duration(milliseconds: 20),
      loader: () async =>
          (bound: true, device: _device(_rawB, mac: _macUpperB), info: null),
    );
    await _until(
      () => c.activeDevice?.id == _rawB,
      reason: 'recorder installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    final fileId = _newFileId();
    ble.deviceInfoRecording = false;
    expect(await c.startRecord(), isTrue);
    final takeToken = _takeTokenFor(ble);
    final path = _root.exportPath(fileId);
    File(path).parent.createSync(recursive: true);
    File(path)
        .writeAsBytesSync(List<int>.filled(_takeBytes, 0x11), flush: true);
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: fileId,
        path: path,
        bytesReceived: _takeBytes,
        takeToken: takeToken,
      ),
    );
    await c.stopRecord();
    ble.deviceFiles[fileId] = _takeUnits;
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'device confirmed stop');
    await _awaitInventoryQuiet(c, ble);

    for (var i = 0; i < 11; i++) {
      ble.deviceFiles[_newFileId()] = _takeUnits;
    }
    final gate = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    ble.listWriteGate = gate;
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        fileId: fileId,
        path: path,
        bytesReceived: _takeBytes,
        finalizeReason: 'done',
        takeToken: takeToken,
      ),
    );
    await _until(
      () => ble.heldListWrites >= 1,
      reason: 'the post-done inventory write is held open',
    );
    await _until(
      () => c.pendingWireWrites >= 2 || ble.deleteCount(fileId) > 0,
      timeout: const Duration(seconds: 4),
      reason: 'the delete frame is queued behind the held inventory write',
    );
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 1);

    final record = index.recordFor(path);
    expect(record, isNotNull);
    expect(record!.deviceId, _ownerB);
    index.recordVerified(
      path: path,
      role: record.role,
      origin: record.origin,
      identity: record.identity,
      sourceVersion: record.sourceVersion,
      sourceBytes: record.sourceBytes,
      deviceId: _ownerA,
      bytes: record.bytes,
      modifiedUs: record.modifiedUs,
      changedUs: record.changedUs,
      sampleDigest: record.sampleDigest,
      liveToken: record.liveToken,
    );

    // The link is gone when the queued delete reaches the wire guard.
    ble.connectedFlag = false;
    c.connected = false;
    gate.complete();
    await _until(
      () => c.pendingWireWrites == 0,
      timeout: const Duration(seconds: 5),
      reason: 'the refused delete settled',
    );
    await Future<void>.delayed(const Duration(milliseconds: 120));

    expect(
      ble.deleteCount(fileId),
      0,
      reason: 'a lost link never writes the queued delete',
    );
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 1);
    final status = c.deviceDeleteStatusForFileId(fileId);
    expect(status, isNotNull);
    expect(status!.stage, DeviceDeleteStage.pending);
    expect(status.reason, DeviceDeleteReason.disconnected);
    expect(status.localCopyConfirmed, isFalse);
  });
}

// ── scenarios ────────────────────────────────────────────────────────────

Future<ExportProvenanceIndex> _loadedIndex() async {
  final index = ExportProvenanceIndex(
    enabled: true,
    debugFile: File(
      p.join(_root.root.path, 'export_provenance_gate_${_indexCounter++}.json'),
    ),
  );
  _indexes.add(index);
  await index.load();
  return index;
}

Future<({String path, int takeToken, ExportProvenanceRecord record})>
_seedSeamTake(
  RecorderController c,
  _GateBle ble,
  int fileId,
  ExportProvenanceIndex index,
) async {
  ble.deviceInfoRecording = false;
  expect(await c.startRecord(), isTrue);
  final takeToken = _takeTokenFor(ble);
  final path = _root.exportPath(fileId);
  File(path).parent.createSync(recursive: true);
  File(path).writeAsBytesSync(List<int>.filled(_takeBytes, 0x11), flush: true);
  c.handleRealtimeStateForTesting(
    RealtimeStreamState(
      active: true,
      fileId: fileId,
      path: path,
      bytesReceived: _takeBytes,
      takeToken: takeToken,
    ),
  );
  await c.stopRecord();
  ble.emitStatus(0);
  await _until(() => !c.recording, reason: 'device confirmed stop');
  await _awaitInventoryQuiet(c, ble);
  c.handleRealtimeStateForTesting(
    RealtimeStreamState(
      fileId: fileId,
      path: path,
      bytesReceived: _takeBytes,
      finalizeReason: 'done',
      takeToken: takeToken,
    ),
  );
  await _until(
    () => c.pendingDeviceDeleteCount == 1,
    reason: 'candidate queued',
  );
  final record = index.recordFor(path);
  expect(record, isNotNull, reason: 'the live open created a record');
  return (path: path, takeToken: takeToken, record: record!);
}

/// Active state only, with the local file written and the manifest not yet
/// announced. The caller installs the final record owner and posts `done`.
Future<({String path, int takeToken})> _seedActiveOnly(
  RecorderController c,
  _GateBle ble,
  int fileId,
) async {
  ble.deviceInfoRecording = false;
  expect(await c.startRecord(), isTrue);
  final takeToken = _takeTokenFor(ble);
  final path = _root.exportPath(fileId);
  File(path).parent.createSync(recursive: true);
  File(path).writeAsBytesSync(List<int>.filled(_takeBytes, 0x11), flush: true);
  c.handleRealtimeStateForTesting(
    RealtimeStreamState(
      active: true,
      fileId: fileId,
      path: path,
      bytesReceived: _takeBytes,
      takeToken: takeToken,
    ),
  );
  await c.stopRecord();
  ble.emitStatus(0);
  await _until(() => !c.recording, reason: 'device confirmed stop');
  await _awaitInventoryQuiet(c, ble);
  return (path: path, takeToken: takeToken);
}

void _postDone(
  RecorderController c,
  ({String path, int takeToken}) seeded,
  int fileId,
) {
  c.handleRealtimeStateForTesting(
    RealtimeStreamState(
      fileId: fileId,
      path: seeded.path,
      bytesReceived: _takeBytes,
      finalizeReason: 'done',
      takeToken: seeded.takeToken,
    ),
  );
}

void _rewriteOwner(ExportProvenanceIndex index, String path, String? deviceId) {
  final rec = index.recordFor(path);
  expect(rec, isNotNull, reason: 'record to rewrite exists');
  final fp = LocalFileFingerprint.capture(path, expectedLength: rec!.bytes);
  expect(fp, isNotNull, reason: 'the local file can be fingerprinted');
  index.recordVerified(
    path: path,
    role: rec.role,
    origin: rec.origin,
    identity: rec.identity,
    sourceVersion: rec.sourceVersion,
    sourceBytes: rec.sourceBytes,
    deviceId: deviceId,
    bytes: rec.bytes,
    modifiedUs: rec.modifiedUs,
    changedUs: rec.changedUs,
    sampleDigest: rec.sampleDigest,
    liveToken: rec.liveToken,
  );
}

// ── helpers ──────────────────────────────────────────────────────────────

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 12000 + _fileIdCounter++;
}

int _takeTokenFor(_GateBle ble) =>
    _fixedNow.millisecondsSinceEpoch + ble.successfulStartWrites - 1;

ScannedDevice _device(String id, {String? mac}) => ScannedDevice(
  id: id,
  name: 'soundcore Work',
  rssi: -50,
  macAddress: mac,
  productCode: 'D3200',
  isD3200: true,
);

_GateBle _newBle() {
  final ble = _GateBle();
  _bles.add(ble);
  return ble;
}

RecorderController _controller({
  required _GateBle ble,
  required ExportProvenanceIndex index,
  required PersistedDeviceLoader loader,
  Duration flushDelay = const Duration(milliseconds: 20),
}) {
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    exportProvenance: index,
    audioProfileSink: (_) async {},
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    persistedDeviceLoader: loader,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeletePreStartWait: const Duration(milliseconds: 1500),
    deviceDeleteFlushDelay: flushDelay,
    deviceDeleteRetryDelays: const [
      Duration(milliseconds: 40),
      Duration(milliseconds: 40),
      Duration(milliseconds: 40),
    ],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
    clock: () => _fixedNow,
  );
  c
    ..encryptReady = true
    ..connected = true;
  _controllers.add(c);
  return c;
}

Future<void> _awaitInventoryQuiet(RecorderController c, _GateBle ble) async {
  final start = DateTime.now();
  var seen = ble.listRequestCount;
  var quietSince = start;
  while (true) {
    final now = DateTime.now();
    if (now.difference(start) > const Duration(seconds: 5)) {
      fail('timed out waiting for the device inventory to settle');
    }
    final count = ble.listRequestCount;
    if (count != seen || c.deviceFilesLoading) {
      seen = count;
      quietSince = now;
    } else if (now.difference(quietSince) >=
        const Duration(milliseconds: 120)) {
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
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

Future<void> _tearDownScenario() async {
  for (final c in List<RecorderController>.of(_controllers)) {
    _controllers.remove(c);
    try {
      c.dispose();
    } catch (_) {}
  }
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(Duration.zero);
  }
  await ExportProvenanceIndex.debugDrainPendingWrites();
  for (final ble in List<_GateBle>.of(_bles)) {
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
  try {
    final exports = _root.exportsDir;
    if (exports.existsSync()) exports.deleteSync(recursive: true);
  } catch (_) {}
}

class _GateBle extends FakeBleServiceBase {
  final StreamController<List<ScannedDevice>> _scanResults =
      StreamController<List<ScannedDevice>>.broadcast();
  final List<List<int>> writes = <List<int>>[];
  final Map<int, int> deviceFiles = <int, int>{};

  bool? deviceInfoRecording = false;
  int successfulStartWrites = 0;
  int listRequestCount = 0;
  int heldListWrites = 0;
  bool _deleteSeen = false;
  bool _closed = false;

  Completer<void>? listWriteGate;

  @override
  Stream<List<ScannedDevice>> get scanResults => _scanResults.stream;

  @override
  Stream<String> get logs => const Stream.empty();

  void emitScan(List<ScannedDevice> devices) {
    if (!_scanResults.isClosed) _scanResults.add(devices);
  }

  List<List<int>> get deleteFrames => writes
      .where((f) => f.length >= 7 && f[5] == 0x1A && f[6] == 0x10)
      .toList();

  int deleteCount(int fileId) => deleteFrames
      .where(
        (f) => f.length >= 13 && readU32Le(Uint8List.fromList(f), 9) == fileId,
      )
      .length;

  int pullRequests(int fileId) => writes
      .where(
        (f) =>
            f.length >= 17 &&
            f[5] == 0x1A &&
            f[6] == 0x07 &&
            readU32Le(Uint8List.fromList(f), 13) == fileId,
      )
      .length;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (_closed) return;
    if (!connectedFlag) throw StateError('not connected');
    writes.add(List<int>.from(frame));
    final type = frame.length >= 7 ? frame[5] & 0xFF : -1;
    final id = frame.length >= 7 ? frame[6] & 0xFF : -1;
    if (type == 0x2E && id == 0x01) {
      // ECDH handshake: answer with a fixed key pair so the link can encrypt.
      final raw = Uint8List(106);
      raw[9] = 1;
      Timer.run(() {
        if (_closed || packetController.isClosed) return;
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
    if (_sameFrame(frame, DeviceCommands.getDeviceInfo())) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        Timer.run(() => emitDeviceInfo(recording));
      }
      return;
    }
    if (_sameFrame(frame, DeviceCommands.startRecord())) {
      successfulStartWrites++;
      return;
    }
    if (type == 0x1B && id == 0x0E) {
      listRequestCount++;
      final page = frame.length < 11 ? 0 : frame[9] | (frame[10] << 8);
      final entries = _pageEntries(page);
      Timer.run(() => emitListPage(entries));
      if (page >= 1) {
        final gate = listWriteGate;
        if (gate != null) {
          heldListWrites++;
          try {
            await gate.future;
          } finally {
            heldListWrites--;
          }
        }
      }
      return;
    }
    if (type == 0x1A && id == 0x10 && frame.length >= 13) {
      final fileId = readU32Le(Uint8List.fromList(frame), 9);
      _deleteSeen = true;
      deviceFiles.remove(fileId);
      Timer.run(() => emitDeleteAck());
      return;
    }
  }

  void emitDeviceInfo(bool recording) {
    if (_closed || packetController.isClosed) return;
    final raw = Uint8List(66);
    raw[10] = 8;
    raw[11] = 1;
    raw[59] = recording ? 1 : 0;
    packetController.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: 0x01,
        cmdId: 0x01,
        payload: Uint8List(0),
      ),
    );
  }

  void emitDeleteAck() {
    if (_closed || packetController.isClosed) return;
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x10,
        payload: Uint8List(0),
      ),
    );
  }

  List<MapEntry<int, int>> _pageEntries(int page) {
    final entries = deviceFiles.entries.toList(growable: false);
    final start = page * 10;
    if (start >= entries.length) return const [];
    final end = start + 10 < entries.length ? start + 10 : entries.length;
    return entries.sublist(start, end);
  }

  void emitListPage(List<MapEntry<int, int>> pageEntries) {
    if (_closed || packetController.isClosed) return;
    final entries = <int, int>{
      if (_deleteSeen) 1: 20,
      for (final entry in pageEntries) entry.key: entry.value,
    };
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
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1B,
        cmdId: 0x0E,
        payload: data.buffer.asUint8List(),
      ),
    );
  }

  void emitRecordStatus(int fileId) {
    if (_closed || packetController.isClosed) return;
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x06,
        payload: u32Le(fileId),
      ),
    );
  }

  void emitStatus(int status) {
    if (_closed || packetController.isClosed) return;
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x18,
        cmdId: 0x82,
        payload: Uint8List.fromList([status]),
      ),
    );
  }

  void emitFileDone() {
    if (_closed || packetController.isClosed) return;
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x0A,
        payload: Uint8List(0),
      ),
    );
  }

  /// One 1A08 slice frame: 9-byte prefix + [seq u32][flags][160 B payload].
  void emitSlice(int seq) {
    if (_closed || packetController.isClosed) return;
    final raw = Uint8List(9 + 4 + 1 + _frameBytes);
    raw.setRange(9, 13, u32Le(seq));
    raw[13] = 0;
    for (var i = 14; i < raw.length; i++) {
      raw[i] = i == 14 ? 0xBC : 0;
    }
    packetController.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x08,
        payload: Uint8List(0),
      ),
    );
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

bool _sameFrame(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
