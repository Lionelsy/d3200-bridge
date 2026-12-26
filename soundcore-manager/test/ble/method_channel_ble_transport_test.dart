// MethodChannelBleTransport contract tests.
//
// The `soundcore/ble` method channel and `soundcore/ble/notifications`
// EventChannel are stubbed with TestDefaultBinaryMessengerBinding. These tests
// pin the wire protocol, lazy activation handshake, adapter-state snapshot
// ordering, scan_id filtering, connected-device tracking, notification fan-out
// order/buffering, error preservation and disposal semantics. No native code,
// radio or device is involved.

import 'dart:async';

import 'package:anker_recorder/ble/ble_types.dart';
import 'package:anker_recorder/ble/transport/method_channel_ble_transport.dart';
import 'package:anker_recorder/ble/uuids.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/timer_probe.dart';

const String _remoteId = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE';
const String _serviceUuid = '020cf5da-0000-1000-8000-00805f9b34fb';
const String _notifyUuid = '00008888-0000-1000-8000-00805f9b34fb';
const String _writeUuid = '00007777-0000-1000-8000-00805f9b34fb';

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

class _TestPlatform {
  _TestPlatform() {
    messenger.setMockMethodCallHandler(methodChannel, _handleMethod);
    messenger.setMockMethodCallHandler(
      notificationChannel,
      _handleNotificationMethod,
    );
  }

  static const MethodChannel methodChannel = MethodChannel(
    MethodChannelBleTransport.methodChannelName,
  );
  static const MethodChannel notificationChannel = MethodChannel(
    MethodChannelBleTransport.notificationChannelName,
  );

  final TestDefaultBinaryMessenger messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final List<MethodCall> methodCalls = <MethodCall>[];
  final List<MethodCall> notificationCalls = <MethodCall>[];
  final Map<String, Future<Object?> Function(MethodCall call)> handlers =
      <String, Future<Object?> Function(MethodCall call)>{};

  Future<Object?> _handleMethod(MethodCall call) async {
    methodCalls.add(call);
    final handler = handlers[call.method];
    if (handler != null) return handler(call);
    switch (call.method) {
      case 'subscribe':
      case 'unsubscribe':
      case 'startScan':
      case 'stopScan':
      case 'connect':
      case 'disconnect':
      case 'setNotifyValue':
      case 'writeCharacteristic':
        return true;
      case 'getAdapterState':
        return <String, Object?>{'state': 'on'};
      case 'getSystemDevices':
        return <String, Object?>{'devices': <Object?>[]};
      case 'discoverServices':
        final args = call.arguments as Map;
        return <String, Object?>{
          'remote_id': args['remote_id'],
          'mtu': 0,
          'services': <Object?>[],
        };
      default:
        return null;
    }
  }

  Future<Object?> _handleNotificationMethod(MethodCall call) async {
    notificationCalls.add(call);
    return null;
  }

  Future<void> pushMethod(String method, [Object? arguments]) async {
    final data = const StandardMethodCodec().encodeMethodCall(
      MethodCall(method, arguments),
    );
    await messenger.handlePlatformMessage(
      MethodChannelBleTransport.methodChannelName,
      data,
      null,
    );
  }

  Future<void> pushNotifications(List<Map<String, Object?>> entries) async {
    final data = const StandardMethodCodec().encodeSuccessEnvelope(entries);
    await messenger.handlePlatformMessage(
      MethodChannelBleTransport.notificationChannelName,
      data,
      null,
    );
  }

  void dispose() {
    messenger.setMockMethodCallHandler(methodChannel, null);
    messenger.setMockMethodCallHandler(notificationChannel, null);
  }
}

Map<String, Object?> _notificationEntry(
  String characteristicUuid,
  List<int> value, {
  String serviceUuid = _serviceUuid,
  String remoteId = _remoteId,
}) {
  return <String, Object?>{
    'remote_id': remoteId,
    'service_uuid': serviceUuid,
    'characteristic_uuid': characteristicUuid,
    'value': Uint8List.fromList(value),
  };
}

Map<String, Object?> _scanResultArgs({
  required int scanId,
  required String remoteId,
  String platformName = '',
  String advName = '',
  bool connectable = true,
  int rssi = -50,
  int? txPowerLevel,
  List<int>? manufacturerData,
  List<String> serviceUuids = const <String>[],
  Map<String, List<int>> serviceData = const <String, List<int>>{},
}) {
  final advertisement = <String, Object?>{
    'remote_id': remoteId,
    'connectable': connectable,
    'rssi': rssi,
    'service_uuids': serviceUuids,
    'service_data': serviceData.map(
      (key, value) => MapEntry(key, Uint8List.fromList(value)),
    ),
  };
  if (platformName.isNotEmpty) advertisement['platform_name'] = platformName;
  if (advName.isNotEmpty) advertisement['adv_name'] = advName;
  if (txPowerLevel != null) advertisement['tx_power_level'] = txPowerLevel;
  if (manufacturerData != null) {
    advertisement['manufacturer_data'] = Uint8List.fromList(manufacturerData);
  }
  return <String, Object?>{'scan_id': scanId, 'advertisement': advertisement};
}

Map<String, Object?> _discoverResponse() {
  return <String, Object?>{
    'remote_id': _remoteId,
    'mtu': 247,
    'services': <Object?>[
      <String, Object?>{
        'uuid': _serviceUuid,
        'primary': true,
        'characteristics': <Object?>[
          <String, Object?>{
            'uuid': _notifyUuid,
            'properties': <String, Object?>{
              'read': true,
              'write': false,
              'write_without_response': false,
              'notify': true,
              'indicate': false,
            },
          },
          <String, Object?>{
            'uuid': '00009999-0000-1000-8000-00805f9b34fb',
            'properties': <String, Object?>{
              'read': false,
              'write': false,
              'write_without_response': false,
              'notify': true,
              'indicate': false,
            },
          },
          <String, Object?>{
            'uuid': '0000aaaa-0000-1000-8000-00805f9b34fb',
            'properties': <String, Object?>{
              'read': false,
              'write': false,
              'write_without_response': false,
              'notify': true,
              'indicate': false,
            },
          },
          <String, Object?>{
            'uuid': '0000bbbb-0000-1000-8000-00805f9b34fb',
            'properties': <String, Object?>{
              'read': false,
              'write': false,
              'write_without_response': false,
              'notify': true,
              'indicate': false,
            },
          },
          <String, Object?>{
            'uuid': _writeUuid,
            'properties': <String, Object?>{
              'read': false,
              'write': true,
              'write_without_response': false,
              'notify': false,
              'indicate': false,
            },
          },
        ],
      },
    ],
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('construction and disposal before activation are inert', () async {
    final platform = _TestPlatform();
    final transport = MethodChannelBleTransport();
    expect(platform.methodCalls, isEmpty);
    expect(platform.notificationCalls, isEmpty);
    expect(transport.adapterStateNow, BluetoothAdapterState.unknown);
    expect(transport.isScanningNow, isFalse);
    expect(transport.connectedRemoteIds, isEmpty);

    await transport.dispose();
    await transport.dispose();
    expect(platform.methodCalls, isEmpty);
    expect(platform.notificationCalls, isEmpty);
    platform.dispose();
  });

  test('isSupported is local on macOS and touches no channel', () async {
    final platform = _TestPlatform();
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });
    expect(await transport.isSupported(), isTrue);
    expect(platform.methodCalls, isEmpty);
    expect(platform.notificationCalls, isEmpty);
  });

  test('first adapterState subscriber activates listeners, subscribe and '
      'getAdapterState, then receives current before changes', () async {
    final platform = _TestPlatform();
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });
    final events = <BluetoothAdapterState>[];
    final sub = transport.adapterState.listen(events.add);
    addTearDown(sub.cancel);

    await _until(() => events.isNotEmpty, reason: 'initial adapter snapshot');
    expect(events, <BluetoothAdapterState>[BluetoothAdapterState.on]);
    expect(
      platform.notificationCalls.map((call) => call.method).toList(),
      contains('listen'),
    );
    expect(
      platform.methodCalls
          .where(
            (call) =>
                call.method == 'subscribe' ||
                call.method == 'getAdapterState',
          )
          .map((call) => call.method)
          .toList(),
      <String>['subscribe', 'getAdapterState'],
    );
    expect(
      platform.methodCalls.where((call) => call.method == 'subscribe'),
      hasLength(1),
    );
    expect(
      platform.methodCalls.where((call) => call.method == 'getAdapterState'),
      hasLength(1),
    );
    expect(
      platform.methodCalls
          .firstWhere((call) => call.method == 'subscribe')
          .arguments,
      isNull,
    );
    expect(
      platform.methodCalls
          .firstWhere((call) => call.method == 'getAdapterState')
          .arguments,
      isNull,
    );
    expect(
      platform.notificationCalls
          .firstWhere((call) => call.method == 'listen')
          .arguments,
      isNull,
    );

    await platform.pushMethod('adapterStateChanged', <String, Object?>{
      'state': 'off',
    });
    await platform.pushMethod('adapterStateChanged', <String, Object?>{
      'state': 'on',
    });
    await _until(() => events.length >= 3);
    expect(events, <BluetoothAdapterState>[
      BluetoothAdapterState.on,
      BluetoothAdapterState.off,
      BluetoothAdapterState.on,
    ]);

    final secondEvents = <BluetoothAdapterState>[];
    final secondSub = transport.adapterState.listen(secondEvents.add);
    addTearDown(secondSub.cancel);
    await _until(() => secondEvents.isNotEmpty);
    expect(secondEvents, <BluetoothAdapterState>[BluetoothAdapterState.on]);

    await platform.pushMethod('adapterStateChanged', <String, Object?>{
      'state': 'turningOff',
    });
    await _until(() => secondEvents.length >= 2 && events.length >= 4);
    expect(secondEvents, <BluetoothAdapterState>[
      BluetoothAdapterState.on,
      BluetoothAdapterState.turningOff,
    ]);
    expect(events.last, BluetoothAdapterState.turningOff);
    expect(transport.adapterStateNow, BluetoothAdapterState.turningOff);
  });

  test('a stale adapter push arriving during activation cannot overwrite the '
      'getAdapterState snapshot and later pushes still arrive', () async {
    final platform = _TestPlatform();
    platform.handlers['getAdapterState'] = (call) async {
      // Arrives while getAdapterState is still in flight but was sampled
      // before the snapshot reply (for example the subscribe replay).
      await platform.pushMethod('adapterStateChanged', <String, Object?>{
        'state': 'off',
      });
      return <String, Object?>{'state': 'on'};
    };
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });
    final events = <BluetoothAdapterState>[];
    final sub = transport.adapterState.listen(events.add);
    addTearDown(sub.cancel);

    await _until(() => events.isNotEmpty, reason: 'snapshot without stale replay');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(events, <BluetoothAdapterState>[BluetoothAdapterState.on]);
    expect(transport.adapterStateNow, BluetoothAdapterState.on);

    await platform.pushMethod('adapterStateChanged', <String, Object?>{
      'state': 'off',
    });
    await _until(() => events.length >= 2);
    expect(events, <BluetoothAdapterState>[
      BluetoothAdapterState.on,
      BluetoothAdapterState.off,
    ]);
    expect(transport.adapterStateNow, BluetoothAdapterState.off);
  });

  test('subscribe replay captured before getAdapterState does not regress the '
      'snapshot', () async {
    final platform = _TestPlatform();
    platform.handlers['subscribe'] = (call) async {
      await platform.pushMethod('adapterStateChanged', <String, Object?>{
        'state': 'turningOn',
      });
      return true;
    };
    platform.handlers['getAdapterState'] =
        (call) async => <String, Object?>{'state': 'on'};
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });
    final events = <BluetoothAdapterState>[];
    final sub = transport.adapterState.listen(events.add);
    addTearDown(sub.cancel);

    await _until(() => events.isNotEmpty, reason: 'initial snapshot');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(events, <BluetoothAdapterState>[BluetoothAdapterState.on]);
    expect(transport.adapterStateNow, BluetoothAdapterState.on);
  });

  test('queued connection and scan pushes still apply in order after the '
      'snapshot', () async {
    final platform = _TestPlatform();
    platform.handlers['getAdapterState'] = (call) async {
      await platform.pushMethod('adapterStateChanged', <String, Object?>{
        'state': 'off',
      });
      await platform.pushMethod('connectionStateChanged', <String, Object?>{
        'remote_id': _remoteId,
        'state': 'connected',
      });
      await platform.pushMethod('scanStateChanged', <String, Object?>{
        'is_scanning': true,
        'scan_id': 11,
      });
      return <String, Object?>{'state': 'on'};
    };
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });
    final events = <BluetoothAdapterState>[];
    final scanEvents = <List<ScanResult>>[];
    final sub = transport.adapterState.listen(events.add);
    final scanSub = transport.onScanResults.listen(scanEvents.add);
    addTearDown(sub.cancel);
    addTearDown(scanSub.cancel);

    await _until(
      () =>
          events.isNotEmpty &&
          transport.connectedRemoteIds.contains(_remoteId) &&
          transport.isScanningNow,
      reason: 'queued non-adapter pushes applied after initialization',
    );
    expect(events, <BluetoothAdapterState>[BluetoothAdapterState.on]);
    expect(transport.connectedRemoteIds, <String>[_remoteId]);
    expect(transport.peer(_remoteId).isConnected, isTrue);

    await platform.pushMethod(
      'scanResult',
      _scanResultArgs(scanId: 11, remoteId: _remoteId),
    );
    await _until(() => scanEvents.isNotEmpty);
    expect(scanEvents.single.single.remoteId, _remoteId);
  });

  test('a queued push equal to the snapshot is not delivered twice', () async {
    final platform = _TestPlatform();
    platform.handlers['getAdapterState'] = (call) async {
      await platform.pushMethod('adapterStateChanged', <String, Object?>{
        'state': 'on',
      });
      return <String, Object?>{'state': 'on'};
    };
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });
    final events = <BluetoothAdapterState>[];
    final sub = transport.adapterState.listen(events.add);
    addTearDown(sub.cancel);

    await _until(() => events.isNotEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(events, <BluetoothAdapterState>[BluetoothAdapterState.on]);
  });

  test('subscribing to onScanResults alone activates the transport handshake',
      () async {
    final platform = _TestPlatform();
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });

    final events = <List<ScanResult>>[];
    final sub = transport.onScanResults.listen(events.add);
    addTearDown(sub.cancel);

    await _until(
      () =>
          platform.notificationCalls.any((call) => call.method == 'listen') &&
          platform.methodCalls.any((call) => call.method == 'subscribe') &&
          platform.methodCalls.any(
            (call) => call.method == 'getAdapterState',
          ) &&
          transport.adapterStateNow == BluetoothAdapterState.on,
      reason: 'onScanResults must trigger the lazy activation handshake',
    );

    await platform.pushMethod('scanStateChanged', <String, Object?>{
      'is_scanning': true,
      'scan_id': 5,
    });
    await platform.pushMethod(
      'scanResult',
      _scanResultArgs(scanId: 5, remoteId: _remoteId),
    );
    await _until(() => events.isNotEmpty);
    expect(events.single.single.remoteId, _remoteId);
  });

  test('scan results buffered without a subscriber are dropped across a stop '
      'and old scan ids are never replayed', () async {
    final platform = _TestPlatform();
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });
    final adapter = <BluetoothAdapterState>[];
    final adapterSub = transport.adapterState.listen(adapter.add);
    addTearDown(adapterSub.cancel);
    await _until(
      () =>
          adapter.isNotEmpty &&
          transport.adapterStateNow == BluetoothAdapterState.on &&
          platform.methodCalls.any(
            (call) => call.method == 'getAdapterState',
          ),
      reason: 'transport activation handshake',
    );

    await transport.startScan();
    await platform.pushMethod('scanStateChanged', <String, Object?>{
      'is_scanning': true,
      'scan_id': 21,
    });
    await _until(() => transport.isScanningNow);
    await platform.pushMethod(
      'scanResult',
      _scanResultArgs(scanId: 21, remoteId: 'AA:BB:CC:DD:EE:21'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));

    // stopScan clears the buffered old-round result before any subscriber.
    await transport.stopScan();
    expect(transport.isScanningNow, isFalse);

    final events = <List<ScanResult>>[];
    final scanSub = transport.onScanResults.listen(events.add);
    addTearDown(scanSub.cancel);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(
      events,
      isEmpty,
      reason: 'stale buffered scan events must never flush on subscribe',
    );

    await transport.startScan();
    await platform.pushMethod('scanStateChanged', <String, Object?>{
      'is_scanning': true,
      'scan_id': 22,
    });
    await _until(() => transport.isScanningNow);
    await platform.pushMethod(
      'scanResult',
      _scanResultArgs(scanId: 21, remoteId: 'AA:BB:CC:DD:EE:22'),
    );
    await platform.pushMethod(
      'scanResult',
      _scanResultArgs(scanId: 22, remoteId: 'AA:BB:CC:DD:EE:23'),
    );
    await _until(() => events.isNotEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(events, hasLength(1));
    expect(events.single.single.remoteId, 'AA:BB:CC:DD:EE:23');
  });

  test('each connect request observes its own terminal disconnect push',
      () async {
    final platform = _TestPlatform();
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });
    final peer = transport.peer(_remoteId);
    final states = <BluetoothConnectionState>[];
    final sub = peer.connectionState.listen(states.add);
    addTearDown(sub.cancel);
    await _until(() => states.isNotEmpty);

    await peer.connect(timeout: const Duration(seconds: 1));
    await platform.pushMethod('connectionStateChanged', <String, Object?>{
      'remote_id': _remoteId,
      'state': 'disconnected',
    });
    await _until(() => states.length >= 2);
    expect(states.last, BluetoothConnectionState.disconnected);

    // The cache already says disconnected, yet a fresh connect attempt must
    // still observe its own didFailToConnect-style terminal push.
    await peer.connect(timeout: const Duration(seconds: 1));
    await platform.pushMethod('connectionStateChanged', <String, Object?>{
      'remote_id': _remoteId,
      'state': 'disconnected',
    });
    await _until(() => states.length >= 3);
    expect(states, <BluetoothConnectionState>[
      BluetoothConnectionState.disconnected,
      BluetoothConnectionState.disconnected,
      BluetoothConnectionState.disconnected,
    ]);
  });

  test('startScan/stopScan/scanStateChanged drive isScanningNow and stale '
      'scan ids are dropped', () async {
    final platform = _TestPlatform();
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });
    final events = <List<ScanResult>>[];
    final sub = transport.onScanResults.listen(events.add);
    addTearDown(sub.cancel);

    expect(transport.isScanningNow, isFalse);
    await transport.startScan(timeout: const Duration(seconds: 3));
    expect(transport.isScanningNow, isTrue);
    final startCall = platform.methodCalls.firstWhere(
      (call) => call.method == 'startScan',
    );
    expect(startCall.arguments, <String, Object?>{
      'timeout_ms': 3000,
      'allow_duplicates': true,
    });

    await platform.pushMethod('scanStateChanged', <String, Object?>{
      'is_scanning': true,
      'scan_id': 7,
    });
    final rawManufacturer = <int>[
      0x12,
      0x34,
      0x56,
      0x78,
      0x9A,
      0xBC,
      0x01,
      0x00,
    ];
    await platform.pushMethod(
      'scanResult',
      _scanResultArgs(
        scanId: 7,
        remoteId: _remoteId,
        platformName: 'soundcore Work',
        advName: 'soundcore Work',
        rssi: -55,
        txPowerLevel: 3,
        manufacturerData: rawManufacturer,
        serviceUuids: <String>[_serviceUuid],
        serviceData: <String, List<int>>{
          _writeUuid: <int>[1, 2, 3],
        },
      ),
    );
    await _until(() => events.isNotEmpty);
    expect(events, hasLength(1));
    expect(events.single, hasLength(1));
    final result = events.single.single;
    expect(result.remoteId, _remoteId);
    expect(result.platformName, 'soundcore Work');
    expect(result.rssi, -55);
    expect(result.advertisementData.advName, 'soundcore Work');
    expect(result.advertisementData.connectable, isTrue);
    expect(result.advertisementData.txPowerLevel, 3);
    expect(result.advertisementData.serviceUuids, <Guid>[
      AnkerUuids.d3200Service,
    ]);
    expect(result.advertisementData.serviceData[AnkerUuids.write], <int>[
      1,
      2,
      3,
    ]);
    expect(result.advertisementData.msd, <List<int>>[rawManufacturer]);
    expect(transport.peer(_remoteId).platformName, 'soundcore Work');

    // Stale scan id while scanning: dropped.
    await platform.pushMethod(
      'scanResult',
      _scanResultArgs(scanId: 6, remoteId: 'AA:BB:CC:DD:EE:01'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(events, hasLength(1));

    // scanStateChanged(false) clears isScanningNow and later results are dropped.
    await platform.pushMethod('scanStateChanged', <String, Object?>{
      'is_scanning': false,
      'scan_id': 7,
    });
    expect(transport.isScanningNow, isFalse);
    await platform.pushMethod(
      'scanResult',
      _scanResultArgs(scanId: 7, remoteId: 'AA:BB:CC:DD:EE:02'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(events, hasLength(1));

    // A new round with timeout null, then an old-id advertisement followed by
    // a current-id advertisement.
    await transport.startScan(timeout: null);
    expect(transport.isScanningNow, isTrue);
    final secondStart = platform.methodCalls
        .where((call) => call.method == 'startScan')
        .last;
    expect(secondStart.arguments, <String, Object?>{
      'timeout_ms': null,
      'allow_duplicates': true,
    });
    await platform.pushMethod('scanStateChanged', <String, Object?>{
      'is_scanning': true,
      'scan_id': 8,
    });
    await platform.pushMethod(
      'scanResult',
      _scanResultArgs(scanId: 7, remoteId: 'AA:BB:CC:DD:EE:03'),
    );
    await platform.pushMethod(
      'scanResult',
      _scanResultArgs(scanId: 8, remoteId: 'AA:BB:CC:DD:EE:04'),
    );
    await _until(() => events.length >= 2);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(events, hasLength(2));
    expect(events.last.single.remoteId, 'AA:BB:CC:DD:EE:04');

    await transport.stopScan();
    expect(transport.isScanningNow, isFalse);
    expect(
      platform.methodCalls.where((call) => call.method == 'stopScan'),
      hasLength(1),
    );
    expect(
      platform.methodCalls
          .firstWhere((call) => call.method == 'stopScan')
          .arguments,
      isNull,
    );
    await platform.pushMethod(
      'scanResult',
      _scanResultArgs(scanId: 8, remoteId: 'AA:BB:CC:DD:EE:05'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(events, hasLength(2));
  });

  test('connectedRemoteIds, peer connectionState and cancelWhenDisconnected '
      'follow connectionStateChanged', () async {
    final platform = _TestPlatform();
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });

    final peer = transport.peer(_remoteId);
    expect(platform.methodCalls, isEmpty);
    expect(platform.notificationCalls, isEmpty);
    expect(peer.remoteId, _remoteId);
    expect(peer.isConnected, isFalse);

    final states = <BluetoothConnectionState>[];
    final sub = peer.connectionState.listen(states.add);
    addTearDown(sub.cancel);
    await _until(() => states.isNotEmpty);
    expect(states, <BluetoothConnectionState>[
      BluetoothConnectionState.disconnected,
    ]);
    await _until(
      () =>
          platform.methodCalls.any(
            (call) => call.method == 'getAdapterState',
          ) &&
          transport.adapterStateNow == BluetoothAdapterState.on,
      reason: 'the activation handshake adapter snapshot',
    );
    expect(transport.adapterStateNow, BluetoothAdapterState.on);

    final cancellable = StreamController<void>.broadcast();
    final cancellableSub = cancellable.stream.listen((_) {});
    // Already disconnected (never connected): there is no future disconnect
    // event, so registration cancels immediately.
    peer.cancelWhenDisconnected(cancellableSub);
    await _until(
      () => !cancellable.hasListener,
      reason: 'an already-disconnected peer cancels at registration',
    );
    await cancellable.close();

    await platform.pushMethod('connectionStateChanged', <String, Object?>{
      'remote_id': _remoteId,
      'state': 'connected',
    });
    await _until(() => states.length >= 2);
    expect(transport.connectedRemoteIds, <String>[_remoteId]);
    expect(peer.isConnected, isTrue);
    expect(states.last, BluetoothConnectionState.connected);

    final connectedCancel = StreamController<void>.broadcast();
    final connectedCancelSub = connectedCancel.stream.listen((_) {});
    peer.cancelWhenDisconnected(connectedCancelSub);
    expect(connectedCancel.hasListener, isTrue);

    final latePeer = transport.peer(_remoteId.toLowerCase());
    expect(latePeer.isConnected, isTrue);
    final lateStates = <BluetoothConnectionState>[];
    final lateSub = latePeer.connectionState.listen(lateStates.add);
    addTearDown(lateSub.cancel);
    await _until(() => lateStates.isNotEmpty);
    expect(lateStates, <BluetoothConnectionState>[
      BluetoothConnectionState.connected,
    ]);

    await platform.pushMethod('connectionStateChanged', <String, Object?>{
      'remote_id': _remoteId,
      'state': 'disconnected',
    });
    await _until(() => states.length >= 3);
    expect(transport.connectedRemoteIds, isEmpty);
    expect(peer.isConnected, isFalse);
    expect(states.last, BluetoothConnectionState.disconnected);
    await _until(() => !connectedCancel.hasListener);
    await connectedCancel.close();
  });

  test('a duplicate connected push preserves buffered notifications and MTU',
      () async {
    final platform = _TestPlatform();
    platform.handlers['discoverServices'] = (call) async =>
        _discoverResponse();
    platform.handlers['setNotifyValue'] = (call) async => true;
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });
    final peer = transport.peer(_remoteId);
    final states = <BluetoothConnectionState>[];
    final stateSub = peer.connectionState.listen(states.add);
    addTearDown(stateSub.cancel);
    await _until(() => states.isNotEmpty);
    await _until(
      () =>
          transport.adapterStateNow == BluetoothAdapterState.on &&
          platform.methodCalls.any(
            (call) => call.method == 'getAdapterState',
          ),
      reason: 'the activation handshake completes',
    );

    await platform.pushMethod('connectionStateChanged', <String, Object?>{
      'remote_id': _remoteId,
      'state': 'connected',
    });
    await _until(() => peer.isConnected && states.length >= 2);
    expect(states, <BluetoothConnectionState>[
      BluetoothConnectionState.disconnected,
      BluetoothConnectionState.connected,
    ]);

    final services = await peer.discoverServices();
    expect(peer.mtuNow, 247);
    final notify = services.single.characteristics.firstWhere(
      (c) => c.uuid == AnkerUuids.readNotify,
    );
    await notify.setNotifyValue(true);
    await platform.pushNotifications(<Map<String, Object?>>[
      _notificationEntry(_notifyUuid, <int>[0xAA]),
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 10));

    // Repeated connected state is not a connection boundary: MTU and the
    // enable-epoch notification buffer must survive it.
    await platform.pushMethod('connectionStateChanged', <String, Object?>{
      'remote_id': _remoteId,
      'state': 'connected',
    });
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(peer.mtuNow, 247, reason: 'duplicate connected must not zero MTU');
    expect(
      states,
      <BluetoothConnectionState>[
        BluetoothConnectionState.disconnected,
        BluetoothConnectionState.connected,
      ],
      reason: 'duplicate connected is not broadcast as a state change',
    );

    final values = <List<int>>[];
    final valueSub = notify.onValueReceived.listen(
      (value) => values.add(value.toList()),
    );
    addTearDown(valueSub.cancel);
    await _until(() => values.isNotEmpty, reason: 'buffered value flushed');
    expect(values, <List<int>>[
      <int>[0xAA],
    ]);
  });

  test('discoverServices parses the GATT tree, MTU and wire arguments', () async {
    final platform = _TestPlatform();
    platform.handlers['discoverServices'] = (call) async =>
        _discoverResponse();
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });
    final peer = transport.peer(_remoteId);
    expect(peer.mtuNow, 0);

    final services = await peer.discoverServices();
    expect(platform.methodCalls.last.method, 'discoverServices');
    expect(platform.methodCalls.last.arguments, <String, Object?>{
      'remote_id': _remoteId,
      'timeout_ms': 15000,
    });
    expect(peer.mtuNow, 247);
    expect(services, hasLength(1));
    final service = services.single;
    expect(service.uuid, AnkerUuids.d3200Service);
    expect(service.characteristics, hasLength(5));
    final write = service.characteristics.firstWhere(
      (c) => c.uuid == AnkerUuids.write,
    );
    expect(write.properties.write, isTrue);
    expect(write.properties.notify, isFalse);
    final notify = service.characteristics.firstWhere(
      (c) => c.uuid == AnkerUuids.readNotify,
    );
    expect(notify.properties.read, isTrue);
    expect(notify.properties.notify, isTrue);
  });

  test('notifications buffer until the first listener, fan out by '
      'characteristic in order and never replay old values', () async {
    final platform = _TestPlatform();
    platform.handlers['discoverServices'] = (call) async =>
        _discoverResponse();
    platform.handlers['setNotifyValue'] = (call) async {
      final args = call.arguments as Map;
      if (args['characteristic_uuid'] == _notifyUuid) {
        // Arrives before the native reply and before any Dart listener.
        await platform.pushNotifications(<Map<String, Object?>>[
          _notificationEntry(_notifyUuid, <int>[1, 2, 3]),
        ]);
      }
      return true;
    };
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });
    final peer = transport.peer(_remoteId);
    final services = await peer.discoverServices();
    final service = services.single;
    final notifyA = service.characteristics.firstWhere(
      (c) => c.uuid == AnkerUuids.readNotify,
    );
    final notifyB = service.characteristics.firstWhere(
      (c) => c.uuid.str == '9999',
    );
    final notifyC = service.characteristics.firstWhere(
      (c) => c.uuid.str == 'aaaa',
    );
    final notifyD = service.characteristics.firstWhere(
      (c) => c.uuid.str == 'bbbb',
    );

    await notifyA.setNotifyValue(true);
    final notifyCall = platform.methodCalls.last;
    expect(notifyCall.method, 'setNotifyValue');
    expect(notifyCall.arguments, <String, Object?>{
      'remote_id': _remoteId,
      'service_uuid': _serviceUuid,
      'characteristic_uuid': _notifyUuid,
      'enable': true,
      'timeout_ms': 15000,
    });

    final aValues = <List<int>>[];
    final bValues = <List<int>>[];
    final aSub = notifyA.onValueReceived.listen(
      (value) => aValues.add(value.toList()),
    );
    final bSub = notifyB.onValueReceived.listen(
      (value) => bValues.add(value.toList()),
    );
    addTearDown(aSub.cancel);
    addTearDown(bSub.cancel);
    await _until(() => aValues.length == 1, reason: 'buffered value flush');
    expect(aValues, <List<int>>[
      <int>[1, 2, 3],
    ]);

    await notifyB.setNotifyValue(true);
    await platform.pushNotifications(<Map<String, Object?>>[
      _notificationEntry(_notifyUuid, <int>[0x10]),
      _notificationEntry('00009999-0000-1000-8000-00805f9b34fb', <int>[
        0x20,
        0x21,
      ]),
      _notificationEntry(_notifyUuid, <int>[0x11]),
      _notificationEntry('00009999-0000-1000-8000-00805f9b34fb', <int>[0x22]),
    ]);
    await _until(() => aValues.length == 3 && bValues.length == 2);
    expect(aValues, <List<int>>[
      <int>[1, 2, 3],
      <int>[0x10],
      <int>[0x11],
    ]);
    expect(bValues, <List<int>>[
      <int>[0x20, 0x21],
      <int>[0x22],
    ]);

    // A later listener receives only new values, never the old ones.
    final lateA = <List<int>>[];
    final lateSub = notifyA.onValueReceived.listen(
      (value) => lateA.add(value.toList()),
    );
    addTearDown(lateSub.cancel);
    await platform.pushNotifications(<Map<String, Object?>>[
      _notificationEntry(_notifyUuid, <int>[0x12]),
    ]);
    await _until(() => aValues.length == 4 && lateA.length == 1);
    expect(lateA, <List<int>>[
      <int>[0x12],
    ]);

    // setNotifyValue(false) clears the pending buffer and gates later values.
    await notifyC.setNotifyValue(true);
    await platform.pushNotifications(<Map<String, Object?>>[
      _notificationEntry('0000aaaa-0000-1000-8000-00805f9b34fb', <int>[0x33]),
    ]);
    await notifyC.setNotifyValue(false);
    final cValues = <List<int>>[];
    final cSub = notifyC.onValueReceived.listen(
      (value) => cValues.add(value.toList()),
    );
    addTearDown(cSub.cancel);
    await platform.pushNotifications(<Map<String, Object?>>[
      _notificationEntry('0000aaaa-0000-1000-8000-00805f9b34fb', <int>[0x34]),
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(
      cValues,
      isEmpty,
      reason: 'disabled notifications are dropped even with a listener',
    );

    // Disconnecting clears the pending buffer and gates later values.
    await notifyD.setNotifyValue(true);
    await platform.pushNotifications(<Map<String, Object?>>[
      _notificationEntry('0000bbbb-0000-1000-8000-00805f9b34fb', <int>[0x44]),
    ]);
    await platform.pushMethod('connectionStateChanged', <String, Object?>{
      'remote_id': _remoteId,
      'state': 'disconnected',
    });
    final dValues = <List<int>>[];
    final dSub = notifyD.onValueReceived.listen(
      (value) => dValues.add(value.toList()),
    );
    addTearDown(dSub.cancel);
    await platform.pushNotifications(<Map<String, Object?>>[
      _notificationEntry('0000bbbb-0000-1000-8000-00805f9b34fb', <int>[0x45]),
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(
      dValues,
      isEmpty,
      reason: 'notifications after disconnect are dropped even with a listener',
    );
  });

  test('writeCharacteristic sends typed bytes and preserves platform errors',
      () async {
    final platform = _TestPlatform();
    platform.handlers['discoverServices'] = (call) async =>
        _discoverResponse();
    platform.handlers['writeCharacteristic'] = (call) async {
      throw PlatformException(
        code: 'writeCharacteristic',
        message:
            'write payload too large: 300 bytes exceeds 20 bytes (withResponse)',
        details: _remoteId,
      );
    };
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });
    final peer = transport.peer(_remoteId);
    final services = await peer.discoverServices();
    final write = services.single.characteristics.firstWhere(
      (c) => c.uuid == AnkerUuids.write,
    );

    await expectLater(
      write.write(<int>[0xAA, 0xBB, 0xCC]),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'writeCharacteristic')
            .having(
              (e) => e.message,
              'message',
              'write payload too large: 300 bytes exceeds 20 bytes (withResponse)',
            )
            .having((e) => e.details, 'details', _remoteId),
      ),
    );
    final writeCall = platform.methodCalls.last;
    expect(writeCall.method, 'writeCharacteristic');
    expect(writeCall.arguments, <String, Object?>{
      'remote_id': _remoteId,
      'service_uuid': _serviceUuid,
      'characteristic_uuid': _writeUuid,
      'value': Uint8List.fromList(<int>[0xAA, 0xBB, 0xCC]),
      'without_response': false,
      'timeout_ms': 15000,
    });
  });

  test('connect, startScan, getSystemDevices and discoverServices preserve '
      'PlatformException code/message/details and timeouts', () async {
    final platform = _TestPlatform();
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });

    platform.handlers['connect'] = (call) async {
      throw PlatformException(
        code: 'connect',
        message: 'connect timeout',
        details: _remoteId,
      );
    };
    await expectLater(
      transport.peer(_remoteId).connect(timeout: const Duration(seconds: 2)),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'connect')
            .having((e) => e.message, 'message', contains('timeout'))
            .having((e) => e.details, 'details', _remoteId),
      ),
    );
    expect(
      platform.methodCalls
          .where((call) => call.method == 'connect')
          .single
          .arguments,
      <String, Object?>{'remote_id': _remoteId, 'timeout_ms': 2000},
    );

    platform.handlers['discoverServices'] = (call) async {
      throw PlatformException(
        code: 'discoverServices',
        message: 'device is disconnected',
        details: _remoteId,
      );
    };
    await expectLater(
      transport.peer(_remoteId).discoverServices(),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'discoverServices')
            .having((e) => e.message, 'message', 'device is disconnected')
            .having((e) => e.details, 'details', _remoteId),
      ),
    );

    platform.handlers['setNotifyValue'] = (call) async {
      throw PlatformException(
        code: 'setNotifyValue',
        message: 'setNotifyValue timeout',
        details: _remoteId,
      );
    };
    platform.handlers['discoverServices'] = (call) async =>
        _discoverResponse();
    final services = await transport.peer(_remoteId).discoverServices();
    final notify = services.single.characteristics.firstWhere(
      (c) => c.uuid == AnkerUuids.readNotify,
    );
    await expectLater(
      notify.setNotifyValue(true),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'setNotifyValue')
            .having((e) => e.message, 'message', contains('timeout'))
            .having((e) => e.details, 'details', _remoteId),
      ),
    );

    platform.handlers['startScan'] = (call) async {
      throw PlatformException(
        code: 'startScan',
        message: 'bluetooth must be turned on. (poweredOff)',
        details: null,
      );
    };
    await expectLater(
      transport.startScan(timeout: const Duration(seconds: 1)),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'startScan')
            .having(
              (e) => e.message,
              'message',
              'bluetooth must be turned on. (poweredOff)',
            ),
      ),
    );
    expect(transport.isScanningNow, isFalse);

    platform.handlers['getSystemDevices'] = (call) async {
      throw PlatformException(
        code: 'getSystemDevices',
        message: 'bluetooth must be turned on',
        details: null,
      );
    };
    await expectLater(
      transport.systemDevices(<Guid>[AnkerUuids.d3200Service]),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'getSystemDevices')
            .having((e) => e.message, 'message', 'bluetooth must be turned on'),
      ),
    );
    final systemCall = platform.methodCalls.last;
    expect(systemCall.method, 'getSystemDevices');
    expect(systemCall.arguments, <String, Object?>{
      'with_services': <String>[
        '020cf5da-0000-1000-8000-00805f9b34fb',
      ],
    });

    platform.handlers['getSystemDevices'] = (call) async =>
        <String, Object?>{
          'devices': <Object?>[
            <String, Object?>{'remote_id': _remoteId},
          ],
        };
    expect(
      await transport.systemDevices(<Guid>[AnkerUuids.d3200Service]),
      <String>[_remoteId],
    );
  });

  test('disconnect sends the remote id and preserves platform errors',
      () async {
    final platform = _TestPlatform();
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });

    await transport.peer('remote-cleanup').disconnect();
    final okCall = platform.methodCalls
        .where((call) => call.method == 'disconnect')
        .single;
    expect(okCall.arguments, <String, Object?>{'remote_id': 'remote-cleanup'});

    platform.handlers['disconnect'] = (call) async {
      throw PlatformException(
        code: 'disconnect',
        message: 'device is disconnected',
        details: _remoteId,
      );
    };
    await expectLater(
      transport.peer(_remoteId).disconnect(),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'disconnect')
            .having((e) => e.message, 'message', 'device is disconnected')
            .having((e) => e.details, 'details', _remoteId),
      ),
    );
    expect(
      platform.methodCalls
          .where((call) => call.method == 'disconnect')
          .last
          .arguments,
      <String, Object?>{'remote_id': _remoteId},
    );
  });

  test('activation, scan and dispose leave no pending timers', () async {
    final platform = _TestPlatform();
    final probe = TimerProbe();
    addTearDown(() {
      probe.cancelAll();
      platform.dispose();
    });
    final transport = MethodChannelBleTransport();
    final events = <BluetoothAdapterState>[];
    final sub = transport.adapterState.listen(events.add);
    await probe.run(() async {
      await Future<void>.delayed(Duration.zero);
      await transport.startScan();
      await transport.stopScan();
      await transport.dispose();
    });
    await sub.cancel();
    expect(events, isNotEmpty);
    expect(probe.hasActiveTimers, isFalse, reason: 'no timers left behind');
  });

  test('adapterState subscription, disconnect and dispose absorb '
      'MissingPluginException with no platform handler', () async {
    final platform = _TestPlatform();
    // A null binary response is what MethodChannel turns into
    // MissingPluginException when no native handler exists.
    platform.messenger.setMockMessageHandler(
      MethodChannelBleTransport.methodChannelName,
      (message) async => null,
    );
    platform.messenger.setMockMessageHandler(
      MethodChannelBleTransport.notificationChannelName,
      (message) async => null,
    );
    final transport = MethodChannelBleTransport();
    final events = <BluetoothAdapterState>[];
    var done = false;
    final sub = transport.adapterState.listen(
      events.add,
      onDone: () => done = true,
    );
    await _until(() => events.isNotEmpty);
    expect(events, <BluetoothAdapterState>[BluetoothAdapterState.unknown]);
    await _until(
      () => done,
      reason: 'without a native handler the stream finishes instead of waiting',
    );

    // Later subscribers also receive the snapshot and finish immediately.
    final lateEvents = <BluetoothAdapterState>[];
    var lateDone = false;
    final lateSub = transport.adapterState.listen(
      lateEvents.add,
      onDone: () => lateDone = true,
    );
    await _until(() => lateDone);
    expect(lateEvents, <BluetoothAdapterState>[BluetoothAdapterState.unknown]);
    await lateSub.cancel();

    final peer = transport.peer('remote-cleanup');
    await peer.disconnect();
    await transport.dispose();
    await transport.dispose();
    await sub.cancel();
    platform.dispose();
  });

  test('dispose is idempotent and sends unsubscribe/cancel exactly once '
      'after activation', () async {
    final platform = _TestPlatform();
    final transport = MethodChannelBleTransport();
    final events = <BluetoothAdapterState>[];
    final sub = transport.adapterState.listen(events.add);
    await _until(() => events.isNotEmpty);
    expect(
      platform.notificationCalls.map((call) => call.method),
      contains('listen'),
    );

    await transport.dispose();
    expect(
      platform.methodCalls.where((call) => call.method == 'unsubscribe'),
      hasLength(1),
    );
    expect(
      platform.notificationCalls.where((call) => call.method == 'cancel'),
      hasLength(1),
    );
    final methodCount = platform.methodCalls.length;
    final notificationCount = platform.notificationCalls.length;

    await transport.dispose();
    expect(platform.methodCalls.length, methodCount);
    expect(platform.notificationCalls.length, notificationCount);
    await sub.cancel();
    platform.dispose();
  });

  test('remote ids normalize to the native canonical 8-4-4-4-12 form',
      () async {
    final platform = _TestPlatform();
    platform.handlers['discoverServices'] = (call) async =>
        _discoverResponse();
    platform.handlers['setNotifyValue'] = (call) async => true;
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });
    const raw = '00112233445566778899aabbccddeeff';
    const canonical = '00112233-4455-6677-8899-AABBCCDDEEFF';
    final peer = transport.peer(raw);
    expect(peer.isConnected, isFalse);
    final states = <BluetoothConnectionState>[];
    final stateSub = peer.connectionState.listen(states.add);
    addTearDown(stateSub.cancel);
    await _until(() => states.isNotEmpty);

    await platform.pushMethod('connectionStateChanged', <String, Object?>{
      'remote_id': canonical,
      'state': 'connected',
    });
    await _until(() => peer.isConnected, reason: 'canonical id matched');
    expect(transport.connectedRemoteIds, <String>[canonical]);
    expect(peer.isConnected, isTrue);
    expect(states.last, BluetoothConnectionState.connected);

    final services = await peer.discoverServices();
    expect(services, hasLength(1));
    final notify = services.single.characteristics.firstWhere(
      (c) => c.uuid == AnkerUuids.readNotify,
    );
    await notify.setNotifyValue(true);
    final values = <List<int>>[];
    final valueSub = notify.onValueReceived.listen(
      (value) => values.add(value.toList()),
    );
    addTearDown(valueSub.cancel);
    await platform.pushNotifications(<Map<String, Object?>>[
      _notificationEntry(_notifyUuid, <int>[0x2A], remoteId: canonical),
    ]);
    await _until(() => values.length == 1);
    expect(values, <List<int>>[
      <int>[0x2A],
    ]);
  });

  test('repeated discoverServices replaces and closes old characteristics',
      () async {
    final platform = _TestPlatform();
    platform.handlers['discoverServices'] = (call) async =>
        _discoverResponse();
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });
    final peer = transport.peer(_remoteId);
    final first = await peer.discoverServices();
    final firstNotify = first.single.characteristics.firstWhere(
      (c) => c.uuid == AnkerUuids.readNotify,
    );
    final firstValues = <List<int>>[];
    var firstDone = false;
    final firstSub = firstNotify.onValueReceived.listen(
      (value) => firstValues.add(value.toList()),
      onDone: () => firstDone = true,
    );
    addTearDown(firstSub.cancel);
    await firstNotify.setNotifyValue(true);

    final second = await peer.discoverServices();
    await _until(
      () => firstDone,
      reason: 'the replaced characteristic stream closes',
    );
    final secondNotify = second.single.characteristics.firstWhere(
      (c) => c.uuid == AnkerUuids.readNotify,
    );
    expect(identical(firstNotify, secondNotify), isFalse);
    await secondNotify.setNotifyValue(true);
    final secondValues = <List<int>>[];
    final secondSub = secondNotify.onValueReceived.listen(
      (value) => secondValues.add(value.toList()),
    );
    addTearDown(secondSub.cancel);
    await platform.pushNotifications(<Map<String, Object?>>[
      _notificationEntry(_notifyUuid, <int>[0x55]),
    ]);
    await _until(() => secondValues.length == 1);
    expect(secondValues, <List<int>>[
      <int>[0x55],
    ]);
    expect(
      firstValues,
      isEmpty,
      reason: 'the replaced characteristic receives no later values',
    );
  });

  test('mtuNow resets at each discovery start and on connection changes',
      () async {
    final platform = _TestPlatform();
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });
    final observedAtCall = <int>[];
    platform.handlers['discoverServices'] = (call) async {
      observedAtCall.add(transport.peer(_remoteId).mtuNow);
      return _discoverResponse();
    };
    final peer = transport.peer(_remoteId);
    expect(peer.mtuNow, 0);
    await peer.discoverServices();
    expect(observedAtCall, <int>[0]);
    expect(peer.mtuNow, 247);
    await peer.discoverServices();
    expect(observedAtCall, <int>[0, 0]);
    expect(peer.mtuNow, 247);

    await platform.pushMethod('connectionStateChanged', <String, Object?>{
      'remote_id': _remoteId,
      'state': 'connected',
    });
    await _until(() => peer.isConnected);
    await peer.discoverServices();
    expect(peer.mtuNow, 247);
    await platform.pushMethod('connectionStateChanged', <String, Object?>{
      'remote_id': _remoteId,
      'state': 'disconnected',
    });
    await _until(() => !peer.isConnected);
    expect(peer.mtuNow, 0);

    await platform.pushMethod('connectionStateChanged', <String, Object?>{
      'remote_id': _remoteId,
      'state': 'connected',
    });
    await _until(() => peer.isConnected);
    expect(peer.mtuNow, 0, reason: 'a reconnect starts at 0 before discovery');
  });

  test('dispose closes streams, resets scanning and blocks later platform '
      'calls', () async {
    final platform = _TestPlatform();
    platform.handlers['discoverServices'] = (call) async =>
        _discoverResponse();
    platform.handlers['setNotifyValue'] = (call) async => true;
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });
    final peer = transport.peer(_remoteId);
    final services = await peer.discoverServices();
    final notify = services.single.characteristics.firstWhere(
      (c) => c.uuid == AnkerUuids.readNotify,
    );
    final write = services.single.characteristics.firstWhere(
      (c) => c.uuid == AnkerUuids.write,
    );
    await notify.setNotifyValue(true);
    await transport.startScan();
    expect(transport.isScanningNow, isTrue);

    final adapterEvents = <BluetoothAdapterState>[];
    var adapterDone = false;
    final adapterSub = transport.adapterState.listen(
      adapterEvents.add,
      onDone: () => adapterDone = true,
    );
    await _until(() => adapterEvents.isNotEmpty);
    var scanDone = false;
    final scanSub = transport.onScanResults.listen(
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

    await transport.dispose();
    await _until(
      () => adapterDone && scanDone && connectionDone && valueDone,
      reason: 'all transport streams close on dispose',
    );
    expect(transport.isScanningNow, isFalse);
    final methodCount = platform.methodCalls.length;
    final notificationCount = platform.notificationCalls.length;

    await expectLater(
      peer.connect(timeout: const Duration(seconds: 1)),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'connect')
            .having((e) => e.details, 'details', _remoteId),
      ),
    );
    await expectLater(
      peer.discoverServices(),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'discoverServices')
            .having((e) => e.details, 'details', _remoteId),
      ),
    );
    await expectLater(
      notify.setNotifyValue(true),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'setNotifyValue')
            .having((e) => e.details, 'details', _remoteId),
      ),
    );
    await expectLater(
      write.write(<int>[1, 2]),
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'writeCharacteristic')
            .having((e) => e.details, 'details', _remoteId),
      ),
    );
    await peer.disconnect();
    await transport.startScan();
    await transport.stopScan();
    expect(
      await transport.systemDevices(<Guid>[AnkerUuids.d3200Service]),
      isEmpty,
    );

    expect(platform.methodCalls.length, methodCount);
    expect(platform.notificationCalls.length, notificationCount);

    await expectLater(transport.adapterState, emitsDone);
    await expectLater(transport.onScanResults, emitsDone);
    await expectLater(peer.connectionState, emitsDone);
    await expectLater(notify.onValueReceived, emitsDone);
    await adapterSub.cancel();
    await scanSub.cancel();
    await connectionSub.cancel();
    await valueSub.cancel();
  });

  test('dispose while connect waits for activation prevents any connect call',
      () async {
    final platform = _TestPlatform();
    final gate = Completer<void>();
    platform.handlers['getAdapterState'] = (call) async {
      await gate.future;
      return <String, Object?>{'state': 'on'};
    };
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      if (!gate.isCompleted) gate.complete();
      await transport.dispose();
      platform.dispose();
    });
    final peer = transport.peer(_remoteId);
    final connectFuture = peer.connect(timeout: const Duration(seconds: 1));
    await _until(
      () =>
          platform.methodCalls.any((call) => call.method == 'getAdapterState'),
      reason: 'activation reached getAdapterState',
    );
    final disposeFuture = transport.dispose();
    await expectLater(
      connectFuture,
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'connect')
            .having((e) => e.details, 'details', _remoteId),
      ),
    );
    await disposeFuture;
    if (!gate.isCompleted) gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(
      platform.methodCalls.where((call) => call.method == 'connect'),
      isEmpty,
      reason: 'dispose must win over a connect parked on the handshake',
    );
  });

  test('dispose during an in-flight discovery rejects it without registering',
      () async {
    final platform = _TestPlatform();
    final gate = Completer<void>();
    final discoverCalled = Completer<void>();
    platform.handlers['discoverServices'] = (call) async {
      if (!discoverCalled.isCompleted) discoverCalled.complete();
      await gate.future;
      return _discoverResponse();
    };
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      if (!gate.isCompleted) gate.complete();
      await transport.dispose();
      platform.dispose();
    });
    final peer = transport.peer(_remoteId);
    final discoverFuture = peer.discoverServices();
    await discoverCalled.future.timeout(const Duration(seconds: 2));
    final disposeFuture = transport.dispose();
    gate.complete();
    await expectLater(
      discoverFuture,
      throwsA(
        isA<PlatformException>()
            .having((e) => e.code, 'code', 'discoverServices')
            .having((e) => e.details, 'details', _remoteId),
      ),
    );
    await disposeFuture;
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(
      platform.methodCalls.where((call) => call.method == 'discoverServices'),
      hasLength(1),
      reason: 'the late reply must not start a second discovery',
    );
  });

  test('getAdapterState returning unknown does not drop a poweredOn push '
      'that arrives after getAdapterState was invoked', () async {
    final platform = _TestPlatform();
    platform.handlers['subscribe'] = (call) async {
      // Stale pre-snapshot push (before getAdapterState is invoked).
      await platform.pushMethod('adapterStateChanged', <String, Object?>{
        'state': 'off',
      });
      return true;
    };
    platform.handlers['getAdapterState'] = (call) async {
      // Real transition pushed while getAdapterState is returning `unknown`.
      await platform.pushMethod('adapterStateChanged', <String, Object?>{
        'state': 'on',
      });
      return <String, Object?>{'state': 'unknown'};
    };
    final transport = MethodChannelBleTransport();
    addTearDown(() async {
      await transport.dispose();
      platform.dispose();
    });
    final events = <BluetoothAdapterState>[];
    final sub = transport.adapterState.listen(events.add);
    addTearDown(sub.cancel);

    await _until(
      () => transport.adapterStateNow == BluetoothAdapterState.on,
      reason: 'unknown -> on push must not be dropped during initialization',
    );
    expect(events, <BluetoothAdapterState>[
      BluetoothAdapterState.unknown,
      BluetoothAdapterState.on,
    ]);
  });
}
