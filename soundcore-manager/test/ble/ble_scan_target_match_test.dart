// Scan target matching, MAC folding and per-round MATCH logging.
//
// CoreBluetooth may surface the same physical recorder under more than one
// transient remote id; the advertisement's stable MAC is the list identity, so
// two remote ids with the same MAC must fold into one row. The leading +
// trailing throttle must never drop a target that arrives inside the merge
// window: the trailing delivery carries the full sorted list. Repeats of one
// peripheral must produce a single `MATCH` log line per round, and starting a
// new round resets both the count and the log boundary.
//
// The real `startScan()` / `_handleScanBatch` path is driven through the
// service's scan seams; the platform scan source is a local broadcast
// controller. No BLE radio or device is touched.

import 'dart:async';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/uuids.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';

const String _idA = 'AA:BB:CC:DD:EE:01';
const String _idB = 'AA:BB:CC:DD:EE:02';
const String _idC = 'AA:BB:CC:DD:EE:03';
const Duration _window = Duration(milliseconds: 200);

/// Encodes raw combined manufacturer bytes into `manufacturerData`.
///
/// `AdvertisementData.msd` prepends the two-byte manufacturer id, so the
/// parser observes [combined] verbatim.
Map<int, List<int>> _msdFromCombined(List<int> combined) {
  expect(combined.length, greaterThanOrEqualTo(2));
  final manufacturerId =
      (combined[0] & 0xFF) | ((combined[1] & 0xFF) << 8);
  return <int, List<int>>{manufacturerId: combined.sublist(2)};
}

ScanResult _advertisement({
  required String id,
  String name = '',
  List<Guid> services = const <Guid>[],
  Map<int, List<int>> manufacturerData = const <int, List<int>>{},
  int rssi = -50,
}) {
  return ScanResult(
    device: BluetoothDevice.fromId(id),
    advertisementData: AdvertisementData(
      advName: name,
      txPowerLevel: null,
      appearance: null,
      connectable: true,
      manufacturerData: manufacturerData,
      serviceData: const <Guid, List<int>>{},
      serviceUuids: services,
    ),
    rssi: rssi,
    timeStamp: DateTime.utc(2026, 1, 5, 12),
  );
}

/// Drives one [BleService] scan round with local seams and captures every
/// scan-result list and log line.
class _ScanHarness {
  _ScanHarness({Duration interval = _window}) {
    ble
      ..scanResultsInterval = interval
      ..scanStopSettleDelay = Duration.zero
      ..debugPrepareScan = (() async {})
      ..debugScanResultSource = (() => source.stream)
      ..debugPlatformStartScan = (() async {})
      ..debugPlatformStopScan = (() async {});
    scanSub = ble.scanResults.listen(events.add);
    logSub = ble.logs.listen(logs.add);
  }

  final BleService ble = BleService();
  final StreamController<List<ScanResult>> source =
      StreamController<List<ScanResult>>.broadcast();
  final List<List<ScannedDevice>> events = <List<ScannedDevice>>[];
  final List<String> logs = <String>[];

  late final StreamSubscription<List<ScannedDevice>> scanSub;
  late final StreamSubscription<String> logSub;

  List<String> get matchLogs =>
      logs.where((line) => line.startsWith('MATCH ')).toList();

  void emit(List<ScanResult> batch) {
    if (!source.isClosed) source.add(batch);
  }

  Future<void> dispose() async {
    await scanSub.cancel();
    await logSub.cancel();
    if (!source.isClosed) await source.close();
    try {
      await ble.dispose().timeout(const Duration(seconds: 3));
    } catch (_) {
      // A failed assertion can leave the service half torn down; teardown must
      // not mask the original failure.
    }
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

void main() {
  test('two transient remote ids with the same advertised MAC collapse into '
      'one list item', () async {
    final harness = _ScanHarness();
    addTearDown(harness.dispose);
    await harness.ble.startScan();
    await _until(
      () => harness.events.length == 1,
      reason: 'the round opening',
    );

    final macCombined = <int>[0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF];
    final msd = _msdFromCombined(macCombined);
    harness.emit([
      _advertisement(
        id: _idA,
        services: [AnkerUuids.d3200Service],
        manufacturerData: msd,
        rssi: -60,
      ),
      _advertisement(
        id: _idB,
        services: [AnkerUuids.d3200Service],
        manufacturerData: msd,
        rssi: -45,
      ),
    ]);
    await _until(
      () => harness.events.length == 2,
      reason: 'the leading delivery',
    );

    final list = harness.events.last;
    expect(list, hasLength(1), reason: 'same MAC folds two rows into one');
    expect(list.single.macAddress, 'AA:BB:CC:DD:EE:FF');
    expect(list.single.id, _idB, reason: 'the newer advertisement replaces the row');
    expect(list.single.rssi, -45);
    expect(list.single.isD3200, isTrue);
    expect(
      harness.ble.adsSeen,
      2,
      reason: 'adsSeen counts distinct remote ids even when the row folds',
    );
    await _until(
      () => harness.matchLogs.length == 1,
      reason: 'the folded MAC is logged as MATCH only once',
    );
  });

  test('a target advertisement inside the throttle window reaches the trailing '
      'full list in priority/rssi order', () async {
    final harness = _ScanHarness();
    addTearDown(harness.dispose);
    await harness.ble.startScan();
    await _until(
      () => harness.events.length == 1,
      reason: 'the round opening',
    );

    harness.emit([
      _advertisement(
        id: _idA,
        services: [AnkerUuids.d3200Service],
        rssi: -70,
      ),
    ]);
    await _until(
      () => harness.events.length == 2,
      reason: 'the leading delivery',
    );
    expect(harness.events.last.map((device) => device.id), [_idA]);

    // Inside the open 200ms merge window: target B (D3200, stronger rssi) and
    // a soundcore-family non-D3200 C with the strongest rssi of all.
    harness.emit([
      _advertisement(
        id: _idB,
        services: [AnkerUuids.d3200Service],
        rssi: -30,
      ),
      _advertisement(
        id: _idC,
        name: 'soundcore Motion',
        rssi: -10,
      ),
    ]);
    await _until(
      () => harness.ble.adsSeen == 3,
      reason: 'the second batch being parsed',
    );
    expect(
      harness.events,
      hasLength(2),
      reason: 'a batch inside the merge window waits for the trailing edge',
    );

    await _until(
      () => harness.events.length == 3,
      reason: 'the trailing full list',
      timeout: const Duration(seconds: 5),
    );
    expect(
      harness.events.last.map((device) => device.id).toList(),
      [_idB, _idA, _idC],
      reason: 'D3200 devices first (rssi descending), then other soundcore '
          'family devices by rssi',
    );
    expect(
      harness.events.last.map((device) => device.id).toSet(),
      {_idA, _idB, _idC},
      reason: 'the target arriving inside the window must not be lost',
    );
  });

  test('repeated advertisements log one MATCH per device per round and a new '
      'round re-arms the log and count', () async {
    final harness = _ScanHarness();
    addTearDown(harness.dispose);
    await harness.ble.startScan();
    await _until(
      () => harness.events.length == 1,
      reason: 'the round opening',
    );

    final a = _advertisement(
      id: _idA,
      services: [AnkerUuids.d3200Service],
      manufacturerData: _msdFromCombined(<int>[
        0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, // MAC
        0x11, // flags: color 1, channel 1
        0x00,
        ...'soundc'.codeUnits, // product mark
      ]),
      rssi: -50,
    );
    final b = _advertisement(
      id: _idB,
      services: [AnkerUuids.d3200Service],
      manufacturerData: _msdFromCombined(<int>[
        0x10, 0x20, 0x30, 0x40, 0x50, 0x60,
      ]),
      rssi: -60,
    );

    harness.emit([a]);
    await _until(
      () => harness.matchLogs.length == 1,
      reason: 'the first MATCH line',
    );
    expect(
      harness.matchLogs.single,
      'MATCH soundcore Work · 9ABC mac=12:34:56:78:9A:BC '
      'uuid=020cf5da-0000-1000-8000-00805f9b34fb rssi=-50',
    );

    // A repeat of A in a later batch must not log again; observing B being
    // processed proves the batch (and the repeated A inside it) was handled.
    harness.emit([a, b]);
    await _until(
      () => harness.ble.adsSeen == 2,
      reason: 'the second batch parsed',
    );
    await _until(
      () => harness.matchLogs.length == 2,
      reason: 'only the new peripheral logs a MATCH',
    );
    final aLine = 'mac=12:34:56:78:9A:BC';
    final bLine = 'mac=10:20:30:40:50:60';
    expect(
      harness.matchLogs.where((line) => line.contains(aLine)).toList(),
      hasLength(1),
      reason: 'repeated broadcasts of A in the same round are not re-logged',
    );
    expect(
      harness.matchLogs.where((line) => line.contains(bLine)).single,
      'MATCH soundcore Work · 5060 mac=10:20:30:40:50:60 '
      'uuid=020cf5da-0000-1000-8000-00805f9b34fb rssi=-60',
    );

    // One more repeat of A alongside a third peripheral: A stays at one line.
    harness.emit([
      a,
      _advertisement(
        id: _idC,
        services: [AnkerUuids.d3200Service],
        rssi: -40,
      ),
    ]);
    await _until(
      () => harness.ble.adsSeen == 3,
      reason: 'the third batch parsed',
    );
    expect(
      harness.matchLogs.where((line) => line.contains(aLine)).toList(),
      hasLength(1),
    );

    // New round: counters and MATCH logging reset.
    await harness.ble.startScan();
    await _until(
      () => harness.events.length >= 2 && harness.events.last.isEmpty,
      reason: 'the new round opening',
    );
    expect(
      harness.ble.adsSeen,
      0,
      reason: 'startScan resets the per-peripheral count for the new round',
    );
    final logsBefore = harness.matchLogs.length;

    harness.emit([a]);
    await _until(
      () => harness.matchLogs.length == logsBefore + 1,
      reason: 'A logs MATCH again in the new round',
    );
    expect(
      harness.matchLogs.last,
      'MATCH soundcore Work · 9ABC mac=12:34:56:78:9A:BC '
      'uuid=020cf5da-0000-1000-8000-00805f9b34fb rssi=-50',
    );
    expect(harness.ble.adsSeen, 1);
  });
}
