// BLE connect serialization and cancellation edge cases.
//
// `BleService.connect` allows only one attempt at a time. A second request
// arriving while one is in flight waits for it instead of racing the GATT
// link: if the first attempt fails, the queued request must run its own fresh
// retry ladder; if the first attempt linked the same remote id, the queued
// request is already satisfied; if it linked a different id, a new attempt
// starts. A `disconnect()` must cancel every queued waiter and prevent the
// superseded attempt from publishing `true`.
//
// Host tests: the private attempt body is replaced with `debugConnectOnce`
// and the platform stop/disconnect calls with the service's test seams, so no
// platform channel, radio or device is touched.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:flutter_test/flutter_test.dart';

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

/// A service with zero settle/retry waits and inert platform teardown seams.
BleService _service() {
  final service = BleService()
    ..connectSettleDelay = Duration.zero
    ..scanStopSettleDelay = Duration.zero
    ..debugRetryDelay = ((_) => Duration.zero)
    ..debugPlatformStopScan = (() async {})
    ..debugPlatformDisconnect = ((_) async {});
  addTearDown(service.dispose);
  return service;
}

/// A service that reports an established link (the attempt body is injected so
/// no real GATT characteristic can be created).
class _ConnectedBle extends BleService {
  _ConnectedBle() {
    connectSettleDelay = Duration.zero;
    scanStopSettleDelay = Duration.zero;
    debugRetryDelay = (_) => Duration.zero;
    debugPlatformStopScan = () async {};
    debugPlatformDisconnect = (_) async {};
  }

  @override
  bool get isConnected => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a queued connect re-runs the full retry ladder after the first one '
      'fails', () async {
    final service = _service();
    final events = _recordConnection(service);
    final attempts = <int>[];
    final gate = Completer<void>();
    var gated = false;

    service.debugConnectOnce = (device, attempt, maxAttempts) async {
      attempts.add(attempt);
      if (!gated) {
        gated = true;
        await gate.future;
      }
      throw StateError('boom');
    };

    final first = service.connect('AA:BB:CC:DD:EE:01');
    final firstResult = expectLater(first, throwsA(isA<StateError>()));
    await _until(
      () => attempts.isNotEmpty,
      reason: 'the first connect entering its attempt ladder',
    );

    final second = service.connect('AA:BB:CC:DD:EE:01');
    final secondResult = expectLater(second, throwsA(isA<StateError>()));
    // Let the queued request enter its wait loop before the first finishes.
    await Future<void>.delayed(Duration.zero);

    gate.complete();
    await firstResult;
    await secondResult;
    await Future<void>.delayed(Duration.zero);

    expect(
      attempts,
      <int>[1, 2, 3, 4, 1, 2, 3, 4],
      reason: 'the queued request must run its own complete ladder, not '
          'inherit the failed attempt or be mistaken for a cancellation',
    );
    expect(events, isNot(contains(true)));
    expect(service.isConnected, isFalse);
    expect(service.device, isNull);
    expect(service.isConnecting, isFalse);
  });

  test('a queued connect for the already connected remote id returns without '
      'a new attempt', () async {
    final service = _ConnectedBle();
    addTearDown(service.dispose);
    final events = _recordConnection(service);
    final attempts = <int>[];
    final gate = Completer<void>();
    var gated = false;

    service.debugConnectOnce = (device, attempt, maxAttempts) async {
      attempts.add(attempt);
      if (!gated) {
        gated = true;
        await gate.future;
      }
    };

    final first = service.connect('same-id');
    final firstResult = expectLater(first, completes);
    await _until(
      () => attempts.isNotEmpty,
      reason: 'the first connect entering its attempt ladder',
    );

    final second = service.connect('same-id');
    final secondResult = expectLater(second, completes);
    await Future<void>.delayed(Duration.zero);

    gate.complete();
    await firstResult;
    await secondResult;
    await Future<void>.delayed(Duration.zero);

    expect(
      attempts,
      <int>[1],
      reason: 'the queued request for the already-linked id is satisfied',
    );
    expect(service.isConnected, isTrue);
    expect(service.isConnecting, isFalse);
    expect(events, isNot(contains(true)));
  });

  test('a queued connect for a different remote id starts a fresh attempt',
      () async {
    final service = _ConnectedBle();
    addTearDown(service.dispose);
    final events = _recordConnection(service);
    final attempts = <int>[];
    final gate = Completer<void>();
    var gated = false;

    service.debugConnectOnce = (device, attempt, maxAttempts) async {
      attempts.add(attempt);
      if (!gated) {
        gated = true;
        await gate.future;
      }
    };

    final first = service.connect('id-a');
    final firstResult = expectLater(first, completes);
    await _until(
      () => attempts.isNotEmpty,
      reason: 'the first connect entering its attempt ladder',
    );

    final second = service.connect('id-b');
    final secondResult = expectLater(second, completes);
    await Future<void>.delayed(Duration.zero);

    gate.complete();
    await firstResult;
    await secondResult;
    await Future<void>.delayed(Duration.zero);

    expect(
      attempts,
      <int>[1, 1],
      reason: 'a link to id-a does not satisfy a request for id-b',
    );
    expect(service.device?.remoteId.str, 'id-b');
    expect(service.isConnecting, isFalse);
    expect(events, isNot(contains(true)));
  });

  test('disconnect cancels every queued waiter and never revives the first '
      'attempt', () async {
    final service = _service();
    final events = _recordConnection(service);
    final attempts = <int>[];
    final gate = Completer<void>();

    service.debugConnectOnce = (device, attempt, maxAttempts) async {
      attempts.add(attempt);
      await gate.future;
      throw StateError('boom');
    };

    final first = service.connect('AA:BB:CC:DD:EE:01');
    // After disconnect supersedes the attempt, the superseded branch returns
    // without publishing anything or throwing.
    final firstResult = expectLater(first, completes);
    await _until(
      () => attempts.isNotEmpty,
      reason: 'the first connect entering its attempt ladder',
    );

    final second = service.connect('AA:BB:CC:DD:EE:01');
    final third = service.connect('AA:BB:CC:DD:EE:01');
    Matcher canceled() => throwsA(
      isA<StateError>().having(
        (e) => e.message,
        'message',
        contains('取消'),
      ),
    );
    final secondResult = expectLater(second, canceled());
    final thirdResult = expectLater(third, canceled());
    await Future<void>.delayed(Duration.zero);

    await service.disconnect();
    gate.complete();
    await firstResult;
    await secondResult;
    await thirdResult;
    await Future<void>.delayed(Duration.zero);

    expect(attempts, <int>[1], reason: 'no retry may start after teardown');
    expect(events, isNot(contains(true)));
    expect(
      events,
      contains(false),
      reason: 'the explicit disconnect reports the link down once',
    );
    expect(service.isConnected, isFalse);
    expect(service.device, isNull);
    expect(service.isConnecting, isFalse);
  });

  test('writeCommand throws a clear error before the link is ready', () async {
    final service = _service();

    await expectLater(
      service.writeCommand(const <int>[0x08, 0xEE, 0x00]),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', '未连接'),
      ),
    );
  });

  test('macOS ensurePermissions returns true without prompting', () async {
    if (!Platform.isMacOS) return;
    final service = _service();

    expect(await service.ensurePermissions(), isTrue);
  });
}
