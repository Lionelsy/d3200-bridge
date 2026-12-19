// Regression test for the status-item left-click entry point in
// AppDelegate.swift.
//
// The real click path suppresses the next open with
//   guard !popoverController.closedRecently else { return }
// because the status-item click that follows a transient close is the same
// gesture. The popover controller tests only exercise `closedRecently` in
// isolation and `toggleForTesting` calls `performToggle` directly (bypassing
// the AppDelegate entry point), so this source-level test pins the guard in
// `statusItemClicked` and ensures another test suite keeps referencing the
// entry point or its guard. Deleting the guard line must fail the test suite.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const String _guardLine =
    'guard !popoverController.closedRecently else { return }';

void main() {
  final appDelegate = File('macos/Runner/AppDelegate.swift').readAsStringSync();

  String statusItemClickedBody() {
    const header = '@objc private func statusItemClicked(';
    final start = appDelegate.indexOf(header);
    expect(start, greaterThanOrEqualTo(0), reason: 'missing statusItemClicked');
    final end = appDelegate.indexOf('/// Shows the frozen legacy menu', start);
    expect(end, greaterThan(start), reason: 'cannot bound statusItemClicked');
    return appDelegate.substring(start, end);
  }

  test(
    'statusItemClicked gates the show path on the reopen suppression window',
    () {
      final body = statusItemClickedBody();
      final guardAt = body.indexOf(_guardLine);
      expect(
        guardAt,
        greaterThanOrEqualTo(0),
        reason:
            'the reopen suppression guard is missing from statusItemClicked',
      );

      final closeBranch = body.indexOf('if popoverController.isShown {');
      expect(closeBranch, greaterThanOrEqualTo(0));
      expect(
        guardAt,
        greaterThan(closeBranch),
        reason: 'an open popover must still take the close branch first',
      );

      final showToggle = body.lastIndexOf(
        'popoverController.toggle(relativeTo: button)',
      );
      expect(
        showToggle,
        greaterThan(guardAt),
        reason: 'the show-path toggle must run after the suppression guard',
      );
    },
  );

  test(
    'another test suite keeps pinning the status-item click entry point',
    () {
      bool isThisTest(File file) =>
          file.path == 'test/tooling/menu_bar_status_item_click_test.dart';

      List<File> dartTests(Directory root) {
        if (!root.existsSync()) return const <File>[];
        return root
            .listSync(recursive: true, followLinks: false)
            .whereType<File>()
            .where((file) => file.path.endsWith('.dart') && !isThisTest(file))
            .toList();
      }

      List<File> nativeTests(Directory root) {
        if (!root.existsSync()) return const <File>[];
        return root
            .listSync(recursive: true, followLinks: false)
            .whereType<File>()
            .where((file) => file.path.endsWith('.swift'))
            .toList();
      }

      final testFiles = <File>[
        ...dartTests(Directory('test')),
        ...nativeTests(Directory('macos/RunnerTests')),
      ];

      final pins = <String>[];
      for (final file in testFiles) {
        final source = file.readAsStringSync();
        if (source.contains('statusItemClicked') ||
            source.contains('popoverController.closedRecently')) {
          pins.add(file.path);
        }
      }

      expect(
        pins,
        isNotEmpty,
        reason:
            'no other test or source assertion references the status-item '
            'click entry point or its reopen-suppression guard; deleting '
            '`$_guardLine` from AppDelegate.swift would leave every test '
            'passing',
      );
    },
  );
}
