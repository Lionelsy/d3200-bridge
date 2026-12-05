// R11: post-connect onboarding truthfulness.
//
// The success screen must only describe a live link: a dropped connection
// shows 连接已断开 and 「—」 batteries even when a last-known snapshot exists.

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/widgets/connect_onboarding.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpOnboarding(
    WidgetTester tester,
    RecorderController controller, {
    VoidCallback? onDone,
    VoidCallback? onClose,
    Size size = const Size(390, 844),
    double scale = 1,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: controller,
        child: MaterialApp(
          theme: AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: size.width,
                height: size.height - 80,
                child: ConnectOnboarding(
                  onDone: onDone ?? () {},
                  onClose: onClose,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  _OnboardingController online() {
    final c = _OnboardingController()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        isD3200: true,
      );
    addTearDown(c.dispose);
    return c;
  }

  testWidgets('a live link shows success and both battery readings', (
    tester,
  ) async {
    final c = online()
      ..deviceInfo = DeviceInfoModel(battery: 30, boxBattery: 0);
    await pumpOnboarding(tester, c);

    expect(find.text('连接成功'), findsOneWidget);
    expect(find.textContaining('🎉'), findsNothing);
    expect(find.text('30%'), findsOneWidget);
    expect(find.text('0%'), findsOneWidget);
    expect(find.text('麦克风'), findsOneWidget);
    expect(find.text('充电盒'), findsOneWidget);
    expect(find.text('继续'), findsOneWidget);
    expect(find.text('连接已断开'), findsNothing);
    expect(find.text('电量读取中…'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an unreported battery stays 「—」 with a reading hint', (
    tester,
  ) async {
    final c = online();
    await pumpOnboarding(tester, c);

    expect(find.text('—'), findsNWidgets(2));
    expect(find.text('电量读取中…'), findsOneWidget);
    expect(find.text('0%'), findsNothing);
    expect(
      tester
          .widgetList<LinearProgressIndicator>(
            find.byType(LinearProgressIndicator),
          )
          .every((bar) => bar.value == 0),
      isTrue,
      reason: 'an unknown reading draws an empty bar, not a 0% claim',
    );
  });

  testWidgets('a dropped link never shows success or stale battery', (
    tester,
  ) async {
    var done = 0;
    var closed = 0;
    final c = _OnboardingController()
      ..connected = false
      ..lastKnownDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -60,
        isD3200: true,
      )
      // The persisted snapshot still exists; it must not be presented live.
      ..deviceInfo = DeviceInfoModel(battery: 90, boxBattery: 80);
    addTearDown(c.dispose);
    await pumpOnboarding(
      tester,
      c,
      onDone: () => done++,
      onClose: () => closed++,
    );

    expect(find.text('连接已断开'), findsOneWidget);
    expect(find.text('设备连接已断开，请关闭后重新扫描并连接。'), findsOneWidget);
    expect(find.textContaining('连接成功'), findsNothing);
    expect(find.text('90%'), findsNothing);
    expect(find.text('80%'), findsNothing);
    expect(find.text('—'), findsNWidgets(2));
    expect(find.text('电量读取中…'), findsNothing);
    expect(find.text('继续'), findsNothing);

    // The body asks the user to close and rescan; the primary action must do
    // exactly that instead of advancing into the recording-tips carousel.
    await tester.tap(find.text('关闭'));
    await tester.pump();
    expect(closed, 1);
    expect(done, 0);
    expect(find.text('开始录音'), findsNothing);
    expect(find.text('连接已断开'), findsOneWidget);
  });

  testWidgets('the controller error is visible and dismissible', (
    tester,
  ) async {
    final c = online()..errorMessage = '连接失败：设备未响应';
    await pumpOnboarding(tester, c);

    expect(find.text('连接失败：设备未响应'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pump();
    expect(c.errorMessage, isNull);
    expect(find.text('连接失败：设备未响应'), findsNothing);
  });

  testWidgets('tips advance through the finale and stay dismissible', (
    tester,
  ) async {
    var done = 0;
    var closed = 0;
    final c = online();
    await pumpOnboarding(
      tester,
      c,
      onDone: () => done++,
      onClose: () => closed++,
    );

    await tester.tap(find.text('继续'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    expect(find.text('开始录音'), findsOneWidget);
    expect(find.text('按下按键开始录音\n再次按下即可结束'), findsOneWidget);

    for (final title in const ['标记重点', '佩戴麦克风', '下载录音']) {
      await tester.tap(find.text('下一步'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 320));
      expect(find.text(title), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
    expect(find.text('在设置中开启自动传输，可下载设备上的录音'), findsOneWidget);

    await tester.tap(find.text('我知道了'));
    await tester.pump();
    expect(done, 1);
    expect(closed, 0);
  });

  testWidgets('close routes to onClose when the host provides one', (
    tester,
  ) async {
    var done = 0;
    var closed = 0;
    final c = online();
    await pumpOnboarding(
      tester,
      c,
      onDone: () => done++,
      onClose: () => closed++,
    );

    await tester.tap(find.byIcon(Icons.close_rounded));
    await tester.pump();
    expect(closed, 1);
    expect(done, 0);
  });

  for (final variant in [
    (const Size(320, 740), 2.0),
    (const Size(1024, 900), 1.0),
  ]) {
    testWidgets(
      'onboarding fits ${variant.$1} at ${variant.$2}x with a long error',
      (tester) async {
        final c = online()
          ..deviceInfo = DeviceInfoModel(battery: 100, boxBattery: 100)
          ..errorMessage = List.filled(20, '连接失败，请重新扫描').join();
        await pumpOnboarding(tester, c, size: variant.$1, scale: variant.$2);
        expect(tester.takeException(), isNull);

        // Tip pages run a repeating pulse; pump fixed beats instead of
        // pumpAndSettle so the animation never blocks the test.
        await tester.tap(find.text('继续'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 320));
        expect(find.text('开始录音'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }
}

class _OnboardingController extends RecorderController {
  _OnboardingController() : super(loadPersistedState: false);

  DeviceInfoModel? deviceInfo;

  @override
  DeviceInfoModel? infoForDevice(String? deviceId) => deviceInfo;

  @override
  void clearError(String message) {
    if (errorMessage != message) return;
    errorMessage = null;
    notifyListeners();
  }
}
