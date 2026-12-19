// Adversarial edge counts and repeated stops for the scan-stop status text.
//
// The controller reports distinct BLE peripherals seen, not raw
// advertisements, and only when no matching devices were collected. The
// message must refresh on each stop and disappear when the count is zero or
// a matching device is present.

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

String _message(int count) =>
    '已见 $count 台 BLE 设备，无匹配 D3200 — 请重启录音豆后重试';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('single and large counts use the exact device wording and the message '
      'refreshes on a repeated stop', () async {
    final ble = _ScanBle()..adsSeen = 1;
    final c = _controller(ble);
    var notifies = 0;
    c.addListener(() => notifies++);

    await c.stopScan();
    expect(ble.stopCalls, 1);
    expect(c.statusMessage, _message(1));
    expect(c.statusMessage, isNot(contains('条 BLE 广播')));
    expect(notifies, greaterThan(0));

    ble.adsSeen = 1234;
    await c.stopScan();
    expect(ble.stopCalls, 2);
    expect(c.statusMessage, _message(1234));
    expect(c.statusMessage, isNot(contains('条 BLE 广播')));
  });

  test('matching devices suppress the message and removing them re-exposes '
      'the current count', () async {
    final ble = _ScanBle()..adsSeen = 4;
    final c = _controller(ble);
    c.devices = [
      ScannedDevice(id: 'device-1', name: 'soundcore Work', rssi: -50),
    ];

    await c.stopScan();
    expect(c.statusMessage, isNull);

    c.devices = [];
    ble.adsSeen = 2;
    await c.stopScan();
    expect(c.statusMessage, _message(2));
  });

  test('zero and negative counts stay quiet without clearing a matching '
      'device guard', () async {
    final ble = _ScanBle()..adsSeen = 0;
    final c = _controller(ble);
    await c.stopScan();
    expect(c.statusMessage, isNull);

    c.statusMessage = 'stale';
    ble.adsSeen = -1;
    await c.stopScan();
    expect(c.statusMessage, isNull,
        reason: 'only a positive peripheral count produces the hint');

    ble.adsSeen = 9;
    c.devices = [
      ScannedDevice(id: 'device-2', name: 'soundcore Work', rssi: -42),
    ];
    c.statusMessage = 'stale';
    await c.stopScan();
    expect(c.statusMessage, isNull);
  });
}
