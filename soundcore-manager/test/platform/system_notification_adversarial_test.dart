// Adversarial cases for the in-app alert backend.
//
// `system_notification_test.dart` covers each rule once in isolation. This file
// drives the interleavings and hostile inputs that a straightforward
// implementation gets wrong: two alerts for one bridge reason started in the
// same turn, a repeat that arrives while the first send is still waiting, a
// sink that re-enters `notify` from inside `send`, a delivery failure that must
// still consume the throttle key, a wall clock that jumps backwards, a settings
// read that starts failing between two alerts, a sink swapped while a send is
// waiting, a handler that throws a non-platform error, and copy at the scalar
// limits.
//
// No test reaches a real notification API: every instance is built with an
// injected sink/resolver, or the channel is mocked on the test messenger.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/platform/system_notification.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const MethodChannel _channel = MethodChannel(
  MethodChannelSystemNotificationSink.channelName,
);

/// Delivery backend that can hold `send`/`setSoundEnabled` open, fail with any
/// object (not only an `Exception`), and run a hook from inside `send` so a
/// test can re-enter `notify`.
class _Sink extends SystemNotificationSink {
  _Sink({this.result = true});

  bool result;
  Object? sendError;
  Object? soundError;
  Completer<void>? sendGate;
  Completer<void>? soundGate;
  Future<void> Function(AppNotification notification)? onSend;

  /// Every `send` call, recorded before any gate or failure.
  final List<AppNotification> attempts = <AppNotification>[];

  /// Calls that reached the presentation point (returned a bool).
  final List<AppNotification> sent = <AppNotification>[];
  final List<bool> soundCalls = <bool>[];

  @override
  Future<bool> send(AppNotification notification) async {
    attempts.add(notification);
    final hook = onSend;
    if (hook != null) await hook(notification);
    final gate = sendGate;
    if (gate != null) await gate.future;
    final error = sendError;
    if (error != null) throw error;
    sent.add(notification);
    return result;
  }

  @override
  Future<void> setSoundEnabled(bool enabled) async {
    soundCalls.add(enabled);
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

/// Lets every pending microtask and one-shot timer run.
Future<void> _settle() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// Polls [condition] until it holds. Fails with [description] instead of
/// hanging, so a missing send shows up as the assertion that never happened.
Future<void> _until(bool Function() condition, String description) async {
  for (var i = 0; i < 400; i++) {
    if (condition()) return;
    await Future<void>.delayed(Duration.zero);
  }
  fail('timed out waiting for $description');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final DateTime base = DateTime(2026, 3, 1, 12);

  group('bridge throttle under concurrency and re-entry', () {
    test('two notices for one reason started together send once', () async {
      final sink = _Sink();
      final clock = base;
      final notifications = SystemNotifications.test(
        sink: sink,
        now: () => clock,
      );

      await Future.wait(<Future<void>>[
        notifications.notify(
          AppNotificationKind.bridgeUnhealthy,
          reason: 'helper exited',
        ),
        notifications.notify(
          AppNotificationKind.bridgeUnhealthy,
          reason: 'helper exited',
        ),
        notifications.notify(
          AppNotificationKind.bridgeUnhealthy,
          reason: 'helper exited',
        ),
      ]);

      expect(
        sink.attempts,
        hasLength(1),
        reason: 'one reason is one key, even when the calls overlap',
      );
      expect(sink.sent, hasLength(1));
    });

    test('a repeat is suppressed while the first send is still waiting', () async {
      final sink = _Sink()..sendGate = Completer<void>();
      final clock = base;
      final notifications = SystemNotifications.test(
        sink: sink,
        now: () => clock,
      );

      final first = notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'engine start failed',
      );
      await _until(() => sink.attempts.isNotEmpty, 'the first send');

      final second = notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'engine start failed',
      );
      await _settle();
      expect(
        sink.attempts,
        hasLength(1),
        reason: 'the key must be written before the send is awaited',
      );

      sink.sendGate!.complete();
      await Future.wait(<Future<void>>[first, second]);
      expect(sink.sent, hasLength(1));
    });

    test('a re-entrant alert from inside the sink is suppressed', () async {
      var nested = 0;
      late SystemNotifications notifications;
      final sink = _Sink();
      sink.onSend = (notification) async {
        if (nested > 0) return;
        nested += 1;
        await notifications.notify(
          AppNotificationKind.bridgeUnhealthy,
          reason: 'device not found',
          title: 'inner',
          body: 'inner',
        );
      };
      notifications = SystemNotifications.test(sink: sink, now: () => base);

      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'device not found',
        title: 'outer',
        body: 'outer',
      );

      expect(nested, 1);
      expect(
        sink.attempts,
        hasLength(1),
        reason: 'the nested call must observe the key written before send',
      );
      expect(sink.sent.single.title, 'outer');
    });

    test('a delivery that was not presented still consumes the key', () async {
      final refused = _Sink(result: false);
      final refusedClock = base;
      final first = SystemNotifications.test(
        sink: refused,
        now: () => refusedClock,
      );
      await first.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'helper exited',
      );
      await first.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'helper exited',
      );
      expect(
        refused.attempts,
        hasLength(1),
        reason: 'a refused presentation is still consumed',
      );

      final throwing = _Sink()..sendError = StateError('transport gone');
      final throwingClock = base;
      final second = SystemNotifications.test(
        sink: throwing,
        now: () => throwingClock,
      );
      await second.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'helper exited',
      );
      await second.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'helper exited',
      );
      expect(
        throwing.attempts,
        hasLength(1),
        reason: 'a failed send must not re-arm the same reason',
      );
    });

    test('a different reason is a different key', () async {
      final sink = _Sink();
      final notifications = SystemNotifications.test(sink: sink, now: () => base);

      await Future.wait(<Future<void>>[
        notifications.notify(
          AppNotificationKind.bridgeUnhealthy,
          reason: 'helper exited',
        ),
        notifications.notify(
          AppNotificationKind.bridgeUnhealthy,
          reason: 'device not found',
        ),
        notifications.notify(
          AppNotificationKind.bridgeUnhealthy,
          reason: 'engine start failed',
        ),
      ]);

      expect(sink.attempts, hasLength(3));
    });

    test('the key is the reason, not the copy', () async {
      final sink = _Sink();
      final notifications = SystemNotifications.test(sink: sink, now: () => base);

      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'helper exited',
        title: 'first title',
        body: 'first body',
      );
      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'helper exited',
        title: 'second title',
        body: 'second body',
      );

      expect(sink.attempts, hasLength(1));
      expect(sink.attempts.single.title, 'first title');
    });

    test('a blocked category does not consume the key', () async {
      final sink = _Sink();
      var categoryEnabled = false;
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () =>
            AppSettings(notifyBridgeUnhealthy: categoryEnabled),
        now: () => base,
      );

      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'helper exited',
      );
      expect(sink.attempts, isEmpty);

      categoryEnabled = true;
      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'helper exited',
      );
      expect(
        sink.attempts,
        hasLength(1),
        reason: 'the category gate runs before the key is written',
      );
    });

    test('a blocked master switch does not consume the key', () async {
      final sink = _Sink();
      var masterEnabled = false;
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () =>
            AppSettings(systemNotificationsEnabled: masterEnabled),
        now: () => base,
      );

      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'helper exited',
      );
      expect(sink.attempts, isEmpty);

      masterEnabled = true;
      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'helper exited',
      );
      expect(sink.attempts, hasLength(1));
    });

    test('a wall clock that jumps backwards suppresses the repeat', () async {
      final sink = _Sink();
      DateTime clock = base;
      final notifications = SystemNotifications.test(
        sink: sink,
        now: () => clock,
      );

      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'helper exited',
      );
      expect(sink.attempts, hasLength(1));

      clock = base.subtract(const Duration(minutes: 20));
      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'helper exited',
      );
      expect(
        sink.attempts,
        hasLength(1),
        reason: 'a negative difference is still inside the window',
      );

      clock = base.add(const Duration(minutes: 10));
      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'helper exited',
      );
      expect(sink.attempts, hasLength(2));
    });

    test('one microsecond short of ten minutes still suppresses', () async {
      final sink = _Sink();
      DateTime clock = base;
      final notifications = SystemNotifications.test(
        sink: sink,
        now: () => clock,
      );

      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'helper exited',
      );
      expect(sink.attempts, hasLength(1));

      clock = base.add(
        const Duration(minutes: 10) - const Duration(microseconds: 1),
      );
      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'helper exited',
      );
      expect(sink.attempts, hasLength(1));

      clock = base.add(const Duration(minutes: 10));
      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'helper exited',
      );
      expect(sink.attempts, hasLength(2));
    });
  });

  group('settings failures between alerts', () {
    test('a resolver that starts throwing falls back to the defaults', () async {
      final sink = _Sink();
      var failing = false;
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () {
          if (failing) throw StateError('settings unavailable');
          return const AppSettings(systemNotificationsEnabled: false);
        },
      );

      await notifications.notify(AppNotificationKind.lowBattery);
      expect(
        sink.attempts,
        isEmpty,
        reason: 'the first read reports the switch off',
      );

      failing = true;
      await notifications.notify(AppNotificationKind.lowBattery);
      expect(
        sink.attempts,
        hasLength(1),
        reason: 'a failed read falls back to the documented defaults',
      );
    });

    test('a read that fails after a sound sync still delivers', () async {
      var reads = 0;
      final sink = _Sink();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () {
          reads += 1;
          if (reads > 1) throw StateError('settings disappeared');
          return const AppSettings();
        },
        now: () => base,
      );

      await notifications.notify(AppNotificationKind.recordingDisconnected);
      await notifications.notify(AppNotificationKind.recordingDisconnected);

      expect(sink.attempts, hasLength(2));
      expect(
        sink.soundCalls,
        <bool>[true],
        reason: 'the second read fails before it can change the sound state',
      );
    });
  });

  group('copy at the limits', () {
    test('copy exactly at the scalar limits is not altered', () async {
      final sink = _Sink();
      final notifications = SystemNotifications.test(sink: sink);

      final title = 'a' * 120;
      final body = 'b' * 499 + '😀';
      await notifications.notify(
        AppNotificationKind.recordingDisconnected,
        title: title,
        body: body,
      );

      expect(title.runes.length, 120);
      expect(body.runes.length, 500);
      expect(sink.attempts.single.title, title);
      expect(sink.attempts.single.body, body);
    });

    test('one scalar over each limit drops only the last scalar', () async {
      final sink = _Sink();
      final notifications = SystemNotifications.test(sink: sink);

      await notifications.notify(
        AppNotificationKind.recordingDisconnected,
        title: 'a' * 121,
        body: 'b' * 500 + '😀',
      );

      expect(sink.attempts.single.title, 'a' * 120);
      expect(sink.attempts.single.body, 'b' * 500);
      expect(sink.attempts.single.body.runes.length, 500);
    });

    test('a cut at the limit never leaves half a code point', () async {
      final sink = _Sink();
      final notifications = SystemNotifications.test(sink: sink);

      // The cut falls inside the surrogate pair of the emoji when the copy is
      // measured in UTF-16 code units instead of scalars.
      final title = 'a' * 119 + '😀' + 'z';
      final body = 'b' * 499 + '😀' + 'z';
      expect(title.runes.length, 121);
      expect(body.runes.length, 501);

      await notifications.notify(
        AppNotificationKind.recordingDisconnected,
        title: title,
        body: body,
      );

      expect(sink.attempts.single.title, 'a' * 119 + '😀');
      expect(sink.attempts.single.body, 'b' * 499 + '😀');
      for (final copy in <String>[
        sink.attempts.single.title,
        sink.attempts.single.body,
      ]) {
        expect(copy, isNot(contains('\uFFFD')));
        expect(
          copy.runes.any((rune) => rune >= 0xD800 && rune <= 0xDFFF),
          isFalse,
          reason: 'a truncation must not keep a lone surrogate code unit',
        );
      }
    });

    test('inputGuardPaused rejects unicode whitespace-only copy', () async {
      final sink = _Sink();
      final logs = _captureLogs();
      final notifications = SystemNotifications.test(sink: sink);

      await notifications.notify(
        AppNotificationKind.inputGuardPaused,
        title: '标题',
        body: '\u3000',
      );
      await notifications.notify(
        AppNotificationKind.inputGuardPaused,
        title: '\u00A0\u3000',
        body: '正文',
      );

      expect(sink.attempts, isEmpty);
      expect(
        logs.where((line) => line.contains('inputGuardPaused')),
        isNotEmpty,
        reason: 'each dropped call leaves a diagnostic line',
      );
    });

    test('inputGuardPaused copy at the limits is delivered truncated', () async {
      final sink = _Sink();
      final notifications = SystemNotifications.test(sink: sink);

      await notifications.notify(
        AppNotificationKind.inputGuardPaused,
        title: 't' * 150,
        body: 'b' * 600,
      );

      expect(sink.attempts.single.title, 't' * 120);
      expect(sink.attempts.single.body, 'b' * 500);
    });
  });

  group('sound sync ordering and failures', () {
    test('the send waits for the sound sync to settle', () async {
      final sink = _Sink()..soundGate = Completer<void>();
      final notifications = SystemNotifications.test(sink: sink);

      final pending = notifications.notify(AppNotificationKind.lowBattery);
      await _until(() => sink.soundCalls.isNotEmpty, 'the sound sync');
      await _settle();
      expect(
        sink.attempts,
        isEmpty,
        reason: 'the sound preference is pushed before the alert is sent',
      );

      sink.soundGate!.complete();
      await pending;
      expect(sink.attempts, hasLength(1));
      expect(sink.soundCalls, <bool>[true]);
    });

    test('a sound sync that throws a non-Exception does not block the send',
        () async {
      final sink = _Sink()..soundError = 'no audio device';
      final notifications = SystemNotifications.test(sink: sink);

      await notifications.notify(AppNotificationKind.lowBattery);

      expect(sink.soundCalls, <bool>[true]);
      expect(sink.sent, hasLength(1));
    });

    test('a send that throws a non-Exception is swallowed and logged by kind',
        () async {
      final sink = _Sink()..sendError = 'transport exploded';
      final logs = _captureLogs();
      final notifications = SystemNotifications.test(sink: sink);

      await notifications.notify(
        AppNotificationKind.recordingDisconnected,
        title: 'secret title',
        body: 'secret body',
      );

      expect(sink.attempts, hasLength(1));
      expect(sink.sent, isEmpty);
      expect(
        logs.where((line) => line.contains('not delivered')),
        hasLength(1),
      );
      expect(
        logs.any((line) => line.contains('recordingDisconnected')),
        isTrue,
      );
      for (final line in logs) {
        expect(line, isNot(contains('secret title')));
        expect(line, isNot(contains('secret body')));
      }
    });
  });

  group('channel sink failures', () {
    void mock(Future<Object?> Function(MethodCall call) reply) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, reply);
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_channel, null);
      });
    }

    test('only a real boolean true counts as presented', () async {
      const sink = MethodChannelSystemNotificationSink();
      const notification = AppNotification(
        kind: AppNotificationKind.lowBattery,
        title: 'T',
        body: 'B',
      );

      for (final reply in <Object?>[
        'true',
        1,
        0,
        <String, Object?>{},
        <Object?>[],
        <Object?, Object?>{'presented': true},
      ]) {
        mock((call) async => reply);
        expect(
          await sink.send(notification),
          isFalse,
          reason: 'reply $reply is not a presented alert',
        );
      }

      mock((call) async => true);
      expect(await sink.send(notification), isTrue);
    });

    test('a handler that throws a non-platform error is a silent failure',
        () async {
      mock((call) async => throw StateError('handler bug'));
      const sink = MethodChannelSystemNotificationSink();

      expect(
        await sink.send(
          const AppNotification(
            kind: AppNotificationKind.lowBattery,
            title: 'T',
            body: 'B',
          ),
        ),
        isFalse,
      );
      await sink.setSoundEnabled(false);
    });
  });

  group('production instance with a failing settings file', () {
    late Directory directory;
    late File file;

    setUp(() async {
      directory =
          await Directory.systemTemp.createTemp('notification-adversary-');
      file = File('${directory.path}/app_settings.json');
      AppSettingsStore.debugFileOverride = file;
    });

    tearDown(() async {
      SystemNotifications.overrideSink(null);
      AppSettingsStore.debugFileOverride = null;
      await AppSettingsStore.debugDrainPendingWrites();
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    });

    test('a sink swapped while a send waits only synchronises the new sink',
        () async {
      final first = _Sink()..sendGate = Completer<void>();
      SystemNotifications.overrideSink(first);

      final inFlight =
          SystemNotifications.instance.notify(AppNotificationKind.lowBattery);
      await _until(() => first.attempts.isNotEmpty, 'the first send');

      final second = _Sink();
      SystemNotifications.overrideSink(second);
      first.sendGate!.complete();
      await inFlight;

      expect(first.attempts, hasLength(1));
      expect(first.soundCalls, <bool>[true]);

      await SystemNotifications.instance.notify(AppNotificationKind.lowBattery);
      expect(second.attempts, hasLength(1));
      expect(
        second.soundCalls,
        <bool>[true],
        reason: 'the new sink receives the sound preference once',
      );
      expect(first.attempts, hasLength(1));
    });

    test('a damaged file keeps the alerts on and a valid off switch applies',
        () async {
      await file.writeAsString('{ not json');

      await SystemNotifications.instance.ensureLoaded();
      expect(
        SystemNotifications.instance.enabled,
        isTrue,
        reason: 'an untrusted file must not mute the alerts',
      );

      final sink = _Sink();
      SystemNotifications.overrideSink(sink);
      await SystemNotifications.instance.notify(AppNotificationKind.lowBattery);
      expect(sink.attempts, hasLength(1));

      await file.writeAsString('{"systemNotificationsEnabled": false}');
      await SystemNotifications.instance.notify(AppNotificationKind.lowBattery);
      expect(
        sink.attempts,
        hasLength(1),
        reason: 'the next alert reads the switch that was just turned off',
      );
      expect(SystemNotifications.instance.enabled, isFalse);
    });
  });
}
