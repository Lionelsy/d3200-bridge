import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/widgets/batch_rename_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import '../support/localized_app.dart';

/// Localized copy, stable legacy token keys, and locale-independent template
/// parsing of the batch rename dialog.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('batch_rename_locale_');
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
    List<String> paths,
    AppLocale locale,
  ) async {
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

  TextEditingController templateController(WidgetTester tester) =>
      tester.widget<TextField>(templateFinder()).controller!;

  Finder fieldFinder(String path) =>
      find.byKey(ValueKey('batch-rename-field-$path'));

  TextField field(WidgetTester tester, String path) =>
      tester.widget<TextField>(fieldFinder(path));

  const legacyTokens = [
    '{原名称}',
    '{序号}',
    '{序号:02}',
    '{日期}',
    '{时间}',
  ];

  testWidgets('Chinese dialog keeps legacy chip keys, text and templates', (
    tester,
  ) async {
    final first = export('1783917051_Alpha.wav');
    final second = export('1783917052_Beta.opus');
    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);
    await openDialog(tester, controller, [first, second], AppLocale.zh);

    expect(find.text('重命名 2 个录音'), findsOneWidget);
    for (final token in legacyTokens) {
      final chip = find.byKey(ValueKey('batch-rename-token-$token'));
      expect(chip, findsOneWidget, reason: token);
      expect(
        find.descendant(of: chip, matching: find.text(token)),
        findsOneWidget,
        reason: token,
      );
      expect(find.byTooltip('在光标处插入 $token'), findsOneWidget);
    }
    expect(
      tester.widget<TextField>(templateFinder()).decoration!.hintText,
      '{日期} 会议 {序号:02}',
    );
    expect(find.text('模板'), findsOneWidget);
    expect(find.text('应用到全部'), findsOneWidget);
    expect(find.byTooltip('恢复初始模板'), findsOneWidget);
    expect(find.text('重置'), findsOneWidget);
    expect(find.byTooltip('关闭'), findsOneWidget);
    expect(
      find.text('名称只改变显示标签；文件名保留录音 ID 前缀，以维持与设备录音的关联。'),
      findsOneWidget,
    );
    expect(find.text('逐项预览'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);
    expect(find.text('重命名 2 个'), findsOneWidget);

    final semantics = tester.ensureSemantics();
    final rowWrapper = find.byWidgetPredicate(
      (widget) => widget is Semantics && widget.properties.label == '第 1 项，后缀 .wav',
    );
    expect(rowWrapper, findsOneWidget);
    expect(tester.getSemantics(rowWrapper).label.split('\n').first, '第 1 项，后缀 .wav');
    semantics.dispose();
    expect(tester.takeException(), isNull);
  });

  testWidgets('English dialog localizes chips, templates and validation', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));
    final first = export('1783917051_Alpha.wav');
    final otherDir = Directory(p.join(directory.path, 'other'))..createSync();
    // Two rows sharing one recording id produce the same target basename for
    // the same label, which is what the duplicate check compares.
    final second = (File(
      p.join(otherDir.path, '1783917051_Beta.wav'),
    )..writeAsBytesSync(const [1, 2, 3])).path;
    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);
    await openDialog(tester, controller, [first, second], AppLocale.en);

    expect(find.text(en.batchRenameTitle(2)), findsOneWidget);

    final localizedTokens = <String, String>{
      '{原名称}': '{${en.batchRenameTokenOriginal}}',
      '{序号}': '{${en.batchRenameTokenSequence}}',
      '{序号:02}': '{${en.batchRenameTokenSequencePadded}}',
      '{日期}': '{${en.batchRenameTokenDate}}',
      '{时间}': '{${en.batchRenameTokenTime}}',
    };
    expect(localizedTokens['{序号:02}'], '{seq:02}');
    for (final entry in localizedTokens.entries) {
      // The legacy Chinese token id stays the stable widget key in every locale.
      final chip = find.byKey(ValueKey('batch-rename-token-${entry.key}'));
      expect(chip, findsOneWidget, reason: entry.key);
      expect(
        find.descendant(of: chip, matching: find.text(entry.value)),
        findsOneWidget,
        reason: entry.key,
      );
      expect(
        find.byTooltip(en.batchRenameInsertTokenTooltip(entry.value)),
        findsOneWidget,
      );
    }

    final hint = en.batchRenameTemplateHint(
      '{${en.batchRenameTokenDate}}',
      '{${en.batchRenameTokenSequencePadded}}',
    );
    expect(hint, '{date} Meeting {seq:02}');
    expect(tester.widget<TextField>(templateFinder()).decoration!.hintText, hint);
    expect(find.text(en.batchRenameTemplateLabel), findsOneWidget);
    expect(find.text(en.batchRenameApplyToAll), findsOneWidget);
    expect(find.byTooltip(en.batchRenameResetTooltip), findsOneWidget);
    expect(find.text(en.batchRenameReset), findsOneWidget);
    expect(find.byTooltip(en.commonClose), findsOneWidget);
    expect(find.text(en.batchRenameIntro), findsOneWidget);
    expect(find.text(en.batchRenamePreviewTitle), findsOneWidget);
    expect(find.text(en.commonCancel), findsOneWidget);
    expect(find.text(en.batchRenameSubmit(2)), findsOneWidget);

    // A chip inserts its localized token text at the caret.
    await tester.tap(find.byKey(const ValueKey('batch-rename-token-{日期}')));
    await tester.pump();
    expect(templateController(tester).text, '{date}');

    // English aliases render through the semantic token kinds.
    await tester.enterText(templateFinder(), '{date} Meeting {seq:02}');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('batch-rename-apply-template')));
    await tester.pumpAndSettle();
    expect(
      field(tester, first).controller!.text,
      '${dateFor(1783917051)} Meeting 01',
    );
    expect(
      field(tester, second).controller!.text,
      '${dateFor(1783917051)} Meeting 02',
    );

    // Chinese aliases remain parseable in the English UI.
    await tester.enterText(templateFinder(), '{原名称}-{序号:02}-{日期}-{时间}');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('batch-rename-apply-template')));
    await tester.pumpAndSettle();
    expect(
      field(tester, first).controller!.text,
      'Alpha-01-${dateFor(1783917051)}-${timeFor(1783917051)}',
    );

    // Duplicate-name validation comes from the English catalog.
    await tester.enterText(fieldFinder(first), 'Same');
    await tester.enterText(fieldFinder(second), 'Same');
    await tester.pump();
    expect(find.text(en.batchRenameDuplicateItem(2)), findsOneWidget);
    expect(find.text(en.batchRenameDuplicateItem(1)), findsOneWidget);
    final submit = find.byKey(const ValueKey('batch-rename-submit'));
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);

    final semantics = tester.ensureSemantics();
    final rowLabel = en.batchRenameRowSemantics(1, '.wav');
    final rowWrapper = find.byWidgetPredicate(
      (widget) => widget is Semantics && widget.properties.label == rowLabel,
    );
    expect(rowWrapper, findsOneWidget);
    expect(tester.getSemantics(rowWrapper).label.split('\n').first, rowLabel);
    semantics.dispose();
    expect(tester.takeException(), isNull);
  });

  testWidgets('English dialog validation errors use the export catalog', (
    tester,
  ) async {
    final en = lookupAppLocalizations(const Locale('en'));
    final zh = lookupAppLocalizations(const Locale('zh'));
    final first = export('1783917053_Alpha.wav');
    final controller = RecorderController(loadPersistedState: false);
    addTearDown(controller.dispose);
    await openDialog(tester, controller, [first], AppLocale.en);

    final submit = find.byKey(const ValueKey('batch-rename-submit'));
    await tester.enterText(fieldFinder(first), 'bad/name');
    await tester.pump();
    expect(find.text(en.exportLabelInvalidChars), findsOneWidget);
    expect(find.text(zh.exportLabelInvalidChars), findsNothing);
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);

    await tester.enterText(fieldFinder(first), '');
    await tester.pump();
    expect(find.text(en.exportLabelEmpty), findsOneWidget);
    expect(find.text(zh.exportLabelEmpty), findsNothing);
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);

    await tester.enterText(fieldFinder(first), 'a' * 101);
    await tester.pump();
    expect(find.text(en.exportLabelTooLong), findsOneWidget);
    expect(find.text(zh.exportLabelTooLong), findsNothing);
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);

    final cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');
    for (final message in <String>[
      en.exportLabelInvalidChars,
      en.exportLabelEmpty,
      en.exportLabelTooLong,
    ]) {
      expect(cjk.hasMatch(message), isFalse, reason: message);
    }
    expect(tester.takeException(), isNull);
  });
}
