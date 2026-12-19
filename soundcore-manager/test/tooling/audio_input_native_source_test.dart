import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Source-level invariants for the native default-input probe and its channel.
///
/// The HAL calls need a real sandboxed app (recorded as device-only checks);
/// these checks pin what can go wrong silently offline: identifying the
/// microphone by display name, adding property listeners without removing
/// them, and a channel installed after Dart starts. `swiftc -parse` and the
/// native RunnerTests remain the compile-level gates; this file never replaces
/// them.
void main() {
  final probe = File(
    'macos/Runner/AudioInput/AudioInputMonitor.swift',
  ).readAsStringSync();
  final windowSource = File(
    'macos/Runner/MainFlutterWindow.swift',
  ).readAsStringSync();
  final native = File('macos/Runner/AppDelegate.swift').readAsStringSync();
  final dartService = File(
    'lib/platform/audio_input_service.dart',
  ).readAsStringSync();

  String slice(String source, String start, String end) {
    final from = source.indexOf(start);
    if (from < 0) {
      throw StateError('missing anchor: $start');
    }
    final to = source.indexOf(end, from + start.length);
    if (to < 0) {
      throw StateError('missing end anchor: $end');
    }
    return source.substring(from, to);
  }

  group('native probe identity', () {
    test('locates the virtual microphone by HAL plugin bundle ID only', () {
      expect(probe, contains('io.github.lionelsy.d3200mic.driver'));
      for (final needle in const [
        'kAudioHardwarePropertyPlugInList',
        'kAudioPlugInPropertyBundleID',
        'kAudioPlugInPropertyDeviceList',
        'kAudioHardwarePropertyDefaultInputDevice',
        'kAudioDevicePropertyStreamConfiguration',
        'kAudioHardwarePropertyDevices',
      ]) {
        expect(probe, contains(needle), reason: 'probe lacks $needle');
      }
      // A display-name match would also hit the Bluetooth device that
      // broadcasts the same name; the probe must never learn that string.
      expect(probe, isNot(contains('soundcore Work')));
      expect(probe, isNot(contains('findAudioDevice(named')));
      expect(probe, isNot(contains('CFBundleName')));
    });

    test('adds and removes the same property-listener blocks', () {
      expect(probe, contains('AudioObjectAddPropertyListenerBlock'));
      expect(
        probe,
        contains('AudioObjectRemovePropertyListenerBlock'),
        reason: 'a listener that is never removed keeps the probe state alive',
      );
      expect(probe, contains('AudioObjectIsPropertySettable'));
      expect(probe, contains('AudioObjectSetPropertyData'));
    });

    test('keeps exactly one real default-input write site', () {
      // The guard and the manual switch share one write path; a second write
      // site would bypass the post-write confirmation and the test refusal.
      expect('AudioObjectSetPropertyData('.allMatches(probe).length, 1);
    });

    test('refuses real default-input writes inside a test host', () {
      expect(probe, contains('XCTestConfigurationFilePath'));
      expect(probe, contains('wouldWriteRealHAL'));
      // The guard must stay at the call site in front of the single real
      // write: the read-only `wouldWriteRealHAL` truth and the XCTest tokens
      // elsewhere in the file would still pass if `attemptSwitch` lost it.
      final switchBody = slice(
        probe,
        'private func attemptSwitch(',
        '// MARK: - Test-host write refusal',
      );
      final guardCall = switchBody.indexOf('guard wouldWriteRealHAL');
      final write = switchBody.indexOf('AudioObjectSetPropertyData(');
      expect(
        guardCall,
        greaterThanOrEqualTo(0),
        reason: 'attemptSwitch must refuse a real HAL write inside a test host',
      );
      expect(write, greaterThanOrEqualTo(0));
      expect(
        guardCall,
        lessThan(write),
        reason: 'the test-host refusal must run before the single real write',
      );
    });

    test('carries the pure decision engine for the input guard', () {
      expect(
        probe,
        contains('AudioInputGuard'),
        reason: 'the four-condition decision must be a testable pure value',
      );
    });
  });

  group('channel wiring', () {
    test('registers soundcore/audioInput before the engine runs', () {
      expect(
        windowSource,
        contains('static let channelName = "soundcore/audioInput"'),
      );
      expect(
        windowSource,
        contains('audioInputChannel.install(messenger:'),
      );
      final install = windowSource.indexOf(
        'audioInputChannel.install(messenger:',
      );
      final run = windowSource.indexOf(
        'flutterEngine.run(withEntrypoint: nil)',
      );
      expect(install, greaterThanOrEqualTo(0));
      expect(
        run,
        greaterThan(install),
        reason: 'Dart polls status immediately; a late handler is a miss',
      );
    });

    test('exposes the six documented methods and the deep link', () {
      final start = windowSource.indexOf('final class AudioInputChannel');
      expect(
        start,
        greaterThanOrEqualTo(0),
        reason: 'AudioInputChannel must be appended to MainFlutterWindow.swift',
      );
      final channel = windowSource.substring(start);
      for (final method in const [
        '"status"',
        '"setDefault"',
        '"openSettings"',
        '"setAutoRestore"',
        '"subscribe"',
        '"unsubscribe"',
      ]) {
        expect(channel, contains(method), reason: 'missing channel method $method');
      }
      for (final event in const ['"statusChanged"', '"autoRestorePaused"']) {
        expect(channel, contains(event), reason: 'missing channel push $event');
      }
      expect(
        channel,
        contains('x-apple.systempreferences:com.apple.Sound-Settings.extension'),
      );
      expect(channel, contains('FlutterMethodNotImplemented'));
    });

    test('Dart and Swift agree on the channel name and method names', () {
      expect(
        dartService,
        contains("static const String channelName = 'soundcore/audioInput';"),
      );
      expect(
        dartService,
        contains("static const String statusMethod = 'status';"),
      );
      expect(
        dartService,
        contains("static const String setDefaultMethod = 'setDefault';"),
      );
      expect(
        dartService,
        contains("static const String openSettingsMethod = 'openSettings';"),
      );
      expect(
        dartService,
        contains("static const String setAutoRestoreMethod = 'setAutoRestore';"),
      );
      expect(
        dartService,
        contains("static const String subscribeMethod = 'subscribe';"),
      );
      expect(
        dartService,
        contains("static const String unsubscribeMethod = 'unsubscribe';"),
      );
      expect(
        dartService,
        contains("static const String statusChangedEvent = 'statusChanged';"),
      );
      expect(
        dartService,
        contains("static const String autoRestorePausedEvent = 'autoRestorePaused';"),
      );
      expect(windowSource, contains('"soundcore/audioInput"'));
    });
  });

  group('snapshot and menu-bar contract', () {
    test('SnapshotKey stays 29 literals with no default-input key', () {
      final keys = slice(native, 'private enum SnapshotKey {', '\n  }\n');
      expect(RegExp(r'static let \w+ = "').allMatches(keys).length, 29);
      expect(keys, isNot(contains('defaultInput')));
      expect(keys, isNot(contains('inputWarning')));
    });

    test('install starts the probe and teardown never touches the host one', () {
      final install = slice(
        native,
        'func install(flutterViewController',
        'private func statusItemTiming',
      );
      expect(install, contains('audioInputMonitor.startMonitoring'));

      final stop = slice(
        native,
        'func stopAudioInputMonitoring',
        'func refreshDefaultInputPresentation',
      );
      expect(stop, contains('audioInputMonitor.stopMonitoring'));

      final uninstall = slice(
        native,
        'func uninstallForTesting',
        'var statusItemForTesting',
      );
      expect(
        uninstall,
        isNot(contains('audioInputMonitor')),
        reason:
            'the app-hosted RunnerTests host already monitors through the '
            'shared controller; a test teardown must not stop it',
      );

      final terminate = slice(
        native,
        'override func applicationShouldTerminate(',
        'private func finishTermination',
      );
      expect(
        terminate,
        contains('stopAudioInputMonitoring'),
        reason: 'quitting must stop the HAL listener before the process exits',
      );
    });

    test('the popover switch has a native-only fixDefaultInput arm', () {
      final handler = slice(
        native,
        'private func handlePopoverAction(',
        '@objc private func connectBoundDevice()',
      );
      expect(handler, contains('case .fixDefaultInput'));
      expect(
        handler,
        isNot(contains('default:')),
        reason: 'a default arm would hide a future enum case',
      );
    });
  });
}
