// Adversarial timing, ordering and failure cases for the `soundcore/audioInput`
// Dart adapter and the shared auto-restore switch cache.
//
// The friendly-path behaviour lives in `audio_input_service_test.dart` and
// `audio_input_auto_restore_test.dart`. This file drives the states those
// suites do not: start/stop/dispose while a channel round trip is still in
// flight, native pushes that arrive when nobody is subscribed, malformed and
// reordered payloads, overlapping switch writes, a stale store read racing an
// explicit toggle, and a settings path that cannot be written.
//
// Every platform message is synthetic. The only file I/O redirects the settings
// store to a per-test temporary path; no test here reads or writes the
// developer's own settings file.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/platform/audio_input_service.dart';
import 'package:anker_recorder/platform/system_notification.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const MethodChannel _channel = MethodChannel(
  MethodChannelAudioInputService.channelName,
);

/// One native `status` reply / `statusChanged` payload.
Map<String, Object?> _statusMap({
  bool supported = true,
  bool pluginInstalled = true,
  int? deviceID = 42,
  Object? isDefault = false,
  Object? defaultInputName = 'Built-in Microphone',
}) => <String, Object?>{
  'supported': supported,
  'pluginInstalled': pluginInstalled,
  'deviceID': deviceID,
  'isDefault': isDefault,
  'defaultInputName': defaultInputName,
};

const AudioInputStatus _attention = AudioInputStatus(
  supported: true,
  pluginInstalled: true,
  deviceId: 42,
  isDefault: false,
  defaultInputName: 'Built-in Microphone',
);

/// Records every outbound call while answering the audio-input channel like a
/// healthy native side. Individual tests replace the reply to gate, refuse or
/// corrupt it.
class _ScriptedChannel {
  _ScriptedChannel({Future<Object?> Function(MethodCall call)? reply})
    : _reply = reply ?? _defaultReply;

  final Future<Object?> Function(MethodCall call) _reply;
  final List<MethodCall> calls = <MethodCall>[];

  static Future<Object?> _defaultReply(MethodCall call) async {
    switch (call.method) {
      case MethodChannelAudioInputService.statusMethod:
        return _statusMap();
      case MethodChannelAudioInputService.subscribeMethod:
      case MethodChannelAudioInputService.unsubscribeMethod:
        return true;
      case MethodChannelAudioInputService.setAutoRestoreMethod:
        return call.arguments == true;
    }
    return null;
  }

  List<String> get methods =>
      calls.map((MethodCall call) => call.method).toList(growable: false);

  int count(String method) =>
      calls.where((MethodCall call) => call.method == method).length;

  List<Object?> argumentsOf(String method) => calls
      .where((MethodCall call) => call.method == method)
      .map((MethodCall call) => call.arguments)
      .toList(growable: false);

  Future<Object?> handle(MethodCall call) {
    calls.add(call);
    return _reply(call);
  }

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, handle);
  }

  void remove() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  }
}

/// Alert backend that records what it was asked to present.
class _RecordingSink extends SystemNotificationSink {
  _RecordingSink({this.failing = false});

  final bool failing;
  final List<AppNotification> notifications = <AppNotification>[];
  int sendCalls = 0;

  @override
  Future<bool> send(AppNotification notification) async {
    sendCalls++;
    if (failing) throw StateError('alert backend unavailable');
    notifications.add(notification);
    return true;
  }
}

/// Installs a replacement alert instance so no test touches the production one.
_RecordingSink _installAlerts({bool failing = false}) {
  final sink = _RecordingSink(failing: failing);
  SystemNotifications.debugOverrideInstance(
    SystemNotifications.test(sink: sink, settings: () => const AppSettings()),
  );
  addTearDown(() => SystemNotifications.debugOverrideInstance(null));
  return sink;
}

/// Delivers one native→Dart method call on the audio-input channel and lets the
/// handler's microtasks run.
Future<void> _deliverNative(
  WidgetTester tester,
  String method, [
  Object? arguments,
]) async {
  final data = const StandardMethodCodec().encodeMethodCall(
    MethodCall(method, arguments),
  );
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    MethodChannelAudioInputService.channelName,
    data,
    (ByteData? _) {},
  );
  await tester.pump();
}

/// Returns one adapter whose store seams are fully synthetic.
MethodChannelAudioInputService _seamedService({
  required Future<bool> Function() read,
  required Future<void> Function(bool) write,
}) => MethodChannelAudioInputService(
  channel: _channel,
  readAutoRestore: read,
  writeAutoRestore: write,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(AudioInputService.debugResetInstanceState);
  tearDown(AudioInputService.debugResetInstanceState);

  group('an instance that never subscribed stays off the channel', () {
    test('stop and dispose on a fresh adapter send nothing', () async {
      final channel = _ScriptedChannel()..install();
      addTearDown(channel.remove);

      final service = MethodChannelAudioInputService(channel: _channel);
      service.stop();
      service.dispose();
      await Future<void>.delayed(Duration.zero);

      expect(
        channel.calls,
        isEmpty,
        reason: 'an adapter that never started has nothing to release',
      );
    });

    test('a read-only adapter sends only the status read', () async {
      final channel = _ScriptedChannel()..install();
      addTearDown(channel.remove);

      final service = MethodChannelAudioInputService(channel: _channel);
      expect(await service.refresh(), _attention);
      service.dispose();
      await Future<void>.delayed(Duration.zero);

      expect(channel.methods, <String>[
        MethodChannelAudioInputService.statusMethod,
      ]);
    });

    test(
      'a controller that never started monitoring disposes silently',
      () async {
        final channel = _ScriptedChannel()..install();
        addTearDown(channel.remove);

        // No injected adapter on purpose: this is the production default the
        // recorder builds and then disposes in every widget test.
        final controller = RecorderController(loadPersistedState: false);
        await Future<void>.delayed(Duration.zero);
        controller.dispose();
        await Future<void>.delayed(Duration.zero);

        expect(
          channel.calls,
          isEmpty,
          reason:
              'disposing a controller that never started the monitor must '
              'not reach the native subscription',
        );
      },
    );
  });

  group('start is idempotent and only swaps the callback', () {
    testWidgets(
      'a second start never duplicates the subscription or the poll',
      (tester) async {
        final channel = _ScriptedChannel()..install();
        addTearDown(channel.remove);

        final service = MethodChannelAudioInputService(channel: _channel);
        final first = <AudioInputStatus>[];
        final second = <AudioInputStatus>[];
        service.start(first.add);
        service.start(second.add);
        await tester.pump();

        expect(
          channel.count(MethodChannelAudioInputService.subscribeMethod),
          1,
          reason: 'a second start must not subscribe again',
        );
        expect(
          channel.count(MethodChannelAudioInputService.statusMethod),
          1,
          reason: 'a second start must not poll again',
        );
        expect(
          channel.methods.indexOf(
            MethodChannelAudioInputService.subscribeMethod,
          ),
          lessThan(
            channel.methods.indexOf(
              MethodChannelAudioInputService.statusMethod,
            ),
          ),
          reason:
              'subscribing before the first read leaves no window in which '
              'a native push would be missed',
        );
        expect(
          first,
          isEmpty,
          reason: 'the callback was replaced synchronously',
        );
        expect(second, hasLength(1));

        await _deliverNative(
          tester,
          MethodChannelAudioInputService.statusChangedEvent,
          _statusMap(isDefault: true),
        );
        expect(first, isEmpty);
        expect(second, hasLength(2));
        expect(second.last.isDefault, isTrue);

        service.dispose();
        service.dispose();
        await tester.pump();
        expect(
          channel.count(MethodChannelAudioInputService.unsubscribeMethod),
          1,
          reason: 'repeated dispose must not release the subscription twice',
        );
      },
    );
  });

  group('dispose and stop while a round trip is in flight', () {
    testWidgets('a dispose during the subscribe round trip releases it once', (
      tester,
    ) async {
      final gate = Completer<Object?>();
      var unsubscribes = 0;
      final channel = _ScriptedChannel(
        reply: (call) async {
          if (call.method == MethodChannelAudioInputService.subscribeMethod) {
            return gate.future;
          }
          if (call.method == MethodChannelAudioInputService.unsubscribeMethod) {
            unsubscribes++;
            return true;
          }
          if (call.method == MethodChannelAudioInputService.statusMethod) {
            return _statusMap();
          }
          return null;
        },
      )..install();
      addTearDown(channel.remove);

      final service = MethodChannelAudioInputService(channel: _channel);
      final seen = <AudioInputStatus>[];
      service.start(seen.add);
      await tester.pump();
      expect(seen, hasLength(1));

      service.dispose();
      await tester.pump();
      expect(
        unsubscribes,
        0,
        reason: 'the subscribe has not answered yet, so nothing is held',
      );

      gate.complete(true);
      await tester.pump();

      expect(
        unsubscribes,
        1,
        reason: 'a subscription that landed after dispose must be released',
      );

      await _deliverNative(
        tester,
        MethodChannelAudioInputService.statusChangedEvent,
        _statusMap(isDefault: true),
      );
      expect(seen, hasLength(1), reason: 'a disposed adapter delivers nothing');
    });

    testWidgets('a status reply that lands after dispose notifies nobody', (
      tester,
    ) async {
      final gate = Completer<Object?>();
      final channel = _ScriptedChannel(
        reply: (call) async {
          if (call.method == MethodChannelAudioInputService.statusMethod) {
            return gate.future;
          }
          return true;
        },
      )..install();
      addTearDown(channel.remove);

      final service = MethodChannelAudioInputService(channel: _channel);
      final seen = <AudioInputStatus>[];
      service.start(seen.add);
      await tester.pump();
      expect(
        channel.count(MethodChannelAudioInputService.statusMethod),
        1,
        reason: 'start polls once immediately',
      );
      expect(seen, isEmpty, reason: 'the poll has not answered yet');

      service.dispose();
      await tester.pump();
      gate.complete(_statusMap());
      await tester.pump();

      expect(
        seen,
        isEmpty,
        reason: 'a poll reply that outlived dispose must not reach the UI',
      );
    });

    testWidgets('native pushes after stop reach nobody', (tester) async {
      final channel = _ScriptedChannel()..install();
      addTearDown(channel.remove);
      final sink = _installAlerts();

      final service = MethodChannelAudioInputService(channel: _channel);
      final seen = <AudioInputStatus>[];
      service.start(seen.add);
      await tester.pump();
      expect(seen, hasLength(1));

      service.stop();
      await tester.pump();
      expect(
        channel.count(MethodChannelAudioInputService.unsubscribeMethod),
        1,
        reason: 'stop releases the landed subscription',
      );

      await _deliverNative(
        tester,
        MethodChannelAudioInputService.statusChangedEvent,
        _statusMap(isDefault: true),
      );
      await _deliverNative(
        tester,
        MethodChannelAudioInputService.autoRestorePausedEvent,
      );

      expect(seen, hasLength(1), reason: 'a stopped adapter delivers nothing');
      expect(
        sink.notifications,
        isEmpty,
        reason: 'the pause alert follows the subscription, not the process',
      );

      service.dispose();
      await tester.pump();
    });
  });

  group('malformed and reordered push payloads', () {
    testWidgets('a mistyped isDefault push degrades instead of alerting', (
      tester,
    ) async {
      final channel = _ScriptedChannel()..install();
      addTearDown(channel.remove);

      final service = MethodChannelAudioInputService(channel: _channel);
      final seen = <AudioInputStatus>[];
      service.start(seen.add);
      await tester.pump();
      expect(seen, hasLength(1));

      await _deliverNative(
        tester,
        MethodChannelAudioInputService.statusChangedEvent,
        _statusMap(isDefault: 'false'),
      );

      expect(seen, hasLength(2));
      expect(seen.last.deviceId, 42);
      expect(
        seen.last.isDefault,
        isNull,
        reason: 'a non-bool isDefault is unknown, never a warning',
      );
      expect(seen.last.needsAttention, isFalse);

      service.dispose();
      await tester.pump();
    });

    testWidgets('a non-map push degrades to unknown exactly once', (
      tester,
    ) async {
      final channel = _ScriptedChannel()..install();
      addTearDown(channel.remove);

      final service = MethodChannelAudioInputService(channel: _channel);
      final seen = <AudioInputStatus>[];
      service.start(seen.add);
      await tester.pump();
      expect(seen, hasLength(1));

      await _deliverNative(
        tester,
        MethodChannelAudioInputService.statusChangedEvent,
        'not-a-status',
      );
      expect(seen, hasLength(2));
      expect(seen.last, const AudioInputStatus.unknown());

      await _deliverNative(
        tester,
        MethodChannelAudioInputService.statusChangedEvent,
        42,
      );
      expect(
        seen,
        hasLength(2),
        reason: 'the degraded value is compared and deduplicated too',
      );

      service.dispose();
      await tester.pump();
    });

    testWidgets('formatting and extra keys do not fake a status change', (
      tester,
    ) async {
      final channel = _ScriptedChannel()..install();
      addTearDown(channel.remove);

      final service = MethodChannelAudioInputService(channel: _channel);
      final seen = <AudioInputStatus>[];
      service.start(seen.add);
      await tester.pump();
      expect(seen, hasLength(1));

      await _deliverNative(
        tester,
        MethodChannelAudioInputService.statusChangedEvent,
        <String, Object?>{
          ..._statusMap(defaultInputName: '  Built-in Microphone  '),
          // The internal comparison seam must never leak, and if it did it
          // must not defeat the deduplication.
          'defaultDeviceID': 99,
        },
      );
      expect(
        seen,
        hasLength(1),
        reason: 'padding and extra keys do not change the parsed status',
      );

      await _deliverNative(
        tester,
        MethodChannelAudioInputService.statusChangedEvent,
        _statusMap(isDefault: true),
      );
      expect(seen, hasLength(2));

      service.dispose();
      await tester.pump();
    });
  });

  group('pause pushes', () {
    testWidgets('every pause push reaches the alert layer', (tester) async {
      final channel = _ScriptedChannel()..install();
      addTearDown(channel.remove);
      final sink = _installAlerts();

      final service = MethodChannelAudioInputService(channel: _channel);
      addTearDown(service.dispose);
      service.start((_) {});
      await tester.pump();

      await _deliverNative(
        tester,
        MethodChannelAudioInputService.autoRestorePausedEvent,
      );
      await _deliverNative(
        tester,
        MethodChannelAudioInputService.autoRestorePausedEvent,
        <String, Object?>{'ignored': true},
      );

      expect(
        sink.notifications,
        hasLength(2),
        reason: 'the pause alert is not throttled per process',
      );
      for (final alert in sink.notifications) {
        expect(alert.kind, AppNotificationKind.inputGuardPaused);
        expect(alert.title.trim(), isNotEmpty);
        expect(alert.body.trim(), isNotEmpty);
        final copy = '${alert.title}${alert.body}';
        expect(copy, contains('60 秒'));
        expect(copy, contains('设置'));
      }

      service.dispose();
      await tester.pump();
    });

    testWidgets('a pause push during the subscribe round trip is delivered', (
      tester,
    ) async {
      final gate = Completer<Object?>();
      final channel = _ScriptedChannel(
        reply: (call) async {
          if (call.method == MethodChannelAudioInputService.subscribeMethod) {
            return gate.future;
          }
          if (call.method == MethodChannelAudioInputService.statusMethod) {
            return _statusMap();
          }
          return true;
        },
      )..install();
      addTearDown(channel.remove);
      final sink = _installAlerts();

      final service = MethodChannelAudioInputService(channel: _channel);
      service.start((_) {});
      await tester.pump();

      await _deliverNative(
        tester,
        MethodChannelAudioInputService.autoRestorePausedEvent,
      );
      expect(
        sink.notifications,
        hasLength(1),
        reason: 'the inbound handler exists before the subscribe reply lands',
      );

      gate.complete(true);
      await tester.pump();
      service.dispose();
      await tester.pump();
      expect(
        channel.count(MethodChannelAudioInputService.unsubscribeMethod),
        1,
      );
    });

    testWidgets('a throwing alert backend never surfaces', (tester) async {
      final channel = _ScriptedChannel()..install();
      addTearDown(channel.remove);
      final sink = _installAlerts(failing: true);

      final service = MethodChannelAudioInputService(channel: _channel);
      service.start((_) {});
      await tester.pump();

      await _deliverNative(
        tester,
        MethodChannelAudioInputService.autoRestorePausedEvent,
      );
      await _deliverNative(
        tester,
        MethodChannelAudioInputService.autoRestorePausedEvent,
      );

      expect(sink.sendCalls, 2);
      expect(sink.notifications, isEmpty);
      service.dispose();
      await tester.pump();
      // Reaching this line without an unhandled asynchronous error is part of
      // the assertion: an alert failure must never escape the adapter.
    });

    testWidgets('a pause push before start is dropped', (tester) async {
      final channel = _ScriptedChannel()..install();
      addTearDown(channel.remove);
      final sink = _installAlerts();

      final service = MethodChannelAudioInputService(channel: _channel);
      await _deliverNative(
        tester,
        MethodChannelAudioInputService.autoRestorePausedEvent,
      );

      expect(sink.notifications, isEmpty);
      service.dispose();
      await tester.pump();
    });
  });

  group('switch cache under concurrent writes', () {
    test(
      'overlapping toggles leave the cache and the last push in agreement',
      () async {
        final channel = _ScriptedChannel()..install();
        addTearDown(channel.remove);
        final gate = Completer<void>();
        final writes = <bool>[];
        final service = _seamedService(
          read: () async => false,
          write: (value) {
            writes.add(value);
            return value ? gate.future : Future<void>.value();
          },
        );

        final enabling = service.setAutoRestoreDefaultInput(true);
        final disabling = service.setAutoRestoreDefaultInput(false);
        await Future<void>.delayed(Duration.zero);
        gate.complete();
        await Future.wait(<Future<dynamic>>[enabling, disabling]);
        await Future<void>.delayed(Duration.zero);

        expect(service.autoRestoreDefaultInput, isFalse);
        expect(writes, <bool>[
          true,
          false,
        ], reason: 'both writes run in call order');
        final pushes = channel.argumentsOf(
          MethodChannelAudioInputService.setAutoRestoreMethod,
        );
        expect(pushes, isNotEmpty);
        expect(
          pushes.last,
          isFalse,
          reason:
              'the slow write must not leave the native guard on the old '
              'value while the switch reads off',
        );
      },
    );

    test('a load that began before a toggle never overrides it', () async {
      final channel = _ScriptedChannel()..install();
      addTearDown(channel.remove);
      final readGate = Completer<bool>();
      final service = _seamedService(
        read: () => readGate.future,
        write: (_) async {},
      );

      final loading = service.ensureAutoRestoreLoaded();
      await Future<void>.delayed(Duration.zero);
      final toggling = service.setAutoRestoreDefaultInput(true);
      await Future<void>.delayed(Duration.zero);
      expect(
        service.autoRestoreDefaultInput,
        isTrue,
        reason: 'the cached switch is visible before the write lands',
      );

      readGate.complete(false);
      await Future.wait(<Future<dynamic>>[loading, toggling]);
      await Future<void>.delayed(Duration.zero);

      expect(
        service.autoRestoreDefaultInput,
        isTrue,
        reason:
            'a store read that started before the toggle is stale and must '
            'not undo the newer explicit choice',
      );
      final pushes = channel.argumentsOf(
        MethodChannelAudioInputService.setAutoRestoreMethod,
      );
      expect(pushes, isNotEmpty);
      expect(pushes.last, isTrue);
    });

    test('a native reply that disagrees with the switch is ignored', () async {
      final channel = _ScriptedChannel(
        reply: (call) async {
          if (call.method ==
              MethodChannelAudioInputService.setAutoRestoreMethod) {
            return false;
          }
          return true;
        },
      )..install();
      addTearDown(channel.remove);

      final service = _seamedService(
        read: () async => false,
        write: (_) async {},
      );
      await service.setAutoRestoreDefaultInput(true);

      expect(
        service.autoRestoreDefaultInput,
        isTrue,
        reason:
            'the adapter owns the switch; the native reply reports, it does '
            'not decide',
      );
      expect(
        channel.count(MethodChannelAudioInputService.setAutoRestoreMethod),
        1,
      );
    });
  });

  group('store seams fail safely', () {
    test('a non-regular settings path keeps the switch and never throws', () async {
      final directory = await Directory.systemTemp.createTemp(
        'audio-input-guard-',
      );
      final channel = _ScriptedChannel()..install();
      addTearDown(() async {
        AppSettingsStore.debugFileOverride = null;
        await AppSettingsStore.debugDrainPendingWrites();
        if (await directory.exists()) {
          await directory.delete(recursive: true);
        }
      });
      addTearDown(channel.remove);
      // A directory at the settings path is the "cannot be written" case: the
      // partial-key write is strict, so the failure is rethrown to the caller.
      AppSettingsStore.debugFileOverride = File(directory.path);

      final service = MethodChannelAudioInputService(channel: _channel);
      await service.setAutoRestoreDefaultInput(true);
      await AppSettingsStore.debugDrainPendingWrites();

      expect(service.autoRestoreDefaultInput, isTrue);
      expect(
        channel.argumentsOf(
          MethodChannelAudioInputService.setAutoRestoreMethod,
        ),
        <Object?>[true],
        reason: 'the native side still follows the switch after a failed write',
      );
      expect(await directory.exists(), isTrue);
      service.dispose();
    });

    test('a failed switch push never changes the loaded value', () async {
      final channel = _ScriptedChannel(
        reply: (call) async {
          if (call.method ==
              MethodChannelAudioInputService.setAutoRestoreMethod) {
            throw PlatformException(code: 'no-listener');
          }
          if (call.method == MethodChannelAudioInputService.statusMethod) {
            return _statusMap();
          }
          return true;
        },
      )..install();
      addTearDown(channel.remove);

      final service = _seamedService(
        read: () async => true,
        write: (_) async {},
      );

      expect(await service.ensureAutoRestoreLoaded(), isTrue);
      expect(service.autoRestoreDefaultInput, isTrue);
      expect(
        channel.count(MethodChannelAudioInputService.setAutoRestoreMethod),
        1,
        reason: 'the push was attempted once',
      );
    });

    test(
      'seed then load never reads the store and pushes the seeded value last',
      () async {
        final channel = _ScriptedChannel()..install();
        addTearDown(channel.remove);
        var reads = 0;
        final service = _seamedService(
          read: () async {
            reads++;
            return false;
          },
          write: (_) async {},
        );

        service.seedAutoRestoreDefaultInput(true);
        await Future<void>.delayed(Duration.zero);
        expect(await service.ensureAutoRestoreLoaded(), isTrue);
        await Future<void>.delayed(Duration.zero);

        expect(reads, 0, reason: 'a seeded switch is already loaded');
        expect(
          channel.argumentsOf(
            MethodChannelAudioInputService.setAutoRestoreMethod,
          ),
          <Object?>[true, true],
        );
      },
    );
  });
}
