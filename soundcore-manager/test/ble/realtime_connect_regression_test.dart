import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/ble/uuids.dart';
import 'package:anker_recorder/ble/wire_arbiter.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/device_delete_policy.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/widgets/scan_sheet.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

late AppTestRoot _testRoot;

// ── shared realtime helpers ───────────────────────────────────────────────

DecodedPacket _rx(int cmdType, int cmdId, List<int> payload) {
  final length = 10 + payload.length;
  final body = <int>[
    0x09, 0xFF, 0x00, 0x00, 0x01, //
    cmdType, cmdId, length & 0xFF, length >> 8,
    ...payload,
  ];
  return DecodedPacket.fromBytes([...body, ProtocolFrame.checksum(body)]);
}

DecodedPacket _packet(
  int cmdType,
  int cmdId, {
  List<int> payload = const [],
  Uint8List? raw,
}) => DecodedPacket(
  raw: raw ?? Uint8List(0),
  statusByte: 1,
  cmdType: cmdType,
  cmdId: cmdId,
  payload: Uint8List.fromList(payload),
);

File _exportFile(int fileId) => File(_testRoot.exportPath(fileId));

File _incompleteFile(int fileId) =>
    File('${_exportFile(fileId).path}.incomplete');

Directory get _quarantineDir =>
    Directory(p.join(_testRoot.exportsDir.path, '.quarantine'));

Future<void> _deleteIfExists(File file) async {
  if (await file.exists()) await file.delete();
}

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

Future<void> _pump([int milliseconds = 0]) =>
    Future<void>.delayed(Duration(milliseconds: milliseconds));

Uint8List _bytes(int seed, int length) => Uint8List.fromList(
  List<int>.generate(length, (i) => (seed + i * 13) & 0xFF),
);

DeviceCrypto _sessionCrypto({int seed = 0xA5}) =>
    DeviceCrypto()..sessionKey = _bytes(seed, 32);

DecodedPacket _plaintextSlice(int seq, {int fill = 0x11}) {
  final payload = <int>[...u32Le(seq), 0, 0xbc, ...List<int>.filled(159, fill)];
  return _rx(RxCmd.transportType, RxCmd.fileSliceId, payload);
}

DecodedPacket _rawFirstByteSlice(int seq, int firstByte, {int fill = 0x77}) {
  final payload = <int>[
    ...u32Le(seq),
    0,
    firstByte,
    ...List<int>.filled(159, fill),
  ];
  return _rx(RxCmd.transportType, RxCmd.fileSliceId, payload);
}

DecodedPacket _opaqueSlice(int seq) => _rawFirstByteSlice(seq, 0x00);

DecodedPacket _transportStatus(int fileId) =>
    _rx(RxCmd.transportType, RxCmd.recordStatusId, u32Le(fileId));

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
  if (cipher == null) throw StateError('test AES-CTR encryption failed');
  final raw = Uint8List(9 + 4 + 1 + 160);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw.setRange(14, 174, cipher);
  return _packet(RxCmd.transportType, RxCmd.fileSliceId, raw: raw);
}

Uint8List _plainFrame(int seq) {
  final out = Uint8List(160);
  for (var i = 0; i < out.length; i++) {
    out[i] = (0xbc + i + seq * 17) & 0xFF;
  }
  out[0] = 0xbc;
  return out;
}

DecodedPacket _fileHeadPacket({
  required int fileId,
  required int fileSize,
  required Uint8List wrapKey,
  required Uint8List fileKey,
  required Uint8List nonce,
  required Uint8List sessionNonce,
}) {
  if (wrapKey.length != 32) {
    throw StateError('test session key must be 32 bytes');
  }
  final material = Uint8List.fromList([
    ...utf8.encode(DeviceCrypto.fileKeyMagic),
    ...fileKey,
  ]);
  final wrapped = DeviceCrypto.aesCtrDecrypt(
    data: material,
    key: wrapKey,
    iv: sessionNonce,
  );
  if (wrapped == null) throw StateError('test file-key wrap failed');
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
    (frame[5] & 0xFF) == RxCmd.transportType &&
    (frame[6] & 0xFF) == RxCmd.fileHeadId;

// ── shared controller / BLE fakes ─────────────────────────────────────────

ScannedDevice _device({String id = 'D3200-test', bool bound = false}) =>
    ScannedDevice(
      id: id,
      name: 'soundcore Work',
      rssi: -40,
      productCode: 'D3200',
      isBoundAdvertised: bound,
      isD3200: true,
    );

RecorderController _controller(_ControllerFakeBle ble) {
  final c = RecorderController(
    ble: ble,
    loadPersistedState: false,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const [Duration(milliseconds: 40)],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    fileListPageTimeout: const Duration(milliseconds: 300),
    fileListRunTimeout: const Duration(milliseconds: 600),
  );
  addTearDown(c.dispose);
  return c;
}

class _ControllerFakeBle extends FakeBleServiceBase {
  _ControllerFakeBle() : super(connectedFlag: false);

  final List<List<int>> writes = <List<int>>[];
  final List<String> callLog = <String>[];
  final Map<String, DeviceCrypto> deviceCryptos = <String, DeviceCrypto>{};
  final List<Uint8List> appPublicKeys = <Uint8List>[];

  int connectCalls = 0;
  int disconnectCalls = 0;
  int encryptWrites = 0;
  int scanCalls = 0;
  int stopScanCalls = 0;
  String? currentRemoteId;
  Uint8List? lastEcdhResponseRaw;
  bool _closed = false;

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
    callLog.add('connect:$remoteId');
    currentRemoteId = remoteId;
    connectedFlag = true;
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
    callLog.add('disconnect');
    connectedFlag = false;
  }

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    scanCalls++;
  }

  @override
  Future<void> stopScan() async {
    stopScanCalls++;
  }

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    final type = frame.length >= 7 ? frame[5] & 0xFF : -1;
    final id = frame.length >= 7 ? frame[6] & 0xFF : -1;
    if (type == RxCmd.encryptType && id == RxCmd.encryptHandshakeId) {
      encryptWrites++;
      final appPublicKey = Uint8List.fromList(frame.sublist(9, 74));
      appPublicKeys.add(appPublicKey);
      final remoteId = currentRemoteId ?? 'unknown';
      final device = deviceCryptos.putIfAbsent(remoteId, DeviceCrypto.new);
      final devicePublic = device.ensureKeyPair();
      final shared = device.computeEcdhShared(appPublicKey);
      if (shared == null) throw StateError('bad App ECDH public key');
      final raw = Uint8List(106);
      raw.setRange(9, 74, devicePublic);
      raw.setRange(74, 106, shared);
      lastEcdhResponseRaw = raw;
      scheduleMicrotask(() {
        if (_closed || packetController.isClosed) return;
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
    if (type == RxCmd.deviceInfoType && id == RxCmd.deviceInfoId) {
      scheduleMicrotask(() {
        if (_closed || packetController.isClosed) return;
        final raw = Uint8List(66);
        raw[9] = 0;
        raw[10] = 8;
        raw[11] = 1;
        raw[59] = 0;
        packetController.add(
          DecodedPacket(
            raw: raw,
            statusByte: 1,
            cmdType: RxCmd.deviceInfoType,
            cmdId: RxCmd.deviceInfoId,
            payload: Uint8List(0),
          ),
        );
      });
    }
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await packetController.close();
    await connectionController.close();
  }
}

final class _FakeFbpPlatform extends FlutterBluePlusPlatform {
  final StreamController<BmConnectionStateResponse> connectionStates =
      StreamController<BmConnectionStateResponse>.broadcast();
  final StreamController<BmBluetoothAdapterState> adapterStates =
      StreamController<BmBluetoothAdapterState>.broadcast();
  final StreamController<BmDiscoverServicesResult> discoveredServices =
      StreamController<BmDiscoverServicesResult>.broadcast();
  final StreamController<BmDescriptorData> descriptorWritten =
      StreamController<BmDescriptorData>.broadcast();

  Future<bool> Function(BmConnectRequest request)? onConnect;
  Future<bool> Function(BmDisconnectRequest request)? onDisconnect;
  Future<bool> Function(BmDiscoverServicesRequest request)? onDiscoverServices;

  int connectCalls = 0;
  int disconnectCalls = 0;
  int discoverCalls = 0;
  final List<String> disconnectedIds = <String>[];

  void resetForTest() {
    onConnect = null;
    onDisconnect = null;
    onDiscoverServices = null;
    connectCalls = 0;
    disconnectCalls = 0;
    discoverCalls = 0;
    disconnectedIds.clear();
  }

  void emitConnection(String remoteId, BmConnectionStateEnum state) {
    connectionStates.add(
      BmConnectionStateResponse(
        remoteId: DeviceIdentifier(remoteId),
        connectionState: state,
        disconnectReasonCode: 0,
        disconnectReasonString: 'test',
      ),
    );
  }

  @override
  Stream<BmConnectionStateResponse> get onConnectionStateChanged =>
      connectionStates.stream;

  @override
  Stream<BmBluetoothAdapterState> get onAdapterStateChanged =>
      adapterStates.stream;

  @override
  Stream<BmDiscoverServicesResult> get onDiscoveredServices =>
      discoveredServices.stream;

  @override
  Stream<BmDescriptorData> get onDescriptorWritten => descriptorWritten.stream;

  @override
  Future<BmBluetoothAdapterState> getAdapterState(
    BmBluetoothAdapterStateRequest request,
  ) async => BmBluetoothAdapterState(adapterState: BmAdapterStateEnum.on);

  @override
  Future<bool> stopScan(BmStopScanRequest request) async => false;

  @override
  Future<bool> connect(BmConnectRequest request) {
    connectCalls++;
    final handler = onConnect;
    if (handler != null) return handler(request);
    return Future<bool>.value(false);
  }

  @override
  Future<bool> disconnect(BmDisconnectRequest request) {
    disconnectCalls++;
    disconnectedIds.add(request.remoteId.str);
    final handler = onDisconnect;
    if (handler != null) return handler(request);
    return Future<bool>.value(false);
  }

  @override
  Future<bool> discoverServices(BmDiscoverServicesRequest request) {
    discoverCalls++;
    final handler = onDiscoverServices;
    if (handler != null) return handler(request);
    return Future<bool>.value(false);
  }

  @override
  Future<bool> setNotifyValue(BmSetNotifyValueRequest request) async => false;
}

_FakeFbpPlatform _fbp = _FakeFbpPlatform();

Future<void> _primeAdapterState() async {
  await FlutterBluePlus.adapterState.first.timeout(const Duration(seconds: 2));
}

BmDiscoverServicesResult _d3200Services(String remoteId) {
  final id = DeviceIdentifier(remoteId);
  final serviceUuid = AnkerUuids.d3200Service;
  BmCharacteristicProperties props({bool write = false, bool notify = false}) =>
      BmCharacteristicProperties(
        broadcast: false,
        read: false,
        writeWithoutResponse: false,
        write: write,
        notify: notify,
        indicate: false,
        authenticatedSignedWrites: false,
        extendedProperties: false,
        notifyEncryptionRequired: false,
        indicateEncryptionRequired: false,
      );
  return BmDiscoverServicesResult(
    remoteId: id,
    services: [
      BmBluetoothService(
        remoteId: id,
        primaryServiceUuid: null,
        serviceUuid: serviceUuid,
        characteristics: [
          BmBluetoothCharacteristic(
            remoteId: id,
            primaryServiceUuid: null,
            serviceUuid: serviceUuid,
            characteristicUuid: AnkerUuids.write,
            instanceId: 0,
            descriptors: [],
            properties: props(write: true),
          ),
          BmBluetoothCharacteristic(
            remoteId: id,
            primaryServiceUuid: null,
            serviceUuid: serviceUuid,
            characteristicUuid: AnkerUuids.readNotify,
            instanceId: 0,
            descriptors: [],
            properties: props(notify: true),
          ),
        ],
      ),
    ],
    success: true,
    errorCode: 0,
    errorString: '',
  );
}

/// A sheet controller whose [connect] never completes on its own, so an
/// accidental extra auto-connect cannot pop the sheet or start a timer.
class _SheetAutoConnectController extends RecorderController {
  _SheetAutoConnectController() : super(loadPersistedState: false);

  int connectCalls = 0;
  int scanCalls = 0;
  int resetCalls = 0;

  @override
  void resetScanBackoff() {
    resetCalls++;
  }

  @override
  Future<void> startScan() async {
    scanCalls++;
  }

  @override
  Future<void> connect(ScannedDevice d) {
    connectCalls++;
    return Completer<void>().future;
  }

  @override
  Future<void> refreshInfo({bool silent = false}) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_realtime_connect_regression_');
    _fbp = _FakeFbpPlatform();
    FlutterBluePlusPlatform.instance = _fbp;
  });

  tearDownAll(() async {
    await removeAppTestRoot(_testRoot);
  });

  setUp(() async {
    final quarantine = _quarantineDir;
    if (await quarantine.exists()) await quarantine.delete(recursive: true);
    final keys = _testRoot.fileKeysFile;
    if (await keys.exists()) await keys.delete();
  });

  // ── keyed 1A07 head decryption failure ────────────────────────────────

  group('keyed file head decryption failure', () {
    test('a malformed keyed head rejects the session instead of reading '
        'ciphertext bytes as plaintext slices', () async {
      const fileId = 1710000001;
      final packets = StreamController<DecodedPacket>.broadcast();
      final crypto = _sessionCrypto();
      final frames = <Uint8List>[];
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: crypto,
        onDecryptedFrame: frames.add,
      );
      final file = _exportFile(fileId);
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
        await _deleteIfExists(file);
        await _deleteIfExists(_incompleteFile(fileId));
      });

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 510001,
      );

      // A well-formed 97-byte head whose wrapped file key cannot be unwrapped
      // with this session key.
      packets.add(
        _fileHeadPacket(
          fileId: fileId,
          fileSize: 0,
          wrapKey: _bytes(0xEE, 32),
          fileKey: _bytes(0x10, 32),
          nonce: _bytes(0x20, 16),
          sessionNonce: _bytes(0x30, 16),
        ),
      );
      await _pump(120);

      // Ciphertext slices whose first byte happens to equal the CELT TOC 0xbc
      // must never pass the plaintext heuristic in a rejected keyed session.
      packets.add(_rawFirstByteSlice(0, 0xbc, fill: 0x66));
      packets.add(_rawFirstByteSlice(1, 0xbc, fill: 0x66));
      await _pump(160);

      expect(
        stream.state.bytesReceived,
        0,
        reason: 'ciphertext must not be written after a failed keyed head',
      );
      expect(frames, isEmpty);
      expect(crypto.hasFileDecryptor('$fileId'), isFalse);
      expect(await file.length(), 0);

      final path = await stream.stop();
      expect(path, isNull);
      expect(stream.state.path, isNull);
      expect(
        stream.state.integritySuspect,
        isTrue,
        reason: 'a failed keyed head must mark the session suspect',
      );
      expect(stream.state.bytesReceived, 0);
      expect(await file.exists(), isFalse);
      expect(await _incompleteFile(fileId).exists(), isFalse);
    });

    test('a keyed head without an ECDH session fails closed', () async {
      const fileId = 1710000002;
      final packets = StreamController<DecodedPacket>.broadcast();
      final crypto = DeviceCrypto();
      final frames = <Uint8List>[];
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: crypto,
        onDecryptedFrame: frames.add,
      );
      final file = _exportFile(fileId);
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
        await _deleteIfExists(file);
        await _deleteIfExists(_incompleteFile(fileId));
      });

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 510002,
      );
      packets.add(
        _fileHeadPacket(
          fileId: fileId,
          fileSize: 0,
          wrapKey: _bytes(0x44, 32),
          fileKey: _bytes(0x10, 32),
          nonce: _bytes(0x20, 16),
          sessionNonce: _bytes(0x30, 16),
        ),
      );
      await _pump(120);

      packets.add(_rawFirstByteSlice(0, 0xbc, fill: 0x55));
      await _pump(160);
      expect(
        stream.state.bytesReceived,
        0,
        reason: 'a keyed head without a session must fail closed',
      );
      expect(frames, isEmpty);
      expect(await file.length(), 0);

      final path = await stream.stop();
      expect(path, isNull);
      expect(stream.state.integritySuspect, isTrue);
      expect(await file.exists(), isFalse);
    });

    test('a failed keyed head after earlier plaintext bytes makes the final '
        'suspect and keeps no canonical export', () async {
      const fileId = 1710000003;
      final packets = StreamController<DecodedPacket>.broadcast();
      final crypto = _sessionCrypto();
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: crypto,
      );
      final file = _exportFile(fileId);
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
        await _deleteIfExists(file);
        await _deleteIfExists(_incompleteFile(fileId));
      });

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 510003,
      );
      packets.add(_plaintextSlice(0));
      await _until(
        () => stream.state.bytesReceived == 160,
        reason: 'the initial plaintext slice is written',
      );

      packets.add(
        _fileHeadPacket(
          fileId: fileId,
          fileSize: 0,
          wrapKey: _bytes(0x77, 32),
          fileKey: _bytes(0x10, 32),
          nonce: _bytes(0x20, 16),
          sessionNonce: _bytes(0x30, 16),
        ),
      );
      await _pump(120);
      packets.add(_rawFirstByteSlice(1, 0xbc, fill: 0x66));
      await _pump(160);
      expect(
        stream.state.bytesReceived,
        160,
        reason: 'the rejected keyed session must stop writing 0xbc bytes',
      );
      expect(stream.state.integritySuspect, isTrue);

      final path = await stream.stop();
      expect(path, isNull);
      expect(stream.state.path, isNull);
      expect(stream.state.integritySuspect, isTrue);
      expect(stream.state.bytesReceived, 160);
      expect(await file.exists(), isFalse);
      final incomplete = _incompleteFile(fileId);
      expect(await incomplete.exists(), isTrue);
      expect(await incomplete.length(), 160);
    });

    test('a takeover session with a failed keyed head never falls back to '
        'plaintext slices after the head timeout', () async {
      const fileId = 1710000004;
      final packets = StreamController<DecodedPacket>.broadcast();
      final crypto = _sessionCrypto();
      final frames = <Uint8List>[];
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: crypto,
        onDecryptedFrame: frames.add,
        headBoundaryTimeout: const Duration(milliseconds: 100),
      );
      final file = _exportFile(fileId);
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
        await _deleteIfExists(file);
        await _deleteIfExists(_incompleteFile(fileId));
      });

      final token = stream.beginTransportTakeover();
      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 510004,
        takeoverToken: token,
      );
      packets.add(
        _fileHeadPacket(
          fileId: fileId,
          fileSize: 0,
          wrapKey: _bytes(0x99, 32),
          fileKey: _bytes(0x10, 32),
          nonce: _bytes(0x20, 16),
          sessionNonce: _bytes(0x30, 16),
        ),
      );
      await _pump(30);
      packets.add(_rawFirstByteSlice(0, 0xbc, fill: 0x12));
      await _pump(180);
      packets.add(_rawFirstByteSlice(1, 0xbc, fill: 0x12));
      await _pump(160);

      expect(stream.state.bytesReceived, 0);
      expect(frames, isEmpty);
      expect(await file.length(), 0);
      await stream.stop();
      expect(stream.state.path, isNull);
    });

    test('a valid keyed head still decrypts and publishes normally', () async {
      const fileId = 1710000005;
      final packets = StreamController<DecodedPacket>.broadcast();
      final crypto = _sessionCrypto();
      final frames = <Uint8List>[];
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: crypto,
        onDecryptedFrame: frames.add,
      );
      final file = _exportFile(fileId);
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
        await _deleteIfExists(file);
        await _deleteIfExists(_incompleteFile(fileId));
      });
      final fileKey = _bytes(0x10, 32);
      final nonce = _bytes(0x20, 16);

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 510005,
      );
      packets.add(
        _fileHeadPacket(
          fileId: fileId,
          fileSize: 0,
          wrapKey: crypto.sessionKey!,
          fileKey: fileKey,
          nonce: nonce,
          sessionNonce: _bytes(0x30, 16),
        ),
      );
      await _pump(100);
      final plain0 = _plainFrame(0);
      final plain1 = _plainFrame(1);
      packets.add(_encryptedSlice(0, plain0, fileKey: fileKey, nonce: nonce));
      packets.add(_encryptedSlice(1, plain1, fileKey: fileKey, nonce: nonce));
      await _until(
        () => stream.state.bytesReceived == 320,
        reason: 'both keyed slices decrypt',
      );
      expect(frames, hasLength(2));
      expect(frames[0], plain0);
      expect(frames[1], plain1);
      expect(stream.state.integritySuspect, isFalse);
      expect(stream.state.sequenceGaps, 0);

      final path = await stream.stop();
      expect(path, file.path);
      expect(stream.state.integritySuspect, isFalse);
      expect(await file.length(), 320);
      final bytes = await file.readAsBytes();
      expect(bytes.sublist(0, 160), plain0);
      expect(bytes.sublist(160), plain1);
    });

    test(
      'plaintext without a key or head keeps accepting 0xbc slices',
      () async {
        const fileId = 1710000006;
        final packets = StreamController<DecodedPacket>.broadcast();
        final stream = RealtimeBleStream(
          packets: packets.stream,
          write: (_) async {},
          crypto: DeviceCrypto(),
        );
        final file = _exportFile(fileId);
        addTearDown(() async {
          await stream.dispose();
          await packets.close();
          await _deleteIfExists(file);
          await _deleteIfExists(_incompleteFile(fileId));
        });

        await stream.startForFileWithMode(
          fileId,
          mode: RealtimeStartMode.fresh,
          takeToken: 510006,
        );
        packets.add(_plaintextSlice(0, fill: 0x21));
        packets.add(_plaintextSlice(1, fill: 0x22));
        await _until(
          () => stream.state.bytesReceived == 320,
          reason: 'plaintext slices are accepted',
        );
        final path = await stream.stop();
        expect(path, file.path);
        expect(stream.state.integritySuspect, isFalse);
        expect(stream.state.sequenceGaps, 0);
        expect(await file.length(), 320);
      },
    );
  });

  // ── realtime slice sequence anchoring ─────────────────────────────────

  group('realtime slice sequence anchoring', () {
    test('a fresh take whose first written slice is seq 1 is marked '
        'incomplete and cannot feed a delete decision', () async {
      const fileId = 1720000001;
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: DeviceCrypto(),
      );
      final file = _exportFile(fileId);
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
        await _deleteIfExists(file);
        await _deleteIfExists(_incompleteFile(fileId));
      });

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 520001,
      );
      packets.add(_plaintextSlice(1));
      packets.add(_plaintextSlice(2));
      await _pump(200);

      final path = await stream.stop();
      final state = stream.state;
      expect(
        state.sequenceGaps,
        greaterThan(0),
        reason: 'missing seq 0 before the first slice is a sequence gap',
      );
      expect(state.integritySuspect, isTrue);
      expect(path, isNull);
      expect(state.path, isNull);
      final canonicalExists = await file.exists();
      expect(
        canonicalExists,
        isFalse,
        reason: 'an incomplete stream must not stay under the .opus name',
      );
      final incomplete = _incompleteFile(fileId);
      if (state.bytesReceived > 0) {
        expect(await incomplete.exists(), isTrue);
        expect(await incomplete.length(), state.bytesReceived);
      }

      const policy = DeviceDeletePolicy();
      final facts = DeviceDeleteFacts(
        autoDeleteEnabled: true,
        hasAppTake: true,
        appStopRequested: true,
        takePaused: false,
        takeInterrupted: false,
        takeFileId: fileId,
        finalFileId: fileId,
        bytesReceived: state.bytesReceived,
        sequenceGaps: state.sequenceGaps,
        resumedSession: state.resumedSession,
        integritySuspect: state.integritySuspect,
        opusExists: canonicalExists,
        opusLength: canonicalExists ? await file.length() : 0,
        devicePayloadBytes: state.bytesReceived,
        currentlyRecording: false,
        realtimeActive: false,
      );
      expect(policy.decide(facts), DeleteDecision.drop);
    });

    test('a cold resume anchors the expected first sequence from the local '
        'offset', () async {
      const fileId = 1720000002;
      const token = 520002;
      final file = _exportFile(fileId);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(List<int>.filled(320, 0x11));
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: DeviceCrypto(),
      );
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
        await _deleteIfExists(file);
        await _deleteIfExists(_incompleteFile(fileId));
      });

      stream.seedTakeTokenForFile(fileId, token);
      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.resume,
        takeToken: token,
      );
      expect(stream.state.resumedSession, isTrue);
      expect(stream.state.bytesReceived, 320);

      packets.add(_plaintextSlice(5));
      await _pump(200);
      final path = await stream.stop();
      final state = stream.state;
      expect(
        state.sequenceGaps,
        greaterThan(0),
        reason: 'offset 320 expects seq 2, not seq 5',
      );
      expect(state.integritySuspect, isTrue);
      expect(path, isNull);
      expect(await file.exists(), isFalse);
      final incomplete = _incompleteFile(fileId);
      if (state.bytesReceived > 0) {
        expect(await incomplete.exists(), isTrue);
        expect(await incomplete.length(), state.bytesReceived);
      }
    });

    test(
      'a resume with a local offset that is not a whole slice is suspect',
      () async {
        const fileId = 1720000003;
        const token = 520003;
        final file = _exportFile(fileId);
        await file.parent.create(recursive: true);
        await file.writeAsBytes(List<int>.filled(200, 0x11));
        final packets = StreamController<DecodedPacket>.broadcast();
        final stream = RealtimeBleStream(
          packets: packets.stream,
          write: (_) async {},
          crypto: DeviceCrypto(),
        );
        addTearDown(() async {
          await stream.dispose();
          await packets.close();
          await _deleteIfExists(file);
          await _deleteIfExists(_incompleteFile(fileId));
        });

        stream.seedTakeTokenForFile(fileId, token);
        await stream.startForFileWithMode(
          fileId,
          mode: RealtimeStartMode.resume,
          takeToken: token,
        );
        expect(stream.state.resumedSession, isTrue);
        expect(
          stream.state.integritySuspect,
          isTrue,
          reason: 'offset 200 is not a multiple of the 160-byte slice size',
        );

        final path = await stream.stop();
        expect(path, isNull);
        expect(await file.exists(), isFalse);
        final incomplete = _incompleteFile(fileId);
        expect(await incomplete.exists(), isTrue);
        expect(await incomplete.length(), 200);
      },
    );

    test(
      'a legal resume tolerates a tail retransmit and stays complete',
      () async {
        const fileId = 1720000004;
        const token = 520004;
        final packets = StreamController<DecodedPacket>.broadcast();
        final stream = RealtimeBleStream(
          packets: packets.stream,
          write: (_) async {},
          crypto: DeviceCrypto(),
        );
        final file = _exportFile(fileId);
        addTearDown(() async {
          await stream.dispose();
          await packets.close();
          await _deleteIfExists(file);
          await _deleteIfExists(_incompleteFile(fileId));
        });

        await stream.startForFileWithMode(
          fileId,
          mode: RealtimeStartMode.fresh,
          takeToken: token,
        );
        packets.add(_plaintextSlice(0));
        packets.add(_plaintextSlice(1));
        await _until(() => stream.state.bytesReceived == 320);
        await stream.stop();

        await stream.startForFileWithMode(
          fileId,
          mode: RealtimeStartMode.resume,
          takeToken: token,
        );
        expect(stream.state.resumedSession, isTrue);
        expect(stream.state.bytesReceived, 320);

        // The device may retransmit the last written slice after a resume; it
        // must be ignored without creating a gap.
        packets.add(_plaintextSlice(1));
        await _pump(120);
        expect(stream.state.bytesReceived, 320);

        packets.add(_plaintextSlice(2));
        await _until(() => stream.state.bytesReceived == 480);
        final path = await stream.stop();
        expect(path, file.path);
        expect(stream.state.sequenceGaps, 0);
        expect(stream.state.integritySuspect, isFalse);
        expect(await file.length(), 480);
      },
    );

    test('a dropped undecryptable slice that never recovers blocks complete '
        'publication', () async {
      const fileId = 1720000005;
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: DeviceCrypto(),
      );
      final file = _exportFile(fileId);
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
        await _deleteIfExists(file);
        await _deleteIfExists(_incompleteFile(fileId));
      });

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 520005,
      );
      packets.add(_plaintextSlice(0));
      await _until(() => stream.state.bytesReceived == 160);
      packets.add(_opaqueSlice(1));
      packets.add(_plaintextSlice(2));
      await _pump(200);

      final path = await stream.stop();
      final state = stream.state;
      expect(
        state.integritySuspect || state.sequenceGaps > 0,
        isTrue,
        reason: 'the missing slice must be visible as suspect or a gap',
      );
      expect(
        path,
        isNull,
        reason: 'an unresolved dropped slice is not a complete recording',
      );
      expect(await file.exists(), isFalse);
      final incomplete = _incompleteFile(fileId);
      if (state.bytesReceived > 0) {
        expect(await incomplete.exists(), isTrue);
        expect(await incomplete.length(), state.bytesReceived);
      }
    });

    test('a plaintext retransmit of a previously dropped sequence restores '
        'the take', () async {
      const fileId = 1720000006;
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (_) async {},
        crypto: DeviceCrypto(),
      );
      final file = _exportFile(fileId);
      addTearDown(() async {
        await stream.dispose();
        await packets.close();
        await _deleteIfExists(file);
        await _deleteIfExists(_incompleteFile(fileId));
      });

      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: 520006,
      );
      packets.add(_opaqueSlice(0));
      await _pump(80);
      expect(stream.state.bytesReceived, 0);
      packets.add(_plaintextSlice(0, fill: 0x42));
      await _until(() => stream.state.bytesReceived == 160);

      final path = await stream.stop();
      expect(path, file.path);
      expect(stream.state.sequenceGaps, 0);
      expect(stream.state.integritySuspect, isFalse);
      expect(await file.length(), 160);
      final bytes = await file.readAsBytes();
      expect(bytes.first, 0xbc);
      expect(bytes.skip(1).every((value) => value == 0x42), isTrue);
    });
  });

  // ── 1A06 announcement lifecycle ───────────────────────────────────────

  group('transport announcement lifecycle', () {
    test('a done-finalized take does not carry its announcement into a fresh '
        'take that reuses the file id', () async {
      const fileId = 1730000001;
      const oldToken = 530001;
      const newToken = 530002;
      final packets = StreamController<DecodedPacket>.broadcast();
      final release = Completer<void>();
      final writes = <List<int>>[];
      var startWrites = 0;
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (frame) async {
          writes.add(List<int>.from(frame));
          if (_isStartFrame(frame)) {
            startWrites++;
            if (startWrites >= 2 && !release.isCompleted) {
              await release.future;
            }
          }
        },
        crypto: DeviceCrypto(),
      );
      final file = _exportFile(fileId);
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await stream.dispose();
        await packets.close();
        await _deleteIfExists(file);
        await _deleteIfExists(_incompleteFile(fileId));
      });

      packets.add(_transportStatus(fileId));
      await _pump(20);
      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: oldToken,
      );
      packets.add(_plaintextSlice(0, fill: 0x11));
      await _until(() => stream.state.bytesReceived == 160);

      final done = stream.stateStream.firstWhere(
        (s) => !s.active && s.finalizeReason == 'done',
      );
      packets.add(_rx(RxCmd.transportType, RxCmd.fileDoneId, const []));
      await done.timeout(const Duration(seconds: 3));
      expect(await file.length(), 160);

      // A new take reuses the id. Its 1A07 write is held on the wire so the
      // opening window is observable; the old transport's tail arrives first.
      final startB = stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: newToken,
      );
      await _until(
        () => startWrites == 2,
        reason: 'the fresh take start is on the wire',
      );
      packets.add(_plaintextSlice(0, fill: 0x22));
      await _pump(120);
      expect(
        await file.length(),
        0,
        reason: 'the previous take tail must not enter the new export',
      );

      release.complete();
      await startB;
      expect(stream.state.active, isTrue);
      expect(stream.state.fileId, fileId);
      expect(stream.state.bytesReceived, 0);
      expect(await file.length(), 0);

      // A real post-start announcement for the same id admits the new take's
      // own slices again.
      packets.add(_transportStatus(fileId));
      packets.add(_plaintextSlice(0, fill: 0x33));
      await _until(
        () => stream.state.bytesReceived == 160,
        reason: 'the new take slice is accepted',
      );
      final path = await stream.stop();
      expect(path, file.path);
      expect(stream.state.sequenceGaps, 0);
      final bytes = await file.readAsBytes();
      expect(bytes.length, 160);
      expect(bytes.first, 0xbc);
      expect(bytes.skip(1).every((value) => value == 0x33), isTrue);
    });

    test('a pause-finalized take does not carry its announcement into a '
        'fresh take that reuses the file id', () async {
      const fileId = 1730000002;
      const oldToken = 530003;
      const newToken = 530004;
      final packets = StreamController<DecodedPacket>.broadcast();
      final release = Completer<void>();
      var startWrites = 0;
      final stream = RealtimeBleStream(
        packets: packets.stream,
        write: (frame) async {
          if (_isStartFrame(frame)) {
            startWrites++;
            if (startWrites >= 2 && !release.isCompleted) {
              await release.future;
            }
          }
        },
        crypto: DeviceCrypto(),
      );
      final file = _exportFile(fileId);
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await stream.dispose();
        await packets.close();
        await _deleteIfExists(file);
        await _deleteIfExists(_incompleteFile(fileId));
      });

      packets.add(_transportStatus(fileId));
      await _pump(20);
      await stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: oldToken,
      );
      packets.add(_plaintextSlice(0, fill: 0x15));
      await _until(() => stream.state.bytesReceived == 160);

      final paused = stream.stateStream.firstWhere(
        (s) => !s.active && s.finalizeReason == 'recording_paused',
      );
      stream.onRecordingStopped(paused: true);
      await paused.timeout(const Duration(seconds: 5));
      expect(await file.length(), 160);

      final startB = stream.startForFileWithMode(
        fileId,
        mode: RealtimeStartMode.fresh,
        takeToken: newToken,
      );
      await _until(
        () => startWrites == 2,
        reason: 'the fresh take start is on the wire',
      );
      packets.add(_plaintextSlice(0, fill: 0x26));
      await _pump(120);
      expect(
        await file.length(),
        0,
        reason: 'the paused take tail must not enter the new export',
      );

      release.complete();
      await startB;
      expect(stream.state.active, isTrue);
      expect(stream.state.bytesReceived, 0);
      expect(await file.length(), 0);
      await stream.stop();
    });
  });

  // ── controller connect / reconnect / handshake ────────────────────────

  group('connection reuse and reconnect teardown', () {
    test('connecting again while connected tears down the old link and runs '
        'a fresh ECDH handshake', () async {
      final ble = _ControllerFakeBle();
      final c = _controller(ble);
      final a = _device(id: 'D3200-A');
      final b = _device(id: 'D3200-B');
      ble.deviceCryptos[a.id] = DeviceCrypto();
      ble.deviceCryptos[b.id] = DeviceCrypto();

      await c.connect(a);
      expect(c.connected, isTrue);
      expect(c.encryptReady, isTrue);
      expect(ble.connectCalls, 1);
      expect(ble.encryptWrites, 1);
      expect(ble.disconnectCalls, 0);

      // Repeating connect for the same device must not skip teardown or reuse
      // the old session/encryptReady state.
      await c.connect(a);
      expect(ble.disconnectCalls, greaterThanOrEqualTo(1));
      expect(ble.connectCalls, 2);
      expect(
        ble.encryptWrites,
        2,
        reason: 'the repeated link needs its own ECDH handshake',
      );
      expect(c.connected, isTrue);
      expect(c.encryptReady, isTrue);
      expect(c.phase, AppPhase.ready);

      final firstDisconnect = ble.callLog.indexOf('disconnect');
      final secondConnect = ble.callLog.lastIndexOf('connect:${a.id}');
      expect(firstDisconnect, greaterThanOrEqualTo(0));
      expect(firstDisconnect, lessThan(secondConnect));

      final disconnectCountBeforeSwitch = ble.disconnectCalls;
      final encryptWritesBeforeSwitch = ble.encryptWrites;
      await c.connect(b);
      expect(
        ble.disconnectCalls,
        greaterThan(disconnectCountBeforeSwitch),
        reason: 'switching devices must tear down the previous link',
      );
      expect(
        ble.encryptWrites,
        encryptWritesBeforeSwitch + 1,
        reason: 'the new device must not reuse the previous session key',
      );
      expect(ble.currentRemoteId, b.id);
      expect(c.connected, isTrue);
      expect(c.encryptReady, isTrue);
      final switchDisconnect = ble.callLog.lastIndexOf('disconnect');
      final switchConnect = ble.callLog.lastIndexOf('connect:${b.id}');
      expect(switchDisconnect, lessThan(switchConnect));
      expect(ble.appPublicKeys, hasLength(3));
      expect(
        ble.appPublicKeys.map((key) => key.join(',')).toSet(),
        hasLength(3),
        reason: 'each new link derives a fresh App ECDH keypair',
      );
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('connecting while recording is refused without touching the BLE '
        'link', () async {
      final ble = _ControllerFakeBle()..connectedFlag = true;
      final c = _controller(ble);
      final a = _device(id: 'D3200-REC');
      final b = _device(id: 'D3200-OTHER');
      ble.currentRemoteId = a.id;
      c
        ..activeDevice = a
        ..connected = true
        ..encryptReady = true
        ..phase = AppPhase.ready
        ..recording = true;

      await c.connect(a);
      await c.connect(b);

      expect(ble.connectCalls, 0);
      expect(ble.disconnectCalls, 0);
      expect(c.recording, isTrue);
      expect(c.connected, isTrue);
      expect(c.errorMessage, isNotNull);
    });

    test(
      'a late ECDH response after teardown does not restore encryptReady',
      () async {
        final ble = _ControllerFakeBle();
        final c = _controller(ble);
        final a = _device(id: 'D3200-LATE');
        ble.deviceCryptos[a.id] = DeviceCrypto();

        await c.connect(a);
        expect(c.encryptReady, isTrue);
        final oldResponse = ble.lastEcdhResponseRaw;
        expect(oldResponse, isNotNull);

        await c.forceDisconnect();
        expect(c.connected, isFalse);
        expect(c.encryptReady, isFalse);

        ble.packetController.add(
          DecodedPacket(
            raw: Uint8List.fromList(oldResponse!),
            statusByte: 1,
            cmdType: RxCmd.encryptType,
            cmdId: RxCmd.encryptHandshakeId,
            payload: Uint8List(0),
          ),
        );
        await _pump(80);
        expect(
          c.encryptReady,
          isFalse,
          reason:
              'a response from the old link must not recreate session state',
        );
        expect(c.connected, isFalse);
      },
      timeout: const Timeout(Duration(seconds: 15)),
    );

    test('an offline connect does not issue an extra disconnect', () async {
      final ble = _ControllerFakeBle();
      final c = _controller(ble);
      final a = _device(id: 'D3200-OFFLINE');
      ble.deviceCryptos[a.id] = DeviceCrypto();

      await c.connect(a);
      expect(ble.connectCalls, 1);
      expect(ble.disconnectCalls, 0);
      expect(ble.encryptWrites, 1);
      expect(c.connected, isTrue);
      expect(c.encryptReady, isTrue);
    }, timeout: const Timeout(Duration(seconds: 15)));

    testWidgets('the scan sheet deferred auto-connect re-checks that a link '
        'became active before connecting', (tester) async {
      final d = _device(id: 'D3200-SHEET', bound: true);
      final c = _SheetAutoConnectController()
        ..bound = true
        ..lastKnownDevice = d
        ..devices = [d]
        ..phase = AppPhase.scanning;
      addTearDown(c.dispose);

      // Runs before the sheet's own post-frame callback in the same frame.
      tester.binding.addPostFrameCallback((_) {
        c.connected = true;
        c.phase = AppPhase.ready;
      });
      await tester.pumpWidget(
        ChangeNotifierProvider<RecorderController>.value(
          value: c,
          child: MaterialApp(home: const Scaffold(body: ScanDevicesSheet())),
        ),
      );
      await tester.pump();

      expect(
        c.connectCalls,
        0,
        reason: 'the deferred auto-connect must not race a link that is up',
      );
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('the scan sheet deferred auto-connect re-checks that a '
        'connect attempt already started', (tester) async {
      final d = _device(id: 'D3200-SHEET-2', bound: true);
      final c = _SheetAutoConnectController()
        ..bound = true
        ..lastKnownDevice = d
        ..devices = [d]
        ..phase = AppPhase.scanning;
      addTearDown(c.dispose);

      tester.binding.addPostFrameCallback((_) {
        c.phase = AppPhase.connecting;
      });
      await tester.pumpWidget(
        ChangeNotifierProvider<RecorderController>.value(
          value: c,
          child: MaterialApp(home: const Scaffold(body: ScanDevicesSheet())),
        ),
      );
      await tester.pump();

      expect(
        c.connectCalls,
        0,
        reason: 'the deferred auto-connect must not start a second attempt',
      );
      await tester.pumpWidget(const SizedBox());
    });
  });

  // ── BLE cleanup responsiveness and wire arbitration ───────────────────

  group('BLE teardown responsiveness', () {
    test('disconnect clears local state promptly while an in-flight connect '
        'holds the BLE operation lock', () async {
      const id = 'AA:BB:CC:DD:EE:41';
      _fbp.resetForTest();
      await _primeAdapterState();
      _fbp.onConnect = (request) async => true;
      _fbp.onDisconnect = (request) async => false;
      final service = BleService()..connectSettleDelay = Duration.zero;
      addTearDown(() async {
        await service.dispose();
      });
      final events = <bool>[];
      final sub = service.connectionState.listen(events.add);
      addTearDown(sub.cancel);

      final connectFuture = service.connect(id);
      await _until(
        () => _fbp.connectCalls == 1,
        reason: 'the platform connect starts',
      );
      // The fake platform reported a pending link: FBP connect holds the
      // global BLE operation mutex while it waits for the connection event.
      await _pump(60);
      expect(service.isConnecting, isTrue);
      expect(service.device, isNotNull);

      Object? timeoutError;
      final disconnectFuture = service.disconnect();
      try {
        await disconnectFuture.timeout(const Duration(milliseconds: 600));
      } on TimeoutException catch (e) {
        timeoutError = e;
      }
      if (timeoutError != null) {
        _fbp.emitConnection(id, BmConnectionStateEnum.disconnected);
        try {
          await connectFuture.timeout(const Duration(seconds: 2));
        } catch (_) {}
        try {
          await disconnectFuture.timeout(const Duration(seconds: 2));
        } catch (_) {}
        fail(
          'disconnect was blocked by the in-flight connect holding the BLE '
          'operation lock',
        );
      }

      await _pump(30);
      expect(events, [false]);
      expect(service.isConnected, isFalse);
      expect(service.isConnecting, isFalse);
      expect(service.device, isNull);
      await expectLater(
        service.writeCommand(const [0x09, 0xFF, 0x00, 0x00, 0x01, 0x01, 0x01]),
        throwsA(isA<StateError>()),
      );

      // Release the platform connect waiting on its state event.
      _fbp.emitConnection(id, BmConnectionStateEnum.disconnected);
      try {
        await connectFuture.timeout(const Duration(seconds: 2));
      } catch (_) {}
    });

    test(
      'disconnecting a fully ready link emits the down edge exactly once',
      () async {
        const id = 'AA:BB:CC:DD:EE:42';
        _fbp.resetForTest();
        await _primeAdapterState();
        _fbp.onConnect = (request) async {
          _fbp.emitConnection(
            request.remoteId.str,
            BmConnectionStateEnum.connected,
          );
          return true;
        };
        _fbp.onDisconnect = (request) async => false;
        _fbp.onDiscoverServices = (request) async {
          _fbp.discoveredServices.add(_d3200Services(request.remoteId.str));
          return true;
        };
        final service = BleService()..connectSettleDelay = Duration.zero;
        addTearDown(() async {
          await service.dispose();
        });
        final events = <bool>[];
        final sub = service.connectionState.listen(events.add);
        addTearDown(sub.cancel);

        await service.connect(id).timeout(const Duration(seconds: 8));
        await _pump(20);
        expect(service.isConnected, isTrue);
        expect(service.isConnecting, isFalse);
        expect(events, [true]);

        await service.disconnect().timeout(const Duration(seconds: 3));
        await _pump(20);
        expect(events, [
          true,
          false,
        ], reason: 'a ready link must emit exactly one down edge');
        expect(service.isConnected, isFalse);
        expect(service.device, isNull);
      },
      timeout: const Timeout(Duration(seconds: 15)),
    );

    test('a late completion of an abandoned wire write does not run its '
        'completion hook or disturb the next job', () async {
      final oldGate = Completer<void>();
      final nextGate = Completer<void>();
      final messages = <int>[];
      final arbiter = WireArbiter((frame) async {
        messages.add(frame.first);
        if (frame.first == 1) {
          await oldGate.future;
        } else if (frame.first == 2) {
          await nextGate.future;
        }
      });
      addTearDown(arbiter.dispose);

      var oldHook = 0;
      var nextHook = 0;
      final first = arbiter.write(
        const [1],
        wireClass: WireClass.transport,
        onWireCompleted: () => oldHook++,
      );
      await _pump(20);
      expect(arbiter.pendingCount, 1);
      arbiter.failAll(StateError('连接已断开'));
      await expectLater(first, throwsA(isA<StateError>()));
      expect(oldHook, 0);

      final second = arbiter.write(
        const [2],
        wireClass: WireClass.transport,
        onWireCompleted: () => nextHook++,
      );
      // Keep a failed assertion before the final await from leaving an
      // unhandled future error when the arbiter is disposed.
      unawaited(second.then<void>((_) {}, onError: (Object _) {}));
      await _pump(20);
      expect(messages, [1, 2]);
      expect(nextHook, 0);

      // The abandoned platform write completes after a new owner took over.
      oldGate.complete();
      await _pump(60);
      expect(
        oldHook,
        0,
        reason: 'an abandoned job must not invoke onWireCompleted',
      );
      expect(nextHook, 0);
      expect(arbiter.pendingCount, 1);

      nextGate.complete();
      await second;
      expect(nextHook, 1);
      expect(arbiter.pendingCount, 0);
    });

    test('a late completion after a wire deadline does not run its completion '
        'hook', () async {
      final gate = Completer<void>();
      final arbiter = WireArbiter(
        (frame) async => gate.future,
        transportTimeout: const Duration(milliseconds: 60),
      );
      addTearDown(arbiter.dispose);
      var hook = 0;
      final future = arbiter.write(
        const [7],
        wireClass: WireClass.transport,
        onWireCompleted: () => hook++,
      );
      await expectLater(future, throwsA(isA<TimeoutException>()));
      gate.complete();
      await _pump(60);
      expect(hook, 0);
      expect(arbiter.pendingCount, 0);
    });
  });

  // ── connect attempt cancellation ──────────────────────────────────────

  group('link-up wait cancellation', () {
    test('disconnect cancels a connect waiting for link-up and a new connect '
        'starts promptly', () async {
      const id = 'AA:BB:CC:DD:EE:61';
      const nextId = 'AA:BB:CC:DD:EE:62';
      _fbp.resetForTest();
      await _primeAdapterState();
      _fbp.onConnect = (request) async => false;
      _fbp.onDisconnect = (request) async => false;
      final service = BleService()..connectSettleDelay = Duration.zero;
      addTearDown(() async {
        await service.dispose();
      });
      final events = <bool>[];
      final sub = service.connectionState.listen(events.add);
      addTearDown(sub.cancel);

      final connectFuture = service.connect(id);
      await _until(
        () => _fbp.connectCalls == 1,
        reason: 'the platform connect is called',
      );
      await _pump(80);
      expect(service.isConnecting, isTrue);

      await service.disconnect().timeout(const Duration(milliseconds: 600));
      await _pump(20);
      expect(service.isConnecting, isFalse);

      var connectedSettled = false;
      try {
        await connectFuture.timeout(const Duration(milliseconds: 700));
        connectedSettled = true;
      } on TimeoutException {
        connectedSettled = false;
      }
      expect(
        connectedSettled,
        isTrue,
        reason:
            'disconnect must cancel the link-up wait instead of holding '
            'the attempt for the full timeout',
      );
      expect(service.isConnecting, isFalse);
      expect(events, [false]);

      final attempts = <String>[];
      service.debugConnectOnce = (device, attempt, maxAttempts) async {
        attempts.add(device.remoteId.str);
      };
      await service.connect(nextId).timeout(const Duration(seconds: 1));
      expect(attempts, [nextId]);
      expect(service.isConnecting, isFalse);
    }, timeout: const Timeout(Duration(seconds: 12)));

    test('disconnect clears connecting state while the platform connect call '
        'is still pending', () async {
      const id = 'AA:BB:CC:DD:EE:63';
      _fbp.resetForTest();
      await _primeAdapterState();
      final gate = Completer<bool>();
      _fbp.onConnect = (request) {
        if (request.remoteId.str == id) return gate.future;
        return Future<bool>.value(false);
      };
      _fbp.onDisconnect = (request) async => false;
      final service = BleService()..connectSettleDelay = Duration.zero;
      addTearDown(() async {
        if (!gate.isCompleted) gate.complete(false);
        await service.dispose();
      });
      final events = <bool>[];
      final sub = service.connectionState.listen(events.add);
      addTearDown(sub.cancel);

      final connectFuture = service.connect(id);
      await _until(
        () => _fbp.connectCalls == 1,
        reason: 'the platform connect is called',
      );
      await _pump(40);
      expect(service.isConnecting, isTrue);

      Object? timeoutError;
      final disconnectFuture = service.disconnect();
      try {
        await disconnectFuture.timeout(const Duration(milliseconds: 600));
      } on TimeoutException catch (e) {
        timeoutError = e;
      }
      if (timeoutError != null) {
        gate.complete(false);
        try {
          await connectFuture.timeout(const Duration(seconds: 2));
        } catch (_) {}
        try {
          await disconnectFuture.timeout(const Duration(seconds: 2));
        } catch (_) {}
        fail(
          'disconnect must clear local state without waiting for the '
          'pending platform connect call',
        );
      }

      await _pump(20);
      expect(service.isConnecting, isFalse);
      expect(service.isConnected, isFalse);
      expect(service.device, isNull);
      expect(events, [false]);

      gate.complete(false);
      await connectFuture.timeout(const Duration(seconds: 2));
      expect(service.isConnected, isFalse);
    });
  });
}
