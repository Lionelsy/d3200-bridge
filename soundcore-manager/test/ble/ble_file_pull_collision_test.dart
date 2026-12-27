// Offline BLE pull: publish collisions through an injected provenance index
// and publisher.
//
// With the publisher wired to a provenance index, publishing `<id>.opus`
// decides from the recorded identity of the existing target:
//  * a strict-prefix fragment recorded for the same device is repaired in
//    place (same identity, source version advanced, no quarantine);
//  * a prefix from another device or a non-prefix file from the same device
//    is preserved to `.quarantine/` and published as a new identity;
//  * a byte-identical file keeps its identity and version for the same device
//    and gets a new identity for another device without quarantine;
//  * a symlinked target is refused with BleError(publishFailed) and left
//    untouched.
//
// The baseline-compiling owner of the default-publisher collision scenarios is ble_file_pull_overwrite_preservation_test.dart.
//
// Fully offline: scripted packet streams, a fake transport write, an in-memory
// provenance index and an isolated temp directory via a mocked path_provider
// channel. No device, no ports.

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
import 'package:anker_recorder/state/local_file_fingerprint.dart';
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
  String quarantinePath() => '${exportsPath()}/.quarantine';

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('ble-collision-');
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

  group('injected publisher and provenance', () {
    test(
      'a strict-prefix fragment recorded for the same device is repaired in '
      'place',
      () async {
        final fileId = 1780000420;
        // The existing file is the first frame of the incoming transfer.
        final oldBytes = _plainPayload(0);
        await Directory(exportsPath()).create(recursive: true);
        await File(opusPath(fileId)).writeAsBytes(oldBytes);

        final index = ExportProvenanceIndex(enabled: false);
        final identity = index.allocateIdentity();
        _recordOpus(
          index,
          opusPath(fileId),
          identity: identity,
          sourceVersion: 1,
          sourceBytes: oldBytes.length,
          deviceId: 'A',
        );
        final fake = _FakePull(
          (_) => [
            _shortHeadPacket(),
            _plainPacket(0),
            _plainPacket(1),
            _donePacket(),
          ],
          publisher: LocalExportPublisher(index: index),
          deviceId: 'A',
        );
        addTearDown(fake.close);

        final path = await fake.pull
            .pullFile(_file(fileId, 2))
            .timeout(_settleLimit);
        final bytes = await File(path).readAsBytes();

        expect(path, opusPath(fileId));
        expect(bytes, [..._plainPayload(0), ..._plainPayload(1)]);
        final record = index.recordFor(opusPath(fileId));
        expect(record, isNotNull, reason: 'the repaired publish is recorded');
        expect(record!.role, ExportFileRole.opus);
        expect(record.identity, identity, reason: 'a prefix repair keeps g');
        expect(
          record.sourceVersion,
          2,
          reason: 'a prefix repair advances the source version',
        );
        expect(record.sourceBytes, 2 * _frameBytes);
        expect(record.bytes, 2 * _frameBytes);
        expect(record.deviceId, 'A');
        expect(record.origin, ExportOrigin.ble);
        expect(
          _entries(quarantinePath()),
          isEmpty,
          reason: 'in-place repair moves nothing to quarantine',
        );
        expect(_entries(exportsPath()), ['$fileId.opus']);
        expect(index.recordsForFileId(fileId), hasLength(1));
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'a prefix fragment recorded for another device is preserved and '
      'published as a new identity',
      () async {
        final fileId = 1780000430;
        final oldBytes = _plainPayload(0);
        await Directory(exportsPath()).create(recursive: true);
        await File(opusPath(fileId)).writeAsBytes(oldBytes);

        final index = ExportProvenanceIndex(enabled: false);
        final previous = index.allocateIdentity();
        _recordOpus(
          index,
          opusPath(fileId),
          identity: previous,
          sourceVersion: 1,
          sourceBytes: oldBytes.length,
          deviceId: 'A',
        );
        final fake = _FakePull(
          (_) => [
            _shortHeadPacket(),
            _plainPacket(0),
            _plainPacket(1),
            _donePacket(),
          ],
          publisher: LocalExportPublisher(index: index),
          deviceId: 'B',
        );
        addTearDown(fake.close);

        final path = await fake.pull
            .pullFile(_file(fileId, 2))
            .timeout(_settleLimit);
        final bytes = await File(path).readAsBytes();

        expect(path, opusPath(fileId));
        expect(bytes, [..._plainPayload(0), ..._plainPayload(1)]);
        _expectPreservedOpus(exportsPath(), fileId, oldBytes);
        final record = index.recordFor(opusPath(fileId));
        expect(record, isNotNull);
        expect(
          record!.identity,
          isNot(previous),
          reason: 'another device publishing over it is a new identity',
        );
        expect(record.identity, greaterThanOrEqualTo(1));
        expect(record.sourceVersion, 1);
        expect(record.sourceBytes, 2 * _frameBytes);
        expect(record.bytes, 2 * _frameBytes);
        expect(record.deviceId, 'B');
        expect(record.origin, ExportOrigin.ble);
        expect(index.recordsForFileId(fileId), hasLength(1));
        expect(_partEntries(exportsPath()), isEmpty);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'a same-length different recording recorded for the same device is '
      'preserved and published as a new identity',
      () async {
        final fileId = 1780000440;
        // Same id and same length as the incoming file, but different bytes.
        final oldBytes = <int>[
          ..._plainPayload(0),
          ...(_plainPayload(1)..[1] = 0x66),
        ];
        await Directory(exportsPath()).create(recursive: true);
        await File(opusPath(fileId)).writeAsBytes(oldBytes);

        final index = ExportProvenanceIndex(enabled: false);
        final previous = index.allocateIdentity();
        _recordOpus(
          index,
          opusPath(fileId),
          identity: previous,
          sourceVersion: 1,
          sourceBytes: oldBytes.length,
          deviceId: 'A',
        );
        final fake = _FakePull(
          (_) => [
            _shortHeadPacket(),
            _plainPacket(0),
            _plainPacket(1),
            _donePacket(),
          ],
          publisher: LocalExportPublisher(index: index),
          deviceId: 'A',
        );
        addTearDown(fake.close);

        final path = await fake.pull
            .pullFile(_file(fileId, 2))
            .timeout(_settleLimit);
        final bytes = await File(path).readAsBytes();

        expect(path, opusPath(fileId));
        expect(bytes, [..._plainPayload(0), ..._plainPayload(1)]);
        _expectPreservedOpus(exportsPath(), fileId, oldBytes);
        final record = index.recordFor(opusPath(fileId));
        expect(record, isNotNull);
        expect(
          record!.identity,
          isNot(previous),
          reason: 'a same-length non-identical file is another recording',
        );
        expect(record.sourceVersion, 1);
        expect(record.sourceBytes, 2 * _frameBytes);
        expect(record.bytes, 2 * _frameBytes);
        expect(record.deviceId, 'A');
        expect(record.origin, ExportOrigin.ble);
        expect(index.recordsForFileId(fileId), hasLength(1));
        expect(_partEntries(exportsPath()), isEmpty);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'a byte-identical copy recorded for the same device keeps its identity '
      'and version',
      () async {
        final fileId = 1780000450;
        final identical = <int>[..._plainPayload(0), ..._plainPayload(1)];
        await Directory(exportsPath()).create(recursive: true);
        await File(opusPath(fileId)).writeAsBytes(identical);

        final index = ExportProvenanceIndex(enabled: false);
        final identity = index.allocateIdentity();
        _recordOpus(
          index,
          opusPath(fileId),
          identity: identity,
          sourceVersion: 2,
          sourceBytes: identical.length,
          deviceId: 'A',
        );
        final fake = _FakePull(
          (_) => [
            _shortHeadPacket(),
            _plainPacket(0),
            _plainPacket(1),
            _donePacket(),
          ],
          publisher: LocalExportPublisher(index: index),
          deviceId: 'A',
        );
        addTearDown(fake.close);

        final path = await fake.pull
            .pullFile(_file(fileId, 2))
            .timeout(_settleLimit);
        final bytes = await File(path).readAsBytes();

        expect(path, opusPath(fileId));
        expect(bytes, identical);
        final record = index.recordFor(opusPath(fileId));
        expect(record, isNotNull);
        expect(record!.identity, identity, reason: 'identical bytes keep g');
        expect(
          record.sourceVersion,
          2,
          reason: 'identical bytes keep the source version',
        );
        expect(record.sourceBytes, identical.length);
        expect(record.bytes, identical.length);
        expect(record.deviceId, 'A');
        expect(
          _entries(quarantinePath()),
          isEmpty,
          reason: 'an identical copy is never quarantined',
        );
        expect(_entries(exportsPath()), ['$fileId.opus']);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'a byte-identical copy recorded for another device gets a new identity '
      'without quarantine',
      () async {
        final fileId = 1780000460;
        final identical = <int>[..._plainPayload(0), ..._plainPayload(1)];
        await Directory(exportsPath()).create(recursive: true);
        await File(opusPath(fileId)).writeAsBytes(identical);

        final index = ExportProvenanceIndex(enabled: false);
        final previous = index.allocateIdentity();
        _recordOpus(
          index,
          opusPath(fileId),
          identity: previous,
          sourceVersion: 2,
          sourceBytes: identical.length,
          deviceId: 'A',
        );
        final fake = _FakePull(
          (_) => [
            _shortHeadPacket(),
            _plainPacket(0),
            _plainPacket(1),
            _donePacket(),
          ],
          publisher: LocalExportPublisher(index: index),
          deviceId: 'B',
        );
        addTearDown(fake.close);

        final path = await fake.pull
            .pullFile(_file(fileId, 2))
            .timeout(_settleLimit);
        final bytes = await File(path).readAsBytes();

        expect(path, opusPath(fileId));
        expect(bytes, identical);
        final record = index.recordFor(opusPath(fileId));
        expect(record, isNotNull);
        expect(
          record!.identity,
          isNot(previous),
          reason: 'another device mints a new identity for identical bytes',
        );
        expect(record.sourceVersion, 1);
        expect(record.sourceBytes, identical.length);
        expect(record.deviceId, 'B');
        expect(
          _entries(quarantinePath()),
          isEmpty,
          reason: 'identical bytes are replaced without quarantine',
        );
        expect(_entries(exportsPath()), ['$fileId.opus']);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'a symlinked export target is refused and the link is left untouched',
      () async {
        final fileId = 1780000470;
        await Directory(exportsPath()).create(recursive: true);
        final outside = File('${directory.path}/outside-$fileId.opus');
        final sentinel = List<int>.generate(64, (i) => 0x20 + (i % 16));
        await outside.writeAsBytes(sentinel);
        await Link(opusPath(fileId)).create(outside.path);

        final index = ExportProvenanceIndex(enabled: false);
        final fake = _FakePull(
          (_) => [
            _shortHeadPacket(),
            _plainPacket(0),
            _plainPacket(1),
            _donePacket(),
          ],
          publisher: LocalExportPublisher(index: index),
          deviceId: 'A',
        );
        addTearDown(fake.close);

        final error = await _errorOf(fake.pull.pullFile(_file(fileId, 2)));

        _expectFailure(error);
        expect(error, isA<BleError>());
        final bleError = error as BleError;
        expect(bleError.kind, BleFailureKind.publishFailed);
        expect(bleError.message, AppL10n.current.bleErrorPublishFailed);
        expect(
          FileSystemEntity.typeSync(opusPath(fileId), followLinks: false),
          FileSystemEntityType.link,
          reason: 'the symlink itself stays in place',
        );
        expect(await File(opusPath(fileId)).readAsBytes(), sentinel);
        expect(await outside.readAsBytes(), sentinel);
        expect(
          index.recordFor(opusPath(fileId)),
          isNull,
          reason: 'a refused publish records nothing',
        );
        expect(
          File(partPath(fileId)).readAsBytesSync(),
          [..._plainPayload(0), ..._plainPayload(1)],
          reason: 'the verified staged bytes are kept for diagnosis',
        );
        expect(
          Directory(quarantinePath()).existsSync(),
          isFalse,
          reason: 'a refused target creates no quarantine',
        );
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );
  });
}

// ── Provenance and filesystem helpers ─────────────────────────────────────

/// Records [path] as a verified opus export of the given identity/version.
void _recordOpus(
  ExportProvenanceIndex index,
  String path, {
  required int identity,
  required int sourceVersion,
  required int sourceBytes,
  required String? deviceId,
}) {
  final fingerprint = LocalFileFingerprint.capture(
    path,
    expectedLength: sourceBytes,
  );
  expect(
    fingerprint,
    isNotNull,
    reason: 'the synthetic export at $path must be fingerprintable',
  );
  index.recordVerified(
    path: path,
    role: ExportFileRole.opus,
    origin: ExportOrigin.ble,
    identity: identity,
    sourceVersion: sourceVersion,
    sourceBytes: sourceBytes,
    deviceId: deviceId,
    bytes: fingerprint!.length,
    modifiedUs: fingerprint.modifiedUs,
    changedUs: fingerprint.changedUs,
    sampleDigest: fingerprint.sampleDigest,
  );
}

/// Asserts that exactly one copy of [oldBytes] survives in `.quarantine/`
/// under a legacy-quarantine opus name for [fileId]; returns that file.
File _expectPreservedOpus(String exportsRoot, int fileId, List<int> oldBytes) {
  final preserved = _filesWithBytes(exportsRoot, oldBytes);
  expect(
    preserved,
    hasLength(1),
    reason: 'the exact old bytes must survive somewhere under exports',
  );
  final preservedPath = p.normalize(preserved.single.path);
  expect(
    p.dirname(preservedPath),
    p.join(exportsRoot, '.quarantine'),
    reason: 'preserved bytes live in the quarantine directory',
  );
  expect(
    _isQuarantineName(p.basename(preservedPath), fileId, '.opus'),
    isTrue,
    reason: 'preserved name keeps the recording id and legacy marker',
  );
  return preserved.single;
}

bool _isQuarantineName(String name, int fileId, String suffix) {
  final pattern = RegExp(
    '^$fileId\\.quarantined-legacy-\\d+${RegExp.escape(suffix)}\$',
  );
  return pattern.hasMatch(name);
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

/// Relative paths of all regular files under [rootPath], sorted.
List<String> _entries(String rootPath) => [
  for (final file in _filesUnder(rootPath))
    file.path.substring(rootPath.length + 1),
];

/// Files under [rootPath] whose bytes equal [expected] exactly.
List<File> _filesWithBytes(String rootPath, List<int> expected) => [
  for (final file in _filesUnder(rootPath))
    if (_sameBytes(file.readAsBytesSync(), expected)) file,
];

/// Relative paths of files under [rootPath] that look like a partial temp.
List<String> _partEntries(String rootPath) => [
  for (final name in _entries(rootPath))
    if (name.contains('.part')) name,
];

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

// ── Harness ───────────────────────────────────────────────────────────────

class _FakePull {
  _FakePull(this._script, {LocalExportPublisher? publisher, String? deviceId}) {
    pull = publisher == null
        ? BleFilePull(
            packets: _packets.stream,
            write: _onWrite,
            crypto: DeviceCrypto(),
          )
        : BleFilePull(
            packets: _packets.stream,
            write: _onWrite,
            crypto: DeviceCrypto(),
            publisher: publisher,
          );
    pull.deviceId = deviceId;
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
