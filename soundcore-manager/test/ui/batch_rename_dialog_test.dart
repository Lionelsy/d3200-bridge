// Phase 2B2: batch rename dialog — template fill, per-item validation,
// conflict pre-check, progress, partial-failure results and retry.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/widgets/batch_rename_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('batch_rename_dialog_');
  });

  tearDown(() async {
    try {
      await directory.delete(recursive: true);
    } catch (_) {}
  });

  String export(String name) {
    final file = File(p.join(directory.path, name))
      ..writeAsBytesSync(const [0, 0]);
    return file.path;
  }

  Future<void> openDialog(
    WidgetTester tester,
    RecorderController controller,
    List<String> paths, {
    Size size = const Size(900, 900),
    double scale = 1,
    bool disableAnimations = false,
    void Function(BatchRenameOutcome?)? onResult,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
        child: MaterialApp(
          // Each call mounts a fresh MaterialApp (and Navigator) so a previous
          // dialog cannot survive a later openDialog call in the same test.
          key: UniqueKey(),
          theme: AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale),
              disableAnimations: disableAnimations,
            ),
            child: child!,
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: TextButton(
                  key: const ValueKey('open-batch-rename'),
                  onPressed: () async {
                    final outcome = await showDialog<BatchRenameOutcome>(
                      context: context,
                      barrierDismissible: false,
                      builder: (_) => BatchRenameDialog(paths: paths),
                    );
                    onResult?.call(outcome);
                  },
                  child: const Text('打开'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('open-batch-rename')));
    await tester.pumpAndSettle();
  }

  TextField field(WidgetTester tester, String path) => tester.widget<TextField>(
    find.byKey(ValueKey('batch-rename-field-$path')),
  );

  Finder submitFinder() => find.byKey(const ValueKey('batch-rename-submit'));

  FilledButton submitButton(WidgetTester tester) =>
      tester.widget<FilledButton>(submitFinder());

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

  const templateTokens = <String>['{原名称}', '{序号}', '{序号:02}', '{日期}', '{时间}'];

  Finder templateFinder() =>
      find.byKey(const ValueKey('batch-rename-template'));

  TextField templateField(WidgetTester tester) =>
      tester.widget<TextField>(templateFinder());

  TextEditingController templateController(WidgetTester tester) =>
      templateField(tester).controller!;

  FocusNode templateFocusNode(WidgetTester tester) =>
      templateField(tester).focusNode!;

  Finder tokenChipFinder(String token) =>
      find.byKey(ValueKey('batch-rename-token-$token'));

  Finder resetFinder() =>
      find.byKey(const ValueKey('batch-rename-template-reset'));

  Finder applyTemplateFinder() =>
      find.byKey(const ValueKey('batch-rename-apply-template'));

  /// Whether keyboard focus currently sits on [finder] or inside it.
  bool focusWithin(Finder finder) {
    final context = FocusManager.instance.primaryFocus?.context;
    if (context == null) return false;
    if (finder.evaluate().contains(context)) return true;
    var found = false;
    context.visitAncestorElements((element) {
      if (finder.evaluate().contains(element)) {
        found = true;
        return false;
      }
      return true;
    });
    return found;
  }

  Future<void> tabUntil(
    WidgetTester tester,
    Finder finder, {
    required String description,
  }) async {
    for (var attempt = 0; attempt < 40; attempt++) {
      if (focusWithin(finder)) return;
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    expect(
      focusWithin(finder),
      isTrue,
      reason: 'Tab could not focus $description',
    );
  }

  testWidgets('opens prefilled with labels, suffixes and full previews', (
    tester,
  ) async {
    final wav = export('1783917051_Alpha.wav');
    final opus = export('1783917052_Beta.opus');
    final controller = RecorderController(loadPersistedState: false)
      ..exportedPaths = [wav, opus];
    addTearDown(controller.dispose);

    await openDialog(tester, controller, [wav, opus]);

    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsOneWidget);
    expect(find.text('重命名 2 个录音'), findsOneWidget);
    expect(find.textContaining('保留录音 ID 前缀'), findsOneWidget);
    expect(field(tester, wav).controller!.text, 'Alpha');
    expect(field(tester, opus).controller!.text, 'Beta');
    expect(find.text('.wav'), findsOneWidget);
    expect(find.text('.opus'), findsOneWidget);
    expect(find.textContaining('1783917051_Alpha.wav'), findsOneWidget);
    expect(find.textContaining('1783917052_Beta.opus'), findsOneWidget);
    expect(submitButton(tester).onPressed, isNotNull);

    // Dialog actions use the global 32 pt control height and stay right
    // aligned: cancel first, submit last.
    final cancel = find.byKey(const ValueKey('batch-rename-cancel'));
    expect(tester.getSize(submitFinder()).height, AppLayout.controlMd);
    expect(tester.getSize(cancel).height, AppLayout.controlMd);
    expect(
      tester.getTopLeft(cancel).dx,
      lessThan(tester.getTopLeft(submitFinder()).dx),
    );
    // The primary action ends on the dialog's 24 pt content edge.
    expect(
      tester.getTopRight(submitFinder()).dx,
      tester.getTopRight(find.byKey(const ValueKey('batch-rename-dialog'))).dx -
          AppSpacing.xl,
    );
  });

  testWidgets('template tokens fill every field without writing to disk', (
    tester,
  ) async {
    final first = export('1783917051_Alpha.wav');
    final second = export('1783917052_Beta.wav');
    final third = export('1783917053_Gamma.wav');
    final controller = RecorderController(loadPersistedState: false)
      ..exportedPaths = [first, second, third];
    addTearDown(controller.dispose);
    await openDialog(tester, controller, [first, second, third]);

    await tester.enterText(
      find.byKey(const ValueKey('batch-rename-template')),
      '{日期} 会议 {序号:02}',
    );
    await tester.tap(find.byKey(const ValueKey('batch-rename-apply-template')));
    await tester.pumpAndSettle();

    expect(
      field(tester, first).controller!.text,
      '${dateFor(1783917051)} 会议 01',
    );
    expect(
      field(tester, second).controller!.text,
      '${dateFor(1783917052)} 会议 02',
    );
    expect(
      field(tester, third).controller!.text,
      '${dateFor(1783917053)} 会议 03',
    );
    // The template only filled the inputs; nothing has been renamed yet.
    expect(File(first).existsSync(), isTrue);
    expect(
      File(
        p.join(directory.path, '1783917051_${dateFor(1783917051)} 会议 01.wav'),
      ).existsSync(),
      isFalse,
    );

    await tester.enterText(
      find.byKey(const ValueKey('batch-rename-template')),
      '{原名称}-{时间}-{序号:03}',
    );
    await tester.tap(find.byKey(const ValueKey('batch-rename-apply-template')));
    await tester.pumpAndSettle();

    // `{原名称}` always reads the label the dialog opened with (the file's
    // original name), not the text a previous template left in the field.
    // Reading the edited text would stack the previous template on every
    // additional apply of the same button.
    expect(
      field(tester, first).controller!.text,
      'Alpha-${timeFor(1783917051)}-001',
    );
    expect(
      field(tester, second).controller!.text,
      'Beta-${timeFor(1783917052)}-002',
    );
    expect(
      field(tester, third).controller!.text,
      'Gamma-${timeFor(1783917053)}-003',
    );
  });

  testWidgets('applying {原名称} twice keeps one copy of the original label', (
    tester,
  ) async {
    final first = export('1783917051_Alpha.wav');
    final second = export('1783917052_Beta.opus');
    final controller = _ScriptedRenameController([
      BatchRenameOutcome(
        renamed: 2,
        unchanged: 0,
        failed: const [],
        newPaths: [
          p.join(directory.path, '1783917051_Alpha 会议.wav'),
          p.join(directory.path, '1783917052_Beta 会议.opus'),
        ],
      ),
    ])..exportedPaths = [first, second];
    addTearDown(controller.dispose);
    await openDialog(tester, controller, [first, second]);

    final template = find.byKey(const ValueKey('batch-rename-template'));
    final apply = find.byKey(const ValueKey('batch-rename-apply-template'));
    await tester.enterText(template, '{原名称} 会议');
    await tester.tap(apply);
    await tester.pumpAndSettle();
    expect(field(tester, first).controller!.text, 'Alpha 会议');
    expect(field(tester, second).controller!.text, 'Beta 会议');

    // A second tap must not prepend the original name to the result it
    // produced a moment ago.
    await tester.tap(apply);
    await tester.pumpAndSettle();
    expect(field(tester, first).controller!.text, 'Alpha 会议');
    expect(field(tester, second).controller!.text, 'Beta 会议');

    // A manual edit is not the original name either; the token still reads
    // the name the dialog opened with.
    await tester.enterText(
      find.byKey(ValueKey('batch-rename-field-$first')),
      '手改的名字',
    );
    await tester.tap(apply);
    await tester.pumpAndSettle();
    expect(field(tester, first).controller!.text, 'Alpha 会议');

    await tester.tap(submitFinder());
    await tester.pumpAndSettle();
    expect(controller.calls, hasLength(1));
    expect(controller.calls.single.map((item) => item.label), [
      'Alpha 会议',
      'Beta 会议',
    ]);
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
  });

  testWidgets(
    'empty, invalid, too long, duplicate and disk conflicts block submit',
    (tester) async {
      final otherDir = Directory(p.join(directory.path, 'other'))..createSync();
      final first = export('1783917051_Alpha.wav');
      final second = (File(
        p.join(otherDir.path, '1783917051_Beta.wav'),
      )..writeAsBytesSync(const [0, 0])).path;
      final third = export('1783917052_Beta.wav');
      export('1783917052_Taken.wav');
      final controller = RecorderController(loadPersistedState: false)
        ..exportedPaths = [first, second, third];
      addTearDown(controller.dispose);
      await openDialog(tester, controller, [first, second, third]);

      // Two paths in different folders collide on the same target basename.
      await tester.enterText(
        find.byKey(ValueKey('batch-rename-field-$first')),
        'Same',
      );
      await tester.enterText(
        find.byKey(ValueKey('batch-rename-field-$second')),
        'Same',
      );
      await tester.pumpAndSettle();
      expect(find.text('与第 2 项重名'), findsOneWidget);
      expect(find.text('与第 1 项重名'), findsOneWidget);
      expect(submitButton(tester).onPressed, isNull);

      await tester.enterText(
        find.byKey(ValueKey('batch-rename-field-$first')),
        'Alpha 2',
      );
      await tester.enterText(
        find.byKey(ValueKey('batch-rename-field-$second')),
        'Beta 2',
      );
      await tester.enterText(
        find.byKey(ValueKey('batch-rename-field-$third')),
        'Taken',
      );
      await tester.pumpAndSettle();
      expect(find.text('同名文件已存在'), findsOneWidget);
      expect(submitButton(tester).onPressed, isNull);

      await tester.enterText(
        find.byKey(ValueKey('batch-rename-field-$first')),
        '',
      );
      await tester.pumpAndSettle();
      expect(find.text('请输入文件名'), findsOneWidget);
      expect(submitButton(tester).onPressed, isNull);

      await tester.enterText(
        find.byKey(ValueKey('batch-rename-field-$first')),
        'bad/name',
      );
      await tester.pumpAndSettle();
      expect(find.text('文件名不能包含 \\ / : * ? " < > |'), findsOneWidget);
      expect(submitButton(tester).onPressed, isNull);

      await tester.enterText(
        find.byKey(ValueKey('batch-rename-field-$first')),
        'a' * 101,
      );
      await tester.pumpAndSettle();
      expect(find.text('文件名不能超过 100 个字符'), findsOneWidget);
      expect(submitButton(tester).onPressed, isNull);
    },
  );

  testWidgets('a case-only target is allowed when it is the same inode', (
    tester,
  ) async {
    final path = export('1783917053_Meeting.wav');
    final controller = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path];
    addTearDown(controller.dispose);
    await openDialog(tester, controller, [path]);

    await tester.enterText(
      find.byKey(ValueKey('batch-rename-field-$path')),
      'meeting',
    );
    await tester.pumpAndSettle();

    expect(find.text('同名文件已存在'), findsNothing);
    expect(submitButton(tester).onPressed, isNotNull);
  });

  testWidgets(
    'duplicate references keep the original row numbers after a partial failure',
    (tester) async {
      final otherDir = Directory(p.join(directory.path, 'other'))..createSync();
      final first = export('1783917051_Alpha.wav');
      final second = (File(
        p.join(otherDir.path, '1783917052_Beta.wav'),
      )..writeAsBytesSync(const [0, 0])).path;
      // Two paths in different directories share one recording id, so the
      // same label produces the same target basename: a duplicate.
      final third = export('1783917052_Gamma.wav');
      final controller = _ScriptedRenameController([
        BatchRenameOutcome(
          renamed: 1,
          unchanged: 0,
          failed: [
            BatchRenameFailure(
              path: second,
              label: 'Beta Two',
              reason: '录音正在使用',
            ),
            BatchRenameFailure(
              path: third,
              label: 'Gamma Two',
              reason: '录音正在使用',
            ),
          ],
          newPaths: [p.join(directory.path, '1783917051_Alpha Two.wav')],
        ),
      ]);
      addTearDown(controller.dispose);
      await openDialog(tester, controller, [first, second, third]);

      await tester.enterText(
        find.byKey(ValueKey('batch-rename-field-$first')),
        'Alpha Two',
      );
      await tester.enterText(
        find.byKey(ValueKey('batch-rename-field-$second')),
        'Beta Two',
      );
      await tester.enterText(
        find.byKey(ValueKey('batch-rename-field-$third')),
        'Gamma Two',
      );
      await tester.pumpAndSettle();
      await tester.tap(submitFinder());
      await tester.pumpAndSettle();

      // The first row is done; only rows two and three stay submittable.
      expect(find.textContaining('录音正在使用'), findsNWidgets(2));
      expect(field(tester, first).readOnly, isTrue);
      expect(field(tester, second).readOnly, isFalse);
      expect(field(tester, third).readOnly, isFalse);

      // Two different directories, one target name: a duplicate. The numbers
      // must name the rows as the dialog first numbered them, not their
      // position inside the retry subset.
      await tester.enterText(
        find.byKey(ValueKey('batch-rename-field-$second')),
        'Same',
      );
      await tester.enterText(
        find.byKey(ValueKey('batch-rename-field-$third')),
        'Same',
      );
      await tester.pumpAndSettle();

      expect(find.text('与第 3 项重名'), findsOneWidget);
      expect(find.text('与第 2 项重名'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const ValueKey('batch-rename-retry')),
            )
            .onPressed,
        isNull,
      );

      // The row labels keep the same original positions after the partial
      // failure, so a screen reader still hears 「第 3 项」 for the last row.
      for (final label in const [
        '第 1 项，后缀 .wav',
        '第 2 项，后缀 .wav',
        '第 3 项，后缀 .wav',
      ]) {
        expect(
          find.byWidgetPredicate(
            (w) => w is Semantics && w.properties.label == label,
          ),
          findsOneWidget,
          reason: label,
        );
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a successful batch closes with the exact path/label list', (
    tester,
  ) async {
    final first = export('1783917051_Alpha.wav');
    final second = export('1783917052_Beta.wav');
    final controller = _ScriptedRenameController([
      BatchRenameOutcome(
        renamed: 2,
        unchanged: 0,
        failed: const [],
        newPaths: [
          p.join(directory.path, '1783917051_Alpha Two.wav'),
          p.join(directory.path, '1783917052_Beta Two.wav'),
        ],
      ),
    ])..exportedPaths = [first, second];
    addTearDown(controller.dispose);
    BatchRenameOutcome? result;
    await openDialog(tester, controller, [
      first,
      second,
    ], onResult: (value) => result = value);

    await tester.enterText(
      find.byKey(ValueKey('batch-rename-field-$first')),
      'Alpha Two',
    );
    await tester.enterText(
      find.byKey(ValueKey('batch-rename-field-$second')),
      '  Beta Two  ',
    );
    await tester.pumpAndSettle();
    await tester.tap(submitFinder());
    await tester.pumpAndSettle();

    expect(controller.calls, hasLength(1));
    expect(controller.calls.single.map((item) => item.path), [first, second]);
    expect(controller.calls.single.map((item) => item.label), [
      'Alpha Two',
      'Beta Two',
    ]);
    expect(controller.progress, [(1, 2), (2, 2)]);
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
    expect(result?.renamed, 2);
    expect(result?.failed, isEmpty);
  });

  testWidgets('partial failure shows results and retries only failed rows', (
    tester,
  ) async {
    final first = export('1783917051_Alpha.wav');
    final second = export('1783917052_Beta.wav');
    final firstNew = p.join(directory.path, '1783917051_Alpha Two.wav');
    final secondNew = p.join(directory.path, '1783917052_Beta Two.wav');
    final controller = _ScriptedRenameController([
      BatchRenameOutcome(
        renamed: 1,
        unchanged: 0,
        failed: [
          BatchRenameFailure(path: second, label: 'Beta Two', reason: '录音正在使用'),
        ],
        newPaths: [firstNew],
      ),
      BatchRenameOutcome(
        renamed: 1,
        unchanged: 0,
        failed: const [],
        newPaths: [secondNew],
      ),
    ]);
    addTearDown(controller.dispose);
    await openDialog(tester, controller, [first, second]);

    await tester.enterText(
      find.byKey(ValueKey('batch-rename-field-$first')),
      'Alpha Two',
    );
    await tester.enterText(
      find.byKey(ValueKey('batch-rename-field-$second')),
      'Beta Two',
    );
    await tester.pumpAndSettle();
    await tester.tap(submitFinder());
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsOneWidget);
    expect(find.byKey(const ValueKey('batch-rename-result')), findsOneWidget);
    expect(find.textContaining('录音正在使用'), findsOneWidget);
    expect(
      find.textContaining('已重命名为 1783917051_Alpha Two.wav'),
      findsOneWidget,
    );
    expect(field(tester, first).readOnly, isTrue);
    expect(field(tester, second).readOnly, isFalse);
    expect(submitFinder(), findsNothing);
    expect(find.byKey(const ValueKey('batch-rename-retry')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('batch-rename-retry')));
    await tester.pumpAndSettle();

    expect(controller.calls, hasLength(2));
    expect(controller.calls[1].map((item) => item.path), [second]);
    expect(controller.calls[1].map((item) => item.label), ['Beta Two']);
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
  });

  testWidgets('all unchanged closes and reports no rename', (tester) async {
    final path = export('1783917051_Alpha.wav');
    final controller = _ScriptedRenameController([
      const BatchRenameOutcome(
        renamed: 0,
        unchanged: 1,
        failed: [],
        newPaths: [],
      ),
    ])..exportedPaths = [path];
    addTearDown(controller.dispose);
    BatchRenameOutcome? result;
    await openDialog(tester, controller, [
      path,
    ], onResult: (value) => result = value);

    await tester.tap(submitFinder());
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
    expect(result?.renamed, 0);
    expect(result?.unchanged, 1);
    expect(result?.failed, isEmpty);
  });

  testWidgets(
    'Escape cancels; Return submits from the template, a label field and the primary action',
    (tester) async {
      final path = export('1783917051_Alpha.wav');
      final controller = _ScriptedRenameController([
        const BatchRenameOutcome(
          renamed: 0,
          unchanged: 1,
          failed: [],
          newPaths: [],
        ),
        const BatchRenameOutcome(
          renamed: 0,
          unchanged: 1,
          failed: [],
          newPaths: [],
        ),
        const BatchRenameOutcome(
          renamed: 0,
          unchanged: 1,
          failed: [],
          newPaths: [],
        ),
      ])..exportedPaths = [path];
      addTearDown(controller.dispose);
      BatchRenameOutcome? result;
      await openDialog(tester, controller, [
        path,
      ], onResult: (value) => result = value);

      // Escape always cancels without renaming.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
      expect(result, isNull);
      expect(controller.calls, isEmpty);

      // The template field owns the initial focus; the dialog shortcut turns
      // Return into a submit.
      await tester.tap(find.byKey(const ValueKey('open-batch-rename')));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
      expect(controller.calls, hasLength(1));
      expect(result?.unchanged, 1);

      // §8.4: Return inside a single-line label field submits the edited label.
      result = null;
      await tester.tap(find.byKey(const ValueKey('open-batch-rename')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(ValueKey('batch-rename-field-$path')),
        'Alpha Two',
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
      expect(controller.calls, hasLength(2));
      expect(controller.calls.last.single.label, 'Alpha Two');
      expect(result?.unchanged, 1);

      // The template field behaves the same way.
      result = null;
      await tester.tap(find.byKey(const ValueKey('open-batch-rename')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('batch-rename-template')),
        '{日期} 会议',
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
      expect(controller.calls, hasLength(3));
      expect(result?.unchanged, 1);
    },
  );

  testWidgets('Return does not submit while the batch is invalid', (
    tester,
  ) async {
    final path = export('1783917051_Alpha.wav');
    final controller = _ScriptedRenameController([])..exportedPaths = [path];
    addTearDown(controller.dispose);
    await openDialog(tester, controller, [path]);

    await tester.enterText(
      find.byKey(ValueKey('batch-rename-field-$path')),
      '',
    );
    await tester.pump();
    expect(find.text('请输入文件名'), findsOneWidget);
    expect(submitButton(tester).onPressed, isNull);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsOneWidget);
    expect(controller.calls, isEmpty);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
  });

  testWidgets('Return with an active IME composition stays with the IME', (
    tester,
  ) async {
    final path = export('1783917051_Alpha.wav');
    final controller = _ScriptedRenameController([
      const BatchRenameOutcome(
        renamed: 1,
        unchanged: 0,
        failed: [],
        newPaths: [],
      ),
    ])..exportedPaths = [path];
    addTearDown(controller.dispose);
    await openDialog(tester, controller, [path]);

    await tester.tap(find.byKey(ValueKey('batch-rename-field-$path')));
    await tester.pump();
    field(tester, path).controller!.value = const TextEditingValue(
      text: 'Alpha 会议',
      selection: TextSelection.collapsed(offset: 8),
      composing: TextRange(start: 6, end: 8),
    );
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsOneWidget);
    expect(controller.calls, isEmpty);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
  });

  testWidgets('440 wide at 2.0x text scale has no overflow', (tester) async {
    final first = export('1783917051_Alpha.wav');
    final second = export('1783917052_Beta.opus.bin');
    final third = export('1783917053_Gamma.opus');
    final controller = RecorderController(loadPersistedState: false)
      ..exportedPaths = [first, second, third];
    addTearDown(controller.dispose);
    await openDialog(
      tester,
      controller,
      [first, second, third],
      size: const Size(900, 900),
      scale: 2,
    );

    expect(tester.takeException(), isNull);
    expect(
      tester.getSize(find.byKey(const ValueKey('batch-rename-dialog'))).width,
      440,
    );
    expect(find.text('重命名 3 个录音'), findsOneWidget);
    expect(submitFinder(), findsOneWidget);
    // 2× text may grow the buttons, but they must never fall below the
    // 32 pt control target or clip.
    expect(
      tester.getSize(submitFinder()).height,
      greaterThanOrEqualTo(AppLayout.controlMd),
    );
    expect(
      tester.getSize(find.byKey(const ValueKey('batch-rename-cancel'))).height,
      greaterThanOrEqualTo(AppLayout.controlMd),
    );
    // The five compact chips and the reset action stay present, tooltipped
    // and unclipped at 2x; chips grow with their text instead of clipping it.
    for (final token in templateTokens) {
      final chip = tokenChipFinder(token);
      expect(chip, findsOneWidget, reason: token);
      expect(find.byTooltip('在光标处插入 $token'), findsOneWidget);
      final chipRect = tester.getRect(chip);
      expect(chipRect.height, greaterThanOrEqualTo(24), reason: token);
      final chipText = find.descendant(of: chip, matching: find.text(token));
      expect(chipText, findsOneWidget, reason: token);
      final textRect = tester.getRect(chipText);
      expect(
        textRect.left,
        greaterThanOrEqualTo(chipRect.left - 0.5),
        reason: '$token text left clipped',
      );
      expect(
        textRect.right,
        lessThanOrEqualTo(chipRect.right + 0.5),
        reason: '$token text right clipped',
      );
      expect(
        textRect.top,
        greaterThanOrEqualTo(chipRect.top - 0.5),
        reason: '$token text top clipped',
      );
      expect(
        textRect.bottom,
        lessThanOrEqualTo(chipRect.bottom + 0.5),
        reason: '$token text bottom clipped',
      );
    }
    expect(resetFinder(), findsOneWidget);
    expect(find.byTooltip('恢复初始模板'), findsOneWidget);
    await tester.drag(
      find.byType(SingleChildScrollView).last,
      const Offset(0, -300),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(tokenChipFinder('{日期}'), findsOneWidget);
    expect(resetFinder(), findsOneWidget);
  });

  testWidgets('template and per-item fields wire accessible names', (
    tester,
  ) async {
    final wav = export('1783917051_Alpha.wav');
    final opus = export('1783917052_Beta.opus');
    final controller = RecorderController(loadPersistedState: false)
      ..exportedPaths = [wav, opus];
    addTearDown(controller.dispose);
    await openDialog(tester, controller, [wav, opus]);

    final semantics = tester.ensureSemantics();
    await tester.pump();

    /// The runtime accessible name of the wrapper that owns [label]. The
    /// wrapper merges the child field's own node, so the name is the first
    /// line of the merged label; the visible label Text is excluded, so
    /// exactly one wrapper exists per field.
    String accessibleNameOf(String label) {
      final wrapper = find.byWidgetPredicate(
        (widget) => widget is Semantics && widget.properties.label == label,
      );
      expect(wrapper, findsOneWidget);
      return tester.getSemantics(wrapper).label.split('\n').first;
    }

    // The wrapper owns the name; the visible「模板」Text is excluded so the
    // name cannot be announced twice.
    expect(accessibleNameOf('模板'), '模板');
    expect(
      find.ancestor(
        of: find.text('模板'),
        matching: find.byType(ExcludeSemantics),
      ),
      findsOneWidget,
    );

    // Each row field names itself with its position and suffix; the bare
    // suffix Text on the right is excluded.
    expect(accessibleNameOf('第 1 项，后缀 .wav'), '第 1 项，后缀 .wav');
    expect(accessibleNameOf('第 2 项，后缀 .opus'), '第 2 项，后缀 .opus');
    expect(
      find.ancestor(
        of: find.text('.wav'),
        matching: find.byType(ExcludeSemantics),
      ),
      findsOneWidget,
    );
    expect(
      find.ancestor(
        of: find.text('.opus'),
        matching: find.byType(ExcludeSemantics),
      ),
      findsOneWidget,
    );
    semantics.dispose();
    expect(tester.takeException(), isNull);
  });

  testWidgets('a partial result appears above the per-item fields', (
    tester,
  ) async {
    final first = export('1783917051_Alpha.wav');
    final second = export('1783917052_Beta.wav');
    final controller = _ScriptedRenameController([
      BatchRenameOutcome(
        renamed: 1,
        unchanged: 0,
        failed: [
          BatchRenameFailure(path: second, label: 'Beta Two', reason: '录音正在使用'),
        ],
        newPaths: [p.join(directory.path, '1783917051_Alpha Two.wav')],
      ),
    ]);
    addTearDown(controller.dispose);
    await openDialog(tester, controller, [first, second]);

    await tester.enterText(
      find.byKey(ValueKey('batch-rename-field-$first')),
      'Alpha Two',
    );
    await tester.enterText(
      find.byKey(ValueKey('batch-rename-field-$second')),
      'Beta Two',
    );
    await tester.pumpAndSettle();
    await tester.tap(submitFinder());
    await tester.pumpAndSettle();

    final result = find.byKey(const ValueKey('batch-rename-result'));
    final preview = find.text('逐项预览');
    final firstField = find.byKey(ValueKey('batch-rename-field-$first'));
    expect(result, findsOneWidget);
    // A partial failure must be read without scrolling past N read-only rows.
    expect(
      tester.getTopLeft(result).dy,
      lessThan(tester.getTopLeft(preview).dy),
    );
    expect(
      tester.getTopLeft(preview).dy,
      lessThan(tester.getTopLeft(firstField).dy),
    );
    // The fields themselves stay rendered (finished rows read-only).
    expect(field(tester, first).readOnly, isTrue);
    expect(field(tester, second).readOnly, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('template token chips replace the hint row with tooltips', (
    tester,
  ) async {
    final first = export('1783917051_Alpha.wav');
    final controller = RecorderController(loadPersistedState: false)
      ..exportedPaths = [first];
    addTearDown(controller.dispose);
    await openDialog(tester, controller, [first]);

    expect(find.text('{原名称}  {序号}  {序号:02}  {日期}  {时间}'), findsNothing);
    for (final token in templateTokens) {
      final chip = tokenChipFinder(token);
      expect(chip, findsOneWidget, reason: token);
      expect(tester.widget(chip), isA<TextButton>(), reason: token);
      expect(
        find.descendant(of: chip, matching: find.text(token)),
        findsOneWidget,
        reason: token,
      );
      expect(find.byTooltip('在光标处插入 $token'), findsOneWidget);
      // Compact token chips have a 24 pt minimum height at 1x.
      expect(
        tester.getSize(chip).height,
        greaterThanOrEqualTo(24),
        reason: token,
      );
    }
    expect(resetFinder(), findsOneWidget);
    expect(tester.widget(resetFinder()), isA<TextButton>());
    expect(
      find.descendant(of: resetFinder(), matching: find.text('重置')),
      findsOneWidget,
    );
    expect(find.byTooltip('恢复初始模板'), findsOneWidget);
    expect(templateField(tester).decoration!.hintText, '{日期} 会议 {序号:02}');
    expect(find.text('{日期} 会议 {序号:02}'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('template token chips insert at the cursor and selection', (
    tester,
  ) async {
    final first = export('1783917051_Alpha.wav');
    final controller = _ScriptedRenameController([])..exportedPaths = [first];
    addTearDown(controller.dispose);
    await openDialog(tester, controller, [first]);

    final template = templateController(tester);
    // Empty template: append at the end and return focus to the field.
    await tester.tap(tokenChipFinder('{日期}'));
    await tester.pump();
    expect(template.text, '{日期}');
    expect(template.selection, const TextSelection.collapsed(offset: 4));
    expect(template.value.composing, TextRange.empty);
    expect(templateFocusNode(tester).hasFocus, isTrue);
    expect(FocusManager.instance.primaryFocus, same(templateFocusNode(tester)));

    // A collapsed caret in the middle inserts there.
    template.value = const TextEditingValue(
      text: 'AB',
      selection: TextSelection.collapsed(offset: 1),
    );
    await tester.pump();
    await tester.tap(tokenChipFinder('{序号:02}'));
    await tester.pump();
    expect(template.text, 'A{序号:02}B');
    expect(template.selection, const TextSelection.collapsed(offset: 8));
    expect(template.value.composing, TextRange.empty);
    expect(templateFocusNode(tester).hasFocus, isTrue);

    // A selected range is replaced in place and a composition is cleared.
    template.value = const TextEditingValue(
      text: 'A{旧}B',
      selection: TextSelection(baseOffset: 1, extentOffset: 4),
      composing: TextRange(start: 2, end: 3),
    );
    await tester.pump();
    await tester.tap(tokenChipFinder('{原名称}'));
    await tester.pump();
    expect(template.text, 'A{原名称}B');
    expect(template.selection, const TextSelection.collapsed(offset: 6));
    expect(template.value.composing, TextRange.empty);
    expect(templateFocusNode(tester).hasFocus, isTrue);

    // A backwards selection replaces the same range in document order.
    template.value = const TextEditingValue(
      text: 'AB',
      selection: TextSelection(baseOffset: 2, extentOffset: 1),
    );
    await tester.pump();
    await tester.tap(tokenChipFinder('{序号}'));
    await tester.pump();
    expect(template.text, 'A{序号}');
    expect(template.selection, const TextSelection.collapsed(offset: 5));
    expect(template.value.composing, TextRange.empty);

    // With no valid caret the token appends at the end.
    template.value = const TextEditingValue(text: '前缀');
    await tester.pump();
    await tester.tap(tokenChipFinder('{时间}'));
    await tester.pump();
    expect(template.text, '前缀{时间}');
    expect(template.selection, const TextSelection.collapsed(offset: 6));
    expect(template.value.composing, TextRange.empty);
    expect(controller.calls, isEmpty);
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('chips compose templates that apply and stay idempotent', (
    tester,
  ) async {
    final first = export('1783917051_Alpha.wav');
    final second = export('1783917052_Beta.opus');
    final controller = _ScriptedRenameController([])
      ..exportedPaths = [first, second];
    addTearDown(controller.dispose);
    await openDialog(tester, controller, [first, second]);

    final template = templateController(tester);
    Future<void> appendViaChip(String token) async {
      final current = template.text;
      template.value = TextEditingValue(
        text: '$current-',
        selection: TextSelection.collapsed(offset: current.length + 1),
      );
      await tester.pump();
      await tester.tap(tokenChipFinder(token));
      await tester.pump();
    }

    await tester.tap(tokenChipFinder('{原名称}'));
    await tester.pump();
    await appendViaChip('{序号:02}');
    await appendViaChip('{日期}');
    await appendViaChip('{时间}');
    expect(template.text, '{原名称}-{序号:02}-{日期}-{时间}');
    expect(template.selection.isCollapsed, isTrue);
    expect(template.selection.baseOffset, template.text.length);

    await tester.tap(applyTemplateFinder());
    await tester.pumpAndSettle();

    final firstLabel = 'Alpha-01-${dateFor(1783917051)}-${timeFor(1783917051)}';
    final secondLabel = 'Beta-02-${dateFor(1783917052)}-${timeFor(1783917052)}';
    expect(field(tester, first).controller!.text, firstLabel);
    expect(field(tester, second).controller!.text, secondLabel);
    expect(find.text('→ 1783917051_$firstLabel.wav'), findsOneWidget);
    expect(find.text('→ 1783917052_$secondLabel.opus'), findsOneWidget);

    // Re-applying reads the original labels, so the result does not stack.
    await tester.tap(applyTemplateFinder());
    await tester.pumpAndSettle();
    expect(field(tester, first).controller!.text, firstLabel);
    expect(field(tester, second).controller!.text, secondLabel);

    // The un-padded sequence token keeps its historical formatting.
    await tester.tap(resetFinder());
    await tester.pump();
    await tester.tap(tokenChipFinder('{序号}'));
    await tester.pump();
    await tester.tap(applyTemplateFinder());
    await tester.pumpAndSettle();
    expect(field(tester, first).controller!.text, '1');
    expect(field(tester, second).controller!.text, '2');

    // Applying only fills the inputs: nothing was renamed or written.
    expect(controller.calls, isEmpty);
    expect(File(first).existsSync(), isTrue);
    expect(File(second).existsSync(), isTrue);
    expect(
      File(p.join(directory.path, '1783917051_$firstLabel.wav')).existsSync(),
      isFalse,
    );
    expect(
      File(p.join(directory.path, '1783917052_$secondLabel.opus')).existsSync(),
      isFalse,
    );
    expect(
      directory.listSync().map((entity) => p.basename(entity.path)).toSet(),
      {'1783917051_Alpha.wav', '1783917052_Beta.opus'},
    );
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'reset restores the initial empty template without touching fields or disk',
    (tester) async {
      final first = export('1783917051_Alpha.wav');
      final second = export('1783917052_Beta.opus');
      BatchRenameOutcome? result;
      final controller = _ScriptedRenameController([])
        ..exportedPaths = [first, second];
      addTearDown(controller.dispose);
      await openDialog(tester, controller, [
        first,
        second,
      ], onResult: (value) => result = value);

      await tester.enterText(templateFinder(), '{原名称} 会议');
      await tester.pump();
      await tester.tap(applyTemplateFinder());
      await tester.pumpAndSettle();
      expect(field(tester, first).controller!.text, 'Alpha 会议');
      expect(field(tester, second).controller!.text, 'Beta 会议');

      // A draft template in progress is discarded by reset.
      await tester.enterText(templateFinder(), '草稿');
      await tester.pump();
      await tester.tap(resetFinder());
      await tester.pump();

      final template = templateController(tester);
      expect(template.text, isEmpty);
      expect(template.selection, const TextSelection.collapsed(offset: 0));
      expect(templateFocusNode(tester).hasFocus, isTrue);
      expect(templateField(tester).decoration!.hintText, '{日期} 会议 {序号:02}');
      expect(find.text('{日期} 会议 {序号:02}'), findsOneWidget);

      // Per-item results and the disk stay untouched.
      expect(field(tester, first).controller!.text, 'Alpha 会议');
      expect(field(tester, second).controller!.text, 'Beta 会议');
      expect(File(first).existsSync(), isTrue);
      expect(File(second).existsSync(), isTrue);
      expect(
        File(p.join(directory.path, '1783917051_Alpha 会议.wav')).existsSync(),
        isFalse,
      );
      expect(controller.calls, isEmpty);
      expect(find.byKey(const ValueKey('batch-rename-dialog')), findsOneWidget);

      // Reopening starts again with an empty template.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
      expect(result, isNull);
      await tester.tap(find.byKey(const ValueKey('open-batch-rename')));
      await tester.pumpAndSettle();
      final reopened = templateController(tester);
      expect(reopened.text, isEmpty);
      expect(reopened.selection, const TextSelection.collapsed(offset: 0));
      expect(templateFocusNode(tester).hasFocus, isTrue);
      expect(find.text('{日期} 会议 {序号:02}'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'token chips, reset and apply are keyboard reachable without submitting',
    (tester) async {
      final first = export('1783917051_Alpha.wav');
      final second = export('1783917052_Beta.wav');
      BatchRenameOutcome? result;
      final controller = _ScriptedRenameController([])
        ..exportedPaths = [first, second];
      addTearDown(controller.dispose);
      await openDialog(tester, controller, [
        first,
        second,
      ], onResult: (value) => result = value);

      final template = templateController(tester);
      const activationKeys = <LogicalKeyboardKey>[
        LogicalKeyboardKey.enter,
        LogicalKeyboardKey.space,
        LogicalKeyboardKey.numpadEnter,
        LogicalKeyboardKey.enter,
        LogicalKeyboardKey.space,
      ];
      for (var index = 0; index < templateTokens.length; index++) {
        final token = templateTokens[index];
        await tabUntil(
          tester,
          tokenChipFinder(token),
          description: 'token chip $token',
        );
        await tester.sendKeyEvent(activationKeys[index]);
        await tester.pump();
        expect(template.text, templateTokens.take(index + 1).join());
        expect(templateFocusNode(tester).hasFocus, isTrue);
        expect(
          FocusManager.instance.primaryFocus,
          same(templateFocusNode(tester)),
        );
        expect(
          find.byKey(const ValueKey('batch-rename-dialog')),
          findsOneWidget,
        );
        expect(controller.calls, isEmpty);
      }

      // Reset via Enter clears the template and keeps the dialog open.
      await tabUntil(tester, resetFinder(), description: 'reset button');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(template.text, isEmpty);
      expect(template.selection, const TextSelection.collapsed(offset: 0));
      expect(templateFocusNode(tester).hasFocus, isTrue);
      expect(find.byKey(const ValueKey('batch-rename-dialog')), findsOneWidget);
      expect(controller.calls, isEmpty);

      // Reset also activates with Space.
      await tester.enterText(templateFinder(), '临时模板');
      await tester.pump();
      await tabUntil(tester, resetFinder(), description: 'reset button');
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(template.text, isEmpty);
      expect(templateFocusNode(tester).hasFocus, isTrue);
      expect(find.byKey(const ValueKey('batch-rename-dialog')), findsOneWidget);

      // Apply via Enter fills the rows and never submits.
      await tester.enterText(templateFinder(), '{序号}');
      await tester.pump();
      await tabUntil(
        tester,
        applyTemplateFinder(),
        description: 'apply template button',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(field(tester, first).controller!.text, '1');
      expect(field(tester, second).controller!.text, '2');
      expect(find.byKey(const ValueKey('batch-rename-dialog')), findsOneWidget);
      expect(controller.calls, isEmpty);

      // Escape from a focused chip still cancels.
      await tabUntil(
        tester,
        tokenChipFinder('{原名称}'),
        description: 'token chip {原名称}',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
      expect(result, isNull);
      expect(controller.calls, isEmpty);
    },
  );

  testWidgets('cancel and close buttons handle Enter without submitting', (
    tester,
  ) async {
    final first = export('1783917051_Alpha.wav');
    BatchRenameOutcome? result;
    final controller = _ScriptedRenameController([])..exportedPaths = [first];
    addTearDown(controller.dispose);
    await openDialog(tester, controller, [
      first,
    ], onResult: (value) => result = value);

    await tabUntil(
      tester,
      find.byKey(const ValueKey('batch-rename-cancel')),
      description: 'cancel button',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
    expect(result, isNull);
    expect(controller.calls, isEmpty);

    // Reopen and activate the header close button with Enter.
    result = null;
    await tester.tap(find.byKey(const ValueKey('open-batch-rename')));
    await tester.pumpAndSettle();
    await tabUntil(tester, find.byTooltip('关闭'), description: 'close button');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
    expect(result, isNull);
    expect(controller.calls, isEmpty);
  });

  testWidgets('template controls disable while a rename is in flight', (
    tester,
  ) async {
    final first = export('1783917051_Alpha.wav');
    final controller = _PendingRenameController()..exportedPaths = [first];
    addTearDown(controller.dispose);
    await openDialog(tester, controller, [first]);

    await tester.tap(submitFinder());
    await tester.pump();
    expect(find.text('正在重命名 0/1…'), findsOneWidget);

    for (final token in templateTokens) {
      expect(
        tester.widget<TextButton>(tokenChipFinder(token)).onPressed,
        isNull,
        reason: token,
      );
    }
    expect(tester.widget<TextButton>(resetFinder()).onPressed, isNull);
    expect(tester.widget<TextButton>(applyTemplateFinder()).onPressed, isNull);

    controller.complete(
      const BatchRenameOutcome(
        renamed: 0,
        unchanged: 1,
        failed: [],
        newPaths: [],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
  });

  testWidgets('template and per-item fields use 12/8 content padding', (
    tester,
  ) async {
    // Same 12 / 8 values as the shared field padding layout tokens.
    const expected = EdgeInsets.symmetric(
      horizontal: AppSpacing.md,
      vertical: AppSpacing.sm,
    );
    for (final scale in const [1.0, 2.0]) {
      final path = export('1783917051_Alpha.wav');
      final controller = RecorderController(loadPersistedState: false)
        ..exportedPaths = [path];
      addTearDown(controller.dispose);
      await openDialog(tester, controller, [path], scale: scale);

      expect(
        templateField(tester).decoration!.contentPadding,
        expected,
        reason: 'template field at ${scale}x',
      );
      expect(
        field(tester, path).decoration!.contentPadding,
        expected,
        reason: 'row field at ${scale}x',
      );
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets(
    'suffix text stays vertically centered with field text at 1x and 2x',
    (tester) async {
      for (final scale in const [1.0, 2.0]) {
        final wav = export('1783917051_Alpha.wav');
        final opus = export('1783917052_Beta.opus');
        final controller = RecorderController(loadPersistedState: false)
          ..exportedPaths = [wav, opus];
        addTearDown(controller.dispose);
        await openDialog(tester, controller, [wav, opus], scale: scale);

        for (final entry in {wav: '.wav', opus: '.opus'}.entries) {
          final editable = find.descendant(
            of: find.byKey(ValueKey('batch-rename-field-${entry.key}')),
            matching: find.byType(EditableText),
          );
          expect(
            editable,
            findsOneWidget,
            reason: '${entry.value} at ${scale}x',
          );
          final suffix = find.text(entry.value);
          expect(suffix, findsOneWidget);
          final suffixCenter = tester.getCenter(suffix).dy;
          final editableCenter = tester.getCenter(editable).dy;
          expect(
            (suffixCenter - editableCenter).abs(),
            lessThanOrEqualTo(0.5),
            reason:
                '${entry.value} suffix should center on the field text at '
                '${scale}x (suffix=$suffixCenter, text=$editableCenter)',
          );
        }
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets('preview and error captions sit 4 pt below the field', (
    tester,
  ) async {
    for (final scale in const [1.0, 2.0]) {
      final path = export('1783917051_Alpha.wav');
      final controller = RecorderController(loadPersistedState: false)
        ..exportedPaths = [path];
      addTearDown(controller.dispose);
      await openDialog(tester, controller, [path], scale: scale);

      final fieldFinder = find.byKey(ValueKey('batch-rename-field-$path'));
      final previewFinder = find.text('→ 1783917051_Alpha.wav');
      expect(previewFinder, findsOneWidget);
      final previewText = tester.widget<Text>(previewFinder);
      expect(previewText.maxLines, 1);
      expect(previewText.overflow, TextOverflow.ellipsis);
      final fieldRect = tester.getRect(fieldFinder);
      final previewRect = tester.getRect(previewFinder);
      expect(
        previewRect.top - fieldRect.bottom,
        closeTo(AppSpacing.xs, 0.01),
        reason: 'preview gap at ${scale}x',
      );
      expect(
        previewRect.left - fieldRect.left,
        closeTo(AppSpacing.xxs, 0.01),
        reason: 'preview indent at ${scale}x',
      );

      await tester.enterText(fieldFinder, 'bad/name');
      await tester.pump();
      final errorFinder = find.text('文件名不能包含 \\ / : * ? " < > |');
      expect(errorFinder, findsOneWidget);
      expect(previewFinder, findsNothing);
      final errorRect = tester.getRect(errorFinder);
      final errorFieldRect = tester.getRect(fieldFinder);
      expect(
        errorRect.top - errorFieldRect.bottom,
        closeTo(AppSpacing.xs, 0.01),
        reason: 'error gap at ${scale}x',
      );
      expect(
        errorRect.left - errorFieldRect.left,
        closeTo(AppSpacing.xxs, 0.01),
        reason: 'error indent at ${scale}x',
      );
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('only the template field autofocuses and focus does not jump', (
    tester,
  ) async {
    final path = export('1783917051_Alpha.wav');
    final controller = _ScriptedRenameController([
      const BatchRenameOutcome(
        renamed: 0,
        unchanged: 1,
        failed: [],
        newPaths: [],
      ),
    ])..exportedPaths = [path];
    addTearDown(controller.dispose);
    BatchRenameOutcome? result;
    await openDialog(tester, controller, [
      path,
    ], onResult: (value) => result = value);

    final templateNode = templateFocusNode(tester);
    expect(templateField(tester).autofocus, isTrue);
    expect(templateNode.hasFocus, isTrue);
    expect(FocusManager.instance.primaryFocus, same(templateNode));
    expect(submitButton(tester).autofocus, isFalse);
    expect(field(tester, path).autofocus, isFalse);
    // The dialog itself must not add a second autofocus wrapper around the
    // content; only the template TextField above requests initial focus.
    expect(
      find.descendant(
        of: find.byType(BatchRenameDialog),
        matching: find.byWidgetPredicate(
          (widget) => widget is Focus && widget.autofocus,
        ),
      ),
      findsNothing,
    );

    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      expect(FocusManager.instance.primaryFocus, same(templateNode));
      expect(templateNode.hasFocus, isTrue);
    }

    // Return still submits from the initial focus.
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
    expect(controller.calls, hasLength(1));
    expect(result?.unchanged, 1);

    // Escape still cancels from the renewed initial focus.
    result = null;
    await tester.tap(find.byKey(const ValueKey('open-batch-rename')));
    await tester.pumpAndSettle();
    final reopenedNode = templateFocusNode(tester);
    expect(FocusManager.instance.primaryFocus, same(reopenedNode));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
    expect(result, isNull);
    expect(controller.calls, hasLength(1));
  });

  testWidgets(
    'narrow widths stack the template and action sections without overflow',
    (tester) async {
      const stackedVariants = [
        (Size(320, 900), 1.0),
        (Size(320, 900), 2.0),
        (Size(360, 900), 1.0),
        (Size(360, 900), 2.0),
      ];
      for (final variant in stackedVariants) {
        final size = variant.$1;
        final scale = variant.$2;
        final path = export('1783920001_Alpha.wav');
        final controller = _PendingRenameController()
          ..exportedPaths = [path];
        addTearDown(controller.dispose);
        await openDialog(
          tester,
          controller,
          [path],
          size: size,
          scale: scale,
        );

        final dialogRect = tester.getRect(
          find.byKey(const ValueKey('batch-rename-dialog')),
        );
        final contentWidth = dialogRect.width - AppSpacing.xl * 2;

        final template = templateFinder();
        final apply = applyTemplateFinder();
        final reset = resetFinder();
        final cancel = find.byKey(const ValueKey('batch-rename-cancel'));
        final submit = submitFinder();
        expect(template, findsOneWidget);
        expect(apply, findsOneWidget);
        expect(reset, findsOneWidget);
        expect(cancel, findsOneWidget);
        expect(submit, findsOneWidget);

        // Unique autofocus stays on the template field.
        expect(templateFocusNode(tester).hasFocus, isTrue);
        expect(field(tester, path).focusNode!.hasFocus, isFalse);
        expect(
          find.byWidgetPredicate(
            (widget) => widget is TextField && widget.autofocus,
          ),
          findsOneWidget,
        );

        final templateRect = tester.getRect(template);
        final applyRect = tester.getRect(apply);
        final resetRect = tester.getRect(reset);
        final cancelRect = tester.getRect(cancel);
        final submitRect = tester.getRect(submit);

        // Template label and field span the content width; the apply action
        // moves below the field and stays right aligned.
        expect(templateRect.width, closeTo(contentWidth, 0.5));
        expect(
          applyRect.top,
          greaterThanOrEqualTo(templateRect.bottom - 0.5),
          reason: 'apply action stacks below the template at $size/$scale',
        );
        expect(
          applyRect.right,
          closeTo(dialogRect.right - AppSpacing.xl, 0.5),
          reason: 'apply action is right aligned at $size/$scale',
        );

        // All five capsule tokens sit below apply; reset follows them and is
        // right aligned.
        var maxChipBottom = 0.0;
        for (final token in templateTokens) {
          final chip = tokenChipFinder(token);
          expect(chip, findsOneWidget, reason: '$token at $size/$scale');
          final chipRect = tester.getRect(chip);
          expect(
            chipRect.top,
            greaterThanOrEqualTo(applyRect.bottom - 0.5),
            reason: '$token stacks below apply at $size/$scale',
          );
          if (chipRect.bottom > maxChipBottom) maxChipBottom = chipRect.bottom;
        }
        expect(
          resetRect.top,
          greaterThanOrEqualTo(maxChipBottom - 0.5),
          reason: 'reset stacks below the token capsules at $size/$scale',
        );
        expect(
          resetRect.right,
          closeTo(dialogRect.right - AppSpacing.xl, 0.5),
          reason: 'reset is right aligned at $size/$scale',
        );

        // Actions stack vertically and stretch across the content width.
        expect(
          submitRect.top,
          greaterThanOrEqualTo(cancelRect.bottom - 0.5),
          reason: 'cancel and submit stack vertically at $size/$scale',
        );
        expect(
          cancelRect.width,
          closeTo(contentWidth, 0.5),
          reason: 'cancel stretches across the content at $size/$scale',
        );
        expect(
          submitRect.width,
          closeTo(contentWidth, 0.5),
          reason: 'submit stretches across the content at $size/$scale',
        );

        // Local template shortcuts still drive apply and reset after the
        // layout switches to a column.
        await tester.enterText(template, '会议 {序号}');
        await tester.pump();
        await tabUntil(tester, apply, description: 'apply template button');
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(
          field(tester, path).controller!.text,
          contains('会议'),
          reason: 'apply shortcut fills the field at $size/$scale',
        );
        await tabUntil(tester, reset, description: 'reset template button');
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(
          templateController(tester).text,
          isEmpty,
          reason: 'reset shortcut clears the template at $size/$scale',
        );
        expect(templateFocusNode(tester).hasFocus, isTrue);

        expect(tester.takeException(), isNull);
        await tester.ensureVisible(cancel);
        await tester.pumpAndSettle();
        await tester.tap(cancel);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
      }
    },
  );

  testWidgets('wide dialog and 440-wide screen keep the horizontal layout', (
    tester,
  ) async {
    for (final variant in const [
      (Size(900, 900), 2.0),
      (Size(440, 900), 1.0),
    ]) {
      final size = variant.$1;
      final scale = variant.$2;
      final path = export('1783920101_Beta.wav');
      final controller = _PendingRenameController()..exportedPaths = [path];
      addTearDown(controller.dispose);
      await openDialog(
        tester,
        controller,
        [path],
        size: size,
        scale: scale,
      );

      final templateRect = tester.getRect(templateFinder());
      final applyRect = tester.getRect(applyTemplateFinder());
      final resetRect = tester.getRect(resetFinder());
      final chipRects = [
        for (final token in templateTokens)
          tester.getRect(tokenChipFinder(token)),
      ];
      final cancelRect = tester.getRect(
        find.byKey(const ValueKey('batch-rename-cancel')),
      );
      final submitRect = tester.getRect(submitFinder());

      // Template field and apply action share the same row.
      expect(
        applyRect.left,
        greaterThanOrEqualTo(templateRect.right - 0.5),
        reason: 'apply stays beside the template field at $size/$scale',
      );
      expect(
        applyRect.top,
        lessThan(templateRect.bottom),
        reason: 'apply aligns with the template row at $size/$scale',
      );
      // Reset sits to the right of every token capsule, not below them.
      final maxChipRight = chipRects
          .map((rect) => rect.right)
          .reduce((a, b) => a > b ? a : b);
      expect(
        resetRect.left,
        greaterThanOrEqualTo(maxChipRight - 0.5),
        reason: 'reset stays beside the token capsules at $size/$scale',
      );
      // Cancel and submit share the same row, cancel first.
      expect(
        cancelRect.left,
        lessThan(submitRect.left),
        reason: 'cancel stays left of submit at $size/$scale',
      );
      expect(
        cancelRect.top,
        lessThan(submitRect.bottom),
        reason: 'cancel and submit share a row at $size/$scale',
      );
      expect(
        submitRect.top,
        lessThan(cancelRect.bottom),
        reason: 'cancel and submit share a row at $size/$scale',
      );
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(const ValueKey('batch-rename-cancel')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
    }
  });

  testWidgets(
    'long Chinese preview keeps one-line ellipsis and carries a full tooltip',
    (tester) async {
      const label = '这是一个非常非常长的中文录音名称用于验证预览截断与完整提示';
      final path = export('1783920201_$label.wav');
      final controller = _PendingRenameController()..exportedPaths = [path];
      addTearDown(controller.dispose);
      await openDialog(
        tester,
        controller,
        [path],
        size: const Size(320, 900),
        scale: 2,
      );

      final target = p.basename(path);
      final previewFinder = find.text('→ $target');
      expect(previewFinder, findsOneWidget);
      final previewText = tester.widget<Text>(previewFinder);
      expect(previewText.maxLines, 1);
      expect(previewText.overflow, TextOverflow.ellipsis);
      final tooltipFinder = find.ancestor(
        of: previewFinder,
        matching: find.byType(Tooltip),
      );
      expect(tooltipFinder, findsOneWidget);
      final tooltip = tester.widget<Tooltip>(tooltipFinder);
      expect(tooltip.message, '→ $target');
      expect(tooltip.excludeFromSemantics, isTrue);
      final paragraph = tester.renderObject<RenderParagraph>(previewFinder);
      expect(paragraph.didExceedMaxLines, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'reduce motion keeps determinate batch rename progress and its label',
    (tester) async {
      for (final disableAnimations in const [false, true]) {
        final path = export('1783920301_Gamma.wav');
        final controller = _PendingRenameController()
          ..exportedPaths = [path];
        addTearDown(controller.dispose);
        await openDialog(
          tester,
          controller,
          [path],
          disableAnimations: disableAnimations,
        );

        await tester.enterText(
          find.byKey(ValueKey('batch-rename-field-$path')),
          'Delta',
        );
        await tester.pump();
        await tester.tap(submitFinder());
        await tester.pump();
        expect(controller.calls, 1);
        final progress = controller.onProgressCallback;
        expect(progress, isNotNull);

        progress!(1, 2);
        await tester.pump();

        expect(find.text('正在重命名 1/2…'), findsOneWidget);
        final bars = find.descendant(
          of: find.byKey(const ValueKey('batch-rename-dialog')),
          matching: find.byType(LinearProgressIndicator),
        );
        expect(bars, findsOneWidget);
        expect(tester.widget<LinearProgressIndicator>(bars).value, 0.5);
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }
    },
  );

  testWidgets(
    'batch rename text fields keep editing keys before the dialog shortcuts',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final path = export('1783920401_Alpha.wav');
      final controller = _PendingRenameController()..exportedPaths = [path];
      addTearDown(controller.dispose);
      await openDialog(tester, controller, [path]);

      final template = templateFinder();
      await tester.enterText(template, 'abc');
      await tester.pump();
      expect(templateFocusNode(tester).hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(templateController(tester).selection.baseOffset, 2);
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pump();
      expect(templateController(tester).text, 'ac');
      expect(controller.calls, 0, reason: 'Backspace must not submit');

      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pump();
      final selection = templateController(tester).selection;
      expect(selection.start, 0);
      expect(selection.end, 2);
      expect(controller.calls, 0, reason: 'Command+A must not submit');
      expect(
        find.byKey(const ValueKey('batch-rename-dialog')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );
}

class _ScriptedRenameController extends RecorderController {
  _ScriptedRenameController(this._outcomes) : super(loadPersistedState: false);

  final List<BatchRenameOutcome> _outcomes;
  final List<List<({String path, String label})>> calls = [];
  final List<(int, int)> progress = [];

  @override
  Future<BatchRenameOutcome> renameLocalExports(
    List<({String path, String label})> items, {
    void Function(int done, int total)? onProgress,
  }) async {
    calls.add(List<({String path, String label})>.of(items));
    for (var index = 0; index < items.length; index++) {
      final record = (index + 1, items.length);
      progress.add(record);
      onProgress?.call(record.$1, record.$2);
    }
    return _outcomes.removeAt(0);
  }
}

class _PendingRenameController extends RecorderController {
  _PendingRenameController() : super(loadPersistedState: false);

  final Completer<BatchRenameOutcome> _completer =
      Completer<BatchRenameOutcome>();
  int calls = 0;
  void Function(int done, int total)? onProgressCallback;

  void complete(BatchRenameOutcome outcome) => _completer.complete(outcome);

  @override
  Future<BatchRenameOutcome> renameLocalExports(
    List<({String path, String label})> items, {
    void Function(int done, int total)? onProgress,
  }) {
    calls++;
    onProgressCallback = onProgress;
    return _completer.future;
  }
}
