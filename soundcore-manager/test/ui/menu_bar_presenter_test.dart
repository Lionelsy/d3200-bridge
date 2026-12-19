// Behaviour of the menu-bar snapshot presenter (spec :120-147).
//
// Sinks are plain futures: no MethodChannel, no plugin bindings. Retry timing
// is real (fixed 500 ms), so the retry cases do take ~1.5-3 s.

import 'dart:async';

import 'package:anker_recorder/platform/menu_bar_presenter.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

class _Source extends ChangeNotifier {
  void poke() => notifyListeners();
}

MenuBarSnapshot _snap(int n) => MenuBarSnapshot(
  connected: true,
  bound: true,
  scanning: false,
  busy: false,
  recording: false,
  paused: false,
  deviceName: 'Bean',
  micBattery: 80,
  boxBattery: 70,
  micCharging: false,
  boxCharging: false,
  audioProfile: 'shirt',
  stateLabel: n == 0 ? '已连接' : '已连接 $n',
  status: '$n',
  error: null,
  devices: const [],
);

/// Snapshot for the clock cases. Mirrors
/// `MenuBarSnapshot._statusText` (`menu_bar_snapshot.dart:283-299`): only a
/// live take embeds the elapsed time; paused/stopped lines are static or null.
MenuBarSnapshot _clockSnap({
  required bool recording,
  required bool paused,
  required int elapsedSecond,
}) => MenuBarSnapshot(
  connected: true,
  bound: true,
  scanning: false,
  busy: false,
  recording: recording,
  paused: paused,
  deviceName: 'Bean',
  micBattery: 80,
  boxBattery: 70,
  micCharging: false,
  boxCharging: false,
  audioProfile: 'shirt',
  stateLabel: recording ? '录音中' : (paused ? '已暂停' : '已连接'),
  status: recording
      ? '已录 00:${elapsedSecond.toString().padLeft(2, '0')}'
      : paused
      ? '已暂停，设备仍保留本次录音'
      : null,
  error: null,
  devices: const [],
);

/// The same content as `_snap(n)`, but `toJson()` inserts the keys in reverse.
/// `jsonEncode` produces a different string for it; a structured comparison
/// must still recognise the payload as unchanged.
class _ReorderedSnapshot extends MenuBarSnapshot {
  const _ReorderedSnapshot(int n)
    : super(
        connected: true,
        bound: true,
        scanning: false,
        busy: false,
        recording: false,
        paused: false,
        deviceName: 'Bean',
        micBattery: 80,
        boxBattery: 70,
        micCharging: false,
        boxCharging: false,
        audioProfile: 'shirt',
        stateLabel: n == 0 ? '已连接' : '已连接 $n',
        status: '$n',
        error: null,
        devices: const [],
      );

  @override
  Map<String, Object?> toJson() => Map<String, Object?>.fromEntries(
    super.toJson().entries.toList().reversed,
  );
}

const _throttle = Duration(milliseconds: 15);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('start pushes once immediately and a second start is a no-op', () async {
    final source = _Source();
    final calls = <Map<String, Object?>>[];
    final presenter = MenuBarPresenter(
      source: source,
      snapshot: () => _snap(0),
      sink: (json) async => calls.add(json),
      throttle: _throttle,
    );
    addTearDown(presenter.dispose);

    presenter.start();
    await pumpEventQueue();
    expect(calls, hasLength(1));
    expect(calls.single['status'], '0');

    presenter.start();
    await pumpEventQueue();
    expect(calls, hasLength(1), reason: 'start() must be idempotent');
  });

  test('changes inside one throttle window coalesce to the latest', () async {
    final source = _Source();
    final calls = <Map<String, Object?>>[];
    var state = 0;
    final presenter = MenuBarPresenter(
      source: source,
      snapshot: () => _snap(state),
      sink: (json) async => calls.add(json),
      throttle: _throttle,
    );
    addTearDown(presenter.dispose);

    presenter.start();
    await pumpEventQueue();
    calls.clear();

    state = 1;
    source.poke();
    state = 2;
    source.poke();
    state = 3;
    source.poke();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(calls, hasLength(1), reason: 'one push per window');
    expect(calls.single['status'], '3', reason: 'latest snapshot wins');

    state = 4;
    source.poke();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(calls, hasLength(2));
    expect(calls.last['status'], '4');
  });

  test('an unchanged snapshot is not pushed twice', () async {
    final source = _Source();
    final calls = <Map<String, Object?>>[];
    final presenter = MenuBarPresenter(
      source: source,
      snapshot: () => _snap(0),
      sink: (json) async => calls.add(json),
      throttle: _throttle,
    );
    addTearDown(presenter.dispose);

    presenter.start();
    await pumpEventQueue();
    expect(calls, hasLength(1));

    source.poke();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(calls, hasLength(1), reason: 'same JSON must be de-duplicated');
  });

  test('flush pushes the latest change exactly once', () async {
    final source = _Source();
    final calls = <Map<String, Object?>>[];
    var state = 0;
    final presenter = MenuBarPresenter(
      source: source,
      snapshot: () => _snap(state),
      sink: (json) async => calls.add(json),
      throttle: _throttle,
    );
    addTearDown(presenter.dispose);

    presenter.start();
    await pumpEventQueue();
    calls.clear();

    state = 5;
    source.poke();
    await presenter.flush();
    expect(calls, hasLength(1));
    expect(calls.single['status'], '5');

    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(calls, hasLength(1), reason: 'flush cancelled the throttle timer');
  });

  test('a change during an in-flight push is delivered afterwards', () async {
    final source = _Source();
    final calls = <Map<String, Object?>>[];
    var state = 0;
    final gate = Completer<void>();
    final presenter = MenuBarPresenter(
      source: source,
      snapshot: () => _snap(state),
      sink: (json) {
        calls.add(json);
        if (calls.length == 1) return gate.future;
        return Future<void>.value();
      },
      throttle: _throttle,
    );
    addTearDown(presenter.dispose);

    presenter.start();
    await pumpEventQueue();
    expect(calls, hasLength(1), reason: 'first push is held open');

    state = 2;
    source.poke();
    state = 3;
    source.poke();
    expect(calls, hasLength(1), reason: 'still in flight');

    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(calls.length, greaterThanOrEqualTo(2));
    expect(
      calls.last['status'],
      '3',
      reason: 'the tail must be the last state, never the stale one',
    );
  });

  test('a timer firing while a push is in flight still delivers the tail', () async {
    final source = _Source();
    final calls = <Map<String, Object?>>[];
    var state = 0;
    var failNext = false;
    final gate = Completer<void>();
    final presenter = MenuBarPresenter(
      source: source,
      snapshot: () => _snap(state),
      sink: (json) {
        calls.add(json);
        if (failNext) {
          failNext = false;
          throw StateError('boom');
        }
        if (calls.length == 3) return gate.future;
        return Future<void>.value();
      },
      throttle: _throttle,
    );
    addTearDown(presenter.dispose);

    presenter.start();
    await pumpEventQueue();
    expect(calls, hasLength(1));

    // Second push fails and arms the 500 ms retry timer.
    failNext = true;
    state = 1;
    source.poke();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(calls, hasLength(2));

    // Third push starts and stays in flight; its throttle timer is spent.
    state = 2;
    source.poke();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(calls, hasLength(3));

    // The retry timer fires while push #3 is still held open.
    await Future<void>.delayed(const Duration(milliseconds: 520));
    state = 3;
    source.poke();

    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(calls.length, greaterThanOrEqualTo(4));
    expect(calls.last['status'], '3');
  });

  test('dispose stops pushes and leaves no live timers', () async {
    final source = _Source();
    var attempts = 0;
    final presenter = MenuBarPresenter(
      source: source,
      snapshot: () => _snap(0),
      sink: (_) async {
        attempts++;
        throw StateError('channel not ready');
      },
      throttle: _throttle,
    );

    presenter.start();
    await pumpEventQueue();
    expect(attempts, 1, reason: 'retry timer is armed');

    presenter.dispose();
    source.poke();
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(attempts, 1, reason: 'no retry and no notify after dispose');
  });

  test('a synchronously throwing sink does not break the listener', () async {
    final source = _Source();
    final calls = <Map<String, Object?>>[];
    var state = 0;
    var failFirst = true;
    final presenter = MenuBarPresenter(
      source: source,
      snapshot: () => _snap(state),
      sink: (json) {
        if (failFirst) {
          failFirst = false;
          throw StateError('sync boom');
        }
        calls.add(json);
        return Future<void>.value();
      },
      throttle: _throttle,
    );
    addTearDown(presenter.dispose);

    presenter.start();
    await pumpEventQueue();

    state = 1;
    source.poke();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(calls.single['status'], '1');

    state = 2;
    source.poke();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(calls.last['status'], '2', reason: 'listener survived');
  });

  test('a Future.error sink is logged, not rethrown, and retried', () async {
    final source = _Source();
    final calls = <Map<String, Object?>>[];
    var state = 0;
    var failFirst = true;
    final presenter = MenuBarPresenter(
      source: source,
      snapshot: () => _snap(state),
      sink: (json) {
        if (failFirst) {
          failFirst = false;
          return Future<void>.error(StateError('async boom'));
        }
        calls.add(json);
        return Future<void>.value();
      },
      throttle: _throttle,
    );
    addTearDown(presenter.dispose);

    presenter.start();
    await pumpEventQueue();

    state = 1;
    source.poke();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(calls.single['status'], '1');
  });

  test('first attempt + three retries at 500 ms, then wait for a change', () async {
    final source = _Source();
    var state = 0;
    var attempts = 0;
    final times = <int>[];
    final stopwatch = Stopwatch()..start();
    final presenter = MenuBarPresenter(
      source: source,
      snapshot: () => _snap(state),
      sink: (_) async {
        attempts++;
        times.add(stopwatch.elapsedMilliseconds);
        if (attempts <= 3) throw StateError('retry $attempts');
      },
      throttle: _throttle,
    );
    addTearDown(presenter.dispose);

    presenter.start();
    await Future<void>.delayed(const Duration(milliseconds: 1700));

    expect(attempts, 4, reason: '0 / 500 / 1000 / 1500 ms');
    expect(times.first, lessThan(120));
    for (var i = 1; i < times.length; i++) {
      final gap = times[i] - times[i - 1];
      expect(
        gap,
        inInclusiveRange(380, 800),
        reason: 'retry $i gap was ${gap}ms',
      );
    }

    await Future<void>.delayed(const Duration(milliseconds: 1300));
    expect(attempts, 4, reason: 'budget exhausted, no more retries');

    state = 1;
    source.poke();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(attempts, 5, reason: 'next state change pushes again');
  });

  // --- 1 Hz elapsed heartbeat (`menu_bar_presenter.dart:84-105`) ------------
  //
  // The heartbeat lives only inside the presenter, and `_syncClock` runs from
  // `_attemptDelivery` — so every tick re-reads the snapshot. Counting snapshot
  // reads and sink pushes therefore locates the timer without a public test
  // hook. These cases run on the `testWidgets` fake clock: one
  // `tester.pump(Duration(seconds: 1))` is exactly one tick and nothing sleeps
  // for real. A leaked periodic timer also fails the test, because `postTest`
  // asserts no pending timers after `addTearDown` has run
  // (`flutter_test/lib/src/binding.dart:2657`).

  testWidgets('a live take pushes once per fake second', (tester) async {
    final source = _Source();
    final pushes = <Map<String, Object?>>[];
    var snapshots = 0;
    var elapsed = 0;
    final presenter = MenuBarPresenter(
      source: source,
      snapshot: () {
        snapshots++;
        return _clockSnap(
          recording: true,
          paused: false,
          elapsedSecond: elapsed,
        );
      },
      sink: (json) async => pushes.add(json),
      throttle: _throttle,
    );
    addTearDown(presenter.dispose);

    presenter.start();
    await tester.pump();
    expect(pushes, hasLength(1), reason: 'start() pushes immediately');
    expect(pushes.single['status'], '已录 00:00');
    final readsAtStart = snapshots;

    // Nothing pokes `source`: only the 1 Hz heartbeat can produce a push.
    for (var second = 1; second <= 3; second++) {
      elapsed = second;
      await tester.pump(const Duration(seconds: 1));
      expect(pushes, hasLength(1 + second), reason: 'second $second: one push');
      expect(pushes.last['status'], '已录 00:0$second');
      expect(
        snapshots,
        readsAtStart + second,
        reason: 'each tick re-reads the snapshot once',
      );
    }
  });

  testWidgets('paused ticks but dedupes the static status', (tester) async {
    final pushes = <Map<String, Object?>>[];
    var snapshots = 0;
    var recording = false;
    var elapsed = 0;
    final presenter = MenuBarPresenter(
      source: _Source(),
      snapshot: () {
        snapshots++;
        return _clockSnap(
          recording: recording,
          paused: !recording,
          elapsedSecond: elapsed,
        );
      },
      sink: (json) async => pushes.add(json),
      throttle: _throttle,
    );
    addTearDown(presenter.dispose);

    presenter.start();
    await tester.pump();
    expect(pushes.single['status'], '已暂停，设备仍保留本次录音');
    final readsBefore = snapshots;

    await tester.pump(const Duration(seconds: 2));
    expect(snapshots, readsBefore + 2, reason: 'paused still ticks');
    expect(pushes, hasLength(1), reason: 'the static paused line is deduped');

    // Resume without notifying: only the heartbeat can notice the live take.
    recording = true;
    elapsed = 7;
    await tester.pump(const Duration(seconds: 1));
    expect(pushes, hasLength(2), reason: 'the timer survived the paused spell');
    expect(pushes.last['status'], '已录 00:07');
  });

  testWidgets('a stop seen by the clock cancels the heartbeat', (
    tester,
  ) async {
    final pushes = <Map<String, Object?>>[];
    var snapshots = 0;
    var recording = true;
    var elapsed = 0;
    final presenter = MenuBarPresenter(
      source: _Source(),
      snapshot: () {
        snapshots++;
        return _clockSnap(
          recording: recording,
          paused: false,
          elapsedSecond: elapsed,
        );
      },
      sink: (json) async => pushes.add(json),
      throttle: _throttle,
    );
    addTearDown(presenter.dispose);

    presenter.start();
    await tester.pump();
    expect(pushes, hasLength(1));

    // No `source.poke()`: the stop is only visible to the next 1 Hz tick.
    recording = false;
    await tester.pump(const Duration(seconds: 1));
    expect(pushes, hasLength(2), reason: 'the tick pushed the stop it read');
    expect(pushes.last['status'], isNull);
    final readsAfterStop = snapshots;

    await tester.pump(const Duration(seconds: 3));
    expect(
      snapshots,
      readsAfterStop,
      reason: 'timer cancelled: no further snapshot reads',
    );
    expect(pushes, hasLength(2), reason: 'no pushes after the stop');
  });

  testWidgets('idle never arms the heartbeat', (tester) async {
    final pushes = <Map<String, Object?>>[];
    var snapshots = 0;
    final presenter = MenuBarPresenter(
      source: _Source(),
      snapshot: () {
        snapshots++;
        return _clockSnap(
          recording: false,
          paused: false,
          elapsedSecond: 0,
        );
      },
      sink: (json) async => pushes.add(json),
      throttle: _throttle,
    );
    addTearDown(presenter.dispose);

    presenter.start();
    await tester.pump();
    expect(pushes, hasLength(1));
    expect(snapshots, 1);

    await tester.pump(const Duration(seconds: 5));
    expect(snapshots, 1, reason: 'no timer exists while idle');
    expect(pushes, hasLength(1));
  });

  testWidgets('dispose cancels the heartbeat', (tester) async {
    final pushes = <Map<String, Object?>>[];
    var snapshots = 0;
    var elapsed = 0;
    final presenter = MenuBarPresenter(
      source: _Source(),
      snapshot: () {
        snapshots++;
        return _clockSnap(
          recording: true,
          paused: false,
          elapsedSecond: elapsed,
        );
      },
      sink: (json) async => pushes.add(json),
      throttle: _throttle,
    );
    addTearDown(presenter.dispose);

    presenter.start();
    await tester.pump();
    expect(pushes, hasLength(1));
    final readsBefore = snapshots;

    presenter.dispose();
    elapsed = 1;
    await tester.pump(const Duration(seconds: 3));
    expect(snapshots, readsBefore, reason: 'a disposed presenter must not tick');
    expect(pushes, hasLength(1), reason: 'no push after dispose');

    // The `_disposed` guard already hides the work a leaked timer would do, so
    // the cancellation itself is pinned by the framework instead: `postTest`
    // fails with «A Timer is still pending» when `dispose` forgets
    // `_clockTimer?.cancel()` (verified by removing that line).
    presenter.dispose(); // idempotent, same as the tear-down above
  });

  testWidgets('a tick yields to an in-flight push', (tester) async {
    final pushes = <Map<String, Object?>>[];
    final gate = Completer<void>();
    var elapsed = 0;
    final presenter = MenuBarPresenter(
      source: _Source(),
      snapshot: () => _clockSnap(
        recording: true,
        paused: false,
        elapsedSecond: elapsed,
      ),
      sink: (json) {
        pushes.add(json);
        if (pushes.length == 1) return gate.future;
        return Future<void>.value();
      },
      throttle: _throttle,
    );
    addTearDown(presenter.dispose);

    presenter.start();
    await tester.pump();
    expect(pushes, hasLength(1), reason: 'first push is held open');

    // The tick at t=1 s must be a no-op, not `_pending = true` (which would
    // make the in-flight `finally` schedule a redundant tail).
    elapsed = 1;
    await tester.pump(const Duration(seconds: 1));
    expect(
      pushes,
      hasLength(1),
      reason: 'the tick deferred to the in-flight push',
    );

    gate.complete();
    await tester.pump(const Duration(milliseconds: 50));
    expect(pushes, hasLength(1), reason: 'no tail was queued by the tick');

    // The next tick still fires and carries the newest snapshot.
    elapsed = 2;
    await tester.pump(const Duration(seconds: 1));
    expect(pushes, hasLength(2));
    expect(pushes.last['status'], '已录 00:02');
  });

  test('a key-order-only change is not pushed twice', () async {
    final source = _Source();
    final calls = <Map<String, Object?>>[];
    var reorder = false;
    var n = 0;
    final presenter = MenuBarPresenter(
      source: source,
      snapshot: () => reorder ? _ReorderedSnapshot(n) : _snap(n),
      sink: (json) async => calls.add(json),
      throttle: _throttle,
    );
    addTearDown(presenter.dispose);

    presenter.start();
    await pumpEventQueue();
    expect(calls, hasLength(1));
    expect(calls.single, hasLength(25));

    // Same content, keys inserted in reverse: the payload already on screen
    // must be recognised as unchanged. `jsonEncode` alone cannot do that.
    reorder = true;
    source.poke();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(calls, hasLength(1), reason: 'only the key order changed');
    expect(calls.single.keys, _snap(0).toJson().keys);
    expect(calls.single.keys, hasLength(25), reason: '25-key shape is frozen');

    // A leaf change inside the reordered payload is still pushed.
    n = 1;
    source.poke();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(calls, hasLength(2), reason: 'a real change is never suppressed');
    expect(calls.last['status'], '1');
    expect(calls.last, hasLength(25));
  });
}
