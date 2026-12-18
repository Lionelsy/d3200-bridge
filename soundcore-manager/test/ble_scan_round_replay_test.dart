// BLE scan-round replay boundary: a stop wait that times out while the
// platform still reports scanning must not let the next round consume the
// previous round's cached result snapshot.
//
// The platform is faked at the FlutterBluePlusPlatform seam so the real
// FlutterBluePlus `onScanResults` / re-emit stream semantics drive the test:
// an old round leaves a cached list with device A while `isScanningNow` stays
// true, then BleService.startScan runs its stop wait and subscribes.

import 'dart:async';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/uuids.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';

const String _idA = 'AA:BB:CC:DD:EE:41';
const String _idB = 'AA:BB:CC:DD:EE:42';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeFbpPlatform fake;

  setUpAll(() {
    fake = _FakeFbpPlatform();
    FlutterBluePlusPlatform.instance = fake;
  });

  tearDownAll(() async {
    if (!fake.scanResponses.isClosed) await fake.scanResponses.close();
  });

  test('a new scan round drops the replayed snapshot while the platform still '
      'reports scanning', () async {
    final ble = BleService();
    ble
      ..scanStopWaitTimeout = const Duration(milliseconds: 80)
      ..scanResultsInterval = const Duration(milliseconds: 30)
      ..scanStopSettleDelay = Duration.zero
      // Bypass permission/adapter preparation: the fake platform does not
      // implement isSupported/adapter state.
      ..debugPrepareScan = () async {}
      // Keep FlutterBluePlus.isScanningNow true across the stop wait: the
      // platform stop call is a no-op, like a stop that never settled.
      ..debugPlatformStopScan = () async {}
      ..debugPlatformStartScan = () async {
        await FlutterBluePlus.startScan(timeout: null);
      };
    final events = <List<ScannedDevice>>[];
    final subscription = ble.scanResults.listen(events.add);

    addTearDown(() async {
      await subscription.cancel();
      ble
        ..scanStopWaitTimeout = Duration.zero
        ..debugPlatformStopScan = () async {
          await FlutterBluePlus.stopScan();
        };
      try {
        await ble.dispose().timeout(const Duration(seconds: 3));
      } catch (_) {}
      try {
        await FlutterBluePlus.stopScan().timeout(const Duration(seconds: 3));
      } catch (_) {}
    });

    // Establish an old round whose accumulated result stays cached in
    // FlutterBluePlus while the central still reports scanning.
    await FlutterBluePlus.startScan(timeout: null);
    fake.emitAdvertisement(
      id: _idA,
      name: 'soundcore Work',
      services: [AnkerUuids.d3200Service],
      rssi: -60,
    );
    await _until(
      () =>
          FlutterBluePlus.isScanningNow &&
          FlutterBluePlus.lastScanResults.any(
            (result) => result.device.remoteId.str == _idA,
          ),
      reason: 'the old round result cached while the platform scans',
    );

    await ble.startScan().timeout(const Duration(seconds: 5));
    await _until(() => events.isNotEmpty, reason: 'the round opening');
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(
      ble.adsSeen,
      0,
      reason: 'the new round must not count the replayed old snapshot',
    );
    expect(
      events.every((list) => list.isEmpty),
      isTrue,
      reason: 'the old round device must never surface in the new round',
    );

    fake.emitAdvertisement(
      id: _idB,
      name: 'soundcore Work',
      services: [AnkerUuids.d3200Service],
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
      reason: 'the old snapshot never enters any emitted list',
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

final class _FakeFbpPlatform extends FlutterBluePlusPlatform {
  final StreamController<BmScanResponse> scanResponses =
      StreamController<BmScanResponse>.broadcast();

  @override
  Stream<BmScanResponse> get onScanResponse => scanResponses.stream;

  @override
  Future<bool> startScan(BmScanSettings request) async => true;

  @override
  Future<bool> stopScan(BmStopScanRequest request) async => true;

  void emitAdvertisement({
    required String id,
    required String name,
    required List<Guid> services,
    required int rssi,
  }) {
    scanResponses.add(
      BmScanResponse(
        advertisements: [
          BmScanAdvertisement(
            remoteId: DeviceIdentifier(id),
            platformName: name,
            advName: name,
            connectable: true,
            txPowerLevel: null,
            appearance: null,
            manufacturerData: const <int, List<int>>{},
            serviceData: const <Guid, List<int>>{},
            serviceUuids: services,
            rssi: rssi,
          ),
        ],
        success: true,
        errorCode: 0,
        errorString: '',
      ),
    );
  }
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
