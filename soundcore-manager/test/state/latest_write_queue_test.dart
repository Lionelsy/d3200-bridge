import 'dart:async';

import 'package:anker_recorder/state/latest_write_queue.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'a slow write is followed by the newer value, never the reverse',
    () async {
      final writes = <String>[];
      final firstGate = Completer<void>();
      final queue = LatestWriteQueue<String>((value) async {
        writes.add(value);
        if (value == 'A') await firstGate.future;
      });

      queue.schedule('A');
      expect(queue.isWriting, isTrue);
      // B arrives while A is still in flight: it replaces the pending slot.
      queue.schedule('B');
      expect(queue.hasPending, isTrue);
      firstGate.complete();
      await queue.idle;

      expect(writes, ['A', 'B']);
      expect(queue.isWriting, isFalse);
      expect(queue.hasPending, isFalse);
    },
  );

  test('A → B → A coalesces to the last A', () async {
    final writes = <String>[];
    final gate = Completer<void>();
    final queue = LatestWriteQueue<String>((value) async {
      writes.add(value);
      if (writes.length == 1) await gate.future;
    });

    queue.schedule('A');
    queue.schedule('B');
    queue.schedule('A');
    gate.complete();
    await queue.idle;

    expect(writes, ['A', 'A'], reason: 'B is superseded before it starts');
    expect(writes.last, 'A');
  });

  test('a failed write is reported but does not wedge later values', () async {
    final writes = <String>[];
    final errors = <Object>[];
    final queue = LatestWriteQueue<String>((value) async {
      if (value == 'bad') throw StateError('disk full');
      writes.add(value);
    }, onError: (error, _) => errors.add(error));

    queue.schedule('bad');
    queue.schedule('good');
    await queue.idle;

    expect(errors, hasLength(1));
    expect(writes, ['good']);
  });

  test('close drops the pending value and refuses later schedules', () async {
    final writes = <String>[];
    final gate = Completer<void>();
    final queue = LatestWriteQueue<String>((value) async {
      writes.add(value);
      await gate.future;
    });

    queue.schedule('A');
    queue.schedule('B');
    final closed = queue.close();
    gate.complete();
    await closed;

    queue.schedule('C');
    await queue.idle;
    expect(writes, ['A'], reason: 'only the in-flight write may finish');
  });

  test('idle completes immediately when nothing is scheduled', () async {
    final queue = LatestWriteQueue<String>((_) async {});
    await queue.idle;
    expect(queue.isWriting, isFalse);
  });
}
