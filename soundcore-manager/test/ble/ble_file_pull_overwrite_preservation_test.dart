// Offline BLE pull: collision preservation at the publish point.
//
// A completed single-file download publishes `<id>.opus` through the default
// publisher. It must never silently overwrite different-content old bytes:
//  * a different-content existing export (longer or same length) is moved to
//    `<exports>/.quarantine/` (byte-identical, named `<id>.*.opus`) before the
//    new bytes appear at the target, and no attempt temp is left behind;
//  * a companion `<id>.wav` of the old recording follows the old export into
//    quarantine instead of surviving beside the new recording, including when
//    the export target `<id>.opus` is missing and the new copy is created;
//  * a byte-identical existing export is kept as a single copy without any
//    quarantine entry (control case);
//  * a symlink or a directory at the target path is refused: the pull throws
//    and the link path / directory content stays untouched.
//
// Fully offline: scripted packet streams through a real `BleFilePull`
// constructed with the default publish path, a fake transport write, and an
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
  String wavPath(int fileId) => '${exportsPath()}/$fileId.wav';
  String partPath(int fileId) => '${exportsPath()}/$fileId.opus.part';

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('ble-overwrite-');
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

  group('publishing over an existing export', () {
    test(
      'a complete download over a different-content shorter export preserves '
      'the old bytes in quarantine',
      () async {
        final fileId = 1791000100;
        final oldBytes = _distinctiveBytes(_frameBytes, seed: 0x40);
        final newBytes = _twoFrameDownload();
        await Directory(exportsPath()).create(recursive: true);
        await File(opusPath(fileId)).writeAsBytes(oldBytes);

        final fake = _FakePull(
          (_) => [
            _shortHeadPacket(),
            _plainPacket(0),
            _plainPacket(1),
            _donePacket(),
          ],
        );
        addTearDown(fake.close);

        final outcome = await _runPull(fake.pull, _file(fileId, 2));

        expect(outcome.error, isNull, reason: 'the download must succeed');
        expect(outcome.path, opusPath(fileId));
        expect(
          await File(opusPath(fileId)).readAsBytes(),
          newBytes,
          reason: 'the target holds the newly downloaded bytes',
        );

        final preserved = _expectPreservedInQuarantine(
          exportsPath(),
          fileId,
          oldBytes,
          suffix: '.opus',
        );
        _expectQuarantineFileCount(exportsPath(), 1);
        _expectNoAttemptTemps(exportsPath());
        expect(
          _entries(exportsPath()).toSet(),
          {'.quarantine/${p.basename(preserved.path)}', '$fileId.opus'},
          reason: 'the old bytes live in quarantine and nothing else remains',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'a complete download of the same length but different content preserves '
      'the old bytes in quarantine',
      () async {
        final fileId = 1791000110;
        final oldBytes = _distinctiveBytes(_frameBytes, seed: 0x40);
        final newBytes = _plainPayload(0);
        expect(
          oldBytes.length,
          newBytes.length,
          reason: 'the two exports must have the same length',
        );
        await Directory(exportsPath()).create(recursive: true);
        await File(opusPath(fileId)).writeAsBytes(oldBytes);

        final fake = _FakePull(
          (_) => [
            _shortHeadPacket(),
            _plainPacket(0),
            _donePacket(),
          ],
        );
        addTearDown(fake.close);

        final outcome = await _runPull(fake.pull, _file(fileId, 1));

        expect(outcome.error, isNull, reason: 'the download must succeed');
        expect(outcome.path, opusPath(fileId));
        final targetBytes = await File(opusPath(fileId)).readAsBytes();
        expect(
          targetBytes,
          newBytes,
          reason: 'the target holds the newly downloaded bytes',
        );
        expect(
          targetBytes,
          isNot(equals(oldBytes)),
          reason: 'same length must not hide the different content',
        );

        final preserved = _expectPreservedInQuarantine(
          exportsPath(),
          fileId,
          oldBytes,
          suffix: '.opus',
        );
        _expectQuarantineFileCount(exportsPath(), 1);
        _expectNoAttemptTemps(exportsPath());
        expect(
          _entries(exportsPath()).toSet(),
          {'.quarantine/${p.basename(preserved.path)}', '$fileId.opus'},
          reason: 'the old bytes live in quarantine and nothing else remains',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'publishing a byte-identical export keeps a single copy and leaves no '
      'quarantine entry (positive control)',
      () async {
        final fileId = 1791000120;
        final bytes = _twoFrameDownload();
        await Directory(exportsPath()).create(recursive: true);
        await File(opusPath(fileId)).writeAsBytes(bytes);

        final fake = _FakePull(
          (_) => [
            _shortHeadPacket(),
            _plainPacket(0),
            _plainPacket(1),
            _donePacket(),
          ],
        );
        addTearDown(fake.close);

        final outcome = await _runPull(fake.pull, _file(fileId, 2));

        expect(outcome.error, isNull, reason: 'the download must succeed');
        expect(outcome.path, opusPath(fileId));
        expect(
          await File(opusPath(fileId)).readAsBytes(),
          bytes,
          reason: 'the identical target bytes stay unchanged',
        );
        expect(
          _filesWithBytes(exportsPath(), bytes),
          hasLength(1),
          reason: 'exactly one copy of the bytes exists under exports',
        );
        _expectNoQuarantineEntries(exportsPath());
        _expectNoAttemptTemps(exportsPath());
        expect(_entries(exportsPath()), ['$fileId.opus']);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'a conflicting download also quarantines the companion wav of the old '
      'recording',
      () async {
        final fileId = 1791000130;
        final oldOpus = _distinctiveBytes(_frameBytes, seed: 0x40);
        final oldWav = List<int>.generate(96, (i) => (0x10 + i) & 0xFF);
        final newBytes = _twoFrameDownload();
        await Directory(exportsPath()).create(recursive: true);
        await File(opusPath(fileId)).writeAsBytes(oldOpus);
        await File(wavPath(fileId)).writeAsBytes(oldWav);

        final fake = _FakePull(
          (_) => [
            _shortHeadPacket(),
            _plainPacket(0),
            _plainPacket(1),
            _donePacket(),
          ],
        );
        addTearDown(fake.close);

        final outcome = await _runPull(fake.pull, _file(fileId, 2));

        expect(outcome.error, isNull, reason: 'the download must succeed');
        expect(outcome.path, opusPath(fileId));
        expect(await File(opusPath(fileId)).readAsBytes(), newBytes);

        final preservedOpus = _expectPreservedInQuarantine(
          exportsPath(),
          fileId,
          oldOpus,
          suffix: '.opus',
        );
        final preservedWav = _expectPreservedInQuarantine(
          exportsPath(),
          fileId,
          oldWav,
          suffix: '.wav',
        );
        expect(
          File(wavPath(fileId)).existsSync(),
          isFalse,
          reason: 'the old recording no longer owns the canonical wav',
        );
        _expectQuarantineFileCount(exportsPath(), 2);
        _expectNoAttemptTemps(exportsPath());
        expect(
          _entries(exportsPath()).toSet(),
          {
            '.quarantine/${p.basename(preservedOpus.path)}',
            '.quarantine/${p.basename(preservedWav.path)}',
            '$fileId.opus',
          },
          reason: 'old opus and old wav are quarantined, new opus is published',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'a symlinked export target is refused without touching the link or its '
      'target',
      () async {
        final fileId = 1791000140;
        final sentinel = List<int>.generate(64, (i) => (0x20 + i) & 0xFF);
        await Directory(exportsPath()).create(recursive: true);
        final outside = File('${directory.path}/outside-$fileId.opus');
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

        final outcome = await _runPull(fake.pull, _file(fileId, 2));
        final staged = _twoFrameDownload();

        _expectFailure(
          outcome.error,
          reason: 'a symlink is never a safe publish target',
        );
        expect(
          outcome.error,
          isA<BleError>(),
          reason: 'the publish refusal surfaces as a BLE error',
        );
        expect(
          FileSystemEntity.typeSync(opusPath(fileId), followLinks: false),
          FileSystemEntityType.link,
          reason: 'the symlink itself must stay in place',
        );
        expect(
          Link(opusPath(fileId)).targetSync(),
          outside.path,
          reason: 'the symlink still points at the same place',
        );
        expect(
          await outside.readAsBytes(),
          sentinel,
          reason: 'the link target must stay byte-identical',
        );
        _expectNoQuarantineEntries(exportsPath());
        _expectNoNumberedAttemptTemps(exportsPath(), fileId);
        expect(
          File(partPath(fileId)).existsSync(),
          isTrue,
          reason: 'the verified staged bytes are kept for diagnosis',
        );
        expect(
          File(partPath(fileId)).readAsBytesSync(),
          staged,
          reason: 'the kept part file holds the staged bytes',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'a directory at the export target is refused and left untouched',
      () async {
        final fileId = 1791000150;
        final dirTarget = Directory(opusPath(fileId));
        await dirTarget.create(recursive: true);
        final inner = File(p.join(dirTarget.path, 'keep.bin'));
        final innerBytes = const [1, 2, 3, 4, 5, 6, 7];
        await inner.writeAsBytes(innerBytes);

        final fake = _FakePull(
          (_) => [
            _shortHeadPacket(),
            _plainPacket(0),
            _plainPacket(1),
            _donePacket(),
          ],
        );
        addTearDown(fake.close);

        final outcome = await _runPull(fake.pull, _file(fileId, 2));
        final staged = _twoFrameDownload();

        _expectFailure(
          outcome.error,
          reason: 'a directory is never a safe publish target',
        );
        expect(
          outcome.error,
          isA<BleError>(),
          reason: 'the publish refusal surfaces as a BLE error',
        );
        expect(
          FileSystemEntity.typeSync(opusPath(fileId), followLinks: false),
          FileSystemEntityType.directory,
          reason: 'the directory must stay in place',
        );
        expect(
          inner.existsSync(),
          isTrue,
          reason: 'the directory content must not be removed',
        );
        expect(
          inner.readAsBytesSync(),
          innerBytes,
          reason: 'the directory content must stay byte-identical',
        );
        expect(
          dirTarget.listSync().map((e) => p.basename(e.path)).toList(),
          ['keep.bin'],
          reason: 'nothing is added to the directory',
        );
        _expectNoQuarantineEntries(exportsPath());
        _expectNoNumberedAttemptTemps(exportsPath(), fileId);
        expect(
          File(partPath(fileId)).existsSync(),
          isTrue,
          reason: 'the verified staged bytes are kept for diagnosis',
        );
        expect(
          File(partPath(fileId)).readAsBytesSync(),
          staged,
          reason: 'the kept part file holds the staged bytes',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );
  });

  group('companion wav', () {
    test(
      'a companion wav beside a missing export target is quarantined when the '
      'new copy is created',
      () async {
        final fileId = 1791000160;
        final oldWav = List<int>.generate(96, (i) => (0x10 + i) & 0xFF);
        final newBytes = _twoFrameDownload();
        await Directory(exportsPath()).create(recursive: true);
        await File(wavPath(fileId)).writeAsBytes(oldWav);

        final fake = _FakePull(
          (_) => [
            _shortHeadPacket(),
            _plainPacket(0),
            _plainPacket(1),
            _donePacket(),
          ],
        );
        addTearDown(fake.close);

        final outcome = await _runPull(fake.pull, _file(fileId, 2));

        expect(outcome.error, isNull, reason: 'the download must succeed');
        expect(outcome.path, opusPath(fileId));
        expect(
          await File(opusPath(fileId)).readAsBytes(),
          newBytes,
          reason: 'the target holds the newly downloaded bytes',
        );

        final preservedWav = _expectPreservedInQuarantine(
          exportsPath(),
          fileId,
          oldWav,
          suffix: '.wav',
        );
        expect(
          _isQuarantineName(p.basename(preservedWav.path), fileId, '.wav'),
          isTrue,
          reason: 'the preserved wav keeps the legacy quarantine naming',
        );
        expect(
          File(wavPath(fileId)).existsSync(),
          isFalse,
          reason: 'a newly created opus does not inherit the old wav',
        );
        _expectQuarantineFileCount(exportsPath(), 1);
        _expectNoAttemptTemps(exportsPath());
        expect(
          _entries(exportsPath()).toSet(),
          {'.quarantine/${p.basename(preservedWav.path)}', '$fileId.opus'},
          reason: 'old wav is quarantined and the new opus is published',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );
  });
}

// ── Publish outcome harness ───────────────────────────────────────────────

class _PullOutcome {
  const _PullOutcome({required this.path, required this.error});

  final String? path;
  final Object? error;
}

Future<_PullOutcome> _runPull(
  BleFilePull pull,
  OfflineFileEntry file,
) async {
  try {
    final path = await pull
        .pullFile(file)
        .timeout(
          _settleLimit,
          onTimeout: () => throw const _HarnessTimeout(),
        );
    return _PullOutcome(path: path, error: null);
  } catch (error) {
    return _PullOutcome(path: null, error: error);
  }
}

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

// ── Filesystem assertions ─────────────────────────────────────────────────

/// Distinctive synthetic export bytes that never equal a plaintext slice.
List<int> _distinctiveBytes(int length, {required int seed}) =>
    List<int>.generate(length, (i) => (seed + (i % 32)) & 0xFF);

List<int> _twoFrameDownload() => [
  ..._plainPayload(0),
  ..._plainPayload(1),
];

/// Asserts that exactly one copy of [oldBytes] survives anywhere under
/// [exportsRoot], inside `<exports>/.quarantine/`, with a name that starts
/// with `<fileId>.` and ends with [suffix]; returns that file.
File _expectPreservedInQuarantine(
  String exportsRoot,
  int fileId,
  List<int> oldBytes, {
  required String suffix,
}) {
  final matches = _filesWithBytes(exportsRoot, oldBytes);
  expect(
    matches,
    hasLength(1),
    reason: 'the exact old bytes must survive exactly once under exports',
  );
  final preserved = matches.single;
  final normalized = p.normalize(preserved.path);
  expect(
    p.dirname(normalized),
    p.join(exportsRoot, '.quarantine'),
    reason: 'preserved bytes live in the quarantine directory',
  );
  final name = p.basename(normalized);
  expect(
    name,
    startsWith('$fileId.'),
    reason: 'the preserved name keeps the recording id prefix',
  );
  expect(
    name,
    endsWith(suffix),
    reason: 'the preserved name keeps the original suffix',
  );
  return preserved;
}

/// Whether [name] is `<fileId>.quarantined-legacy-<micros><suffix>`.
bool _isQuarantineName(String name, int fileId, String suffix) {
  final pattern = RegExp(
    '^$fileId\\.quarantined-legacy-\\d+${RegExp.escape(suffix)}\$',
  );
  return pattern.hasMatch(name);
}

/// Files under `<rootPath>/.quarantine`, recursively (symlinks excluded).
List<File> _quarantineFiles(String rootPath) =>
    _filesUnder(p.join(rootPath, '.quarantine'));

void _expectQuarantineFileCount(String rootPath, int expected) {
  expect(
    _quarantineFiles(rootPath),
    hasLength(expected),
    reason: 'quarantine must hold exactly $expected preserved file(s)',
  );
}

/// Asserts that `<rootPath>/.quarantine` either does not exist or is empty.
void _expectNoQuarantineEntries(String rootPath) {
  final dir = Directory(p.join(rootPath, '.quarantine'));
  if (!dir.existsSync()) return;
  expect(
    dir.listSync(recursive: true, followLinks: false),
    isEmpty,
    reason: 'no quarantine entry may be created',
  );
}

/// Asserts that no `.part` or `.part.<n>` entry remains under [rootPath].
void _expectNoAttemptTemps(String rootPath) {
  final temps = [
    for (final name in _entries(rootPath))
      if (p.basename(name).contains('.part')) name,
  ];
  expect(
    temps,
    isEmpty,
    reason: 'a successful publish leaves no attempt temp behind',
  );
}

/// Asserts that no numbered attempt temp `<id>.opus.part.<n>` remains.
void _expectNoNumberedAttemptTemps(String rootPath, int fileId) {
  final pattern = RegExp(
    '^${RegExp.escape('$fileId.opus.part')}\\.\\d+\$',
  );
  final temps = [
    for (final name in _entries(rootPath))
      if (pattern.hasMatch(p.basename(name))) name,
  ];
  expect(
    temps,
    isEmpty,
    reason: 'the attempt temp is never left under a numbered name',
  );
}

/// All regular files under [rootPath], recursively (symlinks excluded).
List<File> _filesUnder(String rootPath) {
  final dir = Directory(rootPath);
  if (!dir.existsSync()) return const <File>[];
  final files = <File>[];
  for (final entity in dir.listSync(recursive: true, followLinks: false)) {
    if (entity is File) files.add(entity);
  }
  files.sort((a, b) => a.path.compareTo(b.path));
  return files;
}

/// Relative paths of all files/links under [rootPath], sorted.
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

/// Files under [rootPath] whose bytes equal [expected] exactly.
List<File> _filesWithBytes(String rootPath, List<int> expected) => [
  for (final file in _filesUnder(rootPath))
    if (_sameBytes(file.readAsBytesSync(), expected)) file,
];

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

// ── Packet harness ────────────────────────────────────────────────────────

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
