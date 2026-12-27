// 设备按键 take：晚到清单页 / 旧文件单页不得顶掉当前 take；冷启动 arm 只能
// 被真正命中当前 take 的页消费。
//
// Frozen surface (real RecorderController + RealtimeBleStream; only the BLE
// link, the inventory pages and the clock are fake):
//
//   ① 冷启动（status 1 无 fileId）arm 后，无请求 1A/0E 单页命名一个比 take
//      开始早 180 s 的背景文件 → 不得 requestLiveStart；一次 kick 消费 arm 的
//      位置只有 `_requestLiveStart`，所以这次拒绝不得清掉 arm。
//   ② 随后一张请求在 arm 之后入队、trailer 命名当前文件的 autoRealtime 清单
//      → 仍必须 kick 并写 realtimeFlag=1。冷 take 还没有 `_takeBoundAtElapsed`，
//      `_fileListRunMayKick` 在这条路径上只认 arm，因此这张页 kick 本身就是
//      “arm 仍在”的行为证明。
//   ③ 无请求单页命名当前文件 → 冷启动仍必须能自救开流（不得把自救面堵死）。
//   ④ take B 已 live 后，无请求单页命名更旧的背景文件 → 不得 supersede B 的
//      live sink / journal。
//
// 回归（早先的晚到页用例）：status0 晚到页、请求入队后才绑定、live 后请求页
// 命名背景文件，都不得 kick；`run.pages` 仍可合并但不进入 fresh inventory。
//
// 验收（⑧⑨⑩）：App take A live → stop → 干净 status0 + 1A0A done（App
// take 终结）→ 设备按键 status1（无 fileId）→ 旧 1A/0E 单页 trailer=A。
// A 的 RTC 只比新 take 早约 2 s，仍在 5 s 设备时钟容差内，所以旧页必须由
// pre-start 账本拒绝，而不是 RTC 门；arm 只有 `_requestLiveStart` 会消费，
// 随后正确 autoRealtime 页能 kick 就是 arm 仍在的行为证明。⑧ 覆盖 ①/②，
// ⑨ 覆盖 ③（单页命名新文件仍能自救），⑩ 覆盖 ④（B live 后旧页不 supersede）。
//
// 补充（⑪⑫⑬）：
//   ⑪ App take A live → App stop 但 status0 丢失 → 设备 `0x18/82 01`（无
//      fileId）在 2 s fallback 前 adopt 新 take B；A 的旧 live sink 仍 active。
//      B 自己的 autoRealtime 页命名 A 时不得 kick、不得把 A 的 canonical
//      `.opus` 移进 `.quarantine`、也不得消费 B 的 cold arm；随后正确的新
//      文件页必须仍能 kick（arm 仍在的行为证明）。
//   ⑫ App start 的 probe 清单里已有旧 X（RTC 在 5 s 设备时钟容差内）→ A 短
//      录音 finalize → 设备 status1（无 fileId）冷启动。X 的 stale
//      autoRealtime 页必须被 carry 后的 pre-start 账本拒绝，而不是 RTC 门；
//      随后一个合法新文件页仍能 kick（账本没有堵死 cold take）。
//   ⑬ ⑫ 的同一秒 fileId 复用：A 停止后设备新 take 的 `1A06` 再次命名 A 的
//      文件 id。单页会因 pre-start 被拒，但 `1A06` 必须仍能自救开流，并按
//      “新 take 同 id 必须 fresh”把旧字节移进 `.quarantine`（不得删除）。
//   ⑭ ADV⑦：probe 超时（设备不回答 device_info，没有 `_AppTake`）的 App
//      start 之后，设备 `1A06` 命名 probe 清单里的 pre-start X。unproven
//      分支必须退休 App token，并用本 attempt 自己 mint 的 background sink
//      打开 X；设备随后只推一张无请求 1A/0E 单页命名 Y，Y 必须 kick（旧
//      实现不认 background sink，永远拒页）。X 自己的刷新页不得重开或
//      quarantine 它的 live 字节。⑭ 与 ⑪ 成对：⑪ 的旧 A sink 是正 App
//      token、`_takeToken` 已切到 B，必须仍被拒；⑭ 的 sink 是本 attempt
//      的负 background token 且 `_takeToken == null`，必须被接受。
//   ⑮ ADV④：设备 RTC 超前 Mac（X = now+2）的 probe 清单 X → App take
//      finalize → 冷 take 的 stale 页命名 X。carry 没有 Mac 起始秒上界，
//      X 必须由 pre-start 账本拒绝（RTC 门只做下界，会放行它），
//      liveStarts 仍为 1；随后同一超前窗口内的合法新文件仍能 1A06 自救。
//   ⑯/⑰/⑱ P / Y / carry 跨 attempt：probe 超时（设备不回答 device_info、
//      没有 `_AppTake`）的 App start，probe 清单里同时有 X=now-1 与
//      P=now+2（P 是已存在的 pre-start，设备 RTC 超前 Mac）。设备 `1A06`
//      命名 X → unproven 退休 App token，本 attempt 以 background token 打开
//      X。随后一张无请求 1A/0E 单页命名 P：P 在退休 take 的 carry 里，即使
//      X 的 background sink 仍 live 也必须被拒（⑯：starts=1、file=X）；
//      同场景一张命名 probe 之外新 Y 的单页仍必须 kick（⑰：starts=2、
//      file=Y）。`_attemptBackgroundSink` 每次 background mint 都继承同一
//      carry：Y 取 X..P 之间时，Y 自救后再发 P 仍不得开第三个 sink（⑱）。
//
// 不能离线断言的部分：
//   - 真机是否在按键开始后补发 1A06 / 主动推 1A/0E；1A/0E trailer 的
//     currentTransport 语义；真实 BLE 分页/重传时序；
//   - PCM → Typeless：`_pcmTap` 不可注入，FLUTTER_TEST 下不监听 17890；
//   - 设备 take 的菜单秒表/实时转写草稿（产品决策）。

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

/// 一个解码后的 Opus 切片固定 160 B；清单里每帧 20 个 list unit。
const int _frameBytes = 160;

late AppTestRoot _testRoot;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory settingsDir;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_late_page_');
    // 守卫：PcmTap 只在 FLUTTER_TEST 下跳过 17890。
    expect(
      Platform.environment['FLUTTER_TEST'],
      'true',
      reason: 'refusing to run without the 17890 bind guard',
    );
    // 不碰开发者真实的 app_settings.json（其它测试文件可能并行）。
    settingsDir = await Directory.systemTemp.createTemp(
      'anker_late_page_settings_',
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

  // ── ①② 冷启动 arm：旧背景单页不 kick，arm 留给正确的 autoRealtime 页 ──

  test('① 冷启动 arm 后，无请求单页命名 180 s 前背景文件：不 requestLiveStart、'
      'arm 保留；② 随后正确 autoRealtime 清单仍能 kick 且 realtimeFlag=1', () async {
    final idBackground = _deviceFileIdSecondsAgo(180);
    final idCurrent = _deviceFileIdNearNow();
    final ble = _LatePageBle()..holdListReplies = true;
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    // 冷启动：status 1（无 fileId）→ 设备 take + `_deviceColdKickArm` +
    // 它自己的 autoRealtime 清单请求。先让这张请求收到一张不带
    // currentTransport 的空清单：它不能 kick，也不消费 arm。
    ble.stageListPage(entries: const {}, currentFileId: null);
    ble.emitStatus(1);
    await _until(
      () =>
          c.recording && ble.listRequests == 1 && ble.pendingListRequests == 1,
      reason: 'cold start armed and its autoRealtime page is held',
    );
    ble.releaseNextListPage();
    await _until(
      () => c.deviceLibraryLoaded,
      reason: 'the empty autoRealtime inventory settled',
    );
    expect(ble.liveStarts, isEmpty);
    expect(c.realtimeState.active, isFalse);

    // ① 无请求 1A/0E 单页命名 180 s 前的背景文件：不得开流，也不得写
    // identity/duration；一次 kick 消费 arm 的位置只有 `_requestLiveStart`，
    // 这里没有走到，所以 arm 必须还在。
    ble.emitSinglePage(fileId: idBackground, frames: 5, duration: 45);
    await _until(
      () => c.files.any((entry) => entry.fileId == idBackground),
      reason: 'the unsolicited background page was processed',
    );
    await _quiet(const Duration(milliseconds: 80));
    expect(
      ble.liveStarts,
      isEmpty,
      reason: 'a file 180 s before the take must not start a live stream',
    );
    expect(
      ble.transportStarts,
      isEmpty,
      reason: 'not even a non-realtime 1A/07 may target the background file',
    );
    expect(c.realtimeState.active, isFalse);
    expect(
      File(_testRoot.exportPath(idBackground)).existsSync(),
      isFalse,
      reason: 'no local sink may be opened for the background file',
    );
    expect(
      store.identityForFile(idBackground),
      isNull,
      reason: 'a rejected page may not become identity evidence',
    );

    // ② 随后再走一次生产的 autoRealtime 请求（setting_enabled 路径，只写
    // 1B/0E，不改 take/arm）。这张页在 arm 之后入队且 trailer 命名当前文件：
    // 冷 take 的 `_takeBoundAtElapsed` 仍为 null，`_fileListRunMayKick` 只认
    // arm，所以能 kick 就证明 arm 没有被上一条单页消费。
    ble.stageListPage(
      entries: {idCurrent: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: idCurrent,
      currentDuration: 15,
    );
    c.setAutoRealtime(true);
    await _until(
      () => ble.listRequests == 2 && ble.pendingListRequests == 1,
      reason: 'the follow-up autoRealtime inventory is on the wire',
    );
    ble.releaseNextListPage();
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == idCurrent,
      reason: 'the correct autoRealtime page kicks the cold take',
    );

    final starts = ble.liveStarts;
    expect(starts, hasLength(1), reason: 'exactly one live start');
    expect(_startFileId(starts.single), idCurrent);
    expect(
      _startRealtimeFlag(starts.single),
      1,
      reason: 'the rescued take must request realtime slices',
    );
    expect(ble.transportStarts, hasLength(1));
    expect(c.recording, isTrue);
    expect(
      File(_testRoot.exportPath(idBackground)).existsSync(),
      isFalse,
      reason: 'the background file never obtains a sink',
    );

    final token = c.realtimeState.takeToken;
    expect(token, isNotNull);
    final identity = store.identityForToken(token!)!;
    expect(identity.owner, TakeOwner.device);
    expect(identity.phase, TakePhase.live);
    expect(identity.fileId, idCurrent);

    await _feed(c, ble, const [0, 1]);
    await _awaitExportBytes(idCurrent, 2 * _frameBytes);
    expect(File(_testRoot.exportPath(idCurrent)).lengthSync(), 2 * _frameBytes);
    expect(ble.deleteFrames, isEmpty);
  });

  // ── ③ 无请求单页指向当前文件：仍能自救开流 ───────────────────────────

  test('③ 无请求单页指向当前文件：冷启动仍能自救开流', () async {
    final id = _deviceFileIdNearNow();
    final ble = _LatePageBle();
    // 冷启动的 autoRealtime 页不带 currentTransport，因此不会 kick；take 保持
    // “已开始、未 live”，单页自救是唯一入口。
    ble.stageListPage(entries: const {}, currentFileId: null);
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    ble.emitStatus(1);
    await _until(
      () => ble.listRequests >= 1,
      reason: 'status 1 arms the cold-start inventory fallback',
    );
    await _until(
      () => c.deviceLibraryLoaded,
      reason: 'the empty autoRealtime inventory settled',
    );
    expect(c.recording, isTrue);
    expect(
      ble.liveStarts,
      isEmpty,
      reason: 'the page carries no current transport, so it cannot kick',
    );
    expect(c.realtimeState.active, isFalse);

    // 无请求单页：没有 run，没有 live，没有 guard；它指向设备当前文件。
    ble.emitSinglePage(fileId: id, frames: 3, duration: 15);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'the single page rescues the cold take',
    );

    final starts = ble.liveStarts;
    expect(starts, hasLength(1), reason: 'exactly one 1A/07 start');
    expect(_startFileId(starts.single), id);
    expect(
      _startRealtimeFlag(starts.single),
      1,
      reason: 'the rescued take must request realtime slices',
    );
    expect(ble.transportStarts, hasLength(1));

    final token = c.realtimeState.takeToken;
    expect(token, isNotNull);
    final identity = store.identityForToken(token!)!;
    expect(identity.owner, TakeOwner.device);
    expect(identity.phase, TakePhase.live);
    expect(identity.fileId, id);

    await _feed(c, ble, const [0, 1]);
    await _awaitExportBytes(id, 2 * _frameBytes);
    expect(File(_testRoot.exportPath(id)).lengthSync(), 2 * _frameBytes);
  });

  // ── ④ B 已 live 时旧单页不得 supersede ────────────────────────────────

  test('④ 设备 take 已 live：无请求单页指向更旧文件不得 supersede', () async {
    final idB = _deviceFileIdSecondsAgo(30);
    // A 是 take B 开始之前的文件（背景文件），不是新的 current transport。
    final idOld = _deviceFileIdSecondsAgo(180);
    final ble = _LatePageBle();
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    ble.emitRecordStatus(idB);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == idB,
      reason: 'device take B live',
    );
    await _feed(c, ble, const [0, 1]);
    expect(ble.liveStarts, hasLength(1));
    final tokenB = c.realtimeState.takeToken;
    expect(tokenB, isNotNull);

    // 无请求单页：没有 activity run，也没有删除确认。
    ble.emitSinglePage(fileId: idOld, frames: 5, duration: 45);
    await _until(
      () => c.files.any((entry) => entry.fileId == idOld),
      reason: 'the unsolicited stale page was processed',
    );
    await _quiet(const Duration(milliseconds: 80));

    expect(
      ble.liveStarts,
      hasLength(1),
      reason: 'a single page naming an older file must not start a new stream',
    );
    expect(ble.transportStarts, hasLength(1));
    expect(_startFileId(ble.liveStarts.single), idB);
    expect(c.realtimeState.active, isTrue);
    expect(c.realtimeState.fileId, idB);
    expect(c.realtimeState.takeToken, tokenB);
    expect(
      c.realtimeState.bytesReceived,
      2 * _frameBytes,
      reason: 'the old page must not reset or replace B slice accounting',
    );
    expect(
      File(_testRoot.exportPath(idOld)).existsSync(),
      isFalse,
      reason: 'no sink may be opened for the stale file',
    );
    expect(
      store.identityForFile(idOld),
      isNull,
      reason: 'a stale page may not become identity evidence',
    );

    // 后续切片仍写入 B，证明 sink 没有被单页切走。
    ble.emitSlice(2);
    await _until(
      () => c.realtimeState.bytesReceived == 3 * _frameBytes,
      reason: 'post-page slice is appended to B',
    );
    await _awaitExportBytes(idB, 3 * _frameBytes);
    expect(File(_testRoot.exportPath(idB)).lengthSync(), 3 * _frameBytes);

    final after = store.identityForToken(tokenB!)!;
    expect(after.phase, TakePhase.live);
    expect(after.fileId, idB);
    expect(
      after.transportDurationMs,
      isNull,
      reason: 'the stale page duration 45 must not enter B identity',
    );
  });

  // ── 回归：status0 晚到页不得顶掉已经 live 的 B ────────────────────────

  test('⑤ 回归：A 的 status0 页在 B 已 1A06 且 live 后晚到，不 kick A、B 不被 '
      'supersede', () async {
    final idA = _deviceFileIdSecondsAgo(120);
    final idB = _deviceFileIdSecondsAgo(30);
    final ble = _LatePageBle()..holdListReplies = true;
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    // take A：设备 1A06 路径，正常 live。
    ble.emitRecordStatus(idA);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == idA,
      reason: 'take A live',
    );
    await _feed(c, ble, const [0, 1]);
    final tokenA = c.realtimeState.takeToken;
    expect(tokenA, isNotNull);

    // 先扣住一个 refresh run，让 status0 的非合并请求排在它后面。这样
    // status0 的 `_FileListRun` 会在 B mint/live 之后才真正创建——正是
    // 旧实现里“代次看起来都属于新 take”的晚到页窗口。
    ble.stageListPage(
      entries: {idA: 2 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: idA,
      currentDuration: 3,
    );
    unawaited(c.refreshDeviceFiles());
    await _until(
      () => ble.listRequests == 1 && ble.pendingListRequests == 1,
      reason: 'the pre-status0 refresh page is held',
    );

    // status0 的清单页在请求入队时被扣住；页里命名 A（上一 take 的文件）。
    ble.stageListPage(
      entries: {idA: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: idA,
      currentDuration: 5,
    );
    ble.emitStatus(0, durationSec: 5);
    await _until(() => !c.recording, reason: 'status 0 ends take A');
    await _quiet(const Duration(milliseconds: 20));

    // take B：设备 1A06，新 token + 新 live sink。
    ble.emitRecordStatus(idB);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == idB,
      reason: 'take B live after its 1A06',
    );
    final tokenB = c.realtimeState.takeToken;
    expect(tokenB, isNotNull);
    expect(tokenB, isNot(tokenA), reason: 'B must mint its own device token');
    await _feed(c, ble, const [0, 1, 2]);
    expect(ble.liveStarts, hasLength(2));

    // 释放旧 refresh 页；status0 的 run 现在才创建并发出请求。
    ble.releaseNextListPage();
    await _until(
      () => ble.listRequests == 2 && ble.pendingListRequests == 1,
      reason: 'the status0 run is created only after B is already live',
    );

    // A 的 status0 页现在才回来：run 的执行时刻在 B live 之后，但它的
    // requestedToken/请求时刻仍属于 A 的代次。清空清单再等它合并，确保
    // 断言看到的是这张页被处理后的完成态，而不是 release 之前的旧状态。
    c.files = const [];
    ble.releaseNextListPage();
    await _until(
      () => c.files.any((entry) => entry.fileId == idA),
      reason: 'the held status0 page is delivered and its run finished',
    );
    await _quiet(const Duration(milliseconds: 40));

    expect(
      ble.liveStarts,
      hasLength(2),
      reason: 'a late status0 page must not start a third stream (A again)',
    );
    expect(ble.liveStarts.map(_startFileId).toList(), [
      idA,
      idB,
    ], reason: 'the two starts belong to A then B; the late page adds none');
    expect(c.realtimeState.active, isTrue);
    expect(c.realtimeState.fileId, idB);
    expect(c.realtimeState.takeToken, tokenB);
    expect(
      c.realtimeState.bytesReceived,
      3 * _frameBytes,
      reason: 'B kept its own slice accounting; A did not write into it',
    );
    expect(c.recording, isTrue);

    final afterB = store.identityForToken(tokenB!)!;
    expect(afterB.owner, TakeOwner.device);
    expect(afterB.phase, TakePhase.live);
    expect(afterB.fileId, idB);
    expect(
      afterB.transportDurationMs,
      isNull,
      reason: 'the late A page may not inject A duration 5 into take B',
    );
    expect(afterB.liveObserved, isTrue);

    // A 的旧导出没有被第三次 kick 覆盖/续写；也没有新 sink 为 A 打开。
    expect(
      File(_testRoot.exportPath(idA)).lengthSync(),
      2 * _frameBytes,
      reason: 'A bytes stay exactly at its own 2 slices',
    );
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  // ── 回归：请求入队后才绑定，不得用旧 trailer kick ────────────────────

  test('⑥ 回归：run 在请求入队后、执行前有 take 绑定：不会用旧 trailer kick', () async {
    // 一个“可归属新 take”的文件 id（不是 take 开始前的背景文件），这样
    // 旧的“只按执行时刻判断”实现会真的 kick 它；新实现必须靠请求时刻拦下。
    final idInPage = _deviceFileIdNearNow(offsetSeconds: 2);
    final idAnnounced = _deviceFileIdNearNow();
    final ble = _LatePageBle()..holdListReplies = true;
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    // run1：App start 之前入队的 refresh，页被扣住，让后面的 autoRealtime
    // 请求排在它后面（`_beginFileListRun` 在 await 之前就记下 requestedAt）。
    ble.stageListPage(
      entries: {idInPage: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: idInPage,
      currentDuration: 30,
    );
    unawaited(c.refreshDeviceFiles());
    await _until(
      () => ble.listRequests == 1 && ble.pendingListRequests == 1,
      reason: 'the pre-take refresh page is held',
    );

    // App start：probe 空闲 → 01 → 记录 starting identity；它的
    // autoRealtime 请求排在 held run1 后面，仍在 take 绑定之前入队。
    ble.stageListPage(
      entries: {idInPage: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: idInPage,
      currentDuration: 60,
    );
    expect(await c.startRecord(), isTrue, reason: 'App start accepted');
    await _until(() => c.recording, reason: 'App start applied locally');
    // 让 unawaited 的 `_maybeStartAutoRealtime` 跑到 `_beginFileListRun`，
    // 捕获 requestedAt；此时 run1 仍 held，所以 run 还没有创建。
    await _quiet(const Duration(milliseconds: 50));

    // 绑定发生在请求入队之后、run 创建之前；此时实时流尚未 live。
    c.handleRecordAnnouncementForTesting(idAnnounced);
    expect(
      c.realtimeState.active,
      isFalse,
      reason: 'announcement only binds; it must not open a live stream',
    );
    final appToken = store.takes
        .firstWhere(
          (take) => take.owner == TakeOwner.app && !take.isTerminal,
          orElse: () => throw StateError('no non-terminal App take'),
        )
        .token;
    final beforePage = store.identityForToken(appToken)!;
    expect(beforePage.phase, TakePhase.starting);
    expect(beforePage.fileId, isNull);

    // 释放 run1 的页：它属于 start 之前的代次，必须被拒绝；随后 run2 才
    // 真正创建并发出请求。
    ble.releaseNextListPage();
    await _until(
      () => ble.listRequests == 2 && ble.pendingListRequests == 1,
      reason: 'the autoRealtime request is written after run1 finishes',
    );
    // 清空现有清单，确保后面的断言证明是 run2 的页被合并，而不是 run1。
    c.files = const [];
    ble.releaseNextListPage();
    await _until(
      () => c.files.any((entry) => entry.fileId == idInPage),
      reason: 'run2 page is merged into the inventory',
    );
    await _quiet(const Duration(milliseconds: 120));

    expect(
      ble.liveStarts,
      isEmpty,
      reason:
          'the autoRealtime request was enqueued before the take was bound; '
          'its old trailer must not kick $idInPage even though the run itself '
          'was created after the binding',
    );
    expect(c.realtimeState.active, isFalse);
    expect(
      File(_testRoot.exportPath(idInPage)).existsSync(),
      isFalse,
      reason: 'no local sink may be opened for the stale page',
    );
    expect(c.recording, isTrue, reason: 'the App take itself is still open');

    final afterPage = store.identityForToken(appToken)!;
    expect(afterPage.phase, TakePhase.starting);
    expect(
      afterPage.fileId,
      isNull,
      reason: 'a page from before the binding must not write identity',
    );
    expect(afterPage.transportDurationMs, isNull);
  });

  // ── 回归：live 后请求的清单页也不得 kick 背景旧文件 ──────────────────

  test('⑦ 回归：设备 take 已 live：请求的清单页命名背景旧文件也不得 kick', () async {
    // `_isBackgroundTakeFile` 原本只保护 `_appTake`；设备 take 没有
    // `_AppTake`，所以要求把“已 live 时只允许 kick 当前绑定文件”的
    // 保护推广到 device take。这里用一张 live 之后发起、trailer 命名背景
    // 文件的 refresh 页验证：page-fit 与 kick 门都必须拒绝它。
    final idB = _deviceFileIdSecondsAgo(30);
    final idBackground = _deviceFileIdSecondsAgo(180);
    final ble = _LatePageBle()..holdListReplies = true;
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    ble.emitRecordStatus(idB);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == idB,
      reason: 'device take B live',
    );
    await _feed(c, ble, const [0, 1]);
    final tokenB = c.realtimeState.takeToken;
    expect(tokenB, isNotNull);
    expect(ble.liveStarts, hasLength(1));

    ble.stageListPage(
      entries: {idBackground: 5 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: idBackground,
      currentDuration: 45,
    );
    unawaited(c.refreshDeviceFiles());
    await _until(
      () => ble.listRequests == 1 && ble.pendingListRequests == 1,
      reason: 'the post-live refresh page is held',
    );
    c.files = const [];
    ble.releaseNextListPage();
    await _until(
      () => c.files.any((entry) => entry.fileId == idBackground),
      reason: 'the stale page is still merged into the inventory',
    );
    await _quiet(const Duration(milliseconds: 120));

    expect(
      ble.liveStarts,
      hasLength(1),
      reason:
          'a requested page naming a background file must not start another '
          'stream while the device take is live',
    );
    expect(_startFileId(ble.liveStarts.single), idB);
    expect(c.realtimeState.active, isTrue);
    expect(c.realtimeState.fileId, idB);
    expect(c.realtimeState.takeToken, tokenB);
    expect(c.realtimeState.bytesReceived, 2 * _frameBytes);
    expect(
      File(_testRoot.exportPath(idBackground)).existsSync(),
      isFalse,
      reason: 'no local sink for the background file',
    );

    // 后续切片仍写入 B，证明 live sink 没有被旧页切走。
    ble.emitSlice(2);
    await _until(
      () => c.realtimeState.bytesReceived == 3 * _frameBytes,
      reason: 'post-page slice is appended to B',
    );
    await _awaitExportBytes(idB, 3 * _frameBytes);

    final after = store.identityForToken(tokenB!)!;
    expect(after.phase, TakePhase.live);
    expect(after.fileId, idB);
    expect(
      after.transportDurationMs,
      isNull,
      reason: 'the stale page may not inject the background duration 45',
    );
  });

  // ── ①/②：App take A 干净停止后，旧单页不 kick、arm 保留 ───────────

  test('⑧ ①/②：App take A 停止后，设备按键冷启动的旧单页 trailer=A'
      '（RTC 仅早约 2 s）不 requestLiveStart、arm 保留；正确 autoRealtime '
      '页仍 kick 且 realtimeFlag=1', () async {
    final ble = _LatePageBle()..holdListReplies = true;
    final store = await _identityStore();
    final c = _controller(ble, store: store, autoDelete: false);
    final p = await _runP1Prelude(ble, c, store);

    // ① 无请求 1A/0E 单页 naming A。A 的 id 在 `_runP1Prelude` 里已断言
    // 落在 5 s 设备时钟容差内：若这里被拒，只能是 pre-start 账本。
    ble.emitSinglePage(fileId: p.idA, frames: 5, duration: 45);
    await _until(
      () => c.files.any((entry) => entry.fileId == p.idA),
      reason: 'the unsolicited old page was processed',
    );
    await _quiet(const Duration(milliseconds: 120));

    expect(
      ble.liveStarts,
      hasLength(1),
      reason: 'the just-stopped App file must not start a new live stream',
    );
    expect(_startFileId(ble.liveStarts.single), p.idA);
    expect(
      ble.transportStarts,
      hasLength(1),
      reason: 'not even a non-realtime 1A/07 may target the old file',
    );
    expect(c.realtimeState.active, isFalse);
    expect(
      File(_testRoot.exportPath(p.idA)).lengthSync(),
      2 * _frameBytes,
      reason: "the old App take's local copy is neither reopened nor reset",
    );
    final coldAfterPage = store.identityForToken(p.deviceTake.token)!;
    expect(
      coldAfterPage.fileId,
      isNull,
      reason: 'a rejected page may not bind the cold device token',
    );
    expect(coldAfterPage.phase, TakePhase.starting);
    final stoppedRow = store.identityForFile(p.idA)!;
    expect(
      stoppedRow.token,
      p.appToken,
      reason: 'A still belongs to the stopped App take, not the device take',
    );
    expect(stoppedRow.phase, TakePhase.finalized);
    expect(c.recording, isTrue);
    expect(ble.deleteFrames, isEmpty);

    // ② 随后正确的 autoRealtime 页命名新文件。一次 kick 消费 arm 的位置
    // 只有 `_requestLiveStart`；旧页没有走到，所以这张页必须能 kick。
    final idNew = _deviceFileIdNearNow();
    expect(idNew, greaterThan(p.idA), reason: 'the new take file is newer');
    ble.stageListPage(
      entries: {idNew: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: idNew,
      currentDuration: 15,
    );
    c.setAutoRealtime(true);
    await _until(
      () => ble.pendingListRequests == 1,
      reason: 'the correct autoRealtime page is on the wire',
    );
    ble.releaseNextListPage();
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == idNew,
      reason: 'the correct autoRealtime page kicks the cold take',
    );

    final starts = ble.liveStarts;
    expect(starts, hasLength(2), reason: 'exactly one new live start');
    expect(_startFileId(starts.last), idNew);
    expect(
      _startRealtimeFlag(starts.last),
      1,
      reason: 'the rescued take must request realtime slices',
    );
    expect(ble.transportStarts, hasLength(2));
    expect(c.recording, isTrue);
    expect(
      c.realtimeState.takeToken,
      p.deviceTake.token,
      reason: 'the page must start the device token that was armed',
    );

    final identity = store.identityForToken(p.deviceTake.token)!;
    expect(identity.owner, TakeOwner.device);
    expect(identity.phase, TakePhase.live);
    expect(identity.fileId, idNew);
    expect(
      File(_testRoot.exportPath(p.idA)).lengthSync(),
      2 * _frameBytes,
      reason: 'the stopped App file never obtains a new sink',
    );

    await _feed(c, ble, const [2]);
    await _awaitExportBytes(idNew, _frameBytes);
    expect(File(_testRoot.exportPath(idNew)).lengthSync(), _frameBytes);
  });

  // ── ③：同一 App-stop 冷启动链路，单页命名新文件仍能自救 ───────────

  test('⑨ ③：App take A 停止后的冷启动链路，无请求单页命名当前新文件'
      '仍能自救开流', () async {
    final ble = _LatePageBle()..holdListReplies = true;
    final store = await _identityStore();
    final c = _controller(ble, store: store, autoDelete: false);
    final p = await _runP1Prelude(ble, c, store);

    final idNew = _deviceFileIdNearNow();
    expect(idNew, greaterThan(p.idA), reason: 'the new take file is newer');
    ble.emitSinglePage(fileId: idNew, frames: 3, duration: 15);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == idNew,
      reason: 'the single page rescues the cold take after the App stop',
    );

    final starts = ble.liveStarts;
    expect(starts, hasLength(2), reason: 'exactly one rescue 1A/07');
    expect(_startFileId(starts.last), idNew);
    expect(
      _startRealtimeFlag(starts.last),
      1,
      reason: 'the rescued take must request realtime slices',
    );
    expect(ble.transportStarts, hasLength(2));
    expect(c.realtimeState.takeToken, p.deviceTake.token);

    final identity = store.identityForToken(p.deviceTake.token)!;
    expect(identity.owner, TakeOwner.device);
    expect(identity.phase, TakePhase.live);
    expect(identity.fileId, idNew);
    expect(
      File(_testRoot.exportPath(p.idA)).lengthSync(),
      2 * _frameBytes,
      reason: 'the stopped App file keeps its own bytes',
    );

    await _feed(c, ble, const [2]);
    await _awaitExportBytes(idNew, _frameBytes);
    expect(File(_testRoot.exportPath(idNew)).lengthSync(), _frameBytes);
  });

  // ── ④：设备 take B 已 live 后，旧单页 trailer=A 不得 supersede ────

  test('⑩ ④：设备 take B 已 live 后，旧单页 trailer=A 不得 supersede', () async {
    final ble = _LatePageBle()..holdListReplies = true;
    final store = await _identityStore();
    final c = _controller(ble, store: store, autoDelete: false);
    final p = await _runP1Prelude(ble, c, store);

    // B 走自己的 1A06 live；它与 A 是同一 App-stop 之后的新 take。
    final idB = _deviceFileIdNearNow();
    expect(idB, greaterThan(p.idA), reason: 'B owns a newer file than A');
    ble.emitRecordStatus(idB);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == idB,
      reason: 'device take B live',
    );
    await _feed(c, ble, const [0, 1]);
    final tokenB = c.realtimeState.takeToken;
    expect(tokenB, isNotNull);
    expect(tokenB, p.deviceTake.token);
    expect(ble.liveStarts, hasLength(2));

    // 无请求 1A/0E 单页 naming A（上一 App take 的文件）：不得切走 B。
    ble.emitSinglePage(fileId: p.idA, frames: 5, duration: 45);
    await _until(
      () => c.files.any((entry) => entry.fileId == p.idA),
      reason: 'the unsolicited old page was processed',
    );
    await _quiet(const Duration(milliseconds: 120));

    expect(
      ble.liveStarts,
      hasLength(2),
      reason: 'a single page naming A must not start a third stream',
    );
    expect(_startFileId(ble.liveStarts.last), idB);
    expect(ble.transportStarts, hasLength(2));
    expect(c.realtimeState.active, isTrue);
    expect(c.realtimeState.fileId, idB);
    expect(c.realtimeState.takeToken, tokenB);
    expect(
      c.realtimeState.bytesReceived,
      2 * _frameBytes,
      reason: 'the old page must not reset or replace B slice accounting',
    );
    expect(
      File(_testRoot.exportPath(p.idA)).lengthSync(),
      2 * _frameBytes,
      reason: 'A keeps the App take bytes; no new sink for the old page',
    );
    expect(store.identityForFile(p.idA)!.token, p.appToken);

    // 后续切片仍写入 B，证明 sink 没有被单页切走。
    ble.emitSlice(2);
    await _until(
      () => c.realtimeState.bytesReceived == 3 * _frameBytes,
      reason: 'post-page slice is appended to B',
    );
    await _awaitExportBytes(idB, 3 * _frameBytes);

    final after = store.identityForToken(tokenB!)!;
    expect(after.phase, TakePhase.live);
    expect(after.fileId, idB);
    expect(
      after.transportDurationMs,
      isNull,
      reason: 'the old page duration 45 must not enter B identity',
    );
  });

  // ── ①/②：status0 丢失后 adopt B，旧 sink 仍 active ─────────────

  test('⑪ ①/②：App take A 的 status0 丢失、设备 status1 adopt B 后，'
      '命名 A 的 autoRealtime 页不 kick、不 quarantine 旧导出、不消费 arm；'
      '随后正确新文件页仍 kick', () async {
    final ble = _LatePageBle()..holdListReplies = true;
    final store = await _identityStore();
    final c = _controller(ble, store: store);
    final p = await _runLostStatus0Prelude(ble, c, store);

    // A 的 live sink 从未结束：它仍以 A 的 App token 发布，B 只是新的 take。
    expect(c.realtimeState.active, isTrue);
    expect(c.realtimeState.fileId, p.idA);
    expect(c.realtimeState.takeToken, p.appToken);
    expect(c.realtimeState.bytesReceived, 2 * _frameBytes);
    final quarantineBefore = _quarantineNames();

    // ① B 的 autoRealtime 页命名 A：旧 sink 的 active 不能被当成 live
    // fast-path；账本里 A 是新 take 的 pre-start，必须拒绝。
    ble.releaseNextListPage();
    await _until(
      () => c.files.any((entry) => entry.fileId == p.idA),
      reason: 'the adopted take\'s inventory page naming A was processed',
    );
    await _quiet(const Duration(milliseconds: 100));

    expect(
      ble.liveStarts,
      hasLength(1),
      reason: 'the just-stopped App file must not start a second live stream',
    );
    expect(_startFileId(ble.liveStarts.single), p.idA);
    expect(
      ble.transportStarts,
      hasLength(1),
      reason: 'not even a non-realtime 1A/07 may target the old file',
    );
    expect(c.realtimeState.active, isTrue);
    expect(
      c.realtimeState.fileId,
      p.idA,
      reason: 'the old sink must not be replaced by a page naming its own file',
    );
    expect(
      c.realtimeState.takeToken,
      p.appToken,
      reason: 'the lingering sink still belongs to the stopped App take',
    );
    expect(
      c.realtimeState.bytesReceived,
      2 * _frameBytes,
      reason: 'a rejected page may not reset the old sink accounting',
    );
    expect(
      File(_testRoot.exportPath(p.idA)).lengthSync(),
      2 * _frameBytes,
      reason: 'A keeps its own bytes; no fresh open / quarantine',
    );
    expect(
      _quarantineNames(),
      quarantineBefore,
      reason: 'a rejected page must not quarantine the old export',
    );
    expect(
      c.realtimeState.quarantinedPath,
      isNull,
      reason: 'the old sink never quarantined its own canonical file',
    );
    expect(store.identityForToken(p.appToken)!.phase, TakePhase.superseded);
    expect(
      store.identityForToken(p.deviceTake.token)!.fileId,
      p.idA,
      reason: 'the adoption journal names the file the App stop ended on',
    );
    expect(c.recording, isTrue);
    expect(ble.deleteFrames, isEmpty);

    // ② 随后正确的新文件页：cold arm 只有 `_requestLiveStart` 会消费，上一条
    // 旧页没有走到，所以这张页必须 kick 并请求 realtimeFlag=1。
    final idC = _nextFreeDeviceFileId(p.idA);
    expect(idC, greaterThan(p.idA), reason: 'the new file is newer than A');
    ble.stageListPage(
      entries: {idC: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: idC,
      currentDuration: 15,
    );
    c.setAutoRealtime(true);
    await _until(
      () => ble.pendingListRequests == 1,
      reason: 'the correct autoRealtime page is on the wire',
    );
    ble.releaseNextListPage();
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == idC,
      reason: 'the correct autoRealtime page kicks the adopted take',
    );

    expect(ble.liveStarts, hasLength(2), reason: 'exactly one new live start');
    expect(_startFileId(ble.liveStarts.last), idC);
    expect(
      _startRealtimeFlag(ble.liveStarts.last),
      1,
      reason: 'the rescued take must request realtime slices',
    );
    expect(ble.transportStarts, hasLength(2));
    expect(c.realtimeState.takeToken, p.deviceTake.token);
    expect(
      File(_testRoot.exportPath(p.idA)).lengthSync(),
      2 * _frameBytes,
      reason: 'switching to C never touches A\'s canonical export',
    );
    expect(
      _quarantineNames(),
      quarantineBefore,
      reason: 'C has no prior export, so nothing is quarantined',
    );

    await _feed(c, ble, const [2]);
    await _awaitExportBytes(idC, _frameBytes);
    expect(File(_testRoot.exportPath(idC)).lengthSync(), _frameBytes);

    // The journal keeps a take's first file binding: B was journaled with A at
    // the adoption, so switching to C keeps `fileId == A` and marks the take
    // unproven (a second binding means the take/file boundary is not provable).
    // Delete ownership is never created here; the stream state names C.
    final afterB = store.identityForToken(p.deviceTake.token)!;
    expect(afterB.owner, TakeOwner.device);
    expect(afterB.phase, TakePhase.live);
    expect(afterB.fileId, p.idA);
    expect(
      afterB.identityUnproven,
      isTrue,
      reason: 'a second file binding under one device token is not provable',
    );
    expect(afterB.liveObserved, isTrue);
  });

  // ── ③：App-start 清单里的旧 X 跨 finalize 仍是 pre-start ───────

  test('⑫ ③：App start 清单含旧 X → A 短录音 finalize → 设备 status1 '
      '冷启动；X 的 stale 页（RTC 5 s 内）被 preStart 拒绝，新文件页仍能 kick',
      () async {
    // X 取墙钟前的最近空闲秒，A 取 X 之后一个空闲秒（可能略超前于 Mac
    // 时钟）：两者都满足 RTC 门的下界（takeStart - 5 s），后续拒绝只能来自
    // pre-start 账本。
    final ids = _preStartIdPairNearNow();
    final ble = _LatePageBle()..holdListReplies = true;
    final store = await _identityStore();
    final c = _controller(ble, store: store, autoDelete: false);
    final p = await _runPreStartLedgerPrelude(
      ble,
      c,
      store,
      x: ids.x,
      idA: ids.idA,
      statusPageEntries: {ids.x: 5 * OfflineFileEntry.listUnitsPerFrame},
      statusPageCurrentFileId: ids.x,
      statusPageDuration: 45,
    );
    expect(p.x, ids.x);
    expect(p.idA, ids.idA);

    // X 页面已扣住。它的 id 只比 App take 早一个墙钟秒（helper 已断言仍
    // 在 5 s 容差内），所以若这里被拒，只能是 App-start 清单 + carry 后的
    // 账本。
    ble.releaseNextListPage();
    await _until(
      () => c.files.any((entry) => entry.fileId == p.x),
      reason: 'the stale page naming X was merged into the inventory',
    );
    await _quiet(const Duration(milliseconds: 100));

    expect(
      ble.liveStarts,
      hasLength(1),
      reason: 'X existed before the App start; it must not start a new stream',
    );
    expect(_startFileId(ble.liveStarts.single), p.idA);
    expect(
      ble.transportStarts,
      hasLength(1),
      reason: 'not even a non-realtime 1A/07 may target X',
    );
    expect(c.realtimeState.active, isFalse);
    expect(c.realtimeState.fileId, isNot(p.x));
    expect(
      File(_testRoot.exportPath(p.x)).existsSync(),
      isFalse,
      reason: 'no local sink may be opened for the pre-start file',
    );
    expect(
      store.identityForFile(p.x),
      isNull,
      reason: 'a rejected page may not become identity evidence',
    );
    expect(
      store.wasPreStartId(p.x),
      isTrue,
      reason: 'X came from the App-start probe inventory',
    );
    expect(
      store.identityForToken(p.deviceTake.token)!.fileId,
      isNull,
      reason: 'the rejected page may not bind the cold device token',
    );
    expect(c.recording, isTrue);
    expect(ble.deleteFrames, isEmpty);

    // 正控：账本没有堵死 cold take——另一个合法新文件页仍必须 kick。
    final idC = _nextFreeDeviceFileId(p.idA > p.x ? p.idA : p.x);
    expect(idC, isNot(p.x));
    expect(idC, isNot(p.idA));
    ble.stageListPage(
      entries: {idC: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: idC,
      currentDuration: 15,
    );
    c.setAutoRealtime(true);
    await _until(
      () => ble.pendingListRequests == 1,
      reason: 'the control autoRealtime page is on the wire',
    );
    ble.releaseNextListPage();
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == idC,
      reason: 'a legitimate new file still kicks after the pre-start rejection',
    );

    expect(ble.liveStarts, hasLength(2));
    expect(_startFileId(ble.liveStarts.last), idC);
    expect(_startRealtimeFlag(ble.liveStarts.last), 1);
    expect(ble.transportStarts, hasLength(2));
    expect(c.realtimeState.takeToken, p.deviceTake.token);
    expect(
      File(_testRoot.exportPath(p.x)).existsSync(),
      isFalse,
      reason: 'the control kick never opens X',
    );

    await _feed(c, ble, const [0]);
    await _awaitExportBytes(idC, _frameBytes);
    expect(File(_testRoot.exportPath(idC)).lengthSync(), _frameBytes);

    final afterB = store.identityForToken(p.deviceTake.token)!;
    expect(afterB.owner, TakeOwner.device);
    expect(afterB.phase, TakePhase.live);
    expect(afterB.fileId, idC);

    final stoppedRow = store.identityForFile(p.idA)!;
    expect(
      stoppedRow.token,
      p.appToken,
      reason: 'A stays the finalized App take; the control file is C',
    );
    expect(stoppedRow.phase, TakePhase.finalized);
  });

  // ── ④：同一秒/fileId 的新 take 仍能 1A06 自救 ─────────────────

  test('⑬ ④：A 停止后设备 1A06 复用同一 fileId：单页被 preStart 拒，'
      '但 1A06 仍能自救开流且按新 take fresh quarantine 旧导出', () async {
    final ids = _preStartIdPairNearNow();
    final ble = _LatePageBle()..holdListReplies = true;
    final store = await _identityStore();
    final c = _controller(ble, store: store, autoDelete: false);
    final pre = await _runPreStartLedgerPrelude(
      ble,
      c,
      store,
      x: ids.x,
      idA: ids.idA,
      statusPageEntries: const <int, int>{},
      statusPageCurrentFileId: null,
      statusPageDuration: null,
    );
    expect(pre.x, ids.x);
    expect(pre.idA, ids.idA);

    // 先消费 status1 自己的 autoRealtime 空页，让请求代次结束；之后的无请求
    // 1A/0E 单页才会被当作 generation-less 页处理。
    ble.releaseNextListPage();
    await _quiet(const Duration(milliseconds: 100));

    // 单页命名 A 的 fileId（同一秒复用）。它在新 take 的 pre-start 里（A 是
    // stop 命名的文件），所以必须拒绝；idA > X 且 helper 已断言 X 在 5 s
    // 容差内，RTC 门同样会接受它，拒绝只能来自 pre-start 账本。
    final quarantineBefore = _quarantineFilesFor(pre.idA);
    final beforePaths = quarantineBefore.map((file) => file.path).toSet();
    ble.emitSinglePage(fileId: pre.idA, frames: 5, duration: 45);
    await _until(
      () => c.files.any((entry) => entry.fileId == pre.idA),
      reason: 'the unsolicited same-id page was processed',
    );
    await _quiet(const Duration(milliseconds: 100));

    expect(
      ble.liveStarts,
      hasLength(1),
      reason: 'the same id is pre-start for the new take; the page must not kick',
    );
    expect(c.realtimeState.active, isFalse);
    expect(
      store.identityForToken(pre.deviceTake.token)!.fileId,
      isNull,
      reason: 'the rejected single page may not bind the cold device token',
    );
    expect(
      File(_testRoot.exportPath(pre.idA)).lengthSync(),
      _frameBytes,
      reason: 'the App take export is untouched by the rejected page',
    );
    expect(
      _quarantineFilesFor(pre.idA).map((file) => file.path).toSet(),
      beforePaths,
      reason: 'no quarantine before the device actually announces the reuse',
    );

    // 设备自己 1A06 命名同一 id：这是新 take 的文件，必须自救开流，并按
    // fresh 把旧 take 的字节移进 quarantine（不是删除）。
    ble.emitRecordStatus(pre.idA);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == pre.idA,
      reason: '1A06 for the reused id must still start the new take',
    );

    expect(
      ble.liveStarts,
      hasLength(2),
      reason: 'the 1A06 self-rescue is the second and only new live start',
    );
    expect(_startFileId(ble.liveStarts.last), pre.idA);
    expect(
      _startRealtimeFlag(ble.liveStarts.last),
      1,
      reason: 'the rescued take must request realtime slices',
    );
    expect(ble.transportStarts, hasLength(2));
    expect(c.realtimeState.takeToken, pre.deviceTake.token);

    final added = _quarantineFilesFor(pre.idA)
        .where((file) => !beforePaths.contains(file.path))
        .toList();
    final movedOpus = added
        .where((file) => p.basename(file.path).endsWith('.opus'))
        .toList();
    expect(
      movedOpus,
      hasLength(1),
      reason: 'the same-id reuse must quarantine the old canonical export',
    );
    expect(
      movedOpus.single.lengthSync(),
      _frameBytes,
      reason: 'the old bytes are preserved, not deleted',
    );
    expect(
      c.realtimeState.quarantinedPath,
      movedOpus.single.path,
      reason: 'the live state publishes the quarantined path',
    );
    // A fresh sink may create the canonical path lazily on its first slice.
    final canonical = File(_testRoot.exportPath(pre.idA));
    expect(
      canonical.existsSync() ? canonical.lengthSync() : 0,
      0,
      reason: 'the new take starts at offset 0 under the canonical name',
    );

    await _feed(c, ble, const [0]);
    await _awaitExportBytes(pre.idA, _frameBytes);
    expect(File(_testRoot.exportPath(pre.idA)).lengthSync(), _frameBytes);

    final after = store.identityForToken(pre.deviceTake.token)!;
    expect(after.owner, TakeOwner.device);
    expect(after.phase, TakePhase.live);
    expect(after.fileId, pre.idA);
    expect(after.liveObserved, isTrue);
    expect(c.recording, isTrue);
    expect(ble.deleteFrames, isEmpty);
  });

  // ── ADV⑦：probe 超时 → 1A06 pre-start X → background sink；Y 单页 kick ──

  test('⑭ ADV⑦：probe 超时 App start（无 `_AppTake`）→ 1A06 命名 pre-start '
      'X → unproven 退休 App token、background sink 打开 X；随后只来无请求 '
      '1A/0E 单页命名 Y：Y 必须 kick、liveStarts=2、最终 file=Y', () async {
    // X 是 App start 之前就在 probe 清单里的文件；它不必是 App 的 take
    // 文件，1A06 命名它只会走 unproven 退休分支。
    final x = _preStartIdPairNearNow().x;
    final y = _nextFreeDeviceFileId(x);
    expect(y, greaterThan(x), reason: 'the device switches to a newer file');
    final ble = _LatePageBle()..holdListReplies = true;
    final store = await _identityStore();
    final c = _controller(ble, store: store);
    final p = await _runProbeTimeoutBackgroundSinkPrelude(ble, c, store, x: x);
    expect(p.x, x);

    // X 的 live sink 只由本 attempt mint 的 background token 发布。
    await _feed(c, ble, const [0]);
    await _awaitExportBytes(x, _frameBytes);
    expect(c.realtimeState.bytesReceived, _frameBytes);
    final quarantineBefore = _quarantineNames();

    // 一张刷新页再次命名 X：必须是 same-file no-op。负 background token
    // 与 `_takeToken == null` 不相等，若没有显式的 attempt record 匹配，
    // 这里会 fresh 重开 X 并把它的 live 字节移进 quarantine。
    c.files = const [];
    ble.emitSinglePage(fileId: x, frames: 5, duration: 45);
    await _until(
      () => c.files.any((entry) => entry.fileId == x),
      reason: 'the refresh page naming X was processed',
    );
    await _quiet(const Duration(milliseconds: 100));
    expect(
      ble.liveStarts,
      hasLength(1),
      reason: 'a refresh page naming the live X must not open it again',
    );
    expect(c.realtimeState.active, isTrue);
    expect(c.realtimeState.fileId, x);
    expect(c.realtimeState.takeToken, p.backgroundToken);
    expect(c.realtimeState.bytesReceived, _frameBytes);
    expect(
      File(_testRoot.exportPath(x)).lengthSync(),
      _frameBytes,
      reason: 'X keeps its own live bytes; no fresh reopen',
    );
    expect(
      _quarantineNames(),
      quarantineBefore,
      reason: 'a same-file refresh must not quarantine X itself',
    );

    // 设备切到 Y，只来一张无请求 1A/0E 单页：当前 sink 的 token 不是
    // `_takeToken`（它是本 attempt 的 background token），但页面仍必须
    // 能 kick——这正是旧实现失败的位置。
    c.files = const [];
    ble.emitSinglePage(fileId: y, frames: 3, duration: 15);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == y,
      reason: 'the unsolicited page for Y kicks the background take',
    );

    expect(
      ble.liveStarts,
      hasLength(2),
      reason: 'X then Y: exactly two starts',
    );
    expect(_startFileId(ble.liveStarts.last), y);
    expect(
      _startRealtimeFlag(ble.liveStarts.last),
      1,
      reason: 'the switched take must request realtime slices',
    );
    final yToken = c.realtimeState.takeToken;
    expect(yToken, isNotNull);
    expect(yToken, lessThan(0), reason: 'Y opens under a background token');
    expect(
      yToken,
      isNot(p.backgroundToken),
      reason: 'each fresh attempt mints its own background token',
    );
    expect(c.recording, isTrue);
    expect(
      File(_testRoot.exportPath(x)).lengthSync(),
      _frameBytes,
      reason: 'switching to Y never touches X\'s canonical export',
    );

    await _feed(c, ble, const [0]);
    await _awaitExportBytes(y, _frameBytes);
    expect(File(_testRoot.exportPath(y)).lengthSync(), _frameBytes);
    expect(c.realtimeState.fileId, y);
    expect(c.realtimeState.takeToken, yToken);

    final yRow = store.identityForToken(yToken!)!;
    expect(yRow.owner, TakeOwner.background);
    expect(yRow.phase, TakePhase.live);
    expect(yRow.fileId, y);
    expect(ble.deleteFrames, isEmpty);
    expect(
      c.pendingDeviceDeleteCount,
      0,
      reason: 'a probe-timeout App start never owns a device delete',
    );
  });

  // ── ADV④：设备 RTC 超前 Mac 的 pre-start X 跨 finalize 仍被拒绝 ───────

  test('⑮ ADV④：App probe 清单 X=Mac now+2（pre-start）→ App take finalize '
      '→ 冷 take stale 页命名 X：carry 无 Mac 起始秒上界，X 被 preStart '
      '拒绝、liveStarts 仍 1；同窗口合法新文件仍能 1A06 自救', () async {
    // X 的 RTC 超前 Mac（设备时钟领先）。旧 carry 用 `id < startSecond`
    // 上界会把 X 丢掉；修复后只保留 `start - 5 s` 下界，X 必须进入下一
    // 个 take 的 pre-start 账本。A 取 X 之后的空闲秒，满足 helper 的
    // `x < idA`；两者都通过只做下界的 RTC 门。
    final ids = _preStartIdPairAheadOfNow();
    final ble = _LatePageBle()..holdListReplies = true;
    final store = await _identityStore();
    final c = _controller(ble, store: store, autoDelete: false);
    final p = await _runPreStartLedgerPrelude(
      ble,
      c,
      store,
      x: ids.x,
      idA: ids.idA,
      statusPageEntries: {ids.x: 5 * OfflineFileEntry.listUnitsPerFrame},
      statusPageCurrentFileId: ids.x,
      statusPageDuration: 45,
    );
    expect(p.x, ids.x);
    expect(p.idA, ids.idA);

    // 前提守卫：X 必须不早于 App start 的 Mac 秒。否则旧实现本来就会
    // carry X，测试会假通过；机器卡顿时这里明确失败。
    final appRow = store.identityForToken(p.appToken)!;
    expect(
      p.x,
      greaterThanOrEqualTo(appRow.startedAt.millisecondsSinceEpoch ~/ 1000),
      reason: 'ADV④ needs a device RTC id at/after the App start second',
    );
    expect(appRow.preStartIds, contains(p.x));
    expect(appRow.phase, TakePhase.finalized);

    // status1 的 autoRealtime 页命名 X。X 的 RTC 在 5 s 容差内（RTC 门
    // 只检查下界），所以拒绝只能来自 carry 后的 pre-start 账本。
    ble.releaseNextListPage();
    await _until(
      () => c.files.any((entry) => entry.fileId == p.x),
      reason: 'the stale page naming X was merged into the inventory',
    );
    await _quiet(const Duration(milliseconds: 100));

    expect(
      ble.liveStarts,
      hasLength(1),
      reason: 'a pre-start id ahead of the Mac clock must not start a stream',
    );
    expect(_startFileId(ble.liveStarts.single), p.idA);
    expect(ble.transportStarts, hasLength(1));
    expect(c.realtimeState.active, isFalse);
    expect(c.realtimeState.fileId, isNot(p.x));
    expect(
      File(_testRoot.exportPath(p.x)).existsSync(),
      isFalse,
      reason: 'no local sink may be opened for the pre-start file',
    );
    expect(
      store.identityForFile(p.x),
      isNull,
      reason: 'a rejected page may not become identity evidence',
    );
    expect(store.wasPreStartId(p.x), isTrue);
    expect(
      store.identityForToken(p.deviceTake.token)!.fileId,
      isNull,
      reason: 'the rejected page may not bind the cold device token',
    );
    expect(
      store.identityForToken(p.deviceTake.token)!.phase,
      TakePhase.starting,
    );
    expect(c.recording, isTrue);
    expect(ble.deleteFrames, isEmpty);

    // 正控：同一设备时钟超前窗口内的合法新文件（不在任何 pre-start
    // 集合里）仍必须能通过 1A06 自救——carry 不得把 cold take 的
    // 自救面堵死。
    final idC = _nextFreeDeviceFileId(p.idA > p.x ? p.idA : p.x);
    expect(idC, isNot(p.x));
    expect(idC, isNot(p.idA));
    expect(store.wasPreStartId(idC), isFalse);
    expect(c.files.any((entry) => entry.fileId == idC), isFalse);
    ble.emitRecordStatus(idC);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == idC,
      reason: '1A06 for a legitimate new file still starts the cold take',
    );

    expect(ble.liveStarts, hasLength(2));
    expect(_startFileId(ble.liveStarts.last), idC);
    expect(_startRealtimeFlag(ble.liveStarts.last), 1);
    expect(
      c.realtimeState.takeToken,
      p.deviceTake.token,
      reason: 'the 1A06 belongs to the armed cold take, not a new one',
    );
    expect(
      File(_testRoot.exportPath(p.x)).existsSync(),
      isFalse,
      reason: 'the self-rescue never opens the rejected X',
    );

    await _feed(c, ble, const [0]);
    await _awaitExportBytes(idC, _frameBytes);
    final after = store.identityForToken(p.deviceTake.token)!;
    expect(after.owner, TakeOwner.device);
    expect(after.phase, TakePhase.live);
    expect(after.fileId, idC);
    expect(ble.deleteFrames, isEmpty);
  });

  // ── P：退休 take 的 carry 在 background sink live 时仍拒绝 P 页 ──────

  test('⑯ P：probe 超时 App start 清单含 X=now-1、P=now+2（均为 pre-start）'
      '→ 1A06 命名 X 的 background sink live 时，无请求 1A/0E 单页命名 P：'
      'P 被 carry 拒绝、liveStarts=1、file=X', () async {
    final ids = _probeCarryPairNearNow();
    final ble = _LatePageBle()..holdListReplies = true;
    final store = await _identityStore();
    final c = _controller(ble, store: store);
    final p = await _runProbeTimeoutBackgroundSinkPrelude(
      ble,
      c,
      store,
      x: ids.x,
      extraProbeIds: {ids.p},
    );
    expect(p.x, ids.x);

    // 前提：P 与 X 都是 App start 之前就在 probe 清单里的文件，P 必须在
    // 退休 App token 的 pre-start 快照里。P=now+2 不早于 App start 的 Mac
    // 秒（设备 RTC 超前），只有“carry 没有 Mac 起始秒上界”才能保留它；
    // 若机器卡顿导致前提不成立，这里明确失败，而不是让测试假通过。
    final appRow = store.identityForToken(p.appToken)!;
    expect(
      appRow.preStartIds,
      containsAll(<int>{ids.x, ids.p}),
      reason: 'both probe-inventory files are App-take pre-starts',
    );
    expect(store.wasPreStartId(ids.p), isTrue);
    expect(
      ids.p,
      greaterThan(ids.x),
      reason: 'P is newer than the live X; the live guard cannot reject it',
    );
    expect(
      ids.p,
      greaterThanOrEqualTo(appRow.startedAt.millisecondsSinceEpoch ~/ 1000),
      reason:
          'P is at/after the App start second (device RTC leads the Mac); '
          'the carry must have no Mac-start upper bound',
    );

    // X 的 background sink 已 live 且有真实字节；P 页到达时它仍是当前 sink。
    await _feed(c, ble, const [0]);
    await _awaitExportBytes(ids.x, _frameBytes);
    expect(c.realtimeState.bytesReceived, _frameBytes);
    final quarantineBefore = _quarantineNames();

    // 无请求 1A/0E 单页命名 P：P 比 X 新（越过 live guard），也不是当前
    // sink 自己的文件（不走 same-file no-op），拒绝只能来自 attempt record
    // 里从退休 take 继承的 carry。
    c.files = const [];
    ble.emitSinglePage(fileId: ids.p, frames: 3, duration: 15);
    await _until(
      () => c.files.any((entry) => entry.fileId == ids.p),
      reason: 'the unsolicited page naming P was processed',
    );
    await _quiet(const Duration(milliseconds: 100));

    expect(
      ble.liveStarts,
      hasLength(1),
      reason:
          'P existed before the App start; the background sink fast path '
          'must not open it as a second sink',
    );
    expect(_startFileId(ble.liveStarts.single), ids.x);
    expect(
      ble.transportStarts,
      hasLength(1),
      reason: 'not even a non-realtime 1A/07 may target P',
    );
    expect(c.realtimeState.active, isTrue);
    expect(c.realtimeState.fileId, ids.x);
    expect(c.realtimeState.takeToken, p.backgroundToken);
    expect(
      c.realtimeState.bytesReceived,
      _frameBytes,
      reason: 'a rejected page may not reset the sink accounting',
    );
    expect(
      File(_testRoot.exportPath(ids.p)).existsSync(),
      isFalse,
      reason: 'no local sink/export may be opened for P',
    );
    expect(
      store.identityForFile(ids.p),
      isNull,
      reason: 'a rejected page may not become identity evidence',
    );
    expect(
      _quarantineNames(),
      quarantineBefore,
      reason: 'a rejected page must not quarantine anything',
    );
    expect(
      File(_testRoot.exportPath(ids.x)).lengthSync(),
      _frameBytes,
      reason: 'X keeps its own live bytes',
    );
    expect(
      store.identityForToken(p.backgroundToken)!.fileId,
      ids.x,
      reason: 'the background sink still owns X',
    );
    expect(c.recording, isTrue);
    expect(ble.deleteFrames, isEmpty);
    expect(
      c.pendingDeviceDeleteCount,
      0,
      reason: 'a probe-timeout App start never owns a device delete',
    );
  });

  // ── Y：同一场景下，probe 之外的新文件单页仍能 kick ──────────────────

  test('⑰ Y：同一 probe 超时场景下，无请求 1A/0E 单页命名 probe 之外的新 Y：'
      'Y 必须 kick、liveStarts=2、file=Y', () async {
    final ids = _probeCarryPairNearNow();
    final y = _nextFreeDeviceFileId(ids.p);
    expect(y, greaterThan(ids.p), reason: 'Y is a newer file than P');
    final ble = _LatePageBle()..holdListReplies = true;
    final store = await _identityStore();
    final c = _controller(ble, store: store);
    final p = await _runProbeTimeoutBackgroundSinkPrelude(
      ble,
      c,
      store,
      x: ids.x,
      extraProbeIds: {ids.p},
    );
    expect(store.wasPreStartId(y), isFalse);
    expect(
      c.files.any((entry) => entry.fileId == y),
      isFalse,
      reason: 'Y never appeared in the App-start probe inventory',
    );

    await _feed(c, ble, const [0]);
    await _awaitExportBytes(ids.x, _frameBytes);

    // 新 Y 不在 carry 里：background sink 的 live 快路必须接受它。
    c.files = const [];
    ble.emitSinglePage(fileId: y, frames: 3, duration: 15);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == y,
      reason: 'the unsolicited page for Y kicks the background take',
    );

    expect(
      ble.liveStarts,
      hasLength(2),
      reason: 'X then Y: exactly two starts',
    );
    expect(_startFileId(ble.liveStarts.last), y);
    expect(
      _startRealtimeFlag(ble.liveStarts.last),
      1,
      reason: 'the switched take must request realtime slices',
    );
    expect(ble.transportStarts, hasLength(2));
    final yToken = c.realtimeState.takeToken;
    expect(yToken, isNotNull);
    expect(yToken, lessThan(0), reason: 'Y opens under a background token');
    expect(
      yToken,
      isNot(p.backgroundToken),
      reason: 'each fresh attempt mints its own background token',
    );
    expect(c.recording, isTrue);
    expect(
      File(_testRoot.exportPath(ids.x)).lengthSync(),
      _frameBytes,
      reason: 'switching to Y never touches X\'s canonical export',
    );

    await _feed(c, ble, const [0]);
    await _awaitExportBytes(y, _frameBytes);
    expect(File(_testRoot.exportPath(y)).lengthSync(), _frameBytes);
    expect(c.realtimeState.fileId, y);
    expect(c.realtimeState.takeToken, yToken);

    final yRow = store.identityForToken(yToken!)!;
    expect(yRow.owner, TakeOwner.background);
    expect(yRow.phase, TakePhase.live);
    expect(yRow.fileId, y);
    expect(ble.deleteFrames, isEmpty);
    expect(
      c.pendingDeviceDeleteCount,
      0,
      reason: 'a probe-timeout App start never owns a device delete',
    );
  });

  // ── ⑱ carry 跨 attempt：Y（X<Y<P）自救后，P 仍不得开第三个 sink ─────

  test('⑱ carry 跨 attempt：X<Y<P 的 Y 单页自救后，Y 的 background mint '
      '仍继承 carry；再发 P 单页不得开第三个 sink', () async {
    final ids = _probeCarryPairNearNow();
    final y = _freeDeviceFileIdBetween(ids.x, ids.p);
    expect(y, greaterThan(ids.x));
    expect(y, lessThan(ids.p));
    final ble = _LatePageBle()..holdListReplies = true;
    final store = await _identityStore();
    final c = _controller(ble, store: store);
    final p = await _runProbeTimeoutBackgroundSinkPrelude(
      ble,
      c,
      store,
      x: ids.x,
      extraProbeIds: {ids.p},
    );
    expect(store.wasPreStartId(y), isFalse);

    await _feed(c, ble, const [0]);
    await _awaitExportBytes(ids.x, _frameBytes);

    // Y 严格位于 X..P 之间：比 live 的 X 新（越过 live guard），又比 P 旧
    // （随后 P 页也越过 live guard，只能被 carry 拒绝）。
    c.files = const [];
    ble.emitSinglePage(fileId: y, frames: 3, duration: 15);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == y,
      reason: 'a non-carried page may still self-rescue from the sink',
    );
    expect(ble.liveStarts, hasLength(2));
    expect(_startFileId(ble.liveStarts.last), y);
    final yToken = c.realtimeState.takeToken;
    expect(yToken, isNotNull);
    expect(yToken, lessThan(0));
    expect(yToken, isNot(p.backgroundToken));

    // Y 的 background mint 发生在 `_takeToken == null` 期间，必须再次快照
    // 同一 carry；否则 P 会经 Y 的 live 快路开成第三个 sink。
    c.files = const [];
    ble.emitSinglePage(fileId: ids.p, frames: 3, duration: 15);
    await _until(
      () => c.files.any((entry) => entry.fileId == ids.p),
      reason: 'the second unsolicited page naming P was processed',
    );
    await _quiet(const Duration(milliseconds: 100));

    expect(
      ble.liveStarts,
      hasLength(2),
      reason: 'P is still carried; a later background mint must inherit it',
    );
    expect(_startFileId(ble.liveStarts.last), y);
    expect(c.realtimeState.active, isTrue);
    expect(c.realtimeState.fileId, y);
    expect(c.realtimeState.takeToken, yToken);
    expect(
      File(_testRoot.exportPath(ids.p)).existsSync(),
      isFalse,
      reason: 'P never opens a sink or export',
    );
    expect(store.identityForFile(ids.p), isNull);
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  });
}

// ── controller / fake 装配 ───────────────────────────────────────────────

/// [autoDelete] is switched off by the cases that end an App take and then
/// drive a device-key take through staged inventory pages. The ended take's
/// delete candidate is held (no staged page lists its file) and asks the
/// device for evidence generations; this file neither stages nor releases
/// those, so they would take the place of the pages under test. Those cases
/// are about late pages and the cold-start arm, not about the auto-delete.
RecorderController _controller(
  _LatePageBle ble, {
  TakeIdentityStore? store,
  bool autoDelete = true,
}) {
  final controller = RecorderController(
    loadPersistedState: false,
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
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
    ..autoDeleteDeviceRecordings = autoDelete
    ..encryptReady = true
    ..connected = true
    ..phase = AppPhase.ready;
  addTearDown(controller.dispose);
  return controller;
}

Future<void> _feed(
  RecorderController c,
  _LatePageBle ble,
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

/// 前置：App take A live → App stop → 干净 status0 + 1A0A done（App
/// take 终结）→ 设备按键 status1（无 fileId）→ 它的空 autoRealtime 页落地。
///
/// [idA] 优先取“现在 - 2 s”：设备新 take 在 status1 时开始，A 仍在
/// `TakeIdentityPolicy.deviceClockSkewAllowance`（5 s）内，所以后续旧页若
/// 被拒，只能是 pre-start 账本，而不是 RTC 门。若该秒已被本测试文件早先
/// 的导出占用，helper 会挪到邻近空闲秒（见 [_deviceFileIdNearNowUnique]）。
Future<({int idA, int appToken, TakeIdentity deviceTake})> _runP1Prelude(
  _LatePageBle ble,
  RecorderController c,
  TakeIdentityStore store,
) async {
  final idA = _deviceFileIdNearNowUnique();

  // App start 的 autoRealtime 页：空页、扣住，避免它先消费任何东西。
  ble.stageListPage(entries: const {}, currentFileId: null);
  expect(await c.startRecord(), isTrue, reason: 'App start accepted');
  await _until(
    () => ble.listRequests == 1 && ble.pendingListRequests == 1,
    reason: 'the App-start autoRealtime page is held',
  );
  ble.releaseNextListPage();
  await _quiet(const Duration(milliseconds: 60));

  // App take A：1A06 命名文件，实时流 live。
  ble.emitRecordStatus(idA);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == idA,
    reason: 'App take A live',
  );
  await _feed(c, ble, const [0, 1]);
  final appToken = c.realtimeState.takeToken;
  expect(appToken, isNotNull);
  expect(appToken!, greaterThan(0), reason: 'an App take token');
  await _awaitExportBytes(idA, 2 * _frameBytes);

  // App stop：status0（干净、带时长）+ 1A0A done。done 是 App take 的终结
  // 证明；它让 `_appTake` 立刻让位，而不是等 2 s idle settle。
  await c.stopRecord();
  expect(c.recording, isTrue, reason: 'status 0 has not arrived yet');
  ble.stageListPage(entries: const {}, currentFileId: null);
  ble.emitStatus(0, durationSec: 5);
  await _until(() => !c.recording, reason: 'clean status 0 ends take A');
  ble.emitFileDone();
  await _until(
    () => !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
    timeout: const Duration(seconds: 5),
    reason: 'the App take ends on its 1A0A done',
  );
  await _until(
    () => ble.pendingListRequests >= 1,
    reason: 'the status0 inventory request is on the wire',
  );
  ble.releaseNextListPage();
  await _quiet(const Duration(milliseconds: 100));

  final appRow = store.identityForToken(appToken);
  expect(appRow, isNotNull);
  expect(appRow!.phase, TakePhase.finalized);
  expect(appRow.fileId, idA);
  expect(appRow.isTerminal, isTrue);

  // 设备按键开始：status1 无 fileId。新 take 的 arm 必须在 status1 的
  // `_now()` 附近；A 的 id 只要求落在 RTC 门仍会接受的一侧。helper 优先
  // 选“现在 - 2 s”，与本测试文件早先导出的 id 撞车时会挪到邻近空闲秒。
  ble.stageListPage(entries: const {}, currentFileId: null);
  ble.emitStatus(1);
  await _until(
    () => c.recording && ble.pendingListRequests == 1,
    reason: 'the device take requests its own autoRealtime page',
  );
  // 取时点在 status1 已经建好 arm 之后：`deviceStartSecond` 不早于 arm 的
  // takeStartedAt，因此 ≥ 它的下界断言对生产 RTC 门是更严格的一侧。
  final deviceStartSecond = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  expect(
    idA,
    greaterThanOrEqualTo(
      deviceStartSecond - TakeIdentityPolicy.deviceClockSkewAllowance.inSeconds,
    ),
    reason:
        'the old file must stay inside the 5 s device-clock tolerance '
        '(the production gate accepts equality); otherwise the RTC gate, '
        'not the pre-start ledger, rejects it',
  );
  ble.releaseNextListPage();
  await _quiet(const Duration(milliseconds: 100));

  expect(c.realtimeState.active, isFalse);
  expect(ble.liveStarts, hasLength(1), reason: 'only take A started so far');
  expect(_startFileId(ble.liveStarts.single), idA);
  final deviceTakes = store.takes
      .where((take) => take.owner == TakeOwner.device && !take.isTerminal)
      .toList();
  expect(
    deviceTakes,
    hasLength(1),
    reason: 'the device boundary mints one take',
  );
  final deviceTake = deviceTakes.single;
  expect(deviceTake.token, lessThan(0), reason: 'a device-key token');
  expect(deviceTake.phase, TakePhase.starting);
  expect(deviceTake.fileId, isNull);
  expect(c.recording, isTrue);
  return (idA: idA, appToken: appToken, deviceTake: deviceTake);
}

/// ⑪ 前置：App take A live → App stop（`00` 已写出）但 status0 丢失 →
/// 设备 `0x18/82 01`（无 fileId）在 2 s fallback 前 adopt 新 take B。
/// B 自己的 autoRealtime 页已预置为“命名 A”并扣住，调用方负责释放。
Future<({int idA, int appToken, TakeIdentity deviceTake})>
_runLostStatus0Prelude(
  _LatePageBle ble,
  RecorderController c,
  TakeIdentityStore store,
) async {
  final idA = _deviceFileIdNearNowUnique();

  // App start 的 autoRealtime 页：空页、扣住，避免它先消费任何东西。
  ble.stageListPage(entries: const {}, currentFileId: null);
  expect(await c.startRecord(), isTrue, reason: 'App start accepted');
  await _until(
    () => ble.listRequests == 1 && ble.pendingListRequests == 1,
    reason: 'the App-start autoRealtime page is held',
  );
  ble.releaseNextListPage();
  await _quiet(const Duration(milliseconds: 60));

  // App take A：1A06 命名文件，实时流 live。
  ble.emitRecordStatus(idA);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == idA,
    reason: 'App take A live',
  );
  await _feed(c, ble, const [0, 1]);
  final appToken = c.realtimeState.takeToken;
  expect(appToken, isNotNull);
  expect(appToken!, greaterThan(0), reason: 'an App take token');
  await _awaitExportBytes(idA, 2 * _frameBytes);

  // App stop：00 已写出，但设备 status0 永远不来。take 仍开着，旧 live
  // sink 仍是已发布的那个。
  await c.stopRecord();
  await _quiet(const Duration(milliseconds: 20));
  expect(c.recording, isTrue, reason: 'status 0 was lost; the take stays open');
  expect(c.realtimeState.active, isTrue);
  expect(c.realtimeState.takeToken, appToken);

  // 设备按键开始：status1 无 fileId，在 2 s fallback 前 adopt B。B 的
  // autoRealtime 页命名 A（上一 take 的文件），先扣住。
  ble.stageListPage(
    entries: {idA: 5 * OfflineFileEntry.listUnitsPerFrame},
    currentFileId: idA,
    currentDuration: 45,
  );
  ble.emitStatus(1);
  await _until(
    () => c.recording && ble.pendingListRequests == 1,
    reason: 'the adopted device take requests its own autoRealtime page',
  );

  final deviceTakes = store.takes
      .where((take) => take.owner == TakeOwner.device && !take.isTerminal)
      .toList();
  expect(
    deviceTakes,
    hasLength(1),
    reason: 'the status 1 boundary mints one device take',
  );
  final deviceTake = deviceTakes.single;
  expect(deviceTake.token, lessThan(0), reason: 'a device-key token');
  expect(deviceTake.phase, TakePhase.starting);
  expect(
    deviceTake.fileId,
    idA,
    reason: 'the adoption journal names the file the App stop ended on',
  );
  expect(
    c.realtimeState.active,
    isTrue,
    reason: 'the old App sink is still active after the adoption',
  );
  expect(c.realtimeState.takeToken, appToken);
  return (idA: idA, appToken: appToken, deviceTake: deviceTake);
}

/// ⑫/⑬ 前置：App start 的 probe 清单里已有旧 X；A 短录音 live → App stop →
/// 干净 status0 + 1A0A done（App take 终结）；设备 status1（无 fileId）冷启动
/// 新 device take，它的 autoRealtime 页按调用方预置并扣住。
Future<({int x, int idA, int appToken, TakeIdentity deviceTake})>
_runPreStartLedgerPrelude(
  _LatePageBle ble,
  RecorderController c,
  TakeIdentityStore store, {
  required int x,
  required int idA,
  required Map<int, int> statusPageEntries,
  required int? statusPageCurrentFileId,
  required int? statusPageDuration,
}) async {
  expect(x, isNot(idA));
  expect(x, lessThan(idA), reason: 'X is the older probe-inventory file');
  c.files = [
    OfflineFileEntry(
      fileId: x,
      sizeBytes: 5 * OfflineFileEntry.listUnitsPerFrame,
    ),
  ];

  // App start：probe 清单含 X，因此 X 进入 App take 的 pre-start 快照。
  ble.stageListPage(entries: const {}, currentFileId: null);
  expect(
    await c.startRecord(),
    isTrue,
    reason: 'App start accepted with X in the probe inventory',
  );
  await _until(
    () => ble.listRequests == 1 && ble.pendingListRequests == 1,
    reason: 'the App-start autoRealtime page is held',
  );
  ble.releaseNextListPage();
  await _quiet(const Duration(milliseconds: 60));

  // 短 App take A：1A06 命名，喂一片后立即停止。
  ble.emitRecordStatus(idA);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == idA,
    reason: 'the short App take A is live',
  );
  await _feed(c, ble, const [0]);
  final appToken = c.realtimeState.takeToken;
  expect(appToken, isNotNull);
  expect(appToken!, greaterThan(0), reason: 'an App take token');
  await _awaitExportBytes(idA, _frameBytes);

  // App stop + 干净 status0 + 1A0A done：App take 终结，carry 必须把 X 带到
  // 下一个 take 的账本。
  await c.stopRecord();
  expect(c.recording, isTrue, reason: 'status 0 has not arrived yet');
  ble.stageListPage(entries: const {}, currentFileId: null);
  ble.emitStatus(0, durationSec: 3);
  await _until(() => !c.recording, reason: 'clean status 0 ends take A');
  ble.emitFileDone();
  await _until(
    () => !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
    timeout: const Duration(seconds: 5),
    reason: 'the App take ends on its 1A0A done',
  );
  await _until(
    () => ble.pendingListRequests >= 1,
    reason: 'the status0 inventory request is on the wire',
  );
  ble.releaseNextListPage();
  await _quiet(const Duration(milliseconds: 100));

  final appRow = store.identityForToken(appToken);
  expect(appRow, isNotNull);
  expect(appRow!.phase, TakePhase.finalized);
  expect(appRow.fileId, idA);
  expect(appRow.isTerminal, isTrue);
  expect(
    store.wasPreStartId(x),
    isTrue,
    reason: 'X was in the App-start probe inventory',
  );
  expect(store.identityForFile(idA)!.token, appToken);

  // 设备按键开始：status1 无 fileId → 新 cold take + 它自己的 autoRealtime
  // 清单；页内容由调用方预置（⑫ 命名 X，⑬ 空页）。
  ble.stageListPage(
    entries: statusPageEntries,
    currentFileId: statusPageCurrentFileId,
    currentDuration: statusPageDuration,
  );
  ble.emitStatus(1);
  await _until(
    () => c.recording && ble.pendingListRequests == 1,
    reason: 'the cold device take requests its own autoRealtime page',
  );
  final deviceStartSecond = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  expect(
    x,
    greaterThanOrEqualTo(
      deviceStartSecond - TakeIdentityPolicy.deviceClockSkewAllowance.inSeconds,
    ),
    reason:
        'X must stay inside the 5 s device-clock tolerance; otherwise the '
        'RTC gate, not the pre-start ledger, rejects it',
  );
  expect(c.realtimeState.active, isFalse);
  expect(ble.liveStarts, hasLength(1), reason: 'only take A started so far');
  expect(_startFileId(ble.liveStarts.single), idA);

  final deviceTakes = store.takes
      .where((take) => take.owner == TakeOwner.device && !take.isTerminal)
      .toList();
  expect(
    deviceTakes,
    hasLength(1),
    reason: 'the status 1 cold boundary mints one take',
  );
  final deviceTake = deviceTakes.single;
  expect(deviceTake.token, lessThan(0), reason: 'a device-key token');
  expect(deviceTake.phase, TakePhase.starting);
  expect(deviceTake.fileId, isNull);
  return (x: x, idA: idA, appToken: appToken, deviceTake: deviceTake);
}

/// ⑭/⑯/⑰/⑱ ADV⑦ 前置：设备不回答启动 probe（40 ms 超时）的 App start。
///
/// probe 超时时生产代码仍会写出 `01`、mint 正 App token 并 journal
/// `starting + preStartIds`，但 `deviceRecording == null` 所以不会创建
/// `_AppTake`。probe 清单默认只有 [x]；[extraProbeIds] 把同一清单里其他
/// 已存在文件（⑯ 的 RTC 超前 P）一并写入 App take 的 pre-start 快照，供
/// 退休时的 carry 使用。X 来自 probe 清单，随后的 `1A06` 命名 X 只能走
/// unproven 退休分支：App token 被 superseded，X 由本 attempt 自己 mint
/// 的 background token 打开。
Future<({int x, int appToken, int backgroundToken})>
_runProbeTimeoutBackgroundSinkPrelude(
  _LatePageBle ble,
  RecorderController c,
  TakeIdentityStore store, {
  required int x,
  Set<int> extraProbeIds = const <int>{},
}) async {
  final probeIds = <int>{x, ...extraProbeIds};
  c.files = [
    for (final fileId in probeIds)
      OfflineFileEntry(
        fileId: fileId,
        sizeBytes: 5 * OfflineFileEntry.listUnitsPerFrame,
      ),
  ];
  ble.answerProbe = false;

  // App start：probe 超时；它的 autoRealtime 空页先扣住。
  ble.stageListPage(entries: const {}, currentFileId: null);
  expect(await c.startRecord(), isTrue, reason: 'App start accepted');
  await _until(
    () => ble.listRequests == 1 && ble.pendingListRequests == 1,
    reason: 'the probe-timeout App start requests its autoRealtime page',
  );
  ble.releaseNextListPage();
  await _until(
    () => c.deviceLibraryLoaded,
    reason: 'the empty App-start inventory settled',
  );
  expect(c.recording, isTrue, reason: 'the optimistic app_start status');
  expect(ble.liveStarts, isEmpty);
  expect(c.realtimeState.active, isFalse);
  expect(ble.probeRequests, 1, reason: 'the start probe was written');

  // `_AppTake` 不存在的可观测证据：只有正 App token 的 starting 行，
  // 没有任何 device/background token 行。
  final appTakes = store.takes
      .where((take) => take.owner == TakeOwner.app && take.token > 0)
      .toList();
  expect(appTakes, hasLength(1), reason: 'one App token was minted');
  final appToken = appTakes.single.token;
  expect(appTakes.single.phase, TakePhase.starting);
  expect(appTakes.single.fileId, isNull);
  expect(appTakes.single.preStartIds, containsAll(probeIds));
  expect(
    store.takes.where((take) => take.owner != TakeOwner.app),
    isEmpty,
    reason: 'a timed-out probe must not create a device take or `_AppTake`',
  );

  // 设备 1A06 命名 probe 清单里的 X：identity unproven → 退休 App token，
  // 以本 attempt 的 background token 打开 X。
  ble.emitRecordStatus(x);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == x,
    reason: '1A06 for the pre-start file opens the background sink',
  );
  final backgroundToken = c.realtimeState.takeToken;
  expect(backgroundToken, isNotNull);
  expect(
    backgroundToken!,
    lessThan(0),
    reason: 'the unproven App token must be retired to a background token',
  );
  final retiredApp = store.identityForToken(appToken)!;
  expect(
    retiredApp.phase,
    TakePhase.superseded,
    reason: 'the App token cannot survive an unproven fresh start',
  );
  expect(retiredApp.fileId, x);
  expect(
    retiredApp.preStartIds,
    containsAll(probeIds),
    reason: 'the retired App token keeps the probe pre-start snapshot',
  );
  final backgroundRow = store.identityForToken(backgroundToken);
  expect(backgroundRow, isNotNull);
  expect(backgroundRow!.owner, TakeOwner.background);
  expect(backgroundRow.phase, TakePhase.live);
  expect(backgroundRow.fileId, x);
  expect(ble.liveStarts, hasLength(1));
  expect(_startFileId(ble.liveStarts.single), x);
  expect(_startRealtimeFlag(ble.liveStarts.single), 1);
  expect(c.recording, isTrue);
  return (x: x, appToken: appToken, backgroundToken: backgroundToken);
}

/// Two distinct, free device ids near the wall clock.
///
/// [x] must be *older than the App take* while still inside the 5 s device
/// clock tolerance when the later `status 1` starts the device take; the
/// pre-start membership (carried by the next take) is what rejects its page.
/// Earlier cases in this file share `_testRoot`, so one of the near-now
/// seconds may already hold their canonical `.opus`; X never opens a sink
/// here, so that stale artifact is removed to keep the "no export for X"
/// assertions honest.
/// [idA] only has to be a free path newer than X (a device RTC a little ahead
/// of the Mac clock passes the same lower-bound-only RTC gate).
({int x, int idA}) _preStartIdPairNearNow() {
  final nowSecond = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  for (var x = nowSecond - 1; x >= nowSecond - 4; x--) {
    final stale = File(_testRoot.exportPath(x));
    if (stale.existsSync()) stale.deleteSync();
    for (var a = x + 1; a <= x + 24; a++) {
      if (File(_testRoot.exportPath(a)).existsSync()) continue;
      return (x: x, idA: a);
    }
  }
  fail(
    'no free near-now device file id pair (now=$nowSecond, '
    'exports=${Directory(_testRoot.exportsDir.path).listSync().map((e) => p.basename(e.path)).toList()})',
  );
}

/// ADV④ pair: [x] is a device RTC second *at/after* the Mac clock (the device
/// leads), so the old `id < takeStartSecond` carry bound would drop it. A stale
/// canonical export at X is removed: X never opens a sink in this case, and the
/// shared root may still hold an earlier case's bytes at that second. [idA]
/// only has to be a free path after X.
({int x, int idA}) _preStartIdPairAheadOfNow() {
  final nowSecond = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  for (var x = nowSecond + 2; x <= nowSecond + 6; x++) {
    final stale = File(_testRoot.exportPath(x));
    if (stale.existsSync()) stale.deleteSync();
    for (var a = x + 1; a <= x + 60; a++) {
      if (File(_testRoot.exportPath(a)).existsSync()) continue;
      return (x: x, idA: a);
    }
  }
  fail(
    'no free future device file id pair (now=$nowSecond, '
    'exports=${Directory(_testRoot.exportsDir.path).listSync().map((e) => p.basename(e.path)).toList()})',
  );
}

/// P 探针的 (X, P)：X 取“现在 - 1 s”一档，P 取“现在 + 2 s”一档。
///
/// 两者都在 App start 之前就写进 probe 清单（pre-start）；P 的设备 RTC
/// 超前 Mac，只有无 Mac 上界的 carry 才会保留它。P 比 X 新，所以 P 单页
/// 越过 live guard（当前 sink 是 X），拒绝只能来自退休 take 的 carry。
/// 两个 helper 会各自删除自己那一秒的陈旧 canonical `.opus`（共享
/// `_testRoot` 可能还留着前序用例的字节）。
({int x, int p}) _probeCarryPairNearNow() {
  final near = _preStartIdPairNearNow();
  final ahead = _preStartIdPairAheadOfNow();
  expect(
    ahead.x,
    greaterThan(near.x),
    reason: 'P must be newer than X for the live guard to let it through',
  );
  return (x: near.x, p: ahead.x);
}

/// ⑱ 的 Y：严格位于 [after] 与 [before] 之间的一个设备 fileId。
///
/// Y 必须比 live 的 X 新、又比 P 旧。共享 `_testRoot` 中这一秒可能已有
/// 前序用例写出的 canonical `.opus`；那些用例已经结束，删除它才能得到
/// 确定的 Y，且 Y 自身不会在断言里被当作旧导出。
int _freeDeviceFileIdBetween(int after, int before) {
  expect(
    before,
    greaterThan(after + 1),
    reason: 'need at least one free second strictly between X and P',
  );
  final candidate = after + 1;
  final stale = File(_testRoot.exportPath(candidate));
  if (stale.existsSync()) stale.deleteSync();
  return candidate;
}

/// The first device file id after [after] with no canonical export yet.
int _nextFreeDeviceFileId(int after) {
  for (var candidate = after + 1; candidate <= after + 20; candidate++) {
    if (!File(_testRoot.exportPath(candidate)).existsSync()) return candidate;
  }
  fail('no free device file id after $after');
}

/// Files currently in `exports/.quarantine` (empty when it does not exist).
List<File> _quarantineFiles() {
  final dir = Directory(p.join(_testRoot.exportsDir.path, '.quarantine'));
  if (!dir.existsSync()) return const <File>[];
  return dir.listSync().whereType<File>().toList()
    ..sort((a, b) => a.path.compareTo(b.path));
}

List<String> _quarantineNames() =>
    [for (final file in _quarantineFiles()) p.basename(file.path)];

/// Quarantine entries that name [fileId] (`<id>.quarantined-<token>-<us>...`).
List<File> _quarantineFilesFor(int fileId) => _quarantineFiles()
    .where((file) => p.basename(file.path).startsWith('$fileId.quarantined-'))
    .toList();

/// 等镜像文件真的写到 [expected] 字节（写队列可能落后于 bytesReceived）。
Future<void> _awaitExportBytes(int fileId, int expected) => _until(() {
  final file = File(_testRoot.exportPath(fileId));
  return file.existsSync() && file.lengthSync() == expected;
}, reason: 'canonical export reaches $expected B');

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

/// 私有的 take-identity journal（生产环境由容器内 Support 目录持有）。
Future<TakeIdentityStore> _identityStore() async {
  final dir = await Directory.systemTemp.createTemp('anker_late_identity_');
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

int _idCounter = 0;

/// 以“当前秒”为基准的设备 fileId（D3200 的 fileId 是整秒 RTC）。
int _deviceFileIdNearNow({int offsetSeconds = 0}) {
  final seconds = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  return seconds + offsetSeconds + _idCounter++;
}

int _deviceFileIdSecondsAgo(int seconds) =>
    _deviceFileIdNearNow(offsetSeconds: -seconds);

/// 取一个接近“现在 - 2 s”的设备 fileId，并避开本测试文件早先写出的导出
/// 文件（共享的 `_testRoot` 会让同一秒被前一个用例的 `.opus` 占用）。
///
/// `_deviceFileIdNearNow` 的单调计数器到这些用例时已把 id 推到更远的未来；
/// 这里优先用墙钟附近的空闲秒：先试 `now - 2`，被占用就向前挪（最多 2 s），
/// 再向后找。只要结果仍在 5 s 设备时钟容差内，RTC 门就会接受它——测试要
/// 验证的是 pre-start 账本，而不是 RTC 门。
int _deviceFileIdNearNowUnique() {
  final base = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 2;
  for (var delta = 0; delta <= 2; delta++) {
    if (!File(_testRoot.exportPath(base - delta)).existsSync()) {
      return base - delta;
    }
  }
  for (var delta = 1; delta <= 8; delta++) {
    if (!File(_testRoot.exportPath(base + delta)).existsSync()) {
      return base + delta;
    }
  }
  return base;
}

// ── fake BLE ─────────────────────────────────────────────────────────────

/// 只实现本文件用到的链路：回 1B/0E 清单页（带 currentTransport trailer）、
/// 回 1A/10 删除 ACK，并记录所有写入。没有设备、没有 socket。
class _LatePageBle extends FakeBleServiceBase {
  final List<List<int>> writes = <List<int>>[];

  /// 未显式 stage 时，1B/0E 应答使用的 entries / currentTransport。
  Map<int, int> listEntries = <int, int>{};
  int? listCurrentFileId;
  int? listCurrentDuration;

  /// 启动探针（device_info）的回答：默认“空闲”。
  bool probeRecording = false;

  /// 为 false 时对 device_info 请求完全不回答，让启动探针超时。
  /// 默认 true，保持其余用例的“probe 空闲”语义。
  bool answerProbe = true;

  /// 收到的 device_info 请求数（probe 已发出，可能不回答）。
  int probeRequests = 0;

  /// 为 true 时，每个 1B/0E 请求的清单页先扣住，直到
  /// [releaseNextListPage]。页按请求顺序与 [stageListPage] 配对。
  bool holdListReplies = false;

  final List<_ListPageSpec> _queuedPages = <_ListPageSpec>[];
  final List<_ListPageSpec> _heldPages = <_ListPageSpec>[];

  bool _closed = false;

  /// 预置下一张（或几张）请求应答页；未预置时退回 [stageList] 的自动页。
  void stageListPage({
    required Map<int, int> entries,
    int? currentFileId,
    int? currentDuration,
  }) {
    _queuedPages.add(
      _ListPageSpec(
        entries: Map<int, int>.from(entries),
        currentFileId: currentFileId,
        currentDuration: currentDuration,
      ),
    );
  }

  /// 已写出请求但还没释放的清单页数量。
  int get pendingListRequests => _heldPages.length;

  /// 释放最早一张被扣住的清单页。
  void releaseNextListPage() {
    if (_heldPages.isEmpty) {
      fail('releaseNextListPage() without a held list page');
    }
    final spec = _heldPages.removeAt(0);
    // 延后一帧：请求的 firstWriteDone 在这一拍之后才置位，提前投递的页
    // 会被 _handleFileListPage 当作上一代尾页丢掉。
    Timer.run(() => _emitListPage(spec));
  }

  void stageList({required int fileId, required int frames, int? duration}) {
    listEntries = {fileId: frames * OfflineFileEntry.listUnitsPerFrame};
    listCurrentFileId = fileId;
    listCurrentDuration = duration;
  }

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (_closed) return;
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    if (_isCmd(frame, RxCmd.deviceInfoType, RxCmd.deviceInfoId)) {
      probeRequests++;
      if (answerProbe) emitDeviceInfo(recording: probeRecording);
      return;
    }
    if (_isCmd(frame, RxCmd.transportTypeAlt, RxCmd.fileListId)) {
      final spec = _queuedPages.isNotEmpty
          ? _queuedPages.removeAt(0)
          : _ListPageSpec(
              entries: Map<int, int>.from(listEntries),
              currentFileId: listCurrentFileId,
              currentDuration: listCurrentDuration,
            );
      if (holdListReplies) {
        _heldPages.add(spec);
      } else {
        Timer.run(() => _emitListPage(spec));
      }
      return;
    }
    if (_isCmd(frame, RxCmd.transportType, RxCmd.deleteId)) {
      Timer.run(() {
        if (_closed || packetController.isClosed) return;
        emitDeleteAck();
      });
    }
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await packetController.close();
    await connectionController.close();
  }

  int get listRequests => writes
      .where((f) => _isCmd(f, RxCmd.transportTypeAlt, RxCmd.fileListId))
      .length;

  List<List<int>> get transportStarts => writes
      .where((f) => _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId))
      .toList();

  /// 只保留 realtimeFlag=1 的 1A/07（离线拉取也会写 1A/07 flag=0）。
  List<List<int>> get liveStarts => writes
      .where(
        (f) =>
            _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId) &&
            f.length >= 18 &&
            (f[17] & 0xFF) == 1,
      )
      .toList();

  List<List<int>> get deleteFrames => writes
      .where((f) => _isCmd(f, RxCmd.transportType, RxCmd.deleteId))
      .toList();

  void emitRecordStatus(int fileId) => _emit(
    _packet(RxCmd.transportType, RxCmd.recordStatusId, payload: u32Le(fileId)),
  );

  /// `0x18/0x82`：0=stop（带可选时长）、1=start/resume、2=pause。
  void emitStatus(int status, {int? durationSec}) {
    final payload = durationSec == null
        ? <int>[status]
        // 固件 04.92 实测形状：00 01 <duration u32 LE> 00 00 00 00。
        : <int>[status, 0x01, ...u32Le(durationSec), 0, 0, 0];
    _emit(_packet(RxCmd.audioType, RxCmd.audioControlId, payload: payload));
  }

  void emitSlice(int seq, {int fill = 0xbc}) {
    final raw = Uint8List(9 + 4 + 1 + 160);
    raw.setRange(9, 13, u32Le(seq));
    raw[13] = 0;
    for (var i = 14; i < raw.length; i++) {
      raw[i] = i == 14 ? fill : 0;
    }
    _emit(_packet(RxCmd.transportType, RxCmd.fileSliceId, raw: raw));
  }

  void emitFileDone() => _emit(_packet(RxCmd.transportType, RxCmd.fileDoneId));

  /// 66 B device_info；`raw[59]` 是录音状态位。启动探针只认这种完整帧。
  void emitDeviceInfo({required bool recording}) {
    final raw = Uint8List(66);
    raw[9] = 0; // connectStatus
    raw[10] = 8; // battery raw
    raw[11] = 1; // charging
    raw[59] = recording ? 1 : 0;
    _emit(_packet(RxCmd.deviceInfoType, RxCmd.deviceInfoId, raw: raw));
  }

  /// 未经请求的 1A/0E 单页（不经过 1B/0E 清单代次）。
  ///
  /// 注意是 `0x1A/0x0E`（transportType），不是请求/应答用的 `0x1B/0x0E`：
  /// 前者条目是 8 B（fileId + size），后 8 B 是 currentTransport trailer。
  void emitSinglePage({
    required int fileId,
    required int frames,
    int? duration,
  }) {
    final data = ByteData(2 + 8 + 8);
    data.setUint16(0, 1, Endian.little);
    data.setUint32(2, fileId, Endian.little);
    data.setUint32(
      6,
      frames * OfflineFileEntry.listUnitsPerFrame,
      Endian.little,
    );
    data.setUint32(10, fileId, Endian.little);
    data.setUint32(14, duration ?? 0, Endian.little);
    _emit(
      _packet(
        RxCmd.transportType,
        RxCmd.fileListId,
        payload: data.buffer.asUint8List(),
      ),
    );
  }

  void emitDeleteAck() => _emit(_packet(RxCmd.transportType, RxCmd.deleteId));

  /// 完整 1B/0E 页：entries（每条 12 B）+ currentTransport trailer（8 B）。
  void _emitListPage(_ListPageSpec spec) {
    if (_closed || packetController.isClosed) return;
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: RxCmd.transportTypeAlt,
        cmdId: RxCmd.fileListId,
        payload: _pageBytes(
          entries: spec.entries,
          currentFileId: spec.currentFileId,
          currentDuration: spec.currentDuration,
        ),
      ),
    );
  }

  Uint8List _pageBytes({
    required Map<int, int> entries,
    required int? currentFileId,
    required int? currentDuration,
  }) {
    final data = ByteData(2 + entries.length * 12 + 8);
    data.setUint16(0, entries.length, Endian.little);
    var offset = 2;
    for (final entry in entries.entries) {
      data.setUint32(offset, entry.key, Endian.little);
      offset += 4;
      data.setUint32(offset, entry.key + 1, Endian.little);
      offset += 4;
      data.setUint32(offset, entry.value, Endian.little);
      offset += 4;
    }
    data.setUint32(offset, currentFileId ?? 0, Endian.little);
    data.setUint32(offset + 4, currentDuration ?? 0, Endian.little);
    return data.buffer.asUint8List();
  }

  void _emit(DecodedPacket packet) {
    if (_closed || packetController.isClosed) return;
    packetController.add(packet);
  }
}

/// 一张 1B/0E 应答页：entries + currentTransport trailer。
class _ListPageSpec {
  const _ListPageSpec({
    required this.entries,
    this.currentFileId,
    this.currentDuration,
  });

  final Map<int, int> entries;
  final int? currentFileId;
  final int? currentDuration;
}

DecodedPacket _packet(
  int cmdType,
  int cmdId, {
  Uint8List? raw,
  List<int> payload = const [],
}) => DecodedPacket(
  raw: raw ?? Uint8List(0),
  statusByte: 1,
  cmdType: cmdType,
  cmdId: cmdId,
  payload: payload is Uint8List ? payload : Uint8List.fromList(payload),
);

bool _isCmd(List<int> frame, int type, int id) =>
    frame.length >= 7 && frame[5] == type && frame[6] == id;

int _startFileId(List<int> frame) => readU32Le(Uint8List.fromList(frame), 13);

int _startRealtimeFlag(List<int> frame) => frame[17] & 0xFF;
