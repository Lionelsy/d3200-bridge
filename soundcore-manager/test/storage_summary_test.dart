import 'dart:io';

import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/storage_summary.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory settingsDir;

  setUpAll(() async {
    settingsDir = await Directory.systemTemp.createTemp('anker_storage_');
    AppSettingsStore.debugFileOverride = File(
      '${settingsDir.path}/app_settings.json',
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await settingsDir.delete(recursive: true);
    } catch (_) {}
  });

  StorageSummary summary({
    int? usedKb,
    int? totalKb,
    int localCount = 0,
    int localBytes = 0,
    int pending = 0,
    bool autoDelete = true,
  }) => StorageSummary(
    deviceUsedKb: usedKb,
    deviceTotalKb: totalKb,
    localCount: localCount,
    localBytes: localBytes,
    pendingDeletes: pending,
    autoDeleteEnabled: autoDelete,
  );

  group('deviceLabel', () {
    test('formats 1024-based GB/MB with one decimal', () {
      expect(
        summary(usedKb: 1258291, totalKb: 8388608).deviceLabel,
        '1.2 GB / 8.0 GB',
      );
      expect(
        summary(usedKb: 524288, totalKb: 1048576).deviceLabel,
        '512.0 MB / 1.0 GB',
      );
      expect(
        summary(usedKb: 614, totalKb: 2048).deviceLabel,
        '614 KB / 2.0 MB',
      );
    });

    test('unknown totals show an em dash', () {
      expect(summary().deviceLabel, '—');
      expect(summary(usedKb: 10).deviceLabel, '—');
      expect(summary(totalKb: 10).deviceLabel, '—');
    });

    test('used is clamped to 0..total', () {
      expect(summary(usedKb: -5, totalKb: 1024).deviceLabel, '0 MB / 1.0 MB');
      expect(
        summary(usedKb: 4000, totalKb: 1024).deviceLabel,
        '1.0 MB / 1.0 MB',
      );
      expect(summary(usedKb: 0, totalKb: 0).deviceLabel, '0 MB / 0 MB');
    });
  });

  group('local and pending labels', () {
    test('localLabel counts recordings and bytes', () {
      expect(summary().localLabel, '0 个 · 0 B');
      expect(
        summary(localCount: 3, localBytes: 4096).localLabel,
        '3 个 · 4.0 KB',
      );
      expect(
        summary(localCount: 12, localBytes: 47841280).localLabel,
        '12 个 · 45.6 MB',
      );
      expect(
        summary(localCount: 1, localBytes: 3 * 1024 * 1024 * 1024).localLabel,
        '1 个 · 3.0 GB',
      );
    });

    test('pendingLabel always names the count', () {
      expect(summary().pendingLabel, '待自动删除 0');
      expect(summary(pending: 2).pendingLabel, '待自动删除 2');
    });
  });

  group('controller storage summary', () {
    test('used/total come from device info and are clamped', () {
      final c = RecorderController(loadPersistedState: false)
        ..connected = true
        ..info = DeviceInfoModel(
          totalMemoryKb: 8388608,
          freeMemoryKb: 8388608 - 1258291,
        );
      addTearDown(c.dispose);

      final usage = c.storageSummary;
      expect(usage.deviceUsedKb, 1258291);
      expect(usage.deviceTotalKb, 8388608);
      expect(usage.deviceLabel, '1.2 GB / 8.0 GB');

      c.info = DeviceInfoModel(totalMemoryKb: 1024, freeMemoryKb: 5000);
      expect(c.storageSummary.deviceUsedKb, 0);
      expect(c.storageSummary.deviceLabel, '0 MB / 1.0 MB');
    });

    test('a disconnected controller hides device sizes', () {
      final c = RecorderController(loadPersistedState: false)
        ..info = DeviceInfoModel(
          totalMemoryKb: 8388608,
          freeMemoryKb: 8388608 - 1258291,
        );
      addTearDown(c.dispose);
      expect(c.connected, isFalse);
      expect(c.storageSummary.deviceUsedKb, isNull);
      expect(c.storageSummary.deviceTotalKb, isNull);
      expect(c.storageSummary.deviceLabel, '—');
    });

    test(
      'refreshLocalStorageUsage sums real files and treats missing as 0',
      () async {
        final dir = await Directory.systemTemp.createTemp(
          'anker_storage_usage_',
        );
        addTearDown(() => dir.delete(recursive: true));
        final audio = File('${dir.path}/1783917051.wav');
        await audio.writeAsBytes([1, 2, 3, 4]);
        final missing = '${dir.path}/1783917052.wav';
        final c = RecorderController(loadPersistedState: false)
          ..exportedPaths = [audio.path, missing];
        var notifies = 0;
        c.addListener(() => notifies++);
        addTearDown(c.dispose);

        await c.refreshLocalStorageUsage();

        expect(c.localExportCount, 2);
        expect(c.localExportBytes, 4);
        expect(c.storageSummary.localLabel, '2 个 · 4 B');
        expect(notifies, greaterThan(0));
      },
    );
  });

  // `RecorderController._scheduleLocalStorageRefresh` replaced a 300 ms
  // debounce that every realtime slice (~50 Hz) restarted, so the cached local
  // size never updated during a take. These tests pin the leading + trailing
  // throttle, the take-end immediate recount, and the dispose guard, all on
  // the `testWidgets` fake clock (no real waiting).
  group('local storage refresh throttle', () {
    const fileId = 1783917051;
    final baseTime = DateTime.utc(2026, 11, 22, 12);

    late Directory dir;
    late File audio;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('anker_refresh_throttle_');
      audio = File('${dir.path}/$fileId.wav')
        ..writeAsBytesSync(<int>[1, 2, 3, 4]);
    });

    tearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });

    RealtimeStreamState live() => RealtimeStreamState(
      active: true,
      fileId: fileId,
      path: audio.path,
      bytesReceived: 160,
    );

    testWidgets(
      'a 50 Hz registration burst refreshes at the leading edge and is never '
      'starved',
      (tester) async {
        var now = baseTime;
        final c = _CountingController(
          clock: () => now,
          minInterval: const Duration(milliseconds: 100),
        );
        addTearDown(c.dispose);

        // Phase 1: a synchronous 50 Hz burst — the injected clock advances
        // 10 ms per slice, fake time does not move at all. The leading edge
        // must refresh at 0/100/200 ms; the old debounce would have 0 calls
        // here because its 300 ms timer is restarted by every slice.
        for (var i = 0; i < 25; i++) {
          now = now.add(const Duration(milliseconds: 10));
          c.handleRealtimeStateForTesting(live());
        }
        expect(
          c.refreshCalls,
          3,
          reason: 'leading refresh at 0/100/200 ms of injected clock',
        );
        expect(
          c.lastStatBytes,
          4,
          reason: 'the leading recount reads the file',
        );

        // The single trailing refresh armed by the last in-window call fires
        // when its window ends, even though the burst is still running.
        await tester.pump(const Duration(milliseconds: 90));
        expect(
          c.refreshCalls,
          4,
          reason: 'exactly one coalesced trailing refresh per window',
        );
        expect(c.lastStatBytes, 4);

        // Phase 2: the burst keeps going in fake time with the injected clock
        // frozen. Trailing refreshes must keep firing (this is the "never
        // postponed forever" property) and must see the grown file.
        audio.writeAsBytesSync(List<int>.filled(8, 7));
        final beforeBurst = c.refreshCalls;
        for (var i = 0; i < 25; i++) {
          await tester.pump(const Duration(milliseconds: 10));
          c.handleRealtimeStateForTesting(live());
        }
        expect(
          c.refreshCalls,
          greaterThanOrEqualTo(beforeBurst + 2),
          reason: 'a still-running burst keeps getting trailing refreshes',
        );
        expect(
          c.lastStatBytes,
          8,
          reason: 'the latest recount saw the new file length',
        );
      },
    );

    testWidgets(
      'the end of a take forces one immediate recount and cancels the pending '
      'trailing timer',
      (tester) async {
        // Inject a frozen clock: the first active state is a leading refresh,
        // and everything after it is inside the 500 ms window.
        final now = baseTime;
        final c = _CountingController(
          clock: () => now,
          minInterval: const Duration(milliseconds: 500),
        );
        addTearDown(c.dispose);

        c.handleRealtimeStateForTesting(live());
        expect(c.refreshCalls, 1);
        expect(c.lastStatBytes, 4);

        // The take grows, then ends. The ending state re-registers the same
        // path (arming a trailing timer inside the window) and must then
        // recount at once, cancelling that timer.
        audio.writeAsBytesSync(List<int>.filled(8, 7));
        c.handleRealtimeStateForTesting(
          RealtimeStreamState(
            fileId: fileId,
            path: audio.path,
            bytesReceived: 160,
          ),
        );
        expect(
          c.refreshCalls,
          2,
          reason: 'one immediate recount on the active -> inactive edge',
        );
        expect(
          c.lastStatBytes,
          8,
          reason: 'the take-end recount saw the final file length',
        );

        await tester.pump(const Duration(milliseconds: 600));
        expect(
          c.refreshCalls,
          2,
          reason:
              'the immediate call must cancel the trailing timer it '
              'found pending, so the window end adds no second recount',
        );
      },
    );

    testWidgets(
      'a path-less suspect finalize after a disconnect still recounts',
      (tester) async {
        final now = baseTime;
        final c = _CountingController(
          clock: () => now,
          minInterval: const Duration(seconds: 2),
        );
        addTearDown(c.dispose);

        c.handleRealtimeStateForTesting(live());
        expect(c.refreshCalls, 1);

        // The disconnect handler resets realtimeState before the stream emits
        // its path-less suspect finalize, so wasActive is already false. The
        // finalize must still force one recount instead of freezing the strip.
        c.handleRealtimeStateForTesting(
          const RealtimeStreamState(
            finalizeReason: 'stop',
            integritySuspect: true,
          ),
        );
        expect(
          c.refreshCalls,
          2,
          reason: 'any finalize counts once, even without a path',
        );
        // The finalize also arms the 200 ms auto-transfer check; let it run so
        // the fake clock has no pending timer at teardown.
        await tester.pump(const Duration(milliseconds: 250));
      },
    );

    testWidgets('a backwards wall clock does not stretch the trailing timer', (
      tester,
    ) async {
      var now = baseTime;
      final c = _CountingController(
        clock: () => now,
        minInterval: const Duration(milliseconds: 100),
      );
      addTearDown(c.dispose);

      c.handleRealtimeStateForTesting(live());
      expect(c.refreshCalls, 1);

      // The leading refresh recorded `baseTime`; the next slice sees a clock
      // one hour earlier. The delay must be clamped to one interval, not
      // stretched to an hour.
      now = baseTime.subtract(const Duration(hours: 1));
      c.handleRealtimeStateForTesting(live());
      expect(c.refreshCalls, 1);

      await tester.pump(const Duration(milliseconds: 110));
      expect(
        c.refreshCalls,
        2,
        reason: 'a clock rollback must not postpone the trailing refresh',
      );
    });

    testWidgets('dispose cancels a pending throttled refresh', (tester) async {
      final now = baseTime;
      final c = _CountingController(
        clock: () => now,
        minInterval: const Duration(milliseconds: 100),
      );
      var disposed = false;
      addTearDown(() {
        if (!disposed) c.dispose();
      });
      var notifies = 0;
      c.addListener(() => notifies++);

      c.handleRealtimeStateForTesting(live());
      expect(c.refreshCalls, 1);
      // Second slice inside the window: only a trailing timer is armed.
      c.handleRealtimeStateForTesting(live());
      expect(c.refreshCalls, 1);

      c.dispose();
      disposed = true;
      final notifiesAtDispose = notifies;

      await tester.pump(const Duration(milliseconds: 150));
      expect(
        c.refreshCalls,
        1,
        reason: 'a disposed controller must never recount',
      );
      expect(
        notifies,
        notifiesAtDispose,
        reason: 'and therefore never notify after dispose',
      );
    });
  });
}

/// Counts scheduler-driven recounts and mirrors the stat pass synchronously.
///
/// The production [RecorderController.refreshLocalStorageUsage] awaits real
/// `File.length()` futures, which a `testWidgets` fake clock never delivers;
/// overriding it keeps the scheduler assertions deterministic while still
/// recording the total the recount observed ([lastStatBytes]). The real
/// method's I/O behaviour is covered by the test above.
class _CountingController extends RecorderController {
  _CountingController({
    required DateTime Function() clock,
    required Duration minInterval,
  }) : super(
         loadPersistedState: false,
         clock: clock,
         localStorageRefreshMinInterval: minInterval,
       );

  int refreshCalls = 0;
  int lastStatBytes = 0;

  @override
  Future<void> refreshLocalStorageUsage() {
    refreshCalls++;
    var total = 0;
    for (final path in exportedPaths) {
      final file = File(path);
      if (file.existsSync()) total += file.lengthSync();
    }
    lastStatBytes = total;
    return Future<void>.value();
  }
}
