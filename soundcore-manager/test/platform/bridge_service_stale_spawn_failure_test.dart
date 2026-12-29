// A helper launch that was superseded by a listener hold and recovery must be
// inert when it later fails: it must not publish a spawn failure over the
// recovered bridge, alert, or schedule another launch.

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'a helper launch that fails after its listener recovered leaves the bridge ready',
    () async {
      final dir = Directory.systemTemp.createTempSync('bridge_stale_launch_');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final alerts = <BridgeHealth>[];
      final notifier = BridgeHealthNotifier(
        notify: alerts.add,
        schedule: (Duration duration, void Function() callback) {},
      );
      addTearDown(notifier.dispose);
      final processes = <_FakeProcess>[];
      var launchCalls = 0;
      final firstLaunch = Completer<Process>();
      final service = BridgeService.forTesting(
        launch: () {
          launchCalls++;
          if (launchCalls == 1) return firstLaunch.future;
          final process = _FakeProcess();
          processes.add(process);
          return Future<Process>.value(process);
        },
        retryDelay: const Duration(milliseconds: 30),
        logSink: (_) {},
        profileFile: File('${dir.path}/audio_profile.json'),
        logFile: File('${dir.path}/soundcore-bridge.log'),
        healthNotifier: notifier,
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
        () => launchCalls == 1,
        reason: 'the first helper launch is in flight',
      );

      // The listener fails and recovers while the first launch is pending.
      source.value = PcmTapState.failed;
      expect(service.health.value.failureKind, BridgeFailureKind.tcpBind);
      source.value = PcmTapState.listening;
      await _until(
        () => launchCalls == 2,
        reason: 'the replacement helper launch starts',
      );
      final helper = processes.single;
      helper.line(_engineReady);
      helper.line(_connectedLine);
      helper.line(_monitorLine);
      await _until(
        () => service.health.value.endToEndReady,
        reason: 'the replacement helper reaches end-to-end ready',
      );
      final alertsBefore = alerts.length;

      // The superseded launch now fails, after the bridge recovered.
      firstLaunch.completeError(
        ProcessException(
          'pcm2blackhole',
          const <String>[],
          'launch failed in test',
        ),
      );
      // A fresh retry would fire well inside this window (retry base 30 ms).
      await Future<void>.delayed(const Duration(milliseconds: 150));

      expect(
        service.health.value.endToEndReady,
        isTrue,
        reason: 'a superseded launch failure must not replace the ready health',
      );
      expect(service.health.value.state, BridgeState.ready);
      expect(service.health.value.failureKind, BridgeFailureKind.none);
      expect(
        alerts,
        hasLength(alertsBefore),
        reason: 'a superseded launch failure must not alert',
      );
      expect(
        launchCalls,
        2,
        reason: 'a superseded launch failure must not schedule another launch',
      );
      expect(
        processes,
        hasLength(1),
        reason: 'the replacement helper stays the only supervised process',
      );
      expect(helper.kills, isEmpty);
    },
  );
}
