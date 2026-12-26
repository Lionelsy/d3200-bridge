import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/asr_service/local_stream_segmenter.dart'
    show localStreamContextMaxBytes;
import 'package:anker_recorder/state/hotword_store.dart';
import 'package:flutter_test/flutter_test.dart';

HotwordEntry _entry(
  String term, {
  String? id,
  String note = '',
  bool enabled = true,
}) => HotwordEntry(
  id: id ?? 'id_${term.hashCode}_${enabled}_$note',
  term: term,
  note: note,
  enabled: enabled,
);

void main() {
  group('composeHotwordContext', () {
    test('deduplicates enabled terms case-insensitively in entry order', () {
      final budget = composeHotwordContext([
        _entry('Anker'),
        _entry('disabled', enabled: false),
        _entry('anker'),
        _entry('soundcore', note: 'brand'),
        _entry('ANKER'),
        _entry('  soundcore  '),
        _entry('undefined', enabled: false),
      ]);
      expect(budget.context, 'Anker soundcore');
      expect(budget.includedCount, 2);
      expect(budget.droppedCount, 0);
      expect(budget.usedBytes, utf8.encode('Anker soundcore').length);
      expect(budget.maxBytes, localStreamContextMaxBytes);
      expect(budget.isOverLimit, isFalse);
    });

    test('skips blank terms and disabled entries', () {
      final budget = composeHotwordContext([
        _entry('   '),
        _entry('off', enabled: false),
        _entry('', enabled: true),
      ]);
      expect(budget.context, '');
      expect(budget.includedCount, 0);
      expect(budget.droppedCount, 0);
      expect(budget.usedBytes, 0);
      expect(budget.usageFraction, 0);
    });

    test('preserves manual context and enforces a strict UTF-8 byte budget', () {
      final budget = composeHotwordContext(
        [
          _entry('Anker'),
          _entry('abcdefghij'),
          _entry('中文词'),
        ],
        manualContext: 'manual notes',
        maxBytes: 35,
      );
      expect(budget.maxBytes, 35);
      expect(budget.usedBytes, lessThanOrEqualTo(35));
      expect(utf8.encode(budget.context).length, lessThanOrEqualTo(35));
      expect(budget.context, endsWith(' manual notes'));
      expect(budget.context, startsWith('Anker'));
      expect(budget.context, contains('abcdefghij'));
      expect(budget.includedCount, 2);
      expect(budget.droppedCount, 1);
      expect(budget.isOverLimit, isTrue);
    });

    test('continues packing later shorter terms after an oversized term', () {
      final budget = composeHotwordContext(
        [
          _entry('a' * 30),
          _entry('ok'),
        ],
        maxBytes: 20,
      );
      expect(budget.context, 'ok');
      expect(budget.includedCount, 1);
      expect(budget.droppedCount, 1);
    });

    test('counts CJK terms by UTF-8 bytes, not characters', () {
      // Each CJK term is 9 bytes; space adds 1 byte.
      final budget = composeHotwordContext(
        [
          _entry('热词一'),
          _entry('热词二'),
          _entry('热词三'),
        ],
        maxBytes: 19,
      );
      expect(budget.context, '热词一 热词二');
      expect(budget.usedBytes, 19);
      expect(budget.includedCount, 2);
      expect(budget.droppedCount, 1);
    });

    test('manual context at or over the limit truncates and drops all terms', () {
      final over = composeHotwordContext(
        [_entry('Anker')],
        manualContext: 'x' * 30,
        maxBytes: 10,
      );
      expect(over.context, 'x' * 10);
      expect(over.usedBytes, 10);
      expect(over.includedCount, 0);
      expect(over.droppedCount, 1);
      expect(over.isOverLimit, isTrue);

      final exact = composeHotwordContext(
        [_entry('Anker')],
        manualContext: 'x' * 10,
        maxBytes: 10,
      );
      expect(exact.context, 'x' * 10);
      expect(exact.includedCount, 0);
      expect(exact.droppedCount, 1);
    });

    test('zero maxBytes yields an empty context and drops enabled terms', () {
      final budget = composeHotwordContext(
        [_entry('Anker')],
        manualContext: 'manual',
        maxBytes: 0,
      );
      expect(budget.context, '');
      expect(budget.usedBytes, 0);
      expect(budget.maxBytes, 0);
      expect(budget.includedCount, 0);
      expect(budget.droppedCount, 1);
      expect(budget.usageFraction, 0);
    });

    test('default max is the 2048-byte local stream context cap', () {
      expect(localStreamContextMaxBytes, 2048);
      final entries = [
        for (var i = 0; i < 200; i++)
          _entry('term-$i-abcdefghij'),
      ];
      final budget = composeHotwordContext(entries);
      expect(budget.maxBytes, 2048);
      expect(budget.usedBytes, lessThanOrEqualTo(2048));
      expect(budget.droppedCount, greaterThan(0));
      expect(budget.includedCount + budget.droppedCount, entries.length);
      expect(budget.usageFraction, lessThanOrEqualTo(1));
      expect(budget.usageFraction, greaterThan(0.85));
      expect(budget.isOverLimit, isTrue);
    });

    test('HotwordStore.composeContext is an alias of the pure composer', () {
      final budget = HotwordStore.composeContext(
        entries: [_entry('Anker')],
        manualContext: 'ctx',
      );
      expect(budget.context, 'Anker ctx');
    });
  });

  group('HotwordEntry and JSON encode/decode', () {
    test('entry trims term/note accessors and round-trips JSON', () {
      final entry = HotwordEntry(
        id: 'id1',
        term: '  Anker  ',
        note: ' note ',
        enabled: false,
      );
      expect(entry.normalizedTerm, 'Anker');
      expect(entry.normalizedNote, 'note');
      expect(entry.toJson(), {
        'id': 'id1',
        'term': '  Anker  ',
        'note': ' note ',
        'enabled': false,
      });
      expect(HotwordEntry.tryDecode(entry.toJson()), isNotNull);
      expect(HotwordEntry.tryDecode(entry.toJson())!.term, 'Anker');
      expect(entry.copyWith(enabled: true).enabled, isTrue);
      expect(entry.copyWith(enabled: true).id, 'id1');
    });

    test('encode skips blank terms; decode skips malformed entries', () {
      final encoded = HotwordStore.encode([
        _entry('Anker', id: 'a'),
        _entry('   ', id: 'blank'),
        _entry('soundcore', id: 'b', enabled: false),
      ]);
      expect(encoded['version'], 1);
      final raw = encoded['entries'] as List;
      expect(raw, hasLength(2));

      final decoded = HotwordStore.decode(<String, Object?>{
        'version': 1,
        'entries': <Object?>[
          <String, Object?>{'id': 'a', 'term': ' Anker ', 'note': 'n'},
          <String, Object?>{'term': 'no-id'},
          <String, Object?>{'id': 'bad', 'term': '   '},
          'not a map',
          <String, Object?>{'id': 'c', 'term': 'C', 'enabled': false},
        ],
      });
      expect(decoded.map((entry) => entry.term), ['Anker', 'no-id', 'C']);
      expect(decoded[0].note, 'n');
      expect(decoded[0].enabled, isTrue);
      expect(decoded[1].id, isNotEmpty);
      expect(decoded[2].enabled, isFalse);
      expect(HotwordStore.decode('nope'), isEmpty);
      expect(HotwordStore.decode(<String, Object?>{'entries': 'x'}), isEmpty);
    });

    test('decode replaces duplicate ids so widget keys stay unique', () {
      final decoded = HotwordStore.decode(<String, Object?>{
        'entries': <Object?>[
          <String, Object?>{'id': 'same', 'term': 'one'},
          <String, Object?>{'id': 'same', 'term': 'two'},
          <String, Object?>{'id': 'same', 'term': 'three'},
        ],
      });
      expect(decoded, hasLength(3));
      expect(decoded.map((entry) => entry.id).toSet(), hasLength(3));
      expect(decoded.first.id, 'same');
      expect(decoded.map((entry) => entry.term), ['one', 'two', 'three']);
    });
  });

  group('HotwordStore persistence', () {
    late File file;

    setUp(() async {
      await HotwordStore.debugDrainPendingWrites();
      HotwordStore.debugResetForTesting();
      file = await AppPaths.documentsFile(HotwordStore.fileName);
      if (await file.exists()) await file.delete();
    });

    tearDown(() async {
      await HotwordStore.debugDrainPendingWrites();
      HotwordStore.debugResetForTesting();
    });

    test('save snapshots immediately, persists under Documents and reloads', () async {
      final entries = [
        _entry('Anker', id: 'a', note: 'brand'),
        _entry('soundcore', id: 'b', enabled: false),
      ];
      await HotwordStore.save(entries);
      expect(HotwordStore.currentEntries, entries);
      expect(HotwordStore.isLoaded, isTrue);
      await HotwordStore.debugDrainPendingWrites();
      expect(await file.exists(), isTrue);
      final raw = jsonDecode(await file.readAsString()) as Map;
      expect(raw['version'], 1);
      expect((raw['entries'] as List), hasLength(2));

      HotwordStore.debugResetForTesting();
      expect(HotwordStore.currentEntries, isEmpty);
      final loaded = await HotwordStore.load();
      expect(loaded, entries);
      expect(HotwordStore.currentEntries, entries);
    });

    test('ensureLoaded reads an existing file once and caches it', () async {
      await file.writeAsString(
        jsonEncode(HotwordStore.encode([_entry('Cached', id: 'c')])),
      );
      final loaded = await HotwordStore.ensureLoaded();
      expect(loaded.single.term, 'Cached');
      expect(HotwordStore.isLoaded, isTrue);

      await file.writeAsString(
        jsonEncode(HotwordStore.encode([_entry('Changed', id: 'd')])),
      );
      final again = await HotwordStore.ensureLoaded();
      expect(again.single.term, 'Cached');
    });

    test('missing or corrupt files load as an empty dictionary without throwing', () async {
      final missing = await HotwordStore.loadResult();
      expect(missing.entries, isEmpty);
      expect(missing.ok, isTrue);
      expect(HotwordStore.isLoaded, isTrue);
      expect(HotwordStore.lastLoadCorrupt, isFalse);

      final backup = File('${file.path}.corrupt.bak');
      if (await backup.exists()) await backup.delete();

      HotwordStore.debugResetForTesting();
      await file.writeAsString('{not json');
      final badJson = await HotwordStore.loadResult();
      expect(badJson.entries, isEmpty);
      expect(badJson.ok, isFalse);
      expect(HotwordStore.currentEntries, isEmpty);
      expect(HotwordStore.lastLoadCorrupt, isTrue);
      expect(await backup.exists(), isTrue);
      expect(await backup.readAsString(), '{not json');

      // Refuses to silently overwrite a corrupt file unless explicitly allowed.
      await expectLater(
        HotwordStore.save([_entry('ShouldNotOverwrite', id: 'x')]),
        throwsA(isA<FileSystemException>()),
      );
      expect(await file.readAsString(), '{not json');
      expect(HotwordStore.lastLoadCorrupt, isTrue);

      await backup.delete();
      HotwordStore.debugResetForTesting();
      await file.writeAsString('[]');
      expect(await HotwordStore.load(), isEmpty);
      expect(HotwordStore.lastLoadCorrupt, isTrue);
      expect(await backup.exists(), isTrue);
      expect(await backup.readAsString(), '[]');

      // Explicit overwrite clears corrupt flag and persists cleanly.
      await HotwordStore.save(
        [_entry('Recovered', id: 'r')],
        allowOverwriteCorrupt: true,
      );
      expect(HotwordStore.lastLoadCorrupt, isFalse);
      expect(HotwordStore.currentEntries.single.term, 'Recovered');
      await backup.delete();
    });

    test('invalid UTF-8 and EACCES mark hotwords corrupt fail-closed', () async {
      final backup = File('${file.path}.corrupt.bak');
      if (await backup.exists()) await backup.delete();
      await file.writeAsBytes(const <int>[0xFF, 0xFE, 0x80]);

      final result = await HotwordStore.loadResult();
      expect(result.ok, isFalse);
      expect(HotwordStore.lastLoadCorrupt, isTrue);
      expect(await backup.exists(), isTrue);
      await backup.delete();

      final uid = Process.runSync('id', ['-u']).stdout.toString().trim();
      if (Platform.isWindows || uid == '0') return;
      HotwordStore.debugResetForTesting();
      await file.writeAsString(jsonEncode(HotwordStore.encode([_entry('A', id: 'a')])));
      await Process.run('chmod', ['000', file.parent.path]);
      addTearDown(() async {
        await Process.run('chmod', ['755', file.parent.path]);
      });

      final eacces = await HotwordStore.loadResult();
      expect(eacces.ok, isFalse);
      expect(HotwordStore.lastLoadCorrupt, isTrue);
    });

    test('failed write rolls back cache and removes hotwords.json.tmp', () async {
      final original = [_entry('Original', id: 'orig')];
      await HotwordStore.save(original);
      await HotwordStore.debugDrainPendingWrites();
      expect(HotwordStore.currentEntries, original);

      // Replace hotwords.json with a directory so atomic rename fails.
      await file.delete();
      final blocker = Directory(file.path)..createSync();
      addTearDown(() async {
        if (await blocker.exists()) await blocker.delete(recursive: true);
      });

      await expectLater(
        HotwordStore.save([_entry('NewEntry', id: 'new')]),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        HotwordStore.currentEntries,
        original,
        reason: 'failed write must roll back in-memory cache',
      );
      expect(
        await File('${file.path}.tmp').exists(),
        isFalse,
        reason: 'failed write must clean up hotwords.json.tmp',
      );
    });

    test('load is serialized behind pending save and never overwrites newer save', () async {
      final first = [_entry('First', id: '1')];
      final second = [_entry('Second', id: '2')];
      final saveFuture = HotwordStore.save(first);
      final loadFuture = HotwordStore.load();
      final secondSaveFuture = HotwordStore.save(second);
      await Future.wait(<Future<void>>[
        saveFuture,
        loadFuture.then((_) {}),
        secondSaveFuture,
      ]);
      await HotwordStore.debugDrainPendingWrites();

      expect(HotwordStore.currentEntries, second);
      HotwordStore.debugResetForTesting();
      expect((await HotwordStore.load()).single.term, 'Second');
    });

    test('saves are serialized so the last save wins on disk', () async {
      final first = [_entry('first', id: '1')];
      final second = [_entry('second', id: '2')];
      final pendingFirst = HotwordStore.save(first);
      final pendingSecond = HotwordStore.save(second);
      expect(HotwordStore.currentEntries, second);
      await Future.wait([pendingFirst, pendingSecond]);
      await HotwordStore.debugDrainPendingWrites();

      HotwordStore.debugResetForTesting();
      final loaded = await HotwordStore.load();
      expect(loaded.single.term, 'second');
    });
  });
}
