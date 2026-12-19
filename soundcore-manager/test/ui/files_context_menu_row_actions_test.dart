// Local row context-menu delete and play actions.
//
// Covers the single-row delete confirmation execution (success, failure and
// retry) plus the play-failure SnackBar raised from the row context menu.

import 'dart:async';

import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/settings_surface_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  Finder row(String path) => find.byKey(ValueKey('recording-row-$path'));

  Future<void> pumpFiles(
    WidgetTester tester,
    RecorderController controller,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
        child: MaterialApp(
          key: UniqueKey(),
          theme: AppTheme.light,
          home: const Scaffold(body: FilesBody()),
        ),
      ),
    );
    await tester.pump();
  }

  /// macOS right-click (Control-click uses the same secondary gesture).
  Future<void> openRowMenu(WidgetTester tester, Finder target) async {
    await tester.tap(target, buttons: kSecondaryButton);
    await tester.pumpAndSettle();
  }

  Finder confirmDeleteButton() => find.descendant(
    of: find.byType(AlertDialog),
    matching: find.widgetWithText(TextButton, '删除'),
  );

  Future<void> confirmSingleRowDelete(
    WidgetTester tester,
    String path,
  ) async {
    await openRowMenu(tester, row(path));
    await tester.tap(find.byKey(ValueKey('local-row-menu-$path-delete')));
    await tester.pumpAndSettle();
    await tester.tap(confirmDeleteButton());
    await tester.pumpAndSettle();
  }

  Finder snackBarText(String text) => find.descendant(
    of: find.byType(SnackBar),
    matching: find.text(text),
  );

  Future<void> dismissSnackBar(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'local row context-menu delete removes the row and reports success',
    (tester) async {
      const path = '/tmp/1783917051_Alpha.wav';
      final c = _RowActionsController()..exportedPaths = [path];
      addTearDown(c.dispose);
      await pumpFiles(tester, c);

      await openRowMenu(tester, row(path));
      await tester.tap(find.byKey(ValueKey('local-row-menu-$path-delete')));
      await tester.pumpAndSettle();

      expect(find.text('删除这个本地录音？'), findsOneWidget);
      expect(
        find.text(
          '将永久删除这个本地录音，以及对应的文字稿/说话人姓名/翻译；'
          '同一录音的 .wav/.opus/.ogg/.opus.bin 副本会一并删除。此操作无法撤销。',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('所选的'), findsNothing);

      await tester.tap(confirmDeleteButton());
      await tester.pumpAndSettle();

      expect(c.deleteCalls.single, [path]);
      expect(row(path), findsNothing);
      expect(snackBarText('已删除 1 个录音'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('recording-selection-toolbar')),
        findsNothing,
      );
      expect(c.selecting, isFalse);
      expect(tester.takeException(), isNull);

      await dismissSnackBar(tester);
      expect(find.byType(SnackBar), findsNothing);
    },
  );

  testWidgets('failed single-row delete keeps the row and retries', (
    tester,
  ) async {
    const path = '/tmp/1783917051_Beta.wav';
    for (final mode in ['failed-list', 'path-kept']) {
      final c = _RowActionsController()
        ..exportedPaths = [path]
        ..deleteShouldFail = mode == 'failed-list'
        ..deleteLeavesPath = mode == 'path-kept';
      addTearDown(c.dispose);
      await pumpFiles(tester, c);

      await confirmSingleRowDelete(tester, path);

      expect(snackBarText('删除失败，请重试'), findsOneWidget, reason: mode);
      expect(row(path), findsOneWidget, reason: mode);
      expect(c.deleteCalls, [
        [path],
      ], reason: mode);
      expect(
        find.byKey(const ValueKey('recording-selection-toolbar')),
        findsNothing,
        reason: mode,
      );
      expect(c.selecting, isFalse, reason: mode);
      expect(tester.takeException(), isNull, reason: mode);

      // Clear the failure and retry the same row from its menu.
      c
        ..deleteShouldFail = false
        ..deleteLeavesPath = false;
      await confirmSingleRowDelete(tester, path);

      expect(c.deleteCalls.length, 2, reason: mode);
      expect(c.deleteCalls.last, [path], reason: mode);
      expect(row(path), findsNothing, reason: mode);
      expect(snackBarText('已删除 1 个录音'), findsOneWidget, reason: mode);
      expect(snackBarText('删除失败，请重试'), findsNothing, reason: mode);
      expect(tester.takeException(), isNull, reason: mode);

      await dismissSnackBar(tester);
      expect(find.byType(SnackBar), findsNothing, reason: mode);
    }
  });

  testWidgets('context-menu play failure shows new error only', (tester) async {
    const path = '/tmp/1783917051_Play.wav';
    const message = '无法播放：录音文件不存在';
    final c = _RowActionsController()
      ..exportedPaths = [path]
      ..playError = message;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    await openRowMenu(tester, row(path));
    await tester.tap(find.byKey(ValueKey('local-row-menu-$path-play')));
    await tester.pumpAndSettle();

    expect(c.playCalls, [path]);
    expect(snackBarText(message), findsOneWidget);
    expect(row(path), findsOneWidget);

    // Let the error SnackBar expire before replaying with the same error.
    await dismissSnackBar(tester);
    expect(snackBarText(message), findsNothing);

    c.playChangesError = false;
    await openRowMenu(tester, row(path));
    await tester.tap(find.byKey(ValueKey('local-row-menu-$path-play')));
    await tester.pumpAndSettle();

    expect(c.playCalls.length, 2);
    expect(find.byType(SnackBar), findsNothing);
    expect(row(path), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

class _RowActionsController extends RecorderController {
  _RowActionsController() : super(loadPersistedState: false);

  final List<List<String>> deleteCalls = <List<String>>[];
  bool deleteShouldFail = false;
  bool deleteLeavesPath = false;
  Completer<void>? deleteGate;

  @override
  Future<({int deleted, List<String> failed})> deleteLocalExports(
    Iterable<String> paths,
  ) async {
    final requested = paths.toList(growable: false);
    deleteCalls.add(requested);
    final gate = deleteGate;
    if (gate != null) await gate.future;
    if (deleteShouldFail) {
      return (deleted: 0, failed: requested);
    }
    if (deleteLeavesPath) {
      return (deleted: 0, failed: const <String>[]);
    }
    exportedPaths.removeWhere(requested.contains);
    notifyListeners();
    return (deleted: requested.length, failed: const <String>[]);
  }

  final List<String> playCalls = <String>[];
  String? playError;
  bool playChangesError = true;

  @override
  Future<void> playExported(String path, {int? fileId}) async {
    playCalls.add(path);
    if (!playChangesError || playError == null) return;
    errorMessage = playError;
    playingPath = null;
    isPlaying = false;
    notifyListeners();
  }
}
