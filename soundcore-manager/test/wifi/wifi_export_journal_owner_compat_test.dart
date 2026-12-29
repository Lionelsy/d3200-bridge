// Store-level owner rebinding of the resumable Wi-Fi export journal.
//
// A journal written before the canonical ownership key existed is bound to the
// volatile BLE peripheral UUID. Rebinding it to `mac:<normalised>` must keep
// every item, publish state and content digest, let a service bound to the
// canonical key resume the plan, and never claim or rewrite a missing,
// foreign, same-id, unparseable or failing journal.

import 'dart:io';

import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/wifi/wifi_export_digest.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

const String _from = '3F2A9C1E-8B4D-4E6F-9A1B-2C3D4E5F6A7B';
const String _to = 'mac:00:7f:1d:3e:5b:97';
const String _other = 'dev-other';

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

/// A journal store whose load always fails: pins the error path of
/// `migrateJournalDeviceId` (a journal that cannot be decoded yields false
/// and its bytes are left byte-for-byte untouched).
class _ThrowingLoadJournalStore extends WifiExportJournalStore {
  _ThrowingLoadJournalStore()
    : super(
        resolveFile: () async => _journalFile,
        resolveTargetDir: () async => _targetDir,
      );

  @override
  Future<WifiExportPlan?> load() async {
    throw const FileSystemException('journal cannot be decoded');
  }
}

/// A journal store whose write always fails: an error while rewriting the
/// rebound plan yields false and leaves the old journal bytes untouched.
class _ThrowingWriteJournalStore extends WifiExportJournalStore {
  _ThrowingWriteJournalStore()
    : super(
        resolveFile: () async => _journalFile,
        resolveTargetDir: () async => _targetDir,
      );

  @override
  Future<void> write(WifiExportPlan plan) async {
    throw const FileSystemException('journal write failed');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_wifi_journal_owner_');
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
    for (final service in _services) {
      try {
        await service.dispose();
      } catch (_) {}
    }
    _services.clear();
    try {
      if (await _dir.exists()) await _dir.delete(recursive: true);
    } catch (_) {}
  });

  test(
    'migrateJournalDeviceId rebinds a plan and keeps items, state and digests',
    () async {
      const committedId = 1719000001;
      const pendingId = 1719000002;
      final committedBytes = List<int>.generate(
        160,
        (index) => (index * 5 + 7) & 0xff,
      );
      final committedPath = p.join(_targetDir.path, '$committedId.opus');
      await File(committedPath).writeAsBytes(committedBytes, flush: true);
      final digest = wifiExportContentDigestOfBytes(committedBytes);
      final stat = FileStat.statSync(committedPath);

      final committedItem = WifiExportPlanItem(
        fileId: committedId,
        payloadBytes: 160,
        state: WifiExportItemState.published,
        committedBytes: 160,
        contentDigest: digest,
        identity: 5,
        sourceVersion: 2,
        targetModifiedUs: stat.modified.microsecondsSinceEpoch,
        targetChangedUs: stat.changed.microsecondsSinceEpoch,
      );
      const pendingItem = WifiExportPlanItem(
        fileId: pendingId,
        payloadBytes: 160,
      );
      final journal = _store();
      await journal.write(
        WifiExportPlan(
          targetDir: _targetDir.path,
          deviceId: _from,
          items: [committedItem, pendingItem],
        ),
      );

      // The migrating service is the canonical-owner service so that its own
      // cached plan is observable below.
      final service = _service(deviceId: _to);
      final changed = await service.migrateJournalDeviceId(
        from: _from,
        to: _to,
      );
      expect(
        changed,
        isTrue,
        reason: 'a journal owned by the old raw id is rewritten',
      );

      final reloaded = await journal.load();
      expect(reloaded, isNotNull);
      expect(reloaded!.deviceId, _to);
      expect(reloaded.targetDir, _targetDir.path);
      expect(reloaded.items, hasLength(2));
      final reloadedCommitted = reloaded.items[0];
      final reloadedPending = reloaded.items[1];
      expect(reloadedCommitted.toJson(), committedItem.toJson());
      expect(reloadedPending.toJson(), pendingItem.toJson());
      expect(reloadedCommitted.state, WifiExportItemState.published);
      expect(reloadedCommitted.publishState, WifiExportItemState.published);
      expect(reloadedCommitted.isCommitted, isTrue);
      expect(reloadedCommitted.contentDigest, digest);
      expect(reloadedCommitted.identity, 5);
      expect(reloadedCommitted.sourceVersion, 2);
      expect(reloadedCommitted.committedBytes, 160);
      expect(reloadedPending.state, isNull);
      expect(reloadedPending.publishState, WifiExportItemState.pending);
      expect(reloadedPending.isCommitted, isFalse);

      final raw = await _journalFile.readAsString();
      expect(raw, contains(_to));
      expect(raw, isNot(contains(_from)));

      void expectResumable(WifiExportPlan? pending, {required String owner}) {
        expect(
          pending,
          isNotNull,
          reason: 'the canonical owner can resume the rebound plan',
        );
        expect(pending!.deviceId, owner);
        expect(pending.remainingCount, 1);
        expect(pending.remainingItems.single.fileId, pendingId);
        expect(pending.committedPaths, <String>[committedPath]);
        final pendingCommitted = pending.items.firstWhere(
          (item) => item.fileId == committedId,
        );
        expect(pendingCommitted.publishState, WifiExportItemState.published);
        expect(pendingCommitted.isCommitted, isTrue);
        expect(pendingCommitted.contentDigest, digest);
        expect(pendingCommitted.identity, 5);
        expect(pendingCommitted.sourceVersion, 2);
      }

      // The migrating service itself serves the rebound plan from its cached
      // `_plan`, not only a freshly constructed service (journal migration).
      expectResumable(await service.pendingBatch(), owner: _to);

      final bound = _service(deviceId: _to);
      expectResumable(await bound.pendingBatch(), owner: _to);

      final oldOwner = _service(deviceId: _from);
      expect(
        await oldOwner.pendingBatch(),
        isNull,
        reason: 'the old raw id no longer owns the rebound journal',
      );

      expect(
        await service.migrateJournalDeviceId(from: _from, to: _to),
        isFalse,
        reason: 'the rebinding is idempotent',
      );

      // Removing the journal from disk proves the migrating service answers
      // from its cached rewritten plan (`_plan = rewritten` when `_plan` was
      // null) instead of re-reading the file.
      await _journalFile.delete();
      expectResumable(await service.pendingBatch(), owner: _to);

      // A service that already cached a plan must replace that cached plan on
      // rebinding too (`identical(_plan, source)` branch): the only source is
      // the cached `_to` plan, and a stale `_to` cache or an uncached service
      // would fail the checks below.
      const nextOwner = 'mac:11:22:33:44:55:66';
      expect(
        await service.migrateJournalDeviceId(from: _to, to: nextOwner),
        isTrue,
        reason: 'a cached rewritten plan can be rebound again',
      );
      final reboundAgain = await journal.load();
      expect(reboundAgain, isNotNull);
      expect(reboundAgain!.deviceId, nextOwner);
      expect(reboundAgain.targetDir, _targetDir.path);
      expect(reboundAgain.items, hasLength(2));
      expect(reboundAgain.items[0].toJson(), committedItem.toJson());
      expect(reboundAgain.items[1].toJson(), pendingItem.toJson());
      final secondRaw = await _journalFile.readAsString();
      expect(secondRaw, contains(nextOwner));
      expect(secondRaw, isNot(contains(_to)));

      await _journalFile.delete();
      service.deviceId = nextOwner;
      expectResumable(await service.pendingBatch(), owner: nextOwner);
    },
  );

  test(
    'migrateJournalDeviceId ignores missing, foreign and same-id journals',
    () async {
      // Missing journal: false, no throw, nothing is created.
      final missingService = _service(deviceId: _to);
      expect(
        await missingService.migrateJournalDeviceId(from: _from, to: _to),
        isFalse,
      );
      expect(
        _journalFile.existsSync(),
        isFalse,
        reason: 'a missing journal must not be created by a migration',
      );

      // Foreign journal: false and the bytes are untouched.
      await _store().write(
        WifiExportPlan(
          targetDir: _targetDir.path,
          deviceId: _other,
          items: const [
            WifiExportPlanItem(fileId: 1719000011, payloadBytes: 160),
          ],
        ),
      );
      final foreignBytes = await _journalFile.readAsBytes();
      final foreignService = _service(deviceId: _to);
      expect(
        await foreignService.migrateJournalDeviceId(from: _from, to: _to),
        isFalse,
      );
      expect(
        await _journalFile.readAsBytes(),
        foreignBytes,
        reason: 'a journal owned by another device must not be rewritten',
      );
      final foreign = await _store().load();
      expect(foreign, isNotNull);
      expect(foreign!.deviceId, _other);
      expect(foreign.items.single.fileId, 1719000011);

      // Same-id journal (from == to): false and the bytes are untouched.
      await _store().write(
        WifiExportPlan(
          targetDir: _targetDir.path,
          deviceId: _from,
          items: const [
            WifiExportPlanItem(fileId: 1719000012, payloadBytes: 160),
          ],
        ),
      );
      final sameBytes = await _journalFile.readAsBytes();
      final sameService = _service(deviceId: _from);
      expect(
        await sameService.migrateJournalDeviceId(from: _from, to: _from),
        isFalse,
      );
      expect(await _journalFile.readAsBytes(), sameBytes);
      final same = await _store().load();
      expect(same, isNotNull);
      expect(same!.deviceId, _from);

      // A legacy unbound journal is never claimed by a migration.
      await _store().write(
        WifiExportPlan(
          targetDir: _targetDir.path,
          items: const [
            WifiExportPlanItem(fileId: 1719000013, payloadBytes: 160),
          ],
        ),
      );
      final unboundBytes = await _journalFile.readAsBytes();
      final unboundService = _service(deviceId: _to);
      expect(
        await unboundService.migrateJournalDeviceId(from: _from, to: _to),
        isFalse,
      );
      expect(
        await _journalFile.readAsBytes(),
        unboundBytes,
        reason:
            'a legacy journal without an owner is never claimed by migration',
      );
      final unbound = await _store().load();
      expect(unbound, isNotNull);
      expect(unbound!.deviceId, isNull);

      // Corrupt journal: false, no throw, and the unparseable content is
      // never claimed or rewritten into a rebound plan. The journal store
      // self-heals corrupt content by clearing the file, so the file must be
      // either already removed by that loader or still hold exactly the
      // original corrupt bytes.
      final corruptText =
          '{"version":1,"updatedAt":"corrupt","deviceId":"$_from",'
          '"items":[{"fileId":1719000099,"payloadBytes":160}';
      await _journalFile.writeAsString(corruptText, flush: true);
      final corruptBytes = await _journalFile.readAsBytes();
      final corruptService = _service(deviceId: _to);
      expect(
        await corruptService.migrateJournalDeviceId(from: _from, to: _to),
        isFalse,
        reason: 'an unparseable journal cannot be rebound',
      );
      if (await _journalFile.exists()) {
        expect(
          await _journalFile.readAsBytes(),
          corruptBytes,
          reason: 'corrupt journal bytes are never replaced or patched',
        );
      }
      expect(
        await _store().load(),
        isNull,
        reason: 'a corrupt journal never turns into a rebound plan',
      );
      expect(
        await _service(deviceId: _to).pendingBatch(),
        isNull,
        reason: 'no service resumes a plan from a corrupt journal',
      );

      // A journal that fails to load (journal migration error path): false without
      // throwing, and the corrupt bytes stay byte-for-byte untouched.
      await _journalFile.writeAsBytes(corruptBytes, flush: true);
      final unreadableService = _service(
        deviceId: _to,
        journal: _ThrowingLoadJournalStore(),
      );
      expect(
        await unreadableService.migrateJournalDeviceId(from: _from, to: _to),
        isFalse,
        reason: 'a journal load error yields false without throwing',
      );
      expect(
        await _journalFile.readAsBytes(),
        corruptBytes,
        reason: 'a failed journal load leaves the corrupt bytes untouched',
      );

      // A journal that fails to write while rebinding (journal migration error path):
      // false without throwing, and the old journal bytes stay untouched.
      await _store().write(
        WifiExportPlan(
          targetDir: _targetDir.path,
          deviceId: _from,
          items: const [
            WifiExportPlanItem(fileId: 1719000014, payloadBytes: 160),
          ],
        ),
      );
      final unrewritableBytes = await _journalFile.readAsBytes();
      final unwritableService = _service(
        deviceId: _to,
        journal: _ThrowingWriteJournalStore(),
      );
      expect(
        await unwritableService.migrateJournalDeviceId(from: _from, to: _to),
        isFalse,
        reason: 'a journal write error yields false without throwing',
      );
      expect(
        await _journalFile.readAsBytes(),
        unrewritableBytes,
        reason: 'a failed rewrite leaves the old journal bytes untouched',
      );
      final afterFailure = await _store().load();
      expect(afterFailure, isNotNull);
      expect(afterFailure!.deviceId, _from);
      expect(afterFailure.items.single.fileId, 1719000014);
    },
  );

  test('migrateJournalDeviceId rejects empty ids', () async {
    await _store().write(
      WifiExportPlan(
        targetDir: _targetDir.path,
        deviceId: _from,
        items: const [
          WifiExportPlanItem(fileId: 1719000021, payloadBytes: 160),
        ],
      ),
    );
    final before = await _journalFile.readAsBytes();
    final service = _service(deviceId: _to);

    await expectLater(
      service.migrateJournalDeviceId(from: '', to: _to),
      throwsArgumentError,
    );
    await expectLater(
      service.migrateJournalDeviceId(from: _from, to: ''),
      throwsArgumentError,
    );
    await expectLater(
      service.migrateJournalDeviceId(from: '', to: ''),
      throwsArgumentError,
      reason: 'empty ids are rejected before the same-id check',
    );
    expect(
      await _journalFile.readAsBytes(),
      before,
      reason: 'a rejected migration never rewrites the journal',
    );
  });
}
