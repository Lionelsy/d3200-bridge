// Source-level invariants for the two new native services and their channels.
//
// The native behaviour (unread counter, recent list, alert sound, method
// dispatch, `networksetup` parsing and argv) is covered by the RunnerTests
// files in `macos/RunnerTests`. `swiftc -parse` and the native RunnerTests
// remain the compile-level gates; this file only pins what can go wrong
// silently offline: a channel that is not retained, a channel installed after
// Dart starts, a shell pipeline around `networksetup`, a location-permission
// dependency, an SSID or password reaching a log line, and new sources that
// never make it into the Xcode project.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const List<String> _notificationSwift =
    <String>['macos/Runner/Notifications/NotificationService.swift'];

const List<String> _wifiSwift = <String>[
  'macos/Runner/Wifi/WifiNetworkChannel.swift',
];

const List<String> _newSwiftFiles = <String>[
  ..._notificationSwift,
  ..._wifiSwift,
  'macos/RunnerTests/SystemNotificationChannelTests.swift',
  'macos/RunnerTests/WifiNetworkCommandTests.swift',
];

String _read(String path) {
  final file = File(path);
  if (!file.existsSync()) {
    fail('missing source file: $path');
  }
  return file.readAsStringSync();
}

/// Removes whole-line `//` comments so a doc comment cannot satisfy a code
/// assertion.
String _codeOnly(String source) => source
    .split('\n')
    .where((line) => !line.trimLeft().startsWith('//'))
    .join('\n');

int _count(String source, String needle) => needle.allMatches(source).length;

List<File> _swiftFiles(String directory) {
  final root = Directory(directory);
  if (!root.existsSync()) return const <File>[];
  return root
      .listSync(recursive: true)
      .whereType<File>()
      .where((file) => file.path.endsWith('.swift'))
      .toList();
}

void main() {
  group('channel lifetime', () {
    test('both channels keep the FlutterMethodChannel alive', () {
      for (final path in <String>[..._notificationSwift, ..._wifiSwift]) {
        final code = _codeOnly(_read(path));
        expect(
          _count(code, 'private var channel: FlutterMethodChannel?'),
          1,
          reason: '$path must declare exactly one retained channel',
        );
        expect(
          _count(code, 'channel = methodChannel'),
          1,
          reason: '$path must assign the channel at the end of install()',
        );
      }
    });

    test('the install method assigns the channel after registering the handler', () {
      for (final path in <String>[..._notificationSwift, ..._wifiSwift]) {
        final code = _codeOnly(_read(path));
        final handler = code.indexOf('setMethodCallHandler');
        final assign = code.indexOf('channel = methodChannel');
        expect(handler, isNonNegative, reason: '$path has no handler');
        expect(
          assign,
          greaterThan(handler),
          reason: '$path must keep the instance after installing the handler',
        );
      }
    });
  });

  group('engine wiring', () {
    test('both channels are installed between the audio-input channel and the engine run', () {
      final window = _read('macos/Runner/MainFlutterWindow.swift');

      for (final name in const <String>['notificationChannel', 'wifiChannel']) {
        expect(
          RegExp('private\\s+(?:let|var)\\s+$name\\b').hasMatch(window),
          isTrue,
          reason: '$name must be a stored property, not a local',
        );
      }

      final audioInstall = window.indexOf('audioInputChannel.install(messenger:');
      final notificationInstall = window.indexOf(
        'notificationChannel.install(messenger:',
      );
      final wifiInstall = window.indexOf('wifiChannel.install(messenger:');
      final superAwake = window.indexOf('super.awakeFromNib()');
      final run = window.indexOf('flutterEngine.run(withEntrypoint: nil)');

      expect(audioInstall, isNonNegative);
      expect(notificationInstall, greaterThan(audioInstall));
      expect(wifiInstall, greaterThan(audioInstall));
      expect(
        notificationInstall,
        lessThan(superAwake),
        reason: 'the notification channel must be installed in awakeFromNib',
      );
      expect(wifiInstall, lessThan(superAwake));
      expect(
        run,
        greaterThan(notificationInstall),
        reason: 'Dart may notify or read Wi-Fi right after main; a late handler '
            'would be a miss on every launch',
      );
      expect(run, greaterThan(wifiInstall));
    });
  });

  group('wire protocol agreement', () {
    test('the notification channel name and methods match on both sides', () {
      final dart = _read('lib/platform/system_notification.dart');
      final swift = _read(_notificationSwift.single);

      expect(
        dart,
        contains("static const String channelName = 'soundcore/notifications';"),
      );
      expect(dart, contains("static const String sendMethod = 'send';"));
      expect(
        dart,
        contains("static const String setSoundEnabledMethod = 'setSoundEnabled';"),
      );
      expect(swift, contains('static let channelName = "soundcore/notifications"'));
      expect(swift, contains('case "send"'));
      expect(swift, contains('case "setSoundEnabled"'));
      expect(swift, contains('FlutterMethodNotImplemented'));
      expect(
        swift,
        contains('"bad_args"'),
        reason: 'malformed arguments must reply with the documented code',
      );
      expect(
        _codeOnly(swift),
        isNot(contains('import UserNotifications')),
        reason: 'the sandboxed app cannot use the system notification centre',
      );
    });

    test('the Wi-Fi channel name and methods match on both sides', () {
      final dart = _read('lib/platform/wifi_network_service.dart');
      final swift = _read(_wifiSwift.single);

      expect(dart, contains("static const String channelName = 'soundcore/wifi';"));
      expect(dart, contains("static const String capabilityMethod = 'capability';"));
      expect(dart, contains("static const String joinHiddenMethod = 'joinHidden';"));
      expect(
        dart,
        contains("static const String associateSavedMethod = 'associateSaved';"),
      );
      expect(swift, contains('static let channelName = "soundcore/wifi"'));
      expect(swift, contains('case "capability"'));
      expect(swift, contains('case "joinHidden"'));
      expect(swift, contains('case "associateSaved"'));
      expect(swift, contains('enum WifiSsidState: String'));
      expect(swift, contains('enum WifiJoinOutcome: String'));
      expect(swift, contains('FlutterMethodNotImplemented'));
      expect(
        swift,
        contains('"bad_args"'),
        reason: 'malformed arguments must reply with the documented code',
      );
    });
  });

  group('command line hygiene', () {
    test('the Wi-Fi runner calls networksetup directly without a shell', () {
      final swift = _read(_wifiSwift.single);

      expect(swift, contains('/usr/sbin/networksetup'));
      expect(
        File('/usr/sbin/networksetup').existsSync(),
        isTrue,
        reason: 'the absolute path must exist on macOS',
      );
      expect(swift, isNot(contains('/bin/sh')));
      expect(swift, isNot(contains('"/bin/bash"')));
      expect(swift, isNot(contains('CoreLocation')));
      expect(swift, isNot(contains('CLLocationManager')));
      expect(
        swift,
        contains('terminate()'),
        reason: 'a hung command must be terminated, not awaited forever',
      );
    });

    test('the Wi-Fi adapter never logs an SSID or password', () {
      final dart = _read('lib/platform/wifi_network_service.dart');
      for (final line in dart.split('\n')) {
        final lowered = line.toLowerCase();
        if (!lowered.contains('debugprint(') && !lowered.contains('print(')) {
          continue;
        }
        expect(
          lowered,
          isNot(contains('ssid')),
          reason: 'a log line echoes the SSID: $line',
        );
        expect(
          lowered,
          isNot(contains('password')),
          reason: 'a log line echoes the password: $line',
        );
      }
    });

    test('the native Wi-Fi sources never log an SSID or password value', () {
      final files = _swiftFiles('macos/Runner/Wifi');
      expect(files, isNotEmpty, reason: 'the Wi-Fi sources must exist');

      // Interpolating the value (or passing it as a format argument) would put
      // the credential into a log line; logging a state/outcome enum may not.
      final interpolated = RegExp(
        r'\\\([^)]*\b(ssid|password)\b',
        caseSensitive: false,
      );
      final formatArgument = RegExp(
        r',\s*(ssid|password)\b',
        caseSensitive: false,
      );

      for (final file in files) {
        for (final line in file.readAsStringSync().split('\n')) {
          final lowered = line.toLowerCase();
          if (!lowered.contains('print(') &&
              !lowered.contains('nslog(') &&
              !lowered.contains('os_log')) {
            continue;
          }
          expect(
            interpolated.hasMatch(line),
            isFalse,
            reason: '${file.path} interpolates a credential into a log: $line',
          );
          expect(
            formatArgument.hasMatch(line),
            isFalse,
            reason: '${file.path} logs a credential as an argument: $line',
          );
        }
      }
    });
  });

  group('in-app alert delivery', () {
    test('the alert backend uses a built-in sound and embeds no audio file', () {
      final source = _read(_notificationSwift.single);
      expect(
        source,
        contains('NSSound'),
        reason: 'the alert sound is a system sound, not a bundled asset',
      );

      const audioExtensions = <String>{
        'wav',
        'aiff',
        'aif',
        'mp3',
        'm4a',
        'caf',
        'flac',
      };
      final entries =
          Directory('macos/Runner/Notifications').listSync(recursive: true);
      for (final entry in entries.whereType<File>()) {
        final name = entry.path.split('/').last.toLowerCase();
        final dot = name.lastIndexOf('.');
        final extension = dot < 0 ? '' : name.substring(dot + 1);
        expect(
          audioExtensions,
          isNot(contains(extension)),
          reason: '${entry.path} is an audio asset in the alert backend',
        );
      }
    });
  });

  group('no system notification centre', () {
    test('no native source or native test names the denied API', () {
      final banned = 'UNUser' 'NotificationCenter';
      final files = <File>[
        ..._swiftFiles('macos/Runner'),
        ..._swiftFiles('macos/RunnerTests'),
      ];

      expect(files, isNotEmpty);
      for (final file in files) {
        expect(
          file.readAsStringSync(),
          isNot(contains(banned)),
          reason: '${file.path} must not call the denied notification API',
        );
      }
    });
  });

  group('settings store surface', () {
    test('the store exposes the serialized partial-key update', () {
      final store = _read('lib/state/app_settings_store.dart');

      expect(store, contains('static Future<void> update('));
      expect(store, contains('_listPaneWidthUnset'));
      for (final key in const <String>[
        'systemNotificationsEnabled',
        'notifyRecordingDisconnected',
        'notifyLowBattery',
        'notifyBridgeUnhealthy',
        'notifyTranscriptionDone',
        'notifyInputGuardPaused',
        'alertSoundEnabled',
        'autoRestoreDefaultInput',
        'monitorSleepWhenIdle',
        'autoJoinSoftAp',
        'listPaneWidth',
      ]) {
        expect(store, contains("'$key'"), reason: 'missing settings key $key');
      }
    });
  });

  group('Xcode project registration', () {
    test('both new groups and all four new files are registered', () {
      final project = _read('macos/Runner.xcodeproj/project.pbxproj');

      expect(project, contains('path = Notifications;'));
      expect(project, contains('path = Wifi;'));

      for (final path in _newSwiftFiles) {
        final name = path.split('/').last;
        expect(
          _count(project, '$name in Sources'),
          2,
          reason: '$name needs exactly one build file and one sources phase '
              'entry',
        );
        expect(
          _count(project, 'path = $name;'),
          1,
          reason: '$name needs exactly one file reference',
        );
      }
    });
  });
}
