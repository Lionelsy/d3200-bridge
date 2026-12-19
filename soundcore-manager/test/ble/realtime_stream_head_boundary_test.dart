// Head-boundary and pending-slice guards for `RealtimeBleStream`.
//
// A `1A/07` head must only initialize the current take when it arrives after
// the start boundary: a fresh take ignores a keyed head received at or before
// its `1A/07` write, and a takeover-started session keeps its head barrier
// until a matching post-start head (keyed or short) arrives. The same file
// also pins the bounded pending-slice buffer, transport ownership for `1A/0A`
// `done`, deferred/cancelled takeover tokens and the single-log drop path for
// a keyed session whose decryptor returns null.
//
// Everything is offline: synthetic frames, explicit receive sequence numbers,
// gated writes and an isolated temp root. No device, socket or real crypto
// material is touched.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _testRoot;

const int _frameBytes = 160;

/// Long enough that a slow machine cannot trigger the plaintext fallback in a
/// negative head-boundary assertion; every test cancels the timer via stop or
/// dispose.
const Duration _headBoundaryTimeout = Duration(seconds: 30);

File _export(int fileId) => File(_testRoot.exportPath(fileId));

Directory get _quarantineDir =>
    Directory(p.join(_testRoot.exportsDir.path, '.quarantine'));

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

/// Deletes every export, quarantine entry and incomplete directory belonging
/// to [fileId] under the isolated root.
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

bool _hasExportFor(int fileId) {
  final dir = _testRoot.exportsDir;
  if (!dir.existsSync()) return false;
  return dir.listSync(followLinks: false).any((entity) {
    final name = p.basename(entity.path);
    return name.startsWith('$fileId.') || name == '$fileId';
  });
}

int _countLog(List<String> logs, String needle) =>
    logs.where((message) => message.contains(needle)).length;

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

DecodedPacket _transportStatus(int fileId) => _packet(
  RxCmd.transportType,
  RxCmd.recordStatusId,
  payload: u32Le(fileId),
);

DecodedPacket _fileDone() => _packet(RxCmd.transportType, RxCmd.fileDoneId);

/// One `1A/08` slice carrying a 160-byte plaintext frame starting at 0xbc.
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

/// A short (no-key) head whose raw frame is 13 bytes with the id at offset 9.
DecodedPacket _shortHeadRaw(int fileId) {
  final raw = Uint8List(13);
  raw.setRange(9, 13, u32Le(fileId));
  return _packet(RxCmd.transportType, RxCmd.fileHeadId, raw: raw);
}

/// A short head that only carries the decoded payload (raw empty).
DecodedPacket _shortHeadPayloadOnly(int fileId) => _packet(
  RxCmd.transportType,
  RxCmd.fileHeadId,
  payload: u32Le(fileId),
);

bool _isStartFrame(List<int> frame) =>
    frame.length >= 7 &&
    frame[5] == RxCmd.transportType &&
    frame[6] == RxCmd.fileHeadId;

int _frameFileId(List<int> frame) =>
    frame.length < 17 ? -1 : readU32Le(frame, 13);

// ── crypto doubles ───────────────────────────────────────────────────────

class _InitCall {
  _InitCall({
    required this.fileId,
    required this.encryptedFileKey,
    required this.sessionNonce,
    required this.nonce,
  });

  final String fileId;
  final Uint8List encryptedFileKey;
  final Uint8List sessionNonce;
  final Uint8List nonce;
}

/// Records `initFileDecrypt` arguments and returns the input chunk as the
/// decrypted payload (or null when [dropSlices] is set).
class _RecordingCrypto extends DeviceCrypto {
  _RecordingCrypto({this.dropSlices = false});

  final bool dropSlices;
  final List<_InitCall> initCalls = <_InitCall>[];
  final Set<String> _files = <String>{};
  int decryptCalls = 0;

  @override
  bool initFileDecrypt({
    required String fileId,
    required Uint8List encryptedFileKey,
    required Uint8List sessionNonce,
    required Uint8List nonce,
  }) {
    initCalls.add(
      _InitCall(
        fileId: fileId,
        encryptedFileKey: Uint8List.fromList(encryptedFileKey),
        sessionNonce: Uint8List.fromList(sessionNonce),
        nonce: Uint8List.fromList(nonce),
      ),
    );
    _files.add(fileId);
    return true;
  }

  @override
  Uint8List? decryptChunk({
    required String fileId,
    required int sequence,
    required Uint8List data,
  }) {
    decryptCalls++;
    if (dropSlices) return null;
    return Uint8List.fromList(data);
  }

  @override
  FileDecryptMaterial? exportFileKey(String fileId) => null;

  @override
  bool hasFileDecryptor(String fileId) => _files.contains(fileId);

  @override
  void clearFile(String fileId) {
    _files.remove(fileId);
    super.clearFile(fileId);
  }
}

class _DroppingCrypto extends _RecordingCrypto {
  _DroppingCrypto() : super(dropSlices: true);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_realtime_head_');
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

  test('fresh take ignores a keyed head received at or before its start boundary', () async {
    const fileId = 1700010101;
    const token = 701;
    final packets = StreamController<DecodedPacket>.broadcast();
    final crypto = _RecordingCrypto();
    final writes = <List<int>>[];
    final gate = Completer<void>();
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (frame) async {
        writes.add(List<int>.from(frame));
        if (_isStartFrame(frame) && _frameFileId(frame) == fileId) {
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

    // A no-op 1A/06 with file id 0 advances the receive order to 1; the start
    // below records that as its head boundary.
    packets.add(_transportStatus(0).withRxSeq(1));
    await _pump(20);

    final start = stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: token,
    );
    await _until(
      () => writes.any(
        (frame) => _isStartFrame(frame) && _frameFileId(frame) == fileId,
      ),
      reason: 'the fresh 1A/07 start is on the wire (gated)',
    );

    final nonce = _bytes(0x31, 16);
    final encryptedFileKey = _bytes(0x41, 46);
    final sessionNonce = _bytes(0x51, 16);

    // Stale tail from the previous take at rxSeq 1 <= boundary 1.
    packets.add(
      _keyedHead(
        fileId: fileId,
        nonce: nonce,
        encryptedFileKey: encryptedFileKey,
        sessionNonce: sessionNonce,
      ).withRxSeq(1),
    );
    await _pump(50);
    expect(
      crypto.initCalls,
      isEmpty,
      reason: 'a keyed head at the start boundary is the previous take tail',
    );
    expect(stream.state.active, isFalse);

    if (!gate.isCompleted) gate.complete();
    await start;
    expect(stream.state.active, isTrue);
    expect(stream.state.fileId, fileId);
    expect(stream.state.takeToken, token);

    // A head received after the start write is this take's own.
    packets.add(
      _keyedHead(
        fileId: fileId,
        nonce: nonce,
        encryptedFileKey: encryptedFileKey,
        sessionNonce: sessionNonce,
      ).withRxSeq(2),
    );
    await _until(
      () => crypto.initCalls.length == 1,
      reason: 'the post-start keyed head initializes the decryptor',
    );
    final call = crypto.initCalls.single;
    expect(call.fileId, '$fileId');
    expect(call.encryptedFileKey.length, 46);
    expect(call.encryptedFileKey, orderedEquals(encryptedFileKey));
    expect(call.sessionNonce.length, 16);
    expect(call.sessionNonce, orderedEquals(sessionNonce));
    expect(call.nonce.length, 16);
    expect(call.nonce, orderedEquals(nonce));

    packets.add(_plainSlice(0, fill: 0x22).withRxSeq(3));
    await _until(
      () => stream.state.bytesReceived == _frameBytes,
      reason: 'the slice after the head is written',
    );
    final file = _export(fileId);
    await _untilAsync(
      () async => await file.exists() && await file.length() == _frameBytes,
      reason: 'the decrypted slice reached the export',
    );
    expect(await file.length(), _frameBytes);
    expect(await file.readAsBytes(), orderedEquals(_slicePayload(fill: 0x22)));
  });

  test('takeover start keeps its head barrier for stale or foreign keyed heads', () async {
    const fileId = 1700010201;
    const otherId = 1700010202;
    const token = 702;
    final packets = StreamController<DecodedPacket>.broadcast();
    final crypto = _RecordingCrypto();
    final writes = <List<int>>[];
    final gate = Completer<void>();
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (frame) async {
        writes.add(List<int>.from(frame));
        if (_isStartFrame(frame) && _frameFileId(frame) == fileId) {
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
      await _cleanupArtifacts(otherId);
    });

    packets.add(_transportStatus(0).withRxSeq(1));
    await _pump(20);

    final takeoverToken = stream.beginTransportTakeover();
    final start = stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.legacy,
      takeToken: token,
      takeoverToken: takeoverToken,
    );
    await _until(
      () => writes.any(
        (frame) => _isStartFrame(frame) && _frameFileId(frame) == fileId,
      ),
      reason: 'the takeover 1A/07 start is on the wire (gated)',
    );

    final nonce = _bytes(0x32, 16);
    final encryptedFileKey = _bytes(0x42, 46);
    final sessionNonce = _bytes(0x52, 16);

    // Same-file head received at the boundary is stale.
    packets.add(
      _keyedHead(
        fileId: fileId,
        nonce: nonce,
        encryptedFileKey: encryptedFileKey,
        sessionNonce: sessionNonce,
      ).withRxSeq(1),
    );
    // A head for another file can never initialise this session.
    packets.add(
      _keyedHead(
        fileId: otherId,
        nonce: nonce,
        encryptedFileKey: encryptedFileKey,
        sessionNonce: sessionNonce,
      ).withRxSeq(2),
    );
    await _pump(50);
    expect(crypto.initCalls, isEmpty);
    expect(stream.state.active, isFalse);

    if (!gate.isCompleted) gate.complete();
    await start;
    expect(stream.state.active, isTrue);
    expect(stream.state.fileId, fileId);
    expect(stream.state.integritySuspect, isTrue);

    // The barrier is still armed: a slice before the matching head is dropped.
    packets.add(_plainSlice(0, fill: 0x44).withRxSeq(3));
    await _pump(50);
    expect(stream.state.bytesReceived, 0);
    expect(await _export(fileId).length(), 0);

    packets.add(
      _keyedHead(
        fileId: fileId,
        nonce: nonce,
        encryptedFileKey: encryptedFileKey,
        sessionNonce: sessionNonce,
      ).withRxSeq(9),
    );
    await _until(
      () => crypto.initCalls.length == 1,
      reason: 'the post-start keyed head clears the barrier',
    );
    expect(crypto.initCalls.single.fileId, '$fileId');

    packets.add(_plainSlice(0, fill: 0x55).withRxSeq(10));
    await _until(
      () => stream.state.bytesReceived == _frameBytes,
      reason: 'the slice after the matching head is written',
    );

    final stopped = await stream.stop();
    expect(stopped, isNull);
    final finalState = stream.state;
    expect(finalState.active, isFalse);
    expect(finalState.path, isNull);
    expect(finalState.message, '实时文件不完整');
    expect(finalState.finalizeReason, 'stop');
    expect(finalState.integritySuspect, isTrue);
  });

  test('payload-only short head validates id and raw offset before clearing the barrier', () async {
    const fileId = 1700010301;
    const otherId = 1700010302;
    const token = 703;
    final packets = StreamController<DecodedPacket>.broadcast();
    final crypto = _RecordingCrypto();
    final writes = <List<int>>[];
    final gate = Completer<void>();
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (frame) async {
        writes.add(List<int>.from(frame));
        if (_isStartFrame(frame) && _frameFileId(frame) == fileId) {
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
      await _cleanupArtifacts(otherId);
    });

    packets.add(_transportStatus(0).withRxSeq(1));
    await _pump(20);

    final takeoverToken = stream.beginTransportTakeover();
    final start = stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.legacy,
      takeToken: token,
      takeoverToken: takeoverToken,
    );
    await _until(
      () => writes.any(
        (frame) => _isStartFrame(frame) && _frameFileId(frame) == fileId,
      ),
      reason: 'the takeover 1A/07 start is on the wire (gated)',
    );

    // A payload-only head for another file is ignored.
    packets.add(_shortHeadPayloadOnly(otherId).withRxSeq(2));
    // A raw frame with the file id at offset 9 wins over a matching payload.
    packets.add(
      _packet(
        RxCmd.transportType,
        RxCmd.fileHeadId,
        raw: _shortHeadRaw(otherId).raw,
        payload: u32Le(fileId),
      ).withRxSeq(3),
    );
    // A matching payload-only head at the start boundary is still stale.
    packets.add(_shortHeadPayloadOnly(fileId).withRxSeq(1));
    await _pump(50);
    expect(crypto.initCalls, isEmpty);

    if (!gate.isCompleted) gate.complete();
    await start;
    expect(stream.state.active, isTrue);
    expect(stream.state.fileId, fileId);

    packets.add(_plainSlice(0, fill: 0x66).withRxSeq(4));
    await _pump(50);
    expect(
      stream.state.bytesReceived,
      0,
      reason: 'none of the rejected heads cleared the barrier',
    );

    packets.add(_shortHeadPayloadOnly(fileId).withRxSeq(5));
    await _pump(20);
    packets.add(_plainSlice(0, fill: 0x77).withRxSeq(6));
    await _until(
      () => stream.state.bytesReceived == _frameBytes,
      reason: 'the post-start short head clears the barrier',
    );
    expect(crypto.initCalls, isEmpty, reason: 'short heads carry no key');
    await stream.stop();
  });

  test('a legacy start buffers at most 64 pending slices and replays exactly 64', () async {
    const fileId = 1700010401;
    final packets = StreamController<DecodedPacket>.broadcast();
    final crypto = _RecordingCrypto();
    final writes = <List<int>>[];
    final gate = Completer<void>();
    final logs = <String>[];
    final originalDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (frame) async {
        writes.add(List<int>.from(frame));
        if (_isStartFrame(frame) && _frameFileId(frame) == fileId) {
          await gate.future;
        }
      },
      crypto: crypto,
      headBoundaryTimeout: _headBoundaryTimeout,
    );
    addTearDown(() async {
      debugPrint = originalDebugPrint;
      if (!gate.isCompleted) gate.complete();
      await stream.dispose();
      await packets.close();
      await _cleanupArtifacts(fileId);
    });

    // Legacy start: `_freshTake` is false and the start request records
    // `_startingRxSeq == 0`, so slices with explicit rxSeq 1..65 are admitted.
    final start = stream.startForFile(fileId);
    await _until(
      () => writes.any(
        (frame) => _isStartFrame(frame) && _frameFileId(frame) == fileId,
      ),
      reason: 'the legacy 1A/07 start is on the wire (gated)',
    );

    for (var seq = 0; seq < 65; seq++) {
      packets.add(_plainSlice(seq, fill: 0xbc).withRxSeq(seq + 1));
    }
    await _until(
      () => stream.state.bytesReceived == 64 * _frameBytes,
      reason: 'the first 64 pending slices are reported as received',
    );
    await _pump(50);

    final file = _export(fileId);
    await _untilAsync(
      () async => await file.exists(),
      reason: 'the pending export file exists',
    );
    expect(stream.state.active, isFalse);
    expect(stream.state.fileId, fileId);
    expect(stream.state.path, isNull);
    expect(stream.state.bytesReceived, 64 * _frameBytes);
    expect(await file.length(), 0);
    expect(
      _countLog(logs, 'pending slice buffer full; dropping slice'),
      1,
      reason: 'only the 65th slice is dropped',
    );

    // Done before transport ownership cannot finalize the half-open session.
    packets.add(_fileDone().withRxSeq(66));
    await _pump(30);
    expect(stream.state.finalizeReason, isNull);
    expect(stream.state.active, isFalse);

    if (!gate.isCompleted) gate.complete();
    await start;

    final live = stream.state;
    expect(live.active, isTrue);
    expect(live.fileId, fileId);
    expect(live.path, _testRoot.exportPath(fileId));
    expect(live.bytesReceived, 64 * _frameBytes);
    expect(live.sequenceGaps, 0);
    expect(live.integritySuspect, isFalse);
    await _untilAsync(
      () async => await file.length() == 64 * _frameBytes,
      reason: 'the 64 pending slices are replayed to the export',
    );
    final bytes = await file.readAsBytes();
    expect(bytes.length, 64 * _frameBytes);
    expect(bytes.first, 0xbc);
  });

  test('a done frame before transport ownership cannot finalize the session', () async {
    const fileId = 1700010501;
    final packets = StreamController<DecodedPacket>.broadcast();
    final crypto = _RecordingCrypto();
    final writes = <List<int>>[];
    final gate = Completer<void>();
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (frame) async {
        writes.add(List<int>.from(frame));
        if (_isStartFrame(frame) && _frameFileId(frame) == fileId) {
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

    final start = stream.startForFile(fileId);
    await _until(
      () => writes.any(
        (frame) => _isStartFrame(frame) && _frameFileId(frame) == fileId,
      ),
      reason: 'the 1A/07 start is on the wire (gated)',
    );

    packets.add(_fileDone().withRxSeq(1));
    await _pump(30);

    if (!gate.isCompleted) gate.complete();
    await start;
    expect(stream.state.active, isTrue);
    expect(stream.state.finalizeReason, isNull);

    packets.add(_plainSlice(0, fill: 0x21).withRxSeq(2));
    await _until(
      () => stream.state.bytesReceived == _frameBytes,
      reason: 'the plaintext slice is written',
    );

    final settled = stream.stateStream.firstWhere(
      (state) => !state.active && state.finalizeReason == 'done',
    );
    packets.add(_fileDone().withRxSeq(3));
    final doneState = await settled.timeout(const Duration(seconds: 4));
    expect(doneState.finalizeReason, 'done');
    expect(doneState.path, _testRoot.exportPath(fileId));
    expect(doneState.bytesReceived, _frameBytes);
    final file = _export(fileId);
    await _untilAsync(
      () async => await file.exists() && await file.length() == _frameBytes,
      reason: 'the done finalize flushed the export',
    );
    expect(await file.length(), _frameBytes);
  });

  test('a deferred takeover supersedes the older pending takeover token', () async {
    const fileA = 1700010601;
    const fileB = 1700010602;
    const fileC = 1700010603;
    final packets = StreamController<DecodedPacket>.broadcast();
    final crypto = _RecordingCrypto();
    final writes = <List<int>>[];
    final gate = Completer<void>();
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (frame) async {
        writes.add(List<int>.from(frame));
        if (_isStartFrame(frame) && _frameFileId(frame) == fileA) {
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
      await _cleanupArtifacts(fileA);
      await _cleanupArtifacts(fileB);
      await _cleanupArtifacts(fileC);
    });

    final token1 = stream.beginTransportTakeover();
    final startA = stream.startForFileWithMode(
      fileA,
      mode: RealtimeStartMode.legacy,
      takeoverToken: token1,
    );
    await _until(
      () => writes.any(
        (frame) => _isStartFrame(frame) && _frameFileId(frame) == fileA,
      ),
      reason: 'A 1A/07 start is on the wire (gated)',
    );

    final token2 = stream.beginTransportTakeover();
    await stream.startForFileWithMode(
      fileB,
      mode: RealtimeStartMode.legacy,
      takeoverToken: token2,
    );

    final token3 = stream.beginTransportTakeover();
    await stream.startForFileWithMode(
      fileC,
      mode: RealtimeStartMode.legacy,
      takeoverToken: token3,
    );

    if (!gate.isCompleted) gate.complete();
    await startA;

    expect(stream.state.active, isTrue);
    expect(stream.state.fileId, fileC);

    final startFrames = writes.where(_isStartFrame).toList();
    expect(startFrames.length, 2);
    expect(
      startFrames.map(_frameFileId).toList(),
      orderedEquals([fileA, fileC]),
      reason: 'only A and C reach the wire; B was superseded',
    );
    expect(
      writes.where((frame) => _frameFileId(frame) == fileB),
      isEmpty,
    );
    expect(_hasExportFor(fileB), isFalse);
    expect(await _export(fileB).exists(), isFalse);
    expect(
      await _export(fileA).exists(),
      isFalse,
      reason: 'the empty A export is removed by the switch finalize',
    );

    final stopped = await stream.stop();
    expect(stopped, isNull);
    final finalState = stream.state;
    expect(finalState.active, isFalse);
    expect(finalState.path, isNull);
    expect(finalState.finalizeReason, 'stop');
    expect(await _export(fileA).exists(), isFalse);
    expect(await _export(fileB).exists(), isFalse);
    expect(await _export(fileC).exists(), isFalse);
  });

  test('a cancelled or already consumed takeover token is ignored', () async {
    const fileD = 1700010701;
    const fileE = 1700010702;
    const fileF = 1700010703;
    final packets = StreamController<DecodedPacket>.broadcast();
    final crypto = _RecordingCrypto();
    final writes = <List<int>>[];
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (frame) async {
        writes.add(List<int>.from(frame));
      },
      crypto: crypto,
      headBoundaryTimeout: _headBoundaryTimeout,
    );
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      await _cleanupArtifacts(fileD);
      await _cleanupArtifacts(fileE);
      await _cleanupArtifacts(fileF);
    });

    final cancelledToken = stream.beginTransportTakeover();
    stream.cancelTransportTakeover(cancelledToken);
    await stream.startForFileWithMode(
      fileD,
      mode: RealtimeStartMode.legacy,
      takeoverToken: cancelledToken,
    );
    expect(writes, isEmpty);
    expect(stream.state.active, isFalse);
    expect(await _export(fileD).exists(), isFalse);
    expect(_hasExportFor(fileD), isFalse);

    final consumedToken = stream.beginTransportTakeover();
    await stream.startForFileWithMode(
      fileE,
      mode: RealtimeStartMode.legacy,
      takeoverToken: consumedToken,
    );
    expect(stream.state.active, isTrue);
    expect(stream.state.fileId, fileE);
    final writeCountBefore = writes.length;
    final startCountBefore = writes.where(_isStartFrame).length;

    await stream.startForFileWithMode(
      fileF,
      mode: RealtimeStartMode.legacy,
      takeoverToken: consumedToken,
    );
    expect(writes.length, writeCountBefore);
    expect(writes.where(_isStartFrame).length, startCountBefore);
    expect(stream.state.fileId, fileE);
    expect(stream.state.active, isTrue);
    expect(await _export(fileF).exists(), isFalse);
    expect(_hasExportFor(fileF), isFalse);

    await stream.stop();
    expect(stream.state.active, isFalse);
    expect(stream.state.path, isNull);
    expect(await _export(fileE).exists(), isFalse);
  });

  test('keyed decryptChunk null drops slices and logs once', () async {
    const fileId = 1700010801;
    const token = 708;
    final packets = StreamController<DecodedPacket>.broadcast();
    final crypto = _DroppingCrypto();
    final writes = <List<int>>[];
    final logs = <String>[];
    final originalDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (frame) async {
        writes.add(List<int>.from(frame));
      },
      crypto: crypto,
      headBoundaryTimeout: _headBoundaryTimeout,
    );
    addTearDown(() async {
      debugPrint = originalDebugPrint;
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

    packets.add(
      _keyedHead(
        fileId: fileId,
        nonce: _bytes(0x35, 16),
        encryptedFileKey: _bytes(0x45, 46),
        sessionNonce: _bytes(0x55, 16),
      ).withRxSeq(1),
    );
    await _pump(20);
    packets.add(_plainSlice(0, fill: 0x11).withRxSeq(2));
    packets.add(_plainSlice(1, fill: 0x22).withRxSeq(3));
    await _until(
      () => crypto.decryptCalls == 2,
      reason: 'both slices reached the keyed decrypt path',
    );
    await _pump(30);

    expect(crypto.initCalls.length, 1);
    expect(crypto.decryptCalls, 2);
    expect(stream.state.bytesReceived, 0);
    expect(
      _countLog(logs, 'drop slice without a usable file decryptor'),
      1,
      reason: 'the undecryptable-slice log is emitted once per session',
    );

    await stream.stop();
    final finalState = stream.state;
    expect(finalState.active, isFalse);
    expect(finalState.path, isNull);
    expect(finalState.finalizeReason, 'stop');
    expect(finalState.integritySuspect, isTrue);
    expect(await _export(fileId).exists(), isFalse);
  });
}
