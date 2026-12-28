import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/state/hotword_csv.dart';
import 'package:anker_recorder/state/hotword_store.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/settings_screen/hotwords_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/app_test_root.dart';

final AppLocalizations _zh = lookupAppLocalizations(const Locale('zh'));
final AppLocalizations _en = lookupAppLocalizations(const Locale('en'));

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

String _jsonOf(List<HotwordEntry> entries) =>
    jsonEncode(HotwordStore.encode(entries));

/// Installs a temporary app test root, resets the hotword store and registers
/// a complete teardown (drain, reset, remove).
Future<File> _installRoot(WidgetTester tester) async {
  final root = await tester.runAsync(() async {
    final installed = await installAppTestRoot('hotwords_guard_');
    HotwordStore.debugResetForTesting();
    // Read the lazy static chain here so it is created on the real async
    // zone instead of inside this file's first widget test zone.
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
      // A failed test may leave a write chained in a finished zone; teardown
      // must still reset the store and remove the temporary root.
    }
    HotwordStore.debugResetForTesting();
    await removeAppTestRoot(root);
  });
  return file!;
}

/// Runs [body] and then re-anchors the static hotword save chain on the root
/// zone while this test's zone is still alive, so a write chained in this
/// test's zone cannot block a later test.
Future<void> _withStoreAnchor(
  WidgetTester tester,
  Future<void> Function() body,
) async {
  try {
    await body();
  } finally {
    var anchored = false;
    unawaited(
      Zone.root
          .run(
            () => HotwordStore.save(
              const <HotwordEntry>[],
              allowOverwriteCorrupt: true,
            ),
          )
          .then<void>(
            (_) => anchored = true,
            onError: (Object _, StackTrace _) {
              anchored = true;
            },
          ),
    );
    for (var i = 0; i < 200 && !anchored; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
    }
  }
}

Future<void> _writeFile(WidgetTester tester, File file, String raw) async {
  await tester.runAsync(() async {
    await file.parent.create(recursive: true);
    await file.writeAsString(raw, flush: true);
  });
}

Future<void> _pumpDialog(
  WidgetTester tester,
  Widget dialog, {
  Size size = const Size(1100, 1000),
  AppLocale locale = AppLocale.zh,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final resolved = locale.flutterLocale ?? const Locale('zh');
  AppL10n.apply(resolved);
  addTearDown(() => AppL10n.apply(const Locale('zh')));
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light,
      locale: resolved,
      supportedLocales: AppL10n.supportedLocales,
      localizationsDelegates: AppL10n.delegates,
      home: Scaffold(body: dialog),
    ),
  );
  await tester.pump();
}

Future<void> _pumpTwoDialogs(
  WidgetTester tester,
  Widget dialogA,
  Widget dialogB,
) async {
  tester.view.physicalSize = const Size(1900, 1400);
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
      home: Scaffold(body: Row(children: <Widget>[dialogA, dialogB])),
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

Finder _entryRows() => find.byWidgetPredicate((widget) {
  final key = widget.key;
  return key is ValueKey<String> && key.value.startsWith('hotwords-entry-');
});

Finder _entryRowsIn(String dialogKey) => _in(dialogKey, _entryRows());

bool _hasKey(String key) => find.byKey(ValueKey(key)).evaluate().isNotEmpty;

bool _spinnerShown() => find
    .descendant(
      of: find.byKey(const ValueKey('hotwords-dialog')),
      matching: find.byType(CircularProgressIndicator),
    )
    .evaluate()
    .isNotEmpty;

bool _dialogLoaded(WidgetTester tester) {
  final add = find.byKey(const ValueKey('hotwords-add-button'));
  if (add.evaluate().length != 1) return false;
  return !_spinnerShown() &&
      tester.widget<ButtonStyleButton>(add).onPressed != null;
}

bool _dialogReadyIn(WidgetTester tester, String dialogKey) {
  final add = _inKey(dialogKey, 'hotwords-add-button');
  if (add.evaluate().length != 1) return false;
  return _in(
        dialogKey,
        find.byType(CircularProgressIndicator),
      ).evaluate().isEmpty &&
      tester.widget<ButtonStyleButton>(add).onPressed != null;
}

VoidCallback? _onPressed(WidgetTester tester, Finder finder) =>
    tester.widget<ButtonStyleButton>(finder).onPressed;

ValueChanged<String>? _onSubmitted(WidgetTester tester, Finder finder) =>
    tester.widget<TextField>(finder).onSubmitted;

String _fieldText(WidgetTester tester, Finder finder) =>
    tester.widget<TextField>(finder).controller?.text ?? '';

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

Future<List<HotwordEntry>> _diskEntries(WidgetTester tester, File file) async {
  final entries = await tester.runAsync(() async {
    final raw = jsonDecode(await file.readAsString());
    return HotwordStore.decode(raw);
  });
  return entries!;
}

Future<List<String>> _diskTerms(WidgetTester tester, File file) async =>
    (await _diskEntries(tester, file)).map((e) => e.term).toList();

void _expectButtonLabel(WidgetTester tester, String key, String label) {
  final button = find.byKey(ValueKey(key));
  expect(button, findsOneWidget, reason: 'button $key must exist');
  expect(
    find.descendant(of: button, matching: find.text(label)),
    findsOneWidget,
    reason: 'button $key must be labelled with its localized action',
  );
}

void _expectFailedLine(String expectedCopy) {
  final failed = find.byKey(const ValueKey('hotwords-load-failed'));
  expect(
    failed,
    findsOneWidget,
    reason: 'the failed state must show the keyed failed line',
  );
  expect(
    find.descendant(
      of: failed,
      matching: find.text(expectedCopy),
      matchRoot: true,
    ),
    findsOneWidget,
    reason: 'the failed line must render the localized failed-state copy',
  );
}

void main() {
  testWidgets('slow load disables every write and never overwrites the file', (
    tester,
  ) async {
    final file = await _installRoot(tester);
    final seedBytes = utf8.encode(
      _jsonOf(<HotwordEntry>[_entry('original', id: 'original')]),
    );
    await tester.runAsync(() => file.writeAsBytes(seedBytes, flush: true));
    final before = file.readAsBytesSync();
    expect(before, seedBytes);

    var changes = 0;
    var importReads = 0;
    var exportWrites = 0;
    await _pumpDialog(
      tester,
      HotwordsDialog(
        onChanged: () => changes++,
        readCsvForImport: () async {
          importReads++;
          return '\uFEFFterm,note,enabled\r\nimported,note,true\r\n';
        },
        writeCsvForExport: (csv) async {
          exportWrites++;
          return true;
        },
      ),
    );

    expect(
      _spinnerShown(),
      isTrue,
      reason: 'the first pump must still be loading the dictionary',
    );
    expect(
      _onPressed(tester, find.byKey(const ValueKey('hotwords-add-button'))),
      isNull,
      reason: 'Add must be disabled while loading',
    );
    expect(
      _onPressed(tester, find.byKey(const ValueKey('hotwords-bulk-button'))),
      isNull,
      reason: 'bulk add must be disabled while loading',
    );
    expect(
      _onPressed(tester, find.byKey(const ValueKey('hotwords-import-csv'))),
      isNull,
      reason: 'CSV import must be disabled while loading',
    );
    expect(
      _onPressed(tester, find.byKey(const ValueKey('hotwords-export-csv'))),
      isNull,
      reason: 'CSV export must be disabled while loading',
    );
    expect(
      _onPressed(
        tester,
        find.byKey(const ValueKey('hotwords-export-template-csv')),
      ),
      isNull,
      reason: 'CSV template export must be disabled while loading',
    );
    expect(
      _onSubmitted(tester, find.byKey(const ValueKey('hotwords-add-term'))),
      isNull,
      reason: 'Enter in the add-term field must not submit while loading',
    );
    expect(
      _onSubmitted(tester, find.byKey(const ValueKey('hotwords-add-note'))),
      isNull,
      reason: 'Enter in the add-note field must not submit while loading',
    );
    expect(find.byKey(const ValueKey('hotwords-empty')), findsNothing);
    expect(find.byKey(const ValueKey('hotwords-load-failed')), findsNothing);
    expect(find.byKey(const ValueKey('hotwords-corrupt-banner')), findsNothing);

    await tester.enterText(
      find.byKey(const ValueKey('hotwords-add-term')),
      'new',
    );
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey('hotwords-add-note')),
      'typed note',
    );
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey('hotwords-bulk-input')),
      'bulk one\nbulk two',
    );
    await tester.pump();

    await tester.tap(
      find.byKey(const ValueKey('hotwords-add-button')),
      warnIfMissed: false,
    );
    await tester.tap(
      find.byKey(const ValueKey('hotwords-bulk-button')),
      warnIfMissed: false,
    );
    await tester.tap(
      find.byKey(const ValueKey('hotwords-import-csv')),
      warnIfMissed: false,
    );
    await tester.tap(
      find.byKey(const ValueKey('hotwords-export-csv')),
      warnIfMissed: false,
    );
    await tester.tap(
      find.byKey(const ValueKey('hotwords-export-template-csv')),
      warnIfMissed: false,
    );
    await tester.pump();

    expect(
      changes,
      0,
      reason: 'no write or notification may happen while loading',
    );
    expect(
      importReads,
      0,
      reason: 'CSV import reader must not run while loading',
    );
    expect(
      exportWrites,
      0,
      reason: 'CSV export writers must not run while loading',
    );
    expect(find.byKey(const ValueKey('hotwords-message')), findsNothing);
    expect(
      file.readAsBytesSync(),
      before,
      reason: 'the exact file bytes must be unchanged while loading',
    );
    expect(
      _fieldText(tester, find.byKey(const ValueKey('hotwords-add-term'))),
      'new',
    );
    expect(
      _fieldText(tester, find.byKey(const ValueKey('hotwords-add-note'))),
      'typed note',
    );
    expect(
      _fieldText(tester, find.byKey(const ValueKey('hotwords-bulk-input'))),
      'bulk one\nbulk two',
    );

    await _waitUntil(
      tester,
      () => _dialogLoaded(tester),
      reason: 'hotwords dialog loaded',
    );
    expect(find.byKey(const ValueKey('hotwords-corrupt-banner')), findsNothing);
    expect(find.byKey(const ValueKey('hotwords-empty')), findsNothing);
    expect(find.byKey(const ValueKey('hotwords-load-failed')), findsNothing);
    expect(_entryRows(), findsOneWidget);
    expect(
      find.byKey(const ValueKey('hotwords-entry-original')),
      findsOneWidget,
    );
    expect(_rowTexts(tester, _entryRows()), <String>['original']);
    expect(
      find.descendant(of: _entryRows(), matching: find.text('new')),
      findsNothing,
      reason: 'typed text must not be auto-submitted when the load completes',
    );
    expect(HotwordStore.currentEntries.map((e) => e.term).toList(), <String>[
      'original',
    ]);
    expect(
      file.readAsBytesSync(),
      before,
      reason: 'completing the load must not write the dictionary',
    );
    expect(
      _fieldText(tester, find.byKey(const ValueKey('hotwords-add-term'))),
      'new',
    );
    expect(
      _fieldText(tester, find.byKey(const ValueKey('hotwords-add-note'))),
      'typed note',
    );
    expect(
      _fieldText(tester, find.byKey(const ValueKey('hotwords-bulk-input'))),
      'bulk one\nbulk two',
    );

    await tester.tap(find.byKey(const ValueKey('hotwords-add-button')));
    await _waitUntil(
      tester,
      () => changes == 1,
      reason: 'add saved after load',
    );
    expect(changes, 1);
    expect(HotwordStore.currentEntries.map((e) => e.term).toList(), <String>[
      'original',
      'new',
    ]);
    expect(_entryRows(), findsNWidgets(2));
    expect(
      _rowTexts(tester, _entryRows()),
      unorderedEquals(<String>['original', 'new', 'typed note']),
    );
    expect(await _diskTerms(tester, file), <String>['original', 'new']);
  });

  testWidgets(
    'failed state shows explicit error, retry, reset and template actions',
    (tester) async {
      final file = await _installRoot(tester);
      const damaged = '{corrupt json';
      await _writeFile(tester, file, damaged);
      String? exported;
      var changes = 0;
      await _pumpDialog(
        tester,
        HotwordsDialog(
          onChanged: () => changes++,
          writeCsvForExport: (csv) async {
            exported = csv;
            return true;
          },
        ),
      );
      await _waitUntil(
        tester,
        () => _hasKey('hotwords-corrupt-banner'),
        reason: 'failed hotwords state',
      );

      expect(
        find.byKey(const ValueKey('hotwords-corrupt-banner')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('hotwords-retry-load')), findsOneWidget);
      _expectButtonLabel(
        tester,
        'hotwords-retry-load',
        _zh.hotwordsRetryLoadAction,
      );
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-overwrite')),
        findsOneWidget,
      );
      _expectButtonLabel(
        tester,
        'hotwords-corrupt-overwrite',
        _zh.hotwordsCorruptResetAction,
      );
      _expectFailedLine(_zh.hotwordsLoadFailedState);
      expect(find.byKey(const ValueKey('hotwords-empty')), findsNothing);
      expect(_spinnerShown(), isFalse);
      expect(
        _onPressed(tester, find.byKey(const ValueKey('hotwords-retry-load'))),
        isNotNull,
      );
      expect(
        _onPressed(
          tester,
          find.byKey(const ValueKey('hotwords-corrupt-overwrite')),
        ),
        isNotNull,
      );
      expect(
        _onPressed(tester, find.byKey(const ValueKey('hotwords-export-csv'))),
        isNull,
        reason: 'CSV export is disabled in the failed state',
      );
      expect(
        _onPressed(
          tester,
          find.byKey(const ValueKey('hotwords-export-template-csv')),
        ),
        isNotNull,
        reason: 'template export stays available in the failed state',
      );
      expect(
        _onPressed(tester, find.byKey(const ValueKey('hotwords-add-button'))),
        isNotNull,
        reason: 'Add stays enabled in the failed state',
      );
      expect(
        _onPressed(tester, find.byKey(const ValueKey('hotwords-bulk-button'))),
        isNotNull,
        reason: 'bulk add stays enabled in the failed state',
      );
      expect(
        _onPressed(tester, find.byKey(const ValueKey('hotwords-import-csv'))),
        isNotNull,
        reason: 'CSV import stays enabled in the failed state',
      );
      expect(
        _onSubmitted(tester, find.byKey(const ValueKey('hotwords-add-term'))),
        isNotNull,
      );
      expect(
        _onSubmitted(tester, find.byKey(const ValueKey('hotwords-add-note'))),
        isNotNull,
      );

      await tester.tap(
        find.byKey(const ValueKey('hotwords-export-template-csv')),
      );
      await _waitUntil(
        tester,
        () => exported != null && _hasKey('hotwords-message'),
        reason: 'template export in failed state',
      );
      expect(exported, HotwordCsv.sampleTemplate());
      expect(find.text(_zh.hotwordsTemplateExported), findsOneWidget);
      expect(
        file.readAsStringSync(),
        damaged,
        reason: 'read-only actions must not touch the damaged file',
      );
      expect(changes, 0);
    },
  );

  testWidgets('failed state renders English copy', (tester) async {
    final file = await _installRoot(tester);
    await _writeFile(tester, file, '{corrupt json');
    await _pumpDialog(tester, const HotwordsDialog(), locale: AppLocale.en);
    await _waitUntil(
      tester,
      () => _hasKey('hotwords-corrupt-banner'),
      reason: 'failed hotwords state in English',
    );

    final retry = find.byKey(const ValueKey('hotwords-retry-load'));
    expect(retry, findsOneWidget);
    expect(
      find.descendant(
        of: retry,
        matching: find.text(_en.hotwordsRetryLoadAction),
      ),
      findsOneWidget,
      reason: 'the retry action must use the English copy',
    );
    final failed = find.byKey(const ValueKey('hotwords-load-failed'));
    expect(failed, findsOneWidget);
    expect(
      find.descendant(
        of: failed,
        matching: find.text(_en.hotwordsLoadFailedState),
        matchRoot: true,
      ),
      findsOneWidget,
      reason: 'the failed state must use the English copy',
    );
    expect(find.text(_zh.hotwordsLoadFailedState), findsNothing);
    expect(find.text(_zh.hotwordsRetryLoadAction), findsNothing);
  });

  testWidgets(
    'retry while still damaged stays failed and does not write the dictionary or call onChanged',
    (tester) async {
      final file = await _installRoot(tester);
      const damaged = '{corrupt json';
      await _writeFile(tester, file, damaged);
      var changes = 0;
      await _pumpDialog(tester, HotwordsDialog(onChanged: () => changes++));
      await _waitUntil(
        tester,
        () => _hasKey('hotwords-corrupt-banner'),
        reason: 'failed hotwords state',
      );
      _expectFailedLine(_zh.hotwordsLoadFailedState);
      final backup = File('${file.path}.corrupt.bak');
      final mainBefore = file.readAsBytesSync();
      final backupBefore = backup.readAsBytesSync();
      expect(
        backupBefore,
        utf8.encode(damaged),
        reason: 'the load keeps the damaged bytes in the backup',
      );
      expect(find.byKey(const ValueKey('hotwords-retry-load')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('hotwords-retry-load')));
      await tester.pump();

      expect(
        _spinnerShown(),
        isTrue,
        reason: 'a retry shows the loading spinner',
      );
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-banner')),
        findsOneWidget,
        reason: 'the banner stays visible during the retry',
      );
      expect(find.byKey(const ValueKey('hotwords-load-failed')), findsNothing);
      expect(
        _onPressed(tester, find.byKey(const ValueKey('hotwords-add-button'))),
        isNull,
      );
      expect(
        _onPressed(tester, find.byKey(const ValueKey('hotwords-bulk-button'))),
        isNull,
      );
      expect(
        _onPressed(tester, find.byKey(const ValueKey('hotwords-import-csv'))),
        isNull,
      );
      expect(
        _onPressed(tester, find.byKey(const ValueKey('hotwords-export-csv'))),
        isNull,
      );
      expect(
        _onPressed(
          tester,
          find.byKey(const ValueKey('hotwords-export-template-csv')),
        ),
        isNull,
      );
      expect(
        _onPressed(tester, find.byKey(const ValueKey('hotwords-retry-load'))),
        isNull,
      );
      expect(
        _onPressed(
          tester,
          find.byKey(const ValueKey('hotwords-corrupt-overwrite')),
        ),
        isNull,
      );
      expect(
        _onSubmitted(tester, find.byKey(const ValueKey('hotwords-add-term'))),
        isNull,
      );
      expect(
        _onSubmitted(tester, find.byKey(const ValueKey('hotwords-add-note'))),
        isNull,
      );

      await _waitUntil(
        tester,
        () =>
            !_spinnerShown() &&
            _hasKey('hotwords-load-failed') &&
            _hasKey('hotwords-corrupt-banner'),
        reason: 'retry finished in the failed state',
      );
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-banner')),
        findsOneWidget,
      );
      _expectFailedLine(_zh.hotwordsLoadFailedState);
      expect(file.readAsBytesSync(), mainBefore);
      expect(backup.readAsBytesSync(), backupBefore);
      expect(backupBefore, utf8.encode(damaged));
      expect(changes, 0);
    },
  );

  testWidgets('retry after external repair shows the repaired entries', (
    tester,
  ) async {
    final file = await _installRoot(tester);
    await _writeFile(tester, file, '{corrupt json');
    var changes = 0;
    await _pumpDialog(tester, HotwordsDialog(onChanged: () => changes++));
    await _waitUntil(
      tester,
      () => _hasKey('hotwords-corrupt-banner'),
      reason: 'failed hotwords state',
    );
    _expectFailedLine(_zh.hotwordsLoadFailedState);
    expect(find.byKey(const ValueKey('hotwords-retry-load')), findsOneWidget);

    final repairedRaw = _jsonOf(<HotwordEntry>[
      _entry('repaired', id: 'repaired'),
    ]);
    await _writeFile(tester, file, repairedRaw);
    final repairedBytes = file.readAsBytesSync();

    await tester.tap(find.byKey(const ValueKey('hotwords-retry-load')));
    await _waitUntil(
      tester,
      () =>
          !_spinnerShown() &&
          !_hasKey('hotwords-corrupt-banner') &&
          !_hasKey('hotwords-load-failed') &&
          _hasKey('hotwords-entry-repaired'),
      reason: 'retry loaded the repaired entries',
    );
    expect(find.byKey(const ValueKey('hotwords-corrupt-banner')), findsNothing);
    expect(find.byKey(const ValueKey('hotwords-load-failed')), findsNothing);
    expect(find.byKey(const ValueKey('hotwords-empty')), findsNothing);
    expect(
      find.byKey(const ValueKey('hotwords-entry-repaired')),
      findsOneWidget,
    );
    expect(_rowTexts(tester, _entryRows()), <String>['repaired']);
    expect(
      _onPressed(tester, find.byKey(const ValueKey('hotwords-export-csv'))),
      isNotNull,
      reason: 'CSV export is enabled once the repaired dictionary is loaded',
    );
    expect(
      file.readAsBytesSync(),
      repairedBytes,
      reason: 'loading the repaired entries must not write',
    );
    expect(changes, 0);

    await tester.enterText(
      find.byKey(const ValueKey('hotwords-add-term')),
      'extra',
    );
    await tester.tap(find.byKey(const ValueKey('hotwords-add-button')));
    await _waitUntil(
      tester,
      () => changes == 1,
      reason: 'add after repair saved',
    );
    expect(await _diskTerms(tester, file), <String>['repaired', 'extra']);
    expect(
      _rowTexts(tester, _entryRows()),
      unorderedEquals(<String>['repaired', 'extra']),
    );
    expect(find.text(_zh.hotwordsReloadedAfterConflict), findsNothing);
  });

  testWidgets(
    'failed-state add confirms before writing and cancel keeps bytes',
    (tester) async {
      final file = await _installRoot(tester);
      const damaged = '{corrupt json';
      await _writeFile(tester, file, damaged);
      final damagedBytes = utf8.encode(damaged);
      var changes = 0;
      await _pumpDialog(tester, HotwordsDialog(onChanged: () => changes++));
      await _waitUntil(
        tester,
        () => _hasKey('hotwords-corrupt-banner'),
        reason: 'failed hotwords state',
      );
      _expectFailedLine(_zh.hotwordsLoadFailedState);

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

      await tester.tap(
        find.byKey(const ValueKey('hotwords-corrupt-confirm-cancel')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-confirm-dialog')),
        findsNothing,
      );
      expect(
        file.readAsBytesSync(),
        damagedBytes,
        reason: 'cancelling the confirmation must not write',
      );
      expect(changes, 0);
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-banner')),
        findsOneWidget,
      );
      _expectFailedLine(_zh.hotwordsLoadFailedState);
      expect(
        _fieldText(tester, find.byKey(const ValueKey('hotwords-add-term'))),
        'Anker',
        reason: 'the typed term must be kept after cancelling',
      );

      await tester.tap(find.byKey(const ValueKey('hotwords-add-button')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-confirm-dialog')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey('hotwords-corrupt-confirm-ok')),
      );
      await _waitUntil(
        tester,
        () => changes == 1,
        reason: 'confirmed add saved',
      );
      await tester.pumpAndSettle();

      expect(changes, 1);
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-confirm-dialog')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-banner')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('hotwords-load-failed')), findsNothing);
      expect(find.byKey(const ValueKey('hotwords-empty')), findsNothing);
      expect(_entryRows(), findsOneWidget);
      expect(_rowTexts(tester, _entryRows()), <String>['Anker']);
      expect(file.readAsStringSync(), isNot(damaged));
      final disk = await _diskEntries(tester, file);
      expect(disk.map((e) => e.term).toList(), <String>['Anker']);
      expect(HotwordStore.currentEntries.map((e) => e.term).toList(), <String>[
        'Anker',
      ]);
    },
  );

  testWidgets('failed-state reset writes an empty dictionary', (tester) async {
    final file = await _installRoot(tester);
    const damaged = '{corrupt json';
    await _writeFile(tester, file, damaged);
    var changes = 0;
    await _pumpDialog(tester, HotwordsDialog(onChanged: () => changes++));
    await _waitUntil(
      tester,
      () => _hasKey('hotwords-corrupt-banner'),
      reason: 'failed hotwords state',
    );
    _expectFailedLine(_zh.hotwordsLoadFailedState);
    final backup = File('${file.path}.corrupt.bak');
    final backupBefore = backup.readAsBytesSync();
    expect(backupBefore, utf8.encode(damaged));

    await tester.tap(find.byKey(const ValueKey('hotwords-corrupt-overwrite')));
    await tester.pump();
    expect(
      find.byKey(const ValueKey('hotwords-corrupt-confirm-dialog')),
      findsNothing,
      reason: 'the reset action is a single explicit tap',
    );
    await _waitUntil(tester, () => changes == 1, reason: 'reset saved');

    expect(changes, 1);
    expect(find.byKey(const ValueKey('hotwords-corrupt-banner')), findsNothing);
    expect(find.byKey(const ValueKey('hotwords-load-failed')), findsNothing);
    expect(find.byKey(const ValueKey('hotwords-empty')), findsOneWidget);
    expect(find.text(_zh.hotwordsCorruptResetDone), findsOneWidget);
    expect(
      backup.readAsBytesSync(),
      backupBefore,
      reason: 'reset must keep the corrupt backup unchanged',
    );
    final disk = await _diskEntries(tester, file);
    expect(disk, isEmpty);
    expect(HotwordStore.currentEntries, isEmpty);
    expect(HotwordStore.lastLoadCorrupt, isFalse);
  });

  testWidgets(
    'external repair before reset or confirm conflicts and reloads without overwriting',
    (tester) async {
      final file = await _installRoot(tester);
      await _writeFile(tester, file, '{corrupt json');
      var changes = 0;
      await _pumpDialog(tester, HotwordsDialog(onChanged: () => changes++));
      await _waitUntil(
        tester,
        () => _hasKey('hotwords-corrupt-banner'),
        reason: 'failed hotwords state',
      );
      _expectFailedLine(_zh.hotwordsLoadFailedState);

      // Reset path: the file is repaired after the failed load, before reset.
      final repairedRaw = _jsonOf(<HotwordEntry>[
        _entry('repaired', id: 'repaired'),
      ]);
      await _writeFile(tester, file, repairedRaw);
      final repairedBytes = file.readAsBytesSync();
      await tester.tap(
        find.byKey(const ValueKey('hotwords-corrupt-overwrite')),
      );
      await _waitUntil(
        tester,
        () =>
            _hasKey('hotwords-message') &&
            find.text(_zh.hotwordsReloadedAfterConflict).evaluate().isNotEmpty,
        reason: 'reset conflict reload',
      );
      expect(find.text(_zh.hotwordsReloadedAfterConflict), findsOneWidget);
      expect(
        file.readAsBytesSync(),
        repairedBytes,
        reason: 'the conflict must not overwrite the repaired file',
      );
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-banner')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('hotwords-load-failed')), findsNothing);
      expect(
        find.byKey(const ValueKey('hotwords-entry-repaired')),
        findsOneWidget,
      );
      expect(_rowTexts(tester, _entryRows()), <String>['repaired']);
      expect(changes, 0);

      // Confirm path: a fresh failed state where the file is repaired before
      // Add and the overwrite confirmation.
      await tester.runAsync(() async {
        await file.writeAsString('{second damaged', flush: true);
        HotwordStore.debugResetForTesting();
      });
      await _pumpDialog(
        tester,
        HotwordsDialog(key: UniqueKey(), onChanged: () => changes++),
      );
      await _waitUntil(
        tester,
        () => _hasKey('hotwords-corrupt-banner'),
        reason: 'second failed hotwords state',
      );
      _expectFailedLine(_zh.hotwordsLoadFailedState);
      final repaired2Raw = _jsonOf(<HotwordEntry>[
        _entry('repaired2', id: 'repaired2'),
      ]);
      await _writeFile(tester, file, repaired2Raw);
      final repaired2Bytes = file.readAsBytesSync();
      await tester.enterText(
        find.byKey(const ValueKey('hotwords-add-term')),
        'typed',
      );
      await tester.tap(find.byKey(const ValueKey('hotwords-add-button')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-confirm-dialog')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey('hotwords-corrupt-confirm-ok')),
      );
      await _waitUntil(
        tester,
        () =>
            changes != 0 ||
            find.text(_zh.hotwordsReloadedAfterConflict).evaluate().isNotEmpty,
        reason: 'confirm conflict reload',
      );
      await tester.pumpAndSettle();
      expect(find.text(_zh.hotwordsReloadedAfterConflict), findsOneWidget);
      expect(
        file.readAsBytesSync(),
        repaired2Bytes,
        reason: 'the conflict must not overwrite the repaired file',
      );
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-confirm-dialog')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('hotwords-corrupt-banner')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('hotwords-load-failed')), findsNothing);
      expect(
        find.byKey(const ValueKey('hotwords-entry-repaired2')),
        findsOneWidget,
      );
      expect(_rowTexts(tester, _entryRows()), <String>['repaired2']);
      expect(changes, 0);
      expect(
        _fieldText(tester, find.byKey(const ValueKey('hotwords-add-term'))),
        'typed',
        reason: 'the typed term must be kept after the conflict reload',
      );
    },
  );

  testWidgets('conflict reload renders the English message', (tester) async {
    final file = await _installRoot(tester);
    await _writeFile(tester, file, '{corrupt json');
    var changes = 0;
    await _pumpDialog(
      tester,
      HotwordsDialog(onChanged: () => changes++),
      locale: AppLocale.en,
    );
    await _waitUntil(
      tester,
      () => _hasKey('hotwords-corrupt-banner'),
      reason: 'failed hotwords state in English',
    );
    _expectFailedLine(_en.hotwordsLoadFailedState);

    final repairedRaw = _jsonOf(<HotwordEntry>[
      _entry('repaired', id: 'repaired'),
    ]);
    await _writeFile(tester, file, repairedRaw);
    final repairedBytes = file.readAsBytesSync();
    await tester.tap(find.byKey(const ValueKey('hotwords-corrupt-overwrite')));
    await _waitUntil(
      tester,
      () => find.text(_en.hotwordsReloadedAfterConflict).evaluate().isNotEmpty,
      reason: 'English conflict reload message',
    );
    expect(find.text(_en.hotwordsReloadedAfterConflict), findsOneWidget);
    expect(find.text(_zh.hotwordsReloadedAfterConflict), findsNothing);
    expect(file.readAsBytesSync(), repairedBytes);
    expect(find.byKey(const ValueKey('hotwords-corrupt-banner')), findsNothing);
    expect(find.byKey(const ValueKey('hotwords-load-failed')), findsNothing);
    expect(
      find.byKey(const ValueKey('hotwords-entry-repaired')),
      findsOneWidget,
    );
    expect(changes, 0);
  });

  testWidgets('non-regular path fails closed', (tester) async {
    final file = await _installRoot(tester);
    await tester.runAsync(() async {
      if (await file.exists()) await file.delete();
      await Directory(file.path).create();
    });
    var changes = 0;
    await _pumpDialog(tester, HotwordsDialog(onChanged: () => changes++));
    await _waitUntil(
      tester,
      () => _hasKey('hotwords-corrupt-banner'),
      reason: 'failed hotwords state',
    );
    _expectFailedLine(_zh.hotwordsLoadFailedState);
    expect(find.byKey(const ValueKey('hotwords-empty')), findsNothing);
    expect(
      _onPressed(tester, find.byKey(const ValueKey('hotwords-add-button'))),
      isNotNull,
      reason: 'Add stays enabled in the failed state',
    );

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
    await tester.tap(find.byKey(const ValueKey('hotwords-corrupt-confirm-ok')));
    await _waitUntil(
      tester,
      () => find.text(_zh.hotwordsSaveFailed).evaluate().isNotEmpty,
      reason: 'save failure on a non-regular path',
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('hotwords-message')), findsOneWidget);
    expect(find.text(_zh.hotwordsSaveFailed), findsOneWidget);
    expect(
      FileSystemEntity.isDirectorySync(file.path),
      isTrue,
      reason: 'the directory at the dictionary path must stay untouched',
    );
    expect(Directory(file.path).listSync(), isEmpty);
    expect(File('${file.path}.tmp').existsSync(), isFalse);
    expect(
      find.byKey(const ValueKey('hotwords-corrupt-banner')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('hotwords-load-failed')), findsOneWidget);
    expect(changes, 0);
    expect(
      _fieldText(tester, find.byKey(const ValueKey('hotwords-add-term'))),
      'Anker',
      reason: 'the typed term must be kept after a failed save',
    );
  });

  testWidgets(
    'two dialogs with interleaved saves do not overwrite each other',
    (tester) async {
      await _withStoreAnchor(tester, () async {
        final file = await _installRoot(tester);
        await _writeFile(
          tester,
          file,
          _jsonOf(<HotwordEntry>[_entry('seed', id: 'seed')]),
        );
        var changesA = 0;
        var changesB = 0;
        await _pumpTwoDialogs(
          tester,
          HotwordsDialog(
            key: const ValueKey('dialog-a'),
            onChanged: () => changesA++,
          ),
          HotwordsDialog(
            key: const ValueKey('dialog-b'),
            onChanged: () => changesB++,
          ),
        );
        await _waitUntil(
          tester,
          () =>
              _dialogReadyIn(tester, 'dialog-a') &&
              _dialogReadyIn(tester, 'dialog-b') &&
              _hasKey('hotwords-entry-seed'),
          reason: 'both hotwords dialogs loaded',
        );
        expect(_rowTexts(tester, _entryRowsIn('dialog-a')), <String>['seed']);
        expect(_rowTexts(tester, _entryRowsIn('dialog-b')), <String>['seed']);

        // A adds alpha: the file and A's list hold both entries.
        await tester.enterText(
          _inKey('dialog-a', 'hotwords-add-term'),
          'alpha',
        );
        await tester.tap(_inKey('dialog-a', 'hotwords-add-button'));
        await _waitUntil(
          tester,
          () => changesA == 1,
          reason: 'dialog A saved alpha',
        );
        expect(await _diskTerms(tester, file), <String>['seed', 'alpha']);
        expect(
          _rowTexts(tester, _entryRowsIn('dialog-a')),
          unorderedEquals(<String>['seed', 'alpha']),
        );
        expect(changesB, 0);

        // B adds beta from its stale snapshot: conflict, reload, no overwrite.
        await tester.enterText(_inKey('dialog-b', 'hotwords-add-term'), 'beta');
        await tester.tap(_inKey('dialog-b', 'hotwords-add-button'));
        await _waitUntil(
          tester,
          () =>
              changesB != 0 ||
              _in(
                'dialog-b',
                find.text(_zh.hotwordsReloadedAfterConflict),
              ).evaluate().isNotEmpty,
          reason: 'dialog B conflict reload',
        );
        expect(await _diskTerms(tester, file), <String>[
          'seed',
          'alpha',
        ], reason: 'B must not overwrite the alpha entry added by A');
        expect(
          _in('dialog-b', find.text(_zh.hotwordsReloadedAfterConflict)),
          findsOneWidget,
          reason: 'B must show the reload message instead of overwriting alpha',
        );
        expect(
          _rowTexts(tester, _entryRowsIn('dialog-b')),
          unorderedEquals(<String>['seed', 'alpha']),
        );
        expect(
          _fieldText(tester, _inKey('dialog-b', 'hotwords-add-term')),
          'beta',
          reason: 'B keeps its typed term after the conflict reload',
        );
        expect(changesB, 0);

        // B taps Add again with the reloaded revision: it succeeds.
        await tester.tap(_inKey('dialog-b', 'hotwords-add-button'));
        await _waitUntil(
          tester,
          () => changesB == 1,
          reason: 'dialog B saved beta',
        );
        expect(await _diskTerms(tester, file), <String>[
          'seed',
          'alpha',
          'beta',
        ]);
        expect(
          _rowTexts(tester, _entryRowsIn('dialog-b')),
          unorderedEquals(<String>['seed', 'alpha', 'beta']),
        );
        expect(changesB, 1);
        expect(
          _rowTexts(tester, _entryRowsIn('dialog-a')),
          unorderedEquals(<String>['seed', 'alpha']),
        );
        expect(
          _in('dialog-a', find.text('beta')),
          findsNothing,
          reason: 'A is not subscribed to B changes',
        );

        // A adds gamma from its stale snapshot: conflict, reload, no overwrite.
        await tester.enterText(
          _inKey('dialog-a', 'hotwords-add-term'),
          'gamma',
        );
        await tester.tap(_inKey('dialog-a', 'hotwords-add-button'));
        await _waitUntil(
          tester,
          () =>
              changesA != 1 ||
              _in(
                'dialog-a',
                find.text(_zh.hotwordsReloadedAfterConflict),
              ).evaluate().isNotEmpty,
          reason: 'dialog A conflict reload',
        );
        expect(
          _in('dialog-a', find.text(_zh.hotwordsReloadedAfterConflict)),
          findsOneWidget,
          reason: 'A must show the reload message instead of overwriting beta',
        );
        expect(
          _rowTexts(tester, _entryRowsIn('dialog-a')),
          unorderedEquals(<String>['seed', 'alpha', 'beta']),
        );
        expect(
          _fieldText(tester, _inKey('dialog-a', 'hotwords-add-term')),
          'gamma',
          reason: 'A keeps its typed term after the conflict reload',
        );
        expect(changesA, 1);
        expect(await _diskTerms(tester, file), <String>[
          'seed',
          'alpha',
          'beta',
        ]);

        // A taps Add again with the reloaded revision: it succeeds.
        await tester.tap(_inKey('dialog-a', 'hotwords-add-button'));
        await _waitUntil(
          tester,
          () => changesA == 2,
          reason: 'dialog A saved gamma',
        );
        expect(await _diskTerms(tester, file), <String>[
          'seed',
          'alpha',
          'beta',
          'gamma',
        ]);
        expect(
          _rowTexts(tester, _entryRowsIn('dialog-a')),
          unorderedEquals(<String>['seed', 'alpha', 'beta', 'gamma']),
        );
        expect(changesA, 2);
        expect(
          _rowTexts(tester, _entryRowsIn('dialog-b')),
          unorderedEquals(<String>['seed', 'alpha', 'beta']),
        );
        expect(
          _in('dialog-b', find.text('gamma')),
          findsNothing,
          reason: 'B is not subscribed to A changes',
        );
      });
    },
  );

  testWidgets('positive flows after a load', (tester) async {
    await _withStoreAnchor(tester, () async {
      final file = await _installRoot(tester);
      await _writeFile(
        tester,
        file,
        _jsonOf(<HotwordEntry>[_entry('alpha', id: 'alpha')]),
      );
      var changes = 0;
      String? exported;
      await _pumpDialog(
        tester,
        HotwordsDialog(
          onChanged: () => changes++,
          readCsvForImport: () async =>
              '\uFEFFterm,note,enabled\r\nimported,from csv,true\r\n',
          writeCsvForExport: (csv) async {
            exported = csv;
            return true;
          },
        ),
      );
      await _waitUntil(
        tester,
        () => _dialogLoaded(tester),
        reason: 'positive flow dialog loaded',
      );
      expect(_rowTexts(tester, _entryRows()), <String>['alpha']);
      expect(HotwordStore.currentEntries.map((e) => e.term).toList(), <String>[
        'alpha',
      ]);

      // Add.
      await tester.enterText(
        find.byKey(const ValueKey('hotwords-add-term')),
        'beta',
      );
      await tester.tap(find.byKey(const ValueKey('hotwords-add-button')));
      await _waitUntil(tester, () => changes == 1, reason: 'add saved');
      expect(
        _rowTexts(tester, _entryRows()),
        unorderedEquals(<String>['alpha', 'beta']),
      );
      expect(await _diskTerms(tester, file), <String>['alpha', 'beta']);

      // Edit.
      final betaId = HotwordStore.currentEntries
          .firstWhere((e) => e.term == 'beta')
          .id;
      await tester.tap(find.byKey(ValueKey('hotwords-edit-$betaId')));
      await tester.pump();
      await tester.enterText(
        find.byKey(const ValueKey('hotwords-edit-term')),
        'gamma',
      );
      await tester.enterText(
        find.byKey(const ValueKey('hotwords-edit-note')),
        'edited',
      );
      await tester.tap(find.byKey(const ValueKey('hotwords-edit-save')));
      await _waitUntil(tester, () => changes == 2, reason: 'edit saved');
      expect(
        _rowTexts(tester, _entryRows()),
        unorderedEquals(<String>['alpha', 'gamma', 'edited']),
      );
      expect(find.byKey(const ValueKey('hotwords-edit-term')), findsNothing);
      expect(await _diskTerms(tester, file), <String>['alpha', 'gamma']);

      // Toggle.
      final gammaId = HotwordStore.currentEntries
          .firstWhere((e) => e.term == 'gamma')
          .id;
      await tester.tap(find.byKey(ValueKey('hotwords-toggle-$gammaId')));
      await _waitUntil(tester, () => changes == 3, reason: 'toggle saved');
      final toggled = await _diskEntries(tester, file);
      expect(toggled.map((e) => e.term).toList(), <String>['alpha', 'gamma']);
      expect(toggled.firstWhere((e) => e.term == 'gamma').enabled, isFalse);
      expect(toggled.firstWhere((e) => e.term == 'gamma').note, 'edited');

      // Delete.
      await tester.tap(find.byKey(const ValueKey('hotwords-delete-alpha')));
      await _waitUntil(tester, () => changes == 4, reason: 'delete saved');
      expect(
        _rowTexts(tester, _entryRows()),
        unorderedEquals(<String>['gamma', 'edited']),
      );
      final afterDelete = await _diskEntries(tester, file);
      expect(afterDelete.map((e) => e.term).toList(), <String>['gamma']);
      expect(afterDelete.single.enabled, isFalse);

      // CSV import.
      await tester.tap(find.byKey(const ValueKey('hotwords-import-csv')));
      await _waitUntil(
        tester,
        () =>
            changes == 5 &&
            find.text(_zh.hotwordsImported(1, 0, 0, 0)).evaluate().isNotEmpty,
        reason: 'CSV import merged entries',
      );
      expect(find.text(_zh.hotwordsImported(1, 0, 0, 0)), findsOneWidget);
      expect(
        _rowTexts(tester, _entryRows()),
        unorderedEquals(<String>['gamma', 'edited', 'imported', 'from csv']),
      );
      expect(await _diskTerms(tester, file), <String>['gamma', 'imported']);

      // CSV export.
      await tester.tap(find.byKey(const ValueKey('hotwords-export-csv')));
      await _waitUntil(
        tester,
        () =>
            exported != null &&
            find.text(_zh.hotwordsExported).evaluate().isNotEmpty,
        reason: 'CSV exported',
      );
      expect(find.text(_zh.hotwordsExported), findsOneWidget);
      expect(exported, HotwordCsv.exportCsv(HotwordStore.currentEntries));
      expect(exported, contains('gamma'));
      expect(exported, contains('imported'));
      expect(exported, isNot(contains('alpha')));
      expect(exported, isNot(contains('beta')));
      expect(changes, 5);

      final finalEntries = HotwordStore.currentEntries;
      expect(finalEntries.map((e) => e.term).toList(), <String>[
        'gamma',
        'imported',
      ]);
      expect(finalEntries[0].note, 'edited');
      expect(finalEntries[0].enabled, isFalse);
      expect(finalEntries[1].note, 'from csv');
      expect(finalEntries[1].enabled, isTrue);
      expect(await _diskEntries(tester, file), finalEntries);
    });
  });
}
