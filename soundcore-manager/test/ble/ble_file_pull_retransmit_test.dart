// Offline BLE pull: short-head file id validation and retransmit handling.
//
// A plaintext short 1A/07 head carries the requested file id at bytes 9..13 as
// soon as it is at least 13 bytes long. The declared transport size at bytes
// 13..17 is only readable when the head is at least 17 bytes long; partial
// bytes must not be read as a size. A rejected head writes no bytes and leaves
// the requested export untouched.
//
// Slices can be retransmitted:
//  * an identical retransmit of an accepted slice is idempotent: the bytes are
//    unchanged and progress still reports the same counters once;
//  * a different-content retransmit of an accepted slice aborts the export,
//    cleans the attempt temp and keeps an existing export byte-identical;
//  * a duplicate of an already covered slice that has fallen out of the
//    bounded retransmit window is dropped without rewriting the original
//    bytes and without failing the transfer.
//
// Fully offline: scripted packet streams, a fake transport write, and an
// isolated temp directory via a mocked path_provider channel. No device, no
// ports.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/ble/ble_error_text.dart';
import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
const _settleLimit = Duration(seconds: 30);
const _frameBytes = OfflineFileEntry.payloadBytesPerFrame;

/// Retransmit window of the BLE pull: 4096 frames, matching Wi-Fi and the
/// realtime stream.
const _retransmitWindow = 4096;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  String exportsPath() => '${directory.path}/AnkerRecorder/exports';
  String opusPath(int fileId) => '${exportsPath()}/$fileId.opus';
  String partPath(int fileId) => '${exportsPath()}/$fileId.opus.part';

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('ble-retransmit-');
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

  group('short head file id validation', () {
    for (var length = 13; length <= 16; length++) {
      test(
        'a $length-byte short head carrying a foreign id is rejected before '
        'any bytes are written',
        () async {
          final fileId = 1780000100 + length;
          final foreignId = fileId + 10;
          final raw = Uint8List(length)..setRange(9, 13, u32Le(foreignId));
          final fake = _FakePull(
            (_) => [
              _packet(RxCmd.fileHeadId, raw),
              _plainPacket(0),
              _plainPacket(1),
              _donePacket(),
            ],
          );
          addTearDown(fake.close);

          var progressCalls = 0;
          final error = await _errorOf(
            fake.pull.pullFile(
              _file(fileId, 2),
              onProgress: (_, _) => progressCalls++,
            ),
          );

          _expectFailure(
            error,
            reason:
                'a $length-byte head carries the file id at bytes 9..13 and '
                'must abort the pull when it names another file',
          );
          expect(error, isA<BleError>());
          final bleError = error as BleError;
          expect(
            bleError.kind,
            BleFailureKind.unexpectedFile,
            reason: 'a foreign head is an unexpected-file failure',
          );
          expect(
            bleError.message,
            AppL10n.current.bleErrorUnexpectedFile(foreignId, fileId),
          );
          expect(bleError.includesAction, isTrue);
          expect(
            progressCalls,
            0,
            reason: 'nothing may be written for a foreign head',
          );
          expect(
            _entries(exportsPath()),
            isEmpty,
            reason: 'a rejected head leaves no temp and no export',
          );
        },
        timeout: const Timeout(Duration(seconds: 20)),
      );
    }

    for (final length in const [13, 14]) {
      test(
        'a $length-byte short head carrying a foreign id leaves an existing '
        'local copy untouched',
        () async {
          final fileId = 1780000120 + length;
          final sentinel = List<int>.generate(48, (i) => 0x40 + (i % 32));
          await Directory(exportsPath()).create(recursive: true);
          await File(opusPath(fileId)).writeAsBytes(sentinel);
          final foreignId = fileId + 3;
          final raw = Uint8List(length)..setRange(9, 13, u32Le(foreignId));
          final fake = _FakePull(
            (_) => [
              _packet(RxCmd.fileHeadId, raw),
              _plainPacket(0),
              _plainPacket(1),
              _donePacket(),
            ],
          );
          addTearDown(fake.close);

          final error = await _errorOf(
            fake.pull.pullFile(_file(fileId, 2)),
          );

          _expectFailure(error);
          expect(error, isA<BleError>());
          expect(
            (error as BleError).kind,
            BleFailureKind.unexpectedFile,
          );
          expect(
            await File(opusPath(fileId)).readAsBytes(),
            sentinel,
            reason: 'a foreign head must never replace the existing export',
          );
          expect(
            _entries(exportsPath()),
            ['$fileId.opus'],
            reason: 'no attempt temp may be left behind',
          );
        },
        timeout: const Timeout(Duration(seconds: 20)),
      );
    }

    test(
      'positive control: 13 to 16 byte short heads with the matching id keep '
      'the list-reported size',
      () async {
        for (var length = 13; length <= 16; length++) {
          final fileId = 1780000130 + length;
          final raw = Uint8List(length)..setRange(9, 13, u32Le(fileId));
          if (length > 13) {
            // Partial bytes 13..17 must never be read as a declared size; a
            // 0xFFFF.. prefix would otherwise grow the expectation hugely.
            raw.fillRange(13, length, 0xFF);
          }
          final fake = _FakePull(
            (_) => [
              _packet(RxCmd.fileHeadId, raw),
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

          expect(path, opusPath(fileId));
          expect(
            bytes.length,
            2 * _frameBytes,
            reason:
                'a $length-byte head has no readable declared size, so the '
                'list size applies',
          );
          _expectPlainFrame(bytes, 0);
          _expectPlainFrame(bytes, 1);
          expect(File(partPath(fileId)).existsSync(), isFalse);
        }
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'positive control: a 17-byte short head with a foreign id is rejected '
      'before its declared size applies',
      () async {
        final fileId = 1780000140;
        final foreignId = fileId + 7;
        final raw = Uint8List(17);
        raw.setRange(9, 13, u32Le(foreignId));
        raw.setRange(
          13,
          17,
          u32Le(4 * OfflineFileEntry.transportBytesPerFrame),
        );
        final fake = _FakePull(
          (_) => [
            _packet(RxCmd.fileHeadId, raw),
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

        _expectFailure(error);
        expect(error, isA<BleError>());
        final bleError = error as BleError;
        expect(bleError.kind, BleFailureKind.unexpectedFile);
        expect(
          bleError.message,
          AppL10n.current.bleErrorUnexpectedFile(foreignId, fileId),
        );
        expect(progressCalls, 0);
        expect(_entries(exportsPath()), isEmpty);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'positive control: a 17-byte short head declaring size 0 keeps the '
      'list-reported size',
      () async {
        final fileId = 1780000150;
        final raw = Uint8List(17);
        raw.setRange(9, 13, u32Le(fileId));
        final fake = _FakePull(
          (_) => [
            _packet(RxCmd.fileHeadId, raw),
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

        expect(bytes.length, 2 * _frameBytes);
        _expectPlainFrame(bytes, 0);
        _expectPlainFrame(bytes, 1);
        expect(File(partPath(fileId)).existsSync(), isFalse);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'positive control: a 10-byte short head is accepted with the '
      'list-reported size',
      () async {
        final fileId = 1780000160;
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
        final bytes = await File(path).readAsBytes();

        expect(bytes.length, 2 * _frameBytes);
        _expectPlainFrame(bytes, 0);
        _expectPlainFrame(bytes, 1);
        expect(File(partPath(fileId)).existsSync(), isFalse);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );
  });

  group('retransmitted slices', () {
    test(
      'positive control: an identical retransmit of accepted slices is '
      'idempotent with unchanged progress',
      () async {
        final fileId = 1780000200;
        const frames = 10;
        final fake = _FakePull(
          (_) => [
            _shortHeadPacket(),
            ..._plainSlices(frames),
            ..._plainSlices(frames),
            _donePacket(),
          ],
        );
        addTearDown(fake.close);

        final progress = <(int, int)>[];
        final path = await fake.pull
            .pullFile(
              _file(fileId, frames),
              onProgress: (received, expected) =>
                  progress.add((received, expected)),
            )
            .timeout(_settleLimit);
        final bytes = await File(path).readAsBytes();

        expect(bytes.length, frames * _frameBytes);
        for (var seq = 0; seq < frames; seq++) {
          _expectPlainFrame(bytes, seq);
        }
        expect(
          progress.length,
          20,
          reason:
              'every accepted packet reports once; a duplicate reports the '
              'unchanged counters once',
        );
        expect(
          progress.take(frames).map((p) => p.$1),
          [for (var seq = 1; seq <= frames; seq++) seq * _frameBytes],
          reason: 'the first ten packets advance coverage one frame each',
        );
        expect(
          progress.skip(frames).map((p) => p.$1),
          everyElement(frames * _frameBytes),
          reason: 'an identical duplicate must not advance coverage',
        );
        expect(progress.map((p) => p.$2), everyElement(frames * _frameBytes));
        expect(File(partPath(fileId)).existsSync(), isFalse);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'a conflicting retransmit of an accepted slice aborts the export and '
      'keeps the old copy',
      () async {
        final fileId = 1780000210;
        final sentinel = List<int>.generate(_frameBytes, (i) => 0x44);
        await Directory(exportsPath()).create(recursive: true);
        await File(opusPath(fileId)).writeAsBytes(sentinel);

        final manual = _ManualPull();
        addTearDown(manual.close);
        final progress = <(int, int)>[];
        final result = manual.pull.pullFile(
          _file(fileId, 2),
          onProgress: (received, expected) =>
              progress.add((received, expected)),
        );

        manual.emit(_shortHeadPacket());
        manual.emit(_plainPacket(0));
        await _until(
          () => progress.length == 1,
          reason: 'seq 0 was accepted and written before the retransmit',
        );
        // The same sequence number with different payload bytes.
        final conflicting = _plainPayload(0)..[1] = 0x77;
        manual.emit(_packet(RxCmd.fileSliceId, _sliceFrame(0, conflicting)));
        manual.emit(_plainPacket(1));
        manual.emit(_donePacket());

        final error = await _errorOf(result);
        _expectFailure(
          error,
          reason: 'a different-content retransmit of seq 0 must abort',
        );
        expect(error, isA<BleError>());
        final bleError = error as BleError;
        expect(
          bleError.kind.name,
          'sliceConflict',
          reason: 'a conflicting retransmit is its own failure kind',
        );
        expect(bleError.includesAction, isFalse);
        expect(
          bleError.message,
          _zhArbMessage(
            'bleErrorSliceConflict',
            {'seq': '0', 'fileId': '$fileId'},
          ),
        );
        expect(
          progress.length,
          1,
          reason: 'neither the conflict nor later slices report progress',
        );
        expect(
          await File(opusPath(fileId)).readAsBytes(),
          sentinel,
          reason: 'the existing export must stay byte-identical',
        );
        expect(
          _entries(exportsPath()),
          ['$fileId.opus'],
          reason: 'the attempt temp is cleaned and nothing is published',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'a conflicting retransmit inside a multi-chunk packet stops before the '
      'later chunks are accepted',
      () async {
        final fileId = 1780000220;
        final manual = _ManualPull();
        addTearDown(manual.close);
        final progress = <(int, int)>[];
        final result = manual.pull.pullFile(
          _file(fileId, 3),
          onProgress: (received, expected) =>
              progress.add((received, expected)),
        );

        manual.emit(_shortHeadPacket());
        manual.emit(
          _multiSlicePacket([
            (0, _plainPayload(0)),
            (1, _plainPayload(1)),
          ]),
        );
        await _until(
          () => progress.length == 2,
          reason: 'seq 0 and seq 1 were accepted before the conflict packet',
        );
        // One packet carrying the conflicting seq 0 followed by a new seq 2.
        manual.emit(
          _multiSlicePacket([
            (0, _plainPayload(0)..[1] = 0x77),
            (2, _plainPayload(2)),
          ]),
        );
        manual.emit(_donePacket());

        final error = await _errorOf(result);
        _expectFailure(error);
        expect(error, isA<BleError>());
        expect((error as BleError).kind.name, 'sliceConflict');
        expect(
          progress.map((p) => p.$1),
          [1 * _frameBytes, 2 * _frameBytes],
          reason: 'seq 2 behind the conflict must never be written',
        );
        expect(File(opusPath(fileId)).existsSync(), isFalse);
        expect(
          _entries(exportsPath()),
          isEmpty,
          reason: 'a conflicting export publishes nothing and keeps no temp',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'a duplicate of a covered slice beyond the retransmit window is dropped '
      'and the original bytes are kept',
      () async {
        final fileId = 1780000230;
        const frames = _retransmitWindow + 3; // 4099 frames
        // Accept seq 0..4097 (4098 frames: seq 0 is older than the 4096-frame
        // window), retransmit seq 0 with different bytes, then finish.
        const lastAcceptedBeforeDuplicate = _retransmitWindow + 1; // 4097
        final script = <DecodedPacket>[_shortHeadPacket()];
        for (var seq = 0; seq <= lastAcceptedBeforeDuplicate; seq++) {
          script.add(_plainPacket(seq));
        }
        script.add(
          _packet(
            RxCmd.fileSliceId,
            _sliceFrame(0, _plainPayload(0)..[1] = 0x77),
          ),
        );
        script.add(_plainPacket(frames - 1));
        script.add(_donePacket());
        final fake = _FakePull((_) => script);
        addTearDown(fake.close);

        final progress = <(int, int)>[];
        final path = await fake.pull
            .pullFile(
              _file(fileId, frames),
              onProgress: (received, expected) =>
                  progress.add((received, expected)),
            )
            .timeout(_settleLimit);
        final bytes = await File(path).readAsBytes();

        expect(bytes.length, frames * _frameBytes);
        expect(
          bytes.sublist(0, _frameBytes),
          _plainPayload(0),
          reason:
              'the late duplicate must never rewrite seq 0, even with '
              'different content',
        );
        for (var seq = 1; seq < frames; seq++) {
          final start = seq * _frameBytes;
          expect(
            bytes.sublist(start, start + _frameBytes),
            _plainPayload(seq),
            reason: 'frame $seq must hold the originally accepted bytes',
          );
        }
        expect(
          progress.length,
          frames,
          reason: 'a dropped out-of-window duplicate reports no progress',
        );
        expect(
          progress.last,
          (frames * _frameBytes, frames * _frameBytes),
        );
        expect(File(partPath(fileId)).existsSync(), isFalse);
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    test(
      'positive control: ten identical duplicate packets do not complete a '
      'twenty-frame transfer',
      () async {
        final fileId = 1780000240;
        final manual = _ManualPull();
        addTearDown(manual.close);
        var settled = false;
        var progressCount = 0;
        final result = manual.pull
            .pullFile(_file(fileId, 20), onProgress: (_, _) => progressCount++)
            .whenComplete(() => settled = true);

        manual.emit(_shortHeadPacket());
        for (var seq = 0; seq < 10; seq++) {
          manual.emit(_plainPacket(seq));
        }
        for (var seq = 0; seq < 10; seq++) {
          manual.emit(_plainPacket(seq));
        }
        await _until(
          () => progressCount == 20,
          reason: 'the ten duplicated packets were each processed once',
        );
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(
          settled,
          isFalse,
          reason: '20 packets covering 10 seqs are still 10 of 20 frames',
        );
        expect(
          File(partPath(fileId)).lengthSync(),
          10 * _frameBytes,
          reason: 'duplicates must not grow the part past seq 9',
        );
        expect(File(opusPath(fileId)).existsSync(), isFalse);

        for (var seq = 10; seq < 20; seq++) {
          manual.emit(_plainPacket(seq));
        }
        manual.emit(_donePacket());

        final path = await result.timeout(_settleLimit);
        final bytes = await File(path).readAsBytes();
        expect(bytes.length, 20 * _frameBytes);
        for (var seq = 0; seq < 20; seq++) {
          _expectPlainFrame(bytes, seq);
        }
        expect(progressCount, 30);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );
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
    for (final packet in _script(readU32Le(raw, 13))) {
      _packets.add(packet);
    }
  }

  Future<void> close() => _packets.close();
}

/// A pull driven packet by packet so a test can act between two packets.
class _ManualPull {
  _ManualPull() {
    pull = BleFilePull(
      packets: _packets.stream,
      write: (_) async {},
      crypto: DeviceCrypto(),
    );
  }

  final StreamController<DecodedPacket> _packets =
      StreamController<DecodedPacket>();
  late final BleFilePull pull;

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

/// A short (<97 B) 1A07 head with no size field: plaintext mode.
DecodedPacket _shortHeadPacket() =>
    _packet(RxCmd.fileHeadId, Uint8List(10));

DecodedPacket _donePacket() => _packet(RxCmd.fileDoneId, Uint8List(10));

/// 175 B 1A08 packet: 9 B header, seq u32, flags, 160 B payload, 1 B trailer.
Uint8List _sliceFrame(int seq, Uint8List payload) {
  final raw = Uint8List(175);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw.setRange(14, 174, payload);
  return raw;
}

/// Plaintext frame payload accepted by the short-head path: byte 0 is 0xbc,
/// byte 1 carries the seq so ordering mistakes are visible.
Uint8List _plainPayload(int seq) {
  final payload = Uint8List(_frameBytes);
  payload[0] = 0xbc;
  payload[1] = (seq + 1) & 0xFF;
  payload.fillRange(2, _frameBytes, 0x5a);
  return payload;
}

DecodedPacket _plainPacket(int seq) =>
    _packet(RxCmd.fileSliceId, _sliceFrame(seq, _plainPayload(seq)));

List<DecodedPacket> _plainSlices(int count) => [
  for (var seq = 0; seq < count; seq++) _plainPacket(seq),
];

/// One 1A08 packet carrying several `(seq, payload)` chunks, each encoded as
/// seq u32 + flags + 160 B payload + 1 B trailer.
DecodedPacket _multiSlicePacket(List<(int, Uint8List)> chunks) {
  final raw = Uint8List(9 + chunks.length * 166);
  var i = 9;
  for (final chunk in chunks) {
    raw.setRange(i, i + 4, u32Le(chunk.$1));
    i += 4;
    raw[i] = 0;
    i += 1;
    raw.setRange(i, i + _frameBytes, chunk.$2);
    i += _frameBytes;
    if (i < raw.length) i += 1;
  }
  return _packet(RxCmd.fileSliceId, raw);
}

void _expectPlainFrame(Uint8List bytes, int seq) {
  final start = seq * _frameBytes;
  expect(
    start + _frameBytes <= bytes.length,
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

/// Relative paths of every entry under [rootPath], sorted.
List<String> _entries(String rootPath) {
  final dir = Directory(rootPath);
  if (!dir.existsSync()) return const <String>[];
  final names = <String>[
    for (final entity in dir.listSync(recursive: true, followLinks: false))
      entity.path.substring(dir.path.length + 1),
  ];
  names.sort();
  return names;
}

/// The Chinese ARB template for [key] with the given placeholder values.
String _zhArbMessage(String key, Map<String, String> placeholders) {
  final decoded = jsonDecode(File('lib/l10n/app_zh.arb').readAsStringSync());
  var text = (decoded as Map<String, dynamic>)[key] as String;
  for (final entry in placeholders.entries) {
    text = text.replaceAll('{${entry.key}}', entry.value);
  }
  return text;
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
  final deadline = DateTime.now().add(const Duration(seconds: 6));
  while (!ready() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(
    ready(),
    isTrue,
    reason: reason ?? 'condition was not reached',
  );
}
