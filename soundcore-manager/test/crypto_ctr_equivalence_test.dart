// AES-CTR equivalence for per-file export decryptors.
//
// The export decryptor is kept hot across chunks. Its byte stream must stay
// identical to a fresh AES-CTR cipher for every chunk index, including chunks
// that cross the 32-bit counter wrap and carry into the nonce prefix.

import 'dart:math';
import 'dart:typed_data';

import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart';

Uint8List _counter(int index, Uint8List nonce) {
  final iv = Uint8List(16);
  iv.setRange(0, min(12, nonce.length), nonce);
  final c = index * 10;
  iv[12] = (c >> 24) & 0xFF;
  iv[13] = (c >> 16) & 0xFF;
  iv[14] = (c >> 8) & 0xFF;
  iv[15] = c & 0xFF;
  return iv;
}

Uint8List _referenceCtr(
  Uint8List data,
  Uint8List key,
  Uint8List nonce,
  int index, {
  bool encrypt = false,
}) {
  final cipher = SICStreamCipher(AESEngine())
    ..init(
      encrypt,
      ParametersWithIV(KeyParameter(key), _counter(index, nonce)),
    );
  final out = Uint8List(data.length);
  cipher.processBytes(data, 0, data.length, out, 0);
  return out;
}

Uint8List _key(int length, int seed) => Uint8List.fromList([
  for (var i = 0; i < length; i++) (seed + i * 7) & 0xFF,
]);

Uint8List _nonce(int length, int seed) => Uint8List.fromList([
  for (var i = 0; i < length; i++) (seed + i * 13) & 0xFF,
]);

Uint8List _data(int length, int seed) => Uint8List.fromList([
  for (var i = 0; i < length; i++) (seed + i * 31) & 0xFF,
]);

void main() {
  test('hot decrypt path matches a fresh AES-CTR stream across the matrix', () {
    const keyLengths = [16, 24, 32];
    const nonceLengths = [12, 13, 16];
    const indices = [0, 1, 9, 4096, 429496730];
    const dataLengths = [0, 1, 15, 16, 17, 160, 166, 1000, 4097];
    var cases = 0;

    for (final keyLen in keyLengths) {
      for (final nonceLen in nonceLengths) {
        final key = _key(keyLen, keyLen * 3 + nonceLen);
        final nonce = _nonce(nonceLen, nonceLen + 17);
        final keyBefore = Uint8List.fromList(key);
        final nonceBefore = Uint8List.fromList(nonce);
        final decryptor = AesCtrStreamDecrypt(fileKey: key, nonce: nonce);

        for (final index in indices) {
          for (final length in dataLengths) {
            final input = _data(length, index + length + keyLen);
            final inputBefore = Uint8List.fromList(input);
            final expected = _referenceCtr(input, key, nonce, index);
            final actual = decryptor.decryptChunk(input, index);
            final label =
                'key=$keyLen nonce=$nonceLen index=$index length=$length';

            expect(actual, isNotNull, reason: label);
            expect(actual!.length, expected.length, reason: label);
            expect(actual, orderedEquals(expected), reason: label);
            expect(input, orderedEquals(inputBefore), reason: '$label input');
            expect(key, orderedEquals(keyBefore), reason: '$label key');
            expect(nonce, orderedEquals(nonceBefore), reason: '$label nonce');
            expect(
              decryptor.buildCounter(index),
              orderedEquals(_counter(index, nonce)),
              reason: '$label counter',
            );
            cases++;
          }
        }
      }
    }

    expect(cases, keyLengths.length * nonceLengths.length * indices.length * dataLengths.length);
  });

  test('a 32-bit counter carry in one chunk does not pollute the next chunk', () {
    final key = _key(32, 0x41);
    final nonce = _nonce(12, 0x77);
    final decryptor = AesCtrStreamDecrypt(fileKey: key, nonce: nonce);

    const firstIndex = 2147483647;
    const secondIndex = 2147483648;
    final firstData = _data(160, 1);
    final secondData = _data(160, 2);

    // The ten blocks of this chunk run from 0xFFFFFFF6 to 0xFFFFFFFF; the
    // cipher's increment after the last block carries into the prefix.
    expect(
      decryptor.buildCounter(firstIndex).sublist(12),
      [0xFF, 0xFF, 0xFF, 0xF6],
    );
    final firstExpected = _referenceCtr(firstData, key, nonce, firstIndex);
    final firstActual = decryptor.decryptChunk(firstData, firstIndex);
    expect(firstActual, orderedEquals(firstExpected));

    final secondExpected = _referenceCtr(secondData, key, nonce, secondIndex);
    final secondActual = decryptor.decryptChunk(secondData, secondIndex);
    expect(
      secondActual,
      orderedEquals(secondExpected),
      reason: 'the next chunk must start from a clean nonce prefix',
    );

    // Do the same sequence on a fresh instance to prove state did not leak
    // only in the reused direction.
    final fresh = AesCtrStreamDecrypt(fileKey: key, nonce: nonce);
    expect(
      fresh.decryptChunk(secondData, secondIndex),
      orderedEquals(secondExpected),
    );
  });

  test('reused decryptor is stateless across out-of-order and repeated chunks', () {
    final key = _key(24, 0x29);
    final nonce = _nonce(16, 0x15);
    final decryptor = AesCtrStreamDecrypt(fileKey: key, nonce: nonce);

    final data5 = _data(160, 5);
    final data3 = _data(320, 3);
    final expected5 = _referenceCtr(data5, key, nonce, 5);
    final expected3 = _referenceCtr(data3, key, nonce, 3);

    final out5a = decryptor.decryptChunk(data5, 5)!;
    expect(out5a, orderedEquals(expected5));
    final out3 = decryptor.decryptChunk(data3, 3)!;
    expect(out3, orderedEquals(expected3));
    final out5b = decryptor.decryptChunk(data5, 5)!;
    expect(out5b, orderedEquals(expected5));
    final out5c = decryptor.decryptChunk(data5, 5)!;
    expect(out5c, orderedEquals(expected5));

    // Returning a fresh buffer means mutating an earlier result cannot
    // corrupt the next call.
    out5a[0] ^= 0xFF;
    final out5d = decryptor.decryptChunk(data5, 5)!;
    expect(out5d, orderedEquals(expected5));
  });

  test('invalid key lengths return null without throwing', () {
    for (final length in [0, 1, 15, 20, 23, 31, 33]) {
      final key = Uint8List(length);
      final nonce = Uint8List(12);
      late AesCtrStreamDecrypt decryptor;
      expect(
        () => decryptor = AesCtrStreamDecrypt(fileKey: key, nonce: nonce),
        returnsNormally,
        reason: 'key length $length',
      );
      expect(decryptor.decryptChunk(_data(160, 1), 0), isNull);
      expect(decryptor.decryptChunk(Uint8List(0), 0), isNull);
    }

    for (final length in [16, 24, 32]) {
      final decryptor = AesCtrStreamDecrypt(
        fileKey: Uint8List(length),
        nonce: Uint8List(12),
      );
      final empty = decryptor.decryptChunk(Uint8List(0), 7);
      expect(empty, isNotNull, reason: 'key length $length');
      expect(empty, isA<Uint8List>());
      expect(empty, isEmpty);
    }
  });

  test('CTR encryption and decryption share the same keystream', () {
    for (final keyLen in [16, 24, 32]) {
      final key = _key(keyLen, keyLen);
      final nonce = _nonce(13, 0x33);
      final decryptor = AesCtrStreamDecrypt(fileKey: key, nonce: nonce);
      for (final index in [0, 9, 2147483648, 429496730]) {
        final plain = _data(1000, keyLen + index);
        final ciphertext = _referenceCtr(
          plain,
          key,
          nonce,
          index,
          encrypt: true,
        );
        expect(
          decryptor.decryptChunk(ciphertext, index),
          orderedEquals(plain),
          reason: 'key=$keyLen index=$index',
        );
        final decryptorCipher = decryptor.decryptChunk(plain, index)!;
        expect(
          _referenceCtr(decryptorCipher, key, nonce, index),
          orderedEquals(plain),
          reason: 'key=$keyLen index=$index reverse',
        );
      }
    }
  });
}
