// Adversarial timings and interleavings for the alert banner paired with the
// native main-window visibility signal.
//
// The integration contract suite covers the first-order defect paths. This
// file pushes the cases an implementation tends to break: hidden and visible
// transitions interleaved with lifecycle changes, several synchronous pushes
// in one turn, stale timers crossing a restore boundary, silent-start initial
// queries completing at the timer deadline, quick unmounts and late callbacks,
// malformed or failing channels, stale query replies racing native pushes,
// and two banners sharing one visibility service.

import 'dart:async';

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

const MethodChannel _windowChannel = MethodChannel(
  MethodChannelMainWindowVisibility.channelName,
);

/// A `ValueListenable<bool?>` that records listener bookkeeping so a test can
/// prove dispose actually unsubscribes instead of merely surviving a push.
class _TrackingVisibilitySignal implements ValueListenable<bool?> {
  _TrackingVisibilitySignal([this._value]);

  bool? _value;
  final List<VoidCallback> _listeners = <VoidCallback>[];
  int addCalls = 0;
  int removeCalls = 0;

  @override
  bool? get value => _value;

  int get activeListeners => _listeners.length;

  @override
  void addListener(VoidCallback listener) {
    addCalls++;
    _listeners.add(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    removeCalls++;
    _listeners.remove(listener);
  }

  void set(bool? next) {
    if (_value == next) return;
    _value = next;
    for (final listener in List<VoidCallback>.of(_listeners)) {
      listener();
    }
  }
}

class _FakeMainWindowVisibility implements MainWindowVisibility {
  _FakeMainWindowVisibility({bool? initial, this.onRead})
    : signal = _TrackingVisibilitySignal(initial);

  final _TrackingVisibilitySignal signal;
  final Future<bool?> Function()? onRead;
  int attachCalls = 0;
  int detachCalls = 0;
  int readCalls = 0;

  @override
  ValueListenable<bool?> get visibility => signal;

  @override
  Future<bool?> read() {
    readCalls++;
    final callback = onRead;
    if (callback != null) return callback();
    return Future<bool?>.value(signal.value);
  }

  @override
  void attach() {
    attachCalls++;
  }

  @override
  void detach() {
    detachCalls++;
  }

  void push(bool? value) => signal.set(value);
}

class _MockWindowChannel {
  _MockWindowChannel({this.reply});

  Future<Object?> Function(MethodCall call)? reply;
  final List<MethodCall> calls = <MethodCall>[];

  Future<Object?> handle(MethodCall call) async {
    calls.add(call);
    final current = reply;
    if (current != null) return current(call);
    if (call.method == MethodChannelMainWindowVisibility.visibleMethod) {
      return <String, Object?>{'visible': true};
    }
    return null;
  }

  List<String> get methods =>
      calls.map((MethodCall call) => call.method).toList(growable: false);

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_windowChannel, handle);
  }

  void remove() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_windowChannel, null);
  }
}

class _QueryScenario {
  const _QueryScenario(this.label, this.reply);

  final String label;
  final Future<Object?> Function(MethodCall call) reply;
}

late SystemNotifications _notifications;

List<String> _captureDebugPrint() {
  final logs = <String>[];
  final original = debugPrint;
  debugPrint = (String? message, {int? wrapWidth}) {
    if (message != null) logs.add(message);
  };
  addTearDown(() => debugPrint = original);
  return logs;
}

Widget _hostFor(MainWindowVisibility? visibility) {
  if (visibility == null) return const NotificationBannerHost();
  return NotificationBannerHost(visibility: visibility);
}

Future<void> _mountBanner(
  WidgetTester tester,
  MainWindowVisibility? visibility, {
  bool settle = true,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light,
      home: Scaffold(body: Stack(children: <Widget>[_hostFor(visibility)])),
    ),
  );
  if (settle) {
    await tester.pump();
    await tester.pump();
  }
}

Future<void> _mountPair(
  WidgetTester tester, {
  required bool showLeft,
  required bool showRight,
  MainWindowVisibility? visibility,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light,
      home: Scaffold(
        body: Column(
          children: <Widget>[
            if (showLeft)
              Expanded(
                key: const ValueKey('left-banner-host'),
                child: _hostFor(visibility),
              ),
            if (showRight)
              Expanded(
                key: const ValueKey('right-banner-host'),
                child: _hostFor(visibility),
              ),
          ],
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
}

Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

Future<void> _deliver(WidgetTester tester, String title, {String? body}) async {
  await _notifications.notify(
    AppNotificationKind.recordingDisconnected,
    title: title,
    body: body ?? '$title 正文',
  );
  await tester.pump();
  await tester.pump();
}

Future<void> _pushVisibility(
  WidgetTester tester,
  _FakeMainWindowVisibility visibility,
  bool? value,
) async {
  visibility.push(value);
  await tester.pump();
  await tester.pump();
}

Future<void> _deliverWindowMessage(String method, [Object? arguments]) async {
  final data = const StandardMethodCodec().encodeMethodCall(
    MethodCall(method, arguments),
  );
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
        MethodChannelMainWindowVisibility.channelName,
        data,
        (ByteData? _) {},
      );
}

Finder _banner() => find.byKey(const ValueKey('app-notification-banner'));

Finder _bannerText(String text) =>
    find.descendant(of: _banner(), matching: find.text(text));

Future<void> _closeBanner(WidgetTester tester) async {
  expect(
    find.byKey(const ValueKey('notification-banner-close')),
    findsOneWidget,
  );
  await tester.tap(find.byKey(const ValueKey('notification-banner-close')));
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

void _setResumed(WidgetTester tester) {
  final binding = tester.binding;
  if (binding.lifecycleState != AppLifecycleState.resumed) {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installSettingsSurfaceIsolation();
    MainWindowVisibility.debugReset();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_windowChannel, null);
    final sink = RecordingNotificationSink();
    _notifications = SystemNotifications.test(
      sink: sink,
      settings: () => const AppSettings(),
      now: () => DateTime(2026, 1, 2, 9, 5),
    );
    SystemNotifications.debugOverrideInstance(_notifications);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_windowChannel, null);
    MainWindowVisibility.debugReset();
    clearSettingsSurfaceIsolation();
  });

  testWidgets(
    'native false hides across every lifecycle state and drops hidden arrivals',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final visibility = _FakeMainWindowVisibility(initial: false);
      await _mountBanner(tester, visibility);
      expect(visibility.readCalls, 1);
      expect(visibility.attachCalls, 1);

      await _deliver(tester, '静默一');
      expect(_banner(), findsNothing);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await _deliver(tester, '非活跃二');
      expect(_banner(), findsNothing);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await _deliver(tester, '隐藏三');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await _deliver(tester, '暂停四');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
      await _deliver(tester, '分离五');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(_banner(), findsNothing);
      await _deliver(tester, '恢复六');
      expect(_banner(), findsNothing);

      await _pushVisibility(tester, visibility, true);
      expect(_banner(), findsNothing);
      const dropped = <String>['静默一', '非活跃二', '隐藏三', '暂停四', '分离五', '恢复六'];
      for (final title in dropped) {
        expect(
          find.text(title),
          findsNothing,
          reason: '$title must not replay',
        );
      }

      await _deliver(tester, '可见七');
      expect(_bannerText('可见七'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 4999));
      expect(_bannerText('可见七'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_banner(), findsNothing);
      await tester.pump(const Duration(seconds: 6));
      for (final title in dropped) {
        expect(
          find.text(title),
          findsNothing,
          reason: '$title must not replay',
        );
      }

      await _unmount(tester);
      expect(visibility.detachCalls, 1);
      expect(visibility.signal.activeListeners, 0);
      expect(visibility.signal.removeCalls, visibility.signal.addCalls);
      expect(visibility.signal.addCalls, greaterThanOrEqualTo(1));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'native true stays hidden under lifecycle hidden and returns clean',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final visibility = _FakeMainWindowVisibility();
      await _mountBanner(tester, visibility);

      await _deliver(tester, '原提醒');
      await _deliver(tester, '原队列');
      expect(_bannerText('原提醒'), findsOneWidget);

      _hideWindow(tester);
      await _pushVisibility(tester, visibility, true);
      await _deliver(tester, '隐藏期间');
      _showWindow(tester);
      await tester.pump();
      expect(_banner(), findsNothing);
      for (final old in const ['原提醒', '原队列', '隐藏期间']) {
        expect(find.text(old), findsNothing, reason: '$old must not replay');
      }

      await _pushVisibility(tester, visibility, false);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      await _deliver(tester, '非活跃隐藏');
      expect(_banner(), findsNothing);

      await _pushVisibility(tester, visibility, true);
      expect(_banner(), findsNothing);
      await _deliver(tester, '新提醒');
      expect(_bannerText('新提醒'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 4999));
      expect(_bannerText('新提醒'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_banner(), findsNothing);
      expect(find.text('非活跃隐藏'), findsNothing);

      await _unmount(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'native and lifecycle signals interleave with invisible winning',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final visibility = _FakeMainWindowVisibility();
      await _mountBanner(tester, visibility);

      await _deliver(tester, '可见 A');
      await _deliver(tester, '队列 B');
      expect(_bannerText('可见 A'), findsOneWidget);

      _hideWindow(tester);
      await _pushVisibility(tester, visibility, true);
      await _deliver(tester, '隐藏真');

      await _pushVisibility(tester, visibility, false);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      await _deliver(tester, '非活跃假');

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await _deliver(tester, '恢复假');

      await _pushVisibility(tester, visibility, true);
      expect(_banner(), findsNothing);
      for (final old in const ['可见 A', '队列 B', '隐藏真', '非活跃假', '恢复假']) {
        expect(find.text(old), findsNothing, reason: '$old must not replay');
      }

      await _deliver(tester, '可见 D');
      expect(_bannerText('可见 D'), findsOneWidget);
      visibility.push(null);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1000));
      expect(
        _bannerText('可见 D'),
        findsOneWidget,
        reason: 'unknown native visibility must keep the lifecycle verdict',
      );

      _hideWindow(tester);
      _showWindow(tester);
      await tester.pump();
      expect(_banner(), findsNothing);
      expect(find.text('可见 D'), findsNothing);

      await _deliver(tester, '恢复 E');
      expect(_bannerText('恢复 E'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 3999));
      await tester.pump();
      expect(_bannerText('恢复 E'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(
        _bannerText('恢复 E'),
        findsOneWidget,
        reason: 'the hidden alert timer must not dismiss a restored alert',
      );
      await tester.pump(const Duration(milliseconds: 999));
      await tester.pump();
      expect(_bannerText('恢复 E'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_banner(), findsNothing);

      await _unmount(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'rapid synchronous native flips cancel old timers and only fresh alerts survive',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final visibility = _FakeMainWindowVisibility();
      await _mountBanner(tester, visibility);

      await _deliver(tester, '旧 A');
      await _deliver(tester, '旧 B');
      expect(_bannerText('旧 A'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 3000));

      visibility.push(false);
      visibility.push(true);
      visibility.push(false);
      visibility.push(true);
      await tester.pump();
      await tester.pump();
      expect(_banner(), findsNothing);
      for (final old in const ['旧 A', '旧 B']) {
        expect(find.text(old), findsNothing, reason: '$old must be dropped');
      }

      await _deliver(tester, '新 C');
      expect(_bannerText('新 C'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 2000));
      await tester.pump();
      expect(
        _bannerText('新 C'),
        findsOneWidget,
        reason: 'the old alert deadline must not dismiss the fresh alert',
      );
      expect(find.text('旧 B'), findsNothing);
      await tester.pump(const Duration(milliseconds: 2999));
      await tester.pump();
      expect(_bannerText('新 C'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_banner(), findsNothing);
      await tester.pump(const Duration(seconds: 6));
      expect(find.text('旧 A'), findsNothing);
      expect(find.text('旧 B'), findsNothing);

      await _unmount(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'hidden bursts do not consume visible queue slots after restore',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final visibility = _FakeMainWindowVisibility();
      await _mountBanner(tester, visibility);

      await _pushVisibility(tester, visibility, false);
      for (var i = 1; i <= 12; i++) {
        await _deliver(tester, '隐藏 $i');
      }
      expect(_banner(), findsNothing);
      await _pushVisibility(tester, visibility, true);
      expect(_banner(), findsNothing);
      for (var i = 1; i <= 12; i++) {
        expect(find.text('隐藏 $i'), findsNothing);
      }

      for (var i = 1; i <= 9; i++) {
        await _deliver(tester, '可见 $i');
      }
      expect(_bannerText('可见 1'), findsOneWidget);
      for (var i = 2; i <= 9; i++) {
        await _closeBanner(tester);
        expect(
          _bannerText('可见 $i'),
          findsOneWidget,
          reason: 'hidden alerts must not occupy queue positions',
        );
      }
      await _closeBanner(tester);
      expect(_banner(), findsNothing);
      await tester.pump(const Duration(seconds: 6));
      for (var i = 1; i <= 12; i++) {
        expect(find.text('隐藏 $i'), findsNothing);
      }

      await _unmount(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'hiding just before a queued handoff cancels it and never advances the queue',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final visibility = _FakeMainWindowVisibility();
      await _mountBanner(tester, visibility);

      await _deliver(tester, '队 A');
      await _deliver(tester, '队 B');
      await _deliver(tester, '队 C');
      await tester.pump(const Duration(milliseconds: 4999));
      expect(_bannerText('队 A'), findsOneWidget);

      await _pushVisibility(tester, visibility, false);
      expect(_banner(), findsNothing);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(
        _banner(),
        findsNothing,
        reason: 'the cancelled handoff must not surface the queued alert',
      );
      await _pushVisibility(tester, visibility, true);
      expect(_banner(), findsNothing);
      await tester.pump(const Duration(seconds: 6));
      for (final old in const ['队 A', '队 B', '队 C']) {
        expect(find.text(old), findsNothing, reason: '$old must not replay');
      }

      await _deliver(tester, '新 D');
      expect(_bannerText('新 D'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 4999));
      await tester.pump();
      expect(_bannerText('新 D'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_banner(), findsNothing);

      await _unmount(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'an initial false answer at the deadline clears current and queued alerts',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final gate = Completer<bool?>();
      final visibility = _FakeMainWindowVisibility(onRead: () => gate.future);
      await _mountBanner(tester, visibility);
      expect(visibility.readCalls, 1);

      await _deliver(tester, '查前 A');
      await _deliver(tester, '查前 B');
      await _deliver(tester, '查前 C');
      await tester.pump(const Duration(milliseconds: 4999));
      expect(_bannerText('查前 A'), findsOneWidget);

      gate.complete(false);
      await tester.pump();
      await tester.pump();
      expect(_banner(), findsNothing);
      expect(find.text('查前 B'), findsNothing);
      expect(find.text('查前 C'), findsNothing);

      await _pushVisibility(tester, visibility, true);
      expect(_banner(), findsNothing);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_banner(), findsNothing);

      await _deliver(tester, '恢复 C');
      expect(_bannerText('恢复 C'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(
        _bannerText('恢复 C'),
        findsOneWidget,
        reason: 'the pre-query deadline must not dismiss the fresh alert',
      );
      await tester.pump(const Duration(milliseconds: 4998));
      await tester.pump();
      expect(_bannerText('恢复 C'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_banner(), findsNothing);
      await tester.pump(const Duration(seconds: 6));
      for (final old in const ['查前 A', '查前 B', '查前 C']) {
        expect(find.text(old), findsNothing, reason: '$old must not replay');
      }
      expect(visibility.readCalls, 1);

      await _unmount(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'an initial true answer keeps a queued burst on its original schedule',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final gate = Completer<bool?>();
      final visibility = _FakeMainWindowVisibility(onRead: () => gate.future);
      await _mountBanner(tester, visibility);

      await _deliver(tester, '队列一');
      await _deliver(tester, '队列二');
      expect(_bannerText('队列一'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1000));

      gate.complete(true);
      await tester.pump();
      await tester.pump();
      expect(_bannerText('队列一'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 3999));
      await tester.pump();
      expect(_bannerText('队列一'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_bannerText('队列二'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 4999));
      await tester.pump();
      expect(_bannerText('队列二'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_banner(), findsNothing);
      expect(visibility.readCalls, 1);

      await _unmount(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'unmounting an active alert removes the visibility listener and ignores late callbacks',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final gate = Completer<bool?>();
      final visibility = _FakeMainWindowVisibility(onRead: () => gate.future);
      await _mountBanner(tester, visibility);
      expect(visibility.signal.addCalls, greaterThanOrEqualTo(1));
      expect(visibility.signal.activeListeners, greaterThanOrEqualTo(1));

      await _deliver(tester, '卸载 A');
      await _deliver(tester, '卸载 B');
      expect(_bannerText('卸载 A'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1000));

      await _unmount(tester);
      expect(visibility.detachCalls, 1);
      expect(visibility.signal.activeListeners, 0);
      expect(visibility.signal.removeCalls, visibility.signal.addCalls);

      gate.complete(false);
      await tester.pump();
      visibility.push(false);
      visibility.push(true);
      await tester.pump();
      await _notifications.notify(
        AppNotificationKind.lowBattery,
        title: '卸载后',
        body: '卸载后正文',
      );
      await tester.pump();
      expect(_banner(), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('unmounting immediately after mount cancels the pending read', (
    tester,
  ) async {
    _restoreLifecycleOnTeardown(tester);
    _setResumed(tester);
    final gate = Completer<bool?>();
    final visibility = _FakeMainWindowVisibility(onRead: () => gate.future);
    await _mountBanner(tester, visibility, settle: false);
    expect(visibility.readCalls, 1);
    expect(visibility.attachCalls, 1);
    expect(visibility.signal.addCalls, greaterThanOrEqualTo(1));

    await _unmount(tester);
    expect(visibility.detachCalls, 1);
    expect(visibility.signal.activeListeners, 0);
    expect(visibility.signal.removeCalls, visibility.signal.addCalls);

    gate.complete(true);
    await tester.pump();
    visibility.push(false);
    visibility.push(true);
    await tester.pump();
    expect(_banner(), findsNothing);
    expect(visibility.readCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'alerts delivered around a hide are dropped and do not keep a timer',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final visibility = _FakeMainWindowVisibility();
      await _mountBanner(tester, visibility);

      visibility.push(false);
      await tester.pump();
      await _deliver(tester, '同轮隐藏一');
      expect(_banner(), findsNothing);
      visibility.push(true);
      await tester.pump();
      expect(find.text('同轮隐藏一'), findsNothing);

      await _notifications.notify(
        AppNotificationKind.recordingDisconnected,
        title: '同轮隐藏二',
        body: '同轮隐藏二 正文',
      );
      visibility.push(false);
      await tester.pump();
      await tester.pump();
      expect(_banner(), findsNothing);

      visibility.push(true);
      await tester.pump(const Duration(milliseconds: 2));
      expect(find.text('同轮隐藏二'), findsNothing);
      await _deliver(tester, '恢复后提醒');
      expect(_bannerText('恢复后提醒'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 4997));
      await tester.pump();
      expect(_bannerText('恢复后提醒'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(
        _bannerText('恢复后提醒'),
        findsOneWidget,
        reason: 'the hidden alert timer must not dismiss the restored alert',
      );
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_bannerText('恢复后提醒'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_banner(), findsNothing);

      await _unmount(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'malformed or failing initial queries fall back to lifecycle without leaking state',
    (tester) async {
      _captureDebugPrint();
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final mock = _MockWindowChannel()..install();
      addTearDown(mock.remove);

      final scenarios = <_QueryScenario>[
        _QueryScenario('空回复', (MethodCall call) async => null),
        _QueryScenario('字符串回复', (MethodCall call) async => 'true'),
        _QueryScenario(
          '字段类型错误',
          (MethodCall call) async => <String, Object?>{'visible': 'true'},
        ),
        _QueryScenario(
          '缺少字段',
          (MethodCall call) async => <String, Object?>{'other': true},
        ),
        _QueryScenario(
          '平台失败',
          (MethodCall call) async =>
              throw PlatformException(code: 'unavailable'),
        ),
        _QueryScenario(
          '通道缺失',
          (MethodCall call) async => throw MissingPluginException(),
        ),
        _QueryScenario(
          '意外失败',
          (MethodCall call) async => throw StateError('transport failure'),
        ),
      ];

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      for (final scenario in scenarios) {
        mock.reply = scenario.reply;
        final callsBefore = mock.calls.length;
        await _mountBanner(tester, null);
        expect(
          mock.calls.length,
          callsBefore + 1,
          reason: '${scenario.label}: one query per mount',
        );
        expect(
          mock.methods.last,
          MethodChannelMainWindowVisibility.visibleMethod,
        );

        final title = '回退 ${scenario.label}';
        await _deliver(tester, title);
        expect(
          _bannerText(title),
          findsOneWidget,
          reason: '${scenario.label} must fall back to inactive visibility',
        );
        await tester.pump(const Duration(milliseconds: 2500));
        expect(_bannerText(title), findsOneWidget);

        await _unmount(tester);
        MainWindowVisibility.debugReset();
        await tester.pump();
        expect(_banner(), findsNothing);
        expect(find.text(title), findsNothing);
        expect(tester.takeException(), isNull);
      }
      expect(MainWindowVisibility.instance.visibility.value, isNull);
    },
  );

  testWidgets(
    'the default host survives a missing channel and malformed pushes',
    (tester) async {
      _captureDebugPrint();
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);

      await _mountBanner(tester, null);
      await _deliver(tester, '无通道一');
      expect(_bannerText('无通道一'), findsOneWidget);

      final malformed = <Object?>[
        null,
        42,
        'false',
        <String, Object?>{},
        <String, Object?>{'visible': null},
        <String, Object?>{'visible': 0},
        <String, Object?>{'visible': 'false'},
      ];
      for (final payload in malformed) {
        await _deliverWindowMessage(
          MethodChannelMainWindowVisibility.visibilityChangedEvent,
          payload,
        );
      }
      await _deliverWindowMessage('someOtherEvent', <String, Object?>{
        'visible': false,
      });
      await _deliverWindowMessage('subscribe', <String, Object?>{
        'visible': false,
      });
      await tester.pump();
      await tester.pump();
      expect(_bannerText('无通道一'), findsOneWidget);

      await _deliverWindowMessage(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': false},
      );
      await tester.pump();
      await tester.pump();
      expect(_banner(), findsNothing);

      await _deliverWindowMessage(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      await tester.pump();
      await tester.pump();
      await _deliver(tester, '无通道二');
      expect(_bannerText('无通道二'), findsOneWidget);

      await _unmount(tester);
      expect(MainWindowVisibility.instance.visibility.value, isNull);
      await _deliverWindowMessage(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      await tester.pump();
      expect(MainWindowVisibility.instance.visibility.value, isNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'the default host sends one visibility query and never polls during transitions',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final mock = _MockWindowChannel(
        reply: (MethodCall call) async {
          if (call.method == MethodChannelMainWindowVisibility.visibleMethod) {
            return <String, Object?>{'visible': false};
          }
          return null;
        },
      )..install();
      addTearDown(mock.remove);

      await _mountBanner(tester, null);
      expect(mock.calls, hasLength(1));
      expect(mock.methods, <String>[
        MethodChannelMainWindowVisibility.visibleMethod,
      ]);

      await _deliver(tester, '静默开始');
      expect(_banner(), findsNothing);

      await _deliverWindowMessage(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      await tester.pump();
      await tester.pump();
      await _deliver(tester, '显示 A');
      expect(_bannerText('显示 A'), findsOneWidget);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await _deliverWindowMessage(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': false},
      );
      await tester.pump();
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(_banner(), findsNothing);
      await _deliverWindowMessage(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      await tester.pump();
      await tester.pump();
      expect(_banner(), findsNothing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await _deliver(tester, '显示 B');
      expect(_bannerText('显示 B'), findsOneWidget);

      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(_banner(), findsNothing);
      expect(
        mock.calls,
        hasLength(1),
        reason: 'lifecycle and visibility transitions must not re-query',
      );
      expect(
        mock.methods.toSet(),
        <String>{MethodChannelMainWindowVisibility.visibleMethod},
        reason:
            'no subscribe, unsubscribe, show or activation method may be sent',
      );

      await _unmount(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a stale initial query reply loses to a later native hide end to end',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final reply = Completer<Object?>();
      final mock = _MockWindowChannel(reply: (MethodCall call) => reply.future)
        ..install();
      addTearDown(mock.remove);

      await _mountBanner(tester, null);
      expect(mock.calls, hasLength(1));
      await _deliver(tester, '查询中 A');
      expect(_bannerText('查询中 A'), findsOneWidget);

      await _deliverWindowMessage(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': false},
      );
      await tester.pump();
      await tester.pump();
      expect(_banner(), findsNothing);

      await _deliver(tester, '隐藏期间 B');
      expect(_banner(), findsNothing);

      reply.complete(<String, Object?>{'visible': true});
      await tester.pump();
      await tester.pump();
      expect(
        MainWindowVisibility.instance.visibility.value,
        isFalse,
        reason: 'the stale query reply must not overwrite the newer push',
      );
      expect(_banner(), findsNothing);
      expect(find.text('查询中 A'), findsNothing);
      expect(find.text('隐藏期间 B'), findsNothing);

      await _deliverWindowMessage(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('查询中 A'), findsNothing);
      expect(find.text('隐藏期间 B'), findsNothing);
      await _deliver(tester, '恢复 C');
      expect(_bannerText('恢复 C'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 4999));
      await tester.pump();
      expect(_bannerText('恢复 C'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_banner(), findsNothing);
      expect(mock.calls, hasLength(1));

      await _unmount(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a stale initial false reply cannot hide an alert after a newer native show',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final reply = Completer<Object?>();
      final mock = _MockWindowChannel(reply: (MethodCall call) => reply.future)
        ..install();
      addTearDown(mock.remove);

      await _mountBanner(tester, null);
      await _deliver(tester, '显示中 D');
      expect(_bannerText('显示中 D'), findsOneWidget);

      await _deliverWindowMessage(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      await tester.pump();
      await tester.pump();
      expect(_bannerText('显示中 D'), findsOneWidget);

      reply.complete(<String, Object?>{'visible': false});
      await tester.pump();
      await tester.pump();
      expect(
        MainWindowVisibility.instance.visibility.value,
        isTrue,
        reason: 'the stale query reply must not overwrite the newer push',
      );
      expect(_bannerText('显示中 D'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 4999));
      await tester.pump();
      expect(_bannerText('显示中 D'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_banner(), findsNothing);

      await _unmount(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'two banners share the native visibility handler until the last one detaches',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final mock = _MockWindowChannel(
        reply: (MethodCall call) async {
          if (call.method == MethodChannelMainWindowVisibility.visibleMethod) {
            return <String, Object?>{'visible': true};
          }
          return null;
        },
      )..install();
      addTearDown(mock.remove);

      await _mountPair(tester, showLeft: true, showRight: true);
      expect(mock.calls, hasLength(2));
      expect(MainWindowVisibility.instance.visibility.value, isTrue);

      await _deliver(tester, '双提醒');
      expect(find.text('双提醒'), findsNWidgets(2));

      await _mountPair(tester, showLeft: false, showRight: true);
      expect(MainWindowVisibility.instance.visibility.value, isTrue);
      await _deliverWindowMessage(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': false},
      );
      await tester.pump();
      await tester.pump();
      expect(_banner(), findsNothing);
      expect(MainWindowVisibility.instance.visibility.value, isFalse);

      await _deliver(tester, '隐藏双');
      expect(_banner(), findsNothing);

      await _deliverWindowMessage(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      await tester.pump();
      await tester.pump();
      await _deliver(tester, '剩余一');
      expect(_bannerText('剩余一'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(_banner(), findsNothing);

      await _unmount(tester);
      expect(MainWindowVisibility.instance.visibility.value, isNull);
      await _deliverWindowMessage(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      await tester.pump();
      expect(MainWindowVisibility.instance.visibility.value, isNull);
      expect(mock.calls, hasLength(2));
      expect(mock.methods.toSet(), <String>{
        MethodChannelMainWindowVisibility.visibleMethod,
      });
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'unmounting one banner leaves the shared visibility listener and timer intact',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final visibility = _FakeMainWindowVisibility();
      await _mountPair(
        tester,
        showLeft: true,
        showRight: true,
        visibility: visibility,
      );
      expect(visibility.attachCalls, 2);
      expect(visibility.signal.activeListeners, 2);

      await _deliver(tester, '共享提醒');
      expect(find.text('共享提醒'), findsNWidgets(2));
      await tester.pump(const Duration(milliseconds: 1000));

      await _mountPair(
        tester,
        showLeft: false,
        showRight: true,
        visibility: visibility,
      );
      expect(visibility.detachCalls, 1);
      expect(visibility.signal.activeListeners, 1);
      await tester.pump(const Duration(milliseconds: 1000));
      expect(
        find.text('共享提醒'),
        findsOneWidget,
        reason: 'the remaining host keeps its alert and its timer',
      );

      visibility.push(false);
      await tester.pump();
      await tester.pump();
      expect(_banner(), findsNothing);

      visibility.push(true);
      await tester.pump();
      await tester.pump();
      await _deliver(tester, '剩余提醒');
      expect(_bannerText('剩余提醒'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 3000));
      visibility.push(false);
      await tester.pump();
      expect(_banner(), findsNothing);

      await _unmount(tester);
      expect(visibility.detachCalls, 2);
      expect(visibility.signal.activeListeners, 0);
      expect(visibility.signal.removeCalls, visibility.signal.addCalls);
      expect(tester.takeException(), isNull);
    },
  );
}
