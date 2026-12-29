// Regression tests for the release CI gate: a successful run counts only when
// it is a macOS CI run, so a listed run from another workflow with the same
// job names must never satisfy the gate.

import 'dart:convert';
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

final Directory _repo = _repoRoot();
final String _scriptPath = '${_repo.path}/packaging/ci/verify-ci-runs.sh';

const String _sha = '0123456789abcdef0123456789abcdef01234567';
const String _workflowName = 'macOS CI';
const List<String> _requiredJobs = <String>[
  'static hygiene and licenses',
  'flutter analyze and test',
  'bridge, engine and driver tests',
  'macOS app compile',
];

class _GateRun {
  _GateRun(this.root, this.fixtureDir, this.binDir, this.log);

  final Directory root;
  final Directory fixtureDir;
  final Directory binDir;
  final File log;
}

_GateRun _prepare(List<Map<String, Object?>> list, Map<String, Object?> view) {
  final root = Directory.systemTemp.createTempSync('ci_gate_workflow_');
  addTearDown(() {
    if (root.existsSync()) {
      root.deleteSync(recursive: true);
    }
  });
  final fixtureDir = Directory('${root.path}/fixtures')..createSync();
  final binDir = Directory('${root.path}/bin')..createSync();
  final log = File('${root.path}/gh.log');
  final fake = File('${binDir.path}/gh');
  fake.writeAsStringSync(r'''#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_LOG"
case "$1 $2" in
  "run list") cat "$FAKE_DIR/list.json" ;;
  "run view") cat "$FAKE_DIR/view.json" ;;
  *) exit 99 ;;
esac
''');
  final chmod = Process.runSync('chmod', <String>['755', fake.path]);
  if (chmod.exitCode != 0) {
    throw StateError('chmod failed: ${chmod.stderr}');
  }
  File('${fixtureDir.path}/list.json').writeAsStringSync(jsonEncode(list));
  File('${fixtureDir.path}/view.json').writeAsStringSync(jsonEncode(view));
  return _GateRun(root, fixtureDir, binDir, log);
}

Map<String, Object?> _listEntry({Object? workflowName = _workflowName}) {
  final entry = <String, Object?>{
    'databaseId': 4242,
    'status': 'completed',
    'conclusion': 'success',
    'headSha': _sha,
    'event': 'push',
  };
  if (workflowName != null) {
    entry['workflowName'] = workflowName;
  }
  return entry;
}

Map<String, Object?> _allGreenView() => <String, Object?>{
  'headSha': _sha,
  'status': 'completed',
  'conclusion': 'success',
  'event': 'push',
  'jobs': <Map<String, Object?>>[
    for (final name in _requiredJobs)
      <String, Object?>{
        'name': name,
        'status': 'completed',
        'conclusion': 'success',
        'databaseId': 1,
      },
  ],
};

Future<ProcessResult> _runGate(_GateRun run) {
  return Process.run(
    '/bin/bash',
    <String>[
      _scriptPath,
      _sha,
      'ci.yml',
      for (final name in _requiredJobs) ...<String>['--require', name],
    ],
    workingDirectory: _repo.path,
    environment: <String, String>{
      'GH_BIN': '${run.binDir.path}/gh',
      'FAKE_DIR': run.fixtureDir.path,
      'FAKE_LOG': run.log.path,
      'GH_REPO': 'owner/repo',
    },
  ).timeout(const Duration(seconds: 60));
}

String _stdout(ProcessResult r) => (r.stdout as String).toString();

void main() {
  test('the gate rejects a completed successful run from another workflow with '
      'the same job names', () async {
    final run = _prepare(<Map<String, Object?>>[
      _listEntry(workflowName: 'Some Other Workflow'),
    ], _allGreenView());

    final r = await _runGate(run);

    expect(
      r.exitCode,
      1,
      reason: 'stdout:\n${_stdout(r)}\nstderr:\n${r.stderr}',
    );
    expect(_stdout(r), isNot(contains('CI GATE: PASS')));
  });

  test('the gate rejects a listed run that carries no workflow name', () async {
    final run = _prepare(<Map<String, Object?>>[
      _listEntry(workflowName: null),
    ], _allGreenView());

    final r = await _runGate(run);

    expect(
      r.exitCode,
      1,
      reason: 'stdout:\n${_stdout(r)}\nstderr:\n${r.stderr}',
    );
    expect(_stdout(r), isNot(contains('CI GATE: PASS')));
  });

  test(
    'the gate still passes the same run from the macOS CI workflow',
    () async {
      final run = _prepare(<Map<String, Object?>>[
        _listEntry(),
      ], _allGreenView());

      final r = await _runGate(run);

      expect(
        r.exitCode,
        0,
        reason: 'stdout:\n${_stdout(r)}\nstderr:\n${r.stderr}',
      );
      expect(_stdout(r), contains('CI GATE: PASS $_sha ci.yml run=4242'));
    },
  );

  test('ci.yml declares the macOS CI workflow name', () {
    final ciYaml = File('${_repo.path}/.github/workflows/ci.yml')
        .readAsStringSync();
    final match = RegExp(
      r'^name:\s*(.+?)\s*$',
      multiLine: true,
    ).firstMatch(ciYaml);
    expect(match, isNotNull, reason: 'ci.yml must declare a top-level name');
    expect(
      match!.group(1)!.replaceAll(RegExp(r'''^['"]|['"]$'''), ''),
      _workflowName,
    );
  });
}
