// Deterministic concurrency checks for the resumable Wi-Fi export journal.
//
// The journal is written atomically through a temporary sibling and rename.
// A write that reaches rename before a newer write starts must not be allowed
// to finish its rename after the newer write commits, otherwise the older plan
// overwrites the newest one. These tests gate the rename itself with a hooked
// File so the ordering is driven by events instead of timing pressure.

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
  final void Function()? afterWrite;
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
    afterWrite?.call();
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

final class _JournalIoOverrides extends IOOverrides {
  _JournalIoOverrides(this.journalPath, this._wrapTemp);

  final String journalPath;
  final _HookedJournalFile Function(File inner) _wrapTemp;

  @override
  File createFile(String path) {
    final real = super.createFile(path);
    if (path.startsWith('$journalPath.') && path.endsWith('.tmp')) {
      return _wrapTemp(real);
    }
    return real;
  }
}

final class _WriteRaceProbe {
  final Completer<void> firstRenameEntered = Completer<void>();
  final Completer<void> releaseFirstRename = Completer<void>();
  final Completer<void> secondTempWritten = Completer<void>();

  bool failFirstRename = false;
  int tempFileCount = 0;
  int secondRenameCalls = 0;

  _HookedJournalFile wrap(File inner) {
    final ordinal = ++tempFileCount;
    if (ordinal == 1) {
      return _HookedJournalFile(
        inner,
        onRename: (file, newPath) async {
          if (!firstRenameEntered.isCompleted) {
            firstRenameEntered.complete();
          }
          await releaseFirstRename.future;
          if (failFirstRename) {
            throw FileSystemException('synthetic rename failure', file.path);
          }
          return file.rename(newPath);
        },
      );
    }
    if (ordinal == 2) {
      return _HookedJournalFile(
        inner,
        afterWrite: () {
          if (!secondTempWritten.isCompleted) {
            secondTempWritten.complete();
          }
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
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('anker_wifi_journal_race_');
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
    'an older in-flight rename cannot finish after a newer write commits',
    () async {
      final base = Directory(p.join(root.path, 'rename_race'));
      final journal = File(p.join(base.path, WifiExportJournalStore.fileName));
      final targetDir = Directory(p.join(base.path, 'exports'));
      final store = storeFor(journal, targetDir);
      final older = WifiExportPlan(
        targetDir: targetDir.path,
        items: const [WifiExportPlanItem(fileId: 1718000001, payloadBytes: 160)],
      );
      final newer = WifiExportPlan(
        targetDir: targetDir.path,
        items: const [WifiExportPlanItem(fileId: 1718000002, payloadBytes: 320)],
      );
      final probe = _WriteRaceProbe();
      final overrides = _JournalIoOverrides(journal.path, probe.wrap);
      final pending = <Future<void>>[];

      try {
        await IOOverrides.runWithIOOverrides(() async {
          final first = store.write(older);
          pending.add(first);
          await probe.firstRenameEntered.future.timeout(
            const Duration(seconds: 10),
          );

          final second = store.write(newer);
          pending.add(second);
          await probe.secondTempWritten.future.timeout(
            const Duration(seconds: 10),
          );
          await Future<void>.delayed(Duration.zero);
          await Future<void>.delayed(Duration.zero);

          expect(
            probe.secondRenameCalls,
            0,
            reason:
                'the newer commit must wait for the in-flight older rename',
          );

          probe.releaseFirstRename.complete();
          await Future.wait([first, second]).timeout(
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
      expect(loaded, isNotNull);
      expect(loaded!.items.map((item) => item.fileId).toList(), [1718000002]);
      expect(loaded.items.single.payloadBytes, 320);
      expect(_tmpFiles(base), isEmpty);
    },
  );

  test(
    'a failed temporary-file rename does not block the next write and cleans up',
    () async {
      final base = Directory(p.join(root.path, 'rename_failure'));
      final journal = File(p.join(base.path, WifiExportJournalStore.fileName));
      final targetDir = Directory(p.join(base.path, 'exports'));
      final store = storeFor(journal, targetDir);
      final older = WifiExportPlan(
        targetDir: targetDir.path,
        items: const [WifiExportPlanItem(fileId: 1718000011, payloadBytes: 160)],
      );
      final newer = WifiExportPlan(
        targetDir: targetDir.path,
        items: const [WifiExportPlanItem(fileId: 1718000012, payloadBytes: 320)],
      );
      final probe = _WriteRaceProbe()..failFirstRename = true;
      final overrides = _JournalIoOverrides(journal.path, probe.wrap);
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
          await Future<void>.delayed(Duration.zero);
          await Future<void>.delayed(Duration.zero);

          expect(
            probe.secondRenameCalls,
            0,
            reason:
                'the newer commit must wait for the in-flight older rename',
          );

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
      expect(secondSucceeded, isTrue);
      final loaded = await store.load();
      expect(loaded, isNotNull);
      expect(loaded!.items.map((item) => item.fileId).toList(), [1718000012]);
      expect(loaded.items.single.payloadBytes, 320);
      expect(_tmpFiles(base), isEmpty);
    },
  );
}
