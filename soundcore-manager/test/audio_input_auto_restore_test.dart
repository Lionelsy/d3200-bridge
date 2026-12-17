// Contract for the automatic default-input guard on the Dart side: the shared
// switch cache, the partial settings write, the native push subscription and
// the breaker alert.
//
// The native half (guard engine, HAL listeners, channel dispatch) is covered by
// `macos/RunnerTests/AudioInput*.swift`. These tests never read or write the
// developer's own settings file: the switch seams are injected, and the one
// test that exercises the real store path redirects it to a per-test temporary
// directory.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/audio_input_service.dart';
import 'package:anker_recorder/platform/system_notification.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const MethodChannel _channel = MethodChannel(
  MethodChannelAudioInputService.channelName,
);

/// One `status` reply as the native handler builds it.
Map<String, Object?> _statusMap({
  bool supported = true,
  bool pluginInstalled = true,
  int? deviceID = 42,
  Object? isDefault = false,
  Object? defaultInputName = 'MacBook Pro 麦克风',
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
  defaultInputName: 'MacBook Pro 麦克风',
);

/// Alert backend that only records what was sent.
class _RecordingSink extends SystemNotificationSink {
  final List<AppNotification> notifications = <AppNotification>[];

  @override
  Future<bool> send(AppNotification notification) async {
    notifications.add(notification);
    return true;
  }
}

/// Delivers one native→Dart method call on the audio-input channel, then lets
/// the handler's microtasks run.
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

/// Records every outbound method call while answering the audio-input channel
/// like the native side does.
class _ChannelRecorder {
  _ChannelRecorder({this.subscribeReply = true});

  final bool subscribeReply;

  final List<String> methods = <String>[];

  int get statusCalls =>
      methods.where((m) => m == MethodChannelAudioInputService.statusMethod).length;
  int get subscribeCalls =>
      methods.where((m) => m == MethodChannelAudioInputService.subscribeMethod).length;
  int get unsubscribeCalls => methods
      .where((m) => m == MethodChannelAudioInputService.unsubscribeMethod)
      .length;

  Future<Object?> handle(MethodCall call) async {
    methods.add(call.method);
    if (call.method == MethodChannelAudioInputService.statusMethod) {
      return _statusMap();
    }
    if (call.method == MethodChannelAudioInputService.subscribeMethod) {
      return subscribeReply;
    }
    if (call.method == MethodChannelAudioInputService.unsubscribeMethod) {
      return true;
    }
    if (call.method == MethodChannelAudioInputService.setAutoRestoreMethod) {
      return true;
    }
    return null;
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

  group('shared switch cache', () {
    test('the switch starts off and a reset restores the default', () {
      final service = MethodChannelAudioInputService(channel: _channel);

      expect(service.autoRestoreDefaultInput, isFalse);

      service.seedAutoRestoreDefaultInput(true);
      expect(service.autoRestoreDefaultInput, isTrue);

      AudioInputService.debugResetInstanceState();
      expect(service.autoRestoreDefaultInput, isFalse);
    });

    test('two adapters share the cached switch', () {
      final first = MethodChannelAudioInputService(channel: _channel);
      first.seedAutoRestoreDefaultInput(true);

      final second = MethodChannelAudioInputService(channel: _channel);
      expect(
        second.autoRestoreDefaultInput,
        isTrue,
        reason: 'the switch is one process-wide value, not per adapter',
      );

      AudioInputService.debugResetInstanceState();
      expect(first.autoRestoreDefaultInput, isFalse);
      expect(
        second.autoRestoreDefaultInput,
        isFalse,
        reason: 'a reset clears the shared cache for every adapter',
      );
    });

    test('the fallback poll interval is a full minute', () {
      expect(
        MethodChannelAudioInputService.pollInterval,
        const Duration(seconds: 60),
        reason: 'the guard reads are pushed natively; the poll is a safety net',
      );
    });
  });

  group('ensureAutoRestoreLoaded', () {
    test('reads the store once and pushes the value on every call', () async {
      final recorder = _ChannelRecorder()..install();
      addTearDown(recorder.remove);
      var reads = 0;
      final service = _seamedService(
        read: () async {
          reads++;
          return true;
        },
        write: (_) async {},
      );

      expect(await service.ensureAutoRestoreLoaded(), isTrue);
      expect(service.autoRestoreDefaultInput, isTrue);
      expect(reads, 1);
      await Future<void>.delayed(Duration.zero);
      expect(
        recorder.methods
            .where((m) => m == MethodChannelAudioInputService.setAutoRestoreMethod)
            .length,
        1,
      );

      expect(await service.ensureAutoRestoreLoaded(), isTrue);
      expect(reads, 1, reason: 'the store is read once per process');
      await Future<void>.delayed(Duration.zero);
      expect(
        recorder.methods
            .where((m) => m == MethodChannelAudioInputService.setAutoRestoreMethod)
            .length,
        2,
        reason: 'the native side is told the value on every call',
      );
    });

    test('a failed store read stays unloaded and never throws', () async {
      final recorder = _ChannelRecorder()..install();
      addTearDown(recorder.remove);
      var reads = 0;
      final service = _seamedService(
        read: () async {
          reads++;
          throw StateError('unreadable');
        },
        write: (_) async {},
      );

      expect(await service.ensureAutoRestoreLoaded(), isFalse);
      expect(reads, 1);
      expect(await service.ensureAutoRestoreLoaded(), isFalse);
      expect(
        reads,
        2,
        reason: 'a failed read keeps the switch unloaded so it is retried',
      );
    });
  });

  group('setAutoRestoreDefaultInput', () {
    test('flips the getter first, writes once and pushes once', () async {
      final recorder = _ChannelRecorder()..install();
      addTearDown(recorder.remove);
      final writes = <bool>[];
      final service = _seamedService(
        read: () async => false,
        write: (value) async => writes.add(value),
      );

      final pending = service.setAutoRestoreDefaultInput(true);
      expect(
        service.autoRestoreDefaultInput,
        isTrue,
        reason: 'the cached switch feeds the UI before the write lands',
      );
      await pending;

      expect(writes, <bool>[true]);
      await Future<void>.delayed(Duration.zero);
      expect(
        recorder.methods
            .where((m) => m == MethodChannelAudioInputService.setAutoRestoreMethod)
            .length,
        1,
      );
    });

    test('a failing write never throws, keeps the value and still pushes', () async {
      final recorder = _ChannelRecorder()..install();
      addTearDown(recorder.remove);
      final service = _seamedService(
        read: () async => false,
        write: (_) async => throw StateError('disk full'),
      );

      await service.setAutoRestoreDefaultInput(true);

      expect(service.autoRestoreDefaultInput, isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(
        recorder.methods
            .where((m) => m == MethodChannelAudioInputService.setAutoRestoreMethod)
            .length,
        1,
        reason: 'the native side follows the switch even when the write failed',
      );
    });

    test('a missing native handler is swallowed', () async {
      _ChannelRecorder().remove();
      final service = _seamedService(
        read: () async => false,
        write: (_) async {},
      );

      await service.setAutoRestoreDefaultInput(true);

      expect(service.autoRestoreDefaultInput, isTrue);
    });
  });

  group('seedAutoRestoreDefaultInput', () {
    test('writes the cache without touching the store', () async {
      final recorder = _ChannelRecorder()..install();
      addTearDown(recorder.remove);
      var reads = 0;
      var writes = 0;
      final service = _seamedService(
        read: () async {
          reads++;
          return false;
        },
        write: (_) async => writes++,
      );

      service.seedAutoRestoreDefaultInput(true);
      await Future<void>.delayed(Duration.zero);

      expect(service.autoRestoreDefaultInput, isTrue);
      expect(reads, 0);
      expect(writes, 0);
      expect(
        recorder.methods
            .where((m) => m == MethodChannelAudioInputService.setAutoRestoreMethod)
            .length,
        1,
      );
    });

    test('a seeded switch is already loaded', () async {
      final recorder = _ChannelRecorder()..install();
      addTearDown(recorder.remove);
      var reads = 0;
      final service = _seamedService(
        read: () async {
          reads++;
          return false;
        },
        write: (_) async {},
      );

      service.seedAutoRestoreDefaultInput(true);

      expect(await service.ensureAutoRestoreLoaded(), isTrue);
      expect(
        reads,
        0,
        reason: 'the controller seeds the persisted value at startup',
      );
    });

    test('a missing native handler is swallowed', () async {
      _ChannelRecorder().remove();
      final service = _seamedService(
        read: () async => false,
        write: (_) async {},
      );

      service.seedAutoRestoreDefaultInput(true);
      await Future<void>.delayed(Duration.zero);

      expect(service.autoRestoreDefaultInput, isTrue);
    });
  });

  group('production write path', () {
    test('stores only the switch key and keeps unrelated keys', () async {
      final directory = await Directory.systemTemp.createTemp(
        'audio-input-toggle-',
      );
      final file = File('${directory.path}/app_settings.json');
      addTearDown(() async {
        AppSettingsStore.debugFileOverride = null;
        await directory.delete(recursive: true);
      });
      await file.writeAsString(
        jsonEncode(<String, Object?>{
          'silentStart': true,
          'pendingDeviceDeletes': <int>[7],
        }),
      );
      AppSettingsStore.debugFileOverride = file;

      // No channel mock is installed on purpose: the push must be swallowed.
      final service = MethodChannelAudioInputService(channel: _channel);
      await service.setAutoRestoreDefaultInput(true);
      await AppSettingsStore.debugDrainPendingWrites();

      final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(json['autoRestoreDefaultInput'], isTrue);
      expect(
        json['silentStart'],
        isTrue,
        reason: 'a partial write must not reset keys it does not own',
      );
      expect(json['pendingDeviceDeletes'], <int>[7]);
    });
  });

  group('native events', () {
    testWidgets('a statusChanged event reaches the callback once per change', (
      tester,
    ) async {
      final recorder = _ChannelRecorder()..install();
      addTearDown(recorder.remove);

      final service = MethodChannelAudioInputService(channel: _channel);
      addTearDown(service.dispose);
      final seen = <AudioInputStatus>[];
      service.start(seen.add);
      await tester.pump();
      expect(seen, hasLength(1));

      await _deliverNative(tester, 'statusChanged', _statusMap(isDefault: true));
      expect(seen, hasLength(2));
      expect(seen.last.isDefault, isTrue);
      expect(seen.last.deviceId, 42);

      await _deliverNative(tester, 'statusChanged', _statusMap(isDefault: true));
      expect(
        seen,
        hasLength(2),
        reason: 'the same status must not notify the UI twice',
      );

      await _deliverNative(tester, 'statusChanged', _statusMap(isDefault: false));
      expect(seen, hasLength(3));
      expect(seen.last, _attention);
    });

    testWidgets('an unknown native method is ignored', (tester) async {
      final recorder = _ChannelRecorder()..install();
      addTearDown(recorder.remove);

      final service = MethodChannelAudioInputService(channel: _channel);
      addTearDown(service.dispose);
      final seen = <AudioInputStatus>[];
      service.start(seen.add);
      await tester.pump();

      await _deliverNative(tester, 'somethingElse', const <String, Object?>{});

      expect(seen, hasLength(1), reason: 'only the parsed status reaches the UI');
    });

    testWidgets('a breaker pause shows the alert exactly once', (tester) async {
      final recorder = _ChannelRecorder()..install();
      addTearDown(recorder.remove);
      final sink = _RecordingSink();
      SystemNotifications.debugOverrideInstance(
        SystemNotifications.test(
          sink: sink,
          settings: () => const AppSettings(),
        ),
      );
      addTearDown(() => SystemNotifications.debugOverrideInstance(null));

      final service = MethodChannelAudioInputService(channel: _channel);
      addTearDown(service.dispose);
      service.start((_) {});
      await tester.pump();

      await _deliverNative(tester, 'autoRestorePaused');

      expect(sink.notifications, hasLength(1));
      final alert = sink.notifications.single;
      expect(alert.kind, AppNotificationKind.inputGuardPaused);
      final copy = '${alert.title}${alert.body}';
      expect(copy, contains('60 秒'), reason: 'the pause length is part of the copy');
      expect(copy, contains('设置'), reason: 'the copy points at the settings switch');
    });
  });

  group('subscription lifecycle', () {
    testWidgets('start subscribes once and polls once immediately', (
      tester,
    ) async {
      final recorder = _ChannelRecorder()..install();
      addTearDown(recorder.remove);

      final service = MethodChannelAudioInputService(channel: _channel);
      addTearDown(service.dispose);
      service.start((_) {});
      await tester.pump();

      expect(recorder.subscribeCalls, 1);
      expect(recorder.statusCalls, 1);
    });

    testWidgets('a failed subscribe falls back to the periodic poll', (
      tester,
    ) async {
      final recorder = _ChannelRecorder(subscribeReply: false)..install();
      addTearDown(recorder.remove);

      final service = MethodChannelAudioInputService(channel: _channel);
      addTearDown(service.dispose);
      service.start((_) {});
      await tester.pump();
      expect(recorder.statusCalls, 1);

      await tester.pump(MethodChannelAudioInputService.pollInterval);
      await tester.pump();

      expect(recorder.statusCalls, 2, reason: 'the fallback poll must keep running');
    });

    testWidgets('a throwing subscribe falls back to the periodic poll', (
      tester,
    ) async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var statusCalls = 0;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method == MethodChannelAudioInputService.statusMethod) {
          statusCalls++;
          return _statusMap();
        }
        if (call.method == MethodChannelAudioInputService.subscribeMethod) {
          throw PlatformException(code: 'no-listener');
        }
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

      final service = MethodChannelAudioInputService(channel: _channel);
      addTearDown(service.dispose);
      service.start((_) {});
      await tester.pump();
      expect(statusCalls, 1);

      await tester.pump(MethodChannelAudioInputService.pollInterval);
      await tester.pump();

      expect(statusCalls, 2);
    });

    testWidgets('a missing native subscription keeps the fallback poll alive', (
      tester,
    ) async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var statusCalls = 0;
      var unsubscribeCalls = 0;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method == MethodChannelAudioInputService.statusMethod) {
          statusCalls++;
          return _statusMap();
        }
        if (call.method == MethodChannelAudioInputService.subscribeMethod) {
          throw MissingPluginException('no listener');
        }
        if (call.method == MethodChannelAudioInputService.unsubscribeMethod) {
          unsubscribeCalls++;
        }
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

      final service = MethodChannelAudioInputService(channel: _channel);
      addTearDown(service.dispose);
      service.start((_) {});
      await tester.pump();
      expect(statusCalls, 1);

      await tester.pump(MethodChannelAudioInputService.pollInterval);
      await tester.pump();
      expect(statusCalls, 2, reason: 'the 60 s safety net is the only live source');

      service.stop();
      await tester.pump();
      expect(
        unsubscribeCalls,
        0,
        reason: 'a subscription that never landed must not be released',
      );
    });

    testWidgets('lifecycle calls never throw without a native handler', (
      tester,
    ) async {
      _ChannelRecorder().remove();

      final service = MethodChannelAudioInputService(channel: _channel);
      service.start((_) {});
      await tester.pump();
      service.stop();
      service.dispose();
      await tester.pump();

      // Reaching this line without an unhandled asynchronous error is the
      // assertion: every push of an instance without a handler is swallowed.
      expect(service.autoRestoreDefaultInput, isFalse);
    });

    testWidgets('stop after a refused subscription never unsubscribes', (
      tester,
    ) async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final methods = <String>[];
      messenger.setMockMethodCallHandler(_channel, (call) async {
        methods.add(call.method);
        if (call.method == MethodChannelAudioInputService.statusMethod) {
          return _statusMap();
        }
        if (call.method == MethodChannelAudioInputService.subscribeMethod) {
          throw PlatformException(code: 'no-listener');
        }
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

      final service = MethodChannelAudioInputService(channel: _channel);
      addTearDown(service.dispose);
      service.start((_) {});
      await tester.pump();
      service.stop();
      await tester.pump();

      expect(
        methods.where((m) => m == 'subscribe').length,
        1,
        reason: 'exactly one subscribe attempt',
      );
      expect(methods, contains(MethodChannelAudioInputService.statusMethod));
      expect(
        methods,
        isNot(contains('unsubscribe')),
        reason: 'a failed subscribe means there is nothing to unsubscribe',
      );
    });

    testWidgets('stop unsubscribes exactly once after a successful subscribe', (
      tester,
    ) async {
      final recorder = _ChannelRecorder()..install();
      addTearDown(recorder.remove);

      final service = MethodChannelAudioInputService(channel: _channel);
      addTearDown(service.dispose);
      service.start((_) {});
      await tester.pump();
      service.stop();
      service.stop();
      await tester.pump();

      expect(recorder.subscribeCalls, 1);
      expect(recorder.unsubscribeCalls, 1);
    });

    testWidgets('a throwing unsubscribe never escapes stop', (tester) async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var unsubscribeCalls = 0;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method == MethodChannelAudioInputService.unsubscribeMethod) {
          unsubscribeCalls++;
          throw PlatformException(code: 'listener-gone');
        }
        if (call.method == MethodChannelAudioInputService.subscribeMethod) {
          return true;
        }
        return _statusMap();
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

      final service = MethodChannelAudioInputService(channel: _channel);
      service.start((_) {});
      await tester.pump();
      service.stop();
      await tester.pump();

      // No unhandled asynchronous error may surface: a native teardown
      // failure must not reach the widget layer.
      expect(unsubscribeCalls, 1);
      service.dispose();
    });

    testWidgets('a stop during an in-flight subscribe still unsubscribes', (
      tester,
    ) async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final gate = Completer<Object?>();
      var subscribeCalls = 0;
      var unsubscribeCalls = 0;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method == MethodChannelAudioInputService.subscribeMethod) {
          subscribeCalls++;
          return gate.future;
        }
        if (call.method == MethodChannelAudioInputService.unsubscribeMethod) {
          unsubscribeCalls++;
          return true;
        }
        if (call.method == MethodChannelAudioInputService.statusMethod) {
          return _statusMap();
        }
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

      final service = MethodChannelAudioInputService(channel: _channel);
      addTearDown(service.dispose);
      service.start((_) {});
      await tester.pump();

      service.stop();
      await tester.pump();
      expect(unsubscribeCalls, 0, reason: 'the subscribe has not answered yet');

      gate.complete(true);
      await tester.pump();

      expect(subscribeCalls, 1);
      expect(
        unsubscribeCalls,
        1,
        reason: 'a subscription that landed after stop must be released',
      );
    });
  });
}
