// Gate: offline BLE pull data integrity + local export completeness.
//
// Fully offline: fake packet streams, fake BLE, and a temp export directory
// (path_provider is mocked). No real device, no ports, no long production
// timers. The pull contract under test is the design below:
//
//  * nothing is written before this file's 1A07 head (slices are dropped);
//  * a 97 B head must unwrap its file key or the pull fails closed — a 97 B
//    head is never written as plaintext, ciphertext never reaches a .opus;
//  * plaintext is only a short (<97 B) head plus per-frame 0xbc;
//  * bytes land in <fileId>.opus.part (truncated at start), are placed at
//    seq*160, and become <fileId>.opus only when every seq in
//    [0, expectedFrames) is covered AND the final length is exact;
//  * 1A0A is optional when the length is known, required when it is not;
//  * incomplete pulls keep the .part, undecryptable ones delete it.
//
// Local export completeness is exercised through the controller: a 12-byte
// RIFF/WAVE and a 19-of-20-frame .opus must be re-downloaded, an exact 3200 B
// .opus must not.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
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
    directory = await Directory.systemTemp.createTemp('ble-pull-');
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

  group('offline BLE pull integrity', () {
    test('a contiguous transfer yields exactly the listed payload bytes', () async {
      final fileId = 1700000101;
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

      expect(fake.writes, hasLength(1));
      expect(fake.writes.single[6], RxCmd.fileHeadId);
      expect(readU32Le(fake.writes.single, 13), fileId);
      expect(bytes.length, 4 * 160);
      for (var seq = 0; seq < 4; seq++) {
        _expectPlainFrame(bytes, seq);
      }
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('out-of-order and duplicated seqs land at seq*160', () async {
      final fileId = 1700000102;
      // 3 frames; seq 2 arrives first and seq 1 twice.
      final fake = _FakePull(
        (_) => [
          _shortHeadPacket(),
          _plainPacket(2),
          _plainPacket(0),
          _plainPacket(1),
          _plainPacket(1),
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
    }, timeout: const Timeout(Duration(seconds: 20)));

    test(
      'duplicated early seqs cannot complete a 20-frame pull before the tail',
      () async {
        final fileId = 1700000117;
        // seq 0..9 arrive twice before the real 10..19. Counting duplicate
        // packets as coverage would complete a 1600 B file and then drop every
        // tail frame.
        final fake = _FakePull(
          (_) => [
            _shortHeadPacket(),
            ..._plainSlices(10),
            ..._plainSlices(10),
          ],
        );
        addTearDown(fake.close);

        var processedSlices = 0;
        var settled = false;
        final result = fake.pull
            .pullFile(
              _file(fileId, 20),
              onProgress: (_, _) => processedSlices++,
            )
            .whenComplete(() => settled = true);

        await _until(
          () => settled || processedSlices == 20,
          reason: 'the duplicated first ten seqs were processed',
        );
        // Give an implementation that counts duplicates as coverage the same
        // turn to finish; the correct one stays in its 80 ms wait loop.
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(
          settled,
          isFalse,
          reason: '20 duplicated packets only cover 10 of 20 seqs',
        );
        expect(processedSlices, 20);
        expect(
          File(partPath(fileId)).lengthSync(),
          10 * 160,
          reason: 'duplicates must not grow the file past seq 9',
        );
        expect(File(opusPath(fileId)).existsSync(), isFalse);

        for (var seq = 10; seq < 20; seq++) {
          fake.emit(_plainPacket(seq));
        }
        fake.emit(_donePacket());

        final path = await result.timeout(_settleLimit);
        final bytes = await File(path).readAsBytes();
        expect(bytes.length, 20 * 160);
        for (var seq = 0; seq < 20; seq++) {
          _expectPlainFrame(bytes, seq);
        }
        expect(File(partPath(fileId)).existsSync(), isFalse);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test('a missing seq fails the pull and keeps the .part', () async {
      final fileId = 1700000103;
      final fake = _FakePull(
        (_) => [
          _shortHeadPacket(),
          _plainPacket(0),
          _plainPacket(1),
          _plainPacket(3),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(
        fake.pull.pullFile(_file(fileId, 4)),
      );

      _expectFailure(
        error,
        reason: '4 frames with seq 2 missing must fail',
      );
      expect(File(opusPath(fileId)).existsSync(), isFalse);
      expect(
        File(partPath(fileId)).existsSync(),
        isTrue,
        reason: 'incomplete coverage is unverified data, keep the .part',
      );
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a missing middle seq fails even when the total length is exact', () async {
      final fileId = 1700000118;
      // 20 slice packets, but seq 10 is absent and seq 20 is out of range, so
      // 19 of 20 frames are covered. The highest real seq still extends the
      // sparse .part to the exact 3200 B: only coverage, not byte length, can
      // distinguish this from a complete transfer (a 95% rule would accept it).
      final fake = _FakePull(
        (_) => [
          _shortHeadPacket(),
          ..._plainSlices(10),
          for (var seq = 11; seq <= 20; seq++) _plainPacket(seq),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(
        fake.pull.pullFile(_file(fileId, 20)),
      );

      _expectFailure(
        error,
        reason: '20 packets with seq 10 missing must fail',
      );
      expect(error, isA<StateError>());
      expect(
        error.toString(),
        contains('19/20 frames'),
        reason: 'the rejection must name the missing seq coverage',
      );
      expect(
        error.toString(),
        isNot(contains('3200/3200 bytes')),
        reason: 'the byte total is exact; this is not a short-transfer error',
      );
      final part = File(partPath(fileId));
      expect(
        part.lengthSync(),
        20 * 160,
        reason: 'seq 19 made the sparse .part exactly 3200 B',
      );
      expect(File(opusPath(fileId)).existsSync(), isFalse);
      expect(part.existsSync(), isTrue, reason: 'keep unverified bytes');
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('19 of 20 frames is not accepted by a 95% threshold', () async {
      final fileId = 1700000104;
      final fake = _FakePull(
        (_) => [
          _shortHeadPacket(),
          ..._plainSlices(19),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(
        fake.pull.pullFile(_file(fileId, 20)),
      );

      _expectFailure(
        error,
        reason: '3040/3200 bytes must not be "done"',
      );
      expect(File(opusPath(fileId)).existsSync(), isFalse);
      expect(File(partPath(fileId)).existsSync(), isTrue);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a 97 B head with a zero key fails closed', () async {
      final fileId = 1700000105;
      final fake = _FakePull(
        (_) => [
          _keyedHeadPacket(fileId, fileSize: 2 * 166),
          _rawPacket(0, 0x00),
          _rawPacket(1, 0x00),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(
        fake.pull.pullFile(_file(fileId, 2)),
      );

      _expectFailure(
        error,
        reason: 'a 97 B head must never fall back to plaintext',
      );
      expect(File(opusPath(fileId)).existsSync(), isFalse);
      expect(
        File(partPath(fileId)).existsSync(),
        isFalse,
        reason: 'an undecryptable head is not resumable data',
      );
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a non-zero key head without a session fails closed', () async {
      final fileId = 1700000106;
      final fake = _FakePull(
        (_) => [
          _keyedHeadPacket(
            fileId,
            fileSize: 2 * 166,
            encryptedFileKey: Uint8List(46)..fillRange(0, 46, 0x11),
          ),
          _rawPacket(0, 0x00),
          _rawPacket(1, 0x00),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(
        fake.pull.pullFile(_file(fileId, 2)),
      );

      _expectFailure(error);
      expect(
        File(opusPath(fileId)).existsSync(),
        isFalse,
        reason: 'the final .opus must not contain ciphertext',
      );
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('plaintext without a per-frame 0xbc marker fails', () async {
      final fileId = 1700000107;
      final fake = _FakePull(
        (_) => [
          _shortHeadPacket(),
          _rawPacket(0, 0x00),
          _rawPacket(1, 0x00),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(
        fake.pull.pullFile(_file(fileId, 2)),
      );

      _expectFailure(error);
      expect(File(opusPath(fileId)).existsSync(), isFalse);
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a head for another file aborts without leaving files', () async {
      final fileId = 1700000108;
      final fake = _FakePull(
        (_) => [
          _keyedHeadPacket(fileId + 1, fileSize: 2 * 166),
          _plainPacket(0),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(
        fake.pull.pullFile(_file(fileId, 2)),
      );

      _expectFailure(error);
      expect(
        error,
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('设备返回了其他文件'),
        ),
        reason: 'a keyed mismatch must fail on the id, not on key init',
      );
      expect(File(opusPath(fileId)).existsSync(), isFalse);
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a short head for another file aborts without leaving files', () async {
      final fileId = 1700000116;
      final fake = _FakePull(
        (_) => [
          _shortHeadPacketFor(fileId + 1),
          _plainPacket(0),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(
        fake.pull.pullFile(_file(fileId, 2)),
      );

      _expectFailure(error);
      expect(
        error,
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('设备返回了其他文件'),
        ),
        reason: 'the fileId at bytes 9..13 must be checked even for short heads',
      );
      expect(File(opusPath(fileId)).existsSync(), isFalse);
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('slices that arrive before the head are not written', () async {
      final fileId = 1700000109;
      final fake = _FakePull(
        (_) => [
          // A stale/speculative seq 0 before this file's head.
          _rawPacket(0, 0xAA),
          _shortHeadPacket(),
          _plainPacket(0),
          _plainPacket(1),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final path = await fake.pull
          .pullFile(_file(fileId, 2))
          .timeout(_settleLimit);
      final bytes = await File(path).readAsBytes();

      expect(
        bytes.length,
        2 * 160,
        reason: 'the pre-head slice must not be appended',
      );
      _expectPlainFrame(bytes, 0);
      _expectPlainFrame(bytes, 1);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a stale .part is truncated by the next pull', () async {
      final fileId = 1700000110;
      await Directory(exportsPath()).create(recursive: true);
      await File(partPath(fileId)).writeAsBytes(List.filled(5000, 0xEE));

      final fake = _FakePull(
        (_) => [
          _shortHeadPacket(),
          _plainPacket(0),
          _plainPacket(1),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final path = await fake.pull
          .pullFile(_file(fileId, 2))
          .timeout(_settleLimit);

      expect(await File(path).length(), 2 * 160);
      expect(File(partPath(fileId)).existsSync(), isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('full coverage succeeds without 1A0A when the length is known', () async {
      final fileId = 1700000111;
      final fake = _FakePull(
        (_) => [
          _shortHeadPacket(),
          _plainPacket(0),
          _plainPacket(1),
        ],
      );
      addTearDown(fake.close);

      final path = await fake.pull
          .pullFile(
            _file(fileId, 2),
            timeout: const Duration(seconds: 2),
          )
          .timeout(_settleLimit);

      expect(await File(path).length(), 2 * 160);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('an unknown length without 1A0A stays unverified', () async {
      final fileId = 1700000112;
      final fake = _FakePull(
        (_) => [
          _shortHeadPacket(),
          _plainPacket(0),
          _plainPacket(1),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(
        fake.pull.pullFile(
          OfflineFileEntry(fileId: fileId, sizeBytes: 0),
          timeout: const Duration(milliseconds: 250),
        ),
      );

      _expectFailure(
        error,
        reason: 'no size and no 1A0A means unverified',
      );
      expect(File(opusPath(fileId)).existsSync(), isFalse);
      expect(
        File(partPath(fileId)).existsSync(),
        isTrue,
        reason: 'unverified data must stay in the .part',
      );
      expect(await File(partPath(fileId)).length(), 2 * 160);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('an encrypted head with a live session writes exact plaintext', () async {
      final fileId = 1700000113;
      final crypto = _cryptoWithSession();
      final transfer = _encryptedTransfer(
        crypto: crypto,
        fileId: fileId,
        headFrames: 4,
        frames: 4,
      );
      final fake = _FakePull((_) => transfer.packets, crypto: crypto);
      addTearDown(fake.close);

      final path = await fake.pull
          .pullFile(_file(fileId, 4))
          .timeout(_settleLimit);

      expect(
        await File(path).readAsBytes(),
        transfer.plain,
        reason: 'decrypted frames must be written byte-for-byte',
      );
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a head fileSize above the list extends the expected length', () async {
      final fileId = 1700000114;
      final crypto = _cryptoWithSession();
      // The list reports one frame, the head four.
      final transfer = _encryptedTransfer(
        crypto: crypto,
        fileId: fileId,
        headFrames: 4,
        frames: 4,
      );
      final fake = _FakePull((_) => transfer.packets, crypto: crypto);
      addTearDown(fake.close);

      final path = await fake.pull
          .pullFile(_file(fileId, 1))
          .timeout(_settleLimit);

      expect(await File(path).length(), 4 * 160);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a head fileSize below the list does not shrink the pull', () async {
      final fileId = 1700000115;
      final crypto = _cryptoWithSession();
      // The list reports four frames, the head one.
      final transfer = _encryptedTransfer(
        crypto: crypto,
        fileId: fileId,
        headFrames: 1,
        frames: 4,
      );
      final fake = _FakePull((_) => transfer.packets, crypto: crypto);
      addTearDown(fake.close);

      final path = await fake.pull
          .pullFile(_file(fileId, 4))
          .timeout(_settleLimit);

      expect(
        await File(path).length(),
        4 * 160,
        reason: 'the list payload is a lower bound, not the head size',
      );
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('the 1A/07 guard is re-evaluated at the head of the wire', () async {
      final fileId = 1700000116;
      final packets = StreamController<DecodedPacket>();
      addTearDown(packets.close);
      var valid = true;
      var transportStarts = 0;
      var guardedCalls = 0;
      final pull = BleFilePull(
        packets: packets.stream,
        write: (_) async {
          fail('the guarded seam must be used');
        },
        writeGuarded: (frame, stillValid) async {
          guardedCalls++;
          // What the arbiter does when the frame becomes head.
          expect(stillValid(), isTrue, reason: 'still valid at submission');
          valid = false; // a live takeover bumps the generation
          if (!stillValid()) {
            throw const BleFilePullCancelled();
          }
          fail('a stale pull 1A/07 must never be written');
        },
        crypto: DeviceCrypto(),
      );

      await expectLater(
        pull.pullFile(
          _file(fileId, 2),
          stillValid: () => valid,
          onTransportStart: () => transportStarts++,
        ),
        throwsA(isA<BleFilePullCancelled>()),
      );
      expect(guardedCalls, 1);
      expect(
        transportStarts,
        1,
        reason: 'onTransportStart fires right before the guarded submission',
      );
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a pull invalidated before its 1A/07 never marks the transport live',
        () async {
      final fileId = 1700000117;
      final packets = StreamController<DecodedPacket>();
      addTearDown(packets.close);
      var transportStarts = 0;
      final pull = BleFilePull(
        packets: packets.stream,
        write: (_) async {
          fail('no 1A/07 may be written');
        },
        writeGuarded: (frame, stillValid) async {
          fail('no 1A/07 may be submitted');
        },
        crypto: DeviceCrypto(),
      );

      await expectLater(
        pull.pullFile(
          _file(fileId, 2),
          stillValid: () => false,
          onTransportStart: () => transportStarts++,
        ),
        throwsA(isA<BleFilePullCancelled>()),
      );
      expect(
        transportStarts,
        0,
        reason: 'a pull cancelled before the write is not a live transport',
      );
    }, timeout: const Timeout(Duration(seconds: 20)));
  });

  group('local export completeness', () {
    late _Ble ble;
    late RecorderController controller;

    setUp(() {
      ble = _Ble();
      controller = RecorderController(loadPersistedState: false, ble: ble)
        ..connected = true
        ..encryptReady = true
        ..phase = AppPhase.ready;
    });

    tearDown(() async {
      controller.autoRealtime = false;
      ble.finish();
      await _until(
        () =>
            !controller.autoTransferActive &&
            controller.downloadingFileId == null,
        reason: 'auto transfer did not settle',
      );
      await Future<void>.delayed(const Duration(milliseconds: 250));
      controller.dispose();
      await Future<void>.delayed(Duration.zero);
    });

    test(
      'a 12-byte RIFF/WAVE local file is incomplete and is downloaded again',
      () async {
        final exports = await Directory(exportsPath()).create(recursive: true);
        await File('${exports.path}/101.wav').writeAsBytes(const <int>[
          0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00, // "RIFF" + size
          0x57, 0x41, 0x56, 0x45, // "WAVE"
        ]);
        ble.responseFrames = 1;

        await controller.listFiles();
        ble.filePage([101], listSize: 20);

        await _until(
          () => ble.downloads.isNotEmpty,
          reason: 'a duration-less WAV must not count as a complete export',
        );
        expect(ble.downloads, [101]);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      '19 of 20 local Opus frames are incomplete and are downloaded again',
      () async {
        final exports = await Directory(exportsPath()).create(recursive: true);
        await File(
          '${exports.path}/102.opus',
        ).writeAsBytes(List.filled(19 * 160, 0));
        ble.responseFrames = 20;

        await controller.listFiles();
        ble.filePage([102], listSize: 20 * 20);

        await _until(
          () => ble.downloads.isNotEmpty,
          reason: '3040 B must not count as a complete 3200 B export',
        );
        expect(ble.downloads, [102]);
        await _until(
          () =>
              File('${exports.path}/102.opus').existsSync() &&
              File('${exports.path}/102.opus').lengthSync() == 20 * 160,
          reason: 'the pull must replace the truncated export with 3200 B',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test('an exact local Opus export is not downloaded again', () async {
      final exports = await Directory(exportsPath()).create(recursive: true);
      await File(
        '${exports.path}/103.opus',
      ).writeAsBytes(List.filled(20 * 160, 0));

      await controller.listFiles();
      ble.filePage([103], listSize: 20 * 20);
      await Future<void>.delayed(const Duration(milliseconds: 1200));

      expect(ble.downloads, isEmpty);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test(
      'a length-exact .opus.bin is not a complete local export',
      () async {
        final exports = await Directory(exportsPath()).create(recursive: true);
        await File(
          '${exports.path}/104.opus.bin',
        ).writeAsBytes(List.filled(20 * 160, 0x33));
        ble.responseFrames = 20;

        await controller.listFiles();
        ble.filePage([104], listSize: 20 * 20);

        await _until(
          () => ble.downloads.isNotEmpty,
          reason:
              'raw .opus.bin is an undecrypted fallback, never proof that a '
              'playable local copy exists',
        );
        expect(ble.downloads, [104]);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'a manual download ignores a length-exact .opus.bin',
      () async {
        final exports = await Directory(exportsPath()).create(recursive: true);
        await File(
          '${exports.path}/105.opus.bin',
        ).writeAsBytes(List.filled(20 * 160, 0x33));
        ble.responseFrames = 20;
        controller.autoRealtime = false;

        // Populate the local catalog exactly as the app does on startup, then
        // wait for the raw fallback to be registered in `localPathsByFileId`.
        await controller.refreshLocalFiles();
        await _until(
          () => controller.localPathFor(105) != null,
          reason: 'the .opus.bin was registered by the local catalog scan',
        );
        expect(
          controller.hasLocalExportCopy(105),
          isFalse,
          reason:
              'the raw fallback must not hide the manual re-download action',
        );

        await controller.downloadFileOverBle(
          OfflineFileEntry(fileId: 105, sizeBytes: 20 * 20),
        );

        expect(
          ble.downloads,
          [105],
          reason:
              'a manual download must replace the raw fallback with a '
              'playable .opus instead of reporting "already downloaded"',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );
  });
}

// ── Offline pull harness ──────────────────────────────────────────────────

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
    final requestedId = readU32Le(raw, 13);
    for (final packet in _script(requestedId)) {
      _packets.add(packet);
    }
  }

  /// Emit a packet outside the initial script, e.g. to delay the real tail
  /// frames until a test has observed the still-waiting pull.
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
DecodedPacket _shortHeadPacket() =>
    _packet(RxCmd.fileHeadId, Uint8List(10));

/// A 17 B short head that still carries a fileId at bytes 9..13.
DecodedPacket _shortHeadPacketFor(int fileId) {
  final raw = Uint8List(17);
  raw.setRange(9, 13, u32Le(fileId));
  return _packet(RxCmd.fileHeadId, raw);
}

DecodedPacket _donePacket() => _packet(RxCmd.fileDoneId, Uint8List(10));

/// 97 B 1A07 head. Omitted key material is all zero.
DecodedPacket _keyedHeadPacket(
  int fileId, {
  int fileSize = 0,
  Uint8List? nonce,
  Uint8List? encryptedFileKey,
  Uint8List? sessionNonce,
}) => _packet(
  RxCmd.fileHeadId,
  _keyedHead(
    fileId,
    fileSize: fileSize,
    nonce: nonce,
    encryptedFileKey: encryptedFileKey,
    sessionNonce: sessionNonce,
  ),
);

Uint8List _keyedHead(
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
  return raw;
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

DecodedPacket _rawPacket(int seq, int byte) =>
    _packet(RxCmd.fileSliceId, _rawSlice(seq, byte));

Uint8List _rawSlice(int seq, int byte) =>
    _sliceFrame(seq, Uint8List(160)..fillRange(0, 160, byte));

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

// ── Deterministic device-side crypto ─────────────────────────────────────

/// Establishes a real ECDH session on an otherwise offline [DeviceCrypto].
///
/// The "device" public key is the app key itself and the device shared secret
/// is read back through [DeviceCrypto.computeEcdhShared], so the handshake
/// exercises the production HKDF path without any pointycastle setup here.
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

/// Builds a valid encrypted 1A07 head plus AES-CTR slices and the plaintext
/// those slices must decrypt to.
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
    // Deliberately not 0xbc: the 0xbc heuristic belongs to plaintext mode.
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

// ── Controller harness ───────────────────────────────────────────────────

Future<void> _until(bool Function() ready, {String? reason}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 4));
  while (!ready() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(
    ready(),
    isTrue,
    reason: reason ?? 'BLE operation did not reach the expected state',
  );
}

class _Ble extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final downloads = <int>[];
  int responseFrames = 1;

  /// Device file list page (1B/0E). [listSize] is 20 units per frame.
  void filePage(List<int> ids, {int listSize = 20}) {
    final data = ByteData(2 + ids.length * 12)
      ..setUint16(0, ids.length, Endian.little);
    for (var i = 0; i < ids.length; i++) {
      data.setUint32(2 + i * 12, ids[i], Endian.little);
      data.setUint32(6 + i * 12, ids[i] + 1, Endian.little);
      data.setUint32(10 + i * 12, listSize, Endian.little);
    }
    _packets.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1B,
        cmdId: 0x0E,
        payload: data.buffer.asUint8List(),
      ),
    );
  }

  /// Lets a pending pull finish so [RecorderController.dispose] is safe.
  void finish() {
    _emit(RxCmd.fileSliceId, _plainFrame(0));
    _emit(RxCmd.fileDoneId, Uint8List(10));
  }

  void _emit(int id, Uint8List raw) => _packets.add(
    DecodedPacket(
      raw: raw,
      statusByte: 1,
      cmdType: RxCmd.transportType,
      cmdId: id,
      payload: Uint8List(0),
    ),
  );

  @override
  Stream<DecodedPacket> get packets => _packets.stream;
  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();
  @override
  Stream<bool> get connectionState => const Stream.empty();
  @override
  Stream<String> get logs => const Stream.empty();
  @override
  bool get isConnected => true;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (frame.length <= 8 ||
        frame[5] != RxCmd.transportType ||
        frame[6] != RxCmd.fileHeadId) {
      return;
    }
    final raw = Uint8List.fromList(frame);
    downloads.add(readU32Le(raw, 13));
    _emit(RxCmd.fileHeadId, Uint8List(10));
    for (var seq = 0; seq < responseFrames; seq++) {
      _emit(RxCmd.fileSliceId, _plainFrame(seq));
    }
    _emit(RxCmd.fileDoneId, Uint8List(10));
  }

  @override
  Future<void> dispose() => _packets.close();
}
