import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/legacy_stt_provider.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/ui/widgets/inline_player.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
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
              ),
              child: child!,
            ),
          ),
          home: child,
        ),
      ),
    );
    await tester.pumpAndSettle();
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

  testWidgets('embedded detail uses a 52 pane header without AppBar or back', (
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
    expect(tester.getSize(header).height, 52);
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
    expect(tester.widget<Text>(headerMeta).style, AppType.meta);
    // Preview only: embedding must not start playback.
    expect(c.playingPath, isNull);
    expect(find.byTooltip('播放录音'), findsOneWidget);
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
        expect(tester.getSize(header).height, greaterThanOrEqualTo(52));
        expect(find.byType(InlinePlayer), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('embedded live take uses the 88 pt hero and one control set', (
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
      expect(find.text('录音保留'), findsOneWidget);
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
      expect(find.text('录音保留'), findsOneWidget);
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
      expect(find.text('录音保留'), findsNothing);
    },
  );

  testWidgets('an older detail keeps its own text across a newer session', (
    tester,
  ) async {
    final c = _RecordingController();
    addTearDown(c.dispose);
    await pump(tester, c, const AppShell());
    c.start('first', 'First recording');
    await tester.pumpAndSettle();
    await c.pauseRecord();
    c.start('second', 'Second recording');
    await tester.pumpAndSettle();
    expect(find.text('Second recording'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('First recording'), findsOneWidget);
    expect(find.text('Second recording'), findsNothing);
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
      expect(find.byTooltip('播放录音'), findsOneWidget);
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

  // ── A6: detail-page device-delete status (read-only) ───────────────────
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
      text: 'A6 待删除',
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
      text: 'A6 已删除',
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
      text: 'A6 未确认',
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
      text: 'A6 无状态',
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
      text: 'A6 路径',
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
      text: 'A6 状态切换',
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

  // ── CP-51/53/54/56/57: detail chrome hierarchy and responsive layout ────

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
        tester.getSize(find.byIcon(Icons.ios_share_rounded)),
        const Size(18, 18),
      );
      final moreGlyph = find.descendant(
        of: moreButton,
        matching: find.byType(Icon),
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
      expect(items, findsNWidgets(2));
      for (var index = 0; index < 2; index++) {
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
    final items = tester.widgetList<PopupMenuItem<String>>(
      find.byType(PopupMenuItem<String>),
    );
    expect(items, isNotEmpty);
    expect(items.every((item) => item.enabled), isFalse);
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
    // 720 content column centred in 1024.
    expect(tester.getTopLeft(segmented).dx, closeTo((1024 - 720) / 2, 0.5));
    final copy = find.byTooltip('复制原文');
    expect(copy, findsOneWidget);
    // The Tooltip wraps the inner content of the M3 icon button; the tap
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
    // CP-56: no local 18 pt/bgCard override; the global theme decides.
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
    // VP-27: the detail transport keeps the fixed 64 pt height.
    expect(
      tester.getSize(transport).height,
      closeTo(64, 0.5),
      reason: 'the detail transport is the 64 pt two-row stack',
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
    expect(find.text('--:--'), findsNothing);
    // VP-27: the detail bottom transport is the same fixed 64 pt stack.
    expect(
      tester.getSize(find.byType(InlinePlayer)).height,
      closeTo(64, 0.5),
      reason: 'the detail transport is 64 pt tall at 390 wide',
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

        // VP-28: 20 pt outer padding around a centred 720 pt column. A 48 pt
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

    // Hierarchy: 11 pt meta above the 12 pt reader label above the 18 pt
    // transcript body.
    expect(tester.widget<Text>(meta).style, AppType.meta);
    final labelStyle = tester.renderObject<RenderParagraph>(label).text.style!;
    expect(labelStyle.fontSize, AppType.secondary.fontSize);
    expect(labelStyle.color, AppColors.textSecondary);
    final bodyStyle = tester.widget<Text>(firstPara).style!;
    expect(bodyStyle.fontSize, AppType.transcript.fontSize);
    expect(
      bodyStyle.fontSize! * bodyStyle.height!,
      closeTo(29, 1.5),
      reason: 'the transcript keeps the 18/29 reading rhythm',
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

    // The body is a centred 720 pt column with a 16 pt paragraph rhythm.
    for (final paragraph in [firstPara, secondPara]) {
      final rect = tester.getRect(paragraph);
      expect(rect.left, closeTo(columnLeft, 0.5));
      expect(rect.width, closeTo(AppLayout.contentMaxWidth, 0.5));
    }
    expect(
      tester.getTopLeft(secondPara).dy - tester.getBottomLeft(firstPara).dy,
      closeTo(AppSpacing.lg, 0.5),
      reason: 'paragraph rhythm is 16 pt',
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

      // VP-29: the opaque bgCard Material is inset by the top border, so the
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
        // The player still fills the Material: only the top edge is reserved.
        expect(
          tester.getRect(anchor).top,
          closeTo(tester.getRect(materialFinder).top, 0.5),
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
      for (var i = 0; i < 8; i++) {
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
}

class _RecordingController extends RecorderController {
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

  void updateText(String text) {
    final reference = _current!;
    views[reference.key] = RecordingViewData(
      reference: reference,
      title: '当前录音',
      text: text,
      live: recording,
      audioLocked: recording,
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
    updateText(text);
  }
}
