// The overwrite-transcription confirmation is shared by the detail page and
// the library context menu. It must keep the same copy, keys and return values
// while remaining scrollable and usable in the minimum window at 2x text.

import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/widgets/transcribe_confirm_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const title = '重新转写？';
  const body = '将用新的转写结果覆盖现有文字稿。旧译文不会再显示（译文数据仍保留在本机）。';

  Future<List<bool>> pumpAndOpen(
    WidgetTester tester, {
    Size size = const Size(390, 844),
    double scale = 1,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final results = <bool>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              key: const ValueKey('open-transcribe-confirm'),
              onPressed: () =>
                  confirmLocalTranscribe(context).then(results.add),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('open-transcribe-confirm')));
    await tester.pumpAndSettle();
    return results;
  }

  testWidgets('the overwrite confirmation is scrollable and fits 720x560 at 2x', (
    tester,
  ) async {
    final results = await pumpAndOpen(
      tester,
      size: const Size(720, 560),
      scale: 2.0,
    );

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text(title), findsOneWidget);
    expect(find.text(body), findsOneWidget);
    expect(tester.takeException(), isNull);

    final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
    expect(dialog.scrollable, isTrue);
    final scroll = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(SingleChildScrollView),
    );
    expect(scroll, findsOneWidget);

    final cancel = find.byKey(const ValueKey('transcribe-cancel'));
    final confirm = find.byKey(const ValueKey('transcribe-confirm'));
    expect(cancel, findsOneWidget);
    expect(confirm, findsOneWidget);
    expect(
      find.descendant(of: cancel, matching: find.text('取消')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: confirm, matching: find.text('继续转写')),
      findsOneWidget,
    );
    for (final action in [cancel, confirm]) {
      expect(action.hitTestable(), findsOneWidget);
      expect(tester.getRect(action).bottom, lessThan(560));
    }

    await tester.drag(scroll, const Offset(0, -120));
    await tester.pump();
    expect(tester.takeException(), isNull);

    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(results, [false]);
  });

  testWidgets('confirming returns true and cancelling returns false', (
    tester,
  ) async {
    final results = await pumpAndOpen(tester);

    expect(find.text(title), findsOneWidget);
    expect(find.text(body), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('transcribe-cancel')));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(results, [false]);

    await tester.tap(find.byKey(const ValueKey('open-transcribe-confirm')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('transcribe-confirm')));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(results, [false, true]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Tab walks 取消 then 继续转写; Space and Enter activate them', (
    tester,
  ) async {
    const cancelKey = ValueKey('transcribe-cancel');
    const confirmKey = ValueKey('transcribe-confirm');

    for (final (key, confirm) in [
      (LogicalKeyboardKey.space, true),
      (LogicalKeyboardKey.enter, false),
    ]) {
      final results = await pumpAndOpen(tester);
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();

      final order = await _collectFocusOrder(tester, {
        'cancel': find.byKey(cancelKey),
        'confirm': find.byKey(confirmKey),
      });
      expect(order, ['cancel', 'confirm']);

      final target = find.byKey(confirm ? confirmKey : cancelKey);
      await _tabTo(tester, target);
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsNothing);
      expect(results, [confirm]);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('Escape dismisses the dialog and reports false', (tester) async {
    final results = await pumpAndOpen(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    expect(results, [false]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the dialog fits 320x740 at 2x and keeps its copy and actions', (
    tester,
  ) async {
    final results = await pumpAndOpen(
      tester,
      size: const Size(320, 740),
      scale: 2.0,
    );

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text(title), findsOneWidget);
    expect(find.text(body), findsOneWidget);
    expect(tester.takeException(), isNull);
    expect(
      tester.widget<AlertDialog>(find.byType(AlertDialog)).scrollable,
      isTrue,
    );
    final scroll = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(SingleChildScrollView),
    );
    expect(scroll, findsOneWidget);

    final cancel = find.byKey(const ValueKey('transcribe-cancel'));
    final confirm = find.byKey(const ValueKey('transcribe-confirm'));
    for (final action in [cancel, confirm]) {
      expect(action.hitTestable(), findsOneWidget);
      expect(tester.getRect(action).bottom, lessThan(740));
    }

    await tester.drag(scroll, const Offset(0, -120));
    await tester.pump();
    expect(tester.takeException(), isNull);

    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(results, [false]);
  });
}

bool _focusWithin(Finder finder) {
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

Future<void> _tabTo(WidgetTester tester, Finder target, {int max = 30}) async {
  for (var i = 0; i < max; i++) {
    if (_focusWithin(target)) return;
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
  }
  fail('focus never reached $target within $max Tab presses');
}

Future<List<String>> _collectFocusOrder(
  WidgetTester tester,
  Map<String, Finder> targets, {
  int max = 30,
}) async {
  final seen = <String>[];
  for (var i = 0; i < max && seen.length < targets.length; i++) {
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    for (final entry in targets.entries) {
      if (!seen.contains(entry.key) && _focusWithin(entry.value)) {
        seen.add(entry.key);
      }
    }
  }
  return seen;
}
