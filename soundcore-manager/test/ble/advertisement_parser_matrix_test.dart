// Advertisement parsing matrix for soundcore Work (D3200) discovery.
//
// macOS CoreBluetooth occasionally drops the local name, reorders or omits
// service UUIDs, and reports the same physical recorder under more than one
// transient identifier. `AdvertisementParser` is deliberately lenient, so this
// suite pins the full decision matrix with synthetic `ScanResult` fixtures:
// UUID forms (forward, byte-reversed, short), service-data-only advertisements,
// the combined manufacturer-data layout (`AdvertisementData.msd` prefixes the
// two-byte manufacturer id), name family hints, display-name formatting and
// the diagnostic summary line.
//
// Pure Dart fixtures: no BLE radio, platform channel, network or device.

import 'package:anker_recorder/ble/advertisement.dart';
import 'package:anker_recorder/ble/uuids.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';

const _advId = 'AA:BB:CC:DD:EE:01';

/// Builds a synthetic scan result with a fixed timestamp.
ScanResult _scan({
  String id = _advId,
  String advName = '',
  List<Guid> services = const <Guid>[],
  Map<Guid, List<int>> serviceData = const <Guid, List<int>>{},
  Map<int, List<int>> manufacturerData = const <int, List<int>>{},
  int rssi = -50,
  bool connectable = true,
}) {
  return ScanResult(
    device: BluetoothDevice.fromId(id),
    advertisementData: AdvertisementData(
      advName: advName,
      txPowerLevel: null,
      appearance: null,
      connectable: connectable,
      manufacturerData: manufacturerData,
      serviceData: serviceData,
      serviceUuids: services,
    ),
    rssi: rssi,
    timeStamp: DateTime.utc(2026, 1, 5, 12),
  );
}

/// Encodes raw combined manufacturer bytes into `manufacturerData`.
///
/// `AdvertisementData.msd` prepends the two-byte manufacturer id
/// (`[id & 0xFF, id >> 8 & 0xFF]`) to the value, so reverse-splitting the first
/// two combined bytes here makes the parser observe [combined] verbatim.
Map<int, List<int>> _msdFromCombined(List<int> combined) {
  expect(combined.length, greaterThanOrEqualTo(2));
  final manufacturerId =
      (combined[0] & 0xFF) | ((combined[1] & 0xFF) << 8);
  return <int, List<int>>{manufacturerId: combined.sublist(2)};
}

ScanResult _scanWithCombinedMsd(
  List<int> combined, {
  String id = _advId,
  String advName = '',
  List<Guid> services = const <Guid>[],
  Map<Guid, List<int>> serviceData = const <Guid, List<int>>{},
  int rssi = -50,
}) {
  return _scan(
    id: id,
    advName: advName,
    services: services,
    serviceData: serviceData,
    manufacturerData: _msdFromCombined(combined),
    rssi: rssi,
  );
}

/// 14-byte combined payload: 6-byte MAC, flags, reserved byte, 6-byte mark.
List<int> _combinedWithMark(
  String mark, {
  int flag = 0x00,
  List<int> mac = const <int>[0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC],
}) {
  final markBytes = mark.codeUnits;
  expect(markBytes, hasLength(6), reason: 'mark must be exactly six bytes');
  return <int>[...mac, flag, 0x00, ...markBytes];
}

void main() {
  group('fromAny / tryParse non-matching peripherals', () {
    test('fromAny keeps unknown peripherals with their advertised fields', () {
      final unrelatedGuid = Guid('0000180f');
      final result = AdvertisementParser.fromAny(
        _scan(
          id: 'dev-1',
          advName: 'Keyboard',
          services: [unrelatedGuid, Guid('0000180a')],
          rssi: -70,
        ),
      );

      expect(result.id, 'dev-1');
      expect(result.name, 'Keyboard');
      expect(result.rssi, -70);
      expect(result.advName, 'Keyboard');
      expect(
        result.serviceUuid,
        unrelatedGuid.str128,
        reason: 'fromAny reports the first advertised service verbatim',
      );
      expect(result.isD3200, isFalse);
      expect(result.productCode, isNull);
      expect(result.macAddress, isNull);
      expect(result.deviceColor, isNull);
      expect(result.channelId, isNull);
      expect(result.manufacturerMark, isNull);
      expect(result.isBoundAdvertised, isFalse);
    });

    test('fromAny falls back to a stable placeholder name without names', () {
      final result = AdvertisementParser.fromAny(
        _scan(id: 'dev-2', rssi: -90, connectable: false),
      );

      expect(result.id, 'dev-2');
      expect(result.name, '未知 BLE 设备');
      expect(result.rssi, -90);
      expect(result.advName, isNull);
      expect(result.serviceUuid, isNull);
      expect(result.isD3200, isFalse);
    });

    test('fromAny returns the parsed device when tryParse matches', () {
      final scan = _scan(
        id: 'dev-3',
        advName: 'soundcore Work',
        services: [AnkerUuids.d3200Service],
        rssi: -40,
      );
      final parsed = AdvertisementParser.tryParse(scan)!;
      final result = AdvertisementParser.fromAny(scan);

      expect(result.id, parsed.id);
      expect(result.name, parsed.name);
      expect(result.isD3200, isTrue);
      expect(result.productCode, 'D3200');
      expect(result.serviceUuid, AnkerUuids.d3200Service.str128);
      expect(result.advName, 'soundcore Work');
    });

    test('tryParse returns null for an unrelated peripheral', () {
      final result = AdvertisementParser.tryParse(
        _scan(
          advName: 'Keyboard',
          services: [Guid('0000180f')],
          manufacturerData: const <int, List<int>>{
            0x004C: <int>[0x02, 0x15],
          },
        ),
      );

      expect(result, isNull);
    });
  });

  group('service UUID identity forms', () {
    test('forward D3200 service marks the device as D3200', () {
      final parsed = AdvertisementParser.tryParse(
        _scan(services: [AnkerUuids.d3200Service]),
      )!;

      expect(parsed.isD3200, isTrue);
      expect(parsed.productCode, 'D3200');
      expect(parsed.serviceUuid, '020cf5da-0000-1000-8000-00805f9b34fb');
      expect(parsed.name, 'soundcore Work');
    });

    test('uppercase D3200 service normalizes to the same identity', () {
      final parsed = AdvertisementParser.tryParse(
        _scan(
          services: [
            Guid('020CF5DA-0000-1000-8000-00805F9B34FB'),
          ],
        ),
      )!;

      expect(parsed.isD3200, isTrue);
      expect(parsed.serviceUuid, '020cf5da-0000-1000-8000-00805f9b34fb');
    });

    test('byte-reversed D3200 service is recognized as D3200', () {
      final reversed = Guid('daf50c02-0000-1000-8000-00805f9b34fb');
      final parsed = AdvertisementParser.tryParse(
        _scan(services: [reversed]),
      )!;

      expect(parsed.isD3200, isTrue);
      expect(parsed.productCode, 'D3200');
      expect(parsed.serviceUuid, reversed.str128);
    });

    test('short F5DA forms select the soundcore family without D3200 identity',
        () {
      for (final guid in <Guid>[Guid('f5da'), Guid('1234f5da')]) {
        final parsed = AdvertisementParser.tryParse(
          _scan(services: [guid]),
        );
        expect(
          parsed,
          isNotNull,
          reason: 'service ${guid.str128} identifies the soundcore family',
        );
        expect(parsed!.isD3200, isFalse);
        expect(parsed.productCode, 'SOUNDCORE');
        expect(parsed.name, 'soundcore device');
        expect(parsed.serviceUuid, guid.str128);
        expect(parsed.macAddress, isNull);
        expect(parsed.manufacturerMark, isNull);
      }

      final short = AdvertisementParser.tryParse(
        _scan(services: [Guid('f5da')]),
      )!;
      expect(short.serviceUuid, '0000f5da-0000-1000-8000-00805f9b34fb');
      final prefixed = AdvertisementParser.tryParse(
        _scan(services: [Guid('1234f5da')]),
      )!;
      expect(prefixed.serviceUuid, '1234f5da-0000-1000-8000-00805f9b34fb');
    });

    test('DAF5 32-bit form is byte-reversed before matching', () {
      final d3200Reversed = AdvertisementParser.tryParse(
        _scan(services: [Guid('daf50c02')]),
      )!;
      expect(d3200Reversed.isD3200, isTrue);
      expect(d3200Reversed.productCode, 'D3200');
      expect(
        d3200Reversed.serviceUuid,
        'daf50c02-0000-1000-8000-00805f9b34fb',
      );

      final familyReversed = AdvertisementParser.tryParse(
        _scan(services: [Guid('daf51234')]),
      )!;
      expect(familyReversed.isD3200, isFalse);
      expect(familyReversed.productCode, 'SOUNDCORE');
      expect(familyReversed.serviceUuid, 'daf51234-0000-1000-8000-00805f9b34fb');
      expect(familyReversed.name, 'soundcore device');

      // A 16-bit DAF5 UUID expands to 0000DAF5... and does not take the
      // DAF5-prefix reversal path.
      expect(
        AdvertisementParser.tryParse(_scan(services: [Guid('daf5')])),
        isNull,
      );
      expect(
        AdvertisementParser.tryParse(_scan(services: [Guid('0000daf5')])),
        isNull,
      );
    });

    test('DAF5-prefixed-looking UUID without the reversed bytes is ignored',
        () {
      expect(
        AdvertisementParser.tryParse(
          _scan(services: [Guid('1234daf5')]),
        ),
        isNull,
      );
    });

    test('D3200 only in serviceData is recognized and selected', () {
      final parsed = AdvertisementParser.tryParse(
        _scan(
          services: [Guid('0000180f')],
          serviceData: <Guid, List<int>>{
            AnkerUuids.d3200Service: const <int>[0x01, 0x02],
          },
        ),
      )!;

      expect(parsed.isD3200, isTrue);
      expect(parsed.productCode, 'D3200');
      expect(
        parsed.serviceUuid,
        AnkerUuids.d3200Service.str128,
        reason: 'the D3200 service wins over a preceding unrelated service',
      );
    });

    test('serviceData-only advertisement without serviceUuids parses', () {
      final parsed = AdvertisementParser.tryParse(
        _scan(
          serviceData: <Guid, List<int>>{
            AnkerUuids.d3200Service: const <int>[0x01],
          },
        ),
      )!;

      expect(parsed.isD3200, isTrue);
      expect(parsed.serviceUuid, AnkerUuids.d3200Service.str128);
    });

    test('byte-reversed UUID in serviceData is recognized', () {
      final reversed = Guid('daf50c02-0000-1000-8000-00805f9b34fb');
      final parsed = AdvertisementParser.tryParse(
        _scan(
          serviceData: <Guid, List<int>>{reversed: const <int>[0x01]},
        ),
      )!;

      expect(parsed.isD3200, isTrue);
      expect(parsed.serviceUuid, reversed.str128);
    });
  });

  group('manufacturer data layout', () {
    test('combined MAC, flags and soundc mark parse from a 14-byte block', () {
      final combined = _combinedWithMark(
        'soundc',
        flag: 0x11,
        mac: const <int>[0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC],
      );
      expect(combined, hasLength(14));
      final parsed = AdvertisementParser.tryParse(
        _scanWithCombinedMsd(combined),
      )!;

      expect(parsed.macAddress, '12:34:56:78:9A:BC');
      expect(parsed.deviceColor, '1');
      expect(parsed.isBoundAdvertised, isFalse);
      expect(parsed.channelId, '1');
      expect(parsed.manufacturerMark, 'soundc');
      expect(parsed.isD3200, isFalse);
      expect(parsed.productCode, 'SOUNDCORE');
      expect(
        parsed.name,
        'soundcore · 12:34:56…',
        reason: 'a soundcore-family device with a MAC shows its OUI prefix',
      );
    });

    test('flag byte decodes color, binding and channel bits', () {
      const cases = <int, ({String color, bool bound, String channel})>{
        0x11: (color: '1', bound: false, channel: '1'),
        0x70: (color: '0', bound: false, channel: '0'),
        0x80: (color: '0', bound: true, channel: '0'),
        0x0F: (color: '0', bound: false, channel: '15'),
        0x95: (color: '1', bound: true, channel: '5'),
      };
      for (final entry in cases.entries) {
        final combined = <int>[
          0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, entry.key,
        ];
        final parsed = AdvertisementParser.tryParse(
          _scanWithCombinedMsd(
            combined,
            services: [AnkerUuids.d3200Service],
          ),
        );
        expect(
          parsed,
          isNotNull,
          reason: 'flags 0x${entry.key.toRadixString(16)}',
        );
        expect(parsed!.macAddress, '12:34:56:78:9A:BC');
        expect(
          parsed.deviceColor,
          entry.value.color,
          reason: 'color bits for flags 0x${entry.key.toRadixString(16)}',
        );
        expect(
          parsed.isBoundAdvertised,
          entry.value.bound,
          reason: 'bound bit for flags 0x${entry.key.toRadixString(16)}',
        );
        expect(
          parsed.channelId,
          entry.value.channel,
          reason: 'channel bits for flags 0x${entry.key.toRadixString(16)}',
        );
        expect(
          parsed.manufacturerMark,
          isNull,
          reason: 'a 7-byte block is too short for the product mark',
        );
      }
    });

    test('mark family matching: sound, scor and soundc variants', () {
      for (final mark in <String>['SOUNDX', 'SCOR12']) {
        final parsed = AdvertisementParser.tryParse(
          _scanWithCombinedMsd(_combinedWithMark(mark)),
        );
        expect(parsed, isNotNull, reason: 'mark "$mark" is soundcore family');
        expect(parsed!.manufacturerMark, mark);
        expect(parsed.productCode, 'SOUNDCORE');
        expect(parsed.isD3200, isFalse);
      }

      // The mark is masked with 0x7F before matching (top bit is ignored).
      final maskedBytes = 'soundc'.codeUnits.toList();
      maskedBytes[0] |= 0x80;
      final masked = AdvertisementParser.tryParse(
        _scanWithCombinedMsd(<int>[
          0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0x00, 0x00, ...maskedBytes,
        ]),
      )!;
      expect(masked.manufacturerMark, 'soundc');
      expect(masked.productCode, 'SOUNDCORE');
    });

    test('non-matching 14-byte mark is not a soundcore family signal', () {
      expect(
        AdvertisementParser.tryParse(
          _scanWithCombinedMsd(_combinedWithMark('abcdef')),
        ),
        isNull,
      );

      final withService = AdvertisementParser.tryParse(
        _scanWithCombinedMsd(
          _combinedWithMark('abcdef'),
          services: [AnkerUuids.d3200Service],
        ),
      )!;
      expect(withService.isD3200, isTrue);
      expect(withService.manufacturerMark, 'abcdef');
    });

    test('hex heuristics mark f5da and 020cf5 payloads as soundcore family',
        () {
      for (final combined in <List<int>>[
        <int>[0xF5, 0xDA, 0x00, 0x00],
        <int>[0x02, 0x0C, 0xF5, 0x00],
      ]) {
        final parsed = AdvertisementParser.tryParse(
          _scanWithCombinedMsd(combined),
        );
        expect(
          parsed,
          isNotNull,
          reason: 'msd hex ${combined.map((b) => b.toRadixString(16)).join()} '
              'matches the soundcore heuristic',
        );
        expect(parsed!.macAddress, isNull);
        expect(parsed.deviceColor, '0');
        expect(parsed.channelId, '0');
        expect(parsed.isBoundAdvertised, isFalse);
        expect(parsed.manufacturerMark, isNull);
        expect(parsed.productCode, 'SOUNDCORE');
        expect(parsed.name, 'soundcore device');
      }

      expect(
        AdvertisementParser.tryParse(
          _scanWithCombinedMsd(<int>[0x12, 0x34, 0x56, 0x78]),
        ),
        isNull,
      );
    });

    test('6-byte block parses only the MAC; shorter blocks stay safe', () {
      final sixByte = AdvertisementParser.tryParse(
        _scanWithCombinedMsd(
          <int>[0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC],
          services: [AnkerUuids.d3200Service],
        ),
      )!;
      expect(sixByte.macAddress, '12:34:56:78:9A:BC');
      expect(sixByte.deviceColor, '0');
      expect(sixByte.channelId, '0');
      expect(sixByte.isBoundAdvertised, isFalse);
      expect(sixByte.manufacturerMark, isNull);

      final tooShort = AdvertisementParser.tryParse(
        _scanWithCombinedMsd(
          <int>[0x12, 0x34, 0x56, 0x78],
          services: [AnkerUuids.d3200Service],
        ),
      )!;
      expect(tooShort.macAddress, isNull);
      expect(tooShort.deviceColor, '0');
      expect(tooShort.channelId, '0');
      expect(tooShort.manufacturerMark, isNull);
    });

    test('13-byte block has flags but no product mark', () {
      final thirteen = <int>[
        0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0x95, 0x00,
        ...'sound'.codeUnits,
      ];
      expect(thirteen, hasLength(13));
      final parsed = AdvertisementParser.tryParse(
        _scanWithCombinedMsd(
          thirteen,
          services: [AnkerUuids.d3200Service],
        ),
      )!;
      expect(parsed.macAddress, '12:34:56:78:9A:BC');
      expect(parsed.deviceColor, '1');
      expect(parsed.isBoundAdvertised, isTrue);
      expect(parsed.channelId, '5');
      expect(parsed.manufacturerMark, isNull);
    });

    test('multiple manufacturer blocks keep the first MAC and merge flags/mark',
        () {
      final first = <int>[0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF];
      final second = _combinedWithMark('soundc', flag: 0x80);
      final manufacturerData = <int, List<int>>{
        ...(_msdFromCombined(first)),
        ...(_msdFromCombined(second)),
      };
      final parsed = AdvertisementParser.tryParse(
        _scan(manufacturerData: manufacturerData),
      )!;

      expect(
        parsed.macAddress,
        'AA:BB:CC:DD:EE:FF',
        reason: 'the first manufacturer block with six bytes owns the MAC',
      );
      expect(parsed.deviceColor, '0');
      expect(parsed.isBoundAdvertised, isTrue);
      expect(parsed.channelId, '0');
      expect(parsed.manufacturerMark, 'soundc');
      expect(parsed.productCode, 'SOUNDCORE');
      expect(parsed.name, 'soundcore · AA:BB:CC…');
    });
  });

  group('name hints and friendly display names', () {
    test('known name families match without service or manufacturer data', () {
      for (final name in const <String>[
        'soundcore',
        'SoundCor X',
        'd3200',
        'Work sound',
        '录音笔',
        'Anker Record',
      ]) {
        final parsed = AdvertisementParser.tryParse(
          _scan(advName: name),
        );
        expect(
          parsed,
          isNotNull,
          reason: 'name "$name" must be recognized as soundcore family',
        );
      }

      for (final name in const <String>[
        'Keyboard',
        'work',
        'anker',
        'record',
        'sound',
        '未知设备',
      ]) {
        expect(
          AdvertisementParser.tryParse(_scan(advName: name)),
          isNull,
          reason: 'name "$name" alone is not a soundcore signal',
        );
      }
    });

    test('work + sound name yields D3200 product code', () {
      final parsed = AdvertisementParser.tryParse(
        _scan(advName: 'Work sound'),
      )!;
      expect(parsed.productCode, 'D3200');
      expect(parsed.isD3200, isTrue);
      expect(parsed.name, 'Work sound');
    });

    test('non-soundcore local name is wrapped for display', () {
      final parsed = AdvertisementParser.tryParse(
        _scan(
          advName: 'AB12',
          services: [AnkerUuids.d3200Service],
        ),
      )!;
      expect(parsed.name, 'soundcore Work (AB12)');
      expect(parsed.isD3200, isTrue);
      expect(parsed.productCode, 'D3200');
    });

    test('soundcore / work / d3200 local names are kept verbatim', () {
      final soundcoreName = AdvertisementParser.tryParse(
        _scan(
          advName: 'soundcore Work',
          services: [AnkerUuids.d3200Service],
        ),
      )!;
      expect(soundcoreName.name, 'soundcore Work');

      final d3200Name = AdvertisementParser.tryParse(
        _scan(
          advName: '  D3200 Mic  ',
          services: [AnkerUuids.d3200Service],
        ),
      )!;
      expect(
        d3200Name.name,
        'D3200 Mic',
        reason: 'the best local name is trimmed before matching and display',
      );
    });

    test('Chinese and Anker Record names receive the wrapper', () {
      expect(
        AdvertisementParser.tryParse(_scan(advName: '录音笔'))!.name,
        'soundcore Work (录音笔)',
      );
      expect(
        AdvertisementParser.tryParse(_scan(advName: 'Anker Record'))!.name,
        'soundcore Work (Anker Record)',
      );
    });

    test('D3200 device with MAC uses the last four MAC digits as suffix', () {
      final parsed = AdvertisementParser.tryParse(
        _scanWithCombinedMsd(
          <int>[0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC],
          services: [AnkerUuids.d3200Service],
        ),
      )!;
      expect(parsed.macAddress, '12:34:56:78:9A:BC');
      expect(parsed.name, 'soundcore Work · 9ABC');
    });

    test('D3200 device without names or MAC uses the plain default name', () {
      final parsed = AdvertisementParser.tryParse(
        _scan(services: [AnkerUuids.d3200Service]),
      )!;
      expect(parsed.name, 'soundcore Work');
      expect(parsed.macAddress, isNull);
    });

    test('SOUNDCORE family with a MAC uses the OUI prefix', () {
      final parsed = AdvertisementParser.tryParse(
        _scanWithCombinedMsd(_combinedWithMark('soundc')),
      )!;
      expect(parsed.productCode, 'SOUNDCORE');
      expect(parsed.isD3200, isFalse);
      expect(parsed.name, 'soundcore · 12:34:56…');
    });

    test('SOUNDCORE family without MAC falls back to soundcore device', () {
      final parsed = AdvertisementParser.tryParse(
        _scan(
          serviceData: <Guid, List<int>>{
            Guid('f5da'): const <int>[0x01],
          },
        ),
      )!;
      expect(parsed.productCode, 'SOUNDCORE');
      expect(parsed.macAddress, isNull);
      expect(parsed.name, 'soundcore device');
      expect(parsed.serviceUuid, '0000f5da-0000-1000-8000-00805f9b34fb');
    });
  });

  group('debugSummary', () {
    test('formats rssi, name, connectable, services and manufacturer data',
        () {
      final result = AdvertisementParser.debugSummary(
        _scan(
          id: 'AA:BB:CC:DD:EE:01',
          advName: 'soundcore Work',
          services: [AnkerUuids.d3200Service],
          serviceData: <Guid, List<int>>{
            Guid('0000f5da'): const <int>[0x01],
          },
          manufacturerData: const <int, List<int>>{
            0x1234: <int>[0xAB, 0xCD],
          },
          rssi: -55,
        ),
      );

      expect(
        result,
        'rssi=-55 name="soundcore Work" connectable=true '
        'svc=[020cf5da-0000-1000-8000-00805f9b34fb] '
        'svcData=[0000f5da-0000-1000-8000-00805f9b34fb] '
        'mfg=[0x1234:abcd] id=AA:BB:CC:DD:EE:01',
      );
    });

    test('formats empty advertisement fields without throwing', () {
      final result = AdvertisementParser.debugSummary(
        _scan(id: 'x', rssi: -90, connectable: false),
      );

      expect(
        result,
        'rssi=-90 name="" connectable=false '
        'svc=[] svcData=[] mfg=[] id=x',
      );
    });

    test('joins multiple services and manufacturer entries', () {
      final result = AdvertisementParser.debugSummary(
        _scan(
          id: 'multi',
          advName: 'Soundcore',
          services: [Guid('180f'), Guid('180a')],
          manufacturerData: const <int, List<int>>{
            0x01: <int>[0x00, 0x0F],
            0xABCD: <int>[0xFF],
          },
          rssi: -42,
        ),
      );

      expect(
        result,
        'rssi=-42 name="Soundcore" connectable=true '
        'svc=[0000180f-0000-1000-8000-00805f9b34fb,'
        '0000180a-0000-1000-8000-00805f9b34fb] '
        'svcData=[] '
        'mfg=[0x1:000f|0xabcd:ff] id=multi',
      );
    });
  });

  test('ScannedDevice built by the parser carries the canonical fields', () {
    final parsed = AdvertisementParser.tryParse(
      _scanWithCombinedMsd(
        _combinedWithMark(
          'soundc',
          flag: 0x95,
          mac: const <int>[0x00, 0x1A, 0x7D, 0xDA, 0x12, 0x34],
        ),
        services: [AnkerUuids.d3200Service],
        advName: 'soundcore Work',
        rssi: -33,
      ),
    )!;

    expect(parsed, isA<ScannedDevice>());
    expect(parsed.id, _advId);
    expect(parsed.rssi, -33);
    expect(parsed.advName, 'soundcore Work');
    expect(parsed.productCode, 'D3200');
    expect(parsed.serviceUuid, '020cf5da-0000-1000-8000-00805f9b34fb');
    expect(parsed.macAddress, '00:1A:7D:DA:12:34');
    expect(parsed.deviceColor, '1');
    expect(parsed.channelId, '5');
    expect(parsed.isBoundAdvertised, isTrue);
    expect(parsed.isD3200, isTrue);
    expect(parsed.manufacturerMark, 'soundc');
  });
}
