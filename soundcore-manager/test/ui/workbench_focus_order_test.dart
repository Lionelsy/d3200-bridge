import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/settings_surface_isolation.dart';

const _newestPath = '/tmp/1783917052_newest.wav';
const _newestTitle = '最近会议';

/// Minimal in-memory controller: seeds one local export exactly like the
/// workbench three-pane tests (no BLE, filesystem or real audio).
class _SeededController extends RecorderController {
  _SeededController() : super(loadPersistedState: false);

  final views = <String, RecordingViewData>{};
  final playCalls = <String>[];

  void addLocal({
    required int fileId,
    required String path,
    required String title,
    String text = '',
  }) {
    exportedPaths.add(path);
    views['file:$fileId'] = RecordingViewData(
      reference: RecordingReference(fileId: fileId, path: path),
      path: path,
      title: title,
      text: text,
    );
  }

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {}

  @override
  Future<void> playExported(String path, {int? fileId}) async {
    playCalls.add(path);
    playingPath = path;
    isPlaying = true;
    notifyListeners();
  }

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);

  @override
  bool get deviceTakeMayBeOpen => false;
}

Future<void> _pumpShell(
  WidgetTester tester,
  RecorderController controller, {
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
  const navKeys = ['nav-home', 'nav-device', 'nav-settings'];
  for (final key in navKeys) {
    if (_focusWithin(find.byKey(ValueKey(key)))) return key;
  }
  return null;
}

Future<void> _expectNavigationFirst(WidgetTester tester, String name) async {
  // The launch focus anchor promises that the first Tab follows the declared
  // wide/medium order: navigation before content.
  for (final expected in const ['nav-home', 'nav-device', 'nav-settings']) {
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(
      _focusedNavKey(),
      expected,
      reason: '$name: Tab must reach $expected before the content pane',
    );
    expect(
      _focusWithin(find.byType(RecordingDetailScreen)),
      isFalse,
      reason: '$name: the embedded detail pane must not own launch focus',
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  testWidgets(
    'launching with a local library keeps sidebar navigation first and Space inert',
    (tester) async {
      final c = _SeededController()
        ..addLocal(
          fileId: 1783917052,
          path: _newestPath,
          title: _newestTitle,
          text: '最近会议的文字稿',
        );
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(1180, 760));

      expect(find.byType(RecordingDetailScreen), findsOneWidget);
      expect(
        _focusWithin(find.byType(RecordingDetailScreen)),
        isFalse,
        reason: 'the embedded detail pane must not steal launch focus',
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(
        c.playCalls,
        isEmpty,
        reason:
            'without user selection or focus in the detail pane, Space must not play the default preview',
      );

      await _expectNavigationFirst(tester, 'sidebar');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'launching with a local library keeps rail navigation first',
    (tester) async {
      final c = _SeededController()
        ..addLocal(
          fileId: 1783917052,
          path: _newestPath,
          title: _newestTitle,
          text: '最近会议的文字稿',
        );
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(1024, 760));

      expect(find.byType(RecordingDetailScreen), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(c.playCalls, isEmpty);

      await _expectNavigationFirst(tester, 'rail');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'asynchronous library load does not steal focus from navigation',
    (tester) async {
      final c = _SeededController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(1180, 760));

      expect(find.byType(RecordingDetailScreen), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(_focusedNavKey(), 'nav-home');

      // Simulate the catalogue finishing its asynchronous load: the default
      // embedded detail mounts while the user already sits on navigation.
      c.addLocal(
        fileId: 1783917052,
        path: _newestPath,
        title: _newestTitle,
        text: '最近会议的文字稿',
      );
      c.notifyListeners();
      await tester.pumpAndSettle();

      expect(find.byType(RecordingDetailScreen), findsOneWidget);
      expect(
        _focusedNavKey(),
        'nav-home',
        reason: 'mounting the embedded detail must not steal focus from nav',
      );
      expect(_focusWithin(find.byType(RecordingDetailScreen)), isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(
        c.playCalls,
        isEmpty,
        reason:
            'Space on navigation must not play the default preview when the detail is not focused',
      );
      expect(tester.takeException(), isNull);
    },
  );
}
