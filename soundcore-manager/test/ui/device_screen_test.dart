// Device tab state presentation.
//
// The page consumes only controller getters; these widget tests pin the
// identity/battery ownership rules, the unknown-take guard surface, the
// finalizing locks and the offline states. No BLE link, socket or device is
// involved: a controller subclass exposes the getters the page reads.

import 'dart:async';

import 'package:anker_recorder/ble/ble_error_text.dart';
import 'package:anker_recorder/protocol/firmware_compat.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/device_screen.dart';
import 'package:anker_recorder/ui/widgets/app_page_scaffold.dart';
import 'package:anker_recorder/ui/widgets/scan_sheet.dart';
import 'package:anker_recorder/ui/widgets/section_group.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../support/device_take_authority.dart';
import '../support/fake_ble_service_base.dart';
import '../support/notification_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installNotificationIsolation();
  });
  tearDown(clearNotificationIsolation);

  Future<void> pumpDevice(
    WidgetTester tester,
    RecorderController controller, {
    Size size = const Size(390, 1600),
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
          home: const DeviceScreen(),
        ),
      ),
    );
    await tester.pump();
  }

  AccentButton accent(WidgetTester tester, String label) =>
      tester.widget<AccentButton>(
        find.ancestor(
          of: find.text(label),
          matching: find.byType(AccentButton),
        ),
      );

  Finder appBarIcon(IconData icon) =>
      find.descendant(of: find.byType(AppBar), matching: find.byIcon(icon));

  IconButton iconButtonOf(WidgetTester tester, Finder icon) =>
      tester.widget<IconButton>(
        find.ancestor(of: icon, matching: find.byType(IconButton)),
      );

  _ScreenController online() {
    final c = _ScreenController()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        productCode: 'D3200',
        macAddress: 'AA:BB:CC:DD:EE:FF',
        isD3200: true,
      );
    addTearDown(c.dispose);
    return c;
  }

  /// Whether keyboard focus currently sits on [finder] or inside it.
  bool focusWithin(Finder finder) {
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

  Future<void> tabTo(WidgetTester tester, Finder target, {int max = 40}) async {
    for (var i = 0; i < max; i++) {
      if (focusWithin(target)) return;
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
  }

  Future<List<String>> collectFocusOrder(
    WidgetTester tester,
    Map<String, Finder> targets, {
    int max = 60,
  }) async {
    final seen = <String>[];
    for (var i = 0; i < max && seen.length < targets.length; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      for (final entry in targets.entries) {
        if (!seen.contains(entry.key) && focusWithin(entry.value)) {
          seen.add(entry.key);
        }
      }
    }
    return seen;
  }

  Finder listScrollable() => find.descendant(
    of: find.byType(ListView),
    matching: find.byType(Scrollable),
  );

  Future<void> revealInList(WidgetTester tester, Finder target) async {
    await tester.scrollUntilVisible(
      target,
      240,
      scrollable: listScrollable(),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('connected identity and batteries come from the linked device', (
    tester,
  ) async {
    final c = online()
      ..deviceInfo = DeviceInfoModel(
        battery: 40,
        charging: true,
        boxBattery: 0,
        serialNumber: 'SN-A-001',
        firmwareVersion: '04.92',
        totalMemoryKb: 8388608,
        freeMemoryKb: 8388608 - 1258291,
      );
    await pumpDevice(tester, c);

    expect(find.text('soundcore Work'), findsOneWidget);
    expect(find.text('D3200'), findsOneWidget); // product row
    expect(find.text('SN-A-001'), findsOneWidget);
    expect(find.text('04.92'), findsOneWidget);
    expect(find.text('1.2 GB / 8 GB'), findsOneWidget);
    expect(find.text('40%'), findsOneWidget);
    expect(find.text('0%'), findsOneWidget);
    expect(find.text('充电中'), findsOneWidget);
    expect(find.text('电量读取中…'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a missing battery snapshot renders 「—」, never a fake 0%', (
    tester,
  ) async {
    final c = online();
    await pumpDevice(tester, c);

    final rings = tester
        .widgetList<BatteryRing>(find.byType(BatteryRing))
        .toList();
    expect(rings, hasLength(2));
    expect(rings.every((ring) => ring.percent == null), isTrue);
    expect(find.text('电量读取中…'), findsOneWidget);
    expect(find.text('0%'), findsNothing);
    expect(find.text('—'), findsWidgets);

    // A later snapshot with a true 0% mic reading must be shown as 0%.
    c.deviceInfo = DeviceInfoModel(battery: 0, boxBattery: null);
    c.notifyListeners();
    await tester.pump();
    expect(find.text('0%'), findsOneWidget);
    expect(find.text('电量读取中…'), findsNothing);
    final updated = tester
        .widgetList<BatteryRing>(find.byType(BatteryRing))
        .toList();
    expect(updated.first.percent, 0);
    expect(updated.last.percent, isNull);
  });

  testWidgets('a packet owned by another device never shows its identity', (
    tester,
  ) async {
    final c = online()
      // The freshest packet belongs to a device we are not linked to.
      ..deviceInfo = DeviceInfoModel(
        battery: 90,
        serialNumber: 'SN-B-OTHER',
        firmwareVersion: '99.99',
      )
      ..deviceInfoOwner = 'B';
    await pumpDevice(tester, c);

    expect(find.text('90%'), findsNothing);
    expect(find.text('SN-B-OTHER'), findsNothing);
    expect(find.text('99.99'), findsNothing);
    expect(find.text('电量读取中…'), findsOneWidget);
    final rings = tester
        .widgetList<BatteryRing>(find.byType(BatteryRing))
        .toList();
    expect(rings.every((ring) => ring.percent == null), isTrue);
  });

  testWidgets('unknown take explains the probe and keeps start/stop enabled', (
    tester,
  ) async {
    final c = online()
      ..unknownTake = true
      ..startEnabled = true
      ..stopEnabled = true;
    await pumpDevice(tester, c);

    expect(
      find.text('录音状态待确认；点「开始录音」会先检查设备是否仍在录音，或点「结束录音」收尾。'),
      findsOneWidget,
    );
    expect(accent(tester, '开始录音').onPressed, isNotNull);
    expect(accent(tester, '暂停').onPressed, isNull);
    expect(
      tester
          .widget<AccentButton>(
            find.byKey(const ValueKey('stop-recording-device')),
          )
          .onPressed,
      isNotNull,
    );
    // Disconnecting would leave the device take unresolved.
    expect(
      iconButtonOf(tester, appBarIcon(Icons.link_off_rounded)).onPressed,
      isNull,
    );
    expect(find.byTooltip('设备可能仍在录音，请先结束录音'), findsOneWidget);
    // Binding also refuses a take the device may still hold; the tooltip says
    // why instead of leaving a dead button.
    expect(accent(tester, '绑定').onPressed, isNull);
    expect(find.byTooltip('录音状态待确认，请先结束录音再绑定或解绑'), findsOneWidget);
    expect(accent(tester, '解绑').onPressed, isNull);

    await tester.tap(find.text('开始录音'));
    await tester.tap(find.byKey(const ValueKey('stop-recording-device')));
    expect(c.startCalls, 1);
    expect(c.stopCalls, 1);

    c
      ..unknownTake = false
      ..notifyListeners();
    await tester.pump();
    expect(find.textContaining('录音状态待确认；点「开始录音」'), findsNothing);
    expect(find.byTooltip('断开连接'), findsOneWidget);
    // An unbound idle device can be bound again once the take is resolved.
    expect(accent(tester, '绑定').onPressed, isNotNull);
  });

  testWidgets('a queued start turns the stop button into a cancel entry', (
    tester,
  ) async {
    final c = online()
      ..queued = true
      ..startEnabled = true
      ..stopEnabled = true;
    await pumpDevice(tester, c);

    final stop = find.byKey(const ValueKey('stop-recording-device'));
    expect(
      find.descendant(of: stop, matching: find.text('取消自动开始')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: stop, matching: find.text('结束录音')),
      findsNothing,
    );
    expect(tester.widget<AccentButton>(stop).onPressed, isNotNull);

    await tester.tap(stop);
    expect(c.stopCalls, 1);
    expect(c.startCalls, 0);
  });

  testWidgets(
    'finalizing + queued + busy keeps the queue entry and one busy reason',
    (tester) async {
      final c = online()
        ..bound = true
        ..queued = true
        ..startEnabled = false
        ..stopEnabled = false
        ..phase = AppPhase.busy;
      await pumpDevice(tester, c);

      // The queued start still owns the stop slot; the page does not invent a
      // second 「正在保存」 line while busy.
      final stop = find.byKey(const ValueKey('stop-recording-device'));
      expect(
        find.descendant(of: stop, matching: find.text('取消自动开始')),
        findsOneWidget,
      );
      expect(find.text('正在保存'), findsNothing);
      expect(find.textContaining('请稍候'), findsNothing);
      // Busy is explained once per disabled control: the refresh action and
      // the pairing guard share the same sentence, but each is scoped to its
      // own button instead of one generic tooltip on the page.
      expect(find.byTooltip('正在处理设备指令，请稍候'), findsNWidgets(2));
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.byTooltip('正在处理设备指令，请稍候'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('device-pairing-section')),
          matching: find.byTooltip('正在处理设备指令，请稍候'),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a cancelled queued start leaves a dismissible notice', (
    tester,
  ) async {
    final c = online()
      ..queued = false
      ..cancelNotice = true;
    await pumpDevice(tester, c);

    final banner = find.byKey(const ValueKey('device-start-cancel-notice'));
    expect(banner, findsOneWidget);
    expect(
      find.descendant(of: banner, matching: find.text('已取消自动开始')),
      findsOneWidget,
    );

    await tester.tap(
      find.descendant(of: banner, matching: find.byTooltip('关闭')),
    );
    expect(c.clearStartCancelCalls, 1);
    await tester.pump();
    expect(banner, findsNothing);
  });

  testWidgets('unknown take disables unbind for a bound device until resolved', (
    tester,
  ) async {
    final c = online()
      ..bound = true
      ..unknownTake = true;
    await pumpDevice(tester, c);

    expect(accent(tester, '解绑').onPressed, isNull);
    expect(find.byTooltip('录音状态待确认，请先结束录音再绑定或解绑'), findsOneWidget);
    // The bind side is already consumed by `bound`; its tooltip stays truthful.
    expect(find.byTooltip('当前设备已绑定'), findsOneWidget);

    c
      ..unknownTake = false
      ..notifyListeners();
    await tester.pump();
    expect(accent(tester, '解绑').onPressed, isNotNull);
    expect(find.byTooltip('录音状态待确认，请先结束录音再绑定或解绑'), findsNothing);
  });

  testWidgets('a real dropped take disables bind and unbind until resolved', (
    tester,
  ) async {
    final ble = _DropBle();
    addTearDown(ble.dispose);
    final c =
        RecorderController(
            loadPersistedState: false,
            ble: ble,
            deviceStartProbeTimeout: const Duration(milliseconds: 40),
          )
          ..encryptReady = true
          ..connected = true
          ..bound = true;
    addTearDown(c.dispose);
    final device = ScannedDevice(
      id: 'A',
      name: 'soundcore Work',
      rssi: -40,
      productCode: 'D3200',
      isD3200: true,
    );
    c
      ..activeDevice = device
      ..lastKnownDevice = device;

    await tester.runAsync(() async {
      await c.startRecord();
      expect(c.recording, isTrue);
      ble.emitConnection(false);
      await _until(() => !c.connected, reason: 'the live take dropped');
      expect(c.deviceTakeMayBeOpen, isTrue);

      ble.connectedFlag = true;
      ble.emitConnection(true);
      await _until(() => c.connected, reason: 'back online with the take open');
    });

    await pumpDevice(tester, c);
    expect(accent(tester, '解绑').onPressed, isNull);
    expect(find.byTooltip('录音状态待确认，请先结束录音再绑定或解绑'), findsOneWidget);

    // A fresh device_info proving "not recording" resolves the take. This is
    // the same probe the start flow uses; the page must not stay disabled.
    await tester.runAsync(() async {
      ble.emitDeviceInfo(false, rxSeq: 1);
      await _until(() => !c.deviceTakeMayBeOpen, reason: 'probe cleared');
    });
    await tester.pump();
    expect(accent(tester, '解绑').onPressed, isNotNull);
  });

  testWidgets('a take started behind the unbind dialog rejects at the action', (
    tester,
  ) async {
    final ble = _DropBle();
    addTearDown(ble.dispose);
    final c =
        RecorderController(
            loadPersistedState: false,
            ble: ble,
            deviceStartProbeTimeout: const Duration(milliseconds: 40),
          )
          ..encryptReady = true
          ..connected = true
          ..bound = true;
    addTearDown(c.dispose);

    await pumpDevice(tester, c);
    await tester.tap(find.text('解绑'));
    await tester.pumpAndSettle();
    expect(find.text('确认解绑？'), findsOneWidget);

    // The take begins while the confirmation dialog is still open. The real
    // probe/wire flow needs the real event loop, not the widget fake clock.
    await tester.runAsync(() => c.startRecord());
    expect(c.recording, isTrue);
    await tester.pump();

    await tester.tap(find.widgetWithText(TextButton, '解绑'));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.text('录音中不能绑定或解绑，请先结束录音'), findsOneWidget);
    expect(ble.bindFrames, isEmpty, reason: 'no unbind frame may go out');
  });

  testWidgets('finalizing locks start, reset, refresh and sync until settled', (
    tester,
  ) async {
    final c = online()
      ..startEnabled = false
      ..pauseEnabled = false
      ..stopEnabled = false
      ..resetEnabled = false
      ..phase = AppPhase.busy;
    await pumpDevice(tester, c);

    expect(accent(tester, '开始录音').onPressed, isNull);
    expect(accent(tester, '暂停').onPressed, isNull);
    expect(accent(tester, '恢复出厂设置').onPressed, isNull);
    expect(accent(tester, '同步设备时钟').onPressed, isNull);
    expect(
      iconButtonOf(tester, appBarIcon(Icons.refresh_rounded)).onPressed,
      isNull,
    );
    // No stale "recording" label is invented while the take saves.
    expect(find.text('录音中…'), findsNothing);
    expect(find.text('已暂停'), findsNothing);

    c
      ..startEnabled = true
      ..resetEnabled = true
      ..phase = AppPhase.ready
      ..notifyListeners();
    await tester.pump();
    expect(accent(tester, '开始录音').onPressed, isNotNull);
    expect(accent(tester, '恢复出厂设置').onPressed, isNotNull);
    expect(
      iconButtonOf(tester, appBarIcon(Icons.refresh_rounded)).onPressed,
      isNotNull,
    );
    expect(accent(tester, '同步设备时钟').onPressed, isNotNull);
  });

  testWidgets('reset warns about device recordings and re-checks the gate', (
    tester,
  ) async {
    final c = online();
    await pumpDevice(tester, c);

    await tester.tap(find.text('恢复出厂设置'));
    await tester.pumpAndSettle();
    expect(find.text('确定恢复出厂设置？'), findsOneWidget);
    // The protocol literals stay out of user-facing copy.
    expect(find.textContaining('0x01'), findsNothing);
    expect(find.textContaining('0xB8'), findsNothing);
    // Two paragraphs: what is sent, then what is not backed up. The second one
    // points at the real download entry (「录音库」的设备端) instead of an
    // 「导出」 action this app does not have.
    expect(find.text('将发送重置指令，设备将恢复默认设置。'), findsOneWidget);
    expect(find.text('本操作不会自动备份设备端录音，请先在「录音库」的设备端下载需要保留的录音。'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(c.resetCalls, 0);

    // The take may start while the dialog is open: the callback re-checks.
    await tester.tap(find.text('恢复出厂设置'));
    await tester.pumpAndSettle();
    c
      ..resetEnabled = false
      ..notifyListeners();
    await tester.pump();
    await tester.tap(find.text('确认恢复出厂设置'));
    await tester.pumpAndSettle();
    expect(c.resetCalls, 0);
    expect(find.text('确定恢复出厂设置？'), findsNothing);

    c
      ..resetEnabled = true
      ..notifyListeners();
    await tester.pump();
    await tester.tap(find.text('恢复出厂设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认恢复出厂设置'));
    await tester.pumpAndSettle();
    expect(c.resetCalls, 1);
  });

  testWidgets('unbind confirmation is scrollable and fits 720x560 at 2x', (
    tester,
  ) async {
    final c = online()..bound = true;
    await pumpDevice(tester, c, size: const Size(720, 560), scale: 2.0);
    await revealInList(tester, find.text('解绑'));

    await tester.tap(find.text('解绑'));
    await tester.pumpAndSettle();

    expect(find.text('确认解绑？'), findsOneWidget);
    final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
    expect(dialog.scrollable, isTrue);
    final scroll = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(SingleChildScrollView),
    );
    expect(scroll, findsOneWidget);
    expect(tester.takeException(), isNull);

    final cancel = find.widgetWithText(TextButton, '取消');
    final confirm = find.widgetWithText(TextButton, '解绑');
    expect(cancel.hitTestable(), findsOneWidget);
    expect(confirm.hitTestable(), findsOneWidget);
    expect(tester.getRect(confirm).bottom, lessThan(560));

    await tester.drag(scroll, const Offset(0, -120));
    await tester.pump();
    expect(tester.takeException(), isNull);

    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(c.unbindCalls, 0);

    await tester.tap(find.text('解绑'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<AlertDialog>(find.byType(AlertDialog)).scrollable,
      isTrue,
    );
    await tester.tap(find.widgetWithText(TextButton, '解绑'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(c.unbindCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('reset confirmation stays scrollable at 720x560 / 2x', (
    tester,
  ) async {
    final c = online();
    await pumpDevice(tester, c, size: const Size(720, 560), scale: 2.0);
    await revealInList(tester, find.text('恢复出厂设置'));

    await tester.tap(find.text('恢复出厂设置'));
    await tester.pumpAndSettle();

    expect(find.text('确定恢复出厂设置？'), findsOneWidget);
    final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
    expect(dialog.scrollable, isTrue);
    final scroll = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(SingleChildScrollView),
    );
    expect(scroll, findsOneWidget);
    expect(tester.takeException(), isNull);

    for (final label in const ['取消', '确认恢复出厂设置']) {
      final action = find.widgetWithText(TextButton, label);
      expect(action, findsOneWidget);
      expect(action.hitTestable(), findsOneWidget);
      expect(tester.getRect(action).bottom, lessThan(560));
    }

    await tester.drag(scroll, const Offset(0, -120));
    await tester.pump();
    expect(tester.takeException(), isNull);

    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(c.resetCalls, 0);
  });

  testWidgets('reset confirmation after the page unmounts sends nothing', (
    tester,
  ) async {
    final c = online();
    final visible = ValueNotifier<bool>(true);
    addTearDown(visible.dispose);
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: c,
        child: MaterialApp(
          theme: AppTheme.light,
          home: ValueListenableBuilder<bool>(
            valueListenable: visible,
            builder: (context, show, _) => show
                ? const DeviceScreen()
                : const Scaffold(body: Center(child: Text('页面已关闭'))),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('恢复出厂设置'));
    await tester.pumpAndSettle();
    expect(find.text('确定恢复出厂设置？'), findsOneWidget);

    // The page is removed while the dialog stays on the navigator.
    visible.value = false;
    await tester.pump();
    expect(find.byType(DeviceScreen), findsNothing);
    expect(find.text('确定恢复出厂设置？'), findsOneWidget);

    await tester.tap(find.text('确认恢复出厂设置'));
    await tester.pumpAndSettle();
    expect(find.text('确定恢复出厂设置？'), findsNothing);
    expect(c.resetCalls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unbind confirmation after the page unmounts sends nothing', (
    tester,
  ) async {
    final c = online()..bound = true;
    final visible = ValueNotifier<bool>(true);
    addTearDown(visible.dispose);
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: c,
        child: MaterialApp(
          theme: AppTheme.light,
          home: ValueListenableBuilder<bool>(
            valueListenable: visible,
            builder: (context, show, _) => show
                ? const DeviceScreen()
                : const Scaffold(body: Center(child: Text('页面已关闭'))),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('解绑'));
    await tester.pumpAndSettle();
    expect(find.text('确认解绑？'), findsOneWidget);

    visible.value = false;
    await tester.pump();
    expect(find.byType(DeviceScreen), findsNothing);
    expect(find.text('确认解绑？'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, '解绑'));
    await tester.pumpAndSettle();
    expect(find.text('确认解绑？'), findsNothing);
    expect(c.unbindCalls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a disconnect behind the unbind dialog blocks the action', (
    tester,
  ) async {
    final c = online()..bound = true;
    await pumpDevice(tester, c);

    await tester.tap(find.text('解绑'));
    await tester.pumpAndSettle();
    expect(find.text('确认解绑？'), findsOneWidget);

    c
      ..connected = false
      ..notifyListeners();
    await tester.pump();
    expect(find.text('确认解绑？'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, '解绑'));
    await tester.pumpAndSettle();

    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.text('请先连接设备'), findsOneWidget);
    expect(c.unbindCalls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('scoped reset/sync feedback renders and dismisses', (
    tester,
  ) async {
    final c = online()
      ..actionMessage = '恢复出厂指令已发送，等待设备重启'
      ..actionFailed = false;
    await pumpDevice(tester, c);

    expect(find.text('恢复出厂指令已发送，等待设备重启'), findsOneWidget);
    expect(find.byIcon(Icons.check_circle_outline_rounded), findsOneWidget);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pump();
    expect(c.clearActionCalls, 1);
    expect(find.text('恢复出厂指令已发送，等待设备重启'), findsNothing);

    c
      ..actionMessage = '设备未确认同步'
      ..actionFailed = true
      ..notifyListeners();
    await tester.pump();
    expect(find.text('设备未确认同步'), findsOneWidget);
    expect(find.byIcon(Icons.error_outline_rounded), findsOneWidget);

    c
      ..errorMessage = '绑定指令发送失败'
      ..notifyListeners();
    await tester.pump();
    expect(find.text('绑定指令发送失败'), findsOneWidget);
    final errorBanner = find.ancestor(
      of: find.text('绑定指令发送失败'),
      matching: find.byType(InlineBanner),
    );
    await tester.tap(
      find.descendant(of: errorBanner, matching: find.byTooltip('关闭')),
    );
    await tester.pump();
    expect(c.clearedErrors, ['绑定指令发送失败']);
    expect(find.text('绑定指令发送失败'), findsNothing);
  });

  testWidgets(
    'a mapped BLE failure renders as one sentence, never the raw exception',
    (tester) async {
      final c = online()
        ..errorMessage = bleErrorText(
          PlatformException(
            code: 'gatt-133',
            message: 'write failed',
            details: 'Error Domain=CBATTErrorDomain Code=3',
          ),
        );
      await pumpDevice(tester, c);

      expect(find.text('设备通信中断，请重新连接'), findsOneWidget);
      expect(find.textContaining('PlatformException'), findsNothing);
      expect(find.textContaining('CBATTErrorDomain'), findsNothing);
      expect(find.textContaining('Code='), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a 03.66 device shows the passive firmware notice', (
    tester,
  ) async {
    final c = online()..deviceInfo = DeviceInfoModel(firmwareVersion: '03.66');
    await pumpDevice(tester, c);

    final banner = find.byKey(const ValueKey('device-firmware-notice'));
    expect(banner, findsOneWidget);
    final notice = tester.widget<InlineBanner>(banner);
    expect(notice.message, contains('03.66'));
    expect(notice.message, contains('0B/8B'));
    // Passive: announced by no live region and never dismissible.
    expect(notice.liveRegion, isFalse);
    expect(notice.onDismiss, isNull);
    // The page scrolls, so the whole explanation stays readable.
    expect(notice.maxLines, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a 04.93 device shows the newer-than-verified notice', (
    tester,
  ) async {
    final c = online()..deviceInfo = DeviceInfoModel(firmwareVersion: '04.93');
    await pumpDevice(tester, c);

    final banner = find.byKey(const ValueKey('device-firmware-notice'));
    expect(banner, findsOneWidget);
    final notice = tester.widget<InlineBanner>(banner);
    expect(notice.message, contains('04.93'));
    // The copy names the verified baseline it is being compared against.
    expect(notice.message, contains('04.92'));
    expect(notice.maxLines, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an error that already names the firmware is not repeated', (
    tester,
  ) async {
    final c = online()
      ..deviceInfo = DeviceInfoModel(firmwareVersion: '03.66')
      ..errorMessage = FirmwareCompat.appendClause(
        '绑定失败，请重新连接后重试',
        FirmwareCompat.failureClause('03.66'),
      );
    await pumpDevice(tester, c);

    // The failure keeps its own sentence; the firmware advice appears once
    // even though the error clause and the passive banner say the same thing.
    expect(find.textContaining('绑定失败，请重新连接后重试'), findsOneWidget);
    expect(
      find.textContaining('密钥认证'),
      findsOneWidget,
      reason: 'the same firmware advice must not be stacked twice',
    );

    // Dropping the failure brings the passive banner back: the dedupe did
    // not remove the firmware explanation itself.
    c
      ..errorMessage = null
      ..notifyListeners();
    await tester.pump();
    expect(find.byKey(const ValueKey('device-firmware-notice')), findsOneWidget);
    expect(find.textContaining('密钥认证'), findsOneWidget);

    // A failure unrelated to the firmware must not hide that explanation.
    c
      ..errorMessage = '绑定失败，请重新连接后重试'
      ..notifyListeners();
    await tester.pump();
    expect(find.byKey(const ValueKey('device-firmware-notice')), findsOneWidget);
    expect(find.textContaining('绑定失败，请重新连接后重试'), findsOneWidget);
    expect(find.textContaining('密钥认证'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the offline firmware notice is not repeated by an error', (
    tester,
  ) async {
    final c = _ScreenController()
      ..connected = false
      ..lastKnownDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -60,
        isD3200: true,
      )
      ..deviceInfo = DeviceInfoModel(firmwareVersion: '03.66')
      ..errorMessage = FirmwareCompat.appendClause(
        '绑定失败，请重新连接后重试',
        FirmwareCompat.failureClause('03.66'),
      );
    addTearDown(c.dispose);
    await pumpDevice(tester, c, size: const Size(390, 900));

    expect(find.textContaining('绑定失败，请重新连接后重试'), findsOneWidget);
    expect(
      find.textContaining('密钥认证'),
      findsOneWidget,
      reason: 'the offline page shows the same firmware advice once',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('the firmware notice is owner-scoped', (tester) async {
    final c = online()
      // 99.99 is newer-than-verified, so any read that skips the owner rule
      // would render a notice for a device this link does not talk to.
      ..deviceInfo = DeviceInfoModel(firmwareVersion: '99.99');
    await pumpDevice(tester, c);

    // Control: the same version on the linked device does render the notice,
    // so its absence below is an ownership decision, not a missing feature.
    expect(find.byKey(const ValueKey('device-firmware-notice')), findsOneWidget);

    // The freshest packet belongs to a device we are not linked to.
    c
      ..deviceInfoOwner = 'B'
      ..notifyListeners();
    await tester.pump();

    expect(find.byKey(const ValueKey('device-firmware-notice')), findsNothing);
    expect(find.text('99.99'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the offline device page shows the firmware notice', (
    tester,
  ) async {
    final c = _ScreenController()
      ..connected = false
      ..lastKnownDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -60,
        isD3200: true,
      )
      ..deviceInfo = DeviceInfoModel(firmwareVersion: '03.66');
    addTearDown(c.dispose);
    await pumpDevice(tester, c, size: const Size(390, 900));

    // The offline layout has no firmware InfoRow; this banner is its only
    // firmware surface.
    expect(find.byKey(const ValueKey('device-firmware-notice')), findsOneWidget);
    expect(find.textContaining('0B/8B'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the 03.66 notice fits 320 pt at 2x', (tester) async {
    final c = online()
      ..deviceInfo = DeviceInfoModel(
        battery: 40,
        boxBattery: 20,
        firmwareVersion: '03.66',
      );
    await pumpDevice(tester, c, size: const Size(320, 740), scale: 2.0);

    final banner = find.byKey(const ValueKey('device-firmware-notice'));
    expect(banner, findsOneWidget);
    expect(tester.widget<InlineBanner>(banner).maxLines, isNull);
    expect(tester.takeException(), isNull);
    for (var i = 0; i < 3; i++) {
      await tester.drag(find.byType(ListView), const Offset(0, -600));
      await tester.pump();
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('scoped reset/sync feedback stays visible after scrolling', (
    tester,
  ) async {
    final c = online();
    await pumpDevice(tester, c, size: const Size(390, 720));

    // The result arrives while the user is at the bottom of the page. It must
    // remain visible rather than sitting in the ListView's first item.
    await tester.drag(find.byType(ListView), const Offset(0, -800));
    await tester.pumpAndSettle();

    c
      ..actionMessage = '设备已重置'
      ..actionFailed = false
      ..notifyListeners();
    await tester.pump();

    expect(find.text('设备已重置').hitTestable(), findsOneWidget);
    expect(
      find.byIcon(Icons.check_circle_outline_rounded).hitTestable(),
      findsOneWidget,
    );
  });

  testWidgets('offline page distinguishes idle, scanning and connecting', (
    tester,
  ) async {
    final c = _ScreenController()..connected = false;
    addTearDown(c.dispose);
    await pumpDevice(tester, c, size: const Size(390, 900));

    expect(find.text('尚未连接设备'), findsOneWidget);
    expect(find.text('扫描附近的 soundcore Work（D3200）并连接。'), findsOneWidget);
    expect(accent(tester, '扫描设备').onPressed, isNotNull);
    expect(find.byKey(const ValueKey('device-offline-reconnect')), findsNothing);
    expect(find.byTooltip('重新连接已绑定设备'), findsNothing);
    expect(c.scanCalls, 0, reason: '挂载离线空态不得自动发起扫描');
    // The empty state's only action is the large primary control, flush with
    // the content column (24 pt page padding on both sides).
    final scanButton = find.widgetWithText(AccentButton, '扫描设备');
    expect(tester.getSize(scanButton).height, AppLayout.controlLg);
    expect(tester.getRect(scanButton).right, closeTo(390 - AppSpacing.xl, 0.5));

    c
      ..phase = AppPhase.connecting
      ..notifyListeners();
    await tester.pump();
    expect(find.text('正在连接设备…'), findsOneWidget);
    expect(accent(tester, '扫描设备').onPressed, isNull);

    c
      ..phase = AppPhase.scanning
      ..notifyListeners();
    await tester.pump();
    expect(find.text('正在扫描附近设备…'), findsOneWidget);
    // The empty-state button stays live while scanning: the sheet it opens is
    // the scan-results surface.
    expect(accent(tester, '扫描设备').onPressed, isNotNull);

    c
      ..phase = AppPhase.idle
      ..notifyListeners();
    await tester.pump();
    c.scanCalls = 0;
    await tester.tap(find.text('扫描设备'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(c.scanCalls, greaterThanOrEqualTo(1));
    expect(find.byType(ScanDevicesSheet), findsOneWidget);
  });

  testWidgets('offline remembered device keeps name, bound pill and feedback', (
    tester,
  ) async {
    final c = _ScreenController()..connected = false;
    addTearDown(c.dispose);
    c
      ..activeDevice = null
      ..lastKnownDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -60,
        macAddress: 'AA:BB:CC:DD:EE:FF',
        isD3200: true,
      )
      ..bound = true
      ..actionMessage = '恢复出厂指令已发送，等待设备重启'
      ..actionFailed = false;
    await pumpDevice(tester, c, size: const Size(390, 900));

    expect(c.scanCalls, 0, reason: '挂载离线页不得自动发起扫描');
    expect(find.text('soundcore Work'), findsOneWidget);
    expect(find.text('已绑定'), findsWidgets);
    expect(find.text('AA:BB:CC:DD:EE:FF'), findsOneWidget);
    expect(find.text('设备已断开。点下方按钮扫描并重新连接。'), findsOneWidget);
    final reconnect = find.byKey(const ValueKey('device-offline-reconnect'));
    expect(reconnect, findsOneWidget);
    expect(accent(tester, '重新连接已绑定设备').onPressed, isNotNull);
    expect(
      tester.widget<AccentButton>(reconnect).tooltip,
      '重新连接已绑定设备',
    );
    expect(find.byTooltip('重新连接已绑定设备'), findsOneWidget);
    expect(find.text('扫描并连接'), findsNothing);
    // A reset that succeeded right before the expected reboot drop survives.
    expect(find.text('恢复出厂指令已发送，等待设备重启'), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is Semantics && widget.properties.label == '设备离线，蓝牙连接已断开',
      ),
      findsOneWidget,
      reason: 'the product image has a semantics label',
    );
    expect(find.byIcon(Icons.bluetooth_disabled_rounded), findsOneWidget);

    c
      ..phase = AppPhase.connecting
      ..notifyListeners();
    await tester.pump();
    expect(find.text('正在连接设备…'), findsOneWidget);
    expect(accent(tester, '正在连接…').onPressed, isNull);

    c
      ..phase = AppPhase.scanning
      ..notifyListeners();
    await tester.pump();
    expect(find.text('正在扫描附近设备…'), findsOneWidget);
    expect(accent(tester, '正在扫描…').onPressed, isNotNull);
  });

  testWidgets('offline remembered unbound device keeps the generic scan label', (
    tester,
  ) async {
    final c = _ScreenController()
      ..connected = false
      ..activeDevice = null
      ..lastKnownDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -60,
        macAddress: 'AA:BB:CC:DD:EE:FF',
        isD3200: true,
      )
      ..bound = false;
    addTearDown(c.dispose);
    await pumpDevice(tester, c, size: const Size(390, 900));

    expect(find.text('扫描并连接'), findsOneWidget);
    expect(accent(tester, '扫描并连接').onPressed, isNotNull);
    expect(find.byKey(const ValueKey('device-offline-reconnect')), findsNothing);
    expect(find.byTooltip('重新连接已绑定设备'), findsNothing);
    expect(c.scanCalls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('offline bound state without a remembered device uses the reconnect entry', (
    tester,
  ) async {
    final c = _ScreenController()
      ..connected = false
      ..activeDevice = null
      ..lastKnownDevice = null
      ..bound = true;
    addTearDown(c.dispose);
    await pumpDevice(tester, c, size: const Size(390, 900));

    expect(c.scanCalls, 0, reason: '挂载离线页不得自动发起扫描');
    expect(find.text('尚未连接设备'), findsOneWidget);
    final reconnect = find.byKey(const ValueKey('device-offline-reconnect'));
    expect(reconnect, findsOneWidget);
    expect(find.widgetWithText(AccentButton, '重新连接已绑定设备'), findsOneWidget);
    expect(find.byTooltip('重新连接已绑定设备'), findsOneWidget);
    expect(tester.widget<AccentButton>(reconnect).onPressed, isNotNull);

    await tester.tap(reconnect);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(c.scanCalls, greaterThanOrEqualTo(1));
    expect(find.byType(ScanDevicesSheet), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('offline bound device opens the shared scan sheet on demand only', (
    tester,
  ) async {
    final c = _ScreenController()
      ..connected = false
      ..activeDevice = null
      ..lastKnownDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -60,
        macAddress: 'AA:BB:CC:DD:EE:FF',
        isD3200: true,
      )
      ..bound = true;
    addTearDown(c.dispose);
    await pumpDevice(tester, c, size: const Size(390, 900));

    expect(c.scanCalls, 0, reason: '挂载离线页不得自动发起扫描');
    expect(find.byType(ScanDevicesSheet), findsNothing);

    final reconnect = find.byKey(const ValueKey('device-offline-reconnect'));
    expect(reconnect, findsOneWidget);
    final button = tester.widget<AccentButton>(reconnect);
    expect(button.label, '重新连接已绑定设备');
    expect(button.icon, Icons.radar_rounded);
    expect(button.tooltip, '重新连接已绑定设备');
    expect(button.onPressed, isNotNull);
    // Same full-width primary control as the existing scan entry.
    expect(tester.getSize(reconnect).height, AppLayout.controlLg);
    expect(tester.getRect(reconnect).right, closeTo(390 - AppSpacing.xl, 0.5));

    await tester.tap(reconnect);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(c.scanCalls, greaterThanOrEqualTo(1));
    expect(find.byType(ScanDevicesSheet), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final entry in [
    (LogicalKeyboardKey.space, 'Space'),
    (LogicalKeyboardKey.enter, 'Enter'),
  ]) {
    testWidgets(
      'offline reconnect entry is keyboard reachable at 320x740 / 2x (${entry.$2})',
      (tester) async {
        final c = _ScreenController()
          ..connected = false
          ..activeDevice = null
          ..lastKnownDevice = ScannedDevice(
            id: 'A',
            name: 'soundcore Work',
            rssi: -60,
            macAddress: 'AA:BB:CC:DD:EE:FF',
            isD3200: true,
          )
          ..bound = true;
        addTearDown(c.dispose);
        await pumpDevice(tester, c, size: const Size(320, 740), scale: 2.0);

        expect(tester.takeException(), isNull);
        final reconnect = find.byKey(
          const ValueKey('device-offline-reconnect'),
        );
        expect(reconnect, findsOneWidget);
        // The tooltip keeps the complete label readable if 2x text ellipsizes.
        expect(find.byTooltip('重新连接已绑定设备'), findsOneWidget);

        await tabTo(tester, reconnect);
        expect(focusWithin(reconnect), isTrue, reason: 'Tab 必须能到达重新连接入口');
        await tester.sendKeyEvent(entry.$1);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        expect(c.scanCalls, greaterThanOrEqualTo(1));
        expect(find.byType(ScanDevicesSheet), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('a paused take resumes from the second recording slot', (
    tester,
  ) async {
    final c = online()
      ..paused = true
      ..resumeEnabled = true;
    await pumpDevice(tester, c);

    // The primary slot keeps the paused label and cannot restart the take.
    final start = accent(tester, '已暂停');
    expect(start.onPressed, isNull);
    expect(start.icon, Icons.mic_rounded);
    // The second slot becomes the live action: resume with the record fill.
    final resume = accent(tester, '继续');
    expect(resume.onPressed, isNotNull);
    expect(resume.icon, Icons.play_arrow_rounded);
    expect(resume.filled, isTrue);
    expect(resume.color, AppColors.record);

    await tester.tap(find.text('继续'));
    expect(c.resumeCalls, 1);
    expect(c.pauseCalls, 0);

    c
      ..resumeEnabled = false
      ..notifyListeners();
    await tester.pump();
    expect(accent(tester, '继续').onPressed, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a live take pauses from the same slot', (tester) async {
    final c = online()
      ..recording = true
      ..pauseEnabled = true;
    await pumpDevice(tester, c);

    // A live take cannot be started again; the pause action is the live one.
    expect(accent(tester, '录音中…').onPressed, isNull);
    final pause = accent(tester, '暂停');
    expect(pause.onPressed, isNotNull);
    expect(pause.icon, Icons.pause_rounded);
    expect(pause.filled, isFalse);
    expect(pause.color, AppColors.amber);

    await tester.tap(find.text('暂停'));
    expect(c.pauseCalls, 1);
    expect(tester.takeException(), isNull);
  });

  Finder buttonFor(String label) =>
      find.ancestor(of: find.text(label), matching: find.byType(AccentButton));

  bool ellipsized(WidgetTester tester, String text) =>
      tester.renderObject<RenderParagraph>(find.text(text)).didExceedMaxLines;

  for (final scale in [1.0, 1.3]) {
    testWidgets(
      'recording actions form a 2x2 grid of equal-width cells at ${scale}x',
      (tester) async {
        final c = online()..pauseEnabled = true;
        await pumpDevice(tester, c, scale: scale);

        final start = tester.getRect(buttonFor('开始录音'));
        final pause = tester.getRect(buttonFor('暂停'));
        final stop = tester.getRect(buttonFor('结束录音'));
        final sync = tester.getRect(buttonFor('同步设备时钟'));

        // Equal cells: the primary pair keeps the 44 pt height and the
        // secondary pair the 32 pt height; every cell is one column wide.
        expect(start.height, closeTo(AppLayout.controlLg, 0.5));
        expect(pause.height, closeTo(AppLayout.controlLg, 0.5));
        expect(stop.height, closeTo(AppLayout.controlMd, 0.5));
        expect(sync.height, closeTo(AppLayout.controlMd, 0.5));
        for (final rect in [pause, stop, sync]) {
          expect(rect.width, closeTo(start.width, 0.5));
        }
        expect(start.top, closeTo(pause.top, 0.5));
        expect(stop.top, closeTo(sync.top, 0.5));
        expect(start.left, closeTo(stop.left, 0.5));
        expect(pause.left, closeTo(sync.left, 0.5));
        expect(pause.left, greaterThan(start.left));
        // The secondary row ends on the grouped card's inner right edge.
        expect(pause.right, closeTo(390 - AppSpacing.xl - AppSpacing.lg, 0.5));
        expect(sync.right, closeTo(390 - AppSpacing.xl - AppSpacing.lg, 0.5));
        // Two lines, not four: the group stays compact below 1.5x.
        expect(stop.top, greaterThan(start.top));
        for (final label in ['开始录音', '暂停', '结束录音', '同步设备时钟']) {
          expect(ellipsized(tester, label), isFalse, reason: label);
        }
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final scale in [1.5, 2.0]) {
    testWidgets('recording actions stack full width at ${scale}x', (
      tester,
    ) async {
      final c = online()..pauseEnabled = true;
      await pumpDevice(tester, c, scale: scale);

      final start = tester.getRect(buttonFor('开始录音'));
      final pause = tester.getRect(buttonFor('暂停'));
      final stop = tester.getRect(buttonFor('结束录音'));
      final sync = tester.getRect(buttonFor('同步设备时钟'));

      // At 1.5x a half-width cell can no longer hold 「同步设备时钟」, so the
      // whole group becomes one full-width column.
      expect(start.top, lessThan(pause.top));
      expect(pause.top, lessThan(stop.top));
      expect(stop.top, lessThan(sync.top));
      final cardInnerWidth = 390 - AppSpacing.xl * 2 - AppSpacing.lg * 2;
      for (final rect in [start, pause, stop, sync]) {
        expect(rect.width, closeTo(cardInnerWidth, 0.5));
      }
      // The primary pair stays 44; the secondary pair starts at 32 and may
      // grow with 2x text, but must stay lighter than the primary row.
      expect(start.height, closeTo(AppLayout.controlLg, 0.5));
      expect(pause.height, closeTo(AppLayout.controlLg, 0.5));
      expect(stop.height, greaterThanOrEqualTo(AppLayout.controlMd - 0.5));
      expect(sync.height, greaterThanOrEqualTo(AppLayout.controlMd - 0.5));
      expect(stop.height, lessThan(start.height));
      expect(sync.height, lessThan(pause.height));
      for (final label in ['开始录音', '暂停', '结束录音', '同步设备时钟']) {
        expect(ellipsized(tester, label), isFalse, reason: label);
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'secondary device actions are 32 pt and flush with the content column',
    (tester) async {
      final c = online()
        ..pauseEnabled = true
        ..stopEnabled = true;
      await pumpDevice(tester, c);

      const contentLeft = AppSpacing.xl;
      final contentRight = 390 - AppSpacing.xl;
      final start = tester.getRect(buttonFor('开始录音'));
      final pause = tester.getRect(buttonFor('暂停'));
      final stop = tester.getRect(buttonFor('结束录音'));
      final sync = tester.getRect(buttonFor('同步设备时钟'));
      final bind = tester.getRect(buttonFor('绑定'));
      final unbind = tester.getRect(buttonFor('解绑'));
      final reset = tester.getRect(buttonFor('恢复出厂设置'));

      for (final rect in [start, pause, stop, sync, bind, unbind, reset]) {
        expect(rect.left, greaterThanOrEqualTo(contentLeft - 0.5));
        expect(rect.right, lessThanOrEqualTo(contentRight + 0.5));
      }
      // Primary row 44; the five secondary actions are the 32 pt tier.
      expect(start.height, closeTo(AppLayout.controlLg, 0.5));
      expect(pause.height, closeTo(AppLayout.controlLg, 0.5));
      for (final rect in [stop, sync, bind, unbind, reset]) {
        expect(rect.height, closeTo(AppLayout.controlMd, 0.5));
      }
      // Row-trailing actions sit on the grouped card's inner right edge.
      final cardInnerRight = contentRight - AppSpacing.lg;
      expect(pause.right, closeTo(cardInnerRight, 0.5));
      expect(sync.right, closeTo(cardInnerRight, 0.5));
      expect(unbind.right, closeTo(cardInnerRight, 0.5));
      // Bind/unbind split one row with an 8 pt gutter.
      expect(bind.right, closeTo(unbind.left - AppSpacing.sm, 0.5));
      // The danger action stays inside the red grouped card's 16 pt inset.
      final danger = tester.getRect(
        find.byKey(const ValueKey('device-danger-section')),
      );
      expect(
        reset.left - danger.left,
        inInclusiveRange(AppSpacing.lg, AppSpacing.lg + 2),
      );
      expect(
        danger.right - reset.right,
        inInclusiveRange(AppSpacing.lg, AppSpacing.lg + 2),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('device sections keep the 20 pt label rhythm and group gap', (
    tester,
  ) async {
    final c = online();
    await pumpDevice(tester, c);

    Rect labelText(String label) => tester.getRect(
      find.descendant(
        of: find.widgetWithText(SectionLabel, label),
        matching: find.text(label),
      ),
    );
    Rect section(String key) => tester.getRect(find.byKey(ValueKey(key)));
    Rect firstControl(String label) => tester.getRect(buttonFor(label));

    // Label → first control is 20 pt (8 label bottom + 12 group top) for
    // every section; the danger box uses an 8 pt label padding alone.
    const rhythm = AppSpacing.sectionGap;
    expect(
      firstControl('开始录音').top - labelText('录音').bottom,
      closeTo(rhythm, 0.5),
    );
    expect(
      firstControl('绑定').top - labelText('配对绑定').bottom,
      closeTo(rhythm, 0.5),
    );
    expect(
      tester.getRect(find.byType(InfoRow).first).top - labelText('设备信息').bottom,
      closeTo(rhythm, 0.5),
    );
    expect(
      section('device-danger-section').top - labelText('危险操作').bottom,
      closeTo(AppSpacing.sm, 0.5),
    );
    expect(
      tester.getRect(find.byType(BatteryRing).first).top -
          labelText('电量').bottom,
      closeTo(rhythm, 0.5),
    );

    // Hairline → next section label is the page-level 20 pt gap.
    expect(
      labelText('录音').top - section('device-battery-section').bottom,
      closeTo(rhythm, 0.5),
    );
    expect(
      labelText('配对绑定').top - section('device-recording-section').bottom,
      closeTo(rhythm, 0.5),
    );
    expect(
      labelText('设备信息').top - section('device-pairing-section').bottom,
      closeTo(rhythm, 0.5),
    );
    expect(
      labelText('危险操作').top - section('device-info-section').bottom,
      closeTo(rhythm, 0.5),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('the disabled disconnect link fades instead of staying red', (
    tester,
  ) async {
    final c = online();
    await pumpDevice(tester, c);

    Icon linkIcon() => tester.widget<Icon>(appBarIcon(Icons.link_off_rounded));
    expect(linkIcon().color, AppColors.danger);
    expect(find.byTooltip('断开连接'), findsOneWidget);

    // A live take owns the link: the guard disables it, and the explicit icon
    // colour must follow the disabled state instead of staying saturated.
    c
      ..recording = true
      ..notifyListeners();
    await tester.pump();
    expect(linkIcon().color, AppColors.textMuted);
    expect(find.byTooltip('录音中不能断开连接'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('disabled header and reset actions explain why', (tester) async {
    final c = online()..resetEnabled = false;
    await pumpDevice(tester, c);

    Finder inAppBar(String tooltip) => find.descendant(
      of: find.byType(AppBar),
      matching: find.byTooltip(tooltip),
    );
    expect(inAppBar('刷新'), findsOneWidget);

    Tooltip? resetTooltip() {
      final finder = find.ancestor(
        of: find.text('恢复出厂设置'),
        matching: find.byType(Tooltip),
      );
      if (finder.evaluate().isEmpty) return null;
      return tester.widget<Tooltip>(finder);
    }

    expect(resetTooltip()?.message, '当前无法恢复出厂设置');

    // An unresolved take keeps its own wording; it must not be reported as a
    // generic busy state.
    c
      ..unknownTake = true
      ..notifyListeners();
    await tester.pump();
    expect(resetTooltip()?.message, '设备可能仍在录音，请先结束录音');

    // Busy is about the control channel, not the take.
    c
      ..unknownTake = false
      ..phase = AppPhase.busy
      ..notifyListeners();
    await tester.pump();
    expect(resetTooltip()?.message, '正在处理设备指令，请稍候');
    expect(inAppBar('正在处理设备指令，请稍候'), findsOneWidget);
    expect(inAppBar('刷新'), findsNothing);

    c
      ..phase = AppPhase.ready
      ..resetEnabled = true
      ..notifyListeners();
    await tester.pump();
    expect(resetTooltip(), isNull);
    expect(inAppBar('刷新'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the danger zone is red-outlined and states the consequence', (
    tester,
  ) async {
    final c = online();
    await pumpDevice(tester, c);

    final section = find.byKey(const ValueKey('device-danger-section'));
    expect(section, findsOneWidget);
    // It is not a flat SectionGroup like the other four groups.
    expect(
      find.ancestor(of: section, matching: find.byType(SectionGroup)),
      findsNothing,
    );
    final decoration =
        tester.widget<Container>(section).decoration! as BoxDecoration;
    expect(decoration.color, AppColors.dangerFill);
    expect(decoration.borderRadius, AppRadius.panelBorder);
    final border = decoration.border! as Border;
    expect(border.top.color, AppColors.danger);
    expect(border.top.width, 1);

    const consequence = '恢复出厂会清除设备设置；设备端录音不会自动备份，请先在「录音库」的设备端下载需要保留的录音。';
    expect(find.text(consequence), findsOneWidget);
    // The consequence is readable before the button, not only inside the
    // confirmation dialog.
    expect(
      tester.getBottomLeft(find.text(consequence)).dy,
      lessThanOrEqualTo(
        tester.getTopLeft(find.widgetWithText(AccentButton, '恢复出厂设置')).dy,
      ),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('unbind dialog carries the four menu-bar sentences', (
    tester,
  ) async {
    final c = online()..bound = true;
    await pumpDevice(tester, c);

    await tester.tap(find.text('解绑'));
    await tester.pumpAndSettle();

    expect(find.text('确认解绑？'), findsOneWidget);
    for (final sentence in const [
      '解绑命令与飞书相同，payload 00。',
      '解绑不会清空录音或恢复出厂。',
      '成功后会断开连接。',
      '解绑只移除本机的绑定记录，设备上的录音仍会保留。',
    ]) {
      expect(find.textContaining(sentence), findsOneWidget, reason: sentence);
    }
    final confirm = find.widgetWithText(TextButton, '解绑');
    expect(
      tester
          .widget<Text>(find.descendant(of: confirm, matching: find.text('解绑')))
          .style
          ?.color,
      AppColors.dangerText,
    );

    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(find.text('确认解绑？'), findsNothing);
    expect(c.unbindCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a device-advertised binding is not this Mac\'s binding', (
    tester,
  ) async {
    final c = _ScreenController()..connected = false;
    addTearDown(c.dispose);
    c
      ..bound = false
      ..lastKnownDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -60,
        isBoundAdvertised: true,
        isD3200: true,
      );
    await pumpDevice(tester, c, size: const Size(390, 900));

    // The device's own flag is not an App binding; it must say so.
    expect(find.text('设备端已绑定'), findsOneWidget);
    expect(find.text('已绑定'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('error banners take the whole reason instead of three lines', (
    tester,
  ) async {
    final long = List.filled(20, '连接失败，请重试').join();
    final c = online()..errorMessage = long;
    await pumpDevice(tester, c);

    final banner = find.ancestor(
      of: find.text(long),
      matching: find.byType(InlineBanner),
    );
    // The connected page's banner lives in the ListView, so it asks for the
    // unbounded message instead of the shared three-line clamp.
    expect(tester.widget<InlineBanner>(banner).maxLines, isNull);
    expect(tester.widget<Text>(find.text(long)).maxLines, isNull);
    expect(tester.takeException(), isNull);

    // The offline page's own banner has the same contract.
    final offline = _ScreenController()
      ..connected = false
      ..errorMessage = long
      ..lastKnownDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -60,
        macAddress: 'AA:BB:CC:DD:EE:FF',
      );
    addTearDown(offline.dispose);
    await pumpDevice(tester, offline, size: const Size(390, 900));
    final offlineBanner = find.ancestor(
      of: find.text(long),
      matching: find.byType(InlineBanner),
    );
    expect(tester.widget<InlineBanner>(offlineBanner).maxLines, isNull);
    expect(tester.widget<Text>(find.text(long)).maxLines, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a long error reason is laid out in full, not one line', (
    tester,
  ) async {
    // The point is that a long Chinese failure reason is readable in the
    // scrolling page. InlineBanner must not apply `overflow: ellipsis` when
    // maxLines is null: this Flutter build lays such a paragraph out as a
    // single ellipsized line. Pin the visible outcome, not just the widget
    // parameter.
    final long = List.filled(20, '连接失败，请重试').join();
    final c = online()..errorMessage = long;
    await pumpDevice(tester, c);

    final message = tester.renderObject<RenderParagraph>(find.text(long));
    expect(message.didExceedMaxLines, isFalse);
    // The unbounded-height paragraph must grow past the three-line clamp.
    final threeLines = 3 * 12 * 1.4;
    expect(message.size.height, greaterThan(threeLines));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Device uses the shared page frame and aligns the title', (
    tester,
  ) async {
    final c = online();
    for (final width in [390.0, 1024.0]) {
      await pumpDevice(tester, c, size: Size(width, 900));

      final page = tester.widget<AppPageScaffold>(find.byType(AppPageScaffold));
      expect(page.title, '设备');
      expect(page.maxContentWidth, AppLayout.contentMaxWidth);
      expect(page.contentPadding, AppSpacing.xl);
      expect(page.actions, hasLength(2));
      expect(find.byType(AppBar), findsOneWidget);
      // The title starts on the centred body column's left edge instead of
      // the pane edge.
      expect(
        tester.getTopLeft(find.text('设备')).dx,
        closeTo(
          tester
              .getTopLeft(find.byKey(const ValueKey('device-battery-section')))
              .dx,
          0.5,
        ),
        reason: 'title/body column at ${width}pt',
      );
      expect(tester.takeException(), isNull);
    }

    final offline = _ScreenController()..connected = false;
    addTearDown(offline.dispose);
    await pumpDevice(tester, offline, size: const Size(390, 900));
    final page = tester.widget<AppPageScaffold>(find.byType(AppPageScaffold));
    expect(page.title, '设备');
    expect(page.actions, isNull);
    expect(
      find.descendant(
        of: find.byType(AppBar),
        matching: find.byType(IconButton),
      ),
      findsNothing,
    );
  });

  testWidgets('1.0x keeps the battery rings and spells the charging state', (
    tester,
  ) async {
    final c = online()
      ..deviceInfo = DeviceInfoModel(
        battery: 40,
        charging: true,
        boxBattery: 0,
        boxCharging: false,
      );
    await pumpDevice(tester, c);

    expect(find.byType(BatteryRing), findsNWidgets(2));
    expect(find.byType(BatteryGauge), findsNothing);
    expect(find.text('充电中'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('device-battery-section')),
        matching: find.text('电量'),
      ),
      findsOneWidget,
    );
    expect(
      find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == '40%，充电中',
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  for (final scale in [1.3, 2.0]) {
    testWidgets(
      '${scale}x switches the battery readout to a horizontal gauge',
      (tester) async {
        final c = online()
          ..deviceInfo = DeviceInfoModel(
            battery: 40,
            charging: true,
            boxBattery: 64,
            boxCharging: true,
          );
        await pumpDevice(tester, c, scale: scale);

        expect(find.byType(BatteryRing), findsNothing);
        expect(find.byType(BatteryGauge), findsNWidgets(2));
        expect(
          find.byIcon(Icons.battery_charging_full_rounded),
          findsNWidgets(2),
        );
        expect(find.text('40%'), findsOneWidget);
        expect(find.text('64%'), findsOneWidget);
        expect(find.text('麦克风'), findsOneWidget);
        expect(find.text('充电盒'), findsOneWidget);
        for (final label in ['40%', '64%']) {
          expect(ellipsized(tester, label), isFalse, reason: label);
        }
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final variant in [
    (const Size(320, 740), 2.0),
    (const Size(1024, 900), 1.0),
  ]) {
    testWidgets(
      'connected device with long text fits ${variant.$1} at ${variant.$2}x',
      (tester) async {
        final long = List.filled(30, '很长的设备信息').join();
        final c = online()
          ..activeDevice = ScannedDevice(
            id: 'A',
            name: 'soundcore Work $long',
            rssi: -40,
            productCode: long,
            macAddress: 'AA:BB:CC:DD:EE:FF',
            isD3200: true,
          )
          ..deviceInfo = DeviceInfoModel(
            battery: 100,
            boxBattery: 100,
            serialNumber: long,
            firmwareVersion: long,
          )
          ..unknownTake = true
          ..errorMessage = long
          ..actionMessage = long
          ..actionFailed = true;
        await pumpDevice(tester, c, size: variant.$1, scale: variant.$2);
        expect(tester.takeException(), isNull);

        for (var i = 0; i < 6; i++) {
          await tester.drag(find.byType(ListView), const Offset(0, -500));
          await tester.pump();
          expect(tester.takeException(), isNull);
        }
      },
    );

    testWidgets(
      'offline device with long error fits ${variant.$1} at ${variant.$2}x',
      (tester) async {
        final long = List.filled(30, '连接失败，请重试').join();
        final c = _ScreenController()
          ..connected = false
          ..errorMessage = long
          ..lastKnownDevice = ScannedDevice(
            id: 'A',
            name: long,
            rssi: -60,
            macAddress: 'AA:BB:CC:DD:EE:FF',
          );
        addTearDown(c.dispose);
        await pumpDevice(tester, c, size: variant.$1, scale: variant.$2);
        expect(tester.takeException(), isNull);
        await tester.drag(find.byType(ListView), const Offset(0, -400));
        await tester.pump();
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('a truncated connected device name exposes a hover tooltip', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final longName = List.filled(10, '很长的设备名称 123 ABC ').join();
    final c = online()
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: longName,
        rssi: -40,
        productCode: 'D3200',
        isD3200: true,
      );
    await pumpDevice(tester, c, size: const Size(390, 1200));

    final title = find.text(longName);
    expect(title, findsOneWidget);
    final text = tester.widget<Text>(title);
    expect(text.maxLines, 1);
    expect(text.overflow, TextOverflow.ellipsis);
    expect(
      tester.renderObject<RenderParagraph>(title).didExceedMaxLines,
      isTrue,
    );

    final tipFinder = find.byWidgetPredicate(
      (widget) => widget is Tooltip && widget.message == longName,
    );
    expect(tipFinder, findsOneWidget);
    final tip = tester.widget<Tooltip>(tipFinder);
    expect(tip.message, longName);
    expect(tip.excludeFromSemantics, isTrue);
    final data = tester.getSemantics(title).getSemanticsData();
    expect(data.label, contains(longName));
    expect(
      data.tooltip,
      isEmpty,
      reason: 'the text itself carries the full label for screen readers',
    );
    expect(tester.takeException(), isNull);
    handle.dispose();
  });

  testWidgets('a truncated offline device name exposes a hover tooltip and '
      'stays centred', (tester) async {
    final handle = tester.ensureSemantics();
    final longName = List.filled(12, '离线设备名称很长 456 ').join();
    final c = _ScreenController()
      ..connected = false
      ..activeDevice = null
      ..lastKnownDevice = ScannedDevice(
        id: 'A',
        name: longName,
        rssi: -60,
        isD3200: true,
      );
    addTearDown(c.dispose);
    await pumpDevice(tester, c, size: const Size(320, 740), scale: 2.0);

    final title = find.text(longName);
    expect(title, findsOneWidget);
    final text = tester.widget<Text>(title);
    expect(text.maxLines, 2);
    expect(text.overflow, TextOverflow.ellipsis);
    expect(text.textAlign, TextAlign.center);
    expect(
      tester.renderObject<RenderParagraph>(title).didExceedMaxLines,
      isTrue,
    );
    expect(tester.getCenter(title).dx, closeTo(160, 0.5));

    final tipFinder = find.byWidgetPredicate(
      (widget) => widget is Tooltip && widget.message == longName,
    );
    expect(tipFinder, findsOneWidget);
    final tip = tester.widget<Tooltip>(tipFinder);
    expect(tip.message, longName);
    expect(tip.excludeFromSemantics, isTrue);
    final data = tester.getSemantics(title).getSemanticsData();
    expect(data.label, contains(longName));
    expect(data.tooltip, isEmpty);

    expect(tester.takeException(), isNull);
    handle.dispose();
  });

  testWidgets('the unbind dialog walks 取消 then 解绑 by keyboard and Esc '
      'cancels without unbinding', (tester) async {
    final c = online()..bound = true;
    await pumpDevice(tester, c, size: const Size(720, 560), scale: 2.0);
    await revealInList(tester, find.text('解绑'));

    Future<void> open() async {
      await tester.tap(find.text('解绑'));
      await tester.pumpAndSettle();
      expect(find.text('确认解绑？'), findsOneWidget);
      expect(
        tester.widget<AlertDialog>(find.byType(AlertDialog)).scrollable,
        isTrue,
      );
    }

    await open();
    for (final sentence in const [
      '解绑命令与飞书相同，payload 00。',
      '解绑不会清空录音或恢复出厂。',
      '成功后会断开连接。',
      '解绑只移除本机的绑定记录，设备上的录音仍会保留。',
    ]) {
      expect(find.textContaining(sentence), findsOneWidget, reason: sentence);
    }

    final cancel = find.widgetWithText(TextButton, '取消');
    final confirm = find.widgetWithText(TextButton, '解绑');
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    final order = await collectFocusOrder(tester, {
      'cancel': cancel,
      'confirm': confirm,
    });
    expect(order, ['cancel', 'confirm']);

    await tabTo(tester, cancel);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(c.unbindCalls, 0);

    await open();
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    await tabTo(tester, confirm);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(c.unbindCalls, 1);

    await open();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(c.unbindCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('connected actions keep tooltip semantics and follow the visual '
      'Tab order', (tester) async {
    final handle = tester.ensureSemantics();
    final c = online()
      ..bound = true
      ..startEnabled = true
      ..pauseEnabled = true
      ..stopEnabled = true;
    await pumpDevice(tester, c, size: const Size(720, 1600));

    final refresh = find.byTooltip('刷新');
    final disconnect = find.byTooltip('断开连接');
    expect(refresh, findsOneWidget);
    expect(disconnect, findsOneWidget);
    for (final (finder, expected) in [
      (refresh, '刷新'),
      (disconnect, '断开连接'),
    ]) {
      final data = tester.getSemantics(finder).getSemanticsData();
      expect(data.tooltip, expected);
      expect(data.flagsCollection.isButton, isTrue);
    }
    for (final button in tester.widgetList<IconButton>(
      find.byType(IconButton),
    )) {
      expect(
        button.tooltip?.trim(),
        isNotEmpty,
        reason: 'every icon-only action must explain itself',
      );
    }

    Finder accentOf(String label) => find.ancestor(
      of: find.text(label),
      matching: find.byType(AccentButton),
    );

    final start = accentOf('开始录音');
    final pause = accentOf('暂停');
    final stop = find.byKey(const ValueKey('stop-recording-device'));
    final sync = accentOf('同步设备时钟');
    final unbind = accentOf('解绑');
    final reset = accentOf('恢复出厂设置');
    // Bound devices disable the bind cell; focus traversal must skip it.
    final disabledBind = accentOf('已绑定');

    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    final order = await collectFocusOrder(tester, {
      'refresh': refresh,
      'disconnect': disconnect,
      'start': start,
      'pause': pause,
      'stop': stop,
      'sync': sync,
      'unbind': unbind,
      'reset': reset,
      'disabledBind': disabledBind,
    });
    expect(order, [
      'refresh',
      'disconnect',
      'start',
      'pause',
      'stop',
      'sync',
      'unbind',
      'reset',
    ]);

    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    await tabTo(tester, start);
    expect(focusWithin(start), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(c.startCalls, 1);

    c
      ..errorMessage = '连接失败：请重试'
      ..notifyListeners();
    await tester.pump();
    expect(find.byTooltip('关闭'), findsOneWidget);
    for (final button in tester.widgetList<IconButton>(
      find.byType(IconButton),
    )) {
      expect(button.tooltip?.trim(), isNotEmpty);
    }
    expect(tester.takeException(), isNull);
    handle.dispose();
  });
}

class _ScreenController extends RecorderController with DeviceTakeAuthority {
  _ScreenController() : super(loadPersistedState: false);

  bool startEnabled = false;
  bool pauseEnabled = false;
  bool stopEnabled = false;
  bool resetEnabled = true;
  bool unknownTake = false;
  bool queued = false;
  bool cancelNotice = false;
  bool paused = false;
  bool resumeEnabled = false;
  DeviceInfoModel? deviceInfo;
  String? deviceInfoOwner;
  String? actionMessage;
  bool actionFailed = false;

  int startCalls = 0;
  int pauseCalls = 0;
  int resumeCalls = 0;
  int stopCalls = 0;
  int resetCalls = 0;
  int syncCalls = 0;
  int scanCalls = 0;
  int refreshCalls = 0;
  int disconnectCalls = 0;
  int unbindCalls = 0;
  int clearActionCalls = 0;
  int clearStartCancelCalls = 0;
  final List<String> clearedErrors = [];

  @override
  DeviceInfoModel? infoForDevice(String? deviceId) {
    final owner = deviceInfoOwner;
    if (owner != null && owner != deviceId) return null;
    return deviceInfo;
  }

  @override
  bool get deviceTakeMayBeOpen => unknownTake;

  @override
  bool get startQueued => queued;

  @override
  bool get startCancelNotice => cancelNotice;

  @override
  void clearStartCancelNotice() {
    clearStartCancelCalls++;
    cancelNotice = false;
    notifyListeners();
  }

  @override
  bool get canStartRecording => connected && startEnabled;
  @override
  bool get canPauseRecording => connected && pauseEnabled;
  @override
  bool get canStopRecording => connected && stopEnabled;
  @override
  bool get canResetDevice => connected && resetEnabled;
  @override
  bool get recordingPaused => paused;
  @override
  bool get canResumeRecording => connected && paused && resumeEnabled;

  @override
  String? get currentDeviceActionMessage => actionMessage;
  @override
  bool get currentDeviceActionFailed => actionFailed;

  @override
  void clearDeviceActionMessage() {
    clearActionCalls++;
    actionMessage = null;
    actionFailed = false;
    notifyListeners();
  }

  @override
  void clearError(String message) {
    if (errorMessage != message) return;
    clearedErrors.add(message);
    errorMessage = null;
    notifyListeners();
  }

  @override
  Future<bool> startRecord() async {
    startCalls++;
    return true;
  }

  @override
  Future<void> pauseRecord() async {
    pauseCalls++;
  }

  @override
  Future<void> resumeRecord() async {
    resumeCalls++;
  }

  @override
  Future<void> unbindDevice() async {
    unbindCalls++;
  }

  @override
  Future<void> stopRecord() async {
    stopCalls++;
  }

  @override
  Future<void> resetDevice() async {
    resetCalls++;
  }

  @override
  Future<void> syncTime({bool showFeedback = true}) async {
    syncCalls++;
  }

  @override
  Future<void> startScan() async {
    scanCalls++;
  }

  @override
  Future<void> refreshInfo({bool silent = false}) async {
    refreshCalls++;
  }

  @override
  Future<void> disconnectDevice() async {
    disconnectCalls++;
  }
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 3),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Minimal BleService stand-in for the real-controller pairing tests: records
/// writes, injects the connection drop and answers the device_info probe.
class _DropBle extends FakeBleServiceBase {
  final List<List<int>> writes = [];

  /// `null` means "never answer getDeviceInfo".
  bool? deviceInfoRecording = false;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    if (frame.length >= 7 && frame[5] == 0x01 && frame[6] == 0x01) {
      final recording = deviceInfoRecording;
      if (recording != null) Timer.run(() => emitDeviceInfo(recording));
    }
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }

  List<List<int>> get bindFrames => writes
      .where(
        (frame) => frame.length >= 10 && frame[5] == 0x0B && frame[6] == 0x87,
      )
      .toList();

  void emitDeviceInfo(bool recording, {int? rxSeq}) {
    final raw = Uint8List(66);
    raw[9] = 0; // connect status
    raw[10] = 8; // battery bucket → 90 %
    raw[11] = 1; // charging
    raw[59] = recording ? 1 : 0;
    packetController.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: 0x01,
        cmdId: 0x01,
        payload: Uint8List(0),
        rxSeq: rxSeq,
      ),
    );
  }
}
