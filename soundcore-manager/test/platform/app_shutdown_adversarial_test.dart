// Adversarial regression for "the user quit — is the device still recording,
// and could the quit path have deleted the only device copy?".
//
// These tests drive the *real* AppShutdownCoordinator and the *real*
// RecorderShutdownTarget from lib/platform/app_shutdown.dart. The real
// RecorderController is never constructed: its constructor binds TCP 17890,
// which this local regression must not touch. Instead _FakeRecorder mirrors the
// controller's deletion decision surface line by line (recorder_controller.dart
// references below), and every deletion trigger it receives is logged together
// with the state of the auto-delete gate at that instant. A harness self-check
// proves that the detector really does delete when the gate stays open, so the
// "no delete" assertions are not vacuous.
//
// Every ordering assertion is gate-based: while step N is held open by its
// Completer, the test asserts that step N+1 has not started. An implementation
// that fires steps with `unawaited` fails the first such assertion.

import 'dart:async';

import 'package:anker_recorder/main.dart';
import 'package:anker_recorder/platform/app_shutdown.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stand-in for RecorderController covering exactly what the shutdown path can
/// touch. Mirrored production lines (read in this session):
///  - `autoDeleteDeviceRecordings` is a plain public field (:2308); main.dart
///    writes it directly (:62-63), it does not call the public setter (:1655)
///    which would clear pending ids and persist the setting.
///  - realtime finalize enqueue gate (:959-980).
///  - status-0 enqueue gate (:3095-3111).
///  - pending flush gates (:3931, :3942) and the "never delete the only copy"
///    local-copy check (:3947-3955).
///  - `stopRecord()` sends 0x18/0x82 00 over `_sendChecked` (:2965-2976), which
///    awaits the GATT write (:2872-2894), and schedules a 2 s local fallback
///    (:2979-2986).
///  - `disconnect()` (:2785-2814) makes BleService emit `connection=false`,
///    which finalizes the realtime stream and would enqueue at :959-980 if the
///    gate were still open.
class _FakeRecorder extends ChangeNotifier {
  bool recording = false;
  bool paused = false;
  bool connected = true;

  /// recorder_controller.dart:2308 — plain field, direct write.
  bool autoDeleteDeviceRecordings = true;

  /// :2309 — ids queued for device-side deletion.
  final Set<int> pendingDeviceDeletes = {};

  /// Takes with a Mac-local export; the flush only deletes those (:3947-3951).
  final Set<int> exportedFileIds = {7, 9, 42, 55, 56};

  /// Ids that actually got a 0x1A/0x10 delete frame (:3958).
  final List<int> deletedDeviceFiles = [];

  /// Ordered shutdown / BLE sequence.
  final List<String> events = [];

  /// Every deletion trigger with the auto-delete gate value observed at that
  /// moment. If any entry ends in `autoDelete=true`, the gate was open.
  final List<String> gateLog = [];

  int stopCalls = 0;
  int disconnectCalls = 0;
  int stopScanCalls = 0;
  int connectingCalls = 0;
  int autoDeleteWrites = 0;
  int flushScheduled = 0;
  int flushCalls = 0;

  Object? stopError;
  Object? disconnectError;
  Completer<void>? stopGate;
  Completer<void>? disconnectGate;

  /// main.dart:62-63 — direct field write, no pending clear, no persist.
  void writeAutoDelete(bool value) {
    autoDeleteWrites++;
    autoDeleteDeviceRecordings = value;
  }

  /// recorder_controller.dart:2965-2987.
  Future<void> stopRecord() {
    stopCalls++;
    events.add('stopRecord(autoDelete=$autoDeleteDeviceRecordings)');
    final error = stopError;
    if (error != null) throw error;
    final gate = stopGate;
    if (gate != null) return gate.future.then((_) => _applyStop());
    _applyStop();
    return Future<void>.value();
  }

  /// Device answers status 0; the controller clears recording/paused.
  void _applyStop() {
    recording = false;
    paused = false;
    _onStatusZero(7);
    notifyListeners();
  }

  /// recorder_controller.dart:2979-2986 — the 2 s local stop fallback that runs
  /// when the device never sends status 0. It also lands in the :3095 branch.
  void applyLocalStopFallback() {
    if (!recording && !paused) return;
    recording = false;
    paused = false;
    _onStatusZero(7);
    notifyListeners();
  }

  /// recorder_controller.dart:2785-2814.
  Future<void> disconnect() {
    disconnectCalls++;
    events.add('ble.disconnect(autoDelete=$autoDeleteDeviceRecordings)');
    final error = disconnectError;
    if (error != null) throw error;
    // BleService emits connection=false; the realtime stream finalizes here.
    _onRealtimeFinalized(9);
    final gate = disconnectGate;
    if (gate != null) {
      return gate.future.then((_) {
        connected = false;
        notifyListeners();
      });
    }
    connected = false;
    return Future<void>.value();
  }

  Future<void> stopScan() async {
    stopScanCalls++;
    events.add('stopScan');
  }

  void enterConnectingPhase() {
    connectingCalls++;
    events.add('enterConnectingPhase');
  }

  /// recorder_controller.dart:959-980.
  void _onRealtimeFinalized(int fileId) {
    gateLog.add(
      'realtime-finalize($fileId):autoDelete=$autoDeleteDeviceRecordings',
    );
    if (!autoDeleteDeviceRecordings) return; // :960
    if (fileId <= 0) return; // :961-963
    if (pendingDeviceDeletes.add(fileId)) {
      flushScheduled++; // :974-979, 500 ms
    }
  }

  /// recorder_controller.dart:3095-3111.
  void _onStatusZero(int fileId) {
    gateLog.add('status-0($fileId):autoDelete=$autoDeleteDeviceRecordings');
    if (!autoDeleteDeviceRecordings) return; // :3095
    if (fileId <= 0) return; // :3100
    if (pendingDeviceDeletes.add(fileId)) {
      flushScheduled++; // :3105-3110, 2500 ms
    }
  }

  /// Test driver for frames that arrive after the cleanup already finished.
  void deliverStatusZero(int fileId) => _onStatusZero(fileId);

  /// Test driver for a late realtime finalize.
  void deliverRealtimeFinalized(int fileId) => _onRealtimeFinalized(fileId);

  /// recorder_controller.dart:3930-3965.
  void flushPendingDeviceDeletes({String origin = 'timer'}) {
    flushCalls++;
    gateLog.add('flush($origin):autoDelete=$autoDeleteDeviceRecordings');
    if (!autoDeleteDeviceRecordings) return; // :3931
    if (pendingDeviceDeletes.isEmpty) return; // :3932
    for (final id in pendingDeviceDeletes.toList()) {
      if (!autoDeleteDeviceRecordings) break; // :3942
      // :3947-3955 — keep the device file when there is no local copy.
      if (!exportedFileIds.contains(id)) continue;
      deletedDeviceFiles.add(id); // :3958
      pendingDeviceDeletes.remove(id);
    }
  }
}

class _FakeBridge {
  _FakeBridge({List<String>? events}) : events = events ?? [];

  final List<String> events;
  int stopCalls = 0;
  Completer<void>? gate;

  Future<void> stop() {
    stopCalls++;
    events.add('bridge.stop');
    return gate?.future ?? Future<void>.value();
  }
}

/// Mirrors main.dart:50-68 wiring; the adapter tear-offs are the same members
/// that production passes in.
AppShutdownCoordinator _coordinator(
  _FakeRecorder recorder,
  _FakeBridge bridge, {
  Duration totalBudget = const Duration(milliseconds: 2600),
  Duration maxStopWait = const Duration(seconds: 2),
  Duration stopCap = const Duration(milliseconds: 500),
  Duration disconnectCap = const Duration(milliseconds: 500),
  Duration bridgeCap = const Duration(milliseconds: 400),
  Duration reserve = const Duration(milliseconds: 1300),
}) {
  final target = RecorderShutdownTarget(
    // main.dart:51-63, verbatim.
    isRecordingOrPaused: () => recorder.recording || recorder.paused,
    stopRecord: recorder.stopRecord,
    disconnect: recorder.disconnect,
    stopScan: recorder.stopScan,
    enterConnectingPhase: recorder.enterConnectingPhase,
    isConnected: () => recorder.connected,
    changes: recorder,
    autoDeleteEnabled: () => recorder.autoDeleteDeviceRecordings,
    setAutoDeleteEnabled: recorder.writeAutoDelete,
  );
  return AppShutdownCoordinator(
    target: target,
    stopBridge: bridge.stop,
    totalBudget: totalBudget,
    maxStopWait: maxStopWait,
    stopCap: stopCap,
    disconnectCap: disconnectCap,
    bridgeCap: bridgeCap,
    reserve: reserve,
  );
}

/// Strict "the quit path did not disarm deletion protection" assertions.
void _expectNoDeviceDelete(_FakeRecorder recorder) {
  expect(recorder.autoDeleteDeviceRecordings, isFalse);
  expect(recorder.deletedDeviceFiles, isEmpty);
  // The triggers really happened, and every one of them observed the gate shut.
  expect(recorder.gateLog, isNotEmpty);
  expect(recorder.gateLog, everyElement(endsWith('autoDelete=false')));
}

const _recordingExitEvents = <String>[
  'stopRecord(autoDelete=false)',
  'enterConnectingPhase',
  'ble.disconnect(autoDelete=false)',
  'stopScan',
  'bridge.stop',
];

void main() {
  group('quit while recording', () {
    test('stop runs before BLE teardown, bridge stop is last, no delete', () async {
      final recorder = _FakeRecorder()..recording = true;
      final bridge = _FakeBridge(events: recorder.events);
      recorder.stopGate = Completer<void>();
      recorder.disconnectGate = Completer<void>();
      final coordinator = _coordinator(recorder, bridge);

      final run = coordinator.run();
      await pumpEventQueue();

      // Step 1 is held open: nothing may have moved past it.
      expect(recorder.events, ['stopRecord(autoDelete=false)']);
      expect(recorder.autoDeleteDeviceRecordings, isFalse);
      expect(recorder.autoDeleteWrites, 1);
      expect(recorder.disconnectCalls, 0);
      expect(bridge.stopCalls, 0);

      // Stop confirms (status 0) — teardown may start, but the bridge may not.
      recorder.stopGate!.complete();
      await pumpEventQueue();
      expect(recorder.events, [
        'stopRecord(autoDelete=false)',
        'enterConnectingPhase',
        'ble.disconnect(autoDelete=false)',
      ]);
      expect(recorder.disconnectCalls, 1);
      // stopScan is part of the same disconnect step and must wait for the
      // gated BLE teardown; the bridge must wait for the whole step.
      expect(recorder.stopScanCalls, 0);
      expect(bridge.stopCalls, 0);

      recorder.disconnectGate!.complete();
      final outcome = await run;

      expect(recorder.events, _recordingExitEvents);
      expect(bridge.stopCalls, 1);
      expect(outcome.wasRecordingOrPaused, isTrue);
      expect(outcome.stopRequested, isTrue);
      expect(outcome.stopConfirmed, isTrue);
      expect(outcome.ok, isTrue);
      expect(outcome.timedOut, isEmpty);
      expect(outcome.errors, isEmpty);

      // Device-copy safety: the stop's status-0 and the disconnect-induced
      // realtime finalize both arrived while the gate was already shut, and no
      // delete frame was sent.
      expect(recorder.gateLog, [
        'status-0(7):autoDelete=false',
        'realtime-finalize(9):autoDelete=false',
      ]);
      expect(recorder.flushScheduled, 0);
      expect(recorder.flushCalls, 0);
      _expectNoDeviceDelete(recorder);
      expect(recorder.deletedDeviceFiles, isEmpty);
    });
  });

  group('quit while paused', () {
    test('a paused take still gets stop before disconnect, no delete', () async {
      final recorder = _FakeRecorder()..paused = true;
      final bridge = _FakeBridge(events: recorder.events);
      recorder.stopGate = Completer<void>();
      final coordinator = _coordinator(recorder, bridge);

      final run = coordinator.run();
      await pumpEventQueue();
      // The probe is `recording || recordingPaused` (main.dart:51-52): a paused
      // take must not be mistaken for idle.
      expect(recorder.events, ['stopRecord(autoDelete=false)']);
      expect(recorder.disconnectCalls, 0);
      expect(bridge.stopCalls, 0);

      recorder.stopGate!.complete();
      final outcome = await run;

      expect(recorder.events, _recordingExitEvents);
      expect(recorder.stopCalls, 1);
      expect(outcome.wasRecordingOrPaused, isTrue);
      expect(outcome.stopRequested, isTrue);
      expect(outcome.stopConfirmed, isTrue);
      expect(outcome.ok, isTrue);
      _expectNoDeviceDelete(recorder);
    });
  });

  group('quit while idle', () {
    test('only disconnect + bridge, and deletes are disarmed before BLE leaves', () async {
      final recorder = _FakeRecorder();
      final bridge = _FakeBridge(events: recorder.events);
      recorder.disconnectGate = Completer<void>();
      final coordinator = _coordinator(recorder, bridge);

      final run = coordinator.run();
      await pumpEventQueue();

      expect(recorder.stopCalls, 0);
      expect(recorder.events, [
        'enterConnectingPhase',
        'ble.disconnect(autoDelete=false)',
      ]);
      expect(bridge.stopCalls, 0);

      recorder.disconnectGate!.complete();
      final outcome = await run;

      expect(recorder.events, const [
        'enterConnectingPhase',
        'ble.disconnect(autoDelete=false)',
        'stopScan',
        'bridge.stop',
      ]);
      expect(recorder.stopCalls, 0);
      expect(recorder.autoDeleteWrites, 1, reason: 'disconnect suppresses too');
      expect(outcome.stopRequested, isFalse);
      expect(outcome.stopConfirmed, isFalse);
      expect(outcome.ok, isTrue);
      _expectNoDeviceDelete(recorder);
      expect(recorder.gateLog, ['realtime-finalize(9):autoDelete=false']);
      expect(recorder.flushScheduled, 0);
    });
  });

  group('stop fails', () {
    test('a throw is recorded and BLE teardown + bridge still run, bridge last', () async {
      final recorder = _FakeRecorder()
        ..recording = true
        ..stopError = StateError('0x82 00 write failed');
      final bridge = _FakeBridge(events: recorder.events);
      final coordinator = _coordinator(
        recorder,
        bridge,
        totalBudget: const Duration(milliseconds: 300),
        stopCap: const Duration(milliseconds: 40),
        maxStopWait: const Duration(milliseconds: 25),
        reserve: const Duration(milliseconds: 40),
        disconnectCap: const Duration(milliseconds: 40),
        bridgeCap: const Duration(milliseconds: 20),
      );

      final outcome = await coordinator.run();
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(recorder.events, _recordingExitEvents);
      expect(bridge.stopCalls, 1);
      expect(outcome.errors, anyElement(contains('stop')));
      expect(outcome.errors, anyElement(contains('0x82 00 write failed')));
      expect(outcome.timedOut, contains('wait'));
      expect(outcome.stopConfirmed, isFalse);
      expect(outcome.ok, isFalse);
      _expectNoDeviceDelete(recorder);
      // A cleanup failure must still let the app quit.
      expect(await coordinator.handleShutdownCall(), isTrue);
    });

    test('a stop that never returns is capped; teardown, bridge and gate still hold', () async {
      final recorder = _FakeRecorder()..recording = true;
      final bridge = _FakeBridge(events: recorder.events);
      recorder.stopGate = Completer<void>(); // never completes during the run
      final coordinator = _coordinator(
        recorder,
        bridge,
        totalBudget: const Duration(milliseconds: 250),
        stopCap: const Duration(milliseconds: 30),
        maxStopWait: const Duration(milliseconds: 20),
        reserve: const Duration(milliseconds: 40),
        disconnectCap: const Duration(milliseconds: 30),
        bridgeCap: const Duration(milliseconds: 20),
      );

      final outcome = await coordinator.run();

      expect(outcome.timedOut, contains('stop'));
      expect(outcome.timedOut, contains('wait'));
      expect(outcome.stopConfirmed, isFalse);
      expect(recorder.events, _recordingExitEvents);
      expect(bridge.stopCalls, 1);
      _expectNoDeviceDelete(recorder);

      // The BLE write finally lands after the app already moved on and the
      // device answers status 0 late. The suppression window must still hold.
      recorder.stopGate!.complete();
      await pumpEventQueue();
      expect(recorder.gateLog, contains('status-0(7):autoDelete=false'));

      // A delayed flush (0.5 s / 2.5 s in production) that fires after the
      // quit must not send the delete either.
      recorder.flushPendingDeviceDeletes(origin: 'post-exit');
      expect(recorder.deletedDeviceFiles, isEmpty);
      expect(recorder.pendingDeviceDeletes, isEmpty);
    });

    test('a device that never confirms stop cannot make the fallback delete', () async {
      final recorder = _FakeRecorder()..recording = true;
      final bridge = _FakeBridge(events: recorder.events);
      recorder.stopGate = Completer<void>();
      final coordinator = _coordinator(
        recorder,
        bridge,
        totalBudget: const Duration(milliseconds: 250),
        stopCap: const Duration(milliseconds: 30),
        maxStopWait: const Duration(milliseconds: 20),
        reserve: const Duration(milliseconds: 40),
        disconnectCap: const Duration(milliseconds: 30),
        bridgeCap: const Duration(milliseconds: 20),
      );

      await coordinator.run();

      // recorder_controller.dart:2979-2986 would flip the state locally 2 s
      // after the stop even though the device may still be recording.
      recorder.applyLocalStopFallback();
      expect(recorder.gateLog, contains('status-0(7):autoDelete=false'));
      recorder.flushPendingDeviceDeletes(origin: 'fallback-flush');
      expect(recorder.deletedDeviceFiles, isEmpty);
      expect(recorder.pendingDeviceDeletes, isEmpty);
      _expectNoDeviceDelete(recorder);
    });
  });

  group('repeat exit requests', () {
    test('concurrent and late quit requests run the cleanup exactly once', () async {
      final recorder = _FakeRecorder()..recording = true;
      final bridge = _FakeBridge(events: recorder.events);
      recorder.stopGate = Completer<void>();
      final coordinator = _coordinator(recorder, bridge);
      final handler = buildMenuBarCallHandler(
        startRecording: () async {},
        pauseRecording: () async {},
        stopRecording: () async {},
        setAudioProfile: (_) {},
        shutdown: coordinator,
      );

      final first = coordinator.run();
      final second = coordinator.run();
      final third = coordinator.handleShutdownCall();
      final fourth = handler(
        const MethodCall(AppShutdownCoordinator.shutdownMethod),
      );
      await pumpEventQueue();

      // Four entry points, one stop so far, nothing past it.
      expect(recorder.stopCalls, 1);
      expect(recorder.disconnectCalls, 0);
      expect(identical(first, second), isTrue);

      recorder.stopGate!.complete();
      final outcome = await first;
      expect(await second, same(outcome));
      expect(await third, isTrue);
      expect(await fourth, isTrue);

      expect(recorder.events, _recordingExitEvents);
      expect(recorder.stopCalls, 1);
      expect(recorder.disconnectCalls, 1);
      expect(recorder.stopScanCalls, 1);
      expect(recorder.connectingCalls, 1);
      expect(bridge.stopCalls, 1);
      expect(recorder.autoDeleteWrites, 1);

      // A quit request arriving after cleanup finished must not repeat it.
      expect(await coordinator.handleShutdownCall(), isTrue);
      expect(await coordinator.run(), same(outcome));
      expect(
        await handler(const MethodCall(AppShutdownCoordinator.shutdownMethod)),
        isTrue,
      );
      expect(recorder.stopCalls, 1);
      expect(recorder.disconnectCalls, 1);
      expect(bridge.stopCalls, 1);
      expect(recorder.autoDeleteWrites, 1);
      _expectNoDeviceDelete(recorder);
    });
  });

  group('device-copy safety on every path', () {
    Future<void> expectNoDeletesOnExit(
      String label,
      void Function(_FakeRecorder recorder) prepare,
    ) async {
      final recorder = _FakeRecorder();
      prepare(recorder);
      // Queued before the quit (e.g. the pause finalize at :968) and already
      // has a Mac-local copy, so an armed flush would delete it.
      recorder.pendingDeviceDeletes.add(42);
      final bridge = _FakeBridge(events: recorder.events);
      final coordinator = _coordinator(
        recorder,
        bridge,
        totalBudget: const Duration(milliseconds: 300),
        stopCap: const Duration(milliseconds: 40),
        maxStopWait: const Duration(milliseconds: 25),
        reserve: const Duration(milliseconds: 40),
        disconnectCap: const Duration(milliseconds: 40),
        bridgeCap: const Duration(milliseconds: 20),
      );

      expect(await coordinator.handleShutdownCall(), isTrue, reason: label);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(recorder.autoDeleteDeviceRecordings, isFalse, reason: label);
      expect(recorder.deletedDeviceFiles, isEmpty, reason: label);
      // The pre-quit id stays queued and is never sent; the public setter
      // (:1655) would have cleared it, the direct field write must not matter.
      expect(recorder.pendingDeviceDeletes, {42}, reason: label);

      // Frames that can still arrive while the native reply is in flight.
      recorder.deliverStatusZero(55);
      recorder.deliverRealtimeFinalized(56);
      recorder.flushPendingDeviceDeletes(origin: 'post-exit');
      expect(recorder.deletedDeviceFiles, isEmpty, reason: label);
      expect(recorder.pendingDeviceDeletes, {42}, reason: label);
      _expectNoDeviceDelete(recorder);
    }

    test('recording', () => expectNoDeletesOnExit('recording', (r) {
          r.recording = true;
        }));

    test('paused', () => expectNoDeletesOnExit('paused', (r) {
          r.paused = true;
        }));

    test('idle', () => expectNoDeletesOnExit('idle', (r) {}));

    test('stop throws', () => expectNoDeletesOnExit('stop throws', (r) {
          r.recording = true;
          r.stopError = StateError('write failed');
        }));

    test('harness self-check: with the gate open the same fake deletes', () {
      final recorder = _FakeRecorder();
      recorder.pendingDeviceDeletes.add(42);
      recorder.flushPendingDeviceDeletes(origin: 'sanity');
      expect(recorder.deletedDeviceFiles, [42]);
      expect(recorder.pendingDeviceDeletes, isEmpty);
    });
  });

  group('extra adversarial paths', () {
    test('a hung disconnect still reaches the bridge stop, which stays last', () async {
      final recorder = _FakeRecorder();
      final bridge = _FakeBridge(events: recorder.events);
      recorder.disconnectGate = Completer<void>();
      final coordinator = _coordinator(
        recorder,
        bridge,
        totalBudget: const Duration(milliseconds: 200),
        disconnectCap: const Duration(milliseconds: 30),
        bridgeCap: const Duration(milliseconds: 20),
      );

      final outcome = await coordinator.run();
      expect(outcome.timedOut, contains('disconnect'));
      expect(recorder.events, const [
        'enterConnectingPhase',
        'ble.disconnect(autoDelete=false)',
        'bridge.stop',
      ]);
      expect(bridge.stopCalls, 1);

      // The teardown finishes late; it must not restart the bridge or delete.
      recorder.disconnectGate!.complete();
      await pumpEventQueue();
      expect(bridge.stopCalls, 1);
      expect(recorder.stopScanCalls, 1);
      expect(recorder.deletedDeviceFiles, isEmpty);
      _expectNoDeviceDelete(recorder);
    });

    test('a throwing recording-state probe is treated as recording: stop is attempted', () async {
      final recorder = _FakeRecorder();
      final bridge = _FakeBridge(events: recorder.events);
      final target = RecorderShutdownTarget(
        isRecordingOrPaused: () => throw StateError('state unavailable'),
        stopRecord: recorder.stopRecord,
        disconnect: recorder.disconnect,
        stopScan: recorder.stopScan,
        enterConnectingPhase: recorder.enterConnectingPhase,
        isConnected: () => recorder.connected,
        changes: recorder,
        autoDeleteEnabled: () => recorder.autoDeleteDeviceRecordings,
        setAutoDeleteEnabled: recorder.writeAutoDelete,
      );
      final coordinator = AppShutdownCoordinator(
        target: target,
        stopBridge: bridge.stop,
        totalBudget: const Duration(milliseconds: 300),
        stopCap: const Duration(milliseconds: 40),
        maxStopWait: const Duration(milliseconds: 25),
        reserve: const Duration(milliseconds: 40),
        disconnectCap: const Duration(milliseconds: 40),
        bridgeCap: const Duration(milliseconds: 20),
      );

      final outcome = await coordinator.run();
      expect(recorder.stopCalls, 1);
      expect(
        recorder.events,
        _recordingExitEvents,
      );
      expect(outcome.wasRecordingOrPaused, isTrue);
      expect(outcome.stopRequested, isTrue);
      // The adapter's wait re-probes the same throwing getter; that failure is
      // recorded instead of being allowed to hang or crash the quit.
      expect(outcome.errors, anyElement(contains('wait')));
      expect(await coordinator.handleShutdownCall(), isTrue);
      _expectNoDeviceDelete(recorder);
    });
  });
}
