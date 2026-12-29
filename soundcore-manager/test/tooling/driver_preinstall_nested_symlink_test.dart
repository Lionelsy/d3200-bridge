// Regression tests for packaging/driver-scripts/preinstall nested symlinks.
//
// The preinstall script refuses a symlink at any of the three fixed bundle
// paths themselves, but nested Contents and Contents/Info.plist symlinks stay
// accepted (only the bundle path is checked). These tests pin that behaviour
// and that removing a legacy bundle whose Contents is a symlink never follows
// the link outside the HAL directory. Every run uses a temporary HAL_DIR
// fixture; the system audio driver directory is never read or written.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const String _targetName = 'D3200Mic.driver';
const String _targetId = 'io.github.lionelsy.d3200mic.driver';
const String _legacyFirstName = 'soundcoreWork.driver';
const String _legacyFirstId = 'com.soundcore.work.driver';
const String _legacySecondName = 'AnkerMic.driver';
const String _legacySecondId = 'com.anker.ankermic.driver';

late String _preinstallPath;

void main() {
  setUpAll(() {
    final root = _repoRoot();
    _preinstallPath = '${root.path}/packaging/driver-scripts/preinstall';
  });

  test('a nested Info.plist symlink to a valid plist is accepted and the legacy bundle is removed', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);
    final outside = _writeBundle(root, 'outside-plist', _legacyFirstId);
    final outsideBefore = _tree(outside);
    final bundle = Directory('${hal.path}/$_legacyFirstName')..createSync();
    final contents = Directory('${bundle.path}/Contents')..createSync();
    Link('${contents.path}/Info.plist')
        .createSync('${outside.path}/Contents/Info.plist');
    _writeBinary(contents);

    final result = await _runPreinstall(root, hal);

    expect(result.exitCode, 0, reason: _output(result));
    expect(
      _lines(result.stdout),
      contains('preinstall: removed legacy ${bundle.path}'),
    );
    expect(_lines(result.stderr), isEmpty);
    expect(_entries(hal), isEmpty);
    _expectTreeUnchanged(outside, outsideBefore, label: 'symlink target');
  });

  test('a nested Contents symlink to a valid bundle is accepted and the symlink target survives removal', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);
    final outside = _writeBundle(root, 'outside-contents', _legacySecondId);
    final outsideBefore = _tree(outside);
    final bundle = Directory('${hal.path}/$_legacySecondName')..createSync();
    Link('${bundle.path}/Contents').createSync('${outside.path}/Contents');

    final result = await _runPreinstall(root, hal);

    expect(result.exitCode, 0, reason: _output(result));
    expect(
      _lines(result.stdout),
      contains('preinstall: removed legacy ${bundle.path}'),
    );
    expect(_lines(result.stderr), isEmpty);
    expect(_entries(hal), isEmpty);
    _expectTreeUnchanged(
      outside,
      outsideBefore,
      label: 'Contents symlink target',
    );
  });

  test('a nested Info.plist symlink on the current driver is accepted for an in-place upgrade', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);
    final outside = _writeBundle(root, 'outside-target-plist', _targetId);
    final outsideBefore = _tree(outside);
    final bundle = Directory('${hal.path}/$_targetName')..createSync();
    final contents = Directory('${bundle.path}/Contents')..createSync();
    Link('${contents.path}/Info.plist')
        .createSync('${outside.path}/Contents/Info.plist');
    _writeBinary(contents);
    final bundleBefore = _tree(bundle);

    final result = await _runPreinstall(root, hal);

    expect(result.exitCode, 0, reason: _output(result));
    expect(
      _lines(result.stdout),
      contains('preinstall: upgrading ${bundle.path} ($_targetId)'),
    );
    expect(_lines(result.stderr), isEmpty);
    expect(_entries(hal), equals(<String>[_targetName]));
    _expectTreeUnchanged(bundle, bundleBefore, label: 'current driver');
    _expectTreeUnchanged(outside, outsideBefore, label: 'symlink target');
  });

  test('a nested Contents symlink to a foreign identifier keeps every bundle intact', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);
    final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
    final firstBefore = _tree(first);
    final outside = _writeBundle(
      root,
      'outside-foreign',
      'test.fixture.foreign',
    );
    final outsideBefore = _tree(outside);
    final second = Directory('${hal.path}/$_legacySecondName')..createSync();
    Link('${second.path}/Contents').createSync('${outside.path}/Contents');

    final result = await _runPreinstall(root, hal);

    expect(result.exitCode, 1, reason: _output(result));
    expect(_lines(result.stdout), isEmpty);
    expect(
      _lines(result.stderr).any(
        (line) => line.contains(
          'preinstall: ${second.path} has CFBundleIdentifier='
          'test.fixture.foreign, expected $_legacySecondId; '
          'refusing to delete a foreign bundle',
        ),
      ),
      isTrue,
      reason: _output(result),
    );
    expect(
      _entries(hal),
      equals(_sorted(<String>[_legacyFirstName, _legacySecondName])),
    );
    _expectTreeUnchanged(first, firstBefore, label: 'first legacy bundle');
    expect(
      FileSystemEntity.typeSync('${second.path}/Contents', followLinks: false),
      FileSystemEntityType.link,
    );
    expect(
      Link('${second.path}/Contents').targetSync(),
      '${outside.path}/Contents',
    );
    _expectTreeUnchanged(outside, outsideBefore, label: 'symlink target');
  });

  test('a nested Info.plist symlink on the current driver with a foreign identifier is refused', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);
    final outside = _writeBundle(
      root,
      'outside-foreign-target',
      'test.fixture.foreign',
    );
    final outsideBefore = _tree(outside);
    final target = Directory('${hal.path}/$_targetName')..createSync();
    final contents = Directory('${target.path}/Contents')..createSync();
    Link('${contents.path}/Info.plist')
        .createSync('${outside.path}/Contents/Info.plist');
    final targetBefore = _tree(target);

    final result = await _runPreinstall(root, hal);

    expect(result.exitCode, 1, reason: _output(result));
    expect(_lines(result.stdout), isEmpty);
    expect(
      _lines(result.stderr).any(
        (line) => line.contains(
          'preinstall: ${target.path} has CFBundleIdentifier='
          'test.fixture.foreign, expected $_targetId; '
          'refusing to replace a foreign bundle',
        ),
      ),
      isTrue,
      reason: _output(result),
    );
    expect(_entries(hal), equals(<String>[_targetName]));
    _expectTreeUnchanged(target, targetBefore, label: 'current driver');
    _expectTreeUnchanged(outside, outsideBefore, label: 'symlink target');
  });
}

Directory _repoRoot() {
  var dir = Directory.current.absolute;
  while (true) {
    if (File('${dir.path}/packaging/driver-scripts/preinstall').existsSync() &&
        File('${dir.path}/packaging/build-driver.sh').existsSync()) {
      return dir;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) {
      fail('cannot locate repository root from ${Directory.current.path}');
    }
    dir = parent;
  }
}

Directory _newRoot() {
  final created = Directory.systemTemp.createTempSync(
    'driver_preinstall_nested_',
  );
  final path = created.path.endsWith('/') && created.path.length > 1
      ? created.path.substring(0, created.path.length - 1)
      : created.path;
  expect(
    path.startsWith(Directory.systemTemp.path),
    isTrue,
    reason: 'the fixture root must live under the system temp directory',
  );
  final root = Directory(path);
  addTearDown(() {
    if (!root.existsSync()) {
      return;
    }
    Process.runSync('/usr/bin/chflags', <String>['-R', 'nouchg', root.path]);
    Process.runSync('/bin/chmod', <String>['-R', 'u+rwx', root.path]);
    if (root.existsSync()) {
      root.deleteSync(recursive: true);
    }
  });
  return root;
}

Directory _halDirectory(Directory root) {
  return Directory('${root.path}/hal')..createSync();
}

String _plist(String identifier) {
  return '<?xml version="1.0" encoding="UTF-8"?>\n'
      '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
      '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
      '<plist version="1.0">\n'
      '<dict>\n'
      '  <key>CFBundleIdentifier</key>\n'
      '  <string>$identifier</string>\n'
      '</dict>\n'
      '</plist>\n';
}

void _writeBinary(Directory contents) {
  final macos = Directory('${contents.path}/MacOS')..createSync();
  File('${macos.path}/D3200Mic').writeAsBytesSync(
    utf8.encode('binary-${contents.parent.path.split('/').last}\n'),
  );
}

Directory _writeBundle(Directory parent, String name, String identifier) {
  final bundle = Directory('${parent.path}/$name')..createSync(recursive: true);
  final contents = Directory('${bundle.path}/Contents')..createSync();
  File('${contents.path}/Info.plist').writeAsStringSync(_plist(identifier));
  _writeBinary(contents);
  File('${contents.path}/Resources.txt').writeAsStringSync('resources-$name\n');
  return bundle;
}

Future<ProcessResult> _runPreinstall(
  Directory fixtureRoot,
  Directory hal,
) async {
  expect(
    hal.path.startsWith('${fixtureRoot.path}/'),
    isTrue,
    reason: 'HAL_DIR must be the temporary fixture, never a system directory',
  );
  expect(
    hal.path.contains('/Library/Audio/Plug-Ins/HAL'),
    isFalse,
    reason: 'HAL_DIR must never name the system audio driver directory',
  );
  final result = await Process.run(
    '/bin/bash',
    <String>[_preinstallPath],
    environment: <String, String>{
      'HAL_DIR': hal.path,
      'PREINSTALL_ARCH': 'arm64',
      'PREINSTALL_MACOS_VERSION': '14.0',
      'PATH': '/usr/bin:/bin',
    },
    includeParentEnvironment: false,
    workingDirectory: fixtureRoot.path,
  );
  for (final line in _lines(result.stdout)) {
    expect(
      line.startsWith('preinstall: '),
      isTrue,
      reason: 'stdout line must start with "preinstall: ": $line',
    );
  }
  for (final line in _lines(result.stderr)) {
    expect(
      line.startsWith('preinstall: '),
      isTrue,
      reason: 'stderr line must start with "preinstall: ": $line',
    );
  }
  return result;
}

String _output(ProcessResult result) =>
    'exit=${result.exitCode}\nstdout:\n${result.stdout}\nstderr:\n${result.stderr}';

List<String> _lines(Object? output) =>
    (output as String).split('\n').where((line) => line.isNotEmpty).toList();

Map<String, List<int>> _tree(Directory directory) {
  final entries = <String, List<int>>{};
  if (!directory.existsSync()) {
    return entries;
  }
  final prefix = '${directory.path}/';
  for (final entity in directory.listSync(
    recursive: true,
    followLinks: false,
  )) {
    final relative = entity.path.startsWith(prefix)
        ? entity.path.substring(prefix.length)
        : entity.path;
    if (entity is File) {
      entries[relative] = entity.readAsBytesSync();
    } else if (entity is Directory) {
      entries['$relative/'] = const <int>[];
    } else if (entity is Link) {
      entries[relative] = utf8.encode('link:${entity.targetSync()}');
    }
  }
  return entries;
}

void _expectTreeUnchanged(
  Directory directory,
  Map<String, List<int>> before, {
  required String label,
}) {
  expect(directory.existsSync(), isTrue, reason: '$label must still exist');
  expect(
    _tree(directory),
    equals(before),
    reason: '$label must be byte-for-byte unchanged',
  );
}

List<String> _entries(Directory directory) {
  return directory
      .listSync(followLinks: false)
      .map((entity) => entity.path.substring(entity.path.lastIndexOf('/') + 1))
      .toList()
    ..sort();
}

List<String> _sorted(Iterable<String> names) => names.toList()..sort();
