import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/ui/widgets/transcribe_confirm_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import '../support/localized_app.dart';

/// Localized copy and stable keys of the overwrite-transcription confirmation.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final en = lookupAppLocalizations(const Locale('en'));

  Future<List<bool>> pumpAndOpen(WidgetTester tester, AppLocale locale) async {
    final results = <bool>[];
    await pumpLocalized(
      tester,
      Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            key: const ValueKey('open-transcribe-confirm'),
            onPressed: () => confirmLocalTranscribe(context).then(results.add),
            child: const Text('open'),
          ),
        ),
      ),
      locale: locale,
    );
    await tester.tap(find.byKey(const ValueKey('open-transcribe-confirm')));
    await tester.pumpAndSettle();
    return results;
  }

  testWidgets('Chinese dialog keeps its exact copy and return values', (
    tester,
  ) async {
    final results = await pumpAndOpen(tester, AppLocale.zh);

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('重新转写？'), findsOneWidget);
    expect(
      find.text('将用新的转写结果覆盖现有文字稿。旧译文不会再显示（译文数据仍保留在本机）。'),
      findsOneWidget,
    );
    final cancel = find.byKey(const ValueKey('transcribe-cancel'));
    final confirm = find.byKey(const ValueKey('transcribe-confirm'));
    expect(
      find.descendant(of: cancel, matching: find.text('取消')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: confirm, matching: find.text('继续转写')),
      findsOneWidget,
    );

    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(results, [false]);

    await tester.tap(find.byKey(const ValueKey('open-transcribe-confirm')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('transcribe-confirm')));
    await tester.pumpAndSettle();
    expect(results, [false, true]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('English dialog renders the generated English copy', (
    tester,
  ) async {
    final results = await pumpAndOpen(tester, AppLocale.en);

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text(en.transcribeConfirmTitle), findsOneWidget);
    expect(find.text(en.transcribeConfirmBody), findsOneWidget);
    final cancel = find.byKey(const ValueKey('transcribe-cancel'));
    final confirm = find.byKey(const ValueKey('transcribe-confirm'));
    expect(
      find.descendant(of: cancel, matching: find.text(en.commonCancel)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: confirm, matching: find.text(en.transcribeContinue)),
      findsOneWidget,
    );

    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(results, [true]);
    expect(tester.takeException(), isNull);
  });
}
