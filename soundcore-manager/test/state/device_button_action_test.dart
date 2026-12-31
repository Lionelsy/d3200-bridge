// 实体按键（0x18/0x82）行为锁定 —— 只验证离线可断言的部分。
//
// 冻结的行为（真实 RecorderController + RealtimeBleStream + DeviceDeletePolicy，
// 只有 BleService / 文件清单页 / 时钟被 fake）：
//   ① 设备 status 1：无 fileId 时，App 为这次按键 take mint 设备 token，并只为
//      该 token 的 autoRealtime 清单保留一次冷启动通道。清单页的
//      currentTransport trailer 命名与 take 开始时间相容的文件时，kick 并写
//      `1A/07 realtimeFlag=1`，同时打开本地 sink。1A06 与非请求的 1A/0E 单页
//      仍然是另外两条开流路径。
//   ② status 0：结束 take、发一次非合并清单请求、实时流在 2 s 静默后结束；
//      status0 清单永不 kick。
//   ③ status 2：设备发起的暂停只是 claim，2 s 无新字节才确认；确认还要求该
//      take 已有本 take 的字节进度（`_takeLiveEvidenceEpoch`）。仅“已发起 live
//      start”不算证据：autoRealtime 页 kick 后首片未到时，旧 take 的迟到 02
//      不得暂停新 take；首片到达后同样的 02 仍必须确认。冷启动/未开流 take
//      上的重复 02 不确认。恢复 status 1 重新打开同一文件。
//   ④ 设备发起的 take（无 App token）永不进入自动删除候选，也不会有 1A/10；
//      DeviceDeletePolicy 对无 App take 的事实直接 drop。
//   ⑤ 菜单栏快照 / presenter 跟随设备 take 的开始、暂停、停止文案。
//   ⑥ 陈旧清单：请求发生在 take 绑定/新 take/新链路之前，或 origin 是 status0
//      的页，即使在新 take 之后才执行/到达，也不得 kick、不得改写新 take 的
//      identity/duration。断连后的旧页、App 开始后 1A06 之前的旧页同样不 kick；
//      take 自己的 autoRealtime 页必须 kick（见 ①）。
//   App stop 已写出、status0 未到时，设备按键 status1（无 fileId）是设备
//      边界上的新 take：App token 让位，控制器为它建立冷启动 arm 并发出自己
//      的 autoRealtime 清单请求；旧传输还活着时旧清单页不 kick，旧传输 1A0A
//      结束后该 arm 才允许 kick 新文件。正常的 status0 仍按原路径结束 App
//      take（不触发 App-stop fallback）。
//
// 这不是“记录缺口”的测试文件：相关规则已落地，下面的正例与负例都是
// 回归锁；把冷启动断言改回“不 kick”会让实现回归。
//
// 不能离线断言的部分（故意不写“假通过”测试）：
//   - 真机是否必发 1A06 / 非请求 1A/0E、录音中 1B/0E 的 8 B trailer 是否命名
//     本次 take 的文件、按键时序、1A0A 是否稳定到达；
//   - PCM → Typeless：`_pcmTap` 不可注入，FLUTTER_TEST 下不监听 17890；
//   - 设备 take 没有菜单秒表（产品决策）与实时转写草稿。

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/platform/menu_bar_presenter.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_policy.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/button_ble.dart';

/// 一个解码后的 Opus 切片固定 160 B；清单里每帧 20 个 list unit。
const int _frameBytes = 160;

late AppTestRoot _testRoot;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory settingsDir;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_button_');
    // 守卫守卫：PcmTap 只在 FLUTTER_TEST 下跳过 17890。
    expect(
      Platform.environment['FLUTTER_TEST'],
      'true',
      reason: 'refusing to run without the 17890 bind guard',
    );
    // 不碰开发者真实的 app_settings.json（其他测试文件可能并行）。
    settingsDir = await Directory.systemTemp.createTemp(
      'anker_button_settings_',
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

  // ── ① 设备按键开始 ────────────────────────────────────────────────────

  test('① 1A06（带 fileId）打开实时流并写 1A/07 realtimeFlag=1', () async {
    final ble = ButtonBle();
    final c = _controller(ble);
    final id = _newFileId();

    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'device-take realtime stream for $id',
    );

    expect(c.recording, isTrue);
    expect(c.statusMessage, contains('$id'));
    final starts = ble.transportStarts;
    expect(starts, hasLength(1), reason: 'exactly one 1A/07 start');
    expect(_startFileId(starts.single), id);
    expect(
      _startRealtimeFlag(starts.single),
      1,
      reason: 'a live take must ask for realtime slices',
    );

    await _feed(c, ble, const [0, 1, 2]);
    expect(c.realtimeState.bytesReceived, 3 * _frameBytes);
    await _awaitExportBytes(id, 3 * _frameBytes);
    expect(
      File(_testRoot.exportPath(id)).lengthSync(),
      3 * _frameBytes,
      reason: 'the decoded slices reach the canonical local export',
    );

    final snapshot = MenuBarSnapshot.fromController(c);
    expect(snapshot.stateLabel, '录音中');
    expect(
      snapshot.status,
      '设备按键发起，请在录音豆上按键结束',
      reason: 'a device take has no App press clock and must not invent one',
    );
    expect(snapshot.canPause, isFalse);
    expect(snapshot.canStop, isFalse);
    expect(snapshot.canStart, isFalse);
    expect(c.isDeviceButtonTake, isTrue);
    expect(c.canControlActiveTake, isFalse);
    expect(c.canPauseRecording, isFalse);
    expect(c.canStopRecording, isFalse);
  });

  test('① 冷启动（status 1 无 fileId）：autoRealtime 清单 kick、写 1A/07 '
      'realtimeFlag=1 并打开本地 sink', () async {
    final id = _newFileId();
    final store = await _identityStore();
    // trailer 带 duration：冷启动 arm 只提供首个 fileId，绝不能把它写成
    // identity/duration 证据。
    final ble = ButtonBle()..stageList(fileId: id, frames: 3, duration: 60);
    final c = _controller(ble, store: store);

    // “自动传输”关掉只影响补拉历史文件；当前 take 的实时流必须照开。
    expect(c.autoRealtime, isFalse);

    ble.emitStatus(1);
    await _until(
      () => ble.listRequests >= 1,
      reason: 'status 1 must request the first inventory',
    );
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'the cold-start autoRealtime page must open the live stream',
    );

    expect(c.recording, isTrue);
    final starts = ble.liveStarts;
    expect(starts, hasLength(1), reason: 'exactly one live 1A/07 start');
    expect(_startFileId(starts.single), id);
    expect(
      _startRealtimeFlag(starts.single),
      1,
      reason: 'a cold-started device take must ask for realtime slices',
    );
    expect(
      c.realtimeState.bytesReceived,
      0,
      reason: 'the sink is open before the first slice arrives',
    );
    final sinkPath = c.realtimeState.path;
    expect(sinkPath, isNotNull);
    expect(
      File(sinkPath!).existsSync(),
      isTrue,
      reason: 'the cold-start file gets a local mirror, not just a start frame',
    );
    expect(File(_testRoot.exportPath(id)).existsSync(), isTrue);
    expect(c.realtimeState.quarantinedPath, isNull);

    final token = c.realtimeState.takeToken;
    expect(token, isNotNull);
    expect(token!, lessThan(0), reason: 'a device-key take has a device token');
    await _until(
      () => store.identityForToken(token)?.phase == TakePhase.live,
      reason: 'the cold-start live edge is journaled',
    );
    final take = store.identityForToken(token)!;
    expect(take.owner, TakeOwner.device);
    expect(take.fileId, id);
    expect(take.liveObserved, isTrue);
    expect(
      take.transportDurationMs,
      isNull,
      reason: 'the cold-start arm supplies a file id, never a duration',
    );

    await _feed(c, ble, const [0, 1, 2]);
    expect(c.realtimeState.bytesReceived, 3 * _frameBytes);
    await _awaitExportBytes(id, 3 * _frameBytes);
    expect(File(_testRoot.exportPath(id)).lengthSync(), 3 * _frameBytes);
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  // ── App stop 与设备按键新 take 的边界 ──────────────────────────────────
  //
  // App 已经发出 `0x18/82 00`、status 0 还没回来时，用户又在设备上按了
  // 开始（status 1 无 fileId）。这是新 take：App take 必须让位，控制器要
  // 为它建立冷启动 arm 并发出自己的 autoRealtime 清单请求；旧传输的清单
  // 不能在旧流还活着时顶掉它，旧流结束（1A0A）后 arm 才允许 kick 新文件。

  test('App stop 未收到 status0 时，设备按键 status1（无 fileId）建立新 '
      'device take 的冷启动 arm 并请求 autoRealtime', () async {
    final appFileId = _newFileId();
    final newFileId = _newFileId();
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

    // Let the App-start autoRealtime generation finish first, so the request
    // counted below can only be the device take's.
    await _until(
      () => ble.listRequests == 1,
      reason: 'the App-start inventory request is on the wire',
    );
    await _quiet(const Duration(milliseconds: 40));

    final startsBefore = ble.liveStarts.length;
    final requestsBefore = ble.listRequests;

    // The device never answers this stop with status 0.
    await c.stopRecord();
    expect(c.recording, isTrue, reason: 'status 0 has not arrived yet');

    // The device key starts take B before that status 0 ever shows up.
    ble.holdListReplies = true;
    ble.stageListPage(
      entries: {newFileId: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: newFileId,
      currentDuration: 3,
    );
    ble.emitStatus(1);
    await _until(
      () => ble.listRequests == requestsBefore + 1,
      reason: 'the device-boundary take requests its own autoRealtime list',
    );
    await _until(
      () => ble.pendingListRequests == 1,
      reason: 'the device take inventory reply is held on the wire',
    );

    // The App take is replaced by a device token; recording continues and no
    // second live start happens until a file is proven.
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    expect(
      ble.liveStarts,
      hasLength(startsBefore),
      reason: 'status 1 without a file id must not open a second stream',
    );
    final deviceTakes = _deviceTakes(store);
    expect(deviceTakes, isNotEmpty, reason: 'the device boundary mints a take');
    final deviceTake = deviceTakes.first;
    expect(deviceTake.token, lessThan(0), reason: 'a device-key token');
    expect(deviceTake.owner, TakeOwner.device);
    expect(deviceTake.phase, TakePhase.starting);
    expect(deviceTake.liveObserved, isFalse);
    expect(store.identityForToken(appToken)!.phase, TakePhase.superseded);
    expect(c.realtimeState.active, isTrue);
    expect(
      c.realtimeState.fileId,
      appFileId,
      reason: 'the old transport keeps the live sink until B is proven',
    );

    // The old transport finalizes (1A0A); its status 0 stays lost.
    ble.emitFileDone();
    await _until(
      () => !c.realtimeState.active,
      timeout: const Duration(seconds: 5),
      reason: 'the old App transport ends on its done final',
    );
    expect(c.recording, isTrue, reason: 'the device take is still recording');

    // Now the held autoRealtime page is the only way to learn B's file. The
    // cold arm must let exactly this page kick.
    ble.releaseNextListPage();
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == newFileId,
      timeout: const Duration(seconds: 5),
      reason: 'the cold arm opens the new device take file',
    );
    final starts = ble.liveStarts;
    expect(
      starts,
      hasLength(startsBefore + 1),
      reason: 'exactly one new live start for the device take',
    );
    expect(_startFileId(starts.last), newFileId);
    expect(_startRealtimeFlag(starts.last), 1);
    expect(
      File(_testRoot.exportPath(appFileId)).lengthSync(),
      3 * _frameBytes,
      reason: "the old App take's local copy is kept",
    );
    expect(
      File(_testRoot.exportPath(newFileId)).existsSync(),
      isTrue,
      reason: 'the new device take gets its own sink',
    );
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test('① 仅 0x18/82 01 时，非请求的 1A/0E 单页仍可开流（run == null 通道）', () async {
    // 冷启动的 autoRealtime 页如果没有 currentTransport trailer，就没有可
    // kick 的 fileId；该 guard 也为空（这次 take 还没有文件）。此时设备
    // 主动推的 1A/0E 单页是“自救”路径，没有 run，也不经过
    // `_fileListRunMayKick`。真机是否在按键开始后推这一页只能真机确认，
    // 本测试只锁离线可见的分支。
    final id = _newFileId();
    final ble = ButtonBle()
      ..stageListPage(entries: {id: 3 * OfflineFileEntry.listUnitsPerFrame});
    final c = _controller(ble);

    ble.emitStatus(1);
    await _until(() => c.files.any((entry) => entry.fileId == id));
    expect(
      ble.liveStarts,
      isEmpty,
      reason: 'without a trailer the cold-start list cannot supply a file id',
    );
    expect(c.realtimeState.active, isFalse);

    // 未经请求的单页（不是对 1B/0E 请求的应答）：此时没有活动清单代次。
    ble.emitSinglePage(fileId: id, frames: 3, duration: 60);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'a single 1A/0E page may kick the live start without a run',
    );
    final starts = ble.transportStarts;
    expect(starts, hasLength(1));
    expect(_startFileId(starts.single), id);
    expect(_startRealtimeFlag(starts.single), 1);
  });

  // ── ② 设备按键停止 ────────────────────────────────────────────────────

  test('② status 0 结束 take、请求非合并清单，实时流静默 2 s 后结束', () async {
    final ble = ButtonBle();
    final c = _controller(ble);
    final id = _newFileId();

    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'live stream before the key stop',
    );
    await _feed(c, ble, const [0, 1, 2]);

    // 捕获状态翻转那一刻的文案：随后到达的清单页会把 statusMessage 改成
    // “N 条录音”，直接轮询会与它竞态。
    String? stoppedStatus;
    var wasRecording = c.recording;
    void listener() {
      if (wasRecording && !c.recording) stoppedStatus = c.statusMessage;
      wasRecording = c.recording;
    }

    c.addListener(listener);
    addTearDown(() => c.removeListener(listener));

    ble.writes.clear();
    // 固件 04.92 实测形状：00 01 <duration u32 LE> 00 00 00 00。
    ble.emitStatus(0, durationSec: 20);
    await _until(() => !c.recording, reason: 'status 0 ends the take');

    expect(
      stoppedStatus,
      contains('20'),
      reason: 'the duration from the stop frame reaches the status line',
    );
    await _until(
      () => ble.listRequests >= 1,
      reason: 'status 0 must refresh the inventory',
    );
    expect(
      ble.listRequests,
      1,
      reason: 'one non-coalesced status0 inventory request per stop',
    );
    expect(
      ble.deleteFrames,
      isEmpty,
      reason: 'status 0 alone is never a delete trigger',
    );
    expect(c.pendingDeviceDeleteCount, 0);

    // onRecordingStopped 只装 2 s 静默 settle；没有 1A0A，流必须靠它结束。
    expect(c.realtimeState.active, isTrue, reason: 'the transport still owns');
    await _until(
      () => !c.realtimeState.active,
      timeout: const Duration(seconds: 5),
      reason: 'the status-0 settle finalizes the live stream',
    );
    expect(c.realtimeState.finalizeReason, 'recording_stopped');
  });

  // ── 正常 App stop / status0 回归 ──────────────────────────────────────

  test('回归 正常 App stop + status0：结束 App take、只请求一次清单，'
      '不触发 app_stop_fallback', () async {
    final id = _newFileId();
    final logs = <String>[];
    final originalDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    addTearDown(() => debugPrint = originalDebugPrint);

    final ble = ButtonBle();
    final c = _controller(ble);
    expect(await c.startRecord(), isTrue, reason: 'App start');
    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'the App take is live',
    );
    await _feed(c, ble, const [0, 1, 2]);
    await _until(
      () => ble.listRequests == 1,
      reason: 'only the App-start inventory request so far',
    );

    // Capture the status line at the recording -> stopped flip: the status-0
    // inventory page that follows may rewrite it.
    String? stoppedStatus;
    var wasRecording = c.recording;
    void listener() {
      if (wasRecording && !c.recording) stoppedStatus = c.statusMessage;
      wasRecording = c.recording;
    }

    c.addListener(listener);
    addTearDown(() => c.removeListener(listener));

    await c.stopRecord();
    expect(c.recording, isTrue, reason: 'status 0 has not arrived');
    final requestsBeforeStatus0 = ble.listRequests;

    ble.emitStatus(0, durationSec: 60);
    await _until(() => !c.recording, reason: 'status 0 ends the App take');
    expect(stoppedStatus, contains('60'));
    expect(c.recordingPaused, isFalse);
    await _until(
      () => ble.listRequests == requestsBeforeStatus0 + 1,
      reason: 'status 0 refreshes the inventory exactly once',
    );
    expect(ble.listRequests, requestsBeforeStatus0 + 1);
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);

    // The status-0 settle owns the stream end; the 2 s App-stop fallback must
    // not run a second stop path behind it.
    await _until(
      () => !c.realtimeState.active,
      timeout: const Duration(seconds: 5),
      reason: 'the status-0 settle finalizes the live stream',
    );
    expect(c.realtimeState.finalizeReason, 'recording_stopped');
    await _quiet(const Duration(milliseconds: 300));

    expect(c.recording, isFalse);
    expect(c.recordingPaused, isFalse);
    expect(
      logs.where((message) => message.contains('src=app_stop_fallback')),
      isEmpty,
      reason: 'status 0 is authoritative; the fallback must not fire',
    );
    expect(
      logs.where((message) => message.contains('src=app_start')),
      isNotEmpty,
      reason: 'the debugPrint capture is live',
    );
  });

  // ── ③ 设备按键暂停 / 恢复 ─────────────────────────────────────────────

  test('③ status 2 是 claim：2 s 静默后确认暂停；status 1 重新打开同一文件', () async {
    final ble = ButtonBle();
    final id = _newFileId();
    // 恢复时 autoRealtime 清单会带 currentTransport 的 fileId + duration；
    // 同一文件、时长不回退是“继续同一 take”的证据。给控制器一个真实的
    // 身份 journal（生产环境总有），暂停行才可能被证明为可 append。
    ble.stageList(fileId: id, frames: 3, duration: 60);
    final c = _controller(ble, store: await _identityStore());

    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'live stream before the key pause',
    );
    await _feed(c, ble, const [0, 1, 2]);

    ble.emitStatus(2);
    // 非 App 发起的暂停帧不能立即锁死 UI：它只是一条待确认的 claim。
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);

    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 5),
      reason: 'the 2 s quiet beat confirms the device pause',
    );
    expect(c.recording, isFalse);
    expect(c.statusMessage, '已暂停');
    final pausedSnap = MenuBarSnapshot.fromController(c);
    expect(pausedSnap.stateLabel, '已暂停');
    expect(pausedSnap.status, '设备按键发起，请在录音豆上继续或结束');
    expect(pausedSnap.canResume, isFalse);
    expect(pausedSnap.canStop, isFalse);
    expect(pausedSnap.canPause, isFalse);
    expect(c.isDeviceButtonTake, isTrue);
    expect(c.canControlActiveTake, isFalse);
    expect(c.canPauseRecording, isFalse);

    // 长暂停：2 s settle 之后实时会话结束，恢复必须真正重新开流。
    await _until(
      () => !c.realtimeState.active,
      timeout: const Duration(seconds: 5),
      reason: 'the pause settle finalized the live stream',
    );

    ble.writes.clear();
    ble.emitStatus(1);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      timeout: const Duration(seconds: 5),
      reason: 'status 1 re-arms the live stream for the same file',
    );
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    expect(c.isDeviceButtonTake, isTrue);
    expect(c.canControlActiveTake, isFalse);
    expect(c.canPauseRecording, isFalse);
    expect(c.canResumeRecording, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(
      ble.writes
          .where((f) => isCommand(f, RxCmd.audioType, RxCmd.audioControlId))
          .length,
      0,
      reason: 'a device-key take receives no 0x18/0x82 frame from the App',
    );
    final resumeStarts = ble.transportStarts;
    expect(resumeStarts, isNotEmpty, reason: 'a new 1A/07 is required');
    expect(
      resumeStarts.every(
        (frame) => _startFileId(frame) == id && _startRealtimeFlag(frame) == 1,
      ),
      isTrue,
      reason: 'the resumed stream targets the same file with realtimeFlag=1',
    );
    expect(
      c.realtimeState.identityUnproven,
      isFalse,
      reason:
          'same file + non-backwards duration must not look like a '
          'different take',
    );
    expect(c.realtimeState.quarantinedPath, isNull);
    expect(
      c.realtimeState.resumedSession,
      isTrue,
      reason: 'the paused device take continues the same local export',
    );
    expect(c.realtimeState.bytesReceived, 3 * _frameBytes);

    // 续写：seq 3 必须 append 到原来的 480 B 之后，而不是覆盖/另起。
    ble.emitSlice(3);
    await _until(
      () => c.realtimeState.bytesReceived == 4 * _frameBytes,
      reason: 'the post-resume slice is appended',
    );
    await _awaitExportBytes(id, 4 * _frameBytes);
    expect(File(_testRoot.exportPath(id)).lengthSync(), 4 * _frameBytes);
  });

  test('③ status 2 后仍有音频到达：claim 取消，不进入暂停', () async {
    final ble = ButtonBle();
    final c = _controller(ble);
    final id = _newFileId();

    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'live stream before the spurious pause',
    );

    ble.emitStatus(2);
    expect(c.recordingPaused, isFalse);

    // 暂停 claim 的窗口里来了新切片：这条暂停帧不属于正在进行的 take。
    ble.emitSlice(0);
    await _until(
      () => c.realtimeState.bytesReceived == _frameBytes,
      reason: 'audio keeps flowing',
    );
    await Future<void>.delayed(const Duration(milliseconds: 2300));

    expect(
      c.recording,
      isTrue,
      reason: 'byte progress cancels the claim instead of latching paused',
    );
    expect(c.recordingPaused, isFalse);
    expect(c.statusMessage, contains('录音中'));
  });

  // ── ④ 设备 take 与自动删除 ────────────────────────────────────────────

  test('④ 设备 take 永不进入自动删除候选（0 个 1A/10）', () async {
    final ble = ButtonBle();
    final c = _controller(ble);
    c.setAutoDeleteDeviceRecordings(true);
    final id = _newFileId();

    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'device take live',
    );
    await _feed(c, ble, const [0, 1, 2]);
    await _awaitExportBytes(id, 3 * _frameBytes);
    expect(
      File(_testRoot.exportPath(id)).lengthSync(),
      3 * _frameBytes,
      reason: 'a complete local mirror exists',
    );
    // 让清单来自真实的状态 0 刷新，而不是测试手填：只有精确匹配的清单 +
    // 完整本地副本同时存在时，“0 候选”才是所有权门的结果，而不是 hold。
    c.files = const [];
    ble.stageList(fileId: id, frames: 3);

    ble.writes.clear();
    ble.emitStatus(0, durationSec: 60);
    await _until(() => !c.recording, reason: 'device-key stop');
    await _until(
      () => c.files.any(
        (entry) => entry.fileId == id && entry.payloadBytes == 3 * _frameBytes,
      ),
      reason: 'the status0 inventory reports the exact manifest',
    );
    ble.emitFileDone();
    await _until(
      () => !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
      reason: 'realtime done final',
    );

    await _quiet(const Duration(milliseconds: 600));
    expect(
      ble.deleteFrames,
      isEmpty,
      reason: 'no App take exists, so there is no ownership to delete with',
    );
    expect(c.pendingDeviceDeleteCount, 0);
    expect(
      c.deviceDeleteStatusForFileId(id),
      isNull,
      reason: 'null is “no decision”; nothing may look confirmed/deleted',
    );
    expect(
      File(_testRoot.exportPath(id)).existsSync(),
      isTrue,
      reason: 'the local copy is kept (only the device copy is at stake)',
    );
  });

  test('④ DeviceDeletePolicy：无 App take 的事实直接 drop', () {
    // 纯策略层断言：即使本地副本、长度、清单、空闲状态全部完美，
    // 没有 App take / App stop 也只能 drop，且不能派生离线补全 claim。
    const facts = DeviceDeleteFacts(
      autoDeleteEnabled: true,
      hasAppTake: false,
      appStopRequested: false,
      takePaused: false,
      takeInterrupted: false,
      takeFileId: 1783917051,
      finalFileId: 1783917051,
      bytesReceived: 3 * _frameBytes,
      sequenceGaps: 0,
      resumedSession: false,
      integritySuspect: false,
      opusExists: true,
      opusLength: 3 * _frameBytes,
      devicePayloadBytes: 3 * _frameBytes,
      currentlyRecording: false,
      realtimeActive: false,
    );
    const policy = DeviceDeletePolicy();
    expect(policy.decide(facts), DeleteDecision.drop);
    expect(policy.canDelete(facts), isFalse);
    expect(policy.needsOfflineCompletion(facts), isFalse);
  });

  // ── ⑤ 菜单栏文案跟随 ──────────────────────────────────────────────────

  test('⑤ 菜单栏 presenter 跟随设备 take 的开始 / 暂停 / 停止', () async {
    final ble = ButtonBle();
    final c = _controller(ble);
    final id = _newFileId();
    final pushes = <Map<String, Object?>>[];
    var snapshotReads = 0;
    final presenter = MenuBarPresenter(
      source: c,
      snapshot: () {
        snapshotReads++;
        return MenuBarSnapshot.fromController(c);
      },
      sink: (json) async => pushes.add(json),
      throttle: const Duration(milliseconds: 10),
    );
    addTearDown(presenter.dispose);
    presenter.start();
    await presenter.flush();
    expect(pushes.last['stateLabel'], '已连接');

    ble.emitRecordStatus(id);
    await _until(() => c.realtimeState.active, reason: 'device take live');
    // 设备暂停只认本 take 的字节进度；先喂一片，pause claim 才有证据。
    ble.emitSlice(0);
    await _until(
      () => c.realtimeState.bytesReceived == _frameBytes,
      reason: 'the take has its first live slice',
    );
    await presenter.flush();
    expect(pushes.last['stateLabel'], '录音中');
    expect(pushes.last['status'], '设备按键发起，请在录音豆上按键结束');
    expect(pushes.last['canPause'], isFalse);
    expect(pushes.last['canStop'], isFalse);
    expect(pushes.last['canStart'], isFalse);
    // 只读 take 的状态没有计时：相同的 25 键载荷被 presenter 去重，不再推送。
    final recordingPushes = pushes.length;
    await presenter.flush();
    expect(pushes.length, recordingPushes);

    ble.emitStatus(2);
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 5),
      reason: 'device pause confirmed',
    );
    await presenter.flush();
    expect(pushes.last['stateLabel'], '已暂停');
    expect(pushes.last['status'], '设备按键发起，请在录音豆上继续或结束');
    expect(pushes.last['canResume'], isFalse);
    expect(pushes.last['canPause'], isFalse);
    expect(pushes.last['canStop'], isFalse);
    final pausedPushes = pushes.length;
    await presenter.flush();
    expect(pushes.length, pausedPushes);
    final readsBeforeTick = snapshotReads;

    // 等 1 s 计时心跳触发一次：只读 take 的状态没有秒数，载荷与上一次相同，
    // 心跳的重新读取不会推送，但它必须真的重新读过快照。
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    expect(
      snapshotReads,
      greaterThan(readsBeforeTick),
      reason: 'the 1 Hz clock tick re-read the paused snapshot',
    );
    await presenter.flush();
    expect(pushes.length, pausedPushes);

    // 停止后回到可开始状态，且不会把设备文件标成“待删除/未知 take”。
    ble.emitStatus(0, durationSec: 30);
    await _until(() => !c.recording, reason: 'key stop');
    await _until(
      () => !c.blocksNewTake,
      reason: 'the status-0 inventory write released the busy window',
    );
    await presenter.flush();
    expect(pushes.last['stateLabel'], '已连接');
    expect(pushes.last['status'], isNull);
    expect(pushes.last['canStart'], isTrue);
    expect(pushes.last['canStop'], isFalse);
  });

  // ── 冷启动 / 陈旧清单锁定 ────────────────────────────────────────────
  //
  // 回归锁：take 之前创建、或 origin 是 status0 的页不得 kick；
  // take 自己的 autoRealtime 页必须 kick。时间/代次都按“请求时”盖章，而不是
  // 按页真正被执行的时间。

  test('②③ 陈旧清单：take 前的 autoRealtime 与 take 后的 status0 都不 kick、'
      '不 supersede；take B 自己的清单 kick', () async {
    final oldId = _newFileId();
    final newId = _newFileId();
    final ble = ButtonBle()..holdListReplies = true;
    final store = await _identityStore();
    final c = _controller(ble, store: store);
    // 三张页按请求顺序配对：
    //   1) take A 的 autoRealtime（take 之前创建）
    //   2) status0 的清单（请求在 take A 停止时发出，run 在新 take 之后才创建）
    //   3) take B 的 autoRealtime（新 take 自己的清单）
    ble.stageListPage(
      entries: {oldId: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: oldId,
      currentDuration: 60,
    );
    ble.stageListPage(
      entries: {oldId: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: oldId,
      currentDuration: 10,
    );
    ble.stageListPage(
      entries: {newId: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: newId,
      // 冷启动 arm 只给 fileId；页里的 duration 不得写进 take B 的 journal。
      currentDuration: 60,
    );

    // take A：只有 0x18/82 01，没有 fileId / 1A06 / 1A0E。
    ble.emitStatus(1);
    await _until(
      () => ble.listRequests == 1,
      reason: 'take A autoRealtime list is on the wire (held)',
    );
    expect(ble.pendingListRequests, 1);

    // 设备停止 take A，紧接着开始 take B。status0 的清单请求先入队，B 的
    // autoRealtime 排在它后面，因此 status0 的 _FileListRun 会在 B mint
    // 之后才创建（epoch/时间都像“新 take 之后”）。
    ble.emitStatus(0, durationSec: 10);
    ble.emitStatus(1);
    await _until(
      () => _deviceTakes(store).length >= 2,
      reason: 'take B minted its own device token',
    );
    final takeB = _deviceTakes(store).first;
    expect(takeB.phase, TakePhase.starting);
    expect(takeB.fileId, isNull);
    expect(takeB.transportDurationMs, isNull);
    expect(c.recording, isTrue);

    // ③ take 之前创建的 autoRealtime 清单：页里命名旧文件，不得 kick。
    ble.releaseNextListPage();
    await _until(
      () => ble.listRequests == 2,
      reason: 'the status0 run is created only after the held run finishes',
    );
    await _quiet(const Duration(milliseconds: 40));
    expect(
      ble.liveStarts,
      isEmpty,
      reason:
          'a run created before take B (old transport epoch) must not kick '
          '$oldId',
    );
    expect(c.realtimeState.active, isFalse);

    // ② take 之后创建的 status0 清单：页里仍命名旧文件。当前代码必须拒绝它，
    // 且不能把旧文件的 identity/duration 写进 take B。
    ble.releaseNextListPage();
    await _until(
      () => ble.listRequests == 3,
      reason: 'take B autoRealtime run is created after status0 finishes',
    );
    await _quiet(const Duration(milliseconds: 40));
    expect(
      ble.liveStarts,
      isEmpty,
      reason:
          'a status0 page that names the old file must not kick it after the '
          'new take started',
    );
    expect(
      c.realtimeState.active,
      isFalse,
      reason: 'nothing was started, so nothing can supersede take B',
    );
    expect(
      File(_testRoot.exportPath(oldId)).existsSync(),
      isFalse,
      reason: 'no sink may be opened for the stale file',
    );
    final afterStatus0 = store.identityForToken(takeB.token)!;
    expect(
      afterStatus0.phase,
      TakePhase.starting,
      reason: 'the stale page must not advance/supersede take B',
    );
    expect(afterStatus0.fileId, isNull);
    expect(afterStatus0.transportDurationMs, isNull);
    expect(afterStatus0.liveObserved, isFalse);
    expect(c.recording, isTrue);
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);

    // take B 自己的 autoRealtime 清单（页里正确命名 newId）：冷启动
    // 通道必须 kick、写 realtimeFlag=1 并打开本地 sink。前两张旧页的“不
    // kick / 不 supersede”断言仍然成立。
    ble.releaseNextListPage();
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == newId,
      reason: 'take B own autoRealtime list must open the live stream',
    );
    final bStarts = ble.liveStarts;
    expect(
      bStarts,
      hasLength(1),
      reason: 'only take B own list may start a stream; stale pages must not',
    );
    expect(_startFileId(bStarts.single), newId);
    expect(_startRealtimeFlag(bStarts.single), 1);
    expect(c.recording, isTrue);
    expect(
      c.realtimeState.bytesReceived,
      0,
      reason: 'the sink opens before the first slice',
    );
    final sinkPath = c.realtimeState.path;
    expect(sinkPath, isNotNull);
    expect(
      File(sinkPath!).existsSync(),
      isTrue,
      reason: 'the cold-start new file gets a local sink',
    );
    expect(
      File(_testRoot.exportPath(oldId)).existsSync(),
      isFalse,
      reason: 'the stale file never gets a sink',
    );
    await _until(
      () => store.identityForToken(takeB.token)?.phase == TakePhase.live,
      reason: 'take B live edge is journaled',
    );
    final afterKick = store.identityForToken(takeB.token)!;
    expect(afterKick.phase, TakePhase.live);
    expect(afterKick.fileId, newId);
    expect(afterKick.liveObserved, isTrue);
    expect(
      afterKick.transportDurationMs,
      isNull,
      reason: 'the cold-start inventory arm is not duration evidence',
    );
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test('④ 1A06 路径：设备 take 的 identity/duration 不被更早的清单改写', () async {
    final id = _newFileId();
    final staleId = _newFileId();
    final ble = ButtonBle()..holdListReplies = true;
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    // 一张在 1A06 之前创建的清单：页里命名另一个文件并带 duration。
    ble.stageListPage(
      entries: {staleId: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: staleId,
      currentDuration: 60,
    );
    unawaited(c.listFiles());
    await _until(
      () => ble.listRequests == 1,
      reason: 'the pre-take list is on the wire (held)',
    );
    expect(ble.pendingListRequests, 1);

    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: '1A06 opens the device take',
    );
    final starts = ble.liveStarts;
    expect(starts, hasLength(1), reason: 'exactly one 1A/07 start');
    expect(_startFileId(starts.single), id);
    expect(_startRealtimeFlag(starts.single), 1);

    final token = c.realtimeState.takeToken;
    expect(token, isNotNull);
    final before = store.identityForToken(token!)!;
    expect(before.owner, TakeOwner.device);
    expect(before.phase, TakePhase.live);
    expect(before.fileId, id);
    expect(
      before.transportDurationMs,
      isNull,
      reason: '1A06 carries no duration; a pre-take list must not inject one',
    );
    expect(before.liveObserved, isTrue);
    expect(before.identityUnproven, isFalse);

    await _feed(c, ble, const [0, 1, 2]);

    // 释放更早的清单：epoch 不匹配，且它发生在 live 绑定之前。
    ble.releaseNextListPage();
    await _quiet(const Duration(milliseconds: 80));
    expect(
      ble.liveStarts,
      hasLength(1),
      reason: 'the stale list must not start a second file',
    );
    expect(c.realtimeState.active, isTrue);
    expect(c.realtimeState.fileId, id);
    expect(c.realtimeState.bytesReceived, 3 * _frameBytes);
    final after = store.identityForToken(token)!;
    expect(after.phase, TakePhase.live);
    expect(after.fileId, id);
    expect(after.transportDurationMs, isNull);
    expect(after.liveObserved, isTrue);
    expect(after.identityUnproven, isFalse);
    expect(File(_testRoot.exportPath(staleId)).existsSync(), isFalse);
    expect(c.realtimeState.quarantinedPath, isNull);
  });

  test('⑤ App take 不受影响：启动早期的清单不能改写 live 文件/identity', () async {
    final id = _newFileId();
    final staleId = _newFileId();
    final ble = ButtonBle()..holdListReplies = true;
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    ble.stageListPage(
      entries: {staleId: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: staleId,
      currentDuration: 60,
    );

    expect(await c.startRecord(), isTrue, reason: 'App start');
    await _until(
      () => ble.listRequests == 1,
      reason: 'the App-start autoRealtime list is on the wire (held)',
    );
    expect(ble.pendingListRequests, 1);

    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'the App take is live',
    );
    final starts = ble.liveStarts;
    expect(starts, hasLength(1));
    expect(_startFileId(starts.single), id);
    expect(_startRealtimeFlag(starts.single), 1);

    final token = c.realtimeState.takeToken;
    expect(token, isNotNull);
    expect(token!, greaterThan(0), reason: 'an App take has a positive token');
    final before = store.identityForToken(token)!;
    expect(before.owner, TakeOwner.app);
    expect(before.phase, TakePhase.live);
    expect(before.fileId, id);
    expect(before.transportDurationMs, isNull);
    expect(before.identityUnproven, isFalse);

    await _feed(c, ble, const [0, 1]);

    // 清单请求发生在 1A06 绑定之前；发布时不得再开一条流覆盖 App take。
    ble.releaseNextListPage();
    await _quiet(const Duration(milliseconds: 80));
    expect(
      ble.liveStarts,
      hasLength(1),
      reason: 'the pre-binding list must not open a second stream',
    );
    expect(c.realtimeState.active, isTrue);
    expect(c.realtimeState.fileId, id);
    expect(c.realtimeState.bytesReceived, 2 * _frameBytes);
    final after = store.identityForToken(token)!;
    expect(after.phase, TakePhase.live);
    expect(after.fileId, id);
    expect(after.transportDurationMs, isNull);
    expect(File(_testRoot.exportPath(staleId)).existsSync(), isFalse);
    expect(c.realtimeState.quarantinedPath, isNull);
  });

  test('⑥ status 0 之后到达的清单页不 kick', () async {
    final id = _newFileId();
    final ble = ButtonBle()..holdListReplies = true;
    final c = _controller(ble);
    ble.stageListPage(
      entries: {id: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: id,
      currentDuration: 20,
    );

    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'device take live before the key stop',
    );
    await _feed(c, ble, const [0, 1, 2]);
    expect(ble.liveStarts, hasLength(1));

    ble.emitStatus(0, durationSec: 20);
    await _until(() => !c.recording, reason: 'status 0 ends the take');
    await _until(
      () => ble.listRequests == 1,
      reason: 'the status0 inventory request is on the wire (held)',
    );
    expect(ble.pendingListRequests, 1);

    ble.releaseNextListPage();
    await _quiet(const Duration(milliseconds: 120));
    expect(
      ble.liveStarts,
      hasLength(1),
      reason: 'a list page arriving after status 0 must not start a new stream',
    );
    expect(_startFileId(ble.liveStarts.single), id);
    // 2 s settle 还没结束：流仍在，但也不能被这张旧清单重新 kick。
    expect(c.realtimeState.active, isTrue);
    expect(c.realtimeState.fileId, id);
    expect(c.realtimeState.bytesReceived, 3 * _frameBytes);
  });

  // ── ④ 0 字节 take 的 pause claim ──────────────────────────────────────

  test('④ 0 字节 take：重复 status 2 不确认暂停；有字节进度后 status 2 仍确认', () async {
    final id = _newFileId();
    final ble = ButtonBle()
      ..stageListPage(entries: {id: 3 * OfflineFileEntry.listUnitsPerFrame});
    final c = _controller(ble);

    // 冷启动：页里没有 currentTransport trailer，冷启动通道拒绝 kick。
    // 这次 take 仍是 recording，但 live 证据为 0 字节。
    ble.emitStatus(1);
    await _until(
      () => c.files.any((entry) => entry.fileId == id),
      reason: 'the cold-start inventory was parsed',
    );
    expect(ble.liveStarts, isEmpty, reason: 'no trailer means no file id');
    expect(c.realtimeState.active, isFalse);
    expect(c.realtimeState.bytesReceived, 0);
    expect(File(_testRoot.exportPath(id)).existsSync(), isFalse);

    // 0x18/82 02 不带 fileId：没有本 take 的字节进度时它只是一条 claim。2 s
    // 静默不能把这次 take 标成暂停（否则自动删除候选会被永久丢掉）。这里的
    // “0 字节”指没有 live 证据；“已发起 live start、首片未到”的情形由下一条
    // 用例单独锁定（`_requestLiveStart` 不再写 live-evidence latch）。
    ble.emitStatus(2);
    await Future<void>.delayed(const Duration(milliseconds: 2300));
    expect(
      c.recording,
      isTrue,
      reason: 'a status 2 without live evidence must not pause the take',
    );
    expect(c.recordingPaused, isFalse);
    expect(c.statusMessage, isNot('已暂停'));

    // 同一 take 随后由 1A06 命名文件并开流；字节进度构成 live 证据。
    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: '1A06 supplies the file for the same take',
    );
    await _feed(c, ble, const [0, 1, 2]);
    expect(c.realtimeState.bytesReceived, 3 * _frameBytes);

    // 同样形状的 status 2 现在必须在 2 s 静默后确认（真实设备暂停）。
    ble.emitStatus(2);
    expect(c.recordingPaused, isFalse);
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 5),
      reason: 'with byte progress the pause claim is confirmed',
    );
    expect(c.recording, isFalse);
    expect(c.statusMessage, '已暂停');
  });

  // ── ①② autoRealtime kick 后的 pause claim：只认字节 ───────────────────

  test('①② autoRealtime 已 kick、首片未到：旧 status 2 不确认暂停；'
      '首片到达后的 status 2 仍确认暂停', () async {
    final id = _newFileId();
    // 冷启动 arm 由这张带 currentTransport trailer 的 autoRealtime 页供首个
    // fileId：kick 后 sink 已开，但设备还没送来任何切片。
    final ble = ButtonBle()..stageList(fileId: id, frames: 3, duration: 60);
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    ble.emitStatus(1);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'the cold-start autoRealtime page opens the sink',
    );
    expect(c.recording, isTrue);
    expect(ble.liveStarts, hasLength(1), reason: 'exactly one 1A/07 start');
    expect(
      c.realtimeState.bytesReceived,
      0,
      reason: 'the sink is open before the first slice arrives',
    );
    final coldTake = _deviceTakes(store).single;
    expect(coldTake.token, lessThan(0), reason: 'a device-key take');
    expect(
      coldTake.phase,
      TakePhase.live,
      reason: 'the sink is open, even though no slice has arrived',
    );
    expect(coldTake.liveObserved, isTrue);

    // 旧 take 的 02 在新 take 的 kick 之后到达。发起过 live start 不是本
    // take 的位移证据：2 s 静默后不得确认暂停，否则会把这次 take 的
    // auto-delete 候选永久丢掉。
    ble.emitStatus(2);
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 2300));
    expect(
      c.recording,
      isTrue,
      reason: 'a requested start with no bytes is not live evidence',
    );
    expect(c.recordingPaused, isFalse);
    expect(c.statusMessage, isNot('已暂停'));
    expect(
      c.realtimeState.active,
      isTrue,
      reason: 'the pause claim must not finalize the empty sink',
    );
    expect(c.realtimeState.bytesReceived, 0);
    expect(
      store.identityForToken(coldTake.token)!.phase,
      TakePhase.live,
      reason: 'the ignored 02 must not journal paused',
    );
    expect(store.identityForToken(coldTake.token)!.liveObserved, isTrue);

    // 首片到达：这是本 take 自己的字节进度（`_takeLiveEvidenceEpoch`）。
    ble.emitSlice(0);
    await _until(
      () => c.realtimeState.bytesReceived == _frameBytes,
      reason: 'the first slice of this take arrives',
    );
    await _awaitExportBytes(id, _frameBytes);

    // 同样形状的 02 现在必须在 2 s 静默后确认（真实设备暂停）。
    ble.emitStatus(2);
    expect(c.recordingPaused, isFalse);
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 5),
      reason: 'with byte progress the pause claim is confirmed',
    );
    expect(c.recording, isFalse);
    expect(c.statusMessage, '已暂停');
    final paused = store.identityForToken(coldTake.token)!;
    expect(paused.phase, TakePhase.paused);
    expect(paused.liveObserved, isTrue);
  });

  // ── ⑤ take 边界之后的旧清单 ──────────────────────────────────────────

  test('⑤ 断连后的旧 autoRealtime 清单不 kick；新链路仍能冷启动', () async {
    final oldId = _newFileId();
    final newId = _newFileId();
    final ble = ButtonBle()..holdListReplies = true;
    final c = _controller(ble);

    // 旧链路上的按键 take：清单请求已发出（页里命名 oldId），但被扣住。
    ble.stageListPage(
      entries: {oldId: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: oldId,
      currentDuration: 60,
    );
    ble.emitStatus(1);
    await _until(
      () => ble.listRequests == 1 && ble.pendingListRequests == 1,
      reason: 'the old-link autoRealtime page is on the wire (held)',
    );

    ble.emitConnection(false);
    await _until(() => !c.connected, reason: 'link dropped');
    await _until(
      () => !c.realtimeState.active,
      reason: 'the drop stopped the realtime stream',
    );

    ble.emitConnection(true);
    await _until(() => c.connected, reason: 'link re-established');
    // 真实重连会重跑 ECDH；fake 没有设备回答，恢复测试前置条件。
    c.encryptReady = true;

    // 旧页现在到达：它的清单代次已随断连结束，必须被丢弃。
    ble.releaseNextListPage();
    await _quiet(const Duration(milliseconds: 80));
    expect(
      ble.liveStarts,
      isEmpty,
      reason: 'a page from the dropped link must not open a stream',
    );
    expect(c.realtimeState.active, isFalse);
    expect(File(_testRoot.exportPath(oldId)).existsSync(), isFalse);

    // 新链路自己的按键 take 必须仍能通过冷启动清单开流。
    ble.stageList(fileId: newId, frames: 3, duration: 60);
    ble.emitStatus(1);
    await _until(
      () => ble.listRequests == 2 && ble.pendingListRequests == 1,
      reason: 'the new-link autoRealtime page is held',
    );
    ble.releaseNextListPage();
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == newId,
      reason: 'the new link own page kicks',
    );
    final starts = ble.liveStarts;
    expect(starts, hasLength(1));
    expect(_startFileId(starts.single), newId);
    expect(_startRealtimeFlag(starts.single), 1);
  });

  test('⑤ App 开始后、1A06 之前到达的旧清单不 kick', () async {
    final staleId = _newFileId();
    final id = _newFileId();
    final ble = ButtonBle()..holdListReplies = true;
    final store = await _identityStore();
    final c = _controller(ble, store: store);

    // 两张旧页：App 开始之前发出的 listFiles，以及 App 自己的 autoRealtime。
    // 两者页里都命名 staleId；第一张的 requested token 是 null，第二张虽然是
    // App token，但 1A06 之前没有冷启动 arm。
    ble.stageListPage(
      entries: {staleId: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: staleId,
      currentDuration: 60,
    );
    ble.stageListPage(
      entries: {staleId: 3 * OfflineFileEntry.listUnitsPerFrame},
      currentFileId: staleId,
      currentDuration: 60,
    );
    unawaited(c.listFiles());
    await _until(
      () => ble.listRequests == 1 && ble.pendingListRequests == 1,
      reason: 'the pre-App list is held',
    );

    expect(await c.startRecord(), isTrue, reason: 'App start');
    await _until(
      () => store.takes.any(
        (take) =>
            take.owner == TakeOwner.app && take.phase == TakePhase.starting,
      ),
      reason: 'the App take is journaled before 1A06',
    );
    expect(c.recording, isTrue);
    expect(c.realtimeState.active, isFalse);

    // 第一张旧页在 App take 之后、1A06 之前到达：不得开旧文件。
    ble.releaseNextListPage();
    await _until(
      () => ble.listRequests == 2 && ble.pendingListRequests == 1,
      reason: 'the App-start autoRealtime request is now held',
    );
    await _quiet(const Duration(milliseconds: 40));
    expect(
      ble.liveStarts,
      isEmpty,
      reason: 'a list requested before the App take cannot kick',
    );
    expect(c.realtimeState.active, isFalse);
    expect(File(_testRoot.exportPath(staleId)).existsSync(), isFalse);

    // App 自己的 autoRealtime 页在 1A06 之前同样不能 kick：App take 的
    // 首个文件必须由 1A06/当前传输证明。
    ble.releaseNextListPage();
    await _quiet(const Duration(milliseconds: 60));
    expect(ble.liveStarts, isEmpty);
    expect(c.realtimeState.active, isFalse);
    expect(File(_testRoot.exportPath(staleId)).existsSync(), isFalse);

    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: '1A06 opens the App take live',
    );
    final starts = ble.liveStarts;
    expect(starts, hasLength(1));
    expect(_startFileId(starts.single), id);
    expect(_startRealtimeFlag(starts.single), 1);
    final token = c.realtimeState.takeToken;
    expect(token, isNotNull);
    expect(token!, greaterThan(0), reason: 'an App take has a positive token');
    final take = store.identityForToken(token)!;
    expect(take.owner, TakeOwner.app);
    expect(take.phase, TakePhase.live);
    expect(take.fileId, id);
    expect(File(_testRoot.exportPath(staleId)).existsSync(), isFalse);
    expect(c.realtimeState.quarantinedPath, isNull);
  });
}

// ── controller / fake 装配 ───────────────────────────────────────────────

RecorderController _controller(ButtonBle ble, {TakeIdentityStore? store}) {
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
    // 只影响“暂停/断连后补拉离线文件”，不影响当前 take 的实时流。关掉它，
    // 测试里不会出现与实体按键无关的 background 1A/07。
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

/// 等一段安静窗口，覆盖自动删除的 flush/retry ladder。
Future<void> _quiet(Duration duration) => Future<void>.delayed(duration);

/// 等镜像文件真的写到 [expected] 字节。
///
/// 切片先进入 `SliceWriteQueue` 的异步写队列，`bytesReceived` 统计的是“已接收”，
/// 所以磁盘上的 canonical export 可能还落后一次写。直接 `lengthSync()` 断言是在和
/// 写队列抢跑：空闲机器上通常赢，负载高时只写到第一片（160 B）就断言失败。
/// 这里只等写队列追上，断言本身仍然要求精确字节数。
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

int _idCounter = 0;

/// 私有的 take-identity journal（生产环境由容器内 Support 目录持有）。
Future<TakeIdentityStore> _identityStore() async {
  final dir = await Directory.systemTemp.createTemp('anker_button_identity_');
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

/// 远大于“现在”的 fileId，避开 §2.3 的 RTC 时间门。
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 6000 + _idCounter++;
}

/// journal 里的设备 take，最新在前。
List<TakeIdentity> _deviceTakes(TakeIdentityStore store) =>
    store.takes.where((take) => take.owner == TakeOwner.device).toList();

int _startFileId(List<int> frame) => readU32Le(Uint8List.fromList(frame), 13);

int _startRealtimeFlag(List<int> frame) => frame[17] & 0xFF;
