import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _read(String path) {
  final file = File(path);
  if (!file.existsSync()) {
    fail('missing source file: $path');
  }
  return file.readAsStringSync();
}

void main() {
  final notificationSwift =
      _read('macos/Runner/Notifications/NotificationService.swift');
  final wifiSwift = _read('macos/Runner/Wifi/WifiNetworkChannel.swift');
  final notificationDart =
      _read('lib/platform/system_notification.dart');
  final wifiDart = _read('lib/platform/wifi_network_service.dart');

  test('notification channel name and methods match on both sides', () {
    expect(
      notificationDart,
      contains("static const String channelName = 'soundcore/notifications';"),
    );
    expect(notificationDart, contains("static const String sendMethod = 'send';"));
    expect(
      notificationDart,
      contains("static const String setSoundEnabledMethod = 'setSoundEnabled';"),
    );
    expect(
      notificationSwift,
      contains('static let channelName = "soundcore/notifications"'),
    );
    expect(notificationSwift, contains('case "send"'));
    expect(notificationSwift, contains('case "setSoundEnabled"'));
    expect(notificationSwift, contains('FlutterMethodNotImplemented'));
    expect(notificationSwift, contains('"bad_args"'));
    expect(notificationSwift, isNot(contains('import UserNotifications')));
  });

  test('Wi-Fi channel name and methods match on both sides', () {
    expect(wifiDart, contains("static const String channelName = 'soundcore/wifi';"));
    expect(wifiDart, contains("static const String capabilityMethod = 'capability';"));
    expect(wifiDart, contains("static const String joinHiddenMethod = 'joinHidden';"));
    expect(
      wifiDart,
      contains("static const String associateSavedMethod = 'associateSaved';"),
    );
    expect(wifiSwift, contains('static let channelName = "soundcore/wifi"'));
    expect(wifiSwift, contains('case "capability"'));
    expect(wifiSwift, contains('case "joinHidden"'));
    expect(wifiSwift, contains('case "associateSaved"'));
    expect(wifiSwift, contains('FlutterMethodNotImplemented'));
    expect(wifiSwift, contains('"bad_args"'));
  });

  test('both channels are installed before the engine runs', () {
    final window = _read('macos/Runner/MainFlutterWindow.swift');
    final run = window.indexOf('flutterEngine.run(withEntrypoint: nil)');
    final notificationInstall =
        window.indexOf('notificationChannel.install(messenger:');
    final wifiInstall = window.indexOf('wifiChannel.install(messenger:');
    expect(notificationInstall, isNonNegative);
    expect(wifiInstall, isNonNegative);
    expect(run, greaterThan(notificationInstall));
    expect(run, greaterThan(wifiInstall));
  });

  test('native Wi-Fi runs networksetup directly without a shell or location', () {
    expect(wifiSwift, contains('/usr/sbin/networksetup'));
    expect(wifiSwift, isNot(contains('/bin/sh')));
    expect(wifiSwift, isNot(contains('"/bin/bash"')));
    expect(wifiSwift, isNot(contains('CoreLocation')));
    expect(wifiSwift, isNot(contains('CLLocationManager')));
  });
}
