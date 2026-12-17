// Helper launch arguments and the idle-sleep setting.
//
// The settings hook is read once after the bundled helper is confirmed to
// exist and before it is spawned. A true `monitorSleepWhenIdle` (the default)
// appends `--monitor-idle-sleep` as the ninth argument; only an explicit false
// keeps the eight-element form. The launcher test seam and the missing-helper
// branch never read settings, and the default test loader never consults the
// persisted settings file.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/platform/bridge_service.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter_test/flutter_test.dart';

String _helperScript(String argvPath) {
  final quoted = argvPath.replaceAll("'", "'\\''");
  return '#!/bin/sh\n'
      'printf \'%s\\n\' "\$@" > \'$quoted.tmp\' && mv \'$quoted.tmp\' \'$quoted\'\n'
      'exec sleep 30\n';
}

Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late Directory temp;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('bridge_monitor_flag_');
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  Future<(List<String>, File)> spawnAndReadArgs({
    required String tag,
    Future<AppSettings> Function()? settingsLoader,
  }) async {
    final argvFile = File('${temp.path}/argv_$tag.txt');
    final profileFile = File('${temp.path}/audio_profile_$tag.json');
    final helper = File('${temp.path}/helper_$tag.sh')
      ..writeAsStringSync(_helperScript(argvFile.path));
    Process.runSync('/bin/chmod', <String>['755', helper.path]);
    final logs = <String>[];
    final service = BridgeService.forTesting(
      logSink: logs.add,
      profileFile: profileFile,
      logFile: File('${temp.path}/bridge_$tag.log'),
      helperPath: helper.path,
      settingsLoader: settingsLoader,
    );
    addTearDown(() async {
      try {
        await service.stop();
      } catch (_) {
        // Best effort cleanup.
      }
    });

    service.start();
    final clock = Stopwatch()..start();
    while (clock.elapsed < const Duration(seconds: 5)) {
      if (argvFile.existsSync() && argvFile.readAsStringSync().isNotEmpty) {
        return (argvFile.readAsLinesSync(), profileFile);
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    fail('helper did not write its argv: $logs');
  }

  test(
    'true monitorSleepWhenIdle appends --monitor-idle-sleep as arg 9',
    () async {
      var loaderCalls = 0;
      final (args, profileFile) = await spawnAndReadArgs(
        tag: 'sleep_on',
        settingsLoader: () async {
          loaderCalls++;
          return const AppSettings(monitorSleepWhenIdle: true);
        },
      );
      final expectedDefault = buildBridgeHelperArgs(
        profileId: 'shirt',
        profileFile: profileFile.path,
        parentPid: pid,
      );

      expect(args, hasLength(9));
      expect(args.sublist(0, 8), expectedDefault);
      expect(args[8], '--monitor-idle-sleep');
      expect(loaderCalls, 1, reason: 'settings are read once per spawn');
    },
  );

  test('default settings append --monitor-idle-sleep as arg 9', () async {
    final (args, profileFile) = await spawnAndReadArgs(tag: 'default');
    final expectedBase = buildBridgeHelperArgs(
      profileId: 'shirt',
      profileFile: profileFile.path,
      parentPid: pid,
    );

    expect(args, hasLength(9));
    expect(args.sublist(0, 8), expectedBase);
    expect(args[8], '--monitor-idle-sleep');
  });

  test('explicitly disabled idle sleep keeps the eight-element argv', () async {
    final (args, profileFile) = await spawnAndReadArgs(
      tag: 'sleep_off',
      settingsLoader: () async =>
          const AppSettings(monitorSleepWhenIdle: false),
    );
    final expectedDefault = buildBridgeHelperArgs(
      profileId: 'shirt',
      profileFile: profileFile.path,
      parentPid: pid,
    );

    expect(args, expectedDefault);
    expect(args, hasLength(8));
  });

  test(
    'a failing settings loader falls back to always-on and still spawns',
    () async {
      final (args, profileFile) = await spawnAndReadArgs(
        tag: 'async_throw',
        settingsLoader: () async {
          throw StateError('settings unreadable');
        },
      );
      final expectedDefault = buildBridgeHelperArgs(
        profileId: 'shirt',
        profileFile: profileFile.path,
        parentPid: pid,
      );

      expect(args, expectedDefault);
      expect(args, hasLength(8));

      final (syncArgs, syncProfileFile) = await spawnAndReadArgs(
        tag: 'sync_throw',
        settingsLoader: () => throw StateError('settings threw synchronously'),
      );
      final syncExpected = buildBridgeHelperArgs(
        profileId: 'shirt',
        profileFile: syncProfileFile.path,
        parentPid: pid,
      );
      expect(syncArgs, syncExpected);
      expect(syncArgs, hasLength(8));
    },
  );

  test('the launcher seam never reads the settings loader', () async {
    var loaderCalls = 0;
    final launched = Completer<Process>();
    final children = <Process>[];
    final service = BridgeService.forTesting(
      launch: () async {
        final process = await Process.start('/bin/sleep', ['30']);
        children.add(process);
        if (!launched.isCompleted) launched.complete(process);
        return process;
      },
      retryDelay: const Duration(milliseconds: 30),
      logSink: (_) {},
      profileFile: File('${temp.path}/audio_launcher.json'),
      logFile: File('${temp.path}/bridge_launcher.log'),
      settingsLoader: () async {
        loaderCalls++;
        return const AppSettings(monitorSleepWhenIdle: true);
      },
    );
    addTearDown(() async {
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
    await launched.future.timeout(const Duration(seconds: 5));
    await _settle();
    expect(loaderCalls, 0);
    await service.stop();
  });

  test(
    'the missing-helper branch fails synchronously without reading settings',
    () async {
      var loaderCalls = 0;
      final logs = <String>[];
      final service = BridgeService.forTesting(
        logSink: logs.add,
        profileFile: File('${temp.path}/audio_missing.json'),
        logFile: File('${temp.path}/bridge_missing.log'),
        helperPath: '${temp.path}/does_not_exist/pcm2blackhole',
        settingsLoader: () async {
          loaderCalls++;
          return const AppSettings(monitorSleepWhenIdle: true);
        },
      );

      service.start();
      expect(service.health.value.isFailed, isTrue);
      expect(loaderCalls, 0);
      await _settle();
      expect(loaderCalls, 0);
      expect(logs.join('\n'), contains('helper not bundled'));
      await service.stop();
    },
  );

  test(
    'the default test loader never reads the persisted settings store',
    () async {
      final settingsFile = File('${temp.path}/app_settings.json')
        ..writeAsStringSync('{"monitorSleepWhenIdle": true}');
      AppSettingsStore.debugFileOverride = settingsFile;
      addTearDown(() => AppSettingsStore.debugFileOverride = null);

      final (args, profileFile) = await spawnAndReadArgs(
        tag: 'isolated_default',
      );
      final expectedBase = buildBridgeHelperArgs(
        profileId: 'shirt',
        profileFile: profileFile.path,
        parentPid: pid,
      );

      expect(args, hasLength(9));
      expect(args.sublist(0, 8), expectedBase);
      expect(args[8], '--monitor-idle-sleep');
    },
  );

  test('production constructor wires the persisted settings loader', () {
    // Every behavioural case above injects a loader (or uses the isolated
    // forTesting default). Pin the production constructor's assignment so a
    // regression back to the test default cannot pass unnoticed.
    final source = File('lib/platform/bridge_service.dart').readAsStringSync();
    final constructorStart = source.indexOf('BridgeService._()');
    final forTestingStart = source.indexOf(
      'BridgeService.forTesting(',
      constructorStart,
    );
    expect(constructorStart, greaterThanOrEqualTo(0));
    expect(forTestingStart, greaterThan(constructorStart));
    final constructorCode = source
        .substring(constructorStart, forTestingStart)
        .split('\n')
        .where((line) => !line.trimLeft().startsWith('//'))
        .join('\n');

    expect(
      RegExp(
        r'_settingsLoader\s*=\s*AppSettingsStore\.load\s*,',
      ).hasMatch(constructorCode),
      isTrue,
      reason: 'production must read monitorSleepWhenIdle from the store',
    );
    expect(
      constructorCode,
      isNot(contains('_defaultTestSettingsLoader')),
      reason: 'the test-only default must not replace the production loader',
    );
    expect(
      RegExp(
        r'static final BridgeService instance\s*=\s*BridgeService\._\(\);',
      ).hasMatch(source),
      isTrue,
      reason: 'the shared instance must use the production constructor',
    );
  });
}
