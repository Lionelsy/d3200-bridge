// Gate: the automatic device-delete flush must be evidence-based,
// self-rescheduling and re-armed by every transition that can unblock a held
// candidate.
//
// Everything here is offline and deterministic: `_FakeBle` replaces
// BleService, the take's live/`done` finals are fed through the controller's
// documented test seam (`handleRealtimeStateForTesting`), and the inventory
// (`1B/0E`) / delete (`1A/10`) traffic is synthesised. No device, socket,
// real port or long soak is involved.
//
// Each test encodes the *required* behaviour. Against a controller that is
// still optimistic (flush succeeds after the write, no reschedule, no trigger
// on reconnect/list-complete/idle), they fail on an assertion — never on a
// missing API or a compile error.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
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

const String _successMessage = '已删除设备端录音（本次）';

/// Explicit per-file root for exports and settings fallbacks.
late AppTestRoot _testRoot;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory settingsDir;
  late File settingsFile;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('r9_auto_delete_');
    // Every controller here must stay away from the developer's real
    // ~/Documents/AnkerRecorder/app_settings.json.
    settingsDir = await Directory.systemTemp.createTemp(
      'r9_auto_delete_settings_',
    );
    settingsFile = File(p.join(settingsDir.path, 'app_settings.json'));
    AppSettingsStore.debugFileOverride = settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await settingsDir.delete(recursive: true);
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

  // ── delete-flush-optimistic-success-no-ack ────────────────────────────
  // The flush used to remove the candidate, delete the row and show
  // 「已删除设备端录音（本次）」 as soon as `writeCommand(deleteFile)` returned.
  // A lost or refused command then loses the candidate forever.

  test(
    'an unacknowledged 1A/10 must keep the candidate and never report success',
    () async {
      final ble = _FakeBle()..autoAckDelete = false;
      final c = _controller(ble);
      final id = _newFileId();
      final statuses = _recordStatuses(c);

      await _seedCandidate(c, ble, id);
      // The device still holds the file: an empty inventory would be evidence
      // that the delete landed, so it must stay present.
      ble.deviceFiles[id] = 60;
      await _until(
        () => ble.deleteFrames.isNotEmpty,
        reason: 'the automatic flush wrote 1A/10',
      );

      // The write completed but the device never ACKed. The controller's
      // ACK window is 1.5 s; wait past it (the retry after the failed
      // confirmation proves the timeout actually elapsed).
      await _until(
        () => ble.deleteCount(id) >= 2,
        timeout: const Duration(seconds: 3),
        reason:
            'the 1.5 s ACK timeout elapsed and the still-present file was '
            'retried with a second 1A/10',
      );

      expect(
        c.pendingDeviceDeleteCount,
        1,
        reason:
            'a completed write is not proof of deletion: without a 1A/10 ACK '
            'or a fresh list omitting the id the candidate must stay queued',
      );
      expect(c.pendingDeviceDeleteIds, [id]);
      expect(
        c.files.map((f) => f.fileId),
        contains(id),
        reason: 'the row must not disappear before any evidence arrives',
      );
      expect(
        statuses,
        isNot(contains(_successMessage)),
        reason: 'the UI must not claim success while the device file is intact',
      );
    },
  );

  test('a rejected 1A/10 must keep the candidate and the row', () async {
    final ble = _FakeBle()..autoAckDelete = false;
    final c = _controller(ble);
    final id = _newFileId();
    final statuses = _recordStatuses(c);

    await _seedCandidate(c, ble, id);
    ble.deviceFiles[id] = 60;
    await _until(
      () => ble.deleteFrames.isNotEmpty,
      reason: 'the automatic flush wrote 1A/10',
    );
    // statusByte 0 = explicit refusal.
    ble.emitDeleteAck(success: false);
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(
      c.pendingDeviceDeleteCount,
      1,
      reason: 'a refused delete must never clear the candidate',
    );
    expect(c.pendingDeviceDeleteIds, [id]);
    expect(c.files.map((f) => f.fileId), contains(id));
    expect(statuses, isNot(contains(_successMessage)));
  });

  // ── delete-ack-success-inventory-still-lists-id ───────────────────────
  // A success ACK only proves the command was accepted. If the follow-up
  // inventory still lists the id, the candidate must stay: only inventory
  // omission may confirm.

  test('a success ACK followed by an inventory that still lists the id stays pending', () async {
    final ble = _FakeBle()..removeFileOnDelete = false;
    final c = _controller(
      ble,
      deleteFlushDelay: const Duration(milliseconds: 300),
    );
    final id = _newFileId();
    final statuses = _recordStatuses(c);

    await _seedCandidate(c, ble, id);
    // Let any stale status-0 inventory page drain, then restore the exact
    // manifest for the delete decision.
    await _drainStaleInventory();
    c.files = [_entry(id, frames: 3)];
    ble.deviceFiles[id] = 60;
    final filesBefore = c.files.map((f) => f.fileId).toList();
    final statusBefore = c.statusMessage;
    final phaseBefore = c.phase;

    // The first delete was ACKed, but the confirmation list still carried
    // the id, so the candidate reset and wrote a second 1A/10. Reaching two
    // writes proves the ACK+inventory pair was processed.
    await _until(
      () => ble.deleteCount(id) >= 2,
      timeout: const Duration(seconds: 2),
      reason:
          'the success ACK was followed by an inventory containing the id, '
          'so the candidate retried instead of being removed',
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(
      c.pendingDeviceDeleteCount,
      1,
      reason: 'a success ACK alone is not deletion evidence',
    );
    expect(c.pendingDeviceDeleteIds, [id]);
    expect(
      c.files.map((f) => f.fileId),
      filesBefore,
      reason: 'the row must not disappear while the device still lists it',
    );
    expect(
      c.phase,
      phaseBefore,
      reason: 'no phase transition on a failed proof',
    );
    expect(c.statusMessage, statusBefore, reason: 'no status claim was earned');
    expect(
      statuses,
      isNot(contains(_successMessage)),
      reason: 'the UI must not claim success while the file is still listed',
    );
    expect(
      statuses,
      isNot(contains('文件已删除')),
      reason: 'the generic manual-delete message must stay suppressed',
    );

    // A later inventory that omits the id is the first valid confirmation.
    // Keep the inventory non-empty so this is immediate evidence.
    ble.deviceFiles
      ..remove(id)
      ..[_newFileId()] = 60;
    await c.retryPendingDeviceDeletes();
    await _until(
      () => c.pendingDeviceDeleteCount == 0,
      timeout: const Duration(seconds: 2),
      reason: 'a later inventory without the id confirms the delete',
    );
    expect(c.files.map((f) => f.fileId), isNot(contains(id)));
    expect(statuses, contains(_successMessage));
  });

  // ── delete-empty-inventory-needs-two-generations ──────────────────────
  // An empty list is weaker evidence: a device that is still committing or
  // rebooting can return one empty page. The first complete empty snapshot
  // must not confirm; the second consecutive one may.

  test(
    'the first complete empty inventory does not confirm; the second does',
    () async {
      final ble = _FakeBle()..listPageDelay = const Duration(milliseconds: 120);
      final c = _controller(
        ble,
        deleteFlushDelay: const Duration(milliseconds: 600),
      );
      final id = _newFileId();

      await _seedCandidate(c, ble, id);
      await _drainStaleInventory(const Duration(milliseconds: 160));
      c.files = [_entry(id, frames: 3)];
      // The device lists the file until the delete write lands and removes it
      // then (the fake's `removeFileOnDelete`): every post-delete inventory is
      // empty.
      expect(ble.deviceFiles, {id: 60});
      final listBefore = ble.listRequestCount;

      await _until(
        () => ble.deleteCount(id) >= 1,
        reason: 'the automatic flush wrote 1A/10',
      );
      await _until(
        () => ble.listRequestCount >= listBefore + 2,
        timeout: const Duration(seconds: 2),
        reason:
            'the first empty inventory was processed and a second generation '
            'was requested',
      );

      expect(
        c.pendingDeviceDeleteCount,
        1,
        reason:
            'one complete empty list must not confirm: it can be a device '
            'still committing the delete',
      );
      expect(c.pendingDeviceDeleteIds, [id]);
      expect(c.files.map((f) => f.fileId), contains(id));

      await _until(
        () => c.pendingDeviceDeleteCount == 0,
        timeout: const Duration(seconds: 2),
        reason: 'the second consecutive empty inventory confirms',
      );
      expect(c.files.map((f) => f.fileId), isNot(contains(id)));
    },
  );

  test(
    'a non-empty inventory omitting the id confirms in one generation',
    () async {
      final ble = _FakeBle();
      final c = _controller(
        ble,
        deleteFlushDelay: const Duration(milliseconds: 300),
      );
      final id = _newFileId();

      await _seedCandidate(c, ble, id);
      await _drainStaleInventory();
      c.files = [_entry(id, frames: 3)];
      expect(
        c.files.any((entry) => entry.fileId == id),
        isTrue,
        reason: 'the manifest is published before the confirmation list',
      );
      expect(
        c.files.firstWhere((entry) => entry.fileId == id).payloadBytes,
        480,
      );
      // Another device file remains once the delete write has removed `id`,
      // so the confirmation inventory is non-empty and its omission of `id` is
      // immediate evidence.
      ble.deviceFiles[_newFileId()] = 60;
      final listBefore = ble.listRequestCount;

      await _until(
        () => c.pendingDeviceDeleteCount == 0,
        timeout: const Duration(seconds: 2),
        reason: 'a non-empty list without the id confirms in one generation',
      );
      expect(
        ble.listRequestCount - listBefore,
        // One generation supplies the manifest the write is authorised by
        // (it is requested after `done`, never read from `files`), then the
        // confirmation takes exactly one: no second generation is needed for
        // non-empty lists.
        2,
        reason:
            'one evidence generation before the write, then a single '
            'confirmation generation',
      );
      expect(c.files.map((f) => f.fileId), isNot(contains(id)));
    },
  );

  // ── delete-new-candidate-stranded-after-flush ─────────────────────────
  // `_flushPendingDeviceDeletesLocked` iterates a snapshot of the candidates.
  // A candidate enqueued while that flush runs loses its flush timer to
  // `_deviceDeleteFlushRunning`; if the flush end only reschedules on
  // `retryNeeded`, the new candidate is stranded forever.

  test(
    'a candidate enqueued while a flush is running is never stranded',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final aId = _newFileId();
      final ackGate = Completer<void>();
      // Hold only the ACK: the 1A/10 write itself completes (the fake drops the
      // file from its inventory), and the two-phase flush then waits for the
      // device confirmation while the BLE wire is free for the next take.
      ble.blockedDeleteAcks[aId] = ackGate;
      addTearDown(() {
        if (!ackGate.isCompleted) ackGate.complete();
      });

      await _seedCandidate(c, ble, aId);
      await _until(
        () => ble.deleteTargets.contains(aId),
        reason: "A's 1A/10 write completed and its ACK is held",
      );

      // A second App take starts (and clears the previous take's candidates)
      // while A's flush is still waiting for its ACK and holds
      // `_deviceDeleteFlushRunning`.
      final bId = _newFileId();
      await _seedCandidate(c, ble, bId);
      // Keep the manifest available to any inventory the first flush may
      // publish while it finishes (a publish would rewrite `files`).
      ble.deviceFiles[bId] = 60;
      expect(c.pendingDeviceDeleteIds, [
        bId,
      ], reason: 'a new take supersedes the previous take candidates');

      // B's settle timer fires while A is still waiting; it can only be
      // remembered, not run.
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(
        ble.deleteCount(bId),
        0,
        reason: 'B may not write while A holds the delete lock',
      );
      expect(c.pendingDeviceDeleteIds, [bId]);

      ackGate.complete();

      await _until(
        () => c.pendingDeviceDeleteCount == 0 && ble.deleteCount(bId) >= 1,
        timeout: const Duration(seconds: 3),
        reason:
            'B must be flushed by a reschedule after the running flush ends, '
            'not left pending with no timer',
      );
      expect(
        c.files.map((f) => f.fileId),
        isNot(contains(bId)),
        reason: 'the confirmed candidate row is removed exactly once',
      );
    },
  );

  // ── start-queued-behind-finalize-keeps-auto-delete ────────────────────
  // The queued start runs as soon as the realtime final arrives — the same
  // event that enqueues this take's auto-delete candidate. It must let that
  // already-armed pass decide before `_resetDeviceDeleteSession` clears the
  // candidate, otherwise starting inside the save window silently skips the
  // device deletion.

  test('a queued start lets the finished take auto-delete first', () async {
    final ble = _FakeBle();
    final c = _controller(
      ble,
      deleteFlushDelay: const Duration(milliseconds: 40),
    );
    final id = _newFileId();
    final take = await _beginCandidate(c, ble, id);
    await c.stopRecord();
    ble.emitStatus(0);
    ble.deviceFiles[id] = 3 * OfflineFileEntry.listUnitsPerFrame;
    await _until(() => !c.recording, reason: 'device confirmed stop');
    await _until(
      () => c.files.any((entry) => entry.fileId == id),
      reason: 'status-0 inventory published with the manifest entry',
    );
    c.files = [_entry(id, frames: 3)];

    // The user presses start while the previous transport is still up.
    expect(await c.startRecord(), isTrue);
    expect(c.startQueued, isTrue);

    _emitDone(c, id, take.path, take.takeToken);

    await _until(
      () => c.pendingDeviceDeleteCount == 0 && ble.deleteCount(id) == 1,
      reason: 'the finished take is deleted before the queued start runs',
    );
    await _until(() => c.recording, reason: 'the queued start ran afterwards');
    expect(c.startQueued, isFalse);
    final deleteIndex = ble.writes.indexWhere(_isDelete);
    expect(deleteIndex, greaterThanOrEqualTo(0));
    expect(
      ble.writes
          .skip(deleteIndex + 1)
          .where((f) => _sameFrame(f, DeviceCommands.startRecord()))
          .length,
      1,
      reason: 'the queued 0x18/82 01 goes out only after the delete write',
    );
  });

  // ── cancel-queued-start-keeps-auto-delete ─────────────────────────────
  // The cancel lands inside the delete window, after the realtime final
  // already armed the delete pass. It must drop only the parked
  // `0x18/82 01` and leave the finished take's deletion untouched.

  test(
    'cancelling a queued start keeps the finished take auto-delete',
    () async {
      final ble = _FakeBle();
      final c = _controller(
        ble,
        deleteFlushDelay: const Duration(milliseconds: 40),
      );
      final id = _newFileId();
      final take = await _beginCandidate(c, ble, id);
      await c.stopRecord();
      ble.emitStatus(0);
      ble.deviceFiles[id] = 3 * OfflineFileEntry.listUnitsPerFrame;
      await _until(() => !c.recording, reason: 'device confirmed stop');
      await _until(
        () => c.files.any((entry) => entry.fileId == id),
        reason: 'status-0 inventory published with the manifest entry',
      );
      c.files = [_entry(id, frames: 3)];

      expect(await c.startRecord(), isTrue);
      expect(c.startQueued, isTrue);

      // The final arrives first (the delete pass is now armed), then the user
      // cancels while that pass is still waiting out its flush delay.
      ble.writes.clear();
      _emitDone(c, id, take.path, take.takeToken);
      await c.stopRecord();

      expect(c.startQueued, isFalse);
      expect(c.canStopRecording, isFalse);
      expect(c.statusMessage, '已取消自动开始');
      expect(
        ble.writes.where((f) => _sameFrame(f, DeviceCommands.stopRecord())),
        isEmpty,
        reason: 'cancelling never writes 0x18/82 00',
      );
      expect(
        ble.writes.where((f) => _sameFrame(f, DeviceCommands.startRecord())),
        isEmpty,
        reason: 'the cancelled queue never writes 0x18/82 01',
      );

      // The previous take still deletes: cancelling must not clear its pass.
      await _until(
        () => c.pendingDeviceDeleteCount == 0 && ble.deleteCount(id) == 1,
        reason: 'the finished take is still deleted after the cancel',
      );
      await pumpEventQueue();
      expect(c.recording, isFalse);
      expect(
        ble.writes.where((f) => _sameFrame(f, DeviceCommands.startRecord())),
        isEmpty,
        reason: 'nothing revives the cancelled start after the pass',
      );
    },
  );

  // ── Rapid stop→start with a late manifest ─────────────────────────
  // A manual start used to drop every pending candidate before `01`, so a
  // deletion the finished take had scheduled was silently skipped. This gives a
  // proven-idle device one *bounded* pass over those candidates first. These
  // tests pin the two sides of that window: a manifest that arrives while the
  // drain is waiting is used (delete before `01`), and a manifest that misses
  // the window is fail-closed (the unwritten intent is retired, not replayed
  // against an id the new take may reuse).

  test('a rapid stop→start finishes a late manifest before 01 and keeps the '
      'written candidate until the new take ends', () async {
    final ble = _FakeBle();
    final c = _controller(
      ble,
      deleteFlushDelay: const Duration(milliseconds: 20),
      preStartWait: const Duration(milliseconds: 500),
    );
    final id = _newFileId();
    final statuses = _recordStatuses(c);

    await _seedCandidate(c, ble, id, manifestKnown: false);
    // Burn the hold ladder while the manifest is missing, so only the
    // pre-start drain can discover the late entry.
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(c.pendingDeviceDeleteCount, 1);
    expect(ble.deleteCount(id), 0);

    // The device publishes the manifest only on the next inventory request:
    // the status-0 list predates `done`, so the drain must ask again.
    ble.deviceFiles[id] = 3 * OfflineFileEntry.listUnitsPerFrame;
    ble.writes.clear();

    expect(await c.startRecord(), isTrue);
    final deleteIndex = ble.writes.indexWhere(_isDelete);
    final startIndex = ble.writes.indexWhere(
      (frame) => _sameFrame(frame, DeviceCommands.startRecord()),
    );
    expect(
      deleteIndex,
      greaterThanOrEqualTo(0),
      reason: 'the late manifest must be used, not dropped with the take',
    );
    expect(
      startIndex,
      greaterThan(deleteIndex),
      reason:
          'the drain owns the device before 01; the delete write must land '
          'first',
    );
    expect(ble.deleteTargets, [id]);
    expect(ble.deleteCount(id), 1);
    expect(
      c.pendingDeviceDeleteIds,
      [id],
      reason:
          'one empty confirmation is not deletion evidence, so the written '
          'candidate must cross into the new take instead of being retired',
    );
    expect(c.recording, isTrue, reason: 'the new take really started');

    // Ending the new take gives the written candidate its confirmation
    // trigger. A device that ACKs the delete but still lists the file while
    // committing is modelled: the status-0 list carries the manifest, then
    // the commit completes and the confirmation list omits it. Let the new
    // take's own (empty) auto inventory settle first, so the only list that
    // can publish the manifest is the status-0 generation below.
    await c.stopRecord();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    ble.deviceFiles[id] = 60;
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'second take stopped');
    await _until(
      () => c.files.any((entry) => entry.fileId == id),
      reason: 'the status-0 inventory still lists the committing file',
    );
    ble.deviceFiles.remove(id);
    await _until(
      () => c.pendingDeviceDeleteCount == 0,
      timeout: const Duration(seconds: 3),
      reason: 'the written candidate is confirmed after the new take',
    );
    expect(
      ble.deleteCount(id),
      1,
      reason: 'confirmation must never write a second 1A/10',
    );
    expect(statuses, contains(_successMessage));
  });

  test('a pre-start drain probe failure retires the candidate and still lets '
      'the new take start', () async {
    final ble = _FakeBle();
    var probeCalls = 0;
    final c = _controller(
      ble,
      deleteFlushDelay: const Duration(milliseconds: 20),
      preStartWait: const Duration(milliseconds: 500),
      opusProbe: (path) async {
        probeCalls++;
        return OpusSampleVerdict.undecodable;
      },
    );
    final id = _newFileId();

    await _seedCandidate(c, ble, id, manifestKnown: false);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(c.pendingDeviceDeleteCount, 1);
    expect(ble.deleteCount(id), 0);

    ble.deviceFiles[id] = 3 * OfflineFileEntry.listUnitsPerFrame;
    ble.writes.clear();
    expect(await c.startRecord(), isTrue);
    expect(ble.deleteFrames, isEmpty,
        reason: 'a failed drain probe must never write 1A/10');

    await _until(
      () => c.deviceDeleteStatusForFileId(id)?.stage == DeviceDeleteStage.kept,
      timeout: const Duration(seconds: 2),
      reason: 'drain retired the candidate after the failed probe',
    );
    final status = c.deviceDeleteStatusForFileId(id)!;
    expect(status.reason, DeviceDeleteReason.localIncomplete);
    expect(status.localCopyConfirmed, isFalse);
    expect(probeCalls, 1);
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
    expect(c.recording, isTrue, reason: 'the new take still started');
  });

  test('a manifest that misses the pre-start window retires the unwritten '
      'candidate and is never replayed across the take', () async {
    final ble = _FakeBle();
    final c = _controller(
      ble,
      deleteFlushDelay: const Duration(milliseconds: 20),
      preStartWait: const Duration(milliseconds: 200),
    );
    final id = _newFileId();

    await _seedCandidate(c, ble, id, manifestKnown: false);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    ble.writes.clear();

    expect(await c.startRecord(), isTrue);
    expect(
      ble.deleteFrames,
      isEmpty,
      reason:
          'no inventory started after `done` proves this file, so the '
          'proven-idle device is still not enough for a delete',
    );
    expect(
      c.pendingDeviceDeleteCount,
      0,
      reason:
          'after 01 the device may reuse the id; an unwritten intent must be '
          'retired fail closed, never replayed',
    );
    expect(c.deviceDeleteStatusForFileId(id)?.stage, DeviceDeleteStage.kept);
    expect(
      c.deviceDeleteStatusForFileId(id)?.reason,
      DeviceDeleteReason.supersededByNewTake,
    );

    // A manifest and a normal stop afterwards must not resurrect the intent.
    ble.deviceFiles[id] = 60;
    c.files = [_entry(id, frames: 3)];
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'second take stopped');
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(ble.deleteCount(id), 0);
    expect(c.pendingDeviceDeleteCount, 0);
    expect(c.offlineDeleteClaimCount, 0);
  });

  test('a rejected 01 keeps the candidate and the manifest arriving later is '
      'retried by the normal ladder', () async {
    final ble = _FakeBle();
    final c = _controller(
      ble,
      deleteFlushDelay: const Duration(milliseconds: 20),
      preStartWait: const Duration(milliseconds: 200),
    );
    final id = _newFileId();

    await _seedCandidate(c, ble, id, manifestKnown: false);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(c.pendingDeviceDeleteIds, [id]);

    ble.rejectStartWrites = true;
    ble.writes.clear();
    expect(await c.startRecord(), isFalse);
    expect(
      c.pendingDeviceDeleteIds,
      [id],
      reason:
          'a failed 01 started nothing: the previous take\'s delete intent '
          'must survive so the retry ladder can finish it',
    );
    expect(ble.deleteFrames, isEmpty);

    // The start failure re-armed the ladder; the late manifest now lets the
    // normal flush decide, without any new take.
    ble.rejectStartWrites = false;
    c.files = [_entry(id, frames: 3)];
    ble.deviceFiles[id] = 60;
    await _until(
      () => c.pendingDeviceDeleteCount == 0 && ble.deleteCount(id) == 1,
      timeout: const Duration(seconds: 3),
      reason: 'the retained candidate is retried once the manifest exists',
    );
  });

  test(
    'a start refused by the busy probe never drains and keeps the candidate',
    () async {
      final ble = _FakeBle();
      final c = _controller(
        ble,
        deleteFlushDelay: const Duration(milliseconds: 20),
        preStartWait: const Duration(milliseconds: 200),
      );
      final id = _newFileId();

      await _seedCandidate(c, ble, id, manifestKnown: false);
      await Future<void>.delayed(const Duration(milliseconds: 250));

      // The probe answers "already recording": the drain must not run, even
      // though the manifest would make the candidate deletable.
      ble.deviceInfoRecording = true;
      ble.deviceFiles[id] = 60;
      ble.writes.clear();
      expect(await c.startRecord(), isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(
        ble.writes.where((f) => _sameFrame(f, DeviceCommands.startRecord())),
        isEmpty,
        reason: 'a refused start never writes 0x18/82 01',
      );
      expect(
        ble.deleteFrames,
        isEmpty,
        reason: 'the drain is only allowed after a fresh "idle" answer',
      );
      expect(c.pendingDeviceDeleteIds, [
        id,
      ], reason: 'a refused start consumes nothing');

      // The device turns idle and the manifest is known: the retry still
      // finishes the previous take's delete. The busy answer had put the
      // controller into "device is recording" state, so the device must stop
      // its own take first (the App never owned it).
      ble.emitStatus(0);
      await _until(() => !c.recording, reason: 'device-key take stopped');
      await _until(
        () => !c.realtimeState.active,
        reason: 'the device-key live stream closed',
      );
      ble.deviceInfoRecording = false;
      c.files = [_entry(id, frames: 3)];
      await c.retryPendingDeviceDeletes();
      await _until(
        () => c.pendingDeviceDeleteCount == 0 && ble.deleteCount(id) == 1,
        timeout: const Duration(seconds: 3),
        reason: 'the candidate kept across the refused start is retried',
      );
    },
  );

  test(
    'the pre-start drain never deletes without a byte-exact local copy',
    () async {
      final ble = _FakeBle();
      final c = _controller(
        ble,
        deleteFlushDelay: const Duration(milliseconds: 20),
        preStartWait: const Duration(milliseconds: 300),
      );
      final id = _newFileId();

      await _seedCandidate(c, ble, id, manifestKnown: false);
      await Future<void>.delayed(const Duration(milliseconds: 250));

      // The local .opus disappears after the candidate was created. The
      // manifest is byte-exact, so only the local-copy gate can veto.
      final local = File(await _exportPath(id));
      expect(local.existsSync(), isTrue);
      local.deleteSync();
      ble.deviceFiles[id] = 3 * OfflineFileEntry.listUnitsPerFrame;
      ble.writes.clear();

      expect(await c.startRecord(), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(
        ble.deleteCount(id),
        0,
        reason:
            'the drain re-reads the local file; a missing copy can never '
            'authorise a device delete',
      );
      expect(
        ble.deviceFiles.containsKey(id),
        isTrue,
        reason: 'the device file is kept',
      );
      expect(
        c.pendingDeviceDeleteCount,
        0,
        reason: 'the unwritten intent is retired after 01, not replayed',
      );
      expect(
        ble.writes.where((f) => _sameFrame(f, DeviceCommands.startRecord())),
        isNotEmpty,
      );
    },
  );

  test(
    'the pre-start drain never deletes on a payloadBytes mismatch',
    () async {
      final ble = _FakeBle();
      final c = _controller(
        ble,
        deleteFlushDelay: const Duration(milliseconds: 20),
        preStartWait: const Duration(milliseconds: 300),
      );
      final id = _newFileId();

      await _seedCandidate(c, ble, id, manifestKnown: false);
      await Future<void>.delayed(const Duration(milliseconds: 250));

      // The device manifest is longer than the local mirror (the usual
      // finalize tail). The drain must not turn that into a pull-and-delete;
      // it keeps the device file.
      ble.deviceFiles[id] = 4 * OfflineFileEntry.listUnitsPerFrame;
      ble.writes.clear();

      expect(await c.startRecord(), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(
        ble.deleteCount(id),
        0,
        reason: 'manifest != local bytes never reaches 1A/10',
      );
      expect(
        c.offlineDeleteClaimCount,
        0,
        reason:
            'the drain does not start an offline completion pull for a file '
            'the new take is about to replace',
      );
      expect(ble.deviceFiles.containsKey(id), isTrue);
      expect(c.pendingDeviceDeleteCount, 0);
      expect(
        ble.writes.where((f) => _sameFrame(f, DeviceCommands.startRecord())),
        isNotEmpty,
      );
    },
  );

  // ── delete-manual-retry-keeps-exhausted-ladder ────────────────────────
  // `retryPendingDeviceDeletes()` calls the flush directly. If the retry
  // ladder is already exhausted, a manual retry that still holds arms nothing
  // and the automatic ladder never resumes.

  test('a manual retry must re-arm the exhausted retry ladder', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final id = _newFileId();

    // Manifest missing: the candidate is held and the ladder burns out.
    await _seedCandidate(c, ble, id, manifestKnown: false);
    await Future<void>.delayed(const Duration(milliseconds: 160));
    expect(
      c.pendingDeviceDeleteCount,
      1,
      reason: 'a missing manifest holds the candidate',
    );
    expect(ble.deleteCount(id), 0, reason: 'no blind delete');

    // A manual retry while still held must reset the ladder, not spend the
    // last automatic chance.
    await c.retryPendingDeviceDeletes();
    expect(c.pendingDeviceDeleteCount, 1, reason: 'still held');

    // The manifest now arrives (byte-exact). No inventory is requested here:
    // only a pass of the re-armed ladder asks the device for it.
    c.files = [_entry(id, frames: 3)];
    ble.deviceFiles[id] = 60;

    await _until(
      () => c.pendingDeviceDeleteCount == 0 && ble.deleteCount(id) >= 1,
      timeout: const Duration(seconds: 2),
      reason:
          'after a manual retry the automatic ladder must be able to run '
          'again once the manifest is available',
    );
  });

  // ── delete-recording-end-does-not-flush-held ──────────────────────────
  // `1A/0A done` can arrive before `0x18/82 status 0`. The candidate is then
  // held by `currentlyRecording`; if the ladder burns out before the device
  // turns idle, nothing retries it.

  test('turning idle must flush a candidate held by a live take', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final id = _newFileId();

    final take = await _beginCandidate(c, ble, id);
    await c.stopRecord();
    // done reaches us while the device still reports status=recording.
    _emitDone(c, id, take.path, take.takeToken);
    await _until(
      () => c.pendingDeviceDeleteCount == 1,
      reason: 'the candidate is held while the take still looks live',
    );
    expect(c.recording, isTrue, reason: 'status 0 has not arrived yet');

    await Future<void>.delayed(const Duration(milliseconds: 160));
    expect(
      c.pendingDeviceDeleteCount,
      1,
      reason: 'the retry ladder burns out while the device is busy',
    );
    expect(ble.deleteCount(id), 0, reason: 'never delete a live file');

    // The device file is still present and the device would list it. No
    // list/trigger may fire before idle, and the inventory request that status
    // 0 issues is refused: a completed list cannot stand in for the trigger.
    // Only the evidence generation the flush itself requests after the
    // recording→idle transition is answered.
    c.files = [_entry(id, frames: 3)];
    ble.deviceFiles[id] = 60;
    ble.rejectListsUntilDelete = true;
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(
      ble.deleteCount(id),
      0,
      reason: 'the exhausted ladder must not fire on its own before idle',
    );

    final listBefore = ble.listRequestCount;
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'device confirmed stop');
    await _until(
      () => ble.listRequestCount > listBefore,
      reason: 'the status-0 inventory request was issued and refused',
    );
    expect(ble.deleteCount(id), 0);
    ble.rejectListsUntilDelete = false;

    await _until(
      () => c.pendingDeviceDeleteCount == 0 && ble.deleteCount(id) >= 1,
      timeout: const Duration(seconds: 2),
      reason:
          'the recording→idle transition must schedule a pending flush so the '
          'held candidate is re-evaluated',
    );
  });

  // ── delete-list-complete-does-not-flush-held ──────────────────────────
  // A candidate held for `devicePayloadBytes == null` never sees the inventory
  // that finally carries its `payloadBytes`: the file-list completion only
  // kicks realtime/auto-transfer, never the pending flush.

  test('a completed inventory with the missing manifest triggers the flush', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final id = _newFileId();

    final take = await _beginCandidate(c, ble, id);
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'device confirmed stop');
    await _until(
      () => c.statusMessage == '0 条录音',
      reason: 'the status-0 inventory completed with no entries',
    );
    _emitDone(c, id, take.path, take.takeToken);
    await _until(
      () => c.pendingDeviceDeleteCount == 1,
      reason: 'the missing manifest holds the candidate',
    );

    await Future<void>.delayed(const Duration(milliseconds: 160));
    expect(
      c.pendingDeviceDeleteCount,
      1,
      reason: 'the retry ladder burns out before the manifest exists',
    );
    expect(ble.deleteCount(id), 0);

    // The next inventory carries the exact manifest entry.
    ble.deviceFiles[id] = 60;
    await c.refreshDeviceFiles();
    expect(
      c.files.map((f) => f.fileId),
      contains(id),
      reason: 'the arrived inventory carries the manifest entry',
    );

    await _until(
      () => c.pendingDeviceDeleteCount == 0 && ble.deleteCount(id) >= 1,
      timeout: const Duration(seconds: 2),
      reason:
          'a completed file list that supplies the manifest must schedule the '
          'pending flush instead of leaving the candidate parked',
    );
  });

  // ── delete-retry-burn-while-disconnected ──────────────────────────────
  // A drop keeps the candidates but the armed flush timer returns early
  // (not connected) and is consumed. `emitConnection(true)` — a reconnect
  // without a full `connect()` — never flushed, so the candidate had no next
  // trigger.

  test(
    'a reconnect (connectionState true) re-arms the pending flush',
    () async {
      final ble = _FakeBle();
      final c = _controller(
        ble,
        deleteFlushDelay: const Duration(milliseconds: 50),
      );
      final id = _newFileId();

      final take = await _beginCandidate(c, ble, id);
      await c.stopRecord();
      ble.emitStatus(0);
      await _until(() => !c.recording, reason: 'device confirmed stop');
      await _until(
        () => c.statusMessage == '0 条录音',
        reason: 'the status-0 inventory completed with no entries',
      );
      _emitDone(c, id, take.path, take.takeToken);
      await _until(
        () => c.pendingDeviceDeleteCount == 1,
        reason: 'the missing manifest holds the candidate',
      );

      // Burn the retry ladder while still connected: the 50 ms flush plus both
      // 20 ms retries can only hold the candidate because no manifest exists.
      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(
        c.pendingDeviceDeleteCount,
        1,
        reason: 'an exhausted ladder must keep the missing-manifest candidate',
      );
      expect(ble.deleteCount(id), 0, reason: 'no manifest, no delete write');

      // Drop the link before the settle timer fires.
      ble.emitConnection(false);
      await _until(() => !c.connected, reason: 'disconnected');
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(
        c.pendingDeviceDeleteCount,
        1,
        reason: 'a disconnect keeps the candidate',
      );
      expect(ble.deleteCount(id), 0, reason: 'no write while disconnected');

      // The manifest is only obtainable from a fresh inventory after the drop.
      // Do not inject `c.files`: the reconnect must request 1B/0E itself.
      ble.deviceFiles[id] = 60;
      final listGate = Completer<void>();
      ble.listPageGate = listGate;
      final listBefore = ble.listRequestCount;

      // Reconnect without a full connect() handshake.
      ble.emitConnection(true);
      await _until(() => c.connected, reason: 'reconnected');
      await _until(
        () => ble.listRequestCount > listBefore,
        reason:
            'a reconnect with a pending candidate must request the device '
            'inventory before deleting',
      );

      // Hold the inventory past the flush delay and both retries. `files` was
      // cleared on disconnect, so without the 1B/0E page there is no
      // payloadBytes evidence and no delete may be written.
      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(
        ble.deleteCount(id),
        0,
        reason: 'no 1A/10 before the reconnect inventory completes',
      );
      expect(c.pendingDeviceDeleteCount, 1);

      listGate.complete();
      await _until(
        () => c.pendingDeviceDeleteCount == 0 && ble.deleteCount(id) >= 1,
        timeout: const Duration(seconds: 2),
        reason:
            'the completed inventory supplies the manifest and the reconnect '
            'must reset the exhausted ladder, then flush',
      );
    },
  );

  // ── settings-busy: corrupt / non-boolean auto-delete ──────────────────

  test('a corrupt settings file must fail closed for auto delete', () async {
    final dir = await Directory.systemTemp.createTemp('r9_corrupt_settings_');
    final corrupt = File(p.join(dir.path, 'app_settings.json'));
    addTearDown(() async {
      AppSettingsStore.debugFileOverride = settingsFile;
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    // Drain queued writes against the shared file before switching over.
    await AppSettingsStore.save(const AppSettings(), strict: true);
    AppSettingsStore.debugFileOverride = corrupt;
    await corrupt.writeAsString('{not-json');

    final loaded = await AppSettingsStore.load();
    expect(
      loaded.autoDeleteDeviceRecordings,
      isFalse,
      reason:
          'an unreadable settings file must never grant delete permission; '
          'the user may have turned the switch off',
    );
    expect(
      await corrupt.readAsString(),
      '{not-json',
      reason: 'load must not rewrite or destroy the unreadable file',
    );

    final ble = _FakeBle();
    final c = RecorderController(
      loadPersistedState: true,
      ble: ble,
      audioProfileSink: (_) async {},
      persistedDeviceLoader: () async =>
          (bound: false, device: null, info: null),
    );
    addTearDown(c.dispose);

    await _until(
      () => c.autoDeleteDeviceRecordings == false,
      timeout: const Duration(seconds: 2),
      reason:
          'the controller must inherit autoDelete=false from the corrupt '
          'settings file',
    );
  });

  test('only JSON boolean true enables auto delete', () {
    for (final value in <Object?>[
      'false',
      'true',
      0,
      1,
      null,
      <String, dynamic>{},
    ]) {
      final settings = AppSettings.fromJson({
        'autoDeleteDeviceRecordings': value,
      });
      expect(
        settings.autoDeleteDeviceRecordings,
        isFalse,
        reason:
            'a non-boolean value ($value) must not be read as "enabled"; only '
            'an explicit JSON true may authorise device deletes',
      );
    }

    expect(
      AppSettings.fromJson(const {'autoDeleteDeviceRecordings': true})
          .autoDeleteDeviceRecordings,
      isTrue,
      reason: 'an explicit true keeps the feature on',
    );
    expect(
      AppSettings.fromJson(const <String, dynamic>{})
          .autoDeleteDeviceRecordings,
      isTrue,
      reason: 'a missing key keeps the existing default',
    );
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

/// Take token minted by the [_FakeBle.successfulStartWrites]-th App start.
int _takeTokenFor(_FakeBle ble) =>
    _fixedNow.millisecondsSinceEpoch + ble.successfulStartWrites - 1;

/// A fileId well after "now" so the take-ownership timestamp gate passes.
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  final id = seconds + 3000 + _fileIdCounter++;
  _usedFileIds.add(id);
  return id;
}

/// App start → live state → App stop → status 0 → inventory → `done`.
///
/// The candidate only exists when every auto-delete precondition holds, so the take is
/// seeded through the controller's documented seam instead of a socket.
Future<void> _seedCandidate(
  RecorderController c,
  _FakeBle ble,
  int fileId, {
  bool manifestKnown = true,
}) async {
  final take = await _beginCandidate(c, ble, fileId);
  await c.stopRecord();
  ble.emitStatus(0);
  if (manifestKnown) {
    // The device still holds the take and every inventory generation must say
    // so. The start-time `autoRealtime` list can still be queued at this point
    // and its publish rewrites `files` as a whole, so a manual assignment alone
    // would leave the flush without a manifest entry (`devicePayloadBytes ==
    // null` holds the candidate forever on an unfixed controller).
    ble.deviceFiles[fileId] = 3 * OfflineFileEntry.listUnitsPerFrame;
  }
  await _until(() => !c.recording, reason: 'device confirmed stop');
  if (manifestKnown) {
    // Wait for an inventory that actually carries the entry, so no later
    // generation can hide the manifest from the flush.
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
  _FakeBle ble,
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

/// Collects every distinct status message so a transient optimistic
/// 「已删除设备端录音（本次）」 cannot be hidden by a later refresh.
List<String?> _recordStatuses(RecorderController c) {
  final seen = <String?>[];
  c.addListener(() {
    final message = c.statusMessage;
    if (seen.isEmpty || seen.last != message) seen.add(message);
  });
  return seen;
}

RecorderController _controller(
  _FakeBle ble, {
  Duration deleteFlushDelay = const Duration(milliseconds: 20),
  List<Duration> retryDelays = const [
    Duration(milliseconds: 20),
    Duration(milliseconds: 20),
  ],
  // Bounded window a manual start gives the previous take's pending
  // auto-delete before `0x18/82 01` goes out. Short here so the retirement
  // tests stay fast; the production default is 1500 ms.
  Duration preStartWait = const Duration(milliseconds: 400),
  Future<OpusSampleVerdict> Function(String path)? opusProbe,
}) {
  final controller = RecorderController(
    loadPersistedState: false,
    ble: ble,
    opusSampleProbe: opusProbe ?? _probeOk,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: deleteFlushDelay,
    deviceDeleteRetryDelays: retryDelays,
    deviceDeletePreStartWait: preStartWait,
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

Future<OpusSampleVerdict> _probeOk(String path) async => OpusSampleVerdict.ok;

OfflineFileEntry _entry(int fileId, {required int frames}) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 3),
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

/// Waits for any status-0 inventory page still in flight to land. Callers then
/// install the manifest/inventory they want the delete decision to see.
Future<void> _drainStaleInventory([
  Duration quiet = const Duration(milliseconds: 40),
]) async {
  await Future<void>.delayed(quiet);
}

Future<Directory> _exportsDir() async => _testRoot.exportsDir;

Future<String> _exportPath(int fileId) async => _testRoot.exportPath(fileId);

// ── fake BLE ─────────────────────────────────────────────────────────────

/// Minimal BleService stand-in: records writes and lets tests inject packets.
///
/// Inventory answers are snapshotted when the page is emitted, so a page always
/// describes the device state after any delete write that happened before it.
class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  final List<List<int>> writes = [];

  /// Device-side inventory: fileId → list `sizeBytes` (20 units per frame).
  final Map<int, int> deviceFiles = {};

  /// 1A/10 success ACKs for these ids are held until the completer is
  /// released. The write itself completes, so the inventory already reflects
  /// the deletion while the flush still waits for its confirmation.
  final Map<int, Completer<void>> blockedDeleteAcks = {};

  bool connectedFlag = true;

  /// `null` means "never answer getDeviceInfo" (probe timeout).
  bool? deviceInfoRecording = false;

  /// When false the delete write completes but the device never ACKs.
  bool autoAckDelete = true;
  bool rejectDelete = false;

  /// When true, `0x18/82 01` is recorded in [writes] and then fails like a
  /// dropped/refused BLE write. The start flow must keep the previous take's
  /// delete intent instead of retiring it (nothing new was started).
  bool rejectStartWrites = false;

  /// Successful `0x18/82 01` writes. Each one mints the controller's next take
  /// token (resume writes the same frame, but this suite never resumes).
  int successfulStartWrites = 0;

  /// When false the delete write completes and ACKs success, but the device
  /// inventory still lists the file. Only the follow-up list may confirm.
  bool removeFileOnDelete = true;

  /// While true, inventory requests sent before the first delete write are
  /// refused (a stale/refusing device), so a test can prove which transition
  /// triggered a flush.
  bool rejectListsUntilDelete = false;

  int listAnswersRemaining = 99;
  int listRequestCount = 0;
  Duration deleteAckDelay = const Duration(milliseconds: 1);
  Duration listPageDelay = const Duration(milliseconds: 2);

  /// When set, the next 1B/0E page is captured but not emitted until this
  /// completer is released, so a test can observe the controller while the
  /// reconnect inventory is still in flight.
  Completer<void>? listPageGate;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<bool> get connectionState => _connection.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => connectedFlag;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    if (rejectStartWrites && _sameFrame(frame, DeviceCommands.startRecord())) {
      throw StateError('start rejected');
    }
    if (_sameFrame(frame, DeviceCommands.startRecord())) {
      successfulStartWrites++;
    }

    if (_sameFrame(frame, DeviceCommands.getDeviceInfo())) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        // The controller arms the start probe only after this write completes;
        // a microtask would land before the probe exists and be dropped.
        Timer.run(() {
          if (!_packets.isClosed) emitDeviceInfo(recording);
        });
      }
      return;
    }

    if (_isListRequest(frame)) {
      listRequestCount++;
      if (rejectListsUntilDelete && deleteFrames.isEmpty) {
        emitRejectedList();
        return;
      }
      if (listAnswersRemaining <= 0) return;
      listAnswersRemaining--;
      Timer(listPageDelay, () async {
        final gate = listPageGate;
        if (gate != null) await gate.future;
        if (!connectedFlag || _packets.isClosed) return;
        emitListPage(Map<int, int>.of(deviceFiles));
      });
      return;
    }

    if (_isDelete(frame)) {
      final id = _deleteFileId(frame);
      final ackGate = blockedDeleteAcks[id];
      if (rejectDelete) {
        Timer(deleteAckDelay, () {
          if (connectedFlag && !_packets.isClosed) {
            emitDeleteAck(success: false);
          }
        });
        return;
      }
      if (!autoAckDelete) {
        // The command was written but the device did nothing: the file stays.
        return;
      }
      if (removeFileOnDelete) deviceFiles.remove(id);
      Timer(deleteAckDelay, () async {
        if (ackGate != null) await ackGate.future;
        if (connectedFlag && !_packets.isClosed) emitDeleteAck(success: true);
      });
    }
  }

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connection.close();
  }

  List<List<int>> get deleteFrames =>
      writes.where(_isDelete).toList(growable: false);

  List<int> get deleteTargets => deleteFrames.map(_deleteFileId).toList();

  int deleteCount(int fileId) =>
      deleteFrames.where((frame) => _deleteFileId(frame) == fileId).length;

  void emitConnection(bool up) {
    connectedFlag = up;
    if (!_connection.isClosed) _connection.add(up);
  }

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

  void emitRejectedList() {
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: RxCmd.transportTypeAlt,
        cmdId: RxCmd.fileListId,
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
