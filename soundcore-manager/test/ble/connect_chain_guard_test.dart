// The controller's connect chain and the ECDH handshake must not outlive the
// link they belong to.
//
// `connect()` performs a long chain of awaits after the GATT link is up
// (device info, clock sync, ECDH, inventory). A teardown or a drop during that
// chain used to be invisible to the continuations: they published
// `connected = true`, started the battery poll and requested the file list on a
// dead link, and the handshake unconditionally restored `phase = ready` after a
// drop had already switched the app to `scanning` — which disarmed the scan
// timeout and left `_canRetryBoundConnection` (it requires `idle`) false, so the
// device was never retried.
//
// A fake BLE service drives the real chain; no device, socket or port is used.
// The scan ladder runs on real timers, so the cases that need it use
// `testWidgets` and advance the fake clock.

import 'dart:async';
import 'dart:typed_data';

import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_ble_service_base.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  RecorderController controller(_FakeBle ble) {
    final c = RecorderController(
      ble: ble,
      loadPersistedState: false,
      deviceStartProbeTimeout: const Duration(milliseconds: 40),
    );
    addTearDown(c.dispose);
    return c;
  }

  test('a teardown during the connect chain never publishes connected',
      () async {
    final ble = _FakeBle();
    final gate = Completer<void>();
    ble.connectGate = gate;
    final c = controller(ble);

    final connecting = c.connect(_device());
    await _until(() => ble.connectCalls == 1, reason: 'the GATT connect starts');
    expect(c.phase, AppPhase.connecting);

    // The user tears the link down while the GATT connect is still in flight.
    await c.forceDisconnect();
    gate.complete();
    await connecting;
    await _pump();

    expect(c.connected, isFalse);
    expect(c.phase, AppPhase.idle);
    expect(
      c.errorMessage,
      isNull,
      reason: 'a teardown is not a connection failure to report',
    );

    final writesAtTeardown = ble.writes.length;
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(
      ble.writes.length,
      writesAtTeardown,
      reason: 'no probe, clock sync or inventory may run after the teardown',
    );
    expect(ble.countCmd(0x01, 0x01), 0, reason: 'no device-info probe');
    expect(ble.countCmd(0x01, 0xA6), 0, reason: 'no clock sync');
    expect(ble.countFileListRequests(), 0, reason: 'no inventory request');
  });

  test('a link that drops right after connect throws instead of publishing '
      'ready', () async {
    final ble = _FakeBle()..dropOnConnect = true;
    final c = controller(ble);

    await c.connect(_device());
    await _pump();

    expect(c.connected, isFalse);
    expect(c.phase, AppPhase.idle);
    expect(
      c.errorMessage,
      isNotNull,
      reason: 'the attempt must surface one actionable sentence',
    );
    expect(c.statusMessage, isNull);
    expect(
      ble.countCmd(0x01, 0x01),
      0,
      reason: 'a link that never held must not be probed',
    );
    expect(ble.countFileListRequests(), 0);
  });

  testWidgets('a drop during the handshake keeps the scan timeout armed', (
    tester,
  ) async {
    final ble = _FakeBle()..silentEncryptHandshake = true;
    final c = controller(ble);

    final connecting = c.connect(_device());
    // Walk the chain until the ECDH write is on the wire. The fake accepts it
    // and never answers, so the handshake is waiting on its own future.
    for (var i = 0; i < 60 && !ble.hasEncryptWrite; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(ble.hasEncryptWrite, isTrue, reason: 'the chain reached the ECDH');
    expect(c.connected, isTrue);
    final writesBeforeDrop = ble.writes.length;

    // The link drops mid-handshake. The drop path switches to a scan.
    ble.emitConnection(false);
    await tester.pump();
    await tester.pump();

    expect(
      c.phase,
      AppPhase.scanning,
      reason: 'the drop path starts a scan; the handshake must not overwrite it',
    );
    expect(ble.startScanCalls, 1);

    // The handshake future settles after the drop; it must publish nothing.
    await tester.pump();
    expect(
      c.phase,
      AppPhase.scanning,
      reason: 'a finished handshake on a dead link cannot restore ready',
    );
    expect(c.encryptReady, isFalse);
    expect(
      ble.writes.length,
      writesBeforeDrop,
      reason: 'the connect chain must stop at the drop, not poll or list files',
    );

    // The scan timeout is the only thing that re-arms the reconnect ladder.
    // A `ready` phase here would have skipped arming it entirely.
    await tester.pump(const Duration(seconds: 31));
    await tester.pump();

    expect(c.phase, AppPhase.idle);
    expect(
      c.statusMessage,
      contains('秒后自动重试'),
      reason: 'a timed-out scan on a bound device must arm the retry ladder',
    );

    await connecting;
  });

  test('a forced teardown during the handshake leaves no ready phase', () async {
    final ble = _FakeBle()..silentEncryptHandshake = true;
    final c = controller(ble);

    final connecting = c.connect(_device());
    await _until(() => ble.hasEncryptWrite, reason: 'the handshake is in flight');
    expect(c.connected, isTrue);

    final phases = <AppPhase>[];
    c.addListener(() => phases.add(c.phase));

    await c.forceDisconnect();
    await connecting;
    await _pump();

    expect(
      phases,
      isNot(contains(AppPhase.ready)),
      reason: 'the handshake must not republish ready after the teardown',
    );
    expect(c.phase, AppPhase.idle);
    expect(c.connected, isFalse);
    expect(c.encryptReady, isFalse);
    expect(c.statusMessage, isNull);
    expect(c.errorMessage, isNull);

    final writes = ble.writes.length;
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(
      ble.writes.length,
      writes,
      reason: 'the torn-down chain may not continue with any command',
    );
  });

  test('a successful handshake still restores ready on a live link', () async {
    final ble = _FakeBle()..ecdhDevice = DeviceCrypto();
    final c = controller(ble);

    await c.connect(_device());
    await _pump();

    expect(c.connected, isTrue);
    expect(ble.isConnected, isTrue);
    expect(c.encryptReady, isTrue);
    expect(
      c.phase,
      AppPhase.ready,
      reason: 'a live link with a completed handshake is ready',
    );
    // The guard must not abort a chain that is still current: every post-connect
    // step has to run.
    expect(ble.countCmd(0x01, 0x01), greaterThanOrEqualTo(1));
    expect(ble.countCmd(0x01, 0xA6), greaterThanOrEqualTo(1));
    expect(ble.countFileListRequests(), greaterThanOrEqualTo(1));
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
  _FakeBle() : super(connectedFlag: false);

  final _scanResults = StreamController<List<ScannedDevice>>.broadcast();

  final List<List<int>> writes = [];

  /// Holds `connect()` open so a test can tear the link down mid-attempt.
  Completer<void>? connectGate;

  /// Set by [disconnect]; a released [connect] then returns without a link,
  /// exactly like the real service's superseded attempt.
  bool teardownRequested = false;

  /// Emits a disconnect from inside `connect()` instead of establishing a link.
  bool dropOnConnect = false;

  /// Accepts the ECDH write but never answers it: the handshake waits on its
  /// own completer instead of the transport.
  bool silentEncryptHandshake = false;

  /// When set, `0x2E/01` is answered with this device's ECDH public key and
  /// shared secret (real secp256r1 math).
  DeviceCrypto? ecdhDevice;

  int connectCalls = 0;
  int disconnectCalls = 0;
  int startScanCalls = 0;
  int stopScanCalls = 0;
  int encryptWrites = 0;

  bool get hasEncryptWrite => encryptWrites > 0;

  @override
  Stream<List<ScannedDevice>> get scanResults => _scanResults.stream;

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
    final gate = connectGate;
    if (gate != null) await gate.future;
    if (teardownRequested) return;
    if (dropOnConnect) {
      emitConnection(false);
      return;
    }
    connectedFlag = true;
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
    teardownRequested = true;
    connectedFlag = false;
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
    final type = frame.length >= 7 ? frame[5] & 0xFF : -1;
    final id = frame.length >= 7 ? frame[6] & 0xFF : -1;
    if (type == 0x2E && id == 0x01) {
      encryptWrites++;
      if (silentEncryptHandshake) return;
      final device = ecdhDevice;
      if (device == null) throw StateError('no ECDH in tests');
      // The device side must own its keypair before it can agree on a secret.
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
    if (type == 0x01 && id == 0x01) {
      scheduleMicrotask(_emitDeviceInfo);
    }
  }

  int countCmd(int type, int id) => writes
      .where(
        (f) =>
            f.length >= 7 &&
            (f[5] & 0xFF) == type &&
            (f[6] & 0xFF) == id,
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
        cmdType: 0x01,
        cmdId: 0x01,
        payload: Uint8List(0),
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
