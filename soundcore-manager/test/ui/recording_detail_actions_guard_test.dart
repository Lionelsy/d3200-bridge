// Recording detail action guards.
//
// Covers the unconditional in-flight delete guard on the detail menu and the
// speaker-rename validation, failure notice and success arguments.

import 'dart:async';

import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/settings_surface_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  Future<void> pumpDetail(
    WidgetTester tester,
    _GuardController controller,
    RecordingReference reference,
  ) async {
    tester.view.physicalSize = const Size(700, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
        child: MaterialApp(
          theme: AppTheme.light,
          home: Scaffold(
            body: RecordingDetailScreen(reference: reference, embedded: true),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder menuItemFinder(String label) => find.ancestor(
    of: find.text(label),
    matching: find.byWidgetPredicate(
      (widget) => widget is PopupMenuItem<String>,
    ),
  );

  bool menuItemEnabled(WidgetTester tester, String label) {
    final finder = menuItemFinder(label);
    expect(finder, findsOneWidget, reason: 'menu item "$label" must render');
    return tester.widget<PopupMenuItem<String>>(finder).enabled;
  }

  Finder snackBarText(String text) => find.descendant(
    of: find.byType(SnackBar),
    matching: find.text(text),
  );

  Future<void> dismissSnackBar(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  }

  testWidgets('in-flight delete disables menu item unconditionally', (
    tester,
  ) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _GuardController()
      ..exportedPaths.add(path)
      ..deleteGate = Completer<void>();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '删除中',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pumpDetail(tester, c, reference);

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除…'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('recording-detail-delete-confirm')),
    );
    await tester.pumpAndSettle();
    expect(c.deleteCalls.length, 1);

    // The delete is still in flight: reopen the menu and prove the item is
    // rendered disabled, without any conditional skip.
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(menuItemFinder('删除…'), findsOneWidget);
    expect(
      menuItemEnabled(tester, '删除…'),
      isFalse,
      reason: '删除进行中时「删除…」菜单项必须禁用（deleteReady && !_deleting）',
    );

    await tester.tap(find.text('删除…'));
    await tester.pumpAndSettle();
    expect(
      find.byType(AlertDialog),
      findsNothing,
      reason: 'the in-flight delete guard ignores a second request',
    );
    expect(c.deleteCalls.length, 1);
    expect(
      find.text('删除…'),
      findsOneWidget,
      reason: 'a disabled menu item does not dismiss the menu',
    );

    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();
    expect(find.text('删除…'), findsNothing);

    c.deleteGate!.complete();
    await tester.pumpAndSettle();

    expect(c.deleteCalls.length, 1);
    expect(c.deleteCalls.single, [path]);
    expect(c.exportedPaths, isNot(contains(path)));
    expect(snackBarText('已删除 1 个录音'), findsOneWidget);
    expect(find.byType(RecordingDetailScreen), findsOneWidget);
    expect(tester.takeException(), isNull);

    await dismissSnackBar(tester);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('speaker rename validation, failure notice and success arguments', (
    tester,
  ) async {
    const path = '/tmp/1783917051_说话人.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    const transcript = '说话人 1：第一句话\n说话人 2：第二句话';
    final c = _GuardController()..exportedPaths.add(path);
    c.transcriptsByPath[path] = transcript;
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '说话人',
      text: transcript,
    );
    addTearDown(c.dispose);
    await pumpDetail(tester, c, reference);

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('说话人姓名'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('说话人 1'));
    await tester.pumpAndSettle();
    expect(find.text('重命名说话人'), findsOneWidget);

    // An empty name is rejected inline; the dialog stays open and the
    // controller is never called.
    await tester.enterText(
      find.byKey(const ValueKey('speaker-name-input')),
      '',
    );
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(
      find.text('重命名说话人'),
      findsOneWidget,
      reason: 'empty names keep the dialog open',
    );
    expect(find.text('请输入说话人姓名'), findsOneWidget);
    expect(c.renameCalls, isEmpty);

    // A controller failure surfaces the retry notice and leaves the stored
    // transcript and speaker label untouched.
    c.renameThrows = true;
    await tester.enterText(
      find.byKey(const ValueKey('speaker-name-input')),
      '张三：',
    );
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(c.renameCalls.single, (path, '1', '张三'));
    expect(snackBarText('无法保存姓名，请重试'), findsOneWidget);
    expect(find.textContaining('说话人 1：第一句话'), findsOneWidget);
    expect(c.transcriptSpeakersForPath(path).first.displayLabel, '说话人 1');

    await dismissSnackBar(tester);
    expect(find.text('无法保存姓名，请重试'), findsNothing);

    // A successful save passes the trimmed alias and records it for the
    // speaker id.
    c.renameThrows = false;
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('说话人姓名'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('说话人 1'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('speaker-name-input')),
      '李四：',
    );
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(c.renameCalls.last, (path, '1', '李四'));
    expect(c.speakerAliasesByPath[path]?['1'], '李四');
    expect(find.text('重命名说话人'), findsNothing);
    expect(find.byKey(const ValueKey('speaker-name-input')), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

class _GuardController extends RecorderController {
  _GuardController() : super(loadPersistedState: false);

  final Map<String, RecordingViewData> views = <String, RecordingViewData>{};

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);

  final List<List<String>> deleteCalls = <List<String>>[];
  Completer<void>? deleteGate;

  @override
  Future<({int deleted, List<String> failed})> deleteLocalExports(
    Iterable<String> paths,
  ) async {
    final requested = paths.toList(growable: false);
    deleteCalls.add(requested);
    final gate = deleteGate;
    if (gate != null) await gate.future;
    exportedPaths.removeWhere(requested.contains);
    notifyListeners();
    return (deleted: requested.length, failed: const <String>[]);
  }

  final List<(String, String, String)> renameCalls = <(String, String, String)>[];
  bool renameThrows = false;

  @override
  Future<void> renameTranscriptSpeaker(
    String path,
    String speakerId,
    String value,
  ) async {
    renameCalls.add((path, speakerId, value));
    if (renameThrows) throw StateError('rename failed');
    speakerAliasesByPath.putIfAbsent(path, () => <String, String>{})[speakerId] =
        value;
    notifyListeners();
  }
}
