// Adversarial timings for the shell's live recording bar clock.
//
// The standard suite checks the basic wording and one notification pattern.
// This file stresses the leaf timer with a 150 ms notification storm across
// the 59:59 -> 1:00:00 boundary, rapid pause/live bounces that could leak
// timers, device-started takes that gain or lose an elapsed clock, negative
// and backwards elapsed values, a take disappearing mid-storm, unmounting
// while the storm continues, and an hour-long label at 2x text.

import 'dart:async';

import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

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

class _ShellController extends RecorderController {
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

  void clearTake() {
    current = null;
    recording = false;
    views.clear();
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

  testWidgets(
    'a 150 ms notification storm across the hour boundary updates only on the leaf tick',
    (tester) async {
      final tracker = _PeriodicTracker();
      addTearDown(tracker.cancelAll);
      const base = Duration(minutes: 59, seconds: 59, milliseconds: 900);
      final c = _ShellController()
        ..connected = true
        ..elapsed = base
        ..showTake(live: true);
      addTearDown(c.dispose);

      await tracker.run(() async {
        await _pumpShell(tester, c);
        expect(_labelText(tester), '录音中 59:59 · 打开');
        expect(MenuBarSnapshot.fromController(c).status, '已录 59:59');
        final timers = tracker.active(const Duration(seconds: 1));
        expect(timers, hasLength(1));
        final timer = timers.single;

        var notifies = 0;
        void listener() => notifies++;
        c.addListener(listener);
        addTearDown(() => c.removeListener(listener));

        var fakeTime = Duration.zero;
        Future<void> step(Duration duration) async {
          fakeTime += duration;
          c.elapsed = base + fakeTime;
          c.notifyListeners();
          await tester.pump(duration);
        }

        for (var i = 0; i < 6; i++) {
          await step(const Duration(milliseconds: 150));
          expect(_labelText(tester), '录音中 59:59 · 打开');
        }
        // At 900 ms the controller already reads one hour, but the leaf has
        // not ticked yet and parent rebuilds must not reveal the new hour.
        expect(c.elapsed!.inSeconds, 3600);
        await step(const Duration(milliseconds: 100));
        expect(_labelText(tester), '录音中 1:00:00 · 打开');
        expect(MenuBarSnapshot.fromController(c).status, '已录 1:00:00');
        expect(
          identical(tracker.active(const Duration(seconds: 1)).single, timer),
          isTrue,
          reason: 'a parent notification must never replace the leaf timer',
        );

        for (var i = 0; i < 6; i++) {
          await step(const Duration(milliseconds: 150));
          expect(_labelText(tester), '录音中 1:00:00 · 打开');
        }
        await step(const Duration(milliseconds: 100));
        expect(_labelText(tester), '录音中 1:00:01 · 打开');
        expect(notifies, 14);

        await _unmount(tester);
        expect(tracker.active(const Duration(seconds: 1)), isEmpty);
      });
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'rapid pause and live bounces leave one timer and restart each live clock',
    (tester) async {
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

        for (var i = 0; i < 6; i++) {
          c.showTake(paused: true);
          await tester.pump();
          expect(_labelText(tester), '录音已暂停 · 打开');
          expect(
            tracker.active(const Duration(seconds: 1)),
            isEmpty,
            reason: 'each pause must cancel the leaf clock',
          );

          final seconds = 10 + i + 1;
          c.elapsed = Duration(seconds: seconds);
          c.showTake(live: true);
          await tester.pump();
          final expected =
              '录音中 00:${seconds.toString().padLeft(2, '0')} · 打开';
          expect(_labelText(tester), expected);
          expect(
            tracker.active(const Duration(seconds: 1)),
            hasLength(1),
            reason: 'each live edge must rebuild exactly one leaf clock',
          );

          await tester.pump(const Duration(milliseconds: 500));
          expect(_labelText(tester), expected);
          expect(tracker.active(const Duration(seconds: 1)), hasLength(1));
        }

        // 500 ms have elapsed since the final live edge; a 400 ms step with a
        // parent notification keeps 00:16, then the 1 s tick shows 00:17.
        c.notifyListeners();
        await tester.pump(const Duration(milliseconds: 400));
        expect(_labelText(tester), '录音中 00:16 · 打开');
        expect(tracker.active(const Duration(seconds: 1)), hasLength(1));

        c.elapsed = const Duration(seconds: 17);
        c.notifyListeners();
        await tester.pump(const Duration(milliseconds: 100));
        expect(_labelText(tester), '录音中 00:17 · 打开');

        await _unmount(tester);
        expect(tracker.active(const Duration(seconds: 1)), isEmpty);
      });
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a device-started take gains and loses its leaf clock with elapsed availability',
    (tester) async {
      final tracker = _PeriodicTracker();
      addTearDown(tracker.cancelAll);
      final c = _ShellController()
        ..connected = true
        ..elapsed = null
        ..showTake(live: true);
      addTearDown(c.dispose);

      await tracker.run(() async {
        await _pumpShell(tester, c);
        expect(_labelText(tester), '录音中 · 打开');
        expect(tracker.active(const Duration(seconds: 1)), isEmpty);

        for (var i = 0; i < 12; i++) {
          c.notifyListeners();
          await tester.pump(const Duration(milliseconds: 150));
          expect(_labelText(tester), '录音中 · 打开');
        }
        expect(tracker.active(const Duration(seconds: 1)), isEmpty);

        // An App start token arrives while the take is already live.
        c.elapsed = const Duration(seconds: 5);
        c.showTake(live: true);
        await tester.pump();
        expect(_labelText(tester), '录音中 00:05 · 打开');
        expect(tracker.active(const Duration(seconds: 1)), hasLength(1));

        c.elapsed = const Duration(seconds: 6);
        c.notifyListeners();
        await tester.pump(const Duration(milliseconds: 999));
        expect(_labelText(tester), '录音中 00:05 · 打开');
        c.notifyListeners();
        await tester.pump(const Duration(milliseconds: 1));
        expect(_labelText(tester), '录音中 00:06 · 打开');

        // The token is retired while the take stays live: back to plain text.
        c.elapsed = null;
        c.showTake(live: true);
        await tester.pump();
        expect(_labelText(tester), '录音中 · 打开');
        expect(tracker.active(const Duration(seconds: 1)), isEmpty);
        await tester.pump(const Duration(seconds: 2));
        expect(_labelText(tester), '录音中 · 打开');
        expect(tracker.active(const Duration(seconds: 1)), isEmpty);

        await _unmount(tester);
      });
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'negative and backwards elapsed values clamp and refresh on the next tick',
    (tester) async {
      final tracker = _PeriodicTracker();
      addTearDown(tracker.cancelAll);
      final c = _ShellController()
        ..connected = true
        ..elapsed = const Duration(seconds: -5)
        ..showTake(live: true);
      addTearDown(c.dispose);

      await tracker.run(() async {
        await _pumpShell(tester, c);
        expect(_labelText(tester), '录音中 00:00 · 打开');
        expect(MenuBarSnapshot.fromController(c).status, '已录 00:00');
        expect(tracker.active(const Duration(seconds: 1)), hasLength(1));

        await tester.pump(const Duration(seconds: 1));
        expect(_labelText(tester), '录音中 00:00 · 打开');

        c.elapsed = const Duration(seconds: 65);
        c.notifyListeners();
        await tester.pump(const Duration(milliseconds: 999));
        expect(
          _labelText(tester),
          '录音中 00:00 · 打开',
          reason: 'only the leaf tick may publish a fresh elapsed value',
        );
        await tester.pump(const Duration(milliseconds: 1));
        expect(_labelText(tester), '录音中 01:05 · 打开');

        // A backwards clock jump is shown at the next tick, not mid-second.
        c.elapsed = const Duration(seconds: 5);
        c.notifyListeners();
        await tester.pump(const Duration(seconds: 1));
        expect(_labelText(tester), '录音中 00:05 · 打开');

        await _unmount(tester);
        expect(tracker.active(const Duration(seconds: 1)), isEmpty);
      });
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('ending the take mid-storm removes the bar and cancels its timer', (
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

      for (var i = 0; i < 3; i++) {
        c.notifyListeners();
        await tester.pump(const Duration(milliseconds: 150));
      }

      c.clearTake();
      await tester.pump();
      expect(find.byKey(const ValueKey('active-recording-bar')), findsNothing);
      expect(find.byKey(_labelKey), findsNothing);
      expect(tracker.active(const Duration(seconds: 1)), isEmpty);

      // Further notifications must not resurrect the bar or leak a timer.
      for (var i = 0; i < 8; i++) {
        c.notifyListeners();
        await tester.pump(const Duration(milliseconds: 150));
      }
      expect(find.byKey(_labelKey), findsNothing);
      expect(tracker.active(const Duration(seconds: 1)), isEmpty);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('unmounting during a notification storm cancels the leaf timer', (
    tester,
  ) async {
    final tracker = _PeriodicTracker();
    addTearDown(tracker.cancelAll);
    final c = _ShellController()
      ..connected = true
      ..elapsed = const Duration(seconds: 15)
      ..showTake(live: true);
    addTearDown(c.dispose);

    await tracker.run(() async {
      await _pumpShell(tester, c);
      expect(_labelText(tester), '录音中 00:15 · 打开');
      expect(tracker.active(const Duration(seconds: 1)), hasLength(1));

      for (var i = 0; i < 4; i++) {
        c.notifyListeners();
        await tester.pump(const Duration(milliseconds: 150));
        expect(_labelText(tester), '录音中 00:15 · 打开');
      }

      await _unmount(tester);
      expect(tracker.active(const Duration(seconds: 1)), isEmpty);

      for (var i = 0; i < 5; i++) {
        c.notifyListeners();
        await tester.pump(const Duration(milliseconds: 150));
      }
      expect(tracker.active(const Duration(seconds: 1)), isEmpty);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('390x740@2x keeps an hour-long live label unclipped', (
    tester,
  ) async {
    final c = _ShellController()
      ..connected = true
      ..elapsed = const Duration(hours: 1)
      ..showTake(live: true);
    addTearDown(c.dispose);
    await _pumpShell(tester, c, size: const Size(390, 740), scale: 2);

    expect(find.text('录音中 1:00:00 · 打开'), findsOneWidget);
    final finder = find.byKey(_labelKey);
    expect(finder, findsOneWidget);
    final text = tester.widget<Text>(finder);
    expect(text.data, '录音中 1:00:00 · 打开');
    expect(text.maxLines, 2);
    expect(text.overflow, TextOverflow.ellipsis);
    final paragraph = tester.renderObject<RenderParagraph>(finder);
    expect(paragraph.didExceedMaxLines, isFalse);
    expect(tester.takeException(), isNull);
    await _unmount(tester);
  });
}
