// Scan-round assembly of [BleService]: platform start/stop, batch parsing,
// per-peripheral counting, leading + trailing emission and teardown safety.
//
// Every case drives the real `startScan()` / `stopScan()` / `dispose()` path.
// Only the platform transport calls are replaced (prepare, result source,
// platform start/stop) through the service's test seams; the round
// bookkeeping, parsing, sorting and throttle are the production code.
//
// Real timers are used: awaiting a stream subscription's cancellation inside a
// fake-async widget test does not resume the body, so the round hand-off could
// not be exercised there. The injected window is kept short; the default-window
// case asserts the production value and observes both sides of it.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/ble_types.dart';
import 'package:anker_recorder/ble/uuids.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const idA = 'AA:BB:CC:DD:EE:01';
  const idB = 'AA:BB:CC:DD:EE:02';
  const idC = 'AA:BB:CC:DD:EE:03';
  const idD = 'AA:BB:CC:DD:EE:04';

  /// Window used by the cases that only need "some window": short enough to
  /// keep the suite fast, long enough that a leading delivery is observable
  /// before the trailing one.
  const window = Duration(milliseconds: 120);

  test('startScan announces an empty round and delivers parsed batches', () async {
    final harness = _ScanHarness(interval: window);
    addTearDown(harness.dispose);

    await harness.ble.startScan();
    await _until(() => harness.events.length == 1, reason: 'the round opening');
    expect(
      harness.events.single,
      isEmpty,
      reason: 'a new round opens with an empty list',
    );
    expect(harness.startCalls, 1, reason: 'the platform scan starts once');

    harness.emit([
      _advertisement(id: idA, services: [AnkerUuids.d3200Service], rssi: -60),
    ]);
    await _until(
      () => harness.events.length == 2,
      reason: 'the first batch leading delivery',
    );
    expect(harness.events.last.map((device) => device.id), [idA]);
    expect(harness.events.last.single.isD3200, isTrue);
    expect(harness.ble.adsSeen, 1);

    // An empty platform marker (start/stop boundary) is not a device list and
    // must not produce another empty event.
    harness.emit(const <ScanResult>[]);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(
      harness.events,
      hasLength(2),
      reason: 'an empty result batch produces no event of its own',
    );
  });

  test('the default window merges two batches and trailing delivers the '
      'newest full list', () async {
    // No interval injection: the production default must be the one in effect.
    final harness = _ScanHarness();
    addTearDown(harness.dispose);
    expect(
      harness.ble.scanResultsInterval,
      const Duration(milliseconds: 250),
    );

    await harness.ble.startScan();
    await _until(() => harness.events.length == 1);

    harness.emit([
      _advertisement(id: idA, services: [AnkerUuids.d3200Service], rssi: -60),
    ]);
    await _until(
      () => harness.events.length == 2,
      reason: 'the leading delivery',
    );
    expect(harness.events.last.map((device) => device.id), [idA]);

    harness.emit([
      _advertisement(id: idB, services: [AnkerUuids.d3200Service], rssi: -40),
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(
      harness.events.last.map((device) => device.id),
      [idA],
      reason: 'a batch that arrives well inside the default window waits for '
          'the trailing edge instead of delivering on every advertisement',
    );

    await _until(
      () => harness.events.last.length == 2,
      reason: 'the trailing edge after the default window',
    );
    expect(
      harness.events.last.map((device) => device.id),
      [idB, idA],
      reason: 'the trailing edge carries the full list, D3200 devices sorted by '
          'descending rssi',
    );
  });

  test('adsSeen counts each peripheral once per round', () async {
    final harness = _ScanHarness(interval: window);
    addTearDown(harness.dispose);

    await harness.ble.startScan();
    await _until(() => harness.events.length == 1);

    final repeated = _advertisement(
      id: idA,
      services: [AnkerUuids.d3200Service],
      rssi: -60,
    );
    harness.emit([repeated, repeated]);
    await _until(() => harness.events.length == 2);
    expect(
      harness.ble.adsSeen,
      1,
      reason: 'two advertisements of one peripheral in one batch count once',
    );

    harness.emit([repeated, _advertisement(id: idB, rssi: -70)]);
    await _until(() => harness.ble.adsSeen == 2);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(
      harness.ble.adsSeen,
      2,
      reason: 'the same peripheral keeps counting once across later batches; a '
          'new peripheral adds one',
    );

    await harness.ble.startScan();
    await _until(() => harness.events.last.isEmpty);
    expect(
      harness.ble.adsSeen,
      0,
      reason: 'a new round restarts the per-peripheral count',
    );
  });

  test('a later fragment of a split advertisement is still parsed', () async {
    final harness = _ScanHarness(interval: window);
    addTearDown(harness.dispose);

    await harness.ble.startScan();
    await _until(() => harness.events.length == 1);

    // First fragment: no name, no service, no manufacturer data. It carries no
    // identity, so it produces no device entry — but the peripheral is seen.
    harness.emit([_advertisement(id: idA, rssi: -70)]);
    await _until(() => harness.events.length == 2);
    expect(harness.ble.adsSeen, 1);
    expect(harness.events.last, isEmpty);

    // Second fragment of the same peripheral carries the D3200 service. A
    // per-peripheral skip would lose it forever.
    harness.emit([
      _advertisement(id: idA, services: [AnkerUuids.d3200Service], rssi: -70),
    ]);
    await _until(
      () => harness.events.last.isNotEmpty,
      reason: 'the later fragment delivered as a device',
    );
    expect(harness.events.last.map((device) => device.id), [idA]);
    expect(harness.events.last.single.isD3200, isTrue);
    expect(
      harness.ble.adsSeen,
      1,
      reason: 'the second fragment of a known peripheral is not a new device',
    );
  });

  test('delivered lists keep the D3200-first, then rssi sort', () async {
    final harness = _ScanHarness(interval: window);
    addTearDown(harness.dispose);

    await harness.ble.startScan();
    await _until(() => harness.events.length == 1);

    harness.emit([
      _advertisement(id: idC, name: 'soundcore Motion', rssi: -20),
      _advertisement(id: idA, services: [AnkerUuids.d3200Service], rssi: -70),
      _advertisement(id: idD, name: 'Keyboard', rssi: -30),
      _advertisement(id: idB, services: [AnkerUuids.d3200Service], rssi: -30),
    ]);
    await _until(() => harness.events.length == 2);
    expect(
      harness.events.last.map((device) => device.id),
      [idB, idA, idC],
      reason: 'D3200 devices come first (rssi descending), then the rest in '
          'appearance order; unrelated peripherals are not listed',
    );
    expect(harness.ble.adsSeen, 4, reason: 'all four peripherals were seen');
  });

  test('stopScan flushes the pending batch and detaches the source', () async {
    final harness = _ScanHarness(interval: window);
    addTearDown(harness.dispose);

    await harness.ble.startScan();
    await _until(() => harness.events.length == 1);
    harness.emit([
      _advertisement(id: idA, services: [AnkerUuids.d3200Service], rssi: -60),
    ]);
    await _until(() => harness.events.length == 2);
    harness.emit([
      _advertisement(id: idB, services: [AnkerUuids.d3200Service], rssi: -50),
    ]);
    // The second batch is parsed but still inside the window when the scan
    // stops.
    await _until(
      () => harness.ble.adsSeen == 2,
      reason: 'the second batch being parsed',
    );

    await harness.ble.stopScan();
    await _until(
      () => harness.events.last.length == 2,
      reason: 'the flushed batch delivery',
    );
    expect(
      harness.events.last.map((device) => device.id).toSet(),
      {idA, idB},
      reason: 'stopping the scan flushes the last pending batch',
    );

    final before = harness.events.length;
    harness.emit([
      _advertisement(id: idC, services: [AnkerUuids.d3200Service], rssi: -40),
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(
      harness.events,
      hasLength(before),
      reason: 'the result subscription is cancelled, so later batches are gone',
    );
    expect(harness.ble.adsSeen, 2);
  });

  test('a new round never inherits the previous round batches', () async {
    final harness = _ScanHarness(interval: window);
    addTearDown(harness.dispose);

    await harness.ble.startScan();
    await _until(() => harness.events.length == 1);
    harness.emit([
      _advertisement(id: idA, services: [AnkerUuids.d3200Service], rssi: -60),
    ]);
    await _until(() => harness.events.length == 2);
    expect(harness.events.last.map((device) => device.id), [idA]);

    // A second batch of the first round stays inside the window.
    harness.emit([
      _advertisement(id: idB, services: [AnkerUuids.d3200Service], rssi: -50),
    ]);
    await _until(
      () => harness.ble.adsSeen == 2,
      reason: 'the second batch of the first round being parsed',
    );

    // Hold the platform stop so the second round pauses inside its stop step.
    harness.stopGate = Completer<void>();
    final stopsBefore = harness.stopCalls;
    final second = harness.ble.startScan();
    await _until(
      () => harness.stopCalls == stopsBefore + 1,
      reason: 'the second round reaching the platform stop',
    );

    expect(
      harness.events.last,
      isEmpty,
      reason: 'the new round announces itself before the platform stop settles',
    );
    final emptyIndex = harness.events.length - 1;

    // A late batch from the old source, while the stop is in flight.
    harness.emit([
      _advertisement(id: idC, services: [AnkerUuids.d3200Service], rssi: -40),
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(
      harness.ble.adsSeen,
      0,
      reason: 'the previous subscription was cancelled before the round reset',
    );
    expect(harness.events.last, isEmpty);

    harness.stopGate!.complete();
    await second;
    expect(
      harness.events.skip(emptyIndex + 1).every((list) => list.isEmpty),
      isTrue,
      reason: 'neither the late batch nor the previous round pending batch may '
          'surface after the new round started',
    );
    expect(harness.ble.adsSeen, 0);

    // The first batch of the new round leads immediately: the old window is
    // gone, not inherited.
    harness.emit([
      _advertisement(id: idD, services: [AnkerUuids.d3200Service], rssi: -30),
    ]);
    await _until(
      () => harness.events.last.map((device) => device.id).join(',') == idD,
      reason: 'the first batch of the new round delivered as a leading edge',
    );
    expect(harness.ble.adsSeen, 1);
    expect(
      harness.events.skip(emptyIndex + 1).where((list) => list.isNotEmpty).length,
      1,
      reason: 'only the new round device was delivered after the round reset',
    );

    expect(harness.order.last, 'platformStart');
    expect(
      harness.order.lastIndexOf('platformStop'),
      lessThan(harness.order.lastIndexOf('platformStart')),
      reason: 'the round stops the old platform scan before starting the new one',
    );
  });

  test('dispose while the round is being prepared leaves no scan', () async {
    final harness = _ScanHarness(interval: window);
    addTearDown(harness.dispose);

    harness.prepareGate = Completer<void>();
    final starting = harness.ble.startScan();
    await _until(() => harness.prepareCalls == 1);

    await harness.ble.dispose();
    expect(harness.done, isTrue, reason: 'dispose closes the result stream');

    harness.prepareGate!.complete();
    await starting;

    expect(
      harness.startCalls,
      0,
      reason: 'a round disposed during preparation must not reach the platform',
    );
    expect(
      harness.source.hasListener,
      isFalse,
      reason: 'and must not subscribe to the result source',
    );
    harness.emit([
      _advertisement(id: idA, services: [AnkerUuids.d3200Service], rssi: -60),
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(harness.events, isEmpty);
  });

  test('dispose while the platform scan is starting cleans it up', () async {
    final harness = _ScanHarness(interval: window);
    addTearDown(harness.dispose);

    harness.startGate = Completer<void>();
    final starting = harness.ble.startScan();
    await _until(
      () => harness.source.hasListener,
      reason: 'the round subscribing before the platform start',
    );

    await harness.ble.dispose();
    harness.startGate!.complete();
    await starting;

    expect(harness.startCalls, 1);
    expect(
      harness.stopCalls,
      greaterThanOrEqualTo(1),
      reason: 'the platform scan is stopped by dispose or by the post-start '
          'cleanup of the abandoned round',
    );
    expect(
      harness.source.hasListener,
      isFalse,
      reason: 'the subscription made before the start must be cancelled',
    );
  });

  test('the result source is the non-replaying transport scan stream', () {
    final source = File('lib/ble/ble_service.dart').readAsStringSync();
    final transport = File(
      'lib/ble/transport/method_channel_ble_transport.dart',
    ).readAsStringSync();
    expect(
      source,
      contains('debugScanResultSource?.call() ?? _transport.onScanResults'),
      reason: 'the service must consume the non-replaying port scan stream',
    );
    expect(
      source,
      isNot(contains('onScanResults.skip(')),
      reason: 'the port drops stale scan rounds itself; skip() would also '
          'hide results from a new round',
    );
    expect(
      transport,
      contains('scanId != currentId'),
      reason: 'the port must drop advertisements from an older scan round',
    );
    expect(
      source,
      isNot(contains('flutter_blue_plus')),
      reason: 'the Dart BLE layer must not depend on the retired plugin',
    );
    expect(
      source,
      isNot(contains('FlutterBluePlus')),
      reason: 'the Dart BLE layer must not depend on the retired plugin',
    );
    expect(
      transport,
      isNot(contains('flutter_blue_plus')),
      reason: 'the Dart BLE layer must not depend on the retired plugin',
    );
    expect(
      transport,
      isNot(contains('FlutterBluePlus')),
      reason: 'the Dart BLE layer must not depend on the retired plugin',
    );
  });
}

/// Wiring around one [BleService] instance: the platform seams record calls and
/// can be blocked, the result source is a controller the test can push into,
/// and every emitted scan list is captured in order.
class _ScanHarness {
  _ScanHarness({Duration? interval}) {
    if (interval != null) ble.scanResultsInterval = interval;
    ble.scanStopSettleDelay = Duration.zero;
    ble.debugPrepareScan = () async {
      prepareCalls++;
      final gate = prepareGate;
      if (gate != null) await gate.future;
    };
    ble.debugScanResultSource = () => source.stream;
    ble.debugPlatformStartScan = () async {
      startCalls++;
      order.add('platformStart');
      final gate = startGate;
      if (gate != null) await gate.future;
    };
    ble.debugPlatformStopScan = () async {
      stopCalls++;
      order.add('platformStop');
      final gate = stopGate;
      if (gate != null) await gate.future;
    };
    subscription = ble.scanResults.listen(
      events.add,
      onDone: () => done = true,
    );
  }

  final BleService ble = BleService();
  final StreamController<List<ScanResult>> source =
      StreamController<List<ScanResult>>.broadcast();
  final List<List<ScannedDevice>> events = <List<ScannedDevice>>[];
  final List<String> order = <String>[];

  late final StreamSubscription<List<ScannedDevice>> subscription;

  int prepareCalls = 0;
  int startCalls = 0;
  int stopCalls = 0;
  bool done = false;

  Completer<void>? prepareGate;
  Completer<void>? startGate;
  Completer<void>? stopGate;

  void emit(List<ScanResult> batch) {
    if (!source.isClosed) source.add(batch);
  }

  Future<void> dispose() async {
    _complete(prepareGate);
    _complete(startGate);
    _complete(stopGate);
    await subscription.cancel();
    if (!source.isClosed) await source.close();
    try {
      await ble.dispose().timeout(const Duration(seconds: 3));
    } catch (_) {
      // A failed assertion can leave the service half torn down; teardown must
      // not turn that into a second, misleading failure.
    }
  }

  static void _complete(Completer<void>? gate) {
    if (gate != null && !gate.isCompleted) gate.complete();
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
    remoteId: id,
    advertisementData: AdvertisementData(
      advName: name,
      txPowerLevel: null,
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
