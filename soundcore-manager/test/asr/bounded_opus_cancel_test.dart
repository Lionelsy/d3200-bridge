// Bounded-run cancellation while counting Opus frames.
//
// The bounded path counts decoded Opus bytes with LocalPcm16File.pcm16Bytes()
// before any provider work starts. That pass must honour cancellation like the
// legacy whole-file decode loop instead of decoding to EOF after the user
// cancelled. The whole-file case is kept as a negative control: it already
// stops promptly.
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_pcm_source.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const int _frameCount = 6000;
const int _cancelAtFrame = 200;
const int _pcmPerFrame = 1920;

/// Scripted Opus frame decoder: the host test runner has no Opus codec.
/// Counts decode calls and flips the cancel flag once [_cancelAtFrame] frames
/// have been decoded.
class _CancelProbeDecoder implements PcmFrameDecoder {
  _CancelProbeDecoder(this.onFrame);

  final void Function(int calls) onFrame;
  int calls = 0;

  @override
  Uint8List? decodeFrame(Uint8List frame) {
    calls++;
    onFrame(calls);
    return Uint8List(_pcmPerFrame);
  }

  @override
  void dispose() {}
}

Future<String> _writeRawOpusFrames(Directory dir, int frames) async {
  final path = p.join(dir.path, 'bounded_cancel.opus');
  final raf = await File(path).open(mode: FileMode.write);
  try {
    final frame = Uint8List(160);
    for (var i = 0; i < frame.length; i++) {
      frame[i] = (i * 7 + 1) & 0xff;
    }
    for (var i = 0; i < frames; i++) {
      await raf.writeFrom(frame);
    }
  } finally {
    await raf.close();
  }
  return path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('cancel during the bounded Opus counting pass stops decoding early', () async {
    final dir = await Directory.systemTemp.createTemp('anker_opus_cancel_a_');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final path = await _writeRawOpusFrames(dir, _frameCount);
    var cancelFlag = false;
    final decoder = _CancelProbeDecoder((calls) {
      if (!cancelFlag && calls >= _cancelAtFrame) cancelFlag = true;
    });
    final service = LocalTranscriptionService(decoderFactory: () => decoder);
    Object? caught;
    try {
      await service.transcribeBounded(
        path: path,
        run: (LocalPcm16File file, AsrLocalPcmCallbacks callbacks) async {
          await file.pcm16Bytes();
          if (callbacks.isCancelled()) {
            throw const AsrRequestCancelledException();
          }
          return 'unused';
        },
        isCancelled: () => cancelFlag,
      );
    } catch (error) {
      caught = error;
    }

    expect(caught, isA<LocalTranscriptionCancelled>());
    expect(decoder.calls, greaterThan(0));
    expect(
      decoder.calls,
      lessThan(_frameCount),
      reason: 'cancellation during the counting pass must stop before EOF',
    );
  });

  test('cancel during the legacy whole-file Opus decode stops early', () async {
    final dir = await Directory.systemTemp.createTemp('anker_opus_cancel_b_');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    final path = await _writeRawOpusFrames(dir, _frameCount);
    var cancelFlag = false;
    final decoder = _CancelProbeDecoder((calls) {
      if (!cancelFlag && calls >= _cancelAtFrame) cancelFlag = true;
    });
    final service = LocalTranscriptionService(decoderFactory: () => decoder);
    Object? caught;
    try {
      await service.transcribeWholeFile(
        path: path,
        run: (
          Uint8List pcm16k, {
          required void Function(double fraction) onProgress,
          required bool Function() isCancelled,
          required Future<void> Function() verifyUnchanged,
          required void Function(String noticeKey) onNotice,
        }) async => 'unused',
        isCancelled: () => cancelFlag,
      );
    } catch (error) {
      caught = error;
    }

    expect(caught, isA<LocalTranscriptionCancelled>());
    expect(decoder.calls, lessThan(_frameCount));
  });
}
