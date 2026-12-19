// Adversarial journal-identity and unknown-stage cases for re-checking a
// device-delete decision.
//
// A recheck may only delete when the decision snapshot, the take-identity
// journal and fresh local facts all agree. A missing journal path must not
// collapse into "file id reused", an unknown written delete must confirm only
// through a list, and every refusal gate must return unavailable with zero
// delete writes.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/button_ble.dart';
import '../support/notification_isolation.dart';

late AppTestRoot _root;
const int _frameBytes = buttonFrameBytes;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_delete_recheck_adv_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() {
    installNotificationIsolation();
  });

  tearDown(clearNotificationIsolation);

  test('a journal identity without an exact path is unavailable, never '
      'fileIdReused', () async {
    final kept = await _makeKept(probe: (_) async => OpusSampleVerdict.undecodable);
    final original = kept.store.identityForFile(kept.id)!;
    kept.store.forcedIdentity = _withoutExactPath(original);

    final result = await kept.c.recheckAndDeleteDeviceCopy(kept.id);

    expect(result.outcome, DeviceDeleteRecheckOutcome.unavailable);
    expect(result.reason, isNull,
        reason: 'a missing journal path cannot prove the id was reused');
    expect(kept.ble.deleteFrames, isEmpty);
    expect(kept.c.pendingDeviceDeleteCount, 0);
  });

  test('the same token bound to a different exact path is fileIdReused with '
      'zero writes', () async {
    final kept = await _makeKept(probe: (_) async => OpusSampleVerdict.undecodable);
    final original = kept.store.identityForFile(kept.id)!;
    kept.store.forcedIdentity = original.copyWith(
      exactPath: p.join(_root.exportsDir.path, 'other-${kept.id}.opus'),
    );

    final result = await kept.c.recheckAndDeleteDeviceCopy(kept.id);

    expect(result.outcome, DeviceDeleteRecheckOutcome.kept);
    expect(result.reason, DeviceDeleteReason.fileIdReused);
    expect(kept.ble.deleteFrames, isEmpty);
    expect(kept.c.pendingDeviceDeleteCount, 0);
  });

  test('every ownership or journal-proof mismatch is unavailable with zero '
      'writes', () async {
    final variants = <String, void Function(_JournalStore, TakeIdentity)>{
      'device owner': (store, original) {
        store.forcedIdentity = original.copyWith(owner: TakeOwner.device);
      },
      'interrupted phase': (store, original) {
        store.forcedIdentity =
            original.copyWith(phase: TakePhase.interrupted);
      },
      'device serial': (store, original) {
        store.forcedIdentity = original.copyWith(deviceSerial: 'dev-other');
      },
      'pre-existing id flag': (store, original) {
        store.forcedIdentity = original.copyWith(fileIdWasPreExisting: true);
      },
      'unproven identity flag': (store, original) {
        store.forcedIdentity = original.copyWith(identityUnproven: true);
      },
      'unpersisted token': (store, original) {
        store.forceUnpersisted = true;
      },
      'load failed journal': (store, original) {
        store.forcedLoadFailed = true;
      },
      'missing identity row': (store, original) {
        store.hideIdentity = true;
      },
    };

    for (final entry in variants.entries) {
      final kept =
          await _makeKept(probe: (_) async => OpusSampleVerdict.undecodable);
      final original = kept.store.identityForFile(kept.id)!;
      entry.value(kept.store, original);

      final result = await kept.c.recheckAndDeleteDeviceCopy(kept.id);

      expect(result.outcome, DeviceDeleteRecheckOutcome.unavailable,
          reason: entry.key);
      expect(result.reason, isNull, reason: entry.key);
      expect(kept.ble.deleteFrames, isEmpty, reason: entry.key);
      expect(kept.c.pendingDeviceDeleteCount, 0, reason: entry.key);
    }
  });

  test('a device still listing the id after an unknown delete leaves recheck '
      'unavailable with no second delete write', () async {
    final setup = await _makeUnknownDelete();
    setup.ble.listEntries = {setup.id: 3 * OfflineFileEntry.listUnitsPerFrame};
    setup.ble.listCurrentFileId = null;
    setup.ble.listCurrentDuration = null;
    final writesBefore = setup.ble.deleteFrames.length;

    final result = await setup.c.recheckAndDeleteDeviceCopy(setup.id);

    expect(result.outcome, DeviceDeleteRecheckOutcome.unavailable);
    expect(setup.ble.deleteFrames.length, writesBefore,
        reason: 'recheck must never write a second 1A/10');
    expect(setup.c.deviceDeleteStatusForFileId(setup.id)?.stage,
        isNot(DeviceDeleteStage.deleted));
  });

  test('an unknown written delete is confirmed by a fresh omitting list, not '
      'by a new probe or delete write', () async {
    final setup = await _makeUnknownDelete();
    setup.ble.listEntries = {999999999: 20};
    setup.ble.listCurrentFileId = null;
    setup.ble.listCurrentDuration = null;
    final writesBefore = setup.ble.deleteFrames.length;
    final probesBefore = setup.probeCalls[0];

    final result = await setup.c.recheckAndDeleteDeviceCopy(setup.id);

    expect(result.outcome, DeviceDeleteRecheckOutcome.deleted);
    expect(result.reason, isNull);
    expect(setup.ble.deleteFrames.length, writesBefore,
        reason: 'one original delete write, never a retry');
    expect(setup.probeCalls[0], probesBefore,
        reason: 'a written delete confirmation is not re-probed');
    expect(setup.c.pendingDeviceDeleteCount, 0);
    final confirmed = setup.c.deviceDeleteStatusForFileId(setup.id)!;
    expect(confirmed.stage, DeviceDeleteStage.deleted);
    expect(confirmed.reason, DeviceDeleteReason.confirmed);
  });

  test('refusal gates reject invalid ids, active realtime and disposed '
      'controllers without a delete write', () async {
    final kept = await _makeKept(probe: (_) async => OpusSampleVerdict.undecodable);

    final badId = await kept.c.recheckAndDeleteDeviceCopy(0);
    expect(badId.outcome, DeviceDeleteRecheckOutcome.unavailable);
    expect(kept.ble.deleteFrames, isEmpty);

    kept.c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: true,
        fileId: kept.id,
        path: _root.exportPath(kept.id),
        bytesReceived: _frameBytes,
        takeToken: 1,
      ),
    );
    final active = await kept.c.recheckAndDeleteDeviceCopy(kept.id);
    expect(active.outcome, DeviceDeleteRecheckOutcome.unavailable);
    expect(kept.ble.deleteFrames, isEmpty);

    final disposable = await _makeKept(
      probe: (_) async => OpusSampleVerdict.undecodable,
      registerTeardown: false,
    );
    disposable.c.dispose();
    final disposed = await disposable.c.recheckAndDeleteDeviceCopy(
      disposable.id,
    );
    expect(disposed.outcome, DeviceDeleteRecheckOutcome.unavailable);
    expect(disposable.ble.deleteFrames, isEmpty);
  });

  test('unknown without a candidate confirms absence through a read-only list '
      'and rejects a still-listed id without a second write', () async {
    for (final present in [false, true]) {
      final setup = await _makeUnknownDelete();
      // Replace the pending candidate with one owned by another recorder and
      // let the flush drop it; the existing unknown status must remain.
      setup.c.seedPendingDeviceDeleteForTesting(
        fileId: setup.id,
        opusPath: _root.exportPath(setup.id),
        deleteWritten: true,
        deviceId: 'dev-other',
      );
      await setup.c.retryPendingDeviceDeletes();
      expect(setup.c.pendingDeviceDeleteCount, 0);
      expect(setup.c.deviceDeleteStatusForFileId(setup.id)?.stage,
          DeviceDeleteStage.unknown);

      setup.ble.listEntries = present
          ? {setup.id: 3 * OfflineFileEntry.listUnitsPerFrame}
          : {999999999: 20};
      setup.ble.listCurrentFileId = null;
      setup.ble.listCurrentDuration = null;
      final writesBefore = setup.ble.deleteFrames.length;
      final listsBefore = setup.ble.listRequests;
      final result = await setup.c.recheckAndDeleteDeviceCopy(setup.id);
      expect(setup.ble.listRequests, greaterThan(listsBefore),
          reason: 'the confirmation must read the device list');

      if (present) {
        expect(result.outcome, DeviceDeleteRecheckOutcome.unavailable,
            reason: 'the id is still listed');
        expect(result.reason, isNull);
        expect(setup.c.deviceDeleteStatusForFileId(setup.id)?.stage,
            isNot(DeviceDeleteStage.deleted));
      } else {
        expect(result.outcome, DeviceDeleteRecheckOutcome.deleted,
            reason: 'a fresh non-empty list omitting the id proves deletion');
        expect(result.reason, isNull);
        expect(setup.c.pendingDeviceDeleteCount, 0);
      }
      expect(setup.ble.deleteFrames.length, writesBefore,
          reason: 'confirmation never writes a second 1A/10');
      expect(File(_root.exportPath(setup.id)).existsSync(), isTrue);
    }
  });

  test('unknown with no write completion timestamp only confirms through a '
      'read-only list', () async {
    for (final present in [false, true]) {
      final setup = await _makeAbortedUnknownDelete();
      setup.ble.listEntries = present
          ? {setup.id: 3 * OfflineFileEntry.listUnitsPerFrame}
          : {999999999: 20};
      setup.ble.listCurrentFileId = null;
      setup.ble.listCurrentDuration = null;
      final writesBefore = setup.ble.deleteFrames.length;
      final listsBefore = setup.ble.listRequests;
      final result = await setup.c.recheckAndDeleteDeviceCopy(setup.id);
      expect(setup.ble.listRequests, greaterThan(listsBefore),
          reason: 'the confirmation must read the device list');

      if (present) {
        expect(result.outcome, DeviceDeleteRecheckOutcome.unavailable,
            reason: 'the id is still listed');
        expect(result.reason, isNull);
        expect(setup.c.deviceDeleteStatusForFileId(setup.id)?.stage,
            isNot(DeviceDeleteStage.deleted));
      } else {
        expect(result.outcome, DeviceDeleteRecheckOutcome.deleted,
            reason: 'a fresh non-empty list omitting the id proves deletion');
        expect(result.reason, isNull);
        expect(setup.c.pendingDeviceDeleteCount, 0);
      }
      expect(setup.ble.deleteFrames.length, writesBefore,
          reason: 'an unconfirmed write must never be retried by recheck');
      expect(File(_root.exportPath(setup.id)).existsSync(), isTrue);
    }
  });
}

// ── fixtures ────────────────────────────────────────────────────────────

class _RecheckAdvBle extends ButtonBle {
  @override
  Future<void> writeCommand(List<int> frame) async {
    if (isCommand(frame, RxCmd.transportType, RxCmd.deleteId)) {
      listEntries = {999999999: 20};
      listCurrentFileId = null;
    }
    await super.writeCommand(frame);
  }

  @override
  Future<void> startScan({Duration timeout = const Duration(seconds: 30)}) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> disconnect() async {
    if (connectedFlag) emitConnection(false);
  }
}

/// A delete write whose first confirmation inventory is empty, leaving the
/// candidate `unknown/awaitingConfirmation` until the next inventory.
class _UnknownBle extends ButtonBle {
  @override
  Future<void> writeCommand(List<int> frame) async {
    if (isCommand(frame, RxCmd.transportType, RxCmd.deleteId)) {
      listEntries = <int, int>{};
      listCurrentFileId = null;
      listCurrentDuration = null;
    }
    await super.writeCommand(frame);
  }

  @override
  Future<void> startScan({Duration timeout = const Duration(seconds: 30)}) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> disconnect() async {
    if (connectedFlag) emitConnection(false);
  }
}

class _JournalStore extends TakeIdentityStore {
  _JournalStore({super.debugFile});

  TakeIdentity? forcedIdentity;
  bool hideIdentity = false;
  bool? forcedLoadFailed;
  bool forceUnpersisted = false;

  @override
  bool get loadFailed => forcedLoadFailed ?? super.loadFailed;

  @override
  TakeIdentity? identityForFile(int fileId) {
    if (hideIdentity) return null;
    return forcedIdentity ?? super.identityForFile(fileId);
  }

  @override
  bool hasUnpersistedToken(int token) =>
      forceUnpersisted || super.hasUnpersistedToken(token);
}

/// A delete write whose ACK never arrives because the link drops right after
/// the frame reaches the wire. The waiter completes `aborted`, leaving an
/// `unknown/disconnected` status and a candidate without a write completion
/// timestamp.
class _AbortedAckBle extends ButtonBle {
  @override
  Future<void> writeCommand(List<int> frame) async {
    if (isCommand(frame, RxCmd.transportType, RxCmd.deleteId)) {
      if (!connectedFlag) throw StateError('未连接');
      writes.add(List<int>.from(frame));
      Timer.run(() {
        if (!packetController.isClosed) emitConnection(false);
      });
      return;
    }
    await super.writeCommand(frame);
  }

  @override
  Future<void> startScan({Duration timeout = const Duration(seconds: 30)}) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> disconnect() async {
    if (connectedFlag) emitConnection(false);
  }
}

TakeIdentity _withoutExactPath(TakeIdentity original) => TakeIdentity(
  token: original.token,
  fileId: original.fileId,
  owner: original.owner,
  phase: original.phase,
  startedAt: original.startedAt,
  updatedAt: original.updatedAt,
  deviceSerial: original.deviceSerial,
  transportDurationMs: original.transportDurationMs,
  preStartIds: original.preStartIds,
  exactPath: null,
  fileIdWasPreExisting: original.fileIdWasPreExisting,
  liveObserved: original.liveObserved,
  identityUnproven: original.identityUnproven,
);

RecorderController _controller(
  ButtonBle ble, {
  required _JournalStore store,
  required Future<OpusSampleVerdict> Function(String path) probe,
  Duration flushDelay = const Duration(milliseconds: 20),
}) {
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    takeIdentityStore: store,
    opusSampleProbe: probe,
    audioProfileSink: (_) async {},
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: flushDelay,
    deviceDeleteRetryDelays: const [Duration(milliseconds: 40)],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    fileListPageTimeout: const Duration(milliseconds: 300),
    fileListRunTimeout: const Duration(seconds: 1),
  );
  c
    ..autoRealtime = false
    ..encryptReady = true
    ..connected = true
    ..phase = AppPhase.ready
    ..activeDevice = ScannedDevice(
      id: 'dev-a',
      name: 'soundcore Work',
      rssi: -50,
    );
  return c;
}

Future<_JournalStore> _store() async {
  final dir = await _root.root.createTemp('delete_recheck_adv_identity_');
  final store = _JournalStore(
    debugFile: File(p.join(dir.path, 'take_identity.json')),
  );
  await store.load();
  addTearDown(() async {
    await store.close();
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  });
  return store;
}

Future<({RecorderController c, _RecheckAdvBle ble, _JournalStore store, int id})>
    _makeKept({
  required Future<OpusSampleVerdict> Function(String path) probe,
  bool registerTeardown = true,
}) async {
  final ble = _RecheckAdvBle();
  final store = await _store();
  final c = _controller(ble, store: store, probe: probe);
  if (registerTeardown) addTearDown(c.dispose);
  final id = _newFileId();
  await _take(c, ble, id, frames: 3);
  c.files = [_entry(id, frames: 3)];
  await _finish(c, ble);
  await _until(
    () => c.deviceDeleteStatusForFileId(id)?.stage == DeviceDeleteStage.kept,
    reason: 'kept decision for $id',
  );
  expect(c.deviceDeleteStatusForFileId(id)!.reason,
      DeviceDeleteReason.localIncomplete);
  expect(ble.deleteFrames, isEmpty);
  return (c: c, ble: ble, store: store, id: id);
}

Future<
    ({
      RecorderController c,
      _UnknownBle ble,
      _JournalStore store,
      int id,
      List<int> probeCalls,
    })> _makeUnknownDelete() async {
  final ble = _UnknownBle();
  final store = await _store();
  final probeCalls = <int>[0];
  final c = _controller(
    ble,
    store: store,
    probe: (path) async {
      probeCalls[0]++;
      return OpusSampleVerdict.ok;
    },
    flushDelay: const Duration(seconds: 10),
  );
  addTearDown(c.dispose);
  final id = _newFileId();
  await _take(c, ble, id, frames: 3);
  c.files = [_entry(id, frames: 3)];
  await _finish(c, ble);

  // Run the first flush without waiting for the 10 s settle timer.
  await c.retryPendingDeviceDeletes();
  await _until(
    () =>
        c.deviceDeleteStatusForFileId(id)?.stage == DeviceDeleteStage.unknown &&
        ble.deleteFrames.length == 1 &&
        c.pendingDeviceDeleteCount == 1,
    reason: 'unknown/awaiting-confirmation decision for $id',
  );
  expect(probeCalls[0], 1);
  return (c: c, ble: ble, store: store, id: id, probeCalls: probeCalls);
}

Future<
    ({
      RecorderController c,
      _AbortedAckBle ble,
      _JournalStore store,
      int id,
    })> _makeAbortedUnknownDelete() async {
  final ble = _AbortedAckBle();
  final store = await _store();
  final c = _controller(
    ble,
    store: store,
    probe: (_) async => OpusSampleVerdict.ok,
    flushDelay: const Duration(seconds: 10),
  );
  addTearDown(c.dispose);
  final id = _newFileId();
  await _take(c, ble, id, frames: 3);
  c.files = [_entry(id, frames: 3)];
  await _finish(c, ble);

  await c.retryPendingDeviceDeletes();
  await _until(
    () =>
        c.deviceDeleteStatusForFileId(id)?.stage == DeviceDeleteStage.unknown &&
        c.deviceDeleteStatusForFileId(id)?.reason ==
            DeviceDeleteReason.disconnected &&
        ble.deleteFrames.length == 1,
    reason: 'unknown/disconnected decision for $id',
  );
  expect(c.pendingDeviceDeleteCount, 1);

  // Restore the link without emitting a reconnect that would auto-retry the
  // pending candidate; the test calls recheck itself.
  ble.connectedFlag = true;
  c
    ..connected = true
    ..encryptReady = true
    ..phase = AppPhase.ready;
  return (c: c, ble: ble, store: store, id: id);
}

OfflineFileEntry _entry(int fileId, {required int frames}) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

Future<void> _take(
  RecorderController c,
  ButtonBle ble,
  int id, {
  required int frames,
}) async {
  ble.stageList(fileId: id, frames: frames, duration: frames * 20);
  ble.probeRecording = false;
  expect(await c.startRecord(), isTrue);
  ble.emitRecordStatus(id);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == id,
    reason: 'live take $id',
  );
  for (var seq = 0; seq < frames; seq++) {
    ble.emitSlice(seq);
    await Future<void>.delayed(Duration.zero);
  }
  await _until(
    () => c.realtimeState.bytesReceived == frames * _frameBytes,
    reason: 'bytes received for $id',
  );
  final path = _root.exportPath(id);
  await _until(
    () =>
        File(path).existsSync() &&
        File(path).lengthSync() == frames * _frameBytes,
    reason: 'local copy flushed for $id',
  );
}

Future<void> _finish(RecorderController c, ButtonBle ble) async {
  await c.stopRecord();
  ble.emitStatus(0);
  await _until(() => !c.recording, reason: 'device stop confirmed');
  ble.emitFileDone();
  await _until(
    () => !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
    reason: 'realtime done final',
  );
  await _until(() => !c.blocksNewTake, reason: 'finalize settled');
}

int _idCounter = 0;

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 13000 + _idCounter++;
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 3),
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
