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
}
