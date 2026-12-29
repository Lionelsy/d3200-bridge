// Store-level owner migration of the durable take identity journal.
//
// Take rows record the BLE device id that owned the take. A pre-fix journal
// keyed by the volatile peripheral UUID must be able to rewrite only the rows
// of one recorder serial to its canonical `mac:<normalised>` key, keep every
// other field, keep the persisted file index in step, and write nothing for a
// disabled, unloaded or failed store.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

const String _from = '3F2A9C1E-8B4D-4E6F-9A1B-2C3D4E5F6A7B';
const String _to = 'mac:00:7f:1d:3e:5b:97';
const String _other = 'dev-other';

late AppTestRoot _root;
late Directory _dir;
final List<TakeIdentityStore> _opened = <TakeIdentityStore>[];

File _journalFile([String name = 'take_identity.json']) =>
    File(p.join(_dir.path, name));

DateTime _at(int offsetSeconds) =>
    DateTime(2026, 12, 1, 12, 0, 0).add(Duration(seconds: offsetSeconds));

TakeIdentity _take({
  required int token,
  required int fileId,
  TakeOwner owner = TakeOwner.app,
  TakePhase phase = TakePhase.paused,
  String? deviceSerial = _from,
  int? transportDurationMs,
  Set<int> preStartIds = const <int>{},
  String? exactPath,
  bool fileIdWasPreExisting = false,
  bool liveObserved = false,
  bool identityUnproven = false,
  DateTime? startedAt,
  DateTime? updatedAt,
}) {
  final start = startedAt ?? _at(0);
  return TakeIdentity(
    token: token,
    fileId: fileId,
    owner: owner,
    phase: phase,
    startedAt: start,
    updatedAt: updatedAt ?? start.add(const Duration(seconds: 2)),
    deviceSerial: deviceSerial,
    transportDurationMs: transportDurationMs,
    preStartIds: preStartIds,
    exactPath: exactPath,
    fileIdWasPreExisting: fileIdWasPreExisting,
    liveObserved: liveObserved,
    identityUnproven: identityUnproven,
  );
}

Future<TakeIdentityStore> _newStore({
  bool enabled = true,
  bool load = true,
  File? file,
}) async {
  final store = TakeIdentityStore(
    enabled: enabled,
    debugFile: file ?? _journalFile(),
  );
  _opened.add(store);
  if (load) await store.load();
  return store;
}

/// Every field of [before] is kept on [after]; only the serial moves.
void _expectTakeKept(
  TakeIdentity after,
  TakeIdentity before, {
  String? deviceSerial,
}) {
  expect(after.deviceSerial, deviceSerial);
  expect(after.token, before.token);
  expect(after.fileId, before.fileId);
  expect(after.owner, before.owner);
  expect(after.phase, before.phase);
  expect(after.startedAt, before.startedAt);
  expect(after.updatedAt, before.updatedAt);
  expect(after.transportDurationMs, before.transportDurationMs);
  expect(after.preStartIds, before.preStartIds);
  expect(after.exactPath, before.exactPath);
  expect(after.fileIdWasPreExisting, before.fileIdWasPreExisting);
  expect(after.liveObserved, before.liveObserved);
  expect(after.identityUnproven, before.identityUnproven);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_take_owner_migration_');
  });

  tearDownAll(() async {
    await TakeIdentityStore.debugDrainPendingWrites();
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    _dir = await _root.root.createTemp('case_');
    _opened.clear();
  });

  tearDown(() async {
    await TakeIdentityStore.debugDrainPendingWrites();
    for (final store in _opened) {
      try {
        await store.close();
      } catch (_) {}
    }
    _opened.clear();
    try {
      if (await _dir.exists()) await _dir.delete(recursive: true);
    } catch (_) {}
  });

  test('migrateDeviceSerial rewrites only rows of the from serial', () async {
    final store = await _newStore();
    final appTake = _take(
      token: 1700000100000,
      fileId: 1700000101,
      owner: TakeOwner.app,
      phase: TakePhase.paused,
      deviceSerial: _from,
      transportDurationMs: 1234,
      preStartIds: const <int>{1700000099},
      exactPath: p.join(_dir.path, '1700000101.opus'),
      liveObserved: true,
    );
    final deviceTake = _take(
      token: -3,
      fileId: 1700000102,
      owner: TakeOwner.device,
      phase: TakePhase.finalized,
      deviceSerial: _from,
      liveObserved: true,
      identityUnproven: true,
    );
    final otherTake = _take(
      token: 1700000100001,
      fileId: 1700000103,
      phase: TakePhase.live,
      deviceSerial: _other,
    );
    final seriallessTake = _take(
      token: 1700000100002,
      fileId: 1700000104,
      phase: TakePhase.live,
      deviceSerial: null,
    );
    final canonicalTake = _take(
      token: 1700000100003,
      fileId: 1700000105,
      phase: TakePhase.live,
      deviceSerial: _to,
    );
    expect(store.record(appTake), isTrue);
    expect(store.record(deviceTake), isTrue);
    expect(store.record(otherTake), isTrue);
    expect(store.record(seriallessTake), isTrue);
    expect(store.record(canonicalTake), isTrue);

    final beforeApp = store.identityForToken(appTake.token)!;
    final beforeDevice = store.identityForToken(deviceTake.token)!;
    final beforeOther = store.identityForToken(otherTake.token)!;
    final beforeSerialless = store.identityForToken(seriallessTake.token)!;
    final beforeCanonical = store.identityForToken(canonicalTake.token)!;

    final moved = store.migrateDeviceSerial(from: _from, to: _to);
    expect(moved, 2);

    _expectTakeKept(
      store.identityForToken(appTake.token)!,
      beforeApp,
      deviceSerial: _to,
    );
    _expectTakeKept(
      store.identityForToken(deviceTake.token)!,
      beforeDevice,
      deviceSerial: _to,
    );
    _expectTakeKept(
      store.identityForToken(otherTake.token)!,
      beforeOther,
      deviceSerial: _other,
    );
    _expectTakeKept(
      store.identityForToken(seriallessTake.token)!,
      beforeSerialless,
      deviceSerial: null,
    );
    _expectTakeKept(
      store.identityForToken(canonicalTake.token)!,
      beforeCanonical,
      deviceSerial: _to,
    );
    expect(store.takes, hasLength(5));
    expect(store.takes.where((take) => take.deviceSerial == _from), isEmpty);
    expect(
      store.identityForToken(appTake.token)!.exactPath,
      p.join(_dir.path, '1700000101.opus'),
    );
    expect(store.identityForToken(appTake.token)!.transportDurationMs, 1234);
  });

  test(
    'migrateDeviceSerial rebuilds the file index and is idempotent',
    () async {
      final store = await _newStore();
      final movedTake = _take(
        token: 1700000200000,
        fileId: 1700000201,
        phase: TakePhase.paused,
        deviceSerial: _from,
        liveObserved: true,
      );
      final otherTake = _take(
        token: 1700000200001,
        fileId: 1700000202,
        phase: TakePhase.paused,
        deviceSerial: _other,
        liveObserved: true,
      );
      expect(store.record(movedTake), isTrue);
      expect(store.record(otherTake), isTrue);

      expect(
        store.migrateDeviceSerial(from: _from, to: _from),
        0,
        reason: 'the same serial is a no-op',
      );
      expect(store.identityForToken(movedTake.token)!.deviceSerial, _from);

      expect(store.migrateDeviceSerial(from: _from, to: _to), 1);
      final resolved = store.identityForFile(1700000201);
      expect(resolved, isNotNull);
      expect(resolved!.token, movedTake.token);
      expect(resolved.deviceSerial, _to);
      expect(store.identityForFile(1700000202)!.deviceSerial, _other);

      await store.flush();
      final raw = jsonDecode(
        await _journalFile().readAsString(),
      ) as Map<String, dynamic>;
      final fileIndex = (raw['fileIndex'] as Map).cast<String, dynamic>();
      expect(fileIndex['1700000201'], movedTake.token);
      expect(fileIndex['1700000202'], otherTake.token);
      final takes = (raw['takes'] as List).cast<Map<String, dynamic>>();
      expect(
        takes.firstWhere(
          (row) => row['token'] == movedTake.token,
        )['deviceSerial'],
        _to,
      );
      expect(
        takes.firstWhere(
          (row) => row['token'] == otherTake.token,
        )['deviceSerial'],
        _other,
      );

      final beforeSecond = store.takes.map((take) => take.toJson()).toList();
      final bytesBeforeSecond = await _journalFile().readAsBytes();
      expect(store.migrateDeviceSerial(from: _from, to: _to), 0);
      expect(store.migrateDeviceSerial(from: 'no-such-serial', to: _to), 0);
      expect(store.takes.map((take) => take.toJson()).toList(), beforeSecond);
      await store.flush();
      expect(
        await _journalFile().readAsBytes(),
        bytesBeforeSecond,
        reason: 'a no-op migration must not rewrite the journal',
      );
    },
  );

  test('migrateDeviceSerial writes nothing for disabled, unloaded or failed stores', () async {
    // Seed a real journal on disk with a row under the old serial.
    final seededFile = _journalFile('seeded.json');
    final seed = await _newStore(file: seededFile);
    expect(
      seed.record(
        _take(
          token: 1700000300000,
          fileId: 1700000301,
          deviceSerial: _from,
          liveObserved: true,
        ),
      ),
      isTrue,
    );
    await seed.flush();
    await seed.close();
    final seededBytes = await seededFile.readAsBytes();

    // Disabled store: 0 and the journal on disk stays byte-identical.
    final disabled = await _newStore(enabled: false, file: seededFile);
    expect(disabled.isEnabled, isFalse);
    expect(disabled.isLoaded, isTrue);
    expect(disabled.migrateDeviceSerial(from: _from, to: _to), 0);
    await disabled.flush();
    expect(await seededFile.readAsBytes(), seededBytes);

    // Unloaded store: pre-load rows stay in memory and nothing is written.
    final unloadedFile = _journalFile('unloaded.json');
    final unloaded = await _newStore(load: false, file: unloadedFile);
    expect(unloaded.isLoaded, isFalse);
    final preLoad = _take(
      token: 1700000300001,
      fileId: 1700000302,
      deviceSerial: _from,
      liveObserved: true,
    );
    expect(unloaded.record(preLoad), isTrue);
    expect(unloaded.migrateDeviceSerial(from: _from, to: _to), 0);
    expect(
      unloaded.identityForToken(preLoad.token)!.deviceSerial,
      _from,
      reason: 'an unloaded store must not mutate its rows',
    );
    await unloaded.flush();
    expect(
      unloadedFile.existsSync(),
      isFalse,
      reason: 'an unloaded store must not write',
    );

    // Failed load: 0, no mutation, the damaged journal is not overwritten.
    final failedFile = _journalFile('failed.json');
    await failedFile.writeAsString('{ not json', flush: true);
    final failedBytes = await failedFile.readAsBytes();
    final failed = await _newStore(load: false, file: failedFile);
    final failedRow = _take(
      token: 1700000300002,
      fileId: 1700000303,
      deviceSerial: _from,
      liveObserved: true,
    );
    expect(failed.record(failedRow), isTrue);
    await failed.load();
    expect(failed.isLoaded, isTrue);
    expect(failed.loadFailed, isTrue);
    expect(failed.migrateDeviceSerial(from: _from, to: _to), 0);
    expect(
      failed.identityForToken(failedRow.token)!.deviceSerial,
      _from,
      reason: 'a failed store must not mutate its in-memory rows',
    );
    await failed.flush();
    expect(
      await failedFile.readAsBytes(),
      failedBytes,
      reason: 'a failed store must not write over the damaged journal',
    );
    expect(await File('${failedFile.path}.bak').exists(), isFalse);

    // Empty ids are rejected before any state is consulted.
    final loaded = await _newStore(file: _journalFile('empty.json'));
    expect(
      () => loaded.migrateDeviceSerial(from: '', to: _to),
      throwsArgumentError,
    );
    expect(
      () => loaded.migrateDeviceSerial(from: _from, to: ''),
      throwsArgumentError,
    );
    expect(
      () => loaded.migrateDeviceSerial(from: '', to: ''),
      throwsArgumentError,
    );
    await loaded.flush();
    expect(_journalFile('empty.json').existsSync(), isFalse);
  });

  test('migrated take serial persists and reloads', () async {
    final file = _journalFile();
    final store = await _newStore(file: file);
    final movedTake = _take(
      token: 1700000400000,
      fileId: 1700000401,
      phase: TakePhase.paused,
      deviceSerial: _from,
      liveObserved: true,
      exactPath: p.join(_dir.path, '1700000401.opus'),
      transportDurationMs: 9876,
    );
    final otherTake = _take(
      token: 1700000400001,
      fileId: 1700000402,
      phase: TakePhase.live,
      deviceSerial: _other,
    );
    expect(store.record(movedTake), isTrue);
    expect(store.record(otherTake), isTrue);
    final before = store.identityForToken(movedTake.token)!;

    final moved = store.migrateDeviceSerial(from: _from, to: _to);
    expect(moved, 1);
    await store.flush();
    await store.close();

    final raw = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    final rows = (raw['takes'] as List).cast<Map<String, dynamic>>();
    expect(
      rows.firstWhere((row) => row['token'] == movedTake.token)['deviceSerial'],
      _to,
    );
    expect(
      rows.firstWhere((row) => row['token'] == otherTake.token)['deviceSerial'],
      _other,
    );
    expect((raw['fileIndex'] as Map)['1700000401'], movedTake.token);

    final reloaded = await _newStore(file: file);
    expect(reloaded.isLoaded, isTrue);
    expect(reloaded.loadFailed, isFalse);
    _expectTakeKept(
      reloaded.identityForToken(movedTake.token)!,
      before,
      deviceSerial: _to,
    );
    expect(reloaded.identityForFile(1700000401)?.deviceSerial, _to);
    expect(reloaded.identityForToken(otherTake.token)!.deviceSerial, _other);
  });
}
