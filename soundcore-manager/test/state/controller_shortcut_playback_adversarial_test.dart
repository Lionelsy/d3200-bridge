// Adversarial lifecycle and interleaving cases for the recording shortcut
// request and the playback control generation guard.
//
// These cases complement the main controller suites with the hard edges:
// drops landing in each post-GATT window, a newer connect replacing an old
// attempt that is still settling, external link events while a request is
// only scanning, persisted-device loading suspended across connect/cancel,
// and playback controls that are overtaken while an await is still in flight.
//
// Everything is offline: the BLE layer is an in-memory fake, audio playback
// uses a scripted player seam, and PcmTap never binds the production port
// under the test runner.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/widgets/inline_player.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../support/notification_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory stateDir;

  setUpAll(() async {
    stateDir = await Directory.systemTemp.createTemp(
      'anker_shortcut_playback_adversarial_',
    );
    DeviceStore.debugFileOverride = File('${stateDir.path}/bound_device.json');
    AppSettingsStore.debugFileOverride = File(
      '${stateDir.path}/app_settings.json',
    );
  });

  tearDownAll(() async {
    DeviceStore.debugFileOverride = null;
    AppSettingsStore.debugFileOverride = null;
    try {
      await stateDir.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() {
    installNotificationIsolation();
  });
  tearDown(clearNotificationIsolation);

  group('recording shortcut request lifecycle', () {
    test('dropping the link right after GATT clears the request and a later '
        'connect does not record', () async {
      final ble = _FakeBle();
      final c = _controller(
        ble,
        shortcutTimeout: const Duration(milliseconds: 40),
      );
      _disposeAfterSettling(c);
      c
        ..bound = true
        ..lastKnownDevice = _deviceA
        ..activeDevice = _deviceA;

      await c.requestRecordingFromShortcut();
      expect(c.recordingShortcutPending, isTrue);
      expect(ble.startScanCalls, 1);

      final ready = Completer<void>();
      c.addListener(() {
        if (c.phase == AppPhase.ready && c.connected && !ready.isCompleted) {
          ready.complete();
        }
      });
      final conn = c.connect(_deviceA);
      await ready.future.timeout(const Duration(seconds: 2));

      // The drop lands inside connect's post-GATT settle window.
      ble.emitConnection(false);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(
        c.recordingShortcutPending,
        isFalse,
        reason: 'a link drop during the attempt must not leave a request',
      );
      expect(ble.startRecordWrites, 0);
      await conn;

      // Past the original scan timeout: no delayed timeout error may appear.
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(c.recordingShortcutPending, isFalse);
      expect(c.statusMessage ?? '', isNot(contains('正在连接')));
      expect(c.errorMessage ?? '', isNot(contains('30 秒')));

      // A normal reconnect after the failed attempt is unrelated to the
      // cancelled request and must not auto-start.
      await c.connect(_deviceA);
      expect(ble.startRecordWrites, 0);
      expect(c.recording, isFalse);
      expect(c.recordingShortcutPending, isFalse);
    });

    test(
      'dropping the link during the encryption handshake clears the request',
      () async {
        final ble = _FakeBle()..handshakeGate = Completer<void>();
        final c = _controller(
          ble,
          shortcutTimeout: const Duration(milliseconds: 40),
        );
        _disposeAfterSettling(c);
        c
          ..bound = true
          ..lastKnownDevice = _deviceA
          ..activeDevice = _deviceA;

        await c.requestRecordingFromShortcut();
        final conn = c.connect(_deviceA);
        await ble.handshakeEntered.future.timeout(const Duration(seconds: 3));
        expect(c.phase, AppPhase.busy);

        ble.emitConnection(false);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        ble.handshakeGate!.complete();
        await conn;

        expect(c.recordingShortcutPending, isFalse);
        expect(ble.startRecordWrites, 0);

        // Subsequent attempts cannot inherit the cancelled request.
        ble
          ..handshakeGate = null
          ..throwOnHandshake = true;
        await c.connect(_deviceA);
        expect(ble.startRecordWrites, 0);
        expect(c.recording, isFalse);
      },
    );

    test('a silent isConnected drop during post-GATT settle resets stale ready '
        'and publishes the disconnect failure', () async {
      final ble = _FakeBle()..dropSilentlyAfterConnect = true;
      final c = _controller(
        ble,
        shortcutTimeout: const Duration(milliseconds: 40),
      );
      _disposeAfterSettling(c);
      c
        ..bound = true
        ..lastKnownDevice = _deviceA
        ..activeDevice = _deviceA;

      await c.requestRecordingFromShortcut();
      await c.connect(_deviceA);

      expect(
        c.recordingShortcutPending,
        isFalse,
        reason: 'the attempt ended silently, so its release must clear it',
      );
      expect(
        c.phase,
        AppPhase.idle,
        reason: 'stale ready without a live link must not stay ready',
      );
      expect(c.statusMessage, '快捷录音未开始');
      expect(c.errorMessage, '连接已断开，请重新连接后重试');
      expect(ble.startRecordWrites, 0);

      // A fresh unrelated connect stays clean.
      ble.dropSilentlyAfterConnect = false;
      await c.connect(_deviceA);
      expect(ble.startRecordWrites, 0);
      expect(c.recording, isFalse);
      expect(c.phase, AppPhase.ready);
      expect(c.connected, isTrue);
    });

    test('a newer connect replaces a settling attempt and the old release does '
        'not disturb the new owner', () async {
      final ble = _FakeBle();
      final gateB = Completer<void>();
      ble.onConnect = (call, id) async {
        if (call == 2) await gateB.future;
      };
      final c = _controller(ble, shortcutTimeout: const Duration(seconds: 5));
      _disposeAfterSettling(c);
      c
        ..bound = true
        ..lastKnownDevice = _deviceA
        ..activeDevice = _deviceA;

      await c.requestRecordingFromShortcut();
      final connA = c.connect(_deviceA);
      await _waitUntil(() => c.phase == AppPhase.ready && c.connected);

      final connB = c.connect(_deviceB);
      await _waitUntil(() => ble.connectCalls == 2);
      expect(
        c.recordingShortcutPending,
        isFalse,
        reason: 'a new attempt must abandon the old attempt claim',
      );

      // Let the old attempt's post-GATT settle timer expire while the new
      // connect is still gated in GATT.
      await Future<void>.delayed(const Duration(milliseconds: 420));
      expect(c.phase, AppPhase.connecting);
      expect(c.statusMessage, contains('正在连接'));
      expect(c.errorMessage, isNull);

      gateB.complete();
      await Future.wait([connA, connB]);

      expect(
        ble.startRecordWrites,
        0,
        reason: 'the replaced request must never start on the new device',
      );
      expect(c.recording, isFalse);
      expect(c.phase, AppPhase.ready);
      expect(c.connected, isTrue);
      expect(c.recordingShortcutPending, isFalse);
    });

    test(
      'forceDisconnect while scanning clears the request and its timeout error',
      () async {
        final ble = _FakeBle();
        final c = _controller(
          ble,
          shortcutTimeout: const Duration(milliseconds: 40),
        );
        _disposeAfterSettling(c);
        c
          ..bound = true
          ..lastKnownDevice = _deviceA
          ..activeDevice = _deviceA;

        await c.requestRecordingFromShortcut();
        expect(c.phase, AppPhase.scanning);
        expect(c.recordingShortcutPending, isTrue);

        await c.forceDisconnect();
        expect(c.recordingShortcutPending, isFalse);
        expect(c.errorMessage, isNull);
        expect(c.statusMessage, isNull);

        // The cancelled timer must not overwrite the teardown state later.
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(c.recordingShortcutPending, isFalse);
        expect(c.errorMessage, isNull);
        expect(c.statusMessage, isNull);

        await c.connect(_deviceA);
        expect(ble.startRecordWrites, 0);
        expect(c.recording, isFalse);
      },
    );

    test('forceDisconnect during post-GATT settle clears the request and the '
        'next connect sends no start', () async {
      final ble = _FakeBle();
      final c = _controller(
        ble,
        shortcutTimeout: const Duration(milliseconds: 40),
      );
      _disposeAfterSettling(c);
      c
        ..bound = true
        ..lastKnownDevice = _deviceA
        ..activeDevice = _deviceA;

      await c.requestRecordingFromShortcut();
      final conn = c.connect(_deviceA);
      await _waitUntil(() => c.phase == AppPhase.ready && c.connected);

      await c.forceDisconnect();
      expect(c.recordingShortcutPending, isFalse);
      expect(c.statusMessage, isNull);
      expect(c.errorMessage, isNull);

      // The superseded chain must not overwrite the teardown state.
      await conn;
      expect(c.phase, AppPhase.idle);
      expect(c.statusMessage, isNull);
      expect(c.errorMessage, isNull);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(c.statusMessage, isNull);
      expect(c.errorMessage ?? '', isNot(contains('30 秒')));

      await c.connect(_deviceA);
      expect(ble.startRecordWrites, 0);
      expect(c.recording, isFalse);
    });

    test(
      'forceDisconnect during a shortcut start suppresses the delayed failure '
      'status',
      () async {
        final ble = _FakeBle()..blockStartWrite = true;
        final c = _controller(ble, shortcutTimeout: const Duration(seconds: 5));
        _disposeAfterSettling(c);
        await _markConnected(ble, c);

        final request = c.requestRecordingFromShortcut();
        await ble.startWriteEntered.future.timeout(const Duration(seconds: 2));
        expect(ble.startRecordWrites, 1);
        expect(c.statusMessage, '正在开始录音…');

        await c.forceDisconnect();
        expect(c.recordingShortcutPending, isFalse);
        expect(c.statusMessage, isNull);

        ble
          ..failStartWriteAfterRelease = true
          ..releaseStartWrite();
        await request;

        expect(
          c.statusMessage,
          isNull,
          reason: 'the wrapper must not publish 快捷录音未开始 after teardown',
        );
      },
    );

    test('stopScan during connect clears the request so the completing attempt '
        'does not record', () async {
      final ble = _FakeBle();
      final c = _controller(
        ble,
        shortcutTimeout: const Duration(milliseconds: 40),
      );
      _disposeAfterSettling(c);
      c
        ..bound = true
        ..lastKnownDevice = _deviceA
        ..activeDevice = _deviceA;

      await c.requestRecordingFromShortcut();
      final conn = c.connect(_deviceA);
      await _waitUntil(() => c.phase == AppPhase.ready && c.connected);

      await c.stopScan();
      expect(c.recordingShortcutPending, isFalse);

      await conn;
      expect(ble.startRecordWrites, 0);
      expect(c.recording, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(c.errorMessage ?? '', isNot(contains('30 秒')));
    });

    testWidgets(
      'BLE scan timeout fails an unbound shortcut request with the 30 second '
      'error and a later auto-connect does not record',
      (tester) async {
        final ble = _FakeBle();
        final c = RecorderController(
          ble: ble,
          loadPersistedState: false,
          recordingShortcutScanTimeout: const Duration(seconds: 45),
          deviceStartProbeTimeout: const Duration(seconds: 5),
        );
        _disposeAfterSettling(c);
        c
          ..bound = true
          ..lastKnownDevice = _deviceA
          ..activeDevice = _deviceA;

        final request = c.requestRecordingFromShortcut();
        await tester.pump();
        expect(c.phase, AppPhase.scanning);
        expect(c.recordingShortcutPending, isTrue);

        await tester.pump(const Duration(seconds: 31));
        expect(c.recordingShortcutPending, isFalse);
        expect(c.errorMessage, contains('30 秒'));
        await request;

        // A later advertisement reconnects the bound device automatically; it
        // must not consume a stale request.
        ble.emitScan([_deviceA]);
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
        expect(ble.startRecordWrites, 0);
        expect(c.recording, isFalse);
        expect(c.recordingShortcutPending, isFalse);
      },
    );

    test('stopRecord cancels a pending scan request and its timeout', () async {
      final ble = _FakeBle();
      final c = _controller(
        ble,
        shortcutTimeout: const Duration(milliseconds: 40),
      );
      _disposeAfterSettling(c);
      c
        ..bound = true
        ..lastKnownDevice = _deviceA
        ..activeDevice = _deviceA;

      await c.requestRecordingFromShortcut();
      expect(c.recordingShortcutPending, isTrue);

      await c.stopRecord();
      expect(c.recordingShortcutPending, isFalse);
      expect(c.statusMessage, '当前没有录音');
      expect(c.errorMessage, isNull);

      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(c.recordingShortcutPending, isFalse);
      expect(c.statusMessage, '当前没有录音');
      expect(c.errorMessage, isNull);
    });

    test('dispose clears a pending shortcut request and its timeout', () async {
      final ble = _FakeBle();
      final c = _controller(
        ble,
        shortcutTimeout: const Duration(milliseconds: 40),
      );
      c
        ..bound = true
        ..lastKnownDevice = _deviceA
        ..activeDevice = _deviceA;

      await c.requestRecordingFromShortcut();
      expect(c.recordingShortcutPending, isTrue);

      c.dispose();
      expect(c.recordingShortcutPending, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(c.recordingShortcutPending, isFalse);
      expect(c.errorMessage ?? '', isNot(contains('30 秒')));
    });

    test(
      'dispose during a shortcut start suppresses the late failure status',
      () async {
        final ble = _FakeBle()..answerProbe = false;
        final c = _controller(
          ble,
          shortcutTimeout: const Duration(seconds: 5),
          probeTimeout: const Duration(milliseconds: 500),
        );
        await _markConnected(ble, c);

        final request = c.requestRecordingFromShortcut();
        await _waitUntil(() => ble.infoWrites >= 1);
        expect(c.statusMessage, '正在开始快捷录音…');

        c.dispose();
        await request;

        expect(
          c.statusMessage,
          '正在开始快捷录音…',
          reason: 'the wrapper must not publish after dispose',
        );
        expect(ble.startRecordWrites, 0);
      },
    );

    test('forceDisconnect while persisted state is loading clears the old '
        'request so a new request starts cleanly', () async {
      final loader = Completer<PersistedDeviceState>();
      final ble = _FakeBle();
      final c = _controller(
        ble,
        loader: () => loader.future,
        shortcutTimeout: const Duration(milliseconds: 40),
      );
      _disposeAfterSettling(c);

      final requestA = c.requestRecordingFromShortcut();
      await Future<void>.delayed(Duration.zero);
      expect(c.recordingShortcutPending, isTrue);

      await c.forceDisconnect();
      expect(c.recordingShortcutPending, isFalse);
      expect(c.statusMessage, isNull);

      final requestB = c.requestRecordingFromShortcut();
      await Future<void>.delayed(Duration.zero);
      expect(c.recordingShortcutPending, isTrue);
      expect(c.statusMessage, '快捷录音：正在准备连接…');

      loader.complete((bound: false, device: null, info: null));
      await Future.wait([requestA, requestB]);
      expect(c.recordingShortcutPending, isFalse);
      expect(c.statusMessage, '快捷录音未开始');
      expect(c.errorMessage, contains('已绑定'));
    });

    test('a known shortcut target is abandoned when another device connects '
        'manually', () async {
      final ble = _FakeBle();
      final c = _controller(ble, shortcutTimeout: const Duration(seconds: 5));
      _disposeAfterSettling(c);
      c
        ..bound = true
        ..lastKnownDevice = _deviceA
        ..activeDevice = _deviceA;

      await c.requestRecordingFromShortcut();
      expect(c.phase, AppPhase.scanning);

      await c.connect(_deviceB);
      expect(c.recordingShortcutPending, isFalse);
      expect(ble.startRecordWrites, 0);
      expect(c.recording, isFalse);
    });

    test('a target captured from activeDevice stops an unrelated connect while '
        'persisted state completes loading mid-connect', () async {
      final loader = Completer<PersistedDeviceState>();
      final ble = _FakeBle();
      final c = _controller(
        ble,
        loader: () => loader.future,
        shortcutTimeout: const Duration(seconds: 5),
      );
      _disposeAfterSettling(c);
      c
        ..bound = true
        ..activeDevice = _deviceA; // lastKnownDevice is still null

      final request = c.requestRecordingFromShortcut();
      await Future<void>.delayed(Duration.zero);
      expect(c.recordingShortcutPending, isTrue);

      final conn = c.connect(_deviceB);
      await Future<void>.delayed(const Duration(milliseconds: 450));
      // The loader returns nothing, so a later capture would only see the
      // unrelated device that connect promoted into activeDevice.
      loader.complete((bound: false, device: null, info: null));
      await conn;
      await request;

      expect(ble.startRecordWrites, 0);
      expect(c.recording, isFalse);
      expect(c.recordingShortcutPending, isFalse);
      expect(c.phase, AppPhase.ready);
      expect(c.connected, isTrue);
    });

    test('an unknown target binds to the concurrent connect and starts exactly '
        'once', () async {
      final loader = Completer<PersistedDeviceState>();
      final ble = _FakeBle();
      final c = _controller(
        ble,
        loader: () => loader.future,
        shortcutTimeout: const Duration(seconds: 5),
      );
      _disposeAfterSettling(c);

      final request = c.requestRecordingFromShortcut();
      await Future<void>.delayed(Duration.zero);
      expect(c.recordingShortcutPending, isTrue);

      final conn = c.connect(_deviceA);
      await _waitUntil(() => c.phase == AppPhase.ready && c.connected);
      expect(
        c.recordingShortcutPending,
        isTrue,
        reason: 'unknown target must bind, never be treated as mismatch',
      );

      loader.complete((bound: true, device: _deviceA, info: null));
      await request;
      await conn;

      expect(ble.startRecordWrites, 1);
      expect(c.recording, isTrue);
      expect(c.recordingShortcutPending, isFalse);
    });

    test('an unknown target that resolves to another persisted device cancels '
        'the bound request before start', () async {
      final loader = Completer<PersistedDeviceState>();
      final ble = _FakeBle();
      final c = _controller(
        ble,
        loader: () => loader.future,
        shortcutTimeout: const Duration(seconds: 5),
      );
      _disposeAfterSettling(c);

      final request = c.requestRecordingFromShortcut();
      await Future<void>.delayed(Duration.zero);
      expect(c.recordingShortcutPending, isTrue);

      final conn = c.connect(_deviceA);
      await _waitUntil(() => c.phase == AppPhase.ready && c.connected);
      expect(c.recordingShortcutPending, isTrue);

      loader.complete((bound: true, device: _deviceB, info: null));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(c.recordingShortcutPending, isFalse);
      expect(c.errorMessage, isNotNull);

      await request;
      await conn;
      expect(ble.startRecordWrites, 0);
      expect(c.recording, isFalse);
    });

    test('a candidate with the same MAC and a different id still matches the '
        'shortcut target', () async {
      final ble = _FakeBle();
      final c = _controller(ble, shortcutTimeout: const Duration(seconds: 5));
      _disposeAfterSettling(c);
      final saved = _device(id: 'D3200-saved', mac: 'AA:BB:CC:DD:EE:FF');
      final rotated = _device(id: 'D3200-rotated', mac: 'AA:BB:CC:DD:EE:FF');
      c
        ..bound = true
        ..lastKnownDevice = saved
        ..activeDevice = saved;

      await c.requestRecordingFromShortcut();
      await c.connect(rotated);

      expect(ble.startRecordWrites, 1);
      expect(c.recording, isTrue);
      expect(c.recordingShortcutPending, isFalse);
    });

    test('a candidate with the same id and a different MAC still matches the '
        'shortcut target', () async {
      final ble = _FakeBle();
      final c = _controller(ble, shortcutTimeout: const Duration(seconds: 5));
      _disposeAfterSettling(c);
      final saved = _device(id: 'D3200-saved', mac: 'AA:BB:CC:DD:EE:01');
      final refreshed = _device(id: 'D3200-saved', mac: 'FF:EE:DD:CC:BB:AA');
      c
        ..bound = true
        ..lastKnownDevice = saved
        ..activeDevice = saved;

      await c.requestRecordingFromShortcut();
      await c.connect(refreshed);

      expect(ble.startRecordWrites, 1);
      expect(c.recording, isTrue);
      expect(c.recordingShortcutPending, isFalse);
    });

    test(
      'a system-restored link clears a scanning request not bound to a connect',
      () async {
        final ble = _FakeBle();
        final c = _controller(
          ble,
          shortcutTimeout: const Duration(milliseconds: 40),
        );
        _disposeAfterSettling(c);
        c
          ..bound = true
          ..lastKnownDevice = _deviceA
          ..activeDevice = _deviceA;

        await c.requestRecordingFromShortcut();
        expect(c.phase, AppPhase.scanning);
        expect(c.recordingShortcutPending, isTrue);

        ble.emitConnection(true);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(c.recordingShortcutPending, isFalse);
        expect(c.connected, isTrue);

        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(c.errorMessage ?? '', isNot(contains('30 秒')));
        expect(ble.startRecordWrites, 0);

        await c.connect(_deviceA);
        expect(ble.startRecordWrites, 0);
        expect(c.recording, isFalse);
      },
    );

    test(
      'a slow connect that outlasts the shortcut timeout still starts once',
      () async {
        final ble = _FakeBle();
        final c = _controller(
          ble,
          shortcutTimeout: const Duration(milliseconds: 30),
        );
        _disposeAfterSettling(c);
        c
          ..bound = true
          ..lastKnownDevice = _deviceA
          ..activeDevice = _deviceA;

        await c.requestRecordingFromShortcut();
        expect(c.recordingShortcutPending, isTrue);

        final conn = c.connect(_deviceA);
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(c.recordingShortcutPending, isTrue);
        expect(c.errorMessage ?? '', isNot(contains('30 秒')));

        await conn;
        expect(ble.startRecordWrites, 1);
        expect(c.recording, isTrue);
        expect(c.recordingShortcutPending, isFalse);
      },
    );

    test(
      'a connect rejected by the export gate clears the pending request',
      () async {
        final ble = _FakeBle();
        final c = _controller(ble, shortcutTimeout: const Duration(seconds: 5));
        _disposeAfterSettling(c);
        c
          ..bound = true
          ..lastKnownDevice = _deviceA
          ..activeDevice = _deviceA;

        await c.requestRecordingFromShortcut();
        expect(c.phase, AppPhase.scanning);

        c.exportProgress = ExportProgress(phase: ExportPhase.transferring);
        await c.connect(_deviceA);
        expect(c.recordingShortcutPending, isFalse);
        expect(c.statusMessage, '快捷录音未开始');
        expect(c.errorMessage, contains('正在导出'));
        expect(ble.connectCalls, 0);
        expect(ble.startRecordWrites, 0);

        c.exportProgress = ExportProgress();
        await c.connect(_deviceA);
        expect(ble.startRecordWrites, 0);
        expect(c.recording, isFalse);
      },
    );
  });

  group('playback control load gate', () {
    late Directory exportDir;

    setUp(() async {
      exportDir = await Directory.systemTemp.createTemp(
        'anker_playback_adversarial_',
      );
      addTearDown(() async {
        try {
          await exportDir.delete(recursive: true);
        } catch (_) {}
      });
    });

    test(
      'togglePlayPause is ignored while a new track is being prepared',
      () async {
        final pathA = p.join(exportDir.path, '1783920001.wav');
        final pathB = p.join(exportDir.path, '1783920002.wav');
        File(pathB).writeAsBytesSync(_emptyWav(), flush: true);

        final reached = Completer<void>();
        final release = Completer<void>();
        final h = _PlaybackHarness(
          gate: (path) async {
            reached.complete();
            await release.future;
          },
        );
        addTearDown(h.dispose);
        h.controller
          ..playingPath = pathA
          ..isPlaying = true
          ..position = const Duration(seconds: 10)
          ..duration = const Duration(seconds: 60)
          ..statusMessage = '正在播放 · 60.0s';

        final load = h.controller.playExported(pathB);
        await reached.future;
        var notifies = 0;
        h.controller.addListener(() => notifies++);

        await h.controller.togglePlayPause();

        expect(h.controller.isPlaying, isTrue);
        expect(h.controller.playingPath, pathA);
        expect(
          h.controller.statusMessage,
          '正在播放 · 60.0s',
          reason: 'a control during the prepare window must be a no-op',
        );
        expect(notifies, 0);

        release.complete();
        await load;
      },
    );

    test(
      'seekTo and seekBy are ignored while a new track is being prepared',
      () async {
        final pathA = p.join(exportDir.path, '1783920003.wav');
        final pathB = p.join(exportDir.path, '1783920004.wav');
        File(pathB).writeAsBytesSync(_emptyWav(), flush: true);

        final reached = Completer<void>();
        final release = Completer<void>();
        final h = _PlaybackHarness(
          gate: (path) async {
            reached.complete();
            await release.future;
          },
        );
        addTearDown(h.dispose);
        h.controller
          ..playingPath = pathA
          ..isPlaying = true
          ..position = const Duration(seconds: 10)
          ..duration = const Duration(seconds: 60);

        final load = h.controller.playExported(pathB);
        await reached.future;
        var notifies = 0;
        h.controller.addListener(() => notifies++);

        await h.controller.seekTo(const Duration(seconds: 30));
        expect(h.controller.position, const Duration(seconds: 10));
        expect(
          h.controller.playbackPosition.value,
          const Duration(seconds: 10),
        );

        await h.controller.seekBy(const Duration(seconds: 5));
        expect(h.controller.position, const Duration(seconds: 10));
        expect(
          h.controller.playbackPosition.value,
          const Duration(seconds: 10),
        );
        expect(notifies, 0);

        release.complete();
        await load;
      },
    );

    test(
      'setPlaybackSpeed is ignored while a new track is being prepared',
      () async {
        final pathA = p.join(exportDir.path, '1783920005.wav');
        final pathB = p.join(exportDir.path, '1783920006.wav');
        File(pathB).writeAsBytesSync(_emptyWav(), flush: true);

        final reached = Completer<void>();
        final release = Completer<void>();
        final h = _PlaybackHarness(
          gate: (path) async {
            reached.complete();
            await release.future;
          },
        );
        addTearDown(h.dispose);
        h.controller
          ..playingPath = pathA
          ..duration = const Duration(seconds: 60)
          ..playbackSpeed = 1.0;

        final load = h.controller.playExported(pathB);
        await reached.future;
        var notifies = 0;
        h.controller.addListener(() => notifies++);

        await h.controller.setPlaybackSpeed(1.5);

        expect(h.controller.playbackSpeed, 1.0);
        expect(h.controller.errorMessage, isNull);
        expect(notifies, 0);

        release.complete();
        await load;
      },
    );

    test(
      'setPlaybackSpeed is ignored during prepare even without a loaded track',
      () async {
        final pathB = p.join(exportDir.path, '1783920012.wav');
        File(pathB).writeAsBytesSync(_emptyWav(), flush: true);

        final reached = Completer<void>();
        final release = Completer<void>();
        final h = _PlaybackHarness(
          gate: (path) async {
            reached.complete();
            await release.future;
          },
        );
        addTearDown(h.dispose);
        h.controller.playbackSpeed = 1.0;

        final load = h.controller.playExported(pathB);
        await reached.future;
        var notifies = 0;
        h.controller.addListener(() => notifies++);

        await h.controller.setPlaybackSpeed(2.0);

        expect(h.controller.playbackSpeed, 1.0);
        expect(notifies, 0);

        release.complete();
        await load;
      },
    );

    test(
      'a missing-file play clears the loading gate so later controls work',
      () async {
        final pathA = p.join(exportDir.path, '1783920007.wav');
        final missing = p.join(exportDir.path, '1783920008.wav');
        final h = _PlaybackHarness();
        addTearDown(h.dispose);
        h.controller
          ..playingPath = pathA
          ..isPlaying = true
          ..duration = const Duration(seconds: 30)
          ..playbackSpeed = 1.0;

        await h.controller.playExported(missing);
        expect(h.controller.playingPath, isNull);
        expect(h.controller.errorMessage, '找不到录音，请重新下载');

        // The missing-file branch bumped the playback generation internally;
        // the load token must still be released so controls are not stuck.
        h.controller
          ..playingPath = pathA
          ..errorMessage = null;
        var notifies = 0;
        h.controller.addListener(() => notifies++);

        await h.controller.setPlaybackSpeed(1.5);
        expect(h.controller.playbackSpeed, 1.5);
        expect(notifies, greaterThan(0));
      },
    );

    test('the same-track playExported branch still toggles playback', () async {
      final path = p.join(exportDir.path, '1783920009.wav');
      File(path).writeAsBytesSync(_emptyWav(), flush: true);
      final h = _PlaybackHarness();
      addTearDown(h.dispose);
      h.controller
        ..playingPath = path
        ..isPlaying = true
        ..duration = const Duration(seconds: 60)
        ..statusMessage = '正在播放 · 60.0s';

      var notifies = 0;
      h.controller.addListener(() => notifies++);

      await h.controller.playExported(path);

      expect(
        h.controller.playingPath,
        path,
        reason: 'same-track tap toggles instead of loading another track',
      );
      expect(h.controller.statusMessage, isNull);
      expect(notifies, greaterThan(0));
    });

    test(
      'setPlaybackSpeed after dispose leaves the chosen rate untouched',
      () async {
        final h = _PlaybackHarness();
        addTearDown(h.closeSources);
        h.controller.playbackSpeed = 1.0;
        h.controller.dispose();

        await h.controller.setPlaybackSpeed(1.5);
        expect(h.controller.playbackSpeed, 1.0);
      },
    );

    test(
      'togglePlayPause after dispose does not clear the last status',
      () async {
        final h = _PlaybackHarness();
        addTearDown(h.closeSources);
        h.controller
          ..playingPath = p.join(exportDir.path, '1783920010.wav')
          ..isPlaying = true
          ..statusMessage = '正在播放 · 60.0s';
        h.controller.dispose();

        await h.controller.togglePlayPause();
        expect(h.controller.statusMessage, '正在播放 · 60.0s');
      },
    );

    testWidgets(
      'InlinePlayer repaints only for position ticks and unmounts cleanly '
      'while a seek await is pending',
      (tester) async {
        final path = p.join(exportDir.path, '1783920011.wav');
        final h = _PlaybackHarness();
        addTearDown(() {
          h.controller.dispose();
          unawaited(h.playerState.close());
          unawaited(h.position.close());
          unawaited(h.duration.close());
          unawaited(h.processingState.close());
        });
        h.controller
          ..playingPath = path
          ..duration = const Duration(seconds: 60)
          ..position = Duration.zero;

        var watcherBuilds = 0;
        await tester.pumpWidget(
          ChangeNotifierProvider<RecorderController>.value(
            value: h.controller,
            child: MaterialApp(
              theme: AppTheme.light,
              home: Scaffold(
                body: Column(
                  children: [
                    Builder(
                      builder: (context) {
                        watcherBuilds++;
                        context.watch<RecorderController>();
                        return const SizedBox.shrink();
                      },
                    ),
                    InlinePlayer(path: path, fileId: 42),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('00:00'), findsOneWidget);
        final baseline = watcherBuilds;

        h.controller.position = const Duration(seconds: 5);
        await tester.pump();
        expect(find.text('00:05'), findsOneWidget);
        expect(
          watcherBuilds,
          baseline,
          reason: 'position ticks must not rebuild controller watchers',
        );

        final gate = Completer<void>();
        final seen = Completer<void>();
        final quiet = h.controller as _QuietController;
        quiet
          ..debugSeekGate = gate
          ..debugSeekEntered = seen;
        await tester.tap(find.byTooltip('前进 5 秒（→）'));
        await tester.pump();
        await seen.future;

        await tester.pumpWidget(const SizedBox.shrink());
        gate.complete();
        await tester.pump();
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(
          h.controller.position,
          const Duration(seconds: 10),
          reason: 'the pending seek still completes after the widget unmounted',
        );
      },
    );
  });

  group('playback control generation guard', () {
    late Directory exportDir;

    setUp(() async {
      exportDir = await Directory.systemTemp.createTemp(
        'anker_playback_guard_adversarial_',
      );
      addTearDown(() async {
        try {
          await exportDir.delete(recursive: true);
        } catch (_) {}
      });
    });

    String track(String name) => p.join(exportDir.path, name);

    _PlaybackHarness guarded(
      AudioPlayer player, {
      Future<void> Function(String path)? gate,
    }) => _PlaybackHarness(player: player, gate: gate);

    test(
      'a late successful seek after stopPlayback never moves the transport',
      () async {
        final entered = Completer<void>();
        final release = Completer<void>();
        final player = _ScriptedPlayer();
        player.onSeek = (position) async {
          entered.complete();
          await release.future;
        };
        final h = guarded(player);
        addTearDown(h.dispose);
        h.controller
          ..playingPath = track('1783930001.wav')
          ..isPlaying = true
          ..position = const Duration(seconds: 10)
          ..duration = const Duration(seconds: 60)
          ..statusMessage = '正在播放 · 60.0s';

        final future = h.controller.seekTo(const Duration(seconds: 30));
        await entered.future.timeout(const Duration(seconds: 2));
        await h.controller.stopPlayback();
        var notifies = 0;
        h.controller.addListener(() => notifies++);

        release.complete();
        await future;

        expect(h.controller.position, Duration.zero);
        expect(h.controller.playbackPosition.value, Duration.zero);
        expect(h.controller.playingPath, isNull);
        expect(h.controller.statusMessage, isNull);
        expect(h.controller.errorMessage, isNull);
        expect(notifies, 0);
      },
    );

    test(
      'a late seekBy after stopPlayback leaves the transport clear',
      () async {
        final entered = Completer<void>();
        final release = Completer<void>();
        final player = _ScriptedPlayer();
        player.onSeek = (position) async {
          entered.complete();
          await release.future;
        };
        final h = guarded(player);
        addTearDown(h.dispose);
        h.controller
          ..playingPath = track('1783930002.wav')
          ..isPlaying = true
          ..position = const Duration(seconds: 10)
          ..duration = const Duration(seconds: 60);

        final future = h.controller.seekBy(const Duration(seconds: 5));
        await entered.future.timeout(const Duration(seconds: 2));
        expect(player.seekCalls, 1);
        await h.controller.stopPlayback();
        var notifies = 0;
        h.controller.addListener(() => notifies++);

        release.complete();
        await future;

        expect(h.controller.position, Duration.zero);
        expect(h.controller.playbackPosition.value, Duration.zero);
        expect(notifies, 0);
      },
    );

    test('a late seek failure after stopPlayback publishes no error', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final player = _ScriptedPlayer();
      player.onSeek = (position) async {
        entered.complete();
        await release.future;
        throw StateError('seek failed');
      };
      final h = guarded(player);
      addTearDown(h.dispose);
      h.controller
        ..playingPath = track('1783930003.wav')
        ..duration = const Duration(seconds: 60)
        ..isPlaying = true;

      final future = h.controller.seekTo(const Duration(seconds: 30));
      await entered.future.timeout(const Duration(seconds: 2));
      await h.controller.stopPlayback();
      var notifies = 0;
      h.controller.addListener(() => notifies++);

      release.complete();
      await future;

      expect(h.controller.errorMessage, isNull);
      expect(h.controller.statusMessage, isNull);
      expect(h.controller.position, Duration.zero);
      expect(notifies, 0);
    });

    test('a late seek cannot overwrite a switched track', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final player = _ScriptedPlayer();
      player.onSeek = (position) async {
        entered.complete();
        await release.future;
      };
      final pathB = track('1783930004.wav');
      File(pathB).writeAsBytesSync(_validWav(), flush: true);
      final h = guarded(player);
      addTearDown(h.dispose);
      h.controller
        ..playingPath = track('1783930005.wav')
        ..isPlaying = true
        ..position = const Duration(seconds: 10)
        ..duration = const Duration(seconds: 60)
        ..statusMessage = '正在播放 · 60.0s';

      final future = h.controller.seekTo(const Duration(seconds: 30));
      await entered.future.timeout(const Duration(seconds: 2));
      await h.controller.playExported(pathB);
      expect(h.controller.playingPath, pathB);
      expect(h.controller.statusMessage, '正在播放 · 30.0s');
      expect(h.controller.position, Duration.zero);
      expect(player.playCalls, 1);

      var notifies = 0;
      h.controller.addListener(() => notifies++);
      release.complete();
      await future;

      expect(h.controller.playingPath, pathB);
      expect(h.controller.statusMessage, '正在播放 · 30.0s');
      expect(h.controller.position, Duration.zero);
      expect(h.controller.playbackPosition.value, Duration.zero);
      expect(h.controller.errorMessage, isNull);
      expect(notifies, 0);
    });

    test(
      'a late seek cannot overwrite the missing-file switch error',
      () async {
        final entered = Completer<void>();
        final release = Completer<void>();
        final player = _ScriptedPlayer();
        player.onSeek = (position) async {
          entered.complete();
          await release.future;
        };
        final h = guarded(player);
        addTearDown(h.dispose);
        h.controller
          ..playingPath = track('1783930006.wav')
          ..isPlaying = true
          ..position = const Duration(seconds: 10)
          ..duration = const Duration(seconds: 60)
          ..statusMessage = '正在播放 · 60.0s';

        final future = h.controller.seekTo(const Duration(seconds: 30));
        await entered.future.timeout(const Duration(seconds: 2));
        await h.controller.playExported(track('1783930007-missing.wav'));
        expect(h.controller.errorMessage, '找不到录音，请重新下载');
        expect(h.controller.statusMessage, '无法播放');
        expect(h.controller.position, Duration.zero);

        var notifies = 0;
        h.controller.addListener(() => notifies++);
        release.complete();
        await future;

        expect(h.controller.errorMessage, '找不到录音，请重新下载');
        expect(h.controller.statusMessage, '无法播放');
        expect(h.controller.position, Duration.zero);
        expect(notifies, 0);
      },
    );

    test(
      'restart-from-end toggle does not call play after stopPlayback',
      () async {
        final entered = Completer<void>();
        final release = Completer<void>();
        final player = _ScriptedPlayer();
        player.onSeek = (position) async {
          entered.complete();
          await release.future;
        };
        final h = guarded(player);
        addTearDown(h.dispose);
        h.controller
          ..playingPath = track('1783930008.wav')
          ..isPlaying = false
          ..duration = const Duration(seconds: 60)
          ..position = const Duration(milliseconds: 59900);

        final future = h.controller.togglePlayPause();
        await entered.future.timeout(const Duration(seconds: 2));
        await h.controller.stopPlayback();
        var notifies = 0;
        h.controller.addListener(() => notifies++);

        release.complete();
        await future;

        expect(player.playCalls, 0);
        expect(h.controller.playingPath, isNull);
        expect(h.controller.statusMessage, isNull);
        expect(h.controller.errorMessage, isNull);
        expect(notifies, 0);
      },
    );

    test(
      'restart-from-end toggle does not call play after switching tracks',
      () async {
        final entered = Completer<void>();
        final release = Completer<void>();
        final player = _ScriptedPlayer();
        player.onSeek = (position) async {
          entered.complete();
          await release.future;
        };
        final pathB = track('1783930009.wav');
        File(pathB).writeAsBytesSync(_validWav(), flush: true);
        final h = guarded(player);
        addTearDown(h.dispose);
        h.controller
          ..playingPath = track('1783930010.wav')
          ..isPlaying = false
          ..duration = const Duration(seconds: 60)
          ..position = const Duration(milliseconds: 59900);

        final future = h.controller.togglePlayPause();
        await entered.future.timeout(const Duration(seconds: 2));
        await h.controller.playExported(pathB);
        expect(h.controller.playingPath, pathB);
        expect(h.controller.statusMessage, '正在播放 · 30.0s');
        expect(player.playCalls, 1);

        var notifies = 0;
        h.controller.addListener(() => notifies++);
        release.complete();
        await future;

        expect(player.playCalls, 1);
        expect(h.controller.playingPath, pathB);
        expect(h.controller.statusMessage, '正在播放 · 30.0s');
        expect(h.controller.position, Duration.zero);
        expect(notifies, 0);
      },
    );

    test('a pause that loses to a track switch does not clear the new playing status', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final player = _ScriptedPlayer();
      player.onPause = () async {
        entered.complete();
        await release.future;
      };
      final pathB = track('1783930011.wav');
      File(pathB).writeAsBytesSync(_validWav(), flush: true);
      final h = guarded(player);
      addTearDown(h.dispose);
      h.controller
        ..playingPath = track('1783930012.wav')
        ..isPlaying = true
        ..duration = const Duration(seconds: 60)
        ..statusMessage = '正在播放 · 60.0s';

      final future = h.controller.togglePlayPause();
      await entered.future.timeout(const Duration(seconds: 2));
      await h.controller.playExported(pathB);

      var notifies = 0;
      h.controller.addListener(() => notifies++);
      release.complete();
      await future;

      expect(h.controller.playingPath, pathB);
      expect(h.controller.statusMessage, '正在播放 · 30.0s');
      expect(notifies, 0);
    });

    test('a pause failure after stopPlayback publishes no error', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final player = _ScriptedPlayer();
      player.onPause = () async {
        entered.complete();
        await release.future;
        throw StateError('pause failed');
      };
      final h = guarded(player);
      addTearDown(h.dispose);
      h.controller
        ..playingPath = track('1783930013.wav')
        ..isPlaying = true
        ..duration = const Duration(seconds: 60)
        ..statusMessage = '正在播放 · 60.0s';

      final future = h.controller.togglePlayPause();
      await entered.future.timeout(const Duration(seconds: 2));
      await h.controller.stopPlayback();
      var notifies = 0;
      h.controller.addListener(() => notifies++);

      release.complete();
      await future;

      expect(h.controller.errorMessage, isNull);
      expect(h.controller.statusMessage, isNull);
      expect(notifies, 0);
    });

    test(
      'a pause success that loses to stopPlayback does not notify again',
      () async {
        final entered = Completer<void>();
        final release = Completer<void>();
        final player = _ScriptedPlayer();
        player.onPause = () async {
          entered.complete();
          await release.future;
        };
        final h = guarded(player);
        addTearDown(h.dispose);
        h.controller
          ..playingPath = track('1783930014.wav')
          ..isPlaying = true
          ..duration = const Duration(seconds: 60)
          ..statusMessage = '正在播放 · 60.0s';

        final future = h.controller.togglePlayPause();
        await entered.future.timeout(const Duration(seconds: 2));
        await h.controller.stopPlayback();
        var notifies = 0;
        h.controller.addListener(() => notifies++);

        release.complete();
        await future;

        expect(h.controller.statusMessage, isNull);
        expect(notifies, 0);
      },
    );

    test(
      'a play already in flight when stopped publishes nothing on success',
      () async {
        final entered = Completer<void>();
        final release = Completer<void>();
        final player = _ScriptedPlayer();
        player.onPlay = () async {
          entered.complete();
          await release.future;
        };
        final h = guarded(player);
        addTearDown(h.dispose);
        h.controller
          ..playingPath = track('1783930015.wav')
          ..isPlaying = false
          ..duration = const Duration(seconds: 60)
          ..position = Duration.zero;

        final future = h.controller.togglePlayPause();
        await entered.future.timeout(const Duration(seconds: 2));
        expect(player.playCalls, 1);
        await h.controller.stopPlayback();
        var notifies = 0;
        h.controller.addListener(() => notifies++);

        release.complete();
        await future;

        expect(player.playCalls, 1);
        expect(h.controller.playingPath, isNull);
        expect(h.controller.statusMessage, isNull);
        expect(h.controller.errorMessage, isNull);
        expect(notifies, 0);
      },
    );

    test(
      'a play already in flight when stopped publishes no error on failure',
      () async {
        final entered = Completer<void>();
        final release = Completer<void>();
        final player = _ScriptedPlayer();
        player.onPlay = () async {
          entered.complete();
          await release.future;
          throw StateError('play failed');
        };
        final h = guarded(player);
        addTearDown(h.dispose);
        h.controller
          ..playingPath = track('1783930016.wav')
          ..isPlaying = false
          ..duration = const Duration(seconds: 60)
          ..position = Duration.zero;

        final future = h.controller.togglePlayPause();
        await entered.future.timeout(const Duration(seconds: 2));
        await h.controller.stopPlayback();
        var notifies = 0;
        h.controller.addListener(() => notifies++);

        release.complete();
        await future;

        expect(h.controller.errorMessage, isNull);
        expect(h.controller.statusMessage, isNull);
        expect(notifies, 0);
      },
    );

    test(
      'a play already in flight when switched does not override the new track',
      () async {
        final entered = Completer<void>();
        final release = Completer<void>();
        var gateFirstPlay = true;
        final player = _ScriptedPlayer();
        player.onPlay = () async {
          if (!gateFirstPlay) return;
          gateFirstPlay = false;
          entered.complete();
          await release.future;
        };
        final pathB = track('1783930017.wav');
        File(pathB).writeAsBytesSync(_validWav(), flush: true);
        final h = guarded(player);
        addTearDown(h.dispose);
        h.controller
          ..playingPath = track('1783930018.wav')
          ..isPlaying = false
          ..duration = const Duration(seconds: 60)
          ..position = Duration.zero;

        final future = h.controller.togglePlayPause();
        await entered.future.timeout(const Duration(seconds: 2));
        await h.controller.playExported(pathB);
        expect(player.playCalls, 2);
        expect(h.controller.playingPath, pathB);
        expect(h.controller.statusMessage, '正在播放 · 30.0s');

        var notifies = 0;
        h.controller.addListener(() => notifies++);
        release.complete();
        await future;

        expect(h.controller.playingPath, pathB);
        expect(h.controller.statusMessage, '正在播放 · 30.0s');
        expect(notifies, 0);
      },
    );

    test('setPlaybackSpeed success after stopPlayback keeps the selected rate without notifying', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final player = _ScriptedPlayer();
      player.onSpeed = (speed) async {
        entered.complete();
        await release.future;
      };
      final h = guarded(player);
      addTearDown(h.dispose);
      h.controller
        ..playingPath = track('1783930019.wav')
        ..duration = const Duration(seconds: 60)
        ..playbackSpeed = 1.0;

      final future = h.controller.setPlaybackSpeed(1.5);
      await entered.future.timeout(const Duration(seconds: 2));
      expect(h.controller.playbackSpeed, 1.5);
      await h.controller.stopPlayback();
      var notifies = 0;
      h.controller.addListener(() => notifies++);

      release.complete();
      await future;

      expect(h.controller.playbackSpeed, 1.5);
      expect(h.controller.errorMessage, isNull);
      expect(notifies, 0);
    });

    test(
      'setPlaybackSpeed failure after switching tracks publishes no error',
      () async {
        final entered = Completer<void>();
        final release = Completer<void>();
        final player = _ScriptedPlayer();
        player.onSpeed = (speed) async {
          entered.complete();
          await release.future;
          throw StateError('speed failed');
        };
        final h = guarded(player);
        addTearDown(h.dispose);
        h.controller
          ..playingPath = track('1783930020.wav')
          ..duration = const Duration(seconds: 60)
          ..playbackSpeed = 1.0;

        final future = h.controller.setPlaybackSpeed(1.5);
        await entered.future.timeout(const Duration(seconds: 2));
        await h.controller.playExported(track('1783930021-missing.wav'));
        expect(h.controller.errorMessage, '找不到录音，请重新下载');
        expect(h.controller.statusMessage, '无法播放');

        var notifies = 0;
        h.controller.addListener(() => notifies++);
        release.complete();
        await future;

        expect(h.controller.errorMessage, '找不到录音，请重新下载');
        expect(h.controller.statusMessage, '无法播放');
        expect(h.controller.playbackSpeed, 1.5);
        expect(notifies, 0);
      },
    );

    test(
      'controls after dispose never reach the player or mutate state',
      () async {
        final player = _ScriptedPlayer();
        final h = guarded(player);
        addTearDown(h.dispose);
        h.controller
          ..playingPath = track('1783930022.wav')
          ..isPlaying = true
          ..duration = const Duration(seconds: 60)
          ..position = const Duration(seconds: 10)
          ..statusMessage = '正在播放 · 60.0s'
          ..playbackSpeed = 1.0;
        h.controller.dispose();

        await h.controller.togglePlayPause();
        await h.controller.seekTo(const Duration(seconds: 20));
        await h.controller.seekBy(const Duration(seconds: 5));
        await h.controller.setPlaybackSpeed(1.5);

        expect(player.pauseCalls, 0);
        expect(player.playCalls, 0);
        expect(player.seekCalls, 0);
        expect(player.speedCalls, 0);
        expect(h.controller.playbackSpeed, 1.0);
        expect(h.controller.statusMessage, '正在播放 · 60.0s');
        expect(h.controller.errorMessage, isNull);
      },
    );

    test(
      'seekTo after dispose never reaches the player or publishes an error',
      () async {
        final player = _ScriptedPlayer();
        player.onSeek = (position) async {
          throw StateError('seek failed');
        };
        final h = guarded(player);
        addTearDown(h.dispose);
        h.controller
          ..playingPath = track('1783930023.wav')
          ..isPlaying = true
          ..statusMessage = '正在播放 · 60.0s';
        h.controller.dispose();

        await h.controller.seekTo(const Duration(seconds: 30));

        expect(player.seekCalls, 0);
        expect(h.controller.errorMessage, isNull);
        expect(h.controller.statusMessage, '正在播放 · 60.0s');
      },
    );

    test('a seek failure arriving after dispose publishes no error', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final player = _ScriptedPlayer();
      player.onSeek = (position) async {
        entered.complete();
        await release.future;
        throw StateError('seek failed');
      };
      final h = guarded(player);
      addTearDown(h.dispose);
      h.controller
        ..playingPath = track('1783930024.wav')
        ..isPlaying = true;

      final future = h.controller.seekTo(const Duration(seconds: 30));
      await entered.future.timeout(const Duration(seconds: 2));
      h.controller.dispose();
      release.complete();
      await future;

      expect(player.seekCalls, 1);
      expect(h.controller.errorMessage, isNull);
    });

    test(
      'togglePlayPause pending pause after dispose preserves the last status',
      () async {
        final entered = Completer<void>();
        final release = Completer<void>();
        final player = _ScriptedPlayer();
        player.onPause = () async {
          entered.complete();
          await release.future;
        };
        final h = guarded(player);
        addTearDown(h.dispose);
        h.controller
          ..playingPath = track('1783930025.wav')
          ..isPlaying = true
          ..duration = const Duration(seconds: 60)
          ..statusMessage = '正在播放 · 60.0s';

        final future = h.controller.togglePlayPause();
        await entered.future.timeout(const Duration(seconds: 2));
        h.controller.dispose();
        release.complete();
        await future;

        expect(h.controller.statusMessage, '正在播放 · 60.0s');
      },
    );

    test(
      'togglePlayPause pending play after dispose publishes no status',
      () async {
        final entered = Completer<void>();
        final release = Completer<void>();
        final player = _ScriptedPlayer();
        player.onPlay = () async {
          entered.complete();
          await release.future;
        };
        final h = guarded(player);
        addTearDown(h.dispose);
        h.controller
          ..playingPath = track('1783930026.wav')
          ..isPlaying = false
          ..duration = const Duration(seconds: 60)
          ..position = Duration.zero;

        final future = h.controller.togglePlayPause();
        await entered.future.timeout(const Duration(seconds: 2));
        h.controller.dispose();
        release.complete();
        await future;

        expect(h.controller.statusMessage, isNull);
        expect(h.controller.errorMessage, isNull);
      },
    );

    test(
      'setPlaybackSpeed failure arriving after dispose publishes no error',
      () async {
        final entered = Completer<void>();
        final release = Completer<void>();
        final player = _ScriptedPlayer();
        player.onSpeed = (speed) async {
          entered.complete();
          await release.future;
          throw StateError('speed failed');
        };
        final h = guarded(player);
        addTearDown(h.dispose);
        h.controller
          ..playingPath = track('1783930029.wav')
          ..duration = const Duration(seconds: 60)
          ..playbackSpeed = 1.0;

        final future = h.controller.setPlaybackSpeed(1.5);
        await entered.future.timeout(const Duration(seconds: 2));
        h.controller.dispose();
        release.complete();
        await future;

        expect(h.controller.playbackSpeed, 1.5);
        expect(h.controller.errorMessage, isNull);
      },
    );

    test(
      'a normal scripted setPlaybackSpeed still notifies globally',
      () async {
        final player = _ScriptedPlayer();
        final h = guarded(player);
        addTearDown(h.dispose);
        h.controller
          ..playingPath = track('1783930030.wav')
          ..duration = const Duration(seconds: 60)
          ..playbackSpeed = 1.0;
        var notifies = 0;
        h.controller.addListener(() => notifies++);

        await h.controller.setPlaybackSpeed(1.25);

        expect(h.controller.playbackSpeed, 1.25);
        expect(h.controller.errorMessage, isNull);
        expect(player.speedCalls, 1);
        expect(notifies, 1);
      },
    );

    test('same-track playExported during another prepare releases the load gate cleanly', () async {
      final pathA = track('1783930027.wav');
      final pathB = track('1783930028.wav');
      File(pathA).writeAsBytesSync(_validWav(), flush: true);
      File(pathB).writeAsBytesSync(_validWav(), flush: true);
      final reached = Completer<void>();
      final release = Completer<void>();
      final player = _ScriptedPlayer();
      final h = guarded(
        player,
        gate: (path) async {
          reached.complete();
          await release.future;
        },
      );
      addTearDown(h.dispose);
      h.controller
        ..playingPath = pathA
        ..isPlaying = true
        ..position = const Duration(seconds: 10)
        ..duration = const Duration(seconds: 60)
        ..statusMessage = '正在播放 · 60.0s';

      final loadB = h.controller.playExported(pathB);
      await reached.future.timeout(const Duration(seconds: 2));

      // A row tap on the currently loaded track pauses it instead of loading.
      await h.controller.playExported(pathA);
      expect(h.controller.playingPath, pathA);
      expect(h.controller.statusMessage, isNull);
      expect(player.pauseCalls, 1);

      var notifies = 0;
      h.controller.addListener(() => notifies++);
      release.complete();
      await loadB;

      expect(h.controller.playingPath, pathA);
      expect(h.controller.statusMessage, isNull);
      expect(h.controller.errorMessage, isNull);
      expect(notifies, 0);

      // The prepare gate must be cleared; a later control still works.
      await h.controller.setPlaybackSpeed(1.5);
      expect(h.controller.playbackSpeed, 1.5);
      expect(player.speedCalls, 1);
    });
  });
}

RecorderController _controller(
  _FakeBle ble, {
  PersistedDeviceLoader? loader,
  Duration shortcutTimeout = const Duration(seconds: 5),
  Duration probeTimeout = const Duration(seconds: 4),
}) => _QuietController(
  ble: ble,
  persistedDeviceLoader: loader,
  recordingShortcutScanTimeout: shortcutTimeout,
  deviceStartProbeTimeout: probeTimeout,
);

/// Builds a controller with the scripted playback seam.
///
/// The injection parameter belongs to the fix under test, so resolve the
/// constructor dynamically: this keeps the suite loadable on the pre-fix tree
/// (the seam-dependent cases fail at runtime until the parameter exists) and
/// uses the exact named parameter once it is available.
RecorderController _controllerWithPlayer(
  AudioPlayer player, {
  required PlaybackStreams playbackStreams,
  Future<void> Function(String path)? playbackPrepareGate,
}) {
  final dynamic constructor = RecorderController.new;
  return Function.apply(constructor, const <Object?>[], <Symbol, Object?>{
    #ble: _FakeBle(),
    #loadPersistedState: false,
    #playbackStreams: playbackStreams,
    #playbackPrepareGate: playbackPrepareGate,
    #playbackPlayer: player,
  }) as RecorderController;
}

Future<void> _markConnected(_FakeBle ble, RecorderController c) async {
  ble.connectedFlag = true;
  c
    ..connected = true
    ..phase = AppPhase.ready;
  ble.emitConnection(true);
  await Future<void>.delayed(Duration.zero);
  c
    ..connected = true
    ..phase = AppPhase.ready
    ..encryptReady = true;
}

Future<void> _waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 4),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition was not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void _disposeAfterSettling(RecorderController controller) {
  addTearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    controller.dispose();
    await Future<void>.delayed(Duration.zero);
  });
}

ScannedDevice _device({
  String id = 'D3200-test',
  String? mac,
  bool bound = true,
}) => ScannedDevice(
  id: id,
  name: 'soundcore Work',
  rssi: -40,
  productCode: 'D3200',
  macAddress: mac,
  isBoundAdvertised: bound,
  isD3200: true,
);

final _deviceA = _device(id: 'D3200-A', mac: 'AA:BB:CC:DD:EE:01');
final _deviceB = _device(id: 'D3200-B', mac: 'AA:BB:CC:DD:EE:02');

/// A 44-byte WAV header with no samples.
Uint8List _emptyWav() {
  final bytes = Uint8List(44);
  final data = ByteData.view(bytes.buffer);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      bytes[offset + i] = value.codeUnitAt(i);
    }
  }

  ascii(0, 'RIFF');
  data.setUint32(4, 36, Endian.little);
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
  data.setUint32(40, 0, Endian.little);
  return bytes;
}

class _QuietController extends RecorderController {
  _QuietController({
    required BleService ble,
    super.persistedDeviceLoader,
    super.playbackStreams,
    super.playbackPrepareGate,
    super.recordingShortcutScanTimeout,
    super.deviceStartProbeTimeout,
  }) : super(ble: ble, loadPersistedState: false);

  Completer<void>? debugSeekGate;
  Completer<void>? debugSeekEntered;

  @override
  Future<void> seekBy(Duration delta) async {
    final gate = debugSeekGate;
    if (gate == null) return super.seekBy(delta);
    final entered = debugSeekEntered;
    if (entered != null && !entered.isCompleted) entered.complete();
    await gate.future;
    // The widget host runs under fake async where the host AudioPlayer future
    // never settles; emulate the completed seek's position-only write.
    position = position + delta;
  }

  @override
  Future<void> refreshLocalStorageUsage() async {}
}

/// One controller wired to four broadcast streams so `_wirePlayer` never
/// subscribes to the real `AudioPlayer` streams (deterministic notify counts),
/// plus the optional pre-player gate that holds one load open.
class _PlaybackHarness {
  _PlaybackHarness({
    Future<void> Function(String path)? gate,
    AudioPlayer? player,
  }) : playerState = StreamController<PlayerState>.broadcast(),
       position = StreamController<Duration>.broadcast(),
       duration = StreamController<Duration?>.broadcast(),
       processingState = StreamController<ProcessingState>.broadcast() {
    final streams = PlaybackStreams(
      playerState: playerState.stream,
      position: position.stream,
      duration: duration.stream,
      processingState: processingState.stream,
    );
    if (player == null) {
      controller = _QuietController(
        ble: _FakeBle(),
        playbackStreams: streams,
        playbackPrepareGate: gate,
      );
    } else {
      controller = _controllerWithPlayer(
        player,
        playbackStreams: streams,
        playbackPrepareGate: gate,
      );
    }
  }

  final StreamController<PlayerState> playerState;
  final StreamController<Duration> position;
  final StreamController<Duration?> duration;
  final StreamController<ProcessingState> processingState;
  late final RecorderController controller;

  Future<void> dispose() async {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    controller.dispose();
    await closeSources();
  }

  Future<void> closeSources() async {
    await Future<void>.delayed(Duration.zero);
    await playerState.close();
    await position.close();
    await duration.close();
    await processingState.close();
  }
}

/// A 100-byte WAV (valid header, enough bytes for the post-load length gate).
Uint8List _validWav() {
  final bytes = Uint8List(100)..setRange(0, 44, _emptyWav());
  final data = ByteData.view(bytes.buffer);
  data.setUint32(4, 56, Endian.little);
  data.setUint32(40, 56, Endian.little);
  return bytes;
}

class _ScriptedPlayer extends AudioPlayer {
  _ScriptedPlayer()
    : super(handleInterruptions: false, handleAudioSessionActivation: false);

  final List<String> calls = <String>[];
  int get playCalls => calls.where((c) => c == 'play').length;
  int get pauseCalls => calls.where((c) => c == 'pause').length;
  int get seekCalls => calls.where((c) => c.startsWith('seek:')).length;
  int get speedCalls => calls.where((c) => c.startsWith('setSpeed:')).length;
  int get stopCalls => calls.where((c) => c == 'stop').length;
  int get setFilePathCalls =>
      calls.where((c) => c.startsWith('setFilePath:')).length;

  Future<void> Function(Duration? position)? onSeek;
  Future<void> Function()? onPlay;
  Future<void> Function()? onPause;
  Future<void> Function(double speed)? onSpeed;
  Future<void> Function()? onStop;
  Future<Duration?> Function(String path)? onSetFilePath;
  Duration fileDuration = const Duration(seconds: 30);

  @override
  Future<Duration?> setFilePath(
    String filePath, {
    Duration? initialPosition,
    bool preload = true,
    dynamic tag,
  }) async {
    calls.add('setFilePath:$filePath');
    final callback = onSetFilePath;
    if (callback != null) return callback(filePath);
    return fileDuration;
  }

  @override
  Future<void> play() async {
    calls.add('play');
    final callback = onPlay;
    if (callback != null) await callback();
  }

  @override
  Future<void> pause() async {
    calls.add('pause');
    final callback = onPause;
    if (callback != null) await callback();
  }

  @override
  Future<void> seek(Duration? position, {int? index}) async {
    calls.add('seek:${position?.inMilliseconds}');
    final callback = onSeek;
    if (callback != null) await callback(position);
  }

  @override
  Future<void> setSpeed(double speed) async {
    calls.add('setSpeed:$speed');
    final callback = onSpeed;
    if (callback != null) await callback(speed);
  }

  @override
  Future<void> stop() async {
    calls.add('stop');
    final callback = onStop;
    if (callback != null) await callback();
  }

  @override
  Future<void> dispose() async {}
}

class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _scanResults = StreamController<List<ScannedDevice>>.broadcast();
  final _connectionState = StreamController<bool>.broadcast();
  final _logs = StreamController<String>.broadcast();
  final writtenFrames = <List<int>>[];

  bool connectedFlag = false;
  bool isConnectingFlag = false;
  bool answerProbe = true;
  bool failStartWrite = false;
  bool blockStartWrite = false;
  bool failStartWriteAfterRelease = false;
  bool throwOnHandshake = true;
  bool dropSilentlyAfterConnect = false;

  int startScanCalls = 0;
  int stopScanCalls = 0;
  int connectCalls = 0;
  int infoWrites = 0;
  int _startWrites = 0;
  int get startRecordWrites => _startWrites;

  Completer<void>? handshakeGate;
  final handshakeEntered = Completer<void>();
  final startWriteEntered = Completer<void>();
  Completer<void>? _startWriteRelease;
  Timer? _silentDropTimer;

  Future<void> Function(int call, String remoteId)? onConnect;
  Future<void> Function(int call, Duration timeout)? onStartScan;

  void emitScan(List<ScannedDevice> devices) => _scanResults.add(devices);

  void emitConnection(bool up) {
    connectedFlag = up;
    _connectionState.add(up);
  }

  void releaseStartWrite() {
    final pending = _startWriteRelease;
    if (pending != null && !pending.isCompleted) pending.complete();
  }

  static bool _isStartFrame(List<int> frame) =>
      frame.length > 9 &&
      frame[5] == 0x18 &&
      frame[6] == 0x82 &&
      frame[9] == 0x01;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => _scanResults.stream;

  @override
  Stream<bool> get connectionState => _connectionState.stream;

  @override
  Stream<String> get logs => _logs.stream;

  @override
  bool get isConnected => connectedFlag;

  @override
  bool get isConnecting => isConnectingFlag;

  @override
  Future<bool> isD3200ConnectedToSystem(String remoteId) async => false;

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    startScanCalls++;
    final handler = onStartScan;
    if (handler != null) await handler(startScanCalls, timeout);
  }

  @override
  Future<void> stopScan() async {
    stopScanCalls++;
  }

  @override
  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {
    connectCalls++;
    final handler = onConnect;
    if (handler != null) await handler(connectCalls, remoteId);
    connectedFlag = true;
    if (dropSilentlyAfterConnect) {
      _silentDropTimer = Timer(const Duration(milliseconds: 50), () {
        connectedFlag = false;
      });
    }
  }

  @override
  Future<void> disconnect() async {
    connectedFlag = false;
  }

  @override
  Future<void> writeCommand(List<int> frame) async {
    writtenFrames.add(List<int>.from(frame));
    if (_isStartFrame(frame)) {
      _startWrites++;
      if (!startWriteEntered.isCompleted) startWriteEntered.complete();
      if (failStartWrite) throw StateError('start write failed');
      if (blockStartWrite) {
        _startWriteRelease ??= Completer<void>();
        await _startWriteRelease!.future;
        if (failStartWriteAfterRelease) {
          throw StateError('start write failed after release');
        }
      }
    }
    final isDeviceInfo =
        frame.length > 6 && frame[5] == 0x01 && frame[6] == 0x01;
    if (isDeviceInfo) {
      infoWrites++;
      if (answerProbe) {
        scheduleMicrotask(() {
          if (_packets.isClosed) return;
          final raw = Uint8List(66);
          _packets.add(
            DecodedPacket(
              raw: raw,
              statusByte: 1,
              cmdType: 0x01,
              cmdId: 0x01,
              payload: Uint8List(0),
            ),
          );
        });
      }
    }
    // Keep connect tests fast: the controller treats a failed optional ECDH
    // handshake as non-fatal and continues.
    if (frame.length > 6 && frame[5] == 0x2E) {
      final gate = handshakeGate;
      if (gate != null) {
        if (!handshakeEntered.isCompleted) handshakeEntered.complete();
        await gate.future;
      } else if (throwOnHandshake) {
        throw StateError('encryption unavailable in test');
      }
    }
  }

  @override
  Future<void> dispose() async {
    _silentDropTimer?.cancel();
    _silentDropTimer = null;
    if (!_packets.isClosed) await _packets.close();
    if (!_scanResults.isClosed) await _scanResults.close();
    if (!_connectionState.isClosed) await _connectionState.close();
    if (!_logs.isClosed) await _logs.close();
  }
}
