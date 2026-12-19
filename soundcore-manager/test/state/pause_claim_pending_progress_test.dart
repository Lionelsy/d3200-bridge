// Device pause during the progress-throttle window.
//
// The real controller and stream run on top of a fake BLE link. A device pause
// (`0x18/0x82 02`) must be confirmed after a quiet beat even when the trailing
// delivery of pre-pause bytes lands shortly after the pause frame. New bytes
// arriving after the pause frame still cancel the claim.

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

late AppTestRoot _testRoot;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_pause_progress_');
    AppSettingsStore.debugFileOverride = _testRoot.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_testRoot);
  });

  test('control: 02 with no pending progress confirms the pause', () async {
    final id = _newFileId();
    final ble = ButtonBle()..stageList(fileId: id, frames: 3, duration: 60);
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'live stream before the pause',
    );
    await _feed(c, ble, const [0, 1, 2]);
    final token = c.realtimeState.takeToken;
    expect(c.realtimeState.bytesReceived, 3 * _frameBytes);

    ble.emitStatus(2);
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse, reason: 'the claim needs a quiet beat');

    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 5),
      reason: 'the quiet beat confirms the device pause',
    );
    expect(c.recording, isFalse);
    final paused = store.identityForToken(token!)!;
    expect(paused.phase, TakePhase.paused);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('02 while a progress delivery is pending still confirms the pause',
      () async {
    final id = _newFileId();
    final ble = ButtonBle()..stageList(fileId: id, frames: 4, duration: 60);
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'live stream before the pause',
    );
    // Slices 0 and 1 catch the delivered copy up. Slice 2 becomes a pending
    // progress state inside the open window, so the controller still reads
    // two slices worth of bytes when the device pause arrives.
    await _feed(c, ble, const [0, 1]);
    final token = c.realtimeState.takeToken;
    expect(c.realtimeState.bytesReceived, 2 * _frameBytes);

    ble.emitSlice(2);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(
      c.realtimeState.bytesReceived,
      2 * _frameBytes,
      reason: 'the third slice is still pending in the throttle window',
    );

    ble.emitStatus(2);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);

    // Trailing delivery of the pre-pause byte lands after the 02.
    await _until(
      () => c.realtimeState.bytesReceived == 3 * _frameBytes,
      timeout: const Duration(seconds: 1),
      reason: 'the trailing progress delivery lands after the 02',
    );

    await Future<void>.delayed(const Duration(milliseconds: 2400));
    expect(
      c.recordingPaused,
      isTrue,
      reason: 'a device pause followed by silence must be confirmed; the '
          'trailing delivery of pre-pause bytes must not cancel it',
    );
    expect(c.recording, isFalse);
    expect(store.identityForToken(token!)?.phase, TakePhase.paused);
  }, timeout: const Timeout(Duration(seconds: 30)));
}

RecorderController _controller(ButtonBle ble, {TakeIdentityStore? store}) {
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
  addTearDown(controller.dispose);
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
  return seconds + 7000 + _idCounter++;
}

Future<TakeIdentityStore> _identityStore() async {
  final dir = await _testRoot.root.createTemp('take_identity_');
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
