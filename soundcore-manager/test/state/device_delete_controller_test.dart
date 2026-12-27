// Controller-level guardrails for the device-recording auto-delete.
//
// These tests never touch a device or a socket: `_FakeBle` replaces BleService
// and the *real* `RealtimeBleStream` is driven with synthetic packets, so the
// same code path that runs on hardware (1A06 → 1A08 slices → 1A0A done) is
// exercised. The export directory lives under the test process's temp dir.
//
// Deliberately conservative behaviours asserted here (design §8):
//  - a take the App did not start (no probe confirmation) is never deleted;
//  - a device-key stop (status 0 without `stopRecord()`) is never deleted;
//  - a paused or interrupted take is never deleted;
//  - anything unproven is held or dropped, never guessed.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:anker_recorder/state/wav_cleanup.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';
import '../support/notification_isolation.dart';
import '../support/wav_cleanup_fixtures.dart';

/// Explicit per-file root: exports and fallback settings never touch a shared
/// `systemTemp/AnkerRecorder` tree.
late AppTestRoot _testRoot;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory settingsDir;
  late File settingsFile;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_auto_delete_');
    // Keep every controller in this file away from the developer's real
    // ~/Documents/AnkerRecorder/app_settings.json; flutter test runs test
    // files in parallel, so a shared machine-global file causes false passes
    // (and flaky seeds) when two suites write pending ids concurrently.
    settingsDir = await Directory.systemTemp.createTemp('anker_auto_delete_settings_');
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

  setUp(() {
    installNotificationIsolation();
  });

  tearDown(clearNotificationIsolation);

  tearDown(() async {
    final dir = await _exportsDir();
    for (final id in _usedFileIds) {
      for (final suffix in const ['.opus', '.wav', '.wav.part', '.opus.bin']) {
        final file = File(p.join(dir.path, '$id$suffix'));
        try {
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
    }
    _usedFileIds.clear();
  });

  test('App start → stop → realtime done deletes exactly once', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final fileId = _newFileId();

    await _beginTake(c, ble, fileId: fileId, sequences: const [0, 1, 2]);
    _deviceLists(ble, [_entry(fileId, frames: 3)]);
    c.files = [_entry(fileId, frames: 3)];
    await _finishTake(c, ble);

    await _until(
      () => ble.deleteCount(fileId) == 1 && c.pendingDeviceDeleteCount == 0,
      reason: 'exactly one deleteFile and the candidate is cleared',
    );
    expect(ble.startCalls, 1);
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(
      ble.deleteCount(fileId),
      1,
      reason: 'a flush/retry must never delete twice',
    );

    // The confirmed decision is exposed as a read-only projection.
    final status = c.deviceDeleteStatusForFileId(fileId);
    expect(status, isNotNull);
    expect(status!.stage, DeviceDeleteStage.deleted);
    expect(status.reason, DeviceDeleteReason.confirmed);
    expect(status.localCopyConfirmed, isTrue);

    // Reading the status must not touch the wire or the delete queue.
    final writes = ble.writes.length;
    for (var i = 0; i < 10; i++) {
      expect(c.deviceDeleteStatusForFileId(fileId), equals(status));
    }
    expect(ble.writes.length, writes);
    expect(c.pendingDeviceDeleteCount, 0);
    expect(ble.deleteCount(fileId), 1);
  });

  test('a pending delete ACK shows 正在删除… in the menu snapshot', () async {
    final ble = _HangingDeleteBle();
    final c = _controller(ble);
    final fileId = _newFileId();
    c.files = [_entry(fileId, frames: 3)];

    final deletion = c.deleteDeviceFileConfirmed(fileId);
    await _until(
      () => ble.heldDeletes.isNotEmpty,
      reason: 'the 1A/10 delete write is held open',
    );

    // The busy window is owned by the delete lock; the menu names the
    // operation without exposing the file id or the raw status line.
    expect(c.phase, AppPhase.busy);
    expect(c.deletingDeviceFileIds, contains(fileId));
    expect(c.busyKind, BusyKind.deleting);
    final s = MenuBarSnapshot.fromController(c);
    expect(s.busy, isTrue);
    expect(s.stateLabel, '正在删除…');
    expect(s.status, isNull);
    expect(s.stateLabel, isNot(contains('$fileId')));
    expect(s.toJson().keys, hasLength(25));
    expect(s.toJson().containsKey('busyKind'), isFalse);

    await ble.release();
    final outcome = await deletion.timeout(const Duration(seconds: 2));
    expect(outcome.deleted, isTrue);
    expect(c.deletingDeviceFileIds, isEmpty);
    expect(c.busyKind, isNull);
    final after = MenuBarSnapshot.fromController(c);
    expect(after.busy, isFalse);
    expect(after.stateLabel, '已连接');
    expect(after.status, isNull);
  });

  test('a missing manifest stays pending without deleting', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final fileId = _newFileId();

    await _beginTake(c, ble, fileId: fileId, sequences: const [0, 1, 2]);
    // The local copy is byte-complete and the App owns the take; only the
    // device inventory is missing. That is exactly the “本地副本已确认 ·
    // 设备文件待删除” state.
    c.files = const [];
    await _finishTake(c, ble);
    await _until(
      () => c.pendingDeviceDeleteCount == 1,
      reason: 'the candidate is held for the missing manifest',
    );

    final status = c.deviceDeleteStatusForFileId(fileId);
    expect(status, isNotNull);
    expect(status!.stage, DeviceDeleteStage.pending);
    expect(status.localCopyConfirmed, isTrue);
    expect(ble.deleteFrames, isEmpty);

    final writes = ble.writes.length;
    for (var i = 0; i < 10; i++) {
      expect(c.deviceDeleteStatusForFileId(fileId), equals(status));
    }
    expect(ble.writes.length, writes);
    expect(c.pendingDeviceDeleteCount, 1);
  });

  test('no decision is null and reading it sends nothing', () {
    final ble = _FakeBle();
    final c = _controller(ble);
    final fileId = _newFileId();
    final writes = ble.writes.length;

    expect(c.deviceDeleteStatusForFileId(null), isNull);
    expect(c.deviceDeleteStatusForFileId(fileId), isNull);
    expect(ble.writes.length, writes);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test(
    'probe says the device is already recording: no start, no delete',
    () async {
      final ble = _FakeBle()..deviceInfoRecording = true;
      final c = _controller(ble);

      await c.startRecord();

      expect(ble.startCalls, 0, reason: 'start must not be sent');
      expect(c.pendingDeviceDeleteCount, 0);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(ble.deleteFrames, isEmpty);
    },
  );

  test('probe timeout still starts, but the take is never deletable', () async {
    final ble = _FakeBle()..deviceInfoRecording = null; // never answers
    final c = _controller(ble);
    final fileId = _newFileId();

    await c.startRecord();
    expect(ble.startCalls, 1, reason: 'a failed probe must not block start');

    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      reason: 'realtime active',
    );
    await _feed(c, ble, const [0, 1, 2]);
    // The App did stop, but without a confirmed-idle probe there is no token.
    await _finishTake(c, ble);
    c.files = [_entry(fileId, frames: 3)];

    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test('device-key stop (no App stopRecord) never deletes', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final fileId = _newFileId();

    await _beginTake(c, ble, fileId: fileId);
    c.files = [_entry(fileId, frames: 3)];
    // Device stops on its own; the App never asked.
    await _finishTake(c, ble, appStop: false);

    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
    await _expectNextStartKeepsFile(c, ble, fileId);
  });

  test('a paused take is finalized but never deleted', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final fileId = _newFileId();

    await _beginTake(c, ble, fileId: fileId);
    await c.pauseRecord();
    ble.emitStatus(2);
    await _until(() => c.recordingPaused, reason: 'paused');
    c.files = [_entry(fileId, frames: 3)];
    await _finishTake(c, ble);

    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
    await _expectNextStartKeepsFile(c, ble, fileId);
  });

  test('a paused take that resumed is still never deleted', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final fileId = _newFileId();
    // Complete a real ECDH handshake and send a keyed 1A/07 head so
    // `resumeCurrentFile()` succeeds in-place (keeping `resumedSession == false`,
    // matching real hardware short-pause behavior where `_appTake.paused` is
    // the sole auto-delete veto).
    c.encryptReady = false;
    expect(await c.establishEncryptSession(), isTrue);
    final fileKey = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
    final nonce = Uint8List.fromList(List<int>.generate(16, (i) => 0x10 + i));
    final sessionNonce = Uint8List.fromList(
      List<int>.generate(16, (i) => 0x20 + i),
    );

    ble.deviceInfoRecording = false;
    await c.startRecord();
    expect(ble.startCalls, 1, reason: 'App start is sent after a clean probe');
    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      reason: 'realtime stream for $fileId',
    );
    ble.emitKeyedHead(
      fileId: fileId,
      fileKey: fileKey,
      nonce: nonce,
      sessionNonce: sessionNonce,
    );
    for (final seq in const [0, 1, 2]) {
      ble.emitEncryptedSlice(seq, fileKey: fileKey, nonce: nonce);
      await Future<void>.delayed(Duration.zero);
    }
    await _until(
      () => c.realtimeState.bytesReceived == 3 * 160,
      reason: 'bytesReceived == 480 before pause',
    );
    await c.pauseRecord();
    ble.emitStatus(2);
    await _until(() => c.recordingPaused, reason: 'paused');

    // Resume continues the same take. `_appTake.paused` must stay true: the
    // device now reports "recording", but the App take was paused, so the
    // delete policy still vetoes it (spec :31 / :270-271). Without that flag
    // this take looks perfectly deletable and the device file would be lost.
    await c.resumeRecord();
    ble.emitStatus(1);
    await _until(() => c.recording && !c.recordingPaused, reason: 'resumed');
    expect(c.realtimeState.active, isTrue);
    expect(c.realtimeState.resumedSession, isFalse);

    // Feed promptly after the in-place short-pause re-arm. The remaining bytes
    // stay byte-exact for the manifest, so every other delete precondition is
    // satisfied.
    for (final seq in const [3, 4, 5]) {
      ble.emitEncryptedSlice(seq, fileKey: fileKey, nonce: nonce);
      await Future<void>.delayed(Duration.zero);
    }
    await _until(
      () => c.realtimeState.bytesReceived == 6 * 160,
      reason: 'bytesReceived == 960 after the resumed slices',
    );
    c.files = [_entry(fileId, frames: 6)];
    await _finishTake(c, ble);

    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(
      ble.deleteFrames,
      isEmpty,
      reason: 'a take that was ever paused must survive resume + stop',
    );
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test('a disconnect/reconnect take never deletes', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final fileId = _newFileId();

    // Start the App take and open the stream, but receive no audio before the
    // link drops. This keeps the post-reconnect copy non-resumed, so the only
    // remaining blocker for a delete is `_AppTake.interrupted`.
    await _beginTake(c, ble, fileId: fileId, sequences: const []);
    expect(c.realtimeState.bytesReceived, 0);

    ble.connectedFlag = false;
    ble.emitConnection(false);
    await _until(() => !c.connected, reason: 'disconnected');
    await _until(
      () => !c.realtimeState.active,
      reason: 'realtime stopped on disconnect',
    );

    ble.connectedFlag = true;
    ble.emitConnection(true);
    await _until(() => c.connected, reason: 'reconnected');
    // A real reconnect re-runs the ECDH handshake; the fake has no device to
    // answer it. The live start is deliberately fail-closed without a file key
    // (ciphertext slices must never be decoded as Opus), so restore the
    // harness precondition set by `_controller` to let the take stream again.
    c.encryptReady = true;

    // The same device take continues after the reconnect; then the App stops
    // it and the device reports a perfect, byte-exact copy. Only the
    // interrupted flag prevents a delete.
    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      reason: 'realtime resumed for $fileId',
    );
    await _feed(c, ble, const [0, 1, 2]);
    c.files = [_entry(fileId, frames: 3)];
    await _finishTake(c, ble);

    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
    await _expectNextStartKeepsFile(c, ble, fileId);
  });

  test(
    'lost 1A0A: a later device-key take never inherits the App stop',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final appId = _newFileId();

      await _beginTake(c, ble, fileId: appId);
      c.files = [_entry(appId, frames: 3)];
      await c.stopRecord();
      ble.emitStatus(0);
      await _until(() => !c.recording, reason: 'App take stopped');
      // 1A0A is lost; the realtime stream's idle fallback ends the take
      // without `done`, so the App token can never produce a candidate.
      await _until(
        () =>
            !c.realtimeState.active &&
            c.realtimeState.finalizeReason == 'recording_stopped',
        timeout: const Duration(seconds: 4),
        reason: 'idle finalize without done',
      );

      // A new, device-key-owned take starts and stops on the device.
      final deviceId = _newFileId();
      ble.emitRecordStatus(deviceId);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == deviceId,
        reason: 'device-key stream for $deviceId',
      );
      await _feed(c, ble, const [0, 1, 2]);
      c.files = [_entry(deviceId, frames: 3)];
      await _finishTake(c, ble, appStop: false);

      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(
        ble.deleteFrames,
        isEmpty,
        reason: 'the stale App-stop token must not claim a device-key take',
      );
      expect(c.pendingDeviceDeleteCount, 0);
    },
  );

  test('A active → B active (different file) → B done never deletes', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final appId = _newFileId();

    await _beginTake(c, ble, fileId: appId);

    // The device moves to a new key-owned file B. The App still holds the
    // token created for A (its 1A0A never arrived); B's live stream must
    // retire that token before any `done` can be attributed to it.
    final deviceId = _newFileId();
    final devicePath = await _exportPath(deviceId);
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(active: true, fileId: deviceId, path: devicePath),
    );
    File(devicePath).writeAsBytesSync(Uint8List(3 * 160));
    c.files = [_entry(deviceId, frames: 3)];
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: false,
        fileId: deviceId,
        path: devicePath,
        bytesReceived: 3 * 160,
        finalizeReason: 'done',
      ),
    );

    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test('lost A 1A0A: B active → App stop → B done never deletes', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final appId = _newFileId();

    await _beginTake(c, ble, fileId: appId);

    // A's 1A0A is lost. The device starts a new key-owned file B and the
    // App still holds A's token (no `done` ever bound it in the old code).
    final deviceId = _newFileId();
    final devicePath = await _exportPath(deviceId);
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(active: true, fileId: deviceId, path: devicePath),
    );

    // The user ends the take from the App while B is the live file. This
    // marks `appStopRequested` on whatever token is left.
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'device confirmed stop');

    File(devicePath).writeAsBytesSync(Uint8List(3 * 160));
    c.files = [_entry(deviceId, frames: 3)];
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: false,
        fileId: deviceId,
        path: devicePath,
        bytesReceived: 3 * 160,
        finalizeReason: 'done',
      ),
    );

    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(
      ble.deleteFrames,
      isEmpty,
      reason: 'the stale App-stop token must not claim device file B',
    );
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test(
    'an App stop during a background resume never deletes that file',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      // `staleId` is already in the device inventory when the App starts, so
      // it can never be the file this take created (preStartIds rejects it).
      final staleId = _newFileId();

      c.files = [_entry(staleId, frames: 3)];
      ble.deviceInfoRecording = false;
      await c.startRecord();
      expect(
        ble.startCalls,
        1,
        reason: 'App start is sent after a clean probe',
      );

      // The device resumes the previous take's file before the App's own
      // announcement arrives. The token must survive this background stream.
      ble.emitRecordStatus(staleId);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == staleId,
        reason: 'stale live stream $staleId',
      );
      await _feed(c, ble, const [0, 1, 2]);
      expect(
        c.currentRecordingReference?.fileId,
        isNot(staleId),
        reason: 'the background resume must not bind the new session',
      );

      // The user stops from the App while the device is still replaying the
      // background file. Its 1A0A `done` arrives, but that file predates the
      // take: it must never become a delete candidate.
      await c.stopRecord();
      ble.emitStatus(0);
      await _until(() => !c.recording, reason: 'App take stopped');
      ble.emitFileDone();
      await _until(
        () =>
            !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
        reason: 'background done final',
      );

      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(
        ble.deleteFrames,
        isEmpty,
        reason: 'a background file is never deleted, even after an App stop',
      );
      expect(ble.deleteCount(staleId), 0);
      expect(c.pendingDeviceDeleteCount, 0);
    },
  );

  test(
    'a stale resumed pre-start file does not consume the announced App take',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      // The device left a previous take open; it is in the inventory before
      // this App start and can be resumed before the new file goes live.
      final staleId = _newFileId();
      final appId = _newFileId();

      c.files = [_entry(staleId, frames: 3)];
      ble.deviceInfoRecording = false;
      await c.startRecord();
      expect(
        ble.startCalls,
        1,
        reason: 'App start is sent after a clean probe',
      );

      // The 1A06 naming the App's own file arrives during transport takeover;
      // record it before the stale resumed stream becomes live.
      c.handleRecordAnnouncementForTesting(appId);

      ble.emitRecordStatus(staleId);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == staleId,
        reason: 'stale live stream $staleId',
      );
      await _feed(c, ble, const [0, 1, 2]);
      expect(
        c.currentRecordingReference?.fileId,
        isNot(staleId),
        reason: 'the background resume must not bind the new session',
      );

      ble.emitRecordStatus(appId);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == appId,
        reason: 'announced App stream $appId',
      );
      await _feed(c, ble, const [0, 1, 2]);
      _deviceLists(ble, [_entry(staleId, frames: 3), _entry(appId, frames: 3)]);
      c.files = [_entry(staleId, frames: 3), _entry(appId, frames: 3)];

      await _finishTake(c, ble);
      await _until(
        () => ble.deleteCount(appId) == 1 && c.pendingDeviceDeleteCount == 0,
        reason: 'the announced App take is deletable',
      );
      expect(
        ble.deleteCount(staleId),
        0,
        reason: 'the background pre-start file is never deleted',
      );
    },
  );

  test('a background resume before 1A06 keeps the App take alive', () async {
    final ble = _FakeBle();
    // Device clock ~2 s behind the Mac; the previous take left a file open
    // and the device resumes it before announcing this start's own file.
    final startedAt = DateTime.now().add(const Duration(minutes: 10));
    final c = _controller(ble, clock: () => startedAt);
    final staleId = startedAt.millisecondsSinceEpoch ~/ 1000 - 60;
    final appId = startedAt.millisecondsSinceEpoch ~/ 1000 - 2;
    _usedFileIds.addAll([staleId, appId]);

    c.files = const [];
    ble.deviceInfoRecording = false;
    await c.startRecord();
    expect(ble.startCalls, 1, reason: 'App start is sent after a clean probe');

    // Hardware ordering: the old file goes live BEFORE the 1A06 that names
    // the file this App start created. The old file is not in the pre-start
    // inventory; only its device timestamp proves it is background.
    ble.emitRecordStatus(staleId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == staleId,
      reason: 'background resumed stream $staleId',
    );
    await _feed(c, ble, const [0, 1, 2]);
    expect(
      c.currentRecordingReference?.fileId,
      isNot(staleId),
      reason: 'the background resume must not bind the new session',
    );

    // 1A06 now names the App's own file, and its stream starts.
    c.handleRecordAnnouncementForTesting(appId);
    ble.emitRecordStatus(appId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == appId,
      reason: 'announced App stream $appId',
    );
    await _feed(c, ble, const [0, 1, 2]);
    _deviceLists(ble, [_entry(appId, frames: 3)]);
    c.files = [_entry(appId, frames: 3)];

    await _finishTake(c, ble);
    await _until(
      () => ble.deleteCount(appId) == 1 && c.pendingDeviceDeleteCount == 0,
      reason: 'the announced App take survives the background resume',
    );
    expect(
      ble.deleteCount(staleId),
      0,
      reason: 'the background pre-start file is never deleted',
    );
  });

  test(
    'the post-start 1A06 is accepted despite the device RTC lagging',
    () async {
      final ble = _FakeBle();
      // Device ids are whole seconds from a clock measured ~2 s behind the
      // Mac. The file the App's own start created therefore looks older than
      // `startedAt` even though the 1A06 arrived after the start command.
      final startedAt = DateTime.now().add(const Duration(minutes: 10));
      final c = _controller(ble, clock: () => startedAt);
      final appId = startedAt.millisecondsSinceEpoch ~/ 1000 - 2;
      _usedFileIds.add(appId);

      c.files = const [];
      ble.deviceInfoRecording = false;
      await c.startRecord();
      ble.emitRecordStatus(appId);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == appId,
        reason: 'announced App stream $appId',
      );
      await _feed(c, ble, const [0, 1, 2]);
      _deviceLists(ble, [_entry(appId, frames: 3)]);
      c.files = [_entry(appId, frames: 3)];

      await _finishTake(c, ble);
      await _until(
        () => ble.deleteCount(appId) == 1 && c.pendingDeviceDeleteCount == 0,
        reason: 'the skewed but announced App file is deletable',
      );
    },
  );

  test('normal A active → A done still deletes exactly once', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final fileId = _newFileId();

    await _beginTake(c, ble, fileId: fileId);
    _deviceLists(ble, [_entry(fileId, frames: 3)]);
    c.files = [_entry(fileId, frames: 3)];
    await _finishTake(c, ble);

    await _until(
      () => ble.deleteCount(fileId) == 1 && c.pendingDeviceDeleteCount == 0,
      reason: 'binding at realtime active keeps the normal take deletable',
    );
  });

  test(
    'a switch final ends the App take before the next device-key take',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final appId = _newFileId();

      await _beginTake(c, ble, fileId: appId);
      c.files = [_entry(appId, frames: 3)];
      await c.stopRecord();
      ble.emitStatus(0);
      await _until(() => !c.recording, reason: 'App take stopped');

      // The device starts a new file before the old stream sees a done. The
      // realtime stream finalizes the App file with `reason=switch`.
      final deviceId = _newFileId();
      ble.emitRecordStatus(deviceId);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == deviceId,
        reason: 'switch to device-key stream $deviceId',
      );
      await _feed(c, ble, const [0, 1, 2]);
      c.files = [_entry(deviceId, frames: 3)];
      await _finishTake(c, ble, appStop: false);

      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(ble.deleteFrames, isEmpty);
      expect(c.pendingDeviceDeleteCount, 0);
    },
  );

  test('concurrent startRecord calls send exactly one start', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final fileId = _newFileId();

    // Neither call is awaited: the 40 ms probe window used to let the second
    // tap send another start and replace the first take token.
    final first = c.startRecord();
    final second = c.startRecord();
    await Future.wait([first, second]);
    expect(ble.startCalls, 1);

    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      reason: 'realtime stream for $fileId',
    );
    await _feed(c, ble, const [0, 1, 2]);
    _deviceLists(ble, [_entry(fileId, frames: 3)]);
    c.files = [_entry(fileId, frames: 3)];
    await _finishTake(c, ble);

    await _until(
      () => ble.deleteCount(fileId) == 1 && c.pendingDeviceDeleteCount == 0,
      reason: 'the single take still deletes exactly once',
    );
  });

  test('a short device_info ACK cannot answer the start probe', () async {
    final ble = _FakeBle()..deviceInfoRecording = null;
    final c = _controller(ble);

    final start = c.startRecord();
    await _until(
      () => ble.writes.any(_isGetInfo),
      reason: 'start probe request sent',
    );
    // A short ACK/truncated frame parses as recording=false by default. It
    // must not be mistaken for proof that the device is idle.
    ble.emitShortDeviceInfoAck();
    await Future<void>.delayed(const Duration(milliseconds: 15));
    expect(ble.startCalls, 0, reason: 'short ACK is not a usable answer');

    ble.emitDeviceInfo(true);
    await start;
    expect(ble.startCalls, 0);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test('a short device_info ACK does not fake a hardware stop', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final fileId = _newFileId();

    await _beginTake(c, ble, fileId: fileId);
    _deviceLists(ble, [_entry(fileId, frames: 3)]);
    c.files = [_entry(fileId, frames: 3)];

    ble.emitShortDeviceInfoAck();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(
      c.recording,
      isTrue,
      reason: 'a frame without the recording bit says nothing about the take',
    );

    await _finishTake(c, ble);
    await _until(
      () => ble.deleteCount(fileId) == 1 && c.pendingDeviceDeleteCount == 0,
      reason: 'the App take remains deletable after the short ACK',
    );
  });

  test(
    'only a short device_info ACK: probe times out, so the take is unowned',
    () async {
      final ble = _FakeBle()..deviceInfoRecording = null;
      final c = _controller(ble);
      final fileId = _newFileId();

      final start = c.startRecord();
      await _until(
        () => ble.writes.any(_isGetInfo),
        reason: 'start probe request sent',
      );
      ble.emitShortDeviceInfoAck();
      await start;
      expect(ble.startCalls, 1, reason: 'a failed probe must not block start');

      ble.emitRecordStatus(fileId);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == fileId,
        reason: 'realtime stream for $fileId',
      );
      await _feed(c, ble, const [0, 1, 2]);
      c.files = [_entry(fileId, frames: 3)];
      await _finishTake(c, ble);

      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(ble.deleteFrames, isEmpty);
      expect(c.pendingDeviceDeleteCount, 0);
    },
  );

  test('missing local copy: candidate is dropped before any delete', () async {
    final ble = _FakeBle();
    final c = _controller(
      ble,
      deleteFlushDelay: const Duration(milliseconds: 250),
    );
    final fileId = _newFileId();

    await _beginTake(c, ble, fileId: fileId);
    c.files = [_entry(fileId, frames: 3)];
    await _finishTake(c, ble);
    await _until(
      () => c.pendingDeviceDeleteCount == 1,
      reason: 'candidate queued while the copy exists',
    );

    final opus = File(await _exportPath(fileId));
    expect(opus.existsSync(), isTrue);
    opus.deleteSync();

    await _until(
      () => c.pendingDeviceDeleteCount == 0,
      reason: 'flush re-check drops the candidate',
    );
    expect(ble.deleteFrames, isEmpty);
  });

  test('local length ≠ bytesReceived: never deletes', () async {
    final ble = _FakeBle();
    final c = _controller(
      ble,
      deleteFlushDelay: const Duration(milliseconds: 250),
    );
    final fileId = _newFileId();

    await _beginTake(c, ble, fileId: fileId);
    c.files = [_entry(fileId, frames: 3)];
    await _finishTake(c, ble);
    await _until(
      () => c.pendingDeviceDeleteCount == 1,
      reason: 'candidate queued',
    );

    // One extra byte makes the local copy unprovable.
    File(await _exportPath(fileId))
        .writeAsBytesSync(Uint8List(3 * 160 + 1), mode: FileMode.append);

    await _until(
      () => c.pendingDeviceDeleteCount == 0,
      reason: 'length mismatch drops the candidate',
    );
    expect(ble.deleteFrames, isEmpty);
  });

  test('a slice sequence gap blocks deletion', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final fileId = _newFileId();

    await _beginTake(c, ble, fileId: fileId, sequences: const [0, 2]);
    expect(c.realtimeState.sequenceGaps, 1);
    c.files = [_entry(fileId, frames: 2)];
    await _finishTake(c, ble);

    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test('a reused file id quarantines the old take and deletes the new copy',
      () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final fileId = _newFileId();

    // A previous take left 160 B under the same device file id. A new App take
    // must not append to it; it quarantines those bytes and starts at 0.
    final path = await _exportPath(fileId);
    Directory(p.dirname(path)).createSync(recursive: true);
    File(path).writeAsBytesSync(Uint8List(160));

    await _beginTake(c, ble, fileId: fileId, sequences: const [0, 1]);
    expect(
      c.realtimeState.resumedSession,
      isFalse,
      reason: 'a new take never continues the previous take',
    );
    expect(c.realtimeState.bytesReceived, 2 * 160);
    await _until(
      () => File(path).lengthSync() == 2 * 160,
      reason: 'the new take writes its own two frames',
    );
    final quarantined = _quarantinedFiles(fileId);
    expect(quarantined, hasLength(1));
    expect(quarantined.single.lengthSync(), 160);

    // The manifest describes the new take only (320 B). Everything is provable
    // for *this* take, so the device file may be deleted.
    _deviceLists(ble, [_entry(fileId, frames: 2)]);
    c.files = [_entry(fileId, frames: 2)];
    await _finishTake(c, ble);

    await _until(
      () => ble.deleteCount(fileId) == 1 && c.pendingDeviceDeleteCount == 0,
      reason: 'the new take deletes its own complete device file',
    );
    expect(ble.deleteCount(fileId), 1);
    expect(
      quarantined.single.lengthSync(),
      160,
      reason: 'the previous take stays preserved in quarantine',
    );
    expect(c.deviceDeleteStatusForFileId(fileId)?.stage,
        DeviceDeleteStage.deleted);
  });

  test('a same-take resumed final still blocks deletion', () async {
    final ble = _FakeBle();
    final c = _controller(ble, clock: () => _fixedNow);
    final fileId = _newFileId();

    ble.deviceInfoRecording = false;
    await c.startRecord();
    final takeToken = _takeTokenFor(ble);
    final path = await _exportPath(fileId);
    Directory(p.dirname(path)).createSync(recursive: true);
    File(path).writeAsBytesSync(Uint8List(3 * 160));
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: fileId,
        path: path,
        bytesReceived: 3 * 160,
        takeToken: takeToken,
      ),
    );
    c.files = [_entry(fileId, frames: 3)];
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'device confirmed stop');

    // The live session appended to an existing export (same take), so the local
    // bytes are not a whole take even though length/gaps/manifest all match.
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        fileId: fileId,
        path: path,
        bytesReceived: 3 * 160,
        finalizeReason: 'done',
        resumedSession: true,
        takeToken: takeToken,
      ),
    );

    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test('two starts in the same millisecond get distinct take tokens', () async {
    final ble = _FakeBle();
    final c = _controller(ble, clock: () => _fixedNow);
    final firstId = _newFileId();
    final secondId = _newFileId();

    // Take 1: the token is the wall clock; the take ends with an App stop.
    ble.deviceInfoRecording = false;
    expect(await c.startRecord(), isTrue);
    final firstToken = _takeTokenFor(ble);
    expect(firstToken, _fixedNow.millisecondsSinceEpoch);
    final firstPath = await _exportPath(firstId);
    Directory(p.dirname(firstPath)).createSync(recursive: true);
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: firstId,
        path: firstPath,
        takeToken: firstToken,
      ),
    );
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'first take stopped');
    // End the synthetic transport, otherwise the next start would only be
    // queued behind a "still finalizing" stream and never mint a token.
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        fileId: firstId,
        path: firstPath,
        bytesReceived: 0,
        finalizeReason: 'stop',
        takeToken: firstToken,
      ),
    );

    // Take 2 starts before the injected clock advances a millisecond.
    ble.deviceInfoRecording = false;
    expect(await c.startRecord(), isTrue, reason: 'second start is allowed');
    final secondToken = _takeTokenFor(ble);
    expect(
      secondToken,
      firstToken + 1,
      reason: 'a clock rollback or same-ms start must never reuse a token',
    );

    final secondPath = await _exportPath(secondId);
    File(secondPath).writeAsBytesSync(Uint8List(160));
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: secondId,
        path: secondPath,
        bytesReceived: 160,
        takeToken: secondToken,
      ),
    );

    // A late `done` from take 1 must not justify deleting take 2's file.
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        fileId: secondId,
        path: secondPath,
        bytesReceived: 160,
        finalizeReason: 'done',
        takeToken: firstToken,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(ble.deleteCount(secondId), 0);
    expect(c.pendingDeviceDeleteCount, 0);

    // The second take's own done is accepted after its App stop.
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'second take stopped');
    _deviceLists(ble, [_entry(secondId, frames: 1)]);
    c.files = [_entry(secondId, frames: 1)];
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        fileId: secondId,
        path: secondPath,
        bytesReceived: 160,
        finalizeReason: 'done',
        takeToken: secondToken,
      ),
    );
    await _until(
      () => ble.deleteCount(secondId) == 1 && c.pendingDeviceDeleteCount == 0,
      reason: 'the matching token deletes the new take file',
    );
  });

  test('an App take restarted after a drop opens a fresh export', () async {
    final ble = _FakeBle();
    final c = _controller(ble, clock: () => _fixedNow);
    final fileId = _newFileId();

    await _beginTake(c, ble, fileId: fileId, sequences: const [0, 1]);
    final firstToken = _takeTokenFor(ble);
    final path = await _exportPath(fileId);
    await _until(
      () => File(path).lengthSync() == 320,
      reason: 'the dropped take wrote two frames',
    );

    // The link drops mid-take; the stream is stopped and the take is kept.
    ble.connectedFlag = false;
    ble.emitConnection(false);
    await _until(() => !c.connected, reason: 'disconnected');
    await _until(() => !c.realtimeState.active, reason: 'realtime stopped');

    ble.connectedFlag = true;
    ble.emitConnection(true);
    await _until(() => c.connected, reason: 'reconnected');
    // A real reconnect re-runs ECDH; the fake cannot answer it, so restore the
    // harness precondition (the fresh path below must not depend on a key).
    c.encryptReady = true;

    // The user starts again and the device reuses the same file id (same wall
    // clock second). This is a new take: it must not append the dropped take.
    ble.deviceInfoRecording = false;
    expect(await c.startRecord(), isTrue, reason: 'post-drop App start');
    final secondToken = _takeTokenFor(ble);
    expect(secondToken, firstToken + 1);
    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      reason: 'realtime active after the restart',
    );

    expect(c.realtimeState.resumedSession, isFalse);
    expect(c.realtimeState.bytesReceived, 0);
    await _until(
      () => File(path).existsSync() && File(path).lengthSync() == 0,
      reason: 'the fresh export is empty',
    );
    final quarantined = _quarantinedFiles(fileId);
    expect(quarantined, hasLength(1));
    expect(
      quarantined.single.lengthSync(),
      320,
      reason: 'the dropped take stays preserved in quarantine',
    );

    await _feed(c, ble, const [0]);
    await _until(() => c.realtimeState.bytesReceived == 160);
    await _until(
      () => File(path).lengthSync() == 160,
      reason: 'the restarted take writes only its own frame',
    );
  });

  test(
    'missing manifest holds and retries, then deletes once it matches',
    () async {
      final ble = _FakeBle();
      final c = _controller(
        ble,
        deleteFlushDelay: const Duration(milliseconds: 20),
        retryDelays: const [
          Duration(milliseconds: 100),
          Duration(milliseconds: 100),
          Duration(milliseconds: 100),
          Duration(milliseconds: 100),
        ],
      );
      final fileId = _newFileId();

      await _beginTake(c, ble, fileId: fileId);
      c.files = const []; // the device has not reported the entry yet
      await _finishTake(c, ble);
      await _until(
        () => c.pendingDeviceDeleteCount == 1,
        reason: 'hold keeps the candidate',
      );

      // Initial flush + at least one retry must have run without deleting.
      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(ble.deleteFrames, isEmpty);
      expect(
        c.pendingDeviceDeleteCount,
        1,
        reason:
            'a missing manifest entry must never drop or delete the candidate',
      );

      _deviceLists(ble, [_entry(fileId, frames: 3)]);
      c.files = [_entry(fileId, frames: 3)];
      await _until(
        () => ble.deleteCount(fileId) == 1 && c.pendingDeviceDeleteCount == 0,
        reason: 'retry deletes once the manifest matches',
      );
    },
  );

  test(
    'manifest payloadBytes tail mismatch claims the id, not a blind delete',
    () async {
      final ble = _FakeBle();
      final pull = _FakeBlePull();
      final gate = Completer<void>();
      pull.handler = (file) async {
        await gate.future;
        final path = await _exportPath(file.fileId);
        await File(path)
            .writeAsBytes(List<int>.filled(file.payloadBytes, 0x55));
        return path;
      };
      final c = _controller(ble, pull: pull);
      final fileId = _newFileId();

      await _beginTake(c, ble, fileId: fileId);
      // The device claims one frame more than the local copy holds: that is
      // the finalize tail, not a reason to delete the short live mirror.
      _deviceLists(ble, [_entry(fileId, frames: 4)]);
      c.files = [_entry(fileId, frames: 4)];
      await _finishTake(c, ble);

      await _until(
        () => c.offlineDeleteClaimCount == 1 && pull.requestedIds.isNotEmpty,
        reason: 'the tail mismatch claims exactly this id',
      );
      expect(pull.requestedIds, [fileId]);
      expect(c.pendingDeviceDeleteCount, 0);
      expect(
        ble.deleteFrames,
        isEmpty,
        reason: 'no delete before the byte-exact pull lands',
      );

      gate.complete();
      await _until(
        () => c.offlineDeleteClaimCount == 0 && c.pendingDeviceDeleteCount == 1,
        reason: 'the exact pulled copy turns the claim into a candidate',
      );
      await _until(
        () => ble.deleteCount(fileId) == 1 && c.pendingDeviceDeleteCount == 0,
        reason: 'only the verified copy is deleted',
      );
    },
  );

  test('a fileId that already existed before App start is not ours', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final fileId = _newFileId();

    // The snapshot is taken right before `startRecord()`, so this entry is a
    // pre-start file even though the rest of the take looks perfect.
    c.files = [_entry(fileId, frames: 3)];
    await _beginTake(c, ble, fileId: fileId);
    await _finishTake(c, ble);

    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test('a fileId dated before App start is not ours', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final fileId =
        DateTime.now()
            .subtract(const Duration(minutes: 5))
            .millisecondsSinceEpoch ~/
        1000;
    _usedFileIds.add(fileId);

    await _beginTake(c, ble, fileId: fileId);
    c.files = [_entry(fileId, frames: 3)];
    await _finishTake(c, ble);

    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test('same-second fileId as startedAt.900 binds and deletes once', () async {
    final ble = _FakeBle();
    final startedAt = DateTime(2026, 11, 17, 12, 0, 0, 900);
    // The device truncates the file creation time to whole seconds, so this
    // file's id timestamp is 12:00:00 while the App start was 12:00:00.900.
    final fileId =
        DateTime(2026, 11, 17, 12, 0, 0).millisecondsSinceEpoch ~/ 1000;
    _usedFileIds.add(fileId);
    final c = _controller(ble, clock: () => startedAt);

    await _beginTake(c, ble, fileId: fileId);
    _deviceLists(ble, [_entry(fileId, frames: 3)]);
    c.files = [_entry(fileId, frames: 3)];
    await _finishTake(c, ble);

    await _until(
      () => ble.deleteCount(fileId) == 1 && c.pendingDeviceDeleteCount == 0,
      reason: 'a same-second file belongs to the take and is deleted once',
    );
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(ble.deleteCount(fileId), 1, reason: 'never delete twice');
  });

  test(
    'a pre-start file one second before startedAt is still rejected',
    () async {
      final ble = _FakeBle();
      final startedAt = DateTime(2026, 11, 17, 12, 0, 0, 900);
      final fileId =
          DateTime(2026, 11, 17, 11, 59, 59).millisecondsSinceEpoch ~/ 1000;
      _usedFileIds.add(fileId);
      final c = _controller(ble, clock: () => startedAt);
      // It was in the inventory before the App start, so even the post-start
      // 1A06 replaying it cannot make it this take's file. The strict timestamp
      // gate remains for any file the App did not see announced.
      c.files = [_entry(fileId, frames: 3)];

      await _beginTake(c, ble, fileId: fileId);
      c.files = [_entry(fileId, frames: 3)];
      await _finishTake(c, ble);

      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(
        ble.deleteFrames,
        isEmpty,
        reason: 'a pre-start file must never be auto-deleted',
      );
      expect(c.pendingDeviceDeleteCount, 0);
    },
  );

  test('a duplicated final done still deletes at most once', () async {
    final ble = _FakeBle();
    final c = _controller(ble);
    final fileId = _newFileId();

    await _beginTake(c, ble, fileId: fileId);
    _deviceLists(ble, [_entry(fileId, frames: 3)]);
    c.files = [_entry(fileId, frames: 3)];
    await _finishTake(c, ble);
    await _until(() => ble.deleteCount(fileId) == 1, reason: 'first delete');

    // A replayed 1A0A must not create a second candidate or command.
    ble.emitFileDone();
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(ble.deleteCount(fileId), 1);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test('a new start clears the previous take and its candidates', () async {
    final ble = _FakeBle();
    final c = _controller(
      ble,
      deleteFlushDelay: const Duration(milliseconds: 20),
      retryDelays: const [
        Duration(milliseconds: 200),
        Duration(milliseconds: 200),
        Duration(milliseconds: 200),
        Duration(milliseconds: 200),
      ],
    );
    final fileId = _newFileId();

    await _beginTake(c, ble, fileId: fileId);
    c.files = const []; // hold: candidate stays queued
    await _finishTake(c, ble, waitForNextTake: true);
    await _until(
      () => c.pendingDeviceDeleteCount == 1,
      reason: 'candidate held before the next start',
    );

    final nextId = _newFileId();
    ble.deviceInfoRecording = false;
    await c.startRecord();
    expect(
      c.pendingDeviceDeleteCount,
      0,
      reason: 'a new take never inherits the previous delete intent',
    );

    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(ble.deleteFrames, isEmpty);

    // Let the second take settle so dispose cannot race its stream.
    ble.emitRecordStatus(nextId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == nextId,
      reason: 'second take streaming',
    );
  });

  test(
    'legacy pendingDeviceDeletes are cleared and persisted on load',
    () async {
      final settingsFile = await _settingsFile();
      final backup = await settingsFile.exists()
          ? await settingsFile.readAsBytes()
          : null;
      final hadBackup = backup != null;
      addTearDown(() async {
        if (hadBackup) {
          await settingsFile.writeAsBytes(backup, flush: true);
        } else {
          try {
            if (await settingsFile.exists()) await settingsFile.delete();
          } catch (_) {}
        }
      });

      await AppSettingsStore.save(
        const AppSettings(pendingDeviceDeletes: [111111, 222222]),
      );
      final seeded = await AppSettingsStore.load();
      expect(seeded.pendingDeviceDeletes, [111111, 222222]);

      final ble = _FakeBle();
      final c = RecorderController(
        loadPersistedState: true,
        ble: ble,
        deviceStartProbeTimeout: const Duration(milliseconds: 30),
        deviceDeleteFlushDelay: const Duration(milliseconds: 20),
        audioProfileSink: (_) async {},
      );
      addTearDown(c.dispose);

      await _untilAsync(
        () async =>
            (await AppSettingsStore.load()).pendingDeviceDeletes.isEmpty,
        reason: 'legacy ids written back as an empty list',
      );
      expect(c.pendingDeviceDeleteCount, 0);
      expect(ble.deleteFrames, isEmpty);
    },
  );

  group('finalize-tail offline completion', () {
    // The D3200 manifest is 12 frames longer than the realtime mirror. After
    // the background pull makes the .opus byte-exact, the claim may become a
    // normal delete candidate — but only then.
    test('byte-exact .opus turns the claim into a delete candidate', () async {
      final ble = _FakeBle();
      final c = _controller(ble, deleteFlushDelay: const Duration(seconds: 5));
      final fileId = _newFileId();
      final path = await _exportPath(fileId);
      final entry = _entry(fileId, frames: 3); // 480 payload bytes
      await File(path).writeAsBytes(List<int>.filled(entry.payloadBytes, 0x55));
      c.files = [entry];
      c.localPathsByFileId[fileId] = path;
      c.seedOfflineDeleteClaimForTesting(
        fileId: fileId,
        opusPath: path,
        manifestBytes: entry.payloadBytes,
      );

      await c.completeOfflineDeleteClaimsForTesting({fileId});

      expect(c.offlineDeleteClaimCount, 0);
      expect(c.pendingDeviceDeleteCount, 1);
      expect(c.pendingDeviceDeleteIds, [fileId]);
      // The flush is deliberately delayed; this test only asserts the handoff.
      expect(ble.deleteFrames, isEmpty);
    });

    test('short .opus keeps the claim and never queues a delete', () async {
      final ble = _FakeBle();
      final c = _controller(ble, deleteFlushDelay: const Duration(seconds: 5));
      final fileId = _newFileId();
      final path = await _exportPath(fileId);
      final entry = _entry(fileId, frames: 3);
      await File(path)
          .writeAsBytes(List<int>.filled(entry.payloadBytes - 160, 0x55));
      c.files = [entry];
      c.localPathsByFileId[fileId] = path;
      c.seedOfflineDeleteClaimForTesting(
        fileId: fileId,
        opusPath: path,
        manifestBytes: entry.payloadBytes,
      );

      await c.completeOfflineDeleteClaimsForTesting({fileId});

      expect(c.offlineDeleteClaimCount, 1);
      expect(c.pendingDeviceDeleteCount, 0);
      expect(ble.deleteFrames, isEmpty);
    });

    test('a file the transfer did not complete keeps the claim', () async {
      final ble = _FakeBle();
      final c = _controller(ble, deleteFlushDelay: const Duration(seconds: 5));
      final fileId = _newFileId();
      final path = await _exportPath(fileId);
      final entry = _entry(fileId, frames: 3);
      await File(path).writeAsBytes(List<int>.filled(entry.payloadBytes, 0x55));
      c.files = [entry];
      c.localPathsByFileId[fileId] = path;
      c.seedOfflineDeleteClaimForTesting(
        fileId: fileId,
        opusPath: path,
        manifestBytes: entry.payloadBytes,
      );

      await c.completeOfflineDeleteClaimsForTesting(const {});

      expect(c.offlineDeleteClaimCount, 1);
      expect(c.pendingDeviceDeleteCount, 0);
    });

    test('a manifest that changed after finalize drops the claim', () async {
      final ble = _FakeBle();
      final c = _controller(ble, deleteFlushDelay: const Duration(seconds: 5));
      final fileId = _newFileId();
      final path = await _exportPath(fileId);
      final finalized = _entry(fileId, frames: 3);
      final grown = _entry(fileId, frames: 4);
      await File(path)
          .writeAsBytes(List<int>.filled(finalized.payloadBytes, 0x55));
      c.files = [grown];
      c.localPathsByFileId[fileId] = path;
      c.seedOfflineDeleteClaimForTesting(
        fileId: fileId,
        opusPath: path,
        manifestBytes: finalized.payloadBytes,
      );

      await c.completeOfflineDeleteClaimsForTesting({fileId});

      expect(c.offlineDeleteClaimCount, 0);
      expect(c.pendingDeviceDeleteCount, 0);
      expect(ble.deleteFrames, isEmpty);
    });

    test('local copy longer than the manifest drops the claim', () async {
      final ble = _FakeBle();
      final c = _controller(ble, deleteFlushDelay: const Duration(seconds: 5));
      final fileId = _newFileId();
      final path = await _exportPath(fileId);
      final entry = _entry(fileId, frames: 3);
      await File(path)
          .writeAsBytes(List<int>.filled(entry.payloadBytes + 160, 0x55));
      c.files = [entry];
      c.localPathsByFileId[fileId] = path;
      c.seedOfflineDeleteClaimForTesting(
        fileId: fileId,
        opusPath: path,
        manifestBytes: entry.payloadBytes,
      );

      await c.completeOfflineDeleteClaimsForTesting({fileId});

      expect(c.offlineDeleteClaimCount, 0);
      expect(c.pendingDeviceDeleteCount, 0);
      expect(ble.deleteFrames, isEmpty);
    });
  });

  // ── The exact `.opus` decides completion, not the catalog's WAV ──
  group('finalize-tail claim with a bad derived WAV', () {
    test(
      'an exact .opus completes the claim although the catalogue prefers a '
      'bad WAV',
      () async {
        final ble = _FakeBle();
        final c = _controller(ble);
        final fileId = _newFileId();
        final entry = _entry(fileId, frames: 3); // 480 B / 60 ms
        final exports = await _exportsDir();
        await exports.create(recursive: true);
        final opusPath = p.join(exports.path, '$fileId.opus');
        final wavPath = p.join(exports.path, '$fileId.wav');
        await File(
          opusPath,
        ).writeAsBytes(List<int>.filled(entry.payloadBytes, 0x55));
        // A conversion that produced only a 12-byte RIFF/WAVE stub. The
        // catalogue still prefers the `.wav`, but it can never prove the
        // payload, so only the byte-exact `.opus` may authorize `1A/10`.
        await File(wavPath).writeAsBytes(
          Uint8List.fromList(<int>[
            ...'RIFF'.codeUnits,
            0,
            0,
            0,
            0,
            ...'WAVE'.codeUnits,
          ]),
        );
        _deviceLists(ble, [entry]);
        c.files = [entry];
        await c.refreshLocalFiles();
        expect(
          c.localPathFor(fileId),
          wavPath,
          reason: 'the catalogue prefers the derived .wav',
        );
        c.seedOfflineDeleteClaimForTesting(
          fileId: fileId,
          opusPath: opusPath,
          manifestBytes: entry.payloadBytes,
        );

        await c.completeOfflineDeleteClaimsForTesting({fileId});

        expect(
          c.offlineDeleteClaimCount,
          0,
          reason: 'the bad catalog WAV must not hide the exact .opus',
        );
        expect(c.pendingDeviceDeleteIds, [fileId]);
        await _until(
          () => ble.deleteCount(fileId) == 1 && c.pendingDeviceDeleteCount == 0,
          reason: 'the exact .opus authorizes the device delete',
        );
        expect(ble.deleteFrames, hasLength(1));
        expect(
          c.deviceDeleteStatusForFileId(fileId)?.stage,
          DeviceDeleteStage.deleted,
        );
        expect(File(opusPath).lengthSync(), entry.payloadBytes);
        expect(
          File(wavPath).existsSync(),
          isTrue,
          reason: 'the device path never deletes the local WAV',
        );
      },
    );

    test('a byte-equal .opus.bin can neither complete the claim nor delete the '
        'device file', () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final fileId = _newFileId();
      final entry = _entry(fileId, frames: 3);
      final exports = await _exportsDir();
      await exports.create(recursive: true);
      final binPath = p.join(exports.path, '$fileId.opus.bin');
      await File(binPath).writeAsBytes(
        List<int>.filled(entry.payloadBytes, 0x55),
      );
      c.files = [entry];
      await c.refreshLocalFiles();
      expect(c.localPathFor(fileId), binPath);
      c.seedOfflineDeleteClaimForTesting(
        fileId: fileId,
        opusPath: binPath,
        manifestBytes: entry.payloadBytes,
      );

      await c.completeOfflineDeleteClaimsForTesting({fileId});

      // The length matches, but `.opus.bin` is the raw undecrypted fallback,
      // never payload proof. The claim stays for a real re-download.
      expect(c.offlineDeleteClaimCount, 1);
      expect(c.pendingDeviceDeleteCount, 0);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(ble.deleteFrames, isEmpty);
    });

    test('an exact WAV never substitutes for a truncated .opus', () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final fileId = _newFileId();
      final entry = _entry(fileId, frames: 3); // 60 ms manifest
      final exports = await _exportsDir();
      await exports.create(recursive: true);
      final opusPath = p.join(exports.path, '$fileId.opus');
      final wavPath = p.join(exports.path, '$fileId.wav');
      // The live mirror missed the final 20 ms; the derived WAV (60 ms)
      // describes the manifest but not a byte-exact payload.
      await File(
        opusPath,
      ).writeAsBytes(List<int>.filled(entry.payloadBytes - 160, 0x55));
      await File(
        wavPath,
      ).writeAsBytes(wavForOpus(entry.payloadBytes));
      c.files = [entry];
      await c.refreshLocalFiles();
      expect(c.localPathFor(fileId), wavPath);
      c.seedOfflineDeleteClaimForTesting(
        fileId: fileId,
        opusPath: opusPath,
        manifestBytes: entry.payloadBytes,
      );

      await c.completeOfflineDeleteClaimsForTesting({fileId});

      expect(
        c.offlineDeleteClaimCount,
        1,
        reason: 'a WAV duration is not device payload evidence',
      );
      expect(c.pendingDeviceDeleteCount, 0);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(ble.deleteFrames, isEmpty);
      expect(File(wavPath).existsSync(), isTrue);
    });

    test(
      'an exact-length but undecodable .opus keeps the claim and the file',
      () async {
        final ble = _FakeBle();
        final c = _controller(
          ble,
          opusProbe: (_) async => OpusSampleVerdict.undecodable,
        );
        final fileId = _newFileId();
        final entry = _entry(fileId, frames: 3);
        final path = await _exportPath(fileId);
        Directory(p.dirname(path)).createSync(recursive: true);
        await File(
          path,
        ).writeAsBytes(List<int>.filled(entry.payloadBytes, 0x55));
        c.files = [entry];
        c.localPathsByFileId[fileId] = path;
        c.seedOfflineDeleteClaimForTesting(
          fileId: fileId,
          opusPath: path,
          manifestBytes: entry.payloadBytes,
        );

        await c.completeOfflineDeleteClaimsForTesting({fileId});

        expect(c.opusSampleProbeCountForTesting, 1);
        expect(
          c.offlineDeleteClaimCount,
          1,
          reason: 'a failed probe must not consume the claim',
        );
        expect(c.pendingDeviceDeleteCount, 0);
        expect(
          c.deviceDeleteStatusForFileId(fileId)?.reason,
          DeviceDeleteReason.localIncomplete,
        );
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(ble.deleteFrames, isEmpty);
        expect(File(path).existsSync(), isTrue);
      },
    );
  });

  // ── A confirmed manual delete beats a stale claim ─────────────────────
  group('manual device delete vs finalize-tail claim', () {
    test(
      'a confirmed single delete revokes the claim and reopens WAV cleanup',
      () async {
        final ble = _FakeBle();
        final c = _controller(ble);
        final fileId = _newFileId();
        final exports = await _exportsDir();
        await exports.create(recursive: true);
        final pair = writeWavPair(exports, fileId, frames: 2);
        final opusBytes = File(pair.opusPath).lengthSync();
        c.files = [_entry(fileId, frames: 2)];
        await c.refreshLocalFiles();
        c.seedOfflineDeleteClaimForTesting(
          fileId: fileId,
          opusPath: pair.opusPath,
          manifestBytes: opusBytes,
        );

        final before = await c.prepareWavCleanup();
        expect(
          before.candidates,
          isEmpty,
          reason: 'the unresolved claim blocks the derived WAV',
        );
        expect(
          before.skips.singleWhere((skip) => skip.path == pair.wavPath).reason,
          WavCleanupSkipReason.deviceDeleteClaimed,
        );

        final outcome = await c.deleteDeviceFileConfirmed(fileId);

        expect(outcome.deleted, isTrue);
        expect(outcome.failure, isNull);
        expect(c.offlineDeleteClaimCount, 0);
        expect(ble.deleteCount(fileId), 1);

        final after = await c.prepareWavCleanup();
        expect(
          after.candidates.map((candidate) => candidate.fileId),
          [fileId],
        );
        final cleanup = await c.executeWavCleanup(after);
        expect(cleanup.deleted, 1);
        expect(cleanup.failed, isEmpty);
        expect(
          File(pair.wavPath).existsSync(),
          isFalse,
          reason: 'the revoked claim no longer blocks the unlink',
        );
        expect(File(pair.opusPath).existsSync(), isTrue);
      },
    );

    test('an unconfirmed single delete keeps the claim and the WAV', () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final fileId = _newFileId();
      ble.keptOnDelete.add(fileId);
      final exports = await _exportsDir();
      await exports.create(recursive: true);
      final pair = writeWavPair(exports, fileId, frames: 2);
      c.files = [_entry(fileId, frames: 2)];
      await c.refreshLocalFiles();
      c.seedOfflineDeleteClaimForTesting(
        fileId: fileId,
        opusPath: pair.opusPath,
        manifestBytes: File(pair.opusPath).lengthSync(),
      );

      final outcome = await c.deleteDeviceFileConfirmed(fileId);

      expect(outcome.deleted, isFalse);
      expect(outcome.failure, DeviceDeleteFailure.notConfirmed);
      expect(ble.deleteCount(fileId), 1, reason: 'the 1A/10 was written');
      expect(
        c.offlineDeleteClaimCount,
        1,
        reason: 'a surviving device file keeps its claim',
      );
      final plan = await c.prepareWavCleanup();
      expect(plan.candidates, isEmpty);
      expect(
        plan.skips.any(
          (skip) => skip.reason == WavCleanupSkipReason.deviceDeleteClaimed,
        ),
        isTrue,
      );
      expect(File(pair.wavPath).existsSync(), isTrue);
    });

    test(
      'a rejected delete ACK keeps the claim and skips the list query',
      () async {
        final ble = _FakeBle();
        final c = _controller(ble);
        final fileId = _newFileId();
        ble.rejectDeleteAckIds.add(fileId);
        final exports = await _exportsDir();
        await exports.create(recursive: true);
        final pair = writeWavPair(exports, fileId, frames: 2);
        c.files = [_entry(fileId, frames: 2)];
        await c.refreshLocalFiles();
        c.seedOfflineDeleteClaimForTesting(
          fileId: fileId,
          opusPath: pair.opusPath,
          manifestBytes: File(pair.opusPath).lengthSync(),
        );

        final outcome = await c.deleteDeviceFileConfirmed(fileId);

        expect(outcome.deleted, isFalse);
        expect(outcome.failure, DeviceDeleteFailure.ackRejected);
        expect(c.offlineDeleteClaimCount, 1);
        expect(
          ble.writes.where(
            (frame) => frame.length >= 7 && frame[5] == 0x1B && frame[6] == 0x0E,
          ),
          isEmpty,
          reason: 'an explicit refusal does not run the confirmation list',
        );
      },
    );

    test(
      'a batch delete revokes only the claims the fresh list proved gone',
      () async {
        final ble = _FakeBle();
        final c = _controller(ble);
        final goneId = _newFileId();
        final keptId = _newFileId();
        final untouchedId = _newFileId();
        ble.keptOnDelete.add(keptId);
        final exports = await _exportsDir();
        await exports.create(recursive: true);
        final gonePair = writeWavPair(exports, goneId, frames: 2);
        final keptPair = writeWavPair(exports, keptId, frames: 2);
        final untouchedPair = writeWavPair(exports, untouchedId, frames: 2);
        c.files = [
          _entry(goneId, frames: 2),
          _entry(keptId, frames: 2),
          _entry(untouchedId, frames: 2),
        ];
        await c.refreshLocalFiles();
        for (final (id, pair) in [
          (goneId, gonePair),
          (keptId, keptPair),
          (untouchedId, untouchedPair),
        ]) {
          c.seedOfflineDeleteClaimForTesting(
            fileId: id,
            opusPath: pair.opusPath,
            manifestBytes: File(pair.opusPath).lengthSync(),
          );
        }
        expect(c.offlineDeleteClaimCount, 3);

        final outcome = await c.deleteDeviceFilesConfirmed([goneId, keptId]);

        expect(outcome.deleted, 1);
        expect(
          outcome.results.singleWhere((row) => row.fileId == goneId).deleted,
          isTrue,
        );
        final kept = outcome.results.singleWhere(
          (row) => row.fileId == keptId,
        );
        expect(kept.deleted, isFalse);
        expect(kept.failure, DeviceDeleteFailure.notConfirmed);
        expect(outcome.failed, [keptId]);
        expect(ble.deleteCount(goneId), 1);
        expect(ble.deleteCount(keptId), 1);
        expect(ble.deleteCount(untouchedId), 0);

        // Only the id the confirmation inventory proved gone loses its claim;
        // the kept id and the unrelated claim stay parked. The cleanup plan is
        // the public view of that state: a still-claimed WAV is skipped.
        expect(c.offlineDeleteClaimCount, 2);
        final plan = await c.prepareWavCleanup();
        final candidateIds = plan.candidates
            .map((candidate) => candidate.fileId)
            .toSet();
        expect(candidateIds, {goneId});
        expect(
          plan.skips
              .where(
                (skip) =>
                    skip.reason == WavCleanupSkipReason.deviceDeleteClaimed,
              )
              .map((skip) => skip.path)
              .toSet(),
          {keptPair.wavPath, untouchedPair.wavPath},
        );
        final cleanup = await c.executeWavCleanup(plan);
        expect(cleanup.deleted, 1);
        expect(File(gonePair.wavPath).existsSync(), isFalse);
        expect(File(keptPair.wavPath).existsSync(), isTrue);
        expect(File(untouchedPair.wavPath).existsSync(), isTrue);
      },
    );
  });

  group('finalize-tail claim with automatic transfer off', () {
    // Regression: the claim used to wait for `_autoTransferMissingFiles`, which
    // returned immediately when `autoRealtime == false`. The device file then
    // stayed forever even though “用完删除” was on. The claim-only pass is now
    // allowed, but it may pull exactly the claimed id and nothing else.
    test('pulls the claimed file and deletes it', () async {
      final ble = _FakeBle();
      final pull = _FakeBlePull();
      final c = _controller(
        ble,
        pull: pull,
        deleteFlushDelay: const Duration(seconds: 30),
      );
      c.autoRealtime = false;
      final fileId = _newFileId();

      await _beginTake(c, ble, fileId: fileId, sequences: const [0, 1, 2]);
      // No manifest at `done`: the candidate holds, exactly like production
      // when the file list has not arrived yet.
      await _finishTake(c, ble);
      expect(c.pendingDeviceDeleteCount, 1);

      // The manifest includes the finalize tail: 15 frames vs a 3-frame
      // mirror. The retry creates the claim and schedules the targeted pull.
      _deviceLists(ble, [_entry(fileId, frames: 15)]);
      c.files = [_entry(fileId, frames: 15)];
      await c.retryPendingDeviceDeletes();
      expect(c.offlineDeleteClaimCount, 1);

      await _until(
        () => c.offlineDeleteClaimCount == 0 && c.pendingDeviceDeleteCount == 1,
        reason: 'targeted pull completed the claim',
      );
      expect(pull.requestedIds, [fileId]);

      await c.retryPendingDeviceDeletes();
      await _until(
        () => ble.deleteCount(fileId) == 1 && c.pendingDeviceDeleteCount == 0,
        reason: 'verified local copy then exactly one delete',
      );
      expect(pull.requestedIds, [
        fileId,
      ], reason: 'the delete must not trigger a second pull');
      expect(
        c.localPathsByFileId[fileId],
        isNotNull,
        reason: 'the complete local copy is kept after the device delete',
      );
    });

    test('never pulls an unexported file outside the claim', () async {
      final ble = _FakeBle();
      final pull = _FakeBlePull();
      final c = _controller(
        ble,
        pull: pull,
        deleteFlushDelay: const Duration(seconds: 30),
      );
      c.autoRealtime = false;
      final fileId = _newFileId();
      final otherId = _newFileId();

      await _beginTake(c, ble, fileId: fileId, sequences: const [0, 1, 2]);
      await _finishTake(c, ble);
      expect(c.pendingDeviceDeleteCount, 1);

      _deviceLists(ble, [_entry(fileId, frames: 15), _entry(otherId, frames: 9)]);
      c.files = [_entry(fileId, frames: 15), _entry(otherId, frames: 9)];
      await c.retryPendingDeviceDeletes();

      await _until(
        () => c.offlineDeleteClaimCount == 0 && c.pendingDeviceDeleteCount == 1,
        reason: 'the claim itself completed',
      );
      expect(pull.requestedIds, [
        fileId,
      ], reason: 'an unexported non-claim file must stay on the device');
      expect(ble.deleteCount(otherId), 0);
      expect(
        c.files.map((file) => file.fileId),
        contains(otherId),
        reason: 'the unrelated device file is untouched',
      );
    });

    test('a short copy after the pull keeps the claim and the file', () async {
      final ble = _FakeBle();
      final pull = _FakeBlePull()
        ..handler = (file) async {
          final path = await _exportPath(file.fileId);
          await File(path)
              .writeAsBytes(List<int>.filled(file.payloadBytes - 160, 0x33));
          return path;
        };
      final c = _controller(
        ble,
        pull: pull,
        deleteFlushDelay: const Duration(seconds: 30),
      );
      c.autoRealtime = false;
      final fileId = _newFileId();

      await _beginTake(c, ble, fileId: fileId, sequences: const [0, 1, 2]);
      await _finishTake(c, ble);
      _deviceLists(ble, [_entry(fileId, frames: 15)]);
      c.files = [_entry(fileId, frames: 15)];
      await c.retryPendingDeviceDeletes();
      expect(c.offlineDeleteClaimCount, 1);

      await _until(
        () => pull.requestedIds.contains(fileId),
        reason: 'the targeted pull ran',
      );
      await Future<void>.delayed(const Duration(milliseconds: 400));

      expect(
        c.offlineDeleteClaimCount,
        1,
        reason: 'a non-exact local copy can never justify a delete',
      );
      expect(c.pendingDeviceDeleteCount, 0);
      expect(ble.deleteFrames, isEmpty);
    });

    test('automatic transfer on still pulls the whole batch', () async {
      final ble = _FakeBle();
      final pull = _FakeBlePull();
      final c = _controller(
        ble,
        pull: pull,
        deleteFlushDelay: const Duration(seconds: 30),
      );
      final claimId = _newFileId();
      final otherId = _newFileId();

      await _beginTake(c, ble, fileId: claimId, sequences: const [0, 1, 2]);
      await _finishTake(c, ble);
      expect(c.pendingDeviceDeleteCount, 1);

      _deviceLists(ble, [_entry(claimId, frames: 15), _entry(otherId, frames: 9)]);
      c.files = [_entry(claimId, frames: 15), _entry(otherId, frames: 9)];
      await c.retryPendingDeviceDeletes();

      await _until(
        () => pull.requestedIds.length == 2,
        reason: 'the normal pass keeps downloading every missing file',
      );
      expect(pull.requestedIds.toSet(), {claimId, otherId});
      await _until(
        () => c.offlineDeleteClaimCount == 0 && c.pendingDeviceDeleteCount == 1,
        reason: 'the claim is verified by the same batch',
      );

      await c.retryPendingDeviceDeletes();
      await _until(
        () => ble.deleteCount(claimId) == 1,
        reason: 'only the App take that owns the claim is deleted',
      );
      expect(ble.deleteCount(otherId), 0);
    });

    test('a long local copy is re-downloaded but never deleted', () async {
      final ble = _FakeBle();
      final pull = _FakeBlePull();
      final c = _controller(
        ble,
        pull: pull,
        deleteFlushDelay: const Duration(seconds: 30),
      );
      final fileId = _newFileId();
      final path = await _exportPath(fileId);
      final entry = _entry(fileId, frames: 3); // 480 B manifest
      await File(path)
          .writeAsBytes(List<int>.filled(entry.payloadBytes + 160, 0x55));
      c.files = [entry];
      c.localPathsByFileId[fileId] = path;
      c.seedOfflineDeleteClaimForTesting(
        fileId: fileId,
        opusPath: path,
        manifestBytes: entry.payloadBytes,
      );

      // The normal auto-transfer pass treats the longer copy as an
      // unexported file and replaces it. The stale claim must be dropped first
      // so the repaired copy cannot be used to delete the device file.
      ble.listResponse = {fileId: entry.sizeBytes};
      await c.listFiles();
      await _until(
        () => pull.requestedIds.contains(fileId),
        reason: 'the normal batch pass re-downloads the long local copy',
      );
      await _until(
        () => !c.autoTransferActive,
        reason: 'the batch pass finished',
      );

      expect(c.offlineDeleteClaimCount, 0);
      expect(c.pendingDeviceDeleteCount, 0);
      expect(await File(path).length(), entry.payloadBytes);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(ble.deleteFrames, isEmpty);
    });

    test('a failed pull keeps the claim and the device file', () async {
      final ble = _FakeBle();
      final pull = _FakeBlePull()
        ..handler = (file) async =>
            throw TimeoutException('pull stalled for ${file.fileId}');
      final c = _controller(
        ble,
        pull: pull,
        deleteFlushDelay: const Duration(seconds: 30),
      );
      c.autoRealtime = false;
      final fileId = _newFileId();

      await _beginTake(c, ble, fileId: fileId, sequences: const [0, 1, 2]);
      await _finishTake(c, ble);
      _deviceLists(ble, [_entry(fileId, frames: 15)]);
      c.files = [_entry(fileId, frames: 15)];
      await c.retryPendingDeviceDeletes();

      await _until(
        () => pull.requestedIds.contains(fileId),
        reason: 'the claim pull was attempted',
      );
      await Future<void>.delayed(const Duration(milliseconds: 400));

      expect(c.offlineDeleteClaimCount, 1);
      expect(c.pendingDeviceDeleteCount, 0);
      expect(ble.deleteFrames, isEmpty);
    });

    test('a disconnect before the pull keeps the claim', () async {
      final ble = _FakeBle();
      final pull = _FakeBlePull();
      final c = _controller(
        ble,
        pull: pull,
        deleteFlushDelay: const Duration(seconds: 30),
      );
      c.autoRealtime = false;
      final fileId = _newFileId();

      await _beginTake(c, ble, fileId: fileId, sequences: const [0, 1, 2]);
      await _finishTake(c, ble);
      _deviceLists(ble, [_entry(fileId, frames: 15)]);
      c.files = [_entry(fileId, frames: 15)];
      await c.retryPendingDeviceDeletes();
      expect(c.offlineDeleteClaimCount, 1);

      // Drop before the 200 ms claim pull is due.
      ble.connectedFlag = false;
      ble.emitConnection(false);
      await _until(() => !c.connected, reason: 'disconnected');
      await Future<void>.delayed(const Duration(milliseconds: 400));

      expect(pull.requestedIds, isEmpty);
      expect(c.offlineDeleteClaimCount, 1);
      expect(ble.deleteFrames, isEmpty);
    });

    test('a reconnect refreshes the manifest and retries the claim', () async {
      final ble = _FakeBle();
      final pull = _FakeBlePull();
      final c = _controller(
        ble,
        pull: pull,
        deleteFlushDelay: const Duration(seconds: 30),
      );
      c.autoRealtime = false;
      final fileId = _newFileId();

      await _beginTake(c, ble, fileId: fileId, sequences: const [0, 1, 2]);
      await _finishTake(c, ble);
      _deviceLists(ble, [_entry(fileId, frames: 15)]);
      c.files = [_entry(fileId, frames: 15)];
      await c.retryPendingDeviceDeletes();
      expect(c.offlineDeleteClaimCount, 1);

      ble.connectedFlag = false;
      ble.emitConnection(false);
      await _until(() => !c.connected, reason: 'disconnected');
      expect(pull.requestedIds, isEmpty);

      // The drop clears `files`; the reconnect path must fetch the manifest
      // for the pending claim (not just for delete candidates) before the
      // claim-only pull can run.
      ble.listResponse = {fileId: 15 * 20};
      c.encryptReady = true;
      ble.emitConnection(true);
      await _until(() => c.connected, reason: 'reconnected');

      await _until(
        () => c.offlineDeleteClaimCount == 0,
        reason: 'the reconnect retry completed the claim',
      );
      expect(pull.requestedIds, [fileId]);
      await _until(
        () => c.pendingDeviceDeleteCount == 1,
        reason: 'claim became a delete candidate',
      );
      await c.retryPendingDeviceDeletes();
      await _until(
        () => ble.deleteCount(fileId) == 1,
        reason: 'the device file is deleted after reconnect',
      );
    });

    test(
      'a same-id file on another recorder is never pulled or deleted',
      () async {
        final ble = _FakeBle();
        final pull = _FakeBlePull();
        final c = _controller(
          ble,
          pull: pull,
          deleteFlushDelay: const Duration(seconds: 30),
        );
        c.autoRealtime = false;
        c.activeDevice = _device('A');
        final fileId = _newFileId();
        final path = await _exportPath(fileId);
        final tailEntry = _entry(fileId, frames: 15);

        // Device A's App take left a 480 B live mirror; its finalize manifest
        // is 2400 B. The held candidate becomes a finalize-tail claim owned by
        // A only after the manifest arrives.
        await _beginTake(c, ble, fileId: fileId, sequences: const [0, 1, 2]);
        await _finishTake(c, ble);
        expect(c.pendingDeviceDeleteCount, 1);
        _deviceLists(ble, [tailEntry]);
        c.files = [tailEntry];
        await c.retryPendingDeviceDeletes();
        await _until(
          () => c.offlineDeleteClaimCount == 1,
          reason: 'the finalize-tail claim is created for device A',
        );
        expect(c.pendingDeviceDeleteCount, 0);

        // Device B reports the exact same fileId and payloadBytes. Without the
        // device binding, the claim-only pass would pull B's file over A's
        // local copy, pass the exact-length check, and delete B's take.
        c.activeDevice = _device('B');
        c.files = [tailEntry];
        ble.listResponse = {fileId: tailEntry.sizeBytes};
        await c.listFiles();
        await _until(
          () => c.offlineDeleteClaimCount == 0,
          reason: 'the claim is dropped on the device mismatch',
        );
        await Future<void>.delayed(const Duration(milliseconds: 300));

        expect(pull.requestedIds, isEmpty);
        expect(ble.deleteFrames, isEmpty);
        expect(c.pendingDeviceDeleteCount, 0);
        expect(
          await File(path).length(),
          3 * 160,
          reason: "device A's local copy is left untouched",
        );
      },
    );
  });

  group('device-scoped finalize-tail intent', () {
    test(
      'connecting to another recorder clears claims and pending deletes',
      () async {
        final ble = _FakeBle();
        final c = _controller(
          ble,
          deleteFlushDelay: const Duration(seconds: 30),
        );
        final fileId = _newFileId();
        c.activeDevice = _device('A');

        await _beginTake(c, ble, fileId: fileId);
        await _finishTake(c, ble);
        await _until(
          () => c.pendingDeviceDeleteCount == 1,
          reason: 'the held candidate exists before the switch',
        );
        c.seedOfflineDeleteClaimForTesting(
          fileId: fileId,
          opusPath: await _exportPath(fileId),
          manifestBytes: 4 * 160,
          deviceId: 'A',
        );
        expect(c.offlineDeleteClaimCount, 1);

        // This is the same scope reset `connect()` performs before assigning
        // the new active device.
        c.beginDeviceActionScopeForTesting('B');
        c.activeDevice = _device('B');

        expect(c.offlineDeleteClaimCount, 0);
        expect(c.pendingDeviceDeleteCount, 0);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(ble.deleteFrames, isEmpty);
      },
    );

    test('a stale claim for another recorder cannot queue a delete', () async {
      final ble = _FakeBle();
      final c = _controller(ble, deleteFlushDelay: const Duration(seconds: 30));
      final fileId = _newFileId();
      final path = await _exportPath(fileId);
      final entry = _entry(fileId, frames: 3);
      await File(path).writeAsBytes(List<int>.filled(entry.payloadBytes, 0x55));
      c.activeDevice = _device('B');
      c.files = [entry];
      c.localPathsByFileId[fileId] = path;
      c.seedOfflineDeleteClaimForTesting(
        fileId: fileId,
        opusPath: path,
        manifestBytes: entry.payloadBytes,
        deviceId: 'A',
      );

      await c.completeOfflineDeleteClaimsForTesting({fileId});

      expect(c.offlineDeleteClaimCount, 0);
      expect(c.pendingDeviceDeleteCount, 0);
      expect(ble.deleteFrames, isEmpty);
    });

    test('a pending delete is never sent to another recorder', () async {
      final ble = _FakeBle();
      final c = _controller(ble, deleteFlushDelay: const Duration(seconds: 30));
      final fileId = _newFileId();
      c.activeDevice = _device('A');

      await _beginTake(c, ble, fileId: fileId);
      await _finishTake(c, ble);
      await _until(
        () => c.pendingDeviceDeleteCount == 1,
        reason: 'the held candidate is owned by device A',
      );

      // Device B reports the same id with a matching manifest. Without the
      // candidate's device binding the flush would delete B's file.
      c.activeDevice = _device('B');
      c.files = [_entry(fileId, frames: 3)];
      await c.retryPendingDeviceDeletes();
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(c.pendingDeviceDeleteCount, 0);
      expect(ble.deleteFrames, isEmpty);
    });
  });

  group('finalize-tail claim when auto transfer is switched off mid-pass', () {
    test('the cancelled normal pass hands off to a claim-only retry', () async {
      final ble = _FakeBle();
      final pull = _FakeBlePull();
      final firstPull = Completer<void>();
      var pulls = 0;
      pull.handler = (file) async {
        pulls++;
        if (pulls == 1) {
          await firstPull.future;
          throw const BleFilePullCancelled();
        }
        final path = await _exportPath(file.fileId);
        await File(path)
            .writeAsBytes(List<int>.filled(file.payloadBytes, 0x55));
        return path;
      };
      final c = _controller(
        ble,
        pull: pull,
        deleteFlushDelay: const Duration(seconds: 30),
      );
      c.activeDevice = _device('A');
      final fileId = _newFileId();

      await _beginTake(c, ble, fileId: fileId, sequences: const [0, 1, 2]);
      await _finishTake(c, ble);
      expect(c.pendingDeviceDeleteCount, 1);

      // Automatic transfer is on, so the claim is picked up by a normal batch
      // pass. Hold it inside the pull while the setting is turned off.
      _deviceLists(ble, [_entry(fileId, frames: 15)]);
      c.files = [_entry(fileId, frames: 15)];
      await c.retryPendingDeviceDeletes();
      expect(c.offlineDeleteClaimCount, 1);
      await _until(
        () => pull.requestedIds.length == 1 && c.autoTransferActive,
        reason: 'the normal pass started its pull',
      );

      c.setAutoRealtime(false);
      firstPull.complete();
      await _until(
        () => pull.requestedIds.length == 2,
        reason: 'the cancelled pass reschedules the claim-only pull',
      );
      await _until(
        () => c.offlineDeleteClaimCount == 0 && c.pendingDeviceDeleteCount == 1,
        reason: 'the claim-only pass completes the claim',
      );
      expect(pull.requestedIds, [fileId, fileId]);

      await c.retryPendingDeviceDeletes();
      await _until(
        () => ble.deleteCount(fileId) == 1,
        reason: 'the verified copy is deleted',
      );
    });
  });

  // ── A quick stop→start must not lose the old take's delete intent ──
  group('quick stop→start', () {
    // A quick stop→start resets the take session (`_resetDeviceDeleteSession`)
    // before `01`. The finalize-tail claim of the finished take is *not* take
    // state: it pins device, token, exact path and manifest bytes, so it must
    // survive the reset and still delete the old device file once its exact
    // local copy lands.
    test(
      'a claim kept across a quick start still deletes the old file',
      () async {
        final ble = _FakeBle();
        final c = _controller(
          ble,
          deleteFlushDelay: const Duration(seconds: 30),
        );
        final oldId = _newFileId();
        final newId = _newFileId();
        final path = await _exportPath(oldId);
        final entry = _entry(oldId, frames: 15); // manifest with finalize tail

        // The finished take left a 3-frame mirror; its claim pins the exact
        // 15-frame manifest the background pull still owes. The mirror is on
        // disk and catalogued exactly like the finished take left it (the
        // second take's own registration rebuilds the path index below, so a
        // hand-seeded map entry would not survive it).
        Directory(p.dirname(path)).createSync(recursive: true);
        await File(path).writeAsBytes(List<int>.filled(3 * 160, 0x55));
        _deviceLists(ble, [entry]);
        c.files = [entry];
        await c.refreshLocalFiles();
        expect(c.localPathsByFileId[oldId], path);
        c.seedOfflineDeleteClaimForTesting(
          fileId: oldId,
          opusPath: path,
          manifestBytes: entry.payloadBytes,
        );

        // Quick start: status 0 has arrived, the 1A0A confirmation of the old
        // delete is still outstanding, the user starts the next take.
        ble.deviceInfoRecording = false;
        expect(await c.startRecord(), isTrue, reason: 'the quick start runs');
        expect(
          c.offlineDeleteClaimCount,
          1,
          reason: 'a new take must not retire the finalize-tail claim',
        );
        expect(c.pendingDeviceDeleteCount, 0);

        ble.emitRecordStatus(newId);
        await _until(
          () => c.realtimeState.active && c.realtimeState.fileId == newId,
          reason: 'the new take streams its own file',
        );
        await _feed(c, ble, const [0, 1, 2]);
        expect(
          ble.deleteCount(oldId),
          0,
          reason: 'no delete may leave while the new take is live',
        );

        // The new take ends; only its own manifest is still missing.
        await _finishTake(c, ble);

        // The delayed completion lands: the pull replaces the mirror with the
        // exact manifest copy and the claim becomes a delete candidate.
        await File(path).writeAsBytes(List<int>.filled(entry.payloadBytes, 0x55));
        await c.completeOfflineDeleteClaimsForTesting({oldId});

        expect(c.offlineDeleteClaimCount, 0);
        expect(
          c.pendingDeviceDeleteIds,
          containsAll(<int>[oldId, newId]),
          reason: 'the old claim is a candidate next to the new take',
        );

        await c.retryPendingDeviceDeletes();
        await _until(
          () => ble.deleteCount(oldId) == 1,
          reason: 'the old device file is deleted per policy',
        );
        expect(
          c.pendingDeviceDeleteIds,
          [newId],
          reason: 'the new take only holds for its own manifest',
        );
        expect(ble.deleteCount(newId), 0);
        expect(
          c.deviceDeleteStatusForFileId(oldId)?.stage,
          DeviceDeleteStage.deleted,
        );
      },
    );

    test(
      'a delayed 1A0A done after a queued quick start still deletes the old file',
      () async {
        final ble = _FakeBle();
        final c = _controller(ble);
        final oldId = _newFileId();
        final newId = _newFileId();

        await _beginTake(c, ble, fileId: oldId, sequences: const [0, 1, 2]);
        _deviceLists(ble, [_entry(oldId, frames: 3)]);
        c.files = [_entry(oldId, frames: 3)];
        await c.stopRecord();
        ble.emitStatus(0);
        await _until(() => !c.recording, reason: 'status 0 arrived');
        expect(
          c.realtimeState.active,
          isTrue,
          reason: 'the transport is still open: 1A0A done is outstanding',
        );

        // Quick start pressed into the finalize window: the 01 is queued
        // behind the old transport instead of being refused.
        ble.deviceInfoRecording = false;
        expect(await c.startRecord(), isTrue, reason: 'the quick start queues');
        expect(c.startQueued, isTrue, reason: '01 is deferred behind the take');

        // The delayed 1A0A done finally arrives. The already-armed delete pass
        // must decide before the queued start resets the session.
        ble.emitFileDone();
        await _until(
          () => ble.deleteCount(oldId) == 1,
          reason: 'the old file is deleted per policy',
        );
        await _until(
          () => ble.startCalls == 2,
          reason: 'the queued start still sends its own 01',
        );

        // The new take streams and ends; its file is a separate decision.
        ble.emitRecordStatus(newId);
        await _until(
          () => c.realtimeState.active && c.realtimeState.fileId == newId,
          reason: 'the new take is live',
        );
        await _feed(c, ble, const [0, 1, 2]);
        await _finishTake(c, ble);

        expect(
          ble.deleteCount(oldId),
          1,
          reason: 'exactly one delete for the old take',
        );
        expect(
          ble.deleteCount(newId),
          0,
          reason: 'the new take never rides the old delete intent',
        );
        expect(
          c.pendingDeviceDeleteIds,
          [newId],
          reason: 'the new take holds for its own missing manifest',
        );
      },
    );

    test(
      'a claim whose exact local copy vanished is retired, never deleted',
      () async {
        final ble = _FakeBle();
        final c = _controller(
          ble,
          deleteFlushDelay: const Duration(seconds: 30),
        );
        final fileId = _newFileId();
        final path = await _exportPath(fileId);
        final entry = _entry(fileId, frames: 15);
        Directory(p.dirname(path)).createSync(recursive: true);
        await File(path).writeAsBytes(List<int>.filled(entry.payloadBytes, 0x55));
        c.files = [entry];
        c.localPathsByFileId[fileId] = path;
        c.seedOfflineDeleteClaimForTesting(
          fileId: fileId,
          opusPath: path,
          manifestBytes: entry.payloadBytes,
        );

        // The quick start keeps the claim…
        ble.deviceInfoRecording = false;
        expect(await c.startRecord(), isTrue);
        expect(c.offlineDeleteClaimCount, 1);

        // …but its exact local copy disappears (user delete, same-id reuse
        // quarantine, a conversion that consumed it) before the tail lands.
        File(path).deleteSync();

        // A later pass reports the id as transferred-complete; the claim's own
        // copy is gone and can never be re-proven, so the intent retires.
        await c.completeOfflineDeleteClaimsForTesting({fileId});

        expect(
          c.offlineDeleteClaimCount,
          0,
          reason: 'a claim without its exact copy must retire, not park',
        );
        expect(c.pendingDeviceDeleteCount, 0);
        final status = c.deviceDeleteStatusForFileId(fileId);
        expect(status, isNotNull);
        expect(status!.stage, DeviceDeleteStage.kept);
        expect(status.reason, DeviceDeleteReason.localIncomplete);
        expect(status.localCopyConfirmed, isFalse);
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(
          ble.deleteFrames,
          isEmpty,
          reason: 'the device file must stay without a local copy',
        );
      },
    );

    test(
      'a manifest that grew after a quick start drops the claim (device-key take)',
      () async {
        final ble = _FakeBle();
        final c = _controller(
          ble,
          deleteFlushDelay: const Duration(seconds: 30),
        );
        final fileId = _newFileId();
        final path = await _exportPath(fileId);
        final finalized = _entry(fileId, frames: 3);
        Directory(p.dirname(path)).createSync(recursive: true);
        await File(path).writeAsBytes(List<int>.filled(finalized.payloadBytes, 0x55));
        c.files = [finalized];
        c.localPathsByFileId[fileId] = path;
        c.seedOfflineDeleteClaimForTesting(
          fileId: fileId,
          opusPath: path,
          manifestBytes: finalized.payloadBytes,
        );

        ble.deviceInfoRecording = false;
        expect(await c.startRecord(), isTrue);
        expect(c.offlineDeleteClaimCount, 1);

        // Between the stop and the tail pull, a device-key take resumed the
        // same file id and the manifest grew past the pinned byte count.
        final grown = _entry(fileId, frames: 4);
        c.files = [grown];

        await c.completeOfflineDeleteClaimsForTesting({fileId});

        expect(c.offlineDeleteClaimCount, 0);
        expect(c.pendingDeviceDeleteCount, 0);
        final status = c.deviceDeleteStatusForFileId(fileId);
        expect(status, isNotNull);
        expect(status!.stage, DeviceDeleteStage.kept);
        expect(status.reason, DeviceDeleteReason.manifestStale);
        expect(status.localCopyConfirmed, isTrue);
        expect(
          File(path).lengthSync(),
          finalized.payloadBytes,
          reason: 'the stale local mirror is left untouched',
        );
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(
          ble.deleteFrames,
          isEmpty,
          reason: 'the device-key take on the reused id must stay',
        );
      },
    );

    test(
      'a device-key takeover cancels the queued start and keeps every file',
      () async {
        final ble = _FakeBle();
        final c = _controller(ble);
        final appId = _newFileId();
        final deviceKeyId = _newFileId();

        await _beginTake(c, ble, fileId: appId, sequences: const [0, 1, 2]);
        c.files = [_entry(appId, frames: 3)];
        await c.stopRecord();
        ble.emitStatus(0);
        await _until(() => !c.recording, reason: 'status 0 arrived');

        // The quick start queues behind the still-open transport…
        ble.deviceInfoRecording = false;
        expect(await c.startRecord(), isTrue, reason: 'the start queues');
        expect(c.startQueued, isTrue);

        // …but before its 1A0A, the device key reopens recording on a new
        // file. A take that is already open supersedes the queued 01: nothing
        // may be started on top of it. The App stream finalizes with
        // `switch`, never `done`, so no delete candidate can appear either.
        ble.emitRecordStatus(deviceKeyId);
        await _until(
          () => c.realtimeState.active && c.realtimeState.fileId == deviceKeyId,
          reason: 'the device-key stream took the transport',
        );
        expect(
          c.startQueued,
          isFalse,
          reason: 'the open device-key take cancels the deferred 01',
        );
        await _feed(c, ble, const [0, 1, 2]);
        c.files = [_entry(appId, frames: 3), _entry(deviceKeyId, frames: 3)];
        await _finishTake(c, ble, appStop: false);
        await Future<void>.delayed(const Duration(milliseconds: 250));

        expect(
          ble.startCalls,
          1,
          reason: 'no 01 may be sent on top of the device-key take',
        );
        expect(
          ble.deleteFrames,
          isEmpty,
          reason: 'neither the App file nor the device-key file may be deleted',
        );
        expect(ble.deleteCount(appId), 0);
        expect(ble.deleteCount(deviceKeyId), 0);
        expect(c.pendingDeviceDeleteCount, 0);
        expect(
          c.realtimeState.active,
          isFalse,
          reason: 'nothing is left streaming before dispose',
        );
      },
    );
  });

  // ── Take identity: a reused id must never inherit an old intent ──

  test('a held candidate for a reused id is retired by the new take',
      () async {
    final ble = _FakeBle();
    final store = await _takeIdentityStoreForTest();
    final c = _controller(
      ble,
      preStartWait: const Duration(milliseconds: 50),
      takeIdentityStore: store,
    );
    final fileId = _newFileId();

    // Take 1 leaves a *held* candidate (no manifest yet).
    await _beginTake(c, ble, fileId: fileId, sequences: const [0, 1]);
    c.files = const [];
    await _finishTake(c, ble, waitForNextTake: true);
    await _until(
      () => c.pendingDeviceDeleteCount == 1,
      reason: 'the first take holds its delete candidate',
    );
    expect(ble.deleteFrames, isEmpty);

    // The device reuses the same id for a new App take. The old intent has no
    // proof that the id still names the old bytes.
    ble.deviceInfoRecording = false;
    expect(await c.startRecord(), isTrue);
    await _until(
      () => c.pendingDeviceDeleteCount == 0,
      reason: 'the new take retires the unwritten candidate',
    );
    expect(
      c.deviceDeleteStatusForFileId(fileId)?.reason,
      DeviceDeleteReason.supersededByNewTake,
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(
      ble.deleteFrames,
      isEmpty,
      reason: 'the retired intent never writes 1A/10',
    );

    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      reason: 'the new take streams the reused id',
    );
    expect(
      c.realtimeState.resumedSession,
      isFalse,
      reason: 'a finalized take is never appended',
    );
    expect(_quarantinedFiles(fileId), hasLength(1));

    // The new take's own complete copy may be deleted, exactly once.
    await _feed(c, ble, const [0]);
    await _until(() => c.realtimeState.bytesReceived == 160);
    _deviceLists(ble, [_entry(fileId, frames: 1)]);
    c.files = [_entry(fileId, frames: 1)];
    await _finishTake(c, ble);
    await _until(
      () => ble.deleteCount(fileId) == 1 && c.pendingDeviceDeleteCount == 0,
      reason: 'only the new take deletes its own device file',
    );
    expect(ble.deleteCount(fileId), 1);
  });

  test('a real stop then a new take on the same file id keeps the old bytes',
      () async {
    final ble = _FakeBle();
    final store = await _takeIdentityStoreForTest();
    final c = _controller(
      ble,
      takeIdentityStore: store,
      preStartWait: const Duration(milliseconds: 50),
    );
    final fileId = _newFileId();
    final localPath = await _exportPath(fileId);

    // Take A is a real App take. Auto-delete is off so its local copy survives
    // for the reuse check below.
    c.setAutoDeleteDeviceRecordings(false);
    await _beginTake(c, ble, fileId: fileId, sequences: const [0, 1]);
    // `bytesReceived == 320` only promises the in-memory counter; the export
    // sink flushes to disk asynchronously. Wait for the bytes to land instead
    // of sampling the file in the same turn (this raced the second slice's
    // write and read 160 intermittently).
    await _until(
      () => File(localPath).lengthSync() == 320,
      reason: 'take A slices land on disk',
    );
    await _finishTake(c, ble, waitForNextTake: true);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty, reason: 'auto-delete is off for take A');
    final tokenA = store.takes
        .singleWhere(
          (take) =>
              take.token > 0 &&
              take.fileId == fileId &&
              take.phase == TakePhase.finalized,
        )
        .token;
    expect(store.identityForToken(tokenA)!.phase, TakePhase.finalized);

    // The device reuses the same id for a new App take. The finished identity
    // is terminal: the new take must open fresh (quarantine A's local bytes)
    // and its own done may delete only its own device file.
    c.setAutoDeleteDeviceRecordings(true);
    ble.deviceInfoRecording = false;
    expect(await c.startRecord(), isTrue);
    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      reason: 'the new take is live on the reused id',
    );
    expect(c.realtimeState.resumedSession, isFalse,
        reason: 'a finalized take is never appended');
    expect(c.realtimeState.bytesReceived, 0);
    final quarantined = _quarantinedFiles(fileId);
    expect(quarantined, hasLength(1));
    expect(quarantined.single.lengthSync(), 320);
    expect(File(localPath).lengthSync(), 0);
    final tokenB = c.realtimeState.takeToken!;
    expect(tokenB, isNot(tokenA));
    expect(store.identityForToken(tokenB)!.fileId, fileId);
    expect(
      store.identityForToken(tokenA)!.phase,
      TakePhase.finalized,
      reason: 'the old token stays terminal',
    );

    await _feed(c, ble, const [0, 1]);
    await _until(() => c.realtimeState.bytesReceived == 320);
    _deviceLists(ble, [_entry(fileId, frames: 2)]);
    c.files = [_entry(fileId, frames: 2)];
    await _finishTake(c, ble);

    await _until(
      () => ble.deleteCount(fileId) == 1 && c.pendingDeviceDeleteCount == 0,
      reason: 'only the new take deletes its own device file',
    );
    expect(ble.deleteCount(fileId), 1);
    expect(
      quarantined.single.lengthSync(),
      320,
      reason: 'take A bytes stay preserved in quarantine',
    );
    expect(File(localPath).lengthSync(), 320);
    expect(store.identityForToken(tokenB)!.phase, TakePhase.finalized);
  });

  test('a fresh reuse stops loaded playback before it quarantines the file',
      () async {    final ble = _FakeBle();
    final store = await _takeIdentityStoreForTest();
    final c = _controller(
      ble,
      preStartWait: const Duration(milliseconds: 50),
      takeIdentityStore: store,
    );
    final fileId = _newFileId();
    final path = await _exportPath(fileId);

    await _beginTake(c, ble, fileId: fileId, sequences: const [0]);
    c.files = const [];
    await _finishTake(c, ble, waitForNextTake: true);
    await _until(
      () => File(path).existsSync() && File(path).lengthSync() == 160,
      reason: 'the first take kept its local copy',
    );

    // The user is playing that recording when the device reuses the id.
    c.playingPath = path;
    c.playingFileId = fileId;
    c.isPlaying = true;

    var playbackCleared = false;
    var quarantineSeen = false;
    var clearedBeforeQuarantine = false;
    void listener() {
      if (!playbackCleared && c.playingFileId == null) {
        playbackCleared = true;
        if (!quarantineSeen) clearedBeforeQuarantine = true;
      }
      if (c.realtimeState.quarantinedPath != null) quarantineSeen = true;
    }

    c.addListener(listener);
    addTearDown(() => c.removeListener(listener));

    // A new take reuses the id; the fresh open must release the player before
    // it moves the file.
    ble.deviceInfoRecording = false;
    expect(await c.startRecord(), isTrue, reason: 'second App start');
    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      reason: 'the new take streams the reused id',
    );
    await _feed(c, ble, const [0]);
    await _until(() => c.realtimeState.bytesReceived == 160);
    await _until(
      () => c.realtimeState.quarantinedPath != null,
      reason: 'the old export is quarantined',
    );

    expect(playbackCleared, isTrue);
    expect(
      clearedBeforeQuarantine,
      isTrue,
      reason: 'stopPlayback runs before the fresh open touches the path',
    );
    expect(c.playingFileId, isNull);
    expect(c.playingPath, isNull);
    expect(c.isPlaying, isFalse);
    expect(_quarantinedFiles(fileId), hasLength(1));
  });

  test('a non-ok Opus sample probe keeps the device file before any delete',
      () async {
    for (final verdict in const [
      OpusSampleVerdict.undecodable,
      OpusSampleVerdict.unavailable,
      OpusSampleVerdict.fullScaleNoise,
      OpusSampleVerdict.ioError,
    ]) {
      final ble = _FakeBle();
      final fileId = _newFileId();
      var probeCalls = 0;
      final c = _controller(
        ble,
        deleteFlushDelay: const Duration(milliseconds: 20),
        opusProbe: (path) async {
          probeCalls++;
          return verdict;
        },
      );
      await _beginTake(c, ble, fileId: fileId, sequences: const [0, 1, 2]);
      final localPath = await _exportPath(fileId);
      _deviceLists(ble, [_entry(fileId, frames: 3)]);
      c.files = [_entry(fileId, frames: 3)];
      await _finishTake(c, ble);

      await _until(
        () {
          final status = c.deviceDeleteStatusForFileId(fileId);
          return status != null &&
              (status.stage == DeviceDeleteStage.kept ||
                  status.stage == DeviceDeleteStage.deleted);
        },
        timeout: const Duration(seconds: 3),
        reason: 'settled status for $verdict',
      );
      final status = c.deviceDeleteStatusForFileId(fileId)!;
      expect(status.stage, DeviceDeleteStage.kept, reason: '$verdict');
      expect(status.reason, DeviceDeleteReason.localIncomplete,
          reason: '$verdict');
      expect(status.localCopyConfirmed, isFalse, reason: '$verdict');
      expect(probeCalls, 1, reason: '$verdict');
      expect(c.pendingDeviceDeleteCount, 0, reason: '$verdict');
      expect(ble.deleteFrames, isEmpty, reason: '$verdict');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(ble.deleteFrames, isEmpty, reason: 'no retry after $verdict');
      expect(File(localPath).existsSync(), isTrue);
    }
  });

  test('a failed sample probe does not consume the retry ladder and the next '
      'start still works', () async {
    final ble = _FakeBle();
    final fileId = _newFileId();
    var probeCalls = 0;
    final c = _controller(
      ble,
      deleteFlushDelay: const Duration(milliseconds: 20),
      opusProbe: (path) async {
        probeCalls++;
        return OpusSampleVerdict.undecodable;
      },
    );
    await _beginTake(c, ble, fileId: fileId, sequences: const [0, 1, 2]);
    _deviceLists(ble, [_entry(fileId, frames: 3)]);
    c.files = [_entry(fileId, frames: 3)];
    await _finishTake(c, ble, waitForNextTake: true);

    await _until(
      () {
        final stage = c.deviceDeleteStatusForFileId(fileId)?.stage;
        return stage == DeviceDeleteStage.kept ||
            stage == DeviceDeleteStage.deleted;
      },
      timeout: const Duration(seconds: 3),
      reason: 'probe failure retires the candidate',
    );
    expect(
      c.deviceDeleteStatusForFileId(fileId)?.stage,
      DeviceDeleteStage.kept,
    );
    expect(c.pendingDeviceDeleteCount, 0);
    expect(probeCalls, 1);
    expect(c.blocksNewTake, isFalse);
    ble.deviceInfoRecording = false;
    expect(await c.startRecord(), isTrue,
        reason: 'the failed probe must not gate the next take');
    await c.forceDisconnect();
  });
}

// ── helpers ──────────────────────────────────────────────────────────────

/// Default probe stub for these byte-level suites (see [_controller]).
Future<OpusSampleVerdict> _probeOk(String path) async => OpusSampleVerdict.ok;

final List<int> _usedFileIds = [];
int _fileIdCounter = 0;

/// A fileId well after "now" so the §2.3 timestamp gate passes.
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  final id = seconds + 1000 + _fileIdCounter++;
  _usedFileIds.add(id);
  return id;
}

/// Fixed local clock for tests that need the App take token.
final DateTime _fixedNow = DateTime.now();

/// Take token minted by the fake's [starts]-th written `0x18/82 01`.
///
/// Only valid on a fresh controller that has not resumed (a resume writes the
/// same frame but does not mint a new token).
int _takeTokenFor(_FakeBle ble) =>
    _fixedNow.millisecondsSinceEpoch + ble.startCalls - 1;

/// Files the stream moved for [fileId] after a fresh open.
List<File> _quarantinedFiles(int fileId) {
  final dir = Directory(p.join(_testRoot.exportsDir.path, '.quarantine'));
  if (!dir.existsSync()) return const [];
  return dir
      .listSync()
      .whereType<File>()
      .where((file) {
        final name = p.basename(file.path);
        return name.startsWith('$fileId.quarantined-') &&
            !name.endsWith('.key.json');
      })
      .toList();
}

OfflineFileEntry _entry(int fileId, {required int frames}) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

/// Makes the fake device list exactly [entries] in the inventories the
/// controller requests.
///
/// An automatic delete only trusts a requested generation that started after
/// the take's `done`; a row a test assigns to `c.files` directly is UI state
/// and never delete evidence. Tests keep that assignment for the state it
/// describes and use this helper for the device side of the same inventory.
void _deviceLists(_FakeBle ble, List<OfflineFileEntry> entries) {
  ble.listResponse = {
    for (final entry in entries) entry.fileId: entry.sizeBytes,
  };
}

ScannedDevice _device(String id) =>
    ScannedDevice(id: id, name: 'Recorder $id', rssi: -50);

RecorderController _controller(
  _FakeBle ble, {
  Duration deleteFlushDelay = const Duration(milliseconds: 20),
  List<Duration> retryDelays = const [
    Duration(milliseconds: 60),
    Duration(milliseconds: 60),
    Duration(milliseconds: 60),
    Duration(milliseconds: 60),
  ],
  DateTime Function()? clock,
  BleFilePull? pull,
  Duration preStartWait = const Duration(milliseconds: 1500),
  TakeIdentityStore? takeIdentityStore,
  Future<OpusSampleVerdict> Function(String path)? opusProbe,
}) {
  final controller = RecorderController(
    loadPersistedState: false,
    ble: ble,
    blePull: pull,
    takeIdentityStore: takeIdentityStore,
    // The host test runner has no libopus, so the production probe would
    // answer `unavailable` and fail every destructive path closed. These
    // suites are about the byte/duration rule (and the claim bookkeeping), not
    // about decoding, so the probe defaults to `ok` and only the explicit
    // negative tests below inject another verdict. This path itself is covered by
    // `opus_integrity_gate_test.dart` with a counting decoder seam.
    opusSampleProbe: opusProbe ?? _probeOk,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeletePreStartWait: preStartWait,
    deviceDeleteFlushDelay: deleteFlushDelay,
    deviceDeleteRetryDelays: retryDelays,
    // The delete is confirmed by a fresh inventory generation. Keep the
    // confirmation quiet window short; unanswered autoRealtime list runs time
    // out quickly and (being incomplete) never publish over `files`.
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    fileListRunTimeout: const Duration(milliseconds: 100),
    clock: clock,
  );
  // Skip the ECDH handshake: no device answers in these tests.
  controller.encryptReady = true;
  controller.connected = true;
  addTearDown(controller.dispose);
  return controller;
}

/// A real journal on a private temp file, for the take-identity tests.
Future<TakeIdentityStore> _takeIdentityStoreForTest() async {
  final dir = await Directory.systemTemp.createTemp('anker_auto_delete_identity_');
  final store = TakeIdentityStore(
    debugFile: File(p.join(dir.path, 'take_identity.json')),
  );
  await store.load();
  addTearDown(() async {
    await store.close();
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });
  return store;
}

/// App start (probe answers `false`) + 1A06 + N synthetic Opus slices.
Future<void> _beginTake(
  RecorderController c,
  _FakeBle ble, {
  required int fileId,
  List<int> sequences = const [0, 1, 2],
  int expectedBytes = -1,
  int expectedTotalBytes = -1,
}) async {
  ble.deviceInfoRecording = false;
  await c.startRecord();
  expect(ble.startCalls, 1, reason: 'App start is sent after a clean probe');
  ble.emitRecordStatus(fileId);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    reason: 'realtime stream for $fileId',
  );
  await _feed(c, ble, sequences);
  final total = expectedTotalBytes >= 0
      ? expectedTotalBytes
      : (expectedBytes >= 0 ? expectedBytes : sequences.length * 160);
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

/// App stop (`0x82 00`) → status 0 → 1A0A `done` final.
///
/// [waitForNextTake] additionally waits for the async WAV conversion and every
/// other finalizing marker to settle. Use it in tests that start a new take
/// immediately: `startRecord()` is gated on `blocksNewTake`, and the realtime
/// final alone does not mean the save step is done. It is opt-in because an
/// unrelated legacy path (a rejected first live file keeps the session bound
/// to the stale id) can leave `finalizing` set without affecting deletes;
/// waiting there would only mask that separate issue.
Future<void> _finishTake(
  RecorderController c,
  _FakeBle ble, {
  bool appStop = true,
  bool waitForNextTake = false,
}) async {
  if (appStop) await c.stopRecord();
  ble.emitStatus(0);
  await _until(() => !c.recording, reason: 'device confirmed stop');
  ble.emitFileDone();
  await _until(
    () => !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
    reason: 'realtime done final',
  );
  if (waitForNextTake) {
    await _until(
      () => !c.blocksNewTake,
      reason: 'finalize settled before the next take',
    );
  }
}

/// A take that was kept (device-key stop, pause, interruption) must never
/// be replayed as a delete intent by a later App start.
///
/// The manifest installed after the start would satisfy every byte check if a
/// candidate existed, so only the absence of a candidate keeps the file. This
/// guards the pre-start drain/retirement path against inventing an intent from
/// take history.
Future<void> _expectNextStartKeepsFile(
  RecorderController c,
  _FakeBle ble,
  int fileId,
) async {
  await _until(
    () => !c.blocksNewTake,
    reason: 'finalize settled before the next start',
  );
  ble.deviceInfoRecording = false;
  ble.writes.clear();
  expect(await c.startRecord(), isTrue, reason: 'the next start is sent');
  c.files = [_entry(fileId, frames: 3)];
  await Future<void>.delayed(const Duration(milliseconds: 150));
  expect(
    ble.deleteFrames,
    isEmpty,
    reason: 'a kept take is never retroactively deleted by a later start',
  );
  expect(ble.deleteCount(fileId), 0);
  expect(c.pendingDeviceDeleteCount, 0);
  // Leave the controller idle so dispose never races a live take.
  await c.stopRecord();
  ble.emitStatus(0);
  await _until(() => !c.recording, reason: 'second take stopped');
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

Future<Directory> _exportsDir() async => _testRoot.exportsDir;

Future<String> _exportPath(int fileId) async => _testRoot.exportPath(fileId);

Future<File> _settingsFile() async {
  final override = AppSettingsStore.debugFileOverride;
  if (override != null) return override;
  return _testRoot.settingsFile;
}

bool _isGetInfo(List<int> frame) =>
    _sameFrame(frame, DeviceCommands.getDeviceInfo());

bool _sameFrame(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Minimal BleService stand-in: records writes and lets tests inject packets.
class _FakeBle extends FakeBleServiceBase {
  final List<List<int>> writes = [];

  /// `null` means "never answer getDeviceInfo" (probe timeout).
  bool? deviceInfoRecording = false;

  /// Opt-in answer for an ordinary `1B/0E` inventory request (fileId → list
  /// units). Existing tests leave this null so their list requests time out
  /// instead of publishing over the manifest they set explicitly.
  Map<int, int>? listResponse;

  /// Ids this fake device keeps after a `1A/10` write even though it ACKs the
  /// command. The confirmation inventory still lists them, so the delete can
  /// never be confirmed (models a firmware that refuses silently).
  final Set<int> keptOnDelete = {};

  /// Ids whose `1A/10` ACK carries the refusal payload (`FF`).
  final Set<int> rejectDeleteAckIds = {};

  /// Ids a previous delete write left in the device inventory.
  final Set<int> _survivorsAfterDelete = {};

  /// Set once a `1A/10` delete has reached this fake. Only then do list
  /// requests get an answer: the auto-delete confirmation list is the first
  /// inventory that is allowed to prove the id is gone.
  bool _deleteSeen = false;
  Uint8List? _ecdhSessionKey;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    if (frame.length >= 9 + 65 &&
        frame[5] == RxCmd.encryptType &&
        frame[6] == RxCmd.encryptHandshakeId) {
      final appPublicKey = Uint8List.fromList(frame.sublist(9, 74));
      final device = DeviceCrypto();
      final devicePublicKey = device.ensureKeyPair();
      final shared = device.computeEcdhShared(appPublicKey) ?? Uint8List(32);
      _ecdhSessionKey = DeviceCrypto.hkdfSha256(
        ikm: shared,
        salt: Uint8List.fromList(const [1, 2, 3]),
        info: Uint8List.fromList(const [1, 2, 3]),
        length: 32,
      );
      final raw = Uint8List(106);
      raw.setRange(9, 74, devicePublicKey);
      raw.setRange(74, 106, shared);
      Timer.run(() {
        if (packetController.isClosed) return;
        packetController.add(
          DecodedPacket(
            raw: raw,
            statusByte: 1,
            cmdType: RxCmd.encryptType,
            cmdId: RxCmd.encryptHandshakeId,
            payload: shared,
          ),
        );
      });
      return;
    }
    if (_sameFrame(frame, DeviceCommands.getDeviceInfo())) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        // The controller arms the start probe only after this write completes;
        // a microtask would land before the probe exists and be dropped.
        Timer.run(() => emitDeviceInfo(recording));
      }
      return;
    }
    // Auto-delete is two-phase: ACK `1A/10`, then the next fresh `1B/0E`
    // generation must omit the id. Earlier (autoRealtime) inventory requests
    // stay unanswered and time out without publishing, so they cannot wipe
    // the manifest each test sets explicitly.
    if (frame.length >= 13 && frame[5] == 0x1A && frame[6] == 0x10) {
      _deleteSeen = true;
      final id = readU32Le(Uint8List.fromList(frame), 9);
      if (keptOnDelete.contains(id)) _survivorsAfterDelete.add(id);
      final rejected = rejectDeleteAckIds.contains(id);
      Timer.run(() => emitDeleteAck(rejected: rejected));
      return;
    }
    if (frame.length >= 7 && frame[5] == 0x1B && frame[6] == 0x0E) {
      if (_deleteSeen) {
        Timer.run(
          () => emitListPage({
            1: 20,
            for (final id in _survivorsAfterDelete) id: 20,
          }),
        );
      } else {
        final response = listResponse;
        if (response != null) {
          Timer.run(() => emitListPage(response));
        }
      }
    }
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }

  int get startCalls => _count(DeviceCommands.startRecord());

  List<List<int>> get deleteFrames => writes
      .where(
        (frame) => frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x10,
      )
      .toList();

  int deleteCount(int fileId) => _count(DeviceCommands.deleteFile(fileId));

  int _count(List<int> frame) =>
      writes.where((written) => _sameFrame(written, frame)).length;

  void emitDeviceInfo(bool recording) {
    // The write replies are armed with `Timer.run`, so one can land after the
    // test's teardown closed the controller; a late reply to a dead link is
    // dropped (the real stack has no listener then either) instead of throwing
    // "Cannot add new events after calling close" into an unrelated test.
    if (packetController.isClosed) return;
    packetController.add(
      DecodedPacket(
        raw: _deviceInfoRaw(recording),
        statusByte: 1,
        cmdType: 0x01,
        cmdId: 0x01,
        payload: Uint8List(0),
      ),
    );
  }

  /// A short device_info-family frame (too small to carry the recording bit).
  void emitShortDeviceInfoAck() {
    packetController.add(
      DecodedPacket(
        raw: Uint8List(9),
        statusByte: 1,
        cmdType: 0x01,
        cmdId: 0x01,
        payload: Uint8List(0),
      ),
    );
  }

  void emitDeleteAck({bool rejected = false}) {
    // Armed with `Timer.run`; see emitDeviceInfo for the late-reply guard.
    if (packetController.isClosed) return;
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x10,
        // `DecodedPacket.isRejected` is the refusal signal (payload `FF`);
        // the status byte alone still reads success on the wire.
        payload: rejected ? Uint8List.fromList(const [0xFF]) : Uint8List(0),
      ),
    );
  }

  /// One complete 1B/0E inventory page. The confirmation generation answers
  /// with an unrelated entry so it is non-empty and omits the deleted id in a
  /// single generation.
  void emitListPage(Map<int, int> entries) {
    // Armed with `Timer.run`; see emitDeviceInfo for the late-reply guard.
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

  void emitRecordStatus(int fileId) {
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
  void emitSlice(int seq, {int fill = 0xbc}) {
    final raw = Uint8List(9 + 4 + 1 + 160);
    raw.setRange(9, 13, u32Le(seq));
    raw[13] = 0;
    for (var i = 14; i < raw.length; i++) {
      raw[i] = i == 14 ? fill : 0;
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

  void emitKeyedHead({
    required int fileId,
    required Uint8List fileKey,
    required Uint8List nonce,
    required Uint8List sessionNonce,
    int fileSize = 0,
  }) {
    final sessionKey = _ecdhSessionKey;
    if (sessionKey == null || sessionKey.length != 32) {
      throw StateError('ECDH handshake must complete before emitKeyedHead');
    }
    final material = Uint8List.fromList([
      ...utf8.encode(DeviceCrypto.fileKeyMagic),
      ...fileKey,
    ]);
    final wrapped = DeviceCrypto.aesCtrDecrypt(
      data: material,
      key: sessionKey,
      iv: sessionNonce,
    )!;
    final payload = Uint8List(87);
    payload.setRange(0, 4, u32Le(fileId));
    payload.setRange(4, 8, u32Le(fileSize));
    payload.setRange(8, 24, nonce);
    payload.setRange(24, 70, wrapped);
    payload.setRange(70, 86, sessionNonce);
    payload[86] = 0;
    final total = 10 + payload.length;
    final body = <int>[
      0x09,
      0xFF,
      0x00,
      0x00,
      0x01,
      RxCmd.transportType,
      RxCmd.fileHeadId,
      total & 0xFF,
      (total >> 8) & 0xFF,
      ...payload,
    ];
    final checksum = body.fold<int>(0, (sum, b) => (sum + b) & 0xFF);
    final raw = Uint8List.fromList([...body, checksum]);
    packetController.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: RxCmd.transportType,
        cmdId: RxCmd.fileHeadId,
        payload: payload,
      ),
    );
  }

  void emitEncryptedSlice(
    int seq, {
    required Uint8List fileKey,
    required Uint8List nonce,
    int fill = 0xbc,
  }) {
    final plain = Uint8List(160);
    plain[0] = fill;
    final cipher = AesCtrStreamDecrypt(
      fileKey: fileKey,
      nonce: nonce,
    ).decryptChunk(plain, seq)!;
    final raw = Uint8List(9 + 4 + 1 + 160);
    raw.setRange(9, 13, u32Le(seq));
    raw[13] = 0;
    raw.setRange(14, 174, cipher);
    packetController.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: RxCmd.transportType,
        cmdId: RxCmd.fileSliceId,
        payload: Uint8List(0),
      ),
    );
  }

  /// Full device-info frame with the recording bit at its Feishu offset.
  Uint8List _deviceInfoRaw(bool recording) {
    final raw = Uint8List(66);
    raw[9] = 0; // connect status
    raw[10] = 8; // battery bucket
    raw[11] = 1; // charging
    raw[59] = recording ? 1 : 0;
    return raw;
  }
}

/// Holds the `1A/10` write open so the menu-visible delete lock can be
/// observed before the device ACKs. [release] forwards the saved frame to the
/// base fake, which emits the ACK and lets the confirmation list run.
class _HangingDeleteBle extends _FakeBle {
  final List<List<int>> heldDeletes = [];

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (frame.length >= 13 && frame[5] == 0x1A && frame[6] == 0x10) {
      heldDeletes.add(List<int>.from(frame));
      return;
    }
    await super.writeCommand(frame);
  }

  Future<void> release() => super.writeCommand(heldDeletes.removeLast());
}

/// A controllable stand-in for the controller's [BleFilePull].
///
/// The wire-level pull is covered by `ble_pull_integrity_test.dart`; these
/// controller tests only need to know which ids the controller decided to pull
/// and to control success, a short result, or a failure without waiting for a
/// real transfer timeout.
class _FakeBlePull extends BleFilePull {
  _FakeBlePull()
    : super(
        packets: const Stream<DecodedPacket>.empty(),
        write: (_) async {},
        crypto: DeviceCrypto(),
      );

  final List<int> requestedIds = [];

  /// Overrides the default exact-length write. Throwing simulates a failed or
  /// timed-out pull; a shorter file simulates a pull that produced an unusable
  /// local copy.
  Future<String> Function(OfflineFileEntry file)? handler;

  @override
  Future<String> pullFile(
    OfflineFileEntry file, {
    Duration timeout = const Duration(seconds: 90),
    void Function(int received, int expected)? onProgress,
    void Function()? onTransportStart,
    bool Function()? stillValid,
  }) async {
    requestedIds.add(file.fileId);
    onTransportStart?.call();
    final custom = handler;
    if (custom != null) return custom(file);
    final path = await _exportPath(file.fileId);
    await File(path).writeAsBytes(List<int>.filled(file.payloadBytes, 0x55));
    onProgress?.call(file.payloadBytes, file.payloadBytes);
    return path;
  }
}
