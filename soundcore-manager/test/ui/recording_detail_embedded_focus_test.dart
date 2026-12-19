// The embedded detail pane must not autofocus: on a wide/medium workbench with
// a selected recording it mounts inside the shell's initial library route, so
// its own autofocus would compete with the shell's launch focus anchor
// (`shell-focus-anchor`, which exists so the first Tab follows the ordered
// navigation-first traversal). The same autofocus would steal focus back when
// the window widens across the 900 pt breakpoint: the shell resets focus to
// the anchor via a post-frame callback, but the newly embedded detail's
// autofocus would win, moving keyboard input (Tab order, Space/arrow detail
// shortcuts) into a pane the user never focused.
//
// Correct behavior: in wide/medium layouts the initial focus stays on the
// shell anchor (not in the embedded detail pane), the first Tab reaches the
// navigation, and widening the window across the breakpoint resets focus to
// the same anchor instead of letting the newly embedded detail claim it.

import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/framework_test_controller.dart';
import '../support/settings_surface_isolation.dart';

const _navHome = 'nav-home';
const _navDevice = 'nav-device';
const _navSettings = 'nav-settings';
const _navKeys = [_navHome, _navDevice, _navSettings];

/// Wide/medium workbench with one local recording: the newest export is
/// selected by default, which mounts the embedded detail pane in Home.
FrameworkTestController _workbenchController() {
  const fileId = 1783917052;
  const path = '/tmp/1783917052_最近会议.wav';
  final c = FrameworkTestController();
  c.exportedPaths.add(path);
  c.views['file:$fileId'] = RecordingViewData(
    reference: RecordingReference(fileId: fileId, path: path),
    path: path,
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

String? _focusedNavKey() {
  for (final key in _navKeys) {
    if (_focusWithin(find.byKey(ValueKey(key)))) return key;
  }
  return null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  for (final (name, size) in <(String, Size)>[
    ('medium', const Size(900, 600)),
    ('wide', const Size(1180, 760)),
  ]) {
    testWidgets(
      '$name workbench with a selected recording keeps the navigation-first launch focus',
      (tester) async {
        final c = _workbenchController();
        addTearDown(c.dispose);
        await _pumpShell(tester, c, size: size);

        expect(
          find.byType(RecordingDetailScreen),
          findsOneWidget,
          reason: '$name must mount the embedded detail pane',
        );
        final detail = tester.widget<RecordingDetailScreen>(
          find.byType(RecordingDetailScreen),
        );
        expect(detail.embedded, isTrue);

        expect(
          FocusManager.instance.primaryFocus,
          same(_shellFocusAnchor(tester)),
          reason:
              '$name launch focus must stay on the shell focus anchor, not '
              'on the embedded detail (primary focus widget: '
              '${FocusManager.instance.primaryFocus?.context?.widget.runtimeType}',
        );
        expect(
          _focusWithin(find.byType(RecordingDetailScreen)),
          isFalse,
          reason: '$name launch focus must not sit inside the embedded detail',
        );

        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(
          _focusedNavKey(),
          _navHome,
          reason:
              '$name first Tab must land on the sidebar/rail navigation, '
              'not in the detail or list content (focused: ${_focusedNavKey()})',
        );
      },
    );
  }

  testWidgets(
    'widening across the breakpoint resets focus to the shell anchor, not the newly embedded detail',
    (tester) async {
      final c = _workbenchController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(390, 844));

      // Narrow layout renders the single-column list only.
      expect(find.byType(RecordingDetailScreen), findsNothing);
      final anchor = _shellFocusAnchor(tester);
      expect(FocusManager.instance.primaryFocus, same(anchor));

      tester.view.physicalSize = const Size(1180, 760);
      await tester.pumpAndSettle();

      expect(find.byType(RecordingDetailScreen), findsOneWidget);
      expect(
        FocusManager.instance.primaryFocus,
        same(anchor),
        reason:
            'breakpoint change must reset focus to the shell anchor; the '
            'newly embedded detail must not steal it (primary focus widget: '
            '${FocusManager.instance.primaryFocus?.context?.widget.runtimeType}',
      );
      expect(
        _focusWithin(find.byType(RecordingDetailScreen)),
        isFalse,
        reason: 'focus must not move into the embedded detail on resize',
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(
        _focusedNavKey(),
        _navHome,
        reason:
            'after the breakpoint change the first Tab must reach navigation '
            '(focused: ${_focusedNavKey()})',
      );
    },
  );
}
