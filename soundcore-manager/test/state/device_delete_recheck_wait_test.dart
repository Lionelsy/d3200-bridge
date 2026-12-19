// Waiting behavior when a device-delete recheck races an in-flight flush.
//
// Re-checking a kept decision while another delete flush is still running must
// wait for that single-flight flush to settle without busy polling, must stay
// bounded by a timeout, and must return unavailable (fail closed) when the
// wait times out or the controller is disposed. A recheck that did not finish
// waiting must never queue its candidate or write a delete.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/button_ble.dart';
import '../support/notification_isolation.dart';

late AppTestRoot _root;
const int _frameBytes = buttonFrameBytes;

typedef _WaitEnv = ({
  RecorderController c,
  _WaitBle ble,
  _ProbeScript probe,
  List<String> events,
  int idA,
  int idB,
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_delete_recheck_wait_');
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

  test('a recheck waits for the running flush without 5 ms polling and keeps '
      'deletes single-flight in order', () async {
    final env = await _twoKept(waitTimeout: const Duration(seconds: 5));
    final c = env.c;
    final ble = env.ble;
    final probe = env.probe;
    final events = env.events;
    final a = env.idA;
    final b = env.idB;

    probe.arm(a);
    addTearDown(probe.releaseAll);
    DeviceDeleteStage? aStageWhenBProbeStarted;
    probe.onStart = (fileId) {
      if (fileId == b) {
        aStageWhenBProbeStarted = c.deviceDeleteStatusForFileId(a)?.stage;
      }
    };

    final first = c.recheckAndDeleteDeviceCopy(a);
    await probe.waitStarted(a).timeout(const Duration(seconds: 2));

    var fiveMsTimers = 0;
    var secondDone = false;
    final second = runZoned(
      () async {
        final result = await c.recheckAndDeleteDeviceCopy(b);
        secondDone = true;
        return result;
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          if (duration == const Duration(milliseconds: 5)) {
            fiveMsTimers++;
          }
          return parent.createTimer(zone, duration, callback);
        },
      ),
    );

    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(secondDone, isFalse,
        reason: 'the recheck waits while the first flush still owns the lane');
    expect(fiveMsTimers, 0,
        reason: 'waiting must use a completion signal, not 5 ms polling');
    expect(probe.calls[b] ?? 0, 0,
        reason: 'the second candidate is not probed while the flush is running');
    expect(c.pendingDeviceDeleteIds, isNot(contains(b)),
        reason: 'the candidate is not queued before the wait finishes');
    expect(ble.deletedIds, isEmpty);

    probe.release(a);
    final firstResult = await first.timeout(const Duration(seconds: 3));
    final secondResult = await second.timeout(const Duration(seconds: 3));

    expect(firstResult.outcome, DeviceDeleteRecheckOutcome.deleted);
    expect(firstResult.reason, isNull);
    expect(secondResult.outcome, DeviceDeleteRecheckOutcome.deleted);
    expect(secondResult.reason, isNull);
    expect(fiveMsTimers, 0);
    expect(ble.deletedIds, [a, b],
        reason: 'deletes stay single-flight in the order the rechecks ran');
    expect(aStageWhenBProbeStarted, DeviceDeleteStage.deleted,
        reason: 'the first flush settles before the second flush starts');
    expect(c.pendingDeviceDeleteCount, 0);
    expect(c.deviceDeleteStatusForFileId(a)?.stage, DeviceDeleteStage.deleted);
    expect(c.deviceDeleteStatusForFileId(b)?.stage, DeviceDeleteStage.deleted);
    expect(
      events.where((event) => event.startsWith('probe:')).toList(),
      ['probe:$a:start', 'probe:$a:ok', 'probe:$b:start', 'probe:$b:ok'],
    );
    expect(events.indexOf('delete:$b'),
        greaterThan(events.indexOf('probe:$b:ok')));
  });

  test('a bounded wait returns unavailable without queuing or deleting the '
      'timed-out target', () async {
    const waitTimeout = Duration(milliseconds: 100);
    final env = await _twoKept(waitTimeout: waitTimeout);
    final c = env.c;
    final ble = env.ble;
    final probe = env.probe;
    final a = env.idA;
    final b = env.idB;

    probe.arm(a);
    addTearDown(probe.releaseAll);
    final keptBefore = c.deviceDeleteStatusForFileId(b);
    expect(keptBefore?.stage, DeviceDeleteStage.kept);

    final first = c.recheckAndDeleteDeviceCopy(a);
    await probe.waitStarted(a).timeout(const Duration(seconds: 2));

    final sw = Stopwatch()..start();
    final result = await c
        .recheckAndDeleteDeviceCopy(b)
        .timeout(const Duration(seconds: 2));
    sw.stop();

    expect(result.outcome, DeviceDeleteRecheckOutcome.unavailable);
    expect(result.reason, isNull);
    expect(
      sw.elapsed,
      greaterThanOrEqualTo(const Duration(milliseconds: 50)),
      reason: 'the refusal comes from waiting for the bounded timeout',
    );
    expect(sw.elapsed, lessThan(const Duration(seconds: 1)));
    expect(probe.calls[b] ?? 0, 0);
    expect(ble.deletedIds, isEmpty,
        reason: 'a timed-out recheck writes no delete');
    expect(c.pendingDeviceDeleteIds, isNot(contains(b)),
        reason: 'a timed-out candidate is not left queued');
    expect(c.deviceDeleteStatusForFileId(b), keptBefore,
        reason: 'the original kept decision is unchanged');

    // The running flush still finishes normally afterwards; the timed-out
    // target is never deleted by it or by a later automatic pass.
    probe.release(a);
    final firstResult = await first.timeout(const Duration(seconds: 2));
    expect(firstResult.outcome, DeviceDeleteRecheckOutcome.deleted);
    expect(firstResult.reason, isNull);
    expect(ble.deletedIds, [a]);
    expect(c.pendingDeviceDeleteCount, 0);
    expect(c.pendingDeviceDeleteIds, isNot(contains(b)));
    expect(c.deviceDeleteStatusForFileId(b), keptBefore);
    expect(c.deviceDeleteStatusForFileId(b)?.stage, DeviceDeleteStage.kept);
  });

  test('disposing while a recheck waits returns unavailable within the test '
      'budget without a delete', () async {
    final env = await _twoKept(waitTimeout: const Duration(seconds: 5));
    final c = env.c;
    final ble = env.ble;
    final probe = env.probe;
    final a = env.idA;
    final b = env.idB;

    probe.arm(a);
    addTearDown(probe.releaseAll);
    final first = c.recheckAndDeleteDeviceCopy(a);
    await probe.waitStarted(a).timeout(const Duration(seconds: 2));

    var secondDone = false;
    final second = () async {
      final result = await c.recheckAndDeleteDeviceCopy(b);
      secondDone = true;
      return result;
    }();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(secondDone, isFalse,
        reason: 'the recheck is parked waiting for the running flush');

    final sw = Stopwatch()..start();
    c.dispose();
    final result = await second.timeout(const Duration(seconds: 2));
    sw.stop();

    expect(secondDone, isTrue);
    expect(result.outcome, DeviceDeleteRecheckOutcome.unavailable);
    expect(result.reason, isNull);
    expect(sw.elapsed, lessThan(const Duration(seconds: 1)),
        reason: 'dispose wakes the waiter instead of burning the timeout');
    expect(probe.calls[b] ?? 0, 0);
    expect(ble.deletedIds, isEmpty);
    expect(c.pendingDeviceDeleteIds, isNot(contains(b)),
        reason: 'a disposed recheck never queues its candidate');

    probe.release(a);
    final firstResult = await first.timeout(const Duration(seconds: 2));
    expect(firstResult.outcome, DeviceDeleteRecheckOutcome.unavailable);
    expect(firstResult.reason, isNull);
    expect(ble.deletedIds, isEmpty, reason: 'no delete may follow dispose');
    expect(c.pendingDeviceDeleteIds, isNot(contains(b)));
  });
}

class _WaitBle extends ButtonBle {
  _WaitBle(this.events);

  final List<String> events;
  final List<int> deletedIds = <int>[];

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (isCommand(frame, RxCmd.transportType, RxCmd.deleteId)) {
      final id = readU32Le(frame, 9);
      deletedIds.add(id);
      events.add('delete:$id');
      // A non-empty inventory omitting the deleted id confirms in one
      // generation.
      listEntries = {999999999: 20};
      listCurrentFileId = null;
      listCurrentDuration = null;
    } else if (isCommand(frame, RxCmd.transportTypeAlt, RxCmd.fileListId)) {
      events.add('list');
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

class _ProbeScript {
  _ProbeScript(this.events);

  final List<String> events;
  OpusSampleVerdict verdict = OpusSampleVerdict.undecodable;
  final Map<int, Completer<OpusSampleVerdict>> _gates =
      <int, Completer<OpusSampleVerdict>>{};
  final Map<int, Completer<void>> _started = <int, Completer<void>>{};
  final Map<int, int> calls = <int, int>{};
  void Function(int fileId)? onStart;

  void arm(int fileId) {
    _gates[fileId] = Completer<OpusSampleVerdict>();
    _started[fileId] = Completer<void>();
  }

  Future<void> waitStarted(int fileId) => _started[fileId]!.future;

  void release(int fileId, {OpusSampleVerdict result = OpusSampleVerdict.ok}) {
    final gate = _gates.remove(fileId);
    if (gate != null && !gate.isCompleted) gate.complete(result);
  }

  void releaseAll() {
    for (final entry in _gates.entries) {
      if (!entry.value.isCompleted) {
        entry.value.complete(OpusSampleVerdict.ok);
      }
    }
    _gates.clear();
  }

  void beginOk() {
    verdict = OpusSampleVerdict.ok;
    events.clear();
    calls.clear();
  }

  Future<OpusSampleVerdict> call(String path) async {
    final fileId = int.parse(p.basenameWithoutExtension(path));
    calls[fileId] = (calls[fileId] ?? 0) + 1;
    events.add('probe:$fileId:start');
    onStart?.call(fileId);
    final started = _started[fileId];
    if (started != null && !started.isCompleted) started.complete();
    final gate = _gates[fileId];
    final result = gate != null ? await gate.future : verdict;
    events.add('probe:$fileId:${result.name}');
    return result;
  }
}

RecorderController _controller(
  _WaitBle ble, {
  required TakeIdentityStore store,
  required _ProbeScript probe,
  required Duration waitTimeout,
}) {
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    takeIdentityStore: store,
    opusSampleProbe: probe.call,
    audioProfileSink: (_) async {},
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeletePreStartWait: const Duration(milliseconds: 1500),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const [Duration(milliseconds: 40)],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    fileListPageTimeout: const Duration(milliseconds: 300),
    fileListRunTimeout: const Duration(seconds: 1),
    deviceDeleteRecheckWaitTimeout: waitTimeout,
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

Future<_WaitEnv> _twoKept({
  Duration waitTimeout = const Duration(seconds: 30),
}) async {
  final events = <String>[];
  final probe = _ProbeScript(events);
  final ble = _WaitBle(events);
  final store = await _identityStore();
  final c = _controller(
    ble,
    store: store,
    probe: probe,
    waitTimeout: waitTimeout,
  );
  addTearDown(c.dispose);
  final idA = _newFileId();
  final idB = _newFileId();

  await _take(c, ble, idA, frames: 3);
  c.files = [_entry(idA, frames: 3)];
  await _finish(c, ble);
  await _until(
    () => c.deviceDeleteStatusForFileId(idA)?.stage == DeviceDeleteStage.kept,
    reason: 'kept decision for $idA',
  );
  expect(c.deviceDeleteStatusForFileId(idA)?.reason,
      DeviceDeleteReason.localIncomplete);
  expect(ble.deletedIds, isEmpty);

  await _take(c, ble, idB, frames: 3);
  ble.listEntries = {
    idA: 3 * OfflineFileEntry.listUnitsPerFrame,
    idB: 3 * OfflineFileEntry.listUnitsPerFrame,
  };
  ble.listCurrentFileId = null;
  ble.listCurrentDuration = null;
  c.files = [_entry(idA, frames: 3), _entry(idB, frames: 3)];
  await _finish(c, ble);
  await _until(
    () => c.deviceDeleteStatusForFileId(idB)?.stage == DeviceDeleteStage.kept,
    reason: 'kept decision for $idB',
  );
  c.files = [_entry(idA, frames: 3), _entry(idB, frames: 3)];
  expect(c.deviceDeleteStatusForFileId(idB)?.reason,
      DeviceDeleteReason.localIncomplete);
  expect(c.pendingDeviceDeleteCount, 0);
  expect(ble.deletedIds, isEmpty);
  probe.beginOk();
  return (c: c, ble: ble, probe: probe, events: events, idA: idA, idB: idB);
}

Future<TakeIdentityStore> _identityStore() async {
  final dir = await _root.root.createTemp('delete_recheck_wait_identity_');
  final store = TakeIdentityStore(
    enabled: true,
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

Future<void> _take(
  RecorderController c,
  _WaitBle ble,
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

Future<void> _finish(RecorderController c, _WaitBle ble) async {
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

OfflineFileEntry _entry(int fileId, {required int frames}) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
);

int _idCounter = 0;

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 17000 + _idCounter++;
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
