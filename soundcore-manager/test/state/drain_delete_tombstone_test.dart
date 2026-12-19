// Gate: the pre-start delete drain must tombstone a queued `1A/10` when the
// device reports the candidate's file id for a take (1A06) while the start
// still owns the drain window. A candidate that is *not* reused must still be
// written before `0x18/82 01`, as the pre-start drain always did.
//
// Two levels, both offline and deterministic:
//
//  * `WireArbiter` alone. Its `stillValid` contract is what makes the fix
//    possible: `null` is unconditional (the old drain behaviour), an identity
//    guard is re-evaluated when the job becomes head, and a false guard drops
//    the frame with `WireWriteCancelled` without writing it.
//  * Controller + the real arbiter. The shared fake BLE in the other delete
//    suites resolves `writeCommand` immediately, so a queued `1A/10` never
//    stays in the arbiter long enough for its guard to matter. Here the fake
//    holds the *platform write* of a second inventory page (1B/0E) until the
//    test releases it. That keeps the arbiter busy while the drain enqueues its
//    `1A/10`; `pendingWireWrites` (the controller's read-only test seam) then
//    proves the frame is queued, and `emitRecordStatus` drives the real 1A06
//    packet path.
//
// Nothing here simulates a recorder: the device-side timing (whether a real
// D3200 reuses an id, whether it sends 1A06 during a start) is unproven and is
// deliberately not asserted.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/ble/wire_arbiter.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _testRoot;
late Directory _settingsDir;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('r4_drain_tombstone_');
    _settingsDir = await Directory.systemTemp.createTemp(
      'r4_drain_tombstone_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await _settingsDir.delete(recursive: true);
    } catch (_) {}
    await removeAppTestRoot(_testRoot);
  });

  tearDown(() async {
    final dir = await _exportsDir();
    for (final id in _usedFileIds) {
      for (final suffix in const ['.opus', '.opus.bin', '.wav', '.wav.part']) {
        try {
          final file = File(p.join(dir.path, '$id$suffix'));
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
    }
    _usedFileIds.clear();
  });

  // ── WireArbiter: what the drain's guard relies on ─────────────────────

  group('WireArbiter stillValid', () {
    test('a delete frame without a guard is written even after its candidate '
        'was removed (negative control for the old drain)', () async {
      final written = <List<int>>[];
      final release = Completer<void>();
      final arbiter = WireArbiter((frame) async {
        written.add(List<int>.from(frame));
        if (written.length == 1) await release.future;
      });

      final candidate = Object();
      final pending = <int, Object>{7: candidate};
      final first = arbiter.write(const [0x99], wireClass: WireClass.streaming);
      // No `stillValid`: this is exactly the drain before the fix.
      final delete = arbiter.write(DeviceCommands.deleteFile(7));
      await Future<void>.delayed(Duration.zero);
      expect(arbiter.pendingCount, 2);

      pending.remove(7);
      release.complete();
      await Future.wait([first, delete]);

      expect(
        _deleteFrames(written),
        hasLength(1),
        reason:
            'without a guard the arbiter cannot know the candidate is gone; '
            'the frame still reaches the platform write',
      );
      expect(arbiter.pendingCount, 0);
    });

    test('an identity guard tombstones a queued delete once the candidate is '
        'removed', () async {
      final written = <List<int>>[];
      final release = Completer<void>();
      final arbiter = WireArbiter((frame) async {
        written.add(List<int>.from(frame));
        if (written.length == 1) await release.future;
      });

      final candidate = Object();
      final pending = <int, Object>{7: candidate};
      final first = arbiter.write(const [0x99], wireClass: WireClass.streaming);
      final delete = arbiter.write(
        DeviceCommands.deleteFile(7),
        // The drain's guard: same map entry, same candidate object.
        stillValid: () => identical(pending[7], candidate),
      );
      final deleteFails = expectLater(
        delete,
        throwsA(isA<WireWriteCancelled>()),
      );
      await Future<void>.delayed(Duration.zero);
      expect(arbiter.pendingCount, 2);

      pending.remove(7);
      release.complete();
      await first;
      await deleteFails;

      expect(
        written,
        hasLength(1),
        reason: 'the tombstoned 1A/10 must never reach the platform write',
      );
      expect(_deleteFrames(written), isEmpty);
      expect(arbiter.pendingCount, 0);
    });

    test('an identity guard lets the queued delete through while the candidate '
        'is unchanged', () async {
      final written = <List<int>>[];
      final release = Completer<void>();
      final arbiter = WireArbiter((frame) async {
        written.add(List<int>.from(frame));
        if (written.length == 1) await release.future;
      });

      final candidate = Object();
      final pending = <int, Object>{7: candidate};
      final first = arbiter.write(const [0x99], wireClass: WireClass.streaming);
      final delete = arbiter.write(
        DeviceCommands.deleteFile(7),
        stillValid: () => identical(pending[7], candidate),
      );
      await Future<void>.delayed(Duration.zero);

      release.complete();
      await Future.wait([first, delete]);

      final deletes = _deleteFrames(written);
      expect(
        deletes,
        hasLength(1),
        reason: 'an unchanged candidate still deletes',
      );
      expect(_deleteFileId(deletes.single), 7);
      expect(arbiter.pendingCount, 0);
    });
  });

  // ── controller + real arbiter: the drain holds a queued 1A/10 ─────────

  group('pre-start drain 1A/10 tombstone', () {
    test(
      'a 1A06 for the candidate id discards it and the queued 1A/10 is never '
      'written',
      () async {
        final ble = _DrainGateBle();
        final gate = Completer<void>();
        ble.listWriteGate = gate;
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        final c = _controller(ble);
        final id = _newFileId();

        await _seedCandidate(c, ble, id, manifestKnown: false);
        // Burn the hold ladder: there is no manifest, so only the pre-start
        // drain can find the file.
        await Future<void>.delayed(const Duration(milliseconds: 250));
        expect(c.pendingDeviceDeleteCount, 1);
        expect(ble.deleteCount(id), 0);

        // A full first page (10 entries) plus a second page (2 entries) makes
        // the drain's inventory need a second 1B/0E request. That write is held
        // in the fake, so the arbiter stays busy while the drain enqueues its
        // 1A/10 — the queued window the guard has to cover.
        ble.deviceFiles[id] = 3 * OfflineFileEntry.listUnitsPerFrame;
        for (var i = 0; i < 11; i++) {
          ble.deviceFiles[_newFileId()] =
              3 * OfflineFileEntry.listUnitsPerFrame;
        }
        ble.writes.clear();
        // The seed's own take already wrote one `01`; only a *new* start
        // command matters here.
        final startWritesBefore = ble.successfulStartWrites;

        final start = c.startRecord();
        // ① The drain enqueued the candidate's 1A/10: one held 1B/0E plus the
        // queued delete. Nothing has reached the platform write yet.
        await _until(
          () => ble.heldListWrites >= 1 && c.pendingWireWrites == 2,
          reason: 'the drain 1A/10 is queued behind the held inventory write',
        );
        expect(ble.deleteFrames, isEmpty);

        // ② The device reports the same id from a take while the start still
        // owns the drain window. This is the real 1A06 frame path, which calls
        // `_discardDeleteCandidateReusedByTake`.
        ble.emitRecordStatus(id);
        await _until(
          () => c.pendingDeviceDeleteCount == 0,
          reason: 'the 1A06 discarded the pending candidate',
        );
        final status = c.deviceDeleteStatusForFileId(id);
        expect(status?.stage, DeviceDeleteStage.kept);
        expect(
          status?.reason,
          DeviceDeleteReason.fileIdReused,
          reason:
              'the drain must not overwrite the reuse decision with a generic '
              'disconnected status when the tombstoned write returns null',
        );

        // ③ Release the held write. The arbiter re-checks the guard at the
        // head and must drop the queued frame instead of writing it.
        gate.complete();
        expect(await start, isFalse, reason: 'the 1A06 take aborted the start');
        await _until(
          () => c.pendingWireWrites == 0,
          reason: 'the tombstoned 1A/10 left the wire queue',
        );
        expect(
          ble.deleteFrames,
          isEmpty,
          reason:
              'a queued 1A/10 whose candidate was discarded must never be '
              'written, even after the wire frees up',
        );
        // The tombstone makes `_deleteDeviceFileLocked` return null *after*
        // the discard. The drain must not turn that cancellation into a
        // generic `disconnected` status: the reuse decision is the outcome.
        final statusAfter = c.deviceDeleteStatusForFileId(id);
        expect(statusAfter?.stage, DeviceDeleteStage.kept);
        expect(
          statusAfter?.reason,
          DeviceDeleteReason.fileIdReused,
          reason:
              'the cancelled write must not overwrite the reuse decision as '
              'disconnected',
        );
        expect(
          ble.successfulStartWrites,
          startWritesBefore,
          reason: 'the aborted start never sent a second 0x18/82 01',
        );
      },
      timeout: const Timeout(Duration(seconds: 25)),
    );

    test(
      'an unreused candidate is still written by the drain before 01',
      () async {
        final ble = _DrainGateBle();
        final gate = Completer<void>();
        ble.listWriteGate = gate;
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        final c = _controller(ble);
        final id = _newFileId();

        await _seedCandidate(c, ble, id, manifestKnown: false);
        await Future<void>.delayed(const Duration(milliseconds: 250));
        ble.deviceFiles[id] = 3 * OfflineFileEntry.listUnitsPerFrame;
        for (var i = 0; i < 11; i++) {
          ble.deviceFiles[_newFileId()] =
              3 * OfflineFileEntry.listUnitsPerFrame;
        }
        ble.writes.clear();

        final start = c.startRecord();
        await _until(
          () => ble.heldListWrites >= 1 && c.pendingWireWrites == 2,
          reason: 'the drain 1A/10 is queued behind the held inventory write',
        );
        expect(ble.deleteFrames, isEmpty);

        // No 1A06: release the wire and let the drain finish normally.
        gate.complete();
        expect(
          await start,
          isTrue,
          reason: 'the device was proven idle and nothing reused the id',
        );
        expect(ble.deleteTargets, [
          id,
        ], reason: 'the drain wrote exactly the candidate delete');
        final deleteIndex = ble.writes.indexWhere(_isDelete);
        final startIndex = ble.writes.indexWhere(
          (frame) => _sameFrame(frame, DeviceCommands.startRecord()),
        );
        expect(deleteIndex, greaterThanOrEqualTo(0));
        expect(
          startIndex,
          greaterThan(deleteIndex),
          reason: 'the drain still writes its 1A/10 before 0x18/82 01',
        );
        expect(
          c.pendingDeviceDeleteCount,
          0,
          reason: 'the post-write confirmation inventory omitted the id',
        );
      },
      timeout: const Timeout(Duration(seconds: 25)),
    );
  });

  // ── single / batch delete: the default guard is unchanged ─────────────
  //
  // `_deleteDeviceFileLocked` only skips the take-start/recording tombstone
  // when the caller passes `allowDuringTakeStart` (the drain). A manual single
  // delete or a batch delete must keep the default guard, i.e. a `1A/10`
  // enqueued while the take is open is cancelled by the arbiter instead of
  // being written.

  group('manual delete default stillValid', () {
    test(
      'a single delete is tombstoned while the App take is recording',
      () async {
        final ble = _DrainGateBle();
        final c = _controller(ble);
        final otherId = _newFileId();

        expect(await c.startRecord(), isTrue);
        expect(c.recording, isTrue);
        ble.writes.clear();

        final outcome = await c.deleteDeviceFileConfirmed(otherId);

        expect(outcome.deleted, isFalse);
        expect(
          outcome.failure,
          DeviceDeleteFailure.disconnected,
          reason:
              'the default stillValid saw `recording` and cancelled the write; '
              'the manual path reports an unconfirmed delete',
        );
        expect(
          ble.deleteFrames,
          isEmpty,
          reason: 'the manual 1A/10 must never reach the wire during a take',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test('a batch delete is refused while the App take is recording', () async {
      final ble = _DrainGateBle();
      final c = _controller(ble);
      final a = _newFileId();
      final b = _newFileId();

      expect(await c.startRecord(), isTrue);
      expect(c.recording, isTrue);
      ble.writes.clear();

      final batch = await c.deleteDeviceFilesConfirmed([a, b]);

      expect(batch.deleted, 0);
      expect(
        batch.results.map((result) => result.failure),
        everyElement(DeviceDeleteFailure.locked),
        reason: 'the batch path is still closed while a take is live',
      );
      expect(
        ble.deleteFrames,
        isEmpty,
        reason: 'no batch 1A/10 may be written during a take',
      );
    }, timeout: const Timeout(Duration(seconds: 20)));
  });
}

// ── take seeding / helpers ────────────────────────────────────────────────

final List<int> _usedFileIds = [];
int _fileIdCounter = 0;

/// Fixed local clock. Every successfully written `0x18/82 01` mints
/// `_now().millisecondsSinceEpoch` (or the previous token + 1), so the take
/// token a synthetic live state must carry is derivable from the fake's
/// successful start count.
final DateTime _fixedNow = DateTime.now();

int _takeTokenFor(_DrainGateBle ble) =>
    _fixedNow.millisecondsSinceEpoch + ble.successfulStartWrites - 1;

/// A fileId well after "now" so the take-ownership timestamp gate passes.
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  final id = seconds + 5000 + _fileIdCounter++;
  _usedFileIds.add(id);
  return id;
}

/// App start → live state → App stop → status 0 → inventory → `done`.
///
/// Copied from `auto_delete_pending_test.dart`: the candidate only exists when
/// every auto-delete precondition holds, so the take is seeded through the controller's
/// documented seam instead of a socket.
Future<void> _seedCandidate(
  RecorderController c,
  _DrainGateBle ble,
  int fileId, {
  bool manifestKnown = true,
}) async {
  final take = await _beginCandidate(c, ble, fileId);
  await c.stopRecord();
  ble.emitStatus(0);
  if (manifestKnown) {
    ble.deviceFiles[fileId] = 3 * OfflineFileEntry.listUnitsPerFrame;
  }
  await _until(() => !c.recording, reason: 'device confirmed stop');
  if (manifestKnown) {
    await _until(
      () => c.files.any((entry) => entry.fileId == fileId),
      reason: 'status-0 inventory published with the manifest entry',
    );
    c.files = [_entry(fileId, frames: 3)];
  } else {
    await _until(
      () => c.statusMessage == '0 条录音',
      reason: 'status-0 inventory completed',
    );
  }
  _emitDone(c, fileId, take.path, take.takeToken);
  await _until(
    () => c.pendingDeviceDeleteCount == 1,
    reason: 'the take produced a pending delete candidate',
  );
}

/// App start (idle probe) + a 480 B local copy + live realtime state.
Future<({String path, int takeToken})> _beginCandidate(
  RecorderController c,
  _DrainGateBle ble,
  int fileId, {
  int bytes = 480,
}) async {
  ble.deviceInfoRecording = false;
  await c.startRecord();
  final takeToken = _takeTokenFor(ble);
  final path = await _exportPath(fileId);
  Directory(p.dirname(path)).createSync(recursive: true);
  File(path).writeAsBytesSync(List<int>.filled(bytes, 0x11), flush: true);
  c.handleRealtimeStateForTesting(
    RealtimeStreamState(
      active: true,
      fileId: fileId,
      path: path,
      bytesReceived: bytes,
      takeToken: takeToken,
    ),
  );
  return (path: path, takeToken: takeToken);
}

void _emitDone(RecorderController c, int fileId, String path, int takeToken) {
  c.handleRealtimeStateForTesting(
    RealtimeStreamState(
      fileId: fileId,
      path: path,
      bytesReceived: 480,
      finalizeReason: 'done',
      takeToken: takeToken,
    ),
  );
}

RecorderController _controller(_DrainGateBle ble) {
  final controller = RecorderController(
    loadPersistedState: false,
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    ble: ble,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const [
      Duration(milliseconds: 20),
      Duration(milliseconds: 20),
    ],
    deviceDeletePreStartWait: const Duration(milliseconds: 800),
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 300),
    fileListRunTimeout: const Duration(seconds: 2),
    audioProfileSink: (_) async {},
    clock: () => _fixedNow,
  );
  // No device answers ECDH in these tests, and there is no real link.
  controller.encryptReady = true;
  controller.connected = true;
  // Keep the background auto-transfer away from the fake inventory.
  controller.autoRealtime = false;
  addTearDown(controller.dispose);
  return controller;
}

OfflineFileEntry _entry(int fileId, {required int frames}) => OfflineFileEntry(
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

Future<Directory> _exportsDir() async => _testRoot.exportsDir;

Future<String> _exportPath(int fileId) async => _testRoot.exportPath(fileId);

// ── fake BLE with a holdable platform-write seam ─────────────────────────

/// Minimal BleService stand-in that goes through the controller's real
/// `WireArbiter` (the controller wraps every `writeCommand` call).
///
/// Unlike the other delete fakes, its `writeCommand` can keep a future
/// unresolved: a list request for page >= 1 schedules its page (so the run can
/// still complete) and then awaits [listWriteGate]. That makes the arbiter
/// `busy` while the drain enqueues its `1A/10`, which is the only way to test
/// the queued-frame tombstone deterministically.
class _DrainGateBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  final List<List<int>> writes = [];

  /// Device-side inventory: fileId → list `sizeBytes` (20 units per frame).
  final Map<int, int> deviceFiles = {};

  bool connectedFlag = true;

  /// `null` means "never answer getDeviceInfo" (probe timeout).
  bool? deviceInfoRecording = false;

  /// Successful `0x18/82 01` writes. Each one mints the controller's next take
  /// token (this suite never resumes).
  int successfulStartWrites = 0;

  int listRequestCount = 0;

  /// Platform list writes currently held by [listWriteGate].
  int heldListWrites = 0;

  /// When set, every list request for page >= 1 is held until this completes.
  Completer<void>? listWriteGate;

  final Duration listPageDelay = const Duration(milliseconds: 2);
  final Duration deleteAckDelay = const Duration(milliseconds: 1);

  bool _closed = false;
  int _rx = 0;

  @override
  int get rxSeq => _rx;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<bool> get connectionState => _connection.stream;

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => connectedFlag;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));

    if (_sameFrame(frame, DeviceCommands.startRecord())) {
      successfulStartWrites++;
      return;
    }

    if (_sameFrame(frame, DeviceCommands.getDeviceInfo())) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        // The controller arms the probe only after this write completes.
        Timer.run(() {
          if (!_closed && connectedFlag) emitDeviceInfo(recording);
        });
      }
      return;
    }

    if (_isListRequest(frame)) {
      listRequestCount++;
      final page = _listPage(frame);
      final entries = _pageEntries(page);
      Timer(listPageDelay, () {
        if (!_closed && connectedFlag) emitListPage(entries);
      });
      // Only later pages are held: page 0 must complete so `firstWriteDone`
      // flips and its response is accepted.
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

    if (_isDelete(frame)) {
      final id = _deleteFileId(frame);
      deviceFiles.remove(id);
      Timer(deleteAckDelay, () {
        if (!_closed && connectedFlag) emitDeleteAck(success: true);
      });
    }
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await _packets.close();
    await _connection.close();
  }

  /// A list page carries at most 10 entries; later pages carry the rest.
  List<MapEntry<int, int>> _pageEntries(int page) {
    final entries = deviceFiles.entries.toList(growable: false);
    final start = page * 10;
    if (start >= entries.length) return const [];
    final end = start + 10 < entries.length ? start + 10 : entries.length;
    return entries.sublist(start, end);
  }

  List<List<int>> get deleteFrames =>
      writes.where(_isDelete).toList(growable: false);

  List<int> get deleteTargets => deleteFrames.map(_deleteFileId).toList();

  int deleteCount(int fileId) =>
      deleteFrames.where((frame) => _deleteFileId(frame) == fileId).length;

  void emitDeviceInfo(bool recording) {
    final raw = Uint8List(66);
    raw[9] = 0; // connect status
    raw[10] = 8; // battery bucket
    raw[11] = 1; // charging
    raw[59] = recording ? 1 : 0; // recording bit
    _packets.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: RxCmd.deviceInfoType,
        cmdId: RxCmd.deviceInfoId,
        payload: Uint8List(0),
      ),
    );
  }

  void emitStatus(int status) {
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: RxCmd.audioType,
        cmdId: RxCmd.audioControlId,
        payload: Uint8List.fromList([status]),
      ),
    );
  }

  /// 1A06 — "new file while recording", payload is the fileId (u32 LE).
  void emitRecordStatus(int fileId) {
    final packet = DecodedPacket(
      raw: Uint8List(0),
      statusByte: 1,
      cmdType: RxCmd.transportType,
      cmdId: RxCmd.recordStatusId,
      payload: Uint8List.fromList(u32Le(fileId)),
    );
    if (!_closed) _packets.add(packet.withRxSeq(++_rx));
  }

  void emitDeleteAck({required bool success}) {
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: success ? 1 : 0,
        cmdType: RxCmd.transportType,
        cmdId: RxCmd.deleteId,
        payload: Uint8List(0),
      ),
    );
  }

  /// Newest-format inventory page (`1B/0E`, carries endTime + transport ts).
  ///
  /// The trailer stays zero so pages never kick a live/transport file; these
  /// tests only need the manifest.
  void emitListPage(List<MapEntry<int, int>> entries) {
    final data = ByteData(2 + entries.length * 12 + 8);
    data.setUint16(0, entries.length, Endian.little);
    var o = 2;
    for (final entry in entries) {
      data.setUint32(o, entry.key, Endian.little);
      o += 4;
      data.setUint32(o, entry.key + 1, Endian.little);
      o += 4;
      data.setUint32(o, entry.value, Endian.little);
      o += 4;
    }
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: RxCmd.transportTypeAlt,
        cmdId: RxCmd.fileListId,
        payload: data.buffer.asUint8List(),
      ),
    );
  }
}

bool _isListRequest(List<int> frame) =>
    frame.length >= 7 && frame[5] == 0x1B && frame[6] == 0x0E;

int _listPage(List<int> frame) =>
    frame.length < 11 ? 0 : frame[9] | (frame[10] << 8);

bool _isDelete(List<int> frame) =>
    frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x10;

int _deleteFileId(List<int> frame) => frame.length < 13
    ? -1
    : frame[9] | (frame[10] << 8) | (frame[11] << 16) | (frame[12] << 24);

List<List<int>> _deleteFrames(List<List<int>> frames) =>
    frames.where(_isDelete).toList(growable: false);

bool _sameFrame(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
