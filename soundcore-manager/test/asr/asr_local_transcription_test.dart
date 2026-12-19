// 本地已保存录音的「事后转写」纯流水线（无 controller、无网络、无 UI）。
//
// 覆盖：Pcm16Chunker 的分块/flush 语义、WavPcm16Header 的 44 字节头校验
// （与 audio_duration.dart 的 min 口径一致）、48k→16k 降采样、16k 直通、
// 裸 `.opus` 流式解码（含短尾帧）、`.opus.bin`/OggS 拒绝、`.ogg` 同目录
// `.opus` 回退、取消、上传失败归类、分块文本拼接、文件在转写期间变化、
// 0 帧解码失败。
//
// 所有音频都是合成字节：脚本解码器返回固定长度的 PCM，不依赖 libopus；
// 文件写进 `Directory.systemTemp` 下的临时目录，不碰 AppPaths。

import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/wav_cleanup_fixtures.dart';

/// 48 kHz PCM16 mono WAV with the same fixed 44-byte header the App writes.
Uint8List _wav48k(int pcmBytes) {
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

/// 16 kHz PCM16 mono WAV, produced by the same `buildWav16k` the upload uses.
Uint8List _wav16k(int pcmBytes) => buildWav16k(Uint8List(pcmBytes));

Uint8List _mutateWav(Uint8List source, void Function(ByteData view) mutate) {
  final copy = Uint8List.fromList(source);
  mutate(ByteData.sublistView(copy));
  return copy;
}

int _wavSampleRate(List<int> wav) =>
    ByteData.sublistView(Uint8List.fromList(wav)).getUint32(24, Endian.little);

int _wavDataLength(List<int> wav) =>
    ByteData.sublistView(Uint8List.fromList(wav)).getUint32(40, Endian.little);

/// Scripted [PcmFrameDecoder]: every call returns [framePcmBytes] zero bytes
/// (or null when [returnNull]), and the frame lengths are observable.
class _ScriptedDecoder implements PcmFrameDecoder {
  _ScriptedDecoder({this.returnNull = false});

  final int framePcmBytes = 1920;
  final bool returnNull;
  final List<int> frameLengths = <int>[];
  int calls = 0;
  int decodedCalls = 0;
  bool disposed = false;

  @override
  Uint8List? decodeFrame(Uint8List frame) {
    calls++;
    frameLengths.add(frame.length);
    if (returnNull) return null;
    decodedCalls++;
    return Uint8List(framePcmBytes);
  }

  @override
  void dispose() => disposed = true;
}

class _TempDir {
  _TempDir() {
    dir = Directory.systemTemp.createTempSync('anker_opt06_pipeline_');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
  }

  late final Directory dir;

  String path(String name) => p.join(dir.path, name);

  File write(String name, List<int> bytes) {
    final file = File(path(name))..writeAsBytesSync(bytes, flush: true);
    return file;
  }
}

/// Collects upload WAV bytes; returns [texts] in order (or throws [errors]).
class _Uploads {
  _Uploads({List<String>? texts}) : texts = texts ?? const ['ok'];

  final List<String> texts;
  final List<List<int>> wavs = <List<int>>[];

  Future<String> call(List<int> wavBytes) async {
    final index = wavs.length;
    wavs.add(List<int>.from(wavBytes));
    if (texts.isEmpty) return '';
    return texts[index < texts.length ? index : texts.length - 1];
  }
}

Future<void> _expectFailureMessage(
  Future<Object?> future,
  String message,
) async {
  await expectLater(
    future,
    throwsA(
      isA<LocalTranscriptionFailure>().having(
        (error) => error.message,
        'message',
        message,
      ),
    ),
  );
}

void main() {
  const settings = AsrSettings(chunkSeconds: 1);

  group('Pcm16Chunker', () {
    test('按 chunkSeconds 切整块并保留尾块', () {
      final chunker = Pcm16Chunker(chunkSeconds: 1);
      expect(chunker.chunkBytes, 32000);

      final chunks = chunker.add(Uint8List(80000));
      expect(chunks.length, 2, reason: '80000 = 2 × 32000 + 16000');
      expect(chunks[0].length, 32000);
      expect(chunks[1].length, 32000);
      expect(chunker.bufferedBytes, 16000);

      final tail = chunker.flush();
      expect(tail, isNotNull);
      expect(tail!.length, 16000);
      expect(chunker.bufferedBytes, 0);
      expect(chunker.flush(), isNull, reason: '尾块只交一次');
    });
  });

  group('WavPcm16Header', () {
    test('接受 App 写出的头、拒绝立体声/8-bit/44.1k', () {
      final wav = wavForOpus(opusFrameBytes);
      final parsed = WavPcm16Header.parse(wav, wav.length);
      expect(parsed, isNotNull);
      expect(parsed!.dataOffset, 44);
      expect(parsed.sampleRate, 48000);
      expect(
        parsed.dataLength,
        (opusFrameBytes ~/ opusFrameBytes) * pcmBytesPerOpusFrame,
        reason: '160 B = 1 帧 → 1920 B PCM',
      );
      expect(parsed.dataLength, 1920);

      final stereo = _mutateWav(
        wav,
        (view) => view.setUint16(22, 2, Endian.little),
      );
      expect(WavPcm16Header.parse(stereo, stereo.length), isNull);

      final eightBit = _mutateWav(
        wav,
        (view) => view.setUint16(34, 8, Endian.little),
      );
      expect(WavPcm16Header.parse(eightBit, eightBit.length), isNull);

      final fortyFourOne = _mutateWav(
        wav,
        (view) => view.setUint32(24, 44100, Endian.little),
      );
      expect(WavPcm16Header.parse(fortyFourOne, fortyFourOne.length), isNull);

      // 声明长度大于实际时取 min(declared, fileLength - 44)，与
      // audio_duration.dart 的 _wavDuration 同口径。
      final overDeclared = _mutateWav(
        wav,
        (view) => view.setUint32(40, 99999, Endian.little),
      );
      final clamped = WavPcm16Header.parse(overDeclared, wav.length);
      expect(clamped, isNotNull);
      expect(clamped!.dataLength, 1920);

      // 截断头（不足 44 字节）不是可识别的 WAV。
      expect(WavPcm16Header.parse(wav.sublist(0, 12), wav.length), isNull);
    });
  });

  group('WAV 失败路径', () {
    test('头非法/格式不符/无数据都明确失败且不上传', () async {
      final temp = _TempDir();
      final service = LocalTranscriptionService();

      // ① 12 字节非 RIFF/WAVE。
      final notWav = temp.write('1.wav', Uint8List.fromList('not a wav!!!'.codeUnits));
      final first = _Uploads();
      await _expectFailureMessage(
        service.transcribe(
          path: notWav.path,
          settings: settings,
          upload: first.call,
        ),
        '不是可识别的 WAV 文件',
      );
      expect(first.wavs, isEmpty);

      // ② 44 字节头齐全但 audioFormat=3（float）。
      final floatWav = _mutateWav(
        wavForOpus(opusFrameBytes),
        (view) => view.setUint16(20, 3, Endian.little),
      );
      final second = _Uploads();
      await _expectFailureMessage(
        service.transcribe(
          path: temp.write('2.wav', floatWav).path,
          settings: settings,
          upload: second.call,
        ),
        'WAV 格式不受支持（需要 PCM16 单声道 16 kHz 或 48 kHz）',
      );
      expect(second.wavs, isEmpty);

      // ③ 合法头但 data 长度声明为 0。
      final emptyData = _mutateWav(
        wavForOpus(opusFrameBytes),
        (view) => view.setUint32(40, 0, Endian.little),
      );
      final third = _Uploads();
      await _expectFailureMessage(
        service.transcribe(
          path: temp.write('3.wav', emptyData).path,
          settings: settings,
          upload: third.call,
        ),
        'WAV 没有音频数据',
      );
      expect(third.wavs, isEmpty);
    });
  });

  group('WAV 分块上传', () {
    test('48k WAV 降采样为 16k 并按序上传', () async {
      final temp = _TempDir();
      // 9600 B = 4800 样本；每 3 个样本出 1 个 → 1600 样本 = 3200 B。
      final wav = temp.write('1001.wav', _wav48k(9600));
      final uploads = _Uploads();
      final service = LocalTranscriptionService();

      final text = await service.transcribe(
        path: wav.path,
        settings: settings,
        upload: uploads.call,
      );

      expect(text, 'ok');
      expect(uploads.wavs.length, 1, reason: '3200 B 小于 32000 B 的块');
      final uploaded = uploads.wavs.single;
      expect(uploaded.length, 44 + 3200);
      expect(_wavDataLength(uploaded), 3200);
      expect(_wavSampleRate(uploaded), 16000, reason: '上传必须是 16 kHz WAV');
    });

    test('16k WAV 原样分块不再重采样', () async {
      final temp = _TempDir();
      final payload = Uint8List.fromList(
        List<int>.generate(32000, (i) => (i * 7 + 3) & 0xFF),
      );
      final wav = temp.write('1002.wav', buildWav16k(payload));
      final uploads = _Uploads();
      var factoryCalls = 0;
      final service = LocalTranscriptionService(
        decoderFactory: () {
          factoryCalls++;
          return _ScriptedDecoder();
        },
      );

      await service.transcribe(
        path: wav.path,
        settings: settings,
        upload: uploads.call,
      );

      expect(factoryCalls, 0, reason: '.wav 分支不得创建 Opus 解码器');
      expect(uploads.wavs.length, 1);
      expect(uploads.wavs.single.sublist(44), payload);
    });
  });

  group('裸 .opus 流式解码', () {
    test('按 160 B 帧流式解码，尾块按短帧解码', () async {
      final temp = _TempDir();
      // 3 个整帧 + 5 B 尾块。
      final file = temp.write(
        '1003.opus',
        Uint8List(3 * opusFrameBytes + 5),
      );

      final readerDecoder = _ScriptedDecoder();
      final reader = await LocalPcm16Reader.open(
        file.path,
        decoderFactory: () => readerDecoder,
      );
      final pcm = BytesBuilder(copy: false);
      while (true) {
        final chunk = await reader.read();
        if (chunk == null) break;
        pcm.add(chunk);
      }
      await reader.close();

      expect(readerDecoder.calls, 4);
      expect(readerDecoder.frameLengths, [160, 160, 160, 5]);
      expect(reader.decodedFrames, 4);
      expect(reader.tailBytes, 5);
      expect(pcm.length, 4 * 1920, reason: '脚本解码器每帧 1920 B × 4');
      expect(reader.sampleRate, 48000);
      expect(reader.fraction, closeTo(1.0, 1e-9));

      final serviceDecoder = _ScriptedDecoder();
      final uploads = _Uploads();
      await LocalTranscriptionService(
        decoderFactory: () => serviceDecoder,
      ).transcribe(
        path: file.path,
        settings: settings,
        upload: uploads.call,
      );

      expect(serviceDecoder.calls, 4);
      expect(uploads.wavs.length, 1);
      expect(
        _wavDataLength(uploads.wavs.single),
        2560,
        reason: '4 × 1920 B 48k → 4 × 640 B 16k',
      );
      expect(uploads.wavs.single.length, 44 + 2560);
    });

    test('2 帧 .opus 的上传 PCM 为 1280 B', () async {
      final temp = _TempDir();
      final file = temp.write('1004.opus', Uint8List(2 * opusFrameBytes));
      final decoder = _ScriptedDecoder();
      final uploads = _Uploads();

      await LocalTranscriptionService(
        decoderFactory: () => decoder,
      ).transcribe(
        path: file.path,
        settings: settings,
        upload: uploads.call,
      );

      expect(decoder.calls, 2);
      expect(decoder.decodedCalls, 2);
      expect(decoder.decodedCalls * 1920, 3840, reason: '48k 解码 2 × 1920 B');
      expect(uploads.wavs.length, 1);
      expect(_wavDataLength(uploads.wavs.single), 1280);
      expect(uploads.wavs.single.length, 44 + 1280);
    });
  });

  group('输入拒绝', () {
    test('.opus.bin 在任何读取前被拒绝', () async {
      final temp = _TempDir();
      // 文件甚至不必存在：拒绝发生在任何文件访问之前。
      final path = temp.path('1005.opus.bin');
      final uploads = _Uploads();

      await _expectFailureMessage(
        LocalTranscriptionService().transcribe(
          path: path,
          settings: settings,
          upload: uploads.call,
        ),
        '加密未解密，无法转写',
      );
      expect(uploads.wavs, isEmpty);
    });

    test('OggS 开头的 .opus 被拒绝', () async {
      final temp = _TempDir();
      final bytes = Uint8List(12)
        ..setRange(0, 4, 'OggS'.codeUnits)
        ..[4] = 0
        ..[5] = 2;
      final file = temp.write('1006.opus', bytes);
      final uploads = _Uploads();

      await _expectFailureMessage(
        LocalTranscriptionService().transcribe(
          path: file.path,
          settings: settings,
          upload: uploads.call,
        ),
        '需要原始 Opus 帧',
      );
      expect(uploads.wavs, isEmpty);
    });

    test('.ogg 回退到同目录 .opus；缺失时明确失败', () async {
      final temp = _TempDir();
      temp.write('1007.ogg', Uint8List(64));
      final opus = temp.write('1007.opus', Uint8List(2 * opusFrameBytes));
      final decoder = _ScriptedDecoder();
      final uploads = _Uploads();
      final service = LocalTranscriptionService(decoderFactory: () => decoder);

      await service.transcribe(
        path: temp.path('1007.ogg'),
        settings: settings,
        upload: uploads.call,
      );
      expect(decoder.calls, 2);
      expect(uploads.wavs, hasLength(1), reason: '.ogg 读取的是同目录 .opus');

      opus.deleteSync();
      final second = _Uploads();
      await _expectFailureMessage(
        service.transcribe(
          path: temp.path('1007.ogg'),
          settings: settings,
          upload: second.call,
        ),
        '缺少原始 .opus（.ogg 只是播放副本）',
      );
      expect(second.wavs, isEmpty);
    });
  });

  group('取消与失败', () {
    test('取消后不再上传后续分块且不返回部分文本', () async {
      final temp = _TempDir();
      // 38400 B = 32000 满块 + 6400 尾块 → 2 个上传点。
      final file = temp.write('1008.wav', _wav16k(38400));
      final uploads = _Uploads(texts: const ['第一块']);
      var cancelled = false;

      await expectLater(
        LocalTranscriptionService().transcribe(
          path: file.path,
          settings: settings,
          upload: uploads.call,
          onProgress: (uploaded, fraction) {
            if (uploaded == 1) cancelled = true;
          },
          isCancelled: () => cancelled,
        ),
        throwsA(isA<LocalTranscriptionCancelled>()),
      );
      expect(uploads.wavs.length, 1);
    });

    test('上传失败归类为 LocalTranscriptionFailure 且不返回部分文本', () async {
      final temp = _TempDir();
      final file = temp.write('1009.wav', _wav16k(32000));

      final failures =
          <({AsrTransportException error, int attempts})>[
            (
              error: const AsrTransportException(
                AsrTransportFailure.auth,
                'bad key',
                statusCode: 401,
              ),
              attempts: 1,
            ),
            (
              error: const AsrTransportException(
                AsrTransportFailure.http,
                'http 500',
                statusCode: 500,
              ),
              attempts: 3,
            ),
            (
              error: const AsrTransportException(
                AsrTransportFailure.timeout,
                'ASR 批量请求超时',
              ),
              attempts: 3,
            ),
          ];
      for (final failure in failures) {
        var uploads = 0;
        await _expectFailureMessage(
          LocalTranscriptionService().transcribe(
            path: file.path,
            settings: settings,
            upload: (_) async {
              uploads++;
              throw failure.error;
            },
          ),
          failure.error.message,
        );
        expect(
          uploads,
          failure.attempts,
          reason: '${failure.error.kind}/${failure.error.statusCode} retry count',
        );
      }
    });

    test('文件在转写期间被替换/追加时失败', () async {
      final temp = _TempDir();
      // 40000 B：第一次 read 给 32768 B（含一个 32000 B 满块），第一次上传
      // 期间追加 200 B；尾块上传前按上传块做 stat 复检必须发现 size 变化。
      final file = temp.write('1010.wav', _wav16k(40000));
      final uploads = _Uploads();
      var firstUpload = true;

      await _expectFailureMessage(
        LocalTranscriptionService().transcribe(
          path: file.path,
          settings: settings,
          upload: (wav) async {
            final text = await uploads.call(wav);
            if (firstUpload) {
              firstUpload = false;
              file.writeAsBytesSync(
                Uint8List(200),
                mode: FileMode.append,
                flush: true,
              );
            }
            return text;
          },
        ),
        '文件在转写期间发生变化',
      );
      expect(uploads.wavs.length, 1);
    });

    test('0 帧解码成功报 Opus 解码失败，进度 fraction 不超过 1', () async {
      final temp = _TempDir();
      final file = temp.write('1011.opus', Uint8List(2 * opusFrameBytes));
      final uploads = _Uploads();
      final fractions = <double>[];

      // Reader 层能直接观察 fraction：2 帧全部解码失败后读取耗尽。
      final reader = await LocalPcm16Reader.open(
        file.path,
        decoderFactory: () => _ScriptedDecoder(returnNull: true),
      );
      await expectLater(
        reader.read(),
        throwsA(
          isA<LocalTranscriptionFailure>().having(
            (error) => error.message,
            'message',
            'Opus 解码失败',
          ),
        ),
      );
      expect(reader.decodedFrames, 0);
      expect(reader.fraction, inInclusiveRange(0, 1));
      await reader.close();

      await _expectFailureMessage(
        LocalTranscriptionService(
          decoderFactory: () => _ScriptedDecoder(returnNull: true),
        ).transcribe(
          path: file.path,
          settings: settings,
          upload: uploads.call,
          onProgress: (_, fraction) => fractions.add(fraction),
        ),
        'Opus 解码失败',
      );
      expect(uploads.wavs, isEmpty);
      expect(fractions, isEmpty, reason: '没有任何成功分块就没有进度点');
    });
  });

  group('扩展名大小写', () {
    test('.WAV 可读取并转写', () async {
      final temp = _TempDir();
      final payload = Uint8List.fromList(
        List<int>.generate(3200, (i) => (i * 5 + 1) & 0xFF),
      );
      final file = temp.write('2001.WAV', buildWav16k(payload));
      final uploads = _Uploads();

      final reader = await LocalPcm16Reader.open(file.path);
      expect(reader.sampleRate, 16000);
      await reader.close();

      final text = await LocalTranscriptionService().transcribe(
        path: file.path,
        settings: settings,
        upload: uploads.call,
      );
      expect(text, 'ok');
      expect(uploads.wavs, hasLength(1));
      expect(uploads.wavs.single.sublist(44), payload);
    });

    test('.OPUS 可流式解码且 .OPUS.BIN 被拒绝', () async {
      final temp = _TempDir();
      final file = temp.write('2002.OPUS', Uint8List(2 * opusFrameBytes));
      final decoder = _ScriptedDecoder();
      final uploads = _Uploads();

      await LocalTranscriptionService(decoderFactory: () => decoder).transcribe(
        path: file.path,
        settings: settings,
        upload: uploads.call,
      );
      expect(decoder.calls, 2);
      expect(uploads.wavs, hasLength(1));

      final rejected = _Uploads();
      await _expectFailureMessage(
        LocalTranscriptionService().transcribe(
          path: temp.path('2003.OPUS.BIN'),
          settings: settings,
          upload: rejected.call,
        ),
        '加密未解密，无法转写',
      );
      expect(rejected.wavs, isEmpty);

      await _expectFailureMessage(
        LocalTranscriptionService().transcribe(
          path: temp.path('2004.Opus.Bin'),
          settings: settings,
          upload: rejected.call,
        ),
        '加密未解密，无法转写',
      );
      expect(rejected.wavs, isEmpty);
    });

    test('.Ogg 兄弟 .opus 查找大小写不敏感', () async {
      final temp = _TempDir();
      temp.write('2005.Ogg', Uint8List(64));
      temp.write('2005.opus', Uint8List(2 * opusFrameBytes));
      final lowerDecoder = _ScriptedDecoder();
      final lowerUploads = _Uploads();
      await LocalTranscriptionService(
        decoderFactory: () => lowerDecoder,
      ).transcribe(
        path: temp.path('2005.Ogg'),
        settings: settings,
        upload: lowerUploads.call,
      );
      expect(lowerDecoder.calls, 2);
      expect(lowerUploads.wavs, hasLength(1));

      temp.write('2006.ogg', Uint8List(64));
      temp.write('2006.OPUS', Uint8List(2 * opusFrameBytes));
      final upperDecoder = _ScriptedDecoder();
      final upperUploads = _Uploads();
      await LocalTranscriptionService(
        decoderFactory: () => upperDecoder,
      ).transcribe(
        path: temp.path('2006.ogg'),
        settings: settings,
        upload: upperUploads.call,
      );
      expect(upperDecoder.calls, 2);
      expect(upperUploads.wavs, hasLength(1));

      temp.write('2007.Ogg', Uint8List(64));
      await _expectFailureMessage(
        LocalTranscriptionService().transcribe(
          path: temp.path('2007.Ogg'),
          settings: settings,
          upload: _Uploads().call,
        ),
        '缺少原始 .opus（.ogg 只是播放副本）',
      );
    });
  });

  group('文本拼接', () {
    test('分块文本按 joinAsrText 拼接', () async {
      final temp = _TempDir();
      final file = temp.write('1012.wav', _wav16k(40000));

      Future<String> run(List<String> texts) => LocalTranscriptionService()
          .transcribe(
            path: file.path,
            settings: settings,
            upload: _Uploads(texts: texts).call,
          );

      expect(await run(['abc', 'def']), 'abc def');
      expect(await run(['你好', '世界']), '你好世界');
    });
  });
}
