// The live input level meter is a pure, sample-counted aggregator.
//
// The controller feeds decoded PCM16 into `LiveLevelMeter` from the realtime
// BLE path; the meter is the only source of the hero level bars and the
// self-test verdict. Everything here is offline arithmetic on synthetic
// samples:
//
//   * the window is 4800 samples = 100 ms at the fixed 48 kHz / PCM16 / mono
//     link format (CONTRIBUTING §5-1), so the level updates at 10 Hz no matter
//     how the decoder splits its packets (1x / 2x / 6x Opus frames);
//   * aggregation is by sample count, never by `decodeFrame` call count
//     (`opus_pcm_decoder.dart` can emit up to 5760 samples per call);
//   * the five bars use the same 3x12 visual as the static placeholder, and
//     silence keeps them dark instead of lighting them with stale peaks.

import 'dart:typed_data';

import 'package:anker_recorder/audio/live_level_meter.dart';
import 'package:flutter_test/flutter_test.dart';

/// PCM16 little-endian bytes for [samples].
Uint8List _pcm(List<int> samples) {
  final data = ByteData(samples.length * 2);
  for (var i = 0; i < samples.length; i++) {
    data.setInt16(i * 2, samples[i], Endian.little);
  }
  return data.buffer.asUint8List();
}

/// [count] identical samples of [amplitude].
Uint8List _const(int count, int amplitude) =>
    _pcm(List<int>.filled(count, amplitude));

LiveLevelMeter _meter() {
  final meter = LiveLevelMeter();
  addTearDown(meter.dispose);
  return meter;
}

void main() {
  test('a 48 kHz window is 4800 samples (100 ms)', () {
    expect(LiveLevelMeter.windowSamples, 4800);
    expect(
      LiveLevelMeter.windowBytes,
      9600,
      reason: '48000 samples/s x 0.1 s x 2 bytes',
    );

    final meter = _meter();
    meter.addPcm16(_const(4799, 1000));
    expect(
      meter.debugWindowsFlushed,
      0,
      reason: 'one sample short of 100 ms is still the partial window',
    );
    meter.addPcm16(_const(1, 1000));
    expect(meter.debugWindowsFlushed, 1);
    expect(meter.debugPartialSamples, 0);
  });

  test('five 20 ms frames flush exactly one window', () {
    final meter = _meter();
    // The device frame is 160 B per 20 ms slice: 960 samples / 1920 B.
    for (var i = 0; i < 5; i++) {
      meter.addPcm16(_const(960, 16384));
    }
    expect(
      meter.debugWindowsFlushed,
      1,
      reason: 'aggregation is by sample count, not by decode call count',
    );
    expect(meter.debugPartialSamples, 0);
    expect(meter.value.rmsDb, closeTo(-6.02, 0.01));
  });

  test('a 120 ms multi-frame packet flushes one window and keeps the '
      'remainder', () {
    final meter = _meter();
    // OpusPcmDecoder allows up to six 20 ms frames per packet (5760 samples).
    meter.addPcm16(_const(960 * 6, 16384));
    expect(meter.debugWindowsFlushed, 1);
    expect(
      meter.debugPartialSamples,
      960,
      reason: 'the samples past the 4800-sample window belong to the next one',
    );

    for (var i = 0; i < 4; i++) {
      meter.addPcm16(_const(960, 16384));
    }
    expect(meter.debugWindowsFlushed, 2);
    expect(meter.debugPartialSamples, 0);
  });

  test('samples are int16 little-endian', () {
    final meter = _meter();

    meter.addPcm16(Uint8List.fromList(const [0x00, 0x40]));
    expect(
      meter.debugPartialPeakAbs,
      16384,
      reason: '0x4000 little-endian is +16384',
    );

    meter.reset();
    meter.addPcm16(Uint8List.fromList(const [0x00, 0xC0]));
    expect(
      meter.debugPartialPeakAbs,
      16384,
      reason: '0xC000 little-endian is -16384; the meter keeps abs()',
    );

    meter.reset();
    meter.addPcm16(Uint8List.fromList(const [0xFF, 0x7F]));
    expect(meter.debugPartialPeakAbs, 32767, reason: '0x7FFF is +32767');
  });

  test('RMS/peak map to dBFS and five bars', () {
    final meter = _meter();
    meter.addPcm16(_const(4800, 16384));
    // 16384 / 32768 = 0.5 -> 20*log10(0.5) = -6.02 dBFS.
    expect(meter.value.rmsDb, closeTo(-6.02, 0.01));
    expect(meter.value.peakDb, closeTo(-6.02, 0.01));
    expect(
      meter.value.litBars,
      4,
      reason:
          'passes -48/-36/-24/-12 but not -3: '
          '${LiveLevelMeter.barThresholdsDb}',
    );
    expect(meter.value.clipping, isFalse);

    meter.addPcm16(_const(4800, 32767));
    expect(meter.value.litBars, 5);
    expect(meter.value.peakDb, closeTo(0, 0.01));
  });

  test('clipping is reported when peak reaches -1 dBFS', () {
    final meter = _meter();
    // 20*log10(29250/32768) = -0.986 dB, i.e. >= the -1 dBFS clip threshold.
    meter.addPcm16(_pcm([29250, ...List<int>.filled(4799, 0)]));
    expect(meter.value.peakDb, closeTo(-0.986, 0.01));
    expect(meter.value.clipping, isTrue);

    // 20*log10(29000/32768) = -1.061 dB: below the threshold, no clip.
    meter.addPcm16(_pcm([29000, ...List<int>.filled(4799, 0)]));
    expect(meter.value.peakDb, closeTo(-1.061, 0.01));
    expect(meter.value.clipping, isFalse);
  });

  test('silent windows decay peak hold and light zero bars', () {
    final meter = _meter();
    meter.addPcm16(_const(4800, 32767));
    expect(meter.value.peakHoldDb, closeTo(0, 0.01));

    meter.addPcm16(_const(4800, 0));
    expect(
      meter.value.peakHoldDb,
      closeTo(-10, 0.01),
      reason: 'one silent 100 ms window drops the hold by 10 dB',
    );

    meter.addPcm16(_const(4800, 0));
    expect(meter.value.peakHoldDb, closeTo(-20, 0.01));
    expect(
      meter.value.litBars,
      0,
      reason: 'silence must not light a bar from the decaying peak hold',
    );
    expect(meter.value.clipping, isFalse);
  });

  test('reset clears the partial window', () {
    final meter = _meter();
    meter.addPcm16(_const(4799, 16384));
    meter.reset();
    expect(meter.value, LiveLevel.silent);

    meter.addPcm16(_const(1, 16384));
    expect(
      meter.debugWindowsFlushed,
      0,
      reason: 'the pre-reset 4799 samples must not survive the reset',
    );
  });

  test('an odd byte length never consumes half a sample', () {
    final meter = _meter();
    final odd = Uint8List(9601)..setAll(0, _const(4800, 16384));
    odd[9600] = 0x7F;
    expect(
      () => meter.addPcm16(odd),
      returnsNormally,
      reason: 'the trailing single byte is dropped, not read as int16',
    );
    expect(meter.debugWindowsFlushed, 1);
    expect(meter.debugPartialSamples, 0);
    expect(meter.value.rmsDb, closeTo(-6.02, 0.01));
  });

  test('hasObservers follows listener add/remove', () {
    final meter = _meter();
    void listener() {}

    expect(meter.hasObservers, isFalse);
    meter.addListener(listener);
    expect(meter.hasObservers, isTrue);
    meter.removeListener(listener);
    expect(
      meter.hasObservers,
      isFalse,
      reason:
          'the controller decodes for the level only while a listener exists',
    );
  });
}
