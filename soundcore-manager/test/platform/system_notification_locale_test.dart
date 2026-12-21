import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/system_notification.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;

class _RecordingSink extends SystemNotificationSink {
  final List<AppNotification> sent = <AppNotification>[];

  @override
  Future<bool> send(AppNotification notification) async {
    sent.add(notification);
    return true;
  }
}

Future<void> _notifyDefaults(SystemNotifications notifications) async {
  await notifications.notify(AppNotificationKind.recordingDisconnected);
  await notifications.notify(AppNotificationKind.lowBattery);
  await notifications.notify(AppNotificationKind.bridgeUnhealthy);
  await notifications.notify(
    AppNotificationKind.transcriptionDone,
    background: true,
    elapsed: const Duration(seconds: 31),
  );
}

void _expectDefaultCopy(
  List<AppNotification> sent,
  AppLocalizations l,
) {
  expect(sent, hasLength(4));
  expect(sent[0].title, l.noticeRecordingDisconnectedTitle);
  expect(sent[0].body, l.noticeRecordingDisconnectedBody);
  expect(sent[1].title, l.noticeLowBatteryTitle);
  expect(sent[1].body, l.noticeLowBatteryBody);
  expect(sent[2].title, l.noticeBridgeUnhealthyTitle);
  expect(sent[2].body, l.noticeBridgeUnhealthyBody);
  expect(sent[3].title, l.noticeTranscriptionDoneTitle);
  expect(sent[3].body, l.noticeTranscriptionDoneBody);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  setUp(() => AppL10n.apply(const Locale('zh')));
  tearDown(() => AppL10n.apply(const Locale('zh')));

  test('Chinese defaults stay unchanged', () async {
    final sink = _RecordingSink();
    final notifications = SystemNotifications.test(sink: sink);

    await _notifyDefaults(notifications);
    _expectDefaultCopy(sink.sent, zh);
  });

  test('default copy resolves in English at notify time', () async {
    final sink = _RecordingSink();
    final notifications = SystemNotifications.test(sink: sink);

    AppL10n.apply(const Locale('en'));
    await _notifyDefaults(notifications);
    _expectDefaultCopy(sink.sent, en);
  });

  test('inputGuardPaused still requires caller-provided title and body', () async {
    final sink = _RecordingSink();
    final notifications = SystemNotifications.test(sink: sink);

    AppL10n.apply(const Locale('en'));
    await notifications.notify(
      AppNotificationKind.inputGuardPaused,
      title: 'Guard paused',
      body: 'Wait 60 s',
    );
    expect(sink.sent, hasLength(1));
    expect(sink.sent.single.title, 'Guard paused');
    expect(sink.sent.single.body, 'Wait 60 s');

    await notifications.notify(AppNotificationKind.inputGuardPaused);
    await notifications.notify(
      AppNotificationKind.inputGuardPaused,
      title: 'Title only',
    );
    expect(sink.sent, hasLength(1));
  });
}
