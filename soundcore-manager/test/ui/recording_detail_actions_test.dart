import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

/// Detail-page menu actions that need a platform seam: reveal in Finder and
/// the destructive delete confirmation. The filesystem and Finder are never
/// touched; the reveal callback is injected.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const path = '/tmp/1783917051_访谈记录.opus';
  const reference = RecordingReference(fileId: 1783917051, path: path);

  Future<void> pumpDetail(
    WidgetTester tester,
    RecorderController controller,
    Widget child, {
    Size size = const Size(390, 844),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
        child: MaterialApp(theme: AppTheme.light, home: child),
      ),
    );
    await tester.pumpAndSettle();
  }

  bool menuItemEnabled(WidgetTester tester, String label) => tester
      .widget<PopupMenuItem<String>>(
        find.ancestor(
          of: find.text(label),
          matching: find.byWidgetPredicate(
            (widget) => widget is PopupMenuItem<String>,
          ),
        ),
      )
      .enabled;

  testWidgets(
    'more menu reveals the local file through the injected callback',
    (tester) async {
      final c = _ActionsController();
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        path: path,
        title: '菜单动作',
        text: '文字稿',
      );
      addTearDown(c.dispose);
      final revealed = <String>[];
      await pumpDetail(
        tester,
        c,
        RecordingDetailScreen(
          reference: reference,
          revealInFinder: (value) async => revealed.add(value),
        ),
      );

      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      expect(menuItemEnabled(tester, '在 Finder 中显示'), isTrue);
      await tester.tap(find.text('在 Finder 中显示'));
      await tester.pumpAndSettle();

      expect(revealed, [path]);
      expect(find.text('在 Finder 中显示'), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('embedded pane header also reveals the local file', (
    tester,
  ) async {
    final c = _ActionsController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '内嵌菜单动作',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    final revealed = <String>[];
    await pumpDetail(
      tester,
      c,
      Scaffold(
        body: RecordingDetailScreen(
          reference: reference,
          embedded: true,
          revealInFinder: (value) async => revealed.add(value),
        ),
      ),
      size: const Size(700, 600),
    );

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('在 Finder 中显示'));
    await tester.pumpAndSettle();

    expect(revealed, [path]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Finder reveal is disabled and never invoked without a path', (
    tester,
  ) async {
    const deviceOnly = RecordingReference(fileId: 1783917051);
    final c = _ActionsController();
    c.views[deviceOnly.key] = const RecordingViewData(
      reference: deviceOnly,
      title: '设备端录音',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    final revealed = <String>[];
    await pumpDetail(
      tester,
      c,
      RecordingDetailScreen(
        reference: deviceOnly,
        revealInFinder: (value) async => revealed.add(value),
      ),
    );

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(menuItemEnabled(tester, '在 Finder 中显示'), isFalse);
    expect(menuItemEnabled(tester, '删除…'), isFalse);
    await tester.tap(find.text('在 Finder 中显示'));
    await tester.pumpAndSettle();

    expect(revealed, isEmpty);
    expect(
      find.text('在 Finder 中显示'),
      findsOneWidget,
      reason: 'a disabled item stays open',
    );
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}

class _ActionsController extends RecorderController {
  _ActionsController() : super(loadPersistedState: false);

  final views = <String, RecordingViewData>{};

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);

  @override
  bool get asrConfigured => false;

  @override
  Duration? localDurationForPath(String path) => null;

  @override
  bool get deviceTakeMayBeOpen => false;

  @override
  RecordingReference? get currentRecordingReference => null;
}
