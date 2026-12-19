// Deterministic streaming mux equivalence across the 16 KB read boundary and
// export hardening for OggOpus.writePlayableTo / ensurePlayable: byte-exact
// sidecars, unique temp reservation, directory-target cleanup and format
// rejections.

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:anker_recorder/audio/ogg_opus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

Directory _tempDir() {
  final dir = Directory.systemTemp.createTempSync('ogg_streaming_hardening_');
  addTearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });
  return dir;
}

Uint8List _raw(int length, {int fill = 0x42, int? zeroFrom}) {
  final out = Uint8List(length);
  if (length > 0) {
    out.fillRange(0, length, fill);
    if (zeroFrom != null) out.fillRange(zeroFrom, length, 0);
  }
  return out;
}

List<String> _fileNames(Directory dir) =>
    dir
        .listSync()
        .map((e) => p.basename(e.path))
        .toList()
      ..sort();

({int headerType, int granule}) _lastPage(Uint8List bytes) {
  final view = ByteData.sublistView(bytes);
  for (var i = bytes.length - 27; i >= 0; i--) {
    if (bytes[i] != 0x4F ||
        bytes[i + 1] != 0x67 ||
        bytes[i + 2] != 0x67 ||
        bytes[i + 3] != 0x53) {
      continue;
    }
    final segments = bytes[i + 26];
    final headerEnd = i + 27 + segments;
    if (headerEnd > bytes.length) continue;
    var bodyLength = 0;
    for (var s = 0; s < segments; s++) {
      bodyLength += bytes[i + 27 + s];
    }
    if (headerEnd + bodyLength != bytes.length) continue;
    return (
      headerType: bytes[i + 5],
      granule: view.getUint64(i + 6, Endian.little),
    );
  }
  fail('no Ogg page ends at EOF');
}

Uint8List _wavFixture() => Uint8List.fromList(<int>[
  ...'RIFF'.codeUnits,
  0x24,
  0,
  0,
  0,
  ...'WAVE'.codeUnits,
  ...List<int>.filled(32, 0x11),
]);

Uint8List _oggFixture() => Uint8List.fromList(<int>[
  ...'OggS'.codeUnits,
  ...List<int>.generate(64, (i) => i),
]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'streamed sidecar bytes equal muxRawFrames across 16 KB boundaries and zero tails',
    () async {
      final dir = _tempDir();
      final cases = <({
        String name,
        int length,
        int? zeroFrom,
        int expectedFrames,
      })>[
        (
          name: 'under chunk boundary 15999',
          length: 16000 - 1,
          zeroFrom: null,
          expectedFrames: (15999 + 159) ~/ 160,
        ),
        (
          name: 'exact chunk boundary 16000',
          length: 16000,
          zeroFrom: null,
          expectedFrames: 100,
        ),
        (
          name: 'one byte over chunk boundary 16001',
          length: 16000 + 1,
          zeroFrom: null,
          expectedFrames: 101,
        ),
        (
          name: 'two chunks plus tail 32000+159',
          length: 32000 + 159,
          zeroFrom: null,
          expectedFrames: 201,
        ),
        (
          name: 'all-zero final full frame',
          length: 16000,
          zeroFrom: 16000 - 160,
          expectedFrames: 100,
        ),
        (
          name: 'all-zero short tail',
          length: 16000 + 159,
          zeroFrom: 16000,
          expectedFrames: 101,
        ),
      ];

      for (var i = 0; i < cases.length; i++) {
        final c = cases[i];
        final caseDir = Directory(p.join(dir.path, 'case_$i'))..createSync();
        final raw = _raw(c.length, zeroFrom: c.zeroFrom);
        final source = File(p.join(caseDir.path, 'rec.opus'))
          ..writeAsBytesSync(raw);
        final expected = OggOpus.muxRawFrames(raw);

        final playable = await OggOpus.ensurePlayable(source.path);

        expect(playable, p.join(caseDir.path, 'rec.ogg'), reason: c.name);
        final sidecar = File(playable);
        expect(sidecar.existsSync(), isTrue);
        final bytes = sidecar.readAsBytesSync();
        expect(bytes, expected, reason: '${c.name}: sidecar must equal muxRawFrames');
        expect(
          _fileNames(caseDir),
          <String>['rec.ogg', 'rec.opus'],
          reason: '${c.name}: no temp residue',
        );

        final head = Uint8List.sublistView(bytes, 0, math.min(64, bytes.length));
        final tailLength = math.min(64 * 1024 + 27, bytes.length);
        final tail = Uint8List.sublistView(bytes, bytes.length - tailLength);
        expect(
          OggOpus.isCompleteOgg(
            head: head,
            tail: tail,
            fileLength: bytes.length,
          ),
          isTrue,
          reason: c.name,
        );
        expect(
          OggOpus.isCompleteOgg(
            head: head,
            tail: tail,
            fileLength: bytes.length - 1,
          ),
          isFalse,
          reason: '${c.name}: truncation must fail structural validation',
        );
        final last = _lastPage(bytes);
        expect(last.headerType & 0x04, isNot(0), reason: '${c.name}: EOS flag');
        expect(
          last.granule,
          c.expectedFrames * OggOpus.samplesPerFrame,
          reason: c.name,
        );
      }
    },
  );

  test('writePlayableTo copies WAV and Ogg unchanged and treats same absolute path as a no-op', () async {
    final dir = _tempDir();
    for (final entry in <String, Uint8List>{
      'sample.wav': _wavFixture(),
      'sample.ogg': _oggFixture(),
    }.entries) {
      final source = File(p.join(dir.path, entry.key))
        ..writeAsBytesSync(entry.value);
      final target = File(p.join(dir.path, 'copy_${entry.key}'));
      final beforeModified = source.lastModifiedSync();

      await OggOpus.writePlayableTo(source.path, target.path);

      expect(target.readAsBytesSync(), entry.value, reason: entry.key);
      expect(source.readAsBytesSync(), entry.value);
      expect(_fileNames(dir).where((n) => n.contains('.tmp')), isEmpty);

      await OggOpus.writePlayableTo(source.path, source.absolute.path);
      expect(source.readAsBytesSync(), entry.value, reason: 'same-path no-op');
      expect(source.lastModifiedSync(), beforeModified);
      expect(_fileNames(dir).where((n) => n.contains('.tmp')), isEmpty);
    }
    expect(_fileNames(dir), <String>[
      'copy_sample.ogg',
      'copy_sample.wav',
      'sample.ogg',
      'sample.wav',
    ]);
  });

  test('a pre-existing target .tmp placeholder is preserved while a unique temp is used and cleaned', () async {
    final dir = _tempDir();
    final wavSource = File(p.join(dir.path, 'src.wav'))
      ..writeAsBytesSync(_wavFixture());
    final wavTarget = p.join(dir.path, 'out.wav');
    final wavPlaceholder = File('$wavTarget.tmp')
      ..writeAsStringSync('occupied wav placeholder');

    await OggOpus.writePlayableTo(wavSource.path, wavTarget);

    expect(File(wavTarget).readAsBytesSync(), _wavFixture());
    expect(wavPlaceholder.readAsStringSync(), 'occupied wav placeholder');
    expect(File('$wavTarget.tmp.1').existsSync(), isFalse);

    final raw = _raw(32000 + 159);
    final opusSource = File(p.join(dir.path, 'raw.opus'))
      ..writeAsBytesSync(raw);
    final opusTarget = p.join(dir.path, 'out.ogg');
    final opusPlaceholder = File('$opusTarget.tmp')
      ..writeAsStringSync('occupied mux placeholder');

    await OggOpus.writePlayableTo(opusSource.path, opusTarget);

    expect(File(opusTarget).readAsBytesSync(), OggOpus.muxRawFrames(raw));
    expect(opusPlaceholder.readAsStringSync(), 'occupied mux placeholder');
    expect(File('$opusTarget.tmp.1').existsSync(), isFalse);
    expect(_fileNames(dir).where((n) => n.endsWith('.tmp.1')), isEmpty);
  });

  test('a target path that is a directory fails, cleans its temp and keeps the directory', () async {
    final dir = _tempDir();

    final wavSource = File(p.join(dir.path, 'src.wav'))
      ..writeAsBytesSync(_wavFixture());
    final wavDir = Directory(p.join(dir.path, 'blocked.wav'))..createSync();
    final marker = File(p.join(wavDir.path, 'marker.txt'))
      ..writeAsStringSync('keep');
    await expectLater(
      OggOpus.writePlayableTo(wavSource.path, wavDir.path),
      throwsA(isA<FileSystemException>()),
    );
    expect(wavDir.existsSync(), isTrue);
    expect(marker.readAsStringSync(), 'keep');
    expect(File('${wavDir.path}.tmp').existsSync(), isFalse);

    final raw = _raw(16000 + 1);
    final opusSource = File(p.join(dir.path, 'src.opus'))
      ..writeAsBytesSync(raw);
    final opusDir = Directory(p.join(dir.path, 'blocked.ogg'))..createSync();
    await expectLater(
      OggOpus.writePlayableTo(opusSource.path, opusDir.path),
      throwsA(isA<FileSystemException>()),
    );
    expect(opusDir.existsSync(), isTrue);
    expect(File('${opusDir.path}.tmp').existsSync(), isFalse);

    final sidecarSource = File(p.join(dir.path, 'take.opus'))
      ..writeAsBytesSync(raw);
    final sidecarDir = Directory(p.join(dir.path, 'take.ogg'))..createSync();
    await expectLater(
      OggOpus.ensurePlayable(sidecarSource.path),
      throwsA(isA<FileSystemException>()),
    );
    expect(sidecarDir.existsSync(), isTrue);
    expect(File('${sidecarDir.path}.tmp').existsSync(), isFalse);
    expect(sidecarSource.existsSync(), isTrue);
    expect(_fileNames(dir).where((n) => n.endsWith('.tmp')), isEmpty);
  });

  test('writePlayableTo rejects encrypted, missing, empty and unsupported inputs in order', () async {
    final dir = _tempDir();
    final target = p.join(dir.path, 'never_created.ogg');

    final bin = File(p.join(dir.path, 'cipher.opus.bin'))
      ..writeAsBytesSync(<int>[1, 2, 3, 4]);
    await expectLater(
      OggOpus.writePlayableTo(bin.path, target),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          '加密文件无法导出',
        ),
      ),
    );
    expect(File(target).existsSync(), isFalse);

    final missingBin = p.join(dir.path, 'absent.opus.bin');
    await expectLater(
      OggOpus.writePlayableTo(missingBin, target),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          '加密文件无法导出',
        ),
      ),
    );
    expect(File(target).existsSync(), isFalse);

    final missing = p.join(dir.path, 'missing.opus');
    await expectLater(
      OggOpus.writePlayableTo(missing, target),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          '文件不存在：$missing',
        ),
      ),
    );
    expect(File(target).existsSync(), isFalse);

    final empty = File(p.join(dir.path, 'empty.opus'))..writeAsBytesSync(const []);
    await expectLater(
      OggOpus.writePlayableTo(empty.path, target),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', '文件为空'),
      ),
    );
    expect(File(target).existsSync(), isFalse);

    final unknown = File(p.join(dir.path, 'sample.pcm'))
      ..writeAsBytesSync(List<int>.filled(16, 0x33));
    await expectLater(
      OggOpus.writePlayableTo(unknown.path, target),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          '不支持的文件格式',
        ),
      ),
    );
    expect(File(target).existsSync(), isFalse);
    expect(
      _fileNames(dir).where((n) => n.contains('.tmp') || n == p.basename(target)),
      isEmpty,
    );
  });
}
