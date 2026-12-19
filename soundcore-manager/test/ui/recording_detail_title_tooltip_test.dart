// The recording detail screen shows the recording title in three places —
// the embedded pane header, the narrow-window AppBar and the live hero — all
// as `maxLines: 1` + `TextOverflow.ellipsis`. At large text scale and narrow
// widths the long Chinese title is truncated, so each place must expose the
// complete title through a Tooltip. On top of that, the live hero must keep a
// readable title prefix beside the elapsed clock instead of squeezing it to
// 72 pt at 480 pt / 2x.

import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import '../support/settings_surface_isolation.dart';

class _DetailController extends RecorderController {
  _DetailController() : super(loadPersistedState: false);
  final views = <String, RecordingViewData>{};
  Duration? elapsedValue;

  @override
  Duration? get activeTakeElapsed => elapsedValue;

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);

  @override
  Duration? localDurationForPath(String path) => null;
}

Future<void> _pump(
  WidgetTester tester,
  RecorderController controller,
  Widget child, {
  Size size = const Size(390, 844),
  double scale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider.value(
      value: controller,
      child: MaterialApp(
        theme: AppTheme.light,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: child,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _pumpPushed(
  WidgetTester tester,
  RecorderController controller,
  Widget detail, {
  Size size = const Size(390, 844),
  double scale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider.value(
      value: controller,
      child: MaterialApp(
        theme: AppTheme.light,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: const Scaffold(body: SizedBox.expand()),
      ),
    ),
  );
  final navigator = tester.state<NavigatorState>(find.byType(Navigator));
  navigator.push(MaterialPageRoute<void>(builder: (_) => detail));
  await tester.pumpAndSettle();
}

/// Reads the Tooltip wrapping [title] (if any) and returns its message.
String? _titleTooltipMessage(WidgetTester tester, String title) {
  final textFinder = find.text(title);
  expect(textFinder, findsOneWidget, reason: 'title text must be rendered');
  final tooltipFinder = find.ancestor(
    of: textFinder,
    matching: find.byType(Tooltip),
  );
  if (tooltipFinder.evaluate().isEmpty) return null;
  expect(tooltipFinder, findsOneWidget);
  return tester.widget<Tooltip>(tooltipFinder).message;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  const longTitle =
      '1783917051_这是一段非常长的中文录音文件名用于检查窄窗放大字号下的标题省略与完整名称提示.wav';

  testWidgets('embedded header exposes the full truncated title via Tooltip', (
    tester,
  ) async {
    const reference = RecordingReference(
      fileId: 1783917051,
      path: '/tmp/1783917051.wav',
    );
    final c = _DetailController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: '/tmp/1783917051.wav',
      title: longTitle,
      text: '文字稿内容',
    );
    addTearDown(c.dispose);
    await _pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(320, 740),
      scale: 2.0,
    );

    final paragraph = tester.renderObject<RenderParagraph>(
      find.text(longTitle),
    );
    final truncated = paragraph.didExceedMaxLines;
    final tooltipMessage = _titleTooltipMessage(tester, longTitle);
    expect(tester.takeException(), isNull);

    expect(
      truncated,
      isTrue,
      reason: 'fixture: the long title must overflow at 320 pt / 2x',
    );
    expect(
      tooltipMessage,
      longTitle,
      reason:
          'a truncated embedded-header title must be wrapped in a Tooltip '
          'showing the complete recording title',
    );
  });

  testWidgets('narrow AppBar exposes the full truncated title via Tooltip', (
    tester,
  ) async {
    const reference = RecordingReference(
      fileId: 1783917051,
      path: '/tmp/1783917051.wav',
    );
    final c = _DetailController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: '/tmp/1783917051.wav',
      title: longTitle,
      text: '文字稿内容',
    );
    addTearDown(c.dispose);
    await _pumpPushed(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
      size: const Size(320, 740),
      scale: 2.0,
    );

    final paragraph = tester.renderObject<RenderParagraph>(
      find.text(longTitle),
    );
    final truncated = paragraph.didExceedMaxLines;
    final tooltipMessage = _titleTooltipMessage(tester, longTitle);
    expect(tester.takeException(), isNull);

    expect(
      truncated,
      isTrue,
      reason: 'fixture: the long title must overflow in the 320 pt AppBar',
    );
    expect(
      tooltipMessage,
      longTitle,
      reason:
          'a truncated narrow AppBar title must be wrapped in a Tooltip '
          'showing the complete recording title',
    );
  });

  testWidgets('live hero exposes the full truncated title via Tooltip at '
      '480 pt / 2x', (tester) async {
    const reference = RecordingReference(sessionId: 'live-hero-title-tooltip');
    final c = _DetailController()
      ..connected = true
      ..recording = true
      ..elapsedValue = const Duration(hours: 1, minutes: 2, seconds: 3);
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: longTitle,
      text: '实时文字',
      live: true,
    );
    addTearDown(c.dispose);
    await _pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(480, 700),
      scale: 2.0,
    );

    final titleFinder = find.text(longTitle);
    expect(titleFinder, findsOneWidget);
    final truncated = tester
        .renderObject<RenderParagraph>(titleFinder)
        .didExceedMaxLines;
    final tooltipMessage = _titleTooltipMessage(tester, longTitle);
    final exception = tester.takeException();
    // Dispose the live hero so its 1 Hz leaf timer is cancelled before the
    // assertions (a failure must not leave a pending timer behind).
    await tester.pumpWidget(const SizedBox.shrink());

    expect(exception, isNull);
    expect(
      truncated,
      isTrue,
      reason: 'fixture: the long title must overflow in the 480 pt hero',
    );
    expect(
      tooltipMessage,
      longTitle,
      reason:
          'the truncated live-hero title must be wrapped in a Tooltip '
          'showing the complete recording title',
    );
  });

  testWidgets('live hero keeps a readable title width beside the elapsed '
      'clock at 480 pt / 2x', (tester) async {
    const reference = RecordingReference(sessionId: 'live-hero-title-width');
    final c = _DetailController()
      ..connected = true
      ..recording = true
      ..elapsedValue = const Duration(hours: 1, minutes: 2, seconds: 3);
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: longTitle,
      text: '实时文字',
      live: true,
    );
    addTearDown(c.dispose);
    await _pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(480, 700),
      scale: 2.0,
    );

    final titleFinder = find.text(longTitle);
    expect(titleFinder, findsOneWidget);
    final titleWidth = tester.getSize(titleFinder).width;
    final timerFinder = find.byKey(
      const ValueKey('recording-detail-live-timer'),
    );
    final timerPresent = timerFinder.evaluate().isNotEmpty;
    final exception = tester.takeException();
    await tester.pumpWidget(const SizedBox.shrink());

    expect(exception, isNull);
    expect(
      timerPresent,
      isTrue,
      reason: 'the live elapsed clock must stay visible in the hero',
    );
    // At 2x the 15 pt hero title renders at 30 pt per CJK glyph. Four full
    // glyphs (120 pt) is the minimum readable prefix this regression requires.
    expect(
      titleWidth,
      greaterThanOrEqualTo(120.0),
      reason:
          'the live hero must not squeeze the title to 72 pt while the '
          'timer claims the rest of the row',
    );
  });
}
