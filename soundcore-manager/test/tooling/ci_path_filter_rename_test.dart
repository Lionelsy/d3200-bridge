// Regression tests for the path filter of the ci.yml changes job: a pure
// rename must still select the jobs of the directory a file was moved out of.
//
// The filter script is extracted from ci.yml with a small indentation-aware
// scanner (no YAML package) and executed against temporary git repositories
// whose rename detection is enabled, so a path filter that relies on git's
// default rename detection reports only the destination path and is caught.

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
}

List<String> _jobsSection(String yaml) {
  final lines = yaml.split('\n');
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

class _RenameFixture {
  _RenameFixture(this.root, this.repoDir, this.scriptPath);

  final Directory root;
  final Directory repoDir;
  final String scriptPath;
  int _outputCounter = 0;

  String nextOutputPath() =>
      '${root.path}/github_output_${_outputCounter++}.txt';
}

_RenameFixture _createRenameFixture(String script) {
  final root = Directory.systemTemp.createTempSync('ci_filter_rename_');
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
  // Keep rename detection deterministic regardless of the host git config.
  _git(repoDir, <String>['config', 'diff.renames', 'true']);
  return _RenameFixture(root, repoDir, scriptPath);
}

/// Commits a pure rename from [from] to [to] and returns the before/after
/// commit ids as a two-element list.
List<String> _renameCommit(_RenameFixture fixture, String from, String to) {
  final slash = to.lastIndexOf('/');
  if (slash > 0) {
    Directory('${fixture.repoDir.path}/${to.substring(0, slash)}')
        .createSync(recursive: true);
  }
  final before = _revParse(fixture.repoDir, 'HEAD');
  _git(fixture.repoDir, <String>['mv', from, to]);
  _git(fixture.repoDir, <String>['commit', '-q', '-m', 'rename $from to $to']);
  final after = _revParse(fixture.repoDir, 'HEAD');
  return <String>[before, after];
}

Future<Map<String, String>> _runPushFilter(
  _RenameFixture fixture,
  List<String> beforeAfter,
) async {
  final outPath = fixture.nextOutputPath();
  final result = await Process.run(
    '/bin/bash',
    <String>[fixture.scriptPath],
    workingDirectory: fixture.repoDir.path,
    environment: <String, String>{
      'EVENT_NAME': 'push',
      'BEFORE_SHA': beforeAfter[0],
      'AFTER_SHA': beforeAfter[1],
      'PR_BASE_SHA': '',
      'PR_HEAD_SHA': '',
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

  test('push renaming a file out of the macOS app directory selects the app '
      'and flutter jobs', () async {
    final fixture = _createRenameFixture(_filterScriptOrFail(ciYaml));
    final commit = _renameCommit(
      fixture,
      'soundcore-manager/macos/Runner/AppDelegate.swift',
      'soundcore-manager/lib/moved_app_delegate.swift',
    );
    final outputs = await _runPushFilter(fixture, commit);
    expect(outputs['app'], 'true');
    expect(outputs['flutter'], 'true');
    expect(outputs['native'], 'false');
  });

  test('push renaming a file out of the bridge directory selects the native '
      'job', () async {
    final fixture = _createRenameFixture(_filterScriptOrFail(ciYaml));
    final commit = _renameCommit(
      fixture,
      'bridge/main.swift',
      'tools/main.swift',
    );
    final outputs = await _runPushFilter(fixture, commit);
    expect(outputs['native'], 'true');
    expect(outputs['app'], 'false');
    expect(outputs['flutter'], 'false');
  });

  test('push renaming a file inside docs selects no job', () async {
    final fixture = _createRenameFixture(_filterScriptOrFail(ciYaml));
    final commit = _renameCommit(fixture, 'docs/README.md', 'docs/GUIDE.md');
    final outputs = await _runPushFilter(fixture, commit);
    expect(outputs['app'], 'false');
    expect(outputs['flutter'], 'false');
    expect(outputs['native'], 'false');
  });

  test('push without a before commit renaming a file out of the macOS app '
      'directory selects the app and flutter jobs', () async {
    final fixture = _createRenameFixture(_filterScriptOrFail(ciYaml));
    final commit = _renameCommit(
      fixture,
      'soundcore-manager/macos/Runner/AppDelegate.swift',
      'soundcore-manager/lib/moved_app_delegate.swift',
    );
    final outputs = await _runPushFilter(fixture, <String>[
      '0000000000000000000000000000000000000000',
      commit[1],
    ]);
    expect(outputs['app'], 'true');
    expect(outputs['flutter'], 'true');
    expect(outputs['native'], 'false');
  });
}
