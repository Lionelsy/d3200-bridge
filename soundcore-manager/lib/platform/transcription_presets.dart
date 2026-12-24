// Synthetic test audio used by 「发送测试音频」.
//
// Deliberately NOT named `asr_*.dart`: the ASR-source audit forbids model
// names and local-runtime tokens in `asr_*` files. This file stays pure data:
// no file/process I/O, no asset, no network.
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// 1.5 s of deterministic stereo-free test tone: 440 Hz + 660 Hz, 16 kHz,
/// PCM16 mono, with a 10 ms linear fade in/out.
///
/// Synthesized in code on purpose: no audio asset has to be packaged or
/// licensed, and two calls return byte-identical output. Summed peak is about
/// 0.18 FS — audible but never close to clipping — so the upload exercises the
/// real transcription path without shipping a speech recording.
Uint8List buildAsrTestPcm16k() {
  const sampleRate = 16000;
  const milliseconds = 1500;
  const toneHzA = 440.0;
  const toneHzB = 660.0;
  // Each tone at 0.09 FS; the sum peaks around 0.18 FS.
  const toneAmplitude = 0.09;
  const sampleCount = sampleRate * milliseconds ~/ 1000;
  const fadeSamples = sampleRate * 10 ~/ 1000;

  final pcm = Uint8List(sampleCount * 2);
  final view = ByteData.sublistView(pcm);
  for (var i = 0; i < sampleCount; i++) {
    final seconds = i / sampleRate;
    final wave =
        math.sin(2 * math.pi * toneHzA * seconds) +
        math.sin(2 * math.pi * toneHzB * seconds);
    // Linear fade in/out keeps the WAV from starting or ending on a step.
    double gain = 1;
    if (i < fadeSamples) {
      gain = i / fadeSamples;
    } else if (i >= sampleCount - fadeSamples) {
      gain = (sampleCount - 1 - i) / fadeSamples;
    }
    final sample = (32767 * toneAmplitude * wave * gain).round().clamp(
      -32768,
      32767,
    );
    view.setInt16(i * 2, sample, Endian.little);
  }
  return pcm;
}
