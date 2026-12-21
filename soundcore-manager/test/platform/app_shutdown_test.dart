import 'dart:async';

import 'package:anker_recorder/audio/audio_profile.dart';
import 'package:anker_recorder/main.dart';
import 'package:anker_recorder/platform/app_shutdown.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Fake recorder. Gates per step let each test prove the coordinator never
/// starts step N+1 before step N has finished (an `unawaited` chain would
/// fail the first assertion).
class _FakeTarget implements ShutdownTarget {
  _FakeTarget({this.recording = false, this.paused = false});

  bool recording;
  bool paused;
  bool waitResult = true;

  Object? stopError;
  Object? waitError;
  Object? disconnectError;

  Completer<void>? stopGate;
  Completer<void>? waitGate;
  Completer<void>? disconnectGate;
  Completer<void>? hotspotGate;
  Object? hotspotError;

  final List<String> calls = [];
  int stopCalls = 0;
  int waitCalls = 0;
  int disconnectCalls = 0;
  int hotspotCalls = 0;
  Duration? lastWaitTimeout;

  @override
  bool get isRecordingOrPaused => recording || paused;

  @override
  Future<void> stopRecording() {
    stopCalls++;
    calls.add('stop');
    final error = stopError;
    if (error != null) return Future<void>.error(error);
    final gate = stopGate;
    return gate?.future ?? Future<void>.value();
  }

  @override
  Future<bool> waitUntilStopped(Duration timeout) async {
    waitCalls++;
    calls.add('wait');
    lastWaitTimeout = timeout;
    final error = waitError;
    if (error != null) throw error;
    final gate = waitGate;
    if (gate != null) await gate.future;
    return waitResult;
  }

  @override
  Future<void> disconnect() {
    disconnectCalls++;
    calls.add('disconnect');
    final error = disconnectError;
    if (error != null) return Future<void>.error(error);
    final gate = disconnectGate;
    return gate?.future ?? Future<void>.value();
  }

  @override
  Future<void> leaveDeviceHotspot() {
    hotspotCalls++;
    final error = hotspotError;
    if (error != null) return Future<void>.error(error);
    final gate = hotspotGate;
    return gate?.future ?? Future<void>.value();
  }
}

RecorderShutdownTarget _adapter({
  required bool Function() isRecordingOrPaused,
  required Listenable changes,
  Future<void> Function()? stopRecord,
  Future<void> Function()? disconnect,
  Future<void> Function()? stopScan,
  void Function()? enterConnectingPhase,
  bool Function()? isConnected,
  bool Function()? autoDeleteEnabled,
  void Function(bool enabled)? setAutoDeleteEnabled,
}) {
  return RecorderShutdownTarget(
    isRecordingOrPaused: isRecordingOrPaused,
    stopRecord: stopRecord ?? () async {},
    disconnect: disconnect ?? () async {},
    stopScan: stopScan ?? () async {},
    enterConnectingPhase: enterConnectingPhase ?? () {},
    isConnected: isConnected ?? () => false,
    changes: changes,
    autoDeleteEnabled: autoDeleteEnabled ?? () => false,
    setAutoDeleteEnabled: setAutoDeleteEnabled ?? (_) {},
  );
}

void main() {
  group('AppShutdownCoordinator', () {
    test(
      'recording exit runs stop → wait → disconnect → bridge in order',
      () async {
        final target = _FakeTarget(recording: true)
          ..stopGate = Completer<void>()
          ..waitGate = Completer<void>()
          ..disconnectGate = Completer<void>();
        var bridgeCalls = 0;
        final coordinator = AppShutdownCoordinator(
          target: target,
          stopBridge: () async {
            bridgeCalls++;
          },
        );

        final running = coordinator.run();
        await pumpEventQueue();
        expect(target.calls, ['stop']);
        expect(target.disconnectCalls, 0);
        expect(bridgeCalls, 0);

        // The device applied status 0 while the stop step was still in flight.
        target.recording = false;
        target.stopGate!.complete();
        await pumpEventQueue();
        expect(target.calls, ['stop', 'wait']);
        expect(target.disconnectCalls, 0);
        expect(bridgeCalls, 0);

        target.waitGate!.complete();
        await pumpEventQueue();
        expect(target.calls, ['stop', 'wait', 'disconnect']);
        expect(bridgeCalls, 0);

        target.disconnectGate!.complete();
        final outcome = await running;
        expect(target.stopCalls, 1);
        expect(target.waitCalls, 1);
        expect(target.disconnectCalls, 1);
        expect(bridgeCalls, 1);
        expect(outcome.wasRecordingOrPaused, isTrue);
        expect(outcome.stopRequested, isTrue);
        expect(outcome.stopConfirmed, isTrue);
        expect(outcome.ok, isTrue);
      },
    );

    test('paused take still sends stop before disconnecting', () async {
      final target = _FakeTarget(paused: true)
        ..stopGate = Completer<void>()
        ..waitGate = Completer<void>();
      var bridgeCalls = 0;
      final coordinator = AppShutdownCoordinator(
        target: target,
        stopBridge: () async {
          bridgeCalls++;
        },
      );

      final running = coordinator.run();
      await pumpEventQueue();
      expect(target.calls, ['stop']);
      expect(target.disconnectCalls, 0);

      target.paused = false;
      target.stopGate!.complete();
      await pumpEventQueue();
      expect(target.calls, ['stop', 'wait']);

      target.waitGate!.complete();
      await pumpEventQueue();
      expect(target.calls, ['stop', 'wait', 'disconnect']);
      final outcome = await running;
      expect(bridgeCalls, 1);
      expect(outcome.stopConfirmed, isTrue);
    });

    test(
      'not recording: no stop/wait, disconnect still gates bridge',
      () async {
        final target = _FakeTarget()..disconnectGate = Completer<void>();
        var bridgeCalls = 0;
        final coordinator = AppShutdownCoordinator(
          target: target,
          stopBridge: () async {
            bridgeCalls++;
          },
        );

        final running = coordinator.run();
        await pumpEventQueue();
        expect(target.calls, ['disconnect']);
        expect(target.stopCalls, 0);
        expect(target.waitCalls, 0);
        expect(bridgeCalls, 0);

        target.disconnectGate!.complete();
        final outcome = await running;
        expect(bridgeCalls, 1);
        expect(outcome.stopRequested, isFalse);
        expect(outcome.stopConfirmed, isFalse);
        expect(outcome.ok, isTrue);
      },
    );

    test('hotspot shutdown hook runs after disconnect and before bridge',
        () async {
      final target = _FakeTarget()
        ..disconnectGate = Completer<void>()
        ..hotspotGate = Completer<void>();
      var bridgeCalls = 0;
      final coordinator = AppShutdownCoordinator(
        target: target,
        stopBridge: () async {
          bridgeCalls++;
        },
      );

      final running = coordinator.run();
      await pumpEventQueue();
      expect(target.disconnectCalls, 1);
      expect(target.hotspotCalls, 0);
      expect(bridgeCalls, 0);

      target.disconnectGate!.complete();
      await pumpEventQueue();
      expect(target.hotspotCalls, 1);
      expect(bridgeCalls, 0);

      target.hotspotGate!.complete();
      final outcome = await running;
      expect(bridgeCalls, 1);
      expect(outcome.ok, isTrue);
    });

    test('hotspot hook failure is recorded and the bridge still stops', () async {
      final target = _FakeTarget()
        ..hotspotError = StateError('wi-fi hook failed');
      var bridgeCalls = 0;
      final coordinator = AppShutdownCoordinator(
        target: target,
        stopBridge: () async {
          bridgeCalls++;
        },
      );

      final outcome = await coordinator.run();
      expect(target.hotspotCalls, 1);
      expect(bridgeCalls, 1);
      expect(outcome.errors, anyElement(contains('hotspot')));
      expect(outcome.ok, isFalse);
    });

    test('stop failure is recorded and later steps still run', () async {
      final target = _FakeTarget(recording: true)
        ..stopError = StateError('ble write failed');
      var bridgeCalls = 0;
      final logs = <String>[];
      final coordinator = AppShutdownCoordinator(
        target: target,
        stopBridge: () async {
          bridgeCalls++;
        },
        log: logs.add,
      );

      final outcome = await coordinator.run();
      expect(target.disconnectCalls, 1);
      expect(bridgeCalls, 1);
      expect(outcome.errors, anyElement(contains('stop')));
      expect(outcome.ok, isFalse);
      expect(logs.join('\n'), contains('stop'));
      expect(logs.join('\n'), contains('wasRecording=true'));
    });

    test(
      'stop that never returns times out and later steps still run',
      () async {
        final target = _FakeTarget(recording: true)
          ..stopGate = Completer<void>();
        var bridgeCalls = 0;
        final coordinator = AppShutdownCoordinator(
          target: target,
          stopBridge: () async {
            bridgeCalls++;
          },
          stopCap: const Duration(milliseconds: 20),
          maxStopWait: const Duration(milliseconds: 20),
        );

        final outcome = await coordinator.run();
        expect(outcome.timedOut, contains('stop'));
        expect(outcome.ok, isFalse);
        expect(target.disconnectCalls, 1);
        expect(bridgeCalls, 1);
        expect(outcome.elapsed, lessThan(const Duration(seconds: 1)));
      },
    );

    test(
      'disconnect and bridge failures are recorded, exit still allowed',
      () async {
        final target = _FakeTarget()..disconnectError = StateError('ble gone');
        final coordinator = AppShutdownCoordinator(
          target: target,
          stopBridge: () async => throw StateError('helper locked'),
        );

        final outcome = await coordinator.run();
        expect(outcome.errors, anyElement(contains('disconnect')));
        expect(outcome.errors, anyElement(contains('bridge')));
        expect(outcome.ok, isFalse);
        expect(await coordinator.handleShutdownCall(), isTrue);
      },
    );

    test('state that never clears is reported as a wait timeout', () async {
      final target = _FakeTarget(recording: true)..waitResult = false;
      var bridgeCalls = 0;
      final coordinator = AppShutdownCoordinator(
        target: target,
        stopBridge: () async {
          bridgeCalls++;
        },
        maxStopWait: const Duration(milliseconds: 20),
      );

      final outcome = await coordinator.run();
      expect(outcome.timedOut, contains('wait'));
      expect(outcome.stopConfirmed, isFalse);
      expect(target.disconnectCalls, 1);
      expect(bridgeCalls, 1);
    });

    test(
      'repeated and concurrent exit requests run the cleanup once',
      () async {
        final target = _FakeTarget(recording: true);
        var bridgeCalls = 0;
        final coordinator = AppShutdownCoordinator(
          target: target,
          stopBridge: () async {
            bridgeCalls++;
          },
        );

        final first = coordinator.run();
        final second = coordinator.run();
        expect(identical(first, second), isTrue);
        final outcome = await first;
        expect(await second, same(outcome));
        expect(target.stopCalls, 1);
        expect(target.waitCalls, 1);
        expect(target.disconnectCalls, 1);
        expect(bridgeCalls, 1);

        expect(await coordinator.handleShutdownCall(), isTrue);
        expect(await coordinator.handleShutdownCall(), isTrue);
        expect(target.disconnectCalls, 1);
        expect(bridgeCalls, 1);
      },
    );

    test('默认预留覆盖 disconnect + hotspot + bridge + asr，wait 预算只吃剩余额度', () async {
      final target = _FakeTarget(recording: true);
      final coordinator = AppShutdownCoordinator(
        target: target,
        stopBridge: () async {},
        stopAsr: () async {},
      );

      expect(
        coordinator.reserve,
        greaterThanOrEqualTo(
          coordinator.disconnectCap +
              coordinator.hotspotCap +
              coordinator.bridgeCap +
              coordinator.bridgeCap,
        ),
        reason:
            '停止等待必须为 disconnect、hotspot、bridge、asr 四步各留出上限时间，'
            '否则退出时 disconnect、hotspot 与 asr 会被总预算挤掉',
      );

      final outcome = await coordinator.run();
      final waitCap = target.lastWaitTimeout;
      expect(waitCap, isNotNull, reason: '录音中退出会进入「等待状态清除」步骤');

      // waitCap = min(maxStopWait, totalBudget − 已用 − reserve)。已用的只有
      // 一个立即返回的 stop 步骤，所以预留必须原封不动地留在等待之外。
      expect(
        waitCap!,
        lessThanOrEqualTo(coordinator.totalBudget - coordinator.reserve),
        reason: '等待状态清除不得吃掉为后续步骤预留的预算',
      );
      expect(
        waitCap + coordinator.reserve,
        greaterThanOrEqualTo(
          coordinator.totalBudget - const Duration(milliseconds: 250),
        ),
        reason: '除已用掉的几毫秒外，剩余预算应全部作为等待上限（不重复扣减）',
      );
      expect(outcome.timedOut, isEmpty);
      expect(outcome.errors, isEmpty);
    });

    test(
      'hotspot hook that never returns is capped and the bridge still stops',
      () async {
        final target = _FakeTarget()..hotspotGate = Completer<void>();
        var bridgeCalls = 0;
        final coordinator = AppShutdownCoordinator(
          target: target,
          stopBridge: () async {
            bridgeCalls++;
          },
          totalBudget: const Duration(milliseconds: 180),
          disconnectCap: const Duration(milliseconds: 20),
          hotspotCap: const Duration(milliseconds: 40),
          bridgeCap: const Duration(milliseconds: 30),
        );

        final outcome = await coordinator.run();
        expect(target.hotspotCalls, 1);
        expect(outcome.timedOut, contains('hotspot'));
        expect(bridgeCalls, 1);
        expect(
          outcome.elapsed,
          lessThanOrEqualTo(const Duration(milliseconds: 260)),
        );
      },
    );

    test(
      'disconnect that never returns stays inside the total budget',
      () async {
        final target = _FakeTarget()..disconnectGate = Completer<void>();
        var bridgeCalls = 0;
        final coordinator = AppShutdownCoordinator(
          target: target,
          stopBridge: () async {
            bridgeCalls++;
          },
          totalBudget: const Duration(milliseconds: 120),
          disconnectCap: const Duration(milliseconds: 30),
          bridgeCap: const Duration(milliseconds: 20),
        );

        final outcome = await coordinator.run();
        expect(outcome.timedOut, contains('disconnect'));
        expect(bridgeCalls, 1);
        expect(
          outcome.elapsed,
          lessThanOrEqualTo(const Duration(milliseconds: 170)),
        );
      },
    );

    test('bridge that never returns stays inside the total budget', () async {
      final never = Completer<void>();
      final coordinator = AppShutdownCoordinator(
        target: _FakeTarget(),
        stopBridge: () => never.future,
        totalBudget: const Duration(milliseconds: 80),
        disconnectCap: const Duration(milliseconds: 20),
        bridgeCap: const Duration(milliseconds: 25),
      );

      final outcome = await coordinator.run();
      expect(outcome.timedOut, contains('bridge'));
      expect(
        outcome.elapsed,
        lessThanOrEqualTo(const Duration(milliseconds: 130)),
      );
      // A cap timer firing after the step completed must not throw.
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });

    test('a tiny budget with immediate steps completes without late-timer '
        'errors', () async {
      final coordinator = AppShutdownCoordinator(
        target: _FakeTarget(),
        stopBridge: () async {},
        totalBudget: const Duration(milliseconds: 1),
      );

      final outcome = await coordinator.run();
      expect(outcome.ok, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
  });

  group('RecorderShutdownTarget', () {
    test(
      'suppresses device deletes once and never restores the setting',
      () async {
        var enabled = true;
        final written = <bool>[];
        final changes = ChangeNotifier();
        final adapter = _adapter(
          isRecordingOrPaused: () => true,
          changes: changes,
          autoDeleteEnabled: () => enabled,
          setAutoDeleteEnabled: (value) {
            enabled = value;
            written.add(value);
          },
        );

        await adapter.stopRecording();
        await adapter.disconnect();
        expect(written, [false]);
        expect(enabled, isFalse);
        changes.dispose();
      },
    );

    test(
      'suppression happens before stopRecord and before disconnect',
      () async {
        final order = <String>[];
        var enabled = true;
        final changes = ChangeNotifier();
        final adapter = _adapter(
          isRecordingOrPaused: () => true,
          changes: changes,
          stopRecord: () async => order.add('stopRecord'),
          disconnect: () async => order.add('disconnect'),
          stopScan: () async => order.add('stopScan'),
          enterConnectingPhase: () => order.add('connecting'),
          autoDeleteEnabled: () => enabled,
          setAutoDeleteEnabled: (value) {
            enabled = value;
            order.add('suppress:$value');
          },
        );

        await adapter.stopRecording();
        await adapter.disconnect();
        expect(order, [
          'suppress:false',
          'stopRecord',
          'connecting',
          'disconnect',
          'stopScan',
        ]);
        changes.dispose();
      },
    );

    test('leaves an already-disabled setting untouched', () async {
      var writes = 0;
      final changes = ChangeNotifier();
      final adapter = _adapter(
        isRecordingOrPaused: () => true,
        changes: changes,
        autoDeleteEnabled: () => false,
        setAutoDeleteEnabled: (_) => writes++,
      );

      await adapter.stopRecording();
      await adapter.disconnect();
      expect(writes, 0);
      changes.dispose();
    });

    test(
      'disconnect waits for BLE teardown before stopping the scan',
      () async {
        final gate = Completer<void>();
        var connected = true;
        var connectingCalls = 0;
        var disconnectCalls = 0;
        var stopScanCalls = 0;
        final changes = ChangeNotifier();
        final adapter = _adapter(
          isRecordingOrPaused: () => false,
          changes: changes,
          disconnect: () {
            disconnectCalls++;
            return gate.future;
          },
          stopScan: () async => stopScanCalls++,
          enterConnectingPhase: () => connectingCalls++,
          isConnected: () => connected,
        );

        final running = adapter.disconnect();
        await pumpEventQueue();
        expect(disconnectCalls, 1);
        expect(connectingCalls, 1);
        expect(stopScanCalls, 0);

        connected = false;
        gate.complete();
        await running;
        expect(stopScanCalls, 1);
        expect(disconnectCalls, 1);
        changes.dispose();
      },
    );

    test('re-quiesces when the controller still reports connected', () async {
      var connectingCalls = 0;
      var disconnectCalls = 0;
      var stopScanCalls = 0;
      final changes = ChangeNotifier();
      final adapter = _adapter(
        isRecordingOrPaused: () => false,
        changes: changes,
        disconnect: () async => disconnectCalls++,
        stopScan: () async => stopScanCalls++,
        enterConnectingPhase: () => connectingCalls++,
        isConnected: () => true,
      );

      await adapter.disconnect();
      expect(disconnectCalls, 2);
      expect(connectingCalls, 2);
      expect(stopScanCalls, 2);
      changes.dispose();
    });

    test(
      'waitUntilStopped resolves as soon as the controller notifies',
      () async {
        var recording = true;
        final changes = ChangeNotifier();
        final adapter = _adapter(
          isRecordingOrPaused: () => recording,
          changes: changes,
        );

        final waiting = adapter.waitUntilStopped(const Duration(seconds: 1));
        await pumpEventQueue();
        expect(recording, isTrue);

        recording = false;
        changes.notifyListeners();
        expect(await waiting, isTrue);
        changes.dispose();
      },
    );

    test('waitUntilStopped reports false when the deadline passes', () async {
      final changes = ChangeNotifier();
      final adapter = _adapter(
        isRecordingOrPaused: () => true,
        changes: changes,
      );

      expect(
        await adapter.waitUntilStopped(const Duration(milliseconds: 20)),
        isFalse,
      );
      changes.dispose();
    });

    test('waitUntilStopped returns immediately when already stopped', () async {
      final changes = ChangeNotifier();
      final adapter = _adapter(
        isRecordingOrPaused: () => false,
        changes: changes,
      );

      expect(await adapter.waitUntilStopped(Duration.zero), isTrue);
      changes.dispose();
    });
  });

  group('menu bar channel', () {
    test(
      'prepareForTermination does not reply before cleanup finishes',
      () async {
        final gate = Completer<bool>();
        var done = false;
        final reply = handleMenuBarShutdownCall(
          const MethodCall(AppShutdownCoordinator.shutdownMethod),
          () => gate.future,
        )..then((_) => done = true);

        await pumpEventQueue();
        expect(done, isFalse);

        gate.complete(true);
        expect(await reply, isTrue);
        await pumpEventQueue();
        expect(done, isTrue);
      },
    );

    test('other methods are rejected by the shutdown helper', () {
      expect(
        () => handleMenuBarShutdownCall(
          const MethodCall('startRecording'),
          () async => true,
        ),
        throwsA(isA<MissingPluginException>()),
      );
    });

    test(
      'the registered closure returns the coordinator cleanup future',
      () async {
        final target = _FakeTarget()..disconnectGate = Completer<void>();
        final coordinator = AppShutdownCoordinator(
          target: target,
          stopBridge: () async {},
          totalBudget: const Duration(milliseconds: 400),
          disconnectCap: const Duration(milliseconds: 150),
        );
        final handler = buildMenuBarCallHandler(
          startRecording: () async {},
          pauseRecording: () async {},
          stopRecording: () async {},
          setAudioProfile: (_) {},
          shutdown: coordinator,
        );

        var done = false;
        final reply = handler(
          const MethodCall(AppShutdownCoordinator.shutdownMethod),
        )..then((_) => done = true);
        await pumpEventQueue();
        expect(done, isFalse);
        expect(target.disconnectCalls, 1);

        final value = await reply;
        expect(value, isTrue);
        expect(done, isTrue);
      },
    );

    test('the registered closure routes the non-shutdown commands', () async {
      final coordinator = AppShutdownCoordinator(
        target: _FakeTarget(),
        stopBridge: () async {},
      );
      var started = 0;
      var paused = 0;
      var stopped = 0;
      AudioProfile? profile;
      final handler = buildMenuBarCallHandler(
        startRecording: () async => started++,
        pauseRecording: () async => paused++,
        stopRecording: () async => stopped++,
        setAudioProfile: (value) => profile = value,
        shutdown: coordinator,
      );

      await handler(const MethodCall('startRecording'));
      await handler(const MethodCall('pauseRecording'));
      await handler(const MethodCall('stopRecording'));
      await handler(const MethodCall('setAudioProfile', 'far'));
      await handler(const MethodCall('unknownMethod'));

      expect(started, 1);
      expect(paused, 1);
      expect(stopped, 1);
      expect(profile, AudioProfile.far);
    });
  });
}
