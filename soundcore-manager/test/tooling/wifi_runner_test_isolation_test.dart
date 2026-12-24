import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Source-level invariants protecting the app-hosted RunnerTests and the
/// offline gate from touching the developer's real Wi-Fi state.
void main() {
  final windowSource = File(
    'macos/Runner/MainFlutterWindow.swift',
  ).readAsStringSync();
  final channelSource = File(
    'macos/Runner/Wifi/WifiNetworkChannel.swift',
  ).readAsStringSync();
  final nativeTests = File(
    'macos/RunnerTests/WifiNetworkCommandTests.swift',
  ).readAsStringSync();
  final verificationDoc = File(
    '../docs/contributing/verification.md',
  ).readAsStringSync();

  test('MainFlutterWindow injects no-op Wi-Fi backends under XCTest', () {
    expect(windowSource, contains('XCTestConfigurationFilePath'));
    expect(windowSource, contains('static var isRunningUnderXCTest'));
    expect(
      windowSource,
      contains('private let wifiChannel = MainFlutterWindow.makeDefaultWifiChannel()'),
      reason: 'the channel must go through the XCTest-aware factory',
    );
    expect(
      windowSource,
      isNot(contains('private let wifiChannel = WifiNetworkChannel(wifi: CoreWLANWiFiManager())')),
      reason: 'direct CoreWLAN construction would run in the test host',
    );
    expect(
      windowSource,
      contains('isRunningUnderXCTest ? DisabledWiFiManager() : CoreWLANWiFiManager()'),
    );
    expect(
      windowSource,
      contains('isRunningUnderXCTest ? DisabledWifiCommandRunner() : WifiCommandRunner()'),
    );
  });

  test('no-op Wi-Fi backends fail closed without spawning commands', () {
    expect(channelSource, contains('final class DisabledWiFiManager'));
    expect(channelSource, contains('final class DisabledWifiCommandRunner'));
    final disabledRunner = channelSource.substring(
      channelSource.indexOf('final class DisabledWifiCommandRunner'),
      channelSource.indexOf('/// Pure parsing'),
    );
    expect(disabledRunner, contains('launchFailed: true'));
    expect(
      disabledRunner,
      isNot(contains('process.run()')),
      reason: 'the disabled runner must never launch networksetup',
    );
  });

  test('RunnerTests assert the app-hosted Wi-Fi guard', () {
    expect(
      nativeTests,
      contains('testAppHostedRunnerTestsUseDisabledWifiAndCommandRunner'),
    );
    expect(nativeTests, contains('MainFlutterWindow.isRunningUnderXCTest'));
  });


  test('Dart join waits stay at or above the native total deadline', () {
    final native = RegExp(
      r'static let defaultJoinTimeout: TimeInterval = (\d+)',
    ).firstMatch(channelSource);
    final service = RegExp(
      r'joinTimeout = const Duration\(seconds: (\d+)\)',
    ).firstMatch(File('lib/platform/wifi_network_service.dart').readAsStringSync());
    final export = RegExp(
      r'autoJoinTimeout = const Duration\(seconds: (\d+)\)',
    ).firstMatch(File('lib/wifi/wifi_export_service.dart').readAsStringSync());
    expect(native, isNotNull);
    expect(service, isNotNull);
    expect(export, isNotNull);
    final nativeSeconds = int.parse(native!.group(1)!);
    expect(int.parse(service!.group(1)!), greaterThanOrEqualTo(nativeSeconds));
    expect(int.parse(export!.group(1)!), greaterThanOrEqualTo(nativeSeconds));
  });

  test('verification guide isolates HOME for app-hosted RunnerTests', () {
    final start = verificationDoc.indexOf('## 3. GUI 门禁');
    final end = verificationDoc.indexOf('## 4. 硬件门禁');
    expect(start, greaterThanOrEqualTo(0));
    expect(end, greaterThan(start));
    final stage = verificationDoc.substring(start, end);
    expect(stage, contains('RUNNER_HOME='));
    expect(stage, contains(r'HOME="$RUNNER_HOME"'));
    expect(stage, contains(r'CFFIXED_USER_HOME="$RUNNER_HOME"'));
    expect(stage, contains('xcodebuild test'));
  });
}
