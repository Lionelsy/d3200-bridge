// Multi-device binding safety for the real RecorderController:
//  - a scan batch never auto-claims/adopts a stranger's bound advertisement
//    when this Mac has no saved unit;
//  - reconnecting the saved unit verifies the reported serial number and
//    disconnects safely without overwriting the saved identity/info.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_messages.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/fake_ble_service_base.dart';

ScannedDevice _device({
  required String id,
  String? macAddress,
  bool bound = false,
  bool isD3200 = true,
}) => ScannedDevice(
  id: id,
  name: 'soundcore Work',
  rssi: -40,
  macAddress: macAddress,
  productCode: 'D3200',
  isBoundAdvertised: bound,
  isD3200: isD3200,
);

bool _frameEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if ((a[i] & 0xFF) != (b[i] & 0xFF)) return false;
  }
  return true;
}

Uint8List _deviceInfoRaw({
  required String serialNumber,
  int batteryRaw = 8,
  bool recording = false,
}) {
  final raw = Uint8List(66);
  raw[9] = 0; // connect status
  raw[10] = batteryRaw & 0xFF;
  raw[11] = 1; // charging
  raw.setRange(12, 17, ascii.encode('01.23'));
  final sn = ascii.encode(serialNumber.toLowerCase());
  final snLength = sn.length > 16 ? 16 : sn.length;
  raw.setRange(17, 17 + snLength, sn.sublist(0, snLength));
  raw[59] = recording ? 1 : 0;
  return raw;
}

Future<void> _pumpEventQueue() async {
  for (var i = 0; i < 4; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 6),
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory deviceDir;
  late File deviceFile;

  setUpAll(() async {
    deviceDir = await Directory.systemTemp.createTemp('binding_safety_');
    deviceFile = File(p.join(deviceDir.path, 'bound_device.json'));
  });

  tearDownAll(() async {
    DeviceStore.debugFileOverride = null;
    try {
      await deviceDir.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    DeviceStore.debugFileOverride = deviceFile;
    if (await deviceFile.exists()) await deviceFile.delete();
  });

  test(
    'a bound advertisement is never auto-claimed without a saved unit',
    () async {
      final ble = _BindingFakeBle();
      final c = RecorderController(ble: ble, loadPersistedState: false);
      addTearDown(c.dispose);

      final stranger = _device(
        id: 'stranger-bound',
        macAddress: 'AA:BB:CC:DD:EE:FF',
        bound: true,
      );
      ble.emitScan([stranger]);
      await _pumpEventQueue();

      expect(c.devices, [stranger], reason: 'the scan list still renders');
      expect(c.lastKnownDevice, isNull, reason: 'no auto-claim of a stranger');
      expect(c.activeDevice, isNull);
      expect(c.bound, isFalse);
      expect(ble.connectCalls, 0, reason: 'never auto-reconnect a stranger');
      expect(
        await deviceFile.exists(),
        isFalse,
        reason: 'nothing may be persisted as this Mac\'s bound unit',
      );
    },
  );

  test(
    'a saved bound device is still auto-reconnected from a scan batch',
    () async {
      final ble = _BindingFakeBle();
      final saved = _device(
        id: 'own-device',
        macAddress: '11:22:33:44:55:66',
        bound: true,
      );
      final c = RecorderController(
        ble: ble,
        persistedDeviceLoader: () async =>
            (bound: true, device: saved, info: null),
      );
      addTearDown(c.dispose);
      await _until(
        () => c.bound && c.lastKnownDevice?.id == saved.id,
        reason: 'persisted unit loaded',
      );

      ble.emitScan([
        _device(id: 'stranger', macAddress: 'AA:BB:CC:DD:EE:FF', bound: true),
        saved,
      ]);
      await _until(() => ble.connectCalls == 1, reason: 'saved unit reconnect');
      expect(ble.connectedId, saved.id);
    },
  );

  test(
    'reconnect with a different serial disconnects and keeps the saved unit',
    () async {
      final ble = _BindingFakeBle()..infoSerialNumber = 'sn-stranger-0002';
      final saved = _device(
        id: 'own-device',
        macAddress: '11:22:33:44:55:66',
        bound: true,
      );
      const savedSn = 'sn-own-0001';
      final c = RecorderController(
        ble: ble,
        persistedDeviceLoader: () async => (
          bound: true,
          device: saved,
          info: DeviceInfoModel(
            serialNumber: savedSn,
            firmwareVersion: '01.23',
            battery: 50,
          ),
        ),
      );
      addTearDown(c.dispose);
      await _until(
        () => c.bound && c.lastKnownDevice?.id == saved.id,
        reason: 'persisted unit loaded',
      );

      await c.connect(saved);
      await _until(
        () =>
            ble.disconnectCalls > 0 &&
            !c.connected &&
            c.errorMessage == M.deviceSerialMismatch.text(AppL10n.current),
        reason: 'mismatched link disconnected with an error',
      );

      expect(ble.connectCalls, 1);
      expect(c.errorMessage, M.deviceSerialMismatch.text(AppL10n.current));
      expect(c.lastKnownDevice?.id, saved.id);
      expect(c.lastKnownInfo?.serialNumber, savedSn);
      expect(c.info, isNull, reason: 'mismatched identity is not adopted');
      expect(c.bound, isTrue);

      // The persisted snapshot is restored too (the mismatched device must not
      // overwrite it on disk).
      await _until(() {
        if (!deviceFile.existsSync()) return false;
        final raw = deviceFile.readAsStringSync();
        return raw.contains(savedSn) && raw.contains(saved.id);
      }, reason: 'saved unit persisted');
      final decoded =
          jsonDecode(deviceFile.readAsStringSync()) as Map<String, dynamic>;
      expect(decoded['bound'], isTrue);
      expect((decoded['device'] as Map)['id'], saved.id);
      expect((decoded['info'] as Map)['serialNumber'], savedSn);
      expect(decoded['infoDeviceId'], saved.id);
    },
  );

  test(
    'reconnect with the saved serial keeps the link and updates info',
    () async {
      final ble = _BindingFakeBle()..infoSerialNumber = 'sn-own-0001';
      final saved = _device(
        id: 'own-device',
        macAddress: '11:22:33:44:55:66',
        bound: true,
      );
      final c = RecorderController(
        ble: ble,
        persistedDeviceLoader: () async => (
          bound: true,
          device: saved,
          info: DeviceInfoModel(
            serialNumber: 'sn-own-0001',
            firmwareVersion: '01.23',
            battery: 50,
          ),
        ),
      );
      addTearDown(c.dispose);
      await _until(
        () => c.bound && c.lastKnownDevice?.id == saved.id,
        reason: 'persisted unit loaded',
      );

      final pending = c.connect(saved);
      await _until(
        () =>
            c.connected &&
            c.infoForDevice(saved.id)?.serialNumber == 'sn-own-0001',
        reason: 'matching serial accepted',
      );
      expect(ble.disconnectCalls, 0);
      expect(c.errorMessage, isNull);
      await c.forceDisconnect();
      await pending;
    },
  );

  test(
    'an empty reported serial never triggers the mismatch disconnect',
    () async {
      final ble = _BindingFakeBle()..infoSerialNumber = '';
      final saved = _device(
        id: 'own-device',
        macAddress: '11:22:33:44:55:66',
        bound: true,
      );
      final c = RecorderController(
        ble: ble,
        persistedDeviceLoader: () async => (
          bound: true,
          device: saved,
          info: DeviceInfoModel(
            serialNumber: 'sn-own-0001',
            firmwareVersion: '01.23',
            battery: 50,
          ),
        ),
      );
      addTearDown(c.dispose);
      await _until(
        () => c.bound && c.lastKnownDevice?.id == saved.id,
        reason: 'persisted unit loaded',
      );

      final pending = c.connect(saved);
      await _until(
        () =>
            c.connected && c.info != null && c.infoForDevice(saved.id) != null,
        reason: 'empty-serial info accepted',
      );
      expect(ble.disconnectCalls, 0);
      expect(c.errorMessage, isNull);
      await c.forceDisconnect();
      await pending;
    },
  );

  // ── Wave 2 regressions (Items 9 & 10) ────────────────────────────────

  test(
    'Item 9a: unbound recorder advertising isBoundAdvertised=true is NOT silently re-marked bound or auto-reconnected',
    () async {
      final ble = _BindingFakeBle();
      final unboundUnit = _device(
        id: 'previously-bound',
        macAddress: '11:22:33:44:55:66',
        bound: true,
      );
      final c = RecorderController(
        ble: ble,
        persistedDeviceLoader: () async =>
            (bound: false, device: unboundUnit, info: null),
      );
      addTearDown(c.dispose);
      await _until(
        () => !c.bound && c.lastKnownDevice?.id == unboundUnit.id,
        reason: 'unbound lastKnownDevice loaded',
      );

      final updatedAd = _device(
        id: 'previously-bound',
        macAddress: '11:22:33:44:55:66',
        bound: true,
      );
      ble.emitScan([updatedAd]);
      await _pumpEventQueue();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(
        c.bound,
        isFalse,
        reason: 'isBoundAdvertised on scan ad must never flip local bound=true',
      );
      expect(
        ble.connectCalls,
        0,
        reason: 'unbound recorder must never auto-reconnect on scan',
      );
    },
  );

  test(
    'Item 9b: DeviceStore.save/load never ORs bound into isBoundAdvertised',
    () async {
      final dev = _device(
        id: 'dev-not-advertised-bound',
        macAddress: '22:33:44:55:66:77',
        bound: false,
      );
      await DeviceStore.save(bound: true, device: dev);
      final loaded = await DeviceStore.load();
      expect(loaded.bound, isTrue);
      expect(loaded.device, isNotNull);
      expect(
        loaded.device!.isBoundAdvertised,
        isFalse,
        reason: 'DeviceStore must not OR local bound into isBoundAdvertised',
      );
    },
  );

  test(
    'Item 10a: reconnect with expectedSerial holds connecting + connected=false until fresh device_info verifies SN',
    () async {
      final deviceInfoGate = Completer<void>();
      final ble = _BindingFakeBle()
        ..infoSerialNumber = 'sn-own-0001'
        ..deviceInfoGate = deviceInfoGate;
      final saved = _device(
        id: 'own-device',
        macAddress: '11:22:33:44:55:66',
        bound: true,
      );
      final c = RecorderController(
        ble: ble,
        persistedDeviceLoader: () async => (
          bound: true,
          device: saved,
          info: DeviceInfoModel(
            serialNumber: 'sn-own-0001',
            firmwareVersion: '01.23',
            battery: 50,
          ),
        ),
      );
      addTearDown(c.dispose);
      await _until(
        () => c.bound && c.lastKnownDevice?.id == saved.id,
        reason: 'persisted unit loaded',
      );

      final connectFuture = c.connect(saved);
      await _until(
        () => ble.writes.any((f) => _frameEquals(f, DeviceCommands.getDeviceInfo())),
        reason: 'getDeviceInfo sent for SN verification',
      );
      await Future<void>.delayed(const Duration(milliseconds: 40));

      // Before device_info arrives: must stay connecting & connected==false,
      // must NOT run syncTime/ECDH/listFiles, and must NOT overwrite bound_device.json.
      expect(c.phase, AppPhase.connecting);
      expect(c.connected, isFalse);
      expect(
        ble.writes.any((f) => _frameEquals(f, DeviceCommands.syncTime())),
        isFalse,
        reason: 'must not send syncTime before SN verification completes',
      );
      expect(
        await deviceFile.exists(),
        isFalse,
        reason: 'must not persist bound_device.json before SN verification',
      );

      // Release matching device_info -> now connects cleanly!
      deviceInfoGate.complete();
      await connectFuture;
      expect(c.connected, isTrue);
      expect(c.errorMessage, isNull);
      expect(c.info?.serialNumber, 'sn-own-0001');
      await c.forceDisconnect();
    },
  );

  test(
    'Item 10b/e: SN mismatch returns from connect() with c.connected==false synchronously and forceDisconnect clears connected synchronously',
    () async {
      final ble = _BindingFakeBle()..infoSerialNumber = 'sn-wrong-9999';
      final saved = _device(
        id: 'own-device',
        macAddress: '11:22:33:44:55:66',
        bound: true,
      );
      final c = RecorderController(
        ble: ble,
        persistedDeviceLoader: () async => (
          bound: true,
          device: saved,
          info: DeviceInfoModel(
            serialNumber: 'sn-own-0001',
            firmwareVersion: '01.23',
            battery: 50,
          ),
        ),
      );
      addTearDown(c.dispose);
      await _until(() => c.bound && c.lastKnownDevice?.id == saved.id);

      // Immediately upon `await c.connect(saved)` returning, c.connected MUST
      // already be false (so scan sheet sees failure instead of closing).
      await c.connect(saved);
      expect(c.connected, isFalse);
      expect(c.errorMessage, M.deviceSerialMismatch.text(AppL10n.current));
      expect(ble.disconnectCalls, greaterThanOrEqualTo(1));

      // Item 10e: forceDisconnect clears connected synchronously even if
      // ble.disconnect() awaits asynchronously.
      final slowDisconnect = Completer<void>();
      ble.disconnectGate = slowDisconnect;
      c.connected = true;
      final fdFuture = c.forceDisconnect();
      expect(
        c.connected,
        isFalse,
        reason: 'forceDisconnect must set connected=false synchronously',
      );
      slowDisconnect.complete();
      await fdFuture;
    },
  );

  test(
    'Item 10c: reconnect SN verification timeout fails closed with connected=false',
    () async {
      final ble = _BindingFakeBle()..suppressDeviceInfo = true;
      final saved = _device(
        id: 'own-device',
        macAddress: '11:22:33:44:55:66',
        bound: true,
      );
      final c = RecorderController(
        ble: ble,
        reconnectSerialVerifyTimeout: const Duration(milliseconds: 120),
        persistedDeviceLoader: () async => (
          bound: true,
          device: saved,
          info: DeviceInfoModel(
            serialNumber: 'sn-own-0001',
            firmwareVersion: '01.23',
            battery: 50,
          ),
        ),
      );
      addTearDown(c.dispose);
      await _until(() => c.bound && c.lastKnownDevice?.id == saved.id);

      await c.connect(saved);
      expect(c.connected, isFalse);
      expect(ble.disconnectCalls, greaterThanOrEqualTo(1));
    },
  );

  test(
    'Item 10d: MAC-matched rotated macOS UUID preserves saved info SN and still rejects mismatched serial',
    () async {
      final ble = _BindingFakeBle()..infoSerialNumber = 'sn-imposter-7777';
      final saved = _device(
        id: 'old-macos-uuid',
        macAddress: '11:22:33:44:55:66',
        bound: true,
      );
      final rotated = _device(
        id: 'new-macos-uuid',
        macAddress: '11:22:33:44:55:66',
        bound: true,
      );
      final c = RecorderController(
        ble: ble,
        persistedDeviceLoader: () async => (
          bound: true,
          device: saved,
          info: DeviceInfoModel(
            serialNumber: 'sn-own-0001',
            firmwareVersion: '01.23',
            battery: 50,
          ),
        ),
      );
      addTearDown(c.dispose);
      await _until(() => c.bound && c.lastKnownDevice?.id == saved.id);

      // Scan delivers rotated UUID with same MAC; saved info must stay linked.
      await c.connect(rotated);
      expect(c.connected, isFalse);
      expect(c.errorMessage, M.deviceSerialMismatch.text(AppL10n.current));
      expect(c.lastKnownInfo?.serialNumber, 'sn-own-0001');
    },
  );
}

class _BindingFakeBle extends FakeBleServiceBase {
  _BindingFakeBle() : super(connectedFlag: false);

  final _scanResults = StreamController<List<ScannedDevice>>.broadcast();
  final List<List<int>> writes = [];
  final DeviceCrypto ecdhDevice = DeviceCrypto();

  String? infoSerialNumber = '';
  bool suppressDeviceInfo = false;
  Completer<void>? deviceInfoGate;
  Completer<void>? disconnectGate;
  int connectCalls = 0;
  int disconnectCalls = 0;
  String? connectedId;

  @override
  Stream<List<ScannedDevice>> get scanResults => _scanResults.stream;

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnecting => false;

  @override
  Future<bool> isD3200ConnectedToSystem(String remoteId) async => false;

  @override
  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {
    connectCalls++;
    connectedId = remoteId;
    connectedFlag = true;
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
    final gate = disconnectGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    connectedFlag = false;
  }

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('not connected');
    if (frame.length >= 7 &&
        (frame[5] & 0xFF) == 0x2E &&
        (frame[6] & 0xFF) == 0x01) {
      final devicePublic = ecdhDevice.ensureKeyPair();
      final appPublicKey = Uint8List.fromList(frame.sublist(9, 74));
      final shared = ecdhDevice.computeEcdhShared(appPublicKey);
      if (shared == null) throw StateError('bad ECDH key');
      final raw = Uint8List(106);
      raw.setRange(9, 74, devicePublic);
      raw.setRange(74, 106, shared);
      scheduleMicrotask(() {
        if (packetController.isClosed) return;
        packetController.add(
          DecodedPacket(
            raw: raw,
            statusByte: 1,
            cmdType: 0x2E,
            cmdId: 0x01,
            payload: Uint8List(0),
          ),
        );
      });
      return;
    }
    writes.add(List<int>.from(frame));
    if (_frameEquals(frame, DeviceCommands.getDeviceInfo())) {
      if (suppressDeviceInfo) return;
      unawaited(() async {
        final gate = deviceInfoGate;
        if (gate != null && !gate.isCompleted) {
          await gate.future;
        }
        await Future<void>.delayed(Duration.zero);
        if (packetController.isClosed || !connectedFlag) return;
        final raw = _deviceInfoRaw(
          serialNumber: infoSerialNumber ?? '',
          batteryRaw: 8,
        );
        packetController.add(
          DecodedPacket(
            raw: raw,
            statusByte: 1,
            cmdType: RxCmd.deviceInfoType,
            cmdId: RxCmd.deviceInfoId,
            payload: Uint8List(0),
          ),
        );
      }());
    }
  }

  void emitScan(List<ScannedDevice> devices) {
    _scanResults.add(devices);
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
    await _scanResults.close();
  }
}
