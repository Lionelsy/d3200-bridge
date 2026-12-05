import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/audio_duration.dart';
import 'package:anker_recorder/audio/ogg_opus.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('audio-duration-');
  });

  tearDown(() async {
    await directory.delete(recursive: true);
  });

  /// A header-complete 48 kHz mono PCM16 WAV, as [AudioDuration] reads it.
  Uint8List pcmWav({int dataLength = 48000 * 2 * 2}) {
    const byteRate = 48000 * 2;
    final bytes = Uint8List(44 + dataLength);
    final header = ByteData.sublistView(bytes);
    bytes.setAll(0, 'RIFF'.codeUnits);
    bytes.setAll(8, 'WAVE'.codeUnits);
    header.setUint32(28, byteRate, Endian.little);
    header.setUint32(40, dataLength, Endian.little);
    return bytes;
  }

  test('reads duration from generated PCM WAV metadata', () async {
    final file = File('${directory.path}/1.wav');
    await file.writeAsBytes(pcmWav());

    expect(await AudioDuration.read(file.path), const Duration(seconds: 2));
  });

  test('estimates duration from raw Opus frame count', () async {
    final file = File('${directory.path}/1.opus');
    await file.writeAsBytes(Uint8List(OggOpus.frameSize * 10));

    expect(
      await AudioDuration.read(file.path),
      const Duration(milliseconds: 200),
    );
  });

  test('reads duration from the final Ogg granule', () async {
    final raw = Uint8List(OggOpus.frameSize * 50);
    for (var i = 0; i < raw.length; i += OggOpus.frameSize) {
      raw[i] = 0xbc;
    }
    final file = File('${directory.path}/1.opus');
    await file.writeAsBytes(OggOpus.muxRawFrames(raw));

    expect(await AudioDuration.read(file.path), const Duration(seconds: 1));
  });

  // S4: `.opus.bin` is still device ciphertext. It may accidentally look like
  // a frame stream, Ogg Opus or a WAV, but it must never present a duration:
  // the row is kept only for delete/diagnosis and its time is unknown.
  group('encrypted `.opus.bin`', () {
    test('a frame-aligned ciphertext reports no duration', () async {
      final file = File('${directory.path}/1783917051.opus.bin');
      await file.writeAsBytes(Uint8List(OggOpus.frameSize * 10));

      expect(await AudioDuration.read(file.path), isNull);
    });

    test('an Ogg-looking ciphertext is refused before header sniffing',
        () async {
      final raw = Uint8List(OggOpus.frameSize * 50);
      for (var i = 0; i < raw.length; i += OggOpus.frameSize) {
        raw[i] = 0xbc;
      }
      final bytes = OggOpus.muxRawFrames(raw);
      final file = File('${directory.path}/1783917052.opus.bin');
      await file.writeAsBytes(bytes);

      // The bytes alone would parse as Ogg; only the encrypted name keeps
      // them out of the duration path.
      expect(OggOpus.isOgg(bytes.sublist(0, 4)), isTrue);
      expect(await AudioDuration.read(file.path), isNull);
    });

    test('a WAV-looking, renamed ciphertext reports no duration', () async {
      final file = File('${directory.path}/1783917053_Raw.opus.bin');
      await file.writeAsBytes(pcmWav());

      expect(
        OggOpus.isWav((await file.readAsBytes()).sublist(0, 12)),
        isTrue,
      );
      expect(await AudioDuration.read(file.path), isNull);
    });
  });
}
