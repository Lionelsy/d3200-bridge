// Controller alert triggers: unexpected App-take disconnect and low battery.
//
// Everything runs on the real controller with an isolated notification
// instance installed through the shared test helper, so the production
// singleton is never touched.

import 'dart:typed_data';

import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/platform/system_notification.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';
import '../support/button_ble.dart';
import '../support/notification_isolation.dart';

late AppTestRoot _testRoot;
late RecordingNotificationSink _sink;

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

RecorderController _controller(ButtonBle ble) {
  final controller = RecorderController(
    loadPersistedState: false,
    ble: ble,
    audioProfileSink: (_) async {},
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
    ..encryptReady = true
    ..connected = true
    ..phase = AppPhase.ready;
  addTearDown(controller.dispose);
  return controller;
}

Future<void> _startAppTake(
  RecorderController c,
  ButtonBle ble,
  int fileId,
) async {
  ble.probeRecording = false;
  expect(await c.startRecord(), isTrue);
  ble.emitRecordStatus(fileId);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    reason: 'App take is live',
  );
}

void _emitDeviceInfoRaw(
  ButtonBle ble, {
  int? batteryByte,
  int boxBatteryByte = 8,
  int length = 66,
}) {
  final raw = Uint8List(length);
  if (length > 10 && batteryByte != null) raw[10] = batteryByte & 0xFF;
  if (length > 11) raw[11] = 1;
  if (length > 47) raw[47] = boxBatteryByte & 0xFF;
  if (length > 59) raw[59] = 0;
  ble.packetController.add(
    DecodedPacket(
      raw: raw,
      statusByte: 1,
      cmdType: RxCmd.deviceInfoType,
      cmdId: RxCmd.deviceInfoId,
      payload: Uint8List(0),
    ),
  );
}

void _emitBattery(ButtonBle ble, int micRaw, int boxRaw) {
  ble.packetController.add(
    DecodedPacket(
      raw: Uint8List(0),
      statusByte: 1,
      cmdType: RxCmd.deviceInfoType,
      cmdId: RxCmd.batteryId,
      payload: Uint8List.fromList([micRaw & 0xFF, boxRaw & 0xFF]),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_notifications_');
    AppSettingsStore.debugFileOverride = _testRoot.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_testRoot);
  });

  setUp(() {
    _sink = installNotificationIsolation();
  });

  tearDown(clearNotificationIsolation);

  group('recording disconnect alert', () {
    test('unexpected drop during an App take alerts once', () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      await _startAppTake(c, ble, _newFileId());
      expect(c.recording, isTrue);

      ble.emitConnection(false);
      await waitForNotification(_sink, 1);

      expect(_sink.sent, hasLength(1));
      final alert = _sink.sent.single;
      expect(alert.kind, AppNotificationKind.recordingDisconnected);
      expect(alert.title, '录音已断开');
      expect(alert.body, '设备连接中断，本次录音已结束。');
    });

    test('device-button take is not an App take', () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      ble.emitStatus(1);
      await _until(() => c.recording, reason: 'device take is active');

      ble.emitConnection(false);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(_sink.sent, isEmpty);
    });

    test('paused take does not alert', () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      await _startAppTake(c, ble, _newFileId());
      await c.pauseRecord();
      expect(c.recordingPaused, isTrue);

      ble.emitConnection(false);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(_sink.sent, isEmpty);
    });

    test('explicit disconnect does not alert', () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      await _startAppTake(c, ble, _newFileId());

      await c.forceDisconnect();
      ble.emitConnection(false);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(_sink.sent, isEmpty);
    });

    test('Wi-Fi handoff drop does not alert', () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      await _startAppTake(c, ble, _newFileId());
      c.exportProgress = ExportProgress(
        phase: ExportPhase.awaitJoin,
        ssid: 'soundcore-device',
      );

      ble.emitConnection(false);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(_sink.sent, isEmpty);
    });

    test('self-test drop does not alert', () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      await c.startSelfTest();
      await _until(
        () => c.recording && c.selfTestState.value.running,
        reason: 'self-test take is active',
      );

      ble.emitConnection(false);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(_sink.sent, isEmpty);
    });
  });

  group('low battery alert', () {
    test('crossing down alerts once per entry and re-arms above 20%',
        () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      c.activeDevice = ScannedDevice(id: 'dev-a', name: 'soundcore Work', rssi: -50);

      _emitDeviceInfoRaw(ble, batteryByte: 30);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(_sink.sent, isEmpty);

      _emitDeviceInfoRaw(ble, batteryByte: 20);
      await waitForNotification(_sink, 1);
      expect(_sink.sent.single.kind, AppNotificationKind.lowBattery);
      expect(_sink.sent.single.title, '录音豆电量低');
      expect(_sink.sent.single.body, '请尽快充电，避免录音中断。');

      _emitDeviceInfoRaw(ble, batteryByte: 18);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(_sink.sent, hasLength(1), reason: 'sustained low stays quiet');

      _emitDeviceInfoRaw(ble, batteryByte: 40);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(_sink.sent, hasLength(1), reason: 'recovery clears the latch');

      _emitDeviceInfoRaw(ble, batteryByte: 10);
      await waitForNotification(_sink, 2);
      expect(_sink.sent, hasLength(2));

      _emitDeviceInfoRaw(ble, batteryByte: 10);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(_sink.sent, hasLength(2));
    });

    test('device_info and battery frames share one latch', () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      c.activeDevice = ScannedDevice(id: 'dev-a', name: 'soundcore Work', rssi: -50);

      // raw 1 is the 20% bucket.
      _emitBattery(ble, 1, 8);
      await waitForNotification(_sink, 1);
      expect(_sink.sent.single.kind, AppNotificationKind.lowBattery);

      _emitDeviceInfoRaw(ble, batteryByte: 18);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(_sink.sent, hasLength(1));

      _emitDeviceInfoRaw(ble, batteryByte: 40);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      _emitBattery(ble, 1, 8);
      await waitForNotification(_sink, 2);
      expect(_sink.sent, hasLength(2));
    });

    test('raw 0 is the 10% bucket and alerts on the first reading', () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      c.activeDevice = ScannedDevice(id: 'dev-a', name: 'soundcore Work', rssi: -50);

      _emitBattery(ble, 0, 8);
      await waitForNotification(_sink, 1);
      expect(_sink.sent.single.kind, AppNotificationKind.lowBattery);

      _emitBattery(ble, 0, 8);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(_sink.sent, hasLength(1), reason: 'sustained 10% stays quiet');
    });

    test('device_info raw 0 crossing down from 30% alerts', () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      c.activeDevice = ScannedDevice(id: 'dev-a', name: 'soundcore Work', rssi: -50);

      _emitDeviceInfoRaw(ble, batteryByte: 30);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(_sink.sent, isEmpty);

      _emitDeviceInfoRaw(ble, batteryByte: 0);
      await waitForNotification(_sink, 1);
      expect(_sink.sent.single.kind, AppNotificationKind.lowBattery);
    });

    test('malformed readings and the charging case never trigger', () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      c.activeDevice = ScannedDevice(id: 'dev-a', name: 'soundcore Work', rssi: -50);

      // A truncated frame has no mic battery reading.
      _emitDeviceInfoRaw(ble, length: 12);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(_sink.sent, isEmpty);

      // Low charging-case battery is not the microphone.
      _emitBattery(ble, 8, 0);
      _emitDeviceInfoRaw(ble, batteryByte: 8, boxBatteryByte: 0);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(_sink.sent, isEmpty);

      // A short battery frame is ignored.
      ble.packetController.add(
        DecodedPacket(
          raw: Uint8List(0),
          statusByte: 1,
          cmdType: RxCmd.deviceInfoType,
          cmdId: RxCmd.batteryId,
          payload: Uint8List.fromList([0]),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(_sink.sent, isEmpty);
    });

    test('switching devices resets the latch', () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      c.activeDevice = ScannedDevice(id: 'dev-a', name: 'soundcore Work', rssi: -50);
      _emitDeviceInfoRaw(ble, batteryByte: 10);
      await waitForNotification(_sink, 1);

      c.activeDevice = ScannedDevice(id: 'dev-b', name: 'soundcore Work', rssi: -50);
      _emitDeviceInfoRaw(ble, batteryByte: 10);
      await waitForNotification(_sink, 2);
      expect(_sink.sent, hasLength(2));
    });
  });
}

int _idCounter = 0;

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 8000 + _idCounter++;
}
