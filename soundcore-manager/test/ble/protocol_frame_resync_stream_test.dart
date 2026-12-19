// RX frame reassembly under hostile input.
//
// A BLE notification stream can contain arbitrary garbage, truncated headers
// and corrupted lengths. `ProtocolFrame.processBuffer` must always make
// forward progress without swallowing a real frame hidden behind a bad header
// or an overlapping bad-checksum candidate, must keep only the smallest tail
// that can still become a header, must respect the 16 KiB frame cap exactly,
// and must consume valid frames whole even when their payload contains the RX
// magic bytes.
//
// Pure Dart: no BLE, no platform channel, no file system.

import 'package:anker_recorder/protocol/frame.dart';
import 'package:flutter_test/flutter_test.dart';

const int _cap = 16384;

List<int> _rxFrame({
  int status = 0x01,
  int cmdType = 0x01,
  int cmdId = 0x01,
  List<int> payload = const <int>[],
}) {
  final total = 10 + payload.length;
  final body = <int>[
    0x09, 0xFF, 0x00, 0x00, //
    status & 0xFF,
    cmdType & 0xFF,
    cmdId & 0xFF,
    total & 0xFF,
    (total >> 8) & 0xFF,
    ...payload,
  ];
  return <int>[...body, ProtocolFrame.checksum(body)];
}

List<int> _headerOnly(int declaredLength, {int cmdType = 0x02, int cmdId = 0x03}) {
  return <int>[
    0x09, 0xFF, 0x00, 0x00, //
    0x01,
    cmdType & 0xFF,
    cmdId & 0xFF,
    declaredLength & 0xFF,
    (declaredLength >> 8) & 0xFF,
  ];
}

void main() {
  test('declared lengths below the minimum and above the cap are rejected '
      'without swallowing the next valid frame', () {
    final valid = _rxFrame(
      cmdType: 0x1A,
      cmdId: 0x06,
      payload: const <int>[1, 2, 3, 4],
    );

    for (final badLength in <int>[0, 9, _cap + 1, 0xFFFF]) {
      final buffer = <int>[
        ..._headerOnly(badLength),
        ...valid,
      ];
      final packets = ProtocolFrame.processBuffer(buffer);

      expect(
        packets,
        hasLength(1),
        reason: 'bad declared length $badLength must not hide the next frame',
      );
      expect(packets.single.cmdType, 0x1A);
      expect(packets.single.cmdId, 0x06);
      expect(packets.single.payload, <int>[1, 2, 3, 4]);
      expect(ProtocolFrame.verifyChecksum(packets.single.raw), isTrue);
      expect(
        buffer.length,
        lessThanOrEqualTo(9),
        reason: 'the rejected header is garbage, not an awaited frame',
      );
    }
  });

  test('a 10-byte minimum frame parses', () {
    final frame = _rxFrame(cmdType: 0x01, cmdId: 0x02);
    expect(frame, hasLength(10));

    final buffer = <int>[...frame];
    final packets = ProtocolFrame.processBuffer(buffer);

    expect(packets, hasLength(1));
    expect(packets.single.cmdType, 0x01);
    expect(packets.single.cmdId, 0x02);
    expect(packets.single.payload, isEmpty);
    expect(packets.single.raw, frame);
    expect(ProtocolFrame.verifyChecksum(packets.single.raw), isTrue);
    expect(buffer, isEmpty);
  });

  test('a bad-checksum 255-byte frame with an embedded valid frame at offset 6 '
      'advances one byte and parses the embedded frame', () {
    // The outer header declares 255 bytes from its length field at offsets
    // 7..8. Those two bytes are also bytes 1..2 of the embedded frame's
    // header placed at offset 6, which is exactly the overlap that must not
    // be skipped.
    final embedded = _rxFrame(
      cmdType: 0x1A,
      cmdId: 0x07,
      payload: const <int>[0x11, 0x22, 0x33],
    );
    expect(embedded, hasLength(13));

    final outer = <int>[
      0x09, 0xFF, 0x00, 0x00, // outer magic
      0x01, 0x02, // outer status / type; bytes 6..8 are overwritten below
      ...embedded, // starts at offset 6
    ];
    // Outer length field: buffer[7] = 0xFF, buffer[8] = 0x00 => 255.
    expect(outer[7], 0xFF);
    expect(outer[8], 0x00);
    while (outer.length < 255) {
      outer.add(0x41);
    }
    expect(outer, hasLength(255));
    // Force the 255-byte checksum to fail.
    outer[254] = (ProtocolFrame.checksum(outer.sublist(0, 254)) + 1) & 0xFF;
    expect(ProtocolFrame.verifyChecksum(outer), isFalse);

    final buffer = <int>[...outer];
    final packets = ProtocolFrame.processBuffer(buffer);

    expect(packets, hasLength(1));
    expect(packets.single.cmdType, 0x1A);
    expect(packets.single.cmdId, 0x07);
    expect(packets.single.payload, <int>[0x11, 0x22, 0x33]);
    expect(ProtocolFrame.verifyChecksum(packets.single.raw), isTrue);
    expect(
      buffer.length,
      lessThanOrEqualTo(9),
      reason: 'only the trailing bytes that could still hold a header remain',
    );
  });

  test('a valid payload containing a complete frame is consumed whole', () {
    final inner = _rxFrame(
      cmdType: 0x1A,
      cmdId: 0x07,
      payload: const <int>[0x55, 0x66],
    );
    final outer = _rxFrame(cmdType: 0x1A, cmdId: 0x08, payload: inner);
    final next = _rxFrame(
      cmdType: 0x1A,
      cmdId: 0x0A,
      payload: const <int>[0x09, 0xFF, 0x00, 0x00],
    );
    final buffer = <int>[...outer, ...next];

    final packets = ProtocolFrame.processBuffer(buffer);

    expect(packets, hasLength(2));
    expect(packets[0].cmdType, 0x1A);
    expect(packets[0].cmdId, 0x08);
    expect(packets[0].payload, inner);
    expect(packets[1].cmdType, 0x1A);
    expect(packets[1].cmdId, 0x0A);
    expect(packets[1].payload, <int>[0x09, 0xFF, 0x00, 0x00]);
    expect(ProtocolFrame.verifyChecksum(packets[0].raw), isTrue);
    expect(ProtocolFrame.verifyChecksum(packets[1].raw), isTrue);
    expect(buffer, isEmpty);
  });

  test('byte-by-byte feeding recovers every valid frame in order exactly once',
      () {
    final badChecksum = _rxFrame(
      cmdType: 0x1A,
      cmdId: 0x06,
      payload: const <int>[0x01, 0x02],
    );
    badChecksum[badChecksum.length - 1] =
        (badChecksum.last + 1) & 0xFF;
    expect(ProtocolFrame.verifyChecksum(badChecksum), isFalse);

    final frameA = _rxFrame(
      cmdType: 0x1A,
      cmdId: 0x08,
      payload: const <int>[
        0x09, 0xFF, 0x00, 0x00, 0x01, 0x1A, 0x07, 0x0A, 0x00, 0x42,
      ],
    );
    final frameB = _rxFrame(
      cmdType: 0x2E,
      cmdId: 0x01,
      payload: List<int>.generate(20, (i) => i + 1),
    );
    final frameC = _rxFrame(
      cmdType: 0x0B,
      cmdId: 0x87,
      payload: const <int>[0x01],
    );

    final stream = <int>[
      ...const <int>[0x11, 0x22, 0x33],
      ..._headerOnly(0xFFFF),
      ...badChecksum,
      ...const <int>[0xAA, 0xBB],
      ...frameA,
      ...frameB,
      ...frameA, // the same valid frame again must appear again
      ...frameC,
    ];

    final buffer = <int>[];
    final packets = <DecodedPacket>[];
    for (final byte in stream) {
      buffer.add(byte);
      packets.addAll(ProtocolFrame.processBuffer(buffer));
    }

    expect(
      packets,
      hasLength(4),
      reason: 'each valid frame must be emitted exactly once',
    );
    expect(
      packets.map((p) => p.cmdType).toList(),
      <int>[0x1A, 0x2E, 0x1A, 0x0B],
    );
    expect(
      packets.map((p) => p.cmdId).toList(),
      <int>[0x08, 0x01, 0x08, 0x87],
    );
    expect(
      packets.map((p) => p.payload).toList(),
      <List<int>>[
        frameA.sublist(9, frameA.length - 1),
        frameB.sublist(9, frameB.length - 1),
        frameA.sublist(9, frameA.length - 1),
        <int>[0x01],
      ],
    );
    for (final packet in packets) {
      expect(
        ProtocolFrame.verifyChecksum(packet.raw),
        isTrue,
        reason: 'every emitted packet must carry a valid checksum',
      );
    }
    expect(
      buffer,
      isEmpty,
      reason: 'the stream ends on a complete frame, so nothing stays buffered',
    );
  });

  test('20 junk bytes plus a 9-byte header tail keeps exactly the tail before '
      'completion', () {
    final frame = _rxFrame(
      cmdType: 0x1A,
      cmdId: 0x0A,
      payload: const <int>[0x55],
    );
    expect(frame, hasLength(11));

    final buffer = <int>[
      ...List<int>.filled(20, 0x41),
      ...frame.sublist(0, 9),
    ];
    expect(ProtocolFrame.processBuffer(buffer), isEmpty);
    expect(
      buffer,
      frame.sublist(0, 9),
      reason: 'the 20 leading junk bytes are proven non-header and dropped',
    );

    buffer.addAll(frame.sublist(9));
    final packets = ProtocolFrame.processBuffer(buffer);

    expect(packets, hasLength(1));
    expect(packets.single.cmdType, 0x1A);
    expect(packets.single.cmdId, 0x0A);
    expect(packets.single.payload, <int>[0x55]);
    expect(buffer, isEmpty);
  });

  test('chunked feed of a maximum-size 16384-byte frame emits only when '
      'complete', () {
    final payload = List<int>.generate(
      _cap - 10,
      (i) => i & 0xFF,
    );
    final frame = _rxFrame(cmdType: 0x1B, cmdId: 0x0E, payload: payload);
    expect(frame, hasLength(_cap));

    const chunkSize = 512;
    final buffer = <int>[];
    var packets = <DecodedPacket>[];
    var offset = 0;
    while (offset < frame.length) {
      final end = (offset + chunkSize).clamp(0, frame.length);
      buffer.addAll(frame.sublist(offset, end));
      offset = end;
      final emitted = ProtocolFrame.processBuffer(buffer);
      if (offset < frame.length) {
        expect(
          emitted,
          isEmpty,
          reason: 'an incomplete frame (${offset}B fed) must not emit early',
        );
        expect(buffer.length, offset, reason: 'incomplete bytes stay buffered');
      } else {
        packets = emitted;
      }
    }

    expect(packets, hasLength(1));
    expect(packets.single.cmdType, 0x1B);
    expect(packets.single.cmdId, 0x0E);
    expect(packets.single.raw, hasLength(_cap));
    expect(packets.single.payload, payload);
    expect(ProtocolFrame.verifyChecksum(packets.single.raw), isTrue);
    expect(buffer, isEmpty);
  });

  test('a 16385-byte declared length is rejected immediately, without waiting '
      'for that many bytes', () {
    final buffer = <int>[
      ..._headerOnly(_cap + 1),
      0xAA,
    ];
    expect(buffer, hasLength(10));

    final packets = ProtocolFrame.processBuffer(buffer);

    expect(packets, isEmpty);
    expect(
      buffer.length,
      9,
      reason: 'the oversized header is rejected after the first byte; the '
          'parser does not hold bytes waiting for 16385 total',
    );

    final valid = _rxFrame(cmdType: 0x2E, cmdId: 0x01, payload: const <int>[7]);
    buffer.addAll(valid);
    final recovered = ProtocolFrame.processBuffer(buffer);
    expect(recovered, hasLength(1));
    expect(recovered.single.cmdType, 0x2E);
    expect(recovered.single.cmdId, 0x01);
    expect(recovered.single.payload, <int>[7]);
    expect(buffer, isEmpty);
  });
}
