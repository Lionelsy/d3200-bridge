import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const List<String> _bleSwiftPaths = <String>[
  'macos/Runner/Ble/BleCentralTypes.swift',
  'macos/Runner/Ble/BleCentralService.swift',
  'macos/Runner/Ble/CoreBluetoothRadio.swift',
  'macos/Runner/Ble/BleChannel.swift',
];

const List<String> _methodChannelMethods = <String>[
  'getAdapterState',
  'subscribe',
  'unsubscribe',
  'startScan',
  'stopScan',
  'getSystemDevices',
  'connect',
  'disconnect',
  'discoverServices',
  'setNotifyValue',
  'writeCharacteristic',
];

const List<String> _pushMethods = <String>[
  'adapterStateChanged',
  'scanStateChanged',
  'scanResult',
  'connectionStateChanged',
];

const List<String> _argumentKeys = <String>[
  'timeout_ms',
  'allow_duplicates',
  'with_services',
  'remote_id',
  'service_uuid',
  'characteristic_uuid',
  'enable',
  'value',
  'without_response',
];

const List<String> _retiredBlePackages = <String>[
  'flutter_blue_plus',
  'flutter_blue_plus_android',
  'flutter_blue_plus_darwin',
  'flutter_blue_plus_linux',
  'flutter_blue_plus_platform_interface',
  'flutter_blue_plus_web',
  'flutter_blue_plus_winrt',
  'bluez',
  'dbus',
  'xml',
  'petitparser',
];

String _read(String path) {
  final file = File(path);
  if (!file.existsSync()) {
    fail('missing source file: $path');
  }
  return file.readAsStringSync();
}

void main() {
  final swift = _bleSwiftPaths.map(_read).join('\n');
  final dart = _read('lib/ble/transport/method_channel_ble_transport.dart');

  test('both BLE channel names match on Dart and native', () {
    expect(swift, contains('static let channelName = "soundcore/ble"'));
    expect(
      swift,
      contains('static let notificationChannelName = "soundcore/ble/notifications"'),
    );
    expect(
      dart,
      contains("static const String methodChannelName = 'soundcore/ble';"),
    );
    expect(
      dart,
      contains(
        "static const String notificationChannelName = "
        "'soundcore/ble/notifications';",
      ),
    );
  });

  test('method, push and argument contracts agree across the channel', () {
    for (final method in _methodChannelMethods) {
      expect(swift, contains('case "$method":'), reason: 'native lacks $method');
      expect(dart, contains("'$method'"), reason: 'Dart lacks $method');
    }
    for (final event in _pushMethods) {
      expect(swift, contains('"$event"'), reason: 'native lacks $event');
      expect(dart, contains("case '$event':"), reason: 'Dart lacks $event');
    }
    for (final key in _argumentKeys) {
      expect(swift, contains('"$key"'), reason: 'native lacks key $key');
      expect(dart, contains("'$key'"), reason: 'Dart lacks key $key');
    }
    expect(swift, contains('FlutterMethodNotImplemented'));
  });

  test('the native BLE layer is installed before the engine runs', () {
    final window = _read('macos/Runner/MainFlutterWindow.swift');
    final install = window.indexOf('bleChannel.install(messenger:');
    final run = window.indexOf('flutterEngine.run(withEntrypoint: nil)');
    expect(install, isNonNegative);
    expect(run, greaterThan(install));
  });

  test('only CoreBluetoothRadio imports CoreBluetooth', () {
    for (final path in _bleSwiftPaths) {
      final source = _read(path);
      if (path.endsWith('CoreBluetoothRadio.swift')) {
        expect(source, contains('import CoreBluetooth'));
      } else {
        expect(source, isNot(contains('import CoreBluetooth')));
      }
    }
  });

  test('the retired BLE plugin stays removed from code and dependencies', () {
    final lock = _read('pubspec.lock');
    for (final package in _retiredBlePackages) {
      expect(
        RegExp('^  ${RegExp.escape(package)}:\$', multiLine: true)
            .hasMatch(lock),
        isFalse,
        reason: 'pubspec.lock still contains $package',
      );
    }
    final importPattern = RegExp(
      r'''^\s*import\s+['"]package:flutter_blue_plus''',
      multiLine: true,
    );
    for (final dir in <String>['lib', 'test']) {
      for (final entity in Directory(dir).listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        expect(
          importPattern.hasMatch(entity.readAsStringSync()),
          isFalse,
          reason: '${entity.path} imports the retired BLE plugin',
        );
      }
    }
  });
}
