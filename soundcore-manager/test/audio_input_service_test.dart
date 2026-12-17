// Contract for the `soundcore/audioInput` Dart adapter and the controller
// wiring that projects it onto the narrow `audioInput` signal.
//
// The native HAL probe (bundle-ID lookup, default-input comparison, listener
// lifecycle) is covered by `macos/RunnerTests/AudioInputMonitorTests.swift`.
// These tests never reach CoreAudio: every call goes through the test binary
// messenger or an injected fake service.

import 'package:anker_recorder/platform/audio_input_service.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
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

class _FakeAudioInputService implements AudioInputService {
  AudioInputStatus refreshResult = const AudioInputStatus.unknown();
  bool setDefaultResult = false;
  bool openSettingsResult = true;
  bool autoRestoreValue = false;

  int startCalls = 0;
  int stopCalls = 0;
  int refreshCalls = 0;
  int setDefaultCalls = 0;
  int openSettingsCalls = 0;
  int disposeCalls = 0;
  int ensureAutoRestoreCalls = 0;
  int setAutoRestoreCalls = 0;
  int seedAutoRestoreCalls = 0;

  void Function(AudioInputStatus)? onChange;

  @override
  void start(void Function(AudioInputStatus) onChange) {
    startCalls++;
    this.onChange = onChange;
  }

  @override
  void stop() {
    stopCalls++;
    onChange = null;
  }

  @override
  Future<AudioInputStatus> refresh() async {
    refreshCalls++;
    return refreshResult;
  }

  @override
  Future<bool> setDefault() async {
    setDefaultCalls++;
    return setDefaultResult;
  }

  @override
  Future<bool> openSettings() async {
    openSettingsCalls++;
    return openSettingsResult;
  }

  @override
  bool get autoRestoreDefaultInput => autoRestoreValue;

  @override
  Future<bool> ensureAutoRestoreLoaded() async {
    ensureAutoRestoreCalls++;
    return autoRestoreValue;
  }

  @override
  Future<void> setAutoRestoreDefaultInput(bool value) async {
    setAutoRestoreCalls++;
    autoRestoreValue = value;
  }

  @override
  void seedAutoRestoreDefaultInput(bool value) {
    seedAutoRestoreCalls++;
    autoRestoreValue = value;
  }

  @override
  void dispose() {
    disposeCalls++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('channel contract', () {
    test('parses the full native status map', () {
      final status = AudioInputStatus.fromChannel(_statusMap());

      expect(status.supported, isTrue);
      expect(status.pluginInstalled, isTrue);
      expect(status.deviceId, 42);
      expect(status.isDefault, isFalse);
      expect(status.defaultInputName, 'MacBook Pro 麦克风');
      expect(status.needsAttention, isTrue);
    });

    test('isDefault stays tri-state and never alerts when it is unknown', () {
      final asDefault = AudioInputStatus.fromChannel(_statusMap(isDefault: true));
      expect(asDefault.isDefault, isTrue);
      expect(asDefault.needsAttention, isFalse);

      final missing = AudioInputStatus.fromChannel(const <String, Object?>{
        'supported': true,
        'pluginInstalled': true,
        'deviceID': 42,
      });
      expect(missing.isDefault, isNull);
      expect(missing.needsAttention, isFalse);

      final nulled = AudioInputStatus.fromChannel(_statusMap(isDefault: null));
      expect(nulled.isDefault, isNull);
      expect(nulled.needsAttention, isFalse);

      final mistyped = AudioInputStatus.fromChannel(
        _statusMap(isDefault: 'false'),
      );
      expect(mistyped.isDefault, isNull);
      expect(mistyped.needsAttention, isFalse);
    });

    test('isDefault=false survives a missing device, attention does not', () {
      // The native probe reports `false` even when the driver is missing: the
      // system default really is some other device. Attention stays gated on
      // a usable virtual microphone.
      final noDriver = AudioInputStatus.fromChannel(const <String, Object?>{
        'supported': true,
        'pluginInstalled': false,
        'isDefault': false,
      });
      expect(noDriver.pluginInstalled, isFalse);
      expect(noDriver.deviceId, isNull);
      expect(noDriver.isDefault, isFalse);
      expect(noDriver.needsAttention, isFalse);
    });

    test('malformed payloads degrade to the conservative unknown state', () {
      for (final raw in <Object?>[null, 'x', 42, <Object?>[]]) {
        expect(
          AudioInputStatus.fromChannel(raw),
          const AudioInputStatus.unknown(),
          reason: 'raw=$raw',
        );
      }

      final gated = AudioInputStatus.fromChannel(const <String, Object?>{
        'supported': false,
        'pluginInstalled': true,
        'deviceID': 7,
      });
      expect(gated.supported, isFalse);
      expect(gated.pluginInstalled, isFalse);
      expect(gated.deviceId, isNull);
      expect(gated.isDefault, isNull);
      expect(gated.needsAttention, isFalse);
    });

    test('defaultInputName is display-only and normalized', () {
      expect(
        AudioInputStatus.fromChannel(
          _statusMap(defaultInputName: '  MacBook Pro 麦克风  '),
        ).defaultInputName,
        'MacBook Pro 麦克风',
      );
      expect(
        AudioInputStatus.fromChannel(
          _statusMap(defaultInputName: '   '),
        ).defaultInputName,
        isNull,
      );
      expect(
        AudioInputStatus.fromChannel(
          _statusMap(defaultInputName: 42),
        ).defaultInputName,
        isNull,
      );
    });

    test('a missing native handler reads as unknown, never as attention', () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_channel, null);
      addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

      final service = MethodChannelAudioInputService(channel: _channel);

      expect(await service.refresh(), const AudioInputStatus.unknown());
    });

    test('native failures answer false instead of faking success', () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
      messenger.setMockMethodCallHandler(_channel, (call) async {
        throw PlatformException(code: 'hal', message: 'denied');
      });

      final service = MethodChannelAudioInputService(channel: _channel);

      expect(await service.setDefault(), isFalse);
      expect(await service.openSettings(), isFalse);
    });

    test('setDefault and openSettings trust only a true reply', () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
      messenger.setMockMethodCallHandler(
        _channel,
        (call) async =>
            call.method == MethodChannelAudioInputService.setDefaultMethod
            ? 1
            : 'true',
      );

      final service = MethodChannelAudioInputService(channel: _channel);
      expect(await service.setDefault(), isFalse);
      expect(await service.openSettings(), isFalse);

      messenger.setMockMethodCallHandler(_channel, (call) async => true);
      expect(await service.setDefault(), isTrue);
      expect(await service.openSettings(), isTrue);
    });
  });

  group('start, subscription and the fallback poll', () {
    // Wire names of the push subscription. The Dart adapter constants that
    // carry them are pinned by the native-source contract test; literals here
    // keep this file checking the protocol, not the same constant twice.
    const String subscribeMethod = 'subscribe';
    const String unsubscribeMethod = 'unsubscribe';

    /// One handler that answers every audio-input method. Only `status` is
    /// counted, so a subscription call can never be mistaken for a poll.
    ({int status, int subscribe, int unsubscribe}) counts(
      List<String> methods,
    ) => (
      status: methods
          .where((m) => m == MethodChannelAudioInputService.statusMethod)
          .length,
      subscribe: methods.where((m) => m == subscribeMethod).length,
      unsubscribe: methods.where((m) => m == unsubscribeMethod).length,
    );

    testWidgets('start subscribes once and polls once immediately', (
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
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

      final service = MethodChannelAudioInputService(channel: _channel);
      addTearDown(service.dispose);
      final seen = <AudioInputStatus>[];
      service.start(seen.add);
      await tester.pump();

      final calls = counts(methods);
      expect(calls.status, 1, reason: 'start() must query the native status at once');
      expect(
        calls.subscribe,
        1,
        reason: 'start() must subscribe to the native status push',
      );
      expect(seen, hasLength(1));
      expect(seen.single.needsAttention, isTrue);
    });

    testWidgets('identical consecutive statuses notify once', (tester) async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final methods = <String>[];
      messenger.setMockMethodCallHandler(_channel, (call) async {
        methods.add(call.method);
        if (call.method == MethodChannelAudioInputService.statusMethod) {
          return _statusMap();
        }
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

      final service = MethodChannelAudioInputService(channel: _channel);
      addTearDown(service.dispose);
      final seen = <AudioInputStatus>[];
      service.start(seen.add);
      await tester.pump();
      expect(seen, hasLength(1));

      await tester.pump(MethodChannelAudioInputService.pollInterval);
      await tester.pump();
      expect(
        counts(methods).status,
        2,
        reason: 'the periodic fallback timer must poll again',
      );
      expect(seen, hasLength(1), reason: 'identical status must not notify');
    });

    testWidgets('a changed status notifies again on the next poll', (
      tester,
    ) async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var asDefault = false;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method == MethodChannelAudioInputService.statusMethod) {
          return _statusMap(isDefault: asDefault);
        }
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

      final service = MethodChannelAudioInputService(channel: _channel);
      addTearDown(service.dispose);
      final seen = <AudioInputStatus>[];
      service.start(seen.add);
      await tester.pump();
      expect(seen, hasLength(1));

      asDefault = true;
      await tester.pump(MethodChannelAudioInputService.pollInterval);
      await tester.pump();
      expect(seen, hasLength(2));
      expect(seen.last.isDefault, isTrue);
    });

    testWidgets('dispose cancels the poll timer and releases the subscription', (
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
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

      final service = MethodChannelAudioInputService(channel: _channel);
      service.start((_) {});
      await tester.pump();
      expect(counts(methods).status, 1);

      service.dispose();
      await tester.pump();
      await tester.pump(MethodChannelAudioInputService.pollInterval);
      await tester.pump();

      expect(
        counts(methods).status,
        1,
        reason: 'no status query may outlive dispose()',
      );
      expect(
        counts(methods).unsubscribe,
        1,
        reason: 'dispose must release the native status subscription',
      );
    });
  });

  group('controller wiring', () {
    test('updateAudioInputStatus notifies only on a real change', () {
      final fake = _FakeAudioInputService();
      final controller = RecorderController(
        loadPersistedState: false,
        audioInputService: fake,
      );
      addTearDown(controller.dispose);

      var notifications = 0;
      controller.addListener(() => notifications++);

      controller.updateAudioInputStatus(_attention);
      expect(notifications, 1);
      expect(controller.audioInput, _attention);

      controller.updateAudioInputStatus(_attention);
      expect(notifications, 1, reason: 'an identical status must not notify');

      controller.updateAudioInputStatus(const AudioInputStatus.unknown());
      expect(notifications, 2, reason: 'a real state change must notify');
    });

    test('fixDefaultInput falls back to System Settings when the switch fails', () async {
      final fake = _FakeAudioInputService()
        ..setDefaultResult = false
        ..refreshResult = _attention;
      final controller = RecorderController(
        loadPersistedState: false,
        audioInputService: fake,
      );
      addTearDown(controller.dispose);

      expect(await controller.fixDefaultInput(), isFalse);
      expect(fake.setDefaultCalls, 1, reason: 'exactly one attempt, no retry');
      expect(fake.openSettingsCalls, 1, reason: 'the fallback must open once');
      expect(fake.refreshCalls, 1);
      expect(controller.audioInput, _attention);
    });

    test('a successful switch never opens System Settings', () async {
      final fake = _FakeAudioInputService()
        ..setDefaultResult = true
        ..refreshResult = _attention;
      final controller = RecorderController(
        loadPersistedState: false,
        audioInputService: fake,
      );
      addTearDown(controller.dispose);

      expect(await controller.fixDefaultInput(), isTrue);
      expect(fake.setDefaultCalls, 1);
      expect(fake.openSettingsCalls, 0);
      expect(fake.refreshCalls, 1);
      expect(controller.audioInput, _attention);
    });

    test('startAudioInputMonitoring is idempotent', () async {
      final fake = _FakeAudioInputService();
      final controller = RecorderController(
        loadPersistedState: false,
        audioInputService: fake,
      );
      addTearDown(controller.dispose);

      await controller.startAudioInputMonitoring();
      await controller.startAudioInputMonitoring();

      expect(fake.startCalls, 1);
    });

    test('dispose releases the injected service', () {
      final fake = _FakeAudioInputService();
      final controller = RecorderController(
        loadPersistedState: false,
        audioInputService: fake,
      );

      controller.dispose();

      expect(fake.disposeCalls, 1);
    });
  });
}
