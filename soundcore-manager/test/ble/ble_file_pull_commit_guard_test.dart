// Offline BLE pull: publish commit guard and publish failures.
//
// A pull must never replace an existing export after its ownership was
// cancelled, however late the cancellation lands:
//  * a cancellation raised from the publish commit seam ends the pull with
//    BleFilePullCancelled, leaves the existing `<id>.opus` byte-identical and
//    leaves no temp or quarantine file behind;
//  * a symlinked target or a blocked quarantine directory fails the publish
//    with BleError(publishFailed), keeps the staged bytes at `<id>.opus.part`
//    and leaves the old export untouched.
//
// Moved scenarios are owned by ble_file_pull_exclusive_temp_test.dart and ble_file_pull_late_cancel_test.dart.
//
// Fully offline: scripted packet streams, a fake transport write, and an
// isolated temp directory via a mocked path_provider channel. No device, no
// ports, no fixed port.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_error_text.dart';
import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_export_publish.dart';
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
    directory = await Directory.systemTemp.createTemp('ble-commit-guard-');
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

  group('late cancellation at the publish commit', () {
    test(
      'a cancellation from the publish commit seam leaves the existing '
      'export untouched and removes the attempt temp',
      () async {
        final fileId = 1780000310;
        final sentinel = List<int>.generate(_frameBytes, (i) => 0x44);
        await Directory(exportsPath()).create(recursive: true);
        await File(opusPath(fileId)).writeAsBytes(sentinel);

        final index = ExportProvenanceIndex(enabled: false);
        var seamCalls = 0;
        late final BleFilePull pull;
        final publisher = LocalExportPublisher(
          index: index,
          beforeCommitSeam: () {
            seamCalls++;
            pull.cancel();
          },
        );
        final packets = StreamController<DecodedPacket>();
        addTearDown(packets.close);
        pull = BleFilePull(
          packets: packets.stream,
          write: (frame) async {
            final raw = Uint8List.fromList(frame);
            if (raw.length <= 8 ||
                raw[5] != RxCmd.transportType ||
                raw[6] != RxCmd.fileHeadId) {
              return;
            }
            for (final packet in [
              _shortHeadPacket(),
              _plainPacket(0),
              _plainPacket(1),
              _donePacket(),
            ]) {
              packets.add(packet);
            }
          },
          crypto: DeviceCrypto(),
          publisher: publisher,
        )..deviceId = 'A';

        final error = await _errorOf(pull.pullFile(_file(fileId, 2)));

        expect(
          seamCalls,
          1,
          reason: 'the publisher reached its synchronous commit seam',
        );
        _expectFailure(error);
        expect(error, isA<BleFilePullCancelled>());
        expect(
          await File(opusPath(fileId)).readAsBytes(),
          sentinel,
          reason: 'cancel at the commit guard must leave the old file',
        );
        expect(
          _entries(exportsPath()),
          ['$fileId.opus'],
          reason: 'the staged temp is removed and nothing is quarantined',
        );
        expect(
          index.recordFor(opusPath(fileId)),
          isNull,
          reason: 'a cancelled publish records nothing',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );
  });

  group('publish failures', () {
    test(
      'a symlinked export target is refused without touching the link or its '
      'target',
      () async {
        final fileId = 1780000370;
        await Directory(exportsPath()).create(recursive: true);
        final outside = File('${directory.path}/outside-$fileId.opus');
        final sentinel = List<int>.generate(64, (i) => 0x20 + (i % 16));
        await outside.writeAsBytes(sentinel);
        await Link(opusPath(fileId)).create(outside.path);

        final fake = _FakePull(
          (_) => [
            _shortHeadPacket(),
            _plainPacket(0),
            _plainPacket(1),
            _donePacket(),
          ],
        );
        addTearDown(fake.close);

        final error = await _errorOf(fake.pull.pullFile(_file(fileId, 2)));

        _expectFailure(
          error,
          reason: 'a symlink is never a safe publish target',
        );
        expect(error, isA<BleError>());
        final bleError = error as BleError;
        expect(bleError.kind, BleFailureKind.publishFailed);
        expect(bleError.message, AppL10n.current.bleErrorPublishFailed);
        expect(bleError.includesAction, isTrue);
        expect(
          FileSystemEntity.typeSync(opusPath(fileId), followLinks: false),
          FileSystemEntityType.link,
          reason: 'the symlink itself must stay in place',
        );
        expect(await File(opusPath(fileId)).readAsBytes(), sentinel);
        expect(
          await outside.readAsBytes(),
          sentinel,
          reason: 'the link target must stay byte-identical',
        );
        final staged = File(partPath(fileId));
        expect(
          staged.existsSync(),
          isTrue,
          reason: 'the verified staged bytes are kept for diagnosis',
        );
        expect(
          staged.readAsBytesSync(),
          [..._plainPayload(0), ..._plainPayload(1)],
        );
        expect(File('${partPath(fileId)}.1').existsSync(), isFalse);
        expect(
          Directory(quarantinePath()).existsSync(),
          isFalse,
          reason: 'a refused target creates no quarantine',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'a blocked quarantine directory refuses a conflicting publish and keeps '
      'the old copy',
      () async {
        final fileId = 1780000380;
        await Directory(exportsPath()).create(recursive: true);
        final sentinel = List<int>.generate(_frameBytes, (i) => 0x44);
        await File(opusPath(fileId)).writeAsBytes(sentinel);
        // A regular file where the quarantine directory must be created
        // blocks preservation of the conflicting old bytes.
        final blocker = File(quarantinePath());
        await blocker.writeAsBytes(const [1, 2, 3]);

        final fake = _FakePull(
          (_) => [
            _shortHeadPacket(),
            _plainPacket(0),
            _plainPacket(1),
            _donePacket(),
          ],
        );
        addTearDown(fake.close);

        final error = await _errorOf(fake.pull.pullFile(_file(fileId, 2)));

        _expectFailure(
          error,
          reason: 'a publish that cannot preserve the old bytes must abort',
        );
        expect(error, isA<BleError>());
        final bleError = error as BleError;
        expect(bleError.kind, BleFailureKind.publishFailed);
        expect(bleError.message, AppL10n.current.bleErrorPublishFailed);
        expect(bleError.includesAction, isTrue);
        expect(
          await File(opusPath(fileId)).readAsBytes(),
          sentinel,
          reason: 'the old export stays byte-identical',
        );
        expect(
          FileSystemEntity.typeSync(quarantinePath(), followLinks: false),
          FileSystemEntityType.file,
          reason: 'the blocking entry is neither replaced nor removed',
        );
        expect(await blocker.readAsBytes(), const [1, 2, 3]);
        final staged = File(partPath(fileId));
        expect(
          staged.existsSync(),
          isTrue,
          reason: 'the staged bytes are kept at the canonical part file',
        );
        expect(
          staged.readAsBytesSync(),
          [..._plainPayload(0), ..._plainPayload(1)],
        );
        expect(File('${partPath(fileId)}.1').existsSync(), isFalse);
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
