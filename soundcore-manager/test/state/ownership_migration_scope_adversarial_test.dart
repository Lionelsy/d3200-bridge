// Adversarial tests for the scope of ownership-key migrations.
//
// A migration triggered by one recorder must move every record, take row and
// journal entry of that recorder only. Values under any raw id the trigger
// does not name stay identical on disk, repeated triggers and a restart do
// not rewrite them, derived indexes stay consistent, and connecting to another
// recorder never rewrites the saved MAC-less recorder.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/local_file_fingerprint.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:anker_recorder/state/wifi_export_outcome.dart';
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

const String _macA = '00:7F:1D:3E:5B:97';
const String _macAOwner = 'mac:00:7f:1d:3e:5b:97';
const String _macB = '11:22:33:44:55:66';
const String _macBOwner = 'mac:11:22:33:44:55:66';
const String _macC = '22:33:44:55:66:77';

late AppTestRoot _root;
final List<RecorderController> _controllers = <RecorderController>[];
final List<_ScopeBle> _bles = <_ScopeBle>[];
final List<ExportProvenanceIndex> _indexes = <ExportProvenanceIndex>[];
final List<TakeIdentityStore> _stores = <TakeIdentityStore>[];

Directory _appDir() => Directory(p.join(_root.root.path, AppPaths.appDirName));
File get _provenanceFile =>
    File(p.join(_appDir().path, 'export_provenance.json'));
File get _takeFile => File(p.join(_appDir().path, 'take_identity.json'));
File get _journalFile =>
    File(p.join(_appDir().path, WifiExportJournalStore.fileName));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_ownership_scope_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
    DeviceStore.debugFileOverride = _root.deviceFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    DeviceStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    await _tearDownScenario();
  });

  tearDown(() async {
    await _tearDownScenario();
  });

  test('startup, scan and verified-connect migrations leave unnamed raw ids '
      'field-identical', () async {
    final tokens = <String, int>{
      'old': 191001,
      'keep': 191002,
      'other': 191003,
      'mb': 191004,
      'rotated': 191005,
      'unnamed': 191006,
      'rotated2': 191007,
      'unnamed2': 191008,
    };
    final pOld = _writeOpus(_newFileId(), fill: 0x11);
    final pKeep = _writeOpus(_newFileId(), fill: 0x12);
    final pOther = _writeOpus(_newFileId(), fill: 0x13);
    final pMb = _writeOpus(_newFileId(), fill: 0x14);

    final index = _newIndex();
    await index.load();
    _recordFile(index, pOld, identity: 1, deviceId: 'raw-old');
    _recordFile(index, pKeep, identity: 2, deviceId: 'raw-keep');
    _recordFile(index, pOther, identity: 3, deviceId: 'raw-other');
    _recordFile(index, pMb, identity: 4, deviceId: _macBOwner);
    await index.flush();
    final nextIdentityAfterSeed = index.nextIdentity;
    final store = _newStore();
    await store.load();
    store.record(_takeRow(token: tokens['old']!, fileId: 1, serial: 'raw-old'));
    store.record(
      _takeRow(token: tokens['keep']!, fileId: 2, serial: 'raw-keep'),
    );
    store.record(
      _takeRow(token: tokens['other']!, fileId: 3, serial: 'raw-other'),
    );
    store.record(_takeRow(token: tokens['mb']!, fileId: 4, serial: _macBOwner));
    await store.flush();
    await _seedJournal(fileId: 7, deviceId: 'raw-keep');

    final oldRecordBefore = _provRecordOnDisk(pOld)!;
    final oldTakeBefore = _takeOnDisk(tokens['old']!)!;
    final keepRecordBefore = _provRecordOnDisk(pKeep);
    final otherRecordBefore = _provRecordOnDisk(pOther);
    final mbRecordBefore = _provRecordOnDisk(pMb);
    final keepTakeBefore = _takeOnDisk(tokens['keep']!);
    final otherTakeBefore = _takeOnDisk(tokens['other']!);
    final mbTakeBefore = _takeOnDisk(tokens['mb']!);
    final journalBefore = _journalFile.readAsBytesSync();

    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      store: store,
      persistedDeviceLoader: () async =>
          (bound: true, device: _device('raw-old', mac: _macA), info: null),
    );
    await _until(
      () => c.activeDevice?.id == 'raw-old',
      reason: 'persisted device installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    await _drain();

    expect(index.recordFor(pOld)?.deviceId, _macAOwner);
    expect(_provRecordOnDisk(pOld)?['deviceId'], _macAOwner);
    // The migrated record keeps every other field.
    final oldRecordAfter = _provRecordOnDisk(pOld)!;
    final expectedOld = Map<String, Object?>.of(oldRecordBefore)
      ..['deviceId'] = _macAOwner;
    expect(oldRecordAfter, equals(expectedOld));
    // The migrated take row keeps every other field.
    final expectedOldTake = Map<String, Object?>.of(oldTakeBefore)
      ..['deviceSerial'] = _macAOwner;
    expect(_takeOnDisk(tokens['old']!), equals(expectedOldTake));
    // Nothing the trigger does not name changed on disk.
    expect(_provRecordOnDisk(pKeep), equals(keepRecordBefore));
    expect(_provRecordOnDisk(pOther), equals(otherRecordBefore));
    expect(_provRecordOnDisk(pMb), equals(mbRecordBefore));
    expect(_takeOnDisk(tokens['keep']!), equals(keepTakeBefore));
    expect(_takeOnDisk(tokens['other']!), equals(otherTakeBefore));
    expect(_takeOnDisk(tokens['mb']!), equals(mbTakeBefore));
    expect(_journalFile.readAsBytesSync(), equals(journalBefore));
    expect(
      index.nextIdentity,
      nextIdentityAfterSeed,
      reason: 'migrating records never allocates identities',
    );
    expect(index.debugValidateDerivedState, returnsNormally);
    expect(index.knownDeviceIds, <String>{
      _macAOwner,
      'raw-keep',
      'raw-other',
      _macBOwner,
    });
    expect(index.knownDeviceIds, isNot(contains('raw-old')));

    // Seed rows that the scan trigger will name (rotated advertisement) and
    // rows that no trigger names, then deliver a scan batch that also
    // contains an unrelated recorder advertisement.
    final pRotated = _writeOpus(_newFileId(), fill: 0x15);
    final pUnnamed = _writeOpus(_newFileId(), fill: 0x16);
    _recordFile(index, pRotated, identity: 5, deviceId: 'raw-new');
    _recordFile(index, pUnnamed, identity: 6, deviceId: 'raw-unnamed');
    store.record(
      _takeRow(token: tokens['rotated']!, fileId: 5, serial: 'raw-new'),
    );
    store.record(
      _takeRow(token: tokens['unnamed']!, fileId: 6, serial: 'raw-unnamed'),
    );
    await index.flush();
    await store.flush();
    await _drain();
    final unnamedRecordBefore = _provRecordOnDisk(pUnnamed);
    final unnamedTakeBefore = _takeOnDisk(tokens['unnamed']!);
    final keepRecordBeforeScan = _provRecordOnDisk(pKeep);
    final otherRecordBeforeScan = _provRecordOnDisk(pOther);
    final journalBeforeScan = _journalFile.readAsBytesSync();

    ble.emitScan(<ScannedDevice>[
      _device('raw-other', mac: _macC),
      _device('raw-new', mac: _macA),
    ]);
    await _until(
      () => c.activeDevice?.id == 'raw-new' && c.connected,
      reason: 'rotated advertisement adopted and connected',
    );
    await c.settleOwnershipMigrationsForTesting();
    await _drain();

    expect(index.recordFor(pRotated)?.deviceId, _macAOwner);
    expect(_provRecordOnDisk(pRotated)?['deviceId'], _macAOwner);
    expect(_takeOnDisk(tokens['rotated']!), isNotNull);
    expect(
      (store.identityForToken(tokens['rotated']!)?.deviceSerial),
      _macAOwner,
    );
    // Unnamed ids and the unrelated scan-list recorder stay untouched.
    expect(_provRecordOnDisk(pUnnamed), equals(unnamedRecordBefore));
    expect(_takeOnDisk(tokens['unnamed']!), equals(unnamedTakeBefore));
    expect(_provRecordOnDisk(pKeep), equals(keepRecordBeforeScan));
    expect(_provRecordOnDisk(pOther), equals(otherRecordBeforeScan));
    expect(_journalFile.readAsBytesSync(), equals(journalBeforeScan));
    expect(index.debugValidateDerivedState, returnsNormally);

    // A verified connect that rotates the unit again names only the new raw
    // id and the saved raw id.
    final pRotated2 = _writeOpus(_newFileId(), fill: 0x17);
    final pUnnamed2 = _writeOpus(_newFileId(), fill: 0x18);
    _recordFile(index, pRotated2, identity: 7, deviceId: 'raw-new2');
    _recordFile(index, pUnnamed2, identity: 8, deviceId: 'raw-unnamed2');
    store.record(
      _takeRow(token: tokens['rotated2']!, fileId: 7, serial: 'raw-new2'),
    );
    store.record(
      _takeRow(token: tokens['unnamed2']!, fileId: 8, serial: 'raw-unnamed2'),
    );
    await index.flush();
    await store.flush();
    await _drain();
    final unnamed2RecordBefore = _provRecordOnDisk(pUnnamed2);
    final unnamed2TakeBefore = _takeOnDisk(tokens['unnamed2']!);
    final keepRecordBeforeConnect = _provRecordOnDisk(pKeep);
    final journalBeforeConnect = _journalFile.readAsBytesSync();

    unawaited(c.connect(_device('raw-new2', mac: _macA)));
    await _until(
      () => c.connected && c.activeDevice?.id == 'raw-new2',
      reason: 'rotated unit connected',
    );
    await c.settleOwnershipMigrationsForTesting();
    await _drain();

    expect(index.recordFor(pRotated2)?.deviceId, _macAOwner);
    expect(
      store.identityForToken(tokens['rotated2']!)?.deviceSerial,
      _macAOwner,
    );
    expect(_provRecordOnDisk(pUnnamed2), equals(unnamed2RecordBefore));
    expect(_takeOnDisk(tokens['unnamed2']!), equals(unnamed2TakeBefore));
    expect(_provRecordOnDisk(pKeep), equals(keepRecordBeforeConnect));
    expect(_journalFile.readAsBytesSync(), equals(journalBeforeConnect));
    expect(index.debugValidateDerivedState, returnsNormally);
  });

  test('repeated triggers and a restart keep migrated rows and derived indexes '
      'stable', () async {
    final idOld = _newFileId();
    final pOld = _writeOpus(idOld, fill: 0x21);
    final pKeep = _writeOpus(_newFileId(), fill: 0x22);
    final idJournal = _newFileId();

    final index = _newIndex();
    await index.load();
    _recordFile(index, pOld, identity: 1, deviceId: 'raw-old');
    _recordFile(index, pKeep, identity: 2, deviceId: 'raw-keep');
    await index.flush();
    final store = _newStore();
    await store.load();
    store.record(_takeRow(token: 191101, fileId: idOld, serial: 'raw-old'));
    store.record(
      _takeRow(token: 191102, fileId: idOld + 1, serial: 'raw-keep'),
    );
    await store.flush();
    await _seedJournal(fileId: idJournal, deviceId: 'raw-old');

    Future<void> loadAndSettle() async {
      final ble = _newBle();
      final c = _controller(
        ble: ble,
        index: index,
        store: store,
        persistedDeviceLoader: () async =>
            (bound: true, device: _device('raw-old', mac: _macA), info: null),
      );
      await _until(
        () => c.activeDevice?.id == 'raw-old',
        reason: 'persisted device installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      await _drain();
      await _dropController(c);
    }

    await loadAndSettle();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await TakeIdentityStore.debugDrainPendingWrites();
    expect(_provRecordOnDisk(pOld)?['deviceId'], _macAOwner);
    expect(_takeOnDisk(191101)?['deviceSerial'], _macAOwner);
    expect(_journalOwnerOnDisk(), _macAOwner);

    final provBytes = _provenanceFile.readAsBytesSync();
    final takeBytes = _takeFile.readAsBytesSync();
    final journalBytes = _journalFile.readAsBytesSync();
    final nextIdentity = index.nextIdentity;
    final pKeepRecord = _provRecordOnDisk(pKeep);
    final keepTake = _takeOnDisk(191102);

    // A second startup over the same files, then another scan trigger.
    final index2 = _newIndex();
    await index2.load();
    final store2 = _newStore();
    await store2.load();
    final ble2 = _newBle();
    final c2 = _controller(
      ble: ble2,
      index: index2,
      store: store2,
      persistedDeviceLoader: () async =>
          (bound: true, device: _device('raw-old', mac: _macA), info: null),
    );
    await _until(
      () => c2.activeDevice?.id == 'raw-old',
      reason: 'persisted device installed again',
    );
    await c2.settleOwnershipMigrationsForTesting();
    await _drain();
    expect(_provenanceFile.readAsBytesSync(), equals(provBytes));
    expect(_takeFile.readAsBytesSync(), equals(takeBytes));
    expect(_journalFile.readAsBytesSync(), equals(journalBytes));

    ble2.emitScan(<ScannedDevice>[_device('raw-new', mac: _macA)]);
    await _until(
      () => c2.activeDevice?.id == 'raw-new' && c2.connected,
      reason: 'rotated advertisement adopted and connected',
    );
    await c2.settleOwnershipMigrationsForTesting();
    await _drain();
    expect(_provenanceFile.readAsBytesSync(), equals(provBytes));
    expect(_takeFile.readAsBytesSync(), equals(takeBytes));
    expect(_journalFile.readAsBytesSync(), equals(journalBytes));
    expect(index2.nextIdentity, nextIdentity);
    expect(index2.recordFor(pOld)?.identity, 1);
    expect(_provRecordOnDisk(pKeep), equals(pKeepRecord));
    expect(_takeOnDisk(191102), equals(keepTake));
    expect(index2.debugValidateDerivedState, returnsNormally);
    expect(index2.knownDeviceIds, <String>{_macAOwner, 'raw-keep'});
  });

  test('connecting to another recorder never migrates the saved MAC-less '
      'recorder rows', () async {
    final idA = _newFileId();
    final pA = _writeOpus(idA, fill: 0x31);
    final idB = _newFileId();
    final pB = _writeOpus(idB, fill: 0x32);
    final idUnnamed = _newFileId();
    final pUnnamed = _writeOpus(idUnnamed, fill: 0x33);

    final index = _newIndex();
    await index.load();
    _recordFile(index, pA, identity: 1, deviceId: 'raw-a');
    _recordFile(index, pB, identity: 2, deviceId: 'raw-b');
    _recordFile(index, pUnnamed, identity: 3, deviceId: 'raw-unnamed');
    await index.flush();
    final store = _newStore();
    await store.load();
    store.record(_takeRow(token: 191201, fileId: idA, serial: 'raw-a'));
    store.record(_takeRow(token: 191202, fileId: idB, serial: 'raw-b'));
    store.record(
      _takeRow(token: 191203, fileId: idUnnamed, serial: 'raw-unnamed'),
    );
    await store.flush();
    await _seedJournal(fileId: _newFileId(), deviceId: 'raw-a');

    final aRecordBefore = _provRecordOnDisk(pA);
    final aTakeBefore = _takeOnDisk(191201);
    final unnamedRecordBefore = _provRecordOnDisk(pUnnamed);
    final unnamedTakeBefore = _takeOnDisk(191203);
    final journalBefore = _journalFile.readAsBytesSync();

    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      store: store,
      persistedDeviceLoader: () async =>
          (bound: true, device: _device('raw-a'), info: null),
    );
    await _until(
      () => c.activeDevice?.id == 'raw-a',
      reason: 'persisted MAC-less device installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    await _drain();
    expect(index.recordFor(pA)?.deviceId, 'raw-a');

    // Connect another recorder with a known MAC.
    unawaited(c.connect(_device('raw-b', mac: _macB)));
    await _until(
      () => c.connected && c.activeDevice?.id == 'raw-b',
      reason: 'second recorder connected',
    );
    await c.settleOwnershipMigrationsForTesting();
    await _drain();

    expect(index.recordFor(pB)?.deviceId, _macBOwner);
    expect(_provRecordOnDisk(pB)?['deviceId'], _macBOwner);
    expect(store.identityForToken(191202)?.deviceSerial, _macBOwner);
    // The saved MAC-less recorder is not named by this connect trigger.
    expect(_provRecordOnDisk(pA), equals(aRecordBefore));
    expect(_takeOnDisk(191201), equals(aTakeBefore));
    expect(_provRecordOnDisk(pUnnamed), equals(unnamedRecordBefore));
    expect(_takeOnDisk(191203), equals(unnamedTakeBefore));
    expect(_journalFile.readAsBytesSync(), equals(journalBefore));
    expect(index.debugValidateDerivedState, returnsNormally);

    final entryA = _entry(idA);
    final entryB = _entry(idB);
    c
      ..files = [entryA, entryB]
      ..exportedPaths = [pA, pB]
      ..localPathsByFileId[idA] = pA
      ..localPathsByFileId[idB] = pB;

    expect(c.localCopyView().statusFor(idB), LocalCopyStatus.exact);
    expect(
      c.localCopyView().statusFor(idA),
      isNot(LocalCopyStatus.exact),
      reason: 'the first recorder local copy is not owned while B is active',
    );
    expect(await c.hasCompleteLocalExportCopy(idB), isTrue);
    expect(await c.hasCompleteLocalExportCopy(idA), isFalse);
    expect(c.hasLocalExportCopyFresh(idA), isFalse);
    expect(
      await c.localExportCopyProblemForTesting(entryA, pA),
      WifiExportFileStatus.ownershipUnconfirmed,
    );
    expect(c.unexportedFiles.map((f) => f.fileId), <int>[idA]);

    // Switching back to the first recorder keeps both keys separate.
    unawaited(c.connect(_device('raw-a')));
    await _until(
      () => c.connected && c.activeDevice?.id == 'raw-a',
      reason: 'first recorder reconnected',
    );
    await c.settleOwnershipMigrationsForTesting();
    await _drain();
    expect(_provRecordOnDisk(pA), equals(aRecordBefore));
    expect(_takeOnDisk(191201), equals(aTakeBefore));
    expect(_provRecordOnDisk(pB)?['deviceId'], _macBOwner);
    expect(_journalFile.readAsBytesSync(), equals(journalBefore));
    expect(c.localCopyView().statusFor(idA), LocalCopyStatus.exact);
    expect(c.localCopyView().statusFor(idB), isNot(LocalCopyStatus.exact));
    expect(
      await c.localExportCopyProblemForTesting(entryB, pB),
      WifiExportFileStatus.ownershipUnconfirmed,
    );
    expect(c.unexportedFiles.map((f) => f.fileId), <int>[idB]);
    expect(index.debugValidateDerivedState, returnsNormally);
  });
}

// ── helpers ──────────────────────────────────────────────────────────────

int _fileIdCounter = 0;

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 8000 + _fileIdCounter++;
}

OfflineFileEntry _entry(int fileId) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: OfflineFileEntry.listUnitsPerFrame,
);

ScannedDevice _device(String id, {String? mac, bool bound = false}) =>
    ScannedDevice(
      id: id,
      name: 'soundcore Work',
      rssi: -40,
      macAddress: mac,
      productCode: 'D3200',
      isBoundAdvertised: bound,
      isD3200: true,
    );

_ScopeBle _newBle() {
  final ble = _ScopeBle();
  _bles.add(ble);
  return ble;
}

ExportProvenanceIndex _newIndex() {
  final index = ExportProvenanceIndex(
    enabled: true,
    debugFile: _provenanceFile,
  );
  _indexes.add(index);
  return index;
}

TakeIdentityStore _newStore() {
  final store = TakeIdentityStore(enabled: true, debugFile: _takeFile);
  _stores.add(store);
  return store;
}

RecorderController _controller({
  required _ScopeBle ble,
  required ExportProvenanceIndex index,
  required TakeIdentityStore store,
  required PersistedDeviceLoader persistedDeviceLoader,
}) {
  final wifi = WifiExportService(
    blePackets: ble.packets,
    bleWrite: (_) async {},
    journal: WifiExportJournalStore(),
    fileDoneGrace: Duration.zero,
  );
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    wifi: wifi,
    exportProvenance: index,
    takeIdentityStore: store,
    audioProfileSink: (_) async {},
    persistedDeviceLoader: persistedDeviceLoader,
    deviceStartProbeTimeout: const Duration(milliseconds: 60),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 100),
    fileListRunTimeout: const Duration(milliseconds: 200),
  );
  c.autoRealtime = false;
  _controllers.add(c);
  return c;
}

Future<void> _dropController(RecorderController c) async {
  _controllers.remove(c);
  try {
    c.dispose();
  } catch (_) {}
  await _pump();
  await ExportProvenanceIndex.debugDrainPendingWrites();
  await TakeIdentityStore.debugDrainPendingWrites();
  await _pump();
}

Future<void> _tearDownScenario() async {
  for (final c in List<RecorderController>.of(_controllers)) {
    _controllers.remove(c);
    try {
      c.dispose();
    } catch (_) {}
  }
  await _pump();
  await ExportProvenanceIndex.debugDrainPendingWrites();
  await TakeIdentityStore.debugDrainPendingWrites();
  for (final ble in List<_ScopeBle>.of(_bles)) {
    try {
      await ble.dispose();
    } catch (_) {}
  }
  _bles.clear();
  for (final index in List<ExportProvenanceIndex>.of(_indexes)) {
    try {
      await index.close();
    } catch (_) {}
  }
  _indexes.clear();
  for (final store in List<TakeIdentityStore>.of(_stores)) {
    try {
      await store.close();
    } catch (_) {}
  }
  _stores.clear();
  await _pump();
  try {
    final dir = _appDir();
    if (await dir.exists()) await dir.delete(recursive: true);
  } catch (_) {}
}

Future<void> _pump() async {
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<void> _drain() async {
  await _pump();
  await ExportProvenanceIndex.debugDrainPendingWrites();
  await TakeIdentityStore.debugDrainPendingWrites();
  await _pump();
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 8),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

TakeIdentity _takeRow({
  required int token,
  required int fileId,
  required String? serial,
  TakePhase phase = TakePhase.finalized,
}) {
  final at = DateTime.utc(2026, 1, 1, 12);
  return TakeIdentity(
    token: token,
    fileId: fileId,
    owner: TakeOwner.app,
    phase: phase,
    startedAt: at,
    updatedAt: at,
    deviceSerial: serial,
  );
}

String _writeOpus(int fileId, {int fill = 0x11}) {
  final dir = _root.exportsDir..createSync(recursive: true);
  final path = p.join(dir.path, '$fileId.opus');
  File(path).writeAsBytesSync(
    List<int>.filled(OfflineFileEntry.payloadBytesPerFrame, fill),
    flush: true,
  );
  return path;
}

ExportProvenanceRecord _recordFile(
  ExportProvenanceIndex index,
  String path, {
  required int identity,
  required String? deviceId,
}) {
  final length = File(path).lengthSync();
  final fp = LocalFileFingerprint.capture(path, expectedLength: length);
  if (fp == null) fail('could not fingerprint $path');
  return index.recordVerified(
    path: path,
    role: ExportFileRole.opus,
    origin: ExportOrigin.ble,
    identity: identity,
    sourceVersion: 1,
    sourceBytes: fp.length,
    deviceId: deviceId,
    bytes: fp.length,
    modifiedUs: fp.modifiedUs,
    changedUs: fp.changedUs,
    sampleDigest: fp.sampleDigest,
  );
}

Future<void> _seedJournal({
  required int fileId,
  required String? deviceId,
  int payloadBytes = 160,
}) async {
  final file = _journalFile;
  await file.parent.create(recursive: true);
  final payload = <String, Object?>{
    'version': WifiExportJournalStore.schemaVersion,
    'updatedAt': '2026-01-01T00:00:00.000Z',
    'targetDir': _root.exportsDir.path,
    'items': [
      WifiExportPlanItem(fileId: fileId, payloadBytes: payloadBytes).toJson(),
    ],
    'deviceId': ?deviceId,
  };
  await file.writeAsString(jsonEncode(payload), flush: true);
}

Map<String, Object?>? _readJson(File file) {
  try {
    if (!file.existsSync()) return null;
    final decoded = jsonDecode(file.readAsStringSync());
    if (decoded is Map) return decoded.cast<String, Object?>();
  } catch (_) {}
  return null;
}

Map<String, Object?>? _provRecordOnDisk(String path) {
  final doc = _readJson(_provenanceFile);
  final records = doc?['records'];
  if (records is! List) return null;
  final wanted = p.normalize(p.absolute(path));
  for (final entry in records) {
    if (entry is! Map) continue;
    final raw = entry['path'];
    if (raw is String && p.normalize(p.absolute(raw)) == wanted) {
      return entry.cast<String, Object?>();
    }
  }
  return null;
}

Map<String, Object?>? _takeOnDisk(int token) {
  final doc = _readJson(_takeFile);
  final takes = doc?['takes'];
  if (takes is! List) return null;
  for (final entry in takes) {
    if (entry is! Map) continue;
    if (entry['token'] == token) return entry.cast<String, Object?>();
  }
  return null;
}

String? _journalOwnerOnDisk() =>
    _readJson(_journalFile)?['deviceId'] as String?;

Uint8List _deviceInfoRaw({String serialNumber = ''}) {
  final raw = Uint8List(66);
  raw[9] = 0;
  raw[10] = 8;
  raw[11] = 1;
  raw.setRange(12, 17, ascii.encode('01.23'));
  final sn = ascii.encode(serialNumber.toLowerCase());
  final snLength = sn.length > 16 ? 16 : sn.length;
  raw.setRange(17, 17 + snLength, sn.sublist(0, snLength));
  raw[59] = 0;
  return raw;
}

class _ScopeBle extends FakeBleServiceBase {
  _ScopeBle() : super(connectedFlag: false);

  final StreamController<List<ScannedDevice>> _scanResults =
      StreamController<List<ScannedDevice>>.broadcast();
  int _rx = 0;
  bool _closed = false;
  final List<List<int>> writes = <List<int>>[];
  final DeviceCrypto ecdhDevice = DeviceCrypto();
  String infoSerialNumber = '';
  int getInfoWrites = 0;

  @override
  Stream<List<ScannedDevice>> get scanResults => _scanResults.stream;

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnecting => false;

  @override
  int get rxSeq => _rx;

  @override
  Future<bool> isD3200ConnectedToSystem(String remoteId) async => false;

  @override
  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {
    connectedFlag = true;
  }

  @override
  Future<void> disconnect() async {
    connectedFlag = false;
  }

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('not connected');
    if (_closed) return;
    writes.add(List<int>.from(frame));
    final type = frame.length >= 7 ? frame[5] & 0xFF : -1;
    final id = frame.length >= 7 ? frame[6] & 0xFF : -1;
    if (type == 0x2E && id == 0x01) {
      final devicePublic = ecdhDevice.ensureKeyPair();
      final appPublicKey = Uint8List.fromList(frame.sublist(9, 74));
      final shared = ecdhDevice.computeEcdhShared(appPublicKey);
      if (shared == null) throw StateError('bad ECDH key');
      final raw = Uint8List(106);
      raw.setRange(9, 74, devicePublic);
      raw.setRange(74, 106, shared);
      scheduleMicrotask(() {
        if (_closed || packetController.isClosed) return;
        _emit(
          DecodedPacket(
            raw: raw,
            statusByte: 1,
            cmdType: 0x2E,
            cmdId: 0x01,
            payload: Uint8List(0),
          ),
        );
      });
      return;
    }
    if (type == RxCmd.deviceInfoType && id == RxCmd.deviceInfoId) {
      getInfoWrites++;
      scheduleMicrotask(() {
        if (_closed || packetController.isClosed || !connectedFlag) return;
        _emit(
          DecodedPacket(
            raw: _deviceInfoRaw(serialNumber: infoSerialNumber),
            statusByte: 1,
            cmdType: RxCmd.deviceInfoType,
            cmdId: RxCmd.deviceInfoId,
            payload: Uint8List(0),
          ),
        );
      });
      return;
    }
    if (type == RxCmd.audioType && id == RxCmd.audioControlId) return;
    if (type == RxCmd.transportTypeAlt && id == RxCmd.fileListId) {
      Timer.run(() {
        if (_closed || packetController.isClosed) return;
        emitEmptyListPage(alternate: true);
      });
      return;
    }
    if (type == RxCmd.transportType && id == RxCmd.fileListId) {
      Timer.run(() {
        if (_closed || packetController.isClosed) return;
        emitEmptyListPage(alternate: false);
      });
      return;
    }
  }

  void emitScan(List<ScannedDevice> devices) {
    if (_closed || _scanResults.isClosed) return;
    _scanResults.add(devices);
  }

  void emitEmptyListPage({bool alternate = true}) {
    final data = ByteData(2 + 8);
    data.setUint16(0, 0, Endian.little);
    data.setUint32(2, 0, Endian.little);
    data.setUint32(6, 0, Endian.little);
    _emit(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: alternate ? RxCmd.transportTypeAlt : RxCmd.transportType,
        cmdId: RxCmd.fileListId,
        payload: data.buffer.asUint8List(),
      ),
    );
  }

  void _emit(DecodedPacket packet) {
    if (_closed || packetController.isClosed) return;
    packetController.add(packet.withRxSeq(++_rx));
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await packetController.close();
    await connectionController.close();
    if (!_scanResults.isClosed) await _scanResults.close();
  }
}
