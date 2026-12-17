// Regression test: a transient journal read failure must not destroy the
// resumable Wi-Fi export plan.
//
// `WifiExportJournalStore.load()` returns null for missing, unreadable,
// corrupt, version-mismatched or foreign-target journals, but only genuinely
// invalid content may be removed on a best-effort basis. A read failure
// (permission/IO error) must return null while leaving the journal untouched,
// and `WifiExportService.pendingBatch()` must never delete the journal when a
// read fails.

import 'dart:io';

import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

Future<void> _chmod(String path, String mode) async {
  final result = await Process.run('/bin/chmod', [mode, path]);
  if (result.exitCode != 0) {
    throw StateError('chmod $mode failed: ${result.stderr}');
  }
}

Future<void> _chmodQuiet(String path, String mode) async {
  try {
    await _chmod(path, mode);
  } catch (_) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late File journalFile;
  late Directory targetDir;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('anker_journal_read_fail_');
    targetDir = Directory(p.join(root.path, 'AnkerRecorder', 'exports'));
    journalFile = File(
      p.join(root.path, 'AnkerRecorder', WifiExportJournalStore.fileName),
    );
  });

  tearDown(() async {
    try {
      if (await journalFile.exists()) {
        await _chmod(journalFile.path, '644');
      }
    } catch (_) {}
    try {
      if (await root.exists()) await root.delete(recursive: true);
    } catch (_) {}
  });

  WifiExportJournalStore store() => WifiExportJournalStore(
    resolveFile: () async => journalFile,
    resolveTargetDir: () async => targetDir,
  );

  WifiExportPlan plan() => WifiExportPlan(
    targetDir: targetDir.path,
    items: const [WifiExportPlanItem(fileId: 1717000001, payloadBytes: 320)],
  );

  test(
    'load returns null without deleting the journal when reading fails',
    () async {
      await store().write(plan());
      expect(await journalFile.exists(), isTrue);

      await _chmod(journalFile.path, '000');
      addTearDown(() => _chmodQuiet(journalFile.path, '644'));
      expect(
        () => journalFile.readAsStringSync(),
        throwsA(isA<FileSystemException>()),
        reason: 'permission denial must make the journal unreadable',
      );

      final loaded = await store().load();
      expect(loaded, isNull);
      expect(
        await journalFile.exists(),
        isTrue,
        reason: 'a transient read failure must not destroy the journal',
      );

      await _chmodQuiet(journalFile.path, '644');
      final recovered = await store().load();
      expect(recovered, isNotNull);
      expect(recovered!.items.single.fileId, 1717000001);
      expect(recovered.items.single.payloadBytes, 320);
    },
  );

  test(
    'pendingBatch returns null without deleting the journal on read failure',
    () async {
      final journal = store();
      await journal.write(plan());
      expect(await journalFile.exists(), isTrue);

      final service = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
        journal: journal,
      );
      addTearDown(service.dispose);

      await _chmod(journalFile.path, '000');
      addTearDown(() => _chmodQuiet(journalFile.path, '644'));

      final pending = await service.pendingBatch();
      expect(pending, isNull);
      expect(
        await journalFile.exists(),
        isTrue,
        reason:
            'pendingBatch must leave the journal intact after a read failure',
      );

      await _chmodQuiet(journalFile.path, '644');
      final recovered = await service.pendingBatch();
      expect(recovered, isNotNull);
      expect(recovered!.remainingCount, 1);
      expect(recovered.items.single.fileId, 1717000001);
    },
  );
}
