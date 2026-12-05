// App stop 竞态 —— 探测超时（没有 `_AppTake`）分支。
//
// 场景（真实 RecorderController + RealtimeBleStream + TakeIdentityStore；
// 只有 BLE 链路 / 清单页是 fake，`_NoProbeBle` 故意不回答启动探针）：
//
//   App 点「开始」时设备没有回答 `device_info`（探针超时）。`0x18/82 01`
//   仍然发出，App take 以 positive token 记入 journal，但 `_AppTake` 为
//   null（设备空闲未被证明）。随后：
//
//     App 点「结束」→ `0x18/82 00` 写出，设备没有回 status 0；
//     2 s 内用户在设备上按下开始 → `0x18/82 01`，不带 fileId。
//
// 冻结的行为：
//   ① 该 status 1 被识别为**新的 device take**：旧 App token 记
//      `superseded`，mint 负 token、phase `starting`；新 take 有自己的
//      autoRealtime 清单请求，并带有冷启动 arm（只允许冷 take 的第一个
//      plausible 文件开流）。
//   ② 旧 App stop 的 2 s fallback 以停止时的代次为界；新 device take 的
//      mint 必须让它失效。2.3 s 后新 take 仍在 recording，日志里没有
//      `src=app_stop_fallback`，journal 仍是 `starting`（非 terminal）。
//   ③ 有 `_AppTake` 的正常 App stop 行为不变：`stopRecord` 仍写
//      `stopping`，设备按键 status 1 仍 mint device take 且不被 fallback
//      停掉（与 `device_stop_race_test.dart` ② 同一语义，这里作为 B2
//      `_appTake == null` 硬闸的回归对照）。
//   ④ `0x18/82 00` 仍被扣在写线上（`stopRecord` 尚未返回）时，设备按键
//      status 1（无 fileId）就已经被收养：B2 的 pending 在发送前置位，
//      不依赖写成功。收养建立 cold arm 并请求 autoRealtime；释放 00 后
//      该 arm 仍能 kick（`stopRecord` 的写后清理按 token 门控），2.3 s
//      后没有 `src=app_stop_fallback`。
//   ⑤ 同一个 await 窗口内 status 0 先到：正常停止（不收养、不 mint
//      device take、无 fallback）。写完成后不再触发收养。
//   ⑥ 00 写出失败：pending 回滚；随后的 status 1（无 fileId）不能被
//      当成新 take 收养（否则一次没发生的停止会凭空制造 device take）。
//
// 不能离线断言 / 未覆盖：
//   - 「旧 status 0 晚到不误终新 device take」**当前实现不支持**：收养后
//     `_clearAppStopWait()` 已清掉 pending，迟到的 status 0 走普通 stop 分支
//     （recorder_controller.dart:7916 起），`_appTake == null` 时
//     `_finishOrphanToken(_takeToken!)` 会把**新** device token 记为
//     finalized（:7947-7949）。这是实现 owner 已记录的已知限制
//     （"adopt 后迟到 status0 会终结新 device token"），因此本文件不写一个
//     "误终也不发生" 的假断言。等实现真正按旧 fileId 区分迟到 status 0 后，
//     再在 ① 之后补该用例。
//   - 真机 status 1 是否总不带 fileId、status 0 丢失后是否补发、按键时序；
//   - 真机旧 status 0 与新 take 在同一 characteristic 上是否严格有序；
//   - 真机 `0x18/82 00` 的写耗时是否真的能覆盖 status 1 的到达（本文件用
//     fake 的 stop gate 把 00 扣在平台上，证明的是控制器的 await 窗口语义）；
//   - PCM → Typeless：`_pcmTap` 在 FLUTTER_TEST 下不监听 17890。

import 'dart:io';

import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'support/app_test_root.dart';
import 'support/button_ble.dart';

/// 一个解码后的 Opus 切片固定 160 B。
const int _frameBytes = buttonFrameBytes;

late AppTestRoot _testRoot;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory settingsDir;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_stop_race_no_apptake_');
    // 守卫：PcmTap 只在 FLUTTER_TEST 下跳过 17890。
    expect(
      Platform.environment['FLUTTER_TEST'],
      'true',
      reason: 'refusing to run without the 17890 bind guard',
    );
    // 不碰开发者真实的 app_settings.json。
    settingsDir = await Directory.systemTemp.createTemp(
      'anker_stop_race_no_apptake_settings_',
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

  // ── ① 探测超时 + App stop + 设备按键新 take ──────────────────────────

  test('① 探测超时（_AppTake=null）→ App stop → 2 s 内设备按键 status1 '
      '无 fileId：识别为新 device take、有 cold arm、发 autoRealtime', () async {
    final race = await _startProbeTimeoutRace();

    // 收养发生在 status 1 帧里，不是正常的 new-take 分支：旧 App token
    // 必须被 superseded，而不是留在 starting 等 2 s fallback。
    final deviceTake = _onlyDeviceTake(race.store);
    expect(deviceTake.token, lessThan(0), reason: 'a device-key token');
    expect(deviceTake.owner, TakeOwner.device);
    expect(deviceTake.phase, TakePhase.starting);
    expect(
      race.store.identityForToken(race.appToken)!.phase,
      TakePhase.superseded,
      reason: 'the probe-timeout App take cannot survive the new device take',
    );
    expect(_onlyDeviceTake(race.store).isTerminal, isFalse);

    expect(race.controller.recording, isTrue);
    expect(race.controller.recordingPaused, isFalse);
    expect(
      race.controller.realtimeState.active,
      isFalse,
      reason: 'the adopted take has no live sink before its first file',
    );
    expect(
      race.ble.listRequests,
      race.requestsBefore + 1,
      reason: 'the adopted take issued exactly one autoRealtime request',
    );
    expect(
      race.ble.liveStarts,
      isEmpty,
      reason: 'the empty App-start page must not open a sink before the arm',
    );

    // cold arm 的行为证明：`_fileListRunMayKick` 对请求型 autoRealtime 页
    // 要求 `_deviceColdKickArm != null`（recorder_controller.dart:2515-2524）。
    // 这张页在 arm 之后入队，且 trailer 命名一个冷 take 可拥有的新文件；
    // 没有 arm 时它只能被记为 "stale list" 而不 kick。
    race.ble.releaseNextListPage();
    await _until(
      () =>
          race.controller.realtimeState.active &&
          race.controller.realtimeState.fileId == race.newFileId,
      reason: 'the cold arm admits the first plausible file of the new take',
    );

    final starts = race.ble.liveStarts;
    expect(starts, hasLength(1), reason: 'exactly one 1A/07 realtime start');
    expect(startFileId(starts.single), race.newFileId);
    expect(
      startRealtimeFlag(starts.single),
      1,
      reason: 'the new device take must request realtime slices',
    );
    expect(
      race.controller.realtimeState.takeToken,
      deviceTake.token,
      reason: 'the sink belongs to the adopted device token',
    );
    final live = race.store.identityForToken(deviceTake.token)!;
    expect(live.phase, TakePhase.live);
    expect(live.fileId, race.newFileId);
    expect(race.controller.recording, isTrue);
  });

  // ── ② 旧 App-stop 2 s fallback 不得停掉新 device take ────────────────

  test('② 收养后 2.3 s：不出现 src=app_stop_fallback，新 take 仍 recording、'
      'journal 仍 starting', () async {
    final race = await _startProbeTimeoutRace();
    final deviceToken = _onlyDeviceTake(race.store).token;
    expect(deviceToken, lessThan(0));

    // 跨过旧 App stop 在 stopRecord 里 armed 的 2 s 边界。旧 timer 捕获的
    // generation 已被收养路径的 `_resetTakeScopedLatches` 自增作废
    // （recorder_controller.dart:3328-3337）。
    await Future<void>.delayed(const Duration(milliseconds: 2300));

    expect(
      race.controller.recording,
      isTrue,
      reason: "the previous App stop's fallback must not stop the new take",
    );
    expect(race.controller.recordingPaused, isFalse);
    expect(
      race.controller.statusMessage,
      isNot('已停止录音'),
      reason: 'the fallback applies a stop with that message',
    );
    expect(
      race.logs.where((message) => message.contains('src=app_stop_fallback')),
      isEmpty,
      reason: 'the superseded fallback generation must be a no-op',
    );
    final device = race.store.identityForToken(deviceToken)!;
    expect(
      device.phase,
      TakePhase.starting,
      reason: 'the device take is still non-terminal after 2.3 s',
    );
    expect(device.isTerminal, isFalse);
    expect(
      race.store.identityForToken(race.appToken)!.phase,
      TakePhase.superseded,
      reason: 'the old App take stays superseded; it was never finalized',
    );
  });

  // ── ③ 有 _AppTake 的正常 App stop 行为不变 ───────────────────────────

  test('③ 正常 App stop（有 _AppTake）：仍写 stopping、status1 仍 mint '
      'device take，2.3 s 无 fallback', () async {
    final logs = <String>[];
    final originalDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    addTearDown(() => debugPrint = originalDebugPrint);

    final appFileId = _deviceFileIdAhead();
    // 默认 ButtonBle 回答 device_info "空闲"：探针成功 → 有 `_AppTake`。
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
    await _until(
      () => c.deviceLibraryLoaded,
      reason: 'the App-start inventory settled',
    );
    final requestsBefore = ble.listRequests;

    // 正常 App stop：有 `_AppTake` 时旧实现就会写 `stopping`；B2 的
    // `_appTake == null` 硬闸不得改变它。
    await c.stopRecord();
    expect(c.recording, isTrue, reason: 'status 0 has not arrived');
    expect(
      store.identityForToken(appToken)!.phase,
      TakePhase.stopping,
      reason: 'a confirmed probe keeps the normal App-stop journal row',
    );

    // 设备按键开始（不带 fileId）。App 路径走 `appStopRequested` 分支，
    // 仍然 mint 新的 device take、重建 cold arm 并请求 autoRealtime。
    ble.emitStatus(1);
    await _until(
      () => ble.listRequests == requestsBefore + 1,
      reason: 'the device-boundary take requests its own inventory',
    );
    await _quiet(const Duration(milliseconds: 80));

    final deviceTakes = _deviceTakes(store);
    expect(
      deviceTakes,
      hasLength(1),
      reason: 'the device boundary mints a take',
    );
    final deviceToken = deviceTakes.single.token;
    expect(deviceToken, lessThan(0), reason: 'a device-key token');
    expect(deviceTakes.single.phase, TakePhase.starting);
    expect(store.identityForToken(appToken)!.phase, TakePhase.superseded);

    // 旧 App take 的实时传输不被 B2 改动：sink 仍属于旧文件，字节不丢。
    expect(c.recording, isTrue);
    expect(c.realtimeState.active, isTrue);
    expect(c.realtimeState.fileId, appFileId);
    expect(c.realtimeState.bytesReceived, 3 * _frameBytes);
    expect(c.realtimeState.takeToken, appToken);

    // 跨过 2 s：新 device take 不得被 App stop 的 fallback 停掉。
    await Future<void>.delayed(const Duration(milliseconds: 2300));
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    expect(
      store.identityForToken(deviceToken)!.phase,
      TakePhase.starting,
      reason: 'the device take stays non-terminal',
    );
    expect(
      logs.where((message) => message.contains('src=app_stop_fallback')),
      isEmpty,
      reason: 'the App-stop fallback must not apply to the newer take',
    );
  });

  // ── ④ 00 仍在写线上时 status1（无 fileId）已经收养 ───────────────────

  test('④ App stop 的 00 尚未完成写时设备 status1（无 fileId）：'
      '立即收养、有 cold arm、2.3 s 无 app_stop_fallback', () async {
    final race = await _startAwaitWindowRace();
    final c = race.controller;
    final ble = race.ble;

    // 这一帧到达时 `stopRecord` 仍在 await 00 的平台写。pending 必须在发送
    // 前置位，否则它会被 no-op 吞掉，等写完成后 2 s fallback 结束的将是
    // 设备刚启动的这个新 take。
    final requestsBefore = ble.listRequests;
    ble.stageListPage(
      entries: {race.newFileId: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: race.newFileId,
      currentDuration: 15,
    );
    ble.emitStatus(1);
    await _until(
      () => _deviceTakes(race.store).isNotEmpty,
      reason: 'the status-1 frame is adopted while the 00 write is held',
    );
    expect(
      ble.heldStopWrites,
      1,
      reason: 'adoption must happen inside the stop write await window',
    );

    final deviceTake = _onlyDeviceTake(race.store);
    expect(deviceTake.token, lessThan(0), reason: 'a device-key token');
    expect(deviceTake.owner, TakeOwner.device);
    expect(deviceTake.phase, TakePhase.starting);
    expect(deviceTake.isTerminal, isFalse);
    expect(
      race.store.identityForToken(race.appToken)!.phase,
      TakePhase.superseded,
      reason: 'the probe-timeout App take is superseded by the adopted take',
    );
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    expect(
      c.realtimeState.active,
      isFalse,
      reason: 'the adopted take has no live sink before its first file',
    );
    expect(ble.stopRequests, 1, reason: 'only the App stop 00 was written');
    // autoRealtime 的 1B/0E 请求排在仍被扣住的 00 之后（arbiter 严格 FIFO），
    // 所以此刻还没有出现在写线上。
    expect(
      ble.listRequests,
      requestsBefore,
      reason: 'the adopt inventory request waits behind the held stop write',
    );

    // 释放 00。收养 take 的 arm 必须活过 stopRecord 的写后清理：清理按
    // “这次 stop 结束的 token”门控，不能误关 await 期间新 take 的 arm。
    ble.releaseStopCommand();
    await race.stopFuture;
    await _until(
      () =>
          ble.listRequests == requestsBefore + 1 && ble.pendingListRequests == 1,
      reason: 'the adopted take requests its own autoRealtime inventory',
    );
    await _until(
      () => race.logs.any(
        (message) =>
            message.contains('arm auto stream (device_start_after_app_stop)'),
      ),
      reason: 'the adoption path (not the generic status path) armed autoRealtime',
    );

    ble.releaseNextListPage();
    await _until(
      () =>
          c.realtimeState.active && c.realtimeState.fileId == race.newFileId,
      reason: 'the cold arm admits the first plausible file of the new take',
    );
    final starts = ble.liveStarts;
    expect(starts, hasLength(1), reason: 'exactly one 1A/07 realtime start');
    expect(startFileId(starts.single), race.newFileId);
    expect(startRealtimeFlag(starts.single), 1);
    expect(c.realtimeState.takeToken, deviceTake.token);
    final live = race.store.identityForToken(deviceTake.token)!;
    expect(live.phase, TakePhase.live);
    expect(live.fileId, race.newFileId);

    // 跨过旧 stop 在发送前捕获的 2 s 代次：收养已让它失效。即使 00 是在
    // 收养之后才完成写，也不能重新武装 fallback。
    await Future<void>.delayed(const Duration(milliseconds: 2300));
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    expect(
      c.statusMessage,
      isNot('已停止录音'),
      reason: 'the fallback applies a stop with that message',
    );
    expect(
      race.logs.where((message) => message.contains('src=app_stop_fallback')),
      isEmpty,
      reason: 'the stop fallback generation was invalidated by the adoption',
    );
    expect(
      race.store.identityForToken(deviceTake.token)!.isTerminal,
      isFalse,
      reason: 'the adopted take is still recording after 2.3 s',
    );
  });

  // ── ⑤ 00 写窗口内 status 0 先到：正常停止、不收养 ─────────────────────

  test('⑤ 00 尚未完成写时 status 0 先到：正常停止、不 mint device take、'
      '无 fallback', () async {
    final race = await _startAwaitWindowRace();
    final c = race.controller;
    final ble = race.ble;

    ble.emitStatus(0, durationSec: 15);
    await _until(
      () => !c.recording,
      reason: 'the stop proof applies while the 00 write is still held',
    );
    expect(
      ble.heldStopWrites,
      1,
      reason: 'status 0 arrived before the stop write completed',
    );
    expect(c.recordingPaused, isFalse);
    expect(
      _deviceTakes(race.store),
      isEmpty,
      reason: 'a stop proof must never mint a device take',
    );
    expect(
      race.store.identityForToken(race.appToken)!.phase,
      TakePhase.finalized,
      reason: 'the orphan App token gets the normal terminal row',
    );

    // 迟到的 00 写完成不得重新武装或收养任何 take。
    ble.releaseStopCommand();
    await race.stopFuture;
    await _quiet(const Duration(milliseconds: 100));
    expect(c.recording, isFalse);
    expect(ble.stopRequests, 1);
    expect(_deviceTakes(race.store), isEmpty);
    expect(
      ble.listRequests,
      greaterThanOrEqualTo(2),
      reason: 'the status-0 inventory request is on the wire',
    );

    await Future<void>.delayed(const Duration(milliseconds: 2300));
    expect(c.recording, isFalse);
    expect(_deviceTakes(race.store), isEmpty);
    expect(
      race.logs.where((message) => message.contains('src=app_stop_fallback')),
      isEmpty,
      reason: 'a status 0 inside the write window is a normal stop',
    );
  });

  // ── ⑥ 00 写出失败：pending 回滚，后续 status1 不被收养 ────────────────

  test('⑥ 00 写出失败：pending 回滚，随后 status1（无 fileId）不被收养', () async {
    final race = await _startAwaitWindowRace();
    final c = race.controller;
    final ble = race.ble;

    ble.releaseStopCommand(
      failing: true,
      error: StateError('injected stop-command write failure'),
    );
    await race.stopFuture;
    expect(ble.heldStopWrites, 1);
    expect(
      c.recording,
      isTrue,
      reason: 'a stop that never went out must not stop locally',
    );
    expect(
      race.store.identityForToken(race.appToken)!.phase,
      TakePhase.starting,
      reason: 'no stop proof, so no stopping/finalized row',
    );
    expect(_deviceTakes(race.store), isEmpty);

    // 如果 pre-send marker 没回滚，这一帧就会被当成“App stop 期间设备开始”
    // 而 mint 出一个 device take —— 一次没发生的停止凭空制造新 take。
    final requestsBefore = ble.listRequests;
    ble.emitStatus(1);
    await _quiet(const Duration(milliseconds: 120));
    expect(
      _deviceTakes(race.store),
      isEmpty,
      reason: 'a failed stop cannot adopt a device take',
    );
    expect(
      race.store.identityForToken(race.appToken)!.phase,
      TakePhase.starting,
      reason: 'the App take is still the recording one',
    );
    expect(
      ble.listRequests,
      requestsBefore,
      reason: 'the duplicate status-1 ACK requests no inventory',
    );
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    expect(c.realtimeState.active, isFalse);
  });
}

// ── 探测超时 → stop → 设备 status1 的公共装配 ────────────────────────────

/// ① ② 的前置条件与断言夹具。
class _NoAppTakeRace {
  _NoAppTakeRace({
    required this.controller,
    required this.ble,
    required this.store,
    required this.logs,
    required this.appToken,
    required this.newFileId,
    required this.requestsBefore,
  });

  final RecorderController controller;
  final _NoProbeBle ble;
  final TakeIdentityStore store;
  final List<String> logs;

  /// 探测超时 start 的 positive App token（`_AppTake` 为 null）。
  final int appToken;

  /// 收养后 autoRealtime 清单页命名的冷 take 新文件。
  final int newFileId;

  /// status 1 之前已写出的清单请求数。
  final int requestsBefore;
}

/// 跑完 ① ② 共同的前半段，停在“device take 已收养、autoRealtime 页被扣住”。
Future<_NoAppTakeRace> _startProbeTimeoutRace() async {
  final logs = <String>[];
  final originalDebugPrint = debugPrint;
  debugPrint = (String? message, {int? wrapWidth}) {
    if (message != null) logs.add(message);
  };
  addTearDown(() => debugPrint = originalDebugPrint);

  final newFileId = _deviceFileIdAhead(seconds: 30);
  final ble = _NoProbeBle()..holdListReplies = true;
  final store = await _identityStore();
  final c = _controller(ble, store: store);

  // App start：探针请求写出但设备永不回答 → 40 ms 超时（null）。设备空闲
  // 未被证明，因此 `_AppTake` 为 null；`01` 仍然发出（:6550-6556）。
  ble.stageListPage(entries: const <int, int>{}, currentFileId: null);
  expect(
    await c.startRecord(),
    isTrue,
    reason: 'a timed-out probe must not block the user start',
  );
  expect(
    ble.probeRequests,
    greaterThanOrEqualTo(1),
    reason: 'the start probe was written and never answered',
  );
  expect(c.recording, isTrue, reason: '0x18/82 01 applied locally');

  // 先让 App-start 自己的 autoRealtime 清单结束（带 currentTransport 的空
  // 页不 kick），这样收养请求不会再等上一代 run。
  await _until(
    () => ble.listRequests == 1 && ble.pendingListRequests == 1,
    reason: "the App start's autoRealtime page is held",
  );
  ble.releaseNextListPage();
  await _until(
    () => c.deviceLibraryLoaded,
    reason: 'the empty App-start inventory settled',
  );

  final appTake = _onlyAppTake(store);
  expect(appTake.phase, TakePhase.starting);
  expect(appTake.fileId, isNull, reason: 'a file-less probe-timeout take');
  final appToken = appTake.token;

  // App stop。没有 `_AppTake` 时 stopRecord 不写 `stopping`（这是探测超时
  // 分支的判据，也是 ③ 的对照）。
  await c.stopRecord();
  expect(c.recording, isTrue, reason: 'status 0 has not arrived');
  expect(
    store.identityForToken(appToken)!.phase,
    TakePhase.starting,
    reason: 'no `stopping` row: the stop had no `_AppTake` to attribute',
  );

  // 2 s 内设备按键开始：`0x18/82 01` 不带 fileId。
  final requestsBefore = ble.listRequests;
  ble.stageListPage(
    entries: {newFileId: 3 * OfflineFileEntry.listUnitsPerFrame},
    currentFileId: newFileId,
    currentDuration: 15,
  );
  ble.emitStatus(1);
  await _until(
    () =>
        ble.listRequests == requestsBefore + 1 && ble.pendingListRequests == 1,
    reason: 'the adopted take requests its own autoRealtime inventory',
  );
  // 只有 B2 收养分支会用这个 reason（:8106-8108）；普通 status-1 路径的
  // reason 是 source（'0x18/0x82'）。这条日志证明走的是收养，而不是
  // 把帧当成 no-op 等 fallback。
  await _until(
    () => logs.any(
      (message) =>
          message.contains('arm auto stream (device_start_after_app_stop)'),
    ),
    reason:
        'the adoption path (not the generic status path) armed autoRealtime',
  );

  return _NoAppTakeRace(
    controller: c,
    ble: ble,
    store: store,
    logs: logs,
    appToken: appToken,
    newFileId: newFileId,
    requestsBefore: requestsBefore,
  );
}

// ── 00 写线 await 窗口的公共装配（④⑤⑥） ────────────────────────────────

class _AwaitWindowRace {
  _AwaitWindowRace({
    required this.controller,
    required this.ble,
    required this.store,
    required this.logs,
    required this.appToken,
    required this.newFileId,
    required this.stopFuture,
  });

  final RecorderController controller;
  final _NoProbeBle ble;
  final TakeIdentityStore store;
  final List<String> logs;

  /// 探测超时 start 的 positive App token（`_AppTake` 为 null）。
  final int appToken;

  /// 收养后 autoRealtime 清单页命名的冷 take 新文件。
  final int newFileId;

  /// 已发起但被 [ButtonBle.holdStopWrites] 扣在平台写上的 `stopRecord()`。
  final Future<void> stopFuture;
}

/// 跑完 ④⑤⑥ 共同的前半段：探测超时 App start → App 清单收尾 → 发起
/// `stopRecord()` 并停在 “00 已被扣住、尚未完成写” 的 await 窗口。
Future<_AwaitWindowRace> _startAwaitWindowRace() async {
  final logs = <String>[];
  final originalDebugPrint = debugPrint;
  debugPrint = (String? message, {int? wrapWidth}) {
    if (message != null) logs.add(message);
  };
  addTearDown(() => debugPrint = originalDebugPrint);

  final newFileId = _deviceFileIdAhead(seconds: 30);
  final ble = _NoProbeBle()
    ..holdListReplies = true
    ..holdStopWrites = true;
  final store = await _identityStore();
  final c = _controller(ble, store: store);

  // 探针永不回答 → 40 ms 超时，`_AppTake` 为 null；`01` 仍然发出。
  ble.stageListPage(entries: const <int, int>{}, currentFileId: null);
  expect(
    await c.startRecord(),
    isTrue,
    reason: 'a timed-out probe must not block the user start',
  );
  await _until(
    () => ble.listRequests == 1 && ble.pendingListRequests == 1,
    reason: "the App start's autoRealtime page is held",
  );
  ble.releaseNextListPage();
  await _until(
    () => c.deviceLibraryLoaded,
    reason: 'the empty App-start inventory settled',
  );

  final appToken = _onlyAppTake(store).token;
  expect(appToken, greaterThan(0), reason: 'an App take token');
  expect(c.recording, isTrue);
  expect(c.realtimeState.active, isFalse);

  final stopFuture = c.stopRecord();
  await _until(
    () => ble.heldStopWrites == 1,
    reason: 'the App stop 00 is on the platform wire and held',
  );
  return _AwaitWindowRace(
    controller: c,
    ble: ble,
    store: store,
    logs: logs,
    appToken: appToken,
    newFileId: newFileId,
    stopFuture: stopFuture,
  );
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
    // 只影响“暂停/断连后补拉离线文件”，不影响当前 take 的实时流。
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

/// 一个“未来的”设备 fileId（D3200 的 fileId 是整秒 RTC）。
///
/// 用未来值避免测试跨秒时 §2.3 的 `_fileIdFitsTakeStart` 把页判成开始前
/// 的文件；本文件只验证 take 归属/arm，不验证 RTC 下界。
int _deviceFileIdAhead({int seconds = 120}) {
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  return now + seconds + _idCounter++;
}

/// 私有的 take-identity journal（生产在容器内 Application Support）。
Future<TakeIdentityStore> _identityStore() async {
  final dir = await Directory.systemTemp.createTemp(
    'anker_stop_race_no_apptake_identity_',
  );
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

/// 唯一的非 terminal App take（探测超时 start 的 positive token）。
TakeIdentity _onlyAppTake(TakeIdentityStore store) {
  final takes = store.takes
      .where(
        (take) =>
            take.token > 0 && take.owner == TakeOwner.app && !take.isTerminal,
      )
      .toList();
  expect(takes, hasLength(1), reason: 'exactly one App take row');
  return takes.single;
}

/// 设备 take（negative token），必须恰好一条。
TakeIdentity _onlyDeviceTake(TakeIdentityStore store) {
  final takes = _deviceTakes(store);
  expect(takes, hasLength(1), reason: 'exactly one device take row');
  return takes.single;
}

/// Device takes in the journal.
List<TakeIdentity> _deviceTakes(TakeIdentityStore store) =>
    store.takes.where((take) => take.owner == TakeOwner.device).toList();

// ── fake BLE ─────────────────────────────────────────────────────────────

/// [ButtonBle] 的变体：启动探针（`device_info`）**永不回答**，让
/// `_probeDeviceRecording()` 以 40 ms 超时返回 null。
///
/// 只覆盖探针帧；1B/0E 清单（含 hold/release）、1A/10 ACK、写入记录全部
/// 复用共享的 [ButtonBle]。
class _NoProbeBle extends ButtonBle {
  int probeRequests = 0;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (isCommand(frame, RxCmd.deviceInfoType, RxCmd.deviceInfoId)) {
      if (!connectedFlag) throw StateError('未连接');
      probeRequests++;
      writes.add(List<int>.from(frame));
      return;
    }
    await super.writeCommand(frame);
  }
}
