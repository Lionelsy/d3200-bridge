// Format pre-checks, derived partial paths, frame splitting and failure
// cleanup for OpusWave.convertRawFile. Synthetic frames use 0xFF bytes, which
// libopus rejects as malformed packets, so the failure cases do not depend on
// whether the host test runner has libopus loaded. A scripted decoder covers
// successful complete frames followed by a failing short tail without libopus.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_pcm_decoder.dart';
import 'package:anker_recorder/audio/opus_wave.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('anker_opus_wave_hardening_');
  });

  tearDown(() async {
    OpusWave.debugConvertGate = null;
    OpusWave.debugDecoderFactory = null;
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  });

  test('.opus.bin is rejected immediately even while the debug gate is held', () async {
    final gate = Completer<void>();
    OpusWave.debugConvertGate = gate.future;
    addTearDown(() {
      OpusWave.debugConvertGate = null;
      if (!gate.isCompleted) gate.complete();
    });
    final bin = File(p.join(dir.path, 'locked.opus.bin'))
      ..writeAsBytesSync(<int>[1, 2, 3, 4]);
    final wav = File(p.join(dir.path, 'locked.opus.bin.wav'));
    final partial = File('${wav.path}.part');

    await expectLater(
      OpusWave.convertRawFile(bin.path).timeout(const Duration(seconds: 1)),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          '加密的原始文件无法转换',
        ),
      ),
    );

    expect(gate.isCompleted, isFalse, reason: 'gate must not be awaited first');
    expect(wav.existsSync(), isFalse);
    expect(partial.existsSync(), isFalse);
    expect(
      dir.listSync().map((e) => p.basename(e.path)).toList(),
      <String>['locked.opus.bin'],
    );
  });

  test('.wav returns the original path without touching the gate or creating a partial', () async {
    final gate = Completer<void>();
    OpusWave.debugConvertGate = gate.future;
    addTearDown(() {
      OpusWave.debugConvertGate = null;
      if (!gate.isCompleted) gate.complete();
    });
    final wav = File(p.join(dir.path, 'already.wav'))
      ..writeAsBytesSync(<int>[0x52, 0x49, 0x46, 0x46]);

    final result = await OpusWave.convertRawFile(
      wav.path,
    ).timeout(const Duration(seconds: 1));

    expect(result, wav.path);
    expect(gate.isCompleted, isFalse, reason: '.wav must bypass the gate');
    expect(File('${wav.path}.part').existsSync(), isFalse);
    expect(File('${wav.path}.wav').existsSync(), isFalse);
    expect(
      dir.listSync().map((e) => p.basename(e.path)).toList(),
      <String>['already.wav'],
    );
  });

  test('missing source fails with a clear StateError and leaves no partial', () async {
    final missing = p.join(dir.path, 'missing.opus');

    await expectLater(
      OpusWave.convertRawFile(missing),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          '文件不存在：$missing',
        ),
      ),
    );
    expect(
      dir.listSync().map((e) => p.basename(e.path)).toList(),
      isEmpty,
    );
  });

  test('a non-.opus extension derives \$path.wav.part, cleans it and keeps the old wav', () async {
    final source = File(p.join(dir.path, 'voice.pcm'))
      ..writeAsBytesSync(_undecodableBytes(200));
    final derivedWav = File('${source.path}.wav');
    final previous = <int>[9, 8, 7, 6, 5];
    derivedWav.writeAsBytesSync(previous);
    final partial = File('${derivedWav.path}.part');

    await expectLater(
      OpusWave.convertRawFile(source.path),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', 'Opus 解码失败'),
      ),
    );

    expect(derivedWav.existsSync(), isTrue);
    expect(derivedWav.readAsBytesSync(), previous);
    expect(partial.existsSync(), isFalse);
    expect(
      dir.listSync().map((e) => p.basename(e.path)).toList()..sort(),
      <String>['voice.pcm', 'voice.pcm.wav'],
    );
  });

  test('multi-frame plus short-tail opus input fails cleanly and keeps the old wav', () async {
    final raw = _undecodableBytes(_opusFrameSize * 2 + 37);
    final source = File(p.join(dir.path, 'multi.opus'))
      ..writeAsBytesSync(raw);
    final wav = File(p.join(dir.path, 'multi.wav'));
    final previous = <int>[1, 3, 5, 7, 9];
    wav.writeAsBytesSync(previous);
    final partial = File('${wav.path}.part');

    await expectLater(
      OpusWave.convertRawFile(source.path),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', 'Opus 解码失败'),
      ),
    );

    expect(wav.existsSync(), isTrue);
    expect(wav.readAsBytesSync(), previous);
    expect(partial.existsSync(), isFalse);
    expect(
      dir.listSync().map((e) => p.basename(e.path)).toList()..sort(),
      <String>['multi.opus', 'multi.wav'],
    );
  });

  test('complete frames decode while a failing short tail is ignored', () async {
    final firstFrame = Uint8List(_opusFrameSize)
      ..fillRange(0, _opusFrameSize, 0x11);
    final secondFrame = Uint8List(_opusFrameSize)
      ..fillRange(0, _opusFrameSize, 0x22);
    final shortTail = Uint8List(37)..fillRange(0, 37, 0x33);
    final raw = Uint8List(_opusFrameSize * 2 + 37)
      ..setRange(0, _opusFrameSize, firstFrame)
      ..setRange(_opusFrameSize, _opusFrameSize * 2, secondFrame)
      ..setRange(_opusFrameSize * 2, _opusFrameSize * 2 + 37, shortTail);
    final source = File(p.join(dir.path, 'tail.opus'))
      ..writeAsBytesSync(raw);
    final wav = File(p.join(dir.path, 'tail.wav'));
    final previous = <int>[2, 4, 6, 8];
    wav.writeAsBytesSync(previous);
    final partial = File('${wav.path}.part');

    final firstPcm = Uint8List(1920)..fillRange(0, 1920, 0x41);
    final secondPcm = Uint8List(1920)..fillRange(0, 1920, 0x42);
    final decoder = _ScriptedDecoder(<int, Uint8List?>{
      0x11: firstPcm,
      0x22: secondPcm,
      0x33: null,
    });
    OpusWave.debugDecoderFactory = () => decoder;
    addTearDown(() => OpusWave.debugDecoderFactory = null);

    final result = await OpusWave.convertRawFile(source.path);

    expect(result, wav.path);
    expect(
      decoder.seen.map((frame) => frame.length).toList(),
      <int>[_opusFrameSize, _opusFrameSize, 37],
    );
    expect(decoder.seen[0], firstFrame);
    expect(decoder.seen[1], secondFrame);
    expect(decoder.seen[2], shortTail);
    expect(decoder.disposed, isTrue);

    final expectedPcm = Uint8List.fromList(<int>[...firstPcm, ...secondPcm]);
    expect(wav.existsSync(), isTrue);
    expect(wav.readAsBytesSync(), _riffWav(expectedPcm));
    expect(wav.readAsBytesSync(), isNot(previous));
    expect(partial.existsSync(), isFalse);
    expect(
      dir.listSync().map((e) => p.basename(e.path)).toList()..sort(),
      <String>['tail.opus', 'tail.wav'],
    );
  });

  test('a debug gate future error propagates directly without file residue', () async {
    final source = File(p.join(dir.path, 'gated.opus'))
      ..writeAsBytesSync(_undecodableBytes(160));
    final wav = File(p.join(dir.path, 'gated.wav'));
    final previous = <int>[0xAA, 0xBB];
    wav.writeAsBytesSync(previous);
    final gate = Completer<void>();
    OpusWave.debugConvertGate = gate.future;
    addTearDown(() {
      OpusWave.debugConvertGate = null;
      if (!gate.isCompleted) gate.complete();
    });

    final future = OpusWave.convertRawFile(source.path);
    gate.completeError(StateError('gate failed'));

    await expectLater(
      future,
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', 'gate failed'),
      ),
    );
    expect(wav.readAsBytesSync(), previous);
    expect(File('${wav.path}.part').existsSync(), isFalse);
    expect(
      dir.listSync().map((e) => p.basename(e.path)).toList()..sort(),
      <String>['gated.opus', 'gated.wav'],
    );
  });
}

/// Raw Opus frame width used by the synthetic inputs above.
const int _opusFrameSize = 160;

/// Synthetic malformed Opus frames: libopus rejects an all-0xFF packet with
/// `OPUS_INVALID_PACKET`, so these frames fail deterministically whether or
/// not the host test runner has libopus loaded.
Uint8List _undecodableBytes(int length) =>
    Uint8List(length)..fillRange(0, length, 0xFF);

/// Builds the PCM16 mono 48 kHz WAV that [OpusWave] writes for `pcm`.
Uint8List _riffWav(Uint8List pcm) {
  const sampleRate = 48000;
  const channels = 1;
  const bitsPerSample = 16;
  final byteRate = sampleRate * channels * bitsPerSample ~/ 8;
  final blockAlign = channels * bitsPerSample ~/ 8;
  final header = ByteData(44);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      header.setUint8(offset + i, value.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  header.setUint32(4, 36 + pcm.length, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little);
  header.setUint16(22, channels, Endian.little);
  header.setUint32(24, sampleRate, Endian.little);
  header.setUint32(28, byteRate, Endian.little);
  header.setUint16(32, blockAlign, Endian.little);
  header.setUint16(34, bitsPerSample, Endian.little);
  ascii(36, 'data');
  header.setUint32(40, pcm.length, Endian.little);
  return (BytesBuilder(copy: false)
        ..add(header.buffer.asUint8List())
        ..add(pcm))
      .toBytes();
}

/// Decoder keyed by the first byte of each raw frame; `null` means the frame
/// fails to decode.
class _ScriptedDecoder extends OpusPcmDecoder {
  _ScriptedDecoder(this.replies) : super(outputSampleRate: 48000);

  final Map<int, Uint8List?> replies;
  final List<Uint8List> seen = <Uint8List>[];
  bool disposed = false;

  @override
  Uint8List? decodeFrame(Uint8List rawFrame) {
    seen.add(Uint8List.fromList(rawFrame));
    final reply = replies[rawFrame.first];
    return reply == null ? null : Uint8List.fromList(reply);
  }

  @override
  void dispose() {
    disposed = true;
    super.dispose();
  }
}
