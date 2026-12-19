// Buffer semantics for the ASR audio hot path:
//   * Pcm16StreamBuffer keeps complete PCM16 samples aligned, preserves the
//     single dangling byte across overflow and sends buffered bytes before new
//     ones without losing either on a failed send;
//   * Pcm16Chunker produces the same chunks whether audio arrives in one large
//     read or many small ones.

import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Pcm16StreamBuffer alignment and overflow', () {
    test('pairs bytes into samples and keeps at most one dangling byte', () {
      final buffer = Pcm16StreamBuffer();
      expect(buffer.bufferedBytes, 0);
      expect(buffer.danglingByte, isNull);
      expect(buffer.take(), isEmpty);

      buffer.add(Uint8List.fromList([1]));
      expect(buffer.bufferedBytes, 0);
      expect(buffer.danglingByte, 1);

      buffer.add(Uint8List.fromList([2, 3]));
      expect(buffer.bufferedBytes, 2);
      expect(buffer.danglingByte, 3);
      expect(buffer.take(), [1, 2]);
      expect(buffer.bufferedBytes, 0);
      expect(buffer.danglingByte, 3);
      expect(buffer.takeWithDangling(), [3]);
      expect(buffer.danglingByte, isNull);
      expect(buffer.takeWithDangling(), isEmpty);
    });

    test('takeWithDangling keeps sample order and can be odd-length', () {
      final buffer = Pcm16StreamBuffer();
      buffer.add(Uint8List.fromList([1, 2, 3, 4, 5]));
      expect(buffer.bufferedBytes, 4);
      expect(buffer.danglingByte, 5);
      expect(buffer.takeWithDangling(), [1, 2, 3, 4, 5]);
      expect(buffer.bufferedBytes, 0);
      expect(buffer.danglingByte, isNull);
    });

    test('overflow clears only complete sample bytes and reports once', () {
      final dropped = <int>[];
      final buffer = Pcm16StreamBuffer(
        maxBytes: 4,
        onOverflow: dropped.add,
      );
      buffer.add(Uint8List.fromList([1, 2, 3, 4]));
      expect(buffer.bufferedBytes, 4);
      expect(dropped, isEmpty);

      buffer.add(Uint8List.fromList([5, 6, 7, 8, 9, 10]));
      expect(dropped, [4]);
      expect(buffer.danglingByte, isNull);
      expect(buffer.take(), [5, 6, 7, 8, 9, 10]);
    });

    test('overflow with an existing dangling byte preserves alignment', () {
      final dropped = <int>[];
      final buffer = Pcm16StreamBuffer(
        maxBytes: 4,
        onOverflow: dropped.add,
      );
      buffer.add(Uint8List.fromList([1, 2]));
      buffer.add(Uint8List.fromList([3]));
      expect(buffer.bufferedBytes, 2);
      expect(buffer.danglingByte, 3);

      buffer.add(Uint8List.fromList([4, 5]));
      expect(dropped, [2]);
      expect(buffer.bufferedBytes, 2);
      expect(buffer.danglingByte, 5);
      expect(buffer.takeWithDangling(), [3, 4, 5]);
    });
  });

  group('Pcm16StreamBuffer.sendOrdered', () {
    test('first send failure rebuffers pending + dangling + new data in order', () {
      final buffer = Pcm16StreamBuffer()
        ..add(Uint8List.fromList([1, 2, 3]));
      final sent = <List<int>>[];
      var attempts = 0;
      final ok = buffer.sendOrdered((chunk) {
        attempts++;
        sent.add(chunk.toList());
        throw StateError('socket closed');
      }, Uint8List.fromList([4, 5, 6]));

      expect(ok, isFalse);
      expect(attempts, 1);
      expect(sent, [
        [1, 2, 3],
      ]);
      expect(buffer.takeWithDangling(), [1, 2, 3, 4, 5, 6]);
      expect(buffer.bufferedBytes, 0);
      expect(buffer.danglingByte, isNull);
    });

    test('second send failure rebuffers only the new data', () {
      final buffer = Pcm16StreamBuffer()
        ..add(Uint8List.fromList([1, 2]));
      final sent = <List<int>>[];
      final ok = buffer.sendOrdered((chunk) {
        sent.add(chunk.toList());
        if (sent.length == 2) throw StateError('socket closed');
      }, Uint8List.fromList([3, 4, 5]));

      expect(ok, isFalse);
      expect(sent, [
        [1, 2],
        [3, 4, 5],
      ]);
      expect(buffer.takeWithDangling(), [3, 4, 5]);
    });

    test('successful send flushes buffered bytes before new data', () {
      final buffer = Pcm16StreamBuffer()
        ..add(Uint8List.fromList([1, 2, 3]));
      final sent = <List<int>>[];
      final ok = buffer.sendOrdered((chunk) {
        sent.add(chunk.toList());
      }, Uint8List.fromList([4, 5]));

      expect(ok, isTrue);
      expect(sent, [
        [1, 2, 3],
        [4, 5],
      ]);
      expect(buffer.bufferedBytes, 0);
      expect(buffer.danglingByte, isNull);
    });

    test('consecutive failed callbacks then success deliver the full stream', () {
      final buffer = Pcm16StreamBuffer();
      var failuresLeft = 2;
      final sent = <List<int>>[];
      void send(Uint8List chunk) {
        if (failuresLeft > 0) {
          failuresLeft--;
          throw StateError('offline');
        }
        sent.add(chunk.toList());
      }

      final first = buffer.sendOrdered(send, Uint8List.fromList([1, 2, 3]));
      expect(first, isFalse, reason: 'the new data must be buffered, not dropped');
      final second = buffer.sendOrdered(
        send,
        Uint8List.fromList([4, 5, 6]),
      );
      expect(second, isFalse);
      // The buffered audio must be flushed before new data on the next
      // successful callback, so the byte order matches the original input.
      final third = buffer.sendOrdered(send, Uint8List.fromList([7, 8]));
      expect(third, isTrue);
      expect(sent.expand((chunk) => chunk).toList(), [1, 2, 3, 4, 5, 6, 7, 8]);
      expect(sent, [
        [1, 2, 3, 4, 5, 6],
        [7, 8],
      ]);
    });

    test('offline buffering then online flush keeps byte order', () {
      final buffer = Pcm16StreamBuffer();
      buffer.add(Uint8List.fromList([1, 2, 3, 4, 5]));
      final flushed = buffer.takeWithDangling();
      expect(flushed, [1, 2, 3, 4, 5]);

      final sent = <List<int>>[];
      final ok = buffer.sendOrdered((chunk) {
        sent.add(chunk.toList());
      }, Uint8List.fromList([6, 7, 8]));
      expect(ok, isTrue);
      expect([...flushed, ...sent.expand((chunk) => chunk)], [
        1,
        2,
        3,
        4,
        5,
        6,
        7,
        8,
      ]);
    });
  });

  group('Pcm16Chunker ring buffer', () {
    test('small and large adds produce identical chunks and tail', () {
      final payload = List<int>.generate(100000, (i) => (i * 31 + 7) & 0xFF);

      final large = Pcm16Chunker(chunkSeconds: 1);
      final largeChunks = large.add(payload);
      final largeTail = large.flush();

      final small = Pcm16Chunker(chunkSeconds: 1);
      final smallChunks = <Uint8List>[];
      var cursor = 0;
      for (final size in const [1, 31999, 16000, 16000, 32000, 4000]) {
        smallChunks.addAll(small.add(payload.sublist(cursor, cursor + size)));
        cursor += size;
        expect(small.bufferedBytes, lessThan(small.chunkBytes));
      }
      expect(cursor, payload.length);
      final smallTail = small.flush();

      expect(largeChunks.length, 3);
      expect(largeChunks.map((chunk) => chunk.length), [32000, 32000, 32000]);
      expect(largeTail, isNotNull);
      expect(largeTail!.length, 4000);
      expect(smallChunks.length, largeChunks.length);
      for (var i = 0; i < largeChunks.length; i++) {
        expect(smallChunks[i], largeChunks[i]);
      }
      expect(smallTail, largeTail);
      expect([...largeChunks.expand((chunk) => chunk), ...largeTail], payload);
      expect(large.bufferedBytes, 0);
      expect(large.flush(), isNull, reason: '尾块只交一次');
    });

    test('chunkSeconds below one clamps to one second', () {
      final chunker = Pcm16Chunker(chunkSeconds: 0);
      expect(chunker.chunkSeconds, 1);
      expect(chunker.chunkBytes, 32000);
      chunker.add(Uint8List(123));
      expect(chunker.bufferedBytes, 123);
      final tail = chunker.flush();
      expect(tail, isNotNull);
      expect(tail!.length, 123);
      expect(chunker.flush(), isNull);
    });
  });
}
