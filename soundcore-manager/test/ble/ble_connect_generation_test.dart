// Connect generation: a teardown must never be undone by a late retry.
//
// `BleService.connect` retries four times. A `disconnect()` that lands while an
// attempt (or its backoff) is still running used to be invisible to the retry
// loop, so the loop reconnected the peripheral the user had just torn down and
// broadcast `true` for a link nobody owned — a zombie connection that then kept
// fighting the next explicit connect. Every attempt now carries a monotonic
// generation: a newer generation (a fresh `connect()` or a `disconnect()`)
// makes the old attempt abandon at its next checkpoint, and `true` is published
// only for a link that is still that generation's, still up and still has a
// write characteristic.
//
// These are host tests: the private attempt body is replaced through the
// `debugConnectOnce` seam, so no platform channel, device or port is touched.

import 'dart:async';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:flutter_test/flutter_test.dart';

const _remoteId = 'test-remote-id';

/// Waits for [predicate] with a real-time bound.
Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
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

/// Collects every broadcast connection event.
List<bool> _recordConnection(BleService service) {
  final events = <bool>[];
  final sub = service.connectionState.listen(events.add);
  addTearDown(sub.cancel);
  return events;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a disconnect inside an attempt aborts the retry loop', () async {
    final service = BleService()..connectSettleDelay = Duration.zero;
    addTearDown(service.dispose);
    final events = _recordConnection(service);
    final attempts = <int>[];

    service.debugConnectOnce = (device, attempt, maxAttempts) async {
      attempts.add(attempt);
      // The user tears the link down while this attempt is still opening it.
      await service.disconnect();
    };

    await service.connect(_remoteId);
    await Future<void>.delayed(Duration.zero);

    expect(
      attempts,
      [1],
      reason: 'a disconnect cancels the remaining retries',
    );
    expect(
      events,
      [false],
      reason: 'the teardown is reported once; no attempt may publish true',
    );
    expect(service.isConnected, isFalse);
    expect(service.device, isNull);
    expect(service.isConnecting, isFalse);
  });

  test('a disconnect after a thrown attempt aborts before the backoff',
      () async {
    final service = BleService()..connectSettleDelay = Duration.zero;
    addTearDown(service.dispose);
    final events = _recordConnection(service);
    final attempts = <int>[];
    var retryDelays = 0;

    service.debugRetryDelay = (_) {
      retryDelays++;
      // Long enough that a wrongly armed retry would hang the test.
      return const Duration(seconds: 30);
    };
    service.debugConnectOnce = (device, attempt, maxAttempts) async {
      attempts.add(attempt);
      await service.disconnect();
      throw StateError('boom');
    };

    await service.connect(_remoteId);
    await Future<void>.delayed(Duration.zero);

    expect(attempts, [1]);
    expect(
      retryDelays,
      0,
      reason: 'a superseded attempt must not arm another retry',
    );
    expect(events, isNot(contains(true)));
    expect(service.isConnected, isFalse);
  });

  test('four failed attempts end in one friendly error and a clean state',
      () async {
    final service = BleService()..connectSettleDelay = Duration.zero;
    addTearDown(service.dispose);
    final events = _recordConnection(service);
    final attempts = <int>[];

    service.debugRetryDelay = (_) => Duration.zero;
    service.debugConnectOnce = (device, attempt, maxAttempts) async {
      attempts.add(attempt);
      throw StateError('boom');
    };

    await expectLater(
      service.connect(_remoteId),
      throwsA(isA<StateError>()),
    );
    await Future<void>.delayed(Duration.zero);

    expect(attempts, [1, 2, 3, 4]);
    expect(
      events,
      isNot(contains(true)),
      reason: 'a failed ladder never publishes a connection',
    );
    expect(service.isConnected, isFalse);
    expect(service.device, isNull);
    expect(service.isConnecting, isFalse);
  });

  test('a queued connect request is cancelled by disconnect', () async {
    final service = BleService()..connectSettleDelay = Duration.zero;
    addTearDown(service.dispose);
    final events = _recordConnection(service);
    final attempts = <int>[];
    final gate = Completer<void>();

    service.debugConnectOnce = (device, attempt, maxAttempts) async {
      attempts.add(attempt);
      await gate.future;
    };

    final first = service.connect(_remoteId);
    await _until(() => attempts.isNotEmpty, reason: 'the first attempt starts');

    // A second request while the first is still in flight waits for it. It must
    // not become a fresh attempt that reconnects a device the user is about to
    // disconnect.
    final second = service.connect(_remoteId);
    await Future<void>.delayed(const Duration(milliseconds: 150));

    final disconnected = service.disconnect();
    await expectLater(
      second,
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('取消'),
        ),
      ),
    );

    gate.complete();
    await expectLater(first, completes);
    await disconnected;

    expect(
      attempts,
      [1],
      reason: 'the queued request must never reach the BLE layer',
    );
    expect(events, isNot(contains(true)));
    expect(service.isConnected, isFalse);
  });

  test('the settle delay is the only pre-attempt wait', () async {
    final service = BleService()..connectSettleDelay = Duration.zero;
    addTearDown(service.dispose);
    final attempts = <int>[];

    service.debugConnectOnce = (device, attempt, maxAttempts) async {
      attempts.add(attempt);
    };

    final watch = Stopwatch()..start();
    await service.connect(_remoteId);
    watch.stop();

    expect(attempts, [1]);
    expect(
      watch.elapsed,
      lessThan(const Duration(seconds: 2)),
      reason: 'with the settle seam at zero nothing else may block the attempt',
    );
    expect(service.isConnected, isFalse, reason: 'no link was established');
  });

  test('a disconnect while the connect waits for the settle delay aborts it',
      () async {
    // The settle delay is a real await inside `connect()` before the first
    // attempt; a teardown during it must be observed as well.
    final service = BleService()
      ..connectSettleDelay = const Duration(milliseconds: 80);
    addTearDown(service.dispose);
    final events = _recordConnection(service);
    final attempts = <int>[];

    service.debugConnectOnce = (device, attempt, maxAttempts) async {
      attempts.add(attempt);
    };

    final connecting = service.connect(_remoteId);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await service.disconnect();
    await connecting;
    await Future<void>.delayed(Duration.zero);

    expect(attempts, isEmpty, reason: 'no attempt may start after the teardown');
    expect(events, isNot(contains(true)));
    expect(service.isConnected, isFalse);
  });
}
