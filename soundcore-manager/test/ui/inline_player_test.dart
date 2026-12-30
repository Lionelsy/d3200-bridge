import 'dart:async';

import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/widgets/inline_player.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:provider/provider.dart';
import 'package:anker_recorder/ui/widgets/audio_wave.dart';

import 'app_icon_finder.dart';

/// The detail transport is one compact row pair —
/// time, slider and total duration on the first line; play, skip and speed on
/// the second (primary control first, rate chip last).
///
/// These tests pin layout and affordances only. Playback state transitions stay
/// with the controller tests; the fake here records the calls the transport is
/// allowed to make.
void main() {
  const path = '/tmp/1783917051_访谈记录.opus';

  Future<void> pumpPlayer(
    WidgetTester tester,
    _PlayerController controller, {
    double width = 358,
    double height = 220,
    double scale = 1,
    bool dark = false,
  }) async {
    tester.view.physicalSize = Size(width, height);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
        child: MaterialApp(
          theme: dark ? AppTheme.dark : AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: width,
                child: const InlinePlayer(path: path, fileId: 1783917051),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'wave bars share the slider extent and cache the recording envelope',
    (tester) async {
      final c = _PlayerController();
      addTearDown(c.dispose);
      await pumpPlayer(tester, c, width: 820);
      final wave = find.byKey(const ValueKey('player-waveform'));
      final slider = find.byType(Slider);
      AudioWavePainter painter() =>
          tester.widget<CustomPaint>(wave).painter! as AudioWavePainter;
      expect(painter().progress, 0);
      await tester.tapAt(tester.getCenter(wave));
      expect(c.seeks, isEmpty);
      c
        ..playingPath = path
        ..duration = const Duration(seconds: 100)
        ..position = const Duration(seconds: 25)
        ..notifyListeners();
      await tester.pumpAndSettle();
      final bounds = tester.getRect(wave);
      expect(bounds.left, tester.getRect(slider).left + AppSpacing.md);
      expect(bounds.right, tester.getRect(slider).right - AppSpacing.md);
      final first = painter();
      expect(first.progress, .25);
      expect(
        first.envelope.heights,
        AudioEnvelope(path, durationMs: 100000).heights,
      );
      expect(
        first.envelope.heights,
        isNot(AudioEnvelope('another', durationMs: 100000).heights),
      );
      const colors = AppThemeColors.light;
      final canvas = TestRecordingCanvas();
      first.paint(canvas, bounds.size);
      final bars = canvas.invocations
          .where((call) => call.invocation.memberName == #drawRRect)
          .map((call) => call.invocation.positionalArguments)
          .toList();
      expect(bars, hasLength(128));
      for (final (index, bar) in bars.indexed) {
        final rect = bar[0] as RRect;
        expect(rect.width, closeTo(2.5, .001));
        expect(rect.tlRadiusX, 1.25);
        expect(rect.center.dy, closeTo(bounds.height / 2, .001));
        expect(
          (bar[1] as Paint).color.toARGB32(),
          (index < 32 ? colors.wavePlayed : colors.waveIdle).toARGB32(),
        );
      }
      c.position = const Duration(seconds: 75);
      await tester.pump();
      expect(painter().envelope, same(first.envelope));
      expect(painter().progress, .75);
      await tester.tapAt(bounds.center);
      await tester.pumpAndSettle();
      expect(c.seeks.last, const Duration(seconds: 50));
      await tester.dragFrom(bounds.center, Offset(bounds.width * .30, 0));
      await tester.pumpAndSettle();
      expect(c.seeks.last.inMilliseconds, closeTo(80000, 1));
      final focus = tester
          .widget<FocusableActionDetector>(
            find.descendant(
              of: slider,
              matching: find.byType(FocusableActionDetector),
            ),
          )
          .focusNode!;
      focus.requestFocus();
      await tester.pump();
      c.seeks.clear();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(c.seeks.last, greaterThan(const Duration(seconds: 75)));
      c
        ..duration = const Duration(seconds: 110)
        ..notifyListeners();
      await tester.pump();
      expect(painter().envelope, isNot(same(first.envelope)));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('shows the library duration before the player loads', (
    tester,
  ) async {
    final c = _PlayerController()
      ..durations[path] = const Duration(minutes: 2, seconds: 5);
    addTearDown(c.dispose);
    await pumpPlayer(tester, c);

    expect(find.text('00:00'), findsOneWidget);
    expect(find.text('02:05'), findsOneWidget);
    expect(find.text('--:--'), findsNothing);
    // Preview must not start playback.
    expect(c.playingPath, isNull);
    expect(c.played, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('shows --:-- when no duration is known yet', (tester) async {
    final c = _PlayerController();
    addTearDown(c.dispose);
    await pumpPlayer(tester, c);

    expect(find.text('--:--'), findsOneWidget);
    expect(find.text('00:00'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('time, slider and total share the compact top row', (
    tester,
  ) async {
    final c = _PlayerController()..durations[path] = const Duration(seconds: 5);
    addTearDown(c.dispose);
    await pumpPlayer(tester, c);

    final slider = find.byType(Slider);
    expect(slider, findsOneWidget);
    final sliderCenter = tester.getCenter(slider).dy;
    expect(tester.getCenter(find.text('00:00')).dy, closeTo(sliderCenter, 4));
    expect(tester.getCenter(find.text('00:05')).dy, closeTo(sliderCenter, 4));
    // Both times are tabular 12 pt. The position carries the accent.
    for (final label in const ['00:00', '00:05']) {
      final elapsed = label == '00:00';
      final style = tester.widget<Text>(find.text(label)).style!;
      expect(style.fontSize, AppType.meta.fontSize);
      expect(style.fontFeatures, contains(const FontFeature.tabularFigures()));
      expect(style.fontWeight, elapsed ? FontWeight.w500 : FontWeight.w400);
      expect(
        style.color,
        elapsed ? AppThemeColors.light.accent : AppThemeColors.light.textSecondary,
      );
    }

    final widget = tester.widget<Slider>(slider);
    expect(
      widget.padding,
      const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.xs,
      ),
    );
    final theme = SliderTheme.of(tester.element(slider));
    expect(theme.trackHeight, 0);
    expect(theme.activeTrackColor, AppThemeColors.light.wavePlayed);
    expect(theme.inactiveTrackColor, AppThemeColors.light.waveIdle);
    expect(theme.thumbColor, AppThemeColors.light.accentHover);
    expect(theme.thumbSize!.resolve({}), const Size(3, 28));
    expect(theme.overlayShape, isA<RoundSliderOverlayShape>());
    expect((theme.overlayShape! as RoundSliderOverlayShape).overlayRadius, 10);
    // 20 pt seek row + 8 pt gap + 40 pt control row = 68 pt two-row stack.
    final transportHeight = tester.getSize(find.byType(InlinePlayer)).height;
    expect(
      transportHeight,
      closeTo(68, 0.5),
      reason:
          'the transport is a 68 pt two-row stack (seek row + 8 pt '
          'gap + 40 pt controls), not the old 125 pt stack (got '
          '$transportHeight)',
    );
    final seekBottom = tester.getRect(slider).bottom;
    final playTop = tester.getRect(find.byTooltip('播放录音（空格）')).top;
    expect(
      playTop - seekBottom,
      closeTo(AppSpacing.sm, 0.5),
      reason: 'an 8 pt gap separates seek from the transport controls',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'primary transport is 40 pt with 17 pt glyphs, skips are 32 pt with 20 pt glyphs',
    (tester) async {
      final c = _PlayerController();
      addTearDown(c.dispose);
      await pumpPlayer(tester, c);

      expect(tester.getSize(find.byTooltip('播放录音（空格）')), const Size(40, 40));
      final disc = find.byKey(const ValueKey('player-play-disc'));
      expect(tester.getSize(disc), const Size.square(36));
      final decoration = tester.widget<Ink>(disc).decoration! as BoxDecoration;
      expect(decoration.shape, BoxShape.circle);
      expect(decoration.color, AppThemeColors.light.accent);
      final playIcon = tester.widget<AppIcon>(appIcon(AppGlyph.play));
      expect(playIcon.size, 17);
      for (final tooltip in const ['后退 5 秒（←）', '前进 5 秒（→）']) {
        expect(tester.getSize(find.byTooltip(tooltip)), const Size(32, 32));
      }
      expect(tester.widget<AppIcon>(appIcon(AppGlyph.back5)).size, 20);
      expect(tester.widget<AppIcon>(appIcon(AppGlyph.forward5)).size, 20);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'play leads on the left edge and the rate chip ends on the right',
    (tester) async {
      final c = _PlayerController()
        ..durations[path] = const Duration(minutes: 2, seconds: 5);
      addTearDown(c.dispose);
      await pumpPlayer(tester, c);

      final play = tester.getRect(find.byTooltip('播放录音（空格）'));
      final replay = tester.getRect(find.byTooltip('后退 5 秒（←）'));
      final forward = tester.getRect(find.byTooltip('前进 5 秒（→）'));
      final speed = tester.getRect(find.byTooltip('播放速度'));
      final elapsed = tester.getRect(find.text('00:00'));
      final total = tester.getRect(find.text('02:05'));

      // The primary control opens the row under the elapsed time and
      // the secondary rate chip closes it under the total duration.
      expect(
        play.left,
        closeTo(elapsed.left, 0.5),
        reason: 'the play button starts the row under 00:00',
      );
      expect(
        speed.right,
        closeTo(total.right, 0.5),
        reason: 'the rate chip ends the row under the total duration',
      );
      expect(play.left, lessThan(speed.left));
      expect(play.right, lessThanOrEqualTo(replay.left));
      expect(replay.right, lessThanOrEqualTo(forward.left));
      expect(forward.right, lessThanOrEqualTo(speed.left));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('seek stays disabled until a track is loaded', (tester) async {
    final c = _PlayerController()..durations[path] = const Duration(seconds: 5);
    addTearDown(c.dispose);
    await pumpPlayer(tester, c);

    expect(tester.widget<Slider>(find.byType(Slider)).onChanged, isNull);
    for (final tooltip in const ['后退 5 秒（←）', '前进 5 秒（→）']) {
      final button = find.descendant(
        of: find.byTooltip(tooltip),
        matching: find.byType(IconButton),
      );
      expect(button, findsOneWidget);
      expect(
        tester.widget<IconButton>(button).onPressed,
        isNull,
        reason: '$tooltip must stay disabled before load',
      );
    }
  });

  testWidgets('loaded track shows position/total, enables seek, and pauses', (
    tester,
  ) async {
    final c = _PlayerController();
    addTearDown(c.dispose);
    await pumpPlayer(tester, c);
    // The real controller subscribes to the audio player and its initial zero
    // state can land during the first frame, so seed the loaded state after
    // the tree exists and rebuild once.
    c
      ..playingPath = path
      ..isPlaying = true
      ..position = const Duration(seconds: 3)
      ..duration = const Duration(seconds: 61)
      ..notifyListeners();
    await tester.pump();

    expect(find.text('00:03'), findsOneWidget);
    expect(find.text('01:01'), findsOneWidget);
    expect(find.byTooltip('暂停播放（空格）'), findsOneWidget);
    final slider = tester.widget<Slider>(find.byType(Slider));
    expect(slider.onChanged, isNotNull);
    expect(slider.value, closeTo(3 / 61, 0.0001));

    await tester.tap(find.byTooltip('后退 5 秒（←）'));
    await tester.tap(find.byTooltip('前进 5 秒（→）'));
    expect(c.seeks, const [Duration(seconds: -5), Duration(seconds: 5)]);

    await tester.tap(find.byTooltip('暂停播放（空格）'));
    await tester.pumpAndSettle();
    expect(c.toggles, 1);
    expect(c.isPlaying, isFalse);
    expect(find.byTooltip('播放录音（空格）'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a position tick repaints only the transport, never controller watchers',
    (tester) async {
      final sources = _PlaybackSources();
      final c = _PlayerController(playbackStreams: sources.streams);
      addTearDown(c.dispose);
      addTearDown(sources.close);
      c
        ..playingPath = path
        ..isPlaying = true
        ..duration = const Duration(seconds: 61);
      await pumpPlayer(tester, c);
      expect(find.text('00:00'), findsOneWidget);
      expect(find.text('01:01'), findsOneWidget);

      // Count only the ticks: the loaded setup above was a global edge.
      var notifies = 0;
      c.addListener(() => notifies++);

      sources.position.add(const Duration(seconds: 10));
      // The first pump delivers the broadcast event (microtask) and updates
      // the notifier; the second pump builds the frame that rebuild was
      // scheduled for.
      await tester.pump();
      await tester.pump();
      expect(c.position, const Duration(seconds: 10));
      expect(c.playbackPosition.value, const Duration(seconds: 10));
      expect(
        notifies,
        0,
        reason:
            'a position tick must repaint the ValueListenableBuilder only; a '
            'notifyListeners here rebuilds the library/shell watchers',
      );
      expect(
        find.text('00:10'),
        findsOneWidget,
        reason: 'an implementation that only drops notifyListeners would '
            'freeze the transport at 00:00',
      );
      expect(find.text('00:00'), findsNothing);
      final slider = tester.widget<Slider>(find.byType(Slider));
      expect(slider.value, closeTo(10 / 61, 0.0001));
      expect(
        slider.onChanged,
        isNotNull,
        reason: 'canSeek must be recomputed from the builder position',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a completion edge returns the transport to 00:00 and play', (
    tester,
  ) async {
    final sources = _PlaybackSources();
    final c = _PlayerController(playbackStreams: sources.streams);
    addTearDown(c.dispose);
    addTearDown(sources.close);
    c
      ..playingPath = path
      ..isPlaying = true
      ..duration = const Duration(seconds: 61);
    await pumpPlayer(tester, c);

    sources.position.add(const Duration(seconds: 30));
    // First pump delivers the broadcast event (microtask); the ValueNotifier
    // then marks the builder dirty and the second pump rebuilds it.
    await tester.pump();
    await tester.pump();
    expect(find.text('00:30'), findsOneWidget);

    var notifies = 0;
    c.addListener(() => notifies++);
    sources.processingState.add(ProcessingState.completed);
    await tester.pump();
    await tester.pump();

    expect(
      notifies,
      greaterThan(0),
      reason: 'completion is a state edge, not a position tick',
    );
    expect(c.isPlaying, isFalse);
    expect(c.position, Duration.zero);
    expect(find.text('00:00'), findsOneWidget);
    expect(find.text('00:30'), findsNothing);
    expect(find.byTooltip('播放录音（空格）'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('speed chip is compact and applies the chosen rate', (
    tester,
  ) async {
    final c = _PlayerController()..durations[path] = const Duration(minutes: 1);
    addTearDown(c.dispose);
    await pumpPlayer(tester, c);

    expect(tester.getSize(find.byTooltip('播放速度')).height, 32);
    expect(find.text('1×'), findsOneWidget);
    // The rate is a secondary control on the raised sand surface.
    final rateStyle = tester.widget<Text>(find.text('1×')).style!;
    expect(rateStyle.fontSize, AppType.button.fontSize);
    expect(rateStyle.fontWeight, AppType.button.fontWeight);
    expect(rateStyle.color, AppThemeColors.light.accentHover);
    final chip = find.ancestor(of: find.text('1×'), matching: find.byType(Container)).first;
    final decoration = tester.widget<Container>(chip).decoration! as BoxDecoration;
    expect(decoration.color, AppThemeColors.light.surfaceRaised);

    await tester.tap(find.byTooltip('播放速度'));
    await tester.pumpAndSettle();
    expect(find.text('0.5×'), findsOneWidget);
    expect(find.text('2×'), findsOneWidget);

    await tester.tap(find.text('1.5×'));
    await tester.pumpAndSettle();
    expect(c.playbackSpeed, 1.5);
    expect(find.text('1.5×'), findsOneWidget);
    expect(find.text('1×'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('compact transport fits a 320 pt window at 2.0 text scale', (
    tester,
  ) async {
    final c = _PlayerController()..durations[path] = const Duration(seconds: 5);
    addTearDown(c.dispose);
    await pumpPlayer(tester, c, width: 320, scale: 2.0);

    expect(find.text('00:00'), findsOneWidget);
    expect(find.text('00:05'), findsOneWidget);
    expect(find.byTooltip('播放录音（空格）'), findsOneWidget);
    // The primary control survives the narrow 2x layout: it still opens
    // the row and the rate chip still ends it.
    final play = tester.getRect(find.byTooltip('播放录音（空格）'));
    final speed = tester.getRect(find.byTooltip('播放速度'));
    final elapsed = tester.getRect(find.text('00:00'));
    final total = tester.getRect(find.text('00:05'));
    expect(play.left, closeTo(elapsed.left, 0.5));
    expect(speed.right, closeTo(total.right, 0.5));
    expect(play.left, lessThan(speed.left));
    // The transport is path-agnostic: no file name leaks into the controls.
    expect(find.textContaining('1783917051'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'dark transport keeps multi-hour times and a usable seek range at 2x',
    (tester) async {
      final c = _PlayerController();
      addTearDown(c.dispose);
      // 320 pt window with 20 pt detail insets on each side.
      await pumpPlayer(tester, c, width: 280, scale: 2, dark: true);
      c
        ..playingPath = path
        ..isPlaying = true
        ..position = const Duration(minutes: 121)
        ..duration = const Duration(minutes: 180)
        ..notifyListeners();
      await tester.pump();
      const colors = AppThemeColors.dark;
      expect(tester.takeException(), isNull);
      final elapsed = tester.widget<Text>(find.text('121:00'));
      final total = tester.widget<Text>(find.text('180:00'));
      expect(elapsed.style!.color, colors.accent);
      expect(total.style!.color, colors.textSecondary);
      final slider = find.byType(Slider);
      expect(tester.getSize(slider).width, greaterThanOrEqualTo(64));
      final theme = SliderTheme.of(tester.element(slider));
      expect(theme.thumbColor, colors.accentHover);
      expect(theme.activeTrackColor, colors.wavePlayed);
      expect(theme.inactiveTrackColor, colors.waveIdle);
      final icon = tester.widget<AppIcon>(appIcon(AppGlyph.pause));
      expect(icon.color, colors.onAccent);
      final rate = tester.widget<Text>(find.text('1×'));
      expect(rate.style!.color, colors.accentHover);
      await tester.tapAt(tester.getCenter(slider));
      await tester.pump();
      expect(c.seeks.last, const Duration(minutes: 90));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'slider exposes a named progress value and the formatted time range',
    (tester) async {
      final c = _PlayerController();
      addTearDown(c.dispose);
      await pumpPlayer(tester, c);

      final sliderFinder = find.byType(Slider);
      var slider = tester.widget<Slider>(sliderFinder);
      expect(slider.label, '播放进度');
      expect(slider.showValueIndicator, ShowValueIndicator.never);
      expect(slider.semanticFormatterCallback, isNotNull);
      expect(slider.semanticFormatterCallback!(0.5), '00:00 / --:--');

      // A known library duration formats the range before the track loads,
      // while the position format stays MM:SS / MM:SS once loaded.
      c.durations[path] = const Duration(seconds: 61);
      await pumpPlayer(tester, c);
      slider = tester.widget<Slider>(sliderFinder);
      expect(slider.semanticFormatterCallback!(0.5), '00:00 / 01:01');

      c
        ..playingPath = path
        ..isPlaying = true
        ..position = const Duration(seconds: 30)
        ..duration = const Duration(seconds: 61)
        ..notifyListeners();
      await tester.pump();
      slider = tester.widget<Slider>(sliderFinder);
      expect(slider.semanticFormatterCallback!(0.5), '00:30 / 01:01');

      final handle = tester.ensureSemantics();
      final node = tester.getSemantics(sliderFinder);
      final data = node.getSemanticsData();
      expect(data.label, '播放进度');
      expect(data.value, '00:30 / 01:01');
      expect(data.flagsCollection.isSlider, isTrue);

      final semanticsNodes = tester.semantics
          .simulatedAccessibilityTraversal()
          .toList();
      expect(
        semanticsNodes
            .where(
              (candidate) =>
                  candidate.getSemanticsData().flagsCollection.isSlider,
            )
            .length,
        1,
        reason: 'the slider must be the single progress semantics node',
      );
      expect(find.bySemanticsLabel('播放进度'), findsOneWidget);
      expect(
        semanticsNodes
            .where(
              (candidate) =>
                  candidate.getSemanticsData().label.contains('播放进度'),
            )
            .length,
        1,
        reason: 'no wrapper duplicates the slider progress node',
      );
      expect(tester.takeException(), isNull);
      handle.dispose();
    },
  );
}

/// Four broadcast streams wired through the production `_wirePlayer` seam.
///
/// The transport tests below never touch the real `AudioPlayer`: host tests
/// cannot load audio, and its initial idle events would pollute notification
/// counts. Injecting every stream also proves the narrow position path is the
/// listener production installs, not a test-only setter.
class _PlaybackSources {
  final playerState = StreamController<PlayerState>.broadcast();
  final position = StreamController<Duration>.broadcast();
  final duration = StreamController<Duration?>.broadcast();
  final processingState = StreamController<ProcessingState>.broadcast();

  PlaybackStreams get streams => PlaybackStreams(
    playerState: playerState.stream,
    position: position.stream,
    duration: duration.stream,
    processingState: processingState.stream,
  );

  Future<void> close() async {
    await playerState.close();
    await position.close();
    await duration.close();
    await processingState.close();
  }
}

class _PlayerController extends RecorderController {
  _PlayerController({super.playbackStreams}) : super(loadPersistedState: false);

  final durations = <String, Duration?>{};
  final played = <String>[];
  final seeks = <Duration>[];
  int toggles = 0;

  @override
  Duration? localDurationForPath(String path) => durations[path];

  @override
  Future<void> playExported(String path, {int? fileId}) async {
    played.add(path);
    toggles++;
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
    seeks.add(target);
  }

  @override
  Future<void> setPlaybackSpeed(double speed) async {
    playbackSpeed = speed;
    notifyListeners();
  }
}
