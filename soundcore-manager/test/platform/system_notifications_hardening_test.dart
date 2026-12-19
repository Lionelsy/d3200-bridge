// Hardening coverage for SystemNotifications: the production singleton read
// path against a real settings file override, sink identity sound sync,
// master/category gate order, blank default copy, synchronous sound errors,
// and the bridge failure dedupe window.

import 'dart:io';

import 'package:anker_recorder/platform/system_notification.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/asr_fakes.dart' show waitUntil;

class _Sink implements SystemNotificationSink {
  final List<AppNotification> sent = <AppNotification>[];
  final List<bool> soundCalls = <bool>[];

  @override
  Future<bool> send(AppNotification notification) async {
    sent.add(notification);
    return true;
  }

  @override
  Future<void> setSoundEnabled(bool enabled) async {
    soundCalls.add(enabled);
  }
}

class _SyncThrowSoundSink extends _Sink {
  _SyncThrowSoundSink({this.throwSync = true});

  final bool throwSync;

  @override
  Future<void> setSoundEnabled(bool enabled) {
    soundCalls.add(enabled);
    if (throwSync) throw StateError('synchronous sound push failure');
    return Future<void>.value();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late File settingsFile;

  setUp(() async {
    await AppSettingsStore.debugDrainPendingWrites();
    tempDir = Directory.systemTemp.createTempSync('anker_notify_hardening_');
    settingsFile = File(p.join(tempDir.path, 'app_settings.json'));
    AppSettingsStore.debugFileOverride = settingsFile;
    SystemNotifications.overrideSink(null);
  });

  tearDown(() async {
    SystemNotifications.overrideSink(null);
    await AppSettingsStore.debugDrainPendingWrites();
    AppSettingsStore.debugFileOverride = null;
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('production singleton follows disk master, category and sound switches on the next notify', () async {
    await AppSettingsStore.save(
      const AppSettings(
        systemNotificationsEnabled: true,
        notifyLowBattery: true,
        alertSoundEnabled: true,
      ),
      strict: true,
    );
    final sink = _Sink();
    SystemNotifications.overrideSink(sink);
    final events = <AppNotificationEvent>[];
    final sub = SystemNotifications.instance.events.listen(events.add);
    addTearDown(sub.cancel);

    await SystemNotifications.instance.notify(
      AppNotificationKind.lowBattery,
      title: '电量一',
      body: '正文一',
    );
    expect(sink.soundCalls, <bool>[true]);
    expect(sink.sent, hasLength(1));
    expect(sink.sent.single.title, '电量一');
    await waitUntil(() => events.length == 1, reason: 'first event delivered');
    expect(events.single.body, '正文一');

    // Master off: no send, no sound push, no event.
    await AppSettingsStore.update(
      (s) => s.copyWith(
        systemNotificationsEnabled: false,
        alertSoundEnabled: false,
      ),
      strict: true,
    );
    await SystemNotifications.instance.notify(
      AppNotificationKind.lowBattery,
      title: '主开关关闭',
      body: '不应出现',
    );
    await Future<void>.delayed(Duration.zero);
    expect(sink.sent, hasLength(1));
    expect(sink.soundCalls, <bool>[true]);
    expect(events, hasLength(1));

    // Master on but this category off: sound sync still happens, no send/event.
    await AppSettingsStore.update(
      (s) => s.copyWith(
        systemNotificationsEnabled: true,
        notifyLowBattery: false,
        alertSoundEnabled: false,
      ),
      strict: true,
    );
    await SystemNotifications.instance.notify(
      AppNotificationKind.lowBattery,
      title: '分类关闭',
      body: '不应出现',
    );
    await Future<void>.delayed(Duration.zero);
    expect(sink.soundCalls, <bool>[true, false]);
    expect(sink.sent, hasLength(1));
    expect(events, hasLength(1));

    // Category and sound re-enabled: next notify delivers and re-syncs sound.
    await AppSettingsStore.update(
      (s) => s.copyWith(
        systemNotificationsEnabled: true,
        notifyLowBattery: true,
        alertSoundEnabled: true,
      ),
      strict: true,
    );
    await SystemNotifications.instance.notify(
      AppNotificationKind.lowBattery,
      title: '恢复',
      body: '恢复正文',
    );
    expect(sink.soundCalls, <bool>[true, false, true]);
    expect(sink.sent, hasLength(2));
    expect(sink.sent.last.title, '恢复');
    await waitUntil(() => events.length == 2, reason: 'second event delivered');
    expect(events.last.body, '恢复正文');
  });

  test('switching sink A to B and back to A re-syncs sound once per sink identity', () async {
    await AppSettingsStore.save(
      const AppSettings(
        systemNotificationsEnabled: true,
        notifyLowBattery: true,
        alertSoundEnabled: true,
      ),
      strict: true,
    );
    final a = _Sink();
    final b = _Sink();

    SystemNotifications.overrideSink(a);
    await SystemNotifications.instance.notify(
      AppNotificationKind.lowBattery,
      title: '一',
      body: '正文',
    );
    await SystemNotifications.instance.notify(
      AppNotificationKind.lowBattery,
      title: '二',
      body: '正文',
    );
    expect(a.soundCalls, <bool>[true]);
    expect(a.sent, hasLength(2));

    SystemNotifications.overrideSink(b);
    await SystemNotifications.instance.notify(
      AppNotificationKind.lowBattery,
      title: '三',
      body: '正文',
    );
    expect(b.soundCalls, <bool>[true]);
    expect(b.sent, hasLength(1));
    expect(a.sent, hasLength(2));

    SystemNotifications.overrideSink(a);
    await SystemNotifications.instance.notify(
      AppNotificationKind.lowBattery,
      title: '四',
      body: '正文',
    );
    expect(a.soundCalls, <bool>[true, true]);
    expect(a.sent, hasLength(3));
    expect(b.sent, hasLength(1));

    await SystemNotifications.instance.notify(
      AppNotificationKind.lowBattery,
      title: '五',
      body: '正文',
    );
    expect(a.soundCalls, <bool>[true, true]);
    expect(a.sent, hasLength(4));
  });

  test('master off suppresses sound sync and re-enabling pushes the latest value once', () async {
    await AppSettingsStore.save(
      const AppSettings(
        systemNotificationsEnabled: false,
        notifyLowBattery: true,
        alertSoundEnabled: false,
      ),
      strict: true,
    );
    final sink = _Sink();
    SystemNotifications.overrideSink(sink);
    final events = <AppNotificationEvent>[];
    final sub = SystemNotifications.instance.events.listen(events.add);
    addTearDown(sub.cancel);

    await SystemNotifications.instance.notify(
      AppNotificationKind.lowBattery,
      title: '静音一',
      body: '正文',
    );
    await SystemNotifications.instance.notify(
      AppNotificationKind.lowBattery,
      title: '静音二',
      body: '正文',
    );
    await Future<void>.delayed(Duration.zero);
    expect(sink.soundCalls, isEmpty);
    expect(sink.sent, isEmpty);
    expect(events, isEmpty);

    // Re-enable master with alert sound still off: first alert pushes false once.
    await AppSettingsStore.update(
      (s) => s.copyWith(systemNotificationsEnabled: true),
      strict: true,
    );
    await SystemNotifications.instance.notify(
      AppNotificationKind.lowBattery,
      title: '开启一',
      body: '正文',
    );
    expect(sink.soundCalls, <bool>[false]);
    expect(sink.sent, hasLength(1));
    await waitUntil(() => events.length == 1, reason: 'first audible event');

    await SystemNotifications.instance.notify(
      AppNotificationKind.lowBattery,
      title: '开启二',
      body: '正文',
    );
    expect(sink.soundCalls, <bool>[false]);
    expect(sink.sent, hasLength(2));

    await AppSettingsStore.update(
      (s) => s.copyWith(alertSoundEnabled: true),
      strict: true,
    );
    await SystemNotifications.instance.notify(
      AppNotificationKind.lowBattery,
      title: '开启三',
      body: '正文',
    );
    expect(sink.soundCalls, <bool>[false, true]);
    expect(sink.sent, hasLength(3));
  });

  test('blank title and body fall back to the kind default copy', () async {
    final sink = _Sink();
    final notifications = SystemNotifications.test(sink: sink);
    const expected = <AppNotificationKind, (String, String)>{
      AppNotificationKind.recordingDisconnected: (
        '录音已断开',
        '设备连接中断，本次录音已结束。',
      ),
      AppNotificationKind.lowBattery: ('录音豆电量低', '请尽快充电，避免录音中断。'),
      AppNotificationKind.bridgeUnhealthy: (
        '桥接未就绪',
        '虚拟麦克风暂时无法送出声音，请打开设置查看原因。',
      ),
      AppNotificationKind.transcriptionDone: (
        '转写完成',
        '后台转写已生成结果，可在本地库查看。',
      ),
    };

    for (final entry in expected.entries) {
      await notifications.notify(
        entry.key,
        title: '   ',
        body: '\t \n ',
        reason: 'blank-copy-check',
        background: entry.key == AppNotificationKind.transcriptionDone,
        elapsed: entry.key == AppNotificationKind.transcriptionDone
            ? const Duration(seconds: 31)
            : null,
      );
      final delivered = sink.sent.last;
      expect(delivered.kind, entry.key);
      expect(delivered.title, entry.value.$1);
      expect(delivered.body, entry.value.$2);
    }
    expect(sink.sent, hasLength(expected.length));
  });

  test('synchronous sound failure does not block send and is not retried until value or sink changes', () async {
    SystemNotifications.overrideSink(null);
    var soundEnabled = true;
    final first = _SyncThrowSoundSink();
    final notifications = SystemNotifications.test(
      sink: first,
      settings: () => AppSettings(
        systemNotificationsEnabled: true,
        notifyLowBattery: true,
        notifyRecordingDisconnected: true,
        alertSoundEnabled: soundEnabled,
      ),
    );

    await notifications.notify(
      AppNotificationKind.lowBattery,
      title: '一',
      body: '正文',
    );
    expect(first.soundCalls, <bool>[true]);
    expect(first.sent, hasLength(1), reason: 'send must run despite sound throw');

    await notifications.notify(
      AppNotificationKind.lowBattery,
      title: '二',
      body: '正文',
    );
    expect(
      first.soundCalls,
      <bool>[true],
      reason: 'the recorded value prevents a retry on the same sink',
    );
    expect(first.sent, hasLength(2));

    soundEnabled = false;
    await notifications.notify(
      AppNotificationKind.lowBattery,
      title: '三',
      body: '正文',
    );
    expect(first.soundCalls, <bool>[true, false]);
    expect(first.sent, hasLength(3));

    final second = _SyncThrowSoundSink(throwSync: false);
    SystemNotifications.overrideSink(second);
    await notifications.notify(
      AppNotificationKind.lowBattery,
      title: '四',
      body: '正文',
    );
    expect(first.soundCalls, <bool>[true, false]);
    expect(second.soundCalls, <bool>[false]);
    expect(second.sent, hasLength(1));
    expect(first.sent, hasLength(3));
  });

  test('bridge failure dedupe covers the window boundary and independent reasons', () async {
    expect(
      SystemNotifications.bridgeUnhealthyWindow,
      const Duration(minutes: 10),
    );
    var now = DateTime(2026, 3, 1, 12);
    final sink = _Sink();
    final notifications = SystemNotifications.test(
      sink: sink,
      now: () => now,
    );

    await notifications.notify(
      AppNotificationKind.bridgeUnhealthy,
      reason: 'helper exited',
    );
    expect(sink.sent, hasLength(1));

    now = now.add(const Duration(minutes: 9, seconds: 59));
    await notifications.notify(
      AppNotificationKind.bridgeUnhealthy,
      reason: 'helper exited',
    );
    expect(sink.sent, hasLength(1), reason: 'inside the ten minute window');

    now = now.add(const Duration(seconds: 1));
    await notifications.notify(
      AppNotificationKind.bridgeUnhealthy,
      reason: 'helper exited',
    );
    expect(sink.sent, hasLength(2), reason: 'window boundary re-arms');

    now = now.add(const Duration(seconds: 1));
    await notifications.notify(
      AppNotificationKind.bridgeUnhealthy,
      reason: 'engine start failed',
    );
    expect(sink.sent, hasLength(3), reason: 'a different reason is independent');
    await notifications.notify(
      AppNotificationKind.bridgeUnhealthy,
      reason: 'engine start failed',
    );
    expect(sink.sent, hasLength(3));

    now = now.add(const Duration(minutes: 10));
    await notifications.notify(
      AppNotificationKind.bridgeUnhealthy,
      reason: 'engine start failed',
    );
    expect(sink.sent, hasLength(4));
  });
}
