// Regression tests for packaging/verify.sh coverage of the driver install
// scripts.
//
// verify.sh must shellcheck packaging/driver-scripts/preinstall and
// packaging/driver-scripts/postinstall, and its package checks must verify
// what the driver package really mounts: the PackageInfo metadata elements
// and the unpacked Scripts files (regular files, never symlinks, executable,
// mode and bytes identical to the repository sources). The focused
// --driver-scripts mode runs the same shared check on an expanded component.
// verify.sh only inspects the unpacked scripts and never executes them.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const List<String> _scriptNames = <String>['preinstall', 'postinstall'];
const String _driverBundleId = 'io.github.lionelsy.d3200mic.driver';
const String _appBundleId = 'io.github.lionelsy.d3200bridge';

late String _repoRootPath;
late String _verifyPath;
Directory? _tempRoot;
late Directory _expandedComponent;
late Directory _expandedProduct;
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

ProcessResult _runTool(String executable, List<String> args) {
  final result = Process.runSync(executable, args);
  if (result.exitCode != 0) {
    fail(
      '$executable ${args.join(' ')} failed with exit code '
      '${result.exitCode}\nstdout:\n${result.stdout}\nstderr:\n${result.stderr}',
    );
  }
  return result;
}

void _writeFile(String path, String content, {String? mode}) {
  final file = File(path)..parent.createSync(recursive: true);
  file.writeAsStringSync(content);
  if (mode != null) {
    _runTool('/bin/chmod', <String>[mode, file.path]);
  }
}

Directory _buildExpandedComponent(Directory repoRoot, Directory work) {
  _runTool('/bin/cp', <String>[
    '-Rp',
    '${repoRoot.path}/packaging/driver-scripts',
    '${work.path}/scripts',
  ]);
  _writeFile(
    '${work.path}/root/usr/local/share/d3200-fixture.txt',
    'fixture payload\n',
  );
  final componentPkg = '${work.path}/driver.pkg';
  _runTool('/usr/bin/pkgbuild', <String>[
    '--root',
    '${work.path}/root',
    '--identifier',
    _driverBundleId,
    '--version',
    '1.0.0',
    '--scripts',
    '${work.path}/scripts',
    '--install-location',
    '/',
    componentPkg,
  ]);
  _runTool('/usr/sbin/pkgutil', <String>[
    '--expand-full',
    componentPkg,
    '${work.path}/expanded-component',
  ]);
  return Directory('${work.path}/expanded-component');
}

Directory _buildExpandedProduct(Directory work, String componentPkgPath) {
  _writeFile(
    '${work.path}/approot/Applications/D3200BridgeFixture.app/'
        'Contents/MacOS/D3200BridgeFixture',
    '#!/bin/sh\nexit 0\n',
    mode: '755',
  );
  final appPkg = '${work.path}/app.pkg';
  _runTool('/usr/bin/pkgbuild', <String>[
    '--root',
    '${work.path}/approot',
    '--install-location',
    '/Applications',
    '--identifier',
    _appBundleId,
    '--version',
    '1.0.0',
    appPkg,
  ]);
  final pkgs = Directory('${work.path}/product-pkgs')
    ..createSync(recursive: true);
  _runTool('/bin/cp', <String>[
    '-p',
    componentPkgPath,
    '${pkgs.path}/driver.pkg',
  ]);
  _runTool('/bin/cp', <String>['-p', appPkg, '${pkgs.path}/app.pkg']);
  final distribution = '${work.path}/distribution.xml';
  _writeFile(distribution, '''<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
  <title>driver scripts fixture</title>
  <organization>$_appBundleId</organization>
  <options customize="never" require-scripts="true" hostArchitectures="arm64"/>
  <allowed-os-versions>
    <os-version min="14.0"/>
  </allowed-os-versions>
  <choices-outline>
    <line choice="driver"/>
    <line choice="app"/>
  </choices-outline>
  <choice id="driver" title="driver" description="driver">
    <pkg-ref id="$_driverBundleId"/>
  </choice>
  <choice id="app" title="app" description="app">
    <pkg-ref id="$_appBundleId"/>
  </choice>
  <pkg-ref id="$_driverBundleId" version="1.0.0">driver.pkg</pkg-ref>
  <pkg-ref id="$_appBundleId" version="1.0.0">app.pkg</pkg-ref>
</installer-gui-script>
''');
  final productPkg = '${work.path}/product.pkg';
  _runTool('/usr/bin/productbuild', <String>[
    '--distribution',
    distribution,
    '--package-path',
    pkgs.path,
    productPkg,
  ]);
  _runTool('/usr/sbin/pkgutil', <String>[
    '--expand-full',
    productPkg,
    '${work.path}/expanded-product',
  ]);
  return Directory('${work.path}/expanded-product');
}

Directory _copyComponent() {
  _caseCounter += 1;
  final cases = Directory('${_tempRoot!.path}/cases')
    ..createSync(recursive: true);
  final dest = '${cases.path}/component-$_caseCounter';
  _runTool('/bin/cp', <String>['-Rp', _expandedComponent.path, dest]);
  return Directory(dest);
}

Future<ProcessResult> _runVerify(List<String> args) {
  return Process.run('/bin/bash', <String>[
    _verifyPath,
    ...args,
  ], workingDirectory: _repoRootPath).timeout(const Duration(seconds: 60));
}

String _combined(ProcessResult result) => '${result.stdout}\n${result.stderr}';

List<String> _lines(String text) => text.split('\n');

List<String> _failLines(String output) =>
    _lines(output)
        .map((line) => line.trimLeft())
        .where((line) => line.startsWith('FAIL'))
        .toList();

List<String> _okLines(String output) =>
    _lines(output)
        .map((line) => line.trimLeft())
        .where((line) => RegExp(r'^ok\b').hasMatch(line))
        .toList();

Future<void> _expectAccepted(Directory component, {String? label}) async {
  final result = await _runVerify(<String>[
    '--driver-scripts',
    component.path,
    ?label,
  ]);
  final output = _combined(result);
  expect(
    result.exitCode,
    0,
    reason:
        'focused --driver-scripts mode must accept ${component.path}\n$output',
  );
  expect(
    _failLines(output),
    isEmpty,
    reason:
        'focused --driver-scripts mode reported FAIL lines for a valid '
        'package:\n$output',
  );
  expect(
    output,
    contains('RESULT: PASS'),
    reason: 'focused mode must keep the verify tail:\n$output',
  );
  final expectedLabel = label ?? 'driver-scripts';
  final okLines = _okLines(output);
  for (final script in _scriptNames) {
    expect(
      okLines.any(
        (line) => line.contains(script) && line.contains(expectedLabel),
      ),
      isTrue,
      reason:
          'expected an ok line naming $script and the label "$expectedLabel"'
          '\n$output',
    );
  }
}

Future<void> _expectRejectedResult(
  Directory component,
  List<String> scripts, {
  String? label,
  String? context,
}) async {
  final result = await _runVerify(<String>[
    '--driver-scripts',
    component.path,
    ?label,
  ]);
  final output = _combined(result);
  final prefix = context == null ? '' : '$context: ';
  expect(
    result.exitCode,
    1,
    reason:
        '${prefix}focused --driver-scripts mode must reject '
        '${component.path} with exit 1\n$output',
  );
  expect(
    output,
    contains('RESULT: FAIL'),
    reason: '${prefix}rejected package must end with RESULT: FAIL\n$output',
  );
  final failures = _failLines(output);
  for (final script in scripts) {
    expect(
      failures.any((line) => line.contains(script)),
      isTrue,
      reason: '${prefix}expected a FAIL line naming $script\n$output',
    );
  }
}

Future<void> _expectRejected(
  Directory component,
  String script, {
  String? label,
  String? context,
}) async {
  await _expectRejectedResult(
    component,
    <String>[script],
    label: label,
    context: context,
  );
}

void _dropPackageInfoElement(File packageInfo, String name) {
  final original = packageInfo.readAsStringSync();
  final pattern = RegExp(
    r'^[ \t]*<' + RegExp.escape(name) + r'\b[^>]*/>[ \t]*\r?\n?',
    multiLine: true,
  );
  final mutated = original.replaceFirst(pattern, '');
  expect(
    mutated,
    isNot(equals(original)),
    reason: 'fixture PackageInfo must contain a <$name .../> script element',
  );
  packageInfo.writeAsStringSync(mutated);
}

/// Joins backslash-continued lines and drops comment-only lines.
List<String> _logicalLines(String source) {
  final result = <String>[];
  final buffer = StringBuffer();
  for (final raw in source.split('\n')) {
    if (raw.trimLeft().startsWith('#')) {
      continue;
    }
    var line = raw.replaceFirst(RegExp(r'\s#.*$'), '');
    final continued = line.endsWith('\\');
    if (continued) {
      line = line.substring(0, line.length - 1);
    }
    buffer.write(line);
    if (continued) {
      buffer.write(' ');
    } else {
      result.add(buffer.toString());
      buffer.clear();
    }
  }
  if (buffer.isNotEmpty) {
    result.add(buffer.toString());
  }
  return result;
}

String _extractShellFunction(String source, String name) {
  final lines = source.split('\n');
  final header = RegExp(r'^\s*' + RegExp.escape(name) + r'\s*\(\)\s*\{');
  final start = lines.indexWhere(header.hasMatch);
  if (start < 0) {
    fail('missing shell function $name in packaging/verify.sh');
  }
  final body = <String>[];
  for (var i = start; i < lines.length; i++) {
    final line = lines[i];
    if (i > start && line.trim() == '}') {
      return body.join('\n');
    }
    body.add(line);
  }
  fail('unterminated shell function $name in packaging/verify.sh');
}

void main() {
  setUpAll(() {
    final repoRoot = _repoRoot();
    _repoRootPath = repoRoot.path;
    _verifyPath = '${repoRoot.path}/packaging/verify.sh';
    _tempRoot = Directory.systemTemp.createTempSync('driver_pkg_scripts_test_');
    final work = Directory('${_tempRoot!.path}/work')
      ..createSync(recursive: true);
    _expandedComponent = _buildExpandedComponent(repoRoot, work);
    _expandedProduct = _buildExpandedProduct(work, '${work.path}/driver.pkg');
  });

  tearDownAll(() {
    final root = _tempRoot;
    if (root != null && root.existsSync()) {
      root.deleteSync(recursive: true);
    }
  });

  test(
    'focused --driver-scripts mode accepts a valid expanded driver package',
    () async {
      await _expectAccepted(_expandedComponent);
    },
  );

  test('focused --driver-scripts mode accepts the driver component of a two-component product', () async {
    final driverDir = Directory('${_expandedProduct.path}/driver.pkg');
    expect(
      driverDir.existsSync(),
      isTrue,
      reason: 'expanded product must contain driver.pkg',
    );
    await _expectAccepted(driverDir, label: 'installer driver.pkg');
  });

  test('focused --driver-scripts mode rejects a package whose Scripts/preinstall is missing', () async {
    final dir = _copyComponent();
    File('${dir.path}/Scripts/preinstall').deleteSync();
    await _expectRejected(
      dir,
      'preinstall',
      context: 'missing Scripts/preinstall',
    );
  });

  test('focused --driver-scripts mode rejects a package whose Scripts/postinstall is missing', () async {
    final dir = _copyComponent();
    File('${dir.path}/Scripts/postinstall').deleteSync();
    await _expectRejected(
      dir,
      'postinstall',
      context: 'missing Scripts/postinstall',
    );
  });

  test('focused --driver-scripts mode rejects installed scripts whose content differs from the repository source', () async {
    for (final script in _scriptNames) {
      final dir = _copyComponent();
      final file = File('${dir.path}/Scripts/$script');
      file.writeAsBytesSync(<int>[0x0a], mode: FileMode.append, flush: true);
      await _expectRejected(dir, script, context: 'stale content in $script');
    }
  });

  test('focused --driver-scripts mode rejects installed scripts without the executable bit', () async {
    for (final script in _scriptNames) {
      final dir = _copyComponent();
      _runTool('/bin/chmod', <String>['644', '${dir.path}/Scripts/$script']);
      await _expectRejected(dir, script, context: 'mode 644 on $script');
    }
  });

  test('focused --driver-scripts mode rejects a package whose PackageInfo does not mount preinstall', () async {
    final dir = _copyComponent();
    _dropPackageInfoElement(File('${dir.path}/PackageInfo'), 'preinstall');
    await _expectRejected(
      dir,
      'preinstall',
      context: 'PackageInfo without the preinstall element',
    );
  });

  test('focused --driver-scripts mode rejects a package whose PackageInfo does not mount postinstall', () async {
    final dir = _copyComponent();
    _dropPackageInfoElement(File('${dir.path}/PackageInfo'), 'postinstall');
    await _expectRejected(
      dir,
      'postinstall',
      context: 'PackageInfo without the postinstall element',
    );
  });

  test(
    'focused --driver-scripts mode rejects a symlinked installed script',
    () async {
      for (final script in _scriptNames) {
        final dir = _copyComponent();
        final realName = '.real-$script';
        File('${dir.path}/Scripts/$script')
            .renameSync('${dir.path}/Scripts/$realName');
        Link('${dir.path}/Scripts/$script').createSync(realName);
        await _expectRejected(
          dir,
          script,
          context: 'symlinked Scripts/$script',
        );
      }
    },
  );

  test('focused --driver-scripts mode rejects a package whose Scripts directory is a symlink', () async {
    final dir = _copyComponent();
    Directory('${dir.path}/Scripts').renameSync('${dir.path}/RealScripts');
    Link('${dir.path}/Scripts').createSync('RealScripts');
    await _expectRejectedResult(
      dir,
      _scriptNames,
      context: 'symlinked Scripts directory',
    );
  });

  test(
    'focused --driver-scripts mode rejects a package that has no PackageInfo',
    () async {
      final dir = _copyComponent();
      File('${dir.path}/PackageInfo').deleteSync();
      await _expectRejectedResult(
        dir,
        _scriptNames,
        context: 'missing PackageInfo',
      );
    },
  );

  test(
    'focused --driver-scripts mode never executes the installed scripts',
    () async {
      final dir = _copyComponent();
      final marker = File('${_tempRoot!.path}/marker-script-ran');
      expect(marker.existsSync(), isFalse);
      final quotedMarker = marker.path
          .replaceAll(r'\', r'\\')
          .replaceAll(r'"', r'\"');
      for (final script in _scriptNames) {
        _writeFile(
          '${dir.path}/Scripts/$script',
          '#!/bin/bash\n: > "$quotedMarker"\nexit 0\n',
          mode: '755',
        );
      }
      await _expectRejectedResult(
        dir,
        _scriptNames,
        context: 'marker scripts differ from the repository source',
      );
      expect(
        marker.existsSync(),
        isFalse,
        reason:
            'verify.sh executed an installed driver script; marker '
            '${marker.path} was created',
      );
    },
  );

  test('usage errors exit 2 for focused mode and conflicting flags', () async {
    final dir = _expandedComponent.path;
    final cases = <String, List<String>>{
      '--driver-scripts without a directory': <String>['--driver-scripts'],
      'extra positional argument': <String>[
        '--driver-scripts',
        dir,
        'fixture',
        'extra',
      ],
      'label starting with a dash': <String>[
        '--driver-scripts',
        dir,
        '-bad-label',
      ],
      'focused mode with --require-shellcheck': <String>[
        '--driver-scripts',
        dir,
        '--require-shellcheck',
      ],
      'focused mode with --deployable': <String>[
        '--driver-scripts',
        dir,
        '--deployable',
      ],
      'unknown flag': <String>['--bogus'],
      '--deployable with --require-shellcheck': <String>[
        '--deployable',
        '--require-shellcheck',
      ],
    };
    for (final entry in cases.entries) {
      final result = await _runVerify(entry.value);
      expect(
        result.exitCode,
        2,
        reason: '${entry.key} must exit 2\n${_combined(result)}',
      );
    }
  });

  test('focused mode rejects relative, missing and non-directory targets and duplicate modes', () async {
    final valid = _expandedComponent.path;
    final tempFile = File('${_tempRoot!.path}/not-a-directory.txt')
      ..writeAsStringSync('x');
    final cases = <String, List<String>>{
      'relative target directory': <String>[
        '--driver-scripts',
        'packaging/driver-scripts',
      ],
      'missing target directory': <String>[
        '--driver-scripts',
        '${_tempRoot!.path}/missing-driver-component',
      ],
      'regular file target': <String>['--driver-scripts', tempFile.path],
      'duplicate --driver-scripts mode': <String>[
        '--driver-scripts',
        valid,
        '--driver-scripts',
        valid,
      ],
    };
    for (final entry in cases.entries) {
      final result = await _runVerify(entry.value);
      expect(
        result.exitCode,
        2,
        reason: '${entry.key} must exit 2\n${_combined(result)}',
      );
    }
  });

  test(
    'verify.sh --help exits 0 and documents the focused driver-scripts mode',
    () async {
      final result = await _runVerify(<String>['--help']);
      final output = _combined(result);
      expect(result.exitCode, 0, reason: '--help must exit 0\n$output');
      expect(
        output,
        contains('--driver-scripts'),
        reason:
            '--help must mention the focused --driver-scripts mode\n$output',
      );
    },
  );

  test('verify.sh shellcheck loop covers both driver install scripts', () {
    final source = File(_verifyPath).readAsStringSync();
    final loops = _logicalLines(source)
        .where((line) => RegExp(r'\bfor\s+\w+\s+in\b').hasMatch(line))
        .where((line) => line.contains('packaging/*.sh'))
        .toList();
    expect(
      loops,
      isNotEmpty,
      reason: 'verify.sh must keep a shellcheck loop over packaging/*.sh',
    );
    final loop = loops.first;
    final match = RegExp(r'\bfor\s+\w+\s+in\s+([^;]+)').firstMatch(loop);
    expect(
      match,
      isNotNull,
      reason: 'shellcheck loop should list its files:\n$loop',
    );
    final entries = match!.group(1)!.trim().split(RegExp(r'\s+')).toList();
    for (final expected in <String>[
      'packaging/*.sh',
      'packaging/ci/*.sh',
      'packaging/driver-scripts/preinstall',
      'packaging/driver-scripts/postinstall',
    ]) {
      expect(
        entries,
        contains(expected),
        reason: 'shellcheck scope must include $expected; loop: $loop',
      );
    }
  });

  test(
    'both driver package checks call the shared check_driver_scripts function',
    () {
      final source = File(_verifyPath).readAsStringSync();
      expect(
        RegExp(
          r'^\s*check_driver_scripts\s*\(\)\s*\{',
          multiLine: true,
        ).hasMatch(source),
        isTrue,
        reason: 'verify.sh must define check_driver_scripts',
      );
      List<String> scriptCalls(String body) => _logicalLines(body)
          .where((line) => !line.trimLeft().startsWith('#'))
          .where(
            (line) => RegExp(r'\bcheck_driver_scripts\s+\S').hasMatch(line),
          )
          .toList();

      final driverPkgCalls = scriptCalls(
        _extractShellFunction(source, 'check_driver_pkg'),
      );
      expect(
        driverPkgCalls.any(
          (line) =>
              RegExp(r'\$\{?comp\}?').hasMatch(line) &&
              RegExp(r'\$\{?l\}?(?![A-Za-z0-9_])').hasMatch(line),
        ),
        isTrue,
        reason:
            'check_driver_pkg must call check_driver_scripts on \$comp with '
            'label \$l; calls: $driverPkgCalls',
      );

      final oneClickCalls = scriptCalls(
        _extractShellFunction(source, 'check_one_click'),
      );
      expect(
        oneClickCalls.any(
          (line) =>
              RegExp(r'\$\{?exp\}?/x/driver\.pkg').hasMatch(line) &&
              line.contains('installer driver.pkg'),
        ),
        isTrue,
        reason:
            'check_one_click must call check_driver_scripts on '
            '\$exp/x/driver.pkg with label installer driver.pkg; '
            'calls: $oneClickCalls',
      );
    },
  );

  test(
    'verify.sh contains no command that invokes the driver install scripts',
    () {
      final source = File(_verifyPath).readAsStringSync();
      final prefix =
          r'(^|[;&|(]|\bthen\b|\bdo\b|\belse\b|\bif\b\s*!?|\bwhile\b|'
          r'\buntil\b|\b!\s)';
      final scriptReference =
          r'(?:driver-scripts/|Scripts/|\$script\b|\$\{script|\$src\b|'
          r'\$\{src)';
      final forbidden = <RegExp>[
        RegExp(
          '$prefix'
          r'\s*(?:exec\s+)?(?:[^\s;&|]*/)?(?:bash|sh|zsh|dash|source|eval|'
          r'timeout|env|nice|command)\b[^#\n]*?'
          '$scriptReference',
        ),
        RegExp(
          '$prefix'
          r'\s*\.\s+[^#\n]*?'
          '$scriptReference',
        ),
        RegExp(
          '$prefix'
          r'''\s*(?:\./)?["']?(?:\$script|\$\{script\}|\$src|\$\{src\}|'''
          r'''\$name|\$\{name\}|\$comp/Scripts/|\$\{comp\}/Scripts/|'''
          r'''\$ROOT/packaging/driver-scripts/|Scripts/|driver-scripts/)''',
        ),
      ];
      final offending = <String>[];
      for (final line in _logicalLines(source)) {
        if (line.trim().isEmpty) {
          continue;
        }
        if (forbidden.any((pattern) => pattern.hasMatch(line))) {
          offending.add(line.trim());
        }
      }
      expect(
        offending,
        isEmpty,
        reason:
            'verify.sh must never invoke the install scripts; offending '
            'line(s):\n${offending.join('\n')}',
      );
    },
  );
}
