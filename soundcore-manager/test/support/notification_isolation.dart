import 'package:anker_recorder/platform/system_notification.dart';
import 'package:anker_recorder/state/app_settings_store.dart';

/// Records every alert handed to the native sink in a test.
class RecordingNotificationSink implements SystemNotificationSink {
  RecordingNotificationSink({this.deliver = true});

  /// When false, [send] reports failure without recording in [sent].
  bool deliver;

  final List<AppNotification> sent = <AppNotification>[];
  final List<bool> soundCalls = <bool>[];
  final List<AppNotification> attempted = <AppNotification>[];

  @override
  Future<bool> send(AppNotification notification) async {
    attempted.add(notification);
    if (!deliver) return false;
    sent.add(notification);
    return true;
  }

  @override
  Future<void> setSoundEnabled(bool enabled) async {
    soundCalls.add(enabled);
  }

  void clear() {
    sent.clear();
    attempted.clear();
    soundCalls.clear();
  }

  List<AppNotificationKind> get kinds => sent
      .map((notification) => notification.kind)
      .toList(growable: false);
}

AppSettings _activeSettings = const AppSettings();

/// Installs an isolated notification instance backed by [sink].
///
/// Call this in `setUp` and [clearNotificationIsolation] in `tearDown` so a
/// controller test never touches the native notification channel.
RecordingNotificationSink installNotificationIsolation({
  RecordingNotificationSink? sink,
  AppSettings settings = const AppSettings(),
}) {
  final recording = sink ?? RecordingNotificationSink();
  _activeSettings = settings;
  SystemNotifications.debugOverrideInstance(
    SystemNotifications.test(
      sink: recording,
      settings: () => _activeSettings,
    ),
  );
  return recording;
}

/// Installs an isolated notification instance with a mutable settings source.
RecordingNotificationSink installNotificationIsolationWithSettings(
  AppSettings Function() settings, {
  RecordingNotificationSink? sink,
}) {
  final recording = sink ?? RecordingNotificationSink();
  SystemNotifications.debugOverrideInstance(
    SystemNotifications.test(sink: recording, settings: settings),
  );
  return recording;
}

/// Removes the isolated notification instance installed for this test.
void clearNotificationIsolation() {
  _activeSettings = const AppSettings();
  SystemNotifications.debugOverrideInstance(null);
}

/// Handy for assertions that only need to wait until an alert lands.
Future<void> waitForNotification(
  RecordingNotificationSink sink,
  int count, {
  Duration timeout = const Duration(seconds: 2),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (sink.sent.length < count) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError(
        'timed out waiting for $count notifications; got ${sink.sent.length}',
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}
