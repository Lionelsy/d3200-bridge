import 'package:anker_recorder/audio/audio_profile.dart';
import 'package:anker_recorder/audio/live_level_meter.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/self_test.dart';
import 'package:anker_recorder/ui/widgets/self_test_dialog.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import '../support/localized_app.dart';

Uint8List _constPcm(int count, int amplitude) {
  final data = ByteData(count * 2);
  for (var i = 0; i < count; i++) {
    data.setInt16(i * 2, amplitude, Endian.little);
  }
  return data.buffer.asUint8List();
}

class _FakeSelfTestController extends RecorderController {
  _FakeSelfTestController() : super(loadPersistedState: false);

  final ValueNotifier<SelfTestState> stateNotifier = ValueNotifier(
    const SelfTestState(),
  );
  final LiveLevelMeter meter = LiveLevelMeter();

  @override
  ValueListenable<SelfTestState> get selfTestState => stateNotifier;

  @override
  ValueListenable<LiveLevel> get liveInputLevel => meter;
}

_FakeSelfTestController _fake() {
  final c = _FakeSelfTestController();
  addTearDown(c.meter.dispose);
  addTearDown(c.stateNotifier.dispose);
  addTearDown(c.dispose);
  return c;
}

Future<void> _openDialog(
  WidgetTester tester,
  _FakeSelfTestController c,
  AppLocale locale,
) async {
  await pumpLocalized(
    tester,
    Builder(
      builder: (context) => Scaffold(
        body: Center(
          child: TextButton(
            key: const ValueKey('open-self-test'),
            onPressed: () => showSelfTestDialog(context),
            child: const Text('open'),
          ),
        ),
      ),
    ),
    locale: locale,
    controller: c,
    size: const Size(720, 1600),
  );
  await tester.tap(find.byKey(const ValueKey('open-self-test')));
  await tester.pumpAndSettle();
}

String _statusText(WidgetTester tester) => tester
    .widget<Text>(find.byKey(const ValueKey('self-test-status')))
    .data!;

String _primaryLabel(WidgetTester tester) => tester
    .widget<Text>(
      find.descendant(
        of: find.byKey(const ValueKey('self-test-primary')),
        matching: find.byType(Text),
      ),
    )
    .data!;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final en = lookupAppLocalizations(const Locale('en'));

  testWidgets('Chinese self-test dialog keeps its exact copy and readouts', (
    tester,
  ) async {
    final c = _fake();
    await _openDialog(tester, c, AppLocale.zh);

    expect(find.text('试音自检'), findsOneWidget);
    expect(find.text('关闭'), findsOneWidget);
    expect(find.text('开始试音'), findsOneWidget);
    expect(_statusText(tester), '准备就绪');
    final explainer = tester
        .widget<Text>(find.byKey(const ValueKey('self-test-explainer')))
        .data!;
    expect(explainer, contains('3 秒'));
    expect(explainer, contains('本地录音'));
    expect(explainer, contains('不含声场处理'));

    c.meter.addPcm16(_constPcm(4800, 1000));
    await tester.pump();
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('self-test-level-readout')))
          .data,
      'RMS -30 dBFS · 峰值 -30 dBFS',
    );

    c.stateNotifier.value = const SelfTestState(
      phase: SelfTestPhase.done,
      verdict: SelfTestVerdict.ok,
      maxRmsDb: -40.0,
      maxPeakDb: -20.0,
    );
    c.meter.addPcm16(_constPcm(4800, 1000));
    await tester.pump();
    expect(_statusText(tester), '音量正常');
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('self-test-result-readout')))
          .data,
      '实测 RMS -40.0 dBFS · 峰值 -20.0 dBFS',
    );
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('self-test-recommendation-note')))
          .data,
      '建议按本次实测电平给出，阈值仅作参考，不替代实际听感。',
    );
    final recommendation = recommendProfileForSelfTest(
      rmsDb: -40.0,
      peakDb: -20.0,
    );
    if (recommendation != null) {
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey('self-test-recommendation')),
            )
            .data,
        '参考建议：${recommendation.label}声场。${recommendation.description}',
      );
      expect(find.text('切换到推荐声场'), findsOneWidget);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('English self-test dialog uses the generated English copy', (
    tester,
  ) async {
    final c = _fake();
    await _openDialog(tester, c, AppLocale.en);

    expect(find.text(en.selfTestTitle), findsOneWidget);
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('self-test-explainer')))
          .data,
      en.selfTestExplainer,
    );
    expect(find.text(en.commonClose), findsOneWidget);
    expect(_statusText(tester), en.selfTestStatusReady);
    expect(_primaryLabel(tester), en.selfTestStart);

    final cases = <(SelfTestState, String, String)>[
      (
        const SelfTestState(phase: SelfTestPhase.starting),
        en.statusStartingRecording,
        en.commonCancel,
      ),
      (
        const SelfTestState(phase: SelfTestPhase.waiting),
        en.selfTestStatusWaiting,
        en.commonCancel,
      ),
      (
        const SelfTestState(phase: SelfTestPhase.recording),
        en.selfTestStatusMeasuring,
        en.commonCancel,
      ),
      (
        const SelfTestState(phase: SelfTestPhase.stopping),
        en.selfTestStatusStopping,
        en.menuBusyPleaseWait,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.done,
          verdict: SelfTestVerdict.ok,
        ),
        en.selfTestVerdictOk,
        en.selfTestStart,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.done,
          verdict: SelfTestVerdict.tooQuiet,
        ),
        en.selfTestVerdictTooQuiet,
        en.selfTestStart,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.done,
          verdict: SelfTestVerdict.clipping,
        ),
        en.selfTestVerdictClipping,
        en.selfTestStart,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.done,
          verdict: SelfTestVerdict.none,
        ),
        en.selfTestVerdictCancelled,
        en.selfTestStart,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.failed,
          failure: SelfTestFailure.startRefused,
        ),
        en.selfTestFailedStartRefused,
        en.selfTestStart,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.failed,
          failure: SelfTestFailure.startTimeout,
        ),
        en.selfTestFailedStartTimeout,
        en.selfTestStart,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.failed,
          failure: SelfTestFailure.noSignal,
        ),
        en.selfTestFailedNoSignal,
        en.selfTestStart,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.failed,
          failure: SelfTestFailure.interrupted,
        ),
        en.selfTestFailedInterrupted,
        en.selfTestStart,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.failed,
          failure: SelfTestFailure.superseded,
        ),
        en.selfTestFailedSuperseded,
        en.selfTestStart,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.failed,
          failure: SelfTestFailure.stopTimeout,
        ),
        en.selfTestFailedStopTimeout,
        en.selfTestStart,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.failed,
          failure: SelfTestFailure.disconnected,
        ),
        en.selfTestFailedDisconnected,
        en.selfTestStart,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.failed,
          failure: SelfTestFailure.error,
        ),
        en.selfTestFailedRetry,
        en.selfTestStart,
      ),
    ];

    for (final (state, status, label) in cases) {
      c.stateNotifier.value = state;
      await tester.pump();
      expect(
        _statusText(tester),
        status,
        reason: 'en status copy for ${state.phase}/${state.verdict}/${state.failure}',
      );
      expect(_primaryLabel(tester), label);
    }

    c.meter.addPcm16(_constPcm(4800, 1000));
    await tester.pump();
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('self-test-level-readout')))
          .data,
      en.selfTestLevelReadout('-30', '-30'),
    );

    c.stateNotifier.value = const SelfTestState(
      phase: SelfTestPhase.done,
      verdict: SelfTestVerdict.ok,
      maxRmsDb: -40.0,
      maxPeakDb: -20.0,
    );
    await tester.pump();
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('self-test-result-readout')))
          .data,
      en.selfTestResultReadout('-40.0', '-20.0'),
    );
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('self-test-recommendation-note')))
          .data,
      en.selfTestRecommendationNote,
    );
    final recommendation = recommendProfileForSelfTest(
      rmsDb: -40.0,
      peakDb: -20.0,
    );
    if (recommendation != null) {
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey('self-test-recommendation')),
            )
            .data,
        en.selfTestRecommendation(
          recommendation.label,
          recommendation.description,
        ),
      );
      expect(find.text(en.selfTestApplyProfile), findsOneWidget);
    }
    expect(tester.takeException(), isNull);
  });
}
