// Adversarial persistence checks for the resumable Wi-Fi export journal.
//
// The journal file is written atomically with uniquely named temporary files;
// a write that started earlier and finishes after a newer write must never
// replace it. These cases also attack path equivalence, strict parsing,
// temporary-file cleanup around unrelated files and directories, and failure
// containment when the target parent cannot be created.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'support/app_test_root.dart';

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
            p
                .basename(file.path)
                .startsWith('${WifiExportJournalStore.fileName}.') &&
            file.path.endsWith('.tmp'),
      )
      .toList();
}

WifiExportJournalStore _store() => WifiExportJournalStore(
  resolveFile: () async => _journalFile(),
  resolveTargetDir: () async => _root.exportsDir,
);

String _rawJournal({required String targetDir, required List<Object?> items}) =>
    jsonEncode({
      'version': 1,
      'updatedAt': 'synthetic',
      'targetDir': targetDir,
      'items': items,
    });

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_journal_adv_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await _clearRoot();
  });

  test(
    'load accepts equivalent targetDir spellings and rejects siblings',
    () async {
      final validSpelling =
          '${p.join(_root.exportsDir.path, '..', 'exports')}${p.separator}';
      await _journalFile().parent.create(recursive: true);
      await _journalFile().writeAsString(
        _rawJournal(
          targetDir: validSpelling,
          items: [
            {'fileId': 1715000001, 'payloadBytes': 160},
          ],
        ),
        flush: true,
      );

      final loaded = await _store().load();
      expect(loaded, isNotNull);
      expect(p.equals(loaded!.targetDir, _root.exportsDir.path), isTrue);
      expect(loaded.items.single.fileId, 1715000001);
      expect(await _journalFile().exists(), isTrue);

      await _root.exportsDir.create(recursive: true);
      final exportFile = File(_root.exportPath(1715000001));
      final bytes = List<int>.generate(160, (i) => (i * 3) & 0xFF);
      await exportFile.writeAsBytes(bytes, flush: true);
      await _journalFile().writeAsString(
        _rawJournal(
          targetDir: '${_root.exportsDir.path}-sibling',
          items: [
            {'fileId': 1715000001, 'payloadBytes': 160},
          ],
        ),
        flush: true,
      );

      expect(await _store().load(), isNull);
      expect(await _journalFile().exists(), isFalse);
      expect(await exportFile.readAsBytes(), bytes);
    },
  );

  test('corrupt and duplicate journals clear only the journal file', () async {
    await _root.exportsDir.create(recursive: true);
    final exportFile = File(_root.exportPath(1715000002));
    final bytes = List<int>.generate(160, (i) => (i * 5) & 0xFF);
    await exportFile.writeAsBytes(bytes, flush: true);
    final keep = File(p.join(_appDir().path, 'keep.txt'));
    await keep.writeAsString('keep-me', flush: true);

    final corruptPayloads = <String>[
      _rawJournal(
        targetDir: _root.exportsDir.path,
        items: [
          {'fileId': 1715000002, 'payloadBytes': 160},
          {'fileId': 1715000002, 'payloadBytes': 320},
        ],
      ),
      jsonEncode({
        'version': '1',
        'updatedAt': 'synthetic',
        'targetDir': _root.exportsDir.path,
        'items': [
          {'fileId': 1715000002, 'payloadBytes': 160},
        ],
      }),
      _rawJournal(targetDir: _root.exportsDir.path, items: [null]),
    ];

    for (final raw in corruptPayloads) {
      await _journalFile().writeAsString(raw, flush: true);
      expect(await _store().load(), isNull, reason: raw);
      expect(await _journalFile().exists(), isFalse);
      expect(await exportFile.readAsBytes(), bytes);
      expect(await keep.readAsString(), 'keep-me');
    }
  });

  test('item parsing accepts positive non-frame committed lengths only', () {
    final oddCommit = WifiExportPlanItem.fromJson({
      'fileId': 5,
      'payloadBytes': 160,
      'committedBytes': 161,
    });
    expect(oddCommit, isNotNull);
    expect(oddCommit!.committedBytes, 161);
    expect(oddCommit.isCommitted, isFalse);

    final oversized = WifiExportPlanItem.fromJson({
      'fileId': 6,
      'payloadBytes': 160,
      'committedBytes': 320,
    });
    expect(oversized, isNotNull);
    expect(oversized!.committedBytes, 320);
    expect(oversized.isCommitted, isFalse);

    final invalid = <Object?>[
      {'fileId': true, 'payloadBytes': 160},
      {'fileId': 1, 'payloadBytes': true},
      {'fileId': 1, 'payloadBytes': 160, 'committedBytes': true},
      {'fileId': 1, 'payloadBytes': 160, 'committedBytes': 1.5},
      {'fileId': 1, 'payloadBytes': 160, 'committedBytes': double.nan},
    ];
    for (final raw in invalid) {
      expect(WifiExportPlanItem.fromJson(raw), isNull, reason: '$raw');
    }
  });

  test('write fails cleanly when its parent path is a regular file', () async {
    final blocker = File(p.join(_root.root.path, 'blocked-parent'));
    await blocker.writeAsString('not a directory', flush: true);
    final store = WifiExportJournalStore(
      resolveFile: () async =>
          File(p.join(blocker.path, WifiExportJournalStore.fileName)),
      resolveTargetDir: () async => _root.exportsDir,
    );
    final plan = WifiExportPlan(
      targetDir: _root.exportsDir.path,
      items: const [WifiExportPlanItem(fileId: 1715000003, payloadBytes: 160)],
    );

    await expectLater(store.write(plan), throwsA(isA<FileSystemException>()));
    expect(await blocker.readAsString(), 'not a directory');
    final leftovers = await _root.root
        .list(recursive: true)
        .where((entity) => entity.path.endsWith('.tmp'))
        .toList();
    expect(leftovers, isEmpty);
  });

  test(
    'load sweeps only journal temporary siblings and tolerates a directory',
    () async {
      final store = _store();
      final plan = WifiExportPlan(
        targetDir: _root.exportsDir.path,
        items: const [
          WifiExportPlanItem(fileId: 1715000004, payloadBytes: 160),
        ],
      );
      await store.write(plan);

      final stale = File('${_journalFile().path}.123.tmp');
      await stale.writeAsString('partial', flush: true);
      final unrelated = File(p.join(_appDir().path, 'other.123.tmp'));
      await unrelated.writeAsString('keep', flush: true);
      final directorySquat = Directory('${_journalFile().path}.456.tmp');
      await directorySquat.create(recursive: true);

      final loaded = await store.load();
      expect(loaded, isNotNull);
      expect(loaded!.items.single.fileId, 1715000004);
      expect(await stale.exists(), isFalse);
      expect(await unrelated.readAsString(), 'keep');
    },
  );

  test('an older delayed write cannot overwrite a newer plan', () async {
    final journal = _journalFile();
    var resolveCalls = 0;
    final gate = Completer<void>();
    final store = WifiExportJournalStore(
      resolveFile: () async {
        resolveCalls++;
        if (resolveCalls == 1) await gate.future;
        return journal;
      },
      resolveTargetDir: () async => _root.exportsDir,
    );
    final older = WifiExportPlan(
      targetDir: _root.exportsDir.path,
      items: const [WifiExportPlanItem(fileId: 1715000011, payloadBytes: 160)],
    );
    final newer = WifiExportPlan(
      targetDir: _root.exportsDir.path,
      items: const [WifiExportPlanItem(fileId: 1715000012, payloadBytes: 320)],
    );

    final first = store.write(older);
    await Future<void>.delayed(Duration.zero);
    expect(resolveCalls, 1);
    final second = store.write(newer);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    gate.complete();
    await Future.wait([first, second]).timeout(const Duration(seconds: 10));

    final loaded = await store.load();
    expect(loaded, isNotNull);
    expect(loaded!.items.map((item) => item.fileId).toList(), [1715000012]);
    expect(loaded.items.single.payloadBytes, 320);
    expect(_tmpFiles(_appDir()), isEmpty);
  });

  test(
    'a concurrent write burst keeps the last plan with no temp leftovers',
    () async {
      final store = _store();
      final bigItems = <WifiExportPlanItem>[
        for (var i = 1; i <= 40000; i++)
          WifiExportPlanItem(fileId: 1716000000 + i, payloadBytes: 160),
      ];
      final writes = <Future<void>>[
        store.write(
          WifiExportPlan(targetDir: _root.exportsDir.path, items: bigItems),
        ),
      ];
      for (var i = 0; i < 3; i++) {
        writes.add(
          store.write(
            WifiExportPlan(
              targetDir: _root.exportsDir.path,
              items: [
                WifiExportPlanItem(fileId: 1715999990 + i, payloadBytes: 160),
              ],
            ),
          ),
        );
      }
      writes.add(
        store.write(
          WifiExportPlan(
            targetDir: _root.exportsDir.path,
            items: const [
              WifiExportPlanItem(fileId: 1715999999, payloadBytes: 320),
            ],
          ),
        ),
      );

      await Future.wait(writes).timeout(const Duration(seconds: 20));
      final loaded = await _store().load();
      expect(loaded, isNotNull);
      expect(loaded!.items.single.fileId, 1715999999);
      expect(loaded.items.single.payloadBytes, 320);
      expect(_tmpFiles(_appDir()), isEmpty);
    },
  );
}
