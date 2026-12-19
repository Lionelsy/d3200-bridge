// 内嵌 live hero 的 1 Hz 叶子计时必须感知可见性：切到其他 Tab 后，
// 详情仍留在 IndexedStack 中（不 dispose），计时器必须立即取消；切回时恢复。
import 'dart:async';

import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import '../support/settings_surface_isolation.dart';

/// Records periodic timers created inside [run] so cancellation can be checked
/// without relying on wall-clock sleeps.
class _TimerTracker {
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

class _HiddenTimerController extends RecorderController {
  _HiddenTimerController() : super(loadPersistedState: false);

  final Map<String, RecordingViewData> views = {};
  RecordingReference? current;
  Duration? elapsedValue;

  @override
  Duration? get activeTakeElapsed => elapsedValue;

  @override
  RecordingReference? get currentRecordingReference => current;

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);

  @override
  bool get deviceTakeMayBeOpen => false;

  @override
  bool get isLiveSession => recording;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  testWidgets(
    'embedded live hero cancels its 1 Hz timer when its tab is hidden',
    (tester) async {
      const reference = RecordingReference(sessionId: 'hidden-live-timer');
      final controller = _HiddenTimerController()
        ..current = reference
        ..recording = true
        ..connected = true
        ..elapsedValue = const Duration(seconds: 5)
        ..views[reference.key] = const RecordingViewData(
          reference: reference,
          title: '活跃录音',
          text: '实时文字',
          live: true,
        );
      addTearDown(controller.dispose);
      final tracker = _TimerTracker();
      addTearDown(tracker.cancelAll);
      final tab = ValueNotifier<int>(0);
      addTearDown(tab.dispose);

      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tracker.run(() async {
        await tester.pumpWidget(
          ChangeNotifierProvider<RecorderController>.value(
            value: controller,
            child: MaterialApp(
              theme: AppTheme.light,
              home: Scaffold(
                body: ValueListenableBuilder<int>(
                  valueListenable: tab,
                  builder: (context, index, _) => IndexedStack(
                    index: index,
                    children: [
                      RecordingDetailScreen(
                        key: const ValueKey('hidden-tab-detail'),
                        reference: reference,
                        embedded: true,
                      ),
                      const Center(child: Text('另一个 Tab')),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(
          find.byKey(
            const ValueKey('recording-detail-live-hero'),
            skipOffstage: false,
          ),
          findsOneWidget,
        );
        expect(
          find.byKey(
            const ValueKey('recording-detail-live-timer'),
            skipOffstage: false,
          ),
          findsOneWidget,
        );
        expect(
          tracker.active(const Duration(seconds: 1)),
          isNotEmpty,
          reason: '可见时 live hero 应运行 1 Hz 叶子计时',
        );

        // 切到另一个 Tab：详情子树仍挂在 IndexedStack 里（不 dispose），
        // 但它已经不可见。
        tab.value = 1;
        await tester.pump();
        await tester.pump();

        expect(
          find.byKey(
            const ValueKey('recording-detail-live-hero'),
            skipOffstage: false,
          ),
          findsOneWidget,
          reason: 'IndexedStack 保留离屏子树状态',
        );
        expect(
          tracker.active(const Duration(seconds: 1)),
          isEmpty,
          reason: '切走 Tab 后 live hero 的 1 Hz Timer 必须立即取消',
        );

        // 切回原 Tab 后计时恢复。
        tab.value = 0;
        await tester.pump();

        expect(
          tracker.active(const Duration(seconds: 1)),
          isNotEmpty,
          reason: '切回后 live hero 的 1 Hz 计时应恢复',
        );
      });
    },
  );
}
