// The 试音自检 entry and its modal dialog.
//
// The settings page only owns a text action inside the existing 「诊断」 group:
// it adds no SectionGroup, no SectionLabel, no AppSwitch and no SurfaceCard,
// and the read-only 「音频链路」 group keeps its display-only contract. The
// dialog itself is driven exclusively by narrow signals (`selfTestState`,
// `liveInputLevel`), so no phase change or level window rebuilds the settings
// page or any other `context.watch<RecorderController>()` subtree.
//
// The `RecorderController` subclass below fakes the narrow signals and counts
// the two intents; the real state machine has its own suite.

import 'package:anker_recorder/audio/live_level_meter.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/self_test.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/widgets/self_test_dialog.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import '../support/settings_surface_isolation.dart';

Uint8List _const(int count, int amplitude) {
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

Widget _app(RecorderController c, Widget home, {double scale = 1}) {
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
      home: home,
    ),
  );
}

/// Pumps a host route whose button opens the production dialog.
Future<void> _openDialog(
  WidgetTester tester,
  _FakeSelfTestController c, {
  Size size = const Size(720, 1600),
  double scale = 1,
}) async {
  _setSurface(tester, size: size);
  await tester.pumpWidget(
    _app(
      c,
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
      scale: scale,
    ),
  );
  await tester.tap(find.byKey(const ValueKey('open-self-test')));
  await tester.pumpAndSettle();
}

String _status(WidgetTester tester) => tester
    .widget<Text>(find.byKey(const ValueKey('self-test-status')))
    .data!;

TextButton _primary(WidgetTester tester) => tester.widget<TextButton>(
  find.byKey(const ValueKey('self-test-primary')),
);

String _primaryLabel(WidgetTester tester) => tester
    .widget<Text>(
      find.descendant(
        of: find.byKey(const ValueKey('self-test-primary')),
        matching: find.byType(Text),
      ),
    )
    .data!;

Color _barColor(WidgetTester tester, int index) {
  final widget = tester.widget(find.byKey(ValueKey('live-level-bar-$index')));
  if (widget is AnimatedContainer) {
    return ((widget.decoration)! as BoxDecoration).color!;
  }
  if (widget is Container) {
    final decoration = widget.decoration;
    if (decoration is BoxDecoration && decoration.color != null) {
      return decoration.color!;
    }
    return widget.color!;
  }
  fail('unexpected bar widget: ${widget.runtimeType}');
}

int _activeBars(WidgetTester tester, Color active) {
  var count = 0;
  for (var i = 0; i < 5; i++) {
    if (_barColor(tester, i) == active) count++;
  }
  return count;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);
  testWidgets('settings diagnostics exposes the self-test entry and opens the '
      'dialog', (tester) async {
    final c = _fake();
    _setSurface(tester, size: const Size(720, 2400));
    await tester.pumpWidget(_app(c, const SettingsScreen()));
    await tester.pump();

    final diagnostics = find.byKey(
      const ValueKey('settings-diagnostics-group'),
    );
    final pipeline = find.byKey(
      const ValueKey('settings-audio-pipeline-group'),
    );
    final entry = find.byKey(const ValueKey('settings-self-test'));
    await tester.ensureVisible(diagnostics);
    await tester.pumpAndSettle();

    expect(
      find.descendant(of: diagnostics, matching: entry),
      findsOneWidget,
      reason: 'the entry belongs to the existing 诊断 group',
    );
    expect(
      find.descendant(of: pipeline, matching: entry),
      findsNothing,
      reason: 'the self-test entry belongs only to the 诊断 group',
    );
    // The pipeline stays display-only apart from its two owned controls:
    // the default-input action and the auto-restore guard switch.
    final pipelineInteractive = find.descendant(
      of: pipeline,
      matching: find.byWidgetPredicate(
        (w) =>
            w is Switch ||
            w is IconButton ||
            w is ButtonStyleButton ||
            w is SegmentedButton ||
            w is Slider ||
            w is Checkbox ||
            w is Radio ||
            w is TextField,
      ),
    );
    expect(pipelineInteractive, findsNWidgets(2));
    expect(
      find.descendant(
        of: pipeline,
        matching: find.byKey(const ValueKey('settings-fix-default-input')),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: pipeline,
        matching: find.byKey(const ValueKey('settings-auto-restore-input')),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: diagnostics, matching: find.text('试音自检')),
      findsOneWidget,
    );

    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('self-test-dialog')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the dialog shows phase/verdict copy from the narrow notifier', (
    tester,
  ) async {
    final c = _fake();
    await _openDialog(tester, c);

    // phase, verdict, failure -> exact status copy, primary label, enabled.
    final cases = <(SelfTestState, String, String, bool)>[
      (const SelfTestState(), '准备就绪', '开始试音', true),
      (
        const SelfTestState(phase: SelfTestPhase.starting),
        '正在开始录音…',
        '取消',
        true,
      ),
      (
        const SelfTestState(phase: SelfTestPhase.waiting),
        '等待设备声音…',
        '取消',
        true,
      ),
      (
        const SelfTestState(phase: SelfTestPhase.recording),
        '正在测量 3 秒…',
        '取消',
        true,
      ),
      (
        const SelfTestState(phase: SelfTestPhase.stopping),
        '正在结束试音录音…',
        '请稍候',
        false,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.done,
          verdict: SelfTestVerdict.ok,
        ),
        '音量正常',
        '开始试音',
        true,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.done,
          verdict: SelfTestVerdict.tooQuiet,
        ),
        '音量偏小：请靠近麦克风或提高说话音量',
        '开始试音',
        true,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.done,
          verdict: SelfTestVerdict.clipping,
        ),
        '接近削波：请离远一点或降低音量',
        '开始试音',
        true,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.done,
          verdict: SelfTestVerdict.none,
        ),
        '试音已取消',
        '开始试音',
        true,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.failed,
          failure: SelfTestFailure.startRefused,
        ),
        '未能开始：请确认设备已连接且当前没有录音',
        '开始试音',
        true,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.failed,
          failure: SelfTestFailure.startTimeout,
        ),
        '等待开始超时，请重试',
        '开始试音',
        true,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.failed,
          failure: SelfTestFailure.noSignal,
        ),
        '没有收到设备声音：请确认设备正在录音',
        '开始试音',
        true,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.failed,
          failure: SelfTestFailure.interrupted,
        ),
        '录音被中断，请重试',
        '开始试音',
        true,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.failed,
          failure: SelfTestFailure.superseded,
        ),
        '试音已被取消',
        '开始试音',
        true,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.failed,
          failure: SelfTestFailure.stopTimeout,
        ),
        '结束录音超时，请在设备上停止录音',
        '开始试音',
        true,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.failed,
          failure: SelfTestFailure.disconnected,
        ),
        '设备连接已断开，请重新连接后重试',
        '开始试音',
        true,
      ),
      (
        const SelfTestState(
          phase: SelfTestPhase.failed,
          failure: SelfTestFailure.error,
        ),
        '试音失败，请重试',
        '开始试音',
        true,
      ),
    ];

    for (final (state, status, label, enabled) in cases) {
      c.stateNotifier.value = state;
      await tester.pump();
      expect(
        _status(tester),
        status,
        reason:
            'status copy for ${state.phase}/${state.verdict}/${state.failure}',
      );
      expect(_primaryLabel(tester), label);
      expect(
        _primary(tester).onPressed == null,
        !enabled,
        reason: 'primary enabled state for ${state.phase}',
      );
    }

    // The fixed explainer states the scope of what a self-test proves.
    final explainer = tester
        .widget<Text>(find.byKey(const ValueKey('self-test-explainer')))
        .data!;
    expect(explainer, contains('3 秒'));
    expect(explainer, contains('本地录音'));
    expect(
      explainer,
      contains('不含声场处理'),
      reason: 'the level is pre-DSP device input; the profile cannot be tested',
    );
    expect(
      explainer,
      isNot(contains('退出')),
      reason:
          'dispose only makes a best-effort stop; the copy must not promise '
          'that quitting always ends the recording',
    );
  });

  testWidgets('the primary action calls startSelfTest and cancelSelfTest', (
    tester,
  ) async {
    final c = _fake();
    await _openDialog(tester, c);

    await tester.tap(find.byKey(const ValueKey('self-test-primary')));
    await tester.pump();
    expect(c.startCalls, 1);
    expect(c.cancelCalls, 0);

    c.stateNotifier.value = const SelfTestState(
      phase: SelfTestPhase.waiting,
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('self-test-primary')));
    await tester.pump();
    expect(c.cancelCalls, 1);
    expect(c.startCalls, 1, reason: 'a running self-test is cancelled, not '
        'restarted');

    c.stateNotifier.value = const SelfTestState(
      phase: SelfTestPhase.stopping,
    );
    await tester.pump();
    expect(_primary(tester).onPressed, isNull);
  });

  testWidgets('closing while running cancels and pops', (tester) async {
    final c = _fake();
    await _openDialog(tester, c);

    c.stateNotifier.value = const SelfTestState(
      phase: SelfTestPhase.recording,
    );
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('self-test-close')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('self-test-dialog')),
      findsNothing,
      reason: 'the local closing flag must bypass PopScope(canPop: running)',
    );
    expect(c.cancelCalls, 1);
  });

  testWidgets('the dialog shows five level bars from liveInputLevel without a '
      'global notify', (tester) async {
    final c = _fake();
    await _openDialog(tester, c);

    var notifies = 0;
    c.addListener(() => notifies++);

    // 1000 / 32768 = -30.3 dBFS: two of the five thresholds are crossed.
    c.meter.addPcm16(_const(4800, 1000));
    await tester.pump();

    final bars = find.byKey(const ValueKey('self-test-level-bars'));
    expect(bars, findsOneWidget);
    expect(
      _activeBars(tester, AppColors.live),
      2,
      reason: 'the dialog bars use the same narrow level signal as the hero',
    );
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('self-test-level-readout')))
          .data,
      'RMS -30 dBFS · 峰值 -30 dBFS',
    );
    expect(
      notifies,
      0,
      reason: 'a level window must not rebuild the settings/shell watchers',
    );
  });

  testWidgets('the dialog fits 520x1600 at 2.0x without overflow', (
    tester,
  ) async {
    final c = _fake();
    c.stateNotifier.value = const SelfTestState(
      phase: SelfTestPhase.failed,
      failure: SelfTestFailure.stopTimeout,
    );
    await _openDialog(
      tester,
      c,
      size: const Size(520, 1600),
      scale: 2,
    );

    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('self-test-explainer')), findsOneWidget);
    expect(find.byKey(const ValueKey('self-test-status')), findsOneWidget);
    expect(find.byKey(const ValueKey('self-test-close')), findsOneWidget);
    final primary = find.byKey(const ValueKey('self-test-primary'));
    await tester.ensureVisible(primary);
    await tester.pump();
    expect(primary, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Tab reaches 关闭 then 开始试音; Space activates and Esc never '
      'dismisses', (tester) async {
    final c = _fake();
    await _openDialog(tester, c);

    final close = find.byKey(const ValueKey('self-test-close'));
    final primary = find.byKey(const ValueKey('self-test-primary'));

    // Escape is not a way out: barrierDismissible is false so the route's
    // DismissAction stays disabled for both idle and running states.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byKey(const ValueKey('self-test-dialog')), findsOneWidget);
    expect(c.cancelCalls, 0);

    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    final order = await _collectFocusOrder(tester, {
      'close': close,
      'primary': primary,
    });
    expect(order, ['close', 'primary']);

    await _tabTo(tester, primary);
    expect(_focusWithin(primary), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(c.startCalls, 1, reason: 'Space activates the primary action once');

    c.stateNotifier.value = const SelfTestState(
      phase: SelfTestPhase.waiting,
    );
    await tester.pump();
    await _tabTo(tester, primary);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(c.cancelCalls, 1, reason: 'Space cancels a running self-test');

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(
      find.byKey(const ValueKey('self-test-dialog')),
      findsOneWidget,
      reason: 'Escape must not dismiss a running self-test either',
    );
    expect(c.cancelCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('closing an idle self-test closes without cancelling', (
    tester,
  ) async {
    final c = _fake();
    await _openDialog(tester, c);

    await tester.tap(find.byKey(const ValueKey('self-test-close')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('self-test-dialog')), findsNothing);
    expect(c.startCalls, 0);
    expect(c.cancelCalls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the dialog fits 320x740 at 2x with a result block and keeps '
      'the actions reachable', (tester) async {
    final c = _fake();
    c.stateNotifier.value = const SelfTestState(
      phase: SelfTestPhase.done,
      verdict: SelfTestVerdict.ok,
      maxRmsDb: -40.0,
      maxPeakDb: -20.0,
    );
    await _openDialog(
      tester,
      c,
      size: const Size(320, 740),
      scale: 2,
    );

    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('self-test-result')), findsOneWidget);
    final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
    expect(dialog.scrollable, isTrue);

    final close = find.byKey(const ValueKey('self-test-close'));
    final primary = find.byKey(const ValueKey('self-test-primary'));
    expect(close.hitTestable(), findsOneWidget);
    expect(primary.hitTestable(), findsOneWidget);
    expect(tester.getRect(close).bottom, lessThan(740));
    expect(tester.getRect(primary).bottom, lessThan(740));

    final apply = find.byKey(const ValueKey('self-test-apply-profile'));
    expect(apply, findsOneWidget);
    await tester.ensureVisible(apply);
    await tester.pump();
    expect(apply.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

bool _focusWithin(Finder finder) {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return false;
  if (finder.evaluate().contains(context)) return true;
  var found = false;
  context.visitAncestorElements((element) {
    if (finder.evaluate().contains(element)) {
      found = true;
      return false;
    }
    return true;
  });
  return found;
}

Future<void> _tabTo(WidgetTester tester, Finder target, {int max = 30}) async {
  for (var i = 0; i < max; i++) {
    if (_focusWithin(target)) return;
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
  }
  fail('focus never reached $target within $max Tab presses');
}

Future<List<String>> _collectFocusOrder(
  WidgetTester tester,
  Map<String, Finder> targets, {
  int max = 30,
}) async {
  final seen = <String>[];
  for (var i = 0; i < max && seen.length < targets.length; i++) {
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    for (final entry in targets.entries) {
      if (!seen.contains(entry.key) && _focusWithin(entry.value)) {
        seen.add(entry.key);
      }
    }
  }
  return seen;
}
