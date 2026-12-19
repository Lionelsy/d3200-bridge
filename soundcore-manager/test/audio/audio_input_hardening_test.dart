// Hardening coverage for the default-input adapter: AudioInputStatus value
// semantics, malformed StandardMethodCodec envelopes degrading through the
// generic error path, the production disk read/write path, and containment of
// both synchronous and asynchronous alert failures from the pause event.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/audio_input_service.dart';
import 'package:anker_recorder/platform/system_notification.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const MethodChannel _channel = MethodChannel(
  MethodChannelAudioInputService.channelName,
);

Future<void> _waitUntil(bool Function() condition, String what) async {
  for (var i = 0; i < 400; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
  fail('timed out waiting for $what');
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

class _ThrowingNotify extends SystemNotifications {
  _ThrowingNotify(this.mode) : super.test();

  final String mode;
  final List<AppNotificationKind> kinds = <AppNotificationKind>[];

  @override
  Future<void> notify(
    AppNotificationKind kind, {
    String? title,
    String? body,
    String? reason,
    bool background = false,
    Duration? elapsed,
    bool Function()? isCancelled,
  }) {
    kinds.add(kind);
    if (mode == 'sync') {
      throw StateError('synchronous notify failure');
    }
    return Future<void>.error(StateError('asynchronous notify failure'));
  }
}

Future<void> _deliverNative(String method, [Object? arguments]) async {
  final data = const StandardMethodCodec().encodeMethodCall(
    MethodCall(method, arguments),
  );
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
        MethodChannelAudioInputService.channelName,
        data,
        (ByteData? _) {},
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(AudioInputService.debugResetInstanceState);
  tearDown(AudioInputService.debugResetInstanceState);

  test('AudioInputStatus equality and hashCode include every field', () {
    const base = AudioInputStatus(
      supported: true,
      pluginInstalled: true,
      deviceId: 42,
      isDefault: true,
      defaultInputName: 'soundcore Work',
    );
    const same = AudioInputStatus(
      supported: true,
      pluginInstalled: true,
      deviceId: 42,
      isDefault: true,
      defaultInputName: 'soundcore Work',
    );
    expect(same, base);
    expect(same.hashCode, base.hashCode);

    final variants = <AudioInputStatus>[
      const AudioInputStatus(
        supported: false,
        pluginInstalled: true,
        deviceId: 42,
        isDefault: true,
        defaultInputName: 'soundcore Work',
      ),
      const AudioInputStatus(
        supported: true,
        pluginInstalled: false,
        deviceId: 42,
        isDefault: true,
        defaultInputName: 'soundcore Work',
      ),
      const AudioInputStatus(
        supported: true,
        pluginInstalled: true,
        deviceId: null,
        isDefault: true,
        defaultInputName: 'soundcore Work',
      ),
      const AudioInputStatus(
        supported: true,
        pluginInstalled: true,
        deviceId: 42,
        isDefault: null,
        defaultInputName: 'soundcore Work',
      ),
      const AudioInputStatus(
        supported: true,
        pluginInstalled: true,
        deviceId: 42,
        isDefault: true,
        defaultInputName: 'Other Mic',
      ),
    ];
    for (final variant in variants) {
      expect(variant, isNot(base));
      expect(variant.hashCode, isNot(base.hashCode));
    }
  });

  test('malformed method-codec envelope degrades all channel methods to failure values', () async {
    final methods = <String>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMessageHandler(
      MethodChannelAudioInputService.channelName,
      (ByteData? message) async {
        if (message != null) {
          final call = const StandardMethodCodec().decodeMethodCall(message);
          methods.add(call.method);
        }
        // Byte 9 is not a valid StandardMethodCodec envelope tag.
        return ByteData.sublistView(Uint8List.fromList(<int>[9]));
      },
    );
    addTearDown(() {
      messenger.setMockMessageHandler(
        MethodChannelAudioInputService.channelName,
        null,
      );
    });

    final service = MethodChannelAudioInputService(
      channel: _channel,
      readAutoRestore: () async => true,
      writeAutoRestore: (_) async {},
    );
    addTearDown(service.dispose);

    final status = await service.refresh();
    expect(status, const AudioInputStatus.unknown());
    expect(status.supported, isFalse);
    expect(status.isDefault, isNull);

    expect(await service.setDefault(), isFalse);
    expect(await service.openSettings(), isFalse);

    // _invokeSwallowing via ensureAutoRestoreLoaded must not throw.
    expect(await service.ensureAutoRestoreLoaded(), isTrue);
    expect(
      methods,
      contains(MethodChannelAudioInputService.setAutoRestoreMethod),
    );

    final seen = <AudioInputStatus>[];
    service.start(seen.add);
    await _waitUntil(
      () => methods.contains(MethodChannelAudioInputService.subscribeMethod),
      'subscribe attempt',
    );
    await _waitUntil(
      () => methods.contains(MethodChannelAudioInputService.statusMethod),
      'status poll',
    );
    service.stop();
    expect(seen, isEmpty, reason: 'malformed replies never reach the callback');
    expect(methods, contains(MethodChannelAudioInputService.subscribeMethod));
  });

  test('production disk read path loads auto-restore and pushes setAutoRestore', () async {
    final dir = Directory.systemTemp
        .createTempSync('anker_audio_input_hardening_');
    final settingsFile = File(p.join(dir.path, 'app_settings.json'));
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <({String method, Object? arguments})>[];

    await AppSettingsStore.debugDrainPendingWrites();
    AppSettingsStore.debugFileOverride = settingsFile;
    addTearDown(() async {
      messenger.setMockMethodCallHandler(_channel, null);
      await AppSettingsStore.debugDrainPendingWrites();
      AppSettingsStore.debugFileOverride = null;
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    settingsFile.writeAsStringSync(
      jsonEncode(<String, Object?>{
        'autoRestoreDefaultInput': true,
        'silentStart': true,
      }),
    );
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add((method: call.method, arguments: call.arguments));
      if (call.method == MethodChannelAudioInputService.setAutoRestoreMethod) {
        return true;
      }
      return null;
    });

    AudioInputService.debugResetInstanceState();
    final service = MethodChannelAudioInputService(channel: _channel);
    addTearDown(service.dispose);

    expect(await service.ensureAutoRestoreLoaded(), isTrue);
    expect(service.autoRestoreDefaultInput, isTrue);
    expect(
      calls
          .where((c) => c.method == MethodChannelAudioInputService.setAutoRestoreMethod)
          .map((c) => c.arguments)
          .toList(),
      <Object?>[true],
    );

    // Production write path flips the setting and preserves unrelated keys.
    await service.setAutoRestoreDefaultInput(false);
    expect(service.autoRestoreDefaultInput, isFalse);
    expect(
      calls
          .where((c) => c.method == MethodChannelAudioInputService.setAutoRestoreMethod)
          .map((c) => c.arguments)
          .toList(),
      <Object?>[true, false],
    );
    final afterWrite =
        jsonDecode(settingsFile.readAsStringSync()) as Map<String, dynamic>;
    expect(
      afterWrite['autoRestoreDefaultInput'],
      isNull,
      reason: 'the opt-in default false is omitted from the encoded map',
    );
    expect(
      afterWrite['silentStart'],
      isTrue,
      reason: 'unrelated settings keys must survive the partial write',
    );

    // Reset the shared cache and read the new disk value from scratch.
    AudioInputService.debugResetInstanceState();
    final fresh = MethodChannelAudioInputService(channel: _channel);
    addTearDown(fresh.dispose);
    expect(await fresh.ensureAutoRestoreLoaded(), isFalse);
    expect(fresh.autoRestoreDefaultInput, isFalse);
    expect(
      calls
          .where((c) => c.method == MethodChannelAudioInputService.setAutoRestoreMethod)
          .map((c) => c.arguments)
          .toList(),
      <Object?>[true, false, false],
    );
  });

  for (final mode in <String>['sync', 'async']) {
    test('autoRestorePaused alert failure ($mode) does not escape', () async {
      final logs = _captureLogs();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final methods = <String>[];
      messenger.setMockMethodCallHandler(_channel, (call) async {
        methods.add(call.method);
        if (call.method == MethodChannelAudioInputService.subscribeMethod) {
          return true;
        }
        if (call.method == MethodChannelAudioInputService.statusMethod) {
          return <String, Object?>{
            'supported': true,
            'pluginInstalled': false,
            'isDefault': false,
          };
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(_channel, null);
      });

      final notifications = _ThrowingNotify(mode);
      SystemNotifications.debugOverrideInstance(notifications);
      addTearDown(() => SystemNotifications.debugOverrideInstance(null));

      final service = MethodChannelAudioInputService(channel: _channel);
      addTearDown(service.dispose);
      service.start((_) {});
      await _waitUntil(
        () =>
            methods.contains(MethodChannelAudioInputService.subscribeMethod) &&
            methods.contains(MethodChannelAudioInputService.statusMethod),
        'start subscribed and polled',
      );

      await _deliverNative(MethodChannelAudioInputService.autoRestorePausedEvent);
      await _waitUntil(
        () =>
            notifications.kinds.isNotEmpty &&
            logs.contains('[AudioInput] pause alert failed'),
        'first pause alert failure contained',
      );

      expect(notifications.kinds, <AppNotificationKind>[
        AppNotificationKind.inputGuardPaused,
      ]);
      expect(
        logs,
        contains('[AudioInput] pause alert failed'),
        reason: 'the alert failure is logged and contained',
      );

      // A second pause event must still reach notify (no broken state).
      await _deliverNative(MethodChannelAudioInputService.autoRestorePausedEvent);
      await _waitUntil(
        () => notifications.kinds.length == 2,
        'second pause alert delivered',
      );
      expect(notifications.kinds, hasLength(2));
      service.stop();
    });
  }
}
