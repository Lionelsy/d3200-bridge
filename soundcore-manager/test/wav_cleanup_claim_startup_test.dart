// R34 controller contract: the startup transcript race and the
// device-delete-claim interaction with WAV cleanup / local deletion.
//
// Two invariants are pinned here:
//
//   1. `executeWavCleanup` joins the startup transcript load before it copies
//      path-keyed transcripts onto the Opus key. The startup load is held open
//      by `TranscriptStore.debugLoadGate`, so the ordering is proven
//      deterministically instead of by sleeping.
//   2. A finalize-tail offline claim (a device delete still waiting for its
//      exact local copy) suppresses the WAV cleanup, and deleting the local
//      export revokes both the claim and the queued candidate. A later
//      completion pass must not recreate files or queue another device delete.
//
// No device is involved: `_RecordingBle` records every write so “no 1A/10 went
// out” is directly assertable.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:anker_recorder/state/wav_cleanup.dart';
import 'package:anker_recorder/state/wav_cleanup_marker_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'support/app_test_root.dart';
import 'support/fake_ble_service_base.dart';
import 'support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;
late Directory _exports;
late Directory _settingsDir;
late _RecordingBle _ble;

RecorderController _controller({bool loadPersistedState = false}) {
  final controller = RecorderController(
    loadPersistedState: loadPersistedState,
    ble: _ble,
    // This suite is about the cleanup/claim contract, not the Opus probe. The
    // host test runner has no libopus, so the production probe would be
    // `unavailable` and fail closed on every WAV cleanup; the production
    // default stays fail-closed and `opus_sample_probe_test.dart` owns the
    // real verdicts.
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
  );
  addTearDown(controller.dispose);
  return controller;
}

Directory get _markerDir =>
    Directory(p.join(_exports.path, WavCleanupMarkerStore.directoryName));

Future<void> _resetLocalState() async {
  if (await _exports.exists()) {
    await _exports.delete(recursive: true);
  }
  await _exports.create(recursive: true);
  if (await AppSettingsStore.debugFileOverride!.exists()) {
    await AppSettingsStore.debugFileOverride!.delete();
  }
  for (final path in [
    _root.transcriptsFile.path,
    '${_root.transcriptsFile.path}.tmp',
  ]) {
    try {
      final type = FileSystemEntity.typeSync(path);
      if (type == FileSystemEntityType.directory) {
        await Directory(path).delete(recursive: true);
      } else if (type == FileSystemEntityType.file) {
        await File(path).delete();
      }
    } catch (_) {
      // A queued transcript save may settle here; a leftover temp file must
      // not fail the next test's setup.
    }
  }
}

/// Builds the dry-run plan directly from the filesystem so a test can exercise
/// `executeWavCleanup` before the controller's own startup scan has finished.
Future<WavCleanupPlan> _planFor(int fileId, String wavPath) async {
  final entries = await WavCleanup.entries(_exports);
  return WavCleanup.evaluate(
    entries: entries,
    catalogPaths: {fileId: wavPath},
    blockedReason: null,
    isLocked: (_, _, _) => false,
    isPlaying: (_, _) => false,
    now: DateTime.now(),
  );
}

Map<String, dynamic> _savedSettings() =>
    jsonDecode(File(AppSettingsStore.debugFileOverride!.path).readAsStringSync())
        as Map<String, dynamic>;

File _markerFile(int fileId) => File(
  p.join(_exports.path, WavCleanupMarkerStore.directoryName, '$fileId.json'),
);

/// Resolves once the parked `1A/10` delete write has reached the fake.
Future<void> _deleteWriteSeen(_HangingDeleteBle ble) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (ble.deleteWrites == 0) {
    if (DateTime.now().isAfter(deadline)) {
      fail('the 1A/10 delete write never reached the fake');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('wav_cleanup_claim_startup_');
    _settingsDir = await Directory.systemTemp.createTemp(
      'wav_cleanup_claim_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    TranscriptStore.debugLoadGate = null;
    AppSettingsStore.debugFileOverride = null;
    try {
      await _settingsDir.delete(recursive: true);
    } catch (_) {}
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    _ble = _RecordingBle();
    _exports = _root.exportsDir;
    await _resetLocalState();
    TranscriptStore.debugLoadGate = null;
  });

  tearDown(() {
    TranscriptStore.debugLoadGate = null;
  });

  // ── ① startup transcript race ──────────────────────────────────────
  group('startup transcript load', () {
    test(
      'a WAV-keyed transcript moves to the Opus key while the load is held',
      () async {
        const fileId = 4101;
        final pair = writeWavPair(_exports, fileId, frames: 2, label: '周会');
        final opusBytes = File(pair.opusPath).lengthSync();
        await _root.transcriptsFile.parent.create(recursive: true);
        await _root.transcriptsFile.writeAsString(
          jsonEncode({
            'version': 2,
            'byPath': {pair.wavPath: '说话人 1：你好'},
          }),
        );

        // Hold the startup load open. Nothing below depends on wall-clock
        // timing: the cleanup cannot pass this await until the gate completes.
        final gate = Completer<void>();
        TranscriptStore.debugLoadGate = gate;
        final c = _controller(loadPersistedState: true);
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
          TranscriptStore.debugLoadGate = null;
        });

        final plan = await _planFor(fileId, pair.wavPath);
        expect(plan.candidates, hasLength(1));

        var finished = false;
        final future = c
            .executeWavCleanup(plan)
            .whenComplete(() => finished = true);

        // The first call already owns the running flag, so a second one is
        // refused; the first is parked on the transcript load.
        final second = await c.executeWavCleanup(plan);
        expect(second.refusedReason, '正在清理 WAV，请稍后重试');
        expect(
          finished,
          isFalse,
          reason: 'the cleanup must wait for the startup transcript load',
        );
        // Drain the event loop while the load is still held. This is not a
        // sleep: the gate alone decides when the load may finish. It only
        // gives a cleanup that (wrongly) skipped the join enough turns to
        // reach its copy step, so the persisted result below is meaningful.
        await pumpEventQueue(times: 100);
        expect(finished, isFalse);
        expect(
          File(pair.wavPath).existsSync(),
          isTrue,
          reason: 'nothing may be deleted before the load is joined',
        );

        gate.complete();
        final outcome = await future;

        expect(outcome.refusedReason, isNull);
        expect(outcome.deleted, 1);
        expect(File(pair.wavPath).existsSync(), isFalse);
        expect(File(pair.opusPath).lengthSync(), opusBytes);

        // The only copy of the text now lives under the retained Opus key.
        expect(c.transcriptsByPath[pair.opusPath], '说话人 1：你好');
        expect(c.transcriptsByPath.containsKey(pair.wavPath), isFalse);

        final persisted =
            jsonDecode(await _root.transcriptsFile.readAsString())
                as Map<String, dynamic>;
        final byPath = persisted['byPath'] as Map<String, dynamic>;
        expect(byPath[pair.opusPath], '说话人 1：你好');
        expect(byPath.containsKey(pair.wavPath), isFalse);
      },
    );

    test(
      'no transcript is copied to the Opus key while the load is pending',
      () async {
        const fileId = 4104;
        final pair = writeWavPair(_exports, fileId, frames: 2);
        await _root.transcriptsFile.parent.create(recursive: true);
        await _root.transcriptsFile.writeAsString(
          jsonEncode({
            'version': 2,
            'byPath': {pair.wavPath: '磁盘：旧稿'},
          }),
        );

        final gate = Completer<void>();
        TranscriptStore.debugLoadGate = gate;
        final c = _controller(loadPersistedState: true);
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
          TranscriptStore.debugLoadGate = null;
        });

        // A transcript that completed after startup but before the merge. If
        // the cleanup copies before joining the load, this value would land on
        // the Opus key while the load is still unread.
        c.transcriptsByPath[pair.wavPath] = '内存：新稿';
        final plan = await _planFor(fileId, pair.wavPath);
        final future = c.executeWavCleanup(plan);

        await pumpEventQueue(times: 100);
        expect(
          c.transcriptsByPath.containsKey(pair.opusPath),
          isFalse,
          reason:
              'the copy must wait for the startup load, not merely for its '
              'own filesystem proof',
        );
        expect(c.transcriptsByPath[pair.wavPath], '内存：新稿');

        gate.complete();
        final outcome = await future;

        expect(outcome.deleted, 1);
        // The in-memory value wins over the stale persisted one (the load
        // merges with putIfAbsent) and is the one that must survive.
        expect(c.transcriptsByPath[pair.opusPath], '内存：新稿');
        final persisted =
            jsonDecode(await _root.transcriptsFile.readAsString())
                as Map<String, dynamic>;
        expect(
          (persisted['byPath'] as Map<String, dynamic>)[pair.opusPath],
          '内存：新稿',
        );
      },
    );

    test('an unreadable persisted table keeps the WAV and its bytes', () async {
      const fileId = 4102;
      final pair = writeWavPair(_exports, fileId, frames: 1);
      await _root.transcriptsFile.parent.create(recursive: true);
      const damaged = '{not json';
      await _root.transcriptsFile.writeAsString(damaged);
      TranscriptStore.debugLoadGate = null;

      final c = _controller(loadPersistedState: true);
      final plan = await _planFor(fileId, pair.wavPath);
      final outcome = await c.executeWavCleanup(plan);

      expect(outcome.deleted, 0);
      expect(outcome.refusedReason, '无法读取本地转写，WAV 已保留');
      expect(File(pair.wavPath).existsSync(), isTrue);
      expect(File(pair.opusPath).existsSync(), isTrue);
      expect(
        _markerDir.existsSync(),
        isFalse,
        reason: 'a refused cleanup must not leave a marker',
      );
      expect(
        await _root.transcriptsFile.readAsString(),
        damaged,
        reason: 'the unreadable table must never be overwritten',
      );
    });

    test('a missing persisted table is not a failure', () async {
      const fileId = 4103;
      final pair = writeWavPair(_exports, fileId, frames: 1);
      final c = _controller(loadPersistedState: true);
      final plan = await _planFor(fileId, pair.wavPath);

      final outcome = await c.executeWavCleanup(plan);

      expect(outcome.refusedReason, isNull);
      expect(outcome.deleted, 1);
      expect(File(pair.wavPath).existsSync(), isFalse);
    });
  });

  // ── ③ device-delete claims vs. local deletion ─────────────────────
  group('offline delete claim', () {
    test('the dry-run skips a claimed WAV and the cleanup keeps it', () async {
      const fileId = 4201;
      final pair = writeWavPair(_exports, fileId, frames: 2);
      final c = _controller();
      await c.refreshLocalFiles();
      c.seedOfflineDeleteClaimForTesting(
        fileId: fileId,
        opusPath: pair.opusPath,
        manifestBytes: File(pair.opusPath).lengthSync(),
      );

      final plan = await c.prepareWavCleanup();

      expect(plan.candidates, isEmpty);
      expect(plan.wavCount, 1);
      final skip = plan.skips.singleWhere(
        (skip) => skip.path == pair.wavPath,
      );
      expect(skip.reason, WavCleanupSkipReason.deviceDeleteClaimed);

      final outcome = await c.executeWavCleanup(plan);

      expect(outcome.deleted, 0);
      expect(outcome.refusedReason, '没有可清理的 WAV');
      expect(File(pair.wavPath).existsSync(), isTrue);
      expect(File(pair.opusPath).existsSync(), isTrue);
      expect(c.offlineDeleteClaimCount, 1);
      expect(_markerDir.existsSync(), isFalse);
      expect(_ble.writes, isEmpty);
    });

    test(
      'a claim that appears after the dry-run still blocks the unlink',
      () async {
        const fileId = 4202;
        final pair = writeWavPair(_exports, fileId, frames: 2);
        final c = _controller();
        await c.refreshLocalFiles();
        final plan = await c.prepareWavCleanup();
        expect(plan.candidates, hasLength(1));

        // The claim lands between the dry-run and the confirmed delete.
        c.seedOfflineDeleteClaimForTesting(
          fileId: fileId,
          opusPath: pair.opusPath,
          manifestBytes: File(pair.opusPath).lengthSync(),
        );
        final outcome = await c.executeWavCleanup(plan);

        expect(outcome.deleted, 0);
        expect(outcome.refusedReason, '没有可清理的 WAV');
        expect(
          outcome.failed.single,
          contains('设备端删除待确认，暂不清理'),
        );
        expect(File(pair.wavPath).existsSync(), isTrue);
        expect(
          _markerDir.existsSync(),
          isFalse,
          reason: 'no marker may be written for a claimed WAV',
        );
        expect(c.offlineDeleteClaimCount, 1);
      },
    );

    test(
      'deleting the local export revokes the claim and the queued candidate',
      () async {
        const fileId = 4301;
        final pair = writeWavPair(_exports, fileId, frames: 2);
        final opusBytes = File(pair.opusPath).lengthSync();
        final c = _controller();
        await c.refreshLocalFiles();
        c
          ..seedOfflineDeleteClaimForTesting(
            fileId: fileId,
            opusPath: pair.opusPath,
            manifestBytes: opusBytes,
          )
          ..seedPendingDeviceDeleteForTesting(
            fileId: fileId,
            opusPath: pair.opusPath,
          );
        expect(c.offlineDeleteClaimCount, 1);
        expect(c.pendingDeviceDeleteCount, 1);

        final result = await c.deleteLocalExports([pair.wavPath]);

        expect(result.deleted, 1);
        expect(result.failed, isEmpty);
        expect(c.offlineDeleteClaimCount, 0);
        expect(c.pendingDeviceDeleteCount, 0);
        expect(c.pendingDeviceDeleteIds, isEmpty);
        expect(File(pair.wavPath).existsSync(), isFalse);
        expect(
          File(pair.opusPath).existsSync(),
          isFalse,
          reason: 'every local derivative of the id goes with the row',
        );
        expect(c.exportedPaths, isEmpty);
        expect(c.localPathsByFileId.containsKey(fileId), isFalse);
        // Revoking is fail-closed: the device copy is kept, and that decision
        // is recorded as a display-only snapshot.
        expect(
          c.deviceDeleteStatusForFileId(fileId),
          const DeviceDeleteStatus(
            stage: DeviceDeleteStage.kept,
            reason: DeviceDeleteReason.localIncomplete,
            localCopyConfirmed: false,
          ),
        );
        expect(_ble.deleteFrames, isEmpty);
        expect(
          _ble.writes,
          isEmpty,
          reason: 'a local delete must not write to the device',
        );
        // The queued intent is persisted away with the settings snapshot.
        expect(_savedSettings()['pendingDeviceDeletes'], isNull);
      },
    );

    test(
      'a later completion pass neither recreates files nor queues a delete',
      () async {
        const fileId = 4302;
        final pair = writeWavPair(_exports, fileId, frames: 2);
        final opusBytes = File(pair.opusPath).lengthSync();
        final c = _controller();
        await c.refreshLocalFiles();
        c
          ..seedOfflineDeleteClaimForTesting(
            fileId: fileId,
            opusPath: pair.opusPath,
            manifestBytes: opusBytes,
          )
          ..seedPendingDeviceDeleteForTesting(
            fileId: fileId,
            opusPath: pair.opusPath,
          );

        final result = await c.deleteLocalExports([pair.wavPath]);
        expect(result.deleted, 1);
        expect(c.offlineDeleteClaimCount, 0);
        expect(c.pendingDeviceDeleteCount, 0);

        // Emulate the next transfer pass: the device inventory still lists the
        // take and the completion signal names it. Without the revoked claim
        // that must be a no-op for both the filesystem and the delete queue.
        c
          ..files = [OfflineFileEntry(fileId: fileId, sizeBytes: 40)]
          ..autoDeleteDeviceRecordings = true;
        final writesBefore = _ble.writes.length;
        await c.completeOfflineDeleteClaimsForTesting({fileId});

        expect(c.offlineDeleteClaimCount, 0);
        expect(c.pendingDeviceDeleteCount, 0);
        expect(File(pair.wavPath).existsSync(), isFalse);
        expect(File(pair.opusPath).existsSync(), isFalse);
        expect(_ble.writes.length, writesBefore);
        expect(_ble.deleteFrames, isEmpty);
      },
    );

    test('a written delete refuses the whole local batch', () async {
      const fileId = 4401;
      final pair = writeWavPair(_exports, fileId, frames: 2);
      final c = _controller();
      await c.refreshLocalFiles();
      c.seedPendingDeviceDeleteForTesting(
        fileId: fileId,
        opusPath: pair.opusPath,
        deleteWritten: true,
      );

      final result = await c.deleteLocalExports([pair.wavPath]);

      expect(result.deleted, 0);
      expect(result.failed.single, contains('设备端删除确认中，请稍后重试'));
      expect(File(pair.wavPath).existsSync(), isTrue);
      expect(File(pair.opusPath).existsSync(), isTrue);
      expect(
        c.pendingDeviceDeleteCount,
        1,
        reason: 'a refused batch must not drop the queued intent',
      );
      expect(c.exportedPaths, contains(pair.wavPath));
    });
  });

  // ── C10: the final claim gate and the unlink share the device-delete lock ──
  group('C10 final claim gate under the device-delete lock', () {
    // `_offlineDeleteClaims` is only written under `_withDeviceDeleteLock`,
    // so a claim created between the cleanup's outside verifies and its unlink
    // can only interleave while the cleanup is *queued behind* the lock. A
    // manual delete of an unrelated row parks inside exactly that lock with
    // its `1A/10` write held open, which makes the injection ordering
    // deterministic — no sleeps are involved anywhere.
    RecorderController lockedController(_HangingDeleteBle ble) {
      final controller = RecorderController(
        loadPersistedState: false,
        ble: ble,
        opusSampleProbe: (_) async => OpusSampleVerdict.ok,
        deviceDeleteFlushDelay: const Duration(seconds: 30),
        deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
        fileListQuietWindow: const Duration(milliseconds: 20),
        fileListPageTimeout: const Duration(milliseconds: 200),
        fileListRunTimeout: const Duration(milliseconds: 400),
      );
      controller.connected = true;
      addTearDown(controller.dispose);
      return controller;
    }

    test(
      'a claim injected after the final outside check keeps the WAV',
      () async {
        const fileId = 4601;
        const lockId = 4699; // an unrelated row whose manual delete holds the lock
        final pair = writeWavPair(_exports, fileId, frames: 2);
        writeWavPair(_exports, lockId, frames: 2);
        final ble = _HangingDeleteBle();
        final c = lockedController(ble);
        await c.refreshLocalFiles();

        final plan = await _planFor(fileId, pair.wavPath);
        expect(plan.candidates, hasLength(1));

        // The manual delete parks inside the device-delete lock.
        final deletion = c.deleteDeviceFileConfirmed(lockId);
        await _deleteWriteSeen(ble);

        // The cleanup passes both outside verifies and writes its marker, then
        // queues behind the lock: its critical section cannot start yet.
        var finished = false;
        final cleanup = c
            .executeWavCleanup(plan)
            .whenComplete(() => finished = true);
        // Reaching the marker write is real async file I/O (verify reads,
        // strict transcript persist, tmp-write + rename). Under a fully
        // parallel `flutter test` run a fixed number of zero-delay pumps is not
        // guaranteed to be enough wall-clock time, so wait for the marker with
        // a bounded deadline — the lock is still held, so the cleanup cannot
        // run its critical section and `finished` cannot flip while we wait.
        final markerDeadline = DateTime.now().add(const Duration(seconds: 3));
        while (!_markerFile(fileId).existsSync()) {
          if (finished) {
            fail('the cleanup finished while the device-delete lock was held');
          }
          if (DateTime.now().isAfter(markerDeadline)) {
            fail('the cleanup never wrote its marker before the lock was taken');
          }
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(
          finished,
          isFalse,
          reason: 'the cleanup must wait for the device-delete lock',
        );
        expect(File(pair.wavPath).existsSync(), isTrue);
        expect(
          _markerFile(fileId).existsSync(),
          isTrue,
          reason: 'the marker was written before the lock was taken',
        );

        // The finalize-tail claim lands here — after the final outside claim
        // check, before the in-lock gate. Production writers reach the same
        // interleaving because they hold the same lock.
        c.seedOfflineDeleteClaimForTesting(
          fileId: fileId,
          opusPath: pair.opusPath,
          manifestBytes: File(pair.opusPath).lengthSync(),
        );

        ble.deleteGate.complete();
        final outcome = await cleanup.timeout(
          const Duration(seconds: 5),
          onTimeout: () => throw TimeoutException('cleanup deadlocked'),
        );
        final deleteOutcome = await deletion.timeout(
          const Duration(seconds: 5),
          onTimeout: () => throw TimeoutException('manual delete deadlocked'),
        );

        expect(deleteOutcome.deleted, isTrue, reason: 'the delete finished');
        expect(outcome.deleted, 0);
        expect(outcome.failed.single, contains('设备端删除待确认，暂不清理'));
        expect(
          File(pair.wavPath).existsSync(),
          isTrue,
          reason: 'the claimed WAV must survive the cleanup',
        );
        expect(File(pair.opusPath).existsSync(), isTrue);
        expect(
          _markerFile(fileId).existsSync(),
          isFalse,
          reason: 'the rolled-back cleanup leaves no marker',
        );
        expect(c.offlineDeleteClaimCount, 1);
        expect(finished, isTrue);
        expect(ble.deleteFrames, hasLength(1), reason: 'only the manual 1A/10');
      },
    );

    test(
      'with no claim the queued cleanup still deletes once the lock frees',
      () async {
        const fileId = 4602;
        const lockId = 4698;
        final pair = writeWavPair(_exports, fileId, frames: 2);
        writeWavPair(_exports, lockId, frames: 2);
        final ble = _HangingDeleteBle();
        final c = lockedController(ble);
        await c.refreshLocalFiles();

        final plan = await _planFor(fileId, pair.wavPath);
        final deletion = c.deleteDeviceFileConfirmed(lockId);
        await _deleteWriteSeen(ble);

        var finished = false;
        final cleanup = c
            .executeWavCleanup(plan)
            .whenComplete(() => finished = true);
        await pumpEventQueue(times: 100);
        expect(finished, isFalse, reason: 'queued behind the lock, not blocked');

        ble.deleteGate.complete();
        final outcome = await cleanup.timeout(
          const Duration(seconds: 5),
          onTimeout: () => throw TimeoutException('cleanup deadlocked'),
        );
        final deleteOutcome = await deletion.timeout(
          const Duration(seconds: 5),
          onTimeout: () => throw TimeoutException('manual delete deadlocked'),
        );

        expect(deleteOutcome.deleted, isTrue);
        expect(outcome.deleted, 1);
        expect(outcome.failed, isEmpty);
        expect(File(pair.wavPath).existsSync(), isFalse);
        expect(File(pair.opusPath).existsSync(), isTrue);
        expect(
          _markerFile(fileId).existsSync(),
          isTrue,
          reason: 'a completed cleanup keeps its marker',
        );
        expect(c.offlineDeleteClaimCount, 0);
        expect(finished, isTrue);
      },
    );
  });
}

/// Records every write; there is no link, so nothing answers.
class _RecordingBle extends BleService {
  final List<List<int>> writes = <List<int>>[];

  @override
  Stream<DecodedPacket> get packets => const Stream.empty();

  @override
  Stream<bool> get connectionState => const Stream.empty();

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => false;

  @override
  Future<void> writeCommand(List<int> frame) async {
    writes.add(List<int>.from(frame));
  }

  List<List<int>> get deleteFrames =>
      writes.where((frame) => _isDelete(frame)).toList();

  static bool _isDelete(List<int> frame) =>
      frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x10;
}

/// Holds one `1A/10` delete write open so a manual `deleteDeviceFileConfirmed`
/// parks inside `_withDeviceDeleteLock`; releasing [deleteGate] lets the write
/// finish, the fake answers the ACK and a confirmation list page that omits
/// every id used by these tests (the unrelated `{1: 20}` entry).
class _HangingDeleteBle extends FakeBleServiceBase {
  final Completer<void> deleteGate = Completer<void>();
  int deleteWrites = 0;
  final List<List<int>> writes = [];

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnecting => false;

  @override
  int get adsSeen => 0;

  @override
  Future<bool> isD3200ConnectedToSystem(String remoteId) async => false;

  @override
  Future<void> startScan({Duration timeout = const Duration(seconds: 30)}) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {}

  @override
  Future<void> writeCommand(List<int> frame) async {
    writes.add(List<int>.from(frame));
    if (frame.length >= 13 && frame[5] == 0x1A && frame[6] == 0x10) {
      deleteWrites++;
      await deleteGate.future;
      Timer.run(emitDeleteAck);
      return;
    }
    // One complete 1B/0E inventory page naming an unrelated file, so a delete
    // confirmation sees a non-empty list that omits the deleted id.
    if (frame.length >= 7 && frame[5] == 0x1B && frame[6] == 0x0E) {
      Timer.run(() => emitListPage(const {1: 20}));
    }
  }

  List<List<int>> get deleteFrames => writes
      .where(
        (frame) => frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x10,
      )
      .toList();

  void emitDeleteAck() {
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

  void emitListPage(Map<int, int> entries) {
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

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}
