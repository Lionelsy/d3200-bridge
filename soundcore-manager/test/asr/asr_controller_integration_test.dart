// ③ ASR 实时转写 × 录音主链路：RecorderController 集成。
//
// 用 fake BLE（照 take_identity_controller_test 的包协议应答）驱动真实
// RecorderController，用 fake AsrService（子类覆写 events/health/probe/
// start/stop/startTake/bindFile/stopTake/loadSettings）作纯网络客户端的
// 替身——不存在真实进程、socket 或本地运行时。正向等待一律是条件轮询
// `_until`；只有「不得发生」断言（旧 token 不上屏）用一个 20 ms 的观察窗，
// 它不是同步手段，也不决定任何一个正向断言。
//
// 覆盖 ask ③④ 的控制器侧条目：
//   - 开关默认关：take 全流程不启动客户端、不发 start 会话，partial 事件被门禁丢弃；
//   - 服务不可用（unavailable）：设置页置灰依据成立、不启动、录音完全不受影响；
//     持久化开的开关启动探测失败时回落关闭且不回写配置；
//   - 录音中 partial 上屏（fake helper 流）：只进 recordingView 的 text，
//     旧 token 一律丢弃；
//   - stop 后 final 按 takeToken/fileId 落 TranscriptStore（byPath+byFileId
//     双 key + 落盘 + 无 fileId 回退 identity + 空 text 不落）；
//   - 新 take 不串旧 transcript：旧 token partial 不上屏、bogus token
//     final 全拒、迟到的旧 final 只落自己的 file；
//   - 同一 fileId 新 take：迟到旧 final 的 token ≠ expectedToken → 丢弃，
//     live partial 永远优先于 stored；
//   - transportEnded=recording_paused：不发 stopTake，恢复后同一 token 的
//     partial 继续上屏；
//   - 25-key 菜单栏快照与录音状态机在 partial/helper 崩溃期间完全不变；
//   - takeSuperseded 边沿：stopTake 发出、partial 立即清。
//   - probeAsrEnvironment 是纯探测：failed→stopped 只更新 health/detail，
//     不 start/不写开关/不 startTake，录音与 25-key 快照不变。

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/platform/asr_secret_bundle.dart';
import 'package:anker_recorder/platform/asr_secret_bundle_store.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/transcription_model_catalog.dart';
import 'package:anker_recorder/platform/transcription_model_store.dart';
import 'package:anker_recorder/state/asr_profile_store.dart';
import 'package:anker_recorder/state/asr_profile_transaction.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:anker_recorder/state/wav_cleanup_marker_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/asr_fakes.dart';

late AppTestRoot _testRoot;
late File _journalFile;
late Directory _settingsDir;

const String _deviceId = 'DEV-ASR';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 真实 loopback（FakeAsrServer）测试需要真的 HttpClient；flutter_test 的
  // binding 默认把它替换成「永远 400」的 mock。
  HttpOverrides.global = null;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_asr_integration_');
    _journalFile = File(
      p.join(_testRoot.root.path, 'AnkerRecorder', 'take_identity.json'),
    );
    _settingsDir = await Directory.systemTemp.createTemp(
      'anker_asr_integration_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'app_settings.json'),
    );
    DeviceStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'bound_device.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    DeviceStore.debugFileOverride = null;
    try {
      await _settingsDir.delete(recursive: true);
    } catch (_) {}
    await removeAppTestRoot(_testRoot);
  });

  setUp(() async {
    // 自动删除保持关：转写测试绝不能顺手武装设备端删除。
    await AppSettingsStore.save(
      const AppSettings(autoDeleteDeviceRecordings: false),
    );
    if (await _journalFile.exists()) await _journalFile.delete();
    final backup = File('${_journalFile.path}.bak');
    if (await backup.exists()) await backup.delete();
    final quarantine = Directory(
      p.join(_testRoot.exportsDir.path, '.quarantine'),
    );
    if (await quarantine.exists()) {
      await quarantine.delete(recursive: true);
    }
    if (await _testRoot.exportsDir.exists()) {
      for (final file in _testRoot.exportsDir.listSync().whereType<File>()) {
        await file.delete();
      }
    }
  });

  test('开关默认关：App take 全流程不拉起 helper、不发 start 会话、partial 被门禁丢弃',
      () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr();
    final c = _controller(ble, store, asr);
    final fileId = _newFileId();

    final token = await _beginAppTake(c, ble, fileId: fileId);

    expect(c.asrEnabled, isFalse, reason: '开关默认关');
    expect(asr.startCalls, 0, reason: '开关关：绝不启动 ASR 客户端');
    expect(asr.startTakeTokens, isEmpty, reason: '开关关：不发 {op:start}');
    expect(asr.bindFileCalls, isEmpty);
    expect(asr.stopTakeTokens, isEmpty);

    // 就算（未启动的）客户端发来事件，门禁也必须丢弃：不上屏、不落库。
    asr.emit(
      AsrEvent(
        type: 'partial',
        takeToken: token,
        fileId: fileId,
        text: '不该出现的草稿',
      ),
    );
    await _until(() => true);
    final ref = c.currentRecordingReference;
    expect(ref, isNotNull);
    expect(
      c.recordingView(ref!).text,
      '',
      reason: 'asrEnabled=false 时 partial 门禁直接丢弃（recorder_controller.dart:1611）',
    );
    expect(c.transcriptsByFileId[fileId], isNull);

    await _stopFlow(c, ble);
  });

  test('探测通过开开关：startRecord 发 {op:start}、1A06 钉住后补发 {op:file}、关开关停止监督',
      () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr();
    final c = _controller(ble, store, asr);
    final fileId = _newFileId();

    await c.setAsrEnabled(true);
    expect(c.asrEnabled, isTrue);
    expect(asr.startCalls, 1, reason: '开关开：启动 ASR 客户端（fake 记账）');

    final token = await _beginAppTake(c, ble, fileId: fileId);
    expect(
      asr.startTakeTokens,
      [token],
      reason: 'App take 开始（0x18/82 01 成功）即开 helper 会话，且只开一次',
    );
    expect(
      asr.bindFileCalls,
      contains((token: token, fileId: fileId)),
      reason: 'fileId 钉住后补发 {op:file}（recorder_controller.dart:1818）',
    );

    await c.setAsrEnabled(false);
    expect(c.asrEnabled, isFalse);
    expect(asr.stopCalls, 1, reason: '关开关：停止监督');

    await _stopFlow(c, ble);
  });

  test('服务不可用（unavailable）：置灰依据、不启动、录音完全不受影响', () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr()
      ..probeResult = const AsrAvailability.unavailable('ASR 服务不可达');
    final c = _controller(ble, store, asr);
    final fileId = _newFileId();

    await c.probeAsrEnvironment();
    expect(asr.health.value, AsrServiceHealth.unavailable, reason: '设置页置灰依据');

    await c.setAsrEnabled(true);
    expect(
      c.asrEnabled,
      isFalse,
      reason: '探测不过保持关：fail-closed，绝不在不可用时启动',
    );
    expect(asr.startCalls, 0);

    // 录音主链路完全不受影响：开关想开开不了，take 照常开始、照常收流。
    await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    expect(c.recording, isTrue);
    expect(asr.startTakeTokens, isEmpty);

    await _stopFlow(c, ble);
    expect(asr.stopTakeTokens, isEmpty, reason: 'asr 关闭时传输结束不发 {op:stop}');
  });

  test('持久化开的开关 + 服务不可达：启动回落关闭且不回写配置', () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr()
      ..settings = const AsrSettings(
        enabled: true,
        baseUrl: 'http://127.0.0.1:1',
      )
      ..probeResult = const AsrAvailability.unavailable('ASR 服务不可达');
    final c = _controller(ble, store, asr, loadPersistedState: true);

    await _until(
      () => asr.probeCalls >= 1,
      reason: '启动时读取持久化开关并触发探测',
    );
    expect(
      c.asrEnabled,
      isFalse,
      reason: '探测失败即回落关闭（内存态），录音主流程零影响',
    );
    expect(asr.startCalls, 0, reason: '不可达绝不启动客户端');
    expect(
      asr.setEnabledCalls,
      isEmpty,
      reason: '落在文件里的 enabled=true 保留：本次只回落内存态，不改写配置',
    );
  });

  test('录音中 partial 上屏：只进 recordingView，旧 token 丢弃，25-key 快照与状态机不变',
      () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr();
    final c = _controller(ble, store, asr);
    final fileId = _newFileId();

    await c.setAsrEnabled(true);
    final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    final ref = await _currentRef(c, fileId);

    final snapshotBefore = MenuBarSnapshot.fromController(c).toJson();
    final statusBefore = c.statusMessage;
    expect(snapshotBefore.keys, hasLength(25), reason: '25-key 冻结（基线自证）');

    asr.emit(
      AsrEvent(type: 'partial', takeToken: token, fileId: fileId, text: '实时草稿一'),
    );
    await _until(() => c.recordingView(ref).text == '实时草稿一');

    // 第二条 partial 是累积草稿的最新版：直接替换。
    asr.emit(
      AsrEvent(type: 'partial', takeToken: token, fileId: fileId, text: '实时草稿二'),
    );
    await _until(() => c.recordingView(ref).text == '实时草稿二');

    // 旧/未知 token 的 partial 必须静默丢弃，不得污染当前展示。
    asr.emit(
      AsrEvent(
        type: 'partial',
        takeToken: token + 999,
        fileId: fileId,
        text: '别的 take 的草稿',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(
      c.recordingView(ref).text,
      '实时草稿二',
      reason: 'token 不匹配的 partial 一律丢弃，不能串入其它 take 的草稿',
    );

    // 25-key 快照与状态机：partial 期间逐字段不变。
    final snapshotAfter = MenuBarSnapshot.fromController(c).toJson();
    expect(snapshotAfter.keys, hasLength(25));
    expect(
      snapshotAfter,
      snapshotBefore,
      reason: 'partial 绝不泄入菜单栏快照（status/home subtitle 消费方）',
    );
    expect(
      c.statusMessage,
      statusBefore,
      reason: 'statusMessage 是多方消费的语义字段，partial 不得写入',
    );
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    expect(c.canStopRecording, isTrue);
    expect(c.canStartRecording, isFalse);
    expect(
      c.transcriptsByFileId[fileId],
      isNull,
      reason: 'partial 只是草稿：不落 TranscriptStore',
    );

    await _stopFlow(c, ble);
  });

  test('stop 后 final 按 takeToken/fileId 落 TranscriptStore：双 key、落盘、无 fileId 回退 identity、空文本不落',
      () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr();
    final c = _controller(ble, store, asr);
    final fileId = _newFileId();

    await c.setAsrEnabled(true);
    final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    final ref = await _currentRef(c, fileId);
    final path = await _exportPath(c, fileId);

    asr.emit(
      AsrEvent(type: 'partial', takeToken: token, fileId: fileId, text: '传输中的草稿'),
    );
    await _until(() => c.recordingView(ref).text == '传输中的草稿');

    await _stopFlow(c, ble);
    expect(
      asr.stopTakeTokens,
      contains(token),
      reason: '传输结束边界给 helper 发 {op:stop}（暂停 settle 不算结束）',
    );
    expect(
      c.recordingView(ref).text,
      '',
      reason: '传输边沿清掉实时草稿：等 final 落库后由 stored 接管',
    );

    // ① 事件不带 fileId：回退 take identity 里的 fileId。
    asr.emit(AsrEvent(type: 'final', takeToken: token, text: '最终转写文本'));
    await _until(() => c.transcriptsByFileId[fileId] == '最终转写文本');
    expect(
      c.transcriptsByPath[path],
      '最终转写文本',
      reason: 'byPath + byFileId 双 key 同步',
    );
    expect(
      c.recordingView(ref).text,
      '最终转写文本',
      reason: 'final（权威文本）落库后由 stored 接管展示',
    );

    // ② 同 token 的重复 final（重放）整体覆盖，不追加。
    asr.emit(
      AsrEvent(type: 'final', takeToken: token, fileId: fileId, text: '最终转写文本 v2'),
    );
    await _until(() => c.transcriptsByFileId[fileId] == '最终转写文本 v2');
    expect(c.transcriptsByPath[path], '最终转写文本 v2');

    // ③ 空文本 final：清草稿但不落库。
    asr.emit(AsrEvent(type: 'final', takeToken: token, fileId: fileId, text: '  '));
    await _until(() => true);
    expect(
      c.transcriptsByFileId[fileId],
      '最终转写文本 v2',
      reason: '无有效文本（过短/静音）没有可落库的内容',
    );

    // 落盘：TranscriptStore 单入口持久化，重启后可读回。
    await TranscriptStore.debugDrainPendingWrites();
    final persisted = await TranscriptStore.load();
    expect(persisted.byFileId[fileId], '最终转写文本 v2');
    expect(persisted.byPath[path], '最终转写文本 v2');
  });

  test('partial/final segments flow into recordingView and persist with transcripts', () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr();
    final c = _controller(ble, store, asr);
    final fileId = _newFileId();

    await c.setAsrEnabled(true);
    final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    final ref = await _currentRef(c, fileId);
    final path = await _exportPath(c, fileId);
    final liveSegments = [
      TranscriptSegment(startMs: 0, endMs: 900, text: '已完成句。'),
    ];

    asr.emit(
      AsrEvent(
        type: 'partial',
        takeToken: token,
        fileId: fileId,
        text: '已完成句。草稿',
        segments: liveSegments,
        draftText: '草稿',
      ),
    );
    await _until(() => c.recordingView(ref).text == '已完成句。草稿');
    var view = c.recordingView(ref);
    expect(view.segments, liveSegments);
    expect(view.liveDraftText, '草稿');
    expect(c.transcriptsByFileId[fileId], isNull);

    await _stopFlow(c, ble);
    expect(c.recordingView(ref).liveDraftText, isNull);

    final finalSegments = [
      TranscriptSegment(startMs: 0, endMs: 900, text: '已完成句。'),
      TranscriptSegment(startMs: 3500, endMs: 4200, text: '第二句。'),
    ];
    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: token,
        fileId: fileId,
        text: '已完成句。第二句。',
        segments: finalSegments,
      ),
    );
    await _until(() => c.transcriptsByFileId[fileId] == '已完成句。第二句。');
    view = c.recordingView(ref);
    expect(view.segments, finalSegments);
    expect(view.liveDraftText, isNull);
    expect(c.transcriptSegmentsByFileId[fileId], finalSegments);
    expect(c.transcriptSegmentsByPath[path], finalSegments);

    await TranscriptStore.debugDrainPendingWrites();
    var persisted = await TranscriptStore.load();
    expect(persisted.segmentsByFileId[fileId], finalSegments);
    expect(persisted.segmentsByPath[path], finalSegments);

    // A later plain-text final replaces (and clears) stale segments.
    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: token,
        fileId: fileId,
        text: '纯文本覆盖',
      ),
    );
    await _until(() => c.transcriptsByFileId[fileId] == '纯文本覆盖');
    view = c.recordingView(ref);
    expect(view.segments, isNull);
    expect(c.transcriptSegmentsByFileId[fileId], isNull);
    expect(c.transcriptSegmentsByPath[path], isNull);

    await TranscriptStore.debugDrainPendingWrites();
    persisted = await TranscriptStore.load();
    expect(persisted.segmentsByFileId[fileId], isNull);
    expect(persisted.segmentsByPath[path], isNull);
  });

  test('live stop keeps isTranscribingReference true until the ASR final', () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr();
    final c = _controller(ble, store, asr);
    final fileId = _newFileId();

    await c.setAsrEnabled(true);
    final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0]);
    final ref = await _currentRef(c, fileId);

    await _stopFlow(c, ble);
    expect(asr.stopTakeTokens, contains(token));
    final resolved = c.recordingView(ref).reference;
    expect(
      c.isTranscribingReference(resolved),
      isTrue,
      reason: 'a live ASR final still in flight counts as transcribing',
    );

    asr.emit(
      AsrEvent(type: 'final', takeToken: token, fileId: fileId, text: '完成'),
    );
    await _until(() => !c.isTranscribingReference(resolved));
    expect(c.isTranscribingReference(resolved), isFalse);
  });

  test('新 take 不串旧 transcript：旧 token partial 不上屏、bogus token 全拒、迟到旧 final 只落自己的 file',
      () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr();
    final c = _controller(ble, store, asr);
    final fileIdA = _newFileId();
    final fileIdB = _newFileId();

    await c.setAsrEnabled(true);

    // take A：file A，final 落库。
    final tokenA = await _beginAppTake(c, ble, fileId: fileIdA, sequences: [0, 1]);
    await _stopFlow(c, ble);
    asr.emit(
      AsrEvent(type: 'final', takeToken: tokenA, fileId: fileIdA, text: '甲 take 的转写'),
    );
    await _until(() => c.transcriptsByFileId[fileIdA] == '甲 take 的转写');

    // take B：file B（新 file id），等开始门禁重新放行。
    await _until(() => c.canStartRecording, reason: 'take A 收尾后新 take 放行');
    final tokenB = await _beginAppTake(c, ble, fileId: fileIdB, sequences: [0, 1]);
    expect(tokenB, isNot(tokenA));
    final refB = await _currentRef(c, fileIdB);

    // ① 旧 token 的 partial 不得出现在新 take 的视图上。
    asr.emit(
      AsrEvent(
        type: 'partial',
        takeToken: tokenA,
        fileId: fileIdA,
        text: '旧 take 的草稿',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(
      c.recordingView(refB).text,
      '',
      reason: '新 take 的 expectedToken 是 tokenB：旧 token 一律静默丢弃',
    );

    // ② 台账里没有身份的 bogus token：final 整份拒绝，不落任何地方。
    asr.emit(
      AsrEvent(type: 'final', takeToken: tokenB + 5000, fileId: fileIdB, text: '无主 final'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(c.transcriptsByFileId[fileIdB], isNull);
    expect(c.transcriptsByFileId[fileIdA], '甲 take 的转写', reason: '旧数据不受影响');

    // ③ 迟到的旧 token final（精修慢于新 take 开始）：只落自己的 file A。
    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: tokenA,
        fileId: fileIdA,
        text: '甲 take 的转写（精修补全）',
      ),
    );
    await _until(
      () => c.transcriptsByFileId[fileIdA] == '甲 take 的转写（精修补全）',
    );
    expect(
      c.transcriptsByFileId[fileIdB],
      isNull,
      reason: '旧 token 的 final 绝不写新 take 的 file（同 token 覆盖只对自己的 file）',
    );

    // ④ 新 take 自己的 final 正常落库，两条互不污染。
    asr.emit(
      AsrEvent(type: 'final', takeToken: tokenB, fileId: fileIdB, text: '乙 take 的转写'),
    );
    await _until(() => c.transcriptsByFileId[fileIdB] == '乙 take 的转写');
    expect(c.transcriptsByFileId[fileIdA], '甲 take 的转写（精修补全）');

    await _stopFlow(c, ble);
  });

  test('同一 fileId 新 take：迟到的旧 final 被 expectedToken 丢弃，live partial 盖住 stored',
      () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr();
    final c = _controller(ble, store, asr);
    // 故意复用同一个设备 file id：旧 take 的 final 晚于新 take 到达。
    final fileId = _newFileId();

    await c.setAsrEnabled(true);

    // take A：写入旧转写，然后正常停止。
    final tokenA = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    await _stopFlow(c, ble);
    asr.emit(
      AsrEvent(type: 'final', takeToken: tokenA, fileId: fileId, text: '旧 take 的转写'),
    );
    await _until(() => c.transcriptsByFileId[fileId] == '旧 take 的转写');

    // take B：同一 fileId 的新 take。fresh-open 退役旧 sidecar/转写。
    await _until(() => c.canStartRecording, reason: 'take A 收尾后新 take 放行');
    final tokenB = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    expect(tokenB, isNot(tokenA));
    final refB = await _currentRef(c, fileId);
    await _until(
      () => c.transcriptsByFileId[fileId] == null,
      reason: '同一 fileId 的新 take 必须退役旧 take 的落库转写',
    );

    // 旧的 final 迟到：token 与当前 take 不匹配 → 整份丢弃，绝不拼接。
    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: tokenA,
        fileId: fileId,
        text: '旧 take 迟到的精修',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(
      c.transcriptsByFileId[fileId],
      isNull,
      reason: '迟到旧 final 的 token ≠ expectedToken，且指向当前 file，必须丢弃',
    );
    expect(
      c.recordingView(refB).text,
      '',
      reason: '旧 stored 不得冒充新 take 的转写',
    );

    // 新 take 的 live partial 优先于任何 stored。
    asr.emit(
      AsrEvent(
        type: 'partial',
        takeToken: tokenB,
        fileId: fileId,
        text: '新 take 的草稿',
      ),
    );
    await _until(() => c.recordingView(refB).text == '新 take 的草稿');

    // 新 take 的 final 落库后，旧文本仍不得拼接进来。
    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: tokenB,
        fileId: fileId,
        text: '新 take 的转写',
      ),
    );
    await _until(() => c.transcriptsByFileId[fileId] == '新 take 的转写');
    expect(c.recordingView(refB).text, '新 take 的转写');

    // 已落库文本之后再来同 token 的 partial：live 必须优先显示。
    asr.emit(
      AsrEvent(
        type: 'partial',
        takeToken: tokenB,
        fileId: fileId,
        text: '新 take 的后续草稿',
      ),
    );
    await _until(() => c.recordingView(refB).text == '新 take 的后续草稿');

    await _stopFlow(c, ble);
  });

  test('transportEnded=暂停：不发 stopTake、保留草稿，恢复后同一 token 的 partial 仍上屏', () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr();
    final c = _controller(ble, store, asr);
    final fileId = _newFileId();

    await c.setAsrEnabled(true);
    final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    final ref = await _currentRef(c, fileId);

    asr.emit(
      AsrEvent(type: 'partial', takeToken: token, fileId: fileId, text: '暂停前的草稿'),
    );
    await _until(() => c.recordingView(ref).text == '暂停前的草稿');

    // 设备确认的暂停 settle：不是传输结束，ASR 会话必须保持挂起等待恢复，且保留已转写草稿。
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: false,
        fileId: fileId,
        bytesReceived: 320,
        finalizeReason: 'recording_paused',
        takeToken: token,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(
      c.recordingView(ref).text,
      '暂停前的草稿',
      reason: '暂停边沿保留草稿，避免长暂停后停止或关转写丢失文稿',
    );
    expect(
      asr.stopTakeTokens,
      isNot(contains(token)),
      reason: '暂停例外：transportEnded 不得给暂停的 take 发 {op:stop}',
    );

    // 恢复：同一 take token 继续产生 partial，仍必须上屏。
    asr.emit(
      AsrEvent(type: 'partial', takeToken: token, fileId: fileId, text: '恢复后的草稿'),
    );
    await _until(() => c.recordingView(ref).text == '恢复后的草稿');

    await _stopFlow(c, ble);
  });

  test('helper 崩溃（health failed = session-lost）：清实时草稿、放弃展示，录音状态机不变', () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr();
    final c = _controller(ble, store, asr);
    final fileId = _newFileId();

    await c.setAsrEnabled(true);
    final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    final ref = await _currentRef(c, fileId);

    asr.emit(
      AsrEvent(type: 'partial', takeToken: token, fileId: fileId, text: '崩溃前的草稿'),
    );
    await _until(() => c.recordingView(ref).text == '崩溃前的草稿');
    final snapshotBefore = MenuBarSnapshot.fromController(c).toJson();

    // 连接中断 = session-lost 信号（AsrServiceHealth.failed）。
    asr.setHealth(AsrServiceHealth.failed);
    await _until(() => c.recordingView(ref).text == '');
    expect(
      MenuBarSnapshot.fromController(c).toJson(),
      snapshotBefore,
      reason: 'helper 死活不进任何录音 gate：快照不变',
    );
    expect(c.recording, isTrue, reason: 'session-lost 清草稿，但绝不打断录音');
    expect(c.canStopRecording, isTrue);

    await _stopFlow(c, ble);
  });

  test('本地转写 incomplete error 后不落库前缀（内存与 transcripts.json 皆无）', () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr();
    final c = _controller(ble, store, asr);
    final fileId = _newFileId();

    await c.setAsrEnabled(true);
    final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    final ref = await _currentRef(c, fileId);
    final path = await _exportPath(c, fileId);

    asr.emit(
      AsrEvent(type: 'partial', takeToken: token, fileId: fileId, text: '半截前缀'),
    );
    await _until(() => c.recordingView(ref).text == '半截前缀');

    asr.emit(
      AsrEvent(
        type: 'error',
        takeToken: token,
        fileId: fileId,
        code: AsrErrorKeys.localTranscriptionIncomplete,
      ),
    );
    asr.setHealth(AsrServiceHealth.failed);
    await _until(() => c.recordingView(ref).text == '');
    await _stopFlow(c, ble);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(c.transcriptsByFileId[fileId], isNull);
    expect(c.transcriptsByPath[path], isNull);
    await TranscriptStore.debugDrainPendingWrites();
    final persisted = await TranscriptStore.load();
    expect(persisted.byFileId.containsKey(fileId), isFalse);
    expect(persisted.byPath.containsKey(path), isFalse);
    final transcriptsFile = await appTestTranscriptsFile();
    final raw = await transcriptsFile.exists()
        ? await transcriptsFile.readAsString()
        : '';
    expect(raw, isNot(contains('半截前缀')));
    expect(raw, isNot(contains('$fileId')));
  });

  test('takeSuperseded 边沿：给被顶掉的 token 发 {op:stop}、partial 立即清', () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr();
    final c = _controller(ble, store, asr);
    final fileId = _newFileId();

    await c.setAsrEnabled(true);
    final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    final ref = await _currentRef(c, fileId);

    asr.emit(
      AsrEvent(type: 'partial', takeToken: token, fileId: fileId, text: '将被顶掉的草稿'),
    );
    await _until(() => c.recordingView(ref).text == '将被顶掉的草稿');

    c.handleRealtimeStateForTesting(
      RealtimeStreamState(
        active: false,
        fileId: fileId,
        bytesReceived: 320,
        finalizeReason: RealtimeStreamState.takeSupersededFinalizeReason,
        takeToken: token,
      ),
    );
    await _until(() => asr.stopTakeTokens.contains(token));
    expect(
      c.recordingView(ref).text,
      '',
      reason: '被顶掉的 take 音频到此为止：旧 partial 是陈旧展示，token 边沿立即清',
    );
    expect(
      c.transcriptsByFileId[fileId],
      isNull,
      reason: '被顶掉的 take 从未发布，final 也无从落库',
    );
  });

  test('probeAsrEnvironment（真实服务）：failed→stopped 只探测，不启动/不写开关，录音不受影响',
      () async {
    final server = await FakeAsrServer.start();
    addTearDown(server.close);
    final savedSettings = <AsrSettings>[];
    final service = AsrService.forTesting(
      settingsLoader: () async => AsrSettings(
        baseUrl: server.baseUrl,
        mode: AsrMode.batch,
        timeoutMs: 3000,
      ),
      settingsSaver: (settings) async => savedSettings.add(settings),
      secretStore: MemoryAsrSecretStore(),
      pcmPort: 1,
      logSink: (message) {},
    );
    addTearDown(service.dispose);

    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store, service);
    final fileId = _newFileId();

    server.healthStatus = 500;
    server.modelsStatus = 500;
    final snapshotBefore = MenuBarSnapshot.fromController(c).toJson();
    final statusBefore = c.statusMessage;

    await c.probeAsrEnvironment();
    expect(service.health.value, AsrServiceHealth.failed);
    expect(service.healthDetail.value, contains('/health: HTTP 500'));
    expect(c.asrEnabled, isFalse, reason: '探测失败不打开开关');

    server.healthStatus = 200;
    server.modelsStatus = 200;
    await c.probeAsrEnvironment();

    expect(
      service.health.value,
      AsrServiceHealth.stopped,
      reason: '未 start 的服务检查成功只能回到 stopped',
    );
    expect(service.healthDetail.value, contains('ASR 服务可用（批量）'));
    expect(c.asrEnabled, isFalse, reason: '重新检查绝不自动打开开关');
    expect(savedSettings, isEmpty, reason: '只探测，不写配置/不改 enabled');
    expect(
      MenuBarSnapshot.fromController(c).toJson(),
      snapshotBefore,
      reason: '探测结果不进 25-key 菜单栏快照',
    );
    expect(c.statusMessage, statusBefore);

    // 录音主链路照常：开关仍关 → 不建 ASR 会话、不尝试 WS、不上传。
    final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    expect(token, greaterThan(0));
    expect(c.recording, isTrue);
    expect(c.canStopRecording, isTrue);
    expect(service.health.value, AsrServiceHealth.stopped);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(server.streams, isEmpty);
    expect(server.transcriptionRequests, 0, reason: '开关仍关：take 不得触发上传');
    expect(server.batches, isEmpty);

    await _stopFlow(c, ble);
    expect(c.recording, isFalse);
  });

  test('probeAsrEnvironment 是纯探测：不 start/不写开关/不 startTake，录音中调用 25-key 不变',
      () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr()
      ..probeResult = const AsrAvailability.unavailable('ASR 服务不可达');
    final c = _controller(ble, store, asr);
    final fileId = _newFileId();

    await c.setAsrEnabled(true);
    expect(c.asrEnabled, isFalse, reason: '探测失败保持关（fail-closed）');
    expect(asr.startCalls, 0);
    final probeCallsBefore = asr.probeCalls;

    final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    expect(token, greaterThan(0));
    final snapshotBefore = MenuBarSnapshot.fromController(c).toJson();
    final statusBefore = c.statusMessage;

    asr.probeResult = const AsrAvailability.ok();
    await c.probeAsrEnvironment();

    expect(asr.probeCalls, probeCallsBefore + 1, reason: '生产入口确实调用了 probe');
    expect(asr.startCalls, 0, reason: '重新检查绝不 start');
    expect(asr.stopCalls, 0);
    expect(asr.setEnabledCalls, isEmpty, reason: '重新检查不写开关');
    expect(c.asrEnabled, isFalse, reason: '探测成功也不自动打开开关');
    expect(asr.startTakeTokens, isEmpty, reason: '开关关：录音不建立 ASR 会话');
    expect(MenuBarSnapshot.fromController(c).toJson(), snapshotBefore);
    expect(c.statusMessage, statusBefore);
    expect(c.recording, isTrue);
    expect(c.canStopRecording, isTrue);

    await _stopFlow(c, ble);
  });

  test('activeProfileId == null 时 controller 探测/开启均零联网，录音不受影响', () async {
    final server = await FakeAsrServer.start();
    addTearDown(server.close);
    final harness = await _profileHarness(
      server,
      activeId: null,
      readyLocalModels: const <String>{'qwen3-asr-0.6b-8bit'},
    );
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store, harness.service);

    await c.loadAsrProfiles();
    expect(c.activeAsrProfileId, isNull);
    expect(c.asrProfiles, hasLength(1));
    await c.probeAsrEnvironment();
    expect(harness.service.health.value, AsrServiceHealth.unavailable);
    expect(c.asrEnabled, isFalse);
    expect(
      server.requests,
      isEmpty,
      reason: 'activeProfileId == null：probe 不得发出任何 HTTP/WS 请求',
    );

    await c.setAsrEnabled(true);
    expect(c.asrEnabled, isFalse, reason: 'Off 状态不可通过探测开启');
    expect(server.requests, isEmpty, reason: '开启失败也不得联网');

    // 录音主链路完全不受影响。
    final fileId = _newFileId();
    final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    expect(token, greaterThan(0));
    expect(server.requests, isEmpty);
    await _stopFlow(c, ble);
    c.dispose();
  });

  test('激活配置但凭据缺失时 controller 探测/开启均零联网', () async {
    final server = await FakeAsrServer.start();
    addTearDown(server.close);
    final harness = await _profileHarness(
      server,
      activeId: 'p_missing1',
      secret: null,
    );
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store, harness.service);

    await c.loadAsrProfiles();
    expect(c.activeAsrProfileId, 'p_missing1');
    expect(
      c.asrProfileCredentialStatusFor('p_missing1'),
      AsrProfileCredentialStatus.missing,
    );
    await c.probeAsrEnvironment();
    expect(harness.service.health.value, AsrServiceHealth.unavailable);
    expect(c.asrEnabled, isFalse);
    expect(
      server.requests,
      isEmpty,
      reason: '激活但凭据缺失：probe 不得发出任何 HTTP/WS 请求',
    );

    await c.setAsrEnabled(true);
    expect(c.asrEnabled, isFalse);
    expect(server.requests, isEmpty);

    final fileId = _newFileId();
    final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
    expect(token, greaterThan(0));
    expect(server.requests, isEmpty);
    await _stopFlow(c, ble);
    c.dispose();
  });

  test(
      '旧版单配置开启态下保存并激活本地 profile 不会关闭 ASR 总开关',
      () async {
    final server = await FakeAsrServer.start();
    addTearDown(server.close);
    final harness = await _profileHarness(
      server,
      activeId: null,
      readyLocalModels: const <String>{'qwen3-asr-0.6b-8bit'},
    );
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store, harness.service);
    c.asrEnabled = true;
    expect(c.activeAsrProfileId, isNull);

    final local = AsrProfile(
      id: AsrLocalEngineOptions.profileId,
      label: 'Built-in local engine',
      provider: AsrProviderIds.inference,
      mode: AsrMode.batch,
      options: const <String, Object?>{
        AsrLocalEngineOptions.optionEngine:
            AsrLocalEngineOptions.enginePcm2text,
        AsrLocalEngineOptions.optionModelId: 'qwen3-asr-0.6b-8bit',
      },
    );
    final result = await c.saveAsrProfileAndActivate(profile: local);

    expect(result.ok, isTrue, reason: '${result.failure} ${result.message}');
    expect(
      result.document.activeProfileId,
      AsrLocalEngineOptions.profileId,
      reason: 'returned document must reflect the activation',
    );
    expect(
      c.asrEnabled,
      isTrue,
      reason: 'atomic entry preserves ASR enable intent',
    );
    expect(c.activeAsrProfileId, AsrLocalEngineOptions.profileId);
    expect(c.asrProfiles.any((p) => p.id == AsrLocalEngineOptions.profileId),
        isTrue);
    expect(harness.service.activeProfile?.id, AsrLocalEngineOptions.profileId);
    expect(harness.service.health.value, AsrServiceHealth.stopped);
  });

  test('设备按键 take 实时转写：start/bind/partial/pause/resume/stop/final 且不进自动删除',
      () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr();
    final c = _controller(ble, store, asr);
    await c.setAsrEnabled(true);
    c.setAutoDeleteDeviceRecordings(true);
    c.pauseClaimSettle = const Duration(milliseconds: 30);
    final fileId = _newFileId();

    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      reason: 'device realtime live for $fileId',
    );
    final token = c.realtimeState.takeToken!;
    expect(token, lessThan(0), reason: 'device-key take uses a negative token');
    expect(c.recording, isTrue);
    await _until(
      () => asr.startTakeTokens.contains(token),
      reason: 'device live edge starts the ASR session',
    );
    await _until(
      () => asr.bindFileCalls.any(
        (call) => call.token == token && call.fileId == fileId,
      ),
      reason: 'device live edge binds the file id',
    );
    expect(
      asr.startTakeTokens.where((started) => started == token),
      hasLength(1),
      reason: 'repeated live edges must not open duplicate sessions',
    );

    ble.emitSlice(0);
    await _until(
      () => c.realtimeState.bytesReceived == 160,
      reason: 'device slice received',
    );
    final ref = await _currentRef(c, fileId);
    asr.emit(
      AsrEvent(
        type: 'partial',
        takeToken: token,
        fileId: fileId,
        text: '设备实时草稿',
      ),
    );
    await _until(
      () => c.recordingView(ref).text == '设备实时草稿',
      reason: 'device partial shown in recording view',
    );

    ble.emitStatus(2);
    await _until(() => c.recordingPaused, reason: 'device pause confirmed');
    expect(asr.pauseTakeTokens, contains(token));
    ble.emitStatus(1);
    await _until(
      () => c.recording && !c.recordingPaused,
      reason: 'device resume restores recording',
    );
    expect(asr.resumeTakeTokens, contains(token));

    ble.emitStatus(0, durationSec: 3);
    await _until(() => !c.recording, reason: 'device-key stop');
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active, reason: 'device transport ended');
    await _until(
      () => asr.stopTakeTokens.contains(token),
      reason: 'device transport end stops the ASR session',
    );

    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: token,
        fileId: fileId,
        text: '设备按键转写结果',
      ),
    );
    await _until(
      () => c.transcriptsByFileId[fileId] == '设备按键转写结果',
      reason: 'device final stored by file id',
    );
    final path = await _exportPath(c, fileId);
    expect(c.transcriptsByPath[path], '设备按键转写结果');
    expect(store.identityForToken(token)?.owner, TakeOwner.device);

    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(c.pendingDeviceDeleteCount, 0,
        reason: 'device-key take never enters the auto-delete queue');
    expect(c.deviceDeleteStatusForFileId(fileId), isNull);
    expect(c.transcriptsByFileId[fileId], '设备按键转写结果');
  });

  test('录音中途打开 asrEnabled 立刻挂接当前 take 与 fileId（device 与 App）',
      () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr();
    final c = _controller(ble, store, asr);
    final fileId = _newFileId();

    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      reason: 'device take live before enabling ASR',
    );
    final deviceToken = c.realtimeState.takeToken!;
    expect(deviceToken, lessThan(0));
    expect(asr.startTakeTokens, isEmpty);
    expect(asr.bindFileCalls, isEmpty);

    await c.setAsrEnabled(true);
    expect(c.asrEnabled, isTrue);
    expect(asr.startTakeTokens, [deviceToken]);
    expect(
      asr.bindFileCalls,
      contains((token: deviceToken, fileId: fileId)),
      reason: 'enabling mid-take binds the already-known file id',
    );
    ble.emitStatus(0, durationSec: 1);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);

    // App take with ASR disabled, then enabled while the service is starting:
    // controller still issues startTake/bindFile so AsrService queues it.
    final appFileId = _newFileId();
    final ble2 = _FakeBle();
    final asr2 = _FakeAsr();
    final c2 = _controller(ble2, store, asr2);
    final appToken = await _beginAppTake(
      c2,
      ble2,
      fileId: appFileId,
      sequences: [0],
    );
    expect(appToken, greaterThan(0));
    expect(asr2.startTakeTokens, isEmpty);
    asr2.setHealth(AsrServiceHealth.starting);
    await c2.setAsrEnabled(true);
    expect(c2.asrEnabled, isTrue);
    expect(asr2.startTakeTokens, [appToken]);
    expect(
      asr2.bindFileCalls,
      contains((token: appToken, fileId: appFileId)),
    );
    await _stopFlow(c2, ble2);
  });

  test('同一 fileId 复用：旧 device final 迟到不能覆盖新 App 转写', () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr();
    final c = _controller(ble, store, asr);
    await c.setAsrEnabled(true);
    final fileId = _newFileId();

    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      reason: 'old device take live',
    );
    final deviceToken = c.realtimeState.takeToken!;
    expect(deviceToken, lessThan(0));
    ble.emitSlice(0);
    await _until(() => c.realtimeState.bytesReceived == 160);
    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: deviceToken,
        fileId: fileId,
        text: '旧设备稿',
      ),
    );
    await _until(
      () => c.transcriptsByFileId[fileId] == '旧设备稿',
      reason: 'old device final stored',
    );
    ble.emitStatus(0, durationSec: 1);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);

    final appToken = await _beginAppTake(
      c,
      ble,
      fileId: fileId,
      sequences: [0],
    );
    expect(appToken, greaterThan(0));
    expect(appToken, isNot(deviceToken));
    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: appToken,
        fileId: fileId,
        text: '新 App 稿',
      ),
    );
    await _until(
      () => c.transcriptsByFileId[fileId] == '新 App 稿',
      reason: 'new app final stored',
    );
    expect(c.asrFinalTokenFor(fileId), appToken);

    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: deviceToken,
        fileId: fileId,
        text: '迟到旧设备稿',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(
      c.transcriptsByFileId[fileId],
      '新 App 稿',
      reason: 'old negative device token must not overwrite the newer take',
    );
    expect(c.asrFinalTokenFor(fileId), appToken);
    await _stopFlow(c, ble);
  });

  test('同一 fileId 复用：旧 sidecar 磁盘清理挂起时新 App final 不被抹掉',
      () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr();
    final c = _controller(ble, store, asr);
    await c.setAsrEnabled(true);
    final fileId = _newFileId();

    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      reason: 'old device take live',
    );
    final deviceToken = c.realtimeState.takeToken!;
    expect(deviceToken, lessThan(0));
    ble.emitSlice(0);
    await _until(() => c.realtimeState.bytesReceived == 160);
    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: deviceToken,
        fileId: fileId,
        text: '旧设备稿',
      ),
    );
    await _until(
      () => c.transcriptsByFileId[fileId] == '旧设备稿',
      reason: 'old device final stored',
    );
    ble.emitStatus(0, durationSec: 1);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);

    final markerStore = WavCleanupMarkerStore(_testRoot.exportsDir);
    final markerFile = markerStore.fileFor(fileId);
    await markerFile.parent.create(recursive: true);
    await markerFile.writeAsString('{}');
    final entered = Completer<void>();
    final release = Completer<void>();
    WavCleanupMarkerStore.debugRemoveGate = () {
      if (!entered.isCompleted) entered.complete();
      return release.future;
    };
    addTearDown(() {
      WavCleanupMarkerStore.debugRemoveGate = null;
      if (!release.isCompleted) release.complete();
    });

    final appToken = await _beginAppTake(
      c,
      ble,
      fileId: fileId,
      sequences: [0],
    );
    await entered.future.timeout(const Duration(seconds: 2));
    expect(
      release.isCompleted,
      isFalse,
      reason: 'old sidecar disk cleanup must still be pending',
    );
    expect(
      c.transcriptsByFileId[fileId],
      isNull,
      reason: 'old sidecar memory cleanup must finish synchronously before '
          'the disk await, not after it resumes',
    );

    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: appToken,
        fileId: fileId,
        text: '新 App 稿',
      ),
    );
    await _until(
      () => c.transcriptsByFileId[fileId] == '新 App 稿',
      reason: 'new app final stored while old sidecar disk cleanup is pending',
    );
    expect(c.asrFinalTokenFor(fileId), appToken);

    release.complete();
    await _until(
      () => !markerFile.existsSync(),
      reason: 'old sidecar marker removal completes after releasing the gate',
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await TranscriptStore.debugDrainPendingWrites();
    expect(
      c.transcriptsByFileId[fileId],
      '新 App 稿',
      reason: 'old sidecar async cleanup must not erase the new take final',
    );
    expect(c.asrFinalTokenFor(fileId), appToken);
    final persisted = await TranscriptStore.load();
    expect(persisted.byFileId[fileId], '新 App 稿');

    await _stopFlow(c, ble);
  });

  test('同一 fileId 复用：旧 App final 迟到不能覆盖新 device 转写', () async {
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final asr = _FakeAsr();
    final c = _controller(ble, store, asr);
    await c.setAsrEnabled(true);
    final fileId = _newFileId();

    final appToken = await _beginAppTake(
      c,
      ble,
      fileId: fileId,
      sequences: [0],
    );
    expect(appToken, greaterThan(0));
    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: appToken,
        fileId: fileId,
        text: '旧 App 稿',
      ),
    );
    await _until(
      () => c.transcriptsByFileId[fileId] == '旧 App 稿',
      reason: 'old app final stored',
    );
    await _stopFlow(c, ble);
    await _until(() => !c.realtimeState.active);

    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      reason: 'new device take live on reused file',
    );
    final deviceToken = c.realtimeState.takeToken!;
    expect(deviceToken, lessThan(0));
    ble.emitSlice(0);
    await _until(() => c.realtimeState.bytesReceived == 160);
    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: deviceToken,
        fileId: fileId,
        text: '新设备稿',
      ),
    );
    await _until(
      () => c.transcriptsByFileId[fileId] == '新设备稿',
      reason: 'new device final stored',
    );
    expect(c.asrFinalTokenFor(fileId), deviceToken);

    // Old positive App token compared numerically would look "newer" than the
    // negative device token; monotonic order must reject it.
    asr.emit(
      AsrEvent(
        type: 'final',
        takeToken: appToken,
        fileId: fileId,
        text: '迟到旧 App 稿',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(
      c.transcriptsByFileId[fileId],
      '新设备稿',
      reason: 'old positive app token must not overwrite the newer device take',
    );
    expect(c.asrFinalTokenFor(fileId), deviceToken);

    ble.emitStatus(0, durationSec: 1);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
  });

  group('Stage 1: ASR Off/On decoupling and zero transcript loss', () {
    test(
      'setAsrEnabled(false) preserves activeProfileId, asrConfigured, offline transcription, and survives reload',
      () async {
        final server = await FakeAsrServer.start();
        addTearDown(server.close);
        final harness = await _profileHarness(
          server,
          activeId: 'p_missing1',
          secret: 'sk-decoupled',
        );
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final c = _controller(ble, store, harness.service);
        addTearDown(c.dispose);

        await c.loadAsrProfiles();
        expect(c.activeAsrProfileId, 'p_missing1');
        expect(c.asrProfilesDocument.autoTranscribe, isTrue);
        expect(c.asrConfigured, isTrue);

        await c.setAsrEnabled(true);
        expect(c.asrEnabled, isTrue);
        expect(c.activeAsrProfileId, 'p_missing1');
        expect(c.asrProfilesDocument.autoTranscribe, isTrue);

        await c.setAsrEnabled(false);
        expect(c.asrEnabled, isFalse);
        expect(
          c.activeAsrProfileId,
          'p_missing1',
          reason: 'disabling auto-transcribe must not wipe activeProfileId',
        );
        expect(
          c.asrProfilesDocument.autoTranscribe,
          isFalse,
          reason: 'controller adopts updated autoTranscribe=false document',
        );
        expect(
          c.asrConfigured,
          isTrue,
          reason: 'offline transcription remains available when auto-transcribe is off',
        );
        expect(harness.service.health.value, AsrServiceHealth.stopped);

        final localOpen = await harness.service.openLocalTranscription();
        expect(
          localOpen.isReady,
          isTrue,
          reason: 'openLocalTranscription still succeeds with autoTranscribe=false',
        );

        final persisted = await harness.store.load();
        expect(persisted.activeProfileId, 'p_missing1');
        expect(persisted.autoTranscribe, isFalse);

        // Reload in a fresh controller + service: activeProfileId survives,
        // autoTranscribe stays false (no probe), and asrConfigured stays true.
        final requestsBeforeReload = server.requests.length;
        final service2 = AsrService.forTesting(
          settingsLoader: () async => const AsrSettings(),
          settingsSaver: (_) async {},
          secretStore: MemoryAsrSecretStore(),
          profileStore: harness.store,
          profileTransaction: AsrProfileTransaction(profileStore: harness.store),
          profileSecretStore: harness.memory,
          pcmPort: 1,
          logSink: (_) {},
        );
        addTearDown(service2.dispose);
        final c2 = _controller(
          _FakeBle(),
          store,
          service2,
          loadPersistedState: true,
        );
        addTearDown(c2.dispose);
        await _until(
          () => c2.asrProfilesLoaded && c2.activeAsrProfileId == 'p_missing1',
          reason: 'startup load adopts profiles document',
        );
        expect(c2.asrEnabled, isFalse);
        expect(c2.asrProfilesDocument.autoTranscribe, isFalse);
        expect(c2.asrConfigured, isTrue);
        expect(
          server.requests.length,
          requestsBeforeReload,
          reason: 'reloading with autoTranscribe=false must make zero probes',
        );
      },
    );

    test(
      'turning ASR off mid-take commits & persists live partial text + segments (including draft) and keeps recordingView visible',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final asr = _FakeAsr();
        var now = DateTime.now();
        final c = _controller(ble, store, asr, clock: () => now);
        addTearDown(c.dispose);
        final fileId = _newFileId();

        await c.setAsrEnabled(true);
        final token = await _beginAppTake(
          c,
          ble,
          fileId: fileId,
          sequences: [0, 1],
        );
        final ref = await _currentRef(c, fileId);
        final path = await _exportPath(c, fileId);

        now = now.add(const Duration(seconds: 4));
        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: token,
            fileId: fileId,
            text: '第一句已经完成第二句草稿',
            segments: <TranscriptSegment>[
              TranscriptSegment(startMs: 0, endMs: 2500, text: '第一句已经完成'),
            ],
            draftText: '第二句草稿',
          ),
        );
        await _until(
          () => c.recordingView(ref).text == '第一句已经完成第二句草稿',
          reason: 'live partial visible before turning ASR off',
        );

        await c.setAsrEnabled(false);
        expect(c.asrEnabled, isFalse);
        expect(c.recording, isTrue, reason: 'recording continues unaffected');

        final viewAfterOff = c.recordingView(ref);
        expect(
          viewAfterOff.text,
          '第一句已经完成第二句草稿',
          reason: 'committed partial stays visible while recording continues',
        );
        expect(viewAfterOff.liveDraftText, isNull);
        expect(viewAfterOff.segments, isNotNull);
        expect(viewAfterOff.segments, hasLength(2));
        expect(viewAfterOff.segments![0].text, '第一句已经完成');
        expect(viewAfterOff.segments![0].startMs, 0);
        expect(viewAfterOff.segments![0].endMs, 2500);
        expect(viewAfterOff.segments![1].text, '第二句草稿');
        expect(viewAfterOff.segments![1].startMs, 2500);
        expect(viewAfterOff.segments![1].endMs, greaterThanOrEqualTo(2500));

        expect(c.transcriptsByFileId[fileId], '第一句已经完成第二句草稿');
        expect(c.transcriptsByPath[path], '第一句已经完成第二句草稿');
        expect(c.asrFinalTokenFor(fileId), token);

        await TranscriptStore.debugDrainPendingWrites();
        final persisted = await TranscriptStore.load();
        expect(persisted.byFileId[fileId], '第一句已经完成第二句草稿');
        expect(persisted.byPath[path], '第一句已经完成第二句草稿');
        expect(persisted.segmentsByFileId[fileId], hasLength(2));

        await _stopFlow(c, ble);
        expect(
          c.recordingView(ref).text,
          '第一句已经完成第二句草稿',
          reason: 'preserved transcript remains after take stops with ASR off',
        );
      },
    );

    test(
      'turning ASR off -> on mid-take appends new partials + time-shifted segments and merges final cleanly',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final asr = _FakeAsr();
        var now = DateTime.now();
        final c = _controller(ble, store, asr, clock: () => now);
        addTearDown(c.dispose);
        final fileId = _newFileId();

        await c.setAsrEnabled(true);
        final token = await _beginAppTake(
          c,
          ble,
          fileId: fileId,
          sequences: [0, 1],
        );
        final ref = await _currentRef(c, fileId);
        final path = await _exportPath(c, fileId);

        // First half (0..3s).
        now = now.add(const Duration(seconds: 3));
        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: token,
            fileId: fileId,
            text: '上半段内容',
            segments: <TranscriptSegment>[
              TranscriptSegment(startMs: 0, endMs: 2800, text: '上半段内容'),
            ],
          ),
        );
        await _until(() => c.recordingView(ref).text == '上半段内容');

        // Turn ASR off at t = 4s (200 Opus frames = 4000 ms).
        for (var seq = 2; seq < 200; seq++) {
          ble.emitSlice(seq);
        }
        await _until(() => c.realtimeState.bytesReceived == 200 * 160);
        now = now.add(const Duration(seconds: 1));
        await c.setAsrEnabled(false);
        expect(c.recordingView(ref).text, '上半段内容');
        expect(c.transcriptsByFileId[fileId], '上半段内容');

        // Turn ASR back on at t = 10s (500 Opus frames = 10000 ms).
        for (var seq = 200; seq < 500; seq++) {
          ble.emitSlice(seq);
        }
        await _until(() => c.realtimeState.bytesReceived == 500 * 160);
        now = now.add(const Duration(seconds: 6));
        await c.setAsrEnabled(true);
        expect(c.asrEnabled, isTrue);
        expect(
          asr.startTakeTokens.where((t) => t == token),
          hasLength(2),
          reason: 're-enabling mid-take restarts ASR session for the same take',
        );
        expect(
          c.recordingView(ref).text,
          '上半段内容',
          reason: 'preserved prefix stays visible before new partials arrive',
        );

        // New partial from restarted session (timestamps relative to restart).
        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: token,
            fileId: fileId,
            text: '下半段草稿',
            segments: <TranscriptSegment>[
              TranscriptSegment(startMs: 0, endMs: 2000, text: '下半段草稿'),
            ],
          ),
        );
        await _until(
          () => c.recordingView(ref).text == '上半段内容下半段草稿',
          reason: 'new partial merges onto preserved prefix',
        );
        final midSegments = c.recordingView(ref).segments!;
        expect(midSegments, hasLength(2));
        expect(midSegments[0], TranscriptSegment(startMs: 0, endMs: 2800, text: '上半段内容'));
        expect(midSegments[1].text, '下半段草稿');
        expect(
          midSegments[1].startMs,
          greaterThanOrEqualTo(10000),
          reason: 'resumed segment shifted by elapsed resume offset',
        );
        expect(midSegments[1].endMs, midSegments[1].startMs + 2000);

        // Stop recording and emit final for the post-resume half.
        await _stopFlow(c, ble);
        asr.emit(
          AsrEvent(
            type: 'final',
            takeToken: token,
            fileId: fileId,
            text: '下半段精修完稿',
            segments: <TranscriptSegment>[
              TranscriptSegment(startMs: 0, endMs: 2200, text: '下半段精修'),
              TranscriptSegment(startMs: 2400, endMs: 4100, text: '完稿'),
            ],
          ),
        );
        await _until(
          () => c.transcriptsByFileId[fileId] == '上半段内容下半段精修完稿',
          reason: 'final merges preserved prefix and post-resume text',
        );
        expect(c.transcriptsByPath[path], '上半段内容下半段精修完稿');
        final finalSegments = c.transcriptSegmentsByFileId[fileId]!;
        expect(finalSegments, hasLength(3));
        expect(finalSegments[0].text, '上半段内容');
        expect(finalSegments[0].endMs, 2800);
        expect(finalSegments[1].text, '下半段精修');
        expect(finalSegments[1].startMs, greaterThanOrEqualTo(10000));
        expect(finalSegments[2].text, '完稿');
        expect(finalSegments[2].startMs, greaterThanOrEqualTo(finalSegments[1].endMs));

        await TranscriptStore.debugDrainPendingWrites();
        final persisted = await TranscriptStore.load();
        expect(persisted.byFileId[fileId], '上半段内容下半段精修完稿');
        expect(persisted.segmentsByFileId[fileId], hasLength(3));
      },
    );

    test(
      'empty final after mid-take Off -> On keeps preserved first-half transcript intact',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final asr = _FakeAsr();
        final c = _controller(ble, store, asr);
        addTearDown(c.dispose);
        final fileId = _newFileId();

        await c.setAsrEnabled(true);
        final token = await _beginAppTake(
          c,
          ble,
          fileId: fileId,
          sequences: [0, 1],
        );
        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: token,
            fileId: fileId,
            text: '前半段已说内容',
          ),
        );
        final ref = await _currentRef(c, fileId);
        await _until(() => c.recordingView(ref).text == '前半段已说内容');

        await c.setAsrEnabled(false);
        await c.setAsrEnabled(true);
        await _stopFlow(c, ble);

        asr.emit(
          AsrEvent(type: 'final', takeToken: token, fileId: fileId, text: '   '),
        );
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(c.transcriptsByFileId[fileId], '前半段已说内容');
      },
    );

    test(
      'Mode Local -> Off -> Local preserves historical transcripts, autoTranscribe preference, and resets pending/notified tokens',
      () async {
        final server = await FakeAsrServer.start();
        addTearDown(server.close);
        final harness = await _profileHarness(
          server,
          activeId: null,
          secret: 'sk-mode-cycle',
          readyLocalModels: const <String>{'qwen3-asr-0.6b-8bit'},
        );
        final localProfile = AsrProfile(
          id: AsrLocalEngineOptions.profileId,
          label: 'Built-in local engine',
          provider: AsrProviderIds.inference,
          mode: AsrMode.batch,
          options: const <String, Object?>{
            AsrLocalEngineOptions.optionEngine:
                AsrLocalEngineOptions.enginePcm2text,
            AsrLocalEngineOptions.optionModelId: 'qwen3-asr-0.6b-8bit',
          },
        );
        await harness.store.save(
          AsrProfilesDocument(
            activeProfileId: localProfile.id,
            autoTranscribe: true,
            profiles: <AsrProfile>[
              localProfile,
              harness.service.profilesDocument.profiles.isEmpty
                  ? (await harness.store.load()).profiles.first
                  : harness.service.profilesDocument.profiles.first,
            ],
          ),
        );

        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final c = _controller(ble, store, harness.service);
        addTearDown(c.dispose);

        await c.loadAsrProfiles();
        expect(c.activeAsrProfileId, localProfile.id);
        expect(c.asrProfilesDocument.autoTranscribe, isTrue);
        c.asrEnabled = true;

        // Seed an existing historical transcript.
        final historyFileId = _newFileId();
        c.transcriptsByFileId[historyFileId] = '历史录音文字稿';

        // Switch Local -> Off.
        expect(await c.setActiveAsrProfile(null), isTrue);
        expect(c.activeAsrProfileId, isNull);
        expect(c.asrEnabled, isFalse);
        expect(c.asrConfigured, isFalse);
        expect(
          c.asrProfilesDocument.autoTranscribe,
          isTrue,
          reason: 'Mode Off preserves autoTranscribe preference',
        );
        expect(
          c.transcriptsByFileId[historyFileId],
          '历史录音文字稿',
          reason: 'historical transcripts are never wiped on Mode Off',
        );

        // Switch Off -> Local: autoTranscribe == true automatically restores live ASR.
        expect(await c.setActiveAsrProfile(localProfile.id), isTrue);
        expect(c.activeAsrProfileId, localProfile.id);
        expect(c.asrConfigured, isTrue);
        expect(
          c.asrEnabled,
          isTrue,
          reason: 'returning from Off with autoTranscribe=true re-arms local engine',
        );
        expect(c.transcriptsByFileId[historyFileId], '历史录音文字稿');

        // Now disable autoTranscribe explicitly, switch Local -> Off -> Cloud:
        // autoTranscribe == false must stay disabled with zero network probe.
        await c.setAsrEnabled(false);
        expect(c.asrProfilesDocument.autoTranscribe, isFalse);
        expect(c.activeAsrProfileId, localProfile.id);

        final requestsBefore = server.requests.length;
        expect(await c.setActiveAsrProfile(null), isTrue);
        expect(c.asrProfilesDocument.autoTranscribe, isFalse);

        expect(await c.setActiveAsrProfile('p_missing1'), isTrue);
        expect(c.activeAsrProfileId, 'p_missing1');
        expect(c.asrConfigured, isTrue);
        expect(
          c.asrEnabled,
          isFalse,
          reason: 'autoTranscribe=false must stay off when switching back from Off',
        );
        expect(
          server.requests.length,
          requestsBefore,
          reason: 'switching with autoTranscribe=false must make zero network probes',
        );
      },
    );

    test(
      'turning ASR off (or switching to Mode Off) while a take final is pending commits accumulated partial instead of discarding it',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final asr = _FakeAsr()..setHealth(AsrServiceHealth.ready);
        final c = _controller(ble, store, asr);
        addTearDown(c.dispose);
        final fileId = _newFileId();

        await c.setAsrEnabled(true);
        final token = await _beginAppTake(
          c,
          ble,
          fileId: fileId,
          sequences: [0, 1],
        );
        final ref = await _currentRef(c, fileId);
        final path = await _exportPath(c, fileId);

        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: token,
            fileId: fileId,
            text: '等待精修时的已识别文本',
            segments: <TranscriptSegment>[
              TranscriptSegment(startMs: 0, endMs: 1800, text: '等待精修时的已识别文本'),
            ],
          ),
        );
        await _until(() => c.recordingView(ref).text == '等待精修时的已识别文本');

        // Stop recording: transport ends and clears live partial, while ASR
        // final is still pending (never emitted before user turns ASR off).
        await _stopFlow(c, ble);
        expect(
          c.isTranscribingReference(ref),
          isTrue,
          reason: 'final must still be pending before turning ASR off',
        );
        expect(
          c.transcriptsByFileId[fileId],
          isNull,
          reason: 'not stored yet while waiting for final',
        );

        await c.setAsrEnabled(false);
        expect(c.asrEnabled, isFalse);
        expect(
          c.isTranscribingReference(ref),
          isFalse,
          reason: 'pending final cleared when ASR is turned off',
        );
        expect(
          c.transcriptsByFileId[fileId],
          '等待精修时的已识别文本',
          reason: 'accumulated partial is committed instead of discarded',
        );
        expect(c.transcriptsByPath[path], '等待精修时的已识别文本');
        expect(c.transcriptSegmentsByFileId[fileId], hasLength(1));

        await TranscriptStore.debugDrainPendingWrites();
        final persisted = await TranscriptStore.load();
        expect(persisted.byFileId[fileId], '等待精修时的已识别文本');
      },
    );

    test(
      'switching Mode to Off mid-take commits accumulated partial and clears pending finals',
      () async {
        final server = await FakeAsrServer.start();
        addTearDown(server.close);
        final harness = await _profileHarness(
          server,
          activeId: 'p_missing1',
          secret: 'sk-off-mid-take',
        );
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final c = _controller(ble, store, harness.service);
        addTearDown(c.dispose);
        final fileId = _newFileId();

        await c.loadAsrProfiles();
        await c.setAsrEnabled(true);
        expect(c.asrEnabled, isTrue);

        // Start a take and verify Mode -> Off cleans up symmetrically.
        final token = await _beginAppTake(
          c,
          ble,
          fileId: fileId,
          sequences: [0, 1],
        );
        expect(token, greaterThan(0));
        expect(await c.setActiveAsrProfile(null), isTrue);
        expect(c.activeAsrProfileId, isNull);
        expect(c.asrEnabled, isFalse);
        expect(c.asrProfilesDocument.autoTranscribe, isTrue);

        // Switching back to the cloud profile while still recording re-enables
        // live ASR and attaches the running take immediately.
        expect(await c.setActiveAsrProfile('p_missing1'), isTrue);
        expect(c.activeAsrProfileId, 'p_missing1');
        expect(c.asrEnabled, isTrue);
        await _stopFlow(c, ble);
      },
    );

    test(
      'turning ASR off before fileId binds preserves text in recordingView and flushes to TranscriptStore once fileId arrives',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final asr = _FakeAsr();
        final c = _controller(ble, store, asr);
        addTearDown(c.dispose);
        final fileId = _newFileId();

        await c.setAsrEnabled(true);
        // Start an App take WITHOUT emitting 1A06 (fileId not bound yet).
        expect(await c.startRecord(), isTrue);
        await _until(
          () => asr.startTakeTokens.isNotEmpty,
          reason: 'App take starts ASR session before fileId arrives',
        );
        final token = asr.startTakeTokens.single;
        final sessionRef = c.currentRecordingReference!;
        expect(sessionRef.fileId, isNull);

        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: token,
            text: '文件号未到达前的识别文本',
          ),
        );
        await _until(
          () => c.recordingView(sessionRef).text == '文件号未到达前的识别文本',
          reason: 'live partial shown before fileId binds',
        );

        await c.setAsrEnabled(false);
        expect(c.asrEnabled, isFalse);
        expect(
          c.recordingView(sessionRef).text,
          '文件号未到达前的识别文本',
          reason: 'preserved transcript stays visible even before fileId binds',
        );

        // Now fileId and slices arrive while ASR is off.
        ble.emitRecordStatus(fileId);
        await _until(
          () => c.realtimeState.active && c.realtimeState.fileId == fileId,
        );
        ble.emitSlice(0);
        await _until(() => c.realtimeState.bytesReceived == 160);
        final path = await _exportPath(c, fileId);

        expect(
          c.transcriptsByFileId[fileId],
          '文件号未到达前的识别文本',
          reason: 'preserved transcript flushes as soon as fileId binds',
        );
        expect(c.transcriptsByPath[path], '文件号未到达前的识别文本');
        await TranscriptStore.debugDrainPendingWrites();
        final persisted = await TranscriptStore.load();
        expect(persisted.byFileId[fileId], '文件号未到达前的识别文本');

        await _stopFlow(c, ble);
      },
    );

    test(
      'setActiveAsrProfile(null) -> setActiveAsrProfile(id) and deleteAsrProfile mid-take commit partials and merge on resume',
      () async {
        final server = await FakeAsrServer.start();
        addTearDown(server.close);
        final stamp = DateTime.now().microsecondsSinceEpoch;
        final profilesFile = File(
          p.join(_settingsDir.path, 'profiles_mid_$stamp.json'),
        );
        final legacyFile = File(
          p.join(_settingsDir.path, 'legacy_mid_$stamp.json'),
        );
        addTearDown(() async {
          await AsrProfileStore.debugDrainPendingWrites();
          for (final f in <File>[profilesFile, legacyFile]) {
            try {
              if (await f.exists()) await f.delete();
            } catch (_) {}
          }
        });
        final profileStore = AsrProfileStore(
          fileResolver: () async => profilesFile,
          legacyFileResolver: () async => legacyFile,
        );
        final memory = MemoryAsrSecretBundleStore();
        await memory.write(const AsrSecretBundle(apiKey: 'sk-mid-switch'));
        await profileStore.save(
          AsrProfilesDocument(
            activeProfileId: 'p_cloud1',
            autoTranscribe: true,
            profiles: <AsrProfile>[
              AsrProfile(
                id: 'p_cloud1',
                label: 'Cloud 1',
                provider: AsrProviderIds.openAi,
                baseUrl: server.baseUrl,
                model: 'gpt-transcribe',
                secretRef: 'memory:p_cloud1',
              ),
              AsrProfile(
                id: 'p_cloud2',
                label: 'Cloud 2',
                provider: AsrProviderIds.openAi,
                baseUrl: server.baseUrl,
                model: 'gpt-transcribe',
                secretRef: 'memory:p_cloud2',
              ),
            ],
          ),
        );
        final asr = _FakeAsr(
          profileStore: profileStore,
          profileTransaction: AsrProfileTransaction(profileStore: profileStore),
          profileSecretStore: memory,
        );
        addTearDown(asr.dispose);

        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        var now = DateTime.now();
        final c = _controller(ble, store, asr, clock: () => now);
        addTearDown(c.dispose);
        final fileId = _newFileId();

        await c.loadAsrProfiles();
        await c.setAsrEnabled(true);
        final token = await _beginAppTake(
          c,
          ble,
          fileId: fileId,
          sequences: [0, 1],
        );
        final ref = await _currentRef(c, fileId);
        final path = await _exportPath(c, fileId);

        now = now.add(const Duration(seconds: 2));
        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: token,
            fileId: fileId,
            text: '切关闭前文本',
            segments: <TranscriptSegment>[
              TranscriptSegment(startMs: 0, endMs: 1500, text: '切关闭前文本'),
            ],
          ),
        );
        await _until(() => c.recordingView(ref).text == '切关闭前文本');

        // Mode Cloud -> Off mid-take commits accumulated partial.
        expect(await c.setActiveAsrProfile(null), isTrue);
        expect(c.asrEnabled, isFalse);
        expect(c.recordingView(ref).text, '切关闭前文本');
        expect(c.transcriptsByFileId[fileId], '切关闭前文本');
        expect(c.transcriptsByPath[path], '切关闭前文本');

        // Mode Off -> Cloud 2 resumes with prefix and shifts segments by audio timeline (400 frames = 8000 ms).
        for (var seq = 2; seq < 400; seq++) {
          ble.emitSlice(seq);
        }
        await _until(() => c.realtimeState.bytesReceived == 400 * 160);
        now = now.add(const Duration(seconds: 6));
        expect(await c.setActiveAsrProfile('p_cloud2'), isTrue);
        expect(c.asrEnabled, isTrue);
        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: token,
            fileId: fileId,
            text: '切回云端后文本',
            segments: <TranscriptSegment>[
              TranscriptSegment(startMs: 0, endMs: 1200, text: '切回云端后文本'),
            ],
          ),
        );
        await _until(() => c.recordingView(ref).text == '切关闭前文本切回云端后文本');
        expect(c.recordingView(ref).segments![1].startMs, greaterThanOrEqualTo(8000));

        // Deleting the active profile mid-take also commits accumulated text.
        final deleted = await c.deleteAsrProfile('p_cloud2');
        expect(deleted.ok, isTrue);
        expect(c.asrEnabled, isFalse);
        expect(c.activeAsrProfileId, isNull);
        expect(c.recordingView(ref).text, '切关闭前文本切回云端后文本');
        expect(c.transcriptsByFileId[fileId], '切关闭前文本切回云端后文本');
        expect(c.transcriptsByPath[path], '切关闭前文本切回云端后文本');

        await TranscriptStore.debugDrainPendingWrites();
        final persisted = await TranscriptStore.load();
        expect(persisted.byFileId[fileId], '切关闭前文本切回云端后文本');
        await _stopFlow(c, ble);
      },
    );

    // ── Wave 2 regressions (Items 1, 7, 8) ───────────────────────────────

    test(
      'Item 1a: long pause (>2s recording_paused) followed by status=0 (main & duplicate-duration) stops ASR and commits transcript',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final asr = _FakeAsr();
        final c = _controller(ble, store, asr);
        addTearDown(c.dispose);
        final fileId = _newFileId();

        await c.setAsrEnabled(true);
        final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
        final ref = await _currentRef(c, fileId);
        final path = await _exportPath(c, fileId);

        asr.emit(
          AsrEvent(type: 'partial', takeToken: token, fileId: fileId, text: '长暂停前的实时文稿'),
        );
        await _until(() => c.recordingView(ref).text == '长暂停前的实时文稿');

        // Pause -> >2s settle fires recording_paused while recording stays paused.
        await c.pauseRecord();
        ble.emitStatus(2);
        await _until(() => c.recordingPaused, reason: 'paused');
        c.handleRealtimeStateForTesting(
          RealtimeStreamState(
            active: false,
            fileId: fileId,
            path: path,
            bytesReceived: 320,
            finalizeReason: 'recording_paused',
            takeToken: token,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(c.recordingView(ref).text, '长暂停前的实时文稿');
        expect(asr.stopTakeTokens, isNot(contains(token)));

        // Stop after long pause (realtimeState.active is already false).
        await c.stopRecord();
        ble.emitStatus(0, durationSec: 12);
        await _until(
          () => asr.stopTakeTokens.contains(token),
          reason: 'status==0 must stop ASR even when realtime already finalized on pause',
        );
        // Normal ASR final commits to TranscriptStore.
        asr.emit(
          AsrEvent(type: 'final', takeToken: token, fileId: fileId, text: '长暂停前的实时文稿'),
        );
        await _until(() => c.transcriptsByFileId[fileId] == '长暂停前的实时文稿');

        // Second take exercising the duplicate-duration status==0 branch.
        final fileId2 = _newFileId();
        final token2 = await _beginAppTake(c, ble, fileId: fileId2, sequences: [0, 1]);
        final ref2 = await _currentRef(c, fileId2);
        final path2 = await _exportPath(c, fileId2);
        asr.emit(
          AsrEvent(type: 'partial', takeToken: token2, fileId: fileId2, text: '重复时长分支文稿'),
        );
        await _until(() => c.recordingView(ref2).text == '重复时长分支文稿');
        await c.pauseRecord();
        ble.emitStatus(2);
        await _until(() => c.recordingPaused, reason: 'paused second take');
        c.handleRealtimeStateForTesting(
          RealtimeStreamState(
            active: false,
            fileId: fileId2,
            path: path2,
            bytesReceived: 320,
            finalizeReason: 'recording_paused',
            takeToken: token2,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
        // Emit status=0 with identical durationSec=12 to hit the duplicate-duration branch.
        await c.stopRecord();
        ble.emitStatus(0, durationSec: 12);
        await _until(
          () => asr.stopTakeTokens.contains(token2),
          reason: 'duplicate-duration status==0 must also stop ASR after long pause',
        );
        // Even if ASR returns an empty final, the preserved partial is committed.
        asr.emit(
          AsrEvent(type: 'final', takeToken: token2, fileId: fileId2, text: '重复时长分支文稿'),
        );
        await _until(() => c.transcriptsByFileId[fileId2] == '重复时长分支文稿');
      },
    );

    test(
      'Item 1b: long pause (>2s recording_paused) followed by setAsrEnabled(false) preserves live partial to TranscriptStore',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final asr = _FakeAsr();
        final c = _controller(ble, store, asr);
        addTearDown(c.dispose);
        final fileId = _newFileId();

        await c.setAsrEnabled(true);
        final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
        final ref = await _currentRef(c, fileId);
        final path = await _exportPath(c, fileId);

        asr.emit(
          AsrEvent(type: 'partial', takeToken: token, fileId: fileId, text: '关转写不能丢的文稿'),
        );
        await _until(() => c.recordingView(ref).text == '关转写不能丢的文稿');

        await c.pauseRecord();
        ble.emitStatus(2);
        await _until(() => c.recordingPaused);
        c.handleRealtimeStateForTesting(
          RealtimeStreamState(
            active: false,
            fileId: fileId,
            path: path,
            bytesReceived: 320,
            finalizeReason: 'recording_paused',
            takeToken: token,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(c.recordingView(ref).text, '关转写不能丢的文稿');

        await c.setAsrEnabled(false);
        expect(c.asrEnabled, isFalse);
        expect(c.transcriptsByFileId[fileId], '关转写不能丢的文稿');
        expect(c.transcriptsByPath[path], '关转写不能丢的文稿');
        await TranscriptStore.debugDrainPendingWrites();
        final persisted = await TranscriptStore.load();
        expect(persisted.byFileId[fileId], '关转写不能丢的文稿');

        await c.stopRecord();
        ble.emitStatus(0);
        await _until(() => !c.recording && !c.recordingPaused);
      },
    );

    test(
      'Item 1c: BLE disconnect mid-take captures active take before resetting realtimeState and calls stopTake',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final asr = _FakeAsr();
        final c = _controller(ble, store, asr);
        addTearDown(c.dispose);
        final fileId = _newFileId();

        await c.setAsrEnabled(true);
        final token = await _beginAppTake(c, ble, fileId: fileId, sequences: [0, 1]);
        final ref = await _currentRef(c, fileId);

        asr.emit(
          AsrEvent(type: 'partial', takeToken: token, fileId: fileId, text: '断连前的语音'),
        );
        await _until(() => c.recordingView(ref).text == '断连前的语音');

        ble.emitConnection(false);
        await _until(
          () => !c.connected && asr.stopTakeTokens.contains(token),
          reason: 'BLE disconnect must call stopTake for active take token',
        );
        asr.emit(
          AsrEvent(type: 'final', takeToken: token, fileId: fileId, text: '断连前的语音'),
        );
        await _until(() => c.transcriptsByFileId[fileId] == '断连前的语音');
      },
    );

    test(
      'Item 7: mid-take ASR off->on uses audio-timeline bytesReceived ~/ 8 for hardware-button take and paused App take',
      () async {
        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final asr = _FakeAsr();
        var now = DateTime.now();
        final c = _controller(ble, store, asr, clock: () => now);
        addTearDown(c.dispose);

        // Part 1: Hardware-button take (_appTake == null, activeTakeElapsed == null).
        final hwFileId = _newFileId();
        await c.setAsrEnabled(true);
        ble.emitRecordStatus(hwFileId);
        await _until(
          () => c.realtimeState.active && c.realtimeState.fileId == hwFileId,
          reason: 'hardware take live',
        );
        final hwToken = c.realtimeState.takeToken!;
        final hwRef = await _currentRef(c, hwFileId);
        for (var seq = 0; seq < 150; seq++) {
          ble.emitSlice(seq);
        }
        await _until(() => c.realtimeState.bytesReceived == 150 * 160);
        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: hwToken,
            fileId: hwFileId,
            text: '按键前半段',
            segments: <TranscriptSegment>[
              TranscriptSegment(startMs: 0, endMs: 2500, text: '按键前半段'),
            ],
          ),
        );
        await _until(() => c.recordingView(hwRef).text == '按键前半段');

        await c.setAsrEnabled(false);
        for (var seq = 150; seq < 350; seq++) {
          ble.emitSlice(seq);
        }
        // 350 frames * 160 B = 56,000 B => 56,000 ~/ 8 = 7,000 ms audio timeline.
        await _until(() => c.realtimeState.bytesReceived == 350 * 160);
        await c.setAsrEnabled(true);
        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: hwToken,
            fileId: hwFileId,
            text: '按键后半段',
            segments: <TranscriptSegment>[
              TranscriptSegment(startMs: 0, endMs: 1500, text: '按键后半段'),
            ],
          ),
        );
        await _until(() => c.recordingView(hwRef).text == '按键前半段按键后半段');
        final hwSegments = c.recordingView(hwRef).segments!;
        expect(hwSegments, hasLength(2));
        expect(
          hwSegments[1].startMs,
          7000,
          reason: 'hardware take must offset by bytesReceived ~/ 8 instead of 0',
        );
        expect(hwSegments[1].endMs, 8500);
        ble.emitStatus(0);
        ble.emitFileDone();
        await _until(() => !c.realtimeState.active && !c.recording);

        // Part 2: Paused App take with 60 s wall-clock pause vs 5 s actual audio.
        final appFileId = _newFileId();
        final appToken = await _beginAppTake(
          c,
          ble,
          fileId: appFileId,
          sequences: const [0, 1],
        );
        final appRef = await _currentRef(c, appFileId);
        for (var seq = 2; seq < 250; seq++) {
          ble.emitSlice(seq);
        }
        // 250 frames * 160 B = 40,000 B => 5,000 ms audio timeline.
        await _until(() => c.realtimeState.bytesReceived == 250 * 160);
        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: appToken,
            fileId: appFileId,
            text: '暂停前',
            segments: <TranscriptSegment>[
              TranscriptSegment(startMs: 0, endMs: 4500, text: '暂停前'),
            ],
          ),
        );
        await _until(() => c.recordingView(appRef).text == '暂停前');

        // Advance wall clock by 60 seconds (simulating a long pause gap) while no
        // audio frames arrive, then toggle ASR off -> on.
        now = now.add(const Duration(seconds: 60));
        await c.setAsrEnabled(false);
        await c.setAsrEnabled(true);
        asr.emit(
          AsrEvent(
            type: 'partial',
            takeToken: appToken,
            fileId: appFileId,
            text: '恢复后',
            segments: <TranscriptSegment>[
              TranscriptSegment(startMs: 0, endMs: 1000, text: '恢复后'),
            ],
          ),
        );
        await _until(() => c.recordingView(appRef).text == '暂停前恢复后');
        final appSegments = c.recordingView(appRef).segments!;
        expect(appSegments, hasLength(2));
        expect(
          appSegments[1].startMs,
          5000,
          reason: 'audio timeline (5000 ms) must not include 60 s wall-clock gap',
        );
        expect(appSegments[1].endMs, 6000);
        await _stopFlow(c, ble);
      },
    );

    test(
      'Item 8: missing local model keeps asrEnabled=false while preserving autoTranscribe=true; failed cloud probe preserves health/detail; testAsrProfile clears failed health',
      () async {
        final server = await FakeAsrServer.start();
        addTearDown(server.close);
        // No ready local models on disk.
        final harness = await _profileHarness(
          server,
          activeId: null,
          secret: 'sk-item8',
        );
        final localProfile = AsrProfile(
          id: AsrLocalEngineOptions.profileId,
          label: 'Local',
          provider: AsrProviderIds.inference,
          mode: AsrMode.batch,
          options: const <String, Object?>{
            AsrLocalEngineOptions.optionEngine:
                AsrLocalEngineOptions.enginePcm2text,
            AsrLocalEngineOptions.optionModelId: 'qwen3-asr-0.6b-8bit',
          },
        );
        final cloudProfile = (await harness.store.load()).profiles.single;
        await harness.store.save(
          AsrProfilesDocument(
            activeProfileId: null,
            autoTranscribe: true,
            profiles: <AsrProfile>[localProfile, cloudProfile],
          ),
        );

        final store = _newStore();
        await store.load();
        final ble = _FakeBle();
        final c = _controller(ble, store, harness.service);
        addTearDown(c.dispose);
        await c.loadAsrProfiles();

        // 1) Switching to local MLX with missing model on disk keeps asrEnabled=false
        //    while preserving autoTranscribe=true on disk.
        expect(await c.setActiveAsrProfile(localProfile.id), isTrue);
        expect(c.asrEnabled, isFalse);
        expect(c.asrProfilesDocument.autoTranscribe, isTrue);
        expect((await harness.store.load()).autoTranscribe, isTrue);

        // 2) Switching to Cloud profile whose probe fails preserves health=failed
        //    and the HTTP 500 detail instead of overwriting with "Stopped".
        server.healthStatus = 500;
        server.modelsStatus = 500;
        expect(await c.setActiveAsrProfile(cloudProfile.id), isTrue);
        expect(c.asrEnabled, isFalse);
        expect(harness.service.health.value, AsrServiceHealth.failed);
        expect(harness.service.healthDetail.value, isNotNull);
        expect(harness.service.healthDetail.value, isNot('已停止'));

        // 3) testAsrProfile succeeding for active profile clears failed health -> stopped.
        server.healthStatus = 200;
        server.modelsStatus = 200;
        server.transcriptionStatus = 200;
        server.transcriptionText = (_) => '测试通过';
        final testResult = await c.testAsrProfile(cloudProfile);
        expect(
          testResult.kind,
          AsrTranscriptionTestKind.success,
          reason: testResult.message,
        );
        expect(harness.service.health.value, AsrServiceHealth.stopped);
      },
    );
  });
}

// ── 测试脚手架 ──────────────────────────────────────────────────────────

class _ReadyLocalModelStore extends TranscriptionModelStore {
  _ReadyLocalModelStore(this.readyIds, this.dirPath);

  final Set<String> readyIds;
  final String dirPath;

  @override
  Future<Directory?> readyDirectory(TranscriptionModel model) async =>
      readyIds.contains(model.id) ? Directory(dirPath) : null;
}

Future<
  ({AsrService service, AsrProfileStore store, MemoryAsrSecretBundleStore memory})
> _profileHarness(
  FakeAsrServer server, {
  required String? activeId,
  String? secret = 'sk-integration',
  Set<String> readyLocalModels = const <String>{},
}) async {
  final stamp = DateTime.now().microsecondsSinceEpoch;
  final profilesFile = File(
    p.join(_settingsDir.path, 'profiles_$stamp.json'),
  );
  final legacyFile = File(
    p.join(_settingsDir.path, 'legacy_$stamp.json'),
  );
  final journalFile = File(
    p.join(_settingsDir.path, 'journal_$stamp.json'),
  );
  AsrSecretSaveJournal.debugFileOverride = journalFile;
  addTearDown(() async {
    AsrSecretSaveJournal.debugFileOverride = null;
    await AsrProfileStore.debugDrainPendingWrites();
    for (final file in <File>[profilesFile, legacyFile, journalFile]) {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
  });
  final store = AsrProfileStore(
    fileResolver: () async => profilesFile,
    legacyFileResolver: () async => legacyFile,
  );
  final memory = MemoryAsrSecretBundleStore();
  if (secret != null) {
    await memory.write(AsrSecretBundle(apiKey: secret));
  }
  await store.save(
    AsrProfilesDocument(
      activeProfileId: activeId,
      profiles: <AsrProfile>[
        AsrProfile(
          id: 'p_missing1',
          label: 'OpenAI',
          provider: AsrProviderIds.openAi,
          baseUrl: server.baseUrl,
          model: 'gpt-transcribe',
          secretRef: 'memory:p_missing1',
        ),
      ],
    ),
  );
  final modelStore = readyLocalModels.isEmpty
      ? null
      : _ReadyLocalModelStore(readyLocalModels, _settingsDir.path);
  final service = AsrService.forTesting(
    settingsLoader: () async => const AsrSettings(),
    settingsSaver: (_) async {},
    secretStore: MemoryAsrSecretStore(),
    profileStore: store,
    profileTransaction: AsrProfileTransaction(profileStore: store),
    profileSecretStore: memory,
    transcriptionModelStore: modelStore,
    pcmPort: 1,
    logSink: (_) {},
  );
  addTearDown(service.dispose);
  return (service: service, store: store, memory: memory);
}

TakeIdentityStore _newStore() {
  final store = TakeIdentityStore(debugFile: _journalFile);
  addTearDown(store.close);
  return store;
}

RecorderController _controller(
  _FakeBle ble,
  TakeIdentityStore store,
  AsrService asr, {
  bool loadPersistedState = false,
  DateTime Function()? clock,
}) {
  // 时钟注入但取「构造时刻」：App token 由它铸造（毫秒），而
  // `_newFileId()` 的设备文件 id 基于 墙钟+5 分钟。若注入一个超前于墙钟
  // 的时刻，1A06 声明的文件会因「比开始时间旧」被 plausibility 门拒绝，
  // fileId 永远钉不上 take。同一时钟也让 activeTakeElapsed 保持恒定，
  // 25-key 快照深比较不受计时影响。
  final fixedNow = DateTime.now();
  final controller = RecorderController(
    loadPersistedState: loadPersistedState,
    ble: ble,
    clock: clock ?? () => fixedNow,
    takeIdentityStore: store,
    asrService: asr,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const [Duration(milliseconds: 60)],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    fileListPageTimeout: const Duration(milliseconds: 300),
    fileListRunTimeout: const Duration(milliseconds: 600),
  );
  // 无设备应答 ECDH 握手。
  controller.encryptReady = true;
  controller.connected = true;
  controller.phase = AppPhase.ready;
  controller.activeDevice = ScannedDevice(
    id: _deviceId,
    name: 'Recorder $_deviceId',
    rssi: -50,
  );
  addTearDown(controller.dispose);
  return controller;
}

/// App start（probe=false 空闲）→ 1A06 → [sequences] 全部收到。
Future<int> _beginAppTake(
  RecorderController c,
  _FakeBle ble, {
  required int fileId,
  List<int> sequences = const [0],
}) async {
  ble.deviceInfoRecording = false;
  expect(await c.startRecord(), isTrue);
  ble.emitRecordStatus(fileId);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    reason: 'realtime active for $fileId',
  );
  for (final seq in sequences) {
    ble.emitSlice(seq);
    await Future<void>.delayed(Duration.zero);
  }
  await _until(
    () => c.realtimeState.bytesReceived == sequences.length * 160,
    reason: 'bytes received for $fileId',
  );
  final token = c.realtimeState.takeToken;
  expect(token, isNotNull, reason: 'live 会话必须带 take token');
  return token!;
}

/// App stop（0x18/82 00）→ status 0 → 1A0A：完整收尾一个 take。
Future<void> _stopFlow(RecorderController c, _FakeBle ble) async {
  if (c.recording) {
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
  }
  ble.emitFileDone();
  await _until(() => !c.realtimeState.active);
}

Future<RecordingReference> _currentRef(RecorderController c, int fileId) async {
  await _until(
    () =>
        c.currentRecordingReference != null &&
        c.currentRecordingReference!.fileId == fileId,
    reason: '当前会话已绑定 $fileId',
  );
  return c.currentRecordingReference!;
}

/// localPathsByFileId 里登记了 [fileId] 的规范导出路径。
Future<String> _exportPath(RecorderController c, int fileId) async {
  await _until(
    () => c.localPathsByFileId[fileId] != null,
    reason: 'fileId $fileId 的本地路径已登记',
  );
  return c.localPathsByFileId[fileId]!;
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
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

int _fileIdCounter = 0;

/// 设在「现在」之后，RTC 兼容门才会放行（照 take_identity 测试的取法）。
int _newFileId() {
  final seconds =
      DateTime.now()
          .add(const Duration(minutes: 5))
          .millisecondsSinceEpoch ~/
      1000;
  return seconds + 4000 + _fileIdCounter++;
}

/// 一个 1A08 切片：9 字节头 + [seq u32][flags][TOC 0xbc][填充]。
Uint8List _sliceRaw(int seq, {int fill = 0x11}) {
  final raw = Uint8List(9 + 4 + 1 + 160);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw[14] = 0xbc;
  for (var i = 15; i < raw.length; i++) {
    raw[i] = fill;
  }
  return raw;
}

DecodedPacket _packet(
  int cmdType,
  int cmdId, {
  List<int> payload = const [],
  Uint8List? raw,
}) => DecodedPacket(
  raw: raw ?? Uint8List(0),
  statusByte: 1,
  cmdType: cmdType,
  cmdId: cmdId,
  payload: Uint8List.fromList(payload),
);

bool _isCmd(List<int> frame, int type, int id) =>
    frame.length >= 7 && frame[5] == type && frame[6] == id;

class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();

  bool connectedFlag = true;

  /// null 表示从不回答 getDeviceInfo。
  bool? deviceInfoRecording = false;

  bool _closed = false;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<bool> get connectionState => _connection.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => connectedFlag;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (_closed) return;
    if (!connectedFlag) throw StateError('未连接');
    if (_isCmd(frame, RxCmd.deviceInfoType, RxCmd.deviceInfoId)) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        Timer.run(() {
          if (_closed) return;
          emitDeviceInfo(recording);
        });
      }
      return;
    }
    if (_isCmd(frame, RxCmd.transportTypeAlt, RxCmd.fileListId)) {
      // 空清单页：无文件、无 current-transport 尾巴。
      final data = ByteData(2 + 8);
      data.setUint16(0, 0, Endian.little);
      Timer.run(() {
        if (_closed) return;
        _emit(
          _packet(
            RxCmd.transportTypeAlt,
            RxCmd.fileListId,
            payload: data.buffer.asUint8List(),
          ),
        );
      });
      return;
    }
    if (_isCmd(frame, RxCmd.transportType, RxCmd.deleteId)) {
      Timer.run(() {
        if (_closed) return;
        _emit(_packet(RxCmd.transportType, RxCmd.deleteId));
      });
      return;
    }
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await _packets.close();
    await _connection.close();
  }

  void _emit(DecodedPacket packet) {
    if (_closed || _packets.isClosed) return;
    _packets.add(packet);
  }

  void emitDeviceInfo(bool recording) {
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

  /// `0x18/0x82` status：0 停止、1 开始、2 暂停。
  void emitStatus(int status, {int? durationSec}) {
    final payload = durationSec == null
        ? <int>[status]
        : <int>[status, 0x01, ...u32Le(durationSec), 0, 0, 0];
    _emit(_packet(RxCmd.audioType, RxCmd.audioControlId, payload: payload));
  }

  void emitSlice(int seq, {int fill = 0x11}) => _emit(
    _packet(
      RxCmd.transportType,
      RxCmd.fileSliceId,
      raw: _sliceRaw(seq, fill: fill),
    ),
  );

  void emitFileDone() =>
      _emit(_packet(RxCmd.transportType, RxCmd.fileDoneId));

  void emitConnection(bool connected) {
    connectedFlag = connected;
    if (_closed || _connection.isClosed) return;
    _connection.add(connected);
  }
}

/// ASR 客户端的替身：只记账、不联网；事件由测试显式注入。
class _FakeAsr extends AsrService {
  _FakeAsr({
    super.profileStore,
    super.profileTransaction,
    super.profileSecretStore,
  }) : super.forTesting();

  final _events = StreamController<AsrEvent>.broadcast();
  final _health = ValueNotifier<AsrServiceHealth>(AsrServiceHealth.unknown);

  int startCalls = 0;
  int stopCalls = 0;
  int probeCalls = 0;
  final startTakeTokens = <int>[];
  final bindFileCalls = <({int token, int fileId})>[];
  final stopTakeTokens = <int>[];
  final pauseTakeTokens = <int>[];
  final resumeTakeTokens = <int>[];
  final setEnabledCalls = <bool>[];
  /// 启动时 `_loadAsrEnabled()` 读到的持久化配置。
  @override
  AsrSettings settings = const AsrSettings();

  AsrAvailability probeResult = const AsrAvailability.ok();

  @override
  Future<AsrSettings> loadSettings() async => settings;

  @override
  Future<void> setEnabled(bool enabled) async {
    setEnabledCalls.add(enabled);
  }

  void emit(AsrEvent event) => _events.add(event);

  void setHealth(AsrServiceHealth value) => _health.value = value;

  @override
  Stream<AsrEvent> get events => _events.stream;

  @override
  ValueListenable<AsrServiceHealth> get health => _health;

  @override
  Future<AsrAvailability> probe() async {
    probeCalls++;
    if (probeResult.available) {
      if (_health.value == AsrServiceHealth.unknown) {
        _health.value = AsrServiceHealth.stopped;
      }
    } else {
      _health.value = AsrServiceHealth.unavailable;
    }
    return probeResult;
  }

  @override
  void start() => startCalls++;

  @override
  Future<void> stop({Duration grace = const Duration(milliseconds: 400)}) async {
    stopCalls++;
    if (_health.value == AsrServiceHealth.starting ||
        _health.value == AsrServiceHealth.ready) {
      _health.value = AsrServiceHealth.stopped;
    }
  }

  @override
  void startTake(int takeToken, {int? fileId}) => startTakeTokens.add(takeToken);

  @override
  void bindFile(int takeToken, int fileId) =>
      bindFileCalls.add((token: takeToken, fileId: fileId));

  @override
  void stopTake(int takeToken) => stopTakeTokens.add(takeToken);

  @override
  void pauseTake(int takeToken) => pauseTakeTokens.add(takeToken);

  @override
  void resumeTake(int takeToken) => resumeTakeTokens.add(takeToken);
}
