import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/widgets/inline_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import '../support/localized_app.dart';

/// Localized copy of the inline transport: slider name, play/pause, skip and
/// speed tooltips in both Chinese and English.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const path = '/tmp/1783917051_访谈记录.opus';
  final en = lookupAppLocalizations(const Locale('en'));

  Future<void> pumpPlayer(
    WidgetTester tester,
    _PlayerController controller,
    AppLocale locale,
  ) async {
    await pumpLocalized(
      tester,
      Scaffold(
        body: Center(
          child: SizedBox(
            width: 358,
            child: const InlinePlayer(path: path, fileId: 1783917051),
          ),
        ),
      ),
      locale: locale,
      controller: controller,
    );
    await tester.pumpAndSettle();
  }

  testWidgets('Chinese transport exposes the default Chinese tooltips', (
    tester,
  ) async {
    final c = _PlayerController()
      ..durations[path] = const Duration(minutes: 2, seconds: 5);
    addTearDown(c.dispose);
    await pumpPlayer(tester, c, AppLocale.zh);

    final slider = tester.widget<Slider>(find.byType(Slider));
    expect(slider.label, '播放进度');
    expect(find.byTooltip('播放录音（空格）'), findsOneWidget);
    expect(find.byTooltip('后退 5 秒（←）'), findsOneWidget);
    expect(find.byTooltip('前进 5 秒（→）'), findsOneWidget);
    expect(find.byTooltip('播放速度'), findsOneWidget);

    c
      ..playingPath = path
      ..isPlaying = true
      ..notifyListeners();
    await tester.pump();
    expect(find.byTooltip('暂停播放（空格）'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('English transport uses the generated English tooltips', (
    tester,
  ) async {
    final c = _PlayerController()
      ..durations[path] = const Duration(minutes: 2, seconds: 5);
    addTearDown(c.dispose);
    await pumpPlayer(tester, c, AppLocale.en);

    final slider = tester.widget<Slider>(find.byType(Slider));
    expect(slider.label, en.playerProgressLabel);
    expect(find.byTooltip(en.playerPlayTooltip), findsOneWidget);
    expect(find.byTooltip(en.playerBack5Tooltip), findsOneWidget);
    expect(find.byTooltip(en.playerForward5Tooltip), findsOneWidget);
    expect(find.byTooltip(en.playerSpeedTooltip), findsOneWidget);
    // The timed range stays numeric and locale neutral.
    expect(find.text('00:00'), findsOneWidget);
    expect(find.text('02:05'), findsOneWidget);

    c
      ..playingPath = path
      ..isPlaying = true
      ..notifyListeners();
    await tester.pump();
    expect(find.byTooltip(en.playerPauseTooltip), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

class _PlayerController extends RecorderController {
  _PlayerController() : super(loadPersistedState: false);

  final durations = <String, Duration?>{};

  @override
  Duration? localDurationForPath(String path) => durations[path];
}
