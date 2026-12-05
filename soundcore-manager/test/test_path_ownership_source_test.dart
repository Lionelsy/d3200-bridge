// Secondary guard for D13 (test temp isolation).
//
// The hard gate is runtime: `packaging/verify-offline.sh` runs the full suite
// under a fresh TMPDIR and asserts no `AnkerRecorder` directory was created
// there. This source scan catches the common regression early — a new store or
// service resolving path_provider on its own would reintroduce the shared
// `systemTemp/AnkerRecorder` fallback under `flutter test`.
//
// It is a text heuristic: aliases and indirect helpers can bypass it. That is
// why it supplements, never replaces, the runtime assertion.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _bannedTokens = <String>[
  'Directory.systemTemp',
  'getApplicationDocumentsDirectory',
  'getApplicationSupportDirectory',
  'getTemporaryDirectory',
  'package:path_provider/path_provider.dart',
];

void main() {
  test('only AppPaths resolves platform app directories', () {
    final sources =
        Directory('lib')
            .listSync(recursive: true)
            .whereType<File>()
            .where((file) => file.path.endsWith('.dart'))
            .where((file) => p.basename(file.path) != 'app_paths.dart')
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));

    expect(sources, isNotEmpty);

    final offenders = <String>[];
    for (final file in sources) {
      final source = file.readAsStringSync();
      for (final token in _bannedTokens) {
        if (source.contains(token)) {
          offenders.add('${file.path}: $token');
        }
      }
    }

    expect(
      offenders,
      isEmpty,
      reason:
          'app locations belong to lib/platform/app_paths.dart; found: '
          '${offenders.join(', ')}',
    );
  });

  test('AppPaths owns all three production base directories', () {
    final source = File('lib/platform/app_paths.dart').readAsStringSync();

    expect(source, contains('getApplicationDocumentsDirectory'));
    expect(source, contains('getApplicationSupportDirectory'));
    expect(source, contains('getTemporaryDirectory'));
    expect(source, contains("'AnkerRecorder'"));
    expect(
      source,
      isNot(contains('FileMode.append')),
      reason: 'AppPaths only resolves locations; it must not own file I/O',
    );
  });
}
