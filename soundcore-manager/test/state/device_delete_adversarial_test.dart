// Independent adversarial review of the device-recording auto-delete.
//
// Written from the frozen auto-delete invariants, not from the implementer's
// tests. The real RecorderController, RealtimeBleStream and DeviceDeletePolicy
// run here; only BleService, the local clock-independent file ids and the
// export directory are faked.
//
// Safety: no BLE adapter, no device, no port 17890. `flutter test` sets
// FLUTTER_TEST, which makes PcmTap.start() skip the production port
// (lib/audio/pcm_tap.dart:28-31); the suite asserts that precondition first so
// a misconfigured run fails loudly instead of competing with the running App.
//
// Every "no delete" assertion observes the fake BLE write log after a quiet
// window that covers the whole injected retry ladder, so a late delete cannot
// slip past the check.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_policy.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/notification_isolation.dart';

/// Explicit per-file root for exports and settings fallbacks.
late AppTestRoot _testRoot;

/// One decrypted Opus frame is 160 B; the device manifest reports 20 units
/// (ms) per frame, so `sizeBytes: frames * 20` means `frames * 160` payload
/// bytes.
const int _frameBytes = 160;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installNotificationIsolation();
  });
  tearDown(clearNotificationIsolation);

  late Directory settingsDir;
  late File settingsFilePath;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_auto_delete_adv_');
    // Guard the guard: PcmTap only skips 17890 when this is set.
    expect(
      Platform.environment['FLUTTER_TEST'],
      'true',
      reason: 'refusing to run the delete suite without the 17890 bind guard',
    );
    // Isolate the persisted settings file from the developer's real one and
    // from the other suite files flutter test may run in parallel.
    settingsDir = await Directory.systemTemp.createTemp(
      'anker_auto_delete_adv_settings_',
    );
    settingsFilePath = File(p.join(settingsDir.path, 'app_settings.json'));
    AppSettingsStore.debugFileOverride = settingsFilePath;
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
      for (final suffix in const ['.opus', '.wav', '.wav.part']) {
        final file = File(p.join(dir.path, '$id$suffix'));
        try {
          if (file.existsSync()) file.deleteSync();
        } catch (_) {}
      }
    }
    _usedFileIds.clear();
  });

  // ── The one deletable take ─────────────────────────────────────────────

  test('App start → App stop → done with byte-exact manifest deletes once', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final id = _freshFileId();

    await _beginAppTake(c, ble, id, sequences: const [0, 1, 2]);
    c.files = [_manifest(id, frames: 3)];
    await _appStopAndDone(c, ble);

    await _until(
      () => ble.deletesFor(id) == 1 && c.pendingDeviceDeleteCount == 0,
      reason: 'exactly one delete command and an emptied candidate map',
    );
    expect(ble.startCommands, 1);
    expect(ble.pauseCommands, 0);
    expect(ble.deleteTargets, [
      id,
    ], reason: 'the delete must target this file and nothing else');

    await _quiet(500);
    expect(
      ble.deletesFor(id),
      1,
      reason: 'no flush/retry may ever send a second delete',
    );
    expect(
      File(await _exportPath(id)).existsSync(),
      isTrue,
      reason: 'the Mac-local copy is intentionally kept',
    );
  });

  // ── Ownership gates ────────────────────────────────────────────────────

  test('a device-key stop (no App stopRecord) never deletes', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final id = _freshFileId();

    await _beginAppTake(c, ble, id);
    c.files = [_manifest(id, frames: 3)];
    // The local copy and manifest are perfect; only the App stop is missing.
    await _appStopAndDone(c, ble, appStop: false);
    await _expectProvableCopy(c, id, frames: 3);

    await _quiet(600);
    expect(
      ble.deletesFor(id),
      0,
      reason: 'the device ended this take, not the App',
    );
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test('App start while the device is already recording is refused; that take never deletes', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final id = _freshFileId();

    // Device-key take: the App is not involved at all.
    ble.emitRecordFile(id);
    await _until(
      () =>
          c.recording && c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'device-triggered realtime stream',
    );

    await c.startRecord();
    expect(
      ble.startCommands,
      0,
      reason: 'a second take must not be started over a running one',
    );
    expect(c.pendingDeviceDeleteCount, 0);

    await _feed(c, ble, const [0, 1, 2]);
    await _until(
      () => c.realtimeState.bytesReceived == 3 * _frameBytes,
      reason: 'complete local copy of the device take',
    );
    c.files = [_manifest(id, frames: 3)];
    await _appStopAndDone(c, ble, appStop: false);
    await _expectProvableCopy(c, id, frames: 3);

    await _quiet(600);
    expect(
      ble.deletesFor(id),
      0,
      reason: 'no App take token means the file is never ours to delete',
    );
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test('a probe that reports "recording" refuses start (zero candidates, zero deletes)', () async {
    final ble = _FakeBle()..deviceInfoRecording = true;
    final c = _controller(ble);

    await c.startRecord();

    expect(
      ble.startCommands,
      0,
      reason: 'start must not be sent when the probe says the device is busy',
    );
    expect(c.pendingDeviceDeleteCount, 0);
    await _quiet(400);
    expect(ble.deleteTargets, isEmpty);
  });

  test('a paused take is finalized but never deleted', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final id = _freshFileId();

    await _beginAppTake(c, ble, id);
    await c.pauseRecord();
    ble.emitAudioStatus(2);
    await _until(() => c.recordingPaused, reason: 'device confirmed pause');
    c.files = [_manifest(id, frames: 3)];
    await _appStopAndDone(c, ble);
    await _expectProvableCopy(c, id, frames: 3);

    await _quiet(600);
    expect(ble.deletesFor(id), 0, reason: 'a paused take is not one take');
    expect(c.pendingDeviceDeleteCount, 0);
  });

  // ── Local completeness gates ───────────────────────────────────────────

  test('a 0-byte local copy can never be deleted', () async {
    final ble = _FakeBle();
    final c = _controller(ble, flush: const Duration(milliseconds: 200));
    final id = _freshFileId();

    await _beginAppTake(c, ble, id);
    c.files = const []; // hold: the manifest has not arrived yet
    await _appStopAndDone(c, ble);
    await _until(
      () => c.pendingDeviceDeleteCount == 1,
      reason: 'candidate held while the local copy was complete',
    );

    final opus = File(await _exportPath(id));
    expect(opus.existsSync(), isTrue);
    opus.writeAsBytesSync(const []); // the copy becomes unprovable
    expect(opus.lengthSync(), 0);

    await _until(
      () => c.pendingDeviceDeleteCount == 0,
      reason: 'the pre-delete re-check drops a 0-byte copy',
    );
    c.files = [_manifest(id, frames: 3)]; // a matching manifest changes nothing
    await _quiet(500);
    expect(ble.deletesFor(id), 0);
  });

  test('local length ≠ bytesReceived blocks deletion', () async {
    final ble = _FakeBle();
    final c = _controller(ble, flush: const Duration(milliseconds: 200));
    final id = _freshFileId();

    await _beginAppTake(c, ble, id);
    c.files = const [];
    await _appStopAndDone(c, ble);
    await _until(
      () => c.pendingDeviceDeleteCount == 1,
      reason: 'candidate held before tampering',
    );

    File(await _exportPath(id))
        .writeAsBytesSync(Uint8List(3 * _frameBytes + 1));

    await _until(
      () => c.pendingDeviceDeleteCount == 0,
      reason: 'a length mismatch drops the candidate',
    );
    await _quiet(500);
    expect(ble.deletesFor(id), 0);
  });

  test('sequenceGaps > 0 blocks deletion', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final id = _freshFileId();

    await _beginAppTake(c, ble, id, sequences: const [0, 2]);
    expect(c.realtimeState.sequenceGaps, 1, reason: 'one missing slice');
    c.files = [_manifest(id, frames: 2)];
    await _appStopAndDone(c, ble);
    await _expectProvableCopy(c, id, frames: 2, gaps: 1);

    await _quiet(600);
    expect(ble.deletesFor(id), 0);
    expect(c.pendingDeviceDeleteCount, 0);

    // A gap means the local copy is not provably complete, so the detail
    // page must read “本地副本未确认 · 设备录音已保留”.
    final status = c.deviceDeleteStatusForFileId(id);
    expect(status, isNotNull);
    expect(status!.stage, DeviceDeleteStage.kept);
    expect(status.reason, DeviceDeleteReason.localIncomplete);
    expect(status.localCopyConfirmed, isFalse);
  });

  test('a reused file id starts a fresh export and preserves the old take',
      () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final id = _freshFileId();

    // A previous take left a complete-looking export under the same device
    // file id. A new App take must never append to it: the old bytes move
    // to quarantine and the new take starts at offset 0.
    final path = await _exportPath(id);
    Directory(p.dirname(path)).createSync(recursive: true);
    File(path).writeAsBytesSync(Uint8List(_frameBytes));

    await _beginAppTake(c, ble, id, sequences: const [0, 1]);
    expect(
      c.realtimeState.resumedSession,
      isFalse,
      reason: 'a new take never continues the previous take',
    );
    expect(c.realtimeState.bytesReceived, 2 * _frameBytes);
    await _until(
      () => File(path).lengthSync() == 2 * _frameBytes,
      reason: 'the new take writes its own two frames',
    );

    final quarantined = _quarantinedFiles(id);
    expect(quarantined, hasLength(1));
    expect(quarantined.single.lengthSync(), _frameBytes);

    // The manifest describes the new take only, so this take's copy is
    // provably complete and the device file may be deleted.
    c.files = [_manifest(id, frames: 2)];
    await _appStopAndDone(c, ble);
    expect(c.realtimeState.sequenceGaps, 0);
    expect(c.realtimeState.resumedSession, isFalse);

    await _until(
      () => ble.deletesFor(id) == 1,
      reason: 'the new take deletes its own complete device file',
    );
    await _quiet(400);
    expect(ble.deletesFor(id), 1);
    expect(c.pendingDeviceDeleteCount, 0);
    expect(
      quarantined.single.lengthSync(),
      _frameBytes,
      reason: 'the previous take is never deleted or overwritten',
    );
  });

  // ── File id binding ────────────────────────────────────────────────────

  test(
    'a final fileId that is not the bound take fileId is never deletable',
    () {
      // The controller cannot construct this state (it assigns
      // `take.fileId = id` in the same callback that queues the candidate), so
      // the contract is verified on the pure policy.
      const policy = DeviceDeletePolicy();
      expect(
        policy.decide(_facts()),
        DeleteDecision.delete,
        reason: 'control: the base facts really are deletable',
      );
      expect(
        policy.decide(_facts(finalFileId: 2000)),
        DeleteDecision.drop,
        reason: 'a final for another file must not delete the bound take',
      );
      expect(policy.decide(_facts(takeFileId: null)), DeleteDecision.drop);
      expect(
        policy.decide(_facts(takeFileId: 0, finalFileId: 0)),
        DeleteDecision.drop,
        reason: 'non-positive ids are rejected as well',
      );
      expect(
        policy.decide(_facts(recordingNow: true)),
        DeleteDecision.hold,
        reason: 'a busy device holds, it never deletes',
      );
    },
  );

  test('a fileId that existed before App start is not ours', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final id = _freshFileId();

    // The pre-start snapshot is taken from `files` inside startRecord.
    c.files = [_manifest(id, frames: 3)];
    await _beginAppTake(c, ble, id);
    await _appStopAndDone(c, ble);
    await _expectProvableCopy(c, id, frames: 3);

    await _quiet(600);
    expect(ble.deletesFor(id), 0);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test('a fileId dated before App start is not ours', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final id =
        DateTime.now()
            .subtract(const Duration(minutes: 10))
            .millisecondsSinceEpoch ~/
        1000;
    _usedFileIds.add(id);

    await _beginAppTake(c, ble, id);
    c.files = [_manifest(id, frames: 3)];
    await _appStopAndDone(c, ble);
    await _expectProvableCopy(c, id, frames: 3);

    await _quiet(600);
    expect(ble.deletesFor(id), 0);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  // ── Device manifest gates ──────────────────────────────────────────────

  test('a missing manifest holds (never deletes), a later byte-exact entry deletes once', () async {
    final ble = _FakeBle();
    final c = _controller(
      ble,
      flush: const Duration(milliseconds: 40),
      retries: const [
        Duration(milliseconds: 200),
        Duration(milliseconds: 200),
        Duration(milliseconds: 200),
        Duration(milliseconds: 200),
      ],
    );
    final id = _freshFileId();

    await _beginAppTake(c, ble, id);
    c.files = const []; // the device list has not reported the entry
    await _appStopAndDone(c, ble);
    await _until(
      () => c.pendingDeviceDeleteCount == 1,
      reason: 'missing manifest is a hold, not a drop',
    );

    await _quiet(250);
    expect(
      ble.deletesFor(id),
      0,
      reason: 'never delete without a manifest byte proof',
    );
    expect(c.pendingDeviceDeleteCount, 1);

    c.files = [_manifest(id, frames: 3)];
    await _until(
      () => ble.deletesFor(id) == 1 && c.pendingDeviceDeleteCount == 0,
      reason: 'the next retry deletes exactly once',
    );
    await _quiet(500);
    expect(ble.deletesFor(id), 1);
  });

  test(
    'a manifest byte mismatch drops the candidate and is never retried',
    () async {
      final ble = _FakeBle();
      final c = _controller(
        ble,
        flush: const Duration(milliseconds: 40),
        retries: const [
          Duration(milliseconds: 200),
          Duration(milliseconds: 200),
          Duration(milliseconds: 200),
          Duration(milliseconds: 200),
        ],
      );
      final id = _freshFileId();

      await _beginAppTake(c, ble, id);
      c.files = const []; // hold first, so the mismatch is judged on a retry
      await _appStopAndDone(c, ble);
      await _until(
        () => c.pendingDeviceDeleteCount == 1,
        reason: 'candidate held on the missing manifest',
      );

      c.files = [_manifest(id, frames: 4)]; // 640 B vs 480 B local
      await _until(
        () => c.pendingDeviceDeleteCount == 0,
        reason: 'a byte mismatch drops the candidate',
      );

      // Even if the device list later claims the exact local size, a dropped
      // candidate must never come back.
      c.files = [_manifest(id, frames: 3)];
      await _quiet(700);
      expect(ble.deletesFor(id), 0);
      expect(c.pendingDeviceDeleteCount, 0);
    },
  );

  test('a smaller device manifest records kept/manifestMismatch', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final id = _freshFileId();

    await _beginAppTake(c, ble, id); // 480 B local, 3 contiguous frames
    c.files = const [];
    await _appStopAndDone(c, ble);
    await _until(
      () => c.pendingDeviceDeleteCount == 1,
      reason: 'candidate held on the missing manifest',
    );

    // 320 B is smaller than the 480 B local copy, so this is a real
    // mismatch — not the finalize-tail case that gets a pull claim.
    c.files = [_manifest(id, frames: 2)];
    await _until(
      () => c.pendingDeviceDeleteCount == 0,
      reason: 'a smaller manifest drops the candidate',
    );

    // The local copy is complete; only the device bytes differ. The
    // detail line must say “本地副本已确认 · 设备文件与本地不一致，已保留”,
    // never “本地副本未确认”.
    final status = c.deviceDeleteStatusForFileId(id);
    expect(status, isNotNull);
    expect(status!.stage, DeviceDeleteStage.kept);
    expect(status.reason, DeviceDeleteReason.manifestMismatch);
    expect(status.localCopyConfirmed, isTrue);
    expect(ble.deletesFor(id), 0);
  });

  // ── Setting changes ────────────────────────────────────────────────────

  test('turning auto-delete off after the candidate was queued prevents the delete', () async {
    final ble = _FakeBle();
    final c = _controller(ble, flush: const Duration(milliseconds: 250));
    final id = _freshFileId();

    await _beginAppTake(c, ble, id);
    c.files = const []; // hold so the candidate is still queued
    await _appStopAndDone(c, ble);
    await _until(
      () => c.pendingDeviceDeleteCount == 1,
      reason: 'candidate queued',
    );

    c.setAutoDeleteDeviceRecordings(false);
    expect(
      c.pendingDeviceDeleteCount,
      0,
      reason: 'opting out clears queued deletions immediately',
    );

    c.files = [_manifest(id, frames: 3)];
    await _quiet(700);
    expect(ble.deletesFor(id), 0);

    // Re-enabling must not resurrect the old intent.
    c.setAutoDeleteDeviceRecordings(true);
    await _quiet(400);
    expect(ble.deletesFor(id), 0);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test(
    'ids persisted by a previous process never become runtime candidates',
    () async {
      final settings = await _settingsFile();
      final backup = settings.existsSync() ? settings.readAsBytesSync() : null;
      addTearDown(() async {
        try {
          if (backup != null) {
            settings.writeAsBytesSync(backup);
          } else if (settings.existsSync()) {
            settings.deleteSync();
          }
        } catch (_) {}
      });

      // Awaiting save() also drains every save queued earlier by this suite.
      await AppSettingsStore.save(
        const AppSettings(pendingDeviceDeletes: [1700000001, 1700000002]),
      );
      final seeded = await AppSettingsStore.load();
      expect(seeded.pendingDeviceDeletes, [1700000001, 1700000002]);

      final ble = _FakeBle();
      final c = RecorderController(
        loadPersistedState: true,
        opusSampleProbe: (_) async => OpusSampleVerdict.ok,
        ble: ble,
        deviceStartProbeTimeout: const Duration(milliseconds: 30),
        deviceDeleteFlushDelay: const Duration(milliseconds: 30),
        deviceDeleteRetryDelays: const [Duration(milliseconds: 60)],
        audioProfileSink: (_) async {},
      );
      addTearDown(c.dispose);

      await _untilAsync(
        () async =>
            (await AppSettingsStore.load()).pendingDeviceDeletes.isEmpty,
        reason: 'the legacy list is written back empty',
      );
      expect(c.pendingDeviceDeleteCount, 0);
      await _quiet(400);
      expect(ble.deleteTargets, isEmpty);
    },
  );

  test(
    'a disconnect before the App stop prevents any later delete',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final id = _freshFileId();

      // Open the App take but receive no audio before the link drops, so the
      // post-reconnect export is a fresh (non-resumed) file. The only guard
      // left between a perfect copy and a delete is `interrupted`.
      await _beginAppTake(c, ble, id, sequences: const []);
      expect(c.realtimeState.bytesReceived, 0);

      ble.emitConnection(false);
      await _until(() => !c.connected, reason: 'disconnected');
      await _until(
        () => !c.realtimeState.active,
        reason: 'the realtime stream stopped on disconnect',
      );

      ble.emitConnection(true);
      await _until(() => c.connected, reason: 'reconnected');
      // A real reconnect re-runs the ECDH handshake; this fake has no device to
      // answer it, and the live start is deliberately fail-closed without a
      // file key (ciphertext slices must never be decoded as Opus). Restore the
      // harness precondition set by `_controller` so the take can stream again.
      c.encryptReady = true;

      // The device resumes the same take: complete copy + exact manifest.
      ble.emitRecordFile(id);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == id,
        reason: 'realtime resumed for $id',
      );
      await _feed(c, ble, const [0, 1, 2]);
      c.files = [_manifest(id, frames: 3)];
      await _appStopAndDone(c, ble);
      await _expectProvableCopy(c, id, frames: 3);

      await _quiet(600);
      expect(
        ble.deletesFor(id),
        0,
        reason: 'the take boundary is unknown after a disconnect',
      );
      expect(c.pendingDeviceDeleteCount, 0);
    },
  );

  test(
    'a stale App token cannot claim a later device-key take',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final appId = _freshFileId();

      await _beginAppTake(c, ble, appId);
      c.files = [_manifest(appId, frames: 3)];
      await c.stopRecord();
      ble.emitAudioStatus(0);
      await _until(() => !c.recording, reason: 'App take stopped');

      // No 1A0A for the App file: the device starts a new key-owned take and
      // the realtime stream finalizes the old one with `reason=switch`.
      final deviceId = _freshFileId();
      ble.emitRecordFile(deviceId);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == deviceId,
        reason: 'switch to the device-key take',
      );
      await _feed(c, ble, const [0, 1, 2]);
      c.files = [_manifest(deviceId, frames: 3)];
      await _appStopAndDone(c, ble, appStop: false);
      await _expectProvableCopy(c, deviceId, frames: 3);

      await _quiet(600);
      expect(
        ble.deletesFor(deviceId),
        0,
        reason: 'a device-key take must never inherit the old App stop',
      );
      expect(c.pendingDeviceDeleteCount, 0);
    },
  );

  // ── Ordering / replay attacks on the single-enqueue path ───────────────

  test(
    'a replayed 1A0A after a successful delete does not delete twice',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final id = _freshFileId();

      await _beginAppTake(c, ble, id);
      c.files = [_manifest(id, frames: 3)];
      await _appStopAndDone(c, ble);
      await _until(() => ble.deletesFor(id) == 1, reason: 'first delete');

      ble.emitFileDone();
      await _quiet(500);
      expect(ble.deletesFor(id), 1);
      expect(c.pendingDeviceDeleteCount, 0);
    },
  );

  test(
    'a failed stop write does not turn the take into an App-owned stop',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final id = _freshFileId();

      await _beginAppTake(c, ble, id);
      c.files = [_manifest(id, frames: 3)];

      ble.failFrame = DeviceCommands.stopRecord();
      await c.stopRecord();
      ble.failFrame = null;
      expect(
        ble.stopCommands,
        0,
        reason: 'the stop command never reached the device',
      );

      ble.emitAudioStatus(0);
      await _until(() => !c.recording, reason: 'device stopped the take');
      ble.emitFileDone();
      await _until(
        () =>
            !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
        reason: 'realtime done final',
      );

      await _quiet(600);
      expect(ble.deletesFor(id), 0);
      expect(c.pendingDeviceDeleteCount, 0);
    },
  );

  test('a done arriving before status 0 is held, then deleted once the device is idle', () async {
    final ble = _FakeBle();
    final c = _controller(ble, flush: const Duration(milliseconds: 60));
    final id = _freshFileId();

    await _beginAppTake(c, ble, id);
    c.files = [_manifest(id, frames: 3)];
    await c.stopRecord();
    // The file-done notification can overtake the stop status frame.
    ble.emitFileDone();
    await _until(
      () => !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
      reason: 'realtime done final',
    );
    await _until(
      () => c.pendingDeviceDeleteCount == 1,
      reason: 'the candidate is held while the take still looks active',
    );
    expect(
      ble.deletesFor(id),
      0,
      reason: 'a delete must never be sent while the device may still record',
    );

    ble.emitAudioStatus(0);
    await _until(() => !c.recording, reason: 'device reported idle');
    await _until(
      () => ble.deletesFor(id) == 1,
      reason: 'the retry deletes once the take is idle',
    );
    await _quiet(400);
    expect(ble.deletesFor(id), 1);
  });
}

// ── fixtures ─────────────────────────────────────────────────────────────

final List<int> _usedFileIds = <int>[];
int _fileIdSeq = 0;

/// A fileId safely after `DateTime.now()` so the §2.3 device-clock gate passes.
int _freshFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 2)).millisecondsSinceEpoch ~/
      1000;
  final id = seconds + 1000 + _fileIdSeq++;
  _usedFileIds.add(id);
  return id;
}

OfflineFileEntry _manifest(int fileId, {required int frames}) =>
    OfflineFileEntry(
      fileId: fileId,
      sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
    );

RecorderController _controller(
  _FakeBle ble, {
  Duration flush = const Duration(milliseconds: 40),
  List<Duration> retries = const [
    Duration(milliseconds: 80),
    Duration(milliseconds: 80),
    Duration(milliseconds: 80),
    Duration(milliseconds: 80),
  ],
}) {
  final controller = RecorderController(
    loadPersistedState: false,
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    ble: ble,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: flush,
    deviceDeleteRetryDelays: retries,
    // The two-phase delete asks for a 1A/10 ACK and a fresh 1B/0E listing.
    // Keep those waits short so each guard under test fails fast.
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    // Unanswered autoRealtime runs must not hold the confirmation list forever.
    fileListRunTimeout: const Duration(milliseconds: 100),
  );
  // No ECDH handshake happens without a device; the guard code under test does
  // not depend on encryption.
  controller.encryptReady = true;
  controller.connected = true;
  // Keep the backlog auto-transfer out of the way: it is unrelated to the
  // delete guard and would otherwise start BLE pulls the fake never answers.
  controller.autoRealtime = false;
  addTearDown(controller.dispose);
  return controller;
}

/// App start with an idle probe, then a 1A06 stream for [fileId] and slices.
Future<void> _beginAppTake(
  RecorderController c,
  _FakeBle ble,
  int fileId, {
  List<int> sequences = const [0, 1, 2],
  int? expectedBytes,
}) async {
  ble.deviceInfoRecording = false;
  await c.startRecord();
  expect(
    ble.startCommands,
    1,
    reason: 'the App start must reach the device after an idle probe',
  );
  ble.emitRecordFile(fileId);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    reason: 'realtime stream for $fileId',
  );
  await _feed(c, ble, sequences);
  // A resumed export starts from the pre-existing offset, so callers that
  // pre-seed bytes must pass the total.
  final total = expectedBytes ?? sequences.length * _frameBytes;
  await _until(
    () => c.realtimeState.bytesReceived == total,
    reason: 'bytesReceived == $total',
  );
}

Future<void> _feed(
  RecorderController c,
  _FakeBle ble,
  List<int> sequences,
) async {
  for (final seq in sequences) {
    ble.emitSlice(seq);
    await Future<void>.delayed(Duration.zero);
  }
}

/// Optional App stop, then status 0 and the 1A0A `done` final.
Future<void> _appStopAndDone(
  RecorderController c,
  _FakeBle ble, {
  bool appStop = true,
}) async {
  if (appStop) {
    await c.stopRecord();
    expect(ble.stopCommands, 1, reason: 'the App stop must reach the device');
  }
  ble.emitAudioStatus(0);
  await _until(() => !c.recording, reason: 'device confirmed stop');
  ble.emitFileDone();
  await _until(
    () => !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
    reason: 'realtime done final',
  );
}

/// Asserts the export is a complete, contiguous, non-resumed copy of [frames]
/// Opus frames. Negative tests call this so their zero-delete result cannot be
/// explained by a broken local copy or manifest: the only remaining blocker is
/// the guard under test.
Future<void> _expectProvableCopy(
  RecorderController c,
  int fileId, {
  required int frames,
  int gaps = 0,
}) async {
  expect(c.realtimeState.bytesReceived, frames * _frameBytes);
  expect(c.realtimeState.sequenceGaps, gaps);
  expect(c.realtimeState.resumedSession, isFalse);
  final file = File(await _exportPath(fileId));
  expect(file.existsSync(), isTrue);
  expect(file.lengthSync(), frames * _frameBytes);
}

Future<Directory> _exportsDir() async => _testRoot.exportsDir;

Future<String> _exportPath(int fileId) async => _testRoot.exportPath(fileId);

/// Files a fresh take moved out of the canonical export path for [fileId].
///
/// Key sidecars (`<name>.key.json`) are support metadata, not preserved audio.
List<File> _quarantinedFiles(int fileId) {
  final dir = Directory(p.join(_testRoot.exportsDir.path, '.quarantine'));
  if (!dir.existsSync()) return const [];
  return dir.listSync().whereType<File>().where((file) {
    final name = p.basename(file.path);
    return name.startsWith('$fileId.quarantined-') &&
        !name.endsWith('.key.json');
  }).toList();
}

Future<File> _settingsFile() async {
  final override = AppSettingsStore.debugFileOverride;
  if (override != null) return override;
  return _testRoot.settingsFile;
}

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

Future<void> _untilAsync(
  Future<bool> Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!await predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// A quiet window long enough for the whole injected retry ladder to run.
Future<void> _quiet(int milliseconds) =>
    Future<void>.delayed(Duration(milliseconds: milliseconds));

bool _sameFrame(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Base policy facts where every guard passes; individual tests break one.
DeviceDeleteFacts _facts({
  int? takeFileId = 1000,
  int? finalFileId = 1000,
  bool recordingNow = false,
  bool integritySuspect = false,
}) => DeviceDeleteFacts(
  autoDeleteEnabled: true,
  hasAppTake: true,
  appStopRequested: true,
  takePaused: false,
  takeInterrupted: false,
  takeFileId: takeFileId,
  finalFileId: finalFileId,
  bytesReceived: 3 * _frameBytes,
  sequenceGaps: 0,
  resumedSession: false,
  integritySuspect: integritySuspect,
  opusExists: true,
  opusLength: 3 * _frameBytes,
  devicePayloadBytes: 3 * _frameBytes,
  currentlyRecording: recordingNow,
  realtimeActive: false,
);

/// Minimal BleService stand-in: records every write and injects packets.
class _FakeBle extends BleService {
  final StreamController<DecodedPacket> _packets =
      StreamController<DecodedPacket>.broadcast();
  final StreamController<bool> _connections =
      StreamController<bool>.broadcast();

  final List<List<int>> writes = <List<int>>[];

  bool connectedFlag = true;

  /// `null` = never answer the start probe (simulated timeout).
  bool? deviceInfoRecording = false;

  /// Writing this exact frame throws, simulating a failed BLE write.
  List<int>? failFrame;

  /// Once a 1A/10 delete has been seen, answer the confirmation 1B/0E listing
  /// with whatever is left in the fake device inventory (`const {1: 20}`).
  bool _deleteSeen = false;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<bool> get connectionState => _connections.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => connectedFlag;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    final failing = failFrame;
    if (failing != null && _sameFrame(frame, failing)) {
      throw StateError('模拟写入失败');
    }
    writes.add(List<int>.from(frame));
    if (_sameFrame(frame, DeviceCommands.getDeviceInfo())) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        scheduleMicrotask(() => emitDeviceInfo(recording));
      }
      return;
    }
    if (frame.length >= 7 && frame[5] == RxCmd.transportType) {
      if (frame[6] == RxCmd.deleteId) {
        _deleteSeen = true;
        scheduleMicrotask(emitDeleteAck);
      }
      return;
    }
    final isList =
        frame.length >= 7 &&
        (frame[5] == RxCmd.transportType ||
            frame[5] == RxCmd.transportTypeAlt) &&
        frame[6] == RxCmd.fileListId;
    if (isList && _deleteSeen) {
      // The post-delete confirmation list: the deleted id is gone, a spare
      // entry keeps the page non-empty so one generation confirms it.
      scheduleMicrotask(() => emitListPage(const {1: 20}));
    }
  }

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connections.close();
  }

  int get startCommands => _count(DeviceCommands.startRecord());

  int get stopCommands => _count(DeviceCommands.stopRecord());

  int get pauseCommands => _count(DeviceCommands.pauseRecord());

  /// File ids carried by every 1A/10 delete command in write order.
  List<int> get deleteTargets => [
    for (final frame in writes)
      if (frame.length >= 13 &&
          frame[5] == RxCmd.transportType &&
          frame[6] == RxCmd.deleteId)
        frame[9] | (frame[10] << 8) | (frame[11] << 16) | (frame[12] << 24),
  ];

  int deletesFor(int fileId) =>
      deleteTargets.where((target) => target == fileId).length;

  int _count(List<int> frame) =>
      writes.where((written) => _sameFrame(written, frame)).length;

  void emitConnection(bool up) {
    connectedFlag = up;
    _connections.add(up);
  }

  void emitDeviceInfo(bool recording) {
    // DeviceInfoModel.parsePacket reads identity fields from offset 9 and the
    // recording bit from offset 59 on the full frame.
    final raw = Uint8List(66);
    raw[59] = recording ? 1 : 0;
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

  /// 1A/06 — the device says it is recording [fileId].
  void emitRecordFile(int fileId) {
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: RxCmd.transportType,
        cmdId: RxCmd.recordStatusId,
        payload: u32Le(fileId),
      ),
    );
  }

  /// 0x18/82 — status 0 stop, 1 recording, 2 pause.
  void emitAudioStatus(int status) {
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

  /// 1A/0A — the device finalized the file.
  void emitFileDone() {
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: RxCmd.transportType,
        cmdId: RxCmd.fileDoneId,
        payload: Uint8List(0),
      ),
    );
  }

  /// 1A/10 ACK — the device accepted the delete.
  void emitDeleteAck() {
    if (_packets.isClosed) return;
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: RxCmd.transportType,
        cmdId: RxCmd.deleteId,
        payload: Uint8List.fromList(const [1]),
      ),
    );
  }

  /// 1B/0E page — post-delete inventory: u16 count + 12 B/entry + 8 B trailer.
  void emitListPage(Map<int, int> entries) {
    if (_packets.isClosed) return;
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

  /// One 1A/08 slice: 9-byte prefix + [seq u32][flags][160 B payload]. The
  /// first payload byte is 0xbc so the stream treats it as plain Opus (no file
  /// key in this fake) and writes it.
  void emitSlice(int seq) {
    final raw = Uint8List(9 + 4 + 1 + _frameBytes);
    raw.setRange(9, 13, u32Le(seq));
    raw[13] = 0; // flags
    raw[14] = 0xbc; // plain-opus marker checked by RealtimeBleStream
    _packets.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: RxCmd.transportType,
        cmdId: RxCmd.fileSliceId,
        payload: Uint8List(0),
      ),
    );
  }
}
