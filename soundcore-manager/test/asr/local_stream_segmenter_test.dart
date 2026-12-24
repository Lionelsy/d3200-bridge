import 'dart:convert';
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
  group('LocalStreamSegmenter', () {
    test('skips silence and keeps 200 ms pre-roll on speech', () {
      final segments = <Uint8List>[];
      final drafts = <Uint8List>[];
      final segmenter = LocalStreamSegmenter(
        onSegment: segments.add,
        onDraft: drafts.add,
      );

      segmenter.addPcm16(_pcm16k(2000, amplitude: 0));
      segmenter.flush();
      expect(segments, isEmpty, reason: 'pure silence must not submit');
      expect(drafts, isEmpty);

      segmenter.addPcm16(_pcm16k(1000, amplitude: 0));
      segmenter.addPcm16(_pcm16k(1000, amplitude: 12000));
      segmenter.addPcm16(_pcm16k(800, amplitude: 0));

      expect(segments, hasLength(1));
      // 200 ms pre-roll + 1000 ms speech + 160 ms hangover.
      expect(segments.single.length, _bytesForMs(1360));
      final preRoll = segments.single.sublist(0, _bytesForMs(200));
      expect(preRoll.every((byte) => byte == 0), isTrue);
      expect(drafts, isEmpty);
    });

    test('discards short blips shorter than minimum speech duration', () {
      final segments = <Uint8List>[];
      final segmenter = LocalStreamSegmenter(
        config: const LocalStreamSegmenterConfig(),
        onSegment: segments.add,
      );
      segmenter.addPcm16(_pcm16k(400, amplitude: 12000));
      segmenter.addPcm16(_pcm16k(900, amplitude: 0));
      segmenter.flush();
      expect(segments, isEmpty);
    });

    test('emits at natural pause only after speech and pause thresholds', () {
      final segments = <Uint8List>[];
      final segmenter = LocalStreamSegmenter(onSegment: segments.add);
      segmenter.addPcm16(_pcm16k(1000, amplitude: 12000));
      segmenter.addPcm16(_pcm16k(680, amplitude: 0));
      expect(segments, isEmpty, reason: 'pause threshold is 700 ms');
      segmenter.addPcm16(_pcm16k(20, amplitude: 0));
      expect(segments, hasLength(1));
      expect(segments.single.length, _bytesForMs(1160));
    });

    test('emits draft previews every 3 s after 4 s of speech', () {
      final segments = <Uint8List>[];
      final drafts = <Uint8List>[];
      final segmenter = LocalStreamSegmenter(
        onSegment: segments.add,
        onDraft: drafts.add,
      );
      for (var step = 0; step < 200; step++) {
        segmenter.addPcm16(_pcm16k(20, amplitude: 12000));
      }
      expect(segments, isEmpty);
      expect(drafts, hasLength(1));
      expect(drafts.single.length, _bytesForMs(4000));

      for (var step = 0; step < 150; step++) {
        segmenter.addPcm16(_pcm16k(20, amplitude: 12000));
      }
      expect(drafts, hasLength(2));
      expect(drafts.last.length, _bytesForMs(7000));
      expect(segments, isEmpty);

      segmenter.flush();
      expect(segments, hasLength(1));
      expect(segments.single.length, _bytesForMs(7000));
      expect(drafts, hasLength(2));
    });

    test('soft cuts at lowest RMS frame in trailing 2 s window', () {
      final segments = <Uint8List>[];
      final segmenter = LocalStreamSegmenter(onSegment: segments.add);
      // 14.5 s loud speech, one quiet frame at 14.5 s, then loud tail.
      segmenter.addPcm16(_pcm16k(14500, amplitude: 12000));
      segmenter.addPcm16(_pcm16k(20, amplitude: 10));
      segmenter.addPcm16(_pcm16k(1480, amplitude: 12000));
      expect(segments, hasLength(1));
      expect(segments.single.length, _bytesForMs(14520));
      expect(segmenter.hasActiveSpeech, isTrue);
      segmenter.flush();
      expect(segments, hasLength(2));
      expect(segments[1].length, _bytesForMs(1480));
    });

    test('ignores low RMS outside the trailing soft-cut window', () {
      final segments = <Uint8List>[];
      final segmenter = LocalStreamSegmenter(onSegment: segments.add);
      segmenter.addPcm16(_pcm16k(2000, amplitude: 12000));
      // Quiet frame well outside the last 2 s when the cut triggers.
      segmenter.addPcm16(_pcm16k(20, amplitude: 10));
      segmenter.addPcm16(_pcm16k(13000, amplitude: 12000));
      // Quiet frame inside the last 2 s window (at 15020 ms).
      segmenter.addPcm16(_pcm16k(20, amplitude: 600));
      segmenter.addPcm16(_pcm16k(960, amplitude: 12000));
      expect(segments, hasLength(1));
      // The last-window quiet frame is at 15020 ms, not the earlier 2000 ms.
      expect(segments.single.length, _bytesForMs(15040));
    });

    test('flush submits residual valid speech once and drops silence', () {
      final segments = <Uint8List>[];
      final segmenter = LocalStreamSegmenter(onSegment: segments.add);
      segmenter.addPcm16(_pcm16k(1000, amplitude: 12000));
      expect(segments, isEmpty);
      segmenter.flush();
      expect(segments, hasLength(1));
      expect(segments.single.length, _bytesForMs(1000));
      segmenter.flush();
      expect(segments, hasLength(1));

      final silentSegments = <Uint8List>[];
      final silent = LocalStreamSegmenter(onSegment: silentSegments.add);
      silent.addPcm16(_pcm16k(1500, amplitude: 0));
      silent.flush();
      expect(silentSegments, isEmpty);
    });

    test('backpressure pauses drafts and relaxes pause cadence', () {
      final segments = <Uint8List>[];
      final drafts = <Uint8List>[];
      final segmenter = LocalStreamSegmenter(
        onSegment: segments.add,
        onDraft: drafts.add,
      );
      segmenter.observeInference(inferenceMs: 800, audioMs: 1000);
      expect(segmenter.rtfEma, closeTo(0.8, 1e-9));
      expect(segmenter.isBackpressured, isTrue);
      expect(segmenter.effectivePauseMs, 1000);

      segmenter.addPcm16(_pcm16k(5000, amplitude: 12000));
      expect(drafts, isEmpty, reason: 'drafts suppressed while backpressured');

      segmenter.addPcm16(_pcm16k(720, amplitude: 0));
      expect(segments, isEmpty, reason: '700 ms pause is relaxed under load');
      segmenter.addPcm16(_pcm16k(300, amplitude: 0));
      expect(segments, hasLength(1));

      // Fast samples bring the EMA back under the recovery threshold.
      for (var index = 0; index < 3; index++) {
        segmenter.observeInference(inferenceMs: 100, audioMs: 1000);
      }
      expect(segmenter.isBackpressured, isFalse);
      expect(segmenter.effectivePauseMs, 700);

      segmenter.addPcm16(_pcm16k(4000, amplitude: 12000));
      expect(drafts, hasLength(1));
    });
  });

  group('local stream context', () {
    test('combines hotwords and previous committed tail', () {
      final previous = '${'a' * 100}TAIL-END';
      final context = buildLocalStreamContext(
        hotwords: 'Anker soundcore',
        previousText: previous,
      );
      expect(context, startsWith('Anker soundcore '));
      expect(context, endsWith('TAIL-END'));
      final tail = context.substring('Anker soundcore '.length);
      expect(tail.runes.length, 48);
      expect(context, isNot(contains('a' * 41)));
    });

    test('returns empty when context is unsupported or inputs empty', () {
      expect(
        buildLocalStreamContext(
          hotwords: 'Anker',
          previousText: 'previous',
          supportsContext: false,
        ),
        isEmpty,
      );
      expect(
        buildLocalStreamContext(hotwords: '  ', previousText: '  '),
        isEmpty,
      );
    });

    test('truncates on UTF-8 byte boundaries and keeps previous tail', () {
      final chinese = '\u4e2d' * 10;
      final truncated = truncateUtf8ToBytes(chinese, 8);
      expect(truncated.runes.length, 2);
      expect(utf8.encode(truncated).length, lessThanOrEqualTo(8));
      expect(utf8.decode(utf8.encode(truncated)), truncated);

      final tail = '\u5c3e\u5df4';
      final capped = buildLocalStreamContext(
        hotwords: 'h' * 3000,
        previousText: '${'x' * 100}$tail',
        maxBytes: 64,
      );
      expect(utf8.encode(capped).length, lessThanOrEqualTo(64));
      expect(capped, endsWith(tail));
      expect(utf8.decode(utf8.encode(capped)), capped);

      final tiny = buildLocalStreamContext(
        hotwords: chinese,
        previousText: '',
        maxBytes: 7,
      );
      expect(utf8.encode(tiny).length, lessThanOrEqualTo(7));
      expect(utf8.decode(utf8.encode(tiny)), tiny);
    });
  });
}
