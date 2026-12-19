// Adversarial timing for the device pause claim during the progress throttle.
//
// The real controller and stream run over a fake BLE link. A device pause
// (`0x18/0x82 02`) is confirmed after a quiet settle window; a trailing
// delivery of pre-pause bytes must not cancel it, while new bytes, a count
// reset, a final transport edge or dispose must.
//
// The progress window (100 ms) and the settle window (350 ms) are driven by
// controlled timers, so each test fires the exact edge it asserts instead of
// racing a fixed wall-clock sleep. Every other timer (bounded polling and
// production timers outside those two windows) keeps its real behavior.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/button_ble.dart';

const int _frameBytes = buttonFrameBytes;

/// Production progress merge window (`RealtimeBleStream.progressStateInterval`).
const Duration _progressWindow = Duration(milliseconds: 100);

/// Settle window for the pause claim. Kept away from the 300 ms file-list page
/// timeout injected into the controller below so only the claim timer matches.
const Duration _settle = Duration(milliseconds: 350);

late AppTestRoot _testRoot;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_pause_adv_');
    AppSettingsStore.debugFileOverride = _testRoot.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_testRoot);
  });

  test('several pre-pause slices pending in one window still confirm the pause',
      () async {
    await _inPauseZone((control) async {
      final id = _newFileId();
      final ble = ButtonBle()..stageList(fileId: id, frames: 6, duration: 120);
      final store = await _identityStore();
      final c = _controller(ble, store: store);
      c.pauseClaimSettle = _settle;

      ble.emitRecordStatus(id);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == id,
        reason: 'live stream before the pause',
      );
      await _feed(c, ble, const [0, 1]);
      final token = c.realtimeState.takeToken!;
      expect(c.realtimeState.bytesReceived, 2 * _frameBytes);
      expect(
        control.active(_progressWindow),
        1,
        reason: 'the second slice opened the progress window',
      );

      // Two more slices arrive inside the open progress window: the synchronous
      // stream state is already at 4 frames while the delivered copy stays at 2.
      ble.emitSlice(2);
      ble.emitSlice(3);
      await pumpEventQueue();
      expect(c.realtimeState.bytesReceived, 2 * _frameBytes,
          reason: 'both slices are still pending in the throttle window');
      expect(control.active(_progressWindow), 1);

      ble.emitStatus(2);
      await pumpEventQueue();
      expect(c.recording, isTrue);
      expect(c.recordingPaused, isFalse);
      expect(control.active(_settle), 1,
          reason: 'the device pause armed the settle window');
      expect(control.active(_progressWindow), 1);

      // The trailing delivery catches up to the synchronous arm-time baseline
      // (4 frames): it is pre-pause audio, not new bytes, so the claim stays.
      control.fireNext(_progressWindow);
      await pumpEventQueue();
      expect(
        c.realtimeState.bytesReceived,
        4 * _frameBytes,
        reason: 'the trailing delivery catches up to both pre-pause slices',
      );
      expect(control.active(_settle), 1,
          reason: 'a catch-up to the baseline must not cancel the claim');
      expect(
        control.active(_progressWindow),
        1,
        reason: 'the trailing delivery reopened the window',
      );

      // Expiring an empty window delivers nothing and leaves nothing armed.
      control.fireNext(_progressWindow);
      await pumpEventQueue();
      expect(control.active(_progressWindow), 0);
      expect(control.created(_progressWindow), 2);
      expect(c.realtimeState.bytesReceived, 4 * _frameBytes);

      final settle = control.fireNext(_settle);
      await pumpEventQueue();
      expect(settle.isActive, isFalse);
      expect(control.active(_settle), 0);
      expect(c.recordingPaused, isTrue);
      expect(c.recording, isFalse);
      expect(c.statusMessage, '已暂停');
      expect(store.identityForToken(token)?.phase, TakePhase.paused);

      c.dispose();
      await pumpEventQueue();
      expect(control.active(_progressWindow), 0);
      expect(control.active(_settle), 0);
      expect(control.activeTimers, isEmpty);
    });
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('re-arming a claim keeps the latest synchronous byte baseline',
      () async {
    await _inPauseZone((control) async {
      final id = _newFileId();
      final ble = ButtonBle()..stageList(fileId: id, frames: 5, duration: 100);
      final store = await _identityStore();
      final c = _controller(ble, store: store);
      c.pauseClaimSettle = _settle;

      ble.emitRecordStatus(id);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == id,
        reason: 'live stream before the pause',
      );
      await _feed(c, ble, const [0, 1]);
      final token = c.realtimeState.takeToken!;
      expect(control.active(_progressWindow), 1);

      ble.emitSlice(2);
      await pumpEventQueue();
      expect(c.realtimeState.bytesReceived, 2 * _frameBytes,
          reason: 'the third slice is still pending in the throttle window');
      expect(control.active(_progressWindow), 1);

      ble.emitStatus(2);
      await pumpEventQueue();
      expect(c.recording, isTrue);
      expect(c.recordingPaused, isFalse);
      expect(control.created(_settle), 1);
      expect(control.active(_settle), 1);
      final firstSettle = control.createdFor(_settle).single;

      // A duplicated pause while the first claim is still pending: the second
      // arm must replace the timer and take the newest synchronous baseline
      // (3 frames), not clear it to zero and let the trailing delivery cancel
      // the claim.
      ble.emitStatus(2);
      await pumpEventQueue();
      expect(control.created(_settle), 2);
      expect(control.active(_settle), 1);
      expect(firstSettle.isActive, isFalse);
      expect(c.recordingPaused, isFalse);

      control.fireNext(_progressWindow);
      await pumpEventQueue();
      expect(c.realtimeState.bytesReceived, 3 * _frameBytes,
          reason: 'the trailing delivery of the third slice lands');
      expect(control.active(_settle), 1,
          reason: 'the catch-up equals the latest synchronous baseline');
      expect(control.active(_progressWindow), 1);

      control.fireNext(_settle);
      await pumpEventQueue();
      expect(c.recordingPaused, isTrue);
      expect(c.recording, isFalse);
      expect(c.statusMessage, '已暂停');
      expect(store.identityForToken(token)?.phase, TakePhase.paused);

      c.dispose();
      await pumpEventQueue();
      expect(control.active(_progressWindow), 0);
      expect(control.active(_settle), 0);
      expect(control.activeTimers, isEmpty);
    });
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('a byte count reset during the settle window cancels the claim',
      () async {
    await _inPauseZone((control) async {
      final id = _newFileId();
      final ble = ButtonBle()..stageList(fileId: id, frames: 5, duration: 100);
      final store = await _identityStore();
      final c = _controller(ble, store: store);
      c.pauseClaimSettle = _settle;

      ble.emitRecordStatus(id);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == id,
        reason: 'live stream before the pause',
      );
      await _feed(c, ble, const [0, 1]);
      final previous = c.realtimeState;
      expect(previous.bytesReceived, 2 * _frameBytes);
      expect(control.active(_progressWindow), 1);

      ble.emitStatus(2);
      await pumpEventQueue();
      expect(c.recording, isTrue);
      expect(c.recordingPaused, isFalse);
      expect(control.active(_settle), 1);
      final firstSettle = control.createdFor(_settle).single;

      // A resume/new session resets the byte counter below the armed baseline.
      // It is not a throttled catch-up, so the claim must be cancelled.
      c.handleRealtimeStateForTesting(
        previous.copyWith(bytesReceived: _frameBytes),
      );
      expect(
        control.active(_settle),
        0,
        reason: 'a byte count reset must cancel the pending claim',
      );
      expect(firstSettle.isActive, isFalse);
      expect(c.recording, isTrue);
      expect(c.recordingPaused, isFalse);

      control.fireNext(_progressWindow);
      await pumpEventQueue();
      expect(
        control.active(_progressWindow),
        0,
        reason: 'an empty window delivers nothing and leaves nothing armed',
      );
      expect(control.created(_progressWindow), 1);
      expect(c.recording, isTrue,
          reason: 'a reset byte counter proves the take moved on');
      expect(c.recordingPaused, isFalse);
      expect(c.statusMessage, isNot('已暂停'));
      expect(store.identityForToken(previous.takeToken!)?.phase,
          isNot(TakePhase.paused));

      c.dispose();
      await pumpEventQueue();
      expect(control.active(_progressWindow), 0);
      expect(control.active(_settle), 0);
      expect(control.activeTimers, isEmpty);
    });
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('new bytes arriving inside the progress window cancel the claim',
      () async {
    await _inPauseZone((control) async {
      final id = _newFileId();
      final ble = ButtonBle()..stageList(fileId: id, frames: 5, duration: 100);
      final store = await _identityStore();
      final c = _controller(ble, store: store);
      c.pauseClaimSettle = _settle;

      ble.emitRecordStatus(id);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == id,
        reason: 'live stream before the pause',
      );
      await _feed(c, ble, const [0, 1]);
      final token = c.realtimeState.takeToken!;
      expect(control.active(_progressWindow), 1);

      ble.emitSlice(2);
      await pumpEventQueue();
      expect(c.realtimeState.bytesReceived, 2 * _frameBytes);
      expect(control.active(_progressWindow), 1);

      ble.emitStatus(2);
      await pumpEventQueue();
      expect(c.recording, isTrue);
      expect(c.recordingPaused, isFalse);
      expect(control.active(_settle), 1);
      expect(control.active(_progressWindow), 1);
      final firstSettle = control.createdFor(_settle).single;

      // The third slice is still pending in the same window; a fourth slice now
      // arrives after the pause frame. The trailing delivery jumps past baseline
      // and must cancel the claim.
      ble.emitSlice(3);
      await pumpEventQueue();
      expect(c.realtimeState.bytesReceived, 2 * _frameBytes,
          reason: 'the fourth slice stays inside the open window');
      expect(control.active(_settle), 1);

      control.fireNext(_progressWindow);
      await pumpEventQueue();
      expect(
        c.realtimeState.bytesReceived,
        4 * _frameBytes,
        reason: 'trailing delivery including the post-pause slice',
      );
      expect(
        control.active(_settle),
        0,
        reason: '4 frames exceed the 3-frame synchronous baseline',
      );
      expect(firstSettle.isActive, isFalse);
      expect(
        control.active(_progressWindow),
        1,
        reason: 'the trailing delivery reopened the window',
      );
      expect(c.recording, isTrue);
      expect(c.recordingPaused, isFalse);
      expect(c.statusMessage, isNot('已暂停'));
      expect(store.identityForToken(token)?.phase, isNot(TakePhase.paused));

      control.fireNext(_progressWindow);
      await pumpEventQueue();
      expect(control.active(_progressWindow), 0);
      expect(control.created(_progressWindow), 2);
      expect(c.realtimeState.bytesReceived, 4 * _frameBytes);

      c.dispose();
      await pumpEventQueue();
      expect(control.active(_progressWindow), 0);
      expect(control.active(_settle), 0);
      expect(control.activeTimers, isEmpty);
    });
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('a zero-byte claim is cancelled by the first slice in the window',
      () async {
    await _inPauseZone((control) async {
      final id = _newFileId();
      final ble = ButtonBle()..stageList(fileId: id, frames: 3, duration: 60);
      final store = await _identityStore();
      final c = _controller(ble, store: store);
      c.pauseClaimSettle = _settle;

      ble.emitRecordStatus(id);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == id,
        reason: 'live stream before the pause',
      );
      expect(c.realtimeState.bytesReceived, 0);
      expect(control.active(_progressWindow), 0,
          reason: 'the live edge itself does not open a progress window');
      final token = c.realtimeState.takeToken!;

      ble.emitStatus(2);
      await pumpEventQueue();
      expect(control.active(_settle), 1);
      expect(control.active(_progressWindow), 0);
      expect(c.recording, isTrue);
      expect(c.recordingPaused, isFalse);
      final firstSettle = control.createdFor(_settle).single;

      ble.emitSlice(0);
      await pumpEventQueue();
      expect(c.realtimeState.bytesReceived, _frameBytes);
      expect(
        control.active(_settle),
        0,
        reason: 'the first bytes cancel a zero-byte pause claim',
      );
      expect(firstSettle.isActive, isFalse);
      expect(
        control.created(_progressWindow),
        0,
        reason: 'the first progress state is an edge, not a windowed update',
      );
      expect(control.active(_progressWindow), 0);
      expect(c.recording, isTrue);
      expect(c.recordingPaused, isFalse);
      expect(c.statusMessage, isNot('已暂停'));
      expect(store.identityForToken(token)?.phase, isNot(TakePhase.paused));

      c.dispose();
      await pumpEventQueue();
      expect(control.active(_progressWindow), 0);
      expect(control.active(_settle), 0);
      expect(control.activeTimers, isEmpty);
    });
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('a done final during the settle window cancels the pending claim',
      () async {
    await _inPauseZone((control) async {
      final id = _newFileId();
      final ble = ButtonBle()..stageList(fileId: id, frames: 3, duration: 60);
      final store = await _identityStore();
      final c = _controller(ble, store: store);
      c.pauseClaimSettle = _settle;

      ble.emitRecordStatus(id);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == id,
        reason: 'live stream before the pause',
      );
      await _feed(c, ble, const [0]);
      final token = c.realtimeState.takeToken!;
      expect(c.realtimeState.bytesReceived, _frameBytes);
      expect(
        control.created(_progressWindow),
        0,
        reason: 'a single slice is delivered as an edge',
      );
      expect(control.active(_progressWindow), 0);
      expect(control.active(_settle), 0);

      ble.emitStatus(2);
      await pumpEventQueue();
      expect(control.active(_settle), 1);
      expect(c.recording, isTrue);
      expect(c.recordingPaused, isFalse);
      final firstSettle = control.createdFor(_settle).single;

      ble.emitFileDone();
      await _until(
        () =>
            !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
        timeout: const Duration(seconds: 3),
        reason: 'transport finalized with done',
      );
      expect(
        control.active(_settle),
        0,
        reason: 'the done final cancelled the pending pause claim',
      );
      expect(firstSettle.isActive, isFalse);
      expect(control.active(_progressWindow), 0);
      expect(c.recordingPaused, isFalse);
      expect(c.statusMessage, isNot('已暂停'));
      expect(store.identityForToken(token)?.phase, isNot(TakePhase.paused));

      c.dispose();
      await pumpEventQueue();
      expect(control.active(_progressWindow), 0);
      expect(control.active(_settle), 0);
      expect(control.activeTimers, isEmpty);
    });
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('disposing during the settle window cancels the timer without pausing',
      () async {
    await _inPauseZone((control) async {
      final id = _newFileId();
      final ble = ButtonBle()..stageList(fileId: id, frames: 3, duration: 60);
      final store = await _identityStore();
      final c = _controller(ble, store: store, registerTeardown: false);
      var disposed = false;
      addTearDown(() {
        if (!disposed) c.dispose();
      });
      c.pauseClaimSettle = _settle;

      ble.emitRecordStatus(id);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == id,
        reason: 'live stream before the pause',
      );
      await _feed(c, ble, const [0, 1]);
      final token = c.realtimeState.takeToken!;
      expect(c.realtimeState.bytesReceived, 2 * _frameBytes);
      expect(
        control.created(_progressWindow),
        1,
        reason: 'the second slice opened the progress window',
      );
      expect(control.active(_progressWindow), 1);

      ble.emitStatus(2);
      await pumpEventQueue();
      expect(control.active(_settle), 1);
      expect(control.active(_progressWindow), 1);
      expect(c.recording, isTrue);
      expect(c.recordingPaused, isFalse);
      expect(control.created(_settle), 1);

      c.dispose();
      disposed = true;
      // Controller.dispose cancels the claim timer and starts the stream's
      // dispose synchronously before its first await; the progress throttle is
      // reset synchronously too.
      expect(control.active(_settle), 0);
      expect(control.active(_progressWindow), 0);
      expect(control.created(_settle), 1);
      expect(control.created(_progressWindow), 1);
      expect(c.recordingPaused, isFalse);

      await pumpEventQueue();
      expect(control.active(_settle), 0);
      expect(control.active(_progressWindow), 0);
      expect(control.activeTimers, isEmpty);
      expect(c.recordingPaused, isFalse,
          reason: 'disposing must not confirm the pending pause');
      expect(c.statusMessage, isNot('已暂停'));
      expect(store.identityForToken(token)?.phase, isNot(TakePhase.paused));
    });
  }, timeout: const Timeout(Duration(seconds: 30)));
}

RecorderController _controller(
  ButtonBle ble, {
  TakeIdentityStore? store,
  bool registerTeardown = true,
}) {
  final controller = RecorderController(
    loadPersistedState: false,
    ble: ble,
    takeIdentityStore: store,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const [Duration(milliseconds: 60)],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    fileListPageTimeout: const Duration(milliseconds: 300),
    fileListRunTimeout: const Duration(milliseconds: 800),
  );
  controller
    ..autoRealtime = false
    ..encryptReady = true
    ..connected = true
    ..phase = AppPhase.ready;
  if (registerTeardown) addTearDown(controller.dispose);
  return controller;
}

Future<void> _feed(
  RecorderController c,
  ButtonBle ble,
  List<int> sequences,
) async {
  for (final seq in sequences) {
    ble.emitSlice(seq);
    await pumpEventQueue();
  }
  await pumpEventQueue();
  expect(
    c.realtimeState.bytesReceived,
    sequences.length * _frameBytes,
    reason: 'bytesReceived == ${sequences.length * _frameBytes}',
  );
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

int _idCounter = 0;

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 12000 + _idCounter++;
}

Future<TakeIdentityStore> _identityStore() async {
  final dir = await _testRoot.root.createTemp('pause_adv_identity_');
  final store = TakeIdentityStore(
    debugFile: File(p.join(dir.path, 'take_identity.json')),
  );
  addTearDown(() async {
    await store.close();
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  });
  return store;
}

Future<void> _inPauseZone(
  Future<void> Function(_TimerControl control) body,
) async {
  final control = _TimerControl(const [_progressWindow, _settle]);
  try {
    await runZoned<Future<void>>(
      () => body(control),
      zoneSpecification: control.zoneSpecification,
    );
  } finally {
    control.cancelAll();
  }
}

/// One-shot timer created inside [_TimerControl]'s zone that fires only when
/// the test explicitly calls [_TimerControl.fireNext].
class _ManualTimer implements Timer {
  _ManualTimer(this.duration, this._callback, this._zone);

  final Duration duration;
  final void Function() _callback;
  final Zone _zone;
  bool _active = true;
  int _tick = 0;

  @override
  bool get isActive => _active;

  @override
  int get tick => _tick;

  @override
  void cancel() {
    _active = false;
  }

  void fire() {
    if (!_active) {
      throw StateError('controlled timer $duration is no longer active');
    }
    _active = false;
    _tick++;
    _zone.run(_callback);
  }
}

/// Intercepts only the exact controlled durations (the progress window and the
/// pause-claim settle window), delegating every other timer to the parent
/// zone. Tests assert created/active counts and fire windows explicitly.
class _TimerControl {
  _TimerControl(Iterable<Duration> controlled)
      : _controlled = controlled.toSet();

  final Set<Duration> _controlled;
  final List<_ManualTimer> _created = <_ManualTimer>[];

  ZoneSpecification get zoneSpecification => ZoneSpecification(
    createTimer: (self, parent, zone, duration, callback) {
      if (!_controlled.contains(duration)) {
        return parent.createTimer(zone, duration, callback);
      }
      final timer = _ManualTimer(duration, callback, zone);
      _created.add(timer);
      return timer;
    },
  );

  Iterable<_ManualTimer> createdFor(Duration duration) =>
      _created.where((timer) => timer.duration == duration);

  int created(Duration duration) => createdFor(duration).length;

  int active(Duration duration) =>
      createdFor(duration).where((timer) => timer.isActive).length;

  List<_ManualTimer> get activeTimers =>
      _created.where((timer) => timer.isActive).toList(growable: false);

  _ManualTimer fireNext(Duration duration) {
    for (final timer in createdFor(duration)) {
      if (timer.isActive) {
        timer.fire();
        return timer;
      }
    }
    fail('no active controlled timer for $duration');
  }

  void cancelAll() {
    for (final timer in _created) {
      timer.cancel();
    }
  }
}
