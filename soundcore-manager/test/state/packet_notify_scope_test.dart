// What `_onPacket` may notify.
//
// Live transport frames (file head, 160-B slices, slice marks, the 1A/0A done)
// carry no state a watcher renders: `RealtimeStream` publishes their meaning
// through the controller's 150 ms leading + trailing pipeline, and BLE
// downloads report through the pull's own throttled progress callback. A
// per-packet `notifyListeners()` for those frames runs at ~50 Hz and rebuilds
// every `context.watch` subtree, including the device tab's on-disk
// `unexportedFiles` scan.
//
// These tests feed frames through the controller's real BLE packet
// subscription — never by calling a handler directly — on the `testWidgets`
// fake clock, so timer behaviour is deterministic:
//
//   * a 50-slice burst notifies zero times;
//   * the same burst with live progress updates stays inside one 150 ms window
//     (one leading notify, one trailing notify, nothing dropped);
//   * battery / bind-ACK / file-list / delete-ACK edges still notify
//     immediately;
//   * a frame no branch recognises notifies nobody.
//
// Only a state-carrying frame may rebuild watchers; a transport frame must not.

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
import '../support/notification_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installNotificationIsolation();
  });
  tearDown(clearNotificationIsolation);

  late Directory stateDir;

  setUpAll(() async {
    stateDir = await Directory.systemTemp.createTemp('anker_packet_notify_');
    AppSettingsStore.debugFileOverride = File(
      '${stateDir.path}/app_settings.json',
    );
    // A bind ACK persists the device snapshot; keep it off the real support
    // directory.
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

  /// A normal live progress state. `path` stays null on purpose: a real path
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

  /// just_audio emits its initial player/position events on the first
  /// fake-clock pump and each one notifies the controller. A zero-duration
  /// pump drains those before the counting listener is installed.
  Future<void> drainPlayerSetup(WidgetTester tester) => tester.pump();

  testWidgets(
    'a burst of realtime transport frames does not notify per packet',
    (tester) async {
      var now = baseTime;
      final ble = _FakeBle();
      final c = _QuietController(clock: () => now, ble: ble);
      addTearDown(c.dispose);
      await drainPlayerSetup(tester);
      var notifies = 0;
      c.addListener(() => notifies++);

      // 50 slices = 1 s of 20 ms device audio, delivered back-to-back as BLE
      // notifications. None of them changes state a page renders.
      for (var i = 0; i < 50; i++) {
        ble.emitRealtimeSlice();
      }
      await tester.pump();
      expect(
        notifies,
        0,
        reason:
            'a live slice is published through the realtime throttle, not by '
            'one global notify per 160 B packet',
      );

      // A real state edge must still reach watchers at once, even right after
      // the burst: the stop frame drives the status pill and the menu bar.
      final beforeStatus = notifies;
      ble.emitStopStatus(seconds: 3);
      await tester.pump();
      expect(
        notifies,
        greaterThan(beforeStatus),
        reason: 'a 0x18/0x82 status edge can never wait for a window',
      );
      expect(c.statusMessage, '已停止录音（3s）');
    },
  );

  testWidgets(
    'a live progress burst on the same path stays inside the 150 ms window',
    (tester) async {
      var now = baseTime;
      final ble = _FakeBle();
      final c = _QuietController(clock: () => now, ble: ble);
      addTearDown(c.dispose);
      await drainPlayerSetup(tester);
      var notifies = 0;
      c.addListener(() => notifies++);

      // 50 slices, 3 ms apart: the transport path must add nothing, and the
      // progress-only updates coalesce into one leading + one trailing notify.
      for (var i = 0; i < 50; i++) {
        ble.emitRealtimeSlice();
        c.handleRealtimeStateForTesting(progress(160 * (i + 1)));
        if (i < 49) {
          now = now.add(const Duration(milliseconds: 3));
          await tester.pump(const Duration(milliseconds: 3));
        }
      }

      expect(
        notifies,
        1,
        reason:
            'only the leading progress edge may notify; the slices themselves '
            'must not add a notify',
      );
      expect(
        c.debugRealtimeNotifyTimerPending,
        isTrue,
        reason: 'the coalesced progress update still needs a trailing notify',
      );
      expect(c.realtimeState.bytesReceived, 8000);

      await tester.pump(const Duration(milliseconds: 3));
      expect(
        notifies,
        2,
        reason: 'the window end publishes the latest bytes exactly once',
      );
      expect(c.debugRealtimeNotifyTimerPending, isFalse);

      await tester.pump(const Duration(milliseconds: 300));
      expect(notifies, 2, reason: 'no timer may survive after the window');
    },
  );

  testWidgets('battery, bind and delete-ack edges still notify immediately', (
    tester,
  ) async {
    var now = baseTime;
    final ble = _FakeBle();
    final c = _QuietController(clock: () => now, ble: ble);
    addTearDown(c.dispose);
    await drainPlayerSetup(tester);
    // The device-info family answers only on a live, accepted link.
    c.connected = true;
    var notifies = 0;
    c.addListener(() => notifies++);

    ble.emitBattery(mic: 8, box: 4);
    await tester.pump();
    expect(
      notifies,
      greaterThan(0),
      reason: 'the battery buckets are user-visible: notify at once',
    );
    expect(c.info?.battery, isNotNull);

    final afterBattery = notifies;
    ble.emitBindAck();
    await tester.pump();
    expect(
      notifies,
      greaterThan(afterBattery),
      reason: 'a successful bind ACK flips `bound` and the device page',
    );
    expect(c.bound, isTrue);

    final afterBind = notifies;
    ble.emitDeleteAckFailure();
    await tester.pump();
    expect(
      notifies,
      greaterThan(afterBind),
      reason: 'a delete failure must surface its status line immediately',
    );
    expect(c.statusMessage, '删除失败');
  });

  testWidgets('file-list edges still notify and update the rows', (
    tester,
  ) async {
    final ble = _FakeBle()..connectedFlag = true;
    final c = _QuietController(clock: () => baseTime, ble: ble);
    addTearDown(c.dispose);
    await drainPlayerSetup(tester);
    // The listed file has no local copy. Keep the background pull that
    // "automatic transfer" would start 200 ms later out of this test: the
    // notify contract is what is measured here, not the transfer.
    c
      ..setAutoRealtime(false)
      ..connected = true;
    var notifies = 0;
    c.addListener(() => notifies++);

    // A generation-less `1A/0E` page has no run to finish, so the packet
    // handler is the only synchronous publish of `files`.
    ble.emitSingleFilePage(const [1783917061]);
    await tester.pump();
    expect(
      notifies,
      greaterThan(0),
      reason: 'a 1A/0E page changes `files` and must publish it at once',
    );
    expect(c.files.single.fileId, 1783917061);
    expect(c.statusMessage, '1 条录音');

    // A requested generation answers with `1B/0E`. The page updates the rows
    // and completes the run (which notifies on its own); the packet handler
    // must still publish the state the page it handled wrote.
    await c.listFiles();
    await tester.pump();
    final beforePage = notifies;
    ble.emitFileListPage(const [1783917062]);
    await tester.pump();
    expect(
      notifies,
      greaterThan(beforePage),
      reason: 'a 1B/0E page changes `files` and must publish it at once',
    );
    expect(c.files.single.fileId, 1783917062);
    expect(c.statusMessage, '1 条录音');
  });

  testWidgets('a frame no branch recognises notifies nobody', (tester) async {
    var now = baseTime;
    final ble = _FakeBle();
    final c = _QuietController(clock: () => now, ble: ble);
    addTearDown(c.dispose);
    await drainPlayerSetup(tester);
    var notifies = 0;
    c.addListener(() => notifies++);

    // 1A/02 is not handled by `_onPacket`, `RealtimeStream` or the Wi-Fi
    // service: it changes nothing, so it must not rebuild the UI either.
    ble.emitUnhandledFrame();
    await tester.pump();
    expect(
      notifies,
      0,
      reason: 'an empty notify is a full rebuild for no state change',
    );
  });
}

/// [RecorderController] without the storage refresh.
///
/// The production refresh stats every export asynchronously and then notifies;
/// here that notify would be indistinguishable from a packet notify.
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

  /// One 160-B encrypted Opus slice (1A/08) as the device sends it, with no
  /// `1A/07` head and no session, i.e. the exact shape that used to fall
  /// through every branch.
  void emitRealtimeSlice() {
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x08,
        payload: Uint8List(160),
      ),
    );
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

  /// 0x01/0x03 with the raw 0–9 mic/box buckets.
  void emitBattery({required int mic, required int box}) {
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x01,
        cmdId: 0x03,
        payload: Uint8List.fromList([mic, box]),
      ),
    );
  }

  /// 0x0B/0x87 success: the bind request was accepted.
  void emitBindAck() {
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x0B,
        cmdId: 0x87,
        payload: Uint8List(0),
      ),
    );
  }

  /// One generation-less `1A/0E` page: 2 B count + 8 B per entry
  /// (fileId, size). No end time and no current-transport trailer.
  void emitSingleFilePage(List<int> ids, {int size = 20}) {
    final data = ByteData(2 + ids.length * 8)
      ..setUint16(0, ids.length, Endian.little);
    for (var i = 0; i < ids.length; i++) {
      data.setUint32(2 + i * 8, ids[i], Endian.little);
      data.setUint32(6 + i * 8, size, Endian.little);
    }
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x0E,
        payload: data.buffer.asUint8List(),
      ),
    );
  }

  /// One `1B/0E` page of a requested list: 2 B count + 12 B per entry
  /// (fileId, endTime, size).
  void emitFileListPage(List<int> ids, {int size = 20}) {
    final data = ByteData(2 + ids.length * 12)
      ..setUint16(0, ids.length, Endian.little);
    for (var i = 0; i < ids.length; i++) {
      data.setUint32(2 + i * 12, ids[i], Endian.little);
      data.setUint32(6 + i * 12, ids[i] + 1, Endian.little);
      data.setUint32(10 + i * 12, size, Endian.little);
    }
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1B,
        cmdId: 0x0E,
        payload: data.buffer.asUint8List(),
      ),
    );
  }

  /// 0x1A/0x10 refusal: no list re-request is triggered, so the test only sees
  /// the status edge.
  void emitDeleteAckFailure() {
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 0,
        cmdType: 0x1A,
        cmdId: 0x10,
        payload: Uint8List(0),
      ),
    );
  }

  /// 1A/02 is not a command any RX path acts on.
  void emitUnhandledFrame() {
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x02,
        payload: Uint8List(0),
      ),
    );
  }

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connection.close();
  }
}
