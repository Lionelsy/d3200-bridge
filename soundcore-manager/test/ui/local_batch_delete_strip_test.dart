// Local tab batch task strip tests: preparing -> running -> terminal local
// delete feedback, the single-path rule, the failure-retry snapshot, leaving
// selection while a task runs, a throwing controller, stale-strip clearing
// before batch transcription, the pinned strip slot, and the bounded local
// chrome at 480x400 2.0.
//
// The widget tests use a scripted [RecorderController] subclass that publishes
// controller-side delete snapshots and session-progress fields the same way
// the production controller does; the tab composes preparing and terminal
// views itself.

import 'dart:async';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/screens/files_screen/batch_task_strip.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/notification_isolation.dart';

const String _alpha = '/tmp/1783917051_Alpha.wav';
const String _beta = '/tmp/1783917052_Beta.wav';
const String _gamma = '/tmp/1783917053_Gamma.wav';

Finder _row(String path) => find.byKey(ValueKey('recording-row-$path'));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(installNotificationIsolation);
  tearDown(clearNotificationIsolation);

  final selectToggle = find.byKey(const ValueKey('local-select-toggle'));
  final deleteStrip = find.byKey(const ValueKey('local-delete-task-strip'));
  final transcribeStrip = find.byKey(
    const ValueKey('local-transcribe-progress'),
  );
  final stripTitle = find.byKey(const ValueKey('batch-task-strip-title'));
  final stripCounter = find.byKey(const ValueKey('batch-task-strip-counter'));
  final stripBar = find.byKey(const ValueKey('batch-task-strip-bar'));
  final stripRetry = find.byKey(const ValueKey('batch-task-strip-retry'));
  final stripDismiss = find.byKey(const ValueKey('batch-task-strip-dismiss'));
  final transcribeStop = find.byKey(const ValueKey('local-transcribe-stop'));
  final selectionToolbar = find.byKey(
    const ValueKey('recording-selection-toolbar'),
  );

  Future<void> pumpFiles(
    WidgetTester tester,
    RecorderController controller, {
    Size size = const Size(520, 900),
    double scale = 1,
    Locale locale = const Locale('zh'),
    ThemeData? theme,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
        child: MaterialApp(
          theme: theme ?? AppTheme.light,
          locale: locale,
          supportedLocales: AppL10n.supportedLocales,
          localizationsDelegates: AppL10n.delegates,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: const Scaffold(body: FilesBody()),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  /// Pumps past the 120 ms phase cross-fade and an extra frame so the outgoing
  /// strip body is gone.
  Future<void> pumpPastFade(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
  }

  Future<void> enterSelection(WidgetTester tester) async {
    await tester.tap(selectToggle);
    await tester.pump();
  }

  Future<void> tapRow(WidgetTester tester, String path) async {
    await tester.tap(_row(path));
    await tester.pump();
  }

  Checkbox checkboxOf(WidgetTester tester, String path) => tester.widget(
    find.descendant(of: _row(path), matching: find.byType(Checkbox)),
  );

  Future<void> confirmDelete(
    WidgetTester tester,
    AppLocalizations l, {
    bool scale2 = false,
  }) async {
    await tester.tap(find.byTooltip(l.libraryDeleteSelected));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    final dialog = find.byType(AlertDialog);
    expect(dialog, findsOneWidget);
    final confirm = find.descendant(
      of: dialog,
      matching: find.text(l.libraryDelete),
    );
    expect(confirm, findsOneWidget);
    if (scale2) {
      await tester.ensureVisible(confirm);
      await tester.pump();
    }
    await tester.tap(confirm);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
  }

  testWidgets(
    'local batch walks preparing running and succeeded with the list emptied',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final startGate = Completer<void>();
      final firstItemGate = Completer<void>();
      final finishGate = Completer<void>();
      final c = _LocalTaskController()..exportedPaths = [_beta, _alpha];
      addTearDown(c.dispose);
      c.onDelete = (paths) async {
        await startGate.future;
        c.publishTask(
          const BatchTaskSnapshot(
            kind: BatchTaskKind.localDelete,
            phase: BatchTaskPhase.running,
            index: 1,
            total: 2,
          ),
        );
        await firstItemGate.future;
        c.publishTask(
          const BatchTaskSnapshot(
            kind: BatchTaskKind.localDelete,
            phase: BatchTaskPhase.running,
            index: 2,
            total: 2,
          ),
        );
        await finishGate.future;
        c.exportedPaths = c.exportedPaths
            .where((path) => !paths.contains(path))
            .toList();
        c.publishTask(null);
        return (deleted: 2, failed: const <String>[]);
      };

      await pumpFiles(tester, c);
      await enterSelection(tester);
      await tapRow(tester, _beta);
      await tapRow(tester, _alpha);
      expect(find.text(l.librarySelectedCount(2)), findsOneWidget);

      await confirmDelete(tester, l);

      // Preparing is the tab-owned view before the controller publishes a
      // running snapshot: no counter, an indeterminate bar, no stop button and
      // no premature success copy.
      expect(c.deleteCalls, hasLength(1));
      expect(c.deleteCalls.single.toSet(), {_alpha, _beta});
      expect(deleteStrip, findsOneWidget);
      expect(
        tester.widget<Text>(stripTitle).data,
        l.batchTaskLocalDeletePreparing,
      );
      expect(stripCounter, findsNothing);
      expect(stripBar, findsOneWidget);
      expect(tester.widget<LinearProgressIndicator>(stripBar).value, isNull);
      expect(transcribeStop, findsNothing);
      expect(find.text(l.libraryStop), findsNothing);
      expect(stripRetry, findsNothing);
      expect(stripDismiss, findsNothing);
      expect(find.text(l.batchTaskLocalDeleteRunning), findsNothing);
      expect(find.textContaining('已删除'), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(selectionToolbar, findsOneWidget);
      expect(find.byTooltip(l.libraryDeleting), findsOneWidget);
      // A tab-owned preparing view is already an active task for the capsule.
      expect(
        find.byTooltip(l.libraryExitSelectionTaskContinues),
        findsOneWidget,
      );

      // Running item 1 of 2: delete progress counts only finished items, so
      // the in-flight item never claims to be deleted.
      startGate.complete();
      await pumpPastFade(tester);
      expect(
        tester.widget<Text>(stripTitle).data,
        l.batchTaskLocalDeleteRunning,
      );
      expect(tester.widget<Text>(stripCounter).data, '1 / 2');
      final bar = tester.widget<LinearProgressIndicator>(stripBar);
      expect(bar.value, closeTo(0.0, 1e-9));
      expect(bar.minHeight, 4);
      expect(bar.color, AppThemeColors.light.accent);
      expect(bar.backgroundColor, AppThemeColors.light.border);
      expect(find.textContaining('已删除'), findsNothing);
      expect(stripRetry, findsNothing);
      expect(stripDismiss, findsNothing);

      // Running item 2 of 2.
      firstItemGate.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(
        tester.widget<Text>(stripTitle).data,
        l.batchTaskLocalDeleteRunning,
      );
      expect(tester.widget<Text>(stripCounter).data, '2 / 2');
      expect(
        tester.widget<LinearProgressIndicator>(stripBar).value,
        closeTo(0.5, 1e-9),
      );
      expect(find.textContaining('已删除'), findsNothing);

      // Completion empties the list; the terminal strip stays above the empty
      // state and the selection has exited.
      finishGate.complete();
      await pumpPastFade(tester);

      expect(_row(_alpha), findsNothing);
      expect(_row(_beta), findsNothing);
      expect(find.byKey(const ValueKey('empty-start-record')), findsOneWidget);
      expect(selectionToolbar, findsNothing);
      expect(
        find.descendant(of: selectToggle, matching: find.text(l.librarySelect)),
        findsOneWidget,
      );
      expect(deleteStrip, findsOneWidget);
      expect(tester.widget<Text>(stripTitle).data, l.libraryDeletedCount(2));
      expect(
        find.descendant(
          of: deleteStrip,
          matching: find.byIcon(Icons.check_rounded),
        ),
        findsOneWidget,
      );
      expect(stripCounter, findsNothing);
      expect(stripBar, findsNothing);
      expect(stripRetry, findsNothing);
      expect(stripDismiss, findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);

      // The succeeded strip dwells for four seconds, fades out and the tab
      // clears it once the fade ends.
      await tester.pump(const Duration(seconds: 4));
      expect(deleteStrip, findsOneWidget);
      await tester.pump(const Duration(milliseconds: 121));
      await tester.pump();
      expect(deleteStrip, findsNothing);
      expect(stripTitle, findsNothing);
    },
  );

  testWidgets('single path batch delete shows only its terminal strip', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    final gate = Completer<void>();
    final c = _LocalTaskController()..exportedPaths = [_alpha];
    addTearDown(c.dispose);
    c.onDelete = (paths) async {
      // A single-path call publishes no running snapshot; mirror that by
      // staying silent until the delete finishes.
      await gate.future;
      c.exportedPaths = const <String>[];
      c.publishTask(null);
      return (deleted: 1, failed: const <String>[]);
    };

    await pumpFiles(tester, c);
    await enterSelection(tester);
    await tapRow(tester, _alpha);
    expect(find.text(l.librarySelectedCount(1)), findsOneWidget);
    await confirmDelete(tester, l);

    // Pending: the tab-owned preparing view is shown, but a one-item delete
    // never gets a controller-published running snapshot, so no counter,
    // running title or progress fraction ever appears.
    expect(c.deleteCalls.single, [_alpha]);
    expect(deleteStrip, findsOneWidget);
    expect(
      tester.widget<Text>(stripTitle).data,
      l.batchTaskLocalDeletePreparing,
    );
    expect(stripCounter, findsNothing);
    expect(find.text(l.batchTaskLocalDeleteRunning), findsNothing);
    expect(find.textContaining('1 / 1'), findsNothing);
    expect(find.textContaining('已删除'), findsNothing);

    gate.complete();
    await pumpPastFade(tester);

    // Only the terminal result strip is left, with the list emptied.
    expect(deleteStrip, findsOneWidget);
    expect(tester.widget<Text>(stripTitle).data, l.libraryDeletedCount(1));
    expect(
      find.descendant(
        of: deleteStrip,
        matching: find.byIcon(Icons.check_rounded),
      ),
      findsOneWidget,
    );
    expect(stripBar, findsNothing);
    expect(stripCounter, findsNothing);
    expect(stripRetry, findsNothing);
    expect(_row(_alpha), findsNothing);
    expect(selectionToolbar, findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'local partial failure retries the snapshot only and keeps the rest selected',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      var attempt = 0;
      final c = _LocalTaskController()..exportedPaths = [_alpha, _beta, _gamma];
      addTearDown(c.dispose);
      c.onDelete = (paths) async {
        attempt++;
        if (attempt == 1) {
          c.exportedPaths = c.exportedPaths
              .where((path) => path != _alpha)
              .toList();
          c.publishTask(null);
          return (deleted: 1, failed: <String>['$_beta：无法删除']);
        }
        c.exportedPaths = c.exportedPaths
            .where((path) => path != _beta)
            .toList();
        c.publishTask(null);
        return (deleted: 1, failed: const <String>[]);
      };

      await pumpFiles(tester, c);
      await enterSelection(tester);
      await tapRow(tester, _alpha);
      await tapRow(tester, _beta);
      await confirmDelete(tester, l);
      await pumpPastFade(tester);

      expect(c.deleteCalls, hasLength(1));
      expect(c.deleteCalls.single.toSet(), {_alpha, _beta});
      expect(deleteStrip, findsOneWidget);
      expect(
        tester.widget<Text>(stripTitle).data,
        l.libraryDeletedWithFailures(1, 1),
      );
      expect(
        find.descendant(
          of: deleteStrip,
          matching: find.byIcon(Icons.warning_amber_rounded),
        ),
        findsOneWidget,
      );
      expect(stripRetry, findsOneWidget);
      expect(
        find.descendant(of: stripRetry, matching: find.text(l.libraryRetry)),
        findsOneWidget,
      );
      expect(stripDismiss, findsOneWidget);
      expect(stripBar, findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      // A terminal strip is no longer an active task: the selecting capsule
      // offers plain exit selection again.
      expect(find.byTooltip(l.libraryExitSelection), findsOneWidget);
      expect(find.byTooltip(l.libraryExitSelectionTaskContinues), findsNothing);

      // Still selecting: the one still-present failure is the only selection
      // and the list no longer has the deleted row.
      expect(selectionToolbar, findsOneWidget);
      expect(find.text(l.librarySelectedCount(1)), findsOneWidget);
      expect(_row(_alpha), findsNothing);
      expect(checkboxOf(tester, _beta).value, isTrue);

      // Check another row after the outcome; the retry snapshot must ignore it.
      await tapRow(tester, _gamma);
      expect(find.text(l.librarySelectedCount(2)), findsOneWidget);
      expect(checkboxOf(tester, _gamma).value, isTrue);

      await tester.tap(stripRetry);
      await pumpPastFade(tester);

      expect(c.deleteCalls, hasLength(2));
      expect(c.deleteCalls[1], [_beta]);
      expect(c.exportedPaths, [_gamma]);
      expect(deleteStrip, findsOneWidget);
      expect(tester.widget<Text>(stripTitle).data, l.libraryDeletedCount(1));
      expect(stripRetry, findsNothing);
      expect(_row(_beta), findsNothing);
      expect(_row(_gamma), findsOneWidget);
      // The late row stays selected; selection mode was never reopened or
      // cleared by the retry.
      expect(selectionToolbar, findsOneWidget);
      expect(find.text(l.librarySelectedCount(1)), findsOneWidget);
      expect(checkboxOf(tester, _gamma).value, isTrue);
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'tapping done during a local delete keeps the strip and does not reopen selection',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final gate = Completer<void>();
      var attempt = 0;
      final c = _LocalTaskController()..exportedPaths = [_alpha, _beta];
      addTearDown(c.dispose);
      c.onDelete = (paths) async {
        attempt++;
        if (attempt == 1) {
          c.publishTask(
            const BatchTaskSnapshot(
              kind: BatchTaskKind.localDelete,
              phase: BatchTaskPhase.running,
              index: 1,
              total: 2,
            ),
          );
          await gate.future;
          c.exportedPaths = c.exportedPaths
              .where((path) => path != _alpha)
              .toList();
          c.publishTask(null);
          return (deleted: 1, failed: <String>['$_beta：无法删除']);
        }
        c.exportedPaths = <String>[];
        c.publishTask(null);
        return (deleted: 1, failed: const <String>[]);
      };

      await pumpFiles(tester, c);
      await enterSelection(tester);
      await tapRow(tester, _alpha);
      await tapRow(tester, _beta);
      await confirmDelete(tester, l);
      await pumpPastFade(tester);

      expect(c.deleteCalls, hasLength(1));
      expect(deleteStrip, findsOneWidget);
      expect(
        tester.widget<Text>(stripTitle).data,
        l.batchTaskLocalDeleteRunning,
      );
      expect(tester.widget<Text>(stripCounter).data, '1 / 2');
      // A delete task has no abort contract: no stop action is rendered.
      expect(transcribeStop, findsNothing);
      expect(find.byKey(const ValueKey('device-download-stop')), findsNothing);
      expect(find.text(l.libraryStop), findsNothing);
      // While selecting during an active task the capsule advertises that
      // leaving selection does not cancel it.
      expect(
        find.byTooltip(l.libraryExitSelectionTaskContinues),
        findsOneWidget,
      );

      await tester.tap(selectToggle);
      await tester.pump();

      // Selection exited, task still running, strip still pinned.
      expect(selectionToolbar, findsNothing);
      expect(
        find.descendant(of: selectToggle, matching: find.text(l.librarySelect)),
        findsOneWidget,
      );
      expect(find.byTooltip(l.librarySelect), findsOneWidget);
      // Selection cannot be re-entered while the delete is still running.
      expect(tester.widget<TextButton>(selectToggle).onPressed, isNull);
      expect(c.deleteCalls, hasLength(1));
      expect(deleteStrip, findsOneWidget);
      expect(
        tester.widget<Text>(stripTitle).data,
        l.batchTaskLocalDeleteRunning,
      );
      expect(tester.widget<Text>(stripCounter).data, '1 / 2');

      // The outcome is partial: the failed row still exists so the retry
      // action stays available, but selection must not reopen.
      gate.complete();
      await pumpPastFade(tester);
      expect(deleteStrip, findsOneWidget);
      expect(
        tester.widget<Text>(stripTitle).data,
        l.libraryDeletedWithFailures(1, 1),
      );
      expect(stripRetry, findsOneWidget);
      expect(selectionToolbar, findsNothing);
      expect(find.byType(Checkbox), findsNothing);
      expect(
        find.descendant(of: selectToggle, matching: find.text(l.librarySelect)),
        findsOneWidget,
      );
      // Once the run settles the capsule is usable again.
      expect(tester.widget<TextButton>(selectToggle).onPressed, isNotNull);

      // Retrying after leaving selection still works on the failure snapshot
      // and keeps selection closed.
      await tester.tap(stripRetry);
      await pumpPastFade(tester);
      expect(c.deleteCalls, hasLength(2));
      expect(c.deleteCalls[1], [_beta]);
      expect(deleteStrip, findsOneWidget);
      expect(tester.widget<Text>(stripTitle).data, l.libraryDeletedCount(1));
      expect(selectionToolbar, findsNothing);
      expect(
        find.descendant(of: selectToggle, matching: find.text(l.librarySelect)),
        findsOneWidget,
      );
      expect(_row(_alpha), findsNothing);
      expect(_row(_beta), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('local failure without rows hides retry and dismiss closes', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    final c = _LocalTaskController()..exportedPaths = [_alpha, _beta];
    addTearDown(c.dispose);
    c.onDelete = (paths) async {
      // Nothing was deleted; both rows remain exported after the failure.
      return (deleted: 0, failed: <String>['$_alpha：无法删除', '$_beta：无法删除']);
    };

    await pumpFiles(tester, c);
    await enterSelection(tester);
    await tapRow(tester, _alpha);
    await tapRow(tester, _beta);
    await confirmDelete(tester, l);
    await pumpPastFade(tester);

    expect(deleteStrip, findsOneWidget);
    expect(
      tester.widget<Text>(stripTitle).data,
      l.batchTaskLocalDeleteFailed(2),
    );
    expect(
      tester.widget<Text>(stripTitle).style?.color,
      AppThemeColors.light.dangerText,
    );
    expect(
      find.descendant(
        of: deleteStrip,
        matching: find.byIcon(Icons.error_outline_rounded),
      ),
      findsOneWidget,
    );
    expect(stripRetry, findsOneWidget);
    expect(stripDismiss, findsOneWidget);
    expect(stripBar, findsNothing);
    expect(find.byType(SnackBar), findsNothing);

    // The rows vanish from the catalog: the failure snapshot no longer
    // intersects the live paths, so retry disappears while the strip stays.
    c.exportedPaths = const <String>[];
    c.publishTask(null);
    await tester.pump();
    await tester.pump();

    expect(_row(_alpha), findsNothing);
    expect(_row(_beta), findsNothing);
    expect(find.byKey(const ValueKey('empty-start-record')), findsOneWidget);
    expect(deleteStrip, findsOneWidget);
    expect(
      tester.widget<Text>(stripTitle).data,
      l.batchTaskLocalDeleteFailed(2),
    );
    expect(stripRetry, findsNothing);
    expect(stripDismiss, findsOneWidget);

    // The dismiss button is the way out of the persistent failure strip.
    await tester.tap(stripDismiss);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(deleteStrip, findsNothing);
    expect(stripTitle, findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'the row menu select action is ignored while a local delete or transcription runs',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final gate = Completer<void>();
      final c = _LocalTaskController()
        ..asrConfiguredFlag = true
        ..exportedPaths = [_alpha, _beta, _gamma];
      addTearDown(c.dispose);
      c.onDelete = (paths) async {
        c.publishTask(
          const BatchTaskSnapshot(
            kind: BatchTaskKind.localDelete,
            phase: BatchTaskPhase.running,
            index: 1,
            total: 2,
          ),
        );
        await gate.future;
        c.exportedPaths = <String>[_gamma];
        c.publishTask(null);
        return (deleted: 2, failed: const <String>[]);
      };

      /// Opens the context menu of [path] and chooses its select entry.
      /// Returns whether the entry was enabled; a disabled entry leaves the
      /// menu open, so the menu is dismissed in that case.
      Future<bool> menuSelect(String path) async {
        await tester.tap(_row(path), buttons: kSecondaryMouseButton);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        final item = find.byWidgetPredicate(
          (widget) =>
              widget is PopupMenuItem &&
              widget.key == ValueKey('local-row-menu-$path-select'),
        );
        expect(item, findsOneWidget);
        final enabled = (tester.widget(item) as PopupMenuItem).enabled;
        await tester.tap(item);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        if (!enabled) {
          // A disabled entry does not close the menu.
          await tester.tapAt(const Offset(5, 5));
          await tester.pump();
        }
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
        return enabled;
      }

      await pumpFiles(tester, c);

      // Control: while idle the menu action enters selection with one row.
      expect(await menuSelect(_gamma), isTrue);
      expect(selectionToolbar, findsOneWidget);
      expect(checkboxOf(tester, _gamma).value, isTrue);

      await tapRow(tester, _gamma);
      await tapRow(tester, _alpha);
      await tapRow(tester, _beta);
      await confirmDelete(tester, l);
      await pumpPastFade(tester);
      expect(c.deleteCalls, hasLength(1));
      expect(deleteStrip, findsOneWidget);

      // Leave selection while the delete runs, then try the menu action.
      await tester.tap(selectToggle);
      await tester.pump();
      expect(selectionToolbar, findsNothing);
      await menuSelect(_gamma);
      expect(
        selectionToolbar,
        findsNothing,
        reason: 'selection must not be opened while a delete is running',
      );
      expect(find.byType(Checkbox), findsNothing);
      expect(deleteStrip, findsOneWidget);
      expect(c.deleteCalls, hasLength(1));

      // No frame is scheduled when the gate opens, so the first pump only
      // runs the continuation that composes the result; the phase fade then
      // needs the usual pumps.
      gate.complete();
      await tester.pump();
      await pumpPastFade(tester);
      expect(tester.widget<Text>(stripTitle).data, l.libraryDeletedCount(2));
      // Let the success strip finish its 4 s dwell and fade.
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump();
      expect(deleteStrip, findsNothing);

      // An active batch transcription blocks the same action.
      c.setBatchState(active: true);
      await pumpPastFade(tester);
      expect(transcribeStrip, findsOneWidget);
      await menuSelect(_gamma);
      expect(
        selectionToolbar,
        findsNothing,
        reason: 'selection must not be opened while a transcription runs',
      );
      c.setBatchState(active: false, progress: null);
      await pumpPastFade(tester);
      expect(transcribeStrip, findsNothing);

      // Control again: idle, the same action enters selection.
      expect(await menuSelect(_gamma), isTrue);
      expect(selectionToolbar, findsOneWidget);
      expect(checkboxOf(tester, _gamma).value, isTrue);
      expect(find.byType(Checkbox), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a throwing controller clears the strip and releases deleting', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    final throwGate = Completer<void>();
    final c = _LocalTaskController()..exportedPaths = [_alpha, _beta];
    addTearDown(c.dispose);
    c.onDelete = (paths) async {
      await throwGate.future;
      throw StateError('disk unavailable');
    };

    await pumpFiles(tester, c);
    await enterSelection(tester);
    await tapRow(tester, _alpha);
    await tapRow(tester, _beta);
    await confirmDelete(tester, l);

    // Pending: the tab is locked and the preparing strip is shown.
    expect(deleteStrip, findsOneWidget);
    expect(
      tester.widget<Text>(stripTitle).data,
      l.batchTaskLocalDeletePreparing,
    );
    expect(find.byTooltip(l.libraryDeleting), findsOneWidget);

    throwGate.completeError(StateError('disk unavailable'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();

    // The error was handled by the tab (no uncaught zone error), the strip is
    // gone and selection is unlocked.
    expect(tester.takeException(), isNull);
    expect(deleteStrip, findsNothing);
    expect(stripTitle, findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    expect(find.byTooltip(l.libraryDeleting), findsNothing);
    expect(find.byTooltip(l.libraryDeleteSelected), findsOneWidget);
    final deleteButton = tester.widget<IconButton>(
      find.byWidgetPredicate(
        (widget) =>
            widget is IconButton && widget.tooltip == l.libraryDeleteSelected,
      ),
    );
    expect(deleteButton.onPressed, isNotNull);
    expect(tester.widget<TextButton>(selectToggle).onPressed, isNotNull);
    expect(selectionToolbar, findsOneWidget);
    expect(find.text(l.librarySelectedCount(2)), findsOneWidget);

    // Rows can be toggled again, proving the tab left the deleting state.
    await tapRow(tester, _alpha);
    expect(find.text(l.librarySelectedCount(1)), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'starting a batch transcription clears a stale local delete strip',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final c = _LocalTaskController()
        ..asrConfiguredFlag = true
        ..exportedPaths = [_alpha, _beta];
      addTearDown(c.dispose);
      c.onDelete = (paths) async {
        c.exportedPaths = c.exportedPaths
            .where((path) => path != _alpha)
            .toList();
        c.publishTask(null);
        return (deleted: 1, failed: <String>['$_beta：无法删除']);
      };
      final transcribeGate = Completer<BatchTranscriptionOutcome>();
      c.transcribeGate = transcribeGate;

      await pumpFiles(tester, c);
      await enterSelection(tester);
      await tapRow(tester, _alpha);
      await tapRow(tester, _beta);
      await confirmDelete(tester, l);
      await pumpPastFade(tester);

      // A terminal failure strip is on screen and beta is still selected.
      expect(deleteStrip, findsOneWidget);
      expect(
        tester.widget<Text>(stripTitle).data,
        l.libraryDeletedWithFailures(1, 1),
      );
      expect(stripRetry, findsOneWidget);
      expect(find.text(l.librarySelectedCount(1)), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('local-transcribe-selected')));
      await tester.pump();

      expect(c.transcribeCalls, hasLength(1));
      expect(c.transcribeCalls.single, [_beta]);
      // Right at the start the stale delete strip and its retry snapshot are
      // gone, before the controller publishes any transcription progress.
      expect(deleteStrip, findsNothing);
      expect(stripRetry, findsNothing);
      expect(stripTitle, findsNothing);

      // With the controller active but before progress, the strip shows the
      // preparing transcription copy.
      c.setBatchState(active: true);
      await pumpPastFade(tester);
      expect(transcribeStrip, findsOneWidget);
      expect(deleteStrip, findsNothing);
      expect(
        tester.widget<Text>(stripTitle).data,
        l.libraryBatchTranscribePreparing,
      );
      expect(find.textContaining('已删除'), findsNothing);

      // With progress it switches to the transcribing label and counter.
      c.setBatchState(
        active: true,
        progress: const BatchProgress(
          kind: BatchProgressKind.localTranscribe,
          index: 1,
          total: 1,
          label: 'Beta',
          canCancel: true,
        ),
      );
      await pumpPastFade(tester);
      expect(
        tester.widget<Text>(stripTitle).data,
        l.batchTaskTranscribingLabel('Beta'),
      );
      expect(tester.widget<Text>(stripCounter).data, '1 / 1');

      c.setBatchState(active: false, progress: null);
      transcribeGate.complete(
        const BatchTranscriptionOutcome(
          transcribed: 1,
          skipped: 0,
          failed: <BatchTranscriptionFailure>[],
          remainingPaths: <String>[],
          cancelled: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(transcribeStrip, findsNothing);
      expect(deleteStrip, findsNothing);
      // Batch transcription keeps its terminal SnackBar.
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.text(l.libraryBatchTranscribedCount(1)), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'transcribing progress renders in the pinned strip and not inside the toolbar',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final c = _LocalTaskController()
        ..asrConfiguredFlag = true
        ..exportedPaths = [_beta, _alpha];
      addTearDown(c.dispose);
      final transcribeGate = Completer<BatchTranscriptionOutcome>();
      c.transcribeGate = transcribeGate;

      await pumpFiles(tester, c);
      await enterSelection(tester);
      await tapRow(tester, _beta);
      await tapRow(tester, _alpha);
      await tester.tap(find.byKey(const ValueKey('local-transcribe-selected')));
      await tester.pump();
      expect(c.transcribeCalls.single.toSet(), {_alpha, _beta});

      c.setBatchState(
        active: true,
        progress: const BatchProgress(
          kind: BatchProgressKind.localTranscribe,
          index: 1,
          total: 2,
          label: 'Alpha',
          canCancel: true,
        ),
      );
      await pumpPastFade(tester);

      // The strip is pinned in the tab, not rendered by the selection toolbar.
      expect(transcribeStrip, findsOneWidget);
      expect(
        find.descendant(of: selectionToolbar, matching: transcribeStrip),
        findsNothing,
      );
      expect(
        find.descendant(of: selectionToolbar, matching: stripTitle),
        findsNothing,
      );
      expect(
        find.descendant(of: selectionToolbar, matching: transcribeStop),
        findsNothing,
      );
      expect(
        find.descendant(of: selectionToolbar, matching: stripBar),
        findsNothing,
      );
      // The toolbar is still present with its destructive actions disabled.
      expect(selectionToolbar, findsOneWidget);
      expect(
        tester
            .widget<IconButton>(
              find.byKey(const ValueKey('local-rename-selected')),
            )
            .onPressed,
        isNull,
      );

      // Running copy: transcribing label, counter, index/total fraction and
      // an enabled stop action.
      expect(
        tester.widget<Text>(stripTitle).data,
        l.batchTaskTranscribingLabel('Alpha'),
      );
      expect(tester.widget<Text>(stripCounter).data, '1 / 2');
      final bar = tester.widget<LinearProgressIndicator>(stripBar);
      expect(bar.value, closeTo(0.5, 1e-9));
      expect(bar.color, AppThemeColors.light.accent);
      expect(bar.backgroundColor, AppThemeColors.light.border);
      expect(transcribeStop, findsOneWidget);
      expect(
        find.descendant(of: transcribeStop, matching: find.text(l.libraryStop)),
        findsOneWidget,
      );
      expect(tester.widget<TextButton>(transcribeStop).onPressed, isNotNull);
      expect(stripRetry, findsNothing);
      expect(stripDismiss, findsNothing);

      // Pinned geometry: below the chrome and above the list, aligned to the
      // same horizontal bounds as the search row.
      final stripRect = tester.getRect(transcribeStrip);
      final chromeRect = tester.getRect(
        find.byKey(const ValueKey('local-header-scroll')),
      );
      final searchRect = tester.getRect(
        find.byKey(const ValueKey('local-recording-search-box')),
      );
      final toggleRect = tester.getRect(selectToggle);
      final firstRowRect = tester.getRect(_row(_beta));
      expect(stripRect.top, greaterThanOrEqualTo(chromeRect.bottom - 0.01));
      expect(stripRect.bottom, lessThanOrEqualTo(firstRowRect.top + 0.01));
      expect(stripRect.left, closeTo(searchRect.left, 0.01));
      expect(stripRect.right, closeTo(toggleRect.right, 0.01));

      // Stop requests cancellation through the controller and the strip
      // switches to the stopping copy with the button disabled.
      await tester.tap(transcribeStop);
      await tester.pump();
      expect(c.cancelBatchCalls, 1);
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump(const Duration(milliseconds: 20));
      expect(
        tester.widget<Text>(stripTitle).data,
        l.libraryBatchTranscribeStoppingCurrentItem,
      );
      expect(tester.widget<Text>(stripCounter).data, '1 / 2');
      expect(tester.widget<TextButton>(transcribeStop).onPressed, isNull);

      c.setBatchState(active: false, progress: null, cancelRequested: false);
      transcribeGate.complete(
        const BatchTranscriptionOutcome(
          transcribed: 0,
          skipped: 0,
          failed: <BatchTranscriptionFailure>[],
          remainingPaths: [_alpha, _beta],
          cancelled: true,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(transcribeStrip, findsNothing);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'task continues tooltip appears while transcribing and tapping done does not cancel',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final c = _LocalTaskController()
        ..asrConfiguredFlag = true
        ..exportedPaths = [_beta, _alpha];
      addTearDown(c.dispose);
      final transcribeGate = Completer<BatchTranscriptionOutcome>();
      c.transcribeGate = transcribeGate;

      await pumpFiles(tester, c);
      await enterSelection(tester);
      await tapRow(tester, _beta);
      await tapRow(tester, _alpha);
      // No task runs yet: the selecting capsule offers plain exit selection.
      expect(find.byTooltip(l.libraryExitSelection), findsOneWidget);
      expect(find.byTooltip(l.libraryExitSelectionTaskContinues), findsNothing);

      await tester.tap(find.byKey(const ValueKey('local-transcribe-selected')));
      await tester.pump();
      c.setBatchState(
        active: true,
        progress: const BatchProgress(
          kind: BatchProgressKind.localTranscribe,
          index: 1,
          total: 2,
          label: 'Alpha',
          canCancel: true,
        ),
      );
      await pumpPastFade(tester);

      // Selecting during the active task: the tooltip warns that exiting
      // keeps the task running.
      expect(
        find.byTooltip(l.libraryExitSelectionTaskContinues),
        findsOneWidget,
      );
      expect(find.byTooltip(l.libraryExitSelection), findsNothing);
      expect(
        find.descendant(of: selectToggle, matching: find.text(l.libraryDone)),
        findsOneWidget,
      );

      await tester.tap(selectToggle);
      await tester.pump();

      expect(c.cancelBatchCalls, 0);
      expect(c.transcribeCalls, hasLength(1));
      expect(selectionToolbar, findsNothing);
      expect(
        find.descendant(of: selectToggle, matching: find.text(l.librarySelect)),
        findsOneWidget,
      );
      expect(find.byTooltip(l.librarySelect), findsOneWidget);
      expect(transcribeStrip, findsOneWidget);
      expect(
        tester.widget<Text>(stripTitle).data,
        l.batchTaskTranscribingLabel('Alpha'),
      );
      expect(tester.widget<Text>(stripCounter).data, '1 / 2');
      // Re-entering selection stays closed while the transcription runs.
      expect(tester.widget<TextButton>(selectToggle).onPressed, isNull);

      c.setBatchState(active: false, progress: null);
      transcribeGate.complete(
        const BatchTranscriptionOutcome(
          transcribed: 2,
          skipped: 0,
          failed: <BatchTranscriptionFailure>[],
          remainingPaths: <String>[],
          cancelled: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(transcribeStrip, findsNothing);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.text(l.libraryBatchTranscribedCount(2)), findsOneWidget);
      // Once the task ends the capsule is usable again.
      expect(tester.widget<TextButton>(selectToggle).onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'local chrome scrolls instead of overflowing at 480x400 2.0 with a task strip',
    (tester) async {
      const size = Size(480, 400);
      const scale = 2.0;

      // Part 1: a selected row hidden by the search query keeps the hidden
      // selection hint visible; with the partial strip pinned, the chrome is
      // taller than the space left and must scroll instead of overflowing.
      for (final variant in const [
        ('zh', Brightness.light),
        ('en', Brightness.light),
        ('en', Brightness.dark),
      ]) {
        final locale = Locale(variant.$1);
        final l = lookupAppLocalizations(locale);
        final theme = variant.$2 == Brightness.light
            ? AppTheme.light
            : AppTheme.dark;
        final c = _LocalTaskController()
          ..exportedPaths = [_alpha, _beta, _gamma];
        addTearDown(c.dispose);
        c.onDelete = (paths) async {
          c.exportedPaths = c.exportedPaths
              .where((path) => path != _alpha && path != _gamma)
              .toList();
          c.publishTask(null);
          return (deleted: 2, failed: <String>['$_beta：无法删除']);
        };

        await pumpFiles(
          tester,
          c,
          size: size,
          scale: scale,
          locale: locale,
          theme: theme,
        );

        await enterSelection(tester);
        // At 2.0 the toolbar is compact and offers select-all through its
        // tooltip.
        await tester.tap(find.byTooltip(l.librarySelectAll));
        await tester.pump();
        // All three rows are selected: the delete action is enabled.
        expect(
          tester
              .widget<IconButton>(
                find.byWidgetPredicate(
                  (widget) =>
                      widget is IconButton &&
                      widget.tooltip == l.libraryDeleteSelected,
                ),
              )
              .onPressed,
          isNotNull,
        );

        await tester.enterText(
          find.byKey(const ValueKey('local-recording-search')),
          'Alpha',
        );
        await tester.pump();
        expect(
          find.byKey(const ValueKey('local-hidden-selection')),
          findsOneWidget,
        );

        await confirmDelete(tester, l, scale2: true);
        await pumpPastFade(tester);
        expect(tester.takeException(), isNull);

        final strip = deleteStrip;
        expect(strip, findsOneWidget);
        expect(
          tester.widget<Text>(stripTitle).data,
          l.libraryDeletedWithFailures(2, 1),
        );
        expect(stripRetry, findsOneWidget);

        final headerScroll = find.byKey(const ValueKey('local-header-scroll'));
        expect(headerScroll, findsOneWidget);
        final headerRect = tester.getRect(headerScroll);
        final stripRect = tester.getRect(strip);
        // The strip stays inside the viewport and directly below the chrome.
        expect(stripRect.top, greaterThanOrEqualTo(0));
        expect(stripRect.bottom, lessThanOrEqualTo(size.height + 0.01));
        expect(stripRect.top, greaterThanOrEqualTo(headerRect.bottom - 0.01));
        // The chrome viewport is bounded and its content overflows into a
        // scroll range; the hidden selection hint is reachable by scrolling.
        final headerScrollable = _verticalScrollable(tester, headerScroll);
        expect(headerScrollable.position.maxScrollExtent, greaterThan(0));
        final hint = find.byKey(const ValueKey('local-hidden-selection'));
        expect(hint, findsOneWidget);
        headerScrollable.position.jumpTo(
          headerScrollable.position.maxScrollExtent,
        );
        await tester.pump();
        final hintRect = tester.getRect(hint);
        final viewportRect = tester.getRect(headerScroll);
        expect(
          headerScrollable.position.pixels,
          closeTo(headerScrollable.position.maxScrollExtent, 0.01),
        );
        // Scrolling to the end brings the bottom of the hidden-selection hint
        // into the bounded chrome viewport (the English 2.0 copy can be taller
        // than the viewport, so only its visible lower part must sit inside).
        expect(hintRect.bottom, lessThanOrEqualTo(viewportRect.bottom + 0.01));
        expect(hintRect.bottom, greaterThan(viewportRect.top + 0.01));
        // The strip kept its measured height and is still fully painted.
        final widget = tester.widget<BatchTaskStrip>(strip);
        expect(
          stripRect.height,
          closeTo(
            BatchTaskStrip.heightFor(
              tester.element(strip),
              widget.view,
              maxWidth: stripRect.width,
            ),
            0.5,
          ),
        );
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }

      // Part 2: the tallest local terminal copy (English partial at 2.0) is
      // shorter than the local tab viewport at 480x400, so at natural height
      // the strip fits without clamping or scrolling. Once the local viewport
      // drops below the strip height (120 pt here), the slot clamps to the
      // viewport and the strip scrolls inside it, with no overflow and no room
      // for the chrome or the list.
      final en = lookupAppLocalizations(const Locale('en'));
      final viewportHeight = ValueNotifier<double>(400);
      addTearDown(viewportHeight.dispose);
      final tall = _LocalTaskController()..exportedPaths = [_alpha, _beta];
      addTearDown(tall.dispose);
      tall.onDelete = (paths) async {
        tall.exportedPaths = tall.exportedPaths
            .where((path) => path != _alpha)
            .toList();
        tall.publishTask(null);
        return (deleted: 1, failed: <String>['$_beta：无法删除']);
      };

      await tester.pumpWidget(
        ChangeNotifierProvider<RecorderController>.value(
          value: tall,
          child: MaterialApp(
            theme: AppTheme.light,
            locale: const Locale('en'),
            supportedLocales: AppL10n.supportedLocales,
            localizationsDelegates: AppL10n.delegates,
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: const TextScaler.linear(scale)),
              child: child!,
            ),
            home: Scaffold(
              body: ValueListenableBuilder<double>(
                valueListenable: viewportHeight,
                builder: (context, height, _) => Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: size.width,
                    height: height,
                    child: const FilesBody(padding: EdgeInsets.zero),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      await enterSelection(tester);
      // The rows sit low in the short zero-padding body: scroll each row into
      // view before toggling it.
      for (final path in const [_alpha, _beta]) {
        await tester.ensureVisible(_row(path));
        await tester.pump();
        await tester.tap(_row(path));
        await tester.pump();
      }
      await confirmDelete(tester, en, scale2: true);
      await pumpPastFade(tester);
      expect(tall.deleteCalls, hasLength(1));
      expect(tall.deleteCalls.single.toSet(), {_alpha, _beta});
      expect(tester.takeException(), isNull);
      expect(deleteStrip, findsOneWidget);
      expect(
        tester.widget<Text>(stripTitle).data,
        en.libraryDeletedWithFailures(1, 1),
      );
      expect(stripRetry, findsOneWidget);
      final naturalRect = tester.getRect(deleteStrip);
      final naturalWidget = tester.widget<BatchTaskStrip>(deleteStrip);
      final expectedHeight = BatchTaskStrip.heightFor(
        tester.element(deleteStrip),
        naturalWidget.view,
        maxWidth: naturalRect.width,
      );
      expect(naturalRect.height, closeTo(expectedHeight, 0.5));
      expect(naturalRect.bottom, lessThanOrEqualTo(size.height + 0.01));
      final tabViewport = tester.getRect(find.byType(TabBarView));
      expect(
        naturalRect.bottom,
        lessThanOrEqualTo(tabViewport.bottom + 0.01),
        reason: 'the natural-height local strip fits the tab viewport',
      );
      final naturalSlot = find.ancestor(
        of: deleteStrip,
        matching: find.byType(SingleChildScrollView),
      );
      expect(naturalSlot, findsOneWidget);
      final naturalSlotScrollable = _verticalScrollable(tester, naturalSlot);
      expect(
        naturalSlotScrollable.position.maxScrollExtent,
        lessThanOrEqualTo(0.5),
        reason: 'an unclamped natural-height local slot does not scroll',
      );

      // Shorten the local viewport below the strip height: the slot clamps to
      // the viewport and the strip scrolls inside it; header and list get 0.
      viewportHeight.value = 120;
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(deleteStrip, findsOneWidget);
      final headerScroll = find.byKey(const ValueKey('local-header-scroll'));
      expect(tester.getSize(headerScroll).height, closeTo(0, 0.01));
      final slotScroll = find.ancestor(
        of: deleteStrip,
        matching: find.byType(SingleChildScrollView),
      );
      expect(slotScroll, findsOneWidget);
      final slotRect = tester.getRect(slotScroll);
      expect(slotRect.height, lessThanOrEqualTo(120));
      expect(slotRect.top, greaterThanOrEqualTo(0));
      expect(slotRect.bottom, lessThanOrEqualTo(120.01));
      // The 120 pt body leaves the local tab viewport only the tab bar and gap
      // deducted (the FilesBody header collapses to 0); the clamped strip
      // block fills that whole tab viewport.
      final clampedViewport = tester.getRect(find.byType(TabBarView));
      expect(
        slotRect.height + 2 * AppSpacing.xs,
        closeTo(clampedViewport.height, 0.5),
        reason: 'the clamped local strip block fills the tab viewport',
      );
      final slotScrollable = _verticalScrollable(tester, slotScroll);
      expect(slotScrollable.position.maxScrollExtent, greaterThan(0));
      // The strip still renders at its measured height inside the clamped
      // slot, scrollable rather than overflowing.
      final clampedStripHeight = tester.getSize(deleteStrip).height;
      expect(clampedStripHeight, closeTo(expectedHeight, 0.5));
      expect(
        clampedStripHeight,
        greaterThan(slotRect.height + 0.5),
        reason: 'the clamped slot is shorter than the strip it scrolls',
      );
      expect(
        tester
            .getSize(find.byKey(const ValueKey('local-recordings-refresh')))
            .height,
        closeTo(0, 0.01),
        reason: 'the list gets no height under the clamped strip',
      );
      // The top row (and its dismiss button) stays reachable in the clamped
      // slot.
      await tester.tap(stripDismiss);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(deleteStrip, findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'the terminal strip survives leaving selection and its retry still uses the snapshot',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      var attempt = 0;
      final c = _LocalTaskController()..exportedPaths = [_alpha, _beta, _gamma];
      addTearDown(c.dispose);
      c.onDelete = (paths) async {
        attempt++;
        if (attempt == 1) {
          c.exportedPaths = c.exportedPaths
              .where((path) => path != _alpha)
              .toList();
          c.publishTask(null);
          return (deleted: 1, failed: <String>['$_beta：无法删除']);
        }
        c.exportedPaths = c.exportedPaths
            .where((path) => path != _beta)
            .toList();
        c.publishTask(null);
        return (deleted: 1, failed: const <String>[]);
      };

      await pumpFiles(tester, c);
      await enterSelection(tester);
      await tapRow(tester, _alpha);
      await tapRow(tester, _beta);
      await confirmDelete(tester, l);
      await pumpPastFade(tester);
      expect(deleteStrip, findsOneWidget);
      expect(
        tester.widget<Text>(stripTitle).data,
        l.libraryDeletedWithFailures(1, 1),
      );
      expect(stripRetry, findsOneWidget);
      expect(selectionToolbar, findsOneWidget);

      // Both ways out of selection close the toolbar only: the result, its
      // retry and its close button stay above the list.
      final toolbarCancel = find.descendant(
        of: selectionToolbar,
        matching: find.byTooltip(l.libraryCancelSelection),
      );
      expect(toolbarCancel, findsOneWidget);
      await tester.tap(toolbarCancel);
      await tester.pump();
      expect(selectionToolbar, findsNothing);
      expect(find.text(l.librarySelectedCount(1)), findsNothing);
      expect(deleteStrip, findsOneWidget);
      expect(
        tester.widget<Text>(stripTitle).data,
        l.libraryDeletedWithFailures(1, 1),
      );
      expect(stripRetry, findsOneWidget);
      expect(stripDismiss, findsOneWidget);
      expect(
        find.descendant(of: selectToggle, matching: find.text(l.librarySelect)),
        findsOneWidget,
      );

      // Re-entering selection, checking another row and leaving through the
      // capsule changes nothing for the retry either.
      await enterSelection(tester);
      await tapRow(tester, _gamma);
      expect(find.text(l.librarySelectedCount(1)), findsOneWidget);
      await tester.tap(selectToggle);
      await tester.pump();
      expect(selectionToolbar, findsNothing);
      expect(deleteStrip, findsOneWidget);
      expect(
        tester.widget<Text>(stripTitle).data,
        l.libraryDeletedWithFailures(1, 1),
      );
      expect(stripRetry, findsOneWidget);

      // Only the failed row goes, without selection mode being reopened.
      await tester.tap(stripRetry);
      await pumpPastFade(tester);

      expect(c.deleteCalls, hasLength(2));
      expect(c.deleteCalls[1], [_beta]);
      expect(c.exportedPaths, [_gamma]);
      expect(_row(_beta), findsNothing);
      expect(_row(_gamma), findsOneWidget);
      expect(deleteStrip, findsOneWidget);
      expect(tester.widget<Text>(stripTitle).data, l.libraryDeletedCount(1));
      expect(stripRetry, findsNothing);
      expect(selectionToolbar, findsNothing);
      expect(
        find.descendant(of: selectToggle, matching: find.text(l.librarySelect)),
        findsOneWidget,
      );
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'the transcribe retry SnackBar action is ignored while a local delete runs',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final deleteGate = Completer<void>();
      var deleteAttempt = 0;
      final c = _LocalTaskController()
        ..asrConfiguredFlag = true
        ..exportedPaths = [_alpha, _beta, _gamma];
      addTearDown(c.dispose);
      c.onTranscribe = (paths) async => BatchTranscriptionOutcome(
        transcribed: 1,
        skipped: 0,
        failed: [(path: _beta, reason: '服务超时')],
        remainingPaths: [_beta, _gamma],
        cancelled: false,
      );
      c.onDelete = (paths) async {
        deleteAttempt++;
        c.publishTask(
          BatchTaskSnapshot(
            kind: BatchTaskKind.localDelete,
            phase: BatchTaskPhase.running,
            index: deleteAttempt,
            total: 2,
          ),
        );
        await deleteGate.future;
        c.exportedPaths = c.exportedPaths
            .where((path) => !paths.contains(path))
            .toList();
        c.publishTask(null);
        return (deleted: 2, failed: const <String>[]);
      };

      await pumpFiles(tester, c);
      await enterSelection(tester);
      await tapRow(tester, _alpha);
      await tapRow(tester, _beta);
      await tapRow(tester, _gamma);

      // A partial batch transcription leaves its retry SnackBar and keeps the
      // unfinished rows selected.
      await tester.tap(find.byKey(const ValueKey('local-transcribe-selected')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(c.transcribeCalls, hasLength(1));
      expect(
        find.descendant(
          of: find.byType(SnackBar),
          matching: find.text(l.libraryRetryUnfinished),
        ),
        findsOneWidget,
      );
      expect(find.text(l.librarySelectedCount(2)), findsOneWidget);

      // A batch delete starts on the two unfinished rows and is in flight.
      await confirmDelete(tester, l);
      await pumpPastFade(tester);
      expect(c.deleteCalls, hasLength(1));
      expect(c.deleteCalls.single.toSet(), {_beta, _gamma});
      expect(deleteStrip, findsOneWidget);
      expect(
        tester.widget<Text>(stripTitle).data,
        l.batchTaskLocalDeleteRunning,
      );
      expect(tester.widget<Text>(stripCounter).data, '1 / 2');

      // The retry action outlived its batch. It must neither start a second
      // mutation nor replace the delete's task state.
      final retryAction = find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(l.libraryRetryUnfinished),
      );
      expect(retryAction, findsOneWidget);
      await tester.tap(retryAction);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(c.transcribeCalls, hasLength(1));
      expect(deleteStrip, findsOneWidget);
      expect(
        tester.widget<Text>(stripTitle).data,
        l.batchTaskLocalDeleteRunning,
      );
      expect(tester.widget<Text>(stripCounter).data, '1 / 2');

      // The delete finishes and reports its own result.
      deleteGate.complete();
      await pumpPastFade(tester);
      expect(_row(_beta), findsNothing);
      expect(_row(_gamma), findsNothing);
      expect(_row(_alpha), findsOneWidget);
      expect(c.transcribeCalls, hasLength(1));
      expect(deleteStrip, findsOneWidget);
      expect(tester.widget<Text>(stripTitle).data, l.libraryDeletedCount(2));
      expect(stripRetry, findsNothing);
      expect(find.textContaining('已删除'), findsOneWidget);
      // Pressing a SnackBar action closes that SnackBar; the ignored retry
      // replaced it with no transcription result.
      expect(
        find.byType(SnackBar),
        findsNothing,
        reason: 'the ignored retry produced no result notice',
      );
      expect(find.text(l.libraryBatchTranscribedCount(2)), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  // The retry SnackBar outlives its batch and reaches `_runTranscribeSelected`
  // directly. Each state below alone disables the toolbar entry, so it must
  // refuse the action too, and a refused action must leave the tab exactly as
  // it was: the result strip of an earlier delete, its Retry and the
  // selection. A local delete in flight is the case above.
  for (final blockedBy in const [
    'single transcription',
    'batch transcription',
    'rename window',
    'export in progress',
    'Wi-Fi export session',
    'auto transfer',
    'BLE download',
    'save in flight',
    'rename in flight',
  ]) {
    testWidgets('the transcribe retry action is ignored: $blockedBy', (
      tester,
    ) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final reason = 'blocked by $blockedBy';
      final c = _LocalTaskController()
        ..asrConfiguredFlag = true
        ..exportedPaths = [_alpha, _beta, _gamma];
      addTearDown(c.dispose);
      c.onTranscribe = (paths) async => BatchTranscriptionOutcome(
        transcribed: 1,
        skipped: 0,
        failed: [(path: _beta, reason: '服务超时')],
        remainingPaths: [_beta, _gamma],
        cancelled: false,
      );
      // The delete of the two unfinished rows keeps the second one.
      c.onDelete = (paths) async {
        c.exportedPaths = c.exportedPaths.where((p) => p != _beta).toList();
        c.publishTask(null);
        return (deleted: paths.length - 1, failed: const <String>[_gamma]);
      };

      await pumpFiles(tester, c);
      await enterSelection(tester);
      await tapRow(tester, _alpha);
      await tapRow(tester, _beta);
      await tapRow(tester, _gamma);
      // A partial batch transcription leaves its retry SnackBar.
      await tester.tap(find.byKey(const ValueKey('local-transcribe-selected')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(c.transcribeCalls, hasLength(1), reason: reason);
      final retryAction = find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(l.libraryRetryUnfinished),
      );
      expect(retryAction, findsOneWidget, reason: reason);

      // A partial batch delete leaves its result in the strip, with Retry for
      // the row that is still there and still selected.
      await confirmDelete(tester, l);
      await pumpPastFade(tester);
      expect(c.deleteCalls, hasLength(1), reason: reason);
      expect(deleteStrip, findsOneWidget, reason: reason);
      expect(
        tester.widget<Text>(stripTitle).data,
        l.libraryDeletedWithFailures(1, 1),
      );
      expect(stripRetry, findsOneWidget, reason: reason);
      expect(_row(_beta), findsNothing);
      expect(find.text(l.librarySelectedCount(1)), findsOneWidget);
      expect(checkboxOf(tester, _gamma).value, isTrue);
      final entry = find.byKey(const ValueKey('local-transcribe-selected'));
      expect(
        tester.widget<IconButton>(entry).onPressed,
        isNotNull,
        reason: '$reason: control, nothing blocks the entry yet',
      );

      // Each of these alone closes the toolbar entry. None is a local
      // delete: the earlier case covers that one.
      switch (blockedBy) {
        case 'single transcription':
          c.setSingleTranscription(
            const LocalTranscriptionProgress(
              fileId: 7,
              path: _gamma,
              starting: true,
            ),
          );
        case 'batch transcription':
          c.setBatchState(active: true);
        case 'rename window':
          c.phase = AppPhase.busy;
          c.notifyListeners();
        case 'export in progress':
          c.exportingFlag = true;
          c.notifyListeners();
        case 'Wi-Fi export session':
          c.wifiSessionFlag = true;
          c.notifyListeners();
        case 'auto transfer':
          c.autoTransferFlag = true;
          c.notifyListeners();
        case 'BLE download':
          c.activeBleDownloadId = 41;
          c.notifyListeners();
        case 'save in flight':
          c.shareGate = Completer<List<String>>();
          await tester.tap(find.byTooltip(l.librarySaveSelected));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          expect(c.shareCalls, 1, reason: '$reason: share preparation pending');
        case 'rename in flight':
          c.renameGate = Completer<String>();
          await tester.tap(_row(_alpha), buttons: kSecondaryMouseButton);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          final rename = find.byKey(ValueKey('local-row-menu-$_alpha-rename'));
          expect(rename, findsOneWidget, reason: reason);
          await tester.tap(rename);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          await tester.enterText(
            find.byKey(ValueKey('local-row-rename-input-$_alpha')),
            '改名',
          );
          await tester.tap(find.text(l.librarySave));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          expect(c.renameCalls, [_alpha], reason: '$reason: rename pending');
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        tester.widget<IconButton>(entry).onPressed,
        isNull,
        reason: '$reason: the toolbar entry is disabled',
      );
      expect(
        retryAction,
        findsOneWidget,
        reason: '$reason: the retry action outlived its batch',
      );

      // The action reaches the code behind that entry. The same states must
      // refuse it, and a refused action changes nothing.
      await tester.tap(retryAction);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      // Any later repaint shows the same selection: nothing was dropped
      // without the screen hearing of it.
      c.notifyListeners();
      await tester.pump();
      expect(c.transcribeCalls, hasLength(1), reason: '$reason: no retry');
      expect(
        find.byType(SnackBar),
        findsNothing,
        reason: '$reason: the ignored retry produced no result notice',
      );
      expect(
        find.text(l.librarySelectedCount(1)),
        findsOneWidget,
        reason: '$reason: the selection stays',
      );
      expect(checkboxOf(tester, _gamma).value, isTrue, reason: reason);
      // A running transcription owns the strip meanwhile.
      if (blockedBy != 'batch transcription') {
        expect(deleteStrip, findsOneWidget, reason: '$reason: strip stays');
        expect(stripRetry, findsOneWidget, reason: reason);
        expect(
          tester.widget<Text>(stripTitle).data,
          l.libraryDeletedWithFailures(1, 1),
          reason: reason,
        );
      }

      // The blocking state ends: the delete's result and its Retry are still
      // there. A Retry would delete only the row that failed.
      switch (blockedBy) {
        case 'single transcription':
          c.setSingleTranscription(null);
        case 'batch transcription':
          c.setBatchState(active: false, progress: null);
        case 'rename window':
          c.phase = AppPhase.idle;
          c.notifyListeners();
        case 'export in progress':
          c.exportingFlag = false;
          c.notifyListeners();
        case 'Wi-Fi export session':
          c.wifiSessionFlag = false;
          c.notifyListeners();
        case 'auto transfer':
          c.autoTransferFlag = false;
          c.notifyListeners();
        case 'BLE download':
          c.activeBleDownloadId = null;
          c.notifyListeners();
        case 'save in flight':
          c.shareGate!.completeError(
            const LocalSharePreparationException(<String>['x']),
          );
        case 'rename in flight':
          c.renameGate!.complete('/tmp/renamed.wav');
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        deleteStrip,
        findsOneWidget,
        reason: '$reason: the result outlives the blocking state',
      );
      expect(
        tester.widget<Text>(stripTitle).data,
        l.libraryDeletedWithFailures(1, 1),
        reason: reason,
      );
      expect(stripRetry, findsOneWidget, reason: reason);
      expect(
        find.text(l.librarySelectedCount(1)),
        findsOneWidget,
        reason: '$reason: the selection outlives the blocking state',
      );
      expect(checkboxOf(tester, _gamma).value, isTrue, reason: reason);
      expect(c.transcribeCalls, hasLength(1), reason: reason);
      expect(tester.takeException(), isNull, reason: reason);
    });
  }
}

/// Returns the vertical [ScrollableState] inside [within]. The chrome also
/// holds a horizontally scrolling text field, so the axis is filtered.
ScrollableState _verticalScrollable(WidgetTester tester, Finder within) {
  final finder = find.descendant(
    of: within,
    matching: find.byWidgetPredicate(
      (widget) =>
          widget is Scrollable && widget.axisDirection == AxisDirection.down,
    ),
  );
  expect(finder, findsOneWidget);
  return tester.state<ScrollableState>(finder);
}

/// Scripted local-library controller: publish delete snapshots explicitly,
/// fold transcription progress through the production getters, and record
/// every batch call.
class _LocalTaskController extends RecorderController {
  _LocalTaskController() : super(loadPersistedState: false);

  bool asrConfiguredFlag = false;

  BatchTaskSnapshot? _task;

  @override
  BatchTaskSnapshot? get batchTask => _task ?? super.batchTask;

  void publishTask(BatchTaskSnapshot? snapshot) {
    _task = snapshot;
    notifyListeners();
  }

  final List<List<String>> deleteCalls = <List<String>>[];
  Future<({int deleted, List<String> failed})> Function(List<String> paths)?
  onDelete;

  @override
  Future<({int deleted, List<String> failed})> deleteLocalExports(
    Iterable<String> paths,
  ) async {
    final list = paths.toList(growable: false);
    deleteCalls.add(list);
    final handler = onDelete;
    if (handler == null) {
      throw StateError('no delete handler installed');
    }
    return handler(list);
  }

  final List<List<String>> transcribeCalls = <List<String>>[];
  Future<BatchTranscriptionOutcome> Function(List<String> paths)? onTranscribe;
  Completer<BatchTranscriptionOutcome>? transcribeGate;
  bool _batchActive = false;
  bool _batchCancelRequested = false;
  BatchProgress? _progress;
  int cancelBatchCalls = 0;

  /// Stand-ins for the controller's transfer states. Each one alone closes
  /// the local mutating entries.
  bool exportingFlag = false;
  bool wifiSessionFlag = false;
  bool autoTransferFlag = false;
  int? activeBleDownloadId;

  @override
  bool get isExporting => exportingFlag;

  @override
  bool get isWifiExportSession => wifiSessionFlag;

  @override
  bool get autoTransferActive => autoTransferFlag;

  @override
  int? get activeBleDownloadFileId => activeBleDownloadId;

  /// Holds the share preparation open: the tab stays in its saving state.
  Completer<List<String>>? shareGate;
  int shareCalls = 0;

  @override
  Future<List<String>> prepareLocalSharePaths(Iterable<String> paths) {
    shareCalls++;
    return shareGate!.future;
  }

  /// Holds the single-row rename write open: the tab stays in its renaming
  /// state.
  Completer<String>? renameGate;
  final List<String> renameCalls = <String>[];

  @override
  Future<String> renameLocalExport(String path, String label) {
    renameCalls.add(path);
    return renameGate!.future;
  }

  final ValueNotifier<LocalTranscriptionProgress?> _single =
      ValueNotifier<LocalTranscriptionProgress?>(null);

  @override
  ValueListenable<LocalTranscriptionProgress?> get localTranscription =>
      _single;

  /// A single-item transcription job, as the production controller publishes
  /// it.
  void setSingleTranscription(LocalTranscriptionProgress? job) {
    _single.value = job;
    notifyListeners();
  }

  @override
  void dispose() {
    _single.dispose();
    super.dispose();
  }

  void setBatchState({
    required bool active,
    BatchProgress? progress,
    bool cancelRequested = false,
  }) {
    _batchActive = active;
    _progress = progress;
    _batchCancelRequested = cancelRequested;
    notifyListeners();
  }

  @override
  bool get asrConfigured => asrConfiguredFlag;

  @override
  bool get batchTranscriptionActive => _batchActive;

  @override
  bool get batchTranscriptionCancelRequested => _batchCancelRequested;

  @override
  BatchProgress? get batchProgress => _progress;

  @override
  void cancelBatchTranscription() {
    cancelBatchCalls++;
    _batchCancelRequested = true;
    notifyListeners();
  }

  @override
  Future<BatchTranscriptionOutcome> transcribeLocalExports(
    Iterable<String> paths, {
    bool overwriteExisting = false,
  }) async {
    final list = paths.toList(growable: false);
    transcribeCalls.add(list);
    final handler = onTranscribe;
    if (handler != null) return handler(list);
    final gate = transcribeGate;
    if (gate != null) return gate.future;
    return BatchTranscriptionOutcome(
      transcribed: transcribeCalls.last.length,
      skipped: 0,
      failed: const <BatchTranscriptionFailure>[],
      remainingPaths: const <String>[],
      cancelled: false,
    );
  }
}
