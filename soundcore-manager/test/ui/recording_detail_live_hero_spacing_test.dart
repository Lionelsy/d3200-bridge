// The embedded live-hero elapsed timer must keep AppSpacing.sm between its
// right edge and the pause button background.
//
// The live hero lays out [dot, gap, Expanded(title), gap, timer, pause, gap,
// stop]; the pause IconButton is a 32x32 shrink-wrapped box whose rounded
// background fills its bounds. Without a gap the timer's right edge touches
// the pause background (0 pt).
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import '../support/settings_surface_isolation.dart';

class _TimerController extends RecorderController {
  _TimerController() : super(loadPersistedState: false);

  final views = <String, RecordingViewData>{};
  Duration? elapsedValue;

  @override
  Duration? get activeTakeElapsed => elapsedValue;

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  testWidgets(
    'live hero timer keeps AppSpacing.sm before the pause button background',
    (tester) async {
      const reference = RecordingReference(sessionId: 'live-timer-pause-gap');
      final c = _TimerController()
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

      tester.view.physicalSize = const Size(700, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        ChangeNotifierProvider<RecorderController>.value(
          value: c,
          child: MaterialApp(
            theme: AppTheme.light,
            home: const Scaffold(
              body: RecordingDetailScreen(
                reference: reference,
                embedded: true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final hero = find.byKey(const ValueKey('recording-detail-live-hero'));
      final timer = find.byKey(
        const ValueKey('recording-detail-live-timer'),
      );
      final pause = find.byKey(const ValueKey('pause-recording'));
      expect(hero, findsOneWidget);
      expect(timer, findsOneWidget);
      expect(pause, findsOneWidget);
      expect(
        find.descendant(of: hero, matching: pause),
        findsOneWidget,
        reason: 'the pause button must be the live-hero one',
      );

      final timerRect = tester.getRect(timer);
      final pauseRect = tester.getRect(pause);
      final gap = pauseRect.left - timerRect.right;

      // Unmount first so the leaf 1 Hz clock is cancelled before asserting.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
      expect(tester.takeException(), isNull);

      expect(
        pauseRect.width,
        AppLayout.controlMd,
        reason:
            'the pause button background is the full 32x32 control box '
            '(${AppLayout.controlMd} pt)',
      );
      expect(
        pauseRect.height,
        AppLayout.controlMd,
        reason:
            'the pause button background is the full 32x32 control box '
            '(${AppLayout.controlMd} pt)',
      );
      expect(
        gap,
        greaterThanOrEqualTo(AppSpacing.sm),
        reason:
            'the timer right edge (${timerRect.right}) must be separated from '
            'the pause button background left edge (${pauseRect.left}) by at '
            'least ${AppSpacing.sm} pt; actual gap is $gap pt',
      );
    },
  );
}
