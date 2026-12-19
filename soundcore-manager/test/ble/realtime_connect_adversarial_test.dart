// Adversarial boundary coverage for the realtime stream, file-key handling,
// BLE teardown and reconnect session isolation.
//
// Everything in this suite is offline: real `RealtimeBleStream`,
// `DeviceCrypto`, `WireArbiter`, `BleService` and `RecorderController`
// instances run against in-memory packet streams, fake transports and an
// isolated temp root. No Bluetooth adapter, device, bridge or TCP port is
// touched.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/ble/wire_arbiter.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';
import '../support/notification_isolation.dart';
import '../support/timer_probe.dart';

late AppTestRoot _testRoot;

const int _frameBytes = 160;

File _export(int fileId) => File(_testRoot.exportPath(fileId));
File _incomplete(int fileId) => File('${_testRoot.exportPath(fileId)}.incomplete');
Directory get _quarantineDir =>
    Directory(p.join(_testRoot.exportsDir.path, '.quarantine'));

void _trackExport(int fileId) {
  addTearDown(() async {
    for (final file in [_export(fileId), _incomplete(fileId)]) {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
  });
}

Future<void> _pump([int milliseconds = 0]) =>
    Future<void>.delayed(Duration(milliseconds: milliseconds));

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 3),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Uint8List _bytes(int seed, int length) => Uint8List.fromList(
  List<int>.generate(length, (i) => (seed + i * 13) & 0xFF),
);

DecodedPacket _packet(
  int cmdType,
  int cmdId, {
  List<int>? payload,
  Uint8List? raw,
}) => DecodedPacket(
  raw: raw ?? Uint8List(0),
  statusByte: 1,
  cmdType: cmdType,
  cmdId: cmdId,
  payload: payload == null ? Uint8List(0) : Uint8List.fromList(payload),
);

DecodedPacket _transportStatus(int fileId) => _packet(
  RxCmd.transportType,
  RxCmd.recordStatusId,
  payload: u32Le(fileId),
);

DecodedPacket _fileDone() =>
    _packet(RxCmd.transportType, RxCmd.fileDoneId);

/// One 1A/08 slice carrying [first] followed by [fill] bytes.
DecodedPacket _plainSlice(int seq, {int fill = 0x11, int first = 0xbc}) {
  final raw = Uint8List(9 + 4 + 1 + _frameBytes);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0; // flags
  raw[14] = first;
  for (var i = 15; i < raw.length; i++) {
    raw[i] = fill;
  }
  return _packet(
    RxCmd.transportType,
    RxCmd.fileSliceId,
    raw: raw,
  );
}

DecodedPacket _opaqueSlice(int seq) =>
    _plainSlice(seq, first: 0x00, fill: 0x77);

/// One deterministic 160-byte plaintext Opus frame for encrypted slice tests.
Uint8List _plainFrame(int seq) {
  final out = Uint8List(_frameBytes);
  for (var i = 0; i < out.length; i++) {
    out[i] = (0xbc + i + seq * 17) & 0xFF;
  }
  out[0] = 0xbc;
  return out;
}

DecodedPacket _encryptedSlice(
  int seq,
  Uint8List plain, {
  required Uint8List fileKey,
  required Uint8List nonce,
}) {
  final cipher = AesCtrStreamDecrypt(
    fileKey: fileKey,
    nonce: nonce,
  ).decryptChunk(plain, seq);
  if (cipher == null) throw StateError('test encryption failed');
  final raw = Uint8List(9 + 4 + 1 + _frameBytes);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw.setRange(14, 14 + _frameBytes, cipher);
  return _packet(
    RxCmd.transportType,
    RxCmd.fileSliceId,
    raw: raw,
  );
}

Uint8List _sessionKey([int seed = 0xA5]) => _bytes(seed, 32);

/// A 46-byte wrapped key whose decrypted body has an invalid magic prefix.
Uint8List _miswrappedFileKey(
  Uint8List sessionKey,
  Uint8List sessionNonce,
) {
  final garbage = Uint8List.fromList(List<int>.filled(46, 0x42));
  final wrapped = DeviceCrypto.aesCtrDecrypt(
    data: garbage,
    key: sessionKey,
    iv: sessionNonce,
  );
  if (wrapped == null) throw StateError('test wrapping failed');
  return wrapped;
}

/// A full 97-byte 1A/07 encrypted head.
DecodedPacket _keyedHead({
  required int fileId,
  required Uint8List sessionKey,
  required Uint8List fileKey,
  required Uint8List nonce,
  required Uint8List sessionNonce,
  Uint8List? wrappedFileKey,
  int fileSize = 0,
}) {
  final material = Uint8List.fromList([
    ...utf8.encode(DeviceCrypto.fileKeyMagic),
    ...fileKey,
  ]);
  final wrapped =
      wrappedFileKey ??
      DeviceCrypto.aesCtrDecrypt(
        data: material,
        key: sessionKey,
        iv: sessionNonce,
      );
  if (wrapped == null) throw StateError('test file key wrapping failed');
  final payload = Uint8List(87);
  payload.setRange(0, 4, u32Le(fileId));
  payload.setRange(4, 8, u32Le(fileSize));
  payload.setRange(8, 24, nonce);
  payload.setRange(24, 70, wrapped);
  payload.setRange(70, 86, sessionNonce);
  payload[86] = 0;
  final total = 10 + payload.length;
  final body = <int>[
    0x09, 0xFF, 0x00, 0x00, 0x01, //
    RxCmd.transportType, RxCmd.fileHeadId,
    total & 0xFF, (total >> 8) & 0xFF,
    ...payload,
  ];
  final raw = Uint8List.fromList([...body, ProtocolFrame.checksum(body)]);
  return _packet(
    RxCmd.transportType,
    RxCmd.fileHeadId,
    payload: payload,
    raw: raw,
  );
}

bool _isStartFrame(List<int> frame) =>
    frame.length >= 7 &&
    frame[5] == RxCmd.transportType &&
    frame[6] == RxCmd.fileHeadId;

ScannedDevice _device(String id) => ScannedDevice(
  id: id,
  name: 'soundcore Work',
  rssi: -40,
  productCode: 'D3200',
  isBoundAdvertised: true,
  isD3200: true,
);

List<bool> _recordConnection(BleService service) {
  final events = <bool>[];
  final sub = service.connectionState.listen(events.add);
  addTearDown(sub.cancel);
  return events;
}

/// Installs a platform-disconnect stand-in through BleService's test seam.
///
/// The seam is resolved dynamically so this suite still compiles and reports
/// concrete behavior failures when the seam is missing or shaped differently.
void _installPlatformDisconnect(
  BleService service,
  Future<void> Function(dynamic device) handler,
) {
  final dynamic dynamicService = service;
  Object? firstError;
  try {
    dynamicService.debugPlatformDisconnect = handler;
    return;
  } catch (error) {
    firstError = error;
  }
  try {
    dynamicService.debugPlatformDisconnect = () => handler(null);
    return;
  } catch (_) {}
  fail(
    'BleService does not expose a debugPlatformDisconnect test seam '
    '($firstError)',
  );
}

/// Installs fake device-level platform seams for the connect attempt body.
///
/// The seam shape is resolved dynamically, matching either a device argument
/// or a zero-argument callback, so a missing seam fails with a clear reason.
void _installDevicePlatformSeams(
  BleService service, {
  required Stream<BluetoothConnectionState> connectionState,
}) {
  final dynamic dynamicService = service;
  Object? firstError;
  try {
    dynamicService.debugDeviceConnect = (dynamic device) async {};
    dynamicService.debugDeviceIsConnected = (dynamic device) => false;
    dynamicService.debugDeviceConnectionState = (dynamic device) =>
        connectionState;
    return;
  } catch (error) {
    firstError = error;
  }
  try {
    dynamicService.debugDeviceConnect = () async {};
    dynamicService.debugDeviceIsConnected = () => false;
    dynamicService.debugDeviceConnectionState = () => connectionState;
    return;
  } catch (_) {}
  fail(
    'BleService does not expose debugDevice* test seams ($firstError)',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_realtime_connect_adv_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_testRoot);
  });

  setUp(() async {
    installNotificationIsolation();
    final quarantine = _quarantineDir;
    if (await quarantine.exists()) await quarantine.delete(recursive: true);
    final keys = _testRoot.fileKeysFile;
    if (await keys.exists()) await keys.delete();
  });

  tearDown(() async {
    clearNotificationIsolation();
    await _pump(10);
  });

  // ── Encrypted head failure must fail closed ───────────────────────────
  group('encrypted realtime head fail-closed', () {
    test('a failed encrypted head rejects 0xbc slices instead of writing them',
        () async {
      const fileId = 26120101;
      _trackExport(fileId);
      final packets = StreamController<DecodedPacket>.broadcast();
      final sessionKey = _sessionKey();
      final crypto = DeviceCrypto()..sessionKey = sessionKey;
      final frames = <Uint8List>[];
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: crypto,
        onDecryptedFrame: frames.add,
      );
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
      });

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 41,
      );
      final sessionNonce = _bytes(0x30, 16);
      packets.add(
        _keyedHead(
          fileId: fileId,
          sessionKey: sessionKey,
          fileKey: _bytes(0x10, 32),
          nonce: _bytes(0x20, 16),
          sessionNonce: sessionNonce,
          wrappedFileKey: _miswrappedFileKey(sessionKey, sessionNonce),
        ),
      );
      await _pump(60);
      expect(
        stream.state.integritySuspect,
        isTrue,
        reason: 'a keyed head that cannot be unwrapped makes the session suspect',
      );

      // These ciphertext slices deliberately start with the plaintext CELT TOC.
      packets.add(_plainSlice(0));
      packets.add(_plainSlice(1));
      await _pump(150);

      expect(
        stream.state.bytesReceived,
        0,
        reason: 'ciphertext must never pass the 0xbc plaintext heuristic',
      );
      expect(await _export(fileId).length(), 0);
      expect(frames, isEmpty);
      expect(crypto.hasFileDecryptor('$fileId'), isFalse);

      await stream.stop();
      final finalState = stream.state;
      expect(finalState.path, isNull);
      expect(finalState.bytesReceived, 0);
      expect(finalState.finalizeReason, 'stop');
      expect(await _export(fileId).exists(), isFalse);
      expect(await _incomplete(fileId).exists(), isFalse);

      final keysFile = _testRoot.fileKeysFile;
      if (await keysFile.exists()) {
        expect(await keysFile.readAsString(), isNot(contains('$fileId')));
      }
    });

    test('an encrypted head without any session key is not treated as plaintext',
        () async {
      const fileId = 26120102;
      _trackExport(fileId);
      final packets = StreamController<DecodedPacket>.broadcast();
      final crypto = DeviceCrypto();
      expect(crypto.hasSession, isFalse);
      final frames = <Uint8List>[];
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: crypto,
        onDecryptedFrame: frames.add,
      );
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
      });

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 42,
      );
      final sessionNonce = _bytes(0x34, 16);
      packets.add(
        _keyedHead(
          fileId: fileId,
          sessionKey: _sessionKey(0x11),
          fileKey: _bytes(0x12, 32),
          nonce: _bytes(0x14, 16),
          sessionNonce: sessionNonce,
          wrappedFileKey: _miswrappedFileKey(_sessionKey(0x11), sessionNonce),
        ),
      );
      await _pump(50);

      packets.add(_plainSlice(0));
      await _pump(120);
      expect(stream.state.bytesReceived, 0);
      expect(await _export(fileId).length(), 0);
      expect(frames, isEmpty);

      await stream.stop();
      final finalState = stream.state;
      expect(finalState.path, isNull);
      expect(finalState.bytesReceived, 0);
      expect(await _export(fileId).exists(), isFalse);
    });

    test('a corrupted persisted key on resume fails closed', () async {
      const fileId = 26120103;
      const token = 43;
      _trackExport(fileId);
      final file = _export(fileId);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(List<int>.filled(_frameBytes, 0x55));

      // Persisted material exists for the file, but its key length is invalid,
      // so restoring the decryptor fails. A plain resume must not silently
      // switch to accepting 0xbc bytes as plaintext.
      final keys = _testRoot.fileKeysFile;
      await keys.parent.create(recursive: true);
      await keys.writeAsString(
        jsonEncode(<String, dynamic>{
          '$fileId': <String, dynamic>{
            'key': 'aa',
            'nonce': List.filled(12, 'bb').join(),
            'savedAt': '2026-01-01T00:00:00.000Z',
          },
        }),
      );

      final packets = StreamController<DecodedPacket>.broadcast();
      final frames = <Uint8List>[];
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: DeviceCrypto(),
        onDecryptedFrame: frames.add,
      );
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
      });
      stream.seedTakeTokenForFile(fileId, token);

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.resume,
        takeToken: token,
      );
      expect(
        stream.state.integritySuspect,
        isTrue,
        reason: 'a persisted key that cannot be restored is a suspect resume',
      );
      expect(stream.state.bytesReceived, _frameBytes);

      packets.add(_plainSlice(1, fill: 0x33));
      await _pump(120);
      expect(stream.state.bytesReceived, _frameBytes);
      expect(frames, isEmpty);

      await stream.stop();
      final finalState = stream.state;
      expect(finalState.path, isNull);
      expect(finalState.integritySuspect, isTrue);
      expect(await _export(fileId).exists(), isFalse);
      final incomplete = _incomplete(fileId);
      expect(await incomplete.exists(), isTrue);
      expect(await incomplete.length(), _frameBytes);
    });

    test('a failed encrypted head does not clear a takeover head boundary',
        () async {
      const fileId = 26120104;
      _trackExport(fileId);
      final packets = StreamController<DecodedPacket>.broadcast();
      final sessionKey = _sessionKey(0x44);
      final crypto = DeviceCrypto()..sessionKey = sessionKey;
      final frames = <Uint8List>[];
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: crypto,
        onDecryptedFrame: frames.add,
        headBoundaryTimeout: const Duration(milliseconds: 80),
      );
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
      });

      final takeoverToken = stream.beginTransportTakeover();
      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 44,
        takeoverToken: takeoverToken,
      );
      final sessionNonce = _bytes(0x48, 16);
      packets.add(
        _keyedHead(
          fileId: fileId,
          sessionKey: sessionKey,
          fileKey: _bytes(0x49, 32),
          nonce: _bytes(0x4A, 16),
          sessionNonce: sessionNonce,
          wrappedFileKey: _miswrappedFileKey(sessionKey, sessionNonce),
        ),
      );
      packets.add(_plainSlice(0));
      // Wait past the head-boundary timeout: a rejected keyed session must not
      // fall back to accepting plaintext slices.
      await _pump(150);
      packets.add(_plainSlice(1));
      await _pump(80);

      expect(stream.state.bytesReceived, 0);
      expect(frames, isEmpty);
      expect(await _export(fileId).length(), 0);

      await stream.stop();
      expect(stream.state.path, isNull);
      expect(await _export(fileId).exists(), isFalse);
      expect(await _incomplete(fileId).exists(), isFalse);
    });

    test('a failed encrypted head after plaintext bytes makes the final suspect',
        () async {
      const fileId = 26120106;
      _trackExport(fileId);
      final packets = StreamController<DecodedPacket>.broadcast();
      final sessionKey = _sessionKey(0x66);
      final crypto = DeviceCrypto()..sessionKey = sessionKey;
      final frames = <Uint8List>[];
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: crypto,
        onDecryptedFrame: frames.add,
      );
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
      });

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 46,
      );
      // A legitimate keyless plaintext slice arrives before the head.
      packets.add(_plainSlice(0, fill: 0x21));
      await _until(
        () => stream.state.bytesReceived == _frameBytes,
        reason: 'plaintext slice before the head is accepted',
      );
      expect(frames, hasLength(1));

      // A reordered/broken encrypted head arrives afterwards.
      final sessionNonce = _bytes(0x68, 16);
      packets.add(
        _keyedHead(
          fileId: fileId,
          sessionKey: sessionKey,
          fileKey: _bytes(0x69, 32),
          nonce: _bytes(0x6A, 16),
          sessionNonce: sessionNonce,
          wrappedFileKey: _miswrappedFileKey(sessionKey, sessionNonce),
        ),
      );
      await _pump(60);
      expect(stream.state.integritySuspect, isTrue);
      packets.add(_plainSlice(1, fill: 0x22));
      await _pump(120);
      expect(stream.state.bytesReceived, _frameBytes);
      expect(frames, hasLength(1));

      await stream.stop();
      final finalState = stream.state;
      expect(finalState.path, isNull);
      expect(finalState.integritySuspect, isTrue);
      expect(finalState.bytesReceived, _frameBytes);
      expect(await _export(fileId).exists(), isFalse);
      final incomplete = _incomplete(fileId);
      expect(await incomplete.exists(), isTrue);
      expect(await incomplete.length(), _frameBytes);
    });

    test('a valid encrypted head still decrypts a keyed session end to end',
        () async {
      const fileId = 26120105;
      _trackExport(fileId);
      final packets = StreamController<DecodedPacket>.broadcast();
      final sessionKey = _sessionKey(0x55);
      final crypto = DeviceCrypto()..sessionKey = sessionKey;
      final frames = <Uint8List>[];
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: crypto,
        onDecryptedFrame: frames.add,
      );
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
      });

      final fileKey = _bytes(0x56, 32);
      final nonce = _bytes(0x57, 16);
      final sessionNonce = _bytes(0x58, 16);
      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 45,
      );
      packets.add(
        _keyedHead(
          fileId: fileId,
          sessionKey: sessionKey,
          fileKey: fileKey,
          nonce: nonce,
          sessionNonce: sessionNonce,
        ),
      );
      await _pump(60);
      final plain = _plainFrame(0);
      packets.add(
        _encryptedSlice(0, plain, fileKey: fileKey, nonce: nonce),
      );
      await _until(
        () => stream.state.bytesReceived == _frameBytes,
        reason: 'valid keyed slice is decrypted',
      );

      expect(stream.state.integritySuspect, isFalse);
      expect(stream.state.sequenceGaps, 0);
      expect(frames, hasLength(1));
      expect(frames.single, plain);
      expect(crypto.hasFileDecryptor('$fileId'), isTrue);

      await stream.stop();
      final finalState = stream.state;
      expect(finalState.path, isNotNull);
      expect(finalState.integritySuspect, isFalse);
      expect(await _export(fileId).readAsBytes(), plain);
    });
  });

  // ── Slice sequence anchoring ──────────────────────────────────────────
  group('realtime slice sequence anchoring', () {
    test('a fresh take whose first slice is not seq 0 is suspect and incomplete',
        () async {
      const fileId = 26120201;
      _trackExport(fileId);
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: DeviceCrypto(),
      );
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
      });

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 51,
      );
      packets.add(_plainSlice(1, fill: 0x21));
      packets.add(_plainSlice(2, fill: 0x22));
      await _until(
        () => stream.state.bytesReceived == 2 * _frameBytes,
        reason: 'both slices are written',
      );

      expect(
        stream.state.sequenceGaps,
        greaterThan(0),
        reason: 'the missing sequence 0 must count as a gap',
      );
      expect(
        stream.state.integritySuspect,
        isTrue,
        reason: 'a fresh take must anchor its first slice at sequence 0',
      );

      await stream.stop();
      final finalState = stream.state;
      expect(finalState.path, isNull);
      expect(finalState.integritySuspect, isTrue);
      expect(finalState.bytesReceived, 2 * _frameBytes);
      expect(await _export(fileId).exists(), isFalse);
      final incomplete = _incomplete(fileId);
      expect(await incomplete.exists(), isTrue);
      expect(await incomplete.length(), 2 * _frameBytes);
    });

    test('a single fresh slice with a non-zero sequence is not a complete take',
        () async {
      const fileId = 26120202;
      _trackExport(fileId);
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: DeviceCrypto(),
      );
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
      });

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 52,
      );
      packets.add(_plainSlice(7, fill: 0x27));
      await _until(
        () => stream.state.bytesReceived == _frameBytes,
        reason: 'the slice is written',
      );
      expect(stream.state.sequenceGaps, greaterThan(0));
      expect(stream.state.integritySuspect, isTrue);

      await stream.stop();
      final finalState = stream.state;
      expect(finalState.path, isNull);
      expect(finalState.integritySuspect, isTrue);
      expect(await _export(fileId).exists(), isFalse);
      expect(await _incomplete(fileId).length(), _frameBytes);
    });

    test('a cold resume ignores the tail retransmit and accepts the expected slice',
        () async {
      const fileId = 26120203;
      const token = 53;
      _trackExport(fileId);
      final file = _export(fileId);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(List<int>.filled(2 * _frameBytes, 0x55));

      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: DeviceCrypto(),
      );
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
      });
      stream.seedTakeTokenForFile(fileId, token);

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.resume,
        takeToken: token,
      );
      expect(stream.state.resumedSession, isTrue);
      expect(stream.state.bytesReceived, 2 * _frameBytes);

      // A retransmit of the already-written last slice (seq 1) is legal and
      // must be silently ignored, not appended a second time.
      packets.add(_plainSlice(1, fill: 0x21));
      await _pump(120);
      expect(
        stream.state.bytesReceived,
        2 * _frameBytes,
        reason: 'a tail retransmit must not be appended after a cold resume',
      );
      expect(stream.state.sequenceGaps, 0);
      expect(stream.state.integritySuspect, isFalse);

      // The resumed stream continues at sequence 2.
      packets.add(_plainSlice(2, fill: 0x22));
      await _until(
        () => stream.state.bytesReceived == 3 * _frameBytes,
        reason: 'the expected next slice is appended',
      );
      expect(stream.state.sequenceGaps, 0);
      expect(stream.state.integritySuspect, isFalse);

      await stream.stop();
      final finalState = stream.state;
      expect(finalState.path, isNotNull);
      expect(finalState.integritySuspect, isFalse);
      expect(await file.length(), 3 * _frameBytes);
      final bytes = await file.readAsBytes();
      expect(bytes[2 * _frameBytes], 0xbc);
      expect(
        bytes.skip(2 * _frameBytes + 1).every((value) => value == 0x22),
        isTrue,
      );
    });

    test('a cold resume whose offset is not frame aligned is suspect even before slices',
        () async {
      const fileId = 26120204;
      const token = 54;
      _trackExport(fileId);
      final file = _export(fileId);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(List<int>.filled(170, 0x55));

      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: DeviceCrypto(),
      );
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
      });
      stream.seedTakeTokenForFile(fileId, token);

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.resume,
        takeToken: token,
      );
      expect(stream.state.resumedSession, isTrue);
      expect(stream.state.bytesReceived, 170);
      expect(
        stream.state.integritySuspect,
        isTrue,
        reason: 'a non-frame-aligned append offset cannot be a contiguous take',
      );

      await stream.stop();
      final finalState = stream.state;
      expect(finalState.path, isNull);
      expect(finalState.integritySuspect, isTrue);
      expect(await _export(fileId).exists(), isFalse);
      final incomplete = _incomplete(fileId);
      expect(await incomplete.exists(), isTrue);
      expect(await incomplete.length(), 170);
    });

    test('a resume whose first new slice jumps ahead is marked suspect', () async {
      const fileId = 26120205;
      const token = 55;
      _trackExport(fileId);
      final file = _export(fileId);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(List<int>.filled(2 * _frameBytes, 0x55));

      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: DeviceCrypto(),
      );
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
      });
      stream.seedTakeTokenForFile(fileId, token);

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.resume,
        takeToken: token,
      );
      packets.add(_plainSlice(5, fill: 0x25));
      await _pump(120);

      await stream.stop();
      final finalState = stream.state;
      expect(finalState.path, isNull);
      expect(finalState.integritySuspect, isTrue);
      expect(finalState.sequenceGaps, greaterThan(0));
      expect(await _export(fileId).exists(), isFalse);
      expect(await _incomplete(fileId).exists(), isTrue);
    });

    test('an unresolved dropped slice prevents publishing the take as complete',
        () async {
      const fileId = 26120206;
      _trackExport(fileId);
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: DeviceCrypto(),
      );
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
      });

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 56,
      );
      packets.add(_opaqueSlice(0));
      await _pump(40);
      expect(stream.state.bytesReceived, 0);
      // Sequence 0 is never retransmitted as plaintext; sequence 1 arrives.
      packets.add(_plainSlice(1, fill: 0x31));
      await _until(
        () => stream.state.bytesReceived == _frameBytes,
        reason: 'the later slice is written',
      );

      expect(
        stream.state.integritySuspect ||
            stream.state.sequenceGaps > 0,
        isTrue,
        reason: 'the dropped head slice must leave a completeness signal',
      );

      await stream.stop();
      final finalState = stream.state;
      expect(finalState.path, isNull);
      expect(finalState.integritySuspect, isTrue);
      expect(await _export(fileId).exists(), isFalse);
      expect(await _incomplete(fileId).length(), _frameBytes);
    });

    test('a dropped slice recovered by the same sequence plaintext is not suspect',
        () async {
      const fileId = 26120207;
      _trackExport(fileId);
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: DeviceCrypto(),
      );
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
      });

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 57,
      );
      packets.add(_opaqueSlice(0));
      await _pump(40);
      expect(stream.state.bytesReceived, 0);
      packets.add(_plainSlice(0, fill: 0x31));
      await _until(
        () => stream.state.bytesReceived == _frameBytes,
        reason: 'the retransmitted plaintext slice is accepted',
      );

      await stream.stop();
      final finalState = stream.state;
      expect(finalState.path, isNotNull);
      expect(finalState.integritySuspect, isFalse);
      expect(finalState.sequenceGaps, 0);
      expect(finalState.bytesReceived, _frameBytes);
      final bytes = await _export(fileId).readAsBytes();
      expect(bytes.length, _frameBytes);
      expect(bytes.first, 0xbc);
    });
  });

  // ── 1A06 announcement lifecycle across non-stop finalizes ─────────────
  group('realtime file announcement lifecycle', () {
    test('a stale announcement cannot admit the old tail into a reused fresh take after done',
        () async {
      const fileId = 26120301;
      const oldToken = 61;
      const newToken = 62;
      _trackExport(fileId);
      final packets = StreamController<DecodedPacket>.broadcast();
      final release = Completer<void>();
      final frames = <Uint8List>[];
      var startWrites = 0;
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (frame) async {
          if (_isStartFrame(frame)) {
            startWrites++;
            if (startWrites == 2) await release.future;
          }
        },
        crypto: DeviceCrypto(),
        onDecryptedFrame: frames.add,
      );
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await stream.dispose();
        await packets.close();
      });

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: oldToken,
      );
      packets.add(_transportStatus(fileId));
      await _pump(20);
      packets.add(_plainSlice(0, fill: 0x21));
      await _until(
        () => stream.state.bytesReceived == _frameBytes,
        reason: 'the first take wrote its slice',
      );
      // Finalize the first take through 1A0A done (not stop), leaving the
      // announcement state from that transport behind.
      final doneFinal = stream.stateStream.firstWhere(
        (s) => !s.active && s.finalizeReason == 'done',
      );
      packets.add(_fileDone());
      final afterDone = await doneFinal.timeout(const Duration(seconds: 3));
      expect(afterDone.path, isNotNull);
      expect(await _export(fileId).length(), _frameBytes);

      // Reuse the same file id for a new fresh take. Its 1A/07 write is held
      // so the opening window can receive the previous transport's tail.
      final startB = stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: newToken,
      );
      await _until(
        () => startWrites == 2,
        reason: 'the fresh take start frame is on the wire',
      );
      frames.clear();
      packets.add(_plainSlice(0, fill: 0x22));
      await _pump(80);
      expect(
        await _export(fileId).length(),
        0,
        reason: 'no stale tail may land in the new take while it is opening',
      );

      release.complete();
      await startB.timeout(const Duration(seconds: 3));
      expect(stream.state.active, isTrue);
      expect(stream.state.takeToken, newToken);
      expect(stream.state.quarantinedPath, isNotNull);
      expect(
        stream.state.bytesReceived,
        0,
        reason: 'the previous take tail must not be replayed into the new take',
      );
      expect(frames, isEmpty);
      expect(await _export(fileId).length(), 0);

      // A fresh announcement received after this start admits the new burst.
      packets.add(_transportStatus(fileId));
      await _pump(30);
      packets.add(_plainSlice(0, fill: 0x33));
      await _until(
        () => stream.state.bytesReceived == _frameBytes,
        reason: 'the post-start announcement admits the new take slice',
      );
      expect(frames, hasLength(1));
      expect(frames.single[0], 0xbc);
      expect(frames.single.skip(1).every((v) => v == 0x33), isTrue);

      await stream.stop();
      final finalState = stream.state;
      expect(finalState.path, isNotNull);
      expect(finalState.integritySuspect, isFalse);
      final bytes = await _export(fileId).readAsBytes();
      expect(bytes.length, _frameBytes);
      expect(bytes.first, 0xbc);
      expect(bytes.skip(1).every((v) => v == 0x33), isTrue);
    });

    test('a new announcement during the opening window still admits its slices',
        () async {
      const fileId = 26120302;
      _trackExport(fileId);
      final packets = StreamController<DecodedPacket>.broadcast();
      final release = Completer<void>();
      final frames = <Uint8List>[];
      var startWrites = 0;
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (frame) async {
          if (_isStartFrame(frame)) {
            startWrites++;
            if (startWrites == 2) await release.future;
          }
        },
        crypto: DeviceCrypto(),
        onDecryptedFrame: frames.add,
      );
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await stream.dispose();
        await packets.close();
      });

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 71,
      );
      packets.add(_plainSlice(0, fill: 0x21));
      await _until(() => stream.state.bytesReceived == _frameBytes);
      await stream.stop();
      frames.clear();

      final startB = stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 72,
      );
      await _until(
        () => startWrites == 2,
        reason: 'the fresh take start frame is on the wire',
      );
      packets.add(_transportStatus(fileId));
      await _pump(30);
      packets.add(_plainSlice(0, fill: 0x44));
      await _pump(60);
      expect(await _export(fileId).length(), 0);

      release.complete();
      await startB.timeout(const Duration(seconds: 3));
      expect(stream.state.active, isTrue);
      expect(stream.state.takeToken, 72);
      expect(stream.state.bytesReceived, _frameBytes);
      expect(frames, hasLength(1));
      expect(frames.single.skip(1).every((v) => v == 0x44), isTrue);

      await stream.stop();
      expect(stream.state.path, isNotNull);
      expect(await _export(fileId).length(), _frameBytes);
    });
  });

  // ── Connect / reconnect session isolation ─────────────────────────────
  group('connect and reconnect session isolation', () {
    test('reconnecting the same device tears down the old link and re-handshakes',
        () async {
      final ble = _ControllerBle()..ecdhDevice = DeviceCrypto();
      final c = _controller(ble);
      final device = _device('remote-same');

      await c.connect(device);
      expect(c.connected, isTrue);
      expect(c.encryptReady, isTrue);
      expect(ble.encryptFrames, hasLength(1));
      expect(ble.disconnectCalls, 0);
      final firstPublicKey = _appPublicKey(ble.encryptFrames.single);

      await c.connect(device);
      expect(
        ble.disconnectCalls,
        1,
        reason: 'the already-open link must be torn down before reconnecting',
      );
      expect(ble.connectIds, ['remote-same', 'remote-same']);
      expect(
        ble.encryptFrames,
        hasLength(2),
        reason: 'a new link must perform a fresh ECDH handshake',
      );
      expect(
        _appPublicKey(ble.encryptFrames[1]),
        isNot(equals(firstPublicKey)),
        reason: 'a new link must not reuse the previous ECDH keypair',
      );
      expect(
        ble.ops.indexOf('disconnect'),
        lessThan(ble.ops.lastIndexOf('connect:remote-same')),
        reason: 'old link teardown must precede the new connect',
      );
      expect(c.connected, isTrue);
      expect(c.phase, AppPhase.ready);
      expect(c.encryptReady, isTrue);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('switching to another device while connected resets the crypto session',
        () async {
      final ble = _ControllerBle()..ecdhDevice = DeviceCrypto();
      final c = _controller(ble);

      await c.connect(_device('remote-A'));
      expect(c.connected, isTrue);
      expect(ble.encryptFrames, hasLength(1));
      final firstPublicKey = _appPublicKey(ble.encryptFrames.single);

      await c.connect(_device('remote-B'));
      expect(ble.disconnectCalls, 1);
      expect(ble.connectIds, ['remote-A', 'remote-B']);
      expect(
        ble.encryptFrames,
        hasLength(2),
        reason: 'the second device must not inherit the first link session',
      );
      expect(
        _appPublicKey(ble.encryptFrames[1]),
        isNot(equals(firstPublicKey)),
      );
      expect(ble.ops.indexOf('disconnect'), lessThan(ble.ops.indexOf('connect:remote-B')));
      expect(c.activeDevice?.id, 'remote-B');
      expect(c.connected, isTrue);
      expect(c.encryptReady, isTrue);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a late handshake response from a torn-down link cannot mark the app ready',
        () async {
      final ble = _ControllerBle()..ecdhDevice = DeviceCrypto();
      final c = _controller(ble);

      await c.connect(_device('remote-old'));
      expect(c.encryptReady, isTrue);
      expect(ble.encryptResponses, hasLength(1));
      final oldResponse = ble.encryptResponses.single;

      await c.forceDisconnect();
      await _pump();
      expect(c.connected, isFalse);
      expect(c.encryptReady, isFalse);

      // A duplicate/late 0x2E/01 response arrives when no handshake is waiting.
      ble.emitEncryptResponse(oldResponse);
      await _pump();
      expect(
        c.encryptReady,
        isFalse,
        reason: 'a handshake reply outside a pending handshake must be ignored',
      );
      expect(c.connected, isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('connect is refused while recording and leaves the live link untouched',
        () async {
      final ble = _ControllerBle()..connectedFlag = true;
      final c = _controller(ble);
      final deviceA = _device('remote-A');
      c
        ..activeDevice = deviceA
        ..lastKnownDevice = deviceA
        ..bound = true
        ..connected = true
        ..phase = AppPhase.ready
        ..recording = true
        ..encryptReady = true;

      await c.connect(_device('remote-B'));
      expect(
        ble.connectIds,
        isEmpty,
        reason: 'a connect during recording must not tear down or replace the link',
      );
      expect(ble.disconnectCalls, 0);
      expect(c.recording, isTrue);
      expect(c.connected, isTrue);
      expect(c.phase, AppPhase.ready);
      expect(c.activeDevice?.id, 'remote-A');
      expect(c.errorMessage, isNotNull);
    }, timeout: const Timeout(Duration(seconds: 15)));

    test('resetSession clears the session key, file decryptors and ECDH keypair',
        () {
      final device = DeviceCrypto();
      final app = DeviceCrypto();
      final devicePublic = device.ensureKeyPair();
      final appPublic = app.ensureKeyPair();
      final shared = device.computeEcdhShared(appPublic);
      expect(shared, isNotNull);
      expect(
        app.completeHandshake(
          devicePublicKey: devicePublic,
          deviceSharedKey: shared!,
        ),
        isTrue,
      );
      expect(app.hasSession, isTrue);
      final oldAppPublic = app.ensureKeyPair();

      final fileKey = _bytes(0x61, 32);
      final nonce = _bytes(0x62, 12);
      final sessionNonce = _bytes(0x63, 16);
      final material = Uint8List.fromList([
        ...utf8.encode(DeviceCrypto.fileKeyMagic),
        ...fileKey,
      ]);
      final wrapped = DeviceCrypto.aesCtrDecrypt(
        data: material,
        key: app.sessionKey!,
        iv: sessionNonce,
      )!;
      expect(
        app.initFileDecrypt(
          fileId: '9001',
          encryptedFileKey: wrapped,
          sessionNonce: sessionNonce,
          nonce: nonce,
        ),
        isTrue,
      );

      app.resetSession();
      expect(app.hasSession, isFalse);
      expect(app.hasFileDecryptor('9001'), isFalse);
      final newAppPublic = app.ensureKeyPair();
      expect(
        newAppPublic,
        isNot(equals(oldAppPublic)),
        reason: 'resetSession must rotate the ECDH keypair for the next link',
      );
      // The previous device reply was computed against the old App keypair.
      expect(
        app.completeHandshake(
          devicePublicKey: devicePublic,
          deviceSharedKey: shared,
        ),
        isFalse,
        reason: 'old handshake material cannot authenticate the new keypair',
      );
      expect(app.hasSession, isFalse);
    });
  });

  // ── BLE cleanup must not block on platform work ───────────────────────
  group('BLE disconnect cleanup', () {
    test('disconnect clears local session state before awaiting platform work',
        () async {
      final service = BleService()..connectSettleDelay = Duration.zero;
      addTearDown(service.dispose);
      final events = _recordConnection(service);
      service.debugConnectOnce = (device, attempt, maxAttempts) async {};

      await service.connect('remote-cleanup');
      expect(service.device, isNotNull);

      final pending = service.disconnect();
      expect(
        service.device,
        isNull,
        reason: 'local session state must be cleared synchronously on disconnect',
      );
      expect(service.isConnected, isFalse);
      await pending.timeout(const Duration(seconds: 1));
      expect(service.device, isNull);
      expect(service.isConnected, isFalse);
      expect(service.isConnecting, isFalse);
      expect(events, [false]);
      await expectLater(
        service.writeCommand(const [0x09, 0xFF]),
        throwsA(isA<StateError>()),
      );
    });

    test('disconnect does not wait for a platform disconnect that never completes',
        () async {
      final service = BleService()..connectSettleDelay = Duration.zero;
      final gate = Completer<void>();
      addTearDown(() async {
        if (!gate.isCompleted) gate.complete();
        await service.dispose();
      });
      _installPlatformDisconnect(service, (_) => gate.future);
      service.debugConnectOnce = (device, attempt, maxAttempts) async {};
      final events = _recordConnection(service);

      await service.connect('remote-slow');
      expect(service.device, isNotNull);

      final probe = TimerProbe();
      final watch = Stopwatch()..start();
      final pendingDisconnect = probe.run(() => service.disconnect());
      await pendingDisconnect.timeout(const Duration(milliseconds: 500));
      watch.stop();
      expect(watch.elapsed, lessThan(const Duration(milliseconds: 500)));
      expect(service.device, isNull);
      expect(service.isConnected, isFalse);
      expect(service.isConnecting, isFalse);
      expect(events, [false]);
      expect(
        probe.activeTimers,
        isEmpty,
        reason: 'a blocked platform disconnect must not leave a timer behind',
      );
    });

    test('platform disconnect errors are absorbed without uncaught errors',
        () async {
      final service = BleService()..connectSettleDelay = Duration.zero;
      addTearDown(service.dispose);
      Future<void> throwingPlatformDisconnect(dynamic device) {
        throw StateError('platform disconnect exploded');
      }

      _installPlatformDisconnect(service, throwingPlatformDisconnect);
      service.debugConnectOnce = (device, attempt, maxAttempts) async {};
      final events = _recordConnection(service);

      await service.connect('remote-error');
      expect(service.device, isNotNull);

      final zoneErrors = <Object>[];
      await runZonedGuarded<Future<void>>(() async {
        await service.disconnect().timeout(const Duration(milliseconds: 500));
      }, (error, stack) {
        zoneErrors.add(error);
      });
      await _pump(20);
      expect(zoneErrors, isEmpty);
      expect(service.device, isNull);
      expect(service.isConnected, isFalse);
      expect(events, [false]);
    });

    test('connect starts a new attempt without waiting for the old platform disconnect',
        () async {
      final service = BleService()..connectSettleDelay = Duration.zero;
      final gate = Completer<void>();
      addTearDown(() async {
        if (!gate.isCompleted) gate.complete();
        await service.dispose();
      });
      _installPlatformDisconnect(service, (_) => gate.future);
      var attempts = 0;
      final secondEntered = Completer<void>();
      service.debugConnectOnce = (device, attempt, maxAttempts) async {
        attempts++;
        if (attempts == 2 && !secondEntered.isCompleted) {
          secondEntered.complete();
        }
      };

      await service.connect('remote-first');
      expect(service.device, isNotNull);

      final second = service.connect('remote-second');
      await secondEntered.future.timeout(
        const Duration(milliseconds: 500),
        onTimeout: () => fail(
          'the new connect waited on the previous platform disconnect',
        ),
      );
      await second.timeout(const Duration(seconds: 1));
      expect(attempts, 2);
      expect(service.isConnecting, isFalse);
      expect(service.device?.remoteId.str, 'remote-second');
    });
  });

  // ── Wire arbiter abandonment hooks ────────────────────────────────────
  group('wire arbiter abandoned writes', () {
    test('a late platform completion after failAll does not fire the hook',
        () async {
      final gateOld = Completer<void>();
      final gateNew = Completer<void>();
      final written = <int>[];
      final arbiter = WireArbiter((frame) async {
        written.add(frame[0]);
        if (frame[0] == 0x07) await gateOld.future;
        if (frame[0] == 0x11) await gateNew.future;
      });
      var oldCompleted = 0;
      var newCompleted = 0;

      final abandoned = arbiter.write(
        const [0x07],
        onWireCompleted: () => oldCompleted++,
      );
      final abandonedError = expectLater(
        abandoned,
        throwsA(isA<StateError>()),
      );
      await _pump();
      expect(written, [0x07]);

      arbiter.failAll(StateError('link down'));
      await abandonedError;

      final fresh = arbiter.write(
        const [0x11],
        onWireCompleted: () => newCompleted++,
      );
      await _pump();
      expect(arbiter.pendingCount, 1);

      // The abandoned platform write finishes while the new job owns the wire.
      gateOld.complete();
      await _pump(10);
      expect(
        oldCompleted,
        0,
        reason: 'an abandoned write must not report wire completion',
      );
      expect(newCompleted, 0);
      expect(arbiter.pendingCount, 1);

      gateNew.complete();
      await fresh;
      expect(oldCompleted, 0);
      expect(newCompleted, 1);
      expect(arbiter.pendingCount, 0);
    });

    test('a timed-out write does not fire its hook when the platform finishes late',
        () async {
      final gate = Completer<void>();
      var completed = 0;
      final arbiter = WireArbiter(
        (frame) async {
          await gate.future;
        },
        streamingTimeout: const Duration(milliseconds: 40),
        onFatal: () async {},
      );
      final write = arbiter.write(
        const [0x07],
        wireClass: WireClass.streaming,
        onWireCompleted: () => completed++,
      );
      final timedOut = expectLater(
        write,
        throwsA(isA<TimeoutException>()),
      );
      await timedOut;
      expect(completed, 0);

      gate.complete();
      await _pump(20);
      expect(
        completed,
        0,
        reason: 'a timed-out write must not report wire completion late',
      );
      expect(arbiter.pendingCount, 0);
    });
  });

  // ── BLE connect cancellation and connecting-state ownership ───────────
  group('BLE connect cancellation', () {
    test('disconnect cancels a connect attempt waiting for the link-up event',
        () async {
      final service = BleService()..connectSettleDelay = Duration.zero;
      final connectionStates =
          StreamController<BluetoothConnectionState>.broadcast();
      addTearDown(() async {
        await service.dispose();
        await connectionStates.close();
      });
      _installPlatformDisconnect(service, (_) async {});
      _installDevicePlatformSeams(
        service,
        connectionState: connectionStates.stream,
      );
      final events = _recordConnection(service);

      final connecting = service.connect('remote-linkup');
      await _until(
        () => service.isConnecting,
        reason: 'the connect attempt starts',
      );
      // Let the attempt return from its platform connect call and settle on
      // the link-up state wait without any connected event.
      await _pump(60);

      final watch = Stopwatch()..start();
      await service.disconnect().timeout(const Duration(milliseconds: 500));
      await connecting.timeout(const Duration(milliseconds: 500));
      watch.stop();
      expect(
        watch.elapsed,
        lessThan(const Duration(milliseconds: 500)),
        reason: 'disconnect must cancel the link-up wait promptly',
      );
      expect(service.isConnecting, isFalse);
      expect(service.isConnected, isFalse);
      expect(service.device, isNull);
      expect(events, [false]);
    }, timeout: const Timeout(Duration(seconds: 10)));

    test('disconnect releases the connecting state while an attempt is still open',
        () async {
      final service = BleService()..connectSettleDelay = Duration.zero;
      final gate = Completer<void>();
      final entered = Completer<void>();
      var attempts = 0;
      service.debugConnectOnce = (device, attempt, maxAttempts) async {
        attempts++;
        if (!entered.isCompleted) entered.complete();
        await gate.future;
      };
      addTearDown(() async {
        if (!gate.isCompleted) gate.complete();
        await service.dispose();
      });
      final events = _recordConnection(service);

      final first = service.connect('remote-hold');
      await entered.future.timeout(const Duration(seconds: 2));
      expect(attempts, 1);
      expect(service.isConnecting, isTrue);

      final disc = service.disconnect();
      expect(
        service.isConnecting,
        isFalse,
        reason: 'disconnect must release the connecting state without waiting',
      );
      await disc.timeout(const Duration(seconds: 1));
      expect(service.isConnected, isFalse);
      expect(service.isConnecting, isFalse);
      expect(service.device, isNull);
      expect(events, [false]);

      gate.complete();
      await first.timeout(const Duration(seconds: 1));
    });

    test('a superseded attempt cannot clear the new attempt connecting state',
        () async {
      final service = BleService()..connectSettleDelay = Duration.zero;
      final gateFirst = Completer<void>();
      final gateSecond = Completer<void>();
      final firstEntered = Completer<void>();
      final secondEntered = Completer<void>();
      final attemptedIds = <String>[];
      var calls = 0;
      Future<void>? first;
      Future<void>? second;
      service.debugConnectOnce = (device, attempt, maxAttempts) async {
        final index = ++calls;
        attemptedIds.add(device.remoteId.str);
        if (index == 1) {
          if (!firstEntered.isCompleted) firstEntered.complete();
          await gateFirst.future;
        } else if (index == 2) {
          if (!secondEntered.isCompleted) secondEntered.complete();
          await gateSecond.future;
        }
      };
      addTearDown(() async {
        if (!gateFirst.isCompleted) gateFirst.complete();
        if (!gateSecond.isCompleted) gateSecond.complete();
        try {
          await first?.timeout(const Duration(seconds: 2));
        } catch (_) {}
        try {
          await second?.timeout(const Duration(seconds: 2));
        } catch (_) {}
        await service.dispose();
      });
      final events = _recordConnection(service);

      first = service.connect('remote-one');
      await firstEntered.future.timeout(const Duration(seconds: 2));
      expect(service.isConnecting, isTrue);

      final disc = service.disconnect();
      expect(service.isConnecting, isFalse);
      await disc.timeout(const Duration(seconds: 1));

      second = service.connect('remote-two');
      await secondEntered.future.timeout(
        const Duration(milliseconds: 500),
        onTimeout: () => fail(
          'the new connect was blocked by the canceled attempt',
        ),
      );
      expect(attemptedIds, ['remote-one', 'remote-two']);
      expect(service.isConnecting, isTrue);

      // Release the superseded attempt: its finally/cleanup must not release
      // the connecting flag that now belongs to the second attempt.
      gateFirst.complete();
      await first.timeout(const Duration(seconds: 1));
      await _pump();
      expect(
        service.isConnecting,
        isTrue,
        reason: 'a superseded attempt cannot clear the new attempt state',
      );
      expect(service.isConnected, isFalse);

      gateSecond.complete();
      await second.timeout(const Duration(seconds: 1));
      await _pump();
      expect(service.isConnecting, isFalse);
      expect(events, [false]);
    });
  });
}

Uint8List _appPublicKey(List<int> encryptFrame) =>
    Uint8List.fromList(encryptFrame.sublist(9, 74));

RecorderController _controller(_ControllerBle ble) {
  final c = RecorderController(
    ble: ble,
    loadPersistedState: false,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(milliseconds: 80),
    fileListRunTimeout: const Duration(milliseconds: 150),
  );
  // Keep the background backlog pull out of these link/session tests.
  c.autoRealtime = false;
  addTearDown(c.dispose);
  return c;
}

/// Fake transport for controller reconnect/session-isolation tests.
class _ControllerBle extends FakeBleServiceBase {
  _ControllerBle() : super(connectedFlag: false);

  final List<String> ops = <String>[];
  final List<String> connectIds = <String>[];
  final List<List<int>> encryptFrames = <List<int>>[];
  final List<Uint8List> encryptResponses = <Uint8List>[];
  int connectCalls = 0;
  int disconnectCalls = 0;
  int startScanCalls = 0;
  int stopScanCalls = 0;

  /// When set, `0x2E/01` is answered with this device's ECDH keypair.
  DeviceCrypto? ecdhDevice;

  /// When true, `0x2E/01` is accepted but never answered.
  bool silentEncryptHandshake = false;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnecting => false;

  @override
  int get rxSeq => 0;

  @override
  Future<bool> isD3200ConnectedToSystem(String remoteId) async => false;

  @override
  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {
    connectCalls++;
    connectIds.add(remoteId);
    ops.add('connect:$remoteId');
    connectedFlag = true;
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
    ops.add('disconnect');
    final wasConnected = connectedFlag;
    connectedFlag = false;
    if (wasConnected && !connectionController.isClosed) {
      connectionController.add(false);
    }
  }

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    startScanCalls++;
  }

  @override
  Future<void> stopScan() async {
    stopScanCalls++;
  }

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    final cmdType = frame.length >= 7 ? frame[5] & 0xFF : -1;
    final cmdId = frame.length >= 7 ? frame[6] & 0xFF : -1;
    if (cmdType == RxCmd.encryptType && cmdId == RxCmd.encryptHandshakeId) {
      encryptFrames.add(List<int>.from(frame));
      ops.add('encrypt');
      if (silentEncryptHandshake) return;
      final device = ecdhDevice;
      if (device == null) throw StateError('no ECDH device configured');
      final devicePublic = device.ensureKeyPair();
      final appPublic = Uint8List.fromList(frame.sublist(9, 74));
      final shared = device.computeEcdhShared(appPublic);
      if (shared == null) throw StateError('bad App ECDH public key');
      final raw = Uint8List(106);
      raw.setRange(9, 74, devicePublic);
      raw.setRange(74, 106, shared);
      encryptResponses.add(raw);
      scheduleMicrotask(() {
        if (packetController.isClosed) return;
        packetController.add(
          DecodedPacket(
            raw: raw,
            statusByte: 1,
            cmdType: RxCmd.encryptType,
            cmdId: RxCmd.encryptHandshakeId,
            payload: Uint8List(0),
          ),
        );
      });
      return;
    }
    if (cmdType == RxCmd.deviceInfoType && cmdId == RxCmd.deviceInfoId) {
      scheduleMicrotask(_emitDeviceInfo);
    }
  }

  void emitEncryptResponse(Uint8List raw) {
    if (packetController.isClosed) return;
    packetController.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: RxCmd.encryptType,
        cmdId: RxCmd.encryptHandshakeId,
        payload: Uint8List(0),
      ),
    );
  }

  void _emitDeviceInfo() {
    if (packetController.isClosed) return;
    final raw = Uint8List(66);
    raw[9] = 0; // connect status
    raw[10] = 8; // battery bucket
    raw[11] = 1; // charging
    raw[59] = 0; // not recording
    packetController.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: RxCmd.deviceInfoType,
        cmdId: RxCmd.deviceInfoId,
        payload: Uint8List(0),
      ),
    );
  }
}
