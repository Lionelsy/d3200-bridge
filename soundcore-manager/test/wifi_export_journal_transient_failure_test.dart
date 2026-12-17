// A transient read failure while loading a resumable Wi-Fi export journal must
// not destroy the journal: load() reports null and leaves the file untouched.
// Only corrupt, unsupported-version or foreign-target content may be cleared.

import 'dart:io';

import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  late Directory exports;
  late File journal;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('anker_wifi_journal_transient_');
    exports = Directory(p.join(root.path, 'exports'));
    journal = File(
      p.join(root.path, 'AnkerRecorder', WifiExportJournalStore.fileName),
    );
  });

  tearDown(() async {
    try {
      if (journal.existsSync()) {
        Process.runSync('chmod', ['644', journal.path]);
      }
    } catch (_) {}
    try {
      if (await root.exists()) await root.delete(recursive: true);
    } catch (_) {}
  });

  WifiExportJournalStore normalStore() => WifiExportJournalStore(
    resolveFile: () async => journal,
    resolveTargetDir: () async => exports,
  );

  test(
    'unreadable journal returns null and keeps the resumable journal',
    () async {
      final store = normalStore();
      final plan = WifiExportPlan(
        targetDir: exports.path,
        items: const [WifiExportPlanItem(fileId: 1711000101, payloadBytes: 160)],
      );
      await store.write(plan);
      final before = await journal.readAsString();

      final chmod = Process.runSync('chmod', ['000', journal.path]);
      expect(chmod.exitCode, 0, reason: 'chmod 000 failed: ${chmod.stderr}');

      WifiExportPlan? loaded;
      try {
        loaded = await store.load();
      } finally {
        Process.runSync('chmod', ['644', journal.path]);
      }

      expect(loaded, isNull);
      final existsAfter = await journal.exists();
      expect(
        existsAfter,
        isTrue,
        reason: 'a transient read failure must not delete the journal',
      );
      if (existsAfter) {
        expect(await journal.readAsString(), before);
      }
    },
  );

  test(
    'pendingBatch returns null on unreadable journal and keeps it',
    () async {
      final store = normalStore();
      final plan = WifiExportPlan(
        targetDir: exports.path,
        items: const [WifiExportPlanItem(fileId: 1711000102, payloadBytes: 160)],
      );
      await store.write(plan);
      final before = await journal.readAsString();
      final service = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
        journal: store,
      );
      addTearDown(service.dispose);

      final chmod = Process.runSync('chmod', ['000', journal.path]);
      expect(chmod.exitCode, 0, reason: 'chmod 000 failed: ${chmod.stderr}');

      WifiExportPlan? pending;
      try {
        pending = await service.pendingBatch();
      } finally {
        Process.runSync('chmod', ['644', journal.path]);
      }

      expect(pending, isNull);
      final existsAfter = await journal.exists();
      expect(
        existsAfter,
        isTrue,
        reason: 'pendingBatch must not delete the journal when reading fails',
      );
      if (existsAfter) {
        expect(await journal.readAsString(), before);
      }
    },
  );

  test(
    'transient target directory resolution failure keeps the journal',
    () async {
      final writer = normalStore();
      final plan = WifiExportPlan(
        targetDir: exports.path,
        items: const [WifiExportPlanItem(fileId: 1711000103, payloadBytes: 160)],
      );
      await writer.write(plan);
      final before = await journal.readAsString();

      final store = WifiExportJournalStore(
        resolveFile: () async => journal,
        resolveTargetDir: () async =>
            throw const FileSystemException('transient resolution failure'),
      );

      WifiExportPlan? loaded;
      try {
        loaded = await store.load();
      } catch (_) {
        // A propagated error is acceptable as long as no plan is trusted.
      }

      expect(loaded, isNull);
      final existsAfter = await journal.exists();
      expect(
        existsAfter,
        isTrue,
        reason: 'a transient resolver failure must not delete the journal',
      );
      if (existsAfter) {
        expect(await journal.readAsString(), before);
      }
    },
  );
}
