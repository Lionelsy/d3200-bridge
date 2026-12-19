// The shell resets keyboard focus to `shell-focus-anchor` when the window
// crosses a navigation-mode breakpoint (900 pt / 1120 pt). That reset is only
// valid while the shell's own page actually owns the keyboard: when a pushed
// detail route, a root modal (dialog) or a nested popup route (bottom sheet)
// covers the shell, pulling focus back would move keyboard input into the
// obscured page. These tests pin the route guards while keeping the reset for
// the uncovered shell.

import 'dart:async';

import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/home_screen.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/framework_test_controller.dart';
import '../support/settings_surface_isolation.dart';

const _localPath = '/tmp/1783917052_最近会议.wav';
const _localFileId = 1783917052;

/// Narrow 390×844 and medium 1024×760 straddle the 900 pt breakpoint
/// (bottom navigation ↔ rail), so resizing between them fires the shell's
/// breakpoint reset.
const _narrow = Size(390, 844);
const _medium = Size(1024, 760);

/// Seeds one local export so the narrow library renders a tappable row that
/// pushes [RecordingDetailScreen] through the shell's nested navigator.
FrameworkTestController _seededController() {
  final c = FrameworkTestController();
  c.exportedPaths.add(_localPath);
  c.views['file:$_localFileId'] = RecordingViewData(
    reference: RecordingReference(fileId: _localFileId, path: _localPath),
    path: _localPath,
    title: '最近会议',
    text: '',
  );
  return c;
}

Future<void> _pumpShell(
  WidgetTester tester,
  FrameworkTestController controller, {
  required Size size,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: controller,
      child: MaterialApp(theme: AppTheme.light, home: const AppShell()),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _resize(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  await tester.pumpAndSettle();
}

FocusNode _shellFocusAnchor(WidgetTester tester) {
  final focus = tester.widget<Focus>(
    find.byWidgetPredicate(
      (widget) =>
          widget is Focus && widget.focusNode?.debugLabel == 'shell-focus-anchor',
    ),
  );
  return focus.focusNode!;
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

String _primaryFocusDescription() {
  final focus = FocusManager.instance.primaryFocus;
  return '${focus?.debugLabel ?? focus?.context?.widget.runtimeType}';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  testWidgets(
    'a breakpoint change with no covering route still resets focus to the shell anchor',
    (tester) async {
      final c = _seededController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: _narrow);

      final anchor = _shellFocusAnchor(tester);
      expect(FocusManager.instance.primaryFocus, same(anchor));

      // Leave the anchor first so the resize has to actively reset focus
      // rather than merely keeping the focus that was already there.
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus,
        isNot(same(anchor)),
        reason:
            'Tab must move focus off the launch anchor before resizing '
            '(primary focus: ${_primaryFocusDescription()})',
      );
      expect(FocusManager.instance.primaryFocus, isNotNull);

      await _resize(tester, _medium);

      expect(
        FocusManager.instance.primaryFocus,
        same(anchor),
        reason:
            'with no detail/modal route on top of the shell, crossing the '
            'breakpoint must keep resetting focus to the shell anchor '
            '(primary focus: ${_primaryFocusDescription()})',
      );
    },
  );

  testWidgets(
    'a breakpoint change with a pushed detail route leaves focus on the detail route',
    (tester) async {
      final c = _seededController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: _narrow);

      final row = find.byKey(const ValueKey('recording-row-$_localPath'));
      expect(row, findsOneWidget);
      await tester.tap(row);
      await tester.pumpAndSettle();

      final detail = find.byType(RecordingDetailScreen);
      expect(detail, findsOneWidget);
      expect(
        tester.widget<RecordingDetailScreen>(detail).embedded,
        isFalse,
        reason: 'narrow row tap must push the full detail route',
      );

      final anchor = _shellFocusAnchor(tester);
      expect(
        FocusManager.instance.primaryFocus,
        isNot(same(anchor)),
        reason:
            'the pushed detail route must take focus from the shell anchor '
            '(primary focus: ${_primaryFocusDescription()})',
      );
      expect(
        _focusWithin(detail),
        isTrue,
        reason: 'focus must sit inside the pushed detail route',
      );

      await _resize(tester, _medium);

      expect(
        find.byType(RecordingDetailScreen),
        findsOneWidget,
        reason: 'resizing must not dismiss the pushed detail route',
      );
      expect(
        tester.widget<RecordingDetailScreen>(detail).embedded,
        isFalse,
      );
      expect(
        FocusManager.instance.primaryFocus,
        isNot(same(anchor)),
        reason:
            'the breakpoint reset must not pull focus back to the obscured '
            'shell anchor while a detail route is open '
            '(primary focus: ${_primaryFocusDescription()})',
      );
      expect(
        _focusWithin(detail),
        isTrue,
        reason: 'focus must remain inside the pushed detail route after resize',
      );

      // Returning below the breakpoint takes the same guarded path.
      await _resize(tester, _narrow);

      expect(find.byType(RecordingDetailScreen), findsOneWidget);
      expect(
        FocusManager.instance.primaryFocus,
        isNot(same(anchor)),
        reason:
            'shrinking across the breakpoint must not pull focus back to the '
            'obscured shell anchor either '
            '(primary focus: ${_primaryFocusDescription()})',
      );
      expect(
        _focusWithin(find.byType(RecordingDetailScreen)),
        isTrue,
        reason: 'focus must remain inside the detail route after shrinking',
      );
    },
  );

  testWidgets(
    'a breakpoint change with a root modal dialog open keeps focus in the dialog',
    (tester) async {
      final c = FrameworkTestController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: _narrow);

      final dialogFocus = FocusNode(debugLabel: 'breakpoint-dialog-control');
      addTearDown(dialogFocus.dispose);

      final shellContext = tester.element(find.byType(AppShell));
      final shellRoute = ModalRoute.of(shellContext);
      expect(
        shellRoute,
        isNotNull,
        reason: 'AppShell must live inside the root MaterialApp route',
      );
      expect(shellRoute!.isCurrent, isTrue);

      unawaited(
        showDialog<void>(
          context: shellContext,
          builder: (dialogContext) => AlertDialog(
            title: const Text('确认'),
            actions: [
              TextButton(
                key: const ValueKey('breakpoint-dialog-ok'),
                focusNode: dialogFocus,
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('好'),
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsOneWidget);
      expect(
        shellRoute.isCurrent,
        isFalse,
        reason: 'the root modal dialog covers the shell route',
      );
      dialogFocus.requestFocus();
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus,
        same(dialogFocus),
      );
      expect(
        FocusManager.instance.primaryFocus,
        isNot(same(_shellFocusAnchor(tester))),
      );

      await _resize(tester, _medium);

      expect(find.byType(AlertDialog), findsOneWidget);
      expect(
        FocusManager.instance.primaryFocus,
        same(dialogFocus),
        reason:
            'the breakpoint reset must not pull focus from a root modal '
            'dialog back to the obscured shell anchor '
            '(primary focus: ${_primaryFocusDescription()})',
      );
      expect(
        _focusWithin(find.byType(AlertDialog)),
        isTrue,
        reason: 'focus must stay inside the dialog after resize',
      );

      await tester.tap(find.byKey(const ValueKey('breakpoint-dialog-ok')));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
    },
  );

  testWidgets(
    'a breakpoint change with a nested popup route open keeps focus in the popup',
    (tester) async {
      final c = FrameworkTestController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: _narrow);

      final sheetFocus = FocusNode(debugLabel: 'breakpoint-sheet-control');
      addTearDown(sheetFocus.dispose);

      // HomeScreen sits inside the shell's nested navigator, so the sheet is
      // pushed as a PopupRoute on that navigator rather than the root one.
      final homeContext = tester.element(find.byType(HomeScreen));
      unawaited(
        showModalBottomSheet<void>(
          context: homeContext,
          builder: (sheetContext) => Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                const Expanded(child: Text('弹层')),
                TextButton(
                  key: const ValueKey('breakpoint-sheet-close'),
                  focusNode: sheetFocus,
                  onPressed: () => Navigator.of(sheetContext).pop(),
                  child: const Text('关闭'),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final sheetClose = find.byKey(const ValueKey('breakpoint-sheet-close'));
      expect(sheetClose, findsOneWidget);
      sheetFocus.requestFocus();
      await tester.pump();
      final anchor = _shellFocusAnchor(tester);
      expect(FocusManager.instance.primaryFocus, same(sheetFocus));

      await _resize(tester, _medium);

      expect(
        sheetClose,
        findsOneWidget,
        reason: 'resizing must not dismiss the nested popup route',
      );
      expect(
        FocusManager.instance.primaryFocus,
        same(sheetFocus),
        reason:
            'the breakpoint reset must not pull focus out of a nested popup '
            'route (bottom sheet) to the shell anchor '
            '(primary focus: ${_primaryFocusDescription()})',
      );
      expect(
        _focusWithin(sheetClose),
        isTrue,
        reason: 'focus must stay inside the popup route after resize',
      );
      expect(
        FocusManager.instance.primaryFocus,
        isNot(same(anchor)),
      );

      await tester.tap(sheetClose);
      await tester.pumpAndSettle();
      expect(sheetClose, findsNothing);
    },
  );
}
