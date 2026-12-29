// Adversarial tests for the journal device-id migration seam
// (journal device migration).
//
// The service serialises journal operations through `_serializeJournal`, while
// `discardPendingBatch` clears directly and is guarded by `_planEpoch` /
// `_discardedEpoch` so that an older in-flight write cannot resurrect the
// discarded plan or leave the journal recreated (`wifi_export_service.dart`
// `_journalTail` / `_planEpoch` docstrings, `_seedPlan`, `_recordWritten`).
// The migration is a new journal writer and must obey the same discipline.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

const String _from = '3F2A9C1E-8B4D-4E6F-9A1B-2C3D4E5F6A7B';
const String _to = 'mac:00:7f:1d:3e:5b:97';

late AppTestRoot _root;
late Directory _dir;
late File _journalFile;
late Directory _targetDir;
final List<WifiExportService> _services = <WifiExportService>[];

WifiExportJournalStore _store() => WifiExportJournalStore(
  resolveFile: () async => _journalFile,
  resolveTargetDir: () async => _targetDir,
);

WifiExportService _service({
  String? deviceId,
  WifiExportJournalStore? journal,
}) {
  final service = WifiExportService(
    blePackets: const Stream<DecodedPacket>.empty(),
    bleWrite: (_) async {},
    journal: journal ?? _store(),
  );
  service.deviceId = deviceId;
  _services.add(service);
  return service;
}

Future<void> _pump() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// A store that holds `write` open until the probe releases it, so a user
/// discard can land deterministically while the migration rewrite is queued.
class _GatedWriteJournalStore extends WifiExportJournalStore {
  _GatedWriteJournalStore(File file, Directory target)
    : super(
        resolveFile: () async => file,
        resolveTargetDir: () async => target,
      );

  final Completer<void> writeStarted = Completer<void>();
  final Completer<void> _release = Completer<void>();

  void releaseWrite() {
    if (!_release.isCompleted) _release.complete();
  }

  @override
  Future<void> write(WifiExportPlan plan) async {
    if (!writeStarted.isCompleted) writeStarted.complete();
    await _release.future;
    return super.write(plan);
  }
}

/// A store whose load always fails: pins the journal load/write error path.
class _ThrowingLoadJournalStore extends WifiExportJournalStore {
  _ThrowingLoadJournalStore(File file, Directory target)
    : super(
        resolveFile: () async => file,
        resolveTargetDir: () async => target,
      );

  @override
  Future<WifiExportPlan?> load() async {
    throw const FileSystemException('journal cannot be decoded');
  }
}

/// A store whose write always fails: pins the journal load/write error path.
class _ThrowingWriteJournalStore extends WifiExportJournalStore {
  _ThrowingWriteJournalStore(File file, Directory target)
    : super(
        resolveFile: () async => file,
        resolveTargetDir: () async => target,
      );

  @override
  Future<void> write(WifiExportPlan plan) async {
    throw const FileSystemException('journal write failed');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_identity_journal_adv_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    _dir = await _root.root.createTemp('case_');
    _journalFile = File(p.join(_dir.path, WifiExportJournalStore.fileName));
    _targetDir = Directory(p.join(_dir.path, 'exports'));
    await _targetDir.create();
    _services.clear();
  });

  tearDown(() async {
    for (final service in List<WifiExportService>.of(_services)) {
      try {
        await service.dispose();
      } catch (_) {}
    }
    _services.clear();
    try {
      if (await _dir.exists()) await _dir.delete(recursive: true);
    } catch (_) {}
  });

  test('a discard landing while a journal migration write is in flight stays discarded', () async {
    await _store().write(
      WifiExportPlan(
        targetDir: _targetDir.path,
        deviceId: _from,
        items: const [
          WifiExportPlanItem(fileId: 1719000101, payloadBytes: 160),
        ],
      ),
    );
    final gated = _GatedWriteJournalStore(_journalFile, _targetDir);
    final service = _service(deviceId: _to, journal: gated);

    final migration = service.migrateJournalDeviceId(from: _from, to: _to);
    await gated.writeStarted.future;

    // The user discards the pending batch while the migration's rewrite is
    // queued behind the journal gate.
    await service.discardPendingBatch();
    expect(
      await _journalFile.exists(),
      isFalse,
      reason: 'the discard cleared the journal',
    );

    gated.releaseWrite();
    await migration;
    await _pump();

    final onDisk = await _store().load();
    final pending = await service.pendingBatch();
    expect(
      <Object?>[pending, onDisk],
      everyElement(isNull),
      reason:
          'a discarded pending batch must not be resurrected by a late '
          'migration write: neither _plan (pendingBatch) nor the journal on '
          'disk (wifi_export_service discard invariant)',
    );
  });

  test('a journal load failure during migration logs one line', () async {
    final lines = <String>[];
    final original = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) lines.add(message);
    };
    try {
      final service = _service(
        deviceId: _to,
        journal: _ThrowingLoadJournalStore(_journalFile, _targetDir),
      );
      expect(
        await service.migrateJournalDeviceId(from: _from, to: _to),
        isFalse,
      );
    } finally {
      debugPrint = original;
    }
    final migrationLines = lines
        .where((l) => l.startsWith('[WiFiExport]') && l.contains('Journal'))
        .toList();
    expect(
      migrationLines,
      hasLength(1),
      reason:
          'journal migration: any error -> one _log line and false; got '
          '${migrationLines.length}: $migrationLines',
    );
  });

  test('a journal write failure during migration logs one line', () async {
    await _store().write(
      WifiExportPlan(
        targetDir: _targetDir.path,
        deviceId: _from,
        items: const [
          WifiExportPlanItem(fileId: 1719000102, payloadBytes: 160),
        ],
      ),
    );
    final lines = <String>[];
    final original = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) lines.add(message);
    };
    try {
      final service = _service(
        deviceId: _to,
        journal: _ThrowingWriteJournalStore(_journalFile, _targetDir),
      );
      expect(
        await service.migrateJournalDeviceId(from: _from, to: _to),
        isFalse,
      );
    } finally {
      debugPrint = original;
    }
    final migrationLines = lines
        .where((l) => l.startsWith('[WiFiExport]') && l.contains('Journal'))
        .toList();
    expect(
      migrationLines,
      hasLength(1),
      reason:
          'journal migration: any error -> one _log line and false; got '
          '${migrationLines.length}: $migrationLines',
    );
  });
}
