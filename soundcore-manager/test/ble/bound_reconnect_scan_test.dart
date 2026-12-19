// Bound-device reconnect backoff, user-initiated resets and scan-batch
// notify dedup.
//
// The reconnect ladder is driven by real `Timer`s inside the controller, so
// every test here runs under `testWidgets` and advances the fake clock with
// `tester.pump`: a 5 min wait costs no wall-clock time.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// Controller for the "bound device is away" scenarios: persisted state is
  /// off and the device is injected directly, so no file IO runs.
  RecorderController boundController(_FakeBleService ble) {
    final saved = _device();
    return RecorderController(
        ble: ble,
        loadPersistedState: false,
        recordingShortcutScanTimeout: const Duration(seconds: 1),
      )
      ..bound = true
      ..lastKnownDevice = saved
      ..activeDevice = saved;
  }

  testWidgets('bound retry ladder reaches 5 min and stays there', (
    tester,
  ) async {
    final ble = _FakeBleService();
    final c = boundController(ble);
    _disposeAfterSettling(c);

    await c.startScan();
    await tester.pump();
    expect(c.phase, AppPhase.scanning);
    expect(ble.startScanCalls, 1);

    // 2/5/10/30 s are the pre-existing steps; 60/120/300 extend the ladder
    // and the last step repeats for a device that stays away. A regression to
    // the old 4-entry table would show up as 2 s after the first 30 s wait.
    const expectedDelays = <int>[2, 5, 10, 30, 60, 120, 300, 300, 300];
    for (var i = 0; i < expectedDelays.length; i++) {
      await _expireScan(tester);
      expect(
        c.phase,
        AppPhase.idle,
        reason: 'the 30 s scan timeout must leave the scan phase',
      );
      expect(
        _retryDelaySeconds(c),
        expectedDelays[i],
        reason: 'attempt ${i + 1} must wait ${expectedDelays[i]} s',
      );
      expect(
        c.statusMessage,
        contains('${expectedDelays[i]} 秒后自动重试'),
      );

      await _waitOutRetry(tester, expectedDelays[i]);
      expect(
        c.phase,
        AppPhase.scanning,
        reason: 'the retry timer must start a fresh scan',
      );
    }

    // Nine timed-out scans, ten scan starts: the last retry is still running,
    // i.e. a vanished device is never given up on permanently.
    expect(ble.stopScanCalls, 9);
    expect(ble.startScanCalls, 10);
    expect(ble.connectCalls, 0);
  });

  testWidgets('identical scan batches do not re-notify but real changes do', (
    tester,
  ) async {
    final ble = _FakeBleService();
    // An unrelated saved device keeps the listener out of the "promote the
    // first bound ad" branch, so the only notifications counted here are the
    // scan-list ones under test.
    final c = RecorderController(ble: ble, loadPersistedState: false)
      ..lastKnownDevice = ScannedDevice(
        id: 'saved-unrelated',
        name: 'other unit',
        rssi: -70,
      );
    _disposeAfterSettling(c);

    // The audio player's initial stream states (playing/duration) notify
    // during startup, outside the scan path. Let them settle first so the
    // counter below sees scan-batch notifications only.
    await _settleStartupNotifications(tester);
    var notifies = 0;
    c.addListener(() => notifies++);
    expect(notifies, 0, reason: 'startup notifications must have settled');

    final base = _device();
    final first = [base];
    ble.emitScan(first);
    await tester.pump();
    expect(notifies, 1);
    expect(c.devices, hasLength(1));

    // New List objects with the same contents are exactly what the BLE layer
    // produces on every advertisement re-parse. They must not notify.
    for (var i = 0; i < 5; i++) {
      ble.emitScan([_device()]);
      await tester.pump();
      expect(notifies, 1, reason: 'identical batch #${i + 1} must not notify');
    }

    // The same List instance is the cheap `identical` path.
    ble.emitScan(first);
    ble.emitScan(first);
    await tester.pump();
    expect(notifies, 1);

    // Even a suppressed batch still refreshes `devices`: the dedup only skips
    // the notification, never the state assignment.
    final refreshed = [_device()];
    ble.emitScan(refreshed);
    await tester.pump();
    expect(identical(c.devices, refreshed), isTrue);
    expect(notifies, 1);

    // Every field that can reach the UI or the auto-connect/bind decision
    // must trigger exactly one notification.
    final fieldChanges = <String, ScannedDevice>{
      'rssi': _device(rssi: -41),
      'name': _device(name: 'soundcore Work 2'),
      'advName': _device(advName: 'adv'),
      'productCode': _device(productCode: 'D3200X'),
      'serviceUuid': _device(serviceUuid: '020cf5da-0001'),
      'macAddress': _device(macAddress: 'AA:BB:CC:DD:EE:FF'),
      'deviceColor': _device(deviceColor: 'black'),
      'channelId': _device(channelId: '7'),
      'isBoundAdvertised': _device(isBoundAdvertised: false),
      'isD3200': _device(isD3200: false),
      'manufacturerMark': _device(manufacturerMark: 'ANKER'),
      'id': _device(id: 'D3200-test-2'),
    };
    var expected = 1;
    for (final entry in fieldChanges.entries) {
      ble.emitScan([entry.value]);
      await tester.pump();
      expected++;
      expect(notifies, expected, reason: 'changing ${entry.key} must notify');
    }

    // Order and length changes are visible list changes too.
    final a = _device();
    final b = _device(id: 'D3200-second');
    ble.emitScan([b, a]);
    await tester.pump();
    expected++;
    expect(notifies, expected, reason: 'reordering must notify');

    ble.emitScan([a]);
    await tester.pump();
    expected++;
    expect(notifies, expected, reason: 'shrinking the list must notify');

    ble.emitScan(const []);
    await tester.pump();
    expected++;
    expect(notifies, expected, reason: 'clearing the list must notify');
    expect(c.devices, isEmpty);

    ble.emitScan(const []);
    await tester.pump();
    expect(notifies, expected, reason: 'a repeated empty list must not notify');
  });

  testWidgets('notify dedup never gates the bound auto-connect attempt', (
    tester,
  ) async {
    final ble = _FakeBleService();
    final saved = _device();
    final c = _StubConnectController(ble: ble)
      ..bound = true
      ..lastKnownDevice = saved
      ..activeDevice = saved;
    _disposeAfterSettling(c);

    await _settleStartupNotifications(tester);
    var notifies = 0;
    c.addListener(() => notifies++);
    expect(notifies, 0, reason: 'startup notifications must have settled');

    ble.emitScan([_device()]);
    await tester.pump();
    expect(c.connectCalls, 1);
    expect(notifies, 1);

    // Same advertisement content again: the UI is not notified, but
    // `_tryAutoConnectBoundDevice` still runs for this batch. The stub leaves
    // `connected` false, so the attempt is observable as a second call.
    ble.emitScan([_device()]);
    await tester.pump();
    expect(c.connectCalls, 2);
    expect(notifies, 1, reason: 'the batch itself did not change the list');
  });

  testWidgets('a returning device is auto-connected on the next retry', (
    tester,
  ) async {
    final ble = _FakeBleService();
    final saved = _device();
    final c = _StubConnectController(ble: ble)
      ..bound = true
      ..lastKnownDevice = saved
      ..activeDevice = saved;
    _disposeAfterSettling(c);

    await _reachFiveMinuteWait(tester, c, ble);
    expect(c.connectCalls, 0, reason: 'nothing advertised while away');

    final scansBefore = ble.startScanCalls;
    await tester.pump(const Duration(seconds: 300));
    await tester.pump();
    expect(ble.startScanCalls, scansBefore + 1);
    expect(c.phase, AppPhase.scanning);

    // The device is back in range: this retry scan sees it and reconnects
    // without any user action.
    ble.emitScan([saved]);
    await tester.pump();
    expect(c.connectCalls, 1);
  });

  testWidgets('resetScanBackoff restarts the ladder at 2 s and cancels the wait', (
    tester,
  ) async {
    final ble = _FakeBleService();
    final c = boundController(ble);
    _disposeAfterSettling(c);

    await _reachFiveMinuteWait(tester, c, ble);
    final scansBefore = ble.startScanCalls;

    c.resetScanBackoff();
    // The pending 5 min timer is gone: nothing may start a scan by itself.
    await tester.pump(const Duration(minutes: 10));
    await tester.pump();
    expect(ble.startScanCalls, scansBefore);
    expect(c.phase, AppPhase.idle);

    // The next explicit scan fails into the first ladder step again.
    await c.startScan();
    await tester.pump();
    expect(ble.startScanCalls, scansBefore + 1);
    await _expireScan(tester);
    expect(_retryDelaySeconds(c), 2);
  });

  testWidgets('menu connect restarts the ladder before a failed attempt', (
    tester,
  ) async {
    final ble = _FakeBleService()..failConnect = true;
    final c = boundController(ble);
    _disposeAfterSettling(c);

    await _reachFiveMinuteWait(tester, c, ble);
    expect(ble.startScanCalls, 8);

    await c.connectDeviceById(_device().id);
    await tester.pump();

    expect(ble.connectCalls, 1, reason: 'the menu click must reach BLE');
    expect(c.phase, AppPhase.idle);
    expect(c.connected, isFalse);
    // The failed attempt scheduled the first step, not the 300 s step the
    // away-device ladder had reached.
    expect(_retryDelaySeconds(c), 2);

    // And the pending 5 min wait was replaced: 2 s later a scan starts.
    await _waitOutRetry(tester, 2);
    expect(c.phase, AppPhase.scanning);
    expect(ble.startScanCalls, 9);
  });

  testWidgets('menu start-recording restarts the ladder while offline', (
    tester,
  ) async {
    final ble = _FakeBleService();
    final c = boundController(ble);
    _disposeAfterSettling(c);

    await _reachFiveMinuteWait(tester, c, ble);
    final scansBefore = ble.startScanCalls;

    await c.requestRecordingFromShortcut();
    await tester.pump();
    expect(ble.startScanCalls, scansBefore + 1, reason: 'scan runs immediately');
    expect(c.phase, AppPhase.scanning);

    // The shortcut gives up after its own 1 s timeout; the scan itself ends
    // after 30 s and must schedule the first ladder step, not 300 s.
    await _expireScan(tester);
    expect(_retryDelaySeconds(c), 2);
  });

  test('the menu scan command resets the ladder in the production wiring', () {
    // The native menu callback is a closure built inside `main()`, so the
    // wiring is pinned on the source (same pattern as
    // menu_bar_handler_test's production-wiring check).
    final source = File('lib/main.dart').readAsStringSync();
    final reset = source.indexOf('controller.resetScanBackoff()');
    final scan = source.indexOf('return controller.startScan()');
    expect(reset, greaterThanOrEqualTo(0),
        reason: 'lib/main.dart must reset the scan backoff');
    expect(scan, greaterThan(reset),
        reason: 'the menu scan must reset before it starts scanning');
  });

  // --- A failed scan *start* (Bluetooth off, permission denied, adapter
  // unavailable) never reaches the 30 s timeout timer, so before the catch
  // path scheduled anything a bound device waited for a manual entry point
  // forever. These pin the re-armed ladder and the pre-existing suppression
  // predicates it must respect.

  testWidgets('a failed scan start re-arms the bound ladder at 2 s', (
    tester,
  ) async {
    final ble = _FakeBleService()..startScanFailures = 1;
    final c = boundController(ble);
    _disposeAfterSettling(c);

    await c.startScan();
    await tester.pump();

    expect(ble.startScanCalls, 1);
    expect(c.phase, AppPhase.idle);
    expect(c.errorMessage, isNotNull);
    expect(c.statusMessage, '扫描启动失败，2 秒后自动重试…');

    // Nothing may fire before the first rung elapses.
    await tester.pump(const Duration(milliseconds: 1999));
    expect(ble.startScanCalls, 1);
    expect(c.phase, AppPhase.idle);

    // The retry is a full scan, not a half-started one: phase is scanning
    // again and the previous failure text is gone.
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(ble.startScanCalls, 2);
    expect(c.phase, AppPhase.scanning);
    expect(c.errorMessage, isNull);
  });

  testWidgets('scan-start failures climb the ladder instead of pinning 2 s', (
    tester,
  ) async {
    final ble = _FakeBleService()..startScanFailures = 2;
    final c = boundController(ble);
    _disposeAfterSettling(c);

    await c.startScan();
    await tester.pump();
    expect(_retryDelaySeconds(c), 2);

    await _waitOutRetry(tester, 2);
    expect(ble.startScanCalls, 2);
    expect(
      _retryDelaySeconds(c),
      5,
      reason: 'the automatic retry must advance the ladder, not reset it',
    );

    await _waitOutRetry(tester, 5);
    expect(ble.startScanCalls, 3);
    expect(c.phase, AppPhase.scanning);
    expect(c.errorMessage, isNull);

    // A successful retry that then times out still advances to the next rung:
    // only user entry points call resetScanBackoff.
    await _expireScan(tester);
    expect(_retryDelaySeconds(c), 10);
  });

  testWidgets('an unbound app does not retry a failed scan start', (
    tester,
  ) async {
    final ble = _FakeBleService()..startScanFailures = 3;
    final c = RecorderController(ble: ble, loadPersistedState: false);
    _disposeAfterSettling(c);

    await c.startScan();
    await tester.pump();

    expect(ble.startScanCalls, 1);
    expect(c.phase, AppPhase.idle);
    expect(c.errorMessage, isNotNull);
    expect(c.statusMessage, isNull, reason: 'no ladder without a bound device');

    await tester.pump(const Duration(minutes: 10));
    await tester.pump();
    expect(
      ble.startScanCalls,
      1,
      reason: 'nothing owns an automatic retry without a bound device',
    );
  });

  testWidgets('a Wi-Fi export suppresses the scan-start retry', (tester) async {
    // Two throws: the suppressed attempt and the post-export attempt. The
    // automatic retry after that succeeds.
    final ble = _FakeBleService()..startScanFailures = 2;
    final c = boundController(ble);
    _disposeAfterSettling(c);
    c.exportProgress = ExportProgress(phase: ExportPhase.transferring);

    await c.startScan();
    await tester.pump();

    expect(ble.startScanCalls, 1);
    expect(c.phase, AppPhase.idle);
    expect(c.isExporting, isTrue);
    expect(
      c.statusMessage,
      isNull,
      reason: 'a transfer in progress must not be interrupted by scan retries',
    );

    await tester.pump(const Duration(minutes: 5));
    await tester.pump();
    expect(ble.startScanCalls, 1);

    // The suppression is scoped to the export: after it ends the same path
    // schedules the first rung again.
    c.exportProgress = ExportProgress();
    await c.startScan();
    await tester.pump();
    expect(ble.startScanCalls, 2);
    expect(_retryDelaySeconds(c), 2);

    await _waitOutRetry(tester, 2);
    expect(ble.startScanCalls, 3);
    expect(c.phase, AppPhase.scanning);
  });

  testWidgets('forceDisconnect cancels a pending scan retry', (tester) async {
    final ble = _FakeBleService();
    final c = boundController(ble);
    _disposeAfterSettling(c);

    // A timed-out scan leaves the first rung of the ladder armed.
    await c.startScan();
    await tester.pump();
    await _expireScan(tester);
    expect(_retryDelaySeconds(c), 2);

    await c.forceDisconnect();
    await tester.pump();

    final scansAtDisconnect = ble.startScanCalls;
    await tester.pump(const Duration(minutes: 5));
    await tester.pump();
    expect(
      ble.startScanCalls,
      scansAtDisconnect,
      reason: 'an explicit disconnect must not leave an automatic retry armed',
    );
    expect(ble.connectCalls, 0);
  });

  testWidgets('a scan start failing after dispose leaves no retry timer', (
    tester,
  ) async {
    // The BLE stack can take seconds to answer; the app may be shut down while
    // `startScan` is suspended. The catch must then neither arm a reconnect
    // timer nor touch listeners on the disposed controller.
    final gate = Completer<void>();
    final ble = _FakeBleService()
      ..startScanFailures = 1
      ..startScanGate = gate;
    final c = boundController(ble);

    final retryTimers = <Timer>[];
    var captureTimers = false;
    // The retry timer is armed inside the async `startScan` continuation, so
    // it is created in the zone that started the scan: a zone here sees the
    // real handle (same trick as the guide-panel timer test).
    final pending = runZoned(
      () => c.startScan(),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          final timer = parent.createTimer(zone, duration, callback);
          if (captureTimers && duration == const Duration(seconds: 2)) {
            retryTimers.add(timer);
          }
          return timer;
        },
      ),
    );
    await tester.pump();
    expect(ble.startScanCalls, 1);
    expect(c.phase, AppPhase.scanning);

    c.dispose();
    captureTimers = true;
    gate.completeError(StateError('蓝牙未就绪'));
    await tester.pump();

    expect(
      retryTimers,
      isEmpty,
      reason: 'a disposed controller must not arm a reconnect timer',
    );
    await expectLater(pending, completes);
    expect(ble.startScanCalls, 1);
  });

  // --- An explicit forceDisconnect owns every automatic scan path. Dart
  // cannot cancel the future behind an in-flight `startScan`, so its late
  // error/continuation must recognise it is stale: no scan error surfaced, no
  // reconnect ladder re-armed, and the manual entry point still works.

  testWidgets(
    'an in-flight scan that fails after forceDisconnect arms nothing',
    (tester) async {
      final gate = Completer<void>();
      final ble = _FakeBleService()
        ..startScanFailures = 1
        ..startScanGate = gate;
      final c = boundController(ble);
      _disposeAfterSettling(c);

      final scan = c.startScan();
      await tester.pump();
      expect(ble.startScanCalls, 1);
      expect(c.phase, AppPhase.scanning);

      // The user tears the link down while the BLE stack is still answering.
      await c.forceDisconnect();
      await tester.pump();
      expect(c.phase, AppPhase.idle);
      final errorBefore = c.errorMessage;
      final statusBefore = c.statusMessage;
      expect(c.connected, isFalse);

      // The suspended scan now fails (Bluetooth turned off under it). Its
      // continuation is stale and must not surface an error, cancel the newer
      // owner's timers, or re-arm the reconnect ladder.
      gate.completeError(StateError('蓝牙未就绪'));
      await tester.pump();
      await expectLater(scan, completes);

      expect(
        c.errorMessage,
        errorBefore,
        reason: 'a stale scan error must not overwrite the disconnect state',
      );
      expect(c.statusMessage, statusBefore);
      expect(c.phase, AppPhase.idle);

      // Nothing automatic may scan or connect the device back: the whole
      // ladder (2 s … 300 s) is covered by this window.
      await tester.pump(const Duration(minutes: 6));
      await tester.pump();
      expect(
        ble.startScanCalls,
        1,
        reason: 'an explicit disconnect must leave no retry armed',
      );
      expect(ble.connectCalls, 0);
      expect(c.phase, AppPhase.idle);
    },
  );

  testWidgets(
    'a late scan success after forceDisconnect arms no timeout timer',
    (tester) async {
      final gate = Completer<void>();
      final ble = _FakeBleService()..startScanGate = gate;
      final c = boundController(ble);
      _disposeAfterSettling(c);

      final scan = c.startScan();
      await tester.pump();
      expect(ble.startScanCalls, 1);

      await c.forceDisconnect();
      await tester.pump();
      expect(c.statusMessage, isNull);

      // The BLE stack eventually answers OK. The stale continuation must drop
      // its state writes: no "正在扫描…" status and, critically, no 30 s scan
      // timeout timer (its callback would stopScan + re-arm the ladder).
      gate.complete();
      await tester.pump();
      await expectLater(scan, completes);

      expect(c.phase, AppPhase.idle);
      expect(
        c.statusMessage,
        isNull,
        reason: 'a stale scan must not announce itself after the disconnect',
      );

      await tester.pump(const Duration(seconds: 35));
      await tester.pump();
      expect(
        ble.startScanCalls,
        1,
        reason: 'the stale attempt must not restart anything via its timeout',
      );
      // Exactly one stop: the forceDisconnect teardown's own `stopScan`. The
      // stale continuation must not add a second one through a timed-out scan.
      expect(
        ble.stopScanCalls,
        1,
        reason: 'the stale attempt must not leave a timed-out scan behind',
      );
      expect(ble.connectCalls, 0);
    },
  );

  testWidgets(
    'an unbound controller surfaces nothing when a scan fails after forceDisconnect',
    (tester) async {
      final gate = Completer<void>();
      final ble = _FakeBleService()
        ..startScanFailures = 1
        ..startScanGate = gate;
      final c = RecorderController(ble: ble, loadPersistedState: false);
      _disposeAfterSettling(c);

      final scan = c.startScan();
      await tester.pump();
      expect(ble.startScanCalls, 1);

      await c.forceDisconnect();
      await tester.pump();
      final errorBefore = c.errorMessage;
      final statusBefore = c.statusMessage;

      gate.completeError(StateError('蓝牙未就绪'));
      await tester.pump();
      await expectLater(scan, completes);

      // Without a bound device there never was a ladder; the stale-superseded
      // guard must still keep the late failure out of the UI state.
      expect(c.errorMessage, errorBefore);
      expect(c.statusMessage, statusBefore);
      await tester.pump(const Duration(minutes: 6));
      await tester.pump();
      expect(ble.startScanCalls, 1);
      expect(c.phase, AppPhase.idle);
    },
  );

  testWidgets(
    'a manual scan after forceDisconnect re-opens its own retry ladder',
    (tester) async {
      final ble = _FakeBleService()..startScanFailures = 2;
      final c = boundController(ble);
      _disposeAfterSettling(c);

      await c.forceDisconnect();
      await tester.pump();

      // The user scans manually: this explicit attempt ends the
      // "don't auto-reconnect what was just disconnected" window and must keep
      // the reconnect ladder for itself.
      await c.startScan();
      await tester.pump();
      expect(ble.startScanCalls, 1);
      expect(c.phase, AppPhase.idle);
      expect(c.errorMessage, isNotNull);
      expect(
        _retryDelaySeconds(c),
        2,
        reason: 'the manual scan must own the first rung after a disconnect',
      );

      // The automatic retry must advance through the unchanged backoff table.
      await _waitOutRetry(tester, 2);
      expect(ble.startScanCalls, 2);
      expect(_retryDelaySeconds(c), 5, reason: 'the ladder climbs to 5 s');

      await _waitOutRetry(tester, 5);
      expect(ble.startScanCalls, 3);
      expect(c.phase, AppPhase.scanning);
      expect(c.errorMessage, isNull);
    },
  );

  testWidgets(
    'a Wi-Fi export still suppresses the ladder a manual scan re-opened',
    (tester) async {
      // Two throws: the suppressed attempt and the post-export attempt. The
      // automatic retry after that succeeds.
      final ble = _FakeBleService()..startScanFailures = 2;
      final c = boundController(ble);
      _disposeAfterSettling(c);

      await c.forceDisconnect();
      await tester.pump();
      c.exportProgress = ExportProgress(phase: ExportPhase.transferring);

      // The manual scan clears the disconnect window, but it may not bypass
      // the transfer suppression: the first rung stays unarmed while a
      // transfer owns the link.
      await c.startScan();
      await tester.pump();
      expect(ble.startScanCalls, 1);
      expect(c.isExporting, isTrue);
      expect(
        c.statusMessage,
        isNull,
        reason: 'a transfer in progress must not be interrupted by scan retries',
      );

      await tester.pump(const Duration(minutes: 5));
      await tester.pump();
      expect(ble.startScanCalls, 1);

      // The suppression is scoped to the export: after it ends the same path
      // schedules the first rung again.
      c.exportProgress = ExportProgress();
      await c.startScan();
      await tester.pump();
      expect(ble.startScanCalls, 2);
      expect(_retryDelaySeconds(c), 2);

      await _waitOutRetry(tester, 2);
      expect(ble.startScanCalls, 3);
      expect(c.phase, AppPhase.scanning);
    },
  );

  testWidgets(
    'a stale direct-connect failure after forceDisconnect arms no ladder',
    (tester) async {
      final gate = Completer<void>();
      final ble = _FakeBleService()
        ..failConnect = true
        ..systemConnected = true
        ..connectGate = gate;
      final c = boundController(ble);
      _disposeAfterSettling(c);

      // startScan sees the bound unit already connected at the system level
      // and tries the direct connect first; the attempt parks on the gate.
      final scan = c.startScan();
      await tester.pump();
      expect(ble.connectCalls, 1);
      expect(c.phase, AppPhase.connecting);

      await c.forceDisconnect();
      await tester.pump();
      expect(c.connected, isFalse);

      // The connect attempt now fails. connect()'s own catch may report the
      // attempt, but it must not re-arm the automatic ladder for a device the
      // user just disconnected.
      gate.completeError(StateError('recorder out of range'));
      await tester.pump();
      await expectLater(scan, completes);

      await tester.pump(const Duration(minutes: 6));
      await tester.pump();
      expect(ble.connectCalls, 1, reason: 'no automatic reconnect may follow');
      expect(ble.startScanCalls, 0, reason: 'no automatic scan may follow');
      expect(c.phase, AppPhase.idle);
    },
  );

  // --- Follow-up: the scan-result stream itself. `forceDisconnect` cannot
  // cancel the future behind an in-flight `startScan`, and a native scan that
  // is already running keeps delivering result batches to the controller's
  // scan listener. Those batches must not auto-connect (and, once the link is
  // up, clear) the explicit-disconnect window.

  testWidgets(
    'an in-flight scan batch after forceDisconnect neither connects nor clears the window',
    (tester) async {
      final ble = _FakeBleService();
      final saved = _device();
      final c = boundController(ble);
      _disposeAfterSettling(c);

      // A scan is in flight when the user tears the link down.
      await c.startScan();
      await tester.pump();
      final scansAtDisconnect = ble.startScanCalls;

      await c.forceDisconnect();
      await tester.pump();

      // The teardown stops the in-flight scan (errors swallowed, no-op when
      // idle, must not block the disconnect itself).
      expect(ble.stopScanCalls, 1);

      // A result batch that was already on the stream still lands here. Before
      // the guard it auto-connected the unit, and the fresh link then cleared
      // `_explicitDisconnect` — reviving every automatic path the user had just
      // turned off.
      ble.emitScan([saved]);
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));

      expect(ble.connectCalls, 0, reason: 'an in-flight batch must not reconnect');
      expect(c.connected, isFalse);
      expect(
        c.explicitDisconnectForTesting,
        isTrue,
        reason: 'the disconnect window must survive the late batch',
      );

      // Nothing automatic follows, for the whole ladder.
      await tester.pump(const Duration(minutes: 6));
      await tester.pump();
      expect(ble.startScanCalls, scansAtDisconnect);
      expect(ble.connectCalls, 0);
      expect(c.phase, AppPhase.idle);
    },
  );

  testWidgets(
    'a manual scan after forceDisconnect still auto-connects the bound unit',
    (tester) async {
      final ble = _FakeBleService();
      final saved = _device();
      final c = _StubConnectController(ble: ble)
        ..bound = true
        ..lastKnownDevice = saved
        ..activeDevice = saved;
      _disposeAfterSettling(c);

      await c.forceDisconnect();
      await tester.pump();
      expect(c.explicitDisconnectForTesting, isTrue);

      // The user scans manually: that explicit attempt ends the window, so
      // this scan's own batches may auto-connect again. The new guard must not
      // outlive the manual entry point that clears it.
      await c.startScan();
      await tester.pump();
      expect(
        c.explicitDisconnectForTesting,
        isFalse,
        reason: 'a manual scan is a fresh "try now"',
      );

      ble.emitScan([saved]);
      await tester.pump();
      expect(c.connectCalls, 1);
    },
  );

  testWidgets(
    'an in-flight batch never connects for an unbound controller',
    (tester) async {
      final ble = _FakeBleService();
      final c = _StubConnectController(ble: ble);
      _disposeAfterSettling(c);

      await c.startScan();
      await tester.pump();
      await c.forceDisconnect();
      await tester.pump();

      // No saved unit: the first guard (`!bound`) already declines, with or
      // without the explicit-disconnect window.
      ble.emitScan([_device()]);
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      expect(c.connectCalls, 0);
      expect(c.explicitDisconnectForTesting, isTrue);
    },
  );

  testWidgets(
    'a Wi-Fi export still refuses the auto-connect an in-flight batch asks for',
    (tester) async {
      final ble = _FakeBleService();
      final c = boundController(ble);
      _disposeAfterSettling(c);
      c.exportProgress = ExportProgress(phase: ExportPhase.transferring);

      // No disconnect happened here: the suppression under test is the connect
      // entry's own export gate, which the scan-stream guard must not bypass
      // or weaken (the real `connect` is refused before `_ble.connect`).
      ble.emitScan([_device()]);
      await tester.pump();
      expect(ble.connectCalls, 0,
          reason: 'the connect entry must keep refusing during an export');
      expect(c.connected, isFalse);
    },
  );

  // --- A user-initiated connect is a fresh "try now". The window that keeps
  // automatic paths off a device the user just disconnected must end when the
  // user asks for it again, otherwise a failed attempt leaves the app with no
  // reconnect ladder at all: the automatic paths stay vetoed and nothing else
  // ever re-arms them.

  testWidgets(
    'a menu connect after a manual disconnect re-arms the bound ladder',
    (tester) async {
      final ble = _FakeBleService()..failConnect = true;
      final c = boundController(ble);
      _disposeAfterSettling(c);

      await c.forceDisconnect();
      await tester.pump();
      expect(c.explicitDisconnectForTesting, isTrue);

      // Without a new user action nothing automatic may connect: a batch that
      // was already in flight must not end the window on its own.
      ble.emitScan([_device()]);
      await tester.pump();
      expect(ble.connectCalls, 0);
      expect(
        c.explicitDisconnectForTesting,
        isTrue,
        reason: 'an in-flight batch must never clear the window',
      );

      // The user explicitly picks the device in the menu; the attempt fails
      // (out of range). That is an ordinary failed connect: the device must be
      // retried on the ladder's first step, not abandoned for good.
      await c.connectDeviceById(_device().id);
      await tester.pump();

      expect(ble.connectCalls, 1, reason: 'the menu click must reach BLE');
      expect(
        c.explicitDisconnectForTesting,
        isFalse,
        reason: 'a user-initiated attempt ends the disconnect window',
      );
      expect(c.connected, isFalse);
      expect(
        _retryDelaySeconds(c),
        2,
        reason: 'the failed attempt must arm the first rung, not stay vetoed',
      );

      await _waitOutRetry(tester, 2);
      expect(c.phase, AppPhase.scanning);
      expect(
        ble.startScanCalls,
        greaterThan(0),
        reason: 'the retry must actually scan for the bound device again',
      );
      expect(ble.connectCalls, 1, reason: 'no connect without a fresh batch');
    },
  );

  testWidgets(
    'a direct connect entry after a manual disconnect clears the window too',
    (tester) async {
      final ble = _FakeBleService()..failConnect = true;
      final c = boundController(ble);
      _disposeAfterSettling(c);

      await c.forceDisconnect();
      await tester.pump();
      expect(c.explicitDisconnectForTesting, isTrue);

      // The scan sheet calls `connect(d)` directly, not the menu's by-id entry.
      // Both are explicit user attempts and must end the window.
      await c.connect(_device());
      await tester.pump();

      expect(ble.connectCalls, 1);
      expect(c.explicitDisconnectForTesting, isFalse);
      expect(c.connected, isFalse);
      expect(
        _retryDelaySeconds(c),
        2,
        reason: 'a failed explicit connect must re-arm the first rung',
      );
    },
  );

  testWidgets(
    'a refused explicit connect keeps the disconnect window closed',
    (tester) async {
      final ble = _FakeBleService();
      final c = boundController(ble);
      _disposeAfterSettling(c);

      await c.forceDisconnect();
      await tester.pump();
      expect(c.explicitDisconnectForTesting, isTrue);

      // A transfer owns the link, so the request is refused before any BLE
      // attempt. A refusal is not a "try now": the window must survive it, or
      // a stray tap during an export would re-open every automatic path.
      c.exportProgress = ExportProgress(phase: ExportPhase.transferring);
      await c.connectDeviceById(_device().id);
      await tester.pump();

      expect(ble.connectCalls, 0);
      expect(c.errorMessage, '正在导出录音，暂时无法连接设备');
      expect(
        c.explicitDisconnectForTesting,
        isTrue,
        reason: 'the refused request never reached the actual connect stage',
      );

      await tester.pump(const Duration(minutes: 6));
      await tester.pump();
      expect(ble.startScanCalls, 0, reason: 'no ladder may be armed');
      expect(ble.connectCalls, 0);
    },
  );
}

/// One scan's worth of fake time: the controller mirrors the 30 s BLE scan
/// timeout in its own timer.
Future<void> _expireScan(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 30));
  // `_finishTimedOutScan` is awaited off a timer callback; flush the
  // stopScan/schedule chain it leaves behind.
  await tester.pump();
}

/// Drains the audio player's asynchronous startup state events, which call
/// `notifyListeners` independently of the scan listener under test.
Future<void> _settleStartupNotifications(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
}

Future<void> _waitOutRetry(WidgetTester tester, int seconds) async {
  await tester.pump(Duration(seconds: seconds));
  await tester.pump();
}

/// Walks the ladder until the controller is waiting out the capped 300 s step.
/// Start state: no scan running.
Future<void> _reachFiveMinuteWait(
  WidgetTester tester,
  RecorderController c,
  _FakeBleService ble,
) async {
  await c.startScan();
  await tester.pump();
  const delays = <int>[2, 5, 10, 30, 60, 120, 300];
  for (final seconds in delays) {
    await _expireScan(tester);
    expect(_retryDelaySeconds(c), seconds);
    await _waitOutRetry(tester, seconds);
    expect(c.phase, AppPhase.scanning);
  }
  // One more timed-out scan: attempt 8 is clamped to the 300 s step.
  await _expireScan(tester);
  expect(_retryDelaySeconds(c), 300);
  expect(c.phase, AppPhase.idle);
}

int _retryDelaySeconds(RecorderController c) {
  final match = RegExp(r'(\d+) 秒后自动重试').firstMatch(c.statusMessage ?? '');
  expect(match, isNotNull, reason: 'not waiting for a retry: ${c.statusMessage}');
  return int.parse(match!.group(1)!);
}

void _disposeAfterSettling(RecorderController controller) {
  addTearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    controller.dispose();
    await Future<void>.delayed(Duration.zero);
  });
}

ScannedDevice _device({
  String id = 'D3200-test',
  String name = 'soundcore Work',
  int rssi = -40,
  String? advName,
  String? productCode = 'D3200',
  String? serviceUuid,
  String? macAddress,
  String? deviceColor,
  String? channelId,
  bool isBoundAdvertised = true,
  bool isD3200 = true,
  String? manufacturerMark,
}) => ScannedDevice(
  id: id,
  name: name,
  rssi: rssi,
  advName: advName,
  productCode: productCode,
  serviceUuid: serviceUuid,
  macAddress: macAddress,
  deviceColor: deviceColor,
  channelId: channelId,
  isBoundAdvertised: isBoundAdvertised,
  isD3200: isD3200,
  manufacturerMark: manufacturerMark,
);

class _StubConnectController extends RecorderController {
  _StubConnectController({required BleService ble})
    : super(ble: ble, loadPersistedState: false);

  int connectCalls = 0;

  @override
  Future<void> connect(ScannedDevice d) async {
    // Count the dispatch only: leaving `connected` false models an attempt
    // that has not completed yet, so the next batch is tried again.
    connectCalls++;
  }
}

class _FakeBleService extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _scanResults = StreamController<List<ScannedDevice>>.broadcast();
  final _connectionState = StreamController<bool>.broadcast();
  final _logs = StreamController<String>.broadcast();

  bool ready = false;
  bool failConnect = false;

  /// Upcoming `startScan` calls that throw, modelling Bluetooth off, a denied
  /// permission or an unavailable adapter. Decremented per throwing call.
  int startScanFailures = 0;

  /// When set, `startScan` suspends on it, so a test can dispose the controller
  /// while the BLE stack is still answering.
  Completer<void>? startScanGate;

  /// When set, `connect` suspends on it, so a test can forceDisconnect while a
  /// direct connect attempt from `startScan` is still in flight.
  Completer<void>? connectGate;

  /// When true, `isD3200ConnectedToSystem` answers true so `startScan` takes
  /// the direct-connect branch for the bound unit.
  bool systemConnected = false;
  int startScanCalls = 0;
  int stopScanCalls = 0;
  int connectCalls = 0;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => _scanResults.stream;

  @override
  Stream<bool> get connectionState => _connectionState.stream;

  @override
  Stream<String> get logs => _logs.stream;

  @override
  bool get isConnected => ready;

  @override
  bool get isConnecting => false;

  @override
  int get adsSeen => 0;

  @override
  Future<bool> isD3200ConnectedToSystem(String remoteId) async =>
      systemConnected;

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    startScanCalls++;
    await startScanGate?.future;
    if (startScanFailures > 0) {
      startScanFailures--;
      throw StateError('蓝牙未就绪');
    }
  }

  @override
  Future<void> stopScan() async {
    stopScanCalls++;
  }

  @override
  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {
    connectCalls++;
    await connectGate?.future;
    if (failConnect) throw StateError('recorder out of range');
    ready = true;
    _connectionState.add(true);
  }

  @override
  Future<void> writeCommand(List<int> frame) async {}

  void emitScan(List<ScannedDevice> devices) => _scanResults.add(devices);

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _scanResults.close();
    await _connectionState.close();
    await _logs.close();
  }
}
