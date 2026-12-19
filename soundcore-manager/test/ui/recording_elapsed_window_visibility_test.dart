// Reproduction for the documented "hidden cancels the 1 Hz elapsed clock"
// behavior.
//
// Public docs state that the shell's active-recording bar clock runs only
// while the take is live with a known elapsed time and is visible, and stops
// on pause / end / unknown elapsed / hidden / dispose; the same cancellation
// on hidden is documented for the detail live hero 1 Hz clock.
//
// Expected behavior: when the main window is hidden to the menu bar, the
// native `soundcore/window` push `windowVisibilityChanged {visible: false}`
// fires while the widget tree stays mounted; both 1 Hz leaf timers must stop
// while the window is hidden and resume once it is visible again.
//
// Current behavior: both clocks are gated only by `Visibility.of(context)`.
// The active bar lives in the shell dock outside the IndexedStack and has no
// Visibility ancestor, so Visibility.of is always true; the embedded detail
// hero's gate only tracks the IndexedStack tab index. Neither clock listens to
// the native window visibility signal, so both keep ticking while hidden.

import 'dart:async';

import 'package:anker_recorder/platform/main_window_visibility.dart';
import 'package:anker_recorder/platform/system_notification.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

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

class _NoopNotificationSink implements SystemNotificationSink {
  @override
  Future<bool> send(AppNotification notification) async => false;

  @override
  Future<void> setSoundEnabled(bool enabled) async {}
}

class _LiveController extends RecorderController {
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
const MethodChannel _wifiChannel = MethodChannel('soundcore/wifi');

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
    SystemNotifications.debugOverrideInstance(
      SystemNotifications.test(
        sink: _NoopNotificationSink(),
        settings: () => const AppSettings(),
      ),
    );
    MainWindowVisibility.debugReset();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_wifiChannel, (call) async {
      if (call.method == 'capability') {
        return <String, Object?>{
          'supported': false,
          'poweredOn': false,
          'ssidState': 'unknown',
        };
      }
      return null;
    });
    messenger.setMockMethodCallHandler(_windowChannel, (call) async {
      if (call.method == MethodChannelMainWindowVisibility.visibleMethod) {
        return <String, Object?>{'visible': true};
      }
      return null;
    });
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_windowChannel, null);
    messenger.setMockMethodCallHandler(_wifiChannel, null);
    MainWindowVisibility.debugReset();
    SystemNotifications.debugOverrideInstance(null);
  });

  testWidgets(
    'active recording bar stops its 1 Hz clock while the window is hidden',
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
          find.byKey(const ValueKey('active-recording-bar-label')),
          findsOneWidget,
          reason: 'hiding the window keeps the shell subtree mounted',
        );
        expect(
          tracker.active(const Duration(seconds: 1)),
          isEmpty,
          reason:
              'hiding the main window must cancel the active recording bar '
              '1 Hz timer (an invisible clock must not tick)',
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
    'embedded detail live hero stops its 1 Hz clock while the window is hidden',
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
          find.byKey(const ValueKey('recording-detail-live-hero'),
              skipOffstage: false),
          findsOneWidget,
          reason: 'hiding the window keeps the embedded detail subtree mounted',
        );
        expect(
          tracker.active(const Duration(seconds: 1)),
          isEmpty,
          reason:
              'hiding the main window must cancel the embedded detail live '
              'hero 1 Hz timer (an invisible clock must not tick)',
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
