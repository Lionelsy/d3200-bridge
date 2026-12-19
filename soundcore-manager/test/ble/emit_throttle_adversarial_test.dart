// Adversarial timing cases for the leading + trailing merge throttle.
//
// The main throttle suite covers one window at a time. This file attacks the
// state transitions a straightforward implementation gets wrong: flushing an
// open window when nothing is pending, leading again immediately after a flush,
// a value offered on the last tick of a window, the window a trailing delivery
// must reopen for a continuous producer, resetting that reopened window, and
// disposing twice or from an empty open window.
//
// Every case runs on the fake clock (`tester.pump`) and captures the throttle
// timers in a zone, so "idle" means no timer is active rather than merely "no
// delivery happened yet".

import 'dart:async';

import 'package:anker_recorder/ble/emit_throttle.dart';
import 'package:flutter_test/flutter_test.dart';

const Duration _interval = Duration(milliseconds: 100);

void main() {
  testWidgets(
    'flushNow cancels an open window with nothing pending and the next submit '
    'leads',
    (tester) async {
      final delivered = <int>[];
      final timers = <Timer>[];
      await runZoned(() async {
        final throttle = EmitThrottle<int>(
          interval: _interval,
          deliver: delivered.add,
        );

        throttle.submit(1);
        expect(delivered, <int>[1]);
        throttle.flushNow();
        expect(delivered, <int>[
          1,
        ], reason: 'there is no pending value to deliver');
        expect(throttle.hasPending, isFalse);

        throttle.submit(2);
        expect(
          delivered,
          <int>[1, 2],
          reason:
              'flushNow cancelled the open window, so the next submit '
              'leads immediately',
        );

        await tester.pump(const Duration(milliseconds: 300));
        expect(delivered, <int>[1, 2]);
        expect(
          timers.where((timer) => timer.isActive),
          isEmpty,
          reason: 'an empty window expires and leaves no timer armed',
        );
        throttle.dispose();
      }, zoneSpecification: _captureTimers(timers, _interval));
    },
  );

  testWidgets(
    'flushNow with a pending value delivers once and does not reopen the '
    'window',
    (tester) async {
      final delivered = <int>[];
      final timers = <Timer>[];
      await runZoned(() async {
        final throttle = EmitThrottle<int>(
          interval: _interval,
          deliver: delivered.add,
        );

        throttle.submit(1);
        throttle.submit(2);
        throttle.flushNow();
        expect(delivered, <int>[1, 2]);
        expect(throttle.hasPending, isFalse);

        throttle.submit(3);
        expect(delivered, <int>[
          1,
          2,
          3,
        ], reason: 'flushNow must not leave a window open that would hold 3');

        await tester.pump(const Duration(milliseconds: 300));
        expect(delivered, <int>[1, 2, 3]);
        expect(timers.where((timer) => timer.isActive), isEmpty);
        throttle.dispose();
      }, zoneSpecification: _captureTimers(timers, _interval));
    },
  );

  testWidgets(
    'a value submitted on the last tick of the window is delivered at expiry',
    (tester) async {
      final delivered = <int>[];
      final timers = <Timer>[];
      await runZoned(() async {
        final throttle = EmitThrottle<int>(
          interval: _interval,
          deliver: delivered.add,
        );

        throttle.submit(1);
        await tester.pump(const Duration(milliseconds: 99));
        throttle.submit(2);
        expect(delivered, <int>[
          1,
        ], reason: 'the window is still open one tick before expiry');
        expect(throttle.hasPending, isTrue);

        await tester.pump(const Duration(milliseconds: 1));
        expect(delivered, <int>[
          1,
          2,
        ], reason: 'the value offered before expiry is the trailing delivery');
        expect(throttle.hasPending, isFalse);

        await tester.pump(const Duration(milliseconds: 200));
        expect(delivered, <int>[1, 2]);
        expect(timers.where((timer) => timer.isActive), isEmpty);
        throttle.dispose();
      }, zoneSpecification: _captureTimers(timers, _interval));
    },
  );

  testWidgets(
    'a trailing delivery reopens the window so the next submit waits for the '
    'next tick',
    (tester) async {
      final delivered = <int>[];
      final timers = <Timer>[];
      await runZoned(() async {
        final throttle = EmitThrottle<int>(
          interval: _interval,
          deliver: delivered.add,
        );

        throttle.submit(1);
        throttle.submit(2);
        await tester.pump(const Duration(milliseconds: 100));
        expect(delivered, <int>[1, 2]);

        throttle.submit(3);
        expect(
          delivered,
          <int>[1, 2],
          reason:
              'the trailing delivery reopened the window, keeping a '
              'continuous producer on the fixed cadence',
        );
        expect(throttle.hasPending, isTrue);

        await tester.pump(const Duration(milliseconds: 100));
        expect(delivered, <int>[1, 2, 3]);

        throttle.submit(4);
        expect(delivered, <int>[
          1,
          2,
          3,
        ], reason: 'every trailing delivery reopens exactly one window');
        await tester.pump(const Duration(milliseconds: 100));
        expect(delivered, <int>[1, 2, 3, 4]);

        await tester.pump(const Duration(milliseconds: 300));
        expect(delivered, <int>[1, 2, 3, 4]);
        expect(throttle.hasPending, isFalse);
        expect(timers.where((timer) => timer.isActive), isEmpty);
        throttle.dispose();
      }, zoneSpecification: _captureTimers(timers, _interval));
    },
  );

  testWidgets('reset clears a window reopened by a trailing delivery', (
    tester,
  ) async {
    final delivered = <int>[];
    final timers = <Timer>[];
    await runZoned(() async {
      final throttle = EmitThrottle<int>(
        interval: _interval,
        deliver: delivered.add,
      );

      throttle.submit(1);
      throttle.submit(2);
      await tester.pump(const Duration(milliseconds: 100));
      expect(delivered, <int>[1, 2]);

      throttle.reset();
      expect(throttle.hasPending, isFalse);

      throttle.submit(3);
      expect(delivered, <int>[
        1,
        2,
        3,
      ], reason: 'reset closed the reopened window, so 3 leads immediately');

      await tester.pump(const Duration(milliseconds: 300));
      expect(delivered, <int>[1, 2, 3]);
      expect(timers.where((timer) => timer.isActive), isEmpty);
      throttle.dispose();
    }, zoneSpecification: _captureTimers(timers, _interval));
  });

  testWidgets(
    'dispose is idempotent and ignores later reset, flushNow and submit calls',
    (tester) async {
      final delivered = <int>[];
      final timers = <Timer>[];
      await runZoned(() async {
        final first = EmitThrottle<int>(
          interval: _interval,
          deliver: delivered.add,
        );
        first.submit(1);
        first.submit(2);
        first.dispose();
        first.dispose();
        first.reset();
        first.flushNow();
        first.submit(3);
        expect(delivered, <int>[1]);
        expect(first.hasPending, isFalse);

        await tester.pump(const Duration(milliseconds: 300));
        expect(delivered, <int>[1]);
        expect(timers.where((timer) => timer.isActive), isEmpty);

        // Disposing an open window with nothing pending must cancel that
        // window too, not just a pending value.
        final second = EmitThrottle<int>(
          interval: _interval,
          deliver: delivered.add,
        );
        second.submit(4);
        expect(delivered, <int>[1, 4]);
        second.dispose();
        second.submit(5);
        await tester.pump(const Duration(milliseconds: 300));
        expect(
          delivered,
          <int>[1, 4],
          reason:
              'after dispose neither the open window nor a new submit '
              'may deliver',
        );
        expect(timers.where((timer) => timer.isActive), isEmpty);
      }, zoneSpecification: _captureTimers(timers, _interval));
    },
  );
}

/// Captures the one-shot timers the throttle creates for [interval] so a test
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
