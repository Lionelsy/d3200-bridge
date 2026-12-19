import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/startup_timeline.dart';
import 'package:anker_recorder/state/legacy_stt_provider.dart';
import 'package:anker_recorder/state/recording.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';

/// A real-shaped `transcripts.json` from before transcription was removed.
/// The audio file is intentionally absent: history must stay readable.
const _seedTranscriptsJson = '''
{
  "version": 2,
  "byPath": {
    "/tmp/1783917051.wav": "说话人 1：你好<end>说话人 2：欢迎"
  },
  "byFileId": {
    "1783917051": "说话人 1：你好<end>说话人 2：欢迎"
  },
  "aliasesByPath": {
    "/tmp/1783917051.wav": {"1": "张三", "2": "李四"}
  },
  "aliasesByFileId": {
    "1783917051": {"1": "张三", "2": "李四"}
  },
  "metadata": {
    "file:1783917051": {
      "provider": "apple",
      "sourceLanguage": "zh-CN",
      "revision": 2
    }
  },
  "translations": {
    "file:1783917051": {
      "text": "Hello from Zhang San. Welcome from Li Si.",
      "sourceLanguage": "zh-CN",
      "targetLanguage": "en-US",
      "provider": "apple",
      "sourceRevision": 2
    }
  }
}
''';

void main() {
  final seed = TranscriptStore.decode(jsonDecode(_seedTranscriptsJson));

  test(
    'seeded transcripts.json keeps text and aliases without local audio',
    () {
      const path = '/tmp/1783917051.wav';

      expect(seed.byPath[path], '说话人 1：你好<end>说话人 2：欢迎');
      expect(seed.byFileId[1783917051], '说话人 1：你好<end>说话人 2：欢迎');
      expect(seed.aliasesByPath[path], {'1': '张三', '2': '李四'});
      expect(seed.aliasesByFileId[1783917051], {'1': '张三', '2': '李四'});
    },
  );

  test('seeded metadata and translation survive as read-only data', () {
    final metadata = seed.metadata['file:1783917051']!;
    final translation = seed.translations['file:1783917051']!;

    expect(metadata.provider, SttProvider.apple);
    expect(metadata.sourceLanguage, 'zh-CN');
    expect(metadata.revision, 2);
    expect(translation.text, 'Hello from Zhang San. Welcome from Li Si.');
    expect(translation.sourceLanguage, 'zh-CN');
    expect(translation.targetLanguage, 'en-US');
    expect(translation.provider, SttProvider.apple);
    expect(translation.sourceRevision, 2);
  });

  test('seeded transcripts.json re-encodes without changing its schema', () {
    final encoded = TranscriptStore.encode(
      byPath: seed.byPath,
      byFileId: seed.byFileId,
      aliasesByPath: seed.aliasesByPath,
      aliasesByFileId: seed.aliasesByFileId,
      metadata: seed.metadata,
      translations: seed.translations,
    );

    expect(encoded['version'], 2);
    expect(encoded['byFileId'], contains('1783917051'));
    expect(
      (encoded['metadata'] as Map)['file:1783917051'],
      containsPair('provider', 'apple'),
    );
    expect(
      (encoded['translations'] as Map)['file:1783917051'],
      containsPair('sourceRevision', 2),
    );
    final again = TranscriptStore.decode(encoded);
    expect(again.byPath, seed.byPath);
    expect(again.aliasesByFileId, seed.aliasesByFileId);
    expect(
      again.translations['file:1783917051']!.text,
      'Hello from Zhang San. Welcome from Li Si.',
    );
  });

  test('legacy transcript data loads with empty speaker aliases', () {
    final data = TranscriptStore.decode({
      'byPath': {'/tmp/123.wav': '说话人 1：你好'},
      'byFileId': {'123': '说话人 1：你好'},
    });

    expect(data.byPath['/tmp/123.wav'], '说话人 1：你好');
    expect(data.byFileId[123], '说话人 1：你好');
    expect(data.aliasesByPath, isEmpty);
    expect(data.aliasesByFileId, isEmpty);
    expect(data.metadata, isEmpty);
    expect(data.translations, isEmpty);
  });

  test('speaker aliases round-trip through transcript JSON data', () {
    final encoded = TranscriptStore.encode(
      byPath: const {'/tmp/123.wav': '说话人 1：你好'},
      byFileId: const {123: '说话人 1：你好'},
      aliasesByPath: const {
        '/tmp/123.wav': {'1': '张三'},
      },
      aliasesByFileId: const {
        123: {'1': '张三'},
      },
    );
    final data = TranscriptStore.decode(encoded);

    expect(data.aliasesByPath['/tmp/123.wav'], {'1': '张三'});
    expect(data.aliasesByFileId[123], {'1': '张三'});
  });

  test(
    'provider and revision-bound translation round-trip with legacy source',
    () {
      final data = TranscriptStore.decode(
        TranscriptStore.encode(
          byPath: const {'/tmp/123.wav': 'Original'},
          byFileId: const {123: 'Original'},
          aliasesByPath: const {},
          aliasesByFileId: const {},
          metadata: const {
            'file:123': TranscriptMetadata(
              provider: SttProvider.apple,
              sourceLanguage: 'en-US',
              revision: 2,
            ),
          },
          translations: const {
            'file:123': RecordingTranslation(
              text: '译文',
              sourceLanguage: 'en-US',
              targetLanguage: 'zh',
              provider: SttProvider.apple,
              sourceRevision: 2,
            ),
          },
        ),
      );
      expect(data.byFileId[123], 'Original');
      expect(data.metadata['file:123']!.provider, SttProvider.apple);
      expect(data.translations['file:123']!.sourceRevision, 2);
      expect(data.translations['file:123']!.text, '译文');
      final malformed = TranscriptStore.decode({
        'translations': {
          'file:123': {'text': 5},
        },
      });
      expect(malformed.translations, isEmpty);
    },
  );

  test('unknown or missing historical providers fall back to old defaults', () {
    final data = TranscriptStore.decode({
      'metadata': {
        'file:1': {'provider': 'unknown', 'revision': 3},
        'file:2': {'sourceLanguage': 'en-US'},
      },
      'translations': {
        'file:1': {
          'text': 'legacy translation',
          'sourceLanguage': 'en',
          'targetLanguage': 'zh',
          'provider': 'unknown',
          'sourceRevision': 1,
        },
      },
    });

    expect(data.metadata['file:1']!.provider, SttProvider.soniox);
    expect(data.metadata['file:1']!.revision, 3);
    expect(data.metadata['file:2']!.provider, SttProvider.soniox);
    expect(data.metadata['file:2']!.sourceLanguage, 'en-US');
    expect(data.translations['file:1']!.provider, SttProvider.apple);
  });

  // `loadResult()` reports one monotonic timing per call through
  // `loadTimingSink`, with the existing ok/data semantics byte for byte. The
  // parse dispatches to a worker isolate; the read, gate and timing stay on
  // the caller.
  group('loadResult cold-start timing', () {
    late AppTestRoot root;

    setUpAll(() async {
      root = await installAppTestRoot('transcript_timing_');
    });

    tearDownAll(() async {
      await removeAppTestRoot(root);
    });

    setUp(() async {
      TranscriptStore.loadTimingSink = null;
      for (final path in [
        root.transcriptsFile.path,
        '${root.transcriptsFile.path}.tmp',
      ]) {
        final type = FileSystemEntity.typeSync(path);
        if (type == FileSystemEntityType.file) {
          await File(path).delete();
        }
      }
    });

    tearDown(() {
      TranscriptStore.loadTimingSink = null;
    });

    void expectMonotonic(TranscriptLoadTiming timing) {
      expect(timing.total.isNegative, isFalse);
      expect(timing.read.isNegative, isFalse);
      expect(timing.decode.isNegative, isFalse);
      expect(timing.total, greaterThanOrEqualTo(timing.read));
    }

    test('timing is a Stopwatch measurement, not wall-clock math', () {
      final source = File(
        'lib/state/transcript_store.dart',
      ).readAsStringSync();
      expect(source, contains('Stopwatch'));
      expect(source, isNot(contains('DateTime.now')));
    });

    test('a missing file reports one ok timing with zero bytes', () async {
      final timings = <TranscriptLoadTiming>[];
      TranscriptStore.loadTimingSink = timings.add;

      final result = await TranscriptStore.loadResult();

      expect(result.ok, isTrue);
      expect(result.data.byPath, isEmpty);
      expect(result.data.byFileId, isEmpty);
      expect(timings, hasLength(1));
      expect(timings.single.ok, isTrue);
      expect(timings.single.bytes, 0);
      expectMonotonic(timings.single);
    });

    test('valid JSON reports one timing with the real byte size', () async {
      final file = root.transcriptsFile;
      await file.parent.create(recursive: true);
      await file.writeAsString(
        jsonEncode(<String, Object?>{
          'version': 2,
          'byPath': <String, String>{'/tmp/123.wav': '说话人 1：你好'},
          'byFileId': <String, String>{'123': '说话人 1：你好'},
        }),
      );
      final timings = <TranscriptLoadTiming>[];
      TranscriptStore.loadTimingSink = timings.add;

      final result = await TranscriptStore.loadResult();

      expect(result.ok, isTrue);
      expect(result.data.byPath['/tmp/123.wav'], '说话人 1：你好');
      expect(result.data.byFileId[123], '说话人 1：你好');
      expect(timings, hasLength(1));
      expect(timings.single.ok, isTrue);
      expect(timings.single.bytes, file.lengthSync());
      expectMonotonic(timings.single);
    });

    test('invalid JSON keeps ok=false and the empty table', () async {
      final file = root.transcriptsFile;
      await file.parent.create(recursive: true);
      await file.writeAsString('{not json');
      final timings = <TranscriptLoadTiming>[];
      TranscriptStore.loadTimingSink = timings.add;

      final result = await TranscriptStore.loadResult();

      expect(result.ok, isFalse);
      expect(result.data.byPath, isEmpty);
      expect(result.data.byFileId, isEmpty);
      expect(timings, hasLength(1));
      expect(timings.single.ok, isFalse);
      expect(timings.single.bytes, file.lengthSync());
      expectMonotonic(timings.single);
    });

    test('a 2000-entry file loads completely and reports one timing', () async {
      final file = root.transcriptsFile;
      await file.parent.create(recursive: true);
      final byPath = <String, String>{
        for (var i = 0; i < 2000; i++) '/tmp/$i.wav': 'text $i',
      };
      final byFileId = <String, String>{
        for (var i = 0; i < 2000; i++) '$i': 'text $i',
      };
      await file.writeAsString(
        jsonEncode(<String, Object?>{
          'version': 2,
          'byPath': byPath,
          'byFileId': byFileId,
        }),
      );
      final timings = <TranscriptLoadTiming>[];
      TranscriptStore.loadTimingSink = timings.add;

      final result = await TranscriptStore.loadResult();

      expect(result.ok, isTrue);
      expect(result.data.byPath, hasLength(2000));
      expect(result.data.byFileId, hasLength(2000));
      expect(result.data.byPath['/tmp/0.wav'], 'text 0');
      expect(result.data.byPath['/tmp/1999.wav'], 'text 1999');
      expect(timings, hasLength(1));
      expect(timings.single.bytes, file.lengthSync());
      expect(timings.single.ok, isTrue);
      expectMonotonic(timings.single);
    });

    test('a root that is not a JSON object fails closed with its pinned line',
        () async {
      final file = root.transcriptsFile;
      await file.parent.create(recursive: true);
      await file.writeAsString('[]');
      final timings = <TranscriptLoadTiming>[];
      TranscriptStore.loadTimingSink = timings.add;
      final lines = <String>[];
      final originalDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) lines.add(message);
      };
      addTearDown(() => debugPrint = originalDebugPrint);

      final result = await TranscriptStore.loadResult();

      expect(result.ok, isFalse);
      expect(result.data.byPath, isEmpty);
      expect(result.data.byFileId, isEmpty);
      expect(timings, hasLength(1));
      expect(timings.single.ok, isFalse);
      expect(
        lines.join('\n'),
        contains('[TranscriptStore] load failed: root is not a JSON object'),
      );
    });

    test('invalid JSON keeps the pinned failure line', () async {
      final file = root.transcriptsFile;
      await file.parent.create(recursive: true);
      await file.writeAsString('{not json');
      final timings = <TranscriptLoadTiming>[];
      TranscriptStore.loadTimingSink = timings.add;
      final lines = <String>[];
      final originalDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) lines.add(message);
      };
      addTearDown(() => debugPrint = originalDebugPrint);

      final result = await TranscriptStore.loadResult();

      expect(result.ok, isFalse);
      expect(result.data.byPath, isEmpty);
      expect(result.data.byFileId, isEmpty);
      expect(timings, hasLength(1));
      expect(timings.single.ok, isFalse);
      expect(
        lines.join('\n'),
        contains('[TranscriptStore] load failed: FormatException'),
      );
    });

    test('metadata, translations and aliases survive the worker-isolate decode',
        () async {
      final file = root.transcriptsFile;
      await file.parent.create(recursive: true);
      await file.writeAsString(_seedTranscriptsJson);

      final result = await TranscriptStore.loadResult();

      expect(result.ok, isTrue);
      expect(result.data.byPath, seed.byPath);
      expect(result.data.byFileId, seed.byFileId);
      expect(result.data.aliasesByPath, seed.aliasesByPath);
      expect(result.data.aliasesByFileId, seed.aliasesByFileId);
      expect(
        result.data.metadata['file:1783917051']!.provider,
        SttProvider.apple,
      );
      expect(
        result.data.metadata['file:1783917051']!.sourceLanguage,
        'zh-CN',
      );
      expect(result.data.metadata['file:1783917051']!.revision, 2);
      expect(
        result.data.translations['file:1783917051']!.sourceRevision,
        2,
      );
      expect(
        result.data.translations['file:1783917051']!.text,
        'Hello from Zhang San. Welcome from Li Si.',
      );
    });

    test('the persisted file is exactly the indented encode() output',
        () async {
      final file = root.transcriptsFile;
      await file.parent.create(recursive: true);
      final byPath = <String, String>{'/tmp/42.wav': '说话人 1：你好'};
      final byFileId = <int, String>{42: '说话人 1：你好'};
      final aliasesByPath = <String, Map<String, String>>{
        '/tmp/42.wav': {'1': '张三'},
      };
      final aliasesByFileId = <int, Map<String, String>>{
        42: {'1': '张三'},
      };
      final metadata = <String, TranscriptMetadata>{
        'file:42': const TranscriptMetadata(
          provider: SttProvider.apple,
          sourceLanguage: 'zh-CN',
          revision: 2,
        ),
      };
      final translations = <String, RecordingTranslation>{
        'file:42': const RecordingTranslation(
          text: 'Hello',
          sourceLanguage: 'zh-CN',
          targetLanguage: 'en-US',
          provider: SttProvider.apple,
          sourceRevision: 2,
        ),
      };

      await TranscriptStore.save(
        byPath: byPath,
        byFileId: byFileId,
        aliasesByPath: aliasesByPath,
        aliasesByFileId: aliasesByFileId,
        metadata: metadata,
        translations: translations,
      );

      final expected = const JsonEncoder.withIndent('  ').convert(
        TranscriptStore.encode(
          byPath: byPath,
          byFileId: byFileId,
          aliasesByPath: aliasesByPath,
          aliasesByFileId: aliasesByFileId,
          metadata: metadata,
          translations: translations,
        ),
      );
      expect(await file.readAsString(), expected);
    });

    test('a strict save failure throws while a non-strict save only logs',
        () async {
      final file = root.transcriptsFile;
      await file.parent.create(recursive: true);
      final blocking = Directory(file.path);
      await blocking.create(recursive: true);
      addTearDown(() async {
        final temporary = File('${file.path}.tmp');
        if (await temporary.exists()) await temporary.delete();
        if (await blocking.exists()) await blocking.delete(recursive: true);
      });
      final lines = <String>[];
      final originalDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) lines.add(message);
      };
      addTearDown(() => debugPrint = originalDebugPrint);

      await expectLater(
        TranscriptStore.save(
          byPath: const {'/tmp/1.wav': 'text'},
          byFileId: const {1: 'text'},
          aliasesByPath: const {},
          aliasesByFileId: const {},
          strict: true,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(lines, isNotEmpty);
      expect(lines.last, contains('[TranscriptStore] save failed: '));
      final afterStrict = lines.length;

      await TranscriptStore.save(
        byPath: const {'/tmp/1.wav': 'text'},
        byFileId: const {1: 'text'},
        aliasesByPath: const {},
        aliasesByFileId: const {},
        strict: false,
      );
      expect(lines.length, greaterThan(afterStrict));
      expect(lines.last, contains('[TranscriptStore] save failed: '));
    });

    test('source lock: parse and write dispatch to a worker isolate', () {
      final source = File('lib/state/transcript_store.dart').readAsStringSync();
      expect(source, contains('compute(_decodeOffThread'));
      expect(source, contains('compute(_writeEncodedOffThread'));
      expect(source, isNot(contains('Isolate.run')));
      expect(source, isNot(contains('Isolate.spawn')));
      expect(source, isNot(contains('Isolate.spawnUri')));
      expect(source, isNot(contains('Isolate(')));
    });
  });
}
