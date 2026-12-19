// Leading + trailing merge used by the BLE scan and realtime progress streams.
//
// The throttle delivers the first value immediately (leading), keeps only the
// newest value while the window is open, and delivers that newest value when
// the window expires (trailing). A continuous producer therefore runs at a
// fixed cadence, and a quiet producer drops back to idle without leaving a
// timer behind.
//
// Every case runs on the fake clock (`tester.pump`) so no wall-clock sleep is
// involved, and a zone wrapper captures the real `Timer` handles so "idle"
// can be asserted as "no active timer", not just "nothing was delivered".

import 'dart:async';

import 'package:anker_recorder/ble/emit_throttle.dart';
import 'package:flutter_test/flutter_test.dart';

const Duration _interval = Duration(milliseconds: 100);

void main() {
  testWidgets('leading delivery opens a window; the newest value follows at '
      'expiry and an idle window closes without a delivery', (tester) async {
    final delivered = <int>[];
    final timers = <Timer>[];
    await runZoned(
      () async {
        final throttle = EmitThrottle<int>(
          interval: _interval,
          deliver: delivered.add,
        );

        throttle.submit(1);
        expect(delivered, <int>[1], reason: 'the first value leads immediately');
        expect(throttle.hasPending, isFalse);

        throttle.submit(2);
        throttle.submit(3);
        expect(
          delivered,
          <int>[1],
          reason: 'values offered while the window is open are held back',
        );
        expect(throttle.hasPending, isTrue);

        await tester.pump(const Duration(milliseconds: 99));
        expect(delivered, <int>[1], reason: 'the window is still open');

        await tester.pump(const Duration(milliseconds: 1));
        expect(
          delivered,
          <int>[1, 3],
          reason: 'the window delivers the newest value only (2 is superseded)',
        );
        expect(throttle.hasPending, isFalse);

        // The trailing delivery re-opened a window; nothing new arrived, so it
        // must expire silently and leave the throttle idle.
        await tester.pump(const Duration(milliseconds: 300));
        expect(delivered, <int>[1, 3]);
        expect(
          timers.where((timer) => timer.isActive),
          isEmpty,
          reason: 'an idle throttle must not keep a timer armed',
        );

        throttle.dispose();
      },
      zoneSpecification: _captureTimers(timers, _interval),
    );
  });

  testWidgets('a continuous producer is delivered on a fixed cadence', (
    tester,
  ) async {
    final delivered = <int>[];
    final timers = <Timer>[];
    await runZoned(
      () async {
        final throttle = EmitThrottle<int>(
          interval: _interval,
          deliver: delivered.add,
        );

        // 25 values, one every 10 ms: value 0 leads at t=0, then each window
        // expiry delivers the newest value offered inside it.
        for (var i = 0; i < 25; i++) {
          throttle.submit(i);
          await tester.pump(const Duration(milliseconds: 10));
        }
        expect(
          delivered,
          <int>[0, 9, 19],
          reason: 'three deliveries in the first 250 ms: leading plus two '
              'window expiries',
        );

        await tester.pump(const Duration(milliseconds: 50)); // t = 300 ms
        expect(
          delivered,
          <int>[0, 9, 19, 24],
          reason: 'the value offered last is delivered at the next expiry',
        );

        await tester.pump(const Duration(milliseconds: 300)); // t = 600 ms
        expect(delivered, <int>[0, 9, 19, 24], reason: 'no delivery after idle');
        expect(throttle.hasPending, isFalse);
        expect(timers.where((timer) => timer.isActive), isEmpty);

        throttle.dispose();
      },
      zoneSpecification: _captureTimers(timers, _interval),
    );
  });

  testWidgets('flushNow delivers the pending value, cancels the window and '
      'does not reopen it', (tester) async {
    final delivered = <int>[];
    final timers = <Timer>[];
    await runZoned(
      () async {
        final throttle = EmitThrottle<int>(
          interval: _interval,
          deliver: delivered.add,
        );

        throttle.submit(1); // leading
        throttle.submit(2); // pending
        throttle.flushNow();
        expect(delivered, <int>[1, 2]);
        expect(throttle.hasPending, isFalse);

        await tester.pump(const Duration(milliseconds: 300));
        expect(
          delivered,
          <int>[1, 2],
          reason: 'flushNow must cancel the window instead of scheduling another',
        );

        throttle.submit(3);
        expect(
          delivered,
          <int>[1, 2, 3],
          reason: 'with no window open the next value leads again',
        );

        throttle.dispose();
      },
      zoneSpecification: _captureTimers(timers, _interval),
    );
  });

  testWidgets('reset drops the pending value and leaves the throttle idle', (
    tester,
  ) async {
    final delivered = <int>[];
    final timers = <Timer>[];
    await runZoned(
      () async {
        final throttle = EmitThrottle<int>(
          interval: _interval,
          deliver: delivered.add,
        );

        throttle.submit(1); // leading
        throttle.submit(2); // pending
        throttle.reset();
        expect(throttle.hasPending, isFalse);

        await tester.pump(const Duration(milliseconds: 300));
        expect(
          delivered,
          <int>[1],
          reason: 'reset discards the pending value and never delivers it',
        );
        expect(
          timers.where((timer) => timer.isActive),
          isEmpty,
          reason: 'a reset throttle keeps no timer armed',
        );

        throttle.submit(3);
        expect(
          delivered,
          <int>[1, 3],
          reason: 'reset leaves no window, so the next value leads',
        );

        throttle.dispose();
      },
      zoneSpecification: _captureTimers(timers, _interval),
    );
  });

  testWidgets('dispose cancels the window and ignores later submits and '
      'flushes', (tester) async {
    final delivered = <int>[];
    final timers = <Timer>[];
    await runZoned(
      () async {
        final throttle = EmitThrottle<int>(
          interval: _interval,
          deliver: delivered.add,
        );

        throttle.submit(1); // leading
        throttle.submit(2); // pending
        throttle.dispose();
        expect(throttle.hasPending, isFalse);

        await tester.pump(const Duration(milliseconds: 300));
        expect(delivered, <int>[1], reason: 'dispose drops the pending value');

        throttle.submit(3);
        throttle.flushNow();
        expect(
          delivered,
          <int>[1],
          reason: 'a disposed throttle never delivers again',
        );
        expect(timers.where((timer) => timer.isActive), isEmpty);
      },
      zoneSpecification: _captureTimers(timers, _interval),
    );
  });
}

/// Captures the one-shot timers the throttle creates for [interval], so a test
/// can assert that an idle or disposed throttle left none of them armed.
ZoneSpecification _captureTimers(List<Timer> sink, Duration interval) {
  return ZoneSpecification(
    createTimer: (self, parent, zone, duration, callback) {
      final timer = parent.createTimer(zone, duration, callback);
      if (duration == interval) sink.add(timer);
      return timer;
    },
  );
}
