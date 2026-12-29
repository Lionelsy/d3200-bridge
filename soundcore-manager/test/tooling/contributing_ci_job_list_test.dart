// Regression tests for the CI job lists in the contributor guide.
//
// The macOS CI workflow has an unsigned app compile job (`app-build`, display
// name `macOS app compile`) next to the hygiene, flutter and native jobs. The
// contributor guide enumerates the CI jobs in its daily CI job list, its
// maintainer pre-merge gate list and its pull request checklist; each of those
// lists must name the compile job so contributors and maintainers do not rely
// on the outdated job set.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const String _contributingPath = '../CONTRIBUTING.md';

// Opener of the maintainer pre-merge gate list, written with Unicode escapes
// so this source file stays ASCII.
const String _maintainerGateListMarker =
    '\u7ef4\u62a4\u8005\u5408\u5e76\u524d\u7684\u5168\u91cf\u95e8\u7981';

String _readContributing() => File(_contributingPath).readAsStringSync();

bool _namesAppCompileJob(String text) =>
    text.contains('app-build') || text.contains('macOS app compile');

/// Returns the list item of [text] that contains [marker]: the marker line
/// plus any continuation lines indented by two or more spaces.
String _listItemContaining(String text, String marker) {
  final lines = text.split('\n');
  final anchor = lines.indexWhere((line) => line.contains(marker));
  expect(anchor, isNot(-1), reason: 'CONTRIBUTING.md must contain "$marker"');
  final item = <String>[lines[anchor]];
  for (var i = anchor + 1; i < lines.length; i++) {
    final line = lines[i];
    if (line.startsWith('  ')) {
      item.add(line);
    } else {
      break;
    }
  }
  return item.join('\n');
}

/// Returns the blank-line-delimited paragraph of [text] containing [marker].
String _paragraphContaining(String text, String marker) {
  final index = text.indexOf(marker);
  expect(index, isNot(-1), reason: 'CONTRIBUTING.md must contain "$marker"');
  final before = text.lastIndexOf('\n\n', index);
  final start = before == -1 ? 0 : before + 2;
  final after = text.indexOf('\n\n', index);
  final end = after == -1 ? text.length : after;
  return text.substring(start, end);
}

/// Returns the pull request process section of [text].
String _pullRequestSection(String text) {
  final heading = text.indexOf('## 8. PR');
  expect(
    heading,
    isNot(-1),
    reason: 'CONTRIBUTING.md must keep its pull request process section',
  );
  final next = text.indexOf('\n## ', heading + 1);
  return next == -1 ? text.substring(heading) : text.substring(heading, next);
}

void main() {
  test('the daily CI job list names the macOS app compile job', () {
    final item = _listItemContaining(
      _readContributing(),
      '.github/workflows/ci.yml',
    );
    expect(
      _namesAppCompileJob(item),
      isTrue,
      reason:
          'the daily CI job list in CONTRIBUTING.md must name the app-build '
          'job (macOS app compile) of .github/workflows/ci.yml',
    );
  });

  test('the maintainer pre-merge gate list names the macOS app compile job', () {
    final paragraph = _paragraphContaining(
      _readContributing(),
      _maintainerGateListMarker,
    );
    expect(
      _namesAppCompileJob(paragraph),
      isTrue,
      reason:
          'the maintainer pre-merge gate list in CONTRIBUTING.md must name '
          'the app-build job (macOS app compile)',
    );
  });

  test('the pull request checklist names the macOS app compile job', () {
    final section = _pullRequestSection(_readContributing());
    expect(
      _namesAppCompileJob(section),
      isTrue,
      reason:
          'the pull request checklist in CONTRIBUTING.md must tell '
          'maintainers to check the app-build job (macOS app compile)',
    );
  });
}
