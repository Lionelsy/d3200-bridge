// Tail-drain contract of the offline BLE pull (the A fix of this round).
//
// BLE data arrives in bursts: a whole batch of 1A/08 slices (plus the 1A/0A
// done) can be received while earlier slice writes are still queued on the
// serial write queue. The pull's tail must then drain every already-received
// slice — skipping them would misjudge missing frames on a fully received
// transfer — while a cancelled or fatally-errored pull must still stop
// promptly instead of draining.
//
// Determinism: the fake device emits the whole burst synchronously inside the
// `1A/07` write, so by Dart microtask ordering the done is observed and the
// tail is entered while the queued slice writes have not all finished yet. No
// test sleeps on wall-clock timing; the only real-time waits are bounded
// timeouts proving the pull ended promptly (they are far below the 15 s head
// and 90 s inactivity timeouts of the pull itself).

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  String exportsPath() => '${directory.path}/AnkerRecorder/exports';
  String opusPath(int fileId) => '${exportsPath()}/$fileId.opus';
  String partPath(int fileId) => '${exportsPath()}/$fileId.opus.part';

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tail-drain-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          _pathProviderChannel,
          (_) async => directory.path,
        );
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathProviderChannel, null);
    try {
      await directory.delete(recursive: true);
    } catch (_) {}
  });

  group('burst tail drain', () {
    test('a full burst received before the tail is drained, not judged missing',
        () async {
      const frames = 12;
      final fileId = 1730000001;
      // One synchronous burst: head, every slice, done. The done completes
      // while slice writes are still queued, so the pull enters its tail
      // before the write queue has drained.
      final fake = _FakePull(
        (_) => [
          _shortHeadPacket(),
          ..._plainSlices(frames),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final progress = <int>[];
      final path = await fake.pull
          .pullFile(
            _file(fileId, frames),
            onProgress: (received, expected) => progress.add(received),
          )
          .timeout(
            const Duration(seconds: 10),
            onTimeout: () => fail('the pull hung instead of draining the tail'),
          );

      expect(path, opusPath(fileId));
      final bytes = await File(path).readAsBytes();
      expect(
        bytes.length,
        frames * 160,
        reason: 'every received slice must be written, not skipped',
      );
      for (var seq = 0; seq < frames; seq++) {
        _expectPlainFrame(bytes, seq);
      }
      expect(
        File(partPath(fileId)).existsSync(),
        isFalse,
        reason: 'a verified transfer renames the .part away',
      );
      // Coverage, not packet counting: one callback per written frame, in
      // write order, ending at the exact payload size.
      expect(progress, List.generate(frames, (i) => (i + 1) * 160));
      expect(
        File(opusPath(fileId)).lengthSync(),
        frames * 160,
        reason: 'the coverage check must pass for the fully received burst',
      );
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a second burst arriving before the tail is drained too', () async {
      const frames = 12;
      final fileId = 1730000002;
      final packets = StreamController<DecodedPacket>();
      addTearDown(packets.close);
      final pull = BleFilePull(
        packets: packets.stream,
        write: (_) async {},
        crypto: DeviceCrypto(),
      );

      var progressCount = 0;
      final result = pull.pullFile(
        _file(fileId, frames),
        onProgress: (_, _) => progressCount++,
      );

      // First burst: head + half the slices. Wait until at least one write
      // has landed (a deterministic condition, not a delay), so the second
      // burst arrives while writes are still queued behind it.
      emitAll(packets, [_shortHeadPacket(), ..._plainSlices(6)]);
      await _until(
        () => progressCount >= 1,
        reason: 'the first burst started landing',
      );

      emitAll(packets, [..._plainSlicesFrom(6, 6), _donePacket()]);

      final path = await result.timeout(
        const Duration(seconds: 10),
        onTimeout: () => fail('the pull hung instead of draining the tail'),
      );
      final bytes = await File(path).readAsBytes();
      expect(bytes.length, frames * 160);
      for (var seq = 0; seq < frames; seq++) {
        _expectPlainFrame(bytes, seq);
      }
      expect(progressCount, frames, reason: 'every received frame is written');
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));
  });

  group('prompt stops', () {
    test('cancel() stops the pull promptly and leaves no files', () async {
      const frames = 12;
      final fileId = 1730000011;
      final packets = StreamController<DecodedPacket>();
      addTearDown(packets.close);
      final pull = BleFilePull(
        packets: packets.stream,
        write: (_) async {},
        crypto: DeviceCrypto(),
      );

      var progressCount = 0;
      final result = pull.pullFile(
        _file(fileId, frames),
        onProgress: (_, _) => progressCount++,
      );

      emitAll(packets, [_shortHeadPacket(), ..._plainSlices(frames)]);
      // At least one slice is written, the rest may still be queued.
      await _until(
        () => progressCount >= 1,
        reason: 'some slices landed before the cancel',
      );
      final progressAtCancel = progressCount;

      pull.cancel();

      // "Promptly": the pull unwinds through the cancel completer instead of
      // waiting on the 90 s inactivity timeout or the remaining slices.
      await expectLater(
        result.timeout(
          const Duration(seconds: 2),
          onTimeout: () => fail('cancel did not stop the pull promptly'),
        ),
        throwsA(isA<BleFilePullCancelled>()),
      );
      expect(
        File(opusPath(fileId)).existsSync(),
        isFalse,
        reason: 'a cancelled pull never produces a final .opus',
      );
      expect(
        File(partPath(fileId)).existsSync(),
        isFalse,
        reason: 'an aborted pull does not keep partial bytes',
      );
      expect(progressCount, lessThan(frames + 1));
      expect(
        progressCount,
        greaterThanOrEqualTo(progressAtCancel),
        reason: 'cancel never rewinds completed writes',
      );
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a fatal slice error stops the pull promptly and writes nothing',
        () async {
      const frames = 3;
      final fileId = 1730000012;
      // seq 0 is plaintext without the 0xbc marker → fatal. The valid slices
      // and the done behind it must be ignored, not written.
      final fake = _FakePull(
        (_) => [
          _shortHeadPacket(),
          _rawPacket(0, 0x00),
          _plainPacket(1),
          _plainPacket(2),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(
        fake.pull.pullFile(_file(fileId, frames)),
        limit: const Duration(seconds: 2),
      );

      expect(error, isNotNull, reason: 'the pull must fail, not hang');
      expect(error, isA<StateError>());
      expect(
        error.toString(),
        contains('不是明文音频帧'),
        reason: 'the fatal plaintext-marker error is surfaced',
      );
      expect(
        File(opusPath(fileId)).existsSync(),
        isFalse,
        reason: 'a fatally errored pull never produces a final .opus',
      );
      expect(
        File(partPath(fileId)).existsSync(),
        isFalse,
        reason: 'queued writes behind the fatal error are skipped and the '
            'part is deleted',
      );
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a fatal error before any slice leaves an empty part deleted',
        () async {
      const frames = 2;
      final fileId = 1730000013;
      // Fatal on the very first packet after the head: no write was ever
      // queued, the pull must stop without writing frames 0/1.
      final fake = _FakePull(
        (_) => [
          _shortHeadPacket(),
          _rawPacket(0, 0x00),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(
        fake.pull.pullFile(_file(fileId, frames)),
        limit: const Duration(seconds: 2),
      );

      expect(error, isA<StateError>());
      expect(File(opusPath(fileId)).existsSync(), isFalse);
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));
  });
}

// ── Harness ───────────────────────────────────────────────────────────────

Future<void> _until(
  bool Function() ready, {
  String? reason,
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 4));
  while (!ready() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(
    ready(),
    isTrue,
    reason: reason ?? 'condition was not reached',
  );
}

void emitAll(StreamController<DecodedPacket> controller, List<DecodedPacket> packets) {
  for (final packet in packets) {
    controller.add(packet);
  }
}

Future<Object?> _errorOf(Future<String> future, {Duration? limit}) async {
  try {
    await future.timeout(
      limit ?? const Duration(seconds: 10),
      onTimeout: () => throw const _HarnessTimeout(),
    );
    return null;
  } catch (error) {
    return error;
  }
}

class _HarnessTimeout implements Exception {
  const _HarnessTimeout();
}

class _FakePull {
  _FakePull(this._script) {
    pull = BleFilePull(
      packets: _packets.stream,
      write: _onWrite,
      crypto: DeviceCrypto(),
    );
  }

  final List<DecodedPacket> Function(int requestedFileId) _script;
  final StreamController<DecodedPacket> _packets =
      StreamController<DecodedPacket>();
  late final BleFilePull pull;

  Future<void> _onWrite(List<int> frame) async {
    final raw = Uint8List.fromList(frame);
    if (raw.length <= 8 ||
        raw[5] != RxCmd.transportType ||
        raw[6] != RxCmd.fileHeadId) {
      return;
    }
    emitAll(_packets, _script(readU32Le(raw, 13)));
  }

  void emit(DecodedPacket packet) => _packets.add(packet);

  Future<void> close() => _packets.close();
}

OfflineFileEntry _file(int fileId, int frames) =>
    OfflineFileEntry(fileId: fileId, sizeBytes: frames * 20);

DecodedPacket _packet(int commandId, Uint8List raw) => DecodedPacket(
  raw: raw,
  statusByte: 1,
  cmdType: RxCmd.transportType,
  cmdId: commandId,
  payload: Uint8List(0),
);

/// A short (<97 B) 1A07 head: plaintext mode, no key material.
DecodedPacket _shortHeadPacket() => _packet(RxCmd.fileHeadId, Uint8List(10));

DecodedPacket _donePacket() => _packet(RxCmd.fileDoneId, Uint8List(10));

/// 175 B 1A08 packet: 9 B header, seq u32, flags, 160 B payload, 1 B trailer.
Uint8List _sliceFrame(int seq, Uint8List payload) {
  final raw = Uint8List(175);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw.setRange(14, 174, payload);
  return raw;
}

/// Plaintext frame accepted by the short-head path: byte 0 is 0xbc, byte 1
/// carries the seq so ordering mistakes are visible.
Uint8List _plainFrame(int seq) {
  final payload = Uint8List(160);
  payload[0] = 0xbc;
  payload[1] = (seq + 1) & 0xFF;
  payload.fillRange(2, 160, 0x5a);
  return _sliceFrame(seq, payload);
}

DecodedPacket _plainPacket(int seq) =>
    _packet(RxCmd.fileSliceId, _plainFrame(seq));

List<DecodedPacket> _plainSlices(int count) => _plainSlicesFrom(0, count);

List<DecodedPacket> _plainSlicesFrom(int first, int count) => [
  for (var seq = first; seq < first + count; seq++) _plainPacket(seq),
];

DecodedPacket _rawPacket(int seq, int byte) =>
    _packet(RxCmd.fileSliceId, _sliceFrame(seq, Uint8List(160)..fillRange(0, 160, byte)));

void _expectPlainFrame(Uint8List bytes, int seq) {
  final start = seq * 160;
  expect(
    start + 160 <= bytes.length,
    isTrue,
    reason: 'frame $seq is missing (${bytes.length} bytes)',
  );
  expect(bytes[start], 0xbc, reason: 'frame $seq lost the plaintext marker');
  expect(
    bytes[start + 1],
    (seq + 1) & 0xFF,
    reason: 'frame $seq is not at its seq*160 offset',
  );
  expect(bytes[start + 159], 0x5a, reason: 'frame $seq is truncated');
}
