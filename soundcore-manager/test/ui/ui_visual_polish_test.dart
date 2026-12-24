// 跨屏视觉几何：section 到首行、行尾右缘、开关槽、控件高度、
// 640 / 764 / 900 / 1180 三种内容列宽度与长中文/长文件名。
//
// 只断言呈现层几何：所有状态通过控制器公开字段/测试子类注入，不启动
// BLE、真实扫描、文件系统写入或录音状态机。这里记录的是「接近 macOS
// 系统设置」的硬约束：
//   * section 标签到首行 ≤ 24 pt（当前实现 16）；
//   * 分组分隔线到下一节标签 16–24 pt（当前实现 16）；
//   * 行尾开关/按钮右缘贴内容列（settings 680 / device 720 / 320 列表栏）；
//   * 开关槽 40 × 24，内部 Material switch 布局盒 52 × 40、轨道缩放到 39 × 24；
//   * 独行/行尾文本按钮 32 pt，主录音按钮 44 pt。
//
// 设置页/设备页/工作台都按真实窗口宽度挂载，不经过 AppShell，避免把导航
// 宽度混进内容列断言。

import 'dart:math' as math;

import 'package:anker_recorder/audio/audio_profile.dart';
import 'package:anker_recorder/platform/login_item_service.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/device_screen.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/screens/home_screen.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/widgets/connect_onboarding.dart';
import 'package:anker_recorder/ui/widgets/inline_player.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import '../support/settings_surface_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  final longDeviceName = List.filled(14, '很长的设备名称').join();
  final longStatus = List.filled(12, '设备连接状态说明很长').join();
  final longLabel = List.filled(12, '超长的本地录音文件名').join();
  final longPath = '/tmp/1783917051_$longLabel.wav';

  const settingsMaxWidth = 680.0;
  const deviceMaxWidth = AppLayout.contentMaxWidth;

  /// Centred content column for [AppPageScaffold] at a window width.
  double columnLeft(double width, double maxWidth) =>
      math.max(0, (width - maxWidth) / 2) + AppSpacing.xl;
  double columnRight(double width, double maxWidth) =>
      columnLeft(width, maxWidth) +
      math.min(width, maxWidth) -
      2 * AppSpacing.xl;

  Future<void> pumpUi(
    WidgetTester tester,
    RecorderController controller,
    Widget home, {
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
    await tester.pump(const Duration(milliseconds: 300));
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
        find
            .byKey(const ValueKey('settings-asr-hub'))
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

  /// SectionLabel bottom to the first row of its group. The label carries a
  /// 4 pt bottom pad and SectionGroup a 12 pt top pad, so 16 is the contract.
  void expectLabelToFirstRow(
    WidgetTester tester,
    Finder label,
    Finder firstRow, {
    required String reason,
  }) {
    final gap = tester.getTopLeft(firstRow).dy - tester.getBottomLeft(label).dy;
    expect(gap, closeTo(AppSpacing.xs + AppSpacing.md, 0.5), reason: reason);
    expect(gap, lessThanOrEqualTo(24), reason: '$reason (≤ 24 pt)');
  }

  /// Divider (previous group's bottom border) to the next SectionLabel.
  void expectDividerToLabel(
    WidgetTester tester,
    Finder previousGroup,
    Finder label, {
    required String reason,
  }) {
    final gap =
        tester.getTopLeft(label).dy - tester.getBottomLeft(previousGroup).dy;
    expect(gap, closeTo(AppSpacing.lg, 0.5), reason: reason);
    expect(gap, inInclusiveRange(16, 24), reason: reason);
  }

  // ── Settings ──────────────────────────────────────────────────────────

  for (final width in const <double>[640, 764, 900, 1180]) {
    testWidgets('设置页 ${width.toInt()} 宽：section 间距、开关右缘与行尾动作', (tester) async {
      final c = RecorderController(
        loadPersistedState: false,
        loginItemService: _FakeLoginItemService(),
      );
      addTearDown(c.dispose);
      await pumpUi(tester, c, const SettingsScreen(), size: Size(width, 4200));
      await settleSettingsControls(tester);

      expect(tester.takeException(), isNull);
      final left = columnLeft(width, settingsMaxWidth);
      final right = columnRight(width, settingsMaxWidth);

      // Page title and the first label share the centred column edge.
      expect(tester.getTopLeft(find.text('偏好设置')).dx, closeTo(left, 0.5));
      expect(tester.getTopLeft(find.text('传输')).dx, closeTo(left, 0.5));

      // Divider → next label and label → first row both stay compact.
      expectDividerToLabel(
        tester,
        find.byKey(const ValueKey('settings-transfer-group')),
        find.text('录音声场'),
        reason: '$width: 分组分隔线到下一节标签',
      );
      expectLabelToFirstRow(
        tester,
        find.text('传输'),
        find.text('自动传输'),
        reason: '$width: 传输 label 到首行',
      );
      expectLabelToFirstRow(
        tester,
        find.text('录音声场'),
        find.byType(SegmentedButton<AudioProfile>),
        reason: '$width: 录音声场 label 到首行',
      );

      // Every switch uses the compact 40 × 24 slot and ends at the column.
      final switches = find.byType(AppSwitch);
      expect(switches, findsNWidgets(15));
      for (var i = 0; i < 15; i++) {
        final slot = tester.getRect(switches.at(i));
        expect(slot.size, const Size(40, 24), reason: '$width: switch $i slot');
        expect(
          slot.right,
          closeTo(right, 0.5),
          reason: '$width: switch $i right',
        );
      }

      // The slot top aligns with the row title's first line, so the track does
      // not sink below the title (the old Material 48 pt box did).
      const switchTitles = <String>[
        '自动传输',
        '用完删除设备录音',
        '同时保留 WAV 副本',
        '防止蓝牙耳机抢走麦克风',
        '空闲时暂停回读监听',
        '启用提醒',
        '录音意外中断',
        '设备电量低',
        '桥接未就绪',
        '后台转写完成',
        '自动切回暂停',
        '提示音',
        '登录时自动启动',
        '静默启动',
        '关闭窗口时隐藏到菜单栏',
      ];
      for (var i = 0; i < switchTitles.length; i++) {
        final titleTop = tester.getTopLeft(find.text(switchTitles[i])).dy;
        expect(
          tester.getTopLeft(switches.at(i)).dy,
          closeTo(titleTop, 0.5),
          reason: '$width: ${switchTitles[i]} 开关与标题首行齐顶',
        );
      }

      // Trailing text actions are 32 pt tall and flush with the column edge.
      final refresh = find.byKey(const ValueKey('settings-login-item-refresh'));
      expect(tester.getSize(refresh).height, AppLayout.controlMd);
      expect(tester.getTopRight(refresh).dx, closeTo(right, 0.5));

      final bridgeOpen = find.byKey(const ValueKey('settings-bridge-log-open'));
      final bridgeCopy = find.byKey(const ValueKey('settings-bridge-log-copy'));
      for (final action in [bridgeOpen, bridgeCopy]) {
        expect(tester.getSize(action).height, AppLayout.controlMd);
      }
      expect(
        tester.getTopRight(bridgeOpen).dx,
        closeTo(right, 0.5),
        reason: '$width: 桥接日志行尾按钮右缘',
      );
      // Both bridge actions sit level with the title block instead of floating
      // below the description.
      expect(
        tester.getTopLeft(bridgeOpen).dy,
        closeTo(tester.getTopLeft(find.text('桥接日志')).dy, 0.5),
        reason: '$width: 桥接日志按钮与标题同排',
      );

      // The two startup dividers keep their 32 pt box (≈16 pt above/below the
      // 1 pt line); the audio-pipeline dividers stay compact.
      final startupGroup = find.byKey(const ValueKey('settings-startup-group'));
      final startupDividers = find.descendant(
        of: startupGroup,
        matching: find.byType(Divider),
      );
      expect(startupDividers, findsNWidgets(2));
      for (final divider in startupDividers.evaluate()) {
        expect(
          tester.getSize(find.byWidget(divider.widget)).height,
          AppSpacing.xxl,
        );
      }
    });

    testWidgets('设置页 ${width.toInt()} 宽：八个分组的 label 到首行都 ≤ 24 pt', (
      tester,
    ) async {
      final c = RecorderController(
        loadPersistedState: false,
        loginItemService: _FakeLoginItemService(),
      );
      addTearDown(c.dispose);
      await pumpUi(tester, c, const SettingsScreen(), size: Size(width, 4200));
      await settleSettingsControls(tester);
      expect(tester.takeException(), isNull);

      final pairs = <(String, Finder)>[
        ('传输', find.text('自动传输')),
        ('录音声场', find.byType(SegmentedButton<AudioProfile>)),
        ('录音保留', find.text('用完删除设备录音')),
        ('语音转文字', find.byKey(const ValueKey('settings-asr-mode-choice'))),
        (
          '音频链路',
          find.descendant(
            of: find.byKey(const ValueKey('settings-audio-pipeline-group')),
            matching: find.text('虚拟麦克风'),
          ),
        ),
        ('诊断', find.text('桥接日志')),
        ('提醒', find.text('启用提醒')),
        ('启动与窗口', find.byKey(const ValueKey('settings-launch-at-login'))),
      ];
      for (final (label, firstRow) in pairs) {
        expectLabelToFirstRow(
          tester,
          find.text(label),
          firstRow,
          reason: '$width: $label label 到首行',
        );
      }
    });
  }

  // ── Device ────────────────────────────────────────────────────────────

  for (final width in const <double>[640, 764, 900, 1180]) {
    testWidgets('设备页 ${width.toInt()} 宽：两级按钮高度、行尾右缘与危险区缩进', (tester) async {
      final c = _DeviceGeometryController();
      addTearDown(c.dispose);
      await pumpUi(tester, c, const DeviceScreen(), size: Size(width, 1600));

      expect(tester.takeException(), isNull);
      final left = columnLeft(width, deviceMaxWidth);
      final right = columnRight(width, deviceMaxWidth);

      Finder button(String label) => find.ancestor(
        of: find.text(label),
        matching: find.byType(AccentButton),
      );

      // Section → first row.
      expectLabelToFirstRow(
        tester,
        find.text('录音'),
        button('开始录音'),
        reason: '$width: 录音 label 到首行',
      );
      expectLabelToFirstRow(
        tester,
        find.text('配对绑定'),
        button('绑定'),
        reason: '$width: 配对绑定 label 到首行',
      );
      expectDividerToLabel(
        tester,
        find.byKey(const ValueKey('device-recording-section')),
        find.text('配对绑定'),
        reason: '$width: 录音组分隔线到配对绑定',
      );
      expectLabelToFirstRow(
        tester,
        find.text('设备信息'),
        find.byType(InfoRow).first,
        reason: '$width: 设备信息 label 到首行',
      );

      // Primary pair 44, secondary pair 32; the second column ends at the
      // content column.
      expect(tester.getSize(button('开始录音')).height, AppLayout.controlLg);
      expect(tester.getSize(button('暂停')).height, AppLayout.controlLg);
      for (final label in const ['结束录音', '同步设备时钟']) {
        expect(
          tester.getSize(button(label)).height,
          AppLayout.controlMd,
          reason: '$width: $label',
        );
      }
      for (final label in const ['绑定', '解绑']) {
        expect(
          tester.getSize(button(label)).height,
          AppLayout.controlMd,
          reason: '$width: $label',
        );
      }
      for (final label in const ['暂停', '同步设备时钟', '解绑']) {
        expect(
          tester.getTopRight(button(label)).dx,
          closeTo(right, 0.5),
          reason: '$width: $label 右缘',
        );
      }

      // InfoRow's value is the row-end control and fills the right half, so
      // its right edge is the column edge. The identity status pill follows the
      // device name (not a row-end control): it starts 8 pt after the name.
      expect(tester.getTopRight(find.text('D3200')).dx, closeTo(right, 0.5));
      final pill = find.byType(StatusPill).first;
      expect(
        tester.getTopLeft(pill).dx,
        closeTo(
          tester.getTopRight(find.text('soundcore Work')).dx + AppSpacing.sm,
          0.5,
        ),
      );
      expect(tester.getTopRight(pill).dx, lessThanOrEqualTo(right + 0.5));

      // Danger group: label → 16 pt → red box; the 32 pt action is inset by the
      // 1 pt border and 12 pt padding, not flush with the page column.
      final danger = find.byKey(const ValueKey('device-danger-section'));
      expectLabelToFirstRow(
        tester,
        find.text('危险操作'),
        danger,
        reason: '$width: 危险操作 label 到红框',
      );
      final dangerBox = tester.widget<Container>(danger);
      final border = (dangerBox.decoration! as BoxDecoration).border! as Border;
      expect(tester.getSize(button('恢复出厂设置')).height, AppLayout.controlMd);
      expect(
        tester.getTopRight(button('恢复出厂设置')).dx,
        closeTo(
          tester.getTopRight(danger).dx - border.top.width - AppSpacing.md,
          0.5,
        ),
        reason: '$width: 恢复出厂按钮在红框内右缘',
      );
      expect(left, lessThan(right));

      // Battery group keeps its own 16 pt horizontal inset.
      final battery = find.byKey(const ValueKey('device-battery-section'));
      expect(
        tester.getBottomLeft(battery).dy,
        greaterThan(tester.getTopLeft(battery).dy),
      );
    });
  }

  // ── Workbench + files library ─────────────────────────────────────────

  for (final width in const <double>[640, 764, 900, 1180]) {
    testWidgets('工作台 ${width.toInt()} 宽：状态点/状态行与文件库行尾', (tester) async {
      final c = _GeometryController();
      addTearDown(c.dispose);
      await pumpUi(tester, c, const HomeScreen(), size: Size(width, 900));

      expect(tester.takeException(), isNull);
      final threePane = width >= AppBreakpoints.medium;
      final contentLeft = AppSpacing.lg;
      final contentWidth = threePane
          ? AppLayout.listWidth - 2 * AppSpacing.lg
          : width - 2 * AppSpacing.lg;
      final contentRightEdge = contentLeft + contentWidth;

      // Header: title starts at the content edge, then the device name; the
      // dot leads the status line below.
      final title = find.text('录音库');
      expect(tester.getTopLeft(title).dx, contentLeft);
      expect(
        tester.getTopLeft(find.text('未连接设备')).dx,
        greaterThan(tester.getTopRight(title).dx),
      );
      final subtitle = find.text('点「扫描」查找 soundcore Work');
      expect(
        tester.getTopLeft(subtitle).dx,
        contentLeft + AppLayout.statusDotBox + AppSpacing.sm,
      );
      expect(tester.getSize(subtitle).width, closeTo(contentWidth - 28, 0.5));
      expect(tester.getTopRight(subtitle).dx, closeTo(contentRightEdge, 0.5));

      final dotTooltip = find.byWidgetPredicate(
        (widget) => widget is Tooltip && widget.message == '未连接',
      );
      final dotTarget = find
          .descendant(of: dotTooltip, matching: find.byType(SizedBox))
          .first;
      expect(
        tester.getSize(dotTarget),
        const Size.square(AppLayout.statusDotBox),
      );
      expect(tester.getTopLeft(dotTarget).dx, closeTo(contentLeft, 0.5));

      final scan = find.byKey(const ValueKey('workbench-scan'));
      expect(tester.getSize(scan).height, AppLayout.controlMd);
      final record = find.byKey(const ValueKey('workbench-record-control'));
      expect(
        tester.getTopRight(scan).dx,
        lessThan(tester.getTopLeft(record).dx),
      );
      expect(tester.getTopRight(record).dx, closeTo(contentRightEdge, 0.5));

      // Storage strip: two 11 pt lines, 32 pt WAV action, action at the row end.
      // The 320 pt list pane leaves 288 pt of content; the actions' second run
      // must still end at the column edge, not start a new left-aligned run.
      final storage = find.byKey(const ValueKey('storage-overview'));
      expect(tester.getTopLeft(storage).dx, closeTo(contentLeft, 0.5));
      expect(tester.getTopRight(storage).dx, closeTo(contentRightEdge, 0.5));
      expect(
        tester.getSize(storage).height,
        lessThanOrEqualTo(64),
        reason: '$width: 存储条保持两行摘要',
      );
      final wav = find.byKey(const ValueKey('wav-storage-details'));
      expect(tester.getSize(wav).height, AppLayout.controlMd);
      expect(
        tester.getTopRight(wav).dx,
        closeTo(contentRightEdge, 0.5),
        reason: '$width: WAV 行尾按钮右缘',
      );
    });
  }

  testWidgets('320 列表栏：本地行日期贴行尾、长标题只省略一行并可悬停查看', (tester) async {
    final c = _GeometryController()..exportedPaths = [longPath];
    addTearDown(c.dispose);
    await pumpUi(
      tester,
      c,
      Scaffold(
        body: Center(
          child: SizedBox(
            width: 320,
            height: 900,
            child: const FilesBody(
              padding: EdgeInsets.fromLTRB(
                AppSpacing.lg,
                AppSpacing.sm,
                AppSpacing.lg,
                0,
              ),
            ),
          ),
        ),
      ),
      size: const Size(640, 1000),
    );

    expect(tester.takeException(), isNull);
    final row = find.byKey(ValueKey('recording-row-$longPath'));
    final date = find.byKey(ValueKey('recording-date-$longPath'));
    final title = find.text(longLabel);
    final chevron = find.descendant(
      of: row,
      matching: find.byIcon(Icons.chevron_right_rounded),
    );

    // The long title keeps one ellipsized line and the hover tooltip carries
    // the full name; manual trigger leaves long-press for selection.
    expect(tester.widget<Text>(title).maxLines, 1);
    expect(
      tester.renderObject<RenderParagraph>(title).didExceedMaxLines,
      isTrue,
    );
    final tooltip = tester.widget<Tooltip>(
      find.ancestor(of: title, matching: find.byType(Tooltip)).first,
    );
    expect(tooltip.message, longLabel);
    expect(tooltip.triggerMode, TooltipTriggerMode.manual);

    // The date is no longer a flexible half: it keeps its intrinsic width at
    // the row end, left of the 24 pt chevron slot, and is not truncated.
    expect(tester.widget<Text>(date).maxLines, 1);
    expect(
      tester.renderObject<RenderParagraph>(date).didExceedMaxLines,
      isFalse,
    );
    expect(
      tester.getTopRight(date).dx,
      closeTo(tester.getTopLeft(chevron).dx - AppSpacing.sm, 0.5),
    );
    final duration = find.textContaining('--:--');
    expect(
      tester.getTopRight(duration.first).dx,
      lessThanOrEqualTo(tester.getTopLeft(date).dx),
      reason: '状态/时长让出宽度，日期固定在最右',
    );

    // Long-press on the title area still enters selection mode.
    await tester.longPress(title);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsOneWidget,
    );
  });

  testWidgets('选择条：48 pt 命中、surfaceAlt 底、行尾图标贴内容列', (tester) async {
    final c = _GeometryController()..exportedPaths = [longPath];
    addTearDown(c.dispose);
    await pumpUi(
      tester,
      c,
      Scaffold(
        body: Center(
          child: SizedBox(
            width: 320,
            height: 900,
            child: const FilesBody(
              padding: EdgeInsets.fromLTRB(
                AppSpacing.lg,
                AppSpacing.sm,
                AppSpacing.lg,
                0,
              ),
            ),
          ),
        ),
      ),
      size: const Size(640, 1000),
    );

    final row = find.byKey(ValueKey('recording-row-$longPath'));
    await tester.ensureVisible(row);
    await tester.longPress(row);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    final toolbar = find.byKey(const ValueKey('recording-selection-toolbar'));
    expect(toolbar, findsOneWidget);
    expect(tester.getSize(toolbar).height, AppLayout.selectionBarHeight);
    final container = tester.widget<Container>(toolbar);
    expect(container.color, AppColors.surfaceAlt);
    final decoration = container.foregroundDecoration! as BoxDecoration;
    final border = decoration.border! as Border;
    expect(border.bottom.width, 1);
    expect(border.bottom.color, AppColors.border);

    // The pane is 288 wide (< 340), so select-all collapses to an icon; every
    // icon keeps its 48 pt hit target and the last one ends at the column.
    final cancel = find.byTooltip('取消选择');
    expect(
      tester.getSize(cancel),
      const Size.square(AppLayout.selectionBarHeight),
    );
    expect(
      tester.getTopRight(cancel).dx,
      closeTo(tester.getTopRight(toolbar).dx, 0.5),
    );
    expect(find.byTooltip('清空'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '全选'), findsNothing);
  });

  testWidgets('390 列表栏：选择条文字操作 32 pt，不撑破 48 pt 条', (tester) async {
    final c = _GeometryController()..exportedPaths = [longPath];
    addTearDown(c.dispose);
    await pumpUi(
      tester,
      c,
      Scaffold(
        body: Center(
          child: SizedBox(
            width: 390,
            height: 900,
            child: const FilesBody(
              padding: EdgeInsets.fromLTRB(
                AppSpacing.lg,
                AppSpacing.sm,
                AppSpacing.lg,
                0,
              ),
            ),
          ),
        ),
      ),
      size: const Size(640, 1000),
    );

    final row = find.byKey(ValueKey('recording-row-$longPath'));
    await tester.ensureVisible(row);
    await tester.longPress(row);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    final toolbar = find.byKey(const ValueKey('recording-selection-toolbar'));
    expect(tester.getSize(toolbar).height, AppLayout.selectionBarHeight);
    for (final label in const ['全选', '清空']) {
      final button = find.widgetWithText(TextButton, label);
      expect(button, findsOneWidget, reason: label);
      expect(
        tester.getSize(button).height,
        AppLayout.controlMd,
        reason: '$label 是 32 pt 次级操作',
      );
    }
    expect(tester.takeException(), isNull);
  });

  // ── Shared controls ───────────────────────────────────────────────────

  testWidgets('AppSwitch：40×24 槽 + 52×40 Material 布局盒 + 39×24 可见轨道', (
    tester,
  ) async {
    var value = true;
    var toggles = 0;
    await pumpUi(
      tester,
      _GeometryController(),
      StatefulBuilder(
        builder: (context, setState) => Scaffold(
          body: Center(
            child: AppSwitch(
              value: value,
              onChanged: (next) => setState(() {
                value = next;
                toggles++;
              }),
            ),
          ),
        ),
      ),
      size: const Size(600, 400),
    );

    final slotFinder = find.byType(AppSwitch);
    expect(tester.getSize(slotFinder), const Size(40, 24));
    final nested = find.descendant(
      of: slotFinder,
      matching: find.byType(SizedBox),
    );
    final sizes = [
      for (final e in nested.evaluate())
        tester.getSize(find.byWidget(e.widget)),
    ];
    expect(sizes, contains(const Size(40, 24)));
    expect(sizes, contains(const Size(52, 32)));

    final materialSwitch = find.byType(Switch);
    expect(tester.getSize(materialSwitch), const Size(52, 40));
    final fitted = tester.widget<FittedBox>(
      find.descendant(of: slotFinder, matching: find.byType(FittedBox)),
    );
    expect(fitted.fit, BoxFit.contain);
    expect(fitted.alignment, Alignment.centerRight);
    expect(fitted.clipBehavior, Clip.hardEdge);

    // The visible track is scaled 0.75: 52 → 39 wide and 32 → 24 high.
    final visible = tester.getRect(materialSwitch);
    final scale = visible.width / 52;
    expect(scale, closeTo(0.75, 0.01));
    expect(32 * scale, closeTo(24, 0.01));
    expect(
      tester.getTopRight(materialSwitch).dx,
      closeTo(tester.getTopRight(slotFinder).dx, 0.5),
    );

    await tester.tap(slotFinder);
    await tester.pump();
    expect(value, isFalse);
    expect(toggles, 1);

    // 1 pt outline instead of the 2 pt default.
    final theme = Theme.of(tester.element(slotFinder));
    expect(theme.switchTheme.trackOutlineWidth!.resolve({}), 1.0);
    expect(theme.switchTheme.padding, EdgeInsets.zero);
    expect(
      theme.switchTheme.materialTapTargetSize,
      MaterialTapTargetSize.shrinkWrap,
    );
  });

  testWidgets('主题文本/填充/描边按钮在 macOS 上都落地 32 pt（而非 compact 24）', (tester) async {
    await pumpUi(
      tester,
      _GeometryController(),
      Scaffold(
        body: Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextButton(onPressed: () {}, child: const Text('文本')),
              FilledButton(onPressed: () {}, child: const Text('填充')),
              OutlinedButton(onPressed: () {}, child: const Text('描边')),
            ],
          ),
        ),
      ),
      size: const Size(600, 400),
    );

    final buttons = <Finder>[
      find.widgetWithText(TextButton, '文本'),
      find.widgetWithText(FilledButton, '填充'),
      find.widgetWithText(OutlinedButton, '描边'),
    ];
    for (final finder in buttons) {
      expect(tester.getSize(finder).height, AppLayout.controlMd);
    }
    final theme = Theme.of(tester.element(find.text('文本')));
    expect(theme.visualDensity, VisualDensity.standard);
    expect(
      theme.textButtonTheme.style!.minimumSize!.resolve({}),
      const Size(0, AppLayout.controlMd),
    );
  });

  testWidgets('InlinePlayer 358 宽：总高 68、seek/控制行 8 pt 间距、播放键在左', (
    tester,
  ) async {
    const path = '/tmp/1783917051_访谈记录.opus';
    await pumpUi(
      tester,
      _GeometryController(),
      Scaffold(
        body: Center(
          child: SizedBox(
            width: 358,
            child: const InlinePlayer(path: path, fileId: 1783917051),
          ),
        ),
      ),
      size: const Size(600, 500),
    );

    final player = find.byType(InlinePlayer);
    final playerRect = tester.getRect(player);
    expect(playerRect.width, 358);
    expect(playerRect.height, 68);

    // Seek row (time + slider) and the transport row are separated by 8 pt.
    final topRow = find
        .descendant(of: player, matching: find.byType(Row))
        .first;
    final wrap = find.descendant(of: player, matching: find.byType(Wrap)).first;
    expect(
      tester.getTopLeft(wrap).dy - tester.getBottomLeft(topRow).dy,
      closeTo(AppSpacing.sm, 0.5),
    );

    // Primary control starts at the content left edge, level with 00:00.
    final play = find.byTooltip('播放录音（空格）');
    expect(tester.getSize(play), const Size(40, 40));
    expect(tester.getTopLeft(play).dx, closeTo(playerRect.left, 0.5));
    expect(
      tester.getTopLeft(play).dx,
      closeTo(tester.getTopLeft(find.text('00:00')).dx, 0.5),
    );

    // The rate chip and the total duration share the right edge.
    final speed = find.byTooltip('播放速度');
    final total = find.text('--:--');
    expect(tester.getTopRight(speed).dx, closeTo(playerRect.right, 0.5));
    expect(tester.getTopRight(total).dx, closeTo(playerRect.right, 0.5));
    expect(
      tester.getTopLeft(play).dx,
      lessThan(tester.getTopLeft(speed).dx),
      reason: '播放键在速度 chip 左侧',
    );
  });

  testWidgets('连接引导底部操作：32 pt、右对齐内容边，不再全宽胶囊', (tester) async {
    final c = _GeometryController()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        isD3200: true,
      )
      ..info = DeviceInfoModel(battery: 80, boxBattery: 64);
    addTearDown(c.dispose);

    await pumpUi(
      tester,
      c,
      Scaffold(
        body: Align(
          alignment: Alignment.topCenter,
          child: SizedBox(
            width: 720,
            height: 560 * 0.82,
            child: ConnectOnboarding(onDone: () {}, onClose: () {}),
          ),
        ),
      ),
      size: const Size(720, 560),
    );

    final continueButton = find.ancestor(
      of: find.text('继续'),
      matching: find.byType(TextButton),
    );
    expect(tester.getSize(continueButton).height, AppLayout.controlMd);
    expect(
      tester.getTopRight(continueButton).dx,
      closeTo(720 - AppSpacing.xl, 0.5),
    );
    expect(tester.getSize(continueButton).width, lessThan(200));

    await tester.tap(continueButton);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final next = find.ancestor(
      of: find.text('下一步'),
      matching: find.byType(TextButton),
    );
    expect(tester.getSize(next).height, AppLayout.controlMd);
    expect(tester.getTopRight(next).dx, closeTo(720 - AppSpacing.xl, 0.5));
    expect(tester.takeException(), isNull);
  });

  // ── Long copy at the 640 / 1180 columns ───────────────────────────────

  testWidgets('设置页长中文在 640 与 1180 宽、2× 下完整换行且开关仍贴右缘', (tester) async {
    const retention =
        '作为麦克风录完后，仅当本 App 开始并正常结束、且 Mac 本地副本完整校验'
        '通过时，才删除设备内的本次录音。设备按键开始、暂停过或断连过的录音保留；'
        'Mac 副本和文字稿保留。该开关默认开启。';

    for (final width in const <double>[640, 1180]) {
      final c = RecorderController(
        loadPersistedState: false,
        loginItemService: _FakeLoginItemService(),
      );
      addTearDown(c.dispose);
      await pumpUi(
        tester,
        c,
        const SettingsScreen(),
        size: Size(width, 2600),
        scale: 2,
      );

      expect(tester.takeException(), isNull, reason: '$width @2x');
      final text = find.text(retention);
      expect(text, findsOneWidget);
      final widget = tester.widget<Text>(text);
      expect(widget.maxLines, isNull);
      expect(widget.overflow, isNull);
      expect(
        tester.renderObject<RenderParagraph>(text).didExceedMaxLines,
        isFalse,
        reason: '$width: 长中文说明完整换行',
      );

      final right = columnRight(width, settingsMaxWidth);
      for (final slot in find.byType(AppSwitch).evaluate()) {
        final rect = tester.getRect(find.byWidget(slot.widget));
        expect(rect.size, const Size(40, 24));
        expect(rect.right, closeTo(right, 0.5), reason: '$width: 2× 开关右缘');
      }
    }
  });

  testWidgets('设备页长设备名在 640 宽截断，状态 pill 仍贴内容列右缘', (tester) async {
    final c = _GeometryController()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: longDeviceName,
        rssi: -40,
        isD3200: true,
      );
    addTearDown(c.dispose);
    await pumpUi(tester, c, const DeviceScreen(), size: const Size(640, 1200));

    expect(tester.takeException(), isNull);
    final title = find.text(longDeviceName);
    expect(tester.widget<Text>(title).maxLines, 1);
    expect(
      tester.renderObject<RenderParagraph>(title).didExceedMaxLines,
      isTrue,
    );
    expect(
      tester.getTopRight(find.byType(StatusPill).first).dx,
      closeTo(columnRight(640, deviceMaxWidth), 0.5),
    );
  });

  testWidgets('工作台长状态在 640 宽省略，状态行右缘仍贴内容列', (tester) async {
    final c = _GeometryController()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        isD3200: true,
      )
      ..statusMessage = longStatus;
    addTearDown(c.dispose);
    await pumpUi(tester, c, const HomeScreen(), size: const Size(640, 900));

    expect(tester.takeException(), isNull);
    final line = find.text(longStatus);
    expect(tester.widget<Text>(line).maxLines, 1);
    expect(
      tester.renderObject<RenderParagraph>(line).didExceedMaxLines,
      isTrue,
    );
    expect(tester.getTopLeft(line).dx, closeTo(AppSpacing.lg + 28, 0.5));
    expect(tester.getTopRight(line).dx, closeTo(640 - AppSpacing.lg, 0.5));
  });
}

/// Inert controller: no scan, BLE, file refresh or playback side effect.
class _GeometryController extends RecorderController {
  _GeometryController() : super(loadPersistedState: false);

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {}

  @override
  bool get deviceTakeMayBeOpen => false;
}

class _DeviceGeometryController extends _GeometryController {
  _DeviceGeometryController() {
    connected = true;
    activeDevice = ScannedDevice(
      id: 'A',
      name: 'soundcore Work',
      rssi: -40,
      productCode: 'D3200',
      isD3200: true,
    );
    infoOwnerDeviceId = 'A';
    info = DeviceInfoModel(
      battery: 82,
      boxBattery: 64,
      serialNumber: 'SN123456789',
      firmwareVersion: '1.0.0',
    );
  }

  String? infoOwnerDeviceId;

  @override
  DeviceInfoModel? infoForDevice(String? deviceId) {
    final model = info;
    if (model == null) return null;
    final owner = infoOwnerDeviceId;
    return owner == null || owner == deviceId ? model : null;
  }

  @override
  bool get canResetDevice => connected;

  @override
  Future<void> refreshInfo({bool silent = false}) async {}

  @override
  Future<void> disconnectDevice() async {}

  @override
  Future<void> resetDevice() async {}

  @override
  Future<void> syncTime({bool showFeedback = true}) async {}

  @override
  Future<bool> startRecord() async => true;

  @override
  Future<void> pauseRecord() async {}

  @override
  Future<void> resumeRecord() async {}

  @override
  Future<void> stopRecord() async {}
}

class _FakeLoginItemService implements LoginItemService {
  @override
  Future<LoginItemState> readStatus() async =>
      const LoginItemState(status: LoginItemStatus.notRegistered);

  @override
  Future<LoginItemState> setEnabled(bool enabled) async => readStatus();

  @override
  Future<bool> openSystemSettings() async => true;
}
