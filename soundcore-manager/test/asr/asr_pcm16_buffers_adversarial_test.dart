// Adversarial PCM16 buffer coverage:
//   * Pcm16StreamBuffer keeps sample alignment across odd chunk sizes, copies
//     input bytes and dangling bytes, survives repeated overflow cycles and
//     overflow while a dangling byte exists, and never loses bytes when
//     sendOrdered fails on either send stage;
//   * Pcm16Chunker copies input and output bytes, clamps invalid chunk sizes,
//     handles empty adds, exact multiples and repeated flushes.

import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Pcm16StreamBuffer adversarial edges', () {
    test('odd-sized streaming keeps byte order and sample alignment', () {
      final buffer = Pcm16StreamBuffer();
      final collected = <int>[];

      buffer.add(Uint8List.fromList([1]));
      expect(buffer.bufferedBytes, 0);
      expect(buffer.danglingByte, 1);
      expect(buffer.take(), isEmpty);

      buffer.add(Uint8List.fromList([2, 3, 4]));
      expect(buffer.bufferedBytes, 4);
      expect(buffer.danglingByte, isNull);
      collected.addAll(buffer.take());
      expect(collected, [1, 2, 3, 4]);

      buffer.add(Uint8List.fromList([5, 6, 7]));
      expect(buffer.bufferedBytes, 2);
      expect(buffer.danglingByte, 7);
      collected.addAll(buffer.take());
      expect(collected, [1, 2, 3, 4, 5, 6]);

      buffer.add(Uint8List.fromList([8, 9]));
      expect(buffer.bufferedBytes, 2);
      expect(buffer.danglingByte, 9);
      collected.addAll(buffer.takeWithDangling());
      expect(collected, [1, 2, 3, 4, 5, 6, 7, 8, 9]);
      expect(buffer.bufferedBytes, 0);
      expect(buffer.danglingByte, isNull);
      expect(buffer.take(), isEmpty);
      expect(buffer.takeWithDangling(), isEmpty);
    });

    test('empty adds do not disturb buffered bytes or overflow', () {
      final dropped = <int>[];
      final buffer = Pcm16StreamBuffer(maxBytes: 4, onOverflow: dropped.add);
      buffer.add(Uint8List(0));
      expect(buffer.bufferedBytes, 0);
      expect(dropped, isEmpty);

      buffer.add(Uint8List.fromList([1, 2, 3]));
      buffer.add(Uint8List(0));
      expect(buffer.bufferedBytes, 2);
      expect(buffer.danglingByte, 3);
      expect(dropped, isEmpty);
      expect(buffer.takeWithDangling(), [1, 2, 3]);
    });

    test('add copies both complete samples and the dangling byte', () {
      final buffer = Pcm16StreamBuffer();
      final input = Uint8List.fromList([1, 2, 3]);
      buffer.add(input);
      input[0] = 90;
      input[2] = 99;
      expect(buffer.take(), [1, 2]);
      expect(buffer.danglingByte, 3);
      buffer.add(Uint8List.fromList([3, 4]));
      expect(buffer.takeWithDangling(), [3, 3, 4]);
    });

    test('overflow after a dangling byte clears only complete samples', () {
      final dropped = <int>[];
      final buffer = Pcm16StreamBuffer(maxBytes: 4, onOverflow: dropped.add);
      buffer.add(Uint8List.fromList([1, 2]));
      buffer.add(Uint8List.fromList([3]));
      expect(buffer.bufferedBytes, 2);
      expect(buffer.danglingByte, 3);

      buffer.add(Uint8List.fromList([4, 5, 6, 7, 8]));
      expect(dropped, [2]);
      expect(buffer.bufferedBytes, 6);
      expect(buffer.danglingByte, isNull);
      expect(buffer.take(), [3, 4, 5, 6, 7, 8]);
    });

    test('new data larger than maxBytes is kept intact after clearing the old buffer', () {
      final dropped = <int>[];
      final buffer = Pcm16StreamBuffer(maxBytes: 4, onOverflow: dropped.add);
      buffer.add(Uint8List.fromList([1, 2, 3, 4]));
      expect(dropped, isEmpty);

      final incoming = List<int>.generate(10, (i) => i + 5);
      buffer.add(Uint8List.fromList(incoming));
      expect(dropped, [4]);
      expect(buffer.bufferedBytes, 10);
      expect(buffer.danglingByte, isNull);
      expect(buffer.take(), incoming);
    });

    test('repeated overflow cycles report each dropped complete byte count', () {
      final dropped = <int>[];
      final buffer = Pcm16StreamBuffer(maxBytes: 4, onOverflow: dropped.add);
      buffer.add(Uint8List.fromList([1, 2, 3, 4]));
      expect(buffer.bufferedBytes, 4);

      buffer.add(Uint8List.fromList([5]));
      expect(dropped, [4]);
      expect(buffer.bufferedBytes, 0);
      expect(buffer.danglingByte, 5);

      buffer.add(Uint8List.fromList([6]));
      buffer.add(Uint8List.fromList([7, 8]));
      expect(buffer.bufferedBytes, 4);
      expect(buffer.danglingByte, isNull);
      expect(dropped, [4]);

      buffer.add(Uint8List.fromList([9]));
      expect(dropped, [4, 4]);
      expect(buffer.bufferedBytes, 0);
      expect(buffer.danglingByte, 9);
      expect(buffer.takeWithDangling(), [9]);
    });

    test('sendOrdered first-stage failure with odd pending and odd data rebuffers in order', () {
      final buffer = Pcm16StreamBuffer()
        ..add(Uint8List.fromList([1, 2, 3, 4, 5]));
      final attempts = <List<int>>[];
      final ok = buffer.sendOrdered((chunk) {
        attempts.add(chunk.toList());
        throw StateError('offline');
      }, Uint8List.fromList([6, 7, 8]));

      expect(ok, isFalse);
      expect(attempts, [
        [1, 2, 3, 4, 5],
      ]);
      expect(buffer.takeWithDangling(), [1, 2, 3, 4, 5, 6, 7, 8]);
      expect(buffer.bufferedBytes, 0);
      expect(buffer.danglingByte, isNull);
    });

    test('sendOrdered second-stage failure rebuilds odd data and syncs dangling state', () {
      final buffer = Pcm16StreamBuffer()
        ..add(Uint8List.fromList([1, 2, 3, 4, 5]));
      final sent = <List<int>>[];
      final ok = buffer.sendOrdered((chunk) {
        sent.add(chunk.toList());
        if (sent.length == 2) throw StateError('closed');
      }, Uint8List.fromList([6, 7, 8]));

      expect(ok, isFalse);
      expect(sent, [
        [1, 2, 3, 4, 5],
        [6, 7, 8],
      ]);
      expect(buffer.bufferedBytes, 2);
      expect(buffer.danglingByte, 8);
      expect(buffer.takeWithDangling(), [6, 7, 8]);
    });

    test('sendOrdered with only a dangling byte tries it first and rebuffers everything', () {
      final buffer = Pcm16StreamBuffer()
        ..add(Uint8List.fromList([9]));
      expect(buffer.bufferedBytes, 0);
      expect(buffer.danglingByte, 9);
      final attempts = <List<int>>[];
      final ok = buffer.sendOrdered((chunk) {
        attempts.add(chunk.toList());
        throw StateError('offline');
      }, Uint8List.fromList([10, 11, 12]));

      expect(ok, isFalse);
      expect(attempts, [
        [9],
      ]);
      expect(buffer.takeWithDangling(), [9, 10, 11, 12]);
    });

    test('sendOrdered with an empty buffer sends new data exactly once', () {
      final buffer = Pcm16StreamBuffer();
      final sent = <List<int>>[];
      final ok = buffer.sendOrdered(
        (chunk) => sent.add(chunk.toList()),
        Uint8List.fromList([1, 2, 3]),
      );
      expect(ok, isTrue);
      expect(sent, [
        [1, 2, 3],
      ]);
      expect(buffer.bufferedBytes, 0);
      expect(buffer.danglingByte, isNull);
    });

    test('two failed callbacks then success deliver odd-sized bytes in exact order', () {
      final buffer = Pcm16StreamBuffer();
      var failuresLeft = 2;
      final delivered = <int>[];
      void send(Uint8List chunk) {
        if (failuresLeft > 0) {
          failuresLeft--;
          throw StateError('offline');
        }
        delivered.addAll(chunk);
      }

      expect(
        buffer.sendOrdered(send, Uint8List.fromList([1, 2, 3])),
        isFalse,
      );
      expect(
        buffer.sendOrdered(send, Uint8List.fromList([4, 5])),
        isFalse,
      );
      expect(
        buffer.sendOrdered(send, Uint8List.fromList([6, 7, 8, 9])),
        isTrue,
      );
      expect(delivered, [1, 2, 3, 4, 5, 6, 7, 8, 9]);
      expect(buffer.bufferedBytes, 0);
      expect(buffer.danglingByte, isNull);
    });

    test('takeWithDangling clears the buffer and leaves later state empty', () {
      final buffer = Pcm16StreamBuffer()
        ..add(Uint8List.fromList([1, 2, 3, 4, 5]));
      expect(buffer.takeWithDangling(), [1, 2, 3, 4, 5]);
      expect(buffer.take(), isEmpty);
      expect(buffer.takeWithDangling(), isEmpty);
      expect(buffer.danglingByte, isNull);
      expect(buffer.bufferedBytes, 0);
    });
  });

  group('Pcm16Chunker adversarial edges', () {
    test('input mutation after add does not corrupt buffered bytes', () {
      final chunker = Pcm16Chunker(chunkSeconds: 1);
      final firstPatch = Uint8List.fromList(
        List<int>.generate(100, (i) => i + 1),
      );
      expect(chunker.add(firstPatch), isEmpty);
      firstPatch.fillRange(0, 100, 0);

      final rest = Uint8List.fromList(List<int>.filled(31900, 7));
      final chunks = chunker.add(rest);
      expect(chunks, hasLength(1));
      expect(chunks.single.length, 32000);
      expect(chunks.single.sublist(0, 5), [1, 2, 3, 4, 5]);
      expect(chunks.single[99], 100);
      expect(chunks.single.sublist(100), List<int>.filled(31900, 7));
      expect(chunker.bufferedBytes, 0);
      expect(chunker.flush(), isNull);
    });

    test('mutating returned chunks does not affect later chunks or buffers', () {
      final chunker = Pcm16Chunker(chunkSeconds: 1);
      final payload = List<int>.generate(64000, (i) => i & 0xFF);
      final chunks = chunker.add(payload);
      expect(chunks, hasLength(2));
      chunks.first.fillRange(0, 32000, 0);
      expect(chunks[1], payload.sublist(32000));

      expect(chunker.add(List<int>.filled(10, 9)), isEmpty);
      final tail = chunker.flush();
      expect(tail, List<int>.filled(10, 9));
      tail!.fillRange(0, 10, 0);
      expect(chunker.flush(), isNull);
      expect(chunker.bufferedBytes, 0);
    });

    test('negative chunkSeconds clamps to one second', () {
      final chunker = Pcm16Chunker(chunkSeconds: -5);
      expect(chunker.chunkSeconds, 1);
      expect(chunker.chunkBytes, 32000);
      final chunks = chunker.add(Uint8List(32001));
      expect(chunks, hasLength(1));
      expect(chunks.single.length, 32000);
      expect(chunker.bufferedBytes, 1);
    });

    test('empty adds return empty chunks and keep the partial buffer', () {
      final chunker = Pcm16Chunker(chunkSeconds: 1);
      expect(chunker.add(const <int>[]), isEmpty);
      expect(chunker.bufferedBytes, 0);
      chunker.add(Uint8List(31999));
      expect(chunker.add(const <int>[]), isEmpty);
      expect(chunker.bufferedBytes, 31999);
      final tail = chunker.flush();
      expect(tail, isNotNull);
      expect(tail!.length, 31999);
      expect(chunker.flush(), isNull);
    });

    test('boundary add of chunkBytes + 1 splits and carries the last byte', () {
      final chunker = Pcm16Chunker(chunkSeconds: 1);
      final first = List<int>.generate(32001, (i) => i & 0xFF);
      final firstChunks = chunker.add(first);
      expect(firstChunks, hasLength(1));
      expect(firstChunks.single, first.sublist(0, 32000));
      expect(chunker.bufferedBytes, 1);

      final secondRest = List<int>.generate(31999, (i) => (i + 1) & 0xFF);
      final secondChunks = chunker.add(secondRest);
      expect(secondChunks, hasLength(1));
      expect(secondChunks.single, [...first.sublist(32000), ...secondRest]);
      expect(chunker.bufferedBytes, 0);
      expect(chunker.flush(), isNull);
    });

    test('add after flush forms fresh complete chunks', () {
      final chunker = Pcm16Chunker(chunkSeconds: 1);
      final full = chunker.add(Uint8List(32000 * 2 + 1));
      expect(full, hasLength(2));
      expect(chunker.bufferedBytes, 1);
      expect(chunker.flush()!.length, 1);
      expect(chunker.flush(), isNull);
      final next = chunker.add(Uint8List(32000));
      expect(next, hasLength(1));
      expect(next.single.length, 32000);
      expect(chunker.bufferedBytes, 0);
    });
  });
}
