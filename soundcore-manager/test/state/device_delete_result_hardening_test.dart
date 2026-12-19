// Result and failure branches of the device-side delete state machine.
//
// The main device-delete suites cover the happy path and the manual delete
// flow. These cases pin the remaining result branches:
//   * `DeviceDeleteStatus` value equality, hashCode and toString;
//   * the pre-start drain when the delete ACK is rejected and the following
//     start write either fails (candidate stays pending and is rescheduled) or
//     succeeds (the unwritten candidate is retired as superseded);
//   * the normal auto flush when the delete write fails before reaching the
//     wire, and when the confirmation inventory is unusable;
//   * batch deletes that only contain locked rows, a mixed batch on a broken
//     link, a batch queued behind a single delete while the link drops, a batch
//     whose first write is aborted by a drop, and a batch whose confirmation
//     inventory is refused.
//
// Everything runs against a local fake BLE service and a private temp root;
// no device, socket or production port is involved.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';
import '../support/notification_isolation.dart';

late AppTestRoot _root;

/// Fixed local clock so a successful `0x18/82 01` mints a predictable token.
final DateTime _fixedNow = DateTime.now();

int _idCounter = 0;

int _freshFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 3000 + _idCounter++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_delete_result_hardening_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    installNotificationIsolation();
    await AppSettingsStore.debugDrainPendingWrites();
    for (final path in [
      _root.settingsFile.path,
      '${_root.settingsFile.path}.tmp',
      '${_root.settingsFile.path}.legacy.bak',
      '${_root.settingsFile.path}.corrupt.bak',
    ]) {
      try {
        final file = File(path);
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
    if (await _root.exportsDir.exists()) {
      await _root.exportsDir.delete(recursive: true);
    }
  });

  tearDown(() async {
    clearNotificationIsolation();
    await AppSettingsStore.debugDrainPendingWrites();
    if (await _root.exportsDir.exists()) {
      await _root.exportsDir.delete(recursive: true);
    }
  });

  RecorderController makeController(
    _FakeBle ble, {
    Duration flushDelay = const Duration(milliseconds: 20),
    List<Duration> retryDelays = const [
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
    ],
    Duration preStartWait = const Duration(milliseconds: 1200),
  }) {
    final c = RecorderController(
      loadPersistedState: false,
      ble: ble,
      opusSampleProbe: (_) async => OpusSampleVerdict.ok,
      deviceStartProbeTimeout: const Duration(milliseconds: 40),
      deviceDeletePreStartWait: preStartWait,
      deviceDeleteFlushDelay: flushDelay,
      deviceDeleteRetryDelays: retryDelays,
      deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
      fileListQuietWindow: const Duration(milliseconds: 20),
      fileListPageTimeout: const Duration(milliseconds: 200),
      fileListRunTimeout: const Duration(milliseconds: 800),
      clock: () => _fixedNow,
    );
    c
      ..encryptReady = true
      ..connected = true
      ..autoRealtime = false;
    addTearDown(c.dispose);
    return c;
  }

  test('DeviceDeleteStatus compares all three fields and renders its exact '
      'toString', () {
    const a = DeviceDeleteStatus(
      stage: DeviceDeleteStage.kept,
      reason: DeviceDeleteReason.ackRejected,
      localCopyConfirmed: true,
    );
    const same = DeviceDeleteStatus(
      stage: DeviceDeleteStage.kept,
      reason: DeviceDeleteReason.ackRejected,
      localCopyConfirmed: true,
    );
    const otherStage = DeviceDeleteStatus(
      stage: DeviceDeleteStage.pending,
      reason: DeviceDeleteReason.ackRejected,
      localCopyConfirmed: true,
    );
    const otherReason = DeviceDeleteStatus(
      stage: DeviceDeleteStage.kept,
      reason: DeviceDeleteReason.listTimeout,
      localCopyConfirmed: true,
    );
    const otherFlag = DeviceDeleteStatus(
      stage: DeviceDeleteStage.kept,
      reason: DeviceDeleteReason.ackRejected,
      localCopyConfirmed: false,
    );

    expect(a, same);
    expect(a.hashCode, same.hashCode);
    expect(a == otherStage, isFalse);
    expect(a == otherReason, isFalse);
    expect(a == otherFlag, isFalse);
    expect(a.toString(), 'DeviceDeleteStatus(kept, ackRejected, '
        'localCopyConfirmed: true)');
    expect(otherFlag.toString(), 'DeviceDeleteStatus(kept, ackRejected, '
        'localCopyConfirmed: false)');
  });

  test('a rejected drain ACK keeps the candidate when 01 fails and the '
      'rescheduled flush resolves it later', () async {
    final ble = _FakeBle()..deviceFiles[1] = 60;
    final c = makeController(ble, flushDelay: const Duration(milliseconds: 200));
    final id = _freshFileId();
    ble.deviceFiles[id] = 60;
    await _seedAutoCandidate(c, ble, id);
    // Clear the published manifest so an early auto flush that beats the start
    // window cannot write; the drain uses the fresh pre-start inventory.
    c.files = const [];

    final seen = <DeviceDeleteStatus>[];
    void listener() {
      final status = c.deviceDeleteStatusForFileId(id);
      if (status != null) seen.add(status);
    }

    c.addListener(listener);
    addTearDown(() => c.removeListener(listener));

    ble
      ..rejectDelete = true
      ..failStartWrite = true;
    final started = await c.startRecord();

    expect(started, isFalse, reason: 'the 01 write failure aborts the start');
    const rejectedStatus = DeviceDeleteStatus(
      stage: DeviceDeleteStage.kept,
      reason: DeviceDeleteReason.ackRejected,
      localCopyConfirmed: true,
    );
    expect(
      seen,
      contains(rejectedStatus),
      reason: 'the drain rejected ACK is recorded before the 01 failure',
    );
    expect(c.pendingDeviceDeleteCount, 1);
    expect(
      c.deviceDeleteStatusForFileId(id),
      rejectedStatus,
      reason: 'the unwritten candidate is neither removed nor retired',
    );
    expect(ble.deleteFrames, hasLength(1));

    // Recover the write path and restore the published manifest; the flush
    // rescheduled by the failed start must write again and finish the delete.
    ble.rejectDelete = false;
    c.files = [_entry(id, frames: 3)];
    await _until(
      () => ble.deleteFrames.length >= 2 && c.pendingDeviceDeleteCount == 0,
      reason: 'rescheduled flush after the aborted start',
    );
    expect(ble.deleteFrames, hasLength(2));
    expect(
      c.deviceDeleteStatusForFileId(id),
      const DeviceDeleteStatus(
        stage: DeviceDeleteStage.deleted,
        reason: DeviceDeleteReason.confirmed,
        localCopyConfirmed: true,
      ),
    );
  });

  test('a rejected drain ACK followed by a successful 01 retires the '
      'unwritten candidate as superseded', () async {
    final ble = _FakeBle();
    final c = makeController(ble, flushDelay: const Duration(milliseconds: 200));
    final id = _freshFileId();
    ble.deviceFiles[id] = 60;
    await _seedAutoCandidate(c, ble, id);
    c.files = const [];

    final seen = <DeviceDeleteStatus>[];
    void listener() {
      final status = c.deviceDeleteStatusForFileId(id);
      if (status != null) seen.add(status);
    }

    c.addListener(listener);
    addTearDown(() => c.removeListener(listener));

    ble.rejectDelete = true;
    final started = await c.startRecord();

    expect(started, isTrue);
    expect(
      seen,
      contains(
        const DeviceDeleteStatus(
          stage: DeviceDeleteStage.kept,
          reason: DeviceDeleteReason.ackRejected,
          localCopyConfirmed: true,
        ),
      ),
      reason: 'the drain ran and recorded its rejected ACK first',
    );
    expect(c.pendingDeviceDeleteCount, 0);
    expect(ble.deleteFrames, hasLength(1));
    expect(ble.deleteTargets, [id]);
    expect(
      ble.deviceFiles.containsKey(id),
      isTrue,
      reason: 'the device file stays because the rejected delete changed '
          'nothing',
    );
    expect(
      c.deviceDeleteStatusForFileId(id),
      const DeviceDeleteStatus(
        stage: DeviceDeleteStage.kept,
        reason: DeviceDeleteReason.supersededByNewTake,
        localCopyConfirmed: true,
      ),
    );
    await _stopCleanly(c, ble);
  });

  test('a failed delete write keeps the candidate pending until a retry '
      'succeeds', () async {
    final ble = _FakeBle();
    final c = makeController(
      ble,
      flushDelay: const Duration(seconds: 5),
      retryDelays: const [
        Duration(seconds: 5),
        Duration(seconds: 5),
        Duration(seconds: 5),
        Duration(seconds: 5),
      ],
    );
    final id = _freshFileId();
    ble.deviceFiles[id] = 60;
    await _seedAutoCandidate(c, ble, id);
    expect(c.pendingDeviceDeleteCount, 1);

    ble.failDeleteWrite = true;
    await c.retryPendingDeviceDeletes();

    expect(c.pendingDeviceDeleteCount, 1);
    expect(
      c.deviceDeleteStatusForFileId(id),
      const DeviceDeleteStatus(
        stage: DeviceDeleteStage.pending,
        reason: DeviceDeleteReason.disconnected,
        localCopyConfirmed: true,
      ),
    );
    expect(ble.deleteFrames, hasLength(1), reason: 'the failed write attempt');

    ble.failDeleteWrite = false;
    await c.retryPendingDeviceDeletes();
    await _until(
      () => c.pendingDeviceDeleteCount == 0,
      reason: 'retry after the write path recovered',
    );
    expect(ble.deleteFrames, hasLength(2));
    expect(
      c.deviceDeleteStatusForFileId(id),
      const DeviceDeleteStatus(
        stage: DeviceDeleteStage.deleted,
        reason: DeviceDeleteReason.confirmed,
        localCopyConfirmed: true,
      ),
    );
  });

  test('an unusable confirmation inventory resets the written state and '
      'rewrites on retry', () async {
    final ble = _FakeBle()..rejectList = true;
    final c = makeController(
      ble,
      flushDelay: const Duration(seconds: 5),
      retryDelays: const [
        Duration(seconds: 5),
        Duration(seconds: 5),
        Duration(seconds: 5),
        Duration(seconds: 5),
      ],
    );
    final id = _freshFileId();
    ble.deviceFiles[id] = 60;
    await _seedAutoCandidate(c, ble, id);

    await c.retryPendingDeviceDeletes();

    expect(c.pendingDeviceDeleteCount, 1);
    expect(
      c.deviceDeleteStatusForFileId(id),
      const DeviceDeleteStatus(
        stage: DeviceDeleteStage.pending,
        reason: DeviceDeleteReason.listTimeout,
        localCopyConfirmed: true,
      ),
    );
    expect(ble.deleteFrames, hasLength(1));

    ble.rejectList = false;
    await c.retryPendingDeviceDeletes();
    await _until(
      () => c.pendingDeviceDeleteCount == 0,
      reason: 'retry after the inventory recovered',
    );
    expect(
      ble.deleteFrames,
      hasLength(2),
      reason: 'the failed confirmation reset deleteWritten so a second write '
          'went out',
    );
    expect(
      c.deviceDeleteStatusForFileId(id),
      const DeviceDeleteStatus(
        stage: DeviceDeleteStage.deleted,
        reason: DeviceDeleteReason.confirmed,
        localCopyConfirmed: true,
      ),
    );
  });

  test('a batch with only locked rows reports locked and writes nothing', () async {
    final ble = _FakeBle();
    final c = makeController(ble);
    final id = _freshFileId();
    c.files = [_entry(id, frames: 3)];
    c.debugSetRecordingFinalizing('file:$id', true);

    final outcome = await c.deleteDeviceFilesConfirmed([id]);

    expect(outcome.deleted, 0);
    expect(outcome.failed, [id]);
    expect(outcome.results, hasLength(1));
    expect(outcome.results.single.fileId, id);
    expect(outcome.results.single.deleted, isFalse);
    expect(outcome.results.single.failure, DeviceDeleteFailure.locked);
    expect(c.errorMessage, '录音保存后再删除');
    expect(c.statusMessage, '暂时无法删除');
    expect(ble.deleteFrames, isEmpty);
  });

  test('a mixed batch on a broken link reports locked and notConnected '
      'without writing', () async {
    final ble = _FakeBle(connectedFlag: false);
    final c = makeController(ble);
    c.connected = false;
    final lockedId = _freshFileId();
    final unlockedId = _freshFileId();
    c.debugSetRecordingFinalizing('file:$lockedId', true);

    final outcome = await c.deleteDeviceFilesConfirmed([unlockedId, lockedId]);

    expect(outcome.deleted, 0);
    expect(outcome.failed, [lockedId, unlockedId], reason: 'failed is sorted');
    expect(
      {for (final result in outcome.results) result.fileId: result.failure},
      {
        unlockedId: DeviceDeleteFailure.notConnected,
        lockedId: DeviceDeleteFailure.locked,
      },
    );
    expect(c.errorMessage, '未连接；录音保存后再删除');
    expect(ble.deleteFrames, isEmpty);
  });

  test('a batch queued behind a single delete sees the link drop and writes '
      'nothing', () async {
    final ble = _FakeBle()
      ..autoAckDelete = false
      ..removeFileOnDelete = false;
    final c = makeController(ble);
    final firstId = _freshFileId();
    final secondId = _freshFileId();
    c.files = [_entry(firstId, frames: 3), _entry(secondId, frames: 3)];

    final single = c.deleteDeviceFileConfirmed(firstId);
    await _until(
      () => ble.deleteFrames.length == 1 && c.isDeletingDeviceFile(firstId),
      reason: 'the single delete owns the serial lock while awaiting its ACK',
    );

    final batch = c.deleteDeviceFilesConfirmed([secondId]);
    expect(
      c.isDeletingDeviceFile(secondId),
      isTrue,
      reason: 'the batch claimed its id before waiting on the lock',
    );

    ble.emitConnection(false);
    final singleOutcome = await single;
    final batchOutcome = await batch;

    expect(singleOutcome.deleted, isFalse);
    expect(singleOutcome.failure, DeviceDeleteFailure.disconnected);
    expect(batchOutcome.deleted, 0);
    expect(batchOutcome.failed, [secondId]);
    expect(batchOutcome.results.single.fileId, secondId);
    expect(batchOutcome.results.single.deleted, isFalse);
    expect(batchOutcome.results.single.failure, DeviceDeleteFailure.notConnected);
    expect(
      ble.deleteFrames,
      hasLength(1),
      reason: 'the queued batch must not write after the link dropped',
    );
    expect(ble.deleteTargets, [firstId]);
  });

  test('a link drop after the first batch write aborts the batch before the '
      'second write', () async {
    final ble = _FakeBle()..autoAckDelete = false;
    final c = makeController(ble);
    final firstId = _freshFileId();
    final secondId = _freshFileId();
    c.files = [_entry(firstId, frames: 3), _entry(secondId, frames: 3)];
    ble.onDeleteWrite = (fileId) {
      if (ble.deleteFrames.length == 1) {
        Timer.run(() => ble.emitConnection(false));
      }
    };

    final outcome = await c.deleteDeviceFilesConfirmed([firstId, secondId]);

    expect(outcome.deleted, 0);
    expect(outcome.failed, [firstId, secondId]);
    expect(
      {for (final result in outcome.results) result.fileId: result.failure},
      {
        firstId: DeviceDeleteFailure.disconnected,
        secondId: DeviceDeleteFailure.disconnected,
      },
    );
    expect(ble.deleteFrames, hasLength(1));
    expect(ble.deleteTargets, [firstId]);
    expect(c.errorMessage, '2 个录音未确认删除，请刷新后重试');
    expect(c.statusMessage, '删除结果未确认');
  });

  test('a refused batch confirmation inventory leaves the id unconfirmed', () async {
    final ble = _FakeBle()..rejectList = true;
    final c = makeController(ble);
    final id = _freshFileId();
    ble.deviceFiles[id] = 60;
    c.files = [_entry(id, frames: 3)];

    final outcome = await c.deleteDeviceFilesConfirmed([id]);

    expect(outcome.deleted, 0);
    expect(outcome.failed, [id]);
    expect(outcome.results.single.fileId, id);
    expect(outcome.results.single.deleted, isFalse);
    expect(outcome.results.single.failure, DeviceDeleteFailure.disconnected);
    expect(c.errorMessage, '1 个录音未确认删除，请刷新后重试');
    expect(ble.deleteFrames, hasLength(1));
  });
}

OfflineFileEntry _entry(int fileId, {required int frames}) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

int _takeTokenFor(_FakeBle ble) =>
    _fixedNow.millisecondsSinceEpoch + ble.successfulStartWrites - 1;

/// Creates one real App-owned auto-delete candidate without a BLE stream:
/// idle probe → start → live state → App stop → 1A0A done.
Future<void> _seedAutoCandidate(
  RecorderController c,
  _FakeBle ble,
  int fileId,
) async {
  ble.deviceInfoRecording = false;
  expect(await c.startRecord(), isTrue, reason: 'seed take starts');
  final takeToken = _takeTokenFor(ble);
  await _root.exportsDir.create(recursive: true);
  final path = p.join(_root.exportsDir.path, '$fileId.opus');
  await File(path).writeAsBytes(List<int>.filled(480, 0x11), flush: true);
  c.files = [_entry(fileId, frames: 3)];

  c.handleRealtimeStateForTesting(
    RealtimeStreamState(
      active: true,
      fileId: fileId,
      path: path,
      bytesReceived: 480,
      takeToken: takeToken,
    ),
  );
  await c.stopRecord();
  ble.emitStatus(0);
  await _until(() => !c.recording, reason: 'device confirmed stop');
  c.handleRealtimeStateForTesting(
    RealtimeStreamState(
      fileId: fileId,
      path: path,
      bytesReceived: 480,
      finalizeReason: 'done',
      takeToken: takeToken,
    ),
  );
  await _until(
    () => c.pendingDeviceDeleteCount == 1,
    reason: 'auto candidate enqueued',
  );
}

Future<void> _stopCleanly(RecorderController c, _FakeBle ble) async {
  await c.stopRecord();
  ble.emitStatus(0);
  await _until(() => !c.recording, reason: 'take stopped for cleanup');
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 4),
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

class _FakeBle extends FakeBleServiceBase {
  _FakeBle({super.connectedFlag});

  final List<List<int>> writes = [];

  /// Device-side inventory answered for each `1B/0E` request.
  final Map<int, int> deviceFiles = {};

  bool? deviceInfoRecording = false;
  bool autoAckDelete = true;
  bool rejectDelete = false;
  bool removeFileOnDelete = true;
  bool rejectList = false;
  bool failDeleteWrite = false;
  bool failStartWrite = false;
  int successfulStartWrites = 0;
  int listRequestCount = 0;
  void Function(int fileId)? onDeleteWrite;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    if (_sameFrame(frame, DeviceCommands.getDeviceInfo())) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        Timer.run(() => emitDeviceInfo(recording));
      }
      return;
    }
    if (_sameFrame(frame, DeviceCommands.startRecord())) {
      if (failStartWrite) throw StateError('synthetic start write failure');
      successfulStartWrites++;
      return;
    }
    if (_isListRequest(frame)) {
      listRequestCount++;
      final snapshot = Map<int, int>.of(deviceFiles);
      Timer.run(() {
        if (packetController.isClosed || !connectedFlag) return;
        if (rejectList) {
          emitRejectedList();
        } else {
          // A sentinel entry keeps a confirmation page non-empty after the
          // deleted id is gone, so one list proves the omission.
          emitListPage({999: 20, ...snapshot});
        }
      });
      return;
    }
    if (_isDelete(frame)) {
      final id = _deleteFileId(frame);
      if (failDeleteWrite) throw StateError('synthetic delete write failure');
      onDeleteWrite?.call(id);
      if (autoAckDelete) {
        Timer.run(() {
          if (packetController.isClosed || !connectedFlag) return;
          if (!rejectDelete && removeFileOnDelete) deviceFiles.remove(id);
          emitDeleteAck(success: !rejectDelete);
        });
      } else if (removeFileOnDelete && !rejectDelete) {
        deviceFiles.remove(id);
      }
      return;
    }
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }

  List<List<int>> get deleteFrames =>
      writes.where(_isDelete).toList(growable: false);

  List<int> get deleteTargets => deleteFrames.map(_deleteFileId).toList();

  void emitDeviceInfo(bool recording) {
    if (packetController.isClosed) return;
    final raw = Uint8List(66);
    raw[9] = 0;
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

  void emitStatus(int status) {
    if (packetController.isClosed) return;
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

  void emitDeleteAck({required bool success}) {
    if (packetController.isClosed) return;
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: success ? 1 : 0,
        cmdType: 0x1A,
        cmdId: 0x10,
        payload: Uint8List(0),
      ),
    );
  }

  void emitListPage(Map<int, int> entries) {
    if (packetController.isClosed) return;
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

  void emitRejectedList() {
    if (packetController.isClosed) return;
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1B,
        cmdId: 0x0E,
        payload: Uint8List.fromList(const [0xFF]),
      ),
    );
  }
}

bool _isListRequest(List<int> frame) =>
    frame.length >= 7 && frame[5] == 0x1B && frame[6] == 0x0E;

bool _isDelete(List<int> frame) =>
    frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x10;

int _deleteFileId(List<int> frame) =>
    frame[9] | (frame[10] << 8) | (frame[11] << 16) | (frame[12] << 24);

bool _sameFrame(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
