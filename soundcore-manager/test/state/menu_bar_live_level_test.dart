// Live input level forwarder for the native menu-bar popover.
//
// `MenuBarLiveLevelForwarder` observes the controller's narrow level meter
// only while a take is recording and not paused, and pushes each 100 ms
// window's RMS value over `soundcore/menubar` method `updateLiveLevel`. The
// native side does not exist in this test host: the channel is mocked.

import 'dart:io';

import 'package:anker_recorder/audio/live_level_meter.dart';
import 'package:anker_recorder/main.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/device_take_authority.dart';

const MethodChannel _menubarChannel = MethodChannel('soundcore/menubar');

class _CountingLevelNotifier extends ValueNotifier<LiveLevel> {
  _CountingLevelNotifier(super.value);

  int addCalls = 0;
  int removeCalls = 0;

  /// `ChangeNotifier.hasListeners` is protected; expose it for assertions.
  bool get isObserved => hasListeners;

  @override
  void addListener(VoidCallback listener) {
    addCalls++;
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    removeCalls++;
    super.removeListener(listener);
  }

  /// Mirrors [LiveLevelMeter._flushWindow]: emits every 100 ms window even
  /// when equal to the previous one (e.g. consecutive digital silence).
  void emit(LiveLevel level) {
    if (value == level) {
      notifyListeners();
    } else {
      value = level;
    }
  }
}

class _LevelController extends RecorderController with DeviceTakeAuthority {
  _LevelController() : super(loadPersistedState: false);

  final _CountingLevelNotifier meter = _CountingLevelNotifier(LiveLevel.silent);
  bool _paused = false;

  @override
  ValueListenable<LiveLevel> get liveInputLevel => meter;

  @override
  bool get recordingPaused => _paused;

  void setTake({required bool recording, bool paused = false}) {
    this.recording = recording;
    _paused = paused;
    notifyListeners();
  }

  void notifyUnchanged() => notifyListeners();
}

LiveLevel _liveLevel(double rmsDb, {double? peakDb}) => LiveLevel(
  rmsDb: rmsDb,
  peakDb: peakDb ?? rmsDb,
  peakHoldDb: peakDb ?? rmsDb,
  clipping: false,
  litBars: 0,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<MethodCall> calls;

  void mockMenubar({String? failMethod}) {
    calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_menubarChannel, (call) async {
          calls.add(call);
          if (call.method == failMethod) {
            throw PlatformException(code: 'boom', message: 'channel down');
          }
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_menubarChannel, null),
    );
  }

  List<double> levelCalls() => calls
      .where((call) => call.method == 'updateLiveLevel')
      .map((call) => (call.arguments as num).toDouble())
      .toList();

  List<String> captureDebugPrint() {
    final logs = <String>[];
    final original = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    addTearDown(() => debugPrint = original);
    return logs;
  }

  _LevelController controller() {
    final controller = _LevelController();
    addTearDown(controller.meter.dispose);
    addTearDown(controller.dispose);
    return controller;
  }

  test('attaches to the meter only while recording and not paused', () async {
    mockMenubar();
    final c = controller();
    final forwarder = MenuBarLiveLevelForwarder(c);
    addTearDown(forwarder.dispose);

    expect(c.meter.isObserved, isFalse);
    expect(c.meter.addCalls, 0);

    // A paused state without an active recording never attaches.
    c.setTake(recording: false, paused: true);
    expect(c.meter.isObserved, isFalse);
    expect(c.meter.addCalls, 0);

    c.setTake(recording: true);
    expect(c.meter.isObserved, isTrue);
    expect(c.meter.addCalls, 1);

    // Repeated controller notifications keep the single observer.
    c.notifyUnchanged();
    c.notifyUnchanged();
    expect(c.meter.addCalls, 1);
    expect(c.meter.removeCalls, 0);

    // Pause detaches even when the recording flag is still set.
    c.setTake(recording: true, paused: true);
    expect(c.meter.isObserved, isFalse);
    expect(c.meter.removeCalls, 1);

    c.setTake(recording: true);
    expect(c.meter.isObserved, isTrue);
    expect(c.meter.addCalls, 2);

    c.setTake(recording: false);
    expect(c.meter.isObserved, isFalse);
    expect(c.meter.removeCalls, 2);
  });

  test('pushes updateLiveLevel with the window rmsDb', () async {
    mockMenubar();
    final c = controller();
    final forwarder = MenuBarLiveLevelForwarder(c);
    addTearDown(forwarder.dispose);
    c.setTake(recording: true);

    c.meter.value = _liveLevel(-32.5);
    c.meter.value = _liveLevel(-18.25, peakDb: -6);
    await pumpEventQueue();

    expect(levelCalls(), [-32.5, -18.25]);
    expect(
      calls.where((call) => call.method == 'updateLiveLevel'),
      hasLength(2),
    );
  });

  test(
    'pushes repeated values so the native 24-bar ring advances during silence',
    () async {
      mockMenubar();
      final c = controller();
      final forwarder = MenuBarLiveLevelForwarder(c);
      addTearDown(forwarder.dispose);
      c.setTake(recording: true);

      c.meter.emit(_liveLevel(-30));
      c.meter.emit(_liveLevel(-30, peakDb: -12));
      c.meter.emit(_liveLevel(-30, peakDb: -3));
      c.meter.emit(_liveLevel(LiveLevel.floorDb));
      c.meter.emit(_liveLevel(LiveLevel.floorDb));
      c.meter.emit(_liveLevel(LiveLevel.floorDb));
      await pumpEventQueue();

      expect(levelCalls(), [
        -30,
        -30,
        -30,
        LiveLevel.floorDb,
        LiveLevel.floorDb,
        LiveLevel.floorDb,
      ]);
    },
  );

  test('pushes the meter floor for LiveLevel.silent', () async {
    mockMenubar();
    final c = controller();
    final forwarder = MenuBarLiveLevelForwarder(c);
    addTearDown(forwarder.dispose);
    c.setTake(recording: true);

    c.meter.value = _liveLevel(-20);
    await pumpEventQueue();
    expect(levelCalls(), [-20]);

    c.meter.value = LiveLevel.silent;
    await pumpEventQueue();
    expect(levelCalls(), [-20, LiveLevel.floorDb]);
    expect(LiveLevel.floorDb, -96);

    // Any no-samples level is pushed as the floor, not its rmsDb.
    c.meter.value = _liveLevel(-5);
    await pumpEventQueue();
    c.meter.value = const LiveLevel(
      rmsDb: -5,
      peakDb: -5,
      peakHoldDb: -5,
      clipping: false,
      litBars: 0,
      hasSamples: false,
    );
    await pumpEventQueue();
    expect(levelCalls(), [-20, -96, -5, -96]);
  });

  test('detaches on pause, stop and dispose', () async {
    mockMenubar();
    final c = controller();
    final forwarder = MenuBarLiveLevelForwarder(c);
    addTearDown(forwarder.dispose);
    c.setTake(recording: true);
    c.meter.value = _liveLevel(-25);
    await pumpEventQueue();
    expect(levelCalls(), [-25]);

    // Pause: meter updates are no longer forwarded.
    c.setTake(recording: false, paused: true);
    expect(c.meter.isObserved, isFalse);
    c.meter.value = _liveLevel(-10);
    await pumpEventQueue();
    expect(levelCalls(), [-25]);

    // Resume re-attaches.
    c.setTake(recording: true);
    expect(c.meter.isObserved, isTrue);
    c.meter.value = _liveLevel(-12);
    await pumpEventQueue();
    expect(levelCalls(), [-25, -12]);

    // Stop detaches.
    c.setTake(recording: false);
    expect(c.meter.isObserved, isFalse);
    c.meter.value = _liveLevel(-11);
    await pumpEventQueue();
    expect(levelCalls(), [-25, -12]);

    // Dispose detaches and ignores later controller notifications.
    c.setTake(recording: true);
    expect(c.meter.isObserved, isTrue);
    final addsBefore = c.meter.addCalls;
    final removesBefore = c.meter.removeCalls;
    forwarder.dispose();
    expect(c.meter.isObserved, isFalse);
    expect(c.meter.removeCalls, removesBefore + 1);

    c.meter.value = _liveLevel(-13);
    c.setTake(recording: true);
    c.notifyUnchanged();
    await pumpEventQueue();
    expect(c.meter.isObserved, isFalse);
    expect(c.meter.addCalls, addsBefore);
    expect(levelCalls(), [-25, -12]);
  });

  test('channel errors are swallowed and logged', () async {
    mockMenubar(failMethod: 'updateLiveLevel');
    final logs = captureDebugPrint();
    final c = controller();
    final forwarder = MenuBarLiveLevelForwarder(c);
    addTearDown(forwarder.dispose);
    c.setTake(recording: true);

    expect(() => c.meter.value = _liveLevel(-40), returnsNormally);
    await pumpEventQueue();
    expect(levelCalls(), [-40]);
    expect(logs.join('\n'), contains('boom'));

    // A later window still pushes after a failed one.
    expect(() => c.meter.value = _liveLevel(-35), returnsNormally);
    await pumpEventQueue();
    expect(levelCalls(), [-40, -35]);
    expect(logs.length, greaterThanOrEqualTo(2));
  });

  test('main() creates and holds the forwarder on macOS', () {
    final main = File('lib/main.dart').readAsStringSync();
    expect(
      main,
      contains('MenuBarLiveLevelForwarder? _menuBarLiveLevelForwarder;'),
    );
    final macos = main.indexOf(
      'if (defaultTargetPlatform == TargetPlatform.macOS) {',
    );
    final created = main.indexOf(
      '_menuBarLiveLevelForwarder = MenuBarLiveLevelForwarder(controller);',
    );
    expect(macos, greaterThanOrEqualTo(0));
    expect(created, greaterThan(macos));
    final blockEnd = main.indexOf('\n  }\n', macos);
    expect(
      blockEnd,
      greaterThan(created),
      reason: 'the forwarder must be created inside the macOS block',
    );
    expect(main, contains('class MenuBarLiveLevelForwarder {'));
  });
}
