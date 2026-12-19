// Per-file cleanup markers: `exports/.wav-cleanup/<id>.json`.
//
// The marker is the only thing that lets a later scan skip the normal
// `.opus -> .wav` conversion, so its identity check (length + first/last 64 B)
// must survive a rename, reject any content change, and fail closed on a
// corrupt document without taking other ids down with it.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/state/wav_cleanup.dart';
import 'package:anker_recorder/state/wav_cleanup_marker_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/wav_cleanup_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory exports;
  late WavCleanupMarkerStore store;

  setUp(() {
    exports = Directory.systemTemp.createTempSync('wav_cleanup_marker_');
    store = WavCleanupMarkerStore(exports);
  });

  tearDown(() {
    try {
      exports.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<WavCleanupOpusFingerprint> fingerprintFor(File file) async {
    final fingerprint = await WavCleanup.readOpusFingerprint(file);
    expect(fingerprint, isNotNull);
    return fingerprint!;
  }

  Future<File> writeOpus(String name, {int frames = 2, int seed = 0xBC}) async {
    final file = File(p.join(exports.path, name))
      ..writeAsBytesSync(opusPayload(frames, seed: seed), flush: true);
    return file;
  }

  test(
    'write then read round-trips id, fingerprint and label atomically',
    () async {
      final opus = await writeOpus('123.opus');
      final fingerprint = await fingerprintFor(opus);

      final written = await store.write(
        WavCleanupMarker(
          fileId: 123,
          fingerprint: fingerprint,
          wavLabel: '团队会议',
        ),
      );
      expect(written, isTrue);

      final markerFile = File(
        p.join(exports.path, WavCleanupMarkerStore.directoryName, '123.json'),
      );
      expect(markerFile.existsSync(), isTrue);
      expect(
        File('${markerFile.path}.tmp').existsSync(),
        isFalse,
        reason: 'the temporary file is renamed into place',
      );

      final decoded =
          jsonDecode(markerFile.readAsStringSync()) as Map<String, dynamic>;
      expect(decoded['version'], WavCleanupMarkerStore.version);
      expect(decoded['fileId'], 123);
      expect(decoded['opusBytes'], 2 * opusFrameBytes);
      expect(base64Decode(decoded['opusHead'] as String), hasLength(64));
      expect(base64Decode(decoded['opusTail'] as String), hasLength(64));

      final marker = await store.read(123);
      expect(marker, isNotNull);
      expect(marker!.fileId, 123);
      expect(marker.wavLabel, '团队会议');
      expect(marker.matches(fingerprint), isTrue);
      expect(await store.matches(123, fingerprint), isTrue);
    },
  );

  test('a rewrite replaces the previous marker', () async {
    final opus = await writeOpus('124.opus');
    final first = await fingerprintFor(opus);
    expect(
      await store.write(
        WavCleanupMarker(fileId: 124, fingerprint: first, wavLabel: '旧名'),
      ),
      isTrue,
    );

    final second = WavCleanupOpusFingerprint(
      bytes: first.bytes,
      head: Uint8List.fromList(List<int>.filled(64, 0x11)),
      tail: Uint8List.fromList(List<int>.filled(64, 0x22)),
    );
    expect(
      await store.write(
        WavCleanupMarker(fileId: 124, fingerprint: second, wavLabel: '新名'),
      ),
      isTrue,
    );

    final marker = await store.read(124);
    expect(marker!.wavLabel, '新名');
    expect(marker.matches(second), isTrue);
    expect(marker.matches(first), isFalse);
  });

  test(
    'a renamed Opus still matches — identity is content, not the path',
    () async {
      final opus = await writeOpus('125.opus');
      final fingerprint = await fingerprintFor(opus);
      expect(
        await store.write(
          WavCleanupMarker(fileId: 125, fingerprint: fingerprint, wavLabel: ''),
        ),
        isTrue,
      );

      final renamed = File(p.join(exports.path, '125_改名.opus'))
        ..writeAsBytesSync(opus.readAsBytesSync(), flush: true);

      expect(await store.matches(125, (await fingerprintFor(renamed))), isTrue);
    },
  );

  test('changed Opus content with the same length no longer matches', () async {
    final opus = await writeOpus('126.opus');
    final fingerprint = await fingerprintFor(opus);
    expect(
      await store.write(
        WavCleanupMarker(fileId: 126, fingerprint: fingerprint, wavLabel: ''),
      ),
      isTrue,
    );

    final bytes = opus.readAsBytesSync();
    bytes[70] = bytes[70] ^ 0xFF; // middle byte: head/tail unchanged
    opus.writeAsBytesSync(bytes, flush: true);

    final middleChanged = await fingerprintFor(opus);
    expect(middleChanged.bytes, fingerprint.bytes);
    // The documented limit: a middle-only replacement of the same length is
    // not detected (the worst case is one WAV that can be rebuilt from Opus).
    expect(await store.matches(126, middleChanged), isTrue);

    // A head change must mismatch.
    bytes[0] = bytes[0] ^ 0xFF;
    opus.writeAsBytesSync(bytes, flush: true);
    expect(await store.matches(126, (await fingerprintFor(opus))), isFalse);
  });

  test('wrong length or changed tail fails the match', () async {
    final opus = await writeOpus('127.opus');
    final fingerprint = await fingerprintFor(opus);
    expect(
      await store.write(
        WavCleanupMarker(fileId: 127, fingerprint: fingerprint, wavLabel: ''),
      ),
      isTrue,
    );

    final grown = File(p.join(exports.path, '127_grown.opus'))
      ..writeAsBytesSync(
        Uint8List.fromList([
          ...opus.readAsBytesSync(),
          ...List<int>.filled(opusFrameBytes, 0x33),
        ]),
        flush: true,
      );
    expect(await store.matches(127, (await fingerprintFor(grown))), isFalse);
  });

  test('missing marker reads null and matches false', () async {
    expect(await store.read(999), isNull);
    final fingerprint = await fingerprintFor(await writeOpus('999.opus'));
    expect(await store.matches(999, fingerprint), isFalse);
  });

  test('corrupt or foreign markers fail closed for that id only', () async {
    final directory = Directory(
      p.join(exports.path, WavCleanupMarkerStore.directoryName),
    )..createSync(recursive: true);

    final cases = <String, String>{
      '130': 'not json',
      '131': jsonEncode({'version': 999, 'fileId': 131}),
      '132': jsonEncode({
        'version': WavCleanupMarkerStore.version,
        'fileId': 999, // another id's document
        'opusBytes': 320,
        'opusHead': base64Encode(Uint8List(64)),
        'opusTail': base64Encode(Uint8List(64)),
        'label': '',
      }),
      '133': jsonEncode({
        'version': WavCleanupMarkerStore.version,
        'fileId': 133,
        'opusBytes': 0,
        'opusHead': base64Encode(Uint8List(64)),
        'opusTail': base64Encode(Uint8List(64)),
        'label': '',
      }),
      '134': jsonEncode({
        'version': WavCleanupMarkerStore.version,
        'fileId': 134,
        'opusBytes': 320,
        'opusHead': base64Encode(Uint8List(8)), // too short
        'opusTail': base64Encode(Uint8List(64)),
        'label': '',
      }),
      '135': jsonEncode({
        'version': WavCleanupMarkerStore.version,
        'fileId': 135,
        'opusBytes': 320,
        'opusHead': '***not base64***',
        'opusTail': base64Encode(Uint8List(64)),
        'label': '',
      }),
    };
    for (final entry in cases.entries) {
      File(p.join(directory.path, '${entry.key}.json'))
          .writeAsStringSync(entry.value);
      expect(await store.read(int.parse(entry.key)), isNull, reason: entry.key);
    }

    // A valid marker beside the corrupt ones still works.
    final opus = await writeOpus('136.opus');
    final fingerprint = await fingerprintFor(opus);
    expect(
      await store.write(
        WavCleanupMarker(fileId: 136, fingerprint: fingerprint, wavLabel: '好'),
      ),
      isTrue,
    );
    expect(await store.read(136), isNotNull);
    expect(await store.read(130), isNull);
  });

  test('remove deletes the marker and a stale temporary file', () async {
    final opus = await writeOpus('137.opus');
    final fingerprint = await fingerprintFor(opus);
    expect(
      await store.write(
        WavCleanupMarker(fileId: 137, fingerprint: fingerprint, wavLabel: ''),
      ),
      isTrue,
    );
    final directory = Directory(
      p.join(exports.path, WavCleanupMarkerStore.directoryName),
    );
    final temporary = File(p.join(directory.path, '137.json.tmp'))
      ..writeAsStringSync('stale');

    await store.remove(137);

    expect(store.fileFor(137).existsSync(), isFalse);
    expect(temporary.existsSync(), isFalse);
    expect(await store.read(137), isNull);
    // Idempotent.
    await store.remove(137);
  });

  test('an I/O failure reports false instead of throwing', () async {
    // Occupy the marker directory path with a regular file: create()/rename()
    // must fail and the controller keeps the WAV.
    File(p.join(exports.path, WavCleanupMarkerStore.directoryName))
        .writeAsStringSync('blocked');
    final opus = await writeOpus('138.opus');
    final fingerprint = await fingerprintFor(opus);

    expect(
      await store.write(
        WavCleanupMarker(fileId: 138, fingerprint: fingerprint, wavLabel: ''),
      ),
      isFalse,
    );
    expect(store.fileFor(138).existsSync(), isFalse);
  });
}
