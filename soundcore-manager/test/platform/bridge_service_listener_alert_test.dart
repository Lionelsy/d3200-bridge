// Alert coverage for the listener precondition: a helper-driven failure must
// still reach the alert sink, and a listener bind failure alerts once per
// cause and again only after a full recovery.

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
const String _couldNotConnect = '[Bridge] could not connect to 127.0.0.1:17890';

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
    'a helper-reported failure reaches the alert sink and alerts again after a full recovery',
    () async {
      final dir = Directory.systemTemp.createTempSync('bridge_alert_helper_');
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
      final service = BridgeService.forTesting(
        launch: () async {
          final process = _FakeProcess();
          processes.add(process);
          return process;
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
        () => processes.length == 1,
        reason: 'the helper spawns',
      );
      final helper = processes.single;

      helper.line(_couldNotConnect);
      await _until(
        () => service.health.value.isFailed,
        reason: 'the helper failure is applied',
      );
      expect(service.health.value.failureKind, BridgeFailureKind.tcpConnect);
      expect(alerts, hasLength(1));
      expect(alerts.single.failureKind, BridgeFailureKind.tcpConnect);

      // The same cause repeated is silent.
      helper.line(_couldNotConnect);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(alerts, hasLength(1));

      // A full recovery clears the remembered cause.
      helper.line('[Bridge] audio profile=shirt');
      helper.line(_engineReady);
      helper.line(_connectedLine);
      helper.line(_monitorLine);
      await _until(
        () => service.health.value.endToEndReady,
        reason: 'end-to-end ready after the helper failure',
      );
      expect(alerts, hasLength(1));

      // The same cause after a full recovery alerts again.
      helper.line(_couldNotConnect);
      await _until(
        () => service.health.value.failureKind == BridgeFailureKind.tcpConnect,
        reason: 'the repeated failure is applied',
      );
      expect(alerts, hasLength(2));
      expect(alerts.last.failureKind, BridgeFailureKind.tcpConnect);
    },
  );

  test(
    'a listener bind failure alerts once per cause and again after a full recovery',
    () async {
      final dir = Directory.systemTemp.createTempSync('bridge_alert_listener_');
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
      final service = BridgeService.forTesting(
        launch: () async {
          final process = _FakeProcess();
          processes.add(process);
          return process;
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
      final source = ValueNotifier<PcmTapState>(PcmTapState.failed);
      addTearDown(source.dispose);
      service.attachPcmSource(source);
      service.start();
      expect(service.health.value.failureKind, BridgeFailureKind.tcpBind);
      expect(alerts, hasLength(1));

      // Recovery: the replacement helper reaches end-to-end ready.
      source.value = PcmTapState.listening;
      await _until(
        () => processes.length == 1,
        reason: 'the replacement helper spawns',
      );
      final helper = processes.single;
      helper.line(_engineReady);
      helper.line(_connectedLine);
      helper.line(_monitorLine);
      await _until(
        () => service.health.value.endToEndReady,
        reason: 'end-to-end ready after recovery',
      );
      expect(alerts, hasLength(1));

      // Fail again after the full recovery: the same cause alerts again.
      source.value = PcmTapState.failed;
      expect(service.health.value.failureKind, BridgeFailureKind.tcpBind);
      expect(alerts, hasLength(2));
      expect(alerts.last.failureKind, BridgeFailureKind.tcpBind);
      expect(helper.kills, contains(ProcessSignal.sigterm));
    },
  );
}
