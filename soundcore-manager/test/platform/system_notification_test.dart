// Contract for the in-app alert backend: gating, default copy, truncation,
// throttling and the `soundcore/notifications` wire protocol.
//
// The native side (unread counter, recent list, alert sound, method dispatch)
// is covered by `macos/RunnerTests/SystemNotificationChannelTests.swift`.
// These tests never reach a real platform notification API: the channel is
// either mocked on the test binary messenger or replaced by an injected sink.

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

/// Records everything a delivery backend sees. `send` and `setSoundEnabled`
/// both have failure switches so the "never throws" contract is exercised.
class _FakeSink extends SystemNotificationSink {
  _FakeSink({this.result = true});

  bool result;
  bool throwOnSend = false;
  bool throwOnSound = false;
  final List<AppNotification> sent = <AppNotification>[];
  final List<bool> soundCalls = <bool>[];

  @override
  Future<bool> send(AppNotification notification) async {
    if (throwOnSend) throw StateError('sink unavailable');
    sent.add(notification);
    return result;
  }

  @override
  Future<void> setSoundEnabled(bool enabled) async {
    soundCalls.add(enabled);
    if (throwOnSound) throw StateError('sound unavailable');
  }
}

/// A backend that only implements `send`; the default `setSoundEnabled` must
/// stay a no-op so such fakes keep compiling and working.
class _SendOnlySink extends SystemNotificationSink {
  final List<AppNotification> sent = <AppNotification>[];

  @override
  Future<bool> send(AppNotification notification) async {
    sent.add(notification);
    return true;
  }
}

/// Captures `debugPrint` output for the duration of one test.
List<String> _captureLogs() {
  final logs = <String>[];
  final original = debugPrint;
  debugPrint = (String? message, {int? wrapWidth}) {
    if (message != null) logs.add(message);
  };
  addTearDown(() => debugPrint = original);
  return logs;
}

/// One call captured by the mocked channel handler.
class _ChannelCall {
  _ChannelCall(this.method, this.arguments);

  final String method;
  final Object? arguments;
}

/// Installs a mock on `soundcore/notifications` and returns the captured calls.
List<_ChannelCall> _mockChannel(
  Future<Object?> Function(MethodCall call)? reply,
) {
  final calls = <_ChannelCall>[];
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_channel, (call) async {
        calls.add(_ChannelCall(call.method, call.arguments));
        if (reply == null) return null;
        return reply(call);
      });
  addTearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  });
  return calls;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('defaults and category switches', () {
    test('a fresh instance is enabled for every kind and loads immediately', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(sink: sink);

      expect(notifications.enabled, isTrue);
      for (final kind in AppNotificationKind.values) {
        expect(
          notifications.enabledFor(kind),
          isTrue,
          reason: 'every category defaults to on: $kind',
        );
      }
      await notifications.ensureLoaded();
    });

    test('the kind order is the frozen wire order', () {
      expect(AppNotificationKind.values.map((kind) => kind.name), const [
        'recordingDisconnected',
        'lowBattery',
        'bridgeUnhealthy',
        'transcriptionDone',
        'inputGuardPaused',
      ]);
    });

    test('the master switch turns every kind off and skips delivery', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () =>
            const AppSettings(systemNotificationsEnabled: false),
      );

      expect(notifications.enabled, isFalse);
      for (final kind in AppNotificationKind.values) {
        expect(notifications.enabledFor(kind), isFalse);
      }

      await notifications.notify(
        AppNotificationKind.lowBattery,
        title: 'T',
        body: 'B',
      );
      await notifications.notify(
        AppNotificationKind.recordingDisconnected,
        title: 'T',
        body: 'B',
      );
      expect(sink.sent, isEmpty);
    });

    test('one category switch only blocks its own kind', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => const AppSettings(
          notifyLowBattery: false,
          notifyBridgeUnhealthy: false,
        ),
      );

      expect(notifications.enabledFor(AppNotificationKind.lowBattery), isFalse);
      expect(
        notifications.enabledFor(AppNotificationKind.recordingDisconnected),
        isTrue,
      );

      await notifications.notify(AppNotificationKind.lowBattery);
      expect(sink.sent, isEmpty);
      expect(
        sink.soundCalls,
        <bool>[true],
        reason: 'the alert-sound preference is synced before the category gate',
      );

      await notifications.notify(AppNotificationKind.recordingDisconnected);
      expect(sink.sent.single.kind, AppNotificationKind.recordingDisconnected);

      await notifications.notify(AppNotificationKind.bridgeUnhealthy);
      expect(sink.sent, hasLength(1));
    });

    test('every category switch gates exactly its own kind', () async {
      const gatedBy = <String, AppNotificationKind>{
        'notifyRecordingDisconnected': AppNotificationKind.recordingDisconnected,
        'notifyLowBattery': AppNotificationKind.lowBattery,
        'notifyBridgeUnhealthy': AppNotificationKind.bridgeUnhealthy,
        'notifyTranscriptionDone': AppNotificationKind.transcriptionDone,
        'notifyInputGuardPaused': AppNotificationKind.inputGuardPaused,
      };
      const settingsFor = <String, AppSettings>{
        'notifyRecordingDisconnected': AppSettings(
          notifyRecordingDisconnected: false,
        ),
        'notifyLowBattery': AppSettings(notifyLowBattery: false),
        'notifyBridgeUnhealthy': AppSettings(notifyBridgeUnhealthy: false),
        'notifyTranscriptionDone': AppSettings(notifyTranscriptionDone: false),
        'notifyInputGuardPaused': AppSettings(notifyInputGuardPaused: false),
      };

      for (final entry in gatedBy.entries) {
        final sink = _FakeSink();
        final notifications = SystemNotifications.test(
          sink: sink,
          settings: () => settingsFor[entry.key]!,
        );

        expect(notifications.enabledFor(entry.value), isFalse, reason: entry.key);
        final unaffected = AppNotificationKind.values.firstWhere(
          (kind) => kind != entry.value,
        );
        expect(
          notifications.enabledFor(unaffected),
          isTrue,
          reason: '${entry.key} must not switch off ${unaffected.name}',
        );

        await notifications.notify(AppNotificationKind.recordingDisconnected);
        await notifications.notify(AppNotificationKind.lowBattery);
        await notifications.notify(
          AppNotificationKind.bridgeUnhealthy,
          reason: 'helper exited',
        );
        await notifications.notify(
          AppNotificationKind.transcriptionDone,
          background: true,
          elapsed: const Duration(seconds: 31),
        );
        await notifications.notify(
          AppNotificationKind.inputGuardPaused,
          title: '标题',
          body: '正文',
        );

        expect(
          sink.sent
              .map((AppNotification notification) => notification.kind)
              .toList(),
          AppNotificationKind.values
              .where((kind) => kind != entry.value)
              .toList(),
          reason: '${entry.key} must drop only ${entry.value.name}',
        );
      }
    });

    test('settings are re-read on every notify', () async {
      final sink = _FakeSink();
      var enabled = true;
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => AppSettings(systemNotificationsEnabled: enabled),
      );

      await notifications.notify(AppNotificationKind.recordingDisconnected);
      expect(sink.sent, hasLength(1));

      enabled = false;
      await notifications.notify(AppNotificationKind.recordingDisconnected);
      expect(
        sink.sent,
        hasLength(1),
        reason: 'turning the master switch off applies to the next notify',
      );
      expect(notifications.enabled, isFalse);
    });
  });

  group('default copy and truncation', () {
    test('every kind has the documented default copy', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(sink: sink);

      const expected = <AppNotificationKind, List<String>>{
        AppNotificationKind.recordingDisconnected: [
          '录音已断开',
          '设备连接中断，本次录音已结束。',
        ],
        AppNotificationKind.lowBattery: ['录音豆电量低', '请尽快充电，避免录音中断。'],
        AppNotificationKind.bridgeUnhealthy: [
          '桥接未就绪',
          '虚拟麦克风暂时无法送出声音，请打开设置查看原因。',
        ],
        AppNotificationKind.transcriptionDone: [
          '转写完成',
          '后台转写已生成结果，可在本地库查看。',
        ],
      };

      await notifications.notify(AppNotificationKind.recordingDisconnected);
      await notifications.notify(AppNotificationKind.lowBattery);
      await notifications.notify(AppNotificationKind.bridgeUnhealthy);
      await notifications.notify(
        AppNotificationKind.transcriptionDone,
        background: true,
        elapsed: const Duration(seconds: 31),
      );

      expect(sink.sent, hasLength(4));
      for (final notification in sink.sent) {
        final copy = expected[notification.kind]!;
        expect(notification.title, copy[0], reason: '${notification.kind}');
        expect(notification.body, copy[1], reason: '${notification.kind}');
      }

      await notifications.notify(
        AppNotificationKind.inputGuardPaused,
        title: '自动切回已暂停',
        body: '已暂停 60 秒',
      );
      expect(
        sink.sent.last.title,
        '自动切回已暂停',
        reason: 'inputGuardPaused has no default copy',
      );
      expect(sink.sent.last.body, '已暂停 60 秒');
    });

    test('caller copy overrides the default', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(sink: sink);

      await notifications.notify(
        AppNotificationKind.recordingDisconnected,
        title: '连接丢失',
        body: '录音保存到本地库。',
      );

      expect(sink.sent.single.title, '连接丢失');
      expect(sink.sent.single.body, '录音保存到本地库。');
    });

    test('overlong copy is truncated by unicode scalar count', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(sink: sink);

      final longTitle = 'a' * 200;
      final longBody = '😀' * 600;
      await notifications.notify(
        AppNotificationKind.recordingDisconnected,
        title: longTitle,
        body: longBody,
      );

      final sent = sink.sent.single;
      expect(sent.title.runes.length, 120);
      expect(sent.body.runes.length, 500);
      expect(
        sent.title,
        String.fromCharCodes(longTitle.runes.take(120)),
        reason: 'truncation keeps the leading scalars',
      );
      expect(sent.body, String.fromCharCodes(longBody.runes.take(500)));

      await notifications.notify(
        AppNotificationKind.lowBattery,
        title: 'b' * 120,
        body: 'c' * 500,
      );
      expect(sink.sent.last.title.runes.length, 120);
      expect(sink.sent.last.body.runes.length, 500);
    });

    test('inputGuardPaused requires caller copy', () async {
      final sink = _FakeSink();
      final logs = _captureLogs();
      final notifications = SystemNotifications.test(sink: sink);

      Future<void> attempt({String? title, String? body}) => notifications
          .notify(AppNotificationKind.inputGuardPaused, title: title, body: body);

      await attempt(title: '标题', body: '正文');
      expect(sink.sent, hasLength(1));

      await attempt();
      await attempt(title: '标题');
      await attempt(body: '正文');
      await attempt(title: '   ', body: '正文');
      await attempt(title: '标题', body: '\n\t ');

      expect(
        sink.sent,
        hasLength(1),
        reason: 'no default copy exists; a missing title or body is dropped',
      );
      expect(
        logs,
        isNotEmpty,
        reason: 'the dropped call must leave a diagnostic line',
      );
    });
  });

  group('throttling', () {
    test('recordingDisconnected and lowBattery are never throttled', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(sink: sink);

      await notifications.notify(AppNotificationKind.recordingDisconnected);
      await notifications.notify(AppNotificationKind.recordingDisconnected);
      await notifications.notify(AppNotificationKind.lowBattery);
      await notifications.notify(AppNotificationKind.lowBattery);

      expect(sink.sent, hasLength(4));
    });

    test('bridgeUnhealthy repeats are suppressed for ten minutes', () async {
      final sink = _FakeSink();
      var clock = DateTime(2026, 1, 2, 9, 0, 0);
      final notifications = SystemNotifications.test(
        sink: sink,
        now: () => clock,
      );

      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'helper exited',
      );
      expect(sink.sent, hasLength(1));

      clock = clock.add(const Duration(minutes: 9, seconds: 59));
      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'helper exited',
      );
      expect(
        sink.sent,
        hasLength(1),
        reason: 'the same reason inside ten minutes is suppressed',
      );

      clock = clock.add(const Duration(seconds: 1));
      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'helper exited',
      );
      expect(
        sink.sent,
        hasLength(2),
        reason: 'exactly ten minutes later the same reason may repeat',
      );

      clock = clock.add(const Duration(minutes: 1));
      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'device not found',
      );
      expect(sink.sent, hasLength(3), reason: 'a different reason is a new key');
    });

    test('an empty reason and a missing reason share one dedupe key', () async {
      final emptyFirst = _FakeSink();
      var clock = DateTime(2026, 1, 2, 9, 0, 0);
      final notifications = SystemNotifications.test(
        sink: emptyFirst,
        now: () => clock,
      );

      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: '',
      );
      clock = clock.add(const Duration(minutes: 1));
      await notifications.notify(AppNotificationKind.bridgeUnhealthy);

      expect(
        emptyFirst.sent,
        hasLength(1),
        reason: 'a missing reason must be the same key as an explicit empty one',
      );

      final missingFirst = _FakeSink();
      var reverseClock = DateTime(2026, 1, 2, 9, 0, 0);
      final reversed = SystemNotifications.test(
        sink: missingFirst,
        now: () => reverseClock,
      );

      await reversed.notify(AppNotificationKind.bridgeUnhealthy);
      reverseClock = reverseClock.add(const Duration(minutes: 1));
      await reversed.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: '',
      );

      expect(
        missingFirst.sent,
        hasLength(1),
        reason: 'the shared key must hold in the other order too',
      );
    });

    test('transcriptionDone needs a background run over thirty seconds', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(sink: sink);

      await notifications.notify(
        AppNotificationKind.transcriptionDone,
        elapsed: const Duration(seconds: 31),
      );
      expect(sink.sent, isEmpty, reason: 'background must be true');

      await notifications.notify(
        AppNotificationKind.transcriptionDone,
        background: true,
      );
      expect(sink.sent, isEmpty, reason: 'elapsed must be present');

      await notifications.notify(
        AppNotificationKind.transcriptionDone,
        background: true,
        elapsed: const Duration(seconds: 30),
      );
      expect(sink.sent, isEmpty, reason: 'thirty seconds is not more than 30 s');

      await notifications.notify(
        AppNotificationKind.transcriptionDone,
        background: true,
        elapsed: const Duration(seconds: 30, milliseconds: 1),
      );
      expect(sink.sent, hasLength(1));
      expect(sink.sent.single.kind, AppNotificationKind.transcriptionDone);
    });

    test('inputGuardPaused is not throttled', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(sink: sink);

      await notifications.notify(
        AppNotificationKind.inputGuardPaused,
        title: '标题',
        body: '正文',
      );
      await notifications.notify(
        AppNotificationKind.inputGuardPaused,
        title: '标题',
        body: '正文',
      );

      expect(sink.sent, hasLength(2));
    });
  });

  group('sound sync and failures', () {
    test('the alert sound preference is synced once per change', () async {
      final sink = _FakeSink();
      var settings = const AppSettings();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => settings,
      );

      await notifications.notify(AppNotificationKind.recordingDisconnected);
      expect(sink.soundCalls, <bool>[true]);

      await notifications.notify(AppNotificationKind.recordingDisconnected);
      expect(
        sink.soundCalls,
        <bool>[true],
        reason: 'an unchanged value is not pushed again',
      );

      settings = const AppSettings(alertSoundEnabled: false);
      await notifications.notify(AppNotificationKind.recordingDisconnected);
      expect(sink.soundCalls, <bool>[true, false]);
      expect(sink.sent, hasLength(3));
    });

    test('a failing sound sync does not block delivery', () async {
      final sink = _FakeSink()..throwOnSound = true;
      final notifications = SystemNotifications.test(sink: sink);

      await notifications.notify(AppNotificationKind.lowBattery);

      expect(sink.sent, hasLength(1));
      expect(sink.soundCalls, <bool>[true]);
    });

    test('a failing settings read falls back to the documented defaults', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => throw StateError('settings unavailable'),
      );

      await notifications.notify(AppNotificationKind.lowBattery);

      expect(sink.sent, hasLength(1));
      expect(notifications.enabled, isTrue);
    });

    test('a disabled master switch never syncs the sound preference', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () =>
            const AppSettings(systemNotificationsEnabled: false),
      );

      await notifications.notify(AppNotificationKind.lowBattery);

      expect(sink.soundCalls, isEmpty);
      expect(sink.sent, isEmpty);
    });

    test('a throwing sink never throws, counts as consumed and hides the copy', () async {
      final sink = _FakeSink()..throwOnSend = true;
      final logs = _captureLogs();
      final notifications = SystemNotifications.test(sink: sink);

      await notifications.notify(
        AppNotificationKind.recordingDisconnected,
        title: 'secret title',
        body: 'secret body',
      );

      expect(sink.sent, isEmpty);
      expect(notifications.enabled, isTrue);
      expect(
        logs.where((line) => line.contains('not delivered')).length,
        1,
        reason: 'one failure line per undelivered alert',
      );
      expect(
        logs.any((line) => line.contains('recordingDisconnected')),
        isTrue,
        reason: 'the failure line names the kind',
      );
      for (final line in logs) {
        expect(line, isNot(contains('secret title')));
        expect(line, isNot(contains('secret body')));
      }
    });

    test('a sink that reports failure only logs the kind', () async {
      final sink = _FakeSink(result: false);
      final logs = _captureLogs();
      final notifications = SystemNotifications.test(sink: sink);

      await notifications.notify(
        AppNotificationKind.lowBattery,
        title: 'private title',
        body: 'private body',
      );

      expect(sink.sent, hasLength(1));
      expect(logs.where((line) => line.contains('not delivered')), hasLength(1));
      for (final line in logs) {
        expect(line, isNot(contains('private title')));
        expect(line, isNot(contains('private body')));
      }
    });

    test('a backend that only implements send still works', () async {
      final sink = _SendOnlySink();
      final notifications = SystemNotifications.test(sink: sink);

      await notifications.notify(AppNotificationKind.lowBattery);

      expect(sink.sent, hasLength(1));
    });
  });

  group('singleton seams', () {
    tearDown(() {
      SystemNotifications.debugOverrideInstance(null);
      SystemNotifications.overrideSink(null);
      AppSettingsStore.debugFileOverride = null;
    });

    test('debugOverrideInstance replaces the instance while installed', () {
      final testInstance = SystemNotifications.test(sink: _FakeSink());

      SystemNotifications.debugOverrideInstance(testInstance);
      expect(identical(SystemNotifications.instance, testInstance), isTrue);

      SystemNotifications.debugOverrideInstance(null);
    });

    test('overrideSink makes the next sink receive the sound preference', () async {
      final directory = await Directory.systemTemp.createTemp(
        'notifications-singleton-',
      );
      addTearDown(() => directory.delete(recursive: true));
      AppSettingsStore.debugFileOverride = File(
        '${directory.path}/app_settings.json',
      );

      final first = _FakeSink();
      final second = _FakeSink();
      SystemNotifications.overrideSink(first);
      await SystemNotifications.instance.ensureLoaded();

      await SystemNotifications.instance.notify(
        AppNotificationKind.lowBattery,
      );
      await SystemNotifications.instance.notify(
        AppNotificationKind.lowBattery,
      );
      expect(first.sent, hasLength(2));
      expect(
        first.soundCalls,
        <bool>[true],
        reason: 'the production instance syncs once per sink',
      );

      SystemNotifications.overrideSink(second);
      await SystemNotifications.instance.notify(
        AppNotificationKind.lowBattery,
      );

      expect(second.sent, hasLength(1));
      expect(
        second.soundCalls,
        <bool>[true],
        reason: 'switching the sink re-syncs the alert-sound preference',
      );
    });
  });

  group('channel wire protocol', () {
    test('send carries kind, title and body', () async {
      final calls = _mockChannel((call) async => true);
      const sink = MethodChannelSystemNotificationSink();

      final delivered = await sink.send(
        const AppNotification(
          kind: AppNotificationKind.lowBattery,
          title: '录音豆电量低',
          body: '请尽快充电。',
        ),
      );

      expect(delivered, isTrue);
      expect(calls.single.method, 'send');
      expect(calls.single.arguments, {
        'kind': 'lowBattery',
        'title': '录音豆电量低',
        'body': '请尽快充电。',
      });
    });

    test('only a true reply counts as presented', () async {
      _mockChannel((call) async => false);
      const sink = MethodChannelSystemNotificationSink();

      expect(
        await sink.send(
          const AppNotification(
            kind: AppNotificationKind.bridgeUnhealthy,
            title: '桥接未就绪',
            body: '请打开设置查看原因。',
          ),
        ),
        isFalse,
      );
    });

    test('a null or unexpected reply is not presented', () async {
      _mockChannel((call) async => null);
      const sink = MethodChannelSystemNotificationSink();

      expect(
        await sink.send(
          const AppNotification(
            kind: AppNotificationKind.bridgeUnhealthy,
            title: '桥接未就绪',
            body: '请打开设置查看原因。',
          ),
        ),
        isFalse,
      );
    });

    test('the sink reports failure instead of throwing', () async {
      _mockChannel((call) async => throw PlatformException(code: 'bad_args'));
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
    });

    test('a missing native handler reports failure', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, null);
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

    test('setSoundEnabled sends the enabled flag and stays silent on failure', () async {
      final calls = _mockChannel(null);
      const sink = MethodChannelSystemNotificationSink();

      await sink.setSoundEnabled(false);
      expect(calls.single.method, 'setSoundEnabled');
      expect(calls.single.arguments, {'enabled': false});

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (call) async {
            throw PlatformException(code: 'boom');
          });
      await sink.setSoundEnabled(true);
    });

    test('constructing the channel sink touches no platform channel', () async {
      final calls = _mockChannel(null);

      const MethodChannelSystemNotificationSink();

      expect(calls, isEmpty);
    });

    test('notify drives the channel sink in gate order', () async {
      final calls = _mockChannel((call) async => true);
      final notifications = SystemNotifications.test(
        sink: const MethodChannelSystemNotificationSink(),
      );

      await notifications.notify(AppNotificationKind.lowBattery);

      expect(calls.map((call) => call.method), ['setSoundEnabled', 'send']);
      expect(calls.last.arguments, {
        'kind': 'lowBattery',
        'title': '录音豆电量低',
        'body': '请尽快充电，避免录音中断。',
      });
    });
  });

  group('notify cancellation guard', () {
    test('a true predicate after the settings read skips sound sync and delivery', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(sink: sink);

      await notifications.notify(
        AppNotificationKind.lowBattery,
        isCancelled: () => true,
      );

      expect(sink.soundCalls, isEmpty);
      expect(sink.sent, isEmpty);
    });

    test('a false predicate leaves delivery unchanged', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(sink: sink);

      await notifications.notify(
        AppNotificationKind.lowBattery,
        isCancelled: () => false,
      );

      expect(sink.sent, hasLength(1));
      expect(sink.sent.single.kind, AppNotificationKind.lowBattery);
    });

    test('cancellation while the sound sync is pending prevents delivery', () async {
      final sink = _BlockingSoundSink();
      final notifications = SystemNotifications.test(sink: sink);
      var cancelled = false;

      final pending = notifications.notify(
        AppNotificationKind.transcriptionDone,
        background: true,
        elapsed: const Duration(seconds: 31),
        isCancelled: () => cancelled,
      );
      await sink.soundEntered.future.timeout(const Duration(seconds: 1));
      cancelled = true;
      sink.soundRelease.complete();
      await pending.timeout(const Duration(seconds: 1));

      expect(sink.soundCalls, <bool>[true]);
      expect(sink.sent, isEmpty);
    });

    test('cancellation before the dedupe timestamp skips delivery and the window', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(sink: sink);
      var checks = 0;
      bool isCancelled() {
        checks++;
        return checks >= 3;
      }

      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'late-cancel',
        isCancelled: isCancelled,
      );

      expect(checks, 3);
      expect(sink.soundCalls, <bool>[true]);
      expect(sink.sent, isEmpty);

      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'late-cancel',
      );
      expect(sink.sent, hasLength(1));
      await notifications.notify(
        AppNotificationKind.bridgeUnhealthy,
        reason: 'late-cancel',
      );
      expect(sink.sent, hasLength(1), reason: 'dedupe applies once delivered');
    });

    test('a throwing predicate never throws or delivers', () async {
      final sink = _FakeSink();
      final notifications = SystemNotifications.test(sink: sink);

      await notifications.notify(
        AppNotificationKind.lowBattery,
        isCancelled: () => throw StateError('predicate failure'),
      );

      expect(sink.sent, isEmpty);
    });
  });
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
