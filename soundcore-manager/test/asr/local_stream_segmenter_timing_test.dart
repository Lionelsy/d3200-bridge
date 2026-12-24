import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_service/local_stream_segmenter.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _pcm16k(int milliseconds, {int amplitude = 12000}) {
  const sampleRate = 16000;
  final samples = sampleRate * milliseconds ~/ 1000;
  final bytes = Uint8List(samples * 2);
  final data = ByteData.sublistView(bytes);
  for (var index = 0; index < samples; index++) {
    final value = amplitude == 0
        ? 0
        : (((index % 32) - 16) * amplitude ~/ 16);
    data.setInt16(index * 2, value.clamp(-32768, 32767), Endian.little);
  }
  return bytes;
}

int _bytesForMs(int milliseconds) => 16000 * 2 * milliseconds ~/ 1000;

void main() {
  group('LocalStreamSegmenter timestamps', () {
    test('reports stream-relative start/end including pre-roll and hangover', () {
      final timed = <({Uint8List pcm, int startMs, int endMs})>[];
      final plain = <Uint8List>[];
      final segmenter = LocalStreamSegmenter(
        onSegment: plain.add,
        onTimedSegment: (pcm, startMs, endMs) {
          timed.add((pcm: pcm, startMs: startMs, endMs: endMs));
        },
      );

      segmenter.addPcm16(_pcm16k(1000, amplitude: 0));
      segmenter.addPcm16(_pcm16k(1000, amplitude: 12000));
      segmenter.addPcm16(_pcm16k(800, amplitude: 0));

      expect(timed, hasLength(1));
      expect(plain, hasLength(1));
      // 200 ms pre-roll before speech starts at 1000 ms, and 160 ms hangover
      // after speech ends at 2000 ms.
      expect(timed.single.startMs, 800);
      expect(timed.single.endMs, 2160);
      expect(timed.single.endMs - timed.single.startMs, 1360);
      expect(timed.single.pcm.length, _bytesForMs(1360));
      expect(timed.single.pcm, plain.single);
    });

    test('continues the timeline across multiple committed segments', () {
      final timed = <({int startMs, int endMs})>[];
      final segmenter = LocalStreamSegmenter(
        onTimedSegment: (_, startMs, endMs) {
          timed.add((startMs: startMs, endMs: endMs));
        },
      );

      segmenter.addPcm16(_pcm16k(1000, amplitude: 0));
      segmenter.addPcm16(_pcm16k(1000, amplitude: 12000));
      segmenter.addPcm16(_pcm16k(800, amplitude: 0));
      expect(timed, hasLength(1));
      expect(timed.single.startMs, 800);
      expect(timed.single.endMs, 2160);

      // Stream clock continues: second speech starts at 3400 ms.
      segmenter.addPcm16(_pcm16k(600, amplitude: 0));
      segmenter.addPcm16(_pcm16k(1000, amplitude: 12000));
      segmenter.addPcm16(_pcm16k(800, amplitude: 0));
      expect(timed, hasLength(2));
      expect(timed[1].startMs, greaterThanOrEqualTo(2160));
      expect(timed[1].startMs, 3200);
      expect(timed[1].endMs - timed[1].startMs, 1360);
      expect(timed[1].startMs, timed[0].endMs + 1040);
    });

    test('flush emits residual speech with its true start and end', () {
      final timed = <({int startMs, int endMs})>[];
      final segmenter = LocalStreamSegmenter(
        onTimedSegment: (_, startMs, endMs) {
          timed.add((startMs: startMs, endMs: endMs));
        },
      );
      segmenter.addPcm16(_pcm16k(1000, amplitude: 12000));
      expect(timed, isEmpty);
      segmenter.flush();
      expect(timed, hasLength(1));
      expect(timed.single.startMs, 0);
      expect(timed.single.endMs, 1000);
      segmenter.flush();
      expect(timed, hasLength(1));
    });

    test('timestamps stay accurate with arbitrary chunk sizes and byte splits', () {
      final timed = <({Uint8List pcm, int startMs, int endMs})>[];
      final segmenter = LocalStreamSegmenter(
        onTimedSegment: (pcm, startMs, endMs) {
          timed.add((pcm: pcm, startMs: startMs, endMs: endMs));
        },
      );
      final silence = _pcm16k(500, amplitude: 0);
      final speech = _pcm16k(1000, amplitude: 12000);
      final tail = _pcm16k(800, amplitude: 0);
      final joined = Uint8List.fromList([...silence, ...speech, ...tail]);
      // Feed odd 7-byte chunks so frame parsing has to carry bytes across
      // addPcm16 calls.
      for (var offset = 0; offset < joined.length; offset += 7) {
        final end = offset + 7 < joined.length ? offset + 7 : joined.length;
        segmenter.addPcm16(joined.sublist(offset, end));
      }
      expect(timed, hasLength(1));
      expect(timed.single.startMs, 300);
      expect(timed.single.endMs, 1660);
      expect(timed.single.endMs - timed.single.startMs, 1360);
      expect(timed.single.pcm.length, _bytesForMs(1360));
    });
  });
}
