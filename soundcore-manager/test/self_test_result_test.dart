// 「试音自检」结果：实测 RMS / Peak（dBFS）、参考推荐声场与切换入口。

import 'package:anker_recorder/audio/audio_profile.dart';
import 'package:anker_recorder/audio/live_level_meter.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/self_test.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/widgets/self_test_dialog.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

class _FakeSelfTestController extends RecorderController {
  _FakeSelfTestController()
    : super(loadPersistedState: false, audioProfileSink: (_) async {});

  final ValueNotifier<SelfTestState> stateNotifier = ValueNotifier(
    const SelfTestState(),
  );
  final LiveLevelMeter meter = LiveLevelMeter();
  final List<AudioProfile> appliedProfiles = <AudioProfile>[];
  int startCalls = 0;
  int cancelCalls = 0;

  @override
  ValueListenable<SelfTestState> get selfTestState => stateNotifier;

  @override
  ValueListenable<LiveLevel> get liveInputLevel => meter;

  @override
  Future<void> startSelfTest() async {
    startCalls++;
  }

  @override
  Future<void> cancelSelfTest() async {
    cancelCalls++;
  }

  @override
  void setAudioProfile(AudioProfile profile) {
    if (audioProfile == profile) return;
    appliedProfiles.add(profile);
    super.setAudioProfile(profile);
  }
}

_FakeSelfTestController _fake() {
  final c = _FakeSelfTestController();
  addTearDown(c.meter.dispose);
  addTearDown(c.stateNotifier.dispose);
  addTearDown(c.dispose);
  return c;
}

void _setSurface(
  WidgetTester tester, {
  Size size = const Size(720, 1600),
}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Widget _app(RecorderController c, {double scale = 1}) {
  return ChangeNotifierProvider<RecorderController>.value(
    value: c,
    child: MaterialApp(
      theme: AppTheme.light,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: Builder(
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
    ),
  );
}

Future<void> _openDialog(
  WidgetTester tester,
  _FakeSelfTestController c, {
  SelfTestState? initial,
  Size size = const Size(720, 1600),
  double scale = 1,
}) async {
  if (initial != null) c.stateNotifier.value = initial;
  _setSurface(tester, size: size);
  await tester.pumpWidget(_app(c, scale: scale));
  await tester.tap(find.byKey(const ValueKey('open-self-test')));
  await tester.pumpAndSettle();
}

String _textOf(WidgetTester tester, Key key) =>
    tester.widget<Text>(find.byKey(key)).data!;

Finder _applyButton() => find.byKey(const ValueKey('self-test-apply-profile'));

void main() {
  testWidgets('done 且 verdict 非 none 时显示一位小数读数与中性无推荐说明', (
    tester,
  ) async {
    final c = _fake();
    await _openDialog(
      tester,
      c,
      initial: const SelfTestState(
        phase: SelfTestPhase.done,
        verdict: SelfTestVerdict.ok,
        maxRmsDb: -20.5,
        maxPeakDb: -10.0,
      ),
    );

    expect(find.byKey(const ValueKey('self-test-result')), findsOneWidget);
    expect(
      _textOf(tester, const ValueKey('self-test-result-readout')),
      '实测 RMS -20.5 dBFS · 峰值 -10.0 dBFS',
    );
    expect(
      _textOf(tester, const ValueKey('self-test-recommendation')),
      '没有明确的声场建议，可按当前声场继续试听。',
    );
    expect(_applyButton(), findsNothing, reason: '无推荐时不提供切换按钮');
    expect(
      _textOf(tester, const ValueKey('self-test-recommendation-note')),
      '建议按本次实测电平给出，阈值仅作参考，不替代实际听感。',
    );
    expect(
      _textOf(tester, const ValueKey('self-test-recommendation-note')),
      contains('参考'),
      reason: '阈值说明不得写成绝对结论',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('推荐远端声场：显示参考建议与说明，点击切换到推荐声场', (
    tester,
  ) async {
    final c = _fake();
    await _openDialog(
      tester,
      c,
      initial: const SelfTestState(
        phase: SelfTestPhase.done,
        verdict: SelfTestVerdict.ok,
        maxRmsDb: -40.0,
        maxPeakDb: -20.0,
      ),
    );

    final recommendationCopy = _textOf(
      tester,
      const ValueKey('self-test-recommendation'),
    );
    expect(
      recommendationCopy,
      '参考建议：远端声场。设备放在桌面或房间另一侧；强 AGC、噪声门、轻微存在感提升',
    );
    expect(recommendationCopy, isNot(contains('声场：')));
    expect(
      find.textContaining(AudioProfile.far.description),
      findsOneWidget,
    );
    final apply = _applyButton();
    expect(apply, findsOneWidget);
    expect(
      find.descendant(of: apply, matching: find.text('切换到推荐声场')),
      findsOneWidget,
    );

    await tester.ensureVisible(apply);
    await tester.pump();
    await tester.tap(apply);
    await tester.pump();

    expect(c.appliedProfiles, [AudioProfile.far]);
    expect(
      _textOf(tester, const ValueKey('self-test-applied')),
      '已切换到「${AudioProfile.far.label}」声场',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('tooQuiet / clipping 与阈值边界：推荐结果与推荐声场一致', (
    tester,
  ) async {
    final cases = <(SelfTestState, String, AudioProfile?)>[
      // A clipping peak recommends close before the RMS rule.
      (
        const SelfTestState(
          phase: SelfTestPhase.done,
          verdict: SelfTestVerdict.clipping,
          maxRmsDb: -3.0,
          maxPeakDb: -0.5,
        ),
        '接近削波：请离远一点或降低音量',
        AudioProfile.close,
      ),
      // Exactly -6 dBFS still counts as clipping threshold.
      (
        const SelfTestState(
          phase: SelfTestPhase.done,
          verdict: SelfTestVerdict.ok,
          maxRmsDb: -20.0,
          maxPeakDb: -6.0,
        ),
        '音量正常',
        AudioProfile.close,
      ),
      // A quiet take recommends far.
      (
        const SelfTestState(
          phase: SelfTestPhase.done,
          verdict: SelfTestVerdict.tooQuiet,
          maxRmsDb: -50.0,
          maxPeakDb: -40.0,
        ),
        '音量偏小：请靠近麦克风或提高说话音量',
        AudioProfile.far,
      ),
      // Exactly -36 dBFS RMS still recommends far.
      (
        const SelfTestState(
          phase: SelfTestPhase.done,
          verdict: SelfTestVerdict.ok,
          maxRmsDb: -36.0,
          maxPeakDb: -12.0,
        ),
        '音量正常',
        AudioProfile.far,
      ),
      // Both readings at the floor: measured verdict with no strong opinion.
      (
        const SelfTestState(
          phase: SelfTestPhase.done,
          verdict: SelfTestVerdict.ok,
          maxRmsDb: -96.0,
          maxPeakDb: -96.0,
        ),
        '音量正常',
        null,
      ),
    ];

    final c = _fake();
    await _openDialog(tester, c);
    for (final (state, status, expected) in cases) {
      c.stateNotifier.value = state;
      await tester.pump();

      expect(
        _textOf(tester, const ValueKey('self-test-status')),
        status,
        reason: '$state status copy',
      );
      expect(
        _textOf(tester, const ValueKey('self-test-result-readout')),
        '实测 RMS ${state.maxRmsDb.toStringAsFixed(1)} dBFS · '
        '峰值 ${state.maxPeakDb.toStringAsFixed(1)} dBFS',
        reason: '$state readout',
      );
      final expectedRecommendation = expected;
      if (expectedRecommendation == null) {
        expect(
          _textOf(tester, const ValueKey('self-test-recommendation')),
          contains('没有明确的声场建议'),
          reason: '$state no recommendation',
        );
        expect(_applyButton(), findsNothing);
      } else {
        final recommendationCopy = _textOf(
          tester,
          const ValueKey('self-test-recommendation'),
        );
        expect(
          recommendationCopy,
          '参考建议：${expectedRecommendation.label}声场。'
          '${expectedRecommendation.description}',
          reason: '$state recommendation label',
        );
        expect(
          recommendationCopy,
          isNot(contains('声场：')),
          reason: '$state recommendation must not repeat the colon',
        );
        expect(
          find.textContaining(expectedRecommendation.description),
          findsOneWidget,
          reason: '$state recommendation description',
        );
        expect(_applyButton(), findsOneWidget);
      }
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('done/none 与其它阶段不显示结果块', (tester) async {
    final c = _fake();
    await _openDialog(tester, c);

    const states = <SelfTestState>[
      SelfTestState(),
      SelfTestState(phase: SelfTestPhase.starting),
      SelfTestState(phase: SelfTestPhase.waiting),
      SelfTestState(phase: SelfTestPhase.recording),
      SelfTestState(phase: SelfTestPhase.stopping),
      SelfTestState(phase: SelfTestPhase.failed),
      SelfTestState(phase: SelfTestPhase.done, verdict: SelfTestVerdict.none),
    ];
    for (final state in states) {
      c.stateNotifier.value = state;
      await tester.pump();
      expect(
        find.byKey(const ValueKey('self-test-result')),
        findsNothing,
        reason: '$state must not show the measurement result block',
      );
      expect(_applyButton(), findsNothing);
    }
  });

  testWidgets('离开 done 后清除已切换状态，下一次结果不再显示旧的 applied', (
    tester,
  ) async {
    final c = _fake();
    const farState = SelfTestState(
      phase: SelfTestPhase.done,
      verdict: SelfTestVerdict.ok,
      maxRmsDb: -40.0,
      maxPeakDb: -20.0,
    );
    await _openDialog(tester, c, initial: farState);

    await tester.tap(_applyButton());
    await tester.pump();
    expect(find.byKey(const ValueKey('self-test-applied')), findsOneWidget);

    c.stateNotifier.value = const SelfTestState(
      phase: SelfTestPhase.starting,
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('self-test-result')), findsNothing);
    expect(find.byKey(const ValueKey('self-test-applied')), findsNothing);

    c.stateNotifier.value = farState;
    await tester.pump();
    expect(find.byKey(const ValueKey('self-test-result')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('self-test-applied')),
      findsNothing,
      reason: '新一次试音开始后不得残留上一次的已切换提示',
    );
    expect(_applyButton(), findsOneWidget);
  });

  testWidgets('结果块只跟随 selfTestState 窄信号，切换推荐声场走生产 setAudioProfile', (
    tester,
  ) async {
    final c = _fake();
    await _openDialog(tester, c);

    var notifies = 0;
    c.addListener(() => notifies++);
    c.stateNotifier.value = const SelfTestState(
      phase: SelfTestPhase.done,
      verdict: SelfTestVerdict.ok,
      maxRmsDb: -40.0,
      maxPeakDb: -20.0,
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('self-test-result')), findsOneWidget);
    expect(notifies, 0, reason: '窄信号更新不得触发全局 notify');
    await tester.ensureVisible(_applyButton());
    await tester.pump();
    await tester.tap(_applyButton());
    await tester.pump();
    expect(c.appliedProfiles, [AudioProfile.far]);
    expect(
      notifies,
      1,
      reason: '切换推荐声场会经 setAudioProfile 通知一次，设置页据此同步当前声场',
    );
  });

  testWidgets('520x1600 @2.0x 下结果块与推荐按钮可滚动且无溢出', (
    tester,
  ) async {
    final c = _fake();
    await _openDialog(
      tester,
      c,
      initial: const SelfTestState(
        phase: SelfTestPhase.done,
        verdict: SelfTestVerdict.clipping,
        maxRmsDb: -3.0,
        maxPeakDb: -0.5,
      ),
      size: const Size(520, 1600),
      scale: 2,
    );

    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('self-test-result')), findsOneWidget);
    final apply = _applyButton();
    await tester.ensureVisible(apply);
    await tester.pump();
    expect(apply, findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
