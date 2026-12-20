// Value-type contracts for the Dart BLE layer.
//
// Guid normalizes 4/8/32/36-character hexadecimal inputs (case-insensitive,
// optional hyphens), expands short forms with the Bluetooth base UUID, and
// formats the shortest canonical string. AdvertisementData.msd reconstructs
// the raw CoreBluetooth manufacturer data byte for byte so the D3200 parser's
// MAC-at-offset-0 layout survives the split into `{companyId: payload}`.

import 'package:anker_recorder/ble/ble_types.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Guid', () {
    test('normalizes 16-bit, 32-bit, 128-bit and hyphenless forms', () {
      final short16 = Guid('7777');
      expect(short16.hex, '0000777700001000800000805f9b34fb');
      expect(short16.str128, '00007777-0000-1000-8000-00805f9b34fb');
      expect(short16.str, '7777');

      final short32 = Guid('020CF5DA');
      expect(short32.hex, '020cf5da00001000800000805f9b34fb');
      expect(short32.str128, '020cf5da-0000-1000-8000-00805f9b34fb');
      expect(short32.str, '020cf5da');

      final hyphenless = Guid('020CF5DA00001000800000805F9B34FB');
      expect(hyphenless, short32);
      expect(hyphenless.hex, short32.hex);

      final full = Guid('12345678-ABCD-EF01-2345-6789ABCDEF01');
      expect(full.hex, '12345678abcdef0123456789abcdef01');
      expect(full.str128, '12345678-abcd-ef01-2345-6789abcdef01');
      expect(full.str, '12345678-abcd-ef01-2345-6789abcdef01');
      expect(full.toString(), full.str128);
    });

    test('accepts optional hyphens and upper case anywhere', () {
      expect(
        Guid('00007777-0000-1000-8000-00805F9B34FB'),
        Guid('0000777700001000800000805f9b34fb'),
      );
      expect(Guid('00-00-77-77'), Guid('7777'));
      expect(Guid('00007777').str, '7777');
      expect(Guid('00000000-0000-1000-8000-00805f9b34fb').str, '0000');
    });

    test('empty input maps to the all-zero UUID', () {
      final empty = Guid('');
      expect(empty.hex, '00000000000000000000000000000000');
      expect(empty.str128, '00000000-0000-0000-0000-000000000000');
      expect(empty.str, '00000000-0000-0000-0000-000000000000');
    });

    test('rejects invalid lengths and non-hex characters', () {
      for (final invalid in const <String>[
        '1',
        '12',
        '123',
        '12345',
        '123456',
        '1234567',
        '123456789',
        '00007777-0000-1000-8000-00805f9b34f',
        '00007777-0000-1000-8000-00805f9b34fb0',
        'gggg',
        '0000777g',
        '12345678-1234-1234-1234-1234567890xz',
        ' 7777',
        '-',
        '----',
      ]) {
        expect(
          () => Guid(invalid),
          throwsFormatException,
          reason: 'Guid("$invalid") must be rejected',
        );
      }
    });

    test('equality and hashCode follow the canonical hex', () {
      final a = Guid('00008888-0000-1000-8000-00805F9B34FB');
      final b = Guid('8888');
      final c = Guid('00008889-0000-1000-8000-00805f9b34fb');
      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a == c, isFalse);
      expect({a, b, c}, hasLength(2));
    });
  });

  group('CharacteristicProperties', () {
    test('defaults to all false and stores each flag', () {
      const defaults = CharacteristicProperties();
      expect(defaults.read, isFalse);
      expect(defaults.write, isFalse);
      expect(defaults.writeWithoutResponse, isFalse);
      expect(defaults.notify, isFalse);
      expect(defaults.indicate, isFalse);

      const all = CharacteristicProperties(
        read: true,
        write: true,
        writeWithoutResponse: true,
        notify: true,
        indicate: true,
      );
      expect(all.read, isTrue);
      expect(all.write, isTrue);
      expect(all.writeWithoutResponse, isTrue);
      expect(all.notify, isTrue);
      expect(all.indicate, isTrue);
    });
  });

  group('AdvertisementData.msd', () {
    test('reconstructs each raw manufacturer payload byte for byte', () {
      const raw = <int>[0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0x01, 0x23];
      const companyId = 0x3412; // little-endian 0x12, 0x34
      final adv = AdvertisementData(
        advName: 'soundcore Work',
        connectable: true,
        manufacturerData: <int, List<int>>{companyId: raw.sublist(2)},
        serviceData: const <Guid, List<int>>{},
        serviceUuids: const <Guid>[],
      );
      expect(adv.msd, hasLength(1));
      expect(adv.msd.single, raw);
    });

    test('guards the D3200 MAC-at-offset-0 layout across multiple entries', () {
      const macAndFlags = <int>[
        0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0x01, // MAC at offset 0
        0x91, 0x00, // flags + reserved
        0x73, 0x6F, 0x75, 0x6E, 0x64, 0x63, // "soundc"
      ];
      final companyA = macAndFlags[0] | (macAndFlags[1] << 8);
      const otherRaw = <int>[0xFF, 0x00, 0x07];
      const companyB = 0x00FF;
      final adv = AdvertisementData(
        advName: '',
        connectable: false,
        manufacturerData: <int, List<int>>{
          companyA: macAndFlags.sublist(2),
          companyB: otherRaw.sublist(2),
        },
        serviceData: const <Guid, List<int>>{},
        serviceUuids: const <Guid>[],
      );
      expect(adv.msd, hasLength(2));
      expect(adv.msd[0], macAndFlags);
      expect(adv.msd[1], otherRaw);
      expect(adv.msd[0].sublist(0, 6), <int>[
        0xAA,
        0xBB,
        0xCC,
        0xDD,
        0xEE,
        0x01,
      ]);
      expect(adv.msd[0][6], 0x91, reason: 'flags byte at offset 6');
      expect(
        String.fromCharCodes(adv.msd[0].sublist(8, 14)),
        'soundc',
        reason: 'product mark at offset 8-13',
      );
    });

    test('is empty without manufacturer data', () {
      final adv = AdvertisementData(
        advName: '',
        connectable: true,
        manufacturerData: const <int, List<int>>{},
        serviceData: const <Guid, List<int>>{},
        serviceUuids: const <Guid>[],
        txPowerLevel: -4,
      );
      expect(adv.msd, isEmpty);
      expect(adv.txPowerLevel, -4);
    });
  });

  group('ScanResult and state enums', () {
    test('ScanResult exposes flattened fields with an empty default name', () {
      final stamp = DateTime.utc(2026, 12, 20);
      final result = ScanResult(
        remoteId: 'AA:BB:CC:DD:EE:01',
        advertisementData: AdvertisementData(
          advName: 'soundcore Work',
          connectable: true,
          manufacturerData: const <int, List<int>>{},
          serviceData: const <Guid, List<int>>{},
          serviceUuids: <Guid>[Guid('020cf5da')],
        ),
        rssi: -48,
        timeStamp: stamp,
      );
      expect(result.remoteId, 'AA:BB:CC:DD:EE:01');
      expect(result.platformName, '');
      expect(result.rssi, -48);
      expect(result.timeStamp, stamp);
      expect(result.advertisementData.advName, 'soundcore Work');
      expect(result.advertisementData.serviceUuids.single.toString(), '020cf5da');

      final named = ScanResult(
        remoteId: 'id',
        platformName: 'soundcore Work',
        advertisementData: result.advertisementData,
        rssi: -50,
        timeStamp: stamp,
      );
      expect(named.platformName, 'soundcore Work');
    });

    test('state enum names match the wire strings', () {
      expect(BluetoothAdapterState.values.map((s) => s.name), <String>[
        'unknown',
        'unavailable',
        'unauthorized',
        'turningOn',
        'on',
        'turningOff',
        'off',
      ]);
      expect(BluetoothConnectionState.values.map((s) => s.name), <String>[
        'disconnected',
        'connected',
      ]);
    });
  });
}
