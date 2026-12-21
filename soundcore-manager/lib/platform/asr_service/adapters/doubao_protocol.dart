import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

/// Volcengine BigModel streaming binary protocol constants.
///
/// Wire shape follows the official reference protocol.py sample: a 4-byte
/// header `[version/headerSize, type/flags, serialization/compression,
/// reserved]`, optional big-endian sequence/event fields, and a 4-byte payload
/// length before JSON/audio payload bytes.
class DoubaoMessageType {
  DoubaoMessageType._();

  static const int clientFullRequest = 0x1;
  static const int clientAudioOnlyRequest = 0x2;
  static const int serverFullResponse = 0x9;
  static const int serverAck = 0xb;
  static const int serverErrorResponse = 0xf;
}

class DoubaoFlags {
  DoubaoFlags._();

  static const int noSequence = 0x0;
  static const int posSequence = 0x1;
  static const int negSequence = 0x2;
  static const int negWithSequence = 0x3;
  static const int msgWithEvent = 0x4;
}

class DoubaoSerialization {
  DoubaoSerialization._();

  static const int none = 0x0;
  static const int json = 0x1;
  static const int thrift = 0x3;
  static const int custom = 0xf;
}

class DoubaoCompression {
  DoubaoCompression._();

  static const int none = 0x0;
  static const int gzip = 0x1;
  static const int custom = 0xf;
}

/// Four-byte header of one binary frame.
@immutable
class DoubaoHeader {
  const DoubaoHeader({
    this.version = 1,
    this.headerSize = 1,
    required this.messageType,
    required this.flags,
    this.serialization = DoubaoSerialization.json,
    this.compression = DoubaoCompression.gzip,
    this.reserved = 0,
  });

  final int version;
  final int headerSize;
  final int messageType;
  final int flags;
  final int serialization;
  final int compression;
  final int reserved;

  Uint8List toBytes() => Uint8List.fromList(<int>[
    ((version & 0xf) << 4) | (headerSize & 0xf),
    ((messageType & 0xf) << 4) | (flags & 0xf),
    ((serialization & 0xf) << 4) | (compression & 0xf),
    reserved & 0xff,
  ]);

  static DoubaoHeader parse(Uint8List bytes) {
    if (bytes.length < 4) {
      throw const FormatException('doubao frame shorter than 4-byte header');
    }
    return DoubaoHeader(
      version: (bytes[0] >> 4) & 0xf,
      headerSize: bytes[0] & 0xf,
      messageType: (bytes[1] >> 4) & 0xf,
      flags: bytes[1] & 0xf,
      serialization: (bytes[2] >> 4) & 0xf,
      compression: bytes[2] & 0xf,
      reserved: bytes[3],
    );
  }

  @override
  bool operator ==(Object other) =>
      other is DoubaoHeader &&
      other.version == version &&
      other.headerSize == headerSize &&
      other.messageType == messageType &&
      other.flags == flags &&
      other.serialization == serialization &&
      other.compression == compression &&
      other.reserved == reserved;

  @override
  int get hashCode => Object.hash(
    version,
    headerSize,
    messageType,
    flags,
    serialization,
    compression,
    reserved,
  );

  @override
  String toString() =>
      'DoubaoHeader(v$version, size=$headerSize, type=$messageType, '
      'flags=$flags, ser=$serialization, comp=$compression)';
}

/// Decoded server response frame.
@immutable
class DoubaoResponse {
  DoubaoResponse({
    required this.header,
    this.messageType = 0,
    this.flags = 0,
    this.sequence,
    this.event,
    this.isLastPackage = false,
    this.errorCode,
    this.payloadSize,
    Uint8List? payloadBytes,
    this.payloadMsg,
    this.decodeFailed = false,
  }) : payloadBytes = payloadBytes ?? _emptyBytes;

  final DoubaoHeader header;
  final int messageType;
  final int flags;
  final int? sequence;
  final int? event;
  final bool isLastPackage;
  final int? errorCode;
  final int? payloadSize;
  final Uint8List payloadBytes;
  final Object? payloadMsg;

  /// True when a non-empty payload failed gzip decompression or JSON decoding.
  /// Callers must treat this as an error instead of silently reusing stale
  /// partial text (especially for the final response frame).
  final bool decodeFailed;

  bool get isServerError =>
      messageType == DoubaoMessageType.serverErrorResponse ||
      errorCode != null;

  bool get isServerAck => messageType == DoubaoMessageType.serverAck;
  bool get isServerFullResponse =>
      messageType == DoubaoMessageType.serverFullResponse;
}

final Uint8List _emptyBytes = Uint8List(0);

Uint8List _int32(int value) {
  final bytes = Uint8List(4);
  ByteData.sublistView(bytes).setInt32(0, value, Endian.big);
  return bytes;
}

Uint8List _uint32(int value) {
  final bytes = Uint8List(4);
  ByteData.sublistView(bytes).setUint32(0, value, Endian.big);
  return bytes;
}

/// Builds the official 4-byte header. Defaults match the reference sample:
/// version 1, header size 1, JSON serialization, gzip compression.
Uint8List encodeDoubaoHeader({
  int version = 1,
  int messageType = DoubaoMessageType.clientFullRequest,
  int flags = DoubaoFlags.posSequence,
  int serialization = DoubaoSerialization.json,
  int compression = DoubaoCompression.gzip,
  int reserved = 0x00,
}) {
  return DoubaoHeader(
    version: version,
    messageType: messageType,
    flags: flags,
    serialization: serialization,
    compression: compression,
    reserved: reserved,
  ).toBytes();
}

int _int32At(Uint8List bytes, int offset) =>
    ByteData.sublistView(bytes).getInt32(offset, Endian.big);

int _uint32At(Uint8List bytes, int offset) =>
    ByteData.sublistView(bytes).getUint32(offset, Endian.big);

/// Encodes the initial full client request frame.
///
/// Header: `[0x11, 0x11, 0x11, 0x00]` (full request, positive sequence,
/// JSON+gzip) unless compression is disabled (`0x10` in byte 2).
Uint8List encodeDoubaoFullClientRequest({
  required int sequence,
  required Map<String, Object?> payload,
  bool compress = true,
}) {
  final jsonBytes = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
  final body = compress
      ? Uint8List.fromList(gzip.encode(jsonBytes))
      : jsonBytes;
  final header = encodeDoubaoHeader(
    messageType: DoubaoMessageType.clientFullRequest,
    flags: DoubaoFlags.posSequence,
    serialization: DoubaoSerialization.json,
    compression: compress ? DoubaoCompression.gzip : DoubaoCompression.none,
  );
  final builder = BytesBuilder(copy: false)
    ..add(header)
    ..add(_int32(sequence))
    ..add(_uint32(body.length))
    ..add(body);
  return builder.takeBytes();
}

/// Encodes one audio-only client request frame.
///
/// The final frame uses [DoubaoFlags.negWithSequence] (`0x3`) and a negative
/// big-endian sequence number, matching `new_audio_only_request(seq, ...,
/// is_last=True)`.
Uint8List encodeDoubaoAudioRequest({
  required int sequence,
  required Uint8List audio,
  bool isLast = false,
  bool compress = true,
}) {
  final body = compress
      ? Uint8List.fromList(gzip.encode(audio))
      : Uint8List.fromList(audio);
  final header = encodeDoubaoHeader(
    messageType: DoubaoMessageType.clientAudioOnlyRequest,
    flags: isLast ? DoubaoFlags.negWithSequence : DoubaoFlags.posSequence,
    serialization: DoubaoSerialization.json,
    compression: compress ? DoubaoCompression.gzip : DoubaoCompression.none,
  );
  final signedSequence = isLast ? -sequence.abs() : sequence.abs();
  final builder = BytesBuilder(copy: false)
    ..add(header)
    ..add(_int32(signedSequence))
    ..add(_uint32(body.length))
    ..add(body);
  return builder.takeBytes();
}

/// Parses one server response frame.
///
/// Flags bit 0 (`0x1`) = sequence present; bit 1 (`0x2`) = last package;
/// bit 2 (`0x4`) = event id present. Server full responses carry a uint32
/// payload size; server error responses carry int32 error code + uint32 size.
DoubaoResponse parseDoubaoResponse(Uint8List bytes, {bool decompress = true}) {
  if (bytes.length < 4) {
    throw const FormatException('doubao frame shorter than 4-byte header');
  }
  final header = DoubaoHeader.parse(bytes);
  final headerBytes = header.headerSize * 4;
  if (header.headerSize < 1 || bytes.length < headerBytes) {
    throw FormatException(
      'doubao frame header size ${header.headerSize} exceeds length',
    );
  }
  var payload = Uint8List.sublistView(bytes, headerBytes);
  final flags = header.flags;
  int? sequence;
  int? event;
  var isLast = false;

  if (flags & DoubaoFlags.posSequence != 0) {
    if (payload.length < 4) {
      throw const FormatException('doubao frame missing sequence');
    }
    sequence = _int32At(payload, 0);
    payload = Uint8List.sublistView(payload, 4);
  }
  if (flags & DoubaoFlags.negSequence != 0) {
    isLast = true;
  }
  if (flags & DoubaoFlags.msgWithEvent != 0) {
    if (payload.length < 4) {
      throw const FormatException('doubao frame missing event id');
    }
    event = _int32At(payload, 0);
    payload = Uint8List.sublistView(payload, 4);
  }

  int? errorCode;
  int? payloadSize;
  if (header.messageType == DoubaoMessageType.serverFullResponse) {
    if (payload.length < 4) {
      throw const FormatException('doubao response missing payload size');
    }
    payloadSize = _uint32At(payload, 0);
    payload = Uint8List.sublistView(payload, 4);
  } else if (header.messageType == DoubaoMessageType.serverErrorResponse) {
    if (payload.length < 8) {
      throw const FormatException('doubao error frame too short');
    }
    errorCode = _int32At(payload, 0);
    payloadSize = _uint32At(payload, 4);
    payload = Uint8List.sublistView(payload, 8);
  }

  if (payloadSize != null && payloadSize >= 0) {
    if (payloadSize < payload.length) {
      payload = Uint8List.sublistView(payload, 0, payloadSize);
    }
  }
  final rawPayload = Uint8List.fromList(payload);
  var decodedBytes = rawPayload;
  var decodeFailed = false;
  if (rawPayload.isNotEmpty &&
      header.compression == DoubaoCompression.gzip &&
      decompress) {
    try {
      decodedBytes = Uint8List.fromList(gzip.decode(rawPayload));
    } catch (_) {
      decodeFailed = true;
      decodedBytes = rawPayload;
    }
  }
  Object? payloadMsg;
  if (!decodeFailed &&
      decodedBytes.isNotEmpty &&
      header.serialization == DoubaoSerialization.json) {
    try {
      payloadMsg = jsonDecode(utf8.decode(decodedBytes));
    } catch (_) {
      decodeFailed = true;
      payloadMsg = null;
    }
  } else if (!decodeFailed && decodedBytes.isNotEmpty) {
    payloadMsg = decodedBytes;
  }

  return DoubaoResponse(
    header: header,
    messageType: header.messageType,
    flags: flags,
    sequence: sequence,
    event: event,
    isLastPackage: isLast,
    errorCode: errorCode,
    payloadSize: payloadSize,
    payloadBytes: decodedBytes,
    payloadMsg: payloadMsg,
    decodeFailed: decodeFailed,
  );
}
