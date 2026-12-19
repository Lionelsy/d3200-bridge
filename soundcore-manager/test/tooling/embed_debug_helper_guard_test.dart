// Regression tests for packaging/embed-debug-helper.sh.
//
// Release and dist app bundles share CFBundleIdentifier with Debug builds.
// The script must refuse those paths (and installed /Applications bundles)
// before modifying any file, because it overwrites the embedded helper and
// re-signs with DebugProfile.entitlements.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

Directory _repoRoot() {
  var dir = Directory.current.absolute;
  while (true) {
    if (File('${dir.path}/packaging/embed-debug-helper.sh').existsSync()) {
      return dir;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) {
      throw StateError(
        'repository root not found from ${Directory.current.path}',
      );
    }
    dir = parent;
  }
}

void _writeFakeApp(Directory app) {
  final macos = Directory('${app.path}/Contents/MacOS')
    ..createSync(recursive: true);
  Directory('${app.path}/Contents/Resources').createSync(recursive: true);
  File('/usr/bin/true').copySync('${macos.path}/D3200 Bridge');
  File('${app.path}/Contents/Info.plist').writeAsStringSync('''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>io.github.lionelsy.d3200bridge</string>
  <key>CFBundleExecutable</key><string>D3200 Bridge</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleName</key><string>D3200 Bridge</string>
</dict>
</plist>
''');
  final helper = File('${app.path}/Contents/Resources/pcm2blackhole');
  helper.writeAsStringSync('stale helper placeholder\n');
  final chmod = Process.runSync('chmod', <String>['755', helper.path]);
  if (chmod.exitCode != 0) {
    throw StateError('chmod failed: ${chmod.stderr}');
  }
}

Map<String, List<int>> _snapshot(Directory app) {
  final entries = <String, List<int>>{};
  final prefix = '${app.path}/';
  for (final entity in app.listSync(recursive: true, followLinks: false)) {
    if (entity is File) {
      entries[entity.path.substring(prefix.length)] = entity.readAsBytesSync();
    }
  }
  return entries;
}

void _expectUnchanged(
  Directory app,
  Map<String, List<int>> before,
  Map<String, List<int>> after,
) {
  final beforePaths = before.keys.toList()..sort();
  final afterPaths = after.keys.toList()..sort();
  expect(
    afterPaths,
    equals(beforePaths),
    reason: 'bundle file list changed under ${app.path}',
  );
  for (final path in beforePaths) {
    expect(
      after[path],
      equals(before[path]),
      reason: 'bundle file was modified: ${app.path}/$path',
    );
  }
}

void main() {
  final repo = _repoRoot();
  final script = File('${repo.path}/packaging/embed-debug-helper.sh');

  test('refuses dist and Release bundles without modifying them', () async {
    final tempRoot = Directory.systemTemp.createTempSync(
      'embed_debug_helper_guard_',
    );
    addTearDown(() {
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    const targets = <String>[
      'dist/D3200 Bridge.app',
      'soundcore-manager/build/macos/Build/Products/Release/D3200 Bridge.app',
    ];

    for (final relative in targets) {
      final app = Directory('${tempRoot.path}/$relative');
      _writeFakeApp(app);
      final before = _snapshot(app);

      final result = await Process.run('bash', <String>[
        script.path,
        '--app',
        app.path,
      ], workingDirectory: repo.path).timeout(const Duration(seconds: 120));
      final combined = '${result.stdout}\n${result.stderr}'.trim();

      expect(
        result.exitCode,
        isNot(0),
        reason:
            '--app must refuse a non-Debug bundle at $relative; output:\n'
            '$combined',
      );
      expect(
        combined,
        isNot(endsWith('EMBED-DEBUG-HELPER: OK')),
        reason: 'script reported success for non-Debug bundle at $relative',
      );

      _expectUnchanged(app, before, _snapshot(app));
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('refuses an installed /Applications path before any lookup', () async {
    final result = await Process.run('bash', <String>[
      script.path,
      '--app',
      '/Applications/__embed_debug_helper_guard_missing__.app',
    ], workingDirectory: repo.path).timeout(const Duration(seconds: 120));
    final combined = '${result.stdout}\n${result.stderr}'.trim();

    expect(
      result.exitCode,
      isNot(0),
      reason: '/Applications paths must be refused; output:\n$combined',
    );
    expect(
      combined,
      contains('refusing to modify an installed app bundle'),
      reason: 'output should explain the /Applications refusal:\n$combined',
    );
  }, timeout: const Timeout(Duration(minutes: 3)));
}
