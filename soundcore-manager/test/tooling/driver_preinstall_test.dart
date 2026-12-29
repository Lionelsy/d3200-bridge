// Regression tests for packaging/driver-scripts/preinstall.
//
// The driver preinstall must validate the current target bundle and both
// historical legacy bundle paths completely before it changes anything, then
// remove the legacy bundles with a revertible two-phase move (stage first,
// delete only after every move succeeded, roll back on any failure). Every
// test runs the real script through /bin/bash against a temporary HAL_DIR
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
const String _stagingSuffix = '.d3200bridge-removing';
const String _defaultHalLine =
    'HAL_DIR="\${HAL_DIR:-/Library/Audio/Plug-Ins/HAL}"';

late String _preinstallPath;

void main() {
  setUpAll(() {
    final root = _repoRoot();
    _preinstallPath = '${root.path}/packaging/driver-scripts/preinstall';
  });

  test('all driver paths absent leaves the HAL directory empty and exits successfully', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);

    final result = await _runPreinstall(halDir: hal.path);

    expect(result.exitCode, 0, reason: _output(result));
    _expectNoUpgradeOrRemovalOutput(result);
    expect(_lines(result.stderr), isEmpty);
    expect(_entries(hal), isEmpty);
  });

  test('a legal upgrade keeps the current bundle byte-identical and removes both legacy bundles', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);
    final target = _writeBundle(hal, _targetName, _targetId);
    final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
    final second = _writeBundle(hal, _legacySecondName, _legacySecondId);
    final targetBefore = _tree(target);

    final result = await _runPreinstall(halDir: hal.path);

    expect(result.exitCode, 0, reason: _output(result));
    final stdout = _lines(result.stdout);
    expect(
      stdout,
      contains('preinstall: upgrading ${target.path} ($_targetId)'),
    );
    expect(stdout, contains('preinstall: removed legacy ${first.path}'));
    expect(stdout, contains('preinstall: removed legacy ${second.path}'));
    expect(_lines(result.stderr), isEmpty);
    _expectTreeUnchanged(target, targetBefore, label: 'target bundle');
    expect(_entries(hal), equals(<String>[_targetName]));
    expect(
      _entries(root),
      equals(<String>['hal']),
      reason: 'nothing may be written outside the HAL directory',
    );
  });

  test(
    'a legal cleanup removes both legacy bundles without reporting an upgrade',
    () async {
      final root = _newRoot();
      final hal = _halDirectory(root);
      final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
      final second = _writeBundle(hal, _legacySecondName, _legacySecondId);

      final result = await _runPreinstall(halDir: hal.path);

      expect(result.exitCode, 0, reason: _output(result));
      final stdout = _lines(result.stdout);
      expect(stdout, contains('preinstall: removed legacy ${first.path}'));
      expect(stdout, contains('preinstall: removed legacy ${second.path}'));
      expect(
        stdout.any((line) => line.contains('upgrading')),
        isFalse,
        reason: 'a legacy-only cleanup must not print an upgrading line',
      );
      expect(_lines(result.stderr), isEmpty);
      expect(_entries(hal), isEmpty);
    },
  );

  test('a foreign identifier on the second legacy bundle keeps the target and the first legacy bundle intact', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);
    final target = _writeBundle(hal, _targetName, _targetId);
    final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
    final second = _writeBundle(
      hal,
      _legacySecondName,
      'test.fixture.unrelated',
    );
    final targetBefore = _tree(target);
    final firstBefore = _tree(first);
    final secondBefore = _tree(second);

    final result = await _runPreinstall(halDir: hal.path);

    expect(result.exitCode, 1, reason: _output(result));
    _expectNoUpgradeOrRemovalOutput(result);
    _expectTreeUnchanged(target, targetBefore, label: 'target bundle');
    _expectTreeUnchanged(first, firstBefore, label: 'first legacy bundle');
    _expectTreeUnchanged(second, secondBefore, label: 'second legacy bundle');
    expect(
      _entries(hal),
      equals(
        _sorted(<String>[_targetName, _legacyFirstName, _legacySecondName]),
      ),
    );
  });

  test('a foreign identifier on the target bundle is refused and keeps every bundle intact', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);
    final target = _writeBundle(hal, _targetName, 'test.fixture.foreign');
    final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
    final second = _writeBundle(hal, _legacySecondName, _legacySecondId);
    final targetBefore = _tree(target);
    final firstBefore = _tree(first);
    final secondBefore = _tree(second);

    final result = await _runPreinstall(halDir: hal.path);

    expect(result.exitCode, 1, reason: _output(result));
    _expectNoUpgradeOrRemovalOutput(result);
    _expectTreeUnchanged(target, targetBefore, label: 'target bundle');
    _expectTreeUnchanged(first, firstBefore, label: 'first legacy bundle');
    _expectTreeUnchanged(second, secondBefore, label: 'second legacy bundle');
    expect(
      _entries(hal),
      equals(
        _sorted(<String>[_targetName, _legacyFirstName, _legacySecondName]),
      ),
    );
  });

  test('a symlink at the target bundle path is refused and leaves the symlink target untouched', () async {
    final root = _newRoot();
    final outside = _writeBundle(root, 'outside-target', _targetId);
    final outsideBefore = _tree(outside);
    final hal = _halDirectory(root);
    final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
    final firstBefore = _tree(first);
    final linkPath = '${hal.path}/$_targetName';
    Link(linkPath).createSync(outside.path);

    final result = await _runPreinstall(halDir: hal.path);

    expect(result.exitCode, 1, reason: _output(result));
    _expectNoUpgradeOrRemovalOutput(result);
    _expectSymlink(linkPath, outside.path);
    _expectTreeUnchanged(outside, outsideBefore, label: 'symlink target');
    _expectTreeUnchanged(first, firstBefore, label: 'first legacy bundle');
    expect(
      _entries(hal),
      equals(_sorted(<String>[_targetName, _legacyFirstName])),
    );

    final danglingRoot = _newRoot();
    final danglingHal = _halDirectory(danglingRoot);
    final danglingFirst = _writeBundle(
      danglingHal,
      _legacyFirstName,
      _legacyFirstId,
    );
    final danglingFirstBefore = _tree(danglingFirst);
    final danglingTarget = '${danglingRoot.path}/missing-target';
    final danglingLink = '${danglingHal.path}/$_targetName';
    Link(danglingLink).createSync(danglingTarget);

    final danglingResult = await _runPreinstall(halDir: danglingHal.path);

    expect(danglingResult.exitCode, 1, reason: _output(danglingResult));
    _expectNoUpgradeOrRemovalOutput(danglingResult);
    _expectSymlink(danglingLink, danglingTarget);
    expect(
      FileSystemEntity.typeSync(danglingTarget, followLinks: false),
      FileSystemEntityType.notFound,
    );
    _expectTreeUnchanged(
      danglingFirst,
      danglingFirstBefore,
      label: 'first legacy bundle with dangling target symlink',
    );
    expect(
      _entries(danglingHal),
      equals(_sorted(<String>[_targetName, _legacyFirstName])),
    );
  });

  test('an unreadable Info.plist on the second legacy bundle is refused before the first bundle is removed', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);
    final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
    final second = _writeBundle(hal, _legacySecondName, _legacySecondId);
    final firstBefore = _tree(first);
    final secondBefore = _tree(second);
    final infoPlist = File('${second.path}/Contents/Info.plist');
    expect(
      Process.runSync('/bin/chmod', <String>['000', infoPlist.path]).exitCode,
      0,
      reason: 'cannot make the Info.plist unreadable',
    );
    addTearDown(() {
      if (infoPlist.existsSync()) {
        Process.runSync('/bin/chmod', <String>['644', infoPlist.path]);
      }
    });

    final result = await _runPreinstall(halDir: hal.path);

    expect(result.exitCode, 1, reason: _output(result));
    final stderr = _lines(result.stderr);
    expect(
      stderr.any((line) => line.contains('cannot read CFBundleIdentifier')),
      isTrue,
      reason:
          'unreadable plist must report the identifier error: '
          '${_output(result)}',
    );
    _expectNoUpgradeOrRemovalOutput(result);
    Process.runSync('/bin/chmod', <String>['644', infoPlist.path]);
    _expectTreeUnchanged(first, firstBefore, label: 'first legacy bundle');
    _expectTreeUnchanged(second, secondBefore, label: 'second legacy bundle');
    expect(
      _entries(hal),
      equals(_sorted(<String>[_legacyFirstName, _legacySecondName])),
    );
  });

  test('a symlink at a legacy bundle path is refused and leaves its target untouched', () async {
    final root = _newRoot();
    final outside = _writeBundle(root, 'outside-bundle', _legacySecondId);
    final outsideBefore = _tree(outside);
    final hal = _halDirectory(root);
    final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
    final firstBefore = _tree(first);
    final linkPath = '${hal.path}/$_legacySecondName';
    Link(linkPath).createSync(outside.path);

    final result = await _runPreinstall(halDir: hal.path);

    expect(result.exitCode, 1, reason: _output(result));
    _expectNoUpgradeOrRemovalOutput(result);
    expect(
      _output(result).contains(outside.path),
      isFalse,
      reason: 'no script-owned line may name a path outside the HAL directory',
    );
    _expectSymlink(linkPath, outside.path);
    _expectTreeUnchanged(outside, outsideBefore, label: 'symlink target');
    _expectTreeUnchanged(first, firstBefore, label: 'first legacy bundle');
    expect(
      _entries(hal),
      equals(_sorted(<String>[_legacyFirstName, _legacySecondName])),
    );

    final danglingRoot = _newRoot();
    final danglingHal = _halDirectory(danglingRoot);
    final danglingFirst = _writeBundle(
      danglingHal,
      _legacyFirstName,
      _legacyFirstId,
    );
    final danglingFirstBefore = _tree(danglingFirst);
    final danglingTarget = '${danglingRoot.path}/missing-bundle';
    final danglingLink = '${danglingHal.path}/$_legacySecondName';
    Link(danglingLink).createSync(danglingTarget);

    final danglingResult = await _runPreinstall(halDir: danglingHal.path);

    expect(danglingResult.exitCode, 1, reason: _output(danglingResult));
    _expectNoUpgradeOrRemovalOutput(danglingResult);
    _expectSymlink(danglingLink, danglingTarget);
    expect(
      FileSystemEntity.typeSync(danglingTarget, followLinks: false),
      FileSystemEntityType.notFound,
    );
    _expectTreeUnchanged(
      danglingFirst,
      danglingFirstBefore,
      label: 'first legacy bundle with dangling symlink',
    );
    expect(
      _entries(danglingHal),
      equals(_sorted(<String>[_legacyFirstName, _legacySecondName])),
    );
  });

  test('a non-directory entry at a legacy bundle path is refused before any bundle is removed', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);
    final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
    final firstBefore = _tree(first);
    final variant = File('${hal.path}/$_legacySecondName')
      ..writeAsStringSync('not a bundle directory\n');

    final result = await _runPreinstall(halDir: hal.path);

    expect(result.exitCode, 1, reason: _output(result));
    _expectNoUpgradeOrRemovalOutput(result);
    _expectTreeUnchanged(first, firstBefore, label: 'first legacy bundle');
    expect(variant.existsSync(), isTrue);
    expect(variant.readAsStringSync(), 'not a bundle directory\n');
    expect(
      _entries(hal),
      equals(_sorted(<String>[_legacyFirstName, _legacySecondName])),
    );
  });

  test('a legacy bundle without an Info.plist is refused before any bundle is removed', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);
    final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
    final firstBefore = _tree(first);
    final second = Directory('${hal.path}/$_legacySecondName')..createSync();
    Directory('${second.path}/Contents').createSync();
    File('${second.path}/Contents/Marker.txt').writeAsStringSync('payload\n');
    final secondBefore = _tree(second);

    final result = await _runPreinstall(halDir: hal.path);

    expect(result.exitCode, 1, reason: _output(result));
    _expectNoUpgradeOrRemovalOutput(result);
    _expectTreeUnchanged(first, firstBefore, label: 'first legacy bundle');
    _expectTreeUnchanged(second, secondBefore, label: 'second legacy bundle');
    expect(
      _entries(hal),
      equals(_sorted(<String>[_legacyFirstName, _legacySecondName])),
    );
  });

  test('a directory named Info.plist in a legacy bundle is refused before any bundle is removed', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);
    final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
    final firstBefore = _tree(first);
    final second = Directory('${hal.path}/$_legacySecondName')..createSync();
    Directory('${second.path}/Contents/Info.plist').createSync(recursive: true);
    final secondBefore = _tree(second);

    final result = await _runPreinstall(halDir: hal.path);

    expect(result.exitCode, 1, reason: _output(result));
    _expectNoUpgradeOrRemovalOutput(result);
    _expectTreeUnchanged(first, firstBefore, label: 'first legacy bundle');
    _expectTreeUnchanged(second, secondBefore, label: 'second legacy bundle');
    expect(
      _entries(hal),
      equals(_sorted(<String>[_legacyFirstName, _legacySecondName])),
    );
  });

  test('a corrupt Info.plist in a legacy bundle is refused before any bundle is removed', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);
    final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
    final firstBefore = _tree(first);
    final second = Directory('${hal.path}/$_legacySecondName')..createSync();
    Directory('${second.path}/Contents').createSync();
    File('${second.path}/Contents/Info.plist')
        .writeAsStringSync('this is not a property list\n');
    final secondBefore = _tree(second);

    final result = await _runPreinstall(halDir: hal.path);

    expect(result.exitCode, 1, reason: _output(result));
    _expectNoUpgradeOrRemovalOutput(result);
    _expectTreeUnchanged(first, firstBefore, label: 'first legacy bundle');
    _expectTreeUnchanged(second, secondBefore, label: 'second legacy bundle');
    expect(
      _entries(hal),
      equals(_sorted(<String>[_legacyFirstName, _legacySecondName])),
    );
  });

  test('an integer CFBundleIdentifier in a legacy bundle is refused before any bundle is removed', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);
    final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
    final firstBefore = _tree(first);
    final second = Directory('${hal.path}/$_legacySecondName')..createSync();
    Directory('${second.path}/Contents').createSync();
    File('${second.path}/Contents/Info.plist')
        .writeAsStringSync(_plist(integerIdentifier: 5));
    final secondBefore = _tree(second);

    final result = await _runPreinstall(halDir: hal.path);

    expect(result.exitCode, 1, reason: _output(result));
    _expectNoUpgradeOrRemovalOutput(result);
    _expectTreeUnchanged(first, firstBefore, label: 'first legacy bundle');
    _expectTreeUnchanged(second, secondBefore, label: 'second legacy bundle');
    expect(
      _entries(hal),
      equals(_sorted(<String>[_legacyFirstName, _legacySecondName])),
    );
  });

  test('bundle display name and CFBundleName never decide whether a bundle is removed', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);
    final first = _writeBundle(
      hal,
      _legacyFirstName,
      _legacyFirstId,
      extraPlistStrings: const <String, String>{
        'CFBundleName': 'Unrelated Display Name',
        'CFBundleDisplayName': 'Some Other Driver',
      },
    );
    final second = _writeBundle(
      hal,
      _legacySecondName,
      _legacySecondId,
      extraPlistStrings: const <String, String>{
        'CFBundleName': 'D3200 Mic',
        'CFBundleDisplayName': 'D3200 Bridge',
      },
    );

    final removed = await _runPreinstall(halDir: hal.path);

    expect(removed.exitCode, 0, reason: _output(removed));
    expect(
      _lines(removed.stdout),
      contains('preinstall: removed legacy ${first.path}'),
    );
    expect(
      _lines(removed.stdout),
      contains('preinstall: removed legacy ${second.path}'),
    );
    expect(_entries(hal), isEmpty);

    final refusedRoot = _newRoot();
    final refusedHal = _halDirectory(refusedRoot);
    final keep = _writeBundle(refusedHal, _legacyFirstName, _legacyFirstId);
    final keepBefore = _tree(keep);
    final foreign = _writeBundle(
      refusedHal,
      _legacySecondName,
      'test.fixture.foreign',
      extraPlistStrings: const <String, String>{
        'CFBundleName': 'soundcore Work',
        'CFBundleDisplayName': 'soundcore Work',
      },
    );
    final foreignBefore = _tree(foreign);

    final refused = await _runPreinstall(halDir: refusedHal.path);

    expect(refused.exitCode, 1, reason: _output(refused));
    _expectNoUpgradeOrRemovalOutput(refused);
    _expectTreeUnchanged(keep, keepBefore, label: 'first legacy bundle');
    _expectTreeUnchanged(
      foreign,
      foreignBefore,
      label: 'foreign legacy bundle',
    );
    expect(
      _entries(refusedHal),
      equals(_sorted(<String>[_legacyFirstName, _legacySecondName])),
    );
  });

  test('an unrelated driver bundle is left untouched while legacy bundles are removed', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);
    final unrelated = _writeBundle(
      hal,
      'BlackHole2ch.driver',
      'test.fixture.blackhole2ch',
    );
    final unrelatedBefore = _tree(unrelated);
    final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
    final second = _writeBundle(hal, _legacySecondName, _legacySecondId);

    final result = await _runPreinstall(halDir: hal.path);

    expect(result.exitCode, 0, reason: _output(result));
    expect(
      _lines(result.stdout),
      contains('preinstall: removed legacy ${first.path}'),
    );
    expect(
      _lines(result.stdout),
      contains('preinstall: removed legacy ${second.path}'),
    );
    expect(_lines(result.stderr), isEmpty);
    _expectTreeUnchanged(unrelated, unrelatedBefore, label: 'unrelated bundle');
    expect(_entries(hal), equals(<String>['BlackHole2ch.driver']));
  });

  test('a leftover staging entry for a present legacy bundle refuses the install before any change', () async {
    for (final stagedBundle in <String>[_legacyFirstName, _legacySecondName]) {
      for (final kind in <String>['directory', 'file', 'dangling symlink']) {
        final root = _newRoot();
        final hal = _halDirectory(root);
        final target = _writeBundle(hal, _targetName, _targetId);
        final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
        final second = _writeBundle(hal, _legacySecondName, _legacySecondId);
        final targetBefore = _tree(target);
        final firstBefore = _tree(first);
        final secondBefore = _tree(second);
        final bundlePath = '${hal.path}/$stagedBundle';
        final staging = _stagingPathFor(hal, stagedBundle);
        late String sentinelPath;
        String? linkTarget;
        if (kind == 'directory') {
          Directory(staging).createSync();
          sentinelPath = '$staging/sentinel.txt';
          File(sentinelPath).writeAsStringSync('stale staging\n');
        } else if (kind == 'file') {
          sentinelPath = staging;
          File(staging).writeAsStringSync('stale staging file\n');
        } else {
          linkTarget = '${root.path}/missing-staging-target';
          Link(staging).createSync(linkTarget);
        }

        final result = await _runPreinstall(halDir: hal.path);

        expect(
          result.exitCode,
          1,
          reason:
              'leftover $kind staging entry for $stagedBundle: '
              '${_output(result)}',
        );
        final stderr = _lines(result.stderr);
        expect(
          stderr.any(
            (line) => line.contains(
              'preinstall: leftover staging path $staging exists for '
              '$bundlePath; refusing to change anything',
            ),
          ),
          isTrue,
          reason:
              'leftover $kind staging entry for $stagedBundle must be '
              'reported: ${_output(result)}',
        );
        _expectNoUpgradeOrRemovalOutput(result);
        _expectTreeUnchanged(target, targetBefore, label: 'target bundle');
        _expectTreeUnchanged(first, firstBefore, label: 'first legacy bundle');
        _expectTreeUnchanged(
          second,
          secondBefore,
          label: 'second legacy bundle',
        );
        expect(
          _entries(hal),
          equals(
            _sorted(<String>[
              _targetName,
              _legacyFirstName,
              _legacySecondName,
              '$stagedBundle$_stagingSuffix',
            ]),
          ),
        );
        if (kind == 'directory') {
          expect(
            FileSystemEntity.typeSync(staging, followLinks: false),
            FileSystemEntityType.directory,
          );
          expect(File(sentinelPath).readAsStringSync(), 'stale staging\n');
        } else if (kind == 'file') {
          expect(
            FileSystemEntity.typeSync(staging, followLinks: false),
            FileSystemEntityType.file,
          );
          expect(File(staging).readAsStringSync(), 'stale staging file\n');
        } else {
          _expectSymlink(staging, linkTarget!);
          expect(
            FileSystemEntity.typeSync(linkTarget, followLinks: false),
            FileSystemEntityType.notFound,
          );
        }
      }
    }
  });

  test('a leftover staging entry for an absent legacy bundle is left untouched and cleanup proceeds', () async {
    for (final absentBundle in <String>[_legacyFirstName, _legacySecondName]) {
      final presentBundle = absentBundle == _legacyFirstName
          ? _legacySecondName
          : _legacyFirstName;
      final presentId = absentBundle == _legacyFirstName
          ? _legacySecondId
          : _legacyFirstId;
      final root = _newRoot();
      final hal = _halDirectory(root);
      final staging = _stagingPathFor(hal, absentBundle);
      Directory(staging).createSync();
      File('$staging/sentinel.txt').writeAsStringSync('stale staging\n');
      final present = _writeBundle(hal, presentBundle, presentId);

      final result = await _runPreinstall(halDir: hal.path);

      expect(result.exitCode, 0, reason: _output(result));
      expect(
        _lines(result.stdout),
        contains('preinstall: removed legacy ${present.path}'),
      );
      expect(
        _lines(result.stdout).any((line) => line.contains('upgrading')),
        isFalse,
      );
      expect(_lines(result.stderr), isEmpty);
      expect(_entries(hal), equals(<String>['$absentBundle$_stagingSuffix']));
      expect(
        File('$staging/sentinel.txt').readAsStringSync(),
        'stale staging\n',
      );
    }
  });

  test('a failing move of the second legacy bundle restores the staged first bundle and removes nothing', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);
    final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
    final second = _writeBundle(hal, _legacySecondName, _legacySecondId);
    final firstBefore = _tree(first);
    final secondBefore = _tree(second);
    final chflags = Process.runSync('/usr/bin/chflags', <String>[
      'uchg',
      second.path,
    ]);
    expect(
      chflags.exitCode,
      0,
      reason: 'chflags uchg failed: ${chflags.stderr}',
    );

    final result = await _runPreinstall(halDir: hal.path);

    expect(result.exitCode, 1, reason: _output(result));
    final stderr = _lines(result.stderr);
    expect(
      stderr.any(
        (line) => line.contains(
          'preinstall: failed to stage ${second.path} for removal; '
          'restored already staged bundles',
        ),
      ),
      isTrue,
      reason: 'a failed move must report the rollback: ${_output(result)}',
    );
    _expectNoUpgradeOrRemovalOutput(result);
    _expectTreeUnchanged(first, firstBefore, label: 'first legacy bundle');
    _expectTreeUnchanged(second, secondBefore, label: 'second legacy bundle');
    expect(
      _entries(hal),
      equals(_sorted(<String>[_legacyFirstName, _legacySecondName])),
    );
    expect(
      FileSystemEntity.typeSync(
        _stagingPathFor(hal, _legacyFirstName),
        followLinks: false,
      ),
      FileSystemEntityType.notFound,
      reason: 'the staged first bundle must be moved back',
    );
  });

  test('an immutable file inside a staged legacy bundle rolls both staged bundles back before deletion', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);
    final target = _writeBundle(hal, _targetName, _targetId);
    final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
    final second = _writeBundle(hal, _legacySecondName, _legacySecondId);
    final immutableChild = File('${first.path}/Contents/MacOS/D3200Mic');
    final chflags = Process.runSync('/usr/bin/chflags', <String>[
      'uchg',
      immutableChild.path,
    ]);
    expect(
      chflags.exitCode,
      0,
      reason: 'chflags uchg failed: ${chflags.stderr}',
    );
    final targetBefore = _tree(target);
    final firstBefore = _tree(first);
    final secondBefore = _tree(second);

    final result = await _runPreinstall(halDir: hal.path);

    expect(result.exitCode, 1, reason: _output(result));
    final stderr = _lines(result.stderr);
    expect(
      stderr.any(
        (line) => line.contains(
          'preinstall: cannot remove staged legacy bundle '
          '${_stagingPathFor(hal, _legacyFirstName)}; '
          'restored already staged bundles',
        ),
      ),
      isTrue,
      reason:
          'the immutable child must stop deletion with a rollback: '
          '${_output(result)}',
    );
    expect(
      _lines(result.stdout).any((line) => line.contains('removed legacy')),
      isFalse,
      reason: 'no bundle may be reported as removed',
    );
    _expectTreeUnchanged(target, targetBefore, label: 'target bundle');
    _expectTreeUnchanged(first, firstBefore, label: 'first legacy bundle');
    _expectTreeUnchanged(second, secondBefore, label: 'second legacy bundle');
    expect(
      _entries(hal),
      equals(
        _sorted(<String>[_targetName, _legacyFirstName, _legacySecondName]),
      ),
    );
  });

  test('a non-owner-writable directory inside a staged legacy bundle rolls both staged bundles back before deletion', () async {
    final root = _newRoot();
    final hal = _halDirectory(root);
    final target = _writeBundle(hal, _targetName, _targetId);
    final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
    final second = _writeBundle(hal, _legacySecondName, _legacySecondId);
    final lockedDirectory = Directory('${first.path}/Contents/MacOS');
    expect(
      Process.runSync('/bin/chmod', <String>[
        '555',
        lockedDirectory.path,
      ]).exitCode,
      0,
      reason: 'cannot make the bundle subdirectory read-only',
    );
    final targetBefore = _tree(target);
    final firstBefore = _tree(first);
    final secondBefore = _tree(second);

    final result = await _runPreinstall(halDir: hal.path);

    expect(result.exitCode, 1, reason: _output(result));
    final stderr = _lines(result.stderr);
    expect(
      stderr.any(
        (line) => line.contains(
          'preinstall: cannot remove staged legacy bundle '
          '${_stagingPathFor(hal, _legacyFirstName)}; '
          'restored already staged bundles',
        ),
      ),
      isTrue,
      reason:
          'the read-only directory must stop deletion with a rollback: '
          '${_output(result)}',
    );
    expect(
      _lines(result.stdout).any((line) => line.contains('removed legacy')),
      isFalse,
      reason: 'no bundle may be reported as removed',
    );
    _expectTreeUnchanged(target, targetBefore, label: 'target bundle');
    _expectTreeUnchanged(first, firstBefore, label: 'first legacy bundle');
    _expectTreeUnchanged(second, secondBefore, label: 'second legacy bundle');
    expect(
      _entries(hal),
      equals(
        _sorted(<String>[_targetName, _legacyFirstName, _legacySecondName]),
      ),
    );
  });

  test(
    'a missing HAL directory exits successfully without creating anything',
    () async {
      final root = _newRoot();
      final halPath = '${root.path}/missing-hal';

      final result = await _runPreinstall(halDir: halPath);

      expect(result.exitCode, 0, reason: _output(result));
      expect(
        _lines(result.stdout),
        equals(<String>[
          'preinstall: $halPath does not exist; nothing to clean.',
        ]),
      );
      expect(_lines(result.stderr), isEmpty);
      expect(Directory(halPath).existsSync(), isFalse);
      expect(_entries(root), isEmpty);
    },
  );

  test(
    'a relative or symlinked HAL directory is refused without changes',
    () async {
      final root = _newRoot();
      final work = Directory('${root.path}/work')..createSync();

      final relative = await _runPreinstall(
        halDir: 'relative-hal',
        workingDirectory: work.path,
      );

      expect(relative.exitCode, 1, reason: _output(relative));
      _expectNoUpgradeOrRemovalOutput(relative);
      expect(Directory('${work.path}/relative-hal').existsSync(), isFalse);
      expect(_entries(work), isEmpty);

      final realHal = Directory('${root.path}/real-hal')..createSync();
      final first = _writeBundle(realHal, _legacyFirstName, _legacyFirstId);
      final firstBefore = _tree(first);
      final linkPath = '${root.path}/hal-link';
      Link(linkPath).createSync(realHal.path);

      final symlinked = await _runPreinstall(halDir: linkPath);

      expect(symlinked.exitCode, 1, reason: _output(symlinked));
      _expectNoUpgradeOrRemovalOutput(symlinked);
      _expectSymlink(linkPath, realHal.path);
      _expectTreeUnchanged(
        first,
        firstBefore,
        label: 'legacy bundle inside the real HAL directory',
      );
      expect(_entries(realHal), equals(<String>[_legacyFirstName]));
    },
  );

  test(
    'a read-only HAL directory fails without changing either legacy bundle',
    () async {
      final root = _newRoot();
      final hal = _halDirectory(root);
      final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
      final second = _writeBundle(hal, _legacySecondName, _legacySecondId);
      final firstBefore = _tree(first);
      final secondBefore = _tree(second);
      expect(
        Process.runSync('/bin/chmod', <String>['555', hal.path]).exitCode,
        0,
        reason: 'cannot make the HAL directory read-only',
      );

      final result = await _runPreinstall(halDir: hal.path);

      expect(result.exitCode, 1, reason: _output(result));
      expect(
        _lines(result.stderr),
        isNotEmpty,
        reason: 'a read-only HAL directory must report a failure',
      );
      _expectNoUpgradeOrRemovalOutput(result);
      _expectTreeUnchanged(first, firstBefore, label: 'first legacy bundle');
      _expectTreeUnchanged(second, secondBefore, label: 'second legacy bundle');
      expect(
        _entries(hal),
        equals(_sorted(<String>[_legacyFirstName, _legacySecondName])),
      );
    },
  );

  test(
    'an unreadable HAL directory fails with the not-readable error',
    () async {
      final root = _newRoot();
      final hal = _halDirectory(root);
      final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
      final firstBefore = _tree(first);
      expect(
        Process.runSync('/bin/chmod', <String>['000', hal.path]).exitCode,
        0,
        reason: 'cannot make the HAL directory unreadable',
      );

      final result = await _runPreinstall(halDir: hal.path);

      expect(result.exitCode, 1, reason: _output(result));
      expect(
        _lines(result.stderr),
        contains('preinstall: HAL directory is not readable: ${hal.path}'),
      );
      _expectNoUpgradeOrRemovalOutput(result);
      expect(
        FileSystemEntity.typeSync(hal.path, followLinks: false),
        FileSystemEntityType.directory,
      );
      Process.runSync('/bin/chmod', <String>['755', hal.path]);
      _expectTreeUnchanged(first, firstBefore, label: 'first legacy bundle');
      expect(_entries(hal), equals(<String>[_legacyFirstName]));
    },
  );

  test(
    'unsupported architecture or macOS version is refused before any change',
    () async {
      final root = _newRoot();
      final hal = _halDirectory(root);
      final first = _writeBundle(hal, _legacyFirstName, _legacyFirstId);
      final firstBefore = _tree(first);
      final cases = <Map<String, String>>[
        <String, String>{'arch': 'x86_64', 'version': '14.0'},
        <String, String>{'arch': 'arm64', 'version': '13.6'},
        <String, String>{'arch': 'arm64', 'version': 'garbage'},
      ];

      for (final options in cases) {
        final arch = options['arch']!;
        final version = options['version']!;
        final result = await _runPreinstall(
          halDir: hal.path,
          arch: arch,
          macosVersion: version,
        );

        expect(
          result.exitCode,
          1,
          reason: 'arch=$arch macOS=$version: ${_output(result)}',
        );
        expect(
          _lines(result.stderr),
          isNotEmpty,
          reason: 'arch=$arch macOS=$version must report a failure',
        );
        _expectNoUpgradeOrRemovalOutput(result);
        _expectTreeUnchanged(first, firstBefore, label: 'first legacy bundle');
        expect(_entries(hal), equals(<String>[_legacyFirstName]));
      }
    },
  );

  test(
    'every script-owned output line starts with the preinstall prefix',
    () async {
      final root = _newRoot();
      final hal = _halDirectory(root);
      _writeBundle(hal, _legacyFirstName, _legacyFirstId);
      final second = _writeBundle(hal, _legacySecondName, _legacySecondId);
      expect(
        Process.runSync('/usr/bin/chflags', <String>[
          'uchg',
          second.path,
        ]).exitCode,
        0,
        reason: 'cannot make the second legacy bundle immutable',
      );

      final result = await _runPreinstall(halDir: hal.path);

      expect(result.exitCode, 1, reason: _output(result));
      final rawToolDiagnostic = RegExp(r'^(/bin/)?(mv|rm): ');
      for (final line in _lines(result.stdout)) {
        expect(
          line.startsWith('preinstall: '),
          isTrue,
          reason: 'stdout line must start with "preinstall: ": $line',
        );
      }
      for (final line in _lines(result.stderr)) {
        expect(
          line.startsWith('preinstall: ') || rawToolDiagnostic.hasMatch(line),
          isTrue,
          reason:
              'stderr line must start with "preinstall: " unless it is a '
              'raw mv/rm diagnostic: $line',
        );
      }
      expect(
        _lines(result.stderr).any((line) => line.startsWith('preinstall: ')),
        isTrue,
        reason: 'the script must report its own failure',
      );
    },
  );

  test('the preinstall script keeps the exact HAL default line and fixed driver identities without sudo or globs', () {
    final script = File(_preinstallPath).readAsStringSync();
    final lines = script.split('\n');

    expect(
      lines,
      contains(_defaultHalLine),
      reason: 'the exact HAL_DIR default line must stay verbatim',
    );

    final code = lines
        .map((line) {
          if (line.trimLeft().startsWith('#')) {
            return '';
          }
          return line.replaceFirst(RegExp(r'\s+#.*$'), '');
        })
        .join('\n');

    expect(
      RegExp(r'(^|[\s;&|])sudo([\s;&|]|$)').hasMatch(code),
      isFalse,
      reason: 'the script must never invoke sudo',
    );
    expect(
      RegExp(r'^[ \t]*(\.|source)[ \t]', multiLine: true).hasMatch(code),
      isFalse,
      reason: 'the script must be self-contained and not source other files',
    );
    expect(
      code.contains(r'$0'),
      isFalse,
      reason: 'the script must not depend on \$0',
    );

    for (final literal in <String>[
      _targetName,
      _targetId,
      _legacyFirstName,
      _legacyFirstId,
      _legacySecondName,
      _legacySecondId,
    ]) {
      expect(
        script,
        contains(literal),
        reason: 'the script must name $literal',
      );
    }

    final driverTokens = RegExp(r'([A-Za-z0-9_.-]+)\.driver\b')
        .allMatches(code)
        .map((match) => match.group(1)!)
        .toSet();
    expect(
      driverTokens,
      equals(<String>{
        'D3200Mic',
        'io.github.lionelsy.d3200mic',
        'soundcoreWork',
        'com.soundcore.work',
        'AnkerMic',
        'com.anker.ankermic',
      }),
      reason: 'only the three fixed driver names and identifiers may appear',
    );

    for (final glob in <String>[
      '*.driver',
      '*.d3200bridge-removing',
      '.d3200bridge-removing*',
      'HAL_DIR/*',
    ]) {
      expect(
        code.contains(glob),
        isFalse,
        reason: 'the script must not contain the glob pattern $glob',
      );
    }
    expect(
      RegExp(r'\$\{?[A-Za-z_][A-Za-z0-9_]*\}?"?/\*').hasMatch(code),
      isFalse,
      reason: 'the script must not expand a directory glob',
    );
    expect(
      RegExp(r'^\s*for\b[^\n]*[*?]', multiLine: true).hasMatch(code),
      isFalse,
      reason: 'the script must not loop over directory entries',
    );
    expect(
      RegExp(r'\bfind\b[^\n]*(?:-i?name|-path|-regex)\b').hasMatch(code),
      isFalse,
      reason: 'the script must not match files by pattern',
    );
    expect(
      RegExp(
        r'\[[A-Za-z0-9_!^?.-]+\][A-Za-z0-9_.-]|'
        r'[A-Za-z0-9_.-]\[[A-Za-z0-9_!^?.-]+\]',
      ).hasMatch(code),
      isFalse,
      reason: 'the script must not contain a bracket file pattern',
    );
    expect(
      RegExp(r'[A-Za-z0-9_./-]\?').hasMatch(code),
      isFalse,
      reason: 'the script must not contain a question-mark file pattern',
    );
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
    'driver_preinstall_test_',
  );
  final path = created.path.endsWith('/') && created.path.length > 1
      ? created.path.substring(0, created.path.length - 1)
      : created.path;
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

String _plist({
  String? identifier,
  int? integerIdentifier,
  Map<String, String> extraStrings = const <String, String>{},
}) {
  final buffer = StringBuffer()
    ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
    ..writeln(
      '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
      '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
    )
    ..writeln('<plist version="1.0">')
    ..writeln('<dict>');
  if (identifier != null) {
    buffer
      ..writeln('  <key>CFBundleIdentifier</key>')
      ..writeln('  <string>$identifier</string>');
  }
  if (integerIdentifier != null) {
    buffer
      ..writeln('  <key>CFBundleIdentifier</key>')
      ..writeln('  <integer>$integerIdentifier</integer>');
  }
  for (final entry in extraStrings.entries) {
    buffer
      ..writeln('  <key>${entry.key}</key>')
      ..writeln('  <string>${entry.value}</string>');
  }
  buffer
    ..writeln('</dict>')
    ..writeln('</plist>');
  return buffer.toString();
}

Directory _writeBundle(
  Directory hal,
  String name,
  String identifier, {
  Map<String, String> extraPlistStrings = const <String, String>{},
}) {
  final bundle = Directory('${hal.path}/$name')..createSync(recursive: true);
  final contents = Directory('${bundle.path}/Contents')..createSync();
  File('${contents.path}/Info.plist').writeAsStringSync(
    _plist(identifier: identifier, extraStrings: extraPlistStrings),
  );
  final macos = Directory('${contents.path}/MacOS')..createSync();
  File('${macos.path}/D3200Mic')
      .writeAsBytesSync(utf8.encode('binary-$name\n'));
  File('${contents.path}/Resources.txt').writeAsStringSync('resources-$name\n');
  return bundle;
}

Future<ProcessResult> _runPreinstall({
  required String halDir,
  String arch = 'arm64',
  String macosVersion = '14.0',
  String? workingDirectory,
}) async {
  final result = await Process.run(
    '/bin/bash',
    <String>[_preinstallPath],
    environment: <String, String>{
      'HAL_DIR': halDir,
      'PREINSTALL_ARCH': arch,
      'PREINSTALL_MACOS_VERSION': macosVersion,
      'PATH': '/usr/bin:/bin',
    },
    includeParentEnvironment: false,
    workingDirectory: workingDirectory,
  );
  _expectOutputInvariants(result);
  return result;
}

String _output(ProcessResult result) =>
    'exit=${result.exitCode}\nstdout:\n${result.stdout}\nstderr:\n${result.stderr}';

List<String> _lines(Object? output) =>
    (output as String).split('\n').where((line) => line.isNotEmpty).toList();

void _expectOutputInvariants(ProcessResult result) {
  for (final line in _lines(result.stdout)) {
    expect(
      line.startsWith('preinstall: '),
      isTrue,
      reason: 'stdout line must start with "preinstall: ": $line',
    );
  }
  final rawToolDiagnostic = RegExp(r'^(/bin/)?(mv|rm): ');
  for (final line in _lines(result.stderr)) {
    expect(
      line.startsWith('preinstall: ') || rawToolDiagnostic.hasMatch(line),
      isTrue,
      reason:
          'stderr line must start with "preinstall: " unless it is a raw '
          'mv/rm diagnostic: $line',
    );
  }
}

void _expectNoUpgradeOrRemovalOutput(ProcessResult result) {
  final stdout = _lines(result.stdout);
  expect(
    stdout.any((line) => line.startsWith('preinstall: upgrading ')),
    isFalse,
    reason: 'stdout must not print the upgrading line: ${_output(result)}',
  );
  expect(
    stdout.any((line) => line.contains('removed legacy')),
    isFalse,
    reason: 'stdout must not print a removed legacy line: ${_output(result)}',
  );
}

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

String _stagingPathFor(Directory hal, String bundleName) =>
    '${hal.path}/$bundleName$_stagingSuffix';

void _expectSymlink(String path, String target) {
  expect(
    FileSystemEntity.typeSync(path, followLinks: false),
    FileSystemEntityType.link,
    reason: '$path must remain a symlink',
  );
  expect(Link(path).targetSync(), target);
}
