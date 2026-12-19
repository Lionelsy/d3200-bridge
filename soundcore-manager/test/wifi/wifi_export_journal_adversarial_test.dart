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

typedef _RenameHook = Future<File> Function(File inner, String newPath);

final class _GatedJournalFile implements File {
  _GatedJournalFile(this._inner, {this.afterWrite, this.onRename});

  final File _inner;
  final FutureOr<void> Function()? afterWrite;
  final _RenameHook? onRename;

  @override
  String get path => _inner.path;

  @override
  Directory get parent => _inner.parent;

  @override
  Future<bool> exists() => _inner.exists();

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      _inner.delete(recursive: recursive);

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    final written = await _inner.writeAsString(
      contents,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
    final hook = afterWrite;
    if (hook != null) await hook();
    return written;
  }

  @override
  Future<File> rename(String newPath) {
    final hook = onRename;
    if (hook != null) return hook(_inner, newPath);
    return _inner.rename(newPath);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation);
}

final class _TemporaryFileOverrides extends IOOverrides {
  _TemporaryFileOverrides(this.journalPath, this.wrapTemp);

  final String journalPath;
  final File Function(File inner) wrapTemp;

  @override
  File createFile(String path) {
    final real = super.createFile(path);
    if (path.startsWith('$journalPath.') && path.endsWith('.tmp')) {
      return wrapTemp(real);
    }
    return real;
  }
}

final class _GatedRenameProbe {
  final Completer<void> firstRenameEntered = Completer<void>();
  final Completer<void> releaseFirstRename = Completer<void>();
  final Completer<void> secondTempWritten = Completer<void>();

  bool failFirstRename = false;
  int tempFileOrdinal = 0;
  int secondRenameCalls = 0;

  File wrap(File inner) {
    final ordinal = ++tempFileOrdinal;
    if (ordinal == 1) {
      return _GatedJournalFile(
        inner,
        onRename: (file, newPath) async {
          if (!firstRenameEntered.isCompleted) firstRenameEntered.complete();
          await releaseFirstRename.future;
          if (failFirstRename) {
            throw FileSystemException('synthetic rename failure', file.path);
          }
          return file.rename(newPath);
        },
      );
    }
    if (ordinal == 2) {
      return _GatedJournalFile(
        inner,
        afterWrite: () {
          if (!secondTempWritten.isCompleted) secondTempWritten.complete();
        },
        onRename: (file, newPath) {
          secondRenameCalls++;
          return file.rename(newPath);
        },
      );
    }
    return _GatedJournalFile(inner);
  }
}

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

  test('an older rename held open cannot overtake a newer write', () async {
    final base = Directory(p.join(_root.root.path, 'gated_rename'));
    final journal = File(p.join(base.path, WifiExportJournalStore.fileName));
    final targetDir = p.join(base.path, 'exports');
    final store = WifiExportJournalStore(
      resolveFile: () async => journal,
      resolveTargetDir: () async => Directory(targetDir),
    );
    final older = WifiExportPlan(
      targetDir: targetDir,
      items: const [WifiExportPlanItem(fileId: 1715000021, payloadBytes: 160)],
    );
    final newer = WifiExportPlan(
      targetDir: targetDir,
      items: const [WifiExportPlanItem(fileId: 1715000022, payloadBytes: 320)],
    );
    final probe = _GatedRenameProbe();
    final overrides = _TemporaryFileOverrides(journal.path, probe.wrap);
    final pending = <Future<void>>[];
    Object? firstError;
    var secondRenamesBeforeRelease = 0;

    try {
      await IOOverrides.runWithIOOverrides(() async {
        final first = store.write(older);
        pending.add(first);
        final firstOutcome = first.then<Object?>(
          (_) => null,
          onError: (Object error) => error,
        );
        await probe.firstRenameEntered.future.timeout(
          const Duration(seconds: 10),
        );

        final second = store.write(newer);
        pending.add(second);
        final secondOutcome = second.then<bool>(
          (_) => true,
          onError: (Object _) => false,
        );
        await probe.secondTempWritten.future.timeout(
          const Duration(seconds: 10),
        );
        await pumpEventQueue();
        secondRenamesBeforeRelease = probe.secondRenameCalls;

        probe.releaseFirstRename.complete();
        firstError = await firstOutcome.timeout(const Duration(seconds: 10));
        expect(
          await secondOutcome.timeout(const Duration(seconds: 10)),
          isTrue,
        );
      }, overrides);
    } finally {
      if (!probe.releaseFirstRename.isCompleted) {
        probe.releaseFirstRename.complete();
      }
      for (final future in pending) {
        try {
          await future.timeout(const Duration(seconds: 5));
        } catch (_) {}
      }
    }

    final loaded = await store.load();
    final loadedIds =
        loaded?.items.map((item) => item.fileId).toList() ?? const <int>[];
    expect(firstError, isNull);
    expect(
      secondRenamesBeforeRelease,
      0,
      reason:
          'the newer commit must wait for the in-flight older rename; '
          'final plan=$loadedIds',
    );
    expect(loaded, isNotNull);
    expect(loadedIds, [1715000022]);
    expect(loaded!.items.single.payloadBytes, 320);
    expect(_tmpFiles(base), isEmpty);
  });

  test(
    'a failed older rename releases the commit turn for the waiting newer write',
    () async {
      final base = Directory(p.join(_root.root.path, 'gated_rename_failure'));
      final journal = File(p.join(base.path, WifiExportJournalStore.fileName));
      final targetDir = p.join(base.path, 'exports');
      final store = WifiExportJournalStore(
        resolveFile: () async => journal,
        resolveTargetDir: () async => Directory(targetDir),
      );
      final older = WifiExportPlan(
        targetDir: targetDir,
        items: const [WifiExportPlanItem(fileId: 1715000023, payloadBytes: 160)],
      );
      final newer = WifiExportPlan(
        targetDir: targetDir,
        items: const [WifiExportPlanItem(fileId: 1715000024, payloadBytes: 320)],
      );
      final probe = _GatedRenameProbe()..failFirstRename = true;
      final overrides = _TemporaryFileOverrides(journal.path, probe.wrap);
      final pending = <Future<void>>[];
      Object? firstError;
      var secondSucceeded = false;
      var secondRenamesBeforeRelease = 0;

      try {
        await IOOverrides.runWithIOOverrides(() async {
          final first = store.write(older);
          pending.add(first);
          final firstOutcome = first.then<Object?>(
            (_) => null,
            onError: (Object error) => error,
          );
          await probe.firstRenameEntered.future.timeout(
            const Duration(seconds: 10),
          );

          final second = store.write(newer);
          pending.add(second);
          final secondOutcome = second.then<bool>(
            (_) => true,
            onError: (Object _) => false,
          );
          await probe.secondTempWritten.future.timeout(
            const Duration(seconds: 10),
          );
          await pumpEventQueue();
          secondRenamesBeforeRelease = probe.secondRenameCalls;

          probe.releaseFirstRename.complete();
          firstError = await firstOutcome.timeout(const Duration(seconds: 10));
          secondSucceeded = await secondOutcome.timeout(
            const Duration(seconds: 10),
          );
        }, overrides);
      } finally {
        if (!probe.releaseFirstRename.isCompleted) {
          probe.releaseFirstRename.complete();
        }
        for (final future in pending) {
          try {
            await future.timeout(const Duration(seconds: 5));
          } catch (_) {}
        }
      }

      expect(firstError, isA<FileSystemException>());
      expect(
        (firstError as FileSystemException).message,
        contains('synthetic'),
      );
      expect(
        secondRenamesBeforeRelease,
        0,
        reason: 'the newer commit must wait for the failed older rename turn',
      );
      expect(secondSucceeded, isTrue);
      final loaded = await store.load();
      expect(loaded, isNotNull);
      expect(
        loaded!.items.map((item) => item.fileId).toList(),
        [1715000024],
      );
      expect(loaded.items.single.payloadBytes, 320);
      expect(_tmpFiles(base), isEmpty);
    },
  );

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
