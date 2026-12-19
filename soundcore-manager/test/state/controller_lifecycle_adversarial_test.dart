// 录音生命周期与数据归属的对抗性边界回归。
//
// 全部离线运行：真实 RecorderController + 假 BLE 服务，导出目录与配置落在
// 独立临时根下；没有设备、socket、本地端口或系统通知通道。断言全部是行为
// 契约（身份归属、命令写出、磁盘内容、删除状态），不依赖修复实现细节。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/platform/app_shutdown.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/export_catalog.dart';
import 'package:anker_recorder/state/legacy_stt_provider.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/self_test.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';
import '../support/notification_isolation.dart';

late AppTestRoot _root;
late File _settingsFile;
late File _deviceFile;
int _fileIdCounter = 0;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_lifecycle_adversarial_');
    _settingsFile = File(
      p.join(_root.root.path, 'settings', 'app_settings.json'),
    );
    _deviceFile = File(
      p.join(_root.root.path, 'settings', 'bound_device.json'),
    );
    AppSettingsStore.debugFileOverride = _settingsFile;
    DeviceStore.debugFileOverride = _deviceFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    DeviceStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    try {
      await TranscriptStore.debugDrainPendingWrites();
    } catch (_) {}
    TranscriptStore.debugLoadGate = null;
    installNotificationIsolation();
    _resetDisk();
  });

  tearDown(() {
    TranscriptStore.debugLoadGate = null;
    clearNotificationIsolation();
  });

  group('录音启动与恢复窗口的身份归属', () {
    test('开始写入等待期间到达的录音状态 1 应答不得制造设备身份', () async {
      final store = TakeIdentityStore(debugFile: _journalFile('status_ack'));
      addTearDown(store.close);
      await store.load();
      final ble = _ScriptedBle()..probeRecording = false;
      final c = _makeController(ble, takeIdentityStore: store);
      addTearDown(ble.releaseStartWrite);

      ble.armNextStartHold();
      final start = c.startRecord();
      await ble.startWriteEntered.timeout(const Duration(seconds: 3));
      ble.emitStatus(1);
      // 旧实现会立即把该应答当成设备新 take；短暂等待其被处理，
      // 新实现会先把应答挡住，因此用有上限的等待而不要求它出现。
      await _waitUntilOrCap(
        () => store.takes.any((t) => t.token < 0),
        const Duration(milliseconds: 60),
      );
      ble.releaseStartWrite();
      expect(await start, isTrue);

      expect(
        store.takes.where((t) => t.token < 0),
        isEmpty,
        reason: '本轮开始写入期间的状态 1 应答属于 App take，不得铸造负向设备 token',
      );
      expect(
        store.takes.where((t) => t.owner == TakeOwner.device),
        isEmpty,
        reason: 'App 发起的开始不得登记设备所有权的身份',
      );
      expect(
        store.takes.where((t) => t.owner == TakeOwner.app && t.token > 0),
        isNotEmpty,
        reason: '成功的开始必须登记正向 App take 身份',
      );
      expect(c.recording, isTrue);
    });

    test('开始写入等待期间到达的文件公告必须归属 App 本轮 take', () async {
      final store = TakeIdentityStore(debugFile: _journalFile('announce'));
      addTearDown(store.close);
      await store.load();
      final ble = _ScriptedBle()..probeRecording = false;
      final c = _makeController(ble, takeIdentityStore: store);
      addTearDown(ble.releaseStartWrite);
      final fileId = _newFileId();

      ble.armNextStartHold();
      final start = c.startRecord();
      await ble.startWriteEntered.timeout(const Duration(seconds: 3));
      ble.emitRecordStatus(fileId);
      await _waitUntilOrCap(
        () => store.takes.any((t) => t.token < 0),
        const Duration(milliseconds: 60),
      );
      ble.releaseStartWrite();
      expect(await start, isTrue);

      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == fileId,
        reason: '文件公告后实时流应进入活动状态',
      );
      expect(
        c.realtimeState.takeToken,
        isNotNull,
        reason: '实时流必须携带 take token',
      );
      expect(
        c.realtimeState.takeToken!,
        greaterThan(0),
        reason: '开始写入期间的 1A06 属于 App 本轮 take，实时流不得使用负向设备 token',
      );
      expect(
        store.takes.where((t) => t.token < 0),
        isEmpty,
        reason: '不得因写入期间的 1A06 伪造设备 take',
      );
      expect(
        store.identityForFile(fileId)?.owner,
        TakeOwner.app,
        reason: '该文件必须登记在 App take 名下',
      );
      expect(store.identityForFile(fileId)?.token, c.realtimeState.takeToken);
    });

    test('长暂停重连后恢复窗口内的文件公告不得变成设备 take', () async {
      final store = TakeIdentityStore(debugFile: _journalFile('resume_race'));
      addTearDown(store.close);
      await store.load();
      final ble = _ScriptedBle()
        ..probeRecording = false
        ..respondToEncryptHandshake = true;
      final c = _makeController(ble, takeIdentityStore: store);
      addTearDown(ble.releaseStartWrite);
      final fileId = _newFileId();

      await _beginLiveTake(c, ble, fileId, slices: const [0]);
      final originalToken = c.realtimeState.takeToken!;
      expect(originalToken, greaterThan(0));

      await c.pauseRecord();
      ble.emitStatus(2);
      await _until(() => c.recordingPaused);
      await _until(
        () =>
            !c.realtimeState.active &&
            c.realtimeState.finalizeReason == 'recording_paused',
        timeout: const Duration(seconds: 6),
        reason: '长暂停后实时流以暂停终态结束',
      );
      await _until(
        () => c.recordingPaused && c.activeTakeStartedAt == null,
        reason: '长暂停终态后实时 App take 已释放但暂停态保留',
      );

      // 断链重连：链路状态归零，但暂停中的设备 take 仍归本 App。
      ble.emitConnection(false);
      await _until(() => !c.connected);
      ble.emitConnection(true);
      await _until(() => c.connected);

      ble.armNextStartHold();
      final resume = c.resumeRecord();
      await ble.startWriteEntered.timeout(const Duration(seconds: 3));
      ble.emitRecordStatus(fileId);
      await _waitUntilOrCap(
        () => store.takes.any((t) => t.token < 0),
        const Duration(milliseconds: 60),
      );
      ble.releaseStartWrite();
      await resume;

      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == fileId,
        timeout: const Duration(seconds: 2),
        reason: '恢复后实时流应重新绑定该文件',
      );
      expect(
        c.realtimeState.takeToken!,
        greaterThan(0),
        reason: '恢复写入窗口内的 1A06 是同一 take 的继续，不得换成负向设备 token',
      );
      expect(
        store.takes.where((t) => t.token < 0),
        isEmpty,
        reason: '长暂停恢复窗口内不得产生设备身份',
      );
      expect(
        store.identityForFile(fileId)?.owner,
        TakeOwner.app,
        reason: '恢复后的文件身份仍应属于 App take',
      );
      expect(store.identityForFile(fileId)?.token, c.realtimeState.takeToken);
    });

    test('并发重复恢复只允许发出一次开始命令', () async {
      final store = TakeIdentityStore(debugFile: _journalFile('resume_twice'));
      addTearDown(store.close);
      await store.load();
      final ble = _ScriptedBle()
        ..probeRecording = false
        ..respondToEncryptHandshake = true
        ..respondKeyedHeads = true;
      final c = _makeController(ble, takeIdentityStore: store);
      addTearDown(ble.releaseRealtimeStartWrite);
      final fileId = _newFileId();

      expect(await c.establishEncryptSession(), isTrue);
      await _beginLiveTake(c, ble, fileId, slices: const []);
      await _until(
        () => _root.fileKeysFile.existsSync(),
        timeout: const Duration(seconds: 2),
        reason: '实时流已处理文件密钥帧，恢复路径会真正重写 1A/07',
      );
      await c.pauseRecord();
      await _until(() => c.recordingPaused);
      final startsBefore = ble.startWrites;
      expect(startsBefore, 1);

      // 恢复命令的 01 已写完；紧接着的实时流重挂 1A/07 仍在途。
      ble.armRealtimeStartHold();
      final first = c.resumeRecord();
      await ble.realtimeStartEntered.timeout(const Duration(seconds: 3));
      expect(ble.startWrites - startsBefore, 1, reason: '第一次恢复的开始命令已写完');

      // 此时恢复尚未完成（实时流重挂仍在途），并发第二次恢复必须被忽略。
      final second = c.resumeRecord();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      ble.releaseRealtimeStartWrite();
      await Future.wait([first, second]);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(
        ble.startWrites - startsBefore,
        1,
        reason: '暂停恢复必须单飞：并发第二次恢复不得再次写出 0x18/82 01',
      );
    });

    test('开始写入等待期间收到停止状态后写入成功仍须保留可停止归属', () async {
      final ble = _ScriptedBle()..probeRecording = false;
      final c = _makeController(ble);
      addTearDown(ble.releaseStartWrite);
      final stopsBefore = ble.stopWrites;

      ble.armNextStartHold();
      final start = c.startRecord();
      await ble.startWriteEntered.timeout(const Duration(seconds: 3));
      ble.emitStatus(0);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      ble.releaseStartWrite();
      await start;
      await Future<void>.delayed(const Duration(milliseconds: 40));

      expect(ble.startWrites, 1, reason: '01 已写到设备');
      expect(
        c.shutdownMayNeedStop,
        isTrue,
        reason: '01 写入成功后设备端可能已开始录音，停止状态不能抹掉退出停止判定',
      );
      if (ble.stopWrites == stopsBefore) {
        await c.stopRecord();
      }
      expect(
        ble.stopWrites,
        greaterThan(stopsBefore),
        reason: '启动窗口内收到停止状态后，停止/退出路径仍必须能写出 0x18/82 00',
      );
      ble.emitStatus(0);
      await _until(() => !c.recording && !c.recordingPaused);
      expect(c.shutdownMayNeedStop, isFalse, reason: '明确的停止确认后退出停止判定才可清除');
    });

    test('开始写入期间断链后重连同一设备仍须保留可停止判定', () async {
      final ble = _ScriptedBle()..probeRecording = false;
      final c = _makeController(ble);
      addTearDown(ble.releaseStartWrite);

      ble.armNextStartHold();
      final start = c.startRecord();
      await ble.startWriteEntered.timeout(const Duration(seconds: 3));
      ble.emitConnection(false);
      await _until(() => !c.connected);
      ble.releaseStartWrite();
      await start.timeout(const Duration(seconds: 3));
      await Future<void>.delayed(const Duration(milliseconds: 20));

      ble.emitConnection(true);
      await _until(() => c.connected);
      expect(
        c.shutdownMayNeedStop,
        isTrue,
        reason: '01 已在断链前进入写入，重连后设备端可能仍有未闭合 take，退出必须可停止',
      );
      final stopsBefore = ble.stopWrites;
      await c.stopRecord();
      expect(
        ble.stopWrites - stopsBefore,
        1,
        reason: '重连后停止/退出必须能写出一次 0x18/82 00',
      );
      ble.emitStatus(0);
      await _until(() => !c.recording && !c.recordingPaused);
      expect(c.shutdownMayNeedStop, isFalse);
    });

    test('开始写入失败时窗口内的文件公告应按设备起源重放', () async {
      final store = TakeIdentityStore(
        debugFile: _journalFile('start_fail_replay'),
      );
      addTearDown(store.close);
      await store.load();
      final ble = _ScriptedBle()..probeRecording = false;
      final c = _makeController(ble, takeIdentityStore: store);
      addTearDown(ble.releaseStartWrite);
      final fileId = _newFileId();

      ble.armNextStartHold();
      final start = c.startRecord();
      await ble.startWriteEntered.timeout(const Duration(seconds: 3));
      ble.emitRecordStatus(fileId);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(
        store.takes.where((t) => t.owner == TakeOwner.app && t.token > 0),
        isEmpty,
        reason: '01 尚未成功前不得登记 App take',
      );
      ble.releaseStartWrite(fail: true);
      expect(await start, isFalse);

      await _until(
        () =>
            c.recording &&
            c.realtimeState.active &&
            c.realtimeState.fileId == fileId,
        timeout: const Duration(seconds: 2),
        reason: '写入失败后延迟的文件公告按设备帧重放并开启设备实时流',
      );
      expect(c.realtimeState.takeToken, isNotNull);
      expect(
        c.realtimeState.takeToken!,
        lessThan(0),
        reason: '失败的 App 开始不得占用文件公告；重放必须归属设备负向 token',
      );
      expect(
        store.identityForFile(fileId)?.owner,
        TakeOwner.device,
        reason: '延迟重放的文件公告应登记设备身份',
      );
      expect(
        store.takes.where((t) => t.owner == TakeOwner.app && t.token > 0),
        isEmpty,
        reason: '失败的开始不得留下正向 App take 身份',
      );
      expect(
        c.shutdownMayNeedStop,
        isFalse,
        reason: '重放出的设备按键 take 不属于 App，退出不得代为停止',
      );
    });

    test('开始写入等待期间到达的设备信息录音位不得制造设备身份', () async {
      final store = TakeIdentityStore(debugFile: _journalFile('info_ack'));
      addTearDown(store.close);
      await store.load();
      final ble = _ScriptedBle()..probeRecording = false;
      final c = _makeController(ble, takeIdentityStore: store);
      addTearDown(ble.releaseStartWrite);

      ble.armNextStartHold();
      final start = c.startRecord();
      await ble.startWriteEntered.timeout(const Duration(seconds: 3));
      ble.emitDeviceInfo(true);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      ble.releaseStartWrite();
      expect(await start, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 40));

      expect(
        store.takes.where((t) => t.token < 0),
        isEmpty,
        reason: '写入窗口内的设备信息录音位属于本轮 App take，不得铸造负向设备 token',
      );
      expect(
        store.takes.where((t) => t.owner == TakeOwner.app && t.token > 0),
        isNotEmpty,
        reason: '成功开始仍须登记正向 App 身份',
      );
      expect(c.recording, isTrue);
      expect(c.shutdownMayNeedStop, isTrue);
    });
  });

  group('暂停后的退出停止判定', () {
    test('长暂停终态后退出仍需要停止命令且停止后清除标记', () async {
      final ble = _ScriptedBle()..probeRecording = false;
      final c = _makeController(ble);
      final fileId = _newFileId();

      await _beginLiveTake(c, ble, fileId, slices: const [0, 1, 2]);
      await c.pauseRecord();
      ble.emitStatus(2);
      await _until(() => c.recordingPaused);
      await _until(
        () =>
            !c.realtimeState.active &&
            c.realtimeState.finalizeReason == 'recording_paused',
        timeout: const Duration(seconds: 6),
        reason: '暂停超时后实时流应以暂停终态结束',
      );
      expect(
        c.shutdownMayNeedStop,
        isTrue,
        reason: 'App 发起的录音在长暂停后仍可能开放于设备，退出前必须允许发送停止命令',
      );

      final stopsBefore = ble.stopWrites;
      await c.stopRecord();
      expect(
        ble.stopWrites - stopsBefore,
        1,
        reason: '长暂停后退出/停止仍须写出一次 0x18/82 00',
      );
      ble.emitStatus(0);
      await _until(() => !c.recording && !c.recordingPaused);
      expect(c.shutdownMayNeedStop, isFalse, reason: '设备确认停止后退出不应再需要停止命令');
      await c.stopRecord();
      expect(ble.stopWrites - stopsBefore, 1, reason: '停止完成后的重复停止不得再写命令');
    });

    test('暂停期间新的空闲 device_info 不得清除退出停止标记', () async {
      final ble = _ScriptedBle()..probeRecording = false;
      final c = _makeController(ble);
      expect(await c.startRecord(), isTrue);
      await _until(
        () => c.info?.recordingKnown == true,
        reason: '开始探针应答应让设备信息已知',
      );
      await c.pauseRecord();
      await _until(() => c.recordingPaused);
      expect(c.shutdownMayNeedStop, isTrue);

      // 暂停期间收到一次新的空闲轮询应答。
      ble.emitDeviceInfo(false);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(c.recordingPaused, isTrue);
      expect(
        c.shutdownMayNeedStop,
        isTrue,
        reason: '空闲 device_info 轮询不能清掉暂停中 App take 的退出停止标记',
      );
      ble.emitStatus(0);
      await _until(() => !c.recording && !c.recordingPaused);
    });

    test('设备按键开始的录音不触发退出停止命令', () async {
      final ble = _ScriptedBle()..probeRecording = false;
      final c = _makeController(ble);
      final fileId = _newFileId();

      ble.emitRecordStatus(fileId);
      await _until(() => c.recording && c.realtimeState.active);
      expect(
        c.shutdownMayNeedStop,
        isFalse,
        reason: '设备按键开始的 take 没有 App 身份，退出不应代为发送停止命令',
      );
      ble.emitStatus(0);
      await _until(() => !c.recording && !c.recordingPaused);
      expect(c.shutdownMayNeedStop, isFalse);
      expect(ble.stopWrites, 0, reason: '设备按键 take 的停止流程不得写 App 停止命令');
    });

    test('非暂停实时流终态在设备仍在录音时不得清除退出停止判定', () async {
      for (final reason in const ['switch', 'rejected']) {
        final ble = _ScriptedBle()..probeRecording = false;
        final c = _makeController(ble);
        final fileId = _newFileId();
        await _beginLiveTake(c, ble, fileId, slices: const [0]);
        final token = c.realtimeState.takeToken!;
        expect(token, greaterThan(0));
        final path = c.realtimeState.path ?? _root.exportPath(fileId);
        final bytes = c.realtimeState.bytesReceived;

        c.handleRealtimeStateForTesting(
          RealtimeStreamState(
            active: false,
            fileId: fileId,
            path: path,
            bytesReceived: bytes,
            finalizeReason: reason,
            takeToken: token,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));

        expect(c.recording, isTrue, reason: '$reason 终态不代表设备已停止录音');
        expect(
          c.shutdownMayNeedStop,
          isTrue,
          reason: '$reason 非暂停终态清除 App take 时设备仍在录音，退出仍必须允许发送 0x18/82 00',
        );

        final stopsBefore = ble.stopWrites;
        ble.emitStopStatusOnStop = true;
        final target = RecorderShutdownTarget(
          isRecordingOrPaused: () => c.shutdownMayNeedStop,
          stopRecord: c.stopRecord,
          disconnect: c.forceDisconnect,
          stopScan: c.stopScan,
          enterConnectingPhase: () => c.phase = AppPhase.connecting,
          isConnected: () => c.connected,
          changes: c,
          autoDeleteEnabled: () => c.autoDeleteDeviceRecordings,
          setAutoDeleteEnabled: (enabled) =>
              c.autoDeleteDeviceRecordings = enabled,
        );
        final coordinator = AppShutdownCoordinator(
          target: target,
          stopBridge: () async {},
          totalBudget: const Duration(milliseconds: 900),
          maxStopWait: const Duration(milliseconds: 300),
          stopCap: const Duration(milliseconds: 200),
          disconnectCap: const Duration(milliseconds: 150),
          bridgeCap: const Duration(milliseconds: 50),
          reserve: const Duration(milliseconds: 250),
        );
        final outcome = await coordinator.run();

        expect(outcome.wasRecordingOrPaused, isTrue);
        expect(outcome.stopRequested, isTrue);
        expect(
          ble.stopWrites - stopsBefore,
          1,
          reason: '$reason 终态后退出协调器必须写出 0x18/82 00',
        );
        await _until(() => !c.recording && !c.recordingPaused);
        expect(c.shutdownMayNeedStop, isFalse);
      }
    });

    test('被动断链后切换到设备 B 时设备 A 的 App take 不得向 B 发送停止命令', () async {
      final ble = _ScriptedBle()
        ..probeRecording = false
        ..respondToEncryptHandshake = true;
      final c = _makeController(ble);
      final fileIdA = _newFileId();
      await _beginLiveTake(c, ble, fileIdA, slices: const [0]);
      expect(c.shutdownMayNeedStop, isTrue);

      ble.emitConnection(false);
      await _until(() => !c.connected);
      expect(c.deviceTakeMayBeOpen, isTrue);
      expect(c.shutdownMayNeedStop, isFalse);

      final deviceB = ScannedDevice(
        id: 'DEV-B',
        name: 'Recorder DEV-B',
        rssi: -50,
      );
      await c.connect(deviceB).timeout(const Duration(seconds: 5));
      await _until(
        () => c.connected && c.activeDevice?.id == 'DEV-B',
        reason: '应已连接到设备 B',
      );
      expect(ble.connectCalls, 1);
      expect(c.deviceTakeMayBeOpen, isFalse);

      expect(
        c.shutdownMayNeedStop,
        isFalse,
        reason: '设备 A 上未闭合的 App take 锁存必须绑定设备，切换到 B 后退出不得向 B 发送停止命令',
      );
      final stopsBefore = ble.stopWrites;
      await c.stopRecord();
      expect(
        ble.stopWrites - stopsBefore,
        0,
        reason: '切换到设备 B 后 stopRecord 不得向 B 写出 0x18/82 00',
      );
    });

    test('被动断链后切换到设备 B 上由设备按键开始的录音不得触发退出停止', () async {
      final ble = _ScriptedBle()
        ..probeRecording = false
        ..respondToEncryptHandshake = true;
      final c = _makeController(ble);
      final fileIdA = _newFileId();
      await _beginLiveTake(c, ble, fileIdA, slices: const [0]);

      ble.emitConnection(false);
      await _until(() => !c.connected);
      final deviceB = ScannedDevice(
        id: 'DEV-B',
        name: 'Recorder DEV-B',
        rssi: -50,
      );
      await c.connect(deviceB).timeout(const Duration(seconds: 5));
      await _until(
        () => c.connected && c.activeDevice?.id == 'DEV-B',
        reason: '应已连接到设备 B',
      );
      // 设备 B 上由设备按键开始录音，只收到 0x18/82 状态 1（无 fileId）。
      ble.emitStatus(1);
      await _until(() => c.recording, reason: '设备 B 的设备按键开始应进入录音状态');
      final shutdownBefore = c.shutdownMayNeedStop;

      final stopsBefore = ble.stopWrites;
      final target = RecorderShutdownTarget(
        isRecordingOrPaused: () => c.shutdownMayNeedStop,
        stopRecord: c.stopRecord,
        disconnect: c.forceDisconnect,
        stopScan: c.stopScan,
        enterConnectingPhase: () => c.phase = AppPhase.connecting,
        isConnected: () => c.connected,
        changes: c,
        autoDeleteEnabled: () => c.autoDeleteDeviceRecordings,
        setAutoDeleteEnabled: (enabled) =>
            c.autoDeleteDeviceRecordings = enabled,
      );
      final coordinator = AppShutdownCoordinator(
        target: target,
        stopBridge: () async {},
        totalBudget: const Duration(milliseconds: 700),
        maxStopWait: const Duration(milliseconds: 200),
        stopCap: const Duration(milliseconds: 100),
        disconnectCap: const Duration(milliseconds: 100),
        bridgeCap: const Duration(milliseconds: 50),
        reserve: const Duration(milliseconds: 200),
      );
      final outcome = await coordinator.run();
      expect(
        ble.stopWrites - stopsBefore,
        0,
        reason: '退出协调器不得向设备 B 的设备按键录音写出 0x18/82 00',
      );
      expect(
        shutdownBefore,
        isFalse,
        reason: '设备 B 上由设备按键开始的录音不属于 App take，退出不得代为发送停止命令',
      );
      expect(
        outcome.wasRecordingOrPaused,
        isFalse,
        reason: '退出协调器不得把设备 B 的设备按键录音当作 App take',
      );
      expect(outcome.stopRequested, isFalse);
    });

    test('被动断链后切换设备 B 的录音文件不得绑定到设备 A 未绑定的 App take', () async {
      final store = TakeIdentityStore(
        debugFile: _journalFile('switch_unbound'),
      );
      addTearDown(store.close);
      await store.load();
      final ble = _ScriptedBle()
        ..probeRecording = false
        ..respondToEncryptHandshake = true
        ..respondKeyedHeads = true;
      final c = _makeController(ble, takeIdentityStore: store);
      expect(await c.startRecord(), isTrue);
      final tokenA = store.takes
          .firstWhere((take) => take.owner == TakeOwner.app && take.token > 0)
          .token;
      expect(c.recording, isTrue);
      expect(c.realtimeState.fileId, isNull, reason: '设备 A 的 App take 尚未绑定文件');

      ble.emitConnection(false);
      await _until(() => !c.connected);
      final deviceB = ScannedDevice(
        id: 'DEV-B',
        name: 'Recorder DEV-B',
        rssi: -50,
      );
      await c.connect(deviceB).timeout(const Duration(seconds: 5));
      await _until(
        () => c.connected && c.activeDevice?.id == 'DEV-B',
        reason: '应已连接到设备 B',
      );

      ble.emitStatus(1);
      await _until(() => c.recording, reason: '设备 B 的设备按键开始应进入录音状态');
      final fileIdB = _newFileId();
      ble.emitRecordStatus(fileIdB);
      await _until(
        () => c.realtimeState.active && c.realtimeState.fileId == fileIdB,
        timeout: const Duration(seconds: 3),
        reason: '设备 B 的文件公告应开启该设备按键 take 的实时流',
      );
      expect(
        c.realtimeState.takeToken,
        isNotNull,
        reason: '设备 B 的实时流必须携带自己的 take token',
      );
      expect(
        c.realtimeState.takeToken!,
        lessThan(0),
        reason: '设备 B 的设备按键 take 不得沿用设备 A 的正向 App token',
      );
      final identityB = store.identityForFile(fileIdB);
      expect(
        identityB?.owner,
        isNot(TakeOwner.app),
        reason: '设备 B 的文件公告不得登记为设备 A 的 App take',
      );
      expect(
        store.identityForToken(tokenA)?.fileId,
        isNot(fileIdB),
        reason: '设备 A 的 App take 不得被绑定到设备 B 的文件',
      );
      expect(
        c.shutdownMayNeedStop,
        isFalse,
        reason: '设备 B 的设备按键 take 不属于 App，退出不得代为停止',
      );
    });

    test('设备 A 的未闭合 App take 锁存不得被设备 B 的 App take 覆盖，切回 A 后退出仍须停止', () async {
      final ble = _ScriptedBle()
        ..probeRecording = false
        ..respondToEncryptHandshake = true;
      final c = _makeController(ble);
      final fileIdA = _newFileId();
      await _beginLiveTake(c, ble, fileIdA, slices: const [0]);
      expect(c.shutdownMayNeedStop, isTrue);

      // 设备 A 上 App take 活跃时被动断链：A 上可能仍在录音的停止锁存保留。
      ble.emitConnection(false);
      await _until(() => !c.connected);
      expect(c.deviceTakeMayBeOpen, isTrue);

      final deviceB = ScannedDevice(
        id: 'DEV-B',
        name: 'Recorder DEV-B',
        rssi: -50,
      );
      await c.connect(deviceB).timeout(const Duration(seconds: 5));
      await _until(
        () => c.connected && c.activeDevice?.id == 'DEV-B',
        reason: '应已连接到设备 B',
      );
      expect(c.shutdownMayNeedStop, isFalse);

      // 在设备 B 上启动并正常结束一次 App take：B 的锁存与停止确认不得
      // 覆盖或清空设备 A 尚未闭合的 App take 锁存。
      expect(await c.startRecord(), isTrue);
      await _until(() => c.recording, reason: '设备 B 的 App take 开始');
      await c.stopRecord();
      ble.emitStatus(0);
      await _until(
        () => !c.recording && !c.recordingPaused,
        reason: '设备 B 的 App take 停止确认',
      );
      expect(c.shutdownMayNeedStop, isFalse);

      final deviceA = ScannedDevice(
        id: 'DEV-A',
        name: 'Recorder DEV-A',
        rssi: -50,
      );
      ble.probeRecording = true;
      await c.connect(deviceA).timeout(const Duration(seconds: 5));
      await _until(
        () => c.connected && c.activeDevice?.id == 'DEV-A' && c.recording,
        reason: '切回设备 A 后设备信息仍证明该设备正在录音',
      );
      expect(c.info?.recordingKnown, isTrue);
      expect(c.info?.recording, isTrue);
      final shutdownBefore = c.shutdownMayNeedStop;

      final stopsBefore = ble.stopWrites;
      ble.emitStopStatusOnStop = true;
      final target = RecorderShutdownTarget(
        isRecordingOrPaused: () => c.shutdownMayNeedStop,
        stopRecord: c.stopRecord,
        disconnect: c.forceDisconnect,
        stopScan: c.stopScan,
        enterConnectingPhase: () => c.phase = AppPhase.connecting,
        isConnected: () => c.connected,
        changes: c,
        autoDeleteEnabled: () => c.autoDeleteDeviceRecordings,
        setAutoDeleteEnabled: (enabled) =>
            c.autoDeleteDeviceRecordings = enabled,
      );
      final coordinator = AppShutdownCoordinator(
        target: target,
        stopBridge: () async {},
        totalBudget: const Duration(milliseconds: 900),
        maxStopWait: const Duration(milliseconds: 300),
        stopCap: const Duration(milliseconds: 200),
        disconnectCap: const Duration(milliseconds: 150),
        bridgeCap: const Duration(milliseconds: 50),
        reserve: const Duration(milliseconds: 250),
      );
      final outcome = await coordinator.run();
      expect(
        ble.stopWrites - stopsBefore,
        1,
        reason: '退出协调器必须向仍可能保留 App take 的设备 A 写出一次 0x18/82 00',
      );
      expect(
        shutdownBefore,
        isTrue,
        reason: '切回仍在上报录音的设备 A 后，其未闭合的 App take 锁存必须恢复退出停止判定',
      );
      expect(outcome.wasRecordingOrPaused, isTrue);
      expect(outcome.stopRequested, isTrue);
      await _until(() => !c.recording && !c.recordingPaused);
      expect(c.shutdownMayNeedStop, isFalse);
    });

    test('被动断链后重连同一设备仍须保留退出停止判定', () async {
      final ble = _ScriptedBle()..probeRecording = false;
      final c = _makeController(ble);
      final fileId = _newFileId();
      await _beginLiveTake(c, ble, fileId, slices: const [0]);

      ble.emitConnection(false);
      await _until(() => !c.connected);
      ble.emitConnection(true);
      await _until(() => c.connected);

      expect(
        c.shutdownMayNeedStop,
        isTrue,
        reason: '重连同一设备后 App 发起的 take 仍可能开在设备端，退出必须发送停止命令',
      );
      final stopsBefore = ble.stopWrites;
      await c.stopRecord();
      expect(
        ble.stopWrites - stopsBefore,
        1,
        reason: '重连同一设备后停止命令必须写出一次 0x18/82 00',
      );
      ble.emitStatus(0);
      await _until(() => !c.recording && !c.recordingPaused);
      expect(c.shutdownMayNeedStop, isFalse);
    });

    test('绑定不匹配的实时活动文件在设备录音时不得清除退出停止判定', () async {
      final store = TakeIdentityStore(debugFile: _journalFile('bind_mismatch'));
      addTearDown(store.close);
      await store.load();
      final ble = _ScriptedBle()..probeRecording = false;
      final c = _makeController(ble, takeIdentityStore: store);
      final fileId = _newFileId();
      await _beginLiveTake(c, ble, fileId, slices: const [0]);
      final token = c.realtimeState.takeToken!;
      expect(token, greaterThan(0));

      final mismatchId = _newFileId();
      c.handleRealtimeStateForTesting(
        RealtimeStreamState(
          active: true,
          fileId: mismatchId,
          path: _root.exportPath(mismatchId),
          bytesReceived: 160,
          takeToken: token,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(c.recording, isTrue, reason: '设备仍在上报录音状态');
      expect(
        c.shutdownMayNeedStop,
        isTrue,
        reason: '绑定不匹配的实时活动文件清除 App take 时设备仍在录音，退出仍需停止',
      );
    });

    test('未绑定文件的实时完成在设备录音时不得清除退出停止判定', () async {
      final store = TakeIdentityStore(debugFile: _journalFile('unbound_done'));
      addTearDown(store.close);
      await store.load();
      final ble = _ScriptedBle()..probeRecording = false;
      final c = _makeController(ble, takeIdentityStore: store);
      expect(await c.startRecord(), isTrue);
      final token = store.takes
          .firstWhere((t) => t.owner == TakeOwner.app && t.token > 0)
          .token;
      expect(c.recording, isTrue);

      final unboundId = _newFileId();
      c.handleRealtimeStateForTesting(
        RealtimeStreamState(
          active: false,
          fileId: unboundId,
          path: _root.exportPath(unboundId),
          bytesReceived: 160,
          finalizeReason: 'done',
          takeToken: token,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(c.recording, isTrue, reason: '未绑定文件的完成帧不代表设备停止录音');
      expect(
        c.shutdownMayNeedStop,
        isTrue,
        reason: '未绑定 done 清除 App take 时设备仍在录音，退出仍需停止',
      );
    });
  });

  group('恢复写入窗口的待删候选与停止归属', () {
    test('恢复写入成功但确认门失效后待删候选仍须重新调度', () async {
      await _expectResumeAbortReschedulesDeletes(
        failWrite: false,
        reason: '恢复写入成功但确认门失效后，待删候选必须重新调度退役',
      );
    });

    test('恢复开始写入失败后待删候选仍须重新调度', () async {
      await _expectResumeAbortReschedulesDeletes(
        failWrite: true,
        reason: '恢复开始写入失败后，待删候选必须重新调度退役',
      );
    });

    test('恢复等待实时流重新挂载期间收到停止帧后待删候选仍须重新调度', () async {
      final ble = _ScriptedBle()
        ..probeRecording = false
        ..respondToEncryptHandshake = true
        ..respondKeyedHeads = true;
      final c = _makeController(
        ble,
        deviceDeleteFlushDelay: const Duration(milliseconds: 10),
        deviceDeleteRetryDelays: const [Duration(milliseconds: 20)],
      );
      addTearDown(ble.releaseRealtimeStartWrite);
      expect(await c.establishEncryptSession(), isTrue);
      final fileId = _newFileId();
      await _beginLiveTake(c, ble, fileId, slices: const []);
      await _until(
        () => _root.fileKeysFile.existsSync(),
        timeout: const Duration(seconds: 2),
        reason: '实时流已处理文件密钥帧，恢复路径会重写实时开始命令',
      );
      await c.pauseRecord();
      await _until(() => c.recordingPaused, reason: '暂停态已建立');
      final pendingId = _newFileId();
      final pendingPath = _root.exportPath(pendingId);
      Directory(p.dirname(pendingPath)).createSync(recursive: true);
      File(pendingPath).writeAsBytesSync(const [1], flush: true);
      c.files = [];
      c.seedPendingDeviceDeleteForTesting(
        fileId: pendingId,
        opusPath: pendingPath,
        deleteWritten: true,
      );
      expect(c.pendingDeviceDeleteCount, 1);
      ble.answerListRequests = false;

      ble.armRealtimeStartHold();
      final resume = c.resumeRecord();
      await ble.realtimeStartEntered.timeout(const Duration(seconds: 3));
      ble.emitStatus(0);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      ble.releaseRealtimeStartWrite();
      await resume;
      await _until(
        () => c.pendingDeviceDeleteCount == 0,
        timeout: const Duration(seconds: 1),
        reason: '恢复等待实时流重挂期间收到停止帧后，待删候选必须重新调度退役',
      );
      expect(
        c.deviceDeleteStatusForFileId(pendingId)?.reason,
        DeviceDeleteReason.listTimeout,
      );
      expect(ble.deleteCount(pendingId), 0);
    });

    test('并发停止时恢复开始写入失败不得丢弃停止中的 App take 归属', () async {
      final store = TakeIdentityStore(
        debugFile: _journalFile('resume_stop_failure'),
      );
      addTearDown(store.close);
      await store.load();
      final ble = _ScriptedBle()..probeRecording = false;
      final c = _makeController(ble, takeIdentityStore: store);
      addTearDown(ble.releaseStartWrite);
      addTearDown(ble.releaseStopWrite);
      final fileId = _newFileId();
      await _beginLiveTake(c, ble, fileId, slices: const [0]);
      final token = c.realtimeState.takeToken!;
      final path = c.realtimeState.path ?? _root.exportPath(fileId);
      final bytes = c.realtimeState.bytesReceived;
      await c.pauseRecord();
      ble.emitStatus(2);
      await _until(() => c.recordingPaused);
      c.handleRealtimeStateForTesting(
        RealtimeStreamState(
          active: false,
          fileId: fileId,
          path: path,
          bytesReceived: bytes,
          finalizeReason: 'recording_paused',
          takeToken: token,
        ),
      );
      await _until(
        () => c.recordingPaused && c.activeTakeStartedAt == null,
        reason: '长暂停终态释放内存中的 App take',
      );

      ble.armNextStartHold();
      ble.armNextStopHold();
      final resume = c.resumeRecord();
      await ble.startWriteEntered.timeout(const Duration(seconds: 3));
      final stop = c.stopRecord();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      ble.releaseStartWrite(fail: true);
      await ble.stopWriteEntered.timeout(const Duration(seconds: 3));
      ble.releaseStopWrite(fail: true);
      await resume;
      await stop;
      await Future<void>.delayed(const Duration(milliseconds: 40));

      final activeStartedAt = c.activeTakeStartedAt;
      final phaseAfterFailure = store.identityForToken(token)?.phase;
      final pausedAfterFailure = c.recordingPaused;
      final shutdownAfterFailure = c.shutdownMayNeedStop;

      expect(
        activeStartedAt,
        isNotNull,
        reason: '并发停止期间恢复写入失败不得丢弃仍处于停止流程中的 App take',
      );
      expect(
        phaseAfterFailure,
        TakePhase.paused,
        reason: '停止写入失败回滚后身份应回到 paused，而不是永久停留在 stopping',
      );
      expect(pausedAfterFailure, isTrue);
      expect(shutdownAfterFailure, isTrue);

      // 归属保留后，下一次停止应可正常发出一次 00 并在停止确认后清理锁存。
      final stopsBefore = ble.stopWrites;
      await c.stopRecord();
      expect(
        ble.stopWrites - stopsBefore,
        1,
        reason: '恢复出的 App take 必须仍可被正常停止',
      );
      ble.emitStatus(0);
      await _until(() => !c.recording && !c.recordingPaused);
      expect(c.shutdownMayNeedStop, isFalse);
    });

    test('恢复写入失败且未进入停止时不得留下孤立的正向身份', () async {
      final store = TakeIdentityStore(
        debugFile: _journalFile('resume_fail_cleanup'),
      );
      addTearDown(store.close);
      await store.load();
      final ble = _ScriptedBle()..probeRecording = false;
      final c = _makeController(ble, takeIdentityStore: store);
      addTearDown(ble.releaseStartWrite);
      final fileId = _newFileId();
      await _beginLiveTake(c, ble, fileId, slices: const [0]);
      final token = c.realtimeState.takeToken!;
      final path = c.realtimeState.path ?? _root.exportPath(fileId);
      final bytes = c.realtimeState.bytesReceived;
      await c.pauseRecord();
      ble.emitStatus(2);
      await _until(() => c.recordingPaused);
      c.handleRealtimeStateForTesting(
        RealtimeStreamState(
          active: false,
          fileId: fileId,
          path: path,
          bytesReceived: bytes,
          finalizeReason: 'recording_paused',
          takeToken: token,
        ),
      );
      await _until(
        () => c.recordingPaused && c.activeTakeStartedAt == null,
        reason: '长暂停终态释放内存中的 App take',
      );

      ble.armNextStartHold();
      final resume = c.resumeRecord();
      await ble.startWriteEntered.timeout(const Duration(seconds: 3));
      ble.releaseStartWrite(fail: true);
      await resume;
      await Future<void>.delayed(const Duration(milliseconds: 40));

      expect(
        c.activeTakeStartedAt,
        isNull,
        reason: '没有并发停止时，失败的恢复不得把临时重建的 take 留成活动状态',
      );
      expect(
        store.identityForToken(token)?.phase,
        TakePhase.paused,
        reason: '失败的恢复不得破坏原暂停身份，也不得遗留孤立的 starting 身份',
      );
      expect(c.recordingPaused, isTrue);
      expect(c.shutdownMayNeedStop, isTrue);
    });
  });

  group('实时转写 final 的 take 归属', () {
    test('新 take 尚未绑定文件时旧 take 的合法 final 仍应落库', () async {
      final store = TakeIdentityStore(debugFile: _journalFile('asr_unbound'));
      addTearDown(store.close);
      await store.load();
      final ble = _ScriptedBle()..probeRecording = false;
      final asr = _RecordingAsr();
      final c = _makeController(ble, takeIdentityStore: store, asrService: asr);
      await c.setAsrEnabled(true);
      expect(c.asrEnabled, isTrue);

      final fileId = _newFileId();
      await _beginLiveTake(c, ble, fileId, slices: const [0]);
      final oldToken = c.realtimeState.takeToken!;
      expect(oldToken, greaterThan(0));

      await _finishAppTake(c, ble);
      await _until(
        () => c.activeTakeStartedAt == null,
        reason: '上一 take 完成后释放 App take',
      );

      await c.startRecord();
      // 新 take 尚未收到 1A06，未绑定任何文件。
      expect(c.activeTakeStartedAt, isNotNull);
      asr.emit(
        AsrEvent(
          type: 'final',
          takeToken: oldToken,
          fileId: fileId,
          text: '旧 take 的合法转写',
        ),
      );
      await _until(
        () => c.transcriptsByFileId[fileId] == '旧 take 的合法转写',
        timeout: const Duration(seconds: 2),
        reason: '新 take 未绑定文件时，旧 take 指向其自身文件的 final 必须落库',
      );
      expect(c.asrFinalTokenFor(fileId), oldToken);
    });

    test('新 take 绑定复用文件后及结束后旧 final 都不得覆盖新转写', () async {
      final store = TakeIdentityStore(debugFile: _journalFile('asr_reuse'));
      addTearDown(store.close);
      await store.load();
      final ble = _ScriptedBle()..probeRecording = false;
      final asr = _RecordingAsr();
      final c = _makeController(ble, takeIdentityStore: store, asrService: asr);
      await c.setAsrEnabled(true);
      final fileId = _newFileId();

      await _beginLiveTake(c, ble, fileId, slices: const [0]);
      final oldToken = c.realtimeState.takeToken!;
      asr.emit(
        AsrEvent(
          type: 'final',
          takeToken: oldToken,
          fileId: fileId,
          text: '旧 take 首次转写',
        ),
      );
      await _until(
        () => c.transcriptsByFileId[fileId] == '旧 take 首次转写',
        reason: '旧 take 的 final 先落库',
      );
      expect(c.asrFinalTokenFor(fileId), oldToken);

      await _finishAppTake(c, ble);
      await _until(() => c.activeTakeStartedAt == null);

      expect(await c.startRecord(), isTrue);
      ble.emitRecordStatus(fileId);
      await _until(
        () =>
            c.realtimeState.active &&
            c.realtimeState.fileId == fileId &&
            c.realtimeState.takeToken != null &&
            c.realtimeState.takeToken != oldToken,
        timeout: const Duration(seconds: 2),
        reason: '新 take 绑定同一文件并为新 token 开启实时流',
      );
      final newToken = c.realtimeState.takeToken!;
      expect(newToken, greaterThan(oldToken));
      ble.emitSlice(0);
      await _until(() => c.realtimeState.bytesReceived == 160);

      asr.emit(
        AsrEvent(
          type: 'final',
          takeToken: newToken,
          fileId: fileId,
          text: '新 take 转写',
        ),
      );
      await _until(
        () => c.transcriptsByFileId[fileId] == '新 take 转写',
        reason: '新 take 的 final 覆盖为当前转写',
      );
      expect(c.asrFinalTokenFor(fileId), newToken);

      // 新 take 仍活动时迟到的旧 final 不得覆盖。
      asr.emit(
        AsrEvent(
          type: 'final',
          takeToken: oldToken,
          fileId: fileId,
          text: '旧 take 迟到一',
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(c.transcriptsByFileId[fileId], '新 take 转写');
      expect(c.asrFinalTokenFor(fileId), newToken);

      await _finishAppTake(c, ble);
      await _until(() => c.activeTakeStartedAt == null);

      // 新 take 已结束，旧 take 的 final 才迟到。
      asr.emit(
        AsrEvent(
          type: 'final',
          takeToken: oldToken,
          fileId: fileId,
          text: '旧 take 迟到二',
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(
        c.transcriptsByFileId[fileId],
        '新 take 转写',
        reason: '新 take 结束后，复用 fileId 的旧 final 仍不得覆盖当前转写',
      );
      expect(
        c.asrFinalTokenFor(fileId),
        newToken,
        reason: '落库 token 必须保持新 take',
      );
    });

    test('身份台账在时钟冻结或回拨时仍按 token 新旧排序', () async {
      final journal = _journalFile('order');
      final store = TakeIdentityStore(debugFile: journal);
      addTearDown(store.close);
      await store.load();
      final t0 = DateTime(2026, 1, 1, 12);
      final fileA = 1888000001;
      final fileResumableA = 1888000002;
      final fileResumableB = 1888000003;
      final fileDevice = 1888000004;
      final fileFrozen = 1888000005;

      TakeIdentity make({
        required int token,
        required int? fileId,
        required TakeOwner owner,
        required TakePhase phase,
        required DateTime updatedAt,
      }) => TakeIdentity(
        token: token,
        fileId: fileId,
        owner: owner,
        phase: phase,
        startedAt: t0,
        updatedAt: updatedAt,
        liveObserved: phase == TakePhase.live,
      );

      // 时钟回拨：较新的 App token 的 updatedAt 反而更早。
      expect(
        store.record(
          make(
            token: 5001,
            fileId: fileA,
            owner: TakeOwner.app,
            phase: TakePhase.finalized,
            updatedAt: t0,
          ),
        ),
        isTrue,
      );
      expect(
        store.record(
          make(
            token: 5002,
            fileId: fileA,
            owner: TakeOwner.app,
            phase: TakePhase.finalized,
            updatedAt: t0.subtract(const Duration(hours: 1)),
          ),
        ),
        isTrue,
      );
      expect(
        store.identityForFile(fileA)?.token,
        5002,
        reason: '同一文件的新旧归属必须按 token 而非墙钟时间判断',
      );
      expect(
        store.takes.where((t) => t.fileId == fileA).first.token,
        5002,
        reason: '台账列表应按 token 新旧排序',
      );

      // 可恢复 App take：更新 token 即使 updatedAt 更早也优先。
      expect(
        store.record(
          make(
            token: 6001,
            fileId: fileResumableA,
            owner: TakeOwner.app,
            phase: TakePhase.live,
            updatedAt: t0.add(const Duration(hours: 1)),
          ),
        ),
        isTrue,
      );
      expect(
        store.record(
          make(
            token: 6002,
            fileId: fileResumableB,
            owner: TakeOwner.app,
            phase: TakePhase.live,
            updatedAt: t0,
          ),
        ),
        isTrue,
      );
      expect(
        store.latestResumableAppTake()?.token,
        6002,
        reason: '最新可恢复 App take 必须按 token 新旧选择',
      );

      // 设备负向 token：数值更小（更负）的才是更新的。
      expect(
        store.record(
          make(
            token: -1,
            fileId: fileDevice,
            owner: TakeOwner.device,
            phase: TakePhase.finalized,
            updatedAt: t0.add(const Duration(hours: 1)),
          ),
        ),
        isTrue,
      );
      expect(
        store.record(
          make(
            token: -2,
            fileId: fileDevice,
            owner: TakeOwner.device,
            phase: TakePhase.finalized,
            updatedAt: t0,
          ),
        ),
        isTrue,
      );
      expect(
        store.identityForFile(fileDevice)?.token,
        -2,
        reason: '设备负向 token 的新旧归属不能由回拨的墙钟决定',
      );

      // 冻结时钟：相同 updatedAt 下仍按 token 区分新旧。
      expect(
        store.record(
          make(
            token: 7001,
            fileId: fileFrozen,
            owner: TakeOwner.app,
            phase: TakePhase.finalized,
            updatedAt: t0,
          ),
        ),
        isTrue,
      );
      expect(
        store.record(
          make(
            token: 7002,
            fileId: fileFrozen,
            owner: TakeOwner.app,
            phase: TakePhase.finalized,
            updatedAt: t0,
          ),
        ),
        isTrue,
      );
      expect(
        store.identityForFile(fileFrozen)?.token,
        7002,
        reason: '冻结时钟产生相同时间戳时，较新的 token 必须胜出',
      );

      await store.flush();

      final reloaded = TakeIdentityStore(debugFile: journal);
      addTearDown(reloaded.close);
      await reloaded.load();
      expect(
        reloaded.identityForFile(fileA)?.token,
        5002,
        reason: '持久化重载后归属排序不得被反转',
      );
      expect(reloaded.latestResumableAppTake()?.token, 6002);
      expect(reloaded.identityForFile(fileDevice)?.token, -2);
      expect(reloaded.identityForFile(fileFrozen)?.token, 7002);
    });
  });

  group('设备删除候选的确认与启动窗口', () {
    test('已写出删除但清单不再列出文件的候选应安全退役而非永久挂起', () async {
      final ble = _ScriptedBle()..probeRecording = false;
      final c = _makeController(
        ble,
        deviceDeleteFlushDelay: const Duration(milliseconds: 10),
        deviceDeleteRetryDelays: const [
          Duration(milliseconds: 20),
          Duration(milliseconds: 20),
          Duration(milliseconds: 20),
        ],
      );
      ble.deviceFiles.clear();
      c.files = [];
      final fileId = _newFileId();
      final path = _root.exportPath(fileId);
      Directory(p.dirname(path)).createSync(recursive: true);
      File(path).writeAsBytesSync(const [1], flush: true);

      c.seedPendingDeviceDeleteForTesting(
        fileId: fileId,
        opusPath: path,
        deleteWritten: true,
      );
      expect(c.pendingDeviceDeleteCount, 1);

      await c.retryPendingDeviceDeletes();
      await _until(
        () => c.pendingDeviceDeleteCount == 0,
        timeout: const Duration(seconds: 1),
        reason: '清单已不列出该文件时，已写出的删除候选不得永久 hold',
      );

      expect(ble.deleteTargets, isEmpty, reason: '安全退役不得再次写出 1A/10');
      final status = c.deviceDeleteStatusForFileId(fileId);
      expect(status, isNotNull, reason: '安全退役必须记录可读的决策快照，而不是静默消失');
      expect(
        status?.stage,
        DeviceDeleteStage.kept,
        reason: '没有设备清单证据时不得声称已删除，应记为保留',
      );
      expect(
        status?.reason,
        DeviceDeleteReason.listTimeout,
        reason: '缺少写入完成时间时按未确认清单证据安全退役',
      );
      expect(File(path).existsSync(), isTrue);

      c.exportedPaths = [path];
      final outcome = await c.deleteLocalExports([path]);
      expect(outcome.deleted, 1, reason: '候选退役后本地删除不得再被「设备端删除确认中」阻塞');
      expect(File(path).existsSync(), isFalse);
    });

    test('删除写入后清单变为空时自动删除应完成确认并允许删除本地副本', () async {
      final ble = _ScriptedBle()..probeRecording = false;
      final fixedNow = DateTime.now();
      final c = _makeController(
        ble,
        clock: () => fixedNow,
        deviceDeleteFlushDelay: const Duration(milliseconds: 20),
        deviceDeleteRetryDelays: const [
          Duration(milliseconds: 20),
          Duration(milliseconds: 20),
          Duration(milliseconds: 20),
        ],
      );
      final fileId = _newFileId();
      final takeToken = fixedNow.millisecondsSinceEpoch;
      expect(await c.startRecord(), isTrue);
      final path = _root.exportPath(fileId);
      Directory(p.dirname(path)).createSync(recursive: true);
      File(path).writeAsBytesSync(List<int>.filled(480, 0x11), flush: true);
      c.handleRealtimeStateForTesting(
        RealtimeStreamState(
          active: true,
          fileId: fileId,
          path: path,
          bytesReceived: 480,
          takeToken: takeToken,
        ),
      );
      ble.deviceFiles[fileId] = 3 * OfflineFileEntry.listUnitsPerFrame;
      await c.stopRecord();
      ble.emitStatus(0);
      await _until(() => !c.recording && !c.recordingPaused);
      await _until(
        () => c.files.any((entry) => entry.fileId == fileId),
        reason: '停止后的清单包含该文件',
      );
      c.files = [
        OfflineFileEntry(
          fileId: fileId,
          sizeBytes: 3 * OfflineFileEntry.listUnitsPerFrame,
        ),
      ];
      c.handleRealtimeStateForTesting(
        RealtimeStreamState(
          fileId: fileId,
          path: path,
          bytesReceived: 480,
          finalizeReason: 'done',
          takeToken: takeToken,
        ),
      );
      await _until(
        () => c.pendingDeviceDeleteCount == 1,
        reason: 'done 后产生自动删除候选',
      );
      await _until(() => ble.deleteCount(fileId) == 1, reason: '自动删除写出 1A/10');

      // 删除成功后设备清单不再列出该文件；后续确认面对的是空清单。
      expect(ble.deviceFiles.containsKey(fileId), isFalse);
      c.files = [];

      await _until(
        () => c.pendingDeviceDeleteCount == 0,
        timeout: const Duration(seconds: 2),
        reason: '删除已写出且 fresh 清单不再列出该文件时，应完成确认而不是永久 hold',
      );
      expect(ble.deleteCount(fileId), 1, reason: '确认阶段不得重复写出删除帧');
      expect(File(path).existsSync(), isTrue);
      expect(File(path).lengthSync(), 480);
      final status = c.deviceDeleteStatusForFileId(fileId);
      expect(status?.stage, DeviceDeleteStage.deleted);
      expect(status?.reason, DeviceDeleteReason.confirmed);
      c.exportedPaths = [path];
      final outcome = await c.deleteLocalExports([path]);
      expect(outcome.deleted, 1);
      expect(File(path).existsSync(), isFalse);
    });

    test('探针超时的开始命令写入窗口内并发删除流程不得写出删除帧', () async {
      final ble = _ScriptedBle()..probeRecording = false;
      final fixedNow = DateTime.now();
      final c = _makeController(
        ble,
        clock: () => fixedNow,
        deviceStartProbeTimeout: const Duration(milliseconds: 60),
        deviceDeleteFlushDelay: const Duration(seconds: 5),
        deviceDeleteRetryDelays: const [Duration(milliseconds: 50)],
      );
      final fileId = _newFileId();
      final takeToken = fixedNow.millisecondsSinceEpoch;
      expect(await c.startRecord(), isTrue);
      final path = _root.exportPath(fileId);
      Directory(p.dirname(path)).createSync(recursive: true);
      File(path).writeAsBytesSync(List<int>.filled(480, 0x11), flush: true);
      c.handleRealtimeStateForTesting(
        RealtimeStreamState(
          active: true,
          fileId: fileId,
          path: path,
          bytesReceived: 480,
          takeToken: takeToken,
        ),
      );
      ble.deviceFiles[fileId] = 3 * OfflineFileEntry.listUnitsPerFrame;
      await c.stopRecord();
      ble.emitStatus(0);
      await _until(() => !c.recording && !c.recordingPaused);
      await _until(
        () => c.files.any((entry) => entry.fileId == fileId),
        reason: '停止后的清单包含该文件',
      );
      c.files = [
        OfflineFileEntry(
          fileId: fileId,
          sizeBytes: 3 * OfflineFileEntry.listUnitsPerFrame,
        ),
      ];
      c.handleRealtimeStateForTesting(
        RealtimeStreamState(
          fileId: fileId,
          path: path,
          bytesReceived: 480,
          finalizeReason: 'done',
          takeToken: takeToken,
        ),
      );
      await _until(() => c.pendingDeviceDeleteCount == 1, reason: '准备待删除候选');

      // 第二次开始：探针没有应答（超时路径），并挂起 01 的写入。
      ble.probeRecording = null;
      addTearDown(ble.releaseStartWrite);
      ble.armNextStartHold();
      final start = c.startRecord();
      await ble.startWriteEntered.timeout(const Duration(seconds: 3));
      expect(c.recording, isFalse, reason: '01 写入仍挂起，尚未应用开始状态');

      final flush = c.retryPendingDeviceDeletes();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      ble.releaseStartWrite();
      expect(await start, isTrue);
      try {
        await flush.timeout(const Duration(seconds: 2));
      } catch (_) {
        // 结论由下面的写出记录断言，不让超时吞掉真正证据。
      }
      await Future<void>.delayed(const Duration(milliseconds: 120));

      expect(
        ble.deleteCount(fileId),
        0,
        reason: '探针超时后的 01 启动窗口内，并发删除流程不得写出 1A/10',
      );
      expect(c.recording, isTrue, reason: '开始命令本身应正常成功');
      expect(File(path).existsSync(), isTrue);
      final status = c.deviceDeleteStatusForFileId(fileId);
      expect(
        status?.stage == DeviceDeleteStage.deleted &&
            status?.reason == DeviceDeleteReason.confirmed,
        isFalse,
        reason: '开始窗口内不得把候选误确认删除',
      );
    });

    test('探针未知且设备可能有未闭合 take 时早退后自动删除必须重新调度', () async {
      final ble = _ScriptedBle()..probeRecording = false;
      final fixedNow = DateTime.now();
      final c = _makeController(
        ble,
        clock: () => fixedNow,
        deviceStartProbeTimeout: const Duration(milliseconds: 300),
        deviceDeleteFlushDelay: const Duration(milliseconds: 15),
        deviceDeleteRetryDelays: const [Duration(milliseconds: 15)],
        forceDeviceTakeMayBeOpen: true,
      );
      final fileId = _newFileId();
      final path = await _seedPendingDeleteCandidateWithoutManifest(
        c,
        ble,
        fileId,
        fixedNow,
      );
      // 清单缺失会让自动删除重试阶梯耗尽。
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(c.pendingDeviceDeleteCount, 1);
      expect(ble.deleteCount(fileId), 0);
      expect(
        c.deviceDeleteStatusForFileId(fileId)?.reason,
        DeviceDeleteReason.manifestPending,
      );

      ble.probeRecording = null;
      final probesBefore = ble.probeRequests;
      final start = c.startRecord();
      await _until(
        () => ble.probeRequests > probesBefore,
        timeout: const Duration(seconds: 1),
        reason: '开始探针请求已写出',
      );
      // 探针等待窗口内清单到达：这次重调度会被启动窗口吞掉。
      ble.deviceFiles[fileId] = 3 * OfflineFileEntry.listUnitsPerFrame;
      await c.listFiles();
      await _until(
        () => c.files.any((entry) => entry.fileId == fileId),
        timeout: const Duration(seconds: 1),
        reason: '探针等待期间的清单已完成并包含该文件',
      );
      expect(ble.deleteCount(fileId), 0);
      expect(await start, isFalse, reason: '探针超时且设备可能有未闭合 take 时应拒绝开始');

      await _until(
        () => ble.deleteCount(fileId) >= 1,
        timeout: const Duration(seconds: 2),
        reason: '探针早退后自动删除必须重新调度，不得因启动窗口吞掉清单触发而永久停滞',
      );
      await _until(
        () => c.pendingDeviceDeleteCount == 0,
        timeout: const Duration(seconds: 2),
        reason: '删除写出并得到清单确认后候选应清除',
      );
      expect(ble.deleteCount(fileId), 1, reason: '确认阶段不得重复写出删除帧');
      expect(File(path).existsSync(), isTrue, reason: '自动删除只删设备端，本地副本保留');
      final status = c.deviceDeleteStatusForFileId(fileId);
      expect(status?.stage, DeviceDeleteStage.deleted);
      expect(status?.reason, DeviceDeleteReason.confirmed);
    });

    test('探针确认设备已在录音而早退后待删候选应重新评估为设备忙', () async {
      final ble = _ScriptedBle()..probeRecording = false;
      final fixedNow = DateTime.now();
      final c = _makeController(
        ble,
        clock: () => fixedNow,
        deviceStartProbeTimeout: const Duration(milliseconds: 300),
        deviceDeleteFlushDelay: const Duration(milliseconds: 15),
        deviceDeleteRetryDelays: const [Duration(milliseconds: 15)],
      );
      final fileId = _newFileId();
      await _seedPendingDeleteCandidateWithoutManifest(
        c,
        ble,
        fileId,
        fixedNow,
      );
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(c.pendingDeviceDeleteCount, 1);
      expect(ble.deleteCount(fileId), 0);
      expect(
        c.deviceDeleteStatusForFileId(fileId)?.reason,
        DeviceDeleteReason.manifestPending,
      );

      ble.deviceFiles[fileId] = 3 * OfflineFileEntry.listUnitsPerFrame;
      ble.probeRecording = true;
      addTearDown(ble.releaseProbeHold);
      ble.armProbeHold();
      final start = c.startRecord();
      await ble.probeEntered.timeout(const Duration(seconds: 3));
      await c.listFiles();
      await _until(
        () => c.files.any((entry) => entry.fileId == fileId),
        timeout: const Duration(seconds: 1),
        reason: '探针等待期间的清单已完成并包含该文件',
      );
      expect(ble.deleteCount(fileId), 0);
      ble.releaseProbeHold();
      expect(await start, isFalse, reason: '探针确认设备正在录音时必须拒绝开始');
      await _until(
        () =>
            c.deviceDeleteStatusForFileId(fileId)?.reason ==
            DeviceDeleteReason.deviceBusy,
        timeout: const Duration(seconds: 1),
        reason: '早退后必须重新触发删除决策；清单已到达且设备在录音，状态不得停留在旧的 manifestPending',
      );
      expect(c.pendingDeviceDeleteCount, 1);
      expect(ble.deleteCount(fileId), 0, reason: '设备录音期间不得写出 1A/10');

      ble.emitStatus(0);
      await _until(() => !c.recording && !c.recordingPaused);
      await _until(
        () => ble.deleteCount(fileId) >= 1,
        timeout: const Duration(seconds: 2),
        reason: '设备停止后自动删除应继续并写出 1A/10',
      );
      await _until(
        () => c.pendingDeviceDeleteCount == 0,
        timeout: const Duration(seconds: 2),
      );
    });
  });

  group('转写库启动加载期间的本地变更', () {
    test('加载挂起期间删除本地录音后旧转写不得复活且无关历史保留', () async {
      final fileId = _newFileId();
      final otherId = _newFileId();
      final path = _root.exportPath(fileId);
      final otherPath = '/历史归档/保留的录音_$otherId.opus';
      Directory(p.dirname(path)).createSync(recursive: true);
      File(path).writeAsBytesSync(List<int>.filled(64, 7), flush: true);
      _writeTranscriptsJson(
        TranscriptStore.encode(
          byPath: {path: '说话人 1：待删除转写', otherPath: '说话人 1：合法历史'},
          byFileId: {fileId: '说话人 1：待删除转写', otherId: '说话人 1：合法历史'},
          aliasesByPath: {
            path: {'1': '待删别名'},
            otherPath: {'1': '历史别名'},
          },
          aliasesByFileId: {
            fileId: {'1': '待删别名'},
            otherId: {'1': '历史别名'},
          },
          metadata: {
            'file:$fileId': const TranscriptMetadata(
              provider: SttProvider.apple,
              sourceLanguage: 'zh-CN',
              revision: 1,
            ),
            'file:$otherId': const TranscriptMetadata(
              provider: SttProvider.apple,
              sourceLanguage: 'zh-CN',
              revision: 1,
            ),
          },
          translations: {
            'file:$fileId': const RecordingTranslation(
              text: 'delete me',
              sourceLanguage: 'zh-CN',
              targetLanguage: 'en-US',
              provider: SttProvider.apple,
              sourceRevision: 1,
            ),
            'file:$otherId': const RecordingTranslation(
              text: 'keep me',
              sourceLanguage: 'zh-CN',
              targetLanguage: 'en-US',
              provider: SttProvider.apple,
              sourceRevision: 1,
            ),
          },
        ),
      );

      final gate = Completer<void>();
      TranscriptStore.debugLoadGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
        TranscriptStore.debugLoadGate = null;
      });
      final c = _transcriptController();
      await _until(() => c.localLibraryLoaded, reason: '本地导出目录加载完成');
      c.exportedPaths = [path];

      final pending = c.deleteLocalExports([path]);
      await _waitUntilOrCap(
        () => !c.exportedPaths.contains(path),
        const Duration(milliseconds: 150),
      );
      gate.complete();
      final outcome = await pending;
      await c.transcriptsReady;
      await TranscriptStore.debugDrainPendingWrites();

      expect(outcome.deleted, 1);
      expect(File(path).existsSync(), isFalse);
      expect(
        c.transcriptsByPath.containsKey(path),
        isFalse,
        reason: '加载完成后的合并不得复活已删除录音的旧路径转写',
      );
      expect(
        c.transcriptsByFileId.containsKey(fileId),
        isFalse,
        reason: '加载完成后的合并不得复活已删除录音的文件级转写',
      );
      expect(c.speakerAliasesByPath[path] ?? const <String, String>{}, isEmpty);
      expect(
        c.speakerAliasesByFileId[fileId] ?? const <String, String>{},
        isEmpty,
      );

      expect(c.transcriptsByPath[otherPath], '说话人 1：合法历史');
      expect(c.transcriptsByFileId[otherId], '说话人 1：合法历史');
      expect(c.speakerAliasesByPath[otherPath], {'1': '历史别名'});

      final disk = jsonDecode(
        await _root.transcriptsFile.readAsString(),
      ) as Map<String, dynamic>;
      final byPath = disk['byPath'] as Map;
      final byFileId = disk['byFileId'] as Map;
      final aliasesByPath = disk['aliasesByPath'] as Map;
      final aliasesByFileId = disk['aliasesByFileId'] as Map;
      final metadata = disk['metadata'] as Map;
      final translations = disk['translations'] as Map;
      expect(byPath.containsKey(path), isFalse);
      expect(byFileId.containsKey('$fileId'), isFalse);
      expect(aliasesByPath.containsKey(path), isFalse);
      expect(aliasesByFileId.containsKey('$fileId'), isFalse);
      expect(metadata.containsKey('file:$fileId'), isFalse);
      expect(translations.containsKey('file:$fileId'), isFalse);
      expect(byPath[otherPath], '说话人 1：合法历史');
      expect(byFileId['$otherId'], '说话人 1：合法历史');
      expect(aliasesByPath[otherPath], {'1': '历史别名'});
      expect(metadata.containsKey('file:$otherId'), isTrue);
      expect(translations.containsKey('file:$otherId'), isTrue);
    });

    test('加载挂起期间重命名本地录音后旧路径转写不得复活且随文件迁移', () async {
      final fileId = _newFileId();
      final oldPath = _root.exportPath(fileId);
      final newPath = p.join(
        p.dirname(oldPath),
        ExportCatalog.renamedFileName(oldPath, '新周会'),
      );
      Directory(p.dirname(oldPath)).createSync(recursive: true);
      File(oldPath).writeAsBytesSync(List<int>.filled(64, 7), flush: true);
      _writeTranscriptsJson(
        TranscriptStore.encode(
          byPath: {oldPath: '说话人 1：旧路径转写'},
          byFileId: {fileId: '说话人 1：旧路径转写'},
          aliasesByPath: {
            oldPath: {'1': '旧别名'},
          },
          aliasesByFileId: {
            fileId: {'1': '旧别名'},
          },
        ),
      );

      final gate = Completer<void>();
      TranscriptStore.debugLoadGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
        TranscriptStore.debugLoadGate = null;
      });
      final c = _transcriptController();
      await _until(() => c.localLibraryLoaded, reason: '本地导出目录加载完成');
      c.exportedPaths = [oldPath];

      final pending = c.renameLocalExport(oldPath, '新周会');
      await _waitUntilOrCap(
        () => !File(oldPath).existsSync() && File(newPath).existsSync(),
        const Duration(milliseconds: 150),
      );
      gate.complete();
      final renamed = await pending;
      await c.transcriptsReady;
      await TranscriptStore.debugDrainPendingWrites();

      expect(renamed, newPath);
      expect(File(newPath).existsSync(), isTrue);
      expect(File(oldPath).existsSync(), isFalse);
      expect(
        c.transcriptsByPath.containsKey(oldPath),
        isFalse,
        reason: '重命名后的旧路径不得在加载合并中复活',
      );
      expect(
        c.transcriptsByPath[newPath],
        '说话人 1：旧路径转写',
        reason: '旧路径的历史转写应随重命名迁移到新路径',
      );
      expect(c.transcriptsByFileId[fileId], '说话人 1：旧路径转写');
      expect(c.speakerAliasesByPath.containsKey(oldPath), isFalse);
      expect(c.speakerAliasesByPath[newPath], {'1': '旧别名'});

      final disk = jsonDecode(
        await _root.transcriptsFile.readAsString(),
      ) as Map<String, dynamic>;
      final byPath = disk['byPath'] as Map;
      final aliasesByPath = disk['aliasesByPath'] as Map;
      expect(byPath.containsKey(oldPath), isFalse);
      expect(byPath[newPath], '说话人 1：旧路径转写');
      expect(aliasesByPath.containsKey(oldPath), isFalse);
      expect(aliasesByPath[newPath], {'1': '旧别名'});
    });

    test('加载挂起期间重置说话人别名后旧别名不得复活', () async {
      final fileId = _newFileId();
      final path = _root.exportPath(fileId);
      _writeTranscriptsJson(
        TranscriptStore.encode(
          byPath: {path: '说话人 1：你好'},
          byFileId: {fileId: '说话人 1：你好'},
          aliasesByPath: {
            path: {'1': '旧别名'},
          },
          aliasesByFileId: {
            fileId: {'1': '旧别名'},
          },
        ),
      );

      final gate = Completer<void>();
      TranscriptStore.debugLoadGate = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
        TranscriptStore.debugLoadGate = null;
      });
      final c = _transcriptController();
      // 启动期间已有可显示的内存转写；说话人别名尚未从磁盘加载。
      c.transcriptsByPath[path] = '说话人 1：你好';

      final pending = c.renameTranscriptSpeaker(path, '1', '说话人 1');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      gate.complete();
      await pending;
      await c.transcriptsReady;
      await TranscriptStore.debugDrainPendingWrites();

      expect(c.transcriptsByPath[path], '说话人 1：你好');
      expect(
        c.speakerAliasesByPath[path] ?? const <String, String>{},
        isEmpty,
        reason: '重置为默认称呼后，旧别名不得从磁盘加载中复活',
      );
      expect(
        c.speakerAliasesByFileId[fileId] ?? const <String, String>{},
        isEmpty,
        reason: '文件级别名也不得复活',
      );

      final disk = jsonDecode(
        await _root.transcriptsFile.readAsString(),
      ) as Map<String, dynamic>;
      final aliasesByPath = disk['aliasesByPath'] as Map;
      final aliasesByFileId = disk['aliasesByFileId'] as Map;
      expect((aliasesByPath[path] as Map?)?.containsKey('1') ?? false, isFalse);
      expect(
        (aliasesByFileId['$fileId'] as Map?)?.containsKey('1') ?? false,
        isFalse,
      );
      expect((disk['byPath'] as Map)[path], '说话人 1：你好');
    });
  });

  group('本地试音自检的开始超时', () {
    testWidgets('试音开始超时后在途启动迟到完成也不得发出开始命令或留下 take', (tester) async {
      final store = _GatedLoadStore(debugFile: _journalFile('self_test'));
      final ble = _ScriptedBle()..probeRecording = false;
      final c = RecorderController(
        loadPersistedState: false,
        ble: ble,
        takeIdentityStore: store,
        opusSampleProbe: (_) async => OpusSampleVerdict.ok,
        deviceStartProbeTimeout: const Duration(milliseconds: 60),
        deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
        fileListQuietWindow: const Duration(milliseconds: 15),
        fileListPageTimeout: const Duration(milliseconds: 300),
        fileListRunTimeout: const Duration(seconds: 2),
        audioProfileSink: (_) async {},
      );
      c.encryptReady = true;
      c.connected = true;
      c.phase = AppPhase.ready;
      c.activeDevice = ScannedDevice(
        id: 'DEV-A',
        name: 'Recorder DEV-A',
        rssi: -50,
      );
      addTearDown(() {
        if (!store.loadGate.isCompleted) store.loadGate.complete();
        c.dispose();
        unawaited(ble.dispose());
      });

      c.startSelfTest();
      await tester.pump();
      expect(
        c.selfTestState.value.phase,
        SelfTestPhase.starting,
        reason: '试音启动受设置加载门控，尚未开始',
      );
      expect(ble.startWrites, 0);

      for (var i = 0; i < 13; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(c.selfTestState.value.phase, SelfTestPhase.failed);
      expect(c.selfTestState.value.failure, SelfTestFailure.startTimeout);

      // 让被门控的在途启动继续完成；它必须发现自己已被超时取消。
      store.loadGate.complete();
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      final startWrites = ble.startWrites;
      final recording = c.recording;
      final activeStartedAt = c.activeTakeStartedAt;
      final appTokens = store.takes
          .where((t) => t.owner == TakeOwner.app && t.token > 0)
          .map((t) => t.token)
          .toList();
      final phase = c.selfTestState.value.phase;
      final failure = c.selfTestState.value.failure;
      c.dispose();
      await store.close();

      expect(startWrites, 0, reason: '试音已超时后，迟到的在途启动不得再写出 0x18/82 01');
      expect(recording, isFalse, reason: '迟到的启动不得把 App 留在录音状态');
      expect(activeStartedAt, isNull, reason: '迟到的启动不得留下无人持有的 App take');
      expect(appTokens, isEmpty, reason: '迟到的启动不得铸造并登记 App take token');
      expect(phase, SelfTestPhase.failed);
      expect(failure, SelfTestFailure.startTimeout);
    });

    testWidgets('试音开始超时后立即重新试音不得撤销旧尝试的取消', (tester) async {
      final store = _GatedLoadStore(debugFile: _journalFile('self_test_retry'));
      final ble = _ScriptedBle()..probeRecording = false;
      final asr = _RecordingAsr();
      final c = RecorderController(
        loadPersistedState: false,
        ble: ble,
        takeIdentityStore: store,
        asrService: asr,
        opusSampleProbe: (_) async => OpusSampleVerdict.ok,
        deviceStartProbeTimeout: const Duration(milliseconds: 60),
        deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
        fileListQuietWindow: const Duration(milliseconds: 15),
        fileListPageTimeout: const Duration(milliseconds: 300),
        fileListRunTimeout: const Duration(seconds: 2),
        audioProfileSink: (_) async {},
      );
      c.encryptReady = true;
      c.connected = true;
      c.phase = AppPhase.ready;
      c.activeDevice = ScannedDevice(
        id: 'DEV-A',
        name: 'Recorder DEV-A',
        rssi: -50,
      );
      addTearDown(() {
        if (!store.loadGate.isCompleted) store.loadGate.complete();
        c.dispose();
        unawaited(ble.dispose());
      });

      final first = c.startSelfTest();
      await tester.pump();
      expect(c.selfTestState.value.phase, SelfTestPhase.starting);
      expect(ble.startWrites, 0);
      for (var i = 0; i < 13; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(c.selfTestState.value.phase, SelfTestPhase.failed);
      expect(c.selfTestState.value.failure, SelfTestFailure.startTimeout);

      // 旧启动仍在途时立刻重新试音：新尝试不得清空旧尝试的取消标记。
      final second = c.startSelfTest();
      await tester.pump();
      expect(ble.startWrites, 0);

      store.loadGate.complete();
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await first;
      await second;

      final startWritesAfterRetry = ble.startWrites;
      final recordingAfterRetry = c.recording;
      final activeStartedAt = c.activeTakeStartedAt;
      final phaseAfterRetry = c.selfTestState.value.phase;
      final asrStarts = List<int>.of(asr.startTakeTokens);
      final positiveAppTokens = store.takes
          .where((t) => t.owner == TakeOwner.app && t.token > 0)
          .map((t) => t.token)
          .toList();
      // 立即重试若被允许并成功开始，必须由当前试音持有该 take；
      // 否则旧尝试迟到完成不得写出 01。两种情况都不允许留下无人持有 take。
      final retryOwnsNewTake =
          startWritesAfterRetry == 1 &&
          recordingAfterRetry &&
          activeStartedAt != null &&
          phaseAfterRetry == SelfTestPhase.waiting;
      var startWritesAfterThird = startWritesAfterRetry;
      var recordingAfterThird = recordingAfterRetry;
      var phaseAfterThird = phaseAfterRetry;
      if (!retryOwnsNewTake) {
        // 旧尝试结束后，新一轮试音必须恢复可用。
        final third = c.startSelfTest();
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        await third;
        startWritesAfterThird = ble.startWrites;
        recordingAfterThird = c.recording;
        phaseAfterThird = c.selfTestState.value.phase;
      }
      c.dispose();
      await tester.pump(const Duration(seconds: 3));
      await store.close();

      expect(
        retryOwnsNewTake || startWritesAfterRetry == 0,
        isTrue,
        reason:
            '超时后立即重新试音不得撤销旧在途启动的取消：旧尝试迟到完成不得在试音已失败时写出 0x18/82 01 或留下无人持有 take',
      );
      if (retryOwnsNewTake) {
        expect(positiveAppTokens, isNotEmpty, reason: '成功重试必须登记新的 App take 身份');
      } else {
        expect(recordingAfterRetry, isFalse);
        expect(activeStartedAt, isNull);
        expect(positiveAppTokens, isEmpty);
        expect(asrStarts, isEmpty);
        expect(startWritesAfterThird, 1, reason: '旧尝试结束后重新试音应能正常发出开始命令');
        expect(recordingAfterThird, isTrue);
        expect(phaseAfterThird, SelfTestPhase.waiting);
      }
    });

    testWidgets('设置加载挂起时自检超时不得丢失待删候选的重排', (tester) async {
      final store = _GatedLoadStore(
        debugFile: _journalFile('self_test_delete_gate'),
      );
      final ble = _ScriptedBle()..probeRecording = false;
      final c = RecorderController(
        loadPersistedState: false,
        ble: ble,
        takeIdentityStore: store,
        opusSampleProbe: (_) async => OpusSampleVerdict.ok,
        deviceStartProbeTimeout: const Duration(milliseconds: 60),
        deviceDeleteFlushDelay: const Duration(milliseconds: 10),
        deviceDeleteRetryDelays: const [Duration(milliseconds: 20)],
        deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
        fileListQuietWindow: const Duration(milliseconds: 15),
        fileListPageTimeout: const Duration(milliseconds: 300),
        fileListRunTimeout: const Duration(seconds: 2),
        audioProfileSink: (_) async {},
      );
      c.encryptReady = true;
      c.connected = true;
      c.phase = AppPhase.ready;
      c.activeDevice = ScannedDevice(
        id: 'DEV-A',
        name: 'Recorder DEV-A',
        rssi: -50,
      );
      addTearDown(() {
        if (!store.loadGate.isCompleted) store.loadGate.complete();
        c.dispose();
        unawaited(ble.dispose());
      });
      final pendingId = _newFileId();
      c.seedPendingDeviceDeleteForTesting(
        fileId: pendingId,
        opusPath: _root.exportPath(pendingId),
        deleteWritten: true,
      );
      expect(c.pendingDeviceDeleteCount, 1);

      final start = c.startSelfTest();
      await tester.pump();
      expect(c.selfTestState.value.phase, SelfTestPhase.starting);
      // 设置尚未加载时完成一次清单：它的重排会被启动在途标志吞掉。
      final list = c.listFiles();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await list;
      expect(c.pendingDeviceDeleteCount, 1);
      expect(c.deviceDeleteStatusForFileId(pendingId), isNull);

      for (var i = 0; i < 13; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(c.selfTestState.value.phase, SelfTestPhase.failed);
      expect(c.selfTestState.value.failure, SelfTestFailure.startTimeout);

      store.loadGate.complete();
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await start;

      final pendingAfter = c.pendingDeviceDeleteCount;
      final statusAfter = c.deviceDeleteStatusForFileId(pendingId);
      final deleteCountAfter = ble.deleteCount(pendingId);
      final startWritesAfter = ble.startWrites;
      c.dispose();
      await tester.pump(const Duration(seconds: 3));
      await store.close();

      expect(pendingAfter, 0, reason: '设置加载挂起导致自检超时早退后，被启动窗口吞掉重排的待删候选必须重新调度退役');
      expect(statusAfter?.stage, DeviceDeleteStage.kept);
      expect(
        statusAfter?.reason,
        DeviceDeleteReason.fileIdReused,
        reason: '合成候选无日志身份时应按身份不再匹配安全退役',
      );
      expect(deleteCountAfter, 0);
      expect(startWritesAfter, 0);
    });

    testWidgets('自检开始命令成功后超时取消并等待停止确认时待删候选必须重新调度', (tester) async {
      final ble = _ScriptedBle()..probeRecording = null;
      final c = RecorderController(
        loadPersistedState: false,
        ble: ble,
        opusSampleProbe: (_) async => OpusSampleVerdict.ok,
        deviceStartProbeTimeout: const Duration(seconds: 20),
        deviceDeleteFlushDelay: const Duration(milliseconds: 10),
        deviceDeleteRetryDelays: const [Duration(milliseconds: 20)],
        deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
        fileListQuietWindow: const Duration(milliseconds: 15),
        fileListPageTimeout: const Duration(milliseconds: 300),
        fileListRunTimeout: const Duration(seconds: 2),
        audioProfileSink: (_) async {},
      );
      c.encryptReady = true;
      c.connected = true;
      c.phase = AppPhase.ready;
      c.activeDevice = ScannedDevice(
        id: 'DEV-A',
        name: 'Recorder DEV-A',
        rssi: -50,
      );
      addTearDown(() {
        c.dispose();
        unawaited(ble.dispose());
      });
      final pendingId = _newFileId();
      c.files = [];
      c.seedPendingDeviceDeleteForTesting(
        fileId: pendingId,
        opusPath: _root.exportPath(pendingId),
        deleteWritten: true,
      );
      expect(c.pendingDeviceDeleteCount, 1);
      // 不让任何后续清单以「无关触发」的身份掩盖窗口内被吞掉的重排。
      ble.answerListRequests = false;

      final start = c.startSelfTest();
      await tester.pump();
      expect(ble.probeRequests, 1);
      for (var i = 0; i < 11; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(ble.startWrites, 0);
      ble.armNextStartHold();
      ble.armNextStopHold();
      ble.emitDeviceInfo(false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(ble.startWrites, 1, reason: '试音开始命令已进入写入');
      await tester.pump(const Duration(seconds: 1));
      expect(c.selfTestState.value.phase, SelfTestPhase.failed);
      expect(c.selfTestState.value.failure, SelfTestFailure.startTimeout);

      // 放行 01：超时已取消该尝试，控制器应立即停止已发出的 take。
      ble.releaseStartWrite();
      for (var i = 0; i < 20 && ble.stopWrites == 0; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(ble.stopWrites, 1, reason: '超时取消后必须写出停止命令');
      // 00 仍在途时收到停止确认：它的重排会被自检启动窗口吞掉。
      ble.emitStatus(0);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(c.pendingDeviceDeleteCount, 1);
      expect(c.deviceDeleteStatusForFileId(pendingId), isNull);
      ble.releaseStopWrite();
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await start;

      final pendingAfter = c.pendingDeviceDeleteCount;
      final statusAfter = c.deviceDeleteStatusForFileId(pendingId);
      final deleteCountAfter = ble.deleteCount(pendingId);
      final stopsAfter = ble.stopWrites;
      c.dispose();
      await tester.pump(const Duration(seconds: 3));

      expect(pendingAfter, 0, reason: '自检 01 成功后取消并等待停止确认时，被窗口吞掉的待删候选重排必须补偿');
      expect(statusAfter?.stage, DeviceDeleteStage.kept);
      expect(statusAfter?.reason, DeviceDeleteReason.listTimeout);
      expect(deleteCountAfter, 0);
      expect(stopsAfter, 1);
    });
  });
}

// ── 隔离与脚手架 ──────────────────────────────────────────────────────────

void _resetDisk() {
  try {
    final appDir = Directory(p.join(_root.root.path, 'AnkerRecorder'));
    if (appDir.existsSync()) appDir.deleteSync(recursive: true);
  } catch (_) {}
  try {
    final settingsDir = _settingsFile.parent;
    if (settingsDir.existsSync()) settingsDir.deleteSync(recursive: true);
    settingsDir.createSync(recursive: true);
  } catch (_) {}
  try {
    for (final entity in _root.root.listSync()) {
      if (entity is File && p.basename(entity.path).startsWith('journal_')) {
        try {
          entity.deleteSync();
        } catch (_) {}
      }
    }
  } catch (_) {}
}

File _journalFile(String name) =>
    File(p.join(_root.root.path, 'journal_${name}_${_fileIdCounter++}.json'));

void _writeTranscriptsJson(Map<String, dynamic> data) {
  final file = _root.transcriptsFile;
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(jsonEncode(data), flush: true);
}

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 5000 + _fileIdCounter++;
}

RecorderController _makeController(
  _ScriptedBle ble, {
  TakeIdentityStore? takeIdentityStore,
  AsrService? asrService,
  DateTime Function()? clock,
  Duration deviceStartProbeTimeout = const Duration(milliseconds: 60),
  Duration deviceDeleteFlushDelay = const Duration(milliseconds: 20),
  List<Duration> deviceDeleteRetryDelays = const [
    Duration(milliseconds: 30),
    Duration(milliseconds: 30),
  ],
  Duration deviceDeletePreStartWait = const Duration(milliseconds: 300),
  Future<OpusSampleVerdict> Function(String path)? opusSampleProbe,
  bool forceDeviceTakeMayBeOpen = false,
}) {
  final c = _TestController(
    ble: ble,
    loadPersistedState: false,
    takeIdentityStore: takeIdentityStore,
    asrService: asrService,
    clock: clock,
    opusSampleProbe: opusSampleProbe ?? (_) async => OpusSampleVerdict.ok,
    deviceStartProbeTimeout: deviceStartProbeTimeout,
    deviceDeleteFlushDelay: deviceDeleteFlushDelay,
    deviceDeleteRetryDelays: deviceDeleteRetryDelays,
    deviceDeletePreStartWait: deviceDeletePreStartWait,
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 15),
    fileListPageTimeout: const Duration(milliseconds: 300),
    fileListRunTimeout: const Duration(seconds: 2),
    audioProfileSink: (_) async {},
    forceUnknownTake: forceDeviceTakeMayBeOpen,
  );
  c.encryptReady = true;
  c.connected = true;
  c.phase = AppPhase.ready;
  c.activeDevice = ScannedDevice(
    id: 'DEV-A',
    name: 'Recorder DEV-A',
    rssi: -50,
  );
  c.autoRealtime = false;
  // LIFO：先释放控制器订阅，再关闭假 BLE 的广播流。
  addTearDown(ble.dispose);
  addTearDown(c.dispose);
  return c;
}

RecorderController _transcriptController() {
  final ble = _ScriptedBle(connectedFlag: false);
  addTearDown(ble.dispose);
  final c = _QuietController(
    ble: ble,
    loadPersistedState: true,
    persistedDeviceLoader: () async => (bound: false, device: null, info: null),
    audioProfileSink: (_) async {},
  );
  addTearDown(c.dispose);
  return c;
}

/// App start（探针空闲）→ 1A06 → 实时流活动 → 收取给定切片。
Future<void> _beginLiveTake(
  RecorderController c,
  _ScriptedBle ble,
  int fileId, {
  List<int> slices = const [0],
}) async {
  ble.probeRecording = false;
  expect(await c.startRecord(), isTrue);
  ble.emitRecordStatus(fileId);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    reason: '实时流进入活动状态并绑定 $fileId',
  );
  for (final seq in slices) {
    ble.emitSlice(seq);
    await Future<void>.delayed(Duration.zero);
  }
  await _until(
    () => c.realtimeState.bytesReceived == slices.length * 160,
    reason: '实时流已收到 ${slices.length} 个切片',
  );
}

/// App stop（0x18/82 00）→ 状态 0 → 1A0A done。
Future<void> _finishAppTake(RecorderController c, _ScriptedBle ble) async {
  if (c.recording) {
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording && !c.recordingPaused);
  }
  ble.emitFileDone();
  await _until(
    () => !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
    reason: '实时流以 done 终态结束',
  );
}

/// 生成一个尚未获得设备清单的自动删除候选（清单缺失会让删除保持 hold）。
Future<String> _seedPendingDeleteCandidateWithoutManifest(
  RecorderController c,
  _ScriptedBle ble,
  int fileId,
  DateTime fixedNow,
) async {
  final takeToken = fixedNow.millisecondsSinceEpoch;
  expect(await c.startRecord(), isTrue);
  final path = _root.exportPath(fileId);
  Directory(p.dirname(path)).createSync(recursive: true);
  File(path).writeAsBytesSync(List<int>.filled(480, 0x11), flush: true);
  c.handleRealtimeStateForTesting(
    RealtimeStreamState(
      active: true,
      fileId: fileId,
      path: path,
      bytesReceived: 480,
      takeToken: takeToken,
    ),
  );
  await c.stopRecord();
  final listsBefore = ble.listRequests;
  ble.emitStatus(0);
  await _until(() => !c.recording && !c.recordingPaused);
  await _until(
    () => ble.listRequests > listsBefore,
    timeout: const Duration(seconds: 1),
    reason: '停止后请求设备清单',
  );
  // 让空清单代次完成（quiet window 15 ms），避免与后续主动清单交错。
  await Future<void>.delayed(const Duration(milliseconds: 80));
  c.files = [];
  c.handleRealtimeStateForTesting(
    RealtimeStreamState(
      fileId: fileId,
      path: path,
      bytesReceived: 480,
      finalizeReason: 'done',
      takeToken: takeToken,
    ),
  );
  await _until(
    () => c.pendingDeviceDeleteCount == 1,
    reason: 'done 后产生待删除候选（清单尚未到达）',
  );
  return path;
}

/// 恢复写入窗口早退后必须重新调度待删候选（写入成功但确认门失效 / 写入失败）。
Future<void> _expectResumeAbortReschedulesDeletes({
  required bool failWrite,
  required String reason,
}) async {
  final ble = _ScriptedBle()..probeRecording = false;
  final c = _makeController(
    ble,
    deviceDeleteFlushDelay: const Duration(milliseconds: 10),
    deviceDeleteRetryDelays: const [Duration(milliseconds: 20)],
  );
  addTearDown(ble.releaseStartWrite);
  final fileId = _newFileId();
  await _beginLiveTake(c, ble, fileId, slices: const [0]);
  final token = c.realtimeState.takeToken!;
  final path = c.realtimeState.path ?? _root.exportPath(fileId);
  final bytes = c.realtimeState.bytesReceived;
  await c.pauseRecord();
  ble.emitStatus(2);
  await _until(() => c.recordingPaused);
  c.handleRealtimeStateForTesting(
    RealtimeStreamState(
      active: false,
      fileId: fileId,
      path: path,
      bytesReceived: bytes,
      finalizeReason: 'recording_paused',
      takeToken: token,
    ),
  );
  await _until(
    () => c.recordingPaused && c.activeTakeStartedAt == null,
    reason: '长暂停终态释放内存中的 App take',
  );
  final pendingId = _newFileId();
  c.files = [];
  c.seedPendingDeviceDeleteForTesting(
    fileId: pendingId,
    opusPath: _root.exportPath(pendingId),
    deleteWritten: true,
  );
  expect(c.pendingDeviceDeleteCount, 1);
  // 让 status-0 附带的清单请求保持未完成，避免它在本窗口结束后
  // 以「无关触发」的身份重新调度候选。
  ble.answerListRequests = false;

  ble.armNextStartHold();
  final resume = c.resumeRecord();
  await ble.startWriteEntered.timeout(const Duration(seconds: 3));
  // 恢复写入窗口内收到停止帧：清掉暂停态并清空恢复确认门。
  ble.emitStatus(0);
  await Future<void>.delayed(const Duration(milliseconds: 100));
  ble.releaseStartWrite(fail: failWrite);
  await resume;
  await _until(
    () => c.pendingDeviceDeleteCount == 0,
    timeout: const Duration(seconds: 1),
    reason: reason,
  );
  expect(
    c.deviceDeleteStatusForFileId(pendingId)?.reason,
    DeviceDeleteReason.listTimeout,
    reason: '已写候选缺少写入完成时间时应安全退役',
  );
  expect(ble.deleteCount(pendingId), 0);
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 3),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('等待超时: ${reason ?? '条件未满足'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// 等待条件成立，或到达上限后返回（用于兼容「旧实现立即发生 / 新实现先挡住」的交错）。
Future<void> _waitUntilOrCap(bool Function() condition, Duration cap) async {
  final deadline = DateTime.now().add(cap);
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

// ── 假 BLE 服务 ────────────────────────────────────────────────────────────

class _ScriptedBle extends FakeBleServiceBase {
  _ScriptedBle({super.connectedFlag = true});

  final List<List<int>> writes = [];
  final Map<int, int> deviceFiles = {};
  final List<int> deleteTargets = [];

  /// null 表示对开始探针的 device_info 请求从不作答。
  bool? probeRecording = false;

  bool autoAckDelete = true;
  bool removeFileOnDelete = true;
  bool respondToEncryptHandshake = false;
  bool respondKeyedHeads = false;
  bool emitStopStatusOnStop = false;
  bool answerListRequests = true;

  int startWrites = 0;
  int pauseWrites = 0;
  int stopWrites = 0;
  int listRequests = 0;
  int probeRequests = 0;
  int connectCalls = 0;
  int disconnectCalls = 0;

  int _rx = 0;
  bool _closed = false;

  bool _holdNextStart = false;
  bool _failStartOnRelease = false;
  Completer<void>? _startGate;
  Completer<void>? _startEntered;

  bool _holdNextStop = false;
  bool _failStopOnRelease = false;
  Completer<void>? _stopGate;
  Completer<void>? _stopEntered;

  bool _holdNextProbe = false;
  Completer<void>? _probeGate;
  Completer<void>? _probeEntered;

  bool _holdNextRealtimeStart = false;
  Completer<void>? _realtimeStartGate;
  Completer<void>? _realtimeStartEntered;

  DeviceCrypto? _deviceCrypto;
  final Set<int> _headEmittedFor = <int>{};
  final Map<int, Uint8List> _fileKeys = <int, Uint8List>{};
  final Map<int, Uint8List> _fileNonces = <int, Uint8List>{};

  @override
  int get rxSeq => _rx;

  void armNextStartHold() {
    _holdNextStart = true;
    _failStartOnRelease = false;
    _startGate = Completer<void>();
    _startEntered = Completer<void>();
  }

  Future<void> get startWriteEntered {
    final entered = _startEntered;
    if (entered == null) return Future<void>.error(StateError('未布置开始写入挂起'));
    return entered.future;
  }

  void releaseStartWrite({bool fail = false}) {
    _failStartOnRelease = fail;
    final gate = _startGate;
    _startGate = null;
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  void armNextStopHold() {
    _holdNextStop = true;
    _failStopOnRelease = false;
    _stopGate = Completer<void>();
    _stopEntered = Completer<void>();
  }

  Future<void> get stopWriteEntered {
    final entered = _stopEntered;
    if (entered == null) return Future<void>.error(StateError('未布置停止写入挂起'));
    return entered.future;
  }

  void releaseStopWrite({bool fail = false}) {
    _failStopOnRelease = fail;
    final gate = _stopGate;
    _stopGate = null;
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  void armProbeHold() {
    _holdNextProbe = true;
    _probeGate = Completer<void>();
    _probeEntered = Completer<void>();
  }

  Future<void> get probeEntered {
    final entered = _probeEntered;
    if (entered == null) return Future<void>.error(StateError('未布置探针应答挂起'));
    return entered.future;
  }

  void releaseProbeHold() {
    final gate = _probeGate;
    _probeGate = null;
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  void armRealtimeStartHold() {
    _holdNextRealtimeStart = true;
    _realtimeStartGate = Completer<void>();
    _realtimeStartEntered = Completer<void>();
  }

  Future<void> get realtimeStartEntered {
    final entered = _realtimeStartEntered;
    if (entered == null) {
      return Future<void>.error(StateError('未布置实时流开始写入挂起'));
    }
    return entered.future;
  }

  void releaseRealtimeStartWrite() {
    final gate = _realtimeStartGate;
    _realtimeStartGate = null;
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  int deleteCount(int fileId) =>
      deleteTargets.where((id) => id == fileId).length;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    final copy = List<int>.from(frame);
    writes.add(copy);
    if (_isCmd(copy, RxCmd.deviceInfoType, RxCmd.deviceInfoId)) {
      probeRequests++;
      final recording = probeRecording;
      if (recording != null) {
        if (_holdNextProbe) {
          _holdNextProbe = false;
          final entered = _probeEntered;
          if (entered != null && !entered.isCompleted) entered.complete();
          final gate = _probeGate;
          if (gate != null) {
            gate.future.then((_) {
              if (!_closed && !packetController.isClosed) {
                emitDeviceInfo(recording);
              }
            });
          }
        } else {
          Timer.run(() {
            if (!_closed && !packetController.isClosed) {
              emitDeviceInfo(recording);
            }
          });
        }
      }
      return;
    }
    if (_isCmd(copy, RxCmd.audioType, RxCmd.audioControlId)) {
      final payload = copy.length > 9 ? copy[9] & 0xFF : -1;
      if (payload == 0x01) {
        startWrites++;
        if (_holdNextStart) {
          _holdNextStart = false;
          final entered = _startEntered;
          if (entered != null && !entered.isCompleted) entered.complete();
          final gate = _startGate;
          if (gate != null) await gate.future;
          if (_failStartOnRelease) {
            _failStartOnRelease = false;
            throw StateError('开始写入失败');
          }
        }
      } else if (payload == 0x02) {
        pauseWrites++;
      } else if (payload == 0x00) {
        stopWrites++;
        if (_holdNextStop) {
          _holdNextStop = false;
          final entered = _stopEntered;
          if (entered != null && !entered.isCompleted) entered.complete();
          final gate = _stopGate;
          if (gate != null) await gate.future;
          if (_failStopOnRelease) {
            _failStopOnRelease = false;
            throw StateError('停止写入失败');
          }
        }
        if (emitStopStatusOnStop) {
          emitStopStatusOnStop = false;
          Timer.run(() {
            if (!_closed && !packetController.isClosed) emitStatus(0);
          });
        }
      }
      return;
    }
    if (_isCmd(copy, RxCmd.encryptType, RxCmd.encryptHandshakeId)) {
      if (respondToEncryptHandshake) {
        final appPub = Uint8List.fromList(copy.sublist(9, copy.length - 1));
        final device = DeviceCrypto();
        final devicePub = device.ensureKeyPair();
        final shared = device.computeEcdhShared(appPub);
        if (shared != null) {
          device.completeHandshake(
            devicePublicKey: appPub,
            deviceSharedKey: shared,
          );
          _deviceCrypto = device;
          final raw = Uint8List(106);
          raw.setRange(9, 74, devicePub);
          raw.setRange(74, 106, shared);
          Timer.run(() {
            if (!_closed && !packetController.isClosed) {
              _emit(
                DecodedPacket(
                  raw: raw,
                  statusByte: 1,
                  cmdType: RxCmd.encryptType,
                  cmdId: RxCmd.encryptHandshakeId,
                  payload: Uint8List(0),
                ),
              );
            }
          });
        }
      }
      return;
    }
    if (_isCmd(copy, RxCmd.transportType, RxCmd.fileHeadId)) {
      final realtimeFlag = copy.length > 17 ? copy[17] & 0xFF : 0;
      final fileId = copy.length >= 17
          ? copy[13] | (copy[14] << 8) | (copy[15] << 16) | (copy[16] << 24)
          : 0;
      if (realtimeFlag == 1 && _holdNextRealtimeStart) {
        _holdNextRealtimeStart = false;
        final entered = _realtimeStartEntered;
        if (entered != null && !entered.isCompleted) entered.complete();
        final gate = _realtimeStartGate;
        if (gate != null) await gate.future;
      }
      if (realtimeFlag == 1 &&
          respondKeyedHeads &&
          _deviceCrypto != null &&
          _headEmittedFor.add(fileId)) {
        Timer.run(() {
          if (!_closed && !packetController.isClosed) _emitKeyedHead(fileId);
        });
      }
      return;
    }
    if (_isCmd(copy, RxCmd.transportTypeAlt, RxCmd.fileListId)) {
      listRequests++;
      if (!answerListRequests) return;
      final entries = Map<int, int>.from(deviceFiles);
      Timer.run(() {
        if (!_closed && !packetController.isClosed) _emitListPage(entries);
      });
      return;
    }
    if (_isCmd(copy, RxCmd.transportType, RxCmd.deleteId)) {
      final fileId = copy.length >= 13
          ? copy[9] | (copy[10] << 8) | (copy[11] << 16) | (copy[12] << 24)
          : 0;
      deleteTargets.add(fileId);
      if (removeFileOnDelete) deviceFiles.remove(fileId);
      if (autoAckDelete) {
        Timer.run(() {
          if (!_closed && !packetController.isClosed) emitDeleteAck();
        });
      }
      return;
    }
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    releaseStartWrite();
    releaseStopWrite();
    releaseRealtimeStartWrite();
    releaseProbeHold();
    unawaited(packetController.close());
    unawaited(connectionController.close());
  }

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnecting => false;

  @override
  Future<bool> isD3200ConnectedToSystem(String remoteId) async => false;

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {
    connectCalls++;
    connectedFlag = true;
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
    connectedFlag = false;
  }

  void _emitKeyedHead(int fileId) {
    final sessionKey = _deviceCrypto?.sessionKey;
    if (sessionKey == null || sessionKey.length != 32) return;
    final fileKey = _fileKeys.putIfAbsent(
      fileId,
      () => Uint8List.fromList(
        List<int>.generate(32, (i) => (0x40 + i * 7) & 0xFF),
      ),
    );
    final nonce = _fileNonces.putIfAbsent(
      fileId,
      () => Uint8List.fromList(
        List<int>.generate(16, (i) => (0x10 + i * 5) & 0xFF),
      ),
    );
    final sessionNonce = Uint8List.fromList(
      List<int>.generate(16, (i) => (0x30 + i * 3) & 0xFF),
    );
    final material = Uint8List.fromList([
      ...utf8.encode(DeviceCrypto.fileKeyMagic),
      ...fileKey,
    ]);
    final wrapped = DeviceCrypto.aesCtrDecrypt(
      data: material,
      key: sessionKey,
      iv: sessionNonce,
    );
    if (wrapped == null) return;
    final payload = Uint8List(87);
    payload.setRange(0, 4, u32Le(fileId));
    payload.setRange(4, 8, u32Le(3 * OfflineFileEntry.transportBytesPerFrame));
    payload.setRange(8, 24, nonce);
    payload.setRange(24, 70, wrapped);
    payload.setRange(70, 86, sessionNonce);
    payload[86] = 0;
    final total = 10 + payload.length;
    final body = <int>[
      0x09,
      0xFF,
      0x00,
      0x00,
      0x01,
      RxCmd.transportType,
      RxCmd.fileHeadId,
      total & 0xFF,
      (total >> 8) & 0xFF,
      ...payload,
    ];
    final raw = Uint8List.fromList([...body, ProtocolFrame.checksum(body)]);
    _emit(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: RxCmd.transportType,
        cmdId: RxCmd.fileHeadId,
        payload: payload,
      ),
    );
  }

  void _emit(DecodedPacket packet) {
    if (_closed || packetController.isClosed) return;
    packetController.add(packet.withRxSeq(++_rx));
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

  void emitStatus(int status, {int? durationSec}) {
    final payload = durationSec == null
        ? <int>[status]
        : <int>[status, 0x01, ...u32Le(durationSec), 0, 0, 0];
    _emit(_packet(RxCmd.audioType, RxCmd.audioControlId, payload: payload));
  }

  void emitSlice(int seq, {int fill = 0xbc}) {
    final raw = Uint8List(9 + 4 + 1 + 160);
    raw.setRange(9, 13, u32Le(seq));
    raw[13] = 0;
    raw[14] = fill;
    _emit(_packet(RxCmd.transportType, RxCmd.fileSliceId, raw: raw));
  }

  void emitFileDone() => _emit(_packet(RxCmd.transportType, RxCmd.fileDoneId));

  void emitDeleteAck({bool success = true}) => _emit(
    DecodedPacket(
      raw: Uint8List(0),
      statusByte: success ? 1 : 0,
      cmdType: RxCmd.transportType,
      cmdId: RxCmd.deleteId,
      payload: Uint8List(0),
    ),
  );

  void _emitListPage(Map<int, int> entries) {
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
    data.setUint32(offset, 0, Endian.little);
    data.setUint32(offset + 4, 0, Endian.little);
    _emit(
      _packet(
        RxCmd.transportTypeAlt,
        RxCmd.fileListId,
        payload: data.buffer.asUint8List(),
      ),
    );
  }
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

// ── 假 ASR 服务与试音门控台账 ──────────────────────────────────────────────

class _RecordingAsr extends AsrService {
  _RecordingAsr() : super.forTesting();

  final _events = StreamController<AsrEvent>.broadcast();
  final _health = ValueNotifier<AsrServiceHealth>(AsrServiceHealth.unknown);

  int startCalls = 0;
  int stopCalls = 0;
  final List<int> startTakeTokens = [];
  final List<({int token, int fileId})> bindFileCalls = [];
  final List<int> stopTakeTokens = [];

  @override
  AsrSettings settings = const AsrSettings();

  AsrAvailability probeResult = const AsrAvailability.ok();

  @override
  Future<AsrSettings> loadSettings() async => settings;

  @override
  Future<void> setEnabled(bool enabled) async {}

  void emit(AsrEvent event) => _events.add(event);

  @override
  Stream<AsrEvent> get events => _events.stream;

  @override
  ValueListenable<AsrServiceHealth> get health => _health;

  @override
  Future<AsrAvailability> probe() async {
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
  Future<void> stop({
    Duration grace = const Duration(milliseconds: 400),
  }) async {
    stopCalls++;
    if (_health.value == AsrServiceHealth.starting ||
        _health.value == AsrServiceHealth.ready) {
      _health.value = AsrServiceHealth.stopped;
    }
  }

  @override
  void startTake(int takeToken, {int? fileId}) =>
      startTakeTokens.add(takeToken);

  @override
  void bindFile(int takeToken, int fileId) =>
      bindFileCalls.add((token: takeToken, fileId: fileId));

  @override
  void stopTake(int takeToken) => stopTakeTokens.add(takeToken);
}

class _GatedLoadStore extends TakeIdentityStore {
  _GatedLoadStore({required super.debugFile}) : super(enabled: true);

  final Completer<void> loadGate = Completer<void>();

  @override
  Future<void> load() async {
    await loadGate.future;
  }
}

class _QuietController extends RecorderController {
  _QuietController({
    required BleService ble,
    required super.loadPersistedState,
    required super.persistedDeviceLoader,
    required super.audioProfileSink,
  }) : super(ble: ble);

  @override
  Future<void> refreshLocalStorageUsage() async {}
}

/// 测试用控制器：可模拟「设备端可能仍有未闭合 take」的探针未知早退窗口。
class _TestController extends RecorderController {
  _TestController({
    required super.ble,
    required super.loadPersistedState,
    super.takeIdentityStore,
    super.asrService,
    super.clock,
    super.opusSampleProbe,
    super.deviceStartProbeTimeout,
    super.deviceDeleteFlushDelay,
    super.deviceDeleteRetryDelays,
    super.deviceDeletePreStartWait,
    super.deviceDeleteAckQuietWindow,
    super.fileListQuietWindow,
    super.fileListPageTimeout,
    super.fileListRunTimeout,
    super.audioProfileSink,
    this.forceUnknownTake = false,
  });

  final bool forceUnknownTake;

  @override
  bool get deviceTakeMayBeOpen => forceUnknownTake || super.deviceTakeMayBeOpen;

  @override
  Future<void> refreshLocalStorageUsage() async {}
}
