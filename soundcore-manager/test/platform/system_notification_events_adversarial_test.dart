// Adversarial cases for the read-only in-app alert event stream.
//
// The standard contract tests check each gate once. This file drives hostile
// timings around that stream: an emission that must wait until the sink
// confirms delivery, a clock that advances while the send is in flight, a
// concurrent bridge failure that must stay one event, cancellation flipping
// during the sound sync, cancelled bridge failures that must not consume the
// dedupe window, surrogate-boundary truncation, a settings resolver that
// changes between muted and failing, listeners that cancel mid-broadcast,
// a clock that throws only once, and listener/no-listener log equality across
// mixed outcomes.

import 'dart:async';

import 'package:anker_recorder/platform/system_notification.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

class _Sink implements SystemNotificationSink {
  bool result = true;
  Object? sendError;
  Object? soundError;
  Completer<void>? sendEntered;
  Completer<void>? sendGate;
  Completer<void>? soundEntered;
  Completer<void>? soundGate;

  final List<AppNotification> attempts = <AppNotification>[];
  final List<AppNotification> sent = <AppNotification>[];
  final List<bool> soundCalls = <bool>[];

  @override
  Future<bool> send(AppNotification notification) async {
    attempts.add(notification);
    if (sendEntered != null && !sendEntered!.isCompleted) {
      sendEntered!.complete();
    }
    final gate = sendGate;
    if (gate != null) await gate.future;
    final error = sendError;
    if (error != null) throw error;
    if (result) sent.add(notification);
    return result;
  }

  @override
  Future<void> setSoundEnabled(bool enabled) async {
    soundCalls.add(enabled);
    if (soundEntered != null && !soundEntered!.isCompleted) {
      soundEntered!.complete();
    }
    final gate = soundGate;
    if (gate != null) await gate.future;
    final error = soundError;
    if (error != null) throw error;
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

Future<void> _flushEvents() async {
  for (var i = 0; i < 4; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<void> _until(bool Function() condition, String description) async {
  for (var i = 0; i < 400; i++) {
    if (condition()) return;
    await Future<void>.delayed(Duration.zero);
  }
  fail('timed out waiting for $description');
}

String _repeat(String value, int count) =>
    List<String>.filled(count, value).join();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('no event is emitted until the sink confirms delivery', () async {
    final sink = _Sink()..sendGate = Completer<void>();
    final now = DateTime(2026, 1, 2, 9, 5);
    final notifications = SystemNotifications.test(
      sink: sink,
      settings: () => const AppSettings(),
      now: () => now,
    );
    final events = <AppNotificationEvent>[];
    final sub = notifications.events.listen(events.add);
    addTearDown(sub.cancel);

    final pending = notifications.notify(
      AppNotificationKind.lowBattery,
      title: '等待投递',
      body: '等待正文',
    );
    await _until(() => sink.attempts.isNotEmpty, 'the sink to receive the alert');
    await _flushEvents();
    expect(sink.sent, isEmpty);
    expect(
      events,
      isEmpty,
      reason: 'an in-flight send must not emit before confirmation',
    );

    sink.sendGate!.complete();
    await pending;
    await _flushEvents();
    expect(sink.sent, hasLength(1));
    expect(events, hasLength(1));
    expect(events.single.kind, AppNotificationKind.lowBattery);
    expect(events.single.title, '等待投递');
    expect(events.single.body, '等待正文');
    expect(events.single.time, now);
  });

  test('event time is read when delivery completes, not when notify starts', () async {
    final sink = _Sink()..sendGate = Completer<void>();
    var now = DateTime(2026, 1, 2, 9, 5);
    final notifications = SystemNotifications.test(
      sink: sink,
      settings: () => const AppSettings(),
      now: () => now,
    );
    final events = <AppNotificationEvent>[];
    final sub = notifications.events.listen(events.add);
    addTearDown(sub.cancel);

    final pending = notifications.notify(AppNotificationKind.lowBattery);
    await _until(() => sink.attempts.isNotEmpty, 'send to start');
    now = DateTime(2026, 1, 2, 9, 6);
    sink.sendGate!.complete();
    await pending;
    await _flushEvents();

    expect(events, hasLength(1));
    expect(events.single.time, DateTime(2026, 1, 2, 9, 6));
  });

  test('concurrent identical bridge failures deliver and emit once', () async {
    final sink = _Sink()..sendGate = Completer<void>();
    final now = DateTime(2026, 1, 2, 9, 10);
    final notifications = SystemNotifications.test(
      sink: sink,
      settings: () => const AppSettings(),
      now: () => now,
    );
    final events = <AppNotificationEvent>[];
    final sub = notifications.events.listen(events.add);
    addTearDown(sub.cancel);

    final first = notifications.notify(
      AppNotificationKind.bridgeUnhealthy,
      reason: 'helper exited',
    );
    await _until(() => sink.attempts.isNotEmpty, 'first bridge send');
    final second = notifications.notify(
      AppNotificationKind.bridgeUnhealthy,
      reason: 'helper exited',
    );
    await _flushEvents();
    expect(sink.attempts, hasLength(1));
    expect(events, isEmpty);

    sink.sendGate!.complete();
    await Future.wait(<Future<void>>[first, second]);
    await _flushEvents();
    expect(sink.sent, hasLength(1));
    expect(events, hasLength(1));
    expect(events.single.kind, AppNotificationKind.bridgeUnhealthy);
    expect(events.single.title, '桥接未就绪');
  });

  test('a cancelled bridge failure does not consume the dedupe window', () async {
    final sink = _Sink();
    final now = DateTime(2026, 1, 2, 9, 30);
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
      reason: 'helper exited',
      isCancelled: () => true,
    );
    await _flushEvents();
    expect(sink.attempts, isEmpty);
    expect(events, isEmpty);

    await notifications.notify(
      AppNotificationKind.bridgeUnhealthy,
      reason: 'helper exited',
    );
    await _flushEvents();
    expect(sink.attempts, hasLength(1));
    expect(sink.sent, hasLength(1));
    expect(events, hasLength(1));
    expect(events.single.kind, AppNotificationKind.bridgeUnhealthy);
  });

  test('a cancellation that turns true after the sound sync emits nothing', () async {
    final sink = _Sink();
    final now = DateTime(2026, 1, 2, 9, 40);
    final notifications = SystemNotifications.test(
      sink: sink,
      settings: () => const AppSettings(),
      now: () => now,
    );
    final events = <AppNotificationEvent>[];
    final sub = notifications.events.listen(events.add);
    addTearDown(sub.cancel);

    var checks = 0;
    await notifications.notify(
      AppNotificationKind.lowBattery,
      isCancelled: () {
        checks++;
        return checks >= 2;
      },
    );
    await _flushEvents();

    expect(checks, greaterThanOrEqualTo(2));
    expect(sink.attempts, isEmpty);
    expect(sink.sent, isEmpty);
    expect(events, isEmpty);
  });

  test('event copy truncates on scalar boundaries without lone surrogates', () async {
    final sink = _Sink();
    final now = DateTime(2026, 1, 2, 10, 0);
    final notifications = SystemNotifications.test(
      sink: sink,
      settings: () => const AppSettings(),
      now: () => now,
    );
    final events = <AppNotificationEvent>[];
    final sub = notifications.events.listen(events.add);
    addTearDown(sub.cancel);

    // The cut falls inside the surrogate pair when measured in UTF-16 units
    // instead of Unicode scalars.
    final title = '${_repeat('a', 119)}😀z';
    final body = '${_repeat('b', 499)}😀z';
    await notifications.notify(
      AppNotificationKind.lowBattery,
      title: title,
      body: body,
    );
    await _flushEvents();

    expect(events, hasLength(1));
    final event = events.single;
    expect(event.title, '${_repeat('a', 119)}😀');
    expect(event.body, '${_repeat('b', 499)}😀');
    expect(event.title.runes.length, SystemNotifications.maximumTitleScalars);
    expect(event.body.runes.length, SystemNotifications.maximumBodyScalars);
    for (final copy in <String>[event.title, event.body]) {
      expect(copy, isNot(contains('\uFFFD')));
      expect(
        copy.runes.any((rune) => rune >= 0xD800 && rune <= 0xDFFF),
        isFalse,
      );
    }
    expect(sink.sent, hasLength(1));
    expect(sink.sent.single.title, event.title);
    expect(sink.sent.single.body, event.body);
  });

  test(
    'a settings read that starts failing after a mute falls back to defaults and emits',
    () async {
      final sink = _Sink();
      final logs = _captureLogs();
      var failing = false;
      final now = DateTime(2026, 1, 2, 10, 30);
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () {
          if (failing) throw StateError('settings gone');
          return const AppSettings(systemNotificationsEnabled: false);
        },
        now: () => now,
      );
      final events = <AppNotificationEvent>[];
      final sub = notifications.events.listen(events.add);
      addTearDown(sub.cancel);

      await notifications.notify(AppNotificationKind.lowBattery);
      await _flushEvents();
      expect(sink.attempts, isEmpty);
      expect(events, isEmpty);

      failing = true;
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

      failing = false;
      await notifications.notify(AppNotificationKind.lowBattery);
      await _flushEvents();
      expect(sink.sent, hasLength(1));
      expect(
        events,
        hasLength(1),
        reason: 'the stored mute applies again once the read succeeds',
      );
    },
  );

  test('a listener can cancel itself mid-broadcast without hurting other listeners', () async {
    final sink = _Sink();
    final now = DateTime(2026, 1, 2, 11, 0);
    final notifications = SystemNotifications.test(
      sink: sink,
      settings: () => const AppSettings(),
      now: () => now,
    );
    final first = <AppNotificationEvent>[];
    final second = <AppNotificationEvent>[];
    late StreamSubscription<AppNotificationEvent> subFirst;
    subFirst = notifications.events.listen((event) {
      first.add(event);
      unawaited(subFirst.cancel());
    });
    final subSecond = notifications.events.listen(second.add);
    addTearDown(() async {
      await subFirst.cancel();
      await subSecond.cancel();
    });

    await notifications.notify(AppNotificationKind.lowBattery);
    await _flushEvents();
    expect(first, hasLength(1));
    expect(second, hasLength(1));

    await notifications.notify(AppNotificationKind.recordingDisconnected);
    await _flushEvents();
    expect(first, hasLength(1));
    expect(second, hasLength(2));
    expect(second.last.kind, AppNotificationKind.recordingDisconnected);

    final late = <AppNotificationEvent>[];
    final subLate = notifications.events.listen(late.add);
    addTearDown(subLate.cancel);
    await _flushEvents();
    expect(late, isEmpty, reason: 'past events are never replayed');
    await notifications.notify(AppNotificationKind.recordingDisconnected);
    await _flushEvents();
    expect(late, hasLength(1));
    expect(late.single.kind, AppNotificationKind.recordingDisconnected);
  });

  test('events are not buffered while no listener is attached', () async {
    final sink = _Sink();
    final now = DateTime(2026, 1, 2, 11, 30);
    final notifications = SystemNotifications.test(
      sink: sink,
      settings: () => const AppSettings(),
      now: () => now,
    );
    final events = <AppNotificationEvent>[];
    final first = notifications.events.listen(events.add);
    await first.cancel();

    await notifications.notify(AppNotificationKind.lowBattery);
    final second = notifications.events.listen(events.add);
    addTearDown(second.cancel);
    await _flushEvents();
    expect(events, isEmpty);

    await notifications.notify(AppNotificationKind.recordingDisconnected);
    await _flushEvents();
    expect(events, hasLength(1));
    expect(events.single.kind, AppNotificationKind.recordingDisconnected);
    expect(sink.sent, hasLength(2));
  });

  test('a clock that throws once suppresses only that event and recovers', () async {
    final sink = _Sink();
    final logs = _captureLogs();
    var calls = 0;
    final goodTime = DateTime(2026, 1, 2, 12, 0);
    final notifications = SystemNotifications.test(
      sink: sink,
      settings: () => const AppSettings(),
      now: () {
        calls++;
        if (calls == 1) throw StateError('clock unreadable');
        return goodTime;
      },
    );
    final events = <AppNotificationEvent>[];
    final sub = notifications.events.listen(events.add);
    addTearDown(sub.cancel);

    await notifications.notify(AppNotificationKind.lowBattery);
    await _flushEvents();
    expect(sink.sent, hasLength(1));
    expect(events, isEmpty);
    expect(logs, isEmpty);

    await notifications.notify(AppNotificationKind.lowBattery);
    await _flushEvents();
    expect(sink.sent, hasLength(2));
    expect(events, hasLength(1));
    expect(events.single.time, goodTime);
    expect(logs, isEmpty);
  });

  test(
    'listener presence leaves sink, sound, dedupe and logs identical across mixed outcomes',
    () async {
      final logs = _captureLogs();

      Future<
        ({
          List<String> sent,
          List<bool> sound,
          List<String> logs,
          int events,
        })
      >
      run({required bool withListener}) async {
        logs.clear();
        final sink = _Sink();
        final now = DateTime(2026, 3, 1, 12);
        final notifications = SystemNotifications.test(
          sink: sink,
          settings: () => const AppSettings(),
          now: () => now,
        );
        var eventCount = 0;
        final sub = withListener
            ? notifications.events.listen((_) {
                eventCount++;
              })
            : null;

        await notifications.notify(AppNotificationKind.recordingDisconnected);
        await notifications.notify(
          AppNotificationKind.bridgeUnhealthy,
          reason: 'helper exited',
        );
        await notifications.notify(
          AppNotificationKind.bridgeUnhealthy,
          reason: 'helper exited',
        );
        await notifications.notify(AppNotificationKind.inputGuardPaused);
        await notifications.notify(
          AppNotificationKind.inputGuardPaused,
          title: '已暂停自动守护',
          body: '系统默认输入被其他设备占用',
        );
        sink.result = false;
        await notifications.notify(AppNotificationKind.lowBattery);
        sink.result = true;
        await _flushEvents();
        await sub?.cancel();
        return (
          sent: sink.sent
              .map((n) => '${n.kind.name}|${n.title}|${n.body}')
              .toList(growable: false),
          sound: List<bool>.of(sink.soundCalls),
          logs: List<String>.of(logs),
          events: eventCount,
        );
      }

      final without = await run(withListener: false);
      final withListener = await run(withListener: true);

      expect(without.sent, hasLength(3));
      expect(without.events, 0);
      expect(withListener.events, 3);
      expect(withListener.sent, without.sent);
      expect(withListener.sound, without.sound);
      expect(withListener.logs, without.logs);
      expect(
        without.logs.any(
          (line) => line.contains('inputGuardPaused needs title and body'),
        ),
        isTrue,
      );
      expect(
        without.logs.any((line) => line.contains('lowBattery not delivered')),
        isTrue,
      );
    },
  );
}
