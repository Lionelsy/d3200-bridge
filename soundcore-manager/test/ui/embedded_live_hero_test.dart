import 'dart:typed_data';

import 'package:anker_recorder/audio/live_level_meter.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/widgets/live_level_bars.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/device_take_authority.dart';
import '../support/settings_surface_isolation.dart';

Uint8List _pcm(int samples, int amplitude) {
  final data = ByteData(samples * 2);
  for (int i = 0; i < samples; i++) {
    data.setInt16(i * 2, amplitude, Endian.little);
  }
  return data.buffer.asUint8List();
}

class _Controller extends RecorderController with DeviceTakeAuthority {
  _Controller() : super(loadPersistedState: false) {
    connected = true;
    recording = true;
  }

  @override
  Future<void> refreshLocalStorageUsage() async {}

  @override
  Duration get activeTakeElapsed =>
      const Duration(hours: 1, minutes: 2, seconds: 3);

  @override
  bool get recordingPaused => !recording;

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      RecordingViewData(
        reference: reference,
        title: '2026/12/29 10:45',
        text: 'D3200 Bridge',
        live: recording,
        paused: recordingPaused,
      );

  void setRecording(bool live) {
    recording = live;
    notifyListeners();
  }
}

Future<void> _pump(
  WidgetTester tester,
  _Controller c, {
  Size size = const Size(720, 560),
  Locale locale = const Locale('en'),
  bool dark = false,
  double scale = 1,
  bool reduceMotion = false,
  String take = 'first',
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: c,
      child: MaterialApp(
        locale: locale,
        localizationsDelegates: AppL10n.delegates,
        supportedLocales: AppL10n.supportedLocales,
        theme: dark ? AppTheme.dark : AppTheme.light,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            disableAnimations: reduceMotion,
            textScaler: TextScaler.linear(scale),
          ),
          child: child!,
        ),
        home: Scaffold(
          body: RecordingDetailScreen(
            reference: RecordingReference(sessionId: take),
            embedded: true,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

final _chart = find.byKey(const ValueKey('live-level-history'));
LiveLevelPainter _painter(WidgetTester tester) =>
    tester.widget<CustomPaint>(_chart).painter! as LiveLevelPainter;

_Controller _fixture(WidgetTester tester) {
  final c = _Controller();
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(c.dispose);
  return c;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  test(
    'every 4800 samples advance history, even identical windows and silence',
    () {
      final meter = LiveLevelMeter();
      final history = LiveLevelHistory();
      addTearDown(meter.dispose);
      addTearDown(history.dispose);
      var notifications = 0;
      meter.addListener(() {
        notifications++;
        history.push(meter.value);
      });

      meter.addPcm16(_pcm(4799, 16384));
      expect(notifications, 0);
      meter.addPcm16(_pcm(1 + 4800, 16384));
      expect(notifications, 2);
      expect(history.rmsDbAt(78), closeTo(-6.02, .01));
      expect(history.rmsDbAt(79), closeTo(-6.02, .01));
      meter.addPcm16(_pcm(78 * 4800, 0));
      expect(notifications, 80);
      expect(history.rmsDbAt(0), closeTo(-6.02, .01));
      expect(history.rmsDbAt(2), LiveLevel.floorDb);

      meter.addPcm16(_pcm(4800, 0));
      expect(notifications, 81);
      expect(history.rmsDbAt(0), closeTo(-6.02, .01));
      expect(history.rmsDbAt(1), LiveLevel.floorDb);
      expect(meter.value.hasSamples, isTrue);
      // The latest window is already silent. A transport reset must still
      // remove the remaining early peak, not just append a silent sample.
      meter.reset();
      expect(notifications, 82);
      expect(meter.value.hasSamples, isFalse);
      expect(
        List.generate(80, history.rmsDbAt),
        everyElement(LiveLevel.floorDb),
      );
    },
  );

  testWidgets(
    'the last second is cobalt, silence is dots, only PCM moves the plot',
    (tester) async {
      final c = _fixture(tester);
      await _pump(tester, c);
      var notifies = 0;
      c.addListener(() => notifies++);
      final painter = _painter(tester);
      c.handleRealtimePcmForTesting(_pcm(4800, 16384));
      await tester.pump(const Duration(seconds: 2));
      expect(_painter(tester).history, same(painter.history));
      expect(painter.history.rmsDbAt(79), closeTo(-6.02, .01));
      expect(painter.history.rmsDbAt(78), LiveLevel.floorDb);
      expect(notifies, 0);

      final canvas = TestRecordingCanvas();
      painter.paint(canvas, const Size(408, 68));
      final bars = canvas.invocations
          .where((call) => call.invocation.memberName == #drawRRect)
          .map((call) => call.invocation.positionalArguments)
          .toList();
      expect(bars, hasLength(48));
      for (int i = 0; i < bars.length; i++) {
        final rect = bars[i][0] as RRect;
        final paint = bars[i][1] as Paint;
        expect(rect.bottom, closeTo(68, .01));
        if (i < 47) expect(rect.width, 3);
        expect(
          rect.height,
          i == 47 ? greaterThan(60) : closeTo(rect.width, .01),
        );
        expect(paint.color.toARGB32(), i < 42 ? 0x6B2E5AD8 : 0xFF2E5AD8);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('pause, change of take and reduced motion do not leak history', (
    tester,
  ) async {
    final c = _fixture(tester);
    final audio = _pcm(4800, 16384);
    await _pump(tester, c);
    c.handleRealtimePcmForTesting(audio);
    expect(_painter(tester).history.rmsDbAt(79), closeTo(-6.02, .01));
    c.setRecording(false);
    await tester.pump();
    expect(_chart, findsNothing);
    expect((c.liveInputLevel as LiveLevelMeter).hasObservers, isFalse);
    c.setRecording(true);
    await tester.pump();
    expect(_painter(tester).history.rmsDbAt(79), LiveLevel.floorDb);
    c.handleRealtimePcmForTesting(audio);
    await _pump(tester, c, take: 'second');
    expect(_painter(tester).history.rmsDbAt(79), LiveLevel.floorDb);
    c.handleRealtimePcmForTesting(audio);
    expect(_painter(tester).history.rmsDbAt(79), closeTo(-6.02, .01));
    await _pump(tester, c, take: 'second', reduceMotion: true);
    expect((c.liveInputLevel as LiveLevelMeter).hasObservers, isFalse);
    c.handleRealtimePcmForTesting(audio);
    expect(_painter(tester).history.rmsDbAt(79), LiveLevel.floorDb);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final locale in AppL10n.supportedLocales) {
    for (final dark in [false, true]) {
      testWidgets(
        'live card at four sizes and three scales, $locale dark=$dark',
        (tester) async {
          final c = _fixture(tester);
          final colors = dark ? AppThemeColors.dark : AppThemeColors.light;
          final l = lookupAppLocalizations(locale);
          for (final size in const [
            Size(480, 400),
            Size(720, 560),
            Size(1024, 768),
            Size(1440, 900),
          ]) {
            for (final scale in [1.0, 1.3, 2.0]) {
              await _pump(
                tester,
                c,
                size: size,
                scale: scale,
                locale: locale,
                dark: dark,
              );
              expect(tester.takeException(), isNull, reason: '$size $scale');
              final hero = find.byKey(
                const ValueKey('recording-detail-live-hero'),
              );
              final card =
                  tester.widget<Container>(hero).decoration! as BoxDecoration;
              expect(card.color, colors.surface);
              expect(card.borderRadius, BorderRadius.circular(10));
              expect(_painter(tester).color, colors.accent);
              expect(tester.getSize(_chart).height, greaterThan(16));
              expect(find.text(l.detailInputLevel), findsOneWidget);
              final timer = tester.widget<Text>(find.text('01:02:03')).style!;
              expect(timer.fontSize, 28);
              expect(timer.height, 32 / 28);
              expect(timer.fontWeight, FontWeight.w500);
              expect(
                timer.fontFeatures,
                contains(const FontFeature.tabularFigures()),
              );
              final pause = find.byKey(const ValueKey('pause-recording'));
              final stop = find.byKey(const ValueKey('stop-recording'));
              final pauseStyle = tester.widget<IconButton>(pause).style!;
              final stopStyle = tester.widget<TextButton>(stop).style!;
              expect(pauseStyle.backgroundColor!.resolve({}), colors.accent);
              expect(stopStyle.foregroundColor!.resolve({}), colors.stopAction);
              expect(stopStyle.backgroundColor!.resolve({}), colors.bgWindow);
              expect(
                tester.getRect(pause).right,
                lessThan(tester.getRect(stop).left),
              );
              expect(
                tester.getRect(stop).right,
                lessThan(tester.getRect(_chart).left),
              );
              if (scale == 1 && size.width >= 720) {
                expect(tester.getSize(hero).height, 174);
                expect(find.text(l.detailInputFormat), findsOneWidget);
                expect(find.text(l.detailSecondsAgo(8)), findsOneWidget);
                expect(find.text(l.detailSecondsAgo(4)), findsOneWidget);
                expect(find.text(l.detailNow), findsOneWidget);
              }
            }
          }
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }
  }
}
