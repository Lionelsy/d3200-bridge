// Adversarial concurrency cases for BleService scanning.
//
// `startScan()` has several asynchronous boundaries (preparation, cancelling
// an old subscription, stopping the platform scan, starting the platform
// scan). A `stopScan()` or a newer `startScan()` that arrives across one of
// those boundaries must own the final state: an older round may neither start
// a platform scan after `stopScan()` returned nor leave a second result
// subscription alive.
//
// The tests drive the real `startScan()` / `stopScan()` path and replace only
// FlutterBluePlus calls through the service's test seams.

import 'dart:async';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/uuids.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';

const String _idA = 'AA:BB:CC:DD:EE:21';
const String _idB = 'AA:BB:CC:DD:EE:22';
const Duration _window = Duration(milliseconds: 40);

void main() {
  test('stopScan during preparation supersedes the in-flight startScan and '
      'leaves no scan running', () async {
    final harness = _ScanHarness(interval: _window);
    addTearDown(harness.dispose);

    final start = harness.ble.startScan();
    await _until(
      () => harness.prepareCalls == 1,
      reason: 'the scan entering its preparation step',
    );

    final stop = harness.ble.stopScan();
    // Give stopScan time to run its synchronous part and reach any wait before
    // the pending preparation is released.
    await Future<void>.delayed(const Duration(milliseconds: 10));
    harness.releasePrepare();
    await stop.timeout(const Duration(seconds: 2));
    await start.timeout(const Duration(seconds: 2));

    expect(
      harness.platformScanning,
      isFalse,
      reason:
          'a startScan that was in flight when stopScan ran must not leave '
          'the platform scan running after stopScan returned',
    );
    expect(
      harness.sources.where((source) => source.hasListener),
      isEmpty,
      reason: 'stopScan must leave no scan-result subscription active',
    );

    final eventsBefore = harness.events.length;
    final adsBefore = harness.ble.adsSeen;
    harness.emit([
      _advertisement(id: _idA, services: [AnkerUuids.d3200Service], rssi: -60),
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(
      harness.ble.adsSeen,
      adsBefore,
      reason: 'a batch arriving after stopScan must not be processed',
    );
    expect(
      harness.events.length,
      eventsBefore,
      reason: 'a batch arriving after stopScan must not be delivered',
    );
  });

  test('two concurrent startScan calls leave only the newest result '
      'subscription active', () async {
    final harness = _ScanHarness(interval: _window);
    addTearDown(harness.dispose);

    final first = harness.ble.startScan();
    final second = harness.ble.startScan();
    await _until(
      () => harness.prepareCalls == 2,
      reason: 'both scans entering their preparation step',
    );

    harness.releasePrepare();
    await Future.wait([
      first.timeout(const Duration(seconds: 2)),
      second.timeout(const Duration(seconds: 2)),
    ]);

    final activeAfterStart =
        harness.sources.where((source) => source.hasListener).toList();
    expect(
      activeAfterStart,
      hasLength(1),
      reason:
          'the superseded startScan must cancel its result subscription '
          'instead of leaking it when the newer round installs its own',
    );

    await harness.ble.stopScan().timeout(const Duration(seconds: 2));
    expect(
      harness.sources.where((source) => source.hasListener),
      isEmpty,
      reason: 'stopScan must cancel every scan-result subscription',
    );

    final eventsBefore = harness.events.length;
    final adsBefore = harness.ble.adsSeen;
    harness.emit([
      _advertisement(id: _idB, services: [AnkerUuids.d3200Service], rssi: -50),
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(
      harness.ble.adsSeen,
      adsBefore,
      reason: 'no stale scan-result subscription may process batches after stop',
    );
    expect(
      harness.events.length,
      eventsBefore,
      reason: 'no stale scan-result subscription may deliver batches after stop',
    );
  });

  test(
    'a platform start that finishes after stopScan supersedes a newer start '
    'waiting in preparation is stopped',
    () async {
      final startGate = Completer<void>();
      final secondPrepareGate = Completer<void>();
      final harness = _ScanHarness(
        interval: _window,
        onPrepare: (call) async {
          if (call == 2) await secondPrepareGate.future;
        },
        onPlatformStart: (call) async {
          if (call == 1) await startGate.future;
        },
      );
      addTearDown(harness.dispose);

      final first = harness.ble.startScan();
      await _until(
        () => harness.startCalls == 1,
        reason: 'the first round reaching the platform start',
      );
      final second = harness.ble.startScan();
      await _until(
        () => harness.prepareCalls == 2,
        reason: 'the second round entering its preparation step',
      );

      await harness.ble.stopScan().timeout(const Duration(seconds: 2));
      expect(harness.platformScanning, isFalse);

      startGate.complete();
      await first.timeout(const Duration(seconds: 2));
      expect(
        harness.platformScanning,
        isFalse,
        reason:
            'the stopped newer round no longer owns the scan, so the older '
            'round must undo its late platform start',
      );
      secondPrepareGate.complete();
      await second.timeout(const Duration(seconds: 2));
      expect(
        harness.platformScanning,
        isFalse,
        reason: 'the superseded newer round must not start a platform scan',
      );
      expect(harness.startCalls, 1);
      expect(
        harness.sources.where((source) => source.hasListener),
        isEmpty,
      );
    },
  );

  test(
    'connect supersedes a newer startScan waiting in preparation and stops the '
    'late platform start of the older round',
    () async {
      final startGate = Completer<void>();
      final secondPrepareGate = Completer<void>();
      final harness = _ScanHarness(
        interval: _window,
        onPrepare: (call) async {
          if (call == 2) await secondPrepareGate.future;
        },
        onPlatformStart: (call) async {
          if (call == 1) await startGate.future;
        },
      );
      addTearDown(harness.dispose);
      harness.ble.connectSettleDelay = Duration.zero;
      harness.ble.debugConnectOnce = (device, attempt, maxAttempts) async {};

      final first = harness.ble.startScan();
      await _until(
        () => harness.startCalls == 1,
        reason: 'the first round reaching the platform start',
      );
      final second = harness.ble.startScan();
      await _until(
        () => harness.prepareCalls == 2,
        reason: 'the second round entering its preparation step',
      );

      await harness.ble.connect(_idA).timeout(const Duration(seconds: 2));
      expect(harness.platformScanning, isFalse);

      startGate.complete();
      await first.timeout(const Duration(seconds: 2));
      expect(
        harness.platformScanning,
        isFalse,
        reason:
            'connect invalidated the pending scan request, so the older '
            'round must undo its late platform start',
      );
      secondPrepareGate.complete();
      await second.timeout(const Duration(seconds: 2));
      expect(harness.startCalls, 1);
      expect(
        harness.sources.where((source) => source.hasListener),
        isEmpty,
      );
    },
  );

  test(
    'a newer startScan that fails during preparation does not suppress the '
    'older platform start cleanup',
    () async {
      final startGate = Completer<void>();
      final secondPrepareGate = Completer<void>();
      final harness = _ScanHarness(
        interval: _window,
        onPrepare: (call) async {
          if (call == 2) {
            await secondPrepareGate.future;
            throw StateError('prepare failed');
          }
        },
        onPlatformStart: (call) async {
          if (call == 1) await startGate.future;
        },
      );
      addTearDown(harness.dispose);

      final first = harness.ble.startScan();
      await _until(
        () => harness.startCalls == 1,
        reason: 'the first round reaching the platform start',
      );
      final second = harness.ble.startScan();
      await _until(
        () => harness.prepareCalls == 2,
        reason: 'the second round entering its preparation step',
      );

      secondPrepareGate.complete();
      await expectLater(second, throwsA(isA<StateError>()));

      startGate.complete();
      await first.timeout(const Duration(seconds: 2));
      expect(
        harness.platformScanning,
        isFalse,
        reason:
            'the failed newer start no longer owns the scan, so the older '
            'round must undo its late platform start',
      );
      expect(harness.startCalls, 1);
      expect(
        harness.sources.where((source) => source.hasListener),
        isEmpty,
      );
    },
  );

  test(
    'a valid newer startScan keeps its platform scan when the older round '
    'finishes its platform start late',
    () async {
      final firstStartGate = Completer<void>();
      final harness = _ScanHarness(
        interval: _window,
        onPlatformStart: (call) async {
          if (call == 1) await firstStartGate.future;
        },
      );
      addTearDown(harness.dispose);
      harness.releasePrepare();

      final first = harness.ble.startScan();
      await _until(
        () => harness.startCalls == 1,
        reason: 'the first round reaching the platform start',
      );

      await harness.ble.startScan().timeout(const Duration(seconds: 2));
      expect(harness.platformScanning, isTrue);
      expect(harness.startCalls, 2);

      firstStartGate.complete();
      await first.timeout(const Duration(seconds: 2));
      expect(
        harness.platformScanning,
        isTrue,
        reason:
            'the newer round still owns the scan and must keep it running '
            'when the older round finishes late',
      );
      expect(
        harness.sources.where((source) => source.hasListener),
        hasLength(1),
        reason: 'only the newer round keeps a result subscription',
      );

      await harness.ble.stopScan().timeout(const Duration(seconds: 2));
      expect(harness.platformScanning, isFalse);
      expect(
        harness.sources.where((source) => source.hasListener),
        isEmpty,
      );
    },
  );
}

/// Wiring around one [BleService]: the platform seams record calls and expose
/// an observable platform scan state, each round gets its own result source,
/// and every emitted scan list is captured in order.
class _ScanHarness {
  _ScanHarness({
    required Duration interval,
    this.onPrepare,
    this.onPlatformStart,
  }) : ble = BleService() {
    ble.scanResultsInterval = interval;
    ble.scanStopSettleDelay = Duration.zero;
    ble.debugPrepareScan = _prepare;
    ble.debugScanResultSource = _openSource;
    ble.debugPlatformStartScan = () async {
      startCalls++;
      final hook = onPlatformStart;
      if (hook != null) await hook(startCalls);
      platformScanning = true;
    };
    ble.debugPlatformStopScan = () async {
      stopCalls++;
      platformScanning = false;
    };
    subscription = ble.scanResults.listen(events.add);
  }

  final BleService ble;
  final Future<void> Function(int call)? onPrepare;
  final Future<void> Function(int call)? onPlatformStart;
  final List<StreamController<List<ScanResult>>> sources = [];
  final List<List<ScannedDevice>> events = <List<ScannedDevice>>[];
  final Completer<void> _prepareGate = Completer<void>();

  late final StreamSubscription<List<ScannedDevice>> subscription;

  int prepareCalls = 0;
  int startCalls = 0;
  int stopCalls = 0;
  bool platformScanning = false;

  Future<void> _prepare() async {
    prepareCalls++;
    final hook = onPrepare;
    if (hook != null) {
      await hook(prepareCalls);
    } else {
      await _prepareGate.future;
    }
  }

  void releasePrepare() {
    if (!_prepareGate.isCompleted) _prepareGate.complete();
  }

  Stream<List<ScanResult>> _openSource() {
    final controller = StreamController<List<ScanResult>>.broadcast();
    sources.add(controller);
    return controller.stream;
  }

  void emit(List<ScanResult> batch) {
    for (final source in List.of(sources)) {
      if (!source.isClosed) source.add(batch);
    }
  }

  Future<void> dispose() async {
    releasePrepare();
    await Future<void>.delayed(Duration.zero);
    try {
      await subscription.cancel();
    } catch (_) {}
    for (final source in sources) {
      try {
        if (!source.isClosed) await source.close();
      } catch (_) {}
    }
    try {
      await ble.dispose().timeout(const Duration(seconds: 3));
    } catch (_) {}
  }
}

/// One advertisement with the given identity signals; no manufacturer data, so
/// two devices never collapse onto a shared MAC key.
ScanResult _advertisement({
  required String id,
  String name = '',
  List<Guid> services = const <Guid>[],
  int rssi = -50,
}) {
  return ScanResult(
    device: BluetoothDevice.fromId(id),
    advertisementData: AdvertisementData(
      advName: name,
      txPowerLevel: null,
      appearance: null,
      connectable: true,
      manufacturerData: const <int, List<int>>{},
      serviceData: const <Guid, List<int>>{},
      serviceUuids: services,
    ),
    rssi: rssi,
    timeStamp: DateTime.now(),
  );
}

/// Polls [predicate] until it holds; fails the test instead of hanging.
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
