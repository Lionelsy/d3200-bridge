// Contract for the read-only in-app alert event stream:
//   * one event per successful delivery, carrying the truncated kind/title/body
//     and the instance clock;
//   * nothing is emitted when a gate, dedupe, cancellation, missing copy,
//     failed sink or throwing sink blocks the alert;
//   * a settings read failure falls back to the documented defaults and still
//     delivers and emits;
//   * listener errors/clock errors are contained, and a listener-less instance
//     behaves exactly like before (no caching, no replay, no extra logs).

import 'dart:async';

import 'package:anker_recorder/platform/system_notification.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

/// Records every alert handed to the delivery backend; the switches let a test
/// exercise the failure paths without touching a platform channel.
class _FakeSink implements SystemNotificationSink {
  _FakeSink({this.result = true});

  bool result;
  bool throwOnSend = false;
  bool throwOnSound = false;
  final List<AppNotification> sent = <AppNotification>[];
  final List<bool> soundCalls = <bool>[];

  @override
  Future<bool> send(AppNotification notification) async {
    if (throwOnSend) throw StateError('sink unavailable');
    if (result) sent.add(notification);
    return result;
  }

  @override
  Future<void> setSoundEnabled(bool enabled) async {
    soundCalls.add(enabled);
    if (throwOnSound) throw StateError('sound unavailable');
  }
}

class _BlockingSoundSink extends _FakeSink {
  final Completer<void> soundEntered = Completer<void>();
  final Completer<void> soundRelease = Completer<void>();

  @override
  Future<void> setSoundEnabled(bool enabled) async {
    if (!soundEntered.isCompleted) soundEntered.complete();
    await soundRelease.future;
    await super.setSoundEnabled(enabled);
  }
}

List<String> _captureLogs() {
  final logs = <String>[];
  final original = debugPrint;
  debugPrint = (String? message, {int? wrapWidth}) {
    if (message != null) logs.add(message);
  };
  addTearDown(() => debugPrint = original);
  return logs;
}

Future<void> _flushEvents() => Future<void>.delayed(Duration.zero);

void main() {
  group('successful delivery', () {
    test('emits truncated kind, title, body and the injected clock time', () async {
      final sink = _FakeSink();
      var now = DateTime(2026, 1, 2, 9, 5, 30);
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
        now: () => now,
      );
      final events = <AppNotificationEvent>[];
      final sub = notifications.events.listen(events.add);
      addTearDown(sub.cancel);

      expect(notifications.events.isBroadcast, isTrue);

      await notifications.notify(AppNotificationKind.recordingDisconnected);
      await _flushEvents();
      expect(events, hasLength(1));
      final first = events.single;
      expect(first.kind, AppNotificationKind.recordingDisconnected);
      expect(first.title, '录音已断开');
      expect(first.body, '设备连接中断，本次录音已结束。');
      expect(first.time, now);

      now = DateTime(2026, 1, 2, 9, 6);
      events.clear();
      await notifications.notify(
        AppNotificationKind.lowBattery,
        title: '自定义标题',
        body: '自定义正文',
      );
      await _flushEvents();
      expect(events, hasLength(1));
      expect(events.single.kind, AppNotificationKind.lowBattery);
      expect(events.single.title, '自定义标题');
      expect(events.single.body, '自定义正文');
      expect(events.single.time, now);
    });

    test('event copy is truncated with the same scalar limits as the alert', () async {
      final sink = _FakeSink();
      final now = DateTime(2026, 1, 2, 10, 0);
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
        now: () => now,
      );
      final events = <AppNotificationEvent>[];
      final sub = notifications.events.listen(events.add);
      addTearDown(sub.cancel);

      final longTitle = List.filled(130, '题').join();
      final longBody = List.filled(510, '文').join();
      await notifications.notify(
        AppNotificationKind.lowBattery,
        title: longTitle,
        body: longBody,
      );
      await _flushEvents();

      expect(events, hasLength(1));
      final event = events.single;
      expect(
        event.title.runes.length,
        SystemNotifications.maximumTitleScalars,
      );
      expect(
        event.body.runes.length,
        SystemNotifications.maximumBodyScalars,
      );
      expect(
        event.title,
        String.fromCharCodes(
          longTitle.runes.take(SystemNotifications.maximumTitleScalars),
        ),
      );
      expect(
        event.body,
        String.fromCharCodes(
          longBody.runes.take(SystemNotifications.maximumBodyScalars),
        ),
      );
      expect(sink.sent, hasLength(1));
      expect(sink.sent.single.title, event.title);
      expect(sink.sent.single.body, event.body);
    });

    test('broadcasts to every listener and never replays past events', () async {
      final sink = _FakeSink();
      final now = DateTime(2026, 1, 2, 11, 0);
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
        now: () => now,
      );
      final first = <AppNotificationEvent>[];
      final second = <AppNotificationEvent>[];
      final subFirst = notifications.events.listen(first.add);
      final subSecond = notifications.events.listen(second.add);
      addTearDown(subFirst.cancel);
      addTearDown(subSecond.cancel);

      await notifications.notify(AppNotificationKind.recordingDisconnected);
      await _flushEvents();
      expect(first, hasLength(1));
      expect(second, hasLength(1));

      final late = <AppNotificationEvent>[];
      final subLate = notifications.events.listen(late.add);
      addTearDown(subLate.cancel);
      await _flushEvents();
      expect(late, isEmpty, reason: 'a broadcast stream keeps no backlog');

      await notifications.notify(AppNotificationKind.lowBattery);
      await _flushEvents();
      expect(first, hasLength(2));
      expect(second, hasLength(2));
      expect(late, hasLength(1));
      expect(late.single.kind, AppNotificationKind.lowBattery);
    });

    test('an instance without listeners caches no events', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
        now: () => DateTime(2026, 1, 2, 12, 0),
      );

      await notifications.notify(AppNotificationKind.lowBattery);
      expect(sink.sent, hasLength(1));

      final events = <AppNotificationEvent>[];
      final sub = notifications.events.listen(events.add);
      addTearDown(sub.cancel);
      await _flushEvents();
      expect(events, isEmpty, reason: 'nothing delivered before subscribe is replayed');

      await notifications.notify(AppNotificationKind.recordingDisconnected);
      await _flushEvents();
      expect(events, hasLength(1));
      expect(events.single.kind, AppNotificationKind.recordingDisconnected);
    });
  });

  group('blocked paths emit nothing', () {
    test('master switch off emits nothing and never syncs sound', () async {
      final sink = _FakeSink();
      final logs = _captureLogs();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(systemNotificationsEnabled: false),
        now: () => DateTime(2026, 1, 2, 9, 0),
      );
      final events = <AppNotificationEvent>[];
      final sub = notifications.events.listen(events.add);
      addTearDown(sub.cancel);

      await notifications.notify(AppNotificationKind.lowBattery);
      await _flushEvents();

      expect(events, isEmpty);
      expect(sink.sent, isEmpty);
      expect(sink.soundCalls, isEmpty);
      expect(logs, isEmpty);
    });

    test('category switch off emits nothing for that kind only', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(notifyLowBattery: false),
        now: () => DateTime(2026, 1, 2, 9, 0),
      );
      final events = <AppNotificationEvent>[];
      final sub = notifications.events.listen(events.add);
      addTearDown(sub.cancel);

      await notifications.notify(AppNotificationKind.lowBattery);
      await _flushEvents();
      expect(events, isEmpty);
      expect(sink.sent, isEmpty);

      await notifications.notify(AppNotificationKind.recordingDisconnected);
      await _flushEvents();
      expect(events, hasLength(1));
      expect(events.single.kind, AppNotificationKind.recordingDisconnected);
    });

    test('cancellation before the first await emits nothing', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
        now: () => DateTime(2026, 1, 2, 9, 0),
      );
      final events = <AppNotificationEvent>[];
      final sub = notifications.events.listen(events.add);
      addTearDown(sub.cancel);

      await notifications.notify(
        AppNotificationKind.lowBattery,
        isCancelled: () => true,
      );
      await _flushEvents();

      expect(events, isEmpty);
      expect(sink.soundCalls, isEmpty);
      expect(sink.sent, isEmpty);
    });

    test('cancellation while the sound sync is pending emits nothing', () async {
      final sink = _BlockingSoundSink();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
        now: () => DateTime(2026, 1, 2, 9, 0),
      );
      final events = <AppNotificationEvent>[];
      final sub = notifications.events.listen(events.add);
      addTearDown(sub.cancel);
      var cancelled = false;

      final pending = notifications.notify(
        AppNotificationKind.lowBattery,
        isCancelled: () => cancelled,
      );
      await sink.soundEntered.future.timeout(const Duration(seconds: 1));
      cancelled = true;
      sink.soundRelease.complete();
      await pending.timeout(const Duration(seconds: 1));
      await _flushEvents();

      expect(events, isEmpty);
      expect(sink.sent, isEmpty);
    });

    test('a false cancellation predicate leaves delivery and emission unchanged', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
        now: () => DateTime(2026, 1, 2, 9, 0),
      );
      final events = <AppNotificationEvent>[];
      final sub = notifications.events.listen(events.add);
      addTearDown(sub.cancel);

      await notifications.notify(
        AppNotificationKind.lowBattery,
        isCancelled: () => false,
      );
      await _flushEvents();

      expect(events, hasLength(1));
      expect(sink.sent, hasLength(1));
    });

    test('bridgeUnhealthy dedupe suppresses the second event inside ten minutes', () async {
      final sink = _FakeSink();
      var now = DateTime(2026, 1, 2, 10, 0);
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
        now: () => now,
      );
      final events = <AppNotificationEvent>[];
      final sub = notifications.events.listen(events.add);
      addTearDown(sub.cancel);

      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'engine start failed',
      );
      await _flushEvents();
      expect(events, hasLength(1));
      expect(sink.sent, hasLength(1));

      now = now.add(const Duration(minutes: 5));
      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'engine start failed',
      );
      await _flushEvents();
      expect(events, hasLength(1));
      expect(sink.sent, hasLength(1));

      now = now.add(const Duration(minutes: 5, seconds: 1));
      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'engine start failed',
      );
      await _flushEvents();
      expect(events, hasLength(2));
      expect(sink.sent, hasLength(2));
    });

    test('transcriptionDone gates suppress foreground, missing and short elapsed runs', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
        now: () => DateTime(2026, 1, 2, 10, 0),
      );
      final events = <AppNotificationEvent>[];
      final sub = notifications.events.listen(events.add);
      addTearDown(sub.cancel);

      await notifications.notify(
        AppNotificationKind.transcriptionDone,
        background: false,
        elapsed: const Duration(seconds: 60),
      );
      await notifications.notify(
        AppNotificationKind.transcriptionDone,
        background: true,
      );
      await notifications.notify(
        AppNotificationKind.transcriptionDone,
        background: true,
        elapsed: const Duration(seconds: 30),
      );
      await _flushEvents();
      expect(events, isEmpty);
      expect(sink.sent, isEmpty);

      await notifications.notify(
        AppNotificationKind.transcriptionDone,
        background: true,
        elapsed: const Duration(seconds: 31),
      );
      await _flushEvents();
      expect(events, hasLength(1));
      expect(events.single.kind, AppNotificationKind.transcriptionDone);
      expect(events.single.title, '转写完成');
      expect(sink.sent, hasLength(1));
    });

    test('inputGuardPaused needs both title and body before emitting', () async {
      final sink = _FakeSink();
      final logs = _captureLogs();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
        now: () => DateTime(2026, 1, 2, 10, 0),
      );
      final events = <AppNotificationEvent>[];
      final sub = notifications.events.listen(events.add);
      addTearDown(sub.cancel);

      await notifications.notify(AppNotificationKind.inputGuardPaused);
      await notifications.notify(
        AppNotificationKind.inputGuardPaused,
        title: '已暂停自动守护',
      );
      await notifications.notify(
        AppNotificationKind.inputGuardPaused,
        body: '系统默认输入被其他设备占用',
      );
      await notifications.notify(
        AppNotificationKind.inputGuardPaused,
        title: '   ',
        body: '   ',
      );
      await _flushEvents();
      expect(events, isEmpty);
      expect(sink.sent, isEmpty);
      expect(
        logs.where((line) => line.contains('inputGuardPaused needs title and body')),
        hasLength(4),
      );

      await notifications.notify(
        AppNotificationKind.inputGuardPaused,
        title: '已暂停自动守护',
        body: '系统默认输入被其他设备占用',
      );
      await _flushEvents();
      expect(events, hasLength(1));
      expect(events.single.title, '已暂停自动守护');
      expect(events.single.body, '系统默认输入被其他设备占用');
      expect(sink.sent, hasLength(1));
    });

    test('a sink that reports failure emits nothing and logs only the kind', () async {
      final sink = _FakeSink(result: false);
      final logs = _captureLogs();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
        now: () => DateTime(2026, 1, 2, 10, 0),
      );
      final events = <AppNotificationEvent>[];
      final sub = notifications.events.listen(events.add);
      addTearDown(sub.cancel);

      await notifications.notify(
        AppNotificationKind.lowBattery,
        title: 'secret title',
        body: 'secret body',
      );
      await _flushEvents();

      expect(events, isEmpty);
      expect(sink.sent, isEmpty);
      expect(
        logs.where((line) => line.contains('[Notifications] lowBattery not delivered')),
        hasLength(1),
      );
      for (final line in logs) {
        expect(line, isNot(contains('secret title')));
        expect(line, isNot(contains('secret body')));
      }
    });

    test('a throwing sink emits nothing and never throws', () async {
      final sink = _FakeSink()..throwOnSend = true;
      final logs = _captureLogs();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
        now: () => DateTime(2026, 1, 2, 10, 0),
      );
      final events = <AppNotificationEvent>[];
      final sub = notifications.events.listen(events.add);
      addTearDown(sub.cancel);

      await notifications.notify(AppNotificationKind.recordingDisconnected);
      await _flushEvents();

      expect(events, isEmpty);
      expect(sink.sent, isEmpty);
      expect(
        logs.where((line) => line.contains('not delivered')),
        hasLength(1),
      );
    });

    test('a failing sound sync still delivers and emits', () async {
      final sink = _FakeSink()..throwOnSound = true;
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
        now: () => DateTime(2026, 1, 2, 10, 0),
      );
      final events = <AppNotificationEvent>[];
      final sub = notifications.events.listen(events.add);
      addTearDown(sub.cancel);

      await notifications.notify(AppNotificationKind.lowBattery);
      await _flushEvents();

      expect(sink.sent, hasLength(1));
      expect(events, hasLength(1));
      expect(events.single.kind, AppNotificationKind.lowBattery);
    });
  });

  group('failure handling', () {
    test('a failing settings read falls back to defaults and still emits', () async {
      final sink = _FakeSink();
      final logs = _captureLogs();
      final now = DateTime(2026, 1, 2, 10, 0);
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => throw StateError('settings unavailable'),
        now: () => now,
      );
      final events = <AppNotificationEvent>[];
      final sub = notifications.events.listen(events.add);
      addTearDown(sub.cancel);

      await notifications.notify(AppNotificationKind.lowBattery);
      await _flushEvents();

      expect(sink.sent, hasLength(1));
      expect(events, hasLength(1));
      expect(events.single.kind, AppNotificationKind.lowBattery);
      expect(events.single.title, '录音豆电量低');
      expect(events.single.body, '请尽快充电，避免录音中断。');
      expect(events.single.time, now);
      expect(
        logs.where((line) => line.contains('settings read failed')),
        hasLength(1),
      );
      expect(
        logs.any((line) => line.contains('lowBattery failed')),
        isFalse,
      );
    });

    test('a throwing clock during emission is swallowed without changing notify', () async {
      final sink = _FakeSink();
      final logs = _captureLogs();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(),
        now: () => throw StateError('clock'),
      );
      final events = <AppNotificationEvent>[];
      final sub = notifications.events.listen(events.add);
      addTearDown(sub.cancel);

      await notifications.notify(AppNotificationKind.lowBattery);
      await _flushEvents();

      expect(sink.sent, hasLength(1));
      expect(events, isEmpty);
      expect(logs, isEmpty);
    });

    test('listener presence does not change sink, sound or log behaviour', () async {
      final logs = _captureLogs();

      Future<({
        List<(AppNotificationKind, String, String)> sent,
        List<bool> soundCalls,
        List<String> logs,
        List<AppNotificationEvent> events,
      })> run({required bool withListener}) async {
        logs.clear();
        final sink = _FakeSink();
        final now = DateTime(2026, 1, 2, 10, 0);
        final notifications = SystemNotifications.test(
          sink: sink,
          settings: () => const AppSettings(),
          now: () => now,
        );
        final events = <AppNotificationEvent>[];
        final sub = withListener
            ? notifications.events.listen(events.add)
            : null;

        await notifications.notify(AppNotificationKind.recordingDisconnected);
        await notifications.notify(
          AppNotificationKind.lowBattery,
          title: '标题',
          body: '正文',
        );
        await _flushEvents();
        await sub?.cancel();
        return (
          sent: sink.sent
              .map((n) => (n.kind, n.title, n.body))
              .toList(growable: false),
          soundCalls: List<bool>.of(sink.soundCalls),
          logs: List<String>.of(logs),
          events: List<AppNotificationEvent>.of(events),
        );
      }

      final without = await run(withListener: false);
      final withListener = await run(withListener: true);

      expect(without.events, isEmpty);
      expect(withListener.events, hasLength(2));
      expect(withListener.sent, without.sent);
      expect(withListener.soundCalls, without.soundCalls);
      expect(withListener.logs, without.logs);
      expect(without.logs, isEmpty);
      expect(without.sent, hasLength(2));
      expect(without.soundCalls, hasLength(1));
    });
  });
}
