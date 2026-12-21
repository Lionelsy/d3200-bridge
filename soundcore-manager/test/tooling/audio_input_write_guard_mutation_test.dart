// Regression test for the test-host write refusal in `attemptSwitch`.
//
// The test-host write refusal is the last barrier in front of the single real
// `AudioObjectSetPropertyData` write
// (`macos/Runner/AudioInput/AudioInputMonitor.swift`). The offline source test
// must pin the guard at the `attemptSwitch` call site, not just assert the
// read-only `wouldWriteRealHAL` property and the XCTest tokens elsewhere in
// the file. Otherwise a regression that deletes the guard call and re-exposes
// the app-hosted test host to the developer's real system default input stays
// green offline.
//
// How it runs: it mirrors the package into a throwaway directory (pubspec,
// package config, `test/`, `lib/`, `assets/`, the native sources), then:
//   1. proves the mirrored `test/tooling/audio_input_native_source_test.dart` passes
//      on the unmutated sources (control run), and
//   2. deletes the `guard wouldWriteRealHAL` stanza from `attemptSwitch` in
//      the mirrored Swift source and requires that the same offline source
//      test now FAILS.
//
// What this test can prove: whether the offline source gate rejects a tree
// whose `attemptSwitch` lost the test-host write refusal. What it cannot
// prove: the real HAL outcome (the mirrored Swift file is only read as text by
// the mirrored test; nothing is compiled, no driver is loaded and no CoreAudio
// function is called). Nothing outside the temp mirror is written.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const String _monitorRelativePath =
    'macos/Runner/AudioInput/AudioInputMonitor.swift';
const String _sourceTestRelativePath = 'test/tooling/audio_input_native_source_test.dart';
const String _guardCall = 'guard wouldWriteRealHAL';

void main() {
  test(
    'the offline source test rejects a tree whose attemptSwitch lost the '
    'test-host write guard',
    () {
      final source = File(_monitorRelativePath).readAsStringSync();
      if (!source.contains(_guardCall)) {
        fail(
          'the test-host write refusal is already missing from the monitor '
          'source, so its deletion cannot be simulated. Restore `$_guardCall` '
          'in attemptSwitch first.',
        );
      }
      final guardless = _withoutWriteGuard(source);
      expect(
        guardless,
        isNot(contains(_guardCall)),
        reason: 'the simulated regression must remove every guard call',
      );
      expect(
        guardless,
        contains('AudioObjectSetPropertyData('),
        reason: 'the simulated regression must only drop the guard, not the '
            'single real default-input write',
      );

      final mirror = Directory.systemTemp.createTempSync('d3200_guard_pin_');
      try {
        _mirrorPackage(Directory.current, mirror);

        final control = _runMirroredSourceTest(mirror);
        if (control != null) {
          fail(
            'the mirrored offline source test does not pass on the unmutated '
            'sources, so the mutation check below cannot be trusted. If the '
            'test now reads another file, extend the mirror copy list.\n'
            '$control',
          );
        }

        File('${mirror.path}/$_monitorRelativePath')
            .writeAsStringSync(guardless);
        final mutated = _runMirroredSourceTest(mirror);
        expect(
          mutated,
          isNotNull,
          reason:
              'removing `$_guardCall` from attemptSwitch left the offline '
              'source test green. The test-host write refusal is the last '
              'barrier in front of the single real default-input write, and '
              'no test pins its call site: a regression would let the '
              'app-hosted test host write the developer\'s real system '
              'default input unnoticed. Pin the guard inside attemptSwitch '
              '(before the single AudioObjectSetPropertyData write) so this '
              'mutation makes the offline source test fail.',
        );
        expect(
          mutated,
          contains('Some tests failed'),
          reason:
              'the mutated run did not fail inside the test suite, so the '
              'non-zero exit is an environment or tooling error rather than '
              'the mutation being caught:\n$mutated',
        );
      } finally {
        try {
          mirror.deleteSync(recursive: true);
        } catch (_) {
          // A leftover temp directory must not decide the regression.
        }
      }
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}

/// Removes the `guard wouldWriteRealHAL` statement (through its matching
/// closing brace at the same indentation) and keeps every other line.
String _withoutWriteGuard(String source) {
  final lines = source.split('\n');
  final start =
      lines.indexWhere((line) => line.trim() == 'guard wouldWriteRealHAL else {');
  if (start < 0) {
    throw StateError('missing `$_guardCall` statement');
  }
  final indent =
      RegExp(r'^(\s*)').firstMatch(lines[start])?.group(1) ?? '';
  final closing = '$indent}';
  for (var index = start + 1; index < lines.length; index++) {
    if (lines[index].trimRight() == closing) {
      return [...lines.sublist(0, start), ...lines.sublist(index + 1)].join('\n');
    }
  }
  throw StateError('`$_guardCall` has no closing brace');
}

/// Mirrors only what the offline source test needs to read, plus the package
/// metadata `flutter test` needs to start in the mirror directory.
void _mirrorPackage(Directory root, Directory mirror) {
  void copyFile(String relative) {
    final source = File('${root.path}/$relative');
    if (!source.existsSync()) return;
    final target = File('${mirror.path}/$relative');
    target.parent.createSync(recursive: true);
    source.copySync(target.path);
  }

  copyFile('pubspec.yaml');
  copyFile('pubspec.lock');
  copyFile('.flutter-plugins-dependencies');
  copyFile('analysis_options.yaml');
  copyFile('l10n.yaml');
  for (final name in const [
    'package_config.json',
    'package_graph.json',
    'version',
    'native_assets.yaml',
  ]) {
    copyFile('.dart_tool/$name');
  }
  for (final relative in const [
    'test',
    'lib',
    'assets',
    'macos/Runner',
    'macos/RunnerTests',
    'macos/Runner.xcodeproj',
  ]) {
    final source = Directory('${root.path}/$relative');
    if (source.existsSync()) {
      _copyTree(source, Directory('${mirror.path}/$relative'));
    }
  }

  if (!File('${mirror.path}/.dart_tool/package_config.json').existsSync()) {
    fail(
      'the package has no .dart_tool/package_config.json; run `flutter test` '
      'in the package once so the mirror can reuse it.',
    );
  }
}

void _copyTree(Directory source, Directory target) {
  target.createSync(recursive: true);
  for (final entity in source.listSync(followLinks: false)) {
    final name = entity.path.substring(entity.path.lastIndexOf('/') + 1);
    final destination = '${target.path}/$name';
    if (entity is Directory) {
      _copyTree(entity, Directory(destination));
    } else if (entity is File) {
      entity.copySync(destination);
    }
    // Links are generated build artifacts; the mirrored sources have none.
  }
}

/// Runs the mirrored offline source test. Returns null on success, the combined
/// output on failure (so a broken mirror is reported instead of being mistaken
/// for a caught regression).
String? _runMirroredSourceTest(Directory mirror) {
  final ProcessResult result;
  try {
    result = Process.runSync(
      'flutter',
      // Force a stable reporter: on GitHub Actions Flutter defaults to the
      // `github` reporter, whose summary is an `::error::` annotation instead
      // of "Some tests failed", making the caller's assertion depend on CI.
      const ['test', '--reporter', 'compact', _sourceTestRelativePath],
      workingDirectory: mirror.path,
    );
  } on ProcessException catch (error) {
    return 'could not launch flutter: $error';
  }
  if (result.exitCode == 0) return null;
  return 'exit=${result.exitCode}\n${result.stdout}\n${result.stderr}';
}
