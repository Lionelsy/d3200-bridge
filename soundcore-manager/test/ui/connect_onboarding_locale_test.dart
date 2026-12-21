// Localized copy for the post-connect onboarding and tips carousel.
//
// Chinese stays byte-identical to the existing UI; English assertions read the
// generated localization catalog instead of hard-coding translated copy.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/widgets/connect_onboarding.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/localized_app.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final en = lookupAppLocalizations(const Locale('en'));

  _OnboardingLocaleController online() {
    final c = _OnboardingLocaleController()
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

  Future<void> pumpOnboarding(
    WidgetTester tester,
    _OnboardingLocaleController controller, {
    required AppLocale locale,
    VoidCallback? onDone,
    VoidCallback? onClose,
  }) {
    return pumpLocalized(
      tester,
      Scaffold(
        body: Center(
          child: SizedBox(
            width: 390,
            height: 760,
            child: ConnectOnboarding(
              onDone: onDone ?? () {},
              onClose: onClose,
            ),
          ),
        ),
      ),
      locale: locale,
      size: const Size(390, 844),
      theme: AppTheme.light,
      controller: controller,
    );
  }

  testWidgets('success step keeps the Chinese copy', (tester) async {
    final c = online()
      ..deviceInfo = DeviceInfoModel(battery: 30, boxBattery: 0);
    await pumpOnboarding(tester, c, locale: AppLocale.zh);

    expect(find.text('连接成功'), findsOneWidget);
    expect(find.text('30%'), findsOneWidget);
    expect(find.text('0%'), findsOneWidget);
    expect(find.text('麦克风'), findsOneWidget);
    expect(find.text('充电盒'), findsOneWidget);
    expect(find.text('继续'), findsOneWidget);
    expect(find.byTooltip('关闭引导'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('success step renders the generated English copy', (
    tester,
  ) async {
    final c = online()
      ..deviceInfo = DeviceInfoModel(
        battery: 30,
        charging: true,
        boxBattery: 0,
      );
    await pumpOnboarding(tester, c, locale: AppLocale.en);

    expect(find.text(en.onboardConnectSuccess), findsOneWidget);
    expect(find.text('30%'), findsOneWidget);
    expect(find.text('0%'), findsOneWidget);
    expect(find.text(en.deviceMicLabel), findsOneWidget);
    expect(find.text(en.deviceBoxLabel), findsOneWidget);
    expect(find.text(en.libraryContinue), findsOneWidget);
    expect(find.byTooltip(en.onboardCloseGuide), findsOneWidget);
    final bolt = tester.widget<Icon>(find.byIcon(Icons.bolt_rounded));
    expect(bolt.semanticLabel, en.commonCharging);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unread battery shows the localized placeholder', (
    tester,
  ) async {
    final c = online();
    await pumpOnboarding(tester, c, locale: AppLocale.en);

    expect(find.text(en.deviceBatteryReading), findsOneWidget);
    expect(find.text('—'), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('dropped link keeps the truthful Chinese state', (tester) async {
    final c = _OnboardingLocaleController();
    addTearDown(c.dispose);
    await pumpOnboarding(tester, c, locale: AppLocale.zh);

    expect(find.text('连接已断开'), findsOneWidget);
    expect(find.text('设备连接已断开，请关闭后重新扫描并连接。'), findsOneWidget);
    expect(find.text('关闭'), findsOneWidget);
    expect(find.text('连接成功'), findsNothing);
    expect(find.text('—'), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('dropped link renders the generated English copy', (
    tester,
  ) async {
    final c = _OnboardingLocaleController();
    addTearDown(c.dispose);
    await pumpOnboarding(tester, c, locale: AppLocale.en);

    expect(find.text(en.onboardConnectLost), findsOneWidget);
    expect(find.text(en.onboardConnectLostBody), findsOneWidget);
    expect(find.text(en.commonClose), findsOneWidget);
    expect(find.text(en.onboardConnectSuccess), findsNothing);
    expect(find.text('—'), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('tips carousel keeps the Chinese copy', (tester) async {
    var done = 0;
    final c = online();
    await pumpOnboarding(
      tester,
      c,
      locale: AppLocale.zh,
      onDone: () => done++,
    );

    await tester.tap(find.text('继续'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    expect(find.text('开始录音'), findsOneWidget);
    expect(find.text('按下按键开始录音\n再次按下即可结束'), findsOneWidget);
    expect(find.text('下一步'), findsOneWidget);
    expect(find.byTooltip('关闭引导'), findsOneWidget);

    await tester.tap(find.text('下一步'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    expect(find.text('佩戴麦克风'), findsOneWidget);
    expect(find.text('推开磁吸垫片\n夹在衣物边缘'), findsOneWidget);

    await tester.tap(find.text('下一步'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    expect(find.text('下载录音'), findsOneWidget);
    expect(find.text('在设置中开启自动传输，可下载设备上的录音'), findsOneWidget);
    expect(find.text('我知道了'), findsOneWidget);
    expect(find.text('下一步'), findsNothing);

    await tester.tap(find.text('我知道了'));
    await tester.pump();
    expect(done, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('tips carousel renders the generated English copy', (
    tester,
  ) async {
    var done = 0;
    final c = online();
    await pumpOnboarding(
      tester,
      c,
      locale: AppLocale.en,
      onDone: () => done++,
    );

    expect(find.text(en.menuStartRecording), findsNothing);
    await tester.tap(find.text(en.libraryContinue));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    expect(find.text(en.menuStartRecording), findsOneWidget);
    expect(find.text(en.onboardTipRecordBody), findsOneWidget);
    expect(find.text(en.onboardNext), findsOneWidget);
    expect(find.byTooltip(en.onboardCloseGuide), findsOneWidget);

    await tester.tap(find.text(en.onboardNext));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    expect(find.text(en.onboardTipWearTitle), findsOneWidget);
    expect(find.text(en.onboardTipWearBody), findsOneWidget);
    expect(find.text(en.onboardNext), findsOneWidget);

    await tester.tap(find.text(en.onboardNext));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    expect(find.text(en.onboardTipSyncTitle), findsOneWidget);
    expect(find.text(en.onboardTipSyncBody), findsOneWidget);
    expect(find.text(en.onboardGotIt), findsOneWidget);
    expect(find.text(en.onboardNext), findsNothing);

    await tester.tap(find.text(en.onboardGotIt));
    await tester.pump();
    expect(done, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('error details dialog keeps the Chinese copy', (tester) async {
    const error = 'BLE connection timed out';
    final c = online()..errorMessage = error;
    await pumpOnboarding(tester, c, locale: AppLocale.zh);

    expect(find.text(error), findsOneWidget);
    await tester.tap(find.text('详情'));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('连接失败详情'), findsOneWidget);
    final detail = tester.widget<SelectableText>(
      find.byKey(const ValueKey('onboarding-error-details')),
    );
    expect(detail.data, error);
    final close = find.byKey(const ValueKey('onboarding-error-details-close'));
    expect(
      find.descendant(of: close, matching: find.text('关闭')),
      findsOneWidget,
    );
    await tester.tap(close);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('error details dialog renders the generated English copy', (
    tester,
  ) async {
    const error = 'BLE connection timed out';
    final c = online()..errorMessage = error;
    await pumpOnboarding(tester, c, locale: AppLocale.en);

    expect(find.text(error), findsOneWidget);
    expect(find.text(en.commonDetails), findsOneWidget);
    await tester.tap(find.text(en.commonDetails));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text(en.onboardConnectFailedDetails), findsOneWidget);
    final detail = tester.widget<SelectableText>(
      find.byKey(const ValueKey('onboarding-error-details')),
    );
    expect(detail.data, error);
    final close = find.byKey(const ValueKey('onboarding-error-details-close'));
    expect(
      find.descendant(of: close, matching: find.text(en.commonClose)),
      findsOneWidget,
    );
    await tester.tap(close);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('dismissing the error banner keeps the localized tooltip', (
    tester,
  ) async {
    const error = 'BLE connection timed out';
    final c = online()..errorMessage = error;
    await pumpOnboarding(tester, c, locale: AppLocale.en);

    final banner = find.byType(InlineBanner);
    expect(banner, findsOneWidget);
    final dismiss = find.descendant(
      of: banner,
      matching: find.byTooltip(en.commonClose),
    );
    expect(dismiss, findsOneWidget);
    await tester.tap(dismiss);
    await tester.pumpAndSettle();
    expect(find.text(error), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

class _OnboardingLocaleController extends RecorderController {
  _OnboardingLocaleController() : super(loadPersistedState: false);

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
