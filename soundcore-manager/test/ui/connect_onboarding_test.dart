// Post-connect onboarding truthfulness.
//
// The success screen must only describe a live link: a dropped connection
// shows 连接已断开 and 「—」 batteries even when a last-known snapshot exists.

import 'package:anker_recorder/protocol/firmware_compat.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/widgets/connect_onboarding.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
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
    bool disableAnimations = false,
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
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale),
              disableAnimations: disableAnimations,
            ),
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

  testWidgets('the success step shows a short firmware hint before continuing', (
    tester,
  ) async {
    final c = online()
      ..deviceInfo = DeviceInfoModel(
        battery: 100,
        boxBattery: 100,
        firmwareVersion: '03.66',
      );
    await pumpOnboarding(tester, c);

    // The hint must be asserted before 「继续」: that tap advances the
    // AnimatedSwitcher off the success step and takes the banner with it.
    final banner = find.byKey(const ValueKey('onboarding-firmware-notice'));
    expect(banner, findsOneWidget);
    final notice = tester.widget<InlineBanner>(banner);
    expect(notice.message, '固件 03.66 可能需绑定密钥认证');
    expect(notice.maxLines, 2);
    expect(notice.liveRegion, isFalse);
    expect(tester.takeException(), isNull);

    // connected == true is what makes the slot a 「继续」 button; a dropped
    // link swaps it for 「关闭」.
    await tester.tap(find.text('继续'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320)); // AnimatedSwitcher 280
    await tester.pump();
    expect(find.text('开始录音'), findsOneWidget);
    expect(find.byKey(const ValueKey('onboarding-firmware-notice')), findsNothing);
  });

  testWidgets('an error that already names the firmware is not repeated', (
    tester,
  ) async {
    final c = online()
      ..deviceInfo = DeviceInfoModel(
        battery: 100,
        boxBattery: 100,
        firmwareVersion: '03.66',
      )
      ..errorMessage = FirmwareCompat.appendClause(
        '连接失败：设备未响应',
        FirmwareCompat.failureClause('03.66'),
      );
    await pumpOnboarding(tester, c);

    // The failure keeps its own sentence and the firmware sentence appears
    // once, not twice in two banners.
    expect(find.textContaining('连接失败：设备未响应'), findsOneWidget);
    expect(
      find.textContaining('密钥认证'),
      findsOneWidget,
      reason: 'the error clause and the hint say the same thing once',
    );

    // Clearing the failure restores the standalone hint.
    c
      ..errorMessage = null
      ..notifyListeners();
    await tester.pump();
    expect(find.byKey(const ValueKey('onboarding-firmware-notice')), findsOneWidget);
    expect(find.text('固件 03.66 可能需绑定密钥认证'), findsOneWidget);

    // A failure unrelated to the firmware keeps the hint.
    c
      ..errorMessage = '连接失败：设备未响应'
      ..notifyListeners();
    await tester.pump();
    expect(find.byKey(const ValueKey('onboarding-firmware-notice')), findsOneWidget);
    expect(find.textContaining('连接失败：设备未响应'), findsOneWidget);
    expect(find.textContaining('密钥认证'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('no firmware hint for the verified baseline', (tester) async {
    final c = online()
      ..deviceInfo = DeviceInfoModel(
        battery: 100,
        boxBattery: 100,
        firmwareVersion: '03.66',
      );
    await pumpOnboarding(tester, c);

    // Control: the page does render the hint while the firmware needs advice.
    expect(find.byKey(const ValueKey('onboarding-firmware-notice')), findsOneWidget);

    c
      ..deviceInfo = DeviceInfoModel(
        battery: 100,
        boxBattery: 100,
        firmwareVersion: '04.92',
      )
      ..notifyListeners();
    await tester.pump();

    expect(find.text('连接成功'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('onboarding-firmware-notice')),
      findsNothing,
      reason: 'the verified baseline needs no advice',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a dropped link shows no firmware hint', (tester) async {
    final c = _OnboardingController()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        isD3200: true,
      )
      ..deviceInfo = DeviceInfoModel(firmwareVersion: '03.66');
    addTearDown(c.dispose);
    await pumpOnboarding(tester, c);

    // Control: the live link does show the hint.
    expect(find.byKey(const ValueKey('onboarding-firmware-notice')), findsOneWidget);

    c
      ..connected = false
      ..lastKnownDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -60,
        isD3200: true,
      )
      ..notifyListeners();
    await tester.pump();

    expect(find.text('连接已断开'), findsOneWidget);
    // A stale persisted firmware must not be hinted on a dead link.
    expect(find.byKey(const ValueKey('onboarding-firmware-notice')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the 03.66 hint fits 320 pt at 2x', (tester) async {
    final c = online()
      ..deviceInfo = DeviceInfoModel(
        battery: 100,
        boxBattery: 100,
        firmwareVersion: '03.66',
      );
    await pumpOnboarding(
      tester,
      c,
      size: const Size(320, 740),
      scale: 2.0,
    );

    expect(find.byKey(const ValueKey('onboarding-firmware-notice')), findsOneWidget);
    expect(tester.takeException(), isNull);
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
    // The 「标记重点」 page has no backing feature in the app; it must not come
    // back as a carousel step.
    expect(find.text('标记重点'), findsNothing);
    expect(find.textContaining('双击麦克风'), findsNothing);

    for (final title in const ['佩戴麦克风', '下载录音']) {
      await tester.tap(find.text('下一步'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 320));
      expect(find.text(title), findsOneWidget);
      expect(find.text('标记重点'), findsNothing);
      expect(find.textContaining('双击麦克风'), findsNothing);
      expect(tester.takeException(), isNull);
    }
    expect(find.text('在设置中开启自动传输，可下载设备上的录音'), findsOneWidget);

    await tester.tap(find.text('我知道了'));
    await tester.pump();
    expect(done, 1);
    expect(closed, 0);
  });

  testWidgets('the mark-tip page is gone from the first-connect carousel', (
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

    // Nothing in the success step may advertise the removed page.
    expect(find.text('标记重点'), findsNothing);
    expect(find.textContaining('双击麦克风'), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('继续'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pump();
    expect(find.text('开始录音'), findsOneWidget);
    expect(find.text('标记重点'), findsNothing);
    expect(find.textContaining('双击麦克风'), findsNothing);
    expect(tester.takeException(), isNull);

    // One 下一步 now goes straight from 开始录音 to 佩戴麦克风: before the fix a
    // 「标记重点」 page sat in between.
    await tester.tap(find.text('下一步'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pump();
    expect(find.text('佩戴麦克风'), findsOneWidget);
    expect(find.text('标记重点'), findsNothing);
    expect(find.textContaining('双击麦克风'), findsNothing);
    // 2 tips + 1 finale: deleting the page also drops one page dot.
    expect(_pageDotCount(tester), 3);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('下一步'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pump();
    expect(find.text('下载录音'), findsOneWidget);
    expect(find.text('我知道了'), findsOneWidget);
    expect(find.text('下一步'), findsNothing);
    expect(find.text('标记重点'), findsNothing);
    expect(find.textContaining('双击麦克风'), findsNothing);
    expect(_pageDotCount(tester), 3);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('我知道了'));
    await tester.pump();
    expect(done, 1);
    expect(closed, 0);
  });

  testWidgets('减弱动态效果时录音键提示点保持静态', (tester) async {
    final c = online();
    await pumpOnboarding(tester, c, disableAnimations: true);
    await tester.tap(find.text('继续'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));

    final pulse = _pulseDot();
    expect(pulse, findsOneWidget);
    final before = tester.getSize(pulse);
    expect(before.width, inInclusiveRange(22, 32));
    expect(before.width, before.height);

    await tester.pump(const Duration(milliseconds: 600));
    expect(
      tester.getSize(pulse),
      before,
      reason: '减弱动态效果时提示点不得继续缩放',
    );
    expect(
      tester.binding.hasScheduledFrame,
      isFalse,
      reason: '减弱动态效果时循环动画必须停止排帧',
    );
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 5),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('允许动态效果时录音键提示点继续呼吸', (tester) async {
    final c = online();
    await pumpOnboarding(tester, c);
    await tester.tap(find.text('继续'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));

    final pulse = _pulseDot();
    expect(pulse, findsOneWidget);
    final before = tester.getSize(pulse);

    await tester.pump(const Duration(milliseconds: 600));
    expect(
      tester.getSize(pulse),
      isNot(before),
      reason: '未减弱动态效果时提示点应保持原有呼吸动画',
    );
    expect(tester.binding.hasScheduledFrame, isTrue);
    expect(tester.takeException(), isNull);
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

  testWidgets('the success step scrolls its middle at 720x560 / 2x', (
    tester,
  ) async {
    final c = online()
      ..firmwareVersionOverride = '03.66'
      ..errorMessage = List.filled(12, '连接失败：设备未响应，请靠近后重试。').join();
    await pumpOnboarding(tester, c, size: const Size(720, 560), scale: 2.0);

    expect(find.text('连接成功'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // The fixed header keeps the error and firmware hints outside the scroll.
    expect(find.textContaining('连接失败：设备未响应'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('onboarding-firmware-notice')),
      findsOneWidget,
    );

    final scroll = find.byKey(const ValueKey('onboarding-success-scroll'));
    expect(scroll, findsOneWidget);
    expect(tester.widget(scroll), isA<SingleChildScrollView>());
    expect(
      find.descendant(
        of: scroll,
        matching: find.textContaining('连接失败：设备未响应'),
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: scroll,
        matching: find.byKey(const ValueKey('onboarding-firmware-notice')),
      ),
      findsNothing,
    );

    // The battery cards and the reading hint live inside the scrollable middle.
    expect(
      find.descendant(of: scroll, matching: find.text('麦克风')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: scroll, matching: find.text('充电盒')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: scroll, matching: find.text('电量读取中…')),
      findsOneWidget,
    );

    final scrollable = find
        .descendant(of: scroll, matching: find.byType(Scrollable))
        .first;
    final state = tester.state<ScrollableState>(scrollable);
    expect(state.position.maxScrollExtent, greaterThan(0));

    final before = state.position.pixels;
    await tester.drag(scroll, const Offset(0, -120));
    await tester.pump();
    expect(state.position.pixels, greaterThan(before));
    expect(tester.takeException(), isNull);

    // The bottom action stays pinned outside the scroll area and is tappable.
    final continueButton = find.text('继续');
    expect(continueButton.hitTestable(), findsOneWidget);
    expect(find.descendant(of: scroll, matching: find.text('继续')), findsNothing);
    final box = tester.getRect(find.byType(ConnectOnboarding));
    expect(
      tester.getRect(continueButton).bottom,
      lessThanOrEqualTo(box.bottom),
    );

    await tester.tap(continueButton);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    expect(find.text('开始录音'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the success step keeps a non-scrolling layout at 390x844', (
    tester,
  ) async {
    final c = online()
      ..deviceInfo = DeviceInfoModel(battery: 30, boxBattery: 80);
    await pumpOnboarding(tester, c);

    final scroll = find.byKey(const ValueKey('onboarding-success-scroll'));
    expect(scroll, findsOneWidget);
    final scrollable = find
        .descendant(of: scroll, matching: find.byType(Scrollable))
        .first;
    final state = tester.state<ScrollableState>(scrollable);
    expect(state.position.maxScrollExtent, 0);

    expect(find.text('30%'), findsOneWidget);
    expect(find.text('80%'), findsOneWidget);
    expect(find.text('麦克风'), findsOneWidget);
    expect(find.text('充电盒'), findsOneWidget);
    expect(find.text('继续').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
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

  testWidgets('减弱动态效果时步骤切换立即完成且不再排帧', (tester) async {
    final c = online();
    await pumpOnboarding(tester, c, disableAnimations: true);

    final switcher = tester.widget<AnimatedSwitcher>(
      find.byType(AnimatedSwitcher),
    );
    expect(switcher.duration, Duration.zero);

    await tester.tap(find.text('继续'));
    await tester.pump();
    expect(
      find.text('连接成功'),
      findsNothing,
      reason: 'with reduce motion the previous step leaves on the first frame',
    );
    expect(find.text('开始录音'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Let the pointer ripple (617 ms) finish before checking the frame pump.
    await tester.pump(const Duration(milliseconds: 900));
    await tester.pump();
    expect(
      tester.binding.hasScheduledFrame,
      isFalse,
      reason: 'reduce motion must not keep scheduling frames after the switch',
    );
  });

  testWidgets('允许动态效果时步骤切换仍用 280 ms 过渡', (tester) async {
    final c = online();
    await pumpOnboarding(tester, c);

    final switcher = tester.widget<AnimatedSwitcher>(
      find.byType(AnimatedSwitcher),
    );
    expect(switcher.duration, const Duration(milliseconds: 280));

    await tester.tap(find.text('继续'));
    await tester.pump();
    expect(find.text('开始录音'), findsOneWidget);
    expect(
      find.text('连接成功'),
      findsOneWidget,
      reason: 'the outgoing step stays during the transition',
    );

    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('连接成功'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(find.text('连接成功'), findsNothing);
    expect(find.text('开始录音'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final variant in [
    (const Size(320, 740), 2.0),
    (const Size(1024, 900), 1.0),
  ]) {
    testWidgets(
      'a long error opens its full details at ${variant.$1} / ${variant.$2}x',
      (tester) async {
        final error = List.filled(20, '连接失败，请重新扫描设备后重试。').join();
        final c = online()..errorMessage = error;
        await pumpOnboarding(tester, c, size: variant.$1, scale: variant.$2);

        expect(tester.takeException(), isNull);
        final banner = find.ancestor(
          of: find.text(error),
          matching: find.byType(InlineBanner),
        );
        expect(banner, findsOneWidget);
        final bannerWidget = tester.widget<InlineBanner>(banner);
        expect(bannerWidget.maxLines, 2);
        final message = tester.widget<Text>(find.text(error));
        expect(message.maxLines, 2);
        expect(message.overflow, TextOverflow.ellipsis);
        expect(
          tester.renderObject<RenderParagraph>(find.text(error)).didExceedMaxLines,
          isTrue,
          reason: 'the banner stays capped so the details entry matters',
        );

        final details = find.text('详情');
        expect(details, findsOneWidget);
        await tester.tap(details);
        await tester.pumpAndSettle();

        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.text('连接失败详情'), findsOneWidget);
        final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
        expect(dialog.scrollable, isTrue);
        final scroll = find.byKey(
          const ValueKey('onboarding-error-details-scroll'),
        );
        expect(scroll, findsOneWidget);
        final selectable = tester.widget<SelectableText>(
          find.byKey(const ValueKey('onboarding-error-details')),
        );
        expect(selectable.data, error);
        expect(
          tester.getSize(scroll).height,
          lessThanOrEqualTo(
            variant.$1.height * AppLayout.dialogContentMaxHeightFactor + 0.5,
          ),
        );

        if (variant.$1.width <= 320) {
          final scrollable = find
              .descendant(of: scroll, matching: find.byType(Scrollable))
              .first;
          final state = tester.state<ScrollableState>(scrollable);
          expect(state.position.maxScrollExtent, greaterThan(0));
          final before = state.position.pixels;
          await tester.drag(scroll, const Offset(0, -120));
          await tester.pump();
          expect(state.position.pixels, greaterThan(before));
        }
        expect(tester.takeException(), isNull);

        await tester.tap(
          find.byKey(const ValueKey('onboarding-error-details-close')),
        );
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.text(error), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('close button tooltip is exposed and reachable by keyboard', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    var done = 0;
    var closed = 0;
    final c = online();
    await pumpOnboarding(
      tester,
      c,
      onDone: () => done++,
      onClose: () => closed++,
    );

    final close = find.byTooltip('关闭引导');
    expect(close, findsOneWidget);
    final data = tester.getSemantics(close).getSemanticsData();
    expect(data.tooltip, '关闭引导');
    expect(data.flagsCollection.isButton, isTrue);

    final primary = find.widgetWithText(TextButton, '继续');
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    final order = await _collectFocusOrder(tester, {
      'close': close,
      'primary': primary,
    });
    expect(order, ['close', 'primary']);

    await _tabTo(tester, close);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(closed, 1);
    expect(done, 0);
    expect(tester.takeException(), isNull);
    handle.dispose();
  });

  testWidgets('primary action advances through every step from the keyboard', (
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

    await _focusPrimary(tester, find.widgetWithText(TextButton, '继续'));
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pump();
    expect(find.text('开始录音'), findsOneWidget);

    await _focusPrimary(tester, find.widgetWithText(TextButton, '下一步'));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pump();
    expect(find.text('佩戴麦克风'), findsOneWidget);

    await _focusPrimary(tester, find.widgetWithText(TextButton, '下一步'));
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pump();
    expect(find.text('下载录音'), findsOneWidget);

    await _focusPrimary(tester, find.widgetWithText(FilledButton, '我知道了'));
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(done, 1);
    expect(closed, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a dropped link reads 关闭 and closes from the keyboard', (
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
      );
    addTearDown(c.dispose);
    await pumpOnboarding(
      tester,
      c,
      onDone: () => done++,
      onClose: () => closed++,
    );

    expect(find.text('继续'), findsNothing);
    final closeAction = find.widgetWithText(TextButton, '关闭');
    expect(closeAction, findsOneWidget);
    await _focusPrimary(tester, closeAction);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(closed, 1);
    expect(done, 0);
    expect(tester.takeException(), isNull);
  });
}

class _OnboardingController extends RecorderController {
  _OnboardingController() : super(loadPersistedState: false);

  DeviceInfoModel? deviceInfo;

  /// Lets a test request a firmware hint while [deviceInfo] stays null so the
  /// unread-battery state is exercised at the same time.
  String? firmwareVersionOverride;

  @override
  DeviceInfoModel? infoForDevice(String? deviceId) => deviceInfo;

  @override
  String get currentFirmwareVersion =>
      firmwareVersionOverride ?? super.currentFirmwareVersion;

  @override
  void clearError(String message) {
    if (errorMessage != message) return;
    errorMessage = null;
    notifyListeners();
  }
}

/// Counts the carousel page dots. A dot is the 6 pt high pill with a 3 pt
/// radius that `_TipStep` paints for each page (tips + finale); the pulse dot
/// uses a circular decoration and does not match. Container folds its
/// width/height arguments into a tight [BoxConstraints] (6 pt for an inactive
/// dot, 14 pt for the active one).
int _pageDotCount(WidgetTester tester) {
  return tester.widgetList<Container>(find.byType(Container)).where((
    container,
  ) {
    final constraints = container.constraints;
    final decoration = container.decoration;
    return constraints != null &&
        constraints.minHeight == 6 &&
        constraints.maxHeight == 6 &&
        constraints.minWidth == constraints.maxWidth &&
        (constraints.maxWidth == 6 || constraints.maxWidth == 14) &&
        decoration is BoxDecoration &&
        decoration.borderRadius == BorderRadius.circular(3);
  }).length;
}

/// The breathing record-button hint: a 22–32 pt circle with a 2.5 pt border.
Finder _pulseDot() => find.byWidgetPredicate((widget) {
  if (widget is! Container) return false;
  final decoration = widget.decoration;
  final constraints = widget.constraints;
  return decoration is BoxDecoration &&
      decoration.shape == BoxShape.circle &&
      decoration.border != null &&
      constraints != null &&
      constraints.isTight &&
      constraints.minWidth >= 22 &&
      constraints.minWidth <= 32;
});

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

Future<void> _tabTo(WidgetTester tester, Finder target, {int max = 40}) async {
  for (var i = 0; i < max; i++) {
    if (_focusWithin(target)) return;
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
  }
  fail('focus never reached $target within $max Tab presses');
}

Future<void> _focusPrimary(WidgetTester tester, Finder target) async {
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pump();
  await _tabTo(tester, target);
  expect(_focusWithin(target), isTrue);
}

Future<List<String>> _collectFocusOrder(
  WidgetTester tester,
  Map<String, Finder> targets, {
  int max = 30,
}) async {
  final seen = <String>[];
  for (var i = 0; i < max && seen.length < targets.length; i++) {
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    for (final entry in targets.entries) {
      if (!seen.contains(entry.key) && _focusWithin(entry.value)) {
        seen.add(entry.key);
      }
    }
  }
  return seen;
}
