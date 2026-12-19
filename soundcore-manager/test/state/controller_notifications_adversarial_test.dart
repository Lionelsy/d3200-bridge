// Adversarial trigger timing and edge cases for controller alerts.
//
// Every test drives the real controller over a fake BLE link and installs an
// isolated notification instance through the shared test helper, so the
// production singleton is never touched.

import 'dart:typed_data';

import 'package:anker_recorder/platform/system_notification.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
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
const int _frameBytes = buttonFrameBytes;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_notify_adversarial_');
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

  group('recording disconnect edge cases', () {
    test('duplicate false events for one dropped link alert only once',
        () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      await _startAppTake(c, ble, _newFileId());

      ble.emitConnection(false);
      ble.emitConnection(false);
      await waitForNotification(_sink, 1);
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(_sink.sent, hasLength(1));
      expect(_sink.sent.single.kind, AppNotificationKind.recordingDisconnected);
    });

    test('a pending pause claim is not a confirmed pause: drop still alerts',
        () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      c.pauseClaimSettle = const Duration(milliseconds: 600);
      final id = _newFileId();
      await _startAppTake(c, ble, id);
      ble.emitSlice(0);
      await _until(
        () => c.realtimeState.bytesReceived == _frameBytes,
        reason: 'first live slice',
      );

      ble.emitStatus(2);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(c.recording, isTrue);
      expect(c.recordingPaused, isFalse,
          reason: 'the device pause is still only a pending claim');

      ble.emitConnection(false);
      await waitForNotification(_sink, 1);
      await Future<void>.delayed(const Duration(milliseconds: 700));

      expect(_sink.sent, hasLength(1));
      expect(_sink.sent.single.kind, AppNotificationKind.recordingDisconnected);
      expect(c.recordingPaused, isFalse,
          reason: 'the link drop cancels the pause claim');
    });

    test('a confirmed device pause then a drop does not alert', () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      c.pauseClaimSettle = const Duration(milliseconds: 250);
      final id = _newFileId();
      await _startAppTake(c, ble, id);
      ble.emitSlice(0);
      await _until(
        () => c.realtimeState.bytesReceived == _frameBytes,
        reason: 'first live slice',
      );

      ble.emitStatus(2);
      await _until(() => c.recordingPaused, reason: 'device pause confirmed');
      expect(c.recording, isFalse);

      ble.emitConnection(false);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(_sink.sent, isEmpty);
    });

    test('a completed stop followed by a drop does not alert', () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      final id = _newFileId();
      await _startAppTake(c, ble, id);
      await c.stopRecord();
      ble.emitStatus(0);
      await _until(() => !c.recording, reason: 'stop confirmed');

      ble.emitConnection(false);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(_sink.sent, isEmpty);
    });

    test('an in-flight Wi-Fi handoff suppresses the alert, a finished export '
        'does not', () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      await _startAppTake(c, ble, _newFileId());
      c.exportProgress = ExportProgress(phase: ExportPhase.transferring);
      ble.emitConnection(false);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(_sink.sent, isEmpty,
          reason: 'the BLE drop is the expected SoftAP handoff');

      final ble2 = ButtonBle();
      final c2 = _controller(ble2);
      await _startAppTake(c2, ble2, _newFileId());
      c2.exportProgress = ExportProgress(phase: ExportPhase.done);
      ble2.emitConnection(false);
      await waitForNotification(_sink, 1);
      expect(_sink.sent.single.kind, AppNotificationKind.recordingDisconnected);
    });

    test('throw from the sink never escapes into the controller', () async {
      final throwing = _ThrowingSink();
      installNotificationIsolation(sink: throwing);
      final ble = ButtonBle();
      final c = _controller(ble);
      await _startAppTake(c, ble, _newFileId());

      ble.emitConnection(false);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      // The controller must survive the failing delivery attempt.
      expect(c.recording, isFalse);
      expect(throwing.attempts, 1);
    });
  });

  group('low battery edge cases', () {
    test('threshold crossings at 21/20 re-arm only after going above 20',
        () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      c.activeDevice =
          ScannedDevice(id: 'dev-a', name: 'soundcore Work', rssi: -50);

      _emitDeviceInfoRaw(ble, batteryByte: 21);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(_sink.sent, isEmpty, reason: '21% is not low');

      _emitDeviceInfoRaw(ble, batteryByte: 20);
      await waitForNotification(_sink, 1);
      expect(_sink.sent.single.kind, AppNotificationKind.lowBattery);

      _emitDeviceInfoRaw(ble, batteryByte: 20);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(_sink.sent, hasLength(1), reason: 'sustained low stays quiet');

      _emitDeviceInfoRaw(ble, batteryByte: 21);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(_sink.sent, hasLength(1));

      _emitDeviceInfoRaw(ble, batteryByte: 20);
      await waitForNotification(_sink, 2);
      expect(_sink.sent, hasLength(2));
    });

    test('a rapid downward burst alerts once per downward crossing', () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      c.activeDevice =
          ScannedDevice(id: 'dev-a', name: 'soundcore Work', rssi: -50);

      for (final raw in const [20, 21, 20, 21, 20]) {
        _emitDeviceInfoRaw(ble, batteryByte: raw);
      }
      await waitForNotification(_sink, 3);
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(_sink.sent, hasLength(3));
      expect(
        _sink.kinds.every((kind) => kind == AppNotificationKind.lowBattery),
        isTrue,
      );
    });

    test('reconnecting to the same low recorder is not a new downward crossing',
        () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      c.activeDevice =
          ScannedDevice(id: 'dev-a', name: 'soundcore Work', rssi: -50);

      _emitDeviceInfoRaw(ble, batteryByte: 20);
      await waitForNotification(_sink, 1);

      ble.emitConnection(false);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      ble.emitConnection(true);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      _emitDeviceInfoRaw(ble, batteryByte: 20);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(_sink.sent, hasLength(1),
          reason: 'same device reconnecting at the same level is still latched');

      _emitDeviceInfoRaw(ble, batteryByte: 40);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      _emitDeviceInfoRaw(ble, batteryByte: 20);
      await waitForNotification(_sink, 2);
      expect(_sink.sent, hasLength(2));
    });

    test('switching devices resets the latch and does not leak the old one',
        () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      c.activeDevice =
          ScannedDevice(id: 'dev-a', name: 'soundcore Work', rssi: -50);
      _emitDeviceInfoRaw(ble, batteryByte: 20);
      await waitForNotification(_sink, 1);

      c.activeDevice =
          ScannedDevice(id: 'dev-b', name: 'soundcore Work', rssi: -50);
      _emitDeviceInfoRaw(ble, batteryByte: 20);
      await waitForNotification(_sink, 2);
      _emitDeviceInfoRaw(ble, batteryByte: 20);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(_sink.sent, hasLength(2));

      c.activeDevice =
          ScannedDevice(id: 'dev-a', name: 'soundcore Work', rssi: -50);
      _emitDeviceInfoRaw(ble, batteryByte: 20);
      await waitForNotification(_sink, 3);
      expect(_sink.sent, hasLength(3));
    });

    test('frames from a disconnected link and charging-only frames never '
        'alert', () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      c.activeDevice =
          ScannedDevice(id: 'dev-a', name: 'soundcore Work', rssi: -50);

      ble.emitConnection(false);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      _emitDeviceInfoRaw(ble, batteryByte: 20);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(_sink.sent, isEmpty,
          reason: 'a device_info from a dead link is not adopted');

      ble.emitConnection(true);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      ble.packetController.add(
        DecodedPacket(
          raw: Uint8List(0),
          statusByte: 1,
          cmdType: RxCmd.deviceInfoType,
          cmdId: RxCmd.chargingId,
          payload: Uint8List.fromList([1, 0]),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(_sink.sent, isEmpty);
    });

    test('low battery still alerts while a self-test take is running',
        () async {
      final ble = ButtonBle();
      final c = _controller(ble);
      c.activeDevice =
          ScannedDevice(id: 'dev-a', name: 'soundcore Work', rssi: -50);
      await c.startSelfTest();
      await _until(
        () => c.recording && c.selfTestState.value.running,
        reason: 'self-test take active',
      );

      _emitDeviceInfoRaw(ble, batteryByte: 20);
      await waitForNotification(_sink, 1);
      expect(_sink.sent.single.kind, AppNotificationKind.lowBattery);
    });

    test('a disabled category is not delivered even when the crossing occurs',
        () async {
      _sink = installNotificationIsolation(
        settings: const AppSettings(notifyLowBattery: false),
      );
      final ble = ButtonBle();
      final c = _controller(ble);
      c.activeDevice =
          ScannedDevice(id: 'dev-a', name: 'soundcore Work', rssi: -50);
      _emitDeviceInfoRaw(ble, batteryByte: 20);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(_sink.attempted, isEmpty);
      expect(_sink.sent, isEmpty);
    });
  });
}

class _ThrowingSink extends RecordingNotificationSink {
  int attempts = 0;

  @override
  Future<bool> send(AppNotification notification) async {
    attempts++;
    throw StateError('sink failure');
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

int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 11000 + _idCounter++;
}
