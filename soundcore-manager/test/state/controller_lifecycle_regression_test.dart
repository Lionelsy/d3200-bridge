// Regression coverage for the recording lifecycle and data ownership rules.
//
// Everything here is offline: a real RecorderController is driven through a
// scripted BLE service, a fake ASR client and an isolated application root.
// No device, socket, local port or system notification channel is touched.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/platform/app_shutdown.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/export_catalog.dart';
import 'package:anker_recorder/state/legacy_stt_provider.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/self_test.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

late AppTestRoot _root;
late File _journalFile;
late Directory _settingsDir;
late Directory _exportsDir;

const String _deviceId = 'DEV-LIFECYCLE';
final DateTime _fixedNow = DateTime.now();
int _fileIdCounter = 0;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('lifecycle_regression_');
    _journalFile = File(
      p.join(_root.root.path, 'AnkerRecorder', 'take_identity.json'),
    );
    _settingsDir = await Directory.systemTemp.createTemp(
      'lifecycle_regression_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'app_settings.json'),
    );
    DeviceStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'bound_device.json'),
    );
  });

  tearDownAll(() async {
    TranscriptStore.debugLoadGate = null;
    AppSettingsStore.debugFileOverride = null;
    DeviceStore.debugFileOverride = null;
    try {
      await _settingsDir.delete(recursive: true);
    } catch (_) {}
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    TranscriptStore.debugLoadGate = null;
    try {
      await TranscriptStore.debugDrainPendingWrites();
    } catch (_) {}
    _exportsDir = _root.exportsDir;
    _deletePath(_exportsDir);
    _deletePath(_root.transcriptsFile);
    _deletePath(File('${_root.transcriptsFile.path}.tmp'));
    _deletePath(_journalFile);
    _deletePath(File('${_journalFile.path}.bak'));
    final settings = AppSettingsStore.debugFileOverride!;
    if (settings.existsSync()) settings.deleteSync();
    final device = DeviceStore.debugFileOverride!;
    if (device.existsSync()) device.deleteSync();
    await _exportsDir.create(recursive: true);
  });

  group('start acknowledgement identity', () {
    test(
      'a status-1 acknowledgement during the start write stays app owned',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle();
        final c = _controller(ble, store: store);
        ble.armNextStartHold();
        final start = c.startRecord();
        await ble.startWriteEntered.timeout(const Duration(seconds: 3));
        ble.emitStatus(1);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        ble.releaseStartWrite();
        expect(await start, isTrue);

        expect(
          store.takes.where((t) => t.owner == TakeOwner.device),
          isEmpty,
          reason: 'a status-1 ACK for the app start is not a device take',
        );
        expect(
          store.takes.where((t) => t.token < 0),
          isEmpty,
          reason:
              'no negative device token may be minted during the start write',
        );
        expect(
          store.takes.where((t) => t.owner == TakeOwner.app && t.token > 0),
          isNotEmpty,
          reason: 'a successful app start registers one positive app token',
        );
        expect(c.recording, isTrue);
      },
    );

    test(
      'a file announcement during the start write binds the app take',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle();
        final c = _controller(ble, store: store);
        final fileId = _newFileId();

        ble.armNextStartHold();
        final start = c.startRecord();
        await ble.startWriteEntered.timeout(const Duration(seconds: 3));
        ble.emitRecordStatus(fileId);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        ble.releaseStartWrite();
        expect(await start, isTrue);

        await _until(
          () => c.realtimeState.active && c.realtimeState.fileId == fileId,
          reason: 'realtime stream active for $fileId',
        );
        expect(
          c.realtimeState.takeToken,
          greaterThan(0),
          reason: 'the live stream must use the positive app token',
        );
        expect(
          store.takes.where((t) => t.token < 0),
          isEmpty,
          reason: 'the 1A06 during the start write belongs to the app take',
        );
        expect(store.identityForFile(fileId)?.owner, TakeOwner.app);
        expect(store.identityForFile(fileId)?.token, c.realtimeState.takeToken);
      },
    );

    test(
      'a probe-timeout start keeps an in-flight announcement on the app token',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle(probeRecording: null);
        final c = _controller(
          ble,
          store: store,
          probeTimeout: const Duration(milliseconds: 60),
        );
        final fileId = _newFileId();
        ble.armNextStartHold();
        final start = c.startRecord();
        await ble.startWriteEntered.timeout(const Duration(seconds: 3));
        ble.emitRecordStatus(fileId);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        ble.releaseStartWrite();
        expect(await start, isTrue);

        await _until(
          () => c.realtimeState.active && c.realtimeState.fileId == fileId,
          reason: 'realtime stream active for $fileId',
        );
        expect(
          c.realtimeState.takeToken,
          greaterThan(0),
          reason:
              'a successful app start owns its acknowledgement even when '
              'the idle probe timed out',
        );
        expect(store.takes.where((t) => t.token < 0), isEmpty);
        expect(store.identityForFile(fileId)?.owner, TakeOwner.app);
      },
    );

    test(
      'a failed start write leaves a delayed announcement as a device take',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle();
        final c = _controller(ble, store: store);
        final fileId = _newFileId();

        ble.armNextStartHold();
        final start = c.startRecord();
        await ble.startWriteEntered.timeout(const Duration(seconds: 3));
        ble.releaseStartWrite(fail: true);
        expect(await start, isFalse);
        expect(c.recording, isFalse);

        ble.emitRecordStatus(fileId);
        await _until(
          () => c.recording,
          reason: 'delayed frame starts a device take',
        );
        expect(
          store.takes.where((t) => t.owner == TakeOwner.app && t.token > 0),
          isEmpty,
          reason: 'a failed 01 never created an app take token',
        );
        expect(
          store.takes.where((t) => t.owner == TakeOwner.device),
          isNotEmpty,
          reason: 'the delayed frame is captured as a device-owned take',
        );
      },
    );

    test(
      'a failed start write replays a deferred status-1 frame as device owned',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle();
        final c = _controller(ble, store: store);
        final fileId = _newFileId();

        ble.armNextStartHold();
        final start = c.startRecord();
        await ble.startWriteEntered.timeout(const Duration(seconds: 3));
        ble.emitRecordStatus(fileId);
        await _pumpReal(const Duration(milliseconds: 40));
        ble.releaseStartWrite(fail: true);
        expect(await start, isFalse);

        await _until(
          () => c.recording,
          reason:
              'the deferred announcement is replayed after the failed write',
        );
        expect(
          store.takes.where((t) => t.owner == TakeOwner.app && t.token > 0),
          isEmpty,
          reason: 'a failed 01 never creates an app token',
        );
        expect(
          store.takes.where((t) => t.owner == TakeOwner.device),
          isNotEmpty,
          reason: 'the deferred frame becomes a device-owned take',
        );
        expect(store.identityForFile(fileId)?.owner, TakeOwner.device);
      },
    );

    test(
      'a device_info recording poll during the start write stays app owned',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle();
        final c = _controller(ble, store: store);

        ble.armNextStartHold();
        final start = c.startRecord();
        await ble.startWriteEntered.timeout(const Duration(seconds: 3));
        ble.emitDeviceInfo(true);
        await _pumpReal(const Duration(milliseconds: 40));
        ble.releaseStartWrite();
        expect(await start, isTrue);

        expect(c.recording, isTrue);
        expect(
          store.takes.where((t) => t.owner == TakeOwner.device),
          isEmpty,
          reason:
              'a device_info poll is not a device-key take during app start',
        );
        expect(
          store.takes.where((t) => t.token < 0),
          isEmpty,
          reason: 'no negative token may be minted for the app start',
        );
        expect(
          store.takes.where((t) => t.owner == TakeOwner.app && t.token > 0),
          isNotEmpty,
        );
      },
    );

    test(
      'long-pause resume keeps a file announcement on the app take',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle();
        final c = _controller(ble, store: store);
        final fileId = _newFileId();

        final token = await _beginAppTake(c, ble, fileId, slices: 1);
        await c.pauseRecord();
        ble.emitStatus(2);
        await _until(() => c.recordingPaused, reason: 'paused');
        await _settleLongPauseByIdleFinalize(c);
        expect(c.realtimeState.active, isFalse);
        expect(c.activeTakeStartedAt, isNull);
        ble.emitConnection(false);
        await _until(() => !c.connected, reason: 'link dropped');
        ble.emitConnection(true);
        await _until(() => c.connected, reason: 'link restored');
        c.encryptReady = true;
        expect(c.recordingPaused, isTrue);
        expect(store.identityForToken(token)?.phase, TakePhase.paused);

        ble.armNextStartHold();
        final resume = c.resumeRecord();
        await ble.startWriteEntered.timeout(const Duration(seconds: 3));
        ble.emitRecordStatus(fileId);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        ble.releaseStartWrite();
        await resume;
        await _until(
          () => c.realtimeState.active && c.realtimeState.fileId == fileId,
          reason: 'the announcement after resume reopens the live stream',
        );

        expect(c.recording, isTrue);
        expect(
          store.takes.where((t) => t.owner == TakeOwner.device),
          isEmpty,
          reason: 'a resume announcement is not a new device take',
        );
        expect(store.identityForFile(fileId)?.owner, TakeOwner.app);
        expect(store.identityForToken(token)?.token, token);
        expect(
          c.realtimeState.active,
          isTrue,
          reason: 'the announcement after resume opens the live stream again',
        );
        expect(
          c.realtimeState.takeToken,
          token,
          reason: 'the resumed live stream stays on the paused app take',
        );
      },
    );

    test(
      'long-pause resume keeps a status-1 acknowledgement on the app take',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle();
        final c = _controller(ble, store: store);
        final fileId = _newFileId();

        final token = await _beginAppTake(c, ble, fileId, slices: 1);
        await _settleLongPause(c, ble, fileId, token);
        ble.emitConnection(false);
        await _until(() => !c.connected, reason: 'link dropped');
        ble.emitConnection(true);
        await _until(() => c.connected, reason: 'link restored');
        c.encryptReady = true;

        ble.armNextStartHold();
        final resume = c.resumeRecord();
        await ble.startWriteEntered.timeout(const Duration(seconds: 3));
        ble.emitStatus(1);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        ble.releaseStartWrite();
        await resume;
        await Future<void>.delayed(const Duration(milliseconds: 60));

        expect(c.recording, isTrue);
        expect(
          store.takes.where((t) => t.owner == TakeOwner.device),
          isEmpty,
          reason: 'the resume acknowledgement belongs to the paused app take',
        );
        expect(store.takes.where((t) => t.token < 0), isEmpty);
        expect(store.identityForFile(fileId)?.owner, TakeOwner.app);
        expect(
          c.realtimeState.active,
          isFalse,
          reason:
              'a bare status-1 acknowledgement has no file to open a stream',
        );
        expect(
          c.realtimeState.takeToken,
          anyOf(isNull, greaterThan(0)),
          reason: 'no negative device token may appear on the resumed app take',
        );
      },
    );

    test(
      'a stop frame during the resume write does not revive recording',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle();
        final c = _controller(ble, store: store);
        final fileId = _newFileId();

        final token = await _beginAppTake(c, ble, fileId, slices: 1);
        await _settleLongPause(c, ble, fileId, token);
        ble.armNextStartHold();
        final resume = c.resumeRecord();
        await ble.startWriteEntered.timeout(const Duration(seconds: 3));
        ble.emitStatus(0);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        ble.releaseStartWrite();
        await resume;
        await Future<void>.delayed(const Duration(milliseconds: 40));

        expect(
          c.recording,
          isFalse,
          reason:
              'a stop frame received while the resume is in flight wins over '
              'the late resume acknowledgement',
        );
        expect(c.recordingPaused, isFalse);
      },
    );

    test(
      'stop requested during the resume write leaves recording stopped',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle();
        final c = _controller(ble, store: store);
        final fileId = _newFileId();

        final token = await _beginAppTake(c, ble, fileId, slices: 1);
        await _settleLongPause(c, ble, fileId, token);
        final startsBefore = ble.startWrites;
        final stopsBefore = ble.stopWrites;
        ble.writes.clear();
        ble.armNextStartHold();
        final resume = c.resumeRecord();
        await ble.startWriteEntered.timeout(const Duration(seconds: 3));
        final stop = c.stopRecord();
        await Future<void>.delayed(const Duration(milliseconds: 30));
        ble.releaseStartWrite();
        await resume;
        await stop;
        await _until(
          () => ble.stopWrites - stopsBefore >= 1,
          reason: 'the stop command must reach the wire',
        );
        await Future<void>.delayed(const Duration(milliseconds: 40));

        expect(
          ble.startWrites - startsBefore,
          1,
          reason: 'only the resume 01 was written',
        );
        expect(
          ble.stopWrites - stopsBefore,
          1,
          reason: 'exactly one stop command was written',
        );
        expect(
          c.recording,
          isFalse,
          reason:
              'stop requested during the resume window must not be undone by '
              'the late resume acknowledgement',
        );
      },
    );

    test('concurrent resume calls send only one start command', () async {
      final store = _newStore();
      await store.load();
      final ble = _newBle();
      final c = _controller(ble, store: store);
      final fileId = _newFileId();

      final token = await _beginAppTake(c, ble, fileId, slices: 1);
      await _settleLongPause(c, ble, fileId, token);
      final startsBefore = ble.startWrites;
      ble.writes.clear();
      ble.armNextStartHold();
      final first = c.resumeRecord();
      await ble.startWriteEntered.timeout(const Duration(seconds: 3));
      final second = c.resumeRecord();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      ble.releaseStartWrite();
      await first;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      // A buggy implementation queues a second start write; release any gate
      // it reaches so the observation can complete deterministically.
      ble.releaseAllHeldStartWrites();
      await second;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      ble.releaseAllHeldStartWrites();

      expect(
        ble.startWrites - startsBefore,
        1,
        reason: 'concurrent resume requests must be single-flight',
      );
    });
  });

  group('take open latch across transport and device boundaries', () {
    test(
      'a stop proof during the start write still leaves a stoppable take',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle();
        final c = _controller(ble, store: store);
        ble.armNextStartHold();
        final start = c.startRecord();
        await ble.startWriteEntered.timeout(const Duration(seconds: 3));
        ble.emitStatus(0);
        await _pumpReal(const Duration(milliseconds: 40));
        ble.releaseStartWrite();
        await start;
        await _pumpReal(const Duration(milliseconds: 60));

        ble.emitStopStatusOnStop = true;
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
          totalBudget: const Duration(milliseconds: 800),
          maxStopWait: const Duration(milliseconds: 200),
          stopCap: const Duration(milliseconds: 100),
          disconnectCap: const Duration(milliseconds: 100),
          bridgeCap: const Duration(milliseconds: 50),
          reserve: const Duration(milliseconds: 200),
        );
        final outcome = await coordinator.run();
        final stops = ble.stopWrites;
        final requestedStop = outcome.stopRequested;
        final latchedAfterStop = c.shutdownMayNeedStop;
        c.dispose();

        expect(
          stops,
          greaterThanOrEqualTo(1),
          reason:
              'a successful 01 that raced a status-0 proof may still have '
              'started the device take; exiting or rolling it back must send '
              '0x18/82 00',
        );
        expect(
          requestedStop,
          isTrue,
          reason: 'the shutdown coordinator must request the stop command',
        );
        expect(
          latchedAfterStop,
          isFalse,
          reason: 'the confirmed stop ends the current device latch',
        );
      },
    );

    test('a link drop during the start write still leaves a stoppable take on reconnect', () async {
      final store = _newStore();
      await store.load();
      final ble = _newBle();
      final c = _controller(ble, store: store);
      ble.armNextStartHold();
      final start = c.startRecord();
      await ble.startWriteEntered.timeout(const Duration(seconds: 3));
      ble.emitConnection(false);
      await _until(() => !c.connected, reason: 'link dropped');
      ble.releaseStartWrite();
      await start;
      await _pumpReal(const Duration(milliseconds: 60));
      expect(c.connected, isFalse);

      ble.emitConnection(true);
      await _until(() => c.connected, reason: 'link restored');
      c.encryptReady = true;
      await _pumpReal(const Duration(milliseconds: 30));

      ble.emitStopStatusOnStop = true;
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
        totalBudget: const Duration(milliseconds: 800),
        maxStopWait: const Duration(milliseconds: 200),
        stopCap: const Duration(milliseconds: 100),
        disconnectCap: const Duration(milliseconds: 100),
        bridgeCap: const Duration(milliseconds: 50),
        reserve: const Duration(milliseconds: 200),
      );
      final outcome = await coordinator.run();
      final stops = ble.stopWrites;
      final requestedStop = outcome.stopRequested;
      final latchedAfterStop = c.shutdownMayNeedStop;
      c.dispose();

      expect(
        stops,
        greaterThanOrEqualTo(1),
        reason:
            'a start sent just before a link drop may have opened a '
            'device take; after reconnect exit must still send 0x18/82 00',
      );
      expect(
        requestedStop,
        isTrue,
        reason:
            'the in-flight start must remain a stoppable take across the '
            'reconnect',
      );
      expect(
        latchedAfterStop,
        isFalse,
        reason: 'the confirmed stop ends the reconnected device latch',
      );
    });

    test(
      'a non-paused realtime final leaves an unproven take read-only (no exit stop)',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle();
        final c = _controller(ble, store: store);
        final fileId = _newFileId();
        final token = await _beginAppTake(c, ble, fileId, slices: 1);
        final path = c.realtimeState.path ?? _root.exportPath(fileId);
        final bytes = c.realtimeState.bytesReceived;

        c.handleRealtimeStateForTesting(
          RealtimeStreamState(
            active: false,
            fileId: fileId,
            path: path,
            bytesReceived: bytes,
            finalizeReason: 'rejected',
            takeToken: token,
          ),
        );
        await _pumpReal(const Duration(milliseconds: 50));

        expect(
          c.recording,
          isTrue,
          reason: 'a rejected live transfer does not stop the device recording',
        );

        // The rejected final dropped the App token while the device still
        // reports a recording: the take is read-only (unproven).
        expect(c.isDeviceButtonTake, isFalse);
        expect(c.canControlActiveTake, isFalse);
        expect(c.activeTakeReadOnly, isTrue);
        expect(c.canStopRecording, isFalse);
        ble.writes.clear();
        await c.stopRecord();
        expect(
          ble.writes.where(
            (f) => _isCmd(f, RxCmd.audioType, RxCmd.audioControlId),
          ),
          isEmpty,
          reason: 'a refused stop must not write any 0x18/0x82 frame',
        );
        expect(c.errorMessage, '录音状态待确认，请在录音豆上操作');

        expect(
          c.shutdownMayNeedStop,
          isFalse,
          reason:
              'an unproven take is read-only: exit must not send 0x18/82 00',
        );
        ble.emitStopStatusOnStop = true;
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
          totalBudget: const Duration(milliseconds: 800),
          maxStopWait: const Duration(milliseconds: 200),
          stopCap: const Duration(milliseconds: 100),
          disconnectCap: const Duration(milliseconds: 100),
          bridgeCap: const Duration(milliseconds: 50),
          reserve: const Duration(milliseconds: 200),
        );
        final outcome = await coordinator.run();
        final stops = ble.stopWrites;
        final requestedStop = outcome.stopRequested;
        final latchedAfterStop = c.shutdownMayNeedStop;
        c.dispose();

        expect(
          stops,
          0,
          reason: 'exit must not send 0x18/82 00 for an unproven take',
        );
        expect(
          requestedStop,
          isFalse,
          reason:
              'the shutdown coordinator must not treat the unproven take as open',
        );
        expect(
          latchedAfterStop,
          isFalse,
          reason:
              'the status-0 stop proof and explicit teardown end the device '
              'take latch for the current recorder',
        );
      },
    );

    test('an app take latch never sends a stop to another device', () async {
      final store = _newStore();
      await store.load();
      final ble = _newBle();
      final c = _controller(ble, store: store);
      final fileId = _newFileId();
      await _beginAppTake(c, ble, fileId, slices: 1);

      ble.emitConnection(false);
      await _until(() => !c.connected, reason: 'link dropped');

      // Another recorder becomes the active device on a fresh link.
      c.activeDevice = ScannedDevice(
        id: 'DEV-LIFECYCLE-B',
        name: 'Recorder B',
        rssi: -40,
      );
      ble.connectedFlag = true;
      c.connected = true;
      c.phase = AppPhase.ready;
      c.encryptReady = true;
      await _pumpReal(const Duration(milliseconds: 30));

      final latched = c.shutdownMayNeedStop;
      ble.emitStopStatusOnStop = true;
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
        totalBudget: const Duration(milliseconds: 800),
        maxStopWait: const Duration(milliseconds: 200),
        stopCap: const Duration(milliseconds: 100),
        disconnectCap: const Duration(milliseconds: 100),
        bridgeCap: const Duration(milliseconds: 50),
        reserve: const Duration(milliseconds: 200),
      );
      final outcome = await coordinator.run();
      final stops = ble.stopWrites;
      final requestedStop = outcome.stopRequested;
      c.dispose();

      expect(
        stops,
        0,
        reason: 'no 0x18/82 00 may be written to a different device',
      );
      expect(
        requestedStop,
        isFalse,
        reason: 'shutdown must not consider device B recording or paused',
      );
      expect(
        latched,
        isFalse,
        reason: 'the unfinished take belongs to the previous recorder, not B',
      );
    });

    test(
      'a real reconnect to another recorder keeps its device-key take free of the previous app take',
      () async {
        final ble = _newBle()
          ..probeRecording = false
          ..respondToEncryptHandshake = true;
        final c = _controller(ble);
        final fileIdA = _newFileId();
        await _beginAppTake(c, ble, fileIdA, slices: 1);
        expect(c.shutdownMayNeedStop, isTrue);

        ble.emitConnection(false);
        await _until(() => !c.connected, reason: 'link dropped');

        final deviceB = ScannedDevice(
          id: 'DEV-LIFECYCLE-B',
          name: 'Recorder DEV-LIFECYCLE-B',
          rssi: -45,
        );
        await c.connect(deviceB).timeout(const Duration(seconds: 5));
        await _until(
          () => c.connected && c.activeDevice?.id == deviceB.id,
          reason: 'connected to recorder B',
        );
        expect(ble.connectCalls, 1);

        ble.emitStatus(1);
        await _until(
          () => c.recording,
          reason: 'device-key recording on recorder B observed',
        );
        expect(
          c.shutdownMayNeedStop,
          isFalse,
          reason:
              'a device-key take started on recorder B has no app ownership '
              'from recorder A',
        );

        final stopsBefore = ble.stopWrites;
        ble.emitStopStatusOnStop = true;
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
          totalBudget: const Duration(milliseconds: 800),
          maxStopWait: const Duration(milliseconds: 200),
          stopCap: const Duration(milliseconds: 100),
          disconnectCap: const Duration(milliseconds: 100),
          bridgeCap: const Duration(milliseconds: 50),
          reserve: const Duration(milliseconds: 200),
        );
        final outcome = await coordinator.run();
        final stops = ble.stopWrites - stopsBefore;
        c.dispose();

        expect(
          stops,
          0,
          reason: 'exit must not send 0x18/82 00 to recorder B for its own take',
        );
        expect(
          outcome.stopRequested,
          isFalse,
          reason: 'recorder B device-key recording is not an app-owned take',
        );
        expect(
          outcome.wasRecordingOrPaused,
          isFalse,
          reason: 'recorder B device-key recording is not an app-owned take',
        );
      },
    );

    test(
      'switching back to the first recorder does not stop its new device-key take on exit',
      () async {
        final ble = _newBle()
          ..probeRecording = false
          ..respondToEncryptHandshake = true;
        final c = _controller(ble);
        final fileIdA = _newFileId();
        await _beginAppTake(c, ble, fileIdA, slices: 1);
        expect(c.shutdownMayNeedStop, isTrue);

        ble.emitConnection(false);
        await _until(() => !c.connected, reason: 'link dropped');

        final deviceA = ScannedDevice(
          id: _deviceId,
          name: 'Recorder $_deviceId',
          rssi: -50,
        );
        final deviceB = ScannedDevice(
          id: 'DEV-LIFECYCLE-B',
          name: 'Recorder DEV-LIFECYCLE-B',
          rssi: -45,
        );
        await c.connect(deviceB).timeout(const Duration(seconds: 5));
        await _until(
          () => c.connected && c.activeDevice?.id == deviceB.id,
          reason: 'connected to recorder B',
        );

        final fileIdB = _newFileId();
        await _beginAppTake(c, ble, fileIdB, slices: 1);
        await c.stopRecord();
        ble.emitStatus(0);
        await _until(
          () => !c.recording && !c.recordingPaused,
          reason: 'recorder B app take stopped',
        );
        await _pumpReal(const Duration(milliseconds: 30));

        // Recorder A does not answer the post-connect poll so the test can
        // expose the still-open recording state explicitly after reconnect.
        ble.probeRecording = null;
        await c.connect(deviceA).timeout(const Duration(seconds: 5));
        await _until(
          () => c.connected && c.activeDevice?.id == deviceA.id,
          reason: 'reconnected to recorder A',
        );
        expect(ble.connectCalls, 2);
        final controlFramesBefore = ble.writes
            .where(
              (f) => _isCmd(f, RxCmd.audioType, RxCmd.audioControlId),
            )
            .length;
        ble.emitDeviceInfo(true);
        ble.emitStatus(1);
        await _pumpReal(const Duration(milliseconds: 40));
        expect(
          c.recording,
          isTrue,
          reason: 'recorder A still reports an active recording',
        );
        expect(c.isDeviceButtonTake, isTrue);
        expect(c.canControlActiveTake, isFalse);
        expect(c.canStopRecording, isFalse);
        expect(
          ble.writes
              .where(
                (f) => _isCmd(f, RxCmd.audioType, RxCmd.audioControlId),
              )
              .length,
          controlFramesBefore,
          reason:
              'a device-key take receives no 0x18/0x82 frame from the App',
        );

        expect(
          c.shutdownMayNeedStop,
          isFalse,
          reason:
              'recorder A reports a device-key take (negative token): exit '
              'must not try to stop it',
        );

        final stopsBefore = ble.stopWrites;
        ble.emitStopStatusOnStop = true;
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
          totalBudget: const Duration(milliseconds: 800),
          maxStopWait: const Duration(milliseconds: 200),
          stopCap: const Duration(milliseconds: 100),
          disconnectCap: const Duration(milliseconds: 100),
          bridgeCap: const Duration(milliseconds: 50),
          reserve: const Duration(milliseconds: 200),
        );
        final outcome = await coordinator.run();
        final stops = ble.stopWrites - stopsBefore;
        c.dispose();

        expect(
          stops,
          0,
          reason:
              'exit must not send 0x18/82 00 to a device-key take it never '
              'started',
        );
        expect(
          outcome.stopRequested,
          isFalse,
          reason: 'a device-key take on recorder A keeps shutdown read-only',
        );
      },
    );

    test(
      'background status0 and autoRealtime file list writes do not block '
      'connect or recording controls',
      () async {
        final ble = _newBle()
          ..probeRecording = false
          ..respondToEncryptHandshake = true;
        final c = _controller(ble);

        // Hold the autoRealtime 1B/0E write on the wire during an active take.
        // Release it before emitting 1A06 because WireArbiter is strictly FIFO,
        // so the realtime 1A/07 frame queues behind the held list write.
        ble.armNextListHold();
        expect(await c.startRecord(), isTrue, reason: 'app start accepted');
        await ble.listWriteEntered.timeout(const Duration(seconds: 3));
        expect(
          c.phase,
          AppPhase.ready,
          reason:
              'background autoRealtime list write must not set AppPhase.busy',
        );
        expect(
          c.blocksRecordingControl,
          isFalse,
          reason: 'background autoRealtime list write must not block controls',
        );
        expect(
          c.canPauseRecording,
          isTrue,
          reason:
              'pause control must stay enabled during autoRealtime list write',
        );
        ble.releaseListWrite();

        final fileId = _newFileId();
        ble.emitRecordStatus(fileId);
        await _until(
          () => c.realtimeState.active && c.realtimeState.fileId == fileId,
          reason: 'realtime active for $fileId',
        );
        ble.emitSlice(0);
        await _until(
          () => c.realtimeState.bytesReceived == 160,
          reason: 'slice received for $fileId',
        );
        await _pumpReal(const Duration(milliseconds: 25));

        // Now stop and hold the background status0 1B/0E write on the wire.
        ble.armNextListHold();
        await c.stopRecord();
        ble.emitStatus(0);
        await _until(
          () => !c.recording && !c.recordingPaused,
          reason: 'app take stopped',
        );
        await ble.listWriteEntered.timeout(const Duration(seconds: 3));
        expect(
          c.phase,
          AppPhase.ready,
          reason: 'background status0 list write must not set AppPhase.busy',
        );
        expect(
          c.blocksRecordingControl,
          isFalse,
          reason: 'background status0 list write must not block connect',
        );

        // Switching recorders while status0's 1B/0E write is still on the wire
        // must succeed immediately without leaking M.listFilesFailed onto the
        // new connection.
        final deviceB = ScannedDevice(
          id: 'DEV-LIFECYCLE-B',
          name: 'Recorder DEV-LIFECYCLE-B',
          rssi: -45,
        );
        await c.connect(deviceB).timeout(const Duration(seconds: 5));
        ble.releaseListWrite();
        await _until(
          () => c.connected && c.activeDevice?.id == deviceB.id,
          reason: 'switched to recorder B during in-flight status0 list write',
        );
        expect(c.errorMessage, isNull);
      },
    );
  });

  group('paused take shutdown', () {
    test(
      'a long pause still needs and sends the stop command on exit',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle();
        final c = _controller(ble, store: store);
        final fileId = _newFileId();

        await _beginAppTake(c, ble, fileId, slices: 1);
        await c.pauseRecord();
        ble.emitStatus(2);
        await _until(() => c.recordingPaused, reason: 'paused');
        await _settleLongPauseByIdleFinalize(c);

        expect(c.recordingPaused, isTrue);
        expect(
          c.shutdownMayNeedStop,
          isTrue,
          reason:
              'an app initiated take paused on the device still needs a stop '
              'before the process exits',
        );
        ble.writes.clear();
        await c.stopRecord();
        expect(
          ble.stopWrites,
          1,
          reason: 'exiting a paused app take must write 0x18/82 00 once',
        );
        ble.emitStatus(0);
        await _until(
          () => !c.recording && !c.recordingPaused,
          reason: 'device confirmed the stop',
        );
        expect(c.shutdownMayNeedStop, isFalse);
        await c.stopRecord();
        expect(ble.stopWrites, 1, reason: 'a confirmed stop stays idempotent');
      },
    );

    test(
      'a device_info idle poll during a pause keeps the exit stop flag',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle();
        final c = _controller(ble, store: store);
        final fileId = _newFileId();

        final token = await _beginAppTake(c, ble, fileId, slices: 1);
        await _settleLongPause(c, ble, fileId, token);
        expect(c.recordingPaused, isTrue);

        ble.emitDeviceInfo(false);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(c.recordingPaused, isTrue);
        expect(
          c.shutdownMayNeedStop,
          isTrue,
          reason: 'an idle device_info poll cannot clear the paused app take',
        );

        ble.writes.clear();
        await c.stopRecord();
        expect(ble.stopWrites, 1);
        ble.emitStatus(0);
        await _until(() => !c.recording && !c.recordingPaused);
      },
    );

    test(
      'a long-paused take resumed before exit still needs the stop command',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle();
        final c = _controller(ble, store: store);
        final fileId = _newFileId();

        final token = await _beginAppTake(c, ble, fileId, slices: 1);
        await _settleLongPause(c, ble, fileId, token);
        expect(c.recordingPaused, isTrue);

        await c.resumeRecord();
        await _until(
          () => c.recording,
          reason: 'resumed app take is recording',
        );
        expect(
          c.shutdownMayNeedStop,
          isTrue,
          reason:
              'a take that was long-paused and then resumed is still an App '
              'take that needs a stop on exit',
        );

        ble.writes.clear();
        await c.stopRecord();
        expect(
          ble.stopWrites,
          1,
          reason: 'stopping the resumed app take writes 0x18/82 00 once',
        );
        ble.emitStatus(0);
        await _until(() => !c.recording && !c.recordingPaused);
        expect(c.shutdownMayNeedStop, isFalse);
      },
    );

    test('a device-key take never triggers the app exit stop', () async {
      final store = _newStore();
      await store.load();
      final ble = _newBle();
      final c = _controller(ble, store: store);
      final fileId = _newFileId();

      // No App start was sent: only the device announced a file.
      ble.emitRecordStatus(fileId);
      await _until(() => c.recording, reason: 'device take visible');
      expect(
        c.shutdownMayNeedStop,
        isFalse,
        reason: 'a device-key take is not an App-started take',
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
        totalBudget: const Duration(milliseconds: 800),
        maxStopWait: const Duration(milliseconds: 200),
        stopCap: const Duration(milliseconds: 100),
        disconnectCap: const Duration(milliseconds: 100),
        bridgeCap: const Duration(milliseconds: 50),
        reserve: const Duration(milliseconds: 200),
      );
      ble.writes.clear();
      final outcome = await coordinator.run();

      expect(outcome.wasRecordingOrPaused, isFalse);
      expect(outcome.stopRequested, isFalse);
      expect(
        ble.stopWrites,
        0,
        reason: 'exit must not send a stop for a take the App did not start',
      );
    });

    test('the shutdown coordinator stops a long-paused app take within budget', () async {
      final store = _newStore();
      await store.load();
      final ble = _newBle();
      final c = _controller(ble, store: store);
      final fileId = _newFileId();

      final token = await _beginAppTake(c, ble, fileId, slices: 1);
      await _settleLongPause(c, ble, fileId, token);
      expect(c.recordingPaused, isTrue);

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
        totalBudget: const Duration(milliseconds: 1600),
        maxStopWait: const Duration(milliseconds: 500),
        stopCap: const Duration(milliseconds: 300),
        disconnectCap: const Duration(milliseconds: 300),
        bridgeCap: const Duration(milliseconds: 100),
        reserve: const Duration(milliseconds: 400),
      );
      ble.writes.clear();
      ble.emitStopStatusOnStop = true;
      final outcome = await coordinator.run();

      expect(outcome.wasRecordingOrPaused, isTrue);
      expect(outcome.stopRequested, isTrue);
      expect(
        ble.stopWrites,
        1,
        reason:
            'the exit coordinator must write 0x18/82 00 for a paused app take',
      );
      expect(outcome.stopConfirmed, isTrue);
      expect(outcome.elapsed, lessThanOrEqualTo(coordinator.totalBudget));
      expect(c.shutdownMayNeedStop, isFalse);
    });
  });

  group('resume start window recovery', () {
    for (final failResume in <bool>[false, true]) {
      test(
        'a resume write ${failResume ? 'failure' : 'superseded by a stop proof'} reschedules pending auto deletes',
        () async {
          // The device answers the inventory a held candidate asks for: the
          // seeded candidate (160 B listed, a 1 B local copy) only leaves the
          // pending list once a requested generation proves the listed size —
          // as a finalize-tail claim, never as a delete — after the resume
          // start window.
          final ble = _newBle();
          final c = _controller(
            ble,
            autoDelete: true,
            deleteFlushDelay: const Duration(milliseconds: 20),
            retryDelays: const [Duration(milliseconds: 20)],
            preStartWait: const Duration(milliseconds: 50),
          );
          final fileId = _newFileId();
          final token = await _beginAppTake(c, ble, fileId, slices: 1);
          await _settleLongPause(c, ble, fileId, token);
          expect(c.recordingPaused, isTrue);

          final id = _newFileId();
          final path = _root.exportPath(id);
          Directory(p.dirname(path)).createSync(recursive: true);
          File(path).writeAsBytesSync(const [1], flush: true);
          c.files = [_entry(id, frames: 1)];
          ble.deviceFiles[id] = OfflineFileEntry.listUnitsPerFrame;
          c.seedPendingDeviceDeleteForTesting(fileId: id, opusPath: path);
          expect(c.pendingDeviceDeleteCount, 1);

          // Exhaust the retry ladder while the paused take holds the candidate.
          await c.retryPendingDeviceDeletes();
          await _pumpReal(const Duration(milliseconds: 60));
          expect(c.pendingDeviceDeleteCount, 1);
          expect(ble.deleteCount(id), 0);

          // The resume 01 is held on the wire; a stop proof arrives while its
          // start window holds the delete guard.
          ble.armNextStartHold();
          final resume = c.resumeRecord();
          await ble.startWriteEntered.timeout(const Duration(seconds: 3));
          ble.emitStatus(0);
          await _pumpReal(const Duration(milliseconds: 40));
          ble.releaseStartWrite(fail: failResume);
          await resume.timeout(
            const Duration(seconds: 2),
            onTimeout: () => fail('resume did not settle after the write'),
          );

          await _until(
            () => c.pendingDeviceDeleteCount == 0,
            timeout: const Duration(milliseconds: 600),
            reason:
                'the resume start window must reschedule the pending delete '
                'candidate after it ends',
          );
          expect(
            ble.deleteCount(id),
            0,
            reason: 'the manifest mismatch drops the candidate, never deletes',
          );
        },
      );
    }

    test(
      'a stop proof while the realtime stream re-mounts the resumed file reschedules pending auto deletes',
      () async {
        final ble = _newBle()
          ..probeRecording = false
          ..respondToEncryptHandshake = true
          ..respondKeyedHeads = true;
        final c = _controller(
          ble,
          autoDelete: true,
          deleteFlushDelay: const Duration(milliseconds: 20),
          retryDelays: const [Duration(milliseconds: 20)],
          preStartWait: const Duration(milliseconds: 50),
        );
        addTearDown(ble.releaseRealtimeStartWrite);
        expect(await c.establishEncryptSession(), isTrue);
        final fileId = _newFileId();
        await _beginAppTake(c, ble, fileId, slices: 0);
        await _until(
          () => _root.fileKeysFile.existsSync(),
          timeout: const Duration(seconds: 2),
          reason: 'the realtime stream processed the file key frame',
        );
        await c.pauseRecord();
        await _until(() => c.recordingPaused, reason: 'paused');

        final id = _newFileId();
        final path = _root.exportPath(id);
        Directory(p.dirname(path)).createSync(recursive: true);
        File(path).writeAsBytesSync(const [1], flush: true);
        c.files = [];
        ble.deviceFiles.clear();
        c.seedPendingDeviceDeleteForTesting(
          fileId: id,
          opusPath: path,
          deleteWritten: true,
        );
        expect(c.pendingDeviceDeleteCount, 1);
        ble.answerListRequests = false;

        ble.armRealtimeStartHold();
        final resume = c.resumeRecord();
        await ble.realtimeStartEntered.timeout(const Duration(seconds: 3));
        ble.emitStatus(0);
        await _pumpReal(const Duration(milliseconds: 100));
        ble.releaseRealtimeStartWrite();
        await resume.timeout(
          const Duration(seconds: 2),
          onTimeout: () => fail('resume did not settle after realtime re-arm'),
        );

        await _until(
          () => c.pendingDeviceDeleteCount == 0,
          timeout: const Duration(milliseconds: 600),
          reason:
              'a stop proof while the realtime stream re-mounts the resumed '
              'file must reschedule the pending delete candidate',
        );
        expect(ble.deleteCount(id), 0);
      },
    );

    test(
      'a stop requested while a resume pause is in flight keeps the paused take after a failed 01',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle()..failStopWrites = true;
        final c = _controller(ble, store: store);
        final fileId = _newFileId();
        final token = await _beginAppTake(c, ble, fileId, slices: 1);
        await _settleLongPause(c, ble, fileId, token);
        expect(
          store.identityForToken(token)?.phase,
          TakePhase.paused,
          reason: 'long pause leaves the take paused in the journal',
        );

        ble.armNextStartHold();
        final resume = c.resumeRecord();
        await ble.startWriteEntered.timeout(const Duration(seconds: 3));
        final stop = c.stopRecord();
        await _pumpReal(const Duration(milliseconds: 30));
        expect(
          store.identityForToken(token)?.phase,
          TakePhase.stopping,
          reason: 'stop marks the paused take as stopping before its write',
        );

        ble.releaseStartWrite(fail: true);
        await resume.timeout(
          const Duration(seconds: 2),
          onTimeout: () => fail('resume did not settle after failed 01'),
        );
        await stop.timeout(
          const Duration(seconds: 2),
          onTimeout: () => fail('stop did not settle after failed 00'),
        );
        await _pumpReal(const Duration(milliseconds: 50));

        final phase = store.identityForToken(token)?.phase;
        final paused = c.recordingPaused;
        c.dispose();

        expect(
          phase,
          TakePhase.paused,
          reason:
              'a failed resume must not discard the take a concurrent stop '
              'still owns; the failed stop rolls it back to paused',
        );
        expect(
          paused,
          isTrue,
          reason: 'the failed stop leaves the device paused take intact',
        );
      },
    );
  });

  group('ASR final take ownership', () {
    test(
      'an earlier take final is stored while the next take has no file yet',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle();
        final asr = _RecordingAsr();
        final c = _controller(ble, store: store, asr: asr);
        await c.setAsrEnabled(true);
        final fileId = _newFileId();

        final oldToken = await _beginAppTake(c, ble, fileId, slices: 1);
        await _finishTake(c, ble);
        await _until(
          () => c.activeTakeStartedAt == null,
          reason: 'first take released its app take',
        );

        expect(await c.startRecord(), isTrue);
        // The next take is starting and has not bound a file yet.
        expect(c.activeTakeStartedAt, isNotNull);
        asr.emit(
          AsrEvent(
            type: 'final',
            takeToken: oldToken,
            fileId: fileId,
            text: 'first take transcript',
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 60));

        expect(
          c.transcriptsByFileId[fileId],
          'first take transcript',
          reason:
              'a legitimate final from the previous take must not be dropped '
              'because the next take has not bound a file yet',
        );
        expect(c.asrFinalTokenFor(fileId), oldToken);
      },
    );

    test(
      'a late earlier-take final never overwrites a reused file transcript',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle();
        final asr = _RecordingAsr();
        final c = _controller(ble, store: store, asr: asr);
        await c.setAsrEnabled(true);
        final fileId = _newFileId();

        final oldToken = await _beginAppTake(c, ble, fileId, slices: 1);
        asr.emit(
          AsrEvent(
            type: 'final',
            takeToken: oldToken,
            fileId: fileId,
            text: 'old take text',
          ),
        );
        await _until(
          () => c.transcriptsByFileId[fileId] == 'old take text',
          reason: 'old final stored first',
        );
        await _finishTake(c, ble);
        await _until(() => c.activeTakeStartedAt == null);

        expect(await c.startRecord(), isTrue);
        ble.emitRecordStatus(fileId);
        await _until(
          () =>
              c.realtimeState.active &&
              c.realtimeState.fileId == fileId &&
              c.realtimeState.takeToken != null &&
              c.realtimeState.takeToken != oldToken,
          reason: 'new take bound to the reused file id',
        );
        final newToken = c.realtimeState.takeToken!;
        expect(newToken, greaterThan(oldToken));
        ble.emitSlice(0);
        await _until(() => c.realtimeState.bytesReceived == 160);

        asr.emit(
          AsrEvent(
            type: 'final',
            takeToken: newToken,
            fileId: fileId,
            text: 'new take text',
          ),
        );
        await _until(
          () => c.transcriptsByFileId[fileId] == 'new take text',
          reason: 'new take final stored',
        );
        expect(c.asrFinalTokenFor(fileId), newToken);

        // While the new take is live.
        asr.emit(
          AsrEvent(
            type: 'final',
            takeToken: oldToken,
            fileId: fileId,
            text: 'old late text one',
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(c.transcriptsByFileId[fileId], 'new take text');
        expect(c.asrFinalTokenFor(fileId), newToken);

        await _finishTake(c, ble);
        await _until(() => c.activeTakeStartedAt == null);

        // After the new take has ended and its app take was released.
        asr.emit(
          AsrEvent(
            type: 'final',
            takeToken: oldToken,
            fileId: fileId,
            text: 'old late text two',
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(
          c.transcriptsByFileId[fileId],
          'new take text',
          reason:
              'a reused file id keeps the newer take transcript after the '
              'new take ended',
        );
        expect(c.asrFinalTokenFor(fileId), newToken);
      },
    );

    test(
      'identity selection prefers the larger positive token over clock order',
      () async {
        final store = _newStore();
        await store.load();
        final t0 = DateTime(2026, 12, 17, 9);
        final fileId = _newFileId();
        const oldToken = 4100;
        const newToken = 4200;

        expect(
          store.record(
            TakeIdentity(
              token: oldToken,
              fileId: fileId,
              owner: TakeOwner.app,
              phase: TakePhase.paused,
              startedAt: t0,
              updatedAt: t0.add(const Duration(hours: 1)),
              exactPath: '/tmp/$oldToken.opus',
            ),
          ),
          isTrue,
        );
        expect(
          store.record(
            TakeIdentity(
              token: newToken,
              fileId: fileId,
              owner: TakeOwner.app,
              phase: TakePhase.paused,
              startedAt: t0,
              updatedAt: t0,
              exactPath: '/tmp/$newToken.opus',
            ),
          ),
          isTrue,
        );

        expect(
          store.identityForFile(fileId)?.token,
          newToken,
          reason:
              'a larger positive token is newer even when updatedAt moved '
              'backwards',
        );
        expect(store.latestResumableAppTake()?.token, newToken);
        expect(
          store.takes.firstWhere((t) => t.fileId == fileId).token,
          newToken,
        );

        await store.flush();
        final reloaded = TakeIdentityStore(debugFile: _journalFile);
        addTearDown(reloaded.close);
        await reloaded.load();
        expect(reloaded.identityForFile(fileId)?.token, newToken);
        expect(reloaded.latestResumableAppTake()?.token, newToken);
      },
    );

    test('identity selection prefers the newer negative device token and survives reload', () async {
      final store = _newStore();
      await store.load();
      final t0 = DateTime(2026, 12, 17, 10);
      final fileId = _newFileId();

      expect(
        store.record(
          TakeIdentity(
            token: -1,
            fileId: fileId,
            owner: TakeOwner.device,
            phase: TakePhase.finalized,
            startedAt: t0,
            updatedAt: t0.add(const Duration(hours: 1)),
          ),
        ),
        isTrue,
      );
      expect(
        store.record(
          TakeIdentity(
            token: -2,
            fileId: fileId,
            owner: TakeOwner.device,
            phase: TakePhase.finalized,
            startedAt: t0,
            updatedAt: t0,
          ),
        ),
        isTrue,
      );

      expect(
        store.identityForFile(fileId)?.token,
        -2,
        reason: 'a more negative device token is newer regardless of updatedAt',
      );
      expect(store.takes.firstWhere((t) => t.fileId == fileId).token, -2);

      await store.flush();
      final reloaded = TakeIdentityStore(debugFile: _journalFile);
      addTearDown(reloaded.close);
      await reloaded.load();
      expect(reloaded.identityForFile(fileId)?.token, -2);
    });
  });

  group('auto delete manifest omission', () {
    test(
      'a written delete is confirmed by a non-empty inventory that omits it',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle();
        final c = _controller(
          ble,
          store: store,
          autoDelete: true,
          deleteFlushDelay: const Duration(seconds: 5),
          retryDelays: const [Duration(seconds: 5)],
          preStartWait: const Duration(milliseconds: 200),
        );
        final id = _newFileId();
        final seeded = await _seedPendingDeleteCandidate(c, ble, id);
        expect(c.pendingDeviceDeleteCount, 1);
        expect(ble.deleteCount(id), 0);

        // First manual retry writes 1A/10. The fake removes the file, so the
        // follow-up confirmation inventory is empty (one empty list is not
        // enough). The candidate stays written with a completion timestamp.
        await c.retryPendingDeviceDeletes();
        await _until(
          () => ble.deleteCount(id) == 1,
          reason: 'manual retry wrote the delete command',
        );
        await _pumpReal(const Duration(milliseconds: 80));
        expect(
          c.pendingDeviceDeleteCount,
          1,
          reason: 'one empty inventory does not confirm the delete',
        );

        // The device now lists another file and no longer lists the written id.
        final otherId = _newFileId();
        ble.deviceFiles
          ..clear()
          ..[otherId] = 3 * OfflineFileEntry.listUnitsPerFrame;
        await c.listFiles();
        await _until(
          () =>
              c.files.any((entry) => entry.fileId == otherId) &&
              !c.files.any((entry) => entry.fileId == id),
          reason: 'non-empty inventory published without the deleted id',
        );

        // The manifest entry is now absent from the published inventory. A
        // written delete must be confirmed by omission instead of holding on a
        // missing manifest forever.
        await c.retryPendingDeviceDeletes();
        await _pumpReal(const Duration(milliseconds: 80));

        expect(
          c.pendingDeviceDeleteCount,
          0,
          reason: 'an inventory omitting the id confirms a written delete',
        );
        expect(c.files.any((entry) => entry.fileId == id), isFalse);
        expect(
          c.deviceDeleteStatusForFileId(id)?.stage,
          DeviceDeleteStage.deleted,
        );
        expect(
          c.deviceDeleteStatusForFileId(id)?.reason,
          DeviceDeleteReason.confirmed,
        );
        expect(
          ble.deleteCount(id),
          1,
          reason: 'confirmation must not write a second delete command',
        );
        expect(
          File(seeded.path).existsSync(),
          isTrue,
          reason: 'auto delete never removes the local copy',
        );
        final local = await c.deleteLocalExports([seeded.path]);
        expect(
          local.deleted,
          1,
          reason:
              'confirmed device deletion must release the written-delete '
              'local delete barrier',
        );
        expect(File(seeded.path).existsSync(), isFalse);
      },
    );

    test('empty inventories need a second generation before confirming a written delete', () async {
      final store = _newStore();
      await store.load();
      final ble = _newBle();
      final c = _controller(
        ble,
        store: store,
        autoDelete: true,
        deleteFlushDelay: const Duration(seconds: 5),
        retryDelays: const [Duration(seconds: 5)],
        preStartWait: const Duration(milliseconds: 200),
      );
      final id = _newFileId();
      final seeded = await _seedPendingDeleteCandidate(c, ble, id);
      expect(ble.deleteCount(id), 0);

      // First delete write; fake removes the file -> empty confirmation #1.
      await c.retryPendingDeviceDeletes();
      await _until(
        () => ble.deleteCount(id) == 1,
        reason: 'first delete write reached the fake',
      );
      await _pumpReal(const Duration(milliseconds: 80));
      expect(c.pendingDeviceDeleteCount, 1);
      expect(ble.deleteCount(id), 1);

      // Publish a complete empty inventory; the manifest now omits the id.
      ble.deviceFiles.clear();
      await c.listFiles();
      await _until(() => c.files.isEmpty, reason: 'empty inventory published');

      // Second confirmation generation (also empty) confirms the written
      // delete: two consecutive complete empty inventories are sufficient.
      await c.retryPendingDeviceDeletes();
      await _pumpReal(const Duration(milliseconds: 80));

      expect(
        c.pendingDeviceDeleteCount,
        0,
        reason: 'the second empty inventory confirms the written delete',
      );
      expect(
        c.deviceDeleteStatusForFileId(id)?.stage,
        DeviceDeleteStage.deleted,
      );
      expect(
        c.deviceDeleteStatusForFileId(id)?.reason,
        DeviceDeleteReason.confirmed,
      );
      expect(ble.deleteCount(id), 1);
      expect(File(seeded.path).existsSync(), isTrue);
      final local = await c.deleteLocalExports([seeded.path]);
      expect(local.deleted, 1);
    });

    test('a written delete waits while a new take is recording', () async {
      final store = _newStore();
      await store.load();
      final ble = _newBle();
      final c = _controller(
        ble,
        store: store,
        autoDelete: true,
        deleteFlushDelay: const Duration(seconds: 5),
        retryDelays: const [Duration(seconds: 5)],
        preStartWait: const Duration(milliseconds: 200),
      );
      final id = _newFileId();
      await _seedPendingDeleteCandidate(c, ble, id);
      await c.retryPendingDeviceDeletes();
      await _until(
        () => ble.deleteCount(id) == 1,
        reason: 'manual retry wrote the delete command',
      );
      await _pumpReal(const Duration(milliseconds: 80));
      expect(c.pendingDeviceDeleteCount, 1);

      // The written candidate survives a new take; the busy device must hold
      // its confirmation even when the inventory no longer lists the id.
      ble.deviceFiles.clear();
      final nextId = _newFileId();
      await _beginAppTake(c, ble, nextId, slices: 0);
      ble.deviceFiles.clear();
      await c.retryPendingDeviceDeletes();
      await _pumpReal(const Duration(milliseconds: 80));

      expect(
        c.pendingDeviceDeleteCount,
        1,
        reason: 'a recording take must hold a written delete confirmation',
      );
      expect(ble.deleteCount(id), 1);
      final status = c.deviceDeleteStatusForFileId(id);
      expect(status?.stage, DeviceDeleteStage.pending);
      expect(status?.reason, DeviceDeleteReason.deviceBusy);
    });

    test('a still listed written delete retries after resetting its write state', () async {
      final store = _newStore();
      await store.load();
      final ble = _newBle()..removeFileOnDelete = false;
      final c = _controller(
        ble,
        store: store,
        autoDelete: true,
        deleteFlushDelay: const Duration(seconds: 5),
        retryDelays: const [Duration(seconds: 5)],
      );
      final id = _newFileId();
      final seeded = await _seedPendingDeleteCandidate(c, ble, id);

      await c.retryPendingDeviceDeletes();
      await _until(
        () => ble.deleteCount(id) == 1,
        reason: 'first delete write reached the fake',
      );
      await _pumpReal(const Duration(milliseconds: 120));

      expect(c.pendingDeviceDeleteCount, 1);
      final first = c.deviceDeleteStatusForFileId(id);
      expect(first?.stage, DeviceDeleteStage.kept);
      expect(first?.reason, DeviceDeleteReason.stillPresent);

      // A present inventory resets the write state; the next pass writes again
      // instead of treating the earlier write as confirmation.
      await c.retryPendingDeviceDeletes();
      await _until(
        () => ble.deleteCount(id) == 2,
        reason: 'present inventory allows a retry write',
      );
      await _pumpReal(const Duration(milliseconds: 120));
      expect(c.pendingDeviceDeleteCount, 1);
      expect(File(seeded.path).existsSync(), isTrue);
    });

    test('a corrupted local copy retires a written delete as kept', () async {
      final store = _newStore();
      await store.load();
      final ble = _newBle();
      final c = _controller(
        ble,
        store: store,
        autoDelete: true,
        deleteFlushDelay: const Duration(seconds: 5),
        retryDelays: const [Duration(seconds: 5)],
      );
      final id = _newFileId();
      final seeded = await _seedPendingDeleteCandidate(c, ble, id);
      await c.retryPendingDeviceDeletes();
      await _until(
        () => ble.deleteCount(id) == 1,
        reason: 'manual retry wrote the delete command',
      );
      await _pumpReal(const Duration(milliseconds: 80));
      expect(c.pendingDeviceDeleteCount, 1);

      // The local copy is damaged after the write; the device inventory omits
      // the id. The fail-closed local gate must still keep the device file.
      File(seeded.path).writeAsBytesSync(const [], flush: true);
      final otherId = _newFileId();
      ble.deviceFiles
        ..clear()
        ..[otherId] = 3 * OfflineFileEntry.listUnitsPerFrame;
      await c.listFiles();
      await _until(
        () =>
            c.files.any((entry) => entry.fileId == otherId) &&
            !c.files.any((entry) => entry.fileId == id),
        reason: 'inventory published without the written id',
      );
      await c.retryPendingDeviceDeletes();
      await _pumpReal(const Duration(milliseconds: 80));

      expect(
        c.pendingDeviceDeleteCount,
        0,
        reason: 'a corrupted local copy must retire the candidate safely',
      );
      expect(
        ble.deleteCount(id),
        1,
        reason: 'the kept decision must not write another delete command',
      );
      final status = c.deviceDeleteStatusForFileId(id);
      expect(status?.stage, DeviceDeleteStage.kept);
      expect(status?.reason, DeviceDeleteReason.localIncomplete);
      expect(
        File(seeded.path).existsSync(),
        isTrue,
        reason: 'auto delete never removes the local copy',
      );
    });

    test(
      'a written candidate without a write completion timestamp retires safely',
      () async {
        final ble = _newBle();
        final c = _controller(
          ble,
          autoDelete: true,
          deleteFlushDelay: const Duration(seconds: 5),
          retryDelays: const [Duration(seconds: 5)],
        );
        final id = _newFileId();
        final path = _root.exportPath(id);
        Directory(p.dirname(path)).createSync(recursive: true);
        File(path).writeAsBytesSync(const [1], flush: true);
        c.files = [];
        ble.deviceFiles.clear();

        c.seedPendingDeviceDeleteForTesting(
          fileId: id,
          opusPath: path,
          deleteWritten: true,
        );
        expect(c.pendingDeviceDeleteCount, 1);

        await c.retryPendingDeviceDeletes();
        await _waitUntilOrCap(
          () => c.pendingDeviceDeleteCount == 0,
          const Duration(milliseconds: 500),
        );

        expect(
          c.pendingDeviceDeleteCount,
          0,
          reason:
              'a written candidate with no proof of completion time must be '
              'retired instead of holding forever',
        );
        expect(
          ble.deleteTargets,
          isEmpty,
          reason: 'safe retirement never sends another delete command',
        );
        final status = c.deviceDeleteStatusForFileId(id);
        expect(
          status,
          isNotNull,
          reason: 'safe retirement must publish a decision snapshot',
        );
        expect(
          [DeviceDeleteStage.kept, DeviceDeleteStage.unknown],
          contains(status!.stage),
          reason: 'safe retirement is a kept/unknown decision, never deleted',
        );
        expect(
          status.reason,
          isNot(DeviceDeleteReason.confirmed),
          reason: 'a retired candidate is not a confirmed deletion',
        );
        expect(File(path).existsSync(), isTrue);

        c.exportedPaths = [path];
        final local = await c.deleteLocalExports([path]);
        expect(
          local.deleted,
          1,
          reason: 'a retired written candidate must not block local deletion',
        );
        expect(File(path).existsSync(), isFalse);
      },
    );
  });

  group('transcript load race', () {
    test(
      'deleting an export during the startup load does not resurrect it',
      () async {
        final fileId = _newFileId();
        final otherId = _newFileId();
        final path = _root.exportPath(fileId);
        final otherPath = '/history/kept_$otherId.opus';
        Directory(p.dirname(path)).createSync(recursive: true);
        File(path).writeAsBytesSync(List<int>.filled(64, 7), flush: true);
        _writeTranscriptsJson(
          TranscriptStore.encode(
            byPath: {path: '说话人 1：待删除转写', otherPath: '说话人 1：合法历史'},
            byFileId: {fileId: '说话人 1：待删除转写', otherId: '说话人 1：合法历史'},
            aliasesByPath: {
              path: {'1': '待删别名'},
              otherPath: {'1': '历史别名'},
            },
            aliasesByFileId: {
              fileId: {'1': '待删别名'},
              otherId: {'1': '历史别名'},
            },
            metadata: {
              'file:$fileId': const TranscriptMetadata(
                provider: SttProvider.apple,
                sourceLanguage: 'zh-CN',
                revision: 1,
              ),
              'file:$otherId': const TranscriptMetadata(
                provider: SttProvider.apple,
                sourceLanguage: 'zh-CN',
                revision: 1,
              ),
            },
            translations: {
              'file:$fileId': const RecordingTranslation(
                text: 'delete me',
                sourceLanguage: 'zh-CN',
                targetLanguage: 'en-US',
                provider: SttProvider.apple,
                sourceRevision: 1,
              ),
              'file:$otherId': const RecordingTranslation(
                text: 'keep me',
                sourceLanguage: 'zh-CN',
                targetLanguage: 'en-US',
                provider: SttProvider.apple,
                sourceRevision: 1,
              ),
            },
          ),
        );

        final gate = Completer<void>();
        TranscriptStore.debugLoadGate = gate;
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
          TranscriptStore.debugLoadGate = null;
        });
        final c = _controller(
          _newBle(),
          loadPersistedState: true,
          connected: false,
        );
        await _until(
          () => c.localLibraryLoaded,
          reason: 'local export catalog loaded',
        );
        c.exportedPaths = [path];

        final pending = c.deleteLocalExports([path]);
        await _waitUntilOrCap(
          () => !File(path).existsSync(),
          const Duration(milliseconds: 200),
        );
        gate.complete();
        final outcome = await pending;
        await c.transcriptsReady;
        await TranscriptStore.debugDrainPendingWrites();

        expect(outcome.deleted, 1);
        expect(File(path).existsSync(), isFalse);
        expect(
          c.transcriptsByPath.containsKey(path),
          isFalse,
          reason: 'the startup merge must not resurrect a deleted recording',
        );
        expect(
          c.transcriptsByFileId.containsKey(fileId),
          isFalse,
          reason: 'the file-id transcript must stay removed as well',
        );
        expect(
          c.speakerAliasesByPath[path] ?? const <String, String>{},
          isEmpty,
        );
        expect(
          c.speakerAliasesByFileId[fileId] ?? const <String, String>{},
          isEmpty,
        );

        expect(c.transcriptsByPath[otherPath], '说话人 1：合法历史');
        expect(c.transcriptsByFileId[otherId], '说话人 1：合法历史');
        expect(c.speakerAliasesByPath[otherPath], {'1': '历史别名'});

        final disk = _readDiskTranscripts();
        final byPath = disk['byPath'] as Map;
        final byFileId = disk['byFileId'] as Map;
        final aliasesByPath = disk['aliasesByPath'] as Map;
        final aliasesByFileId = disk['aliasesByFileId'] as Map;
        final metadata = disk['metadata'] as Map;
        final translations = disk['translations'] as Map;
        expect(byPath.containsKey(path), isFalse);
        expect(byFileId.containsKey('$fileId'), isFalse);
        expect(aliasesByPath.containsKey(path), isFalse);
        expect(aliasesByFileId.containsKey('$fileId'), isFalse);
        expect(metadata.containsKey('file:$fileId'), isFalse);
        expect(translations.containsKey('file:$fileId'), isFalse);
        expect(byPath[otherPath], '说话人 1：合法历史');
        expect(byFileId['$otherId'], '说话人 1：合法历史');
        expect(aliasesByPath[otherPath], {'1': '历史别名'});
        expect(metadata.containsKey('file:$otherId'), isTrue);
        expect(translations.containsKey('file:$otherId'), isTrue);
      },
    );

    test(
      'renaming an export during the startup load migrates its history',
      () async {
        final fileId = _newFileId();
        final oldPath = _root.exportPath(fileId);
        final newPath = p.join(
          p.dirname(oldPath),
          ExportCatalog.renamedFileName(oldPath, '新周会'),
        );
        Directory(p.dirname(oldPath)).createSync(recursive: true);
        File(oldPath).writeAsBytesSync(List<int>.filled(64, 7), flush: true);
        _writeTranscriptsJson(
          TranscriptStore.encode(
            byPath: {oldPath: '说话人 1：旧路径转写'},
            byFileId: {fileId: '说话人 1：旧路径转写'},
            aliasesByPath: {
              oldPath: {'1': '旧别名'},
            },
            aliasesByFileId: {
              fileId: {'1': '旧别名'},
            },
            metadata: {
              'path:$oldPath': const TranscriptMetadata(
                provider: SttProvider.apple,
                sourceLanguage: 'zh-CN',
                revision: 1,
              ),
            },
            translations: {
              'path:$oldPath': const RecordingTranslation(
                text: '旧路径译文',
                sourceLanguage: 'zh-CN',
                targetLanguage: 'en-US',
                provider: SttProvider.apple,
                sourceRevision: 1,
              ),
            },
          ),
        );

        final gate = Completer<void>();
        TranscriptStore.debugLoadGate = gate;
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
          TranscriptStore.debugLoadGate = null;
        });
        final c = _controller(
          _newBle(),
          loadPersistedState: true,
          connected: false,
        );
        await _until(
          () => c.localLibraryLoaded,
          reason: 'local export catalog loaded',
        );
        c.exportedPaths = [oldPath];

        final pending = c.renameLocalExport(oldPath, '新周会');
        await _waitUntilOrCap(
          () => !File(oldPath).existsSync() && File(newPath).existsSync(),
          const Duration(milliseconds: 200),
        );
        gate.complete();
        final renamed = await pending;
        await c.transcriptsReady;
        await TranscriptStore.debugDrainPendingWrites();

        expect(renamed, newPath);
        expect(File(newPath).existsSync(), isTrue);
        expect(File(oldPath).existsSync(), isFalse);
        expect(
          c.transcriptsByPath.containsKey(oldPath),
          isFalse,
          reason: 'the old path must not be restored by the late load',
        );
        expect(
          c.transcriptsByPath[newPath],
          '说话人 1：旧路径转写',
          reason:
              'historical transcript text migrates to the renamed key when '
              'the new key has no value',
        );
        expect(c.transcriptsByFileId[fileId], '说话人 1：旧路径转写');
        expect(c.speakerAliasesByPath.containsKey(oldPath), isFalse);
        expect(c.speakerAliasesByPath[newPath], {'1': '旧别名'});

        final disk = _readDiskTranscripts();
        final byPath = disk['byPath'] as Map;
        final aliasesByPath = disk['aliasesByPath'] as Map;
        final metadata = disk['metadata'] as Map;
        final translations = disk['translations'] as Map;
        expect(byPath.containsKey(oldPath), isFalse);
        expect(byPath[newPath], '说话人 1：旧路径转写');
        expect(aliasesByPath.containsKey(oldPath), isFalse);
        expect(aliasesByPath[newPath], {'1': '旧别名'});
        expect(
          metadata.containsKey('path:$oldPath'),
          isFalse,
          reason: 'path-scoped metadata must migrate with the rename',
        );
        expect(metadata['path:$newPath'], isA<Map>());
        expect(translations.containsKey('path:$oldPath'), isFalse);
        expect((translations['path:$newPath'] as Map)['text'], '旧路径译文');
      },
    );

    test('a transcript already written to the renamed key wins over historical text', () async {
      final fileId = _newFileId();
      final oldPath = _root.exportPath(fileId);
      final newPath = p.join(
        p.dirname(oldPath),
        ExportCatalog.renamedFileName(oldPath, '新周会'),
      );
      Directory(p.dirname(oldPath)).createSync(recursive: true);
      File(oldPath).writeAsBytesSync(List<int>.filled(64, 7), flush: true);
      _writeTranscriptsJson(
        TranscriptStore.encode(
          byPath: {oldPath: '旧历史文本'},
          byFileId: {fileId: '旧历史文本'},
          aliasesByPath: const {},
          aliasesByFileId: const {},
        ),
      );

      final gate = Completer<void>();
      TranscriptStore.debugLoadGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
        TranscriptStore.debugLoadGate = null;
      });
      final c = _controller(
        _newBle(),
        loadPersistedState: true,
        connected: false,
      );
      await _until(
        () => c.localLibraryLoaded,
        reason: 'local export catalog loaded',
      );
      c.exportedPaths = [oldPath];
      c.transcriptsByPath[newPath] = '新转写';
      c.transcriptsByFileId[fileId] = '新转写';

      final pending = c.renameLocalExport(oldPath, '新周会');
      await _waitUntilOrCap(
        () => !File(oldPath).existsSync() && File(newPath).existsSync(),
        const Duration(milliseconds: 200),
      );
      gate.complete();
      await pending;
      await c.transcriptsReady;
      await TranscriptStore.debugDrainPendingWrites();

      expect(c.transcriptsByPath[newPath], '新转写');
      expect(c.transcriptsByFileId[fileId], '新转写');
      expect(
        c.transcriptsByPath.containsKey(oldPath),
        isFalse,
        reason: 'the old path must not reappear next to the newer value',
      );
      final disk = _readDiskTranscripts();
      expect((disk['byPath'] as Map)[newPath], '新转写');
      expect((disk['byFileId'] as Map)['$fileId'], '新转写');
      expect((disk['byPath'] as Map).containsKey(oldPath), isFalse);
    });

    test('resetting a speaker alias during the startup load does not restore the old alias', () async {
      final fileId = _newFileId();
      final path = _root.exportPath(fileId);
      _writeTranscriptsJson(
        TranscriptStore.encode(
          byPath: {path: '说话人 1：你好'},
          byFileId: {fileId: '说话人 1：你好'},
          aliasesByPath: {
            path: {'1': '旧别名'},
          },
          aliasesByFileId: {
            fileId: {'1': '旧别名'},
          },
        ),
      );

      final gate = Completer<void>();
      TranscriptStore.debugLoadGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
        TranscriptStore.debugLoadGate = null;
      });
      final c = _controller(
        _newBle(),
        loadPersistedState: true,
        connected: false,
      );
      c.transcriptsByPath[path] = '说话人 1：你好';

      final pending = c.renameTranscriptSpeaker(path, '1', '说话人 1');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      gate.complete();
      await pending;
      await c.transcriptsReady;
      await TranscriptStore.debugDrainPendingWrites();

      expect(c.transcriptsByPath[path], '说话人 1：你好');
      expect(
        c.speakerAliasesByPath[path] ?? const <String, String>{},
        isEmpty,
        reason: 'a reset to the default label must not be undone by the load',
      );
      expect(
        c.speakerAliasesByFileId[fileId] ?? const <String, String>{},
        isEmpty,
        reason: 'the file-id alias must stay reset as well',
      );

      final disk = _readDiskTranscripts();
      final aliasesByPath = disk['aliasesByPath'] as Map;
      final aliasesByFileId = disk['aliasesByFileId'] as Map;
      expect((aliasesByPath[path] as Map?)?.containsKey('1') ?? false, isFalse);
      expect(
        (aliasesByFileId['$fileId'] as Map?)?.containsKey('1') ?? false,
        isFalse,
      );
      expect((disk['byPath'] as Map)[path], '说话人 1：你好');
    });
  });

  group('self-test start timeout', () {
    testWidgets('a start timeout before 01 abandons the late start', (
      tester,
    ) async {
      final store = _GatedLoadStore(debugFile: _journalFile);
      addTearDown(() {
        if (!store.loadGate.isCompleted) store.loadGate.complete();
      });
      final ble = _newBle();
      final asr = _RecordingAsr();
      final c = _controller(ble, store: store, asr: asr);
      // Load is gated: runner.start() has armed its 12 s timer while the
      // controller start is still waiting for settings.
      final startFuture = c.startSelfTest();
      await tester.pump();
      expect(c.selfTestState.value.phase, SelfTestPhase.starting);
      expect(ble.startWrites, 0);

      for (var i = 0; i < 13; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(c.selfTestState.value.phase, SelfTestPhase.failed);
      expect(c.selfTestState.value.failure, SelfTestFailure.startTimeout);

      // The gated settings load now completes; the timed-out attempt must not
      // send 01 or leave a take behind.
      store.loadGate.complete();
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await startFuture;

      final startWrites = ble.startWrites;
      final recording = c.recording;
      final activeStartedAt = c.activeTakeStartedAt;
      final appTokens = store.takes
          .where((take) => take.owner == TakeOwner.app && take.token > 0)
          .map((take) => take.token)
          .toList();
      final preparing = store.takes
          .where((take) => take.phase == TakePhase.preparing)
          .toList();
      final asrStarts = List<int>.of(asr.startTakeTokens);
      final phase = c.selfTestState.value.phase;
      final failure = c.selfTestState.value.failure;
      c.dispose();
      await tester.pump(const Duration(seconds: 3));
      await store.close();

      expect(
        startWrites,
        0,
        reason: 'a timed-out self-test must not send 0x18/82 01',
      );
      expect(
        recording,
        isFalse,
        reason: 'the late start must not leave the app recording',
      );
      expect(
        activeStartedAt,
        isNull,
        reason: 'the late start must not leave an unowned app take',
      );
      expect(
        appTokens,
        isEmpty,
        reason: 'the timed-out attempt must not mint an app take token',
      );
      expect(
        preparing,
        isEmpty,
        reason:
            'a timed-out attempt must not leave an unresolved preparing '
            'journal row',
      );
      expect(
        asrStarts,
        isEmpty,
        reason:
            'a timed-out attempt that never sent 01 must not start an ASR '
            'take',
      );
      expect(phase, SelfTestPhase.failed);
      expect(failure, SelfTestFailure.startTimeout);
    });

    testWidgets(
      'a start timeout after 01 was sent stops the take immediately',
      (tester) async {
        final ble = _newBle(probeRecording: null);
        final c = _controller(
          ble,
          autoDelete: true,
          probeTimeout: const Duration(seconds: 20),
        );
        ble.emitStopStatusOnStop = true;
        final startFuture = c.startSelfTest();
        await tester.pump();
        expect(ble.getInfoWrites, 1);

        // Keep the probe unanswered until just before the self-test timeout.
        for (var i = 0; i < 11; i++) {
          await tester.pump(const Duration(seconds: 1));
        }
        expect(ble.startWrites, 0);
        ble.armNextStartHold();
        ble.emitDeviceInfo(false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));
        expect(
          ble.startWrites,
          1,
          reason: 'the app start command is now on the wire',
        );
        expect(ble.heldStarts, hasLength(1));

        // Cross the 12 s start timeout while the 01 write is still in flight.
        await tester.pump(const Duration(seconds: 1));
        expect(c.selfTestState.value.phase, SelfTestPhase.failed);
        expect(c.selfTestState.value.failure, SelfTestFailure.startTimeout);

        // Release the in-flight write. The controller must stop the take it may
        // have started instead of leaving it open.
        ble.releaseStartWrite();
        await tester.pump();
        for (var i = 0; i < 30 && ble.stopWrites == 0; i++) {
          await tester.pump(const Duration(milliseconds: 20));
        }
        final stops = ble.stopWrites;
        final pendingDeletes = c.pendingDeviceDeleteCount;
        final phase = c.selfTestState.value.phase;
        final failure = c.selfTestState.value.failure;
        c.dispose();
        await tester.pump(const Duration(seconds: 3));
        await startFuture;

        expect(
          stops,
          1,
          reason:
              'a self-test whose 01 was already sent must immediately send '
              '0x18/82 00 to stop the take',
        );
        expect(
          pendingDeletes,
          0,
          reason: 'the timed-out take must never become auto-deletable',
        );
        expect(phase, SelfTestPhase.failed);
        expect(failure, SelfTestFailure.startTimeout);
      },
    );

    testWidgets('a retry after a start timeout cannot revive the old attempt', (
      tester,
    ) async {
      final store = _GatedLoadStore(debugFile: _journalFile);
      addTearDown(() {
        if (!store.loadGate.isCompleted) store.loadGate.complete();
      });
      final ble = _newBle();
      final asr = _RecordingAsr();
      final c = _controller(ble, store: store, asr: asr);
      await c.setAsrEnabled(true);
      final first = c.startSelfTest();
      await tester.pump();
      expect(c.selfTestState.value.phase, SelfTestPhase.starting);

      for (var i = 0; i < 13; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(c.selfTestState.value.phase, SelfTestPhase.failed);
      expect(c.selfTestState.value.failure, SelfTestFailure.startTimeout);
      expect(ble.startWrites, 0);

      // Press self-test again immediately while the first start is still
      // waiting on settings. The retry attempt must not clear the old
      // attempt's cancelled marker.
      final retry = c.startSelfTest();
      await tester.pump();
      store.loadGate.complete();
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await first;
      await retry;

      final startWrites = ble.startWrites;
      final recording = c.recording;
      final activeStartedAt = c.activeTakeStartedAt;
      final appTokens = store.takes
          .where((take) => take.owner == TakeOwner.app && take.token > 0)
          .map((take) => take.token)
          .toList();
      final preparing = store.takes
          .where((take) => take.phase == TakePhase.preparing)
          .toList();
      final asrStarts = List<int>.of(asr.startTakeTokens);
      final phase = c.selfTestState.value.phase;
      c.dispose();
      await tester.pump(const Duration(seconds: 3));
      await store.close();

      expect(
        preparing,
        isEmpty,
        reason: 'neither attempt may leave an unresolved preparing row',
      );
      expect(
        startWrites,
        lessThanOrEqualTo(1),
        reason: 'at most one legitimate start (a queued retry) may go out',
      );
      if (phase == SelfTestPhase.failed) {
        expect(
          startWrites,
          0,
          reason:
              'a failed self-test must not send 01 from the timed-out '
              'attempt after the retry cleared its cancellation',
        );
        expect(
          recording,
          isFalse,
          reason: 'no orphan device take may outlive a failed self-test',
        );
        expect(
          activeStartedAt,
          isNull,
          reason: 'no orphan app take may outlive a failed self-test',
        );
        expect(
          appTokens,
          isEmpty,
          reason: 'the timed-out attempt must not mint an app token',
        );
        expect(
          asrStarts,
          isEmpty,
          reason: 'the timed-out attempt must not start an ASR session',
        );
      } else {
        expect(
          phase,
          isNot(SelfTestPhase.done),
          reason: 'without a token the retry cannot already be complete',
        );
        expect(
          appTokens,
          isNotEmpty,
          reason: 'an active retry must own a positive app token',
        );
      }
    });
  });

  group('self-test cancelled start delete recovery', () {
    testWidgets(
      'a self-test cancelled while settings load re-arms pending auto deletes',
      (tester) async {
        final store = _GatedSettingsStore(debugFile: _journalFile);
        addTearDown(() {
          if (!store.loadGate.isCompleted) store.loadGate.complete();
        });
        // The device answers list requests: the seeded candidate (160 B
        // listed, a 1 B local copy) only leaves the pending list once a
        // requested inventory generation proves the listed size — as a
        // finalize-tail claim, never as a delete.
        final ble = _newBle();
        final c = _controller(
          ble,
          store: store,
          autoDelete: true,
          deleteFlushDelay: const Duration(milliseconds: 20),
          retryDelays: const [Duration(milliseconds: 20)],
          preStartWait: const Duration(milliseconds: 50),
        );
        final id = _newFileId();
        final path = _root.exportPath(id);
        Directory(p.dirname(path)).createSync(recursive: true);
        File(path).writeAsBytesSync(const [1], flush: true);
        c.files = [_entry(id, frames: 1)];
        ble.deviceFiles[id] = OfflineFileEntry.listUnitsPerFrame;
        c.seedPendingDeviceDeleteForTesting(fileId: id, opusPath: path);

        final selfTest = c.startSelfTest();
        await tester.pump();
        expect(c.selfTestState.value.phase, SelfTestPhase.starting);
        await _retryDeletesWhilePumping(tester, c);
        await tester.pump(const Duration(milliseconds: 60));
        expect(c.pendingDeviceDeleteCount, 1);
        expect(ble.deleteCount(id), 0);

        for (var i = 0; i < 13; i++) {
          await tester.pump(const Duration(seconds: 1));
        }
        expect(c.selfTestState.value.failure, SelfTestFailure.startTimeout);

        store.loadGate.complete();
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        await selfTest;
        final pending = c.pendingDeviceDeleteCount;
        final deletes = ble.deleteCount(id);
        c.dispose();
        await tester.pump(const Duration(seconds: 3));
        await store.close();

        expect(
          pending,
          0,
          reason:
              'cancelling the start before its take opens must reschedule the '
              'pending auto-delete candidate',
        );
        expect(deletes, 0, reason: 'manifest mismatch drops the candidate');
      },
    );

    testWidgets(
      'a self-test cancelled after 01 re-arms pending auto deletes once its stop settles',
      (tester) async {
        final ble = _newBle(probeRecording: null)..answerListRequests = false;
        final c = _controller(
          ble,
          autoDelete: true,
          probeTimeout: const Duration(seconds: 20),
          deleteFlushDelay: const Duration(milliseconds: 20),
          retryDelays: const [Duration(milliseconds: 20)],
          preStartWait: const Duration(milliseconds: 50),
        );
        final id = _newFileId();
        final path = _root.exportPath(id);
        Directory(p.dirname(path)).createSync(recursive: true);
        File(path).writeAsBytesSync(const [1], flush: true);
        c.files = [_entry(id, frames: 1)];
        ble.deviceFiles[id] = OfflineFileEntry.listUnitsPerFrame;
        c.seedPendingDeviceDeleteForTesting(
          fileId: id,
          opusPath: path,
          deleteWritten: true,
        );
        expect(c.pendingDeviceDeleteCount, 1);

        ble.armNextStartHold();
        ble.armNextStopHold();
        final selfTest = c.startSelfTest();
        await tester.pump();
        for (var i = 0; i < 11; i++) {
          await tester.pump(const Duration(seconds: 1));
        }
        ble.emitDeviceInfo(false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));
        expect(ble.startWrites, 1);
        expect(ble.heldStarts, isNotEmpty);

        await _retryDeletesWhilePumping(tester, c);
        await tester.pump(const Duration(milliseconds: 60));
        expect(c.pendingDeviceDeleteCount, 1);
        expect(ble.deleteCount(id), 0);

        await tester.pump(const Duration(seconds: 1));
        expect(c.selfTestState.value.failure, SelfTestFailure.startTimeout);

        ble.releaseStartWrite();
        for (var i = 0; i < 40 && ble.stopWrites == 0; i++) {
          await tester.pump(const Duration(milliseconds: 10));
        }
        expect(
          ble.stopWrites,
          1,
          reason: 'the cancelled start immediately stops the take it opened',
        );
        await ble.stopWriteEntered;

        ble.emitStatus(0);
        await tester.pump(const Duration(milliseconds: 10));
        ble.releaseStopWrite();
        for (var i = 0; i < 40; i++) {
          await tester.pump(const Duration(milliseconds: 20));
        }
        await selfTest;
        final pending = c.pendingDeviceDeleteCount;
        final deletes = ble.deleteCount(id);
        c.dispose();
        await tester.pump(const Duration(seconds: 3));

        expect(
          pending,
          0,
          reason:
              'the status-0 reschedule swallowed during the cancelled stop '
              'must run after the start/stop window ends',
        );
        expect(deletes, 0, reason: 'manifest mismatch drops the candidate');
      },
    );
  });

  group('start window delete guard', () {
    test('a probe-timeout start blocks concurrent delete writes and retires the candidate', () async {
      final ble = _newBle();
      final c = _controller(
        ble,
        autoDelete: true,
        probeTimeout: const Duration(milliseconds: 200),
        deleteFlushDelay: const Duration(seconds: 5),
        retryDelays: const [Duration(seconds: 5)],
        preStartWait: const Duration(milliseconds: 200),
      );
      final id = _newFileId();
      final seeded = await _seedPendingDeleteCandidate(c, ble, id);
      expect(c.pendingDeviceDeleteCount, 1);
      expect(ble.deleteCount(id), 0);

      // Second start: the idle probe never answers, and 01 is held on the
      // wire so the pre-start window is observable both before and after the
      // command reaches the device.
      final getsBefore = ble.getInfoWrites;
      ble.probeRecording = null;
      ble.armNextStartHold();
      final start = c.startRecord();
      await _until(
        () => ble.getInfoWrites > getsBefore,
        reason: 'start probe request sent',
      );

      // Concurrent deletion attempt while the start probe is still pending.
      final flushDuringProbe = c.retryPendingDeviceDeletes();
      await _pumpReal(const Duration(milliseconds: 80));

      // Wait for the probe timeout to move the start into the held 01 write.
      await ble.startWriteEntered.timeout(const Duration(seconds: 3));
      expect(ble.startWrites, 2);

      // A second deletion attempt while the 01 write is in flight.
      final flushDuringStart = c.retryPendingDeviceDeletes();
      await _pumpReal(const Duration(milliseconds: 80));
      expect(
        ble.deleteCount(id),
        0,
        reason:
            'no delete command may be written during the pre-start probe '
            'or the in-flight 01 window',
      );

      ble.releaseStartWrite();
      expect(await start, isTrue);
      await flushDuringProbe.timeout(
        const Duration(seconds: 2),
        onTimeout: () => fail(
          'the blocked delete flush during the probe must '
          'settle once the start resolves',
        ),
      );
      await flushDuringStart.timeout(
        const Duration(seconds: 2),
        onTimeout: () => fail(
          'the blocked delete flush during the start '
          'write must settle once the start resolves',
        ),
      );
      await _pumpReal(const Duration(milliseconds: 120));

      expect(
        ble.deleteCount(id),
        0,
        reason:
            'no delete command may be written during the pre-start probe '
            'or the in-flight 01 window',
      );
      expect(
        c.pendingDeviceDeleteCount,
        0,
        reason: 'a successful 01 retires the unwritten candidate fail-closed',
      );
      expect(c.recording, isTrue, reason: 'the start itself succeeds');
      expect(File(seeded.path).existsSync(), isTrue);
      final status = c.deviceDeleteStatusForFileId(id);
      expect(
        status?.stage == DeviceDeleteStage.deleted &&
            status?.reason == DeviceDeleteReason.confirmed,
        isFalse,
        reason:
            'the start window must not turn the candidate into a '
            'confirmed deletion',
      );
    });

    test(
      'a failed start releases the delete guard for the pending candidate',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _newBle();
        final c = _controller(
          ble,
          store: store,
          autoDelete: true,
          probeTimeout: const Duration(milliseconds: 200),
          deleteFlushDelay: const Duration(seconds: 5),
          retryDelays: const [Duration(seconds: 5)],
          preStartWait: const Duration(milliseconds: 200),
        );
        final id = _newFileId();
        final seeded = await _seedPendingDeleteCandidate(c, ble, id);
        expect(c.pendingDeviceDeleteCount, 1);

        final getsBefore = ble.getInfoWrites;
        ble.probeRecording = null;
        ble.armNextStartHold();
        final start = c.startRecord();
        await _until(
          () => ble.getInfoWrites > getsBefore,
          reason: 'start probe request sent',
        );
        final duringProbe = c.retryPendingDeviceDeletes();
        await _pumpReal(const Duration(milliseconds: 80));
        await ble.startWriteEntered.timeout(const Duration(seconds: 3));
        final duringStart = c.retryPendingDeviceDeletes();
        await _pumpReal(const Duration(milliseconds: 80));
        expect(
          ble.deleteCount(id),
          0,
          reason: 'no delete command may be written before the start resolves',
        );

        ble.releaseStartWrite(fail: true);
        expect(
          await start,
          isFalse,
          reason: 'the held start write is rejected by the fake',
        );
        await duringProbe.timeout(
          const Duration(seconds: 2),
          onTimeout: () => fail(
            'the blocked delete flush during the probe must '
            'settle once the failed start releases the guard',
          ),
        );
        await duringStart.timeout(
          const Duration(seconds: 2),
          onTimeout: () => fail(
            'the blocked delete flush during the start '
            'write must settle once the failed start releases the guard',
          ),
        );
        await _pumpReal(const Duration(milliseconds: 120));
        expect(c.recording, isFalse);
        expect(
          c.pendingDeviceDeleteCount,
          1,
          reason: 'a failed start keeps the pending delete candidate',
        );

        if (ble.deleteCount(id) == 0) {
          await c.retryPendingDeviceDeletes();
        }
        await _until(
          () => ble.deleteCount(id) == 1,
          reason:
              'the pending delete resumes after the failed start releases '
              'its guard',
        );
        expect(File(seeded.path).existsSync(), isTrue);
      },
    );

    test('a busy-device start refusal resumes pending auto deletes', () async {
      final ble = _newBle(probeRecording: null);
      // The device answers list requests: the seeded candidate (160 B listed,
      // a 1 B local copy) only leaves the pending list once a requested
      // inventory generation proves the listed size — as a finalize-tail claim,
      // never as a delete. While the probe holds the start window every pass
      // still holds, so that needs the reschedule of the refused start branch
      // under test.
      final c = _controller(
        ble,
        autoDelete: true,
        probeTimeout: const Duration(seconds: 5),
        deleteFlushDelay: const Duration(milliseconds: 20),
        retryDelays: const [Duration(milliseconds: 20)],
        preStartWait: const Duration(milliseconds: 50),
      );
      final id = _newFileId();
      final path = _root.exportPath(id);
      Directory(p.dirname(path)).createSync(recursive: true);
      File(path).writeAsBytesSync(const [1], flush: true);
      c.files = [_entry(id, frames: 1)];
      ble.deviceFiles[id] = OfflineFileEntry.listUnitsPerFrame;
      c.seedPendingDeviceDeleteForTesting(fileId: id, opusPath: path);
      expect(c.pendingDeviceDeleteCount, 1);

      final getsBefore = ble.getInfoWrites;
      final start = c.startRecord();
      await _until(
        () => ble.getInfoWrites > getsBefore,
        reason: 'start probe request sent',
      );

      // Burn the retry ladder while the start probe holds the start window.
      await c.retryPendingDeviceDeletes();
      await _pumpReal(const Duration(milliseconds: 60));
      expect(ble.deleteCount(id), 0);
      expect(c.pendingDeviceDeleteCount, 1);

      // Answer the probe with a busy device: the start refuses immediately.
      ble.emitDeviceInfo(true);
      expect(await start, isFalse);
      expect(c.errorMessage, contains('设备已在录音'));
      // The busy answer also surfaced a device take. Simulate the device going
      // idle without sending status 0: a status-0 frame has its own reschedule
      // path, and this isolates the refusal branch under test.
      c.recording = false;

      await _until(
        () => c.pendingDeviceDeleteCount == 0,
        timeout: const Duration(seconds: 1),
        reason: 'a refused start must reschedule the held delete candidate',
      );
      expect(
        ble.deleteCount(id),
        0,
        reason:
            'the rescheduled candidate drops on manifest mismatch, never '
            'writing another delete for the refused start',
      );
    });

    test('an unanswered probe with an open device take resumes pending auto deletes', () async {
      final ble = _newBle();
      final c = _controller(
        ble,
        autoDelete: true,
        probeTimeout: const Duration(milliseconds: 300),
        deleteFlushDelay: const Duration(milliseconds: 20),
        retryDelays: const [Duration(milliseconds: 20)],
        preStartWait: const Duration(milliseconds: 50),
      );
      final fileId = _newFileId();
      await _beginAppTake(c, ble, fileId, slices: 1);
      ble.emitConnection(false);
      await _until(() => !c.connected, reason: 'link dropped');

      // A fresh link to the same recorder where the App take may still be open.
      ble.connectedFlag = true;
      c.connected = true;
      c.phase = AppPhase.ready;
      c.encryptReady = true;
      expect(c.deviceTakeMayBeOpen, isTrue);

      final id = _newFileId();
      final path = _root.exportPath(id);
      Directory(p.dirname(path)).createSync(recursive: true);
      File(path).writeAsBytesSync(const [1], flush: true);
      c.files = [_entry(id, frames: 1)];
      ble.deviceFiles[id] = OfflineFileEntry.listUnitsPerFrame;
      c.seedPendingDeviceDeleteForTesting(fileId: id, opusPath: path);
      expect(c.pendingDeviceDeleteCount, 1);
      ble.probeRecording = null;

      final getsBefore = ble.getInfoWrites;
      final start = c.startRecord();
      await _until(
        () => ble.getInfoWrites > getsBefore,
        reason: 'start probe request sent',
      );
      await c.retryPendingDeviceDeletes();
      await _pumpReal(const Duration(milliseconds: 60));
      expect(ble.deleteCount(id), 0);
      expect(c.pendingDeviceDeleteCount, 1);

      // The probe times out while an App take may still be open on the device.
      expect(await start, isFalse);
      expect(c.recording, isFalse);
      expect(c.errorMessage, contains('设备可能仍在录音'));

      await _until(
        () => c.pendingDeviceDeleteCount == 0,
        timeout: const Duration(seconds: 1),
        reason: 'the unanswered-probe refusal must reschedule held deletes',
      );
      expect(ble.deleteCount(id), 0);
    });
  });
}

// ---------- shared helpers ----------

RecorderController _controller(
  _LifecycleBle ble, {
  TakeIdentityStore? store,
  AsrService? asr,
  bool loadPersistedState = false,
  bool connected = true,
  bool autoDelete = false,
  bool autoRealtime = false,
  Duration probeTimeout = const Duration(milliseconds: 60),
  Duration deleteFlushDelay = const Duration(milliseconds: 20),
  List<Duration> retryDelays = const [Duration(milliseconds: 40)],
  Duration preStartWait = const Duration(milliseconds: 300),
  DateTime Function()? clock,
  Future<OpusSampleVerdict> Function(String path)? opusProbe,
}) {
  final c = RecorderController(
    loadPersistedState: loadPersistedState,
    ble: ble,
    clock: clock ?? () => _fixedNow,
    takeIdentityStore: store,
    asrService: asr,
    deviceStartProbeTimeout: probeTimeout,
    deviceDeleteFlushDelay: deleteFlushDelay,
    deviceDeleteRetryDelays: retryDelays,
    deviceDeletePreStartWait: preStartWait,
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 300),
    fileListRunTimeout: const Duration(milliseconds: 600),
    localStorageRefreshMinInterval: const Duration(minutes: 1),
    opusSampleProbe: opusProbe ?? (_) async => OpusSampleVerdict.ok,
    audioProfileSink: (_) async {},
    persistedDeviceLoader: () async => (bound: false, device: null, info: null),
  );
  if (connected) {
    c.connected = true;
    c.phase = AppPhase.ready;
    c.activeDevice = ScannedDevice(
      id: _deviceId,
      name: 'Recorder $_deviceId',
      rssi: -50,
    );
  }
  c.encryptReady = true;
  c.autoRealtime = autoRealtime;
  c.autoDeleteDeviceRecordings = autoDelete;
  addTearDown(c.dispose);
  return c;
}

_LifecycleBle _newBle({bool? probeRecording = false}) {
  final ble = _LifecycleBle()..probeRecording = probeRecording;
  addTearDown(() async {
    ble.releaseAllHeldStartWrites();
    await ble.dispose();
  });
  return ble;
}

TakeIdentityStore _newStore() {
  final store = TakeIdentityStore(debugFile: _journalFile);
  addTearDown(store.close);
  return store;
}

Future<int> _beginAppTake(
  RecorderController c,
  _LifecycleBle ble,
  int fileId, {
  int slices = 2,
}) async {
  ble.probeRecording = false;
  expect(await c.startRecord(), isTrue, reason: 'app start accepted');
  ble.emitRecordStatus(fileId);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    reason: 'realtime active for $fileId',
  );
  for (var seq = 0; seq < slices; seq++) {
    ble.emitSlice(seq);
    await Future<void>.delayed(Duration.zero);
  }
  await _until(
    () => c.realtimeState.bytesReceived == slices * 160,
    reason: 'slices received for $fileId',
  );
  final token = c.realtimeState.takeToken;
  expect(token, isNotNull, reason: 'live session carries a token');
  return token!;
}

/// Seeds a pending auto-delete candidate from an app-owned take.
///
/// The local export has exactly 480 bytes and the device manifest reports the
/// same payload size (three list units per frame). The controller is expected
/// to be configured with a long delete flush delay so the candidate stays
/// unwritten until a test triggers it explicitly.
Future<({String path, int takeToken})> _seedPendingDeleteCandidate(
  RecorderController c,
  _LifecycleBle ble,
  int fileId, {
  int bytes = 480,
}) async {
  ble.probeRecording = false;
  expect(await c.startRecord(), isTrue, reason: 'app start accepted');
  final takeToken = _fixedNow.millisecondsSinceEpoch + ble.startWrites - 1;
  final path = _root.exportPath(fileId);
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
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    reason: 'injected live state accepted',
  );
  ble.deviceFiles[fileId] = 3 * OfflineFileEntry.listUnitsPerFrame;
  await c.stopRecord();
  ble.emitStatus(0);
  await _until(
    () => !c.recording && !c.recordingPaused,
    reason: 'device confirmed stop',
  );
  await _until(
    () => c.files.any((entry) => entry.fileId == fileId),
    reason: 'status-0 inventory published the manifest entry',
  );
  c.files = [_entry(fileId)];
  c.handleRealtimeStateForTesting(
    RealtimeStreamState(
      fileId: fileId,
      path: path,
      bytesReceived: bytes,
      finalizeReason: 'done',
      takeToken: takeToken,
    ),
  );
  await _until(
    () => c.pendingDeviceDeleteCount == 1,
    reason: 'done final queued a pending delete candidate',
  );
  return (path: path, takeToken: takeToken);
}

Future<void> _pumpReal(Duration duration) => Future<void>.delayed(duration);

/// The storage card's retry action inside a fake-clock test.
///
/// An explicit retry waits for the inventory generation a held candidate asked
/// the device for, and that generation only advances with fake time: pump
/// until the retry has settled.
Future<void> _retryDeletesWhilePumping(
  WidgetTester tester,
  RecorderController c,
) async {
  var settled = false;
  final retry = c.retryPendingDeviceDeletes().whenComplete(
    () => settled = true,
  );
  for (var i = 0; i < 150 && !settled; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(settled, isTrue, reason: 'the explicit retry settles');
  await retry;
}

void _writeTranscriptsJson(Map<String, dynamic> data) {
  final file = _root.transcriptsFile;
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(jsonEncode(data), flush: true);
}

Map<String, dynamic> _readDiskTranscripts() {
  final raw = _root.transcriptsFile.readAsStringSync();
  return jsonDecode(raw) as Map<String, dynamic>;
}

Future<void> _finishTake(RecorderController c, _LifecycleBle ble) async {
  if (c.recording) {
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(
      () => !c.recording && !c.recordingPaused,
      reason: 'device confirmed stop',
    );
  }
  ble.emitFileDone();
  await _until(
    () => !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
    reason: 'realtime stream ended with done',
  );
}

/// Models the 2 s idle finalize of a long pause without waiting for wall time.
Future<void> _settleLongPause(
  RecorderController c,
  _LifecycleBle ble,
  int fileId,
  int token,
) async {
  await c.pauseRecord();
  ble.emitStatus(2);
  await _until(() => c.recordingPaused, reason: 'paused');
  final path = c.realtimeState.path ?? _root.exportPath(fileId);
  final bytes = c.realtimeState.bytesReceived;
  c.handleRealtimeStateForTesting(
    RealtimeStreamState(
      active: false,
      fileId: fileId,
      path: path,
      bytesReceived: bytes,
      finalizeReason: 'recording_paused',
      takeToken: token,
    ),
  );
  await _until(
    () => c.recordingPaused && c.activeTakeStartedAt == null,
    reason: 'long pause final released the in-memory app take',
  );
}

/// Waits for the real 2 s stream idle timer to finalize a pause.
Future<void> _settleLongPauseByIdleFinalize(RecorderController c) async {
  await _until(
    () =>
        !c.realtimeState.active &&
        c.realtimeState.finalizeReason == 'recording_paused',
    timeout: const Duration(seconds: 6),
    reason: 'realtime pause idle finalize',
  );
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

Future<void> _waitUntilOrCap(bool Function() predicate, Duration cap) async {
  final deadline = DateTime.now().add(cap);
  while (!predicate() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void _deletePath(FileSystemEntity entity) {
  try {
    final type = FileSystemEntity.typeSync(entity.path);
    if (type == FileSystemEntityType.directory) {
      Directory(entity.path).deleteSync(recursive: true);
    } else if (type == FileSystemEntityType.file ||
        type == FileSystemEntityType.link) {
      File(entity.path).deleteSync();
    }
  } catch (_) {}
}

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 3000 + _fileIdCounter++;
}

OfflineFileEntry _entry(int fileId, {int frames = 3}) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

Uint8List _sliceRaw(int seq, {int fill = 0xbc}) {
  final raw = Uint8List(9 + 4 + 1 + 160);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw[14] = fill;
  for (var i = 15; i < raw.length; i++) {
    raw[i] = 0x11;
  }
  return raw;
}

DecodedPacket _packet(
  int cmdType,
  int cmdId, {
  List<int> payload = const [],
  Uint8List? raw,
  int statusByte = 1,
}) => DecodedPacket(
  raw: raw ?? Uint8List(0),
  statusByte: statusByte,
  cmdType: cmdType,
  cmdId: cmdId,
  payload: payload is Uint8List ? payload : Uint8List.fromList(payload),
);

bool _isCmd(List<int> frame, int type, int id) =>
    frame.length >= 7 && frame[5] == type && frame[6] == id;

class _GatedLoadStore extends TakeIdentityStore {
  _GatedLoadStore({required super.debugFile}) : super(enabled: true);

  final Completer<void> loadGate = Completer<void>();

  @override
  Future<void> load() async {
    await loadGate.future;
  }
}

/// Delays the controller's settings readiness without requiring a valid
/// on-disk identity row: once [load] has been entered, candidate validation
/// treats the journal as disabled so seeded candidates stay observable.
class _GatedSettingsStore extends TakeIdentityStore {
  _GatedSettingsStore({required super.debugFile}) : super(enabled: true);

  final Completer<void> loadGate = Completer<void>();
  bool _loadEntered = false;

  @override
  bool get enabled => !_loadEntered;

  @override
  Future<void> load() async {
    _loadEntered = true;
    await loadGate.future;
  }
}

class _HeldStartWrite {
  final Completer<void> completer = Completer<void>();
  bool released = false;
  bool fail = false;
}

class _LifecycleBle extends FakeBleServiceBase {
  _LifecycleBle() : super(connectedFlag: true);

  int _rx = 0;
  bool _closed = false;

  final List<List<int>> writes = [];
  final Map<int, int> deviceFiles = {};
  final List<_HeldStartWrite> heldStarts = [];
  final List<int> deleteTargets = [];

  bool? probeRecording = false;
  bool answerListRequests = true;
  int getInfoWrites = 0;
  int startWrites = 0;
  int pauseWrites = 0;
  int stopWrites = 0;
  int listRequestCount = 0;
  int connectCalls = 0;
  int disconnectCalls = 0;
  bool holdStartWrites = false;
  bool emitStopStatusOnStop = false;
  bool emitPauseStatusOnPause = false;
  bool respondToEncryptHandshake = false;
  bool respondKeyedHeads = false;
  bool failStopWrites = false;
  bool removeFileOnDelete = true;
  bool autoAckDelete = true;
  bool rejectDelete = false;
  Duration deleteAckDelay = const Duration(milliseconds: 1);
  Duration listPageDelay = const Duration(milliseconds: 2);
  DeviceCrypto? _deviceCrypto;
  final Set<int> _headEmittedFor = <int>{};
  final Map<int, Uint8List> _fileKeys = <int, Uint8List>{};
  final Map<int, Uint8List> _fileNonces = <int, Uint8List>{};

  @override
  int get rxSeq => _rx;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnecting => false;

  @override
  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {
    connectCalls++;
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
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  void emitConnection(bool up) {
    connectedFlag = up;
    if (!_closed && !connectionController.isClosed) {
      connectionController.add(up);
    }
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    releaseAllHeldStartWrites();
    releaseStopWrite();
    releaseRealtimeStartWrite();
    releaseListWrite();
    await packetController.close();
    await connectionController.close();
  }

  bool _holdArmed = false;
  Completer<void>? _nextStartEntered;
  bool _stopHoldArmed = false;
  Completer<void>? _nextStopEntered;
  Completer<void>? _stopGate;
  bool _holdNextRealtimeStart = false;
  Completer<void>? _realtimeStartGate;
  Completer<void>? _realtimeStartEntered;
  bool _holdNextListWrite = false;
  Completer<void>? _listWriteGate;
  Completer<void>? _listWriteEntered;

  void armNextStartHold() {
    _holdArmed = true;
    _nextStartEntered = Completer<void>();
  }

  Future<void> get startWriteEntered {
    final future = _nextStartEntered?.future;
    if (future == null) {
      return Future<void>.error(StateError('no start write gate armed'));
    }
    return future;
  }

  void releaseStartWrite({bool fail = false}) {
    final gate = heldStarts.lastWhere(
      (g) => !g.released,
      orElse: () => throw StateError('no held start write to release'),
    );
    gate.released = true;
    gate.fail = fail;
    if (!gate.completer.isCompleted) gate.completer.complete();
  }

  void armRealtimeStartHold() {
    _holdNextRealtimeStart = true;
    _realtimeStartGate = Completer<void>();
    _realtimeStartEntered = Completer<void>();
  }

  Future<void> get realtimeStartEntered {
    final future = _realtimeStartEntered?.future;
    if (future == null) {
      return Future<void>.error(StateError('no realtime start gate armed'));
    }
    return future;
  }

  void releaseRealtimeStartWrite() {
    final gate = _realtimeStartGate;
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  void armNextStopHold() {
    _stopHoldArmed = true;
    _nextStopEntered = Completer<void>();
    _stopGate = Completer<void>();
  }

  Future<void> get stopWriteEntered {
    final future = _nextStopEntered?.future;
    if (future == null) {
      return Future<void>.error(StateError('no stop write gate armed'));
    }
    return future;
  }

  void releaseStopWrite() {
    final gate = _stopGate;
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  void armNextListHold() {
    _holdNextListWrite = true;
    _listWriteGate = Completer<void>();
    _listWriteEntered = Completer<void>();
  }

  Future<void> get listWriteEntered {
    final future = _listWriteEntered?.future;
    if (future == null) {
      return Future<void>.error(StateError('no list write gate armed'));
    }
    return future;
  }

  void releaseListWrite() {
    final gate = _listWriteGate;
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  void releaseNextStartWrite({bool fail = false}) =>
      releaseStartWrite(fail: fail);

  void releaseAllHeldStartWrites({bool fail = false}) {
    for (final gate in heldStarts) {
      if (gate.released) continue;
      gate.released = true;
      gate.fail = gate.fail || fail;
      if (!gate.completer.isCompleted) gate.completer.complete();
    }
  }

  int deleteCount(int fileId) =>
      deleteTargets.where((id) => id == fileId).length;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('not connected');
    if (_closed) return;
    final copy = List<int>.from(frame);
    writes.add(copy);

    if (_isCmd(copy, RxCmd.deviceInfoType, RxCmd.deviceInfoId)) {
      getInfoWrites++;
      final answer = probeRecording;
      if (answer != null) {
        Timer.run(() {
          if (!_closed && !packetController.isClosed) {
            emitDeviceInfo(answer);
          }
        });
      }
      return;
    }
    if (_isCmd(copy, RxCmd.audioType, RxCmd.audioControlId)) {
      final payload = copy.length > 9 ? copy[9] & 0xFF : -1;
      if (payload == 0x01) {
        startWrites++;
        if (_holdArmed) {
          _holdArmed = false;
          final gate = _HeldStartWrite();
          heldStarts.add(gate);
          final entered = _nextStartEntered;
          if (entered != null && !entered.isCompleted) entered.complete();
          await gate.completer.future;
          if (gate.fail) throw StateError('start write rejected');
        }
      } else if (payload == 0x02) {
        pauseWrites++;
        if (emitPauseStatusOnPause) {
          Timer.run(() {
            if (!_closed) emitStatus(2);
          });
        }
      } else if (payload == 0x00) {
        stopWrites++;
        if (_stopHoldArmed) {
          _stopHoldArmed = false;
          final entered = _nextStopEntered;
          if (entered != null && !entered.isCompleted) entered.complete();
          final gate = _stopGate;
          if (gate != null) await gate.future;
        }
        if (failStopWrites) throw StateError('stop write rejected');
        if (emitStopStatusOnStop) {
          Timer.run(() {
            if (!_closed) emitStatus(0);
          });
        }
      }
      return;
    }
    if (_isCmd(copy, RxCmd.encryptType, RxCmd.encryptHandshakeId)) {
      if (respondToEncryptHandshake) {
        final appPub = Uint8List.fromList(copy.sublist(9, copy.length - 1));
        final device = DeviceCrypto();
        final devicePub = device.ensureKeyPair();
        final shared = device.computeEcdhShared(appPub);
        if (shared != null) {
          device.completeHandshake(
            devicePublicKey: appPub,
            deviceSharedKey: shared,
          );
          _deviceCrypto = device;
          final raw = Uint8List(106);
          raw.setRange(9, 74, devicePub);
          raw.setRange(74, 106, shared);
          Timer.run(() {
            if (!_closed && !packetController.isClosed) {
              _emit(
                DecodedPacket(
                  raw: raw,
                  statusByte: 1,
                  cmdType: RxCmd.encryptType,
                  cmdId: RxCmd.encryptHandshakeId,
                  payload: Uint8List(0),
                ),
              );
            }
          });
        }
      }
      return;
    }
    if (_isCmd(copy, RxCmd.transportType, RxCmd.fileHeadId)) {
      final realtimeFlag = copy.length > 17 ? copy[17] & 0xFF : 0;
      final fileId = copy.length >= 17
          ? copy[13] | (copy[14] << 8) | (copy[15] << 16) | (copy[16] << 24)
          : 0;
      if (realtimeFlag == 1 && _holdNextRealtimeStart) {
        _holdNextRealtimeStart = false;
        final entered = _realtimeStartEntered;
        if (entered != null && !entered.isCompleted) entered.complete();
        final gate = _realtimeStartGate;
        if (gate != null) await gate.future;
      }
      if (realtimeFlag == 1 &&
          respondKeyedHeads &&
          _deviceCrypto != null &&
          _headEmittedFor.add(fileId)) {
        Timer.run(() {
          if (!_closed && !packetController.isClosed) _emitKeyedHead(fileId);
        });
      }
      return;
    }
    if (_isCmd(copy, RxCmd.transportTypeAlt, RxCmd.fileListId)) {
      listRequestCount++;
      if (_holdNextListWrite) {
        _holdNextListWrite = false;
        final entered = _listWriteEntered;
        if (entered != null && !entered.isCompleted) entered.complete();
        final gate = _listWriteGate;
        if (gate != null) await gate.future;
      }
      if (!answerListRequests) return;
      final entries = Map<int, int>.of(deviceFiles);
      Timer(listPageDelay, () {
        if (!_closed && !packetController.isClosed) emitListPage(entries);
      });
      return;
    }
    if (_isCmd(copy, RxCmd.transportType, RxCmd.deleteId)) {
      final fileId = copy.length >= 13
          ? copy[9] | (copy[10] << 8) | (copy[11] << 16) | (copy[12] << 24)
          : 0;
      deleteTargets.add(fileId);
      if (rejectDelete) {
        Timer(deleteAckDelay, () {
          if (!_closed) emitDeleteAck(success: false);
        });
        return;
      }
      if (!autoAckDelete) return;
      if (removeFileOnDelete) deviceFiles.remove(fileId);
      Timer(deleteAckDelay, () {
        if (!_closed) emitDeleteAck(success: true);
      });
      return;
    }
  }

  void _emitKeyedHead(int fileId) {
    final sessionKey = _deviceCrypto?.sessionKey;
    if (sessionKey == null || sessionKey.length != 32) return;
    final fileKey = _fileKeys.putIfAbsent(
      fileId,
      () => Uint8List.fromList(
        List<int>.generate(32, (i) => (0x40 + i * 7) & 0xFF),
      ),
    );
    final nonce = _fileNonces.putIfAbsent(
      fileId,
      () => Uint8List.fromList(
        List<int>.generate(16, (i) => (0x10 + i * 5) & 0xFF),
      ),
    );
    final sessionNonce = Uint8List.fromList(
      List<int>.generate(16, (i) => (0x30 + i * 3) & 0xFF),
    );
    final material = Uint8List.fromList([
      ...utf8.encode(DeviceCrypto.fileKeyMagic),
      ...fileKey,
    ]);
    final wrapped = DeviceCrypto.aesCtrDecrypt(
      data: material,
      key: sessionKey,
      iv: sessionNonce,
    );
    if (wrapped == null) return;
    final payload = Uint8List(87);
    payload.setRange(0, 4, u32Le(fileId));
    payload.setRange(4, 8, u32Le(3 * OfflineFileEntry.transportBytesPerFrame));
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
    final raw = Uint8List.fromList([...body, ProtocolFrame.checksum(body)]);
    _emit(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: RxCmd.transportType,
        cmdId: RxCmd.fileHeadId,
        payload: payload,
      ),
    );
  }

  void _emit(DecodedPacket packet) {
    if (_closed || packetController.isClosed) return;
    packetController.add(packet.withRxSeq(++_rx));
  }

  void emitDeviceInfo(bool recording) {
    final raw = Uint8List(66);
    raw[9] = 0;
    raw[10] = 8;
    raw[11] = 1;
    raw[59] = recording ? 1 : 0;
    _emit(_packet(RxCmd.deviceInfoType, RxCmd.deviceInfoId, raw: raw));
  }

  void emitRecordStatus(int fileId) => _emit(
    _packet(RxCmd.transportType, RxCmd.recordStatusId, payload: u32Le(fileId)),
  );

  void emitStatus(int status, {int? durationSec}) {
    final payload = durationSec == null
        ? <int>[status]
        : <int>[status, 0x01, ...u32Le(durationSec), 0, 0, 0];
    _emit(_packet(RxCmd.audioType, RxCmd.audioControlId, payload: payload));
  }

  void emitSlice(int seq, {int fill = 0xbc}) => _emit(
    _packet(
      RxCmd.transportType,
      RxCmd.fileSliceId,
      raw: _sliceRaw(seq, fill: fill),
    ),
  );

  void emitFileDone() => _emit(_packet(RxCmd.transportType, RxCmd.fileDoneId));

  void emitDeleteAck({bool success = true}) => _emit(
    _packet(RxCmd.transportType, RxCmd.deleteId, statusByte: success ? 1 : 0),
  );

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
    data.setUint32(offset, 0, Endian.little);
    data.setUint32(offset + 4, 0, Endian.little);
    _emit(
      _packet(
        RxCmd.transportTypeAlt,
        RxCmd.fileListId,
        payload: data.buffer.asUint8List(),
      ),
    );
  }
}

class _RecordingAsr extends AsrService {
  _RecordingAsr() : super.forTesting();

  final _events = StreamController<AsrEvent>.broadcast();
  final _health = ValueNotifier<AsrServiceHealth>(AsrServiceHealth.unknown);

  int startCalls = 0;
  int stopCalls = 0;
  final List<int> startTakeTokens = [];
  final List<({int token, int fileId})> bindFileCalls = [];
  final List<int> stopTakeTokens = [];

  @override
  AsrSettings settings = const AsrSettings();

  AsrAvailability probeResult = const AsrAvailability.ok();

  @override
  Future<AsrSettings> loadSettings() async => settings;

  @override
  Future<void> setEnabled(bool enabled) async {}

  void emit(AsrEvent event) => _events.add(event);

  @override
  Stream<AsrEvent> get events => _events.stream;

  @override
  ValueListenable<AsrServiceHealth> get health => _health;

  @override
  Future<AsrAvailability> probe() async {
    if (probeResult.available) {
      if (_health.value == AsrServiceHealth.unknown) {
        _health.value = AsrServiceHealth.stopped;
      }
    } else {
      _health.value = AsrServiceHealth.unavailable;
    }
    return probeResult;
  }

  @override
  void start() => startCalls++;

  @override
  Future<void> stop({
    Duration grace = const Duration(milliseconds: 400),
  }) async {
    stopCalls++;
    if (_health.value == AsrServiceHealth.starting ||
        _health.value == AsrServiceHealth.ready) {
      _health.value = AsrServiceHealth.stopped;
    }
  }

  @override
  void startTake(int takeToken, {int? fileId}) =>
      startTakeTokens.add(takeToken);

  @override
  void bindFile(int takeToken, int fileId) =>
      bindFileCalls.add((token: takeToken, fileId: fileId));

  @override
  void stopTake(int takeToken) => stopTakeTokens.add(takeToken);
}
