// Shell activity bar: the live elapsed clock is a leaf-only 1 Hz clock that
// matches the menu-bar 「已录」 wording, survives rapid controller notifications
// without resetting, stops outside live/App-started takes, and keeps two-line
// labels unclipped at 2x text.

import 'dart:async';

import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import '../support/device_take_authority.dart';
import '../support/settings_surface_isolation.dart';

class _PeriodicTracker {
  final List<({Duration period, Timer timer})> _periodic = [];

  T run<T>(T Function() body) => runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createPeriodicTimer: (self, parent, zone, period, callback) {
        final timer = parent.createPeriodicTimer(zone, period, callback);
        _periodic.add((period: period, timer: timer));
        return timer;
      },
    ),
  );

  List<Timer> active(Duration period) => _periodic
      .where((entry) => entry.period == period && entry.timer.isActive)
      .map((entry) => entry.timer)
      .toList(growable: false);

  void cancelAll() {
    for (final entry in _periodic) {
      entry.timer.cancel();
    }
    _periodic.clear();
  }
}

class _ShellController extends RecorderController with DeviceTakeAuthority {
  _ShellController() : super(loadPersistedState: false);

  Duration? elapsed;
  bool unknownTake = false;
  int refreshCalls = 0;
  final Map<String, RecordingViewData> views = {};
  RecordingReference? current;

  void showTake({
    bool live = false,
    bool paused = false,
    bool finalizing = false,
  }) {
    final reference = current ?? RecordingReference(sessionId: 'bar-take');
    current = reference;
    recording = live;
    pausedTake = paused;
    views[reference.key] = RecordingViewData(
      reference: reference,
      title: '当前录音',
      text: '',
      live: live,
      paused: paused,
      finalizing: finalizing,
      audioLocked: live || paused || finalizing,
    );
    notifyListeners();
  }

  @override
  Duration? get activeTakeElapsed => elapsed;

  @override
  RecordingReference? get currentRecordingReference => current;

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);

  @override
  bool get deviceTakeMayBeOpen => unknownTake;

  @override
  Future<void> refreshFilesOnTabEnter() async {
    refreshCalls++;
  }

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {}
}

Future<void> _pumpShell(
  WidgetTester tester,
  _ShellController controller, {
  Size size = const Size(390, 844),
  double scale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: controller,
      child: MaterialApp(
        theme: AppTheme.light,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: const AppShell(),
      ),
    ),
  );
  await tester.pump();
}

const _labelKey = ValueKey('active-recording-bar-label');

String _labelText(WidgetTester tester) {
  final finder = find.byKey(_labelKey);
  expect(finder, findsOneWidget);
  return tester.widget<Text>(finder).data!;
}

Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  testWidgets('live bar shows mm:ss and matches the menu-bar clock', (
    tester,
  ) async {
    final c = _ShellController()
      ..connected = true
      ..elapsed = const Duration(seconds: 65)
      ..showTake(live: true);
    addTearDown(c.dispose);
    await _pumpShell(tester, c);

    expect(find.text('录音中 01:05 · 打开'), findsOneWidget);
    expect(_labelText(tester), '录音中 01:05 · 打开');
    final label = tester.widget<Text>(find.byKey(_labelKey));
    expect(label.maxLines, 2);
    expect(label.overflow, TextOverflow.ellipsis);
    expect(MenuBarSnapshot.fromController(c).status, '已录 01:05');
    await _unmount(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('live bar formats hours as h:mm:ss like the menu bar', (
    tester,
  ) async {
    final c = _ShellController()
      ..connected = true
      ..elapsed = const Duration(hours: 1, minutes: 2, seconds: 3)
      ..showTake(live: true);
    addTearDown(c.dispose);
    await _pumpShell(tester, c);

    expect(find.text('录音中 1:02:03 · 打开'), findsOneWidget);
    expect(_labelText(tester), '录音中 1:02:03 · 打开');
    expect(MenuBarSnapshot.fromController(c).status, '已录 1:02:03');
    await _unmount(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a device-started live take keeps the plain label and no timer', (
    tester,
  ) async {
    final tracker = _PeriodicTracker();
    addTearDown(tracker.cancelAll);
    final c = _ShellController()
      ..connected = true
      ..elapsed = null
      ..deviceTake = true
      ..controllable = false
      ..showTake(live: true);
    addTearDown(c.dispose);

    await tracker.run(() async {
      await _pumpShell(tester, c);
      expect(find.text('录音中 · 打开'), findsOneWidget);
      expect(MenuBarSnapshot.fromController(c).status, '设备按键发起，请在录音豆上按键结束');
      expect(
        tester
            .widget<IconButton>(
              find.byKey(const ValueKey('active-recording-bar-pause')),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<IconButton>(
              find.byKey(const ValueKey('active-recording-bar-stop')),
            )
            .onPressed,
        isNull,
      );
      expect(find.byTooltip('本次录音由设备按键发起，请在录音豆上操作'), findsNWidgets(2));
      expect(
        tracker.active(const Duration(seconds: 1)),
        isEmpty,
        reason: 'a device-button take has no App start time to tick',
      );

      await tester.pump(const Duration(seconds: 2));
      expect(find.text('录音中 · 打开'), findsOneWidget);
      expect(tracker.active(const Duration(seconds: 1)), isEmpty);
      await _unmount(tester);
    });
    expect(tester.takeException(), isNull);
  });

  testWidgets('150 ms controller notifications never reset the 1 Hz leaf clock', (
    tester,
  ) async {
    final tracker = _PeriodicTracker();
    addTearDown(tracker.cancelAll);
    const base = Duration(milliseconds: 5900);
    final c = _ShellController()
      ..connected = true
      ..elapsed = base
      ..showTake(live: true);
    addTearDown(c.dispose);

    await tracker.run(() async {
      await _pumpShell(tester, c);
      expect(_labelText(tester), '录音中 00:05 · 打开');
      final timers = tracker.active(const Duration(seconds: 1));
      expect(timers, hasLength(1));
      final timerBefore = timers.single;

      var notifies = 0;
      void listener() => notifies++;
      c.addListener(listener);
      addTearDown(() => c.removeListener(listener));

      var fakeTime = Duration.zero;
      var expectedNotifies = 0;
      Future<void> step(Duration duration) async {
        fakeTime += duration;
        c.elapsed = base + fakeTime;
        c.notifyListeners();
        expectedNotifies++;
        await tester.pump(duration);
      }

      // 150 ms rebuilds keep landing before the first tick; neither the text
      // nor the timer may change before the full second elapses.
      for (var i = 0; i < 6; i++) {
        await step(const Duration(milliseconds: 150));
        expect(_labelText(tester), '录音中 00:05 · 打开');
        final active = tracker.active(const Duration(seconds: 1));
        expect(active, hasLength(1));
        expect(
          identical(active.single, timerBefore),
          isTrue,
          reason: 'a parent notification must not recreate the leaf timer',
        );
      }

      await step(const Duration(milliseconds: 100));
      expect(
        _labelText(tester),
        '录音中 00:06 · 打开',
        reason: 'the first tick fires exactly one second after mount',
      );
      expect(notifies, expectedNotifies);

      for (var i = 0; i < 6; i++) {
        await step(const Duration(milliseconds: 150));
        expect(_labelText(tester), '录音中 00:06 · 打开');
      }
      await step(const Duration(milliseconds: 100));
      expect(_labelText(tester), '录音中 00:07 · 打开');
      expect(notifies, expectedNotifies);

      // Update the controller clock without a notification and keep sending
      // 150 ms parent rebuilds: the visible text must stay at the last ticked
      // value until the next leaf tick reads the new elapsed value.
      c.elapsed = base + const Duration(milliseconds: 3100);
      for (var i = 0; i < 6; i++) {
        c.notifyListeners();
        expectedNotifies++;
        await tester.pump(const Duration(milliseconds: 150));
        expect(
          _labelText(tester),
          '录音中 00:07 · 打开',
          reason: 'a parent rebuild must not refresh the clock text',
        );
      }
      c.notifyListeners();
      expectedNotifies++;
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        _labelText(tester),
        '录音中 00:09 · 打开',
        reason: 'the leaf tick reads the fresh elapsed value',
      );
      expect(
        notifies,
        expectedNotifies,
        reason: 'the leaf timer must never notify the controller',
      );

      await _unmount(tester);
      expect(tracker.active(const Duration(seconds: 1)), isEmpty);
    });
    expect(tester.takeException(), isNull);
  });

  testWidgets('leaving live cancels the clock and resuming rebuilds it', (
    tester,
  ) async {
    final tracker = _PeriodicTracker();
    addTearDown(tracker.cancelAll);
    final c = _ShellController()
      ..connected = true
      ..elapsed = const Duration(seconds: 10)
      ..showTake(live: true);
    addTearDown(c.dispose);

    await tracker.run(() async {
      await _pumpShell(tester, c);
      expect(_labelText(tester), '录音中 00:10 · 打开');
      expect(tracker.active(const Duration(seconds: 1)), hasLength(1));

      c.showTake(paused: true);
      await tester.pump();
      expect(_labelText(tester), '录音已暂停 · 打开');
      expect(tracker.active(const Duration(seconds: 1)), isEmpty);
      await tester.pump(const Duration(seconds: 2));
      expect(_labelText(tester), '录音已暂停 · 打开');
      expect(tracker.active(const Duration(seconds: 1)), isEmpty);

      c.elapsed = const Duration(seconds: 12);
      c.showTake(live: true);
      await tester.pump();
      expect(_labelText(tester), '录音中 00:12 · 打开');
      expect(tracker.active(const Duration(seconds: 1)), hasLength(1));

      c.elapsed = const Duration(seconds: 13);
      await tester.pump(const Duration(milliseconds: 900));
      expect(
        _labelText(tester),
        '录音中 00:12 · 打开',
        reason: 'the resumed clock starts at zero and ticks after one second',
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(_labelText(tester), '录音中 00:13 · 打开');

      c.showTake(finalizing: true);
      await tester.pump();
      expect(_labelText(tester), '正在保存 · 打开');
      expect(tracker.active(const Duration(seconds: 1)), isEmpty);
      await tester.pump(const Duration(seconds: 2));
      expect(_labelText(tester), '正在保存 · 打开');

      c.unknownTake = true;
      c.showTake();
      await tester.pump();
      expect(_labelText(tester), '录音状态待确认 · 打开');
      expect(tracker.active(const Duration(seconds: 1)), isEmpty);
      await tester.pump(const Duration(seconds: 2));
      expect(_labelText(tester), '录音状态待确认 · 打开');

      c.unknownTake = false;
      c.elapsed = const Duration(seconds: 20);
      c.showTake(live: true);
      await tester.pump();
      expect(_labelText(tester), '录音中 00:20 · 打开');
      expect(tracker.active(const Duration(seconds: 1)), hasLength(1));

      await _unmount(tester);
      expect(tracker.active(const Duration(seconds: 1)), isEmpty);
      await tester.pump(const Duration(seconds: 2));
    });
    expect(tester.takeException(), isNull);
  });

  testWidgets('the active bar keeps its token padding', (tester) async {
    final c = _ShellController()
      ..connected = true
      ..elapsed = null
      ..showTake(live: true);
    addTearDown(c.dispose);
    await _pumpShell(tester, c);

    final bar = tester.widget<Container>(
      find.byKey(const ValueKey('active-recording-bar')),
    );
    expect(
      bar.padding,
      const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppLayout.activeRecordingBarVerticalPadding,
      ),
    );
    await _unmount(tester);
    expect(tester.takeException(), isNull);
  });

  for (final scenario in <(String, Size, Duration, String)>[
    (
      '320x740@2x 65s',
      const Size(320, 740),
      const Duration(seconds: 65),
      '录音中 01:05 · 打开',
    ),
    (
      '390x740@2x 12:34:56',
      const Size(390, 740),
      const Duration(hours: 12, minutes: 34, seconds: 56),
      '录音中 12:34:56 · 打开',
    ),
  ]) {
    testWidgets('${scenario.$1} keeps the label unclipped on two lines', (
      tester,
    ) async {
      final c = _ShellController()
        ..connected = true
        ..elapsed = scenario.$3
        ..showTake(live: true);
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: scenario.$2, scale: 2);

      expect(find.text(scenario.$4), findsOneWidget);
      final finder = find.byKey(_labelKey);
      expect(finder, findsOneWidget);
      final text = tester.widget<Text>(finder);
      expect(text.data, scenario.$4);
      expect(text.maxLines, 2);
      expect(text.overflow, TextOverflow.ellipsis);
      final paragraph = tester.renderObject<RenderParagraph>(finder);
      expect(
        paragraph.didExceedMaxLines,
        isFalse,
        reason: '${scenario.$1}: the two-line label must not be truncated',
      );
      expect(tester.takeException(), isNull);
      await _unmount(tester);
    });
  }
}
