// Workbench split handle keyboard access and persistence failure tolerance.
//
// The handle is a real Tab stop that paints the shared focus ring, rejects
// every key except Left/Right steps, and keeps stepping visually even when
// the strict settings write fails; a later successful step still persists
// only listPaneWidth and preserves the other stored preferences.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/settings_surface_isolation.dart';
import '../support/settings_write_settle.dart';

const _listPaneKey = ValueKey('workbench-list-pane');
const _handleKey = ValueKey('workbench-pane-handle');
const _path = '/tmp/1783917052_最近会议.opus';

late AppTestRoot _root;
late File _settingsFile;

Future<void> _deleteSettingsArtifacts() async {
  for (final path in <String>[
    _settingsFile.path,
    '${_settingsFile.path}.tmp',
    '${_settingsFile.path}.legacy.bak',
    '${_settingsFile.path}.corrupt.bak',
  ]) {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) continue;
    if (type == FileSystemEntityType.directory) {
      await Directory(path).delete(recursive: true);
    } else {
      await File(path).delete();
    }
  }
}

Future<void> _writeSettings(
  WidgetTester tester,
  Map<String, Object?> json,
) async {
  await tester.runAsync(() async {
    await _settingsFile.parent.create(recursive: true);
    await _settingsFile.writeAsString(jsonEncode(json));
  });
}

Future<Map<String, dynamic>> _readSettings(WidgetTester tester) async {
  final raw = await tester.runAsync(() async {
    final type = await FileSystemEntity.type(
      _settingsFile.path,
      followLinks: false,
    );
    if (type != FileSystemEntityType.file) return <String, dynamic>{};
    return jsonDecode(await _settingsFile.readAsString())
        as Map<String, dynamic>;
  });
  return raw ?? <String, dynamic>{};
}

Future<void> _waitUntil(
  WidgetTester tester,
  bool Function() done, {
  required String reason,
  Duration timeout = const Duration(seconds: 4),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump();
  }
  await tester.pump();
}

Future<void> _ensureSettingsPathNotDirectory(WidgetTester tester) async {
  await tester.runAsync(() async {
    final type = await FileSystemEntity.type(
      _settingsFile.path,
      followLinks: false,
    );
    if (type == FileSystemEntityType.directory) {
      await Directory(_settingsFile.path).delete(recursive: true);
    }
  });
}

class _HandleController extends RecorderController {
  _HandleController() : super(loadPersistedState: false);

  final views = <String, RecordingViewData>{};
  final playCalls = <String>[];
  final seeks = <Duration>[];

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
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);

  @override
  bool get deviceTakeMayBeOpen => false;

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {}

  @override
  Duration? localDurationForPath(String path) => null;

  @override
  Future<void> playExported(String path, {int? fileId}) async {
    playCalls.add(path);
    playingPath = path;
    isPlaying = true;
    notifyListeners();
  }

  @override
  Future<void> seekBy(Duration delta) async {
    seeks.add(delta);
  }
}

Future<void> _pumpShell(
  WidgetTester tester,
  RecorderController controller, {
  Size size = const Size(1180, 760),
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

FocusNode _handleFocus(WidgetTester tester) =>
    Focus.of(tester.element(find.byKey(_handleKey)));

Finder _handleRing() => find.ancestor(
  of: find.byKey(_handleKey),
  matching: find.byType(AppFocusRing),
);

bool _ringFocused(WidgetTester tester) =>
    tester.widget<AppFocusRing>(_handleRing()).focused;

double _listWidth(WidgetTester tester) =>
    tester.getSize(find.byKey(_listPaneKey)).width;

Future<void> _tabUntilHandle(
  WidgetTester tester,
  FocusNode handleFocus,
) async {
  for (var attempt = 0; attempt < 120; attempt++) {
    if (handleFocus.hasFocus) return;
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
  }
  expect(
    handleFocus.hasFocus,
    isTrue,
    reason: 'Tab must reach the workbench pane handle within 120 presses',
  );
}

Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_pane_handle_keyboard_');
    _settingsFile = _root.settingsFile;
    AppSettingsStore.debugFileOverride = _settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    installSettingsSurfaceIsolation();
    await _deleteSettingsArtifacts();
    await _settingsFile.parent.create(recursive: true);
  });

  tearDown(() async {
    clearSettingsSurfaceIsolation();
    await _deleteSettingsArtifacts();
  });

  testWidgets('Tab 到达分栏把手、失焦惰性与箭头重复步进', (tester) async {
    final c = _HandleController()
      ..addLocal(
        fileId: 1783917052,
        path: _path,
        title: '最近会议',
        text: '最近会议文字稿',
      );
    addTearDown(c.dispose);
    await _pumpShell(tester, c);
    try {
      final handleFocus = _handleFocus(tester);
      expect(handleFocus.hasFocus, isFalse);
      expect(_ringFocused(tester), isFalse);

      await _tabUntilHandle(tester, handleFocus);
      expect(handleFocus.hasFocus, isTrue);
      expect(_ringFocused(tester), isTrue);
      expect(c.playCalls, isEmpty);

      // Shift+Tab leaves the handle: ring clears and, with focus parked in
      // the library search field, neither arrow changes the pane width.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(handleFocus.hasFocus, isFalse);
      expect(_ringFocused(tester), isFalse);
      final search = find.byKey(const ValueKey('local-recording-search'));
      await tester.tap(search);
      await tester.pump();
      expect(handleFocus.hasFocus, isFalse);
      expect(_ringFocused(tester), isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(_listWidth(tester), closeTo(AppLayout.listWidth, 0.5));
      expect(c.playCalls, isEmpty);
      expect(c.seeks, isEmpty);

      // Tab reaches the handle again and restores the focus ring.
      await _tabUntilHandle(tester, handleFocus);
      expect(handleFocus.hasFocus, isTrue);
      expect(_ringFocused(tester), isTrue);

      // Anything other than a down/repeat Left/Right leaves the width alone.
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(_listWidth(tester), closeTo(320, 0.5));
      expect(c.playCalls, isEmpty, reason: 'Space/Enter on the handle never play');
      expect(c.seeks, isEmpty);

      // A single ArrowRight steps +8 once.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(_listWidth(tester), closeTo(328, 0.5));

      // Holding the key steps once per down and repeat; the release is inert.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(_listWidth(tester), closeTo(336, 0.5));
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(_listWidth(tester), closeTo(344, 0.5));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(_listWidth(tester), closeTo(344, 0.5));

      // Consecutive arrows keep stepping ±8 from the current width.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(_listWidth(tester), closeTo(352, 0.5));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(_listWidth(tester), closeTo(344, 0.5));
      expect(c.playCalls, isEmpty);
      expect(c.seeks, isEmpty);
      expect(tester.takeException(), isNull);
    } finally {
      await _unmount(tester);
      await settleAndReanchorSettingsWrites(tester);
    }
  });

  testWidgets('分栏宽度写盘失败仍可微调且恢复后保留其它键', (tester) async {
    const preset = <String, Object?>{
      'autoRealtime': true,
      'audioProfile': 'far',
      'autoDeleteDeviceRecordings': true,
      'listPaneWidth': 360,
    };
    await _writeSettings(tester, preset);
    final c = _HandleController()
      ..addLocal(
        fileId: 1783917052,
        path: _path,
        title: '最近会议',
        text: '最近会议文字稿',
      );
    addTearDown(c.dispose);
    await _pumpShell(tester, c);
    try {
      await _waitUntil(
        tester,
        () => (_listWidth(tester) - 360).abs() < 0.5,
        reason: 'saved 360 pane width restored',
      );
      final handle = find.byKey(_handleKey);
      await tester.tap(handle);
      await tester.pump();
      expect(_handleFocus(tester).hasFocus, isTrue);
      await settleSettingsWrites(tester);

      // A directory at the settings path makes the strict update fail; the
      // handle must still step visually and swallow the error.
      await tester.runAsync(() async {
        await _deleteSettingsArtifacts();
        await Directory(_settingsFile.path).create(recursive: true);
      });
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(_listWidth(tester), closeTo(368, 0.5));
      await settleSettingsWrites(tester);
      expect(tester.takeException(), isNull);
      expect(_ringFocused(tester), isTrue, reason: 'handle stays interactive');

      // Restore the original file; the next step writes 376 and preserves
      // every other stored key.
      await tester.runAsync(() async {
        final type = await FileSystemEntity.type(
          _settingsFile.path,
          followLinks: false,
        );
        if (type == FileSystemEntityType.directory) {
          await Directory(_settingsFile.path).delete(recursive: true);
        }
        await _settingsFile.parent.create(recursive: true);
        await _settingsFile.writeAsString(jsonEncode(preset));
      });
      await tester.tap(handle);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(_listWidth(tester), closeTo(376, 0.5));
      await settleSettingsWrites(tester);
      await tester.pump();
      expect(await _readSettings(tester), <String, dynamic>{
        'autoRealtime': true,
        'audioProfile': 'far',
        'autoDeleteDeviceRecordings': true,
        'listPaneWidth': 376.0,
      });
      expect(tester.takeException(), isNull);
    } finally {
      await _unmount(tester);
      await _ensureSettingsPathNotDirectory(tester);
      await settleAndReanchorSettingsWrites(tester);
    }
  });
}
