// FakeBleTransport lifecycle and simulation contracts.
//
// The fake is a host test double for the production BLE port. These tests pin
// the behaviour that host tests rely on: disposal closes every stream and
// makes later emits/calls inert, notification delivery respects the notify
// epoch, adapter off stops scanning and drops buffered ads, MTU resets on
// connection changes and at the start of discovery, and
// `cancelWhenDisconnected` cancels immediately when the link is already down.

import 'dart:async';

import 'package:anker_recorder/ble/ble_types.dart';
import 'package:anker_recorder/ble/uuids.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_ble_transport.dart';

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
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('dispose closes streams, marks characteristics closed and blocks calls',
      () async {
    final fake = FakeBleTransport(initialAdapterState: BluetoothAdapterState.on);
    fake.services = <FakeBleGattService>[
      FakeBleGattService(AnkerUuids.d3200Service, <FakeBleGattCharacteristic>[
        FakeBleGattCharacteristic(
          AnkerUuids.readNotify,
          const CharacteristicProperties(notify: true),
        ),
        FakeBleGattCharacteristic(
          AnkerUuids.write,
          const CharacteristicProperties(write: true),
        ),
      ]),
    ];
    fake.discoverServicesMtu = 247;
    final peer = fake.peer('00112233445566778899aabbccddeeff');
    final discovered = await peer.discoverServices();
    final notify = discovered.single.characteristics.firstWhere(
      (c) => c.uuid == AnkerUuids.readNotify,
    ) as FakeBleGattCharacteristic;
    final write = discovered.single.characteristics.firstWhere(
      (c) => c.uuid == AnkerUuids.write,
    ) as FakeBleGattCharacteristic;
    await notify.setNotifyValue(true);
    await fake.startScan();
    expect(fake.isScanningNow, isTrue);
    expect(peer.mtuNow, 247);

    final adapterEvents = <BluetoothAdapterState>[];
    var adapterDone = false;
    final adapterSub = fake.adapterState.listen(
      adapterEvents.add,
      onDone: () => adapterDone = true,
    );
    await _until(() => adapterEvents.isNotEmpty);
    var scanDone = false;
    final scanSub = fake.onScanResults.listen(
      (_) {},
      onDone: () => scanDone = true,
    );
    var connectionDone = false;
    final connectionSub = peer.connectionState.listen(
      (_) {},
      onDone: () => connectionDone = true,
    );
    var valueDone = false;
    final valueSub = notify.onValueReceived.listen(
      (_) {},
      onDone: () => valueDone = true,
    );

    await fake.dispose();
    await _until(
      () => adapterDone && scanDone && connectionDone && valueDone,
      reason: 'all fake streams close on dispose',
    );
    expect(fake.isScanningNow, isFalse);
    expect(fake.disposed, isTrue);

    // Post-dispose emits are inert and do not reach earlier listeners.
    fake.emitAdapterState(BluetoothAdapterState.off);
    expect(fake.adapterStateNow, BluetoothAdapterState.on);
    fake.emitConnection(peer.remoteId, connected: true);
    expect(fake.connectedRemoteIds, isEmpty);
    notify.emitValue(<int>[1]);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(adapterEvents, <BluetoothAdapterState>[BluetoothAdapterState.on]);

    await expectLater(
      peer.connect(timeout: const Duration(seconds: 1)),
      throwsA(
        isA<PlatformException>().having((e) => e.code, 'code', 'connect'),
      ),
    );
    await expectLater(
      peer.discoverServices(),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'discoverServices'),
      ),
    );
    await expectLater(
      notify.setNotifyValue(true),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'setNotifyValue'),
      ),
    );
    await expectLater(
      write.write(<int>[1, 2]),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'writeCharacteristic'),
      ),
    );
    await peer.disconnect();
    expect(fake.disconnectCalls, 0);

    await expectLater(fake.adapterState, emitsDone);
    await expectLater(fake.onScanResults, emitsDone);
    await expectLater(peer.connectionState, emitsDone);
    await expectLater(notify.onValueReceived, emitsDone);
    await adapterSub.cancel();
    await scanSub.cancel();
    await connectionSub.cancel();
    await valueSub.cancel();
  });

  test('emitValue is gated by notifyEnabled and flushes enable-epoch buffers',
      () async {
    final fake = FakeBleTransport();
    final notify = FakeBleGattCharacteristic(
      AnkerUuids.readNotify,
      const CharacteristicProperties(notify: true),
    );
    final buffered = FakeBleGattCharacteristic(
      AnkerUuids.readNotify,
      const CharacteristicProperties(notify: true),
    );
    fake.services = <FakeBleGattService>[
      FakeBleGattService(AnkerUuids.d3200Service, <FakeBleGattCharacteristic>[
        notify,
        buffered,
      ]),
    ];
    final peer = fake.peer('AA:BB:CC:DD:EE:10');
    await peer.discoverServices();

    final values = <List<int>>[];
    final sub = notify.onValueReceived.listen(
      (value) => values.add(value.toList()),
    );
    notify.emitValue(<int>[1]);
    await Future<void>.delayed(Duration.zero);
    expect(values, isEmpty, reason: 'notifications are dropped while disabled');

    await notify.setNotifyValue(true);
    notify.emitValue(<int>[2]);
    await _until(() => values.length == 1);
    expect(values, <List<int>>[
      <int>[2],
    ]);
    await notify.setNotifyValue(false);
    notify.emitValue(<int>[3]);
    await Future<void>.delayed(Duration.zero);
    expect(values, <List<int>>[
      <int>[2],
    ]);

    // With no listener yet, values emitted during the enable epoch buffer
    // and flush in order when the first listener attaches.
    await buffered.setNotifyValue(true);
    buffered.emitValue(<int>[10]);
    buffered.emitValue(<int>[11]);
    final bufferedValues = <List<int>>[];
    final bufferedSub = buffered.onValueReceived.listen(
      (value) => bufferedValues.add(value.toList()),
    );
    await _until(() => bufferedValues.length == 2);
    expect(bufferedValues, <List<int>>[
      <int>[10],
      <int>[11],
    ]);
    await sub.cancel();
    await bufferedSub.cancel();
    await fake.dispose();
  });

  test('connection changes clear the notification gate', () async {
    final fake = FakeBleTransport();
    final notify = FakeBleGattCharacteristic(
      AnkerUuids.readNotify,
      const CharacteristicProperties(notify: true),
    );
    fake.services = <FakeBleGattService>[
      FakeBleGattService(AnkerUuids.d3200Service, <FakeBleGattCharacteristic>[
        notify,
      ]),
    ];
    final peer = fake.peer('AA:BB:CC:DD:EE:30');
    fake.emitConnection(peer.remoteId, connected: true);
    await peer.discoverServices();
    final values = <List<int>>[];
    final valueSub = notify.onValueReceived.listen(
      (value) => values.add(value.toList()),
    );
    await notify.setNotifyValue(true);
    notify.emitValue(<int>[1]);
    await _until(() => values.length == 1);

    fake.emitConnection(peer.remoteId, connected: false);
    notify.emitValue(<int>[2]);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(values, <List<int>>[
      <int>[1],
    ], reason: 'disconnect disables delivery for the old link');

    await valueSub.cancel();
    await fake.dispose();
  });

  test('emitAdapterState(off) stops scanning and clears buffered ads; forced '
      'duplicates still reach subscribers', () async {
    final fake = FakeBleTransport(initialAdapterState: BluetoothAdapterState.on);
    final adapters = <BluetoothAdapterState>[];
    final adapterSub = fake.adapterState.listen(adapters.add);
    await _until(() => adapters.isNotEmpty);
    expect(adapters, <BluetoothAdapterState>[BluetoothAdapterState.on]);

    await fake.startScan();
    final oldId = fake.currentScanId;
    expect(fake.isScanningNow, isTrue);
    // No scan subscriber yet: accepted results are buffered.
    fake.emitRawScanResult(scanId: oldId, remoteId: 'AA:BB:CC:DD:EE:20');
    fake.emitAdapterState(BluetoothAdapterState.off);
    await _until(() => adapters.length == 2);
    expect(fake.isScanningNow, isFalse);
    expect(fake.adapterStateNow, BluetoothAdapterState.off);
    expect(adapters, <BluetoothAdapterState>[
      BluetoothAdapterState.on,
      BluetoothAdapterState.off,
    ]);

    final scanEvents = <List<ScanResult>>[];
    final scanSub = fake.onScanResults.listen(scanEvents.add);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(scanEvents, isEmpty, reason: 'adapter off dropped buffered ads');
    fake.emitRawScanResult(scanId: oldId, remoteId: 'AA:BB:CC:DD:EE:21');
    await Future<void>.delayed(Duration.zero);
    expect(scanEvents, isEmpty, reason: 'results are dropped while off');

    fake.emitAdapterState(BluetoothAdapterState.on);
    await _until(() => adapters.length == 3);
    expect(adapters.last, BluetoothAdapterState.on);
    // Duplicate state is deduped by default; force pushes it through.
    fake.emitAdapterState(BluetoothAdapterState.on);
    await Future<void>.delayed(Duration.zero);
    expect(adapters, hasLength(3));
    fake.emitAdapterState(BluetoothAdapterState.on, force: true);
    await _until(() => adapters.length == 4);
    expect(adapters.last, BluetoothAdapterState.on);

    await fake.startScan();
    final newId = fake.currentScanId;
    expect(newId, isNot(oldId));
    fake.emitRawScanResult(scanId: newId, remoteId: 'AA:BB:CC:DD:EE:22');
    await _until(() => scanEvents.isNotEmpty);
    expect(scanEvents.single.single.remoteId, 'AA:BB:CC:DD:EE:22');
    await adapterSub.cancel();
    await scanSub.cancel();
    await fake.dispose();
  });

  test('connection changes reset MTU and cancelWhenDisconnected follows the '
      'current link state', () async {
    final fake = FakeBleTransport();
    final services = <FakeBleGattService>[
      FakeBleGattService(AnkerUuids.d3200Service, <FakeBleGattCharacteristic>[
        FakeBleGattCharacteristic(
          AnkerUuids.readNotify,
          const CharacteristicProperties(notify: true),
        ),
      ]),
    ];
    fake.discoverServicesMtu = 185;
    final observed = <int>[];
    fake.onDiscoverServices = (device) async {
      observed.add(device.mtuNow);
      return services;
    };
    final peer = fake.peer('00112233445566778899aabbccddeeff');
    expect(peer.mtuNow, 0);
    await peer.discoverServices();
    expect(observed, <int>[0]);
    expect(peer.mtuNow, 185);

    fake.emitConnection(peer.remoteId, connected: true);
    await Future<void>.delayed(Duration.zero);
    expect(peer.isConnected, isTrue);
    expect(peer.mtuNow, 0, reason: 'a connection change drops the old MTU');
    await peer.discoverServices();
    expect(peer.mtuNow, 185);

    final down = StreamController<void>.broadcast();
    final downSub = down.stream.listen((_) {});
    peer.cancelWhenDisconnected(downSub);
    expect(down.hasListener, isTrue, reason: 'registered while connected');
    fake.emitConnection(peer.remoteId, connected: false);
    await _until(
      () => !down.hasListener,
      reason: 'a connected registration cancels on disconnect',
    );
    expect(peer.mtuNow, 0);
    await down.close();

    final already = StreamController<void>.broadcast();
    final alreadySub = already.stream.listen((_) {});
    peer.cancelWhenDisconnected(alreadySub);
    await _until(
      () => !already.hasListener,
      reason: 'an already-disconnected peer cancels at registration',
    );
    await already.close();
    await fake.dispose();
  });

  test('duplicate connected pushes keep MTU and buffered values; '
      'keepScanningAfterStop blocks stale results', () async {
    final fake = FakeBleTransport()..keepScanningAfterStop = true;
    fake.services = <FakeBleGattService>[
      FakeBleGattService(AnkerUuids.d3200Service, <FakeBleGattCharacteristic>[
        FakeBleGattCharacteristic(
          AnkerUuids.readNotify,
          const CharacteristicProperties(notify: true),
        ),
      ]),
    ];
    fake.discoverServicesMtu = 185;
    final peer = fake.peer('00112233445566778899aabbccddeeff');
    final states = <BluetoothConnectionState>[];
    final stateSub = peer.connectionState.listen(states.add);
    await _until(() => states.isNotEmpty);
    fake.emitConnection(peer.remoteId, connected: true);
    await _until(() => states.length >= 2);

    final discovered = await peer.discoverServices();
    expect(peer.mtuNow, 185);
    final notify =
        discovered.single.characteristics.single as FakeBleGattCharacteristic;
    await notify.setNotifyValue(true);
    notify.emitValue(<int>[0xAA]);
    expect(notify.bufferedValueCount, 1);

    fake.emitConnection(peer.remoteId, connected: true);
    await Future<void>.delayed(Duration.zero);
    expect(peer.mtuNow, 185, reason: 'duplicate connected keeps the MTU');
    expect(
      notify.bufferedValueCount,
      1,
      reason: 'duplicate connected keeps buffered enable-epoch values',
    );
    expect(states, <BluetoothConnectionState>[
      BluetoothConnectionState.disconnected,
      BluetoothConnectionState.connected,
    ]);
    final values = <List<int>>[];
    final valueSub = notify.onValueReceived.listen(
      (value) => values.add(value.toList()),
    );
    await _until(() => values.length == 1);
    expect(values, <List<int>>[
      <int>[0xAA],
    ]);

    await fake.startScan();
    final oldId = fake.currentScanId;
    fake.emitRawScanResult(scanId: oldId, remoteId: 'AA:BB:CC:DD:EE:31');
    await fake.stopScan();
    expect(
      fake.isScanningNow,
      isTrue,
      reason: 'the fake platform still reports scanning after stopScan',
    );
    final scanEvents = <List<ScanResult>>[];
    final scanSub = fake.onScanResults.listen(scanEvents.add);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(
      scanEvents,
      isEmpty,
      reason: 'buffered old-round results are cleared by stopScan',
    );
    fake.emitRawScanResult(scanId: oldId, remoteId: 'AA:BB:CC:DD:EE:32');
    await Future<void>.delayed(Duration.zero);
    expect(
      scanEvents,
      isEmpty,
      reason: 'scan results are blocked while the scan is stopped',
    );

    await valueSub.cancel();
    await stateSub.cancel();
    await scanSub.cancel();
    await fake.dispose();
  });
}
