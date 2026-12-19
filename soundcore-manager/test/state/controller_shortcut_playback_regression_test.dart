// Regression coverage for two controller guardrails:
//
//   * a menu-bar recording shortcut request belongs to one reconnect attempt
//     and its target device: a drop, forced teardown, cancellation, timeout,
//     refusal or replacement must clear it so a later unrelated connection
//     never starts a recording;
//   * playback control continuations (play/pause, seek, speed) must hold the
//     playback generation guard so a stop/track switch/dispose that overtakes
//     them wins: no stale state, no error, no play() and no notification.
//
// Everything here is offline: a fake BLE service drives the reconnect state
// machine and a mocked just_audio platform channel drives the real
// `AudioPlayer` used by the controller. No device, socket or real port is
// touched.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path/path.dart' as p;

import '../support/fake_ble_service_base.dart';
import '../support/notification_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory storeDir;
  setUpAll(() async {
    storeDir = await Directory.systemTemp.createTemp('anker_controller_store_');
    DeviceStore.debugFileOverride = File(
      '${storeDir.path}/bound_device.json',
    );
  });
  tearDownAll(() async {
    DeviceStore.debugFileOverride = null;
    try {
      await storeDir.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() {
    installNotificationIsolation();
  });
  tearDown(clearNotificationIsolation);

  group('recording shortcut request lifecycle', () {
    test('a drop during the post-GATT delay clears the request and a later '
        'unrelated connect never records', () async {
      final ble = _ShortcutBle();
      final c = _shortcutController(ble)
        ..bound = true
        ..lastKnownDevice = _deviceA
        ..activeDevice = _deviceA;
      _disposeAfterSettling(c);

      await c.requestRecordingFromShortcut();
      expect(c.recordingShortcutPending, isTrue);
      expect(ble.startScanCalls, 1);

      ble.emitScan([_deviceA]);
      await _until(
        () => c.connected && c.phase == AppPhase.ready,
        reason: 'the reconnect reached the post-GATT delay',
      );
      expect(ble.connectCalls, 1);

      // The link disappears without a new state owner before the connect chain
      // resumes after its post-GATT delay.
      ble.connectedFlag = false;
      ble.emitConnection(false);
      await Future<void>.delayed(const Duration(milliseconds: 450));

      expect(
        c.recordingShortcutPending,
        isFalse,
        reason: 'the drop must consume the shortcut request',
      );
      expect(c.phase, isNot(AppPhase.connecting));
      expect(c.phase, isNot(AppPhase.ready));
      expect(c.statusMessage, isNot('正在连接…'));

      await c.connect(_deviceB);
      expect(
        ble.startRecordWrites,
        0,
        reason: 'a later unrelated connection must not start a recording',
      );
      expect(c.recording, isFalse);
      expect(c.recordingShortcutPending, isFalse);
    });

    test('a post-GATT superseded early return without a connection event '
        'clears the request, resets stale ready and reports the disconnect',
        () async {
      final ble = _ShortcutBle();
      final c = _shortcutController(ble)
        ..bound = true
        ..lastKnownDevice = _deviceA
        ..activeDevice = _deviceA;
      _disposeAfterSettling(c);

      await c.requestRecordingFromShortcut();
      ble.emitScan([_deviceA]);
      await _until(
        () => c.connected && c.phase == AppPhase.ready,
        reason: 'the reconnect reached the post-GATT delay',
      );

      // No connectionState event: the transport silently stops reporting a
      // live link, so the connect chain returns at its supersede check.
      ble.connectedFlag = false;
      var notifies = 0;
      c.addListener(() => notifies++);
      await Future<void>.delayed(const Duration(milliseconds: 450));

      expect(c.recordingShortcutPending, isFalse);
      expect(
        c.phase,
        AppPhase.idle,
        reason: 'the stale ready phase of the dead attempt must be cleared',
      );
      expect(c.statusMessage, '快捷录音未开始');
      expect(c.errorMessage, '连接已断开，请重新连接后重试');
      expect(
        notifies,
        1,
        reason: 'the failed attempt publishes its disconnect state once',
      );

      await c.connect(_deviceB);
      expect(
        ble.startRecordWrites,
        0,
        reason: 'the replaced attempt may not leak its request into connect()',
      );
      expect(c.recording, isFalse);
    });

    test('forceDisconnect during a pending scan clears the request', () async {
      final ble = _ShortcutBle();
      final c = _shortcutController(ble)
        ..bound = true
        ..lastKnownDevice = _deviceA
        ..activeDevice = _deviceA;
      _disposeAfterSettling(c);

      await c.requestRecordingFromShortcut();
      expect(c.recordingShortcutPending, isTrue);

      await c.forceDisconnect();
      expect(
        c.recordingShortcutPending,
        isFalse,
        reason: 'an explicit teardown cancels the shortcut request',
      );
      expect(c.phase, AppPhase.idle);

      await c.connect(_deviceA);
      expect(
        ble.startRecordWrites,
        0,
        reason: 'a manual reconnect after teardown must not auto-record',
      );
      expect(c.recording, isFalse);
    });

    test('stopScan cancels a pending shortcut request', () async {
      final ble = _ShortcutBle();
      final c = _shortcutController(ble)
        ..bound = true
        ..lastKnownDevice = _deviceA
        ..activeDevice = _deviceA;
      _disposeAfterSettling(c);

      await c.requestRecordingFromShortcut();
      expect(c.recordingShortcutPending, isTrue);

      await c.stopScan();
      expect(c.recordingShortcutPending, isFalse);

      await c.connect(_deviceA);
      expect(ble.startRecordWrites, 0);
    });

    test('stopRecord cancels a pending shortcut request', () async {
      final ble = _ShortcutBle();
      final c = _shortcutController(ble)
        ..bound = true
        ..lastKnownDevice = _deviceA
        ..activeDevice = _deviceA;
      _disposeAfterSettling(c);

      await c.requestRecordingFromShortcut();
      expect(c.recordingShortcutPending, isTrue);

      await c.stopRecord();
      expect(
        c.recordingShortcutPending,
        isFalse,
        reason: 'a stop command is an explicit override of the request',
      );

      await c.connect(_deviceA);
      expect(ble.startRecordWrites, 0);
    });

    test('dispose clears a pending shortcut request', () async {
      final ble = _ShortcutBle();
      final c = _shortcutController(ble)
        ..bound = true
        ..lastKnownDevice = _deviceA
        ..activeDevice = _deviceA;

      await c.requestRecordingFromShortcut();
      expect(c.recordingShortcutPending, isTrue);

      c.dispose();
      expect(
        c.recordingShortcutPending,
        isFalse,
        reason: 'no request state may outlive dispose',
      );
      await Future<void>.delayed(Duration.zero);
    });

    test('scan timeout still reports the 30 second error and later connect '
        'cannot record', () async {
      final ble = _ShortcutBle();
      final c = RecorderController(
        ble: ble,
        loadPersistedState: false,
        recordingShortcutScanTimeout: const Duration(milliseconds: 30),
      )
        ..bound = true
        ..lastKnownDevice = _deviceA
        ..activeDevice = _deviceA;
      _disposeAfterSettling(c);

      await c.requestRecordingFromShortcut();
      await Future<void>.delayed(const Duration(milliseconds: 70));

      expect(c.recordingShortcutPending, isFalse);
      expect(c.errorMessage, contains('30 秒'));

      await c.connect(_deviceA);
      expect(ble.startRecordWrites, 0);
    });

    test('a refused connect clears the pending request', () async {
      final ble = _ShortcutBle();
      final c = _shortcutController(ble)
        ..bound = true
        ..lastKnownDevice = _deviceA
        ..activeDevice = _deviceA;
      _disposeAfterSettling(c);

      await c.requestRecordingFromShortcut();
      expect(c.recordingShortcutPending, isTrue);

      c.exportProgress = ExportProgress(phase: ExportPhase.transferring);
      await c.connect(_deviceA);
      expect(c.recordingShortcutPending, isFalse);
      expect(c.errorMessage, contains('正在导出'));

      c.exportProgress = ExportProgress();
      await c.connect(_deviceA);
      expect(
        ble.startRecordWrites,
        0,
        reason: 'a blocked attempt cancels the request instead of deferring it',
      );
      expect(c.recording, isFalse);
    });

    test('a shortcut start overtaken by forceDisconnect does not publish the '
        'stale shortcut failure', () async {
      final ble = _ShortcutBle()
        ..connectedFlag = true
        ..hangInfoReply = true;
      final c = RecorderController(
        ble: ble,
        loadPersistedState: false,
        deviceStartProbeTimeout: const Duration(milliseconds: 60),
        recordingShortcutScanTimeout: const Duration(seconds: 2),
      )
        ..connected = true
        ..phase = AppPhase.ready
        ..encryptReady = true;
      _disposeAfterSettling(c);

      final request = c.requestRecordingFromShortcut();
      await _until(
        () => ble.deviceInfoWrites > 0,
        reason: 'the start probe write is in flight',
      );

      await c.forceDisconnect();
      await request;

      expect(
        c.statusMessage,
        isNot('快捷录音未开始'),
        reason: 'the shortcut wrapper must not overwrite teardown',
      );
      expect(c.errorMessage, isNot('快捷录音未开始'));
      expect(ble.startRecordWrites, 0);
    });

    test('a shortcut start overtaken by dispose does not publish the stale '
        'shortcut failure', () async {
      final ble = _ShortcutBle()
        ..connectedFlag = true
        ..hangInfoReply = true;
      final c = RecorderController(
        ble: ble,
        loadPersistedState: false,
        deviceStartProbeTimeout: const Duration(milliseconds: 60),
        recordingShortcutScanTimeout: const Duration(seconds: 2),
      )
        ..connected = true
        ..phase = AppPhase.ready
        ..encryptReady = true;

      final request = c.requestRecordingFromShortcut();
      await _until(
        () => ble.deviceInfoWrites > 0,
        reason: 'the start probe write is in flight',
      );

      c.dispose();
      await request;

      expect(
        c.statusMessage,
        isNot('快捷录音未开始'),
        reason: 'a disposed controller must not receive a late status copy',
      );
      await Future<void>.delayed(Duration.zero);
    });

    test('an in-flight scan from a cancelled request cannot consume the next '
        'request', () async {
      final ble = _ShortcutBle();
      final scanHold = Completer<void>();
      ble.holdNextStartScan = scanHold;
      final c = _shortcutController(ble)
        ..bound = true
        ..lastKnownDevice = _deviceA
        ..activeDevice = _deviceA;
      _disposeAfterSettling(c);

      final first = c.requestRecordingFromShortcut();
      await _until(() => ble.startScanCalls == 1);
      expect(c.recordingShortcutPending, isTrue);

      await c.forceDisconnect();
      expect(c.recordingShortcutPending, isFalse);

      await c.requestRecordingFromShortcut();
      expect(
        ble.startScanCalls,
        2,
        reason: 'the new request must start its own scan attempt',
      );
      expect(c.recordingShortcutPending, isTrue);

      scanHold.complete();
      await first;
      expect(
        c.recordingShortcutPending,
        isTrue,
        reason: 'the old scan continuation must not clear the new request',
      );
    });

    test('a connect to a different known device cancels the shortcut request',
        () async {
      final ble = _ShortcutBle();
      final c = _shortcutController(ble)
        ..bound = true
        ..lastKnownDevice = _deviceA
        ..activeDevice = _deviceA;
      _disposeAfterSettling(c);

      await c.requestRecordingFromShortcut();
      expect(c.recordingShortcutPending, isTrue);

      await c.connect(_deviceB);
      expect(
        c.recordingShortcutPending,
        isFalse,
        reason: 'the request targets the saved recorder, not another device',
      );
      expect(
        ble.startRecordWrites,
        0,
        reason: 'a connect to an unrelated recorder must not auto-record',
      );
      expect(c.recording, isFalse);
    });

    test('a same-MAC different-ID candidate matches the saved shortcut target',
        () async {
      final saved = _device('saved-D3200', mac: 'AA:BB:CC:DD:EE:FF');
      final candidate = _device('candidate-D3200', mac: 'AA:BB:CC:DD:EE:FF');
      final ble = _ShortcutBle();
      final c = _shortcutController(ble)
        ..bound = true
        ..lastKnownDevice = saved
        ..activeDevice = saved;
      _disposeAfterSettling(c);

      await c.requestRecordingFromShortcut();
      ble.emitScan([candidate]);
      await _until(
        () => ble.startRecordWrites > 0 || !c.recordingShortcutPending,
        timeout: const Duration(seconds: 5),
      );

      expect(ble.connectCalls, 1);
      expect(c.recordingShortcutPending, isFalse);
      expect(
        ble.startRecordWrites,
        1,
        reason: 'the candidate is the saved tracker by MAC and starts once',
      );
      expect(c.recording, isTrue);
    });

    test('a suspended persisted-device load: a connecting device claims the '
        'unknown target, and a later mismatch clears it before 01', () async {
      final loader = Completer<PersistedDeviceState>();
      final ble = _ShortcutBle();
      final c = RecorderController(
        ble: ble,
        loadPersistedState: false,
        persistedDeviceLoader: () => loader.future,
        recordingShortcutScanTimeout: const Duration(seconds: 5),
      );
      _disposeAfterSettling(c);

      final request = c.requestRecordingFromShortcut();
      await Future<void>.delayed(Duration.zero);
      expect(c.recordingShortcutPending, isTrue);

      final connectGate = Completer<void>();
      ble.connectGate = connectGate;
      final connecting = c.connect(_deviceA);
      await _until(() => ble.connectCalls == 1);
      // The loader resolves to a different recorder while connect is parked
      // right after claiming the still-unknown target.
      loader.complete((bound: true, device: _deviceB, info: null));
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(
        c.recordingShortcutPending,
        isFalse,
        reason: 'the saved target does not match the claimed device',
      );

      connectGate.complete();
      await connecting;
      await request;
      expect(ble.startRecordWrites, 0);
      expect(c.recording, isFalse);
    });

    test('a suspended persisted-device load: a matching target still starts '
        'exactly once', () async {
      final loader = Completer<PersistedDeviceState>();
      final ble = _ShortcutBle();
      final c = RecorderController(
        ble: ble,
        loadPersistedState: false,
        persistedDeviceLoader: () => loader.future,
        recordingShortcutScanTimeout: const Duration(seconds: 5),
      );
      _disposeAfterSettling(c);

      final request = c.requestRecordingFromShortcut();
      await Future<void>.delayed(Duration.zero);

      final connectGate = Completer<void>();
      ble.connectGate = connectGate;
      final connecting = c.connect(_deviceA);
      await _until(() => ble.connectCalls == 1);
      loader.complete((bound: true, device: _deviceA, info: null));
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(
        c.recordingShortcutPending,
        isTrue,
        reason: 'a matching persisted device keeps the bound request alive',
      );

      connectGate.complete();
      await connecting;
      await request;
      expect(ble.startRecordWrites, 1);
      expect(c.recording, isTrue);
      expect(c.recordingShortcutPending, isFalse);
    });

    test('a target captured from activeDevice before the persisted load '
        'completes is not merged into another device connect', () async {
      final loader = Completer<PersistedDeviceState>();
      final ble = _ShortcutBle();
      final c = RecorderController(
        ble: ble,
        loadPersistedState: false,
        persistedDeviceLoader: () => loader.future,
        recordingShortcutScanTimeout: const Duration(seconds: 5),
      )
        ..bound = true
        ..activeDevice = _deviceA;
      _disposeAfterSettling(c);

      final request = c.requestRecordingFromShortcut();
      await Future<void>.delayed(Duration.zero);
      expect(c.recordingShortcutPending, isTrue);

      await c.connect(_deviceB);
      expect(
        c.recordingShortcutPending,
        isFalse,
        reason: 'activeDevice already identifies the request target',
      );
      expect(
        ble.startRecordWrites,
        0,
        reason: 'connect(B) must not consume a request for activeDevice A',
      );
      expect(c.recording, isFalse);

      loader.complete((bound: true, device: _deviceA, info: null));
      await request;
    });

    test('a failed connect clears the request so a later reconnect has no '
        'shortcut side effect', () async {
      final ble = _ShortcutBle()..failConnect = true;
      final c = _shortcutController(ble)
        ..bound = true
        ..lastKnownDevice = _deviceA
        ..activeDevice = _deviceA;
      _disposeAfterSettling(c);

      await c.requestRecordingFromShortcut();
      await c.connect(_deviceA);
      expect(c.recordingShortcutPending, isFalse);
      expect(c.errorMessage, isNotNull);

      ble.failConnect = false;
      await c.connect(_deviceA);
      expect(ble.startRecordWrites, 0);
      expect(c.recording, isFalse);
    });

    test('connected shortcut still starts once through the normal path',
        () async {
      final ble = _ShortcutBle()..connectedFlag = true;
      final c = _shortcutController(ble)
        ..connected = true
        ..phase = AppPhase.ready
        ..encryptReady = true;
      _disposeAfterSettling(c);

      await c.requestRecordingFromShortcut();

      expect(c.recording, isTrue);
      expect(c.recordingShortcutPending, isFalse);
      expect(ble.startRecordWrites, 1);
    });
  });

  group('playback control generation guards', () {
    late _FakeJustAudioHost audio;

    setUp(() {
      audio = _FakeJustAudioHost();
    });

    test('a seek suspended by stopPlayback keeps the cleared position and '
        'publishes nothing', () async {
      final dir = await _tempDir();
      final aPath = await _writeWav(dir, '1783918001.wav');
      final h = _PlaybackHarness();
      addTearDown(h.dispose);
      await h.controller.playExported(aPath);
      final player = audio.currentPlayer!;

      final hold = Completer<void>();
      player.seekHold = hold.future;
      final beforeSeek = player.seekCalls;
      final seeking = h.controller.seekTo(const Duration(seconds: 20));
      await _until(() => player.seekCalls > beforeSeek);

      await h.controller.stopPlayback();
      expect(h.controller.playingPath, isNull);
      expect(h.controller.position, Duration.zero);

      h.controller
        ..statusMessage = 'sentinel'
        ..errorMessage = null;
      var notifies = 0;
      h.controller.addListener(() => notifies++);

      hold.complete();
      await seeking;

      expect(
        h.controller.position,
        Duration.zero,
        reason: 'a late seek must not resurrect the stopped track position',
      );
      expect(h.controller.playbackPosition.value, Duration.zero);
      expect(h.controller.statusMessage, 'sentinel');
      expect(h.controller.errorMessage, isNull);
      expect(notifies, 0);
    });

    test('a seek failure suspended by stopPlayback publishes no error or '
        'notification', () async {
      final dir = await _tempDir();
      final aPath = await _writeWav(dir, '1783918002.wav');
      final h = _PlaybackHarness();
      addTearDown(h.dispose);
      await h.controller.playExported(aPath);
      final player = audio.currentPlayer!;

      final hold = Completer<void>();
      player
        ..seekHold = hold.future
        ..seekFail = true;
      final beforeSeek = player.seekCalls;
      final seeking = h.controller.seekTo(const Duration(seconds: 15));
      await _until(() => player.seekCalls > beforeSeek);

      await h.controller.stopPlayback();
      h.controller
        ..statusMessage = 'sentinel'
        ..errorMessage = null;
      var notifies = 0;
      h.controller.addListener(() => notifies++);

      hold.complete();
      await seeking;

      expect(h.controller.errorMessage, isNull);
      expect(h.controller.statusMessage, 'sentinel');
      expect(notifies, 0);
    });

    test('a seek suspended by a track switch cannot overwrite the new track',
        () async {
      final dir = await _tempDir();
      final aPath = await _writeWav(dir, '1783918003.wav');
      final bPath = await _writeWav(dir, '1783918004.wav');
      final h = _PlaybackHarness();
      addTearDown(h.dispose);
      await h.controller.playExported(aPath);
      final oldPlayer = audio.currentPlayer!;

      final hold = Completer<void>();
      oldPlayer.seekHold = hold.future;
      final beforeSeek = oldPlayer.seekCalls;
      final seeking = h.controller.seekTo(const Duration(seconds: 30));
      await _until(() => oldPlayer.seekCalls > beforeSeek);

      await h.controller.playExported(bPath);
      expect(h.controller.playingPath, bPath);
      expect(h.controller.position, Duration.zero);
      final statusAfterSwitch = h.controller.statusMessage;
      expect(statusAfterSwitch, isNotNull);

      var notifies = 0;
      h.controller.addListener(() => notifies++);
      hold.complete();
      await seeking;

      expect(h.controller.playingPath, bPath);
      expect(h.controller.position, Duration.zero);
      expect(h.controller.playbackPosition.value, Duration.zero);
      expect(h.controller.statusMessage, statusAfterSwitch);
      expect(h.controller.errorMessage, isNull);
      expect(notifies, 0);
    });

    test('a replay seek suspended by stopPlayback never starts play() or '
        'publishes playing status', () async {
      final dir = await _tempDir();
      final aPath = await _writeWav(dir, '1783918005.wav');
      final h = _PlaybackHarness();
      addTearDown(h.dispose);
      await h.controller.playExported(aPath);
      final player = audio.currentPlayer!;

      // Pause through the normal toggle so the underlying player stops
      // playing, then park the replay-at-end branch.
      h.controller.isPlaying = true;
      await h.controller.togglePlayPause();
      h.controller
        ..isPlaying = false
        ..position = h.controller.duration
        ..statusMessage = '已暂停';

      final hold = Completer<void>();
      player.seekHold = hold.future;
      final beforeSeek = player.seekCalls;
      final playsBefore = audio.totalPlayCalls;
      final toggling = h.controller.togglePlayPause();
      await _until(() => player.seekCalls > beforeSeek);

      await h.controller.stopPlayback();
      h.controller
        ..statusMessage = 'sentinel'
        ..errorMessage = null;
      var notifies = 0;
      h.controller.addListener(() => notifies++);

      hold.complete();
      await toggling;

      expect(
        audio.totalPlayCalls,
        playsBefore,
        reason: 'the superseded replay must not call play()',
      );
      expect(h.controller.statusMessage, 'sentinel');
      expect(h.controller.errorMessage, isNull);
      expect(h.controller.playingPath, isNull);
      expect(notifies, 0);
    });

    test('a pause suspended by a track switch cannot clear the new playing '
        'status or publish anything', () async {
      final dir = await _tempDir();
      final aPath = await _writeWav(dir, '1783918006.wav');
      final bPath = await _writeWav(dir, '1783918007.wav');
      final h = _PlaybackHarness();
      addTearDown(h.dispose);
      await h.controller.playExported(aPath);
      final oldPlayer = audio.currentPlayer!;
      h.controller.isPlaying = true;
      expect(h.controller.statusMessage, startsWith('正在播放'));

      final hold = Completer<void>();
      oldPlayer.pauseHold = hold.future;
      final beforePause = oldPlayer.pauseCalls;
      final toggling = h.controller.togglePlayPause();
      await _until(() => oldPlayer.pauseCalls > beforePause);

      await h.controller.playExported(bPath);
      expect(h.controller.playingPath, bPath);
      final statusAfterSwitch = h.controller.statusMessage;
      expect(statusAfterSwitch, startsWith('正在播放'));

      var notifies = 0;
      h.controller.addListener(() => notifies++);
      hold.complete();
      await toggling;

      expect(
        h.controller.statusMessage,
        statusAfterSwitch,
        reason: 'the stale pause must not clear the new track playing status',
      );
      expect(h.controller.playingPath, bPath);
      expect(h.controller.errorMessage, isNull);
      expect(notifies, 0);
    });

    test('a pause failure suspended by stopPlayback publishes no error', () async {
      final dir = await _tempDir();
      final aPath = await _writeWav(dir, '1783918008.wav');
      final h = _PlaybackHarness();
      addTearDown(h.dispose);
      await h.controller.playExported(aPath);
      final player = audio.currentPlayer!;
      h.controller.isPlaying = true;

      final hold = Completer<void>();
      player
        ..pauseHold = hold.future
        ..pauseFail = true;
      final beforePause = player.pauseCalls;
      final toggling = h.controller.togglePlayPause();
      await _until(() => player.pauseCalls > beforePause);

      await h.controller.stopPlayback();
      h.controller
        ..statusMessage = 'sentinel'
        ..errorMessage = null;
      var notifies = 0;
      h.controller.addListener(() => notifies++);

      hold.complete();
      await toggling;

      expect(h.controller.errorMessage, isNull);
      expect(h.controller.statusMessage, 'sentinel');
      expect(notifies, 0);
    });

    test('a play() already in flight when stopPlayback lands stays silent on '
        'both success and failure', () async {
      for (final fail in [false, true]) {
        final dir = await _tempDir();
        final aPath = await _writeWav(
          dir,
          fail ? '1783918010.wav' : '1783918009.wav',
        );
        final h = _PlaybackHarness();
        addTearDown(h.dispose);
        await h.controller.playExported(aPath);
        final player = audio.currentPlayer!;

        h.controller.isPlaying = true;
        await h.controller.togglePlayPause();
        h.controller
          ..isPlaying = false
          ..position = Duration.zero;

        final hold = Completer<void>();
        player
          ..playHold = hold.future
          ..playFail = fail;
        final beforePlay = player.playCalls;
        final toggling = h.controller.togglePlayPause();
        await _until(() => player.playCalls > beforePlay);

        await h.controller.stopPlayback();
        h.controller
          ..statusMessage = 'sentinel'
          ..errorMessage = null;
        var notifies = 0;
        h.controller.addListener(() => notifies++);

        hold.complete();
        await toggling;

        expect(h.controller.statusMessage, 'sentinel');
        expect(h.controller.errorMessage, isNull);
        expect(h.controller.playingPath, isNull);
        expect(notifies, 0, reason: 'fail=$fail must not notify after stop');
      }
    });

    test('a speed change suspended by stopPlayback publishes nothing and '
        'keeps the chosen speed', () async {
      final dir = await _tempDir();
      final aPath = await _writeWav(dir, '1783918011.wav');
      final h = _PlaybackHarness();
      addTearDown(h.dispose);
      await h.controller.playExported(aPath);
      final player = audio.currentPlayer!;

      final hold = Completer<void>();
      player.speedHold = hold.future;
      final beforeSpeed = player.speedCalls;
      final changing = h.controller.setPlaybackSpeed(1.5);
      await _until(() => player.speedCalls > beforeSpeed);

      await h.controller.stopPlayback();
      h.controller
        ..statusMessage = 'sentinel'
        ..errorMessage = null;
      var notifies = 0;
      h.controller.addListener(() => notifies++);

      hold.complete();
      await changing;

      expect(h.controller.playbackSpeed, 1.5);
      expect(h.controller.statusMessage, 'sentinel');
      expect(h.controller.errorMessage, isNull);
      expect(notifies, 0);
    });

    test('a speed change failure suspended by stopPlayback publishes no error',
        () async {
      final dir = await _tempDir();
      final aPath = await _writeWav(dir, '1783918012.wav');
      final h = _PlaybackHarness();
      addTearDown(h.dispose);
      await h.controller.playExported(aPath);
      final player = audio.currentPlayer!;

      final hold = Completer<void>();
      player
        ..speedHold = hold.future
        ..speedFail = true;
      final beforeSpeed = player.speedCalls;
      final changing = h.controller.setPlaybackSpeed(1.75);
      await _until(() => player.speedCalls > beforeSpeed);

      await h.controller.stopPlayback();
      h.controller
        ..statusMessage = 'sentinel'
        ..errorMessage = null;
      var notifies = 0;
      h.controller.addListener(() => notifies++);

      hold.complete();
      await changing;

      expect(h.controller.playbackSpeed, 1.75);
      expect(h.controller.errorMessage, isNull);
      expect(h.controller.statusMessage, 'sentinel');
      expect(notifies, 0);
    });

    test('normal speed change still notifies and reaches the player', () async {
      final dir = await _tempDir();
      final aPath = await _writeWav(dir, '1783918013.wav');
      final h = _PlaybackHarness();
      addTearDown(h.dispose);
      await h.controller.playExported(aPath);
      final player = audio.currentPlayer!;

      var notifies = 0;
      h.controller.addListener(() => notifies++);
      await h.controller.setPlaybackSpeed(1.25);

      expect(h.controller.playbackSpeed, 1.25);
      expect(player.lastSpeed, 1.25);
      expect(h.controller.errorMessage, isNull);
      expect(notifies, greaterThan(0));
    });

    test('controls are rejected while a new track is loading and resume after',
        () async {
      final dir = await _tempDir();
      final aPath = await _writeWav(dir, '1783918014.wav');
      final bPath = await _writeWav(dir, '1783918015.wav');
      final entered = Completer<void>();
      final release = Completer<void>();
      final h = _PlaybackHarness(
        gate: (path) async {
          if (path == bPath) {
            if (!entered.isCompleted) entered.complete();
            await release.future;
          }
        },
      );
      addTearDown(h.dispose);
      await h.controller.playExported(aPath);
      final player = audio.currentPlayer!;
      h.controller
        ..isPlaying = true
        ..position = const Duration(seconds: 7)
        ..duration = const Duration(seconds: 60)
        ..statusMessage = '正在播放 · 60.0s'
        ..playbackSpeed = 1.0;

      final loading = h.controller.playExported(bPath);
      await entered.future;

      final pauseBefore = player.pauseCalls;
      final seekBefore = player.seekCalls;
      final speedBefore = player.speedCalls;
      var notifies = 0;
      h.controller.addListener(() => notifies++);

      await h.controller.togglePlayPause();
      await h.controller.seekBy(const Duration(seconds: 5));
      await h.controller.seekTo(const Duration(seconds: 30));
      await h.controller.setPlaybackSpeed(1.8);

      expect(player.pauseCalls, pauseBefore);
      expect(player.seekCalls, seekBefore);
      expect(player.speedCalls, speedBefore);
      expect(h.controller.position, const Duration(seconds: 7));
      expect(h.controller.playbackSpeed, 1.0);
      expect(h.controller.statusMessage, '正在播放 · 60.0s');
      expect(h.controller.errorMessage, isNull);
      expect(
        notifies,
        0,
        reason: 'controls are unavailable while the next track is preparing',
      );

      release.complete();
      await loading;
      expect(h.controller.playingPath, bPath);
      expect(h.controller.position, Duration.zero);
      expect(h.controller.statusMessage, startsWith('正在播放'));

      notifies = 0;
      await h.controller.setPlaybackSpeed(1.5);
      expect(h.controller.playbackSpeed, 1.5);
      expect(audio.currentPlayer!.speedCalls, greaterThan(speedBefore));
      expect(notifies, greaterThan(0));

      await h.controller.seekTo(const Duration(seconds: 5));
      expect(h.controller.position, const Duration(seconds: 5));
      expect(audio.currentPlayer!.seekCalls, greaterThan(seekBefore));
    });

    test('same-track playExported still toggles pause internally while holding '
        'the load token', () async {
      final dir = await _tempDir();
      final aPath = await _writeWav(dir, '1783918016.wav');
      final h = _PlaybackHarness();
      addTearDown(h.dispose);
      await h.controller.playExported(aPath);
      final player = audio.currentPlayer!;
      h.controller
        ..isPlaying = true
        ..statusMessage = '正在播放 · 60.0s';

      final pauseBefore = player.pauseCalls;
      var notifies = 0;
      h.controller.addListener(() => notifies++);

      await h.controller.playExported(aPath);

      expect(player.pauseCalls, pauseBefore + 1);
      expect(h.controller.statusMessage, isNot(startsWith('正在播放')));
      expect(h.controller.errorMessage, isNull);
      expect(notifies, greaterThan(0));
    });

    test('controls called after dispose are silent no-ops', () async {
      final dir = await _tempDir();
      final aPath = await _writeWav(dir, '1783918017.wav');
      final h = _PlaybackHarness();
      await h.controller.playExported(aPath);
      h.controller.dispose();
      await Future<void>.delayed(Duration.zero);

      await h.controller.setPlaybackSpeed(1.7);
      expect(
        h.controller.playbackSpeed,
        1.0,
        reason: 'a disposed controller must not adopt a speed change',
      );
      await expectLater(
        h.controller.seekTo(const Duration(seconds: 4)),
        completes,
      );
      await expectLater(h.controller.togglePlayPause(), completes);
      await h.closeSources();
    });

    test('a seek failure completing after dispose publishes no error', () async {
      final dir = await _tempDir();
      final aPath = await _writeWav(dir, '1783918018.wav');
      final h = _PlaybackHarness();
      await h.controller.playExported(aPath);
      final player = audio.currentPlayer!;

      final hold = Completer<void>();
      player
        ..seekHold = hold.future
        ..seekFail = true;
      final beforeSeek = player.seekCalls;
      final seeking = h.controller.seekTo(const Duration(seconds: 8));
      await _until(() => player.seekCalls > beforeSeek);

      h.controller.dispose();
      hold.complete();
      await expectLater(seeking, completes);

      expect(h.controller.errorMessage, isNull);
      await h.closeSources();
    });

    test('a late seek cannot overwrite a missing-file replacement', () async {
      final dir = await _tempDir();
      final aPath = await _writeWav(dir, '1783918020.wav');
      final missingPath = p.join(dir.path, '1783918029.wav');
      final h = _PlaybackHarness();
      addTearDown(h.dispose);
      await h.controller.playExported(aPath);
      final player = audio.currentPlayer!;

      final hold = Completer<void>();
      player.seekHold = hold.future;
      final beforeSeek = player.seekCalls;
      final seeking = h.controller.seekTo(const Duration(seconds: 25));
      await _until(() => player.seekCalls > beforeSeek);

      await h.controller.playExported(missingPath);
      expect(h.controller.playingPath, isNull);
      expect(h.controller.errorMessage, '找不到录音，请重新下载');
      expect(h.controller.statusMessage, '无法播放');
      expect(h.controller.position, Duration.zero);

      var notifies = 0;
      h.controller.addListener(() => notifies++);
      hold.complete();
      await seeking;

      expect(h.controller.position, Duration.zero);
      expect(h.controller.playbackPosition.value, Duration.zero);
      expect(h.controller.errorMessage, '找不到录音，请重新下载');
      expect(h.controller.statusMessage, '无法播放');
      expect(notifies, 0);
    });

    test('a replay seek suspended by dispose publishes no playing status',
        () async {
      final dir = await _tempDir();
      final aPath = await _writeWav(dir, '1783918021.wav');
      final h = _PlaybackHarness();
      await h.controller.playExported(aPath);
      final player = audio.currentPlayer!;

      h.controller.isPlaying = true;
      await h.controller.togglePlayPause();
      h.controller
        ..isPlaying = false
        ..position = h.controller.duration
        ..statusMessage = 'sentinel';

      final hold = Completer<void>();
      player.seekHold = hold.future;
      final beforeSeek = player.seekCalls;
      final playsBefore = audio.totalPlayCalls;
      final toggling = h.controller.togglePlayPause();
      await _until(() => player.seekCalls > beforeSeek);

      h.controller.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      hold.complete();
      await expectLater(
        toggling.timeout(const Duration(seconds: 2)),
        completes,
        reason: 'the superseded replay must finish without starting play()',
      );

      expect(h.controller.statusMessage, 'sentinel');
      expect(audio.totalPlayCalls, playsBefore);
      expect(h.controller.errorMessage, isNull);
      await h.closeSources();
    });

    test('a normal successful seek stays a narrow position signal', () async {
      final dir = await _tempDir();
      final aPath = await _writeWav(dir, '1783918022.wav');
      final h = _PlaybackHarness();
      addTearDown(h.dispose);
      await h.controller.playExported(aPath);
      final player = audio.currentPlayer!;
      h.controller.position = const Duration(seconds: 2);

      var notifies = 0;
      h.controller.addListener(() => notifies++);
      await h.controller.seekTo(const Duration(seconds: 12));

      expect(h.controller.position, const Duration(seconds: 12));
      expect(
        h.controller.playbackPosition.value,
        const Duration(seconds: 12),
      );
      expect(player.lastSeek, const Duration(seconds: 12));
      expect(notifies, 0);
    });

    test('normal control failures still surface an error and notify', () async {
      final dir = await _tempDir();
      final aPath = await _writeWav(dir, '1783918023.wav');
      final h = _PlaybackHarness();
      addTearDown(h.dispose);
      await h.controller.playExported(aPath);
      final player = audio.currentPlayer!;

      var notifies = 0;
      h.controller.addListener(() => notifies++);

      player.seekFail = true;
      await h.controller.seekTo(const Duration(seconds: 5));
      expect(h.controller.errorMessage, '无法跳转，请重试');
      expect(notifies, greaterThan(0));

      h.controller.errorMessage = null;
      notifies = 0;
      h.controller.isPlaying = true;
      player.pauseFail = true;
      await h.controller.togglePlayPause();
      expect(h.controller.errorMessage, '无法控制播放，请重新打开录音');
      expect(notifies, greaterThan(0));

      h.controller.errorMessage = null;
      notifies = 0;
      player.speedFail = true;
      await h.controller.setPlaybackSpeed(1.3);
      expect(h.controller.playbackSpeed, 1.3);
      expect(h.controller.errorMessage, '无法更改播放速度，请重试');
      expect(notifies, greaterThan(0));
    });

    test('a missing or empty file request releases the loading gate', () async {
      final dir = await _tempDir();
      final aPath = await _writeWav(dir, '1783918024.wav');
      final missingPath = p.join(dir.path, '1783918028.wav');
      final emptyPath = p.join(dir.path, '1783918027.wav');
      await File(emptyPath).writeAsBytes(const <int>[], flush: true);
      final h = _PlaybackHarness();
      addTearDown(h.dispose);
      await h.controller.playExported(aPath);

      await h.controller.playExported(missingPath);
      expect(h.controller.errorMessage, '找不到录音，请重新下载');
      var notifies = 0;
      h.controller.addListener(() => notifies++);
      await h.controller.setPlaybackSpeed(1.4);
      expect(h.controller.playbackSpeed, 1.4);
      expect(notifies, greaterThan(0));

      notifies = 0;
      h.controller.errorMessage = null;
      await h.controller.playExported(emptyPath);
      expect(h.controller.errorMessage, '文件为空，无法播放');
      expect(h.controller.statusMessage, '无法播放');
      await h.controller.setPlaybackSpeed(1.6);
      expect(h.controller.playbackSpeed, 1.6);
      expect(notifies, greaterThan(0));
    });

    test('a speed failure completing after dispose publishes no error',
        () async {
      final dir = await _tempDir();
      final aPath = await _writeWav(dir, '1783918019.wav');
      final h = _PlaybackHarness();
      await h.controller.playExported(aPath);
      final player = audio.currentPlayer!;

      final hold = Completer<void>();
      player
        ..speedHold = hold.future
        ..speedFail = true;
      final beforeSpeed = player.speedCalls;
      final changing = h.controller.setPlaybackSpeed(1.9);
      await _until(() => player.speedCalls > beforeSpeed);

      h.controller.dispose();
      hold.complete();
      await expectLater(changing, completes);

      expect(h.controller.errorMessage, isNull);
      await h.closeSources();
    });
  });
}

RecorderController _shortcutController(_ShortcutBle ble) => RecorderController(
  ble: ble,
  loadPersistedState: false,
  recordingShortcutScanTimeout: const Duration(seconds: 2),
);

void _disposeAfterSettling(RecorderController controller) {
  addTearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    controller.dispose();
    await Future<void>.delayed(Duration.zero);
  });
}

final _deviceA = _device('D3200-A');

ScannedDevice _device(String id, {String? mac}) => ScannedDevice(
  id: id,
  name: 'soundcore Work',
  rssi: -40,
  productCode: 'D3200',
  macAddress: mac,
  isBoundAdvertised: true,
  isD3200: true,
);

final _deviceB = _device('D3200-B');

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 8),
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

/// Fake BLE transport that drives the real controller connect/scan chain.
class _ShortcutBle extends FakeBleServiceBase {
  _ShortcutBle() : super(connectedFlag: false);

  final _scanResults = StreamController<List<ScannedDevice>>.broadcast();
  final List<List<int>> writes = [];

  Completer<void>? connectGate;
  Completer<void>? holdNextStartScan;
  bool failConnect = false;
  bool hangInfoReply = false;
  int connectCalls = 0;
  int disconnectCalls = 0;
  int startScanCalls = 0;
  int stopScanCalls = 0;

  int get deviceInfoWrites => writes
      .where(
        (f) =>
            f.length >= 7 &&
            (f[5] & 0xFF) == 0x01 &&
            (f[6] & 0xFF) == 0x01,
      )
      .length;

  int get startRecordWrites => writes
      .where(
        (f) =>
            f.length > 9 &&
            (f[5] & 0xFF) == 0x18 &&
            (f[6] & 0xFF) == 0x82 &&
            (f[9] & 0xFF) == 0x01,
      )
      .length;

  @override
  Stream<List<ScannedDevice>> get scanResults => _scanResults.stream;

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnecting => false;

  @override
  int get rxSeq => 0;

  @override
  Future<bool> isD3200ConnectedToSystem(String remoteId) async => false;

  @override
  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {
    connectCalls++;
    final gate = connectGate;
    if (gate != null) await gate.future;
    if (failConnect) throw StateError('connect failed');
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
    final hold = holdNextStartScan;
    if (hold != null) {
      holdNextStartScan = null;
      await hold.future;
    }
  }

  @override
  Future<void> stopScan() async {
    stopScanCalls++;
  }

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    final type = frame.length >= 7 ? frame[5] & 0xFF : -1;
    final id = frame.length >= 7 ? frame[6] & 0xFF : -1;
    if (type == 0x2E && id == 0x01) {
      // Skip the optional ECDH handshake quickly in tests.
      throw StateError('encryption unavailable in test');
    }
    writes.add(List<int>.from(frame));
    if (type == 0x01 && id == 0x01 && !hangInfoReply) {
      scheduleMicrotask(_emitDeviceInfo);
    }
  }

  void _emitDeviceInfo() {
    if (packetController.isClosed) return;
    final raw = Uint8List(66);
    raw[9] = 0; // connect status
    raw[10] = 8; // battery bucket
    raw[11] = 1; // charging
    raw[59] = 0; // not recording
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

  void emitScan(List<ScannedDevice> devices) => _scanResults.add(devices);

  @override
  void emitConnection(bool connected) {
    connectedFlag = connected;
    connectionController.add(connected);
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
    await _scanResults.close();
  }
}

// ── Playback harness ─────────────────────────────────────────────────────

Future<Directory> _tempDir() async {
  final dir = await Directory.systemTemp.createTemp('anker_control_files_');
  addTearDown(() async {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });
  return dir;
}

Future<String> _writeWav(Directory dir, String name) async {
  final bytes = Uint8List(44 + 64);
  final data = ByteData.view(bytes.buffer);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      bytes[offset + i] = value.codeUnitAt(i);
    }
  }

  ascii(0, 'RIFF');
  data.setUint32(4, 36 + 64, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, 48000, Endian.little);
  data.setUint32(28, 96000, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  data.setUint32(40, 64, Endian.little);
  final path = p.join(dir.path, name);
  await File(path).writeAsBytes(bytes, flush: true);
  return path;
}

/// Injects silent broadcast streams so the controller never listens to the
/// real player's event streams; notification counts stay deterministic.
class _PlaybackHarness {
  _PlaybackHarness({Future<void> Function(String path)? gate})
    : playerState = StreamController<PlayerState>.broadcast(),
      position = StreamController<Duration>.broadcast(),
      duration = StreamController<Duration?>.broadcast(),
      processingState = StreamController<ProcessingState>.broadcast() {
    controller = _QuietController(
      playbackStreams: PlaybackStreams(
        playerState: playerState.stream,
        position: position.stream,
        duration: duration.stream,
        processingState: processingState.stream,
      ),
      playbackPrepareGate: gate,
    );
  }

  final StreamController<PlayerState> playerState;
  final StreamController<Duration> position;
  final StreamController<Duration?> duration;
  final StreamController<ProcessingState> processingState;
  late final _QuietController controller;

  Future<void> dispose() async {
    controller.dispose();
    await closeSources();
  }

  Future<void> closeSources() async {
    await Future<void>.delayed(Duration.zero);
    if (!playerState.isClosed) await playerState.close();
    if (!position.isClosed) await position.close();
    if (!duration.isClosed) await duration.close();
    if (!processingState.isClosed) await processingState.close();
  }
}

class _QuietController extends RecorderController {
  _QuietController({required super.playbackStreams, super.playbackPrepareGate})
    : super(loadPersistedState: false);

  @override
  Future<void> refreshLocalStorageUsage() async {}
}

/// Mocked just_audio platform channels hosting the controller's real
/// [AudioPlayer] without any native plugin.
class _FakeJustAudioHost {
  _FakeJustAudioHost() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.ryanheise.just_audio.methods'),
          _handleMain,
        );
  }

  final List<_FakeAudioPlayerPlatform> players = [];

  _FakeAudioPlayerPlatform? get currentPlayer =>
      players.isEmpty ? null : players.last;

  int get totalPlayCalls =>
      players.fold(0, (sum, player) => sum + player.playCalls);

  Future<Object?> _handleMain(MethodCall call) async {
    switch (call.method) {
      case 'init':
        final args = (call.arguments as Map).cast<String, dynamic>();
        final id = args['id'] as String;
        final player = _FakeAudioPlayerPlatform(id);
        players.add(player);
        return null;
      case 'disposePlayer':
        final args = (call.arguments as Map?)?.cast<String, dynamic>();
        final id = args?['id'] as String?;
        for (final player in players) {
          if (player.id == id) player.disposed = true;
        }
        return <String, dynamic>{};
      case 'disposeAllPlayers':
        return <String, dynamic>{};
      default:
        return <String, dynamic>{};
    }
  }
}

class _FakeAudioPlayerPlatform {
  _FakeAudioPlayerPlatform(this.id) {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      MethodChannel('com.ryanheise.just_audio.methods.$id'),
      _handleCall,
    );
    messenger.setMockStreamHandler(
      EventChannel('com.ryanheise.just_audio.events.$id'),
      MockStreamHandler.inline(
        onListen: (_, events) {
          _eventsSink = events;
          for (final event in _pendingEvents) {
            events.success(event);
          }
          _pendingEvents.clear();
        },
        onCancel: (_) {
          _eventsSink = null;
        },
      ),
    );
    messenger.setMockStreamHandler(
      EventChannel('com.ryanheise.just_audio.data.$id'),
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
  }

  final String id;
  final Duration loadDuration = const Duration(seconds: 60);
  bool disposed = false;

  MockStreamHandlerEventSink? _eventsSink;
  final List<Map<String, dynamic>> _pendingEvents = [];

  Future<void>? playHold;
  Future<void>? pauseHold;
  Future<void>? seekHold;
  Future<void>? speedHold;
  bool playFail = false;
  bool pauseFail = false;
  bool seekFail = false;
  bool speedFail = false;

  int loadCalls = 0;
  int playCalls = 0;
  int pauseCalls = 0;
  int seekCalls = 0;
  int speedCalls = 0;
  double? lastSpeed;
  Duration? lastSeek;

  Future<Object?> _handleCall(MethodCall call) async {
    switch (call.method) {
      case 'load':
        loadCalls++;
        _pushPlaybackEvent();
        return <String, dynamic>{
          'duration': loadDuration.inMicroseconds,
        };
      case 'play':
        playCalls++;
        await _wait(playHold);
        if (playFail) {
          throw PlatformException(code: 'play_error', message: 'play failed');
        }
        return <String, dynamic>{};
      case 'pause':
        pauseCalls++;
        await _wait(pauseHold);
        if (pauseFail) {
          throw PlatformException(code: 'pause_error', message: 'pause failed');
        }
        return <String, dynamic>{};
      case 'seek':
        seekCalls++;
        final args = (call.arguments as Map?)?.cast<String, dynamic>();
        final micros = args?['position'] as int?;
        if (micros != null) lastSeek = Duration(microseconds: micros);
        await _wait(seekHold);
        if (seekFail) {
          throw PlatformException(code: 'seek_error', message: 'seek failed');
        }
        return <String, dynamic>{};
      case 'setSpeed':
        speedCalls++;
        final args = (call.arguments as Map?)?.cast<String, dynamic>();
        lastSpeed = (args?['speed'] as num?)?.toDouble();
        await _wait(speedHold);
        if (speedFail) {
          throw PlatformException(code: 'speed_error', message: 'speed failed');
        }
        return <String, dynamic>{};
      case 'dispose':
        return <String, dynamic>{};
      default:
        return <String, dynamic>{};
    }
  }

  Future<void> _wait(Future<void>? hold) async {
    if (hold != null) await hold;
  }

  void _pushPlaybackEvent() {
    final event = <String, dynamic>{
      'processingState': 3, // ready
      'updateTime': DateTime.now().millisecondsSinceEpoch,
      'updatePosition': 0,
      'bufferedPosition': 0,
      'duration': loadDuration.inMicroseconds,
      'icyMetadata': null,
      'currentIndex': 0,
      'androidAudioSessionId': null,
    };
    final sink = _eventsSink;
    if (sink != null) {
      sink.success(event);
    } else {
      _pendingEvents.add(event);
    }
  }
}
