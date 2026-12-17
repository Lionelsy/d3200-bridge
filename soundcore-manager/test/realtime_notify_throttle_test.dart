// Realtime `notifyListeners()` throttle.
//
// The live stream emits a `RealtimeStreamState` for every 160-B slice (~50 Hz)
// and every notify rebuilds all `context.watch` subtrees. The controller now
// coalesces *progress-only* updates to 150 ms (leading + trailing), while
// semantic edges still notify immediately:
//
//   * active / fileId / path / finalizeReason / sequenceGaps / resumedSession
//   * messageKey (every `实时接收 N KB` maps to one key)
//   * integritySuspect
//   * status frames (0x18/0x82) — not routed through the realtime throttle
//
// These tests pin that contract on the `testWidgets` fake clock: the injected
// `clock` drives `_now()` and `tester.pump` moves timers, so nothing here
// sleeps for real. The storage-refresh throttle is silenced through
// `_QuietController` so the notify counts belong to the realtime throttle alone; its own timer
// behaviour is covered by `storage_summary_test.dart`.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory stateDir;

  setUpAll(() async {
    stateDir = await Directory.systemTemp.createTemp('anker_realtime_notify_');
    AppSettingsStore.debugFileOverride = File(
      '${stateDir.path}/app_settings.json',
    );
    // `loadPersistedState: false` still kicks off the device snapshot load;
    // point it at the temp dir instead of the real support directory.
    DeviceStore.debugFileOverride = File('${stateDir.path}/bound_device.json');
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    DeviceStore.debugFileOverride = null;
    try {
      await stateDir.delete(recursive: true);
    } catch (_) {}
  });

  const fileId = 1783917051;
  final baseTime = DateTime.utc(2026, 11, 22, 12);

  /// A normal live progress state. `path` is deliberately null: a real path
  /// starts the export registration / WAV conversion side path, which is not
  /// what this file measures.
  RealtimeStreamState progress(int bytes) => RealtimeStreamState(
    active: true,
    fileId: fileId,
    bytesReceived: bytes,
    message:
        '${RealtimeStreamState.receivingMessagePrefix}'
        '${(bytes / 1024).toStringAsFixed(1)} KB',
  );

  /// A path-less progress state that is already inactive. Used by the status
  /// test so `_applyRecordStatus(0)` does not also finalize the realtime
  /// stream; the notify throttle treats both shapes identically.
  RealtimeStreamState idleProgress(int bytes) => RealtimeStreamState(
    fileId: fileId,
    bytesReceived: bytes,
    message:
        '${RealtimeStreamState.receivingMessagePrefix}'
        '${(bytes / 1024).toStringAsFixed(1)} KB',
  );

  /// just_audio emits its initial player/position events on the first
  /// fake-clock pump and each one calls `notifyListeners()` on the controller.
  /// A zero-duration pump drains those before the counting listener is
  /// installed, without moving the test clock; otherwise the assertions would
  /// count playback plumbing, not the realtime throttle.
  Future<void> drainPlayerSetup(WidgetTester tester) => tester.pump();

  testWidgets(
    'a dense progress burst (50 slices in 150 ms) notifies at the leading '
    'edge and once when the window ends, then goes quiet',
    (tester) async {
      var now = baseTime;
      final c = _QuietController(clock: () => now);
      addTearDown(c.dispose);
      await drainPlayerSetup(tester);
      var notifies = 0;
      c.addListener(() => notifies++);

      // 50 slices, 3 ms apart: 0 ms .. 147 ms of the fake clock. The first
      // update is outside the window (leading notify); every later update has
      // the same meaning and must be coalesced.
      for (var i = 0; i < 50; i++) {
        c.handleRealtimeStateForTesting(progress(160 * (i + 1)));
        if (i < 49) {
          now = now.add(const Duration(milliseconds: 3));
          await tester.pump(const Duration(milliseconds: 3));
        }
      }

      expect(
        notifies,
        1,
        reason: 'only the leading edge may notify during the burst',
      );
      expect(
        c.debugRealtimeNotifyTimerPending,
        isTrue,
        reason: 'the coalesced progress update still needs a trailing notify',
      );
      expect(
        c.realtimeState.bytesReceived,
        8000,
        reason: 'every slice updated the published state',
      );
      expect(
        c.realtimeState.message,
        '实时接收 7.8 KB',
        reason:
            'the progress text changed on every slice; messageKey must '
            'still collapse them into one trailing notify',
      );

      // The one trailing timer was armed at 3 ms with a 147 ms delay.
      await tester.pump(const Duration(milliseconds: 3));
      expect(
        notifies,
        2,
        reason: 'the window end publishes the latest bytes exactly once',
      );
      expect(c.realtimeState.bytesReceived, 8000);
      expect(c.debugRealtimeNotifyTimerPending, isFalse);

      await tester.pump(const Duration(milliseconds: 300));
      expect(
        notifies,
        2,
        reason: 'no timer may survive after the window ended',
      );
    },
  );

  testWidgets(
    'a semantic message change notifies immediately even when bytes grew in '
    'the same state',
    (tester) async {
      var now = baseTime;
      final c = _QuietController(clock: () => now);
      addTearDown(c.dispose);
      await drainPlayerSetup(tester);
      var notifies = 0;
      c.addListener(() => notifies++);

      c.handleRealtimeStateForTesting(progress(160));
      expect(notifies, 1, reason: 'leading progress notify');

      now = now.add(const Duration(milliseconds: 10));
      c.handleRealtimeStateForTesting(progress(320));
      expect(notifies, 1, reason: 'pure progress inside the window is merged');
      expect(c.debugRealtimeNotifyTimerPending, isTrue);

      // Both the message and the byte counter change. The messageKey logic
      // must treat this as a semantic edge even though bytes are moving; the
      // "progress text changes every slice is not an edge" half is pinned by
      // the dense burst test above.
      now = now.add(const Duration(milliseconds: 10));
      c.handleRealtimeStateForTesting(
        RealtimeStreamState(
          active: true,
          fileId: fileId,
          bytesReceived: 480,
          message: '已暂停接收',
        ),
      );
      expect(
        notifies,
        2,
        reason: 'messageKey changed: notify now, not after 150 ms',
      );
      expect(c.realtimeState.message, '已暂停接收');
      expect(c.realtimeState.bytesReceived, 480);
      expect(
        c.debugRealtimeNotifyTimerPending,
        isFalse,
        reason: 'the immediate edge supersedes the pending trailing notify',
      );

      await tester.pump(const Duration(milliseconds: 300));
      expect(
        notifies,
        2,
        reason: 'the cancelled trailing timer must not publish a late state',
      );
    },
  );

  testWidgets(
    'an integritySuspect flip notifies immediately without waiting for the '
    'window',
    (tester) async {
      var now = baseTime;
      final c = _QuietController(clock: () => now);
      addTearDown(c.dispose);
      await drainPlayerSetup(tester);
      var notifies = 0;
      c.addListener(() => notifies++);

      c.handleRealtimeStateForTesting(progress(160));
      expect(notifies, 1);

      now = now.add(const Duration(milliseconds: 10));
      c.handleRealtimeStateForTesting(progress(320));
      expect(notifies, 1);
      expect(c.debugRealtimeNotifyTimerPending, isTrue);

      // Same bytes and same progress message; only the integrity flag flips.
      now = now.add(const Duration(milliseconds: 10));
      c.handleRealtimeStateForTesting(
        progress(320).copyWith(integritySuspect: true),
      );
      expect(
        notifies,
        2,
        reason: 'integritySuspect is a state edge, not progress',
      );
      expect(c.realtimeState.integritySuspect, isTrue);
      expect(c.debugRealtimeNotifyTimerPending, isFalse);

      await tester.pump(const Duration(milliseconds: 300));
      expect(notifies, 2);
    },
  );

  testWidgets(
    'a finalize state still notifies immediately and cancels the pending '
    'progress notify',
    (tester) async {
      var now = baseTime;
      final c = _QuietController(clock: () => now);
      // No background transfer timer can fire during the 300 ms verification
      // window below.
      c.autoRealtime = false;
      addTearDown(c.dispose);
      await drainPlayerSetup(tester);
      var notifies = 0;
      c.addListener(() => notifies++);

      c.handleRealtimeStateForTesting(progress(160));
      expect(notifies, 1);

      now = now.add(const Duration(milliseconds: 10));
      c.handleRealtimeStateForTesting(progress(320));
      expect(notifies, 1);
      expect(c.debugRealtimeNotifyTimerPending, isTrue);

      now = now.add(const Duration(milliseconds: 10));
      c.handleRealtimeStateForTesting(
        const RealtimeStreamState(
          active: false,
          fileId: fileId,
          bytesReceived: 320,
          message: '实时文件已保存',
          finalizeReason: 'stop',
        ),
      );
      expect(
        notifies,
        2,
        reason: 'active -> inactive + finalize must never wait 150 ms',
      );
      expect(c.realtimeState.active, isFalse);
      expect(c.realtimeState.finalizeReason, 'stop');
      expect(
        c.debugRealtimeNotifyTimerPending,
        isFalse,
        reason: 'the finalize notify already carries the latest state',
      );

      await tester.pump(const Duration(milliseconds: 300));
      expect(
        notifies,
        2,
        reason: 'the cancelled trailing timer must not add a finalize echo',
      );
    },
  );

  testWidgets(
    'a 0x18/0x82 status-0 frame notifies immediately while a realtime '
    'trailing notify is pending',
    (tester) async {
      var now = baseTime;
      final ble = _FakeBle();
      final c = _QuietController(clock: () => now, ble: ble);
      addTearDown(c.dispose);
      await drainPlayerSetup(tester);
      var notifies = 0;
      c.addListener(() => notifies++);

      c.handleRealtimeStateForTesting(idleProgress(160));
      expect(notifies, 1, reason: 'leading realtime notify');

      now = now.add(const Duration(milliseconds: 10));
      c.handleRealtimeStateForTesting(idleProgress(320));
      expect(notifies, 1);
      expect(c.debugRealtimeNotifyTimerPending, isTrue);

      // Firmware 04.92 stop shape with a 3 s duration. `recording` is false
      // and the wire status is still 0, so this exercises the duplicate-stop
      // branch: it must publish the stop status synchronously.
      final beforeStatus = notifies;
      ble.emitStopStatus(seconds: 3);
      await tester.pump();
      expect(
        notifies,
        greaterThan(beforeStatus),
        reason: 'a status frame notifies at once, never after 150 ms',
      );
      expect(c.statusMessage, '已停止录音（3s）');
      expect(
        c.debugRealtimeNotifyTimerPending,
        isTrue,
        reason: 'the status path does not own the realtime progress tail',
      );

      // The status path does not own the realtime tail; the tail still fires
      // once for the progress state it coalesced.
      final afterStatus = notifies;
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        notifies,
        afterStatus + 1,
        reason: 'the pending progress tail still fires exactly once',
      );
      expect(c.debugRealtimeNotifyTimerPending, isFalse);
    },
  );

  testWidgets(
    'dispose cancels a pending trailing notify and never publishes after '
    'dispose',
    (tester) async {
      var now = baseTime;
      final c = _QuietController(clock: () => now);
      var disposed = false;
      addTearDown(() {
        if (!disposed) c.dispose();
      });
      await drainPlayerSetup(tester);
      var notifies = 0;
      c.addListener(() => notifies++);

      c.handleRealtimeStateForTesting(progress(160));
      expect(notifies, 1);

      now = now.add(const Duration(milliseconds: 10));
      c.handleRealtimeStateForTesting(progress(320));
      expect(notifies, 1);
      expect(c.debugRealtimeNotifyTimerPending, isTrue);

      c.dispose();
      disposed = true;
      expect(
        c.debugRealtimeNotifyTimerPending,
        isFalse,
        reason: 'dispose must cancel the tail timer, not just ignore it',
      );

      final notifiesAtDispose = notifies;
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        notifies,
        notifiesAtDispose,
        reason: 'a disposed controller must not notify from a late timer',
      );
    },
  );

  testWidgets('a backwards clock clamps the trailing delay to one interval', (
    tester,
  ) async {
    var now = baseTime;
    final c = _QuietController(clock: () => now);
    addTearDown(c.dispose);
    await drainPlayerSetup(tester);
    var notifies = 0;
    c.addListener(() => notifies++);

    c.handleRealtimeStateForTesting(progress(160));
    expect(notifies, 1);

    // `_now` jumps one hour back. A naive `interval - (now - last)` would
    // stretch the timer to an hour; the controller clamps it to 150 ms.
    now = baseTime.subtract(const Duration(hours: 1));
    c.handleRealtimeStateForTesting(progress(320));
    expect(notifies, 1);
    expect(c.debugRealtimeNotifyTimerPending, isTrue);

    await tester.pump(const Duration(milliseconds: 140));
    expect(
      notifies,
      1,
      reason: 'the clamped tail still waits out the interval',
    );
    await tester.pump(const Duration(milliseconds: 20));
    expect(
      notifies,
      2,
      reason: 'a clock rollback must not postpone progress by an hour',
    );
    expect(c.debugRealtimeNotifyTimerPending, isFalse);
  });

  testWidgets('a link drop cancels a pending trailing notify', (tester) async {
    var now = baseTime;
    final ble = _FakeBle();
    final c = _QuietController(clock: () => now, ble: ble);
    c.autoRealtime = false;
    addTearDown(c.dispose);
    await drainPlayerSetup(tester);
    c.addListener(() {});

    c.handleRealtimeStateForTesting(idleProgress(160));
    now = now.add(const Duration(milliseconds: 10));
    c.handleRealtimeStateForTesting(idleProgress(320));
    expect(c.debugRealtimeNotifyTimerPending, isTrue);

    ble.emitConnection(false);
    await tester.pump();
    expect(c.connected, isFalse);
    expect(
      c.debugRealtimeNotifyTimerPending,
      isFalse,
      reason: 'the disconnect handler resets the throttle and its timer',
    );

    // Also covers the unawaited realtime.stop()/stopPlayback() follow-ups
    // so the test does not leave fake timers behind.
    await tester.pump(const Duration(milliseconds: 300));
    expect(c.debugRealtimeNotifyTimerPending, isFalse);
  });

  test('messageKey collapses every progress text and keeps other texts', () {
    const short = RealtimeStreamState(message: '实时接收 1.0 KB');
    const long = RealtimeStreamState(message: '实时接收 12.3 KB');
    expect(short.messageKey, RealtimeStreamState.progressMessageKey);
    expect(long.messageKey, RealtimeStreamState.progressMessageKey);
    expect(short.messageKey, long.messageKey);

    for (final text in const ['实时文件已保存', '已暂停接收', '实时文件不完整', '']) {
      expect(
        RealtimeStreamState(message: text).messageKey,
        text,
        reason: 'only 实时接收 N KB progress text is collapsed',
      );
    }
  });
}

/// [RecorderController] without the storage refresh.
///
/// The production refresh stats every export asynchronously and then notifies;
/// here that notify would be indistinguishable from a realtime-throttle notify, and its own
/// timer is already covered by `storage_summary_test.dart`.
class _QuietController extends RecorderController {
  _QuietController({required DateTime Function() clock, super.ble})
    : super(loadPersistedState: false, clock: clock);

  @override
  Future<void> refreshLocalStorageUsage() async {}
}

/// Minimal [BleService] stand-in: injects decoded packets and link events.
class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  bool connectedFlag = false;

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
  bool get isConnecting => false;

  @override
  Future<void> writeCommand(List<int> frame) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> disconnect() async {
    connectedFlag = false;
  }

  void emitConnection(bool up) {
    connectedFlag = up;
    if (!_connection.isClosed) _connection.add(up);
  }

  /// Firmware 04.92 stop shape: `00 01 <duration u32 LE> 00 00 00 00`.
  void emitStopStatus({required int seconds}) {
    final payload = Uint8List(10)
      ..[0] = 0
      ..[1] = 1
      ..setRange(2, 6, u32Le(seconds))
      ..fillRange(6, 10, 0);
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x18,
        cmdId: 0x82,
        payload: payload,
      ),
    );
  }

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connection.close();
  }
}
