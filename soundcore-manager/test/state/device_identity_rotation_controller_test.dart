// Canonical device-ownership migration at the controller level.
//
// A recorder is identified by its hardware MAC (`mac:<normalized>`) when one is
// known, and by its raw CoreBluetooth id only as a fallback. Pre-fix provenance
// records, take-journal rows and Wi-Fi journal entries were written under the
// raw id; the controller has to migrate them (startup from the persisted
// device, an un-armed-serial scan match, and a verified connect) while keeping
// same-recorder state and refusing every migration for another serial, another
// MAC or a MAC-less device.
//
// Everything here is offline: a fake `BleService` supplies the scan stream,
// the packet stream, a configurable `device_info` serial and a `connect` that
// can be held open; all files live under an isolated test root.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/realtime_stream.dart';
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
import 'package:anker_recorder/wifi/wifi_export_journal.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

const String _oldId = 'uuid-old';
const String _newId = 'uuid-new';
const String _otherId = 'uuid-other';
const String _macUpper = '00:7F:1D:3E:5B:97';
const String _macOwner = 'mac:00:7f:1d:3e:5b:97';
const String _otherMacUpper = '11:22:33:44:55:66';
const String _otherMacOwner = 'mac:11:22:33:44:55:66';

late AppTestRoot _root;
final List<RecorderController> _controllers = <RecorderController>[];
final List<_FakeBle> _bles = <_FakeBle>[];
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
    _root = await installAppTestRoot('anker_identity_rotation_');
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

  test('startup migrates provenance, take rows and journal from the persisted raw id to mac:', () async {
    final fileId = _newFileId();
    const token = 190001;
    final journalId = _newFileId();
    final path = _writeLocalOpus(fileId, fill: 0x11);

    final ble = _newBle();
    final index = _newIndex();
    await index.load();
    _recordFile(index, path, identity: 1, deviceId: _oldId);
    await index.flush();

    final store = _newStore();
    await store.load();
    store.record(_takeRow(token: token, fileId: fileId, deviceSerial: _oldId));
    await store.flush();

    await _seedJournal(fileId: journalId, deviceId: _oldId);

    final c = _controller(
      ble: ble,
      index: index,
      store: store,
      persistedDeviceLoader: () async =>
          (bound: false, device: _device(_oldId, mac: _macUpper), info: null),
    );
    await _until(
      () => c.activeDevice?.id == _oldId,
      reason: 'persisted device installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await TakeIdentityStore.debugDrainPendingWrites();

    expect(
      _provenanceOwnerOnDisk(path),
      _macOwner,
      reason: 'startup migration rewrites the provenance owner on disk',
    );
    expect(
      store.identityForToken(token)?.deviceSerial,
      _macOwner,
      reason: 'startup migration rewrites the take row owner',
    );
    expect(
      _takeSerialOnDisk(token),
      _macOwner,
      reason: 'the migrated take row persists',
    );
    expect(
      _journalOwnerOnDisk(),
      _macOwner,
      reason: 'startup migration rebinds the journal to the canonical owner',
    );
    expect(index.recordFor(path)?.deviceId, _macOwner);

    final entry = OfflineFileEntry(
      fileId: fileId,
      sizeBytes: OfflineFileEntry.listUnitsPerFrame,
    );
    c.files = [entry];
    c.exportedPaths = [path];
    c.localPathsByFileId[fileId] = path;
    expect(
      c.localCopyView().statusFor(fileId),
      LocalCopyStatus.exact,
      reason: 'the migrated record owns the local copy',
    );
    expect(c.hasLocalExportCopyFresh(fileId), isTrue);
    expect(await c.localExportCopyProblemForTesting(entry, path), isNull);
  });

  test('connect rotation of the bound unit migrates provenance, take rows and journal', () async {
    final oldUnit = _device(_oldId, mac: _macUpper);
    final rotated = _device(_newId, mac: _macUpper);
    final fileIdOld = _newFileId();
    final fileIdNew = _newFileId();
    final pathOld = _writeLocalOpus(fileIdOld, fill: 0x12);
    final pathNew = _writeLocalOpus(fileIdNew, fill: 0x13);
    const tokenOld = 190011;
    const tokenNew = 190012;
    final journalId = _newFileId();

    final ble = _newBle();
    final index = _newIndex();
    await index.load();
    final store = _newStore();
    await store.load();
    final c = _controller(
      ble: ble,
      index: index,
      store: store,
      persistedDeviceLoader: () async =>
          (bound: false, device: oldUnit, info: null),
    );
    await _until(
      () => c.activeDevice?.id == _oldId,
      reason: 'persisted device installed',
    );
    await c.settleOwnershipMigrationsForTesting();

    // Seed after the startup settle so only the in-session trigger can move
    // these rows.
    _recordFile(index, pathOld, identity: 1, deviceId: _oldId);
    _recordFile(index, pathNew, identity: 2, deviceId: _newId);
    await index.flush();
    store.record(
      _takeRow(token: tokenOld, fileId: fileIdOld, deviceSerial: _oldId),
    );
    store.record(
      _takeRow(token: tokenNew, fileId: fileIdNew, deviceSerial: _newId),
    );
    await store.flush();
    await _seedJournal(fileId: journalId, deviceId: _oldId);
    expect(c.connected, isFalse);

    unawaited(c.connect(rotated));
    await _until(() => c.connected, reason: 'connect completes');
    await c.settleOwnershipMigrationsForTesting();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await TakeIdentityStore.debugDrainPendingWrites();

    expect(
      index.recordFor(pathOld)?.deviceId,
      _macOwner,
      reason: 'the old raw-id record moves to the canonical owner',
    );
    expect(
      index.recordFor(pathNew)?.deviceId,
      _macOwner,
      reason: 'the rotated raw-id record moves to the canonical owner',
    );
    expect(_provenanceOwnerOnDisk(pathOld), _macOwner);
    expect(_provenanceOwnerOnDisk(pathNew), _macOwner);
    expect(store.identityForToken(tokenOld)?.deviceSerial, _macOwner);
    expect(store.identityForToken(tokenNew)?.deviceSerial, _macOwner);
    expect(_takeSerialOnDisk(tokenOld), _macOwner);
    expect(_takeSerialOnDisk(tokenNew), _macOwner);
    expect(_journalOwnerOnDisk(), _macOwner);
    expect(c.activeDevice?.id, _newId);

    c.files = [
      OfflineFileEntry(
        fileId: fileIdOld,
        sizeBytes: OfflineFileEntry.listUnitsPerFrame,
      ),
      OfflineFileEntry(
        fileId: fileIdNew,
        sizeBytes: OfflineFileEntry.listUnitsPerFrame,
      ),
    ];
    c.exportedPaths = [pathOld, pathNew];
    c.localPathsByFileId[fileIdOld] = pathOld;
    c.localPathsByFileId[fileIdNew] = pathNew;
    expect(
      c.localCopyView().statusFor(fileIdOld),
      LocalCopyStatus.exact,
      reason: 'the migrated record owns the local copy',
    );
    expect(c.hasLocalExportCopyFresh(fileIdOld), isTrue);
    expect(c.hasLocalExportCopyFresh(fileIdNew), isTrue);
  });

  test('same-MAC rotation keeps pending deletes, claims, statuses and take state (action scope uses the ownership id)', () async {
    final oldUnit = _device(_oldId, mac: _macUpper);
    final rotated = _device(_newId, mac: _macUpper);
    const token = 190021;
    final takeFileId = _newFileId();

    final ble = _newBle();
    final index = _newIndex();
    await index.load();
    final store = _newStore();
    await store.load();
    store.record(
      _takeRow(
        token: token,
        fileId: takeFileId,
        deviceSerial: _oldId,
        phase: TakePhase.paused,
      ),
    );
    await store.flush();

    final c = _controller(
      ble: ble,
      index: index,
      store: store,
      persistedDeviceLoader: () async =>
          (bound: false, device: oldUnit, info: null),
    );
    await _until(
      () => c.activeDevice?.id == _oldId,
      reason: 'persisted device installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    await _pump();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await _pump();

    expect(
      store.identityForToken(token)?.phase,
      TakePhase.paused,
      reason: 'the resumable App take is restored from the store',
    );
    expect(
      store.latestResumableAppTake()?.token,
      token,
      reason: 'the paused App take is the resumable latch',
    );

    final fileId = _newFileId();
    final opusPath = _root.exportPath(fileId);
    final id2 = _newFileId();
    final entry2 = OfflineFileEntry(
      fileId: id2,
      sizeBytes: OfflineFileEntry.listUnitsPerFrame,
    );
    c
      ..autoDeleteDeviceRecordings = true
      ..files = [entry2];
    c.seedPendingDeviceDeleteForTesting(
      fileId: fileId,
      opusPath: opusPath,
      deleteWritten: true,
    );
    c.seedOfflineDeleteClaimForTesting(
      fileId: fileId,
      opusPath: opusPath,
      manifestBytes: entry2.payloadBytes,
    );
    c.seedOfflineDeleteClaimForTesting(
      fileId: id2,
      opusPath: _root.exportPath(id2),
      manifestBytes: entry2.payloadBytes + 1,
    );
    await c.completeOfflineDeleteClaimsForTesting(<int>{id2});

    final statusBefore = c.deviceDeleteStatusForFileId(id2);
    expect(
      statusBefore?.stage,
      DeviceDeleteStage.kept,
      reason: 'the completed claim records a kept status before the rotation',
    );
    expect(statusBefore?.reason, DeviceDeleteReason.manifestStale);
    final claimCountBefore = c.offlineDeleteClaimCount;
    expect(claimCountBefore, 1, reason: 'one claim for the first take remains');
    expect(c.pendingDeviceDeleteIds, contains(fileId));

    final gate = Completer<void>();
    _gates.add(gate);
    ble.connectGate = gate;
    unawaited(c.connect(rotated));
    await Future<void>.delayed(Duration.zero);
    await _pump();

    expect(
      c.activeDevice?.id,
      _newId,
      reason: 'connect has taken over the active slot while it hangs',
    );
    expect(
      c.pendingDeviceDeleteIds,
      contains(fileId),
      reason: 'a same-MAC rotation keeps the pending delete candidate',
    );
    expect(
      c.offlineDeleteClaimCount,
      claimCountBefore,
      reason: 'a same-MAC rotation keeps the offline delete claims',
    );
    final statusAfter = c.deviceDeleteStatusForFileId(id2);
    expect(
      statusAfter?.stage,
      DeviceDeleteStage.kept,
      reason: 'a same-MAC rotation keeps the delete status entry',
    );
    expect(statusAfter?.reason, statusBefore?.reason);

    await TakeIdentityStore.debugDrainPendingWrites();
    await _pump();
    final row = store.identityForToken(token);
    expect(
      row?.phase,
      TakePhase.paused,
      reason: 'a same-MAC rotation must not retire the restored App take',
    );
    expect(
      row?.deviceSerial,
      _macOwner,
      reason: 'the restored take row follows the recorded owner',
    );
    expect(
      store.takes.where((t) => t.phase == TakePhase.interrupted),
      isEmpty,
      reason: 'the take store gained no interrupted row',
    );
    expect(
      store.latestResumableAppTake()?.token,
      token,
      reason: 'the resumable App take latch is intact',
    );
    expect(_takePhaseOnDisk(token), 'paused');

    await _dropController(c);
    gate.complete();
    await _pump();
  });

  test('scan advertisement with a saved serial migrates nothing until the device_info serial matches', () async {
    final saved = _device(_oldId, mac: _macUpper, bound: true);
    final rotated = _device(_newId, mac: _macUpper, bound: true);
    final provId = _newFileId();
    final provPath = _writeLocalOpus(provId, fill: 0x14);
    const token = 190031;
    final takeId = _newFileId();
    final journalId = _newFileId();

    final ble = _newBle();
    final index = _newIndex();
    await index.load();
    final store = _newStore();
    await store.load();
    final c = _controller(
      ble: ble,
      index: index,
      store: store,
      persistedDeviceLoader: () async => (
        bound: true,
        device: saved,
        info: DeviceInfoModel(
          serialNumber: 'SN-A',
          firmwareVersion: '01.23',
          battery: 50,
        ),
      ),
    );
    await _until(
      () => c.activeDevice?.id == _oldId,
      reason: 'persisted device installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    _recordFile(index, provPath, identity: 1, deviceId: _newId);
    await index.flush();
    store.record(_takeRow(token: token, fileId: takeId, deviceSerial: _newId));
    await store.flush();
    await _seedJournal(fileId: journalId, deviceId: _newId);

    final infoGate = Completer<void>();
    _gates.add(infoGate);
    ble
      ..infoSerialNumber = 'SN-A'
      ..deviceInfoGate = infoGate;
    ble.emitScan(<ScannedDevice>[rotated]);
    await _pump();

    expect(
      c.lastKnownDevice?.id,
      _oldId,
      reason: 'an unverified rotated ad must not replace the saved unit as lastKnownDevice',
    );
    expect(
      c.infoForDevice(_oldId)?.serialNumber,
      'SN-A',
      reason: 'the saved info owner stays on the saved unit',
    );
    expect(
      c.activeDevice?.id,
      _newId,
      reason: 'auto-connect targets the rotated candidate',
    );
    expect(
      c.phase,
      AppPhase.connecting,
      reason: 'connect holds for the serial gate',
    );

    await _until(
      () => ble.getInfoWrites == 1,
      reason: 'getDeviceInfo sent after the 300 ms hold',
    );
    expect(
      c.connected,
      isFalse,
      reason: 'not connected before the serial answer',
    );
    expect(
      index.recordFor(provPath)?.deviceId,
      _newId,
      reason: 'the seeded provenance stays on the unverified id',
    );
    expect(store.identityForToken(token)?.deviceSerial, _newId);
    expect(_journalOwnerOnDisk(), _newId);

    infoGate.complete();
    await _until(
      () => c.connected,
      reason: 'verified serial accepts the connection',
    );
    await c.settleOwnershipMigrationsForTesting();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await TakeIdentityStore.debugDrainPendingWrites();

    expect(
      c.lastKnownDevice?.id,
      _newId,
      reason: 'the verified rotation becomes the saved unit',
    );
    expect(index.recordFor(provPath)?.deviceId, _macOwner);
    expect(_provenanceOwnerOnDisk(provPath), _macOwner);
    expect(store.identityForToken(token)?.deviceSerial, _macOwner);
    expect(_takeSerialOnDisk(token), _macOwner);
    expect(_journalOwnerOnDisk(), _macOwner);
  });

  test(
    'a same-MAC peripheral with another serial never migrates (serial gate)',
    () async {
      final saved = _device(_oldId, mac: _macUpper, bound: true);
      final rotated = _device(_newId, mac: _macUpper, bound: true);
      final provId = _newFileId();
      final provPath = _writeLocalOpus(provId, fill: 0x15);
      const token = 190041;
      final takeId = _newFileId();
      final journalId = _newFileId();

      final ble = _newBle();
      final index = _newIndex();
      await index.load();
      final store = _newStore();
      await store.load();
      final c = _controller(
        ble: ble,
        index: index,
        store: store,
        persistedDeviceLoader: () async => (
          bound: true,
          device: saved,
          info: DeviceInfoModel(
            serialNumber: 'SN-A',
            firmwareVersion: '01.23',
            battery: 50,
          ),
        ),
      );
      await _until(
        () => c.activeDevice?.id == _oldId,
        reason: 'persisted device installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      _recordFile(index, provPath, identity: 1, deviceId: _newId);
      await index.flush();
      store.record(
        _takeRow(token: token, fileId: takeId, deviceSerial: _newId),
      );
      await store.flush();
      await _seedJournal(fileId: journalId, deviceId: _newId);

      ble.infoSerialNumber = 'SN-B';
      ble.emitScan(<ScannedDevice>[rotated]);
      await _until(
        () => c.errorMessage == M.deviceSerialMismatch.text(AppL10n.current),
        reason: 'serial mismatch rejected',
      );
      await _pump();

      expect(c.connected, isFalse);
      expect(
        c.activeDevice?.id,
        _oldId,
        reason:
            'a rejected same-MAC peripheral never becomes the active device',
      );
      expect(
        c.lastKnownDevice?.id,
        _oldId,
        reason: 'the saved unit stays the last-known device',
      );
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await TakeIdentityStore.debugDrainPendingWrites();
      expect(
        index.recordFor(provPath)?.deviceId,
        _newId,
        reason: 'the rejected peripheral record is never migrated',
      );
      expect(_provenanceOwnerOnDisk(provPath), _newId);
      expect(store.identityForToken(token)?.deviceSerial, _newId);
      expect(_takeSerialOnDisk(token), _newId);
      expect(_journalOwnerOnDisk(), _newId);
      expect(
        await _pendingBatchFor(_macOwner),
        isNull,
        reason: 'a journal bound to the rejected id is not resumable for the saved unit',
      );
      expect(
        index.knownDeviceIds,
        isNot(contains(_macOwner)),
        reason: 'nothing carries the canonical owner yet',
      );

      await _until(
        () => c.phase == AppPhase.idle,
        reason: 'mismatch teardown settles to idle',
      );
      await _pump();
      await c.devicePersistenceIdle;
      await _pump();
      final decoded = _readJson(_root.deviceFile);
      expect(decoded?['bound'], isTrue);
      final rawDevice = decoded?['device'];
      expect(
        rawDevice is Map ? rawDevice['id'] : null,
        _oldId,
        reason: 'bound_device.json keeps the saved raw id',
      );
      expect(rawDevice is Map ? rawDevice['macAddress'] : null, _macUpper);
      expect(
        decoded?['infoDeviceId'],
        _oldId,
        reason: 'the saved info owner is restored',
      );
      final rawInfo = decoded?['info'];
      expect(rawInfo is Map ? rawInfo['serialNumber'] : null, 'SN-A');

      // Simulated restart from the persisted file.
      await _dropController(c);
      await index.close();
      await store.close();
      final index2 = _newIndex();
      await index2.load();
      final store2 = _newStore();
      await store2.load();
      final ble2 = _newBle();
      final c2 = _controller(
        ble: ble2,
        index: index2,
        store: store2,
        persistedDeviceLoader: () async => DeviceStore.load(),
      );
      await _until(
        () => c2.activeDevice?.id == _oldId,
        reason: 'second controller restores the saved unit',
      );
      await c2.settleOwnershipMigrationsForTesting();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await TakeIdentityStore.debugDrainPendingWrites();
      expect(c2.activeDevice?.id, _oldId);
      expect(
        index2.recordFor(provPath)?.deviceId,
        _newId,
        reason: 'the restart migrates nothing under the rejected id',
      );
      expect(_provenanceOwnerOnDisk(provPath), _newId);
      expect(store2.identityForToken(token)?.deviceSerial, _newId);
      expect(_takeSerialOnDisk(token), _newId);
      expect(_journalOwnerOnDisk(), _newId);
      expect(await _pendingBatchFor(_macOwner), isNull);
      expect(index2.knownDeviceIds, isNot(contains(_macOwner)));
    },
  );

  test('refused, failed and timed-out connects never migrate', () async {
    final saved = _device(_oldId, mac: _macUpper);
    final rotated = _device(_newId, mac: _macUpper);
    final provId = _newFileId();
    final provPath = _writeLocalOpus(provId, fill: 0x16);

    final ble = _newBle();
    final index = _newIndex();
    await index.load();
    final store = _newStore();
    await store.load();
    final c = _controller(
      ble: ble,
      index: index,
      store: store,
      reconnectSerialVerifyTimeout: const Duration(milliseconds: 100),
      persistedDeviceLoader: () async => (
        bound: false,
        device: saved,
        info: DeviceInfoModel(
          serialNumber: 'SN-A',
          firmwareVersion: '01.23',
          battery: 50,
        ),
      ),
    );
    await _until(
      () => c.activeDevice?.id == _oldId,
      reason: 'persisted device installed',
    );
    await c.settleOwnershipMigrationsForTesting();
    _recordFile(index, provPath, identity: 1, deviceId: _newId);
    await index.flush();

    final blockedText = M.connectBlockedRecording.text(AppL10n.current);
    c.recording = true;
    await c.connect(rotated);
    expect(
      c.errorMessage,
      blockedText,
      reason: 'a recording take refuses a connect',
    );
    expect(c.connected, isFalse);
    expect(
      index.recordFor(provPath)?.deviceId,
      _newId,
      reason: 'a refused connect migrates nothing',
    );
    c.recording = false;

    ble.failConnect = true;
    await c.connect(rotated);
    expect(c.connected, isFalse, reason: 'a failed connect does not connect');
    expect(
      index.recordFor(provPath)?.deviceId,
      _newId,
      reason: 'a failed connect migrates nothing',
    );
    ble.failConnect = false;
    await _pump();

    ble.suppressDeviceInfo = true;
    await c.connect(rotated);
    expect(
      c.connected,
      isFalse,
      reason: 'a timed-out serial verification fails closed',
    );
    expect(
      index.recordFor(provPath)?.deviceId,
      _newId,
      reason: 'a timed-out connect migrates nothing',
    );
    ble.suppressDeviceInfo = false;
    await _pump();

    // Positive control: a verified connect does migrate the rotated record.
    ble.infoSerialNumber = 'SN-A';
    unawaited(c.connect(rotated));
    await _until(() => c.connected, reason: 'verified connect');
    await c.settleOwnershipMigrationsForTesting();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    expect(c.errorMessage, isNull);
    expect(
      index.recordFor(provPath)?.deviceId,
      _macOwner,
      reason: 'a verified connect migrates the rotated record',
    );
    expect(_provenanceOwnerOnDisk(provPath), _macOwner);
  });

  test('a reset success notice and pending reset action follow the recorder owner across a same-MAC rotation', () async {
    final oldUnit = _device(_oldId, mac: _macUpper);
    final rotated = _device(_newId, mac: _macUpper);
    final other = _device(_otherId, mac: _otherMacUpper);
    final l = AppL10n.current;

    Future<({RecorderController c, _FakeBle ble})> online() async {
      final ble = _newBle();
      final index = _newIndex();
      await index.load();
      final c = _controller(
        ble: ble,
        index: index,
        persistedDeviceLoader: () async =>
            (bound: false, device: oldUnit, info: null),
      );
      await _until(
        () => c.activeDevice?.id == _oldId,
        reason: 'persisted device installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      ble.connectedFlag = true;
      c
        ..connected = true
        ..encryptReady = true
        ..phase = AppPhase.ready;
      return (c: c, ble: ble);
    }

    // Ordering 1: the reset ACK arrives before the rotation.
    {
      final s = await online();
      final c = s.c;
      await c.resetDevice();
      s.ble.emitResetAck();
      await _pump();
      expect(
        c.currentDeviceActionMessage,
        l.statusDeviceResetDone,
        reason: 'the reset ACK shows the success notice',
      );
      final gate = Completer<void>();
      _gates.add(gate);
      s.ble.connectGate = gate;
      unawaited(c.connect(rotated));
      await _pump();
      expect(
        c.activeDevice?.id,
        _newId,
        reason: 'connect took the rotated unit',
      );
      expect(
        c.currentDeviceActionMessage,
        l.statusDeviceResetDone,
        reason: 'a same-MAC rotation keeps the reset success notice',
      );
      await _dropController(c);
      gate.complete();
      await _pump();
    }

    // Ordering 2: the reset ACK arrives after the rotation.
    {
      final s = await online();
      final c = s.c;
      await c.resetDevice();
      final gate = Completer<void>();
      _gates.add(gate);
      s.ble.connectGate = gate;
      unawaited(c.connect(rotated));
      await _pump();
      expect(c.activeDevice?.id, _newId);
      s.ble.emitResetAck();
      await _pump();
      expect(
        c.currentDeviceActionMessage,
        l.statusDeviceResetDone,
        reason:
            'a pending reset follows the recorder owner across the rotation',
      );
      c.beginDeviceActionScopeForTesting(_newId);
      await _pump();
      expect(
        c.currentDeviceActionMessage,
        l.statusDeviceResetDone,
        reason: 'a later scope check keeps the notice for the same recorder',
      );
      await _dropController(c);
      gate.complete();
      await _pump();
    }

    // Different MAC: a same-MAC-only retention must not leak across devices.
    {
      final s = await online();
      final c = s.c;
      await c.resetDevice();
      s.ble.emitResetAck();
      await _pump();
      expect(c.currentDeviceActionMessage, l.statusDeviceResetDone);
      final gate = Completer<void>();
      _gates.add(gate);
      s.ble.connectGate = gate;
      unawaited(c.connect(other));
      await _pump();
      expect(c.activeDevice?.id, _otherId);
      expect(
        c.currentDeviceActionMessage,
        isNull,
        reason: 'a different-MAC connect drops the old recorder reset notice',
      );
      await _dropController(c);
      gate.complete();
      await _pump();
    }
    {
      final s = await online();
      final c = s.c;
      await c.resetDevice();
      final gate = Completer<void>();
      _gates.add(gate);
      s.ble.connectGate = gate;
      unawaited(c.connect(other));
      await _pump();
      s.ble.emitResetAck();
      await _pump();
      expect(
        c.currentDeviceActionMessage,
        isNull,
        reason: 'a late reset ACK from the old recorder never surfaces on another MAC device',
      );
      await _dropController(c);
      gate.complete();
      await _pump();
    }
  });

  test('rotation to a different MAC or a MAC-less device still drops state', () async {
    final others = <ScannedDevice>[
      _device(_otherId, mac: _otherMacUpper),
      _device('dev-z'),
    ];
    for (final other in others) {
      final oldUnit = _device(_oldId, mac: _macUpper);
      final ble = _newBle();
      final index = _newIndex();
      await index.load();
      final store = _newStore();
      await store.load();
      final firstId = _newFileId();
      final firstPath = _writeLocalOpus(firstId, fill: 0x18);
      _recordFile(index, firstPath, identity: 1, deviceId: _oldId);
      await index.flush();

      final c = _controller(
        ble: ble,
        index: index,
        store: store,
        persistedDeviceLoader: () async =>
            (bound: false, device: oldUnit, info: null),
      );
      await _until(
        () => c.activeDevice?.id == _oldId,
        reason: 'persisted device installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      expect(
        index.recordFor(firstPath)?.deviceId,
        _macOwner,
        reason:
            'startup migration moves the first recorder record to mac: (${other.id})',
      );

      final fileId = _newFileId();
      final opusPath = _root.exportPath(fileId);
      final id2 = _newFileId();
      final entry2 = OfflineFileEntry(
        fileId: id2,
        sizeBytes: OfflineFileEntry.listUnitsPerFrame,
      );
      c
        ..autoDeleteDeviceRecordings = true
        ..files = [entry2];
      c.seedPendingDeviceDeleteForTesting(
        fileId: fileId,
        opusPath: opusPath,
        deleteWritten: true,
      );
      c.seedOfflineDeleteClaimForTesting(
        fileId: fileId,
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
      expect(c.pendingDeviceDeleteIds, contains(fileId));
      expect(c.offlineDeleteClaimCount, 1);

      unawaited(c.connect(other));
      await _until(
        () => c.connected,
        reason: 'connect to ${other.id} completes',
      );
      await c.settleOwnershipMigrationsForTesting();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await _pump();

      expect(c.activeDevice?.id, other.id);
      expect(
        index.recordFor(firstPath)?.deviceId,
        _macOwner,
        reason:
            'another recorder rotation never migrates the first recorder record (${other.id})',
      );
      expect(_provenanceOwnerOnDisk(firstPath), _macOwner);
      expect(
        c.pendingDeviceDeleteIds,
        isEmpty,
        reason:
            'cross-device rotation drops the pending delete candidate (${other.id})',
      );
      expect(
        c.offlineDeleteClaimCount,
        0,
        reason:
            'cross-device rotation drops offline delete claims (${other.id})',
      );
      expect(
        c.deviceDeleteStatusForFileId(id2),
        isNull,
        reason: 'cross-device rotation drops delete statuses (${other.id})',
      );
      expect(index.knownDeviceIds, isNot(contains(_otherMacOwner)));
      expect(index.knownDeviceIds, isNot(contains('dev-z')));

      await _dropController(c);
      await _tearDownScenario();
    }
  });

  test(
    'a MAC-less advertisement keeps the saved MAC unit ownership key',
    () async {
      final oldUnit = _device(_oldId, mac: _macUpper);
      final ble = _newBle();
      final index = _newIndex();
      await index.load();
      final c = _controller(
        ble: ble,
        index: index,
        persistedDeviceLoader: () async =>
            (bound: true, device: oldUnit, info: null),
      );
      await _until(
        () => c.activeDevice?.id == _oldId,
        reason: 'persisted device installed',
      );
      await c.settleOwnershipMigrationsForTesting();

      ble.emitScan(<ScannedDevice>[_device(_oldId)]);
      await _pump();

      expect(
        c.activeDevice?.macAddress,
        _macUpper,
        reason: 'the stored device carries the remembered MAC (upper-case)',
      );
      expect(
        c.lastKnownDevice?.macAddress,
        _macUpper,
        reason: 'the MAC-less advertisement cannot drop the known MAC',
      );

      final liveId = _newFileId();
      final livePath = _writeLocalOpus(liveId, fill: 0x19);
      const token = 190091;
      c.handleRealtimeStateForTesting(
        RealtimeStreamState(
          active: true,
          fileId: liveId,
          path: livePath,
          bytesReceived: 160,
          takeToken: token,
        ),
      );
      await ExportProvenanceIndex.debugDrainPendingWrites();
      expect(
        index.recordFor(livePath)?.deviceId,
        _macOwner,
        reason: 'a new export records the canonical owner',
      );
      expect(_provenanceOwnerOnDisk(livePath), _macOwner);
    },
  );

  test(
    'a first usable MAC learns and migrates a saved MAC-less unit',
    () async {
      final saved = _device('uuid-x');
      final fileId = _newFileId();
      final path = _writeLocalOpus(fileId, fill: 0x1a);
      const token = 190101;
      final journalId = _newFileId();

      final ble = _newBle();
      final index = _newIndex();
      await index.load();
      final store = _newStore();
      await store.load();
      _recordFile(index, path, identity: 1, deviceId: 'uuid-x');
      await index.flush();
      store.record(
        _takeRow(token: token, fileId: fileId, deviceSerial: 'uuid-x'),
      );
      await store.flush();
      await _seedJournal(fileId: journalId, deviceId: 'uuid-x');

      final c = _controller(
        ble: ble,
        index: index,
        store: store,
        persistedDeviceLoader: () async =>
            (bound: true, device: saved, info: null),
      );
      await _until(
        () => c.activeDevice?.id == 'uuid-x',
        reason: 'persisted device installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      expect(
        index.recordFor(path)?.deviceId,
        'uuid-x',
        reason: 'a MAC-less unit keeps the raw-id ownership key',
      );

      ble.emitScan(<ScannedDevice>[_device('uuid-x', mac: _macUpper)]);
      await _pump();
      await c.settleOwnershipMigrationsForTesting();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await TakeIdentityStore.debugDrainPendingWrites();

      expect(
        index.recordFor(path)?.deviceId,
        _macOwner,
        reason: 'the learned first MAC migrates the raw-id record',
      );
      expect(_provenanceOwnerOnDisk(path), _macOwner);
      expect(store.identityForToken(token)?.deviceSerial, _macOwner);
      expect(_takeSerialOnDisk(token), _macOwner);
      expect(_journalOwnerOnDisk(), _macOwner);
    },
  );

  test(
    'paused take blocks connect only to another recorder after rotation',
    () async {
      final oldUnit = _device(_oldId, mac: _macUpper);
      final rotated = _device(_newId, mac: _macUpper);
      final other = _device(_otherId, mac: _otherMacUpper);

      final ble = _newBle();
      final index = _newIndex();
      await index.load();
      final c = _controller(
        ble: ble,
        index: index,
        persistedDeviceLoader: () async =>
            (bound: false, device: oldUnit, info: null),
      );
      await _until(
        () => c.activeDevice?.id == _oldId,
        reason: 'persisted device installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      ble.connectedFlag = true;
      c
        ..connected = true
        ..encryptReady = true
        ..phase = AppPhase.ready;

      expect(await c.startRecord(), isTrue, reason: 'app start accepted');
      final fileId = _newFileId();
      ble.emitRecordStatus(fileId);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == fileId,
        reason: 'realtime active for the started take',
      );
      ble.emitSlice(0);
      await _until(
        () => c.realtimeState.bytesReceived == 160,
        reason: 'one slice received',
      );
      await c.pauseRecord();
      ble.emitStatus(2);
      await _until(() => c.recordingPaused, reason: 'device-confirmed pause');
      expect(c.recording, isFalse);

      unawaited(c.connect(rotated));
      await _pump();

      final pausedText = M.pausedResumeOrStop.text(AppL10n.current);
      expect(
        c.errorMessage,
        isNot(pausedText),
        reason: 'a same-MAC rotation is not blocked by the paused take',
      );
      expect(
        c.activeDevice?.id,
        _newId,
        reason: 'connect to the rotated same-MAC unit proceeds',
      );

      await _until(
        () => c.connected && c.phase == AppPhase.ready,
        reason: 'rotated connect completes',
      );
      await c.connect(other);
      expect(
        c.errorMessage,
        pausedText,
        reason: 'another recorder is still blocked by the paused take',
      );
      expect(
        c.activeDevice?.id,
        _newId,
        reason: 'the blocked connect does not switch the device',
      );
    },
  );

  test(
    'connect to a known unbound unit under a new UUID migrates its old raw id',
    () async {
      final oldUnit = _device(_oldId, mac: _macUpper);
      final rotated = _device(_newId, mac: _macUpper);

      Future<void> runVariant({
        required String serial,
        required bool gated,
      }) async {
        final ble = _newBle();
        final index = _newIndex();
        await index.load();
        final store = _newStore();
        await store.load();
        final c = _controller(
          ble: ble,
          index: index,
          store: store,
          persistedDeviceLoader: () async => (
            bound: false,
            device: oldUnit,
            info: serial.isEmpty
                ? null
                : DeviceInfoModel(
                    serialNumber: serial,
                    firmwareVersion: '01.23',
                    battery: 50,
                  ),
          ),
        );
        await _until(
          () => c.activeDevice?.id == _oldId,
          reason: 'persisted device installed',
        );
        await c.settleOwnershipMigrationsForTesting();

        final fileIdOld = _newFileId();
        final fileIdNew = _newFileId();
        final pathOld = _writeLocalOpus(fileIdOld, fill: 0x1b);
        final pathNew = _writeLocalOpus(fileIdNew, fill: 0x1c);
        _recordFile(index, pathOld, identity: 1, deviceId: _oldId);
        _recordFile(index, pathNew, identity: 2, deviceId: _newId);
        await index.flush();
        const tokenOld = 190111;
        const tokenNew = 190112;
        store.record(
          _takeRow(token: tokenOld, fileId: fileIdOld, deviceSerial: _oldId),
        );
        store.record(
          _takeRow(token: tokenNew, fileId: fileIdNew, deviceSerial: _newId),
        );
        await store.flush();
        final journalId = _newFileId();
        await _seedJournal(fileId: journalId, deviceId: _oldId);

        if (gated) {
          ble.infoSerialNumber = serial;
          final infoGate = Completer<void>();
          _gates.add(infoGate);
          ble.deviceInfoGate = infoGate;
          unawaited(c.connect(rotated));
          await _until(
            () => ble.getInfoWrites == 1,
            reason: 'getDeviceInfo sent for the serial gate',
          );
          expect(c.connected, isFalse);
          expect(
            index.recordFor(pathOld)?.deviceId,
            _oldId,
            reason: 'rows stay unmigrated until the serial is verified',
          );
          expect(index.recordFor(pathNew)?.deviceId, _newId);
          expect(_journalOwnerOnDisk(), _oldId);
          infoGate.complete();
        } else {
          unawaited(c.connect(rotated));
        }
        await _until(() => c.connected, reason: 'connect completes');
        await c.settleOwnershipMigrationsForTesting();
        await ExportProvenanceIndex.debugDrainPendingWrites();
        await TakeIdentityStore.debugDrainPendingWrites();

        expect(
          index.recordFor(pathOld)?.deviceId,
          _macOwner,
          reason: 'the saved raw id moves under the verified new UUID',
        );
        expect(
          index.recordFor(pathNew)?.deviceId,
          _macOwner,
          reason: 'the new UUID moves under the canonical owner',
        );
        expect(_provenanceOwnerOnDisk(pathOld), _macOwner);
        expect(_provenanceOwnerOnDisk(pathNew), _macOwner);
        expect(store.identityForToken(tokenOld)?.deviceSerial, _macOwner);
        expect(store.identityForToken(tokenNew)?.deviceSerial, _macOwner);
        expect(_takeSerialOnDisk(tokenOld), _macOwner);
        expect(_takeSerialOnDisk(tokenNew), _macOwner);
        expect(_journalOwnerOnDisk(), _macOwner);
        await _dropController(c);
        await _tearDownScenario();
      }

      await runVariant(serial: '', gated: false);
      await runVariant(serial: 'SN-A', gated: true);
    },
  );

  test('a scan match of a rotated same-MAC unit migrates at the match when no saved serial is armed', () async {
    final saved = _device(_oldId, mac: _macUpper, bound: true);
    final rotated = _device(_newId, mac: _macUpper, bound: true);
    final fileIdOld = _newFileId();
    final fileIdNew = _newFileId();
    final pathOld = _writeLocalOpus(fileIdOld, fill: 0x1d);
    final pathNew = _writeLocalOpus(fileIdNew, fill: 0x1e);
    const tokenOld = 190121;
    const tokenNew = 190122;
    final journalId = _newFileId();

    final ble = _newBle();
    final index = _newIndex();
    await index.load();
    final store = _newStore();
    await store.load();
    final c = _controller(
      ble: ble,
      index: index,
      store: store,
      persistedDeviceLoader: () async =>
          (bound: true, device: saved, info: null),
    );
    await _until(
      () => c.activeDevice?.id == _oldId,
      reason: 'persisted device installed',
    );
    await c.settleOwnershipMigrationsForTesting();

    _recordFile(index, pathOld, identity: 1, deviceId: _oldId);
    _recordFile(index, pathNew, identity: 2, deviceId: _newId);
    await index.flush();
    store.record(
      _takeRow(token: tokenOld, fileId: fileIdOld, deviceSerial: _oldId),
    );
    store.record(
      _takeRow(token: tokenNew, fileId: fileIdNew, deviceSerial: _newId),
    );
    await store.flush();
    await _seedJournal(fileId: journalId, deviceId: _oldId);

    final gate = Completer<void>();
    _gates.add(gate);
    ble.connectGate = gate;
    ble.emitScan(<ScannedDevice>[rotated]);
    await _pump();
    await c.settleOwnershipMigrationsForTesting();
    await ExportProvenanceIndex.debugDrainPendingWrites();
    await TakeIdentityStore.debugDrainPendingWrites();

    expect(
      index.recordFor(pathOld)?.deviceId,
      _macOwner,
      reason:
          'trigger A moves the saved raw-id record even while connect hangs',
    );
    expect(
      index.recordFor(pathNew)?.deviceId,
      _macOwner,
      reason:
          'trigger A moves the rotated raw-id record even while connect hangs',
    );
    expect(_provenanceOwnerOnDisk(pathOld), _macOwner);
    expect(_provenanceOwnerOnDisk(pathNew), _macOwner);
    expect(store.identityForToken(tokenOld)?.deviceSerial, _macOwner);
    expect(store.identityForToken(tokenNew)?.deviceSerial, _macOwner);
    expect(_takeSerialOnDisk(tokenOld), _macOwner);
    expect(_takeSerialOnDisk(tokenNew), _macOwner);
    expect(_journalOwnerOnDisk(), _macOwner);
    expect(c.connected, isFalse, reason: 'the hanging connect never completed');
    expect(
      c.lastKnownDevice?.id,
      _newId,
      reason: 'without a saved serial the listener adopts the advertisement',
    );
    expect(c.activeDevice?.id, _newId);

    await _dropController(c);
    gate.complete();
    await _pump();
  });

  // A failed provenance or take load blocks every migration
  // (all-or-nothing load-health gate).
  test('a failed provenance or take load blocks every migration', () async {
    // Variant (a): the provenance index failed its load, the take store is
    // healthy.
    {
      final fileId = _newFileId();
      const token = 190131;
      final journalId = _newFileId();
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
      store.record(
        _takeRow(token: token, fileId: fileId, deviceSerial: _oldId),
      );
      await store.flush();
      final takeBytesBefore = await _takeFile.readAsBytes();
      await _seedJournal(fileId: journalId, deviceId: _oldId);
      final journalBefore = await _journalFile.readAsBytes();

      final ble = _newBle();
      final c = _controller(
        ble: ble,
        index: index,
        store: store,
        persistedDeviceLoader: () async =>
            (bound: false, device: _device(_oldId, mac: _macUpper), info: null),
      );
      await _until(
        () => c.activeDevice?.id == _oldId,
        reason: 'persisted device installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await TakeIdentityStore.debugDrainPendingWrites();

      expect(
        store.identityForToken(token)?.deviceSerial,
        _oldId,
        reason: 'a failed provenance load blocks the take row migration',
      );
      expect(
        await _takeFile.readAsBytes(),
        equals(takeBytesBefore),
        reason: 'the healthy take store file is not rewritten',
      );
      expect(
        await _journalFile.readAsBytes(),
        equals(journalBefore),
        reason: 'the journal file is byte-unchanged',
      );
      expect(
        await _pendingBatchFor(_macOwner),
        isNull,
        reason: 'the journal is not resumable for the canonical owner',
      );
      await _dropController(c);
    }

    await _tearDownScenario();

    // Variant (b): the take store failed its load, the provenance index is
    // healthy.
    {
      final fileId = _newFileId();
      final path = _writeLocalOpus(fileId, fill: 0x31);
      final journalId = _newFileId();
      final index = _newIndex();
      await index.load();
      _recordFile(index, path, identity: 1, deviceId: _oldId);
      await index.flush();
      final provenanceBefore = await _provenanceFile.readAsBytes();

      await _takeFile.parent.create(recursive: true);
      await _takeFile.writeAsString(
        '{not a take identity journal',
        flush: true,
      );
      final store = _newStore();
      await store.load();
      expect(store.loadFailed, isTrue);
      await _seedJournal(fileId: journalId, deviceId: _oldId);
      final journalBefore = await _journalFile.readAsBytes();

      final ble = _newBle();
      final c = _controller(
        ble: ble,
        index: index,
        store: store,
        persistedDeviceLoader: () async =>
            (bound: false, device: _device(_oldId, mac: _macUpper), info: null),
      );
      await _until(
        () => c.activeDevice?.id == _oldId,
        reason: 'persisted device installed',
      );
      await c.settleOwnershipMigrationsForTesting();
      await ExportProvenanceIndex.debugDrainPendingWrites();
      await TakeIdentityStore.debugDrainPendingWrites();

      expect(
        index.recordFor(path)?.deviceId,
        _oldId,
        reason: 'a failed take load blocks the provenance migration',
      );
      expect(
        _provenanceOwnerOnDisk(path),
        _oldId,
        reason: 'the healthy provenance record stays on the old owner on disk',
      );
      expect(
        await _provenanceFile.readAsBytes(),
        equals(provenanceBefore),
        reason: 'the healthy provenance file is not rewritten',
      );
      expect(
        await _journalFile.readAsBytes(),
        equals(journalBefore),
        reason: 'the journal file is byte-unchanged',
      );
      expect(
        await _pendingBatchFor(_macOwner),
        isNull,
        reason: 'the journal is not resumable for the canonical owner',
      );
      await _dropController(c);
    }
  });
}

// ── helpers ──────────────────────────────────────────────────────────────

int _fileIdCounter = 0;

/// A file id well after "now" so timestamp-shaped gates accept it.
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 3000 + _fileIdCounter++;
}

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

_FakeBle _newBle() {
  final ble = _FakeBle();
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

WifiExportService _newWifi(_FakeBle ble) => WifiExportService(
  blePackets: ble.packets,
  bleWrite: (_) async {},
  journal: WifiExportJournalStore(),
  fileDoneGrace: Duration.zero,
);

RecorderController _controller({
  required _FakeBle ble,
  required ExportProvenanceIndex index,
  TakeIdentityStore? store,
  WifiExportService? wifi,
  required PersistedDeviceLoader persistedDeviceLoader,
  Duration reconnectSerialVerifyTimeout = const Duration(seconds: 6),
}) {
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    wifi: wifi ?? _newWifi(ble),
    exportProvenance: index,
    takeIdentityStore: store,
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

/// Disposes one controller mid-test (used before a simulated restart or to
/// clear a hung connect) and lets the unawaited best-effort writes settle.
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

/// Releases gates, disposes every controller, closes the stores and deletes
/// the per-test application directory.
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
  for (final ble in List<_FakeBle>.of(_bles)) {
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

/// Writes one 160-byte payload frame to `<exports>/<fileId>.opus`.
String _writeLocalOpus(int fileId, {int fill = 0x11}) {
  final dir = _root.exportsDir..createSync(recursive: true);
  final path = p.join(dir.path, '$fileId.opus');
  File(path).writeAsBytesSync(
    List<int>.filled(OfflineFileEntry.payloadBytesPerFrame, fill),
    flush: true,
  );
  return path;
}

/// Records [path] in [index] with the fingerprint of the bytes on disk.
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

Future<WifiExportPlan?> _pendingBatchFor(String owner) async {
  final probe = WifiExportService(
    blePackets: const Stream<DecodedPacket>.empty(),
    bleWrite: (_) async {},
    journal: WifiExportJournalStore(),
    fileDoneGrace: Duration.zero,
  );
  try {
    probe.deviceId = owner;
    return await probe.pendingBatch();
  } finally {
    await probe.dispose();
  }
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
  raw[9] = 0; // connect status
  raw[10] = batteryRaw & 0xFF;
  raw[11] = 1; // charging
  raw.setRange(12, 17, ascii.encode('01.23'));
  final sn = ascii.encode(serialNumber.toLowerCase());
  final snLength = sn.length > 16 ? 16 : sn.length;
  raw.setRange(17, 17 + snLength, sn.sublist(0, snLength));
  raw[59] = recording ? 1 : 0;
  return raw;
}

Uint8List _sliceRaw(int seq, {int fill = 0x11}) {
  final raw = Uint8List(9 + 4 + 1 + 160);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw[14] = 0xbc;
  for (var i = 15; i < raw.length; i++) {
    raw[i] = fill;
  }
  return raw;
}

// ── fake BLE ─────────────────────────────────────────────────────────────

/// One scripted `BleService` for every controller scenario: a broadcast scan
/// stream, the shared packet stream (stamped with a monotonic receive order),
/// a `connect` that resolves and sets `isConnected` unless a gate holds it,
/// and a configurable `device_info` answer.
class _FakeBle extends FakeBleServiceBase {
  _FakeBle() : super(connectedFlag: false);

  final StreamController<List<ScannedDevice>> _scanResults =
      StreamController<List<ScannedDevice>>.broadcast();

  int _rx = 0;
  bool _closed = false;

  final List<List<int>> writes = <List<int>>[];
  final DeviceCrypto ecdhDevice = DeviceCrypto();

  /// Serial reported by `device_info` answers (default empty).
  String infoSerialNumber = '';

  /// Recording bit reported by `device_info` answers.
  bool deviceRecording = false;

  /// When false, `device_info` requests are not answered.
  bool answerDeviceInfo = true;

  /// When true, `device_info` requests are withheld as if the link dropped.
  bool suppressDeviceInfo = false;

  /// Holds the `device_info` answer after the request was written.
  Completer<void>? deviceInfoGate;

  /// Holds `connect()` open while it is not completed.
  Completer<void>? connectGate;

  /// Makes `connect()` throw.
  bool failConnect = false;

  /// When false, file-list requests are not answered.
  bool answerListRequests = true;

  int connectCalls = 0;
  int disconnectCalls = 0;
  String? connectedId;
  int getInfoWrites = 0;
  int startWrites = 0;
  int pauseWrites = 0;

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
    if (type == RxCmd.audioType && id == RxCmd.audioControlId) {
      final payload = frame.length > 9 ? frame[9] & 0xFF : -1;
      if (payload == 0x01) startWrites++;
      if (payload == 0x02) pauseWrites++;
      return;
    }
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

  void emitStatus(int status) {
    _emit(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: RxCmd.audioType,
        cmdId: RxCmd.audioControlId,
        payload: Uint8List.fromList(<int>[status]),
      ),
    );
  }

  void emitRecordStatus(int fileId) {
    _emit(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: RxCmd.transportType,
        cmdId: RxCmd.recordStatusId,
        payload: u32Le(fileId),
      ),
    );
  }

  void emitSlice(int seq) {
    _emit(
      DecodedPacket(
        raw: _sliceRaw(seq),
        statusByte: 1,
        cmdType: RxCmd.transportType,
        cmdId: RxCmd.fileSliceId,
        payload: Uint8List(0),
      ),
    );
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
