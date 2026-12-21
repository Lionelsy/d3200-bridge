// Batch rename template tokens are dispatched by their semantic
// `BatchRenameTokenKind` (plus an optional sequence width), not by comparing
// the displayed chip text, while both Chinese aliases and English stable ids
// parse to the same kinds.

import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/widgets/batch_rename_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../support/localized_app.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final en = lookupAppLocalizations(const Locale('en'));

  late Directory directory;
  setUp(() {
    directory = Directory.systemTemp.createTempSync('batch_rename_kind_');
  });
  tearDown(() {
    try {
      directory.deleteSync(recursive: true);
    } catch (_) {}
  });

  String export(String name) {
    final file = File(p.join(directory.path, name))
      ..writeAsBytesSync(const [1, 2, 3]);
    return file.path;
  }

  String dateFor(int fileId) {
    final value = DateTime.fromMillisecondsSinceEpoch(fileId * 1000);
    return '${value.year.toString().padLeft(4, '0')}-'
        '${value.month.toString().padLeft(2, '0')}-'
        '${value.day.toString().padLeft(2, '0')}';
  }

  String timeFor(int fileId) {
    final value = DateTime.fromMillisecondsSinceEpoch(fileId * 1000);
    return '${value.hour.toString().padLeft(2, '0')}'
        '${value.minute.toString().padLeft(2, '0')}';
  }

  Future<void> openDialog(
    WidgetTester tester,
    RecorderController controller,
    List<String> paths, {
    required AppLocale locale,
  }) async {
    await pumpLocalized(
      tester,
      Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: TextButton(
              key: const ValueKey('open-batch-rename'),
              onPressed: () => showDialog<BatchRenameOutcome>(
                context: context,
                barrierDismissible: false,
                builder: (_) => BatchRenameDialog(paths: paths),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
      locale: locale,
      controller: controller,
      size: const Size(900, 900),
    );
    await tester.tap(find.byKey(const ValueKey('open-batch-rename')));
    await tester.pumpAndSettle();
  }

  Finder templateFinder() => find.byKey(const ValueKey('batch-rename-template'));

  String fieldText(WidgetTester tester, String path) =>
      tester.widget<TextField>(find.byKey(ValueKey('batch-rename-field-$path')))
          .controller!
          .text;

  Future<void> applyTemplate(WidgetTester tester, String template) async {
    await tester.enterText(templateFinder(), template);
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('batch-rename-apply-template')));
    await tester.pumpAndSettle();
  }

  test('BatchRenameTokenKind keeps its four stable semantic values', () {
    expect(
      BatchRenameTokenKind.values.map((kind) => kind.name).toList(),
      const ['original', 'sequence', 'date', 'time'],
    );
  });

  testWidgets(
    'English dialog renders and parses every semantic token kind by kind',
    (tester) async {
      const firstId = 1783917051;
      const secondId = 1783917052;
      final first = export('${firstId}_Alpha.wav');
      final second = export('${secondId}_Beta.opus');
      final c = RecorderController(loadPersistedState: false);
      addTearDown(c.dispose);
      await openDialog(tester, c, [first, second], locale: AppLocale.en);

      // The chip's stable key is the legacy id; its visible label follows the
      // active locale.
      final expectedLabels = <String, String>{
        '{原名称}': '{${en.batchRenameTokenOriginal}}',
        '{序号}': '{${en.batchRenameTokenSequence}}',
        '{序号:02}': '{${en.batchRenameTokenSequencePadded}}',
        '{日期}': '{${en.batchRenameTokenDate}}',
        '{时间}': '{${en.batchRenameTokenTime}}',
      };
      for (final entry in expectedLabels.entries) {
        final chip = find.byKey(ValueKey('batch-rename-token-${entry.key}'));
        expect(chip, findsOneWidget, reason: entry.key);
        expect(
          find.descendant(of: chip, matching: find.text(entry.value)),
          findsOneWidget,
          reason: entry.key,
        );
      }

      // Every kind in one template, with an explicit sequence width.
      await applyTemplate(tester, '{seq:03}|{date}|{time}|{original}|{seq}');
      expect(
        fieldText(tester, first),
        '001|${dateFor(firstId)}|${timeFor(firstId)}|Alpha|1',
      );
      expect(
        fieldText(tester, second),
        '002|${dateFor(secondId)}|${timeFor(secondId)}|Beta|2',
      );

      // Original always reads the initial label, never the previous result.
      await applyTemplate(tester, '{original}');
      expect(fieldText(tester, first), 'Alpha');
      expect(fieldText(tester, second), 'Beta');

      // Chinese aliases dispatch to the same kinds in the English dialog.
      await applyTemplate(tester, '{原名称}-{序号:04}-{日期}-{时间}');
      expect(
        fieldText(tester, first),
        'Alpha-0001-${dateFor(firstId)}-${timeFor(firstId)}',
      );
      expect(
        fieldText(tester, second),
        'Beta-0002-${dateFor(secondId)}-${timeFor(secondId)}',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Chinese dialog renders the same kinds through Chinese labels',
      (tester) async {
    const id = 1783917051;
    final path = export('${id}_Alpha.wav');
    final c = RecorderController(loadPersistedState: false);
    addTearDown(c.dispose);
    await openDialog(tester, c, [path], locale: AppLocale.zh);

    final chip = find.byKey(const ValueKey('batch-rename-token-{日期}'));
    expect(
      find.descendant(of: chip, matching: find.text('{日期}')),
      findsOneWidget,
    );
    await applyTemplate(tester, '{date}-{seq:02}-{time}-{original}');
    expect(
      fieldText(tester, path),
      '${dateFor(id)}-01-${timeFor(id)}-Alpha',
    );
    expect(tester.takeException(), isNull);
  });
}
