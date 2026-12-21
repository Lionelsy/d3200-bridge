import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show compute, kDebugMode, visibleForTesting;

import '../l10n/app_l10n.dart';
import 'ogg_opus.dart';
import 'opus_pcm_decoder.dart';

/// Converts the D3200's raw fixed-size Opus frames to a standard PCM WAV file.
class OpusWave {
  OpusWave._();

  static const sampleRate = 48000;
  static const channels = 1;
  static const bitsPerSample = 16;

  /// Test-only gate awaited in [convertRawFile] before it touches the file
  /// system.
  ///
  /// Tests complete this future to observe what the app does while a `.opus`
  /// conversion is still running. It must stay `null` in production: no
  /// production code reads or assigns it, and a `null` gate makes
  /// [convertRawFile] behave exactly as before.
  @visibleForTesting
  static Future<void>? debugConvertGate;

  /// Test-only decoder factory for [convertRawFile].
  ///
  /// The host test runner may have no libopus, so tests can inject a scripted
  /// decoder to exercise successful frames followed by a failing short tail.
  /// It must stay `null` in production: a null factory runs the conversion on
  /// a worker isolate with the real [OpusPcmDecoder].
  @visibleForTesting
  static OpusPcmDecoder Function()? debugDecoderFactory;

  static Future<String> convertRawFile(String path) async {
    if (path.endsWith('.wav')) return path;
    if (path.endsWith('.opus.bin')) {
      throw StateError(AppL10n.current.audioErrorRawEncrypted);
    }

    // Awaited after the two format early-returns and before any file access so
    // a held gate never touches (or creates) files; when it is released the
    // conversion continues on its normal path. `kDebugMode` makes the field
    // inert in profile/release builds even if something were to assign it.
    if (kDebugMode) {
      final gate = debugConvertGate;
      if (gate != null) await gate;
    }

    final source = File(path);
    if (!await source.exists()) {
      throw StateError(AppL10n.current.audioErrorFileMissing(path));
    }
    if (await source.length() == 0) {
      throw StateError(AppL10n.current.audioErrorEmptyFile);
    }

    final input = await source.open();
    try {
      final prefix = await input.read(12);
      if (OggOpus.isOgg(prefix)) {
        throw StateError(AppL10n.current.asrLocalRawOpusRequired);
      }
    } finally {
      await input.close();
    }

    final wavPath = path.endsWith('.opus')
        ? '${path.substring(0, path.length - 5)}.wav'
        : '$path.wav';
    final partial = File('$wavPath.part');
    var completed = false;
    try {
      final job = (source: path, partial: partial.path);
      final debugDecoder = kDebugMode ? debugDecoderFactory : null;
      final Future<int> conversion = debugDecoder == null
          ? compute(_convertToPartial, job)
          : _convertToPartial(job);
      final pcmLength = await conversion;
      if (pcmLength == 0) {
        throw StateError(AppL10n.current.asrLocalOpusDecodeFailed);
      }
      completed = true;
    } finally {
      if (!completed && await partial.exists()) {
        try {
          await partial.delete();
        } catch (_) {
          // Best effort: the remnant is still a `.wav.part`, which the
          // startup cleanup sweeps.
        }
      }
    }

    await _publishPartial(partial, wavPath);
    return wavPath;
  }

  /// Worker-isolate entry point for [convertRawFile]: decodes raw Opus frames
  /// into the WAV partial and returns the PCM byte count (0 when nothing
  /// decoded, so the caller can raise the pinned error and clean up).
  static Future<int> _convertToPartial(
    ({String source, String partial}) job,
  ) async {
    final input = await File(job.source).open();
    OpusPcmDecoder? decoder;
    RandomAccessFile? output;
    try {
      decoder =
          (kDebugMode ? debugDecoderFactory?.call() : null) ??
          OpusPcmDecoder(outputSampleRate: sampleRate);
      output = await File(job.partial).open(mode: FileMode.write);
      final pcmDecoder = decoder;
      final out = output;
      await out.writeFrom(_wavHeader(0));
      final pcmBatch = BytesBuilder(copy: false);
      var pcmLength = 0;
      var carry = Uint8List(0);
      while (true) {
        final chunk = await input.read(OggOpus.frameSize * 100);
        if (chunk.isEmpty) {
          if (carry.isNotEmpty) {
            final pcm = pcmDecoder.decodeFrame(carry);
            if (pcm != null && pcm.isNotEmpty) {
              pcmBatch.add(pcm);
              pcmLength += pcm.length;
            }
          }
          break;
        }

        final data = carry.isEmpty
            ? chunk
            : (Uint8List(carry.length + chunk.length)
                ..setRange(0, carry.length, carry)
                ..setRange(carry.length, carry.length + chunk.length, chunk));
        final completeLength =
            (data.length ~/ OggOpus.frameSize) * OggOpus.frameSize;
        for (
          var offset = 0;
          offset < completeLength;
          offset += OggOpus.frameSize
        ) {
          final pcm = pcmDecoder.decodeFrame(
            Uint8List.sublistView(data, offset, offset + OggOpus.frameSize),
          );
          if (pcm != null && pcm.isNotEmpty) {
            pcmBatch.add(pcm);
            pcmLength += pcm.length;
          }
        }
        carry = completeLength == data.length
            ? Uint8List(0)
            : Uint8List.fromList(data.sublist(completeLength));
        if (pcmBatch.isNotEmpty) {
          await out.writeFrom(pcmBatch.takeBytes());
        }
      }
      if (pcmBatch.isNotEmpty) {
        await out.writeFrom(pcmBatch.takeBytes());
      }
      if (pcmLength == 0) return 0;
      await out.setPosition(0);
      await out.writeFrom(_wavHeader(pcmLength));
      await out.flush();
      return pcmLength;
    } finally {
      // Nested so a failing close cannot skip the remaining cleanup handles.
      try {
        await input.close();
      } finally {
        try {
          if (output != null) await output.close();
        } finally {
          decoder?.dispose();
        }
      }
    }
  }

  /// Test-only: the commit step of [convertRawFile]. Exposed so a unit test can
  /// pin the atomic overwrite without a real Opus payload (the host test runner
  /// has no libopus).
  @visibleForTesting
  static Future<void> debugPublishPartial(File partial, String wavPath) =>
      _publishPartial(partial, wavPath);

  /// Renames the finished partial over the target. `rename(2)` replaces the
  /// target atomically; the target must never be deleted first, otherwise a
  /// crash between delete and rename would lose the previous take's WAV.
  static Future<void> _publishPartial(File partial, String wavPath) async {
    await partial.rename(wavPath);
  }

  static Uint8List _wavHeader(int pcmLength) {
    final byteRate = sampleRate * channels * bitsPerSample ~/ 8;
    final blockAlign = channels * bitsPerSample ~/ 8;
    final header = ByteData(44);
    _ascii(header, 0, 'RIFF');
    header.setUint32(4, 36 + pcmLength, Endian.little);
    _ascii(header, 8, 'WAVE');
    _ascii(header, 12, 'fmt ');
    header.setUint32(16, 16, Endian.little);
    header.setUint16(20, 1, Endian.little);
    header.setUint16(22, channels, Endian.little);
    header.setUint32(24, sampleRate, Endian.little);
    header.setUint32(28, byteRate, Endian.little);
    header.setUint16(32, blockAlign, Endian.little);
    header.setUint16(34, bitsPerSample, Endian.little);
    _ascii(header, 36, 'data');
    header.setUint32(40, pcmLength, Endian.little);
    return header.buffer.asUint8List();
  }

  static void _ascii(ByteData data, int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      data.setUint8(offset + i, value.codeUnitAt(i));
    }
  }
}
