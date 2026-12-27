// Interleaving and boundary probes for the BLE pull's exclusive attempt temp
// and its committed publish.
//
//  * A non-regular entry squatting on the canonical `<id>.opus.part` name (a
//    directory or a symbolic link) must never be opened or reused: the attempt
//    stages in the next free numbered temp, publishes, and leaves the squatter
//    (and a link's target) untouched.
//  * A failed pull that keeps its bytes replaces a stale canonical `.part`
//    with this attempt's own bytes.
//  * A cancellation raised after the publish commit (from the publish hook)
//    never rolls back the committed export.
//
// Fully offline: scripted packet streams, a fake transport write, and an
// isolated temp directory via a mocked path_provider channel. No device, no
// ports, no fixed port.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_export_publish.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
const _settleLimit = Duration(seconds: 10);
const _frameBytes = OfflineFileEntry.payloadBytesPerFrame;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  String exportsPath() => '${directory.path}/AnkerRecorder/exports';
  String opusPath(int fileId) => '${exportsPath()}/$fileId.opus';
  String partPath(int fileId) => '${exportsPath()}/$fileId.opus.part';

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('ble-adv-');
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

  test(
    'a directory at the canonical part name is skipped: the attempt stages '
    'in a numbered temp and publishes',
    () async {
      final fileId = 1793000100;
      await Directory(exportsPath()).create(recursive: true);
      final squatter = Directory(partPath(fileId))..createSync();
      File(p.join(squatter.path, 'keep.txt')).writeAsStringSync('keep');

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
      expect(path, opusPath(fileId));
      final bytes = await File(path).readAsBytes();
      expect(bytes.length, 2 * _frameBytes);
      _expectPlainFrame(bytes, 0);
      _expectPlainFrame(bytes, 1);

      expect(
        squatter.existsSync(),
        isTrue,
        reason: 'the directory squatting on the canonical part name is intact',
      );
      expect(
        File(p.join(squatter.path, 'keep.txt')).readAsStringSync(),
        'keep',
      );
      expect(
        _entries(exportsPath()),
        <String>['$fileId.opus'],
        reason: 'the numbered attempt temp is gone after a successful publish',
      );
    },
  );

  test(
    'a symbolic link at the canonical part name is skipped and its target is '
    'left untouched',
    () async {
      final fileId = 1793000200;
      await Directory(exportsPath()).create(recursive: true);
      final outside = File(p.join(directory.path, 'outside.bin'))
        ..writeAsBytesSync(List<int>.filled(64, 0x77), flush: true);
      final link = Link(partPath(fileId))..createSync(outside.path);

      final fake = _FakePull(
        (_) => [
          _shortHeadPacket(),
          _plainPacket(0),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final path = await fake.pull
          .pullFile(_file(fileId, 1))
          .timeout(_settleLimit);
      expect(path, opusPath(fileId));
      final bytes = await File(path).readAsBytes();
      expect(bytes.length, _frameBytes);
      _expectPlainFrame(bytes, 0);

      expect(
        FileSystemEntity.typeSync(partPath(fileId), followLinks: false),
        FileSystemEntityType.link,
        reason: 'the symlink squatting on the canonical part name is intact',
      );
      expect(
        outside.readAsBytesSync(),
        List<int>.filled(64, 0x77),
        reason: 'the link target is never written through',
      );
      expect(link.existsSync(), isTrue);
      expect(
        _entries(exportsPath()),
        <String>['$fileId.opus'],
        reason: 'the numbered attempt temp is gone after a successful publish',
      );
    },
  );

  test(
    'an incomplete pull that keeps its bytes replaces a stale canonical part '
    'with its own bytes and removes its numbered temp',
    () async {
      final fileId = 1793000300;
      await Directory(exportsPath()).create(recursive: true);
      // Stale bytes from a previous attempt at the canonical name.
      File(partPath(fileId)).writeAsBytesSync(
        List<int>.filled(2 * _frameBytes, 0x21),
        flush: true,
      );

      final fake = _FakePull(
        (_) => [
          _shortHeadPacket(),
          _plainPacket(0),
          _donePacket(),
        ],
      );
      addTearDown(fake.close);

      final error = await _errorOf(
        fake.pull.pullFile(_file(fileId, 2)).timeout(_settleLimit),
      );
      expect(error, isNotNull, reason: 'an incomplete export fails closed');
      expect(error, isA<StateError>());

      final kept = File(partPath(fileId));
      expect(kept.existsSync(), isTrue);
      final keptBytes = kept.readAsBytesSync();
      expect(
        keptBytes.length,
        _frameBytes,
        reason: 'the kept canonical part holds exactly this attempt\'s bytes',
      );
      _expectPlainFrame(keptBytes, 0);
      expect(
        _entries(exportsPath()),
        <String>['$fileId.opus.part'],
        reason: 'the numbered attempt temp was renamed over the canonical part',
      );
      expect(
        File(opusPath(fileId)).existsSync(),
        isFalse,
        reason: 'no partial export is ever published',
      );
    },
  );

  test(
    'a cancellation raised from the publish hook after the commit does not '
    'roll back the new export',
    () async {
      final fileId = 1793000400;
      await Directory(exportsPath()).create(recursive: true);
      final index = ExportProvenanceIndex(enabled: false);
      late final BleFilePull pull;
      var hookCalls = 0;
      final publisher = LocalExportPublisher(
        index: index,
        onPublished: (_) {
          hookCalls++;
          pull.cancel();
        },
      );
      final fake = _FakePull(
        (_) => [
          _shortHeadPacket(),
          _plainPacket(0),
          _plainPacket(1),
          _donePacket(),
        ],
        publisher: publisher,
      );
      pull = fake.pull;
      addTearDown(fake.close);

      final path = await pull
          .pullFile(_file(fileId, 2))
          .timeout(_settleLimit);
      expect(path, opusPath(fileId));
      expect(hookCalls, 1, reason: 'the publish hook ran once');
      final bytes = await File(path).readAsBytes();
      expect(bytes.length, 2 * _frameBytes);
      _expectPlainFrame(bytes, 0);
      _expectPlainFrame(bytes, 1);
      expect(_entries(exportsPath()), <String>['$fileId.opus']);
      final record = index.recordFor(path);
      expect(record, isNotNull);
      expect(record!.bytes, 2 * _frameBytes);
    },
  );
}

// ── harness ──────────────────────────────────────────────────────────────

class _FakePull {
  _FakePull(this._script, {LocalExportPublisher? publisher}) {
    pull = BleFilePull(
      packets: _packets.stream,
      write: _onWrite,
      crypto: DeviceCrypto(),
      publisher: publisher,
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
  expect(bytes[start], 0xbc, reason: 'frame $seq lost the plaintext marker');
  expect(
    bytes[start + 1],
    (seq + 1) & 0xFF,
    reason: 'frame $seq is not at its seq*160 offset',
  );
  expect(bytes[start + 159], 0x5a, reason: 'frame $seq is truncated');
}

/// Relative paths of every first-level regular file under [rootPath], sorted.
List<String> _entries(String rootPath) {
  final dir = Directory(rootPath);
  if (!dir.existsSync()) return const <String>[];
  final names = <String>[
    for (final entity in dir.listSync(followLinks: false))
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

class _HarnessTimeout implements Exception {
  const _HarnessTimeout();
}
