// Cross-panel keyboard focus conflicts around the embedded recording detail.
//
// The embedded detail owns Space / Left / Right once focus is inside its own
// scope. Focus in the library search field, the workbench split handle or an
// open row context menu must never leak those keys into playback or seeking,
// while explicitly focusing the detail pane keeps the shortcuts working.

import 'dart:io';

import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/settings_surface_isolation.dart';
import '../support/settings_write_settle.dart';

const _searchKey = ValueKey('local-recording-search');
const _handleKey = ValueKey('workbench-pane-handle');
const _listPaneKey = ValueKey('workbench-list-pane');
const _path = '/tmp/1783917051_访谈记录.opus';
const _fileId = 1783917051;
const _reference = RecordingReference(fileId: _fileId, path: _path);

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

class _FocusConflictController extends RecorderController {
  _FocusConflictController() : super(loadPersistedState: false);

  final views = <String, RecordingViewData>{};
  final playCalls = <String>[];
  final playFileIds = <int?>[];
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
    playFileIds.add(fileId);
    playingPath = path;
    isPlaying = true;
    position = const Duration(seconds: 10);
    duration = const Duration(seconds: 60);
    notifyListeners();
  }

  @override
  Future<void> seekBy(Duration delta) async {
    seeks.add(delta);
  }
}

Future<void> _pumpShell(
  WidgetTester tester,
  RecorderController controller,
) async {
  tester.view.physicalSize = const Size(1180, 760);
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

bool _focusInEditable() {
  final focusContext = FocusManager.instance.primaryFocus?.context;
  if (focusContext == null) return false;
  if (focusContext.widget is EditableText) return true;
  var found = false;
  focusContext.visitAncestorElements((element) {
    if (element.widget is EditableText) {
      found = true;
      return false;
    }
    return true;
  });
  return found;
}

FocusNode _detailFocus(WidgetTester tester) => Focus.of(
  tester.element(find.byKey(ValueKey('recording-detail-${_reference.key}'))),
);

FocusNode _handleFocus(WidgetTester tester) =>
    Focus.of(tester.element(find.byKey(_handleKey)));

Finder _handleRing() => find.ancestor(
  of: find.byKey(_handleKey),
  matching: find.byType(AppFocusRing),
);

double _listWidth(WidgetTester tester) =>
    tester.getSize(find.byKey(_listPaneKey)).width;

Finder _row(String path) => find.byKey(ValueKey('recording-row-$path'));

Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_detail_focus_conflict_');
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

  tearDown(() {
    clearSettingsSurfaceIsolation();
  });

  testWidgets('搜索框焦点不触发内嵌详情快捷键', (tester) async {
    final c = _FocusConflictController()
      ..addLocal(
        fileId: _fileId,
        path: _path,
        title: '会议',
        text: '会议文字稿',
      );
    addTearDown(c.dispose);
    await _pumpShell(tester, c);

    final search = find.byKey(_searchKey);
    expect(search, findsOneWidget);
    await tester.tap(search);
    await tester.pump();
    const typed = '会议 记录';
    await tester.enterText(search, typed);
    await tester.pump();
    expect(tester.widget<TextField>(search).controller!.text, typed);

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();

    final field = tester.widget<TextField>(search);
    expect(field.controller!.text, typed, reason: 'typing field text stays intact');
    expect(field.focusNode!.hasFocus, isTrue, reason: 'focus stays on the search field');
    expect(_focusInEditable(), isTrue);
    expect(c.playCalls, isEmpty, reason: 'search Space must not play the detail');
    expect(c.seeks, isEmpty, reason: 'search arrows must not seek the detail');

    // Positive control: once focus moves into the detail pane scope the
    // shared Space / Left shortcuts work again.
    _detailFocus(tester).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(c.playCalls, [_path]);
    expect(c.playFileIds, [_fileId]);
    expect(c.playingPath, _path);
    expect(c.seeks, isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(c.seeks, const [Duration(seconds: -5)]);
    expect(tester.takeException(), isNull);
    await _unmount(tester);
  });

  testWidgets('分栏把手与右键菜单不把按键泄漏到内嵌详情', (tester) async {
    final c = _FocusConflictController()
      ..addLocal(
        fileId: _fileId,
        path: _path,
        title: '会议',
        text: '会议文字稿',
      );
    addTearDown(c.dispose);
    await _pumpShell(tester, c);
    try {
      final handle = find.byKey(_handleKey);
      expect(handle, findsOneWidget);
      expect(_focusInEditable(), isFalse);

      await tester.tap(handle);
      await tester.pump();
      expect(_handleFocus(tester).hasFocus, isTrue);
      expect(tester.widget<AppFocusRing>(_handleRing()).focused, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(_listWidth(tester), closeTo(328, 0.5));
      expect(c.playCalls, isEmpty);
      expect(c.seeks, isEmpty);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(_listWidth(tester), closeTo(320, 0.5));
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(_listWidth(tester), closeTo(320, 0.5));
      expect(c.playCalls, isEmpty, reason: 'Space on the handle must not play');
      expect(c.seeks, isEmpty);

      // Seed a loaded track, then move focus into the detail pane: the
      // arrow seek and Space play still work and leave the pane width alone.
      c
        ..playingPath = _path
        ..duration = const Duration(seconds: 60)
        ..position = const Duration(seconds: 10);
      await tester.pump();
      _detailFocus(tester).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(c.seeks, const [Duration(seconds: -5)]);
      expect(_listWidth(tester), closeTo(320, 0.5));
      expect(c.playCalls, isEmpty);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(c.playCalls, [_path]);
      expect(_listWidth(tester), closeTo(320, 0.5));
      expect(tester.widget<AppFocusRing>(_handleRing()).focused, isFalse);

      // The row context menu owns its own popup route. Its keys must not
      // start playback or seek the (still loaded) detail track.
      final playsBeforeMenu = c.playCalls.length;
      final seeksBeforeMenu = c.seeks.length;
      await tester.tap(_row(_path), buttons: kSecondaryButton);
      await tester.pumpAndSettle();
      final menuPlay = find.byKey(ValueKey('local-row-menu-$_path-play'));
      expect(menuPlay, findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(
        c.playCalls.length,
        playsBeforeMenu,
        reason: 'context menu keys must not trigger detail playback',
      );
      expect(
        c.seeks.length,
        seeksBeforeMenu,
        reason: 'context menu keys must not seek the detail track',
      );
      expect(menuPlay, findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(menuPlay, findsNothing);

      // Escape/close returns keyboard control; focusing the detail again
      // restores the positive Space shortcut.
      _detailFocus(tester).requestFocus();
      await tester.pump();
      final playsAfterMenu = c.playCalls.length;
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(c.playCalls.length, playsAfterMenu + 1);
      expect(c.playCalls.last, _path);
      expect(tester.takeException(), isNull);
    } finally {
      await _unmount(tester);
      await settleAndReanchorSettingsWrites(tester);
    }
  });
}
