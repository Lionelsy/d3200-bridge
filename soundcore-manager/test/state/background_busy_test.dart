// Background-busy gate.
//
// The 15 s battery poll is a *background* command: `connectionState(true)`
// arms `_startBatteryPoll` (`recorder_controller.dart:174`) and each tick calls
// `refreshInfo(silent: true)` (`recorder_controller.dart:2024`). Today that
// silent call goes through `_sendChecked`, which unconditionally sets
// `phase = AppPhase.busy` (`recorder_controller.dart:1988`), and `busy` feeds
// `MenuBarSnapshot.busy` (`menu_bar_snapshot.dart:122-124`) plus
// `canStart`/`canPause`/`canResume`/`canStop` (`:73-77`) and
// `blocksRecordingControl` (`recorder_controller.dart:1381`). One slow or
// lost `device_info` write therefore disables 开始录音 / 断开连接 / 暂停 /
// 继续 / 结束录音, and `resumeRecord` refuses with 「设备正忙」.
//
// The second failure mode is ownership: `_sendChecked`'s `finally` clears busy
// for whichever write finishes first (`recorder_controller.dart:2001`), so a
// silent poll finishing before a user command releases the user's busy early.
//
// Everything here is offline and deterministic:
//   * `_FakeBle` replaces `BleService`; no device, no socket, no port.
//   * Pending writes are held by `Completer`s, not by real latency.
//   * The 15 s periodic timer is advanced on the `testWidgets` fake clock.
//     `package:fake_async` is deliberately not imported: it is only a
//     transitive dependency of `flutter_test`, and importing it would add a
//     `depend_on_referenced_packages` warning to `flutter analyze`.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_ble_service_base.dart';
import '../support/notification_isolation.dart';

late Directory _settingsDir;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installNotificationIsolation();
  });
  tearDown(clearNotificationIsolation);

  setUpAll(() async {
    // Never let a controller write the real user settings file while testing.
    _settingsDir = await Directory.systemTemp.createTemp('background_busy_');
    AppSettingsStore.debugFileOverride = File(
      '${_settingsDir.path}/app_settings.json',
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await _settingsDir.delete(recursive: true);
    } catch (_) {}
  });

  // ── busy-silent-poll-locks-idle-menu ───────────────────────────────────
  testWidgets('a pending silent battery poll keeps the idle menu interactive', (
    tester,
  ) async {
    final ble = _FakeBle();
    final c = _controller(ble);

    // Connection arms `_startBatteryPoll` (`recorder_controller.dart:174`).
    ble.emitConnection(true);
    await tester.pump();
    expect(c.connected, isTrue);
    c.phase = AppPhase.ready;

    // The device never answers this poll: a lost device_info response.
    final lostWrite = Completer<void>();
    ble.hangDeviceInfo = lostWrite;
    await tester.pump(const Duration(seconds: 15));

    expect(
      ble.infoWrites,
      1,
      reason: 'the 15 s tick must have sent getDeviceInfo',
    );
    expect(
      c.phase,
      AppPhase.ready,
      reason: 'a silent poll must not move the interactive phase to busy',
    );
    expect(
      c.statusMessage,
      isNull,
      reason: 'a silent poll must not publish a status line',
    );
    final during = MenuBarSnapshot.fromController(c);
    expect(
      during.busy,
      isFalse,
      reason: 'busy must stay false while the poll write is still pending',
    );
    expect(during.canStart, isTrue, reason: '开始录音 must stay enabled');
    expect(during.canDisconnect, isTrue, reason: '断开连接 must stay enabled');
    expect(
      c.blocksRecordingControl,
      isFalse,
      reason: 'a background poll must not block recording control',
    );

    // The write finally completes; the interactive state is unchanged.
    lostWrite.complete();
    await tester.pump();
    expect(c.phase, AppPhase.ready);
    expect(MenuBarSnapshot.fromController(c).canStart, isTrue);
    expect(MenuBarSnapshot.fromController(c).busy, isFalse);
  });

  // ── silent-poll-answer-must-not-overwrite-user-status ──────────────────
  testWidgets(
    'a silent device_info answer updates the snapshot but not statusMessage',
    (tester) async {
      final ble = _FakeBle();
      final c = _controller(ble);

      ble.emitConnection(true);
      await tester.pump();
      c.phase = AppPhase.ready;

      // A foreground flow owns the status line (e.g. an export in progress).
      const userStatus = '正在下载 录音 1…';
      c.statusMessage = userStatus;

      // The 15 s poll is background traffic. Its answer is a real 66-byte
      // device_info frame (battery bucket 8 → 90 %, box bucket 0 → 10 %), so
      // the snapshot must update while the user-visible line must not.
      await tester.pump(const Duration(seconds: 15));

      expect(ble.infoWrites, 1, reason: 'the poll sent getDeviceInfo');
      expect(c.info, isNotNull, reason: 'the poll answer was parsed');
      expect(c.info?.battery, 90);
      expect(c.info?.boxBattery, 10);
      expect(
        c.statusMessage,
        userStatus,
        reason:
            'a background device_info answer must not publish the battery line '
            'over a foreground status (recorder_controller.dart:5274-5316)',
      );

      // The silent flag is consumed by its own answer, not latched: a
      // foreground refresh must publish the battery line again.
      await c.refreshInfo();
      await tester.pump();
      expect(
        c.statusMessage,
        '麦克风 90% · 充电盒 10%',
        reason: 'only the silent answer is suppressed',
      );
      expect(c.info?.battery, 90);
    },
  );

  // ── busy-silent-poll-locks-idle-menu (shortcut half) ───────────────────
  testWidgets(
    'a pending silent poll never rejects the recording shortcut as busy',
    (tester) async {
      final ble = _FakeBle();
      final c = _controller(ble);

      ble.emitConnection(true);
      await tester.pump();
      c.phase = AppPhase.ready;

      final lostWrite = Completer<void>();
      ble.hangDeviceInfo = lostWrite;
      await tester.pump(const Duration(seconds: 15));
      expect(ble.infoWrites, 1);

      // `requestRecordingFromShortcut` used to fail with
      // 「设备正忙，请稍后再按一次操作按钮」 (recorder_controller.dart:475)
      // because the silent poll had set phase=busy.
      unawaited(c.requestRecordingFromShortcut());
      await tester.pump();
      expect(
        c.errorMessage ?? '',
        isNot(contains('设备正忙')),
        reason: 'a silent poll must not make the shortcut fail as busy',
      );
      expect(
        c.statusMessage ?? '',
        isNot('快捷录音未开始'),
        reason: 'the shortcut must stay in the normal start flow',
      );

      await _pumpUntil(tester, () => ble.startWrites > 0);
      await tester.pump();
      expect(
        ble.startWrites,
        1,
        reason:
            'the shortcut must reach _startRecordChecked and write '
            '0x18/0x82 01',
      );
      expect(c.recording, isTrue);

      lostWrite.complete();
      await tester.pump();
      expect(c.phase, AppPhase.ready);
      expect(
        MenuBarSnapshot.fromController(c).busy,
        isFalse,
        reason: 'busy is false; 开始录音 is only disabled by `recording`',
      );
    },
  );

  // ── busy-silent-poll-blocks-pause-stop-recording ───────────────────────
  testWidgets(
    'a pending silent poll keeps pause and stop enabled while recording',
    (tester) async {
      final ble = _FakeBle();
      final c = _controller(ble);

      ble.emitConnection(true);
      await tester.pump();
      c.phase = AppPhase.ready;

      await c.startRecord();
      await tester.pump();
      expect(c.recording, isTrue, reason: 'the fake probe reported idle');
      expect(ble.startWrites, 1);
      var snap = MenuBarSnapshot.fromController(c);
      expect(snap.canPause, isTrue);
      expect(snap.canStop, isTrue);

      // `startRecord()` already sent one getDeviceInfo (the idle probe).
      final infoWritesBeforePoll = ble.infoWrites;
      final lostWrite = Completer<void>();
      ble.hangDeviceInfo = lostWrite;
      await tester.pump(const Duration(seconds: 15));

      expect(
        ble.infoWrites,
        infoWritesBeforePoll + 1,
        reason: 'the poll fired while recording',
      );
      expect(
        c.phase,
        AppPhase.ready,
        reason: 'lib/ui/shell.dart:250/257 disables 暂停/结束 on phase==busy',
      );
      snap = MenuBarSnapshot.fromController(c);
      expect(snap.busy, isFalse);
      expect(
        snap.canPause,
        isTrue,
        reason: '暂停 must stay clickable while the poll write is pending',
      );
      expect(
        snap.canStop,
        isTrue,
        reason: '结束录音 must stay clickable while the poll write is pending',
      );
      expect(c.blocksRecordingControl, isFalse);

      lostWrite.complete();
      await tester.pump();
      snap = MenuBarSnapshot.fromController(c);
      expect(snap.canPause, isTrue);
      expect(snap.canStop, isTrue);
    },
  );

  // ── busy-silent-poll-blocks-resume-paused ──────────────────────────────
  testWidgets('a pending silent poll keeps resume enabled while paused', (
    tester,
  ) async {
    final ble = _FakeBle();
    final c = _controller(ble);

    ble.emitConnection(true);
    await tester.pump();
    c.phase = AppPhase.ready;

    await c.startRecord();
    await tester.pump();
    await c.pauseRecord();
    await tester.pump();
    expect(c.recordingPaused, isTrue);
    var snap = MenuBarSnapshot.fromController(c);
    expect(snap.canResume, isTrue);
    expect(snap.canStop, isTrue);

    final infoWritesBeforePoll = ble.infoWrites;
    final lostWrite = Completer<void>();
    ble.hangDeviceInfo = lostWrite;
    await tester.pump(const Duration(seconds: 15));

    expect(
      ble.infoWrites,
      infoWritesBeforePoll + 1,
      reason: 'the poll fired while paused',
    );
    expect(c.phase, AppPhase.ready);
    snap = MenuBarSnapshot.fromController(c);
    expect(
      snap.canResume,
      isTrue,
      reason: '继续 must stay clickable while the poll write is pending',
    );
    expect(
      snap.canStop,
      isTrue,
      reason: '结束录音 must stay clickable while the poll write is pending',
    );

    // `resumeRecord` used to hit the `blocksRecordingControl` guard
    // (recorder_controller.dart:2174) and return 「设备正忙，请稍后再试」
    // without writing a single start frame.
    final startBefore = ble.startWrites;
    unawaited(c.resumeRecord());
    await _pumpUntil(tester, () => ble.startWrites > startBefore);
    await tester.pump();

    expect(
      ble.startWrites,
      startBefore + 1,
      reason: 'resumeRecord must write 0x18/0x82 01 during the poll window',
    );
    expect(
      c.errorMessage ?? '',
      isNot(contains('设备正忙')),
      reason: 'the resume guard must not fire for a silent poll',
    );
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);

    lostWrite.complete();
    await tester.pump();
    expect(c.phase, AppPhase.ready);
    expect(MenuBarSnapshot.fromController(c).canStop, isTrue);
  });

  // ── busy-poll-hang-latches-busy-forever ────────────────────────────────
  testWidgets(
    'an unanswered battery poll never latches the interactive busy phase',
    (tester) async {
      final ble = _FakeBle();
      final c = _controller(ble);

      ble.emitConnection(true);
      await tester.pump();
      c.phase = AppPhase.ready;

      // This write is never completed: a permanently lost device_info reply.
      ble.hangDeviceInfo = Completer<void>();

      await tester.pump(const Duration(seconds: 15));
      expect(ble.infoWrites, 1, reason: 'the first poll tick wrote');
      expect(
        c.phase,
        AppPhase.ready,
        reason: 'the silent poll must not latch phase=busy',
      );
      expect(c.blocksRecordingControl, isFalse);
      var snap = MenuBarSnapshot.fromController(c);
      expect(snap.busy, isFalse);
      expect(snap.canStart, isTrue);
      expect(snap.canDisconnect, isTrue);

      // Two more ticks. `_startBatteryPoll` skips a tick when
      // `phase == AppPhase.busy` (`recorder_controller.dart:2022`); if the
      // poll owned that busy, the poll could never recover on its own.
      await tester.pump(const Duration(seconds: 30));
      expect(
        c.phase,
        AppPhase.ready,
        reason: 'the :2022 guard must never see a busy it set for itself',
      );
      expect(c.blocksRecordingControl, isFalse);
      snap = MenuBarSnapshot.fromController(c);
      expect(snap.busy, isFalse);
      expect(snap.canStart, isTrue);
      expect(snap.canDisconnect, isTrue);
    },
  );

  // ── busy-overlap-poll-clears-user-busy-early ───────────────────────────
  test(
    'a finishing silent poll cannot clear another command\'s busy',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      c
        ..connected = true
        ..phase = AppPhase.ready;

      final gateSilent = Completer<void>();
      final gateUser = Completer<void>();
      ble.hangDeviceInfo = gateSilent;
      ble.hangSyncTime = gateUser;

      // Both writes are started from the same event-loop turn; both are
      // expected to own busy until *their own* write returns.
      unawaited(c.refreshInfo(silent: true));
      unawaited(c.syncTime());
      await _settle();

      expect(ble.infoWrites, 1);
      expect(
        c.phase,
        AppPhase.busy,
        reason: 'the user syncTime command is in flight',
      );
      expect(MenuBarSnapshot.fromController(c).busy, isTrue);

      expect(
        c.busyKind,
        BusyKind.syncing,
        reason: 'a pending syncTime names the operation instead of a save',
      );
      var syncing = MenuBarSnapshot.fromController(c);
      expect(syncing.stateLabel, '正在同步…');
      expect(syncing.status, isNull);
      expect(syncing.canStart, isFalse);

      // Only the silent poll completes; the user command still hangs.
      gateSilent.complete();
      await _settle();

      expect(
        c.phase,
        AppPhase.busy,
        reason:
            'a silent poll completing first must not release the busy '
            'owned by syncTime (recorder_controller.dart:2001)',
      );
      expect(
        MenuBarSnapshot.fromController(c).busy,
        isTrue,
        reason: 'the menu must stay busy while the user command is pending',
      );
      expect(
        MenuBarSnapshot.fromController(c).canStart,
        isFalse,
        reason: '开始录音 must stay disabled while the user command is pending',
      );
      expect(
        ble.syncTimeWrites,
        1,
        reason: 'the user command reaches the wire after the silent write',
      );

      gateUser.complete();
      await _settle();
      expect(c.phase, AppPhase.ready);
      expect(c.busyKind, isNull);
      expect(MenuBarSnapshot.fromController(c).busy, isFalse);
      expect(MenuBarSnapshot.fromController(c).stateLabel, '已连接');
      expect(MenuBarSnapshot.fromController(c).status, isNull);
      expect(MenuBarSnapshot.fromController(c).canStart, isTrue);
    },
  );

  // ── interactive writes are bounded and never poison the wire ───────────
  testWidgets('a hung start write times out, disconnects, and frees the wire', (
    tester,
  ) async {
    final ble = _FakeBle();
    final c = _controller(ble);
    ble.emitConnection(true);
    await tester.pump();
    c.phase = AppPhase.ready;

    final gate = Completer<void>();
    ble.hangStartRecord = gate;
    final start = c.startRecord();
    await _pumpUntil(tester, () => ble.startWrites > 0);
    expect(ble.startWrites, 1, reason: 'the start write reached the wire');

    // The platform write never completes; the controller must abandon it at
    // the 5 s wire timeout instead of waiting forever.
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    await start.timeout(const Duration(seconds: 2));

    expect(ble.connectedFlag, isFalse, reason: 'timeout tears the link down');
    expect(c.connected, isFalse);
    expect(c.errorMessage ?? '', contains('设备无响应'));
    expect(c.phase, isNot(AppPhase.busy));

    // The queue is released: a later command fails fast as disconnected
    // instead of waiting behind the abandoned write.
    final syncBefore = ble.syncTimeWrites;
    await c.syncTime().timeout(const Duration(seconds: 1));
    expect(ble.syncTimeWrites, syncBefore);
    expect(c.errorMessage, '未连接');
  });

  testWidgets('a hung stop write times out, disconnects, and frees the wire', (
    tester,
  ) async {
    final ble = _FakeBle();
    final c = _controller(ble);
    ble.emitConnection(true);
    await tester.pump();
    c.phase = AppPhase.ready;
    await c.startRecord();
    await tester.pump();
    expect(c.recording, isTrue);

    final gate = Completer<void>();
    ble.hangStopRecord = gate;
    final stop = c.stopRecord();
    await _pumpUntil(tester, () => ble.stopWrites > 0);
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    await stop.timeout(const Duration(seconds: 2));

    expect(ble.connectedFlag, isFalse);
    expect(c.connected, isFalse);
    expect(c.errorMessage ?? '', contains('设备无响应'));
  });

  testWidgets(
    'a hung delete write times out and reports an unconfirmed delete',
    (tester) async {
      final ble = _FakeBle();
      final c = _controller(ble);
      c
        ..connected = true
        ..phase = AppPhase.ready;

      final gate = Completer<void>();
      ble.hangDelete = gate;
      final delete = c.deleteDeviceFileConfirmed(42);
      await _pumpUntil(tester, () => ble.deleteWrites > 0);
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      final outcome = await delete.timeout(const Duration(seconds: 2));

      expect(outcome.deleted, isFalse);
      expect(outcome.failure, DeviceDeleteFailure.disconnected);
      expect(ble.connectedFlag, isFalse);
      expect(c.connected, isFalse);
    },
  );

  testWidgets(
    'a hung inventory write times out, disconnects, and frees the wire',
    (tester) async {
      final ble = _FakeBle();
      final c = _controller(ble);
      ble.emitConnection(true);
      await tester.pump();
      c.phase = AppPhase.ready;

      final gate = Completer<void>();
      ble.hangList = gate;
      final list = c.listFiles();
      await _pumpUntil(tester, () => ble.listWrites > 0);
      expect(
        ble.listWrites,
        1,
        reason: 'the inventory request reached the wire',
      );

      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      await list.timeout(const Duration(seconds: 2));

      expect(ble.connectedFlag, isFalse, reason: 'timeout tears the link down');
      expect(c.connected, isFalse);
      expect(c.errorMessage ?? '', contains('设备无响应'));

      // The wire is released: a later command fails fast as disconnected.
      final syncBefore = ble.syncTimeWrites;
      await c.syncTime().timeout(const Duration(seconds: 1));
      expect(ble.syncTimeWrites, syncBefore);
      expect(c.errorMessage, '未连接');
    },
  );

  testWidgets(
    'a hung ECDH key notify times out, disconnects, and frees the wire',
    (tester) async {
      final ble = _FakeBle();
      final c = _controller(ble);
      ble.emitConnection(true);
      await tester.pump();
      c
        ..phase = AppPhase.ready
        ..encryptReady = false;

      final gate = Completer<void>();
      ble.hangEncryptNotify = gate;
      final session = c.establishEncryptSession();
      await _pumpUntil(tester, () => ble.encryptNotifyWrites > 0);
      expect(
        ble.encryptNotifyWrites,
        1,
        reason: 'the ECDH public-key notify reached the wire',
      );

      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      final ok = await session.timeout(const Duration(seconds: 2));

      expect(ok, isFalse);
      expect(ble.connectedFlag, isFalse);
      expect(c.connected, isFalse);
      expect(c.errorMessage ?? '', contains('设备准备超时'));

      final syncBefore = ble.syncTimeWrites;
      await c.syncTime().timeout(const Duration(seconds: 1));
      expect(ble.syncTimeWrites, syncBefore);
      expect(c.errorMessage, '未连接');
    },
  );

  test(
    'a silent poll is dropped while an interactive write is in flight',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      c
        ..connected = true
        ..phase = AppPhase.ready;

      final gate = Completer<void>();
      ble.hangSyncTime = gate;
      final sync = c.syncTime();
      await _settle();
      expect(ble.syncTimeWrites, 1);

      // `_sendSilent` must not queue behind (or interleave with) the user
      // command. The poll is simply skipped; the next 15 s tick retries.
      await c.refreshInfo(silent: true);
      expect(ble.infoWrites, 0);

      gate.complete();
      await sync.timeout(const Duration(seconds: 1));
    },
  );

  test(
    'an unmapped ECDH failure is one safe sentence, not the exception',
    () async {
      final ble = _FakeBle();
      final c = _controller(ble);
      c
        ..connected = true
        ..phase = AppPhase.ready
        ..encryptReady = false;
      ble.encryptNotifyError = StateError('Bad state: key exchange failed');

      final ok = await c.establishEncryptSession().timeout(
        const Duration(seconds: 1),
      );

      expect(ok, isFalse);
      expect(c.encryptReady, isFalse);
      expect(c.errorMessage, '设备通信中断，请重新连接');
      expect(c.errorMessage, isNot(contains('Bad state')));
      expect(c.errorMessage, isNot(contains('key exchange failed')));
      expect(
        c.statusMessage,
        isNull,
        reason: 'the optimistic 「正在准备设备…」 label must not outlive the failure',
      );
      expect(c.phase, AppPhase.ready);
    },
  );

  // ── busy wording is fixed on failure/timeout ────────────────────────────
  testWidgets(
    'a timed-out syncTime ends on the fixed copy, never the exception',
    (tester) async {
      final ble = _FakeBle();
      final c = _controller(ble);
      ble.emitConnection(true);
      await tester.pump();
      c.phase = AppPhase.ready;

      final gate = Completer<void>();
      ble.hangSyncTime = gate;
      final sync = c.syncTime();
      await _pumpUntil(tester, () => ble.syncTimeWrites > 0);

      // The operation is named while the write is pending.
      expect(c.busyKind, BusyKind.syncing);
      expect(MenuBarSnapshot.fromController(c).stateLabel, '正在同步…');

      // The platform write never completes; the 2 s interactive deadline
      // abandons it and tears the link down.
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      await sync.timeout(const Duration(seconds: 2));

      expect(c.connected, isFalse);
      expect(c.errorMessage, '设备无响应，请重新连接');
      expect(c.busyKind, isNull);

      final snap = MenuBarSnapshot.fromController(c);
      expect(snap.busy, isFalse);
      expect(snap.stateLabel, '未连接');
      expect(snap.status, isNull);
      // The error row is the controller's fixed text; no exception class or
      // payload from the wire leaks into any label.
      expect(snap.error, '设备无响应，请重新连接');
      final text = '${snap.stateLabel} ${snap.status} ${snap.error}';
      expect(text, isNot(contains('TimeoutException')));
      expect(text, isNot(contains('BLE write timed out')));
    },
  );
}

// ── controller / timing helpers ────────────────────────────────────────────

RecorderController _controller(_FakeBle ble) {
  final controller = RecorderController(
    loadPersistedState: false,
    ble: ble,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
  )..encryptReady = true;
  // Registered inside the test body, so it runs before flutter_test's
  // post-test timer invariant check (tearDowns are LIFO).
  addTearDown(controller.dispose);
  return controller;
}

/// Pumps fake time in small steps until [done] holds. Every step also drains
/// the microtask queue, so a write that waits for a lock/timeout settles
/// without a real wait.
Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() done, {
  Duration step = const Duration(milliseconds: 250),
  Duration limit = const Duration(seconds: 30),
}) async {
  var elapsed = Duration.zero;
  while (!done() && elapsed < limit) {
    await tester.pump(step);
    elapsed += step;
  }
}

/// One real event-loop turn for the plain `test` cases (microtasks only).
Future<void> _settle() => Future<void>.delayed(Duration.zero);

// ── fake BLE ───────────────────────────────────────────────────────────────

/// Minimal `BleService` stand-in: records writes, answers the start probe,
/// and can hold a specific write open for as long as the test needs.
class _FakeBle extends FakeBleServiceBase {
  final List<List<int>> writes = <List<int>>[];

  /// `false` answers `getDeviceInfo` with "not recording"; `null` never
  /// answers (the start probe then times out instead of hanging the test).
  bool? deviceInfoRecording = false;

  /// When set, the next `getDeviceInfo` write stays pending until completed.
  Completer<void>? hangDeviceInfo;

  /// When set, the next `syncTime` write stays pending until completed.
  Completer<void>? hangSyncTime;

  /// When set, the next start / stop / delete write stays pending until
  /// completed. Used to prove the 5 s wire timeout and link teardown.
  Completer<void>? hangStartRecord;
  Completer<void>? hangStopRecord;
  Completer<void>? hangDelete;

  /// When set, the next ECDH key-notify (`2E/01`) write throws it. Lets a test
  /// inject an exception shape the mapper must not leak to the user.
  Object? encryptNotifyError;

  /// When set, the next inventory (`1B/0E`) or ECDH key-notify (`2E/01`)
  /// write stays pending. Both share `_writeWire` with the commands above.
  Completer<void>? hangList;
  Completer<void>? hangEncryptNotify;

  int _rxSeq = 0;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  int get rxSeq => _rxSeq;

  int get infoWrites => writes.where(_isDeviceInfo).length;
  int get startWrites => writes.where(_isStartRecord).length;
  int get stopWrites => writes.where(_isStopRecord).length;
  int get deleteWrites => writes.where(_isDelete).length;
  int get listWrites => writes.where(_isList).length;
  int get encryptNotifyWrites => writes.where(_isEncryptNotify).length;
  int get syncTimeWrites => writes.where(_isSyncTime).length;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));

    if (_isDeviceInfo(frame)) {
      final gate = hangDeviceInfo;
      if (gate != null) {
        hangDeviceInfo = null;
        await gate.future;
        return;
      }
      final recording = deviceInfoRecording;
      if (recording != null) {
        packetController.add(_deviceInfoPacket(recording));
      }
      return;
    }

    if (_isSyncTime(frame)) {
      final gate = hangSyncTime;
      if (gate != null) {
        hangSyncTime = null;
        await gate.future;
      }
      return;
    }

    if (_isStartRecord(frame)) {
      final gate = hangStartRecord;
      if (gate != null) {
        hangStartRecord = null;
        await gate.future;
      }
      return;
    }

    if (_isStopRecord(frame)) {
      final gate = hangStopRecord;
      if (gate != null) {
        hangStopRecord = null;
        await gate.future;
      }
      return;
    }

    if (_isDelete(frame)) {
      final gate = hangDelete;
      if (gate != null) {
        hangDelete = null;
        await gate.future;
      }
      return;
    }

    if (_isList(frame)) {
      final gate = hangList;
      if (gate != null) {
        hangList = null;
        await gate.future;
      }
      return;
    }

    if (_isEncryptNotify(frame)) {
      final failure = encryptNotifyError;
      if (failure != null) {
        encryptNotifyError = null;
        throw failure;
      }
      final gate = hangEncryptNotify;
      if (gate != null) {
        hangEncryptNotify = null;
        await gate.future;
      }
      return;
    }

    // 1B/0E list requests are recorded but never answered: their run is
    // allowed to time out in fake time, and no assertion here reads `files`.
  }

  @override
  Future<void> disconnect() async {
    connectedFlag = false;
    if (!connectionController.isClosed) connectionController.add(false);
  }

  /// 66-byte device_info frame with a fresh `rxSeq`, so the start probe can
  /// accept it as an answer (`recorder_controller.dart:4638-4648`).
  DecodedPacket _deviceInfoPacket(bool recording) {
    final raw = Uint8List(66);
    raw[9] = 0; // connectStatus
    raw[10] = 8; // battery bucket
    raw[11] = 1; // charging
    raw[59] = recording ? 1 : 0;
    _rxSeq++;
    return DecodedPacket(
      raw: raw,
      statusByte: 1,
      cmdType: 0x01,
      cmdId: 0x01,
      payload: Uint8List(0),
      rxSeq: _rxSeq,
    );
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}

// Frame layout: 5-byte txMagic, then cmdType(5), cmdId(6), len(7-8), payload(9).
bool _isDeviceInfo(List<int> f) => f.length > 6 && f[5] == 0x01 && f[6] == 0x01;

bool _isSyncTime(List<int> f) => f.length > 6 && f[5] == 0x01 && f[6] == 0xA6;

bool _isStartRecord(List<int> f) =>
    f.length > 9 && f[5] == 0x18 && f[6] == 0x82 && f[9] == 0x01;

bool _isStopRecord(List<int> f) =>
    f.length > 9 && f[5] == 0x18 && f[6] == 0x82 && f[9] == 0x00;

bool _isDelete(List<int> f) => f.length > 6 && f[5] == 0x1A && f[6] == 0x10;

bool _isList(List<int> f) => f.length > 6 && f[5] == 0x1B && f[6] == 0x0E;

bool _isEncryptNotify(List<int> f) =>
    f.length > 6 && f[5] == 0x2E && f[6] == 0x01;
