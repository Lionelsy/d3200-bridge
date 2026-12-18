// Bluetooth adapter state edges for BleService discovery and readiness.
//
// The adapter edge stream must prime on the first observed state (starting the
// app with Bluetooth already on is not a recovery), must only publish a
// genuine `on` transition, and must install a single watch even when
// `ensureBluetoothReady` runs repeatedly. Transient `turningOn`/`turningOff`
// states must not settle the readiness wait. Each hard-unavailable state must
// fail closed with actionable text. `isD3200ConnectedToSystem` must normalize
// remote ids case-insensitively, query system devices with the D3200 service
// filter, and treat lookup failures as "not connected".
//
// The platform is faked once at the `FlutterBluePlusPlatform` seam so the real
// `FlutterBluePlus.adapterState` / `connectedDevices` / `systemDevices`
// behavior drives the tests. No platform channel, radio or device is touched.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/uuids.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';

/// Polls [predicate] until it holds; fails the test instead of hanging.
Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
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

final class _FakeAdapterPlatform extends FlutterBluePlusPlatform {
  final StreamController<BmBluetoothAdapterState> adapterStates =
      StreamController<BmBluetoothAdapterState>.broadcast();
  final StreamController<BmConnectionStateResponse> connectionStates =
      StreamController<BmConnectionStateResponse>.broadcast();

  BmAdapterStateEnum currentState = BmAdapterStateEnum.on;
  bool supported = true;
  int isSupportedCalls = 0;

  List<BmBluetoothDevice> systemDevices = const <BmBluetoothDevice>[];
  Object? systemDevicesError;
  int systemDevicesCalls = 0;
  List<Guid>? lastSystemWithServices;

  final Set<String> _connectedIds = <String>{};

  void resetForTest() {
    supported = true;
    isSupportedCalls = 0;
    systemDevices = const <BmBluetoothDevice>[];
    systemDevicesError = null;
    systemDevicesCalls = 0;
    lastSystemWithServices = null;
  }

  void emitAdapterState(BmAdapterStateEnum state) {
    currentState = state;
    adapterStates.add(BmBluetoothAdapterState(adapterState: state));
  }

  void emitConnected(String id) {
    _connectedIds.add(id);
    connectionStates.add(
      BmConnectionStateResponse(
        remoteId: DeviceIdentifier(id),
        connectionState: BmConnectionStateEnum.connected,
        disconnectReasonCode: 0,
        disconnectReasonString: null,
      ),
    );
  }

  Future<void> disconnectTracked() async {
    final ids = _connectedIds.toList();
    _connectedIds.clear();
    for (final id in ids) {
      connectionStates.add(
        BmConnectionStateResponse(
          remoteId: DeviceIdentifier(id),
          connectionState: BmConnectionStateEnum.disconnected,
          disconnectReasonCode: 0,
          disconnectReasonString: 'test cleanup',
        ),
      );
    }
    if (ids.isNotEmpty) {
      await _until(
        () => FlutterBluePlus.connectedDevices.every(
          (device) => !ids.contains(device.remoteId.str),
        ),
        reason: 'tracked test connections cleared',
      );
    }
  }

  @override
  Stream<BmBluetoothAdapterState> get onAdapterStateChanged =>
      adapterStates.stream;

  @override
  Stream<BmConnectionStateResponse> get onConnectionStateChanged =>
      connectionStates.stream;

  @override
  Future<BmBluetoothAdapterState> getAdapterState(
    BmBluetoothAdapterStateRequest request,
  ) async {
    return BmBluetoothAdapterState(adapterState: currentState);
  }

  @override
  Future<bool> isSupported(BmIsSupportedRequest request) async {
    isSupportedCalls++;
    return supported;
  }

  @override
  Future<BmDevicesList> getSystemDevices(
    BmSystemDevicesRequest request,
  ) async {
    systemDevicesCalls++;
    lastSystemWithServices = request.withServices;
    final error = systemDevicesError;
    if (error != null) throw error;
    return BmDevicesList(devices: systemDevices);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeAdapterPlatform fake;

  setUpAll(() async {
    fake = _FakeAdapterPlatform();
    FlutterBluePlusPlatform.instance = fake;
    // Trigger the one-time FlutterBluePlus initialization so its global
    // adapter/connection listeners attach to this single fake and stay
    // attached for every test in the file.
    await FlutterBluePlus.isSupported.timeout(const Duration(seconds: 2));
  });

  Future<void> setAdapterState(BmAdapterStateEnum state) async {
    fake.emitAdapterState(state);
    await _until(
      () => FlutterBluePlus.adapterStateNow.name == state.name,
      reason: 'adapter state ${state.name} reaching FlutterBluePlus',
    );
  }

  setUp(() async {
    await fake.disconnectTracked();
    fake.resetForTest();
    await setAdapterState(BmAdapterStateEnum.on);
  });

  tearDown(() async {
    await fake.disconnectTracked();
  });

  test('initial on only primes the edge detector; repeated on, off->on and '
      'double ensureBluetoothReady yield one true edge', () async {
    final service = BleService();
    addTearDown(service.dispose);
    final edges = <bool>[];
    final sub = service.adapterOn.listen(edges.add);
    addTearDown(sub.cancel);

    await service.ensureBluetoothReady().timeout(const Duration(seconds: 2));
    await service.ensureBluetoothReady().timeout(const Duration(seconds: 2));
    await Future<void>.delayed(Duration.zero);
    expect(
      edges,
      isEmpty,
      reason: 'an app start with Bluetooth already on is not a recovery',
    );

    fake.emitAdapterState(BmAdapterStateEnum.on);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(edges, isEmpty, reason: 'a repeated on is not a transition');

    fake.emitAdapterState(BmAdapterStateEnum.off);
    fake.emitAdapterState(BmAdapterStateEnum.on);
    await _until(
      () => edges.any((on) => on),
      reason: 'the genuine off->on true edge',
    );
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(
      edges.where((on) => on).toList(),
      <bool>[true],
      reason: 'two ensureBluetoothReady calls must not install two watches',
    );
    expect(service.isConnecting, isFalse);
  });

  test('turningOn and turningOff are filtered until on settles the readiness '
      'wait', () async {
    await setAdapterState(BmAdapterStateEnum.turningOn);
    final service = BleService();
    addTearDown(service.dispose);
    final edges = <bool>[];
    final sub = service.adapterOn.listen(edges.add);
    addTearDown(sub.cancel);

    var completed = false;
    final ready = service.ensureBluetoothReady().then((_) {
      completed = true;
    });
    await _until(
      () => fake.isSupportedCalls == 1,
      reason: 'the readiness check reaching the platform support probe',
    );
    await Future<void>.delayed(Duration.zero);
    expect(
      completed,
      isFalse,
      reason: 'an initially turningOn adapter is not settled yet',
    );

    fake.emitAdapterState(BmAdapterStateEnum.turningOff);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(
      completed,
      isFalse,
      reason: 'turningOff is a transient state and must not settle the wait',
    );

    fake.emitAdapterState(BmAdapterStateEnum.on);
    await ready.timeout(const Duration(seconds: 2));
    expect(completed, isTrue);
    await _until(
      () => edges.isNotEmpty,
      reason: 'settling on is published as a true edge',
    );
    expect(edges, <bool>[true]);
  });

  test('isSupported=false throws the actionable unsupported error', () async {
    fake.supported = false;
    final service = BleService();
    addTearDown(service.dispose);

    await expectLater(
      service.ensureBluetoothReady(),
      throwsA(
        isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('不支持蓝牙低功耗'),
        ),
      ),
    );
    expect(fake.isSupportedCalls, 1);
  });

  test('unauthorized adapter throws the permission error', () async {
    await setAdapterState(BmAdapterStateEnum.unauthorized);
    final service = BleService();
    addTearDown(service.dispose);

    final expected = Platform.isMacOS
        ? contains('D3200 Bridge 未获得蓝牙权限')
        : contains('蓝牙权限');
    await expectLater(
      service.ensureBluetoothReady(),
      throwsA(
        isA<Exception>().having((e) => e.toString(), 'message', expected),
      ),
    );
  });

  test('unavailable adapter throws the unavailable error', () async {
    await setAdapterState(BmAdapterStateEnum.unavailable);
    final service = BleService();
    addTearDown(service.dispose);

    await expectLater(
      service.ensureBluetoothReady(),
      throwsA(
        isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('此设备上蓝牙不可用'),
        ),
      ),
    );
  });

  test('off adapter throws the turn-on guidance error', () async {
    // On Android the off branch first asks the system to turn Bluetooth on;
    // this host suite exercises the immediate fail-closed guidance path.
    if (Platform.isAndroid) return;
    await setAdapterState(BmAdapterStateEnum.off);
    final service = BleService();
    addTearDown(service.dispose);

    await expectLater(
      service.ensureBluetoothReady(),
      throwsA(
        isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('蓝牙似乎已关闭'),
        ),
      ),
    );
  });

  test('isD3200ConnectedToSystem matches app connections case-insensitively '
      'without querying system devices', () async {
    if (!Platform.isIOS && !Platform.isMacOS) return;
    final service = BleService();
    addTearDown(service.dispose);
    const connectedId = 'AA:BB:CC:DD:EE:A1';
    fake.emitConnected(connectedId);
    await _until(
      () => FlutterBluePlus.connectedDevices.any(
        (device) => device.remoteId.str == connectedId,
      ),
      reason: 'the app connection state reaching FlutterBluePlus',
    );

    expect(
      await service.isD3200ConnectedToSystem('aa:bb:cc:dd:ee:a1'),
      isTrue,
    );
    expect(
      fake.systemDevicesCalls,
      0,
      reason: 'an app-linked device returns before the system query',
    );
  });

  test('isD3200ConnectedToSystem matches system devices and filters by the '
      'D3200 service', () async {
    if (!Platform.isIOS && !Platform.isMacOS) return;
    final service = BleService();
    addTearDown(service.dispose);
    const systemId = 'AA:BB:CC:DD:EE:B2';
    fake.systemDevices = <BmBluetoothDevice>[
      BmBluetoothDevice(
        remoteId: DeviceIdentifier(systemId),
        platformName: 'soundcore Work',
      ),
    ];

    expect(
      await service.isD3200ConnectedToSystem('aa:bb:cc:dd:ee:b2'),
      isTrue,
    );
    expect(fake.systemDevicesCalls, 1);
    expect(fake.lastSystemWithServices, hasLength(1));
    expect(
      fake.lastSystemWithServices!.single,
      AnkerUuids.d3200Service,
      reason: 'the system query asks only for D3200-service devices',
    );

    expect(
      await service.isD3200ConnectedToSystem('aa:bb:cc:dd:ee:c3'),
      isFalse,
    );
    expect(fake.systemDevicesCalls, 2);
  });

  test('isD3200ConnectedToSystem treats a system lookup failure as not '
      'connected', () async {
    if (!Platform.isIOS && !Platform.isMacOS) return;
    final service = BleService();
    addTearDown(service.dispose);
    fake.systemDevicesError = StateError('synthetic system lookup failure');

    expect(
      await service.isD3200ConnectedToSystem('aa:bb:cc:dd:ee:d4'),
      isFalse,
    );
    expect(fake.systemDevicesCalls, 1);
  });
}
