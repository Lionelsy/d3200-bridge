// 试音自检切换推荐声场必须沿用生产 `RecorderController.setAudioProfile`
// 的全局通知语义；`test/ui/self_test_result_test.dart` 的测试夹具不得掩盖该副作用。

import 'dart:io';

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

/// Only the narrow self-test signals are faked; profile switching goes
/// through the real `RecorderController.setAudioProfile`.
class _FaithfulSelfTestController extends RecorderController {
  _FaithfulSelfTestController()
    : super(loadPersistedState: false, audioProfileSink: (_) async {});

  final ValueNotifier<SelfTestState> stateNotifier = ValueNotifier(
    const SelfTestState(),
  );
  final LiveLevelMeter meter = LiveLevelMeter();

  @override
  ValueListenable<SelfTestState> get selfTestState => stateNotifier;

  @override
  ValueListenable<LiveLevel> get liveInputLevel => meter;

  @override
  Future<void> startSelfTest() async {}

  @override
  Future<void> cancelSelfTest() async {}
}

String _stripComments(String source) {
  final out = StringBuffer();
  var i = 0;
  while (i < source.length) {
    final ch = source[i];
    final next = i + 1 < source.length ? source[i + 1] : '';
    if (ch == '/' && next == '/') {
      while (i < source.length && source[i] != '\n') {
        i++;
      }
    } else if (ch == '/' && next == '*') {
      i += 2;
      while (i + 1 < source.length &&
          !(source[i] == '*' && source[i + 1] == '/')) {
        i++;
      }
      i += 2;
    } else {
      out.write(ch);
      i++;
    }
  }
  return out.toString();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('production setAudioProfile notifies once when the profile changes', () {
    final c = RecorderController(
      loadPersistedState: false,
      audioProfileSink: (_) async {},
    );
    addTearDown(c.dispose);
    expect(c.audioProfile, AudioProfile.shirt);

    var notifies = 0;
    c.addListener(() => notifies++);

    c.setAudioProfile(AudioProfile.far);
    expect(c.audioProfile, AudioProfile.far);
    expect(
      notifies,
      1,
      reason: 'switching from the default shirt to the recommended far '
          'profile must emit one global notification so settings stay in sync',
    );

    // Re-selecting the same profile is a no-op.
    c.setAudioProfile(AudioProfile.far);
    expect(notifies, 1);
  });

  testWidgets('dialog apply uses production setAudioProfile and notifies', (
    tester,
  ) async {
    final c = _FaithfulSelfTestController();
    addTearDown(c.meter.dispose);
    addTearDown(c.stateNotifier.dispose);
    addTearDown(c.dispose);

    tester.view.physicalSize = const Size(720, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: c,
        child: MaterialApp(
          theme: AppTheme.light,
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
      ),
    );
    await tester.tap(find.byKey(const ValueKey('open-self-test')));
    await tester.pumpAndSettle();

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
    expect(notifies, 0, reason: 'narrow state updates stay narrow');

    final apply = find.byKey(const ValueKey('self-test-apply-profile'));
    await tester.ensureVisible(apply);
    await tester.pump();
    await tester.tap(apply);
    await tester.pump();

    expect(c.audioProfile, AudioProfile.far);
    expect(
      notifies,
      1,
      reason: 'the real setAudioProfile notifies globally on a profile change',
    );
    expect(find.byKey(const ValueKey('self-test-applied')), findsOneWidget);
  });

  test('self_test_result_test fake mirrors production notify semantics', () {
    final raw = File('test/ui/self_test_result_test.dart').readAsStringSync();
    final source = _stripComments(raw);

    final override = RegExp(
      r'void\s+setAudioProfile\s*\([^)]*\)\s*\{([^}]*)\}',
      dotAll: true,
    ).firstMatch(source);
    if (override != null) {
      final body = override.group(1)!;
      expect(
        body.contains('notifyListeners(') ||
            body.contains('super.setAudioProfile('),
        isTrue,
        reason:
            'the test fake overrides setAudioProfile and must keep the '
            'production notifyListeners() side effect (or delegate to super)',
      );
    }

    const marker = '结果块只跟随 selfTestState 窄信号';
    final testStart = source.indexOf(marker);
    expect(testStart, isNot(-1), reason: 'narrow-signal test is present');
    final nextTest = source.indexOf('testWidgets(', testStart + marker.length);
    final testBody = source.substring(
      testStart,
      nextTest == -1 ? source.length : nextTest,
    );
    final tap = testBody.indexOf('_applyButton()');
    if (tap != -1) {
      final afterTap = testBody.substring(tap);
      expect(
        RegExp(r'expect\s*\(\s*notifies\s*,\s*0\b').hasMatch(afterTap),
        isFalse,
        reason:
            'tapping the apply button calls the state-layer setAudioProfile, '
            'which notifies globally; the test must not assert zero notifies',
      );
    }
  });
}
