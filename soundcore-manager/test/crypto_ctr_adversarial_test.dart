// Adversarial AES-CTR equivalence checks for the per-file export decryptor.
//
// The reused decryptor must produce the same byte stream as a freshly
// initialised AES-CTR stream for every chunk index, including chunks that
// cross the 32-bit counter boundary and carry into the nonce prefix. These
// cases attack state leaking between calls: short nonces, chunks spanning the
// wrap, an empty chunk between wrapped chunks, a mutated counter buffer and
// callers retaining an earlier result.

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
  final cipher = SICStreamCipher(
    AESEngine(),
  )..init(encrypt, ParametersWithIV(KeyParameter(key), _counter(index, nonce)));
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
  test('short nonces pad to twelve bytes and survive wrapped chunks', () {
    const nonceLengths = [0, 1, 5, 11, 12, 13, 16];
    const keyLengths = [16, 24, 32];
    const indices = [429496729, 429496730, 2147483647, 2147483648];
    const lengths = [160, 480, 17];
    var cases = 0;

    for (final nonceLen in nonceLengths) {
      for (final keyLen in keyLengths) {
        final key = _key(keyLen, keyLen * 5 + nonceLen);
        final nonce = _nonce(nonceLen, 0x5a + nonceLen);
        final decryptor = AesCtrStreamDecrypt(fileKey: key, nonce: nonce);

        for (final index in indices) {
          for (final length in lengths) {
            final input = _data(length, index + length + keyLen);
            final expected = _referenceCtr(input, key, nonce, index);
            final actual = decryptor.decryptChunk(input, index);
            final label =
                'key=$keyLen nonce=$nonceLen index=$index length=$length';
            expect(actual, isNotNull, reason: label);
            expect(actual, orderedEquals(expected), reason: label);
            expect(
              decryptor.buildCounter(index),
              orderedEquals(_counter(index, nonce)),
              reason: '$label counter',
            );
            cases++;
          }
        }

        // Running chunks in order across the wrap, with an empty chunk in
        // between and then jumping back to index 0, must not leak a prefix
        // carry or any other state into later calls.
        final chunk = _data(160, nonceLen + keyLen);
        expect(
          decryptor.decryptChunk(chunk, 429496729),
          orderedEquals(_referenceCtr(chunk, key, nonce, 429496729)),
        );
        final empty = decryptor.decryptChunk(Uint8List(0), 429496729);
        expect(empty, isNotNull);
        expect(empty, isEmpty);
        expect(
          decryptor.decryptChunk(chunk, 429496730),
          orderedEquals(_referenceCtr(chunk, key, nonce, 429496730)),
        );
        expect(
          decryptor.decryptChunk(chunk, 429496729),
          orderedEquals(_referenceCtr(chunk, key, nonce, 429496729)),
        );
        expect(
          decryptor.decryptChunk(chunk, 0),
          orderedEquals(_referenceCtr(chunk, key, nonce, 0)),
        );
      }
    }

    expect(
      cases,
      nonceLengths.length * keyLengths.length * indices.length * lengths.length,
    );
  });

  test('a multi-wrap chunk does not pollute the next chunk', () {
    final key = _key(32, 0x77);
    final nonce = _nonce(12, 0x19);
    final decryptor = AesCtrStreamDecrypt(fileKey: key, nonce: nonce);

    const firstIndex = 2147483647;
    const secondIndex = 2147483648;
    final firstData = _data(480, 1);
    final secondData = _data(160, 2);

    expect(
      decryptor.decryptChunk(firstData, firstIndex),
      orderedEquals(_referenceCtr(firstData, key, nonce, firstIndex)),
    );
    expect(
      decryptor.decryptChunk(secondData, secondIndex),
      orderedEquals(_referenceCtr(secondData, key, nonce, secondIndex)),
      reason: 'the carry written into the prefix by the long chunk must reset',
    );

    // A fresh instance shows the contaminated path is not hiding in the
    // reused direction only.
    final fresh = AesCtrStreamDecrypt(fileKey: key, nonce: nonce);
    expect(
      fresh.decryptChunk(secondData, secondIndex),
      orderedEquals(_referenceCtr(secondData, key, nonce, secondIndex)),
    );
  });

  test('mutating a buildCounter result does not corrupt later decryption', () {
    final key = _key(24, 0x21);
    final nonce = _nonce(13, 0x47);
    final decryptor = AesCtrStreamDecrypt(fileKey: key, nonce: nonce);
    final input = _data(160, 0x33);

    final counter = decryptor.buildCounter(2147483647);
    expect(counter, orderedEquals(_counter(2147483647, nonce)));
    counter.fillRange(0, counter.length, 0);
    expect(
      decryptor.decryptChunk(input, 2147483647),
      orderedEquals(_referenceCtr(input, key, nonce, 2147483647)),
    );

    final zero = decryptor.buildCounter(0);
    zero[0] ^= 0xFF;
    expect(
      decryptor.decryptChunk(input, 0),
      orderedEquals(_referenceCtr(input, key, nonce, 0)),
    );
  });

  test('retaining one chunk result does not alias later calls', () {
    final key = _key(16, 0x11);
    final nonce = _nonce(12, 0x22);
    final decryptor = AesCtrStreamDecrypt(fileKey: key, nonce: nonce);

    final firstInput = _data(160, 5);
    final firstOut = decryptor.decryptChunk(firstInput, 5)!;
    final snapshot = Uint8List.fromList(firstOut);
    expect(firstOut, orderedEquals(snapshot));

    final secondInput = _data(333, 3);
    final secondOut = decryptor.decryptChunk(secondInput, 3)!;
    expect(
      firstOut,
      orderedEquals(snapshot),
      reason: 'a later call must not overwrite a retained output buffer',
    );
    expect(identical(firstOut, secondOut), isFalse);
    expect(secondOut, orderedEquals(_referenceCtr(secondInput, key, nonce, 3)));

    secondOut[0] ^= 0xFF;
    expect(
      decryptor.decryptChunk(secondInput, 3),
      orderedEquals(_referenceCtr(secondInput, key, nonce, 3)),
    );
  });
}
