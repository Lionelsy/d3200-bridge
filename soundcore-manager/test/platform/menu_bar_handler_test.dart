// Channel routing for the menu-bar commands (spec :180-188).
//
// The handler is exercised directly; the static block at the end pins the
// production wiring in lib/main.dart and the "no direct BLE" rule.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/audio/audio_profile.dart';
import 'package:anker_recorder/main.dart';
import 'package:anker_recorder/platform/app_shutdown.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeTarget implements ShutdownTarget {
  bool recording = false;
  Completer<void>? disconnectGate;
  int disconnectCalls = 0;

  @override
  bool get isRecordingOrPaused => recording;

  @override
  Future<void> stopRecording() async {}

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
    final gate = disconnectGate;
    if (gate != null) await gate.future;
  }

  @override
  Future<void> leaveDeviceHotspot() async {}

  @override
  Future<bool> waitUntilStopped(Duration timeout) async => true;
}

AppShutdownCoordinator _coordinator({_FakeTarget? target}) =>
    AppShutdownCoordinator(
      target: target ?? _FakeTarget(),
      stopBridge: () async {},
      totalBudget: const Duration(milliseconds: 400),
      disconnectCap: const Duration(milliseconds: 150),
    );

Future<dynamic> Function(MethodCall call) _handler({
  required void Function(String method) onCall,
  required void Function(String id) onConnect,
  required AppShutdownCoordinator shutdown,
  bool withNewCallbacks = true,
  void Function(AudioProfile profile)? onProfile,
}) => buildMenuBarCallHandler(
  startRecording: () async => onCall('startRecording'),
  pauseRecording: () async => onCall('pauseRecording'),
  stopRecording: () async => onCall('stopRecording'),
  setAudioProfile: (AudioProfile profile) {
    onCall('setAudioProfile');
    onProfile?.call(profile);
  },
  resumeRecording: withNewCallbacks
      ? () async => onCall('resumeRecording')
      : null,
  disconnectDevice: withNewCallbacks
      ? () async => onCall('disconnectDevice')
      : null,
  connectDevice: withNewCallbacks ? (String id) async => onConnect(id) : null,
  connectBoundDevice: withNewCallbacks
      ? () async => onCall('connectBoundDevice')
      : null,
  startScan: withNewCallbacks ? () async => onCall('startScan') : null,
  stopScan: withNewCallbacks ? () async => onCall('stopScan') : null,
  bindDevice: withNewCallbacks ? () async => onCall('bindDevice') : null,
  unbindDevice: withNewCallbacks ? () async => onCall('unbindDevice') : null,
  shutdown: shutdown,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the seven new methods each route exactly once', () async {
    final calls = <String>[];
    final ids = <String>[];
    final handler = _handler(
      onCall: calls.add,
      onConnect: ids.add,
      shutdown: _coordinator(),
    );

    for (final method in const [
      'resumeRecording',
      'disconnectDevice',
      'connectBoundDevice',
      'startScan',
      'stopScan',
      'bindDevice',
      'unbindDevice',
    ]) {
      await handler(MethodCall(method));
    }
    await handler(const MethodCall('connectDevice', 'device-42'));

    expect(calls, [
      'resumeRecording',
      'disconnectDevice',
      'connectBoundDevice',
      'startScan',
      'stopScan',
      'bindDevice',
      'unbindDevice',
    ]);
    expect(ids, ['device-42']);
  });

  test('connectDevice forwards the id verbatim', () async {
    final ids = <String>[];
    final handler = _handler(
      onCall: (_) {},
      onConnect: ids.add,
      shutdown: _coordinator(),
    );

    await handler(const MethodCall('connectDevice', 'AA:BB:CC'));
    await handler(const MethodCall('connectDevice', ''));
    expect(ids, ['AA:BB:CC', '']);
  });

  test(
    'connectDevice with a missing or non-String argument is a no-op',
    () async {
      final ids = <String>[];
      final handler = _handler(
        onCall: (_) {},
        onConnect: ids.add,
        shutdown: _coordinator(),
      );

      await handler(const MethodCall('connectDevice'));
      await handler(const MethodCall('connectDevice', 42));
      await handler(const MethodCall('connectDevice', <String, Object?>{}));

      expect(ids, isEmpty);
    },
  );

  test('the existing four methods keep routing', () async {
    final calls = <String>[];
    final handler = _handler(
      onCall: calls.add,
      onConnect: (_) {},
      shutdown: _coordinator(),
    );

    await handler(const MethodCall('startRecording'));
    await handler(const MethodCall('pauseRecording'));
    await handler(const MethodCall('stopRecording'));
    await handler(const MethodCall('setAudioProfile', 'far'));

    expect(calls, [
      'startRecording',
      'pauseRecording',
      'stopRecording',
      'setAudioProfile',
    ]);
  });

  test('setAudioProfile parses the off id', () async {
    final calls = <String>[];
    final profiles = <AudioProfile>[];
    final handler = _handler(
      onCall: calls.add,
      onConnect: (_) {},
      shutdown: _coordinator(),
      onProfile: profiles.add,
    );

    await handler(const MethodCall('setAudioProfile', 'off'));

    expect(calls, ['setAudioProfile']);
    expect(profiles, [AudioProfile.off]);
  });

  test('the new methods are safe no-ops without callbacks', () async {
    final calls = <String>[];
    final handler = _handler(
      onCall: calls.add,
      onConnect: calls.add,
      shutdown: _coordinator(),
      withNewCallbacks: false,
    );

    for (final method in const [
      'resumeRecording',
      'disconnectDevice',
      'startScan',
      'stopScan',
      'bindDevice',
      'unbindDevice',
    ]) {
      await handler(MethodCall(method));
    }
    await handler(const MethodCall('connectDevice', 'x'));

    expect(calls, isEmpty);
  });

  test('unknown methods complete without throwing', () async {
    final handler = _handler(
      onCall: (_) {},
      onConnect: (_) {},
      shutdown: _coordinator(),
    );

    await expectLater(handler(const MethodCall('nope')), completes);
    await expectLater(
      handler(const MethodCall('updateSnapshot', <String, Object?>{})),
      completes,
    );
  });

  test('prepareForTermination still returns the cleanup future', () async {
    final target = _FakeTarget()..disconnectGate = Completer<void>();
    final coordinator = _coordinator(target: target);
    final handler = _handler(
      onCall: (_) {},
      onConnect: (_) {},
      shutdown: coordinator,
    );

    var done = false;
    final reply = handler(
      const MethodCall(AppShutdownCoordinator.shutdownMethod),
    )..then((_) => done = true);
    await pumpEventQueue();
    expect(done, isFalse);
    expect(target.disconnectCalls, 1);

    target.disconnectGate!.complete();
    expect(await reply, isTrue);
    expect(done, isTrue);
  });

  test('production wiring binds every menu command to the controller', () {
    final source = File('lib/main.dart').readAsStringSync();

    for (final needle in const [
      'controller.resumeRecord',
      'controller.pauseRecord',
      'controller.stopRecord',
      'controller.requestRecordingFromShortcut',
      'controller.disconnectDevice',
      'controller.connectDeviceById',
      'controller.connectBoundDevice',
      'controller.startScan',
      'controller.stopScan',
      'controller.bindDevice',
      'controller.unbindDevice',
      "invokeMethod<void>('updateSnapshot'",
      'MenuBarPresenter(',
      'MenuBarSnapshot.fromController',
      'controller.shutdownMayNeedStop',
    ]) {
      expect(
        source.contains(needle),
        isTrue,
        reason: 'lib/main.dart is missing $needle',
      );
    }
    expect(
      source.contains('_ble'),
      isFalse,
      reason: 'menu commands must not touch the BLE service directly',
    );
    expect(
      source.contains('writeCommand'),
      isFalse,
      reason: 'menu commands must not write protocol frames directly',
    );
  });

  test('localization pushes ride soundcore/menubar before the presenter', () {
    final source = File('lib/main.dart').readAsStringSync();
    final localization = File('lib/l10n/menu_bar_localization.dart')
        .readAsStringSync();

    // Wire shape: method name, channel and {locale, strings} payload.
    expect(
      localization,
      contains("static const String method = 'updateLocalization';"),
    );
    expect(localization, contains("const MethodChannel('soundcore/menubar')"));
    expect(localization, contains('invokeMethod<void>('));
    expect(localization, contains('MenuBarLocalization.method,'));
    expect(localization, contains('MenuBarLocalization.payload(l10n),'));
    expect(localization, contains("'locale':"));
    expect(localization, contains("'strings':"));
    expect(
      localization,
      contains("l.localeName.startsWith('zh') ? 'zh' : 'en'"),
    );

    // Startup: the initial push is awaited inside the macOS block, right
    // before the presenter is constructed (and started).
    final macosBlock = source.indexOf(
      'if (defaultTargetPlatform == TargetPlatform.macOS) {',
    );
    final push = source.indexOf('await pushMenuBarLocalization();', macosBlock);
    final presenter = source.indexOf(
      '_menuBarPresenter = MenuBarPresenter(',
      macosBlock,
    );
    expect(macosBlock, greaterThanOrEqualTo(0));
    expect(push, greaterThan(macosBlock));
    expect(presenter, greaterThan(push));
    expect(
      source,
      contains("import 'l10n/menu_bar_localization.dart';"),
    );

    // Locale switches re-push only after the binding applied the new locale.
    expect(source, contains('onLocaleApplied: (_) {'));
    expect(source, contains('unawaited(pushMenuBarLocalization());'));

    // The push stays outside StartupTimeline: no new mark or segment.
    expect(source, isNot(contains('pushMenuBarLocalization(startup')));
    expect(localization, isNot(contains('StartupTimeline')));
    expect(localization, isNot(contains('startup_timeline')));
    expect(
      File('lib/platform/startup_timeline.dart').readAsStringSync(),
      isNot(contains('menuBarLocalization')),
    );
  });

  test('main() actually registers the handler and starts the presenter', () {
    final source = File('lib/main.dart').readAsStringSync();

    // The needles above live inside `_registerMenuBarChannel`; deleting the
    // call in `main()` would leave the native menu permanently at
    // "状态：未连接" while every other test still passed.
    expect(
      source.contains(
        RegExp(
          r'_registerMenuBarChannel\(\s*controller,\s*shutdown,?\s*\)\s*;',
        ),
      ),
      isTrue,
      reason: 'main() must call _registerMenuBarChannel(controller, shutdown)',
    );

    // Same for the presenter: constructing it without `..start()` pushes no
    // snapshot at all.
    expect(
      source.contains('_menuBarPresenter = MenuBarPresenter('),
      isTrue,
      reason: 'the presenter must be held at top level (GC anchor)',
    );
    expect(
      source.contains(
        RegExp(r'MenuBarPresenter\([\s\S]*?\)\s*\.\.start\(\)\s*;'),
      ),
      isTrue,
      reason: 'the presenter must be started, not merely constructed',
    );
  });
}
