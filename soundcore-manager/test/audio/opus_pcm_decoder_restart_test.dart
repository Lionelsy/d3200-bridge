// Native-decoder lifecycle for `OpusPcmDecoder`.
//
// The host test runner has no libopus (`OpusDecoder.create` and `getVersion`
// throw there), so every case injects a fake native decoder through the
// `decoderFactory` seam:
//   * starting through the factory succeeds on the host and passes the
//     configured sample rate and channel count;
//   * a successful decode keeps the native instance;
//   * a decode that throws or returns null/empty PCM drops the native
//     instance, counts a failure restart, and the next frame creates a new
//     instance;
//   * an empty trimmed packet returns null without dropping or counting;
//   * a creation failure latches `initFailed` without a failure restart;
//   * `reset()` disposes, clears the latch, zeroes the frame counters and
//     increments `resetCount`;
//   * `failureRestarts` / `resetCount` are monotonic across reset and dispose.
//
// No real audio, native library or filesystem is touched.

import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_pcm_decoder.dart';
import 'package:flutter_opus/flutter_opus.dart';
import 'package:flutter_test/flutter_test.dart';

enum _DecodeMode { ok, nullPcm, emptyPcm, throwError }

class _DecoderLog {
  _DecodeMode mode = _DecodeMode.ok;
  bool returnNull = false;
  bool factoryThrows = false;
  final List<_FakeNativeDecoder> instances = <_FakeNativeDecoder>[];
  final List<({int sampleRate, int channels})> factoryCalls =
      <({int sampleRate, int channels})>[];
}

/// Fake native `OpusDecoder` created by the injected decoder factory.
class _FakeNativeDecoder implements OpusDecoder {
  _FakeNativeDecoder(
    this.log, {
    required this.sampleRate,
    required this.channels,
    required this.mode,
  }) {
    log.instances.add(this);
  }

  final _DecoderLog log;
  final _DecodeMode mode;

  @override
  final int sampleRate;

  @override
  final int channels;

  bool _disposed = false;
  int decodeCalls = 0;
  final List<Uint8List> packets = <Uint8List>[];

  @override
  bool get isDisposed => _disposed;

  @override
  Uint8List? decode(Uint8List opusData, int frameSize) {
    if (_disposed) {
      throw StateError('decode called on a disposed native decoder');
    }
    decodeCalls++;
    packets.add(Uint8List.fromList(opusData));
    switch (mode) {
      case _DecodeMode.ok:
        return _constantPcm(0x1020);
      case _DecodeMode.nullPcm:
        return null;
      case _DecodeMode.emptyPcm:
        return Uint8List(0);
      case _DecodeMode.throwError:
        throw StateError('synthetic decode failure');
    }
  }

  @override
  void dispose() {
    _disposed = true;
  }
}

const int _frameSamples = 960; // 20 ms at 48 kHz mono

Uint8List _constantPcm(int sample) {
  final data = ByteData(_frameSamples * 2);
  for (var i = 0; i < _frameSamples; i++) {
    data.setInt16(i * 2, sample, Endian.little);
  }
  return data.buffer.asUint8List();
}

/// A non-empty Opus-looking packet (first byte is the CELT TOC 0xbc).
Uint8List _packet() => Uint8List.fromList(const <int>[0xbc, 0x11]);

OpusPcmDecoder _decoder(
  _DecoderLog log, {
  int outputSampleRate = 48000,
  int channels = 1,
}) => OpusPcmDecoder(
  outputSampleRate: outputSampleRate,
  channels: channels,
  decoderFactory: ({required int sampleRate, required int channels}) {
    log.factoryCalls.add((sampleRate: sampleRate, channels: channels));
    if (log.factoryThrows) {
      throw StateError('synthetic creation failure');
    }
    if (log.returnNull) return null;
    return _FakeNativeDecoder(
      log,
      sampleRate: sampleRate,
      channels: channels,
      mode: log.mode,
    );
  },
);

void main() {
  test('a decoder built with a decoder factory starts on the host', () {
    final log = _DecoderLog();
    final decoder = _decoder(log);

    expect(decoder.ensureStarted(), isTrue);
    expect(decoder.isReady, isTrue);
    expect(decoder.initFailed, isFalse);
    expect(log.factoryCalls, hasLength(1));
    expect(log.factoryCalls.single.sampleRate, 48000);
    expect(log.factoryCalls.single.channels, 1);
    expect(log.instances, hasLength(1));
    expect(log.instances.single.isDisposed, isFalse);
    expect(decoder.failureRestarts, 0);
    expect(decoder.resetCount, 0);
  });

  test('the factory receives the configured sample rate and channel count', () {
    final log = _DecoderLog();
    final decoder = _decoder(log, outputSampleRate: 16000, channels: 2);

    expect(decoder.ensureStarted(), isTrue);
    expect(log.factoryCalls, hasLength(1));
    expect(log.factoryCalls.single.sampleRate, 16000);
    expect(log.factoryCalls.single.channels, 2);
    expect(decoder.samplesPerFrame, 320);
  });

  test('a successful decode keeps the native decoder instance', () {
    final log = _DecoderLog();
    final decoder = _decoder(log);

    final first = decoder.decodeFrame(_packet());
    final second = decoder.decodeFrame(_packet());

    expect(first, isNotNull);
    expect(second, isNotNull);
    expect(first, orderedEquals(_constantPcm(0x1020)));
    expect(second, orderedEquals(_constantPcm(0x1020)));
    expect(log.factoryCalls, hasLength(1));
    expect(log.instances, hasLength(1));
    final native = log.instances.single;
    expect(native.isDisposed, isFalse);
    expect(native.decodeCalls, 2);
    expect(decoder.isReady, isTrue);
    expect(decoder.framesDecoded, 2);
    expect(decoder.framesFailed, 0);
    expect(decoder.failureRestarts, 0);
    expect(decoder.resetCount, 0);
  });

  test('a decode that throws drops the native decoder and restarts on a new instance', () {
    final log = _DecoderLog()..mode = _DecodeMode.throwError;
    final decoder = _decoder(log);

    expect(decoder.decodeFrame(_packet()), isNull);

    expect(log.instances, hasLength(1));
    final first = log.instances.single;
    expect(first.decodeCalls, 1);
    expect(first.isDisposed, isTrue);
    expect(decoder.isReady, isFalse);
    expect(decoder.initFailed, isFalse);
    expect(decoder.framesDecoded, 0);
    expect(decoder.framesFailed, 1);
    expect(decoder.failureRestarts, 1);

    log.mode = _DecodeMode.ok;
    final restarted = decoder.decodeFrame(_packet());

    expect(restarted, orderedEquals(_constantPcm(0x1020)));
    expect(log.factoryCalls, hasLength(2));
    expect(log.instances, hasLength(2));
    final second = log.instances[1];
    expect(second.decodeCalls, 1);
    expect(second.isDisposed, isFalse);
    expect(decoder.isReady, isTrue);
    expect(decoder.initFailed, isFalse);
    expect(decoder.framesDecoded, 1);
    expect(decoder.framesFailed, 1);
    expect(decoder.failureRestarts, 1);
  });

  test('a decode that returns null PCM drops the native decoder and restarts on a new instance', () {
    final log = _DecoderLog()..mode = _DecodeMode.nullPcm;
    final decoder = _decoder(log);

    expect(decoder.decodeFrame(_packet()), isNull);

    final first = log.instances.single;
    expect(first.decodeCalls, 1);
    expect(first.isDisposed, isTrue);
    expect(decoder.isReady, isFalse);
    expect(decoder.initFailed, isFalse);
    expect(decoder.framesFailed, 1);
    expect(decoder.failureRestarts, 1);

    log.mode = _DecodeMode.ok;
    final restarted = decoder.decodeFrame(_packet());

    expect(restarted, isNotNull);
    expect(log.factoryCalls, hasLength(2));
    expect(log.instances, hasLength(2));
    final second = log.instances[1];
    expect(second.decodeCalls, 1);
    expect(second.isDisposed, isFalse);
    expect(decoder.framesDecoded, 1);
    expect(decoder.framesFailed, 1);
    expect(decoder.failureRestarts, 1);
  });

  test('a decode that returns empty PCM drops the native decoder and restarts on a new instance', () {
    final log = _DecoderLog()..mode = _DecodeMode.emptyPcm;
    final decoder = _decoder(log);

    expect(decoder.decodeFrame(_packet()), isNull);

    final first = log.instances.single;
    expect(first.decodeCalls, 1);
    expect(first.isDisposed, isTrue);
    expect(decoder.isReady, isFalse);
    expect(decoder.initFailed, isFalse);
    expect(decoder.framesFailed, 1);
    expect(decoder.failureRestarts, 1);

    log.mode = _DecodeMode.ok;
    final restarted = decoder.decodeFrame(_packet());

    expect(restarted, isNotNull);
    expect(log.factoryCalls, hasLength(2));
    expect(log.instances, hasLength(2));
    final second = log.instances[1];
    expect(second.decodeCalls, 1);
    expect(second.isDisposed, isFalse);
    expect(decoder.framesDecoded, 1);
    expect(decoder.framesFailed, 1);
    expect(decoder.failureRestarts, 1);
  });

  test('an empty trimmed packet returns null without dropping the decoder or counting a failure', () {
    final log = _DecoderLog();
    final decoder = _decoder(log);
    expect(decoder.ensureStarted(), isTrue);

    expect(decoder.decodeFrame(Uint8List(0)), isNull);

    final native = log.instances.single;
    expect(native.decodeCalls, 0);
    expect(native.isDisposed, isFalse);
    expect(decoder.isReady, isTrue);
    expect(decoder.framesDecoded, 0);
    expect(decoder.framesFailed, 0);
    expect(decoder.failureRestarts, 0);

    // A real packet still decodes on the same, never-replaced instance.
    expect(decoder.decodeFrame(_packet()), isNotNull);
    expect(native.decodeCalls, 1);
    expect(log.instances, hasLength(1));
    expect(decoder.framesDecoded, 1);
  });

  test(
    'a factory that returns null latches initFailed without a failure restart',
    () {
      final log = _DecoderLog()..returnNull = true;
      final decoder = _decoder(log);

      expect(decoder.ensureStarted(), isFalse);
      expect(decoder.isReady, isFalse);
      expect(decoder.initFailed, isTrue);
      expect(decoder.failureRestarts, 0);
      expect(decoder.resetCount, 0);
      expect(decoder.framesDecoded, 0);
      expect(decoder.framesFailed, 0);
      expect(log.instances, isEmpty);

      expect(decoder.decodeFrame(_packet()), isNull);
      expect(decoder.framesFailed, 0);
      expect(decoder.failureRestarts, 0);
      // The latch keeps later starts from retrying creation.
      expect(decoder.ensureStarted(), isFalse);
      expect(
        log.factoryCalls,
        hasLength(1),
        reason: 'the latched creation failure is not retried before reset()',
      );
    },
  );

  test(
    'a factory that throws latches initFailed without a failure restart',
    () {
      final log = _DecoderLog()..factoryThrows = true;
      final decoder = _decoder(log);

      expect(decoder.ensureStarted(), isFalse);
      expect(decoder.isReady, isFalse);
      expect(decoder.initFailed, isTrue);
      expect(decoder.failureRestarts, 0);
      expect(decoder.resetCount, 0);
      expect(log.instances, isEmpty);

      expect(decoder.decodeFrame(_packet()), isNull);
      expect(decoder.framesFailed, 0);
      expect(decoder.failureRestarts, 0);
      expect(decoder.ensureStarted(), isFalse);
      expect(log.factoryCalls, hasLength(1));
    },
  );

  test('reset disposes the native decoder, zeroes the frame counters and increments resetCount', () {
    final log = _DecoderLog();
    final decoder = _decoder(log);

    expect(decoder.decodeFrame(_packet()), isNotNull);
    expect(decoder.framesDecoded, 1);
    final native = log.instances.single;
    expect(native.isDisposed, isFalse);

    decoder.reset();

    expect(native.isDisposed, isTrue);
    expect(decoder.isReady, isFalse);
    expect(decoder.initFailed, isFalse);
    expect(decoder.framesDecoded, 0);
    expect(decoder.framesFailed, 0);
    expect(decoder.failureRestarts, 0);
    expect(decoder.resetCount, 1);
  });

  test(
    'reset clears a creation failure latch so the next start creates a decoder',
    () {
      final log = _DecoderLog()..returnNull = true;
      final decoder = _decoder(log);

      expect(decoder.ensureStarted(), isFalse);
      expect(decoder.initFailed, isTrue);

      decoder.reset();

      expect(decoder.initFailed, isFalse);
      expect(decoder.isReady, isFalse);
      expect(decoder.resetCount, 1);

      log.returnNull = false;
      expect(decoder.ensureStarted(), isTrue);
      expect(decoder.isReady, isTrue);
      expect(log.instances, hasLength(1));
      expect(log.factoryCalls, hasLength(2));
    },
  );

  test('failureRestarts and resetCount survive reset and dispose', () {
    final log = _DecoderLog()..mode = _DecodeMode.throwError;
    final decoder = _decoder(log);

    expect(decoder.decodeFrame(_packet()), isNull);
    expect(decoder.failureRestarts, 1);
    expect(decoder.framesFailed, 1);

    log.mode = _DecodeMode.ok;
    decoder.reset();
    expect(
      decoder.failureRestarts,
      1,
      reason: 'reset never clears failureRestarts',
    );
    expect(decoder.resetCount, 1);
    expect(decoder.framesFailed, 0);
    expect(decoder.framesDecoded, 0);

    expect(decoder.decodeFrame(_packet()), isNotNull);
    expect(decoder.framesDecoded, 1);
    final live = log.instances.last;
    expect(live.isDisposed, isFalse);

    decoder.dispose();

    expect(live.isDisposed, isTrue);
    expect(decoder.isReady, isFalse);
    expect(decoder.failureRestarts, 1);
    expect(decoder.resetCount, 1);
    expect(decoder.framesDecoded, 1);
    expect(decoder.framesFailed, 0);
  });

  test(
    'the first decode after reset creates a new native decoder instance',
    () {
      final log = _DecoderLog();
      final decoder = _decoder(log);

      expect(decoder.decodeFrame(_packet()), isNotNull);
      final first = log.instances.single;
      expect(first.decodeCalls, 1);

      decoder.reset();
      expect(first.isDisposed, isTrue);
      expect(decoder.isReady, isFalse);

      expect(decoder.decodeFrame(_packet()), isNotNull);

      expect(log.factoryCalls, hasLength(2));
      expect(log.instances, hasLength(2));
      final second = log.instances[1];
      expect(identical(second, first), isFalse);
      expect(second.decodeCalls, 1);
      expect(second.isDisposed, isFalse);
      expect(decoder.isReady, isTrue);
      expect(decoder.framesDecoded, 1);
      expect(decoder.resetCount, 1);
    },
  );
}
