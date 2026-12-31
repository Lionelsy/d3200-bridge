// Controller contract for the menu commands (spec :149-178).
//
// A minimal BleService stand-in records frames and injects packets; the real
// RealtimeBleStream is driven through 1A06/1A08 so the resume path sees the
// same state machine as on hardware. No device, socket or 17890 binding.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_wave.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/platform/app_shutdown.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';
import '../support/notification_isolation.dart';

/// Explicit per-file root for exports, settings fallbacks and realtime file
/// keys.
late AppTestRoot _testRoot;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installNotificationIsolation();
  });
  tearDown(clearNotificationIsolation);

  late Directory settingsDir;
  late File settingsFile;
  late Directory deviceDir;
  late File deviceFile;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_r2_');
    settingsDir = await Directory.systemTemp.createTemp('anker_r2_settings_');
    settingsFile = File(p.join(settingsDir.path, 'app_settings.json'));
    AppSettingsStore.debugFileOverride = settingsFile;
    deviceDir = await Directory.systemTemp.createTemp('anker_r2_device_');
    deviceFile = File(p.join(deviceDir.path, 'bound_device.json'));
    DeviceStore.debugFileOverride = deviceFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    DeviceStore.debugFileOverride = null;
    try {
      await settingsDir.delete(recursive: true);
    } catch (_) {}
    try {
      await deviceDir.delete(recursive: true);
    } catch (_) {}
    await removeAppTestRoot(_testRoot);
  });

  setUp(() async {
    if (await deviceFile.exists()) await deviceFile.delete();
  });

  tearDown(() async {
    for (final id in _usedFileIds) {
      final file = await _exportFile(id);
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
    await _removeKeyEntries();
    _usedFileIds.clear();
  });

  group('resumeRecord', () {
    test('sends one start, keeps the revision, clears paused', () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final fileId = _newFileId();
      await _beginPausedTake(c, ble, fileId);
      final revision = c.liveSessionRevision;

      ble.writes.clear();
      await c.resumeRecord();
      await pumpEventQueue();

      expect(_startRecordFrames(ble.writes), hasLength(1));
      expect(c.recording, isTrue);
      expect(c.recordingPaused, isFalse);
      expect(c.liveSessionRevision, revision);
      expect(c.statusMessage, anyOf('录音中', '实时传输：等待当前录音文件…'));
    });

    test('after a reconnect + drop resume is not a new take', () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final fileId = _newFileId();
      await _beginPausedTake(c, ble, fileId);
      final revision = c.liveSessionRevision;

      // The drop listener resets `_recordWireStatus` to 0 while the take on
      // the device stays open. Without `isResume` the resume below would call
      // `_beginNewLiveSession` and bump the revision.
      ble.emitConnection(false);
      await _until(() => !c.connected, reason: 'offline');
      ble.connectedFlag = true;
      ble.emitConnection(true);
      await _until(() => c.connected, reason: 'back online');
      expect(c.recordingPaused, isTrue, reason: 'paused survives the drop');

      ble.writes.clear();
      await c.resumeRecord();
      await pumpEventQueue();

      expect(_startRecordFrames(ble.writes), hasLength(1));
      expect(c.recording, isTrue);
      expect(c.recordingPaused, isFalse);
      expect(c.liveSessionRevision, revision);
    });

    test('a short pause re-arms the same live file over BLE', () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final fileId = _newFileId();
      // A real ECDH session + 1A07 head: `resumeCurrentFile` only re-arms an
      // encrypted live take (no key means the pause finalizes instead).
      final keyed = await _beginKeyedLiveTake(c, ble, fileId);
      expect(
        c.realtimeState.resumedSession,
        isFalse,
        reason: 'the first take opens its own fresh export',
      );
      expect(c.realtimeState.bytesReceived, 160);

      await c.pauseRecord();
      await _until(() => c.recordingPaused, reason: 'paused');
      final revision = c.liveSessionRevision;

      ble.writes.clear();
      await c.resumeRecord();
      await pumpEventQueue();

      final rearm = _transportFrames(ble.writes);
      expect(rearm, hasLength(1), reason: 'resume must re-arm the transfer');
      expect(
        _frameEquals(
          rearm.single,
          DeviceCommands.startTransportAudioFile(
            fileId: fileId,
            alreadyTransferred: 160,
            realtimeFlag: 1,
          ),
        ),
        isTrue,
        reason: 'must resume the same file at the live offset',
      );
      expect(c.recording, isTrue);
      expect(c.liveSessionRevision, revision);

      // The re-arm appends to the same export: a keyed seq 1 is accepted and
      // the file grows, not a second canonical file.
      ble.emitPacket(
        _encryptedSlice(
          1,
          _plainFrame(1),
          fileKey: keyed.fileKey,
          nonce: keyed.nonce,
        ),
      );
      await _until(
        () => c.realtimeState.bytesReceived == 320,
        reason: 'the re-armed stream appends seq 1',
      );
      final export = await _exportFile(fileId);
      await _until(
        () => export.existsSync() && export.lengthSync() == 320,
        reason: 'the same export grew to two frames',
      );

      // A true re-arm cancels the pause settle timer: silence for longer than
      // the 2 s window must not finalize a healthy live stream.
      await Future<void>.delayed(const Duration(milliseconds: 2300));
      expect(
        c.realtimeState.active,
        isTrue,
        reason: 'a short pause/resume must survive the 2 s idle window',
      );
      expect(c.realtimeState.finalizeReason, isNull);
    });

    test('a status-1 frame racing the resume does not start a new session', () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final fileId = _newFileId();
      await _beginPausedTake(c, ble, fileId);
      final revision = c.liveSessionRevision;

      // Same reconnect shape as above: the wire status is back to 0 while the
      // take stays open (paused) on the device.
      ble.emitConnection(false);
      await _until(() => !c.connected, reason: 'offline');
      ble.connectedFlag = true;
      ble.emitConnection(true);
      await _until(() => c.connected, reason: 'back online');

      // The device answers our own 0x18 01 with a status-1 frame while
      // `resumeRecord` is still awaiting the re-arm write. Before the take was
      // pinned, this looked like a brand-new take and bumped the revision.
      ble.emitStatusOneOnStartRecord = true;
      await c.resumeRecord();
      await pumpEventQueue();

      expect(c.recording, isTrue);
      expect(c.recordingPaused, isFalse);
      expect(
        c.liveSessionRevision,
        revision,
        reason: 'a status-1 ACK of our resume is not a new live session',
      );
    });

    test(
      'a failed live re-arm does not throw away the optimistic state',
      () async {
        final ble = _FakeBle();
        final c = _controller(ble);
        final fileId = _newFileId();
        await _beginKeyedLiveTake(c, ble, fileId);
        expect(c.realtimeState.resumedSession, isFalse);

        await c.pauseRecord();
        await _until(() => c.recordingPaused, reason: 'paused');

        // 0x18/0x82 01 still succeeds; only the re-arm write fails.
        ble.throwOnStartTransport = true;
        await c.resumeRecord();
        await pumpEventQueue();

        expect(c.recording, isTrue);
        expect(c.recordingPaused, isFalse);
        expect(c.errorMessage, isNull);
      },
    );

    test('a failed start command keeps the take paused', () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final fileId = _newFileId();
      await _beginPausedTake(c, ble, fileId);

      ble.throwOnStartRecord = true;
      await c.resumeRecord();

      expect(c.recording, isFalse);
      expect(c.recordingPaused, isTrue);
      expect(c.errorMessage, contains('写失败'));
    });

    test('not paused: message only, no frame', () async {
      final ble = _FakeBle();
      final c = _controller(ble);

      await c.resumeRecord();

      expect(ble.writes, isEmpty);
      expect(c.statusMessage, '当前没有暂停的录音');
      expect(c.recording, isFalse);
    });

    test('busy device: exact error, no frame, still paused', () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final fileId = _newFileId();
      await _beginPausedTake(c, ble, fileId);
      c.phase = AppPhase.busy;
      expect(c.blocksRecordingControl, isTrue);

      ble.writes.clear();
      await c.resumeRecord();

      expect(_startRecordFrames(ble.writes), isEmpty);
      expect(c.errorMessage, '设备正忙，请稍后再试');
      expect(c.recording, isFalse);
      expect(c.recordingPaused, isTrue);
    });
  });

  group('pauseRecord while idle', () {
    test('sends nothing and says there is no recording', () async {
      final ble = _FakeBle();
      final c = _controller(ble);

      await c.pauseRecord();
      expect(ble.writes, isEmpty);
      expect(c.statusMessage, '当前没有录音');

      // Already paused also reads as "no recording".
      final fileId = _newFileId();
      await _beginPausedTake(c, ble, fileId);
      ble.writes.clear();
      await c.pauseRecord();
      expect(ble.writes, isEmpty);
      expect(c.statusMessage, '当前没有录音');
    });
  });

  group('requestRecordingFromShortcut while paused', () {
    test('does not start a second take or scan', () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final fileId = _newFileId();
      await _beginPausedTake(c, ble, fileId);
      final revision = c.liveSessionRevision;
      final scans = ble.startScanCalls;

      ble.writes.clear();
      await c.requestRecordingFromShortcut();

      expect(_startRecordFrames(ble.writes), isEmpty);
      expect(ble.startScanCalls, scans);
      expect(c.recordingShortcutPending, isFalse);
      expect(c.liveSessionRevision, revision);
      expect(
        '${c.statusMessage} ${c.errorMessage}',
        contains('录音已暂停，请继续或结束当前录音'),
      );
    });

    test('a link drop keeps the paused take and blocks a new start', () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final fileId = _newFileId();
      await _beginPausedTake(c, ble, fileId);

      ble.emitConnection(false);
      await _until(() => !c.connected, reason: 'offline');

      // The device still owns the open take after the link drops. Reporting
      // "not paused" here would let the menu/shortcut start a second take.
      expect(c.recordingPaused, isTrue);
      final snapshot = MenuBarSnapshot.fromController(c);
      expect(snapshot.paused, isTrue);
      expect(snapshot.canStart, isFalse);
      expect(snapshot.canResume, isFalse);
      expect(snapshot.canStop, isFalse);

      final scans = ble.startScanCalls;
      ble.writes.clear();
      await c.requestRecordingFromShortcut();
      expect(_startRecordFrames(ble.writes), isEmpty);
      expect(ble.startScanCalls, scans);
      expect(
        '${c.statusMessage} ${c.errorMessage}',
        contains('录音已暂停，请继续或结束当前录音'),
      );
    });
  });

  group('disconnect guard', () {
    test(
      'recording: rejected with the exact message, no BLE disconnect',
      () async {
        final ble = _FakeBle();
        final c = _controller(ble);
        await c.startRecord();
        expect(c.recording, isTrue);
        final phase = c.phase;

        await c.disconnectDevice();
        expect(c.errorMessage, '录音中不能断开连接，请先结束录音');
        expect(ble.disconnectCalls, 0);
        expect(c.connected, isTrue);
        expect(c.phase, phase);

        // The guard lives in disconnect() itself, not only in the menu wrapper.
        c.errorMessage = null;
        await c.disconnect();
        expect(c.errorMessage, '录音中不能断开连接，请先结束录音');
        expect(ble.disconnectCalls, 0);
      },
    );

    test(
      'paused: rejected with the exact message, no BLE disconnect',
      () async {
        final ble = _FakeBle();
        final c = _controller(ble);
        final fileId = _newFileId();
        await _beginPausedTake(c, ble, fileId);

        await c.disconnectDevice();

        expect(c.errorMessage, '录音中不能断开连接，请先结束录音');
        expect(ble.disconnectCalls, 0);
        expect(c.connected, isTrue);
      },
    );
  });

  test(
    'one logical disconnect (two false events) does not scan again',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble)..bound = true;
      await c.disconnectDevice();
      expect(c.connected, isFalse);
      final scans = ble.startScanCalls;

      // BleService emits `false` twice for one disconnect; the second one must
      // still see the explicit-disconnect window.
      ble.emitConnection(false);
      await pumpEventQueue();
      ble.emitConnection(false);
      await pumpEventQueue();

      expect(ble.startScanCalls, scans, reason: 'no reconnect scan');
      expect(c.phase, AppPhase.idle);

      // A successful link clears the window, so a real later drop reconnects.
      ble.connectedFlag = true;
      ble.emitConnection(true);
      await pumpEventQueue();
      expect(c.connected, isTrue);
      ble.emitConnection(false);
      await pumpEventQueue();
      expect(ble.startScanCalls, scans + 1);
    },
  );

  group('bind / unbind guard', () {
    test('recording: no bind or unbind frame, exact error', () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      await c.startRecord();

      ble.writes.clear();
      await c.bindDevice();
      await c.unbindDevice();

      expect(_bindFrames(ble.writes), isEmpty);
      expect(c.errorMessage, '录音中不能绑定或解绑，请先结束录音');
    });

    test('paused: no bind or unbind frame, exact error', () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      final fileId = _newFileId();
      await _beginPausedTake(c, ble, fileId);

      ble.writes.clear();
      await c.bindDevice();
      await c.unbindDevice();

      expect(_bindFrames(ble.writes), isEmpty);
      expect(c.errorMessage, '录音中不能绑定或解绑，请先结束录音');
    });

    test(
      'idle: bind sends 01, unbind sends 00, rejected bind stays a bind',
      () async {
        final ble = _FakeBle();
        final c = _controller(ble);
        await c.startRecord();

        // Rejected during the take: must not poison `_pendingBindRequest`.
        await c.bindDevice();
        expect(_bindFrames(ble.writes), isEmpty);
        c.recording = false;
        expect(c.recordingPaused, isFalse);

        ble.writes.clear();
        await c.bindDevice();
        final bind = _bindFrames(ble.writes).single;
        expect(bind[9], 0x01);

        ble.emitBindAck(success: true);
        await pumpEventQueue();
        expect(c.bound, isTrue, reason: 'ACK was interpreted as a bind');
        expect(c.statusMessage, '正在绑定…');

        ble.writes.clear();
        await c.unbindDevice();
        final unbind = _bindFrames(ble.writes).single;
        expect(unbind[9], 0x00);
      },
    );

    test('unbind ACK does not force a disconnect mid-take', () async {
      final ble = _FakeBle();
      final c = _controller(ble)..bound = true;

      await c.unbindDevice();
      expect(_bindFrames(ble.writes).single[9], 0x00);

      // The take starts after the request: the 400 ms callback must re-check.
      c.recording = true;
      ble.emitBindAck(success: true);
      await Future<void>.delayed(const Duration(milliseconds: 520));

      expect(ble.disconnectCalls, 0);
      expect(c.bound, isFalse);
      expect(c.statusMessage, '已解绑（可重新扫描连接）');
    });
  });

  // Firmware compatibility only changes copy: the lone-FF answer the 03.56+
  // line gives under a success status byte reads 「未确认」 instead of
  // 「失败」, and every failure names the firmware when one is known. `bound`
  // / `canBind` behaviour, the 25 snapshot keys and the frame layer
  // (`isRejected`/`isSuccess`) are untouched.
  group('firmware compatibility on pairing results', () {
    test('0x87 FF ack is unconfirmed and keeps the device bindable', () async {
      final ble = _FakeBle();
      final c = _pairingControllerWithFirmware(ble, '03.66');
      await pumpEventQueue();
      expect(
        c.infoForDevice('A')?.firmwareVersion,
        '03.66',
        reason: 'the device_info fixture must reach the owner',
      );

      await c.bindDevice();
      ble.emitBindAck(success: true, payload: const [0xFF]);
      await pumpEventQueue();

      expect(c.statusMessage, '绑定结果未确认');
      expect(
        c.errorMessage,
        '绑定结果未确认，请重新连接后确认绑定状态；固件 03.66 可能需绑定密钥认证',
      );
      expect(c.errorMessage!.runes.length, lessThanOrEqualTo(44));
      // A FF answer is not proof of binding: the device stays bindable.
      expect(c.bound, isFalse);

      final json = MenuBarSnapshot.fromController(c).toJson();
      expect(json.keys, hasLength(25));
      expect(json['error'], c.errorMessage);
      expect(json['canBind'], isTrue);
    });

    test('0x87 status 0 is a definite failure with the firmware clause', () async {
      final ble = _FakeBle();
      final c = _pairingControllerWithFirmware(ble, '03.66');
      await pumpEventQueue();
      expect(c.infoForDevice('A')?.firmwareVersion, '03.66');

      await c.bindDevice();
      ble.emitBindAck(success: false);
      await pumpEventQueue();

      expect(c.statusMessage, '绑定失败');
      expect(
        c.errorMessage,
        '绑定失败，请重新连接后重试；固件 03.66 可能需绑定密钥认证',
      );
      expect(c.errorMessage!.runes.length, lessThanOrEqualTo(44));
      expect(c.bound, isFalse);
    });

    test('unbind FF ack is unconfirmed and does not disconnect', () async {
      final ble = _FakeBle();
      final c = _pairingControllerWithFirmware(ble, '03.66')..bound = true;
      await pumpEventQueue();
      expect(c.infoForDevice('A')?.firmwareVersion, '03.66');

      await c.unbindDevice();
      ble.emitBindAck(success: true, payload: const [0xFF]);
      await pumpEventQueue();

      expect(c.statusMessage, '解绑结果未确认');
      expect(
        c.errorMessage,
        '解绑结果未确认，请重新连接后确认设备状态；固件 03.66 可能需绑定密钥认证',
      );
      expect(c.errorMessage!.runes.length, lessThanOrEqualTo(44));
      // Still bound, still unbindable: 未确认 never flips ownership.
      expect(c.bound, isTrue);
      expect(ble.disconnectCalls, 0);

      // The success branch drops the link after 400 ms; 未确认 must not.
      await Future<void>.delayed(const Duration(milliseconds: 520));
      expect(ble.disconnectCalls, 0);
    });

    test('0x88 status 0 is a definite confirmation failure', () async {
      final ble = _FakeBle();
      final c = _pairingControllerWithFirmware(ble, '03.66');
      await pumpEventQueue();
      expect(c.infoForDevice('A')?.firmwareVersion, '03.66');

      await c.bindDevice();
      ble.emitBindAck(success: false, cmdId: 0x88);
      await pumpEventQueue();

      expect(c.statusMessage, '绑定确认失败');
      expect(
        c.errorMessage,
        '绑定失败，请重新连接后重试；固件 03.66 可能需绑定密钥认证',
      );
      expect(c.bound, isFalse);
    });

    test('0x88 FF ack is unconfirmed', () async {
      final ble = _FakeBle();
      final c = _pairingControllerWithFirmware(ble, '03.66');
      await pumpEventQueue();
      expect(c.infoForDevice('A')?.firmwareVersion, '03.66');

      await c.bindDevice();
      ble.emitBindAck(success: true, cmdId: 0x88, payload: const [0xFF]);
      await pumpEventQueue();

      expect(c.statusMessage, '绑定确认结果未确认');
      expect(
        c.errorMessage,
        '绑定确认结果未确认，请重新连接后确认绑定状态；固件 03.66 可能需绑定密钥认证',
      );
      expect(c.errorMessage!.runes.length, lessThanOrEqualTo(44));
      expect(c.bound, isFalse);
    });

    test('a 0x88 success after a definite failure still binds', () async {
      final ble = _FakeBle();
      final c = _pairingControllerWithFirmware(ble, '03.66');
      await pumpEventQueue();
      expect(c.infoForDevice('A')?.firmwareVersion, '03.66');

      await c.bindDevice();
      ble.emitBindAck(success: false);
      await pumpEventQueue();
      expect(
        c.errorMessage,
        '绑定失败，请重新连接后重试；固件 03.66 可能需绑定密钥认证',
      );
      expect(c.bound, isFalse);

      // Control case: the three-state copy must not touch the success path —
      // a retried bind that the device confirms still flips `bound`.
      await c.bindDevice();
      ble.emitBindAck(success: true, cmdId: 0x88);
      await pumpEventQueue();
      expect(c.bound, isTrue);
      expect(c.statusMessage, '已绑定');
    });

    test('unknown firmware falls back to the unrecognized clause', () async {
      final ble = _FakeBle();
      // No activeDevice and no device_info: the bare `_controller` fixture.
      final c = _controller(ble);

      await c.bindDevice();
      ble.emitBindAck(success: false);
      await pumpEventQueue();

      expect(c.errorMessage, '绑定失败，请重新连接后重试；设备固件版本未能识别');
      final json = MenuBarSnapshot.fromController(c).toJson();
      expect(json.keys, hasLength(25));
      expect(json['error'], contains('设备固件版本未能识别'));
    });

    test('a failed reconnect of a known device carries its firmware clause', () async {
      final ble = _FakeBle();
      final c = _controller(ble)..activeDevice = _device('A', 'soundcore Work');
      ble.emitDeviceInfo(false, firmware: '03.66');
      await pumpEventQueue();
      expect(c.infoForDevice('A')?.firmwareVersion, '03.66');

      // connectGate is this fake's only failure injection: `connect()` awaits
      // it, so completeError is the BLE-level failure.
      ble.connectGate = Completer<void>();
      final pending = c.connect(_device('A', 'soundcore Work'));
      await _until(() => c.phase == AppPhase.connecting, reason: 'connecting A');
      ble.connectGate!.completeError(PlatformException(code: 'gatt'));
      await pending;

      expect(
        c.errorMessage,
        '设备通信中断，请重新连接；固件 03.66 可能需绑定密钥认证',
      );
      expect(c.errorMessage!.runes.length, lessThanOrEqualTo(44));
    });

    test(
      'a failed connect names only the attempt target\'s firmware',
      () async {
        final ble = _FakeBle();
        final c = _controller(ble)
          ..activeDevice = _device('A', 'soundcore Work');
        // lastKnownInfo stays A/03.66 even after an attempt resets `info`.
        ble.emitDeviceInfo(false, firmware: '03.66');
        await pumpEventQueue();
        expect(c.infoForDevice('A')?.firmwareVersion, '03.66');

        // Same device: the clause belongs to it and must be appended.
        ble.connectGate = Completer<void>();
        final first = c.connect(_device('A', 'soundcore Work'));
        await _until(
          () => c.phase == AppPhase.connecting,
          reason: 'connecting A',
        );
        ble.connectGate!.completeError(PlatformException(code: 'gatt'));
        await first;
        expect(
          c.errorMessage,
          '设备通信中断，请重新连接；固件 03.66 可能需绑定密钥认证',
        );

        // New device: the clause belongs to the attempt target (B), which
        // never reported a firmware — never to A's leftover 03.66.
        ble.connectGate = Completer<void>();
        final second = c.connect(_device('B', 'soundcore Work B'));
        await _until(
          () => c.phase == AppPhase.connecting,
          reason: 'connecting B',
        );
        ble.connectGate!.completeError(PlatformException(code: 'gatt'));
        await second;
        expect(c.errorMessage, '设备通信中断，请重新连接');
        expect(c.errorMessage, isNot(contains('固件')));
        // The old firmware is still readable through the owner-scoped lookup,
        // so the missing clause is a decision, not a lost fixture.
        expect(c.infoForDevice('A')?.firmwareVersion, '03.66');
      },
    );

    test('an ECDH handshake failure names the current firmware', () async {
      final ble = _FakeBle();
      final c = _pairingControllerWithFirmware(ble, '03.66');
      await pumpEventQueue();
      expect(c.infoForDevice('A')?.firmwareVersion, '03.66');

      // `_FakeBle` refuses 0x2E/01 when no `ecdhDevice` is configured; that
      // throw is the handshake's generic failure path.
      final ok = await c
          .establishEncryptSession()
          .timeout(const Duration(seconds: 2));

      expect(ok, isFalse);
      expect(c.encryptReady, isFalse);
      expect(
        c.errorMessage,
        '设备通信中断，请重新连接；固件 03.66 可能需绑定密钥认证',
      );
      expect(c.errorMessage!.runes.length, lessThanOrEqualTo(44));
    });

    test('an ECDH handshake failure with no known firmware adds no clause', () async {
      final ble = _FakeBle();
      final c = _controller(ble);

      final ok = await c
          .establishEncryptSession()
          .timeout(const Duration(seconds: 2));

      expect(ok, isFalse);
      // A first-time link must not invent a version: includeUnknown is false on
      // this path, so the mapped sentence stays exactly as before.
      expect(c.errorMessage, '设备通信中断，请重新连接');
      expect(c.errorMessage, isNot(contains('固件')));
    });

    test('a timed-out ECDH handshake names the current firmware', () async {
      final ble = _FakeBle();
      final c = _pairingControllerWithFirmware(ble, '03.66');
      await pumpEventQueue();
      expect(c.infoForDevice('A')?.firmwareVersion, '03.66');

      // The write succeeds but the device never answers, so the handshake's
      // own `.timeout` fires (not the wire transport deadline).
      ble.silentEncryptHandshake = true;
      final ok = await c
          .establishEncryptSession(timeout: const Duration(milliseconds: 50))
          .timeout(const Duration(seconds: 2));

      expect(ok, isFalse);
      expect(
        c.errorMessage,
        '设备准备超时，请重新连接；固件 03.66 可能需绑定密钥认证',
      );
      expect(c.statusMessage, '设备准备超时，请重新连接');
      expect(c.errorMessage!.runes.length, lessThanOrEqualTo(44));
    });

    test('a timed-out ECDH handshake with no known firmware keeps the plain copy', () async {
      final ble = _FakeBle()..silentEncryptHandshake = true;
      final c = _controller(ble);

      final ok = await c
          .establishEncryptSession(timeout: const Duration(milliseconds: 50))
          .timeout(const Duration(seconds: 2));

      expect(ok, isFalse);
      expect(c.errorMessage, '设备准备超时，请重新连接');
      expect(c.errorMessage, isNot(contains('固件')));
    });
  });

  group('connectDeviceById', () {
    test('unknown id: exact error, no connect', () async {
      final ble = _FakeBle();
      final c = _controller(ble)..connected = false;

      await c.connectDeviceById('missing');

      expect(c.errorMessage, '设备已不在扫描结果中，请重新扫描');
      expect(ble.connectCalls, 0);
    });

    test('resolves a scanned candidate and connects', () async {
      final ble = _FakeBle();
      final c = _controller(ble)
        ..connected = false
        ..devices = [_device('scan-1', 'Bean')];

      await c.connectDeviceById('scan-1');

      expect(ble.connectCalls, 1);
      expect(c.activeDevice?.id, 'scan-1');
      expect(c.connected, isTrue);
    });

    test(
      'resolves the last known device when the scan list is empty',
      () async {
        final ble = _FakeBle();
        final c = _controller(ble)
          ..connected = false
          ..devices = []
          ..lastKnownDevice = _device('known-1', 'Bean');

        await c.connectDeviceById('known-1');

        expect(ble.connectCalls, 1);
        expect(c.activeDevice?.id, 'known-1');
      },
    );

    test(
      'connectBoundDevice resolves the saved device without a scan hit',
      () async {
        final ble = _FakeBle();
        final c = _controller(ble)
          ..connected = false
          ..devices = []
          ..lastKnownDevice = _device('known-1', 'Bean');

        await c.connectBoundDevice();

        expect(ble.connectCalls, 1);
        expect(c.activeDevice?.id, 'known-1');
      },
    );

    test('connectBoundDevice without a saved device reports why', () async {
      final ble = _FakeBle();
      final c = _controller(ble)
        ..connected = false
        ..devices = []
        ..lastKnownDevice = null;

      await c.connectBoundDevice();

      expect(c.errorMessage, '没有已保存的设备，请先扫描附近设备');
      expect(ble.connectCalls, 0);
    });

    test('already connected is a silent no-op', () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      expect(c.connected, isTrue);

      await c.connectDeviceById('anything');

      expect(ble.connectCalls, 0);
      expect(c.errorMessage, isNull);
    });

    test('a connect already in flight is a no-op', () async {
      final ble = _FakeBle();
      final c = _controller(ble)
        ..connected = false
        ..devices = [_device('scan-1', 'Bean')]
        ..phase = AppPhase.connecting;

      await c.connectDeviceById('scan-1');

      expect(ble.connectCalls, 0);
    });
  });

  group('device identity and battery isolation', () {
    test(
      'connecting B keeps A out of the snapshot and the persisted file',
      () async {
        final ble = _FakeBle();
        final c = _controller(ble)
          ..activeDevice = _device('A', 'soundcore Work A')
          ..lastKnownDevice = _device('A', 'soundcore Work A');
        ble.emitDeviceInfo(false, batteryRaw: 8, boxBatteryRaw: 4);
        await _until(() => c.info?.battery == 90, reason: 'A battery');
        expect(c.infoForDevice('A')?.boxBattery, 50);

        c.devices = [_device('B', 'soundcore Work B')];
        ble.connectGate = Completer<void>();
        final pending = c.connect(c.devices.single);
        await _until(
          () => c.phase == AppPhase.connecting,
          reason: 'connecting B',
        );

        // An A advertisement must not steal the connect target.
        ble.emitScan([_device('A', 'soundcore Work A')]);
        await pumpEventQueue();
        expect(c.activeDevice?.id, 'B');

        // A delayed A device_info belongs to the old generation.
        ble.emitDeviceInfo(true, batteryRaw: 8);
        await pumpEventQueue();
        final connecting = MenuBarSnapshot.fromController(c);
        expect(connecting.deviceName, 'soundcore Work B');
        expect(connecting.micBattery, isNull);
        expect(connecting.boxBattery, isNull);
        expect(c.info, isNull);

        // B never answers device_info.
        ble.deviceInfoRecording = null;
        ble.connectGate!.complete();
        await pending;
        expect(c.connected, isTrue);
        expect(c.activeDevice?.id, 'B');

        final live = MenuBarSnapshot.fromController(c);
        expect(live.deviceName, 'soundcore Work B');
        expect(live.micBattery, isNull);
        expect(live.boxBattery, isNull);

        final saved = await _readPersistedDevice(deviceFile, 'B');
        expect(saved.containsKey('info'), isFalse);
        expect(saved.containsKey('infoDeviceId'), isFalse);
      },
    );

    test('stale A packets are rejected by the connect rx baseline', () async {
      final ble = _FakeBle();
      final c = _controller(ble)
        ..activeDevice = _device('A', 'A')
        ..lastKnownDevice = _device('A', 'A');
      ble.emitDeviceInfo(false, batteryRaw: 8, rxSeq: 2);
      await _until(() => c.info?.battery == 90, reason: 'A battery');

      c.devices = [_device('B', 'B')];
      // B stays silent for the whole connect() info refresh.
      ble.deviceInfoRecording = null;
      await c.connect(c.devices.single);
      expect(c.connected, isTrue);
      expect(c.activeDevice?.id, 'B');
      expect(c.info, isNull);

      // The fake's rxSeq stays 0, so this frame is at the connect baseline.
      ble.emitDeviceInfo(false, batteryRaw: 1, rxSeq: 0);
      await pumpEventQueue();
      expect(c.info, isNull, reason: 'rxSeq <= connection baseline');

      ble.emitDeviceInfo(false, batteryRaw: 5, rxSeq: 1);
      await _until(() => c.info?.battery == 60, reason: 'fresh B info');
      expect(c.infoForDevice('B')?.battery, 60);
      expect(MenuBarSnapshot.fromController(c).micBattery, 60);
    });

    test('A model data never answers for B after a device switch', () async {
      final ble = _FakeBle();
      final c = _controller(ble)
        ..activeDevice = _device('A', 'A')
        ..lastKnownDevice = _device('A', 'A');
      ble.emitDeviceInfo(false, batteryRaw: 8, boxBatteryRaw: 2, rxSeq: 1);
      await _until(() => c.info?.battery == 90, reason: 'A info');

      c
        ..connected = false
        ..phase = AppPhase.connecting
        ..activeDevice = _device('B', 'B');
      final connecting = MenuBarSnapshot.fromController(c);
      expect(connecting.deviceName, 'B');
      expect(connecting.micBattery, isNull);
      expect(connecting.boxBattery, isNull);

      c
        ..connected = true
        ..phase = AppPhase.ready;
      final live = MenuBarSnapshot.fromController(c);
      expect(live.deviceName, 'B');
      expect(live.micBattery, isNull);
      expect(live.boxBattery, isNull);
      expect(c.infoForDevice('A')?.battery, 90);
    });

    test(
      'direct connected=true still accepts device_info and probes a start',
      () async {
        final ble = _FakeBle();
        final c = _controller(ble); // connected=true, no connectionState event
        ble.emitDeviceInfo(false, batteryRaw: 8, boxBatteryRaw: 7);
        await _until(() => c.info?.battery == 90, reason: 'info accepted');
        expect(c.info?.boxBattery, 80);

        ble.writes.clear();
        await c.startRecord();

        expect(c.recording, isTrue);
        expect(_startRecordFrames(ble.writes), hasLength(1));
      },
    );
  });

  group('device persistence write order', () {
    // Packets reach the controller through an async broadcast stream, so a
    // test that emits A, switches activeDevice and emits B may have both
    // frames processed after the switch (both snapshots would be B). Each
    // test below waits for the packet's observable effect before moving on,
    // and holds A's commit open so B is genuinely scheduled while A is in
    // flight.
    test('a blocked A commit cannot land after the newer B snapshot', () async {
      final ble = _FakeBle();
      final c = _controller(ble)
        ..activeDevice = _device('A', 'soundcore Work A')
        ..lastKnownDevice = _device('A', 'soundcore Work A');

      final aCommitStarted = Completer<void>();
      final releaseACommit = Completer<void>();
      final committedIds = <String>[];
      final committed = <String>[];
      DeviceStore.debugCommitOverride = (temporary, target) async {
        final pending =
            jsonDecode(await temporary.readAsString()) as Map<String, dynamic>;
        final id = '${(pending['device'] as Map)['id']}';
        committedIds.add(id);
        if (id == 'A' && !aCommitStarted.isCompleted) {
          aCommitStarted.complete();
          await releaseACommit.future;
        }
        await temporary.rename(target);
        committed.add(id);
      };
      addTearDown(() => DeviceStore.debugCommitOverride = null);

      ble.emitDeviceInfo(false, batteryRaw: 8);
      // A's snapshot is complete and its commit is held; only now is the
      // write provably in flight with A (not with the final device).
      await aCommitStarted.future;
      expect(committedIds, ['A']);

      c
        ..activeDevice = _device('B', 'soundcore Work B')
        ..lastKnownDevice = _device('B', 'soundcore Work B');
      ble.emitDeviceInfo(false, batteryRaw: 5);
      // The battery proves the B frame ran `_scheduleDevicePersist` while B
      // was active; without this wait both emits could be handled as B.
      await _until(() => c.info?.battery == 60, reason: 'B info processed');
      await pumpEventQueue();
      expect(committedIds, [
        'A',
      ], reason: 'B must wait for the in-flight A write instead of racing it');

      releaseACommit.complete();
      await c.devicePersistenceIdle;

      expect(committed, [
        'A',
        'B',
      ], reason: 'A must land before B, never after');
      final raw =
          jsonDecode(await deviceFile.readAsString()) as Map<String, dynamic>;
      expect((raw['device'] as Map)['id'], 'B');
      expect(raw['infoDeviceId'], 'B');
      expect((raw['info'] as Map)['battery'], 60);
      expect((await DeviceStore.load()).device?.id, 'B');
    });

    test('A → B → A coalesces the middle B while A is in flight', () async {
      final ble = _FakeBle();
      final c = _controller(ble)
        ..activeDevice = _device('A', 'soundcore Work A')
        ..lastKnownDevice = _device('A', 'soundcore Work A');

      final aCommitStarted = Completer<void>();
      final releaseACommit = Completer<void>();
      final committedIds = <String>[];
      final committed = <String>[];
      DeviceStore.debugCommitOverride = (temporary, target) async {
        final pending =
            jsonDecode(await temporary.readAsString()) as Map<String, dynamic>;
        final id = '${(pending['device'] as Map)['id']}';
        committedIds.add(id);
        if (committedIds.length == 1) {
          aCommitStarted.complete();
          await releaseACommit.future;
        }
        await temporary.rename(target);
        committed.add(id);
      };
      addTearDown(() => DeviceStore.debugCommitOverride = null);

      ble.emitDeviceInfo(false, batteryRaw: 8);
      await aCommitStarted.future;
      expect(committedIds, ['A']);

      c
        ..activeDevice = _device('B', 'soundcore Work B')
        ..lastKnownDevice = _device('B', 'soundcore Work B');
      ble.emitDeviceInfo(false, batteryRaw: 5);
      await _until(() => c.info?.battery == 60, reason: 'B info processed');
      await pumpEventQueue();
      expect(committedIds, ['A'], reason: 'B waits behind the in-flight A');

      c
        ..activeDevice = _device('A', 'soundcore Work A')
        ..lastKnownDevice = _device('A', 'soundcore Work A');
      ble.emitDeviceInfo(false, batteryRaw: 3);
      await _until(
        () => c.info?.battery == 40,
        reason: 'last A info processed',
      );
      await pumpEventQueue();
      expect(
        committedIds,
        ['A'],
        reason:
            'the middle B is replaced in the pending slot and never written',
      );

      releaseACommit.complete();
      await c.devicePersistenceIdle;

      expect(committedIds, ['A', 'A'], reason: 'only the first and last A');
      expect(committed, ['A', 'A']);
      final raw =
          jsonDecode(await deviceFile.readAsString()) as Map<String, dynamic>;
      expect((raw['device'] as Map)['id'], 'A');
      expect(raw['infoDeviceId'], 'A');
      expect((raw['info'] as Map)['battery'], 40);
      final loaded = await DeviceStore.load();
      expect(loaded.device?.id, 'A');
      expect(loaded.info?.battery, 40, reason: 'not the first A snapshot (90)');
    });
  });

  group('active take dropped by BLE', () {
    test('a drop leaves the take unknown and blocks a second start', () async {
      final ble = _FakeBle();
      final c = _controller(ble)
        ..activeDevice = _device('A', 'soundcore Work')
        ..lastKnownDevice = _device('A', 'soundcore Work');
      await _dropLiveTake(c, ble);

      final offline = MenuBarSnapshot.fromController(c);
      expect(offline.takeStateUnknown, isTrue);
      expect(offline.stateLabel, '录音状态待确认');
      expect(offline.canStart, isFalse);
      expect(offline.canStop, isFalse, reason: 'a stop needs a live link');
      expect(offline.canScan, isTrue, reason: 'scan is the recovery entry');

      await _reconnect(c, ble);
      final online = MenuBarSnapshot.fromController(c);
      expect(online.takeStateUnknown, isTrue);
      // On a live link Start stays available because the start flow
      // probes the device before sending anything; the probe result (asserted
      // below) is what actually blocks a second take.
      expect(online.canStart, isTrue);
      expect(online.canStop, isTrue);
      expect(online.canDisconnect, isFalse);

      // An unanswered probe is not proof that a second take is safe.
      ble.deviceInfoRecording = null;
      ble.writes.clear();
      await c.startRecord();
      expect(_startRecordFrames(ble.writes), isEmpty);
      expect(c.recording, isFalse);
      expect(c.errorMessage, contains('设备可能仍在录音'));

      // A fresh "not recording" probe clears the flag and unblocks the start.
      ble.deviceInfoRecording = false;
      ble.writes.clear();
      await c.startRecord();
      expect(c.deviceTakeMayBeOpen, isFalse);
      expect(_startRecordFrames(ble.writes), hasLength(1));
      expect(c.recording, isTrue);
    });

    test('reset is refused while a dropped take may still be open', () async {
      final ble = _FakeBle();
      final c = _controller(ble)
        ..activeDevice = _device('A', 'soundcore Work')
        ..lastKnownDevice = _device('A', 'soundcore Work');
      await _dropLiveTake(c, ble);
      await _reconnect(c, ble);
      expect(c.deviceTakeMayBeOpen, isTrue);
      expect(c.canResetDevice, isFalse);

      ble.writes.clear();
      await c.resetDevice();
      expect(_resetFrames(ble.writes), isEmpty);
      expect(c.errorMessage, contains('录音状态待确认'));

      // Only a device-side proof (status 0 with duration) resolves the take
      // and re-opens the destructive action.
      ble.emitStopStatusWithDuration(42);
      await pumpEventQueue();
      expect(c.deviceTakeMayBeOpen, isFalse);
      expect(c.canResetDevice, isTrue);
    });

    test('a device-key take dropped is not an App unknown take', () async {
      final ble = _FakeBle();
      final c = _controller(ble)
        ..activeDevice = _device('A', 'soundcore Work')
        ..lastKnownDevice = _device('A', 'soundcore Work');
      // Device-key start: the App never sent 0x18/82 01.
      ble.emitRecordStatus(_newFileId());
      await _until(() => c.recording, reason: 'device take visible');

      ble.emitConnection(false);
      await _until(() => !c.connected, reason: 'offline');

      expect(c.recording, isFalse);
      expect(c.deviceTakeMayBeOpen, isFalse);
      expect(MenuBarSnapshot.fromController(c).takeStateUnknown, isFalse);
      expect(c.shutdownMayNeedStop, isFalse);
      expect(_startRecordFrames(ble.writes), isEmpty);

      // Reconnecting must not turn the user's device-key take into an
      // App-owned unknown take that shutdown would stop.
      await _reconnect(c, ble);
      expect(c.shutdownMayNeedStop, isFalse);
      expect(MenuBarSnapshot.fromController(c).canStart, isTrue);
    });

    test('a fresh device_info(false) clears the unknown take', () async {
      final ble = _FakeBle();
      final c = _controller(ble)
        ..activeDevice = _device('A', 'A')
        ..lastKnownDevice = _device('A', 'A');
      await _dropLiveTake(c, ble);
      await _reconnect(c, ble);
      expect(c.deviceTakeMayBeOpen, isTrue);

      // rxSeq marks the packet as received after the take baseline.
      ble.emitDeviceInfo(false, batteryRaw: 8, rxSeq: 1);
      await pumpEventQueue();

      expect(c.deviceTakeMayBeOpen, isFalse);
      expect(MenuBarSnapshot.fromController(c).canStart, isTrue);
    });

    test('proofs for B do not clear the take A still holds', () async {
      final ble = _FakeBle();
      final c = _controller(ble)
        ..activeDevice = _device('A', 'soundcore Work')
        ..lastKnownDevice = _device('A', 'soundcore Work');
      await _dropLiveTake(c, ble);
      await _reconnect(c, ble);

      // A different device becomes current; its idle proof must be scoped.
      c.activeDevice = _device('B', 'B');
      ble.emitDeviceInfo(false, batteryRaw: 8, rxSeq: 1);
      ble.emitStatus(0);
      await pumpEventQueue();
      expect(
        c.deviceTakeMayBeOpen,
        isFalse,
        reason: 'the getter is scoped to the current device B',
      );

      // Back on A the unresolved take is still there and fail-closed.
      c.activeDevice = _device('A', 'soundcore Work');
      expect(c.deviceTakeMayBeOpen, isTrue);
      ble.deviceInfoRecording = null;
      ble.writes.clear();
      await c.startRecord();
      expect(_startRecordFrames(ble.writes), isEmpty);
      expect(c.errorMessage, contains('设备可能仍在录音'));
    });

    test('a production status-0 frame clears the unknown take', () async {
      final ble = _FakeBle();
      final c = _controller(ble)
        ..activeDevice = _device('A', 'A')
        ..lastKnownDevice = _device('A', 'A');
      await _dropLiveTake(c, ble);
      await _reconnect(c, ble);
      expect(c.deviceTakeMayBeOpen, isTrue);

      ble.emitStopStatusWithDuration(42);
      await pumpEventQueue();

      expect(
        c.deviceTakeMayBeOpen,
        isFalse,
        reason: 'the clear must run before the duplicate-duration return',
      );
      expect(c.statusMessage, contains('42'));
      expect(MenuBarSnapshot.fromController(c).canStart, isTrue);
    });

    test('stopRecord sends exactly one 0x18 00 for the unknown take', () async {
      final ble = _FakeBle();
      final c = _controller(ble)
        ..activeDevice = _device('A', 'A')
        ..lastKnownDevice = _device('A', 'A');
      await _dropLiveTake(c, ble);
      await _reconnect(c, ble);

      ble.writes.clear();
      ble.emitStopStatusOnStop = true;
      await c.stopRecord();
      await pumpEventQueue();

      expect(_stopRecordFrames(ble.writes), hasLength(1));
      expect(c.deviceTakeMayBeOpen, isFalse);
      expect(MenuBarSnapshot.fromController(c).canStart, isTrue);
    });
  });

  group('finalizing take gates', () {
    const fileId = 1783917051;
    const path = '/tmp/1783917051.wav';

    /// App start → live stream → status 0. The device already stopped, but the
    /// realtime transport for that take is still up: the documented window
    /// where a new start used to be refused.
    Future<RecorderController> beginTransportFinalize(
      _FakeBle ble, {
      Duration startQueueTimeout = const Duration(seconds: 6),
      Duration fileListRunTimeout = const Duration(seconds: 20),
      bool autoDispose = true,
    }) async {
      final c = _controller(
        ble,
        startQueueTimeout: startQueueTimeout,
        fileListRunTimeout: fileListRunTimeout,
        autoDispose: autoDispose,
      );
      await c.startRecord();
      expect(c.recording, isTrue);
      c.handleRealtimeStateForTesting(
        const RealtimeStreamState(
          active: true,
          fileId: fileId,
          path: path,
          bytesReceived: 320,
        ),
      );
      ble.emitStatus(0);
      await pumpEventQueue();
      await _until(() => c.phase == AppPhase.ready, reason: 'wire idle again');
      return c;
    }

    test(
      'a finishing transport queues the start instead of refusing',
      () async {
        final ble = _FakeBle();
        final c = await beginTransportFinalize(ble);

        expect(c.recording, isFalse);
        expect(c.recordingPaused, isFalse);
        // Nothing is open, so start is available; a save still blocks reset.
        expect(c.blocksNewTake, isFalse);
        expect(c.canStartRecording, isTrue);
        expect(c.startQueued, isFalse);
        expect(c.canStopRecording, isFalse, reason: 'nothing to stop yet');
        final idle = MenuBarSnapshot.fromController(c);
        expect(idle.busy, isFalse);
        expect(idle.canStart, isTrue);
        expect(idle.canStop, isFalse);
        expect(idle.canScan, isFalse);
        expect(c.canResetDevice, isFalse, reason: 'reset races the save');
        expect(c.canDownloadOverBle, isFalse);

        // The press is accepted and parked: no 0x18/82 01, no session/take.
        ble.writes.clear();
        expect(await c.startRecord(), isTrue);
        expect(c.startQueued, isTrue);
        expect(c.recording, isFalse);
        expect(c.recordingPaused, isFalse);
        // The parked start is cancellable: the stop command has no take to
        // end, it only drops the queue.
        expect(c.canStopRecording, isTrue);
        expect(_startRecordFrames(ble.writes), isEmpty);
        final queued = MenuBarSnapshot.fromController(c);
        expect(queued.busy, isFalse);
        expect(queued.canStart, isTrue);
        expect(queued.canStop, isTrue);
        expect(queued.stateLabel, contains('正在保存上一段'));
        expect(queued.status, contains('正在保存上一段'));

        // Still nothing while the transport is up.
        await pumpEventQueue();
        expect(_startRecordFrames(ble.writes), isEmpty);

        // The stream's final inactive state flushes the queue through the full
        // checked start (probe included): exactly one start command.
        ble.deviceInfoRecording = false;
        c.handleRealtimeStateForTesting(
          const RealtimeStreamState(
            fileId: fileId,
            path: path,
            bytesReceived: 320,
          ),
        );
        await _until(
          () => _startRecordFrames(ble.writes).isNotEmpty,
          reason: 'queued start flushed',
        );
        await pumpEventQueue();
        expect(_startRecordFrames(ble.writes), hasLength(1));
        expect(c.startQueued, isFalse);
        expect(c.recording, isTrue);
        expect(c.errorMessage, isNull);
      },
    );

    test('an .opus WAV conversion no longer holds the start gate', () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      const id = 1783917060;
      final opusPath = '/tmp/$id.opus';

      await c.startRecord();
      c.handleRealtimeStateForTesting(
        RealtimeStreamState(
          active: true,
          fileId: id,
          path: opusPath,
          bytesReceived: 320,
        ),
      );
      ble.emitStatus(0);
      await pumpEventQueue();
      await _until(() => c.phase == AppPhase.ready, reason: 'wire idle again');
      expect(c.blocksNewTake, isFalse);

      // The realtime final is the edge that must reopen the start gate — and
      // it has to do so synchronously, before the async .opus → WAV conversion
      // (which can take 6–15 s on a real take) finishes.
      c.handleRealtimeStateForTesting(
        RealtimeStreamState(fileId: id, path: opusPath, bytesReceived: 320),
      );
      expect(c.startQueued, isFalse);
      expect(c.blocksNewTake, isFalse);
      expect(c.canStartRecording, isTrue);
      expect(
        c.canResetDevice,
        isFalse,
        reason: 'the conversion still owns the file',
      );

      // The (missing) .opus conversion fails asynchronously; its finalize
      // marker is released and the destructive gate comes back.
      await _until(() => c.canResetDevice, reason: 'conversion settled');
    });

    test(
      'a start during a pending .opus conversion is sent once, not queued',
      () async {
        final ble = _FakeBle();
        final c = _controller(ble);
        const id = 1783917071;
        final opusPath = '/tmp/$id.opus';
        // Holds the real `.opus` → WAV conversion open, so the production path
        // (not a synthetic flag) is observed while the conversion is running.
        final gate = Completer<void>();
        OpusWave.debugConvertGate = gate.future;
        addTearDown(() async {
          OpusWave.debugConvertGate = null;
          if (!gate.isCompleted) gate.complete();
          // Let a released conversion reach its `.whenComplete` before the
          // controller is disposed by its own tear-down.
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await pumpEventQueue();
        });

        await c.startRecord();
        c.handleRealtimeStateForTesting(
          RealtimeStreamState(
            active: true,
            fileId: id,
            path: opusPath,
            bytesReceived: 320,
          ),
        );
        ble.emitStatus(0);
        await pumpEventQueue();
        await _until(
          () => c.phase == AppPhase.ready,
          reason: 'wire idle again',
        );

        // The realtime final hands the file to the conversion, which the gate
        // holds: `_finalizingRecordings` owns it while the start gate opens.
        c.handleRealtimeStateForTesting(
          RealtimeStreamState(fileId: id, path: opusPath, bytesReceived: 320),
        );
        await pumpEventQueue();
        expect(c.recording, isFalse);
        expect(c.recordingPaused, isFalse);
        expect(c.realtimeState.active, isFalse);
        expect(c.deviceTakeMayBeOpen, isFalse);
        expect(
          c.canResetDevice,
          isFalse,
          reason: 'only the pending conversion still owns the file',
        );
        expect(c.blocksNewTake, isFalse);
        expect(c.canStartRecording, isTrue);
        expect(c.startQueued, isFalse);

        // A pending conversion does not park the press: it goes out
        // immediately, exactly once, through the full checked start.
        ble.writes.clear();
        expect(await c.startRecord(), isTrue);
        expect(c.recording, isTrue);
        expect(c.startQueued, isFalse);
        expect(c.errorMessage, isNull);
        expect(_startRecordFrames(ble.writes), hasLength(1));

        // A second press on the open take is refused by the recording guard;
        // it is neither queued nor a second 01.
        expect(await c.startRecord(), isFalse);
        expect(c.recording, isTrue);
        expect(c.startQueued, isFalse);
        expect(c.errorMessage, contains('设备已在录音'));
        expect(_startRecordFrames(ble.writes), hasLength(1));

        // Release the real conversion. It fails (the test path has no file),
        // its `.whenComplete` drops the finalize marker, and the late settle
        // must not emit another start command.
        gate.complete();
        OpusWave.debugConvertGate = null;
        await _until(
          () => c.errorMessage == '无法准备播放，录音已保留，请重试',
          reason: 'conversion settled',
        );
        expect(_startRecordFrames(ble.writes), hasLength(1));
        expect(c.recording, isTrue);
        expect(c.startQueued, isFalse);
      },
    );

    test(
      'a start queued behind the transport flushes once while the conversion '
      'is pending',
      () async {
        final ble = _FakeBle();
        final c = _controller(ble);
        const id = 1783917072;
        final opusPath = '/tmp/$id.opus';
        final gate = Completer<void>();
        OpusWave.debugConvertGate = gate.future;
        addTearDown(() async {
          OpusWave.debugConvertGate = null;
          if (!gate.isCompleted) gate.complete();
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await pumpEventQueue();
        });

        await c.startRecord();
        c.handleRealtimeStateForTesting(
          RealtimeStreamState(
            active: true,
            fileId: id,
            path: opusPath,
            bytesReceived: 320,
          ),
        );
        ble.emitStatus(0);
        await pumpEventQueue();
        await _until(
          () => c.phase == AppPhase.ready,
          reason: 'wire idle again',
        );

        // The previous transport is still up: the press is parked, not sent.
        ble.writes.clear();
        expect(await c.startRecord(), isTrue);
        expect(c.startQueued, isTrue);
        expect(c.recording, isFalse);
        expect(_startRecordFrames(ble.writes), isEmpty);

        // The transport edge both starts the (gated) conversion and releases
        // the queued start: the flush is not held by the conversion at all and
        // runs the full checked start, exactly once.
        c.handleRealtimeStateForTesting(
          RealtimeStreamState(fileId: id, path: opusPath, bytesReceived: 320),
        );
        await _until(
          () => _startRecordFrames(ble.writes).isNotEmpty,
          reason: 'queued start flushed',
        );
        await pumpEventQueue();
        expect(_startRecordFrames(ble.writes), hasLength(1));
        expect(c.startQueued, isFalse);
        expect(c.recording, isTrue);
        expect(c.errorMessage, isNull);

        // Completing the conversion afterwards keeps the flushed terminal
        // state: no re-queue and no second 01 for the new take.
        gate.complete();
        OpusWave.debugConvertGate = null;
        await _until(
          () => c.errorMessage == '无法准备播放，录音已保留，请重试',
          reason: 'conversion settled',
        );
        expect(_startRecordFrames(ble.writes), hasLength(1));
        expect(c.startQueued, isFalse);
        expect(c.recording, isTrue);
      },
    );

    test('a repeated start and the shortcut keep one queued command', () async {
      final ble = _FakeBle();
      final c = await beginTransportFinalize(ble);

      ble.writes.clear();
      expect(await c.startRecord(), isTrue);
      expect(await c.startRecord(), isTrue);
      expect(c.startQueued, isTrue);
      expect(_startRecordFrames(ble.writes), isEmpty);

      // The menu-bar shortcut is the other start entry: it must join the
      // queue, not fail with 「录音正在保存」.
      await c.requestRecordingFromShortcut();
      await pumpEventQueue();
      expect(c.startQueued, isTrue);
      expect(_startRecordFrames(ble.writes), isEmpty);
      expect(c.errorMessage, isNull);

      ble.deviceInfoRecording = false;
      c.handleRealtimeStateForTesting(
        const RealtimeStreamState(
          fileId: fileId,
          path: path,
          bytesReceived: 320,
        ),
      );
      await _until(
        () => _startRecordFrames(ble.writes).isNotEmpty,
        reason: 'queued start flushed',
      );
      await pumpEventQueue();
      expect(_startRecordFrames(ble.writes), hasLength(1));
    });

    test('stopRecord cancels a queued start', () async {
      final ble = _FakeBle();
      final c = await beginTransportFinalize(ble);

      ble.writes.clear();
      expect(await c.startRecord(), isTrue);
      expect(c.startQueued, isTrue);
      expect(c.canStopRecording, isTrue);

      await c.stopRecord();
      expect(c.startQueued, isFalse);
      expect(c.canStopRecording, isFalse);
      expect(c.statusMessage, '已取消自动开始');
      expect(c.startCancelNotice, isTrue);
      // Cancelling is not a device stop: no 0x18/82 00 goes out.
      expect(_stopRecordFrames(ble.writes), isEmpty);
      expect(MenuBarSnapshot.fromController(c).canStop, isFalse);

      // The transport's final state must not revive the cancelled request and
      // must not clear the notice before the user can see it.
      c.handleRealtimeStateForTesting(
        const RealtimeStreamState(
          fileId: fileId,
          path: path,
          bytesReceived: 320,
        ),
      );
      await pumpEventQueue();
      expect(c.startQueued, isFalse);
      expect(c.startCancelNotice, isTrue);
      expect(c.statusMessage, isNot('正在保存上一段，将自动开始'));
      expect(_startRecordFrames(ble.writes), isEmpty);
      expect(c.recording, isFalse);

      c.clearStartCancelNotice();
      expect(c.startCancelNotice, isFalse);
    });

    test('a disconnect cancels a queued start', () async {
      final ble = _FakeBle();
      final c = await beginTransportFinalize(ble);

      ble.writes.clear();
      expect(await c.startRecord(), isTrue);
      expect(c.startQueued, isTrue);

      ble.emitConnection(false);
      await _until(() => !c.connected, reason: 'offline');
      expect(c.startQueued, isFalse);

      c.handleRealtimeStateForTesting(
        const RealtimeStreamState(
          fileId: fileId,
          path: path,
          bytesReceived: 320,
        ),
      );
      await pumpEventQueue();
      expect(_startRecordFrames(ble.writes), isEmpty);
    });

    test(
      'forceDisconnect cancels a queued start before the transport ends',
      () async {
        final ble = _FakeBle();
        final c = await beginTransportFinalize(ble);

        ble.writes.clear();
        expect(await c.startRecord(), isTrue);
        expect(c.startQueued, isTrue);

        // The queued flush runs after the realtime final that forceDisconnect
        // itself triggers. Without clearing at the entry, `_ble.isConnected` is
        // still true at that moment and the deferred 01 would go out.
        await c.forceDisconnect();
        await pumpEventQueue();

        expect(c.startQueued, isFalse);
        expect(_startRecordFrames(ble.writes), isEmpty);
      },
    );

    test('unbindDevice cancels a queued start', () async {
      final ble = _FakeBle();
      final c = await beginTransportFinalize(
        ble,
        startQueueTimeout: const Duration(hours: 1),
      );

      ble.writes.clear();
      expect(await c.startRecord(), isTrue);
      expect(c.startQueued, isTrue);

      // The one-hour timeout proves this is entry cancellation, not expiry:
      // the queue is dropped synchronously by `unbindDevice()`.
      final unbind = c.unbindDevice();
      expect(c.startQueued, isFalse);
      await unbind;
      await pumpEventQueue();

      expect(
        ble.writes.where((f) => _frameEquals(f, DeviceCommands.unbind())),
        hasLength(1),
        reason: 'the stock unbind frame still goes out',
      );
      expect(_startRecordFrames(ble.writes), isEmpty);
      expect(_stopRecordFrames(ble.writes), isEmpty);

      // The old take's transport final must not revive the queue.
      c.handleRealtimeStateForTesting(
        const RealtimeStreamState(
          fileId: fileId,
          path: path,
          bytesReceived: 320,
        ),
      );
      await pumpEventQueue();
      expect(c.startQueued, isFalse);
      expect(_startRecordFrames(ble.writes), isEmpty);
      expect(c.recording, isFalse);
    });

    test('a successful connect cancels a queued start', () async {
      final ble = _FakeBle();
      final c = await beginTransportFinalize(
        ble,
        startQueueTimeout: const Duration(hours: 1),
        // The status-0 handler starts a file-list run the fake never answers;
        // a short bound keeps connect() from waiting for its 20 s timeout.
        fileListRunTimeout: const Duration(milliseconds: 100),
      );
      final target = _device('B', 'soundcore Work B');
      c.devices = [target];

      ble.writes.clear();
      expect(await c.startRecord(), isTrue);
      expect(c.startQueued, isTrue);

      // The pending press belongs to the old link. `connect()` drops it
      // synchronously, before its first await (the one-hour timeout rules out
      // the expiry path).
      final connecting = c.connect(target);
      expect(c.startQueued, isFalse);
      expect(c.phase, AppPhase.connecting);

      await connecting;
      await pumpEventQueue();
      expect(c.connected, isTrue);
      expect(c.activeDevice?.id, 'B');

      // The previous take's transport final lands after B is connected. It
      // must not flush `0x18/82 01` on the new link.
      c.handleRealtimeStateForTesting(
        const RealtimeStreamState(
          fileId: fileId,
          path: path,
          bytesReceived: 320,
        ),
      );
      // Give a wrongly-queued flush time to run its probe and write.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await pumpEventQueue();
      expect(c.startQueued, isFalse);
      expect(_startRecordFrames(ble.writes), isEmpty);
      expect(c.recording, isFalse);
    });

    test('a busy-refused connect keeps the queued start', () async {
      final ble = _FakeBle();
      final c = await beginTransportFinalize(
        ble,
        startQueueTimeout: const Duration(hours: 1),
      );

      ble.writes.clear();
      expect(await c.startRecord(), isTrue);
      expect(c.startQueued, isTrue);

      // A refused connect never enters a new link, so the pending press still
      // belongs to the current one and must survive the refusal.
      c.phase = AppPhase.busy;
      await c.connect(_device('B', 'soundcore Work B'));

      expect(c.startQueued, isTrue);
      expect(c.errorMessage, '设备正忙，请稍后再试');
      expect(ble.connectCalls, 0);
      expect(c.activeDevice?.id, isNot('B'));
      expect(_startRecordFrames(ble.writes), isEmpty);
    });

    test(
      'dispose cancels a queued start before its flush timer runs',
      () async {
        final ble = _FakeBle();
        final c = await beginTransportFinalize(
          ble,
          startQueueTimeout: const Duration(hours: 1),
          autoDispose: false,
        );

        ble.writes.clear();
        expect(await c.startRecord(), isTrue);
        expect(c.startQueued, isTrue);

        // A path-less transport final schedules the flush through Timer.run;
        // dispose happens before that callback gets to run.
        c.handleRealtimeStateForTesting(
          const RealtimeStreamState(fileId: fileId, bytesReceived: 320),
        );
        c.dispose();
        expect(c.startQueued, isFalse);

        await pumpEventQueue();
        expect(_startRecordFrames(ble.writes), isEmpty);
        expect(
          ble.disconnectCalls,
          0,
          reason: 'dispose does not tear the link',
        );
      },
    );

    test('the shutdown adapter cancels a queued start', () async {
      final ble = _FakeBle();
      final c = await beginTransportFinalize(
        ble,
        startQueueTimeout: const Duration(hours: 1),
      );

      ble.writes.clear();
      expect(await c.startRecord(), isTrue);
      expect(c.startQueued, isTrue);

      // Same wiring as `main.dart`: shutdown leaves through forceDisconnect.
      final target = RecorderShutdownTarget(
        isRecordingOrPaused: () => c.shutdownMayNeedStop,
        stopRecord: c.stopRecord,
        disconnect: c.forceDisconnect,
        stopScan: c.stopScan,
        enterConnectingPhase: () => c.phase = AppPhase.connecting,
        isConnected: () => c.connected,
        changes: c,
        autoDeleteEnabled: () => c.autoDeleteDeviceRecordings,
        setAutoDeleteEnabled: (enabled) =>
            c.autoDeleteDeviceRecordings = enabled,
      );

      await target.disconnect();
      await pumpEventQueue();

      expect(c.startQueued, isFalse);
      expect(_startRecordFrames(ble.writes), isEmpty);
      expect(_stopRecordFrames(ble.writes), isEmpty);
      expect(c.connected, isFalse);
    });

    test('a queued start expires after startQueueTimeout', () async {
      final ble = _FakeBle();
      final c = _controller(
        ble,
        startQueueTimeout: const Duration(milliseconds: 60),
      );
      await c.startRecord();
      c.handleRealtimeStateForTesting(
        const RealtimeStreamState(
          active: true,
          fileId: fileId,
          path: path,
          bytesReceived: 320,
        ),
      );
      ble.emitStatus(0);
      await pumpEventQueue();
      await _until(() => c.phase == AppPhase.ready, reason: 'wire idle again');

      ble.writes.clear();
      expect(await c.startRecord(), isTrue);
      expect(c.startQueued, isTrue);

      await _until(() => !c.startQueued, reason: 'queue timeout');
      expect(c.errorMessage, contains('保存超时'));
      expect(c.errorMessage, contains('请稍后再开始'));
      expect(c.errorMessage, isNot(contains('TimeoutException')));
      expect(_startRecordFrames(ble.writes), isEmpty);
      expect(c.recording, isFalse);
    });

    test('pause stays available offline, resume/stop do not', () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      expect(await c.startRecord(), isTrue);
      c.connected = false;

      expect(c.canPauseRecording, isTrue);
      expect(c.canStopRecording, isFalse);
      expect(c.canResumeRecording, isFalse);
      expect(c.canStartRecording, isFalse);

      c.recording = false;
      expect(c.canPauseRecording, isFalse);
    });
  });

  group('connected unknown take at shutdown', () {
    test('run() sends exactly one stop before disconnecting', () async {
      final ble = _FakeBle();
      final c = _controller(ble)
        ..activeDevice = _device('A', 'soundcore Work')
        ..lastKnownDevice = _device('A', 'soundcore Work');
      await _dropLiveTake(c, ble);
      await _reconnect(c, ble);
      expect(c.shutdownMayNeedStop, isTrue);

      final target = RecorderShutdownTarget(
        isRecordingOrPaused: () => c.shutdownMayNeedStop,
        stopRecord: c.stopRecord,
        disconnect: c.forceDisconnect,
        stopScan: c.stopScan,
        enterConnectingPhase: () => c.phase = AppPhase.connecting,
        isConnected: () => c.connected,
        changes: c,
        autoDeleteEnabled: () => c.autoDeleteDeviceRecordings,
        setAutoDeleteEnabled: (enabled) =>
            c.autoDeleteDeviceRecordings = enabled,
      );
      final coordinator = AppShutdownCoordinator(
        target: target,
        stopBridge: () async {},
        totalBudget: const Duration(seconds: 2),
        maxStopWait: const Duration(milliseconds: 500),
        stopCap: const Duration(milliseconds: 300),
        disconnectCap: const Duration(milliseconds: 300),
        bridgeCap: const Duration(milliseconds: 100),
        reserve: const Duration(milliseconds: 200),
      );

      ble.writes.clear();
      ble.emitStopStatusOnStop = true;
      final outcome = await coordinator.run();

      expect(outcome.wasRecordingOrPaused, isTrue);
      expect(outcome.stopRequested, isTrue);
      expect(_stopRecordFrames(ble.writes), hasLength(1));
      expect(ble.disconnectCalls, 1);
      expect(c.connected, isFalse);
    });

    test('an offline unknown take is not stopped over a dead link', () async {
      final ble = _FakeBle();
      final c = _controller(ble)
        ..activeDevice = _device('A', 'soundcore Work')
        ..lastKnownDevice = _device('A', 'soundcore Work');
      await _dropLiveTake(c, ble);
      expect(c.connected, isFalse);
      expect(c.deviceTakeMayBeOpen, isTrue, reason: 'the take may still run');
      expect(MenuBarSnapshot.fromController(c).takeStateUnknown, isTrue);
      expect(
        c.shutdownMayNeedStop,
        isFalse,
        reason: 'without a link there is no way to send 0x18 00',
      );

      final target = RecorderShutdownTarget(
        isRecordingOrPaused: () => c.shutdownMayNeedStop,
        stopRecord: c.stopRecord,
        disconnect: c.forceDisconnect,
        stopScan: c.stopScan,
        enterConnectingPhase: () => c.phase = AppPhase.connecting,
        isConnected: () => c.connected,
        changes: c,
        autoDeleteEnabled: () => c.autoDeleteDeviceRecordings,
        setAutoDeleteEnabled: (enabled) =>
            c.autoDeleteDeviceRecordings = enabled,
      );
      final coordinator = AppShutdownCoordinator(
        target: target,
        stopBridge: () async {},
        totalBudget: const Duration(seconds: 2),
        maxStopWait: const Duration(milliseconds: 500),
        stopCap: const Duration(milliseconds: 300),
        disconnectCap: const Duration(milliseconds: 300),
        bridgeCap: const Duration(milliseconds: 100),
        reserve: const Duration(milliseconds: 200),
      );

      ble.writes.clear();
      ble.emitStopStatusOnStop = true;
      final outcome = await coordinator.run();

      expect(outcome.wasRecordingOrPaused, isFalse);
      expect(outcome.stopRequested, isFalse);
      expect(
        _stopRecordFrames(ble.writes),
        isEmpty,
        reason: 'a dead link must not pretend it stopped the device take',
      );
    });
  });

  group('connection guards', () {
    test('paused: connecting another device is refused', () async {
      final ble = _FakeBle();
      final c = _controller(ble)..activeDevice = _device('A', 'A');
      final fileId = _newFileId();
      await _beginPausedTake(c, ble, fileId);
      c.devices = [_device('B', 'B')];

      await c.connect(c.devices.single);
      expect(ble.connectCalls, 0);
      expect(c.errorMessage, '录音已暂停，请继续或结束当前录音');

      // Offline but paused: connectDeviceById reaches the same guard instead
      // of the already-connected no-op.
      ble.emitConnection(false);
      await _until(() => !c.connected, reason: 'offline');
      c.errorMessage = null;
      await c.connectDeviceById('B');
      expect(ble.connectCalls, 0);
      expect(c.errorMessage, '录音已暂停，请继续或结束当前录音');
    });

    test('a paused drop does not become an unknown-take lock', () async {
      final ble = _FakeBle();
      final c = _controller(ble)..activeDevice = _device('A', 'A');
      final fileId = _newFileId();
      await _beginPausedTake(c, ble, fileId);

      ble.emitConnection(false);
      await _until(() => !c.connected, reason: 'offline');

      expect(c.recordingPaused, isTrue);
      expect(c.deviceTakeMayBeOpen, isFalse);
      expect(MenuBarSnapshot.fromController(c).takeStateUnknown, isFalse);

      // The paused reconnect guard still applies after the drop.
      expect(c.shutdownMayNeedStop, isTrue, reason: 'paused still needs stop');
    });

    test('Wi-Fi export refuses every connect path without BLE calls', () async {
      final ble = _FakeBle();
      final c = _controller(ble)
        ..connected = false
        ..devices = [_device('B', 'B')]
        ..lastKnownDevice = _device('B', 'B');

      c.exportProgress = ExportProgress(phase: ExportPhase.transferring);
      await c.connectDeviceById('B');
      expect(ble.connectCalls, 0);
      expect(c.errorMessage, '正在导出录音，暂时无法连接设备');

      c.errorMessage = null;
      await c.connect(c.devices.single);
      expect(ble.connectCalls, 0);
      expect(c.errorMessage, '正在导出录音，暂时无法连接设备');

      c.errorMessage = null;
      await c.connectBoundDevice();
      expect(ble.connectCalls, 0);
      expect(c.errorMessage, '正在导出录音，暂时无法连接设备');

      // awaitJoin is still a Wi-Fi session even though it is not transferring.
      c.errorMessage = null;
      c.exportProgress = ExportProgress(phase: ExportPhase.awaitJoin);
      await c.connectDeviceById('B');
      expect(ble.connectCalls, 0);
      expect(c.errorMessage, '正在导出录音，暂时无法连接设备');

      // A busy device is refused with its own message.
      c.errorMessage = null;
      c.exportProgress = ExportProgress();
      c.phase = AppPhase.busy;
      await c.connectDeviceById('B');
      expect(ble.connectCalls, 0);
      expect(c.errorMessage, '设备正忙，请稍后再试');
    });
  });

  group('wire error status', () {
    test(
      'a failed write rolls back its own status and maps the raw exception',
      () async {
        final ble = _FakeBle()
          ..deviceInfoRecording = null
          ..startRecordError = _RawWireError('Bad state: write failed');
        final c = _controller(ble)..statusMessage = '上一个状态';

        await c.startRecord();

        expect(c.errorMessage, '设备通信中断，请重新连接');
        expect(
          c.errorMessage,
          isNot(contains('write failed')),
          reason: 'the raw transport text stays in the app log',
        );
        expect(c.errorMessage, isNot(contains('Bad state')));
        expect(c.statusMessage, '上一个状态');
        expect(c.recording, isFalse);
      },
    );

    test('a Chinese wire reason keeps its cause and gains an action', () async {
      final ble = _FakeBle()
        ..deviceInfoRecording = null
        ..startRecordError = _RawWireError('Bad state: 设备拒绝开始录音');
      final c = _controller(ble);

      await c.startRecord();

      expect(c.errorMessage, '设备拒绝开始录音。请重试或重新连接设备。');
      expect(c.errorMessage, isNot(contains('Bad state')));
    });
  });

  group('take identity restart', () {
    test('a restored live take never claims menu ownership or new keys',
        () async {
      final journalDir =
          await Directory.systemTemp.createTemp('anker_r2_ident_');
      final journal = File(p.join(journalDir.path, 'take_identity.json'));
      final store1 = TakeIdentityStore(debugFile: journal);
      await store1.load();
      final ble1 = _FakeBle();
      final c1 = _controller(
        ble1,
        autoDispose: false,
        takeIdentityStore: store1,
      );
      final fileId = _newFileId();

      ble1.deviceInfoRecording = false;
      await c1.startRecord();
      ble1.emitRecordStatus(fileId);
      await _until(
        () => c1.realtimeState.active && c1.realtimeState.fileId == fileId,
        reason: 'the first process goes live',
      );
      final token = c1.realtimeState.takeToken;
      expect(token, isNotNull);
      await store1.flush();
      // Crash without a stop: the journal keeps the live identity.
      c1.dispose();
      await store1.close();

      // A new controller over the same durable identity. The menu must not
      // resurrect the previous process's take as this process's recording.
      final store2 = TakeIdentityStore(debugFile: journal);
      await store2.load();
      expect(store2.loadFailed, isFalse);
      expect(store2.latestResumableAppTake()?.token, token);
      addTearDown(() async {
        await store2.close();
        try {
          await journalDir.delete(recursive: true);
        } catch (_) {}
      });
      final ble2 = _FakeBle();
      final c2 = _controller(ble2, takeIdentityStore: store2);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final snapshot = MenuBarSnapshot.fromController(c2);
      expect(snapshot.recording, isFalse);
      expect(snapshot.paused, isFalse);
      expect(snapshot.canStart, isTrue);
      expect(snapshot.canStop, isFalse);
      expect(snapshot.canResume, isFalse);
      expect(
        snapshot.toJson().keys,
        hasLength(25),
        reason: 'the restored identity must not add a menu key',
      );
    });
  });
}

// ── helpers ──────────────────────────────────────────────────────────────

final List<int> _usedFileIds = [];
int _fileIdCounter = 0;

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  final id = seconds + 2000 + _fileIdCounter++;
  _usedFileIds.add(id);
  return id;
}

ScannedDevice _device(String id, String name) =>
    ScannedDevice(id: id, name: name, rssi: -40);

RecorderController _controller(
  _FakeBle ble, {
  Duration startQueueTimeout = const Duration(seconds: 6),
  Duration fileListRunTimeout = const Duration(seconds: 20),
  bool autoDispose = true,
  TakeIdentityStore? takeIdentityStore,
}) {
  final controller = RecorderController(
    loadPersistedState: false,
    ble: ble,
    takeIdentityStore: takeIdentityStore,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    startQueueTimeout: startQueueTimeout,
    fileListRunTimeout: fileListRunTimeout,
  );
  // No device answers the ECDH handshake in tests.
  controller.encryptReady = true;
  controller.connected = true;
  // The save-gate cases in this file observe the real finalize/pull
  // conversion (they hold it open and wait for its failure copy), so keep
  // automatic WAV on.
  controller.autoGenerateWav = true;
  // A test that disposes the controller itself must not be disposed again.
  if (autoDispose) addTearDown(controller.dispose);
  return controller;
}

/// One connected link to device A that already reports [firmware].
///
/// Callers must `await pumpEventQueue()` and confirm
/// `infoForDevice('A')?.firmwareVersion` before asserting copy: a dropped
/// device_info would otherwise silently turn every expectation into the
/// 「设备固件版本未能识别」 fallback.
RecorderController _pairingControllerWithFirmware(
  _FakeBle ble,
  String firmware,
) {
  final controller = _controller(ble)
    ..activeDevice = _device('A', 'soundcore Work');
  ble.emitDeviceInfo(false, firmware: firmware);
  return controller;
}

/// App start → 1A06 (+ optional seeded export) → pause.
Future<void> _beginPausedTake(
  RecorderController c,
  _FakeBle ble,
  int fileId,
) async {
  await c.startRecord();
  expect(c.recording, isTrue);
  ble.emitRecordStatus(fileId);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    reason: 'realtime active for $fileId',
  );
  await c.pauseRecord();
  await _until(() => c.recordingPaused, reason: 'paused');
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

/// Start a live App take, then drop the BLE link under it.
Future<void> _dropLiveTake(RecorderController c, _FakeBle ble) async {
  await c.startRecord();
  expect(c.recording, isTrue);
  ble.emitConnection(false);
  await _until(() => !c.connected, reason: 'offline');
  expect(c.recording, isFalse);
  expect(c.deviceTakeMayBeOpen, isTrue);
}

/// Restore the same link without a full `connect()` generation.
Future<void> _reconnect(RecorderController c, _FakeBle ble) async {
  ble.connectedFlag = true;
  ble.emitConnection(true);
  await _until(() => c.connected, reason: 'back online');
}

/// Read the persisted device JSON once the expected device id was written.
Future<Map<String, dynamic>> _readPersistedDevice(
  File file,
  String expectedId,
) async {
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (true) {
    try {
      if (await file.exists()) {
        final map =
            jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        final device = map['device'];
        if (device is Map && device['id'] == expectedId) return map;
      }
    } catch (_) {}
    if (DateTime.now().isAfter(deadline)) {
      fail('bound_device.json never contained device $expectedId');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<File> _exportFile(int fileId) async => File(_testRoot.exportPath(fileId));

Future<File> _keyStoreFile() async => _testRoot.fileKeysFile;

/// Runs a real ECDH handshake against the fake device, starts a live take for
/// [fileId] and feeds it one keyed 160 B slice.
///
/// A keyed session is required: `resumeCurrentFile` only re-arms an encrypted
/// live take, and under take identity a pre-seeded plaintext export plus a stale key store
/// entry opens fresh without a decryptor.
Future<({Uint8List fileKey, Uint8List nonce})> _beginKeyedLiveTake(
  RecorderController c,
  _FakeBle ble,
  int fileId,
) async {
  final device = DeviceCrypto()..ensureKeyPair();
  ble.ecdhDevice = device;
  final ready = await c.establishEncryptSession(
    timeout: const Duration(seconds: 2),
  );
  expect(ready, isTrue, reason: 'the fake device answered the ECDH handshake');
  final sessionKey = ble.handshakeSessionKey;
  expect(sessionKey, hasLength(32));

  await c.startRecord();
  expect(c.recording, isTrue);
  ble.emitRecordStatus(fileId);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    reason: 'realtime active for $fileId',
  );

  final crypto = DeviceCrypto()..sessionKey = sessionKey;
  final fileKey = _bytes(0x40, 32);
  final nonce = _bytes(0x50, 16);
  ble.emitPacket(
    _fileHeadPacket(
      fileId: fileId,
      fileSize: 0,
      crypto: crypto,
      fileKey: fileKey,
      nonce: nonce,
      sessionNonce: _bytes(0x60, 16),
    ),
  );
  await pumpEventQueue();
  ble.emitPacket(
    _encryptedSlice(0, _plainFrame(0), fileKey: fileKey, nonce: nonce),
  );
  await _until(
    () => c.realtimeState.bytesReceived == 160,
    reason: 'the keyed slice for $fileId is written',
  );
  return (fileKey: fileKey, nonce: nonce);
}

/// Deterministic test bytes: [seed] + [length] positions.
Uint8List _bytes(int seed, int length) => Uint8List.fromList(
  List<int>.generate(length, (i) => (seed + i * 13) & 0xFF),
);

/// One 160-byte plaintext Opus frame (CELT TOC 0xbc + deterministic payload).
Uint8List _plainFrame(int seq) {
  final out = Uint8List(160);
  for (var i = 0; i < out.length; i++) {
    out[i] = (0xbc + i + seq * 17) & 0xFF;
  }
  out[0] = 0xbc;
  return out;
}

/// One `1A/08` slice carrying [plain] under the per-file AES-CTR stream.
DecodedPacket _encryptedSlice(
  int seq,
  Uint8List plain, {
  required Uint8List fileKey,
  required Uint8List nonce,
}) {
  final cipher = AesCtrStreamDecrypt(
    fileKey: fileKey,
    nonce: nonce,
  ).decryptChunk(plain, seq);
  if (cipher == null) throw StateError('test AES-CTR encryption failed');
  final raw = Uint8List(9 + 4 + 1 + 160);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw.setRange(14, 174, cipher);
  return _packet(RxCmd.transportType, RxCmd.fileSliceId, raw: raw);
}

/// A real encrypted `1A/07` file head (97 bytes on the wire).
DecodedPacket _fileHeadPacket({
  required int fileId,
  required int fileSize,
  required DeviceCrypto crypto,
  required Uint8List fileKey,
  required Uint8List nonce,
  required Uint8List sessionNonce,
}) {
  final sessionKey = crypto.sessionKey;
  if (sessionKey == null || sessionKey.length != 32) {
    throw StateError('test crypto needs a 32-byte session key');
  }
  final material = Uint8List.fromList([
    ...utf8.encode(DeviceCrypto.fileKeyMagic),
    ...fileKey,
  ]);
  final wrapped = DeviceCrypto.aesCtrDecrypt(
    data: material,
    key: sessionKey,
    iv: sessionNonce,
  );
  if (wrapped == null) throw StateError('test file-key wrap failed');
  final payload = Uint8List(87);
  payload.setRange(0, 4, u32Le(fileId));
  payload.setRange(4, 8, u32Le(fileSize));
  payload.setRange(8, 24, nonce);
  payload.setRange(24, 70, wrapped);
  payload.setRange(70, 86, sessionNonce);
  payload[86] = 0;
  final total = 10 + payload.length; // header + payload + checksum = 97
  final body = <int>[
    0x09, 0xFF, 0x00, 0x00, 0x01, //
    RxCmd.transportType, RxCmd.fileHeadId,
    total & 0xFF, (total >> 8) & 0xFF,
    ...payload,
  ];
  final raw = Uint8List.fromList([...body, ProtocolFrame.checksum(body)]);
  return _packet(
    RxCmd.transportType,
    RxCmd.fileHeadId,
    payload: payload,
    raw: raw,
  );
}

DecodedPacket _packet(
  int cmdType,
  int cmdId, {
  Uint8List? raw,
  Uint8List? payload,
}) =>
    DecodedPacket(
      raw: raw ?? Uint8List(0),
      statusByte: 1,
      cmdType: cmdType,
      cmdId: cmdId,
      payload: payload ?? Uint8List(0),
    );

Future<void> _removeKeyEntries() async {
  if (_usedFileIds.isEmpty) return;
  final store = await _keyStoreFile();
  if (!await store.exists()) return;
  try {
    final decoded = jsonDecode(await store.readAsString());
    if (decoded is! Map) return;
    final all = decoded.map((key, value) => MapEntry('$key', value));
    var changed = false;
    for (final id in _usedFileIds) {
      if (all.remove('$id') != null) changed = true;
    }
    if (changed) await store.writeAsString(jsonEncode(all));
  } catch (_) {}
}

bool _frameEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

List<List<int>> _startRecordFrames(List<List<int>> frames) =>
    frames.where((f) => _frameEquals(f, DeviceCommands.startRecord())).toList();

List<List<int>> _stopRecordFrames(List<List<int>> frames) =>
    frames.where((f) => _frameEquals(f, DeviceCommands.stopRecord())).toList();

List<List<int>> _bindFrames(List<List<int>> frames) => frames
    .where((f) => f.length >= 10 && f[5] == 0x0B && f[6] == 0x87)
    .toList();

List<List<int>> _resetFrames(List<List<int>> frames) =>
    frames.where((f) => f.length >= 7 && f[5] == 0x01 && f[6] == 0xB8).toList();

/// 0x1A/0x07 realtime file transport requests (start or re-arm).
List<List<int>> _transportFrames(List<List<int>> frames) => frames
    .where((f) => f.length >= 10 && f[5] == 0x1A && f[6] == 0x07)
    .toList();

class _RawWireError implements Exception {
  _RawWireError(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Minimal BleService stand-in: records writes and injects packets.
class _FakeBle extends FakeBleServiceBase {
  final _scanResults = StreamController<List<ScannedDevice>>.broadcast();
  final List<List<int>> writes = [];

  /// Holds `connect()` inside the handshake so a test can inspect the
  /// connecting window. Completing it lets the controller finish the link.
  Completer<void>? connectGate;

  /// `null` means "never answer getDeviceInfo" (probe timeout).
  bool? deviceInfoRecording = false;
  bool throwOnStartTransport = false;
  bool throwOnStartRecord = false;

  /// When set, `0x2E/01` is answered with this test device's ECDH public key
  /// and shared secret (real secp256r1). Left null, the fake refuses the
  /// handshake so unrelated tests do not run a pointless crypto session.
  DeviceCrypto? ecdhDevice;

  /// When true, `0x2E/01` is accepted but never answered: the handshake future
  /// hits its own timeout instead of the fake's usual refusal or the wire
  /// transport deadline.
  bool silentEncryptHandshake = false;

  /// HKDF session key derived from the last answered handshake (both sides use
  /// it to wrap/unwrap the per-file key).
  Uint8List? handshakeSessionKey;

  /// Thrown by `writeCommand` for 0x18/0x82 01. Lets a test surface an
  /// arbitrary exception shape (e.g. a pre-prefixed transport message).
  Object? startRecordError;

  /// Emit a production-shaped `0x18/0x82` status-0 frame after our own stop.
  bool emitStopStatusOnStop = false;

  /// Emit a `0x18/0x82` status-1 frame while the next start command is still
  /// in flight, simulating the device ACK racing `resumeRecord`'s await.
  bool emitStatusOneOnStartRecord = false;

  int connectCalls = 0;
  int disconnectCalls = 0;
  int startScanCalls = 0;
  int stopScanCalls = 0;

  @override
  Stream<List<ScannedDevice>> get scanResults => _scanResults.stream;

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnecting => false;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    // No device answers the ECDH handshake by default; fail fast instead of
    // 12 s.
    if (frame.length >= 7 && frame[5] == 0x2E && frame[6] == 0x01) {
      if (silentEncryptHandshake) return; // accepted, never answered
      final device = ecdhDevice;
      if (device == null) throw StateError('no ECDH in tests');
      // The App public key is the 65-byte payload right after the 9-byte
      // header; the reply carries the device public key at 9 and the ECDH
      // shared secret at 74 (Feishu EncryptMessageDispatch shape).
      final appPub = Uint8List.fromList(frame.sublist(9, 74));
      final shared = device.computeEcdhShared(appPub);
      if (shared == null) throw StateError('bad App ECDH public key');
      final raw = Uint8List(106);
      raw.setRange(9, 74, device.ensureKeyPair());
      raw.setRange(74, 106, shared);
      handshakeSessionKey = DeviceCrypto.hkdfSha256(
        ikm: shared,
        salt: Uint8List.fromList(const [1, 2, 3]),
        info: Uint8List.fromList(const [1, 2, 3]),
        length: 32,
      );
      scheduleMicrotask(() {
        if (packetController.isClosed) return;
        packetController.add(
          DecodedPacket(
            raw: raw,
            statusByte: 1,
            cmdType: RxCmd.encryptType,
            cmdId: RxCmd.encryptHandshakeId,
            payload: Uint8List(0),
          ),
        );
      });
      return;
    }
    if (throwOnStartRecord &&
        _frameEquals(frame, DeviceCommands.startRecord())) {
      throw StateError('写失败');
    }
    final startError = startRecordError;
    if (startError != null &&
        _frameEquals(frame, DeviceCommands.startRecord())) {
      startRecordError = null;
      throw startError;
    }
    if (throwOnStartTransport &&
        frame.length >= 7 &&
        frame[5] == 0x1A &&
        frame[6] == 0x07) {
      throw StateError('写失败');
    }
    writes.add(List<int>.from(frame));
    if (emitStatusOneOnStartRecord &&
        _frameEquals(frame, DeviceCommands.startRecord())) {
      emitStatusOneOnStartRecord = false;
      // Deliver the ACK while `_sendChecked` is still awaiting this write, then
      // yield to the event loop so the packet is processed inside the resume
      // window (not after `resumeRecord` already applied its own status).
      scheduleMicrotask(() => emitStatus(1));
      await Future<void>.delayed(Duration.zero);
    }
    if (emitStopStatusOnStop &&
        _frameEquals(frame, DeviceCommands.stopRecord())) {
      emitStopStatusOnStop = false;
      scheduleMicrotask(() => emitStopStatusWithDuration(1));
    }
    if (_frameEquals(frame, DeviceCommands.getDeviceInfo())) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        scheduleMicrotask(() => emitDeviceInfo(recording));
      }
    }
  }

  @override
  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {
    connectCalls++;
    final gate = connectGate;
    if (gate != null) await gate.future;
    connectedFlag = true;
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
    connectedFlag = false;
  }

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    startScanCalls++;
  }

  @override
  Future<void> stopScan() async {
    stopScanCalls++;
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
    await _scanResults.close();
  }

  void emitPacket(DecodedPacket packet) {
    if (packetController.isClosed) return;
    packetController.add(packet);
  }

  void emitScan(List<ScannedDevice> devices) {
    _scanResults.add(devices);
  }

  void emitDeviceInfo(
    bool recording, {
    int batteryRaw = 8,
    int? boxBatteryRaw,
    int? rxSeq,
    String? firmware,
  }) {
    final raw = Uint8List(66);
    raw[9] = 0; // connect status
    raw[10] = batteryRaw & 0xFF; // battery bucket → (raw + 1) * 10 %
    raw[11] = 1; // charging
    if (firmware != null) {
      // parsePacket reads the firmware as five ASCII bytes at raw[12..16];
      // setRange's end is exclusive, so 12→17 writes exactly five.
      assert(firmware.length == 5, 'the device reports a 5-byte dd.dd string');
      raw.setRange(12, 17, ascii.encode(firmware));
    }
    raw[47] = (boxBatteryRaw ?? 0) & 0xFF;
    raw[59] = recording ? 1 : 0;
    packetController.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: 0x01,
        cmdId: 0x01,
        payload: Uint8List(0),
        rxSeq: rxSeq,
      ),
    );
  }

  /// Firmware 04.92 stop shape: `00 01 <duration u32 LE> 00 00 00 00`.
  void emitStopStatusWithDuration(int seconds) {
    final payload = Uint8List(10)
      ..[0] = 0x00
      ..[1] = 0x01
      ..setRange(2, 6, u32Le(seconds))
      ..fillRange(6, 10, 0);
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x18,
        cmdId: 0x82,
        payload: payload,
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

  /// `0x18/0x82` status frame: 0 stop, 1 recording, 2 pause.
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

  /// `0x0B` pairing ACK. Firmware 04.92 models success as an empty payload;
  /// 03.56+ answers with a lone `FF` (still under a success status byte) and
  /// 0x88 is the device's bind confirmation. Defaults keep the old shape.
  void emitBindAck({
    required bool success,
    int cmdId = 0x87,
    List<int> payload = const [],
  }) {
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: success ? 1 : 0,
        cmdType: 0x0B,
        cmdId: cmdId,
        payload: Uint8List.fromList(payload),
      ),
    );
  }
}
