import 'dart:io';
import 'dart:typed_data';

import 'ogg_opus.dart';
import 'opus_pcm_decoder.dart';

/// Outcome of the bounded structural probe on a raw `.opus` export.
///
/// The probe is an *extra* gate before a destructive action (device delete or
/// derived-WAV cleanup); it never replaces the byte/duration completeness rule.
enum OpusSampleVerdict {
  /// Every sampled 160 B frame decoded to one 20 ms 48 kHz mono PCM frame and
  /// none of them is full-scale noise.
  ok,

  /// A sampled frame could not be decoded (empty packet after trim, libopus
  /// rejection, ...).
  undecodable,

  /// The file is not 160 B frame aligned, or a frame decoded to an unexpected
  /// PCM length (for example an all-zero frame decodes as 10 ms).
  oddLength,

  /// Every sampled frame decodes to a full-scale (|sample| >= threshold) PCM
  /// block: the signature of ciphertext being decoded as Opus.
  fullScaleNoise,

  /// libopus is not available in this process. Fail closed: the caller must
  /// refuse the destructive action.
  unavailable,

  /// The file could not be read (missing, permissions, I/O error).
  ioError,
}

/// Bounded, allocation-light sanity check for one raw `.opus` file.
///
/// Checks at most three frames (first / middle / last) of the fixed 160 B
/// frame layout. It never scans a directory and never decodes a whole file, so
/// it is safe to run before each destructive decision. The check is
/// deliberately not a proof of audio quality: libopus happily decodes some
/// bit-flipped frames, so this only catches structural corruption.
class OpusSampleProbe {
  OpusSampleProbe._();

  static const int frameSize = OggOpus.frameSize;
  static const int samplesPerFrame = OggOpus.samplesPerFrame;
  static const int pcmBytesPerFrame = samplesPerFrame * 2;
  static const int maxSamples = 3;

  /// A decoded sample at or above this magnitude counts as full scale.
  ///
  /// The real device stream peaks far below it; a ciphertext slice decoded as
  /// Opus produces near-0 dBFS noise, which lands above this.
  static const int fullScaleThreshold = 30000;

  /// Byte offsets of the frames to probe, in file order.
  ///
  /// Returns an empty list for a non-positive length or a file that is not
  /// frame aligned; [check] maps those to [OpusSampleVerdict.oddLength].
  static List<int> sampleOffsets(int length) {
    if (length <= 0 || length % frameSize != 0) return const [];
    final frames = length ~/ frameSize;
    final indices = <int>{0, (frames - 1) ~/ 2, frames - 1}.toList()..sort();
    return [for (final index in indices) index * frameSize];
  }

  /// Probes [path]. Never throws: every failure has a verdict.
  ///
  /// [decoderFactory] is a test seam only; production uses [OpusPcmDecoder] at
  /// 48 kHz mono. Each sample resets the decoder first so libopus packet-loss
  /// concealment state from one sample cannot leak into the next.
  static Future<OpusSampleVerdict> check(
    String path, {
    OpusPcmDecoder Function()? decoderFactory,
  }) async {
    RandomAccessFile? input;
    final decoder = (decoderFactory ?? OpusPcmDecoder.new)();
    try {
      final length = await File(path).length();
      if (length <= 0) return OpusSampleVerdict.ioError;
      final offsets = sampleOffsets(length);
      if (offsets.isEmpty) return OpusSampleVerdict.oddLength;
      if (!decoder.ensureStarted()) return OpusSampleVerdict.unavailable;
      input = await File(path).open();
      var allFullScale = true;
      for (final offset in offsets) {
        await input.setPosition(offset);
        final raw = await input.read(frameSize);
        if (raw.length != frameSize) return OpusSampleVerdict.ioError;
        decoder.reset();
        if (!decoder.ensureStarted()) return OpusSampleVerdict.unavailable;
        final pcm = decoder.decodeFrame(Uint8List.fromList(raw));
        if (pcm == null || pcm.isEmpty) return OpusSampleVerdict.undecodable;
        if (pcm.length != pcmBytesPerFrame) {
          return OpusSampleVerdict.oddLength;
        }
        if (_peak(pcm) < fullScaleThreshold) allFullScale = false;
      }
      return allFullScale
          ? OpusSampleVerdict.fullScaleNoise
          : OpusSampleVerdict.ok;
    } on FileSystemException {
      return OpusSampleVerdict.ioError;
    } catch (_) {
      return OpusSampleVerdict.ioError;
    } finally {
      try {
        await input?.close();
      } catch (_) {}
      decoder.dispose();
    }
  }

  static int _peak(Uint8List pcm) {
    final data = ByteData.sublistView(pcm);
    var peak = 0;
    for (var offset = 0; offset + 1 < pcm.length; offset += 2) {
      final value = data.getInt16(offset, Endian.little);
      final magnitude = value < 0 ? -value : value;
      if (magnitude > peak) peak = magnitude;
    }
    return peak;
  }
}
