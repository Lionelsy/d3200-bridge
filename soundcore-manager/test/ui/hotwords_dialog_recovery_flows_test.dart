// Recovery flows for the hotword dictionary dialog: handler entry guards
// invoked while the dialog is loading, the failed-state CSV import path, bulk
// and edit conflicts, and a conflict reload that lands on a damaged file.
// Every test runs against a temporary app root with synthetic data; copy is
// asserted through the localization lookups.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/state/hotword_store.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/settings_screen/hotwords_dialog.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/app_test_root.dart';

final AppLocalizations _zh = lookupAppLocalizations(const Locale('zh'));

HotwordEntry _entry(String term, {String? id, String note = ''}) =>
    HotwordEntry(id: id ?? 'id_$term', term: term, note: note);

String _jsonOf(List<HotwordEntry> entries) =>
    jsonEncode(HotwordStore.encode(entries));

/// Installs a temporary app root, resets the hotword store and registers a
/// complete teardown (drain, reset, remove).
Future<File> _installRoot(WidgetTester tester) async {
  final root = await tester.runAsync(() async {
    final installed = await installAppTestRoot('hotwords_recovery_');
    HotwordStore.debugResetForTesting();
    unawaited(HotwordStore.debugDrainPendingWrites());
    return installed;
  });
  final file = await tester.runAsync(
    () => AppPaths.documentsFile(HotwordStore.fileName),
  );
  addTearDown(() async {
    try {
      await HotwordStore.debugDrainPendingWrites().timeout(
        const Duration(seconds: 2),
      );
    } catch (_) {
      // A failed test may leave a write pending; teardown still resets and
      // removes the temporary root.
    }
    HotwordStore.debugResetForTesting();
    await removeAppTestRoot(root);
  });
  return file!;
}

Future<void> _seed(WidgetTester tester, File file, String raw) async {
  await tester.runAsync(() async {
    await file.parent.create(recursive: true);
    await file.writeAsString(raw, flush: true);
  });
}

Future<void> _pump(
  WidgetTester tester,
  List<Widget> dialogs, {
  Size size = const Size(1900, 1400),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  AppL10n.apply(const Locale('zh'));
  addTearDown(() => AppL10n.apply(const Locale('zh')));
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light,
      locale: const Locale('zh'),
      supportedLocales: AppL10n.supportedLocales,
      localizationsDelegates: AppL10n.delegates,
      home: Scaffold(body: Row(children: dialogs)),
    ),
  );
  await tester.pump();
}

Future<void> _waitUntil(
  WidgetTester tester,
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

Finder _in(String dialogKey, Finder matching) =>
    find.descendant(of: find.byKey(ValueKey(dialogKey)), matching: matching);

Finder _inKey(String dialogKey, String key) =>
    _in(dialogKey, find.byKey(ValueKey(key)));

Finder _rowsIn(String dialogKey) => _in(
  dialogKey,
  find.byWidgetPredicate((widget) {
    final key = widget.key;
    return key is ValueKey<String> && key.value.startsWith('hotwords-entry-');
  }),
);

List<String> _rowTexts(WidgetTester tester, Finder rows) {
  final texts = <String>[];
  for (final element
      in find.descendant(of: rows, matching: find.byType(Text)).evaluate()) {
    final widget = element.widget as Text;
    final value = widget.data ?? widget.textSpan?.toPlainText() ?? '';
    if (value.isNotEmpty) texts.add(value);
  }
  return texts;
}

bool _spinnerIn(String dialogKey) => _in(
  dialogKey,
  find.byType(CircularProgressIndicator),
).evaluate().isNotEmpty;

bool _readyIn(WidgetTester tester, String dialogKey) {
  final add = _inKey(dialogKey, 'hotwords-add-button');
  if (add.evaluate().length != 1) return false;
  return !_spinnerIn(dialogKey) &&
      tester.widget<ButtonStyleButton>(add).onPressed != null;
}

String _field(WidgetTester tester, Finder finder) =>
    tester.widget<TextField>(finder).controller?.text ?? '';

ButtonStyleButton _button(WidgetTester tester, Finder finder) =>
    tester.widget<ButtonStyleButton>(finder);

void main() {
  testWidgets(
    'captured handler callbacks invoked during a conflict reload do nothing',
    (tester) async {
      final file = await _installRoot(tester);
      await _seed(
        tester,
        file,
        _jsonOf(<HotwordEntry>[_entry('seed', id: 'seed')]),
      );
      var changesA = 0;
      var changesB = 0;
      var importReads = 0;
      var exportWrites = 0;
      await _pump(tester, [
        HotwordsDialog(
          key: const ValueKey('dialog-a'),
          onChanged: () => changesA++,
        ),
        HotwordsDialog(
          key: const ValueKey('dialog-b'),
          onChanged: () => changesB++,
          readCsvForImport: () async {
            importReads++;
            return 'term,note,enabled\r\nimported,note,true\r\n';
          },
          writeCsvForExport: (csv) async {
            exportWrites++;
            return true;
          },
        ),
      ]);
      await _waitUntil(
        tester,
        () => _readyIn(tester, 'dialog-a') && _readyIn(tester, 'dialog-b'),
        reason: 'both dialogs loaded',
      );
      // A saves alpha and wins the write.
      await tester.enterText(_inKey('dialog-a', 'hotwords-add-term'), 'alpha');
      await tester.tap(_inKey('dialog-a', 'hotwords-add-button'));
      await _waitUntil(tester, () => changesA == 1, reason: 'A saved alpha');
      final savedBytes = file.readAsBytesSync();
      expect(savedBytes, isNotEmpty);

      // Capture every enabled callback in B while it is ready.
      final addCb = _button(
        tester,
        _inKey('dialog-b', 'hotwords-add-button'),
      ).onPressed!;
      final bulkCb = _button(
        tester,
        _inKey('dialog-b', 'hotwords-bulk-button'),
      ).onPressed!;
      final importCb = _button(
        tester,
        _inKey('dialog-b', 'hotwords-import-csv'),
      ).onPressed!;
      final exportCb = _button(
        tester,
        _inKey('dialog-b', 'hotwords-export-csv'),
      ).onPressed!;
      final templateCb = _button(
        tester,
        _inKey('dialog-b', 'hotwords-export-template-csv'),
      ).onPressed!;
      final toggleCb = tester
          .widget<AppSwitch>(_inKey('dialog-b', 'hotwords-toggle-seed'))
          .onChanged!;
      final editCb = tester
          .widget<IconButton>(_inKey('dialog-b', 'hotwords-edit-seed'))
          .onPressed!;
      final deleteCb = tester
          .widget<IconButton>(_inKey('dialog-b', 'hotwords-delete-seed'))
          .onPressed!;

      await tester.enterText(_inKey('dialog-b', 'hotwords-add-term'), 'beta');
      await tester.enterText(
        _inKey('dialog-b', 'hotwords-bulk-input'),
        'b1\nb2',
      );
      // Trigger B's stale write; it reloads instead of overwriting.
      await tester.tap(_inKey('dialog-b', 'hotwords-add-button'));
      await tester.pump();
      var invokedWhileLoading = false;
      for (var round = 0; round < 50; round++) {
        if (_spinnerIn('dialog-b')) {
          invokedWhileLoading = true;
          addCb();
          bulkCb();
          importCb();
          templateCb();
          exportCb();
          toggleCb(false);
          editCb();
          deleteCb();
          await tester.pump();
          break;
        }
        if (_readyIn(tester, 'dialog-b')) break;
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 1)),
        );
        await tester.pump();
      }
      expect(
        invokedWhileLoading,
        isTrue,
        reason: 'the conflict reload must expose a loading window',
      );
      expect(importReads, 0, reason: 'handler guards must block CSV import');
      expect(exportWrites, 0, reason: 'handler guards must block CSV export');
      expect(_inKey('dialog-b', 'hotwords-edit-term'), findsNothing);

      await _waitUntil(
        tester,
        () => _readyIn(tester, 'dialog-b'),
        reason: 'dialog B reloaded',
      );
      expect(_inKey('dialog-b', 'hotwords-edit-term'), findsNothing);
      expect(file.readAsBytesSync(), savedBytes);
      expect(changesB, 0);
      expect(_inKey('dialog-b', 'hotwords-toggle-seed'), findsOneWidget);
      expect(
        _in('dialog-b', find.text(_zh.hotwordsReloadedAfterConflict)),
        findsOneWidget,
      );
      expect(importReads, 0);
      expect(exportWrites, 0);
      expect(_field(tester, _inKey('dialog-b', 'hotwords-add-term')), 'beta');
    },
  );

  testWidgets(
    'captured add and reset callbacks invoked during a retry read do nothing',
    (tester) async {
      final file = await _installRoot(tester);
      const damaged = '{corrupt json';
      await _seed(tester, file, damaged);
      var changes = 0;
      await _pump(tester, [HotwordsDialog(onChanged: () => changes++)]);
      await _waitUntil(
        tester,
        () => find
            .byKey(const ValueKey('hotwords-corrupt-banner'))
            .evaluate()
            .isNotEmpty,
        reason: 'failed hotwords state',
      );
      final addCb = _button(
        tester,
        find.byKey(const ValueKey('hotwords-add-button')),
      ).onPressed!;
      final resetCb = _button(
        tester,
        find.byKey(const ValueKey('hotwords-corrupt-overwrite')),
      ).onPressed!;
      await tester.enterText(
        find.byKey(const ValueKey('hotwords-add-term')),
        'typed',
      );
      await tester.tap(find.byKey(const ValueKey('hotwords-retry-load')));
      addCb();
      resetCb();
      await tester.pump();
      expect(addCb, isNotNull);
      expect(resetCb, isNotNull);
      expect(
        _spinnerIn('hotwords-dialog'),
        isTrue,
        reason: 'the retry shows the loading spinner',
      );
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-confirm-dialog')),
        findsNothing,
        reason: 'the blocked Add must not open the overwrite confirmation',
      );
      await _waitUntil(
        tester,
        () =>
            find
                .byKey(const ValueKey('hotwords-load-failed'))
                .evaluate()
                .isNotEmpty &&
            !_spinnerIn('hotwords-dialog'),
        reason: 'retry finished in the failed state',
      );
      expect(changes, 0);
      expect(file.readAsStringSync(), damaged);
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-banner')),
        findsOneWidget,
      );
      expect(
        _field(tester, find.byKey(const ValueKey('hotwords-add-term'))),
        'typed',
        reason: 'typed text survives a retry',
      );
    },
  );

  testWidgets(
    'failed-state CSV import confirms, cancels and conflicts safely',
    (tester) async {
      final file = await _installRoot(tester);
      const damaged = '{corrupt json';
      await _seed(tester, file, damaged);
      var changes = 0;
      var reads = 0;
      Future<String?> readCsv() async {
        reads++;
        return '\uFEFFterm,note,enabled\r\nimported,note,true\r\n';
      }

      await _pump(tester, [
        HotwordsDialog(onChanged: () => changes++, readCsvForImport: readCsv),
      ]);
      await _waitUntil(
        tester,
        () => find
            .byKey(const ValueKey('hotwords-corrupt-banner'))
            .evaluate()
            .isNotEmpty,
        reason: 'failed hotwords state',
      );

      // Cancel writes nothing and calls no onChanged.
      await tester.tap(find.byKey(const ValueKey('hotwords-import-csv')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-confirm-dialog')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey('hotwords-corrupt-confirm-cancel')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-confirm-dialog')),
        findsNothing,
      );
      expect(file.readAsStringSync(), damaged);
      expect(changes, 0);
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-banner')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('hotwords-load-failed')),
        findsOneWidget,
      );

      // Confirm writes the imported entries.
      await tester.tap(find.byKey(const ValueKey('hotwords-import-csv')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-confirm-dialog')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey('hotwords-corrupt-confirm-ok')),
      );
      await _waitUntil(tester, () => changes == 1, reason: 'import saved');
      await tester.pumpAndSettle();
      expect(reads, 2);
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-banner')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('hotwords-load-failed')), findsNothing);
      expect(
        _rowTexts(tester, _rowsIn('hotwords-dialog')),
        unorderedEquals(<String>['imported', 'note']),
      );
      expect(HotwordStore.currentEntries.map((e) => e.term).toList(), <String>[
        'imported',
      ]);

      // A file repaired before the confirmation conflicts without overwriting.
      await tester.runAsync(() async {
        HotwordStore.debugResetForTesting();
        await file.writeAsString('{corrupt again', flush: true);
      });
      await _pump(tester, [
        HotwordsDialog(
          key: UniqueKey(),
          onChanged: () => changes++,
          readCsvForImport: readCsv,
        ),
      ]);
      await _waitUntil(
        tester,
        () =>
            changes == 1 &&
            find
                .byKey(const ValueKey('hotwords-corrupt-banner'))
                .evaluate()
                .isNotEmpty,
        reason: 'second failed hotwords state',
      );
      await tester.tap(find.byKey(const ValueKey('hotwords-import-csv')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-confirm-dialog')),
        findsOneWidget,
      );
      final repairedRaw = _jsonOf(<HotwordEntry>[
        _entry('repaired', id: 'repaired'),
      ]);
      await tester.runAsync(() => file.writeAsString(repairedRaw, flush: true));
      final repairedBytes = file.readAsBytesSync();
      await tester.tap(
        find.byKey(const ValueKey('hotwords-corrupt-confirm-ok')),
      );
      await _waitUntil(
        tester,
        () =>
            find.text(_zh.hotwordsReloadedAfterConflict).evaluate().isNotEmpty,
        reason: 'import conflict reload',
      );
      await tester.pumpAndSettle();
      expect(file.readAsBytesSync(), repairedBytes);
      expect(changes, 1, reason: 'a conflict reload must not call onChanged');
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-banner')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('hotwords-load-failed')), findsNothing);
      expect(
        find.byKey(const ValueKey('hotwords-entry-repaired')),
        findsOneWidget,
      );
    },
  );

  testWidgets('bulk and edit conflicts keep typed text and stay in edit mode', (
    tester,
  ) async {
    final file = await _installRoot(tester);
    await _seed(
      tester,
      file,
      _jsonOf(<HotwordEntry>[_entry('seed', id: 'seed')]),
    );
    var changesA = 0;
    var changesB = 0;
    await _pump(tester, [
      HotwordsDialog(
        key: const ValueKey('dialog-a'),
        onChanged: () => changesA++,
      ),
      HotwordsDialog(
        key: const ValueKey('dialog-b'),
        onChanged: () => changesB++,
      ),
    ]);
    await _waitUntil(
      tester,
      () => _readyIn(tester, 'dialog-a') && _readyIn(tester, 'dialog-b'),
      reason: 'both dialogs loaded',
    );
    await tester.enterText(_inKey('dialog-a', 'hotwords-add-term'), 'alpha');
    await tester.tap(_inKey('dialog-a', 'hotwords-add-button'));
    await _waitUntil(tester, () => changesA == 1, reason: 'A saved alpha');

    // B's bulk add conflicts, keeps its text, and succeeds on the retry.
    await tester.enterText(_inKey('dialog-b', 'hotwords-bulk-input'), 'b1\nb2');
    await tester.tap(_inKey('dialog-b', 'hotwords-bulk-button'));
    await _waitUntil(
      tester,
      () => _in(
        'dialog-b',
        find.text(_zh.hotwordsReloadedAfterConflict),
      ).evaluate().isNotEmpty,
      reason: 'B bulk conflict reload',
    );
    expect(changesB, 0);
    expect(HotwordStore.currentEntries.map((e) => e.term).toList(), <String>[
      'seed',
      'alpha',
    ]);
    expect(_field(tester, _inKey('dialog-b', 'hotwords-bulk-input')), 'b1\nb2');
    expect(
      _rowTexts(tester, _rowsIn('dialog-b')),
      unorderedEquals(<String>['seed', 'alpha']),
    );
    await tester.tap(_inKey('dialog-b', 'hotwords-bulk-button'));
    await _waitUntil(tester, () => changesB == 1, reason: 'B bulk saved');
    expect(HotwordStore.currentEntries.map((e) => e.term).toList(), <String>[
      'seed',
      'alpha',
      'b1',
      'b2',
    ]);
    expect(_field(tester, _inKey('dialog-b', 'hotwords-bulk-input')), isEmpty);

    // A's edit conflicts, keeps the edit row and its text, then saves.
    await tester.ensureVisible(_inKey('dialog-a', 'hotwords-edit-seed'));
    await tester.pump();
    await tester.tap(_inKey('dialog-a', 'hotwords-edit-seed'));
    await tester.pump();
    await tester.enterText(_inKey('dialog-a', 'hotwords-edit-term'), 'seeded');
    await tester.enterText(
      _inKey('dialog-a', 'hotwords-edit-note'),
      'edited note',
    );
    await tester.tap(_inKey('dialog-a', 'hotwords-edit-save'));
    await _waitUntil(
      tester,
      () => _in(
        'dialog-a',
        find.text(_zh.hotwordsReloadedAfterConflict),
      ).evaluate().isNotEmpty,
      reason: 'A edit conflict reload',
    );
    await tester.pumpAndSettle();
    expect(changesA, 1);
    expect(HotwordStore.currentEntries.map((e) => e.term).toList(), <String>[
      'seed',
      'alpha',
      'b1',
      'b2',
    ]);
    expect(_inKey('dialog-a', 'hotwords-edit-term'), findsOneWidget);
    expect(_field(tester, _inKey('dialog-a', 'hotwords-edit-term')), 'seeded');
    expect(
      _field(tester, _inKey('dialog-a', 'hotwords-edit-note')),
      'edited note',
    );
    await tester.tap(_inKey('dialog-a', 'hotwords-edit-save'));
    await _waitUntil(tester, () => changesA == 2, reason: 'A edit saved');
    expect(_inKey('dialog-a', 'hotwords-edit-term'), findsNothing);
    final entries = HotwordStore.currentEntries;
    expect(entries.map((e) => e.term).toList(), <String>[
      'seeded',
      'alpha',
      'b1',
      'b2',
    ]);
    expect(entries.firstWhere((e) => e.id == 'seed').note, 'edited note');
    expect(changesA, 2);
  });

  testWidgets(
    'conflict reload onto a damaged file shows the failed state and keeps its message',
    (tester) async {
      final file = await _installRoot(tester);
      await _seed(
        tester,
        file,
        _jsonOf(<HotwordEntry>[_entry('seed', id: 'seed')]),
      );
      var changesA = 0;
      var changesB = 0;
      await _pump(tester, [
        HotwordsDialog(
          key: const ValueKey('dialog-a'),
          onChanged: () => changesA++,
        ),
        HotwordsDialog(
          key: const ValueKey('dialog-b'),
          onChanged: () => changesB++,
        ),
      ]);
      await _waitUntil(
        tester,
        () => _readyIn(tester, 'dialog-a') && _readyIn(tester, 'dialog-b'),
        reason: 'both dialogs loaded',
      );
      await tester.enterText(_inKey('dialog-a', 'hotwords-add-term'), 'alpha');
      await tester.tap(_inKey('dialog-a', 'hotwords-add-button'));
      await _waitUntil(tester, () => changesA == 1, reason: 'A saved alpha');

      const damaged = '{broken after save';
      await tester.runAsync(() => file.writeAsString(damaged, flush: true));
      await tester.enterText(_inKey('dialog-b', 'hotwords-add-term'), 'beta');
      await tester.tap(_inKey('dialog-b', 'hotwords-add-button'));
      await _waitUntil(
        tester,
        () =>
            _in(
              'dialog-b',
              find.byKey(const ValueKey('hotwords-corrupt-banner')),
            ).evaluate().isNotEmpty &&
            _in(
              'dialog-b',
              find.text(_zh.hotwordsReloadedAfterConflict),
            ).evaluate().isNotEmpty,
        reason: 'B conflict reload onto the damaged file',
      );
      await tester.pumpAndSettle();
      expect(
        _in('dialog-b', find.byKey(const ValueKey('hotwords-load-failed'))),
        findsOneWidget,
      );
      expect(
        _in('dialog-b', find.text(_zh.hotwordsLoadFailedState)),
        findsOneWidget,
      );
      expect(
        _in('dialog-b', find.byKey(const ValueKey('hotwords-empty'))),
        findsNothing,
      );
      expect(
        _in('dialog-b', find.text(_zh.hotwordsReloadedAfterConflict)),
        findsOneWidget,
      );
      expect(file.readAsStringSync(), damaged);
      final backup = File('${file.path}.corrupt.bak');
      expect(backup.readAsStringSync(), damaged);
      expect(changesB, 0);
      expect(_field(tester, _inKey('dialog-b', 'hotwords-add-term')), 'beta');

      // Repair externally, retry, and add the kept term.
      await tester.runAsync(
        () => file.writeAsString(
          _jsonOf(<HotwordEntry>[_entry('repaired', id: 'repaired')]),
          flush: true,
        ),
      );
      await tester.tap(_inKey('dialog-b', 'hotwords-retry-load'));
      await _waitUntil(
        tester,
        () => _in(
          'dialog-b',
          find.byKey(const ValueKey('hotwords-entry-repaired')),
        ).evaluate().isNotEmpty,
        reason: 'B retry loaded the repaired entries',
      );
      expect(
        _in('dialog-b', find.byKey(const ValueKey('hotwords-corrupt-banner'))),
        findsNothing,
      );
      await tester.tap(_inKey('dialog-b', 'hotwords-add-button'));
      await _waitUntil(tester, () => changesB == 1, reason: 'B added beta');
      expect(HotwordStore.currentEntries.map((e) => e.term).toList(), <String>[
        'repaired',
        'beta',
      ]);

      // A still holds its stale revision and conflicts without overwriting.
      await tester.enterText(_inKey('dialog-a', 'hotwords-add-term'), 'delta');
      await tester.tap(_inKey('dialog-a', 'hotwords-add-button'));
      await _waitUntil(
        tester,
        () => _in(
          'dialog-a',
          find.text(_zh.hotwordsReloadedAfterConflict),
        ).evaluate().isNotEmpty,
        reason: 'A conflict reload',
      );
      await tester.pumpAndSettle();
      expect(HotwordStore.currentEntries.map((e) => e.term).toList(), <String>[
        'repaired',
        'beta',
      ]);
      expect(changesA, 1);
      expect(_field(tester, _inKey('dialog-a', 'hotwords-add-term')), 'delta');
    },
  );
}
