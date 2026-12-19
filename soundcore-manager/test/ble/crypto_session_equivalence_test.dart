// Byte-for-byte equivalence and fail-closed coverage for `DeviceCrypto`.
//
// The production ECDH/HKDF/file-key pipeline is compared against independent
// reference implementations built directly from pointycastle primitives:
//  * RFC 5869 HKDF-SHA256 (extract + expand) using `HMac(SHA256Digest())`;
//  * AES-CTR (SIC) with the stream IV `nonce[0..12) || BE32(index * 10)`.
//
// All material is synthetic and deterministic; no real device, Keychain entry
// or network is involved.

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart';

// ── deterministic bytes ──────────────────────────────────────────────────

Uint8List _bytes(int seed, int length) => Uint8List.fromList(
  List<int>.generate(length, (i) => (seed + i * 13) & 0xFF),
);

Uint8List _fromHex(String hex) {
  final out = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

String _toHex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join().toUpperCase();

Uint8List _u32Le(int value) => Uint8List.fromList([
  value & 0xFF,
  (value >> 8) & 0xFF,
  (value >> 16) & 0xFF,
  (value >> 24) & 0xFF,
]);

// ── reference implementations ────────────────────────────────────────────

/// RFC 5869 HKDF-SHA256 (extract + expand) built from HMAC-SHA256.
Uint8List _referenceHkdf({
  required Uint8List ikm,
  required Uint8List salt,
  required Uint8List info,
  required int length,
}) {
  final extract = HMac(SHA256Digest(), 64)..init(KeyParameter(salt));
  final prk = Uint8List(extract.macSize);
  extract
    ..update(ikm, 0, ikm.length)
    ..doFinal(prk, 0);

  final out = Uint8List(length);
  var block = Uint8List(0);
  var offset = 0;
  var counter = 1;
  while (offset < length) {
    final mac = HMac(SHA256Digest(), 64)..init(KeyParameter(prk));
    mac
      ..update(block, 0, block.length)
      ..update(info, 0, info.length)
      ..update(Uint8List.fromList([counter]), 0, 1);
    block = Uint8List(mac.macSize);
    mac.doFinal(block, 0);
    final take = min(block.length, length - offset);
    out.setRange(offset, offset + take, block);
    offset += take;
    counter++;
  }
  return out;
}

/// One AES-CTR block stream with the IV padded/truncated to 16 bytes.
Uint8List _referenceSingleCtr({
  required Uint8List data,
  required Uint8List key,
  required Uint8List iv,
  bool encrypt = false,
}) {
  final padded = Uint8List(16);
  padded.setRange(0, min(16, iv.length), iv);
  final cipher = SICStreamCipher(AESEngine())
    ..init(encrypt, ParametersWithIV(KeyParameter(key), padded));
  final out = Uint8List(data.length);
  cipher.processBytes(data, 0, data.length, out, 0);
  return out;
}

/// Counter for a 160-byte slice at [index]: nonce prefix + BE32(index * 10).
Uint8List _streamCounter(int index, Uint8List nonce) {
  final iv = Uint8List(16);
  iv.setRange(0, min(12, nonce.length), nonce);
  final value = index * 10;
  iv[12] = (value >> 24) & 0xFF;
  iv[13] = (value >> 16) & 0xFF;
  iv[14] = (value >> 8) & 0xFF;
  iv[15] = value & 0xFF;
  return iv;
}

Uint8List _referenceStreamCtr({
  required Uint8List data,
  required Uint8List key,
  required Uint8List nonce,
  required int index,
  bool encrypt = false,
}) {
  final cipher = SICStreamCipher(AESEngine())
    ..init(
      encrypt,
      ParametersWithIV(KeyParameter(key), _streamCounter(index, nonce)),
    );
  final out = Uint8List(data.length);
  cipher.processBytes(data, 0, data.length, out, 0);
  return out;
}

/// A deterministic 32-byte session key for the unwrap/decrypt tests.
DeviceCrypto _sessionCrypto() => DeviceCrypto()..sessionKey = _bytes(0xA5, 32);

Uint8List _wrapFileMaterial({
  required Uint8List sessionKey,
  required Uint8List sessionNonce,
  required List<int> material,
}) {
  final wrapped = DeviceCrypto.aesCtrDecrypt(
    data: Uint8List.fromList(material),
    key: sessionKey,
    iv: sessionNonce,
  );
  if (wrapped == null) throw StateError('test file-key wrapping failed');
  return wrapped;
}

Uint8List _validMaterial({
  required Uint8List fileKey,
  int extraKeyBytes = 0,
}) => Uint8List.fromList([
  ...utf8.encode(DeviceCrypto.fileKeyMagic),
  ...fileKey,
  ...List<int>.filled(extraKeyBytes, 0x5A),
]);

void main() {
  test('keypair reuse and hex getters rotate on resetSession', () {
    final crypto = DeviceCrypto();
    final first = crypto.ensureKeyPair();
    expect(first.length, 65);
    expect(first[0], 0x04);
    final again = crypto.ensureKeyPair();
    expect(again, orderedEquals(first), reason: 'the keypair is reused');

    final pubHex = crypto.publicKeyHex;
    expect(pubHex.length, 130);
    expect(pubHex, _toHex(first));
    expect(pubHex, pubHex.toUpperCase());

    final privHex = crypto.privateKeyHex;
    expect(privHex.length, 64);
    expect(privHex, privHex.toUpperCase());
    expect(crypto.privateKeyHex, privHex, reason: 'private hex is stable');
    expect(crypto.hasSession, isFalse);
    expect(crypto.hasFileDecryptor('1'), isFalse);

    crypto.resetSession();
    expect(crypto.hasSession, isFalse);
    expect(crypto.hasFileDecryptor('1'), isFalse);

    final rotated = crypto.ensureKeyPair();
    expect(rotated.length, 65);
    expect(rotated[0], 0x04);
    expect(rotated, isNot(orderedEquals(first)));
    expect(crypto.publicKeyHex, isNot(pubHex));
  });

  test('two-party ECDH handshake matches reference HKDF and rejects bad material', () {
    final app = DeviceCrypto();
    final peer = DeviceCrypto();
    final appPub = app.ensureKeyPair();
    final peerPub = peer.ensureKeyPair();
    expect(appPub.length, 65);
    expect(peerPub.length, 65);

    final sharedApp = app.computeEcdhShared(peerPub);
    final sharedPeer = peer.computeEcdhShared(appPub);
    expect(sharedApp, isNotNull);
    expect(sharedPeer, isNotNull);
    expect(sharedApp!.length, 32);
    expect(sharedPeer!.length, 32);
    expect(sharedApp, orderedEquals(sharedPeer));

    expect(
      app.completeHandshake(
        devicePublicKey: peerPub,
        deviceSharedKey: sharedPeer,
      ),
      isTrue,
    );
    expect(app.hasSession, isTrue);

    final expectedSessionKey = _referenceHkdf(
      ikm: sharedPeer,
      salt: Uint8List.fromList([1, 2, 3]),
      info: Uint8List.fromList([1, 2, 3]),
      length: 32,
    );
    expect(app.sessionKey, orderedEquals(expectedSessionKey));

    final ikm = _bytes(0x21, 48);
    final salt = Uint8List.fromList([1, 2, 3]);
    final info = Uint8List.fromList([1, 2, 3]);
    for (final length in [1, 16, 32, 48, 64, 100]) {
      final actual = DeviceCrypto.hkdfSha256(
        ikm: ikm,
        salt: salt,
        info: info,
        length: length,
      );
      final expected = _referenceHkdf(
        ikm: ikm,
        salt: salt,
        info: info,
        length: length,
      );
      expect(actual.length, length);
      expect(actual, orderedEquals(expected), reason: 'hkdf length $length');
    }

    final badShared = Uint8List.fromList(sharedPeer);
    badShared[0] ^= 0xFF;
    final mismatch = DeviceCrypto()..ensureKeyPair();
    expect(
      mismatch.completeHandshake(
        devicePublicKey: peerPub,
        deviceSharedKey: badShared,
      ),
      isFalse,
    );
    expect(mismatch.hasSession, isFalse);

    final shortPublic = Uint8List.fromList(peerPub.sublist(0, 64));
    final shortCrypto = DeviceCrypto()..ensureKeyPair();
    expect(
      shortCrypto.completeHandshake(
        devicePublicKey: shortPublic,
        deviceSharedKey: sharedPeer,
      ),
      isFalse,
    );
    expect(shortCrypto.hasSession, isFalse);

    final badPrefix = Uint8List.fromList(peerPub);
    badPrefix[0] = 0x05;
    final prefixCrypto = DeviceCrypto()..ensureKeyPair();
    expect(prefixCrypto.computeEcdhShared(badPrefix), isNull);
    expect(
      prefixCrypto.completeHandshake(
        devicePublicKey: badPrefix,
        deviceSharedKey: sharedPeer,
      ),
      isFalse,
    );
    expect(prefixCrypto.hasSession, isFalse);

    expect(app.computeEcdhShared(Uint8List(0)), isNull);
    expect(DeviceCrypto().computeEcdhShared(peerPub), isNull);
  });

  test('raw 64-byte P-256 generator point equals SEC1 encoding', () {
    const gxHex =
        '6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296';
    const gyHex =
        '4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5';
    final gx = _fromHex(gxHex);
    final gy = _fromHex(gyHex);
    expect(gx.length, 32);
    expect(gy.length, 32);

    final sec1 = Uint8List.fromList([0x04, ...gx, ...gy]);
    final raw64 = Uint8List.fromList([...gx, ...gy]);
    final trailing = Uint8List.fromList([...sec1, 0xAA, 0xBB]);
    expect(sec1.length, 65);
    expect(raw64.length, 64);

    final crypto = DeviceCrypto()..ensureKeyPair();
    final fromSec1 = crypto.computeEcdhShared(sec1);
    final fromRaw = crypto.computeEcdhShared(raw64);
    final fromTrailing = crypto.computeEcdhShared(trailing);
    expect(fromSec1, isNotNull);
    expect(fromSec1!.length, 32);
    expect(fromRaw, orderedEquals(fromSec1));
    expect(fromTrailing, orderedEquals(fromSec1));

    final strict = DeviceCrypto()..ensureKeyPair();
    expect(
      strict.completeHandshake(
        devicePublicKey: raw64,
        deviceSharedKey: fromRaw!,
      ),
      isFalse,
      reason: 'completeHandshake accepts only the 65-byte SEC1 form',
    );
    expect(strict.hasSession, isFalse);
  });

  test('initFileDecrypt rejects missing session, bad nonce, short payload, wrong magic and keeps existing decryptor', () {
    final noSession = DeviceCrypto();
    expect(
      noSession.initFileDecrypt(
        fileId: 'file-1',
        encryptedFileKey: _bytes(0x11, 46),
        sessionNonce: _bytes(0x21, 16),
        nonce: _bytes(0x31, 16),
      ),
      isFalse,
    );
    expect(noSession.hasFileDecryptor('file-1'), isFalse);

    final crypto = _sessionCrypto();
    const fileId = 'file-1';
    final sessionNonce = _bytes(0x21, 16);
    final nonce = _bytes(0x31, 16);
    final fileKey = _bytes(0x61, 32);

    for (final length in [0, 1, 15, 17]) {
      expect(
        crypto.initFileDecrypt(
          fileId: fileId,
          encryptedFileKey: _bytes(0x11, 46),
          sessionNonce: Uint8List(length),
          nonce: nonce,
        ),
        isFalse,
        reason: 'sessionNonce length $length',
      );
      expect(crypto.hasFileDecryptor(fileId), isFalse);
    }

    for (final length in [0, 45]) {
      expect(
        crypto.initFileDecrypt(
          fileId: fileId,
          encryptedFileKey: Uint8List(length),
          sessionNonce: sessionNonce,
          nonce: nonce,
        ),
        isFalse,
        reason: 'encryptedFileKey length $length',
      );
      expect(crypto.hasFileDecryptor(fileId), isFalse);
    }

    final allFf = _wrapFileMaterial(
      sessionKey: crypto.sessionKey!,
      sessionNonce: sessionNonce,
      material: List<int>.filled(46, 0xFF),
    );
    expect(
      crypto.initFileDecrypt(
        fileId: fileId,
        encryptedFileKey: allFf,
        sessionNonce: sessionNonce,
        nonce: nonce,
      ),
      isFalse,
      reason: 'malformed UTF-8 magic must not match',
    );

    final wrongMagic = _wrapFileMaterial(
      sessionKey: crypto.sessionKey!,
      sessionNonce: sessionNonce,
      material: [...utf8.encode('soundcored3201'), ..._bytes(0x51, 32)],
    );
    expect(
      crypto.initFileDecrypt(
        fileId: fileId,
        encryptedFileKey: wrongMagic,
        sessionNonce: sessionNonce,
        nonce: nonce,
      ),
      isFalse,
      reason: 'a one-character magic change must not match',
    );
    expect(crypto.hasFileDecryptor(fileId), isFalse);

    final wrapped = _wrapFileMaterial(
      sessionKey: crypto.sessionKey!,
      sessionNonce: sessionNonce,
      material: _validMaterial(fileKey: fileKey),
    );
    expect(wrapped.length, 46);
    expect(
      crypto.initFileDecrypt(
        fileId: fileId,
        encryptedFileKey: wrapped,
        sessionNonce: sessionNonce,
        nonce: nonce,
      ),
      isTrue,
    );
    expect(crypto.hasFileDecryptor(fileId), isTrue);

    // An already initialized file id returns true before re-validating the
    // material, and must keep the original decryptor untouched.
    expect(
      crypto.initFileDecrypt(
        fileId: fileId,
        encryptedFileKey: Uint8List.fromList([1, 2, 3]),
        sessionNonce: Uint8List(0),
        nonce: Uint8List(0),
      ),
      isTrue,
    );
    final probe = _bytes(0x71, 160);
    for (final seq in [0, 3]) {
      expect(
        crypto.decryptChunk(fileId: fileId, sequence: seq, data: probe),
        orderedEquals(
          _referenceStreamCtr(
            data: probe,
            key: fileKey,
            nonce: nonce,
            index: seq,
          ),
        ),
      );
    }

    expect(
      crypto.decryptChunk(
        fileId: 'unknown-file',
        sequence: 0,
        data: probe,
      ),
      isNull,
    );
  });

  test('initFileDecrypt nonce lengths decrypt like reference AES-CTR', () {
    final crypto = _sessionCrypto();
    final sessionNonce = _bytes(0x91, 16);
    const seqs = [0, 1, 7, 2147483647, 2147483648];

    for (final nonceLength in [0, 8, 12, 16, 20]) {
      final fileKey = _bytes(0x31 + nonceLength, 32);
      final nonce = _bytes(0x70 + nonceLength, nonceLength);
      final wrapped = _wrapFileMaterial(
        sessionKey: crypto.sessionKey!,
        sessionNonce: sessionNonce,
        material: _validMaterial(fileKey: fileKey),
      );
      final fileId = 'nonce-$nonceLength';
      expect(
        crypto.initFileDecrypt(
          fileId: fileId,
          encryptedFileKey: wrapped,
          sessionNonce: sessionNonce,
          nonce: nonce,
        ),
        isTrue,
        reason: 'nonce length $nonceLength',
      );

      // Extra bytes after the 32-byte file key are ignored.
      final longKey = _bytes(0x41 + nonceLength, 42);
      final longWrapped = _wrapFileMaterial(
        sessionKey: crypto.sessionKey!,
        sessionNonce: sessionNonce,
        material: _validMaterial(fileKey: longKey),
      );
      final longFileId = 'nonce-$nonceLength-long';
      expect(
        crypto.initFileDecrypt(
          fileId: longFileId,
          encryptedFileKey: longWrapped,
          sessionNonce: sessionNonce,
          nonce: nonce,
        ),
        isTrue,
        reason: 'long file key at nonce length $nonceLength',
      );
      final truncatedKey = Uint8List.fromList(longKey.sublist(0, 32));

      for (final seq in seqs) {
        final data = _bytes((seq + nonceLength) & 0xFF, 160);
        final before = Uint8List.fromList(data);
        final expected = _referenceStreamCtr(
          data: data,
          key: fileKey,
          nonce: nonce,
          index: seq,
        );
        final actual = crypto.decryptChunk(
          fileId: fileId,
          sequence: seq,
          data: data,
        );
        expect(actual, isNotNull);
        expect(
          actual,
          orderedEquals(expected),
          reason: 'nonce=$nonceLength seq=$seq',
        );
        expect(data, orderedEquals(before));

        final longData = _bytes((seq + nonceLength + 3) & 0xFF, 160);
        final longBefore = Uint8List.fromList(longData);
        final longExpected = _referenceStreamCtr(
          data: longData,
          key: truncatedKey,
          nonce: nonce,
          index: seq,
        );
        final longActual = crypto.decryptChunk(
          fileId: longFileId,
          sequence: seq,
          data: longData,
        );
        expect(longActual, isNotNull);
        expect(
          longActual,
          orderedEquals(longExpected),
          reason: 'long file key nonce=$nonceLength seq=$seq',
        );
        expect(longData, orderedEquals(longBefore));
      }
    }
  });

  test('exportFileKey and restoreFileDecryptor on a fresh instance match reference per chunk', () {
    final crypto = DeviceCrypto();
    final peer = DeviceCrypto();
    final appPub = crypto.ensureKeyPair();
    final peerPub = peer.ensureKeyPair();
    final shared = peer.computeEcdhShared(appPub)!;
    expect(
      crypto.completeHandshake(
        devicePublicKey: peerPub,
        deviceSharedKey: shared,
      ),
      isTrue,
    );

    const fileId = 'file-export';
    final sessionNonce = _bytes(0x91, 16);
    final fileKey = _bytes(0x62, 32);
    final nonce = _bytes(0x33, 16);
    final wrapped = _wrapFileMaterial(
      sessionKey: crypto.sessionKey!,
      sessionNonce: sessionNonce,
      material: _validMaterial(fileKey: fileKey),
    );
    expect(
      crypto.initFileDecrypt(
        fileId: fileId,
        encryptedFileKey: wrapped,
        sessionNonce: sessionNonce,
        nonce: nonce,
      ),
      isTrue,
    );

    const seqs = [0, 1, 7, 2147483647, 2147483648];
    final plainBySeq = <int, Uint8List>{};
    final cipherBySeq = <int, Uint8List>{};
    for (final seq in seqs) {
      final plain = _bytes((seq + 7) & 0xFF, 160);
      final cipher = _referenceStreamCtr(
        data: plain,
        key: fileKey,
        nonce: nonce,
        index: seq,
        encrypt: true,
      );
      plainBySeq[seq] = plain;
      cipherBySeq[seq] = cipher;
      final decrypted = crypto.decryptChunk(
        fileId: fileId,
        sequence: seq,
        data: Uint8List.fromList(cipher),
      );
      expect(decrypted, orderedEquals(plain), reason: 'decrypt seq $seq');
      final reencrypted = crypto.decryptChunk(
        fileId: fileId,
        sequence: seq,
        data: Uint8List.fromList(plain),
      );
      expect(reencrypted, orderedEquals(cipher), reason: 'encrypt seq $seq');
    }

    final exported = crypto.exportFileKey(fileId);
    expect(exported, isNotNull);
    expect(exported!.key.length, 32);
    expect(exported.key, orderedEquals(fileKey));
    expect(exported.nonce, orderedEquals(nonce));
    expect(crypto.exportFileKey('missing-file'), isNull);

    // Mutating the exported copy must not touch the live decryptor.
    exported.key[0] ^= 0xFF;
    exported.nonce[0] ^= 0xFF;
    for (final seq in seqs) {
      expect(
        crypto.decryptChunk(
          fileId: fileId,
          sequence: seq,
          data: Uint8List.fromList(cipherBySeq[seq]!),
        ),
        orderedEquals(plainBySeq[seq]!),
        reason: 'live decryptor after export mutation seq $seq',
      );
    }
    final reExported = crypto.exportFileKey(fileId)!;
    expect(reExported.key, orderedEquals(fileKey));
    expect(reExported.nonce, orderedEquals(nonce));

    final restored = DeviceCrypto();
    expect(restored.hasSession, isFalse);
    expect(
      restored.restoreFileDecryptor(fileId: fileId, material: reExported),
      isTrue,
    );
    for (final seq in seqs) {
      expect(
        restored.decryptChunk(
          fileId: fileId,
          sequence: seq,
          data: Uint8List.fromList(cipherBySeq[seq]!),
        ),
        orderedEquals(plainBySeq[seq]!),
        reason: 'restored decryptor seq $seq',
      );
    }

    // Invalid restore material must be rejected without replacing the
    // existing decryptor.
    final probe = _bytes(0x77, 160);
    final probeExpected = _referenceStreamCtr(
      data: probe,
      key: fileKey,
      nonce: nonce,
      index: 4,
    );
    for (final length in [0, 1, 15, 17, 23, 25, 31, 33]) {
      expect(
        restored.restoreFileDecryptor(
          fileId: fileId,
          material: FileDecryptMaterial(
            key: Uint8List(length),
            nonce: _bytes(0x12, 12),
          ),
        ),
        isFalse,
        reason: 'bad key length $length',
      );
      expect(
        restored.decryptChunk(fileId: fileId, sequence: 4, data: probe),
        orderedEquals(probeExpected),
        reason: 'decryptor kept after bad key length $length',
      );
    }
    for (final length in [0, 5, 11, 17, 32]) {
      expect(
        restored.restoreFileDecryptor(
          fileId: fileId,
          material: FileDecryptMaterial(
            key: Uint8List.fromList(fileKey),
            nonce: Uint8List(length),
          ),
        ),
        isFalse,
        reason: 'bad nonce length $length',
      );
      expect(
        restored.decryptChunk(fileId: fileId, sequence: 4, data: probe),
        orderedEquals(probeExpected),
        reason: 'decryptor kept after bad nonce length $length',
      );
    }

    // Valid key/nonce combinations restore and decrypt like the reference.
    for (final keyLength in [16, 24, 32]) {
      for (final nonceLength in [12, 13, 16]) {
        final key = _bytes(keyLength + nonceLength, keyLength);
        final nonceValue = _bytes(nonceLength + 5, nonceLength);
        final id = 'valid-$keyLength-$nonceLength';
        expect(
          restored.restoreFileDecryptor(
            fileId: id,
            material: FileDecryptMaterial(
              key: Uint8List.fromList(key),
              nonce: Uint8List.fromList(nonceValue),
            ),
          ),
          isTrue,
          reason: 'key=$keyLength nonce=$nonceLength',
        );
        for (final seq in [0, 2147483648]) {
          final data = _bytes(seq + keyLength, 160);
          expect(
            restored.decryptChunk(fileId: id, sequence: seq, data: data),
            orderedEquals(
              _referenceStreamCtr(
                data: data,
                key: key,
                nonce: nonceValue,
                index: seq,
              ),
            ),
            reason: 'restored combo key=$keyLength nonce=$nonceLength seq=$seq',
          );
        }
      }
    }

    restored.clearFile(fileId);
    expect(restored.hasFileDecryptor(fileId), isFalse);
    expect(
      restored.decryptChunk(fileId: fileId, sequence: 0, data: probe),
      isNull,
    );
    expect(restored.exportFileKey(fileId), isNull);
  });

  test('aesCtrDecrypt validates key length and pads short or long IV', () {
    final data = _bytes(0x10, 32);
    for (final length in [0, 1, 15, 17, 23, 25, 31, 33]) {
      expect(
        DeviceCrypto.aesCtrDecrypt(
          data: data,
          key: Uint8List(length),
          iv: _bytes(0x20, 16),
        ),
        isNull,
        reason: 'invalid key length $length',
      );
    }

    var cases = 0;
    for (final keyLength in [16, 24, 32]) {
      for (final ivLength in [0, 1, 8, 12, 15, 16, 20]) {
        for (final dataLength in [0, 1, 16, 17, 160, 333]) {
          final key = _bytes(keyLength + ivLength, keyLength);
          final iv = _bytes(ivLength + 0x40, ivLength);
          final input = _bytes(dataLength + 0x80, dataLength);
          final before = Uint8List.fromList(input);
          final keyBefore = Uint8List.fromList(key);
          final ivBefore = Uint8List.fromList(iv);

          final expected = _referenceSingleCtr(
            data: input,
            key: key,
            iv: iv,
          );
          final actual = DeviceCrypto.aesCtrDecrypt(
            data: input,
            key: key,
            iv: iv,
          );
          final label =
              'key=$keyLength iv=$ivLength data=$dataLength';
          expect(actual, isNotNull, reason: label);
          expect(actual!.length, expected.length, reason: label);
          expect(actual, orderedEquals(expected), reason: label);
          expect(input, orderedEquals(before), reason: '$label input');
          expect(key, orderedEquals(keyBefore), reason: '$label key');
          expect(iv, orderedEquals(ivBefore), reason: '$label iv');
          cases++;
        }
      }
    }
    expect(cases, 3 * 7 * 6);
  });

  test('AudioFileSecretKey.parseFrame 96-byte boundary and fields', () {
    const fileId = 0x11223344;
    const fileSize = 0x55667788;
    final nonce = _bytes(0x11, 16);
    final encryptedFileKey = _bytes(0x22, 46);
    final sessionNonce = _bytes(0x33, 16);

    final raw = Uint8List(97);
    raw.setRange(9, 13, _u32Le(fileId));
    raw.setRange(13, 17, _u32Le(fileSize));
    raw.setRange(17, 33, nonce);
    raw.setRange(33, 79, encryptedFileKey);
    raw.setRange(79, 95, sessionNonce);
    raw[95] = 3;
    raw[96] = 0x5A;

    expect(AudioFileSecretKey.parseFrame(Uint8List(0)), isNull);
    expect(
      AudioFileSecretKey.parseFrame(Uint8List.fromList(raw.sublist(0, 95))),
      isNull,
    );
    expect(
      AudioFileSecretKey.parseFrame(Uint8List.fromList(raw.sublist(0, 96))),
      isNull,
      reason: '96 bytes cannot carry the full encrypted head',
    );

    final parsed = AudioFileSecretKey.parseFrame(raw);
    expect(parsed, isNotNull);
    expect(parsed!.fileId, fileId);
    expect(parsed.fileSize, fileSize);
    expect(parsed.nonce, orderedEquals(nonce));
    expect(parsed.encryptedFileKey, orderedEquals(encryptedFileKey));
    expect(parsed.sessionNonce, orderedEquals(sessionNonce));
    expect(parsed.errorCode, 3);

    final trailing = Uint8List.fromList([...raw, 0x99]);
    final parsedTrailing = AudioFileSecretKey.parseFrame(trailing);
    expect(parsedTrailing, isNotNull);
    expect(parsedTrailing!.fileId, fileId);
    expect(parsedTrailing.fileSize, fileSize);
    expect(parsedTrailing.nonce, orderedEquals(nonce));
    expect(
      parsedTrailing.encryptedFileKey,
      orderedEquals(encryptedFileKey),
    );
    expect(parsedTrailing.sessionNonce, orderedEquals(sessionNonce));
    expect(parsedTrailing.errorCode, 3);
  });
}
