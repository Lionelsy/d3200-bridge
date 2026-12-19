// Batch-rename dialog template chip and reset edge cases.
//
// A controller whose renameLocalExports throws synchronously must still end
// in the normal all-failed result state, keep the dialog open for retry and
// report every failure when closed. With partial results on screen, resetting
// the template clears an active IME composition and returns focus without
// disturbing results, and chip insertion still lands at the caret.

import 'dart:io';

import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/widgets/batch_rename_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

late Directory _directory;

String _export(String name, {List<int> bytes = const [1, 2, 3]}) {
  final file = File(p.join(_directory.path, name))..writeAsBytesSync(bytes);
  return file.path;
}

Future<void> _openDialog(
  WidgetTester tester,
  RecorderController controller,
  List<String> paths, {
  void Function(BatchRenameOutcome?)? onResult,
}) async {
  tester.view.physicalSize = const Size(900, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: controller,
      child: MaterialApp(
        key: UniqueKey(),
        theme: AppTheme.light,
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

Finder _fieldFinder(String path) =>
    find.byKey(ValueKey('batch-rename-field-$path'));

TextField _field(WidgetTester tester, String path) =>
    tester.widget<TextField>(_fieldFinder(path));

Finder _submitFinder() => find.byKey(const ValueKey('batch-rename-submit'));

Finder _templateFinder() => find.byKey(const ValueKey('batch-rename-template'));

TextEditingController _templateController(WidgetTester tester) =>
    tester.widget<TextField>(_templateFinder()).controller!;

FocusNode _templateFocusNode(WidgetTester tester) =>
    tester.widget<TextField>(_templateFinder()).focusNode!;

Finder _tokenChipFinder(String token) =>
    find.byKey(ValueKey('batch-rename-token-$token'));

Finder _resetFinder() =>
    find.byKey(const ValueKey('batch-rename-template-reset'));

Finder _applyTemplateFinder() =>
    find.byKey(const ValueKey('batch-rename-apply-template'));

Finder _closeButton() => find.byWidgetPredicate(
  (widget) => widget is IconButton && widget.tooltip == '关闭',
);

List<String> _resultTexts(WidgetTester tester) => tester
    .widgetList<Text>(
      find.descendant(
        of: find.byKey(const ValueKey('batch-rename-result')),
        matching: find.byType(Text),
      ),
    )
    .map((text) => text.data ?? text.textSpan?.toPlainText() ?? '')
    .toList();

class _SyncThrowingRenameController extends RecorderController {
  _SyncThrowingRenameController() : super(loadPersistedState: false);

  int calls = 0;

  @override
  Future<BatchRenameOutcome> renameLocalExports(
    List<({String path, String label})> items, {
    void Function(int done, int total)? onProgress,
  }) {
    calls++;
    throw StateError('rename exploded');
  }
}

class _ScriptedRenameController extends RecorderController {
  _ScriptedRenameController(this._outcome) : super(loadPersistedState: false);

  final BatchRenameOutcome _outcome;
  final List<List<({String path, String label})>> calls = [];

  @override
  Future<BatchRenameOutcome> renameLocalExports(
    List<({String path, String label})> items, {
    void Function(int done, int total)? onProgress,
  }) async {
    calls.add(List<({String path, String label})>.of(items));
    return _outcome;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    _directory = await Directory.systemTemp.createTemp(
      'batch_rename_template_edges_',
    );
  });

  tearDown(() async {
    try {
      await _directory.delete(recursive: true);
    } catch (_) {}
  });

  testWidgets('控制器同步抛错时全部失败并可重试', (tester) async {
    final first = _export('1783917051_Alpha.wav');
    final second = _export('1783917052_Beta.wav');
    final controller = _SyncThrowingRenameController();
    addTearDown(controller.dispose);
    BatchRenameOutcome? result;
    await _openDialog(
      tester,
      controller,
      [first, second],
      onResult: (value) => result = value,
    );

    await tester.enterText(_fieldFinder(first), 'Alpha 新');
    await tester.enterText(_fieldFinder(second), 'Beta 新');
    await tester.pump();
    await tester.tap(_submitFinder());
    await tester.pumpAndSettle();

    expect(controller.calls, 1);
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsOneWidget);
    final resultBox = find.byKey(const ValueKey('batch-rename-result'));
    expect(resultBox, findsOneWidget);
    final texts = _resultTexts(tester);
    expect(texts, contains('Alpha：失败 · 无法重命名，请稍后重试'));
    expect(texts, contains('Beta：失败 · 无法重命名，请稍后重试'));
    expect(_field(tester, first).readOnly, isFalse);
    expect(_field(tester, second).readOnly, isFalse);

    final retry = find.byKey(const ValueKey('batch-rename-retry'));
    expect(retry, findsOneWidget);
    expect(tester.widget<FilledButton>(retry).onPressed, isNotNull);
    expect(tester.widget<TextField>(_templateFinder()).readOnly, isFalse);
    expect(
      tester.widget<TextButton>(_applyTemplateFinder()).onPressed,
      isNotNull,
    );
    expect(tester.widget<TextButton>(_resetFinder()).onPressed, isNotNull);
    for (final token in const [
      '{原名称}',
      '{序号}',
      '{序号:02}',
      '{日期}',
      '{时间}',
    ]) {
      expect(
        tester.widget<TextButton>(_tokenChipFinder(token)).onPressed,
        isNotNull,
        reason: token,
      );
    }

    // The template stays editable after a failed submit without touching
    // the files on disk.
    await tester.enterText(_templateFinder(), '模板草稿');
    await tester.pump();
    expect(_templateController(tester).text, '模板草稿');

    expect(File(first).existsSync(), isTrue);
    expect(File(second).existsSync(), isTrue);
    expect(File(first).readAsBytesSync().toList(), [1, 2, 3]);
    expect(File(second).readAsBytesSync().toList(), [1, 2, 3]);
    final names = _directory
        .listSync()
        .map((entity) => p.basename(entity.path))
        .toList()
      ..sort();
    expect(names, ['1783917051_Alpha.wav', '1783917052_Beta.wav']);

    // Closing an attempted dialog returns the aggregated failure outcome.
    await tester.tap(_closeButton());
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsNothing);
    expect(result, isNotNull);
    expect(result!.renamed, 0);
    expect(result!.unchanged, 0);
    expect(result!.failed, hasLength(2));
    expect(result!.failed.map((failure) => failure.path).toList(), [
      first,
      second,
    ]);
    expect(result!.failed.map((failure) => failure.label).toList(), [
      'Alpha 新',
      'Beta 新',
    ]);
    expect(result!.newPaths, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('部分失败结果下 IME 合成重置模板与芯片插入', (tester) async {
    final first = _export('1783917051_Alpha.wav');
    final second = _export('1783917052_Beta.wav');
    final firstNew = p.join(_directory.path, '1783917051_Alpha Two.wav');
    final controller = _ScriptedRenameController(
      BatchRenameOutcome(
        renamed: 1,
        unchanged: 0,
        failed: [
          BatchRenameFailure(
            path: second,
            label: 'Beta 新',
            reason: '录音正在使用',
          ),
        ],
        newPaths: [firstNew],
      ),
    );
    addTearDown(controller.dispose);
    BatchRenameOutcome? result;
    await _openDialog(
      tester,
      controller,
      [first, second],
      onResult: (value) => result = value,
    );

    await tester.enterText(_fieldFinder(first), 'Alpha Two');
    await tester.enterText(_fieldFinder(second), 'Beta 新');
    await tester.pump();
    await tester.tap(_submitFinder());
    await tester.pumpAndSettle();

    expect(controller.calls, hasLength(1));
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsOneWidget);
    final textsBefore = _resultTexts(tester);
    expect(textsBefore, contains('Alpha：已重命名为 1783917051_Alpha Two.wav'));
    expect(textsBefore, contains('Beta：失败 · 录音正在使用'));
    expect(_field(tester, first).readOnly, isTrue);
    expect(_field(tester, second).readOnly, isFalse);
    final retry = find.byKey(const ValueKey('batch-rename-retry'));
    expect(retry, findsOneWidget);
    expect(tester.widget<FilledButton>(retry).onPressed, isNotNull);
    expect(result, isNull);

    // Stage an active IME composition in the template field.
    await tester.tap(_templateFinder());
    await tester.pump();
    final template = _templateController(tester);
    template.value = const TextEditingValue(
      text: '草稿',
      selection: TextSelection.collapsed(offset: 2),
      composing: TextRange(start: 0, end: 2),
    );
    await tester.pump();
    expect(template.value.composing, const TextRange(start: 0, end: 2));

    await tester.tap(_resetFinder());
    await tester.pump();
    expect(_templateController(tester).text, '');
    expect(
      _templateController(tester).selection,
      const TextSelection.collapsed(offset: 0),
    );
    expect(_templateController(tester).value.composing, TextRange.empty);
    expect(_templateFocusNode(tester).hasFocus, isTrue);
    expect(
      FocusManager.instance.primaryFocus,
      same(_templateFocusNode(tester)),
    );
    expect(_resultTexts(tester), textsBefore);
    expect(_field(tester, first).readOnly, isTrue);
    expect(_field(tester, second).readOnly, isFalse);
    expect(controller.calls, hasLength(1));

    // A token chip inserts at the reset caret and keeps the dialog open.
    await tester.tap(_tokenChipFinder('{日期}'));
    await tester.pump();
    expect(_templateController(tester).text, '{日期}');
    expect(
      _templateController(tester).selection,
      const TextSelection.collapsed(offset: 4),
    );
    expect(_templateController(tester).value.composing, TextRange.empty);
    expect(_templateFocusNode(tester).hasFocus, isTrue);
    expect(controller.calls, hasLength(1));
    expect(find.byKey(const ValueKey('batch-rename-dialog')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
