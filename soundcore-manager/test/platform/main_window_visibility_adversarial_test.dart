// Adversarial inputs and timings for the main-window visibility service.
//
// The contract suite covers the happy path and the first-order races. This
// file drives the edges implementations tend to miss: session changes while a
// query is in flight, re-entrant detach from a listener, several pushes racing
// one query, every failure shape, handler removal and re-install across
// cycles, debugReset while overridden, and the outbound-traffic guarantee.

import 'dart:async';

import 'package:anker_recorder/platform/main_window_visibility.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/timer_probe.dart';

const MethodChannel _channel = MethodChannel(
  MethodChannelMainWindowVisibility.channelName,
);

/// Answers outbound calls on `soundcore/window` and records every one.
class _WindowChannel {
  _WindowChannel({Future<Object?> Function(MethodCall call)? reply})
    : _reply = reply ?? _defaultReply;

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

  test(
    'detach clears and notifies, and re-attach accepts the same value again',
    () async {
      final recorder = _WindowChannel()..install();
      addTearDown(recorder.remove);
      final service = MethodChannelMainWindowVisibility(channel: _channel);
      addTearDown(service.detach);
      service.attach();

      final changes = <bool?>[];
      void listener() => changes.add(service.visibility.value);
      service.visibility.addListener(listener);
      addTearDown(() => service.visibility.removeListener(listener));

      expect(await service.read(), isTrue);
      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      expect(changes, <bool?>[true]);

      service.detach();
      expect(service.visibility.value, isNull);
      expect(changes, <bool?>[true, null]);

      // A push arriving while detached must not resurrect the previous state.
      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': false},
      );
      expect(service.visibility.value, isNull);
      expect(changes, <bool?>[true, null]);

      service.attach();
      expect(service.visibility.value, isNull);
      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': false},
      );
      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      expect(changes, <bool?>[true, null, false, true]);

      service.detach();
      service.detach();
      expect(changes, <bool?>[true, null, false, true, null]);

      service.attach();
      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      expect(service.visibility.value, isTrue);
      expect(changes, <bool?>[true, null, false, true, null, true]);
    },
  );

  test(
    'a query started before detach cannot overwrite a newer session push',
    () async {
      final queryStarted = Completer<void>();
      final queryReply = Completer<Object?>();
      final recorder = _WindowChannel(
        reply: (MethodCall call) {
          if (!queryStarted.isCompleted) queryStarted.complete();
          return queryReply.future;
        },
      )..install();
      addTearDown(recorder.remove);

      final service = MethodChannelMainWindowVisibility(channel: _channel);
      addTearDown(service.detach);
      service.attach();
      final changes = <bool?>[];
      void listener() => changes.add(service.visibility.value);
      service.visibility.addListener(listener);
      addTearDown(() => service.visibility.removeListener(listener));

      final pendingRead = service.read();
      await queryStarted.future;
      service.detach();
      service.attach();
      expect(service.visibility.value, isNull);

      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': false},
      );
      expect(service.visibility.value, isFalse);

      queryReply.complete(<String, Object?>{'visible': true});
      expect(
        await pendingRead,
        isFalse,
        reason: 'the obsolete session query must return the current push value',
      );
      expect(service.visibility.value, isFalse);
      expect(changes, <bool?>[false]);
    },
  );

  test('an in-flight query loses to multiple later pushes', () async {
    final queryStarted = Completer<void>();
    final queryReply = Completer<Object?>();
    final recorder = _WindowChannel(
      reply: (MethodCall call) {
        if (!queryStarted.isCompleted) queryStarted.complete();
        return queryReply.future;
      },
    )..install();
    addTearDown(recorder.remove);

    final service = MethodChannelMainWindowVisibility(channel: _channel);
    addTearDown(service.detach);
    service.attach();
    final changes = <bool?>[];
    void listener() => changes.add(service.visibility.value);
    service.visibility.addListener(listener);
    addTearDown(() => service.visibility.removeListener(listener));

    final pendingRead = service.read();
    await queryStarted.future;
    await _deliverNative(
      MethodChannelMainWindowVisibility.visibilityChangedEvent,
      <String, Object?>{'visible': false},
    );
    await _deliverNative(
      MethodChannelMainWindowVisibility.visibilityChangedEvent,
      <String, Object?>{'visible': true},
    );

    queryReply.complete(<String, Object?>{'visible': false});
    expect(await pendingRead, isTrue);
    expect(service.visibility.value, isTrue);
    expect(changes, <bool?>[false, true]);
  });

  test('an old session query completing last never overwrites a new session result', () async {
    final started = <Completer<void>>[];
    final replies = <Completer<Object?>>[];
    final recorder = _WindowChannel(
      reply: (MethodCall call) {
        final gate = Completer<void>();
        final reply = Completer<Object?>();
        started.add(gate);
        replies.add(reply);
        gate.complete();
        return reply.future;
      },
    )..install();
    addTearDown(recorder.remove);

    final service = MethodChannelMainWindowVisibility(channel: _channel);
    addTearDown(service.detach);
    service.attach();
    final changes = <bool?>[];
    void listener() => changes.add(service.visibility.value);
    service.visibility.addListener(listener);
    addTearDown(() => service.visibility.removeListener(listener));

    final firstRead = service.read();
    await started[0].future;
    service.detach();
    service.attach();

    final secondRead = service.read();
    await started[1].future;
    replies[1].complete(<String, Object?>{'visible': false});
    expect(await secondRead, isFalse);
    expect(service.visibility.value, isFalse);

    replies[0].complete(<String, Object?>{'visible': true});
    expect(await firstRead, isFalse);
    expect(service.visibility.value, isFalse);
    expect(changes, <bool?>[false]);
  });

  test(
    'a listener detaching the service during a push leaves it cleanly detached',
    () async {
      final recorder = _WindowChannel()..install();
      addTearDown(recorder.remove);
      final service = MethodChannelMainWindowVisibility(channel: _channel);
      addTearDown(service.detach);
      service.attach();

      final changes = <bool?>[];
      var detached = false;
      void listener() {
        changes.add(service.visibility.value);
        if (!detached && service.visibility.value == false) {
          detached = true;
          service.detach();
        }
      }

      service.visibility.addListener(listener);
      addTearDown(() => service.visibility.removeListener(listener));

      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': false},
      );
      expect(detached, isTrue);
      expect(service.visibility.value, isNull);
      expect(changes, <bool?>[false, null]);

      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      expect(service.visibility.value, isNull);
      expect(changes, <bool?>[false, null]);

      service.attach();
      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      expect(service.visibility.value, isTrue);
      expect(changes, <bool?>[false, null, true]);
    },
  );

  test('every read failure returns quietly, preserves a known value and creates no timer', () async {
    final logs = _captureDebugPrint();
    final probe = TimerProbe();
    final recorder = _WindowChannel(
      reply: (MethodCall call) async => <String, Object?>{'visible': false},
    )..install();
    addTearDown(recorder.remove);

    final service = MethodChannelMainWindowVisibility(channel: _channel);
    addTearDown(service.detach);
    service.attach();

    await probe.run(() async {
      expect(await service.read(), isFalse);
      expect(service.visibility.value, isFalse);

      recorder.setReply(
        (MethodCall call) async =>
            throw PlatformException(code: 'failed', message: 'query failed'),
      );
      expect(await service.read(), isFalse);
      expect(service.visibility.value, isFalse);

      recorder.setReply(
        (MethodCall call) async => throw MissingPluginException(),
      );
      expect(await service.read(), isFalse);
      final logCount = logs.length;
      for (var i = 0; i < 3; i++) {
        expect(await service.read(), isFalse);
      }
      expect(
        logs.length,
        logCount,
        reason: 'repeated unavailable reads must stay quiet',
      );

      recorder.setReply(
        (MethodCall call) async => throw StateError('transport failure'),
      );
      expect(await service.read(), isFalse);
      expect(service.visibility.value, isFalse);

      final malformed = <Object?>[
        null,
        'false',
        <String, Object?>{},
        <String, Object?>{'visible': 'false'},
        <String, Object?>{'visible': 0},
        <String, Object?>{'visible': null},
        <Object?>['visible', false],
      ];
      for (final payload in malformed) {
        recorder.setReply((MethodCall call) async => payload);
        final result = await service.read();
        expect(
          service.visibility.value,
          isFalse,
          reason: 'a malformed reply must not erase a known value',
        );
        expect(
          result,
          isNot(true),
          reason: 'a malformed reply must not fabricate a visible state',
        );
      }
    });

    expect(probe.created, 0);
    expect(probe.hasActiveTimers, isFalse);
  });

  test(
    'attach, detach and pushes send nothing; reads send only the query',
    () async {
      final recorder = _WindowChannel()..install();
      addTearDown(recorder.remove);
      final service = MethodChannelMainWindowVisibility(channel: _channel);
      addTearDown(service.detach);

      service.attach();
      service.attach();
      service.detach();
      service.attach();
      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': false},
      );
      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      await _deliverNative('someOtherMethod', <String, Object?>{
        'visible': false,
      });
      service.detach();
      service.attach();
      expect(
        recorder.calls,
        isEmpty,
        reason: 'lifecycle and pushes must never emit outbound method calls',
      );

      expect(await service.read(), isTrue);
      service.detach();
      service.attach();
      expect(await service.read(), isTrue);
      expect(recorder.calls, hasLength(2));
      expect(
        recorder.methods,
        everyElement(MethodChannelMainWindowVisibility.visibleMethod),
      );
      service.detach();
      service.detach();
    },
  );

  test('malformed pushes and foreign methods never move the signal', () async {
    final recorder = _WindowChannel()..install();
    addTearDown(recorder.remove);
    final service = MethodChannelMainWindowVisibility(channel: _channel);
    addTearDown(service.detach);
    service.attach();
    final changes = <bool?>[];
    void listener() => changes.add(service.visibility.value);
    service.visibility.addListener(listener);
    addTearDown(() => service.visibility.removeListener(listener));

    await _deliverNative(
      MethodChannelMainWindowVisibility.visibilityChangedEvent,
      <String, Object?>{'visible': false},
    );
    expect(service.visibility.value, isFalse);

    final malformed = <Object?>[
      null,
      true,
      42,
      'false',
      <String, Object?>{},
      <String, Object?>{'visible': 'false'},
      <String, Object?>{'visible': 0},
      <String, Object?>{'visible': null},
      <Object?>['visible', true],
    ];
    for (final payload in malformed) {
      await _deliverNative(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        payload,
      );
    }
    for (final method in const <String>[
      'applyWindowPreferences',
      'subscribe',
      'unsubscribe',
      'someOtherEvent',
      'windowVisibilityChangedExtra',
    ]) {
      await _deliverNative(method, <String, Object?>{'visible': true});
    }

    expect(service.visibility.value, isFalse);
    expect(changes, <bool?>[false]);

    await _deliverNative(
      MethodChannelMainWindowVisibility.visibilityChangedEvent,
      <String, Object?>{'visible': true},
    );
    expect(service.visibility.value, isTrue);
    expect(changes, <bool?>[false, true]);
  });

  test('missing native channel keeps warnings quiet across repeated reads and sessions', () async {
    final logs = _captureDebugPrint();
    final service = MethodChannelMainWindowVisibility(channel: _channel);
    addTearDown(service.detach);
    service.attach();

    expect(await service.read(), isNull);
    final settled = logs.length;
    expect(settled, lessThanOrEqualTo(1));
    for (var i = 0; i < 5; i++) {
      expect(await service.read(), isNull);
    }
    expect(logs.length, settled);

    service.detach();
    service.attach();
    expect(await service.read(), isNull);
    final afterReattach = logs.length;
    for (var i = 0; i < 5; i++) {
      expect(await service.read(), isNull);
    }
    expect(logs.length, afterReattach);
  });

  test('debugReset clears an active override and detaches the production instance', () async {
    final recorder = _WindowChannel()..install();
    addTearDown(recorder.remove);

    final production = MainWindowVisibility.instance;
    production.attach();
    expect(await production.read(), isTrue);
    expect(production.visibility.value, isTrue);

    final fake = _FakeMainWindowVisibility();
    addTearDown(fake.dispose);
    MainWindowVisibility.debugOverrideInstance(fake);
    expect(MainWindowVisibility.instance, same(fake));

    MainWindowVisibility.debugReset();
    final afterReset = MainWindowVisibility.instance;
    expect(afterReset, isNot(same(fake)));
    expect(afterReset, isA<MethodChannelMainWindowVisibility>());
    expect(production.visibility.value, isNull);

    await _deliverNative(
      MethodChannelMainWindowVisibility.visibilityChangedEvent,
      <String, Object?>{'visible': false},
    );
    expect(
      production.visibility.value,
      isNull,
      reason:
          'debugReset must remove the production handler even while overridden',
    );

    final fresh = MainWindowVisibility.instance;
    fresh.attach();
    addTearDown(fresh.detach);
    expect(await fresh.read(), isTrue);
    expect(fresh.visibility.value, isTrue);
  });
}
