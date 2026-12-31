import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:anker_recorder/audio/live_level_meter.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/transcription_engine_service.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/legacy_stt_provider.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/recording_presentation.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/ui/widgets/live_level_bars.dart';
import 'package:anker_recorder/ui/widgets/inline_player.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import '../support/device_take_authority.dart';
import '../support/settings_surface_isolation.dart';

import 'app_icon_finder.dart';

/// PCM16 little-endian bytes for [count] identical [amplitude] samples.
Uint8List _constPcm(int count, int amplitude) {
  final data = ByteData(count * 2);
  for (var i = 0; i < count; i++) {
    data.setInt16(i * 2, amplitude, Endian.little);
  }
  return data.buffer.asUint8List();
}

LiveLevelPainter _heroPainter(WidgetTester tester, Finder hero) {
  final plot = find.descendant(of:hero,matching:find.byKey(const ValueKey('live-level-history')));
  expect(plot, findsOneWidget);
  expect(find.descendant(of:hero, matching:find.byType(LiveLevelBars)),findsNothing);
  return tester.widget<CustomPaint>(plot).painter! as LiveLevelPainter;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);
  const previewDirectory = String.fromEnvironment('RECORDING_PREVIEW_DIR');
  final previewBoundary = GlobalKey();
  Future<void> savePreview(WidgetTester tester, String name) async {
    if (previewDirectory.isEmpty) return;
    await tester.runAsync(() async {
      final boundary =
          previewBoundary.currentContext!.findRenderObject()
              as RenderRepaintBoundary;
      final image = await boundary.toImage(pixelRatio: 1);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await Directory(previewDirectory).create(recursive: true);
      await File('$previewDirectory/$name.png')
          .writeAsBytes(bytes!.buffer.asUint8List());
      image.dispose();
    });
  }

  setUpAll(() async {
    if (previewDirectory.isEmpty) return;
    const fontPath = String.fromEnvironment(
      'RECORDING_PREVIEW_FONT',
      defaultValue: '/System/Library/Fonts/STHeiti Light.ttc',
    );
    for (final family in ['RecordingPreview', 'Roboto', 'Ahem']) {
      final loader = FontLoader(family);
      loader.addFont(
        File(fontPath)
            .readAsBytes()
            .then((bytes) => ByteData.sublistView(bytes)),
      );
      await loader.load();
    }
    final icons = FontLoader('MaterialIcons');
    icons.addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
    await icons.load();
  });
  Future<void> pump(
    WidgetTester tester,
    RecorderController controller,
    Widget child, {
    Size size = const Size(390, 844),
    double scale = 1,
    EdgeInsets safeInsets = EdgeInsets.zero,
    // The live hero breathes while recording; tests that exercise motion pass
    // disableAnimations: false explicitly. Default to reduced motion so fixed
    // pumpAndSettle helpers stay deterministic.
    bool disableAnimations = true,
    bool settle = true,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: controller,
        child: MaterialApp(
          theme: previewDirectory.isEmpty
              ? AppTheme.light
              : AppTheme.light.copyWith(
                  textTheme: AppTheme.light.textTheme.apply(
                    fontFamily: 'RecordingPreview',
                  ),
                  primaryTextTheme: AppTheme.light.primaryTextTheme.apply(
                    fontFamily: 'RecordingPreview',
                  ),
                ),
          builder: (context, child) => RepaintBoundary(
            key: previewBoundary,
            child: MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: TextScaler.linear(scale),
                padding: safeInsets,
                viewPadding: safeInsets,
                disableAnimations: disableAnimations,
              ),
              child: child!,
            ),
          ),
          home: child,
        ),
      ),
    );
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      await tester.pump();
    }
  }

  /// Pushes [detail] on top of a host route so the detail owns a canPop
  /// [ModalRoute], i.e. the narrow-window push form with a back affordance.
  Future<void> pumpPushedDetail(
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
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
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

  Finder readerScroll(String key) => find
      .descendant(
        of: find.byKey(ValueKey(key)),
        matching: find.byType(Scrollable),
      )
      .first;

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

  /// The detail pane's own focus scope node. `Focus.of(reader)` would return
  /// the IndexedStack child's ExcludeFocus wrapper, which cannot take focus.
  FocusNode detailFocusFor(WidgetTester tester, RecordingReference reference) {
    return Focus.of(
      tester.element(
        find.byKey(ValueKey('recording-detail-${reference.key}')),
      ),
    );
  }

  testWidgets('embedded detail uses a 66 pt pane header without AppBar or back', (
    tester,
  ) async {
    const reference = RecordingReference(fileId: 99, path: '/tmp/99.wav');
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: '/tmp/99.wav',
      title: '内嵌录音',
      text: '内嵌详情的文字稿',
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
    );

    expect(
      find.byKey(ValueKey('recording-detail-${reference.key}')),
      findsOneWidget,
    );
    expect(find.byType(AppBar), findsNothing);
    expect(find.byType(BackButton), findsNothing);
    final header = find.byKey(const ValueKey('recording-detail-pane-header'));
    expect(header, findsOneWidget);
    expect(tester.getSize(header).height, 66);
    expect(find.byTooltip('分享录音'), findsOneWidget);
    expect(find.byTooltip('更多操作'), findsOneWidget);
    expect(find.byTooltip('复制原文'), findsOneWidget);
    expect(find.byType(InlinePlayer), findsOneWidget);
    expect(find.text('内嵌详情的文字稿'), findsOneWidget);
    // The pane header shares the 20 pt content edge (700 pt pane -> content
    // is 660 wide here) and the compact actions end on its right edge.
    expect(tester.getTopLeft(find.text('内嵌录音')).dx, closeTo(20, 0.5));
    expect(
      tester.getTopRight(find.byType(PopupMenuButton<String>)).dx,
      closeTo(680, 0.5),
      reason: 'the last pane-header action ends at the content column edge',
    );
    // 22 pt page title above the 11 pt meta line.
    final headerTitleStyle = tester
        .renderObject<RenderParagraph>(find.text('内嵌录音'))
        .text
        .style!;
    expect(headerTitleStyle.fontSize, AppType.pageTitle.fontSize);
    expect(headerTitleStyle.fontWeight, AppType.pageTitle.fontWeight);
    final headerMeta = find.textContaining('D3200');
    expect(headerMeta, findsOneWidget);
    final headerMetaStyle = tester.widget<Text>(headerMeta).style!;
    expect(headerMetaStyle.fontSize, AppType.meta.fontSize);
    expect(headerMetaStyle.fontWeight, AppType.meta.fontWeight);
    expect(headerMetaStyle.color, AppColors.textMuted);
    // Preview only: embedding must not start playback.
    expect(c.playingPath, isNull);
    expect(find.byTooltip('播放录音（空格）'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final scale in [1.3, 1.5, 2.0]) {
    testWidgets(
      'embedded detail header grows instead of overflowing at ${scale}x',
      (tester) async {
        const reference = RecordingReference(fileId: 99, path: '/tmp/99.wav');
        final c = _RecordingController();
        c.views[reference.key] = const RecordingViewData(
          reference: reference,
          path: '/tmp/99.wav',
          title: '一个足够长的内嵌录音标题',
          text: '内嵌详情的文字稿',
        );
        addTearDown(c.dispose);
        await pump(
          tester,
          c,
          const Scaffold(
            body: RecordingDetailScreen(reference: reference, embedded: true),
          ),
          size: const Size(700, 600),
          scale: scale,
        );

        final header = find.byKey(
          const ValueKey('recording-detail-pane-header'),
        );
        expect(header, findsOneWidget);
        expect(tester.getSize(header).height, greaterThanOrEqualTo(66));
        expect(find.byType(InlinePlayer), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('embedded live take uses the 174 pt hero and one control set', (
    tester,
  ) async {
    const reference = RecordingReference(sessionId: 'embedded-live');
    final c = _RecordingController()
      ..connected = true
      ..recording = true;
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '内嵌录音中',
      text: '实时文字',
      live: true,
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
    );

    final hero = find.byKey(const ValueKey('recording-detail-live-hero'));
    expect(hero, findsOneWidget);
    expect(
      tester.getSize(hero).height,
      greaterThanOrEqualTo(AppLayout.liveHeroHeight),
    );
    expect(
      find.byKey(const ValueKey('recording-detail-pane-header')),
      findsNothing,
    );
    expect(find.text('内嵌录音中'), findsOneWidget);
    expect(
      find.descendant(of: hero, matching: find.text('录音中')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: hero,
        matching: find.byKey(const ValueKey('pause-recording')),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: hero,
        matching: find.byKey(const ValueKey('stop-recording')),
      ),
      findsOneWidget,
    );
    // The hero owns the only transport: no bottom _LiveControls duplicate.
    expect(find.byKey(const ValueKey('pause-recording')), findsOneWidget);
    expect(find.byKey(const ValueKey('stop-recording')), findsOneWidget);
    expect(find.byKey(const ValueKey('resume-recording')), findsNothing);
    expect(find.byType(InlinePlayer), findsNothing);
    expect(find.text('实时文字'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('live hero bars follow liveInputLevel without a global notify', (
    tester,
  ) async {
    const reference = RecordingReference(sessionId: 'embedded-live-level');
    final c = _RecordingController()
      ..connected = true
      ..recording = true;
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '内嵌录音中',
      text: '实时文字',
      live: true,
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
      disableAnimations: false,
      settle: false,
    );
    await tester.pump();

    final hero = find.byKey(const ValueKey('recording-detail-live-hero'));
    final history = _heroPainter(tester, hero).history;
    for(var i=0;i<LiveLevelHistory.length;i++){
      expect(history.rmsDbAt(i),LiveLevel.floorDb);
    }

    var notifies = 0;
    c.addListener(() => notifies++);

    // 16384 / 32768 = -6.02 dBFS: above -48/-36/-24/-12, below -3.
    c.handleRealtimePcmForTesting(_constPcm(4800, 16384));
    await tester.pump();

    expect(_heroPainter(tester,hero).color, AppThemeColors.light.waveOnLiveHero);
    expect(history.rmsDbAt(79), closeTo(-6.02,.01));
    expect(history.rmsDbAt(78),LiveLevel.floorDb);
    expect(c.liveInputLevel.value.litBars, 4);
    expect(c.liveInputLevel.value.rmsDb,lessThan(-3));
    expect(
      notifies,
      0,
      reason:
          'a level window is a narrow signal; one notify would rebuild every '
          'context.watch<RecorderController>() subtree at 10 Hz',
    );
  });

  testWidgets('reduce motion keeps a static history in the live hero', (
    tester,
  ) async {
    const reference = RecordingReference(sessionId: 'embedded-live-reduced');
    final c = _RecordingController()
      ..connected = true
      ..recording = true;
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '内嵌录音中',
      text: '实时文字',
      live: true,
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
      disableAnimations: true,
    );

    final hero = find.byKey(const ValueKey('recording-detail-live-hero'));
    c.handleRealtimePcmForTesting(_constPcm(4800, 32767));
    await tester.pump();

    final history = _heroPainter(tester,hero).history;
    for(var i=0;i<LiveLevelHistory.length;i++){
      expect(history.rmsDbAt(i),LiveLevel.floorDb);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('live hero dot breathes while live and stops when paused', (
    tester,
  ) async {
    const reference = RecordingReference(sessionId: 'embedded-live-dot');
    final c = _RecordingController()
      ..connected = true
      ..recording = true;
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '呼吸红点',
      text: '实时文字',
      live: true,
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
      disableAnimations: false,
      settle: false,
    );
    await tester.pump();

    final dot = find.byKey(const ValueKey('recording-detail-live-dot'));
    expect(dot, findsOneWidget);
    final fadeFinder = find.byWidgetPredicate(
      (widget) => widget is FadeTransition && widget.child is ScaleTransition,
    );
    final scaleFinder = find.byWidgetPredicate(
      (widget) =>
          widget is ScaleTransition &&
          widget.child?.key == const ValueKey('recording-detail-live-dot'),
    );
    expect(fadeFinder, findsOneWidget);
    expect(scaleFinder, findsOneWidget);
    expect(
      tester.widget<Container>(dot).decoration,
      BoxDecoration(
        color: AppThemeColors.light.record,
        shape: BoxShape.circle,
      ),
    );
    final firstOpacity = tester.widget<FadeTransition>(fadeFinder).opacity.value;
    final firstScale = tester.widget<ScaleTransition>(scaleFinder).scale.value;
    await tester.pump(const Duration(milliseconds: 350));
    final nextOpacity = tester.widget<FadeTransition>(fadeFinder).opacity.value;
    final nextScale = tester.widget<ScaleTransition>(scaleFinder).scale.value;
    expect(nextOpacity, isNot(closeTo(firstOpacity, 1e-6)));
    expect(nextScale, isNot(closeTo(firstScale, 1e-6)));

    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '呼吸红点',
      text: '实时文字',
      paused: true,
    );
    c.recording = false;
    c.notifyListeners();
    await tester.pump();
    expect(
      find.byWidgetPredicate(
        (widget) => widget is FadeTransition && widget.child is ScaleTransition,
      ),
      findsNothing,
      reason: 'a paused take must not breathe',
    );
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is ScaleTransition &&
            widget.child?.key == const ValueKey('recording-detail-live-dot'),
      ),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('reduced motion renders a static live hero dot', (tester) async {
    const reference = RecordingReference(sessionId: 'embedded-live-dot-static');
    final c = _RecordingController()
      ..connected = true
      ..recording = true;
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '静态红点',
      text: '实时文字',
      live: true,
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
      disableAnimations: true,
    );

    final dot = find.byKey(const ValueKey('recording-detail-live-dot'));
    expect(dot, findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (widget) => widget is FadeTransition && widget.child is ScaleTransition,
      ),
      findsNothing,
    );
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is ScaleTransition &&
            widget.child?.key == const ValueKey('recording-detail-live-dot'),
      ),
      findsNothing,
    );
    expect(
      tester.widget<Container>(dot).decoration,
      BoxDecoration(
        color: AppThemeColors.light.record,
        shape: BoxShape.circle,
      ),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'an encrypted .opus.bin detail replaces the player with a notice',
    (tester) async {
      const path = '/tmp/1783917051_Raw.opus.bin';
      const reference = RecordingReference(fileId: 1783917051, path: path);
      final c = _RecordingController();
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        title: '加密录音',
        path: path,
        text: '',
      );
      addTearDown(c.dispose);
      await pump(tester, c, const RecordingDetailScreen(reference: reference));

      expect(
        find.byKey(const ValueKey('recording-detail-encrypted-raw')),
        findsOneWidget,
      );
      expect(find.text('加密未解密，不可播放 · 可在设备端重新下载'), findsOneWidget);
      // The ciphertext must never reach AVFoundation through the inline player.
      expect(find.byType(InlinePlayer), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('detail playback stays above the iPhone gesture safe area', (
    tester,
  ) async {
    const reference = RecordingReference(fileId: 100, path: '/tmp/100.wav');
    final c = _RecordingController()..exportedPaths = [reference.path!];
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: '/tmp/100.wav',
      title: '录音',
      text: 'Test recording',
    );
    addTearDown(c.dispose);
    const size = Size(393, 852);
    const safeInsets = EdgeInsets.only(top: 59, bottom: 34);
    await pump(tester, c, const AppShell(), size: size, safeInsets: safeInsets);
    await tester.tap(find.byKey(ValueKey('recording-row-${reference.path}')));
    await tester.pumpAndSettle();
    expect(
      tester.getBottomRight(find.byType(InlinePlayer)).dy,
      lessThanOrEqualTo(size.height - safeInsets.bottom),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'long live text follows until user scrolls up, then Latest resumes',
    (tester) async {
      final c = _RecordingController();
      addTearDown(c.dispose);
      final text = ValueNotifier(
        List.generate(
          100,
          (i) => 'Paragraph $i: a sentence with enough text to read.',
        ).join('\n'),
      );
      addTearDown(text.dispose);
      await pump(
        tester,
        c,
        Scaffold(
          body: ValueListenableBuilder<String>(
            valueListenable: text,
            builder: (_, value, _) => RecordingTextReader(
              key: const ValueKey('reader'),
              text: value,
              live: true,
            ),
          ),
        ),
      );
      final scroll = tester
          .state<ScrollableState>(readerScroll('reader'))
          .position;
      expect(scroll.extentAfter, lessThan(2));
      await tester.drag(
        find.byKey(const ValueKey('reader')),
        const Offset(0, 360),
      );
      await tester.pumpAndSettle();
      final previous = scroll.pixels;
      expect(find.text('最新内容'), findsOneWidget);
      text.value += '\nA new finalized paragraph';
      await tester.pumpAndSettle();
      expect(scroll.pixels, closeTo(previous, 1));
      await tester.tap(find.text('最新内容'));
      await tester.pumpAndSettle();
      expect(scroll.extentAfter, lessThan(2));
      expect(find.text('最新内容'), findsNothing);
    },
  );

  testWidgets('source and translation retain their own reading positions', (
    tester,
  ) async {
    const reference = RecordingReference(fileId: 100);
    final c = _RecordingController();
    c.views[reference.key] = RecordingViewData(
      reference: reference,
      title: 'Interview',
      path: '/tmp/100.wav',
      text: List.generate(90, (i) => 'Source paragraph $i').join('\n'),
      translation: RecordingTranslation(
        text: List.generate(90, (i) => '译文第 $i 段').join('\n'),
        sourceLanguage: 'en',
        targetLanguage: 'zh',
        provider: SttProvider.apple,
        sourceRevision: 1,
      ),
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));
    await tester.drag(
      find.byKey(const ValueKey('source-reader')),
      const Offset(0, -320),
    );
    await tester.pumpAndSettle();
    final sourcePosition = tester
        .state<ScrollableState>(readerScroll('source-reader'))
        .position
        .pixels;
    await tester.tap(find.text('译文'));
    await tester.pumpAndSettle();
    final translationScroll = tester
        .state<ScrollableState>(readerScroll('translation-reader'))
        .position;
    expect(translationScroll.pixels, 0);
    await tester.drag(
      find.byKey(const ValueKey('translation-reader')),
      const Offset(0, -150),
    );
    await tester.pumpAndSettle();
    final translatedPosition = translationScroll.pixels;
    await tester.tap(find.text('原文'));
    await tester.pumpAndSettle();
    expect(
      tester
          .state<ScrollableState>(readerScroll('source-reader'))
          .position
          .pixels,
      sourcePosition,
    );
    await tester.tap(find.text('译文'));
    await tester.pumpAndSettle();
    expect(translationScroll.pixels, translatedPosition);
  });

  testWidgets(
    'historical translation is read-only and copies the translated text',
    (tester) async {
      const reference = RecordingReference(fileId: 101);
      final c = _RecordingController();
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        title: 'Interview',
        path: '/tmp/101.wav',
        text: '原文内容',
        translation: RecordingTranslation(
          text: 'Translated content',
          sourceLanguage: 'zh',
          targetLanguage: 'en',
          provider: SttProvider.apple,
          sourceRevision: 1,
        ),
      );
      addTearDown(c.dispose);
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      await pump(tester, c, const RecordingDetailScreen(reference: reference));
      expect(find.text('译文'), findsOneWidget);
      await tester.tap(find.text('译文'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Translated content'), findsOneWidget);
      await tester.tap(find.byTooltip('复制译文'));
      await tester.pumpAndSettle();

      expect(copied, 'Translated content');
      expect(find.text('已复制译文'), findsOneWidget);
      // No transcription or translation entry points survive.
      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      expect(find.text('重新转写'), findsNothing);
      expect(find.text('翻译'), findsNothing);
    },
  );

  testWidgets('finalizing take shows a saving state without STT actions', (
    tester,
  ) async {
    const reference = RecordingReference(fileId: 102, path: '/tmp/102.wav');
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '录音',
      path: '/tmp/102.wav',
      text: '',
      finalizing: true,
      audioLocked: true,
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    expect(find.text('正在保存'), findsOneWidget);
    expect(find.text('正在保存录音'), findsOneWidget);
    expect(find.textContaining('转写'), findsNothing);
    expect(find.textContaining('翻译'), findsNothing);
  });

  testWidgets(
    'live navigation opens once, permits Back, deduplicates shortcuts, and keeps paused detail',
    (tester) async {
      final c = _RecordingController();
      addTearDown(c.dispose);
      await pump(tester, c, const AppShell());
      c.start('first', 'First recording');
      await tester.pumpAndSettle();
      expect(find.byType(RecordingDetailScreen), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(c.recording, isTrue);
      expect(
        find.byKey(const ValueKey('active-recording-bar')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('nav-settings')));
      await tester.pumpAndSettle();
      expect(find.text('启动与窗口'), findsOneWidget);
      c.updateText('New words should not reopen detail');
      await tester.pumpAndSettle();
      expect(find.byType(RecordingDetailScreen), findsNothing);
      c.shortcut();
      await tester.pumpAndSettle();
      c.shortcut();
      await tester.pumpAndSettle();
      expect(
        find.byType(RecordingDetailScreen, skipOffstage: false),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('pause-recording')));
      await tester.pumpAndSettle();
      expect(c.recording, isFalse);
      expect(find.byType(RecordingDetailScreen), findsOneWidget);
      expect(find.text('New words should not reopen detail'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('启动与窗口'), findsOneWidget);
    },
  );

  testWidgets(
    'a shortcut without a current recording opens connection recovery on Home',
    (tester) async {
      final c = _RecordingController();
      addTearDown(c.dispose);
      await pump(tester, c, const AppShell());
      await tester.tap(find.byKey(const ValueKey('nav-settings')));
      await tester.pumpAndSettle();
      c.shortcut();
      await tester.pumpAndSettle();
      expect(find.text('未连接设备'), findsOneWidget);
      expect(find.text('启动与窗口'), findsNothing);
    },
  );

  testWidgets('a newer session replaces the older detail route', (tester) async {
    final c = _RecordingController();
    addTearDown(c.dispose);
    await pump(tester, c, const AppShell());
    c.start('first', 'First recording');
    await tester.pumpAndSettle();
    await c.pauseRecord();
    c.start('second', 'Second recording');
    await tester.pumpAndSettle();
    expect(find.text('Second recording'), findsOneWidget);
    expect(
      find.byType(RecordingDetailScreen, skipOffstage: false),
      findsOneWidget,
      reason: 'at most one detail route may be stacked',
    );
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byType(RecordingDetailScreen), findsNothing);
    expect(find.text('First recording'), findsNothing);
    expect(find.byKey(const ValueKey('active-recording-bar')), findsOneWidget);
  });

  testWidgets(
    'compact playback remains accessible outside its recording detail',
    (tester) async {
      final c = _RecordingController()
        ..playingPath = '/tmp/100.wav'
        ..isPlaying = true;
      c.views['file:100'] = const RecordingViewData(
        reference: RecordingReference(fileId: 100),
        path: '/tmp/100.wav',
        title: 'Playback recording',
        text: 'Saved transcript',
      );
      addTearDown(c.dispose);
      await pump(tester, c, const AppShell());
      expect(find.byKey(const ValueKey('compact-player')), findsOneWidget);
      await tester.tap(find.text('Playback recording'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('compact-player')), findsNothing);
      expect(find.byTooltip('播放录音（空格）'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('compact-player')), findsOneWidget);
    },
  );

  testWidgets(
    'device-only transcript keeps download and readable text together',
    (tester) async {
      const reference = RecordingReference(fileId: 100);
      final c = _RecordingController();
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        title: 'Device recording',
        text: 'Saved transcript without local audio',
      );
      addTearDown(c.dispose);
      await pump(tester, c, const RecordingDetailScreen(reference: reference));
      expect(find.text('Saved transcript without local audio'), findsOneWidget);
      expect(find.text('连接设备'), findsOneWidget);
    },
  );

  testWidgets('live detail permits pause before audio identity arrives', (
    tester,
  ) async {
    const reference = RecordingReference(sessionId: 'awaiting-id');
    final c = _RecordingController()..recording = true;
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '当前录音',
      text: '',
      live: true,
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));
    expect(find.byKey(const ValueKey('pause-recording')), findsOneWidget);
  });

  testWidgets(
    'live translation keeps the saved side and preserves the reader choice',
    (tester) async {
      const reference = RecordingReference(sessionId: 'translated');
      final c = _RecordingController()..recording = true;
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        title: '翻译录音',
        text: 'Source words',
        live: true,
        translation: RecordingTranslation(
          text: '译文内容',
          sourceLanguage: 'en',
          targetLanguage: 'zh',
          provider: SttProvider.apple,
          sourceRevision: 1,
        ),
      );
      addTearDown(c.dispose);
      await pump(tester, c, const RecordingDetailScreen(reference: reference));
      expect(find.byTooltip('复制原文'), findsOneWidget);
      expect(find.textContaining('Source words'), findsOneWidget);
      await tester.tap(find.text('译文'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('复制译文'), findsOneWidget);
      expect(find.textContaining('译文内容'), findsOneWidget);
      await tester.tap(find.text('原文'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('复制原文'), findsOneWidget);
    },
  );

  for (final size in [const Size(320, 740), const Size(1024, 900)]) {
    for (final scale in [1.0, 2.0]) {
      testWidgets('detail with history fits $size at text scale $scale', (
        tester,
      ) async {
        const reference = RecordingReference(fileId: 100);
        final c = _RecordingController();
        c.views[reference.key] = const RecordingViewData(
          reference: reference,
          path: '/tmp/100.wav',
          title: 'A long recording title that stays within the toolbar',
          text: 'A long transcript\nSecond paragraph',
          translation: RecordingTranslation(
            text: '一段很长的转写文本\n第二段',
            sourceLanguage: 'en',
            targetLanguage: 'zh',
            provider: SttProvider.apple,
            sourceRevision: 1,
          ),
        );
        addTearDown(c.dispose);
        await pump(
          tester,
          c,
          const RecordingDetailScreen(reference: reference),
          size: size,
          scale: scale,
        );
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('译文'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await tester.tap(find.byTooltip('更多操作'));
        await tester.pumpAndSettle();
        expect(find.text('重命名'), findsOneWidget);
        expect(find.text('保存录音'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('paused detail offers resume and stop, never pause', (
    tester,
  ) async {
    const reference = RecordingReference(fileId: 200, path: '/tmp/200.wav');
    final c = _RecordingController()..connected = true;
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: '/tmp/200.wav',
      title: '暂停的录音',
      text: '已经写下的内容',
      paused: true,
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    expect(find.text('已暂停'), findsWidgets);
    expect(find.byKey(const ValueKey('resume-recording')), findsOneWidget);
    expect(find.byKey(const ValueKey('stop-recording')), findsOneWidget);
    expect(find.byKey(const ValueKey('pause-recording')), findsNothing);
    expect(find.byKey(const ValueKey('connect-device')), findsNothing);
    expect(find.text('已经写下的内容'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('resume-recording')));
    await tester.tap(find.byKey(const ValueKey('stop-recording')));
    expect(c.resumeCalls, 1);
    expect(c.stopCalls, 1);
  });

  testWidgets('paused offline only offers reconnect', (tester) async {
    const reference = RecordingReference(fileId: 201, path: '/tmp/201.wav');
    final c = _RecordingController()..connected = false;
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: '/tmp/201.wav',
      title: '离线暂停',
      text: '文字稿仍在',
      paused: true,
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    expect(find.byKey(const ValueKey('connect-device')), findsOneWidget);
    expect(find.byKey(const ValueKey('resume-recording')), findsNothing);
    expect(find.byKey(const ValueKey('stop-recording')), findsNothing);
    expect(find.byKey(const ValueKey('pause-recording')), findsNothing);
    expect(find.text('文字稿仍在'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('connect-device')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(c.scanCalls, greaterThanOrEqualTo(1));
  });

  testWidgets('unknown take waits for confirmation and never offers download', (
    tester,
  ) async {
    const reference = RecordingReference(fileId: 202);
    final c = _RecordingController()
      ..connected = true
      ..unknownTake = true;
    c._current = reference;
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '待确认的录音',
      text: '',
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    expect(find.text('录音状态待确认'), findsWidgets);
    expect(find.text('录音状态确认后即可播放'), findsOneWidget);
    expect(find.text('下载录音'), findsNothing);
    expect(find.byKey(const ValueKey('stop-recording')), findsOneWidget);
    expect(find.byKey(const ValueKey('resume-recording')), findsNothing);
    expect(find.byKey(const ValueKey('pause-recording')), findsNothing);

    c
      ..connected = false
      ..notifyListeners();
    await tester.pump();
    expect(find.byKey(const ValueKey('connect-device')), findsOneWidget);
    expect(find.byKey(const ValueKey('stop-recording')), findsNothing);
    expect(find.text('录音状态确认后即可播放'), findsOneWidget);
  });

  testWidgets('a finalizing take without a path says the save must finish', (
    tester,
  ) async {
    const reference = RecordingReference(fileId: 203);
    final c = _RecordingController()..connected = true;
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '正在保存的录音',
      text: '',
      finalizing: true,
      audioLocked: true,
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    expect(find.text('正在保存'), findsWidgets);
    expect(find.text('录音保存后即可播放'), findsOneWidget);
    expect(find.text('正在保存录音'), findsOneWidget);
    expect(find.text('下载录音'), findsNothing);
    expect(find.byKey(const ValueKey('stop-recording')), findsNothing);
    expect(find.byKey(const ValueKey('pause-recording')), findsNothing);
  });

  testWidgets('the empty hint never promises a download that is not shown', (
    tester,
  ) async {
    const reference = RecordingReference(fileId: 204, path: '/tmp/204.wav');
    final c = _RecordingController()..connected = true;
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: '/tmp/204.wav',
      title: '无文字稿',
      text: '',
      audioLocked: true,
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    expect(find.text('这段录音没有文字稿'), findsOneWidget);
    expect(find.text('下载录音后即可播放'), findsNothing);
    expect(find.text('下载录音'), findsNothing);
  });

  testWidgets(
    'device download shows progress, failure, and stays silent on ok',
    (tester) async {
      const reference = RecordingReference(fileId: 205);
      final c = _RecordingController()
        ..connected = true
        ..canDownloadFlag = true
        ..downloadFails = true;
      c.files = [OfflineFileEntry(fileId: 205, sizeBytes: 160)];
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        title: '设备录音',
        text: '',
      );
      addTearDown(c.dispose);
      await pump(tester, c, const RecordingDetailScreen(reference: reference));

      expect(find.text('下载录音后即可播放'), findsOneWidget);
      c.downloadGate = Completer<void>();
      await tester.tap(find.text('下载录音'));
      await tester.pump();
      expect(c.downloadCalls, 1);
      expect(find.text('下载中…'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);

      c.downloadGate!.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('下载失败：设备未响应'), findsOneWidget);

      // A successful retry is silent; the page gains a local path instead.
      c
        ..downloadFails = false
        ..errorMessage = null
        ..downloadGate = null;
      // Let the failure SnackBar expire before checking the retry is silent.
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('下载失败：设备未响应'), findsNothing);
      await tester.tap(find.text('下载录音'));
      await tester.pump();
      expect(c.downloadCalls, 2);
      expect(find.text('下载失败：设备未响应'), findsNothing);
    },
  );

  testWidgets('下载未知进度在减弱动态效果时不再排帧', (tester) async {
    const reference = RecordingReference(fileId: 205);
    final c = _RecordingController()
      ..connected = true
      ..canDownloadFlag = true
      ..downloadingId = 205
      ..downloadProgress = const BleDownloadProgress(
        fileId: 205,
        received: 10,
        expected: 0,
      );
    c.files = [OfflineFileEntry(fileId: 205, sizeBytes: 160)];
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '设备录音',
      text: '',
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
      disableAnimations: true,
      settle: false,
    );
    await tester.pump(const Duration(milliseconds: 300));

    final progress = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(progress.value, isNull);
    expect(find.text('已收 10 B（大小未知）'), findsOneWidget);
    expect(
      tester.binding.hasScheduledFrame,
      isFalse,
      reason: '减弱动态效果时未知进度的下载条不得持续驱动帧调度',
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'a running device download offers cancel only while cancellable',
    (tester) async {
      const reference = RecordingReference(fileId: 206);
      final c = _RecordingController()
        ..connected = true
        ..canDownloadFlag = true
        ..canCancelFlag = true;
      c.files = [OfflineFileEntry(fileId: 206, sizeBytes: 160)];
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        title: '设备录音',
        text: '',
      );
      addTearDown(c.dispose);
      await pump(tester, c, const RecordingDetailScreen(reference: reference));

      const cancelKey = ValueKey('device-detail-cancel-download');
      expect(find.byKey(cancelKey), findsNothing);

      c.downloadGate = Completer<void>();
      await tester.tap(find.text('下载录音'));
      await tester.pump();
      expect(find.byKey(cancelKey), findsOneWidget);
      await tester.tap(find.byKey(cancelKey));
      expect(c.cancelCalls, 1);

      // Once the pull has accepted the cancel there is nothing left to stop.
      c.setCanCancel(false);
      await tester.pump();
      expect(find.byKey(cancelKey), findsNothing);

      c.downloadGate!.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
    },
  );

  // ── Detail-page device-delete status (read-only) ───────────────────
  //
  // The controller owns the decision and the shared presentation helper owns
  // the copy; these widgets tests only pin where a decision may be shown and
  // that reading it never touches the delete/download path.

  Finder statusLine() => find.byKey(const ValueKey('device-delete-status'));
  String statusCopy(WidgetTester tester) => tester
      .widget<Text>(
        find.descendant(of: statusLine(), matching: find.byType(Text)),
      )
      .data!;

  testWidgets('a confirmed copy awaiting the device reads 待删除', (tester) async {
    const reference = RecordingReference(fileId: 4242);
    final c = _RecordingController()
      ..deleteStatus = const DeviceDeleteStatus(
        stage: DeviceDeleteStage.pending,
        reason: DeviceDeleteReason.manifestPending,
        localCopyConfirmed: true,
      );
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '设备录音',
      text: '待删除',
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    expect(statusLine(), findsOneWidget);
    expect(statusCopy(tester), '本地实时副本已收全 · 设备文件待删除');
    expect(c.deleteStatusReads, greaterThan(0));
    expect(
      c.lastStatusFileId,
      reference.fileId,
      reason: 'the page must look the decision up by its own reference',
    );
  });

  testWidgets('a confirmed delete reads 已删除', (tester) async {
    const reference = RecordingReference(fileId: 4243);
    final c = _RecordingController()
      ..deleteStatus = const DeviceDeleteStatus(
        stage: DeviceDeleteStage.deleted,
        reason: DeviceDeleteReason.confirmed,
        localCopyConfirmed: true,
      );
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '设备录音',
      text: '已删除',
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    expect(statusLine(), findsOneWidget);
    expect(statusCopy(tester), '本地副本已确认 · 设备文件已删除');
    expect(c.deleteCalls, 0);
    expect(c.downloadCalls, 0);
  });

  testWidgets('an unconfirmed copy reads 未确认 and the device copy kept', (
    tester,
  ) async {
    const reference = RecordingReference(fileId: 4244);
    final c = _RecordingController()
      ..deleteStatus = const DeviceDeleteStatus(
        stage: DeviceDeleteStage.kept,
        reason: DeviceDeleteReason.localIncomplete,
        localCopyConfirmed: false,
      );
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '设备录音',
      text: '未确认',
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    expect(statusLine(), findsOneWidget);
    expect(statusCopy(tester), '本地副本未确认 · 设备录音已保留');
    expect(find.textContaining('本地副本已确认'), findsNothing);
    expect(c.deleteCalls, 0);
    expect(c.downloadCalls, 0);
  });

  testWidgets('no decision renders no line and never claims a confirmed copy', (
    tester,
  ) async {
    const reference = RecordingReference(fileId: 4245);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '设备录音',
      text: '无状态',
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    expect(statusLine(), findsNothing);
    expect(find.textContaining('本地副本'), findsNothing);
    expect(find.textContaining('设备录音已保留'), findsNothing);
    expect(c.deleteCalls, 0);
    expect(c.downloadCalls, 0);
  });

  testWidgets('live, paused and unknown takes hide the status line', (
    tester,
  ) async {
    final c = _RecordingController()
      ..deleteStatus = const DeviceDeleteStatus(
        stage: DeviceDeleteStage.pending,
        reason: DeviceDeleteReason.deviceBusy,
        localCopyConfirmed: true,
      );
    addTearDown(c.dispose);
    final cases = [
      (
        reference: const RecordingReference(sessionId: 'a6-live'),
        live: true,
        paused: false,
        unknown: false,
      ),
      (
        reference: const RecordingReference(sessionId: 'a6-paused'),
        live: false,
        paused: true,
        unknown: false,
      ),
      (
        reference: const RecordingReference(sessionId: 'a6-unknown'),
        live: false,
        paused: false,
        unknown: true,
      ),
    ];
    for (final item in cases) {
      c.unknownTake = item.unknown;
      c._current = item.reference;
      c.views[item.reference.key] = RecordingViewData(
        reference: item.reference,
        title: '正在录音',
        text: '状态行不应出现',
        live: item.live,
        paused: item.paused,
      );
      await pump(tester, c, RecordingDetailScreen(reference: item.reference));
      expect(
        statusLine(),
        findsNothing,
        reason: '${item.reference.key} must not show a finished-take decision',
      );
    }
  });

  testWidgets('the status line is read-only and shows no device path', (
    tester,
  ) async {
    const path = '/tmp/a6-private/1783917051.opus';
    const reference = RecordingReference(fileId: 4246, path: path);
    final c = _RecordingController()
      ..deleteStatus = const DeviceDeleteStatus(
        stage: DeviceDeleteStage.pending,
        reason: DeviceDeleteReason.manifestPending,
        localCopyConfirmed: true,
      );
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '本地录音',
      text: '路径',
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    final line = statusLine();
    expect(line, findsOneWidget);
    final copies = tester.widgetList<Text>(
      find.descendant(of: line, matching: find.byType(Text)),
    );
    expect(copies, isNotEmpty);
    for (final text in copies) {
      final data = text.data ?? '';
      for (final forbidden in const [
        '/',
        r'\',
        '.opus',
        'tmp',
        'Library',
        'AnkerRecorder',
      ]) {
        expect(
          data,
          isNot(contains(forbidden)),
          reason: 'the status line must never render $forbidden',
        );
      }
    }
    expect(find.textContaining(path), findsNothing);
    for (final tappable in const [IconButton, InkWell, GestureDetector]) {
      expect(
        find.descendant(of: line, matching: find.byType(tappable)),
        findsNothing,
        reason: 'the line must not expose a delete/retry action',
      );
    }
    expect(c.deleteStatusReads, greaterThan(0));
    expect(c.deleteCalls, 0);
    expect(c.downloadCalls, 0);
    expect(c.stopCalls, 0);
    expect(
      c.retryCalls,
      0,
      reason: 'rendering the line must not retry a pending delete',
    );
  });

  testWidgets('a confirmation updates the line in place', (tester) async {
    const reference = RecordingReference(fileId: 4247);
    final c = _RecordingController()
      ..deleteStatus = const DeviceDeleteStatus(
        stage: DeviceDeleteStage.pending,
        reason: DeviceDeleteReason.awaitingConfirmation,
        localCopyConfirmed: true,
      );
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '设备录音',
      text: '状态切换',
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));
    expect(statusCopy(tester), '本地实时副本已收全 · 设备文件待删除');

    c.deleteStatus = const DeviceDeleteStatus(
      stage: DeviceDeleteStage.deleted,
      reason: DeviceDeleteReason.confirmed,
      localCopyConfirmed: true,
    );
    c.notifyListeners();
    await tester.pump();

    expect(statusCopy(tester), '本地副本已确认 · 设备文件已删除');
    expect(find.text('本地实时副本已收全 · 设备文件待删除'), findsNothing);
    expect(c.deleteCalls, 0);
    expect(c.downloadCalls, 0);
  });

  // ── Detail chrome hierarchy and responsive layout ──────────────────────

  String twoDigits(int value) => value.toString().padLeft(2, '0');
  String metaDate(int id) {
    final date = DateTime.fromMillisecondsSinceEpoch(id * 1000);
    return '${date.year}-${twoDigits(date.month)}-${twoDigits(date.day)}'
        ' · ${twoDigits(date.hour)}:${twoDigits(date.minute)}';
  }

  String dateTitle(int id) {
    final date = DateTime.fromMillisecondsSinceEpoch(id * 1000);
    return '${date.year}/${twoDigits(date.month)}/${twoDigits(date.day)} '
        '${twoDigits(date.hour)}:${twoDigits(date.minute)}';
  }

  for (final width in [920.0, 660.0]) {
    testWidgets(
      'embedded detail keeps one left edge at ${width.toInt()} wide',
      (tester) async {
        const path = '/tmp/1783917051_访谈记录.opus';
        const paragraph = '第一段文字稿用于测量左缘，包含足够多的中文字符以便换行显示。';
        const reference = RecordingReference(fileId: 1783917051, path: path);
        final c = _RecordingController()
          ..deleteStatus = const DeviceDeleteStatus(
            stage: DeviceDeleteStage.pending,
            reason: DeviceDeleteReason.manifestPending,
            localCopyConfirmed: true,
          );
        c.views[reference.key] = const RecordingViewData(
          reference: reference,
          path: path,
          title: '左缘对齐',
          text: '$paragraph\n第二段',
        );
        addTearDown(c.dispose);
        await pump(
          tester,
          c,
          const Scaffold(
            body: RecordingDetailScreen(reference: reference, embedded: true),
          ),
          size: Size(width, 700),
        );

        final headerTitle = find.text('左缘对齐');
        final bodyText = find.text(paragraph);
        final deleteIcon = find.descendant(
          of: find.byKey(const ValueKey('device-delete-status')),
          matching: find.byType(Icon),
        );
        final transport = find.byType(InlinePlayer);
        for (final finder in [headerTitle, bodyText, deleteIcon, transport]) {
          expect(finder, findsOneWidget);
        }
        // 20 outer padding + centred 720 content column.
        final expectedLeft = width >= 760 ? (width - 720) / 2 : 20.0;
        final lefts = [
          tester.getTopLeft(headerTitle).dx,
          tester.getTopLeft(bodyText).dx,
          tester.getTopLeft(deleteIcon).dx,
          tester.getTopLeft(transport).dx,
        ];
        for (final left in lefts) {
          expect(
            left,
            closeTo(expectedLeft, 0.5),
            reason:
                'header, transcript, delete line and transport share one '
                'left edge at $width wide (got $lefts)',
          );
        }
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'embedded icon actions keep 28 pt visuals with a 40+ pt hit target',
    (tester) async {
      const path = '/tmp/1783917051_访谈记录.opus';
      const reference = RecordingReference(fileId: 1783917051, path: path);
      final c = _RecordingController();
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        path: path,
        title: '紧凑操作',
        text: '文字稿',
      );
      addTearDown(c.dispose);
      await pump(
        tester,
        c,
        const Scaffold(
          body: RecordingDetailScreen(reference: reference, embedded: true),
        ),
        size: const Size(700, 600),
      );

      // Spec §4.6 puts both header actions at 28 pt while the theme's
      // iconButtonTheme requires a ≥40 pt hit area. The visual box is the
      // Tooltip's render box; the padded tap target is the IconButton's.
      final shareTooltip = find.byTooltip('分享录音');
      final moreTooltip = find.byTooltip('更多操作');
      expect(shareTooltip, findsOneWidget);
      expect(moreTooltip, findsOneWidget);
      expect(tester.getSize(shareTooltip), const Size(28, 28));
      expect(tester.getSize(moreTooltip), const Size(28, 28));

      final shareButton = find.ancestor(
        of: shareTooltip,
        matching: find.byType(IconButton),
      );
      expect(shareButton, findsOneWidget);
      expect(
        tester.getSize(shareButton).width,
        greaterThanOrEqualTo(40),
        reason: 'the compact share action must keep a ≥40 pt hit target',
      );
      expect(tester.getSize(shareButton).height, greaterThanOrEqualTo(40));

      final moreButton = find.byType(PopupMenuButton<String>);
      expect(moreButton, findsOneWidget);
      expect(
        tester.getSize(moreButton).width,
        greaterThanOrEqualTo(40),
        reason: 'the compact more action must keep a ≥40 pt hit target',
      );
      expect(tester.getSize(moreButton).height, greaterThanOrEqualTo(40));
      // The two compact actions share one right edge with the content
      // column (700 - 2 × 20 = 660 wide), so the more action's hit target
      // must not spill past x=680.
      expect(
        tester.getTopRight(moreButton).dx,
        closeTo(680, 0.5),
        reason: 'the more action ends on the content column right edge',
      );
      expect(
        tester.getTopRight(shareButton).dx,
        closeTo(tester.getTopLeft(moreButton).dx, 0.5),
        reason: 'share and more actions sit flush against each other',
      );

      // Both compact actions keep the 18 pt glyph from the header language.
      expect(
        tester.getSize(appIcon(AppGlyph.share)),
        const Size(18, 18),
      );
      final moreGlyph = find.descendant(
        of: moreButton,
        matching: appIcon(AppGlyph.more),
      );
      expect(moreGlyph, findsOneWidget);
      expect(tester.getSize(moreGlyph), const Size(18, 18));

      // Tap outside the 28 pt visual but inside the padded target: the menu
      // must still open, proving the hit area is real (not just a constraint).
      await tester.tapAt(
        tester.getRect(moreTooltip).topLeft - const Offset(5, 5),
      );
      await tester.pumpAndSettle();
      final items = find.byType(PopupMenuItem<String>);
      expect(items, findsNWidgets(5));
      for (var index = 0; index < 5; index++) {
        final size = tester.getSize(items.at(index));
        expect(
          size.width,
          greaterThanOrEqualTo(60),
          reason: 'menu item $index must not inherit the 28 pt button size',
        );
        expect(
          size.height,
          greaterThanOrEqualTo(40),
          reason: 'menu item $index must keep its normal menu height',
        );
      }
      await tester.tap(find.text('重命名'));
      await tester.pumpAndSettle();
      expect(find.text('重命名录音'), findsOneWidget);
      expect(find.text('录音名称'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('重命名录音'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('更多操作：导出为 WAV 只对 .opus 行可用', (tester) async {
    Finder wavItem() => find.byWidgetPredicate(
      (widget) => widget is PopupMenuItem<String> && widget.value == 'wav',
    );

    const opusPath = '/tmp/1783917051_访谈记录.opus';
    const opusRef = RecordingReference(fileId: 1783917051, path: opusPath);
    final c = _RecordingController();
    c.views[opusRef.key] = const RecordingViewData(
      reference: opusRef,
      title: '访谈记录',
      path: opusPath,
      text: '',
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: opusRef));

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(wavItem(), findsOneWidget, reason: '菜单必须提供「导出为 WAV」入口');
    expect(
      tester.widget<PopupMenuItem<String>>(wavItem()).enabled,
      isTrue,
      reason: '.opus 行可以按需生成 WAV',
    );
    await tester.tap(find.text('导出为 WAV'));
    await tester.pumpAndSettle();
    expect(c.exportWavCalls, 1);
    expect(c.exportWavPaths.single, opusPath);
    expect(find.text('导出为 WAV'), findsNothing, reason: '选中后菜单关闭');

    // `.wav` 行：同一入口仍渲染但禁用；禁用的菜单项不会关闭菜单、也不回调。
    const wavPath = '/tmp/102.wav';
    const wavRef = RecordingReference(fileId: 102, path: wavPath);
    final wavController = _RecordingController();
    wavController.views[wavRef.key] = const RecordingViewData(
      reference: wavRef,
      title: '录音',
      path: wavPath,
      text: '',
    );
    addTearDown(wavController.dispose);
    await pump(
      tester,
      wavController,
      const RecordingDetailScreen(reference: wavRef),
    );

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(wavItem(), findsOneWidget);
    expect(
      tester.widget<PopupMenuItem<String>>(wavItem()).enabled,
      isFalse,
      reason: '已经是 .wav 的行不再提供导出',
    );
    await tester.tap(find.text('导出为 WAV'));
    await tester.pumpAndSettle();
    expect(wavController.exportWavCalls, 0);
    expect(find.text('导出为 WAV'), findsOneWidget, reason: '禁用项不关闭菜单');
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();
    expect(find.text('导出为 WAV'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('详情页重命名失败时透传控制器给出的原因', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '访谈记录',
      path: path,
      text: '',
    );
    c.renameError = StateError('同名文件已存在');
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重命名'));
    await tester.pumpAndSettle();
    expect(find.text('重命名录音'), findsOneWidget);

    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      '新的名字',
    );
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(c.renameCalls, 1);
    expect(c.renameLabels.single, '新的名字');
    expect(
      find.textContaining('同名文件已存在'),
      findsOneWidget,
      reason: '重命名失败必须把控制器给出的具体原因告诉用户',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('详情页分享失败给出提示且进行中不重复准备分享', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '访谈记录',
      path: path,
      text: '',
    );
    c.shareGate = Completer<List<String>>();
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    final shareButton = find.ancestor(
      of: find.byTooltip('分享录音'),
      matching: find.byType(IconButton),
    );
    expect(shareButton, findsOneWidget);
    final shareCenter = tester.getCenter(shareButton);
    await tester.tap(shareButton);
    await tester.pump();
    expect(c.shareCalls, 1);

    // The preparation is still running: a second tap must not start another
    // round trip. Tapping by position also works when the button swaps its
    // icon for a progress indicator.
    await tester.tapAt(shareCenter);
    await tester.pump();
    expect(c.shareCalls, 1, reason: '分享未完成前不得再次准备分享文件');

    c.shareGate!.completeError(StateError('导出分享文件失败'));
    await tester.pumpAndSettle();
    expect(find.textContaining('无法分享'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('详情页导出 WAV 失败给出提示且进行中不重复导出', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '访谈记录',
      path: path,
      text: '',
    );
    c.exportWavGate = Completer<String>();
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('导出为 WAV'));
    await tester.pumpAndSettle();
    expect(c.exportWavCalls, 1);

    // The first export is still running: the menu entry must not start a
    // second conversion. A guarding implementation may keep the entry but
    // ignore it, or disable it; both keep the controller call count at one.
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    final again = find.text('导出为 WAV');
    if (again.evaluate().isNotEmpty) {
      await tester.tap(again);
      await tester.pumpAndSettle();
    }
    expect(c.exportWavCalls, 1, reason: '导出未完成前不得再次导出');

    c.exportWavGate!.completeError(StateError('转码失败'));
    await tester.pumpAndSettle();
    expect(find.textContaining('无法导出 WAV'), findsOneWidget);
    if (find.text('导出为 WAV').evaluate().isNotEmpty) {
      await tester.tapAt(const Offset(8, 8));
      await tester.pumpAndSettle();
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('详情页保存失败给出提示且进行中不重复保存', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '访谈记录',
      path: path,
      text: '',
    );
    c.saveGate = Completer<({int audios, int transcripts, List<String> failed})>();
    const picker = MethodChannel('plugins.flutter.io/file_selector');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(picker, (call) async {
      if (call.method == 'getDirectoryPath') return '/tmp/导出';
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(picker, null));
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    Future<void> chooseSave() async {
      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存录音'));
      await tester.pumpAndSettle();
    }

    await chooseSave();
    expect(c.saveCalls, 1);

    // The destination has been chosen and the copy is still running: reopening
    // the menu must not start a second copy.
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    final again = find.text('保存录音');
    if (again.evaluate().isNotEmpty) {
      await tester.tap(again);
      await tester.pumpAndSettle();
    }
    expect(c.saveCalls, 1, reason: '保存未完成前不得再次保存');

    c.saveGate!.completeError(StateError('磁盘已满'));
    await tester.pumpAndSettle();
    expect(find.textContaining('无法保存'), findsOneWidget);
    if (find.text('保存录音').evaluate().isNotEmpty) {
      await tester.tapAt(const Offset(8, 8));
      await tester.pumpAndSettle();
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('embedded icon-only actions keep tooltips when disabled', (
    tester,
  ) async {
    const reference = RecordingReference(fileId: 1783917051);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '只有文字稿',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
    );

    // Tooltip sits inside the IconButton, so the button is an ancestor.
    final shareButton = find.ancestor(
      of: find.byTooltip('分享录音'),
      matching: find.byType(IconButton),
    );
    expect(shareButton, findsOneWidget);
    expect(tester.widget<IconButton>(shareButton).onPressed, isNull);
    // Icon-only actions must stay named even when they cannot act.
    expect(find.byTooltip('分享录音'), findsOneWidget);
    expect(find.byTooltip('更多操作'), findsOneWidget);

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    final items = tester
        .widgetList<PopupMenuItem<String>>(find.byType(PopupMenuItem<String>))
        .toList();
    expect(items.length, 5);
    expect(items.every((item) => item.enabled), isFalse);
    expect(
      items.map((item) => (item.child as Text).data).toList(),
      ['重命名', '保存录音', '导出为 WAV', '在 Finder 中显示', '删除…'],
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('translation toggle stays intrinsic and left-aligned', (
    tester,
  ) async {
    const reference = RecordingReference(fileId: 502);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: 'Interview',
      path: '/tmp/502.wav',
      text: 'Source paragraph',
      translation: RecordingTranslation(
        text: '译文内容',
        sourceLanguage: 'en',
        targetLanguage: 'zh',
        provider: SttProvider.apple,
        sourceRevision: 1,
      ),
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
      size: const Size(1024, 900),
    );

    final segmented = find.byType(SegmentedButton<bool>);
    expect(segmented, findsOneWidget);
    final meta = find.text('D3200');
    expect(meta, findsOneWidget);
    expect(
      tester.getTopLeft(meta).dy,
      lessThan(tester.getTopLeft(segmented).dy),
      reason: 'the narrow meta line sits above the source/translation toggle',
    );
    final segmentedSize = tester.getSize(segmented);
    expect(
      segmentedSize.width,
      greaterThan(0),
      reason: 'the toggle must keep its intrinsic width',
    );
    expect(
      segmentedSize.width,
      lessThan(400),
      reason: 'the toggle must not be stretched across the 720 pt column',
    );
    // 720 content column centred in 1024; AdaptiveSegmented's recessed track
    // starts at the left edge and insets SegmentedButton by 2 pt.
    expect(
      tester.getTopLeft(segmented).dx,
      closeTo((1024 - 720) / 2 + AppSpacing.xxs, 0.5),
    );
    final copy = find.byTooltip('复制原文');
    expect(copy, findsOneWidget);
    // The Tooltip wraps the inner content of the icon button; the tap
    // target (outer IconButton) is what has to line up with the column edge.
    final copyButton = find.ancestor(
      of: copy,
      matching: find.byType(IconButton),
    );
    expect(copyButton, findsOneWidget);
    expect(
      tester.getTopRight(copyButton).dx,
      closeTo(1024 / 2 + 360, 0.5),
      reason: 'the copy action stays at the right edge of the content column',
    );
    expect(
      tester.getTopRight(copy).dx,
      lessThanOrEqualTo(tester.getTopRight(copyButton).dx),
    );
    expect(
      tester.getTopRight(segmented).dx,
      lessThan(tester.getTopLeft(copy).dx - 100),
      reason: 'the toggle is compact instead of filling the whole row',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('narrow detail keeps the page-title AppBar style and chrome', (
    tester,
  ) async {
    const title = '2026-11-20 项目复盘会议录音（第三轮修订版，包含全部发言人）.wav';
    const reference = RecordingReference(fileId: 503, path: '/tmp/503.wav');
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: '/tmp/503.wav',
      title: title,
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
      size: const Size(390, 844),
    );

    final appBar = tester.widget<AppBar>(find.byType(AppBar));
    // No local 18 pt/bgCard override; the global theme decides.
    expect(appBar.backgroundColor, isNull);
    expect(appBar.titleTextStyle, isNull);
    final textWidget = tester.widget<Text>(find.text(title));
    expect(textWidget.maxLines, 1);
    expect(textWidget.overflow, TextOverflow.ellipsis);
    final paragraph = tester.renderObject<RenderParagraph>(find.text(title));
    final style = paragraph.text.style!;
    expect(style.fontSize, AppType.pageTitle.fontSize);
    expect(style.height, AppType.pageTitle.height);
    expect(style.fontWeight, AppType.pageTitle.fontWeight);
    expect(tester.takeException(), isNull);
  });

  testWidgets('narrow detail names the source without rendering the path', (
    tester,
  ) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const paragraph = '窄窗里仍然可以读到完整文字稿。';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '访谈记录',
      text: paragraph,
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
      size: const Size(390, 844),
    );

    final meta = find.text('${metaDate(1783917051)} · D3200');
    expect(meta, findsOneWidget);
    expect(find.text('D3200'), findsNothing);
    expect(find.textContaining(path), findsNothing);
    expect(find.textContaining('/tmp/'), findsNothing);
    final body = find.text(paragraph);
    expect(
      tester.getTopLeft(meta).dx,
      closeTo(tester.getTopLeft(body).dx, 0.5),
      reason: 'the meta line shares the transcript left edge',
    );
    final transport = find.byType(InlinePlayer);
    expect(transport, findsOneWidget);
    expect(
      tester.getTopLeft(transport).dx,
      closeTo(tester.getTopLeft(body).dx, 0.5),
      reason: 'the transport shares the same content column',
    );
    // Root detail (no back button): the AppBar title starts on the same
    // 20 pt content edge and the actions end at 390 - 20 = 370.
    expect(
      tester.getTopLeft(find.text('访谈记录')).dx,
      closeTo(tester.getTopLeft(body).dx, 0.5),
      reason: 'without a back button the title starts on the content edge',
    );
    expect(
      tester.getTopRight(find.byType(PopupMenuButton<String>)).dx,
      closeTo(370, 0.5),
      reason: 'the actions end on the content column right edge',
    );
    // The detail transport keeps the 68 pt two-row stack.
    expect(
      tester.getSize(transport).height,
      closeTo(68, 0.5),
      reason: 'the detail transport is the 68 pt two-row stack',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'an unrenamed recording keeps the date in the title and only D3200 in meta',
    (tester) async {
      const path = '/tmp/1783917051.opus';
      const reference = RecordingReference(fileId: 1783917051, path: path);
      final c = _RecordingController();
      c.views[reference.key] = RecordingViewData(
        reference: reference,
        path: path,
        // What the real controller derives when the file has no label.
        title: dateTitle(1783917051),
        text: '文字稿',
      );
      addTearDown(c.dispose);
      await pump(
        tester,
        c,
        const RecordingDetailScreen(reference: reference),
        size: const Size(390, 844),
      );

      expect(find.text(dateTitle(1783917051)), findsOneWidget);
      expect(find.text('D3200'), findsOneWidget);
      expect(find.text('${metaDate(1783917051)} · D3200'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a missing path still renders meta for device, live, paused and finalizing',
    (tester) async {
      final cases = [
        (
          reference: const RecordingReference(fileId: 1783917051),
          title: '设备端录音',
          live: false,
          paused: false,
          finalizing: false,
          meta: 'D3200',
        ),
        (
          reference: const RecordingReference(sessionId: 'meta-live'),
          title: '当前录音',
          live: true,
          paused: false,
          finalizing: false,
          meta: '录音中 · soundcore Work',
        ),
        (
          reference: const RecordingReference(sessionId: 'meta-paused'),
          title: '暂停的录音',
          live: false,
          paused: true,
          finalizing: false,
          meta: '已暂停 · soundcore Work',
        ),
        (
          reference: const RecordingReference(sessionId: 'meta-finalizing'),
          title: '正在保存的录音',
          live: false,
          paused: false,
          finalizing: true,
          meta: '正在保存 · soundcore Work',
        ),
      ];
      for (final item in cases) {
        final c = _RecordingController();
        addTearDown(c.dispose);
        c.views[item.reference.key] = RecordingViewData(
          reference: item.reference,
          title: item.title,
          text: '文字稿',
          live: item.live,
          paused: item.paused,
          finalizing: item.finalizing,
        );
        await pump(
          tester,
          c,
          RecordingDetailScreen(reference: item.reference),
          size: const Size(390, 844),
        );
        expect(
          find.text(item.meta),
          findsOneWidget,
          reason: '${item.reference.key} must keep its meta line',
        );
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'narrow detail trims a long Chinese filename at large text scale',
    (tester) async {
      const title = '1783917051_这是一段非常长的中文录音文件名用于检查窄窗放大字号下的标题省略.wav';
      const reference = RecordingReference(
        fileId: 1783917051,
        path: '/tmp/1783917051.wav',
      );
      final c = _RecordingController();
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        path: '/tmp/1783917051.wav',
        title: title,
        text: '文字稿内容',
      );
      addTearDown(c.dispose);
      await pump(
        tester,
        c,
        const RecordingDetailScreen(reference: reference),
        size: const Size(320, 740),
        scale: 2.0,
      );

      final textWidget = tester.widget<Text>(find.text(title));
      expect(textWidget.maxLines, 1);
      expect(textWidget.overflow, TextOverflow.ellipsis);
      // Root detail at 320 x 2.0: the title still starts on the 20 pt content
      // edge, never spills under the actions, and the actions end at 300.
      final titleRect = tester.getRect(find.text(title));
      expect(titleRect.left, closeTo(20, 0.5));
      final share = find.ancestor(
        of: find.byTooltip('分享录音'),
        matching: find.byType(IconButton),
      );
      expect(share, findsOneWidget);
      expect(
        titleRect.right,
        lessThanOrEqualTo(tester.getTopLeft(share).dx + 0.5),
        reason: 'the long title is ellipsized before the share action',
      );
      expect(
        tester.getTopRight(find.byType(PopupMenuButton<String>)).dx,
        closeTo(300, 0.5),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('detail transport shows the library duration before playback', (
    tester,
  ) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController()
      ..localDurations[path] = const Duration(minutes: 2, seconds: 5);
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '时长',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
      size: const Size(390, 844),
    );

    expect(find.byType(InlinePlayer), findsOneWidget);
    expect(find.text('00:00'), findsOneWidget);
    expect(find.text('02:05'), findsOneWidget);
    expect(
      find.text('${metaDate(1783917051)} · D3200 · 02:05'),
      findsOneWidget,
      reason: 'the detail meta appends the known local duration to its base line',
    );
    expect(find.text('--:--'), findsNothing);
    // The detail bottom transport keeps the 68 pt stack with 14 pt bottom
    // breathing room so the play button never touches the window bottom edge.
    expect(
      tester.getSize(find.byType(InlinePlayer)).height,
      closeTo(68, 0.5),
      reason: 'the detail transport is 68 pt tall at 390 wide',
    );
    expect(
      844 - tester.getBottomLeft(find.byType(InlinePlayer)).dy,
      closeTo(14, 0.5),
      reason: 'the bottom bar leaves 14 pt below the play control',
    );
    expect(c.playingPath, isNull);
    expect(tester.takeException(), isNull);
  });

  for (final width in [390.0, 760.0, 899.0]) {
    testWidgets(
      'pushed detail aligns title, meta, body and actions at ${width.toInt()} wide',
      (tester) async {
        const path = '/tmp/1783917051_访谈记录.wav';
        const title = '2026-11-20 项目复盘会议录音（第三轮修订版，包含全部发言人）.wav';
        const paragraph =
            '这是一段用于测量详情列左缘与正文宽度的中文文字稿内容，包含足够的字符以便在窄窗内自然换行，同时不改变列宽。';
        const reference = RecordingReference(fileId: 1783917051, path: path);
        final c = _RecordingController();
        c.views[reference.key] = const RecordingViewData(
          reference: reference,
          path: path,
          title: title,
          text: paragraph,
        );
        addTearDown(c.dispose);
        await pumpPushedDetail(
          tester,
          c,
          const RecordingDetailScreen(reference: reference),
          size: Size(width, 900),
        );

        // 20 pt outer padding around a centred 720 pt column. A 48 pt
        // back affordance fits inside a ≥56 pt inset; below that the title
        // keeps the 56 pt AppBar slot while the body starts at 20.
        final inset = 20 + math.max(0, (width - 760) / 2);
        final titleLeft = inset >= 56 ? inset : 56.0;
        final meta = find.text('${metaDate(1783917051)} · D3200');
        final body = find.text(paragraph);
        final back = find.byType(BackButton);
        final more = find.byType(PopupMenuButton<String>);
        expect(find.text(title), findsOneWidget);
        expect(meta, findsOneWidget);
        expect(body, findsOneWidget);
        expect(
          back,
          findsOneWidget,
          reason: 'a pushed detail keeps a back affordance',
        );
        expect(more, findsOneWidget);

        expect(
          tester.getTopLeft(find.text(title)).dx,
          closeTo(titleLeft, 0.5),
          reason: 'title x at $width wide',
        );
        expect(
          tester.getTopLeft(meta).dx,
          closeTo(inset, 0.5),
          reason: 'meta x at $width wide',
        );
        expect(
          tester.getTopLeft(body).dx,
          closeTo(inset, 0.5),
          reason: 'transcript x at $width wide',
        );
        expect(
          tester.getRect(body).width,
          closeTo(math.min(width - 40, AppLayout.contentMaxWidth), 0.5),
          reason: 'the long Chinese transcript fills the reading column',
        );
        expect(
          tester.getTopRight(more).dx,
          closeTo(width - inset, 0.5),
          reason: 'actions right edge at $width wide',
        );
        expect(
          tester.getTopRight(back).dx,
          lessThanOrEqualTo(titleLeft + 0.5),
          reason: 'the back affordance never overlaps the title',
        );
        expect(
          titleLeft - tester.getTopRight(back).dx,
          lessThanOrEqualTo(4.5),
          reason:
              'the 48 pt back ink hugs the title edge whether it is '
              'right-aligned (≥56 pt inset) or centred in the 56 pt slot',
        );
        final shareButton = find.ancestor(
          of: find.byTooltip('分享录音'),
          matching: find.byType(IconButton),
        );
        expect(shareButton, findsOneWidget);
        expect(
          tester.getTopRight(find.text(title)).dx,
          lessThanOrEqualTo(tester.getTopLeft(shareButton).dx + 0.5),
          reason: 'the long title is ellipsized before the actions',
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('pushed 390 detail keeps its column edges at 2.0 text scale', (
    tester,
  ) async {
    const path = '/tmp/1783917051_访谈记录.wav';
    const title = '2026-11-20 项目复盘会议录音（第三轮修订版，包含全部发言人）.wav';
    const paragraph = '这是一段用于测量详情列左缘的文字稿内容。';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: title,
      text: paragraph,
    );
    addTearDown(c.dispose);
    await pumpPushedDetail(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
      size: const Size(390, 844),
      scale: 2.0,
    );

    // Same 56 / 20 / 370 edges as at 1.0: the AppBar title may grow, but it
    // must not push the meta/transcript off the content column.
    expect(tester.getTopLeft(find.text(title)).dx, closeTo(56, 0.5));
    expect(tester.getTopLeft(find.text(paragraph)).dx, closeTo(20, 0.5));
    expect(
      tester.getTopRight(find.byType(PopupMenuButton<String>)).dx,
      closeTo(370, 0.5),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('transcript hierarchy keeps the 720 pt reading column', (
    tester,
  ) async {
    const path = '/tmp/1783917051_访谈记录.wav';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    const first = '第一段文字稿。';
    const second = '第二段文字稿。';
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '访谈记录',
      text: '$first\n$second',
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
      size: const Size(1024, 900),
    );

    const columnLeft = (1024 - AppLayout.contentMaxWidth) / 2;
    final meta = find.text('${metaDate(1783917051)} · D3200');
    final label = find.text('文字稿');
    final firstPara = find.text(first);
    final secondPara = find.text(second);
    expect(meta, findsOneWidget);
    expect(label, findsOneWidget);
    expect(firstPara, findsOneWidget);
    expect(secondPara, findsOneWidget);

    // Hierarchy: 12 pt meta above the 13 pt reader label above the 16 pt
    // transcript body.
    final metaStyle = tester.widget<Text>(meta).style!;
    expect(metaStyle.fontSize, AppType.meta.fontSize);
    expect(metaStyle.fontWeight, AppType.meta.fontWeight);
    expect(metaStyle.color, AppColors.textMuted);
    final labelStyle = tester.renderObject<RenderParagraph>(label).text.style!;
    expect(labelStyle.fontSize, AppType.rowTitle.fontSize);
    expect(labelStyle.fontWeight, FontWeight.w500);
    expect(labelStyle.color, AppColors.textPrimary);
    final bodyStyle = tester.widget<Text>(firstPara).style!;
    expect(bodyStyle.fontSize, AppType.transcript.fontSize);
    expect(bodyStyle.color, AppColors.textBody);
    expect(bodyStyle.fontWeight, FontWeight.w400);
    expect(
      bodyStyle.fontSize! * bodyStyle.height!,
      closeTo(26, 0.01),
      reason: 'the transcript keeps the 16/26 reading rhythm',
    );
    expect(
      tester.getBottomLeft(meta).dy,
      lessThan(tester.getTopLeft(label).dy),
      reason: 'the meta line sits above the reader label',
    );
    expect(
      tester.getBottomLeft(label).dy,
      lessThan(tester.getTopLeft(firstPara).dy),
      reason: 'the reader label sits above the transcript body',
    );

    // The body is a centred 720 pt column with an 8 pt paragraph rhythm.
    for (final paragraph in [firstPara, secondPara]) {
      final rect = tester.getRect(paragraph);
      expect(rect.left, closeTo(columnLeft, 0.5));
      expect(rect.width, closeTo(AppLayout.contentMaxWidth, 0.5));
    }
    expect(
      tester.getTopLeft(secondPara).dy - tester.getBottomLeft(firstPara).dy,
      closeTo(AppSpacing.sm, 0.5),
      reason: 'paragraph rhythm is 8 pt',
    );
    final copyButton = find.ancestor(
      of: find.byTooltip('复制原文'),
      matching: find.byType(IconButton),
    );
    expect(copyButton, findsOneWidget);
    expect(
      tester.getTopRight(copyButton).dx,
      closeTo(columnLeft + AppLayout.contentMaxWidth, 0.5),
      reason: 'the copy action ends on the reading column right edge',
    );
    expect(tester.takeException(), isNull);
  });

  for (final variant in ['file', 'live']) {
    testWidgets('detail transport keeps a 1 px top separator ($variant)', (
      tester,
    ) async {
      const path = '/tmp/1783917051_访谈记录.wav';
      const reference = RecordingReference(fileId: 1783917051, path: path);
      final c = _RecordingController();
      c.views[reference.key] = RecordingViewData(
        reference: reference,
        path: path,
        title: '分隔线',
        text: '文字稿',
        audioLocked: variant == 'live',
        finalizing: variant == 'live',
      );
      addTearDown(c.dispose);
      await pump(
        tester,
        c,
        const RecordingDetailScreen(reference: reference),
        size: const Size(390, 844),
      );

      final anchor = variant == 'file'
          ? find.byType(InlinePlayer)
          : find.text('正在保存录音');
      expect(anchor, findsOneWidget);
      final separator = find.byWidgetPredicate((widget) {
        if (widget is! Container) return false;
        final decoration = widget.decoration;
        if (decoration is! BoxDecoration) return false;
        final border = decoration.border;
        if (border is! Border) return false;
        return border.top.width == 1 &&
            border.top.color == AppColors.border &&
            border.bottom == BorderSide.none &&
            border.left == BorderSide.none &&
            border.right == BorderSide.none;
      });
      expect(
        separator,
        findsOneWidget,
        reason: 'the transport owns one 1 px AppColors.border top edge',
      );
      final containerRect = tester.getRect(separator);
      expect(
        containerRect.bottom,
        closeTo(844, 0.5),
        reason: 'the transport stays pinned to the page bottom',
      );

      // The opaque bgCard Material is inset by the top border, so the
      // separator is actually painted instead of being covered.
      final materialFinder = find
          .ancestor(of: anchor, matching: find.byType(Material))
          .first;
      expect(tester.widget<Material>(materialFinder).color, AppColors.bgCard);
      expect(
        tester.getRect(materialFinder).top,
        closeTo(containerRect.top + 1, 0.5),
        reason: 'the Material starts below the 1 px separator',
      );
      if (variant == 'file') {
        // The player sits inside the Material with 10 pt top breathing room
        // below the 1 px separator and 14 pt bottom margin above the edge.
        expect(
          tester.getRect(anchor).top,
          closeTo(tester.getRect(materialFinder).top + 10, 0.5),
        );
        expect(
          tester.getRect(materialFinder).bottom - tester.getRect(anchor).bottom,
          closeTo(14, 0.5),
        );
      }
      expect(tester.takeException(), isNull);
    });
  }

  if (previewDirectory.isNotEmpty) {
    testWidgets('render recording UI previews', (tester) async {
      final c = _RecordingController();
      addTearDown(c.dispose);
      const paragraphs = [
        '今天的讨论先回顾了用户访谈。大家希望录音结束后，能快速找到重点，也能完整阅读较长的转写。',
        '我们决定把录音列表与阅读分开。首页保留清晰的标题和简短预览，点进录音后，再展开原文、译文和播放控制。',
        '接下来会在通勤、会议和面对面交流时试用。阅读旧内容时，新文字不会把页面拉回底部。需要跟上实时内容时，再点“最新内容”。',
        '语言下载完成后，可以在支持的 iPhone 上使用设备端转写与翻译。每段录音保留开始时选定的语言。',
      ];
      // Match the catalog's newest-first order. The first item must be
      // mounted even on a narrow screen at double text size.
      for (var i = 7; i >= 0; i--) {
        final path = '/tmp/${1783917051 + i}_访谈记录.wav';
        final reference = RecordingReference(
          fileId: 1783917051 + i,
          path: path,
        );
        c.exportedPaths.add(path);
        c.views[reference.key] = RecordingViewData(
          reference: reference,
          path: path,
          title: ['产品讨论', '访谈记录', '本周计划'][i % 3],
          text: paragraphs.join('\n\n'),
          sourceLanguage: 'zh-CN',
          translation: const RecordingTranslation(
            text: 'We reviewed the interviews and agreed to separate the recording library from the reading experience.',
            sourceLanguage: 'zh-CN',
            targetLanguage: 'en-US',
            provider: SttProvider.apple,
            sourceRevision: 1,
          ),
        );
      }
      for (final variant in [
        ('phone', const Size(390, 844), 1.0),
        ('wide', const Size(1024, 900), 1.0),
        ('large-text', const Size(320, 740), 2.0),
      ]) {
        await tester.pumpWidget(const SizedBox.shrink());
        await pump(
          tester,
          c,
          const AppShell(),
          size: variant.$2,
          scale: variant.$3,
        );
        await savePreview(tester, 'home-${variant.$1}');
        await tester.longPress(
          find.byKey(ValueKey('recording-row-${c.exportedPaths.first}')),
        );
        await tester.pumpAndSettle();
        await savePreview(tester, 'home-selection-${variant.$1}');
        await tester.tap(find.byTooltip('取消选择'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(ValueKey('recording-row-${c.exportedPaths.first}')),
        );
        await tester.pumpAndSettle();
        await savePreview(tester, 'detail-${variant.$1}');
        expect(tester.takeException(), isNull);
      }
    });
  }

  // ── 本地录音的事后转写入口 ─────────────────────────────────
  testWidgets('未配置 ASR 时更多菜单没有转写项（保持 STT 移除契约）', (tester) async {
    const path = '/tmp/1783917051_合同.wav';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '合同',
      path: path,
      text: '',
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();

    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is PopupMenuItem<String> && widget.value == 'transcribe',
      ),
      findsNothing,
      reason: 'owner 决定：未配置 ASR 时不渲染入口，而不是渲染禁用项',
    );
    expect(
      find.byType(PopupMenuItem<String>),
      findsNWidgets(5),
      reason: '无说话人时仍是重命名/保存录音/导出为 WAV/在 Finder 中显示/删除… 五项',
    );
  });

  testWidgets('配置 ASR 后更多菜单出现「转写」', (tester) async {
    const path = '/tmp/1783917051_合同.wav';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController()..asrConfiguredFlag = true;
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '合同',
      path: path,
      text: '',
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();

    final item = find.byWidgetPredicate(
      (widget) => widget is PopupMenuItem<String> && widget.value == 'transcribe',
    );
    expect(item, findsOneWidget);
    expect(tester.widget<PopupMenuItem<String>>(item).enabled, isTrue);
    expect(
      find.descendant(of: item, matching: find.text('转写')),
      findsOneWidget,
      reason: '没有文字稿时是「转写」',
    );

    await tester.tap(find.text('转写'));
    await tester.pumpAndSettle();

    expect(c.transcribeCalls, [path]);
    expect(find.text('已转写文字稿'), findsOneWidget, reason: 'outcome.message 进 SnackBar');
  });

  testWidgets('已有文字稿先弹二次确认，取消不上传', (tester) async {
    const path = '/tmp/1783917051_合同.wav';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController()..asrConfiguredFlag = true;
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '合同',
      path: path,
      text: '旧稿',
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(find.text('重新转写'), findsOneWidget, reason: '已有文字稿时是「重新转写」');
    await tester.tap(find.text('重新转写'));
    await tester.pumpAndSettle();

    expect(find.text('重新转写？'), findsOneWidget);
    expect(find.textContaining('覆盖现有文字稿'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('transcribe-cancel')));
    await tester.pumpAndSettle();

    expect(find.text('重新转写？'), findsNothing);
    expect(c.transcribeCalls, isEmpty, reason: '取消确认不得上传');
  });

  testWidgets('转写中显示进度行并可取消', (tester) async {
    const path = '/tmp/102.wav';
    const reference = RecordingReference(fileId: 102, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '录音',
      path: path,
      text: '',
    );
    c.transcription.value = LocalTranscriptionProgress(
      fileId: 102,
      path: path,
      fraction: 0.42,
      uploadedChunks: 1,
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    expect(
      find.byKey(const ValueKey('local-transcription-progress')),
      findsOneWidget,
    );
    expect(find.text('转写中 42%'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('local-transcription-cancel')),
    );
    // The cancelled state renders an indeterminate progress bar, so settle
    // only one frame instead of waiting for a repeating animation.
    await tester.pump();
    expect(c.cancelTranscriptionCalls, 1);

    c.transcription.value = null;
    c.notifyListeners();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('local-transcription-progress')),
      findsNothing,
    );
    expect(find.textContaining('转写中'), findsNothing);
  });

  testWidgets('.opus.bin 行的转写项禁用并说明原因', (tester) async {
    const path = '/tmp/1783917051_Raw.opus.bin';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController()..asrConfiguredFlag = true;
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '加密录音',
      path: path,
      text: '',
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    final item = find.byWidgetPredicate(
      (widget) => widget is PopupMenuItem<String> && widget.value == 'transcribe',
    );
    expect(item, findsOneWidget);
    expect(
      tester.widget<PopupMenuItem<String>>(item).enabled,
      isFalse,
      reason: '加密未解密的行不可转写',
    );
    await tester.tap(find.text('转写'));
    await tester.pumpAndSettle();
    expect(c.transcribeCalls, isEmpty);
    expect(find.text('转写'), findsOneWidget, reason: '禁用的菜单项不关闭菜单');
  });

  // ── 实时计时：内嵌 live hero 的局部 1 Hz 时钟 ─────────────────
  testWidgets('live hero shows a 1 Hz elapsed clock without controller notify', (
    tester,
  ) async {
    const reference = RecordingReference(sessionId: 'embedded-live-timer');
    final c = _RecordingController()
      ..connected = true
      ..recording = true
      ..elapsedValue = const Duration(minutes: 1, seconds: 5);
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '计时录音',
      text: '实时文字',
      live: true,
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
    );

    final timer = find.byKey(const ValueKey('recording-detail-live-timer'));
    expect(timer, findsOneWidget);
    final text = tester.widget<Text>(timer);
    expect(text.data, '00:01:05');
    expect(text.maxLines, 1);
    final style = text.style!;
    expect(style.fontSize, AppType.timer.fontSize);
    expect(style.fontWeight, AppType.timer.fontWeight);
    expect(style.color, AppThemeColors.light.onLiveHero);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('recording-detail-live-hero')),
        matching: find.text('录音中'),
      ),
      findsOneWidget,
    );

    var notifies = 0;
    c.addListener(() => notifies++);
    c.elapsedValue = const Duration(minutes: 1, seconds: 6);
    await tester.pump(const Duration(milliseconds: 600));
    expect(
      find.text('00:01:05'),
      findsOneWidget,
      reason: 'the hero timer must refresh at 1 Hz, not at a sub-second cadence',
    );
    await tester.pump(const Duration(milliseconds: 1000));
    expect(find.text('00:01:06'), findsOneWidget);
    expect(find.text('00:01:05'), findsNothing);
    expect(
      notifies,
      0,
      reason: 'a local leaf timer must not notify the controller',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'live hero shows a read-only note for device-started takes and stops when elapsed clears',
    (tester) async {
      const reference = RecordingReference(sessionId: 'embedded-device-take');
      final c = _RecordingController()
        ..connected = true
        ..recording = true
        ..deviceTake = true
        ..controllable = false;
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        title: '设备按键录音',
        text: '实时文字',
        live: true,
      );
      addTearDown(c.dispose);
      expect(c.isDeviceButtonTake, isTrue);
      expect(c.activeTakeReadOnly, isTrue);
      await pump(
        tester,
        c,
        const Scaffold(
          body: RecordingDetailScreen(reference: reference, embedded: true),
        ),
        size: const Size(700, 600),
      );

      final timer = find.byKey(const ValueKey('recording-detail-live-timer'));
      final noteTitle = find.byKey(
        const ValueKey('recording-detail-live-note-title'),
      );
      final noteHint = find.byKey(
        const ValueKey('recording-detail-live-note-hint'),
      );
      final pause = find.byKey(const ValueKey('pause-recording'));
      final stop = find.byKey(const ValueKey('stop-recording'));
      const reason = '本次录音由设备按键发起，请在录音豆上操作';
      expect(timer, findsNothing);
      expect(noteTitle, findsOneWidget);
      expect(find.text('设备按键发起'), findsOneWidget);
      expect(noteHint, findsOneWidget);
      expect(find.text('请在录音豆上按键结束，设备原文件自动保留'), findsOneWidget);
      expect(tester.widget<IconButton>(pause).onPressed, isNull);
      expect(tester.widget<TextButton>(stop).onPressed, isNull);
      expect(tester.widget<IconButton>(pause).tooltip, reason);
      expect(find.byTooltip(reason), findsNWidgets(2));
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('recording-detail-live-hero')),
          matching: find.text('录音中'),
        ),
        findsOneWidget,
      );

      c.elapsedValue = const Duration(seconds: 1);
      c.notifyListeners();
      await tester.pump();
      expect(timer, findsOneWidget);
      expect(find.text('00:00:01'), findsOneWidget);
      expect(noteTitle, findsNothing);
      expect(noteHint, findsNothing);
      expect(tester.widget<IconButton>(pause).onPressed, isNull);
      expect(tester.widget<TextButton>(stop).onPressed, isNull);
      expect(tester.widget<IconButton>(pause).tooltip, reason);
      expect(find.byTooltip(reason), findsNWidgets(2));

      c.elapsedValue = null;
      c.notifyListeners();
      await tester.pump();
      expect(timer, findsNothing);
      expect(noteTitle, findsOneWidget);
      expect(find.text('设备按键发起'), findsOneWidget);
      expect(noteHint, findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('live hero formats a multi-hour elapsed time as h:mm:ss', (
    tester,
  ) async {
    const reference = RecordingReference(sessionId: 'embedded-live-timer-hours');
    final c = _RecordingController()
      ..connected = true
      ..recording = true
      ..elapsedValue = const Duration(hours: 1, minutes: 2, seconds: 3);
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '长录音',
      text: '实时文字',
      live: true,
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
    );

    expect(
      find.byKey(const ValueKey('recording-detail-live-timer')),
      findsOneWidget,
    );
    expect(find.text('01:02:03'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets('live hero timer fits a 480 pt pane at 2.0 text scale', (
    tester,
  ) async {
    const reference = RecordingReference(
      sessionId: 'embedded-live-timer-480',
    );
    final c = _RecordingController()
      ..connected = true
      ..recording = true
      ..elapsedValue = const Duration(hours: 1, minutes: 2, seconds: 3);
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '一个足够长的录音标题，用于检查最窄内嵌窗口在 2 倍字号下不溢出',
      text: '实时文字',
      live: true,
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(480, 700),
      scale: 2.0,
    );

    expect(
      find.byKey(const ValueKey('recording-detail-live-timer')),
      findsOneWidget,
    );
    expect(find.text('01:02:03'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('live hero cancels its timer when the take pauses', (
    tester,
  ) async {
    const reference = RecordingReference(
      sessionId: 'embedded-live-timer-pause',
    );
    final c = _RecordingController()
      ..connected = true
      ..recording = true
      ..elapsedValue = const Duration(seconds: 5);
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '计时暂停',
      text: '实时文字',
      live: true,
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
    );
    expect(
      find.byKey(const ValueKey('recording-detail-live-timer')),
      findsOneWidget,
    );

    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: '计时暂停',
      text: '实时文字',
      paused: true,
    );
    c.recording = false;
    c.notifyListeners();
    await tester.pump();

    expect(
      find.byKey(const ValueKey('recording-detail-live-timer')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('recording-detail-pane-header')),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  // ── 头部间距与工具栏内边距 ───────────────────────────────────
  testWidgets('pane header is 66 pt with 12/4/6 spacing and an 8 pt toolbar', (
    tester,
  ) async {
    const reference = RecordingReference(fileId: 99, path: '/tmp/99.wav');
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: '/tmp/99.wav',
      title: '头部间距',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
    );

    final header = find.byKey(const ValueKey('recording-detail-pane-header'));
    expect(header, findsOneWidget);
    expect(tester.getSize(header).height, 66);
    final title = find.text('头部间距');
    final meta = find.textContaining('D3200');
    expect(meta, findsOneWidget);
    expect(
      tester.getTopLeft(meta).dy - tester.getBottomLeft(title).dy,
      closeTo(AppSpacing.xs, 0.5),
      reason: 'title and meta are separated by 4 pt',
    );
    final padding = tester.widget<Padding>(
      find.descendant(of: header, matching: find.byType(Padding)).first,
    );
    expect(
      padding.padding,
      const EdgeInsets.fromLTRB(
        20,
        AppSpacing.md,
        20,
        AppLayout.detailHeaderBottomGap,
      ),
      reason: 'the pane header keeps 12 pt top and 6 pt bottom padding',
    );
    final toolbar = find.byKey(
      const ValueKey('recording-detail-reader-toolbar'),
    );
    expect(toolbar, findsOneWidget);
    expect(
      tester.widget<Padding>(toolbar).padding,
      const EdgeInsets.symmetric(horizontal: 20, vertical: AppSpacing.sm),
      reason: 'the reader toolbar has 8 pt vertical padding',
    );
    expect(tester.takeException(), isNull);
  });

  for (final width in [480.0, 700.0]) {
    testWidgets(
      'embedded detail header fits ${width.toInt()} wide at 2.0 text scale with duration meta',
      (tester) async {
        const path = '/tmp/1783917051_访谈记录.opus';
        const reference = RecordingReference(
          fileId: 1783917051,
          path: path,
        );
        final c = _RecordingController()
          ..localDurations[path] = const Duration(minutes: 2, seconds: 5);
        c.views[reference.key] = const RecordingViewData(
          reference: reference,
          path: path,
          title: '2026-11-20 项目复盘会议录音（第三轮修订版，包含全部发言人）.opus',
          text: '文字稿内容',
        );
        addTearDown(c.dispose);
        await pump(
          tester,
          c,
          const Scaffold(
            body: RecordingDetailScreen(reference: reference, embedded: true),
          ),
          size: Size(width, 700),
          scale: 2.0,
        );

        final header = find.byKey(
          const ValueKey('recording-detail-pane-header'),
        );
        expect(header, findsOneWidget);
        expect(tester.getSize(header).height, greaterThanOrEqualTo(66));
        expect(
          find.text('${metaDate(1783917051)} · D3200 · 02:05'),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  // ── 详情头部的录音时长 ───────────────────────────────────────
  testWidgets('detail meta appends the cached local duration in both layouts', (
    tester,
  ) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    for (final embedded in [false, true]) {
      final c = _RecordingController()
        ..localDurations[path] = const Duration(minutes: 2, seconds: 5);
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        path: path,
        title: '时长',
        text: '文字稿',
      );
      addTearDown(c.dispose);
      final child = embedded
          ? const Scaffold(
              body: RecordingDetailScreen(
                reference: reference,
                embedded: true,
              ),
            )
          : const RecordingDetailScreen(reference: reference);
      await pump(
        tester,
        c,
        child,
        size: embedded ? const Size(700, 600) : const Size(390, 844),
      );
      final meta = find.text('${metaDate(1783917051)} · D3200 · 02:05');
      expect(
        meta,
        findsOneWidget,
        reason: embedded ? 'embedded meta' : 'narrow meta',
      );
      expect(find.text('${metaDate(1783917051)} · D3200'), findsNothing);
      expect(tester.widget<Text>(meta).maxLines, 1);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('detail meta prefers the loaded player duration over the cache', (
    tester,
  ) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController()
      ..localDurations[path] = const Duration(minutes: 2, seconds: 5)
      ..playingPath = path
      ..duration = const Duration(minutes: 3, seconds: 7);
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '时长',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
      size: const Size(390, 844),
    );

    expect(
      find.text('${metaDate(1783917051)} · D3200 · 03:07'),
      findsOneWidget,
    );
    expect(find.text('${metaDate(1783917051)} · D3200 · 02:05'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('detail meta formats hour-long durations as h:mm:ss', (
    tester,
  ) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController()
      ..localDurations[path] = const Duration(hours: 1, minutes: 2, seconds: 3);
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '时长',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
      size: const Size(390, 844),
    );

    expect(
      find.text('${metaDate(1783917051)} · D3200 · 1:02:03'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'detail meta omits duration while a take is live, paused or finalizing',
    (tester) async {
      const path = '/tmp/1783917051_访谈记录.opus';
      final cases = <(String, bool, bool, bool, String)>[
        ('live', true, false, false, '录音中 · soundcore Work'),
        ('paused', false, true, false, '已暂停 · soundcore Work'),
        ('finalizing', false, false, true, '正在保存 · soundcore Work'),
      ];
      for (final item in cases) {
        final reference = RecordingReference(
          sessionId: 'meta-duration-${item.$1}',
          path: path,
        );
        final c = _RecordingController()
          ..localDurations[path] = const Duration(minutes: 2, seconds: 5);
        c.views[reference.key] = RecordingViewData(
          reference: reference,
          path: path,
          title: '录音中',
          text: '文字稿',
          live: item.$2,
          paused: item.$3,
          finalizing: item.$4,
        );
        addTearDown(c.dispose);
        await pump(
          tester,
          c,
          RecordingDetailScreen(reference: reference),
          size: const Size(390, 844),
        );

        expect(
          find.text(item.$5),
          findsOneWidget,
          reason: '${item.$1} meta keeps its base copy',
        );
        expect(
          find.textContaining('02:05'),
          findsNothing,
          reason: '${item.$1} must not append a local duration',
        );
        expect(tester.takeException(), isNull);
      }
    },
  );

  // ── 「…」菜单：在 Finder 中显示与删除 ──────────────────────────
  testWidgets('更多菜单：本地录音提供在 Finder 中显示与删除', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '菜单',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(find.byType(PopupMenuItem<String>), findsNWidgets(5));
    expect(menuItemEnabled(tester, '在 Finder 中显示'), isTrue);
    expect(menuItemEnabled(tester, '删除…'), isTrue);
    expect(find.text('转写'), findsNothing);
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('删除确认使用单条录音文案且取消不会删除', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController()..exportedPaths.add(path);
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '删除确认',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除…'));
    await tester.pumpAndSettle();

    final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
    expect(
      dialog.scrollable,
      isTrue,
      reason: 'the confirmation copy must scroll at large text scales',
    );
    expect(find.text('删除这个本地录音？'), findsOneWidget);
    expect(
      find.text(
        '将永久删除这个本地录音，以及对应的文字稿/说话人姓名/翻译；'
        '同一录音的 .wav/.opus/.ogg/.opus.bin 副本会一并删除。此操作无法撤销。',
      ),
      findsOneWidget,
    );
    final cancel = find.byKey(
      const ValueKey('recording-detail-delete-cancel'),
    );
    final confirm = find.byKey(
      const ValueKey('recording-detail-delete-confirm'),
    );
    expect(cancel, findsOneWidget);
    expect(confirm, findsOneWidget);
    expect(
      find.descendant(of: cancel, matching: find.text('取消')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: confirm, matching: find.text('删除')),
      findsOneWidget,
    );

    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(c.localDeleteCalls, isEmpty);
    expect(c.exportedPaths, contains(path));
    expect(tester.takeException(), isNull);
  });

  testWidgets('删除确认在最窄窗口 2 倍字号下不溢出', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '删除确认大字号',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
      size: const Size(390, 844),
      scale: 2.0,
    );

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除…'));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('删除这个本地录音？'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(
      find.byKey(const ValueKey('recording-detail-delete-cancel')),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('确认删除后移除本地文件、提示结果并从窄窗详情返回列表', (
    tester,
  ) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController()..exportedPaths.add(path);
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '待删除',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pumpPushedDetail(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
      size: const Size(390, 844),
    );

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除…'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('recording-detail-delete-confirm')),
    );
    await tester.pumpAndSettle();

    expect(c.localDeleteCalls.single, [path]);
    expect(c.exportedPaths, isNot(contains(path)));
    expect(find.text('已删除 1 个录音'), findsOneWidget);
    expect(
      find.byType(RecordingDetailScreen),
      findsNothing,
      reason: 'a pushed narrow detail returns to the list after deletion',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('删除后内嵌面板与根窄窗详情都不返回上一页', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    for (final embedded in [true, false]) {
      final c = _RecordingController()..exportedPaths.add(path);
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        path: path,
        title: '删除后不返回',
        text: '文字稿',
      );
      addTearDown(c.dispose);
      final child = embedded
          ? const Scaffold(
              body: RecordingDetailScreen(
                reference: reference,
                embedded: true,
              ),
            )
          : const RecordingDetailScreen(reference: reference);
      await pump(
        tester,
        c,
        child,
        size: embedded ? const Size(700, 600) : const Size(390, 844),
      );

      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除…'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('recording-detail-delete-confirm')),
      );
      await tester.pumpAndSettle();

      expect(c.localDeleteCalls.single, [path]);
      expect(
        find.byType(RecordingDetailScreen),
        findsOneWidget,
        reason: embedded
            ? 'the embedded pane stays in place'
            : 'a root route has nothing to pop',
      );
      expect(find.text('已删除 1 个录音'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('删除失败提示重试且不离开详情', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    for (final mode in ['failed-list', 'path-kept']) {
      final c = _RecordingController()..exportedPaths.add(path);
      if (mode == 'failed-list') {
        c.deleteFails = true;
      } else {
        c.deleteLeavesExportedPath = true;
      }
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        path: path,
        title: '删除失败',
        text: '文字稿',
      );
      addTearDown(c.dispose);
      await pumpPushedDetail(
        tester,
        c,
        const RecordingDetailScreen(reference: reference),
        size: const Size(390, 844),
      );

      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除…'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('recording-detail-delete-confirm')),
      );
      await tester.pumpAndSettle();

      expect(c.localDeleteCalls.length, 1, reason: mode);
      expect(find.text('删除失败，请重试'), findsOneWidget, reason: mode);
      expect(find.text('已删除 1 个录音'), findsNothing, reason: mode);
      expect(
        find.byType(RecordingDetailScreen),
        findsOneWidget,
        reason: '$mode keeps the detail open',
      );
      expect(c.exportedPaths, contains(path), reason: mode);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('删除进行中再次选择删除不会重复调用', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController()
      ..exportedPaths.add(path)
      ..deleteGate = Completer<void>();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '删除中',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
    );

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除…'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('recording-detail-delete-confirm')),
    );
    await tester.pumpAndSettle();
    expect(c.localDeleteCalls.length, 1);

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
    expect(c.localDeleteCalls.length, 1);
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
    expect(c.localDeleteCalls.length, 1);
    expect(c.exportedPaths, isNot(contains(path)));
    expect(find.text('已删除 1 个录音'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('删除项在转写、忙碌、导出、音频锁定或未结束的 take 下禁用', (
    tester,
  ) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);

    Future<void> checkDisabled({
      required String reason,
      required void Function(_RecordingController c) configure,
      RecordingViewData? view,
    }) async {
      final c = _RecordingController();
      c.views[reference.key] =
          view ??
          const RecordingViewData(
            reference: reference,
            path: path,
            title: '菜单状态',
            text: '文字稿',
          );
      configure(c);
      addTearDown(c.dispose);
      await pump(tester, c, const RecordingDetailScreen(reference: reference));
      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      expect(menuItemEnabled(tester, '删除…'), isFalse, reason: reason);
      expect(
        menuItemEnabled(tester, '在 Finder 中显示'),
        isTrue,
        reason: '$reason: reveal stays independent of delete',
      );
      await tester.pumpWidget(const SizedBox.shrink());
    }

    await checkDisabled(
      reason: 'audioLocked disables destructive actions',
      view: const RecordingViewData(
        reference: reference,
        path: path,
        title: '锁定',
        text: '文字稿',
        audioLocked: true,
      ),
      configure: (_) {},
    );
    await checkDisabled(
      reason: 'a transcription of this file blocks deletion',
      configure: (c) => c.transcription.value = LocalTranscriptionProgress(
        fileId: 1783917051,
        path: path,
        fraction: 0.4,
        uploadedChunks: 1,
      ),
    );
    await checkDisabled(
      reason: 'busy phase',
      configure: (c) => c.phase = AppPhase.busy,
    );
    await checkDisabled(
      reason: 'exporting',
      configure: (c) => c.exportingFlag = true,
    );
    await checkDisabled(
      reason: 'Wi-Fi export session',
      configure: (c) => c.wifiExportFlag = true,
    );
    await checkDisabled(
      reason: 'auto transfer',
      configure: (c) => c.autoTransferFlag = true,
    );
    await checkDisabled(
      reason: 'active BLE download',
      configure: (c) => c.downloadingId = 1783917051,
    );
    await checkDisabled(
      reason: 'paused take',
      view: const RecordingViewData(
        reference: reference,
        path: path,
        title: '暂停',
        text: '文字稿',
        paused: true,
      ),
      configure: (_) {},
    );
    await checkDisabled(
      reason: 'finalizing take',
      view: const RecordingViewData(
        reference: reference,
        path: path,
        title: '保存中',
        text: '文字稿',
        finalizing: true,
      ),
      configure: (_) {},
    );
    await checkDisabled(
      reason: 'live take',
      view: const RecordingViewData(
        reference: reference,
        path: path,
        title: '录音中',
        text: '文字稿',
        live: true,
      ),
      configure: (_) {},
    );
    await checkDisabled(
      reason: 'unknown device take',
      view: const RecordingViewData(
        reference: reference,
        path: path,
        title: '待确认',
        text: '文字稿',
      ),
      configure: (c) {
        c.unknownTake = true;
        c._current = reference;
      },
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('其他录音的转写不阻止删除，取消后删除项恢复可用', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '菜单状态',
      text: '文字稿',
    );
    c.transcription.value = const LocalTranscriptionProgress(
      fileId: 999,
      path: '/tmp/999.wav',
      fraction: 0.5,
      uploadedChunks: 1,
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(menuItemEnabled(tester, '删除…'), isTrue);
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();

    c.transcription.value = const LocalTranscriptionProgress(
      fileId: 1783917051,
      path: path,
      fraction: 0.4,
      uploadedChunks: 1,
    );
    c.notifyListeners();
    await tester.pump();
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(menuItemEnabled(tester, '删除…'), isFalse);
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();

    c.transcription.value = null;
    c.notifyListeners();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(menuItemEnabled(tester, '删除…'), isTrue);
    expect(tester.takeException(), isNull);
  });

  // ── 详情页键盘控播放 ─────────────────────────────────────────
  testWidgets('内嵌详情键盘：空格切换播放，左右方向键各跳 5 秒', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '键盘',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
    );
    detailFocusFor(tester, reference).requestFocus();
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(c.playCalls, [path]);
    expect(c.playFileIds, [1783917051]);
    expect(c.playingPath, path);
    expect(c.isPlaying, isTrue);
    expect(c.seeks, isEmpty);

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(c.playCalls.length, 2);
    expect(c.isPlaying, isFalse);

    c
      ..position = const Duration(seconds: 10)
      ..duration = const Duration(seconds: 60);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(c.seeks, const [Duration(seconds: -5), Duration(seconds: 5)]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄窗详情也响应空格播放', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '键盘窄窗',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pumpPushedDetail(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
      size: const Size(390, 844),
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(c.playCalls, [path]);
    expect(c.playingPath, path);
    expect(tester.takeException(), isNull);
  });

  testWidgets('详情键盘不拦截输入框里的空格', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '输入框',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重命名'));
    await tester.pumpAndSettle();
    final input = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    expect(input, findsOneWidget);
    await tester.enterText(input, '新名字');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();

    expect(
      c.playCalls,
      isEmpty,
      reason: 'typing in a dialog field must not trigger detail playback',
    );
    final editable = tester.widget<EditableText>(
      find.descendant(of: input, matching: find.byType(EditableText)),
    );
    expect(editable.focusNode.hasFocus, isTrue);
    expect(tester.widget<TextField>(input).controller!.text, '新名字');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('文本选区存在时 Space 与方向键不拦截，清除后恢复', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '选区',
      text: '一段可以选中的文字稿',
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
    );

    final detailFocus = detailFocusFor(tester, reference);
    final region = tester.state<SelectionAreaState>(
      find.descendant(
        of: find.byKey(const ValueKey('source-reader')),
        matching: find.byType(SelectionArea),
      ),
    );
    region.selectableRegion.selectAll();
    await tester.pump();
    detailFocus.requestFocus();
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(
      c.playCalls,
      isEmpty,
      reason: 'an active text selection suppresses the detail play shortcut',
    );

    c
      ..playingPath = path
      ..position = const Duration(seconds: 10)
      ..duration = const Duration(seconds: 60);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(
      c.seeks,
      isEmpty,
      reason: 'an active text selection suppresses the detail seek shortcuts',
    );

    region.selectableRegion.clearSelection();
    await tester.pump();
    detailFocus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(
      c.playCalls,
      [path],
      reason: 'clearing the selection restores the shortcut',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('译文选区只在译文面板显示时拦截快捷键', (tester) async {
    const path = '/tmp/102.wav';
    const reference = RecordingReference(fileId: 102, path: path);
    final c = _RecordingController();
    c.views[reference.key] = RecordingViewData(
      reference: reference,
      path: path,
      title: '双语',
      text: '原文内容',
      translation: RecordingTranslation(
        text: 'Translated text',
        sourceLanguage: 'zh',
        targetLanguage: 'en',
        provider: SttProvider.apple,
        sourceRevision: 1,
      ),
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
    );

    await tester.tap(find.text('译文'));
    await tester.pumpAndSettle();
    final detailFocus = detailFocusFor(tester, reference);
    final region = tester.state<SelectionAreaState>(
      find.descendant(
        of: find.byKey(const ValueKey('translation-reader')),
        matching: find.byType(SelectionArea),
      ),
    );
    region.selectableRegion.selectAll();
    await tester.pump();
    detailFocus.requestFocus();
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(c.playCalls, isEmpty);

    await tester.tap(find.text('原文'));
    await tester.pumpAndSettle();
    detailFocus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(
      c.playCalls,
      [path],
      reason: 'the hidden translation selection must not block the source pane',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('焦点在按钮或播放键上时空格只激活该控件', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '控件焦点',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
    );

    final copyIcon = appIcon(AppGlyph.copy);
    expect(copyIcon, findsOneWidget);
    final copyFocus = Focus.of(tester.element(copyIcon));
    copyFocus.requestFocus();
    await tester.pump();
    expect(FocusManager.instance.primaryFocus, same(copyFocus));
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(
      c.playCalls,
      isEmpty,
      reason:
          'space on a focused button activates that button, not the detail play shortcut',
    );
    expect(copied, '文字稿');
    expect(find.text('已复制原文'), findsOneWidget);

    final playIcon = appIcon(AppGlyph.play);
    expect(playIcon, findsOneWidget);
    final playFocus = Focus.of(tester.element(playIcon));
    playFocus.requestFocus();
    await tester.pump();
    expect(FocusManager.instance.primaryFocus, same(playFocus));
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(
      c.playCalls,
      [path],
      reason: 'the play control activates exactly once',
    );
    expect(c.playingPath, path);
    expect(tester.takeException(), isNull);

    final sliderDetector = tester.widget<FocusableActionDetector>(
      find
          .descendant(
            of: find.byType(Slider),
            matching: find.byType(FocusableActionDetector),
          )
          .first,
    );
    final sliderFocus = sliderDetector.focusNode!;
    sliderFocus.requestFocus();
    await tester.pump();
    expect(FocusManager.instance.primaryFocus, same(sliderFocus));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(
      c.seeks,
      isEmpty,
      reason: 'arrow keys on a focused slider stay with the slider',
    );
    expect(c.seeksTo, isNotEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('焦点在滑块上时空格不触发详情播放快捷键', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '滑块焦点',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
    );

    final playIcon = appIcon(AppGlyph.play);
    expect(playIcon, findsOneWidget);
    await tester.tap(playIcon);
    await tester.pumpAndSettle();
    expect(c.playCalls, [path]);
    expect(c.isPlaying, isTrue);

    final sliderDetector = tester.widget<FocusableActionDetector>(
      find
          .descendant(
            of: find.byType(Slider),
            matching: find.byType(FocusableActionDetector),
          )
          .first,
    );
    final sliderFocus = sliderDetector.focusNode!;
    sliderFocus.requestFocus();
    await tester.pump();
    expect(FocusManager.instance.primaryFocus, same(sliderFocus));
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(
      c.playCalls,
      [path],
      reason:
          'space on a focused slider stays with the slider and must not fall '
          'through to the detail play shortcut',
    );
    expect(c.isPlaying, isTrue);
    expect(c.seeks, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('带修饰键的空格与方向键不触发详情快捷键', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '修饰键',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
    );
    detailFocusFor(tester, reference).requestFocus();
    await tester.pump();

    for (final modifier in const [
      LogicalKeyboardKey.metaLeft,
      LogicalKeyboardKey.controlLeft,
      LogicalKeyboardKey.altLeft,
      LogicalKeyboardKey.shiftLeft,
    ]) {
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyUpEvent(modifier);
      await tester.pump();
    }
    expect(c.playCalls, isEmpty);
    expect(c.seeks, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('方向键只在本录音已加载且可跳转时生效', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController()
      ..localDurations[path] = const Duration(minutes: 2, seconds: 5);
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '跳转',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
    );
    detailFocusFor(tester, reference).requestFocus();
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(c.seeks, isEmpty, reason: 'no track is loaded');

    c
      ..playingPath = '/tmp/other.wav'
      ..duration = const Duration(seconds: 60)
      ..position = const Duration(seconds: 10);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(c.seeks, isEmpty, reason: 'another track is loaded');

    c
      ..playingPath = path
      ..duration = Duration.zero
      ..position = Duration.zero;
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(c.seeks, isEmpty, reason: 'a zero-length track cannot seek');

    c.position = const Duration(seconds: 5);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(c.seeks, const [Duration(seconds: -5)]);

    c
      ..duration = const Duration(seconds: 60)
      ..position = Duration.zero;
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(c.seeks, const [Duration(seconds: -5), Duration(seconds: 5)]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('未就绪、未结束的 take、加密文件或无路径时不响应快捷键', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    const rawPath = '/tmp/1783917051_Raw.opus.bin';
    const rawReference = RecordingReference(
      fileId: 1783917051,
      path: rawPath,
    );
    const noPathReference = RecordingReference(fileId: 1783917051);

    Future<void> checkIgnored({
      required String reason,
      required RecordingReference ref,
      required RecordingViewData view,
      void Function(_RecordingController c)? configure,
      String seededPath = path,
    }) async {
      final c = _RecordingController();
      c.views[ref.key] = view;
      c.localDurations[seededPath] = const Duration(minutes: 2, seconds: 5);
      configure?.call(c);
      addTearDown(c.dispose);
      await pump(
        tester,
        c,
        RecordingDetailScreen(reference: ref),
        size: const Size(390, 844),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(c.playCalls, isEmpty, reason: reason);
      expect(c.seeks, isEmpty, reason: reason);
      await tester.pumpWidget(const SizedBox.shrink());
    }

    void loaded(_RecordingController c) {
      c
        ..playingPath = path
        ..duration = const Duration(seconds: 60)
        ..position = const Duration(seconds: 10)
        ..isPlaying = true;
    }

    await checkIgnored(
      reason: 'audioLocked rows cannot play or seek',
      ref: reference,
      view: const RecordingViewData(
        reference: reference,
        path: path,
        title: '锁定',
        text: '文字稿',
        audioLocked: true,
      ),
      configure: loaded,
    );
    await checkIgnored(
      reason: 'paused take',
      ref: reference,
      view: const RecordingViewData(
        reference: reference,
        path: path,
        title: '暂停',
        text: '文字稿',
        paused: true,
      ),
      configure: loaded,
    );
    await checkIgnored(
      reason: 'finalizing take',
      ref: reference,
      view: const RecordingViewData(
        reference: reference,
        path: path,
        title: '保存中',
        text: '文字稿',
        finalizing: true,
      ),
      configure: loaded,
    );
    await checkIgnored(
      reason: 'live take',
      ref: reference,
      view: const RecordingViewData(
        reference: reference,
        path: path,
        title: '录音中',
        text: '文字稿',
        live: true,
      ),
      configure: loaded,
    );
    await checkIgnored(
      reason: 'encrypted raw bytes cannot play or seek',
      ref: rawReference,
      view: const RecordingViewData(
        reference: rawReference,
        path: rawPath,
        title: '加密',
        text: '文字稿',
      ),
      seededPath: rawPath,
      configure: (c) => c
        ..playingPath = rawPath
        ..duration = const Duration(seconds: 60)
        ..position = const Duration(seconds: 10)
        ..isPlaying = true,
    );
    await checkIgnored(
      reason: 'a device-only row has no local file',
      ref: noPathReference,
      view: const RecordingViewData(
        reference: noPathReference,
        title: '设备',
        text: '文字稿',
      ),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('空格忽略重复与抬起，方向键允许重复', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '重复键',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
    );
    detailFocusFor(tester, reference).requestFocus();
    await tester.pump();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(c.playCalls.length, 1);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(
      c.playCalls.length,
      1,
      reason: 'holding space must not toggle playback repeatedly',
    );
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(c.playCalls.length, 1);

    c
      ..playingPath = path
      ..duration = const Duration(seconds: 60)
      ..position = const Duration(seconds: 10);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(c.seeks, const [Duration(seconds: 5), Duration(seconds: 5)]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('空格播放失败时弹出新的错误提示', (tester) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783917051, path: path);
    final c = _RecordingController()..playError = '找不到录音，请重新下载';
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '播放失败',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(700, 600),
    );
    detailFocusFor(tester, reference).requestFocus();
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(c.playCalls, [path]);
    expect(find.text('找不到录音，请重新下载'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  // ── 转写取消的状态与提示 ─────────────────────────────────────
  testWidgets('取消转写时显示不确定进度并禁用取消按钮', (tester) async {
    const path = '/tmp/102.wav';
    const reference = RecordingReference(fileId: 102, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '录音',
      text: '',
    );
    c.transcription.value = const LocalTranscriptionProgress(
      fileId: 102,
      path: path,
      fraction: 0.42,
      uploadedChunks: 1,
      cancelling: true,
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
      settle: false,
    );

    expect(
      find.byKey(const ValueKey('local-transcription-progress')),
      findsOneWidget,
    );
    expect(find.text('正在取消转写…'), findsOneWidget);
    expect(find.text('转写中 42%'), findsNothing);
    expect(find.textContaining('转写中'), findsNothing);
    final progress = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(
      progress.value,
      isNull,
      reason: 'cancelling replaces the old fraction with indeterminate progress',
    );
    final cancel = find.byKey(const ValueKey('local-transcription-cancel'));
    expect(tester.widget<TextButton>(cancel).onPressed, isNull);
    expect(
      find.descendant(of: cancel, matching: find.text('正在取消…')),
      findsOneWidget,
    );
    await tester.tap(cancel);
    await tester.pump();
    expect(c.cancelTranscriptionCalls, 0);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('转写取消中的不确定进度在减弱动态效果时不再排帧', (tester) async {
    const path = '/tmp/102.wav';
    const reference = RecordingReference(fileId: 102, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '录音',
      text: '',
    );
    c.transcription.value = const LocalTranscriptionProgress(
      fileId: 102,
      path: path,
      fraction: 0.42,
      uploadedChunks: 1,
      cancelling: true,
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
      disableAnimations: true,
      settle: false,
    );
    await tester.pump(const Duration(milliseconds: 300));

    final progress = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(progress.value, isNull);
    expect(
      tester.binding.hasScheduledFrame,
      isFalse,
      reason: '减弱动态效果时转写取消中的不确定进度不得持续驱动帧调度',
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('取消转写后显示已取消转写且不残留进度或完成提示', (tester) async {
    const path = '/tmp/105.wav';
    const reference = RecordingReference(fileId: 105, path: path);
    final c = _RecordingController()
      ..asrConfiguredFlag = true
      ..transcribeGate = Completer<void>()
      ..transcribeOutcome = const LocalTranscriptionOutcome(
        status: LocalTranscriptionStatus.cancelled,
        message: '取消请求已处理',
      );
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '取消转写',
      text: '',
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('转写'));
    await tester.pumpAndSettle();
    expect(c.transcribeCalls, [path]);

    c.transcription.value = const LocalTranscriptionProgress(
      fileId: 105,
      path: path,
      fraction: 0.42,
      uploadedChunks: 1,
    );
    await tester.pump();
    expect(find.text('转写中 42%'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey('local-transcription-cancel')),
    );
    await tester.pump();
    expect(c.cancelTranscriptionCalls, 1);
    expect(find.text('正在取消转写…'), findsOneWidget);
    expect(find.text('正在取消…'), findsOneWidget);
    expect(
      tester.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator),
      ).value,
      isNull,
    );
    expect(find.text('转写中 42%'), findsNothing);

    c.transcribeGate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('已取消转写'), findsOneWidget);
    expect(
      find.text('取消请求已处理'),
      findsNothing,
      reason: 'a cancelled outcome uses the fixed cancelled copy',
    );
    expect(
      find.text('已转写文字稿'),
      findsNothing,
      reason: 'cancelled must not be reported as completed',
    );
    expect(
      find.byKey(const ValueKey('local-transcription-progress')),
      findsNothing,
    );
    expect(find.textContaining('转写中'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('非取消的转写结果仍展示服务返回的提示', (tester) async {
    const path = '/tmp/108.wav';
    const reference = RecordingReference(fileId: 108, path: path);
    final c = _RecordingController()
      ..asrConfiguredFlag = true
      ..transcribeOutcome = const LocalTranscriptionOutcome.failed('转写失败：服务不可用');
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '转写失败',
      text: '',
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('转写'));
    await tester.pumpAndSettle();

    expect(find.text('转写失败：服务不可用'), findsOneWidget);
    expect(find.text('已取消转写'), findsNothing);
    expect(find.text('已转写文字稿'), findsNothing);
    expect(
      find.byKey(const ValueKey('local-transcription-progress')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('切换详情后旧转写完成不弹出提示', (tester) async {
    const pathA = '/tmp/106.wav';
    const pathB = '/tmp/107.wav';
    const refA = RecordingReference(fileId: 106, path: pathA);
    const refB = RecordingReference(fileId: 107, path: pathB);
    final c = _RecordingController()
      ..asrConfiguredFlag = true
      ..transcribeGate = Completer<void>()
      ..transcribeOutcome = const LocalTranscriptionOutcome(
        status: LocalTranscriptionStatus.cancelled,
        message: '已取消转写',
      );
    c.views[refA.key] = const RecordingViewData(
      reference: refA,
      path: pathA,
      title: 'A',
      text: '',
    );
    c.views[refB.key] = const RecordingViewData(
      reference: refB,
      path: pathB,
      title: 'B',
      text: '',
    );
    var current = refA;
    late StateSetter updateHost;
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      StatefulBuilder(
        builder: (context, setState) {
          updateHost = setState;
          return RecordingDetailScreen(reference: current);
        },
      ),
    );

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('转写'));
    await tester.pumpAndSettle();
    expect(c.transcribeCalls, [pathA]);

    current = refB;
    updateHost(() {});
    await tester.pumpAndSettle();
    expect(find.text('B'), findsOneWidget);

    c.transcribeGate!.complete();
    await tester.pumpAndSettle();
    expect(
      find.text('已取消转写'),
      findsNothing,
      reason: 'the stale job must not notify the detail that replaced it',
    );
    expect(find.text('已转写文字稿'), findsNothing);
    expect(
      find.byKey(const ValueKey('local-transcription-progress')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('取消转写进度行在 390 宽 2 倍字号下不溢出', (tester) async {
    const path = '/tmp/102.wav';
    const reference = RecordingReference(fileId: 102, path: path);
    final c = _RecordingController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '录音',
      text: '',
    );
    c.transcription.value = const LocalTranscriptionProgress(
      fileId: 102,
      path: path,
      fraction: 0.42,
      uploadedChunks: 1,
      cancelling: true,
    );
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
      size: const Size(390, 844),
      scale: 2.0,
      settle: false,
    );
    expect(find.text('正在取消转写…'), findsOneWidget);
    expect(find.text('正在取消…'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('emptyRecordingHint live 实时转写/加载模型提示与中英文回退', () {
    AppL10n.apply(const Locale('zh'));
    addTearDown(() => AppL10n.apply(const Locale('zh')));
    const live = RecordingViewData(
      reference: RecordingReference(sessionId: 'hint-live'),
      title: '录音',
      text: '',
      live: true,
    );
    const paused = RecordingViewData(
      reference: RecordingReference(sessionId: 'hint-paused'),
      title: '录音',
      text: '',
      paused: true,
    );
    const finished = RecordingViewData(
      reference: RecordingReference(sessionId: 'hint-finished'),
      title: '录音',
      text: '',
    );

    expect(emptyRecordingHint(live), '本段录音还没有文字稿');
    expect(
      emptyRecordingHint(live, asrEnabled: true),
      '正在监听并实时转写，停顿后显示文字…',
    );
    expect(
      emptyRecordingHint(
        live,
        asrEnabled: true,
        localAsrEngine: true,
        localEngineStarting: true,
      ),
      '正在加载本地语音模型…',
    );
    expect(
      emptyRecordingHint(
        live,
        asrEnabled: true,
        localAsrEngine: true,
        localEngineStarting: false,
      ),
      '正在监听并实时转写，停顿后显示文字…',
    );
    expect(
      emptyRecordingHint(paused, asrEnabled: true, localAsrEngine: true),
      '本段录音还没有文字稿',
    );
    expect(
      emptyRecordingHint(
        paused,
        asrEnabled: true,
        localAsrEngine: true,
        localEngineStarting: true,
      ),
      '本段录音还没有文字稿',
    );
    expect(
      emptyRecordingHint(
        finished,
        asrEnabled: true,
        localAsrEngine: true,
        localEngineStarting: true,
        hasDeviceDownload: false,
      ),
      '这段录音没有文字稿',
    );

    AppL10n.apply(const Locale('en'));
    expect(
      emptyRecordingHint(live, asrEnabled: true),
      'Listening and transcribing live. Text appears after a pause.',
    );
    expect(
      emptyRecordingHint(
        live,
        asrEnabled: true,
        localAsrEngine: true,
        localEngineStarting: true,
      ),
      'Loading the local speech model…',
    );
    expect(emptyRecordingHint(live), 'This recording has no transcript yet.');
  });

  testWidgets('录音中实时转写提示随 asrEnabled、本地引擎加载状态与语言切换', (
    tester,
  ) async {
    AppL10n.apply(const Locale('zh'));
    addTearDown(() => AppL10n.apply(const Locale('zh')));
    const reference = RecordingReference(sessionId: 'live-hint');
    final c = _RecordingController();
    c.start(reference.sessionId!, '');
    final health = ValueNotifier<TranscriptionEngineHealth>(
      const TranscriptionEngineHealth(state: TranscriptionEngineState.ready),
    );
    addTearDown(health.dispose);
    addTearDown(c.dispose);
    await pump(
      tester,
      c,
      RecordingDetailScreen(
        reference: c.currentRecordingReference!,
        transcriptionEngineHealth: health,
      ),
    );

    expect(find.text('本段录音还没有文字稿'), findsOneWidget);

    c.asrEnabled = true;
    c.notifyListeners();
    await tester.pump();
    expect(find.text('正在监听并实时转写，停顿后显示文字…'), findsOneWidget);
    expect(find.text('本段录音还没有文字稿'), findsNothing);

    c.localAsrEngineFlag = true;
    health.value = const TranscriptionEngineHealth(
      state: TranscriptionEngineState.starting,
    );
    await tester.pump();
    expect(find.text('正在加载本地语音模型…'), findsOneWidget);

    health.value = const TranscriptionEngineHealth(
      state: TranscriptionEngineState.ready,
    );
    await tester.pump();
    expect(find.text('正在监听并实时转写，停顿后显示文字…'), findsOneWidget);

    AppL10n.apply(const Locale('en'));
    health.value = const TranscriptionEngineHealth(
      state: TranscriptionEngineState.starting,
    );
    c.notifyListeners();
    await tester.pump();
    expect(find.text('Loading the local speech model…'), findsOneWidget);
    expect(find.text('正在加载本地语音模型…'), findsNothing);

    c.asrEnabled = false;
    c.notifyListeners();
    await tester.pump();
    expect(find.text('This recording has no transcript yet.'), findsOneWidget);
  });

  testWidgets('详情页分段展示时间戳、可切换显示并复制纯文本与带时间戳文本', (
    tester,
  ) async {
    const reference = RecordingReference(fileId: 201, path: '/tmp/201.opus');
    final segments = [
      TranscriptSegment(startMs: 0, endMs: 1000, text: '第一段。'),
      TranscriptSegment(startMs: 4000, endMs: 5000, text: '第二段。'),
    ];
    final c = _RecordingController();
    c.views[reference.key] = RecordingViewData(
      reference: reference,
      path: '/tmp/201.opus',
      title: '带时间戳',
      text: '第一段。\n\n第二段。',
      segments: segments,
    );
    addTearDown(c.dispose);
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    await pump(tester, c, const RecordingDetailScreen(reference: reference));
    Finder timestampText(int index, String text) => find.descendant(
      of: find.byKey(ValueKey('transcript-segment-timestamp-$index')),
      matching: find.text(text),
    );
    expect(timestampText(0, '00:00'), findsOneWidget);
    expect(timestampText(1, '00:04'), findsOneWidget);
    expect(find.text('第一段。'), findsOneWidget);
    expect(find.text('第二段。'), findsOneWidget);
    expect(find.byKey(const ValueKey('transcript-segment-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('transcript-segment-1')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('detail-copy-timestamped')));
    await tester.pumpAndSettle();
    expect(copied.last, '[00:00] 第一段。\n[00:04] 第二段。');
    expect(find.text('已复制带时间戳文本'), findsOneWidget);

    await tester.tap(find.byTooltip('复制原文'));
    await tester.pumpAndSettle();
    expect(copied.last, '第一段。\n\n第二段。');

    expect(find.byTooltip('隐藏时间戳'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('detail-timestamp-toggle')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('transcript-segment-timestamp-0')), findsNothing);
    expect(find.byKey(const ValueKey('transcript-segment-0')), findsOneWidget);
    expect(find.text('第一段。'), findsOneWidget);
    expect(find.byTooltip('显示时间戳'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('detail-timestamp-toggle')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('transcript-segment-timestamp-0')), findsOneWidget);
    expect(timestampText(0, '00:00'), findsOneWidget);
  });

  testWidgets(
    'hour-long h:mm:ss and scaled timestamp chips stay single-line without mid-number wrapping',
    (tester) async {
      const path = '/tmp/201_long.opus';
      const reference = RecordingReference(fileId: 2011, path: path);
      final segments = [
        TranscriptSegment(startMs: 3599000, endMs: 3600000, text: '一小时前。'),
        TranscriptSegment(startMs: 3930000, endMs: 3935000, text: '一小时零五分三十秒。'),
      ];
      final c = _RecordingController();
      c.views[reference.key] = RecordingViewData(
        reference: reference,
        path: path,
        title: '长录音',
        text: '一小时前。\n\n一小时零五分三十秒。',
        segments: segments,
      );
      addTearDown(c.dispose);

      await pump(
        tester,
        c,
        const RecordingDetailScreen(reference: reference),
        size: const Size(480, 760),
        scale: 1.5,
      );

      for (final (index, expected) in const <(int, String)>[
        (0, '59:59'),
        (1, '1:05:30'),
      ]) {
        final chip = find.byKey(ValueKey('transcript-segment-timestamp-$index'));
        expect(chip, findsOneWidget);
        final textFinder = find.descendant(
          of: chip,
          matching: find.text(expected),
        );
        expect(textFinder, findsOneWidget);
        final textWidget = tester.widget<Text>(textFinder);
        expect(textWidget.maxLines, 1);
        expect(textWidget.softWrap, isFalse);
        final paragraph = tester.renderObject<RenderParagraph>(
          find.descendant(of: textFinder, matching: find.byType(RichText)),
        );
        expect(paragraph.didExceedMaxLines, isFalse);
        expect(
          tester.getSize(chip).width,
          greaterThanOrEqualTo(64),
          reason: 'hour-long transcript timestamp chips reserve >= 64 pt',
        );
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('点击分段时加载并跳转到该分段起点，暂停时先恢复播放', (
    tester,
  ) async {
    const path = '/tmp/202.opus';
    const reference = RecordingReference(fileId: 202, path: path);
    final segments = [
      TranscriptSegment(startMs: 0, endMs: 1000, text: '甲'),
      TranscriptSegment(startMs: 4000, endMs: 5000, text: '乙'),
    ];
    final c = _RecordingController();
    c.views[reference.key] = RecordingViewData(
      reference: reference,
      path: path,
      title: '跳转',
      text: '甲乙',
      segments: segments,
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    await tester.tap(
      find.byKey(const ValueKey('transcript-segment-timestamp-1')),
    );
    await tester.pumpAndSettle();
    expect(c.playCalls, [path]);
    expect(c.playFileIds, [202]);
    expect(c.seeksTo, [const Duration(milliseconds: 4000)]);
    expect(c.isPlaying, isTrue);

    // Same track while playing: only seeks, no extra load.
    c.position = const Duration(seconds: 1);
    await tester.tap(
      find.byKey(const ValueKey('transcript-segment-timestamp-1')),
    );
    await tester.pumpAndSettle();
    expect(c.playCalls, [path]);
    expect(c.seeksTo.last, const Duration(milliseconds: 4000));

    // Same track paused: resumes playback before seeking.
    c
      ..isPlaying = false
      ..notifyListeners();
    await tester.pump();
    await tester.tap(
      find.byKey(const ValueKey('transcript-segment-timestamp-0')),
    );
    await tester.pumpAndSettle();
    expect(c.playCalls, [path, path]);
    expect(c.isPlaying, isTrue);
    expect(c.seeksTo.last, Duration.zero);
  });

  testWidgets('播放进度高亮当前分段并只通过窄位置信号刷新', (tester) async {
    const path = '/tmp/203.opus';
    const reference = RecordingReference(fileId: 203, path: path);
    final segments = [
      TranscriptSegment(startMs: 0, endMs: 1000, text: '甲'),
      TranscriptSegment(startMs: 4000, endMs: 5000, text: '乙'),
    ];
    final c = _RecordingController();
    c.views[reference.key] = RecordingViewData(
      reference: reference,
      path: path,
      title: '高亮',
      text: '甲乙',
      segments: segments,
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));
    c
      ..playingPath = path
      ..isPlaying = true
      ..position = const Duration(milliseconds: 4200)
      ..notifyListeners();
    await tester.pump();

    BoxDecoration? decorationOf(int index) {
      final box = tester.widget<Container>(
        find.byKey(ValueKey('transcript-segment-$index')),
      );
      return box.decoration as BoxDecoration?;
    }

    expect(decorationOf(0), isNull);
    expect(decorationOf(1)!.color, AppColors.readingHighlight);

    c.position = const Duration(milliseconds: 500);
    await tester.pump();
    expect(decorationOf(0)!.color, AppColors.readingHighlight);
    expect(decorationOf(1), isNull);

    c.position = const Duration(milliseconds: 2500);
    await tester.pump();
    expect(decorationOf(0), isNull);
    expect(decorationOf(1), isNull);
  });

  testWidgets('实时转写展示已完成分段与柔和草稿，实时分段不可点击跳转', (
    tester,
  ) async {
    const reference = RecordingReference(sessionId: 'segments-live');
    final c = _RecordingController();
    c.views[reference.key] = RecordingViewData(
      reference: reference,
      title: '实时',
      text: '已完成句。草稿片段',
      live: true,
      audioLocked: true,
      segments: [
        TranscriptSegment(startMs: 0, endMs: 1200, text: '已完成句。'),
      ],
      liveDraftText: '草稿片段',
    );
    addTearDown(c.dispose);
    await pump(tester, c, const RecordingDetailScreen(reference: reference));

    expect(find.text('已完成句。'), findsOneWidget);
    expect(find.byKey(const ValueKey('transcript-live-draft')), findsOneWidget);
    expect(find.text('草稿片段'), findsOneWidget);
    expect(find.text('00:00'), findsOneWidget);
    final timestamp = tester.widget<TextButton>(
      find.byKey(const ValueKey('transcript-segment-timestamp-0')),
    );
    expect(timestamp.onPressed, isNull);
    await tester.tap(
      find.byKey(const ValueKey('transcript-segment-timestamp-0')),
    );
    await tester.pump();
    expect(c.playCalls, isEmpty);
    expect(c.seeksTo, isEmpty);
  });
}

class _RecordingController extends RecorderController with DeviceTakeAuthority {
  _RecordingController() : super(loadPersistedState: false);
  final views = <String, RecordingViewData>{};
  RecordingReference? _current;

  /// Seed for [localDurationForPath]. Returning only the seeded value keeps the
  /// tests off the file system (the real getter starts an async probe).
  final localDurations = <String, Duration?>{};

  bool unknownTake = false;
  bool canDownloadFlag = false;
  bool canCancelFlag = false;
  bool downloadFails = false;
  Completer<void>? downloadGate;
  int? downloadingId;
  int resumeCalls = 0;
  int stopCalls = 0;
  int scanCalls = 0;
  int downloadCalls = 0;
  int cancelCalls = 0;
  DeviceDeleteStatus? deleteStatus;
  int deleteStatusReads = 0;
  int? lastStatusFileId;
  int deleteCalls = 0;
  int retryCalls = 0;
  int exportWavCalls = 0;
  final exportWavPaths = <String>[];

  /// Seed for the live hero's elapsed clock. Null models a device-button take.
  Duration? elapsedValue;

  @override
  Duration? get activeTakeElapsed => elapsedValue;

  final playCalls = <String>[];
  final playFileIds = <int?>[];
  final seeks = <Duration>[];
  final seeksTo = <Duration>[];
  String? playError;

  @override
  Future<void> playExported(String path, {int? fileId}) async {
    playCalls.add(path);
    playFileIds.add(fileId);
    final error = playError;
    if (error != null) {
      errorMessage = error;
      playingPath = null;
      isPlaying = false;
      notifyListeners();
      return;
    }
    if (playingPath == path) {
      isPlaying = !isPlaying;
    } else {
      playingPath = path;
      isPlaying = true;
      position = Duration.zero;
      duration = const Duration(minutes: 1);
    }
    notifyListeners();
  }

  @override
  Future<void> seekBy(Duration delta) async {
    seeks.add(delta);
  }

  @override
  Future<void> seekTo(Duration target) async {
    seeksTo.add(target);
  }

  final localDeleteCalls = <List<String>>[];
  Completer<void>? deleteGate;
  bool deleteFails = false;
  bool deleteLeavesExportedPath = false;

  @override
  Future<({int deleted, List<String> failed})> deleteLocalExports(
    Iterable<String> paths,
  ) async {
    final selected = paths.toList();
    localDeleteCalls.add(selected);
    final gate = deleteGate;
    if (gate != null) await gate.future;
    if (deleteFails) {
      return (deleted: 0, failed: selected);
    }
    if (deleteLeavesExportedPath) {
      return (deleted: 0, failed: const <String>[]);
    }
    exportedPaths.removeWhere(selected.contains);
    return (deleted: selected.length, failed: const <String>[]);
  }

  bool exportingFlag = false;
  bool wifiExportFlag = false;
  bool autoTransferFlag = false;

  @override
  bool get isExporting => exportingFlag;

  @override
  bool get isWifiExportSession => wifiExportFlag;

  @override
  bool get autoTransferActive => autoTransferFlag;

  /// 默认未配置 ASR，现有用例的「更多」菜单条数保持不变。
  bool asrConfiguredFlag = false;

  @override
  bool get asrConfigured => asrConfiguredFlag;

  bool localAsrEngineFlag = false;

  @override
  bool get activeAsrIsLocalEngine => localAsrEngineFlag;

  final transcribeCalls = <String>[];
  Completer<void>? transcribeGate;
  LocalTranscriptionOutcome? transcribeOutcome;

  @override
  Future<LocalTranscriptionOutcome> transcribeLocalExport(String path) async {
    transcribeCalls.add(path);
    final gate = transcribeGate;
    if (gate != null) await gate.future;
    transcription.value = null;
    return transcribeOutcome ?? LocalTranscriptionOutcome.done('已转写文字稿');
  }

  int cancelTranscriptionCalls = 0;

  @override
  void cancelLocalTranscription() {
    cancelTranscriptionCalls++;
    final job = transcription.value;
    if (job != null) {
      transcription.value = job.copyWith(cancelling: true);
    }
  }

  final ValueNotifier<LocalTranscriptionProgress?> transcription =
      ValueNotifier<LocalTranscriptionProgress?>(null);

  @override
  ValueListenable<LocalTranscriptionProgress?> get localTranscription =>
      transcription;

  /// Flipping the flag re-renders the page like the real pull would.
  void setCanCancel(bool value) {
    canCancelFlag = value;
    notifyListeners();
  }

  @override
  bool get canCancelBleDownload => canCancelFlag;

  @override
  void cancelBleDownload() {
    cancelCalls++;
  }

  @override
  DeviceDeleteStatus? deviceDeleteStatusForFileId(int? fileId) {
    deleteStatusReads++;
    lastStatusFileId = fileId;
    return deleteStatus;
  }

  @override
  Future<void> retryPendingDeviceDeletes() async {
    retryCalls++;
  }

  @override
  Future<String> exportLocalAsWav(String path) async {
    exportWavCalls++;
    exportWavPaths.add(path);
    final gate = exportWavGate;
    if (gate != null) return gate.future;
    final error = exportWavError;
    if (error != null) throw error;
    return path;
  }

  /// Held open to observe the in-flight window of「导出为 WAV」.
  Completer<String>? exportWavGate;
  Object? exportWavError;

  /// Fails「重命名」 with the controller's own reason.
  Object? renameError;
  int renameCalls = 0;
  final renameLabels = <String>[];

  @override
  Future<String> renameLocalExport(String path, String label) async {
    renameCalls++;
    renameLabels.add(label);
    final error = renameError;
    if (error != null) throw error;
    return path;
  }

  /// Fails「保存录音」 with a backend error after the picker returns.
  Object? saveError;

  /// Held open to observe the in-flight window of「保存录音」.
  Completer<({int audios, int transcripts, List<String> failed})>? saveGate;
  int saveCalls = 0;

  @override
  Future<({int audios, int transcripts, List<String> failed})> saveLocalCopies(
    Iterable<String> paths,
    String destinationPath,
  ) async {
    saveCalls++;
    final gate = saveGate;
    if (gate != null) return gate.future;
    final error = saveError;
    if (error != null) throw error;
    return (audios: paths.length, transcripts: 0, failed: const <String>[]);
  }

  /// Counts share preparations; [shareGate] holds one open long enough to tap
  /// the action again.
  int shareCalls = 0;
  Completer<List<String>>? shareGate;
  Object? shareError;

  @override
  Future<List<String>> prepareLocalSharePaths(Iterable<String> paths) {
    shareCalls++;
    final gate = shareGate;
    if (gate != null) return gate.future;
    final error = shareError;
    if (error != null) return Future.error(error);
    return Future.value(paths.toList());
  }

  @override
  Future<DeviceDeleteOutcome> deleteDeviceFileConfirmed(int fileId) async {
    deleteCalls++;
    return DeviceDeleteOutcome(fileId: fileId, deleted: false);
  }

  @override
  RecordingReference? get currentRecordingReference => _current;

  @override
  bool get isLiveSession => recording;

  @override
  bool get deviceTakeMayBeOpen => unknownTake;

  @override
  bool get canDownloadOverBle => canDownloadFlag;

  BleDownloadProgress? downloadProgress;

  @override
  BleDownloadProgress? get bleDownloadProgress => downloadProgress;

  @override
  int? get activeBleDownloadFileId => downloadingId;

  @override
  Future<void> resumeRecord() async {
    resumeCalls++;
  }

  @override
  Future<void> stopRecord() async {
    stopCalls++;
  }

  @override
  Future<void> startScan() async {
    scanCalls++;
  }

  @override
  Future<void> downloadFileOverBle(OfflineFileEntry file) async {
    downloadCalls++;
    downloadingId = file.fileId;
    notifyListeners();
    final gate = downloadGate;
    if (gate != null) await gate.future;
    downloadingId = null;
    if (downloadFails) errorMessage = '下载失败：设备未响应';
    notifyListeners();
  }

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);

  @override
  Duration? localDurationForPath(String path) => localDurations[path];

  void start(String id, String text) {
    _current = RecordingReference(sessionId: id);
    recording = true;
    liveSessionRevision++;
    updateText(text);
  }

  void updateText(String text, {bool paused = false}) {
    final reference = _current!;
    views[reference.key] = RecordingViewData(
      reference: reference,
      title: '当前录音',
      text: text,
      live: recording,
      paused: paused,
      audioLocked: recording || paused,
    );
    notifyListeners();
  }

  void shortcut() {
    shortcutNavigationRevision++;
    notifyListeners();
  }

  @override
  Future<void> pauseRecord() async {
    recording = false;
    final text = views[_current!.key]!.text;
    updateText(text, paused: true);
  }

  @override
  void dispose() {
    transcription.dispose();
    super.dispose();
  }
}
