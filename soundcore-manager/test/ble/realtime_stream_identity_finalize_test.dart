// Take identity, resume/finalize boundaries and accessor semantics for
// `RealtimeBleStream`.
//
// The stream records a take token per file id (`containsKey` distinguishes
// "never opened" from "opened with a null token"), keeps the slice dedup
// window per file, quarantines a reused id on a fresh take, and publishes no
// path for a suspect or superseded session. These tests pin:
//  * an in-process legacy -> resume with a null token appends to the same file;
//  * a cold process resume with a null token fails closed to fresh + quarantine;
//  * switching files clears the dedup window for the new file;
//  * a `resumeCurrentFile` re-arm overtaken by `stop()` returns false and does
//    not resurrect the session;
//  * a non-empty `<file>.opus.incomplete` directory forces the last-resort
//    `.opus` removal without harming the directory;
//  * the identity accessors and fresh-open epochs across fresh/resume/reuse.
//
// All data is synthetic and lives under an isolated temp root; no device,
// network or Keychain is involved.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _testRoot;

const int _frameBytes = 160;
const Duration _headBoundaryTimeout = Duration(seconds: 30);

File _export(int fileId) => File(_testRoot.exportPath(fileId));

Directory get _quarantineDir =>
    Directory(p.join(_testRoot.exportsDir.path, '.quarantine'));

List<File> _quarantinedFor(int fileId) {
  final dir = _quarantineDir;
  if (!dir.existsSync()) return const [];
  return dir.listSync().whereType<File>().where((file) {
    final name = p.basename(file.path);
    return name.startsWith('$fileId.quarantined-') &&
        !name.endsWith('.key.json');
  }).toList();
}

Future<void> _pump([int milliseconds = 0]) =>
    Future<void>.delayed(Duration(milliseconds: milliseconds));

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 4),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> _untilAsync(
  Future<bool> Function() predicate, {
  Duration timeout = const Duration(seconds: 4),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!await predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> _cleanupArtifacts(int fileId) async {
  Future<void> sweep(Directory dir) async {
    if (!await dir.exists()) return;
    await for (final entity in dir.list(followLinks: false)) {
      final name = p.basename(entity.path);
      if (name.startsWith('$fileId')) {
        try {
          await entity.delete(recursive: true);
        } catch (_) {}
      }
    }
  }

  await sweep(_testRoot.exportsDir);
  await sweep(_quarantineDir);
}

// ── synthetic protocol data ──────────────────────────────────────────────

Uint8List _bytes(int seed, int length) => Uint8List.fromList(
  List<int>.generate(length, (i) => (seed + i * 13) & 0xFF),
);

DecodedPacket _packet(
  int cmdType,
  int cmdId, {
  List<int> payload = const [],
  Uint8List? raw,
}) => DecodedPacket(
  raw: raw ?? Uint8List(0),
  statusByte: 1,
  cmdType: cmdType,
  cmdId: cmdId,
  payload: Uint8List.fromList(payload),
);

DecodedPacket _plainSlice(int seq, {int fill = 0x11, int first = 0xbc}) {
  final raw = Uint8List(9 + 4 + 1 + _frameBytes);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0; // flags
  raw[14] = first;
  for (var i = 15; i < raw.length; i++) {
    raw[i] = fill;
  }
  return _packet(RxCmd.transportType, RxCmd.fileSliceId, raw: raw);
}

Uint8List _slicePayload({int fill = 0x11, int first = 0xbc}) {
  final out = Uint8List(_frameBytes);
  out[0] = first;
  for (var i = 1; i < out.length; i++) {
    out[i] = fill;
  }
  return out;
}

/// One deterministic 160-byte plaintext Opus frame.
Uint8List _plainFrame(int seq) {
  final out = Uint8List(_frameBytes);
  for (var i = 0; i < out.length; i++) {
    out[i] = (0xbc + i + seq * 17) & 0xFF;
  }
  out[0] = 0xbc;
  return out;
}

/// A full 97-byte `1A/07` keyed head parsed by [AudioFileSecretKey.parseFrame].
DecodedPacket _keyedHead({
  required int fileId,
  int fileSize = 0,
  required Uint8List nonce,
  required Uint8List encryptedFileKey,
  required Uint8List sessionNonce,
  int errorCode = 0,
}) {
  final payload = Uint8List(87);
  payload.setRange(0, 4, u32Le(fileId));
  payload.setRange(4, 8, u32Le(fileSize));
  payload.setRange(8, 24, nonce);
  payload.setRange(24, 70, encryptedFileKey);
  payload.setRange(70, 86, sessionNonce);
  payload[86] = errorCode & 0xFF;
  final total = 10 + payload.length; // 97 bytes on the wire
  final body = <int>[
    0x09, 0xFF, 0x00, 0x00, 0x01, //
    RxCmd.transportType, RxCmd.fileHeadId,
    total & 0xFF, (total >> 8) & 0xFF,
    ...payload,
  ];
  final raw = Uint8List.fromList([...body, ProtocolFrame.checksum(body)]);
  return _packet(
    RxCmd.transportType,
    RxCmd.fileHeadId,
    payload: payload,
    raw: raw,
  );
}

/// One `1A/08` slice carrying [plain] encrypted with the per-file AES-CTR
/// stream (the cipher is symmetric, so the same call encrypts and decrypts).
DecodedPacket _encryptedSlice(
  int seq,
  Uint8List plain, {
  required Uint8List fileKey,
  required Uint8List nonce,
}) {
  final cipher = AesCtrStreamDecrypt(
    fileKey: fileKey,
    nonce: nonce,
  ).decryptChunk(plain, seq);
  if (cipher == null) throw StateError('test AES-CTR encryption failed');
  final raw = Uint8List(9 + 4 + 1 + _frameBytes);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw.setRange(14, 14 + _frameBytes, cipher);
  return _packet(RxCmd.transportType, RxCmd.fileSliceId, raw: raw);
}

bool _isStartFrame(List<int> frame) =>
    frame.length >= 7 &&
    frame[5] == RxCmd.transportType &&
    frame[6] == RxCmd.fileHeadId;

int _frameFileId(List<int> frame) =>
    frame.length < 17 ? -1 : readU32Le(frame, 13);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_realtime_identity_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_testRoot);
  });

  setUp(() async {
    final quarantine = _quarantineDir;
    if (await quarantine.exists()) await quarantine.delete(recursive: true);
    final keys = _testRoot.fileKeysFile;
    if (await keys.exists()) await keys.delete();
  });

  test('in-process legacy to resume with null token appends to the same file', () async {
    const fileId = 1700020101;
    final packets = StreamController<DecodedPacket>.broadcast();
    final writes = <List<int>>[];
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (frame) async {
        writes.add(List<int>.from(frame));
      },
      crypto: DeviceCrypto(),
    );
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      await _cleanupArtifacts(fileId);
    });

    await stream.startForFile(fileId);
    expect(stream.state.active, isTrue);
    expect(stream.hasTakeTokenForFile(fileId), isTrue);
    expect(stream.takeTokenForFile(fileId), isNull);

    packets.add(_plainSlice(0, fill: 0x11).withRxSeq(1));
    await _until(
      () => stream.state.bytesReceived == _frameBytes,
      reason: 'the legacy plaintext slice is written',
    );
    await stream.stop();
    expect(stream.state.path, _testRoot.exportPath(fileId));

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.resume,
      takeToken: null,
    );
    final resumed = stream.state;
    expect(resumed.active, isTrue);
    expect(resumed.resumedSession, isTrue);
    expect(resumed.bytesReceived, _frameBytes);
    expect(resumed.takeToken, isNull);
    expect(stream.hasTakeTokenForFile(fileId), isTrue);
    expect(stream.takeTokenForFile(fileId), isNull);
    expect(_quarantinedFor(fileId), isEmpty);

    final startFrames = writes
        .where((frame) => _isStartFrame(frame) && _frameFileId(frame) == fileId)
        .toList();
    expect(startFrames.length, 2);
    expect(readU32Le(startFrames.last, 9), _frameBytes);
    expect(readU32Le(startFrames.last, 13), fileId);

    packets.add(_plainSlice(1, fill: 0x22).withRxSeq(2));
    await _until(
      () => stream.state.bytesReceived == 2 * _frameBytes,
      reason: 'the resumed slice appends to the same file',
    );
    expect(stream.state.sequenceGaps, 0);
    expect(stream.state.integritySuspect, isFalse);
    final file = _export(fileId);
    await _untilAsync(
      () async => await file.length() == 2 * _frameBytes,
      reason: 'the appended slice is flushed to disk',
    );
    final bytes = await file.readAsBytes();
    expect(bytes.length, 2 * _frameBytes);
    expect(
      bytes.sublist(_frameBytes),
      orderedEquals(_slicePayload(fill: 0x22)),
    );

    await stream.stop();
    expect(stream.state.path, isNotNull);
    expect(stream.state.takeToken, isNull);
  });

  test('a cold stream resume with null token fails closed to fresh and quarantines', () async {
    const fileId = 1700020201;
    final canonical = _export(fileId);
    await canonical.parent.create(recursive: true);
    final original = List<int>.filled(_frameBytes, 0x44);
    await canonical.writeAsBytes(original);

    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (_) async {},
      crypto: DeviceCrypto(),
    );
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      await _cleanupArtifacts(fileId);
    });

    stream.seedTakeTokenForFile(fileId, null);
    expect(
      stream.hasTakeTokenForFile(fileId),
      isFalse,
      reason: 'a null seed is not an identity record',
    );

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.resume,
      takeToken: null,
    );
    final opened = stream.state;
    expect(opened.active, isTrue);
    expect(opened.resumedSession, isFalse);
    expect(opened.bytesReceived, 0);
    expect(opened.takeToken, isNull);
    expect(opened.quarantinedPath, isNotNull);

    final quarantined = File(opened.quarantinedPath!);
    expect(await quarantined.exists(), isTrue);
    expect(await quarantined.length(), _frameBytes);
    expect(await quarantined.readAsBytes(), orderedEquals(original));
    expect(p.basename(quarantined.path), contains('quarantined-legacy-'));
    await _untilAsync(
      () async => await canonical.exists() && await canonical.length() == 0,
      reason: 'the canonical file is reopened empty',
    );
    expect(await canonical.length(), 0);

    packets.add(_plainSlice(0, fill: 0x11).withRxSeq(1));
    await _until(
      () => stream.state.bytesReceived == _frameBytes,
      reason: 'the new take writes its first slice',
    );
    expect(stream.state.sequenceGaps, 0);
    expect(stream.state.integritySuspect, isFalse);
    await _untilAsync(
      () async => await canonical.length() == _frameBytes,
      reason: 'the new take is written to the canonical file',
    );
    expect(await canonical.length(), _frameBytes);
    expect(stream.hasTakeTokenForFile(fileId), isTrue);
    expect(stream.takeTokenForFile(fileId), isNull);
    await stream.stop();
  });

  test('switching files clears the dedup window for the new file', () async {
    const fileA = 1700020301;
    const fileB = 1700020302;
    const tokenA = 501;
    const tokenB = 502;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (_) async {},
      crypto: DeviceCrypto(),
    );
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      await _cleanupArtifacts(fileA);
      await _cleanupArtifacts(fileB);
    });

    await stream.startForFileWithMode(
      fileA,
      mode: RealtimeStartMode.fresh,
      takeToken: tokenA,
    );
    packets.add(_plainSlice(0, fill: 0x11).withRxSeq(1));
    packets.add(_plainSlice(1, fill: 0x12).withRxSeq(2));
    await _until(
      () => stream.state.bytesReceived == 2 * _frameBytes,
      reason: 'session A writes two slices',
    );

    final aFinalFuture = stream.stateStream.firstWhere(
      (state) =>
          !state.active && state.fileId == fileA && state.finalizeReason == 'switch',
    );

    await stream.startForFileWithMode(
      fileB,
      mode: RealtimeStartMode.fresh,
      takeToken: tokenB,
    );
    final aFinal = await aFinalFuture.timeout(const Duration(seconds: 4));
    expect(aFinal.finalizeReason, 'switch');
    expect(aFinal.path, _testRoot.exportPath(fileA));
    expect(aFinal.bytesReceived, 2 * _frameBytes);
    expect(stream.state.active, isTrue);
    expect(stream.state.fileId, fileB);
    expect(stream.state.takeToken, tokenB);

    // Same sequence number as A's first slice but different payload: the dedup
    // window must have been cleared for the new file.
    packets.add(_plainSlice(0, fill: 0x33).withRxSeq(3));
    await _until(
      () => stream.state.bytesReceived == _frameBytes,
      reason: 'session B accepts its first slice',
    );
    expect(stream.state.integritySuspect, isFalse);
    expect(stream.state.sequenceGaps, 0);
    final bFile = _export(fileB);
    await _untilAsync(
      () async => await bFile.exists() && await bFile.length() == _frameBytes,
      reason: 'the B export receives the slice',
    );
    final bytes = await bFile.readAsBytes();
    expect(bytes.length, _frameBytes);
    expect(bytes.first, 0xbc);
    expect(
      bytes.sublist(1).every((value) => value == 0x33),
      isTrue,
      reason: 'B carries its own payload, not A bytes',
    );
    expect(await File('${bFile.path}.incomplete').exists(), isFalse);
    await stream.stop();
  });

  test('resumeCurrentFile overtaken by stop returns false and does not resurrect active', () async {
    const fileId = 1700020401;
    const token = 804;
    final sessionKey = _bytes(0xA5, 32);
    final crypto = DeviceCrypto()..sessionKey = sessionKey;
    final fileKey = _bytes(0x77, 32);
    final nonce = _bytes(0x88, 16);
    final sessionNonce = _bytes(0x99, 16);
    final packets = StreamController<DecodedPacket>.broadcast();
    final writes = <List<int>>[];
    final gate = Completer<void>();
    var gateResume = false;
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (frame) async {
        writes.add(List<int>.from(frame));
        if (gateResume && _isStartFrame(frame)) {
          await gate.future;
        }
      },
      crypto: crypto,
      headBoundaryTimeout: _headBoundaryTimeout,
    );
    addTearDown(() async {
      if (!gate.isCompleted) gate.complete();
      await stream.dispose();
      await packets.close();
      await _cleanupArtifacts(fileId);
    });

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: token,
    );
    expect(stream.state.active, isTrue);

    final material = Uint8List.fromList([
      ...utf8.encode(DeviceCrypto.fileKeyMagic),
      ...fileKey,
    ]);
    final wrapped = DeviceCrypto.aesCtrDecrypt(
      data: material,
      key: sessionKey,
      iv: sessionNonce,
    );
    expect(wrapped, isNotNull);
    packets.add(
      _keyedHead(
        fileId: fileId,
        nonce: nonce,
        encryptedFileKey: wrapped!,
        sessionNonce: sessionNonce,
      ).withRxSeq(1),
    );
    await _until(
      () => crypto.hasFileDecryptor('$fileId'),
      reason: 'the keyed head initializes the decryptor',
    );

    packets.add(
      _encryptedSlice(0, _plainFrame(0), fileKey: fileKey, nonce: nonce)
          .withRxSeq(2),
    );
    await _until(
      () => stream.state.bytesReceived == _frameBytes,
      reason: 'the encrypted slice is decrypted into the export',
    );

    gateResume = true;
    final resume = stream.resumeCurrentFile();
    await _until(
      () => writes.where(_isStartFrame).length == 2,
      reason: 'the resume 1A/07 is on the wire (gated)',
    );
    final resumeFrame = writes.where(_isStartFrame).last;
    expect(readU32Le(resumeFrame, 9), _frameBytes);
    expect(readU32Le(resumeFrame, 13), fileId);

    final stoppedPath = await stream.stop();
    expect(stoppedPath, _testRoot.exportPath(fileId));
    final before = stream.state;
    expect(before.active, isFalse);
    expect(before.finalizeReason, 'stop');
    expect(before.path, _testRoot.exportPath(fileId));
    expect(before.bytesReceived, _frameBytes);

    if (!gate.isCompleted) gate.complete();
    expect(await resume, isFalse);
    final after = stream.state;
    expect(after.active, isFalse);
    expect(after.finalizeReason, 'stop');
    expect(after.path, before.path);
    expect(after.bytesReceived, _frameBytes);
    final file = _export(fileId);
    await _untilAsync(
      () async => await file.exists() && await file.length() == _frameBytes,
      reason: 'the stopped export stays on disk',
    );
    expect(await file.length(), _frameBytes);
  });

  test('.incomplete non-empty directory triggers last-resort .opus removal without harming the directory', () async {
    const fileId = 1700020501;
    const token = 805;
    final exportsDir = _testRoot.exportsDir;
    await exportsDir.create(recursive: true);
    final incompleteDir = Directory(
      p.join(exportsDir.path, '$fileId.opus.incomplete'),
    );
    await incompleteDir.create(recursive: true);
    final keep = File(p.join(incompleteDir.path, 'keep.txt'));
    await keep.writeAsString('keep');

    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (_) async {},
      crypto: DeviceCrypto(),
    );
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      await _cleanupArtifacts(fileId);
    });

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: token,
    );
    packets.add(_plainSlice(0, fill: 0x11).withRxSeq(1));
    await _until(
      () => stream.state.bytesReceived == _frameBytes,
      reason: 'the first slice is written',
    );

    // Same sequence with different payload makes the session suspect.
    packets.add(_plainSlice(0, fill: 0x22).withRxSeq(2));
    await _pump(80);
    expect(stream.state.bytesReceived, _frameBytes);

    final stopped = await stream.stop();
    expect(stopped, isNull);
    final finalState = stream.state;
    expect(finalState.path, isNull);
    expect(finalState.message, '实时文件不完整');
    expect(finalState.finalizeReason, 'stop');
    expect(finalState.integritySuspect, isTrue);
    expect(finalState.bytesReceived, _frameBytes);

    expect(await _export(fileId).exists(), isFalse);
    expect(await incompleteDir.exists(), isTrue);
    expect(await keep.exists(), isTrue);
    expect(await keep.readAsString(), 'keep');
    final names =
        (await incompleteDir.list().toList())
            .map((entity) => p.basename(entity.path))
            .toList()
          ..sort();
    expect(names, ['keep.txt']);
  });

  test('identity accessors and fresh-open epochs across fresh resume and reuse', () async {
    const unknownId = 1700020601;
    const seedId = 1700020602;
    const legacyId = 1700020603;
    const fileId = 1700020604;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (_) async {},
      crypto: DeviceCrypto(),
    );
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      await _cleanupArtifacts(unknownId);
      await _cleanupArtifacts(seedId);
      await _cleanupArtifacts(legacyId);
      await _cleanupArtifacts(fileId);
    });

    // Unknown id: no identity and no fresh-open epoch.
    expect(stream.isFileLive(unknownId), isFalse);
    expect(stream.hasTakeTokenForFile(unknownId), isFalse);
    expect(stream.takeTokenForFile(unknownId), isNull);
    expect(stream.freshOpenEpochForFile(unknownId), 0);

    // Seeding records a non-null token once and never overwrites it.
    stream.seedTakeTokenForFile(seedId, null);
    expect(stream.hasTakeTokenForFile(seedId), isFalse);
    stream.seedTakeTokenForFile(seedId, 111);
    expect(stream.hasTakeTokenForFile(seedId), isTrue);
    expect(stream.takeTokenForFile(seedId), 111);
    stream.seedTakeTokenForFile(seedId, 222);
    expect(stream.takeTokenForFile(seedId), 111);
    expect(stream.isFileLive(seedId), isFalse);
    expect(stream.freshOpenEpochForFile(seedId), 0);

    // Legacy start records a null identity without bumping the fresh epoch.
    await stream.startForFile(legacyId);
    expect(stream.state.active, isTrue);
    expect(stream.isFileLive(legacyId), isTrue);
    expect(stream.hasTakeTokenForFile(legacyId), isTrue);
    expect(stream.takeTokenForFile(legacyId), isNull);
    expect(stream.freshOpenEpochForFile(legacyId), 0);
    packets.add(_plainSlice(0, fill: 0x11).withRxSeq(1));
    await _until(
      () => stream.state.bytesReceived == _frameBytes,
      reason: 'the legacy slice is written',
    );
    await stream.stop();
    expect(stream.isFileLive(legacyId), isFalse);
    expect(stream.hasTakeTokenForFile(legacyId), isTrue);
    expect(stream.takeTokenForFile(legacyId), isNull);
    expect(stream.freshOpenEpochForFile(legacyId), 0);

    // Fresh take with a real token.
    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: 101,
    );
    expect(stream.state.active, isTrue);
    expect(stream.isFileLive(fileId), isTrue);
    expect(stream.isFileLive(legacyId), isFalse);
    expect(stream.isFileLive(unknownId), isFalse);
    expect(stream.hasTakeTokenForFile(fileId), isTrue);
    expect(stream.takeTokenForFile(fileId), 101);
    final epoch1 = stream.freshOpenEpochForFile(fileId);
    expect(epoch1, greaterThan(0));

    packets.add(_plainSlice(0, fill: 0x11).withRxSeq(2));
    await _until(
      () => stream.state.bytesReceived == _frameBytes,
      reason: 'the fresh take writes its first slice',
    );
    final canonical = _export(fileId);
    await _untilAsync(
      () async => await canonical.exists() && await canonical.length() == _frameBytes,
      reason: 'the first slice reaches the canonical file',
    );
    expect(
      await canonical.length(),
      _frameBytes,
      reason: 'a non-empty canonical file must survive the stop finalize',
    );
    await stream.stop();
    expect(stream.state.active, isFalse);
    expect(stream.isFileLive(fileId), isFalse);
    expect(stream.hasTakeTokenForFile(fileId), isTrue);
    expect(stream.takeTokenForFile(fileId), 101);
    expect(stream.freshOpenEpochForFile(fileId), epoch1);
    expect(await canonical.length(), _frameBytes);

    // Same-token resume appends and keeps the fresh epoch unchanged.
    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.resume,
      takeToken: 101,
    );
    final resumed = stream.state;
    expect(resumed.active, isTrue);
    expect(resumed.resumedSession, isTrue);
    expect(resumed.bytesReceived, _frameBytes);
    expect(stream.isFileLive(fileId), isTrue);
    expect(stream.isFileLive(legacyId), isFalse);
    expect(stream.freshOpenEpochForFile(fileId), epoch1);
    expect(stream.takeTokenForFile(fileId), 101);
    expect(_quarantinedFor(fileId), isEmpty);

    packets.add(_plainSlice(1, fill: 0x22).withRxSeq(3));
    await _until(
      () => stream.state.bytesReceived == 2 * _frameBytes,
      reason: 'the resumed slice appends',
    );
    await _untilAsync(
      () async => await canonical.length() == 2 * _frameBytes,
      reason: 'the appended slice reaches the canonical file',
    );
    expect(await canonical.length(), 2 * _frameBytes);
    await stream.stop();
    expect(stream.state.active, isFalse);
    expect(stream.freshOpenEpochForFile(fileId), epoch1);
    expect(stream.isFileLive(fileId), isFalse);
    expect(await canonical.length(), 2 * _frameBytes);

    // Snapshot the old take before the fresh reuse quarantines it.
    final oldBytes = await canonical.readAsBytes();
    expect(oldBytes.length, 2 * _frameBytes);

    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: 102,
    );
    final reopened = stream.state;
    expect(reopened.active, isTrue);
    expect(reopened.quarantinedPath, isNotNull);
    final quarantined = File(reopened.quarantinedPath!);
    expect(await quarantined.exists(), isTrue);
    expect(await quarantined.length(), 2 * _frameBytes);
    expect(await quarantined.readAsBytes(), orderedEquals(oldBytes));
    await _untilAsync(
      () async => await canonical.exists() && await canonical.length() == 0,
      reason: 'the reused id opens a fresh empty canonical file',
    );
    expect(await canonical.length(), 0);
    final epoch2 = stream.freshOpenEpochForFile(fileId);
    expect(epoch2, epoch1 + 1);
    expect(stream.isFileLive(fileId), isTrue);
    expect(stream.isFileLive(legacyId), isFalse);
    expect(stream.hasTakeTokenForFile(fileId), isTrue);
    expect(stream.takeTokenForFile(fileId), 102);

    packets.add(_plainSlice(0, fill: 0x33).withRxSeq(4));
    await _until(
      () => stream.state.bytesReceived == _frameBytes,
      reason: 'the new take writes its first slice',
    );
    await _untilAsync(
      () async => await canonical.length() == _frameBytes,
      reason: 'the new take writes to the canonical file',
    );
    expect(await canonical.length(), _frameBytes);
    await stream.stop();
    expect(stream.state.active, isFalse);
    expect(stream.isFileLive(fileId), isFalse);
    expect(stream.hasTakeTokenForFile(fileId), isTrue);
    expect(stream.takeTokenForFile(fileId), 102);
    expect(stream.freshOpenEpochForFile(fileId), epoch2);
  });
}
