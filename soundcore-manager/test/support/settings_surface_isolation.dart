import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'notification_isolation.dart';

const MethodChannel _wifiChannel = MethodChannel('soundcore/wifi');

/// Installs the isolated notification instance and a safe Wi-Fi capability
/// answer for any test that mounts `SettingsScreen`, `AppShell` or
/// `SoundcoreManagerApp`.
///
/// The settings page probes `SystemNotifications.instance.ensureLoaded()` and
/// `WifiNetworkService.instance.canAutoJoin`. Neither may reach the real
/// process-wide state: the first is replaced by a test instance that only
/// writes into [sink], and the second answers "unsupported" synchronously so
/// no real `networksetup` query runs and no 20 s capability timeout timer is
/// left behind in a `FakeAsync` widget test.
RecordingNotificationSink installSettingsSurfaceIsolation({
  RecordingNotificationSink? sink,
  AppSettings settings = const AppSettings(),
}) {
  TestWidgetsFlutterBinding.ensureInitialized();
  final recording = installNotificationIsolation(
    sink: sink,
    settings: settings,
  );
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_wifiChannel, (call) async {
        if (call.method == 'capability') {
          return <String, Object?>{
            'supported': false,
            'poweredOn': false,
            'ssidState': 'unknown',
          };
        }
        return null;
      });
  return recording;
}

/// Removes everything [installSettingsSurfaceIsolation] installed.
void clearSettingsSurfaceIsolation() {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_wifiChannel, null);
  clearNotificationIsolation();
}
