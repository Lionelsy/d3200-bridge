// Post-delete device storage refresh lifecycle.
//
// After a device batch delete the storage line must not silently keep the
// stale capacity: the controller arms a bounded "updating" state, notifies so
// the storage card repaints, asks for fresh device info through the silent
// path, and clears the state on the accepted `device_info`, on a disconnect,
// on timeout and on dispose. The periodic battery poll uses the same silent
// path but must never arm this state.

import 'dart:async';
import 'dart:typed_data';

// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/storage_summary.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

import '../support/fake_ble_service_base.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const initialTotalKb = 8388608;
  const initialFreeKb = 8388608 - 1258291; // 1.2 GB used

  test('post delete refresh sets the flag notifies listeners requests silent info and clears on device_info', () async {
    final zh = lookupAppLocalizations(const Locale('zh'));
    final ble = _StorageBle();
    final c = _controller(
      ble,
      info: DeviceInfoModel(
        totalMemoryKb: initialTotalKb,
        freeMemoryKb: initialFreeKb,
      ),
    );
    final observed = <bool>[];
    c.addListener(() => observed.add(c.storageSummary.deviceRefreshing));

    expect(c.storageSummary.deviceRefreshing, isFalse);
    final pending = c.refreshDeviceStorageAfterDelete();

    // Armed and painted synchronously, before the wire write completes:
    // the storage card is rebuilt by the files body, so nothing else would
    // notify while the flag is set.
    expect(c.storageSummary.deviceRefreshing, isTrue);
    expect(observed, isNotEmpty);
    expect(observed.last, isTrue);
    expect(c.storageSummary.deviceLabelFor(zh), zh.libraryStorageUpdating);

    expect(
      await pending,
      isTrue,
      reason: 'the silent request was accepted and still awaits device_info',
    );
    expect(ble.getDeviceInfoRequests, 1);
    expect(c.storageSummary.deviceRefreshing, isTrue);
    expect(c.storageSummary.deviceLabelFor(zh), zh.libraryStorageUpdating);
    expect(c.statusMessage, isNull, reason: 'a silent query sets no status');

    // The accepted device_info answers the request: the flag clears (the
    // packet handler itself notifies) and the fresh figure paints.
    ble.emitDeviceInfo(
      totalMemoryKb: initialTotalKb,
      freeMemoryKb: initialTotalKb - 4194304, // 4.0 GB used
    );
    await _until(
      () => !c.storageSummary.deviceRefreshing,
      reason: 'device_info clears the refreshing flag',
    );
    expect(observed.last, isFalse);
    expect(c.storageSummary.deviceLabelFor(zh), '4.0 GB / 8.0 GB');
    expect(c.storageSummary.deviceLabel, '4.0 GB / 8.0 GB');
    expect(c.statusMessage, isNull);
  });

  test('the storage label renders the updating copy in both locales', () {
    final zh = lookupAppLocalizations(const Locale('zh'));
    final en = lookupAppLocalizations(const Locale('en'));
    const base = StorageSummary(
      deviceUsedKb: 1258291,
      deviceTotalKb: 8388608,
      localCount: 0,
      localBytes: 0,
      pendingDeletes: 0,
      autoDeleteEnabled: false,
    );
    expect(base.deviceRefreshing, isFalse);
    expect(base.deviceLabel, '1.2 GB / 8.0 GB');
    expect(base.deviceLabelFor(zh), '1.2 GB / 8.0 GB');
    expect(base.deviceLabelFor(en), '1.2 GB / 8.0 GB');

    const refreshing = StorageSummary(
      deviceUsedKb: 1258291,
      deviceTotalKb: 8388608,
      localCount: 0,
      localBytes: 0,
      pendingDeletes: 0,
      autoDeleteEnabled: false,
      deviceRefreshing: true,
    );
    expect(refreshing.deviceLabelFor(zh), zh.libraryStorageUpdating);
    expect(refreshing.deviceLabelFor(en), en.libraryStorageUpdating);
    expect(zh.libraryStorageUpdating, '更新中…');
    expect(en.libraryStorageUpdating, 'updating…');
  });

  test('disconnect clears the refreshing flag', () async {
    final ble = _StorageBle();
    final c = _controller(
      ble,
      refreshTimeout: const Duration(seconds: 10),
      info: DeviceInfoModel(
        totalMemoryKb: initialTotalKb,
        freeMemoryKb: initialFreeKb,
      ),
    );
    expect(await c.refreshDeviceStorageAfterDelete(), isTrue);
    expect(c.storageSummary.deviceRefreshing, isTrue);

    ble.emitConnection(false);
    await _until(() => !c.connected, reason: 'connection drop applied');
    expect(
      c.storageSummary.deviceRefreshing,
      isFalse,
      reason: 'a dropped link can no longer answer the refresh',
    );

    // Reconnecting does not resurrect the stale updating state.
    ble.emitConnection(true);
    await _until(() => c.connected, reason: 'reconnected');
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(c.storageSummary.deviceRefreshing, isFalse);
    expect(c.storageSummary.deviceLabel, '1.2 GB / 8.0 GB');
  });

  test('timeout clears the flag and the label', () async {
    final zh = lookupAppLocalizations(const Locale('zh'));
    final ble = _StorageBle();
    final c = _controller(
      ble,
      refreshTimeout: const Duration(milliseconds: 40),
      info: DeviceInfoModel(
        totalMemoryKb: initialTotalKb,
        freeMemoryKb: initialFreeKb,
      ),
    );
    final observed = <bool>[];
    c.addListener(() => observed.add(c.storageSummary.deviceRefreshing));

    expect(await c.refreshDeviceStorageAfterDelete(), isTrue);
    expect(c.storageSummary.deviceRefreshing, isTrue);
    expect(c.storageSummary.deviceLabelFor(zh), zh.libraryStorageUpdating);

    await _until(
      () => !c.storageSummary.deviceRefreshing,
      reason: 'the timeout clears the pending refresh state',
    );
    expect(c.storageSummary.deviceLabelFor(zh), '1.2 GB / 8.0 GB');
    expect(
      observed.last,
      isFalse,
      reason: 'the timeout notifies so the label repaints',
    );
  });

  test('a refused silent request returns false without a flag', () async {
    // Disconnected before the call: false, nothing armed, no write.
    final offlineBle = _StorageBle(connected: false);
    final offline = _controller(offlineBle);
    offline.connected = false;
    expect(await offline.refreshDeviceStorageAfterDelete(), isFalse);
    expect(offline.storageSummary.deviceRefreshing, isFalse);
    expect(offlineBle.getDeviceInfoRequests, 0);

    // The controller still believes it is connected, but the link is gone.
    final droppedBle = _StorageBle(connected: false);
    final stale = _controller(droppedBle);
    expect(stale.connected, isTrue);
    expect(await stale.refreshDeviceStorageAfterDelete(), isFalse);
    expect(stale.storageSummary.deviceRefreshing, isFalse);
    expect(droppedBle.getDeviceInfoRequests, 0);

    // Disposed controller: false and nothing armed.
    final disposedBle = _StorageBle();
    final disposed = _controller(disposedBle);
    disposed.dispose();
    expect(await disposed.refreshDeviceStorageAfterDelete(), isFalse);
    expect(disposed.storageSummary.deviceRefreshing, isFalse);
    expect(disposedBle.getDeviceInfoRequests, 0);

    // Connected with a live link, but an interactive command still owns the
    // wire when the silent request runs: the armed flag clears again after
    // the await and the call returns false.
    final heldBle = _StorageBle();
    final held = _controller(heldBle);
    heldBle.holdWrites = Completer<void>();
    final interactive = held.syncTime(showFeedback: false);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final observed = <bool>[];
    held.addListener(() => observed.add(held.storageSummary.deviceRefreshing));

    final refused = await held.refreshDeviceStorageAfterDelete();
    expect(refused, isFalse);
    expect(heldBle.getDeviceInfoRequests, 0);
    expect(held.storageSummary.deviceRefreshing, isFalse);
    expect(observed, <bool>[
      true,
      false,
    ], reason: 'the card paints the updating state, then clears after refusal');

    heldBle.holdWrites!.complete();
    heldBle.holdWrites = null;
    await interactive;
  });

  test(
    'a throwing refreshInfo is logged clears the flag and never escapes',
    () async {
      final zh = lookupAppLocalizations(const Locale('zh'));
      final ble = _StorageBle();
      final c = _ThrowingRefreshController(ble);
      final observed = <bool>[];
      c.addListener(() => observed.add(c.storageSummary.deviceRefreshing));

      // Both callers drop the returned Future, so an escaping error would be an
      // uncaught zone error in the app.
      Object? escaped;
      StackTrace? escapedStack;
      final result = await runZonedGuarded(c.refreshDeviceStorageAfterDelete, (
        error,
        stack,
      ) {
        escaped = error;
        escapedStack = stack;
      });
      expect(escaped, isNull);
      expect(escapedStack, isNull);
      expect(result, isFalse, reason: 'a failed refresh is not pending');
      expect(c.storageSummary.deviceRefreshing, isFalse);
      expect(
        c.storageSummary.deviceLabelFor(zh),
        '1.2 GB / 8.0 GB',
        reason: 'the stale capacity is shown again, not the updating label',
      );
      expect(
        observed,
        <bool>[true, false],
        reason:
            'the card paints the updating state, then clears after the throw',
      );
      expect(
        c.debugBatchTaskProgressNotifyTimerPending,
        isFalse,
        reason: 'no timer is left behind',
      );
    },
  );

  test('the battery poll never sets the refresh flag', () {
    fakeAsync((async) {
      final ble = _StorageBle(connected: false);
      final c = _controller(
        ble,
        refreshTimeout: const Duration(milliseconds: 777),
      );
      try {
        ble.emitConnection(true);
        async.flushMicrotasks();
        expect(c.connected, isTrue);
        expect(ble.getDeviceInfoRequests, 0);

        async.elapse(const Duration(seconds: 15));
        async.flushMicrotasks();
        expect(
          ble.getDeviceInfoRequests,
          1,
          reason: 'the 15 s battery poll asked for device_info',
        );
        expect(c.storageSummary.deviceRefreshing, isFalse);
        expect(
          async.pendingTimers.where(
            (t) =>
                !t.isPeriodic &&
                t.duration == const Duration(milliseconds: 777),
          ),
          isEmpty,
          reason: 'the battery poll never arms the post-delete timeout',
        );
        expect(c.debugBatchTaskProgressNotifyTimerPending, isFalse);
      } finally {
        c.dispose();
        async.flushMicrotasks();
      }
    });
  });

  test('dispose cancels the refresh timer', () {
    fakeAsync((async) {
      final ble = _StorageBle();
      final c = _controller(
        ble,
        refreshTimeout: const Duration(milliseconds: 321),
      );
      var notifies = 0;
      c.addListener(() => notifies++);
      bool? result;
      final pending = c.refreshDeviceStorageAfterDelete();
      pending.then((value) => result = value);
      async.elapse(const Duration(milliseconds: 1));
      expect(result, isTrue);
      expect(c.storageSummary.deviceRefreshing, isTrue);
      expect(
        async.pendingTimers.where(
          (t) =>
              !t.isPeriodic && t.duration == const Duration(milliseconds: 321),
        ),
        hasLength(1),
        reason: 'the post-delete timeout is armed while pending',
      );

      final atDispose = notifies;
      c.dispose();
      expect(c.storageSummary.deviceRefreshing, isFalse);
      expect(
        async.pendingTimers.where(
          (t) =>
              !t.isPeriodic && t.duration == const Duration(milliseconds: 321),
        ),
        isEmpty,
        reason: 'dispose must cancel the pending refresh timeout',
      );
      async.elapse(const Duration(seconds: 1));
      expect(notifies, atDispose, reason: 'no listener call after dispose');
      expect(c.storageSummary.deviceRefreshing, isFalse);
    });
  });
}

// ── harness ────────────────────────────────────────────────────────────────

RecorderController _controller(
  _StorageBle ble, {
  Duration refreshTimeout = const Duration(seconds: 10),
  DeviceInfoModel? info,
}) {
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    audioProfileSink: (_) async {},
    deviceStorageRefreshTimeout: refreshTimeout,
  );
  c
    ..autoRealtime = false
    ..encryptReady = true
    ..phase = AppPhase.ready
    ..connected = true
    ..info =
        info ??
        DeviceInfoModel(
          totalMemoryKb: 8388608,
          freeMemoryKb: 8388608 - 1258291,
        );
  addTearDown(c.dispose);
  return c;
}

/// [RecorderController] whose device-info refresh throws, which the silent
/// write path of the fake BLE can no longer produce on its own.
class _ThrowingRefreshController extends RecorderController {
  _ThrowingRefreshController(
    _StorageBle ble, {
    Duration refreshTimeout = const Duration(seconds: 10),
  }) : super(
         loadPersistedState: false,
         ble: ble,
         opusSampleProbe: (_) async => OpusSampleVerdict.ok,
         audioProfileSink: (_) async {},
         deviceStorageRefreshTimeout: refreshTimeout,
       ) {
    autoRealtime = false;
    encryptReady = true;
    phase = AppPhase.ready;
    connected = true;
    info = DeviceInfoModel(
      totalMemoryKb: 8388608,
      freeMemoryKb: 8388608 - 1258291,
    );
    addTearDown(dispose);
  }

  @override
  Future<void> refreshInfo({bool silent = false}) async {
    throw StateError('refreshInfo failed');
  }
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 4),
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

class _StorageBle extends FakeBleServiceBase {
  _StorageBle({bool connected = true}) : super(connectedFlag: connected);

  final List<List<int>> writes = [];
  int getDeviceInfoRequests = 0;
  Completer<void>? holdWrites;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('not connected');
    writes.add(List<int>.of(frame));
    if (_sameFrame(frame, DeviceCommands.getDeviceInfo())) {
      getDeviceInfoRequests++;
    }
    final hold = holdWrites;
    if (hold != null) await hold.future;
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }

  void emitDeviceInfo({required int totalMemoryKb, required int freeMemoryKb}) {
    final raw = Uint8List(66);
    raw[9] = 0; // connect status
    raw[10] = 8; // mic battery raw
    raw[11] = 1; // charging
    final data = raw.buffer.asByteData();
    data.setUint32(33, totalMemoryKb, Endian.little);
    data.setUint32(37, freeMemoryKb, Endian.little);
    raw[47] = 8; // box battery raw
    raw[59] = 0; // recording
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
}

bool _sameFrame(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
