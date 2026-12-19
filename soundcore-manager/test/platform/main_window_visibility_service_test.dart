// Contract for the `soundcore/window` main-window visibility signal.
//
// The service is a narrow, read-only signal: one query (`mainWindowVisible`),
// one native push (`windowVisibilityChanged`), and a `ValueListenable<bool?>`
// whose unknown state is `null`. Every platform message here is synthetic; no
// test reads or writes a real window or touches another channel.

import 'dart:async';

import 'package:anker_recorder/platform/main_window_visibility.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/timer_probe.dart';

const MethodChannel _channel = MethodChannel(
  MethodChannelMainWindowVisibility.channelName,
);

/// Records every outbound call on `soundcore/window` while answering it like a
/// healthy native side. Individual tests replace the reply to be malformed,
/// delayed or failing.
class _WindowChannel {
  _WindowChannel({
    Future<Object?> Function(MethodCall call)? reply,
  }) : _reply = reply ?? _defaultReply;

  Future<Object?> Function(MethodCall call) _reply;
  final List<MethodCall> calls = <MethodCall>[];

  static Future<Object?> _defaultReply(MethodCall call) async {
    if (call.method == MethodChannelMainWindowVisibility.visibleMethod) {
      return <String, Object?>{'visible': true};
    }
    return null;
  }

  Future<Object?> handle(MethodCall call) {
    calls.add(call);
    return _reply(call);
  }

  List<String> get methods =>
      calls.map((MethodCall call) => call.method).toList(growable: false);

  void setReply(Future<Object?> Function(MethodCall call) reply) {
    _reply = reply;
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

class _FakeMainWindowVisibility implements MainWindowVisibility {
  final ValueNotifier<bool?> _value = ValueNotifier<bool?>(null);

  @override
  ValueListenable<bool?> get visibility => _value;

  @override
  Future<bool?> read() async => _value.value;

  @override
  void attach() {}

  @override
  void detach() {}

  void dispose() {
    _value.dispose();
  }
}

/// Delivers one native→Dart method call on the window channel and lets the
/// handler's microtasks run.
Future<void> _deliverNative(String method, [Object? arguments]) async {
  final data = const StandardMethodCodec().encodeMethodCall(
    MethodCall(method, arguments),
  );
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
        MethodChannelMainWindowVisibility.channelName,
        data,
        (ByteData? _) {},
      );
}

List<String> _captureDebugPrint() {
  final logs = <String>[];
  final original = debugPrint;
  debugPrint = (String? message, {int? wrapWidth}) {
    if (message != null) logs.add(message);
  };
  addTearDown(() => debugPrint = original);
  return logs;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    MainWindowVisibility.debugReset();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    MainWindowVisibility.debugReset();
  });

  group('channel contract', () {
    test('constants match the frozen native vocabulary and start unknown', () {
      expect(MethodChannelMainWindowVisibility.channelName, 'soundcore/window');
      expect(MethodChannelMainWindowVisibility.visibleMethod, 'mainWindowVisible');
      expect(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        'windowVisibilityChanged',
      );

      final service = MethodChannelMainWindowVisibility(channel: _channel);
      expect(service.visibility.value, isNull);
    });

    test('read parses the visible flag, updates the signal and notifies on changes only', () async {
      final recorder = _WindowChannel(
        reply: (call) async => <String, Object?>{'visible': true},
      )..install();
      addTearDown(recorder.remove);

      final service = MethodChannelMainWindowVisibility(channel: _channel);
      addTearDown(service.detach);
      service.attach();

      final changes = <bool?>[];
      void listener() => changes.add(service.visibility.value);
      service.visibility.addListener(listener);
      addTearDown(() => service.visibility.removeListener(listener));

      expect(await service.read(), isTrue);
      expect(service.visibility.value, isTrue);
      expect(changes, <bool?>[true]);

      expect(await service.read(), isTrue);
      expect(changes, <bool?>[true], reason: 'the same value must not notify again');

      recorder.setReply((call) async => <String, Object?>{'visible': false});
      expect(await service.read(), isFalse);
      expect(service.visibility.value, isFalse);
      expect(changes, <bool?>[true, false]);

      expect(await service.read(), isFalse);
      expect(changes, <bool?>[true, false]);

      expect(recorder.calls, hasLength(4));
      expect(
        recorder.methods,
        everyElement(MethodChannelMainWindowVisibility.visibleMethod),
      );
    });

    test('malformed read payloads degrade to unknown without overwriting a known value', () async {
      final recorder = _WindowChannel()..install();
      addTearDown(recorder.remove);

      final service = MethodChannelMainWindowVisibility(channel: _channel);
      addTearDown(service.detach);
      service.attach();

      final malformed = <Object?>[
        null,
        'true',
        <String, Object?>{},
        <String, Object?>{'visible': 'true'},
        <String, Object?>{'visible': 1},
        <String, Object?>{'visible': null},
        <String, Object?>{'other': true},
        <Object?>['visible', true],
      ];

      for (final payload in malformed) {
        recorder.setReply((call) async => payload);
        expect(await service.read(), isNull);
        expect(service.visibility.value, isNull);
      }

      recorder.setReply((call) async => <String, Object?>{'visible': true});
      expect(await service.read(), isTrue);
      expect(service.visibility.value, isTrue);

      for (final payload in malformed) {
        recorder.setReply((call) async => payload);
        final result = await service.read();
        expect(
          service.visibility.value,
          isTrue,
          reason: 'a malformed reply must not erase a known state',
        );
        expect(result, isNot(false));
      }
    });

    test('a missing native channel degrades to unknown once without log storms', () async {
      final logs = _captureDebugPrint();
      final service = MethodChannelMainWindowVisibility(channel: _channel);
      addTearDown(service.detach);

      // Without a mock handler the channel reports MissingPluginException.
      expect(await service.read(), isNull);
      expect(service.visibility.value, isNull);
      final warningsAfterFirst = logs.length;
      expect(warningsAfterFirst, lessThanOrEqualTo(1));

      expect(await service.read(), isNull);
      expect(await service.read(), isNull);
      expect(
        logs.length,
        warningsAfterFirst,
        reason: 'repeated unavailable reads must stay quiet',
      );

      service.attach();
      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      expect(service.visibility.value, isTrue);
      expect(await service.read(), isTrue);
      expect(service.visibility.value, isTrue);
      expect(logs.length, warningsAfterFirst);
    });

    test('platform failures degrade to the current value without throwing', () async {
      final recorder = _WindowChannel(
        reply: (call) async => throw PlatformException(
          code: 'unavailable',
          message: 'handler failed',
        ),
      )..install();
      addTearDown(recorder.remove);

      final service = MethodChannelMainWindowVisibility(channel: _channel);
      addTearDown(service.detach);
      service.attach();

      expect(await service.read(), isNull);
      expect(service.visibility.value, isNull);

      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      expect(service.visibility.value, isTrue);

      expect(await service.read(), isTrue);
      expect(service.visibility.value, isTrue);
    });

    test('native pushes update only on valid boolean payloads and ignore duplicates', () async {
      final recorder = _WindowChannel()..install();
      addTearDown(recorder.remove);

      final service = MethodChannelMainWindowVisibility(channel: _channel);
      addTearDown(service.detach);
      service.attach();

      final changes = <bool?>[];
      void listener() => changes.add(service.visibility.value);
      service.visibility.addListener(listener);
      addTearDown(() => service.visibility.removeListener(listener));

      expect(service.visibility.value, isNull);

      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': false},
      );
      expect(service.visibility.value, isFalse);
      expect(changes, <bool?>[false]);

      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': false},
      );
      expect(changes, <bool?>[false], reason: 'a duplicate push must not notify');

      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      expect(service.visibility.value, isTrue);
      expect(changes, <bool?>[false, true]);

      final malformed = <Object?>[
        null,
        true,
        'true',
        <String, Object?>{},
        <String, Object?>{'visible': 'false'},
        <String, Object?>{'visible': 0},
        <String, Object?>{'visible': null},
        <Object?>['visible', false],
      ];
      for (final payload in malformed) {
        await _deliverNative(
          MethodChannelMainWindowVisibility.visibilityChangedEvent,
          payload,
        );
      }
      await _deliverNative(
        'someOtherEvent',
        <String, Object?>{'visible': false},
      );
      expect(service.visibility.value, isTrue);
      expect(changes, <bool?>[false, true]);
    });

    test('attach and detach are reference counted and clear the signal at zero', () async {
      final recorder = _WindowChannel()..install();
      addTearDown(recorder.remove);

      final service = MethodChannelMainWindowVisibility(channel: _channel);
      addTearDown(service.detach);

      // No handler is installed before the first attach.
      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      expect(service.visibility.value, isNull);

      // Detaching an unattached service is a no-op.
      service.detach();
      expect(service.visibility.value, isNull);

      service.attach();
      service.attach();
      expect(service.visibility.value, isNull);

      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      expect(service.visibility.value, isTrue);

      service.detach();
      expect(
        service.visibility.value,
        isTrue,
        reason: 'one remaining reference keeps the handler installed',
      );
      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': false},
      );
      expect(service.visibility.value, isFalse);

      service.detach();
      expect(service.visibility.value, isNull);
      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      expect(
        service.visibility.value,
        isNull,
        reason: 'the handler must be removed when the last reference detaches',
      );

      service.detach();
      expect(service.visibility.value, isNull);

      service.attach();
      expect(service.visibility.value, isNull);
      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      expect(service.visibility.value, isTrue);
    });

    test('a stale query result never overwrites a newer push or a detached session', () async {
      final queryStarted = Completer<void>();
      final queryReply = Completer<Object?>();
      final recorder = _WindowChannel(
        reply: (call) {
          if (!queryStarted.isCompleted) queryStarted.complete();
          return queryReply.future;
        },
      )..install();
      addTearDown(recorder.remove);

      final service = MethodChannelMainWindowVisibility(channel: _channel);
      addTearDown(service.detach);
      service.attach();

      final pendingRead = service.read();
      await queryStarted.future;
      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': false},
      );
      expect(service.visibility.value, isFalse);

      queryReply.complete(<String, Object?>{'visible': true});
      expect(
        await pendingRead,
        isFalse,
        reason: 'the query must return the current value when a push won',
      );
      expect(service.visibility.value, isFalse);

      // A query started in one attach session must not write after a detach
      // and re-attach into a new session.
      final secondStarted = Completer<void>();
      final secondReply = Completer<Object?>();
      recorder.setReply((call) {
        if (!secondStarted.isCompleted) secondStarted.complete();
        return secondReply.future;
      });
      final secondRead = service.read();
      await secondStarted.future;
      service.detach();
      service.attach();
      expect(service.visibility.value, isNull);

      secondReply.complete(<String, Object?>{'visible': true});
      expect(await secondRead, isNull);
      expect(service.visibility.value, isNull);
    });

    test('outbound traffic is limited to the visibility query', () async {
      final recorder = _WindowChannel()..install();
      addTearDown(recorder.remove);

      final service = MethodChannelMainWindowVisibility(channel: _channel);
      addTearDown(service.detach);
      service.attach();
      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': false},
      );
      await service.read();
      await service.read();

      expect(recorder.calls, hasLength(2));
      expect(
        recorder.methods.toSet(),
        <String>{MethodChannelMainWindowVisibility.visibleMethod},
        reason: 'no subscribe, unsubscribe, show or activation call may be sent',
      );
    });

    test('service operations schedule no timers', () async {
      final probe = TimerProbe();
      final recorder = _WindowChannel()..install();
      addTearDown(recorder.remove);

      await probe.run(() async {
        final service = MethodChannelMainWindowVisibility(channel: _channel);
        service.attach();
        await service.read();
        await _deliverNative(
          MethodChannelMainWindowVisibility.visibilityChangedEvent,
          <String, Object?>{'visible': false},
        );
        service.detach();
      });

      expect(probe.created, 0);
      expect(probe.hasActiveTimers, isFalse);
    });

    test('the production instance honors overrides and debugReset removes handlers', () async {
      final fake = _FakeMainWindowVisibility();
      addTearDown(fake.dispose);

      MainWindowVisibility.debugOverrideInstance(fake);
      expect(MainWindowVisibility.instance, same(fake));
      MainWindowVisibility.debugOverrideInstance(null);
      expect(MainWindowVisibility.instance, isA<MethodChannelMainWindowVisibility>());

      final recorder = _WindowChannel()..install();
      addTearDown(recorder.remove);

      final production = MainWindowVisibility.instance;
      production.attach();
      expect(await production.read(), isTrue);
      expect(production.visibility.value, isTrue);

      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': false},
      );
      expect(production.visibility.value, isFalse);

      MainWindowVisibility.debugReset();
      expect(production.visibility.value, isNull);

      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      expect(
        production.visibility.value,
        isNull,
        reason: 'debugReset must detach the production handler and clear its value',
      );

      final fresh = MainWindowVisibility.instance;
      expect(fresh, isA<MethodChannelMainWindowVisibility>());
      fresh.attach();
      expect(await fresh.read(), isTrue);
      expect(fresh.visibility.value, isTrue);
    });
  });
}
