// Trusted manual deletion of device-side recordings.
//
// No device, socket or bridge is touched: a fake BleService answers the
// inventory (`1B/0E`) and delete (`1A/10`) frames, so the same controller path
// that runs on hardware exercises the ACK waiter, serial lock, fresh list
// confirmation and the "never remove optimistically" rule.
//
// Key sequences asserted here:
//  - ACK success + list omits the id → success (row removed exactly here);
//  - ACK rejection → ackRejected, row kept, no list query;
//  - no ACK + list keeps the id → notConfirmed, row kept;
//  - no ACK + list omits the id → success;
//  - list refusal → disconnected, row kept;
//  - batch partial success → confirmed removals only, failed ids kept;
//  - a tapped-again delete while the lock is queued → busy, one write only;
//  - manual confirmation clears a same-id auto-delete candidate;
//  - auto flush and manual delete never write concurrently (fake order);
//  - a late ACK from the auto write (after its ACK timeout, while its
//    confirmation list runs) is not borrowed by the queued manual delete;
//  - an already-running pre-delete list is not reused as confirmation;
//  - a 1A/0E stale page cannot become delete evidence.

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

import '../support/fake_ble_service_base.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory settingsDir;
  late Directory exportDir;

  setUpAll(() async {
    settingsDir = await Directory.systemTemp.createTemp(
      'anker_r3_del_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(settingsDir.path, 'app_settings.json'),
    );
    exportDir = await Directory.systemTemp.createTemp('anker_r3_del_exports_');
    exportDirPath = exportDir.path;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    for (final dir in [settingsDir, exportDir]) {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
  });

  test('ACK success + fresh list omits the id → deleted once', () async {
    final ble = _FakeBle()..deviceFiles[100] = 60;
    final c = _controller(ble)..files = [_entry(100, frames: 3)];

    final outcome = await c.deleteDeviceFileConfirmed(100);

    expect(outcome.deleted, isTrue);
    expect(outcome.failure, isNull);
    expect(c.files, isEmpty);
    expect(c.selectedFileIds, isNot(contains(100)));
    expect(c.statusMessage, '文件已删除');
    expect(c.isDeletingDeviceFile(100), isFalse);
    expect(ble.deleteFrames, hasLength(1));
    expect(ble.listRequestCount, 1);
  });

  test('ACK rejected → ackRejected, row kept, no list query', () async {
    final ble = _FakeBle()
      ..deviceFiles[100] = 60
      ..rejectDelete = true;
    final c = _controller(ble)..files = [_entry(100, frames: 3)];

    final outcome = await c.deleteDeviceFileConfirmed(100);

    expect(outcome.deleted, isFalse);
    expect(outcome.failure, DeviceDeleteFailure.ackRejected);
    expect(c.files.map((f) => f.fileId), [100]);
    expect(c.statusMessage, '删除失败');
    expect(c.errorMessage, '设备拒绝了删除请求');
    expect(ble.listRequestCount, 0, reason: 'a refusal needs no list');
    expect(ble.deleteFrames, hasLength(1));
  });

  test('no ACK + list still has the file → notConfirmed, row kept', () async {
    final ble = _FakeBle()
      ..deviceFiles[100] = 60
      ..autoAckDelete = false
      ..removeFileOnDelete = false;
    final c = _controller(ble)..files = [_entry(100, frames: 3)];

    final outcome = await c.deleteDeviceFileConfirmed(100);

    expect(outcome.deleted, isFalse);
    expect(outcome.failure, DeviceDeleteFailure.notConfirmed);
    expect(c.files.map((f) => f.fileId), [100]);
    expect(c.statusMessage, '删除结果未确认');
    expect(c.errorMessage, '删除结果未确认，请重试');
    expect(ble.deleteFrames, hasLength(1));
  });

  test('no ACK + list omits the file → treated as deleted', () async {
    final ble = _FakeBle()
      ..deviceFiles[100] = 60
      ..autoAckDelete = false
      ..removeFileOnDelete = true;
    final c = _controller(ble)..files = [_entry(100, frames: 3)];

    final outcome = await c.deleteDeviceFileConfirmed(100);

    expect(outcome.deleted, isTrue);
    expect(c.files, isEmpty);
  });

  test('list refusal → disconnected, row kept', () async {
    final ble = _FakeBle()
      ..deviceFiles[100] = 60
      ..rejectList = true;
    final c = _controller(ble)..files = [_entry(100, frames: 3)];

    final outcome = await c.deleteDeviceFileConfirmed(100);

    expect(outcome.deleted, isFalse);
    expect(outcome.failure, DeviceDeleteFailure.disconnected);
    expect(c.files.map((f) => f.fileId), [100]);
    expect(c.statusMessage, '删除未确认');
    expect(c.errorMessage, '删除结果未确认，请重连后刷新');
  });

  test('batch partial success removes only confirmed ids', () async {
    final ble = _FakeBle()
      ..deviceFiles[100] = 60
      ..deviceFiles[101] = 60
      ..retainOnDelete.add(101);
    final c = _controller(ble)
      ..files = [_entry(100, frames: 3), _entry(101, frames: 3)]
      ..selectedFileIds.addAll(const [100, 101])
      ..selecting = true;

    final outcome = await c.deleteSelectedDeviceFilesConfirmed();

    expect(outcome.deleted, 1);
    expect(outcome.failed, [101]);
    expect(
      outcome.results.map((r) => (r.fileId, r.deleted, r.failure)),
      containsAll(const [
        (100, true, null),
        (101, false, DeviceDeleteFailure.notConfirmed),
      ]),
    );
    expect(c.files.map((f) => f.fileId), [101]);
    // Only confirmed ids leave the selection; the unconfirmed 101 stays
    // selected and the toolbar stays open so the user can retry it.
    expect(c.selectedFileIds, {101});
    expect(c.selecting, isTrue);
    expect(c.statusMessage, '已删除 1 个设备端录音');
    expect(c.errorMessage, '1 个录音未确认删除，请刷新后重试');
    expect(ble.deleteFrames, hasLength(2));
  });

  test('a second tap while the serial lock is queued returns busy', () async {
    final ble = _FakeBle()
      ..deviceFiles[100] = 60
      ..deleteAckDelay = const Duration(milliseconds: 300);
    final c = _controller(ble)..files = [_entry(100, frames: 3)];

    final first = c.deleteDeviceFileConfirmed(100);
    final second = await c.deleteDeviceFileConfirmed(100);
    final firstOutcome = await first;

    expect(second.failure, DeviceDeleteFailure.busy);
    expect(second.deleted, isFalse);
    expect(firstOutcome.deleted, isTrue);
    expect(ble.deleteFrames, hasLength(1), reason: 'one write for two taps');
  });

  test('a confirmed manual delete clears the same-id auto candidate', () async {
    final ble = _FakeBle();
    final c = _controller(ble, deleteFlushDelay: const Duration(seconds: 5));
    final id = _freshFileId();
    ble.deviceFiles[id] = 60;

    await _seedAutoCandidate(c, ble, id);
    expect(c.pendingDeviceDeleteCount, 1);
    await _until(
      () => !c.recordingView(RecordingReference(fileId: id)).audioLocked,
      reason: 'take is no longer locked once the local copy settles',
    );

    final outcome = await c.deleteDeviceFileConfirmed(id);

    expect(outcome.deleted, isTrue);
    expect(c.pendingDeviceDeleteCount, 0);
    expect(c.files.where((f) => f.fileId == id), isEmpty);
  });

  test(
    'auto flush and manual delete write in order, never concurrently',
    () async {
      final ble = _FakeBle();
      final c = _controller(
        ble,
        deleteFlushDelay: const Duration(milliseconds: 20),
      );
      final autoId = _freshFileId();
      final manualId = _freshFileId();
      ble.deviceFiles[autoId] = 60;
      ble.deviceFiles[manualId] = 60;

      await _seedAutoCandidate(c, ble, autoId);
      await _until(
        () => ble.deleteFrames.isNotEmpty,
        reason: 'auto flush write',
      );
      final manual = c.deleteDeviceFileConfirmed(manualId);
      final outcome = await manual;

      expect(outcome.deleted, isTrue);
      expect(
        ble.deleteTargets.take(2),
        [autoId, manualId],
        reason: 'the manual write waits for the auto flush to release the lock',
      );
    },
  );

  test(
    'a late ACK from the auto write is not borrowed by the manual delete',
    () async {
      final ble = _FakeBle();
      final c = _controller(
        ble,
        ackQuietWindow: const Duration(milliseconds: 600),
        deleteFlushDelay: const Duration(milliseconds: 20),
      );
      final autoId = _freshFileId();
      final manualId = _freshFileId();
      ble.deviceFiles[autoId] = 60;
      ble.deviceFiles[manualId] = 60;
      // Slow enough that the auto flush's ACK timeout (1500 ms) is followed
      // by a still-running confirmation list when its late ACK arrives.
      ble.listPageDelay = const Duration(milliseconds: 250);

      var autoWrites = 0;
      var listsAtManualWrite = -1;
      final clock = Stopwatch()..start();
      Duration? staleAckAt;
      Duration? manualWriteAt;
      String? statusAtManualWrite;
      ble.onDeleteWrite = (id) {
        if (id == autoId) {
          autoWrites++;
          if (autoWrites == 1) {
            // The auto flush now waits for its ACK, so this rejection is
            // delivered after its 1.5 s waiter timed out and while its
            // confirmation list is in flight. It belongs to the auto write.
            Future<void>.delayed(const Duration(milliseconds: 1600), () {
              staleAckAt = clock.elapsed;
              ble.emitDeleteAck(success: false);
            });
          } else {
            // Later auto retries keep failing, so the candidate stays pending
            // and cannot be mistaken for a manual confirmation.
            Future<void>.delayed(const Duration(milliseconds: 20), () {
              ble.emitDeleteAck(success: false);
            });
          }
          return;
        }
        listsAtManualWrite = ble.listRequestCount;
        manualWriteAt = clock.elapsed;
        statusAtManualWrite = c.statusMessage;
        ble.deviceFiles.remove(id);
        Future<void>.delayed(const Duration(milliseconds: 20), () {
          ble.emitDeleteAck(success: true);
        });
      };

      await _seedAutoCandidate(c, ble, autoId);
      c.files = [_entry(autoId, frames: 3), _entry(manualId, frames: 3)];
      await _until(() => ble.deleteFrames.isNotEmpty, reason: 'auto flush write');
      // Queued while the auto flush still owns the delete lock, so its own
      // ACK waiter is only armed after the auto write's late ACK is dropped.
      final outcome = await c.deleteDeviceFileConfirmed(manualId);

      expect(
        outcome.deleted,
        isTrue,
        reason: 'the auto write\'s late rejection must not fail this delete',
      );
      expect(outcome.failure, isNull);
      expect(
        ble.deleteTargets,
        [autoId, manualId],
        reason: 'the manual write runs after the auto flush releases the lock',
      );
      expect(
        staleAckAt,
        isNotNull,
        reason: 'the auto write\'s late rejection was delivered',
      );
      expect(
        manualWriteAt! - staleAckAt!,
        greaterThanOrEqualTo(const Duration(milliseconds: 500)),
        reason:
            'the manual waiter is armed only after the 600 ms quiet window '
            'that starts at the late ACK; ignoring that ACK would arm ~170 ms '
            'after the auto list finishes',
      );
      expect(
        statusAtManualWrite,
        isNot('删除失败'),
        reason:
            'the late ACK must not publish the generic failure line while the '
            'auto flush still owns the delete confirmation',
      );
      expect(
        ble.listRequestCount,
        greaterThan(listsAtManualWrite),
        reason: 'the manual delete is confirmed by its own post-write list',
      );
      expect(
        c.files.map((f) => f.fileId),
        [autoId],
        reason: 'only the manual flow may remove its own row',
      );
      expect(
        c.pendingDeviceDeleteCount,
        1,
        reason: 'the manual ACK/list must not confirm the auto candidate',
      );
      expect(c.statusMessage, '文件已删除');
    },
  );

  test('a pre-delete list in flight is drained, not reused', () async {
    final ble = _FakeBle()
      ..deviceFiles[100] = 60
      ..listPageDelay = const Duration(milliseconds: 250);
    final c = _controller(ble)..files = [_entry(100, frames: 3)];

    // This generation captured the pre-delete inventory (target included) but
    // its page arrives only after the delete write.
    final preList = c.listFiles();
    await preList;

    final outcome = await c.deleteDeviceFileConfirmed(100);

    expect(
      outcome.deleted,
      isTrue,
      reason: 'the confirmation generation must start after the write',
    );
    expect(ble.listRequestCount, greaterThanOrEqualTo(2));
    expect(c.files, isEmpty);
  });

  test('1A/0E during confirmation is not delete evidence', () async {
    final ble = _FakeBle()
      ..deviceFiles[100] = 60
      ..listPageDelay = const Duration(milliseconds: 500);
    final c = _controller(ble)..files = [_entry(100, frames: 3)];

    final deleting = c.deleteDeviceFileConfirmed(100);
    await _until(() => ble.listRequestCount == 1, reason: 'confirm list sent');
    ble.emitSinglePage([999]);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(c.files.map((f) => f.fileId), [
      100,
    ], reason: 'the stale single-page list must not rewrite files');

    final outcome = await deleting;
    expect(outcome.deleted, isTrue);
    expect(c.files, isEmpty, reason: '999 never became delete evidence');
  });

  test('batch: a late rejection cannot skip the list for another id', () async {
    final ble = _FakeBle();
    final c = _controller(ble)
      ..files = [_entry(100, frames: 3), _entry(101, frames: 3)]
      ..selectedFileIds.addAll(const [100, 101])
      ..selecting = true;
    ble.deviceFiles[100] = 60;
    ble.deviceFiles[101] = 60;
    ble.autoAckDelete = false;
    ble.onDeleteWrite = (id) {
      ble.deviceFiles.remove(id);
      if (id == 100) {
        // The first write's ACK is fast; a stale rejection from that write
        // arrives only after the second waiter is armed.
        Future<void>.delayed(const Duration(milliseconds: 20), () {
          ble.emitDeleteAck(success: true);
        });
        Future<void>.delayed(const Duration(milliseconds: 340), () {
          ble.emitDeleteAck(success: false);
        });
      }
      // 101 never answers: the stale rejection above completes its waiter.
    };

    final outcome = await c.deleteSelectedDeviceFilesConfirmed();

    expect(
      outcome.deleted,
      2,
      reason:
          'the fresh list confirms both files, so the borrowed rejection '
          'must not leave a ghost row',
    );
    expect(outcome.failed, isEmpty);
    expect(c.files, isEmpty);
    expect(
      outcome.results.map((r) => (r.fileId, r.deleted)),
      containsAll(const [(100, true), (101, true)]),
    );
    expect(ble.deleteFrames, hasLength(2));
    expect(ble.listRequestCount, 1);
  });

  test('an incomplete confirmation list is not delete evidence', () async {
    final ble = _FakeBle();
    for (var i = 0; i < 10; i++) {
      ble.deviceFiles[900 + i] = 60;
    }
    ble.deviceFiles[100] = 60;
    // Page 0 has ten entries, then the device stops answering page 1.
    ble.listAnswersRemaining = 1;
    final c = _controller(
      ble,
      ackQuietWindow: const Duration(milliseconds: 10),
      fileListPageTimeout: const Duration(milliseconds: 120),
      fileListRunTimeout: const Duration(seconds: 5),
    )..files = [_entry(100, frames: 3)];

    final outcome = await c.deleteDeviceFileConfirmed(100);

    expect(outcome.deleted, isFalse);
    expect(outcome.failure, DeviceDeleteFailure.disconnected);
    expect(c.files.map((f) => f.fileId), [100], reason: 'row never removed');
    expect(c.statusMessage, '删除未确认');
    expect(ble.listRequestCount, greaterThanOrEqualTo(2));
  });

  test('a confirmation list run timeout is not delete evidence', () async {
    final ble = _FakeBle()
      ..deviceFiles[100] = 60
      ..listAnswersRemaining = 0;
    final c = _controller(
      ble,
      ackQuietWindow: const Duration(milliseconds: 10),
      fileListPageTimeout: const Duration(seconds: 5),
      fileListRunTimeout: const Duration(milliseconds: 120),
    )..files = [_entry(100, frames: 3)];

    final outcome = await c.deleteDeviceFileConfirmed(100);

    expect(outcome.deleted, isFalse);
    expect(outcome.failure, DeviceDeleteFailure.disconnected);
    expect(c.files.map((f) => f.fileId), [100]);
    expect(c.errorMessage, '删除结果未确认，请重连后刷新');
  });

  test('a 1B/0E page before the confirmation write is not evidence', () async {
    final ble = _FakeBle()..deviceFiles[100] = 60;
    ble.onListRequest = () {
      // A page from the previous generation lands after our request write is
      // issued but before the run records that write as done. It still carries
      // the pre-delete inventory and must not seed the confirmation run.
      ble.emitListPage({100: 60});
    };
    final c = _controller(ble)..files = [_entry(100, frames: 3)];

    final outcome = await c.deleteDeviceFileConfirmed(100);

    expect(
      outcome.deleted,
      isTrue,
      reason: 'only the fresh list (which omits 100) is delete evidence',
    );
    expect(c.files, isEmpty);
  });

  test('a disconnect during the confirmation list keeps the row', () async {
    final ble = _FakeBle()
      ..deviceFiles[100] = 60
      ..listPageDelay = const Duration(milliseconds: 200);
    bool? busyDuringList;
    Set<int>? deletingDuringList;
    late final RecorderController c;
    ble.onListRequest = () {
      busyDuringList = c.phase == AppPhase.busy;
      deletingDuringList = {...c.deletingDeviceFileIds};
      Future<void>.delayed(const Duration(milliseconds: 30), () {
        ble.emitConnection(false);
      });
    };
    c = _controller(ble, ackQuietWindow: const Duration(milliseconds: 10))
      ..files = [_entry(100, frames: 3)];

    final outcome = await c.deleteDeviceFileConfirmed(100);

    expect(
      busyDuringList,
      isTrue,
      reason:
          'the UI must stay busy until the '
          'confirmation list decides',
    );
    expect(deletingDuringList, {100});
    expect(outcome.deleted, isFalse);
    expect(outcome.failure, DeviceDeleteFailure.disconnected);
    expect(c.statusMessage, '删除未确认');
    expect(c.isDeletingDeviceFile(100), isFalse);
    expect(c.deletingDeviceFileIds, isEmpty);
    expect(c.phase, isNot(AppPhase.busy));
    expect(ble.listRequestCount, 1);
  });

  test(
    'Item 11: auto-delete confirmation with unusable inventory keeps deleteWritten=true and confirms on next fresh list',
    () async {
      final ble = _FakeBle();
      final fileId = _freshFileId();
      ble.deviceFiles[fileId] = 60;
      // First confirmation list after 1A/10 delete ACK times out (unusable).
      // The inventories before the write are still answered: the delete is
      // only authorised by a requested generation that lists the file.
      ble.muteConfirmationLists = true;

      final c = _controller(
        ble,
        ackQuietWindow: const Duration(milliseconds: 10),
        fileListQuietWindow: const Duration(milliseconds: 20),
        fileListPageTimeout: const Duration(milliseconds: 80),
        fileListRunTimeout: const Duration(milliseconds: 120),
        deleteFlushDelay: const Duration(milliseconds: 20),
      );
      c.setAutoDeleteDeviceRecordings(true);

      await _seedAutoCandidate(c, ble, fileId);
      // Wait for 1A/10 delete write + unusable confirmation timeout.
      await _until(
        () =>
            ble.deleteFrames.length == 1 &&
            c.deviceDeleteStatusForFileId(fileId)?.stage ==
                DeviceDeleteStage.unknown,
        reason: 'delete written and confirmation marked unknown after unusable list',
      );
      expect(
        ble.deviceFiles.containsKey(fileId),
        isFalse,
        reason: 'device already removed the file when 1A/10 ran',
      );
      expect(c.pendingDeviceDeleteCount, 1);

      // Now allow fresh inventory (which omits fileId because device already
      // deleted it). Because deleteWritten stayed true, the next retry/flush
      // confirms deletion cleanly instead of sticking in hold forever!
      ble.deviceFiles[999] = 60; // unrelated survivor so list is non-empty
      ble.muteConfirmationLists = false;
      ble.listAnswersRemaining = 10;
      await _until(
        () =>
            c.pendingDeviceDeleteCount == 0 &&
            c.deviceDeleteStatusForFileId(fileId)?.stage ==
                DeviceDeleteStage.deleted,
        timeout: const Duration(seconds: 5),
        reason: 'candidate confirmed deleted on next usable inventory',
      );
      expect(
        ble.deleteFrames.length,
        1,
        reason: 'must not re-send 1A/10 when deleteWritten was already true',
      );
    },
  );
}

// ── controller / take helpers ────────────────────────────────────────────

RecorderController _controller(
  _FakeBle ble, {
  Duration ackQuietWindow = const Duration(milliseconds: 300),
  Duration fileListQuietWindow = const Duration(milliseconds: 20),
  Duration deleteFlushDelay = const Duration(milliseconds: 20),
  Duration fileListPageTimeout = const Duration(seconds: 8),
  Duration fileListRunTimeout = const Duration(seconds: 20),
}) {
  final controller = RecorderController(
    loadPersistedState: false,
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    ble: ble,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteAckQuietWindow: ackQuietWindow,
    fileListQuietWindow: fileListQuietWindow,
    fileListPageTimeout: fileListPageTimeout,
    fileListRunTimeout: fileListRunTimeout,
    deviceDeleteFlushDelay: deleteFlushDelay,
    deviceDeleteRetryDelays: const [
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
      Duration(milliseconds: 60),
    ],
    clock: () => _fixedNow,
  );
  controller.encryptReady = true;
  controller.connected = true;
  controller.autoRealtime = false;
  addTearDown(controller.dispose);
  return controller;
}

int _idCounter = 0;

/// Fixed local clock; a successful `0x18/82 01` mints a token derived from it.
final DateTime _fixedNow = DateTime.now();

/// Take token minted by the fake's [successfulStartWrites]-th App start.
int _takeTokenFor(_FakeBle ble) =>
    _fixedNow.millisecondsSinceEpoch + ble.successfulStartWrites - 1;

/// A fileId well after "now" so the App-take timestamp gate passes.
int _freshFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 2000 + _idCounter++;
}

OfflineFileEntry _entry(int fileId, {required int frames}) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

/// Creates one real App-owned auto-delete candidate without a BLE stream:
/// idle probe → start → live state → App stop → 1A0A done. The flush delay is
/// caller-controlled so the candidate stays pending for the test.
Future<void> _seedAutoCandidate(
  RecorderController c,
  _FakeBle ble,
  int fileId,
) async {
  ble.deviceInfoRecording = false;
  await c.startRecord();
  final takeToken = _takeTokenFor(ble);
  final path = p.join(exportDirPath!, '$fileId.opus');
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

/// The exports directory is created lazily; a top-level path keeps the helper
/// signature small.
String? exportDirPath;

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

  /// Device-side inventory answered for each `1B/0E` request.
  final Map<int, int> deviceFiles = {};

  /// Ids that stay in the list even after a successful delete ACK (simulates
  /// a device that deletes slowly / partially).
  final Set<int> retainOnDelete = {};

  bool? deviceInfoRecording = false;
  bool autoAckDelete = true;
  bool rejectDelete = false;
  bool removeFileOnDelete = true;
  bool rejectList = false;
  Duration deleteAckDelay = const Duration(milliseconds: 20);
  Duration listPageDelay = const Duration(milliseconds: 5);
  int listRequestCount = 0;

  /// Successful `0x18/82 01` writes; each mints the next take token.
  int successfulStartWrites = 0;

  /// How many list requests still get an answer. Lower it to simulate a device
  /// that stops answering page requests (incomplete inventory).
  int listAnswersRemaining = 99;

  /// While true, list requests are left unanswered once a `1A/10` has been
  /// written: the confirmation of that delete times out, while the inventories
  /// before the write are still answered.
  bool muteConfirmationLists = false;
  bool _deleteWritten = false;

  /// Runs after a list request is scheduled; lets a test disconnect mid-list.
  void Function()? onListRequest;

  /// Overrides the default delete-write behaviour when set.
  void Function(int fileId)? onDeleteWrite;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    if (_sameFrame(frame, DeviceCommands.startRecord())) {
      successfulStartWrites++;
    }
    if (_sameFrame(frame, DeviceCommands.getDeviceInfo())) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        scheduleMicrotask(() => emitDeviceInfo(recording));
      }
      return;
    }
    if (_isListRequest(frame)) {
      listRequestCount++;
      final answer =
          listAnswersRemaining > 0 &&
          !(_deleteWritten && muteConfirmationLists);
      if (answer) listAnswersRemaining--;
      final snapshot = Map<int, int>.of(deviceFiles);
      onListRequest?.call();
      if (!answer) return;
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
      _deleteWritten = true;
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

  List<int> get deleteTargets => deleteFrames.map(_deleteFileId).toList();

  void emitDeviceInfo(bool recording) {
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

  /// Old non-end-time single-page inventory (`1A/0E`).
  void emitSinglePage(List<int> ids, {int listSize = 20}) {
    final data = ByteData(2 + ids.length * 8);
    data.setUint16(0, ids.length, Endian.little);
    var o = 2;
    for (final id in ids) {
      data.setUint32(o, id, Endian.little);
      o += 4;
      data.setUint32(o, listSize, Endian.little);
      o += 4;
    }
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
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
