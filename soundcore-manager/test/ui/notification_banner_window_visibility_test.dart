// Integration contract between the in-window alert banner and the native
// main-window visibility signal.
//
// The banner is visible only while the app lifecycle allows it and the native
// visibility is not known to be false. These tests drive the real defect path:
// a menu-bar app whose window is ordered out while the lifecycle state stays
// inactive or resumed. They also cover silent-start initial reads, repeated
// transitions, timer boundaries and channel failure fallbacks.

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

class _FakeMainWindowVisibility implements MainWindowVisibility {
  _FakeMainWindowVisibility({bool? initial, this.onRead})
    : _value = ValueNotifier<bool?>(initial);

  final ValueNotifier<bool?> _value;
  final Future<bool?> Function()? onRead;
  int attachCalls = 0;
  int detachCalls = 0;
  int readCalls = 0;

  @override
  ValueListenable<bool?> get visibility => _value;

  @override
  Future<bool?> read() {
    readCalls++;
    final callback = onRead;
    if (callback != null) return callback();
    return Future<bool?>.value(_value.value);
  }

  @override
  void attach() {
    attachCalls++;
  }

  @override
  void detach() {
    detachCalls++;
  }

  void push(bool? value) {
    _value.value = value;
  }

  void dispose() {
    _value.dispose();
  }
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

late RecordingNotificationSink _sink;
late SystemNotifications _notifications;

Future<void> _mountBanner(
  WidgetTester tester,
  MainWindowVisibility? visibility,
) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light,
      home: Scaffold(
        body: Stack(
          children: <Widget>[
            if (visibility == null)
              const NotificationBannerHost()
            else
              NotificationBannerHost(visibility: visibility),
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

Future<void> _disposeFake(
  WidgetTester tester,
  _FakeMainWindowVisibility visibility,
) async {
  await _unmount(tester);
  visibility.dispose();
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
    _sink = RecordingNotificationSink();
    _notifications = SystemNotifications.test(
      sink: _sink,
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
    'native false while the lifecycle stays inactive clears and drops alerts',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.inactive,
      );
      final visibility = _FakeMainWindowVisibility();
      await _mountBanner(tester, visibility);
      expect(visibility.readCalls, 1);
      expect(visibility.attachCalls, 1);

      await _deliver(tester, '提醒 A');
      await _deliver(tester, '提醒 B');
      expect(_bannerText('提醒 A'), findsOneWidget);

      await _pushVisibility(tester, visibility, false);
      expect(_banner(), findsNothing);
      expect(find.text('提醒 A'), findsNothing);
      expect(find.text('提醒 B'), findsNothing);

      await _deliver(tester, '隐藏 X');
      await _deliver(tester, '隐藏 Y');
      expect(_banner(), findsNothing);

      await _pushVisibility(tester, visibility, true);
      expect(_banner(), findsNothing);
      for (final title in const ['提醒 A', '提醒 B', '隐藏 X', '隐藏 Y']) {
        expect(find.text(title), findsNothing, reason: '$title must not replay');
      }

      await _deliver(tester, '可见 C');
      expect(_bannerText('可见 C'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 4999));
      expect(_bannerText('可见 C'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_banner(), findsNothing);

      await _disposeFake(tester, visibility);
      expect(visibility.attachCalls, 1);
      expect(visibility.detachCalls, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'native false while the lifecycle stays resumed clears the active banner',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final visibility = _FakeMainWindowVisibility();
      await _mountBanner(tester, visibility);

      await _deliver(tester, '恢复中提醒');
      expect(_bannerText('恢复中提醒'), findsOneWidget);

      await _pushVisibility(tester, visibility, false);
      expect(_banner(), findsNothing);
      expect(find.text('恢复中提醒'), findsNothing);

      await _deliver(tester, '隐藏期间提醒');
      expect(_banner(), findsNothing);

      await _pushVisibility(tester, visibility, true);
      expect(_banner(), findsNothing);
      expect(find.text('恢复中提醒'), findsNothing);
      expect(find.text('隐藏期间提醒'), findsNothing);

      await _deliver(tester, '重新显示提醒');
      expect(_bannerText('重新显示提醒'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(_banner(), findsNothing);

      await _disposeFake(tester, visibility);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'repeated hidden and visible transitions never replay or accumulate alerts',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final visibility = _FakeMainWindowVisibility();
      await _mountBanner(tester, visibility);

      await _pushVisibility(tester, visibility, false);
      for (var i = 1; i <= 3; i++) {
        await _deliver(tester, '隐藏$i');
        expect(_banner(), findsNothing);
      }

      await _pushVisibility(tester, visibility, true);
      for (var i = 1; i <= 3; i++) {
        expect(find.text('隐藏$i'), findsNothing);
      }

      await _deliver(tester, '第一');
      expect(_bannerText('第一'), findsOneWidget);

      await _pushVisibility(tester, visibility, false);
      expect(_banner(), findsNothing);
      await _deliver(tester, '隐藏四');
      expect(_banner(), findsNothing);

      await _pushVisibility(tester, visibility, true);
      expect(find.text('第一'), findsNothing);
      await _deliver(tester, '第二');
      expect(_bannerText('第二'), findsOneWidget);

      await _pushVisibility(tester, visibility, false);
      await _pushVisibility(tester, visibility, true);
      expect(_banner(), findsNothing);
      expect(find.text('第二'), findsNothing);

      await _deliver(tester, '第三');
      expect(_bannerText('第三'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 4999));
      expect(_bannerText('第三'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_banner(), findsNothing);
      for (final old in const [
        '第一',
        '第二',
        '第三',
        '隐藏1',
        '隐藏2',
        '隐藏3',
        '隐藏四',
      ]) {
        expect(find.text(old), findsNothing, reason: '$old must not replay');
      }

      await _disposeFake(tester, visibility);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'hiding one millisecond before the deadline cancels the old timer',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final visibility = _FakeMainWindowVisibility();
      await _mountBanner(tester, visibility);

      await _deliver(tester, '旧提醒');
      await _deliver(tester, '旧队列');
      await tester.pump(const Duration(milliseconds: 4999));
      expect(_bannerText('旧提醒'), findsOneWidget);

      await _pushVisibility(tester, visibility, false);
      expect(_banner(), findsNothing);
      await _pushVisibility(tester, visibility, true);
      expect(_banner(), findsNothing);

      await _deliver(tester, '新提醒');
      expect(_bannerText('新提醒'), findsOneWidget);

      // The old deadline passes one millisecond after the fresh alert arrives.
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(
        _bannerText('新提醒'),
        findsOneWidget,
        reason: 'the cancelled timer for the hidden alert must not dismiss the new one',
      );
      await tester.pump(const Duration(milliseconds: 4998));
      await tester.pump();
      expect(_bannerText('新提醒'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_banner(), findsNothing);
      expect(find.text('旧提醒'), findsNothing);
      expect(find.text('旧队列'), findsNothing);

      await _disposeFake(tester, visibility);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'an initial false query clears alerts shown before the answer and cancels their timer',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.inactive,
      );
      final gate = Completer<bool?>();
      final visibility = _FakeMainWindowVisibility(onRead: () => gate.future);
      await _mountBanner(tester, visibility);
      expect(visibility.readCalls, 1);

      await _deliver(tester, '查询前 A');
      await _deliver(tester, '查询前 B');
      expect(_bannerText('查询前 A'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1000));
      expect(_bannerText('查询前 A'), findsOneWidget);

      gate.complete(false);
      await tester.pump();
      await tester.pump();
      expect(_banner(), findsNothing);
      expect(find.text('查询前 A'), findsNothing);
      expect(find.text('查询前 B'), findsNothing);

      await _deliver(tester, '静默 X');
      expect(_banner(), findsNothing);

      await _pushVisibility(tester, visibility, true);
      expect(_banner(), findsNothing);
      for (final title in const ['查询前 A', '查询前 B', '静默 X']) {
        expect(find.text(title), findsNothing, reason: '$title must not replay');
      }

      await _deliver(tester, '恢复后 C');
      expect(_bannerText('恢复后 C'), findsOneWidget);

      // The pre-query alert's deadline was t = 5 s; the fresh alert arrived at
      // t = 1 s and owns its own five seconds until t = 6 s.
      await tester.pump(const Duration(milliseconds: 4000));
      await tester.pump();
      expect(
        _bannerText('恢复后 C'),
        findsOneWidget,
        reason: 'the cancelled timer for the pre-query alert must not dismiss the fresh one',
      );
      await tester.pump(const Duration(milliseconds: 999));
      await tester.pump();
      expect(_bannerText('恢复后 C'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_banner(), findsNothing);

      await _disposeFake(tester, visibility);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'an initial false query keeps silent-start arrivals hidden until visible again',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final gate = Completer<bool?>();
      final visibility = _FakeMainWindowVisibility(onRead: () => gate.future);
      await _mountBanner(tester, visibility);

      gate.complete(false);
      await tester.pump();
      await tester.pump();

      await _deliver(tester, '静默一');
      await _deliver(tester, '静默二');
      expect(_banner(), findsNothing);

      await _pushVisibility(tester, visibility, true);
      expect(_banner(), findsNothing);
      expect(find.text('静默一'), findsNothing);
      expect(find.text('静默二'), findsNothing);

      await _deliver(tester, '显示后提醒');
      expect(_bannerText('显示后提醒'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(_banner(), findsNothing);

      await _disposeFake(tester, visibility);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'an initial true query keeps an alert that appeared while the query was in flight',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.inactive,
      );
      final gate = Completer<bool?>();
      final visibility = _FakeMainWindowVisibility(onRead: () => gate.future);
      await _mountBanner(tester, visibility);

      await _deliver(tester, '查询中提醒');
      expect(_bannerText('查询中提醒'), findsOneWidget);

      gate.complete(true);
      await tester.pump();
      await tester.pump();
      expect(_bannerText('查询中提醒'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 4999));
      expect(_bannerText('查询中提醒'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(_banner(), findsNothing);

      await _disposeFake(tester, visibility);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'an unknown initial query falls back to lifecycle visibility',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.inactive,
      );
      final visibility = _FakeMainWindowVisibility(onRead: () async => null);
      await _mountBanner(tester, visibility);

      await _deliver(tester, '未知非活跃');
      expect(_bannerText('未知非活跃'), findsOneWidget);

      _hideWindow(tester);
      await _deliver(tester, '未知隐藏');
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.inactive,
      );
      await tester.pump();
      expect(_banner(), findsNothing);
      expect(find.text('未知非活跃'), findsNothing);
      expect(find.text('未知隐藏'), findsNothing);

      _showWindow(tester);
      await tester.pump();
      expect(_banner(), findsNothing);
      await _deliver(tester, '未知恢复');
      expect(_bannerText('未知恢复'), findsOneWidget);

      await _disposeFake(tester, visibility);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'native true cannot override hidden, paused or detached lifecycle states',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final visibility = _FakeMainWindowVisibility();
      await _mountBanner(tester, visibility);

      await _pushVisibility(tester, visibility, true);
      await _deliver(tester, '可见 A');
      expect(_bannerText('可见 A'), findsOneWidget);

      _hideWindow(tester);
      await _deliver(tester, '隐藏 B');
      await _pushVisibility(tester, visibility, true);
      await _deliver(tester, '隐藏 C');
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.inactive,
      );
      await tester.pump();
      expect(_banner(), findsNothing);
      expect(find.text('可见 A'), findsNothing);
      expect(find.text('隐藏 B'), findsNothing);
      expect(find.text('隐藏 C'), findsNothing);

      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.hidden,
      );
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.paused,
      );
      await _deliver(tester, '暂停 D');
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.hidden,
      );
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.inactive,
      );
      await tester.pump();
      expect(_banner(), findsNothing);
      expect(find.text('暂停 D'), findsNothing);

      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.hidden,
      );
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.paused,
      );
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.detached,
      );
      await _deliver(tester, '分离 E');
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      );
      await tester.pump();
      expect(_banner(), findsNothing);
      for (final old in const ['可见 A', '隐藏 B', '隐藏 C', '暂停 D', '分离 E']) {
        expect(find.text(old), findsNothing, reason: '$old must not replay');
      }

      await _deliver(tester, '恢复 F');
      expect(_bannerText('恢复 F'), findsOneWidget);

      await _disposeFake(tester, visibility);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'native visibility returning to unknown follows lifecycle again without replay',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.inactive,
      );
      final visibility = _FakeMainWindowVisibility();
      await _mountBanner(tester, visibility);

      await _deliver(tester, '已知可见 A');
      expect(_bannerText('已知可见 A'), findsOneWidget);

      await _pushVisibility(tester, visibility, false);
      expect(_banner(), findsNothing);
      await _deliver(tester, '已知隐藏 X');
      expect(_banner(), findsNothing);

      await _pushVisibility(tester, visibility, null);
      expect(find.text('已知可见 A'), findsNothing);
      expect(find.text('已知隐藏 X'), findsNothing);
      await _deliver(tester, '回退可见 B');
      expect(_bannerText('回退可见 B'), findsOneWidget);

      _hideWindow(tester);
      await _deliver(tester, '回退隐藏 Y');
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.inactive,
      );
      await tester.pump();
      expect(_banner(), findsNothing);
      expect(find.text('回退可见 B'), findsNothing);
      expect(find.text('回退隐藏 Y'), findsNothing);

      _showWindow(tester);
      await tester.pump();
      expect(_banner(), findsNothing);
      await _deliver(tester, '回退恢复 C');
      expect(_bannerText('回退恢复 C'), findsOneWidget);

      await _disposeFake(tester, visibility);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'unmounting detaches the visibility service and ignores late queries and pushes',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final gate = Completer<bool?>();
      final visibility = _FakeMainWindowVisibility(onRead: () => gate.future);
      await _mountBanner(tester, visibility);
      expect(visibility.attachCalls, 1);
      expect(visibility.detachCalls, 0);

      await _deliver(tester, '卸载前 A');
      expect(_bannerText('卸载前 A'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1000));

      await _unmount(tester);
      expect(visibility.detachCalls, 1);

      gate.complete(false);
      await tester.pump();
      visibility.push(true);
      await tester.pump();
      visibility.push(false);
      await tester.pump();
      expect(tester.takeException(), isNull);

      visibility.dispose();
    },
  );

  testWidgets(
    'the default service falls back to lifecycle when the native channel is missing',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.inactive,
      );
      await _mountBanner(tester, null);
      await tester.pump();

      await _deliver(tester, '默认非活跃');
      expect(_bannerText('默认非活跃'), findsOneWidget);

      _hideWindow(tester);
      await _deliver(tester, '默认隐藏');
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.inactive,
      );
      await tester.pump();
      expect(_banner(), findsNothing);
      expect(find.text('默认非活跃'), findsNothing);
      expect(find.text('默认隐藏'), findsNothing);

      _showWindow(tester);
      await tester.pump();
      expect(_banner(), findsNothing);
      await _deliver(tester, '默认恢复');
      expect(_bannerText('默认恢复'), findsOneWidget);

      await _unmount(tester);
      expect(MainWindowVisibility.instance.visibility.value, isNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'the default service reads native visibility and reacts to native pushes end to end',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final mock = _MockWindowChannel(
        reply: (call) async {
          if (call.method ==
              MethodChannelMainWindowVisibility.visibleMethod) {
            return <String, Object?>{'visible': false};
          }
          return null;
        },
      )..install();
      addTearDown(mock.remove);

      await _mountBanner(tester, null);
      await tester.pump();
      expect(mock.calls, hasLength(1));
      expect(
        mock.methods,
        <String>[MethodChannelMainWindowVisibility.visibleMethod],
      );

      await _deliver(tester, '静默 A');
      expect(_banner(), findsNothing);

      await _deliverWindowMessage(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      await tester.pump();
      await tester.pump();
      await _deliver(tester, '显示 B');
      expect(_bannerText('显示 B'), findsOneWidget);

      await _deliverWindowMessage(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': false},
      );
      await tester.pump();
      await tester.pump();
      expect(_banner(), findsNothing);
      expect(find.text('显示 B'), findsNothing);

      await _deliverWindowMessage(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      await tester.pump();
      await tester.pump();
      await _deliver(tester, '显示 C');
      expect(_bannerText('显示 C'), findsOneWidget);

      await _deliverWindowMessage(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': 'false'},
      );
      await tester.pump();
      expect(_bannerText('显示 C'), findsOneWidget);

      await _unmount(tester);
      expect(MainWindowVisibility.instance.visibility.value, isNull);
      expect(
        mock.methods.toSet(),
        <String>{MethodChannelMainWindowVisibility.visibleMethod},
        reason: 'only the visibility query may be invoked',
      );

      await _deliverWindowMessage(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a failing native query still lets native pushes control the banner',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.inactive,
      );
      final mock = _MockWindowChannel(
        reply: (call) async {
          if (call.method ==
              MethodChannelMainWindowVisibility.visibleMethod) {
            throw PlatformException(
              code: 'unavailable',
              message: 'query failed',
            );
          }
          return null;
        },
      )..install();
      addTearDown(mock.remove);

      await _mountBanner(tester, null);
      await tester.pump();

      await _deliver(tester, '查询失败 A');
      expect(_bannerText('查询失败 A'), findsOneWidget);

      await _deliverWindowMessage(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': false},
      );
      await tester.pump();
      await tester.pump();
      expect(_banner(), findsNothing);
      expect(find.text('查询失败 A'), findsNothing);

      await _deliverWindowMessage(
        MethodChannelMainWindowVisibility.visibilityChangedEvent,
        <String, Object?>{'visible': true},
      );
      await tester.pump();
      await tester.pump();
      await _deliver(tester, '推送后 B');
      expect(_bannerText('推送后 B'), findsOneWidget);

      await _unmount(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'the default host resolves the overridden visibility service',
    (tester) async {
      _restoreLifecycleOnTeardown(tester);
      _setResumed(tester);
      final visibility = _FakeMainWindowVisibility(initial: false);
      MainWindowVisibility.debugOverrideInstance(visibility);

      await _mountBanner(tester, null);
      expect(visibility.attachCalls, 1);
      expect(visibility.readCalls, 1);

      await _deliver(tester, '覆盖隐藏 A');
      expect(_banner(), findsNothing);

      await _pushVisibility(tester, visibility, true);
      await _deliver(tester, '覆盖显示 B');
      expect(_bannerText('覆盖显示 B'), findsOneWidget);

      await _unmount(tester);
      expect(visibility.attachCalls, 1);
      expect(visibility.detachCalls, 1);
      MainWindowVisibility.debugOverrideInstance(null);
      visibility.dispose();
      expect(tester.takeException(), isNull);
    },
  );
}
