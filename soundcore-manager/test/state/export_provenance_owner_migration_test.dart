// Store-level owner migration of the persistent export provenance index.
//
// A pre-fix index keyed by the volatile BLE peripheral UUID must be able to
// move the records of one recorder to its canonical `mac:<normalised>` key
// without changing any other field, losing derived lookups or scanning the
// record table. Records of every other owner — and every disabled, unloaded
// or failed index — must stay untouched.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/state/export_provenance.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

const String _from = '3F2A9C1E-8B4D-4E6F-9A1B-2C3D4E5F6A7B';
const String _to = 'mac:00:7f:1d:3e:5b:97';
const String _other = 'dev-other';
const String _digestA = '0123456789abcdef0123456789abcdef';
const String _digestB = 'fedcba9876543210fedcba9876543210';

late AppTestRoot _root;
late Directory _dir;
final List<ExportProvenanceIndex> _opened = <ExportProvenanceIndex>[];

String _pathFor(int fileId) => p.join(_dir.path, '$fileId.opus');
String _wavFor(int fileId) => p.join(_dir.path, '$fileId.wav');

Future<ExportProvenanceIndex> _newIndex({
  bool enabled = true,
  bool load = true,
  File? file,
}) async {
  final index = ExportProvenanceIndex(
    enabled: enabled,
    debugFile: file ?? File(p.join(_dir.path, 'export_provenance.json')),
  );
  _opened.add(index);
  if (load) await index.load();
  return index;
}

/// Every field of [before] is kept on [after]; only the owner moves.
void _expectFieldsKept(
  ExportProvenanceRecord after,
  ExportProvenanceRecord before, {
  required String deviceId,
}) {
  expect(after.deviceId, deviceId);
  expect(after.path, before.path);
  expect(after.fileId, before.fileId);
  expect(after.role, before.role);
  expect(after.identity, before.identity);
  expect(after.sourceVersion, before.sourceVersion);
  expect(after.sourceBytes, before.sourceBytes);
  expect(after.origin, before.origin);
  expect(after.bytes, before.bytes);
  expect(after.modifiedUs, before.modifiedUs);
  expect(after.changedUs, before.changedUs);
  expect(after.sampleDigest, before.sampleDigest);
  expect(after.liveToken, before.liveToken);
  expect(after.toJson(), <String, Object?>{
    ...before.toJson(),
    'deviceId': deviceId,
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_prov_owner_migration_');
  });

  tearDownAll(() async {
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    _dir = await _root.root.createTemp('case_');
    _opened.clear();
  });

  tearDown(() async {
    await ExportProvenanceIndex.debugDrainPendingWrites();
    for (final index in _opened) {
      try {
        await index.close();
      } catch (_) {}
    }
    _opened.clear();
    try {
      if (await _dir.exists()) await _dir.delete(recursive: true);
    } catch (_) {}
  });

  test('migrateDeviceOwner moves only from-owner records keeping every other field', () async {
    final index = await _newIndex();
    expect(index.loadFailed, isFalse);

    final opus = index.recordVerified(
      path: _pathFor(1700000001),
      role: ExportFileRole.opus,
      origin: ExportOrigin.ble,
      identity: 7,
      sourceVersion: 3,
      sourceBytes: 480,
      deviceId: _from,
      bytes: 480,
      modifiedUs: 111,
      changedUs: 222,
      sampleDigest: _digestA,
    );
    final wav = index.recordDerivative(
      path: _wavFor(1700000002),
      origin: ExportOrigin.wifi,
      identity: 4,
      sourceVersion: 2,
      sourceBytes: 320,
      deviceId: _from,
      bytes: 720,
      modifiedUs: 333,
      changedUs: 444,
      sampleDigest: _digestB,
    );
    final live = index.recordLiveOpen(
      path: _pathFor(1700000003),
      fileId: 1700000003,
      deviceId: _from,
      liveToken: 9911,
      bytes: 480,
      sourceVersion: 4,
      sourceBytes: 480,
      modifiedUs: 555,
      changedUs: 666,
      sampleDigest: _digestA,
    );
    final other = index.recordVerified(
      path: _pathFor(1700000004),
      role: ExportFileRole.opus,
      origin: ExportOrigin.ble,
      identity: 2,
      sourceVersion: 1,
      sourceBytes: 160,
      deviceId: _other,
      bytes: 160,
      modifiedUs: 777,
      changedUs: 888,
      sampleDigest: _digestB,
    );
    final ownerless = index.recordVerified(
      path: _pathFor(1700000005),
      role: ExportFileRole.opus,
      origin: ExportOrigin.legacy,
      identity: 0,
      sourceVersion: 1,
      sourceBytes: 160,
      deviceId: null,
      bytes: 160,
      modifiedUs: 0,
      changedUs: 0,
      sampleDigest: '',
    );
    final alreadyCanonical = index.recordVerified(
      path: _pathFor(1700000006),
      role: ExportFileRole.opus,
      origin: ExportOrigin.wifi,
      identity: 5,
      sourceVersion: 1,
      sourceBytes: 160,
      deviceId: _to,
      bytes: 160,
      modifiedUs: 999,
      changedUs: 1000,
      sampleDigest: _digestA,
    );

    final moved = index.migrateDeviceOwner(from: _from, to: _to);
    expect(moved, 3);

    _expectFieldsKept(index.recordFor(opus.path)!, opus, deviceId: _to);
    _expectFieldsKept(index.recordFor(wav.path)!, wav, deviceId: _to);
    _expectFieldsKept(index.recordFor(live.path)!, live, deviceId: _to);
    expect(index.recordFor(opus.path)!.role, ExportFileRole.opus);
    expect(index.recordFor(opus.path)!.origin, ExportOrigin.ble);
    expect(index.recordFor(opus.path)!.liveToken, isNull);
    expect(index.recordFor(wav.path)!.role, ExportFileRole.wav);
    expect(index.recordFor(wav.path)!.origin, ExportOrigin.wifi);
    expect(index.recordFor(live.path)!.origin, ExportOrigin.live);
    expect(index.recordFor(live.path)!.liveToken, 9911);

    expect(index.recordFor(other.path)!.toJson(), other.toJson());
    expect(index.recordFor(ownerless.path)!.toJson(), ownerless.toJson());
    expect(
      index.recordFor(alreadyCanonical.path)!.toJson(),
      alreadyCanonical.toJson(),
    );
    expect(index.recordFor(other.path)!.deviceId, _other);
    expect(index.recordFor(ownerless.path)!.deviceId, isNull);
    expect(index.recordFor(alreadyCanonical.path)!.deviceId, _to);
    expect(index.knownDeviceIds, containsAll(<String>[_to, _other]));
    expect(index.knownDeviceIds, hasLength(2));
    expect(index.knownDeviceIds, isNot(contains(_from)));
  });

  test(
    'migrateDeviceOwner keeps derived state valid and scans no table',
    () async {
      final index = await _newIndex();
      index.recordVerified(
        path: _pathFor(1700000010),
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 4,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _from,
        bytes: 160,
        modifiedUs: 11,
        changedUs: 22,
        sampleDigest: _digestA,
      );
      index.recordVerified(
        path: _pathFor(1700000011),
        role: ExportFileRole.opus,
        origin: ExportOrigin.wifi,
        identity: 7,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _from,
        bytes: 160,
        modifiedUs: 33,
        changedUs: 44,
        sampleDigest: _digestB,
      );
      final other = index.recordVerified(
        path: _pathFor(1700000012),
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 2,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _other,
        bytes: 160,
        modifiedUs: 55,
        changedUs: 66,
        sampleDigest: _digestA,
      );
      final scansBefore = index.debugTableScanVisitCountForTesting;
      final nextIdentityBefore = index.nextIdentity;

      final moved = index.migrateDeviceOwner(from: _from, to: _to);

      expect(moved, 2);
      expect(
        index.debugTableScanVisitCountForTesting,
        scansBefore,
        reason:
            'the migration is a one-time walk that does not use the counted '
            'full-table-scan helper of the read paths',
      );
      expect(index.debugTableScanVisitCountForTesting, 0);
      expect(
        index.nextIdentity,
        nextIdentityBefore,
        reason: 'migration must not allocate a new recording identity',
      );
      expect(index.knownDeviceIds, containsAll(<String>[_to, _other]));
      expect(index.knownDeviceIds, hasLength(2));
      expect(index.knownDeviceIds, isNot(contains(_from)));
      expect(index.recordsForFileId(1700000010).single.deviceId, _to);
      expect(index.recordsForFileId(1700000010).single.identity, 4);
      expect(index.recordsForFileId(1700000011).single.deviceId, _to);
      expect(index.recordsForFileId(1700000011).single.identity, 7);
      expect(index.recordFor(other.path)!.deviceId, _other);
      expect(index.debugValidateDerivedState, returnsNormally);
      expect(
        index.allocateIdentity(),
        nextIdentityBefore,
        reason: 'the next identity was not consumed by the migration',
      );
    },
  );

  test(
    'migrateDeviceOwner is idempotent and returns the changed count',
    () async {
      final file = File(p.join(_dir.path, 'idempotent.json'));
      final index = await _newIndex(file: file);
      index.recordVerified(
        path: _pathFor(1700000020),
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 3,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _from,
        bytes: 160,
        modifiedUs: 1,
        changedUs: 2,
        sampleDigest: _digestA,
      );
      index.recordVerified(
        path: _pathFor(1700000021),
        role: ExportFileRole.opus,
        origin: ExportOrigin.wifi,
        identity: 1,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _from,
        bytes: 160,
        modifiedUs: 3,
        changedUs: 4,
        sampleDigest: _digestB,
      );
      await index.flush();
      final beforeBytes = file.readAsBytesSync();

      expect(index.migrateDeviceOwner(from: _from, to: _to), 2);
      await index.flush();
      final afterFirst = file.readAsBytesSync();
      expect(afterFirst, isNot(equals(beforeBytes)));
      final firstRecord = index.recordFor(_pathFor(1700000020))!;
      final secondRecord = index.recordFor(_pathFor(1700000021))!;
      expect(firstRecord.deviceId, _to);
      expect(secondRecord.deviceId, _to);
      expect(firstRecord.identity, 3);
      expect(secondRecord.identity, 1);

      expect(index.migrateDeviceOwner(from: _from, to: _to), 0);
      expect(index.migrateDeviceOwner(from: 'no-such-owner', to: _to), 0);
      await index.flush();
      expect(
        file.readAsBytesSync(),
        afterFirst,
        reason: 'a no-op migration must not schedule a write',
      );
      expect(
        index.recordFor(_pathFor(1700000020))!.toJson(),
        firstRecord.toJson(),
      );
      expect(
        index.recordFor(_pathFor(1700000021))!.toJson(),
        secondRecord.toJson(),
      );
      expect(index.debugValidateDerivedState, returnsNormally);
    },
  );

  test('migrateDeviceOwner rejects empty ids and is a no-op for same id, disabled, unloaded or failed index', () async {
    // Empty ids are rejected before any state is consulted.
    final sameIdFile = File(p.join(_dir.path, 'same_id.json'));
    final loaded = await _newIndex(file: sameIdFile);
    expect(
      () => loaded.migrateDeviceOwner(from: '', to: _to),
      throwsArgumentError,
    );
    expect(
      () => loaded.migrateDeviceOwner(from: _from, to: ''),
      throwsArgumentError,
    );
    expect(
      () => loaded.migrateDeviceOwner(from: '', to: ''),
      throwsArgumentError,
    );

    // Same id is a no-op even when records of that owner exist.
    loaded.recordVerified(
      path: _pathFor(1700000030),
      role: ExportFileRole.opus,
      origin: ExportOrigin.ble,
      identity: 2,
      sourceVersion: 1,
      sourceBytes: 160,
      deviceId: _from,
      bytes: 160,
      modifiedUs: 11,
      changedUs: 22,
      sampleDigest: _digestA,
    );
    await loaded.flush();
    final sameIdBytes = sameIdFile.readAsBytesSync();
    expect(loaded.migrateDeviceOwner(from: _from, to: _from), 0);
    expect(loaded.recordFor(_pathFor(1700000030))!.deviceId, _from);
    await loaded.flush();
    expect(
      sameIdFile.readAsBytesSync(),
      sameIdBytes,
      reason: 'from == to must not schedule a write',
    );

    // Disabled index migrates in memory and writes nothing.
    final disabledFile = File(p.join(_dir.path, 'disabled.json'));
    disabledFile.writeAsStringSync('{"sentinel":"leave me alone"}');
    final disabledBytes = disabledFile.readAsBytesSync();
    final disabled = await _newIndex(
      enabled: false,
      load: false,
      file: disabledFile,
    );
    expect(disabled.isLoaded, isTrue);
    disabled.recordVerified(
      path: _pathFor(1700000031),
      role: ExportFileRole.opus,
      origin: ExportOrigin.ble,
      identity: 1,
      sourceVersion: 1,
      sourceBytes: 160,
      deviceId: _from,
      bytes: 160,
      modifiedUs: 11,
      changedUs: 22,
      sampleDigest: _digestB,
    );
    expect(disabled.migrateDeviceOwner(from: _from, to: _to), 1);
    expect(disabled.recordFor(_pathFor(1700000031))!.deviceId, _to);
    await disabled.flush();
    expect(
      disabledFile.readAsBytesSync(),
      disabledBytes,
      reason: 'a disabled index never reads or writes its file',
    );

    // Unloaded enabled index: 0, no mutation, no write.
    final unloadedFile = File(p.join(_dir.path, 'unloaded.json'));
    final unloaded = await _newIndex(load: false, file: unloadedFile);
    expect(unloaded.isLoaded, isFalse);
    expect(
      () => unloaded.migrateDeviceOwner(from: '', to: _to),
      throwsArgumentError,
      reason: 'empty ids are rejected before the load-state check',
    );
    unloaded.recordVerified(
      path: _pathFor(1700000032),
      role: ExportFileRole.opus,
      origin: ExportOrigin.ble,
      identity: 1,
      sourceVersion: 1,
      sourceBytes: 160,
      deviceId: _from,
      bytes: 160,
      modifiedUs: 11,
      changedUs: 22,
      sampleDigest: _digestA,
    );
    expect(unloaded.migrateDeviceOwner(from: _from, to: _to), 0);
    expect(
      unloaded.recordFor(_pathFor(1700000032))!.deviceId,
      _from,
      reason: 'an unloaded index must not mutate its in-memory records',
    );
    await unloaded.flush();
    expect(
      unloadedFile.existsSync(),
      isFalse,
      reason: 'an unloaded index must never write',
    );

    // Failed load: 0, no mutation, the corrupt bytes stay untouched.
    final failedDir = await _dir.createTemp('failed_');
    final failedFile = File(p.join(failedDir.path, 'export_provenance.json'));
    failedFile.writeAsStringSync('{not a provenance document');
    final corruptBytes = failedFile.readAsBytesSync();
    final failed = await _newIndex(file: failedFile);
    expect(failed.isLoaded, isTrue);
    expect(failed.loadFailed, isTrue);
    final corrupt = File('${failedFile.path}.corrupt');
    expect(
      corrupt.existsSync(),
      isTrue,
      reason: 'the definitively invalid file is moved aside',
    );
    expect(
      corrupt.readAsBytesSync(),
      corruptBytes,
      reason: 'self-heal preserves every byte',
    );
    expect(
      () => failed.migrateDeviceOwner(from: '', to: _to),
      throwsArgumentError,
      reason: 'empty ids are rejected before the failed-load check',
    );
    ExportProvenanceRecord? seeded;
    try {
      seeded = failed.recordVerified(
        path: _pathFor(1700000033),
        role: ExportFileRole.opus,
        origin: ExportOrigin.ble,
        identity: 1,
        sourceVersion: 1,
        sourceBytes: 160,
        deviceId: _from,
        bytes: 160,
        modifiedUs: 11,
        changedUs: 22,
        sampleDigest: _digestB,
      );
    } catch (_) {
      // Rejecting the mutation outright on a failed load is also fail-closed.
    }
    expect(failed.migrateDeviceOwner(from: _from, to: _to), 0);
    if (seeded != null) {
      expect(
        failed.recordFor(_pathFor(1700000033))?.deviceId,
        _from,
        reason: 'a failed index must not migrate its in-memory records',
      );
    }
    await failed.flush();
    expect(
      failedFile.existsSync(),
      isFalse,
      reason: 'a failed index must never write a new main file',
    );
    expect(
      corrupt.readAsBytesSync(),
      corruptBytes,
      reason: 'corrupt bytes stay untouched after migration and flush',
    );
    expect(
      failedDir.listSync().map((entity) => p.basename(entity.path)).toList(),
      ['export_provenance.json.corrupt'],
      reason: 'a failed index writes nothing during migration or flush',
    );
  });

  test('migrated owners persist through flush and reload', () async {
    final file = File(p.join(_dir.path, 'export_provenance.json'));
    final index = await _newIndex(file: file);
    final opus = index.recordVerified(
      path: _pathFor(1700000040),
      role: ExportFileRole.opus,
      origin: ExportOrigin.ble,
      identity: 6,
      sourceVersion: 3,
      sourceBytes: 480,
      deviceId: _from,
      bytes: 480,
      modifiedUs: 111,
      changedUs: 222,
      sampleDigest: _digestA,
    );
    final live = index.recordLiveOpen(
      path: _pathFor(1700000041),
      fileId: 1700000041,
      deviceId: _from,
      liveToken: 4242,
      bytes: 160,
      sourceVersion: 2,
      sourceBytes: 160,
      modifiedUs: 333,
      changedUs: 444,
      sampleDigest: _digestB,
    );
    final other = index.recordVerified(
      path: _pathFor(1700000042),
      role: ExportFileRole.opus,
      origin: ExportOrigin.wifi,
      identity: 2,
      sourceVersion: 1,
      sourceBytes: 160,
      deviceId: _other,
      bytes: 160,
      modifiedUs: 555,
      changedUs: 666,
      sampleDigest: _digestA,
    );

    final moved = index.migrateDeviceOwner(from: _from, to: _to);
    expect(moved, 2);
    await index.flush();
    await index.close();

    final raw = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    final persisted = (raw['records'] as List).cast<Map<String, dynamic>>();
    final byPath = <String, Map<String, dynamic>>{
      for (final record in persisted) record['path'] as String: record,
    };
    expect(byPath[opus.path]!['deviceId'], _to);
    expect(byPath[opus.path]!['liveToken'], isNull);
    expect(byPath[live.path]!['deviceId'], _to);
    expect(byPath[live.path]!['liveToken'], 4242);
    expect(byPath[other.path]!['deviceId'], _other);
    expect(persisted.where((record) => record['deviceId'] == _from), isEmpty);

    final reloaded = await _newIndex(file: file);
    expect(reloaded.isLoaded, isTrue);
    expect(reloaded.loadFailed, isFalse);
    _expectFieldsKept(reloaded.recordFor(opus.path)!, opus, deviceId: _to);
    _expectFieldsKept(reloaded.recordFor(live.path)!, live, deviceId: _to);
    expect(reloaded.recordFor(other.path)!.toJson(), other.toJson());
    expect(reloaded.knownDeviceIds, containsAll(<String>[_to, _other]));
    expect(reloaded.knownDeviceIds, hasLength(2));
    expect(reloaded.knownDeviceIds, isNot(contains(_from)));
  });
}
