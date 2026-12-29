import '../protocol/models.dart';

/// Prefix of a canonical ownership id derived from a hardware MAC address.
const String canonicalMacPrefix = 'mac:';

final RegExp _macSeparators = RegExp(r'[:\-\s]');
final RegExp _macHexDigits = RegExp(r'^[0-9a-f]{12}$');
const String _allZeroMac = '000000000000';

/// '00:7f:1d:3e:5b:97' for any separator style (':', '-', whitespace) or
/// case; null when the input is not a usable MAC (exactly 12 hex digits, not
/// all zero).
String? normalizeMacAddress(String? raw) {
  if (raw == null) return null;
  final hex = raw.replaceAll(_macSeparators, '').toLowerCase();
  if (!_macHexDigits.hasMatch(hex) || hex == _allZeroMac) return null;
  return '${hex.substring(0, 2)}:${hex.substring(2, 4)}:${hex.substring(4, 6)}:'
      '${hex.substring(6, 8)}:${hex.substring(8, 10)}:${hex.substring(10, 12)}';
}

/// `mac:<normalized>` when the device has a usable MAC, else `device.id`
/// verbatim; null device -> null. Never consults serial numbers.
String? canonicalDeviceOwnershipId(ScannedDevice? device) {
  if (device == null) return null;
  final mac = normalizeMacAddress(device.macAddress);
  return mac == null ? device.id : '$canonicalMacPrefix$mac';
}

/// True when a and b name the same physical recorder: identical/equal
/// non-empty raw id, or both have usable MACs that normalise equal. Two
/// different raw ids without usable MACs are never the same recorder.
bool sameRecorderDevice(ScannedDevice? a, ScannedDevice? b) {
  if (a == null || b == null) return false;
  if (a.id.isNotEmpty && (identical(a, b) || a.id == b.id)) return true;
  final macA = normalizeMacAddress(a.macAddress);
  if (macA == null) return false;
  final macB = normalizeMacAddress(b.macAddress);
  return macB != null && macA == macB;
}
