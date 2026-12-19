// Adversarial timings for the in-window alert banner.
//
// The standard suite covers the happy path and one lifecycle sequence. This
// file pushes the cases an implementation tends to get wrong: a twenty-alert
// burst with a bounded FIFO queue, auto-dismiss handoff edges, closing or
// hiding one millisecond before the five-second deadline, lifecycle flapping
// through inactive, hidden, paused and detached, a 150 ms controller
// notification storm that must not reset the banner clock, unmounting while
// events and lifecycle callbacks keep arriving, refused or muted deliveries,
// and all five alert kinds at 2x text.

import 'package:anker_recorder/platform/system_notification.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/notification_isolation.dart';
import '../support/settings_surface_isolation.dart';

const _bannerKey = ValueKey('app-notification-banner');
const _closeKey = ValueKey('notification-banner-close');
const _timeKey = ValueKey('notification-banner-time');

class _AdversarialBannerController extends RecorderController {
  _AdversarialBannerController() : super(loadPersistedState: false);

  final Map<String, RecordingViewData> views = {};
  RecordingReference? current;
  int recordingViews = 0;
  int refreshCalls = 0;
  int infoRefreshCalls = 0;

  @override
  RecordingReference? get currentRecordingReference => current;

  @override
  RecordingViewData recordingView(RecordingReference reference) {
    recordingViews++;
    return views[reference.key] ?? super.recordingView(reference);
  }

  @override
  bool get deviceTakeMayBeOpen => false;

  @override
  Future<void> refreshFilesOnTabEnter() async {
    refreshCalls++;
  }

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {
    infoRefreshCalls++;
  }
}

late RecordingNotificationSink _sink;
late DateTime _now;
late SystemNotifications _notifications;

Future<void> _pumpShell(
  WidgetTester tester,
  RecorderController controller, {
  Size size = const Size(1180, 760),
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
  await tester.pumpAndSettle();
}

Future<void> _deliver(
  WidgetTester tester,
  AppNotificationKind kind, {
  String? title,
  String? body,
}) async {
  await _notifications.notify(kind, title: title, body: body);
  await tester.pump();
  await tester.pump();
}

Finder _banner() => find.byKey(_bannerKey);

Finder _bannerText(String text) =>
    find.descendant(of: _banner(), matching: find.text(text));

Finder _bannerHost() => find.byWidgetPredicate(
  (widget) => widget.runtimeType.toString() == 'NotificationBannerHost',
);

Future<void> _closeBanner(WidgetTester tester) async {
  expect(find.byKey(_closeKey), findsOneWidget);
  await tester.tap(find.byKey(_closeKey));
  await tester.pump();
}

void _restoreLifecycleOnTeardown(WidgetTester tester) {
  addTearDown(() {
    final binding = tester.binding;
    if (binding.lifecycleState != AppLifecycleState.resumed) {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }
  });
}

void _hideWindow(WidgetTester tester) {
  final binding = tester.binding;
  binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
}

void _showWindow(WidgetTester tester) {
  final binding = tester.binding;
  binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    installSettingsSurfaceIsolation();
    _sink = RecordingNotificationSink();
    _now = DateTime(2026, 1, 2, 9, 5);
    _notifications = SystemNotifications.test(
      sink: _sink,
      settings: () => const AppSettings(),
      now: () => _now,
    );
    SystemNotifications.debugOverrideInstance(_notifications);
  });
  tearDown(clearSettingsSurfaceIsolation);

  testWidgets(
    'a twenty-alert burst shows the first and queues only the newest eight',
    (tester) async {
      final c = _AdversarialBannerController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c);

      for (var i = 1; i <= 20; i++) {
        await _notifications.notify(
          AppNotificationKind.recordingDisconnected,
          title: '突发$i',
          body: '突发$i 正文',
        );
      }
      await tester.pump();
      await tester.pump();

      expect(_sink.sent, hasLength(20));
      expect(_bannerText('突发1'), findsOneWidget);
      for (var i = 2; i <= 12; i++) {
        expect(find.text('突发$i'), findsNothing);
      }

      await _closeBanner(tester);
      expect(
        _bannerText('突发13'),
        findsOneWidget,
        reason: 'the queue keeps the eight newest alerts after the current one',
      );
      expect(find.text('突发2'), findsNothing);

      for (var i = 14; i <= 20; i++) {
        await _closeBanner(tester);
        expect(_bannerText('突发$i'), findsOneWidget);
      }
      await _closeBanner(tester);
      expect(_banner(), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('auto-dismiss handoff gives every queued alert its own five seconds', (
    tester,
  ) async {
    final c = _AdversarialBannerController();
    addTearDown(c.dispose);
    await _pumpShell(tester, c);

    await _deliver(
      tester,
      AppNotificationKind.recordingDisconnected,
      title: '提醒 A',
      body: 'A 正文',
    );
    await _deliver(
      tester,
      AppNotificationKind.recordingDisconnected,
      title: '提醒 B',
      body: 'B 正文',
    );
    expect(_bannerText('提醒 A'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 4900));
    await _deliver(
      tester,
      AppNotificationKind.recordingDisconnected,
      title: '提醒 C',
      body: 'C 正文',
    );
    expect(_bannerText('提醒 A'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 99));
    expect(_bannerText('提醒 A'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(_bannerText('提醒 B'), findsOneWidget);
    expect(find.text('提醒 C'), findsNothing);

    await tester.pump(const Duration(milliseconds: 4999));
    await tester.pump();
    expect(_bannerText('提醒 B'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(_bannerText('提醒 C'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 4999));
    await tester.pump();
    expect(_bannerText('提醒 C'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(_banner(), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'closing one millisecond before the deadline cancels the old five-second timer',
    (tester) async {
      final c = _AdversarialBannerController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c);

      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '旧提醒',
        body: '旧正文',
      );
      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '新提醒',
        body: '新正文',
      );
      await tester.pump(const Duration(milliseconds: 4999));
      expect(_bannerText('旧提醒'), findsOneWidget);

      await _closeBanner(tester);
      expect(_bannerText('新提醒'), findsOneWidget);

      // The old alert's deadline passes one millisecond after the handoff.
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(
        _bannerText('新提醒'),
        findsOneWidget,
        reason: 'the old timer must not dismiss or advance the new alert',
      );
      await tester.pump(const Duration(milliseconds: 4998));
      await tester.pump();
      expect(_bannerText('新提醒'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_banner(), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'hiding and returning right before the deadline does not let the old timer clear a fresh alert',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      final c = _AdversarialBannerController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c);

      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '旧提醒',
        body: '旧正文',
      );
      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '旧队列',
        body: '旧队列正文',
      );
      await tester.pump(const Duration(milliseconds: 4999));
      expect(_bannerText('旧提醒'), findsOneWidget);

      // Hide and resume in the same turn, before the deadline fires.
      _hideWindow(tester);
      _showWindow(tester);
      await tester.pump();
      expect(_banner(), findsNothing);

      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '新提醒',
        body: '新正文',
      );
      expect(_bannerText('新提醒'), findsOneWidget);

      // Two milliseconds later the hidden alert's deadline has passed.
      await tester.pump(const Duration(milliseconds: 2));
      await tester.pump();
      expect(
        _bannerText('新提醒'),
        findsOneWidget,
        reason: 'the cancelled timer must not clear the fresh alert',
      );
      await tester.pump(const Duration(milliseconds: 4997));
      await tester.pump();
      expect(_bannerText('新提醒'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_banner(), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'every lifecycle transition refreshes visibility instead of latching hidden',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      final c = _AdversarialBannerController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c);

      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '提醒 A',
        body: 'A 正文',
      );
      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '提醒 B',
        body: 'B 正文',
      );
      expect(_bannerText('提醒 A'), findsOneWidget);

      // inactive is still visible: A stays on screen and C queues.
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.inactive,
      );
      await tester.pump();
      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '提醒 C',
        body: 'C 正文',
      );
      expect(_bannerText('提醒 A'), findsOneWidget);
      expect(find.text('提醒 C'), findsNothing);

      // hidden clears the current alert and queue, and drops new arrivals.
      // Frames are paused while hidden, so absence is asserted once inactive
      // makes frames run again.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '隐藏 D',
        body: 'D 正文',
      );
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.inactive,
      );
      await tester.pump();
      expect(
        _banner(),
        findsNothing,
        reason: 'hidden must clear the old alerts and drop hidden arrivals',
      );
      expect(find.text('隐藏 D'), findsNothing);

      // inactive is visible again, so E may appear.
      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '提醒 E',
        body: 'E 正文',
      );
      expect(_bannerText('提醒 E'), findsOneWidget);

      // paused clears and drops; resumed accepts a fresh alert. The platform
      // lifecycle state machine enters paused through hidden and leaves it
      // through hidden.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '暂停 F',
        body: 'F 正文',
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      _showWindow(tester);
      await tester.pump();
      expect(_banner(), findsNothing);
      expect(find.text('暂停 F'), findsNothing);
      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '提醒 G',
        body: 'G 正文',
      );
      expect(_bannerText('提醒 G'), findsOneWidget);

      // detached is invisible too, and returning restores visibility. The
      // platform lifecycle state machine reaches detached from paused and
      // returns directly to resumed.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '分离 H',
        body: 'H 正文',
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(_banner(), findsNothing);
      expect(find.text('分离 H'), findsNothing);
      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '提醒 I',
        body: 'I 正文',
      );
      expect(_bannerText('提醒 I'), findsOneWidget);
      for (final old in const [
        '提醒 A',
        '提醒 B',
        '提醒 C',
        '隐藏 D',
        '提醒 E',
        '暂停 F',
        '提醒 G',
        '分离 H',
      ]) {
        expect(find.text(old), findsNothing, reason: '$old must not replay');
      }

      await _closeBanner(tester);
      expect(_banner(), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a 150 ms controller notification storm never resets the banner timer or rebuilds shell state',
    (tester) async {
      final c = _AdversarialBannerController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(720, 560));

      final shellState = tester.state(find.byType(AppShell));
      expect(_bannerHost(), findsOneWidget);
      final hostState = tester.state(_bannerHost());
      final header = find.byKey(const ValueKey('workbench-header'));
      expect(tester.getSize(header).height, 68);
      c.refreshCalls = 0;
      c.infoRefreshCalls = 0;

      var notifies = 0;
      void listener() => notifies++;
      c.addListener(listener);
      addTearDown(() => c.removeListener(listener));

      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '提醒 A',
        body: 'A 正文',
      );
      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '提醒 B',
        body: 'B 正文',
      );
      expect(_bannerText('提醒 A'), findsOneWidget);

      // 32 notifications reach t = 4.8 s; A must still be showing and its
      // deadline must stay anchored to delivery time.
      for (var i = 0; i < 32; i++) {
        c.notifyListeners();
        await tester.pump(const Duration(milliseconds: 150));
        expect(_bannerText('提醒 A'), findsOneWidget);
        expect(tester.getSize(header).height, 68);
        expect(tester.state(find.byType(AppShell)), same(shellState));
      }
      c.notifyListeners();
      await tester.pump(const Duration(milliseconds: 199));
      expect(_bannerText('提醒 A'), findsOneWidget);
      c.notifyListeners();
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_bannerText('提醒 B'), findsOneWidget);
      expect(tester.state(_bannerHost()), same(hostState));
      expect(tester.state(find.byType(AppShell)), same(shellState));

      // 30 notifications reach 4.5 s into B's own five seconds.
      for (var i = 0; i < 30; i++) {
        c.notifyListeners();
        await tester.pump(const Duration(milliseconds: 150));
        expect(_bannerText('提醒 B'), findsOneWidget);
      }
      c.notifyListeners();
      await tester.pump(const Duration(milliseconds: 499));
      await tester.pump();
      expect(_bannerText('提醒 B'), findsOneWidget);
      c.notifyListeners();
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_banner(), findsNothing);

      expect(notifies, 66);
      expect(c.refreshCalls, 0);
      expect(c.infoRefreshCalls, 0);
      expect(tester.state(find.byType(AppShell)), same(shellState));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'unmounting cancels the banner timer and stops listening to events and lifecycle',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      final c = _AdversarialBannerController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c);

      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '提醒 A',
        body: 'A 正文',
      );
      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '提醒 B',
        body: 'B 正文',
      );
      expect(_bannerText('提醒 A'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '卸载后',
        body: '卸载正文',
      );
      expect(tester.takeException(), isNull);

      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.inactive,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.inactive,
      );
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 6));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'refused deliveries and muted switches keep the banner absent until delivery works',
    (tester) async {
      final sink = RecordingNotificationSink(deliver: false);
      var settings = const AppSettings();
      final notifications = SystemNotifications.test(
        sink: sink,
        settings: () => settings,
        now: () => _now,
      );
      SystemNotifications.debugOverrideInstance(notifications);
      final c = _AdversarialBannerController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c);

      await notifications.notify(AppNotificationKind.recordingDisconnected);
      await tester.pump();
      await tester.pump();
      expect(sink.attempted, hasLength(1));
      expect(sink.sent, isEmpty);
      expect(_banner(), findsNothing);

      sink.deliver = true;
      settings = const AppSettings(systemNotificationsEnabled: false);
      await notifications.notify(AppNotificationKind.lowBattery);
      await tester.pump();
      await tester.pump();
      expect(sink.attempted, hasLength(1));
      expect(sink.sent, isEmpty);
      expect(_banner(), findsNothing);

      settings = const AppSettings();
      await notifications.notify(AppNotificationKind.lowBattery);
      await tester.pump();
      await tester.pump();
      expect(sink.attempted, hasLength(2));
      expect(sink.sent, hasLength(1));
      expect(_bannerText('录音豆电量低'), findsOneWidget);

      await _closeBanner(tester);
      expect(_banner(), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'all five alert kinds render, stay closable and dismiss cleanly at 2x',
    (tester) async {
      final c = _AdversarialBannerController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(320, 740), scale: 2);

      final cases = <({
        AppNotificationKind kind,
        String title,
        String body,
        String? reason,
        bool background,
        Duration? elapsed,
      })>[
        (
          kind: AppNotificationKind.recordingDisconnected,
          title: '录音已断开',
          body: '设备连接中断，本次录音已结束。',
          reason: null,
          background: false,
          elapsed: null,
        ),
        (
          kind: AppNotificationKind.lowBattery,
          title: '录音豆电量低',
          body: '请尽快充电，避免录音中断。',
          reason: null,
          background: false,
          elapsed: null,
        ),
        (
          kind: AppNotificationKind.bridgeUnhealthy,
          title: '桥接未就绪',
          body: '虚拟麦克风暂时无法送出声音，请打开设置查看原因。',
          reason: 'engine start failed',
          background: false,
          elapsed: null,
        ),
        (
          kind: AppNotificationKind.transcriptionDone,
          title: '转写完成',
          body: '后台转写已生成结果，可在本地库查看。',
          reason: null,
          background: true,
          elapsed: const Duration(seconds: 31),
        ),
        (
          kind: AppNotificationKind.inputGuardPaused,
          title: '自动守护已暂停',
          body: '系统默认输入被其他设备占用',
          reason: null,
          background: false,
          elapsed: null,
        ),
      ];

      for (final entry in cases) {
        await _notifications.notify(
          entry.kind,
          title: entry.title,
          body: entry.body,
          reason: entry.reason,
          background: entry.background,
          elapsed: entry.elapsed,
        );
        await tester.pump();
        await tester.pump();
        expect(_banner(), findsOneWidget);
        expect(_bannerText(entry.title), findsOneWidget);
        expect(_bannerText(entry.body), findsOneWidget);
        expect(tester.widget<Text>(find.byKey(_timeKey)).data, '09:05');
        expect(
          tester.getSize(find.byKey(const ValueKey('workbench-header'))).height,
          68,
        );
        expect(find.byKey(_closeKey).hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        await _closeBanner(tester);
        expect(_banner(), findsNothing);
      }

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );
}
