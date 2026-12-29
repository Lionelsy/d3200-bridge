// Contract tests for packaging/ci/verify-ci-runs.sh: the release gate that
// requires one completed successful macOS CI run on the frozen commit whose
// every required job concluded success.
//
// The script is driven through /bin/bash with a fake gh executable that logs
// every invocation and serves JSON fixtures from a temporary directory.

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
const String _otherSha = '89abcdef0123456789abcdef0123456789abcdef';
const List<String> _requiredJobs = <String>[
  'static hygiene and licenses',
  'flutter analyze and test',
  'bridge, engine and driver tests',
  'macOS app compile',
];
const String _hint =
    'hint: dispatch the "macOS CI" workflow via workflow_dispatch on the '
    'frozen commit so every job runs, then re-run the release workflow';

class _FakeGh {
  _FakeGh(this.root, this.binDir, this.fixtureDir, this.log);

  final Directory root;
  final Directory binDir;
  final Directory fixtureDir;
  final File log;

  List<Map<String, Object?>> _listRuns = <Map<String, Object?>>[];
  String? _listRaw;
  String? _listFailure;
  final Map<String, Map<String, Object?>> _views =
      <String, Map<String, Object?>>{};
  final Map<String, String> _viewRaw = <String, String>{};
  final Map<String, String> _viewFailures = <String, String>{};

  static _FakeGh create() {
    final root = Directory.systemTemp.createTempSync('ci_gate_fake_gh_');
    addTearDown(() {
      if (root.existsSync()) {
        root.deleteSync(recursive: true);
      }
    });
    final binDir = Directory('${root.path}/bin')..createSync();
    final fixtureDir = Directory('${root.path}/fixtures')..createSync();
    final log = File('${root.path}/gh.log');
    final fake = File('${binDir.path}/gh');
    fake.writeAsStringSync(r'''#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_GH_LOG"
dir="$FAKE_GH_DIR"
case "$1 $2" in
  "run list")
    if [ -f "$dir/list.err" ]; then
      cat "$dir/list.err" >&2
      exit 1
    fi
    cat "$dir/list.json"
    ;;
  "run view")
    if [ -f "$dir/view_${3}.err" ]; then
      cat "$dir/view_${3}.err" >&2
      exit 1
    fi
    cat "$dir/view_${3}.json"
    ;;
  *)
    echo "fake gh: unexpected invocation: $*" >&2
    exit 99
    ;;
esac
''');
    final chmod = Process.runSync('chmod', <String>['755', fake.path]);
    if (chmod.exitCode != 0) {
      throw StateError('chmod failed: ${chmod.stderr}');
    }
    return _FakeGh(root, binDir, fixtureDir, log);
  }

  void setList(List<Map<String, Object?>> runs) {
    _listRuns = runs;
    _listRaw = null;
    _listFailure = null;
  }

  void setListRaw(String rawJson) {
    _listRaw = rawJson;
    _listFailure = null;
  }

  void failList(String message) {
    _listFailure = message;
  }

  void setView(Object id, Map<String, Object?> view) {
    _views['$id'] = view;
    _viewRaw.remove('$id');
    _viewFailures.remove('$id');
  }

  void setViewRaw(Object id, String rawJson) {
    _viewRaw['$id'] = rawJson;
    _views.remove('$id');
    _viewFailures.remove('$id');
  }

  void failView(Object id, String message) {
    _viewFailures['$id'] = message;
  }

  void _materialize() {
    for (final entity in fixtureDir.listSync()) {
      entity.deleteSync(recursive: true);
    }
    if (_listFailure != null) {
      File('${fixtureDir.path}/list.err').writeAsStringSync(_listFailure!);
    }
    File('${fixtureDir.path}/list.json')
        .writeAsStringSync(_listRaw ?? jsonEncode(_listRuns));
    for (final entry in _views.entries) {
      File('${fixtureDir.path}/view_${entry.key}.json')
          .writeAsStringSync(jsonEncode(entry.value));
    }
    for (final entry in _viewRaw.entries) {
      File('${fixtureDir.path}/view_${entry.key}.json')
          .writeAsStringSync(entry.value);
    }
    for (final entry in _viewFailures.entries) {
      File('${fixtureDir.path}/view_${entry.key}.err')
          .writeAsStringSync(entry.value);
    }
  }
}

Map<String, Object?> _job(String name, String conclusion) => <String, Object?>{
  'name': name,
  'status': 'completed',
  'conclusion': conclusion,
  'databaseId': 1,
};

List<Map<String, Object?>> _allJobsSuccess() => <Map<String, Object?>>[
  for (final name in _requiredJobs) _job(name, 'success'),
];

Map<String, Object?> _runEntry(
  int id, {
  required String status,
  required String? conclusion,
  required String headSha,
}) => <String, Object?>{
  'databaseId': id,
  'status': status,
  'conclusion': conclusion,
  'headSha': headSha,
  'workflowName': 'macOS CI',
  'event': 'push',
};

Map<String, Object?> _view(
  String headSha, {
  required String status,
  required String? conclusion,
  required List<Map<String, Object?>> jobs,
}) => <String, Object?>{
  'headSha': headSha,
  'status': status,
  'conclusion': conclusion,
  'event': 'push',
  'jobs': jobs,
};

List<String> _gateArgs({
  String sha = _sha,
  String workflow = 'ci.yml',
  List<String> requires = _requiredJobs,
}) => <String>[
  sha,
  workflow,
  for (final name in requires) ...<String>['--require', name],
];

Future<ProcessResult> _bash(
  _FakeGh gh,
  List<String> args, {
  Map<String, String> env = const <String, String>{},
  String? repo = 'owner/repo',
  bool includeParentEnvironment = true,
}) async {
  gh._materialize();
  if (gh.log.existsSync()) {
    gh.log.deleteSync();
  }
  final fullEnv = <String, String>{
    'GH_BIN': '${gh.binDir.path}/gh',
    'FAKE_GH_DIR': gh.fixtureDir.path,
    'FAKE_GH_LOG': gh.log.path,
    if (repo != null) ...<String, String>{
      'GH_REPO': repo,
      'GITHUB_REPOSITORY': 'environment/ignored-repo',
    },
    ...env,
  };
  return Process.run(
    '/bin/bash',
    <String>[_scriptPath, ...args],
    workingDirectory: _repo.path,
    environment: fullEnv,
    includeParentEnvironment: includeParentEnvironment,
  ).timeout(const Duration(seconds: 60));
}

String _stdout(ProcessResult r) => (r.stdout as String).toString();

String _stderr(ProcessResult r) => (r.stderr as String).toString();

List<String> _ghCalls(_FakeGh gh) =>
    gh.log.existsSync() ? gh.log.readAsLinesSync() : const <String>[];

String? _optionValue(List<String> tokens, String option) {
  for (var i = 0; i < tokens.length; i++) {
    if (tokens[i] == option && i + 1 < tokens.length) {
      return tokens[i + 1];
    }
    if (tokens[i].startsWith('$option=')) {
      return tokens[i].substring(option.length + 1);
    }
  }
  return null;
}

Set<String> _csvFields(String value) =>
    value.split(',').map((field) => field.trim()).toSet();

void _expectNoPass(ProcessResult r) {
  expect(_stdout(r), isNot(contains('CI GATE: PASS')));
}

void _expectGateFailed(
  ProcessResult r, {
  required int runId,
  required String status,
  required String conclusion,
}) {
  expect(
    r.exitCode,
    1,
    reason: 'stdout:\n${_stdout(r)}\nstderr:\n${_stderr(r)}',
  );
  _expectNoPass(r);
  expect(
    _stdout(r),
    contains('run=$runId status=$status conclusion=$conclusion'),
  );
  expect(_stdout(r), contains(_hint));
  final hintLines = _stdout(r)
      .split('\n')
      .where((line) => line.trimLeft().startsWith('hint:'))
      .length;
  expect(hintLines, 1, reason: 'expected exactly one hint line');
}

void _expectJobLine(ProcessResult r, String jobName, String conclusion) {
  expect(_stdout(r), contains('job=$jobName conclusion=$conclusion'));
}

void _expectAllJobsMissing(ProcessResult r) {
  for (final name in _requiredJobs) {
    _expectJobLine(r, name, 'missing');
  }
}

Future<void> _expectUsageError(_FakeGh gh, List<String> args) async {
  final r = await _bash(gh, args);
  expect(
    r.exitCode,
    2,
    reason: 'stdout:\n${_stdout(r)}\nstderr:\n${_stderr(r)}',
  );
  expect(_stderr(r).trim(), isNotEmpty);
  _expectNoPass(r);
  expect(_ghCalls(gh), isEmpty, reason: 'usage errors must not call gh');
}

void main() {
  test('the gate script is an executable bash script with strict error '
      'handling', () {
    final file = File(_scriptPath);
    expect(file.existsSync(), isTrue, reason: 'missing $_scriptPath');
    final mode = file.statSync().mode;
    expect(
      mode & 0x49,
      0x49,
      reason: 'gate script must be executable (mode 755)',
    );
    final text = file.readAsStringSync();
    expect(text.split('\n').first, '#!/bin/bash');
    expect(text, contains('set -euo pipefail'));
    expect(text, contains('umask 022'));
  });

  test('the gate passes when one completed successful run has every required '
      'job green', () async {
    final gh = _FakeGh.create();
    gh.setList(<Map<String, Object?>>[
      _runEntry(
        1001,
        status: 'completed',
        conclusion: 'success',
        headSha: _sha,
      ),
    ]);
    gh.setView(
      1001,
      _view(
        _sha,
        status: 'completed',
        conclusion: 'success',
        jobs: <Map<String, Object?>>[
          _job('changed paths', 'success'),
          ..._allJobsSuccess(),
        ],
      ),
    );

    final r = await _bash(
      gh,
      _gateArgs(),
      env: const <String, String>{'GH_TOKEN': 'fixture-token-not-printed'},
    );

    expect(
      r.exitCode,
      0,
      reason: 'stdout:\n${_stdout(r)}\nstderr:\n${_stderr(r)}',
    );
    expect(_stdout(r), contains('CI GATE: PASS $_sha ci.yml run=1001'));
    expect(_stderr(r), isNot(contains('fixture-token-not-printed')));
    expect(_stdout(r), isNot(contains('fixture-token-not-printed')));
    expect(_ghCalls(gh), hasLength(2));
  });

  test('the gate passes on gh run list with the required arguments and a '
      'pinned json field set', () async {
    final gh = _FakeGh.create();
    gh.setList(<Map<String, Object?>>[
      _runEntry(
        1002,
        status: 'completed',
        conclusion: 'success',
        headSha: _sha,
      ),
    ]);
    gh.setView(
      1002,
      _view(
        _sha,
        status: 'completed',
        conclusion: 'success',
        jobs: _allJobsSuccess(),
      ),
    );

    final r = await _bash(gh, _gateArgs());
    expect(
      r.exitCode,
      0,
      reason: 'stdout:\n${_stdout(r)}\nstderr:\n${_stderr(r)}',
    );

    final calls = _ghCalls(gh);
    expect(calls, hasLength(2));
    final listTokens = calls[0].split(' ');
    expect(listTokens[0], 'run');
    expect(listTokens[1], 'list');
    expect(_optionValue(listTokens, '--repo'), 'owner/repo');
    expect(_optionValue(listTokens, '--workflow'), 'ci.yml');
    expect(_optionValue(listTokens, '--commit'), _sha);
    expect(_optionValue(listTokens, '--limit'), '100');
    final listFields = _optionValue(listTokens, '--json');
    expect(listFields, isNotNull);
    expect(
      _csvFields(listFields!),
      containsAll(<String>[
        'databaseId',
        'status',
        'conclusion',
        'headSha',
        'workflowName',
        'event',
      ]),
    );
    expect(listTokens, isNot(contains('--jq')));

    final viewTokens = calls[1].split(' ');
    expect(viewTokens[0], 'run');
    expect(viewTokens[1], 'view');
    expect(viewTokens[2], '1002');
    expect(_optionValue(viewTokens, '--repo'), 'owner/repo');
    final viewFields = _optionValue(viewTokens, '--json');
    expect(viewFields, isNotNull);
    expect(
      _csvFields(viewFields!),
      containsAll(<String>[
        'headSha',
        'status',
        'conclusion',
        'jobs',
        'event',
      ]),
    );
    expect(viewTokens, isNot(contains('--jq')));
  });

  test(
    'the gate fails when a required job is skipped by the path filter',
    () async {
      final gh = _FakeGh.create();
      gh.setList(<Map<String, Object?>>[
        _runEntry(
          2001,
          status: 'completed',
          conclusion: 'success',
          headSha: _sha,
        ),
      ]);
      gh.setView(
        2001,
        _view(
          _sha,
          status: 'completed',
          conclusion: 'success',
          jobs: <Map<String, Object?>>[
            _job('static hygiene and licenses', 'success'),
            _job('flutter analyze and test', 'success'),
            _job('bridge, engine and driver tests', 'success'),
            _job('macOS app compile', 'skipped'),
          ],
        ),
      );

      final r = await _bash(gh, _gateArgs());

      _expectGateFailed(
        r,
        runId: 2001,
        status: 'completed',
        conclusion: 'success',
      );
      _expectJobLine(r, 'macOS app compile', 'skipped');
      _expectJobLine(r, 'static hygiene and licenses', 'success');
      _expectJobLine(r, 'flutter analyze and test', 'success');
      _expectJobLine(r, 'bridge, engine and driver tests', 'success');
      final calls = _ghCalls(gh);
      expect(calls.first.split(' ').sublist(0, 2), <String>['run', 'list']);
      expect(calls.where((c) => c.startsWith('run view 2001 ')), isNotEmpty);
      expect(
        calls.where(
          (c) => c.startsWith('run view ') && !c.startsWith('run view 2001 '),
        ),
        isEmpty,
      );
    },
  );

  test('the gate fails and prints the job conclusions of the first completed '
      'run when a required job failed', () async {
    final gh = _FakeGh.create();
    gh.setList(<Map<String, Object?>>[
      _runEntry(
        3001,
        status: 'completed',
        conclusion: 'failure',
        headSha: _sha,
      ),
    ]);
    gh.setView(
      3001,
      _view(
        _sha,
        status: 'completed',
        conclusion: 'failure',
        jobs: <Map<String, Object?>>[
          _job('static hygiene and licenses', 'success'),
          _job('flutter analyze and test', 'success'),
          _job('bridge, engine and driver tests', 'failure'),
          _job('macOS app compile', 'success'),
        ],
      ),
    );

    final r = await _bash(gh, _gateArgs());

    _expectGateFailed(
      r,
      runId: 3001,
      status: 'completed',
      conclusion: 'failure',
    );
    _expectJobLine(r, 'bridge, engine and driver tests', 'failure');
    _expectJobLine(r, 'macOS app compile', 'success');
    _expectJobLine(r, 'static hygiene and licenses', 'success');
    _expectJobLine(r, 'flutter analyze and test', 'success');
    final viewCalls = _ghCalls(gh)
        .where((c) => c.startsWith('run view '))
        .toList();
    expect(viewCalls, hasLength(1));
    expect(viewCalls.single, startsWith('run view 3001 '));
  });

  test('the gate reports a required job that is absent from a successful run '
      'as missing', () async {
    final gh = _FakeGh.create();
    gh.setList(<Map<String, Object?>>[
      _runEntry(
        4001,
        status: 'completed',
        conclusion: 'success',
        headSha: _sha,
      ),
    ]);
    gh.setView(
      4001,
      _view(
        _sha,
        status: 'completed',
        conclusion: 'success',
        jobs: <Map<String, Object?>>[
          _job('static hygiene and licenses', 'success'),
          _job('flutter analyze and test', 'success'),
          _job('bridge, engine and driver tests', 'success'),
        ],
      ),
    );

    final r = await _bash(gh, _gateArgs());

    _expectGateFailed(
      r,
      runId: 4001,
      status: 'completed',
      conclusion: 'success',
    );
    _expectJobLine(r, 'macOS app compile', 'missing');
    _expectJobLine(r, 'static hygiene and licenses', 'success');
    _expectJobLine(r, 'flutter analyze and test', 'success');
    _expectJobLine(r, 'bridge, engine and driver tests', 'success');
  });

  test('the gate fails when a required job name appears twice and one '
      'occurrence is skipped', () async {
    final gh = _FakeGh.create();
    gh.setList(<Map<String, Object?>>[
      _runEntry(
        5001,
        status: 'completed',
        conclusion: 'success',
        headSha: _sha,
      ),
    ]);
    gh.setView(
      5001,
      _view(
        _sha,
        status: 'completed',
        conclusion: 'success',
        jobs: <Map<String, Object?>>[
          _job('static hygiene and licenses', 'success'),
          _job('flutter analyze and test', 'success'),
          _job('bridge, engine and driver tests', 'success'),
          _job('macOS app compile', 'success'),
          _job('static hygiene and licenses', 'skipped'),
        ],
      ),
    );

    final r = await _bash(gh, _gateArgs());

    _expectGateFailed(
      r,
      runId: 5001,
      status: 'completed',
      conclusion: 'success',
    );
    _expectJobLine(r, 'static hygiene and licenses', 'skipped');
    _expectJobLine(r, 'macOS app compile', 'success');
  });

  test('the gate rejects a candidate whose run view reports a different '
      'head sha', () async {
    final gh = _FakeGh.create();
    gh.setList(<Map<String, Object?>>[
      _runEntry(
        6001,
        status: 'completed',
        conclusion: 'success',
        headSha: _sha,
      ),
    ]);
    gh.setView(
      6001,
      _view(
        _otherSha,
        status: 'completed',
        conclusion: 'success',
        jobs: _allJobsSuccess(),
      ),
    );

    final r = await _bash(gh, _gateArgs());

    _expectGateFailed(
      r,
      runId: 6001,
      status: 'completed',
      conclusion: 'success',
    );
    for (final name in _requiredJobs) {
      _expectJobLine(r, name, 'success');
    }
    expect(
      _ghCalls(gh).where((c) => c.startsWith('run view 6001 ')),
      hasLength(1),
    );
  });

  test('the gate fails without viewing runs when only another commit has a '
      'completed successful run', () async {
    final gh = _FakeGh.create();
    gh.setList(<Map<String, Object?>>[
      _runEntry(
        7001,
        status: 'completed',
        conclusion: 'success',
        headSha: _otherSha,
      ),
    ]);

    final r = await _bash(gh, _gateArgs());

    _expectGateFailed(
      r,
      runId: 7001,
      status: 'completed',
      conclusion: 'success',
    );
    _expectAllJobsMissing(r);
    final calls = _ghCalls(gh);
    expect(calls, hasLength(1));
    expect(calls.single, startsWith('run list '));
  });

  test('the gate reports an in-progress run as not completed without viewing '
      'it', () async {
    final gh = _FakeGh.create();
    gh.setList(<Map<String, Object?>>[
      _runEntry(8001, status: 'in_progress', conclusion: null, headSha: _sha),
    ]);

    final r = await _bash(gh, _gateArgs());

    _expectGateFailed(
      r,
      runId: 8001,
      status: 'in_progress',
      conclusion: 'none',
    );
    _expectAllJobsMissing(r);
    final calls = _ghCalls(gh);
    expect(calls, hasLength(1));
    expect(calls.single, startsWith('run list '));
  });

  test(
    'the gate fails with diagnostics from the view of a cancelled run',
    () async {
      final gh = _FakeGh.create();
      gh.setList(<Map<String, Object?>>[
        _runEntry(
          9001,
          status: 'completed',
          conclusion: 'cancelled',
          headSha: _sha,
        ),
      ]);
      gh.setView(
        9001,
        _view(
          _sha,
          status: 'completed',
          conclusion: 'cancelled',
          jobs: <Map<String, Object?>>[
            _job('static hygiene and licenses', 'success'),
            _job('flutter analyze and test', 'success'),
            _job('bridge, engine and driver tests', 'cancelled'),
            _job('macOS app compile', 'skipped'),
          ],
        ),
      );

      final r = await _bash(gh, _gateArgs());

      _expectGateFailed(
        r,
        runId: 9001,
        status: 'completed',
        conclusion: 'cancelled',
      );
      _expectJobLine(r, 'bridge, engine and driver tests', 'cancelled');
      _expectJobLine(r, 'macOS app compile', 'skipped');
      _expectJobLine(r, 'static hygiene and licenses', 'success');
      expect(
        _ghCalls(gh).where((c) => c.startsWith('run view 9001 ')),
        hasLength(1),
      );
    },
  );

  test('the gate fails with run none and every job missing when no run is '
      'listed', () async {
    final gh = _FakeGh.create();
    gh.setList(const <Map<String, Object?>>[]);

    final r = await _bash(gh, _gateArgs());

    expect(
      r.exitCode,
      1,
      reason: 'stdout:\n${_stdout(r)}\nstderr:\n${_stderr(r)}',
    );
    _expectNoPass(r);
    expect(_stdout(r), contains('run=none'));
    _expectAllJobsMissing(r);
    expect(_stdout(r), contains(_hint));
    final calls = _ghCalls(gh);
    expect(calls, hasLength(1));
    expect(calls.single, startsWith('run list '));
  });

  test('the gate accepts a later full successful run after a path-filtered '
      'run skipped a required job', () async {
    final gh = _FakeGh.create();
    gh.setList(<Map<String, Object?>>[
      _runEntry(
        1101,
        status: 'completed',
        conclusion: 'success',
        headSha: _sha,
      ),
      _runEntry(
        1102,
        status: 'completed',
        conclusion: 'success',
        headSha: _sha,
      ),
    ]);
    gh.setView(
      1101,
      _view(
        _sha,
        status: 'completed',
        conclusion: 'success',
        jobs: <Map<String, Object?>>[
          _job('static hygiene and licenses', 'success'),
          _job('flutter analyze and test', 'success'),
          _job('bridge, engine and driver tests', 'skipped'),
          _job('macOS app compile', 'skipped'),
        ],
      ),
    );
    gh.setView(
      1102,
      _view(
        _sha,
        status: 'completed',
        conclusion: 'success',
        jobs: _allJobsSuccess(),
      ),
    );

    final r = await _bash(gh, _gateArgs());

    expect(
      r.exitCode,
      0,
      reason: 'stdout:\n${_stdout(r)}\nstderr:\n${_stderr(r)}',
    );
    expect(_stdout(r), contains('CI GATE: PASS $_sha ci.yml run=1102'));
    expect(
      RegExp(r'CI GATE: PASS[^\n]*run=1101').hasMatch(_stdout(r)),
      isFalse,
    );
    final calls = _ghCalls(gh);
    expect(calls, hasLength(3));
    expect(calls[0], startsWith('run list '));
    expect(calls[1], startsWith('run view 1101 '));
    expect(calls[2], startsWith('run view 1102 '));
  });

  test('the gate normalises a workflow path argument to its basename for gh '
      'run list', () async {
    final gh = _FakeGh.create();
    gh.setList(<Map<String, Object?>>[
      _runEntry(
        1201,
        status: 'completed',
        conclusion: 'success',
        headSha: _sha,
      ),
    ]);
    gh.setView(
      1201,
      _view(
        _sha,
        status: 'completed',
        conclusion: 'success',
        jobs: _allJobsSuccess(),
      ),
    );

    final r = await _bash(gh, _gateArgs(workflow: 'packaging/ci/ci.yml'));

    expect(
      r.exitCode,
      0,
      reason: 'stdout:\n${_stdout(r)}\nstderr:\n${_stderr(r)}',
    );
    expect(_stdout(r), contains('CI GATE: PASS $_sha ci.yml run=1201'));
    final listCall = _ghCalls(gh).first;
    expect(_optionValue(listCall.split(' '), '--workflow'), 'ci.yml');
    expect(listCall, isNot(contains('packaging/ci/ci.yml')));
  });

  test(
    'the gate falls back to GITHUB_REPOSITORY when GH_REPO is unset',
    () async {
      final gh = _FakeGh.create();
      gh.setList(<Map<String, Object?>>[
        _runEntry(
          1301,
          status: 'completed',
          conclusion: 'success',
          headSha: _sha,
        ),
      ]);
      gh.setView(
        1301,
        _view(
          _sha,
          status: 'completed',
          conclusion: 'success',
          jobs: _allJobsSuccess(),
        ),
      );

      final r = await _bash(
        gh,
        _gateArgs(),
        repo: null,
        env: const <String, String>{'GITHUB_REPOSITORY': 'fallback/repo'},
      );

      expect(
        r.exitCode,
        0,
        reason: 'stdout:\n${_stdout(r)}\nstderr:\n${_stderr(r)}',
      );
      final listCall = _ghCalls(gh).first;
      expect(_optionValue(listCall.split(' '), '--repo'), 'fallback/repo');
    },
  );

  test('the gate fails with a stderr message and no pass marker when gh run '
      'list fails', () async {
    final gh = _FakeGh.create();
    gh.failList('list api failure\n');

    final r = await _bash(gh, _gateArgs());

    expect(
      r.exitCode,
      1,
      reason: 'stdout:\n${_stdout(r)}\nstderr:\n${_stderr(r)}',
    );
    expect(_stderr(r).trim(), isNotEmpty);
    _expectNoPass(r);
    expect(_ghCalls(gh), hasLength(1));
  });

  test('the gate fails with a stderr message and no pass marker when gh run '
      'view fails', () async {
    final gh = _FakeGh.create();
    gh.setList(<Map<String, Object?>>[
      _runEntry(
        1401,
        status: 'completed',
        conclusion: 'success',
        headSha: _sha,
      ),
    ]);
    gh.failView(1401, 'view api failure\n');

    final r = await _bash(gh, _gateArgs());

    expect(
      r.exitCode,
      1,
      reason: 'stdout:\n${_stdout(r)}\nstderr:\n${_stderr(r)}',
    );
    expect(_stderr(r).trim(), isNotEmpty);
    _expectNoPass(r);
    final calls = _ghCalls(gh);
    expect(calls, hasLength(2));
    expect(calls[1], startsWith('run view 1401 '));
  });

  test('the gate fails with a stderr message and no pass marker when gh run '
      'list returns malformed JSON', () async {
    final gh = _FakeGh.create();
    gh.setListRaw('not-json{');

    final r = await _bash(gh, _gateArgs());

    expect(
      r.exitCode,
      1,
      reason: 'stdout:\n${_stdout(r)}\nstderr:\n${_stderr(r)}',
    );
    expect(_stderr(r).trim(), isNotEmpty);
    _expectNoPass(r);
    expect(_ghCalls(gh), hasLength(1));
  });

  test('the gate fails with a stderr message and no pass marker when gh run '
      'view returns malformed JSON', () async {
    final gh = _FakeGh.create();
    gh.setList(<Map<String, Object?>>[
      _runEntry(
        1402,
        status: 'completed',
        conclusion: 'success',
        headSha: _sha,
      ),
    ]);
    gh.setViewRaw(1402, '{"jobs": [');

    final r = await _bash(gh, _gateArgs());

    expect(
      r.exitCode,
      1,
      reason: 'stdout:\n${_stdout(r)}\nstderr:\n${_stderr(r)}',
    );
    expect(_stderr(r).trim(), isNotEmpty);
    _expectNoPass(r);
    final calls = _ghCalls(gh);
    expect(calls, hasLength(2));
    expect(calls[1], startsWith('run view 1402 '));
  });

  test('the gate fails with a stderr message and no pass marker when the '
      'JSON parser binary is missing', () async {
    final gh = _FakeGh.create();
    gh.setList(<Map<String, Object?>>[
      _runEntry(
        1403,
        status: 'completed',
        conclusion: 'success',
        headSha: _sha,
      ),
    ]);

    final r = await _bash(
      gh,
      _gateArgs(),
      env: <String, String>{'PYTHON_BIN': '${gh.root.path}/no-such-python'},
    );

    expect(
      r.exitCode,
      1,
      reason: 'stdout:\n${_stdout(r)}\nstderr:\n${_stderr(r)}',
    );
    expect(_stderr(r).trim(), isNotEmpty);
    _expectNoPass(r);
  });

  test('the gate fails with a stderr message and no pass marker when gh is '
      'missing', () async {
    final gh = _FakeGh.create();
    gh.setList(<Map<String, Object?>>[
      _runEntry(
        1404,
        status: 'completed',
        conclusion: 'success',
        headSha: _sha,
      ),
    ]);

    final r = await _bash(
      gh,
      _gateArgs(),
      env: <String, String>{'GH_BIN': '${gh.root.path}/no-such-gh'},
    );

    expect(
      r.exitCode,
      1,
      reason: 'stdout:\n${_stdout(r)}\nstderr:\n${_stderr(r)}',
    );
    expect(_stderr(r).trim(), isNotEmpty);
    _expectNoPass(r);
  });

  test('the gate fails with a stderr message and no pass marker when no '
      'repository environment variable is set', () async {
    final gh = _FakeGh.create();
    gh.setList(<Map<String, Object?>>[
      _runEntry(
        1405,
        status: 'completed',
        conclusion: 'success',
        headSha: _sha,
      ),
    ]);

    final r = await _bash(
      gh,
      _gateArgs(),
      repo: null,
      includeParentEnvironment: false,
      env: const <String, String>{'PATH': '/usr/bin:/bin:/usr/sbin:/sbin'},
    );

    expect(
      r.exitCode,
      1,
      reason: 'stdout:\n${_stdout(r)}\nstderr:\n${_stderr(r)}',
    );
    expect(_stderr(r).trim(), isNotEmpty);
    _expectNoPass(r);
    expect(_ghCalls(gh), isEmpty);
  });

  test('the gate rejects a source sha that is not 40 lowercase hex characters '
      'with exit code 2', () async {
    final gh = _FakeGh.create();
    for (final badSha in <String>[
      'not-a-sha',
      _sha.toUpperCase(),
      _sha.substring(0, 39),
      '${_sha}0',
    ]) {
      await _expectUsageError(gh, <String>[
        badSha,
        'ci.yml',
        '--require',
        'job-a',
      ]);
    }
  });

  test('the gate rejects a source sha argument containing a newline with exit '
      'code 2', () async {
    final gh = _FakeGh.create();
    for (final badSha in <String>[
      '$_sha\n',
      '$_sha\r',
      '${_sha.substring(0, 20)}\n${_sha.substring(20)}',
    ]) {
      await _expectUsageError(gh, <String>[
        badSha,
        'ci.yml',
        '--require',
        'job-a',
      ]);
    }
  });

  test(
    'the gate rejects a call without any --require job with exit code 2',
    () async {
      final gh = _FakeGh.create();
      await _expectUsageError(gh, <String>[_sha, 'ci.yml']);
    },
  );

  test(
    'the gate rejects an empty --require job name with exit code 2',
    () async {
      final gh = _FakeGh.create();
      await _expectUsageError(gh, <String>[_sha, 'ci.yml', '--require', '']);
    },
  );

  test(
    'the gate rejects a --require option without a value with exit code 2',
    () async {
      final gh = _FakeGh.create();
      await _expectUsageError(gh, <String>[_sha, 'ci.yml', '--require']);
    },
  );

  test('the gate rejects an unknown option with exit code 2', () async {
    final gh = _FakeGh.create();
    await _expectUsageError(gh, <String>[
      _sha,
      'ci.yml',
      '--require',
      'job-a',
      '--unknown-option',
    ]);
  });

  test(
    'the gate rejects a missing workflow argument with exit code 2',
    () async {
      final gh = _FakeGh.create();
      await _expectUsageError(gh, <String>[_sha]);
    },
  );

  test(
    'the gate rejects extra positional arguments with exit code 2',
    () async {
      final gh = _FakeGh.create();
      await _expectUsageError(gh, <String>[
        _sha,
        'ci.yml',
        'extra-positional',
        '--require',
        'job-a',
      ]);
    },
  );

  test(
    'the gate rejects an empty workflow argument with exit code 2',
    () async {
      final gh = _FakeGh.create();
      await _expectUsageError(gh, <String>[_sha, '', '--require', 'job-a']);
    },
  );
}
