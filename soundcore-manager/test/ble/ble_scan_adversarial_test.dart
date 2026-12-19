// Adversarial cases for the BLE scan round pipeline.
//
// `ble_scan_batch_test.dart` covers the documented round assembly once. This
// file attacks the boundaries around it: a same-turn burst of batches that must
// merge into one trailing full list, an empty platform batch that must not open
// the throttle window, a platform stop that throws, dispose while a new round
// is waiting on the platform stop or on the previous subscription's cancellation,
// a batch queued in the same turn as dispose, starting after dispose, and a
// subclass that overrides the writable `adsSeen` accessor pair.
//
// Every case drives the real `startScan()` / `stopScan()` / `dispose()` path and
// replaces only the FlutterBluePlus calls through the service's test seams.

import 'dart:async';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/uuids.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';

const String _idA = 'AA:BB:CC:DD:EE:11';
const String _idB = 'AA:BB:CC:DD:EE:12';
const String _idC = 'AA:BB:CC:DD:EE:13';

const Duration _window = Duration(milliseconds: 120);

void main() {
  test('a burst of batches delivered in one turn leads once and trails the '
      'merged full list', () async {
    const interval = Duration(milliseconds: 150);
    final control = _TimerControl([interval]);
    await _inControlledZone(control, () async {
      final harness = _ScanHarness(interval: interval);
      try {
        await harness.ble.startScan().timeout(const Duration(seconds: 2));
        await pumpEventQueue();
        expect(harness.events, hasLength(1), reason: 'round opening');

        // Three platform batches handed over before the event loop can deliver
        // any of them: only the first may lead; the trailing edge must carry
        // the merged state of all three, not just the last batch.
        harness.emit([
          _advertisement(
            id: _idA,
            services: [AnkerUuids.d3200Service],
            rssi: -60,
          ),
        ]);
        harness.emit([
          _advertisement(
            id: _idB,
            services: [AnkerUuids.d3200Service],
            rssi: -40,
          ),
        ]);
        harness.emit([_advertisement(id: _idC, name: 'Keyboard', rssi: -30)]);
        await pumpEventQueue();

        expect(harness.events, hasLength(2));
        expect(
          harness.events[1].map((device) => device.id),
          [_idA],
          reason: 'only the first processed batch leads inside the window',
        );
        expect(harness.ble.adsSeen, 3,
            reason: 'all three peripherals were seen');
        expect(
          control.created(interval),
          1,
          reason: 'the leading batch opens exactly one throttle window',
        );
        expect(control.active(interval), 1);

        final trailing = control.fireNext(interval);
        await pumpEventQueue();
        expect(harness.events, hasLength(3));
        expect(
          harness.events.last.map((device) => device.id),
          [_idB, _idA],
          reason:
              'the trailing edge carries every parsed device from the burst, '
              'D3200 first and sorted by descending rssi',
        );
        expect(trailing.isActive, isFalse);
        expect(
          control.created(interval),
          2,
          reason: 'the trailing delivery reopens the window',
        );
        expect(control.active(interval), 1);

        final emptyWindow = control.fireNext(interval);
        await pumpEventQueue();
        expect(emptyWindow.isActive, isFalse);
        expect(
          harness.events,
          hasLength(3),
          reason:
              'the empty reopened window after the trailing edge delivers '
              'nothing',
        );
        expect(control.active(interval), 0);
        expect(control.created(interval), 2);
        expect(control.activeTimers, isEmpty);
      } finally {
        await harness.dispose();
      }
    });
  });

  test('an empty platform batch does not open the throttle window', () async {
    const interval = Duration(milliseconds: 400);
    final control = _TimerControl([interval]);
    await _inControlledZone(control, () async {
      final harness = _ScanHarness(interval: interval);
      try {
        await harness.ble.startScan().timeout(const Duration(seconds: 2));
        await pumpEventQueue();
        expect(harness.events, hasLength(1), reason: 'round opening');

        harness.emit(const <ScanResult>[]);
        await pumpEventQueue();
        expect(harness.events, hasLength(1));
        expect(harness.ble.adsSeen, 0);
        expect(
          control.created(interval),
          0,
          reason: 'an empty batch must not arm a throttle window',
        );
        expect(control.active(interval), 0);

        harness.emit([
          _advertisement(
            id: _idA,
            services: [AnkerUuids.d3200Service],
            rssi: -50,
          ),
        ]);
        await pumpEventQueue();
        expect(
          harness.events,
          hasLength(2),
          reason:
              'the first real batch leads immediately without waiting for '
              'the next window expiry',
        );
        expect(harness.events.last.single.id, _idA);
        expect(harness.ble.adsSeen, 1);
        expect(control.created(interval), 1);
        expect(control.active(interval), 1);

        // Expiring the window with nothing pending delivers no extra batch and
        // leaves no freshly reopened window.
        control.fireNext(interval);
        await pumpEventQueue();
        expect(harness.events, hasLength(2));
        expect(control.active(interval), 0);
        expect(control.created(interval), 1);
        expect(control.activeTimers, isEmpty);
      } finally {
        await harness.dispose();
      }
    });
  });

  test('stopScan still flushes the pending batch and detaches the source when '
      'the platform stop throws', () async {
    final control = _TimerControl([_window]);
    await _inControlledZone(control, () async {
      final harness = _ScanHarness(interval: _window);
      harness.ble.debugPlatformStopScan = () async {
        harness.stopCalls++;
        harness.order.add('platformStop');
        throw StateError('platform stop unavailable');
      };
      try {
        await harness.ble.startScan().timeout(const Duration(seconds: 2));
        await pumpEventQueue();
        expect(
          harness.events,
          hasLength(1),
          reason: 'round opening despite a failing platform stop',
        );
        expect(harness.startCalls, 1);

        harness.emit([
          _advertisement(
            id: _idA,
            services: [AnkerUuids.d3200Service],
            rssi: -60,
          ),
        ]);
        await pumpEventQueue();
        expect(harness.events, hasLength(2));
        expect(control.created(_window), 1);
        expect(control.active(_window), 1);

        harness.emit([
          _advertisement(
            id: _idB,
            services: [AnkerUuids.d3200Service],
            rssi: -50,
          ),
        ]);
        await pumpEventQueue();
        expect(harness.ble.adsSeen, 2);
        expect(
          harness.events,
          hasLength(2),
          reason: 'the second batch is held inside the open window',
        );
        expect(control.active(_window), 1);
        expect(control.created(_window), 1);

        await harness.ble.stopScan().timeout(const Duration(seconds: 2));
        await pumpEventQueue();
        expect(
          harness.events.last.map((device) => device.id).toSet(),
          {_idA, _idB},
          reason: 'a throwing platform stop must not lose the pending batch',
        );
        expect(
          harness.sources.last.hasListener,
          isFalse,
          reason:
              'the result subscription is cancelled even when the '
              'platform stop fails',
        );
        expect(
          control.active(_window),
          0,
          reason: 'flushing the pending batch cancels the window timer',
        );
        expect(control.created(_window), 1);
        expect(control.activeTimers, isEmpty);

        final delivered = harness.events.length;
        harness.emit([
          _advertisement(
            id: _idC,
            services: [AnkerUuids.d3200Service],
            rssi: -40,
          ),
        ]);
        await pumpEventQueue();
        expect(harness.events, hasLength(delivered));
        expect(harness.ble.adsSeen, 2);
        expect(control.created(_window), 1);
      } finally {
        await harness.dispose();
      }
    });
  });

  test('dispose while the next round waits on the platform stop leaves no new '
      'subscription or scan', () async {
    final harness = _ScanHarness(interval: _window);
    addTearDown(harness.dispose);

    await harness.ble.startScan().timeout(const Duration(seconds: 2));
    await _until(() => harness.events.length == 1);
    expect(harness.startCalls, 1);
    expect(harness.sourceOpens, 1);

    final stopGate = Completer<void>();
    harness.nextStopGate = stopGate;
    final second = harness.ble.startScan();
    await _until(
      () => harness.stopCalls == 2,
      reason: 'the second round reaching the platform stop',
    );
    await _until(
      () => harness.events.length == 2 && harness.events.last.isEmpty,
      reason: 'the second round announcing itself before the stop settles',
    );
    final beforeDispose = harness.events.length;

    await harness.ble.dispose().timeout(const Duration(seconds: 2));
    expect(harness.done, isTrue);

    stopGate.complete();
    await second.timeout(const Duration(seconds: 2));

    expect(
      harness.startCalls,
      1,
      reason:
          'a round disposed during its stop wait must not start the '
          'platform scan',
    );
    expect(
      harness.sourceOpens,
      1,
      reason:
          'a round disposed during its stop wait must not subscribe to '
          'the result source',
    );
    expect(harness.sources.first.hasListener, isFalse);
    expect(harness.ble.adsSeen, 0);

    await pumpEventQueue();
    expect(
      harness.events,
      hasLength(beforeDispose),
      reason: 'no scan event may be delivered after dispose',
    );
  });

  test('dispose while the previous subscription is still cancelling prevents '
      'the new round from starting', () async {
    final harness = _ScanHarness(interval: _window, gatedCancelSource: true);
    addTearDown(harness.dispose);

    await harness.ble.startScan().timeout(const Duration(seconds: 2));
    await _until(() => harness.events.length == 1);
    expect(harness.sourceOpens, 1);
    expect(harness.sources.first.hasListener, isTrue);

    harness.cancelGate = Completer<void>();
    harness.cancelEntered = Completer<void>();
    final second = harness.ble.startScan();
    await _until(
      () => harness.cancelEntered!.isCompleted,
      reason: 'the second round cancelling the old subscription first',
    );
    expect(
      harness.events,
      hasLength(1),
      reason:
          'the new round must not clear state or announce itself before '
          'the old subscription is cancelled',
    );

    await harness.ble.dispose().timeout(const Duration(seconds: 2));
    expect(harness.done, isTrue);

    harness.cancelGate!.complete();
    await second.timeout(const Duration(seconds: 2));

    expect(harness.prepareCalls, 2);
    expect(
      harness.events,
      hasLength(1),
      reason: 'after dispose the cancelled round never announces itself',
    );
    expect(
      harness.startCalls,
      1,
      reason: 'the aborted round must not start the platform scan',
    );
    expect(harness.sourceOpens, 1);
    expect(harness.sources.first.hasListener, isFalse);
    expect(harness.ble.adsSeen, 0);
  });

  test(
    'a batch queued in the same turn as dispose is never processed',
    () async {
      final control = _TimerControl([_window]);
      await _inControlledZone(control, () async {
        final harness = _ScanHarness(interval: _window);
        try {
          await harness.ble.startScan().timeout(const Duration(seconds: 2));
          await pumpEventQueue();
          expect(harness.events, hasLength(1));

          harness.emit([
            _advertisement(
              id: _idA,
              services: [AnkerUuids.d3200Service],
              rssi: -60,
            ),
          ]);
          await harness.ble.dispose().timeout(const Duration(seconds: 2));
          await pumpEventQueue();
          expect(harness.events, hasLength(1));
          expect(
            harness.ble.adsSeen,
            0,
            reason:
                'an event that reaches the handler after dispose is dropped '
                'before counting or parsing',
          );
          expect(harness.done, isTrue);
          expect(
            control.created(_window),
            0,
            reason: 'the dropped batch never opened a throttle window',
          );
          expect(control.active(_window), 0);
          expect(control.activeTimers, isEmpty);
        } finally {
          await harness.dispose();
        }
      });
    },
  );

  test(
    'a subclass override of the writable adsSeen accessors is honored',
    () async {
      final ble = _OverridingBleService();
      final harness = _ScanHarness(ble: ble, interval: _window);
      addTearDown(harness.dispose);

      await ble.startScan().timeout(const Duration(seconds: 2));
      await _until(() => harness.events.length == 1);

      final repeated = _advertisement(
        id: _idA,
        services: [AnkerUuids.d3200Service],
        rssi: -60,
      );
      harness.emit([repeated, repeated]);
      await _until(() => harness.events.length == 2);
      expect(
        ble.backing,
        1,
        reason:
            'the service writes the count through the overridable accessors',
      );

      harness.emit([
        _advertisement(
          id: _idB,
          services: [AnkerUuids.d3200Service],
          rssi: -50,
        ),
      ]);
      await _until(() => ble.backing == 2);

      await ble.startScan().timeout(const Duration(seconds: 2));
      await _until(() => harness.events.last.isEmpty);
      expect(
        ble.backing,
        0,
        reason: 'a new round resets the count through the same accessor pair',
      );
    },
  );

  test('startScan after dispose is a no-op', () async {
    final harness = _ScanHarness(interval: _window);
    addTearDown(harness.dispose);

    await harness.ble.dispose().timeout(const Duration(seconds: 2));
    expect(harness.done, isTrue);
    final stopsAfterDispose = harness.stopCalls;

    await harness.ble.startScan().timeout(const Duration(seconds: 1));

    expect(harness.prepareCalls, 0);
    expect(harness.startCalls, 0);
    expect(harness.sourceOpens, 0);
    expect(harness.stopCalls, stopsAfterDispose);
    expect(harness.events, isEmpty);
  });
}

/// Service whose `adsSeen` field is overridden by an explicit accessor pair, as
/// a subclass may do; every count change must go through those accessors.
class _OverridingBleService extends BleService {
  int backing = 0;

  @override
  int get adsSeen => backing;

  @override
  set adsSeen(int value) => backing = value;
}

/// Wiring around one [BleService]: the platform seams record calls and can be
/// blocked, each round gets its own result source, and every emitted scan list
/// is captured in order.
class _ScanHarness {
  _ScanHarness({
    BleService? ble,
    Duration? interval,
    this.gatedCancelSource = false,
  }) : ble = ble ?? BleService() {
    if (interval != null) this.ble.scanResultsInterval = interval;
    this.ble.scanStopSettleDelay = Duration.zero;
    this.ble.debugPrepareScan = () async {
      prepareCalls++;
      final gate = prepareGate;
      if (gate != null) await gate.future;
    };
    this.ble.debugScanResultSource = _openSource;
    this.ble.debugPlatformStartScan = () async {
      startCalls++;
      order.add('platformStart');
      final gate = startGate;
      if (gate != null) await gate.future;
    };
    this.ble.debugPlatformStopScan = () async {
      stopCalls++;
      order.add('platformStop');
      final gate = nextStopGate;
      if (gate != null) {
        nextStopGate = null;
        activeStopGate = gate;
        await gate.future;
        if (identical(activeStopGate, gate)) activeStopGate = null;
      }
    };
    subscription = this.ble.scanResults.listen(
      events.add,
      onDone: () => done = true,
    );
  }

  final BleService ble;
  final bool gatedCancelSource;
  final List<StreamController<List<ScanResult>>> sources = [];
  final List<List<ScannedDevice>> events = <List<ScannedDevice>>[];
  final List<String> order = <String>[];

  late final StreamSubscription<List<ScannedDevice>> subscription;

  int prepareCalls = 0;
  int startCalls = 0;
  int stopCalls = 0;
  int sourceOpens = 0;
  bool done = false;

  Completer<void>? prepareGate;
  Completer<void>? startGate;
  Completer<void>? nextStopGate;
  Completer<void>? activeStopGate;
  Completer<void>? cancelGate;
  Completer<void>? cancelEntered;

  Stream<List<ScanResult>> _openSource() {
    sourceOpens++;
    final controller = gatedCancelSource
        ? StreamController<List<ScanResult>>(onCancel: _onSourceCancel)
        : StreamController<List<ScanResult>>.broadcast();
    sources.add(controller);
    return controller.stream;
  }

  FutureOr<void> _onSourceCancel() {
    final gate = cancelGate;
    if (gate == null) return Future<void>.value();
    final entered = cancelEntered;
    if (entered != null && !entered.isCompleted) entered.complete();
    return gate.future;
  }

  void emit(List<ScanResult> batch) {
    if (sources.isEmpty) return;
    final source = sources.last;
    if (!source.isClosed) source.add(batch);
  }

  Future<void> dispose() async {
    _complete(prepareGate);
    _complete(startGate);
    _complete(nextStopGate);
    _complete(activeStopGate);
    _complete(cancelGate);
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

/// One-shot timer created inside [_TimerControl]'s zone that fires only when
/// the test explicitly calls [_TimerControl.fireNext].
class _ManualTimer implements Timer {
  _ManualTimer(this.duration, this._callback, this._zone);

  final Duration duration;
  final void Function() _callback;
  final Zone _zone;
  bool _active = true;
  int _tick = 0;

  @override
  bool get isActive => _active;

  @override
  int get tick => _tick;

  @override
  void cancel() {
    _active = false;
  }

  void fire() {
    if (!_active) {
      throw StateError('controlled timer $duration is no longer active');
    }
    _active = false;
    _tick++;
    _zone.run(_callback);
  }
}

/// Intercepts only the exact controlled durations (the injected throttle
/// window), delegating every other timer to the parent zone. Tests assert the
/// created/active counts directly and drive window expiry with [fireNext].
class _TimerControl {
  _TimerControl(Iterable<Duration> controlled)
      : _controlled = controlled.toSet();

  final Set<Duration> _controlled;
  final List<_ManualTimer> _created = <_ManualTimer>[];

  ZoneSpecification get zoneSpecification => ZoneSpecification(
    createTimer: (self, parent, zone, duration, callback) {
      if (!_controlled.contains(duration)) {
        return parent.createTimer(zone, duration, callback);
      }
      final timer = _ManualTimer(duration, callback, zone);
      _created.add(timer);
      return timer;
    },
  );

  Iterable<_ManualTimer> createdFor(Duration duration) =>
      _created.where((timer) => timer.duration == duration);

  int created(Duration duration) => createdFor(duration).length;

  int active(Duration duration) =>
      createdFor(duration).where((timer) => timer.isActive).length;

  List<_ManualTimer> get activeTimers =>
      _created.where((timer) => timer.isActive).toList(growable: false);

  _ManualTimer fireNext(Duration duration) {
    for (final timer in createdFor(duration)) {
      if (timer.isActive) {
        timer.fire();
        return timer;
      }
    }
    fail('no active controlled timer for $duration');
  }

  void cancelAll() {
    for (final timer in _created) {
      timer.cancel();
    }
  }
}

Future<void> _inControlledZone(
  _TimerControl control,
  Future<void> Function() body,
) async {
  try {
    await runZoned<Future<void>>(
      () => body(),
      zoneSpecification: control.zoneSpecification,
    );
  } finally {
    control.cancelAll();
  }
}
