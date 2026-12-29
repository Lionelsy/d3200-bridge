// Regression tests for the run event check of the release CI gate: only a
// run triggered by push or workflow_dispatch tests exactly the frozen commit,
// while a pull_request run tests the merge with the base branch and must
// never satisfy the gate.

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

Map<String, Object?> _entry(int id, {Object? event = 'push'}) {
  final entry = <String, Object?>{
    'databaseId': id,
    'status': 'completed',
    'conclusion': 'success',
    'headSha': _sha,
    'workflowName': 'macOS CI',
  };
  if (event != null) {
    entry['event'] = event;
  }
  return entry;
}

List<Map<String, Object?>> _allJobsSuccess() => <Map<String, Object?>>[
  for (final name in _requiredJobs)
    <String, Object?>{
      'name': name,
      'status': 'completed',
      'conclusion': 'success',
      'databaseId': 1,
    },
];

Map<String, Object?> _view({Object? event = 'push'}) {
  final view = <String, Object?>{
    'headSha': _sha,
    'status': 'completed',
    'conclusion': 'success',
    'jobs': _allJobsSuccess(),
  };
  if (event != null) {
    view['event'] = event;
  }
  return view;
}

Future<_GateOutcome> _runGate(
  List<Map<String, Object?>> list,
  Map<int, Map<String, Object?>> views,
) async {
  final root = Directory.systemTemp.createTempSync('ci_gate_run_event_');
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
  "run view")
    [ -f "$d/view_${3}.json" ] || { echo "missing view ${3}" >&2; exit 1; }
    cat "$d/view_${3}.json" ;;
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
  final hints = out.stdout
      .split('\n')
      .where((line) => line.trimLeft().startsWith('hint:'))
      .toList();
  expect(hints, hasLength(1), reason: 'expected exactly one hint line');
  final hint = hints.single;
  expect(hint, contains('workflow_dispatch'));
  expect(hint, contains('macOS CI'));
  expect(hint, contains('pushed'));
  expect(hint, contains('manually dispatched'));
}

void _expectAllJobLinesSuccess(_GateOutcome out) {
  for (final name in _requiredJobs) {
    expect(out.stdout, contains('job=$name conclusion=success'));
  }
}

void main() {
  test(
    'the gate rejects a pull_request run whose required jobs are all success',
    () async {
      final out = await _runGate(
        <Map<String, Object?>>[_entry(21, event: 'pull_request')],
        <int, Map<String, Object?>>{21: _view(event: 'pull_request')},
      );

      _expectRejected(out, 'pull_request run');
      expect(
        out.stdout,
        contains('run=21 status=completed conclusion=success'),
      );
      _expectAllJobLinesSuccess(out);
      expect(out.calls, hasLength(2));
      expect(out.calls[0], startsWith('run list '));
      expect(out.calls[1], startsWith('run view 21 '));
    },
  );

  test('the gate rejects a list entry that carries no event', () async {
    final out = await _runGate(
      <Map<String, Object?>>[_entry(22, event: null)],
      <int, Map<String, Object?>>{22: _view()},
    );

    _expectRejected(out, 'missing list event');
    expect(out.calls, hasLength(2));
    expect(out.calls[0], startsWith('run list '));
    expect(out.calls[1], startsWith('run view 22 '));
  });

  test(
    'the gate rejects a list entry whose event is not a string',
    () async {
      final badEvents = <Object>[
        1,
        true,
        <String>['push'],
        <String, Object?>{'type': 'push'},
      ];
      for (final badEvent in badEvents) {
        final out = await _runGate(
          <Map<String, Object?>>[_entry(28, event: badEvent)],
          <int, Map<String, Object?>>{28: _view()},
        );

        _expectRejected(out, 'list event $badEvent');
        expect(out.calls, hasLength(2));
        expect(out.calls[0], startsWith('run list '));
        expect(out.calls[1], startsWith('run view 28 '));
      }
    },
  );

  test(
    'the gate accepts a push run whose required jobs are all success',
    () async {
      final out = await _runGate(
        <Map<String, Object?>>[_entry(23, event: 'push')],
        <int, Map<String, Object?>>{23: _view(event: 'push')},
      );

      expect(
        out.exitCode,
        0,
        reason: 'stdout:\n${out.stdout}\nstderr:\n${out.stderr}',
      );
      expect(out.stdout, contains('CI GATE: PASS $_sha ci.yml run=23'));
    },
  );

  test(
    'the gate accepts a workflow_dispatch run whose required jobs are all '
    'success',
    () async {
      final out = await _runGate(
        <Map<String, Object?>>[_entry(24, event: 'workflow_dispatch')],
        <int, Map<String, Object?>>{24: _view(event: 'workflow_dispatch')},
      );

      expect(
        out.exitCode,
        0,
        reason: 'stdout:\n${out.stdout}\nstderr:\n${out.stderr}',
      );
      expect(out.stdout, contains('CI GATE: PASS $_sha ci.yml run=24'));
    },
  );

  test(
    'the gate rejects a candidate whose run view reports a different event',
    () async {
      final out = await _runGate(
        <Map<String, Object?>>[_entry(25, event: 'push')],
        <int, Map<String, Object?>>{25: _view(event: 'pull_request')},
      );

      _expectRejected(out, 'view event mismatch');
      expect(
        out.stdout,
        contains('run=25 status=completed conclusion=success'),
      );
      _expectAllJobLinesSuccess(out);
      expect(out.calls, hasLength(2));
      expect(out.calls[1], startsWith('run view 25 '));
    },
  );

  test(
    'the gate rejects a candidate whose run view carries a missing or '
    'non-string event',
    () async {
      final badEvents = <Object?>[
        null,
        1,
        true,
        <String>['push'],
        <String, Object?>{'type': 'push'},
      ];
      for (final badEvent in badEvents) {
        final out = await _runGate(
          <Map<String, Object?>>[_entry(29, event: 'push')],
          <int, Map<String, Object?>>{29: _view(event: badEvent)},
        );

        _expectRejected(out, 'view event $badEvent');
        expect(
          out.stdout,
          contains('run=29 status=completed conclusion=success'),
        );
        expect(out.calls, hasLength(2));
        expect(out.calls[1], startsWith('run view 29 '));
      }
    },
  );

  test(
    'the gate accepts an older push run listed after a newer pull_request run',
    () async {
      final out = await _runGate(
        <Map<String, Object?>>[
          _entry(26, event: 'pull_request'),
          _entry(27, event: 'push'),
        ],
        <int, Map<String, Object?>>{
          26: _view(event: 'pull_request'),
          27: _view(event: 'push'),
        },
      );

      expect(
        out.exitCode,
        0,
        reason: 'stdout:\n${out.stdout}\nstderr:\n${out.stderr}',
      );
      expect(out.stdout, contains('CI GATE: PASS $_sha ci.yml run=27'));
      expect(out.stdout, isNot(contains('run=26')));
      expect(out.calls, hasLength(2));
      expect(out.calls[0], startsWith('run list '));
      expect(out.calls[1], startsWith('run view 27 '));
      expect(out.calls.where((c) => c.contains('run view 26 ')), isEmpty);
    },
  );
}
