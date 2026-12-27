// Offline BLE pull: exclusive attempt temps, cancellation pins and numbered
// partial classification.
//
// Every pull attempt stages into its own exclusive temp file, so a stale
// `<id>.opus.part` is never opened for writing:
//  * a stale part file forces the attempt to stage in the next free temp name
//    (`<id>.opus.part.1`), and success removes the attempt temp together with
//    every pre-existing stale temp;
//  * an incomplete pull keeps the received bytes at the canonical
//    `<id>.opus.part` and never touches an existing export;
//  * a cancel while waiting for the file head, or after some slices and before
//    the tail, leaves no files; a pull whose ownership stays valid publishes
//    the verified bytes (positive controls);
//  * numbered attempt temps (`<id>.opus.part.<n>`, `<id>.wav.part.<n>`,
//    `<id>_label.opus.part.<n>`) are owned, deletable partials of their
//    recording.
//
// Fully offline: scripted packet streams, a fake transport write, and an
// isolated temp directory via a mocked path_provider channel. No device, no
// ports, no fixed port.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_error_text.dart';
import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/local_export_derivatives.dart';
import 'package:anker_recorder/state/wav_cleanup.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
const _settleLimit = Duration(seconds: 10);
const _frameBytes = OfflineFileEntry.payloadBytesPerFrame;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  String exportsPath() => '${directory.path}/AnkerRecorder/exports';
  String opusPath(int fileId) => '${exportsPath()}/$fileId.opus';
  String partPath(int fileId) => '${exportsPath()}/$fileId.opus.part';
  String quarantinePath() => '${exportsPath()}/.quarantine';

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('ble-exclusive-temp-');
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

  group('exclusive attempt temps', () {
    test(
      'a stale part file forces the attempt to stage in its own temp name '
      'and success removes every stale temp',
      () async {
        final fileId = 1780000350;
        await Directory(exportsPath()).create(recursive: true);
        final stale = List<int>.filled(5000, 0xEE);
        await File(partPath(fileId)).writeAsBytes(stale);
        final staleNumbered = List<int>.filled(10, 0xCC);
        await File('${partPath(fileId)}.2').writeAsBytes(staleNumbered);

        final packets = StreamController<DecodedPacket>();
        addTearDown(packets.close);
        final pull = BleFilePull(
          packets: packets.stream,
          write: (_) async {},
          crypto: DeviceCrypto(),
        );
        var progressCount = 0;
        final result = pull.pullFile(
          _file(fileId, 2),
          onProgress: (_, _) => progressCount++,
        );
        packets.add(_shortHeadPacket());
        packets.add(_plainPacket(0));
        await _until(() => progressCount == 1, reason: 'seq 0 was written');

        expect(
          await File(partPath(fileId)).readAsBytes(),
          stale,
          reason: 'a pre-existing part file must never be opened for writing',
        );
        final staged = File('${partPath(fileId)}.1');
        expect(
          staged.existsSync(),
          isTrue,
          reason: 'the attempt stages in the next free exclusive temp name',
        );
        expect(
          await staged.readAsBytes(),
          _plainPayload(0),
          reason: 'the attempt temp holds only this attempt bytes',
        );

        packets.add(_plainPacket(1));
        packets.add(_donePacket());
        final path = await result.timeout(_settleLimit);
        final bytes = await File(path).readAsBytes();

        expect(path, opusPath(fileId));
        expect(bytes.length, 2 * _frameBytes);
        _expectPlainFrame(bytes, 0);
        _expectPlainFrame(bytes, 1);
        expect(
          _entries(exportsPath()),
          ['$fileId.opus'],
          reason:
              'success removes the attempt temp and every pre-existing '
              'stale part file',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'positive control: an incomplete pull keeps the received bytes at the '
      'canonical part file',
      () async {
        final fileId = 1780000360;
        await Directory(exportsPath()).create(recursive: true);
        await File(partPath(fileId)).writeAsBytes(List<int>.filled(5000, 0xEE));
        final oldExport = List<int>.generate(48, (i) => 0x40 + (i % 30));
        await File(opusPath(fileId)).writeAsBytes(oldExport);

        // The head declares four frames; only two arrive before 1A0A done.
        final raw = Uint8List(17);
        raw.setRange(9, 13, u32Le(fileId));
        raw.setRange(13, 17, u32Le(4 * OfflineFileEntry.transportBytesPerFrame));
        final fake = _FakePull(
          (_) => [
            _packet(RxCmd.fileHeadId, raw),
            _plainPacket(0),
            _plainPacket(1),
            _donePacket(),
          ],
        );
        addTearDown(fake.close);

        final error = await _errorOf(fake.pull.pullFile(_file(fileId, 1)));

        _expectFailure(error, reason: '2 of 4 declared frames must fail');
        expect(error, isA<StateError>());
        expect(
          error,
          isNot(isA<BleError>()),
          reason: 'an incomplete transfer is not a publish failure',
        );
        final part = File(partPath(fileId));
        expect(
          part.existsSync(),
          isTrue,
          reason: 'an incomplete pull keeps its bytes for diagnosis',
        );
        expect(
          part.readAsBytesSync(),
          [..._plainPayload(0), ..._plainPayload(1)],
          reason: 'the attempt temp was renamed over the canonical part file',
        );
        expect(
          File('${partPath(fileId)}.1').existsSync(),
          isFalse,
          reason: 'no numbered attempt temp is left behind',
        );
        expect(
          await File(opusPath(fileId)).readAsBytes(),
          oldExport,
          reason: 'an incomplete pull never touches the existing export',
        );
        expect(_entries(exportsPath()).toSet(), {
          '$fileId.opus.part',
          '$fileId.opus',
        });
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );
  });

  group('cancellation and ownership', () {
    test(
      'positive control: a cancel while waiting for the file head leaves no '
      'files',
      () async {
        final fileId = 1780000320;
        final packets = StreamController<DecodedPacket>();
        addTearDown(packets.close);
        var wroteRequest = false;
        final pull = BleFilePull(
          packets: packets.stream,
          write: (_) async {
            wroteRequest = true;
          },
          crypto: DeviceCrypto(),
        );

        final result = pull.pullFile(_file(fileId, 2));
        await _until(
          () => wroteRequest,
          reason: 'the 1A/07 request was written',
        );
        pull.cancel();

        await expectLater(
          result.timeout(
            const Duration(seconds: 2),
            onTimeout: () => fail('cancel did not stop the pull promptly'),
          ),
          throwsA(isA<BleFilePullCancelled>()),
        );
        expect(
          _entries(exportsPath()),
          isEmpty,
          reason: 'a cancelled pull leaves no export and no temp',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'positive control: a cancel after some slices and before the tail '
      'leaves no files',
      () async {
        final fileId = 1780000330;
        final packets = StreamController<DecodedPacket>();
        addTearDown(packets.close);
        final pull = BleFilePull(
          packets: packets.stream,
          write: (_) async {},
          crypto: DeviceCrypto(),
        );
        var progress = 0;
        final result = pull.pullFile(
          _file(fileId, 2),
          onProgress: (_, _) => progress++,
        );
        packets.add(_shortHeadPacket());
        packets.add(_plainPacket(0));
        await _until(() => progress == 1, reason: 'seq 0 was written');
        pull.cancel();

        await expectLater(
          result.timeout(
            const Duration(seconds: 2),
            onTimeout: () => fail('cancel did not stop the pull promptly'),
          ),
          throwsA(isA<BleFilePullCancelled>()),
        );
        expect(
          _entries(exportsPath()),
          isEmpty,
          reason: 'cancelling before the tail leaves no files',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'positive control: a pull whose ownership stays valid publishes the '
      'verified bytes',
      () async {
        final fileId = 1780000340;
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
            .pullFile(_file(fileId, 2), stillValid: () => true)
            .timeout(_settleLimit);
        final bytes = await File(path).readAsBytes();

        expect(path, opusPath(fileId));
        expect(bytes.length, 2 * _frameBytes);
        _expectPlainFrame(bytes, 0);
        _expectPlainFrame(bytes, 1);
        expect(
          _entries(exportsPath()),
          ['$fileId.opus'],
          reason: 'success leaves no temp and no quarantine',
        );
        expect(
          Directory(quarantinePath()).existsSync(),
          isFalse,
          reason: 'a non-colliding publish creates no quarantine directory',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );
  });

  group('numbered partial classification', () {
    test(
      'numbered attempt temps are owned, deletable partials of their '
      'recording',
      () async {
        final fileId = 1780000390;
        final opusPart = '$fileId.opus.part.1';
        final wavPart = '$fileId.wav.part.2';
        final labelledPart = '${fileId}_label.opus.part.3';

        for (final name in [opusPart, wavPart, labelledPart]) {
          expect(
            LocalExportDerivatives.isOwnedName(name, fileId),
            isTrue,
            reason: '$name is an app-written attempt temp',
          );
          expect(
            LocalExportDerivatives.isPartName(name),
            isTrue,
            reason: '$name is in-flight scratch',
          );
        }
        expect(
          LocalExportDerivatives.isOwnedName(opusPart, fileId + 1),
          isFalse,
          reason: 'another id does not own this attempt temp',
        );
        expect(
          LocalExportDerivatives.isOwnedName('${fileId}abc.opus.part.1', fileId),
          isFalse,
          reason: 'a non-boundary prefix is not an owned attempt temp',
        );
        expect(
          LocalExportDerivatives.explicitDeleteNames(opusPart, fileId),
          LocalExportDerivatives.explicitDeleteNames('$fileId.opus', fileId),
          reason:
              'a selected attempt temp names the same deletion set as its '
              'owner stem',
        );

        await Directory(exportsPath()).create(recursive: true);
        await File(
          '${exportsPath()}/$opusPart',
        ).writeAsBytes(List<int>.filled(_frameBytes, 0x11));
        await File(
          '${exportsPath()}/$wavPart',
        ).writeAsBytes(List<int>.filled(44, 0x22));
        await File(
          '${exportsPath()}/$fileId.opus.part',
        ).writeAsBytes(List<int>.filled(10, 0x33));
        await File(
          '${exportsPath()}/${fileId}abc.opus.part.1',
        ).writeAsBytes(const [1, 2]);

        final entries = await WavCleanup.entries(Directory(exportsPath()));
        final byName = {for (final entry in entries) entry.name: entry};
        expect(
          byName[opusPart]?.kind,
          WavCleanupEntryKind.incompleteOpus,
          reason: 'a numbered opus attempt temp is an incomplete opus',
        );
        expect(
          byName[wavPart]?.kind,
          WavCleanupEntryKind.partialWav,
          reason: 'a numbered wav attempt temp is a partial wav',
        );
        expect(
          byName['$fileId.opus.part']?.kind,
          WavCleanupEntryKind.incompleteOpus,
        );

        final stale = WavCleanup.stalePartialEntries(
          entries,
          now: DateTime.now().add(const Duration(hours: 1)),
        );
        expect(
          stale.map((entry) => entry.name).toSet(),
          {'$fileId.opus.part', opusPart, wavPart},
          reason:
              'stale numbered temps are deletable leftovers and a stray '
              'non-boundary name is never deletable',
        );
        final fresh = WavCleanup.stalePartialEntries(
          entries,
          now: DateTime.now().subtract(const Duration(hours: 1)),
        );
        expect(
          fresh,
          isEmpty,
          reason: 'fresh attempt temps are still in use',
        );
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

/// Relative paths of every regular file under [rootPath], sorted.
List<String> _entries(String rootPath) {
  final dir = Directory(rootPath);
  if (!dir.existsSync()) return const <String>[];
  final names = <String>[
    for (final entity in dir.listSync(recursive: true, followLinks: false))
      if (entity is File) entity.path.substring(dir.path.length + 1),
  ];
  names.sort();
  return names;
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
