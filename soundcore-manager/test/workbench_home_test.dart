import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/home_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

/// Home (录音库) header contract: one page title, one primary record action,
/// a read-only take pill, and a secondary scan entry while offline.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpHome(
    WidgetTester tester,
    RecorderController controller, {
    Size size = const Size(800, 700),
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
          home: const HomeScreen(),
        ),
      ),
    );
    await tester.pump();
  }

  const recordControl = ValueKey('workbench-record-control');
  const takePill = ValueKey('workbench-take-pill');

  /// The 6 pt state mark inside the library header, selected by its colour.
  Finder statusDot(Color color) => find.descendant(
    of: find.byKey(const ValueKey('workbench-header')),
    matching: find.byWidgetPredicate(
      (w) =>
          w is Container &&
          w.decoration is BoxDecoration &&
          (w.decoration! as BoxDecoration).shape == BoxShape.circle &&
          (w.decoration! as BoxDecoration).color == color,
    ),
  );

  testWidgets('header shows the library title, device state and scan entry', (
    tester,
  ) async {
    final c = _HomeController();
    addTearDown(c.dispose);
    await pumpHome(tester, c);

    expect(find.text('录音库'), findsOneWidget);
    expect(find.text('未连接设备'), findsOneWidget);
    expect(find.text('点「扫描」查找 soundcore Work'), findsOneWidget);
    expect(find.byTooltip('扫描'), findsOneWidget);
    final scan = find.byKey(const ValueKey('workbench-scan'));
    expect(scan, findsOneWidget);
    expect(tester.widget(scan), isA<TextButton>());
    // The secondary scan entry sits before the primary record control, which
    // remains on the content column's right edge.
    expect(tester.getSize(scan).height, AppLayout.controlMd);
    expect(
      tester.getTopRight(scan).dx,
      lessThan(tester.getTopLeft(find.byKey(recordControl)).dx),
    );
    expect(
      tester.getTopRight(find.byKey(recordControl)).dx,
      closeTo(800 - AppSpacing.lg, 0.5),
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('workbench-header')),
        matching: find.text('开始录音'),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('primary record action is 32 pt, guarded and calls startRecord', (
    tester,
  ) async {
    final c = _HomeController()..startAllowed = true;
    addTearDown(c.dispose);
    await pumpHome(tester, c);

    expect(tester.getSize(find.byKey(recordControl)).height, 32);
    final enabled = tester.widget<FilledButton>(find.byKey(recordControl));
    expect(enabled.onPressed, isNotNull);
    await tester.tap(find.byKey(recordControl));
    expect(c.startCalls, 1);

    c
      ..startAllowed = false
      ..notifyListeners();
    await tester.pump();
    final disabled = tester.widget<FilledButton>(find.byKey(recordControl));
    expect(disabled.onPressed, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('live, paused and finalizing takes show only a status pill', (
    tester,
  ) async {
    final c = _HomeController()..startAllowed = true;
    addTearDown(c.dispose);
    await pumpHome(tester, c);

    c.showTake(live: true);
    await tester.pump();
    expect(find.byKey(takePill), findsOneWidget);
    expect(find.text('录音中'), findsOneWidget);
    expect(find.byKey(recordControl), findsNothing);
    expect(find.byTooltip('开始录音'), findsNothing);

    c.showTake(paused: true);
    await tester.pump();
    expect(find.byKey(takePill), findsOneWidget);
    expect(find.text('已暂停'), findsOneWidget);
    expect(find.byKey(recordControl), findsNothing);

    c.showTake(finalizing: true);
    await tester.pump();
    expect(find.byKey(takePill), findsOneWidget);
    expect(find.text('正在保存'), findsOneWidget);
    expect(find.byKey(recordControl), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the live take pill keeps record identity and readable text', (
    tester,
  ) async {
    final c = _HomeController()..startAllowed = true;
    addTearDown(c.dispose);
    await pumpHome(tester, c);

    c.showTake(live: true);
    await tester.pump();

    final pill = tester.widget<StatusPill>(find.byKey(takePill));
    // record stays the identity colour (dot/border/icon); only the live text
    // borrows danger so it clears AA on the opaque recordFill.
    expect(pill.color, AppColors.record);
    expect(pill.fillColor, AppColors.recordFill);
    expect(pill.textColor, AppColors.danger);

    c.showTake(paused: true);
    await tester.pump();
    final paused = tester.widget<StatusPill>(find.byKey(takePill));
    expect(paused.color, AppColors.warning);
    expect(paused.fillColor, isNull, reason: '只有 live 覆盖合成底');
    expect(paused.textColor, isNull, reason: '只有 live 覆盖字色');

    c.showTake(finalizing: true);
    await tester.pump();
    final finalizing = tester.widget<StatusPill>(find.byKey(takePill));
    expect(finalizing.color, AppColors.accent);
    expect(finalizing.fillColor, isNull);
    expect(finalizing.textColor, isNull);

    expect(
      tester.getSize(find.byKey(const ValueKey('workbench-header'))).height,
      68,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a queued start and its cancel are visible in the subtitle', (
    tester,
  ) async {
    final c = _HomeController()
      ..connected = true
      ..startAllowed = true;
    addTearDown(c.dispose);
    await pumpHome(tester, c);

    // A finalizing take's view still reads «正在保存», but the queued start
    // owns the subtitle so it is visible immediately.
    c.showTake(finalizing: true);
    c
      ..queued = true
      ..notifyListeners();
    await tester.pump();
    expect(find.text('正在保存'), findsOneWidget);
    expect(find.text('正在保存上一段，将自动开始'), findsOneWidget);

    // Cancelling clears the queue while the take is still finalizing and the
    // realtime final already replaced statusMessage. The short-lived cancel
    // notice must still win over 「正在保存」/「实时录音已保存…」.
    c
      ..queued = false
      ..cancelNotice = true
      ..statusMessage = '实时录音已保存 202.opus（1.2 KB）'
      ..notifyListeners();
    await tester.pump();
    expect(find.text('正在保存上一段，将自动开始'), findsNothing);
    expect(find.text('已取消自动开始'), findsOneWidget);

    c
      ..cancelNotice = false
      ..notifyListeners();
    await tester.pump();
    expect(find.text('已取消自动开始'), findsNothing);
  });

  testWidgets('finalizing + queued + busy keeps one saving pill and the hint', (
    tester,
  ) async {
    final c = _HomeController()
      ..connected = true
      ..startAllowed = true
      ..phase = AppPhase.busy;
    addTearDown(c.dispose);
    await pumpHome(tester, c);

    c.showTake(finalizing: true);
    c
      ..queued = true
      ..notifyListeners();
    await tester.pump();

    // The take pill is the single «正在保存» copy; the queued start owns the
    // subtitle line with the fact the user needs next.
    expect(find.text('正在保存'), findsOneWidget);
    expect(find.text('正在保存上一段，将自动开始'), findsOneWidget);
    expect(find.byIcon(Icons.save_rounded), findsOneWidget);
    expect(find.byKey(takePill), findsOneWidget);
    expect(find.byKey(recordControl), findsNothing);
    // No second busy/「处理中」/「请稍候」 copy is invented in the header.
    expect(find.textContaining('请稍候'), findsNothing);
    expect(find.textContaining('正在处理'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a non-take busy window keeps its own operation copy', (
    tester,
  ) async {
    final c = _HomeController()
      ..connected = true
      ..startAllowed = true
      ..phase = AppPhase.busy
      ..statusMessage = '正在删除文件…'
      ..deletingDeviceFileIds.add(7);
    addTearDown(c.dispose);
    await pumpHome(tester, c);

    // B4's short 「正在删除…」 belongs to the menu bar only. The workbench
    // keeps the controller's operation line and never borrows menu wording.
    expect(c.busyKind, BusyKind.deleting);
    expect(find.text('正在删除文件…'), findsOneWidget);
    expect(find.text('正在删除…'), findsNothing);
    expect(find.textContaining('请稍候'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a list pane below 360 collapses the action to an icon', (
    tester,
  ) async {
    final c = _HomeController()..startAllowed = true;
    addTearDown(c.dispose);
    await pumpHome(tester, c, size: const Size(320, 740));

    expect(
      find.descendant(
        of: find.byKey(const ValueKey('workbench-header')),
        matching: find.text('开始录音'),
      ),
      findsNothing,
    );
    expect(find.byTooltip('开始录音'), findsOneWidget);
    expect(tester.widget(find.byKey(recordControl)), isA<IconButton>());
    expect(tester.getSize(find.byKey(recordControl)).height, 32);
    expect(find.text('录音库'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a 390 list pane keeps the text record action', (tester) async {
    // 390 - 2*16 = 358 content is below the 360 threshold after padding, but
    // the spec collapses by pane width, so the label must stay visible.
    final c = _HomeController()..startAllowed = true;
    addTearDown(c.dispose);
    await pumpHome(tester, c, size: const Size(390, 740));

    expect(
      find.descendant(
        of: find.byKey(const ValueKey('workbench-header')),
        matching: find.text('开始录音'),
      ),
      findsOneWidget,
    );
    expect(find.byTooltip('开始录音'), findsOneWidget);
    expect(tester.widget(find.byKey(recordControl)), isA<FilledButton>());
    expect(tester.getSize(find.byKey(recordControl)).height, 32);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'header keeps title/device/action on one row and a dot-led subtitle',
    (tester) async {
      final c = _HomeController();
      addTearDown(c.dispose);
      await pumpHome(tester, c, size: const Size(390, 740));

      final title = find.text('录音库');
      final action = find.byKey(recordControl);
      final name = find.text('未连接设备');
      const subtitle = '点「扫描」查找 soundcore Work';

      // Row 1: title, device name, scan and the one primary record action. The
      // old separate 32 pt device row is gone.
      expect(
        (tester.getTopLeft(title).dy - tester.getTopLeft(action).dy).abs(),
        lessThan(20),
      );
      final titleRect = tester.getRect(title);
      final nameRect = tester.getRect(name);
      expect(nameRect.left, greaterThan(titleRect.right));
      expect(
        (nameRect.center.dy - titleRect.center.dy).abs(),
        lessThan(AppSpacing.sm),
      );
      // Row 2: the 20 pt dot leads the subtitle it describes — both share the
      // same centre line — and the text owns the width to its right.
      final contentWidth = 390 - AppSpacing.lg * 2;
      final subtitleRect = tester.getRect(find.text(subtitle));
      expect(subtitleRect.top, greaterThan(nameRect.top));
      expect(
        subtitleRect.width,
        closeTo(contentWidth - AppLayout.statusDotBox - AppSpacing.sm, 0.5),
      );
      expect(
        subtitleRect.left,
        closeTo(AppSpacing.lg + AppLayout.statusDotBox + AppSpacing.sm, 0.5),
      );
      expect(subtitleRect.right, closeTo(390 - AppSpacing.lg, 0.5));
      final dotTarget = find
          .descendant(
            of: find.byWidgetPredicate(
              (w) => w is Tooltip && w.message == '未连接',
            ),
            matching: find.byType(SizedBox),
          )
          .first;
      expect(tester.getRect(dotTarget).left, closeTo(AppSpacing.lg, 0.5));
      expect(
        tester.getCenter(dotTarget).dy,
        closeTo(tester.getCenter(find.text(subtitle)).dy, 0.5),
      );
      expect(
        tester
            .renderObject<RenderParagraph>(find.text(subtitle))
            .didExceedMaxLines,
        isFalse,
      );
      expect(
        tester.getSize(find.byKey(const ValueKey('workbench-header'))).height,
        68,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a take pill drops the status line and keeps the name in row 1', (
    tester,
  ) async {
    final c = _HomeController();
    addTearDown(c.dispose);
    await pumpHome(tester, c, size: const Size(390, 740));

    expect(find.text('点「扫描」查找 soundcore Work'), findsOneWidget);

    c.showTake(live: true);
    await tester.pump();

    expect(find.byKey(takePill), findsOneWidget);
    // The pill already spells the state; neither the dot nor its status line
    // is repeated below, but the name keeps its row-1 slot.
    expect(find.text('点「扫描」查找 soundcore Work'), findsNothing);
    expect(
      find.byWidgetPredicate((w) => w is Tooltip && w.message == '录音中'),
      findsNothing,
    );
    expect(statusDot(AppColors.danger), findsNothing);
    expect(statusDot(AppColors.record), findsNothing);
    expect(
      tester.getRect(find.text('未连接设备')).left,
      greaterThan(tester.getRect(find.text('录音库')).right),
    );
    expect(
      tester.getSize(find.byKey(const ValueKey('workbench-header'))).height,
      68,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('status dot carries tooltip, semantics and a 20 pt target', (
    tester,
  ) async {
    final c = _HomeController();
    addTearDown(c.dispose);
    await pumpHome(tester, c, size: const Size(390, 740));

    // A 6 pt colour dot is not a state on its own. The dot's Tooltip opts out
    // of tooltip semantics (the enclosing Semantics label carries the state),
    // so match the widget instead of find.byTooltip, which reads RawTooltip
    // semantics.
    Finder dotTooltip(String message) =>
        find.byWidgetPredicate((w) => w is Tooltip && w.message == message);
    expect(dotTooltip('未连接'), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == '未连接',
      ),
      findsOneWidget,
    );
    expect(statusDot(AppColors.iconMuted), findsOneWidget);
    final target = find
        .descendant(of: dotTooltip('未连接'), matching: find.byType(SizedBox))
        .first;
    expect(tester.getSize(target), const Size.square(AppLayout.statusDotBox));

    // A connected idle link is the success state.
    c
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        isD3200: true,
      )
      ..notifyListeners();
    await tester.pump();
    expect(dotTooltip('已连接'), findsOneWidget);
    expect(statusDot(AppColors.success), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an unresolved take is a warning dot, never success green', (
    tester,
  ) async {
    final c = _HomeController()
      ..connected = true
      ..takeMayBeOpen = true;
    addTearDown(c.dispose);
    await pumpHome(tester, c, size: const Size(390, 740));

    expect(
      find.byWidgetPredicate((w) => w is Tooltip && w.message == '录音状态待确认'),
      findsOneWidget,
    );
    expect(statusDot(AppColors.warning), findsOneWidget);
    expect(statusDot(AppColors.success), findsNothing);
    expect(find.text('录音状态待确认'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('900x560 at 2.0x keeps the list header intact', (tester) async {
    final c = _HomeController()..startAllowed = true;
    addTearDown(c.dispose);
    await pumpHome(tester, c, size: const Size(900, 560), scale: 2);

    expect(find.byKey(const ValueKey('workbench-header')), findsOneWidget);
    expect(find.text('录音库'), findsOneWidget);
    // A 320 pt list pane collapses the primary action to its icon button.
    expect(tester.widget(find.byKey(recordControl)), isA<IconButton>());
    expect(find.byTooltip('开始录音'), findsOneWidget);
    // The state dot keeps its spelled-out label at the larger scale.
    expect(
      find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == '未连接',
      ),
      findsOneWidget,
    );
    expect(statusDot(AppColors.iconMuted), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a long device name ellipsizes and keeps the battery visible', (
    tester,
  ) async {
    final long = List.filled(20, '很长的设备名称').join();
    final c = _HomeController()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: long,
        rssi: -40,
        isD3200: true,
      )
      ..infoOwner = 'A'
      ..info = DeviceInfoModel(battery: 82);
    addTearDown(c.dispose);
    await pumpHome(tester, c, size: const Size(320, 740));

    expect(
      tester.renderObject<RenderParagraph>(find.text(long)).didExceedMaxLines,
      isTrue,
    );
    expect(find.text('82%'), findsOneWidget);
    expect(find.byTooltip('麦克风电量 82%'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the three-pane list header always uses 16 pt page padding', (
    tester,
  ) async {
    final c = _HomeController();
    addTearDown(c.dispose);

    EdgeInsets headerPadding() =>
        tester
                .widget<Padding>(find.byKey(const ValueKey('workbench-header')))
                .padding
            as EdgeInsets;

    for (final width in [900.0, 1024.0, 1119.0, 1120.0]) {
      await pumpHome(tester, c, size: Size(width, 740));
      expect(headerPadding().left, 16, reason: 'three-pane width $width');
      expect(headerPadding().right, 16, reason: 'three-pane width $width');
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('connected device shows its name, link state and battery', (
    tester,
  ) async {
    final c = _HomeController()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        isD3200: true,
      )
      ..infoOwner = 'A'
      ..info = DeviceInfoModel(battery: 82);
    addTearDown(c.dispose);
    await pumpHome(tester, c);

    expect(find.text('soundcore Work'), findsOneWidget);
    expect(find.text('已连接'), findsOneWidget);
    expect(find.text('82%'), findsOneWidget);
    // The number alone does not say which pack it belongs to.
    expect(find.byTooltip('麦克风电量 82%'), findsOneWidget);
    expect(find.byTooltip('扫描'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('battery belongs only to the displayed device', (tester) async {
    final c = _HomeController()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work A',
        rssi: -40,
        isD3200: true,
      )
      ..infoOwner = 'B'
      ..info = DeviceInfoModel(battery: 82)
      ..lastKnownInfo = null;
    addTearDown(c.dispose);
    await pumpHome(tester, c);

    expect(find.text('soundcore Work A'), findsOneWidget);
    expect(find.text('82%'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('charge-case battery is shown when the mic value is absent', (
    tester,
  ) async {
    final c = _HomeController()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        isD3200: true,
      )
      ..infoOwner = 'A'
      ..info = DeviceInfoModel(boxBattery: 64, boxCharging: true);
    addTearDown(c.dispose);
    await pumpHome(tester, c);

    expect(find.text('64%'), findsOneWidget);
    expect(find.byIcon(Icons.bolt_rounded), findsOneWidget);
    // The fallback to the charge case is spelled out, not a bare percentage.
    expect(find.byTooltip('充电盒电量 64%'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('library keeps the B1 search/tab/row measurements', (
    tester,
  ) async {
    const path = '/tmp/1783917051.wav';
    final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final c = _HomeController()
      ..connected = true
      ..exportedPaths = [path]
      ..files = [file];
    addTearDown(c.dispose);
    await pumpHome(tester, c);

    final searchBox = find
        .ancestor(
          of: find.byKey(const ValueKey('local-recording-search')),
          matching: find.byType(Container),
        )
        .first;
    expect(tester.getSize(searchBox).height, closeTo(28, 0.5));
    expect(tester.getSize(find.byType(TabBar)).height, 32);
    expect(
      tester.getSize(find.byKey(const ValueKey('recording-row-$path'))).height,
      greaterThanOrEqualTo(72),
    );

    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();
    expect(
      tester
          .getSize(find.byKey(ValueKey('device-recording-row-${file.fileId}')))
          .height,
      greaterThanOrEqualTo(56),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('an unseen auto-delete notice sits above the library content', (
    tester,
  ) async {
    final c = _HomeController()..noticeVisible = true;
    addTearDown(c.dispose);
    // Production minimum window with 2.0x text: the long explanation must
    // scroll inside the files header instead of overflowing the page.
    await pumpHome(tester, c, size: const Size(720, 560), scale: 2);

    final banner = find.byKey(const ValueKey('auto-delete-notice'));
    expect(banner, findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('files-header-scroll')),
        matching: banner,
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);

    await tester.tap(find.byTooltip('关闭'));
    await tester.pump();
    expect(c.noticeAckCalls, 1);
    expect(banner, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('settings that were never loaded never show the notice', (
    tester,
  ) async {
    final c = _HomeController();
    addTearDown(c.dispose);
    await pumpHome(tester, c);

    expect(c.shouldShowAutoDeleteNotice, isFalse);
    expect(find.byKey(const ValueKey('auto-delete-notice')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('at 900 wide the notice only occupies the workbench list pane', (
    tester,
  ) async {
    final c = _HomeController()..noticeVisible = true;
    addTearDown(c.dispose);
    await pumpHome(tester, c, size: const Size(900, 600));

    final banner = find.byKey(const ValueKey('auto-delete-notice'));
    expect(banner, findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('workbench-list-pane')),
        matching: banner,
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('workbench-detail-pane')),
        matching: banner,
      ),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a connected device with an unproven bridge shows one notice below the header',
    (tester) async {
      final c = _HomeController()..connected = true;
      addTearDown(c.dispose);
      var health = const BridgeHealth.starting();
      for (final line in const [
        '[Bridge] audio profile=shirt',
        'pcm2blackhole ready: soundcore Work id=42 out=48000Hz/2ch',
      ]) {
        health = nextBridgeHealth(health, line);
      }
      c.updateBridgeHealth(health);

      await pumpHome(tester, c, size: const Size(800, 700));

      final header = find.byKey(const ValueKey('workbench-header'));
      final banner = find.byKey(const ValueKey('workbench-bridge-notice'));
      expect(banner, findsOneWidget);
      final notice = tester.widget<InlineBanner>(banner);
      expect(notice.title, '音频通道尚未接通');
      expect(notice.message, '确认 17890 端口空闲后重试');
      expect(
        find.descendant(of: banner, matching: find.text('音频通道尚未接通')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: banner, matching: find.text('确认 17890 端口空闲后重试')),
        findsOneWidget,
      );
      // The banner sits under the fixed header instead of adding a third line
      // to it.
      expect(tester.getSize(header).height, 68);
      expect(
        tester.getTopLeft(banner).dy,
        greaterThanOrEqualTo(tester.getBottomLeft(header).dy),
      );
      expect(find.byKey(const ValueKey('files')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('an end-to-end ready bridge adds no notice and keeps 「已连接」', (
    tester,
  ) async {
    final c = _HomeController()..connected = true;
    addTearDown(c.dispose);
    c.updateBridgeHealth(
      const BridgeHealth.ready(
        engineAxis: BridgeAxisState.up,
        tcpAxis: BridgeAxisState.up,
        readbackAxis: BridgeAxisState.up,
      ),
    );

    await pumpHome(tester, c);

    expect(find.byKey(const ValueKey('workbench-bridge-notice')), findsNothing);
    expect(find.text('已连接'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('offline or starting bridge states stay silent on Home', (
    tester,
  ) async {
    final offline = _HomeController()..connected = false;
    addTearDown(offline.dispose);
    var health = const BridgeHealth.starting();
    for (final line in const [
      '[Bridge] audio profile=shirt',
      'pcm2blackhole ready: soundcore Work id=42 out=48000Hz/2ch',
    ]) {
      health = nextBridgeHealth(health, line);
    }
    offline.updateBridgeHealth(health);

    await pumpHome(tester, offline);
    expect(find.byKey(const ValueKey('workbench-bridge-notice')), findsNothing);

    // A failed bridge cannot explain anything while no device is connected.
    offline.updateBridgeHealth(
      const BridgeHealth.failed(detail: '音频引擎启动失败，正在重试'),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('workbench-bridge-notice')), findsNothing);
    expect(find.text('音频引擎启动失败，正在重试'), findsNothing);

    // A cold start must not flash a warning before the helper has spoken.
    final starting = _HomeController()..connected = true;
    addTearDown(starting.dispose);
    await pumpHome(tester, starting);
    expect(starting.bridgeHealth.state, BridgeState.starting);
    expect(find.byKey(const ValueKey('workbench-bridge-notice')), findsNothing);
    expect(find.text('已连接'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('transport notices still win over a bridge failure', (
    tester,
  ) async {
    final c = _HomeController()
      ..connected = true
      ..queued = true;
    addTearDown(c.dispose);
    c.updateBridgeHealth(
      const BridgeHealth.failed(detail: '音频引擎启动失败，正在重试'),
    );

    await pumpHome(tester, c);

    expect(find.text('正在保存上一段，将自动开始'), findsOneWidget);
    expect(find.text('音频引擎启动失败，正在重试'), findsOneWidget);
    // The banner still carries the cause; only the one-line subtitle keeps
    // the transport fact.
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('workbench-bridge-notice')),
        matching: find.text('音频引擎启动失败，正在重试'),
      ),
      findsOneWidget,
    );

    // A cancelled queued start is the user's own press; it also outranks the
    // bridge reason in the subtitle.
    c
      ..queued = false
      ..cancelNotice = true
      ..notifyListeners();
    await tester.pump();
    expect(find.text('已取消自动开始'), findsOneWidget);
    expect(find.byKey(const ValueKey('workbench-bridge-notice')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a live take with a failed bridge still explains the reason', (
    tester,
  ) async {
    final c = _HomeController()..connected = true;
    addTearDown(c.dispose);
    const reason = '音频引擎启动失败，正在重试';
    c.updateBridgeHealth(const BridgeHealth.failed(detail: reason));
    c.showTake(live: true);

    await pumpHome(tester, c);

    final header = find.byKey(const ValueKey('workbench-header'));
    expect(
      find.descendant(of: header, matching: find.text(reason)),
      findsOneWidget,
      reason: 'the failed bridge must win over the live-take early return',
    );
    final banner = find.byKey(const ValueKey('workbench-bridge-notice'));
    expect(banner, findsOneWidget);
    expect(
      find.descendant(of: banner, matching: find.text(reason)),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a connected bridge with an unproven engine axis still shows one notice',
    (tester) async {
      final c = _HomeController()..connected = true;
      addTearDown(c.dispose);
      final cases = [
        // `audio profile=` alone: the helper has spoken, but no axis is proven.
        nextBridgeHealth(
          const BridgeHealth.starting(),
          '[Bridge] audio profile=shirt',
        ),
        // TCP is proven; the engine line has not arrived yet.
        const BridgeHealth.ready(tcpAxis: BridgeAxisState.up),
      ];

      for (final health in cases) {
        c.updateBridgeHealth(health);
        await pumpHome(tester, c, size: const Size(800, 700));

        final banner = find.byKey(const ValueKey('workbench-bridge-notice'));
        expect(banner, findsOneWidget, reason: '$health');
        final notice = tester.widget<InlineBanner>(banner);
        expect(notice.title, '音频引擎未就绪');
        expect(notice.message, '等待桥接启动后重试');
        expect(find.text('已连接'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets('the 68 pt header holds at 800/900 with 2.0x text', (
    tester,
  ) async {
    final c = _HomeController()..connected = true;
    addTearDown(c.dispose);

    for (final width in const [800.0, 900.0]) {
      await pumpHome(
        tester,
        c,
        size: Size(width, 700),
        scale: 2,
      );
      expect(
        tester.getSize(find.byKey(const ValueKey('workbench-header'))).height,
        68,
        reason: 'width $width at 2.0x',
      );
      expect(tester.takeException(), isNull, reason: 'width $width at 2.0x');
    }
  });

  testWidgets('a bridge notice fits the 520/720/900 widths at 2.0x', (
    tester,
  ) async {
    final c = _HomeController()..connected = true;
    addTearDown(c.dispose);
    var health = const BridgeHealth.starting();
    for (final line in const [
      '[Bridge] audio profile=shirt',
      'pcm2blackhole ready: soundcore Work id=42 out=48000Hz/2ch',
      '[Bridge] monitor listening on soundcore Work 48000.0Hz/2ch',
    ]) {
      health = nextBridgeHealth(health, line);
    }
    c.updateBridgeHealth(health);

    for (final size in const [
      Size(520, 560),
      Size(720, 560),
      Size(900, 560),
    ]) {
      await pumpHome(tester, c, size: size, scale: 2);
      expect(
        find.byKey(const ValueKey('workbench-bridge-notice')),
        findsOneWidget,
        reason: 'size $size',
      );
      expect(find.byKey(const ValueKey('files')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'size $size');
    }
  });
}

class _HomeController extends RecorderController {
  _HomeController() : super(loadPersistedState: false);

  bool startAllowed = false;
  bool queued = false;
  bool cancelNotice = false;
  bool takeMayBeOpen = false;
  int startCalls = 0;
  String? infoOwner;
  final Map<String, RecordingViewData> views = {};
  RecordingReference? current;

  /// B12: explicit disclosure state; the real loaded/hidden rules live in
  /// `auto_delete_notice_test.dart`.
  bool noticeVisible = false;
  int noticeAckCalls = 0;

  @override
  bool get shouldShowAutoDeleteNotice => noticeVisible;

  @override
  void acknowledgeAutoDeleteNotice() {
    noticeAckCalls++;
    noticeVisible = false;
    notifyListeners();
  }

  /// Mirrors the production owner gate: `info` only answers for the device
  /// that produced it (null owner keeps the legacy unowned-test path).
  @override
  DeviceInfoModel? infoForDevice(String? deviceId) {
    final model = info;
    if (model == null) return null;
    final owner = infoOwner;
    if (owner == null) return model;
    return owner == deviceId ? model : null;
  }

  @override
  bool get canStartRecording => startAllowed;

  @override
  bool get startQueued => queued;

  @override
  bool get startCancelNotice => cancelNotice;

  @override
  Future<bool> startRecord() async {
    startCalls++;
    return true;
  }

  @override
  RecordingReference? get currentRecordingReference => current;

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);

  @override
  bool get deviceTakeMayBeOpen => takeMayBeOpen;

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  void showTake({
    bool live = false,
    bool paused = false,
    bool finalizing = false,
  }) {
    final reference = RecordingReference(sessionId: 'take-${views.length}');
    current = reference;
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
}
