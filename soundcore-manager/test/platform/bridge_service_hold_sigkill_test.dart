// A running helper that ignores SIGTERM while its listener is not ready must
// still be terminated by the bounded SIGKILL fallback.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/audio/pcm_tap.dart';
import 'package:anker_recorder/platform/bridge_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

const String _engineReady =
    'pcm2blackhole ready: soundcore Work id=42 out=48000Hz/2ch';
const String _connectedLine = '[Bridge] connected to 127.0.0.1:17890';
const String _monitorLine =
    '[Bridge] monitor listening on soundcore Work 48000.0Hz/2ch';

/// Fake helper that ignores SIGTERM until SIGKILL and records every signal.
class _StubbornProcess implements Process {
  _StubbornProcess() {
    _stdin.stream.listen((_) {}, onDone: () {});
  }

  @override
  final int pid = 4242;

  final StreamController<List<int>> _stdout = StreamController<List<int>>();
  final StreamController<List<int>> _stderr = StreamController<List<int>>();
  final StreamController<List<int>> _stdin = StreamController<List<int>>();
  final Completer<int> _exitCode = Completer<int>();
  final List<ProcessSignal> kills = <ProcessSignal>[];
  final List<DateTime> killTimes = <DateTime>[];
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
    killTimes.add(DateTime.now());
    if (signal == ProcessSignal.sigkill) finish(-9);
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
    'a held helper that ignores SIGTERM is terminated with SIGKILL after the bounded wait',
    () async {
      final dir = Directory.systemTemp.createTempSync('bridge_hold_kill_');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final processes = <_StubbornProcess>[];
      final service = BridgeService.forTesting(
        launch: () async {
          final process = _StubbornProcess();
          processes.add(process);
          return process;
        },
        retryDelay: const Duration(milliseconds: 30),
        logSink: (_) {},
        profileFile: File('${dir.path}/audio_profile.json'),
        logFile: File('${dir.path}/soundcore-bridge.log'),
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
      helper.line(_engineReady);
      helper.line(_connectedLine);
      helper.line(_monitorLine);
      await _until(
        () => service.health.value.endToEndReady,
        reason: 'the helper reaches end-to-end ready',
      );

      final heldAt = DateTime.now();
      source.value = PcmTapState.failed;
      await _until(
        () => helper.kills.contains(ProcessSignal.sigkill),
        reason: 'the bounded SIGKILL fallback',
        timeout: const Duration(seconds: 2),
      );

      expect(helper.kills.first, ProcessSignal.sigterm);
      expect(helper.kills.last, ProcessSignal.sigkill);
      final elapsed = helper.killTimes.last
          .difference(heldAt)
          .inMilliseconds;
      expect(
        elapsed,
        greaterThanOrEqualTo(250),
        reason: 'SIGKILL must wait for the bounded fallback window',
      );
      expect(
        elapsed,
        lessThan(800),
        reason: 'SIGKILL must arrive within the bounded fallback window',
      );
    },
  );
}
