// Protocol commands, packet decoding, models and Wi-Fi/file-head parsing.
//
// These are the wire-format contracts shared by every BLE and Wi-Fi path:
//   * `DeviceCommands` frame layout (magic, type, id, little-endian length,
//     payload field order, checksum);
//   * `DecodedPacket` status nibbles, firmware refusal payloads, receive-order
//     stamping, byte helpers and stop-duration layouts;
//   * `DeviceInfoModel` full-frame parsing, truncation fallback, battery /
//     storage conversions, MAC rejection and copy semantics;
//   * `OfflineFileList` / `OfflineFileEntry` layout, unit conversions and time
//     boundaries;
//   * `ScannedDevice` display helpers, `AnkerUuids` matching, and the
//     `WiFi` config / `FileHeadInfo` packet parsers.
//
// Pure Dart: synthetic bytes only, no BLE, no network, no file system.

import 'dart:convert';
import 'dart:typed_data';

import 'package:anker_recorder/ble/uuids.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';

/// Locks one full phone → device frame built by [ProtocolFrame.encode].
void _expectFrame(
  Uint8List frame, {
  required int type,
  required int id,
  required List<int> payload,
}) {
  final total = 10 + payload.length;
  expect(frame, hasLength(total));
  expect(
    frame.sublist(0, 5),
    <int>[0x08, 0xEE, 0x00, 0x00, 0x00],
    reason: 'TX magic is fixed',
  );
  expect(frame[5], type);
  expect(frame[6], id);
  expect(frame[7], total & 0xFF, reason: 'length low byte');
  expect(frame[8], (total >> 8) & 0xFF, reason: 'length high byte');
  expect(
    frame.sublist(9, 9 + payload.length),
    payload,
    reason: 'payload bytes and field order',
  );
  expect(
    frame.last,
    ProtocolFrame.checksum(frame.sublist(0, frame.length - 1)),
    reason: 'last byte is the 8-bit sum of everything before it',
  );
  expect(ProtocolFrame.verifyChecksum(frame), isTrue);
}

/// One well-formed RX frame: `09 FF 00 00 | status | type | id | len LE |
/// payload | checksum`.
List<int> _rxFrame({
  int status = 0x01,
  int type = 0x01,
  int id = 0x01,
  List<int> payload = const <int>[],
}) {
  final total = 10 + payload.length;
  final body = <int>[
    0x09, 0xFF, 0x00, 0x00, //
    status & 0xFF,
    type & 0xFF,
    id & 0xFF,
    total & 0xFF,
    (total >> 8) & 0xFF,
    ...payload,
  ];
  return <int>[...body, ProtocolFrame.checksum(body)];
}

DecodedPacket _packet({
  int status = 0x01,
  int type = 0x01,
  int id = 0x01,
  List<int> payload = const <int>[],
}) {
  return DecodedPacket.fromBytes(
    _rxFrame(status: status, type: type, id: id, payload: payload),
  );
}

List<int> _padAscii(String value, int length) {
  final bytes = value.codeUnits;
  return <int>[
    for (var i = 0; i < length; i++) i < bytes.length ? bytes[i] : 0,
  ];
}

/// Device-info payload fields (also the bytes after the 9-byte frame header).
List<int> _infoFields({
  int connect = 1,
  int batteryRaw = 5,
  int charging = 1,
  String fw = '1.2',
  String sn = 'ABC123DEF456GHIJ',
  int totalMem = 2097152,
  int freeMem = 1048576,
  int boxCharging = 0,
  String boxFw = 'B1.0',
  int boxBatteryRaw = 8,
  List<int> mac = const <int>[0x11, 0x22, 0x33, 0x44, 0x55, 0x66],
}) {
  final fields = <int>[
    connect,
    batteryRaw,
    charging,
    ..._padAscii(fw, 5),
    ..._padAscii(sn, 16),
    ...u32Le(totalMem),
    ...u32Le(freeMem),
    boxCharging,
    ..._padAscii(boxFw, 5),
    boxBatteryRaw,
    ...mac,
  ];
  expect(fields, hasLength(39 + mac.length));
  return fields;
}

/// Builds a full RX packet whose payload starts at raw offset 9.
Uint8List _rawWithFields(List<int> fields) {
  final total = 10 + fields.length;
  final body = <int>[
    0x09, 0xFF, 0x00, 0x00, //
    0x01, 0x01, 0x01,
    total & 0xFF,
    (total >> 8) & 0xFF,
    ...fields,
  ];
  return Uint8List.fromList(<int>[...body, ProtocolFrame.checksum(body)]);
}

void main() {
  group('DeviceCommands encoding matrix', () {
    test('device info and reset commands', () {
      _expectFrame(DeviceCommands.getDeviceInfo(), type: 0x01, id: 0x01, payload: const <int>[]);
      _expectFrame(DeviceCommands.resetDevice(), type: 0x01, id: 0xB8, payload: const <int>[]);
    });

    test('syncTime encodes UTC seconds and signed timezone byte', () {
      final when = DateTime.utc(2026, 12, 17, 8, 30, 15);
      final seconds = when.millisecondsSinceEpoch ~/ 1000;
      final negative = DeviceCommands.syncTime(when: when, timezoneHours: -5);
      _expectFrame(
        negative,
        type: 0x01,
        id: 0xA6,
        payload: <int>[...u32Le(seconds), 0xFB],
      );
      expect(readU32Le(negative.sublist(9, 13), 0), seconds);
      expect(negative[13], 251, reason: '-5 as an unsigned byte');

      final positive = DeviceCommands.syncTime(when: when, timezoneHours: 8);
      _expectFrame(
        positive,
        type: 0x01,
        id: 0xA6,
        payload: <int>[...u32Le(seconds), 0x08],
      );
    });

    test('record start / pause / stop payload bytes', () {
      _expectFrame(DeviceCommands.startRecord(), type: 0x18, id: 0x82, payload: const <int>[0x01]);
      _expectFrame(DeviceCommands.pauseRecord(), type: 0x18, id: 0x82, payload: const <int>[0x02]);
      _expectFrame(DeviceCommands.stopRecord(), type: 0x18, id: 0x82, payload: const <int>[0x00]);
    });

    test('file listing, deletion and page encoding', () {
      _expectFrame(DeviceCommands.listFiles(), type: 0x1A, id: 0x0E, payload: const <int>[0x00, 0x00]);
      _expectFrame(
        DeviceCommands.listFiles(page: 0x1234),
        type: 0x1A,
        id: 0x0E,
        payload: const <int>[0x34, 0x12],
      );
      _expectFrame(
        DeviceCommands.listFilesWithEndTime(),
        type: 0x1B,
        id: 0x0E,
        payload: const <int>[0x00, 0x00],
      );
      _expectFrame(
        DeviceCommands.listFilesWithEndTime(page: 2),
        type: 0x1B,
        id: 0x0E,
        payload: const <int>[0x02, 0x00],
      );
      _expectFrame(
        DeviceCommands.deleteFile(0x12345678),
        type: 0x1A,
        id: 0x10,
        payload: const <int>[0x78, 0x56, 0x34, 0x12],
      );
    });

    test('BT transport start / stop carry the iOS flag', () {
      _expectFrame(DeviceCommands.startBtTransport(), type: 0x1A, id: 0x0F, payload: const <int>[0x00]);
      _expectFrame(
        DeviceCommands.startBtTransport(isIos: true),
        type: 0x1A,
        id: 0x0F,
        payload: const <int>[0x01],
      );
      _expectFrame(DeviceCommands.stopBtTransport(), type: 0x1A, id: 0x11, payload: const <int>[0x00]);
      _expectFrame(
        DeviceCommands.stopBtTransport(isIos: true),
        type: 0x1A,
        id: 0x11,
        payload: const <int>[0x01],
      );
    });

    test('startTransportAudioFile field order: alreadyTransferred, fileId, '
        'realtimeFlag', () {
      final frame = DeviceCommands.startTransportAudioFile(
        fileId: 0x0A0B0C0D,
        alreadyTransferred: 0x01020304,
        realtimeFlag: 0x02,
      );
      _expectFrame(
        frame,
        type: 0x1A,
        id: 0x07,
        payload: const <int>[
          0x04, 0x03, 0x02, 0x01, // alreadyTransferred (LE)
          0x0D, 0x0C, 0x0B, 0x0A, // fileId (LE)
          0x02, // realtimeFlag
        ],
      );

      final defaults = DeviceCommands.startTransportAudioFile(fileId: 7);
      _expectFrame(
        defaults,
        type: 0x1A,
        id: 0x07,
        payload: const <int>[0, 0, 0, 0, 7, 0, 0, 0, 0],
      );
    });

    test('sendWifiConfig length-prefixes UTF-8 byte counts', () {
      const ssid = '录音豆-5G';
      const password = 'päss';
      final ssidBytes = utf8.encode(ssid);
      final pwdBytes = utf8.encode(password);
      expect(ssidBytes, hasLength(12), reason: 'three 3-byte chars + 3 ASCII');
      expect(pwdBytes, hasLength(5), reason: 'one 2-byte char + 3 ASCII');

      final frame = DeviceCommands.sendWifiConfig(
        ssid: ssid,
        password: password,
      );
      _expectFrame(
        frame,
        type: 0x1A,
        id: 0x05,
        payload: <int>[
          ssidBytes.length,
          ...ssidBytes,
          pwdBytes.length,
          ...pwdBytes,
        ],
      );

      final empty = DeviceCommands.sendWifiConfig(ssid: '', password: '');
      _expectFrame(empty, type: 0x1A, id: 0x05, payload: const <int>[0, 0]);
    });

    test('closeWifiMode has no payload', () {
      _expectFrame(DeviceCommands.closeWifiMode(), type: 0x1A, id: 0x02, payload: const <int>[]);
    });

    test('notifyEncryptPublicKey encodes normal and 300-byte payloads', () {
      final key = <int>[0x04, ...List<int>.generate(64, (i) => i)];
      final normal = DeviceCommands.notifyEncryptPublicKey(key);
      _expectFrame(normal, type: 0x2E, id: 0x01, payload: key);
      expect(normal[8], 0, reason: '75-byte frame fits in the low length byte');

      final longPayload = List<int>.generate(300, (i) => i & 0xFF);
      final long = DeviceCommands.notifyEncryptPublicKey(longPayload);
      expect(long, hasLength(310));
      expect(long[7], 0x36, reason: '310 = 0x0136');
      expect(long[8], 0x01, reason: 'length high byte covers long keys');
      _expectFrame(long, type: 0x2E, id: 0x01, payload: longPayload);
    });

    test('bind, unbind and bindRaw share command 0x0B/0x87', () {
      _expectFrame(DeviceCommands.bind(), type: 0x0B, id: 0x87, payload: const <int>[0x01]);
      _expectFrame(DeviceCommands.unbind(), type: 0x0B, id: 0x87, payload: const <int>[0x00]);
      _expectFrame(
        DeviceCommands.bindRaw(const <int>[0x01, 0x02, 0x03]),
        type: 0x0B,
        id: 0x87,
        payload: const <int>[0x01, 0x02, 0x03],
      );
      _expectFrame(DeviceCommands.bindRaw(const <int>[]), type: 0x0B, id: 0x87, payload: const <int>[]);
    });

    test('setFindMy toggles the one-byte flag', () {
      _expectFrame(DeviceCommands.setFindMy(true), type: 0x10, id: 0xA2, payload: const <int>[0x01]);
      _expectFrame(DeviceCommands.setFindMy(false), type: 0x10, id: 0xA2, payload: const <int>[0x00]);
    });
  });

  group('DecodedPacket and byte helpers', () {
    test('10-byte frame has an empty payload; 11-byte frame carries one byte',
        () {
      final minimal = _packet(type: 0x1A, id: 0x06);
      expect(minimal.raw, hasLength(10));
      expect(minimal.statusByte, 0x01);
      expect(minimal.cmdType, 0x1A);
      expect(minimal.cmdId, 0x06);
      expect(minimal.payload, isEmpty);
      expect(minimal.rxSeq, isNull);

      final oneByte = _packet(type: 0x1A, id: 0x08, payload: const <int>[0x42]);
      expect(oneByte.raw, hasLength(11));
      expect(oneByte.payload, <int>[0x42]);
    });

    test('status nibble and success/rejection rules', () {
      const cases = <int, ({int flag, int high, bool success})>{
        0x01: (flag: 1, high: 0, success: true),
        0x11: (flag: 1, high: 1, success: true),
        0x21: (flag: 1, high: 2, success: true),
        0xF1: (flag: 1, high: 15, success: true),
        0x12: (flag: 2, high: 1, success: false),
        0x00: (flag: 0, high: 0, success: false),
        0x02: (flag: 2, high: 0, success: false),
        0x10: (flag: 0, high: 1, success: false),
      };
      for (final entry in cases.entries) {
        final packet = _packet(status: entry.key, type: 0x18, id: 0x82);
        expect(packet.successFlag, entry.value.flag, reason: 'status 0x${entry.key.toRadixString(16)}');
        expect(packet.highNibble, entry.value.high, reason: 'status 0x${entry.key.toRadixString(16)}');
        expect(packet.isRejected, isFalse);
        expect(packet.isSuccess, entry.value.success, reason: 'status 0x${entry.key.toRadixString(16)}');
      }

      // A lone FF payload means refusal even when the status byte reads OK.
      final rejected = _packet(status: 0x01, type: 0x18, id: 0x82, payload: const <int>[0xFF]);
      expect(rejected.isRejected, isTrue);
      expect(rejected.isSuccess, isFalse);

      final twoBytes = _packet(status: 0x01, payload: const <int>[0xFF, 0x00]);
      expect(twoBytes.isRejected, isFalse);
      expect(twoBytes.isSuccess, isTrue);

      final notFf = _packet(status: 0x01, payload: const <int>[0xFE]);
      expect(notFf.isRejected, isFalse);
      expect(notFf.isSuccess, isTrue);
    });

    test('withRxSeq stamps a copy without mutating the original', () {
      final original = _packet(status: 0x01, type: 0x1A, id: 0x08, payload: const <int>[0xAB, 0xCD]);
      final stamped = original.withRxSeq(7);
      expect(stamped.rxSeq, 7);
      expect(identical(stamped.raw, original.raw), isTrue);
      expect(identical(stamped.payload, original.payload), isTrue);
      expect(stamped.statusByte, original.statusByte);
      expect(stamped.cmdType, original.cmdType);
      expect(stamped.cmdId, original.cmdId);
      expect(original.rxSeq, isNull);

      final next = stamped.withRxSeq(8);
      expect(next.rxSeq, 8);
      expect(stamped.rxSeq, 7, reason: 'previous stamped copy is unchanged');
    });

    test('toString uses lowercase hex type/id and success flag', () {
      final ok = _packet(status: 0x01, type: 0x1A, id: 0x08, payload: const <int>[0x42]);
      expect(
        ok.toString(),
        'Packet(type=0x1a, id=0x8, ok=true, payload=1B)',
      );

      final rejected = _packet(status: 0x01, type: 0x18, id: 0x82, payload: const <int>[0xFF]);
      expect(
        rejected.toString(),
        'Packet(type=0x18, id=0x82, ok=false, payload=1B)',
      );
    });

    test('ByteHelpers.toHex masks bytes and supports custom separators', () {
      expect(<int>[0x01, 0xAB, 0xFF].toHex(), '01 AB FF');
      expect(<int>[0x01, 0xAB, 0xFF].toHex('-'), '01-AB-FF');
      expect(<int>[].toHex(), '');
      expect(<int>[-1, 0x1FF, 0].toHex(), 'FF FF 00');
    });

    test('little-endian read/write helpers round-trip', () {
      expect(readU16Le(const <int>[0x34, 0x12], 0), 0x1234);
      expect(readU16Le(const <int>[0xFF, 0x00, 0x34, 0x12], 2), 0x1234);
      expect(readU16Le(const <int>[0xFF, 0xFF], 0), 0xFFFF);

      expect(readU32Le(const <int>[0x78, 0x56, 0x34, 0x12], 0), 0x12345678);
      expect(
        readU32Le(const <int>[0xAA, 0xBB, 0x78, 0x56, 0x34, 0x12], 2),
        0x12345678,
      );
      expect(
        readU32Le(const <int>[0xFF, 0xFF, 0xFF, 0xFF], 0),
        0xFFFFFFFF,
      );

      expect(u16Le(0x1234), <int>[0x34, 0x12]);
      expect(u16Le(0x00FF), <int>[0xFF, 0x00]);
      expect(u16Le(0), <int>[0x00, 0x00]);
      expect(u32Le(0x12345678), <int>[0x78, 0x56, 0x34, 0x12]);
      expect(u32Le(0xFFFFFFFF), <int>[0xFF, 0xFF, 0xFF, 0xFF]);
      expect(u32Le(1), <int>[0x01, 0x00, 0x00, 0x00]);
      expect(u32Le(0x01020304), <int>[0x04, 0x03, 0x02, 0x01]);

      expect(readU16Le(u16Le(0xBEEF), 0), 0xBEEF);
      expect(readU32Le(u32Le(0xDEADBEEF), 0), 0xDEADBEEF);
    });

    test('parseRecordStopDurationSec covers new, legacy and short layouts',
        () {
      expect(parseRecordStopDurationSec(const <int>[]), isNull);
      expect(parseRecordStopDurationSec(const <int>[0x00]), isNull);
      expect(parseRecordStopDurationSec(const <int>[0x00, 0x14]), isNull);
      expect(parseRecordStopDurationSec(const <int>[0x00, 0x9B]), isNull);

      // Non-zero first byte never yields a duration.
      expect(
        parseRecordStopDurationSec(const <int>[0x01, 0x01, 0x14, 0, 0, 0]),
        isNull,
      );

      // Firmware 04.92: 00 01 <u32 LE> ...
      expect(
        parseRecordStopDurationSec(
          const <int>[0x00, 0x01, 0x14, 0, 0, 0, 0, 0, 0, 0],
        ),
        20,
      );
      expect(
        parseRecordStopDurationSec(
          const <int>[0x00, 0x01, 0x78, 0x56, 0x34, 0x12],
        ),
        0x12345678,
      );
      expect(
        parseRecordStopDurationSec(const <int>[0x00, 0x01, 0, 0, 0, 0]),
        0,
      );

      // Older layout without the flag byte: 00 <u32 LE>.
      expect(
        parseRecordStopDurationSec(const <int>[0x00, 0x14, 0, 0, 0]),
        20,
      );
      expect(
        parseRecordStopDurationSec(const <int>[0x00, 0x02, 0x10, 0, 0, 0]),
        0x00001002,
      );
      expect(
        parseRecordStopDurationSec(const <int>[0x00, 0, 0, 0, 0]),
        0,
      );

      // Five bytes that look like a flag byte are still read as the legacy
      // layout because the flag form requires at least six bytes.
      expect(
        parseRecordStopDurationSec(const <int>[0x00, 0x01, 0x14, 0, 0]),
        0x00001401,
      );
    });
  });

  group('DeviceInfoModel parsePacket', () {
    test('shorter than 20 bytes returns only rawHex', () {
      final raw = _rawWithFields(List<int>.filled(9, 0x41));
      expect(raw, hasLength(19));
      final model = DeviceInfoModel.parsePacket(raw);

      expect(model.rawHex, raw.toHex());
      expect(model.connectStatus, isNull);
      expect(model.battery, isNull);
      expect(model.charging, isFalse);
      expect(model.firmwareVersion, '');
      expect(model.serialNumber, '');
      expect(model.totalMemoryKb, isNull);
      expect(model.freeMemoryKb, isNull);
      expect(model.boxBattery, isNull);
      expect(model.boxCharging, isFalse);
      expect(model.boxMac, '');
      expect(model.boxFirmware, '');
      expect(model.wifiFirmware, '');
      expect(model.recording, isFalse);
      expect(model.recordingKnown, isFalse);
      expect(model.hasIdentity, isFalse);
    });

    test('50-byte truncated MAC yields an empty MAC and no recording status',
        () {
      final fields = _infoFields(mac: const <int>[0x11]);
      expect(fields, hasLength(40));
      final raw = _rawWithFields(fields);
      expect(raw, hasLength(50));
      final model = DeviceInfoModel.parsePacket(raw);

      expect(model.rawHex, raw.toHex());
      expect(model.connectStatus, 1);
      expect(model.battery, 60);
      expect(model.charging, isTrue);
      expect(model.firmwareVersion, '1.2');
      expect(model.serialNumber, 'abc123def456ghij');
      expect(model.totalMemoryKb, 2097152);
      expect(model.freeMemoryKb, 1048576);
      expect(model.boxCharging, isFalse);
      expect(model.boxFirmware, 'B1.0');
      expect(model.boxBattery, 90);
      expect(
        model.boxMac,
        '',
        reason: 'fewer than six MAC bytes are rejected instead of padded',
      );
      expect(model.recordingKnown, isFalse);
      expect(model.recording, isFalse);
      expect(model.wifiFirmware, '');
    });

    test('60-byte frame stops before the materialized recording byte', () {
      final fields = <int>[
        ..._infoFields(),
        ...List<int>.filled(5, 0),
      ];
      expect(fields, hasLength(50));
      final raw = _rawWithFields(fields);
      expect(raw, hasLength(60));
      final model = DeviceInfoModel.parsePacket(raw);

      expect(model.boxMac, '11:22:33:44:55:66');
      expect(model.recordingKnown, isFalse);
      expect(model.recording, isFalse);
      expect(model.wifiFirmware, '');
    });

    test('61-byte frame marks recordingKnown true for both 0 and 1', () {
      for (final recordingByte in <int>[0, 1]) {
        final fields = <int>[
          ..._infoFields(),
          ...List<int>.filled(5, 0), // color, auto-off x2, lights x2
          recordingByte,
        ];
        expect(fields, hasLength(51));
        final raw = _rawWithFields(fields);
        expect(raw, hasLength(61));
        final model = DeviceInfoModel.parsePacket(raw);

        expect(model.recordingKnown, isTrue);
        expect(
          model.recording,
          recordingByte == 1,
          reason: 'recording byte $recordingByte is a known state',
        );
        expect(model.wifiFirmware, '');
      }
    });

    test('66-byte frame parses the trailing Wi-Fi firmware string', () {
      final fields = <int>[
        ..._infoFields(),
        ...List<int>.filled(5, 0),
        0, // recording idle
        ..._padAscii('2.0', 5),
      ];
      expect(fields, hasLength(56));
      final raw = _rawWithFields(fields);
      expect(raw, hasLength(66));
      final model = DeviceInfoModel.parsePacket(raw);

      expect(model.recordingKnown, isTrue);
      expect(model.recording, isFalse);
      expect(model.wifiFirmware, '2.0');
      expect(model.boxMac, '11:22:33:44:55:66');
      expect(model.hasIdentity, isTrue);
    });

    test('65-byte frame still stops before the Wi-Fi firmware field', () {
      final fields = <int>[
        ..._infoFields(),
        ...List<int>.filled(5, 0),
        0,
        ..._padAscii('2.0', 4),
      ];
      expect(fields, hasLength(55));
      final raw = _rawWithFields(fields);
      expect(raw, hasLength(65));
      final model = DeviceInfoModel.parsePacket(raw);

      expect(model.recordingKnown, isTrue);
      expect(model.wifiFirmware, '');
    });

    test('a 20-byte frame falls back to parsePayload and keeps rawHex', () {
      final fields = <int>[
        1,
        3, // battery bucket 3 -> 40%
        1, // charging
        ..._padAscii('K9', 5),
        1, // boxCharging
        4, // box battery bucket 4 -> 50%
      ];
      expect(fields, hasLength(10));
      final raw = _rawWithFields(fields);
      expect(raw, hasLength(20));
      final model = DeviceInfoModel.parsePacket(raw);

      expect(model.rawHex, raw.toHex());
      expect(model.connectStatus, 1);
      expect(model.battery, 40);
      expect(model.charging, isTrue);
      expect(model.firmwareVersion, 'K9');
      expect(model.serialNumber, '');
      expect(model.totalMemoryKb, isNull);
      expect(model.freeMemoryKb, isNull);
      expect(model.boxCharging, isTrue);
      expect(model.boxFirmware, '');
      expect(model.boxBattery, 50);
      expect(model.boxMac, '');
      expect(model.recordingKnown, isFalse);
      expect(model.recording, isFalse);
    });
  });

  group('DeviceInfoModel parsePayload and value helpers', () {
    test('shorter than 3 bytes returns defaults preserving rawHex', () {
      for (final payload in <List<int>>[<int>[], <int>[1], <int>[1, 2]]) {
        final model = DeviceInfoModel.parsePayload(
          Uint8List.fromList(payload),
          rawHex: 'abcd',
        );
        expect(model.rawHex, 'abcd');
        expect(model.connectStatus, isNull);
        expect(model.battery, isNull);
        expect(model.charging, isFalse);
        expect(model.firmwareVersion, '');
        expect(model.serialNumber, '');
        expect(model.totalMemoryKb, isNull);
        expect(model.freeMemoryKb, isNull);
        expect(model.boxBattery, isNull);
        expect(model.boxCharging, isFalse);
        expect(model.boxMac, '');
        expect(model.boxFirmware, '');
        expect(model.wifiFirmware, '');
        expect(model.recording, isFalse);
        expect(model.recordingKnown, isFalse);
        expect(model.hasIdentity, isFalse);
      }
    });

    test('3-byte payload parses status and battery bucket 0 -> 10%', () {
      final model = DeviceInfoModel.parsePayload(
        Uint8List.fromList(const <int>[2, 0, 1]),
      );
      expect(model.connectStatus, 2);
      expect(model.battery, 10);
      expect(model.charging, isTrue);
      expect(model.firmwareVersion, '');
      expect(model.serialNumber, '');
      expect(model.totalMemoryKb, isNull);
      expect(model.freeMemoryKb, isNull);
      expect(model.boxBattery, isNull);
      expect(model.boxMac, '');
      expect(model.recordingKnown, isFalse);
      expect(model.rawHex, '');
    });

    test('8-byte payload parses firmware only', () {
      final model = DeviceInfoModel.parsePayload(
        Uint8List.fromList(<int>[
          1, 5, 1,
          ..._padAscii('1.0', 5),
        ]),
      );
      expect(model.connectStatus, 1);
      expect(model.battery, 60);
      expect(model.charging, isTrue);
      expect(model.firmwareVersion, '1.0');
      expect(model.serialNumber, '');
      expect(model.totalMemoryKb, isNull);
      expect(model.freeMemoryKb, isNull);
      expect(model.boxCharging, isFalse);
      expect(model.boxBattery, isNull);
      expect(model.boxMac, '');
    });

    test('45-byte payload parses memory, box and MAC fields', () {
      final fields = _infoFields(
        boxCharging: 1,
        mac: const <int>[0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF],
      );
      final model = DeviceInfoModel.parsePayload(
        Uint8List.fromList(fields),
        rawHex: 'raw',
      );
      expect(model.rawHex, 'raw');
      expect(model.connectStatus, 1);
      expect(model.battery, 60);
      expect(model.charging, isTrue);
      expect(model.firmwareVersion, '1.2');
      expect(model.serialNumber, 'abc123def456ghij');
      expect(model.totalMemoryKb, 2097152);
      expect(model.freeMemoryKb, 1048576);
      expect(model.boxCharging, isTrue);
      expect(model.boxFirmware, 'B1.0');
      expect(model.boxBattery, 90);
      expect(model.boxMac, 'AA:BB:CC:DD:EE:FF');
      expect(model.recordingKnown, isFalse);
      expect(model.wifiFirmware, '');
    });

    test('truncated box fields stop at the last complete field', () {
      final fields = _infoFields().sublist(0, 40);
      final model = DeviceInfoModel.parsePayload(
        Uint8List.fromList(fields),
      );
      expect(model.firmwareVersion, '1.2');
      expect(model.serialNumber, 'abc123def456ghij');
      expect(model.totalMemoryKb, 2097152);
      expect(model.freeMemoryKb, 1048576);
      expect(model.boxFirmware, 'B1.0');
      expect(model.boxBattery, 90);
      expect(model.boxMac, '', reason: 'the 6-byte MAC does not fit');
    });

    test('repeated and all-zero MACs are rejected', () {
      final same = DeviceInfoModel.parsePayload(
        Uint8List.fromList(
          _infoFields(mac: List<int>.filled(6, 0x21)),
        ),
      );
      expect(same.boxMac, '');

      final zero = DeviceInfoModel.parsePayload(
        Uint8List.fromList(
          _infoFields(mac: List<int>.filled(6, 0)),
        ),
      );
      expect(zero.boxMac, '');

      final normal = DeviceInfoModel.parsePayload(
        Uint8List.fromList(_infoFields()),
      );
      expect(normal.boxMac, '11:22:33:44:55:66');
    });

    test('parse is a backward-compatible alias for parsePayload', () {
      final model = DeviceInfoModel.parse(
        Uint8List.fromList(_infoFields()),
      );
      expect(model.battery, 60);
      expect(model.firmwareVersion, '1.2');
      expect(model.boxMac, '11:22:33:44:55:66');
    });

    test('batteryRemaining maps buckets, literal values, high bits and null',
        () {
      expect(DeviceInfoModel.batteryRemaining(null), isNull);
      for (var raw = 0; raw <= 9; raw++) {
        expect(
          DeviceInfoModel.batteryRemaining(raw),
          (raw + 1) * 10,
          reason: 'bucket $raw -> ${(raw + 1) * 10}%',
        );
      }
      expect(DeviceInfoModel.batteryRemaining(10), 10);
      expect(DeviceInfoModel.batteryRemaining(50), 50);
      expect(DeviceInfoModel.batteryRemaining(100), 100);
      expect(DeviceInfoModel.batteryRemaining(101), 100);
      expect(DeviceInfoModel.batteryRemaining(200), 72);
      expect(DeviceInfoModel.batteryRemaining(255), 100);
      expect(DeviceInfoModel.batteryRemaining(0x81), 20);
      expect(DeviceInfoModel.batteryRemaining(-1), 10);
    });

    test('displayBatteryPercent clamps and falls back to the box battery', () {
      expect(DeviceInfoModel().displayBatteryPercent, 0);
      expect(
        DeviceInfoModel(battery: 55, boxBattery: 70).displayBatteryPercent,
        55,
      );
      expect(
        DeviceInfoModel(boxBattery: 64).displayBatteryPercent,
        64,
      );
      expect(
        DeviceInfoModel(battery: 0, boxBattery: 70).displayBatteryPercent,
        0,
        reason: 'a present mic battery (even 0) wins over the box',
      );
      expect(DeviceInfoModel(battery: 101).displayBatteryPercent, 100);
      expect(DeviceInfoModel(battery: 0x81).displayBatteryPercent, 1);
      expect(DeviceInfoModel(battery: 200).displayBatteryPercent, 72);
      expect(DeviceInfoModel(battery: -5).displayBatteryPercent, 0);
      expect(DeviceInfoModel(boxBattery: 255).displayBatteryPercent, 100);
    });

    test('storageLabel formats units, clamps free and handles null/negative',
        () {
      expect(DeviceInfoModel().storageLabel, '—');
      expect(DeviceInfoModel(totalMemoryKb: 100).storageLabel, '—');
      expect(DeviceInfoModel(freeMemoryKb: 100).storageLabel, '—');
      expect(
        DeviceInfoModel(totalMemoryKb: 0, freeMemoryKb: 0).storageLabel,
        '0 MB / 0 MB',
      );
      expect(
        DeviceInfoModel(totalMemoryKb: 512, freeMemoryKb: 256).storageLabel,
        '256 KB / 512 KB',
      );
      expect(
        DeviceInfoModel(totalMemoryKb: 2048, freeMemoryKb: 1024).storageLabel,
        '1 MB / 2 MB',
      );
      expect(
        DeviceInfoModel(totalMemoryKb: 1536, freeMemoryKb: 512).storageLabel,
        '1 MB / 1.5 MB',
      );
      expect(
        DeviceInfoModel(
          totalMemoryKb: 1024 * 1024,
          freeMemoryKb: 0,
        ).storageLabel,
        '1 GB / 1 GB',
      );
      expect(
        DeviceInfoModel(
          totalMemoryKb: 3 * 1024 * 1024,
          freeMemoryKb: 1024 * 1024,
        ).storageLabel,
        '2 GB / 3 GB',
      );
      expect(
        DeviceInfoModel(
          totalMemoryKb: 2048,
          freeMemoryKb: 5000,
        ).storageLabel,
        '0 MB / 2 MB',
        reason: 'free space is clamped to the total capacity',
      );
      expect(
        DeviceInfoModel(totalMemoryKb: -10, freeMemoryKb: -5).storageLabel,
        '0 MB / 0 MB',
      );
    });

    test('hasIdentity requires a serial number or firmware version', () {
      expect(DeviceInfoModel().hasIdentity, isFalse);
      expect(DeviceInfoModel(serialNumber: 'S1').hasIdentity, isTrue);
      expect(DeviceInfoModel(firmwareVersion: '1.0').hasIdentity, isTrue);
      expect(
        DeviceInfoModel(serialNumber: '', firmwareVersion: '').hasIdentity,
        isFalse,
      );
    });

    test('copyWith overrides provided fields and preserves the rest', () {
      final base = DeviceInfoModel(
        connectStatus: 1,
        battery: 55,
        charging: true,
        firmwareVersion: '1.0',
        serialNumber: 'sn-1',
        totalMemoryKb: 2048,
        freeMemoryKb: 1024,
        boxBattery: 45,
        boxCharging: true,
        boxMac: 'AA:BB:CC:DD:EE:FF',
        boxFirmware: 'B1',
        wifiFirmware: 'W1',
        recording: true,
        recordingKnown: true,
        rawHex: 'aa',
      );

      final same = base.copyWith();
      expect(same.connectStatus, 1);
      expect(same.battery, 55);
      expect(same.charging, isTrue);
      expect(same.firmwareVersion, '1.0');
      expect(same.serialNumber, 'sn-1');
      expect(same.totalMemoryKb, 2048);
      expect(same.freeMemoryKb, 1024);
      expect(same.boxBattery, 45);
      expect(same.boxCharging, isTrue);
      expect(same.boxMac, 'AA:BB:CC:DD:EE:FF');
      expect(same.boxFirmware, 'B1');
      expect(same.wifiFirmware, 'W1');
      expect(same.recording, isTrue);
      expect(same.recordingKnown, isTrue);
      expect(same.rawHex, 'aa');

      final partial = base.copyWith(battery: 99);
      expect(partial.battery, 99);
      expect(partial.connectStatus, 1);
      expect(partial.charging, isTrue);
      expect(partial.firmwareVersion, '1.0');
      expect(partial.serialNumber, 'sn-1');
      expect(partial.boxMac, 'AA:BB:CC:DD:EE:FF');
      expect(partial.recording, isTrue);
      expect(partial.rawHex, 'aa');

      final changed = base.copyWith(
        connectStatus: 2,
        battery: 77,
        charging: false,
        firmwareVersion: '',
        serialNumber: 'sn-2',
        totalMemoryKb: 4096,
        freeMemoryKb: 0,
        boxBattery: 20,
        boxCharging: false,
        boxMac: '',
        boxFirmware: 'B2',
        wifiFirmware: '',
        recording: false,
        recordingKnown: false,
        rawHex: 'bb',
      );
      expect(changed.connectStatus, 2);
      expect(changed.battery, 77);
      expect(changed.charging, isFalse);
      expect(changed.firmwareVersion, '');
      expect(changed.serialNumber, 'sn-2');
      expect(changed.totalMemoryKb, 4096);
      expect(changed.freeMemoryKb, 0);
      expect(changed.boxBattery, 20);
      expect(changed.boxCharging, isFalse);
      expect(changed.boxMac, '');
      expect(changed.boxFirmware, 'B2');
      expect(changed.wifiFirmware, '');
      expect(changed.recording, isFalse);
      expect(changed.recordingKnown, isFalse);
      expect(changed.rawHex, 'bb');
    });
  });

  group('OfflineFileList and OfflineFileEntry', () {
    test('per-frame constants are fixed', () {
      expect(OfflineFileEntry.frameDurationMs, 20);
      expect(OfflineFileEntry.listUnitsPerFrame, 20);
      expect(OfflineFileEntry.transportBytesPerFrame, 166);
      expect(OfflineFileEntry.payloadBytesPerFrame, 160);
    });

    test('short payloads produce an empty list', () {
      for (final payload in <List<int>>[<int>[], <int>[0x01]]) {
        final list = OfflineFileList.parse(Uint8List.fromList(payload));
        expect(list.files, isEmpty);
        expect(list.fileCount, 0);
        expect(list.currentTransportTimestamp, isNull);
        expect(list.currentTransportDuration, isNull);
      }
    });

    test('parses entries, skips zero-size entries and reads trailing currents',
        () {
      final payload = <int>[
        ...u16Le(2),
        ...u32Le(101), ...u32Le(40),
        ...u32Le(102), ...u32Le(0),
        ...u32Le(0x11223344), ...u32Le(0x55667788),
      ];
      final list = OfflineFileList.parse(Uint8List.fromList(payload));

      expect(list.files, hasLength(1));
      expect(list.files.single.fileId, 101);
      expect(list.files.single.sizeBytes, 40);
      expect(list.files.single.endTime, isNull);
      expect(list.fileCount, 2, reason: 'declared count still includes the skipped entry');
      expect(list.currentTransportTimestamp, 0x11223344);
      expect(list.currentTransportDuration, 0x55667788);
    });

    test('omitting the trailing current fields yields null currents', () {
      final payload = <int>[
        ...u16Le(1),
        ...u32Le(201), ...u32Le(20),
      ];
      final list = OfflineFileList.parse(Uint8List.fromList(payload));
      expect(list.files, hasLength(1));
      expect(list.fileCount, 1);
      expect(list.currentTransportTimestamp, isNull);
      expect(list.currentTransportDuration, isNull);
    });

    test('a truncated entry is not parsed and does not read bogus currents',
        () {
      final payload = <int>[
        ...u16Le(2),
        ...u32Le(101), ...u32Le(40),
        ...u32Le(102), // only 4 bytes of the second 8-byte entry
      ];
      final list = OfflineFileList.parse(Uint8List.fromList(payload));
      expect(list.files, hasLength(1));
      expect(list.files.single.fileId, 101);
      expect(list.fileCount, 2);
      expect(list.currentTransportTimestamp, isNull);
      expect(list.currentTransportDuration, isNull);
    });

    test('withEndTime parses fileId, endTime, size and trailing currents', () {
      final payload = <int>[
        ...u16Le(1),
        ...u32Le(201), ...u32Le(0x0A0B0C0D), ...u32Le(60),
        ...u32Le(0x01020304), ...u32Le(0x05060708),
      ];
      final list = OfflineFileList.parse(
        Uint8List.fromList(payload),
        withEndTime: true,
      );
      expect(list.files, hasLength(1));
      expect(list.files.single.fileId, 201);
      expect(list.files.single.endTime, 0x0A0B0C0D);
      expect(list.files.single.sizeBytes, 60);
      expect(list.fileCount, 1);
      expect(list.currentTransportTimestamp, 0x01020304);
      expect(list.currentTransportDuration, 0x05060708);

      final noCurrents = OfflineFileList.parse(
        Uint8List.fromList(payload.sublist(0, 14)),
        withEndTime: true,
      );
      expect(noCurrents.files, hasLength(1));
      expect(noCurrents.files.single.endTime, 0x0A0B0C0D);
      expect(noCurrents.currentTransportTimestamp, isNull);
      expect(noCurrents.currentTransportDuration, isNull);
    });

    test('withEndTime skips zero-size entries but keeps the count', () {
      final payload = <int>[
        ...u16Le(2),
        ...u32Le(301), ...u32Le(7), ...u32Le(0),
        ...u32Le(302), ...u32Le(8), ...u32Le(20),
      ];
      final list = OfflineFileList.parse(
        Uint8List.fromList(payload),
        withEndTime: true,
      );
      expect(list.files, hasLength(1));
      expect(list.files.single.fileId, 302);
      expect(list.files.single.endTime, 8);
      expect(list.files.single.sizeBytes, 20);
      expect(list.fileCount, 2);
    });

    test('frame count, duration, payload size and head-size conversion', () {
      final twoFrames = OfflineFileEntry(fileId: 1, sizeBytes: 40);
      expect(twoFrames.frameCount, 2);
      expect(twoFrames.durationMs, 40);
      expect(twoFrames.payloadBytes, 320);

      final oneFrame = OfflineFileEntry(fileId: 1, sizeBytes: 39);
      expect(oneFrame.frameCount, 1);
      expect(oneFrame.durationMs, 20);
      expect(oneFrame.payloadBytes, 160);

      for (final size in <int>[0, -20]) {
        final empty = OfflineFileEntry(fileId: 1, sizeBytes: size);
        expect(empty.frameCount, 0);
        expect(empty.durationMs, 0);
        expect(empty.payloadBytes, 0);
      }

      expect(OfflineFileEntry.payloadBytesForHeadSize(0), 0);
      expect(OfflineFileEntry.payloadBytesForHeadSize(165), 0);
      expect(OfflineFileEntry.payloadBytesForHeadSize(166), 160);
      expect(OfflineFileEntry.payloadBytesForHeadSize(332), 320);
      expect(OfflineFileEntry.payloadBytesForHeadSize(497), 320);
      expect(OfflineFileEntry.payloadBytesForHeadSize(498), 480);
    });

    test('sizeLabel formats bytes, KB and MB', () {
      String labelForFrames(int frames) => OfflineFileEntry(
        fileId: 1,
        sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
      ).sizeLabel;

      expect(labelForFrames(0), '0 B');
      expect(labelForFrames(1), '160 B');
      expect(labelForFrames(7), '1.1 KB');
      expect(labelForFrames(64), '10.0 KB');
      expect(labelForFrames(6554), '1.00 MB');
      expect(labelForFrames(65536), '10.00 MB');
    });

    test('fileIdAsDate range boundaries and title formatting', () {
      expect(
        OfflineFileEntry(fileId: 1000000000, sizeBytes: 20).fileIdAsDate,
        isNull,
        reason: 'the lower bound is exclusive',
      );
      expect(
        OfflineFileEntry(fileId: 1000000001, sizeBytes: 20).fileIdAsDate,
        isNotNull,
      );
      expect(
        OfflineFileEntry(fileId: 19999999999, sizeBytes: 20).fileIdAsDate,
        isNotNull,
      );
      expect(
        OfflineFileEntry(fileId: 20000000000, sizeBytes: 20).fileIdAsDate,
        isNull,
        reason: 'the upper bound is exclusive',
      );
      expect(
        OfflineFileEntry(fileId: 0, sizeBytes: 20).fileIdAsDate,
        isNull,
      );

      final validId = DateTime.utc(2026, 1, 5, 12).millisecondsSinceEpoch ~/ 1000;
      final entry = OfflineFileEntry(fileId: validId, sizeBytes: 20);
      final date = entry.fileIdAsDate;
      expect(date, isNotNull);
      expect(date!.millisecondsSinceEpoch, validId * 1000);
      String p2(int n) => n.toString().padLeft(2, '0');
      final expected =
          '${date.year}-${p2(date.month)}-${p2(date.day)} '
          '${p2(date.hour)}:${p2(date.minute)}';
      expect(entry.title, expected);
      expect(entry.title, matches(RegExp(r'^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$')));

      expect(
        OfflineFileEntry(fileId: 42, sizeBytes: 20).title,
        '文件 42',
      );
      expect(
        OfflineFileEntry(fileId: 1000000000, sizeBytes: 20).title,
        '文件 1000000000',
      );
    });
  });

  group('ScannedDevice and AnkerUuids', () {
    test('displayName falls back from name to advName to id', () {
      expect(
        ScannedDevice(id: 'id', name: 'Name', advName: 'Adv', rssi: -50)
            .displayName,
        'Name',
      );
      expect(
        ScannedDevice(id: 'id', name: '', advName: 'Adv', rssi: -50)
            .displayName,
        'Adv',
      );
      expect(
        ScannedDevice(id: 'id', name: '', advName: null, rssi: -50)
            .displayName,
        'id',
      );
      expect(
        ScannedDevice(id: 'id', name: '', advName: '', rssi: -50)
            .displayName,
        'id',
      );
    });

    test('subtitle joins product code, MAC/id and binding state', () {
      expect(
        ScannedDevice(
          id: 'dev-1',
          name: 'N',
          rssi: -50,
          productCode: 'D3200',
          macAddress: 'AA:BB:CC:DD:EE:FF',
          isBoundAdvertised: true,
        ).subtitle,
        'D3200 · AA:BB:CC:DD:EE:FF · 已绑定',
      );
      expect(
        ScannedDevice(id: 'dev-1', name: 'N', rssi: -50).subtitle,
        'dev-1',
      );
      expect(
        ScannedDevice(
          id: 'dev-1',
          name: 'N',
          rssi: -50,
          productCode: 'SOUNDCORE',
        ).subtitle,
        'SOUNDCORE · dev-1',
      );
      expect(
        ScannedDevice(
          id: 'dev-1',
          name: 'N',
          rssi: -50,
          macAddress: '',
          isBoundAdvertised: true,
        ).subtitle,
        'dev-1 · 已绑定',
      );
      expect(
        ScannedDevice(
          id: '',
          name: 'N',
          rssi: -50,
          productCode: 'SOUNDCORE',
        ).subtitle,
        'SOUNDCORE',
      );
    });

    test('subtitle shortens long ids by UUID or prefix/suffix shape', () {
      expect(
        ScannedDevice(
          id: '12345678-1234-1234-1234-1234567890ab',
          name: 'N',
          rssi: -50,
        ).subtitle,
        '12345678…90ab',
      );
      expect(
        ScannedDevice(
          id: 'AABBCCDDEEFF0011',
          name: 'N',
          rssi: -50,
        ).subtitle,
        'AABBCC…0011',
      );
      expect(
        ScannedDevice(
          id: '12345678-1234-123456',
          name: 'N',
          rssi: -50,
        ).subtitle,
        '123456…3456',
      );
      expect(
        ScannedDevice(id: 'short', name: 'N', rssi: -50).subtitle,
        'short',
      );
    });

    test('looksLikeSoundcore covers every identity signal', () {
      final matching = <ScannedDevice>[
        ScannedDevice(id: 'a', name: 'N', rssi: -50, isD3200: true),
        ScannedDevice(id: 'a', name: 'N', rssi: -50, productCode: 'D3200'),
        ScannedDevice(
          id: 'a',
          name: 'N',
          rssi: -50,
          productCode: 'SOUNDCORE',
        ),
        ScannedDevice(
          id: 'a',
          name: 'N',
          rssi: -50,
          serviceUuid: '020CF5DA-0000-1000-8000-00805F9B34FB',
        ),
        ScannedDevice(id: 'a', name: 'My SoundCore', rssi: -50),
        ScannedDevice(id: 'a', name: 'Work', rssi: -50),
        ScannedDevice(id: 'a', name: '', advName: 'workbench', rssi: -50),
      ];
      for (final device in matching) {
        expect(
          device.looksLikeSoundcore,
          isTrue,
          reason: 'device ${device.name}/${device.advName}/${device.productCode} '
              'should look like soundcore',
        );
      }

      expect(
        ScannedDevice(
          id: 'a',
          name: 'Keyboard',
          rssi: -50,
          serviceUuid: '0000180f-0000-1000-8000-00805f9b34fb',
        ).looksLikeSoundcore,
        isFalse,
      );
    });

    test('AnkerUuids exposes the canonical service and characteristic GUIDs',
        () {
      expect(
        AnkerUuids.d3200Service.str128,
        '020cf5da-0000-1000-8000-00805f9b34fb',
      );
      expect(
        AnkerUuids.write.str128,
        '00007777-0000-1000-8000-00805f9b34fb',
      );
      expect(
        AnkerUuids.readNotify.str128,
        '00008888-0000-1000-8000-00805f9b34fb',
      );
      expect(
        AnkerUuids.cccd.str128,
        '00002902-0000-1000-8000-00805f9b34fb',
      );
      expect(AnkerUuids.write, Guid('00007777-0000-1000-8000-00805F9B34FB'));
      expect(AnkerUuids.readNotify, Guid('8888'));
    });

    test('isD3200Service matches case-insensitively and by contained id', () {
      expect(AnkerUuids.isD3200Service(AnkerUuids.d3200Service), isTrue);
      expect(
        AnkerUuids.isD3200Service(
          Guid('020CF5DA-0000-1000-8000-00805F9B34FB'),
        ),
        isTrue,
      );
      expect(
        AnkerUuids.isD3200Service(
          Guid('020cf5da-1234-1000-8000-00805f9b34fb'),
        ),
        isTrue,
      );
      expect(AnkerUuids.isD3200Service(Guid('180f')), isFalse);
      expect(
        AnkerUuids.isD3200Service(
          Guid('daf50c02-0000-1000-8000-00805f9b34fb'),
        ),
        isFalse,
      );
    });

    test('isWrite / isRead accept short forms and reject other UUIDs', () {
      expect(AnkerUuids.isWrite(AnkerUuids.write), isTrue);
      expect(AnkerUuids.isWrite(Guid('00007777')), isTrue);
      expect(AnkerUuids.isWrite(Guid('7777')), isTrue);
      expect(
        AnkerUuids.isWrite(Guid('00007777-0000-1000-8000-00805F9B34FB')),
        isTrue,
      );
      expect(AnkerUuids.isWrite(AnkerUuids.readNotify), isFalse);
      expect(AnkerUuids.isWrite(Guid('7778')), isFalse);
      expect(AnkerUuids.isWrite(AnkerUuids.cccd), isFalse);

      expect(AnkerUuids.isRead(AnkerUuids.readNotify), isTrue);
      expect(AnkerUuids.isRead(Guid('8888')), isTrue);
      expect(
        AnkerUuids.isRead(Guid('00008888-0000-1000-8000-00805F9B34FB')),
        isTrue,
      );
      expect(AnkerUuids.isRead(AnkerUuids.write), isFalse);
      expect(AnkerUuids.isRead(Guid('8889')), isFalse);
      expect(AnkerUuids.isRead(AnkerUuids.cccd), isFalse);
    });
  });

  group('Wi-Fi config packet and FileHeadInfo parsing', () {
    test('parseWifiConfigPacket reverses IP bytes and reads port LE', () {
      final packet = _packet(
        type: 0x1A,
        id: 0x05,
        payload: const <int>[0x01, 0x04, 0xA8, 0xC0, 0x90, 0x1F],
      );
      final endpoint = WifiExportService.parseWifiConfigPacket(
        packet,
        ssid: 'synthetic-ssid',
        password: 'synthetic-pwd',
      );
      expect(endpoint, isNotNull);
      expect(endpoint!.ip, '192.168.4.1');
      expect(endpoint.port, 8080);
      expect(endpoint.ssid, 'synthetic-ssid');
      expect(endpoint.password, 'synthetic-pwd');
      expect(endpoint.displayEndpoint, '192.168.4.1:8080');
      expect(endpoint.toString(), 'WifiEndpoint(synthetic-ssid → 192.168.4.1:8080)');

      final otherIp = WifiExportService.parseWifiConfigPacket(
        _packet(
          type: 0x1A,
          id: 0x05,
          payload: const <int>[0x02, 0x04, 0xA8, 0xC0, 0x01, 0x00],
        ),
        ssid: 's',
        password: 'p',
      )!;
      expect(otherIp.ip, '192.168.4.2');
      expect(otherIp.port, 1);
    });

    test('parseWifiConfigPacket port boundaries and rejection reasons', () {
      WifiEndpoint? parse(List<int> payload) => WifiExportService
          .parseWifiConfigPacket(
            _packet(type: 0x1A, id: 0x05, payload: payload),
            ssid: 's',
            password: 'p',
          );

      expect(parse(const <int>[1, 4, 168, 192, 0x00, 0x00]), isNull,
          reason: 'port 0 is not a usable endpoint');
      expect(parse(const <int>[1, 4, 168, 192, 0xFF, 0xFF])!.port, 65535);
      expect(parse(const <int>[1, 4, 168, 192, 0x01, 0x00])!.port, 1);

      expect(
        WifiExportService.parseWifiConfigPacket(
          _packet(type: 0x1B, id: 0x05, payload: const <int>[1, 4, 168, 192, 0x90, 0x1F]),
          ssid: 's',
          password: 'p',
        ),
        isNull,
        reason: 'wrong command type',
      );
      expect(
        WifiExportService.parseWifiConfigPacket(
          _packet(type: 0x1A, id: 0x06, payload: const <int>[1, 4, 168, 192, 0x90, 0x1F]),
          ssid: 's',
          password: 'p',
        ),
        isNull,
        reason: 'wrong command id',
      );
      expect(
        WifiExportService.parseWifiConfigPacket(
          _packet(status: 0x02, type: 0x1A, id: 0x05, payload: const <int>[1, 4, 168, 192, 0x90, 0x1F]),
          ssid: 's',
          password: 'p',
        ),
        isNull,
        reason: 'non-success status',
      );
      expect(
        WifiExportService.parseWifiConfigPacket(
          DecodedPacket(
            raw: Uint8List.fromList(
              _rxFrame(
                status: 0x01,
                type: 0x1A,
                id: 0x05,
                payload: const <int>[1, 4, 168, 192, 0x90, 0x1F],
              ),
            ),
            statusByte: 0x01,
            cmdType: 0x1A,
            cmdId: 0x05,
            payload: Uint8List.fromList(const <int>[0xFF]),
          ),
          ssid: 's',
          password: 'p',
        ),
        isNull,
        reason: 'lone FF payload is firmware refusal',
      );
    });

    test('parseWifiConfigPacket raw length boundary at 15 bytes', () {
      final shortRaw = Uint8List.fromList(const <int>[
        0x09, 0xFF, 0x00, 0x00, //
        0x01, 0x1A, 0x05, 0x0E, 0x00,
        0x01, 0x04, 0xA8, 0xC0, 0xBB, // 14 bytes total
      ]);
      expect(shortRaw, hasLength(14));
      expect(
        WifiExportService.parseWifiConfigPacket(
          DecodedPacket.fromBytes(shortRaw),
          ssid: 's',
          password: 'p',
        ),
        isNull,
      );

      // 15 bytes is the parser's minimum; it reads the port from offsets
      // 13..14. The second byte here is therefore treated as port high.
      final exactRaw = Uint8List.fromList(const <int>[
        0x09, 0xFF, 0x00, 0x00, //
        0x01, 0x1A, 0x05, 0x0F, 0x00,
        0x01, 0x04, 0xA8, 0xC0, 0x10, 0x20,
      ]);
      expect(exactRaw, hasLength(15));
      final endpoint = WifiExportService.parseWifiConfigPacket(
        DecodedPacket.fromBytes(exactRaw),
        ssid: 's',
        password: 'p',
      );
      expect(endpoint, isNotNull);
      expect(endpoint!.ip, '192.168.4.1');
      expect(endpoint.port, 0x10 | (0x20 << 8));
    });

    DecodedPacket headPacket(Uint8List raw) => DecodedPacket(
      raw: raw,
      statusByte: 0x01,
      cmdType: 0x1A,
      cmdId: 0x07,
      payload: Uint8List(0),
    );

    test('FileHeadInfo rejects frames shorter than 17 bytes', () {
      for (final length in <int>[0, 16]) {
        final info = FileHeadInfo.parse(headPacket(Uint8List(length)));
        expect(info.fileId, 0);
        expect(info.fileSize, 0);
        expect(info.errorCode, -1);
        expect(info.hasKeys, isFalse);
        expect(
          info.toString(),
          'FileHeadInfo(id=0, size=0, err=-1, keys=false)',
        );
      }
    });

    test('FileHeadInfo parses id and size at 17 bytes and error/keys '
        'boundaries at 95/96/97', () {
      Uint8List rawOf(int length, {int id = 7, int size = 160, int? errByte}) {
        final raw = Uint8List(length);
        if (length >= 17) {
          raw.setRange(9, 13, u32Le(id));
          raw.setRange(13, 17, u32Le(size));
        }
        if (errByte != null && length > 95) raw[95] = errByte;
        return raw;
      }

      final min = FileHeadInfo.parse(headPacket(rawOf(17)));
      expect(min.fileId, 7);
      expect(min.fileSize, 160);
      expect(min.errorCode, 0);
      expect(min.hasKeys, isFalse);
      expect(
        min.toString(),
        'FileHeadInfo(id=7, size=160, err=0, keys=false)',
      );

      final at95 = FileHeadInfo.parse(headPacket(rawOf(95, errByte: 9)));
      expect(at95.errorCode, 0, reason: 'offset 95 is not present in 95 bytes');
      expect(at95.hasKeys, isFalse);

      final at96 = FileHeadInfo.parse(headPacket(rawOf(96, errByte: 3)));
      expect(at96.fileId, 7);
      expect(at96.fileSize, 160);
      expect(at96.errorCode, 3);
      expect(at96.hasKeys, isFalse);
      expect(
        at96.toString(),
        'FileHeadInfo(id=7, size=160, err=3, keys=false)',
      );

      final at97 = FileHeadInfo.parse(headPacket(rawOf(97, errByte: 1)));
      expect(at97.fileId, 7);
      expect(at97.fileSize, 160);
      expect(at97.errorCode, 1);
      expect(at97.hasKeys, isTrue);
      expect(
        at97.toString(),
        'FileHeadInfo(id=7, size=160, err=1, keys=true)',
      );
    });

    test('FileHeadInfo constructor defaults', () {
      final defaults = FileHeadInfo(fileId: 3, fileSize: 4);
      expect(defaults.errorCode, 0);
      expect(defaults.hasKeys, isFalse);

      final explicit = FileHeadInfo(
        fileId: 3,
        fileSize: 4,
        errorCode: 2,
        hasKeys: true,
      );
      expect(explicit.errorCode, 2);
      expect(explicit.hasKeys, isTrue);
      expect(
        explicit.toString(),
        'FileHeadInfo(id=3, size=4, err=2, keys=true)',
      );
    });
  });
}
