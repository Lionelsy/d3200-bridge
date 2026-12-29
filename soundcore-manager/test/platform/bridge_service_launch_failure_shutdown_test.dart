// A helper launch that fails after the service was stopped must still leave
// its start-failed log line (the only trace of the failure) and must never
// schedule another launch, whether or not the launch had been superseded by a
// listener hold and recovery before shutdown.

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'a helper launch that fails during shutdown is still logged and never retried',
    () async {
      final dir = Directory.systemTemp.createTempSync('bridge_launch_stop_');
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
      final pending = Completer<Process>();
      var launchCalls = 0;
      final service = BridgeService.forTesting(
        launch: () {
          launchCalls++;
          return pending.future;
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

      await service.stop(grace: const Duration(milliseconds: 60));
      pending.completeError(
        ProcessException(
          'pcm2blackhole',
          const <String>[],
          'launch failed during shutdown',
        ),
      );
      await _after(const Duration(milliseconds: 160));

      expect(
        logs.where(
          (line) =>
              line.startsWith('[Bridge] start failed:') &&
              line.contains('launch failed during shutdown'),
        ),
        hasLength(1),
        reason: 'the catch keeps the log while shutting down',
      );
      expect(
        launchCalls,
        1,
        reason: 'a stopped service must not schedule a retry after the throw',
      );
    },
  );

  test(
    'a superseded helper launch that fails during shutdown is still logged and never retried',
    () async {
      final dir = Directory.systemTemp.createTempSync('bridge_stale_stop_');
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

      // The listener fails and recovers while the first launch is pending.
      source.value = PcmTapState.failed;
      source.value = PcmTapState.listening;
      await _until(
        () => launchCalls == 2,
        reason: 'the replacement helper launch starts',
      );
      replacement.line(_engineReady);
      replacement.line(_connectedLine);
      replacement.line(_monitorLine);
      await _until(
        () => service.health.value.endToEndReady,
        reason: 'the replacement helper reaches end-to-end ready',
      );

      await service.stop(grace: const Duration(milliseconds: 60));
      firstLaunch.completeError(
        ProcessException(
          'pcm2blackhole',
          const <String>[],
          'superseded launch failed during shutdown',
        ),
      );
      await _after(const Duration(milliseconds: 160));

      expect(
        logs.where(
          (line) =>
              line.startsWith('[Bridge] start failed:') &&
              line.contains('superseded launch failed during shutdown'),
        ),
        hasLength(1),
        reason: 'a superseded launch failure is still logged while stopping',
      );
      expect(
        launchCalls,
        2,
        reason: 'a stopped service must not schedule another launch',
      );
      expect(
        replacement.kills.where((signal) => signal == ProcessSignal.sigterm),
        hasLength(1),
        reason: 'the replacement helper was stopped once',
      );
    },
  );
}
