// RX framing hardening.
//
// A BLE notification stream is not trustworthy: a single corrupted length field
// used to pin the whole reassembly buffer at 64 KB, and a bad checksum skipped
// a whole frame length instead of resyncing — both swallow every later valid
// frame until the connection is torn down. These tests pin the invariant that
// the parser always makes forward progress of at least one byte per rejected
// header, keeps a bounded tail across feeds, and still parses every legitimate
// frame shape unchanged (including a maximum-size one and a payload that
// contains header-like bytes).
//
// Pure Dart: no BLE, no file system, no ports.

import 'package:anker_recorder/protocol/frame.dart';
import 'package:flutter_test/flutter_test.dart';

/// Upper bound the parser must accept for one complete RX frame.
///
/// Legitimate frames are far smaller (a 160-byte slice frame is 174 bytes), but
/// the cap must not reject a full file-list page. 16 KiB is the documented
/// contract; a corrupt length above it must never be awaited.
const int _frameLengthCap = 16384;

/// One well-formed RX frame: `09 FF 00 00 | status | type | id | len | payload
/// | checksum`.
///
/// [declaredLength] overrides the length field without changing the byte count,
/// so a test can build a frame whose header lies about its size.
List<int> _frame({
  int cmdType = 0x01,
  int cmdId = 0x01,
  List<int> payload = const [],
  int? declaredLength,
  bool corruptChecksum = false,
}) {
  final total = 10 + payload.length;
  final declared = declaredLength ?? total;
  final body = <int>[
    0x09, 0xFF, 0x00, 0x00, //
    0x01, // status: success
    cmdType & 0xFF,
    cmdId & 0xFF,
    declared & 0xFF,
    (declared >> 8) & 0xFF,
    ...payload,
  ];
  var sum = ProtocolFrame.checksum(body);
  if (corruptChecksum) sum = (sum + 1) & 0xFF;
  return [...body, sum];
}

/// The 9 header bytes of a frame that declares [declaredLength] but carries no
/// payload and no checksum.
List<int> _headerOnly(int declaredLength) => <int>[
  0x09, 0xFF, 0x00, 0x00, //
  0x01,
  0x02,
  0x03,
  declaredLength & 0xFF,
  (declaredLength >> 8) & 0xFF,
];

void main() {
  test('a corrupt 0xFFFF length does not pin the buffer', () {
    final valid = _frame(cmdType: 0x1A, cmdId: 0x06, payload: [1, 2, 3, 4]);
    final buffer = <int>[..._headerOnly(0xFFFF), ...valid];

    final packets = ProtocolFrame.processBuffer(buffer);

    expect(
      packets,
      hasLength(1),
      reason: 'the valid frame behind the corrupt header must still parse',
    );
    expect(packets.single.cmdType, 0x1A);
    expect(packets.single.cmdId, 0x06);
    expect(packets.single.payload, [1, 2, 3, 4]);
    expect(
      buffer.length,
      lessThanOrEqualTo(9),
      reason: 'a rejected header is garbage, not an incomplete frame',
    );
  });

  test('a length just above the cap is treated as corrupt, not awaited', () {
    final valid = _frame(cmdType: 0x1A, cmdId: 0x0E);
    final buffer = <int>[
      ..._headerOnly(_frameLengthCap + 1),
      ...valid,
    ];

    final packets = ProtocolFrame.processBuffer(buffer);

    expect(
      packets,
      hasLength(1),
      reason: 'nothing may wait for a frame the protocol cannot produce',
    );
    expect(buffer.length, lessThanOrEqualTo(9));
  });

  test('a zero-length header cannot swallow the next frame', () {
    final buffer = <int>[
      ..._headerOnly(0),
      ..._frame(cmdType: 0x01, cmdId: 0x03),
    ];

    final packets = ProtocolFrame.processBuffer(buffer);

    expect(packets, hasLength(1));
    expect(packets.single.cmdId, 0x03);
    expect(buffer, isEmpty);
  });

  test('a bad checksum keeps scanning for the next header', () {
    // A 14-byte lie that declares a 20-byte frame: the slice the old parser
    // skipped therefore reached into the following frame and swallowed its
    // header. The checksum byte is chosen so that 20-byte slice really is
    // invalid, never accidentally valid.
    final valid = _frame(cmdType: 0x2E, cmdId: 0x01, payload: [9, 9]);
    final buffer = <int>[
      ..._headerOnly(20),
      0xAA, 0xBB, 0xCC, 0xDD, 0x00, // 14 bytes total so far
      ...valid,
    ];
    for (var candidate = 0; candidate < 256; candidate++) {
      buffer[13] = candidate;
      if (!ProtocolFrame.verifyChecksum(buffer.sublist(0, 20))) break;
    }
    expect(
      ProtocolFrame.verifyChecksum(buffer.sublist(0, 20)),
      isFalse,
      reason: 'the overlapping slice must be a checksum failure',
    );

    final packets = ProtocolFrame.processBuffer(buffer);

    expect(
      packets,
      hasLength(1),
      reason: 'one rejected byte must not consume the next real frame',
    );
    expect(packets.single.cmdType, 0x2E);
    expect(packets.single.cmdId, 0x01);
    expect(packets.single.payload, [9, 9]);
    expect(buffer, isEmpty);
  });

  test('pure garbage is compacted to a header-sized tail', () {
    final buffer = List<int>.filled(1024, 0x41, growable: true);

    final packets = ProtocolFrame.processBuffer(buffer);

    expect(packets, isEmpty);
    expect(
      buffer.length,
      lessThanOrEqualTo(9),
      reason: 'a header that never comes must not grow the buffer forever',
    );
  });

  test('garbage that ends in a partial header keeps a header-sized tail', () {
    // 512 junk bytes plus the first four header bytes. The scan proves the
    // junk is not a header, but the last nine bytes may become one once more
    // arrives, so they are the only ones worth keeping.
    final buffer = <int>[...List<int>.filled(512, 0x7E), 0x09, 0xFF, 0x00, 0x00];

    expect(ProtocolFrame.processBuffer(buffer), isEmpty);
    expect(
      buffer.length,
      9,
      reason: 'the retained tail is the smallest window that can hold a header',
    );
    expect(buffer.sublist(5), [0x09, 0xFF, 0x00, 0x00]);
  });

  test('a frame split across feeds reassembles', () {
    final frame = _frame(cmdType: 0x1A, cmdId: 0x08, payload: List.filled(40, 7));
    final cut = frame.length ~/ 2;
    final buffer = <int>[...frame.take(cut)];

    expect(
      ProtocolFrame.processBuffer(buffer),
      isEmpty,
      reason: 'an incomplete frame stays buffered',
    );
    expect(buffer.length, cut);

    buffer.addAll(frame.skip(cut));
    final packets = ProtocolFrame.processBuffer(buffer);

    expect(packets, hasLength(1));
    expect(packets.single.cmdType, 0x1A);
    expect(packets.single.cmdId, 0x08);
    expect(packets.single.payload, List.filled(40, 7));
    expect(buffer, isEmpty);
  });

  test('a maximum-length frame still parses', () {
    final payload = List<int>.generate(_frameLengthCap - 10, (i) => i & 0xFF);
    final frame = _frame(cmdType: 0x1B, cmdId: 0x0E, payload: payload);
    expect(frame.length, _frameLengthCap);

    final buffer = <int>[...frame];
    final packets = ProtocolFrame.processBuffer(buffer);

    expect(
      packets,
      hasLength(1),
      reason: 'the cap must sit exactly at the largest legitimate frame',
    );
    expect(packets.single.raw.length, _frameLengthCap);
    expect(packets.single.payload.length, _frameLengthCap - 10);
    expect(packets.single.payload, payload);
    expect(buffer, isEmpty);
  });

  test('a header inside a payload does not confuse framing', () {
    // The payload contains the RX magic (with a length field that would be
    // plausible if misread). A complete, checksum-valid frame must always be
    // consumed as a whole.
    final first = _frame(
      cmdType: 0x1A,
      cmdId: 0x08,
      payload: [0x09, 0xFF, 0x00, 0x00, 0x01, 0x1A, 0x07, 0x0A, 0x00],
    );
    final second = _frame(cmdType: 0x1A, cmdId: 0x0A);
    final buffer = <int>[...first, ...second];

    final packets = ProtocolFrame.processBuffer(buffer);

    expect(packets, hasLength(2));
    expect(packets[0].cmdId, 0x08);
    expect(packets[0].payload, [0x09, 0xFF, 0x00, 0x00, 0x01, 0x1A, 0x07, 0x0A, 0x00]);
    expect(packets[1].cmdId, 0x0A);
    expect(buffer, isEmpty);
  });

  test('several frames in one feed are all returned in order', () {
    final buffer = <int>[
      ..._frame(cmdType: 0x01, cmdId: 0x01, payload: [1]),
      ..._frame(cmdType: 0x18, cmdId: 0x82, payload: [0]),
      ..._frame(cmdType: 0x1A, cmdId: 0x06, payload: [7, 0, 0, 0]),
    ];

    final packets = ProtocolFrame.processBuffer(buffer);

    expect(packets.map((p) => p.cmdType), [0x01, 0x18, 0x1A]);
    expect(packets.map((p) => p.cmdId), [0x01, 0x82, 0x06]);
    expect(buffer, isEmpty);
  });
}
