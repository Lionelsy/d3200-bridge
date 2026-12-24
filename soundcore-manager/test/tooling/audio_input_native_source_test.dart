import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final probe =
      File('macos/Runner/AudioInput/AudioInputMonitor.swift').readAsStringSync();
  final window =
      File('macos/Runner/MainFlutterWindow.swift').readAsStringSync();
  final dartService =
      File('lib/platform/audio_input_service.dart').readAsStringSync();

  test('the probe identifies the virtual microphone by plugin bundle ID only', () {
    expect(probe, contains('io.github.lionelsy.d3200mic.driver'));
    expect(probe, contains('kAudioHardwarePropertyPlugInList'));
    expect(probe, contains('kAudioPlugInPropertyBundleID'));
    expect(probe, contains('kAudioPlugInPropertyDeviceList'));
    expect(probe, contains('kAudioHardwarePropertyDefaultInputDevice'));
    expect(probe, isNot(contains('soundcore Work')));
    expect(probe, isNot(contains('findAudioDevice(named')));
    expect(probe, isNot(contains('CFBundleName')));
  });

  test('the probe has one guarded default-input write site', () {
    expect('AudioObjectSetPropertyData('.allMatches(probe).length, 1);
    expect(probe, contains('AudioObjectIsPropertySettable'));
    expect(probe, contains('XCTestConfigurationFilePath'));
    expect(probe, contains('wouldWriteRealHAL'));
    final switchStart = probe.indexOf('private func attemptSwitch(');
    final guard = probe.indexOf('guard wouldWriteRealHAL');
    final write = probe.indexOf('AudioObjectSetPropertyData(');
    expect(switchStart, isNonNegative);
    expect(guard, greaterThan(switchStart));
    expect(write, greaterThan(guard));
  });

  test('Dart and native agree on the audioInput channel contract', () {
    expect(window, contains('static let channelName = "soundcore/audioInput"'));
    expect(
      dartService,
      contains("static const String channelName = 'soundcore/audioInput';"),
    );
    for (final method in <String>[
      'status',
      'setDefault',
      'openSettings',
      'setAutoRestore',
      'subscribe',
      'unsubscribe',
    ]) {
      expect(window, contains('"$method"'), reason: 'native lacks $method');
      expect(dartService, contains("'$method'"), reason: 'Dart lacks $method');
    }
    for (final event in <String>['statusChanged', 'autoRestorePaused']) {
      expect(window, contains('"$event"'), reason: 'native lacks $event');
      expect(dartService, contains("'$event'"), reason: 'Dart lacks $event');
    }
    expect(window, contains('FlutterMethodNotImplemented'));
  });

  test('the audioInput channel is registered before the engine runs', () {
    final install = window.indexOf('audioInputChannel.install(messenger:');
    final run = window.indexOf('flutterEngine.run(withEntrypoint: nil)');
    expect(install, isNonNegative);
    expect(run, greaterThan(install));
  });
}
