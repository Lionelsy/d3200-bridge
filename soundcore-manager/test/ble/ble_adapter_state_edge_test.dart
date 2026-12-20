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
// The platform is faked at the BleTransport seam: FakeBleTransport drives the
// real adapter/connection/system-device paths. No platform channel, radio or
// device is touched.

import 'dart:io';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/ble_types.dart';
import 'package:anker_recorder/ble/uuids.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_ble_transport.dart';
import '../support/timer_probe.dart';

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeBleTransport fake;

  Future<void> setAdapterState(BluetoothAdapterState state) async {
    fake.emitAdapterState(state);
    await _until(
      () => fake.adapterStateNow == state,
      reason: 'adapter state ${state.name} reaching the transport',
    );
  }

  setUp(() async {
    fake = FakeBleTransport(initialAdapterState: BluetoothAdapterState.on);
  });

  test('initial on only primes the edge detector; repeated on, off->on and '
      'double ensureBluetoothReady yield one true edge', () async {
    final service = BleService(transport: fake);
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

    // Force the duplicate through the transport stream: the fake normally
    // dedupes identical states, which would make this assertion vacuous.
    fake.emitAdapterState(BluetoothAdapterState.on, force: true);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(edges, isEmpty, reason: 'a repeated on is not a transition');

    fake.emitAdapterState(BluetoothAdapterState.off);
    fake.emitAdapterState(BluetoothAdapterState.on);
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
    await setAdapterState(BluetoothAdapterState.turningOn);
    final service = BleService(transport: fake);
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

    fake.emitAdapterState(BluetoothAdapterState.turningOff);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(
      completed,
      isFalse,
      reason: 'turningOff is a transient state and must not settle the wait',
    );

    fake.emitAdapterState(BluetoothAdapterState.on);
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
    final service = BleService(transport: fake);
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
    await setAdapterState(BluetoothAdapterState.unauthorized);
    final service = BleService(transport: fake);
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
    await setAdapterState(BluetoothAdapterState.unavailable);
    final service = BleService(transport: fake);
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
    await setAdapterState(BluetoothAdapterState.off);
    final service = BleService(transport: fake);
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
    final service = BleService(transport: fake);
    addTearDown(service.dispose);
    const connectedId = 'AA:BB:CC:DD:EE:A1';
    fake.emitConnection(connectedId, connected: true);
    await _until(
      () => fake.connectedRemoteIds.any((id) => id == connectedId),
      reason: 'the app connection state reaching the transport',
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
    final service = BleService(transport: fake);
    addTearDown(service.dispose);
    const systemId = 'AA:BB:CC:DD:EE:B2';
    fake.systemDevicesResult = <String>[systemId];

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
    final service = BleService(transport: fake);
    addTearDown(service.dispose);
    fake.systemDevicesError = StateError('synthetic system lookup failure');

    expect(
      await service.isD3200ConnectedToSystem('aa:bb:cc:dd:ee:d4'),
      isFalse,
    );
    expect(fake.systemDevicesCalls, 1);
  });

  test('a closed adapter-state stream falls back instead of throwing '
      'StateError and leaves no pending timer', () async {
    final probe = TimerProbe();
    addTearDown(probe.cancelAll);
    final service = BleService();
    addTearDown(() async {
      try {
        await service.dispose().timeout(const Duration(seconds: 3));
      } catch (_) {}
    });

    Object? error;
    try {
      await probe.run(() => service.ensureBluetoothReady());
    } catch (e) {
      error = e;
    }
    expect(
      error,
      isNot(isA<StateError>()),
      reason: 'stream completion is a snapshot, not an empty .first error',
    );
    await Future<void>.delayed(Duration.zero);
    expect(
      probe.hasActiveTimers,
      isFalse,
      reason: 'the adapter-state timeout timer is cancelled on stream close',
    );

    Object? scanError;
    try {
      await probe.run(
        () => service.startScan(timeout: const Duration(milliseconds: 50)),
      );
    } catch (e) {
      scanError = e;
    }
    expect(scanError, isNot(isA<StateError>()));
    await Future<void>.delayed(Duration.zero);
    expect(probe.hasActiveTimers, isFalse);
  });
}
