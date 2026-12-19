// Persistence contract for the resumable Wi-Fi batch export journal.
//
// The journal is a small local file under the app documents directory. It
// records the target directory and per-file committed byte counts so an
// interrupted batch can skip completed files without ever trusting a stale
// or malformed entry.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _root;

Directory _appDir() => Directory(p.join(_root.root.path, AppPaths.appDirName));

File _journalFile() =>
    File(p.join(_appDir().path, WifiExportJournalStore.fileName));

Future<void> _clearRoot() async {
  if (!await _root.root.exists()) return;
  await for (final entity in _root.root.list(followLinks: false)) {
    await entity.delete(recursive: true);
  }
}

List<File> _tmpFiles(Directory dir) {
  if (!dir.existsSync()) return const [];
  return dir
      .listSync(followLinks: false)
      .whereType<File>()
      .where(
        (file) =>
            p.basename(file.path).startsWith(
              '${WifiExportJournalStore.fileName}.',
            ) &&
            file.path.endsWith('.tmp'),
      )
      .toList();
}

Set<String> _allKeys(Object? value) {
  final keys = <String>{};
  void visit(Object? node) {
    if (node is Map) {
      for (final entry in node.entries) {
        keys.add('${entry.key}');
        visit(entry.value);
      }
    } else if (node is List) {
      for (final child in node) {
        visit(child);
      }
    }
  }

  visit(value);
  return keys;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_journal_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await _clearRoot();
  });

  test('default store constants and verifier-free load do not create dirs',
      () async {
    expect(WifiExportJournalStore.schemaVersion, 1);
    expect(WifiExportJournalStore.fileName, 'wifi_export_journal.json');

    final store = WifiExportJournalStore();
    expect(await _appDir().exists(), isFalse);
    expect(await _root.exportsDir.exists(), isFalse);

    final missing = await store.load();
    expect(missing, isNull);
    expect(
      await _appDir().exists(),
      isFalse,
      reason: 'load must not create the app directory',
    );
    expect(await _root.exportsDir.exists(), isFalse);

    final targetDir = (await AppPaths.exportsDirectory()).path;
    expect(targetDir, _root.exportsDir.path);
    final plan = WifiExportPlan(
      targetDir: targetDir,
      items: const [WifiExportPlanItem(fileId: 1711000001, payloadBytes: 320)],
    );
    await store.write(plan);

    final journal = _journalFile();
    expect(await journal.exists(), isTrue);
    expect(
      journal.path,
      p.join(
        _root.root.path,
        AppPaths.appDirName,
        WifiExportJournalStore.fileName,
      ),
    );
    expect(
      await _root.exportsDir.exists(),
      isFalse,
      reason: 'writing the journal creates only its own parent directory',
    );

    final loaded = await store.load();
    expect(loaded, isNotNull);
    expect(loaded!.targetDir, targetDir);
    expect(loaded.items.single.fileId, 1711000001);
    expect(loaded.items.single.payloadBytes, 320);
  });

  test('default targetDir mismatch clears the journal without touching exports',
      () async {
    await _root.exportsDir.create(recursive: true);
    final exportFile = File(_root.exportPath(1711000002));
    final exportBytes = List<int>.generate(160, (i) => i + 1);
    await exportFile.writeAsBytes(exportBytes, flush: true);

    final otherTarget = p.join(_root.root.path, 'different-target');
    final foreignStore = WifiExportJournalStore(
      resolveFile: () async => _journalFile(),
      resolveTargetDir: () async => Directory(otherTarget),
    );
    await foreignStore.write(
      WifiExportPlan(
        targetDir: otherTarget,
        items: const [
          WifiExportPlanItem(fileId: 1711000002, payloadBytes: 160),
        ],
      ),
    );
    expect(await _journalFile().exists(), isTrue);

    expect(await WifiExportJournalStore().load(), isNull);
    expect(await _journalFile().exists(), isFalse);
    expect(await exportFile.exists(), isTrue);
    expect(await exportFile.readAsBytes(), exportBytes);
  });

  test('write then load round-trips plan order and commit state', () async {
    final base = Directory(p.join(_root.root.path, 'roundtrip'));
    final journal = File(p.join(base.path, WifiExportJournalStore.fileName));
    final targetDir = p.join(base.path, 'exports');
    final store = WifiExportJournalStore(
      resolveFile: () async => journal,
      resolveTargetDir: () async => Directory(targetDir),
    );
    final plan = WifiExportPlan(
      targetDir: targetDir,
      items: [
        const WifiExportPlanItem(
          fileId: 1711000011,
          payloadBytes: 160,
          committedBytes: 160,
        ),
        const WifiExportPlanItem(fileId: 1711000012, payloadBytes: 320),
        const WifiExportPlanItem(
          fileId: 1711000013,
          payloadBytes: 160,
          committedBytes: 320,
        ),
      ],
    );

    expect(plan.totalFiles, 3);
    expect(plan.committedCount, 1);
    expect(plan.remainingCount, 2);
    expect(plan.remainingItems.map((i) => i.fileId), [1711000012, 1711000013]);
    expect(plan.committedPaths, [p.join(targetDir, '1711000011.opus')]);
    expect(plan.pathFor(1711000012), p.join(targetDir, '1711000012.opus'));

    await store.write(plan);
    final loaded = await store.load();
    expect(loaded, isNotNull);
    expect(loaded!.targetDir, targetDir);
    expect(
      loaded.items.map((i) => i.fileId).toList(),
      [1711000011, 1711000012, 1711000013],
    );
    expect(loaded.items[0].payloadBytes, 160);
    expect(loaded.items[0].committedBytes, 160);
    expect(loaded.items[0].isCommitted, isTrue);
    expect(loaded.items[1].committedBytes, isNull);
    expect(loaded.items[1].isCommitted, isFalse);
    expect(loaded.items[2].payloadBytes, 160);
    expect(loaded.items[2].committedBytes, 320);
    expect(loaded.items[2].isCommitted, isFalse);
    expect(loaded.committedPaths, plan.committedPaths);
    expect(
      loaded.remainingItems.map((i) => i.fileId).toList(),
      [1711000012, 1711000013],
    );
    expect(loaded.totalFiles, 3);
    expect(loaded.committedCount, 1);
    expect(loaded.remainingCount, 2);
    expect(_tmpFiles(base), isEmpty);
  });

  test('plan item is committed only at the exact manifest length', () {
    const item = WifiExportPlanItem(fileId: 9, payloadBytes: 320);
    expect(item.isCommitted, isFalse);
    expect(item.committed(160).isCommitted, isFalse);
    expect(item.committed(480).isCommitted, isFalse);
    expect(item.committed(320).isCommitted, isTrue);
    expect(item.committedBytes, isNull);

    final done = item.committed(320);
    expect(done.committedBytes, 320);
    expect(done.fileId, 9);
    expect(done.payloadBytes, 320);

    final entry = item.entry;
    expect(entry, isA<OfflineFileEntry>());
    expect(entry.fileId, 9);
    expect(
      entry.sizeBytes,
      320 ~/ OfflineFileEntry.payloadBytesPerFrame *
          OfflineFileEntry.listUnitsPerFrame,
    );
    expect(entry.payloadBytes, 320);

    expect(item.toJson(), {'fileId': 9, 'payloadBytes': 320});
    expect(done.toJson(), {
      'fileId': 9,
      'payloadBytes': 320,
      'committedBytes': 320,
    });
  });

  test('plan withCommitted updates one item and keeps its order', () {
    final plan = WifiExportPlan(
      targetDir: 'synthetic-target',
      items: const [
        WifiExportPlanItem(fileId: 1, payloadBytes: 160, committedBytes: 160),
        WifiExportPlanItem(fileId: 2, payloadBytes: 320),
        WifiExportPlanItem(fileId: 3, payloadBytes: 160),
      ],
    );

    final updated = plan.withCommitted(2, 320);
    expect(updated.items.map((i) => i.fileId).toList(), [1, 2, 3]);
    expect(updated.items[1].committedBytes, 320);
    expect(updated.items[1].isCommitted, isTrue);
    expect(updated.items[0].isCommitted, isTrue);
    expect(updated.items[2].isCommitted, isFalse);
    expect(
      updated.committedPaths,
      [
        p.join('synthetic-target', '1.opus'),
        p.join('synthetic-target', '2.opus'),
      ],
    );
    expect(plan.items[1].committedBytes, isNull);
    expect(plan.committedCount, 1);
  });

  test('plan item fromJson rejects malformed entries', () {
    final valid = WifiExportPlanItem.fromJson({
      'fileId': 1,
      'payloadBytes': 160,
    });
    expect(valid, isNotNull);
    expect(valid!.isCommitted, isFalse);
    final committed = WifiExportPlanItem.fromJson({
      'fileId': 1,
      'payloadBytes': 160,
      'committedBytes': 160,
    });
    expect(committed, isNotNull);
    expect(committed!.isCommitted, isTrue);
    final oversized = WifiExportPlanItem.fromJson({
      'fileId': 1,
      'payloadBytes': 160,
      'committedBytes': 320,
    });
    expect(oversized, isNotNull);
    expect(oversized!.isCommitted, isFalse);

    final invalid = <Object?>[
      null,
      42,
      'x',
      <Object?>[],
      <String, Object?>{},
      {'payloadBytes': 160},
      {'fileId': 0, 'payloadBytes': 160},
      {'fileId': -1, 'payloadBytes': 160},
      {'fileId': 1.5, 'payloadBytes': 160},
      {'fileId': '1', 'payloadBytes': 160},
      {'fileId': 1},
      {'fileId': 1, 'payloadBytes': 0},
      {'fileId': 1, 'payloadBytes': -160},
      {'fileId': 1, 'payloadBytes': 161},
      {'fileId': 1, 'payloadBytes': '160'},
      {'fileId': 1, 'payloadBytes': 160.0},
      {'fileId': 1, 'payloadBytes': 160, 'committedBytes': 0},
      {'fileId': 1, 'payloadBytes': 160, 'committedBytes': -1},
      {'fileId': 1, 'payloadBytes': 160, 'committedBytes': '160'},
      {'fileId': 1, 'payloadBytes': 160, 'committedBytes': 160.0},
    ];
    for (final raw in invalid) {
      expect(WifiExportPlanItem.fromJson(raw), isNull, reason: 'raw=$raw');
    }
  });

  test('corrupt, unknown-version and invalid journals load as null and clear',
      () async {
    final target = _root.exportsDir.path;
    final item = {'fileId': 1711000020, 'payloadBytes': 160};
    final cases = <String, String>{
      'truncated':
          '{"version":1,"updatedAt":"now","targetDir":${jsonEncode(target)},'
              '"items":[$item',
      'non-map root': '[]',
      'missing version': jsonEncode({
        'updatedAt': 'now',
        'targetDir': target,
        'items': [item],
      }),
      'unknown version': jsonEncode({
        'version': 2,
        'updatedAt': 'now',
        'targetDir': target,
        'items': [item],
      }),
      'missing targetDir': jsonEncode({
        'version': 1,
        'updatedAt': 'now',
        'items': [item],
      }),
      'non-string targetDir': jsonEncode({
        'version': 1,
        'updatedAt': 'now',
        'targetDir': 42,
        'items': [item],
      }),
      'missing items': jsonEncode({
        'version': 1,
        'updatedAt': 'now',
        'targetDir': target,
      }),
      'non-list items': jsonEncode({
        'version': 1,
        'updatedAt': 'now',
        'targetDir': target,
        'items': {'a': 1},
      }),
      'zero payloadBytes': jsonEncode({
        'version': 1,
        'updatedAt': 'now',
        'targetDir': target,
        'items': [
          {'fileId': 1, 'payloadBytes': 0},
        ],
      }),
      'non-multiple payloadBytes': jsonEncode({
        'version': 1,
        'updatedAt': 'now',
        'targetDir': target,
        'items': [
          {'fileId': 1, 'payloadBytes': 161},
        ],
      }),
      'zero fileId': jsonEncode({
        'version': 1,
        'updatedAt': 'now',
        'targetDir': target,
        'items': [
          {'fileId': 0, 'payloadBytes': 160},
        ],
      }),
      'non-int fileId': jsonEncode({
        'version': 1,
        'updatedAt': 'now',
        'targetDir': target,
        'items': [
          {'fileId': '1', 'payloadBytes': 160},
        ],
      }),
      'invalid committedBytes': jsonEncode({
        'version': 1,
        'updatedAt': 'now',
        'targetDir': target,
        'items': [
          {'fileId': 1, 'payloadBytes': 160, 'committedBytes': 0},
        ],
      }),
      'duplicate fileId': jsonEncode({
        'version': 1,
        'updatedAt': 'now',
        'targetDir': target,
        'items': [item, item],
      }),
    };

    for (final entry in cases.entries) {
      await _journalFile().parent.create(recursive: true);
      await _journalFile().writeAsString(entry.value, flush: true);
      expect(
        await WifiExportJournalStore().load(),
        isNull,
        reason: entry.key,
      );
      expect(
        await _journalFile().exists(),
        isFalse,
        reason: '${entry.key}: corrupt journal is removed',
      );
    }
  });

  test('invalid UTF-8 bytes in a real journal file are cleared as corrupt',
      () async {
    await _root.exportsDir.create(recursive: true);
    final exportFile = File(_root.exportPath(1711000025));
    final exportBytes = List<int>.generate(160, (i) => (i * 7) & 0xFF);
    await exportFile.writeAsBytes(exportBytes, flush: true);
    final keep = File(p.join(_appDir().path, 'keep-utf8.txt'));
    await keep.writeAsString('keep-me', flush: true);

    final header = utf8.encode(
      '{"version":1,"updatedAt":"synthetic","targetDir":'
      '${jsonEncode(_root.exportsDir.path)},"items":[',
    );
    final payloads = <String, List<int>>{
      'invalid byte sequence in content': <int>[
        ...header,
        ...List<int>.filled(8, 0xFF),
        0xFE,
        ...utf8.encode(']}'),
      ],
      'truncated multi-byte sequence': <int>[
        ...header,
        ...utf8.encode('{"fileId":1711000025,"payloadBytes":160}'),
        ...utf8.encode(']}'),
        0xC3,
      ],
    };

    for (final entry in payloads.entries) {
      await _journalFile().parent.create(recursive: true);
      await _journalFile().writeAsBytes(entry.value, flush: true);
      expect(
        await WifiExportJournalStore().load(),
        isNull,
        reason: entry.key,
      );
      expect(
        await _journalFile().exists(),
        isFalse,
        reason:
            '${entry.key}: invalid UTF-8 is corrupt content and is removed',
      );
      expect(await exportFile.readAsBytes(), exportBytes);
      expect(await keep.readAsString(), 'keep-me');
    }
  });

  test('an empty item list is a valid empty plan', () async {
    await _journalFile().parent.create(recursive: true);
    await _journalFile().writeAsString(
      jsonEncode({
        'version': 1,
        'updatedAt': 'now',
        'targetDir': _root.exportsDir.path,
        'items': <Object?>[],
      }),
      flush: true,
    );
    final loaded = await WifiExportJournalStore().load();
    expect(loaded, isNotNull);
    expect(loaded!.items, isEmpty);
    expect(loaded.totalFiles, 0);
    expect(loaded.committedCount, 0);
    expect(loaded.remainingCount, 0);
    expect(loaded.remainingItems, isEmpty);
    expect(loaded.committedPaths, isEmpty);
    expect(await _journalFile().exists(), isTrue);
  });

  test('write leaves no temporary files on success or failure', () async {
    final base = Directory(p.join(_root.root.path, 'tmp_cleanup'));
    final journal = File(p.join(base.path, WifiExportJournalStore.fileName));
    final targetDir = p.join(base.path, 'exports');
    final store = WifiExportJournalStore(
      resolveFile: () async => journal,
      resolveTargetDir: () async => Directory(targetDir),
    );
    final plan = WifiExportPlan(
      targetDir: targetDir,
      items: const [
        WifiExportPlanItem(fileId: 1711000030, payloadBytes: 160),
      ],
    );

    await store.write(plan);
    expect(await journal.exists(), isTrue);
    expect(_tmpFiles(base), isEmpty);

    await journal.delete();
    await Directory(journal.path).create(recursive: true);
    await expectLater(store.write(plan), throwsA(anything));
    expect(await Directory(journal.path).exists(), isTrue);
    expect(
      _tmpFiles(base),
      isEmpty,
      reason: 'a failed write removes its own temporary file',
    );

    await Directory(journal.path).delete();
    await store.write(plan);
    final stale = File('${journal.path}.99.tmp');
    await stale.writeAsString('partial', flush: true);
    final loaded = await store.load();
    expect(loaded, isNotNull);
    expect(
      await stale.exists(),
      isFalse,
      reason: 'load sweeps leftover temporary siblings',
    );
  });

  test('clear removes an existing journal and tolerates a missing one',
      () async {
    final base = Directory(p.join(_root.root.path, 'clear'));
    final journal = File(p.join(base.path, WifiExportJournalStore.fileName));
    final targetDir = p.join(base.path, 'exports');
    final store = WifiExportJournalStore(
      resolveFile: () async => journal,
      resolveTargetDir: () async => Directory(targetDir),
    );

    await store.clear();
    await store.write(
      WifiExportPlan(
        targetDir: targetDir,
        items: const [
          WifiExportPlanItem(fileId: 1711000040, payloadBytes: 160),
        ],
      ),
    );
    expect(await journal.exists(), isTrue);
    await store.clear();
    expect(await journal.exists(), isFalse);
    await store.clear();
  });

  test('journal JSON contains only plan fields and no credentials or endpoints',
      () async {
    final base = Directory(p.join(_root.root.path, 'schema'));
    final journal = File(p.join(base.path, WifiExportJournalStore.fileName));
    final targetDir = p.join(base.path, 'exports');
    final store = WifiExportJournalStore(
      resolveFile: () async => journal,
      resolveTargetDir: () async => Directory(targetDir),
    );
    await store.write(
      WifiExportPlan(
        targetDir: targetDir,
        items: const [
          WifiExportPlanItem(
            fileId: 1711000050,
            payloadBytes: 320,
            committedBytes: 320,
          ),
        ],
      ),
    );

    final decoded = jsonDecode(await journal.readAsString()) as Map;
    expect(
      decoded.keys.toSet(),
      {'version', 'updatedAt', 'targetDir', 'items'},
    );
    expect(decoded['version'], WifiExportJournalStore.schemaVersion);
    expect(decoded['updatedAt'], isNotNull);
    expect(decoded['targetDir'], targetDir);
    final items = decoded['items'] as List;
    expect(items, hasLength(1));
    final item = items.single as Map;
    expect(
      item.keys.toSet(),
      {'fileId', 'payloadBytes', 'committedBytes'},
    );
    final allKeys = _allKeys(decoded);
    for (final forbidden in ['ssid', 'password', 'ip', 'port']) {
      expect(allKeys, isNot(contains(forbidden)));
    }
  });
}
