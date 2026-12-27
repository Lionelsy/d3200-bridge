// Re-checking a kept/unknown device-delete decision with the same policy.
//
// The controller runs against a fake BLE link and a real take-identity
// journal under the per-file app root. Recheck may only delete after the
// original decision snapshot, journal identity and fresh local facts all
// agree; every uncertain case is unavailable/kept with zero delete writes.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/button_ble.dart';
import '../support/notification_isolation.dart';
import '../support/wav_cleanup_fixtures.dart';

late AppTestRoot _root;
const int _frameBytes = buttonFrameBytes;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_delete_recheck_');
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

  test('fixing the probe and rechecking deletes once and confirms the list',
      () async {
    final ble = _RecheckBle();
    final store = await _identityStore();
    var verdict = OpusSampleVerdict.undecodable;
    final c = _controller(
      ble,
      store: store,
      probe: (path) async => verdict,
    );
    final id = _newFileId();
    await _take(c, ble, id, frames: 3);
    c.files = [_entry(id, frames: 3)];
    await _finish(c, ble);
    final kept = await _waitSettled(c, id);
    expect(kept.stage, DeviceDeleteStage.kept);
    expect(kept.reason, DeviceDeleteReason.localIncomplete);
    expect(ble.deleteCalls, 0);

    verdict = OpusSampleVerdict.ok;
    final result = await c.recheckAndDeleteDeviceCopy(id);

    expect(result.outcome, DeviceDeleteRecheckOutcome.deleted);
    expect(result.reason, isNull);
    expect(ble.deleteCalls, 1, reason: 'one delete write, never a retry');
    expect(ble.deleteFrames, hasLength(1));
    expect(c.pendingDeviceDeleteCount, 0);
    expect(File(_root.exportPath(id)).existsSync(), isTrue);
    final confirmed = c.deviceDeleteStatusForFileId(id)!;
    expect(confirmed.stage, DeviceDeleteStage.deleted);
    expect(confirmed.reason, DeviceDeleteReason.confirmed);
  });

  test('a manifest mismatch recheck returns the same reason without a write',
      () async {
    final ble = _RecheckBle();
    final store = await _identityStore();
    final c = _controller(ble, store: store);
    final id = _newFileId();
    await _take(c, ble, id, frames: 3);
    ble.stageList(fileId: id, frames: 2, duration: 40);
    c.files = [_entry(id, frames: 2)];
    await _finish(c, ble);
    final kept = await _waitSettled(c, id);
    expect(kept.stage, DeviceDeleteStage.kept);
    expect(kept.reason, DeviceDeleteReason.manifestMismatch);
    final writesBefore = ble.deleteFrames.length;

    final result = await c.recheckAndDeleteDeviceCopy(id);
    expect(result.outcome, DeviceDeleteRecheckOutcome.kept);
    expect(result.reason, DeviceDeleteReason.manifestMismatch);
    expect(ble.deleteFrames.length, writesBefore);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test('a still-failing probe keeps the decision on recheck', () async {
    final ble = _RecheckBle();
    final store = await _identityStore();
    final c = _controller(
      ble,
      store: store,
      probe: (path) async => OpusSampleVerdict.undecodable,
    );
    final id = _newFileId();
    await _take(c, ble, id, frames: 3);
    c.files = [_entry(id, frames: 3)];
    await _finish(c, ble);
    expect((await _waitSettled(c, id)).reason,
        DeviceDeleteReason.localIncomplete);

    final result = await c.recheckAndDeleteDeviceCopy(id);
    expect(result.outcome, DeviceDeleteRecheckOutcome.kept);
    expect(result.reason, DeviceDeleteReason.localIncomplete);
    expect(ble.deleteCalls, 0);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test('no decision and refusal gates return unavailable with no write',
      () async {
    final ble = _RecheckBle();
    final c = _controller(
      ble,
      store: await _identityStore(),
      probe: (path) async => OpusSampleVerdict.undecodable,
    );
    final missing = _newFileId();
    final none = await c.recheckAndDeleteDeviceCopy(missing);
    expect(none.outcome, DeviceDeleteRecheckOutcome.unavailable);
    expect(none.reason, isNull);
    expect(ble.deleteFrames, isEmpty);

    Future<DeviceDeleteStatus> makeKept(int id) async {
      await _take(c, ble, id, frames: 3);
      c.files = [_entry(id, frames: 3)];
      await _finish(c, ble);
      return _waitSettled(c, id);
    }

    // Auto-delete off.
    final idOff = _newFileId();
    await makeKept(idOff);
    c.autoDeleteDeviceRecordings = false;
    final off = await c.recheckAndDeleteDeviceCopy(idOff);
    expect(off.outcome, DeviceDeleteRecheckOutcome.unavailable);
    expect(ble.deleteFrames, isEmpty);
    c.autoDeleteDeviceRecordings = true;

    // Disconnected / recording gates on a kept entry.
    final idRecord = _newFileId();
    await makeKept(idRecord);
    ble.connectedFlag = false;
    c.connected = false;
    final disconnected = await c.recheckAndDeleteDeviceCopy(idRecord);
    expect(disconnected.outcome, DeviceDeleteRecheckOutcome.unavailable);
    ble.connectedFlag = true;
    c.connected = true;
    c.recording = true;
    final recording = await c.recheckAndDeleteDeviceCopy(idRecord);
    expect(recording.outcome, DeviceDeleteRecheckOutcome.unavailable);
    c.recording = false;
    expect(ble.deleteFrames, isEmpty);
  });

  test('a new take with the same fileId makes recheck return fileIdReused',
      () async {
    final ble = _RecheckBle();
    final store = await _identityStore();
    final c = _controller(
      ble,
      store: store,
      probe: (path) async => OpusSampleVerdict.undecodable,
    );
    final id = _newFileId();
    await _take(c, ble, id, frames: 3);
    c.files = [_entry(id, frames: 3)];
    await _finish(c, ble);
    expect((await _waitSettled(c, id)).reason,
        DeviceDeleteReason.localIncomplete);
    final original = store.identityForFile(id)!;
    final tokenB = original.token + 100000;
    store.record(
      TakeIdentity(
        token: tokenB,
        fileId: id,
        owner: TakeOwner.app,
        phase: TakePhase.finalized,
        startedAt: DateTime.now(),
        updatedAt: DateTime.now().add(const Duration(hours: 1)),
        deviceSerial: original.deviceSerial,
        exactPath: original.exactPath,
        liveObserved: true,
      ),
    );
    expect(store.identityForFile(id)?.token, tokenB);

    final result = await c.recheckAndDeleteDeviceCopy(id);
    expect(result.outcome, DeviceDeleteRecheckOutcome.kept);
    expect(result.reason, DeviceDeleteReason.fileIdReused);
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test('a new controller loaded from disk has no in-memory decision to recheck',
      () async {
    final ble1 = _RecheckBle();
    final store1 = await _identityStore();
    final c1 = _controller(
      ble1,
      store: store1,
      probe: (path) async => OpusSampleVerdict.undecodable,
      registerTeardown: false,
    );
    final id = _newFileId();
    await _take(c1, ble1, id, frames: 3);
    c1.files = [_entry(id, frames: 3)];
    await _finish(c1, ble1);
    expect((await _waitSettled(c1, id)).reason,
        DeviceDeleteReason.localIncomplete);
    await store1.flush();
    c1.dispose();

    final ble2 = _RecheckBle();
    final store2 = await _identityStore(file: store1.debugFile);
    final c2 = _controller(ble2, store: store2, load: true);
    await _until(() => c2.settingsReady, reason: 'settings load');
    final writesBefore = ble2.writes.length;
    final result = await c2.recheckAndDeleteDeviceCopy(id);
    expect(result.outcome, DeviceDeleteRecheckOutcome.unavailable);
    expect(result.reason, isNull);
    expect(ble2.writes.length, writesBefore);
    expect(ble2.deleteFrames, isEmpty);
  });

  test('a disabled journal makes recheck unavailable with zero writes',
      () async {
    final kept = await _makeKeptEntry(journalEnabled: false);
    final result = await kept.c.recheckAndDeleteDeviceCopy(kept.id);
    expect(result.outcome, DeviceDeleteRecheckOutcome.unavailable);
    expect(result.reason, isNull);
    expect(kept.ble.deleteFrames, isEmpty);
    expect(kept.c.pendingDeviceDeleteCount, 0);
    expect(kept.c.deviceDeleteStatusForFileId(kept.id)?.stage,
        DeviceDeleteStage.kept);
  });

  test('a zero finalized timestamp in the snapshot is unavailable', () async {
    final ble = _RecheckBle();
    final store = await _identityStore();
    store.forcedEnabled = false;
    final c = _controller(
      ble,
      store: store,
      probe: (_) async => OpusSampleVerdict.ok,
      flushDelay: const Duration(seconds: 10),
    );
    final id = _newFileId();
    final path = _root.exportPath(id);
    File(path)
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync(List<int>.filled(4 * _frameBytes, 0x11));
    // A manifest shorter than the local copy cannot trigger the finalize-tail
    // offline pull, so the flush settles on a plain kept decision while
    // preserving the seeded zero timestamp in its snapshot. The row is display
    // state only: the decision needs the device to list that same manifest in
    // the inventory the held candidate asks for.
    c.files = [_entry(id, frames: 3)];
    ble.listEntries = {id: 3 * OfflineFileEntry.listUnitsPerFrame};
    c.seedPendingDeviceDeleteForTesting(
      fileId: id,
      opusPath: path,
      bytesReceived: 4 * _frameBytes,
      finalizedAtElapsed: Duration.zero,
    );

    await c.retryPendingDeviceDeletes();
    final status = await _waitSettled(c, id);
    expect(status.stage, DeviceDeleteStage.kept);
    expect(status.reason, DeviceDeleteReason.manifestMismatch);
    expect(c.deviceDeleteStatusFinalizedAtForTesting(id), Duration.zero);

    // Make the journal enabled and valid for this exact path, so only the
    // zero timestamp can reject the recheck (an allowed identity would
    // otherwise report fileIdReused when the snapshot token differs).
    store.forcedEnabled = true;
    store.record(
      TakeIdentity(
        token: 1,
        fileId: id,
        owner: TakeOwner.app,
        phase: TakePhase.finalized,
        startedAt: DateTime(2026, 1, 1, 9),
        updatedAt: DateTime(2026, 1, 1, 10),
        deviceSerial: 'dev-a',
        exactPath: path,
        liveObserved: true,
      ),
    );
    final result = await c.recheckAndDeleteDeviceCopy(id);
    expect(result.outcome, DeviceDeleteRecheckOutcome.unavailable);
    expect(result.reason, isNull);
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
    expect(c.deviceDeleteStatusFinalizedAtForTesting(id), Duration.zero);
  });

  test('a snapshot-less status written by an old path call site is '
      'unavailable', () async {
    final ble = _RecheckBle();
    final store = await _identityStore();
    final c = _controller(
      ble,
      store: store,
      probe: (_) async => OpusSampleVerdict.ok,
      flushDelay: const Duration(seconds: 10),
      preStartWait: Duration.zero,
    );
    final id = _newFileId();
    await _take(c, ble, id, frames: 3);
    // Leave the manifest missing through the done gate so the candidate is
    // held (never deleted) until the second start's drain proves idle; the
    // manual manifest is for a later recheck attempt.
    c.files = const [];
    await _finish(c, ble);
    c.files = [_entry(id, frames: 3)];

    expect(c.pendingDeviceDeleteCount, 1,
        reason: 'the long flush delay leaves the first candidate queued');
    ble.listEntries = <int, int>{};
    ble.listCurrentFileId = null;
    ble.listCurrentDuration = null;
    ble.probeRecording = false;
    expect(await c.startRecord(), isTrue, reason: 'second start is sent');
    final superseded = c.deviceDeleteStatusForFileId(id)!;
    expect(superseded.stage, DeviceDeleteStage.kept);
    expect(superseded.reason, DeviceDeleteReason.supersededByNewTake);
    expect(c.deviceDeleteStatusFinalizedAtForTesting(id), isNull,
        reason: 'the snapshot-less retirement clears the old snapshot');
    expect(c.pendingDeviceDeleteCount, 0);
    expect(ble.deleteFrames, isEmpty);

    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'second take stopped');
    final result = await c.recheckAndDeleteDeviceCopy(id);
    expect(result.outcome, DeviceDeleteRecheckOutcome.unavailable);
    expect(result.reason, isNull);
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test('recheck preserves the snapshot timestamp across a failing and a '
      'successful re-probe', () async {
    var probeCalls = 0;
    var verdict = OpusSampleVerdict.undecodable;
    Completer<void>? probeGate;
    final kept = await _makeKeptEntry(
      probe: (path) async {
        probeCalls++;
        if (verdict != OpusSampleVerdict.ok) return verdict;
        final gate = probeGate;
        if (gate != null) await gate.future;
        return OpusSampleVerdict.ok;
      },
    );
    final t0 = kept.c.deviceDeleteStatusFinalizedAtForTesting(kept.id);
    expect(t0, isNotNull);
    expect(t0, isNot(Duration.zero));
    expect(probeCalls, 1);

    final stillKept = await kept.c.recheckAndDeleteDeviceCopy(kept.id);
    expect(stillKept.outcome, DeviceDeleteRecheckOutcome.kept);
    expect(stillKept.reason, DeviceDeleteReason.localIncomplete);
    expect(probeCalls, 2, reason: 'the recheck runs the probe gate again');
    expect(kept.ble.deleteFrames, isEmpty);
    expect(kept.c.deviceDeleteStatusFinalizedAtForTesting(kept.id), t0);

    verdict = OpusSampleVerdict.ok;
    final gate = Completer<void>();
    probeGate = gate;
    final pending = kept.c.recheckAndDeleteDeviceCopy(kept.id);
    await _until(() => probeCalls == 3, reason: 'recheck probe in flight');
    expect(kept.c.pendingDeviceDeleteFinalizedAtForTesting(kept.id), t0,
        reason: 'the recheck candidate inherits the snapshot timestamp');
    expect(kept.c.deviceDeleteStatusFinalizedAtForTesting(kept.id), t0,
        reason: 'recheck does not rewrite the existing snapshot time');
    expect(kept.ble.deleteFrames, isEmpty,
        reason: 'the probe gate precedes the delete write');
    gate.complete();
    final deleted = await pending;
    expect(deleted.outcome, DeviceDeleteRecheckOutcome.deleted);
    expect(deleted.reason, isNull);
    expect(kept.ble.deleteFrames, hasLength(1));
    expect(kept.c.pendingDeviceDeleteCount, 0);
    expect(kept.c.deviceDeleteStatusFinalizedAtForTesting(kept.id), t0,
        reason: 'the confirmed decision keeps the original snapshot time');
  });

  test('a device-key take snapshot keeps deviceKeyTake on recheck without '
      'deleting', () async {
    final ble = _RecheckBle();
    final store = await _identityStore();
    final c = _controller(
      ble,
      store: store,
      probe: (_) async => OpusSampleVerdict.ok,
    );
    final id = _newFileId();
    await _take(c, ble, id, frames: 3);
    c.files = [_entry(id, frames: 3)];
    await _finishDeviceKey(c, ble);
    final kept = await _waitSettled(c, id);
    expect(kept.stage, DeviceDeleteStage.kept);
    expect(kept.reason, DeviceDeleteReason.deviceKeyTake);
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
    expect(c.deviceDeleteStatusFinalizedAtForTesting(id), isNotNull);

    final result = await c.recheckAndDeleteDeviceCopy(id);
    expect(result.outcome, DeviceDeleteRecheckOutcome.kept);
    expect(result.reason, DeviceDeleteReason.deviceKeyTake);
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
    expect(c.deviceDeleteStatusForFileId(id)?.reason,
        DeviceDeleteReason.deviceKeyTake);
  });

  test('an active Wi-Fi session or export blocks recheck without writes',
      () async {
    final kept = await _makeKeptEntry();
    for (final phase in [ExportPhase.awaitJoin, ExportPhase.transferring]) {
      kept.c.exportProgress = ExportProgress(phase: phase);
      final result = await kept.c.recheckAndDeleteDeviceCopy(kept.id);
      expect(result.outcome, DeviceDeleteRecheckOutcome.unavailable,
          reason: phase.name);
      expect(result.reason, isNull, reason: phase.name);
      expect(kept.ble.deleteFrames, isEmpty, reason: phase.name);
      expect(kept.c.pendingDeviceDeleteCount, 0, reason: phase.name);
      expect(kept.c.deviceDeleteStatusForFileId(kept.id)?.stage,
          DeviceDeleteStage.kept, reason: phase.name);
    }
    kept.c.exportProgress = ExportProgress();
  });

  test('an active BLE batch download blocks recheck without writes', () async {
    final pull = _HangingPull();
    final kept = await _makeKeptEntry(blePull: pull);
    final missingId = _newFileId();
    kept.c.files = [...kept.c.files, _entry(missingId, frames: 1)];
    final work = kept.c.downloadFilesOverBle([missingId]);
    await _until(() => pull.started, reason: 'batch pull in flight');
    expect(kept.c.bleBatchDownloadActive, isTrue);

    final result = await kept.c.recheckAndDeleteDeviceCopy(kept.id);
    expect(result.outcome, DeviceDeleteRecheckOutcome.unavailable);
    expect(result.reason, isNull);
    expect(kept.ble.deleteFrames, isEmpty);
    expect(kept.c.deviceDeleteStatusForFileId(kept.id)?.stage,
        DeviceDeleteStage.kept);

    pull.gate.complete();
    await work;
    await _until(
      () => !kept.c.bleBatchDownloadActive,
      reason: 'batch download finished',
    );
    expect(kept.c.pendingDeviceDeleteCount, 0);
  });

  test('an active single-file download blocks recheck without writes',
      () async {
    final kept = await _makeKeptEntry();
    kept.c.downloadingFileId = 987654321;
    final result = await kept.c.recheckAndDeleteDeviceCopy(kept.id);
    expect(result.outcome, DeviceDeleteRecheckOutcome.unavailable);
    expect(result.reason, isNull);
    expect(kept.ble.deleteFrames, isEmpty);
    expect(kept.c.deviceDeleteStatusForFileId(kept.id)?.stage,
        DeviceDeleteStage.kept);
    kept.c.downloadingFileId = null;
  });

  test('a running WAV cleanup blocks recheck without writes', () async {
    await _root.exportsDir.create(recursive: true);
    final cleanupId = _newFileId();
    final pair = writeWavPair(_root.exportsDir, cleanupId, frames: 2);
    final cleanupGate = Completer<OpusSampleVerdict>();
    var cleanupProbeStarted = false;
    final kept = await _makeKeptEntry(
      probe: (path) async {
        if (path == pair.opusPath) {
          cleanupProbeStarted = true;
          return cleanupGate.future;
        }
        return OpusSampleVerdict.undecodable;
      },
    );
    addTearDown(() {
      if (!cleanupGate.isCompleted) {
        cleanupGate.complete(OpusSampleVerdict.ok);
      }
    });

    await kept.c.refreshLocalFiles();
    final plan = await kept.c.prepareWavCleanup();
    expect(
      plan.candidates.map((candidate) => candidate.fileId),
      contains(cleanupId),
    );
    final cleanup = kept.c.executeWavCleanup(plan);
    await _until(
      () => cleanupProbeStarted,
      reason: 'WAV cleanup is parked on its probe',
    );

    final result = await kept.c.recheckAndDeleteDeviceCopy(kept.id);
    expect(result.outcome, DeviceDeleteRecheckOutcome.unavailable);
    expect(result.reason, isNull);
    expect(kept.ble.deleteFrames, isEmpty);
    expect(kept.c.deviceDeleteStatusForFileId(kept.id)?.stage,
        DeviceDeleteStage.kept);

    cleanupGate.complete(OpusSampleVerdict.ok);
    final outcome = await cleanup;
    expect(outcome.deleted, 1);
    expect(outcome.refusedReason, isNull);
    expect(kept.c.pendingDeviceDeleteCount, 0);
  });
}

class _RecheckBle extends ButtonBle {
  int deleteCalls = 0;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (isCommand(frame, RxCmd.transportType, RxCmd.deleteId)) {
      deleteCalls++;
      // A non-empty inventory omitting the deleted id confirms in one
      // generation, so recheck can settle synchronously with the delete write.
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

RecorderController _controller(
  _RecheckBle ble, {
  required TakeIdentityStore store,
  Future<OpusSampleVerdict> Function(String path)? probe,
  bool load = false,
  bool registerTeardown = true,
  BleFilePull? blePull,
  Duration flushDelay = const Duration(milliseconds: 20),
  Duration preStartWait = const Duration(milliseconds: 1500),
}) {
  final c = RecorderController(
    loadPersistedState: load,
    ble: ble,
    blePull: blePull,
    takeIdentityStore: store,
    opusSampleProbe: probe ?? (_) async => OpusSampleVerdict.ok,
    audioProfileSink: (_) async {},
    persistedDeviceLoader: load
        ? () async => (bound: false, device: null, info: null)
        : null,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeletePreStartWait: preStartWait,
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
  if (registerTeardown) addTearDown(c.dispose);
  return c;
}

Future<void> _take(
  RecorderController c,
  _RecheckBle ble,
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
    () => File(path).existsSync() && File(path).lengthSync() == frames * _frameBytes,
    reason: 'local copy flushed for $id',
  );
}

Future<void> _finish(RecorderController c, _RecheckBle ble) async {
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

Future<void> _finishDeviceKey(RecorderController c, _RecheckBle ble) async {
  // A device-key stop can deliver the 1A0A done before the status-0 frame. At
  // that moment the App take is still bound with appStopRequested=false, which
  // is what lets the delete gate record the kept snapshot.
  ble.emitFileDone();
  await _until(
    () => !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
    reason: 'device-key done final',
  );
  ble.emitStatus(0);
  await _until(() => !c.recording, reason: 'device-key stop confirmed');
  await _until(() => !c.blocksNewTake, reason: 'finalize settled');
}

Future<DeviceDeleteStatus> _waitSettled(
  RecorderController c,
  int id, {
  Duration timeout = const Duration(seconds: 3),
}) async {
  await _until(
    () {
      final status = c.deviceDeleteStatusForFileId(id);
      return status != null && status.stage != DeviceDeleteStage.pending;
    },
    timeout: timeout,
    reason: 'settled status for $id',
  );
  return c.deviceDeleteStatusForFileId(id)!;
}

class _JournalStore extends TakeIdentityStore {
  _JournalStore({super.debugFile, super.enabled});

  bool? forcedEnabled;

  @override
  bool get enabled => forcedEnabled ?? super.enabled;
}

Future<_JournalStore> _identityStore({
  File? file,
  bool enabled = true,
}) async {
  final dir = file == null
      ? await _root.root.createTemp('delete_recheck_identity_')
      : file.parent;
  final store = _JournalStore(
    debugFile: file ?? File(p.join(dir.path, 'take_identity.json')),
    enabled: enabled,
  );
  await store.load();
  addTearDown(() async {
    await store.close();
    if (file == null) {
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
      } catch (_) {}
    }
  });
  return store;
}

Future<
    ({
      RecorderController c,
      _RecheckBle ble,
      _JournalStore store,
      int id,
    })> _makeKeptEntry({
  Future<OpusSampleVerdict> Function(String path)? probe,
  bool journalEnabled = true,
  BleFilePull? blePull,
}) async {
  final ble = _RecheckBle();
  final store = await _identityStore(enabled: journalEnabled);
  final c = _controller(
    ble,
    store: store,
    probe: probe ?? (_) async => OpusSampleVerdict.undecodable,
    blePull: blePull,
  );
  addTearDown(c.dispose);
  final id = _newFileId();
  await _take(c, ble, id, frames: 3);
  c.files = [_entry(id, frames: 3)];
  await _finish(c, ble);
  final kept = await _waitSettled(c, id);
  expect(kept.stage, DeviceDeleteStage.kept);
  expect(kept.reason, DeviceDeleteReason.localIncomplete);
  expect(ble.deleteFrames, isEmpty);
  return (c: c, ble: ble, store: store, id: id);
}

class _HangingPull extends BleFilePull {
  _HangingPull()
    : super(
        packets: const Stream<DecodedPacket>.empty(),
        write: (_) async {},
        crypto: DeviceCrypto(),
      );

  final Completer<void> gate = Completer<void>();
  bool started = false;

  @override
  Future<String> pullFile(
    OfflineFileEntry file, {
    Duration timeout = const Duration(seconds: 90),
    void Function(int received, int expected)? onProgress,
    void Function()? onTransportStart,
    bool Function()? stillValid,
  }) async {
    started = true;
    onTransportStart?.call();
    await gate.future;
    throw StateError('cancelled');
  }
}

OfflineFileEntry _entry(int fileId, {required int frames}) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

int _idCounter = 0;

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 9000 + _idCounter++;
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
