import 'dart:typed_data';

/// Binary framing for soundcore Work / D3200 (reverse-engineered device
/// protocol; no public protocol specification is shipped with this repo).
class ProtocolFrame {
  ProtocolFrame._();

  static const List<int> txMagic = [0x08, 0xEE, 0x00, 0x00, 0x00];
  static const List<int> rxMagic = [0x09, 0xFF, 0x00, 0x00];

  /// Build phone → device command.
  ///
  /// Layout:
  /// `08 EE 00 00 00 | cmdType | cmdId | len_lo | len_hi | [payload...] | checksum`
  static Uint8List encode({
    required int cmdType,
    required int cmdId,
    List<int> payload = const [],
  }) {
    final bodyLen =
        5 + 2 + 2 + payload.length + 1; // magic+type+id + len + payload + csum
    final out = BytesBuilder(copy: false);
    out.add(txMagic);
    out.addByte(cmdType & 0xFF);
    out.addByte(cmdId & 0xFF);
    out.addByte(bodyLen & 0xFF);
    out.addByte((bodyLen >> 8) & 0xFF);
    if (payload.isNotEmpty) {
      out.add(payload);
    }
    final withoutCsum = out.toBytes();
    final csum = checksum(withoutCsum);
    return Uint8List.fromList([...withoutCsum, csum]);
  }

  static int checksum(List<int> data) {
    var sum = 0;
    for (final b in data) {
      sum = (sum + (b & 0xFF)) & 0xFF;
    }
    return sum;
  }

  static bool verifyChecksum(List<int> packet) {
    if (packet.length < 2) return false;
    final expected = packet.last & 0xFF;
    return checksum(packet.sublist(0, packet.length - 1)) == expected;
  }

  static bool isRxHeader(List<int> data, [int offset = 0]) {
    if (data.length < offset + 4) return false;
    return data[offset] == 0x09 &&
        data[offset + 1] == 0xFF &&
        data[offset + 2] == 0x00 &&
        data[offset + 3] == 0x00;
  }

  /// Hard upper bound for one RX frame. A corrupted length field used to pin
  /// the whole RX buffer at 65535 bytes; legitimate protocol frames are far
  /// smaller (a 160-byte slice frame is 174 bytes; a full file-list page is a
  /// few KB).
  static const int maxFrameLength = 16384;

  /// Reassemble complete RX packets from a stream buffer.
  static List<DecodedPacket> processBuffer(List<int> buffer) {
    final results = <DecodedPacket>[];
    var i = 0;
    while (i + 10 <= buffer.length) {
      // hunt for header
      var found = -1;
      for (var j = i; j <= buffer.length - 10; j++) {
        if (isRxHeader(buffer, j)) {
          found = j;
          break;
        }
      }
      if (found < 0) {
        // No header in the scanned range: keep only the last 9 bytes, which
        // may be the start of a header once more bytes arrive. Everything
        // before them was proven not to be a header, so it is safe to drop.
        if (buffer.length - i > 9) i = buffer.length - 9;
        break;
      }
      i = found;
      final totalLen = (buffer[i + 7] & 0xFF) | ((buffer[i + 8] & 0xFF) << 8);
      if (totalLen < 10 || totalLen > maxFrameLength) {
        // Corrupt length: do not skip `totalLen` bytes (that could swallow
        // the real next frame). Advance one byte and keep hunting.
        i += 1;
        continue;
      }
      if (i + totalLen > buffer.length) break; // incomplete, keep for next feed
      final slice = buffer.sublist(i, i + totalLen);
      if (verifyChecksum(slice)) {
        results.add(DecodedPacket.fromBytes(slice));
        i += totalLen;
      } else {
        // A bad checksum means this "frame" is garbage; only its first byte
        // is proven non-header, so keep scanning from the next byte.
        i += 1;
      }
    }
    // compact consumed
    if (i > 0 && i <= buffer.length) {
      buffer.removeRange(0, i);
    } else if (buffer.length > maxFrameLength) {
      // Defensive cap: never let an unparsable buffer grow without bound.
      buffer.removeRange(0, buffer.length - 9);
    }
    return results;
  }
}

class DecodedPacket {
  DecodedPacket({
    required this.raw,
    required this.statusByte,
    required this.cmdType,
    required this.cmdId,
    required this.payload,
    this.rxSeq,
  });

  final Uint8List raw;
  final int statusByte;
  final int cmdType;
  final int cmdId;
  final Uint8List payload;

  /// Monotonic receive order assigned by the BLE service when the notification
  /// is decoded. Null for tests/fakes that do not model receive order.
  ///
  /// The start probe uses this to reject a `device_info` that was already
  /// received before the probe request even when its stream event is delivered
  /// afterwards.
  final int? rxSeq;

  /// Copy used by [BleService] to stamp the receive order.
  DecodedPacket withRxSeq(int seq) => DecodedPacket(
    raw: raw,
    statusByte: statusByte,
    cmdType: cmdType,
    cmdId: cmdId,
    payload: payload,
    rxSeq: seq,
  );

  int get successFlag => statusByte & 0x0F;
  int get highNibble => (statusByte & 0xF0) >> 4;

  /// Firmware 03.56 refuses requests with a lone `FF` payload while the status
  /// byte still reads success, so the payload is the only sign of refusal.
  bool get isRejected => payload.length == 1 && payload[0] == 0xFF;

  bool get isSuccess => !isRejected && (successFlag == 1 || statusByte == 1);

  factory DecodedPacket.fromBytes(List<int> bytes) {
    final raw = Uint8List.fromList(bytes);
    final payload = bytes.length > 10
        ? Uint8List.fromList(bytes.sublist(9, bytes.length - 1))
        : Uint8List(0);
    return DecodedPacket(
      raw: raw,
      statusByte: bytes[4] & 0xFF,
      cmdType: bytes[5] & 0xFF,
      cmdId: bytes[6] & 0xFF,
      payload: payload,
    );
  }

  @override
  String toString() =>
      'Packet(type=0x${cmdType.toRadixString(16)}, id=0x${cmdId.toRadixString(16)}, '
      'ok=$isSuccess, payload=${payload.length}B)';
}

extension ByteHelpers on List<int> {
  String toHex([String sep = ' ']) => map(
    (b) => (b & 0xFF).toRadixString(16).padLeft(2, '0').toUpperCase(),
  ).join(sep);
}

/// Duration carried by a 0x18/0x82 stop-status payload.
///
/// Firmware 04.92 sends `00 01 <duration u32 LE> 00 00 00 00`.
/// Older captures may omit the flag byte (`00 <duration u32 LE>`).
int? parseRecordStopDurationSec(List<int> payload) {
  if (payload.isEmpty || (payload[0] & 0xFF) != 0) return null;
  if (payload.length >= 6 && (payload[1] & 0xFF) == 0x01) {
    return readU32Le(payload, 2);
  }
  if (payload.length >= 5) return readU32Le(payload, 1);
  return null;
}

int readU16Le(List<int> b, int o) => (b[o] & 0xFF) | ((b[o + 1] & 0xFF) << 8);

int readU32Le(List<int> b, int o) =>
    (b[o] & 0xFF) |
    ((b[o + 1] & 0xFF) << 8) |
    ((b[o + 2] & 0xFF) << 16) |
    ((b[o + 3] & 0xFF) << 24);

Uint8List u16Le(int v) => Uint8List.fromList([v & 0xFF, (v >> 8) & 0xFF]);

Uint8List u32Le(int v) => Uint8List.fromList([
  v & 0xFF,
  (v >> 8) & 0xFF,
  (v >> 16) & 0xFF,
  (v >> 24) & 0xFF,
]);
