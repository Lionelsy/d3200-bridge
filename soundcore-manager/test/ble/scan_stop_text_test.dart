import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_ble_service_base.dart';

class _ScanBle extends FakeBleServiceBase {
  _ScanBle() : super(connectedFlag: false);

  int stopCalls = 0;

  @override
  Future<void> stopScan() async {
    stopCalls++;
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}

RecorderController _controller(_ScanBle ble) {
  final c = RecorderController(
    loadPersistedState: false,
    ble: ble,
    audioProfileSink: (_) async {},
    deviceStartProbeTimeout: const Duration(milliseconds: 20),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 50),
    fileListRunTimeout: const Duration(milliseconds: 100),
  );
  addTearDown(c.dispose);
  return c;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('stop scan reports the distinct-peripheral count', () async {
    final ble = _ScanBle()..adsSeen = 3;
    final c = _controller(ble);

    await c.stopScan();

    expect(ble.stopCalls, 1);
    expect(
      c.statusMessage,
      '已见 3 台 BLE 设备，无匹配 D3200 — 请重启录音豆后重试',
    );
  });

  test('stop scan stays quiet without advertisements or matching devices',
      () async {
    final ble = _ScanBle()..adsSeen = 0;
    final c = _controller(ble);
    await c.stopScan();
    expect(c.statusMessage, isNull);

    final bleWithDevices = _ScanBle()..adsSeen = 4;
    final other = _controller(bleWithDevices);
    other.devices = [
      ScannedDevice(id: 'device-1', name: 'soundcore Work', rssi: -50),
    ];
    await other.stopScan();
    expect(other.statusMessage, isNull);
  });
}
