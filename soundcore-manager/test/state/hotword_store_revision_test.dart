// Revision-checked, serialized persistence for the custom hotword dictionary.
//
// These plain tests pin the store contract for the hotword dictionary: a
// monotonic revision that advances only on real committed changes, revisioned
// saves that refuse stale revisions and external disk changes without writing
// anything, a side-effect-free disk check (a save never rewrites the damaged
// file backup), deterministic decoding of files without ids or with duplicate
// ids, and one zone-safe FIFO queue shared by loads and saves. Every test runs
// against an isolated temporary root with synthetic entries; no device,
// socket or fixed port is involved.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/state/hotword_store.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';

HotwordEntry _entry(
  String term, {
  String? id,
  String note = '',
  bool enabled = true,
}) => HotwordEntry(
  id: id ?? 'id_$term',
  term: term,
  note: note,
  enabled: enabled,
);

String _compactJson(List<HotwordEntry> entries) =>
    jsonEncode(HotwordStore.encode(entries));

String _prettyJson(List<HotwordEntry> entries) =>
    const JsonEncoder.withIndent('  ').convert(HotwordStore.encode(entries));

/// Removes the dictionary and its sidecar files, then resets the in-memory
/// store so the next load starts from a clean root state.
Future<void> _resetRoot(File file) async {
  await HotwordStore.debugDrainPendingWrites();
  HotwordStore.debugResetForTesting();
  for (final path in <String>[
    file.path,
    '${file.path}.corrupt.bak',
    '${file.path}.tmp',
  ]) {
    final entity = File(path);
    if (await entity.exists()) await entity.delete();
  }
}

/// Runs [action] and returns the conflict it raised, or null on success.
Future<HotwordStoreConflictException?> _captureConflict(
  Future<int> Function() action,
) async {
  try {
    await action();
    return null;
  } on HotwordStoreConflictException catch (error) {
    return error;
  }
}

void main() {
  late AppTestRoot root;
  late File file;

  setUp(() async {
    await HotwordStore.debugDrainPendingWrites();
    HotwordStore.debugResetForTesting();
    root = await installAppTestRoot('anker_hotwords_revision_');
    file = await AppPaths.documentsFile(HotwordStore.fileName);
  });

  tearDown(() async {
    await HotwordStore.debugDrainPendingWrites();
    HotwordStore.debugResetForTesting();
    await removeAppTestRoot(root);
  });

  test(
    'revision starts at zero and resets with the root or debug reset',
    () async {
      expect(HotwordStore.revision, 0);

      final firstLoad = await HotwordStore.loadResult();
      expect(firstLoad.ok, isTrue);
      expect(firstLoad.entries, isEmpty);
      expect(firstLoad.revision, 1);
      expect(HotwordStore.revision, 1);

      HotwordStore.debugResetForTesting();
      expect(HotwordStore.revision, 0);

      final afterReset = await HotwordStore.loadResult();
      expect(afterReset.ok, isTrue);
      expect(afterReset.entries, isEmpty);
      expect(afterReset.revision, 1);
      expect(HotwordStore.revision, 1);

      // Switching the test root starts the revision over for the new root.
      final otherRoot = await installAppTestRoot('anker_hotwords_rev_other_');
      try {
        expect(HotwordStore.revision, 0);
        final otherLoad = await HotwordStore.loadResult();
        expect(otherLoad.ok, isTrue);
        expect(otherLoad.entries, isEmpty);
        expect(otherLoad.revision, 1);
        expect(HotwordStore.revision, 1);
      } finally {
        AppPaths.debugRootOverride = root.root;
        await removeAppTestRoot(otherRoot);
      }

      // Switching back to the first root starts over as well.
      expect(HotwordStore.revision, 0);
    },
  );

  test('loading identical content keeps the revision and changed content advances it', () async {
    final entries = [
      _entry('alpha', id: 'a'),
      _entry('beta', id: 'b', note: 'brand'),
    ];
    await file.writeAsString(_prettyJson(entries));
    final pretty = await HotwordStore.loadResult();
    expect(pretty.ok, isTrue);
    expect(pretty.entries, entries);
    expect(pretty.revision, 1);
    expect(HotwordStore.revision, 1);

    // Compact JSON of the same entries is identical content: no advance.
    await file.writeAsString(_compactJson(entries));
    final compact = await HotwordStore.loadResult();
    expect(compact.ok, isTrue);
    expect(compact.entries, entries);
    expect(compact.revision, 1);
    expect(HotwordStore.revision, 1);

    // Changed entries advance by one.
    final changed = [
      _entry('alpha', id: 'a'),
      _entry('gamma', id: 'c', note: 'brand'),
    ];
    await file.writeAsString(_compactJson(changed));
    final updated = await HotwordStore.loadResult();
    expect(updated.ok, isTrue);
    expect(updated.entries, changed);
    expect(updated.revision, 2);
    expect(HotwordStore.revision, 2);

    // Trusted -> corrupt is a committed state change and advances by one.
    await file.writeAsString('{broken');
    final corrupt = await HotwordStore.loadResult();
    expect(corrupt.ok, isFalse);
    expect(corrupt.entries, isEmpty);
    expect(corrupt.revision, 3);

    // Corrupt -> corrupt with the same untrusted empty state keeps it.
    await file.writeAsString('<also broken>');
    final corruptAgain = await HotwordStore.loadResult();
    expect(corruptAgain.ok, isFalse);
    expect(corruptAgain.entries, isEmpty);
    expect(corruptAgain.revision, 3);

    // Corrupt -> trusted advances by one.
    await file.writeAsString(_compactJson(entries));
    final repaired = await HotwordStore.loadResult();
    expect(repaired.ok, isTrue);
    expect(repaired.entries, entries);
    expect(repaired.revision, 4);
    expect(HotwordStore.revision, 4);
  });

  test('successful save advances the revision and a failed write leaves it unchanged', () async {
    expect(HotwordStore.revision, 0);

    final first = [_entry('first', id: '1')];
    final firstRevision = await HotwordStore.save(first);
    expect(firstRevision, 1);
    expect(HotwordStore.revision, firstRevision);
    expect(HotwordStore.currentEntries, first);

    final second = [_entry('second', id: '2')];
    final secondRevision = await HotwordStore.save(second);
    expect(secondRevision, 2);
    expect(HotwordStore.revision, secondRevision);
    expect(HotwordStore.currentEntries, second);

    // Replace the file with a directory so the atomic rename fails.
    await file.delete();
    final blocker = Directory(file.path)..createSync();
    try {
      await expectLater(
        HotwordStore.save([_entry('blocked', id: '3')]),
        throwsA(isA<FileSystemException>()),
      );
      expect(HotwordStore.revision, secondRevision);
      expect(HotwordStore.currentEntries, second);
      expect(HotwordStore.isLoaded, isTrue);
      expect(await File('${file.path}.tmp').exists(), isFalse);
    } finally {
      if (await blocker.exists()) await blocker.delete(recursive: true);
    }
  });

  test('revisioned save with stale revision refuses and rolls back', () async {
    final first = [_entry('alpha', id: 'a')];
    final second = [_entry('alpha', id: 'a'), _entry('beta', id: 'b')];
    await file.writeAsString(_compactJson(first));
    final firstLoad = await HotwordStore.loadResult();
    expect(firstLoad.revision, 1);

    await file.writeAsString(_compactJson(second));
    final secondLoad = await HotwordStore.loadResult();
    expect(secondLoad.ok, isTrue);
    expect(secondLoad.entries, second);
    expect(secondLoad.revision, 2);
    final bytesBefore = await file.readAsBytes();

    final candidate = [_entry('gamma', id: 'g')];
    final oldRevisionConflict = await _captureConflict(
      () => HotwordStore.save(candidate, expectedRevision: 1),
    );
    expect(
      oldRevisionConflict,
      isNotNull,
      reason: 'old revision must be refused',
    );
    expect(
      oldRevisionConflict!.reason,
      HotwordStoreConflictReason.staleRevision,
    );
    expect(oldRevisionConflict.toString(), contains('staleRevision'));
    expect(oldRevisionConflict.toString(), isNot(contains(root.root.path)));

    expect(await file.readAsBytes(), bytesBefore);
    expect(HotwordStore.currentEntries, second);
    expect(HotwordStore.isLoaded, isTrue);
    expect(HotwordStore.revision, 2);

    // A revision of zero is never a valid expected revision once loaded.
    final zeroConflict = await _captureConflict(
      () => HotwordStore.save(candidate, expectedRevision: 0),
    );
    expect(zeroConflict, isNotNull);
    expect(zeroConflict!.reason, HotwordStoreConflictReason.staleRevision);
    expect(await file.readAsBytes(), bytesBefore);
    expect(HotwordStore.currentEntries, second);
    expect(HotwordStore.isLoaded, isTrue);
    expect(HotwordStore.revision, 2);
  });

  test('revisioned save before any load is staleRevision', () async {
    expect(HotwordStore.revision, 0);
    expect(HotwordStore.isLoaded, isFalse);
    final candidate = [_entry('candidate', id: 'c')];

    final zeroConflict = await _captureConflict(
      () => HotwordStore.save(candidate, expectedRevision: 0),
    );
    expect(zeroConflict, isNotNull);
    expect(zeroConflict!.reason, HotwordStoreConflictReason.staleRevision);
    expect(HotwordStore.isLoaded, isFalse);
    expect(HotwordStore.currentEntries, isEmpty);
    expect(HotwordStore.revision, 0);
    expect(await file.exists(), isFalse);

    final oneConflict = await _captureConflict(
      () => HotwordStore.save(candidate, expectedRevision: 1),
    );
    expect(oneConflict, isNotNull);
    expect(oneConflict!.reason, HotwordStoreConflictReason.staleRevision);
    expect(HotwordStore.isLoaded, isFalse);
    expect(HotwordStore.currentEntries, isEmpty);
    expect(HotwordStore.revision, 0);
    expect(await file.exists(), isFalse);
    expect(await File('${file.path}.tmp').exists(), isFalse);
  });

  test('revisioned save after external change is diskChanged', () async {
    final seeded = [_entry('alpha', id: 'a')];
    final candidate = [_entry('candidate', id: 'c')];

    // External rewrite.
    await file.writeAsString(_compactJson(seeded));
    final loaded = await HotwordStore.loadResult();
    expect(loaded.ok, isTrue);
    expect(loaded.revision, 1);

    final external = [_entry('external', id: 'e')];
    final externalBytes = utf8.encode(_compactJson(external));
    await file.writeAsBytes(externalBytes);

    final rewriteConflict = await _captureConflict(
      () => HotwordStore.save(candidate, expectedRevision: 1),
    );
    expect(rewriteConflict, isNotNull);
    expect(rewriteConflict!.reason, HotwordStoreConflictReason.diskChanged);
    expect(await file.readAsBytes(), externalBytes);
    expect(HotwordStore.currentEntries, seeded);
    expect(HotwordStore.revision, 1);

    // External delete.
    await _resetRoot(file);
    await file.writeAsString(_compactJson(seeded));
    final loadedAgain = await HotwordStore.loadResult();
    expect(loadedAgain.ok, isTrue);
    expect(loadedAgain.revision, 1);
    await file.delete();

    final deleteConflict = await _captureConflict(
      () => HotwordStore.save(candidate, expectedRevision: 1),
    );
    expect(deleteConflict, isNotNull);
    expect(deleteConflict!.reason, HotwordStoreConflictReason.diskChanged);
    expect(await file.exists(), isFalse);
    expect(HotwordStore.currentEntries, seeded);
    expect(HotwordStore.revision, 1);

    // Reformatted-identical content is accepted.
    await _resetRoot(file);
    await file.writeAsString(_compactJson(seeded));
    final loadedForReformat = await HotwordStore.loadResult();
    expect(loadedForReformat.ok, isTrue);
    expect(loadedForReformat.revision, 1);
    final compactBytes = await file.readAsBytes();
    await file.writeAsString(_prettyJson(seeded));
    expect(await file.readAsBytes(), isNot(compactBytes));

    final reformatted = await HotwordStore.save([
      _entry('alpha', id: 'a'),
      _entry('omega', id: 'o'),
    ], expectedRevision: 1);
    expect(reformatted, 2);
    expect(HotwordStore.revision, 2);
    final raw = jsonDecode(await file.readAsString()) as Map;
    expect(raw['entries'], hasLength(2));
  });

  test('external damage or repair is detected', () async {
    final backup = File('${file.path}.corrupt.bak');
    final seeded = [_entry('alpha', id: 'a')];
    final candidate = [_entry('candidate', id: 'c')];

    // Trusted load, then the file is damaged externally.
    await file.writeAsString(_compactJson(seeded));
    final loaded = await HotwordStore.loadResult();
    expect(loaded.ok, isTrue);
    expect(loaded.revision, 1);
    expect(await backup.exists(), isFalse);
    await file.writeAsString('{damaged externally');

    final damageConflict = await _captureConflict(
      () => HotwordStore.save(candidate, expectedRevision: 1),
    );
    expect(damageConflict, isNotNull);
    expect(damageConflict!.reason, HotwordStoreConflictReason.diskChanged);
    expect(await file.readAsString(), '{damaged externally');
    expect(
      await backup.exists(),
      isFalse,
      reason: 'the disk check must not back up damaged data',
    );
    expect(HotwordStore.currentEntries, seeded);
    expect(HotwordStore.revision, 1);

    // Corrupt load, then the file is repaired externally.
    await _resetRoot(file);
    await file.writeAsString('{damaged on load');
    final corruptLoad = await HotwordStore.loadResult();
    expect(corruptLoad.ok, isFalse);
    expect(corruptLoad.entries, isEmpty);
    expect(corruptLoad.revision, 1);
    expect(await backup.exists(), isTrue);
    expect(await backup.readAsString(), '{damaged on load');

    final repaired = [_entry('repaired', id: 'r')];
    final repairedBytes = utf8.encode(_compactJson(repaired));
    await file.writeAsBytes(repairedBytes);

    final repairConflict = await _captureConflict(
      () => HotwordStore.save(
        [_entry('reset', id: 'z')],
        expectedRevision: corruptLoad.revision,
        allowOverwriteCorrupt: true,
      ),
    );
    expect(repairConflict, isNotNull);
    expect(repairConflict!.reason, HotwordStoreConflictReason.diskChanged);
    expect(await file.readAsBytes(), repairedBytes);
    expect(HotwordStore.currentEntries, isEmpty);
    expect(HotwordStore.lastLoadCorrupt, isTrue);
    expect(HotwordStore.revision, corruptLoad.revision);

    final reloaded = await HotwordStore.loadResult();
    expect(reloaded.ok, isTrue);
    expect(reloaded.entries, repaired);
    expect(reloaded.revision, corruptLoad.revision + 1);
  });

  test('disk check never rewrites the corrupt backup', () async {
    final backup = File('${file.path}.corrupt.bak');
    await file.writeAsString('{corrupt1');
    final corruptLoad = await HotwordStore.loadResult();
    expect(corruptLoad.ok, isFalse);
    expect(corruptLoad.revision, 1);
    expect(await backup.readAsString(), '{corrupt1');

    // The file changes again (still damaged) before the explicit overwrite.
    await file.writeAsString('{corrupt2');

    final entries = [_entry('recovered', id: 'r')];
    final saved = await HotwordStore.save(
      entries,
      expectedRevision: corruptLoad.revision,
      allowOverwriteCorrupt: true,
    );
    expect(saved, corruptLoad.revision + 1);
    expect(HotwordStore.revision, saved);
    expect(HotwordStore.currentEntries, entries);
    expect(HotwordStore.isLoaded, isTrue);
    expect(HotwordStore.lastLoadCorrupt, isFalse);
    expect(await backup.readAsString(), '{corrupt1');
    final raw = jsonDecode(await file.readAsString()) as Map;
    expect(raw['entries'], hasLength(1));
  });

  test(
    'corrupt state refuses a revisioned save without explicit permission',
    () async {
      await file.writeAsString('{damaged state');
      final load = await HotwordStore.loadResult();
      expect(load.ok, isFalse);
      expect(load.revision, 1);
      expect(HotwordStore.lastLoadCorrupt, isTrue);
      final bytesBefore = await file.readAsBytes();

      final pending = HotwordStore.save([
        _entry('candidate', id: 'c'),
      ], expectedRevision: load.revision);
      final refusal = expectLater(pending, throwsA(isA<FileSystemException>()));
      // The corrupt guard fires synchronously before the optimistic snapshot.
      expect(HotwordStore.currentEntries, isEmpty);
      expect(HotwordStore.lastLoadCorrupt, isTrue);
      await refusal;

      expect(HotwordStore.revision, load.revision);
      expect(HotwordStore.currentEntries, isEmpty);
      expect(HotwordStore.lastLoadCorrupt, isTrue);
      expect(await file.readAsBytes(), bytesBefore);
    },
  );

  test('id-less and duplicate-id files round-trip', () async {
    final rawJson = <String, Object?>{
      'version': 1,
      'entries': <Object?>[
        <String, Object?>{'term': 'first'},
        <String, Object?>{'id': 'dup', 'term': 'dup-one'},
        <String, Object?>{'id': 'dup', 'term': 'dup-two'},
        <String, Object?>{'id': '  ', 'term': 'blank-id'},
        'not a map',
        <String, Object?>{'term': 'after-skip'},
        <String, Object?>{'id': 'dup', 'term': 'dup-three'},
        <String, Object?>{'id': 'kept', 'term': 'kept'},
      ],
    };

    final firstDecode = HotwordStore.decode(rawJson);
    final secondDecode = HotwordStore.decode(rawJson);
    expect(firstDecode, secondDecode);
    expect(firstDecode, hasLength(7));
    for (final entry in firstDecode) {
      expect(entry.id, isNotEmpty);
    }
    expect(
      firstDecode.map((entry) => entry.id).toSet(),
      hasLength(firstDecode.length),
    );
    expect(
      firstDecode.firstWhere((entry) => entry.term == 'dup-one').id,
      'dup',
    );
    expect(firstDecode.firstWhere((entry) => entry.term == 'kept').id, 'kept');

    final fallback = HotwordEntry.tryDecode(<String, Object?>{
      'term': 'no-id',
    }, fallbackId: 'fb_0');
    expect(fallback, isNotNull);
    expect(fallback!.id, 'fb_0');

    final blankRawId = HotwordEntry.tryDecode(<String, Object?>{
      'id': '   ',
      'term': 'blank-id',
    }, fallbackId: 'fb_1');
    expect(blankRawId, isNotNull);
    expect(blankRawId!.id, 'fb_1');

    final explicitId = HotwordEntry.tryDecode(<String, Object?>{
      'id': 'raw-id',
      'term': 'explicit',
    }, fallbackId: 'fb_2');
    expect(explicitId, isNotNull);
    expect(explicitId!.id, 'raw-id');

    final emptyFallback = HotwordEntry.tryDecode(<String, Object?>{
      'term': 'no-id',
    }, fallbackId: '');
    expect(emptyFallback, isNotNull);
    expect(emptyFallback!.id, isNotEmpty);

    final withoutFallback = HotwordEntry.tryDecode(<String, Object?>{
      'term': 'no-id',
    });
    expect(withoutFallback, isNotNull);
    expect(withoutFallback!.id, isNotEmpty);

    await file.writeAsString(jsonEncode(rawJson));
    final load = await HotwordStore.loadResult();
    expect(load.ok, isTrue);
    expect(load.entries, firstDecode);
    expect(load.revision, 1);

    // A second load of the same file keeps the revision.
    final reload = await HotwordStore.loadResult();
    expect(reload.ok, isTrue);
    expect(reload.entries, firstDecode);
    expect(reload.revision, 1);
    expect(HotwordStore.revision, 1);

    // A revisioned save then reload works.
    final updated = [...load.entries, _entry('added', id: 'added')];
    final saved = await HotwordStore.save(
      updated,
      expectedRevision: load.revision,
    );
    expect(saved, 2);
    expect(HotwordStore.revision, 2);
    expect(HotwordStore.currentEntries, updated);

    final afterSave = await HotwordStore.loadResult();
    expect(afterSave.ok, isTrue);
    expect(afterSave.entries, updated);
    expect(afterSave.revision, 2);

    HotwordStore.debugResetForTesting();
    final reloaded = await HotwordStore.load();
    expect(reloaded, updated);
  });

  test(
    'untrimmed legacy save followed by a revisioned save is not diskChanged',
    () async {
      final padded = <HotwordEntry>[
        const HotwordEntry(id: 'p', term: '  Padded  ', note: '  note  '),
      ];
      final legacyRevision = await HotwordStore.save(padded);
      expect(legacyRevision, 1);
      expect(HotwordStore.revision, 1);
      expect(HotwordStore.currentEntries.single.term, '  Padded  ');

      final updated = <HotwordEntry>[
        const HotwordEntry(id: 'p', term: '  Padded  ', note: '  note  '),
        _entry('next', id: 'n'),
      ];
      final saved = await HotwordStore.save(
        updated,
        expectedRevision: legacyRevision,
      );
      expect(saved, 2);
      expect(HotwordStore.revision, 2);
      expect(HotwordStore.currentEntries, updated);

      final reloaded = await HotwordStore.loadResult();
      expect(reloaded.ok, isTrue);
      expect(reloaded.revision, 2);
      expect(reloaded.entries.map((entry) => entry.term), ['Padded', 'next']);
    },
  );

  test('drain waits for pending loads', () async {
    expect(HotwordStore.isLoaded, isFalse);
    final pending = HotwordStore.loadResult();
    await HotwordStore.debugDrainPendingWrites();
    expect(HotwordStore.isLoaded, isTrue);
    expect(HotwordStore.revision, 1);

    final result = await pending;
    expect(result.ok, isTrue);
    expect(result.entries, isEmpty);
    expect(result.revision, 1);
  });

  test('load called during pending save returns the saved entries', () async {
    final entries = [_entry('saved', id: 's1'), _entry('second', id: 's2')];
    final saveFuture = HotwordStore.save(entries);
    final loadFuture = HotwordStore.loadResult();
    final savedRevision = await saveFuture;
    final result = await loadFuture;
    await HotwordStore.debugDrainPendingWrites();

    expect(savedRevision, 1);
    expect(result.ok, isTrue);
    expect(result.entries, entries);
    expect(result.revision, savedRevision);
    expect(HotwordStore.currentEntries, entries);
    expect(HotwordStore.revision, savedRevision);
  });

  test('save/load/save leaves currentEntries and disk at second and the superseded load returns second', () async {
    final first = [_entry('First', id: '1')];
    final second = [_entry('Second', id: '2')];
    final saveFirst = HotwordStore.save(first);
    final loadFuture = HotwordStore.loadResult();
    final saveSecond = HotwordStore.save(second);
    expect(HotwordStore.currentEntries, second);

    final firstRevision = await saveFirst;
    final result = await loadFuture;
    final secondRevision = await saveSecond;
    await HotwordStore.debugDrainPendingWrites();

    expect(firstRevision, 1);
    expect(result.entries, second);
    expect(result.ok, isTrue);
    expect(result.revision, 1);
    expect(secondRevision, 2);
    expect(HotwordStore.currentEntries, second);
    expect(HotwordStore.revision, secondRevision);
    expect(HotwordStore.revision, result.revision + 1);

    HotwordStore.debugResetForTesting();
    final reloaded = await HotwordStore.load();
    expect(reloaded, second);
  });

  test(
    'legacy save still replaces unconditionally and never conflicts',
    () async {
      expect(HotwordStore.revision, 0);
      expect(HotwordStore.isLoaded, isFalse);

      // Fresh root: no committed load and no revision.
      final first = [_entry('first', id: '1')];
      final firstRevision = await HotwordStore.save(first);
      expect(firstRevision, 1);
      expect(HotwordStore.revision, 1);
      expect(HotwordStore.currentEntries, first);

      // An external rewrite is ignored: no disk check, no conflict.
      final external = [_entry('external', id: 'e')];
      await file.writeAsString(_compactJson(external));
      final second = [_entry('second', id: '2')];
      final secondRevision = await HotwordStore.save(second);
      expect(secondRevision, 2);
      expect(HotwordStore.revision, 2);
      expect(HotwordStore.currentEntries, second);
      final raw = jsonDecode(await file.readAsString()) as Map;
      expect((raw['entries'] as List).single, containsPair('term', 'second'));

      // Corrupt file: refused without permission, replaced with permission.
      await file.writeAsString('{corrupt legacy');
      final corruptLoad = await HotwordStore.loadResult();
      expect(corruptLoad.ok, isFalse);
      expect(corruptLoad.revision, 3);
      final beforeRefusal = corruptLoad.revision;

      await expectLater(
        HotwordStore.save([_entry('nope', id: 'n')]),
        throwsA(isA<FileSystemException>()),
      );
      expect(HotwordStore.revision, beforeRefusal);
      expect(await file.readAsString(), '{corrupt legacy');

      final recovered = [_entry('recovered', id: 'r')];
      final recoveredRevision = await HotwordStore.save(
        recovered,
        allowOverwriteCorrupt: true,
      );
      expect(recoveredRevision, beforeRefusal + 1);
      expect(HotwordStore.revision, recoveredRevision);
      expect(HotwordStore.currentEntries, recovered);
      expect(HotwordStore.lastLoadCorrupt, isFalse);
      final recoveredRaw = jsonDecode(await file.readAsString()) as Map;
      expect(
        (recoveredRaw['entries'] as List).single,
        containsPair('term', 'recovered'),
      );
    },
  );
}
