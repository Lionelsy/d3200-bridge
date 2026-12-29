// Contract tests for the GitHub Actions workflows: the macOS app compile job
// in ci.yml and the CI gate job in release.yml.
//
// The workflows are parsed with a small indentation-aware scanner; no YAML
// package is imported. The path filter script of the changes job is extracted
// from ci.yml and executed against a temporary git repository.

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
      throw StateError(
        'repository root not found from ${Directory.current.path}',
      );
    }
    dir = parent;
  }
}

class _JobBlock {
  _JobBlock(this.id, this.lines);

  final String id;
  final List<String> lines;

  String get text => lines.join('\n');
}

List<String> _rawLines(String yaml) => yaml.split('\n');

List<String> _jobsSection(String yaml) {
  final lines = _rawLines(yaml);
  var start = -1;
  for (var i = 0; i < lines.length; i++) {
    if (RegExp(r'^jobs:\s*(#.*)?$').hasMatch(lines[i])) {
      start = i + 1;
      break;
    }
  }
  if (start < 0) {
    return const <String>[];
  }
  final section = <String>[];
  for (var i = start; i < lines.length; i++) {
    final line = lines[i];
    if (line.isNotEmpty && !line.startsWith(' ') && !line.startsWith('#')) {
      break;
    }
    section.add(line);
  }
  return section;
}

List<_JobBlock> _jobs(String yaml) {
  final jobStart = RegExp(r'^  ([A-Za-z0-9_-]+):\s*(#.*)?$');
  final jobs = <_JobBlock>[];
  String? currentId;
  var currentLines = <String>[];
  void flush() {
    final id = currentId;
    if (id != null) {
      jobs.add(_JobBlock(id, List<String>.of(currentLines)));
    }
  }

  for (final line in _jobsSection(yaml)) {
    final match = jobStart.firstMatch(line);
    if (match != null) {
      flush();
      currentId = match.group(1)!;
      currentLines = <String>[line];
    } else if (currentId != null) {
      currentLines.add(line);
    }
  }
  flush();
  return jobs;
}

_JobBlock? _job(String yaml, String id) {
  for (final job in _jobs(yaml)) {
    if (job.id == id) {
      return job;
    }
  }
  return null;
}

String _unquote(String value) {
  final v = value.trim();
  if (v.length >= 2 &&
      ((v.startsWith('"') && v.endsWith('"')) ||
          (v.startsWith("'") && v.endsWith("'")))) {
    return v.substring(1, v.length - 1);
  }
  return v;
}

String _stripComments(String text) => text
    .split('\n')
    .where((line) => !line.trimLeft().startsWith('#'))
    .join('\n');

String? _jobScalar(_JobBlock job, String key) {
  final pattern = RegExp(
    '^    ${RegExp.escape(key)}'
    r':\s*(.*?)\s*$',
  );
  for (final line in job.lines) {
    final match = pattern.firstMatch(line);
    if (match == null) {
      continue;
    }
    var value = match.group(1)!;
    final commentIndex = value.indexOf(' #');
    if (commentIndex >= 0) {
      value = value.substring(0, commentIndex).trim();
    }
    return _unquote(value);
  }
  return null;
}

List<String> _jobNeeds(_JobBlock job, String key) {
  final pattern = RegExp(
    '^    ${RegExp.escape(key)}'
    r':\s*(.*?)\s*$',
  );
  for (var i = 0; i < job.lines.length; i++) {
    final match = pattern.firstMatch(job.lines[i]);
    if (match == null) {
      continue;
    }
    final value = match.group(1)!;
    if (value.isNotEmpty) {
      if (value.startsWith('[') && value.endsWith(']')) {
        return value
            .substring(1, value.length - 1)
            .split(',')
            .map((item) => _unquote(item))
            .where((item) => item.isNotEmpty)
            .toList();
      }
      return <String>[_unquote(value)];
    }
    final items = <String>[];
    for (var j = i + 1; j < job.lines.length; j++) {
      final line = job.lines[j];
      if (line.trim().isEmpty) {
        continue;
      }
      final indent = line.length - line.trimLeft().length;
      if (indent <= 4) {
        break;
      }
      final trimmed = line.trimLeft();
      if (indent == 6 && trimmed.startsWith('- ')) {
        items.add(_unquote(trimmed.substring(2)));
      }
    }
    return items;
  }
  return const <String>[];
}

Map<String, String>? _jobPermissions(_JobBlock job) {
  final pattern = RegExp(r'^    permissions:\s*(.*?)\s*$');
  for (var i = 0; i < job.lines.length; i++) {
    final match = pattern.firstMatch(job.lines[i]);
    if (match == null) {
      continue;
    }
    final inline = match.group(1)!;
    if (inline.isNotEmpty) {
      var body = inline;
      if (body.startsWith('{') && body.endsWith('}')) {
        body = body.substring(1, body.length - 1);
      }
      final result = <String, String>{};
      for (final part in body.split(',')) {
        final piece = part.trim();
        if (piece.isEmpty) {
          continue;
        }
        final index = piece.indexOf(':');
        if (index <= 0) {
          return null;
        }
        result[piece.substring(0, index).trim()] = _unquote(
          piece.substring(index + 1),
        );
      }
      return result;
    }
    final result = <String, String>{};
    for (var j = i + 1; j < job.lines.length; j++) {
      final line = job.lines[j];
      if (line.trim().isEmpty) {
        continue;
      }
      final indent = line.length - line.trimLeft().length;
      if (indent <= 4) {
        break;
      }
      final trimmed = line.trimLeft();
      final index = trimmed.indexOf(':');
      if (index <= 0) {
        continue;
      }
      result[trimmed.substring(0, index).trim()] = _unquote(
        trimmed.substring(index + 1),
      );
    }
    return result;
  }
  return null;
}

Map<String, String>? _jobOutputs(_JobBlock job) {
  final pattern = RegExp(r'^    outputs:\s*(.*?)\s*$');
  for (var i = 0; i < job.lines.length; i++) {
    final match = pattern.firstMatch(job.lines[i]);
    if (match == null) {
      continue;
    }
    final inline = match.group(1)!;
    final result = <String, String>{};
    if (inline.isNotEmpty) {
      var body = inline;
      if (body.startsWith('{') && body.endsWith('}')) {
        body = body.substring(1, body.length - 1);
      }
      for (final part in body.split(',')) {
        final piece = part.trim();
        final index = piece.indexOf(':');
        if (index <= 0) {
          continue;
        }
        result[piece.substring(0, index).trim()] = _unquote(
          piece.substring(index + 1),
        );
      }
      return result;
    }
    for (var j = i + 1; j < job.lines.length; j++) {
      final line = job.lines[j];
      if (line.trim().isEmpty) {
        continue;
      }
      final indent = line.length - line.trimLeft().length;
      if (indent <= 4) {
        break;
      }
      final trimmed = line.trimLeft();
      final index = trimmed.indexOf(':');
      if (index <= 0) {
        continue;
      }
      result[trimmed.substring(0, index).trim()] = _unquote(
        trimmed.substring(index + 1),
      );
    }
    return result;
  }
  return null;
}

String? _extractFilterScript(String ciYaml) {
  final changes = _job(ciYaml, 'changes');
  if (changes == null) {
    return null;
  }
  final lines = changes.lines;
  final runPattern = RegExp(r'^(\s*)run:\s*\|\s*$');
  var i = 0;
  while (i < lines.length) {
    final match = runPattern.firstMatch(lines[i]);
    if (match == null) {
      i++;
      continue;
    }
    final baseIndent = match.group(1)!.length;
    final body = <String>[];
    var j = i + 1;
    while (j < lines.length) {
      final line = lines[j];
      if (line.trim().isEmpty) {
        body.add(line);
        j++;
        continue;
      }
      final indent = line.length - line.trimLeft().length;
      if (indent <= baseIndent) {
        break;
      }
      body.add(line);
      j++;
    }
    final text = body.join('\n');
    if (text.contains('native=') && text.contains('GITHUB_OUTPUT')) {
      final nonEmpty = body.where((line) => line.trim().isNotEmpty).toList();
      final minIndent = nonEmpty
          .map((line) => line.length - line.trimLeft().length)
          .reduce((a, b) => a < b ? a : b);
      final dedented = body
          .map((line) {
            if (line.trim().isEmpty) {
              return '';
            }
            return line.length >= minIndent ? line.substring(minIndent) : line;
          })
          .join('\n');
      return '$dedented\n';
    }
    i = j;
  }
  return null;
}

String _filterScriptOrFail(String ciYaml) {
  final script = _extractFilterScript(ciYaml);
  expect(
    script,
    isNotNull,
    reason: 'ci.yml changes job must contain the path filter script',
  );
  return script!;
}

class _FilterFixture {
  _FilterFixture(
    this.root,
    this.repoDir,
    this.scriptPath,
    this.baseSha,
    this.commits,
    this.beforeCommits,
  );

  final Directory root;
  final Directory repoDir;
  final String scriptPath;
  final String baseSha;
  final Map<String, String> commits;
  final Map<String, String> beforeCommits;
  int _outputCounter = 0;

  String nextOutputPath() =>
      '${root.path}/github_output_${_outputCounter++}.txt';
}

void _git(Directory dir, List<String> args) {
  final result = Process.runSync('git', <String>[
    '-c',
    'user.name=CI Test',
    '-c',
    'user.email=ci-test@example.com',
    '-c',
    'commit.gpgsign=false',
    '-c',
    'core.hooksPath=/dev/null',
    ...args,
  ], workingDirectory: dir.path);
  if (result.exitCode != 0) {
    throw StateError(
      'git ${args.join(' ')} failed (${result.exitCode}): ${result.stderr}',
    );
  }
}

String _revParse(Directory dir, String rev) {
  final result = Process.runSync('git', <String>[
    'rev-parse',
    rev,
  ], workingDirectory: dir.path);
  if (result.exitCode != 0) {
    throw StateError('git rev-parse $rev failed: ${result.stderr}');
  }
  return (result.stdout as String).trim();
}

_FilterFixture _createFilterFixture(String script) {
  final root = Directory.systemTemp.createTempSync('ci_filter_fixture_');
  addTearDown(() {
    if (root.existsSync()) {
      root.deleteSync(recursive: true);
    }
  });
  final repoDir = Directory('${root.path}/repo')..createSync();
  final scriptPath = '${root.path}/filter.sh';
  File(scriptPath).writeAsStringSync(script);
  _git(repoDir, <String>['-c', 'init.defaultBranch=main', 'init', '-q']);
  final initial = <String, String>{
    'README.md': '# fixture\n',
    'docs/README.md': '# docs\n',
    'soundcore-manager/lib/main.dart': 'void main() {}\n',
    'soundcore-manager/macos/Runner/AppDelegate.swift': '// app\n',
    '.github/workflows/ci.yml': 'name: fixture\n',
    'bridge/main.swift': '// bridge\n',
  };
  initial.forEach((path, content) {
    File('${repoDir.path}/$path')
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
  });
  _git(repoDir, <String>['add', '-A']);
  _git(repoDir, <String>['commit', '-q', '-m', 'base']);
  final baseSha = _revParse(repoDir, 'HEAD');
  final touched = <String>[
    'soundcore-manager/macos/Runner/AppDelegate.swift',
    '.github/workflows/ci.yml',
    'soundcore-manager/lib/main.dart',
    'docs/README.md',
  ];
  final commits = <String, String>{};
  final beforeCommits = <String, String>{};
  for (final path in touched) {
    final before = _revParse(repoDir, 'HEAD');
    final file = File('${repoDir.path}/$path');
    file.writeAsStringSync('${file.readAsStringSync()}\n# touched $path\n');
    _git(repoDir, <String>['add', '--', path]);
    _git(repoDir, <String>['commit', '-q', '-m', 'touch $path']);
    commits[path] = _revParse(repoDir, 'HEAD');
    beforeCommits[path] = before;
  }
  return _FilterFixture(
    root,
    repoDir,
    scriptPath,
    baseSha,
    commits,
    beforeCommits,
  );
}

Future<Map<String, String>> _runFilter(
  _FilterFixture fixture, {
  required String eventName,
  String beforeSha = '',
  String afterSha = '',
  String prBaseSha = '',
  String prHeadSha = '',
}) async {
  final outPath = fixture.nextOutputPath();
  final result = await Process.run(
    '/bin/bash',
    <String>[fixture.scriptPath],
    workingDirectory: fixture.repoDir.path,
    environment: <String, String>{
      'EVENT_NAME': eventName,
      'BEFORE_SHA': beforeSha,
      'AFTER_SHA': afterSha,
      'PR_BASE_SHA': prBaseSha,
      'PR_HEAD_SHA': prHeadSha,
      'GITHUB_OUTPUT': outPath,
    },
  ).timeout(const Duration(seconds: 30));
  expect(
    result.exitCode,
    0,
    reason: 'filter script failed: ${result.stdout}\n${result.stderr}',
  );
  final outFile = File(outPath);
  expect(
    outFile.existsSync(),
    isTrue,
    reason: 'filter script wrote no GITHUB_OUTPUT file',
  );
  final values = <String, String>{};
  for (final line in outFile.readAsLinesSync()) {
    final index = line.indexOf('=');
    if (index > 0) {
      values[line.substring(0, index)] = line.substring(index + 1);
    }
  }
  return values;
}

void main() {
  final repo = _repoRoot();
  final ciYaml = File('${repo.path}/.github/workflows/ci.yml')
      .readAsStringSync();
  final releaseYaml = File('${repo.path}/.github/workflows/release.yml')
      .readAsStringSync();

  test(
    'ci.yml defines the app-build job selected by the app filter output',
    () {
      final appBuild = _job(ciYaml, 'app-build');
      expect(
        appBuild,
        isNotNull,
        reason: 'ci.yml must define an app-build job',
      );
      expect(_jobScalar(appBuild!, 'name'), 'macOS app compile');
      expect(_jobNeeds(appBuild, 'needs'), <String>['changes']);
      final condition = _jobScalar(appBuild, 'if');
      expect(condition, isNotNull, reason: 'app-build must declare an if');
      expect(
        RegExp(
          r"^(?:\$\{\{\s*)?needs\.changes\.outputs\.app == 'true'(?:\s*\}\})?$",
        ).hasMatch(condition!.trim()),
        isTrue,
        reason: 'unexpected app-build condition: $condition',
      );
      expect(_jobScalar(appBuild, 'runs-on'), 'macos-26');
      expect(_jobScalar(appBuild, 'timeout-minutes'), '30');

      final changes = _job(ciYaml, 'changes');
      expect(changes, isNotNull, reason: 'ci.yml must define the changes job');
      final outputs = _jobOutputs(changes!);
      expect(outputs, isNotNull, reason: 'changes job must declare outputs');
      expect(
        outputs!['app'],
        r'${{ steps.filter.outputs.app }}',
        reason: 'changes outputs must expose app from the filter step',
      );
    },
  );

  test('ci.yml app-build job installs Flutter and compiles the debug app '
      'unsigned', () {
    final appBuild = _job(ciYaml, 'app-build');
    expect(appBuild, isNotNull, reason: 'ci.yml must define an app-build job');
    final block = _stripComments(appBuild!.text);

    expect(
      RegExp(r'uses:\s*actions/checkout@[0-9a-f]{40}\b').hasMatch(block),
      isTrue,
      reason: 'app-build must check out the repository with a pinned action',
    );
    expect(block, contains('persist-credentials: false'));
    expect(
      RegExp(r'uses:\s*subosito/flutter-action@[0-9a-f]{40}\b').hasMatch(block),
      isTrue,
      reason: 'app-build must install Flutter with the pinned action',
    );
    expect(RegExp(r'flutter-version:\s*"?3\.50\.0"?').hasMatch(block), isTrue);
    expect(block, contains('channel: stable'));
    expect(RegExp(r'cache:\s*true').hasMatch(block), isTrue);

    expect(block, contains('working-directory: soundcore-manager'));
    expect(block, contains('flutter pub get --enforce-lockfile'));
    expect(block, contains('flutter build macos --debug --no-pub'));
    expect(
      RegExp(r'FLUTTER_XCODE_CODE_SIGNING_ALLOWED[=:]\s*"?NO"?')
          .hasMatch(block),
      isTrue,
      reason: 'the flutter macOS build must disable code signing',
    );

    expect(block, contains('xcodebuild build-for-testing'));
    expect(block, contains('-workspace macos/Runner.xcworkspace'));
    expect(block, contains('-scheme Runner'));
    expect(block, contains('-configuration Debug'));
    expect(
      RegExp("-destination ['\"]platform=macOS,arch=arm64['\"]")
          .hasMatch(block),
      isTrue,
      reason: 'xcodebuild must target the arm64 macOS destination',
    );
    expect(block, contains(r'-derivedDataPath "$PWD/build/macos"'));
    expect(
      block,
      contains(r'OBJROOT="$PWD/build/macos/Build/Intermediates.noindex"'),
    );
    expect(block, contains(r'SYMROOT="$PWD/build/macos/Build/Products"'));
    expect(block, contains('COMPILER_INDEX_STORE_ENABLE=NO'));
    expect(block, contains('CODE_SIGNING_ALLOWED=NO'));

    expect(
      block,
      contains(
        'test -x "build/macos/Build/Products/Debug/D3200 Bridge.app/Contents/'
        'MacOS/D3200 Bridge"',
      ),
    );
    expect(
      block,
      contains(
        'test -x "build/macos/Build/Products/Debug/D3200 Bridge.app/Contents/'
        'PlugIns/RunnerTests.xctest/Contents/MacOS/RunnerTests"',
      ),
    );
  });

  test(
    'ci.yml app-build job never runs xcodebuild test or GUI test bundles',
    () {
      final appBuild = _job(ciYaml, 'app-build');
      expect(
        appBuild,
        isNotNull,
        reason: 'ci.yml must define an app-build job',
      );
      final block = _stripComments(appBuild!.text);
      expect(block, contains('build-for-testing'));
      expect(
        RegExp(r'\bxcodebuild\b[^\n]*\btest\b').hasMatch(block),
        isFalse,
        reason: 'app-build must not invoke xcodebuild test',
      );
      expect(block, isNot(contains('-only-testing')));
      expect(block, isNot(contains('test-without-building')));
    },
  );

  test('the app-build, ci-gate and build jobs contain no signing or secret '
      'tokens', () {
    final appBuild = _job(ciYaml, 'app-build');
    final ciGate = _job(releaseYaml, 'ci-gate');
    final releaseBuild = _job(releaseYaml, 'build');
    expect(appBuild, isNotNull, reason: 'ci.yml must define an app-build job');
    expect(ciGate, isNotNull, reason: 'release.yml must define a ci-gate job');
    expect(
      releaseBuild,
      isNotNull,
      reason: 'release.yml must define a build job',
    );
    final blocks = <String, String>{
      'ci.yml app-build': _stripComments(appBuild!.text),
      'release.yml ci-gate': _stripComments(ciGate!.text),
      'release.yml build': _stripComments(releaseBuild!.text),
    };
    const forbidden = <String>[
      'codesign',
      'notarytool',
      'keychain',
      'DEVELOPMENT_TEAM',
      'PROVISIONING_PROFILE',
      'secrets.',
    ];
    blocks.forEach((label, block) {
      for (final token in forbidden) {
        expect(
          block,
          isNot(contains(token)),
          reason: '$label must not contain $token',
        );
      }
    });
    expect(
      RegExp(r'\bsecurity\b').hasMatch(blocks['ci.yml app-build']!),
      isFalse,
      reason: 'ci.yml app-build must not contain security steps',
    );
  });

  test('workflow job permissions stay minimal and exact', () {
    final appBuild = _job(ciYaml, 'app-build');
    final ciGate = _job(releaseYaml, 'ci-gate');
    final releaseBuild = _job(releaseYaml, 'build');
    final uploadDraft = _job(releaseYaml, 'upload-draft');
    expect(appBuild, isNotNull, reason: 'ci.yml must define an app-build job');
    expect(ciGate, isNotNull, reason: 'release.yml must define a ci-gate job');
    expect(
      releaseBuild,
      isNotNull,
      reason: 'release.yml must define a build job',
    );
    expect(
      uploadDraft,
      isNotNull,
      reason: 'release.yml must define an upload-draft job',
    );
    expect(_jobPermissions(appBuild!), <String, String>{'contents': 'read'});
    expect(_jobPermissions(ciGate!), <String, String>{
      'contents': 'read',
      'actions': 'read',
    });
    expect(_jobPermissions(releaseBuild!), <String, String>{
      'contents': 'read',
    });
    expect(_jobPermissions(uploadDraft!), <String, String>{
      'contents': 'write',
    });

    final owners = <MapEntry<String, _JobBlock>>[
      ..._jobs(ciYaml)
          .map((job) => MapEntry<String, _JobBlock>('ci.yml ${job.id}', job)),
      ..._jobs(
        releaseYaml,
      ).map((job) => MapEntry<String, _JobBlock>('release.yml ${job.id}', job)),
    ];
    for (final owner in owners) {
      final permissions = _jobPermissions(owner.value);
      if (permissions == null) {
        continue;
      }
      for (final scope in permissions.entries) {
        if (scope.value == 'write') {
          expect(
            owner.key,
            'release.yml upload-draft',
            reason: 'unexpected write permission in ${owner.key}',
          );
        }
      }
    }
  });

  test('every workflow action reference is pinned to one commit sha', () {
    final refs = <String>[];
    for (final yaml in <String>[ciYaml, releaseYaml]) {
      for (final line in yaml.split('\n')) {
        final match = RegExp(r'^(?:-\s+)?uses:\s*(\S+)')
            .firstMatch(line.trim());
        if (match != null) {
          refs.add(match.group(1)!);
        }
      }
    }
    expect(refs, isNotEmpty);
    final shasByAction = <String, Set<String>>{};
    for (final ref in refs) {
      final match = RegExp(r'^([^@\s]+)@([0-9a-f]{40})$').firstMatch(ref);
      expect(
        match,
        isNotNull,
        reason: 'action reference is not pinned to a 40-hex commit sha: $ref',
      );
      final action = match!.group(1)!;
      shasByAction.putIfAbsent(action, () => <String>{}).add(match.group(2)!);
    }
    expect(
      shasByAction.keys,
      containsAll(<String>['actions/checkout', 'subosito/flutter-action']),
    );
    for (final entry in shasByAction.entries) {
      expect(
        entry.value,
        hasLength(1),
        reason: '${entry.key} uses more than one sha across the workflows',
      );
    }
  });

  test('push changing a macOS app file selects the app and flutter jobs but '
      'not native', () async {
    final fixture = _createFilterFixture(_filterScriptOrFail(ciYaml));
    final outputs = await _runFilter(
      fixture,
      eventName: 'push',
      beforeSha: fixture
          .beforeCommits['soundcore-manager/macos/Runner/AppDelegate.swift']!,
      afterSha:
          fixture.commits['soundcore-manager/macos/Runner/AppDelegate.swift']!,
    );
    expect(outputs['app'], 'true');
    expect(outputs['flutter'], 'true');
    expect(outputs['native'], 'false');
  });

  test('push changing the CI workflow selects the app, flutter and native '
      'jobs', () async {
    final fixture = _createFilterFixture(_filterScriptOrFail(ciYaml));
    final outputs = await _runFilter(
      fixture,
      eventName: 'push',
      beforeSha: fixture.beforeCommits['.github/workflows/ci.yml']!,
      afterSha: fixture.commits['.github/workflows/ci.yml']!,
    );
    expect(outputs['app'], 'true');
    expect(outputs['flutter'], 'true');
    expect(outputs['native'], 'true');
  });

  test(
    'push changing a Dart file selects flutter but not the app compile job',
    () async {
      final fixture = _createFilterFixture(_filterScriptOrFail(ciYaml));
      final outputs = await _runFilter(
        fixture,
        eventName: 'push',
        beforeSha: fixture.beforeCommits['soundcore-manager/lib/main.dart']!,
        afterSha: fixture.commits['soundcore-manager/lib/main.dart']!,
      );
      expect(outputs['app'], 'false');
      expect(outputs['flutter'], 'true');
      expect(outputs['native'], 'false');
    },
  );

  test('push changing docs selects no job', () async {
    final fixture = _createFilterFixture(_filterScriptOrFail(ciYaml));
    final outputs = await _runFilter(
      fixture,
      eventName: 'push',
      beforeSha: fixture.beforeCommits['docs/README.md']!,
      afterSha: fixture.commits['docs/README.md']!,
    );
    expect(outputs['app'], 'false');
    expect(outputs['flutter'], 'false');
    expect(outputs['native'], 'false');
  });

  test('workflow_dispatch selects the app, flutter and native jobs', () async {
    final fixture = _createFilterFixture(_filterScriptOrFail(ciYaml));
    final outputs = await _runFilter(fixture, eventName: 'workflow_dispatch');
    expect(outputs['app'], 'true');
    expect(outputs['flutter'], 'true');
    expect(outputs['native'], 'true');
  });

  test('pull request changing docs selects flutter but not the app compile '
      'job', () async {
    final fixture = _createFilterFixture(_filterScriptOrFail(ciYaml));
    final outputs = await _runFilter(
      fixture,
      eventName: 'pull_request',
      prBaseSha: fixture.beforeCommits['docs/README.md']!,
      prHeadSha: fixture.commits['docs/README.md']!,
    );
    expect(outputs['app'], 'false');
    expect(outputs['flutter'], 'true');
    expect(outputs['native'], 'false');
  });

  test('pull request changing a macOS app file selects the app and flutter '
      'jobs', () async {
    final fixture = _createFilterFixture(_filterScriptOrFail(ciYaml));
    final outputs = await _runFilter(
      fixture,
      eventName: 'pull_request',
      prBaseSha: fixture
          .beforeCommits['soundcore-manager/macos/Runner/AppDelegate.swift']!,
      prHeadSha:
          fixture.commits['soundcore-manager/macos/Runner/AppDelegate.swift']!,
    );
    expect(outputs['app'], 'true');
    expect(outputs['flutter'], 'true');
    expect(outputs['native'], 'false');
  });

  test('release.yml runs the ci-gate job first and build second', () {
    final ids = _jobs(releaseYaml).map((job) => job.id).toList();
    expect(ids.length, greaterThanOrEqualTo(2));
    expect(ids[0], 'ci-gate');
    expect(ids[1], 'build');
    expect(ids, contains('upload-draft'));
  });

  test('release.yml ci-gate job validates its inputs on an Ubuntu runner', () {
    final ciGate = _job(releaseYaml, 'ci-gate');
    expect(ciGate, isNotNull, reason: 'release.yml must define a ci-gate job');
    expect(_jobScalar(ciGate!, 'name'), 'verify macOS CI on frozen source');
    expect(_jobScalar(ciGate, 'runs-on'), 'ubuntu-24.04');
    expect(_jobScalar(ciGate, 'timeout-minutes'), '10');
    final block = _stripComments(ciGate.text);
    expect(block, contains(r'^v[0-9]+\.[0-9]+\.[0-9]+$'));
    expect(block, contains(r'^[0-9a-f]{40}$'));
  });

  test('release.yml ci-gate checks out the frozen commit without persisting '
      'credentials', () {
    final ciGate = _job(releaseYaml, 'ci-gate');
    expect(ciGate, isNotNull, reason: 'release.yml must define a ci-gate job');
    final block = _stripComments(ciGate!.text);
    expect(
      RegExp(r'uses:\s*actions/checkout@[0-9a-f]{40}\b').hasMatch(block),
      isTrue,
      reason: 'ci-gate must check out the repository with a pinned action',
    );
    expect(block, contains(r'ref: ${{ inputs.source_sha }}'));
    expect(block, contains('persist-credentials: false'));
  });

  test('release.yml ci-gate step passes the token and repository and '
      'requires every CI job', () {
    final ciGate = _job(releaseYaml, 'ci-gate');
    expect(ciGate, isNotNull, reason: 'release.yml must define a ci-gate job');
    final block = _stripComments(ciGate!.text);
    expect(block, contains(r'GH_TOKEN: ${{ github.token }}'));
    expect(block, contains(r'GH_REPO: ${{ github.repository }}'));
    expect(block, contains(r'SOURCE_SHA: ${{ inputs.source_sha }}'));
    expect(
      block,
      contains(r'packaging/ci/verify-ci-runs.sh "$SOURCE_SHA" ci.yml'),
    );

    final requires = RegExp(r'--require\s+"([^"]+)"')
        .allMatches(block)
        .map((match) => match.group(1)!)
        .toSet();
    const expectedJobs = <String>{
      'static hygiene and licenses',
      'flutter analyze and test',
      'bridge, engine and driver tests',
      'macOS app compile',
    };
    expect(requires, expectedJobs);

    final ciJobNames = _jobs(ciYaml)
        .map((job) => _jobScalar(job, 'name') ?? job.id)
        .where((name) => name != 'changed paths')
        .toSet();
    expect(ciJobNames, expectedJobs);
    expect(requires, ciJobNames);
  });

  test('release.yml build job needs the ci-gate job', () {
    final releaseBuild = _job(releaseYaml, 'build');
    expect(
      releaseBuild,
      isNotNull,
      reason: 'release.yml must define a build job',
    );
    expect(_jobNeeds(releaseBuild!, 'needs'), <String>['ci-gate']);
  });

  test('release.yml upload-draft keeps its draft-only release safeguards', () {
    final uploadDraft = _job(releaseYaml, 'upload-draft');
    expect(
      uploadDraft,
      isNotNull,
      reason: 'release.yml must define an upload-draft job',
    );
    final block = _stripComments(uploadDraft!.text);
    expect(_jobNeeds(uploadDraft, 'needs'), <String>['build']);
    expect(block, contains('--draft'));
    expect(block, isNot(contains('--draft=false')));
    expect(block, isNot(contains('"draft": false')));
    expect(block, isNot(contains('isDraft=false')));
    final releaseCreateLines = block
        .split('\n')
        .where((line) => line.contains('gh release create'))
        .toList();
    expect(releaseCreateLines, isNotEmpty);
    for (final line in releaseCreateLines) {
      expect(
        line,
        contains('--draft'),
        reason: 'gh release create without --draft: $line',
      );
    }
  });
}
