// Controller publication contract for the device batch delete task strip.
//
// The device delete batch has two protocol phases: one delete command per
// item (`running`, index / total) and a fresh inventory that proves which
// writes landed (`verifying`). The controller publishes only active phases;
// the tab composes the terminal result from the returned outcome. Ownership
// is taken exactly once per batch: an older batch that lost the slot must not
// overwrite or clear the newer task.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

import '../support/fake_ble_service_base.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory settingsDir;

  setUpAll(() async {
    settingsDir = await Directory.systemTemp.createTemp(
      'anker_device_batch_task_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(settingsDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await settingsDir.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() {
    AppL10n.apply(const Locale('zh'));
    RecorderController.debugDeleteBeforeUnlinkGate = null;
  });

  tearDown(() {
    RecorderController.debugDeleteBeforeUnlinkGate = null;
  });

  test('device batch publishes running 1 of N then one per item without claiming deleted', () async {
    final ble = _FakeBle()
      ..deviceFiles[100] = 60
      ..deviceFiles[101] = 60
      ..deviceFiles[102] = 60;
    final c = _controller(ble)..files = [_entry(100), _entry(101), _entry(102)];
    final writes = <BatchTaskSnapshot?>[];
    final writeStatuses = <String?>[];
    final observed = <BatchTaskSnapshot?>[];
    c.addListener(() => observed.add(c.batchTask));
    ble.onDeleteWrite = (id) {
      writes.add(c.batchTask);
      writeStatuses.add(c.statusMessage);
      ble.deviceFiles.remove(id);
      Future<void>.delayed(const Duration(milliseconds: 5), () {
        if (ble.connectedFlag) ble.emitDeleteAck(success: true);
      });
    };

    final outcome = await c.deleteDeviceFilesConfirmed(const [100, 101, 102]);

    expect(outcome.deleted, 3);
    expect(outcome.failed, isEmpty);
    expect(writes, const <BatchTaskSnapshot>[
      BatchTaskSnapshot(
        kind: BatchTaskKind.deviceDelete,
        phase: BatchTaskPhase.running,
        index: 1,
        total: 3,
      ),
      BatchTaskSnapshot(
        kind: BatchTaskKind.deviceDelete,
        phase: BatchTaskPhase.running,
        index: 2,
        total: 3,
      ),
      BatchTaskSnapshot(
        kind: BatchTaskKind.deviceDelete,
        phase: BatchTaskPhase.running,
        index: 3,
        total: 3,
      ),
    ]);
    expect(writes.map((s) => s!.fraction).toList(), const <double>[
      0.0,
      1 / 3,
      2 / 3,
    ], reason: 'the in-flight item never counts as already deleted');
    final l = AppL10n.current;
    expect(writeStatuses, <String?>[
      l.statusDeletingProgress(1, 3),
      l.statusDeletingProgress(2, 3),
      l.statusDeletingProgress(3, 3),
    ]);
    for (final status in writeStatuses) {
      expect(status, isNotNull);
      expect(
        status,
        isNot(contains('已删除')),
        reason: 'no item is reported deleted before the fresh list confirms it',
      );
    }

    final published = observed.whereType<BatchTaskSnapshot>().toList();
    expect(published, isNotEmpty);
    expect(
      published.every((s) => s.isActive),
      isTrue,
      reason: 'the controller never publishes a terminal phase',
    );
    expect(published.any((s) => s.phase == BatchTaskPhase.verifying), isTrue);
    expect(c.batchTask, isNull);
    expect(observed.last, isNull);
  });

  test('device batch publishes verifying before the confirmation list is requested', () async {
    final ble = _FakeBle()
      ..deviceFiles[100] = 60
      ..deviceFiles[101] = 60
      ..listPageDelay = const Duration(milliseconds: 20);
    final c = _controller(ble)..files = [_entry(100), _entry(101)];
    final events = <BatchTaskSnapshot?>[];
    BatchTaskSnapshot? atListRequest;
    c.addListener(() => events.add(c.batchTask));
    ble.onListRequest = () => atListRequest = c.batchTask;

    final outcome = await c.deleteDeviceFilesConfirmed(const [100, 101]);

    expect(outcome.deleted, 2);
    expect(outcome.failed, isEmpty);
    expect(
      atListRequest,
      const BatchTaskSnapshot(
        kind: BatchTaskKind.deviceDelete,
        phase: BatchTaskPhase.verifying,
      ),
    );
    expect(
      atListRequest!.fraction,
      isNull,
      reason: 'verifying is indeterminate',
    );
    const verifying = BatchTaskSnapshot(
      kind: BatchTaskKind.deviceDelete,
      phase: BatchTaskPhase.verifying,
    );
    final verifyingIndex = events.indexOf(verifying);
    expect(
      verifyingIndex,
      greaterThanOrEqualTo(0),
      reason: 'the verifying snapshot is notified before the list await',
    );
    expect(
      events
          .sublist(0, verifyingIndex)
          .whereType<BatchTaskSnapshot>()
          .every((s) => s.phase == BatchTaskPhase.running),
      isTrue,
    );
    expect(
      events.indexWhere((s) => s == null, verifyingIndex),
      greaterThan(verifyingIndex),
    );
    expect(c.batchTask, isNull);
  });

  test('device batch clears its task on success and on failure', () async {
    final okBle = _FakeBle()
      ..deviceFiles[100] = 60
      ..deviceFiles[101] = 60;
    final ok = _controller(okBle)..files = [_entry(100), _entry(101)];
    final okEvents = <BatchTaskSnapshot?>[];
    ok.addListener(() => okEvents.add(ok.batchTask));

    final okOutcome = await ok.deleteDeviceFilesConfirmed(const [100, 101]);
    expect(okOutcome.deleted, 2);
    expect(okOutcome.failed, isEmpty);
    expect(ok.batchTask, isNull);
    expect(okEvents.last, isNull);
    expect(ok.debugBatchTaskProgressNotifyTimerPending, isFalse);

    final failBle = _FakeBle()
      ..deviceFiles[100] = 60
      ..deviceFiles[101] = 60
      ..rejectDelete = true;
    final fail = _controller(failBle)..files = [_entry(100), _entry(101)];
    final failEvents = <BatchTaskSnapshot?>[];
    fail.addListener(() => failEvents.add(fail.batchTask));

    final failOutcome = await fail.deleteDeviceFilesConfirmed(const [100, 101]);
    expect(failOutcome.deleted, 0);
    expect(failOutcome.failed, <int>[100, 101]);
    expect(
      failOutcome.results.every(
        (r) => r.failure == DeviceDeleteFailure.ackRejected,
      ),
      isTrue,
    );
    expect(fail.batchTask, isNull);
    expect(failEvents.last, isNull);
    expect(fail.debugBatchTaskProgressNotifyTimerPending, isFalse);
    expect(
      failEvents.whereType<BatchTaskSnapshot>().any(
        (s) => s.phase == BatchTaskPhase.verifying,
      ),
      isTrue,
    );
  });

  test('refused or empty device batches publish nothing', () async {
    final ble = _FakeBle()..deviceFiles[100] = 60;
    final c = _controller(ble)..files = [_entry(100)];
    final observed = <BatchTaskSnapshot?>[];
    c.addListener(() => observed.add(c.batchTask));

    final empty = await c.deleteDeviceFilesConfirmed(const <int>[]);
    expect(empty.deleted, 0);
    expect(empty.failed, isEmpty);
    expect(c.batchTask, isNull);
    expect(observed.whereType<BatchTaskSnapshot>(), isEmpty);

    // In-flight ids leave nothing to write: an empty batch again.
    c.deletingDeviceFileIds.add(100);
    final inFlight = await c.deleteDeviceFilesConfirmed(const [100]);
    expect(inFlight.deleted, 0);
    expect(inFlight.failed, isEmpty);
    expect(c.batchTask, isNull);
    expect(observed.whereType<BatchTaskSnapshot>(), isEmpty);
    c.deletingDeviceFileIds.remove(100);

    // Disconnected: refused before any write.
    c.connected = false;
    final offline = await c.deleteDeviceFilesConfirmed(const [100]);
    expect(offline.deleted, 0);
    expect(offline.failed, <int>[100]);
    expect(offline.results.single.failure, DeviceDeleteFailure.notConnected);
    expect(c.batchTask, isNull);
    expect(observed.whereType<BatchTaskSnapshot>(), isEmpty);
    expect(ble.deleteFrames, isEmpty);

    // A live take owns the wire: locked, refused before publish.
    c.connected = true;
    c.recording = true;
    final locked = await c.deleteDeviceFilesConfirmed(const [100]);
    expect(locked.deleted, 0);
    expect(locked.failed, <int>[100]);
    expect(locked.results.single.failure, DeviceDeleteFailure.locked);
    expect(c.batchTask, isNull);
    expect(observed.whereType<BatchTaskSnapshot>(), isEmpty);
    c.recording = false;
  });

  test('single row device delete publishes nothing', () async {
    final ble = _FakeBle()..deviceFiles[100] = 60;
    final c = _controller(ble)..files = [_entry(100)];
    final observed = <BatchTaskSnapshot?>[];
    c.addListener(() => observed.add(c.batchTask));

    final outcome = await c.deleteDeviceFileConfirmed(100);

    expect(outcome.deleted, isTrue);
    expect(outcome.failure, isNull);
    expect(c.batchTask, isNull);
    expect(observed.whereType<BatchTaskSnapshot>(), isEmpty);
  });

  test(
    'overlapping local and device batches keep the newer task until it settles',
    () async {
      final h = _makeOverlap();
      final deviceFuture = h.c.deleteDeviceFilesConfirmed(const [100, 101]);

      // The device batch owns the slot first.
      expect(
        h.c.batchTask,
        const BatchTaskSnapshot(
          kind: BatchTaskKind.deviceDelete,
          phase: BatchTaskPhase.running,
          index: 1,
          total: 2,
        ),
      );
      await _until(
        () => h.deleteWrites.isNotEmpty,
        reason: 'first device delete write issued',
      );

      // The local batch publishes while the device batch waits for its ACK.
      final localFuture = h.c.deleteLocalExports(h.paths);
      await _until(
        () => h.c.batchTask?.kind == BatchTaskKind.localDelete,
        reason: 'local batch took the task slot',
      );
      expect(
        h.c.batchTask,
        const BatchTaskSnapshot(
          kind: BatchTaskKind.localDelete,
          phase: BatchTaskPhase.running,
          index: 1,
          total: 2,
        ),
      );

      // The older device batch's remaining item and verifying step are
      // no-ops for the newer owner.
      _ackDeviceDelete(h, 100);
      await _until(
        () => h.deleteWrites.length == 2,
        reason: 'second device delete write issued',
      );
      expect(
        h.c.batchTask,
        const BatchTaskSnapshot(
          kind: BatchTaskKind.localDelete,
          phase: BatchTaskPhase.running,
          index: 1,
          total: 2,
        ),
        reason: 'the older per-item update must not overwrite the newer task',
      );
      _ackDeviceDelete(h, 101);
      await _until(
        () => h.listRequestSnapshots.isNotEmpty,
        reason: 'device confirmation list requested',
      );
      expect(
        h.listRequestSnapshots.single,
        const BatchTaskSnapshot(
          kind: BatchTaskKind.localDelete,
          phase: BatchTaskPhase.running,
          index: 1,
          total: 2,
        ),
        reason: 'the older verifying publish must not overwrite the newer task',
      );

      // Release the local unlink so both batches can settle.
      h.firstUnlinkGate.complete();
      final deviceOutcome = await deviceFuture;
      expect(deviceOutcome.deleted, 2);
      expect(deviceOutcome.failed, isEmpty);
      final localResult = await localFuture;
      expect(localResult.deleted, 2);
      expect(localResult.failed, isEmpty);
      expect(h.c.batchTask, isNull);
      expect(h.c.debugBatchTaskProgressNotifyTimerPending, isFalse);
      expect(h.unlinkSnapshots, const <BatchTaskSnapshot>[
        BatchTaskSnapshot(
          kind: BatchTaskKind.localDelete,
          phase: BatchTaskPhase.running,
          index: 1,
          total: 2,
        ),
        BatchTaskSnapshot(
          kind: BatchTaskKind.localDelete,
          phase: BatchTaskPhase.running,
          index: 2,
          total: 2,
        ),
      ]);
    },
  );

  test('an older batch can neither update nor clear the newer task', () async {
    final h = _makeOverlap();
    final localFuture = h.c.deleteLocalExports(h.paths);
    await _until(
      () => h.unlinkGateCalls == 1,
      reason: 'first local unlink reached',
    );
    expect(
      h.c.batchTask,
      const BatchTaskSnapshot(
        kind: BatchTaskKind.localDelete,
        phase: BatchTaskPhase.running,
        index: 1,
        total: 2,
      ),
    );

    // The device batch starts second and takes the slot synchronously.
    final deviceFuture = h.c.deleteDeviceFilesConfirmed(const [100, 101]);
    expect(
      h.c.batchTask,
      const BatchTaskSnapshot(
        kind: BatchTaskKind.deviceDelete,
        phase: BatchTaskPhase.running,
        index: 1,
        total: 2,
      ),
    );

    // The older local batch's per-path progress and finally clear are no-ops,
    // even while the newer device batch still waits for its ACK.
    h.firstUnlinkGate.complete();
    final localResult = await localFuture;
    expect(localResult.deleted, 2);
    expect(localResult.failed, isEmpty);
    await _until(
      () => h.deleteWrites.isNotEmpty,
      reason: 'device delete write issued',
    );
    expect(
      h.c.batchTask,
      const BatchTaskSnapshot(
        kind: BatchTaskKind.deviceDelete,
        phase: BatchTaskPhase.running,
        index: 1,
        total: 2,
      ),
      reason: 'the older finally clear must not erase the newer task',
    );
    expect(h.unlinkSnapshots, const <BatchTaskSnapshot>[
      BatchTaskSnapshot(
        kind: BatchTaskKind.localDelete,
        phase: BatchTaskPhase.running,
        index: 1,
        total: 2,
      ),
      BatchTaskSnapshot(
        kind: BatchTaskKind.deviceDelete,
        phase: BatchTaskPhase.running,
        index: 1,
        total: 2,
      ),
    ]);

    _ackDeviceDelete(h, 100);
    await _until(
      () => h.deleteWrites.length == 2,
      reason: 'second device delete write issued',
    );
    expect(
      h.c.batchTask,
      const BatchTaskSnapshot(
        kind: BatchTaskKind.deviceDelete,
        phase: BatchTaskPhase.running,
        index: 2,
        total: 2,
      ),
    );
    _ackDeviceDelete(h, 101);
    await _until(
      () => h.listRequestSnapshots.isNotEmpty,
      reason: 'device confirmation list requested',
    );
    final deviceOutcome = await deviceFuture;
    expect(deviceOutcome.deleted, 2);
    expect(deviceOutcome.failed, isEmpty);
    expect(h.c.batchTask, isNull);
    expect(h.c.debugBatchTaskProgressNotifyTimerPending, isFalse);
  });

  test('dispose clears the task and leaves no notify timer', () async {
    final ble = _FakeBle()
      ..deviceFiles[100] = 60
      ..deviceFiles[101] = 60
      ..autoAckDelete = false;
    final c = _controller(ble)..files = [_entry(100), _entry(101)];
    var notifies = 0;
    c.addListener(() => notifies++);

    final pending = c.deleteDeviceFilesConfirmed(const [100, 101]);
    expect(
      c.batchTask,
      const BatchTaskSnapshot(
        kind: BatchTaskKind.deviceDelete,
        phase: BatchTaskPhase.running,
        index: 1,
        total: 2,
      ),
    );
    await _until(
      () => ble.deleteFrames.isNotEmpty,
      reason: 'delete write reached the wire',
    );

    c.dispose();
    expect(c.batchTask, isNull);
    expect(c.debugBatchTaskProgressNotifyTimerPending, isFalse);
    final atDispose = notifies;

    // The in-flight batch resolves on the aborted ACK without touching the
    // disposed controller or notifying anybody.
    final outcome = await pending;
    expect(outcome.deleted, 0);
    expect(outcome.failed, <int>[100, 101]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(notifies, atDispose);
    expect(c.batchTask, isNull);
    expect(c.debugBatchTaskProgressNotifyTimerPending, isFalse);
  });
}

// ── overlap harness ───────────────────────────────────────────────────────

class _Overlap {
  _Overlap(this.c, this.ble, this.paths);

  final RecorderController c;
  final _FakeBle ble;
  final List<String> paths;
  final List<int> deleteWrites = <int>[];
  final List<BatchTaskSnapshot?> listRequestSnapshots = <BatchTaskSnapshot?>[];
  final List<BatchTaskSnapshot?> unlinkSnapshots = <BatchTaskSnapshot?>[];
  final Completer<void> firstUnlinkGate = Completer<void>();
  int unlinkGateCalls = 0;
}

_Overlap _makeOverlap() {
  final exportDir = Directory.systemTemp.createTempSync('anker_overlap_');
  addTearDown(() {
    RecorderController.debugDeleteBeforeUnlinkGate = null;
    try {
      if (exportDir.existsSync()) exportDir.deleteSync(recursive: true);
    } catch (_) {}
  });
  final ble = _FakeBle()
    ..deviceFiles[100] = 60
    ..deviceFiles[101] = 60
    ..listPageDelay = const Duration(milliseconds: 5);
  final c = _controller(ble, ackQuietWindow: const Duration(milliseconds: 5))
    ..files = [_entry(100), _entry(101)];
  final paths = <String>[];
  for (final id in const [200, 201]) {
    final path = p.join(exportDir.path, '$id.opus');
    File(path).writeAsBytesSync(List<int>.filled(160, 0x11), flush: true);
    paths.add(path);
    c.localPathsByFileId[id] = path;
  }
  c.exportedPaths = List<String>.of(paths);
  final h = _Overlap(c, ble, paths);
  ble.onDeleteWrite = (id) => h.deleteWrites.add(id);
  ble.onListRequest = () => h.listRequestSnapshots.add(c.batchTask);
  final selected = paths.toSet();
  RecorderController.debugDeleteBeforeUnlinkGate = (path) async {
    if (!selected.contains(path)) return;
    final call = h.unlinkGateCalls++;
    h.unlinkSnapshots.add(c.batchTask);
    if (call == 0) await h.firstUnlinkGate.future;
  };
  return h;
}

void _ackDeviceDelete(_Overlap h, int id) {
  h.ble.deviceFiles.remove(id);
  h.ble.emitDeleteAck(success: true);
}

// ── controller helpers ────────────────────────────────────────────────────

RecorderController _controller(
  _FakeBle ble, {
  Duration ackQuietWindow = const Duration(milliseconds: 300),
}) {
  final controller = RecorderController(
    loadPersistedState: false,
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    ble: ble,
    audioProfileSink: (_) async {},
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteAckQuietWindow: ackQuietWindow,
    fileListQuietWindow: const Duration(milliseconds: 20),
    fileListPageTimeout: const Duration(seconds: 8),
    fileListRunTimeout: const Duration(seconds: 20),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const [
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
    ],
  );
  controller
    ..encryptReady = true
    ..connected = true
    ..autoRealtime = false;
  addTearDown(controller.dispose);
  return controller;
}

OfflineFileEntry _entry(int fileId, {int frames = 3}) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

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

// ── fake BLE ─────────────────────────────────────────────────────────────

class _FakeBle extends FakeBleServiceBase {
  final List<List<int>> writes = [];
  final Map<int, int> deviceFiles = {};
  final Set<int> retainOnDelete = {};
  bool autoAckDelete = true;
  bool rejectDelete = false;
  bool removeFileOnDelete = true;
  bool rejectList = false;
  Duration deleteAckDelay = const Duration(milliseconds: 20);
  Duration listPageDelay = const Duration(milliseconds: 5);
  int listRequestCount = 0;

  void Function()? onListRequest;
  void Function(int fileId)? onDeleteWrite;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('not connected');
    writes.add(List<int>.from(frame));
    if (_sameFrame(frame, DeviceCommands.getDeviceInfo())) {
      scheduleMicrotask(() => emitDeviceInfo(false));
      return;
    }
    if (_isListRequest(frame)) {
      listRequestCount++;
      final snapshot = Map<int, int>.of(deviceFiles);
      onListRequest?.call();
      Future<void>.delayed(listPageDelay, () {
        if (!connectedFlag) return;
        if (rejectList) {
          emitRejectedList();
        } else {
          emitListPage(snapshot);
        }
      });
      return;
    }
    if (_isDelete(frame)) {
      final id = _deleteFileId(frame);
      final hook = onDeleteWrite;
      if (hook != null) {
        hook(id);
        return;
      }
      if (autoAckDelete) {
        Future<void>.delayed(deleteAckDelay, () {
          if (!connectedFlag) return;
          if (!rejectDelete &&
              removeFileOnDelete &&
              !retainOnDelete.contains(id)) {
            deviceFiles.remove(id);
          }
          emitDeleteAck(success: !rejectDelete);
        });
      } else if (removeFileOnDelete && !retainOnDelete.contains(id)) {
        deviceFiles.remove(id);
      }
    }
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }

  List<List<int>> get deleteFrames =>
      writes.where(_isDelete).toList(growable: false);

  void emitDeviceInfo(bool recording) {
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

  void emitDeleteAck({required bool success}) {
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
    final data = ByteData(2 + entries.length * 12 + 8);
    data.setUint16(0, entries.length, Endian.little);
    var o = 2;
    for (final entry in entries.entries) {
      data.setUint32(o, entry.key, Endian.little);
      o += 4;
      data.setUint32(o, entry.key + 1, Endian.little);
      o += 4;
      data.setUint32(o, entry.value, Endian.little);
      o += 4;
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
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1B,
        cmdId: 0x0E,
        payload: Uint8List.fromList([0xFF]),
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
