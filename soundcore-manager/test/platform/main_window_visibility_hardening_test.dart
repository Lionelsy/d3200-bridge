// Hardening coverage for the main-window visibility service: malformed
// StandardMethodCodec envelopes hit the generic fallback without timers,
// invalid native pushes during a pending query do not advance the revision,
// extra map keys are accepted, and detached handlers ignore pushes.

import 'dart:async';

import 'package:anker_recorder/platform/main_window_visibility.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/timer_probe.dart';

const MethodChannel _channel = MethodChannel(
  MethodChannelMainWindowVisibility.channelName,
);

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    MainWindowVisibility.debugReset();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, null);
    messenger.setMockMessageHandler(
      MethodChannelMainWindowVisibility.channelName,
      null,
    );
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, null);
    messenger.setMockMessageHandler(
      MethodChannelMainWindowVisibility.channelName,
      null,
    );
    MainWindowVisibility.debugReset();
  });

  test('malformed envelope takes the generic catch and returns the current value without timers', () async {
    final methods = <String>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMessageHandler(
      MethodChannelMainWindowVisibility.channelName,
      (ByteData? message) async {
        if (message != null) {
          methods.add(
            const StandardMethodCodec().decodeMethodCall(message).method,
          );
        }
        // Byte 9 is not a valid StandardMethodCodec envelope tag.
        return ByteData.sublistView(Uint8List.fromList(<int>[9]));
      },
    );
    addTearDown(() {
      messenger.setMockMessageHandler(
        MethodChannelMainWindowVisibility.channelName,
        null,
      );
    });

    final service = MethodChannelMainWindowVisibility(channel: _channel);
    addTearDown(service.detach);
    final probe = TimerProbe();
    addTearDown(probe.cancelAll);

    final unknown = await probe.run(() => service.read());
    expect(unknown, isNull);
    expect(service.visibility.value, isNull);
    expect(probe.created, 0);
    expect(probe.hasActiveTimers, isFalse);

    service.attach();
    await _deliverNative(
      MethodChannelMainWindowVisibility.visibilityChangedEvent,
      <String, Object?>{'visible': true},
    );
    expect(service.visibility.value, isTrue);

    final known = await probe.run(() => service.read());
    expect(known, isTrue, reason: 'malformed reply keeps the current value');
    expect(service.visibility.value, isTrue);
    expect(probe.created, 0);
    expect(probe.hasActiveTimers, isFalse);
    expect(methods, <String>[
      MethodChannelMainWindowVisibility.visibleMethod,
      MethodChannelMainWindowVisibility.visibleMethod,
    ]);
  });

  test('invalid pushes during a pending query do not advance the revision', () async {
    final queryStarted = Completer<void>();
    final queryGate = Completer<Object?>();
    final recorder = _WindowChannel(
      reply: (call) async {
        if (call.method == MethodChannelMainWindowVisibility.visibleMethod) {
          if (!queryStarted.isCompleted) queryStarted.complete();
          return queryGate.future;
        }
        return null;
      },
    )..install();
    addTearDown(recorder.remove);
    final service = MethodChannelMainWindowVisibility(channel: _channel);
    addTearDown(service.detach);
    service.attach();

    final pending = service.read();
    await queryStarted.future.timeout(const Duration(seconds: 2));

    // Malformed payloads and a foreign method while the query is in flight.
    await _deliverNative(
      MethodChannelMainWindowVisibility.visibilityChangedEvent,
      <String, Object?>{'visible': 'yes'},
    );
    await _deliverNative(
      MethodChannelMainWindowVisibility.visibilityChangedEvent,
      <String, Object?>{},
    );
    await _deliverNative(
      'someOtherMethod',
      <String, Object?>{'visible': true},
    );
    await _deliverNative(
      MethodChannelMainWindowVisibility.visibilityChangedEvent,
      null,
    );
    expect(service.visibility.value, isNull);

    // Extra map keys are accepted and the query answer still lands.
    queryGate.complete(<String, Object?>{'visible': true, 'extra': 1});
    expect(await pending.timeout(const Duration(seconds: 2)), isTrue);
    expect(service.visibility.value, isTrue);

    // Again while the signal already has a known value: invalid pushes must
    // not bump the revision or the next answer would be dropped.
    final query2Started = Completer<void>();
    final queryGate2 = Completer<Object?>();
    recorder.setReply((call) async {
      if (call.method == MethodChannelMainWindowVisibility.visibleMethod) {
        if (!query2Started.isCompleted) query2Started.complete();
        return queryGate2.future;
      }
      return null;
    });
    final pending2 = service.read();
    await query2Started.future.timeout(const Duration(seconds: 2));
    await _deliverNative(
      MethodChannelMainWindowVisibility.visibilityChangedEvent,
      <String, Object?>{'visible': 0},
    );
    await _deliverNative(
      'foreign',
      <String, Object?>{'visible': false},
    );
    expect(service.visibility.value, isTrue);

    queryGate2.complete(<String, Object?>{'visible': false});
    expect(await pending2.timeout(const Duration(seconds: 2)), isFalse);
    expect(service.visibility.value, isFalse);
  });

  test('extra keys are accepted in pushes and detached or malformed pushes are ignored', () async {
    final recorder = _WindowChannel()..install();
    addTearDown(recorder.remove);
    final service = MethodChannelMainWindowVisibility(channel: _channel);
    addTearDown(service.detach);
    service.attach();

    await _deliverNative(
      MethodChannelMainWindowVisibility.visibilityChangedEvent,
      <String, Object?>{'visible': true, 'extra': 1},
    );
    expect(service.visibility.value, isTrue);

    await _deliverNative(
      MethodChannelMainWindowVisibility.visibilityChangedEvent,
      <String, Object?>{'visible': false, 'extra': <String, Object?>{'n': 1}},
    );
    expect(service.visibility.value, isFalse);

    // Detach removes the handler and clears the value; pushes are ignored.
    service.detach();
    expect(service.visibility.value, isNull);
    await _deliverNative(
      MethodChannelMainWindowVisibility.visibilityChangedEvent,
      <String, Object?>{'visible': true, 'extra': 1},
    );
    expect(service.visibility.value, isNull);

    service.attach();
    await _deliverNative(
      MethodChannelMainWindowVisibility.visibilityChangedEvent,
      <String, Object?>{'visible': 'true', 'extra': 1},
    );
    await _deliverNative(
      'unknownPush',
      <String, Object?>{'visible': true},
    );
    expect(service.visibility.value, isNull);

    await _deliverNative(
      MethodChannelMainWindowVisibility.visibilityChangedEvent,
      <String, Object?>{'visible': true, 'extra': 1},
    );
    expect(service.visibility.value, isTrue);

    service.detach();
    expect(service.visibility.value, isNull);
  });
}
