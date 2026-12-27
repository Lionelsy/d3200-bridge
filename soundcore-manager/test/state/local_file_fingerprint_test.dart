// Unit tests for the identity check that guards an automatic device delete at
// the wire: the local `.opus` captured right after the Opus probe must still be
// exactly that file when the `1A/10` reaches the platform write.
//
// Everything runs in a private temporary directory; nothing here touches a
// device, a socket or a real export.

import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// Sampled whole (no larger than one full set of windows).
const int _smallLength = 3 * 160;

/// Larger than [LocalFileFingerprint.windowCount] ×
/// [LocalFileFingerprint.windowBytes], so it is sampled through windows.
const int _largeLength = 4 * 1024 * 1024;

/// Where window [index] of a file of [length] starts.
int _windowStart(int index, int length) =>
    (index * (length - LocalFileFingerprint.windowBytes)) ~/
    (LocalFileFingerprint.windowCount - 1);

Uint8List _bytes(int length, int fill) =>
    Uint8List.fromList(List<int>.generate(length, (i) => (fill + i) & 0xff));

void main() {
  late Directory dir;
  late File file;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('local_file_fingerprint_');
    file = File(p.join(dir.path, 'take.opus'));
  });

  tearDown(() async {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  group('capture', () {
    test('captures a regular file of exactly the expected length', () {
      file.writeAsBytesSync(_bytes(_smallLength, 0x11), flush: true);
      final fingerprint = LocalFileFingerprint.capture(
        file.path,
        expectedLength: _smallLength,
      );
      expect(fingerprint, isNotNull);
      expect(fingerprint!.length, _smallLength);
      expect(fingerprint.stillMatches(file.path), isTrue);
    });

    test('is null when the file is shorter or longer than expected', () {
      file.writeAsBytesSync(_bytes(_smallLength, 0x11), flush: true);
      expect(
        LocalFileFingerprint.capture(
          file.path,
          expectedLength: _smallLength + 160,
        ),
        isNull,
      );
      expect(
        LocalFileFingerprint.capture(file.path, expectedLength: 160),
        isNull,
      );
    });

    test('is null for a missing path, a directory or a symbolic link', () {
      file.writeAsBytesSync(_bytes(_smallLength, 0x11), flush: true);
      // Missing.
      expect(
        LocalFileFingerprint.capture(
          p.join(dir.path, 'gone.opus'),
          expectedLength: _smallLength,
        ),
        isNull,
      );
      // Directory.
      expect(
        LocalFileFingerprint.capture(dir.path, expectedLength: _smallLength),
        isNull,
      );
      // A link is not the verified file, even when its target is.
      final link = Link(p.join(dir.path, 'link.opus'));
      try {
        link.createSync(file.path);
      } on FileSystemException {
        // Creating links can be refused in a sandbox: nothing to assert then.
        return;
      }
      expect(
        LocalFileFingerprint.capture(link.path, expectedLength: _smallLength),
        isNull,
      );
    });

    test('is null for a non-positive expected length', () {
      file.writeAsBytesSync(_bytes(_smallLength, 0x11), flush: true);
      expect(
        LocalFileFingerprint.capture(file.path, expectedLength: 0),
        isNull,
      );
      expect(
        LocalFileFingerprint.capture(file.path, expectedLength: -1),
        isNull,
      );
    });
  });

  group('stillMatches', () {
    for (final length in [_smallLength, _largeLength]) {
      final kind = length == _smallLength ? 'small' : 'large';

      test('accepts the unchanged $kind file', () {
        file.writeAsBytesSync(_bytes(length, 0x11), flush: true);
        final fingerprint = LocalFileFingerprint.capture(
          file.path,
          expectedLength: length,
        )!;
        // Reading it does not change what it is.
        expect(file.readAsBytesSync(), hasLength(length));
        expect(fingerprint.stillMatches(file.path), isTrue);
      });

      test('rejects a $kind file that was deleted or moved away', () {
        file.writeAsBytesSync(_bytes(length, 0x11), flush: true);
        final fingerprint = LocalFileFingerprint.capture(
          file.path,
          expectedLength: length,
        )!;
        file.renameSync('${file.path}.moved');
        expect(fingerprint.stillMatches(file.path), isFalse);
        File('${file.path}.moved').deleteSync();
        expect(fingerprint.stillMatches(file.path), isFalse);
      });

      test('rejects a $kind file that was truncated or extended', () {
        file.writeAsBytesSync(_bytes(length, 0x11), flush: true);
        final fingerprint = LocalFileFingerprint.capture(
          file.path,
          expectedLength: length,
        )!;
        file.writeAsBytesSync(_bytes(length - 160, 0x11), flush: true);
        expect(fingerprint.stillMatches(file.path), isFalse);
        file.writeAsBytesSync(_bytes(length + 160, 0x11), flush: true);
        expect(fingerprint.stillMatches(file.path), isFalse);
      });

      test(
        'rejects a $kind file replaced by different content of the same length',
        () {
          file.writeAsBytesSync(_bytes(length, 0x11), flush: true);
          final fingerprint = LocalFileFingerprint.capture(
            file.path,
            expectedLength: length,
          )!;
          file.writeAsBytesSync(_bytes(length, 0x22), flush: true);
          expect(fingerprint.stillMatches(file.path), isFalse);
        },
      );
    }

    test('rejects a large file whose content changed inside a sampled window', () {
      file.writeAsBytesSync(_bytes(_largeLength, 0x11), flush: true);
      final fingerprint = LocalFileFingerprint.capture(
        file.path,
        expectedLength: _largeLength,
      )!;
      // One byte in the first window of the file's second half: a different
      // take of the same length differs here even though length, head and tail
      // of the first window are untouched.
      final offset = _windowStart(
        LocalFileFingerprint.windowCount ~/ 2,
        _largeLength,
      );
      final changed = _bytes(_largeLength, 0x11);
      changed[offset] ^= 0xff;
      file.writeAsBytesSync(changed, flush: true);
      expect(fingerprint.stillMatches(file.path), isFalse);
    });

    test(
      'rejects a large file rewritten with one byte changed between windows',
      () {
        file.writeAsBytesSync(_bytes(_largeLength, 0x11), flush: true);
        final fingerprint = LocalFileFingerprint.capture(
          file.path,
          expectedLength: _largeLength,
        )!;
        // Outside every sampled window: only the file's own identity and
        // timestamps can tell. A rewritten file is never the verified one.
        final gap =
            _windowStart(0, _largeLength) +
            LocalFileFingerprint.windowBytes +
            1000;
        expect(
          gap,
          lessThan(_windowStart(1, _largeLength)),
          reason: 'the offset must lie between the first two windows',
        );
        final changed = _bytes(_largeLength, 0x11);
        changed[gap] ^= 0xff;
        file.writeAsBytesSync(changed, flush: true);
        expect(fingerprint.stillMatches(file.path), isFalse);
      },
    );

    test('rejects a path whose file was replaced through a symbolic link', () {
      file.writeAsBytesSync(_bytes(_smallLength, 0x11), flush: true);
      final fingerprint = LocalFileFingerprint.capture(
        file.path,
        expectedLength: _smallLength,
      )!;
      final twin = File(p.join(dir.path, 'twin.opus'))
        ..writeAsBytesSync(_bytes(_smallLength, 0x11), flush: true);
      try {
        file.deleteSync();
        Link(file.path).createSync(twin.path);
      } on FileSystemException {
        // Creating links can be refused in a sandbox: nothing to assert then.
        return;
      }
      expect(
        LocalFileFingerprint.capture(file.path, expectedLength: _smallLength),
        isNull,
      );
      expect(fingerprint.stillMatches(file.path), isFalse);
    });
  });
}
