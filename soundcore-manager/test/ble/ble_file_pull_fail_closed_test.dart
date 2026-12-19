// Fail-closed boundaries of the offline BLE file pull.
//
// The pull must never publish a `.opus` from unverified bytes:
//  * a plaintext slice without the per-frame 0xbc marker aborts the transfer;
//  * a truncated data slice keeps the `.part` and never replaces an existing
//    `.opus`;
//  * an unknown-size transfer without `1A0A` times out and keeps the `.part`;
//  * an unknown-size transfer with `1A0A` still requires contiguous frames;
//  * a known-size transfer missing a frame fails coverage and keeps `.part`;
//  * non-transport packets and slices before the head are ignored;
//  * cancellation before, during, or while the `1A/07` is on the wire maps to
//    `BleFilePullCancelled` without leaving files, while a live write failure
//    is rethrown unchanged;
//  * a failing per-slice decryptor aborts without leaving files.
//
// Fully offline: synthetic packet streams, a temp app root, and fake crypto.
// No real device, network, sockets, or ports.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';

const int _frameBytes = OfflineFileEntry.payloadBytesPerFrame;
const int _headBytes = 97;

late AppTestRoot _root;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_pull_fail_closed_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  test('a non-0xbc plaintext slice aborts the pull and removes the .part',
      () async {
    const fileId = 1760000101;
    final fake = _FakePull(
      (_) => [
        _shortHead10(),
        _badMarkerSlice(0),
        _plainSlice175(1),
        _done10(),
      ],
    );
    addTearDown(fake.close);

    final error = await _captureError(fake.pull.pullFile(_file(fileId, 2)));

    _expectFailure(error, reason: 'a non-plaintext frame must fail closed');
    expect(
      error,
      isA<StateError>().having(
        (e) => e.message,
        'message',
        '设备返回了未加密的数据，但切片 0 不是明文音频帧，已放弃本次下载。',
      ),
    );
    expect(File(_root.exportPath(fileId)).existsSync(), isFalse);
    expect(File(_partPath(fileId)).existsSync(), isFalse);
    expect(fake.writes, hasLength(1));
    expect(
      fake.writes.single,
      DeviceCommands.startTransportAudioFile(
        fileId: fileId,
        alreadyTransferred: 0,
        realtimeFlag: 0,
      ),
    );
  }, timeout: const Timeout(Duration(seconds: 20)));

  test(
      'a truncated data slice keeps the .part and never replaces an existing .opus',
      () async {
    const fileId = 1760000102;
    final sentinel = List<int>.generate(37, (i) => (0xA0 + i) & 0xFF);
    await _root.exportsDir.create(recursive: true);
    await File(_root.exportPath(fileId)).writeAsBytes(sentinel);
    final fake = _FakePull(
      (_) => [
        _shortHead10(),
        _plainSlice175(0),
        _partialSlice30(1),
        _done10(),
      ],
    );
    addTearDown(fake.close);

    final error = await _captureError(fake.pull.pullFile(_file(fileId, 4)));

    _expectFailure(error, reason: 'a partial data frame is not a final frame');
    expect(
      error,
      isA<StateError>().having(
        (e) => e.message,
        'message',
        'Incomplete BLE export: last slice shorter than $_frameBytes bytes',
      ),
    );
    expect(
      await File(_root.exportPath(fileId)).readAsBytes(),
      sentinel,
      reason: 'a failed pull must leave an existing .opus byte-identical',
    );
    final part = File(_partPath(fileId));
    expect(part.existsSync(), isTrue);
    expect(part.lengthSync(), _frameBytes);
    final partBytes = part.readAsBytesSync();
    expect(partBytes[0], 0xbc);
    expect(partBytes[1], 1);
    _expectPlainFrame(partBytes, 0);
    expect(fake.writes, hasLength(1));
  }, timeout: const Timeout(Duration(seconds: 20)));

  test(
      'an unknown-size pull without 1A0A fails on inactivity timeout and keeps the .part',
      () async {
    const fileId = 1760000103;
    final fake = _FakePull(
      (_) => [_shortHead10(), _plainSlice175(0), _plainSlice175(1)],
    );
    addTearDown(fake.close);

    final error = await _captureError(
      fake.pull.pullFile(
        _file(fileId, 0),
        timeout: const Duration(milliseconds: 20),
      ),
    );

    _expectFailure(error, reason: 'no size and no 1A0A cannot verify coverage');
    expect(
      error,
      isA<StateError>().having(
        (e) => e.message,
        'message',
        'Incomplete BLE export: unknown file size and no 1A0A done for '
            '$fileId',
      ),
    );
    expect(File(_root.exportPath(fileId)).existsSync(), isFalse);
    final part = File(_partPath(fileId));
    expect(part.existsSync(), isTrue);
    expect(part.lengthSync(), 2 * _frameBytes);
    final partBytes = part.readAsBytesSync();
    _expectPlainFrame(partBytes, 0);
    _expectPlainFrame(partBytes, 1);
    expect(fake.writes, hasLength(1));
  }, timeout: const Timeout(Duration(seconds: 20)));

  test(
      'an unknown-size pull with 1A0A but non-contiguous slices fails closed',
      () async {
    const fileId = 1760000104;
    final fake = _FakePull(
      (_) => [
        _shortHead10(),
        _plainSlice175(0),
        _plainSlice175(2),
        _done10(),
      ],
    );
    addTearDown(fake.close);

    final error = await _captureError(fake.pull.pullFile(_file(fileId, 0)));

    _expectFailure(error, reason: 'a hole cannot be published as a take');
    expect(
      error,
      isA<StateError>().having(
        (e) => e.message,
        'message',
        'Incomplete BLE export: 2 non-contiguous frames for $fileId',
      ),
    );
    expect(File(_root.exportPath(fileId)).existsSync(), isFalse);
    final part = File(_partPath(fileId));
    expect(part.existsSync(), isTrue);
    expect(part.lengthSync(), 3 * _frameBytes);
    final partBytes = part.readAsBytesSync();
    _expectPlainFrame(partBytes, 0);
    _expectPlainFrame(partBytes, 2);
    expect(
      partBytes.sublist(_frameBytes, 2 * _frameBytes).every((b) => b == 0),
      isTrue,
      reason: 'the missing seq 1 range must stay an untouched hole',
    );
    expect(fake.writes, hasLength(1));
  }, timeout: const Timeout(Duration(seconds: 20)));

  test('a known-size pull missing a frame fails coverage and keeps the .part',
      () async {
    const fileId = 1760000105;
    final fake = _FakePull(
      (_) => [
        _shortHead10(),
        _plainSlice175(0),
        _plainSlice175(1),
        _plainSlice175(3),
        _done10(),
      ],
    );
    addTearDown(fake.close);

    final error = await _captureError(fake.pull.pullFile(_file(fileId, 4)));

    _expectFailure(error);
    expect(
      error,
      isA<StateError>().having(
        (e) => e.message,
        'message',
        'Incomplete BLE export: 3/4 frames, 480/640 bytes',
      ),
    );
    expect(File(_root.exportPath(fileId)).existsSync(), isFalse);
    final part = File(_partPath(fileId));
    expect(part.existsSync(), isTrue);
    expect(part.lengthSync(), 4 * _frameBytes);
    final partBytes = part.readAsBytesSync();
    _expectPlainFrame(partBytes, 0);
    _expectPlainFrame(partBytes, 1);
    _expectPlainFrame(partBytes, 3);
    expect(
      partBytes.sublist(2 * _frameBytes, 3 * _frameBytes).every((b) => b == 0),
      isTrue,
      reason: 'the missing seq 2 range must stay an untouched hole',
    );
    expect(fake.writes, hasLength(1));
  }, timeout: const Timeout(Duration(seconds: 20)));

  test('non-transport packets and pre-head slices do not affect a complete pull',
      () async {
    const fileId = 1760000106;
    const foreignId = fileId + 1;
    final foreignHead = Uint8List(17);
    foreignHead.setRange(9, 13, u32Le(foreignId));
    final fake = _FakePull(
      (_) => [
        // A same-id-looking head on another command type must be ignored.
        _packet(
          RxCmd.fileHeadId,
          foreignHead,
          cmdType: RxCmd.audioType,
        ),
        // A bad-marker slice before the head is dropped as unattributable.
        _badMarkerSlice(0),
        _shortHead10(),
        // A non-transport slice carrying a bad marker must be ignored too.
        _packet(
          RxCmd.fileSliceId,
          _sliceFrame(0, Uint8List(_frameBytes)..fillRange(0, _frameBytes, 0x42)),
          cmdType: RxCmd.audioType,
        ),
        _plainSlice175(0),
        _plainSlice175(1),
        _done10(),
      ],
    );
    addTearDown(fake.close);

    final path = await _captureSuccess(fake.pull.pullFile(_file(fileId, 2)));

    expect(path, _root.exportPath(fileId));
    final bytes = await File(path).readAsBytes();
    expect(bytes.length, 2 * _frameBytes);
    _expectPlainFrame(bytes, 0);
    _expectPlainFrame(bytes, 1);
    expect(File(_partPath(fileId)).existsSync(), isFalse);
    expect(fake.writes, hasLength(1));
  }, timeout: const Timeout(Duration(seconds: 20)));

  test(
      'cancelling inside onTransportStart prevents any 1A/07 write and leaves no part',
      () async {
    const fileId = 1760000107;
    final fake = _FakePull((_) => const <DecodedPacket>[]);
    addTearDown(fake.close);
    var transportStarts = 0;

    final error = await _captureError(
      fake.pull.pullFile(
        _file(fileId, 2),
        onTransportStart: () {
          transportStarts++;
          fake.pull.cancel();
        },
      ),
    );

    _expectFailure(error, reason: 'a cancelled pull must fail closed');
    expect(error, isA<BleFilePullCancelled>());
    expect(transportStarts, 1);
    expect(fake.writes, isEmpty);
    expect(fake.guardedCalls, 0);
    expect(File(_root.exportPath(fileId)).existsSync(), isFalse);
    expect(File(_partPath(fileId)).existsSync(), isFalse);
  }, timeout: const Timeout(Duration(seconds: 20)));

  test(
      'a guarded 1A/07 tombstoned by cancellation maps to BleFilePullCancelled without writing',
      () async {
    const fileId = 1760000108;
    late final _FakePull fake;
    var stillValidBefore = false;
    var stillValidAfter = true;
    fake = _FakePull(
      (_) => const <DecodedPacket>[],
      onGuarded: (frame, stillValid) async {
        stillValidBefore = stillValid();
        fake.pull.cancel();
        stillValidAfter = stillValid();
        throw StateError('tombstoned by cancellation');
      },
    );
    addTearDown(fake.close);

    final error = await _captureError(fake.pull.pullFile(_file(fileId, 2)));

    _expectFailure(error, reason: 'a tombstoned request is a cancellation');
    expect(error, isA<BleFilePullCancelled>());
    expect(stillValidBefore, isTrue);
    expect(stillValidAfter, isFalse);
    expect(fake.guardedCalls, 1);
    expect(fake.writes, isEmpty, reason: 'the fallback writer must not run');
    expect(
      fake.guardedFrames.single,
      DeviceCommands.startTransportAudioFile(
        fileId: fileId,
        alreadyTransferred: 0,
        realtimeFlag: 0,
      ),
    );
    expect(File(_root.exportPath(fileId)).existsSync(), isFalse);
    expect(File(_partPath(fileId)).existsSync(), isFalse);
  }, timeout: const Timeout(Duration(seconds: 20)));

  test('a guarded 1A/07 write failure while live is rethrown unchanged',
      () async {
    const fileId = 1760000109;
    final failure = StateError('platform write failed');
    var stillValidObserved = false;
    late final _FakePull fake;
    fake = _FakePull(
      (_) => const <DecodedPacket>[],
      onGuarded: (frame, stillValid) async {
        stillValidObserved = stillValid();
        throw failure;
      },
    );
    addTearDown(fake.close);

    final error = await _captureError(fake.pull.pullFile(_file(fileId, 2)));

    _expectFailure(error, reason: 'a live write failure must propagate');
    expect(stillValidObserved, isTrue);
    expect(error, same(failure));
    expect(error, isNot(isA<BleFilePullCancelled>()));
    expect(fake.guardedCalls, 1);
    expect(fake.writes, isEmpty);
    expect(File(_root.exportPath(fileId)).existsSync(), isFalse);
    expect(File(_partPath(fileId)).existsSync(), isFalse);
  }, timeout: const Timeout(Duration(seconds: 20)));

  test('cancelling while the 1A/07 write is in flight maps to BleFilePullCancelled',
      () async {
    const fileId = 1760000110;
    late final _FakePull fake;
    fake = _FakePull(
      (_) => const <DecodedPacket>[],
      onWrite: (frame) async {
        fake.pull.cancel();
      },
    );
    addTearDown(fake.close);

    final error = await _captureError(fake.pull.pullFile(_file(fileId, 2)));

    _expectFailure(error, reason: 'a cancelled in-flight pull cannot continue');
    expect(error, isA<BleFilePullCancelled>());
    expect(fake.writes, hasLength(1));
    expect(
      fake.writes.single,
      DeviceCommands.startTransportAudioFile(
        fileId: fileId,
        alreadyTransferred: 0,
        realtimeFlag: 0,
      ),
    );
    expect(File(_root.exportPath(fileId)).existsSync(), isFalse);
    expect(File(_partPath(fileId)).existsSync(), isFalse);
  }, timeout: const Timeout(Duration(seconds: 20)));

  test('a failing per-slice decryptor aborts the pull and leaves no files',
      () async {
    const fileId = 1760000111;
    final crypto = _FailingDecryptCrypto();
    final fake = _FakePull(
      (_) => [
        _keyedHead97(
          fileId,
          fileSize: 2 * OfflineFileEntry.transportBytesPerFrame,
        ),
        _badMarkerSlice(0),
        _plainSlice175(1),
        _done10(),
      ],
      crypto: crypto,
    );
    addTearDown(fake.close);

    final error = await _captureError(fake.pull.pullFile(_file(fileId, 2)));

    _expectFailure(error, reason: 'an undecryptable slice must fail closed');
    expect(
      error,
      isA<StateError>().having(
        (e) => e.message,
        'message',
        '无法解密切片 0（文件 $fileId），已放弃本次下载。',
      ),
    );
    expect(crypto.initCalls, 1);
    expect(crypto.initFileId, '$fileId');
    expect(crypto.initKeyLength, 46);
    expect(crypto.initSessionNonceLength, 16);
    expect(crypto.initNonceLength, 16);
    expect(crypto.decryptCalls, 1);
    expect(crypto.decryptFileId, '$fileId');
    expect(crypto.decryptSequence, 0);
    expect(crypto.decryptDataLength, _frameBytes);
    expect(crypto.clearCalls, 1);
    expect(crypto.clearedFileId, '$fileId');
    expect(File(_root.exportPath(fileId)).existsSync(), isFalse);
    expect(File(_partPath(fileId)).existsSync(), isFalse);
    expect(fake.writes, hasLength(1));
  }, timeout: const Timeout(Duration(seconds: 20)));
}

// ── Harness ───────────────────────────────────────────────────────────────

String _partPath(int fileId) => '${_root.exportPath(fileId)}.part';

OfflineFileEntry _file(int fileId, int frames) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

class _HarnessTimeout implements Exception {
  const _HarnessTimeout();
}

Future<Object?> _captureError(Future<String> future) async {
  try {
    await future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => throw const _HarnessTimeout(),
    );
    return null;
  } catch (error) {
    return error;
  }
}

Future<String> _captureSuccess(Future<String> future) async {
  try {
    return await future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => throw const _HarnessTimeout(),
    );
  } on _HarnessTimeout {
    fail('the pull hung instead of completing on its own');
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
  expect(
    bytes[start + _frameBytes - 1],
    0x5a,
    reason: 'frame $seq is truncated',
  );
}

class _FakePull {
  _FakePull(
    this._script, {
    DeviceCrypto? crypto,
    this.onWrite,
    this.onGuarded,
  }) : crypto = crypto ?? DeviceCrypto() {
    pull = BleFilePull(
      packets: _packets.stream,
      write: _onWrite,
      writeGuarded: onGuarded == null ? null : _onGuarded,
      crypto: this.crypto,
    );
  }

  final List<DecodedPacket> Function(int requestedFileId) _script;
  final DeviceCrypto crypto;
  final Future<void> Function(Uint8List frame)? onWrite;
  final Future<void> Function(Uint8List frame, bool Function() stillValid)?
      onGuarded;
  final StreamController<DecodedPacket> _packets =
      StreamController<DecodedPacket>();
  final List<Uint8List> writes = <Uint8List>[];
  final List<Uint8List> guardedFrames = <Uint8List>[];
  int guardedCalls = 0;
  late final BleFilePull pull;

  Future<void> _onWrite(List<int> frame) async {
    final raw = Uint8List.fromList(frame);
    writes.add(raw);
    final hook = onWrite;
    if (hook != null) await hook(raw);
    if (_packets.isClosed) return;
    if (raw.length <= 8 ||
        raw[5] != RxCmd.transportType ||
        raw[6] != RxCmd.fileHeadId) {
      return;
    }
    for (final packet in _script(readU32Le(raw, 13))) {
      if (_packets.isClosed) return;
      _packets.add(packet);
    }
  }

  Future<void> _onGuarded(List<int> frame, bool Function() stillValid) async {
    final raw = Uint8List.fromList(frame);
    guardedCalls++;
    guardedFrames.add(raw);
    await onGuarded!(raw, stillValid);
  }

  Future<void> close() => _packets.close();
}

DecodedPacket _packet(
  int commandId,
  Uint8List raw, {
  int cmdType = RxCmd.transportType,
}) => DecodedPacket(
  raw: raw,
  statusByte: 1,
  cmdType: cmdType,
  cmdId: commandId,
  payload: Uint8List(0),
);

/// A 10-byte short head: plaintext mode, no key or size fields.
DecodedPacket _shortHead10() => _packet(RxCmd.fileHeadId, Uint8List(10));

/// A 97-byte keyed head with deterministic nonces and key material.
DecodedPacket _keyedHead97(int fileId, {int fileSize = 0}) {
  final raw = Uint8List(_headBytes);
  raw.setRange(9, 13, u32Le(fileId));
  raw.setRange(13, 17, u32Le(fileSize));
  for (var i = 0; i < 16; i++) {
    raw[17 + i] = 0x11 + i; // nonce (16 B)
  }
  for (var i = 0; i < 46; i++) {
    raw[33 + i] = 0x30 + i; // encryptedFileKey (46 B)
  }
  for (var i = 0; i < 16; i++) {
    raw[79 + i] = 0x50 + i; // sessionNonce (16 B)
  }
  raw[95] = 0; // error code
  raw[96] = 0;
  return _packet(RxCmd.fileHeadId, raw);
}

DecodedPacket _done10() => _packet(RxCmd.fileDoneId, Uint8List(10));

/// 175 B 1A08 packet: 9 B header, seq u32, flags, 160 B payload, 1 B trailer.
Uint8List _sliceFrame(int seq, Uint8List payload) {
  expect(payload.length, _frameBytes);
  final raw = Uint8List(9 + 4 + 1 + _frameBytes + 1);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw.setRange(14, 14 + _frameBytes, payload);
  return raw;
}

Uint8List _plainPayload(int seq) {
  final payload = Uint8List(_frameBytes);
  payload[0] = 0xbc;
  payload[1] = (seq + 1) & 0xFF;
  payload.fillRange(2, _frameBytes, 0x5a);
  return payload;
}

/// A plaintext slice accepted by the short-head path.
DecodedPacket _plainSlice175(int seq) =>
    _packet(RxCmd.fileSliceId, _sliceFrame(seq, _plainPayload(seq)));

/// A 175-byte data slice whose first payload byte is not the 0xbc marker.
DecodedPacket _badMarkerSlice(int seq) => _packet(
  RxCmd.fileSliceId,
  _sliceFrame(seq, Uint8List(_frameBytes)..fillRange(0, _frameBytes, 0x42)),
);

/// A data slice too short to hold a full 160-byte frame.
DecodedPacket _partialSlice30(int seq) {
  final raw = Uint8List(30);
  raw.setRange(9, 13, u32Le(seq));
  raw.fillRange(14, 30, 0x77);
  return _packet(RxCmd.fileSliceId, raw);
}

/// Crypto whose key unwrap succeeds but which never decrypts a slice.
class _FailingDecryptCrypto extends DeviceCrypto {
  int initCalls = 0;
  String? initFileId;
  int? initKeyLength;
  int? initSessionNonceLength;
  int? initNonceLength;
  int decryptCalls = 0;
  String? decryptFileId;
  int? decryptSequence;
  int? decryptDataLength;
  int clearCalls = 0;
  String? clearedFileId;

  @override
  bool initFileDecrypt({
    required String fileId,
    required Uint8List encryptedFileKey,
    required Uint8List sessionNonce,
    required Uint8List nonce,
  }) {
    initCalls++;
    initFileId = fileId;
    initKeyLength = encryptedFileKey.length;
    initSessionNonceLength = sessionNonce.length;
    initNonceLength = nonce.length;
    return true;
  }

  @override
  Uint8List? decryptChunk({
    required String fileId,
    required int sequence,
    required Uint8List data,
  }) {
    decryptCalls++;
    decryptFileId = fileId;
    decryptSequence = sequence;
    decryptDataLength = data.length;
    return null;
  }

  @override
  void clearFile(String fileId) {
    clearCalls++;
    clearedFileId = fileId;
    super.clearFile(fileId);
  }
}
