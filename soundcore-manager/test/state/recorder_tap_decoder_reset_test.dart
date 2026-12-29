// The recorder controller resets its tap PCM decoder exactly when a new
// recording starts, never for a continuation of the same session.
//
// The real `RecorderController` and `RealtimeBleStream` run on a fake BLE link
// and an isolated temp root; the decoder seam (`pcmTapDecoder`) injects either
// a call-recording `OpusPcmDecoder` double or an `OpusPcmDecoder` whose native
// decoder is a stateful fake created through `decoderFactory`. A
// `liveInputLevel` listener makes the live path decode every slice.
//
// Cases:
//   * a new recording resets the decoder before its first frame is decoded;
//   * a stateful native fake sanity check: a reused decoder leaks residual
//     energy on a silent frame while a fresh one returns zero;
//   * the first silent frame of a new recording decodes to zero PCM on a new
//     native decoder (the previous one is disposed);
//   * a same-session pause/resume keeps the decoder state continuous (no
//     reset, no dispose);
//   * a decode failure restarts from a fresh native decoder instance;
//   * controller dispose disposes the injected decoder and leaves no timers.

import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_pcm_decoder.dart';
import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter_opus/flutter_opus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/button_ble.dart';
import '../support/timer_probe.dart';

late AppTestRoot _testRoot;

const int _frameBytes = 160;
const int _pcmSamples = 960; // 20 ms at 48 kHz mono
const int _pcmBytes = _pcmSamples * 2;

/// BLE fake that can emit a slice with an arbitrary 160-byte Opus payload.
class _ResetBle extends ButtonBle {
  void emitPayload(int seq, List<int> payload) {
    if (payload.length != _frameBytes) {
      throw ArgumentError.value(payload.length, 'payload', 'must be 160 B');
    }
    final raw = Uint8List(9 + 4 + 1 + _frameBytes);
    raw.setRange(9, 13, u32Le(seq));
    raw[13] = 0;
    raw.setRange(14, 14 + _frameBytes, payload);
    packetController.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: RxCmd.transportType,
        cmdId: RxCmd.fileSliceId,
        payload: Uint8List(0),
      ),
    );
  }
}

/// A 160-byte slice payload starting with the CELT TOC 0xbc.
///
/// A non-zero [tag] adds two non-zero bytes so the trimmed packet is a "loud"
/// frame; `tag == 0` makes every byte after the TOC zero, so trimming leaves
/// only `[0xbc]` (a "silent" frame).
Uint8List _payload({int tag = 0}) {
  final out = Uint8List(_frameBytes);
  out[0] = 0xbc;
  if (tag != 0) {
    out[1] = tag;
    out[2] = 0x33;
  }
  return out;
}

/// A frame the stateful fake native decoder rejects with a decode error.
Uint8List _poisonPayload() {
  final out = Uint8List(_frameBytes);
  out[0] = 0xbc;
  out[1] = 0xEE;
  out[2] = 0x33;
  return out;
}

Uint8List _constantPcm(int amplitude) {
  final data = ByteData(_pcmBytes);
  for (var i = 0; i < _pcmSamples; i++) {
    data.setInt16(i * 2, amplitude, Endian.little);
  }
  return data.buffer.asUint8List();
}

/// Records every decoder interaction the controller performs.
class _RecordingDecoder extends OpusPcmDecoder {
  final List<String> events = <String>[];
  int decodeCount = 0;

  @override
  bool ensureStarted() {
    events.add('ensureStarted');
    return true;
  }

  @override
  Uint8List? decodeFrame(Uint8List rawFrame) {
    decodeCount++;
    final tag = rawFrame.length > 1 ? rawFrame[1] : 0;
    events.add('decode:$tag');
    return _constantPcm(0x1020);
  }

  @override
  void reset() {
    events.add('reset');
    super.reset();
  }

  @override
  void dispose() {
    events.add('dispose');
    super.dispose();
  }
}

class _NativeLog {
  final List<_FakeNativeDecoder> instances = <_FakeNativeDecoder>[];
  int created = 0;
}

/// Stateful fake native decoder modelling the libopus residue counterexample:
/// an instance that decoded loud frames keeps state and leaks residual energy
/// on the next silent packet; a fresh instance decodes silence to zero.
class _FakeNativeDecoder implements OpusDecoder {
  _FakeNativeDecoder(
    this.log, {
    required this.sampleRate,
    required this.channels,
  }) : id = log.created++ {
    log.instances.add(this);
  }

  final _NativeLog log;
  final int id;

  @override
  final int sampleRate;

  @override
  final int channels;

  bool _disposed = false;
  int _loudDecodes = 0;
  int decodedCount = 0;
  Uint8List? lastPacket;
  Uint8List? lastPcm;

  @override
  bool get isDisposed => _disposed;

  @override
  Uint8List? decode(Uint8List opusData, int frameSize) {
    if (_disposed) {
      throw StateError('native decoder $id used after dispose');
    }
    decodedCount++;
    lastPacket = Uint8List.fromList(opusData);
    if (opusData.length > 1 && opusData[1] == 0xEE) {
      throw StateError('synthetic decode failure on decoder $id');
    }
    final loud = opusData.length > 1;
    if (loud) {
      _loudDecodes++;
      lastPcm = _constantPcm(12000);
      return lastPcm;
    }
    if (_loudDecodes > 0) {
      lastPcm = _constantPcm(1500);
      return lastPcm;
    }
    lastPcm = Uint8List(_pcmBytes);
    return lastPcm;
  }

  @override
  void dispose() {
    _disposed = true;
  }
}

OpusPcmDecoder _nativeDecoder(_NativeLog log) => OpusPcmDecoder(
  outputSampleRate: 48000,
  decoderFactory: ({required int sampleRate, required int channels}) =>
      _FakeNativeDecoder(log, sampleRate: sampleRate, channels: channels),
);

RecorderController _controller(
  _ResetBle ble, {
  OpusPcmDecoder? decoder,
  TakeIdentityStore? store,
  bool registerDispose = true,
}) {
  final controller = RecorderController(
    loadPersistedState: false,
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    ble: ble,
    pcmTapDecoder: decoder,
    takeIdentityStore: store,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const [Duration(milliseconds: 60)],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    fileListPageTimeout: const Duration(milliseconds: 300),
    fileListRunTimeout: const Duration(milliseconds: 800),
  );
  controller
    ..autoRealtime = false
    ..encryptReady = true
    ..connected = true
    ..phase = AppPhase.ready;
  if (registerDispose) addTearDown(controller.dispose);
  return controller;
}

/// Keeps the live decoding path active for [controller] until teardown.
void _driveDecoding(RecorderController controller) {
  void onLevel() {}
  controller.liveInputLevel.addListener(onLevel);
  addTearDown(() => controller.liveInputLevel.removeListener(onLevel));
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

int _idCounter = 0;

/// A file id well after "now" so the take timestamp plausibility gate passes.
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 6000 + _idCounter++;
}

Future<TakeIdentityStore> _identityStore() async {
  final dir = await Directory.systemTemp.createTemp('anker_opus_reset_id_');
  final store = TakeIdentityStore(
    debugFile: File(p.join(dir.path, 'take_identity.json')),
  );
  addTearDown(() async {
    await store.close();
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });
  return store;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory settingsDir;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_opus_reset_');
    // Keep every controller away from the developer's real app_settings.json:
    // flutter test runs test files in parallel.
    settingsDir = await Directory.systemTemp.createTemp(
      'anker_opus_reset_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(settingsDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await settingsDir.delete(recursive: true);
    } catch (_) {}
    await removeAppTestRoot(_testRoot);
  });

  test(
    'a new recording resets the tap decoder before its first frame is decoded',
    () async {
      final ble = _ResetBle();
      final decoder = _RecordingDecoder();
      final c = _controller(ble, decoder: decoder);
      _driveDecoding(c);
      final take1 = _newFileId();
      final take2 = _newFileId();

      ble.emitRecordStatus(take1);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == take1,
        reason: 'the first recording is live',
      );
      expect(decoder.events, [
        'reset',
      ], reason: 'opening the first recording resets the decoder');
      expect(decoder.decodeCount, 0);

      ble.emitPayload(0, _payload(tag: 1));
      await Future<void>.delayed(Duration.zero);
      ble.emitPayload(1, _payload(tag: 2));
      await _until(
        () =>
            decoder.decodeCount == 2 &&
            c.realtimeState.bytesReceived == 2 * _frameBytes,
        reason: 'the first recording decoded two loud frames',
      );
      expect(decoder.events, [
        'reset',
        'ensureStarted',
        'decode:1',
        'ensureStarted',
        'decode:2',
      ]);

      decoder.events.clear();
      final decodesBeforeTake2 = decoder.decodeCount;

      ble.emitRecordStatus(take2);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == take2,
        reason: 'the new recording is live',
      );

      // The reset is synchronous with the fresh session open, before any
      // frame of the new recording can be decoded.
      expect(decoder.events, ['reset']);
      expect(decoder.decodeCount, decodesBeforeTake2);

      ble.emitPayload(0, _payload());
      await _until(
        () =>
            decoder.decodeCount == decodesBeforeTake2 + 1 &&
            c.realtimeState.bytesReceived == _frameBytes,
        reason: 'the new recording decoded its first frame',
      );

      expect(decoder.events, ['reset', 'ensureStarted', 'decode:0']);
    },
  );

  test('sanity: a reused native decoder leaks residual energy while a fresh one returns zero', () {
    final reusedLog = _NativeLog();
    final reused = _nativeDecoder(reusedLog);
    expect(reused.decodeFrame(_payload(tag: 1)), isNotNull);
    final residue = reused.decodeFrame(_payload());
    expect(residue, isNotNull);
    expect(
      residue!.any((byte) => byte != 0),
      isTrue,
      reason:
          'sanity check: the stateful fake leaks energy when the instance '
          'is reused after loud frames',
    );
    expect(reusedLog.instances, hasLength(1));
    expect(reused.framesDecoded, 2);
    expect(reused.failureRestarts, 0);

    final freshLog = _NativeLog();
    final fresh = _nativeDecoder(freshLog);
    final clean = fresh.decodeFrame(_payload());
    expect(clean, isNotNull);
    expect(clean!.every((byte) => byte == 0), isTrue);
    expect(freshLog.instances, hasLength(1));
  });

  test('the first silent frame of a new recording decodes to zero PCM on a fresh native decoder', () async {
    final ble = _ResetBle();
    final log = _NativeLog();
    final decoder = _nativeDecoder(log);
    final c = _controller(ble, decoder: decoder);
    _driveDecoding(c);
    final take1 = _newFileId();
    final take2 = _newFileId();

    ble.emitRecordStatus(take1);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == take1,
      reason: 'the first recording is live',
    );
    ble.emitPayload(0, _payload(tag: 1));
    await Future<void>.delayed(Duration.zero);
    ble.emitPayload(1, _payload(tag: 2));
    await _until(
      () =>
          decoder.framesDecoded == 2 &&
          c.realtimeState.bytesReceived == 2 * _frameBytes,
      reason: 'the first recording decoded two loud frames',
    );
    expect(log.instances, hasLength(1));
    final oldInstance = log.instances.single;
    expect(oldInstance.decodedCount, 2);
    expect(oldInstance.isDisposed, isFalse);
    expect(decoder.failureRestarts, 0);
    final resetsAfterTake1 = decoder.resetCount;

    ble.emitRecordStatus(take2);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == take2,
      reason: 'the new recording is live',
    );
    expect(
      decoder.resetCount,
      resetsAfterTake1 + 1,
      reason: 'the fresh session open resets the tap decoder',
    );
    expect(
      oldInstance.isDisposed,
      isTrue,
      reason: 'the reset disposes the native decoder of the previous recording',
    );
    expect(log.instances, hasLength(1));

    ble.emitPayload(0, _payload());
    await _until(
      () =>
          decoder.framesDecoded == 1 &&
          c.realtimeState.bytesReceived == _frameBytes,
      reason: 'the new recording decoded its first silent frame',
    );

    expect(log.instances, hasLength(2));
    final freshInstance = log.instances[1];
    expect(identical(freshInstance, oldInstance), isFalse);
    expect(freshInstance.decodedCount, 1);
    expect(freshInstance.lastPacket, orderedEquals(<int>[0xbc]));
    expect(freshInstance.lastPcm, isNotNull);
    expect(
      freshInstance.lastPcm!.every((byte) => byte == 0),
      isTrue,
      reason:
          'the silent first frame of the new recording carries no residual '
          'energy',
    );
    expect(freshInstance.isDisposed, isFalse);
    expect(decoder.isReady, isTrue);
    expect(decoder.failureRestarts, 0);
  });

  test(
    'a same-session pause and resume keeps the tap decoder state continuous',
    () async {
      final ble = _ResetBle();
      final id = _newFileId();
      ble.stageList(fileId: id, frames: 3, duration: 60);
      final decoder = _RecordingDecoder();
      final c = _controller(
        ble,
        decoder: decoder,
        store: await _identityStore(),
      );
      _driveDecoding(c);

      ble.emitRecordStatus(id);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == id,
        reason: 'the recording is live before the pause',
      );
      for (final seq in const [0, 1, 2]) {
        ble.emitPayload(seq, _payload(tag: seq + 1));
        await Future<void>.delayed(Duration.zero);
      }
      await _until(
        () =>
            decoder.decodeCount == 3 &&
            c.realtimeState.bytesReceived == 3 * _frameBytes,
        reason: 'three frames decoded before the pause',
      );
      expect(decoder.events, [
        'reset',
        'ensureStarted',
        'decode:1',
        'ensureStarted',
        'decode:2',
        'ensureStarted',
        'decode:3',
      ]);

      decoder.events.clear();
      final decodesBeforePause = decoder.decodeCount;

      ble.emitStatus(2);
      await _until(
        () => c.recordingPaused,
        timeout: const Duration(seconds: 5),
        reason: 'the pause settles and is confirmed',
      );
      await _until(
        () => !c.realtimeState.active,
        timeout: const Duration(seconds: 5),
        reason: 'the long pause finalizes the live stream',
      );
      expect(
        decoder.events,
        isEmpty,
        reason: 'finalizing the paused session never resets the decoder',
      );

      ble.emitStatus(1);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == id,
        timeout: const Duration(seconds: 5),
        reason: 'status 1 reopens the same session',
      );
      expect(
        c.realtimeState.resumedSession,
        isTrue,
        reason: 'the long pause resumed the same take',
      );
      expect(
        decoder.events,
        isEmpty,
        reason: 'a continuation open never resets the decoder',
      );
      expect(decoder.decodeCount, decodesBeforePause);

      ble.emitPayload(3, _payload(tag: 4));
      await _until(
        () =>
            decoder.decodeCount == decodesBeforePause + 1 &&
            c.realtimeState.bytesReceived == 4 * _frameBytes,
        reason: 'the first frame after the resume is decoded',
      );

      expect(decoder.events, ['ensureStarted', 'decode:4']);
      expect(decoder.events.contains('reset'), isFalse);
      expect(decoder.events.contains('dispose'), isFalse);
    },
  );

  test(
    'a decode failure restarts from a fresh native decoder instance',
    () async {
      final ble = _ResetBle();
      final log = _NativeLog();
      final decoder = _nativeDecoder(log);
      final c = _controller(ble, decoder: decoder);
      _driveDecoding(c);
      final id = _newFileId();

      ble.emitRecordStatus(id);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == id,
        reason: 'the recording is live',
      );
      ble.emitPayload(0, _payload(tag: 1));
      await _until(
        () =>
            decoder.framesDecoded == 1 &&
            c.realtimeState.bytesReceived == _frameBytes,
        reason: 'the first loud frame decoded',
      );
      expect(log.instances, hasLength(1));
      final first = log.instances.single;
      expect(first.isDisposed, isFalse);

      ble.emitPayload(1, _poisonPayload());
      await _until(
        () =>
            decoder.framesFailed == 1 &&
            c.realtimeState.bytesReceived == 2 * _frameBytes,
        reason: 'the poison frame fails to decode',
      );
      expect(decoder.failureRestarts, 1);
      expect(
        first.isDisposed,
        isTrue,
        reason: 'the failed native decoder is dropped and disposed',
      );
      expect(decoder.isReady, isFalse);
      expect(decoder.initFailed, isFalse);

      ble.emitPayload(2, _payload());
      await _until(
        () =>
            decoder.framesDecoded == 2 &&
            c.realtimeState.bytesReceived == 3 * _frameBytes,
        reason: 'the next frame restarts on a fresh native decoder',
      );

      expect(log.instances, hasLength(2));
      final second = log.instances[1];
      expect(identical(second, first), isFalse);
      expect(second.decodedCount, 1);
      expect(second.lastPacket, orderedEquals(<int>[0xbc]));
      expect(second.lastPcm, isNotNull);
      expect(
        second.lastPcm!.every((byte) => byte == 0),
        isTrue,
        reason:
            'the restarted decoder starts from a fresh state (zero residue)',
      );
      expect(second.isDisposed, isFalse);
      expect(decoder.failureRestarts, 1);
      expect(decoder.framesFailed, 1);
      expect(decoder.framesDecoded, 2);
      expect(decoder.isReady, isTrue);
    },
  );

  test('disposing the controller disposes the injected decoder and leaves no active timers', () async {
    final probe = TimerProbe();
    addTearDown(probe.cancelAll);
    final ble = _ResetBle();
    final decoder = _RecordingDecoder();
    void onLevel() {}
    var disposed = false;
    await probe.run(() async {
      final c = _controller(ble, decoder: decoder, registerDispose: false);
      c.liveInputLevel.addListener(onLevel);
      final id = _newFileId();
      ble.emitRecordStatus(id);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == id,
        reason: 'the recording is live before dispose',
      );
      ble.emitPayload(0, _payload(tag: 1));
      await _until(
        () => decoder.decodeCount == 1,
        reason: 'the first frame is decoded before dispose',
      );
      await _until(
        () => !probe.hasActiveTimers,
        timeout: const Duration(seconds: 2),
        reason: 'earlier timers settle before the pause claim is armed',
      );
      // A device pause claim arms a 2 s settle timer in the controller.
      ble.emitStatus(2);
      await _until(
        () => probe.hasActiveTimers,
        reason: 'the controller timer is armed before dispose',
      );
      c.liveInputLevel.removeListener(onLevel);
      c.dispose();
      disposed = true;
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    });
    expect(disposed, isTrue);
    expect(
      probe.hasActiveTimers,
      isFalse,
      reason: 'controller dispose cancels every timer it armed',
    );
    expect(decoder.events.contains('dispose'), isTrue);
    expect(decoder.events.where((event) => event == 'dispose').length, 1);
  });
}
