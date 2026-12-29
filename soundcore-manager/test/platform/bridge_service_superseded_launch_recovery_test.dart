// After a listener hold and recovery, a helper launch that was started before
// the hold is superseded by the replacement launch. Its late failure must be
// inert (the replacement owns the bridge and its own failure still retries
// once) and its late success must be killed without touching the replacement.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/audio/pcm_tap.dart';
import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/platform/bridge_health_notify.dart';
import 'package:anker_recorder/platform/bridge_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

const String _engineReady =
    'pcm2blackhole ready: soundcore Work id=42 out=48000Hz/2ch';
const String _connectedLine = '[Bridge] connected to 127.0.0.1:17890';
const String _monitorLine =
    '[Bridge] monitor listening on soundcore Work 48000.0Hz/2ch';

/// Fake helper process driven by the test: stderr lines and the exit code
/// come from the test, and kill signals are recorded.
class _FakeProcess implements Process {
  _FakeProcess() {
    _stdin.stream.listen((_) {}, onDone: () {});
  }

  @override
  final int pid = 4242;

  final StreamController<List<int>> _stdout = StreamController<List<int>>();
  final StreamController<List<int>> _stderr = StreamController<List<int>>();
  final StreamController<List<int>> _stdin = StreamController<List<int>>();
  final Completer<int> _exitCode = Completer<int>();
  final List<ProcessSignal> kills = <ProcessSignal>[];
  late final IOSink _stdinSink = IOSink(_stdin.sink);

  @override
  Stream<List<int>> get stdout => _stdout.stream;

  @override
  Stream<List<int>> get stderr => _stderr.stream;

  @override
  IOSink get stdin => _stdinSink;

  @override
  Future<int> get exitCode => _exitCode.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    kills.add(signal);
    if (signal == ProcessSignal.sigterm) finish(-15);
    return true;
  }

  void line(String text) {
    if (!_stderr.isClosed) _stderr.add(utf8.encode('$text\n'));
  }

  void finish(int code) {
    if (_exitCode.isCompleted) return;
    _exitCode.complete(code);
    if (!_stderr.isClosed) unawaited(_stderr.close());
    if (!_stdout.isClosed) unawaited(_stdout.close());
  }
}

Future<void> _until(
  bool Function() condition, {
  required String reason,
  Duration timeout = const Duration(seconds: 4),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 3));
  }
}

Future<void> _after(Duration duration) => Future<void>.delayed(duration);

void _ready(_FakeProcess process) {
  process.line(_engineReady);
  process.line(_connectedLine);
  process.line(_monitorLine);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'a superseded launch failure while the replacement launch is in flight is inert and its own failure retries once',
    () async {
      final dir = Directory.systemTemp.createTempSync('bridge_inflight_');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final alerts = <BridgeHealth>[];
      final notifier = BridgeHealthNotifier(
        notify: alerts.add,
        schedule: (Duration duration, void Function() callback) {},
      );
      addTearDown(notifier.dispose);
      final logs = <String>[];
      final firstLaunch = Completer<Process>();
      final secondLaunch = Completer<Process>();
      final third = _FakeProcess();
      var launchCalls = 0;
      final service = BridgeService.forTesting(
        launch: () {
          launchCalls++;
          if (launchCalls == 1) return firstLaunch.future;
          if (launchCalls == 2) return secondLaunch.future;
          return Future<Process>.value(third);
        },
        retryDelay: const Duration(milliseconds: 30),
        logSink: logs.add,
        profileFile: File('${dir.path}/audio_profile.json'),
        logFile: File('${dir.path}/soundcore-bridge.log'),
        healthNotifier: notifier,
      );
      addTearDown(service.stop);
      final source = ValueNotifier<PcmTapState>(PcmTapState.listening);
      addTearDown(source.dispose);
      service.attachPcmSource(source);
      service.start();
      await _until(
        () => launchCalls == 1,
        reason: 'the first helper launch is in flight',
      );

      source.value = PcmTapState.failed;
      source.value = PcmTapState.listening;
      await _until(
        () => launchCalls == 2,
        reason: 'the replacement helper launch starts',
      );
      final afterRecovery = service.health.value;
      final alertsAfterRecovery = alerts.length;

      // The superseded launch fails while the replacement is still pending.
      firstLaunch.completeError(
        ProcessException(
          'pcm2blackhole',
          const <String>[],
          'superseded launch failed',
        ),
      );
      await _after(const Duration(milliseconds: 80));
      expect(
        logs.where((line) => line.startsWith('[Bridge] start failed:')),
        isEmpty,
        reason: 'a superseded launch failure must not be published',
      );
      expect(service.health.value, afterRecovery);
      expect(alerts, hasLength(alertsAfterRecovery));
      expect(launchCalls, 2);

      // The replacement launch's own failure is real: one log, one alert,
      // and exactly one retry.
      secondLaunch.completeError(
        ProcessException(
          'pcm2blackhole',
          const <String>[],
          'replacement launch failed',
        ),
      );
      await _until(
        () => logs.any(
          (line) =>
              line.startsWith('[Bridge] start failed:') &&
              line.contains('replacement launch failed'),
        ),
        reason: 'the replacement launch failure is logged',
      );
      expect(
        logs.where((line) => line.startsWith('[Bridge] start failed:')),
        hasLength(1),
      );
      expect(
        alerts.where((alert) => alert.failureKind == BridgeFailureKind.spawn),
        hasLength(1),
      );
      await _until(
        () => launchCalls == 3,
        reason: 'the replacement failure schedules one retry',
      );
      _ready(third);
      await _until(
        () => service.health.value.endToEndReady,
        reason: 'the retried helper reaches end-to-end ready',
      );
      expect(
        alerts.where((alert) => alert.failureKind == BridgeFailureKind.spawn),
        hasLength(1),
        reason: 'recovery does not repeat the spawn alert',
      );
    },
  );

  test(
    'a superseded helper launch that resolves after recovery is killed and the replacement stays supervised',
    () async {
      final dir = Directory.systemTemp.createTempSync('bridge_late_ok_');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final logs = <String>[];
      final notifier = BridgeHealthNotifier(
        notify: (BridgeHealth _) {},
        schedule: (Duration duration, void Function() callback) {},
      );
      addTearDown(notifier.dispose);
      final firstLaunch = Completer<Process>();
      final lateProcess = _FakeProcess();
      final replacement = _FakeProcess();
      var launchCalls = 0;
      final service = BridgeService.forTesting(
        launch: () {
          launchCalls++;
          if (launchCalls == 1) return firstLaunch.future;
          return Future<Process>.value(replacement);
        },
        retryDelay: const Duration(milliseconds: 30),
        logSink: logs.add,
        profileFile: File('${dir.path}/audio_profile.json'),
        logFile: File('${dir.path}/soundcore-bridge.log'),
        healthNotifier: notifier,
      );
      addTearDown(service.stop);
      final source = ValueNotifier<PcmTapState>(PcmTapState.listening);
      addTearDown(source.dispose);
      service.attachPcmSource(source);
      service.start();
      await _until(
        () => launchCalls == 1,
        reason: 'the first helper launch is in flight',
      );

      source.value = PcmTapState.failed;
      source.value = PcmTapState.listening;
      await _until(
        () => launchCalls == 2,
        reason: 'the replacement helper launch starts',
      );
      _ready(replacement);
      await _until(
        () => service.health.value.endToEndReady,
        reason: 'the replacement helper reaches end-to-end ready',
      );

      firstLaunch.complete(lateProcess);
      await _until(
        () => lateProcess.kills.contains(ProcessSignal.sigterm),
        reason: 'the late superseded helper is killed',
      );
      await _after(const Duration(milliseconds: 80));
      expect(
        service.health.value.endToEndReady,
        isTrue,
        reason: 'the late launch must not replace the ready health',
      );
      expect(service.health.value.failureKind, BridgeFailureKind.none);
      expect(launchCalls, 2);
      expect(replacement.kills, isEmpty);

      await service.stop(grace: const Duration(milliseconds: 60));
      expect(
        replacement.kills.where((signal) => signal == ProcessSignal.sigterm),
        hasLength(1),
        reason: 'the replacement helper stays the supervised process',
      );
      expect(
        lateProcess.kills.where((signal) => signal == ProcessSignal.sigterm),
        hasLength(1),
        reason: 'the killed late helper is not killed a second time',
      );
    },
  );
}
