// App stop 竞态 与 take 级 latch —— 只验证离线可断言的部分。
//
// 场景（真实 RecorderController + RealtimeBleStream + TakeIdentityStore，
// 只有 BLE 链路 / 清单页是 fake；③ 额外把 pauseClaimSettle 缩短到 80 ms）：
//
//   App 正在实时录音（take A，App token），用户点了 App 的「结束」
//   （`0x18/82 00` 已写出），但设备没有回 status 0。紧接着用户在设备上
//   按了开始：设备回 `0x18/82 01`（不带 fileId）。这是设备边界上的新
//   take B，不是 A 的继续。
//
// 冻结的行为：
//   ② A 的 2 s App-stop fallback 以“停 A”时捕获的代次为界；B 的 mint 必须
//      让它失效。2.3 s 后 B 仍在录，日志里不能出现 `src=app_stop_fallback`。
//   ③ B 是 0 字节、尚未 live 的新 take。上一 take 迟到的 `02` 只能是一条
//      claim；take 级 epoch / live-evidence latch 已在 B 的 mint 上重置，
//      80 ms settle 后不得把 B 标成暂停，也不得写 device paused journal。
//      作为正例，B 真正 live 之后同样形状的 `02` 仍然必须确认暂停。
//
// 不能离线断言的部分（不写“假通过”）：
//   - 真机 status 1 是否总不带 fileId、status 0 丢失后是否补发、按键时序；
//   - 旧 02 是否真的会在新 take 之后到达（本测试构造最坏顺序）；
//   - PCM → Typeless：`_pcmTap` 在 FLUTTER_TEST 下不监听 17890。

import 'dart:io';

import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/button_ble.dart';

/// A decoded Opus slice is fixed at 160 B.
const int _frameBytes = buttonFrameBytes;

late AppTestRoot _testRoot;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory settingsDir;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_stop_race_');
    // Guard: PcmTap only skips 17890 under FLUTTER_TEST.
    expect(
      Platform.environment['FLUTTER_TEST'],
      'true',
      reason: 'refusing to run without the 17890 bind guard',
    );
    // Never touch the developer's real app_settings.json.
    settingsDir = await Directory.systemTemp.createTemp(
      'anker_stop_race_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(settingsDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await settingsDir.delete(recursive: true);
    } catch (_) {}
    await removeAppTestRoot(_testRoot);
  });

  // ── ② 旧 2 s stop fallback 不得停掉新 device take ────────────────────

  test('② App stop 未收到 status0，设备按键新 take：2.3 s 后仍录音，'
      '不出现 src=app_stop_fallback', () async {
    final logs = <String>[];
    final originalDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    addTearDown(() => debugPrint = originalDebugPrint);

    final appFileId = _newFileId();
    final ble = ButtonBle();
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    expect(await c.startRecord(), isTrue, reason: 'App start');
    ble.emitRecordStatus(appFileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == appFileId,
      reason: 'the App take is live',
    );
    await _feed(c, ble, const [0, 1, 2]);
    final appToken = c.realtimeState.takeToken;
    expect(appToken, isNotNull);
    expect(appToken!, greaterThan(0), reason: 'an App take token');

    await _until(
      () => ble.listRequests == 1,
      reason: 'the App-start inventory request is on the wire',
    );
    final requestsBefore = ble.listRequests;

    // Arm the 2 s fallback: the device never answers with status 0.
    await c.stopRecord();
    expect(c.recording, isTrue, reason: 'status 0 has not arrived');

    // The device key starts take B before that status 0 ever arrives.
    ble.emitStatus(1);
    await _until(
      () => ble.listRequests == requestsBefore + 1,
      reason: 'the device-boundary take requests its own autoRealtime list',
    );
    await _quiet(const Duration(milliseconds: 80));

    final deviceTakes = _deviceTakes(store);
    expect(deviceTakes, isNotEmpty, reason: 'the device boundary mints a take');
    final deviceToken = deviceTakes.first.token;
    expect(deviceToken, lessThan(0), reason: 'a device-key token');
    expect(deviceTakes.first.owner, TakeOwner.device);
    expect(deviceTakes.first.phase, TakePhase.starting);
    expect(store.identityForToken(appToken)!.phase, TakePhase.superseded);

    // Cross the 2 s boundary the old stop armed.
    await Future<void>.delayed(const Duration(milliseconds: 2300));

    expect(
      c.recording,
      isTrue,
      reason: "A's App-stop fallback must not stop take B",
    );
    expect(c.recordingPaused, isFalse);
    expect(
      c.realtimeState.active,
      isTrue,
      reason: "A's transport is untouched by the fallback",
    );
    expect(c.realtimeState.fileId, appFileId);
    expect(
      store.identityForToken(deviceToken)!.phase,
      TakePhase.starting,
      reason: 'the device take must still be non-terminal',
    );
    expect(
      logs.where((message) => message.contains('src=app_stop_fallback')),
      isEmpty,
      reason: 'the superseded fallback generation must not apply a stop',
    );
    expect(
      logs.where((message) => message.contains('src=app_start')),
      isNotEmpty,
      reason: 'the debugPrint capture is live',
    );
  });

  // ── ③ 旧 02 不得暂停新 take；live 后仍能暂停 ─────────────────────────

  test('③ 新 0 字节 device take 不被上一 take 的旧 02 确认暂停；'
      '该 take live 后 02 仍能暂停', () async {
    final appFileId = _newFileId();
    final newFileId = _newFileId();
    final ble = ButtonBle();
    final store = await _identityStore();
    final c = _controller(ble, store: store)
      // Observe the claim without racing the 2 s App-stop fallback.
      ..pauseClaimSettle = const Duration(milliseconds: 80);

    expect(await c.startRecord(), isTrue, reason: 'App start');
    ble.emitRecordStatus(appFileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == appFileId,
      reason: 'the App take is live',
    );
    await _feed(c, ble, const [0, 1, 2]);
    final appToken = c.realtimeState.takeToken;
    expect(appToken, isNotNull);

    await _until(
      () => ble.listRequests == 1,
      reason: 'the App-start inventory request is on the wire',
    );
    final requestsBefore = ble.listRequests;

    // Same precondition as ②: App stop sent, status 0 lost, device key start.
    await c.stopRecord();
    expect(c.recording, isTrue, reason: 'status 0 has not arrived');
    ble.emitStatus(1);
    await _until(
      () => ble.listRequests == requestsBefore + 1,
      reason: 'the device-boundary take requests its own autoRealtime list',
    );
    await _quiet(const Duration(milliseconds: 80));

    final deviceTakes = _deviceTakes(store);
    expect(deviceTakes, isNotEmpty, reason: 'the device boundary mints a take');
    final deviceToken = deviceTakes.first.token;
    expect(deviceToken, lessThan(0), reason: 'a device-key token');
    expect(deviceTakes.first.owner, TakeOwner.device);
    expect(deviceTakes.first.phase, TakePhase.starting);
    expect(
      deviceTakes.first.liveObserved,
      isFalse,
      reason: 'the new take is 0-byte: no live evidence yet',
    );
    expect(store.identityForToken(appToken!)!.phase, TakePhase.superseded);

    // Take B is cold: recording, but no file id and no live sink yet.
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    expect(c.realtimeState.active, isTrue, reason: "A's transport still owns");
    expect(c.realtimeState.fileId, appFileId);
    expect(c.realtimeState.bytesReceived, 3 * _frameBytes);

    // A late pause from take A. `0x18/82` carries no file id, so it looks
    // exactly like a real pause for B.
    ble.emitStatus(2);
    expect(c.recordingPaused, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 300));

    expect(
      c.recording,
      isTrue,
      reason: 'the take-scoped latch is reset; a 0-byte take cannot be paused',
    );
    expect(c.recordingPaused, isFalse);
    expect(c.statusMessage, isNot('已暂停'));
    expect(
      store.identityForToken(deviceToken)!.phase,
      TakePhase.starting,
      reason: 'no device paused journal row for the new take',
    );
    expect(c.realtimeState.active, isTrue);
    expect(c.realtimeState.fileId, appFileId);

    // Positive control: after B is actually live, the same 02 still pauses.
    ble.emitSinglePage(fileId: newFileId, frames: 3, duration: 10);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == newFileId,
      timeout: const Duration(seconds: 5),
      reason: 'the new device take becomes live on its own file',
    );
    ble.emitSlice(0);
    await _until(
      () => c.realtimeState.bytesReceived == _frameBytes,
      reason: 'the new live take receives its first slice',
    );

    ble.emitStatus(2);
    expect(c.recordingPaused, isFalse);
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 2),
      reason: 'a live take pause is still confirmed by the claim settle',
    );
    expect(c.recording, isFalse);
    expect(c.statusMessage, '已暂停');
    expect(
      store.identityForToken(deviceToken)!.phase,
      TakePhase.paused,
      reason: 'the confirmed pause is journaled for the device take',
    );
  });
}

// ── controller / helpers ─────────────────────────────────────────────────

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
    // Only gates catching up on already-finished files; the current take's
    // live stream is always opened.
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

Future<void> _quiet(Duration duration) => Future<void>.delayed(duration);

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

/// Private take-identity journal (production keeps it in Application
/// Support).
Future<TakeIdentityStore> _identityStore() async {
  final dir = await Directory.systemTemp.createTemp('anker_stop_race_identity_');
  final store = TakeIdentityStore(
    debugFile: File(p.join(dir.path, 'take_identity.json')),
  );
  addTearDown(() async {
    await store.close();
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });
  return store;
}

/// A file id far in the future, so §2.3's RTC gate cannot reject it.
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 6000 + _idCounter++;
}

/// Device takes in the journal, newest first.
List<TakeIdentity> _deviceTakes(TakeIdentityStore store) =>
    store.takes.where((take) => take.owner == TakeOwner.device).toList();
