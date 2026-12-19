// In-app alert banner in the main window: a non-intrusive overlay driven by
// the notifications event stream, with one-item display, an eight-item FIFO
// queue, five-second auto-dismiss, lifecycle hiding and no shell rebuilds.

import 'dart:io';

import 'package:anker_recorder/platform/system_notification.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/notification_isolation.dart';
import '../support/settings_surface_isolation.dart';

const _bannerKey = ValueKey('app-notification-banner');
const _closeKey = ValueKey('notification-banner-close');
const _timeKey = ValueKey('notification-banner-time');
const _searchKey = ValueKey('local-recording-search');
const _selectKey = ValueKey('local-select-toggle');

class _BannerController extends RecorderController {
  _BannerController() : super(loadPersistedState: false);

  final Map<String, RecordingViewData> views = {};
  RecordingReference? current;
  int recordingViews = 0;
  int refreshCalls = 0;
  int infoRefreshCalls = 0;

  void addLocal({
    required int fileId,
    required String path,
    required String title,
    String text = '',
  }) {
    exportedPaths.add(path);
    views['file:$fileId'] = RecordingViewData(
      reference: RecordingReference(fileId: fileId, path: path),
      path: path,
      title: title,
      text: text,
    );
  }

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
  Key? shellKey,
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
        home: AppShell(key: shellKey),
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

  testWidgets('shows a delivered alert with title, body, time and close button', (
    tester,
  ) async {
    final c = _BannerController();
    addTearDown(c.dispose);
    await _pumpShell(tester, c);

    expect(_banner(), findsNothing);
    expect(find.byKey(_timeKey), findsNothing);

    await _deliver(tester, AppNotificationKind.recordingDisconnected);
    expect(_sink.sent, hasLength(1));
    expect(_banner(), findsOneWidget);
    expect(_bannerText('录音已断开'), findsOneWidget);
    expect(_bannerText('设备连接中断，本次录音已结束。'), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(_timeKey)).data,
      '09:05',
    );

    final liveRegion = find.descendant(
      of: _banner(),
      matching: find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.liveRegion == true,
      ),
    );
    expect(liveRegion, findsOneWidget);
    final semantics = tester.widget<Semantics>(liveRegion).properties;
    expect(semantics.label, contains('录音已断开'));
    expect(semantics.label, contains('设备连接中断，本次录音已结束。'));
    expect(semantics.label, contains('09:05'));

    final close = find.byKey(_closeKey);
    expect(close, findsOneWidget);
    expect(tester.widget<IconButton>(close).tooltip, '关闭提醒');
    expect(find.byTooltip('关闭提醒'), findsOneWidget);
    expect(
      find.descendant(of: _banner(), matching: find.byTooltip('关闭')),
      findsNothing,
    );

    await _closeBanner(tester);
    expect(_banner(), findsNothing);

    // A second alert stays for five seconds and then dismisses itself.
    await _deliver(tester, AppNotificationKind.lowBattery);
    expect(_bannerText('录音豆电量低'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 4999));
    expect(_banner(), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(_banner(), findsNothing);

    // Unmounting while an auto-dismiss timer is armed must cancel it.
    await _deliver(tester, AppNotificationKind.lowBattery);
    expect(_banner(), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('queues alerts FIFO and bounds the queue at eight', (
    tester,
  ) async {
    final c = _BannerController();
    addTearDown(c.dispose);
    await _pumpShell(tester, c);

    for (final title in const ['提醒一', '提醒二', '提醒三']) {
      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: title,
        body: '$title 正文',
      );
    }
    expect(_bannerText('提醒一'), findsOneWidget);
    expect(_bannerText('提醒二'), findsNothing);
    expect(_bannerText('提醒三'), findsNothing);

    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(_bannerText('提醒二'), findsOneWidget);
    expect(_bannerText('提醒一'), findsNothing);

    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(_bannerText('提醒三'), findsOneWidget);

    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(_banner(), findsNothing);

    // Closing switches to the next queued alert immediately.
    await _deliver(
      tester,
      AppNotificationKind.recordingDisconnected,
      title: '手动一',
      body: '手动一 正文',
    );
    await _deliver(
      tester,
      AppNotificationKind.recordingDisconnected,
      title: '手动二',
      body: '手动二 正文',
    );
    expect(_bannerText('手动一'), findsOneWidget);
    await _closeBanner(tester);
    expect(_bannerText('手动二'), findsOneWidget);
    await _closeBanner(tester);
    expect(_banner(), findsNothing);

    // Ten alerts: the first is shown, the next eight queue, the ninth queued
    // alert evicts the oldest (the second alert).
    for (var i = 1; i <= 10; i++) {
      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: '第$i条',
        body: '第$i条 正文',
      );
    }
    expect(_bannerText('第1条'), findsOneWidget);
    await _closeBanner(tester);
    expect(_bannerText('第3条'), findsOneWidget);
    expect(find.text('第2条'), findsNothing);
    for (var i = 4; i <= 10; i++) {
      await _closeBanner(tester);
      expect(_bannerText('第$i条'), findsOneWidget);
    }
    await _closeBanner(tester);
    expect(_banner(), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('a banner is a narrow signal that leaves shell and library untouched', (
    tester,
  ) async {
    const path = '/tmp/1783917051_会议.wav';
    final c = _BannerController()
      ..addLocal(fileId: 1783917051, path: path, title: '会议记录');
    addTearDown(c.dispose);
    await _pumpShell(tester, c);

    await tester.enterText(find.byKey(_searchKey), '会议');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_selectKey));
    await tester.pumpAndSettle();
    final row = find.byKey(const ValueKey('recording-row-$path'));
    expect(row, findsOneWidget);
    await tester.tap(row);
    await tester.pumpAndSettle();
    final selectedOne = find.byWidgetPredicate(
      (w) => w is Semantics && w.properties.label == '已选 1 项',
    );
    expect(selectedOne, findsOneWidget);

    final shellState = tester.state(find.byType(AppShell));
    final filesState = tester.state(find.byType(FilesBody));
    final exportedBefore = List<String>.of(c.exportedPaths);
    var notifies = 0;
    void listener() => notifies++;
    c.addListener(listener);
    addTearDown(() => c.removeListener(listener));
    c.recordingViews = 0;
    c.refreshCalls = 0;
    c.infoRefreshCalls = 0;

    await _deliver(tester, AppNotificationKind.lowBattery);
    expect(_banner(), findsOneWidget);

    expect(notifies, 0, reason: 'the banner must not notify the controller');
    expect(c.recordingViews, 0);
    expect(c.refreshCalls, 0);
    expect(c.infoRefreshCalls, 0);
    expect(tester.state(find.byType(AppShell)), same(shellState));
    expect(tester.state(find.byType(FilesBody)), same(filesState));
    expect(
      tester.widget<TextField>(find.byKey(_searchKey)).controller!.text,
      '会议',
    );
    expect(selectedOne, findsOneWidget);
    expect(row, findsOneWidget);
    expect(c.exportedPaths, exportedBefore);

    await _closeBanner(tester);
    expect(notifies, 0);
    expect(c.recordingViews, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('hidden window clears the banner and queue without replay on resume', (
    tester,
  ) async {
    _restoreLifecycleOnTeardown(tester);
    final c = _BannerController();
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

    _hideWindow(tester);
    await _deliver(
      tester,
      AppNotificationKind.recordingDisconnected,
      title: '隐藏 X',
      body: 'X 正文',
    );
    await _deliver(
      tester,
      AppNotificationKind.recordingDisconnected,
      title: '隐藏 Y',
      body: 'Y 正文',
    );

    _showWindow(tester);
    await tester.pump();
    expect(_banner(), findsNothing);
    for (final title in const ['提醒 A', '提醒 B', '隐藏 X', '隐藏 Y']) {
      expect(find.text(title), findsNothing, reason: '$title must not replay');
    }
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(_banner(), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('hidden cancels the old dismiss timer so the next alert keeps its own five seconds', (
    tester,
  ) async {
    _restoreLifecycleOnTeardown(tester);
    final c = _BannerController();
    addTearDown(c.dispose);
    await _pumpShell(tester, c);

    await _deliver(
      tester,
      AppNotificationKind.recordingDisconnected,
      title: '旧提醒',
      body: '旧正文',
    );
    expect(_bannerText('旧提醒'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));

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

    // t = 5.5 s: the old alert's five-second deadline has passed, but the new
    // alert has only been visible for 4.5 s.
    await tester.pump(const Duration(milliseconds: 4500));
    await tester.pump();
    expect(
      _bannerText('新提醒'),
      findsOneWidget,
      reason: 'the cancelled timer for the hidden alert must not dismiss the new one',
    );
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(_banner(), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('inactive stays visible and fresh alerts show after hidden and paused', (
    tester,
  ) async {
    _restoreLifecycleOnTeardown(tester);
    final c = _BannerController();
    addTearDown(c.dispose);
    await _pumpShell(tester, c);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    await _deliver(
      tester,
      AppNotificationKind.recordingDisconnected,
      title: '非活跃提醒',
      body: '正文',
    );
    expect(_bannerText('非活跃提醒'), findsOneWidget);

    _hideWindow(tester);
    _showWindow(tester);
    await tester.pump();
    expect(_banner(), findsNothing);

    await _deliver(
      tester,
      AppNotificationKind.recordingDisconnected,
      title: '恢复后提醒',
      body: '正文',
    );
    expect(_bannerText('恢复后提醒'), findsOneWidget);

    // Paused is invisible too: the banner clears and drops arrivals. The
    // platform lifecycle state machine reaches paused through hidden and
    // resumes the same way.
    _hideWindow(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await _deliver(
      tester,
      AppNotificationKind.recordingDisconnected,
      title: '暂停中提醒',
      body: '正文',
    );
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    _showWindow(tester);
    await tester.pump();
    expect(_banner(), findsNothing);
    expect(find.text('暂停中提醒'), findsNothing);

    await _deliver(
      tester,
      AppNotificationKind.recordingDisconnected,
      title: '再次恢复',
      body: '正文',
    );
    expect(_bannerText('再次恢复'), findsOneWidget);
    await _closeBanner(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('alerts delivered while hidden never accumulate', (tester) async {
    _restoreLifecycleOnTeardown(tester);
    final c = _BannerController();
    addTearDown(c.dispose);
    await _pumpShell(tester, c);

    _hideWindow(tester);
    for (final title in const ['隐藏一', '隐藏二', '隐藏三']) {
      await _deliver(
        tester,
        AppNotificationKind.recordingDisconnected,
        title: title,
        body: '$title 正文',
      );
    }
    _showWindow(tester);
    await tester.pump();
    expect(_banner(), findsNothing);
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(_banner(), findsNothing);

    await _deliver(
      tester,
      AppNotificationKind.recordingDisconnected,
      title: '可见提醒',
      body: '正文',
    );
    expect(_bannerText('可见提醒'), findsOneWidget);
    await _closeBanner(tester);
    expect(_banner(), findsNothing);
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    for (final title in const ['隐藏一', '隐藏二', '隐藏三']) {
      expect(find.text(title), findsNothing);
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  test('shell, home and banner sources never call a window display channel', () {
    final files = <File>[
      File('lib/ui/shell.dart'),
      File('lib/ui/screens/home_screen.dart'),
      ...Directory('lib/ui/home')
          .listSync()
          .whereType<File>()
          .where((file) => file.path.endsWith('.dart')),
    ];
    expect(files, isNotEmpty);
    for (final file in files) {
      final source = file.readAsStringSync();
      expect(
        RegExp(r'\bMethodChannel\b').hasMatch(source),
        isFalse,
        reason: '${file.path} must not talk to a native window channel',
      );
      expect(
        RegExp(r'\binvokeMethod\b').hasMatch(source),
        isFalse,
        reason: '${file.path} must not invoke a native window channel',
      );
      expect(
        RegExp(r'\bSystemChannels\b').hasMatch(source),
        isFalse,
        reason: '${file.path} must not use platform SystemChannels',
      );
    }
  });

  testWidgets('banner overlays without changing header or library viewport geometry', (
    tester,
  ) async {
    final c = _BannerController()
      ..addLocal(
        fileId: 1783917053,
        path: '/tmp/1783917053_会议三.wav',
        title: '会议三',
      )
      ..addLocal(
        fileId: 1783917052,
        path: '/tmp/1783917052_会议二.wav',
        title: '会议二',
      )
      ..addLocal(
        fileId: 1783917051,
        path: '/tmp/1783917051_会议一.wav',
        title: '会议一',
      );
    addTearDown(c.dispose);
    await _pumpShell(tester, c, size: const Size(720, 560));

    expect(_bannerHost(), findsOneWidget);
    expect(
      tester.getSize(_bannerHost()).height,
      0,
      reason: 'the idle banner host occupies no space and captures no hits',
    );

    final header = find.byKey(const ValueKey('workbench-header'));
    final filesHeader = find.byKey(const ValueKey('files-header-scroll'));
    final tabView = find.byType(TabBarView);
    expect(header, findsOneWidget);
    expect(filesHeader, findsOneWidget);
    expect(tabView, findsOneWidget);
    expect(tester.getSize(header).height, 68);
    final headerRect = tester.getRect(header);
    final filesHeaderRect = tester.getRect(filesHeader);
    final tabViewRect = tester.getRect(tabView);

    await _deliver(
      tester,
      AppNotificationKind.recordingDisconnected,
      title: '顶部提醒',
      body: '提醒正文',
    );
    expect(_banner(), findsOneWidget);
    expect(tester.getSize(header).height, 68);
    expect(tester.getRect(header), headerRect);
    expect(tester.getRect(filesHeader), filesHeaderRect);
    expect(tester.getRect(tabView), tabViewRect);

    await _closeBanner(tester);
    expect(tester.getRect(header), headerRect);
    expect(tester.getRect(filesHeader), filesHeaderRect);
    expect(tester.getRect(tabView), tabViewRect);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  for (final size in <Size>[const Size(720, 560), const Size(320, 740)]) {
    testWidgets(
      '${size.width.toInt()}x${size.height.toInt()} at 2x ellipsizes long banner copy with full tooltips',
      (tester) async {
        final title = List.filled(20, '超长提醒标题').join();
        final body = List.filled(45, '这是一段很长的提醒正文').join();
        final c = _BannerController();
        addTearDown(c.dispose);
        await _pumpShell(tester, c, size: size, scale: 2);

        final header = find.byKey(const ValueKey('workbench-header'));
        final filesHeader = find.byKey(
          const ValueKey('files-header-scroll'),
        );
        final tabView = find.byType(TabBarView);
        expect(tester.getSize(header).height, 68);
        final headerRect = tester.getRect(header);
        final filesHeaderRect = tester.getRect(filesHeader);
        final tabViewRect = tester.getRect(tabView);

        await _deliver(
          tester,
          AppNotificationKind.recordingDisconnected,
          title: title,
          body: body,
        );
        expect(_banner(), findsOneWidget);
        expect(tester.getSize(header).height, 68);
        expect(tester.getRect(header), headerRect);
        expect(tester.getRect(filesHeader), filesHeaderRect);
        expect(tester.getRect(tabView), tabViewRect);

        final titleFinder = _bannerText(title);
        final bodyFinder = _bannerText(body);
        expect(titleFinder, findsOneWidget);
        expect(bodyFinder, findsOneWidget);

        final titleText = tester.widget<Text>(titleFinder);
        expect(titleText.maxLines, 2);
        expect(titleText.overflow, TextOverflow.ellipsis);
        expect(
          tester.renderObject<RenderParagraph>(titleFinder).didExceedMaxLines,
          isTrue,
        );
        final titleTooltip = find.ancestor(
          of: titleFinder,
          matching: find.byType(Tooltip),
        );
        expect(titleTooltip, findsOneWidget);
        expect(tester.widget<Tooltip>(titleTooltip).message, title);

        final bodyText = tester.widget<Text>(bodyFinder);
        expect(bodyText.maxLines, 3);
        expect(bodyText.overflow, TextOverflow.ellipsis);
        expect(
          tester.renderObject<RenderParagraph>(bodyFinder).didExceedMaxLines,
          isTrue,
        );
        final bodyTooltip = find.ancestor(
          of: bodyFinder,
          matching: find.byType(Tooltip),
        );
        expect(bodyTooltip, findsOneWidget);
        expect(tester.widget<Tooltip>(bodyTooltip).message, body);

        expect(tester.takeException(), isNull);
        await _closeBanner(tester);
        expect(_banner(), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  }
}
