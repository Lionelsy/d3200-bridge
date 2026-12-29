// Additional contract tests for the diagnostics and JSON handling of the
// release CI gate script. They pin the remaining clauses of the gate contract:
// diagnostic argument order, null conclusions, duplicate job names, candidate
// order, malformed JSON shapes, non-integer run ids, a failing parser and the
// single-line workflow argument.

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
const String _hint =
    'hint: dispatch the "macOS CI" workflow via workflow_dispatch on the '
    'frozen commit so every job runs, then re-run the release workflow';
const List<String> _requiredJobs = <String>[
  'static hygiene and licenses',
  'flutter analyze and test',
  'bridge, engine and driver tests',
  'macOS app compile',
];

class _Outcome {
  _Outcome(this.result, this.calls);

  final ProcessResult result;
  final List<String> calls;

  int get exitCode => result.exitCode;
  String get stdout => (result.stdout as String).toString();
  String get stderr => (result.stderr as String).toString();
}

Map<String, Object?> _entry(
  int id, {
  String status = 'completed',
  String? conclusion = 'success',
  String headSha = _sha,
}) => <String, Object?>{
  'databaseId': id,
  'status': status,
  'conclusion': conclusion,
  'headSha': headSha,
  'workflowName': 'macOS CI',
  'event': 'push',
};

Map<String, Object?> _job(String name, String? conclusion) => <String, Object?>{
  'name': name,
  'status': 'completed',
  'conclusion': conclusion,
  'databaseId': 1,
};

Map<String, Object?> _view(
  List<Map<String, Object?>> jobs, {
  String status = 'completed',
  String? conclusion = 'success',
}) => <String, Object?>{
  'headSha': _sha,
  'status': status,
  'conclusion': conclusion,
  'event': 'push',
  'jobs': jobs,
};

void _expectNoPass(_Outcome out) {
  expect(out.stdout, isNot(contains('CI GATE: PASS')));
}

void _expectGateFailure(_Outcome out) {
  expect(
    out.exitCode,
    1,
    reason: 'stdout:\n${out.stdout}\nstderr:\n${out.stderr}',
  );
  _expectNoPass(out);
  expect(out.stdout, contains(_hint));
}

Future<_Outcome> _runGate({
  List<Map<String, Object?>> list = const <Map<String, Object?>>[],
  String? listRaw,
  Map<Object, Object> views = const <Object, Object>{},
  Map<Object, String> viewRaw = const <Object, String>{},
  Map<Object, String> viewErrors = const <Object, String>{},
  List<String> requires = _requiredJobs,
  String workflow = 'ci.yml',
  Map<String, String> env = const <String, String>{},
}) async {
  final root = Directory.systemTemp.createTempSync('ci_gate_diag_');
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
d="$FAKE_DIR"
case "$1 $2" in
  "run list")
    if [ -f "$d/list.err" ]; then cat "$d/list.err" >&2; exit 1; fi
    cat "$d/list.json" ;;
  "run view")
    if [ -f "$d/view_${3}.err" ]; then cat "$d/view_${3}.err" >&2; exit 1; fi
    [ -f "$d/view_${3}.json" ] || { echo "missing view ${3}" >&2; exit 1; }
    cat "$d/view_${3}.json" ;;
  *)
    echo "unexpected invocation: $*" >&2
    exit 99
    ;;
esac
''');
  final chmod = Process.runSync('chmod', <String>['755', fake.path]);
  if (chmod.exitCode != 0) {
    throw StateError('chmod failed: ${chmod.stderr}');
  }
  File('${fixtureDir.path}/list.json')
      .writeAsStringSync(listRaw ?? jsonEncode(list));
  for (final entry in views.entries) {
    File('${fixtureDir.path}/view_${entry.key}.json')
        .writeAsStringSync(jsonEncode(entry.value));
  }
  for (final entry in viewRaw.entries) {
    File('${fixtureDir.path}/view_${entry.key}.json')
        .writeAsStringSync(entry.value);
  }
  for (final entry in viewErrors.entries) {
    File('${fixtureDir.path}/view_${entry.key}.err')
        .writeAsStringSync(entry.value);
  }
  final result = await Process.run(
    '/bin/bash',
    <String>[
      _scriptPath,
      _sha,
      workflow,
      for (final name in requires) ...<String>['--require', name],
    ],
    workingDirectory: _repo.path,
    environment: <String, String>{
      'GH_BIN': '${binDir.path}/gh',
      'FAKE_DIR': fixtureDir.path,
      'FAKE_LOG': log.path,
      'GH_REPO': 'owner/repo',
      ...env,
    },
  ).timeout(const Duration(seconds: 60));
  final calls = log.existsSync() ? log.readAsLinesSync() : const <String>[];
  return _Outcome(result, calls);
}

void main() {
  test('the gate lists diagnostic job conclusions in --require argument '
      'order', () async {
    final out = await _runGate(
      list: <Map<String, Object?>>[_entry(101)],
      views: <Object, Object>{
        101: _view(<Map<String, Object?>>[
          _job('alpha', 'skipped'),
          _job('beta', 'success'),
        ]),
      },
      requires: const <String>['beta', 'alpha'],
    );

    _expectGateFailure(out);
    final beta = out.stdout.indexOf('job=beta conclusion=success');
    final alpha = out.stdout.indexOf('job=alpha conclusion=skipped');
    expect(beta, greaterThanOrEqualTo(0));
    expect(alpha, greaterThan(beta));
  });

  test(
    'the gate reports a required job with a null conclusion as none',
    () async {
      final out = await _runGate(
        list: <Map<String, Object?>>[_entry(102)],
        views: <Object, Object>{
          102: _view(<Map<String, Object?>>[
            _job('alpha', null),
            _job('beta', 'success'),
          ]),
        },
        requires: const <String>['alpha', 'beta'],
      );

      _expectGateFailure(out);
      expect(out.stdout, contains('job=alpha conclusion=none'));
      expect(out.stdout, contains('job=beta conclusion=success'));
    },
  );

  test('the gate reports the first non-success occurrence of a duplicated job '
      'name', () async {
    final out = await _runGate(
      list: <Map<String, Object?>>[_entry(103)],
      views: <Object, Object>{
        103: _view(<Map<String, Object?>>[
          _job('alpha', 'success'),
          _job('alpha', 'failure'),
          _job('alpha', 'skipped'),
          _job('beta', 'success'),
        ]),
      },
      requires: const <String>['alpha', 'beta'],
    );

    _expectGateFailure(out);
    expect(out.stdout, contains('job=alpha conclusion=failure'));
    expect(out.stdout, contains('job=beta conclusion=success'));
  });

  test('the gate stops at the first qualifying candidate and views no later '
      'run', () async {
    final allGreen = _view(<Map<String, Object?>>[
      for (final name in _requiredJobs) _job(name, 'success'),
    ]);
    final out = await _runGate(
      list: <Map<String, Object?>>[_entry(201), _entry(202)],
      views: <Object, Object>{201: allGreen, 202: allGreen},
    );

    expect(
      out.exitCode,
      0,
      reason: 'stdout:\n${out.stdout}\nstderr:\n${out.stderr}',
    );
    expect(out.stdout, contains('CI GATE: PASS $_sha ci.yml run=201'));
    expect(out.calls, hasLength(2));
    expect(out.calls[0], startsWith('run list '));
    expect(out.calls[1], startsWith('run view 201 '));
    expect(out.calls.where((c) => c.contains('run view 202 ')), isEmpty);
  });

  test('the gate diagnoses the first viewed candidate when every candidate '
      'fails', () async {
    final out = await _runGate(
      list: <Map<String, Object?>>[_entry(301), _entry(302)],
      views: <Object, Object>{
        301: _view(<Map<String, Object?>>[
          _job('alpha', 'skipped'),
          _job('beta', 'success'),
        ]),
        302: _view(<Map<String, Object?>>[
          _job('alpha', 'success'),
          _job('beta', 'skipped'),
        ]),
      },
      requires: const <String>['alpha', 'beta'],
    );

    _expectGateFailure(out);
    expect(out.stdout, contains('run=301 status=completed conclusion=success'));
    expect(out.stdout, contains('job=alpha conclusion=skipped'));
    expect(out.stdout, contains('job=beta conclusion=success'));
    expect(out.calls, hasLength(3));
    expect(out.calls[1], startsWith('run view 301 '));
    expect(out.calls[2], startsWith('run view 302 '));
  });

  test('the gate fails with stderr and no pass marker when the diagnostic '
      'fallback view fails', () async {
    final out = await _runGate(
      list: <Map<String, Object?>>[_entry(401, conclusion: 'failure')],
      viewErrors: const <Object, String>{401: 'view api failure\n'},
      requires: const <String>['alpha'],
    );

    expect(
      out.exitCode,
      1,
      reason: 'stdout:\n${out.stdout}\nstderr:\n${out.stderr}',
    );
    _expectNoPass(out);
    expect(out.stderr.trim(), isNotEmpty);
    expect(out.stdout, isNot(contains('run=')));
  });

  test('the gate reports a null conclusion of a completed diagnostic view as '
      'none', () async {
    final out = await _runGate(
      list: <Map<String, Object?>>[_entry(501, conclusion: null)],
      views: <Object, Object>{
        501: _view(<Map<String, Object?>>[
          _job('alpha', 'success'),
          _job('beta', 'success'),
        ], conclusion: null),
      },
      requires: const <String>['alpha', 'beta'],
    );

    _expectGateFailure(out);
    expect(out.stdout, contains('run=501 status=completed conclusion=none'));
    expect(out.stdout, contains('job=alpha conclusion=success'));
    expect(out.stdout, contains('job=beta conclusion=success'));
  });

  test('the gate rejects malformed list and view JSON shapes with stderr and '
      'no pass marker', () async {
    for (final rawList in <String>['', '{}', 'null', '["x"]']) {
      final out = await _runGate(
        listRaw: rawList,
        requires: const <String>['a'],
      );
      expect(
        out.exitCode,
        1,
        reason: 'list=$rawList stdout:\n${out.stdout}\nstderr:\n${out.stderr}',
      );
      _expectNoPass(out);
      expect(out.stderr.trim(), isNotEmpty, reason: 'list=$rawList');
    }
    final goodList = <Map<String, Object?>>[_entry(601)];
    for (final rawView in <String>[
      '[]',
      'null',
      '{"headSha": "$_sha", "status": "completed", "conclusion": "success"}',
      '{"headSha": "$_sha", "status": "completed", "conclusion": "success", '
          '"jobs": ["x"]}',
    ]) {
      final out = await _runGate(
        list: goodList,
        viewRaw: <Object, String>{601: rawView},
        requires: const <String>['a'],
      );
      expect(
        out.exitCode,
        1,
        reason: 'view=$rawView stdout:\n${out.stdout}\nstderr:\n${out.stderr}',
      );
      _expectNoPass(out);
      expect(out.stderr.trim(), isNotEmpty, reason: 'view=$rawView');
    }
  });

  test('the gate rejects a databaseId that is not a JSON integer', () async {
    for (final badId in <Object>['601', 601.5, true]) {
      final rawList = jsonEncode(<Map<String, Object?>>[
        <String, Object?>{
          'databaseId': badId,
          'status': 'completed',
          'conclusion': 'success',
          'headSha': _sha,
          'workflowName': 'macOS CI',
        },
      ]);
      final out = await _runGate(
        listRaw: rawList,
        requires: const <String>['a'],
      );
      expect(
        out.exitCode,
        1,
        reason: 'id=$badId stdout:\n${out.stdout}\nstderr:\n${out.stderr}',
      );
      _expectNoPass(out);
      expect(out.stderr.trim(), isNotEmpty, reason: 'id=$badId');
    }
  });

  test('the gate fails with stderr and no pass marker when the JSON parser '
      'exits nonzero', () async {
    final out = await _runGate(
      list: <Map<String, Object?>>[_entry(701)],
      requires: const <String>['a'],
      env: const <String, String>{'PYTHON_BIN': '/usr/bin/false'},
    );

    expect(
      out.exitCode,
      1,
      reason: 'stdout:\n${out.stdout}\nstderr:\n${out.stderr}',
    );
    _expectNoPass(out);
    expect(out.stderr.trim(), isNotEmpty);
  });

  test('the gate rejects a workflow argument containing a newline with exit '
      'code 2', () async {
    final out = await _runGate(
      list: <Map<String, Object?>>[_entry(801)],
      workflow: 'ci.yml\n',
      requires: const <String>['a'],
    );

    expect(
      out.exitCode,
      2,
      reason: 'stdout:\n${out.stdout}\nstderr:\n${out.stderr}',
    );
    _expectNoPass(out);
    expect(out.stderr.trim(), isNotEmpty);
    expect(out.calls, isEmpty);
  });
}
