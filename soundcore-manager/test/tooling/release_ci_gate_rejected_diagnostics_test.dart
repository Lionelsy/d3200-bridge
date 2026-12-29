// Regression tests for the diagnostics the release CI gate prints when the
// only listed run on the frozen commit is rejected because it does not belong
// to the macOS CI workflow, and when a real macOS CI candidate is rejected
// while a run from another workflow is listed before it.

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

class _GateOutcome {
  _GateOutcome(this.result, this.calls);

  final ProcessResult result;
  final List<String> calls;

  int get exitCode => result.exitCode;
  String get stdout => (result.stdout as String).toString();
  String get stderr => (result.stderr as String).toString();
}

Map<String, Object?> _entry(int id, String workflowName) => <String, Object?>{
  'databaseId': id,
  'status': 'completed',
  'conclusion': 'success',
  'headSha': _sha,
  'workflowName': workflowName,
  'event': 'push',
};

Map<String, Object?> _job(String name, String conclusion) => <String, Object?>{
  'name': name,
  'status': 'completed',
  'conclusion': conclusion,
  'databaseId': 1,
};

Map<String, Object?> _view(List<Map<String, Object?>> jobs) =>
    <String, Object?>{
      'headSha': _sha,
      'status': 'completed',
      'conclusion': 'success',
      'event': 'push',
      'jobs': jobs,
    };

Future<_GateOutcome> _runGate(
  List<Map<String, Object?>> list,
  Map<int, Map<String, Object?>> views,
) async {
  final root = Directory.systemTemp.createTempSync('ci_gate_rejected_diag_');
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
  "run list") cat "$d/list.json" ;;
  "run view") cat "$d/view_${3}.json" ;;
  *) echo "unexpected gh call: $*" >&2; exit 99 ;;
esac
''');
  final chmod = Process.runSync('chmod', <String>['755', fake.path]);
  if (chmod.exitCode != 0) {
    throw StateError('chmod failed: ${chmod.stderr}');
  }
  File('${fixtureDir.path}/list.json').writeAsStringSync(jsonEncode(list));
  views.forEach((id, view) {
    File('${fixtureDir.path}/view_$id.json')
        .writeAsStringSync(jsonEncode(view));
  });
  final result = await Process.run(
    '/bin/bash',
    <String>[
      _scriptPath,
      _sha,
      'ci.yml',
      for (final name in _requiredJobs) ...<String>['--require', name],
    ],
    workingDirectory: _repo.path,
    environment: <String, String>{
      'GH_BIN': '${binDir.path}/gh',
      'FAKE_DIR': fixtureDir.path,
      'FAKE_LOG': log.path,
      'GH_REPO': 'owner/repo',
    },
  ).timeout(const Duration(seconds: 60));
  final calls = log.existsSync() ? log.readAsLinesSync() : const <String>[];
  return _GateOutcome(result, calls);
}

void _expectRejected(_GateOutcome out, String reason) {
  expect(
    out.exitCode,
    1,
    reason: '$reason\nstdout:\n${out.stdout}\nstderr:\n${out.stderr}',
  );
  expect(out.stdout, isNot(contains('CI GATE: PASS')));
  expect(out.stdout, contains(_hint));
  expect(
    out.stdout
        .split('\n')
        .where((line) => line.trimLeft().startsWith('hint:'))
        .length,
    1,
    reason: 'expected exactly one hint line',
  );
}

void main() {
  test('the gate diagnoses a sole run from another workflow as the fallback '
      'diagnostic run and still rejects it', () async {
    final out = await _runGate(
      <Map<String, Object?>>[_entry(61, 'Some Other Workflow')],
      <int, Map<String, Object?>>{
        61: _view(<Map<String, Object?>>[
          for (final name in _requiredJobs) _job(name, 'success'),
        ]),
      },
    );

    _expectRejected(out, 'foreign workflow run');
    expect(out.stdout, contains('run=61 status=completed conclusion=success'));
    for (final name in _requiredJobs) {
      expect(out.stdout, contains('job=$name conclusion=success'));
    }
    expect(out.calls, hasLength(2));
    expect(out.calls[0], startsWith('run list '));
    expect(out.calls[1], startsWith('run view 61 '));
  });

  test('the gate diagnoses a rejected macOS CI candidate rather than a run '
      'from another workflow listed before it', () async {
    final out = await _runGate(
      <Map<String, Object?>>[
        _entry(61, 'Some Other Workflow'),
        _entry(11, 'macOS CI'),
      ],
      <int, Map<String, Object?>>{
        61: _view(<Map<String, Object?>>[
          for (final name in _requiredJobs) _job(name, 'success'),
        ]),
        11: _view(<Map<String, Object?>>[
          for (final name in _requiredJobs)
            _job(name, name == 'macOS app compile' ? 'skipped' : 'success'),
        ]),
      },
    );

    _expectRejected(out, 'rejected candidate after a foreign run');
    expect(out.stdout, contains('run=11 status=completed conclusion=success'));
    expect(out.stdout, contains('job=macOS app compile conclusion=skipped'));
    expect(
      out.stdout,
      contains('job=static hygiene and licenses conclusion=success'),
    );
    expect(out.stdout, isNot(contains('run=61')));
    expect(out.calls, hasLength(2));
    expect(out.calls[0], startsWith('run list '));
    expect(out.calls[1], startsWith('run view 11 '));
    expect(out.calls.where((c) => c.contains('run view 61 ')), isEmpty);
  });
}
