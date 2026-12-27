// Late cancellation of an offline BLE single-file download.
//
// A pull must never publish over `<id>.opus` after ownership was lost, however
// late the cancellation lands. After the last slice has completed coverage the
// pull still awaits measuring, flushing and closing the staged file, and only
// then renames it into place. A cancel raised from a validity check that has
// already answered true must be observed again before the rename:
//  * a cancel landing between the second tail validity check (after the write
//    queue drained) and the publish must end the pull with
//    `BleFilePullCancelled`, leave an existing `<id>.opus` byte-identical and
//    leave no attempt temp or quarantine entry behind;
//  * the same without a pre-existing export must leave no `<id>.opus` at all;
//  * a cancel landing on the first tail validity check (before the write queue
//    drains) is the control case the baseline already handles.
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

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('ble-late-cancel-');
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

  group('late cancellation after the last slice is written', () {
    test(
      'a cancel raised on the second post-coverage validity check aborts the '
      'pull and keeps the existing export',
      () async {
        final fileId = 1790000200;
        final sentinel = List<int>.generate(
          _frameBytes,
          (i) => (0x40 + (i % 32)) & 0xFF,
        );
        await Directory(exportsPath()).create(recursive: true);
        await File(opusPath(fileId)).writeAsBytes(sentinel);

        final fake = _completePull();
        addTearDown(fake.close);

        final outcome = await _pullCancellingOnCheck(
          fake,
          fileId,
          checkToCancelOn: 2,
        );

        expect(
          outcome.owning,
          isFalse,
          reason: 'the cancellation fired from the second tail validity check',
        );
        expect(outcome.checksAfterComplete, greaterThanOrEqualTo(2));
        _expectFailure(
          outcome.error,
          reason: 'a cancellation that lands before the publish must abort '
              'the pull instead of renaming the staged file into place',
        );
        expect(outcome.error, isA<BleFilePullCancelled>());
        expect(
          await File(opusPath(fileId)).readAsBytes(),
          sentinel,
          reason: 'a late cancel must not replace the existing export',
        );
        _expectNoAttemptTemps(exportsPath(), fileId);
        _expectNoQuarantineEntries(exportsPath());
        expect(
          _entries(exportsPath()),
          ['$fileId.opus'],
          reason: 'the cancelled pull leaves only the pre-existing export',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'a cancel raised on the second post-coverage validity check aborts a '
      'fresh pull and leaves no export',
      () async {
        final fileId = 1790000210;

        final fake = _completePull();
        addTearDown(fake.close);

        final outcome = await _pullCancellingOnCheck(
          fake,
          fileId,
          checkToCancelOn: 2,
        );

        expect(outcome.owning, isFalse);
        expect(outcome.checksAfterComplete, greaterThanOrEqualTo(2));
        _expectFailure(
          outcome.error,
          reason: 'a cancellation that lands before the publish must abort '
              'the pull instead of publishing a new export',
        );
        expect(outcome.error, isA<BleFilePullCancelled>());
        expect(
          File(opusPath(fileId)).existsSync(),
          isFalse,
          reason: 'a cancelled pull must not create <id>.opus',
        );
        _expectNoAttemptTemps(exportsPath(), fileId);
        _expectNoQuarantineEntries(exportsPath());
        expect(
          _entries(exportsPath()),
          isEmpty,
          reason: 'a cancelled pull leaves no export, temp or quarantine file',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'a cancel raised on the first post-coverage validity check keeps the '
      'existing export (positive control)',
      () async {
        final fileId = 1790000220;
        final sentinel = List<int>.generate(
          _frameBytes,
          (i) => (0x40 + (i % 32)) & 0xFF,
        );
        await Directory(exportsPath()).create(recursive: true);
        await File(opusPath(fileId)).writeAsBytes(sentinel);

        final fake = _completePull();
        addTearDown(fake.close);

        final outcome = await _pullCancellingOnCheck(
          fake,
          fileId,
          checkToCancelOn: 1,
        );

        expect(
          outcome.owning,
          isFalse,
          reason: 'the cancellation fired from the first tail validity check',
        );
        expect(outcome.checksAfterComplete, greaterThanOrEqualTo(1));
        _expectFailure(
          outcome.error,
          reason: 'the pre-drain validity check already aborts the pull',
        );
        expect(outcome.error, isA<BleFilePullCancelled>());
        expect(
          await File(opusPath(fileId)).readAsBytes(),
          sentinel,
          reason: 'a late cancel must not replace the existing export',
        );
        _expectNoAttemptTemps(exportsPath(), fileId);
        _expectNoQuarantineEntries(exportsPath());
        expect(_entries(exportsPath()), ['$fileId.opus']);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'a cancel raised on the first post-coverage validity check leaves no '
      'export for a fresh pull (positive control)',
      () async {
        final fileId = 1790000230;

        final fake = _completePull();
        addTearDown(fake.close);

        final outcome = await _pullCancellingOnCheck(
          fake,
          fileId,
          checkToCancelOn: 1,
        );

        expect(outcome.owning, isFalse);
        expect(outcome.checksAfterComplete, greaterThanOrEqualTo(1));
        _expectFailure(
          outcome.error,
          reason: 'the pre-drain validity check already aborts the pull',
        );
        expect(outcome.error, isA<BleFilePullCancelled>());
        expect(File(opusPath(fileId)).existsSync(), isFalse);
        _expectNoAttemptTemps(exportsPath(), fileId);
        _expectNoQuarantineEntries(exportsPath());
        expect(_entries(exportsPath()), isEmpty);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );
  });
}

// ── Late-cancel harness ───────────────────────────────────────────────────

/// A pull whose `stillValid` callback counts the checks made after the last
/// slice completed coverage and, on the [checkToCancelOn]-th such check,
/// schedules a microtask that drops ownership and cancels the pull right after
/// that check answered `true`.
///
/// This mirrors a link loss/remote cancel arriving in the window between a
/// validity check and the asynchronous flush/close/rename that follows it,
/// using only the public pull API so the behaviour is observable on the
/// baseline as well.
Future<_CancelOutcome> _pullCancellingOnCheck(
  _FakePull fake,
  int fileId, {
  required int checkToCancelOn,
}) async {
  var complete = false;
  var owning = true;
  var checksAfterComplete = 0;
  final error = await _errorOf(
    fake.pull.pullFile(
      _file(fileId, 2),
      onProgress: (received, expected) {
        if (received == expected) complete = true;
      },
      stillValid: () {
        if (complete && owning && ++checksAfterComplete == checkToCancelOn) {
          scheduleMicrotask(() {
            owning = false;
            fake.pull.cancel();
          });
        }
        return owning;
      },
    ),
  );
  return _CancelOutcome(
    error: error,
    owning: owning,
    checksAfterComplete: checksAfterComplete,
  );
}

class _CancelOutcome {
  const _CancelOutcome({
    required this.error,
    required this.owning,
    required this.checksAfterComplete,
  });

  final Object? error;
  final bool owning;
  final int checksAfterComplete;
}

_FakePull _completePull() => _FakePull(
  (_) => [
    _shortHeadPacket(),
    _plainPacket(0),
    _plainPacket(1),
    _donePacket(),
  ],
);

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

// ── Filesystem helpers ────────────────────────────────────────────────────

/// Relative paths of every file/link under [rootPath], sorted.
List<String> _entries(String rootPath) {
  final dir = Directory(rootPath);
  if (!dir.existsSync()) return const <String>[];
  final names = <String>[
    for (final entity in dir.listSync(recursive: true, followLinks: false))
      if (entity is File || entity is Link)
        entity.path.substring(dir.path.length + 1),
  ];
  names.sort();
  return names;
}

/// Asserts that no `<id>.opus.part` or `<id>.opus.part.<n>` temp remains.
void _expectNoAttemptTemps(String rootPath, int fileId) {
  final pattern = RegExp(
    '^${RegExp.escape('$fileId.opus.part')}(\\.\\d+)?\$',
  );
  final temps = [
    for (final name in _entries(rootPath))
      if (pattern.hasMatch(p.basename(name))) name,
  ];
  expect(
    temps,
    isEmpty,
    reason: 'a cancelled pull must not leave any attempt temp behind',
  );
}

/// Asserts that `<rootPath>/.quarantine` either does not exist or is empty.
void _expectNoQuarantineEntries(String rootPath) {
  final dir = Directory(p.join(rootPath, '.quarantine'));
  if (!dir.existsSync()) return;
  expect(
    dir.listSync(recursive: true, followLinks: false),
    isEmpty,
    reason: 'a cancelled pull must not quarantine anything',
  );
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
