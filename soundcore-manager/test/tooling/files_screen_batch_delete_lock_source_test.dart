// Structural guard: the confirmed batch delete must release its busy lock even
// when the controller throws.
//
// Behavioural coverage of the delete path lives in
// `files_screen_selection_test.dart` (partial failures keep exactly the failed
// rows selected, retry works). The unexpected-exception branch cannot be
// observed from a widget test: the delete callback is not awaited by the
// framework, so a throwing controller surfaces as an uncaught asynchronous
// error and fails the test before the page can be inspected. This source scan
// pins the `try/finally` shape that keeps the local list usable after such a
// throw.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _sourcePath = 'lib/ui/screens/files_screen.dart';

/// Reads the files screen library: the parent file plus every part in
/// `lib/ui/screens/files_screen/`, joined in deterministic order (parent
/// first, then parts sorted by path).
String _source() {
  final parts = Directory('lib/ui/screens/files_screen')
      .listSync()
      .whereType<File>()
      .where((file) => file.path.endsWith('.dart'))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  return [
    _sourcePath,
    ...parts.map((file) => file.path),
  ].map((path) => File(path).readAsStringSync()).join('\n');
}

/// The body of `_runDeleteSelected` up to the next member doc comment.
String _batchDeleteBody(String source) {
  final start = source.indexOf('Future<void> _runDeleteSelected(');
  expect(
    start,
    isNonNegative,
    reason: 'the confirmed batch delete method must exist',
  );
  final end = source.indexOf('\n  /// ', start);
  expect(end, greaterThan(start), reason: 'the method must be followed by a doc comment');
  return source.substring(start, end);
}

void main() {
  test('the confirmed batch delete wraps the call in try/finally', () {
    final body = _batchDeleteBody(_source());

    final tryIndex = body.indexOf('try {');
    final callIndex = body.indexOf('await controller.deleteLocalExports(');
    final finallyIndex = body.indexOf('finally');
    expect(tryIndex, isNonNegative, reason: 'the delete call must be guarded');
    expect(callIndex, greaterThan(tryIndex));
    expect(
      finallyIndex,
      greaterThan(callIndex),
      reason: 'a throwing controller must still run the cleanup',
    );

    final cleanup = body.substring(finallyIndex);
    expect(
      cleanup,
      contains('_deleting = false'),
      reason: 'the finally block must clear the in-flight lock',
    );
    // The lock is taken before the guarded region, so it always has a reset.
    final beforeTry = body.substring(0, tryIndex);
    expect(beforeTry, contains('_deleting = true'));
  });
}
