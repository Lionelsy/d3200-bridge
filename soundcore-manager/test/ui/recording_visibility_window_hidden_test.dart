// Regression: the shell's active-recording bar and the embedded detail live
// hero each own a leaf-local 1 Hz elapsed clock that must tick only while
// actually visible. Hiding the main window to the menu bar is reported by the
// native `soundcore/window` push `windowVisibilityChanged {visible: false}`
// (closing the window orders it out while the app process keeps running), so
// both clocks must stop while the window is hidden and resume when it is shown
// again, without jumping. The active bar sits in the shell dock outside the
// IndexedStack, so its gate combines `Visibility.of(context)` with the native
// window visibility signal; the embedded detail hero does the same.

import 'dart:async';

import 'package:anker_recorder/platform/main_window_visibility.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:flutter/services.dart';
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

class _LiveController extends RecorderController with DeviceTakeAuthority {
  _LiveController() : super(loadPersistedState: false);

  Duration? elapsed;
  final Map<String, RecordingViewData> views = {};
  RecordingReference? current;

  void showLiveTake(String sessionId) {
    final reference = RecordingReference(sessionId: sessionId);
    current = reference;
    recording = true;
    views[reference.key] = RecordingViewData(
      reference: reference,
      title: '实时录音',
      text: '实时文字',
      live: true,
      audioLocked: true,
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
  bool get deviceTakeMayBeOpen => false;

  @override
  bool get isLiveSession => recording;

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {}
}

const MethodChannel _windowChannel = MethodChannel(
  MethodChannelMainWindowVisibility.channelName,
);

Future<void> _pushWindowVisible(bool visible) async {
  final data = const StandardMethodCodec().encodeMethodCall(
    MethodCall(
      MethodChannelMainWindowVisibility.visibilityChangedEvent,
      <String, Object?>{'visible': visible},
    ),
  );
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
        MethodChannelMainWindowVisibility.channelName,
        data,
        (ByteData? _) {},
      );
}

Future<void> _pumpShell(
  WidgetTester tester,
  RecorderController controller, {
  required Size size,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: controller,
      child: MaterialApp(theme: AppTheme.light, home: const AppShell()),
    ),
  );
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installSettingsSurfaceIsolation();
    MainWindowVisibility.debugReset();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_windowChannel, (call) async {
          if (call.method == MethodChannelMainWindowVisibility.visibleMethod) {
            return <String, Object?>{'visible': true};
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_windowChannel, null);
    MainWindowVisibility.debugReset();
    clearSettingsSurfaceIsolation();
  });

  testWidgets(
    'active recording bar stops its 1 Hz clock while the window is hidden to the menu bar',
    (tester) async {
      final tracker = _PeriodicTracker();
      addTearDown(tracker.cancelAll);
      final controller = _LiveController()
        ..connected = true
        ..elapsed = const Duration(seconds: 5)
        ..showLiveTake('bar-window-hidden');
      addTearDown(controller.dispose);

      await tracker.run(() async {
        await _pumpShell(tester, controller, size: const Size(390, 844));

        final labelFinder = find.byKey(
          const ValueKey('active-recording-bar-label'),
        );
        expect(labelFinder, findsOneWidget);
        expect(
          tester.widget<Text>(labelFinder).data,
          '录音中 00:05 · 打开',
        );
        expect(
          tracker.active(const Duration(seconds: 1)),
          isNotEmpty,
          reason: 'the visible active bar must run its 1 Hz clock',
        );

        await _pushWindowVisible(false);
        await tester.pump();
        await tester.pump();

        expect(
          tracker.active(const Duration(seconds: 1)),
          isEmpty,
          reason:
              'hiding the window to the menu bar must cancel the active bar '
              '1 Hz timer (invisible must not tick)',
        );
        expect(
          tester.widget<Text>(labelFinder).data,
          '录音中 00:05 · 打开',
        );

        await _pushWindowVisible(true);
        await tester.pump();
        await tester.pump();

        expect(
          tracker.active(const Duration(seconds: 1)),
          isNotEmpty,
          reason: 'showing the window again must resume the 1 Hz clock',
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        expect(tracker.active(const Duration(seconds: 1)), isEmpty);
      });
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'embedded detail live hero stops its 1 Hz clock while the window is hidden to the menu bar',
    (tester) async {
      final tracker = _PeriodicTracker();
      addTearDown(tracker.cancelAll);
      final controller = _LiveController()
        ..connected = true
        ..elapsed = const Duration(seconds: 5)
        ..showLiveTake('hero-window-hidden');
      addTearDown(controller.dispose);

      await tracker.run(() async {
        await _pumpShell(tester, controller, size: const Size(1200, 800));

        expect(
          find.byKey(const ValueKey('recording-detail-live-hero')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('recording-detail-live-timer')),
          findsOneWidget,
        );
        expect(
          tracker.active(const Duration(seconds: 1)),
          isNotEmpty,
          reason: 'the visible embedded live hero must run its 1 Hz clock',
        );

        await _pushWindowVisible(false);
        await tester.pump();
        await tester.pump();

        expect(
          tracker.active(const Duration(seconds: 1)),
          isEmpty,
          reason:
              'hiding the window to the menu bar must cancel the embedded '
              'detail live hero 1 Hz timer (invisible must not tick)',
        );

        await _pushWindowVisible(true);
        await tester.pump();
        await tester.pump();

        expect(
          tracker.active(const Duration(seconds: 1)),
          isNotEmpty,
          reason: 'showing the window again must resume the 1 Hz clock',
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        expect(tracker.active(const Duration(seconds: 1)), isEmpty);
      });
      expect(tester.takeException(), isNull);
    },
  );
}
