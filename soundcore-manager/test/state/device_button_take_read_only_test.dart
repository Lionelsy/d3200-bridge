// 设备按键发起的录音在 App 内只读 —— 只通过现有公开 API 断言行为。
//
// 真实 RecorderController + RealtimeBleStream + 身份 journal，只有 BLE 链路
// 被 fake（ButtonBle）。覆盖：
//   - 设备按键 take（1A06 与无 fileId 的 status 1）：整个录音期间暂停、继续、
//     结束都不向设备写 0x18/0x82，状态与菜单栏文案是设备按键发起；
//   - 设备按键暂停（status 2 确认）：暂停命令回「当前没有录音」，继续、结束被
//     拒绝；status 0 结束 take；
//   - App take 断连重连后未被证明前只读（可停与退出停止都关闭），1A06 恢复
//     证明后恢复控制，再次断连又只读（无 fileId 的 status 1 接管时一样）；
//   - 未请求的 1A/0E 清单页让旧 App token 退役、非暂停的未完成 final 让 App
//     take 失去 token、长暂停后仅由 memo 持有的 take：录音仍在中但只读为
//     「待确认」；
//   - 排队中的开始被设备按键 take 取代后不写 01，设备 take 的结束被拒绝；
//   - 拒绝文案是目录消息，能随语言重译并用 clearError 清除；
//   - shutdownMayNeedStop 在只读 take 上为 false，在 App take 与未知 take 上
//     保持 true，排队与探测超时的 App 开始保持可控。
//
// 新 getter（isDeviceButtonTake / canControlActiveTake / activeTakeReadOnly）
// 的断言在 device_take_authority_test.dart；本文件只依赖今天的公开 API。

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/button_ble.dart';

/// 一个解码后的 Opus 切片固定 160 B。
const int _frameBytes = 160;

const String _deviceTakeReadOnlyZh = '本次录音由设备按键发起，请在录音豆上操作';
const String _deviceTakeReadOnlyEn =
    'This recording was started with the device button. Control it on the '
    'recorder.';
const String _takeUnconfirmedReadOnlyZh = '录音状态待确认，请在录音豆上操作';
const String _statusDeviceButtonTake = '设备按键发起，请在录音豆上按键结束';
const String _statusDeviceButtonTakePaused = '设备按键发起，请在录音豆上继续或结束';
const String _statusTakeUnconfirmed = '录音状态待确认，请在录音豆上按键结束';

late AppTestRoot _testRoot;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory settingsDir;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_t4_');
    // 守卫守卫：PcmTap 只在 FLUTTER_TEST 下跳过 17890。
    expect(
      Platform.environment['FLUTTER_TEST'],
      'true',
      reason: 'refusing to run without the 17890 bind guard',
    );
    settingsDir = await Directory.systemTemp.createTemp('anker_t4_settings_');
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

  // ── 设备按键 take：录制中 ──────────────────────────────────────────────

  test('设备按键 1A06 take 全程只读：暂停、继续、结束被拒绝且不写控制帧，status 0 结束 take', () async {
    final ble = ButtonBle();
    final c = _controller(ble);
    final id = _newFileId();

    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'device-take realtime stream for $id',
    );
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);

    final snap = MenuBarSnapshot.fromController(c);
    expect(snap.stateLabel, '录音中');
    expect(snap.status, _statusDeviceButtonTake);
    expect(snap.canPause, isFalse);
    expect(snap.canResume, isFalse);
    expect(snap.canStop, isFalse);
    expect(c.canPauseRecording, isFalse);
    expect(c.canResumeRecording, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(c.shutdownMayNeedStop, isFalse);

    ble.writes.clear();
    await c.pauseRecord();
    expect(c.errorMessage, _deviceTakeReadOnlyZh);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);

    await c.resumeRecord();
    expect(c.statusMessage, '当前没有暂停的录音');
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recording, isTrue);

    await c.stopRecord();
    expect(c.errorMessage, _deviceTakeReadOnlyZh);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recording, isTrue);

    await Future<void>.delayed(const Duration(seconds: 3));
    expect(c.recording, isTrue, reason: '被拒绝的结束不得启动 2 s 停止兜底');
    expect(c.recordingPaused, isFalse);
    expect(_controlPayloads(ble.writes), isEmpty);

    ble.emitStatus(0, durationSec: 30);
    await _until(() => !c.recording, reason: 'status 0 ends the device take');
    expect(c.recordingPaused, isFalse);
    final after = MenuBarSnapshot.fromController(c);
    expect(after.stateLabel, '已连接');
    expect(after.status, isNull);
    expect(after.canStop, isFalse);
  });

  test('设备按键 status 1（无 fileId）take 全程只读，status 0 结束 take', () async {
    final ble = ButtonBle();
    final c = _controller(ble);

    ble.emitStatus(1);
    await _until(() => c.recording, reason: 'status 1 opens a device take');
    expect(c.recordingPaused, isFalse);

    final snap = MenuBarSnapshot.fromController(c);
    expect(snap.stateLabel, '录音中');
    expect(snap.status, _statusDeviceButtonTake);
    expect(snap.canPause, isFalse);
    expect(snap.canResume, isFalse);
    expect(snap.canStop, isFalse);
    expect(c.canPauseRecording, isFalse);
    expect(c.canResumeRecording, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(c.shutdownMayNeedStop, isFalse);

    ble.writes.clear();
    await c.pauseRecord();
    expect(c.errorMessage, _deviceTakeReadOnlyZh);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recording, isTrue);

    await c.resumeRecord();
    expect(c.statusMessage, '当前没有暂停的录音');
    expect(_controlPayloads(ble.writes), isEmpty);

    await c.stopRecord();
    expect(c.errorMessage, _deviceTakeReadOnlyZh);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recording, isTrue);

    await Future<void>.delayed(const Duration(seconds: 3));
    expect(c.recording, isTrue, reason: '被拒绝的结束不得启动 2 s 停止兜底');
    expect(c.recordingPaused, isFalse);
    expect(_controlPayloads(ble.writes), isEmpty);

    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'status 0 ends the device take');
    expect(c.recordingPaused, isFalse);
    final after = MenuBarSnapshot.fromController(c);
    expect(after.stateLabel, '已连接');
    expect(after.canStop, isFalse);
  });

  // ── 设备按键 take：暂停中（status 2 确认） ─────────────────────────────

  test('设备按键暂停（status 2 确认）后只读：继续与结束被拒绝，暂停命令回当前没有录音', () async {
    final ble = ButtonBle();
    final id = _newFileId();
    ble.stageList(fileId: id, frames: 3, duration: 60);
    final store = await _identityStore();
    final c = _controller(ble, store: store)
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

    final snap = MenuBarSnapshot.fromController(c);
    expect(snap.stateLabel, '已暂停');
    expect(snap.status, _statusDeviceButtonTakePaused);
    expect(snap.canPause, isFalse);
    expect(snap.canResume, isFalse);
    expect(snap.canStop, isFalse);
    expect(c.canPauseRecording, isFalse);
    expect(c.canResumeRecording, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(c.shutdownMayNeedStop, isFalse);

    ble.writes.clear();
    await c.resumeRecord();
    expect(c.errorMessage, _deviceTakeReadOnlyZh);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recordingPaused, isTrue);

    await c.stopRecord();
    expect(c.errorMessage, _deviceTakeReadOnlyZh);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recordingPaused, isTrue);

    await c.pauseRecord();
    expect(c.statusMessage, '当前没有录音');
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recordingPaused, isTrue);

    await Future<void>.delayed(const Duration(seconds: 3));
    expect(c.recordingPaused, isTrue);
    expect(c.recording, isFalse);
    expect(_controlPayloads(ble.writes), isEmpty);

    ble.emitStatus(0);
    await _until(
      () => !c.recordingPaused,
      reason: 'status 0 ends the paused device take',
    );
    expect(c.recording, isFalse);
    expect(MenuBarSnapshot.fromController(c).stateLabel, '已连接');
  });

  // ── App take：断连重连后的未证明状态 ───────────────────────────────────

  test('App take 断连重连未被证明前只读：可停与退出停止关闭，1A06 证明后恢复，再次断连又只读', () async {
    final ble = _ReconnectBle();
    final store = await _identityStore();
    final c = _controller(ble, store: store);
    final id = _newFileId();

    await _startAppTakeLive(c, ble, store, id);
    // 先喂一片让 take 非空：空 take 的 resume 会退化成带 quarantine 的
    // fresh，断链收尾的 0 字节 final 因而携带旧 token，会在重连之后把
    // App take 当作没有 1A0A 的结束丢掉。
    await _feed(c, ble, const [0]);

    // 第一次断连：设备侧的 take 边界未知，直到被证明。
    await _dropAndSettleStop(c, ble, reason: 'passive drop');
    expect(c.recording, isFalse);
    expect(c.recordingPaused, isFalse);
    expect(c.deviceTakeMayBeOpen, isTrue);

    ble.emitConnection(true);
    await _until(() => c.connected, reason: 'reconnect');
    // 未知 take：恢复用结束仍可用，退出仍认为可能需要在设备上结束。
    var snap = MenuBarSnapshot.fromController(c);
    expect(snap.stateLabel, '录音状态待确认');
    expect(snap.status, isNull);
    expect(snap.canPause, isFalse);
    expect(snap.canResume, isFalse);
    expect(snap.canStop, isTrue);
    expect(c.canStopRecording, isTrue);
    expect(c.canPauseRecording, isFalse);
    expect(c.canResumeRecording, isFalse);
    expect(c.shutdownMayNeedStop, isTrue);

    // device_info recording=true：设备又在录音，但这条链路还没证明过这笔 take。
    _emitDeviceInfo(ble, recording: true);
    await _until(() => c.recording, reason: 'device_info recording=true');
    expect(c.recordingPaused, isFalse);
    expect(c.canPauseRecording, isFalse);
    expect(c.canResumeRecording, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(c.shutdownMayNeedStop, isFalse);
    snap = MenuBarSnapshot.fromController(c);
    expect(snap.stateLabel, '录音中');
    expect(snap.status, _statusTakeUnconfirmed);
    expect(snap.canPause, isFalse);
    expect(snap.canResume, isFalse);
    expect(snap.canStop, isFalse);

    ble.writes.clear();
    await c.pauseRecord();
    expect(c.errorMessage, _takeUnconfirmedReadOnlyZh);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recording, isTrue);
    await c.stopRecord();
    expect(c.errorMessage, _takeUnconfirmedReadOnlyZh);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recording, isTrue);
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(c.recording, isTrue, reason: '被拒绝的结束不得启动 2 s 停止兜底');
    expect(c.recordingPaused, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(_controlPayloads(ble.writes), isEmpty);

    // 1A06 命名了这笔 take 的文件：resume 计划恢复 App 的控制权。
    ble.emitRecordStatus(id);
    await _untilProven(c, id);
    expect(c.canResumeRecording, isFalse);
    expect(c.canStopRecording, isTrue);
    expect(c.shutdownMayNeedStop, isTrue);
    snap = MenuBarSnapshot.fromController(c);
    expect(snap.stateLabel, '录音中');
    expect(snap.status, matches(RegExp(r'^已录 \d{2}:\d{2}$')));
    expect(snap.canPause, isTrue);
    expect(snap.canResume, isFalse);
    expect(snap.canStop, isTrue);

    // 第二次断连：证明属于上一条链路，不跨链路存活。
    await _dropAndSettleStop(c, ble, reason: 'second passive drop');
    ble.emitConnection(true);
    await _until(() => c.connected, reason: 'second reconnect');
    _emitDeviceInfo(ble, recording: true);
    await _until(
      () => c.recording,
      reason: 'device_info recording=true after the second reconnect',
    );
    expect(c.canPauseRecording, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(c.shutdownMayNeedStop, isFalse);
    snap = MenuBarSnapshot.fromController(c);
    expect(snap.status, _statusTakeUnconfirmed);
    expect(snap.canPause, isFalse);
    expect(snap.canStop, isFalse);

    ble.writes.clear();
    await c.pauseRecord();
    await c.stopRecord();
    expect(c.errorMessage, _takeUnconfirmedReadOnlyZh);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recording, isTrue);

    // 只有新的 resume 计划能恢复控制，之后的结束只写一个 00。
    ble.emitRecordStatus(id);
    await _untilProven(c, id);
    expect(c.canStopRecording, isTrue);
    ble.writes.clear();
    await c.stopRecord();
    expect(_controlPayloads(ble.writes), [0]);
    expect(c.recording, isTrue);
  });

  test('第二次断连后用无 fileId 的 status 1 接管同样只读，新的 1A06 恢复后可停', () async {
    final ble = _ReconnectBle();
    final store = await _identityStore();
    final c = _controller(ble, store: store);
    final id = _newFileId();

    await _startAppTakeLive(c, ble, store, id);
    await _reconnectAndProve(c, ble, id);

    ble.emitConnection(false);
    await _until(() => !c.connected, reason: 'second passive drop');
    ble.emitConnection(true);
    await _until(() => c.connected, reason: 'second reconnect');
    // 无 fileId 的 0x18/0x82 status 1：仍是这笔 App take（保留原 token）。
    ble.emitStatus(1);
    await _until(() => c.recording, reason: 'id-less status 1 keeps recording');
    expect(c.recordingPaused, isFalse);
    expect(c.canPauseRecording, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(c.shutdownMayNeedStop, isFalse);
    final snap = MenuBarSnapshot.fromController(c);
    expect(snap.stateLabel, '录音中');
    expect(snap.status, _statusTakeUnconfirmed);
    expect(snap.canPause, isFalse);
    expect(snap.canResume, isFalse);
    expect(snap.canStop, isFalse);

    ble.writes.clear();
    await c.pauseRecord();
    await c.stopRecord();
    expect(c.errorMessage, _takeUnconfirmedReadOnlyZh);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recording, isTrue);

    ble.emitRecordStatus(id);
    await _untilProven(c, id);
    expect(c.canStopRecording, isTrue);
    ble.writes.clear();
    await c.stopRecord();
    expect(_controlPayloads(ble.writes), [0]);
  });

  // ── 未证明的 null-token take ───────────────────────────────────────────

  test(
    '未请求的 1A/0E 清单页让旧 App token 退役后只读，随后无 fileId 的 status 1 成为设备按键 take',
    () async {
      final ble = _ReconnectBle();
      final store = await _identityStore();
      final c = _controller(ble, store: store);
      final id = _newFileId();

      await _startAppTakeLive(c, ble, store, id);
      await _feed(c, ble, const [0]);

      ble.emitConnection(false);
      await _until(() => !c.connected, reason: 'passive drop');
      ble.emitConnection(true);
      await _until(() => c.connected, reason: 'reconnect');
      final listRequestsBefore = ble.listRequests;
      _emitDeviceInfo(ble, recording: true);
      await _until(() => c.recording, reason: 'device_info recording=true');
      // 等 device_info 触发的清单请求结束，下一页才是不带请求代次的 1A/0E。
      await _until(
        () => ble.listRequests > listRequestsBefore && !c.deviceFilesLoading,
        reason: 'the device_info inventory generation finished',
      );

      // 未请求的单页清单命名旧文件：App token 无法证明这笔 take，退役为后台
      // 会话；设备仍报告录音中，take 变成未证明的只读 take。
      ble.emitSinglePage(fileId: id, frames: 1);
      await _until(
        () =>
            c.realtimeState.active &&
            c.realtimeState.fileId == id &&
            c.realtimeState.takeToken != null &&
            c.realtimeState.takeToken! < 0,
        reason: 'the page opens a background session for the old file',
      );
      expect(c.recording, isTrue);
      expect(c.recordingPaused, isFalse);
      var snap = MenuBarSnapshot.fromController(c);
      expect(snap.stateLabel, '录音中');
      expect(snap.status, _statusTakeUnconfirmed);
      expect(snap.canPause, isFalse);
      expect(snap.canResume, isFalse);
      expect(snap.canStop, isFalse);
      expect(c.canPauseRecording, isFalse);
      expect(c.canStopRecording, isFalse);
      expect(c.shutdownMayNeedStop, isFalse);

      ble.writes.clear();
      await c.pauseRecord();
      expect(c.errorMessage, _takeUnconfirmedReadOnlyZh);
      expect(_controlPayloads(ble.writes), isEmpty);
      await c.stopRecord();
      expect(c.errorMessage, _takeUnconfirmedReadOnlyZh);
      expect(_controlPayloads(ble.writes), isEmpty);
      expect(c.recording, isTrue);

      // 下一次链路上的无 fileId status 1 没有 token 可继承：mint 设备 token。
      ble.emitConnection(false);
      await _until(() => !c.connected, reason: 'second passive drop');
      ble.emitConnection(true);
      await _until(() => c.connected, reason: 'second reconnect');
      ble.emitStatus(1);
      await _until(
        () => c.recording,
        reason: 'id-less status 1 starts a device take',
      );
      snap = MenuBarSnapshot.fromController(c);
      expect(snap.stateLabel, '录音中');
      expect(snap.status, _statusDeviceButtonTake);
      expect(snap.canPause, isFalse);
      expect(snap.canResume, isFalse);
      expect(snap.canStop, isFalse);
      expect(c.canPauseRecording, isFalse);
      expect(c.canStopRecording, isFalse);
      expect(c.shutdownMayNeedStop, isFalse);

      ble.writes.clear();
      await c.pauseRecord();
      expect(c.errorMessage, _deviceTakeReadOnlyZh);
      expect(_controlPayloads(ble.writes), isEmpty);

      ble.emitStatus(0);
      await _until(() => !c.recording, reason: 'status 0 ends the device take');
      expect(MenuBarSnapshot.fromController(c).stateLabel, '已连接');
    },
  );

  test('非暂停的未完成 final 让 App take 失去 token 后只读：可停与退出停止关闭，命令被拒绝', () async {
    final ble = ButtonBle();
    final store = await _identityStore();
    final c = _controller(ble, store: store);
    final id = _newFileId();

    await _startAppTakeLive(c, ble, store, id);
    await _feed(c, ble, const [0]);
    final token = c.realtimeState.takeToken!;

    // 非暂停的未完成 final（例如被拒绝的实时会话）丢掉 App token，设备
    // 仍报告录音中：状态是「录音状态待确认」的只读 take。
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
    await _until(
      () => c.realtimeState.finalizeReason == 'rejected',
      reason: 'the rejected final is applied',
    );
    expect(c.recording, isTrue);
    expect(c.recordingPaused, isFalse);
    expect(c.activeTakeStartedAt, isNull);
    expect(c.canPauseRecording, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(c.shutdownMayNeedStop, isFalse);
    final snap = MenuBarSnapshot.fromController(c);
    expect(snap.stateLabel, '录音中');
    expect(snap.status, _statusTakeUnconfirmed);
    expect(snap.canPause, isFalse);
    expect(snap.canResume, isFalse);
    expect(snap.canStop, isFalse);

    ble.writes.clear();
    await c.pauseRecord();
    expect(c.errorMessage, _takeUnconfirmedReadOnlyZh);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recording, isTrue);
    await c.stopRecord();
    expect(c.errorMessage, _takeUnconfirmedReadOnlyZh);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recording, isTrue);
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(c.recording, isTrue, reason: '被拒绝的结束不得启动 2 s 停止兜底');
    expect(_controlPayloads(ble.writes), isEmpty);
  });

  test('长暂停后的 App take 仅由 memo 持有且未证明时只读，1A06 恢复证明后可停', () async {
    final ble = ButtonBle();
    final store = await _identityStore();
    final c = _controller(ble, store: store);
    final id = _newFileId();

    await _startAppTakeLive(c, ble, store, id);
    await _feed(c, ble, const [0]);

    await c.pauseRecord();
    await _until(() => c.recordingPaused, reason: 'App pause');
    expect(_controlPayloads(ble.writes), contains(2));
    // 真实的长暂停 final：暂停确认 2 s 后实时流自己结束，内存里的 _AppTake
    // 释放，只剩 memo 持有这笔 take 和它的正 token。
    await _until(
      () =>
          !c.realtimeState.active &&
          c.realtimeState.finalizeReason == 'recording_paused' &&
          c.recordingPaused &&
          c.activeTakeStartedAt == null,
      timeout: const Duration(seconds: 6),
      reason:
          'the 2 s pause settle finalizes the stream and keeps only the memo',
    );
    // 暂停中的 App take（正 token）仍由 App 控制。
    expect(c.canResumeRecording, isTrue);
    expect(c.canStopRecording, isTrue);
    expect(c.shutdownMayNeedStop, isTrue);

    // 设备按键把它恢复成录音中：memo 是唯一持有者，还没有证明。
    ble.emitStatus(1);
    await _until(() => c.recording, reason: 'the device resumes the same take');
    expect(c.recordingPaused, isFalse);
    expect(c.activeTakeElapsed, isNull);
    expect(c.canPauseRecording, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(c.shutdownMayNeedStop, isFalse);
    var snap = MenuBarSnapshot.fromController(c);
    expect(snap.stateLabel, '录音中');
    expect(snap.status, _statusTakeUnconfirmed);
    expect(snap.canPause, isFalse);
    expect(snap.canStop, isFalse);

    ble.writes.clear();
    await c.stopRecord();
    expect(c.errorMessage, _takeUnconfirmedReadOnlyZh);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recording, isTrue);

    // 1A06 命名这笔 take 的文件：resume 计划为 memo 记录证明。
    ble.emitRecordStatus(id);
    await _untilProven(c, id);
    expect(c.canStopRecording, isTrue);
    ble.writes.clear();
    await c.stopRecord();
    expect(_controlPayloads(ble.writes), [0]);
  });

  // ── 排队中的开始 ───────────────────────────────────────────────────────

  test('排队中的开始被设备按键 take 取代：队列清空、不写 01，设备 take 的结束被拒绝', () async {
    final ble = ButtonBle();
    final store = await _identityStore();
    final c = _controller(
      ble,
      store: store,
      startQueueTimeout: const Duration(milliseconds: 300),
    );
    final appId = _newFileId();
    final deviceId = _newFileId();

    // 上一段 App take：实时流仍活着时收到设备按键的 status 0（设备侧结束）。
    await _startAppTakeLive(c, ble, store, appId);
    expect(c.recording, isTrue);
    ble.emitStatus(0, durationSec: 3);
    await _until(
      () => !c.recording && c.realtimeState.active,
      reason: 'status 0 while the realtime transport is still finalizing',
    );
    expect(c.recordingPaused, isFalse);

    // 此时按开始：只排队，不写 01。
    ble.writes.clear();
    expect(await c.startRecord(), isTrue, reason: 'the press is queued');
    expect(c.startQueued, isTrue);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recording, isFalse);
    expect(c.recordingPaused, isFalse);

    // 设备按键开始一段新的设备 take：队列清空，绝不补写 01。
    ble.emitRecordStatus(deviceId);
    await _until(() => c.recording, reason: 'the device take opens');
    expect(c.startQueued, isFalse);
    expect(c.recordingPaused, isFalse);
    final snap = MenuBarSnapshot.fromController(c);
    expect(snap.stateLabel, '录音中');
    expect(snap.status, _statusDeviceButtonTake);
    expect(snap.canPause, isFalse);
    expect(snap.canStop, isFalse);
    expect(c.canPauseRecording, isFalse);
    expect(c.canStopRecording, isFalse);
    expect(_controlPayloads(ble.writes), isEmpty);

    // 设备 take 上的结束被拒绝；等过排队超时也仍然没有任何 01。
    await c.stopRecord();
    expect(c.errorMessage, _deviceTakeReadOnlyZh);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recording, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(c.recording, isTrue);
    expect(c.startQueued, isFalse);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.errorMessage, _deviceTakeReadOnlyZh);
  });

  // ── 拒绝文案的重译与清除 ───────────────────────────────────────────────

  test('设备按键 take 的拒绝文案可随语言重译，并可用 clearError 清除', () async {
    addTearDown(() => AppL10n.apply(const Locale('zh')));
    final ble = ButtonBle();
    final c = _controller(ble);
    final id = _newFileId();

    ble.emitRecordStatus(id);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == id,
      reason: 'device take live',
    );

    ble.writes.clear();
    await c.pauseRecord();
    expect(c.errorMessage, _deviceTakeReadOnlyZh);
    expect(_controlPayloads(ble.writes), isEmpty);

    AppL10n.apply(const Locale('en'));
    c.retranslate();
    expect(c.errorMessage, _deviceTakeReadOnlyEn);

    c.clearError(_deviceTakeReadOnlyEn);
    expect(c.errorMessage, isNull);

    // 清除后再次被拒绝会重新写入当前语言的文案。
    await c.stopRecord();
    expect(c.errorMessage, _deviceTakeReadOnlyEn);
    expect(_controlPayloads(ble.writes), isEmpty);
    expect(c.recording, isTrue);
  });

  // ── shutdownMayNeedStop 矩阵（现有 API 可达的行） ──────────────────────

  test('shutdownMayNeedStop 矩阵：未证明 take 为 false，设备 take 为 false，App take 与未知 take 为 true', () async {
    // (1) 未证明的 null-token take：App take 被非暂停的未完成 final 丢掉 token。
    {
      final ble = ButtonBle();
      final store = await _identityStore();
      final c = _controller(ble, store: store);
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
      expect(c.shutdownMayNeedStop, isFalse);
      expect(c.canStopRecording, isFalse);
    }

    // (2) 设备按键 1A06 take（录制中）：不可控且退出不停止。
    {
      final ble = ButtonBle();
      final c = _controller(ble);
      final id = _newFileId();
      ble.emitRecordStatus(id);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == id,
      );
      expect(c.shutdownMayNeedStop, isFalse);
      expect(c.canPauseRecording, isFalse);
      expect(c.canStopRecording, isFalse);
    }

    // (3) 设备按键暂停（status 2 确认）：不可控且退出不停止。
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
      expect(c.shutdownMayNeedStop, isFalse);
      expect(c.canResumeRecording, isFalse);
      expect(c.canStopRecording, isFalse);
      ble.emitStatus(0);
      await _until(() => !c.recordingPaused);
    }

    // (4) App take（录制中 / App 暂停 / 长暂停仅 memo）：可控且退出需要结束。
    {
      final ble = ButtonBle();
      final store = await _identityStore();
      final c = _controller(ble, store: store);
      final id = _newFileId();
      await _startAppTakeLive(c, ble, store, id);
      await _feed(c, ble, const [0]);
      final token = c.realtimeState.takeToken!;
      expect(c.shutdownMayNeedStop, isTrue);
      expect(c.canPauseRecording, isTrue);
      expect(c.canStopRecording, isTrue);

      await c.pauseRecord();
      await _until(() => c.recordingPaused);
      expect(c.shutdownMayNeedStop, isTrue);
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
      expect(c.shutdownMayNeedStop, isTrue);
      expect(c.canResumeRecording, isTrue);
      expect(c.canStopRecording, isTrue);
      expect(c.canPauseRecording, isFalse);
    }

    // (5) 未知 take（在线）：恢复用的结束仍可用，退出仍认为可能需要在设备上结束。
    {
      final ble = ButtonBle();
      final store = await _identityStore();
      final c = _controller(ble, store: store);
      final id = _newFileId();
      await _startAppTakeLive(c, ble, store, id);
      ble.emitConnection(false);
      await _until(() => !c.connected);
      ble.emitConnection(true);
      await _until(() => c.connected);
      expect(c.deviceTakeMayBeOpen, isTrue);
      expect(c.shutdownMayNeedStop, isTrue);
      expect(c.canStopRecording, isTrue);
      expect(c.canPauseRecording, isFalse);
      expect(c.canResumeRecording, isFalse);
    }

    // (6) 只有排队中的开始：没有 take，退出不需要结束，结束只取消排队。
    {
      final ble = ButtonBle();
      final store = await _identityStore();
      final c = _controller(
        ble,
        store: store,
        startQueueTimeout: const Duration(seconds: 6),
      );
      final id = _newFileId();
      await _startAppTakeLive(c, ble, store, id);
      ble.emitStatus(0, durationSec: 3);
      await _until(() => !c.recording && c.realtimeState.active);
      ble.writes.clear();
      expect(await c.startRecord(), isTrue);
      expect(c.startQueued, isTrue);
      expect(c.shutdownMayNeedStop, isFalse);
      expect(c.canStopRecording, isTrue);
      expect(c.canPauseRecording, isFalse);
      expect(c.canResumeRecording, isFalse);
      await c.stopRecord();
      expect(c.startQueued, isFalse);
      expect(_controlPayloads(ble.writes), isEmpty);
      expect(c.statusMessage, '已取消自动开始');
    }

    // (7) 探测超时的 App 开始（没有 _AppTake，只有正 token）：仍然可控。
    {
      final ble = _ProbeSilentBle();
      final c = _controller(ble);
      expect(await c.startRecord(), isTrue, reason: 'probe-timeout App start');
      expect(c.recording, isTrue);
      expect(c.activeTakeStartedAt, isNull);
      expect(c.shutdownMayNeedStop, isTrue);
      expect(c.canPauseRecording, isTrue);
      expect(c.canStopRecording, isTrue);
      ble.writes.clear();
      await c.stopRecord();
      expect(_controlPayloads(ble.writes), [0]);
    }
  });
}

// ── 装配与等待 ────────────────────────────────────────────────────────────

RecorderController _controller(
  ButtonBle ble, {
  TakeIdentityStore? store,
  Duration startQueueTimeout = const Duration(seconds: 6),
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

/// 一条断连后会重做加密握手的链路：`0x2E/01` 用真实的 secp256r1 设备公钥与
/// 共享密钥应答（形状与生产一致），否则重连后的实时开流会等不到会话密钥。
class _ReconnectBle extends ButtonBle {
  final DeviceCrypto ecdhDevice = DeviceCrypto()..ensureKeyPair();

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (frame.length >= 7 &&
        frame[5] == RxCmd.encryptType &&
        frame[6] == RxCmd.encryptHandshakeId) {
      if (!connectedFlag) throw StateError('未连接');
      final appPub = Uint8List.fromList(frame.sublist(9, 74));
      final shared = ecdhDevice.computeEcdhShared(appPub);
      if (shared == null) throw StateError('bad App ECDH public key');
      final raw = Uint8List(106);
      raw.setRange(9, 74, ecdhDevice.ensureKeyPair());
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
    return super.writeCommand(frame);
  }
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

/// 等这笔 App take 在断连重连后由 1A06 的 resume 计划重新证明。
Future<void> _untilProven(RecorderController c, int fileId) => _until(
  () =>
      c.canPauseRecording &&
      c.realtimeState.active &&
      c.realtimeState.fileId == fileId,
  reason: 'the resume plan restores App control for $fileId',
);

/// 断连后等被丢弃的实时会话在断链期间送出 stop final，再允许重连。
///
/// 生产里重连要经过扫描，收尾总在断链期间完成；测试若立刻重连，收尾的
/// final 可能落到重连之后，把 App take 当成没有 1A0A 的结束而丢掉 token。
Future<void> _dropAndSettleStop(
  RecorderController c,
  ButtonBle ble, {
  required String reason,
}) async {
  ble.emitConnection(false);
  await _until(() => !c.connected, reason: reason);
  await _until(
    () => !c.realtimeState.active && c.realtimeState.finalizeReason == 'stop',
    reason: 'the dropped stream finalizes while still disconnected',
  );
}

/// 断连 → 重连 → device_info recording=true → 1A06 恢复证明。
Future<void> _reconnectAndProve(
  RecorderController c,
  ButtonBle ble,
  int fileId,
) async {
  ble.emitConnection(false);
  await _until(() => !c.connected, reason: 'passive drop');
  ble.emitConnection(true);
  await _until(() => c.connected, reason: 'reconnect');
  _emitDeviceInfo(ble, recording: true);
  await _until(() => c.recording, reason: 'device_info recording=true');
  ble.emitRecordStatus(fileId);
  await _untilProven(c, fileId);
}

int _deviceInfoSeq = 0;

/// 发一帧完整的 66 B `device_info`（`raw[59]` 是录音位），带新的接收序号，
/// 使其在重连（`emitConnection`）之后被视为当前链路的答案而不是旧链路残留。
void _emitDeviceInfo(ButtonBle ble, {required bool recording}) {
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
  final dir = await Directory.systemTemp.createTemp('anker_t4_identity_');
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

/// `0x18/0x82` 控制帧（01 开始/继续、02 暂停、00 结束）。
List<List<int>> _controlFrames(List<List<int>> writes) => writes
    .where((f) => isCommand(f, RxCmd.audioType, RxCmd.audioControlId))
    .toList();

/// 每个 `0x18/0x82` 帧的载荷首字节（`frame[9]`）。
List<int> _controlPayloads(List<List<int>> writes) =>
    _controlFrames(writes).map((f) => f.length > 9 ? f[9] & 0xFF : -1).toList();
