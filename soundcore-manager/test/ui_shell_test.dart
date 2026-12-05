// R11: shell-level presentation — activity bar states, Home header truth and
// shared banner accessibility.
//
// The shell consumes controller getters plus the shared presentation helpers;
// the controller subclass below only exposes state, never a BLE link.

import 'dart:async';

import 'package:anker_recorder/platform/library_search_focus.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/home_screen.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/ui/widgets/scan_sheet.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:provider/provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpShell(
    WidgetTester tester,
    RecorderController controller, {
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
          home: const AppShell(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  _ShellController controller() {
    final c = _ShellController();
    addTearDown(c.dispose);
    return c;
  }

  Finder barKey(String suffix) =>
      find.byKey(ValueKey('active-recording-bar-$suffix'));

  testWidgets('a live take shows the bar with pause and stop controls', (
    tester,
  ) async {
    final c = controller()
      ..connected = true
      ..showTake(live: true);
    await pumpShell(tester, c);

    expect(find.byKey(const ValueKey('active-recording-bar')), findsOneWidget);
    expect(find.text('录音中 · 打开'), findsOneWidget);
    expect(barKey('pause'), findsOneWidget);
    expect(find.byTooltip('暂停录音'), findsOneWidget);
    expect(barKey('stop'), findsOneWidget);
    expect(find.byTooltip('结束录音'), findsOneWidget);
    expect(barKey('resume'), findsNothing);
    expect(barKey('connect'), findsNothing);

    await tester.tap(barKey('pause'));
    await tester.tap(barKey('stop'));
    expect(c.pauseCalls, 1);
    expect(c.stopCalls, 1);
  });

  testWidgets('paused online offers resume and stop, never pause', (
    tester,
  ) async {
    final c = controller()
      ..connected = true
      ..resumeAllowed = true
      ..showTake(paused: true);
    await pumpShell(tester, c);

    expect(find.text('录音已暂停 · 打开'), findsOneWidget);
    expect(barKey('resume'), findsOneWidget);
    expect(find.text('继续'), findsOneWidget);
    expect(barKey('stop'), findsOneWidget);
    expect(barKey('pause'), findsNothing);
    expect(barKey('connect'), findsNothing);

    await tester.tap(barKey('resume'));
    await tester.tap(barKey('stop'));
    expect(c.resumeCalls, 1);
    expect(c.stopCalls, 1);
  });

  testWidgets('paused offline routes to reconnect instead of dead controls', (
    tester,
  ) async {
    final c = controller()
      ..connected = false
      ..showTake(paused: true);
    await pumpShell(tester, c);

    expect(find.text('录音已暂停 · 打开'), findsOneWidget);
    expect(barKey('connect'), findsOneWidget);
    expect(find.text('连接设备'), findsOneWidget);
    expect(barKey('resume'), findsNothing);
    expect(barKey('stop'), findsNothing);
    expect(barKey('pause'), findsNothing);

    c.scanCalls = 0;
    await tester.tap(barKey('connect'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(c.scanCalls, greaterThanOrEqualTo(1));
    expect(find.byType(ScanDevicesSheet), findsOneWidget);
  });

  testWidgets('reconnecting an offline paused take restores resume and stop', (
    tester,
  ) async {
    final c = controller()
      ..connected = false
      ..resumeAllowed = true
      ..showTake(paused: true);
    await pumpShell(tester, c);
    expect(barKey('connect'), findsOneWidget);
    expect(barKey('resume'), findsNothing);
    expect(barKey('stop'), findsNothing);

    // The link comes back: the same paused take must leave the recovery-only
    // state and offer both continue and end.
    c
      ..connected = true
      ..notifyListeners();
    await tester.pump();
    expect(barKey('connect'), findsNothing);
    expect(barKey('resume'), findsOneWidget);
    expect(barKey('stop'), findsOneWidget);

    await tester.tap(barKey('resume'));
    await tester.tap(barKey('stop'));
    expect(c.resumeCalls, 1);
    expect(c.stopCalls, 1);
  });

  testWidgets(
    'an unknown take is actionable online and recovery-only offline',
    (tester) async {
      final c = controller()
        ..connected = true
        ..unknownTake = true
        ..showTake();
      await pumpShell(tester, c);

      expect(find.text('录音状态待确认 · 打开'), findsOneWidget);
      expect(barKey('stop'), findsOneWidget);
      expect(barKey('resume'), findsNothing);
      expect(barKey('pause'), findsNothing);
      expect(barKey('connect'), findsNothing);
      await tester.tap(barKey('stop'));
      expect(c.stopCalls, 1);

      c
        ..connected = false
        ..notifyListeners();
      await tester.pump();
      expect(find.text('录音状态待确认 · 打开'), findsOneWidget);
      expect(barKey('connect'), findsOneWidget);
      expect(barKey('stop'), findsNothing);
    },
  );

  testWidgets('a finalizing take keeps a visible bar without live actions', (
    tester,
  ) async {
    final c = controller()
      ..connected = true
      ..showTake(finalizing: true);
    await pumpShell(tester, c);

    expect(find.byKey(const ValueKey('active-recording-bar')), findsOneWidget);
    expect(find.text('正在保存 · 打开'), findsOneWidget);
    for (final suffix in const ['pause', 'resume', 'stop', 'connect']) {
      expect(barKey(suffix), findsNothing);
    }
    // Tapping the label still opens the take without pretending it is done.
    await tester.tap(find.text('正在保存 · 打开'));
    await tester.pumpAndSettle();
    expect(find.byType(RecordingDetailScreen), findsOneWidget);
  });

  testWidgets('a legacy audio-locked view keeps the activity bar', (
    tester,
  ) async {
    final c = controller()..connected = true;
    const reference = RecordingReference(sessionId: 'legacy');
    c
      ..current = reference
      ..views[reference.key] = const RecordingViewData(
        reference: reference,
        title: '当前录音',
        text: '',
        audioLocked: true,
      );
    await pumpShell(tester, c);

    expect(find.byKey(const ValueKey('active-recording-bar')), findsOneWidget);
    expect(find.text('打开录音'), findsOneWidget);

    // Opening the take as a full route removes the dock rather than stacking
    // the tab bar and a second bottom inset under the pushed detail screen.
    await tester.tap(find.text('打开录音'));
    await tester.pumpAndSettle();
    expect(find.byType(RecordingDetailScreen), findsOneWidget);
    expect(find.byKey(const ValueKey('active-recording-bar')), findsNothing);
    expect(find.byKey(const ValueKey('bottom-navigation-bar')), findsNothing);
  });

  testWidgets('the narrow dock is one surface with a single bottom inset', (
    tester,
  ) async {
    final c = controller()
      ..connected = true
      ..resumeAllowed = true
      ..showTake(paused: true);
    tester.view.padding = const FakeViewPadding(bottom: 34);
    addTearDown(tester.view.resetPadding);
    await pumpShell(tester, c, size: const Size(390, 844));

    final bar = find.byKey(const ValueKey('active-recording-bar'));
    final nav = find.byKey(const ValueKey('bottom-navigation-bar'));
    expect(bar, findsOneWidget);
    expect(nav, findsOneWidget);
    expect(tester.takeException(), isNull);

    // Activity bar and tab bar are two rows of one dock surface: the nearest
    // Material above both is the same bgCard dock, and neither child paints a
    // background or a second border of its own.
    final dockBar = _nearestMaterial(tester, bar);
    final dockNav = _nearestMaterial(tester, nav);
    expect(
      identical(dockBar, dockNav),
      isTrue,
      reason: 'the bar and the tab bar must share the shell dock Material',
    );
    expect(dockBar.color, AppColors.bgCard);
    final barBox = tester.widget<Container>(bar);
    expect(
      barBox.decoration,
      isNull,
      reason: 'the activity bar no longer paints its own top border',
    );
    final navDecoration =
        tester.widget<Container>(nav).decoration! as BoxDecoration;
    expect(navDecoration.borderRadius, isNull);
    final navBorder = navDecoration.border! as Border;
    expect(navBorder.top.color, AppColors.border);
    expect(navBorder.top.width, 1);

    // The dock owns the safe area once: the tab bar ends 34 pt above the
    // window bottom and the activity bar sits directly on top of it.
    expect(tester.getBottomLeft(nav).dy, 844 - 34);
    expect(tester.getBottomLeft(bar).dy, tester.getTopLeft(nav).dy);
    final barSafeAreas = find.ancestor(
      of: bar,
      matching: find.byType(SafeArea),
    );
    final navSafeAreas = find.ancestor(
      of: nav,
      matching: find.byType(SafeArea),
    );
    expect(barSafeAreas, findsOneWidget);
    expect(navSafeAreas, findsOneWidget);
    expect(
      identical(
        tester.widget<SafeArea>(barSafeAreas),
        tester.widget<SafeArea>(navSafeAreas),
      ),
      isTrue,
      reason: 'one SafeArea pads the whole dock instead of one per row',
    );
    expect(tester.widget<SafeArea>(barSafeAreas).top, isFalse);
    expect(tester.getTopLeft(nav).dx, 0);
    expect(tester.getTopRight(nav).dx, 390);
    expect(tester.getBottomLeft(find.byWidget(dockBar)).dy, 844);

    // Both dock rows span the window; the bar's own 8 pt padding is the only
    // horizontal inset, so the label starts at 8 and the trailing stop target
    // ends at 382 instead of floating 12 pt inside a raised card.
    expect(tester.getTopLeft(bar).dx, 0);
    expect(tester.getTopRight(bar).dx, 390);
    final labelButton = find.ancestor(
      of: find.text('录音已暂停 · 打开'),
      matching: find.byType(TextButton),
    );
    expect(labelButton, findsOneWidget);
    expect(tester.getTopLeft(labelButton).dx, AppSpacing.sm);
    expect(tester.getTopRight(barKey('stop')).dx, 390 - AppSpacing.sm);
  });

  testWidgets('an idle narrow tab emits no dock band above the tab bar', (
    tester,
  ) async {
    final c = controller();
    await pumpShell(tester, c, size: const Size(390, 844));
    await tester.tap(find.byKey(const ValueKey('nav-settings')));
    await tester.pumpAndSettle();

    final nav = find.byKey(const ValueKey('bottom-navigation-bar'));
    expect(nav, findsOneWidget);
    expect(find.byKey(const ValueKey('active-recording-bar')), findsNothing);
    expect(find.byKey(const ValueKey('compact-player')), findsNothing);

    // With no take and no playback the dock is exactly the 56 pt tab bar:
    // the shared bgCard surface starts where the bar starts, so the shell
    // never paints an empty white strip between the page and the tabs.
    final dock = _nearestMaterial(tester, nav);
    expect(dock.color, AppColors.bgCard);
    expect(
      tester.getTopLeft(find.byWidget(dock)).dy,
      closeTo(tester.getTopLeft(nav).dy, 0.5),
      reason: 'no empty dock row may sit above the bottom navigation',
    );
    expect(
      tester.getBottomLeft(find.byWidget(dock)).dy,
      closeTo(tester.getBottomLeft(nav).dy, 0.5),
    );
    expect(tester.takeException(), isNull);
  });

  // Page header contract at every navigation shape: the title and the state
  // line share the pane's 16 pt inset, the trailing action ends on the pane's
  // right content edge, and a long Chinese device name ellipsizes instead of
  // pushing that action out of the column. At 900 the pane is the fixed 320 pt
  // list beside the 64 pt rail; at 1180 it sits beside the 200 pt sidebar.
  for (final scenario in <(String, Size, double, double, double)>[
    ('bottom', const Size(390, 844), 1, 16, 374),
    ('bottom@2x', const Size(390, 844), 2, 16, 374),
    ('rail', const Size(900, 600), 1, 80, 368),
    ('sidebar', const Size(1180, 760), 1, 216, 504),
  ]) {
    testWidgets('the ${scenario.$1} page header keeps one content column', (
      tester,
    ) async {
      final longName = List.filled(6, '超长设备名称').join();
      final c = controller()
        ..lastKnownDevice = ScannedDevice(
          id: 'A',
          name: longName,
          rssi: -70,
          isD3200: true,
        );
      await pumpShell(tester, c, size: scenario.$2, scale: scenario.$3);
      expect(tester.takeException(), isNull);

      final header = find.byKey(const ValueKey('workbench-header'));
      final title = find.descendant(of: header, matching: find.text('录音库'));
      expect(tester.getTopLeft(title).dx, scenario.$4);

      final scan = find.byKey(const ValueKey('workbench-scan'));
      expect(scan, findsOneWidget);
      final record = find.byKey(const ValueKey('workbench-record-control'));
      expect(
        tester.getTopRight(record).dx,
        closeTo(scenario.$5, 0.5),
        reason: 'the primary record action keeps the content column edge',
      );
      expect(
        tester.getTopRight(scan).dx,
        lessThan(tester.getTopLeft(record).dx),
      );
      if (scenario.$3 == 1) {
        expect(
          tester.getSize(scan).height,
          AppLayout.controlMd,
          reason: 'the header scan action is a 32 pt secondary control',
        );
      }

      // The long name keeps one line and gives way to the scan action.
      final name = find.descendant(of: header, matching: find.text(longName));
      expect(
        tester.renderObject<RenderParagraph>(name).didExceedMaxLines,
        isTrue,
        reason: 'the long Chinese device name must ellipsize in the header',
      );
      expect(tester.getTopRight(name).dx, lessThanOrEqualTo(scenario.$5));

      // The 20 pt status-dot target leads its own line at the left edge; the
      // state text starts 28 pt in and ends on the same right edge as the
      // title row's trailing action.
      final dot = find.descendant(
        of: header,
        // The dot deliberately excludes its tooltip from semantics, so the
        // shared byTooltip finder (which reads RawTooltip semantics) cannot
        // see it; match the material Tooltip itself instead.
        matching: find.byWidgetPredicate(
          (widget) => widget is Tooltip && widget.message == '未连接',
        ),
      );
      expect(tester.getSize(dot), const Size.square(AppLayout.statusDotBox));
      expect(tester.getTopLeft(dot).dx, scenario.$4);
      final status = find.descendant(of: header, matching: find.text('上次连接'));
      expect(
        tester.getTopLeft(status).dx,
        scenario.$4 + AppLayout.statusDotBox + AppSpacing.sm,
      );
      expect(tester.getTopRight(status).dx, closeTo(scenario.$5, 0.5));
    });
  }

  testWidgets('the library keeps its 72 pt row density at min and default', (
    tester,
  ) async {
    final c = controller()
      ..exportedPaths = List.generate(
        20,
        (i) => '/tmp/${1783917051 + i}_会议${i + 1}.wav',
      );

    int fullyVisibleRows() {
      final viewport = tester.getRect(find.byType(TabBarView));
      final rows = find.byWidgetPredicate((w) {
        final key = w.key;
        if (key is! ValueKey<String>) return false;
        return key.value.startsWith('recording-row-') &&
            !key.value.startsWith('recording-row-selection-bar-');
      });
      var full = 0;
      for (final element in rows.evaluate()) {
        final rect = tester.getRect(
          find.byElementPredicate((candidate) => candidate == element),
        );
        if (rect.top >= viewport.top - 0.5 &&
            rect.bottom <= viewport.bottom + 0.5) {
          full++;
        }
      }
      return full;
    }

    await pumpShell(tester, c, size: const Size(720, 560));
    expect(fullyVisibleRows(), greaterThanOrEqualTo(4));

    await pumpShell(tester, c, size: const Size(1180, 760));
    expect(fullyVisibleRows(), greaterThanOrEqualTo(6));
  });

  testWidgets('the shell stays overflow-free at 720x560 with 2.0x text', (
    tester,
  ) async {
    // A2 only claims "no overflow" at 2x: compactStorage intentionally turns
    // off when textScaler(13) > 18, so the four-row density claim belongs to
    // 1x only.
    final empty = controller();
    await pumpShell(tester, empty, size: const Size(720, 560), scale: 2);
    expect(tester.takeException(), isNull);

    final full = controller()
      ..connected = true
      ..exportedPaths = List.generate(
        20,
        (i) => '/tmp/${1783917051 + i}_会议${i + 1}.wav',
      )
      ..files = [
        for (var i = 0; i < 3; i++)
          OfflineFileEntry(fileId: 1700000000 + i, sizeBytes: 160),
      ];
    await pumpShell(tester, full, size: const Size(720, 560), scale: 2);
    expect(tester.takeException(), isNull);

    // The device tab is the densest row (two 48 pt actions); it must build
    // without overflowing too, even if 2x rows are below the fold.
    await tester.tap(find.text('设备端 (3)'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('Home header tells the truth for every link/take state', (
    tester,
  ) async {
    final c = controller();
    await pumpShell(tester, c);

    // No device, no remembered unit: ask to scan.
    expect(find.text('未连接设备'), findsOneWidget);
    expect(find.text('点「扫描」查找 soundcore Work'), findsOneWidget);
    expect(find.byTooltip('扫描'), findsOneWidget);

    // A remembered unit is not presented as connected.
    c
      ..lastKnownDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -70,
        isD3200: true,
      )
      ..notifyListeners();
    await tester.pump();
    expect(find.text('soundcore Work'), findsOneWidget);
    expect(find.text('上次连接'), findsOneWidget);

    c
      ..phase = AppPhase.connecting
      ..notifyListeners();
    await tester.pump();
    expect(find.text('正在连接…'), findsOneWidget);

    c
      ..phase = AppPhase.scanning
      ..notifyListeners();
    await tester.pump();
    expect(find.text('正在扫描附近设备…'), findsOneWidget);

    c
      ..phase = AppPhase.idle
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        isD3200: true,
      )
      ..notifyListeners();
    await tester.pump();
    expect(find.text('已连接'), findsOneWidget);
    expect(find.byTooltip('扫描'), findsNothing);

    // Stale playback messages never become the idle subtitle.
    c
      ..statusMessage = '正在播放 今日会议'
      ..notifyListeners();
    await tester.pump();
    expect(find.text('已连接'), findsOneWidget);
    expect(find.textContaining('正在播放'), findsNothing);

    // Real status/error copy is shown.
    c
      ..statusMessage = '实时录音已保存 1783917051.wav（12.0 KB）'
      ..notifyListeners();
    await tester.pump();
    expect(find.text('实时录音已保存 1783917051.wav（12.0 KB）'), findsOneWidget);

    // The take state outranks any stale status line.
    c.showTake(paused: true);
    await tester.pump();
    expect(find.text('已暂停'), findsOneWidget);
    expect(find.textContaining('实时录音已保存'), findsNothing);
    expect(find.text('录音已暂停 · 打开'), findsOneWidget);

    c
      ..unknownTake = true
      ..showTake();
    await tester.pump();
    expect(find.text('录音状态待确认'), findsOneWidget);

    c.showTake(live: true);
    await tester.pump();
    expect(
      find.textContaining('已暂停'),
      findsNothing,
      reason: 'live wins over the leftover unknown flag and shows no subtitle',
    );
    expect(find.text('录音中 · 打开'), findsOneWidget);
  });

  testWidgets('Home shows the files error banner with details and dismiss', (
    tester,
  ) async {
    final c = controller()
      ..connected = true
      ..statusMessage = null
      ..errorMessage = List.filled(20, '文件列表加载失败').join();
    await pumpShell(tester, c);

    expect(find.byKey(const ValueKey('files-error-banner')), findsOneWidget);
    expect(find.byTooltip('关闭'), findsOneWidget);
    expect(find.text('详情'), findsOneWidget);

    await tester.tap(find.text('详情'));
    await tester.pumpAndSettle();
    expect(find.text('错误详情'), findsOneWidget);
    expect(find.textContaining('文件列表加载失败'), findsWidgets);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('关闭'));
    await tester.pump();
    expect(c.errorMessage, isNull);
    expect(find.byKey(const ValueKey('files-error-banner')), findsNothing);
  });

  testWidgets('the empty local library is explicit, never fake rows', (
    tester,
  ) async {
    final c = controller()..connected = false;
    await pumpShell(tester, c);

    expect(find.text('暂无本地录音'), findsOneWidget);
    expect(find.textContaining('下载录音'), findsNothing);
    expect(
      find.byKey(const ValueKey('recording-row-/tmp/none.wav')),
      findsNothing,
    );
  });

  testWidgets('⌘F returns from Settings to the Home search field', (
    tester,
  ) async {
    final c = controller();
    await pumpShell(tester, c);
    await tester.tap(find.byKey(const ValueKey('nav-settings')));
    await tester.pumpAndSettle();
    expect(find.text('偏好设置'), findsOneWidget);

    LibrarySearchFocus.request();
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('workbench-header')), findsOneWidget);
    final field = find.byKey(const ValueKey('local-recording-search'));
    final editable = find.descendant(
      of: field,
      matching: find.byType(EditableText),
    );
    expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue);
  });

  testWidgets(
    'the settings tab exposes the retention switch and transfer state',
    (tester) async {
      final c = controller()
        ..connected = true
        ..autoTransferActiveState = true;
      await pumpShell(tester, c);

      await tester.tap(find.byKey(const ValueKey('nav-settings')));
      await tester.pumpAndSettle();
      expect(find.text('录音保留'), findsOneWidget);
      expect(find.text('用完删除设备录音'), findsOneWidget);
      // B12: the subtitle must describe the existing delete scope precisely.
      for (final phrase in const [
        '仅当本 App 开始并正常结束',
        'Mac 本地副本完整校验通过',
        '设备按键开始、暂停过或断连过的录音保留',
        'Mac 副本和文字稿保留',
        '该开关默认开启',
      ]) {
        expect(
          find.textContaining(phrase),
          findsWidgets,
          reason: 'retention subtitle must contain "$phrase"',
        );
      }
      expect(find.text('正在传输设备端未导出录音…'), findsOneWidget);
      expect(find.text('录音声场'), findsOneWidget);

      final retention = find.byKey(
        const ValueKey('settings-device-retention-group'),
      );
      final toggle = tester.widget<Switch>(
        find.descendant(of: retention, matching: find.byType(Switch)),
      );
      expect(toggle.value, isTrue);
      toggle.onChanged?.call(false);
      await tester.pump();
      expect(c.autoDeleteDeviceRecordings, isFalse);

      // Back to the library keeps working.
      await tester.tap(find.byKey(const ValueKey('nav-home')));
      await tester.pumpAndSettle();
      expect(find.byType(HomeScreen), findsOneWidget);
      expect(find.text('首页'), findsOneWidget);
    },
  );

  // Long Chinese titles must stay inside the row column instead of widening
  // the list; the 320 pt list pane and the narrow single column share the
  // same 16 pt inset.
  for (final (name, size, rowLeft, rowRight) in const [
    ('bottom', Size(390, 844), 16.0, 374.0),
    ('sidebar', Size(1180, 760), 216.0, 504.0),
  ]) {
    testWidgets('a long Chinese file name ellipsizes in the $name list', (
      tester,
    ) async {
      final longTitle = List.filled(5, '超长中文录音文件名').join();
      final path = '/tmp/1783917051_$longTitle.opus';
      final c = controller()..exportedPaths = [path];
      await pumpShell(tester, c, size: size);
      expect(tester.takeException(), isNull);

      final row = find.byKey(ValueKey('recording-row-$path'));
      expect(row, findsOneWidget);
      final rowRect = tester.getRect(row);
      expect(rowRect.left, rowLeft);
      expect(rowRect.right, rowRight);
      final title = find.descendant(of: row, matching: find.text(longTitle));
      expect(title, findsOneWidget);
      expect(
        tester.renderObject<RenderParagraph>(title).didExceedMaxLines,
        isTrue,
        reason: 'a 45-character title must ellipsize in one line',
      );
      expect(tester.getTopRight(title).dx, lessThanOrEqualTo(rowRight));
    });
  }

  testWidgets(
    'InlineBanner is a live region with a bounded, closable message',
    (tester) async {
      tester.view.physicalSize = const Size(320, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var dismissed = 0;
      var details = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2)),
            child: child!,
          ),
          home: Scaffold(
            body: InlineBanner(
              title: '同步失败',
              message: List.filled(40, '设备未确认').join(),
              maxLines: 3,
              onDismiss: () => dismissed++,
              onDetails: () => details++,
            ),
          ),
        ),
      );

      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is Semantics && widget.properties.liveRegion == true,
        ),
        findsOneWidget,
      );
      final message = tester.widget<Text>(
        find.text(List.filled(40, '设备未确认').join()),
      );
      expect(message.maxLines, 3);
      expect(message.overflow, TextOverflow.ellipsis);
      expect(find.byTooltip('关闭'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('详情'));
      await tester.tap(find.byTooltip('关闭'));
      expect(details, 1);
      expect(dismissed, 1);
    },
  );

  for (final variant in [
    (const Size(320, 740), 2.0),
    (const Size(320, 740), 1.0),
  ]) {
    testWidgets('the activity bar fits ${variant.$1} at ${variant.$2}x', (
      tester,
    ) async {
      final c = controller()
        ..connected = true
        ..resumeAllowed = true
        ..showTake(paused: true);
      // Give the Home header a long device name to ellipsize as well.
      c.activeDevice = ScannedDevice(
        id: 'A',
        name: List.filled(12, 'soundcore Work ').join(),
        rssi: -40,
        isD3200: true,
      );
      await pumpShell(tester, c, size: variant.$1, scale: variant.$2);

      expect(tester.takeException(), isNull);
      expect(find.text('录音已暂停 · 打开'), findsOneWidget);
      expect(barKey('resume'), findsOneWidget);
      expect(barKey('stop'), findsOneWidget);

      if (variant.$2 > 1.3) {
        // Stacked: the controls move below the label instead of squeezing it.
        expect(
          tester.getTopLeft(barKey('resume')).dy,
          greaterThanOrEqualTo(
            tester.getBottomLeft(find.text('录音已暂停 · 打开')).dy,
          ),
        );
      } else {
        expect(
          tester.getCenter(barKey('resume')).dy,
          closeTo(tester.getCenter(find.text('录音已暂停 · 打开')).dy, 8),
        );
      }
      // Both layouts keep the trailing control on the bar's 8 pt inset.
      expect(
        tester.getTopRight(barKey('stop')).dx,
        variant.$1.width - AppSpacing.sm,
      );
      await tester.tap(barKey('resume'));
      expect(c.resumeCalls, 1);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('position ticks never rebuild the shell; playing edges do', (
    tester,
  ) async {
    final sources = _PlaybackSources();
    final c = _ShellController(playbackStreams: sources.streams);
    addTearDown(c.dispose);
    addTearDown(sources.close);
    // A loaded (paused) track makes the compact player visible. This is the
    // shell surface that reads playingPath/isPlaying on every build.
    c
      ..playingPath = '/tmp/1783917009.wav'
      ..duration = const Duration(seconds: 61);
    await pumpShell(tester, c);
    expect(find.byKey(const ValueKey('compact-player')), findsOneWidget);
    expect(find.byTooltip('继续播放'), findsOneWidget);

    c.recordingViews = 0;
    for (var i = 1; i <= 10; i++) {
      sources.position.add(Duration(milliseconds: 120 * i));
      // First pump delivers the stream event, second rebuilds if the
      // ValueNotifier marked anything dirty (nothing should, in the shell).
      await tester.pump();
      await tester.pump();
    }
    expect(
      c.recordingViews,
      0,
      reason:
          'the shell watches the controller; a position tick must not trigger '
          'its recordingView/projection work',
    );

    // A real playing edge still reaches the shell and flips the transport.
    c.recordingViews = 0;
    sources.playerState.add(PlayerState(true, ProcessingState.ready));
    await tester.pump();
    await tester.pump();
    expect(
      c.recordingViews,
      greaterThan(0),
      reason: 'play/pause remains a global notify edge',
    );
    expect(find.byTooltip('暂停播放'), findsOneWidget);
    expect(find.byTooltip('继续播放'), findsNothing);

    // The shell must still drop the compact player on a real stop; this uses
    // the production stopPlayback, not a test double.
    await c.stopPlayback();
    await tester.pump();
    expect(find.byKey(const ValueKey('compact-player')), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

class _ShellController extends RecorderController {
  _ShellController({super.playbackStreams})
    : super(loadPersistedState: false);

  final views = <String, RecordingViewData>{};
  RecordingReference? current;
  bool live = false;
  bool unknownTake = false;
  bool resumeAllowed = false;
  bool autoTransferActiveState = false;

  int recordingViews = 0;

  int pauseCalls = 0;
  int resumeCalls = 0;
  int stopCalls = 0;
  int scanCalls = 0;

  @override
  RecordingReference? get currentRecordingReference => current;

  @override
  RecordingViewData recordingView(RecordingReference reference) {
    recordingViews++;
    return views[reference.key] ?? super.recordingView(reference);
  }

  @override
  bool get isLiveSession => live;

  @override
  bool get deviceTakeMayBeOpen => unknownTake;

  @override
  bool get canResumeRecording => resumeAllowed;

  /// The bar's stop entry is enabled whenever it is shown; busy/offline
  /// disabling is covered by the controller/menu contract tests.
  @override
  bool get canStopRecording => true;

  @override
  bool get autoTransferActive => autoTransferActiveState;

  void showTake({
    bool live = false,
    bool paused = false,
    bool finalizing = false,
  }) {
    final reference = RecordingReference(sessionId: 'take-${views.length}');
    current = reference;
    this.live = live;
    recording = live;
    views[reference.key] = RecordingViewData(
      reference: reference,
      title: '当前录音',
      text: '',
      live: live,
      paused: paused,
      finalizing: finalizing,
      audioLocked: live || paused || finalizing,
    );
    notifyListeners();
  }

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {}

  @override
  Future<void> startScan() async {
    scanCalls++;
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
  Future<void> stopRecord() async {
    stopCalls++;
  }
}

/// The nearest [Material] ancestor of [finder]; used to prove the activity bar
/// and the tab bar are rows of the same shell dock instead of separate cards.
Material _nearestMaterial(WidgetTester tester, Finder finder) {
  Material? result;
  tester.element(finder).visitAncestorElements((element) {
    final widget = element.widget;
    if (widget is Material) {
      result = widget;
      return false;
    }
    return true;
  });
  return result!;
}

/// Four broadcast streams wired through the production `_wirePlayer` seam, so
/// the shell test drives the same listeners production installs and never the
/// host `AudioPlayer`'s idle events.
class _PlaybackSources {
  final playerState = StreamController<PlayerState>.broadcast();
  final position = StreamController<Duration>.broadcast();
  final duration = StreamController<Duration?>.broadcast();
  final processingState = StreamController<ProcessingState>.broadcast();

  PlaybackStreams get streams => PlaybackStreams(
    playerState: playerState.stream,
    position: position.stream,
    duration: duration.stream,
    processingState: processingState.stream,
  );

  Future<void> close() async {
    await playerState.close();
    await position.close();
    await duration.close();
    await processingState.close();
  }
}
