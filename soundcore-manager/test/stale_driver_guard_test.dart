// Reproduction: packaging/build-installer.sh's stale-driver guard only checks
// the mtime of BlackHole.c, BlackHole.plist and project.pbxproj against the
// driver executable. blackhole-src/NOTICE and
// blackhole-src/BlackHole/D3200Mic.icns are also build inputs that
// packaging/build-driver.sh installs into the driver bundle, so changing only
// those resources and running build-installer.sh without rebuilding the driver
// would package the stale GPL modification notice / icon. The guard must
// refuse such a stale driver.
//
// The test extracts the guard block verbatim from packaging/build-installer.sh
// and runs it against a synthetic tree, so it exercises the real guard logic
// instead of reimplementing it.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const String _driverBinRel =
    'dist/r4/D3200Mic.driver/Contents/MacOS/D3200Mic';
const String _bundleNoticeRel =
    'dist/r4/D3200Mic.driver/Contents/Resources/NOTICE';
const String _bundleIconRel =
    'dist/r4/D3200Mic.driver/Contents/Resources/D3200Mic.icns';

String _findRepoRoot() {
  var dir = Directory.current.absolute;
  for (var i = 0; i < 8; i++) {
    if (File('${dir.path}/packaging/build-installer.sh').existsSync() &&
        File('${dir.path}/blackhole-src/NOTICE').existsSync()) {
      return dir.path;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) {
      break;
    }
    dir = parent;
  }
  throw StateError(
    'cannot locate repository root from ${Directory.current.path}',
  );
}

String _extractStaleDriverGuard(String script) {
  final lines = script.split('\n');
  var anchor = -1;
  for (var i = 0; i < lines.length; i++) {
    if (lines[i].contains('STALE_DRIVER_SRC')) {
      anchor = i;
      break;
    }
  }
  if (anchor < 0) {
    throw StateError('stale-driver guard not found in build-installer.sh');
  }
  var start = -1;
  for (var i = anchor; i >= 0; i--) {
    if (lines[i]
        .trimLeft()
        .startsWith('if [ "\$DRIVER_FROM_R4" -eq 1 ]')) {
      start = i;
      break;
    }
  }
  if (start < 0) {
    for (var i = anchor; i >= 0; i--) {
      if (lines[i].trimLeft().startsWith('if ')) {
        start = i;
        break;
      }
    }
  }
  if (start < 0) {
    throw StateError('cannot locate the enclosing if for the stale guard');
  }
  var depth = 0;
  final out = <String>[];
  for (var i = start; i < lines.length; i++) {
    final line = lines[i];
    final trimmed = line.trim();
    out.add(line);
    if (RegExp(r'^(if|for|while|case)\b').hasMatch(trimmed)) {
      depth++;
    }
    if (RegExp(r'^(fi|done|esac)$').hasMatch(trimmed)) {
      depth--;
      if (depth <= 0) {
        return out.join('\n');
      }
    }
  }
  throw StateError('unterminated stale-driver guard in build-installer.sh');
}

Future<ProcessResult> _runGuard(
  String guardSource, {
  required Set<String> changedSinceBuild,
}) async {
  final root = Directory.systemTemp.createTempSync('stale-driver-guard-');
  addTearDown(() => root.deleteSync(recursive: true));

  final sources = <String, String>{
    'blackhole-src/BlackHole/BlackHole.c': '// source\n',
    'blackhole-src/BlackHole/BlackHole.plist': '<plist>source</plist>\n',
    'blackhole-src/BlackHole/D3200Mic.icns': 'old icon bytes\n',
    'blackhole-src/BlackHole.xcodeproj/project.pbxproj': '// project\n',
    'blackhole-src/NOTICE': 'old modification notice\n',
  };
  final oldMtime = DateTime.utc(2026, 1, 1, 1);
  for (final entry in sources.entries) {
    final file = File('${root.path}/${entry.key}');
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(entry.value);
    file.setLastModifiedSync(oldMtime);
  }

  final bin = File('${root.path}/$_driverBinRel');
  bin.parent.createSync(recursive: true);
  bin.writeAsStringSync('driver binary\n');
  bin.setLastModifiedSync(DateTime.utc(2026, 1, 1, 2));

  // The existing driver bundle carries the old resources.
  for (final entry in <String, String>{
    _bundleNoticeRel: 'old modification notice\n',
    _bundleIconRel: 'old icon bytes\n',
  }.entries) {
    final file = File('${root.path}/${entry.key}');
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(entry.value);
    file.setLastModifiedSync(oldMtime);
  }

  final newerMtime = DateTime.utc(2026, 1, 1, 3);
  for (final rel in changedSinceBuild) {
    final file = File('${root.path}/$rel');
    file.writeAsStringSync('updated after the last driver build\n');
    file.setLastModifiedSync(newerMtime);
  }

  final guardFile = File('${root.path}/guard.sh');
  guardFile.writeAsStringSync(guardSource);

  return Process.run(
    'bash',
    <String>[
      '-c',
      r'set -uo pipefail; ROOT="$1"; DRIVER_BIN="$2"; DRIVER_FROM_R4=1; . "$3"',
      '_',
      root.path,
      bin.path,
      guardFile.path,
    ],
  );
}

void main() {
  late String guardSource;

  setUpAll(() {
    final repoRoot = _findRepoRoot();
    final script = File('$repoRoot/packaging/build-installer.sh');
    guardSource = _extractStaleDriverGuard(script.readAsStringSync());
  });

  test(
    'control: stale-driver guard refuses when BlackHole.c changed after the build',
    () async {
      final result = await _runGuard(
        guardSource,
        changedSinceBuild: <String>{'blackhole-src/BlackHole/BlackHole.c'},
      );
      expect(
        result.exitCode,
        isNot(0),
        reason:
            'guard must refuse a driver built before BlackHole.c changed; '
            'stdout=${result.stdout}\nstderr=${result.stderr}',
      );
    },
  );

  test(
    'stale-driver guard refuses when blackhole-src/NOTICE changed after the build',
    () async {
      final result = await _runGuard(
        guardSource,
        changedSinceBuild: <String>{'blackhole-src/NOTICE'},
      );
      expect(
        result.exitCode,
        isNot(0),
        reason:
            'build-installer.sh must refuse to package a driver whose '
            'Contents/Resources/NOTICE predates blackhole-src/NOTICE; '
            'stdout=${result.stdout}\nstderr=${result.stderr}',
      );
    },
  );

  test(
    'stale-driver guard refuses when D3200Mic.icns changed after the build',
    () async {
      final result = await _runGuard(
        guardSource,
        changedSinceBuild: <String>{
          'blackhole-src/BlackHole/D3200Mic.icns',
        },
      );
      expect(
        result.exitCode,
        isNot(0),
        reason:
            'build-installer.sh must refuse to package a driver whose '
            'Contents/Resources/D3200Mic.icns predates the source icon; '
            'stdout=${result.stdout}\nstderr=${result.stderr}',
      );
    },
  );
}
