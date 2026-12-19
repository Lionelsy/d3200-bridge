// Regression contract for the plaintext short 1A/07 file head's declared size.
//
// A plaintext short head (17..96 bytes) carries the file id at bytes 9..13 and
// the declared transport size at bytes 13..17. The list-reported payload size
// is only a lower bound: when the head declares a larger file, the pull must
// grow its expected frame count to cover it and must fail closed when frames
// are missing instead of silently publishing a truncated `.opus`.
//
// Fully offline: fake packet streams, a fake transport write, and an isolated
// temp directory via a mocked path_provider channel. No device, no ports.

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
const _settleLimit = Duration(seconds: 10);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  String exportsPath() => '${directory.path}/AnkerRecorder/exports';
  String opusPath(int fileId) => '${exportsPath()}/$fileId.opus';
  String partPath(int fileId) => '${exportsPath()}/$fileId.opus.part';

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('short-head-');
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

  group('plaintext short header declared size', () {
    test(
      'a head declaring more frames than the list grows the expected size',
      () async {
        final fileId = 1750000101;
        // The list reports one frame; the plaintext head declares four.
        final fake = _FakePull(
          (_) => [
            _plainHeadPacket(fileId, _headBytesForFrames(4)),
            ..._plainSlices(4),
            _donePacket(),
          ],
        );
        addTearDown(fake.close);

        final progress = <(int, int)>[];
        final path = await fake.pull
            .pullFile(
              _file(fileId, 1),
              onProgress: (received, expected) =>
                  progress.add((received, expected)),
            )
            .timeout(_settleLimit);
        final bytes = await File(path).readAsBytes();

        expect(path, opusPath(fileId));
        expect(
          bytes.length,
          4 * 160,
          reason: 'the head-declared size must extend the truncated list size',
        );
        for (var seq = 0; seq < 4; seq++) {
          _expectPlainFrame(bytes, seq);
        }
        expect(File(partPath(fileId)).existsSync(), isFalse);
        expect(
          progress.map((p) => p.$2),
          everyElement(4 * 160),
          reason: 'progress must report the grown expected byte count',
        );
        expect(progress.map((p) => p.$1), [160, 320, 480, 640]);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test('short heads of length 17, 48 and 96 all honor the declared size',
        () async {
      final headLengths = [17, 48, 96];
      for (var i = 0; i < headLengths.length; i++) {
        final fileId = 1750000110 + i;
        final fake = _FakePull(
          (_) => [
            _plainHeadPacket(
              fileId,
              _headBytesForFrames(3),
              length: headLengths[i],
            ),
            ..._plainSlices(3),
            _donePacket(),
          ],
        );
        addTearDown(fake.close);

        final path = await fake.pull
            .pullFile(_file(fileId, 1))
            .timeout(_settleLimit);
        final bytes = await File(path).readAsBytes();

        expect(
          bytes.length,
          3 * 160,
          reason: 'a ${headLengths[i]}-byte plaintext head still declares size',
        );
        for (var seq = 0; seq < 3; seq++) {
          _expectPlainFrame(bytes, seq);
        }
        expect(File(partPath(fileId)).existsSync(), isFalse);
      }
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a head size that is not a whole number of frames floors to payload',
        () async {
      final fileId = 1750000120;
      // Four whole frames plus a partial transport frame; the conversion
      // floors to four payload frames (same rule as encrypted heads and Wi-Fi).
      final declaredHeadSize = _headBytesForFrames(4) + 100;
      final fake = _FakePull(
        (_) => [
          _plainHeadPacket(fileId, declaredHeadSize),
          ..._plainSlices(4),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final path = await fake.pull
          .pullFile(_file(fileId, 1))
          .timeout(_settleLimit);
      final bytes = await File(path).readAsBytes();

      expect(bytes.length, 4 * 160);
      for (var seq = 0; seq < 4; seq++) {
        _expectPlainFrame(bytes, seq);
      }
    }, timeout: const Timeout(Duration(seconds: 20)));

    test(
      'a truncated head-declared transfer fails closed and keeps the old opus',
      () async {
        final fileId = 1750000130;
        await Directory(exportsPath()).create(recursive: true);
        final sentinel = List<int>.generate(48, (i) => 0x40 + (i % 32));
        await File(opusPath(fileId)).writeAsBytes(sentinel);

        final fake = _FakePull(
          (_) => [
            _plainHeadPacket(fileId, _headBytesForFrames(4)),
            _plainPacket(0),
            _donePacket(),
          ],
        );
        addTearDown(fake.close);

        final expectedSizes = <int>[];
        final error = await _errorOf(
          fake.pull.pullFile(
            _file(fileId, 1),
            onProgress: (_, expected) => expectedSizes.add(expected),
          ),
        );

        _expectFailure(
          error,
          reason: 'a head-declared 4-frame file with only seq 0 must fail',
        );
        expect(error, isA<StateError>());
        final message = (error as StateError).message;
        expect(message, contains('1/4 frames'));
        expect(message, contains('160/640 bytes'));
        expect(
          expectedSizes,
          isNotEmpty,
          reason: 'the accepted slice must report progress against the head',
        );
        expect(
          expectedSizes,
          everyElement(640),
          reason: 'progress expected bytes must include the head-declared size',
        );
        expect(
          await File(opusPath(fileId)).readAsBytes(),
          sentinel,
          reason: 'a failed pull must never overwrite an existing .opus',
        );
        expect(
          File(partPath(fileId)).existsSync(),
          isTrue,
          reason: 'an incomplete transfer keeps .part for diagnosis',
        );
        expect(File(partPath(fileId)).lengthSync(), 160);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'a missing middle frame under a grown plaintext head fails closed',
      () async {
        final fileId = 1750000140;
        final fake = _FakePull(
          (_) => [
            _plainHeadPacket(fileId, _headBytesForFrames(4)),
            _plainPacket(0),
            _plainPacket(1),
            _plainPacket(3),
            _donePacket(),
          ],
        );
        addTearDown(fake.close);

        final error = await _errorOf(
          fake.pull.pullFile(_file(fileId, 1)),
        );

        _expectFailure(
          error,
          reason: 'seq 2 is missing from the head-declared 4-frame file',
        );
        expect(error, isA<StateError>());
        final message = (error as StateError).message;
        expect(message, contains('3/4 frames'));
        expect(message, contains('480/640 bytes'));
        expect(File(opusPath(fileId)).existsSync(), isFalse);
        expect(File(partPath(fileId)).existsSync(), isTrue);
        expect(
          File(partPath(fileId)).lengthSync(),
          640,
          reason: 'seq 3 was accepted at its offset but coverage is 3 of 4',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test('an unknown list size with a head size fails closed when truncated',
        () async {
      final fileId = 1750000150;
      final fake = _FakePull(
        (_) => [
          _plainHeadPacket(fileId, _headBytesForFrames(4)),
          _plainPacket(0),
          _plainPacket(1),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(
        fake.pull.pullFile(_file(fileId, 0)),
      );

      _expectFailure(
        error,
        reason: 'the head-declared length must reject a 2-of-4 transfer even '
            'when the list reports no size',
      );
      expect(error, isA<StateError>());
      final message = (error as StateError).message;
      expect(message, contains('2/4 frames'));
      expect(message, contains('320/640 bytes'));
      expect(File(opusPath(fileId)).existsSync(), isFalse);
      expect(File(partPath(fileId)).existsSync(), isTrue);
      expect(File(partPath(fileId)).lengthSync(), 320);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test(
      'an unknown list size with a complete head-declared transfer succeeds '
      'without 1A0A',
      () async {
        final fileId = 1750000160;
        final fake = _FakePull(
          (_) => [
            _plainHeadPacket(fileId, _headBytesForFrames(4)),
            ..._plainSlices(4),
          ],
        );
        addTearDown(fake.close);

        final progress = <(int, int)>[];
        final result = await _errorOf(
          fake.pull.pullFile(
            _file(fileId, 0),
            timeout: const Duration(seconds: 2),
            onProgress: (received, expected) =>
                progress.add((received, expected)),
          ),
        );

        expect(
          result,
          isNull,
          reason: 'a complete head-declared transfer needs no 1A0A: $result',
        );
        final bytes = await File(opusPath(fileId)).readAsBytes();
        expect(bytes.length, 4 * 160);
        for (var seq = 0; seq < 4; seq++) {
          _expectPlainFrame(bytes, seq);
        }
        expect(File(partPath(fileId)).existsSync(), isFalse);
        expect(progress.map((p) => p.$2), everyElement(640));
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test('a head size below the list does not shrink a complete pull', () async {
      final fileId = 1750000170;
      final fake = _FakePull(
        (_) => [
          _plainHeadPacket(fileId, _headBytesForFrames(1)),
          ..._plainSlices(4),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final path = await fake.pull
          .pullFile(_file(fileId, 4))
          .timeout(_settleLimit);
      final bytes = await File(path).readAsBytes();

      expect(
        bytes.length,
        4 * 160,
        reason: 'the list size is a lower bound and the head must not shrink it',
      );
      for (var seq = 0; seq < 4; seq++) {
        _expectPlainFrame(bytes, seq);
      }
    }, timeout: const Timeout(Duration(seconds: 20)));

    test(
      'a head size below the list still requires all list-declared frames',
      () async {
        final fileId = 1750000180;
        final fake = _FakePull(
          (_) => [
            _plainHeadPacket(fileId, _headBytesForFrames(1)),
            _plainPacket(0),
            _donePacket(),
          ],
        );
        addTearDown(fake.close);

        final error = await _errorOf(
          fake.pull.pullFile(_file(fileId, 4)),
        );

        _expectFailure(
          error,
          reason: 'a smaller head must not reduce the 4-frame list expectation',
        );
        expect(error, isA<StateError>());
        expect((error as StateError).message, contains('1/4 frames'));
        expect(File(opusPath(fileId)).existsSync(), isFalse);
        expect(File(partPath(fileId)).existsSync(), isTrue);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test('a synchronous burst with a grown head drains every accepted frame',
        () async {
      final fileId = 1750000190;
      // Head, four slices and done are all delivered synchronously inside the
      // 1A/07 write while the slice writes are still queued.
      final fake = _FakePull(
        (_) => [
          _plainHeadPacket(fileId, _headBytesForFrames(4)),
          ..._plainSlices(4),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final progress = <(int, int)>[];
      final path = await fake.pull
          .pullFile(
            _file(fileId, 1),
            onProgress: (received, expected) =>
                progress.add((received, expected)),
          )
          .timeout(
            _settleLimit,
            onTimeout: () => fail('the pull hung instead of draining the tail'),
          );
      final bytes = await File(path).readAsBytes();

      expect(bytes.length, 4 * 160);
      for (var seq = 0; seq < 4; seq++) {
        _expectPlainFrame(bytes, seq);
      }
      expect(File(partPath(fileId)).existsSync(), isFalse);
      expect(progress.map((p) => p.$1), [160, 320, 480, 640]);
      expect(progress.map((p) => p.$2), everyElement(640));
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a synchronous burst missing a frame under a grown head fails closed',
        () async {
      final fileId = 1750000200;
      final fake = _FakePull(
        (_) => [
          _plainHeadPacket(fileId, _headBytesForFrames(4)),
          ..._plainSlices(3),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(
        fake.pull.pullFile(_file(fileId, 1)),
      );

      _expectFailure(
        error,
        reason: 'a 3-of-4 burst must fail coverage, not publish 160 B',
      );
      expect(error, isA<StateError>());
      expect((error as StateError).message, contains('3/4 frames'));
      expect(File(opusPath(fileId)).existsSync(), isFalse);
      expect(File(partPath(fileId)).existsSync(), isTrue);
      expect(File(partPath(fileId)).lengthSync(), 480);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('out-of-order and duplicated slices under a grown head stay exact',
        () async {
      final fileId = 1750000210;
      final fake = _FakePull(
        (_) => [
          _plainHeadPacket(fileId, _headBytesForFrames(4)),
          _plainPacket(2),
          _plainPacket(0),
          _plainPacket(1),
          _plainPacket(1),
          _plainPacket(3),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final path = await fake.pull
          .pullFile(_file(fileId, 1))
          .timeout(_settleLimit);
      final bytes = await File(path).readAsBytes();

      expect(
        bytes.length,
        4 * 160,
        reason: 'duplicates must not change coverage or the final length',
      );
      for (var seq = 0; seq < 4; seq++) {
        _expectPlainFrame(bytes, seq);
      }
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a late head that grows the expectation after a slice fails closed',
        () async {
      final fileId = 1750000220;
      // The first head matches the one-frame list; a later head expands the
      // file to four frames. Seq 0 was already the only accepted frame, so the
      // pull must fail coverage rather than publish a truncated file.
      final fake = _FakePull(
        (_) => [
          _plainHeadPacket(fileId, _headBytesForFrames(1)),
          _plainPacket(0),
          _plainHeadPacket(fileId, _headBytesForFrames(4)),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(
        fake.pull.pullFile(_file(fileId, 1)),
      );

      _expectFailure(
        error,
        reason: 'the late larger head must turn the pull fail-closed',
      );
      expect(error, isA<StateError>());
      expect((error as StateError).message, contains('1/4 frames'));
      expect(File(opusPath(fileId)).existsSync(), isFalse);
      expect(File(partPath(fileId)).existsSync(), isTrue);
      expect(File(partPath(fileId)).lengthSync(), 160);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a later smaller head never shrinks the expectation', () async {
      final fileId = 1750000230;
      final fake = _FakePull(
        (_) => [
          _plainHeadPacket(fileId, _headBytesForFrames(4)),
          ..._plainSlices(4),
          _plainHeadPacket(fileId, _headBytesForFrames(1)),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final path = await fake.pull
          .pullFile(_file(fileId, 1))
          .timeout(_settleLimit);
      final bytes = await File(path).readAsBytes();

      expect(
        bytes.length,
        4 * 160,
        reason: 'a later smaller head must not cut off accepted frames',
      );
      for (var seq = 0; seq < 4; seq++) {
        _expectPlainFrame(bytes, seq);
      }
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a 10-byte head keeps the list-reported size without a size field',
        () async {
      final fileId = 1750000240;
      final fake = _FakePull(
        (_) => [
          _shortHeadPacket(),
          ..._plainSlices(4),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final path = await fake.pull
          .pullFile(_file(fileId, 4))
          .timeout(_settleLimit);
      final bytes = await File(path).readAsBytes();

      expect(bytes.length, 4 * 160);
      for (var seq = 0; seq < 4; seq++) {
        _expectPlainFrame(bytes, seq);
      }
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a 17-byte head with fileSize 0 keeps the list-reported size',
        () async {
      final fileId = 1750000250;
      final raw = Uint8List(17);
      raw.setRange(9, 13, u32Le(fileId));
      // bytes 13..17 stay zero: fileSize is undeclared.
      final fake = _FakePull(
        (_) => [
          _packet(RxCmd.fileHeadId, raw),
          ..._plainSlices(2),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final path = await fake.pull
          .pullFile(_file(fileId, 2))
          .timeout(_settleLimit);
      final bytes = await File(path).readAsBytes();

      expect(bytes.length, 2 * 160);
      for (var seq = 0; seq < 2; seq++) {
        _expectPlainFrame(bytes, seq);
      }
    }, timeout: const Timeout(Duration(seconds: 20)));

    test(
      'a 17-byte head with fileSize 0 and an unknown list still needs 1A0A',
      () async {
        final fileId = 1750000260;
        final raw = Uint8List(17);
        raw.setRange(9, 13, u32Le(fileId));
        final fake = _FakePull(
          (_) => [
            _packet(RxCmd.fileHeadId, raw),
            ..._plainSlices(2),
          ],
        );
        addTearDown(fake.close);

        final error = await _errorOf(
          fake.pull.pullFile(
            _file(fileId, 0),
            timeout: const Duration(milliseconds: 250),
          ),
        );

        _expectFailure(
          error,
          reason: 'no list size, no head size and no 1A0A stays unverified',
        );
        expect(error, isA<StateError>());
        expect(
          (error as StateError).message,
          contains('unknown file size and no 1A0A done'),
        );
        expect(File(opusPath(fileId)).existsSync(), isFalse);
        expect(File(partPath(fileId)).existsSync(), isTrue);
        expect(File(partPath(fileId)).lengthSync(), 320);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test('a short head for another file is rejected before its size applies',
        () async {
      final fileId = 1750000270;
      final fake = _FakePull(
        (_) => [
          _plainHeadPacket(fileId + 7, _headBytesForFrames(4)),
          _plainPacket(0),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      var progressCalls = 0;
      final error = await _errorOf(
        fake.pull.pullFile(
          _file(fileId, 1),
          onProgress: (_, _) => progressCalls++,
        ),
      );

      _expectFailure(error, reason: 'a foreign short head must abort the pull');
      expect(error, isA<StateError>());
      expect(
        (error as StateError).message,
        contains('设备返回了其他文件'),
        reason: 'mismatch must be reported on the id before size handling',
      );
      expect(progressCalls, 0);
      expect(File(opusPath(fileId)).existsSync(), isFalse);
      expect(
        File(partPath(fileId)).existsSync(),
        isFalse,
        reason: 'a mismatched head is not resumable data',
      );
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a 97-byte head without a usable key still fails closed as encrypted',
        () async {
      final fileId = 1750000280;
      final head = Uint8List(97);
      head.setRange(9, 13, u32Le(fileId));
      head.setRange(13, 17, u32Le(_headBytesForFrames(4)));
      final fake = _FakePull(
        (_) => [
          _packet(RxCmd.fileHeadId, head),
          _plainPacket(0),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(
        fake.pull.pullFile(_file(fileId, 1)),
      );

      _expectFailure(
        error,
        reason: 'a 97-byte head must never fall back to plaintext',
      );
      expect(error, isA<StateError>());
      expect((error as StateError).message, contains('文件密钥不可用'));
      expect(File(opusPath(fileId)).existsSync(), isFalse);
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('out-of-range slices are ignored when no head size is declared',
        () async {
      final fileId = 1750000290;
      final fake = _FakePull(
        (_) => [
          _shortHeadPacket(),
          _plainPacket(0),
          _plainPacket(1),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final progress = <(int, int)>[];
      final path = await fake.pull
          .pullFile(
            _file(fileId, 1),
            onProgress: (received, expected) =>
                progress.add((received, expected)),
          )
          .timeout(_settleLimit);
      final bytes = await File(path).readAsBytes();

      expect(bytes.length, 160);
      _expectPlainFrame(bytes, 0);
      expect(progress, [(160, 160)]);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('cancelling a grown plaintext pull stops promptly and leaves no files',
        () async {
      final fileId = 1750000300;
      final packets = StreamController<DecodedPacket>();
      addTearDown(packets.close);
      final pull = BleFilePull(
        packets: packets.stream,
        write: (_) async {},
        crypto: DeviceCrypto(),
      );

      var progressCount = 0;
      final result = pull.pullFile(
        _file(fileId, 1),
        onProgress: (_, _) => progressCount++,
      );

      emitAll(packets, [
        _plainHeadPacket(fileId, _headBytesForFrames(4)),
        _plainPacket(0),
      ]);
      await _until(
        () => progressCount >= 1,
        reason: 'seq 0 landed before the cancel',
      );

      pull.cancel();

      await expectLater(
        result.timeout(
          const Duration(seconds: 2),
          onTimeout: () => fail('cancel did not stop the pull promptly'),
        ),
        throwsA(isA<BleFilePullCancelled>()),
      );
      expect(File(opusPath(fileId)).existsSync(), isFalse);
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));
  });
}

// ── Harness ───────────────────────────────────────────────────────────────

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

  Future<void> close() => _packets.close();
}

int _headBytesForFrames(int frames) =>
    frames * OfflineFileEntry.transportBytesPerFrame;

OfflineFileEntry _file(int fileId, int frames) =>
    OfflineFileEntry(fileId: fileId, sizeBytes: frames * 20);

DecodedPacket _packet(int commandId, Uint8List raw) => DecodedPacket(
  raw: raw,
  statusByte: 1,
  cmdType: RxCmd.transportType,
  cmdId: commandId,
  payload: Uint8List(0),
);

/// A short (<97 B) 1A07 head with no size field: plaintext mode.
DecodedPacket _shortHeadPacket() =>
    _packet(RxCmd.fileHeadId, Uint8List(10));

/// A plaintext short head of [length] bytes in [17, 96] carrying the file id
/// at bytes 9..13 and the declared transport size at bytes 13..17.
DecodedPacket _plainHeadPacket(
  int fileId,
  int fileSize, {
  int length = 20,
}) {
  if (length < 17 || length >= 97) {
    throw ArgumentError.value(length, 'length', 'must be in [17, 96]');
  }
  final raw = Uint8List(length);
  raw.setRange(9, 13, u32Le(fileId));
  raw.setRange(13, 17, u32Le(fileSize));
  return _packet(RxCmd.fileHeadId, raw);
}

DecodedPacket _donePacket() => _packet(RxCmd.fileDoneId, Uint8List(10));

void emitAll(
  StreamController<DecodedPacket> controller,
  List<DecodedPacket> packets,
) {
  for (final packet in packets) {
    controller.add(packet);
  }
}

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

List<DecodedPacket> _plainSlices(int count) => [
  for (var seq = 0; seq < count; seq++) _plainPacket(seq),
];

void _expectPlainFrame(Uint8List bytes, int seq) {
  final start = seq * 160;
  expect(
    start + 160 <= bytes.length,
    isTrue,
    reason: 'frame $seq is missing (${bytes.length} bytes)',
  );
  expect(
    bytes[start],
    0xbc,
    reason: 'frame $seq lost the plaintext marker',
  );
  expect(
    bytes[start + 1],
    (seq + 1) & 0xFF,
    reason: 'frame $seq is not at its seq*160 offset',
  );
  expect(bytes[start + 159], 0x5a, reason: 'frame $seq is truncated');
}

Future<Object?> _errorOf(Future<String> future) async {
  try {
    await future.timeout(
      _settleLimit,
      onTimeout: () => throw const _HarnessTimeout(),
    );
    return null;
  } catch (error) {
    return error;
  }
}

/// A pull that only ended because the harness gave up is not a real failure.
void _expectFailure(Object? error, {String? reason}) {
  expect(error, isNotNull, reason: reason);
  expect(
    error,
    isNot(isA<_HarnessTimeout>()),
    reason: 'the pull hung instead of failing on its own',
  );
}

class _HarnessTimeout implements Exception {
  const _HarnessTimeout();
}

Future<void> _until(bool Function() ready, {String? reason}) async {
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
