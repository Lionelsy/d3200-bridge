// Regression test for packaging/build-driver.sh's driver cache.
//
// The cache fingerprint must track every build input that reaches the driver
// pkg. `pkgbuild --scripts packaging/driver-scripts` packs the whole directory,
// so adding or removing any file there must invalidate the cached pkg instead
// of reusing one that lacks (or keeps) that file.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

Directory _repoRoot() {
  var dir = Directory.current.absolute;
  while (true) {
    if (File('${dir.path}/packaging/build-driver.sh').existsSync()) {
      return dir;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) {
      fail('cannot locate repository root from ${Directory.current.path}');
    }
    dir = parent;
  }
}

String _extractFunction(String scriptText, String name) {
  final lines = scriptText.split('\n');
  final start = lines.indexWhere((line) => line.startsWith('$name() {'));
  if (start < 0) {
    fail('missing shell function $name in packaging/build-driver.sh');
  }
  final end = lines.indexOf('}', start);
  if (end < 0) {
    fail('unterminated shell function $name in packaging/build-driver.sh');
  }
  return '${lines.sublist(start, end + 1).join('\n')}\n';
}

class _CacheFixture {
  _CacheFixture({
    required this.temp,
    required this.root,
    required this.funcs,
    required this.stubBin,
    required this.driverName,
    required this.driverExecutable,
  });

  final Directory temp;
  final Directory root;
  final File funcs;
  final Directory stubBin;
  final String driverName;
  final String driverExecutable;

  void writeFile(String relative, String content, {bool executable = false}) {
    final file = File('${root.path}/$relative');
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
    if (executable) {
      Process.runSync('chmod', <String>['755', file.path]);
    }
  }

  ProcessResult _runCacheAction(String action) {
    return Process.runSync(
      'bash',
      <String>[
        '-c',
        r'''
set -uo pipefail
. "$ROOT/packaging/product.env"
. "$FUNCS"
DIST="$ROOT/dist"
OUT="$DIST/r4"
DERIV="$ROOT/build-packaging-r4"
VERSION=1.2.0
BUILD_NUMBER=10
DRIVER_CACHE_SCHEMA=2
DRIVER_CACHE_FINGERPRINT="$DERIV/driver-inputs.sha256"
PATH="$STUBBIN:$PATH"
export PATH
case "$ACTION" in
  hash) driver_inputs_hash ;;
  valid) driver_cache_valid ;;
  *) exit 2 ;;
esac
''',
        'bash',
        root.path,
      ],
      environment: <String, String>{
        'FUNCS': funcs.path,
        'STUBBIN': stubBin.path,
        'ACTION': action,
        'ROOT': root.path,
      },
    );
  }

  String hash() {
    final result = _runCacheAction('hash');
    expect(
      result.exitCode,
      0,
      reason: 'driver_inputs_hash failed: ${result.stderr}',
    );
    final out = (result.stdout as String).trim();
    expect(
      RegExp(r'^[0-9a-f]{64}$').hasMatch(out),
      isTrue,
      reason: 'driver_inputs_hash returned malformed digest: $out',
    );
    return out;
  }

  bool cacheValid() => _runCacheAction('valid').exitCode == 0;

  void seedCache() {
    final pkgroot = Directory('${temp.path}/pkgroot');
    final bundleRel = 'Library/Audio/Plug-Ins/HAL/$driverName';
    final pkgBundle = Directory('${pkgroot.path}/$bundleRel')
      ..createSync(recursive: true);
    _writeBundle(pkgBundle);
    final distBundle = Directory('${root.path}/dist/r4/$driverName');
    distBundle.parent.createSync(recursive: true);
    _copyDirectory(pkgBundle, distBundle);

    final componentPlist = File('${temp.path}/driver-component.plist');
    componentPlist.writeAsStringSync('''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<array>
  <dict>
    <key>BundleHasStrictIdentifier</key>
    <true/>
    <key>BundleIsRelocatable</key>
    <false/>
    <key>BundleIsVersionChecked</key>
    <true/>
    <key>BundleOverwriteAction</key>
    <string>upgrade</string>
    <key>RootRelativeBundlePath</key>
    <string>$bundleRel</string>
  </dict>
</array>
</plist>
''');

    final pkgName = _productValue('DRIVER_PKG_NAME');
    final pkgPath = '${root.path}/dist/r4/$pkgName';

    final build = Process.runSync('pkgbuild', <String>[
      '--root',
      pkgroot.path,
      '--identifier',
      _productValue('DRIVER_BUNDLE_ID'),
      '--version',
      '1.2.0',
      '--component-plist',
      componentPlist.path,
      '--scripts',
      '${root.path}/packaging/driver-scripts',
      '--install-location',
      '/',
      pkgPath,
    ]);
    expect(build.exitCode, 0, reason: 'pkgbuild failed: ${build.stderr}');

    final fingerprint =
        File('${root.path}/build-packaging-r4/driver-inputs.sha256');
    fingerprint.parent.createSync(recursive: true);
    fingerprint.writeAsStringSync('${hash()}\n');
  }

  void _writeBundle(Directory bundle) {
    final info = File('${bundle.path}/Contents/Info.plist');
    info.parent.createSync(recursive: true);
    info.writeAsStringSync('''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>${_productValue('DRIVER_BUNDLE_ID')}</string>
  <key>CFBundleName</key><string>${_productValue('DRIVER_CFBUNDLE_NAME')}</string>
  <key>CFBundleExecutable</key><string>$driverExecutable</string>
  <key>CFBundleShortVersionString</key><string>1.2.0</string>
  <key>CFBundleVersion</key><string>10</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
</dict>
</plist>
''');
    final executableFile =
        File('${bundle.path}/Contents/MacOS/$driverExecutable');
    executableFile.parent.createSync(recursive: true);
    executableFile.writeAsStringSync('driver-binary-v1\n');
    Process.runSync('chmod', <String>['755', executableFile.path]);
    final resources = Directory('${bundle.path}/Contents/Resources')
      ..createSync(recursive: true);
    File('${resources.path}/LICENSE').writeAsStringSync('license\n');
    File('${resources.path}/NOTICE').writeAsStringSync('notice\n');
    File('${resources.path}/D3200Mic.icns').writeAsStringSync('icns\n');
  }

  String _productValue(String key) {
    final result = Process.runSync('bash', <String>[
      '-c',
      r'. "$1" && printf "%s" "${!2}"',
      'bash',
      '${root.path}/packaging/product.env',
      key,
    ]);
    expect(result.exitCode, 0, reason: 'cannot read $key from product.env');
    return (result.stdout as String).trim();
  }

  void _copyDirectory(Directory source, Directory destination) {
    final copy = Process.runSync('ditto', <String>[
      source.path,
      destination.path,
    ]);
    expect(copy.exitCode, 0, reason: 'ditto failed: ${copy.stderr}');
  }
}

_CacheFixture _fixture({bool withExtraScript = false}) {
  final repoRoot = _repoRoot();
  final scriptFile = File('${repoRoot.path}/packaging/build-driver.sh');
  final scriptText = scriptFile.readAsStringSync();

  final temp = Directory.systemTemp.createTempSync('driver-cache-test-');
  addTearDown(() {
    if (temp.existsSync()) {
      temp.deleteSync(recursive: true);
    }
  });

  final root = Directory('${temp.path}/fake-root')..createSync(recursive: true);
  final stubBin = Directory('${temp.path}/stubbin')..createSync(recursive: true);
  final xcodebuild = File('${stubBin.path}/xcodebuild');
  xcodebuild.writeAsStringSync(
    '#!/bin/bash\n'
    '[ "\${1:-}" = "-version" ] || exit 1\n'
    'printf "Xcode 26.0\\nBuild version 17A\\n"\n',
  );
  final lipo = File('${stubBin.path}/lipo');
  lipo.writeAsStringSync(
    '#!/bin/bash\n'
    '[ "\${1:-}" = "-archs" ] || exit 1\n'
    'printf "arm64\\n"\n',
  );
  final codesign = File('${stubBin.path}/codesign');
  codesign.writeAsStringSync('#!/bin/bash\nexit 0\n');
  for (final tool in <File>[xcodebuild, lipo, codesign]) {
    Process.runSync('chmod', <String>['755', tool.path]);
  }

  final funcs = File('${temp.path}/cache-funcs.sh');
  funcs.writeAsStringSync(
    '${_extractFunction(scriptText, 'list_driver_inputs')}\n'
    '${_extractFunction(scriptText, 'driver_inputs_hash')}\n'
    '${_extractFunction(scriptText, 'driver_cache_valid')}\n',
  );

  final fixture = _CacheFixture(
    temp: temp,
    root: root,
    funcs: funcs,
    stubBin: stubBin,
    driverName: 'D3200Mic.driver',
    driverExecutable: 'D3200Mic',
  );
  fixture.writeFile('blackhole-src/BlackHole/BlackHole.c', '// C source\n');
  fixture.writeFile('blackhole-src/BlackHole/BlackHole.plist', '// plist\n');
  fixture.writeFile('blackhole-src/NOTICE', '// notice\n');
  fixture.writeFile(
    'blackhole-src/BlackHole.xcodeproj/project.pbxproj',
    '// pbxproj\n',
  );
  fixture.writeFile(
    'packaging/driver-scripts/preinstall',
    '#!/bin/bash\nexit 0\n',
    executable: true,
  );
  fixture.writeFile(
    'packaging/driver-scripts/postinstall',
    '#!/bin/bash\nexit 0\n',
    executable: true,
  );
  fixture.writeFile(
    'packaging/product.env',
    File('${repoRoot.path}/packaging/product.env').readAsStringSync(),
  );
  fixture.writeFile('soundcore-manager/pubspec.yaml', 'version: 1.2.0+10\n');
  fixture.writeFile('packaging/build-driver.sh', scriptText, executable: true);
  if (withExtraScript) {
    fixture.writeFile(
      'packaging/driver-scripts/extra-helper.sh',
      '#!/bin/bash\necho helper\n',
      executable: true,
    );
  }
  fixture.seedCache();
  return fixture;
}

void main() {
  test('adding a file under packaging/driver-scripts invalidates the driver cache', () {
    final fixture = _fixture();
    expect(
      fixture.cacheValid(),
      isTrue,
      reason: 'baseline cached driver pkg should pass driver_cache_valid',
    );

    fixture.writeFile(
      'packaging/driver-scripts/extra-helper.sh',
      '#!/bin/bash\necho helper\n',
      executable: true,
    );

    expect(
      fixture.cacheValid(),
      isFalse,
      reason:
          'pkgbuild --scripts packs every file in packaging/driver-scripts, '
          'so adding extra-helper.sh must reject the cached driver pkg instead '
          'of reusing a pkg built without it.',
    );
  });

  test('removing an extra file under packaging/driver-scripts invalidates the driver cache', () {
    final fixture = _fixture(withExtraScript: true);
    expect(
      fixture.cacheValid(),
      isTrue,
      reason: 'baseline cached driver pkg should pass driver_cache_valid',
    );

    File('${fixture.root.path}/packaging/driver-scripts/extra-helper.sh')
        .deleteSync();

    expect(
      fixture.cacheValid(),
      isFalse,
      reason:
          'removing extra-helper.sh from packaging/driver-scripts must reject '
          'the cached driver pkg that still carries the removed script.',
    );
  });
}
