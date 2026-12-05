// Phase 2B2: batch rename dialog — template fill, per-item validation,
// conflict pre-check, progress, partial-failure results and retry.

import 'dart:io';

import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/widgets/batch_rename_dialog.dart';
import 'package:material_ui/material_ui.dart';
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
          theme: AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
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
    expect(find.text('重命名 2 段录音'), findsOneWidget);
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

    expect(
      field(tester, first).controller!.text,
      '${dateFor(1783917051)} 会议 01-${timeFor(1783917051)}-001',
    );
    expect(
      field(tester, second).controller!.text,
      '${dateFor(1783917052)} 会议 02-${timeFor(1783917052)}-002',
    );
    expect(
      field(tester, third).controller!.text,
      '${dateFor(1783917053)} 会议 03-${timeFor(1783917053)}-003',
    );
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
    'Escape cancels; Return submits from the button, a label field and the template',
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

      // The primary action owns the initial focus, so Return reaches it.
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
    expect(find.text('重命名 3 段录音'), findsOneWidget);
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
    await tester.drag(
      find.byType(SingleChildScrollView).last,
      const Offset(0, -300),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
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
