// Adversarial timing for the device pause claim during the progress throttle.
//
// The real controller and stream run over a fake BLE link. A device pause
// (`0x18/0x82 02`) is confirmed after a quiet settle window; a trailing
// delivery of pre-pause bytes must not cancel it, while new bytes, a count
// reset, a final transport edge or dispose must.

import 'dart:io';

import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'support/app_test_root.dart';
import 'support/button_ble.dart';

const int _frameBytes = buttonFrameBytes;
const Duration _settle = Duration(milliseconds: 300);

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

    // Two more slices arrive inside the open progress window: the synchronous
    // stream state is already at 4 frames while the delivered copy stays at 2.
    ble.emitSlice(2);
    ble.emitSlice(3);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(c.realtimeState.bytesReceived, 2 * _frameBytes,
        reason: 'both slices are still pending in the throttle window');

    ble.emitStatus(2);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);

    await _until(
      () => c.realtimeState.bytesReceived == 4 * _frameBytes,
      timeout: const Duration(seconds: 1),
      reason: 'the trailing delivery catches up to both pre-pause slices',
    );
    await Future<void>.delayed(_settle + const Duration(milliseconds: 120));

    expect(c.recordingPaused, isTrue);
    expect(c.recording, isFalse);
    expect(store.identityForToken(token)?.phase, TakePhase.paused);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('re-arming a claim keeps the latest synchronous byte baseline',
      () async {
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

    ble.emitSlice(2);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(c.realtimeState.bytesReceived, 2 * _frameBytes);

    ble.emitStatus(2);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    // A duplicated pause while the first claim is still pending: the second
    // arm must replace the timer and take the newest synchronous baseline,
    // not clear it to zero and let the trailing delivery cancel the claim.
    ble.emitStatus(2);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(c.recordingPaused, isFalse);

    await _until(
      () => c.realtimeState.bytesReceived == 3 * _frameBytes,
      timeout: const Duration(seconds: 1),
      reason: 'the trailing delivery of the third slice lands',
    );
    await Future<void>.delayed(_settle + const Duration(milliseconds: 150));

    expect(c.recordingPaused, isTrue);
    expect(c.recording, isFalse);
    expect(store.identityForToken(token)?.phase, TakePhase.paused);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('a byte count reset during the settle window cancels the claim',
      () async {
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

    ble.emitStatus(2);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);

    // A resume/new session resets the byte counter below the armed baseline.
    // It is not a throttled catch-up, so the claim must be cancelled.
    c.handleRealtimeStateForTesting(
      previous.copyWith(bytesReceived: _frameBytes),
    );
    await Future<void>.delayed(_settle + const Duration(milliseconds: 150));

    expect(c.recording, isTrue,
        reason: 'a reset byte counter proves the take moved on');
    expect(c.recordingPaused, isFalse);
    expect(c.statusMessage, isNot('已暂停'));
    expect(store.identityForToken(previous.takeToken!)?.phase,
        isNot(TakePhase.paused));
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('new bytes arriving inside the progress window cancel the claim',
      () async {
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

    ble.emitSlice(2);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(c.realtimeState.bytesReceived, 2 * _frameBytes);
    ble.emitStatus(2);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // The third slice is still pending in the same window; a fourth slice now
    // arrives after the pause frame. The trailing delivery jumps past baseline
    // and must cancel the claim.
    ble.emitSlice(3);
    await _until(
      () => c.realtimeState.bytesReceived == 4 * _frameBytes,
      timeout: const Duration(seconds: 1),
      reason: 'trailing delivery including the post-pause slice',
    );
    await Future<void>.delayed(_settle + const Duration(milliseconds: 150));

    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    expect(c.statusMessage, isNot('已暂停'));
    expect(store.identityForToken(token)?.phase, isNot(TakePhase.paused));
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('a zero-byte claim is cancelled by the first slice in the window',
      () async {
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
    final token = c.realtimeState.takeToken!;

    ble.emitStatus(2);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    ble.emitSlice(0);
    await _until(
      () => c.realtimeState.bytesReceived == _frameBytes,
      timeout: const Duration(seconds: 1),
      reason: 'first live slice reaches the controller',
    );
    await Future<void>.delayed(_settle + const Duration(milliseconds: 150));

    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    expect(store.identityForToken(token)?.phase, isNot(TakePhase.paused));
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('a done final during the settle window cancels the pending claim',
      () async {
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

    ble.emitStatus(2);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    ble.emitFileDone();
    await _until(
      () =>
          !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
      reason: 'transport finalized with done',
    );
    await Future<void>.delayed(_settle + const Duration(milliseconds: 150));

    expect(c.recordingPaused, isFalse);
    expect(c.statusMessage, isNot('已暂停'));
    expect(store.identityForToken(token)?.phase, isNot(TakePhase.paused));
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('disposing during the settle window cancels the timer without pausing',
      () async {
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
    await _feed(c, ble, const [0]);
    final token = c.realtimeState.takeToken!;

    ble.emitStatus(2);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    c.dispose();
    disposed = true;
    await Future<void>.delayed(_settle + const Duration(milliseconds: 150));

    expect(c.recordingPaused, isFalse);
    expect(store.identityForToken(token)?.phase, isNot(TakePhase.paused));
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
    await Future<void>.delayed(Duration.zero);
  }
  await _until(
    () => c.realtimeState.bytesReceived == sequences.length * _frameBytes,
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
