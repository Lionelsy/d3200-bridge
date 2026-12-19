// 清单代的 suspect 粘性 / 删除证据 / in-flight live-start guard。
//
// 覆盖两类场景：
//   ① 被 `_pageFitsCurrentTake` 拒绝的页让 run.suspect 保留；同一代以
//      `complete` 收尾后 snapshot.suspect 仍为 true。可观测契约：
//      `_lastFreshInventory` 不发布该代（没有公开的 snapshot getter，
//      `debugLastFreshInventory` 是只读测试探针）。随后一个干净代次仍能
//      正常发布，证明“为 null”不是探针失效。
//   ② 被拒页不进入 `_lastFreshInventory`：不会覆盖上一代干净清单，也不会
//      成为 pre-start 删除 drain 的 manifest 证据；但该页的行仍并入
//      `files`（Files tab 行为不变）。
//   ③ B 已发出 1A/07（in-flight、尚未 active）时，一张命名更旧文件 A 的
//      无请求 1A/0E 单页不得排队；B live 后队列里没有 A，B 的 sink 不被
//      supersede。
//   ④ in-flight B 的 1A/07 以失败/超时结束时，inner/outer finally 必须清
//      掉 in-flight guard；此后 A（fileId < B）仍能自救开流。
//   ⑤ 旧 take 的 in-flight 目标与新 take 是同一个 fileId 时，去重必须按
//      (fileId, token) 成对：新 take 的请求不能被旧目标的 no-op 吞掉；
//      旧尝试失败后仍必须启动同一个 id。
//   ⑤b 旧尝试**成功**时，它的 1A/07/session 身份必须是请求时固定的旧
//      token（旧 attemptToken），不能写成新 take 的 token；新 take 排队的
//      请求仍能以新 token 启动同一个 fileId。可观测契约是
//      `realtimeState.takeToken` 的有序边沿与两条 1A/07。
//   ⑥ `stopRecord` + status 0 把 in-flight 尝试 tombstone 后，queued/
//      in-flight 必须清干净，新 take 的单页仍能自救开流。
//
// 为保持本文件自包含（`device_take_late_page_test.dart` 的 `_LatePageBle`
// 是私有类，测试文件之间不能 import），fake 只实现本文件用到的链路，并
// 复用 `test/support/fake_ble_service_base.dart` 与 `app_test_root.dart`。
// ⑤ 需要把旧尝试的 in-flight 窗口拉长到跨过一次 status 0 和一次 App start：
// 扣住 1A/07 写会触发 WireArbiter 的 2 s 超时并断链，因此 fake 改为扣住
// ECDH 握手应答（导线保持空闲），再用真实的 DeviceCrypto 完成握手。
//
// 不能离线断言的部分：
//   - 真实 BLE 上设备是否在按键开始后补发 1A06 / 推 1A/0E，以及 1A/0E
//     trailer 的 currentTransport 语义；
//   - 生产 WireArbiter 的 streaming deadline（10 s）一旦在线上超时，会
//     触发 onFatal 断链；断链侧 guard 清理与“同链路自救”不在本文件覆盖，
//     本文件的“超时”指启动尝试以 TimeoutException 结束、未进入 live。
//   - 真实 D3200 是否会在两次 take 之间复用同一个 fileId、以及复用时的
//     1A06/清单时序；⑤/⑥ 只锁控制器的 token 作用域，不证明设备行为。
//   - 删除确认 UI 的最终展示（本文件只断言 `_lastFreshInventory` 这个
//     manifest 证据输入，不跑完整删除 ladder）。

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/crypto/device_crypto.dart';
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
    _testRoot = await installAppTestRoot('anker_file_list_suspect_');
    // 守卫：PcmTap 只在 FLUTTER_TEST 下跳过 17890。
    expect(
      Platform.environment['FLUTTER_TEST'],
      'true',
      reason: 'refusing to run without the 17890 bind guard',
    );
    // 不碰开发者真实的 app_settings.json（其它测试文件可能并行）。
    settingsDir = await Directory.systemTemp.createTemp(
      'anker_file_list_suspect_settings_',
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

  // ── ① complete 的 suspect 代次不得发布 fresh inventory ────────────────

  test('① 被 page-fit 拒绝的页让 run 保持 suspect：complete 后不发布 '
      '_lastFreshInventory', () async {
    // 先取 A 再取 B：`_deviceFileIdNearNow` 每次自增，反过来取会让
    // offsetSeconds 的差被计数器吃掉，A 与 B 可能相等。
    final idA = _deviceFileIdNearNow(offsetSeconds: 1);
    final idB = _deviceFileIdNearNow(offsetSeconds: 2);
    expect(idA, lessThan(idB));
    final ble = _SuspectBle();
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    ble.emitRecordStatus(idB);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == idB,
      reason: 'device take B live',
    );
    expect(ble.liveStarts, hasLength(1));
    expect(
      c.debugLastFreshInventory,
      isNull,
      reason: 'the live-entry path must not have published an inventory yet',
    );

    // 这个进程的第一个完整清单代次就含一张被拒页（live B，trailer 命名 A）。
    // 页本身仍是 complete（单页、非 10 条分页），因此正是旧实现会在
    // `_finishFileListRun` 里把 run.suspect 覆盖成 false 的路径。
    ble.stageListPage(
      entries: {idA: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: idA,
      currentDuration: 30,
    );
    await c.refreshDeviceFiles();

    // 行的合并行为不变：Files tab 仍能看到被拒页里的行。
    expect(
      c.files.map((file) => file.fileId),
      contains(idA),
      reason: 'a rejected page is still merged into the inventory rows',
    );
    // complete 由 deviceLibraryLoaded 证明；suspicion 由“没有发布为 fresh
    // manifest”证明（snapshot.suspect 本身没有公开 getter）。
    expect(c.deviceLibraryLoaded, isTrue);
    expect(c.deviceLibraryLoadFailed, isFalse);
    expect(
      c.debugLastFreshInventory,
      isNull,
      reason:
          'a complete generation that rejected a page must stay suspect and '
          'must not become pre-start delete evidence',
    );
    await _quiet(const Duration(milliseconds: 80));
    expect(
      ble.liveStarts,
      hasLength(1),
      reason: 'the rejected page must not kick a second stream',
    );
    expect(_startFileId(ble.liveStarts.single), idB);
    expect(c.realtimeState.active, isTrue);
    expect(c.realtimeState.fileId, idB);
    expect(
      File(_testRoot.exportPath(idA)).existsSync(),
      isFalse,
      reason: 'no local sink may be opened for the rejected page',
    );

    // 对照：干净代次（trailer 就是 live B）必须发布，证明上面的 null 不是
    // 探针永久失效或所有清单都被一刀切标 suspect。
    ble.stageListPage(
      entries: {idB: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: idB,
      currentDuration: 30,
    );
    await c.refreshDeviceFiles();
    final clean = c.debugLastFreshInventory;
    expect(clean, isNotNull, reason: 'a fit generation must publish evidence');
    expect(clean!.suspect, isFalse);
    expect(clean.fileIds, [idB]);
  });

  // ── ② 被拒页不得覆盖上一代干净 fresh inventory ───────────────────────

  test('② 被拒页不进入 _lastFreshInventory：不覆盖上一代干净清单', () async {
    // 先取 A 再取 B，保证 A < B 且 A 不是 live B。
    final idA = _deviceFileIdNearNow(offsetSeconds: 1);
    final idB = _deviceFileIdNearNow(offsetSeconds: 2);
    expect(idA, lessThan(idB));
    final ble = _SuspectBle();
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    ble.emitRecordStatus(idB);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == idB,
      reason: 'device take B live',
    );

    // 先发布一代干净清单：trailer == live B，页与 take 匹配。
    ble.stageListPage(
      entries: {idB: 4 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: idB,
      currentDuration: 40,
    );
    await c.refreshDeviceFiles();
    final before = c.debugLastFreshInventory;
    expect(before, isNotNull, reason: 'the clean generation must be evidence');
    expect(before!.suspect, isFalse);
    expect(before.fileIds, [idB]);

    // 再让一代 complete 的清单命名旧 A。修复后 run.suspect 粘住：这一代
    // 既不发布 fresh inventory，也不能把上一代干净清单清空/替换。
    ble.stageListPage(
      entries: {idA: 5 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: idA,
      currentDuration: 50,
    );
    await c.refreshDeviceFiles();

    expect(
      c.files.map((file) => file.fileId),
      contains(idA),
      reason: 'the rejected page is still merged into the rows',
    );
    final after = c.debugLastFreshInventory;
    expect(
      after,
      isNotNull,
      reason:
          'the previous clean generation must survive: a suspect run may not '
          'replace it with null',
    );
    expect(after!.suspect, isFalse);
    expect(after.fileIds, [
      idB,
    ], reason: 'the rejected page A must never enter fresh inventory');
    expect(after.fileIds, isNot(contains(idA)));
    expect(
      after.startedAtElapsed,
      before.startedAtElapsed,
      reason: 'the evidence generation must be exactly the previous clean one',
    );
    await _quiet(const Duration(milliseconds: 80));
    expect(
      ble.liveStarts,
      hasLength(1),
      reason: 'a suspect generation must not kick the stale file',
    );
    expect(_startFileId(ble.liveStarts.single), idB);
    expect(c.realtimeState.active, isTrue);
    expect(c.realtimeState.fileId, idB);
    expect(File(_testRoot.exportPath(idA)).existsSync(), isFalse);
  });

  // ── ③ in-flight B 不能被旧单页排队顶掉 ───────────────────────────────

  test('③ B 已发起 live 但未 active：旧单页 A 不排队，B live 后不被顶掉', () async {
    // 两个 RTC 都落在 take 起点（含 skew）之后，A < B；这样 A 不是
    // 时间门/背景文件保护能挡的对象，只有 in-flight guard 能拒绝它。
    final idA = _deviceFileIdNearNow(offsetSeconds: 1);
    final idB = _deviceFileIdNearNow(offsetSeconds: 3);
    expect(idA, lessThan(idB));
    final ble = _SuspectBle();
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    // 冷启动：status 1 不带 fileId，autoRealtime 清单页也不带 trailer，
    // 所以 take 已开始、尚未 live，且 cold arm 还在。
    ble.stageListPage(entries: const {}, currentFileId: null);
    ble.emitStatus(1);
    await _until(
      () => ble.listRequests >= 1,
      reason: 'status 1 arms the cold-start inventory fallback',
    );
    // 等这代 autoRealtime 清单真正收尾：单页只有在没有活动 run 时才会
    // 进入 `_kickRealtimeFromFileList`。
    await _until(
      () => c.deviceLibraryLoaded,
      reason: 'the cold-start inventory generation completed',
    );
    expect(c.recording, isTrue);
    expect(c.realtimeState.active, isFalse);
    expect(ble.liveStarts, isEmpty);

    // 单页 B：唯一的自救入口，1A/07 被扣在 in-flight。
    ble.holdLiveStartWrites = true;
    ble.emitSinglePage(fileId: idB, frames: 3, duration: 15);
    await _until(
      () => ble.heldLiveStarts == 1,
      reason: 'B live-start write is in flight',
    );
    expect(
      c.realtimeState.active,
      isFalse,
      reason: 'the write is held, so the stream is not active yet',
    );

    // B 还没 active 时，旧单页 A 到达。guard 必须已经看得到 in-flight B，
    // 在 `_requestLiveStart(A)` 之前就拒绝；否则 A 会排进 runner，等 B
    // live 后立刻把 B supersede 掉。
    ble.emitSinglePage(fileId: idA, frames: 2, duration: 10);
    // 单页处理器先同步写 `files` 再调用 `_kickRealtimeFromFileList`；
    // 等 A 出现在 files 里，证明这张页确实是在 B 的写入被扣住期间被处理
    // 的，而不是 release 之后才到达。
    await _until(
      () => c.files.any((file) => file.fileId == idA),
      reason: 'the stale single page is handled while B is in flight',
    );
    expect(c.realtimeState.active, isFalse);
    expect(
      ble.liveStarts,
      hasLength(1),
      reason: 'A must not be queued behind the in-flight B start',
    );

    ble.releaseLiveStart();
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == idB,
      reason: 'B goes live after its held 1A/07 is released',
    );
    // 给“如果 A 被错误排队”留出 runner 消费队列的时间。
    await _quiet(const Duration(milliseconds: 150));

    expect(
      ble.liveStarts,
      hasLength(1),
      reason: 'only B may own the wire; a queued A would start a second stream',
    );
    expect(_startFileId(ble.liveStarts.single), idB);
    expect(c.realtimeState.active, isTrue);
    expect(c.realtimeState.fileId, idB);
    expect(
      File(_testRoot.exportPath(idA)).existsSync(),
      isFalse,
      reason: 'no sink may be opened for the queued stale A',
    );

    // 后续切片仍写进 B，证明 live sink 没有被旧单页切走。
    ble.emitSlice(0);
    await _until(
      () => c.realtimeState.bytesReceived == _frameBytes,
      reason: 'the post-release slice is appended to B',
    );
    await _awaitExportBytes(idB, _frameBytes);
    expect(File(_testRoot.exportPath(idB)).lengthSync(), _frameBytes);
  });

  // ── ④ in-flight 失败/超时/stop 后 guard 清理、自救仍可用 ─────────────

  test('④ in-flight B 的 1A/07 写入失败后：guard 清理，旧 A 仍能自救', () async {
    await _expectGuardCleanupAndRescue(
      StateError('injected live-start write failure'),
    );
  });

  test('④b in-flight B 的 1A/07 以超时结束后：guard 清理，旧 A 仍能自救', () async {
    await _expectGuardCleanupAndRescue(
      TimeoutException('injected live-start write timeout'),
    );
  });

  // ── ⑤ 跨 take 的同 fileId：去重必须按 (fileId, token) 成对 ──────────
  //
  // 旧 take 的 1A/07 停在 ECDH 握手时，runner 仍被它占用、in-flight 目标
  // 记录为 (X, 旧 token)。新 take 随后要启动同一个 X：若去重只比较 fileId，
  // 这张页会被当成 no-op 吞掉，旧尝试失败后没有任何排队请求，新的 take
  // 永远开不了流。旧 in-flight id 会被记入新 take 的 preStart，所以这里
  // 用 App take（`_coldTakePageMayKick` 对 `_appTake` 直接放行）把 X 作为
  // 无请求单页交给 `_kickRealtimeFromFileList`，真正走到去重谓词。
  // 注意：本用例只锁定 drain 时记录并用于去重的 (fileId, attemptToken) 对，
  // 旧尝试以失败结束、不产生 live 身份。旧尝试**成功**时的身份绑定由 ⑤b
  // 覆盖：它的 1A/07/session 必须写请求时固定的旧 token，而不是启动完成时
  // 的新 `_takeToken`。

  test('⑤ 旧 take 的 in-flight 同 fileId 不吞新 take 的启动请求（按 token '
      '区分）', () async {
    final idX = _deviceFileIdNearNow(offsetSeconds: 3);
    final ble = _SuspectBle();
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    // 场景 1：设备按键冷启动。autoRealtime 页不带 trailer，所以 take 已开始、
    // 尚未 live，冷启动 arm 仍在。
    ble.stageListPage(entries: const {}, currentFileId: null);
    ble.emitStatus(1);
    await _until(
      () => ble.listRequests >= 1 && c.deviceLibraryLoaded,
      reason: 'cold-start inventory completes',
    );
    final oldTake = store.takes.firstWhere(
      (take) =>
          take.owner == TakeOwner.device && take.phase == TakePhase.starting,
    );
    expect(oldTake.token, lessThan(0), reason: 'a device-key token');
    expect(c.recording, isTrue);
    expect(c.realtimeState.active, isFalse);

    // 冷启动的 X 启动停在 ECDH：in-flight 已记录，但导线没有被占住，status 0、
    // App start 和后续单页都能正常处理。用写线扣住 1A/07 会触发 2 s 写超时
    // 并断链，无法把 in-flight 窗口拉长到这个场景需要的长度。
    c.encryptReady = false;
    ble.emitSinglePage(fileId: idX, frames: 3, duration: 15);
    await _until(
      () => ble.encryptHandshakeRequested,
      reason: "the old take's live start is held at the ECDH handshake",
    );
    expect(c.realtimeState.active, isFalse);
    expect(ble.liveStarts, isEmpty);
    expect(c.realtimeState.bytesReceived, 0);

    // 设备按键停止该 take；旧启动仍在 in-flight。
    ble.emitStatus(0, durationSec: 15);
    await _until(() => !c.recording, reason: 'the recording stops');
    await _until(() => ble.listRequests >= 2, reason: 'status0 inventory');
    await _quiet(const Duration(milliseconds: 120));

    // 场景 2：App 启动。清空 `files`，X 不在该 take 的 preStart 里；App take 让
    // 冷启动门直接放行这张单页。
    c.files = const [];
    expect(await c.startRecord(), isTrue, reason: 'App take starts');
    final newTake = store.takes.firstWhere(
      (take) => take.owner == TakeOwner.app && take.phase == TakePhase.starting,
    );
    expect(newTake.token, greaterThan(0), reason: 'an App take token');
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);

    // 单页 X 在旧尝试仍 in-flight 时到达：它必须被处理（行并入 files），
    // 但不能被 (fileId, token) 去重吞掉；runner 忙，只能先排队。
    ble.emitSinglePage(fileId: idX, frames: 3, duration: 15);
    await _until(
      () => c.files.any((file) => file.fileId == idX),
      reason: 'the single page is handled while the old attempt is in flight',
    );
    await _quiet(const Duration(milliseconds: 80));
    expect(
      ble.liveStarts,
      isEmpty,
      reason:
          'the queued request must not write while the old attempt owns '
          'the runner',
    );
    expect(c.realtimeState.active, isFalse);

    // 释放握手：旧尝试真正写 1A/07（被扣住），再以失败结束。
    ble.holdLiveStartWrites = true;
    ble.releaseEncryptHandshake();
    await _until(
      () => ble.heldLiveStarts == 1,
      reason: "the old attempt writes its 1A/07 after the handshake",
    );
    expect(c.realtimeState.active, isFalse);
    ble.releaseLiveStart(
      fail: true,
      error: TimeoutException('injected old-take live-start failure'),
    );

    // 旧尝试失败清掉 in-flight 后，排队的请求必须启动同一个 X；如果去重
    // 只比较 fileId，队列里什么都没有，这里会超时。
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == idX,
      timeout: const Duration(seconds: 5),
      reason: 'the new take starts the same file after the old attempt settles',
    );
    expect(
      c.realtimeState.takeToken,
      newTake.token,
      reason: 'the live sink belongs to the new take, not the old token',
    );
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    expect(
      ble.liveStarts.map(_startFileId).toList(),
      [idX, idX],
      reason:
          'exactly the old failed attempt and the new take start the same '
          'id; the new take request is not swallowed as a no-op',
    );
    // 新 take 从 0 字节重新打开同一个 id；旧尝试失败的 0 字节产物不能
    // 混进这个 sink。
    expect(c.realtimeState.bytesReceived, 0);
    await _awaitExportBytes(idX, 0);
    await _feed(c, ble, const [0]);
    await _awaitExportBytes(idX, _frameBytes);
    expect(File(_testRoot.exportPath(idX)).lengthSync(), _frameBytes);
  });

  // ── ⑤b 旧尝试成功：身份必须写旧 token，新 take 仍能启动同一个 id ──────
  //
  // ⑤ 让旧尝试以失败结束，所以它不会产生 live 会话身份；本用例让旧尝试
  // 在 status 0 和一次 App start 之后**成功**释放。修复前 `_liveStartIdentity`
  // 在 attempt 完成时才读当前 `_takeToken`，旧 1A/07 会写成新 take 的
  // token；新 take 排队的请求随后命中 stream 的 already-streaming/同 token
  // 兼容路径被吞掉，只剩一条 1A/07。修复后旧尝试以旧 token 开流，新 take
  // 再以自己的 token 接管同一个 fileId。
  //
  // 这里不断言旧 token 的 journal phase：status 0 已把它记为 finalized，
  // 之后的 live 写入会被 store 的 phase rank 拒绝（fail-closed）。本用例的
  // 可观测契约是 `realtimeState.takeToken` 的有序边沿与两次 1A/07。

  test('⑤b 旧尝试成功时必须写自己的旧 token；同 fileId 的新 take 不被吞',
      () async {
    final idX = _deviceFileIdNearNow(offsetSeconds: 3);
    final ble = _SuspectBle();
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    // 场景 1：设备按键冷启动；autoRealtime 页不带 trailer。
    ble.stageListPage(entries: const {}, currentFileId: null);
    ble.emitStatus(1);
    await _until(
      () => ble.listRequests >= 1 && c.deviceLibraryLoaded,
      reason: 'cold-start inventory completes',
    );
    final oldTake = store.takes.firstWhere(
      (take) =>
          take.owner == TakeOwner.device && take.phase == TakePhase.starting,
    );
    expect(oldTake.token, lessThan(0), reason: 'a device-key token');
    expect(c.recording, isTrue);
    expect(c.realtimeState.active, isFalse);

    // 冷启动的 X 启动停在 ECDH：in-flight 已记录，导线保持空闲。
    c.encryptReady = false;
    ble.emitSinglePage(fileId: idX, frames: 3, duration: 15);
    await _until(
      () => ble.encryptHandshakeRequested,
      reason: "the old take's live start is held at the ECDH handshake",
    );
    expect(ble.liveStarts, isEmpty);

    // 该 take 在旧启动仍 in-flight 时停止。
    ble.emitStatus(0, durationSec: 15);
    await _until(() => !c.recording, reason: 'the recording stops');
    await _until(() => ble.listRequests >= 2, reason: 'status0 inventory');
    await _quiet(const Duration(milliseconds: 120));

    // 场景 2：App 启动。X 不在该 take 的 pre-start 里；App take 让冷启动门放行
    // 这张单页，真正走到 `_requestLiveStart` 的去重/in-flight guard。
    c.files = const [];
    expect(await c.startRecord(), isTrue, reason: 'App take starts');
    final newTake = store.takes.firstWhere(
      (take) => take.owner == TakeOwner.app && take.phase == TakePhase.starting,
    );
    expect(newTake.token, greaterThan(0), reason: 'an App take token');
    expect(c.recording, isTrue);

    // 单页 X 在旧尝试仍 in-flight 时到达：行并入 files，请求排在 runner
    // 队列里；旧尝试仍拥有导线。
    ble.emitSinglePage(fileId: idX, frames: 3, duration: 15);
    await _until(
      () => c.files.any((file) => file.fileId == idX),
      reason: 'the single page is handled while the old attempt is in flight',
    );
    await _quiet(const Duration(milliseconds: 80));
    expect(
      ble.liveStarts,
      isEmpty,
      reason: 'the queued new-take request must not write before the old '
          'attempt settles',
    );
    expect(c.realtimeState.active, isFalse);

    // 记录 X 上按时间顺序出现的 live token 边沿。监听器在释放握手前挂上，
    // 这样旧尝试的 live 边沿与新 take 的边沿都不会漏。
    final edges = <int?>[];
    void onChange() {
      final s = c.realtimeState;
      if (!s.active || s.fileId != idX) return;
      if (edges.isEmpty || edges.last != s.takeToken) edges.add(s.takeToken);
    }

    c.addListener(onChange);
    addTearDown(() => c.removeListener(onChange));

    // 释放握手：旧尝试真正写 1A/07 并进入 live。
    ble.releaseEncryptHandshake();
    await _until(
      () => edges.isNotEmpty,
      timeout: const Duration(seconds: 5),
      reason: 'the old attempt goes live on X',
    );
    expect(
      edges.first,
      oldTake.token,
      reason: 'the old 1A/07/session identity must be the attempt token it '
          'was requested with, never the take that replaced it',
    );

    // 旧尝试成功后，排队的请求必须用新 token 接管同一个 X（fresh：
    // 旧字节留在 quarantine），而不是被当成“已经在同一会话”吞掉。
    await _until(
      () =>
          c.realtimeState.active &&
          c.realtimeState.fileId == idX &&
          c.realtimeState.takeToken == newTake.token,
      timeout: const Duration(seconds: 5),
      reason: 'the new take starts the same file under its own token',
    );
    expect(
      edges,
      [oldTake.token, newTake.token],
      reason: 'exactly two ordered identities: old attempt, then new take',
    );
    expect(
      ble.liveStarts.map(_startFileId).toList(),
      [idX, idX],
      reason: 'both the old attempt and the new take write their own 1A/07',
    );
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);

    // 新 take 从 0 字节重新打开同一个 id；旧尝试没有字节，不会混进新 sink。
    expect(c.realtimeState.bytesReceived, 0);
    await _awaitExportBytes(idX, 0);
    await _feed(c, ble, const [0]);
    await _awaitExportBytes(idX, _frameBytes);
    expect(File(_testRoot.exportPath(idX)).lengthSync(), _frameBytes);
  });

  // ── ⑥ stop 之后的 in-flight：guard 清理，新 take 仍能自救 ───────────
  //
  // `stopRecord` 会清 queued/in-flight 并递增 generation；旧尝试在握手完成
  // 后必须被 tombstone（不得再写 1A/07），随后新 take 的单页仍能正常开流。
  // 用 device-key status 0 结束旧 take，模拟设备按键停止。

  test('⑥ in-flight 启动被 stop 取消后，新 take 的单页仍能自救开流', () async {
    final idA = _deviceFileIdNearNow(offsetSeconds: 1);
    final idB = _deviceFileIdNearNow(offsetSeconds: 3);
    expect(idA, lessThan(idB));
    final ble = _SuspectBle();
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    ble.stageListPage(entries: const {}, currentFileId: null);
    ble.emitStatus(1);
    await _until(
      () => ble.listRequests >= 1 && c.deviceLibraryLoaded,
      reason: 'the old take cold-starts',
    );

    // B 的启动停在 ECDH，in-flight 已记录。
    c.encryptReady = false;
    ble.emitSinglePage(fileId: idB, frames: 3, duration: 15);
    await _until(
      () => ble.encryptHandshakeRequested,
      reason: 'B live-start is in flight',
    );

    // App stop 先取消队列/in-flight；status 0 再结束 take。
    await c.stopRecord();
    ble.emitStatus(0, durationSec: 15);
    await _until(() => !c.recording, reason: 'the stop ends the old take');
    await _until(() => ble.listRequests >= 2, reason: 'status0 inventory');
    await _quiet(const Duration(milliseconds: 100));

    // 新 take：设备按键 status 1（无 fileId）。此刻 recording 已再次为 true，
    // 旧尝试如果只靠 recording 门是拦不住的；必须由 stopRecord 递增的
    // `_liveStartGeneration` 把它 tombstone。
    final inventoryBefore = c.debugLastFreshInventory?.startedAtElapsed;
    ble.emitStatus(1);
    await _until(() => c.recording, reason: 'the new device take starts');

    // 释放握手：新 take 的 autoRealtime 请求与旧尝试同时恢复。旧尝试必须被
    // generation tombstone，不再写 1A/07；清单请求正常发出并收尾。
    ble.releaseEncryptHandshake();
    await _until(
      () => ble.listRequests >= 3,
      reason: 'new take inventory is on the wire',
    );
    await _until(
      () => c.debugLastFreshInventory?.startedAtElapsed != inventoryBefore,
      reason: 'the new take inventory generation completes',
    );
    await _until(
      () => c.pendingWireWrites == 0,
      reason: 'the resumed old attempt writes nothing',
    );
    expect(
      ble.liveStarts,
      isEmpty,
      reason: 'a stopped in-flight attempt must not open B',
    );
    expect(c.realtimeState.active, isFalse);

    ble.emitSinglePage(fileId: idA, frames: 2, duration: 10);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == idA,
      reason: 'A self-rescues after the stopped in-flight take',
    );
    expect(ble.liveStarts.map(_startFileId).toList(), [idA]);
    expect(c.realtimeState.bytesReceived, 0);
    await _feed(c, ble, const [0, 1]);
    await _awaitExportBytes(idA, 2 * _frameBytes);
    expect(File(_testRoot.exportPath(idA)).lengthSync(), 2 * _frameBytes);
    expect(
      File(_testRoot.exportPath(idB)).existsSync(),
      isFalse,
      reason: 'the stopped attempt never opened B',
    );
  });
}

/// 冷启动 → 扣住 B 的 1A/07 → 以 [failure] 结束该尝试 → 旧 A 自救。
///
/// A 的 fileId 比 B 小，因此只要 in-flight guard 泄漏，`fileId < guard`
/// 就会永久挡住 A；用例会超时而不是“碰巧通过”。
Future<void> _expectGuardCleanupAndRescue(Object failure) async {
  final idA = _deviceFileIdNearNow(offsetSeconds: 1);
  final idB = _deviceFileIdNearNow(offsetSeconds: 3);
  expect(idA, lessThan(idB));
  final ble = _SuspectBle();
  final store = await _identityStore();
  final c = _controller(ble, store: store);

  ble.stageListPage(entries: const {}, currentFileId: null);
  ble.emitStatus(1);
  await _until(
    () => ble.listRequests >= 1,
    reason: 'status 1 arms the cold-start inventory fallback',
  );
  // 同 ③：等 autoRealtime 清单收尾，否则无请求单页会被活动 run 吞掉。
  await _until(
    () => c.deviceLibraryLoaded,
    reason: 'the cold-start inventory generation completed',
  );
  expect(c.recording, isTrue);
  expect(c.realtimeState.active, isFalse);

  ble.holdLiveStartWrites = true;
  ble.emitSinglePage(fileId: idB, frames: 3, duration: 15);
  await _until(
    () => ble.heldLiveStarts == 1,
    reason: 'B live-start write is in flight',
  );
  expect(c.realtimeState.active, isFalse);

  ble.releaseLiveStart(fail: true, error: failure);
  await _until(
    () => c.realtimeState.finalizeReason == 'start_failed',
    reason: 'the failed start publishes its start_failed final',
  );
  // start_failed final 在 drain 的 finally 之前发布；留出 microtask 时间让
  // `_liveStartInFlightFileId/_Token` 与 `_liveStartRunning` 清干净。
  await _quiet(const Duration(milliseconds: 120));
  expect(c.realtimeState.active, isFalse);

  // 失败不消耗自救面：A 仍是同一 take、RTC 与 take 起点兼容、且不在
  // preStartIds 里。若 guard 泄漏，A < B 会被 `fileId < guard` 拒绝。
  ble.emitSinglePage(fileId: idA, frames: 2, duration: 10);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == idA,
    reason: 'A self-rescues after the failed in-flight start is cleaned up',
  );

  expect(ble.liveStarts.map(_startFileId).toList(), [
    idB,
    idA,
  ], reason: 'the failed B attempt is followed by exactly one A start');
  await _feed(c, ble, const [0]);
  await _awaitExportBytes(idA, _frameBytes);
  expect(File(_testRoot.exportPath(idA)).lengthSync(), _frameBytes);
  expect(
    File(_testRoot.exportPath(idB)).existsSync(),
    isFalse,
    reason: 'the failed B start must not leave a publishable export behind',
  );
}

// ── controller / fake 装配 ───────────────────────────────────────────────

RecorderController _controller(_SuspectBle ble, {TakeIdentityStore? store}) {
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
  _SuspectBle ble,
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
  final dir = await Directory.systemTemp.createTemp(
    'anker_file_list_suspect_identity_',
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

int _idCounter = 0;

/// 以“当前秒”为基准的设备 fileId（D3200 的 fileId 是整秒 RTC）。
int _deviceFileIdNearNow({int offsetSeconds = 0}) {
  final seconds = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  return seconds + offsetSeconds + _idCounter++;
}

// ── fake BLE ─────────────────────────────────────────────────────────────

/// 只实现本文件用到的链路：回 1B/0E 清单页（带 currentTransport trailer）、
/// 回 device_info 启动探针、写 1A/07 启动实时流（可扣住/注入失败）、
/// 可扣住 ECDH 握手应答，并记录所有写入。
///
/// `device_take_late_page_test.dart` 的 `_LatePageBle` 是私有类；这里保留
/// 同一形状的最小副本，避免跨测试文件 import 私有符号。
class _SuspectBle extends FakeBleServiceBase {
  final List<List<int>> writes = <List<int>>[];

  /// 未显式 stage 时，1B/0E 应答使用的 entries / currentTransport。
  Map<int, int> listEntries = <int, int>{};
  int? listCurrentFileId;
  int? listCurrentDuration;

  final List<_ListPageSpec> _queuedPages = <_ListPageSpec>[];
  bool _closed = false;

  /// 为 true 时，realtimeFlag=1 的 1A/07 在 writeCommand 里等待
  /// [releaseLiveStart]，把控制器保持在“已请求、未 active”的 in-flight
  /// 窗口。
  bool holdLiveStartWrites = false;

  /// 已被扣住的 1A/07 数量（帧在等待前已计入 [writes]）。
  int heldLiveStarts = 0;

  Completer<void>? _liveStartGate;
  Object? _heldLiveStartError;

  /// 启动探针（`device_info`）的录音位：默认空闲，App start 才能建立
  /// `_AppTake`（探针超时的 take 没有删除所有权）。
  bool probeRecording = false;

  /// App ECDH public key from the last `0x2E/01` write. The handshake reply
  /// is held until [releaseEncryptHandshake], which keeps a live start in
  /// flight without blocking the wire (a held `1A/07` write would).
  Uint8List? _appEncryptPublicKey;

  bool get encryptHandshakeRequested => _appEncryptPublicKey != null;

  /// Completes the held ECDH handshake with a valid device response.
  void releaseEncryptHandshake() {
    final appPub = _appEncryptPublicKey;
    if (appPub == null) {
      throw StateError('releaseEncryptHandshake() without a 0x2E/01 write');
    }
    final device = DeviceCrypto();
    final devicePub = device.ensureKeyPair();
    final shared = device.computeEcdhShared(appPub);
    if (shared == null) throw StateError('invalid app ECDH public key');
    final raw = Uint8List(106);
    raw.setRange(9, 74, devicePub);
    raw.setRange(74, 106, shared);
    _emit(_packet(RxCmd.encryptType, RxCmd.encryptHandshakeId, raw: raw));
  }

  /// 预置下一张（或几张）1B/0E 应答页；未预置时退回默认值。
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

  /// 释放被扣住的 1A/07。[fail] 为 true 时让该次写入以 [error] 结束，
  /// 模拟启动尝试失败/超时。
  void releaseLiveStart({bool fail = false, Object? error}) {
    if (heldLiveStarts == 0 || _liveStartGate == null) {
      throw StateError('releaseLiveStart() without a held 1A/07');
    }
    holdLiveStartWrites = false;
    if (fail) {
      _heldLiveStartError =
          error ?? StateError('injected live-start write failure');
    }
    final gate = _liveStartGate!;
    _liveStartGate = null;
    gate.complete();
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
      emitDeviceInfo(recording: probeRecording);
      return;
    }
    if (_isCmd(frame, RxCmd.encryptType, RxCmd.encryptHandshakeId)) {
      _appEncryptPublicKey = Uint8List.fromList(
        frame.sublist(9, frame.length - 1),
      );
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
      Timer.run(() => _emitListPage(spec));
      return;
    }
    if (_isCmd(frame, RxCmd.transportType, RxCmd.fileHeadId) &&
        frame.length >= 18 &&
        (frame[17] & 0xFF) == 1) {
      if (holdLiveStartWrites) {
        heldLiveStarts++;
        final gate = _liveStartGate ??= Completer<void>();
        await gate.future;
        final error = _heldLiveStartError;
        if (error != null) {
          _heldLiveStartError = null;
          throw error;
        }
      }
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

  /// 只保留 realtimeFlag=1 的 1A/07（离线拉取也会写 1A/07 flag=0）。
  List<List<int>> get liveStarts => writes
      .where(
        (f) =>
            _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId) &&
            f.length >= 18 &&
            (f[17] & 0xFF) == 1,
      )
      .toList();

  /// 66 B device_info；`raw[59]` 是录音位（与 ButtonBle 相同）。
  void emitDeviceInfo({required bool recording}) {
    final raw = Uint8List(66);
    raw[9] = 0;
    raw[10] = 8;
    raw[11] = 1;
    raw[59] = recording ? 1 : 0;
    _emit(_packet(RxCmd.deviceInfoType, RxCmd.deviceInfoId, raw: raw));
  }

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

  /// 未经请求的 1A/0E 单页（不经过 1B/0E 清单代次）。
  ///
  /// 注意是 `0x1A/0x0E`（transportType），不是请求/应答用的 `0x1B/0x0E`：
  /// 前者不带 endTime，条目是 8 B（fileId + size）。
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
