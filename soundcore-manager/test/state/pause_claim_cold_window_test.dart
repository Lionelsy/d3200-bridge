// pause-claim 的 cold / named 窗口锁定。
//
// 真实 RecorderController + RealtimeBleStream + DeviceDeletePolicy，只有 BLE
// 链路（ButtonBle）与时钟/导出目录被替换。这里专门覆盖 `_armPauseClaim`
// 的例外收窄（recorder_controller.dart 的 `_takeStatusNamedToken` /
// `pauseClaimHasPendingStart`）：
//
//   ① cold status1（无 fileId）→ autoRealtime 页 kick X → 1A/07 被扣住
//      > 2 s（`_liveStartInFlightFileId/Token` 仍是本 take，sink 未发布）→
//      旧 0x18/82 02 只能 arm，不能确认暂停；释放后首片到达，同样形状的
//      02 仍必须确认。
//   ② ① 的同一 take：首片到达后旧 02 → paused（不能被“cold 不暂停”误伤）。
//   ③ named 1A06：take 已有自己的 fileId，1A/07 仍被扣住、0 字节时 02 仍按
//      语义确认（paused + journal unproven），否则 continue 会错误
//      append 同 id 旧导出。
//   ④ 正常 App take：device-origin 02 在 0 字节时仍只是 claim（规则不变）；
//      App 自己的 `pauseRecord()` 仍然立即生效（App 语义不变）。
//
// 额外的 arm-time 快照用例：02 先到、1A06 在 2 s settle 内才到，不能让
// 后来的 1A06 反向授权这次旧的 02。
//
// 不能离线断言的部分（故意不写“假通过”测试）：
//   - 真机的 1A06/1A07/02 到达顺序、00 写耗时、fileId 复用；
//   - 真实设备在 pause 后是否继续发送切片（本文件用“2 s 无新字节”构造）；
//   - PCM → Typeless（`_pcmTap` 不可注入）。

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/protocol/commands.dart';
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

  late Directory settingsDir;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_pause_claim_');
    // 守卫守卫：PcmTap 只在 FLUTTER_TEST 下跳过 17890。
    expect(
      Platform.environment['FLUTTER_TEST'],
      'true',
      reason: 'refusing to run without the 17890 bind guard',
    );
    settingsDir = await Directory.systemTemp.createTemp(
      'anker_pause_claim_settings_',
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

  // ── ①③ cold no-fileId vs named fileId 的 0 字节窗口 ────────────────

  test('① cold kick + 1A/07 扣住 >2 s：旧 02 不暂停；首片到达后仍暂停', () async {
    final id = _newFileId();
    // 带 currentTransport trailer 的 autoRealtime 页：cold arm 用 X 打开
    // sink；这条路径只绑 `_currentRecording.fileId`，不是 1A06 命名。
    final ble = _GatedButtonBle()
      ..stageList(fileId: id, frames: 3, duration: 60);
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    // 扣住 1A/07 的写线：`_liveStartInFlightFileId/Token` 已指向本 take，
    // 但 sink 尚未发布（首 live 前的 in-flight 窗口）。
    ble.blockStartFor(id);
    ble.emitStatus(1);
    await _until(
      () => ble.blockedStartIds.contains(id),
      reason: 'the cold autoRealtime kick reaches the blocked 1A/07 write',
    );

    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    expect(
      c.currentRecordingReference?.fileId,
      id,
      reason: 'the cold kick binds X before the head write completes',
    );
    expect(
      c.realtimeState.active,
      isFalse,
      reason: 'a blocked start never publishes a live sink',
    );
    expect(c.realtimeState.bytesReceived, 0);
    final coldStarts = ble.liveStarts;
    expect(coldStarts, hasLength(1), reason: 'exactly one 1A/07 attempt');
    expect(_startFileId(coldStarts.single), id);
    expect(_startRealtimeFlag(coldStarts.single), 1);

    final coldTake = _deviceTakes(store).single;
    expect(coldTake.token, lessThan(0), reason: 'a device-key take');
    expect(coldTake.phase, TakePhase.starting);
    expect(coldTake.liveObserved, isFalse);

    // 旧 take 的 02 在新 take 的 in-flight 窗口内到达。该 cold take 没有
    // 1A06 命名，例外不得成立：2 s 后仍不能确认暂停。
    ble.emitStatus(2);
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 2300));

    expect(
      c.recording,
      isTrue,
      reason: 'a cold no-fileId take must not pause on a 0-byte old 02',
    );
    expect(c.recordingPaused, isFalse);
    expect(c.statusMessage, isNot('已暂停'));
    expect(c.realtimeState.active, isFalse);
    expect(c.realtimeState.bytesReceived, 0);
    final afterColdClaim = store.identityForToken(coldTake.token)!;
    expect(
      afterColdClaim.phase,
      TakePhase.starting,
      reason: 'the ignored 02 must not journal paused',
    );
    expect(afterColdClaim.liveObserved, isFalse);

    // 释放被扣住的 1A/07；首片到达后同一形状的 02 有了本 take 的字节证据，
    // 必须重新走确认路径。
    ble.releaseStartFor(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      timeout: const Duration(seconds: 5),
      reason: 'the held cold start completes after release',
    );
    expect(c.recordingPaused, isFalse);

    await _feed(c, ble, const [0]);
    expect(c.realtimeState.bytesReceived, _frameBytes);

    ble.emitStatus(2);
    expect(c.recordingPaused, isFalse, reason: 'the claim still settles 2 s');
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 5),
      reason: 'with a first slice the same 02 is confirmed',
    );
    expect(c.recording, isFalse);
    expect(c.statusMessage, '已暂停');
    final paused = store.identityForToken(coldTake.token)!;
    expect(paused.phase, TakePhase.paused);
    expect(
      paused.liveObserved,
      isTrue,
      reason: 'the take did reach live before this pause',
    );
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('③ named 1A06 + 1A/07 扣住：0 字节 02 仍确认 paused/unproven', () async {
    final id = _newFileId();
    final ble = _GatedButtonBle();
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    // 1A06 先命名文件：take 在 pause 到达时已有自己的 fileId，这是首 live 前暂停
    // 例外唯一允许的形状。
    ble.blockStartFor(id);
    ble.emitRecordStatus(id);
    await _until(
      () => ble.blockedStartIds.contains(id),
      reason: 'the 1A06 live start reaches the blocked 1A/07 write',
    );

    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    expect(c.currentRecordingReference?.fileId, id);
    expect(c.realtimeState.active, isFalse);
    expect(c.realtimeState.bytesReceived, 0);
    final starts = ble.liveStarts;
    expect(starts, hasLength(1));
    expect(_startFileId(starts.single), id);
    expect(_startRealtimeFlag(starts.single), 1);

    final namedTake = _deviceTakes(store).single;
    expect(namedTake.token, lessThan(0));
    expect(namedTake.phase, TakePhase.starting);
    expect(namedTake.fileId, id);
    expect(namedTake.liveObserved, isFalse);

    ble.emitStatus(2);
    expect(c.recordingPaused, isFalse, reason: 'a non-App pause is a claim');
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 8),
      reason:
          'a named device take may confirm a pause before its first live '
          'pre-live pause edge',
    );
    expect(c.recording, isFalse);
    expect(c.statusMessage, '已暂停');

    final paused = store.identityForToken(namedTake.token)!;
    expect(paused.phase, TakePhase.paused);
    expect(paused.fileId, id);
    expect(
      paused.liveObserved,
      isFalse,
      reason: 'the held 1A/07 never reached a live edge',
    );
    expect(
      paused.identityUnproven,
      isTrue,
      reason:
          'a device pause before the first live edge proves nothing; the '
          'continue must open fresh + quarantine',
    );
    expect(c.realtimeState.bytesReceived, 0);
    expect(c.realtimeState.quarantinedPath, isNull);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('①b 02 先到、1A06 在 2 s settle 内才到：不得反向授权旧 02', () async {
    final id = _newFileId();
    final ble = _GatedButtonBle()
      ..stageList(fileId: id, frames: 3, duration: 60);
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    ble.blockStartFor(id);
    ble.emitStatus(1);
    await _until(
      () => ble.blockedStartIds.contains(id),
      reason: 'the cold kick reaches the blocked 1A/07 write',
    );

    ble.emitStatus(2);
    expect(c.recordingPaused, isFalse, reason: 'the old 02 only arms a claim');

    // arm 时 take 还没有自己的 fileId；settle 窗口内才到的 1A06 不能把这次
    // 旧 02 变成可确认的暂停。等 status 文案证明 1A06 真的已应用（cold kick
    // 早已绑定 `_currentRecording`，只用 fileId 等待会在 1A06 之前就通过）。
    ble.emitRecordStatus(id);
    await _until(
      () => c.statusMessage?.contains('$id') ?? false,
      reason: 'the late 1A06 names the file',
    );
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);

    await Future<void>.delayed(const Duration(milliseconds: 2300));
    expect(
      c.recording,
      isTrue,
      reason:
          'the 02 was armed without a named file; a later 1A06 cannot '
          'retroactively authorize it',
    );
    expect(c.recordingPaused, isFalse);
    expect(c.statusMessage, isNot('已暂停'));
    final take = _deviceTakes(store).single;
    expect(take.phase, TakePhase.starting);
    expect(take.liveObserved, isFalse);
  }, timeout: const Timeout(Duration(seconds: 30)));

  // ── ④ 正常 App take 的 pause 语义不变 ──────────────────────────────

  test('④ App take：0 字节 device 02 不确认；App pauseRecord 仍立即生效', () async {
    final id = _newFileId();
    final ble = _GatedButtonBle();
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    expect(await c.startRecord(), isTrue, reason: 'App start');
    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'the App take is live',
    );
    expect(c.realtimeState.bytesReceived, 0);
    final token = c.realtimeState.takeToken;
    expect(token, isNotNull);
    expect(token!, greaterThan(0), reason: 'an App take has a positive token');
    final live = store.identityForToken(token)!;
    expect(live.owner, TakeOwner.app);
    expect(live.phase, TakePhase.live);
    expect(live.liveObserved, isTrue);

    // 设备发来的 02 在 0 字节 App take 上仍只是 claim；新例外要求 device
    // owner + 1A06 命名，App take 永远不满足。
    ble.emitStatus(2);
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 2300));
    expect(
      c.recording,
      isTrue,
      reason: 'a 0-byte App take must keep the claim rule for a device 02',
    );
    expect(c.recordingPaused, isFalse);
    expect(c.statusMessage, isNot('已暂停'));
    expect(
      store.identityForToken(token)!.phase,
      TakePhase.live,
      reason: 'the ignored claim must not journal a pause',
    );

    // App 自己的暂停不走 claim：立即生效，且 journal 仍是 App owner。
    await c.pauseRecord();
    expect(
      c.recordingPaused,
      isTrue,
      reason: 'the App pause command is authoritative and immediate',
    );
    expect(c.recording, isFalse);
    expect(c.statusMessage, '已暂停');
    final paused = store.identityForToken(token)!;
    expect(paused.owner, TakeOwner.app);
    expect(paused.phase, TakePhase.paused);
    expect(paused.liveObserved, isTrue);
    expect(
      paused.identityUnproven,
      isFalse,
      reason: 'an App take pause is not forced unproven by the pre-live pause rule',
    );
  }, timeout: const Timeout(Duration(seconds: 30)));

  // ── ⑤ pending 进度尾随交付：预暂停字节不算新字节 ─────────────────────

  test('⑤ trailing delivery of pre-pause bytes still confirms the pause',
      () async {
    final id = _newFileId();
    final ble = ButtonBle()..stageList(fileId: id, frames: 4, duration: 60);
    final store = await _identityStore();
    final c = _controller(ble, store: store);
    c.pauseClaimSettle = const Duration(milliseconds: 300);

    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'live stream before the pause',
    );
    await _feed(c, ble, const [0, 1]);
    final token = c.realtimeState.takeToken!;
    expect(c.realtimeState.bytesReceived, 2 * _frameBytes);

    ble.emitSlice(2);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(c.realtimeState.bytesReceived, 2 * _frameBytes);

    ble.emitStatus(2);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);

    await _until(
      () => c.realtimeState.bytesReceived == 3 * _frameBytes,
      timeout: const Duration(seconds: 1),
      reason: 'trailing progress delivery after the 02',
    );
    await Future<void>.delayed(const Duration(milliseconds: 450));

    expect(c.recordingPaused, isTrue);
    expect(c.recording, isFalse);
    expect(store.identityForToken(token)?.phase, TakePhase.paused);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('⑥ new bytes after the pause frame cancel the pause claim', () async {
    final id = _newFileId();
    final ble = ButtonBle()..stageList(fileId: id, frames: 4, duration: 60);
    final store = await _identityStore();
    final c = _controller(ble, store: store);
    c.pauseClaimSettle = const Duration(milliseconds: 300);

    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'live stream before the pause',
    );
    await _feed(c, ble, const [0, 1]);
    final token = c.realtimeState.takeToken!;

    ble.emitSlice(2);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    ble.emitStatus(2);
    await _until(
      () => c.realtimeState.bytesReceived == 3 * _frameBytes,
      timeout: const Duration(seconds: 1),
      reason: 'trailing progress delivery after the 02',
    );

    ble.emitSlice(3);
    await _until(
      () => c.realtimeState.bytesReceived == 4 * _frameBytes,
      timeout: const Duration(seconds: 1),
      reason: 'post-pause slice reaches the controller',
    );
    await Future<void>.delayed(const Duration(milliseconds: 450));

    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    expect(c.statusMessage, isNot('已暂停'));
    expect(store.identityForToken(token)?.phase, isNot(TakePhase.paused));
  }, timeout: const Timeout(Duration(seconds: 30)));
}

// ── controller / fake 装配 ───────────────────────────────────────────────

/// ButtonBle + 可扣住指定 fileId 的 1A/07 head 写线。
///
/// `writeCommand` 在真实 fake 里只记录写线，不等待设备；这里在记录后挂起，
/// 模拟“1A/07 已发起、会话尚未发布 live”的首 live 前窗口。等待期间
/// `_liveStartInFlightFileId/Token` 仍由 controller 保持，正是该例外会
/// 误命中的位置。
class _GatedButtonBle extends ButtonBle {
  final List<int> blockedStartIds = <int>[];
  final Map<int, Completer<void>> _startGates = <int, Completer<void>>{};

  void blockStartFor(int fileId) {
    _startGates[fileId] = Completer<void>();
  }

  void releaseStartFor(int fileId) {
    final gate = _startGates.remove(fileId);
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  @override
  Future<void> writeCommand(List<int> frame) async {
    final isStart = isCommand(frame, RxCmd.transportType, RxCmd.fileHeadId);
    final fileId = isStart ? startFileId(frame) : null;
    final gate = fileId == null ? null : _startGates[fileId];
    await super.writeCommand(frame);
    if (gate != null) {
      blockedStartIds.add(fileId!);
      await gate.future;
    }
  }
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
    // 只影响暂停/断连后补拉离线文件；当前 take 的实时流不受影响。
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

/// 远大于“现在”的 fileId，避开 §2.3 的 RTC 时间门。
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 6000 + _idCounter++;
}

/// 私有的 take-identity journal（生产环境由容器内 Support 目录持有）。
Future<TakeIdentityStore> _identityStore() async {
  final dir = await Directory.systemTemp.createTemp('anker_pause_claim_id_');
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

/// journal 里的设备 take，最新在前。
List<TakeIdentity> _deviceTakes(TakeIdentityStore store) =>
    store.takes.where((take) => take.owner == TakeOwner.device).toList();

int _startFileId(List<int> frame) => startFileId(frame);

int _startRealtimeFlag(List<int> frame) => frame[17] & 0xFF;
