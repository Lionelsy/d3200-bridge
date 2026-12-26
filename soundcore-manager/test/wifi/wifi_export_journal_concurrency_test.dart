// Deterministic concurrency and interleaving checks for the Wi-Fi export
// journal store.
//
// Each plan is written to a uniquely named temporary sibling and committed by
// rename. These tests drive write/write and write/clear interleavings with
// explicit gates instead of timing pressure: the most recent write must survive,
// a failed commit must not block later commits, and no temporary file may be
// left behind.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

typedef _RenameHook = Future<File> Function(File inner, String newPath);

final class _HookedJournalFile implements File {
  _HookedJournalFile(this._inner, {this.afterWrite, this.onRename});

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

final class _RenameRaceProbe {
  final Completer<void> firstRenameEntered = Completer<void>();
  final Completer<void> releaseFirstRename = Completer<void>();
  final Completer<void> secondTempWritten = Completer<void>();

  int tempFileOrdinal = 0;
  int secondRenameCalls = 0;

  File wrap(File inner) {
    final ordinal = ++tempFileOrdinal;
    if (ordinal == 1) {
      return _HookedJournalFile(
        inner,
        onRename: (file, newPath) async {
          if (!firstRenameEntered.isCompleted) firstRenameEntered.complete();
          await releaseFirstRename.future;
          return file.rename(newPath);
        },
      );
    }
    if (ordinal == 2) {
      return _HookedJournalFile(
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
    return _HookedJournalFile(inner);
  }
}

final class _TempWriteRaceProbe {
  final Completer<void> firstTempWritten = Completer<void>();
  final Completer<void> releaseFirstTempWrite = Completer<void>();

  int tempFileOrdinal = 0;
  int firstRenameCalls = 0;

  File wrap(File inner) {
    final ordinal = ++tempFileOrdinal;
    if (ordinal == 1) {
      return _HookedJournalFile(
        inner,
        afterWrite: () async {
          if (!firstTempWritten.isCompleted) firstTempWritten.complete();
          await releaseFirstTempWrite.future;
        },
        onRename: (file, newPath) {
          firstRenameCalls++;
          return file.rename(newPath);
        },
      );
    }
    return _HookedJournalFile(inner);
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('anker_wifi_journal_conc_');
  });

  tearDown(() async {
    try {
      if (await root.exists()) await root.delete(recursive: true);
    } catch (_) {}
  });

  WifiExportJournalStore storeFor(File journal, Directory targetDir) =>
      WifiExportJournalStore(
        resolveFile: () async => journal,
        resolveTargetDir: () async => targetDir,
      );

  test(
    'an older rename cannot overwrite a newer plan when a clear lands between',
    () async {
      final base = Directory(p.join(root.path, 'write_clear_write'));
      final journal = File(p.join(base.path, WifiExportJournalStore.fileName));
      final targetDir = Directory(p.join(base.path, 'exports'));
      final store = storeFor(journal, targetDir);
      final initial = WifiExportPlan(
        targetDir: targetDir.path,
        items: const [WifiExportPlanItem(fileId: 1718100001, payloadBytes: 160)],
      );
      final older = WifiExportPlan(
        targetDir: targetDir.path,
        items: const [WifiExportPlanItem(fileId: 1718100002, payloadBytes: 160)],
      );
      final newer = WifiExportPlan(
        targetDir: targetDir.path,
        items: const [WifiExportPlanItem(fileId: 1718100003, payloadBytes: 320)],
      );
      await store.write(initial);
      expect(await journal.exists(), isTrue);

      final probe = _RenameRaceProbe();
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

          final cleared = store.clear();
          pending.add(cleared);
          final clearOutcome = cleared.then<Object?>(
            (_) => null,
            onError: (Object error) => error,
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
            await clearOutcome.timeout(const Duration(seconds: 10)),
            isNull,
          );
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

      final loaded = await store.load();
      final loadedIds =
          loaded?.items.map((item) => item.fileId).toList() ?? const <int>[];
      expect(firstError, isNull);
      expect(secondSucceeded, isTrue);
      expect(
        secondRenamesBeforeRelease,
        0,
        reason:
            'the newer commit must wait for the in-flight older rename; '
            'final plan=$loadedIds',
      );
      expect(loaded, isNotNull);
      expect(loadedIds, [1718100003]);
      expect(loaded!.items.single.payloadBytes, 320);
      expect(_tmpFiles(base), isEmpty);
    },
  );

  test(
    'an older writer paused in its temporary write discards it after a newer commit',
    () async {
      final base = Directory(p.join(root.path, 'stale_temp_writer'));
      final journal = File(p.join(base.path, WifiExportJournalStore.fileName));
      final targetDir = Directory(p.join(base.path, 'exports'));
      final store = storeFor(journal, targetDir);
      final older = WifiExportPlan(
        targetDir: targetDir.path,
        items: const [WifiExportPlanItem(fileId: 1718100011, payloadBytes: 160)],
      );
      final newer = WifiExportPlan(
        targetDir: targetDir.path,
        items: const [WifiExportPlanItem(fileId: 1718100012, payloadBytes: 320)],
      );
      final probe = _TempWriteRaceProbe();
      final overrides = _TemporaryFileOverrides(journal.path, probe.wrap);
      final pending = <Future<void>>[];
      Object? firstError;
      var secondSucceeded = false;

      try {
        await IOOverrides.runWithIOOverrides(() async {
          final first = store.write(older);
          pending.add(first);
          final firstOutcome = first.then<Object?>(
            (_) => null,
            onError: (Object error) => error,
          );
          await probe.firstTempWritten.future.timeout(
            const Duration(seconds: 10),
          );
          expect(
            _tmpFiles(base),
            hasLength(1),
            reason: 'the older writer has written its temporary file',
          );

          final second = store.write(newer);
          pending.add(second);
          final secondOutcome = second.then<bool>(
            (_) => true,
            onError: (Object _) => false,
          );
          secondSucceeded = await secondOutcome.timeout(
            const Duration(seconds: 10),
          );

          probe.releaseFirstTempWrite.complete();
          firstError = await firstOutcome.timeout(const Duration(seconds: 10));
        }, overrides);
      } finally {
        if (!probe.releaseFirstTempWrite.isCompleted) {
          probe.releaseFirstTempWrite.complete();
        }
        for (final future in pending) {
          try {
            await future.timeout(const Duration(seconds: 5));
          } catch (_) {}
        }
      }

      expect(firstError, isNull);
      expect(probe.firstRenameCalls, 0);
      expect(secondSucceeded, isTrue);
      final loaded = await store.load();
      expect(loaded, isNotNull);
      expect(
        loaded!.items.map((item) => item.fileId).toList(),
        [1718100012],
      );
      expect(loaded.items.single.payloadBytes, 320);
      expect(_tmpFiles(base), isEmpty);
    },
  );

  test(
    'sequential write and clear steps leave the latest write and no temporary files',
    () async {
      final base = Directory(p.join(root.path, 'sequential'));
      final journal = File(p.join(base.path, WifiExportJournalStore.fileName));
      final targetDir = Directory(p.join(base.path, 'exports'));
      final store = storeFor(journal, targetDir);
      final firstPlan = WifiExportPlan(
        targetDir: targetDir.path,
        items: const [WifiExportPlanItem(fileId: 1718100021, payloadBytes: 160)],
      );
      final secondPlan = WifiExportPlan(
        targetDir: targetDir.path,
        items: const [WifiExportPlanItem(fileId: 1718100022, payloadBytes: 320)],
      );

      await store.write(firstPlan);
      expect((await store.load())!.items.single.fileId, 1718100021);
      expect(_tmpFiles(base), isEmpty);

      await store.clear();
      expect(await journal.exists(), isFalse);
      expect(await store.load(), isNull);

      await store.write(secondPlan);
      final loaded = await store.load();
      expect(loaded, isNotNull);
      expect(loaded!.items.single.fileId, 1718100022);
      expect(loaded.items.single.payloadBytes, 320);

      await store.clear();
      expect(await journal.exists(), isFalse);
      expect(_tmpFiles(base), isEmpty);
    },
  );

  test(
    'a stalled write cannot resurrect a journal after clear completes',
    () async {
      final base = Directory(p.join(root.path, 'clear_vs_stalled_write'));
      final journal = File(p.join(base.path, WifiExportJournalStore.fileName));
      final targetDir = Directory(p.join(base.path, 'exports'));
      final store = storeFor(journal, targetDir);
      final stale = WifiExportPlan(
        targetDir: targetDir.path,
        items: const [WifiExportPlanItem(fileId: 1718100031, payloadBytes: 160)],
      );
      await store.write(stale);
      expect(await journal.exists(), isTrue);

      final probe = _TempWriteRaceProbe();
      final overrides = _TemporaryFileOverrides(journal.path, probe.wrap);
      final pending = <Future<void>>[];

      try {
        await IOOverrides.runWithIOOverrides(() async {
          final first = store.write(stale);
          pending.add(first);
          await probe.firstTempWritten.future.timeout(
            const Duration(seconds: 10),
          );

          await store.clear();
          expect(await journal.exists(), isFalse);

          probe.releaseFirstTempWrite.complete();
          await first.timeout(const Duration(seconds: 10));
        }, overrides);
      } finally {
        if (!probe.releaseFirstTempWrite.isCompleted) {
          probe.releaseFirstTempWrite.complete();
        }
        for (final future in pending) {
          try {
            await future.timeout(const Duration(seconds: 5));
          } catch (_) {}
        }
      }

      expect(probe.firstRenameCalls, 0);
      expect(await journal.exists(), isFalse);
      expect(await store.load(), isNull);
      expect(_tmpFiles(base), isEmpty);
    },
  );

  test(
    'a clear queued during an in-flight rename deletes the journal once rename finishes',
    () async {
      final base = Directory(p.join(root.path, 'clear_vs_inflight_rename'));
      final journal = File(p.join(base.path, WifiExportJournalStore.fileName));
      final targetDir = Directory(p.join(base.path, 'exports'));
      final store = storeFor(journal, targetDir);
      final stale = WifiExportPlan(
        targetDir: targetDir.path,
        items: const [WifiExportPlanItem(fileId: 1718100032, payloadBytes: 160)],
      );

      final probe = _RenameRaceProbe();
      final overrides = _TemporaryFileOverrides(journal.path, probe.wrap);
      final pending = <Future<void>>[];

      try {
        await IOOverrides.runWithIOOverrides(() async {
          final first = store.write(stale);
          pending.add(first);
          await probe.firstRenameEntered.future.timeout(
            const Duration(seconds: 10),
          );

          final cleared = store.clear();
          pending.add(cleared);
          await pumpEventQueue();

          probe.releaseFirstRename.complete();
          await Future.wait(<Future<void>>[
            first.timeout(const Duration(seconds: 10)),
            cleared.timeout(const Duration(seconds: 10)),
          ]);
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

      expect(await journal.exists(), isFalse);
      expect(await store.load(), isNull);
      expect(_tmpFiles(base), isEmpty);
    },
  );
}
