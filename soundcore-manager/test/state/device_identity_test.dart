// Canonical recorder ownership identity helpers.
//
// macOS CoreBluetooth rotates the peripheral UUID of the same physical
// recorder, so ownership keys prefer the stable hardware MAC address
// (`mac:<normalised>`) and fall back to the raw BLE id only for devices
// without a usable MAC. These helpers are pure: no device, socket or disk.

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/device_identity.dart';
import 'package:flutter_test/flutter_test.dart';

ScannedDevice _device(String id, {String? macAddress}) => ScannedDevice(
  id: id,
  name: 'soundcore Work',
  rssi: -50,
  macAddress: macAddress,
);

void main() {
  test(
    'normalizeMacAddress canonicalizes separator style, case and whitespace',
    () {
      const normalised = '00:7f:1d:3e:5b:97';
      expect(normalizeMacAddress('00:7F:1D:3E:5B:97'), normalised);
      expect(normalizeMacAddress('00-7f-1d-3e-5b-97'), normalised);
      expect(normalizeMacAddress(' 007f1d3e5b97 '), normalised);
      expect(normalizeMacAddress('00 7F 1D 3E 5B 97'), normalised);
      expect(normalizeMacAddress('00:7f-1d 3e:5b-97'), normalised);
      expect(normalizeMacAddress(''), isNull);
      expect(normalizeMacAddress('00:7f'), isNull);
      expect(normalizeMacAddress('00:7f:1d:3e:5b:9g'), isNull);
      expect(normalizeMacAddress('00:7f:1d:3e:5b:970'), isNull);
      expect(normalizeMacAddress('00:00:00:00:00:00'), isNull);
      expect(normalizeMacAddress(null), isNull);
    },
  );

  test(
    'canonicalDeviceOwnershipId prefers mac: and falls back to raw device.id',
    () {
      expect(canonicalMacPrefix, 'mac:');
      expect(
        canonicalDeviceOwnershipId(
          _device('uuid-1', macAddress: '00:7F:1D:3E:5B:97'),
        ),
        'mac:00:7f:1d:3e:5b:97',
      );
      expect(
        canonicalDeviceOwnershipId(
          _device('uuid-2', macAddress: ' 00-7f-1d-3e-5b-97 '),
        ),
        'mac:00:7f:1d:3e:5b:97',
      );
      expect(canonicalDeviceOwnershipId(_device('dev-a')), 'dev-a');
      expect(
        canonicalDeviceOwnershipId(
          _device('dev-b', macAddress: '00:00:00:00:00:00'),
        ),
        'dev-b',
        reason: 'an all-zero MAC is not usable and falls back to the raw id',
      );
      expect(canonicalDeviceOwnershipId(null), isNull);
    },
  );

  test(
    'sameRecorderDevice matches same raw id or same normalised MAC only',
    () {
      final oldUnit = _device('uuid-old', macAddress: '00:7F:1D:3E:5B:97');
      final rotatedUnit = _device('uuid-new', macAddress: '00-7f-1d-3e-5b-97');
      final otherMac = _device('uuid-other', macAddress: '11:22:33:44:55:66');
      final maclessA = _device('dev-a');
      final maclessB = _device('dev-b');

      expect(sameRecorderDevice(oldUnit, oldUnit), isTrue);
      expect(sameRecorderDevice(maclessA, _device('dev-a')), isTrue);
      expect(
        sameRecorderDevice(oldUnit, _device('uuid-old')),
        isTrue,
        reason: 'an equal non-empty raw id names the same recorder',
      );
      expect(
        sameRecorderDevice(oldUnit, rotatedUnit),
        isTrue,
        reason:
            'the same MAC under different separators and UUIDs is one recorder',
      );
      expect(sameRecorderDevice(oldUnit, otherMac), isFalse);
      expect(sameRecorderDevice(maclessA, maclessB), isFalse);
      expect(
        sameRecorderDevice(
          _device('dev-c', macAddress: 'not-a-mac'),
          _device('dev-d', macAddress: 'not-a-mac'),
        ),
        isFalse,
        reason:
            'unusable MACs never make two different raw ids the same device',
      );
      expect(sameRecorderDevice(oldUnit, null), isFalse);
      expect(sameRecorderDevice(null, oldUnit), isFalse);
      expect(sameRecorderDevice(null, null), isFalse);
    },
  );
}
