// 设备按键 take 只读的权威 getter 与连接边界。
//
// 真实 RecorderController + RealtimeBleStream + 身份 journal，只有 BLE 链路
// 被 fake。覆盖：
//   - isDeviceButtonTake / canControlActiveTake / activeTakeReadOnly 在 App
//     take、设备按键 take（1A06、无 fileId 的 status 1、status 2 确认的暂停）
//     与 status 0 结束后的取值；
//   - 暂停的 App take 断连重连后仍可控，App 自己的继续命令就是证明，之后结束
//     只写一个 00；
//   - 证明不跨链路：第一次断连重连后由 1A06 的恢复计划重新证明，第二次断连
//     重连（device_info recording=true 或无 fileId 的 status 1）又只读，暂停/
//     结束不写控制帧，只有新的恢复计划才恢复控制；
//   - 生产顺序的 connect()：device_info recording=true 先于清单，1A06 之前
//     只读，没有 1A06 时清单也不能恢复控制，1A06 的恢复计划才恢复；
//   - App 重启后经生产 connect() 接管的已恢复 take 成为设备按键 take：只读，
//     清单与 1A06 都无法把控制交回 App；
//   - 长暂停后仅由 memo 持有的 App take：未证明前只读，1A06 的恢复计划证明后
//     可控；
//   - 证明在恢复计划作出时就已记录：1A/07 写还被挡住时即可控，再次断连又
//     只读，新的计划恢复控制；
//   - 恢复的 App take 经显式断连（forceDisconnect）失去证明，重连后新计划前
//     只读、计划后恢复控制；暂停中 forceDisconnect 保持暂停且仍可控；
//   - 仅由长暂停 memo 或 journal 恢复持有、经恢复计划证明的 App take 绑定到
//     它的文件：设备开始另一个文件（1A06、无 fileId 的 status 1 后的 1A06、
//     或只由清单页命名的开始）时接管为设备按键 take，暂停、继续与结束都不
//     写控制帧；
//   - 设备按键 take 接管持有的 App take 是一个 take 边界：绑在持有 token 上
//     的实时开始失效（停在加密握手前的持有文件开始不再打开它，排队中的旧
//     token 开始被清掉），规范导出留在原处、不进 .quarantine，新 take 只写
//     自己的一个实时开始；
//   - 新设备按键 take 的预开始清单不含它自己要打开的文件：经恢复计划守卫接
//     管后第一次实时开始失败时，主动清单页仍能开始它；命名持有文件的页面仍
//     被拒绝；
//   - 新链路首帧（prevWire == 0）命名另一个文件仍走既有新会话路径；
//   - 排队中的开始被设备 take 取代后清空且不写 01，只有队列时结束只取消队列
//     且不写 00；
//   - 拒绝文案在消息目录里的键名、按 key 判等与中英文文本；
//   - shutdownMayNeedStop 矩阵（带只读 getter）；
//   - 菜单栏快照：设备按键 take 的状态与禁用、暂停只读的专属与共享文案、
//     25 键 JSON 不含新增字段。

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_messages.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/button_ble.dart';
import '../support/device_take_authority.dart';
import '../support/fake_ble_service_base.dart';

/// 一个解码后的 Opus 切片固定 160 B。
const int _frameBytes = 160;

const String _zhDeviceTakeReadOnly = '本次录音由设备按键发起，请在录音豆上操作';
const String _enDeviceTakeReadOnly =
    'This recording was started with the device button. Control it on the '
    'recorder.';
const String _zhTakeUnconfirmedReadOnly = '录音状态待确认，请在录音豆上操作';
const String _enTakeUnconfirmedReadOnly =
    'Take unconfirmed. Control the recording on the recorder.';
const String _zhStatusDeviceButtonTake = '设备按键发起，请在录音豆上按键结束';
const String _zhStatusDeviceButtonTakePaused = '设备按键发起，请在录音豆上继续或结束';
const String _zhStatusTakeUnconfirmed = '录音状态待确认，请在录音豆上按键结束';
const String _zhStatusPausedKept = '已暂停，设备仍保留本次录音';
const String _zhStatusReceivingAudio = '正在收录音频';
const String _zhNoActiveRecording = '当前没有录音';
const String _zhStartingRecording = '正在开始录音…';
const String _zhAutoStartCancelled = '已取消自动开始';

late AppTestRoot _testRoot;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory settingsDir;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_t4a_');
    // 守卫守卫：PcmTap 只在 FLUTTER_TEST 下跳过 17890。
    expect(
      Platform.environment['FLUTTER_TEST'],
      'true',
      reason: 'refusing to run without the 17890 bind guard',
    );
    settingsDir = await Directory.systemTemp.createTemp('anker_t4a_settings_');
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

  setUp(() => AppL10n.apply(const Locale('zh')));

  // ── 权威 getter ────────────────────────────────────────────────────────

  test('isDeviceButtonTake / canControlActiveTake / activeTakeReadOnly：App take 可控，设备按键 take（1A06）只读，status 0 后都不成立', () async {
    // App take：录制与暂停都可控，结束后都不成立。
    {
      final ble = _EcdhBle()..probeRecording = false;
      final store = await _identityStore();
      final c = _controller(ble, store: store, device: _device());
      final id = _newFileId();
      final token = await _startAppTakeLive(c, ble, store, id);
      expect(token, greaterThan(0));
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.canControlActiveTake, isTrue);
      expect(c.activeTakeReadOnly, isFalse);
      expect(c.canPauseRecording, isTrue);
      expect(c.canResumeRecording, isFalse);
      expect(c.canStopRecording, isTrue);
      expect(c.shutdownMayNeedStop, isTrue);

      await _feed(c, ble, const [0]);
      await c.pauseRecord();
      await _until(() => c.recordingPaused, reason: 'App pause');
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.canControlActiveTake, isTrue);
      expect(c.activeTakeReadOnly, isFalse);
      expect(c.canPauseRecording, isFalse);
      expect(c.canResumeRecording, isTrue);
      expect(c.canStopRecording, isTrue);
      expect(c.shutdownMayNeedStop, isTrue);

      await c.resumeRecord();
      await _until(
        () => c.recording && !c.recordingPaused,
        reason: 'App resume',
      );
      expect(c.canControlActiveTake, isTrue);
      expect(c.activeTakeReadOnly, isFalse);

      ble.writes.clear();
      await c.stopRecord();
      expect(_controlPayloads(ble.writes), [0]);
      ble.emitStatus(0, durationSec: 3);
      await _until(() => !c.recording, reason: 'App stop confirmed');
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.canControlActiveTake, isFalse);
      expect(c.activeTakeReadOnly, isFalse);
    }

    // 设备按键 take（1A06 命名文件）：只读，status 0 结束 take。
    {
      final ble = ButtonBle();
      final c = _controller(ble);
      final id = _newFileId();
      ble.emitRecordStatus(id);
      await _until(
        () =>
            c.recording &&
            c.realtimeState.active &&
            c.realtimeState.fileId == id,
        reason: 'device take live for $id',
      );
      expect(c.recordingPaused, isFalse);
      expect(c.realtimeState.takeToken, isNotNull);
      expect(c.realtimeState.takeToken!, lessThan(0));
      expect(c.isDeviceButtonTake, isTrue);
      expect(c.canControlActiveTake, isFalse);
      expect(c.activeTakeReadOnly, isTrue);
      expect(c.canPauseRecording, isFalse);
      expect(c.canResumeRecording, isFalse);
      expect(c.canStopRecording, isFalse);
      expect(c.shutdownMayNeedStop, isFalse);

      ble.emitStatus(0, durationSec: 30);
      await _until(
        () => !c.recording,
        reason: 'device take ended by the device',
      );
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.canControlActiveTake, isFalse);
      expect(c.activeTakeReadOnly, isFalse);
      expect(c.shutdownMayNeedStop, isFalse);
    }
  });

  test('无 fileId 的 status 1 与 status 2 确认后的设备按键 take 只读', () async {
    // 无 fileId 的 status 1：设备按键起的新 take（负 token）。
    {
      final ble = ButtonBle();
      final c = _controller(ble);
      ble.emitStatus(1);
      await _until(() => c.recording, reason: 'id-less status 1 opens a take');
      expect(c.recordingPaused, isFalse);
      expect(c.isDeviceButtonTake, isTrue);
      expect(c.canControlActiveTake, isFalse);
      expect(c.activeTakeReadOnly, isTrue);
      expect(c.canPauseRecording, isFalse);
      expect(c.canResumeRecording, isFalse);
      expect(c.canStopRecording, isFalse);
      expect(c.shutdownMayNeedStop, isFalse);

      ble.writes.clear();
      await c.pauseRecord();
      expect(c.errorMessage, _zhDeviceTakeReadOnly);
      await c.stopRecord();
      expect(c.errorMessage, _zhDeviceTakeReadOnly);
      expect(_controlPayloads(ble.writes), isEmpty);
      expect(c.recording, isTrue);

      ble.emitStatus(0, durationSec: 30);
      await _until(() => !c.recording, reason: 'status 0 ends the take');
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.activeTakeReadOnly, isFalse);
    }

    // status 2 确认的设备按键暂停：token 仍是负的，只读。
    {
      final ble = ButtonBle();
      final id = _newFileId();
      ble.stageList(fileId: id, frames: 3, duration: 60);
      final store = await _identityStore();
      final c = _controller(ble, store: store, device: _device())
        ..pauseClaimSettle = const Duration(milliseconds: 80);
      ble.emitRecordStatus(id);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == id,
        reason: 'live stream before the device pause',
      );
      await _feed(c, ble, const [0, 1, 2]);

      ble.emitStatus(2);
      await _until(
        () => c.recordingPaused,
        reason: 'the device pause claim settles',
      );
      expect(c.recording, isFalse);
      expect(c.isDeviceButtonTake, isTrue);
      expect(c.canControlActiveTake, isFalse);
      expect(c.activeTakeReadOnly, isTrue);
      expect(c.canPauseRecording, isFalse);
      expect(c.canResumeRecording, isFalse);
      expect(c.canStopRecording, isFalse);
      expect(c.shutdownMayNeedStop, isFalse);

      final snap = MenuBarSnapshot.fromController(c);
      expect(snap.stateLabel, '已暂停');
      expect(snap.status, _zhStatusDeviceButtonTakePaused);
      expect(snap.canPause, isFalse);
      expect(snap.canResume, isFalse);
      expect(snap.canStop, isFalse);

      ble.writes.clear();
      await c.resumeRecord();
      expect(c.errorMessage, _zhDeviceTakeReadOnly);
      await c.pauseRecord();
      expect(c.statusMessage, _zhNoActiveRecording);
      await c.stopRecord();
      expect(c.errorMessage, _zhDeviceTakeReadOnly);
      expect(_controlPayloads(ble.writes), isEmpty);
      expect(c.recordingPaused, isTrue);

      ble.emitStatus(0);
      await _until(
        () => !c.recordingPaused,
        reason: 'status 0 ends the paused device take',
      );
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.canControlActiveTake, isFalse);
      expect(c.activeTakeReadOnly, isFalse);
    }
  });

  // ── 暂停的 App take：App 自己的继续就是证明 ─────────────────────────────

  test('暂停的 App take 断连重连后仍可控，App 自己的继续命令即证明，之后结束只写一个 00', () async {
    final ble = _EcdhBle()..probeRecording = false;
    final store = await _identityStore();
    final device = _device();
    final c = _controller(ble, store: store, device: device);
    final id = _newFileId();

    expect(await c.startRecord(), isTrue, reason: 'App start');
    await _until(() => c.recording, reason: 'App take recording');
    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'App take live for $id',
    );
    await _feed(c, ble, const [0]);
    await c.pauseRecord();
    await _until(() => c.recordingPaused, reason: 'App pause');
    expect(_controlPayloads(ble.writes), contains(2));

    // 断连重连：暂停中的 App take 保持暂停，token 仍是正的。
    await _dropAndSettleStop(c, ble, reason: 'passive drop while paused');
    ble.emitConnection(true);
    await _until(() => c.connected, reason: 'reconnect');
    expect(c.recordingPaused, isTrue);
    expect(c.recording, isFalse);
    expect(c.isDeviceButtonTake, isFalse);
    expect(c.canControlActiveTake, isTrue);
    expect(c.activeTakeReadOnly, isFalse);
    expect(c.canPauseRecording, isFalse);
    expect(c.canResumeRecording, isTrue);
    expect(c.canStopRecording, isTrue);
    expect(c.shutdownMayNeedStop, isTrue);

    // App 自己的继续命令：只写一个 01，提交后同一 take 重新可控。
    ble.writes.clear();
    await c.resumeRecord();
    expect(_controlPayloads(ble.writes), [1]);
    await _until(
      () =>
          c.recording &&
          !c.recordingPaused &&
          c.encryptReady &&
          c.phase == AppPhase.ready,
      reason: 'the resume committed and the background handshake settled',
    );
    expect(c.isDeviceButtonTake, isFalse);
    expect(c.canControlActiveTake, isTrue);
    expect(c.activeTakeReadOnly, isFalse);
    expect(c.canPauseRecording, isTrue);
    expect(c.canResumeRecording, isFalse);
    expect(c.canStopRecording, isTrue);
    expect(c.shutdownMayNeedStop, isTrue);

    ble.writes.clear();
    await c.stopRecord();
    expect(_controlPayloads(ble.writes), [0]);
  });

  // ── 证明不跨链路 ───────────────────────────────────────────────────────

  test(
    '证明后再次断连重连即失去控制，需新的恢复计划才恢复（device_info 与无 fileId 的 status 1 两种重连）',
    () async {
      // 变体一：第二次重连由 device_info recording=true 恢复 recording。
      {
        final ble = _EcdhBle()..probeRecording = false;
        final store = await _identityStore();
        final c = _controller(ble, store: store, device: _device());
        final id = _newFileId();
        await _startAppTakeLive(c, ble, store, id);
        await _feed(c, ble, const [0]);

        // 第一次断连重连：device_info recording=true 只是让录音重新可见，未证明前只读。
        await _dropAndSettleStop(c, ble, reason: 'first drop');
        ble.emitConnection(true);
        await _until(() => c.connected, reason: 'first reconnect');
        _emitDeviceInfo(ble, recording: true);
        await _until(() => c.recording, reason: 'device_info recording=true');
        expect(c.isDeviceButtonTake, isFalse);
        expect(c.canControlActiveTake, isFalse);
        expect(c.activeTakeReadOnly, isTrue);

        // 1A06 命名这笔 take 的文件：恢复计划重新证明，恢复控制。
        ble.emitRecordStatus(id);
        await _until(
          () =>
              c.canPauseRecording &&
              c.realtimeState.active &&
              c.realtimeState.fileId == id,
          reason: 'the resume plan restores control for $id',
        );
        expect(c.canControlActiveTake, isTrue);
        expect(c.activeTakeReadOnly, isFalse);
        expect(c.isDeviceButtonTake, isFalse);
        expect(c.canStopRecording, isTrue);
        expect(c.shutdownMayNeedStop, isTrue);

        // 第二次断连重连：证明不跨链路。device_info 让录音重新可见，但只读。
        await _dropAndSettleStop(c, ble, reason: 'second drop');
        ble.emitConnection(true);
        await _until(() => c.connected, reason: 'second reconnect');
        _emitDeviceInfo(ble, recording: true);
        await _until(
          () => c.recording && c.encryptReady && c.phase == AppPhase.ready,
          reason: 'recording visible again and the handshake settled',
        );
        expect(c.recordingPaused, isFalse);
        expect(c.isDeviceButtonTake, isFalse);
        expect(c.canControlActiveTake, isFalse);
        expect(c.activeTakeReadOnly, isTrue);
        expect(c.canPauseRecording, isFalse);
        expect(c.canResumeRecording, isFalse);
        expect(c.canStopRecording, isFalse);
        expect(c.shutdownMayNeedStop, isFalse);
        var snap = MenuBarSnapshot.fromController(c);
        expect(snap.stateLabel, '录音中');
        expect(snap.status, _zhStatusTakeUnconfirmed);
        expect(snap.canPause, isFalse);
        expect(snap.canResume, isFalse);
        expect(snap.canStop, isFalse);

        ble.writes.clear();
        await c.pauseRecord();
        expect(c.errorMessage, _zhTakeUnconfirmedReadOnly);
        await c.stopRecord();
        expect(c.errorMessage, _zhTakeUnconfirmedReadOnly);
        expect(_controlPayloads(ble.writes), isEmpty);
        expect(c.recording, isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(c.recording, isTrue);
        expect(c.canControlActiveTake, isFalse);

        // 新的 1A06 与恢复计划才恢复控制。
        ble.emitRecordStatus(id);
        await _until(
          () =>
              c.canPauseRecording &&
              c.realtimeState.active &&
              c.realtimeState.fileId == id,
          reason: 'a new resume plan restores control for $id',
        );
        expect(c.canControlActiveTake, isTrue);
        expect(c.activeTakeReadOnly, isFalse);
        expect(c.canStopRecording, isTrue);
        ble.writes.clear();
        await c.stopRecord();
        expect(_controlPayloads(ble.writes), [0]);
      }

      // 变体二：第二次重连由无 fileId 的 status 1 恢复 recording。
      {
        final ble = _EcdhBle()..probeRecording = false;
        final store = await _identityStore();
        final c = _controller(ble, store: store, device: _device());
        final id = _newFileId();
        await _startAppTakeLive(c, ble, store, id);
        await _feed(c, ble, const [0]);

        await _dropAndSettleStop(c, ble, reason: 'first drop');
        ble.emitConnection(true);
        await _until(() => c.connected, reason: 'first reconnect');
        _emitDeviceInfo(ble, recording: true);
        await _until(() => c.recording, reason: 'device_info recording=true');
        ble.emitRecordStatus(id);
        await _until(
          () =>
              c.canPauseRecording &&
              c.realtimeState.active &&
              c.realtimeState.fileId == id,
          reason: 'the resume plan restores control for $id',
        );
        expect(c.canControlActiveTake, isTrue);

        await _dropAndSettleStop(c, ble, reason: 'second drop');
        ble.emitConnection(true);
        await _until(() => c.connected, reason: 'second reconnect');
        ble.emitStatus(1);
        await _until(
          () => c.recording && c.encryptReady && c.phase == AppPhase.ready,
          reason: 'id-less status 1 keeps the take without proving it',
        );
        expect(c.recordingPaused, isFalse);
        expect(c.isDeviceButtonTake, isFalse);
        expect(c.canControlActiveTake, isFalse);
        expect(c.activeTakeReadOnly, isTrue);
        expect(c.canPauseRecording, isFalse);
        expect(c.canStopRecording, isFalse);
        expect(c.shutdownMayNeedStop, isFalse);
        final snap = MenuBarSnapshot.fromController(c);
        expect(snap.status, _zhStatusTakeUnconfirmed);
        expect(snap.canPause, isFalse);
        expect(snap.canStop, isFalse);

        ble.writes.clear();
        await c.pauseRecord();
        expect(c.errorMessage, _zhTakeUnconfirmedReadOnly);
        await c.stopRecord();
        expect(c.errorMessage, _zhTakeUnconfirmedReadOnly);
        expect(_controlPayloads(ble.writes), isEmpty);
        expect(c.recording, isTrue);

        ble.emitRecordStatus(id);
        await _until(
          () =>
              c.canPauseRecording &&
              c.realtimeState.active &&
              c.realtimeState.fileId == id,
          reason: 'a new resume plan restores control for $id',
        );
        expect(c.canControlActiveTake, isTrue);
        expect(c.activeTakeReadOnly, isFalse);
        ble.writes.clear();
        await c.stopRecord();
        expect(_controlPayloads(ble.writes), [0]);
      }
    },
  );

  // ── 生产顺序的 connect() ───────────────────────────────────────────────

  test('生产顺序 connect()：device_info recording=true 先于清单，1A06 之前只读且不写控制帧，1A06 的恢复计划恢复控制', () async {
    final device = _device();
    final ble = _ConnectBle()..deviceInfoRecording = false;
    final store = await _identityStore();
    final c = _controller(ble, store: store, device: device);
    final id = _newFileId();

    // 链路先经生产 connect() 建立（空闲设备），再开始 App take。
    await c.connect(device);
    expect(c.connected, isTrue);

    // App 开始 → 1A06 → 实时流。
    expect(await c.startRecord(), isTrue, reason: 'App start');
    await _until(() => c.recording, reason: 'App take recording');
    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'App take live for $id',
    );
    expect(c.isDeviceButtonTake, isFalse);
    expect(c.canControlActiveTake, isTrue);
    expect(c.activeTakeReadOnly, isFalse);
    final token = c.realtimeState.takeToken!;
    expect(token, greaterThan(0));
    await _until(
      () =>
          store.identityForToken(token)?.phase == TakePhase.live &&
          store.identityForToken(token)?.fileId == id,
      reason: 'the live App take is journaled',
    );

    // 断连后走生产 connect()：device_info recording=true 先于清单到达。
    await _dropAndSettleStop(c, ble, reason: 'passive drop');
    expect(c.recording, isFalse);
    ble
      ..deviceInfoRecording = true
      ..listEntries = {id: 3 * OfflineFileEntry.listUnitsPerFrame}
      ..listCurrentFileId = id
      ..listCurrentDuration = 60;
    await c.connect(device);

    // 1A06 之前：录音可见但只读。
    expect(c.connected, isTrue);
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    expect(c.isDeviceButtonTake, isFalse);
    expect(c.canControlActiveTake, isFalse);
    expect(c.activeTakeReadOnly, isTrue);
    expect(c.canPauseRecording, isFalse);
    expect(c.canResumeRecording, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(c.shutdownMayNeedStop, isFalse);
    var snap = MenuBarSnapshot.fromController(c);
    expect(snap.stateLabel, '录音中');
    expect(snap.status, _zhStatusTakeUnconfirmed);
    expect(snap.canPause, isFalse);
    expect(snap.canResume, isFalse);
    expect(snap.canStop, isFalse);

    // 清单到达：它不能提供同一文件的证据，实时流没有自行打开。
    await _until(
      () => c.files.any((file) => file.fileId == id),
      reason: 'the connect inventory arrived',
    );
    expect(c.realtimeState.active, isFalse);
    expect(c.canControlActiveTake, isFalse);
    expect(c.activeTakeReadOnly, isTrue);

    // 没有 1A06 时：暂停与结束都拒绝，不写任何控制帧。
    ble.writes.clear();
    await c.pauseRecord();
    expect(c.errorMessage, _zhTakeUnconfirmedReadOnly);
    await c.stopRecord();
    expect(c.errorMessage, _zhTakeUnconfirmedReadOnly);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recording, isTrue);

    // 1A06 命名这笔 take 的文件：恢复计划重新证明，恢复控制。
    ble.emitRecordStatus(id);
    await _until(
      () =>
          c.canPauseRecording &&
          c.realtimeState.active &&
          c.realtimeState.fileId == id,
      reason: 'the resume plan restores control for $id',
    );
    expect(c.realtimeState.takeToken, token);
    expect(c.isDeviceButtonTake, isFalse);
    expect(c.canControlActiveTake, isTrue);
    expect(c.activeTakeReadOnly, isFalse);
    expect(c.canPauseRecording, isTrue);
    expect(c.canResumeRecording, isFalse);
    expect(c.canStopRecording, isTrue);
    expect(c.shutdownMayNeedStop, isTrue);
    snap = MenuBarSnapshot.fromController(c);
    expect(snap.stateLabel, '录音中');
    expect(snap.status, matches(RegExp(r'^已录 \d{2}:\d{2}$')));
    expect(snap.canPause, isTrue);
    expect(snap.canResume, isFalse);
    expect(snap.canStop, isTrue);

    ble.writes.clear();
    await c.stopRecord();
    expect(_controlPayloads(ble.writes), [0]);
  });

  // ── App 重启后经生产 connect() 接管的已恢复 take ────────────────────────

  test(
    'App 重启后经生产 connect() 接管的已恢复 take 成为设备按键 take：只读，清单与 1A06 都无法交回控制',
    () async {
      final device = _device();
      final id = _newFileId();
      final seed = await _seedCrashedAppTake(
        fileId: id,
        device: device,
        sequences: const [0],
      );
      final token = seed.token;
      expect(token, greaterThan(0));

      // 新进程：同一个 journal 文件上的新 store。
      final store2 = TakeIdentityStore(debugFile: seed.journal);
      await store2.load();
      addTearDown(store2.close);
      expect(store2.loadFailed, isFalse);
      // connect() 之前：已恢复的 take 与其 token 都在。
      expect(store2.latestResumableAppTake()?.token, token);
      expect(store2.latestResumableAppTake()?.fileId, id);
      expect(store2.identityForToken(token)?.phase, TakePhase.live);

      final ble2 = _ConnectBle()
        ..deviceInfoRecording = true
        ..listEntries = {id: 3 * OfflineFileEntry.listUnitsPerFrame};
      final c2 = _freshController(ble2, store: store2, device: device);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(c2.recording, isFalse);
      expect(c2.recordingPaused, isFalse);
      expect(c2.isDeviceButtonTake, isFalse);
      expect(c2.activeTakeReadOnly, isFalse);

      await c2.connect(device);

      // 设备编号的设备按键 take 记在 journal 里（starting 行，尚无文件）。
      final deviceRows = store2.takes
          .where((take) => take.owner == TakeOwner.device && take.token < 0)
          .toList();
      expect(deviceRows, hasLength(1));
      expect(deviceRows.single.phase, TakePhase.starting);
      expect(deviceRows.single.fileId, isNull);

      // 已恢复的 App take 变成了设备按键 take：只读。
      expect(c2.connected, isTrue);
      expect(c2.recording, isTrue);
      expect(c2.recordingPaused, isFalse);
      expect(c2.isDeviceButtonTake, isTrue);
      expect(c2.canControlActiveTake, isFalse);
      expect(c2.activeTakeReadOnly, isTrue);
      expect(c2.canPauseRecording, isFalse);
      expect(c2.canResumeRecording, isFalse);
      expect(c2.canStopRecording, isFalse);
      expect(c2.shutdownMayNeedStop, isFalse);
      var snap = MenuBarSnapshot.fromController(c2);
      expect(snap.stateLabel, '录音中');
      expect(snap.status, _zhStatusDeviceButtonTake);
      expect(snap.canPause, isFalse);
      expect(snap.canResume, isFalse);
      expect(snap.canStop, isFalse);

      // 清单到达：不能把控制交回 App，实时流没有自行打开。
      await _until(
        () => c2.files.any((file) => file.fileId == id),
        reason: 'the connect inventory arrived',
      );
      expect(c2.realtimeState.active, isFalse);
      expect(c2.canControlActiveTake, isFalse);

      // 1A06 命名文件：旧的 App token 认领不了这个文件，仍是设备按键 take。
      ble2.writes.clear();
      ble2.emitRecordStatus(id);
      await _until(
        () => c2.realtimeState.active && c2.realtimeState.fileId == id,
        reason: 'the device take opens live for $id',
      );
      expect(c2.realtimeState.takeToken, isNotNull);
      expect(c2.realtimeState.takeToken!, lessThan(0));
      expect(c2.realtimeState.takeToken, isNot(token));
      expect(c2.realtimeState.resumedSession, isFalse);
      expect(c2.recording, isTrue);
      expect(c2.isDeviceButtonTake, isTrue);
      expect(c2.canControlActiveTake, isFalse);
      expect(c2.activeTakeReadOnly, isTrue);
      expect(c2.canPauseRecording, isFalse);
      expect(c2.canResumeRecording, isFalse);
      expect(c2.canStopRecording, isFalse);
      expect(c2.shutdownMayNeedStop, isFalse);

      await c2.pauseRecord();
      expect(c2.errorMessage, _zhDeviceTakeReadOnly);
      await c2.stopRecord();
      expect(c2.errorMessage, _zhDeviceTakeReadOnly);
      expect(_controlPayloads(ble2.writes), isEmpty);
      expect(c2.recording, isTrue);

      ble2.emitStatus(0, durationSec: 30);
      await _until(
        () => !c2.recording,
        reason: 'the device take ends by status 0',
      );
      expect(c2.isDeviceButtonTake, isFalse);
      expect(c2.activeTakeReadOnly, isFalse);
    },
  );

  // ── 仅由 memo 持有的长暂停 App take ─────────────────────────────────────

  test('长暂停后仅由 memo 持有的 App take：未证明前只读，1A06 的恢复计划证明后可控', () async {
    final ble = _EcdhBle()..probeRecording = false;
    final store = await _identityStore();
    final c = _controller(ble, store: store, device: _device());
    final id = _newFileId();
    final token = await _startAppTakeLive(c, ble, store, id);
    await _feed(c, ble, const [0]);

    await c.pauseRecord();
    expect(_controlPayloads(ble.writes), contains(2));
    await _until(() => c.recordingPaused, reason: 'App pause');

    // 真实的 2 s 空闲收尾：实时流结束，take 只留在 memo 里。
    await _until(
      () =>
          !c.realtimeState.active &&
          c.realtimeState.finalizeReason == 'recording_paused' &&
          c.recordingPaused &&
          c.activeTakeStartedAt == null,
      timeout: const Duration(seconds: 6),
      reason: 'the long-pause final leaves the memo as the only holder',
    );
    expect(c.isDeviceButtonTake, isFalse);
    expect(c.canControlActiveTake, isTrue);
    expect(c.activeTakeReadOnly, isFalse);
    expect(c.canResumeRecording, isTrue);
    expect(c.canStopRecording, isTrue);
    expect(c.shutdownMayNeedStop, isTrue);

    // 设备按键让同一笔 take 继续录制：仍归 memo 持有，未证明前只读。
    ble.emitStatus(1);
    await _until(
      () => c.recording && c.phase == AppPhase.ready,
      reason: 'the device resumes the same take',
    );
    expect(c.recordingPaused, isFalse);
    expect(c.activeTakeElapsed, isNull);
    expect(c.isDeviceButtonTake, isFalse);
    expect(c.canControlActiveTake, isFalse);
    expect(c.activeTakeReadOnly, isTrue);
    expect(c.canPauseRecording, isFalse);
    expect(c.canResumeRecording, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(c.shutdownMayNeedStop, isFalse);
    var snap = MenuBarSnapshot.fromController(c);
    expect(snap.stateLabel, '录音中');
    expect(snap.status, _zhStatusTakeUnconfirmed);
    expect(snap.canPause, isFalse);
    expect(snap.canResume, isFalse);
    expect(snap.canStop, isFalse);

    ble.writes.clear();
    await c.pauseRecord();
    expect(c.errorMessage, _zhTakeUnconfirmedReadOnly);
    await c.stopRecord();
    expect(c.errorMessage, _zhTakeUnconfirmedReadOnly);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recording, isTrue);

    // 1A06 命名这笔 take 的文件：恢复计划证明 memo，恢复控制。
    ble.emitRecordStatus(id);
    await _until(
      () =>
          c.canPauseRecording &&
          c.realtimeState.active &&
          c.realtimeState.fileId == id,
      reason: 'the resume plan proves the memo take for $id',
    );
    expect(c.realtimeState.takeToken, token);
    expect(c.isDeviceButtonTake, isFalse);
    expect(c.canControlActiveTake, isTrue);
    expect(c.activeTakeReadOnly, isFalse);
    expect(c.canStopRecording, isTrue);
    expect(c.shutdownMayNeedStop, isTrue);
    snap = MenuBarSnapshot.fromController(c);
    // 仅由 memo 持有的 take 没有 _appTake，activeTakeElapsed 为 null（不随本波
    // 改变），所以状态是「正在收录音频」而不是「已录 mm:ss」，也不是只读文案。
    expect(snap.status, _zhStatusReceivingAudio);
    expect(snap.status, isNot(_zhStatusDeviceButtonTake));
    expect(snap.status, isNot(_zhStatusTakeUnconfirmed));
    expect(snap.canPause, isTrue);
    expect(snap.canStop, isTrue);

    ble.writes.clear();
    await c.stopRecord();
    expect(_controlPayloads(ble.writes), [0]);
  });

  // ── 证明在恢复计划作出时就已记录 ───────────────────────────────────────

  test('证明在恢复计划作出时就已记录：1A/07 写还被挡住时已可控，再次断连又只读，新的计划恢复控制', () async {
    final ble = _EcdhBle()..probeRecording = false;
    final store = await _identityStore();
    final c = _controller(ble, store: store, device: _device());
    final id = _newFileId();
    final token = await _startAppTakeLive(c, ble, store, id);
    await _feed(c, ble, const [0]);

    // 第一次断连重连：device_info recording=true 让录音重新可见，未证明前只读。
    await _dropAndSettleStop(c, ble, reason: 'first drop');
    ble.emitConnection(true);
    await _until(() => c.connected, reason: 'first reconnect');
    _emitDeviceInfo(ble, recording: true);
    await _until(
      () => c.recording && c.encryptReady && c.phase == AppPhase.ready,
      reason: 'recording visible again and the handshake settled',
    );
    expect(c.canControlActiveTake, isFalse);
    expect(c.activeTakeReadOnly, isTrue);

    // 挡住 1A/07 的写入：恢复计划已经作出并记下证明，但实时流还没打开。
    ble.holdLiveStarts();
    ble.emitRecordStatus(id);
    await _until(
      () => ble.heldLiveStarts == 1,
      reason: 'the live start write is on the wire and held',
    );
    expect(c.realtimeState.active, isFalse);
    expect(c.recording, isTrue);
    expect(c.isDeviceButtonTake, isFalse);
    expect(c.canControlActiveTake, isTrue);
    expect(c.activeTakeReadOnly, isFalse);
    expect(c.canPauseRecording, isTrue);
    expect(c.canResumeRecording, isFalse);
    expect(c.canStopRecording, isTrue);
    expect(c.shutdownMayNeedStop, isTrue);

    // 放行写入：实时流打开，仍然可控。
    ble.releaseLiveStarts();
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'the live stream opened for $id',
    );
    expect(c.realtimeState.takeToken, token);
    expect(c.canControlActiveTake, isTrue);
    expect(c.activeTakeReadOnly, isFalse);
    expect(c.canPauseRecording, isTrue);
    expect(c.canStopRecording, isTrue);

    // 再次断连重连：证明不跨链路，只读；暂停与结束不写控制帧。
    await _dropAndSettleStop(c, ble, reason: 'second drop');
    ble.emitConnection(true);
    await _until(() => c.connected, reason: 'second reconnect');
    _emitDeviceInfo(ble, recording: true);
    await _until(
      () => c.recording && c.encryptReady && c.phase == AppPhase.ready,
      reason: 'recording visible again and the handshake settled',
    );
    expect(c.isDeviceButtonTake, isFalse);
    expect(c.canControlActiveTake, isFalse);
    expect(c.activeTakeReadOnly, isTrue);
    expect(c.canPauseRecording, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(c.shutdownMayNeedStop, isFalse);
    ble.writes.clear();
    await c.pauseRecord();
    expect(c.errorMessage, _zhTakeUnconfirmedReadOnly);
    await c.stopRecord();
    expect(c.errorMessage, _zhTakeUnconfirmedReadOnly);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recording, isTrue);

    // 新的 1A06 与恢复计划恢复控制，之后结束只写一个 00。
    ble.emitRecordStatus(id);
    await _until(
      () =>
          c.canPauseRecording &&
          c.realtimeState.active &&
          c.realtimeState.fileId == id,
      reason: 'a new resume plan restores control for $id',
    );
    expect(c.canControlActiveTake, isTrue);
    expect(c.activeTakeReadOnly, isFalse);
    ble.writes.clear();
    await c.stopRecord();
    expect(_controlPayloads(ble.writes), [0]);
  });

  // ── 重连边沿清除证明（纵深防御） ─────────────────────────────────────────

  test('没有断连的重连边沿也清除证明：只读，暂停与结束不写控制帧并给出待确认文案', () async {
    final ble = _EcdhBle()..probeRecording = false;
    final store = await _identityStore();
    final c = _controller(ble, store: store, device: _device());
    final id = _newFileId();
    await _startAppTakeLive(c, ble, store, id);
    await _feed(c, ble, const [0]);

    // 第一次断连重连：device_info recording=true 让录音重新可见，未证明前只读。
    await _dropAndSettleStop(c, ble, reason: 'first drop');
    ble.emitConnection(true);
    await _until(() => c.connected, reason: 'first reconnect');
    _emitDeviceInfo(ble, recording: true);
    await _until(
      () => c.recording && c.encryptReady && c.phase == AppPhase.ready,
      reason: 'recording visible again and the handshake settled',
    );
    expect(c.canControlActiveTake, isFalse);
    expect(c.activeTakeReadOnly, isTrue);

    // 1A06 命名这笔 take 的文件：恢复计划记录证明，恢复控制。
    ble.emitRecordStatus(id);
    await _until(
      () =>
          c.canPauseRecording &&
          c.realtimeState.active &&
          c.realtimeState.fileId == id,
      reason: 'the resume plan proves the take for $id',
    );
    expect(c.canControlActiveTake, isTrue);
    expect(c.activeTakeReadOnly, isFalse);

    // 不发生断连，直接再来一个 connectionState(true) 边沿：证明属于上一条
    // 链路，新的 up 边沿必须清除它。生产每条链路只发一次 up，这里是纵深防御。
    // up 边沿会清空 errorMessage，用它确认边沿已处理完再断言。
    c.errorMessage = 'stale';
    ble.emitConnection(true);
    await _until(
      () => c.errorMessage == null,
      reason: 'the duplicate up edge is handled',
    );
    expect(c.recording, isTrue);
    expect(c.isDeviceButtonTake, isFalse);
    expect(c.canControlActiveTake, isFalse);
    expect(c.activeTakeReadOnly, isTrue);
    expect(c.canPauseRecording, isFalse);
    expect(c.canResumeRecording, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(c.shutdownMayNeedStop, isFalse);
    final snap = MenuBarSnapshot.fromController(c);
    expect(snap.status, _zhStatusTakeUnconfirmed);
    expect(snap.canPause, isFalse);
    expect(snap.canStop, isFalse);

    ble.writes.clear();
    await c.pauseRecord();
    expect(c.errorMessage, _zhTakeUnconfirmedReadOnly);
    await c.stopRecord();
    expect(c.errorMessage, _zhTakeUnconfirmedReadOnly);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recording, isTrue);
  });

  // ── 恢复的 App take 与显式断连 ──────────────────────────────────────────

  test('恢复的 App take 经显式断连失去证明，重连后新计划前只读、计划后恢复控制', () async {
    final device = _device();
    final id = _newFileId();
    final seed = await _seedCrashedAppTake(
      fileId: id,
      device: device,
      sequences: const [0],
    );
    final token = seed.token;

    final store2 = TakeIdentityStore(debugFile: seed.journal);
    await store2.load();
    addTearDown(store2.close);
    expect(store2.latestResumableAppTake()?.token, token);

    final ble2 = _EcdhBle()..probeRecording = false;
    final c2 = _controller(ble2, store: store2, device: device);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // 直接给 info 再刷新清单：已恢复的 take 被认领，恢复计划证明它。
    ble2.listEntries = {id: 320};
    ble2.listCurrentFileId = id;
    c2.info = DeviceInfoModel(recording: true, recordingKnown: true);
    await c2.refreshDeviceFiles();
    await _until(
      () => c2.realtimeState.active && c2.realtimeState.fileId == id,
      reason: 'the restarted process goes live for the same file',
    );
    expect(c2.realtimeState.takeToken, token);
    expect(c2.realtimeState.resumedSession, isTrue);

    ble2.emitRecordStatus(id);
    await _until(
      () =>
          c2.recording &&
          c2.realtimeState.active &&
          c2.realtimeState.fileId == id,
      reason: 'the restored take is recording again',
    );
    expect(c2.recordingPaused, isFalse);
    expect(c2.isDeviceButtonTake, isFalse);
    expect(c2.canControlActiveTake, isTrue);
    expect(c2.activeTakeReadOnly, isFalse);
    expect(c2.canPauseRecording, isTrue);
    expect(c2.canStopRecording, isTrue);
    // 恢复的 take 没有 App 自己的开始证据（_appTakeStarted 与
    // _appDeviceTakeOpenForCurrentDevice 都是 false），退出不会结束它——本波
    // 前后都一样，即使恢复计划让它重新可控。
    expect(c2.shutdownMayNeedStop, isFalse);
    var snap = MenuBarSnapshot.fromController(c2);
    expect(snap.stateLabel, '录音中');
    // 恢复的 take 没有 _appTake，activeTakeElapsed 为 null，状态是「正在收录音频」。
    expect(snap.status, _zhStatusReceivingAudio);
    expect(snap.canPause, isTrue);
    expect(snap.canStop, isTrue);

    // 显式断连：take 不再是活跃 take，也不再可控。
    await c2.forceDisconnect();
    await _until(() => !c2.connected, reason: 'explicit teardown');
    expect(c2.recording, isFalse);
    expect(c2.recordingPaused, isFalse);
    expect(c2.realtimeState.active, isFalse);
    expect(c2.isDeviceButtonTake, isFalse);
    expect(c2.canControlActiveTake, isFalse);
    expect(c2.activeTakeReadOnly, isFalse);
    expect(c2.canStopRecording, isFalse);
    expect(c2.shutdownMayNeedStop, isFalse);

    // 重连后，清单仍点名该文件，但握手被拒绝：认领未证明，只读。
    ble2.connectedFlag = true;
    ble2.emitConnection(true);
    await _until(() => c2.connected, reason: 'reconnect after teardown');
    ble2.answerEcdh = false;
    ble2.listEntries = {id: 320};
    ble2.listCurrentFileId = id;
    c2.info = DeviceInfoModel(recording: true, recordingKnown: true);
    await c2.refreshDeviceFiles();
    await _until(
      () => c2.liveStartRunnerIdleForTesting,
      reason: 'the refused handshake settles',
    );
    expect(c2.realtimeState.active, isFalse);

    ble2.emitRecordStatus(id);
    await _until(
      () => c2.recording,
      reason: 'the 1A06 claims the restored take',
    );
    await _until(
      () => c2.liveStartRunnerIdleForTesting,
      reason: 'the refused handshake settles again',
    );
    expect(c2.recordingPaused, isFalse);
    expect(c2.isDeviceButtonTake, isFalse);
    expect(c2.canControlActiveTake, isFalse);
    expect(c2.activeTakeReadOnly, isTrue);
    expect(c2.canPauseRecording, isFalse);
    expect(c2.canResumeRecording, isFalse);
    expect(c2.canStopRecording, isFalse);
    expect(c2.shutdownMayNeedStop, isFalse);
    snap = MenuBarSnapshot.fromController(c2);
    expect(snap.stateLabel, '录音中');
    expect(snap.status, _zhStatusTakeUnconfirmed);
    expect(snap.canPause, isFalse);
    expect(snap.canResume, isFalse);
    expect(snap.canStop, isFalse);

    ble2.writes.clear();
    await c2.pauseRecord();
    expect(c2.errorMessage, _zhTakeUnconfirmedReadOnly);
    await c2.stopRecord();
    expect(c2.errorMessage, _zhTakeUnconfirmedReadOnly);
    expect(_controlPayloads(ble2.writes), isEmpty);
    expect(c2.recording, isTrue);

    // 握手恢复后，1A06 的恢复计划重新证明，恢复控制。
    ble2.answerEcdh = true;
    ble2.emitRecordStatus(id);
    await _until(
      () =>
          c2.canPauseRecording &&
          c2.realtimeState.active &&
          c2.realtimeState.fileId == id,
      reason: 'a new resume plan restores control for the restored take',
    );
    expect(c2.realtimeState.takeToken, token);
    expect(c2.realtimeState.resumedSession, isTrue);
    expect(c2.isDeviceButtonTake, isFalse);
    expect(c2.canControlActiveTake, isTrue);
    expect(c2.activeTakeReadOnly, isFalse);
    expect(c2.canStopRecording, isTrue);
    // 恢复计划恢复的是控制权，不是退出停止：恢复的 take 退出时仍不会被结束。
    expect(c2.shutdownMayNeedStop, isFalse);
    ble2.writes.clear();
    await c2.stopRecord();
    expect(_controlPayloads(ble2.writes), [0]);
  });

  // ── 持有的 App take 绑定到它的文件：设备按键新 take 接管 ────────────────

  test(
    '仅由 memo 持有的已证明 take：1A0A done 后设备开始另一个文件，成为设备按键 take，暂停与结束不写控制帧',
    () async {
      final f = _newFileId();
      final g = _newFileId();
      final held = await _memoHeldProvenTake(f);
      held.ble.emitFileDone();
      await _until(
        () =>
            !held.c.realtimeState.active &&
            held.c.realtimeState.finalizeReason == 'done',
        reason: 'the held take stream ends with done',
      );
      held.ble.emitRecordStatus(g);
      await _expectDeviceTakeReplacedHeld(held.c, held.ble, g);
      expect(held.c.realtimeState.takeToken, isNot(held.token));
      expect(
        held.store.identityForToken(held.token)?.phase,
        TakePhase.superseded,
      );
      expect(held.store.identityForToken(held.token)?.owner, TakeOwner.app);
      final deviceToken = held.c.realtimeState.takeToken!;
      expect(held.store.identityForToken(deviceToken)?.owner, TakeOwner.device);
      expect(held.store.identityForToken(deviceToken)?.fileId, g);
      expect(held.store.identityForToken(deviceToken)?.phase, TakePhase.live);
    },
  );

  test(
    '仅由 memo 持有的已证明 take：设备直接开始另一个文件（1A06），成为设备按键 take，暂停与结束不写控制帧',
    () async {
      final f = _newFileId();
      final g = _newFileId();
      final held = await _memoHeldProvenTake(f);
      held.ble.emitRecordStatus(g);
      await _expectDeviceTakeReplacedHeld(held.c, held.ble, g);
      expect(held.c.realtimeState.takeToken, isNot(held.token));
      expect(
        held.store.identityForToken(held.token)?.phase,
        TakePhase.superseded,
      );
      final deviceToken = held.c.realtimeState.takeToken!;
      expect(held.store.identityForToken(deviceToken)?.owner, TakeOwner.device);
      expect(held.store.identityForToken(deviceToken)?.fileId, g);
    },
  );

  test('仅由 memo 持有的已证明 take：设备暂停后无 fileId 的 status 1 与 1A06(G)，成为设备按键 take，暂停与结束不写控制帧', () async {
    final f = _newFileId();
    final g = _newFileId();
    final held = await _memoHeldProvenTake(f);
    held.ble.emitStatus(2);
    await _until(
      () => held.c.recordingPaused,
      reason: 'the device pauses the held take',
    );
    expect(held.c.isDeviceButtonTake, isFalse);
    expect(held.c.canResumeRecording, isTrue);
    final before = held.ble.listRequests;
    held.ble.emitStatus(1);
    await _until(
      () => held.c.recording && !held.c.recordingPaused,
      reason: 'the id-less status 1 keeps recording',
    );
    await _until(
      () => held.ble.listRequests > before,
      reason: 'the id-less status 1 requests the inventory',
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));
    held.ble.emitRecordStatus(g);
    await _expectDeviceTakeReplacedHeld(held.c, held.ble, g);
    expect(held.c.realtimeState.takeToken, isNot(held.token));
    expect(
      held.store.identityForToken(held.token)?.phase,
      TakePhase.superseded,
    );
    final deviceToken = held.c.realtimeState.takeToken!;
    expect(held.store.identityForToken(deviceToken)?.owner, TakeOwner.device);
    expect(held.store.identityForToken(deviceToken)?.fileId, g);
  });

  test(
    '仅由 memo 持有的已证明 take：握手被拒绝、实时流打不开时，命名另一个文件的 1A06 仍在帧到达时接管为设备按键 take',
    () async {
      final f = _newFileId();
      final g = _newFileId();
      final held = await _memoHeldProvenTake(f);
      final c = held.c;
      final ble = held.ble;
      // 设备拒绝加密握手：G 的实时流打不开，接管仍必须在帧到达时生效。
      c.encryptReady = false;
      ble.answerEcdh = false;
      ble.emitRecordStatus(g);
      await _until(
        () => c.recording && c.liveStartRunnerIdleForTesting,
        reason: 'the frame is handled and the refused live start settles',
      );
      expect(c.isDeviceButtonTake, isTrue);
      expect(c.canControlActiveTake, isFalse);
      expect(c.activeTakeReadOnly, isTrue);
      expect(c.canPauseRecording, isFalse);
      expect(c.canStopRecording, isFalse);
      expect(c.shutdownMayNeedStop, isFalse);
      final snap = MenuBarSnapshot.fromController(c);
      expect(snap.stateLabel, '录音中');
      expect(snap.takeReadOnly, isTrue);
      expect(snap.deviceButtonTake, isTrue);
      expect(snap.status, _zhStatusDeviceButtonTake);
      expect(snap.canPause, isFalse);
      expect(snap.canResume, isFalse);
      expect(snap.canStop, isFalse);

      ble.writes.clear();
      await c.pauseRecord();
      expect(c.errorMessage, _zhDeviceTakeReadOnly);
      await c.stopRecord();
      expect(c.errorMessage, _zhDeviceTakeReadOnly);
      expect(_controlPayloads(ble.writes), isEmpty);
      expect(c.recording, isTrue);
      expect(c.isDeviceButtonTake, isTrue);
      expect(c.canControlActiveTake, isFalse);
      expect(
        held.store.identityForToken(held.token)?.phase,
        TakePhase.superseded,
      );
      final deviceRows = held.store.takes
          .where((take) => take.owner == TakeOwner.device && take.token < 0)
          .toList();
      expect(deviceRows, hasLength(1));
      expect(deviceRows.single.fileId, g);
    },
  );

  test('重启后恢复并被恢复计划证明的 take：设备开始另一个文件时成为设备按键 take，暂停与结束不写控制帧', () async {
    final device = _device();
    final f = _newFileId();
    final g = _newFileId();
    final seed = await _seedCrashedAppTake(
      fileId: f,
      device: device,
      sequences: const [0],
    );
    final token = seed.token;
    final store2 = TakeIdentityStore(debugFile: seed.journal);
    await store2.load();
    addTearDown(store2.close);
    expect(store2.latestResumableAppTake()?.token, token);

    final ble = _EcdhBle()..probeRecording = false;
    final c = _controller(ble, store: store2, device: device)
      ..pauseClaimSettle = const Duration(milliseconds: 80);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(c.recording, isFalse);

    // 清单点名恢复 take 的文件，恢复计划证明它；1A06 让它进入录音中。
    ble.listEntries = {f: 320};
    ble.listCurrentFileId = f;
    c.info = DeviceInfoModel(recording: true, recordingKnown: true);
    await c.refreshDeviceFiles();
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == f,
      reason: 'the restored take resumes for $f',
    );
    expect(c.realtimeState.takeToken, token);
    expect(c.realtimeState.resumedSession, isTrue);
    ble.emitRecordStatus(f);
    await _until(
      () =>
          c.recording &&
          c.canPauseRecording &&
          c.realtimeState.active &&
          c.realtimeState.fileId == f,
      reason: 'the restored take is recording and proven for $f',
    );
    expect(c.isDeviceButtonTake, isFalse);
    expect(c.canControlActiveTake, isTrue);
    expect(c.activeTakeReadOnly, isFalse);

    // 设备停止 F（未观察到 status 0），随后开始设备按键 take G。
    ble.emitRecordStatus(g);
    await _expectDeviceTakeReplacedHeld(c, ble, g);
    expect(c.realtimeState.takeToken, isNot(token));
    expect(c.realtimeState.takeToken!, lessThan(0));
    expect(store2.identityForToken(token)?.phase, TakePhase.superseded);
    expect(store2.identityForToken(token)?.fileId, f);
    final deviceToken = c.realtimeState.takeToken!;
    expect(store2.identityForToken(deviceToken)?.owner, TakeOwner.device);
    expect(store2.identityForToken(deviceToken)?.fileId, g);
  });

  test('持有的已证明 take：同一文件的再次 1A06 与设备暂停都不构成新 take，控制与继续保持可用', () async {
    final f = _newFileId();
    final held = await _memoHeldProvenTake(f);
    final c = held.c;
    final ble = held.ble;

    // 同一文件的 1A06 不是新的设备 take：仍由原 token 控制。
    ble.emitRecordStatus(f);
    await _until(
      () => c.liveStartRunnerIdleForTesting,
      reason: 'the repeated 1A06 start settles',
    );
    expect(c.realtimeState.takeToken, held.token);
    expect(c.isDeviceButtonTake, isFalse);
    expect(c.canControlActiveTake, isTrue);
    expect(c.activeTakeReadOnly, isFalse);
    expect(c.canPauseRecording, isTrue);
    expect(c.canStopRecording, isTrue);
    expect(MenuBarSnapshot.fromController(c).takeReadOnly, isFalse);

    // 同一文件的下一片音频到达后，再让设备暂停它：非 App 发起的暂停确认后
    // 是暂停中的 App take，继续仍可用。
    final beforeBytes = c.realtimeState.bytesReceived;
    ble.emitSlice(1);
    await _until(
      () => c.realtimeState.bytesReceived > beforeBytes,
      reason: 'a slice arrives for the same file',
    );
    ble.emitStatus(2);
    await _until(
      () => c.recordingPaused,
      reason: 'the device pause of the same file settles',
    );
    expect(c.recording, isFalse);
    expect(c.isDeviceButtonTake, isFalse);
    expect(c.canControlActiveTake, isTrue);
    expect(c.activeTakeReadOnly, isFalse);
    expect(c.canResumeRecording, isTrue);
    expect(c.canStopRecording, isTrue);
    expect(MenuBarSnapshot.fromController(c).canResume, isTrue);

    ble.writes.clear();
    await c.resumeRecord();
    expect(_controlPayloads(ble.writes), [1]);
    await _until(
      () => c.recording && !c.recordingPaused,
      reason: 'the App resume of the same file commits',
    );
    expect(c.canControlActiveTake, isTrue);
    expect(c.activeTakeReadOnly, isFalse);
    expect(c.isDeviceButtonTake, isFalse);
  });

  test('替换后的设备按键 take 被设备暂停：只读，继续被拒绝且不写控制帧', () async {
    final f = _newFileId();
    final g = _newFileId();
    final held = await _memoHeldProvenTake(f);
    final c = held.c;
    final ble = held.ble;

    ble.emitRecordStatus(g);
    await _expectDeviceTakeReplacedHeld(c, ble, g);
    final deviceToken = c.realtimeState.takeToken!;
    expect(deviceToken, lessThan(0));

    await _feed(c, ble, const [0, 1]);
    ble.emitStatus(2);
    await _until(
      () => c.recordingPaused,
      reason: 'the device pause of the new take settles',
    );
    expect(c.recording, isFalse);
    expect(c.isDeviceButtonTake, isTrue);
    expect(c.canControlActiveTake, isFalse);
    expect(c.activeTakeReadOnly, isTrue);
    expect(c.canPauseRecording, isFalse);
    expect(c.canResumeRecording, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(c.shutdownMayNeedStop, isFalse);
    final snap = MenuBarSnapshot.fromController(c);
    expect(snap.stateLabel, '已暂停');
    expect(snap.takeReadOnly, isTrue);
    expect(snap.deviceButtonTake, isTrue);
    expect(snap.status, _zhStatusDeviceButtonTakePaused);
    expect(snap.canPause, isFalse);
    expect(snap.canResume, isFalse);
    expect(snap.canStop, isFalse);

    ble.writes.clear();
    await c.resumeRecord();
    expect(c.errorMessage, _zhDeviceTakeReadOnly);
    await c.stopRecord();
    expect(c.errorMessage, _zhDeviceTakeReadOnly);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recordingPaused, isTrue);
    expect(c.isDeviceButtonTake, isTrue);
    expect(c.canControlActiveTake, isFalse);
  });

  test('仅由清单命名的设备按键新 take：没有帧命名文件也开始 G 的实时流，并接管持有的已证明 take', () async {
    final f = _newFileId();
    final g = _newFileId();
    final held = await _memoHeldProvenTake(f);
    final c = held.c;
    final ble = held.ble;

    // App 自己暂停这笔持有的 take，等实时流结束；恢复仍可用。
    await c.pauseRecord();
    await _until(
      () => !c.realtimeState.active && c.recordingPaused,
      timeout: const Duration(seconds: 6),
      reason: 'the App pause finalizes the stream',
    );
    expect(c.canResumeRecording, isTrue);

    // 设备开始另一个设备按键 take，只有无 fileId 的 status 1；控制器按清单
    // 页的当前传输文件开始 G 的实时流。没有任何帧命名 G。
    ble.stageList(fileId: g, frames: 3, duration: 60);
    final before = ble.listRequests;
    ble.emitStatus(1);
    await _until(
      () => ble.listRequests > before,
      reason: 'the id-less status 1 requests the inventory',
    );
    await _expectDeviceTakeReplacedHeld(c, ble, g);
    expect(c.realtimeState.takeToken, lessThan(0));
    expect(c.realtimeState.takeToken, isNot(held.token));
    expect(
      held.store.identityForToken(held.token)?.phase,
      TakePhase.superseded,
    );
    final deviceToken = c.realtimeState.takeToken!;
    expect(held.store.identityForToken(deviceToken)?.owner, TakeOwner.device);
    expect(held.store.identityForToken(deviceToken)?.fileId, g);
  });

  test('新链路首帧（prevWire == 0）命名另一个文件的 1A06 走既有新会话路径：只铸一个设备 take', () async {
    final device = _device();
    final f = _newFileId();
    final g = _newFileId();
    final seed = await _seedCrashedAppTake(
      fileId: f,
      device: device,
      sequences: const [0],
    );
    final token = seed.token;
    final store2 = TakeIdentityStore(debugFile: seed.journal);
    await store2.load();
    addTearDown(store2.close);
    expect(store2.latestResumableAppTake()?.token, token);

    final ble = _EcdhBle()..probeRecording = false;
    final c = _controller(ble, store: store2, device: device);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(c.recording, isFalse);
    expect(c.realtimeState.active, isFalse);

    // 新链路尚未收到任何状态帧（prevWire == 0）：命名另一个文件的 1A06 走
    // 既有的新会话路径铸一个设备 take，不经过持有的 take 接管。
    ble.emitRecordStatus(g);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == g,
      reason: 'the device take $g goes live',
    );
    expect(c.recording, isTrue);
    expect(c.realtimeState.takeToken, isNotNull);
    expect(c.realtimeState.takeToken!, lessThan(0));
    expect(c.realtimeState.takeToken, isNot(token));
    expect(c.isDeviceButtonTake, isTrue);
    expect(c.canControlActiveTake, isFalse);
    expect(c.activeTakeReadOnly, isTrue);
    final deviceRows = store2.takes
        .where((take) => take.owner == TakeOwner.device && take.token < 0)
        .toList();
    expect(deviceRows, hasLength(1));
    expect(deviceRows.single.token, c.realtimeState.takeToken);
    expect(deviceRows.single.fileId, g);
    expect(store2.identityForToken(token)?.phase, TakePhase.live);
  });

  // 设备按键 take 接管持有的 App take 是一个 take 边界：绑在持有 token 上的
  // 实时开始失效，新 take 的预开始清单不含它自己要打开的文件。

  test('持有的已证明 take 被设备 take 取代是 take 边界：停在握手前的持有文件实时开始不再打开它，规范导出不动', () async {
    final f = _newFileId();
    final g = _newFileId();
    final held = await _memoHeldProvenTakeOn(f, _EcdhBle());
    final c = held.c;
    final ble = held.ble;
    final exportPath = await _pauseHeldTake(c, f);
    final before = File(exportPath).readAsBytesSync();
    expect(before, hasLength(_frameBytes));

    // 当前文件密钥会话关闭、握手答复被挡住：命名持有文件的 1A06 发出的实时
    // 开始停在加密握手前。
    c.encryptReady = false;
    ble.holdEcdh();
    ble.emitRecordStatus(f);
    await _until(
      () => ble.heldHandshakes == 1,
      reason: 'the held file live start parks at the ECDH handshake',
    );
    expect(c.phase, AppPhase.busy);
    expect(_liveStartsFor(ble, f), 2);

    // 设备开始另一个文件：帧在握手仍挂起时到达，立即接管为设备按键 take，
    // 新 take 的开始排队等当前尝试结束。
    ble.emitRecordStatus(g);
    await _until(
      () =>
          held.store.identityForToken(held.token)?.phase ==
              TakePhase.superseded &&
          _deviceTakesFor(held.store, g).length == 1,
      reason: 'the 1A06(G) frame adopts the device take',
    );
    expect(held.store.identityForToken(held.token)?.owner, TakeOwner.app);
    expect(held.store.identityForToken(held.token)?.fileId, f);
    final deviceToken = _deviceTakesFor(held.store, g).single.token;
    expect(deviceToken, lessThan(0));
    final liveStartMark = ble.liveStarts.length;

    ble.releaseEcdh();
    await _until(
      () =>
          c.realtimeState.active &&
          c.realtimeState.fileId == g &&
          c.realtimeState.takeToken == deviceToken &&
          c.liveStartRunnerIdleForTesting &&
          held.store.identityForToken(deviceToken)?.phase == TakePhase.live,
      reason: 'the adopting device take G goes live under the device token',
    );
    expect(
      _liveStartsSince(ble, liveStartMark, f),
      0,
      reason: 'no realtime 1A/07 for the held file after the adoption',
    );
    expect(
      _liveStartsSince(ble, liveStartMark, g),
      1,
      reason: 'exactly one realtime 1A/07 for the adopting file',
    );
    expect(c.isDeviceButtonTake, isTrue);
    expect(c.canControlActiveTake, isFalse);
    expect(c.activeTakeReadOnly, isTrue);
    expect(c.canPauseRecording, isFalse);
    expect(c.canResumeRecording, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(c.shutdownMayNeedStop, isFalse);
    expect(
      held.store.identityForToken(held.token)?.phase,
      TakePhase.superseded,
    );
    expect(held.store.identityForToken(held.token)?.fileId, f);
    expect(held.store.identityForToken(deviceToken)?.owner, TakeOwner.device);
    expect(held.store.identityForToken(deviceToken)?.phase, TakePhase.live);
    expect(held.store.identityForToken(deviceToken)?.fileId, g);

    final canonical = File(exportPath);
    expect(
      canonical.existsSync(),
      isTrue,
      reason: 'the held export stays at its canonical path',
    );
    expect(canonical.readAsBytesSync(), equals(before));
    expect(
      _quarantinedFilesFor(f),
      isEmpty,
      reason: 'no export of the held file is moved into .quarantine',
    );
  });

  test(
    '持有 take 被设备 take 取代后，停在握手前的清单命名文件实时开始不再写额外的 1A/07：新 take 只开始一次',
    () async {
      final f = _newFileId();
      final g = _newFileId();
      final held = await _memoHeldProvenTakeOn(f, _EcdhBle());
      final c = held.c;
      final ble = held.ble;
      final exportPath = await _pauseHeldTake(c, f);
      final before = File(exportPath).readAsBytesSync();
      expect(before, hasLength(_frameBytes));

      // 设备恢复录音（无 fileId 的 status 1）：它的清单运行先以空页收尾；随后
      // 主动清单页点名 G，G 的实时开始停在加密握手前。
      ble.emitStatus(1);
      await _until(
        () =>
            c.statusMessage == M.waitingForRecordingStart.text(AppL10n.current),
        reason: 'the empty inventory answer settles and waits for the file',
      );
      c.encryptReady = false;
      ble.holdEcdh();
      ble.emitSinglePage(fileId: g, frames: 3, duration: 60);
      await _until(
        () => ble.heldHandshakes == 1,
        reason:
            'the inventory-named live start for G parks at the ECDH handshake',
      );
      expect(c.phase, AppPhase.busy);
      expect(_liveStartsFor(ble, g), 0);

      // 1A06(G) 在握手仍挂起时到达并接管为设备 take；放行后只有设备 take 自己
      // 的开始写 1A/07，旧 token 的尝试不再打开 G。
      ble.emitRecordStatus(g);
      await _until(
        () =>
            held.store.identityForToken(held.token)?.phase ==
                TakePhase.superseded &&
            _deviceTakesFor(held.store, g).length == 1,
        reason: 'the 1A06(G) frame adopts the device take',
      );
      final deviceToken = _deviceTakesFor(held.store, g).single.token;
      expect(deviceToken, lessThan(0));
      ble.releaseEcdh();
      await _until(
        () =>
            c.realtimeState.active &&
            c.realtimeState.fileId == g &&
            c.realtimeState.takeToken == deviceToken &&
            c.liveStartRunnerIdleForTesting &&
            held.store.identityForToken(deviceToken)?.phase == TakePhase.live,
        reason: 'G goes live under the device token',
      );
      expect(
        _liveStartsFor(ble, g),
        1,
        reason: 'exactly one realtime 1A/07 for G in the whole run',
      );
      expect(c.realtimeState.takeToken, deviceToken);
      expect(c.isDeviceButtonTake, isTrue);
      expect(c.canControlActiveTake, isFalse);
      expect(c.activeTakeReadOnly, isTrue);
      expect(held.store.identityForToken(held.token)?.owner, TakeOwner.app);
      expect(
        held.store.identityForToken(held.token)?.phase,
        TakePhase.superseded,
      );
      expect(held.store.identityForToken(held.token)?.fileId, f);
      expect(held.store.identityForToken(deviceToken)?.owner, TakeOwner.device);
      expect(held.store.identityForToken(deviceToken)?.fileId, g);

      expect(File(exportPath).readAsBytesSync(), equals(before));
      expect(_quarantinedFilesFor(f), isEmpty);
    },
  );

  test('排队中的持有文件开始绑定在旧 token 上，接管时被清掉：不写 1A/07、规范导出不动，流留在新设备 take 上', () async {
    final f = _newFileId();
    final g = _newFileId();
    final held = await _memoHeldProvenTakeOn(f, _EcdhBle());
    final c = held.c;
    final ble = held.ble;
    final exportPath = await _pauseHeldTake(c, f);
    final before = File(exportPath).readAsBytesSync();
    expect(before, hasLength(_frameBytes));

    // 设备恢复录音后，主动清单页点名 G：G 的实时开始停在加密握手前。
    ble.emitStatus(1);
    await _until(
      () => c.statusMessage == M.waitingForRecordingStart.text(AppL10n.current),
      reason: 'the empty inventory answer settles and waits for the file',
    );
    c.encryptReady = false;
    ble.holdEcdh();
    ble.emitSinglePage(fileId: g, frames: 3, duration: 60);
    await _until(
      () => ble.heldHandshakes == 1,
      reason:
          'the inventory-named live start for G parks at the ECDH handshake',
    );
    expect(c.phase, AppPhase.busy);
    expect(_deviceTakesFor(held.store, g), isEmpty);

    // 1A06(F) 在握手仍挂起时到达：它不接管，只在当前尝试后面排队一次 (F, T)。
    ble.emitRecordStatus(f);
    await _until(
      () => c.statusMessage == M.recordingFile(f).text(AppL10n.current),
      reason: 'the 1A06(F) frame queues a live start for the held file',
    );
    expect(held.store.identityForToken(held.token)?.phase, TakePhase.paused);
    expect(_deviceTakesFor(held.store, g), isEmpty);
    final liveStartMark = ble.liveStarts.length;

    // 放行握手：停在守卫里的 G 尝试在守卫路径上接管为设备 take 并开始 G；
    // 绑定在旧 token 上的排队 (F, T) 已被清掉，不会在之后打开持有文件。
    ble.releaseEcdh();
    await _until(
      () =>
          c.liveStartRunnerIdleForTesting &&
          ble.liveStarts.length > liveStartMark,
      reason: 'the parked live start resumes and the live-start runner settles',
    );
    expect(
      _liveStartsSince(ble, liveStartMark, f),
      0,
      reason: 'no realtime 1A/07 for the held file F after the adoption',
    );
    expect(
      _liveStartsSince(ble, liveStartMark, g),
      1,
      reason: 'exactly one realtime 1A/07 for the adopting file G',
    );
    final deviceToken = _deviceTakesFor(held.store, g).single.token;
    expect(deviceToken, lessThan(0));
    await _until(
      () =>
          c.realtimeState.active &&
          c.realtimeState.fileId == g &&
          c.realtimeState.takeToken == deviceToken &&
          held.store.identityForToken(deviceToken)?.phase == TakePhase.live,
      reason: 'the stream stays on G under the device token',
    );
    expect(c.isDeviceButtonTake, isTrue);
    expect(c.canControlActiveTake, isFalse);
    expect(c.activeTakeReadOnly, isTrue);
    expect(c.canPauseRecording, isFalse);
    expect(c.canResumeRecording, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(c.shutdownMayNeedStop, isFalse);
    expect(held.store.identityForToken(held.token)?.owner, TakeOwner.app);
    expect(
      held.store.identityForToken(held.token)?.phase,
      TakePhase.superseded,
    );
    expect(held.store.identityForToken(held.token)?.fileId, f);
    expect(held.store.identityForToken(deviceToken)?.owner, TakeOwner.device);
    expect(held.store.identityForToken(deviceToken)?.phase, TakePhase.live);
    expect(held.store.identityForToken(deviceToken)?.fileId, g);

    final canonical = File(exportPath);
    expect(
      canonical.existsSync(),
      isTrue,
      reason: 'the held export stays at its canonical path',
    );
    expect(canonical.readAsBytesSync(), equals(before));
    expect(
      _quarantinedFilesFor(f),
      isEmpty,
      reason: 'no export of the held file is moved into .quarantine',
    );
  });

  test('经接管守卫开始的设备文件第一次 1A/07 失败后，主动清单页仍能开始它；命名持有文件的页面被拒绝', () async {
    final f = _newFileId();
    final g = _newFileId();
    final held = await _memoHeldProvenTakeOn(f, _EcdhBle());
    final c = held.c;
    final ble = held.ble;
    final exportPath = await _pauseHeldTake(c, f);
    final before = File(exportPath).readAsBytesSync();
    expect(before, hasLength(_frameBytes));

    // 设备恢复录音，清单页点名 G：G 的实时开始在恢复计划守卫里接管为设备
    // take，第一次 1A/07 被注入失败一次。
    ble.failNextLiveStart = true;
    ble.stageList(fileId: g, frames: 3, duration: 60);
    ble.emitStatus(1);
    await _until(
      () =>
          ble.failedLiveStarts == 1 &&
          c.liveStartRunnerIdleForTesting &&
          !c.realtimeState.active &&
          c.realtimeState.finalizeReason == 'start_failed',
      reason: 'the guarded live start for G fails once and settles',
    );
    expect(c.recording, isTrue);
    expect(c.isDeviceButtonTake, isTrue);
    expect(c.canControlActiveTake, isFalse);
    expect(
      held.store.identityForToken(held.token)?.phase,
      TakePhase.superseded,
    );
    expect(held.store.identityForToken(held.token)?.fileId, f);
    final deviceToken = _deviceTakesFor(held.store, g).single.token;
    expect(deviceToken, lessThan(0));
    expect(held.store.identityForToken(deviceToken)?.phase, TakePhase.starting);
    expect(_liveStartsFor(ble, g), 1);

    // 控制：命名持有文件 F 的主动清单页被拒绝：不为 F 开始实时流，流保持
    // 不活跃。主动页不发起清单运行，它在包处理回合里就被当前 take 的页面
    // 守卫同步拒绝。被拒绝的页面是负结果：先等页面被处理（清单里有 F），
    // 再留一个短暂的收尾窗口，断言没有开始任何流。
    final liveStartsBeforeControl = ble.liveStarts.length;
    ble.emitSinglePage(fileId: f, frames: 1, duration: 0);
    await _until(
      () => c.files.any((entry) => entry.fileId == f),
      reason: 'the page naming the held file is processed',
    );
    await Future<void>.delayed(const Duration(milliseconds: 850));
    expect(
      ble.liveStarts.length,
      liveStartsBeforeControl,
      reason: 'the page naming the held file starts no realtime stream',
    );
    expect(
      _liveStartsFor(ble, f),
      2,
      reason: 'no realtime 1A/07 for the held file',
    );
    expect(c.realtimeState.active, isFalse);
    expect(c.liveStartRunnerIdleForTesting, isTrue);
    expect(held.store.identityForToken(deviceToken)?.phase, TakePhase.starting);

    // 主动清单页再点名 G：新设备 take 的预开始清单不含 G，页面开始它并上线。
    ble.emitSinglePage(fileId: g, frames: 3, duration: 60);
    await _until(
      () =>
          c.realtimeState.active &&
          c.realtimeState.fileId == g &&
          c.realtimeState.takeToken == deviceToken &&
          c.liveStartRunnerIdleForTesting &&
          held.store.identityForToken(deviceToken)?.phase == TakePhase.live,
      reason: 'the unsolicited page starts G under the device token',
    );
    expect(
      _liveStartsFor(ble, g),
      2,
      reason: 'two realtime 1A/07 for G: the failed one and the rescue',
    );
    expect(c.realtimeState.takeToken, deviceToken);
    expect(deviceToken, lessThan(0));
    expect(c.isDeviceButtonTake, isTrue);
    expect(c.canControlActiveTake, isFalse);
    expect(c.activeTakeReadOnly, isTrue);
    expect(c.canPauseRecording, isFalse);
    expect(c.canResumeRecording, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(c.shutdownMayNeedStop, isFalse);
    expect(held.store.identityForToken(held.token)?.owner, TakeOwner.app);
    expect(
      held.store.identityForToken(held.token)?.phase,
      TakePhase.superseded,
    );
    expect(held.store.identityForToken(held.token)?.fileId, f);
    expect(held.store.identityForToken(deviceToken)?.owner, TakeOwner.device);
    expect(held.store.identityForToken(deviceToken)?.phase, TakePhase.live);
    expect(held.store.identityForToken(deviceToken)?.fileId, g);

    expect(File(exportPath).readAsBytesSync(), equals(before));
    expect(_quarantinedFilesFor(f), isEmpty);
  });

  test('forceDisconnect 后暂停的 App take 保持暂停且仍可控，重连后继续与结束可用', () async {
    final ble = _EcdhBle()..probeRecording = false;
    final store = await _identityStore();
    final c = _controller(ble, store: store, device: _device());
    final id = _newFileId();

    expect(await c.startRecord(), isTrue, reason: 'App start');
    await _until(() => c.recording, reason: 'App take recording');
    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'App take live for $id',
    );
    await _feed(c, ble, const [0]);
    await c.pauseRecord();
    await _until(() => c.recordingPaused, reason: 'App pause');
    expect(c.isDeviceButtonTake, isFalse);
    expect(c.canControlActiveTake, isTrue);
    expect(c.activeTakeReadOnly, isFalse);
    expect(c.canResumeRecording, isTrue);
    expect(c.canStopRecording, isTrue);
    expect(c.shutdownMayNeedStop, isTrue);
    expect(MenuBarSnapshot.fromController(c).status, _zhStatusPausedKept);

    await c.forceDisconnect();
    await _until(() => !c.connected, reason: 'explicit teardown');
    // 离线：仍保持暂停，暂停的 App take 不受只读规则影响。
    expect(c.recording, isFalse);
    expect(c.recordingPaused, isTrue);
    expect(c.isDeviceButtonTake, isFalse);
    expect(c.canControlActiveTake, isTrue);
    expect(c.activeTakeReadOnly, isFalse);
    expect(c.canResumeRecording, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(c.shutdownMayNeedStop, isTrue);

    ble.emitConnection(true);
    await _until(() => c.connected, reason: 'reconnect while paused');
    expect(c.recordingPaused, isTrue);
    expect(c.canControlActiveTake, isTrue);
    expect(c.isDeviceButtonTake, isFalse);
    expect(c.activeTakeReadOnly, isFalse);
    expect(c.canResumeRecording, isTrue);
    expect(c.canStopRecording, isTrue);
    expect(c.shutdownMayNeedStop, isTrue);

    ble.writes.clear();
    await c.resumeRecord();
    expect(_controlPayloads(ble.writes), [1]);
    await _until(
      () =>
          c.recording &&
          !c.recordingPaused &&
          c.encryptReady &&
          c.phase == AppPhase.ready,
      reason: 'the resume committed and the background handshake settled',
    );
    expect(c.canControlActiveTake, isTrue);
    expect(c.isDeviceButtonTake, isFalse);
    expect(c.activeTakeReadOnly, isFalse);
    expect(c.canPauseRecording, isTrue);
    expect(c.canStopRecording, isTrue);
    expect(c.activeTakeElapsed, isNotNull);

    ble.writes.clear();
    await c.stopRecord();
    expect(_controlPayloads(ble.writes), [0]);
  });

  // ── 排队中的开始 ───────────────────────────────────────────────────────

  test('排队中的开始被设备 take 取代后清空且不写 01（新文件与设备暂停两种）；只有队列时结束取消队列且不写 00', () async {
    // 变体一：设备按键 1A06 打开新文件。
    {
      final ble = ButtonBle()..probeRecording = false;
      final store = await _identityStore();
      final c = _controller(
        ble,
        store: store,
        device: _device(),
        startQueueTimeout: const Duration(milliseconds: 300),
      );
      final appId = _newFileId();
      final deviceId = _newFileId();
      await _startAppTakeLive(c, ble, store, appId);

      // 上一段 App take：实时流仍活着时收到设备的 status 0。
      ble.emitStatus(0, durationSec: 3);
      await _until(
        () => !c.recording && c.realtimeState.active,
        reason: 'status 0 while the realtime transport is still finalizing',
      );
      expect(c.recordingPaused, isFalse);
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.activeTakeReadOnly, isFalse);

      // 此时按开始：只排队，不写 01。
      ble.writes.clear();
      expect(await c.startRecord(), isTrue, reason: 'the press is queued');
      expect(c.startQueued, isTrue);
      expect(_controlPayloads(ble.writes), isEmpty);

      // 设备按键开始新的设备 take：队列清空，绝不补写 01。
      ble.emitRecordStatus(deviceId);
      await _until(
        () =>
            c.recording &&
            c.realtimeState.active &&
            c.realtimeState.fileId == deviceId,
        reason: 'the device take opens live',
      );
      expect(c.startQueued, isFalse);
      expect(c.recordingPaused, isFalse);
      expect(c.statusMessage, isNot(_zhStartingRecording));
      expect(c.isDeviceButtonTake, isTrue);
      expect(c.canControlActiveTake, isFalse);
      expect(c.activeTakeReadOnly, isTrue);
      expect(c.canPauseRecording, isFalse);
      expect(c.canStopRecording, isFalse);
      expect(_controlPayloads(ble.writes), isEmpty);

      // 旧的传输收尾完成后再等过排队超时：仍然没有 01。
      ble.emitFileDone();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(c.startQueued, isFalse);
      expect(c.recording, isTrue);
      expect(c.canControlActiveTake, isFalse);
      expect(c.activeTakeReadOnly, isTrue);
      expect(_controlPayloads(ble.writes), isEmpty);
    }

    // 变体二：设备按键 take 被设备的 status 2 暂停；队列同样清空、不写 01。
    {
      final ble = ButtonBle()..probeRecording = false;
      final store = await _identityStore();
      final c = _controller(
        ble,
        store: store,
        device: _device(),
        startQueueTimeout: const Duration(milliseconds: 300),
      )..pauseClaimSettle = const Duration(milliseconds: 80);
      final appId = _newFileId();
      final deviceId = _newFileId();
      await _startAppTakeLive(c, ble, store, appId);

      ble.emitStatus(0, durationSec: 3);
      await _until(
        () => !c.recording && c.realtimeState.active,
        reason: 'status 0 while the realtime transport is still finalizing',
      );
      ble.writes.clear();
      expect(await c.startRecord(), isTrue, reason: 'the press is queued');
      expect(c.startQueued, isTrue);
      expect(_controlPayloads(ble.writes), isEmpty);

      ble.emitRecordStatus(deviceId);
      await _until(
        () =>
            c.recording &&
            c.realtimeState.active &&
            c.realtimeState.fileId == deviceId,
        reason: 'the device take opens live',
      );
      expect(c.startQueued, isFalse);
      await _feed(c, ble, const [0, 1]);
      ble.emitStatus(2);
      await _until(
        () => c.recordingPaused,
        reason: 'the device pause claim settles',
      );
      expect(c.recording, isFalse);
      expect(c.startQueued, isFalse);
      expect(c.isDeviceButtonTake, isTrue);
      expect(c.canControlActiveTake, isFalse);
      expect(c.activeTakeReadOnly, isTrue);
      expect(c.canPauseRecording, isFalse);
      expect(c.canResumeRecording, isFalse);
      expect(c.canStopRecording, isFalse);
      expect(c.shutdownMayNeedStop, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(c.startQueued, isFalse);
      expect(c.recordingPaused, isTrue);
      final controls = _controlPayloads(ble.writes);
      expect(controls.where((payload) => payload == 1), isEmpty);
    }

    // 只有队列中的开始：结束只取消队列，不写 00。
    {
      final ble = ButtonBle()..probeRecording = false;
      final store = await _identityStore();
      final c = _controller(
        ble,
        store: store,
        device: _device(),
        startQueueTimeout: const Duration(seconds: 6),
      );
      final appId = _newFileId();
      await _startAppTakeLive(c, ble, store, appId);
      ble.emitStatus(0, durationSec: 3);
      await _until(
        () => !c.recording && c.realtimeState.active,
        reason: 'status 0 while the realtime transport is still finalizing',
      );
      ble.writes.clear();
      expect(await c.startRecord(), isTrue, reason: 'the press is queued');
      expect(c.startQueued, isTrue);
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.canControlActiveTake, isFalse);
      expect(c.activeTakeReadOnly, isFalse);
      expect(c.canStopRecording, isTrue);

      await c.stopRecord();
      expect(c.startQueued, isFalse);
      expect(_controlPayloads(ble.writes), isEmpty);
      expect(c.statusMessage, _zhAutoStartCancelled);
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.activeTakeReadOnly, isFalse);
    }
  });

  // ── 消息目录与菜单栏快照 ────────────────────────────────────────────────

  test('拒绝文案在消息目录里：键名、按 key 判等、中英文文本', () {
    final zh = lookupAppLocalizations(const Locale('zh'));
    final en = lookupAppLocalizations(const Locale('en'));

    expect(M.deviceTakeReadOnly.key, 'deviceTakeReadOnly');
    expect(M.takeUnconfirmedReadOnly.key, 'takeUnconfirmedReadOnly');
    // 只共享 key 的新实例与目录常量按 key 判等（构造闭包与参数不参与）。
    final freshDeviceTakeReadOnly = UserMessage(
      key: 'deviceTakeReadOnly',
      build: (l, _) => l.deviceTakeReadOnly,
    );
    final freshTakeUnconfirmedReadOnly = UserMessage(
      key: 'takeUnconfirmedReadOnly',
      build: (l, _) => l.takeUnconfirmedReadOnly,
    );
    expect(freshDeviceTakeReadOnly, M.deviceTakeReadOnly);
    expect(freshTakeUnconfirmedReadOnly, M.takeUnconfirmedReadOnly);
    expect(freshDeviceTakeReadOnly.hashCode, M.deviceTakeReadOnly.hashCode);
    expect(
      freshTakeUnconfirmedReadOnly.hashCode,
      M.takeUnconfirmedReadOnly.hashCode,
    );
    expect(freshDeviceTakeReadOnly == M.takeUnconfirmedReadOnly, isFalse);
    expect(M.deviceTakeReadOnly == M.takeUnconfirmedReadOnly, isFalse);
    expect(M.deviceTakeReadOnly == M.noPausedRecording, isFalse);

    expect(M.deviceTakeReadOnly.text(zh), _zhDeviceTakeReadOnly);
    expect(M.deviceTakeReadOnly.text(en), _enDeviceTakeReadOnly);
    expect(M.takeUnconfirmedReadOnly.text(zh), _zhTakeUnconfirmedReadOnly);
    expect(M.takeUnconfirmedReadOnly.text(en), _enTakeUnconfirmedReadOnly);

    AppL10n.apply(const Locale('en'));
    expect(M.deviceTakeReadOnly.toString(), _enDeviceTakeReadOnly);
    expect(M.takeUnconfirmedReadOnly.toString(), _enTakeUnconfirmedReadOnly);
    AppL10n.apply(const Locale('zh'));
    expect(M.takeUnconfirmedReadOnly.toString(), _zhTakeUnconfirmedReadOnly);
  });

  test('shutdownMayNeedStop 矩阵（带只读 getter）：App take 与暂停 App take 可控为 true，只读 take 为 false，未知 take 与排队保持原语义', () async {
    // (1) App take（录制中 / App 暂停 / 长暂停仅 memo）：可控且退出可能需要结束。
    {
      final ble = ButtonBle()..probeRecording = false;
      final store = await _identityStore();
      final c = _controller(ble, store: store, device: _device());
      final id = _newFileId();
      await _startAppTakeLive(c, ble, store, id);
      await _feed(c, ble, const [0]);
      final token = c.realtimeState.takeToken!;
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.canControlActiveTake, isTrue);
      expect(c.activeTakeReadOnly, isFalse);
      expect(c.shutdownMayNeedStop, isTrue);
      expect(c.canPauseRecording, isTrue);
      expect(c.canStopRecording, isTrue);

      await c.pauseRecord();
      await _until(() => c.recordingPaused, reason: 'App pause');
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.canControlActiveTake, isTrue);
      expect(c.activeTakeReadOnly, isFalse);
      expect(c.shutdownMayNeedStop, isTrue);
      expect(c.canPauseRecording, isFalse);
      expect(c.canResumeRecording, isTrue);
      expect(c.canStopRecording, isTrue);

      c.handleRealtimeStateForTesting(
        RealtimeStreamState(
          active: false,
          fileId: id,
          path: c.realtimeState.path ?? _testRoot.exportPath(id),
          bytesReceived: c.realtimeState.bytesReceived,
          finalizeReason: 'recording_paused',
          takeToken: token,
        ),
      );
      await _until(
        () => c.recordingPaused && c.activeTakeStartedAt == null,
        reason: 'long-pause final leaves the memo as the only holder',
      );
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.canControlActiveTake, isTrue);
      expect(c.activeTakeReadOnly, isFalse);
      expect(c.shutdownMayNeedStop, isTrue);
      expect(c.canPauseRecording, isFalse);
      expect(c.canResumeRecording, isTrue);
      expect(c.canStopRecording, isTrue);
    }

    // (2) 探测超时的 App 开始：没有 _AppTake，只有正 token，仍然可控。
    {
      final ble = _ProbeSilentBle();
      final c = _controller(ble);
      expect(await c.startRecord(), isTrue, reason: 'probe-timeout App start');
      expect(c.recording, isTrue);
      expect(c.activeTakeStartedAt, isNull);
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.canControlActiveTake, isTrue);
      expect(c.activeTakeReadOnly, isFalse);
      expect(c.shutdownMayNeedStop, isTrue);
      expect(c.canPauseRecording, isTrue);
      expect(c.canStopRecording, isTrue);
      ble.writes.clear();
      await c.stopRecord();
      expect(_controlPayloads(ble.writes), [0]);
    }

    // (3) 设备按键 1A06 take（录制中）：只读且退出不停止。
    {
      final ble = ButtonBle();
      final c = _controller(ble);
      final id = _newFileId();
      ble.emitRecordStatus(id);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == id,
      );
      expect(c.isDeviceButtonTake, isTrue);
      expect(c.canControlActiveTake, isFalse);
      expect(c.activeTakeReadOnly, isTrue);
      expect(c.shutdownMayNeedStop, isFalse);
      expect(c.canPauseRecording, isFalse);
      expect(c.canResumeRecording, isFalse);
      expect(c.canStopRecording, isFalse);
    }

    // (4) 设备按键暂停（status 2 确认）：只读且退出不停止。
    {
      final ble = ButtonBle();
      final id = _newFileId();
      final c = _controller(ble)
        ..pauseClaimSettle = const Duration(milliseconds: 80);
      ble.emitRecordStatus(id);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == id,
      );
      await _feed(c, ble, const [0]);
      ble.emitStatus(2);
      await _until(() => c.recordingPaused);
      expect(c.isDeviceButtonTake, isTrue);
      expect(c.canControlActiveTake, isFalse);
      expect(c.activeTakeReadOnly, isTrue);
      expect(c.shutdownMayNeedStop, isFalse);
      expect(c.canPauseRecording, isFalse);
      expect(c.canResumeRecording, isFalse);
      expect(c.canStopRecording, isFalse);
      ble.emitStatus(0);
      await _until(() => !c.recordingPaused);
    }

    // (5) 非暂停的未完成 final 让 App take 失去 token：只读，退出不停止。
    {
      final ble = ButtonBle()..probeRecording = false;
      final store = await _identityStore();
      final c = _controller(ble, store: store, device: _device());
      final id = _newFileId();
      await _startAppTakeLive(c, ble, store, id);
      await _feed(c, ble, const [0]);
      final token = c.realtimeState.takeToken!;
      c.handleRealtimeStateForTesting(
        RealtimeStreamState(
          active: false,
          fileId: id,
          path: c.realtimeState.path ?? _testRoot.exportPath(id),
          bytesReceived: c.realtimeState.bytesReceived,
          finalizeReason: 'rejected',
          takeToken: token,
        ),
      );
      await _until(() => c.realtimeState.finalizeReason == 'rejected');
      expect(c.recording, isTrue);
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.canControlActiveTake, isFalse);
      expect(c.activeTakeReadOnly, isTrue);
      expect(c.shutdownMayNeedStop, isFalse);
      expect(c.canPauseRecording, isFalse);
      expect(c.canStopRecording, isFalse);
    }

    // (6) 未知 take（在线）：不是活跃 take，恢复用的结束仍可用，退出仍可能
    // 需要在设备上结束。
    {
      final ble = ButtonBle()..probeRecording = false;
      final store = await _identityStore();
      final c = _controller(ble, store: store, device: _device());
      final id = _newFileId();
      await _startAppTakeLive(c, ble, store, id);
      await _dropAndSettleStop(c, ble, reason: 'passive drop');
      ble.emitConnection(true);
      await _until(() => c.connected);
      expect(c.deviceTakeMayBeOpen, isTrue);
      expect(c.recording, isFalse);
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.canControlActiveTake, isFalse);
      expect(c.activeTakeReadOnly, isFalse);
      expect(c.shutdownMayNeedStop, isTrue);
      expect(c.canPauseRecording, isFalse);
      expect(c.canResumeRecording, isFalse);
      expect(c.canStopRecording, isTrue);
      ble.writes.clear();
      await c.stopRecord();
      expect(_controlPayloads(ble.writes), [0]);
      ble.emitStatus(0, durationSec: 3);
      await _until(
        () => !c.deviceTakeMayBeOpen,
        reason: 'stop proof clears the latch',
      );
      expect(c.shutdownMayNeedStop, isFalse);
    }

    // (7) 只有排队中的开始：没有 take，退出不需要结束，结束只取消排队。
    {
      final ble = ButtonBle()..probeRecording = false;
      final store = await _identityStore();
      final c = _controller(
        ble,
        store: store,
        device: _device(),
        startQueueTimeout: const Duration(seconds: 6),
      );
      final id = _newFileId();
      await _startAppTakeLive(c, ble, store, id);
      ble.emitStatus(0, durationSec: 3);
      await _until(() => !c.recording && c.realtimeState.active);
      ble.writes.clear();
      expect(await c.startRecord(), isTrue);
      expect(c.startQueued, isTrue);
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.canControlActiveTake, isFalse);
      expect(c.activeTakeReadOnly, isFalse);
      expect(c.shutdownMayNeedStop, isFalse);
      expect(c.canPauseRecording, isFalse);
      expect(c.canResumeRecording, isFalse);
      expect(c.canStopRecording, isTrue);
      await c.stopRecord();
      expect(c.startQueued, isFalse);
      expect(_controlPayloads(ble.writes), isEmpty);
      expect(c.statusMessage, _zhAutoStartCancelled);
    }
  });

  test('菜单栏快照：设备按键 take 的状态与禁用、暂停只读的专属与共享文案、25 键 JSON 不含新字段', () async {
    // 真实设备按键 take（录制中）。
    {
      final ble = ButtonBle();
      final c = _controller(ble);
      final id = _newFileId();
      ble.emitRecordStatus(id);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == id,
      );
      final snap = MenuBarSnapshot.fromController(c);
      expect(snap.stateLabel, '录音中');
      expect(snap.status, _zhStatusDeviceButtonTake);
      expect(snap.canPause, isFalse);
      expect(snap.canResume, isFalse);
      expect(snap.canStop, isFalse);
      expect(snap.canDisconnect, isFalse);
      expect(snap.canStart, isFalse);
      final json = snap.toJson();
      expect(json.keys, hasLength(25));
      expect(json.containsKey('takeReadOnly'), isFalse);
      expect(json.containsKey('deviceButtonTake'), isFalse);
      expect(json['status'], _zhStatusDeviceButtonTake);
      expect(json['canPause'], isFalse);
      expect(json['canResume'], isFalse);
      expect(json['canStop'], isFalse);
    }

    // 只读的暂停 take：设备按键暂停用专属文案；非设备的只读暂停保留共享文案。
    {
      final c = _PausedAuthorityController()
        ..pausedTake = true
        ..controllable = false
        ..deviceTake = true;
      addTearDown(c.dispose);
      expect(c.recording, isFalse);
      expect(c.recordingPaused, isTrue);
      expect(c.isDeviceButtonTake, isTrue);
      expect(c.canControlActiveTake, isFalse);
      expect(c.activeTakeReadOnly, isTrue);
      var snap = MenuBarSnapshot.fromController(c);
      expect(snap.stateLabel, '已暂停');
      expect(snap.status, _zhStatusDeviceButtonTakePaused);
      expect(snap.canPause, isFalse);
      expect(snap.canResume, isFalse);
      expect(snap.canStop, isFalse);
      expect(snap.canStart, isFalse);
      expect(snap.toJson().keys, hasLength(25));
      expect(snap.toJson()['status'], _zhStatusDeviceButtonTakePaused);

      c.deviceTake = false;
      snap = MenuBarSnapshot.fromController(c);
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.canControlActiveTake, isFalse);
      expect(c.activeTakeReadOnly, isTrue);
      expect(snap.stateLabel, '已暂停');
      expect(snap.status, _zhStatusPausedKept);
      expect(snap.canPause, isFalse);
      expect(snap.canResume, isFalse);
      expect(snap.canStop, isFalse);
      expect(snap.toJson()['status'], _zhStatusPausedKept);

      // 可控的暂停 App take：同一共享文案，继续与结束可用。
      c
        ..controllable = true
        ..deviceTake = false;
      snap = MenuBarSnapshot.fromController(c);
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.canControlActiveTake, isTrue);
      expect(c.activeTakeReadOnly, isFalse);
      expect(snap.status, _zhStatusPausedKept);
      expect(snap.canResume, isTrue);
      expect(snap.canStop, isTrue);
    }
  });
}

// ── 装配与等待 ────────────────────────────────────────────────────────────

ScannedDevice _device() => ScannedDevice(
  id: 'A',
  name: 'soundcore Work',
  rssi: -40,
  productCode: 'D3200',
  isD3200: true,
);

RecorderController _controller(
  BleService ble, {
  TakeIdentityStore? store,
  Duration startQueueTimeout = const Duration(seconds: 6),
  ScannedDevice? device,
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
    startQueueTimeout: startQueueTimeout,
  );
  controller
    // 只影响“暂停/断连后补拉离线文件”，不影响当前 take 的实时流。
    ..autoRealtime = false
    ..encryptReady = true
    ..connected = true
    ..phase = AppPhase.ready;
  if (device != null) {
    controller
      ..activeDevice = device
      ..lastKnownDevice = device;
  }
  addTearDown(controller.dispose);
  return controller;
}

/// 重启后的进程：未连接、未握手，只有已加载的 journal 与目标设备。
RecorderController _freshController(
  BleService ble, {
  required TakeIdentityStore store,
  required ScannedDevice device,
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
    ..autoRealtime = false
    ..activeDevice = device
    ..lastKnownDevice = device;
  addTearDown(controller.dispose);
  return controller;
}

/// 设备从不回答开始探测（`device_info`）的链路。
class _ProbeSilentBle extends ButtonBle {
  @override
  Future<void> writeCommand(List<int> frame) async {
    if (isCommand(frame, RxCmd.deviceInfoType, RxCmd.deviceInfoId)) {
      if (!connectedFlag) throw StateError('未连接');
      writes.add(List<int>.from(frame));
      return;
    }
    return super.writeCommand(frame);
  }
}

/// 一条能回答加密握手（真实 secp256r1，形状与生产一致）的链路。
///
/// [answerEcdh] 为 false 时握手写立即失败，让实时开流停在握手前而不等超时；
/// [holdLiveStarts] 挡住实时的 `1A/07` 写入（只挡 realtimeFlag=1 的帧）。
/// [holdEcdh] 挡住握手写并在 [heldHandshakes] 里记录挂起的握手，直到
/// [releaseEcdh]；[failNextLiveStart] 让下一个实时 `1A/07` 写入抛错一次
/// （计入 [failedLiveStarts]，也出现在 [liveStarts] 里），之后的照常写入。
class _EcdhBle extends ButtonBle {
  final DeviceCrypto _ecdhDevice = DeviceCrypto()..ensureKeyPair();
  bool answerEcdh = true;
  Completer<void>? _liveStartGate;
  int heldLiveStarts = 0;
  Completer<void>? _ecdhGate;
  int heldHandshakes = 0;
  bool failNextLiveStart = false;
  int failedLiveStarts = 0;

  void holdLiveStarts() {
    _liveStartGate = Completer<void>();
  }

  void releaseLiveStarts() {
    final gate = _liveStartGate;
    _liveStartGate = null;
    gate?.complete();
  }

  void holdEcdh() {
    _ecdhGate = Completer<void>();
  }

  void releaseEcdh() {
    final gate = _ecdhGate;
    _ecdhGate = null;
    gate?.complete();
  }

  static bool _isRealtimeStart(List<int> frame) =>
      isCommand(frame, RxCmd.transportType, RxCmd.fileHeadId) &&
      frame.length >= 18 &&
      (frame[17] & 0xFF) == 1;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (frame.length >= 7 &&
        frame[5] == RxCmd.encryptType &&
        frame[6] == RxCmd.encryptHandshakeId) {
      if (!connectedFlag) throw StateError('未连接');
      if (packetController.isClosed) return;
      final ecdhGate = _ecdhGate;
      if (ecdhGate != null) {
        heldHandshakes++;
        await ecdhGate.future;
        if (packetController.isClosed) return;
      }
      writes.add(List<int>.from(frame));
      if (!answerEcdh) throw StateError('no ECDH in tests');
      final appPub = Uint8List.fromList(frame.sublist(9, 74));
      final shared = _ecdhDevice.computeEcdhShared(appPub);
      if (shared == null) throw StateError('bad App ECDH public key');
      final raw = Uint8List(106);
      raw.setRange(9, 74, _ecdhDevice.ensureKeyPair());
      raw.setRange(74, 106, shared);
      scheduleMicrotask(() {
        if (packetController.isClosed) return;
        packetController.add(
          DecodedPacket(
            raw: raw,
            statusByte: 1,
            cmdType: RxCmd.encryptType,
            cmdId: RxCmd.encryptHandshakeId,
            payload: Uint8List(0),
          ),
        );
      });
      return;
    }
    if (_isRealtimeStart(frame)) {
      final gate = _liveStartGate;
      if (gate != null) {
        heldLiveStarts++;
        await gate.future;
        if (packetController.isClosed) return;
        return super.writeCommand(frame);
      }
      if (failNextLiveStart) {
        failNextLiveStart = false;
        failedLiveStarts++;
        writes.add(List<int>.from(frame));
        throw StateError('injected realtime start failure');
      }
    }
    return super.writeCommand(frame);
  }
}

/// 生产 `connect()` 用的链路：应答加密握手、开始探测、清单与删除 ACK。
class _ConnectBle extends FakeBleServiceBase {
  _ConnectBle() : super(connectedFlag: false);

  final DeviceCrypto _ecdhDevice = DeviceCrypto()..ensureKeyPair();
  final List<List<int>> writes = <List<int>>[];

  /// `null` 表示从不回答 `device_info`。
  bool? deviceInfoRecording = false;
  Map<int, int> listEntries = <int, int>{};
  int? listCurrentFileId;
  int? listCurrentDuration;
  int _rxSeq = 0;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {
    connectedFlag = true;
    connectionController.add(true);
  }

  @override
  Future<void> disconnect() async {
    connectedFlag = false;
    connectionController.add(false);
  }

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (packetController.isClosed) return;
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    if (frame.length >= 7 &&
        frame[5] == RxCmd.encryptType &&
        frame[6] == RxCmd.encryptHandshakeId) {
      final appPub = Uint8List.fromList(frame.sublist(9, 74));
      final shared = _ecdhDevice.computeEcdhShared(appPub);
      if (shared == null) throw StateError('bad App ECDH public key');
      final raw = Uint8List(106);
      raw.setRange(9, 74, _ecdhDevice.ensureKeyPair());
      raw.setRange(74, 106, shared);
      scheduleMicrotask(() {
        if (packetController.isClosed) return;
        packetController.add(
          DecodedPacket(
            raw: raw,
            statusByte: 1,
            cmdType: RxCmd.encryptType,
            cmdId: RxCmd.encryptHandshakeId,
            payload: Uint8List(0),
          ),
        );
      });
      return;
    }
    if (isCommand(frame, RxCmd.deviceInfoType, RxCmd.deviceInfoId)) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        scheduleMicrotask(() {
          if (packetController.isClosed) return;
          emitDeviceInfo(recording: recording);
        });
      }
      return;
    }
    if (isCommand(frame, RxCmd.transportTypeAlt, RxCmd.fileListId)) {
      Timer.run(() {
        if (packetController.isClosed) return;
        _emitListPage();
      });
      return;
    }
    if (isCommand(frame, RxCmd.transportType, RxCmd.deleteId)) {
      Timer.run(() {
        if (packetController.isClosed) return;
        emitDeleteAck();
      });
    }
  }

  /// 66 B 的 `device_info`（`raw[59]` 是录音位），带新的接收序号。
  void emitDeviceInfo({required bool recording}) {
    if (packetController.isClosed) return;
    final raw = Uint8List(66);
    raw[9] = 0; // connectStatus
    raw[10] = 8; // battery raw
    raw[11] = 1; // charging
    raw[59] = recording ? 1 : 0;
    packetController.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: RxCmd.deviceInfoType,
        cmdId: RxCmd.deviceInfoId,
        payload: Uint8List(0),
        rxSeq: ++_rxSeq,
      ),
    );
  }

  /// 1A06：带文件编号的录音状态。
  void emitRecordStatus(int fileId) {
    if (packetController.isClosed) return;
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: RxCmd.transportType,
        cmdId: RxCmd.recordStatusId,
        payload: u32Le(fileId),
      ),
    );
  }

  /// `0x18/0x82`：0=结束（可带时长）、1=开始/继续、2=暂停。
  void emitStatus(int status, {int? durationSec}) {
    if (packetController.isClosed) return;
    final payload = durationSec == null
        ? <int>[status]
        : <int>[status, 0x01, ...u32Le(durationSec), 0, 0, 0];
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: RxCmd.audioType,
        cmdId: RxCmd.audioControlId,
        payload: Uint8List.fromList(payload),
      ),
    );
  }

  void emitDeleteAck() {
    if (packetController.isClosed) return;
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: RxCmd.transportType,
        cmdId: RxCmd.deleteId,
        payload: Uint8List(0),
      ),
    );
  }

  /// 完整的 1B/0E 清单页：每条 12 B，尾部是当前传输文件与时长。
  void _emitListPage() {
    final entries = Map<int, int>.from(listEntries);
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
    data.setUint32(offset, listCurrentFileId ?? 0, Endian.little);
    data.setUint32(offset + 4, listCurrentDuration ?? 0, Endian.little);
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: RxCmd.transportTypeAlt,
        cmdId: RxCmd.fileListId,
        payload: data.buffer.asUint8List(),
      ),
    );
  }
}

/// 只用于快照：拒绝所有权的 fake 控制器。它与生产同一条公式
/// `(recording || recordingPaused) && !canControlActiveTake` 得出只读，
/// 再由 [DeviceTakeAuthority] 的 `deviceTake` 区分文案。
class _PausedAuthorityController extends RecorderController
    with DeviceTakeAuthority {
  _PausedAuthorityController() : super(loadPersistedState: false) {
    connected = true;
    phase = AppPhase.ready;
  }

  @override
  Duration? get activeTakeElapsed => null;
}

/// 通过 App 开始一笔 take 并等它实时开流、journal 记下 live 行；返回正 token。
Future<int> _startAppTakeLive(
  RecorderController c,
  ButtonBle ble,
  TakeIdentityStore store,
  int fileId,
) async {
  ble.probeRecording = false;
  expect(await c.startRecord(), isTrue, reason: 'App start');
  await _until(() => c.recording, reason: 'App take recording');
  ble.emitRecordStatus(fileId);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    reason: 'the App take is live for $fileId',
  );
  final token = c.realtimeState.takeToken;
  expect(token, isNotNull);
  expect(token!, greaterThan(0), reason: 'an App take has a positive token');
  await _until(
    () =>
        store.identityForToken(token)?.phase == TakePhase.live &&
        store.identityForToken(token)?.fileId == fileId,
    reason: 'the live App take is journaled',
  );
  return token;
}

int _deviceInfoSeq = 0;

/// 发一帧完整的 66 B `device_info`（`raw[59]` 是录音位），带新的接收序号，
/// 使其在重连之后被视为当前链路的答案而不是旧链路残留。
void _emitDeviceInfo(FakeBleServiceBase ble, {required bool recording}) {
  final raw = Uint8List(66);
  raw[9] = 0; // connectStatus
  raw[10] = 8; // battery raw
  raw[11] = 1; // charging
  raw[59] = recording ? 1 : 0;
  ble.packetController.add(
    DecodedPacket(
      raw: raw,
      statusByte: 1,
      cmdType: RxCmd.deviceInfoType,
      cmdId: RxCmd.deviceInfoId,
      payload: Uint8List(0),
      rxSeq: ++_deviceInfoSeq,
    ),
  );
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

int _idCounter = 0;

/// 私有的 take-identity journal（生产环境由容器内 Support 目录持有）。
Future<TakeIdentityStore> _identityStore() async {
  final dir = await Directory.systemTemp.createTemp('anker_t4a_identity_');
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

/// 远大于“现在”的 fileId，避开 RTC 时间门。
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 6000 + _idCounter++;
}

/// 在进程一里开始并实时写入一笔 App take，然后不结束就退出（模拟崩溃），
/// 返回这笔 take 的正 token 与 journal 文件。
Future<({int token, File journal})> _seedCrashedAppTake({
  required int fileId,
  required ScannedDevice device,
  List<int> sequences = const [0],
}) async {
  final dir = await Directory.systemTemp.createTemp('anker_t4a_crash_');
  addTearDown(() async {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });
  final journal = File(p.join(dir.path, 'take_identity.json'));
  final store1 = TakeIdentityStore(debugFile: journal);
  await store1.load();
  final ble1 = ButtonBle()..probeRecording = false;
  final c1 = _controller(ble1, store: store1, device: device);
  final token = await _startAppTakeLive(c1, ble1, store1, fileId);
  if (sequences.isNotEmpty) await _feed(c1, ble1, sequences);
  await store1.flush();
  c1.dispose();
  await store1.close();
  return (token: token, journal: journal);
}

/// 长暂停后只由 memo 持有、又经 1A06 的恢复计划为 [fileId] 证明的 App take。
///
/// 返回时录音中且可控，实时流按原 token 打开 [fileId]，设备总线上最后的状态
/// 是 1（prevWire == 1）。
Future<
  ({_EcdhBle ble, RecorderController c, TakeIdentityStore store, int token})
>
_memoHeldProvenTake(int fileId) =>
    _memoHeldProvenTakeOn(fileId, _EcdhBle()..probeRecording = false);

/// 与 [_memoHeldProvenTake] 相同，但使用调用方准备好的 [ble]。
Future<
  ({_EcdhBle ble, RecorderController c, TakeIdentityStore store, int token})
>
_memoHeldProvenTakeOn(int fileId, _EcdhBle ble) async {
  final store = await _identityStore();
  final c = _controller(ble, store: store, device: _device())
    ..pauseClaimSettle = const Duration(milliseconds: 80);
  final token = await _startAppTakeLive(c, ble, store, fileId);
  await _feed(c, ble, const [0]);

  await c.pauseRecord();
  await _until(() => c.recordingPaused, reason: 'App pause');
  // 真实的 2 s 空闲收尾：实时流结束，take 只留在 memo 里。
  await _until(
    () =>
        !c.realtimeState.active &&
        c.realtimeState.finalizeReason == 'recording_paused' &&
        c.recordingPaused &&
        c.activeTakeStartedAt == null,
    timeout: const Duration(seconds: 6),
    reason: 'the long-pause final leaves the memo as the only holder',
  );

  // 设备按键让同一笔 take 继续录制：memo 仍是唯一持有者，尚未证明。
  ble.emitStatus(1);
  await _until(
    () => c.recording && c.phase == AppPhase.ready,
    reason: 'the device resumes the held take',
  );
  expect(c.canControlActiveTake, isFalse, reason: 'unproven memo holder');

  // 1A06 命名这笔 take 的文件：恢复计划为 memo 记录证明。
  ble.emitRecordStatus(fileId);
  await _until(
    () =>
        c.canPauseRecording &&
        c.realtimeState.active &&
        c.realtimeState.fileId == fileId,
    reason: 'the resume plan proves the memo take for $fileId',
  );
  expect(c.realtimeState.takeToken, token);
  expect(c.isDeviceButtonTake, isFalse);
  expect(c.canControlActiveTake, isTrue);
  return (ble: ble, c: c, store: store, token: token);
}

/// App 暂停持有的已证明 take，等实时流以 recording_paused 收尾；返回暂停前
/// 实时流写下的规范导出路径（`<exports>/<fileId>.opus`）。
Future<String> _pauseHeldTake(RecorderController c, int fileId) async {
  final path = c.realtimeState.path;
  expect(path, isNotNull, reason: 'the held take has a live export path');
  expect(p.basename(path!), '$fileId.opus');
  await c.pauseRecord();
  await _until(
    () =>
        c.recordingPaused &&
        !c.realtimeState.active &&
        c.realtimeState.finalizeReason == 'recording_paused',
    timeout: const Duration(seconds: 6),
    reason: 'the App pause finalizes the held take stream',
  );
  return path;
}

/// 设备按键 take 行（负 token）。
List<TakeIdentity> _deviceTakesFor(TakeIdentityStore store, int fileId) => store
    .takes
    .where(
      (take) =>
          take.owner == TakeOwner.device &&
          take.token < 0 &&
          take.fileId == fileId,
    )
    .toList();

/// 指定 [fileId] 的实时 `1A/07` 写入次数。
int _liveStartsFor(ButtonBle ble, int fileId) =>
    ble.liveStarts.where((frame) => startFileId(frame) == fileId).length;

/// 从 [liveStartMark] 之后追加的实时 `1A/07` 里，指定 [fileId] 的条数。
int _liveStartsSince(ButtonBle ble, int liveStartMark, int fileId) => ble
    .liveStarts
    .skip(liveStartMark)
    .where((frame) => startFileId(frame) == fileId)
    .length;

/// `exports/.quarantine` 里命名 [fileId] 的条目（`<id>.quarantined-...`）。
List<File> _quarantinedFilesFor(int fileId) {
  final dir = Directory(p.join(_testRoot.exportsDir.path, '.quarantine'));
  if (!dir.existsSync()) return const <File>[];
  return dir
      .listSync()
      .whereType<File>()
      .where((file) => p.basename(file.path).startsWith('$fileId.quarantined-'))
      .toList();
}

/// 设备按键新 take 接管持有 take 之后的共同断言：[fileId] 已是只读的设备按键
/// take，App 不能暂停或结束它，也不写任何 `0x18/0x82` 控制帧。
Future<void> _expectDeviceTakeReplacedHeld(
  RecorderController c,
  ButtonBle ble,
  int fileId,
) async {
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    reason: 'the new take $fileId goes live',
  );
  // 先试暂停与结束：只读的设备按键 take 必须拒绝，且不写任何控制帧。
  ble.writes.clear();
  await c.pauseRecord();
  final pauseError = c.errorMessage;
  await c.stopRecord();
  final stopError = c.errorMessage;
  expect(
    _controlPayloads(ble.writes),
    isEmpty,
    reason: 'no 0x18/0x82 frame may reach a device take',
  );
  expect(pauseError, _zhDeviceTakeReadOnly);
  expect(stopError, _zhDeviceTakeReadOnly);

  expect(c.recording, isTrue);
  expect(c.recordingPaused, isFalse);
  expect(c.canControlActiveTake, isFalse);
  expect(c.isDeviceButtonTake, isTrue);
  expect(c.activeTakeReadOnly, isTrue);
  expect(c.canPauseRecording, isFalse);
  expect(c.canResumeRecording, isFalse);
  expect(c.canStopRecording, isFalse);
  expect(c.shutdownMayNeedStop, isFalse);
  expect(c.realtimeState.takeToken, isNotNull);
  expect(c.realtimeState.takeToken!, lessThan(0));

  final snap = MenuBarSnapshot.fromController(c);
  expect(snap.stateLabel, '录音中');
  expect(snap.takeReadOnly, isTrue);
  expect(snap.deviceButtonTake, isTrue);
  expect(snap.status, _zhStatusDeviceButtonTake);
  expect(snap.canPause, isFalse);
  expect(snap.canResume, isFalse);
  expect(snap.canStop, isFalse);
}

/// 断连后等被丢弃的实时会话在断链期间送出 stop final，再允许重连。
///
/// 生产里重连要经过扫描，收尾总在断链期间完成；测试若立刻重连，收尾的
/// final 可能落到重连之后，把 App take 当成没有 1A0A 的结束而丢掉 token。
Future<void> _dropAndSettleStop(
  RecorderController c,
  FakeBleServiceBase ble, {
  required String reason,
}) async {
  ble.emitConnection(false);
  await _until(() => !c.connected, reason: reason);
  await _until(
    () => !c.realtimeState.active && c.realtimeState.finalizeReason == 'stop',
    reason: 'the dropped stream finalizes while still disconnected',
  );
}

/// `0x18/0x82` 控制帧（01 开始/继续、02 暂停、00 结束）。
List<List<int>> _controlFrames(List<List<int>> writes) => writes
    .where((f) => isCommand(f, RxCmd.audioType, RxCmd.audioControlId))
    .toList();

/// 每个 `0x18/0x82` 帧的载荷首字节（`frame[9]`）。
List<int> _controlPayloads(List<List<int>> writes) =>
    _controlFrames(writes).map((f) => f.length > 9 ? f[9] & 0xFF : -1).toList();
