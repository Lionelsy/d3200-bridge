import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

/// Fixed-shape fixtures for the WAV-cleanup suites.
///
/// A cleanup candidate only needs the file *shape* the app writes, not
/// decodable audio: the rules read the 44-byte WAV header, the Opus length and
/// the Opus head/tail fingerprint. The bytes below therefore are synthetic but
/// exactly frame-aligned, and the WAV header is byte-compatible with
/// `OpusWave._wavHeader(pcmLength)`.
const int opusFrameBytes = 160;
const int pcmBytesPerOpusFrame = 1920;
const int wavHeaderBytes = 44;

/// Synthetic raw Opus payload: `frames * 160` bytes, never starting with
/// `OggS`, deterministic per [seed].
Uint8List opusPayload(int frames, {int seed = 0xBC}) {
  if (frames <= 0) throw ArgumentError.value(frames, 'frames');
  final bytes = Uint8List(frames * opusFrameBytes);
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = (seed + i * 31 + (i >> 3)) & 0xFF;
  }
  // Keep the first four bytes away from the Ogg magic regardless of [seed].
  if (bytes[0] == 0x4F &&
      bytes[1] == 0x67 &&
      bytes[2] == 0x67 &&
      bytes[3] == 0x53) {
    bytes[0] = 0xBC;
  }
  return bytes;
}

/// The exact 44-byte header `OpusWave` writes for [opusBytes] of raw frames,
/// plus zeroed PCM data of `frames * 1920` bytes.
Uint8List wavForOpus(int opusBytes) {
  if (opusBytes <= 0 || opusBytes % opusFrameBytes != 0) {
    throw ArgumentError.value(opusBytes, 'opusBytes');
  }
  final pcmBytes = (opusBytes ~/ opusFrameBytes) * pcmBytesPerOpusFrame;
  final data = ByteData(wavHeaderBytes + pcmBytes);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      data.setUint8(offset + i, value.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  data.setUint32(4, 36 + pcmBytes, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little); // PCM
  data.setUint16(22, 1, Endian.little); // mono
  data.setUint32(24, 48000, Endian.little);
  data.setUint32(28, 96000, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  data.setUint32(40, pcmBytes, Endian.little);
  return data.buffer.asUint8List();
}

/// Base path (`<dir>/<id>` or `<dir>/<id>_<label>`) without a suffix.
String exportStem(Directory directory, int fileId, {String? label}) =>
    p.join(directory.path, label == null ? '$fileId' : '${fileId}_$label');

/// Writes a proven pair. The Opus mtime is one second older than the WAV's so
/// the `opus.mtime <= wav.mtime` gate holds even on coarse filesystems.
({String wavPath, String opusPath}) writeWavPair(
  Directory directory,
  int fileId, {
  int frames = 2,
  String? label,
  DateTime? opusModified,
  DateTime? wavModified,
}) {
  final stem = exportStem(directory, fileId, label: label);
  final opus = File('$stem.opus')
    ..writeAsBytesSync(opusPayload(frames), flush: true);
  final wav = File('$stem.wav')
    ..writeAsBytesSync(wavForOpus(frames * opusFrameBytes), flush: true);
  final opusAt = opusModified ?? DateTime(2026, 1, 1, 12);
  final wavAt = wavModified ?? opusAt.add(const Duration(seconds: 1));
  opus.setLastModifiedSync(opusAt);
  wav.setLastModifiedSync(wavAt);
  return (wavPath: wav.path, opusPath: opus.path);
}

/// Writes a `.wav` with no raw Opus beside it.
String writeWavOnly(
  Directory directory,
  int fileId, {
  int frames = 1,
  String? label,
  DateTime? modified,
}) {
  final stem = exportStem(directory, fileId, label: label);
  final wav = File('$stem.wav')
    ..writeAsBytesSync(wavForOpus(frames * opusFrameBytes), flush: true);
  wav.setLastModifiedSync(modified ?? DateTime(2026, 1, 1, 12));
  return wav.path;
}

/// Rewrites the WAV's mtime without touching its bytes.
void setModified(File file, DateTime value) => file.setLastModifiedSync(value);
