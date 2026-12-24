// Device / Settings visual contract plus the sidebar counts
// and the rail's single record entry.
//
// These tests pin the new flat layout at a real 720x560 window with 2.0x text,
// the five Device section keys / 64 pt battery rings, the seven Settings groups
// (including the read-only audio pipeline and the appended 「启动与窗口」
// group), the group order, and the navigation counters/record button. No BLE
// link is involved.

import 'package:anker_recorder/platform/audio_input_service.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/device_screen.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/ui/widgets/app_page_scaffold.dart';
import 'package:anker_recorder/ui/widgets/section_group.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import '../support/settings_surface_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  Future<void> pumpApp(
    WidgetTester tester,
    Widget home,
    RecorderController controller, {
    required Size size,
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
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: home,
        ),
      ),
    );
    await tester.pump();
  }

  _DeviceController online() {
    final c = _DeviceController()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        productCode: 'D3200',
        macAddress: 'AA:BB:CC:DD:EE:FF',
        isD3200: true,
      )
      ..deviceInfo = DeviceInfoModel(
        battery: 82,
        boxBattery: 64,
        serialNumber: 'SN-A-001',
        firmwareVersion: '04.92',
      );
    addTearDown(c.dispose);
    return c;
  }

  Future<void> expectNoOverflowWhileScrolling(WidgetTester tester) async {
    expect(tester.takeException(), isNull);
    for (var i = 0; i < 6; i++) {
      await tester.drag(find.byType(ListView), const Offset(0, -400));
      await tester.pump();
      expect(tester.takeException(), isNull);
    }
  }

  Future<void> settleSettingsControls(WidgetTester tester) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (find
            .byKey(const ValueKey('settings-monitor-idle-sleep'))
            .evaluate()
            .isEmpty ||
        find
            .byKey(const ValueKey('settings-notify-master'))
            .evaluate()
            .isEmpty ||
        find.text('正在读取服务配置…').evaluate().isNotEmpty) {
      if (DateTime.now().isAfter(deadline)) {
        fail('timed out waiting for settings controls');
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.pump();
    }
    await tester.pump();
  }

  Future<void> scrollSettingsToStartup(WidgetTester tester) async {
    expect(tester.takeException(), isNull);
    final startup = find.byKey(const ValueKey('settings-startup-group'));
    final list = find.byType(ListView);
    for (var i = 0; i < 100 && startup.evaluate().isEmpty; i++) {
      await tester.drag(list, const Offset(0, -400));
      await tester.pump();
      expect(tester.takeException(), isNull);
    }
    expect(startup, findsOneWidget, reason: '设置页必须能滚到「启动与窗口」分组');
    await tester.ensureVisible(startup);
    await tester.pump();
    expect(tester.takeException(), isNull);
  }

  testWidgets('Device 720x560 at 2.0x scrolls without overflow', (
    tester,
  ) async {
    final c = online()..errorMessage = List.filled(12, '设备连接错误').join();
    await pumpApp(
      tester,
      const DeviceScreen(),
      c,
      size: const Size(720, 560),
      scale: 2,
    );
    await expectNoOverflowWhileScrolling(tester);
    // The long error banner is still reachable by scrolling back up.
    await tester.drag(find.byType(ListView), const Offset(0, 2000));
    await tester.pump();
    expect(find.textContaining('设备连接错误').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Device keeps five flat sections and two 64 pt rings', (
    tester,
  ) async {
    final c = online();
    await pumpApp(tester, const DeviceScreen(), c, size: const Size(720, 1800));

    for (final key in const [
      'device-battery-section',
      'device-recording-section',
      'device-pairing-section',
      'device-info-section',
      'device-danger-section',
    ]) {
      expect(find.byKey(ValueKey(key)), findsOneWidget);
    }

    final rings = tester
        .widgetList<BatteryRing>(find.byType(BatteryRing))
        .toList();
    expect(rings, hasLength(2));
    expect(rings.every((ring) => ring.size == 64), isTrue);
    expect(find.text('麦克风'), findsOneWidget);
    expect(find.text('充电盒'), findsOneWidget);
    expect(find.text('82%'), findsOneWidget);
    expect(find.text('64%'), findsOneWidget);
    // The identity block is the only place the device name appears.
    expect(find.text('soundcore Work'), findsOneWidget);
    expect(find.text('已连接'), findsOneWidget);
    expect(find.byType(SurfaceCard), findsNothing);

    // Visual-spec content column: 720 max width and 24 bottom breathing room.
    final page = tester.widget<AppPageScaffold>(find.byType(AppPageScaffold));
    expect(page.maxContentWidth, 720);
    expect(page.contentPadding, AppSpacing.xl);
    // The page header is the shared scaffold's own AppBar with the two link
    // actions, not a second hand-built one.
    expect(page.title, '设备');
    expect(page.actions, hasLength(2));
    expect(
      find.descendant(
        of: find.byType(AppBar),
        matching: find.byType(IconButton),
      ),
      findsNWidgets(2),
    );
    expect(find.byType(ListView), findsOneWidget);
    final list = tester.widget<ListView>(find.byType(ListView));
    expect((list.padding! as EdgeInsets).bottom, 24);

    // Four ordinary groups stay flat hairlines; the danger zone is the only
    // red-outlined box and it states the consequence before the button.
    expect(find.byType(SectionGroup), findsNWidgets(4));
    final danger = tester.widget<Container>(
      find.byKey(const ValueKey('device-danger-section')),
    );
    final border = (danger.decoration! as BoxDecoration).border! as Border;
    expect(
      (danger.decoration! as BoxDecoration).borderRadius,
      AppRadius.panelBorder,
    );
    expect(border.top.color, AppColors.danger);
    expect(border.top.width, 1);
    expect(find.textContaining('恢复出厂会清除设备设置；设备端录音不会自动备份'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('offline Device keeps the shared title without link actions', (
    tester,
  ) async {
    final c = _DeviceController()..connected = false;
    addTearDown(c.dispose);
    await pumpApp(tester, const DeviceScreen(), c, size: const Size(390, 900));

    final page = tester.widget<AppPageScaffold>(find.byType(AppPageScaffold));
    expect(page.title, '设备');
    expect(page.maxContentWidth, 720);
    expect(page.contentPadding, AppSpacing.xl);
    // There is no link to refresh or disconnect from while offline.
    expect(page.actions, isNull);
    expect(
      find.descendant(
        of: find.byType(AppBar),
        matching: find.byType(IconButton),
      ),
      findsNothing,
    );
    expect(find.text('尚未连接设备'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Settings 720x560 at 2.0x scrolls without overflow', (
    tester,
  ) async {
    final c = RecorderController(loadPersistedState: false);
    addTearDown(c.dispose);
    await pumpApp(
      tester,
      const SettingsScreen(),
      c,
      size: const Size(720, 560),
      scale: 2,
    );
    await scrollSettingsToStartup(tester);
    // The appended 「启动与窗口」 group stays reachable by scrolling; its
    // controls are not allowed to become an unreachable tail of the page.
    expect(find.text('登录时自动启动').hitTestable(), findsOneWidget);
    expect(find.text('静默启动').hitTestable(), findsOneWidget);
    expect(find.text('关闭窗口时隐藏到菜单栏').hitTestable(), findsOneWidget);
  });

  testWidgets('Settings 320x740 at 2.0x scrolls without overflow', (
    tester,
  ) async {
    // The retention subtitle grew for the disclosure; the narrowest supported window at
    // 2.0x text must still scroll the whole page, not overflow it.
    final c = RecorderController(loadPersistedState: false);
    addTearDown(c.dispose);
    await pumpApp(
      tester,
      const SettingsScreen(),
      c,
      size: const Size(320, 740),
      scale: 2,
    );
    await scrollSettingsToStartup(tester);
  });

  testWidgets('Settings keeps the groups and adds the audio pipeline', (
    tester,
  ) async {
    final c = RecorderController(loadPersistedState: false);
    addTearDown(c.dispose);
    await pumpApp(
      tester,
      const SettingsScreen(),
      c,
      // 2.0× doubles every subtitle line; the lazily built groups need enough
      // viewport to be inspected without scrolling.
      size: const Size(720, 8000),
      scale: 2,
    );
    await settleSettingsControls(tester);

    expect(find.text('偏好设置'), findsOneWidget);
    for (final key in const [
      'settings-general-group',
      'settings-transfer-group',
      'settings-audio-profile-group',
      'settings-device-retention-group',
      'settings-asr-group',
      'settings-audio-pipeline-group',
      'settings-diagnostics-group',
      'settings-notifications-group',
      'settings-startup-group',
    ]) {
      expect(find.byKey(ValueKey(key)), findsOneWidget);
    }

    // New rows stay inside the existing groups: the language row leads in
    // 「通用」, every existing preference keeps its position and
    // 「启动与窗口」 is last. Assert the composed order (which is what the
    // page's ListView actually builds), not just key presence.
    final list = tester.widget<ListView>(find.byType(ListView));
    final delegate = list.childrenDelegate as SliverChildListDelegate;
    expect(
      [
        for (final child in delegate.children)
          if (child is SectionGroup) child.key,
      ],
      const [
        ValueKey('settings-general-group'),
        ValueKey('settings-transfer-group'),
        ValueKey('settings-audio-profile-group'),
        ValueKey('settings-device-retention-group'),
        ValueKey('settings-asr-group'),
        ValueKey('settings-audio-pipeline-group'),
        ValueKey('settings-diagnostics-group'),
        ValueKey('settings-notifications-group'),
        ValueKey('settings-startup-group'),
      ],
      reason: 'existing settings groups must keep their order',
    );
    expect(
      [
        for (final child in delegate.children)
          if (child is SectionLabel) child.text,
      ],
      const ['通用', '传输', '录音声场', '录音保留', '语音转文字', '音频链路', '诊断', '提醒', '启动与窗口'],
      reason: 'the language group label leads; existing labels keep their order',
    );

    // The retention description states the existing delete scope and
    // that Mac copies/transcripts are never touched.
    final retention = find.byKey(
      const ValueKey('settings-device-retention-group'),
    );
    for (final phrase in const [
      '仅当本 App 开始并正常结束',
      'Mac 本地副本完整校验通过',
      '设备按键开始、暂停过或断连过的录音保留',
      'Mac 副本和文字稿保留',
      '该开关默认开启',
    ]) {
      expect(
        find.descendant(of: retention, matching: find.textContaining(phrase)),
        findsOneWidget,
        reason: 'retention subtitle must contain "$phrase"',
      );
    }

    // Read-only pipeline: the bridge row renders the health pushed by
    // main.dart. An unwired controller is 「启动中」 — never an invented
    // 「正常」, and never the old 「—」 placeholder. The virtual microphone
    // name is scoped to this group because the BLE device shares the name.
    final pipeline = find.byKey(
      const ValueKey('settings-audio-pipeline-group'),
    );
    expect(
      find.descendant(of: pipeline, matching: find.text('soundcore Work')),
      findsNWidgets(2),
    );
    expect(find.text('48 kHz / PCM16 / 单声道'), findsOneWidget);
    expect(find.text('桥接状态'), findsOneWidget);
    expect(find.text('启动中'), findsOneWidget);
    expect(find.text('—'), findsNothing);

    // The pipeline group keeps seven InfoRows and its hair lines, with the
    // only interactive controls being the explicitly owned default-input
    // action and the auto-restore guard switch.
    expect(
      find.descendant(of: pipeline, matching: find.byType(InfoRow)),
      findsNWidgets(7),
    );
    expect(
      find.descendant(of: pipeline, matching: find.byType(Divider)),
      findsNWidgets(7),
    );
    final interactive = find.descendant(
      of: pipeline,
      matching: find.byWidgetPredicate(
        (w) =>
            w is Switch ||
            w is IconButton ||
            w is ButtonStyleButton ||
            w is SegmentedButton ||
            w is Slider ||
            w is Checkbox ||
            w is Radio ||
            w is TextField,
      ),
    );
    expect(
      interactive,
      findsNWidgets(2),
      reason:
          'settings-audio-pipeline-group only exposes the default-input action '
          'and the auto-restore guard switch',
    );
    final fixDefault = find.byKey(
      const ValueKey('settings-fix-default-input'),
    );
    expect(
      find.descendant(of: pipeline, matching: fixDefault),
      findsOneWidget,
    );
    final autoRestore = find.byKey(
      const ValueKey('settings-auto-restore-input'),
    );
    expect(
      find.descendant(of: pipeline, matching: autoRestore),
      findsOneWidget,
    );
    expect(
      find.descendant(of: autoRestore, matching: interactive),
      findsOneWidget,
      reason: 'the second interactive control is the guard switch',
    );
    final interactiveWidgets = tester.widgetList(interactive).toList();
    expect(
      interactiveWidgets.any(
        (w) => identical(w, tester.widget(fixDefault)),
      ),
      isTrue,
      reason: 'the default-input action is the only allowed button',
    );

    // The standalone word 「设置」 belongs to navigation only.
    expect(find.text('设置'), findsNothing);
    expect(find.byType(SurfaceCard), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('音频链路区分蓝牙设备、驱动与系统输入', (tester) async {
    // The read-only pipeline group always renders the three facts, so
    // the user can tell the Bluetooth device from the virtual microphone and
    // from the current system default input.
    final c = RecorderController(loadPersistedState: false);
    addTearDown(c.dispose);
    c.updateAudioInputStatus(
      const AudioInputStatus(
        supported: true,
        pluginInstalled: true,
        deviceId: 42,
        isDefault: true,
      ),
    );
    await pumpApp(
      tester,
      const SettingsScreen(),
      c,
      size: const Size(720, 2400),
      scale: 2,
    );

    final pipeline = find.byKey(
      const ValueKey('settings-audio-pipeline-group'),
    );
    for (final label in const ['蓝牙设备', '驱动', '系统输入']) {
      expect(
        find.descendant(of: pipeline, matching: find.text(label)),
        findsOneWidget,
        reason: 'audio pipeline must label the $label row',
      );
    }
    // Virtual microphone + target device + system input all read
    // `soundcore Work` when the HAL device *is* the default input.
    expect(
      find.descendant(of: pipeline, matching: find.text('soundcore Work')),
      findsNWidgets(3),
    );
    expect(
      find.descendant(
        of: pipeline,
        matching: find.text('D3200Mic.driver 已安装'),
      ),
      findsOneWidget,
    );

    // A different default input is identified by the AudioDeviceID comparison
    // (`isDefault == false`), never by comparing the display name.
    c.updateAudioInputStatus(
      const AudioInputStatus(
        supported: true,
        pluginInstalled: true,
        deviceId: 42,
        isDefault: false,
        defaultInputName: 'MacBook Pro 麦克风',
      ),
    );
    await tester.pump();

    expect(
      find.descendant(of: pipeline, matching: find.text('soundcore Work')),
      findsNWidgets(2),
    );
    expect(
      find.descendant(
        of: pipeline,
        matching: find.text('MacBook Pro 麦克风（不是 soundcore Work）'),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('Settings rows keep the compact switch and 32 pt row actions', (
    tester,
  ) async {
    final c = RecorderController(loadPersistedState: false);
    addTearDown(c.dispose);
    await pumpApp(
      tester,
      const SettingsScreen(),
      c,
      size: const Size(720, 4200),
    );

    final startup = find.byKey(const ValueKey('settings-startup-group'));
    final startupRect = tester.getRect(startup);
    for (final key in const [
      'settings-launch-at-login',
      'settings-silent-start',
      'settings-hide-on-close',
    ]) {
      final slot = find.descendant(
        of: find.byKey(ValueKey(key)),
        matching: find.byType(AppSwitch),
      );
      expect(
        tester.getSize(slot),
        const Size(AppLayout.switchSlotWidth, AppLayout.switchSlotHeight),
        reason: '$key keeps the 40 x 24 slot',
      );
      expect(
        tester.getRect(slot).right,
        closeTo(startupRect.right, 0.5),
        reason: '$key track ends on the content column edge',
      );
      // The Material switch keeps its 52 x 40 layout box; the slot scales it
      // down instead of stretching a 48 pt tap target into the row.
      expect(
        tester.getSize(
          find.descendant(of: slot, matching: find.byType(Switch)),
        ),
        const Size(52, 40),
      );
      expect(
        tester.getSize(
          find.descendant(of: slot, matching: find.byType(FittedBox)),
        ),
        const Size(AppLayout.switchSlotWidth, AppLayout.switchSlotHeight),
      );
    }

    // Row titles are the 13/18 600 primary tier, not body-secondary grey.
    final title = tester.widget<Text>(find.text('登录时自动启动'));
    expect(title.style?.fontSize, 13);
    expect(title.style?.fontWeight, FontWeight.w600);
    expect(title.style?.color, AppColors.textPrimary);

    // The two startup rows are separated by 32 pt dividers (16 above/below).
    final dividers = tester
        .widgetList<Divider>(
          find.descendant(of: startup, matching: find.byType(Divider)),
        )
        .toList();
    expect(dividers, hasLength(2));
    for (final divider in dividers) {
      expect(divider.height, AppSpacing.xxl);
    }

    // Diagnostics row actions are the 32 pt tier and the last one ends on the
    // content column's right edge.
    final diagnostics = find.byKey(
      const ValueKey('settings-diagnostics-group'),
    );
    final diagnosticsRect = tester.getRect(diagnostics);
    final copy = find.byKey(const ValueKey('settings-bridge-log-copy'));
    final open = find.byKey(const ValueKey('settings-bridge-log-open'));
    expect(tester.getSize(copy).height, AppLayout.controlMd);
    expect(tester.getSize(open).height, AppLayout.controlMd);
    expect(tester.getRect(open).right, closeTo(diagnosticsRect.right, 0.5));
    expect(tester.getRect(copy).right, lessThan(tester.getRect(open).left));
    expect(tester.takeException(), isNull);
  });

  testWidgets('1180 sidebar shows counts only for non-empty libraries', (
    tester,
  ) async {
    final c = _ShellController()
      ..exportedPaths = const [
        '/tmp/1783917053_third.wav',
        '/tmp/1783917052_second.wav',
        '/tmp/1783917051_first.wav',
      ]
      ..files = [OfflineFileEntry(fileId: 1783917051, sizeBytes: 20)];
    addTearDown(c.dispose);
    await pumpApp(tester, const AppShell(), c, size: const Size(1180, 760));
    await tester.pumpAndSettle();

    final homeCount = tester.widget<Text>(
      find.byKey(const ValueKey('sidebar-count-home')),
    );
    expect(homeCount.data, '3');
    expect(homeCount.style?.fontSize, 11, reason: 'sidebar count is 11 pt');
    final deviceCount = tester.widget<Text>(
      find.byKey(const ValueKey('sidebar-count-device')),
    );
    expect(deviceCount.data, '1');
    expect(deviceCount.style?.fontSize, 11, reason: 'sidebar count is 11 pt');
    expect(tester.takeException(), isNull);

    // Zero counts stay hidden instead of rendering a 「0」 badge.
    final empty = _ShellController();
    addTearDown(empty.dispose);
    await pumpApp(tester, const AppShell(), empty, size: const Size(1180, 760));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('sidebar-count-home')), findsNothing);
    expect(find.byKey(const ValueKey('sidebar-count-device')), findsNothing);
  });

  testWidgets('1024 rail record control follows canStartRecording', (
    tester,
  ) async {
    final c = _ShellController()..startAllowed = true;
    addTearDown(c.dispose);
    await pumpApp(tester, const AppShell(), c, size: const Size(1024, 760));
    await tester.pumpAndSettle();

    const railRecord = ValueKey('rail-record-control');
    expect(find.byKey(railRecord), findsOneWidget);
    // Home's compact record control also says 开始录音; scope the tooltip to
    // the rail so the two entry points stay independently verified.
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('app-navigation-rail')),
        matching: find.byTooltip('开始录音'),
      ),
      findsOneWidget,
    );
    final enabled = tester.widget<IconButton>(find.byKey(railRecord));
    expect(enabled.onPressed, isNotNull);
    final size = tester.getSize(find.byKey(railRecord));
    expect(size.width, 36);
    expect(size.height, 36);

    await tester.tap(find.byKey(railRecord));
    expect(c.startCalls, 1);

    c
      ..startAllowed = false
      ..notifyListeners();
    await tester.pump();
    final disabled = tester.widget<IconButton>(find.byKey(railRecord));
    expect(disabled.onPressed, isNull);
    expect(tester.takeException(), isNull);
  });
}

class _DeviceController extends RecorderController {
  _DeviceController() : super(loadPersistedState: false);

  DeviceInfoModel? deviceInfo;

  @override
  DeviceInfoModel? infoForDevice(String? deviceId) => deviceInfo;

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {}

  @override
  Future<void> refreshFilesOnTabEnter() async {}
}

class _ShellController extends RecorderController {
  _ShellController() : super(loadPersistedState: false);

  bool startAllowed = false;
  int startCalls = 0;

  @override
  bool get canStartRecording => startAllowed;

  @override
  Future<bool> startRecord() async {
    startCalls++;
    return true;
  }

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {}
}
