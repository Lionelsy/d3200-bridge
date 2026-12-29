// Supplemental negative controls for the focused driver-scripts mode of
// packaging/verify.sh: the verify summary tail, package metadata variants,
// mode matching beyond the executable bit, non-regular script entries, the
// conflicting-flags message, the help boundary, and the macOS-only preflight
// and static-mode source anchors.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

late String _repoRootPath;
late String _verifyPath;
Directory? _tempRoot;
var _caseCounter = 0;

Directory _repoRoot() {
  var dir = Directory.current.absolute;
  while (true) {
    if (File('${dir.path}/packaging/verify.sh').existsSync() &&
        File('${dir.path}/packaging/driver-scripts/preinstall').existsSync() &&
        File('${dir.path}/packaging/driver-scripts/postinstall').existsSync()) {
      return dir;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) {
      fail('cannot locate repository root from ${Directory.current.path}');
    }
    dir = parent;
  }
}

String _sourceMode(String path) {
  // Low nine permission bits of the repository source script.
  final mode = File(path).statSync().mode & 0x1ff;
  return mode.toRadixString(8).padLeft(3, '0');
}

void _chmod(String path, String mode) {
  final result = Process.runSync('/bin/chmod', <String>[mode, path]);
  if (result.exitCode != 0) {
    fail('chmod $mode $path failed: ${result.stderr}');
  }
}

Directory _buildComponent({String timeoutAttr = ' timeout="600"'}) {
  _caseCounter += 1;
  final root = Directory('${_tempRoot!.path}/component-$_caseCounter')
    ..createSync(recursive: true);
  final scripts = Directory('${root.path}/Scripts')..createSync();
  for (final name in <String>['preinstall', 'postinstall']) {
    final source = '$_repoRootPath/packaging/driver-scripts/$name';
    final dest = File('${scripts.path}/$name')
      ..writeAsBytesSync(File(source).readAsBytesSync());
    _chmod(dest.path, _sourceMode(source));
  }
  File('${root.path}/PackageInfo').writeAsStringSync('''<?xml version="1.0" encoding="utf-8"?>
<pkg-info overwrite-permissions="true" relocatable="false" identifier="io.github.lionelsy.d3200mic.driver" version="1.0.0" format-version="2">
    <scripts>
        <preinstall file="./preinstall"$timeoutAttr/>
        <postinstall file="./postinstall"$timeoutAttr/>
    </scripts>
</pkg-info>
''');
  return root;
}

Future<ProcessResult> _runVerify(List<String> args) {
  return Process.run('/bin/bash', <String>[
    _verifyPath,
    ...args,
  ], workingDirectory: _repoRootPath).timeout(const Duration(seconds: 60));
}

Future<ProcessResult> _focused(Directory component) {
  return _runVerify(<String>['--driver-scripts', component.path]);
}

String _combined(ProcessResult result) => '${result.stdout}\n${result.stderr}';

List<String> _lines(String text) =>
    text.split('\n').map((line) => line.trimRight()).toList();

String _functionBody(String source, String name) {
  final lines = source.split('\n');
  final header = RegExp(r'^\s*' + RegExp.escape(name) + r'\s*\(\)\s*\{');
  final start = lines.indexWhere(header.hasMatch);
  expect(start, greaterThanOrEqualTo(0), reason: 'missing function $name');
  final body = <String>[];
  for (var i = start; i < lines.length; i++) {
    final line = lines[i];
    if (i > start && line.trim() == '}') {
      return body.join('\n');
    }
    body.add(line);
  }
  fail('unterminated function $name');
}

void main() {
  setUpAll(() {
    final root = _repoRoot();
    _repoRootPath = root.path;
    _verifyPath = '${root.path}/packaging/verify.sh';
    _tempRoot = Directory.systemTemp.createTempSync('verify_edge_cases_');
  });

  tearDownAll(() {
    final root = _tempRoot;
    if (root != null && root.existsSync()) {
      root.deleteSync(recursive: true);
    }
  });

  test('focused mode prints the verify summary tail for an accepted component', () async {
    final result = await _focused(_buildComponent());
    final output = _combined(result);
    expect(result.exitCode, 0, reason: output);
    expect(result.stdout, contains('verify: 12 ok, 0 failed'), reason: output);
    expect(result.stdout, contains('RESULT: PASS'), reason: output);
    expect(
      _lines(output).where((line) => line.trimLeft().startsWith('FAIL')),
      isEmpty,
      reason: output,
    );
  });

  test('focused mode accepts script elements with another timeout or none', () async {
    for (final timeoutAttr in <String>[' timeout="999"', '']) {
      final result = await _focused(_buildComponent(timeoutAttr: timeoutAttr));
      final output = _combined(result);
      expect(
        result.exitCode,
        0,
        reason: 'timeout attribute "$timeoutAttr"\n$output',
      );
      expect(result.stdout, contains('verify: 12 ok, 0 failed'), reason: output);
    }
  });

  test('focused mode rejects an executable script whose mode differs from the source', () async {
    final component = _buildComponent();
    _chmod('${component.path}/Scripts/preinstall', '700');
    final result = await _focused(component);
    final output = _combined(result);
    final sourceMode = _sourceMode(
      '$_repoRootPath/packaging/driver-scripts/preinstall',
    );
    expect(result.exitCode, 1, reason: output);
    expect(
      output,
      contains("mode '700' differs from source '$sourceMode'"),
      reason: output,
    );
    expect(result.stdout, contains('verify: 11 ok, 1 failed'), reason: output);
    expect(result.stdout, contains('RESULT: FAIL'), reason: output);
  });

  test('focused mode rejects a non-regular Scripts/preinstall entry', () async {
    final component = _buildComponent();
    final script = '${component.path}/Scripts/preinstall';
    File(script).deleteSync();
    Directory(script).createSync();
    final result = await _focused(component);
    final output = _combined(result);
    expect(result.exitCode, 1, reason: output);
    expect(
      output,
      contains(
        'preinstall: Scripts/preinstall is missing, not a regular file, '
        'or a symlink',
      ),
      reason: output,
    );
    expect(result.stdout, contains('verify: 8 ok, 1 failed'), reason: output);
  });

  test('focused mode rejects a PackageInfo element naming an absent script file', () async {
    final component = _buildComponent();
    final info = File('${component.path}/PackageInfo');
    info.writeAsStringSync(
      info
          .readAsStringSync()
          .replaceFirst('file="./preinstall"', 'file="./missing"'),
    );
    final result = await _focused(component);
    final output = _combined(result);
    expect(result.exitCode, 1, reason: output);
    expect(
      output,
      contains('preinstall: PackageInfo does not mount ./preinstall'),
      reason: output,
    );
    expect(result.stdout, contains('verify: 11 ok, 1 failed'), reason: output);
  });

  test('conflicting flags keep their exit code and message', () async {
    final component = _buildComponent();
    final cases = <List<String>>[
      <String>['--deployable', '--require-shellcheck'],
      <String>['--driver-scripts', component.path, '--require-shellcheck'],
    ];
    for (final args in cases) {
      final result = await _runVerify(args);
      final output = _combined(result);
      expect(result.exitCode, 2, reason: '${args.join(' ')}\n$output');
      expect(
        output,
        contains('--require-shellcheck is only valid in static mode'),
        reason: '${args.join(' ')}\n$output',
      );
    }
  });

  test('help prints the complete header and stops before the script body', () async {
    final result = await _runVerify(<String>['--help']);
    final output = '${result.stdout}';
    expect(result.exitCode, 0, reason: _combined(result));
    final lines = _lines(output).where((line) => line.isNotEmpty).toList();
    expect(lines, isNotEmpty, reason: output);
    expect(lines.first, '# Concise packaging verification gate for D3200 Bridge.');
    expect(
      lines.last,
      '# All modes are read-only: no installs, no sudo, no HAL changes, '
      'no helper/app start.',
    );
    expect(output, isNot(contains('set -uo pipefail')));
    expect(output, contains('--driver-scripts'));
  });

  test('both package modes preflight stat and static mode skips the script check', () {
    final source = File(_verifyPath).readAsStringSync();
    final deployable = _functionBody(source, 'check_deployable');
    expect(
      RegExp(r'for\s+tool\s+in\s+[^\n]*\bstat\b').hasMatch(deployable),
      isTrue,
      reason: 'deployable tool preflight must include stat:\n$deployable',
    );
    final focusedBranch = RegExp(
      r'elif \[ "\$MODE" = driver-scripts \]; then([\s\S]*?)\nelse\n\s*check_static',
    ).firstMatch(source);
    expect(
      focusedBranch,
      isNotNull,
      reason: 'dispatch must keep the driver-scripts branch before check_static',
    );
    final branch = focusedBranch!.group(1)!;
    expect(
      RegExp(r'for\s+tool\s+in\s+[^\n]*\bstat\b').hasMatch(branch),
      isTrue,
      reason: 'focused-mode tool preflight must include stat:\n$branch',
    );
    expect(branch, contains('check_driver_scripts'), reason: branch);
    final staticBody = _functionBody(source, 'check_static');
    expect(staticBody, isNot(contains('check_driver_scripts')));
    expect(staticBody, isNot(contains('stat -f')));
    expect(source, contains('if [ "\$MODE" = deployable ]; then'));
  });
}
