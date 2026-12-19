// Bluetooth adapter recovery.
//
// When the adapter is turned off and back on, the peripheral's link is gone and
// nothing in the app would retry: the scan ladder is only re-armed by a failed
// scan or a dropped connection, and neither happens while the radio is off.
// The controller therefore listens to a narrow `adapterOn` edge stream and, on
// a genuine off → on transition, restarts the bound-device scan at the ladder's
// first step.
//
// The edge must never override the user: an explicit disconnect, an in-flight
// connection, a Wi-Fi export and an already connected link all veto the
// recovery, and the first observed adapter state only primes the detector (an
// app start with Bluetooth already on is not a recovery).
//
// Timers are real inside the controller, so the ladder cases use
// `testWidgets` and advance the fake clock.

import 'dart:async';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  RecorderController boundController(_FakeBle ble) {
    final saved = _device();
    final c = RecorderController(ble: ble, loadPersistedState: false);
    c
      ..bound = true
      ..lastKnownDevice = saved
      ..activeDevice = saved;
    _disposeAfterSettling(c);
    return c;
  }

  testWidgets('an adapter recovery restarts the bound scan ladder', (
    tester,
  ) async {
    final ble = _FakeBle();
    final c = boundController(ble);
    expect(c.phase, AppPhase.idle);

    ble.emitAdapterOn(true);
    await tester.pump();
    await tester.pump();

    expect(ble.startScanCalls, 1);
    expect(c.phase, AppPhase.scanning);
  });

  testWidgets('an explicit disconnect vetoes adapter recovery', (tester) async {
    final ble = _FakeBle();
    final c = boundController(ble);

    await c.forceDisconnect();
    await tester.pump();
    expect(c.explicitDisconnectForTesting, isTrue);
    final scans = ble.startScanCalls;

    ble.emitAdapterOn(true);
    await tester.pump();
    await tester.pump();

    expect(
      ble.startScanCalls,
      scans,
      reason: 'the user disconnected on purpose; the radio cannot undo it',
    );
    expect(c.phase, AppPhase.idle);
  });

  testWidgets('a connected link ignores adapter recovery', (tester) async {
    final ble = _FakeBle()..ready = true;
    final c = boundController(ble)..connected = true;

    ble.emitAdapterOn(true);
    await tester.pump();
    await tester.pump();

    expect(ble.startScanCalls, 0);
    expect(c.connected, isTrue, reason: 'the live link stays untouched');
  });

  testWidgets('a scan or connect in flight ignores adapter recovery', (
    tester,
  ) async {
    final ble = _FakeBle();
    final c = boundController(ble)..phase = AppPhase.scanning;

    ble.emitAdapterOn(true);
    await tester.pump();
    await tester.pump();
    expect(ble.startScanCalls, 0, reason: 'a scan already owns the radio');

    c.phase = AppPhase.connecting;
    ble.emitAdapterOn(true);
    await tester.pump();
    await tester.pump();
    expect(ble.startScanCalls, 0, reason: 'a connect already owns the link');
  });

  testWidgets('a Wi-Fi export session ignores adapter recovery', (
    tester,
  ) async {
    final ble = _FakeBle();
    final c = boundController(ble);

    c.exportProgress = ExportProgress(phase: ExportPhase.transferring);
    ble.emitAdapterOn(true);
    await tester.pump();
    await tester.pump();
    expect(ble.startScanCalls, 0, reason: 'a transfer owns the device');

    c.exportProgress = ExportProgress();
    ble.emitAdapterOn(true);
    await tester.pump();
    await tester.pump();
    expect(ble.startScanCalls, 1, reason: 'the veto ends with the export');
  });

  testWidgets('recovery resets the ladder to its first step', (tester) async {
    final ble = _FakeBle();
    final c = boundController(ble);

    // Walk the ladder to its second step (5 s).
    await c.startScan();
    await tester.pump();
    await _expireScan(tester);
    expect(_retryDelaySeconds(c), 2);
    await _waitOutRetry(tester, 2);
    expect(c.phase, AppPhase.scanning);
    await _expireScan(tester);
    expect(_retryDelaySeconds(c), 5);

    final scans = ble.startScanCalls;
    ble.emitAdapterOn(true);
    await tester.pump();
    await tester.pump();

    expect(ble.startScanCalls, scans + 1, reason: 'the recovery scans at once');
    await _expireScan(tester);
    expect(
      _retryDelaySeconds(c),
      2,
      reason: 'a radio recovery is a fresh start, not a later rung',
    );
  });

  testWidgets('an adapter off edge does nothing', (tester) async {
    final ble = _FakeBle();
    boundController(ble);

    ble.emitAdapterOn(false);
    await tester.pump();
    await tester.pump();

    expect(ble.startScanCalls, 0);
  });

  testWidgets('an unbound app ignores adapter recovery', (tester) async {
    final ble = _FakeBle();
    final c = RecorderController(ble: ble, loadPersistedState: false);
    _disposeAfterSettling(c);

    ble.emitAdapterOn(true);
    await tester.pump();
    await tester.pump();

    expect(ble.startScanCalls, 0, reason: 'no saved device to reconnect');
  });
}

Future<void> _expireScan(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 30));
  await tester.pump();
}

Future<void> _waitOutRetry(WidgetTester tester, int seconds) async {
  await tester.pump(Duration(seconds: seconds));
  await tester.pump();
}

int _retryDelaySeconds(RecorderController c) {
  final match = RegExp(r'(\d+) 秒后自动重试').firstMatch(c.statusMessage ?? '');
  expect(match, isNotNull, reason: 'not waiting for a retry: ${c.statusMessage}');
  return int.parse(match!.group(1)!);
}

ScannedDevice _device({String id = 'D3200-test'}) => ScannedDevice(
  id: id,
  name: 'soundcore Work',
  rssi: -40,
  productCode: 'D3200',
  isBoundAdvertised: true,
  isD3200: true,
);

void _disposeAfterSettling(RecorderController controller) {
  addTearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    controller.dispose();
    await Future<void>.delayed(Duration.zero);
  });
}

/// Fake transport exposing the adapter edge as a local broadcast stream.
class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _scanResults = StreamController<List<ScannedDevice>>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  final _logs = StreamController<String>.broadcast();
  final _adapterOn = StreamController<bool>.broadcast();

  bool ready = false;
  int startScanCalls = 0;
  int stopScanCalls = 0;
  int connectCalls = 0;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => _scanResults.stream;

  @override
  Stream<bool> get connectionState => _connection.stream;

  @override
  Stream<String> get logs => _logs.stream;

  @override
  Stream<bool> get adapterOn => _adapterOn.stream;

  @override
  bool get isConnected => ready;

  @override
  bool get isConnecting => false;

  @override
  int get adsSeen => 0;

  @override
  int get rxSeq => 0;

  @override
  Future<bool> isD3200ConnectedToSystem(String remoteId) async => false;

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
  Future<void> connect(String remoteId, {String? serviceUuidHint}) async {
    connectCalls++;
    ready = true;
    _connection.add(true);
  }

  @override
  Future<void> writeCommand(List<int> frame) async {}

  void emitAdapterOn(bool on) {
    if (!_adapterOn.isClosed) _adapterOn.add(on);
  }

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _scanResults.close();
    await _connection.close();
    await _logs.close();
    await _adapterOn.close();
  }
}
