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
      // Default minSpeechMs is 300 ms: a 200 ms blip is still dropped.
      segmenter.addPcm16(_pcm16k(200, amplitude: 12000));
      segmenter.addPcm16(_pcm16k(900, amplitude: 0));
      segmenter.flush();
      expect(segments, isEmpty);
    });

    test('explicit minSpeechMs config still rejects a 400 ms blip', () {
      final segments = <Uint8List>[];
      final segmenter = LocalStreamSegmenter(
        config: const LocalStreamSegmenterConfig(minSpeechMs: 800),
        onSegment: segments.add,
      );
      segmenter.addPcm16(_pcm16k(400, amplitude: 12000));
      segmenter.addPcm16(_pcm16k(900, amplitude: 0));
      segmenter.flush();
      expect(segments, isEmpty);
    });

    test('real D3200 low-level speech (~0.0065 RMS) is detected with new defaults', () {
      final segments = <Uint8List>[];
      final segmenter = LocalStreamSegmenter(onSegment: segments.add);
      expect(segmenter.activeThreshold, closeTo(0.0025, 1e-9));
      // amplitude 369 in this helper is RMS ≈ 0.0065 FS, peak ≈ 0.011 FS
      // (matches real D3200 raw 16 kHz PCM without sound-field AGC).
      segmenter.addPcm16(_pcm16k(1000, amplitude: 369));
      segmenter.addPcm16(_pcm16k(760, amplitude: 0));
      expect(segments, hasLength(1));
      expect(segments.single.length, _bytesForMs(1160));
      expect(segmenter.noiseFloor, 0);
    });

    test('lowered minimum speech duration emits short 300 ms utterances', () {
      final emitted = <Uint8List>[];
      final short = LocalStreamSegmenter(onSegment: emitted.add);
      short.addPcm16(_pcm16k(300, amplitude: 369));
      short.addPcm16(_pcm16k(900, amplitude: 0));
      expect(emitted, hasLength(1));

      final dropped = <Uint8List>[];
      final tooShort = LocalStreamSegmenter(onSegment: dropped.add);
      tooShort.addPcm16(_pcm16k(280, amplitude: 369));
      tooShort.addPcm16(_pcm16k(900, amplitude: 0));
      expect(dropped, isEmpty);
    });

    test('adaptive noise floor tracks steady background on inactive frames only', () {
      final segments = <Uint8List>[];
      final segmenter = LocalStreamSegmenter(onSegment: segments.add);
      segmenter.addPcm16(_pcm16k(2000, amplitude: 0));
      expect(segmenter.noiseFloor, 0, reason: 'pure zero keeps the base floor');
      expect(segmenter.activeThreshold, closeTo(0.0025, 1e-9));

      // Steady background below the base threshold (RMS ≈ 0.00212).
      segmenter.addPcm16(_pcm16k(5000, amplitude: 120));
      expect(segmenter.noiseFloor, greaterThan(0.002));
      expect(segmenter.activeThreshold, greaterThan(0.004));
      final raisedThreshold = segmenter.activeThreshold;

      // RMS ≈ 0.00404: above the base 0.0025 but below the adaptive threshold
      // (~0.00463), so a short burst stays background and only slowly raises
      // the floor instead of becoming a false speech segment.
      segmenter.addPcm16(_pcm16k(200, amplitude: 230));
      expect(segmenter.hasActiveSpeech, isFalse);
      expect(segments, isEmpty);
      expect(segmenter.activeThreshold, greaterThanOrEqualTo(raisedThreshold));

      // Real D3200-level speech (RMS ≈ 0.0065) still crosses the raised floor.
      segmenter.addPcm16(_pcm16k(400, amplitude: 369));
      segmenter.addPcm16(_pcm16k(900, amplitude: 0));
      expect(segments, hasLength(1));
    });

    test('noise floor EMA is capped by noiseFloorMax', () {
      final segments = <Uint8List>[];
      final segmenter = LocalStreamSegmenter(
        config: const LocalStreamSegmenterConfig(
          rmsThreshold: 0.02,
          noiseFloorMax: 0.008,
          noiseFloorEmaAlpha: 0.5,
        ),
        onSegment: segments.add,
      );
      // RMS ≈ 0.0194 is inactive under rmsThreshold 0.02; without the cap
      // the EMA would climb to that level.
      segmenter.addPcm16(_pcm16k(1000, amplitude: 1100));
      expect(segmenter.noiseFloor, lessThanOrEqualTo(0.008));
      expect(segmenter.noiseFloor, greaterThan(0.007));
      expect(segmenter.activeThreshold, closeTo(0.02, 1e-9));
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

  group('normalizePcm16ForLocalEngine', () {
    Uint8List pcmOf(List<int> samples) {
      final bytes = Uint8List(samples.length * 2);
      final data = ByteData.sublistView(bytes);
      for (var i = 0; i < samples.length; i++) {
        data.setInt16(i * 2, samples[i], Endian.little);
      }
      return bytes;
    }

    int peakOf(Uint8List bytes) {
      final data = ByteData.sublistView(bytes);
      var peak = 0;
      for (var i = 0; i + 1 < bytes.length; i += 2) {
        final sample = data.getInt16(i, Endian.little);
        final magnitude = sample < 0 ? -sample : sample;
        if (magnitude > peak) peak = magnitude;
      }
      return peak;
    }

    test('leaves silence and already-loud audio untouched', () {
      final silence = pcmOf(List<int>.filled(16, 0));
      expect(identical(normalizePcm16ForLocalEngine(silence), silence), isTrue);
      expect(peakOf(normalizePcm16ForLocalEngine(silence)), 0);

      // Peak 0.00198 FS is at or below the 0.002 silence floor.
      final veryQuiet = pcmOf(List<int>.filled(16, 65));
      expect(
        identical(normalizePcm16ForLocalEngine(veryQuiet), veryQuiet),
        isTrue,
      );
      expect(peakOf(normalizePcm16ForLocalEngine(veryQuiet)), 65);

      // Peak 0.8 FS is already loud: pass through unchanged.
      final loud = pcmOf(List<int>.filled(16, 26214));
      expect(identical(normalizePcm16ForLocalEngine(loud), loud), isTrue);
      expect(peakOf(normalizePcm16ForLocalEngine(loud)), 26214);
    });

    test('amplifies low peak toward target with at most 10x gain', () {
      // Peak 0.015 FS (real D3200 range): 10x cap applies.
      final low = pcmOf(const [496, -496, 248, -248, 0, 496]);
      final lowOut = normalizePcm16ForLocalEngine(low);
      expect(identical(lowOut, low), isFalse);
      expect(peakOf(lowOut), 4960);
      final lowData = ByteData.sublistView(lowOut);
      expect(lowData.getInt16(0, Endian.little), 4960);
      expect(lowData.getInt16(2, Endian.little), -4960);

      // Peak 0.1 FS: gain 5x reaches the 0.5 FS target.
      final medium = pcmOf(const [3277, -3277, 1000]);
      final mediumOut = normalizePcm16ForLocalEngine(medium);
      expect(peakOf(mediumOut), closeTo(16385, 1));

      // Strict boundary: peak 66 is just above 0.002 FS and gets scaled.
      final edge = pcmOf(const [66, -66]);
      expect(peakOf(normalizePcm16ForLocalEngine(edge)), 660);
    });

    test('preserves odd trailing byte and empty input', () {
      final empty = Uint8List(0);
      expect(identical(normalizePcm16ForLocalEngine(empty), empty), isTrue);
      final odd = Uint8List.fromList(<int>[0x80, 0x01, 0x7f]);
      final out = normalizePcm16ForLocalEngine(odd);
      expect(out.length, 3);
      expect(out[2], 0x7f);
      expect(peakOf(out.sublist(0, 2)), 3840);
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
