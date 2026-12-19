// Connection-guard boundaries around `connect()`, `disconnect()` and the
// bound-device scan fallback.
//
// The main connection suites cover the teardown and epoch guards in a normal
// connect chain. These cases pin the remaining user-visible guards:
//   * a second `connect()` while the first GATT attempt is still pending is a
//     single-flight no-op: it returns at once, shows the connecting copy,
//     notifies, opens no second GATT attempt and writes nothing, while the
//     original attempt still finishes its full post-connect chain;
//   * after a link drop during an App take, `disconnect()` is refused until a
//     fresh `device_info` frame proves the device is idle again; an unbound
//     controller does not auto-scan on the drop;
//   * when a bound link is found on the system but the direct adoption fails,
//     `startScan()` clears the failed-connect error and falls back to a normal
//     scan with the documented scanning copy.
//
// A local fake BLE service drives the real controller; no device, socket,
// platform channel or production port is involved.

import 'dart:async';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';
import '../support/notification_isolation.dart';

late AppTestRoot _root;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_connection_guard_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(installNotificationIsolation);

  tearDown(() async {
    clearNotificationIsolation();
    await AppSettingsStore.debugDrainPendingWrites();
  });

  test('a second connect while the first is in flight returns at once and '
      'leaves the original chain intact', () async {
    final ble = _FakeBle()..ecdhDevice = DeviceCrypto();
    final gate = Completer<void>();
    ble.connectGate = gate;
    final c = RecorderController(
      ble: ble,
      loadPersistedState: false,
      opusSampleProbe: (_) async => OpusSampleVerdict.ok,
      deviceStartProbeTimeout: const Duration(milliseconds: 40),
    );
    addTearDown(c.dispose);
    final device = _device();

    final first = c.connect(device);
    await _until(
      () => ble.connectCalls == 1,
      reason: 'the first GATT connect started',
    );
    expect(c.phase, AppPhase.connecting);
    expect(c.connected, isFalse);
    final writesBefore = ble.writes.length;

    var notifies = 0;
    void listener() => notifies++;
    c.addListener(listener);
    addTearDown(() => c.removeListener(listener));

    // The second tap must complete synchronously while the gate is still shut.
    await c.connect(device);

    expect(c.phase, AppPhase.connecting);
    expect(c.connected, isFalse);
    expect(notifies, greaterThanOrEqualTo(1));
    expect(c.statusMessage, '正在连接…');
    expect(
      ble.connectCalls,
      1,
      reason: 'the re-entrant call must not open a second GATT attempt',
    );
    expect(
      ble.writes.length,
      writesBefore,
      reason: 'no command may be written while the first attempt is pending',
    );
    expect(
      gate.isCompleted,
      isFalse,
      reason: 'the re-entrant call did not wait on or release the first gate',
    );

    // Let the original attempt finish: its full post-connect chain still runs.
    gate.complete();
    await first;
    await _pump();

    expect(c.connected, isTrue);
    expect(c.phase, AppPhase.ready);
    expect(c.encryptReady, isTrue);
    expect(
      ble.countCmd(0x01, 0x01),
      greaterThanOrEqualTo(1),
      reason: 'the original chain still requested device info',
    );
    expect(
      ble.countCmd(0x01, 0xA6),
      greaterThanOrEqualTo(1),
      reason: 'the original chain still synced the clock',
    );
    expect(
      ble.encryptWrites,
      greaterThanOrEqualTo(1),
      reason: 'the original chain still completed the ECDH handshake',
    );
    expect(
      ble.countFileListRequests(),
      greaterThanOrEqualTo(1),
      reason: 'the original chain still requested the inventory',
    );
  });

  test('disconnect is refused while a dropped take may still be open until a '
      'fresh idle device_info arrives', () async {
    final ble = _FakeBle(connectedFlag: true);
    final c = RecorderController(
      ble: ble,
      loadPersistedState: false,
      opusSampleProbe: (_) async => OpusSampleVerdict.ok,
      deviceStartProbeTimeout: const Duration(milliseconds: 40),
    );
    addTearDown(c.dispose);
    final device = _device();
    c
      ..activeDevice = device
      ..connected = true
      ..encryptReady = true
      ..autoRealtime = false;

    ble.deviceInfoRecording = false;
    expect(await c.startRecord(), isTrue);
    expect(c.recording, isTrue);
    expect(c.bound, isFalse, reason: 'the take was started on a manual link');

    // The link drops during the App take: the device-side boundary is unknown.
    ble.emitConnection(false);
    await _until(
      () => c.deviceTakeMayBeOpen,
      reason: 'the drop marks the take as possibly still open',
    );
    expect(c.connected, isFalse);
    expect(c.recording, isFalse);
    expect(
      ble.startScanCalls,
      0,
      reason: 'an unbound controller must not auto-scan after the drop',
    );

    // The link returns; no automatic device_info can prove the take is over.
    ble
      ..autoAnswerDeviceInfo = false
      ..emitConnection(true);
    await _until(() => c.connected, reason: 'the link came back up');
    expect(c.deviceTakeMayBeOpen, isTrue);

    await c.disconnect();
    expect(c.errorMessage, '设备可能仍在录音，请先结束录音再断开连接');
    expect(
      ble.disconnectCalls,
      0,
      reason: 'the guard must refuse before any GATT teardown',
    );
    expect(c.connected, isTrue);

    // A fresh frame carrying the recording byte clears the fail-closed latch.
    ble.emitDeviceInfo(false, rxSeq: 7);
    await _until(
      () => !c.deviceTakeMayBeOpen,
      reason: 'fresh idle device_info clears the may-be-open latch',
    );

    await c.disconnect();
    expect(ble.disconnectCalls, 1);
    expect(c.connected, isFalse);
    expect(c.phase, AppPhase.idle);
  });

  test('a stale bound link falls back to a scan and clears the failed '
      'direct-connect error', () async {
    final scanEntered = Completer<void>();
    final scanGate = Completer<void>();
    final ble = _FakeBle()
      ..d3200OnSystem = true
      ..failToEstablishLink = true
      ..scanEntered = scanEntered
      ..startScanGate = scanGate;
    final device = _device();
    final c = RecorderController(
      ble: ble,
      loadPersistedState: false,
      opusSampleProbe: (_) async => OpusSampleVerdict.ok,
      deviceStartProbeTimeout: const Duration(milliseconds: 40),
    )
      ..bound = true
      ..lastKnownDevice = device
      ..activeDevice = device;
    addTearDown(c.dispose);

    final seenErrors = <String?>[];
    c.addListener(() => seenErrors.add(c.errorMessage));

    final scanning = c.startScan();
    await _until(
      () => scanEntered.isCompleted,
      reason: 'the fallback scan starts',
    );

    expect(ble.d3200SystemChecks, 1);
    expect(ble.connectCalls, 1, reason: 'the bound link was tried directly');
    expect(
      seenErrors.where((error) => error != null),
      isNotEmpty,
      reason: 'the failed direct connect actually reported an error first',
    );
    expect(
      c.errorMessage,
      isNull,
      reason: 'the fallback must clear the failed direct-connect error',
    );
    expect(c.phase, AppPhase.scanning);
    expect(c.statusMessage, '正在检查蓝牙…');

    scanGate.complete();
    await scanning;

    expect(ble.startScanCalls, 1);
    expect(c.statusMessage, '正在扫描 soundcore Work（D3200）…');
    expect(c.errorMessage, isNull);
    expect(c.phase, AppPhase.scanning);
  });
}

ScannedDevice _device({String id = 'D3200-test'}) => ScannedDevice(
  id: id,
  name: 'soundcore Work',
  rssi: -40,
  productCode: 'D3200',
  isBoundAdvertised: true,
  isD3200: true,
);

Future<void> _pump() async {
  for (var i = 0; i < 4; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 8),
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

/// Fake transport that owns the controller-facing streams and records writes.
class _FakeBle extends FakeBleServiceBase {
  _FakeBle({super.connectedFlag});

  final _scanResults = StreamController<List<ScannedDevice>>.broadcast();
  final List<List<int>> writes = [];

  /// Held shut by the re-entrant connect case.
  Completer<void>? connectGate;

  /// When true, `connect()` returns without establishing a link.
  bool failToEstablishLink = false;

  /// Answer to `isD3200ConnectedToSystem`.
  bool d3200OnSystem = false;

  /// When true, a `0x01/0x01` write is answered with [deviceInfoRecording].
  bool autoAnswerDeviceInfo = true;
  bool deviceInfoRecording = false;

  /// Real secp256r1 math for the ECDH reply when set.
  DeviceCrypto? ecdhDevice;

  /// Completed as soon as `startScan` is called; the optional gate holds the
  /// call open so a test can inspect the controller mid-scan.
  Completer<void>? scanEntered;
  Completer<void>? startScanGate;

  int connectCalls = 0;
  int disconnectCalls = 0;
  int startScanCalls = 0;
  int stopScanCalls = 0;
  int encryptWrites = 0;
  int d3200SystemChecks = 0;

  @override
  Stream<List<ScannedDevice>> get scanResults => _scanResults.stream;

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnecting => false;

  @override
  Future<bool> isD3200ConnectedToSystem(String remoteId) async {
    d3200SystemChecks++;
    return d3200OnSystem;
  }

  @override
  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {
    connectCalls++;
    final gate = connectGate;
    if (gate != null) await gate.future;
    if (failToEstablishLink) return;
    connectedFlag = true;
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
    connectedFlag = false;
  }

  @override
  Future<void> startScan({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    startScanCalls++;
    final entered = scanEntered;
    if (entered != null && !entered.isCompleted) entered.complete();
    final gate = startScanGate;
    if (gate != null) await gate.future;
  }

  @override
  Future<void> stopScan() async {
    stopScanCalls++;
  }

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    final type = frame.length >= 7 ? frame[5] & 0xFF : -1;
    final id = frame.length >= 7 ? frame[6] & 0xFF : -1;
    if (type == 0x2E && id == 0x01) {
      encryptWrites++;
      final device = ecdhDevice;
      if (device == null) throw StateError('no ECDH in tests');
      final devicePublic = device.ensureKeyPair();
      final appPublicKey = Uint8List.fromList(frame.sublist(9, 74));
      final shared = device.computeEcdhShared(appPublicKey);
      if (shared == null) throw StateError('bad App ECDH public key');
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
    if (type == 0x01 && id == 0x01 && autoAnswerDeviceInfo) {
      scheduleMicrotask(() => emitDeviceInfo(deviceInfoRecording));
    }
  }

  int countCmd(int type, int id) => writes
      .where(
        (f) =>
            f.length >= 7 && (f[5] & 0xFF) == type && (f[6] & 0xFF) == id,
      )
      .length;

  /// Inventory requests: the plain and the end-time transport shapes.
  int countFileListRequests() => writes
      .where(
        (f) =>
            f.length >= 7 &&
            (f[6] & 0xFF) == 0x0E &&
            ((f[5] & 0xFF) == 0x1A || (f[5] & 0xFF) == 0x1B),
      )
      .length;

  void emitDeviceInfo(bool recording, {int? rxSeq}) {
    if (packetController.isClosed) return;
    final raw = Uint8List(66);
    raw[9] = 0; // connect status
    raw[10] = 8; // battery bucket
    raw[11] = 1; // charging
    raw[59] = recording ? 1 : 0;
    packetController.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: 0x01,
        cmdId: 0x01,
        payload: Uint8List(0),
        rxSeq: rxSeq,
      ),
    );
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
    await _scanResults.close();
  }
}
