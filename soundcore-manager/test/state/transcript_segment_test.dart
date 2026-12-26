import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/state/recording.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('TranscriptSegment', () {
    test('validates range and non-blank text, and trims text', () {
      expect(
        () => TranscriptSegment(startMs: -1, endMs: 10, text: 'a'),
        throwsArgumentError,
      );
      expect(
        () => TranscriptSegment(startMs: 100, endMs: 99, text: 'a'),
        throwsArgumentError,
      );
      expect(
        () => TranscriptSegment(startMs: 0, endMs: 10, text: '   '),
        throwsArgumentError,
      );
      final segment = TranscriptSegment(
        startMs: 1000,
        endMs: 2000,
        text: '  hello  ',
      );
      expect(segment.text, 'hello');
      expect(segment.startMs, 1000);
      expect(segment.endMs, 2000);
      expect(
        TranscriptSegment(startMs: 1000, endMs: 1000, text: 'zero-length'),
        isA<TranscriptSegment>(),
      );
    });

    test('JSON round-trips and accepts wire start_ms/end_ms keys', () {
      final segment = TranscriptSegment(
        startMs: 4000,
        endMs: 6500,
        text: '测试内容',
      );
      final encoded = segment.toJson();
      expect(encoded, {
        'startMs': 4000,
        'endMs': 6500,
        'text': '测试内容',
      });
      expect(TranscriptSegment.fromJson(encoded), segment);

      final decoded = TranscriptSegment.fromJson(<String, Object?>{
        'start_ms': 1200,
        'end_ms': 2400,
        'text': 'wire',
      });
      expect(decoded.startMs, 1200);
      expect(decoded.endMs, 2400);
      expect(decoded.text, 'wire');
    });

    test('malformed JSON throws FormatException; decodeList skips bad items', () {
      expect(
        () => TranscriptSegment.fromJson(const <String, Object?>{
          'startMs': '0',
          'endMs': 10,
          'text': 'x',
        }),
        throwsFormatException,
      );
      expect(
        () => TranscriptSegment.fromJson(const <String, Object?>{
          'startMs': 10,
          'endMs': 5,
          'text': 'x',
        }),
        throwsFormatException,
      );
      expect(
        () => TranscriptSegment.fromJson(const <String, Object?>{
          'startMs': 0,
          'endMs': 5,
          'text': ' ',
        }),
        throwsFormatException,
      );
      expect(TranscriptSegment.tryDecode('nope'), isNull);

      final list = TranscriptSegment.decodeList(<Object?>[
        <String, Object?>{
          'startMs': 0,
          'endMs': 100,
          'text': 'first',
        },
        'invalid',
        <String, Object?>{
          'startMs': 5,
          'endMs': 1,
          'text': 'bad range',
        },
        <String, Object?>{
          'start_ms': 1000,
          'end_ms': 2000,
          'text': 'second',
        },
      ]);
      expect(list.map((segment) => segment.text), ['first', 'second']);
      expect(TranscriptSegment.decodeList('not a list'), isEmpty);
    });
  });

  group('timestamp formatting', () {
    test('formatSegmentTimestamp renders mm:ss and h:mm:ss', () {
      expect(formatSegmentTimestamp(0), '00:00');
      expect(formatSegmentTimestamp(-250), '00:00');
      expect(formatSegmentTimestamp(999), '00:00');
      expect(formatSegmentTimestamp(1000), '00:01');
      expect(formatSegmentTimestamp(4000), '00:04');
      expect(formatSegmentTimestamp(59999), '00:59');
      expect(formatSegmentTimestamp(60000), '01:00');
      expect(formatSegmentTimestamp(3599000), '59:59');
      expect(formatSegmentTimestamp(3600000), '1:00:00');
      expect(formatSegmentTimestamp(3661000), '1:01:01');
      expect(formatSegmentTimestamp(36000000), '10:00:00');
    });

    test('formatSegmentsWithTimestamps emits one [mm:ss] line per segment', () {
      final segments = [
        TranscriptSegment(startMs: 0, endMs: 1000, text: 'Intro'),
        TranscriptSegment(startMs: 4000, endMs: 6000, text: 'Second'),
        TranscriptSegment(startMs: 3600000, endMs: 3602000, text: 'Later'),
      ];
      expect(
        formatSegmentsWithTimestamps(segments),
        '[00:00] Intro\n[00:04] Second\n[1:00:00] Later',
      );
      expect(formatSegmentsWithTimestamps(const []), '');
    });
  });

  group('joinSegmentsToPlainText', () {
    test('concatenates close segments with semantic spacing', () {
      final segments = [
        TranscriptSegment(startMs: 0, endMs: 1000, text: 'hello'),
        TranscriptSegment(startMs: 1100, endMs: 2000, text: 'world'),
        TranscriptSegment(startMs: 2050, endMs: 3000, text: '你好'),
        TranscriptSegment(startMs: 3000, endMs: 4000, text: '世界'),
      ];
      expect(joinSegmentsToPlainText(segments), 'hello world你好世界');
    });

    test('uses a paragraph break for gaps of at least 2.5 seconds', () {
      final segments = [
        TranscriptSegment(startMs: 0, endMs: 1000, text: 'first'),
        TranscriptSegment(startMs: 3499, endMs: 4000, text: 'same'),
        TranscriptSegment(startMs: 6500, endMs: 7000, text: 'next'),
      ];
      expect(joinSegmentsToPlainText(segments), 'first same\n\nnext');
      expect(joinSegmentsToPlainText(const []), '');
    });
  });

  group('splitPlainTextForDisplay', () {
    test('returns no paragraphs for blank text', () {
      expect(splitPlainTextForDisplay('   \n  '), isEmpty);
    });

    test('preserves existing newline paragraphs', () {
      expect(
        splitPlainTextForDisplay('  first paragraph \n\n second \nthird\n'),
        ['first paragraph', 'second', 'third'],
      );
    });

    test('short plain text is one paragraph', () {
      expect(splitPlainTextForDisplay('Just one sentence.'), [
        'Just one sentence.',
      ]);
      expect(splitPlainTextForDisplay('没有标点的一句话'), ['没有标点的一句话']);
    });

    test('gently splits long single-paragraph Chinese at sentence ends', () {
      final sentence = '这是一句用于测试段落切分的句子。';
      final text = List.filled(16, sentence).join();
      final paragraphs = splitPlainTextForDisplay(text);
      expect(paragraphs.length, greaterThan(1));
      expect(paragraphs.join(), text);
      for (final paragraph in paragraphs) {
        expect(paragraph.runes.length, lessThanOrEqualTo(180));
        expect(paragraph.endsWith('。'), isTrue);
      }
    });

    test('does not split inside decimals or abbreviations without spaces', () {
      final sentences = List.filled(14, 'Version 3.14 is stable. ').join();
      final paragraphs = splitPlainTextForDisplay(sentences);
      expect(paragraphs.join(' ').replaceAll(RegExp(r'\s+'), ' ').trim(),
          sentences.trim());
      expect(paragraphs.every((p) => !p.contains('3.\n')), isTrue);
      expect(
        splitPlainTextForDisplay('Pi is 3.14. Next.'),
        ['Pi is 3.14. Next.'],
      );
    });
  });

  group('TranscriptStore segments persistence', () {
    setUp(() async {
      TranscriptStore.debugLoadGate = null;
      final file = await AppPaths.documentsFile('transcripts.json');
      if (await file.exists()) await file.delete();
    });

    tearDown(() async {
      await TranscriptStore.debugDrainPendingWrites();
    });

    test('old JSON without segment keys decodes with empty segment maps', () async {
      final file = await AppPaths.documentsFile('transcripts.json');
      await file.writeAsString(
        jsonEncode(<String, Object?>{
          'version': 2,
          'byPath': <String, String>{'/tmp/a.opus': 'legacy text'},
          'byFileId': <String, String>{'42': 'legacy by id'},
          'aliasesByPath': <String, Object?>{},
          'aliasesByFileId': <String, Object?>{},
          'metadata': <String, Object?>{},
          'translations': <String, Object?>{},
        }),
      );
      final loaded = await TranscriptStore.loadResult();
      expect(loaded.ok, isTrue);
      expect(loaded.data.byPath['/tmp/a.opus'], 'legacy text');
      expect(loaded.data.byFileId[42], 'legacy by id');
      expect(loaded.data.segmentsByPath, isEmpty);
      expect(loaded.data.segmentsByFileId, isEmpty);
    });

    test('encode omits empty segment maps and round-trips segments', () {
      final segments = [
        TranscriptSegment(startMs: 0, endMs: 1000, text: 'one'),
        TranscriptSegment(startMs: 1000, endMs: 2500, text: 'two'),
      ];
      final without = TranscriptStore.encode(
        byPath: const <String, String>{'/tmp/a': 'text'},
        byFileId: const <int, String>{1: 'text'},
        aliasesByPath: const {},
        aliasesByFileId: const {},
      );
      expect(without.containsKey('segmentsByPath'), isFalse);
      expect(without.containsKey('segmentsByFileId'), isFalse);

      final withSegments = TranscriptStore.encode(
        byPath: const <String, String>{'/tmp/a': 'one two'},
        byFileId: const <int, String>{1: 'one two'},
        aliasesByPath: const {},
        aliasesByFileId: const {},
        segmentsByPath: {'/tmp/a': segments},
        segmentsByFileId: {1: segments},
      );
      expect(withSegments['segmentsByPath'], isNotNull);
      final decoded = TranscriptStore.decode(withSegments);
      expect(decoded.segmentsByPath['/tmp/a'], segments);
      expect(decoded.segmentsByFileId[1], segments);
    });

    test('decode skips malformed segment entries without dropping text', () {
      final decoded = TranscriptStore.decode(<String, Object?>{
        'byPath': <String, String>{'/tmp/a': 'text'},
        'segmentsByPath': <String, Object?>{
          '/tmp/a': <Object?>[
            <String, Object?>{
              'startMs': 0,
              'endMs': 1000,
              'text': 'valid',
            },
            <String, Object?>{'startMs': -1, 'endMs': 10, 'text': 'bad'},
            'garbage',
          ],
          '/tmp/b': <Object?>[
            <String, Object?>{'startMs': 1, 'endMs': 2, 'text': '  '},
          ],
        },
      });
      expect(decoded.byPath['/tmp/a'], 'text');
      expect(decoded.segmentsByPath['/tmp/a'], [
        TranscriptSegment(startMs: 0, endMs: 1000, text: 'valid'),
      ]);
      expect(decoded.segmentsByPath.containsKey('/tmp/b'), isFalse);
    });

    test('save and load persist segments by path and fileId', () async {
      final segments = [
        TranscriptSegment(startMs: 0, endMs: 900, text: 'alpha'),
        TranscriptSegment(startMs: 4000, endMs: 5000, text: 'beta'),
      ];
      await TranscriptStore.save(
        byPath: const <String, String>{'/tmp/a.opus': 'alpha\n\nbeta'},
        byFileId: const <int, String>{7: 'alpha\n\nbeta'},
        aliasesByPath: const {},
        aliasesByFileId: const {},
        segmentsByPath: {'/tmp/a.opus': segments},
        segmentsByFileId: {7: segments},
      );
      await TranscriptStore.debugDrainPendingWrites();
      final loaded = await TranscriptStore.loadResult();
      expect(loaded.ok, isTrue);
      expect(loaded.data.segmentsByPath['/tmp/a.opus'], segments);
      expect(loaded.data.segmentsByFileId[7], segments);
    });

    test('loadResult returns ok=false when transcripts.json is a directory', () async {
      final file = await AppPaths.documentsFile('transcripts.json');
      if (await file.exists()) await file.delete();
      final dir = Directory(file.path);
      await dir.create(recursive: true);
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });

      final loaded = await TranscriptStore.loadResult();
      expect(loaded.ok, isFalse);
      expect(loaded.data.byPath, isEmpty);
    });

    test('loadResult returns ok=false on EACCES parent directory', () async {
      final uid = Process.runSync('id', ['-u']).stdout.toString().trim();
      if (Platform.isWindows || uid == '0') return;
      final file = await AppPaths.documentsFile('transcripts.json');
      await file.parent.create(recursive: true);
      await file.writeAsString('{"version":2,"byPath":{"/a":"ok"}}');
      await Process.run('chmod', ['000', file.parent.path]);
      addTearDown(() async {
        await Process.run('chmod', ['755', file.parent.path]);
      });

      final loaded = await TranscriptStore.loadResult();
      expect(
        loaded.ok,
        isFalse,
        reason: 'EACCES must keep fail-closed write guard armed',
      );
    });
  });
}
