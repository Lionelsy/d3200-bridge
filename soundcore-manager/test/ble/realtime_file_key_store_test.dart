// RealtimeFileKeyStore (realtime_file_keys.json) contract.
//
//  * write/remove are serialized through one internal queue, so concurrent
//    calls cannot interleave their read-modify-write cycles: the JSON on disk
//    stays parseable and the FIFO order decides the outcome (a remove queued
//    after a write keeps the entry removed — no resurrection — and a write
//    queued after a remove wins);
//  * a corrupted table reads as null and a failed write keeps the previous
//    table byte-for-byte (fail closed: a resume without the key drops slices,
//    it never decrypts them into noise);
//  * an unwritable support directory is absorbed by write/remove and leaves
//    no `.tmp` behind;
//  * the pause finalize persists the key material and a plain
//    (non-takeover) resume restores it, so keyed slices keep decrypting
//    without a new 1A/07 head.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';

late AppTestRoot _testRoot;

int _fileIdCounter = 0;
int _newFileId() => 1810000000 + (_fileIdCounter += 5);

File get _keysFile => _testRoot.fileKeysFile;
File get _keysTmp => File('${_keysFile.path}.tmp');

Future<void> _chmod(String mode, String path) async {
  final result = await Process.run('chmod', [mode, path]);
  if (result.exitCode != 0) {
    throw StateError('chmod $mode $path failed: ${result.stderr}');
  }
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 3),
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

FileDecryptMaterial _material({int seed = 0xA0}) => FileDecryptMaterial(
      key: _bytes(seed, 32),
      nonce: _bytes(seed + 1, 12),
    );

/// Deterministic test bytes: [seed] + [length] positions.
Uint8List _bytes(int seed, int length) => Uint8List.fromList(
      List<int>.generate(length, (i) => (seed + i * 13) & 0xFF),
    );

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// A `DeviceCrypto` that already completed ECDH with a known session key.
DeviceCrypto _sessionCrypto() =>
    DeviceCrypto()..sessionKey = _bytes(0xA5, 32);

/// One 160-byte plaintext Opus frame for the keyed-stream tests.
Uint8List _plainFrame(int seq) {
  final out = Uint8List(160);
  for (var i = 0; i < out.length; i++) {
    out[i] = (0xbc + i + seq * 17) & 0xFF;
  }
  out[0] = 0xbc;
  return out;
}

/// One `1A/08` slice carrying `plain` encrypted with the per-file AES-CTR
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
  final raw = Uint8List(9 + 4 + 1 + 160);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw.setRange(14, 174, cipher);
  return _packet(RxCmd.transportType, RxCmd.fileSliceId, raw: raw);
}

/// A real encrypted `1A/07` file head (97 bytes on the wire), wrapped with the
/// session key exactly as the device does.
DecodedPacket _fileHeadPacket({
  required int fileId,
  required int fileSize,
  required DeviceCrypto crypto,
  required Uint8List fileKey,
  required Uint8List nonce,
  required Uint8List sessionNonce,
}) {
  final sessionKey = crypto.sessionKey;
  if (sessionKey == null || sessionKey.length != 32) {
    throw StateError('test crypto needs a 32-byte session key');
  }
  final material = Uint8List.fromList([
    ...utf8.encode(DeviceCrypto.fileKeyMagic),
    ...fileKey,
  ]);
  final wrapped = DeviceCrypto.aesCtrDecrypt(
    data: material,
    key: sessionKey,
    iv: sessionNonce,
  );
  if (wrapped == null) throw StateError('test file-key wrap failed');
  final payload = Uint8List(87);
  payload.setRange(0, 4, u32Le(fileId));
  payload.setRange(4, 8, u32Le(fileSize));
  payload.setRange(8, 24, nonce);
  payload.setRange(24, 70, wrapped);
  payload.setRange(70, 86, sessionNonce);
  payload[86] = 0;
  final total = 10 + payload.length;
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

DecodedPacket _packet(
  int cmdType,
  int cmdId, {
  List<int> payload = const [],
  Uint8List? raw,
}) {
  return DecodedPacket(
    raw: raw ?? Uint8List(0),
    statusByte: 1,
    cmdType: cmdType,
    cmdId: cmdId,
    payload: Uint8List.fromList(payload),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_realtime_file_key_store_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_testRoot);
  });

  setUp(() async {
    final keys = _keysFile;
    if (await keys.exists()) await keys.delete();
    final tmp = _keysTmp;
    if (await tmp.exists()) await tmp.delete();
  });

  // ── ③ concurrent write/remove stay serialized ──────────────────────────

  test(
    'concurrent writes and removes keep the JSON parseable with no resurrection',
    () async {
      final store = RealtimeFileKeyStore();
      final material = _material();

      // Fire four operations without awaiting them one by one: the queue must
      // serialize their read-modify-write cycles.
      await Future.wait(<Future<void>>[
        store.write('101', material),
        store.write('102', material),
        store.remove('101'),
        store.write('103', material),
      ]);

      final decoded = jsonDecode(await _keysFile.readAsString())
          as Map<String, dynamic>;
      expect(
        decoded.keys.toSet(),
        {'102', '103'},
        reason: 'remove(101) was queued after write(101): FIFO serialization '
            'must keep it removed — a lost update would resurrect the entry',
      );
      for (final entry in decoded.values) {
        expect((entry as Map)['key'], hasLength(64));
        expect(entry['nonce'], hasLength(24));
      }

      // Reversed order on another id: the write queued after the remove wins.
      await Future.wait(<Future<void>>[
        store.remove('104'),
        store.write('104', material),
      ]);
      final again = jsonDecode(await _keysFile.readAsString())
          as Map<String, dynamic>;
      expect(
        again.containsKey('104'),
        isTrue,
        reason: 'the last queued write must not be overwritten away by the '
            'earlier remove',
      );

      // A burst of writes must still land as one parseable table (LRU bound).
      final burst = <Future<void>>[
        for (var i = 0; i < 24; i++) store.write('s$i', material),
      ];
      await Future.wait(burst);
      final finalTable = jsonDecode(await _keysFile.readAsString())
          as Map<String, dynamic>;
      expect(
        finalTable.length,
        inInclusiveRange(1, 16),
        reason: 'the LRU bound still holds under concurrency',
      );
      for (final entry in finalTable.values) {
        expect((entry as Map)['key'], hasLength(64));
      }
    },
  );

  // ── ③ corrupted / failed writes are fail-closed ────────────────────────

  test('a corrupted key table reads as null and survives a failed write',
      () async {
    final store = RealtimeFileKeyStore();
    await _keysFile.parent.create(recursive: true);
    const corrupt = '{"101": {"key": '; // truncated JSON
    await _keysFile.writeAsString(corrupt);

    expect(
      await store.read('101'),
      isNull,
      reason: 'a corrupted table must read as null, not throw',
    );

    // The write's read-modify-write hits the corruption, is absorbed and
    // leaves the previous table byte-for-byte intact.
    await store.write('102', _material());
    expect(
      await _keysFile.readAsString(),
      corrupt,
      reason: 'the failed write must not touch the old table',
    );
    expect(await store.read('102'), isNull);
    expect(
      _keysTmp.existsSync(),
      isFalse,
      reason: 'no temp file may be left behind',
    );
  });

  test('an unwritable support directory absorbs write/remove and recovers',
      () async {
    final store = RealtimeFileKeyStore();
    final material = _material();
    await _keysFile.parent.create(recursive: true);
    await store.write('101', material);
    final onDiskBefore = await _keysFile.readAsString();

    await _chmod('555', _keysFile.parent.path);
    try {
      // Both fire-and-forget callers (the head path and the pause finalize)
      // expect these to never throw.
      await store.write('102', material);
      await store.remove('101');

      expect(
        await _keysFile.readAsString(),
        onDiskBefore,
        reason: 'the previous table survives untouched',
      );
      expect(
        await store.read('101'),
        isNotNull,
        reason: 'the remove could not land either',
      );
      expect(await store.read('102'), isNull);
      final materialRead = await store.read('101');
      expect(materialRead!.key, material.key);
      expect(materialRead.nonce, material.nonce);
      expect(
        _keysTmp.existsSync(),
        isFalse,
        reason: 'the temp file is cleaned up on failure',
      );
    } finally {
      await _chmod('755', _keysFile.parent.path);
    }

    // Once the directory is writable again the queue must still work.
    await store.write('102', material);
    final recovered = await store.read('102');
    expect(recovered, isNotNull);
    expect(recovered!.key, material.key);
  });

  // ── ③ pause/resume restores the key through the store ──────────────────

  test('a pause finalize persists the key and a plain resume restores it',
      () async {
    final fileId = _newFileId();
    const token = 910002;
    final fileKey = _bytes(0x70, 32);
    final nonce = _bytes(0x80, 16);
    final sessionNonce = _bytes(0x90, 16);
    final crypto = _sessionCrypto();
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (_) async {},
      crypto: crypto,
    );
    final file = File(_testRoot.exportPath(fileId));
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      await stream.dispose();
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    // Take: keyed head installs the decryptor, the first slice is decrypted.
    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.fresh,
      takeToken: token,
    );
    final plain0 = _plainFrame(0);
    packets.add(_fileHeadPacket(
      fileId: fileId,
      fileSize: 0,
      crypto: crypto,
      fileKey: fileKey,
      nonce: nonce,
      sessionNonce: sessionNonce,
    ));
    await _until(
      () => crypto.hasFileDecryptor('$fileId'),
      reason: 'the keyed head installed the file decryptor',
    );
    packets.add(_encryptedSlice(0, plain0, fileKey: fileKey, nonce: nonce));
    await _until(
      () => stream.state.bytesReceived == 160,
      reason: 'the first keyed slice decrypted and was written',
    );

    // The head path persists the key; wait for the store write to land so the
    // pause finalize's `_fileKeyWrite` barrier is not the only guarantee.
    await _until(
      () => _keysFile.existsSync(),
      reason: 'the head path persisted the file key',
    );
    final persisted =
        jsonDecode(await _keysFile.readAsString()) as Map<String, dynamic>;
    final entry = persisted['$fileId'] as Map<String, dynamic>;
    expect(
      entry['key'],
      _hex(fileKey),
      reason: 'the store holds the exact key material a resume needs',
    );
    expect(entry['nonce'], _hex(nonce));

    // Pause: the in-memory decryptor is dropped, the persisted key survives.
    final paused = stream.stateStream.firstWhere(
      (s) => !s.active && s.finalizeReason == 'recording_paused',
    );
    stream.onRecordingStopped(paused: true);
    await paused.timeout(const Duration(seconds: 6));
    expect(
      crypto.hasFileDecryptor('$fileId'),
      isFalse,
      reason: 'the pause finalize drops the in-memory decryptor',
    );
    final survived =
        jsonDecode(await _keysFile.readAsString()) as Map<String, dynamic>;
    expect(
      survived.containsKey('$fileId'),
      isTrue,
      reason: 'the persisted key must outlive the pause finalize',
    );

    // A plain (non-takeover) resume restores the key from the store and the
    // appended slices keep decrypting without a new 1A/07 head.
    await stream.startForFileWithMode(
      fileId,
      mode: RealtimeStartMode.resume,
      takeToken: token,
    );
    expect(stream.state.active, isTrue);
    expect(stream.state.resumedSession, isTrue);
    expect(
      crypto.hasFileDecryptor('$fileId'),
      isTrue,
      reason: 'the resume restored the decryptor from the store',
    );
    final plain1 = _plainFrame(1);
    packets.add(_encryptedSlice(1, plain1, fileKey: fileKey, nonce: nonce));
    await _until(
      () => stream.state.bytesReceived == 320,
      reason: 'the resumed session keeps decrypting with the restored key',
    );
    await stream.stop();

    final state = stream.state;
    expect(state.finalizeReason, 'stop');
    expect(state.integritySuspect, isFalse);
    expect(state.path, file.path);
    expect(state.message, '实时文件已保存');
    final bytes = await file.readAsBytes();
    expect(bytes.length, 320);
    expect(bytes.sublist(0, 160), plain0);
    expect(bytes.sublist(160), plain1);
  });
}
