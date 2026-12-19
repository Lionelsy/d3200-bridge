// Wi-Fi export progress notification shape.
//
// `WifiExportService` emits one `ExportProgress` per WebSocket slice while a
// file transfers (~50 Hz). The controller used to republish every event with a
// global `notifyListeners()`, so a transfer rebuilt every `context.watch`
// subtree 50 times a second. Only the byte counters are progress; every phase,
// file, message, credential, saved-path or error change is an edge and must
// reach watchers at once — a cancel or a phase switch may never wait for a
// window. Progress-only updates coalesce with the same 150 ms leading +
// trailing shape as the live stream, so the last tick is never dropped.
//
// The fake clock is injected, so the window is deterministic and nothing here
// sleeps.

import 'dart:async';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final baseTime = DateTime.utc(2026, 11, 22, 12);

  /// One mid-transfer, byte-only progress event for a single 8000 B file.
  ExportProgress progress(int bytes) => ExportProgress(
    phase: ExportPhase.transferring,
    currentFileId: 1,
    totalFiles: 1,
    bytesExpected: 8000,
    bytesReceived: bytes,
  );

  /// The controller's own initial player events notify on the first
  /// fake-clock pump; drain them before installing the counting listener.
  Future<void> drainPlayerSetup(WidgetTester tester) => tester.pump();

  _Harness harness({
    required DateTime Function() clock,
    required _FakeWifi wifi,
  }) => _Harness(clock: clock, wifi: wifi);

  testWidgets(
    'byte-only progress is coalesced to one leading and one trailing notify',
    (tester) async {
      var now = baseTime;
      final wifi = _FakeWifi();
      final h = harness(clock: () => now, wifi: wifi);
      final c = h.controller;
      addTearDown(h.dispose);
      await drainPlayerSetup(tester);
      var notifies = 0;
      c.addListener(() => notifies++);

      // 50 slice events, 3 ms apart: 0 ms .. 147 ms of the fake clock. The
      // first is outside the window (leading notify); the rest describe the
      // same file and must coalesce.
      for (var i = 0; i < 50; i++) {
        wifi.emit(progress(160 * (i + 1)));
        await tester.pump();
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
        c.exportProgress.bytesReceived,
        8000,
        reason: 'every slice still updates the published progress',
      );
      expect(
        c.exportProgress.phase,
        ExportPhase.transferring,
        reason: 'the published state is the latest event, not a stale one',
      );
      expect(
        c.debugWifiProgressNotifyTimerPending,
        isTrue,
        reason: 'the coalesced progress still owes one trailing notify',
      );

      // The tail was armed at 3 ms with a 147 ms delay.
      await tester.pump(const Duration(milliseconds: 3));
      expect(
        notifies,
        2,
        reason: 'the window end publishes the latest bytes exactly once',
      );
      expect(c.exportProgress.bytesReceived, 8000);
      expect(c.debugWifiProgressNotifyTimerPending, isFalse);

      await tester.pump(const Duration(milliseconds: 300));
      expect(notifies, 2, reason: 'no timer may survive after the window');
    },
  );

  testWidgets(
    'a phase edge notifies immediately and cancels the pending tail',
    (tester) async {
      var now = baseTime;
      final wifi = _FakeWifi();
      final h = harness(clock: () => now, wifi: wifi);
      final c = h.controller;
      addTearDown(h.dispose);
      await drainPlayerSetup(tester);
      var notifies = 0;
      c.addListener(() => notifies++);

      wifi.emit(progress(160));
      await tester.pump();
      expect(notifies, 1, reason: 'leading progress notify');
      expect(c.debugWifiProgressNotifyTimerPending, isTrue);

      now = now.add(const Duration(milliseconds: 10));
      await tester.pump(const Duration(milliseconds: 10));

      // The same byte counters, but the transfer finished. A phase switch may
      // never wait for the progress window.
      wifi.emit(
        ExportProgress(
          phase: ExportPhase.done,
          currentFileId: 1,
          currentFileIndex: 1,
          totalFiles: 1,
          bytesReceived: 8000,
          bytesExpected: 8000,
          savedPaths: const ['/tmp/placeholder.opus'],
        ),
      );
      await tester.pump();
      expect(
        notifies,
        2,
        reason: 'done must reach the UI now, not after 150 ms',
      );
      expect(c.exportProgress.phase, ExportPhase.done);
      expect(c.exportProgress.savedPaths, hasLength(1));
      expect(
        c.debugWifiProgressNotifyTimerPending,
        isFalse,
        reason: 'the immediate edge supersedes the pending tail',
      );

      await tester.pump(const Duration(milliseconds: 300));
      expect(
        notifies,
        2,
        reason: 'the cancelled tail must not publish a late state',
      );
    },
  );

  testWidgets('a cancel/idle edge notifies immediately', (tester) async {
    var now = baseTime;
    final wifi = _FakeWifi();
    final h = harness(clock: () => now, wifi: wifi);
    final c = h.controller;
    addTearDown(h.dispose);
    await drainPlayerSetup(tester);
    var notifies = 0;
    c.addListener(() => notifies++);

    wifi.emit(progress(160));
    await tester.pump();
    expect(notifies, 1);
    expect(c.debugWifiProgressNotifyTimerPending, isTrue);

    now = now.add(const Duration(milliseconds: 10));
    await tester.pump(const Duration(milliseconds: 10));

    wifi.emit(ExportProgress(phase: ExportPhase.idle, message: '已取消导出'));
    await tester.pump();
    expect(
      notifies,
      2,
      reason: 'a cancel must flip the UI out of the transfer state at once',
    );
    expect(c.exportProgress.phase, ExportPhase.idle);
    expect(c.exportProgress.message, '已取消导出');
    expect(c.isExporting, isFalse);
    expect(c.debugWifiProgressNotifyTimerPending, isFalse);

    await tester.pump(const Duration(milliseconds: 300));
    expect(notifies, 2);
  });

  testWidgets('the cancel command drops a pending progress tail', (
    tester,
  ) async {
    var now = baseTime;
    final wifi = _FakeWifi();
    final h = harness(clock: () => now, wifi: wifi);
    final c = h.controller;
    addTearDown(h.dispose);
    await drainPlayerSetup(tester);
    var notifies = 0;
    c.addListener(() => notifies++);

    wifi.emit(progress(160));
    await tester.pump();
    expect(notifies, 1);
    expect(c.debugWifiProgressNotifyTimerPending, isTrue);

    await c.cancelWifiExport();
    expect(wifi.cancelCalls, 1);
    expect(
      notifies,
      2,
      reason: 'the cancel state must be published without waiting',
    );
    expect(c.statusMessage, '已取消导出');
    expect(
      c.debugWifiProgressNotifyTimerPending,
      isFalse,
      reason: 'the cancelled run may not fire its old progress tail',
    );

    await tester.pump(const Duration(milliseconds: 300));
    expect(notifies, 2);
  });

  testWidgets('dispose cancels a pending progress tail', (tester) async {
    var now = baseTime;
    final wifi = _FakeWifi();
    final h = harness(clock: () => now, wifi: wifi);
    final c = h.controller;
    var disposed = false;
    addTearDown(() {
      if (!disposed) h.dispose();
    });
    await drainPlayerSetup(tester);
    var notifies = 0;
    c.addListener(() => notifies++);

    wifi.emit(progress(160));
    await tester.pump();
    expect(notifies, 1);
    expect(c.debugWifiProgressNotifyTimerPending, isTrue);

    c.dispose();
    disposed = true;
    expect(
      c.debugWifiProgressNotifyTimerPending,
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
  });
}

class _Harness {
  _Harness({required DateTime Function() clock, required _FakeWifi wifi})
    : ble = _FakeBle() {
    controller = _QuietController(clock: clock, wifi: wifi, ble: ble);
  }

  final _FakeBle ble;
  late final RecorderController controller;

  Future<void> dispose() async {
    controller.dispose();
    await ble.dispose();
  }
}

/// [RecorderController] without the storage refresh, whose async stat loop
/// would add notifies that are unrelated to the progress throttle.
class _QuietController extends RecorderController {
  _QuietController({
    required DateTime Function() clock,
    required WifiExportService wifi,
    required BleService ble,
  }) : super(loadPersistedState: false, clock: clock, wifi: wifi, ble: ble);

  @override
  Future<void> refreshLocalStorageUsage() async {}
}

/// Fake Wi-Fi service: the test pushes `ExportProgress` events directly and
/// never opens a socket or SoftAP.
class _FakeWifi extends WifiExportService {
  _FakeWifi() : super(blePackets: const Stream.empty(), bleWrite: (_) async {});

  final _progress = StreamController<ExportProgress>.broadcast();
  int cancelCalls = 0;

  @override
  Stream<ExportProgress> get progress => _progress.stream;

  @override
  Future<WifiExportPlan?> pendingBatch() async => null;

  void emit(ExportProgress p) {
    if (!_progress.isClosed) _progress.add(p);
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
  }

  @override
  Future<void> dispose() async {
    await _progress.close();
  }
}

/// Keeps the real BLE stack (and its platform channels) out of the test.
class _FakeBle extends BleService {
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
  bool get isConnecting => false;

  @override
  Future<void> writeCommand(List<int> frame) async {}

  @override
  Future<void> dispose() async {}
}
