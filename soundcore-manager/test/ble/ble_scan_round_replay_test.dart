// BLE scan-round replay boundary: advertisements from an older scan round must
// never enter a newer round even when the platform is still scanning.
//
// The transport is faked at the BleTransport seam. FakeBleTransport mirrors
// the production `scan_id` filter: a startScan round gets a new id and any
// advertisement tagged with an older id (or received while not scanning) is
// dropped before it reaches the service. The test verifies that a stale ad
// from an old round cannot enter the new round's state (adsSeen stays 0 and no
// event carries device A), then a current-round advertisement B is counted.

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/ble_types.dart';
import 'package:anker_recorder/ble/uuids.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_ble_transport.dart';

const String _idA = 'AA:BB:CC:DD:EE:41';
const String _idB = 'AA:BB:CC:DD:EE:42';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a new scan round drops advertisements tagged with an old scan id',
      () async {
    final fake = FakeBleTransport();
    final ble = BleService(transport: fake)
      ..scanStopWaitTimeout = const Duration(milliseconds: 80)
      ..scanResultsInterval = const Duration(milliseconds: 30)
      ..scanStopSettleDelay = Duration.zero;
    final events = <List<ScannedDevice>>[];
    final subscription = ble.scanResults.listen(events.add);

    addTearDown(() async {
      await subscription.cancel();
      try {
        await ble.dispose().timeout(const Duration(seconds: 3));
      } catch (_) {}
    });

    // Establish an older round and one of its advertisements.
    await fake.startScan();
    final oldScanId = fake.currentScanId;
    fake.emitRawScanResult(
      scanId: oldScanId,
      remoteId: _idA,
      platformName: 'soundcore Work',
      advName: 'soundcore Work',
      serviceUuids: <Guid>[AnkerUuids.d3200Service],
      rssi: -60,
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    await ble.startScan().timeout(const Duration(seconds: 5));
    await _until(() => events.isNotEmpty, reason: 'the round opening');
    await Future<void>.delayed(const Duration(milliseconds: 80));

    // A late advertisement from the previous round arrives while the new round
    // is active: the port drops it by scan_id.
    fake.emitRawScanResult(
      scanId: oldScanId,
      remoteId: _idA,
      platformName: 'soundcore Work',
      advName: 'soundcore Work',
      serviceUuids: <Guid>[AnkerUuids.d3200Service],
      rssi: -61,
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(
      ble.adsSeen,
      0,
      reason: 'the new round must not count the old round advertisement',
    );
    expect(
      events.every((list) => list.isEmpty),
      isTrue,
      reason: 'the old round device must never surface in the new round',
    );

    final currentScanId = fake.currentScanId;
    expect(currentScanId, isNot(oldScanId));
    fake.emitRawScanResult(
      scanId: currentScanId,
      remoteId: _idB,
      platformName: 'soundcore Work',
      advName: 'soundcore Work',
      serviceUuids: <Guid>[AnkerUuids.d3200Service],
      rssi: -50,
    );
    await _until(
      () =>
          ble.adsSeen == 1 &&
          events.last.any((device) => device.id == _idB),
      reason: 'the first new round advertisement parsed and delivered',
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(ble.adsSeen, 1, reason: 'only the new round peripheral is counted');
    expect(events.last.map((device) => device.id), [_idB]);
    expect(
      events.expand((list) => list).where((device) => device.id == _idA),
      isEmpty,
      reason: 'the old advertisement never enters any emitted list',
    );
  });

  test('a platform that still reports scanning is bounded by the stop wait '
      'timeout and never replays old advertisements', () async {
    final fake = FakeBleTransport()..keepScanningAfterStop = true;
    final ble = BleService(transport: fake)
      ..scanStopWaitTimeout = const Duration(milliseconds: 120)
      ..scanResultsInterval = const Duration(milliseconds: 30)
      ..scanStopSettleDelay = Duration.zero;
    final events = <List<ScannedDevice>>[];
    final subscription = ble.scanResults.listen(events.add);
    addTearDown(() async {
      await subscription.cancel();
      try {
        await ble.dispose().timeout(const Duration(seconds: 3));
      } catch (_) {}
    });

    // An older round is active and buffered one of its advertisements.
    await fake.startScan();
    final oldScanId = fake.currentScanId;
    fake.emitRawScanResult(
      scanId: oldScanId,
      remoteId: _idA,
      platformName: 'soundcore Work',
      advName: 'soundcore Work',
      serviceUuids: <Guid>[AnkerUuids.d3200Service],
      rssi: -60,
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final watch = Stopwatch()..start();
    await ble.startScan().timeout(const Duration(seconds: 5));
    watch.stop();
    expect(
      watch.elapsed,
      greaterThanOrEqualTo(const Duration(milliseconds: 100)),
      reason: 'the platform keeps reporting scanning until the wait deadline',
    );
    expect(
      watch.elapsed,
      lessThan(const Duration(seconds: 2)),
      reason: 'scanStopWaitTimeout bounds the still-scanning wait',
    );
    expect(
      fake.isScanningNow,
      isTrue,
      reason: 'the fake platform still reports scanning after stopScan',
    );
    await _until(() => events.isNotEmpty, reason: 'the round opening');
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(
      ble.adsSeen,
      0,
      reason: 'the old buffered advertisement must not enter the new round',
    );
    expect(
      events.expand((list) => list).where((device) => device.id == _idA),
      isEmpty,
      reason: 'the old advertisement is never replayed',
    );

    fake.emitRawScanResult(
      scanId: oldScanId,
      remoteId: _idA,
      platformName: 'soundcore Work',
      advName: 'soundcore Work',
      serviceUuids: <Guid>[AnkerUuids.d3200Service],
      rssi: -61,
    );
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(ble.adsSeen, 0, reason: 'a stale scan id stays dropped');

    fake.emitRawScanResult(
      scanId: fake.currentScanId,
      remoteId: _idB,
      platformName: 'soundcore Work',
      advName: 'soundcore Work',
      serviceUuids: <Guid>[AnkerUuids.d3200Service],
      rssi: -50,
    );
    await _until(
      () => ble.adsSeen == 1 && events.last.any((device) => device.id == _idB),
      reason: 'the first new round advertisement parsed and delivered',
    );
    expect(
      events.expand((list) => list).where((device) => device.id == _idA),
      isEmpty,
    );
  });

  test('scanStopWaitTimeout defaults to three seconds', () async {
    final ble = BleService();
    try {
      expect(
        ble.scanStopWaitTimeout,
        const Duration(seconds: 3),
        reason: 'the stop wait stays bounded at the production three seconds',
      );
    } finally {
      await ble.dispose().timeout(const Duration(seconds: 2));
    }
  });
}

/// Polls [predicate] until it holds; fails the test instead of hanging.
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
