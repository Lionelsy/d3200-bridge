// Batch rename template tokens: locale-independent parsing, localized chip
// labels, and stable legacy widget keys.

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

  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));

  late Directory directory;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('batch_rename_tokens_');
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

  const legacyTokens = [
    '{原名称}',
    '{序号}',
    '{序号:02}',
    '{日期}',
    '{时间}',
  ];

  Map<String, String> localizedTokens(AppLocalizations l) => {
    '{原名称}': '{${l.batchRenameTokenOriginal}}',
    '{序号}': '{${l.batchRenameTokenSequence}}',
    '{序号:02}': '{${l.batchRenameTokenSequencePadded}}',
    '{日期}': '{${l.batchRenameTokenDate}}',
    '{时间}': '{${l.batchRenameTokenTime}}',
  };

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

  String templateText(WidgetTester tester) =>
      tester.widget<TextField>(templateFinder()).controller!.text;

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

  testWidgets(
    'Chinese dialog parses Chinese aliases and English stable token ids',
    (tester) async {
      const firstId = 1783917051;
      const secondId = 1783917052;
      final first = export('${firstId}_Alpha.wav');
      final second = export('${secondId}_Beta.opus');
      final c = RecorderController(loadPersistedState: false);
      addTearDown(c.dispose);
      await openDialog(tester, c, [first, second], locale: AppLocale.zh);

      final tokens = localizedTokens(zh);
      for (final token in legacyTokens) {
        expect(tokens[token], token);
        final chip = find.byKey(ValueKey('batch-rename-token-$token'));
        expect(chip, findsOneWidget, reason: token);
        expect(
          find.descendant(of: chip, matching: find.text(token)),
          findsOneWidget,
          reason: token,
        );
        expect(
          find.byTooltip(zh.batchRenameInsertTokenTooltip(token)),
          findsOneWidget,
          reason: token,
        );
      }
      expect(
        tester.widget<TextField>(templateFinder()).decoration!.hintText,
        zh.batchRenameTemplateHint(
          '{${zh.batchRenameTokenDate}}',
          '{${zh.batchRenameTokenSequencePadded}}',
        ),
      );

      // Chinese aliases fill every row.
      await applyTemplate(tester, '{原名称}-{序号}-{序号:02}-{日期}-{时间}');
      expect(
        fieldText(tester, first),
        'Alpha-1-01-${dateFor(firstId)}-${timeFor(firstId)}',
      );
      expect(
        fieldText(tester, second),
        'Beta-2-02-${dateFor(secondId)}-${timeFor(secondId)}',
      );

      // English stable ids parse in the same Chinese dialog through the same
      // semantic kinds, including custom sequence widths.
      await applyTemplate(tester, '{original}-{seq}-{seq:03}-{date}-{time}');
      expect(
        fieldText(tester, first),
        'Alpha-1-001-${dateFor(firstId)}-${timeFor(firstId)}',
      );
      expect(
        fieldText(tester, second),
        'Beta-2-002-${dateFor(secondId)}-${timeFor(secondId)}',
      );

      // Original always reads the initial label, not the previous template
      // result, whichever alias spelled it.
      await applyTemplate(tester, '{original} {seq:04}');
      expect(fieldText(tester, first), 'Alpha 0001');
      expect(fieldText(tester, second), 'Beta 0002');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'English dialog shows localized chips while parsing both alias families',
    (tester) async {
      const firstId = 1783917051;
      const secondId = 1783917052;
      final first = export('${firstId}_Alpha.wav');
      final second = export('${secondId}_Beta.opus');
      final c = RecorderController(loadPersistedState: false);
      addTearDown(c.dispose);
      await openDialog(tester, c, [first, second], locale: AppLocale.en);

      final tokens = localizedTokens(en);
      expect(tokens['{原名称}'], '{original}');
      expect(tokens['{序号}'], '{seq}');
      expect(tokens['{序号:02}'], '{seq:02}');
      expect(tokens['{日期}'], '{date}');
      expect(tokens['{时间}'], '{time}');
      for (final token in legacyTokens) {
        // The stable widget key stays the legacy token id in every locale.
        final chip = find.byKey(ValueKey('batch-rename-token-$token'));
        expect(chip, findsOneWidget, reason: token);
        expect(
          find.descendant(of: chip, matching: find.text(tokens[token]!)),
          findsOneWidget,
          reason: token,
        );
        expect(
          find.byTooltip(en.batchRenameInsertTokenTooltip(tokens[token]!)),
          findsOneWidget,
          reason: token,
        );
      }
      expect(
        tester.widget<TextField>(templateFinder()).decoration!.hintText,
        en.batchRenameTemplateHint(
          '{${en.batchRenameTokenDate}}',
          '{${en.batchRenameTokenSequencePadded}}',
        ),
      );

      // Tapping every chip appends its localized token text.
      for (final token in legacyTokens) {
        await tester.tap(find.byKey(ValueKey('batch-rename-token-$token')));
        await tester.pump();
      }
      expect(templateText(tester), '{original}{seq}{seq:02}{date}{time}');
      await tester.tap(
        find.byKey(const ValueKey('batch-rename-apply-template')),
      );
      await tester.pumpAndSettle();
      expect(
        fieldText(tester, first),
        'Alpha101${dateFor(firstId)}${timeFor(firstId)}',
      );
      expect(
        fieldText(tester, second),
        'Beta202${dateFor(secondId)}${timeFor(secondId)}',
      );

      // Chinese aliases still parse in the English UI.
      await applyTemplate(tester, '{原名称}-{序号:02}-{日期}-{时间}');
      expect(
        fieldText(tester, first),
        'Alpha-01-${dateFor(firstId)}-${timeFor(firstId)}',
      );
      expect(
        fieldText(tester, second),
        'Beta-02-${dateFor(secondId)}-${timeFor(secondId)}',
      );

      // English stable ids parse with a custom sequence width as well.
      await applyTemplate(tester, '{original}-{seq:4}-{time}-{date}');
      expect(
        fieldText(tester, first),
        'Alpha-0001-${timeFor(firstId)}-${dateFor(firstId)}',
      );
      expect(
        fieldText(tester, second),
        'Beta-0002-${timeFor(secondId)}-${dateFor(secondId)}',
      );
      expect(tester.takeException(), isNull);
    },
  );
}
