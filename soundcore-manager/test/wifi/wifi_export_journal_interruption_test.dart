// Journal interruption, corruption and resume checks for Wi-Fi export.
//
// A corrupt journal (including real invalid UTF-8 bytes) is content damage and
// is cleared. A transient read failure or an unresolvable path leaves the
// journal untouched for a later retry. Interrupted writes, stale `.part`
// leftovers and concurrent cancel/discard are pinned so a resumed export
// neither merges old bytes nor resurrects a discarded plan.
//
// The loopback device binds 127.0.0.1 on port 0; every file lives under a
// unique temporary test root.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/wifi/wifi_export_error.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/wifi_export_loopback_harness.dart';

late AppTestRoot _root;
HttpOverrides? _previousHttpOverrides;

Directory _appDir() => Directory(p.join(_root.root.path, 'AnkerRecorder'));

File _journalFile() =>
    File(p.join(_appDir().path, WifiExportJournalStore.fileName));

Future<void> _clearRoot() async {
  if (!await _root.root.exists()) return;
  await for (final entity in _root.root.list(followLinks: false)) {
    await entity.delete(recursive: true);
  }
}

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

class _GateJournalStore extends WifiExportJournalStore {
  _GateJournalStore({required this.gateWriteCall});

  final int gateWriteCall;
  final Completer<void> writeEntered = Completer<void>();
  final Completer<void> writeRelease = Completer<void>();
  int writeCalls = 0;
  int clearCalls = 0;

  @override
  Future<void> write(WifiExportPlan plan) async {
    final call = ++writeCalls;
    if (call == gateWriteCall) {
      if (!writeEntered.isCompleted) writeEntered.complete();
      await writeRelease.future;
    }
    await super.write(plan);
  }

  @override
  Future<void> clear() async {
    clearCalls++;
    await super.clear();
  }
}

class _CountingJournalStore extends WifiExportJournalStore {
  int loadCalls = 0;

  @override
  Future<WifiExportPlan?> load() {
    loadCalls++;
    return super.load();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_journal_interrupt_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    _previousHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    await _clearRoot();
  });

  tearDown(() async {
    HttpOverrides.global = _previousHttpOverrides;
  });

  test('real invalid UTF-8 journal bytes are treated as corrupt and cleared',
      () async {
    await _root.exportsDir.create(recursive: true);
    final exportFile = File(_root.exportPath(1718001101));
    final exportBytes = List<int>.generate(160, (i) => (i * 5) & 0xFF);
    await exportFile.writeAsBytes(exportBytes, flush: true);
    final keep = File(p.join(_appDir().path, 'keep.txt'));
    await keep.writeAsString('keep-me', flush: true);

    final journal = _journalFile();
    await journal.parent.create(recursive: true);
    await journal.writeAsBytes(<int>[0xff, 0xfe, 0x00, 0x41], flush: true);

    expect(await WifiExportJournalStore().load(), isNull);
    expect(
      await journal.exists(),
      isFalse,
      reason: 'invalid UTF-8 is corrupt content and is removed',
    );
    expect(await keep.readAsString(), 'keep-me');
    expect(await exportFile.readAsBytes(), orderedEquals(exportBytes));
  });

  test(
    'a real journal read failure returns null and preserves the journal for retry',
    () async {
      final dir = Directory(p.join(_root.root.path, 'journal_read_failure'));
      final journal = File(p.join(dir.path, WifiExportJournalStore.fileName));
      final targetDir = Directory(p.join(dir.path, 'exports'));
      final store = WifiExportJournalStore(
        resolveFile: () async => journal,
        resolveTargetDir: () async => targetDir,
      );
      final plan = WifiExportPlan(
        targetDir: targetDir.path,
        items: const [
          WifiExportPlanItem(fileId: 1718001201, payloadBytes: 320),
        ],
      );
      await store.write(plan);
      final before = await journal.readAsBytes();
      expect(before, isNotEmpty);

      await _chmod(journal.path, '000');
      addTearDown(() => _chmodQuiet(journal.path, '644'));
      expect(
        () => journal.readAsBytesSync(),
        throwsA(isA<FileSystemException>()),
        reason: 'permission denial must make the journal unreadable',
      );

      expect(await store.load(), isNull);
      expect(await journal.exists(), isTrue);

      await _chmod(journal.path, '644');
      expect(await journal.readAsBytes(), orderedEquals(before));
      final recovered = await store.load();
      expect(recovered, isNotNull);
      expect(recovered!.targetDir, targetDir.path);
      expect(recovered.items.single.fileId, 1718001201);
      expect(recovered.items.single.payloadBytes, 320);
    },
  );

  test('a resolveFile failure returns null without touching existing files',
      () async {
    final plan = WifiExportPlan(
      targetDir: _root.exportsDir.path,
      items: const [WifiExportPlanItem(fileId: 1718001301, payloadBytes: 160)],
    );
    await WifiExportJournalStore().write(plan);
    final journal = _journalFile();
    final before = await journal.readAsBytes();
    final keep = File(p.join(_appDir().path, 'keep.txt'));
    await keep.writeAsString('keep-me', flush: true);

    final broken = WifiExportJournalStore(
      resolveFile: () async => throw StateError('resolver unavailable'),
    );
    expect(await broken.load(), isNull);
    expect(await journal.exists(), isTrue);
    expect(await journal.readAsBytes(), orderedEquals(before));
    expect(await keep.readAsString(), 'keep-me');
  });

  test('withCommitted for an unknown file id leaves the plan unchanged', () {
    const plan = WifiExportPlan(
      targetDir: 'synthetic-target',
      items: [
        WifiExportPlanItem(fileId: 1, payloadBytes: 160, committedBytes: 160),
        WifiExportPlanItem(fileId: 2, payloadBytes: 320),
      ],
    );

    final updated = plan.withCommitted(999, 160);

    expect(identical(updated.items, plan.items), isTrue);
    expect(updated.items.map((item) => item.fileId), [1, 2]);
    expect(updated.items.map((item) => item.committedBytes), [160, null]);
    expect(updated.items.map((item) => item.payloadBytes), [160, 320]);
    expect(updated.remainingItems.map((item) => item.fileId), [2]);
    expect(updated.committedPaths, plan.committedPaths);
    expect(updated.committedPaths, [p.join('synthetic-target', '1.opus')]);
    expect(updated.totalFiles, 2);
    expect(updated.committedCount, 1);
    expect(updated.remainingCount, 1);
  });

  test('a stale .part with extra bytes is truncated by a resumed retry',
      () async {
    const fileId = 1718001501;
    final path = _root.exportPath(fileId);
    final partPath = '$path.part';
    await _root.exportsDir.create(recursive: true);
    await File(partPath).writeAsBytes(
      List<int>.filled(480, 0xAA),
      flush: true,
    );
    await WifiExportJournalStore().write(
      WifiExportPlan(
        targetDir: _root.exportsDir.path,
        items: const [
          WifiExportPlanItem(fileId: fileId, payloadBytes: 160),
        ],
      ),
    );
    final device = await ScriptedWifiDevice.start();
    addTearDown(device.close);
    final service = WifiExportService(
      blePackets: const Stream<DecodedPacket>.empty(),
      bleWrite: (_) async {},
      fileDoneGrace: Duration.zero,
    );
    addTearDown(service.dispose);

    final saved = await service
        .continuePendingBatchTo(device.endpoint, useSsl: false)
        .timeout(const Duration(seconds: 8));

    expect(saved, [path]);
    final bytes = await File(path).readAsBytes();
    expect(bytes, orderedEquals(<int>[0xbc, ...List<int>.filled(159, 1)]));
    expect(File(partPath).existsSync(), isFalse);
    expect(await _journalFile().exists(), isFalse);
    expect(await service.pendingBatch(), isNull);
  });

  test(
    'cancel and discard during a gated seed write do not resurrect the journal',
    () async {
      const fileId = 1718001601;
      final path = _root.exportPath(fileId);
      final device = await ScriptedWifiDevice.start();
      addTearDown(device.close);
      final store = _GateJournalStore(gateWriteCall: 1);
      final service = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
        journal: store,
        fileDoneGrace: Duration.zero,
      );
      addTearDown(service.dispose);

      final transfer = service.transferFiles(
        endpoint: device.endpoint,
        files: [OfflineFileEntry(fileId: fileId, sizeBytes: 20)],
        useSsl: false,
      );
      await store.writeEntered.future.timeout(const Duration(seconds: 5));
      expect(store.writeCalls, 1);
      expect(device.connections, 0);
      expect(File('$path.part').existsSync(), isFalse);

      await service.cancel();
      await service.discardPendingBatch();
      store.writeRelease.complete();

      final saved = await transfer.timeout(const Duration(seconds: 6));
      await pumpEventQueue();

      expect(saved, isEmpty);
      expect(store.writeCalls, 1);
      expect(store.clearCalls, 2);
      expect(await _journalFile().exists(), isFalse);
      expect(await service.pendingBatch(), isNull);
      expect(device.connections, 0);
      expect(device.requestedFileIds, isEmpty);
      expect(File(path).existsSync(), isFalse);
      expect(File('$path.part').existsSync(), isFalse);
    },
  );

  test(
    'continuePendingBatch without an endpoint fails without reading the journal',
    () async {
      final store = _CountingJournalStore();
      final service = WifiExportService(
        blePackets: const Stream<DecodedPacket>.empty(),
        bleWrite: (_) async {},
        journal: store,
      );
      addTearDown(service.dispose);

      await expectLater(
        service.continuePendingBatch(),
        throwsA(
          isA<WifiExportFailure>().having(
            (failure) => failure.message,
            'message',
            softApTimeoutMessage,
          ),
        ),
      );
      expect(store.loadCalls, 0);
    },
  );
}
