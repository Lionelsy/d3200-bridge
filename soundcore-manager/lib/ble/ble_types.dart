/// Pure Dart BLE value types shared by the BLE service and its transport port.
///
/// These replace the retired third-party plugin's value classes with a small,
/// self-contained set: a canonical-string [Guid], advertisement, scan result
/// and state enums. Nothing here touches a platform channel.
library;

/// Adapter state mirror shared with the native channel's wire strings.
enum BluetoothAdapterState {
  unknown,
  unavailable,
  unauthorized,
  turningOn,
  on,
  turningOff,
  off,
}

/// Per-device GATT connection state.
enum BluetoothConnectionState { disconnected, connected }

/// 128-bit UUID with canonical lower-case hyphenated string representation.
///
/// Accepts 4, 8, 32 or 36 characters of case-insensitive hexadecimal with
/// optional hyphens. 16-bit (4 hex) and 32-bit (8 hex) inputs are expanded
/// with the Bluetooth base UUID suffix; an empty input maps to the all-zero
/// UUID. Any other length or non-hexadecimal character throws
/// [FormatException].
class Guid {
  Guid(String input) : hex = _normalise(input);

  /// 32 lower-case hexadecimal digits without hyphens.
  final String hex;

  static const String _baseSuffix = '00001000800000805f9b34fb';
  static const String _zeroHex = '00000000000000000000000000000000';
  static final RegExp _hexPattern = RegExp(r'^[0-9a-f]+$');

  static String _normalise(String input) {
    if (input.isEmpty) return _zeroHex;
    final stripped = input.replaceAll('-', '').toLowerCase();
    if (stripped.isEmpty || !_hexPattern.hasMatch(stripped)) {
      throw FormatException('Invalid UUID: "$input"');
    }
    switch (stripped.length) {
      case 4:
        return '0000$stripped$_baseSuffix';
      case 8:
        return '$stripped$_baseSuffix';
      case 32:
        return stripped;
      default:
        throw FormatException('Invalid UUID: "$input"');
    }
  }

  /// Lower-case 128-bit hyphenated form (`8-4-4-4-12`).
  String get str128 =>
      '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';

  /// Shortest canonical form: 4 hex digits for 16-bit Bluetooth UUIDs, 8 for
  /// 32-bit Bluetooth UUIDs, otherwise [str128].
  String get str {
    final full = str128;
    if (full.startsWith('0000') &&
        full.endsWith('-0000-1000-8000-00805f9b34fb')) {
      return full.substring(4, 8);
    }
    if (full.endsWith('-0000-1000-8000-00805f9b34fb')) {
      return full.substring(0, 8);
    }
    return full;
  }

  @override
  String toString() => str;

  @override
  bool operator ==(Object other) => other is Guid && other.hex == hex;

  @override
  int get hashCode => hex.hashCode;
}

/// GATT characteristic property flags.
class CharacteristicProperties {
  const CharacteristicProperties({
    this.read = false,
    this.write = false,
    this.writeWithoutResponse = false,
    this.notify = false,
    this.indicate = false,
  });

  final bool read;
  final bool write;
  final bool writeWithoutResponse;
  final bool notify;
  final bool indicate;
}

/// Decoded advertisement payload from one scan result.
class AdvertisementData {
  const AdvertisementData({
    required this.advName,
    required this.connectable,
    required this.manufacturerData,
    required this.serviceData,
    required this.serviceUuids,
    this.txPowerLevel,
  });

  final String advName;
  final bool connectable;
  final int? txPowerLevel;

  /// Manufacturer-specific data keyed by company identifier; each value is the
  /// payload after the two-byte company identifier.
  final Map<int, List<int>> manufacturerData;
  final Map<Guid, List<int>> serviceData;
  final List<Guid> serviceUuids;

  /// Raw manufacturer data byte-for-byte as CoreBluetooth delivered it: the
  /// two company-identifier bytes (little endian) followed by the payload.
  List<List<int>> get msd => [
    for (final entry in manufacturerData.entries)
      <int>[
        entry.key & 0xFF,
        (entry.key >> 8) & 0xFF,
        ...entry.value,
      ],
  ];
}

/// One scanned peripheral and its decoded advertisement.
class ScanResult {
  const ScanResult({
    required this.remoteId,
    required this.advertisementData,
    required this.rssi,
    required this.timeStamp,
    this.platformName = '',
  });

  final String remoteId;
  final String platformName;
  final AdvertisementData advertisementData;
  final int rssi;
  final DateTime timeStamp;
}
