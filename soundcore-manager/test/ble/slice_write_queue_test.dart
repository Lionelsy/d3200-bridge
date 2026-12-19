// Tail/cancel contract of the BLE slice write queue, as unit tests.
//
// The queue is the seam that decides whether a fully received tail is written
// or skipped: a normal tail must drain every already-submitted job, while a
// cancelled/failed pull must stop promptly without aborting the one write
// already in flight (a RandomAccessFile write cannot be interrupted safely).
//
// Every wait below is controlled by an explicit Completer or bounded by
// `drained`; nothing sleeps on wall-clock timing.

import 'dart:async';

import 'package:anker_recorder/ble/slice_write_queue.dart';
import 'package:flutter_test/flutter_test.dart';

/// Lets the test pump microtask/event turns without guessing a duration: the
/// observed state is only ever asserted to be *impossible* while a gate is
/// still closed (serial order), never "already reached by now".
Future<void> _pumpTurns(int turns) async {
  for (var i = 0; i < turns; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  group('SliceWriteQueue', () {
    test('runs jobs strictly in submission order', () async {
      final log = <String>[];
      final queue = SliceWriteQueue((_) {});
      for (var i = 0; i < 5; i++) {
        queue.add(() async => log.add('job$i'));
      }

      await queue.drained;

      expect(log, ['job0', 'job1', 'job2', 'job3', 'job4']);
      expect(queue.isCancelled, isFalse);
    });

    test('a blocked first write queues the rest and releases them in order',
        () async {
      final log = <String>[];
      final gate = Completer<void>();
      final queue = SliceWriteQueue((_) {});
      queue.add(() async {
        log.add('start0');
        await gate.future;
        log.add('end0');
      });
      for (var i = 1; i < 4; i++) {
        queue.add(() async => log.add('job$i'));
      }

      // While the first write is blocked the queue cannot run anything behind
      // it (serial order), so this holds as long as the gate stays closed.
      await _pumpTurns(10);
      expect(log, ['start0'], reason: 'queued jobs wait behind the in-flight write');

      gate.complete();
      await queue.drained;

      expect(log, [
        'start0',
        'end0',
        'job1',
        'job2',
        'job3',
      ], reason: 'release must drain every queued write in order');
      expect(queue.isCancelled, isFalse);
    });

    test('drained does not complete while the in-flight write is blocked',
        () async {
      final gate = Completer<void>();
      final queue = SliceWriteQueue((_) {});
      queue.add(() => gate.future);
      queue.add(() async {});

      var drainedCompleted = false;
      unawaited(queue.drained.then((_) => drainedCompleted = true));
      await _pumpTurns(10);
      expect(
        drainedCompleted,
        isFalse,
        reason: 'drained must wait for the in-flight write',
      );

      gate.complete();
      await queue.drained;
      expect(drainedCompleted, isTrue);
    });

    test('cancel skips queued jobs but lets the in-flight write finish',
        () async {
      final log = <String>[];
      // start0 completes when job0 is in flight (blocked on the gate); only
      // then is cancel() called, so the first write is genuinely in-flight.
      final started = Completer<void>();
      final gate = Completer<void>();
      final queue = SliceWriteQueue((_) {});
      queue.add(() async {
        log.add('start0');
        started.complete();
        await gate.future;
        log.add('end0');
      });
      queue.add(() async => log.add('job1'));
      queue.add(() async => log.add('job2'));

      await started.future;
      queue.cancel();
      expect(queue.isCancelled, isTrue);
      // cancel() must not abort the write already in flight: it is still
      // blocked on the gate and drained waits for it.
      await _pumpTurns(10);
      expect(log, ['start0']);

      gate.complete();
      await queue.drained;

      expect(log, ['start0', 'end0'], reason: 'queued writes are skipped');
      expect(queue.isCancelled, isTrue);
    });

    test('cancel before a job starts skips it too', () async {
      final log = <String>[];
      final queue = SliceWriteQueue((_) {});
      queue.add(() async => log.add('job0'));

      // Synchronous cancel before the event loop ever ran job0.
      queue.cancel();
      await queue.drained;

      expect(log, isEmpty, reason: 'a not-yet-started job is skipped');
    });

    test('cancel is idempotent and later submissions are skipped', () async {
      final log = <String>[];
      final queue = SliceWriteQueue((_) {});
      queue.cancel();
      queue.cancel();
      queue.add(() async => log.add('job0'));

      await queue.drained;

      expect(log, isEmpty, reason: 'a cancelled queue drains without running');
      expect(queue.isCancelled, isTrue);
    });

    test('a failed write self-cancels, reports once and skips the rest',
        () async {
      final log = <String>[];
      final errors = <Object>[];
      final queue = SliceWriteQueue(errors.add);
      queue.add(() async {
        log.add('job0');
        throw StateError('boom');
      });
      queue.add(() async => log.add('job1'));
      queue.add(() async => log.add('job2'));

      await queue.drained;

      expect(errors, hasLength(1), reason: 'only the first failure is reported');
      expect(errors.single, isA<StateError>());
      expect(errors.single.toString(), contains('boom'));
      expect(queue.isCancelled, isTrue, reason: 'one failed write dooms the part file');
      expect(log, ['job0'], reason: 'jobs queued behind the failure are skipped');
    });

    test('submissions after a failure are skipped too', () async {
      final log = <String>[];
      final errors = <Object>[];
      final queue = SliceWriteQueue(errors.add);
      queue.add(() async => throw StateError('boom'));
      await queue.drained;
      expect(errors, hasLength(1));

      queue.add(() async => log.add('job1'));
      await queue.drained;

      expect(log, isEmpty);
      expect(errors, hasLength(1), reason: 'the callback fires once per failure');
    });
  });
}
