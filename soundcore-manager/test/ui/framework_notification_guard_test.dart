import 'dart:io';

import 'package:anker_recorder/platform/system_notification.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/framework_test_controller.dart';
import '../support/notification_isolation.dart';
import '../support/settings_surface_isolation.dart';

Future<void> _pumpShell(
  WidgetTester tester,
  FrameworkTestController controller, {
  Size size = const Size(720, 560),
  double scale = 2,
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  testWidgets('delivered alerts do not rebuild shell chrome or the controller', (
    tester,
  ) async {
    final sink = RecordingNotificationSink();
    final notifications = SystemNotifications.test(sink: sink);
    SystemNotifications.debugOverrideInstance(notifications);

    final c = FrameworkTestController()
      ..connected = true
      ..exportedPaths = [
        for (var i = 0; i < 20; i++) '/tmp/${1783917051 + i}_会议${i + 1}.wav',
      ];
    addTearDown(c.dispose);
    await _pumpShell(tester, c);
    expect(tester.takeException(), isNull);

    final header = find.byKey(const ValueKey('workbench-header'));
    expect(tester.getSize(header).height, 68);
    final shellState = tester.state(find.byType(AppShell));
    final viewsBefore = c.recordingViews;

    await notifications.notify(AppNotificationKind.recordingDisconnected);
    await notifications.notify(AppNotificationKind.lowBattery);
    await tester.pump();

    expect(sink.sent.length, 2);
    expect(c.recordingViews, viewsBefore);
    expect(tester.state(find.byType(AppShell)), same(shellState));
    expect(tester.getSize(header).height, 68);
    expect(tester.takeException(), isNull);
  });

  testWidgets('hidden and resumed window keeps the shell stable', (
    tester,
  ) async {
    final sink = RecordingNotificationSink();
    final notifications = SystemNotifications.test(sink: sink);
    SystemNotifications.debugOverrideInstance(notifications);

    final c = FrameworkTestController()
      ..connected = true
      ..exportedPaths = [
        for (var i = 0; i < 20; i++) '/tmp/${1783917051 + i}_会议${i + 1}.wav',
      ];
    addTearDown(c.dispose);
    await _pumpShell(tester, c);

    final header = find.byKey(const ValueKey('workbench-header'));
    final viewsBefore = c.recordingViews;
    final binding = TestWidgetsFlutterBinding.ensureInitialized();

    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await notifications.notify(AppNotificationKind.lowBattery);
    await notifications.notify(AppNotificationKind.recordingDisconnected);
    await tester.pump();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();

    expect(c.recordingViews, viewsBefore);
    expect(tester.getSize(header).height, 68);
    expect(tester.takeException(), isNull);
  });

  test('framework shell and home files own no native window channel', () {
    final sources = <File>[
      File('lib/ui/shell.dart'),
      File('lib/ui/screens/home_screen.dart'),
      ...Directory('lib/ui/home')
          .listSync()
          .whereType<File>()
          .where((file) => file.path.endsWith('.dart')),
    ];
    expect(sources, isNotEmpty);
    for (final file in sources) {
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
    }
  });
}
