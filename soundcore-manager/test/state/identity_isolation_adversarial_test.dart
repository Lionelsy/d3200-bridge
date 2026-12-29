// Adversarial tests for ownership isolation, in-memory delete state across
// an ownership-key change, migration guards, unusable MAC values and
// pre-upgrade persisted values (canonical ownership key and migration).
//
// Each scenario drives the real RecorderController against a fake BLE service
// and an isolated test root:
//   (2) two recorders (two MACs / MAC vs MAC-less) never own each other's
//       local copies across startup migration, rotation and device switches;
//   (3) an imposter same-MAC peripheral leaves pending deletes, claims, status
//       entries and the reset notice intact, a verified rotation keeps them,
//       and learning a MAC on the same raw id must not strand delete state
//       created under that raw id;
//   (4) disabled stores, load-failed provenance, an unsettled or failed
//       persisted-device load and a dispose during the serial gate migrate
//       nothing and write nothing;
//   (5) unusable MAC values (all-zero, short, garbage, mixed styles) never
//       link two raw ids and keep raw-id keys verbatim for MAC-less units;
//   (6) pre-upgrade raw-id values migrate at startup and stay usable, while
//       another recorder's values stay untouched.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_messages.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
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

const String _oldId = 'uuid-old';
const String _newId = 'uuid-new';
const String _macUpper = '00:7F:1D:3E:5B:97';
const String _macOwner = 'mac:00:7f:1d:3e:5b:97';
const String _macBOwner = 'mac:11:22:33:44:55:66';
const String _macBUpper = '11:22:33:44:55:66';

late AppTestRoot _root;
final List<RecorderController> _controllers = <RecorderController>[];
final List<_ProbeBle> _bles = <_ProbeBle>[];
final List<ExportProvenanceIndex> _indexes = <ExportProvenanceIndex>[];
final List<TakeIdentityStore> _stores = <TakeIdentityStore>[];
final List<Completer<void>> _gates = <Completer<void>>[];

Directory _appDir() => Directory(p.join(_root.root.path, AppPaths.appDirName));

File get _provenanceFile =>
    File(p.join(_appDir().path, 'export_provenance.json'));

File get _takeFile => File(p.join(_appDir().path, 'take_identity.json'));

File get _journalFile =>
    File(p.join(_appDir().path, WifiExportJournalStore.fileName));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_identity_isolation_adv_');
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

  test('two MAC recorders never own each other local copies across startup migration, rotation and switch', () async {
    const bRaw = 'dev-b';
    final saved = _device(_oldId, mac: _macUpper);
    final rotatedA = _device(_newId, mac: _macUpper);
    final deviceB = _device(bRaw, mac: _macBUpper);

    final aId = _newFileId();
    final aPath = _writeLocalOpus(aId, fill: 0x71);
    final bMacId = _newFileId();
    final bMacPath = _writeLocalOpus(bMacId, fill: 0x72);
    final bRawId = _newFileId();
    final bRawPath = _writeLocalOpus(bRawId, fill: 0x73);
    final legacyId = _newFileId();
    final legacyPath = _writeLocalOpus(legacyId, fill: 0x74);

    final index = _newIndex();
    await index.load();
    _recordFile(index, aPath, identity: 1, deviceId: _oldId);
    _recordFile(index, bMacPath, identity: 2, deviceId: _macBOwner);
    _recordFile(index, bRawPath, identity: 3, deviceId: bRaw);
    await index.flush();
    final store = _newStore();
    await store.load();

    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      store: store,
      persistedDeviceLoader: () async =>
          (bound: false, device: saved, info: null),
    );
    await _until(
      () => c.activeDevice?.id == _oldId,
      reason: 'persisted device installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await _pump();

    expect(
      index.recordFor(aPath)?.deviceId,
      _macOwner,
      reason: 'the saved unit record migrates to its canonical owner',
    );
    expect(index.recordFor(bMacPath)?.deviceId, _macBOwner);
    expect(
      index.recordFor(bRawPath)?.deviceId,
      bRaw,
      reason: 'another recorder raw-id record is not migrated at this startup',
    );

    final aEntry = _entry(aId);
    final bMacEntry = _entry(bMacId);
    final bRawEntry = _entry(bRawId);
    final legacyEntry = _entry(legacyId);
    c
      ..files = [aEntry, bMacEntry, bRawEntry, legacyEntry]
      ..exportedPaths = [aPath, bMacPath, bRawPath, legacyPath]
      ..localPathsByFileId[aId] = aPath
      ..localPathsByFileId[bMacId] = bMacPath
      ..localPathsByFileId[bRawId] = bRawPath
      ..localPathsByFileId[legacyId] = legacyPath;

    // Recorder A is active.
    expect(c.localCopyView().statusFor(aId), LocalCopyStatus.exact);
    expect(
      c.localCopyView().statusFor(bMacId),
      isNot(LocalCopyStatus.exact),
      reason: 'recorder B recorded copy is never A local copy',
    );
    expect(c.localCopyView().statusFor(bRawId), isNot(LocalCopyStatus.exact));
    expect(
      c.localCopyView().statusFor(legacyId),
      isNot(LocalCopyStatus.exact),
      reason: 'an unrecorded file is not adopted while two recorders are known',
    );
    expect(await c.localExportCopyProblemForTesting(aEntry, aPath), isNull);
    expect(
      await c.localExportCopyProblemForTesting(bMacEntry, bMacPath),
      WifiExportFileStatus.ownershipUnconfirmed,
    );
    expect(
      await c.localExportCopyProblemForTesting(bRawEntry, bRawPath),
      WifiExportFileStatus.ownershipUnconfirmed,
    );
    expect(
      await c.localExportCopyProblemForTesting(legacyEntry, legacyPath),
      WifiExportFileStatus.ownershipUnconfirmed,
    );
    expect(c.hasLocalExportCopyFresh(aId), isTrue);
    expect(c.hasLocalExportCopyFresh(bMacId), isFalse);
    expect(await c.hasCompleteLocalExportCopy(aId), isTrue);
    expect(await c.hasCompleteLocalExportCopy(bMacId), isFalse);

    // Same-MAC rotation of recorder A keeps the ownership matrix.
    unawaited(c.connect(rotatedA));
    await _until(() => c.connected, reason: 'rotated A connected');
    await c.settleOwnershipMigrationsForTesting();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await _pump();
    expect(c.activeDevice?.id, _newId);
    expect(index.recordFor(aPath)?.deviceId, _macOwner);
    expect(index.recordFor(bMacPath)?.deviceId, _macBOwner);
    expect(index.recordFor(bRawPath)?.deviceId, bRaw);
    expect(c.localCopyView().statusFor(aId), LocalCopyStatus.exact);
    expect(c.localCopyView().statusFor(bMacId), isNot(LocalCopyStatus.exact));

    // Switch to recorder B (a different MAC): B owns only its own bytes.
    unawaited(c.connect(deviceB));
    await _until(
      () => c.connected && c.activeDevice?.id == bRaw,
      reason: 'recorder B connected',
    );
    await c.settleOwnershipMigrationsForTesting();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await _pump();

    expect(index.recordFor(aPath)?.deviceId, _macOwner);
    expect(index.recordFor(bMacPath)?.deviceId, _macBOwner);
    expect(
      index.recordFor(bRawPath)?.deviceId,
      _macBOwner,
      reason:
          'the reappearing device raw id d.id migrates at the verified connect',
    );
    expect(
      c.localCopyView().statusFor(bMacId),
      LocalCopyStatus.exact,
      reason: 'recorder B owns its own byte-exact record',
    );
    expect(
      c.localCopyView().statusFor(bRawId),
      LocalCopyStatus.exact,
      reason: 'the migrated raw-id record is recorder B own copy',
    );
    expect(
      c.localCopyView().statusFor(aId),
      isNot(LocalCopyStatus.exact),
      reason: 'recorder A recording never counts as B local copy',
    );
    expect(c.localCopyView().statusFor(legacyId), isNot(LocalCopyStatus.exact));
    expect(
      await c.localExportCopyProblemForTesting(aEntry, aPath),
      WifiExportFileStatus.ownershipUnconfirmed,
    );
    expect(
      await c.localExportCopyProblemForTesting(bMacEntry, bMacPath),
      isNull,
    );
    expect(
      await c.localExportCopyProblemForTesting(bRawEntry, bRawPath),
      isNull,
    );
    expect(
      await c.localExportCopyProblemForTesting(legacyEntry, legacyPath),
      WifiExportFileStatus.ownershipUnconfirmed,
      reason: 'still two known recorders, so legacy adoption stays closed',
    );
    expect(c.hasLocalExportCopyFresh(aId), isFalse);
    expect(c.hasLocalExportCopyFresh(bMacId), isTrue);
    expect(await c.hasCompleteLocalExportCopy(aId), isFalse);
    expect(await c.hasCompleteLocalExportCopy(bRawId), isTrue);

    await _dropController(c);
  });

  test(
    'a MAC recorder and a MAC-less recorder never own each other local copies',
    () async {
      const bRaw = 'dev-b';
      final saved = _device(_oldId, mac: _macUpper);
      final rotatedA = _device(_newId, mac: _macUpper);
      final macLessB = _device(bRaw);

      final aId = _newFileId();
      final aPath = _writeLocalOpus(aId, fill: 0x75);
      final bId = _newFileId();
      final bPath = _writeLocalOpus(bId, fill: 0x76);

      final index = _newIndex();
      await index.load();
      _recordFile(index, aPath, identity: 1, deviceId: _oldId);
      _recordFile(index, bPath, identity: 2, deviceId: bRaw);
      await index.flush();
      final store = _newStore();
      await store.load();

      final ble = _newBle();
      final c = _controller(
        ble: ble,
        index: index,
        store: store,
        persistedDeviceLoader: () async =>
            (bound: false, device: saved, info: null),
      );
      await _until(
        () => c.activeDevice?.id == _oldId,
        reason: 'persisted device installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await _pump();

      expect(index.recordFor(aPath)?.deviceId, _macOwner);
      expect(
        index.recordFor(bPath)?.deviceId,
        bRaw,
        reason: 'the MAC-less recorder key stays its raw id verbatim',
      );

      final aEntry = _entry(aId);
      final bEntry = _entry(bId);
      c
        ..files = [aEntry, bEntry]
        ..exportedPaths = [aPath, bPath]
        ..localPathsByFileId[aId] = aPath
        ..localPathsByFileId[bId] = bPath;

      expect(c.localCopyView().statusFor(aId), LocalCopyStatus.exact);
      expect(c.localCopyView().statusFor(bId), isNot(LocalCopyStatus.exact));
      expect(
        await c.localExportCopyProblemForTesting(bEntry, bPath),
        WifiExportFileStatus.ownershipUnconfirmed,
      );
      expect(await c.hasCompleteLocalExportCopy(bId), isFalse);

      unawaited(c.connect(macLessB));
      await _until(
        () => c.connected && c.activeDevice?.id == bRaw,
        reason: 'MAC-less recorder connected',
      );
      await c.settleOwnershipMigrationsForTesting();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await _pump();

      expect(index.recordFor(aPath)?.deviceId, _macOwner);
      expect(index.recordFor(bPath)?.deviceId, bRaw);
      expect(c.localCopyView().statusFor(bId), LocalCopyStatus.exact);
      expect(
        c.localCopyView().statusFor(aId),
        isNot(LocalCopyStatus.exact),
        reason: 'recorder A recording is never the MAC-less recorder copy',
      );
      expect(await c.localExportCopyProblemForTesting(bEntry, bPath), isNull);
      expect(
        await c.localExportCopyProblemForTesting(aEntry, aPath),
        WifiExportFileStatus.ownershipUnconfirmed,
      );
      expect(c.hasLocalExportCopyFresh(aId), isFalse);
      expect(c.hasLocalExportCopyFresh(bId), isTrue);

      // Back to recorder A under a rotated UUID: B's raw id stays B's key.
      unawaited(c.connect(rotatedA));
      await _until(
        () => c.connected && c.activeDevice?.id == _newId,
        reason: 'rotated A reconnected',
      );
      await c.settleOwnershipMigrationsForTesting();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await _pump();

      expect(index.recordFor(aPath)?.deviceId, _macOwner);
      expect(
        index.recordFor(bPath)?.deviceId,
        bRaw,
        reason: 'switching back never rewrites the MAC-less recorder key',
      );
      expect(c.localCopyView().statusFor(aId), LocalCopyStatus.exact);
      expect(c.localCopyView().statusFor(bId), isNot(LocalCopyStatus.exact));
      expect(c.hasLocalExportCopyFresh(bId), isFalse);

      await _dropController(c);
    },
  );

  test('imposter same-MAC peripheral leaves delete state and reset notice intact; verified rotation keeps them', () async {
    final saved = _device(_oldId, mac: _macUpper, bound: true);
    final rotated = _device(_newId, mac: _macUpper, bound: true);
    final info = DeviceInfoModel(
      serialNumber: 'SN-A',
      firmwareVersion: '01.23',
      battery: 50,
    );
    await _seedBoundDevice(saved, info);
    final index = _newIndex();
    await index.load();
    final store = _newStore();
    await store.load();

    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      store: store,
      persistedDeviceLoader: DeviceStore.load,
    );
    await _until(
      () => c.activeDevice?.id == _oldId,
      reason: 'saved unit installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    await _pump();

    // Record a reset success notice while online.
    final l = AppL10n.current;
    ble.connectedFlag = true;
    c
      ..connected = true
      ..encryptReady = true
      ..phase = AppPhase.ready;
    await c.resetDevice();
    ble.emitResetAck();
    await _pump();
    expect(
      c.currentDeviceActionMessage,
      l.statusDeviceResetDone,
      reason: 'precondition: the reset notice is visible for the saved unit',
    );

    // Pending delete candidate, offline claims and status entry for the
    // saved unit (owner is canonical already: saved device carries the MAC).
    final takeFileId = _newFileId();
    final opusPath = _root.exportPath(takeFileId);
    final id2 = _newFileId();
    final entry2 = _entry(id2);
    c
      ..autoDeleteDeviceRecordings = true
      ..files = [entry2];
    c.seedPendingDeviceDeleteForTesting(
      fileId: takeFileId,
      opusPath: opusPath,
      deleteWritten: true,
    );
    c.seedOfflineDeleteClaimForTesting(
      fileId: takeFileId,
      opusPath: opusPath,
      manifestBytes: entry2.payloadBytes,
    );
    c.seedOfflineDeleteClaimForTesting(
      fileId: id2,
      opusPath: _root.exportPath(id2),
      manifestBytes: entry2.payloadBytes + 1,
    );
    await c.completeOfflineDeleteClaimsForTesting(<int>{id2});
    expect(c.deviceDeleteStatusForFileId(id2)?.stage, DeviceDeleteStage.kept);
    expect(
      c.deviceDeleteStatusForFileId(id2)?.reason,
      DeviceDeleteReason.manifestStale,
    );
    expect(c.offlineDeleteClaimCount, 1);
    expect(c.pendingDeviceDeleteIds, contains(takeFileId));

    // Go offline so a scan batch can auto-connect the rotated advert.
    ble.connectedFlag = false;
    c
      ..connected = false
      ..encryptReady = false
      ..phase = AppPhase.idle;

    // Imposter: same MAC, other serial. The serial gate rejects the link.
    ble.infoSerialNumber = 'SN-B';
    ble.emitScan(<ScannedDevice>[rotated]);
    await _until(
      () => c.errorMessage == M.deviceSerialMismatch.text(AppL10n.current),
      reason: 'serial mismatch rejected',
    );
    await _until(() => c.phase == AppPhase.idle, reason: 'mismatch teardown');
    await _pump();
    await c.devicePersistenceIdle;
    await _pump();

    expect(c.connected, isFalse);
    expect(c.activeDevice?.id, _oldId);
    expect(c.lastKnownDevice?.id, _oldId);
    expect(
      c.pendingDeviceDeleteIds,
      contains(takeFileId),
      reason: 'the imposter never disturbs the pending delete candidate',
    );
    expect(
      c.offlineDeleteClaimCount,
      1,
      reason: 'the imposter never drops the offline claim',
    );
    expect(
      c.deviceDeleteStatusForFileId(id2)?.stage,
      DeviceDeleteStage.kept,
      reason: 'the imposter never hides the delete decision',
    );
    expect(
      c.currentDeviceActionMessage,
      l.statusDeviceResetDone,
      reason: 'the imposter never hides the reset notice',
    );
    final afterMismatch = _readJson(_root.deviceFile);
    final savedDevice = afterMismatch?['device'];
    expect(savedDevice is Map ? savedDevice['id'] : null, _oldId);
    expect(afterMismatch?['infoDeviceId'], _oldId);
    final savedInfo = afterMismatch?['info'];
    expect(savedInfo is Map ? savedInfo['serialNumber'] : null, 'SN-A');

    // Verified rotation: a fresh device_info matches the saved serial. The
    // mismatch teardown marked the link as an explicit disconnect, so the
    // user reconnects the unit explicitly.
    ble.infoSerialNumber = 'SN-A';
    unawaited(c.connect(rotated));
    await _until(
      () => c.connected && c.activeDevice?.id == _newId,
      reason: 'verified rotation connected',
    );
    await c.settleOwnershipMigrationsForTesting();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await TakeIdentityStore.debugDrainPendingWrites();
    await _pump();
    await c.devicePersistenceIdle;
    await _pump();

    expect(
      c.pendingDeviceDeleteIds,
      contains(takeFileId),
      reason: 'a verified rotation keeps the pending delete candidate',
    );
    expect(
      c.offlineDeleteClaimCount,
      1,
      reason: 'a verified rotation keeps the offline claim',
    );
    expect(
      c.deviceDeleteStatusForFileId(id2)?.stage,
      DeviceDeleteStage.kept,
      reason: 'a verified rotation keeps the delete decision',
    );
    expect(
      c.deviceDeleteStatusForFileId(id2)?.reason,
      DeviceDeleteReason.manifestStale,
    );
    expect(
      c.currentDeviceActionMessage,
      l.statusDeviceResetDone,
      reason: 'a verified rotation keeps the reset notice',
    );

    await _dropController(c);
  });

  test('learning the MAC on the same raw id keeps in-memory delete state created under the raw id', () async {
    final saved = _device(_oldId); // saved without a usable MAC
    final index = _newIndex();
    await index.load();
    final store = _newStore();
    await store.load();

    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      store: store,
      persistedDeviceLoader: () async =>
          (bound: true, device: saved, info: null),
    );
    await _until(
      () => c.activeDevice?.id == _oldId,
      reason: 'persisted MAC-less device installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    await _pump();

    final f1 = _newFileId();
    final path1 = _writeLocalOpus(f1, fill: 0x81);
    final f2 = _newFileId();
    final path2 = _writeLocalOpus(f2, fill: 0x82);
    final entry1 = _entry(f1);
    final entry2 = _entry(f2);
    const token1 = 190811;
    _recordFile(index, path1, identity: 1, deviceId: _oldId);
    await index.flush();
    store.record(
      TakeIdentity(
        token: token1,
        fileId: f1,
        owner: TakeOwner.app,
        phase: TakePhase.finalized,
        startedAt: DateTime.utc(2026, 1, 1, 12),
        updatedAt: DateTime.utc(2026, 1, 1, 12),
        deviceSerial: _oldId,
        exactPath: path1,
      ),
    );
    await store.flush();

    c
      ..autoDeleteDeviceRecordings = true
      ..files = [entry1, entry2]
      ..exportedPaths = [path1, path2]
      ..localPathsByFileId[f1] = path1
      ..localPathsByFileId[f2] = path2;
    c.seedPendingDeviceDeleteForTesting(
      fileId: f1,
      opusPath: path1,
      deleteWritten: true,
    );
    c.seedOfflineDeleteClaimForTesting(
      fileId: f1,
      opusPath: path1,
      manifestBytes: entry1.payloadBytes,
    );
    c.seedOfflineDeleteClaimForTesting(
      fileId: f2,
      opusPath: path2,
      manifestBytes: entry2.payloadBytes + 1,
    );
    await c.completeOfflineDeleteClaimsForTesting(<int>{f2});
    expect(
      c.deviceDeleteStatusForFileId(f2)?.stage,
      DeviceDeleteStage.kept,
      reason: 'precondition: the decision is visible for the raw owner',
    );
    expect(c.offlineDeleteClaimCount, 1);
    expect(c.pendingDeviceDeleteIds, contains(f1));

    // Same raw id advertises a usable MAC for the first time.
    ble.emitScan(<ScannedDevice>[_device(_oldId, mac: _macUpper, bound: true)]);
    await _until(
      () => c.activeDevice?.macAddress != null,
      reason: 'the MAC-learned advertisement is adopted',
    );
    await c.settleOwnershipMigrationsForTesting();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await TakeIdentityStore.debugDrainPendingWrites();
    await _pump();

    expect(
      index.recordFor(path1)?.deviceId,
      _macOwner,
      reason:
          'precondition: the same-unit owner flipped to the canonical MAC key',
    );
    expect(store.identityForToken(token1)?.deviceSerial, _macOwner);

    expect(
      c.deviceDeleteStatusForFileId(f2)?.stage,
      DeviceDeleteStage.kept,
      reason:
          'learning the MAC of the same unit must keep the delete decision '
          'created under its raw id',
    );
    await c.completeOfflineDeleteClaimsForTesting(const <int>{});
    expect(
      c.offlineDeleteClaimCount,
      1,
      reason:
          'the claim created under the raw id belongs to the same unit and '
          'must not be dropped as another device',
    );

    await _dropController(c);
  });

  test('disabled provenance index and take store migrate in memory only and write nothing', () async {
    final saved = _device(_oldId, mac: _macUpper);
    final index = ExportProvenanceIndex(
      enabled: false,
      debugFile: _provenanceFile,
    );
    _indexes.add(index);
    await index.load();
    final store = TakeIdentityStore(enabled: false, debugFile: _takeFile);
    _stores.add(store);
    await store.load();

    final id = _newFileId();
    final path = _writeLocalOpus(id, fill: 0xa1);
    _recordFile(index, path, identity: 1, deviceId: _oldId);
    expect(index.recordFor(path)?.deviceId, _oldId);
    expect(_provenanceFile.existsSync(), isFalse);

    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      store: store,
      persistedDeviceLoader: () async =>
          (bound: false, device: saved, info: null),
    );
    await _until(
      () => c.activeDevice?.id == _oldId,
      reason: 'persisted device installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await TakeIdentityStore.debugDrainPendingWrites();
    await _pump();

    expect(
      index.recordFor(path)?.deviceId,
      _macOwner,
      reason: 'a disabled index migrates in memory',
    );
    expect(
      _provenanceFile.existsSync(),
      isFalse,
      reason: 'a disabled index writes nothing',
    );
    expect(
      _takeFile.existsSync(),
      isFalse,
      reason: 'a disabled take store writes nothing',
    );
    expect(
      _journalFile.existsSync(),
      isFalse,
      reason: 'a startup migration with no journal writes nothing',
    );

    await _dropController(c);
  });

  test('a load-failed provenance index blocks every in-session migration and keeps the failed key', () async {
    await _provenanceFile.parent.create(recursive: true);
    await _provenanceFile.writeAsString(
      '{not a provenance document',
      flush: true,
    );
    final index = _newIndex();
    await index.load();
    expect(index.loadFailed, isTrue);

    final store = _newStore();
    await store.load();
    const token = 190931;
    final takeId = _newFileId();
    final takePath = _writeLocalOpus(takeId, fill: 0xb1);
    store.record(_takeRow(token: token, fileId: takeId, deviceSerial: _oldId));
    await store.flush();
    final takeBytes = _takeFile.readAsBytesSync();
    final journalId = _newFileId();
    await _seedJournal(fileId: journalId, deviceId: _oldId);
    final journalBytes = _journalFile.readAsBytesSync();

    final saved = _device(_oldId, mac: _macUpper);
    final rotated = _device(_newId, mac: _macUpper);
    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      store: store,
      persistedDeviceLoader: () async =>
          (bound: false, device: saved, info: null),
    );
    await _until(
      () => c.activeDevice?.id == _oldId,
      reason: 'persisted device installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    await _pump();

    expect(
      store.identityForToken(token)?.deviceSerial,
      _oldId,
      reason: 'startup migration refuses a failed provenance load',
    );
    expect(_takeFile.readAsBytesSync(), equals(takeBytes));
    expect(_journalFile.readAsBytesSync(), equals(journalBytes));

    // In-session trigger: connect the same-MAC rotated unit.
    unawaited(c.connect(rotated));
    await _until(() => c.connected, reason: 'rotated unit connects');
    await c.settleOwnershipMigrationsForTesting();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await TakeIdentityStore.debugDrainPendingWrites();
    await _pump();

    expect(
      store.identityForToken(token)?.deviceSerial,
      _oldId,
      reason: 'a failed provenance load blocks the in-session migration too',
    );
    expect(
      _takeFile.readAsBytesSync(),
      equals(takeBytes),
      reason: 'the healthy take store stays byte-unchanged',
    );
    expect(
      _journalFile.readAsBytesSync(),
      equals(journalBytes),
      reason: 'the journal stays byte-unchanged',
    );
    expect(_journalOwnerOnDisk(), _oldId);

    await c.refreshPendingWifiExportForTesting();
    await _pump();
    expect(
      c.hasPendingWifiExport,
      isFalse,
      reason: 'the raw-bound journal is not claimed by the canonical owner',
    );
    expect(
      index.recordFor(takePath),
      isNull,
      reason: 'nothing is recorded in the failed index',
    );

    // A second trigger does not retry the refused migration.
    unawaited(c.connect(_device('uuid-third', mac: _macUpper)));
    await _until(
      () => c.connected && c.activeDevice?.id == 'uuid-third',
      reason: 'second same-MAC connect completes',
    );
    await c.settleOwnershipMigrationsForTesting();
    await TakeIdentityStore.debugDrainPendingWrites();
    await _pump();
    expect(store.identityForToken(token)?.deviceSerial, _oldId);
    expect(_takeFile.readAsBytesSync(), equals(takeBytes));
    expect(_journalFile.readAsBytesSync(), equals(journalBytes));

    await _dropController(c);
  });

  test('an unsettled or failed persisted-device load blocks in-session migration without crashing', () async {
    // Variant (a): the persisted-device loader hangs while connect succeeds.
    {
      final index = _newIndex();
      await index.load();
      final id = _newFileId();
      final path = _writeLocalOpus(id, fill: 0x91);
      _recordFile(index, path, identity: 1, deviceId: _newId);
      await index.flush();
      final store = _newStore();
      await store.load();
      const token = 190941;
      store.record(_takeRow(token: token, fileId: id, deviceSerial: _newId));
      await store.flush();

      final ble = _newBle();
      final pending = Completer<PersistedDeviceState>();
      final c = _controller(
        ble: ble,
        index: index,
        store: store,
        persistedDeviceLoader: () => pending.future,
      );
      unawaited(c.connect(_device(_newId, mac: _macUpper)));
      await _until(
        () => c.connected,
        reason: 'connect completes while the persisted load is unsettled',
      );
      await _pump();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await _pump();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await TakeIdentityStore.debugDrainPendingWrites();

      expect(
        index.recordFor(path)?.deviceId,
        _newId,
        reason:
            'an unsettled persisted-device load blocks the connect migration',
      );
      expect(store.identityForToken(token)?.deviceSerial, _newId);

      await _dropController(c);
      pending.complete((bound: false, device: null, info: null));
      await _pump();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await _pump();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await TakeIdentityStore.debugDrainPendingWrites();
      expect(
        index.recordFor(path)?.deviceId,
        _newId,
        reason:
            'a disposed controller migrates nothing when the load settles late',
      );
      expect(store.identityForToken(token)?.deviceSerial, _newId);
    }

    await _tearDownScenario();

    // Variant (b): the persisted-device loader throws.
    {
      final index = _newIndex();
      await index.load();
      final id = _newFileId();
      final path = _writeLocalOpus(id, fill: 0x92);
      _recordFile(index, path, identity: 1, deviceId: _newId);
      await index.flush();
      final store = _newStore();
      await store.load();
      const token = 190942;
      store.record(_takeRow(token: token, fileId: id, deviceSerial: _newId));
      await store.flush();

      final ble = _newBle();
      final c = _controller(
        ble: ble,
        index: index,
        store: store,
        persistedDeviceLoader: () async =>
            throw StateError('persisted device unreadable'),
      );
      await _pump();
      unawaited(c.connect(_device(_newId, mac: _macUpper)));
      await _until(
        () => c.connected,
        reason: 'connect survives a failed persisted-device load',
      );
      await _pump();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await _pump();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await TakeIdentityStore.debugDrainPendingWrites();

      expect(
        index.recordFor(path)?.deviceId,
        _newId,
        reason:
            'a failed persisted-device load blocks the in-session migration',
      );
      expect(store.identityForToken(token)?.deviceSerial, _newId);

      await _dropController(c);
    }
  });

  test(
    'disposing during the serial gate migrates nothing and writes nothing',
    () async {
      final saved = _device(_oldId, mac: _macUpper, bound: true);
      final info = DeviceInfoModel(
        serialNumber: 'SN-A',
        firmwareVersion: '01.23',
        battery: 50,
      );
      await _seedBoundDevice(saved, info);
      final index = _newIndex();
      await index.load();
      final store = _newStore();
      await store.load();
      final ble = _newBle()..infoSerialNumber = 'SN-A';
      final c = _controller(
        ble: ble,
        index: index,
        store: store,
        persistedDeviceLoader: DeviceStore.load,
        reconnectSerialVerifyTimeout: const Duration(seconds: 3),
      );
      await _until(
        () => c.activeDevice?.id == _oldId,
        reason: 'saved unit installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      await _pump();

      final id = _newFileId();
      final path = _writeLocalOpus(id, fill: 0x93);
      _recordFile(index, path, identity: 1, deviceId: _newId);
      await index.flush();
      const token = 190951;
      store.record(_takeRow(token: token, fileId: id, deviceSerial: _newId));
      await store.flush();
      final provBytes = _provenanceFile.readAsBytesSync();
      final takeBytes = _takeFile.readAsBytesSync();

      final gate = Completer<void>();
      _gates.add(gate);
      ble.deviceInfoGate = gate;
      ble.emitScan(<ScannedDevice>[
        _device(_newId, mac: _macUpper, bound: true),
      ]);
      await _until(
        () => ble.getInfoWrites == 1,
        reason: 'serial gate requested device_info',
      );
      expect(c.phase, AppPhase.connecting);

      _controllers.remove(c);
      c.dispose();
      gate.complete();
      await _pump();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await _pump();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await TakeIdentityStore.debugDrainPendingWrites();

      expect(c.connected, isFalse);
      expect(
        index.recordFor(path)?.deviceId,
        _newId,
        reason: 'disposing during the serial gate migrates nothing',
      );
      expect(store.identityForToken(token)?.deviceSerial, _newId);
      expect(_provenanceFile.readAsBytesSync(), equals(provBytes));
      expect(_takeFile.readAsBytesSync(), equals(takeBytes));
    },
  );

  test('unusable MAC values never link two raw ids and keep no-MAC raw keys verbatim', () async {
    // Variant (a): two raw ids advertising the same all-zero MAC.
    {
      final saved = _device('dev-zero', mac: '00:00:00:00:00:00', bound: true);
      final other = _device(
        'dev-zero-2',
        mac: '00:00:00:00:00:00',
        bound: true,
      );
      final id = _newFileId();
      final path = _writeLocalOpus(id, fill: 0xd1);
      final index = _newIndex();
      await index.load();
      _recordFile(index, path, identity: 1, deviceId: 'dev-zero');
      await index.flush();
      final store = _newStore();
      await store.load();

      final ble = _newBle();
      final c = _controller(
        ble: ble,
        index: index,
        store: store,
        persistedDeviceLoader: () async =>
            (bound: true, device: saved, info: null),
      );
      await _until(
        () => c.activeDevice?.id == 'dev-zero',
        reason: 'all-zero MAC device installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await _pump();

      expect(
        index.recordFor(path)?.deviceId,
        'dev-zero',
        reason: 'an all-zero MAC is unusable, so the raw id stays verbatim',
      );
      final entry = _entry(id);
      c
        ..files = [entry]
        ..exportedPaths = [path]
        ..localPathsByFileId[id] = path;
      expect(await c.localExportCopyProblemForTesting(entry, path), isNull);

      ble.emitScan(<ScannedDevice>[other]);
      await _pump();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await _pump();
      expect(
        ble.connectCalls,
        0,
        reason: 'two raw ids sharing an all-zero MAC are never one unit',
      );
      expect(c.lastKnownDevice?.id, 'dev-zero');
      expect(c.activeDevice?.id, 'dev-zero');
      expect(index.recordFor(path)?.deviceId, 'dev-zero');
      await _dropController(c);
    }

    await _tearDownScenario();

    // Variant (b): two raw ids sharing a short/garbage MAC.
    {
      final saved = _device('dev-g', mac: 'aa:bb', bound: true);
      final other = _device('dev-g2', mac: 'aa:bb', bound: true);
      final id = _newFileId();
      final path = _writeLocalOpus(id, fill: 0xd2);
      final index = _newIndex();
      await index.load();
      _recordFile(index, path, identity: 1, deviceId: 'dev-g');
      await index.flush();
      final store = _newStore();
      await store.load();

      final ble = _newBle();
      final c = _controller(
        ble: ble,
        index: index,
        store: store,
        persistedDeviceLoader: () async =>
            (bound: true, device: saved, info: null),
      );
      await _until(
        () => c.activeDevice?.id == 'dev-g',
        reason: 'garbage MAC device installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await _pump();
      expect(index.recordFor(path)?.deviceId, 'dev-g');

      ble.emitScan(<ScannedDevice>[other]);
      await _pump();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await _pump();
      expect(
        ble.connectCalls,
        0,
        reason: 'a garbage MAC never matches two different raw ids',
      );
      expect(c.lastKnownDevice?.id, 'dev-g');
      expect(index.recordFor(path)?.deviceId, 'dev-g');
      await _dropController(c);
    }

    await _tearDownScenario();

    // Variant (c): a MAC-less recorder keeps its raw-id key byte-identical,
    // including for a new export recorded by the controller.
    {
      final saved = _device('dev-a');
      final id = _newFileId();
      final path = _writeLocalOpus(id, fill: 0xd3);
      final index = _newIndex();
      await index.load();
      _recordFile(index, path, identity: 1, deviceId: 'dev-a');
      await index.flush();
      final store = _newStore();
      await store.load();

      final newId = _newFileId();
      final newPath = _root.exportPath(newId);
      final pull = _FakePull(
        onPull: (file) async {
          await _root.exportsDir.create(recursive: true);
          File(newPath)
              .writeAsBytesSync(List<int>.filled(160, 0xd4), flush: true);
          return newPath;
        },
      );
      final ble = _newBle();
      final c = _controller(
        ble: ble,
        index: index,
        store: store,
        blePull: pull,
        persistedDeviceLoader: () async =>
            (bound: false, device: saved, info: null),
      );
      await _until(
        () => c.activeDevice?.id == 'dev-a',
        reason: 'MAC-less device installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await _pump();

      expect(
        index.recordFor(path)?.deviceId,
        'dev-a',
        reason: 'a MAC-less saved device never triggers a mac: key',
      );
      final entry = _entry(id);
      c
        ..files = [entry]
        ..exportedPaths = [path]
        ..localPathsByFileId[id] = path;
      expect(await c.localExportCopyProblemForTesting(entry, path), isNull);

      ble.connectedFlag = true;
      c
        ..connected = true
        ..encryptReady = true
        ..phase = AppPhase.ready;
      final newEntry = _entry(newId);
      c.files = [entry, newEntry];
      await c.downloadFileOverBle(newEntry);
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await _pump();

      expect(c.localPathFor(newId), newPath);
      expect(
        index.recordFor(newPath)?.deviceId,
        'dev-a',
        reason: 'a new export from the MAC-less recorder is keyed by its raw id verbatim',
      );
      await _dropController(c);
    }
  });

  test(
    'mixed MAC styles normalise to one canonical key and match the same unit',
    () async {
      final saved = _device(
        'style-old',
        mac: ' 00-7F:1d-3E 5b-97 ',
        bound: true,
      );
      final rotated = _device(
        'style-new',
        mac: '00:7f:1D:3E:5B:97',
        bound: true,
      );
      final oldRecId = _newFileId();
      final oldRecPath = _writeLocalOpus(oldRecId, fill: 0xe1);
      final newRecId = _newFileId();
      final newRecPath = _writeLocalOpus(newRecId, fill: 0xe2);
      final index = _newIndex();
      await index.load();
      _recordFile(index, oldRecPath, identity: 1, deviceId: 'style-old');
      _recordFile(index, newRecPath, identity: 2, deviceId: 'style-new');
      await index.flush();
      final store = _newStore();
      await store.load();

      final ble = _newBle();
      final gate = Completer<void>();
      _gates.add(gate);
      ble.connectGate = gate;
      final c = _controller(
        ble: ble,
        index: index,
        store: store,
        persistedDeviceLoader: () async =>
            (bound: true, device: saved, info: null),
      );
      await _until(
        () => c.activeDevice?.id == 'style-old',
        reason: 'styled MAC device installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await _pump();

      expect(
        index.recordFor(oldRecPath)?.deviceId,
        _macOwner,
        reason:
            'dashes, mixed case and whitespace normalise to one canonical key',
      );
      expect(
        index.recordFor(newRecPath)?.deviceId,
        'style-new',
        reason: 'the rotated raw id is not migrated before a match',
      );

      ble.emitScan(<ScannedDevice>[rotated]);
      await _until(
        () => c.activeDevice?.id == 'style-new',
        reason: 'normalised MAC matches the rotated advertisement',
      );
      await c.settleOwnershipMigrationsForTesting();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await _pump();

      expect(
        ble.connectCalls,
        1,
        reason: 'colon-style advert matches the dash-style saved MAC',
      );
      expect(
        index.recordFor(newRecPath)?.deviceId,
        _macOwner,
        reason: 'the matched rotated raw id migrates to the same canonical key',
      );
      final oldEntry = _entry(oldRecId);
      final newEntry = _entry(newRecId);
      c
        ..files = [oldEntry, newEntry]
        ..exportedPaths = [oldRecPath, newRecPath]
        ..localPathsByFileId[oldRecId] = oldRecPath
        ..localPathsByFileId[newRecId] = newRecPath;
      expect(
        await c.localExportCopyProblemForTesting(oldEntry, oldRecPath),
        isNull,
      );
      expect(
        await c.localExportCopyProblemForTesting(newEntry, newRecPath),
        isNull,
      );
      expect(c.localCopyView().statusFor(oldRecId), LocalCopyStatus.exact);
      expect(c.localCopyView().statusFor(newRecId), LocalCopyStatus.exact);

      await _dropController(c);
      gate.complete();
      await _pump();
    },
  );

  test('pre-upgrade raw-id journal, take row and provenance migrate at startup and stay usable; another recorder rows stay untouched', () async {
    final saved = _device(_oldId, mac: _macUpper);
    final index = _newIndex();
    await index.load();
    final provId = _newFileId();
    final provPath = _writeLocalOpus(provId, fill: 0xc1);
    final otherProvId = _newFileId();
    final otherProvPath = _writeLocalOpus(otherProvId, fill: 0xc2);
    _recordFile(index, provPath, identity: 1, deviceId: _oldId);
    _recordFile(index, otherProvPath, identity: 2, deviceId: 'dev-other');
    await index.flush();
    final store = _newStore();
    await store.load();
    const token = 190961;
    final takeId = _newFileId();
    store.record(
      _takeRow(
        token: token,
        fileId: takeId,
        deviceSerial: _oldId,
        phase: TakePhase.paused,
      ),
    );
    const otherToken = 190962;
    store.record(
      _takeRow(
        token: otherToken,
        fileId: otherProvId,
        deviceSerial: 'dev-other',
        phase: TakePhase.finalized,
      ),
    );
    await store.flush();
    final journalId = _newFileId();
    await _seedJournal(fileId: journalId, deviceId: _oldId);

    final ble = _newBle();
    final c = _controller(
      ble: ble,
      index: index,
      store: store,
      persistedDeviceLoader: () async =>
          (bound: false, device: saved, info: null),
    );
    await _until(
      () => c.activeDevice?.id == _oldId,
      reason: 'persisted device installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await TakeIdentityStore.debugDrainPendingWrites();
    await _pump();

    expect(index.recordFor(provPath)?.deviceId, _macOwner);
    expect(_provenanceOwnerOnDisk(provPath), _macOwner);
    expect(store.identityForToken(token)?.deviceSerial, _macOwner);
    expect(store.identityForToken(token)?.phase, TakePhase.paused);
    expect(_takeSerialOnDisk(token), _macOwner);
    expect(_takePhaseOnDisk(token), 'paused');
    expect(store.latestResumableAppTake()?.token, token);
    expect(_journalOwnerOnDisk(), _macOwner);

    await c.refreshPendingWifiExportForTesting();
    await _pump();
    expect(
      c.hasPendingWifiExport,
      isTrue,
      reason: 'the migrated pre-upgrade journal is resumable by the canonical owner',
    );

    expect(
      index.recordFor(otherProvPath)?.deviceId,
      'dev-other',
      reason: 'another recorder provenance record stays untouched',
    );
    expect(_provenanceOwnerOnDisk(otherProvPath), 'dev-other');
    expect(
      store.identityForToken(otherToken)?.deviceSerial,
      'dev-other',
      reason: 'another recorder take row stays untouched',
    );
    expect(store.identityForToken(otherToken)?.phase, TakePhase.finalized);
    expect(_takeSerialOnDisk(otherToken), 'dev-other');

    await _dropController(c);
  });
}

// ── helpers ──────────────────────────────────────────────────────────────

int _fileIdCounter = 0;

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 6000 + _fileIdCounter++;
}

OfflineFileEntry _entry(int fileId) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: OfflineFileEntry.listUnitsPerFrame,
);

ScannedDevice _device(
  String id, {
  String? mac,
  bool bound = false,
  int rssi = -40,
}) => ScannedDevice(
  id: id,
  name: 'soundcore Work',
  rssi: rssi,
  macAddress: mac,
  productCode: 'D3200',
  isBoundAdvertised: bound,
  isD3200: true,
);

Future<void> _seedBoundDevice(
  ScannedDevice device,
  DeviceInfoModel info,
) async {
  await _root.deviceFile.parent.create(recursive: true);
  await DeviceStore.save(
    bound: true,
    device: device,
    info: info,
    infoDeviceId: device.id,
  );
}

_ProbeBle _newBle() {
  final ble = _ProbeBle();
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
  required _ProbeBle ble,
  required ExportProvenanceIndex index,
  TakeIdentityStore? store,
  WifiExportService? wifi,
  BleFilePull? blePull,
  required PersistedDeviceLoader persistedDeviceLoader,
  Duration reconnectSerialVerifyTimeout = const Duration(seconds: 6),
}) {
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    wifi:
        wifi ??
        WifiExportService(
          blePackets: ble.packets,
          bleWrite: (_) async {},
          journal: WifiExportJournalStore(),
          fileDoneGrace: Duration.zero,
        ),
    exportProvenance: index,
    takeIdentityStore: store,
    blePull: blePull,
    audioProfileSink: (_) async {},
    persistedDeviceLoader: persistedDeviceLoader,
    reconnectSerialVerifyTimeout: reconnectSerialVerifyTimeout,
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
  for (final gate in _gates) {
    if (!gate.isCompleted) gate.complete();
  }
  _gates.clear();
  for (final c in List<RecorderController>.of(_controllers)) {
    _controllers.remove(c);
    try {
      c.dispose();
    } catch (_) {}
  }
  await _pump();
  await ExportProvenanceIndex.debugDrainPendingWrites();
  await TakeIdentityStore.debugDrainPendingWrites();
  for (final ble in List<_ProbeBle>.of(_bles)) {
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
  required String? deviceSerial,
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
    deviceSerial: deviceSerial,
  );
}

String _writeLocalOpus(int fileId, {int fill = 0x11}) {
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
  ExportOrigin origin = ExportOrigin.ble,
  ExportFileRole role = ExportFileRole.opus,
}) {
  final length = File(path).lengthSync();
  final fp = LocalFileFingerprint.capture(path, expectedLength: length);
  if (fp == null) fail('could not fingerprint $path');
  return index.recordVerified(
    path: path,
    role: role,
    origin: origin,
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

Map<String, Object?>? _provenanceRecordOnDisk(String path) {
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

String? _provenanceOwnerOnDisk(String path) =>
    _provenanceRecordOnDisk(path)?['deviceId'] as String?;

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

String? _takeSerialOnDisk(int token) =>
    _takeOnDisk(token)?['deviceSerial'] as String?;

String? _takePhaseOnDisk(int token) => _takeOnDisk(token)?['phase'] as String?;

String? _journalOwnerOnDisk() =>
    _readJson(_journalFile)?['deviceId'] as String?;

Uint8List _deviceInfoRaw({
  required String serialNumber,
  int batteryRaw = 8,
  bool recording = false,
}) {
  final raw = Uint8List(66);
  raw[9] = 0;
  raw[10] = batteryRaw & 0xFF;
  raw[11] = 1;
  raw.setRange(12, 17, ascii.encode('01.23'));
  final sn = ascii.encode(serialNumber.toLowerCase());
  final snLength = sn.length > 16 ? 16 : sn.length;
  raw.setRange(17, 17 + snLength, sn.sublist(0, snLength));
  raw[59] = recording ? 1 : 0;
  return raw;
}

class _FakePull extends BleFilePull {
  _FakePull({required this.onPull})
    : super(
        packets: const Stream<DecodedPacket>.empty(),
        write: (_) async {},
        crypto: DeviceCrypto(),
      );

  final Future<String> Function(OfflineFileEntry file) onPull;

  @override
  Future<String> pullFile(
    OfflineFileEntry file, {
    Duration timeout = const Duration(seconds: 90),
    void Function(int received, int expected)? onProgress,
    void Function()? onTransportStart,
    bool Function()? stillValid,
  }) async {
    onTransportStart?.call();
    final path = await onPull(file);
    onProgress?.call(file.payloadBytes, file.payloadBytes);
    return path;
  }

  @override
  void cancel() {}
}

class _ProbeBle extends FakeBleServiceBase {
  _ProbeBle() : super(connectedFlag: false);

  final StreamController<List<ScannedDevice>> _scanResults =
      StreamController<List<ScannedDevice>>.broadcast();

  int _rx = 0;
  bool _closed = false;

  final List<List<int>> writes = <List<int>>[];
  final DeviceCrypto ecdhDevice = DeviceCrypto();

  String infoSerialNumber = '';
  bool deviceRecording = false;
  bool answerDeviceInfo = true;
  bool suppressDeviceInfo = false;
  Completer<void>? deviceInfoGate;
  Completer<void>? connectGate;
  bool failConnect = false;
  bool answerListRequests = true;

  int connectCalls = 0;
  int disconnectCalls = 0;
  String? connectedId;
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
    connectCalls++;
    connectedId = remoteId;
    final gate = connectGate;
    if (gate != null && !gate.isCompleted) await gate.future;
    if (failConnect) throw StateError('unreachable recorder');
    connectedFlag = true;
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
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
      if (suppressDeviceInfo || !answerDeviceInfo) return;
      unawaited(() async {
        final gate = deviceInfoGate;
        if (gate != null && !gate.isCompleted) await gate.future;
        await Future<void>.delayed(Duration.zero);
        if (_closed || packetController.isClosed || !connectedFlag) return;
        emitDeviceInfo();
      }());
      return;
    }
    if (type == RxCmd.audioType && id == RxCmd.audioControlId) return;
    if (type == RxCmd.transportTypeAlt && id == RxCmd.fileListId) {
      if (!answerListRequests) return;
      Timer.run(() {
        if (_closed || packetController.isClosed) return;
        emitEmptyListPage(alternate: true);
      });
      return;
    }
    if (type == RxCmd.transportType && id == RxCmd.fileListId) {
      if (!answerListRequests) return;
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

  void emitResetAck() {
    _emit(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: RxCmd.deviceInfoType,
        cmdId: RxCmd.resetId,
        payload: Uint8List(0),
      ),
    );
  }

  void emitDeviceInfo() {
    _emit(
      DecodedPacket(
        raw: _deviceInfoRaw(
          serialNumber: infoSerialNumber,
          recording: deviceRecording,
        ),
        statusByte: 1,
        cmdType: RxCmd.deviceInfoType,
        cmdId: RxCmd.deviceInfoId,
        payload: Uint8List(0),
      ),
    );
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
