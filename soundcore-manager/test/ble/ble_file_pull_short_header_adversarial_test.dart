// Adversarial offline coverage for plaintext 1A/07 short-head declared sizes.
//
// Focuses on the boundaries and interleavings around the `fileSize` field at
// bytes 13..17 of a <97-byte plaintext head:
//  * minimum (17 B) and longer (<97 B) plaintext heads, plus sub-17 heads that
//    carry no fileSize field at all;
//  * unknown list sizes (0 and just below one list frame);
//  * late/duplicate heads (grow-only, never shrink, dropped frames stay gone);
//  * non-multiple head sizes, bursts drained at the tail, out-of-order and
//    duplicate slices, and non-plaintext/truncated slices in the grown range;
//  * failure isolation: a truncated or incomplete pull never renames and never
//    replaces an existing final `.opus`;
//  * cancellation, link loss, a clean retry, and the 97-byte encrypted path.
//
// Fully offline: fake packet streams, a temp path_provider directory, and
// deterministic test crypto. No real device, no sockets, no ports.

import 'dart:async';
import 'dart:convert';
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
  String opusPath(int fileId) => _opusPath(directory, fileId);
  String partPath(int fileId) => _partPath(directory, fileId);
  Future<void> seedFinal(int fileId, List<int> bytes) =>
      _seedFinal(directory, fileId, bytes);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('ble-short-head-');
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

  group('plaintext short-head size growth', () {
    test('a 96-byte plaintext head grows a one-frame list and accepts new-range slices', () async {
      final fileId = 1740000101;
      final progress = <List<int>>[];
      final fake = _FakePull(
        (_) => [
          // Longest plaintext head: bytes 17..95 look like key material but
          // a <97-byte head must stay plaintext.
          _plainHead(fileId, length: 96, fileSize: 4 * 166, tailFill: 0xAB),
          ..._plainSlices(4),
          // Beyond the grown range: ignored without extending the file.
          _plainPacket(99),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final path = await fake.pull
          .pullFile(
            _file(fileId, 1),
            onProgress: (received, expected) =>
                progress.add([received, expected]),
          )
          .timeout(_settleLimit);
      final bytes = await File(path).readAsBytes();

      expect(path, opusPath(fileId));
      expect(bytes.length, 4 * 160);
      for (var seq = 0; seq < 4; seq++) {
        _expectPlainFrame(bytes, seq);
      }
      expect(File(partPath(fileId)).existsSync(), isFalse);
      expect(progress, isNotEmpty);
      expect(
        progress.every((entry) => entry[1] == 4 * 160),
        isTrue,
        reason: 'progress must report the head-grown payload size',
      );
      expect(progress.last, [4 * 160, 4 * 160]);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a 32-byte plaintext head keeps a truncated 1/4 pull from replacing an existing .opus', () async {
      final fileId = 1740000102;
      final sentinel = _sentinel();
      await seedFinal(fileId, sentinel);
      final fake = _FakePull(
        (_) => [
          _plainHead(fileId, length: 32, fileSize: 4 * 166, tailFill: 0xCD),
          _plainPacket(0),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(fake.pull.pullFile(_file(fileId, 1)));

      _expectFailure(
        error,
        reason: 'a head-declared 4-frame transfer with only seq 0 must fail',
      );
      expect(
        error,
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains('1/4 frames'), contains('160/640 bytes')),
        ),
      );
      expect(
        await File(opusPath(fileId)).readAsBytes(),
        sentinel,
        reason: 'a failed pull must leave an existing .opus byte-identical',
      );
      final part = File(partPath(fileId));
      expect(
        part.existsSync(),
        isTrue,
        reason: 'incomplete coverage keeps the .part for inspection',
      );
      expect(part.lengthSync(), 160);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a missing middle frame under a sized head fails even when the .part length is exact', () async {
      final fileId = 1740000103;
      final sentinel = _sentinel();
      await seedFinal(fileId, sentinel);
      final fake = _FakePull(
        (_) => [
          _plainHead(fileId, fileSize: 4 * 166),
          _plainPacket(0),
          _plainPacket(1),
          _plainPacket(3),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(fake.pull.pullFile(_file(fileId, 1)));

      _expectFailure(
        error,
        reason: 'seq 2 is missing even though seq 3 reaches the exact end',
      );
      expect(
        error,
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains('3/4 frames'), contains('480/640 bytes')),
        ),
      );
      expect(await File(opusPath(fileId)).readAsBytes(), sentinel);
      final part = File(partPath(fileId));
      expect(part.existsSync(), isTrue);
      expect(
        part.lengthSync(),
        4 * 160,
        reason: 'the sparse .part is length-exact but coverage is not',
      );
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('an unknown list below one frame with a sized head rejects a 2-of-4 transfer', () async {
      final fileId = 1740000104;
      final sentinel = _sentinel();
      await seedFinal(fileId, sentinel);
      final fake = _FakePull(
        (_) => [
          _plainHead(fileId, fileSize: 4 * 166),
          _plainPacket(0),
          _plainPacket(1),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(
        fake.pull.pullFile(
          // 19 list units is just below one 20-unit frame: the list yields
          // no payload length, so the head is the only size source.
          OfflineFileEntry(fileId: fileId, sizeBytes: 19),
        ),
      );

      _expectFailure(
        error,
        reason: 'the sized head must reject the truncated 2-frame stream',
      );
      expect(
        error,
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains('2/4 frames'), contains('320/640 bytes')),
        ),
      );
      expect(await File(opusPath(fileId)).readAsBytes(), sentinel);
      final part = File(partPath(fileId));
      expect(part.existsSync(), isTrue);
      expect(part.lengthSync(), 2 * 160);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('an unknown list with a sized head completes without 1A0A once all frames arrive', () async {
      final fileId = 1740000105;
      final fake = _FakePull(
        (_) => [
          _plainHead(fileId, fileSize: 4 * 166),
          ..._plainSlices(4),
          // Deliberately no 1A0A done: the head made the length known.
        ],
      );
      addTearDown(fake.close);

      final path = await fake.pull
          .pullFile(
            OfflineFileEntry(fileId: fileId, sizeBytes: 0),
            timeout: const Duration(milliseconds: 400),
          )
          .timeout(_settleLimit);
      final bytes = await File(path).readAsBytes();

      expect(path, opusPath(fileId));
      expect(bytes.length, 4 * 160);
      for (var seq = 0; seq < 4; seq++) {
        _expectPlainFrame(bytes, seq);
      }
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a timeout with a sized head reports frame coverage rather than unknown size', () async {
      final fileId = 1740000106;
      final sentinel = _sentinel();
      await seedFinal(fileId, sentinel);
      final fake = _FakePull(
        (_) => [
          _plainHead(fileId, fileSize: 4 * 166),
          _plainPacket(0),
          // No done and no remaining frames: the inactivity timeout decides.
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(
        fake.pull.pullFile(
          OfflineFileEntry(fileId: fileId, sizeBytes: 0),
          timeout: const Duration(milliseconds: 250),
        ),
      );

      _expectFailure(error);
      expect(
        error,
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains('1/4 frames'), contains('160/640 bytes')),
        ),
      );
      expect(await File(opusPath(fileId)).readAsBytes(), sentinel);
      final part = File(partPath(fileId));
      expect(part.existsSync(), isTrue);
      expect(part.lengthSync(), 160);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test(
      'a non-multiple head fileSize follows the existing floor conversion',
      () async {
        final fileId = 1740000107;
        const headSize = 3 * 166 + 165;
        expect(OfflineFileEntry.payloadBytesForHeadSize(headSize), 3 * 160);
        final progress = <List<int>>[];
        final fake = _FakePull(
          (_) => [
            _plainHead(fileId, fileSize: headSize),
            ..._plainSlices(4),
            _donePacket(),
          ],
        );
        addTearDown(fake.close);

        final path = await fake.pull
            .pullFile(
              _file(fileId, 1),
              onProgress: (received, expected) =>
                  progress.add([received, expected]),
            )
            .timeout(_settleLimit);
        final bytes = await File(path).readAsBytes();

        expect(bytes.length, 3 * 160);
        for (var seq = 0; seq < 3; seq++) {
          _expectPlainFrame(bytes, seq);
        }
        expect(File(partPath(fileId)).existsSync(), isFalse);
        expect(
          progress.every((entry) => entry[1] == 3 * 160),
          isTrue,
          reason: 'the floor-converted expectation is 3 frames, not 4',
        );
        expect(progress.last, [3 * 160, 3 * 160]);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'out-of-order and duplicate frames under a sized head land at seq*160',
      () async {
        final fileId = 1740000108;
        final fake = _FakePull(
          (_) => [
            _plainHead(fileId, fileSize: 4 * 166),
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

        expect(bytes.length, 4 * 160);
        for (var seq = 0; seq < 4; seq++) {
          _expectPlainFrame(bytes, seq);
        }
        expect(File(partPath(fileId)).existsSync(), isFalse);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test('a late larger head fails closed after early slices were dropped as out of range', () async {
      final fileId = 1740000109;
      final sentinel = _sentinel();
      await seedFinal(fileId, sentinel);
      final fake = _FakePull(
        (_) => [
          _plainHead(fileId, fileSize: 2 * 166),
          _plainPacket(0),
          _plainPacket(1),
          // At this point the expectation is 2 frames, so seq 2 is dropped.
          _plainPacket(2),
          // A late duplicate head grows the expectation to 4 frames, but the
          // dropped seq 2 and never-sent seq 3 cannot be recovered.
          _plainHead(fileId, fileSize: 4 * 166),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(fake.pull.pullFile(_file(fileId, 2)));

      _expectFailure(
        error,
        reason: 'late growth leaves 2 and 3 uncovered; fail closed',
      );
      expect(
        error,
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains('2/4 frames'), contains('320/640 bytes')),
        ),
      );
      expect(await File(opusPath(fileId)).readAsBytes(), sentinel);
      final part = File(partPath(fileId));
      expect(part.existsSync(), isTrue);
      expect(part.lengthSync(), 2 * 160);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test(
      'a late smaller duplicate head never shrinks an expanded expectation',
      () async {
        final fileId = 1740000110;
        final fake = _FakePull(
          (_) => [
            _plainHead(fileId, fileSize: 4 * 166),
            _plainPacket(0),
            _plainPacket(1),
            _plainPacket(2),
            // A smaller duplicate head must not collapse the expectation back
            // to one frame after frames 1..2 were accepted.
            _plainHead(fileId, fileSize: 1 * 166),
            _plainPacket(3),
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
        expect(File(partPath(fileId)).existsSync(), isFalse);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test('a sized duplicate head upgrades an earlier 10-byte head without a fileSize', () async {
      final fileId = 1740000111;
      final fake = _FakePull(
        (_) => [
          _shortHead10(),
          _plainPacket(0),
          _plainHead(fileId, fileSize: 4 * 166),
          _plainPacket(1),
          _plainPacket(2),
          _plainPacket(3),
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
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));
  });

  group('failure isolation and markers', () {
    test('a non-plaintext slice in the expanded range fails closed instead of being ignored', () async {
      final fileId = 1740000112;
      final sentinel = _sentinel();
      await seedFinal(fileId, sentinel);
      final fake = _FakePull(
        (_) => [
          _plainHead(fileId, fileSize: 4 * 166),
          _plainPacket(0),
          // Missing 0xbc marker. It is only validated when seq 1 is inside
          // the head-grown range instead of dropped as out of range.
          _rawPacket(1, 0x00),
          _plainPacket(2),
          _plainPacket(3),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(fake.pull.pullFile(_file(fileId, 1)));

      _expectFailure(
        error,
        reason: 'a corrupt slice inside the grown range is fatal',
      );
      expect(
        error,
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('不是明文音频帧'),
        ),
      );
      expect(await File(opusPath(fileId)).readAsBytes(), sentinel);
      expect(
        File(partPath(fileId)).existsSync(),
        isFalse,
        reason: 'a fatal marker error deletes the .part',
      );
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a truncated trailing slice under a sized head keeps the .part and never renames', () async {
      final fileId = 1740000113;
      final sentinel = _sentinel();
      await seedFinal(fileId, sentinel);
      final fake = _FakePull(
        (_) => [
          _plainHead(fileId, fileSize: 4 * 166),
          _plainPacket(0),
          _partialSlicePacket(1),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(fake.pull.pullFile(_file(fileId, 1)));

      _expectFailure(error);
      expect(
        error,
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('last slice shorter than 160 bytes'),
        ),
      );
      expect(await File(opusPath(fileId)).readAsBytes(), sentinel);
      final part = File(partPath(fileId));
      expect(part.existsSync(), isTrue);
      expect(part.lengthSync(), 160);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a foreign file head with a huge fileSize fails on the id before touching files', () async {
      final fileId = 1740000114;
      final sentinel = _sentinel();
      await seedFinal(fileId, sentinel);
      final fake = _FakePull(
        (_) => [
          _plainHead(
            fileId + 1,
            length: 96,
            fileSize: 1000 * 166,
            tailFill: 0x99,
          ),
          _plainPacket(0),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(fake.pull.pullFile(_file(fileId, 2)));

      _expectFailure(error);
      expect(
        error,
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('设备返回了其他文件'),
        ),
      );
      expect(await File(opusPath(fileId)).readAsBytes(), sentinel);
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a smaller plaintext head does not shrink a larger list when all frames arrive', () async {
      final fileId = 1740000115;
      final fake = _FakePull(
        (_) => [
          _plainHead(fileId, fileSize: 1 * 166),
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

    test(
      'a smaller plaintext head cannot complete from only its own frame count',
      () async {
        final fileId = 1740000116;
        final sentinel = _sentinel();
        await seedFinal(fileId, sentinel);
        final fake = _FakePull(
          (_) => [
            _plainHead(fileId, fileSize: 1 * 166),
            _plainPacket(0),
            _donePacket(),
          ],
        );
        addTearDown(fake.close);

        final error = await _errorOf(fake.pull.pullFile(_file(fileId, 4)));

        _expectFailure(
          error,
          reason:
              'the list still requires 4 frames; the smaller head is ignored',
        );
        expect(
          error,
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('1/4 frames'), contains('160/640 bytes')),
          ),
        );
        expect(await File(opusPath(fileId)).readAsBytes(), sentinel);
        final part = File(partPath(fileId));
        expect(part.existsSync(), isTrue);
        expect(part.lengthSync(), 160);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );
  });

  group('boundaries and interleavings', () {
    test('a 16-byte head has no fileSize field and falls back to the list expectation', () async {
      final fileId = 1740000117;
      final fake = _FakePull(
        (_) => [
          // Bytes 13..15 are garbage: a sub-17-byte head has no fileSize.
          _sub17Head(fileId),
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
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a zero fileSize in a 17-byte plaintext head is not treated as a conflict', () async {
      final fileId = 1740000118;
      final fake = _FakePull(
        (_) => [
          _plainHead(fileId, fileSize: 0),
          ..._plainSlices(3),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final path = await fake.pull
          .pullFile(_file(fileId, 3))
          .timeout(_settleLimit);
      final bytes = await File(path).readAsBytes();

      expect(bytes.length, 3 * 160);
      for (var seq = 0; seq < 3; seq++) {
        _expectPlainFrame(bytes, seq);
      }
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a synchronous burst under a sized head drains every accepted slice before rename', () async {
      const frames = 12;
      final fileId = 1740000119;
      final progress = <List<int>>[];
      final fake = _FakePull(
        (_) => [
          _plainHead(fileId, fileSize: frames * 166),
          ..._plainSlices(frames),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final path = await fake.pull
          .pullFile(
            _file(fileId, 1),
            onProgress: (received, expected) =>
                progress.add([received, expected]),
          )
          .timeout(
            _settleLimit,
            onTimeout: () => fail('the burst was not drained'),
          );
      final bytes = await File(path).readAsBytes();

      expect(bytes.length, frames * 160);
      for (var seq = 0; seq < frames; seq++) {
        _expectPlainFrame(bytes, seq);
      }
      expect(File(partPath(fileId)).existsSync(), isFalse);
      expect(progress.every((entry) => entry[1] == frames * 160), isTrue);
      expect(progress.last, [frames * 160, frames * 160]);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a burst missing one frame under a sized head fails even with exact final length', () async {
      const frames = 12;
      final fileId = 1740000120;
      final sentinel = _sentinel();
      await seedFinal(fileId, sentinel);
      final fake = _FakePull(
        (_) => [
          _plainHead(fileId, fileSize: frames * 166),
          ..._plainSlicesSkipping(frames, 5),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(fake.pull.pullFile(_file(fileId, 1)));

      _expectFailure(
        error,
        reason: 'the burst lacks seq 5 but seq 11 still reaches the exact end',
      );
      expect(
        error,
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains('11/12 frames'), contains('1760/1920 bytes')),
        ),
      );
      expect(await File(opusPath(fileId)).readAsBytes(), sentinel);
      final part = File(partPath(fileId));
      expect(part.existsSync(), isTrue);
      expect(part.lengthSync(), frames * 160);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a failed sized-head pull preserves the old .opus and the retry starts empty', () async {
      final fileId = 1740000121;
      final sentinel = _sentinel();
      await seedFinal(fileId, sentinel);
      final first = _FakePull(
        (_) => [
          _plainHead(fileId, fileSize: 4 * 166),
          _plainPacket(0),
          _donePacket(),
        ],
      );
      addTearDown(first.close);

      final firstError = await _errorOf(first.pull.pullFile(_file(fileId, 1)));
      _expectFailure(firstError);
      expect(
        firstError,
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('1/4 frames'),
        ),
      );
      expect(await File(opusPath(fileId)).readAsBytes(), sentinel);
      expect(File(partPath(fileId)).lengthSync(), 160);

      final second = _FakePull(
        (_) => [
          _plainHead(fileId, fileSize: 4 * 166),
          ..._plainSlices(4),
          _donePacket(),
        ],
      );
      addTearDown(second.close);

      final path = await second.pull
          .pullFile(_file(fileId, 1))
          .timeout(_settleLimit);
      final bytes = await File(path).readAsBytes();

      expect(path, opusPath(fileId));
      expect(bytes.length, 4 * 160);
      for (var seq = 0; seq < 4; seq++) {
        _expectPlainFrame(bytes, seq);
      }
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test(
      'cancel after a partial sized-head transfer stops without publishing',
      () async {
        final fileId = 1740000122;
        final sentinel = _sentinel();
        await seedFinal(fileId, sentinel);
        final packets = StreamController<DecodedPacket>();
        addTearDown(packets.close);
        final writeSeen = Completer<void>();
        final pull = BleFilePull(
          packets: packets.stream,
          write: (_) async {
            if (!writeSeen.isCompleted) writeSeen.complete();
          },
          crypto: DeviceCrypto(),
        );
        var progress = 0;
        final result = pull.pullFile(
          _file(fileId, 1),
          onProgress: (_, _) => progress++,
        );
        await writeSeen.future.timeout(_settleLimit);
        packets.add(_plainHead(fileId, fileSize: 4 * 166));
        packets.add(_plainPacket(0));
        await _until(
          () => progress >= 1,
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
        expect(await File(opusPath(fileId)).readAsBytes(), sentinel);
        expect(File(partPath(fileId)).existsSync(), isFalse);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test('a link drop after a partial sized-head transfer cancels instead of publishing', () async {
      final fileId = 1740000123;
      final sentinel = _sentinel();
      await seedFinal(fileId, sentinel);
      final packets = StreamController<DecodedPacket>();
      addTearDown(packets.close);
      final writeSeen = Completer<void>();
      var valid = true;
      final pull = BleFilePull(
        packets: packets.stream,
        write: (_) async {
          if (!writeSeen.isCompleted) writeSeen.complete();
        },
        crypto: DeviceCrypto(),
      );
      var progress = 0;
      final result = pull.pullFile(
        _file(fileId, 1),
        stillValid: () => valid,
        onProgress: (_, _) => progress++,
      );
      await writeSeen.future.timeout(_settleLimit);
      packets.add(_plainHead(fileId, fileSize: 4 * 166));
      packets.add(_plainPacket(0));
      await _until(
        () => progress >= 1,
        reason: 'seq 0 landed before the link drop',
      );

      valid = false;

      await expectLater(
        result.timeout(
          const Duration(seconds: 2),
          onTimeout: () => fail('link loss did not stop the pull promptly'),
        ),
        throwsA(isA<BleFilePullCancelled>()),
      );
      expect(await File(opusPath(fileId)).readAsBytes(), sentinel);
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('an encrypted head with a larger declared size still fails closed on truncated ciphertext', () async {
      final fileId = 1740000124;
      final sentinel = _sentinel();
      await seedFinal(fileId, sentinel);
      final crypto = _cryptoWithSession();
      final transfer = _encryptedTransfer(
        crypto: crypto,
        fileId: fileId,
        headFrames: 4,
        frames: 2,
      );
      final fake = _FakePull((_) => transfer.packets, crypto: crypto);
      addTearDown(fake.close);

      final error = await _errorOf(fake.pull.pullFile(_file(fileId, 1)));

      _expectFailure(
        error,
        reason: 'two encrypted frames cannot satisfy a four-frame head',
      );
      expect(
        error,
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains('2/4 frames'), contains('320/640 bytes')),
        ),
      );
      expect(await File(opusPath(fileId)).readAsBytes(), sentinel);
      final part = File(partPath(fileId));
      expect(part.existsSync(), isTrue);
      expect(part.lengthSync(), 2 * 160);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('unknown-size 10-byte-head pulls still require 1A0A and contiguous coverage', () async {
      final completeId = 1740000125;
      final completeFake = _FakePull(
        (_) => [
          _shortHead10(),
          _plainPacket(0),
          _plainPacket(1),
          _donePacket(),
        ],
      );
      addTearDown(completeFake.close);

      final completePath = await completeFake.pull
          .pullFile(OfflineFileEntry(fileId: completeId, sizeBytes: 0))
          .timeout(_settleLimit);
      final completeBytes = await File(completePath).readAsBytes();
      expect(completeBytes.length, 2 * 160);
      _expectPlainFrame(completeBytes, 0);
      _expectPlainFrame(completeBytes, 1);
      expect(File(partPath(completeId)).existsSync(), isFalse);

      final gapId = 1740000126;
      final gapSentinel = _sentinel();
      await seedFinal(gapId, gapSentinel);
      final gapFake = _FakePull(
        (_) => [
          _shortHead10(),
          _plainPacket(0),
          _plainPacket(2),
          _donePacket(),
        ],
      );
      addTearDown(gapFake.close);

      final error = await _errorOf(
        gapFake.pull.pullFile(OfflineFileEntry(fileId: gapId, sizeBytes: 0)),
      );

      _expectFailure(
        error,
        reason: 'an unknown size still requires contiguous seq coverage',
      );
      expect(
        error,
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('non-contiguous frames'),
        ),
      );
      expect(await File(opusPath(gapId)).readAsBytes(), gapSentinel);
      final gapPart = File(partPath(gapId));
      expect(gapPart.existsSync(), isTrue);
      expect(gapPart.lengthSync(), 3 * 160);
    }, timeout: const Timeout(Duration(seconds: 20)));
  });
}

// ── Harness ───────────────────────────────────────────────────────────────

String _exportsPath(Directory directory) =>
    '${directory.path}/AnkerRecorder/exports';

String _opusPath(Directory directory, int fileId) =>
    '${_exportsPath(directory)}/$fileId.opus';

String _partPath(Directory directory, int fileId) =>
    '${_exportsPath(directory)}/$fileId.opus.part';

Future<void> _seedFinal(
  Directory directory,
  int fileId,
  List<int> bytes,
) async {
  await Directory(_exportsPath(directory)).create(recursive: true);
  await File(_opusPath(directory, fileId)).writeAsBytes(bytes);
}

List<int> _sentinel() => List<int>.generate(37, (i) => (0xA0 + i) & 0xFF);

class _FakePull {
  _FakePull(this._script, {DeviceCrypto? crypto})
    : crypto = crypto ?? DeviceCrypto() {
    pull = BleFilePull(
      packets: _packets.stream,
      write: _onWrite,
      crypto: this.crypto,
    );
  }

  final List<DecodedPacket> Function(int requestedFileId) _script;
  final DeviceCrypto crypto;
  final StreamController<DecodedPacket> _packets =
      StreamController<DecodedPacket>();
  final List<Uint8List> writes = <Uint8List>[];
  late final BleFilePull pull;

  Future<void> _onWrite(List<int> frame) async {
    final raw = Uint8List.fromList(frame);
    writes.add(raw);
    if (raw.length <= 8 ||
        raw[5] != RxCmd.transportType ||
        raw[6] != RxCmd.fileHeadId) {
      return;
    }
    for (final packet in _script(readU32Le(raw, 13))) {
      _packets.add(packet);
    }
  }

  Future<void> close() => _packets.close();
}

OfflineFileEntry _file(int fileId, int frames) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

DecodedPacket _packet(int commandId, Uint8List raw) => DecodedPacket(
  raw: raw,
  statusByte: 1,
  cmdType: RxCmd.transportType,
  cmdId: commandId,
  payload: Uint8List(0),
);

/// A 10-byte short head: plaintext, with no fileId or fileSize field.
DecodedPacket _shortHead10() => _packet(RxCmd.fileHeadId, Uint8List(10));

/// A plaintext head of [length] >= 17 bytes carrying fileId and fileSize.
DecodedPacket _plainHead(
  int fileId, {
  int length = 17,
  int fileSize = 0,
  int tailFill = 0,
}) {
  assert(length >= 17);
  final raw = Uint8List(length);
  raw.setRange(9, 13, u32Le(fileId));
  raw.setRange(13, 17, u32Le(fileSize));
  if (length > 17 && tailFill != 0) {
    raw.fillRange(17, length, tailFill);
  }
  return _packet(RxCmd.fileHeadId, raw);
}

/// A 16-byte head: below the fileSize boundary, with garbage at bytes 13..15.
DecodedPacket _sub17Head(int fileId) {
  final raw = Uint8List(16);
  raw.setRange(9, 13, u32Le(fileId));
  raw.fillRange(13, 16, 0xFF);
  return _packet(RxCmd.fileHeadId, raw);
}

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

List<DecodedPacket> _plainSlices(int count) => [
  for (var seq = 0; seq < count; seq++) _plainPacket(seq),
];

List<DecodedPacket> _plainSlicesSkipping(int count, int missing) => [
  for (var seq = 0; seq < count; seq++)
    if (seq != missing) _plainPacket(seq),
];

DecodedPacket _rawPacket(int seq, int byte) => _packet(
  RxCmd.fileSliceId,
  _sliceFrame(seq, Uint8List(160)..fillRange(0, 160, byte)),
);

/// A data slice packet too short to hold a full 160-byte frame.
DecodedPacket _partialSlicePacket(int seq) {
  final raw = Uint8List(30);
  raw.setRange(9, 13, u32Le(seq));
  raw.fillRange(14, 30, 0x5a);
  return _packet(RxCmd.fileSliceId, raw);
}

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

Future<void> _until(bool Function() ready, {String? reason}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 4));
  while (!ready() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(ready(), isTrue, reason: reason ?? 'condition was not reached');
}

Future<Object?> _errorOf(
  Future<String> future, {
  Duration limit = _settleLimit,
}) async {
  try {
    await future.timeout(limit, onTimeout: () => throw const _HarnessTimeout());
    return null;
  } catch (error) {
    return error;
  }
}

class _HarnessTimeout implements Exception {
  const _HarnessTimeout();
}

void _expectFailure(Object? error, {String? reason}) {
  expect(error, isNotNull, reason: reason);
  expect(
    error,
    isNot(isA<_HarnessTimeout>()),
    reason: 'the pull hung instead of failing on its own',
  );
}

// ── Deterministic device-side crypto ─────────────────────────────────────

DeviceCrypto _cryptoWithSession() {
  final crypto = DeviceCrypto();
  final appPublicKey = Uint8List.fromList(crypto.ensureKeyPair());
  final shared = crypto.computeEcdhShared(appPublicKey);
  expect(shared, isNotNull);
  expect(
    crypto.completeHandshake(
      devicePublicKey: appPublicKey,
      deviceSharedKey: shared!,
    ),
    isTrue,
  );
  expect(crypto.sessionKey, isNotNull);
  return crypto;
}

DecodedPacket _keyedHeadPacket(
  int fileId, {
  int fileSize = 0,
  Uint8List? nonce,
  Uint8List? encryptedFileKey,
  Uint8List? sessionNonce,
}) {
  final raw = Uint8List(97);
  raw.setRange(9, 13, u32Le(fileId));
  raw.setRange(13, 17, u32Le(fileSize));
  if (nonce != null) raw.setRange(17, 33, nonce);
  if (encryptedFileKey != null) raw.setRange(33, 79, encryptedFileKey);
  if (sessionNonce != null) raw.setRange(79, 95, sessionNonce);
  return _packet(RxCmd.fileHeadId, raw);
}

({List<DecodedPacket> packets, Uint8List plain}) _encryptedTransfer({
  required DeviceCrypto crypto,
  required int fileId,
  required int headFrames,
  required int frames,
}) {
  final fileKey = Uint8List.fromList(List.generate(32, (i) => 0x30 + i));
  final nonce = Uint8List.fromList(List.generate(16, (i) => i));
  final sessionNonce = Uint8List.fromList(List.generate(16, (i) => 0x50 + i));
  final keyBlock = Uint8List.fromList([
    ...utf8.encode(DeviceCrypto.fileKeyMagic),
    ...fileKey,
  ]);
  // AES-CTR is symmetric: encrypting with the session key produces the
  // encryptedFileKey the device would send.
  final encryptedFileKey = DeviceCrypto.aesCtrDecrypt(
    data: keyBlock,
    key: crypto.sessionKey!,
    iv: sessionNonce,
  );
  expect(encryptedFileKey, isNotNull);
  final decryptor = AesCtrStreamDecrypt(fileKey: fileKey, nonce: nonce);

  final packets = <DecodedPacket>[
    _keyedHeadPacket(
      fileId,
      fileSize: headFrames * OfflineFileEntry.transportBytesPerFrame,
      nonce: nonce,
      encryptedFileKey: encryptedFileKey,
      sessionNonce: sessionNonce,
    ),
  ];
  final plain = <int>[];
  for (var seq = 0; seq < frames; seq++) {
    final frame = Uint8List(160);
    frame[0] = 0x10 + seq;
    for (var i = 1; i < 160; i++) {
      frame[i] = (seq * 13 + i) & 0xFF;
    }
    plain.addAll(frame);
    final cipher = decryptor.decryptChunk(frame, seq);
    expect(cipher, isNotNull);
    packets.add(_packet(RxCmd.fileSliceId, _sliceFrame(seq, cipher!)));
  }
  packets.add(_donePacket());
  return (packets: packets, plain: Uint8List.fromList(plain));
}
