// A helper launch that throws is reported once and retried only while a
// helper may run; while the listener is held the failure stays in the log
// without replacing the bind-failure health or scheduling a respawn.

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

/// Fake helper process driven by the test: every stderr line and the exit
/// code come from the test, and kill signals are recorded.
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
    finish(-15);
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

BridgeService _service({
  required Directory dir,
  required Future<Process> Function() launch,
  required List<String> logs,
  required BridgeHealthNotifier notifier,
}) {
  return BridgeService.forTesting(
    launch: launch,
    retryDelay: const Duration(milliseconds: 30),
    logSink: logs.add,
    profileFile: File('${dir.path}/audio_profile.json'),
    logFile: File('${dir.path}/soundcore-bridge.log'),
    healthNotifier: notifier,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'a helper launch that throws while the listener is ready logs the failure, publishes spawn health and retries',
    () async {
      final dir = Directory.systemTemp.createTempSync('bridge_launch_throw_');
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
      final processes = <_FakeProcess>[];
      var launchCalls = 0;
      final service = _service(
        dir: dir,
        logs: logs,
        notifier: notifier,
        launch: () {
          launchCalls++;
          if (launchCalls == 1) {
            return Future<Process>.error(
              ProcessException(
                'pcm2blackhole',
                const <String>[],
                'launch failed in test',
              ),
            );
          }
          final process = _FakeProcess();
          processes.add(process);
          return Future<Process>.value(process);
        },
      );
      addTearDown(() async {
        await service.stop();
        for (final process in processes) {
          process.finish(0);
        }
      });
      final source = ValueNotifier<PcmTapState>(PcmTapState.listening);
      addTearDown(source.dispose);
      service.attachPcmSource(source);
      service.start();

      await _until(
        () => service.health.value.failureKind == BridgeFailureKind.spawn,
        reason: 'the thrown launch publishes spawn health',
      );
      expect(service.health.value.state, BridgeState.failed);
      expect(service.health.value.endToEndReady, isFalse);
      expect(
        logs.where(
          (line) =>
              line.startsWith('[Bridge] start failed:') &&
              line.contains('launch failed in test'),
        ),
        hasLength(1),
        reason: 'the catch keeps exactly one start-failed log line',
      );
      expect(
        alerts.where((alert) => alert.failureKind == BridgeFailureKind.spawn),
        hasLength(1),
        reason: 'the spawn failure alerts once',
      );

      await _until(
        () => launchCalls == 2,
        reason: 'a ready listener lets the catch schedule one retry',
      );
      final helper = processes.single;
      helper.line(_engineReady);
      helper.line(_connectedLine);
      helper.line(_monitorLine);
      await _until(
        () => service.health.value.endToEndReady,
        reason: 'the retried helper reaches end-to-end ready',
      );
      expect(service.health.value.failureKind, BridgeFailureKind.none);
      expect(
        alerts.where((alert) => alert.failureKind == BridgeFailureKind.spawn),
        hasLength(1),
        reason: 'recovery does not repeat the spawn alert',
      );
    },
  );

  test(
    'a helper launch that throws after its listener is held logs the failure but never retries',
    () async {
      final dir = Directory.systemTemp.createTempSync('bridge_launch_held_');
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
      var launchCalls = 0;
      final pending = Completer<Process>();
      final service = _service(
        dir: dir,
        logs: logs,
        notifier: notifier,
        launch: () {
          launchCalls++;
          return pending.future;
        },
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
      expect(service.health.value.failureKind, BridgeFailureKind.tcpBind);
      final alertsWhileHeld = alerts.length;

      pending.completeError(
        ProcessException(
          'pcm2blackhole',
          const <String>[],
          'launch failed in test',
        ),
      );
      await _after(const Duration(milliseconds: 150));

      expect(
        logs.where(
          (line) =>
              line.startsWith('[Bridge] start failed:') &&
              line.contains('launch failed in test'),
        ),
        hasLength(1),
        reason: 'the catch keeps the log while the listener is held',
      );
      expect(
        launchCalls,
        1,
        reason: 'a held listener must not schedule a retry after the throw',
      );
      expect(service.health.value.state, BridgeState.failed);
      expect(service.health.value.failureKind, BridgeFailureKind.tcpBind);
      expect(
        alerts,
        hasLength(alertsWhileHeld),
        reason: 'a held launch failure must not publish or alert',
      );
    },
  );
}
