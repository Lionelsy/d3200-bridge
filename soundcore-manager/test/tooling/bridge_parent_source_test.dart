import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Source-level contract test for the helper's parent watchdog.
///
/// The watchdog's real behavior (EPERM alive, ESRCH exit within 2-4 s) needs a
/// deployed driver and a controllable parent process, so it cannot run here.
/// This pins the *shape* of `bridge/main.swift` and the frozen audio numbers.
/// It supplements `swiftc -parse`; it cannot prove the Swift compiles.
void main() {
  // `flutter test` runs from the package root (soundcore-manager). The bridge
  // runtime is split across three sources; guards scan them together in build
  // order.
  final source = const <String>[
    '../bridge/main.swift',
    '../bridge/BridgePolicy.swift',
    '../bridge/BridgeSelfTest.swift',
  ].map((path) => File(path).readAsStringSync()).join('\n');

  String slice(String from, String to) {
    final start = source.indexOf(from);
    if (start < 0) throw StateError('missing anchor: $from');
    final end = source.indexOf(to, start + from.length);
    if (end < 0) throw StateError('missing end anchor: $to');
    return source.substring(start, end);
  }

  final watchdog = slice(
    'func startParentWatchdog(',
    'if let ppid = parentPidArg',
  );

  group('argument parsing', () {
    test('--parent-pid exists and keeps the option/positional branch order', () {
      expect(source, contains('--parent-pid'));
      // Positional arguments (no leading --) are the device name; unknown
      // options are rejected instead of falling through to the device lookup.
      final positionalGuard = source.indexOf(
        'guard argument.hasPrefix("--") else {',
      );
      final targetAssign = source.indexOf('options.targetName = argument');
      expect(positionalGuard, greaterThanOrEqualTo(0));
      expect(targetAssign, greaterThan(positionalGuard));
      expect(source, contains('cliError("unknown option: \\(argument)")'));
      // All value flags share one validated branch.
      final optionCase = source.indexOf(
        'case "--tcp", "--profile", "--profile-file", "--parent-pid":',
      );
      expect(optionCase, greaterThanOrEqualTo(0));
      final tcp = source.indexOf('case "--tcp":', optionCase);
      final profile = source.indexOf('case "--profile":', optionCase);
      final profileFile = source.indexOf('case "--profile-file":', optionCase);
      final parentPid = source.indexOf('options.parentPid = pid', optionCase);
      expect(tcp, greaterThan(optionCase));
      expect(profile, greaterThan(tcp));
      expect(profileFile, greaterThan(profile));
      expect(parentPid, greaterThan(profileFile));
    });

    test('a bad --parent-pid value is a hard error before device lookup', () {
      final parse = source.indexOf(
        'case "--tcp", "--profile", "--profile-file", "--parent-pid":',
      );
      final guardAt = source.indexOf('bad --parent-pid value');
      final deviceLookup = source.indexOf(
        'guard let deviceID = findAudioDevice(',
      );
      expect(parse, greaterThanOrEqualTo(0));
      expect(guardAt, greaterThan(parse));
      expect(deviceLookup, greaterThan(guardAt));
      final badValue = source.substring(parse, deviceLookup);
      // Missing value is shared by all options; non-numeric and non-positive
      // take the --parent-pid path. Both end in cliError -> exit(1).
      expect(badValue, contains('missing value for \\(name)'));
      expect(badValue, contains('guard let pid = pid_t(value), pid > 0'));
      expect(badValue, contains('cliError("bad --parent-pid value")'));
      final cliError = slice('func cliError(', 'func parseArguments(');
      expect(cliError, contains('exit(1)'));
    });

    test('the watchdog only starts when a positive pid was supplied', () {
      expect(
        source,
        contains('if let ppid = parentPidArg, ppid > 0 {'),
      );
      expect(source, contains('parentWatchdogTimer = startParentWatchdog(ppid)'));
    });
  });

  group('parent watchdog', () {
    test('polls kill(pid, 0) every 2 s on its own queue', () {
      expect(watchdog, contains('kill('));
      expect(watchdog, contains('kill(parentPid, 0)'));
      expect(
        watchdog,
        contains('DispatchQueue(label: "pcm2blackhole.parent")'),
      );
      expect(watchdog, contains('DispatchSource.makeTimerSource'));
      expect(RegExp(r'repeating:\s*2\.0').hasMatch(watchdog), isTrue);
      // errno must be reset first and read immediately after kill returns.
      expect(watchdog, contains('errno = 0'));
      expect(watchdog, contains('let checkErrno = errno'));
      expect(
        watchdog.indexOf('let checkErrno = errno'),
        greaterThan(watchdog.indexOf('kill(parentPid, 0)')),
      );
    });

    test('ESRCH exits 0 after logging, EPERM counts as alive', () {
      expect(watchdog, contains('ESRCH'));
      expect(watchdog, contains('EPERM'));
      expect(watchdog, contains('gone; exiting'));
      expect(
        RegExp(r'case ESRCH:[\s\S]*?exit\(0\)').hasMatch(watchdog),
        isTrue,
        reason: 'the ESRCH branch must exit(0)',
      );
      final eperm = slice('case EPERM:', 'case ESRCH:');
      expect(eperm, contains('treating as alive'));
      expect(eperm, contains('warnedEPERM'));
      expect(eperm, isNot(contains('exit(')));
    });

    test('never blocks or tears down the audio path', () {
      for (final forbidden in <String>[
        'finishAfterDrain',
        'player.stop',
        'engine.stop',
        'monitor.stop',
        'pcm2blackhole.input',
        'writeLog',
        'signal(',
      ]) {
        expect(
          watchdog,
          isNot(contains(forbidden)),
          reason: 'watchdog must not reference $forbidden',
        );
      }
    });
  });

  group('frozen audio parameters', () {
    test('queue targets, readback threshold and formats are untouched', () {
      expect(source, contains('static let targetMs: Double = 120'));
      expect(source, contains('static let queueJumpMs: Double = 320'));
      expect(
        source,
        contains('let queueTargetMs: Double = QueueDecision.targetMs'),
      );
      expect(source, contains('let probeThreshold: Float = 0.01'));
      expect(source, contains('sampleRate: 48000'));
      expect(source, contains('channels: 1'));
    });
  });
}
