import 'dart:async';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/state/hotword_csv.dart';
import 'package:anker_recorder/state/hotword_store.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/settings_screen/hotwords_dialog.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/app_test_root.dart';

HotwordEntry _entry(
  String term, {
  String? id,
  String note = '',
  bool enabled = true,
}) => HotwordEntry(
  id: id ?? 'id_${term.hashCode}_${note.hashCode}_$enabled',
  term: term,
  note: note,
  enabled: enabled,
);

Future<void> _pumpDialog(
  WidgetTester tester,
  Widget dialog, {
  Size size = const Size(1100, 1000),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(theme: AppTheme.light, home: Scaffold(body: dialog)),
  );
  await tester.pump();
}

void main() {
  testWidgets('shows byte budget, model note and warning states', (tester) async {
    final longTerm = 'a' * 600;
    final entries = [
      _entry(longTerm, id: 't1'),
      _entry('${longTerm}b', id: 't2'),
      _entry('${longTerm}cd', id: 't3'),
    ];
    await _pumpDialog(
      tester,
      HotwordsDialog(initialEntries: entries, persist: false),
    );

    expect(find.byKey(const ValueKey('hotwords-dialog')), findsOneWidget);
    expect(find.byKey(const ValueKey('hotwords-model-note')), findsOneWidget);
    expect(
      find.textContaining('Qwen3-ASR'),
      findsOneWidget,
      reason: 'dialog explains which model family uses hotwords',
    );
    final budget = composeHotwordContext(entries);
    expect(budget.includedCount, 3);
    expect(budget.droppedCount, 0);
    expect(budget.usageFraction, greaterThan(0.85));
    final label = tester.widget<Text>(
      find.byKey(const ValueKey('hotwords-budget-label')),
    );
    expect(label.data, '已用 ${budget.usedBytes} / 2048 字节');
    final bar = tester.widget<LinearProgressIndicator>(
      find.byKey(const ValueKey('hotwords-budget-bar')),
    );
    expect(bar.value, closeTo(budget.usageFraction, 1e-9));
    expect(bar.color, AppColors.warning);
    expect(find.byKey(const ValueKey('hotwords-over-limit-notice')), findsNothing);
  });

  testWidgets('over-limit notice counts dropped hotwords and warns', (tester) async {
    final longTerm = 'a' * 600;
    final entries = [
      _entry(longTerm, id: 't1'),
      _entry('${longTerm}b', id: 't2'),
      _entry('${longTerm}cd', id: 't3'),
      _entry('x' * 600, id: 't4'),
    ];
    await _pumpDialog(
      tester,
      HotwordsDialog(initialEntries: entries, persist: false),
    );
    final budget = composeHotwordContext(entries);
    expect(budget.droppedCount, greaterThan(0));
    expect(find.byKey(const ValueKey('hotwords-over-limit-notice')), findsOneWidget);
    expect(
      find.text('已超出 2048 字节上限，${budget.droppedCount} 条热词不会发送。'),
      findsOneWidget,
    );
    final bar = tester.widget<LinearProgressIndicator>(
      find.byKey(const ValueKey('hotwords-budget-bar')),
    );
    expect(bar.color, AppColors.warning);
  });

  testWidgets('empty state, add validation, add and duplicate check', (tester) async {
    var changes = 0;
    await _pumpDialog(
      tester,
      HotwordsDialog(
        initialEntries: const [],
        persist: false,
        onChanged: () => changes++,
      ),
    );

    expect(find.byKey(const ValueKey('hotwords-empty')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('hotwords-add-button')));
    await tester.pump();
    expect(find.text('请输入热词'), findsOneWidget);
    expect(changes, 0);

    await tester.enterText(
      find.byKey(const ValueKey('hotwords-add-term')),
      'Anker',
    );
    await tester.enterText(
      find.byKey(const ValueKey('hotwords-add-note')),
      'company',
    );
    await tester.tap(find.byKey(const ValueKey('hotwords-add-button')));
    await tester.pump();

    expect(changes, 1);
    expect(find.byKey(const ValueKey('hotwords-empty')), findsNothing);
    expect(find.text('Anker'), findsOneWidget);
    expect(find.text('company'), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('hotwords-add-term')),
      'anker',
    );
    await tester.tap(find.byKey(const ValueKey('hotwords-add-button')));
    await tester.pump();
    expect(find.text('热词已存在'), findsOneWidget);
    expect(changes, 1);
  });

  testWidgets('toggle, edit, delete and search filter entries', (tester) async {
    final entries = [
      _entry('Anker', id: 'a', note: 'brand'),
      _entry('soundcore', id: 'b', note: 'audio', enabled: false),
    ];
    var changes = 0;
    await _pumpDialog(
      tester,
      HotwordsDialog(
        initialEntries: entries,
        persist: false,
        onChanged: () => changes++,
      ),
    );

    expect(find.byKey(const ValueKey('hotwords-entry-a')), findsOneWidget);
    expect(find.byKey(const ValueKey('hotwords-entry-b')), findsOneWidget);
    var switchA = tester.widget<AppSwitch>(
      find.byKey(const ValueKey('hotwords-toggle-a')),
    );
    expect(switchA.value, isTrue);
    await tester.tap(find.byKey(const ValueKey('hotwords-toggle-a')));
    await tester.pump();
    switchA = tester.widget<AppSwitch>(
      find.byKey(const ValueKey('hotwords-toggle-a')),
    );
    expect(switchA.value, isFalse);
    expect(changes, 1);
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('hotwords-budget-label')))
          .data,
      '已用 0 / 2048 字节',
    );

    await tester.tap(find.byKey(const ValueKey('hotwords-edit-a')));
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey('hotwords-edit-term')),
      'Anker Inc',
    );
    await tester.enterText(
      find.byKey(const ValueKey('hotwords-edit-note')),
      'updated',
    );
    await tester.tap(find.byKey(const ValueKey('hotwords-edit-save')));
    await tester.pump();
    expect(find.text('Anker Inc'), findsOneWidget);
    expect(find.text('updated'), findsOneWidget);
    expect(find.byKey(const ValueKey('hotwords-edit-term')), findsNothing);
    expect(changes, 2);

    await tester.enterText(
      find.byKey(const ValueKey('hotwords-search-field')),
      'audio',
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('hotwords-entry-a')), findsNothing);
    expect(find.byKey(const ValueKey('hotwords-entry-b')), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('hotwords-search-field')),
      'no-such-term',
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('hotwords-no-results')), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('hotwords-search-field')),
      '',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('hotwords-delete-b')));
    await tester.pump();
    expect(find.byKey(const ValueKey('hotwords-entry-b')), findsNothing);
    expect(find.byKey(const ValueKey('hotwords-entry-a')), findsOneWidget);
    expect(changes, 3);
  });

  testWidgets('edit rejects empty and duplicate terms', (tester) async {
    final entries = [
      _entry('Anker', id: 'a'),
      _entry('soundcore', id: 'b'),
    ];
    await _pumpDialog(
      tester,
      HotwordsDialog(initialEntries: entries, persist: false),
    );
    await tester.tap(find.byKey(const ValueKey('hotwords-edit-a')));
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey('hotwords-edit-term')),
      '  ',
    );
    await tester.tap(find.byKey(const ValueKey('hotwords-edit-save')));
    await tester.pump();
    expect(find.text('请输入热词'), findsOneWidget);
    expect(find.byKey(const ValueKey('hotwords-edit-term')), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('hotwords-edit-term')),
      'SOUNDCORE',
    );
    await tester.tap(find.byKey(const ValueKey('hotwords-edit-save')));
    await tester.pump();
    expect(find.text('热词已存在'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('hotwords-edit-cancel')));
    await tester.pump();
    expect(find.byKey(const ValueKey('hotwords-edit-term')), findsNothing);
    expect(find.text('Anker'), findsOneWidget);
  });

  testWidgets('bulk paste adds unique terms and reports empty input', (tester) async {
    await _pumpDialog(
      tester,
      HotwordsDialog(initialEntries: const [], persist: false),
    );

    await tester.tap(find.byKey(const ValueKey('hotwords-bulk-button')));
    await tester.pump();
    expect(find.text('请输入至少一个热词'), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('hotwords-bulk-input')),
      'alpha\nbeta\n\nalpha\n  gamma  \n',
    );
    await tester.tap(find.byKey(const ValueKey('hotwords-bulk-button')));
    await tester.pump();
    expect(find.text('已添加 3 条热词'), findsOneWidget);
    expect(find.text('alpha'), findsOneWidget);
    expect(find.text('beta'), findsOneWidget);
    expect(find.text('gamma'), findsOneWidget);

    // Re-adding the same terms is a duplicate, not a new commit.
    await tester.enterText(
      find.byKey(const ValueKey('hotwords-bulk-input')),
      'alpha\nbeta\n',
    );
    await tester.tap(find.byKey(const ValueKey('hotwords-bulk-button')));
    await tester.pump();
    expect(find.text('热词已存在'), findsOneWidget);
  });

  testWidgets('CSV import merges entries and reports stats; export writes CSV', (
    tester,
  ) async {
    final existing = [
      _entry('Anker', id: 'a', note: 'old'),
    ];
    String? exported;
    await _pumpDialog(
      tester,
      HotwordsDialog(
        initialEntries: existing,
        persist: false,
        readCsvForImport: () async =>
            '\uFEFFterm,note,enabled\r\n'
            'anker,new,false\r\n'
            'fresh,note,true\r\n'
            ',bad,true\r\n',
        writeCsvForExport: (csv) async {
          exported = csv;
          return true;
        },
      ),
    );

    await tester.tap(find.byKey(const ValueKey('hotwords-import-csv')));
    await tester.pumpAndSettle();
    expect(
      find.text('导入完成：新增 1 条，更新 1 条，跳过 0 条，无效 1 条'),
      findsOneWidget,
    );
    expect(find.text('Anker'), findsOneWidget);
    expect(find.text('new'), findsOneWidget);
    expect(find.text('fresh'), findsOneWidget);
    expect(find.text('note'), findsOneWidget);
    final toggle = tester.widget<AppSwitch>(
      find.byKey(const ValueKey('hotwords-toggle-a')),
    );
    expect(toggle.value, isFalse);

    await tester.tap(find.byKey(const ValueKey('hotwords-export-csv')));
    await tester.pumpAndSettle();
    expect(exported, isNotNull);
    expect(exported!.startsWith('\uFEFFterm,note,enabled\r\n'), isTrue);
    expect(exported, contains('Anker,new,false\r\n'));
    expect(exported, contains('fresh,note,true\r\n'));
    expect(find.text('已导出 CSV 文件'), findsOneWidget);
  });

  testWidgets('CSV import/export failures show localized messages', (tester) async {
    await _pumpDialog(
      tester,
      HotwordsDialog(
        initialEntries: const [],
        persist: false,
        readCsvForImport: () async => throw StateError('read failed'),
        writeCsvForExport: (csv) async => false,
      ),
    );
    await tester.tap(find.byKey(const ValueKey('hotwords-import-csv')));
    await tester.pumpAndSettle();
    expect(find.text('读取 CSV 失败'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('hotwords-export-csv')));
    await tester.pumpAndSettle();
    expect(find.text('导出 CSV 失败'), findsOneWidget);
  });

  testWidgets('cancelling the file pickers is a no-op', (tester) async {
    var changes = 0;
    await _pumpDialog(
      tester,
      HotwordsDialog(
        initialEntries: const [],
        persist: false,
        pickImportFile: () async => null,
        pickExportFile: () async => null,
        onChanged: () => changes++,
      ),
    );
    await tester.tap(find.byKey(const ValueKey('hotwords-import-csv')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('hotwords-export-csv')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('hotwords-message')), findsNothing);
    expect(changes, 0);
  });

  testWidgets('CSV template button exports HotwordCsv.sampleTemplate()', (
    tester,
  ) async {
    String? exported;
    await _pumpDialog(
      tester,
      HotwordsDialog(
        initialEntries: [_entry('Anker', id: 'a')],
        persist: false,
        writeCsvForExport: (csv) async {
          exported = csv;
          return true;
        },
      ),
    );

    final button = find.byKey(const ValueKey('hotwords-export-template-csv'));
    expect(button, findsOneWidget);
    expect(find.descendant(of: button, matching: find.byType(Text)), findsOneWidget);

    await tester.tap(button);
    await tester.pumpAndSettle();

    expect(exported, HotwordCsv.sampleTemplate());
    expect(find.text('已导出 CSV 模板'), findsOneWidget);
  });

  testWidgets('CSV template failure is localized and cancel is a no-op', (
    tester,
  ) async {
    await _pumpDialog(
      tester,
      HotwordsDialog(
        initialEntries: const [],
        persist: false,
        writeCsvForExport: (csv) async => false,
      ),
    );
    await tester.tap(
      find.byKey(const ValueKey('hotwords-export-template-csv')),
    );
    await tester.pumpAndSettle();
    expect(find.text('导出 CSV 失败'), findsOneWidget);

    await _pumpDialog(
      tester,
      HotwordsDialog(
        key: UniqueKey(),
        initialEntries: const [],
        persist: false,
        pickExportFile: () async => null,
      ),
    );
    await tester.tap(
      find.byKey(const ValueKey('hotwords-export-template-csv')),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('hotwords-message')), findsNothing);
  });

  testWidgets(
    'HotwordsDialog overrides 440 pt global dialog cap at 980 pt viewport',
    (tester) async {
      await _pumpDialog(
        tester,
        HotwordsDialog(initialEntries: [_entry('Anker', id: 'a')], persist: false),
        size: const Size(980, 800),
      );
      final dialogSurface = find.descendant(
        of: find.byKey(const ValueKey('hotwords-dialog')),
        matching: find.byType(Material),
      ).first;
      expect(tester.getSize(dialogSurface).width, greaterThan(440));
      expect(tester.getSize(dialogSurface).width, lessThanOrEqualTo(600));
    },
  );

  testWidgets(
    'edit validation attaches inline errorText on edit field and Enter submits add and edit',
    (tester) async {
      await _pumpDialog(
        tester,
        HotwordsDialog(initialEntries: [_entry('Anker', id: 'a')], persist: false),
      );

      // Enter in add term field submits directly.
      await tester.enterText(
        find.byKey(const ValueKey('hotwords-add-term')),
        'D3200',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(find.text('D3200'), findsOneWidget);

      // Enter in add note field also submits directly.
      await tester.enterText(
        find.byKey(const ValueKey('hotwords-add-term')),
        'Typeless',
      );
      await tester.enterText(
        find.byKey(const ValueKey('hotwords-add-note')),
        'dictation',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(find.text('Typeless'), findsOneWidget);
      expect(find.text('dictation'), findsOneWidget);

      // Edit validation attaches inline errorText to hotwords-edit-term (not top message).
      await tester.tap(find.byKey(const ValueKey('hotwords-edit-a')));
      await tester.pump();
      await tester.enterText(
        find.byKey(const ValueKey('hotwords-edit-term')),
        'D3200',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      final editField = tester.widget<TextField>(
        find.byKey(const ValueKey('hotwords-edit-term')),
      );
      expect(editField.decoration?.errorText, '热词已存在');
      expect(find.byKey(const ValueKey('hotwords-message')), findsNothing);

      // Enter on valid edit note submits cleanly.
      await tester.enterText(
        find.byKey(const ValueKey('hotwords-edit-term')),
        'Anker Work',
      );
      await tester.enterText(
        find.byKey(const ValueKey('hotwords-edit-note')),
        'brand',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(find.byKey(const ValueKey('hotwords-edit-term')), findsNothing);
      expect(find.text('Anker Work'), findsOneWidget);
      expect(find.text('brand'), findsOneWidget);
    },
  );

  testWidgets(
    'corrupt hotwords.json shows warning banner, refuses silent overwrite, and supports explicit confirm or reset',
    (tester) async {
      final root = await tester.runAsync(
        () => installAppTestRoot('hotwords_corrupt_dialog_'),
      );
      addTearDown(() async {
        HotwordStore.debugResetForTesting();
        await removeAppTestRoot(root!);
      });
      final file = await tester.runAsync(
        () => AppPaths.documentsFile(HotwordStore.fileName),
      );
      await tester.runAsync(() async {
        await file!.parent.create(recursive: true);
        await file.writeAsString('{corrupt json');
        HotwordStore.debugResetForTesting();
      });

      Future<void> waitUntil(
        bool Function() predicate, {
        required String reason,
      }) async {
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (!predicate()) {
          if (DateTime.now().isAfter(deadline)) {
            fail('timed out waiting for $reason');
          }
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump();
        }
      }

      final observedCountsOnChanged = <int>[];
      await _pumpDialog(
        tester,
        HotwordsDialog(
          onChanged: () {
            observedCountsOnChanged.add(
              HotwordStore.currentEntries.where((e) => e.enabled).length,
            );
          },
        ),
      );
      await waitUntil(
        () => find.byKey(const ValueKey('hotwords-corrupt-banner')).evaluate().isNotEmpty,
        reason: 'corrupt hotwords banner',
      );

      expect(
        find.byKey(const ValueKey('hotwords-corrupt-banner')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-overwrite')),
        findsOneWidget,
      );

      // Trying to add while corrupt opens explicit confirmation dialog.
      await tester.enterText(
        find.byKey(const ValueKey('hotwords-add-term')),
        'Anker',
      );
      await tester.tap(find.byKey(const ValueKey('hotwords-add-button')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-confirm-dialog')),
        findsOneWidget,
      );

      // Cancelling leaves the corrupt file untouched on disk.
      await tester.tap(
        find.byKey(const ValueKey('hotwords-corrupt-confirm-cancel')),
      );
      await tester.pumpAndSettle();
      expect(
        await tester.runAsync(() => file!.readAsString()),
        '{corrupt json',
      );
      expect(observedCountsOnChanged, isEmpty);

      // Confirming overwrites with allowOverwriteCorrupt: true and fires onChanged AFTER save.
      await tester.tap(find.byKey(const ValueKey('hotwords-add-button')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('hotwords-corrupt-confirm-ok')),
      );
      await waitUntil(
        () => observedCountsOnChanged.isNotEmpty,
        reason: 'corrupt overwrite save & onChanged',
      );

      expect(
        find.byKey(const ValueKey('hotwords-corrupt-banner')),
        findsNothing,
      );
      expect(find.text('Anker'), findsOneWidget);
      expect(observedCountsOnChanged, [1]);

      // Corrupt again and test direct reset & overwrite button.
      await tester.runAsync(() async {
        await file!.writeAsString('not-json');
        HotwordStore.debugResetForTesting();
      });
      await _pumpDialog(tester, HotwordsDialog(key: UniqueKey()));
      await waitUntil(
        () => find.byKey(const ValueKey('hotwords-corrupt-banner')).evaluate().isNotEmpty,
        reason: 'second corrupt hotwords banner',
      );
      await tester.tap(
        find.byKey(const ValueKey('hotwords-corrupt-overwrite')),
      );
      await waitUntil(
        () =>
            !HotwordStore.lastLoadCorrupt &&
            find.byKey(const ValueKey('hotwords-corrupt-banner')).evaluate().isEmpty,
        reason: 'corrupt reset & overwrite',
      );
      final savedText = await tester.runAsync(() => file!.readAsString());
      expect(savedText, contains('"entries"'));

      var drained = false;
      unawaited(HotwordStore.debugDrainPendingWrites().then((_) => drained = true));
      await waitUntil(() => drained, reason: 'drain HotwordStore writes');
      await tester.runAsync(
        () => Zone.root.run(
          () => HotwordStore.save(
            const <HotwordEntry>[],
            allowOverwriteCorrupt: true,
          ),
        ),
      );
    },
  );
}
