// Keyboard dismissal of the in-window alert banner.
//
// Closing a banner with Space/Enter advances the FIFO queue immediately and
// restarts its five-second auto-dismiss timer. The same keyboard close stays
// usable when native window visibility is unknown (lifecycle decides), and
// the banner never overflows at 320x740@2x.

import 'package:anker_recorder/platform/main_window_visibility.dart';
import 'package:anker_recorder/platform/system_notification.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/home/notification_banner.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/notification_isolation.dart';
import '../support/settings_surface_isolation.dart';

class _FakeMainWindowVisibility implements MainWindowVisibility {
  final ValueNotifier<bool?> _value = ValueNotifier<bool?>(null);
  int attachCalls = 0;
  int detachCalls = 0;
  int readCalls = 0;

  @override
  ValueListenable<bool?> get visibility => _value;

  @override
  Future<bool?> read() async {
    readCalls++;
    return null;
  }

  @override
  void attach() {
    attachCalls++;
  }

  @override
  void detach() {
    detachCalls++;
  }

  void dispose() {
    _value.dispose();
  }
}

late RecordingNotificationSink _sink;
late DateTime _now;
late SystemNotifications _notifications;

Future<void> _pumpBanner(
  WidgetTester tester,
  _FakeMainWindowVisibility visibility, {
  Size size = const Size(800, 600),
  double scale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: Scaffold(body: NotificationBannerHost(visibility: visibility)),
    ),
  );
  await tester.pump();
  await tester.pump();
}

Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

Future<void> _deliver(
  WidgetTester tester,
  String title, {
  String? body,
}) async {
  await _notifications.notify(
    AppNotificationKind.recordingDisconnected,
    title: title,
    body: body ?? '$title 正文',
  );
  await tester.pump();
  await tester.pump();
}

Finder _banner() => find.byKey(const ValueKey('app-notification-banner'));

Finder _close() => find.byKey(const ValueKey('notification-banner-close'));

Finder _bannerText(String text) =>
    find.descendant(of: _banner(), matching: find.text(text));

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

Future<void> _tabToClose(WidgetTester tester, {int maxTabs = 20}) async {
  expect(_close(), findsOneWidget);
  for (var attempt = 0; attempt < maxTabs; attempt++) {
    if (_focusWithin(_close())) return;
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
  }
  expect(
    _focusWithin(_close()),
    isTrue,
    reason: 'Tab must reach the banner close button within $maxTabs presses',
  );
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

  testWidgets('Space 关闭横幅推进队列并重置 5 秒计时', (tester) async {
    final visibility = _FakeMainWindowVisibility();
    addTearDown(visibility.dispose);
    await _pumpBanner(tester, visibility);

    await _deliver(tester, '提醒 A', body: 'A 正文');
    await _deliver(tester, '提醒 B', body: 'B 正文');
    expect(_bannerText('提醒 A'), findsOneWidget);
    expect(_bannerText('提醒 B'), findsNothing);

    // Two seconds into A's five-second window, close it with Space.
    await tester.pump(const Duration(seconds: 2));
    expect(_bannerText('提醒 A'), findsOneWidget);
    await _tabToClose(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(_bannerText('提醒 B'), findsOneWidget);
    expect(_bannerText('提醒 A'), findsNothing);
    expect(
      _focusWithin(_close()),
      isTrue,
      reason: 'the close button stays focused for the next queued alert',
    );

    // t = 5.1 s: A's original deadline has passed, but B only started its
    // own five-second window when it appeared.
    await tester.pump(const Duration(milliseconds: 3100));
    await tester.pump();
    expect(
      _bannerText('提醒 B'),
      findsOneWidget,
      reason: 'closing A must restart the five-second timer for B',
    );
    await tester.pump(const Duration(milliseconds: 1899));
    await tester.pump();
    expect(_bannerText('提醒 B'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    await tester.pump();
    expect(_bannerText('提醒 B'), findsNothing);
    expect(_banner(), findsNothing);

    // Enter closes a fresh alert as well.
    await _deliver(tester, '提醒 C', body: 'C 正文');
    expect(_bannerText('提醒 C'), findsOneWidget);
    await _tabToClose(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(_banner(), findsNothing);
    expect(tester.takeException(), isNull);

    await _unmount(tester);
    expect(visibility.attachCalls, 1);
    expect(visibility.detachCalls, 1);
  });

  testWidgets('原生可见性未知时生命周期回退与键盘关闭', (tester) async {
    _restoreLifecycleOnTeardown(tester);
    final visibility = _FakeMainWindowVisibility();
    addTearDown(visibility.dispose);
    await _pumpBanner(tester, visibility);

    await _deliver(tester, '提醒 A', body: 'A 正文');
    await _deliver(tester, '提醒 B', body: 'B 正文');
    expect(_bannerText('提醒 A'), findsOneWidget);

    final binding = tester.binding;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(
      _bannerText('提醒 A'),
      findsOneWidget,
      reason: 'inactive keeps the window visible',
    );

    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    await _deliver(tester, '提醒 C', body: 'C 正文');

    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump();
    expect(_banner(), findsNothing);
    for (final title in const ['提醒 A', '提醒 B', '提醒 C']) {
      expect(
        find.text(title),
        findsNothing,
        reason: '$title must not replay after resume',
      );
    }

    await _deliver(tester, '提醒 D', body: 'D 正文');
    expect(_bannerText('提醒 D'), findsOneWidget);
    await _tabToClose(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(_banner(), findsNothing);
    expect(tester.takeException(), isNull);

    await _unmount(tester);
    expect(visibility.attachCalls, 1);
    expect(visibility.detachCalls, 1);
  });

  testWidgets('320x740@2x 横幅无溢出且键盘可关闭', (tester) async {
    final visibility = _FakeMainWindowVisibility();
    addTearDown(visibility.dispose);
    await _pumpBanner(
      tester,
      visibility,
      size: const Size(320, 740),
      scale: 2,
    );

    final title = List.filled(12, '超长提醒标题').join();
    final body = List.filled(30, '这是一段很长的提醒正文').join();
    await _deliver(tester, title, body: body);
    expect(_banner(), findsOneWidget);
    expect(tester.takeException(), isNull);
    expect(_close().hitTestable(), findsOneWidget);

    await _tabToClose(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(_banner(), findsNothing);
    expect(tester.takeException(), isNull);
    await _unmount(tester);
  });
}
