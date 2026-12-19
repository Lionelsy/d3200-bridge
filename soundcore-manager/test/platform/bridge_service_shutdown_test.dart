import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/platform/bridge_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Lets the service finish wiring the spawned process (it assigns `_process`
/// in a microtask after the launch future resolves).
Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// A helper that ignores SIGTERM and writes a marker once the trap is live.
String _ignoreTermScript(String readyPath) {
  final quoted = readyPath.replaceAll("'", "'\\''");
  return 'trap "" TERM; touch \'$quoted\'; exec sleep 30';
}

void main() {
  late Directory temp;
  late File profileFile;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('soundcore_bridge_shutdown_');
    profileFile = File('${temp.path}/audio_profile.json');
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  test(
    'stop terminates the helper, cancels retries and is idempotent',
    () async {
      final launched = Completer<Process>();
      final children = <Process>[];
      addTearDown(() {
        for (final process in children) {
          try {
            process.kill(ProcessSignal.sigkill);
          } catch (_) {
            // Already gone.
          }
        }
      });

      final logs = <String>[];
      var launches = 0;
      final service = BridgeService.forTesting(
        launch: () async {
          launches++;
          final process = await Process.start('/bin/sleep', ['30']);
          children.add(process);
          if (!launched.isCompleted) launched.complete(process);
          return process;
        },
        retryDelay: const Duration(milliseconds: 30),
        logSink: logs.add,
        profileFile: profileFile,
      );

      service.start();
      final process = await launched.future.timeout(const Duration(seconds: 5));
      await _settle();
      expect(launches, 1);

      await service.stop();
      final exitCode = await process.exitCode.timeout(
        const Duration(seconds: 5),
      );
      expect(exitCode, isNot(0)); // SIGTERM.

      // Several retry periods later a stopped service must not respawn.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(launches, 1);

      // A second stop shares the first (completed) future.
      await service.stop().timeout(const Duration(milliseconds: 100));
      expect(launches, 1);

      // start() after stop() must not launch either.
      service.start();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(launches, 1);

      expect(logs.join('\n'), contains('[Bridge] stop'));
    },
  );

  test(
    'stop without a running helper is a no-op and still idempotent',
    () async {
      final logs = <String>[];
      final service = BridgeService.forTesting(
        launch: () async => throw StateError('must not launch'),
        logSink: logs.add,
        profileFile: profileFile,
      );

      await service.stop();
      await service.stop();
      expect(
        logs.where((line) => line.contains('[Bridge] stop: idle')),
        hasLength(1),
      );
    },
  );

  test(
    'stop flushes the queued log line to the shared log file',
    () async {
      final logFile = File('${temp.path}/soundcore-bridge.log');
      // No log sink on purpose: this exercises the shared file writer.
      final service = BridgeService.forTesting(
        launch: () async => throw StateError('must not launch'),
        profileFile: profileFile,
        logFile: logFile,
      );

      await service.stop();
      // `stop` must flush on its own: reading right after it returns has to
      // show the stop line without a sleep or an explicit flush.
      expect(logFile.readAsLinesSync().last, contains('[Bridge] stop: idle'));
      // And an explicit flush is idempotent on the now-empty queue.
      await service.flushLog();
      expect(logFile.readAsLinesSync().last, contains('[Bridge] stop: idle'));
    },
  );

  test(
    'an immediately exiting helper backs off instead of respawning at the base delay',
    () async {
      final launches = <int>[];
      final clock = Stopwatch()..start();
      final service = BridgeService.forTesting(
        launch: () async {
          launches.add(clock.elapsedMilliseconds);
          return Process.start('/bin/sh', const ['-c', 'exit 1']);
        },
        retryDelay: const Duration(milliseconds: 50),
        logSink: (_) {},
        profileFile: profileFile,
      );

      service.start();
      await Future<void>.delayed(const Duration(milliseconds: 800));
      await service.stop();

      // Exponential ladder: 0, 50, 150, 350, 750 ms. Resetting `_failures` on
      // every successful Process.start (the pre-fix behavior) launches a child
      // every 50 ms instead, which is what the old-helper `device not found:
      // <pid>` crash loop would have produced in the field.
      expect(
        launches.length,
        lessThanOrEqualTo(5),
        reason:
            'immediate exits must grow the retry delay, not respawn at base',
      );
      if (launches.length >= 4) {
        expect(
          launches[2] - launches[1],
          greaterThanOrEqualTo(70),
          reason: 'second retry waits at least 2x the base delay',
        );
        expect(
          launches[3] - launches[2],
          greaterThanOrEqualTo(140),
          reason: 'third retry waits at least 4x the base delay',
        );
      }
    },
  );

  test(
    'stop waits for an in-flight spawn and kills the late helper',
    () async {
      final launcherEntered = Completer<void>();
      final allowStart = Completer<void>();
      final children = <Process>[];
      final logs = <String>[];
      var launches = 0;
      final service = BridgeService.forTesting(
        launch: () async {
          launches++;
          if (!launcherEntered.isCompleted) launcherEntered.complete();
          await allowStart.future;
          final process = await Process.start('/bin/sleep', ['30']);
          children.add(process);
          return process;
        },
        retryDelay: const Duration(milliseconds: 30),
        logSink: logs.add,
        profileFile: profileFile,
      );
      addTearDown(() async {
        if (!allowStart.isCompleted) allowStart.complete();
        for (var i = 0; i < 20 && children.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        try {
          await service.stop();
        } catch (_) {
          // Best effort cleanup.
        }
        for (final process in children) {
          try {
            process.kill(ProcessSignal.sigkill);
          } catch (_) {
            // Already gone.
          }
        }
      });

      service.start();
      await launcherEntered.future.timeout(const Duration(seconds: 5));
      var stopCompleted = false;
      final stopFuture = service.stop(grace: const Duration(seconds: 2));
      unawaited(stopFuture.then((_) => stopCompleted = true));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        stopCompleted,
        isFalse,
        reason: 'stop must wait for the in-flight spawn before returning',
      );

      allowStart.complete();
      await stopFuture.timeout(const Duration(seconds: 5));
      expect(children, hasLength(1));
      final exitCode = await children.single.exitCode.timeout(
        const Duration(seconds: 5),
      );
      expect(exitCode, isNot(0));
      expect(logs.join('\n'), contains('helper started during shutdown; killing'));
      expect(
        logs.where((line) => line.contains('[Bridge] profile=')),
        hasLength(1),
      );

      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(launches, 1);
      expect(
        logs.where((line) => line.contains('[Bridge] profile=')),
        hasLength(1),
      );
    },
  );

  test(
    'stop SIGKILL returns immediately and flushes the stop record',
    () async {
      final logFile = File('${temp.path}/soundcore-bridge.log');
      final launched = Completer<Process>();
      final children = <Process>[];
      addTearDown(() {
        for (final process in children) {
          try {
            process.kill(ProcessSignal.sigkill);
          } catch (_) {
            // Already gone.
          }
        }
      });
      final readyFile = File('${temp.path}/helper_ready');
      final service = BridgeService.forTesting(
        launch: () async {
          final process = await Process.start('/bin/sh', <String>[
            '-c',
            _ignoreTermScript(readyFile.path),
          ]);
          children.add(process);
          final clock = Stopwatch()..start();
          while (clock.elapsed < const Duration(seconds: 5) &&
              !readyFile.existsSync()) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          if (!launched.isCompleted) launched.complete(process);
          return process;
        },
        profileFile: profileFile,
        logFile: logFile,
      );
      addTearDown(service.stop);

      service.start();
      final process = await launched.future.timeout(
        const Duration(seconds: 5),
      );
      await _settle();

      final clock = Stopwatch()..start();
      await service.stop(grace: const Duration(milliseconds: 100));
      clock.stop();

      final logged = logFile.readAsStringSync();
      expect(logged, contains('[Bridge] stop: SIGKILL after 100ms'));
      expect(
        clock.elapsedMilliseconds,
        lessThan(900),
        reason: 'stop must not wait for a confirmation after SIGKILL',
      );
      final exitCode = await process.exitCode.timeout(
        const Duration(seconds: 2),
      );
      expect(exitCode, isNot(0));
    },
  );

  test(
    'a late spawn that ignores SIGTERM is force-killed while shutting down',
    () async {
      final launcherEntered = Completer<void>();
      final allowStart = Completer<void>();
      final children = <Process>[];
      final logs = <String>[];
      final readyFile = File('${temp.path}/helper_ready');
      final service = BridgeService.forTesting(
        launch: () async {
          if (!launcherEntered.isCompleted) launcherEntered.complete();
          await allowStart.future;
          final process = await Process.start('/bin/sh', <String>[
            '-c',
            _ignoreTermScript(readyFile.path),
          ]);
          final clock = Stopwatch()..start();
          while (clock.elapsed < const Duration(seconds: 5) &&
              !readyFile.existsSync()) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          children.add(process);
          return process;
        },
        retryDelay: const Duration(milliseconds: 30),
        logSink: logs.add,
        profileFile: profileFile,
      );
      addTearDown(() async {
        if (!allowStart.isCompleted) allowStart.complete();
        for (var i = 0; i < 20 && children.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        try {
          await service.stop();
        } catch (_) {
          // Best effort cleanup.
        }
        for (final process in children) {
          try {
            process.kill(ProcessSignal.sigkill);
          } catch (_) {
            // Already gone.
          }
        }
      });

      service.start();
      await launcherEntered.future.timeout(const Duration(seconds: 5));
      await service.stop(grace: const Duration(milliseconds: 50));
      allowStart.complete();

      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (DateTime.now().isBefore(deadline) &&
          (children.isEmpty ||
              !logs.any(
                (line) => line.contains('helper started during shutdown'),
              ))) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(children, hasLength(1));
      expect(
        logs.join('\n'),
        contains('helper started during shutdown; killing'),
      );

      final exitCode = await children.single.exitCode.timeout(
        const Duration(seconds: 3),
      );
      expect(exitCode, isNot(0));
      expect(
        logs.where((line) => line.contains('[Bridge] profile=')),
        hasLength(1),
      );
    },
  );
}
