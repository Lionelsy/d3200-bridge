import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/home/workbench_header.dart';
import 'package:anker_recorder/ui/screens/device_screen.dart';
import 'package:anker_recorder/ui/screens/home_screen.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/framework_test_controller.dart';
import '../support/settings_surface_isolation.dart';

const _navHome = 'nav-home';
const _navDevice = 'nav-device';
const _navSettings = 'nav-settings';
const _navKeys = [_navHome, _navDevice, _navSettings];

Future<void> _pumpShell(
  WidgetTester tester,
  FrameworkTestController controller, {
  required Size size,
  double scale = 1,
  bool disableAnimations = false,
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
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(scale),
            disableAnimations: disableAnimations,
          ),
          child: child!,
        ),
        home: const AppShell(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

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

String? _focusedNavKey() {
  for (final key in _navKeys) {
    if (_focusWithin(find.byKey(ValueKey(key)))) return key;
  }
  return null;
}

Finder _paintedFocusRing(Finder scope) => find.descendant(
  of: scope,
  matching: find.byWidgetPredicate((widget) {
    if (widget is! DecoratedBox) return false;
    final decoration = widget.decoration;
    if (decoration is! BoxDecoration) return false;
    final border = decoration.border;
    return border is Border &&
        border.top.width == 2 &&
        border.top.color == AppColors.focus;
  }),
);

Future<void> _tabUntilFocus(
  WidgetTester tester,
  Finder target, {
  int maxTabs = 80,
}) async {
  for (var i = 0; i < maxTabs; i++) {
    if (_focusWithin(target)) return;
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
  }
  fail('focus did not reach $target within $maxTabs Tab presses');
}

Future<void> _pumpHeader(
  WidgetTester tester,
  FrameworkTestController controller,
  String? subtitle, {
  Size size = const Size(390, 320),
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
        home: Scaffold(
          body: WorkbenchHeader(
            subtitle: subtitle,
            horizontalPadding: AppSpacing.lg,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  const modes = <(String, Size)>[
    ('bottom', Size(390, 844)),
    ('rail', Size(1024, 760)),
    ('sidebar', Size(1180, 760)),
  ];

  testWidgets('navigation uses explicit ordered focus traversal', (
    tester,
  ) async {
    for (final (name, size) in modes) {
      final c = FrameworkTestController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: size);

      final policy = FocusTraversalGroup.of(
        tester.element(find.byKey(const ValueKey(_navHome))),
      );
      expect(
        policy,
        isA<OrderedTraversalPolicy>(),
        reason: '$name shell must declare an explicit ordered traversal group',
      );

      final seenOrder = <String>[];
      final navTabIndex = <String, int>{};
      int? firstContentTab;
      for (var tab = 1; tab <= 80; tab++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        if (_focusWithin(find.byType(HomeScreen)) && firstContentTab == null) {
          firstContentTab = tab;
        }
        final nav = _focusedNavKey();
        if (nav != null && !navTabIndex.containsKey(nav)) {
          navTabIndex[nav] = tab;
          seenOrder.add(nav);
        }
        if (navTabIndex.length == _navKeys.length && firstContentTab != null) {
          break;
        }
      }

      expect(
        seenOrder,
        [_navHome, _navDevice, _navSettings],
        reason: '$name: Tab must visit navigation in product order',
      );
      expect(firstContentTab, isNotNull, reason: '$name: Home must be focusable');
      if (name == 'bottom') {
        expect(
          firstContentTab!,
          lessThan(navTabIndex[_navHome]!),
          reason: 'narrow layout visits content before the dock navigation',
        );
      } else {
        expect(
          navTabIndex[_navSettings]!,
          lessThan(firstContentTab!),
          reason: '$name layout visits all navigation before the content pane',
        );
      }
    }
  });

  testWidgets('real Tab focus paints a visible ring inside every nav form', (
    tester,
  ) async {
    for (final (name, size) in modes) {
      final c = FrameworkTestController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: size);

      final navContainer = switch (name) {
        'sidebar' => find.byKey(const ValueKey('app-sidebar')),
        'rail' => find.byKey(const ValueKey('app-navigation-rail')),
        _ => find.byKey(const ValueKey('bottom-navigation-bar')),
      };
      final navRect = tester.getRect(navContainer);
      final windowSize = tester.view.physicalSize / tester.view.devicePixelRatio;

      for (final key in _navKeys) {
        final item = find.byKey(ValueKey(key));
        await _tabUntilFocus(tester, item);
        expect(_focusedNavKey(), key);

        final ring = find.descendant(
          of: item,
          matching: find.byType(AppFocusRing),
        );
        expect(ring, findsOneWidget);
        expect(tester.widget<AppFocusRing>(ring).focused, isTrue);

        final painted = _paintedFocusRing(item);
        expect(painted, findsOneWidget, reason: '$name $key focus ring');
        final ringRect = tester.getRect(painted);
        if (name == 'rail') {
          expect(ringRect.left, greaterThanOrEqualTo(navRect.left - 0.01));
          expect(ringRect.right, lessThanOrEqualTo(navRect.right + 0.01));
          expect(ringRect.top, greaterThanOrEqualTo(navRect.top - 0.01));
          expect(ringRect.bottom, lessThanOrEqualTo(navRect.bottom + 0.01));
        } else if (name == 'sidebar') {
          expect(ringRect.left, greaterThanOrEqualTo(navRect.left - 0.01));
          expect(ringRect.right, lessThanOrEqualTo(navRect.right + 0.01));
        } else {
          expect(ringRect.left, greaterThanOrEqualTo(0));
          expect(ringRect.right, lessThanOrEqualTo(windowSize.width));
        }
      }
    }
  });

  testWidgets('Enter and Space activate the focused navigation item', (
    tester,
  ) async {
    for (final (name, size) in modes) {
      final c = FrameworkTestController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: size);

      await _tabUntilFocus(tester, find.byKey(const ValueKey(_navDevice)));
      expect(_focusedNavKey(), _navDevice);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(DeviceScreen), findsOneWidget);
      expect(find.byType(HomeScreen), findsNothing);

      await _tabUntilFocus(tester, find.byKey(const ValueKey(_navSettings)));
      expect(_focusedNavKey(), _navSettings);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(tester.takeException(), isNull, reason: name);
    }
  });

  testWidgets('normal motion keeps the standard transition duration', (
    tester,
  ) async {
    for (final (name, size) in modes) {
      final c = FrameworkTestController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: size);

      final navScope = name == 'bottom'
          ? find.byKey(const ValueKey('bottom-navigation-bar'))
          : find.byKey(const ValueKey('nav-home'));
      final container = find.descendant(
        of: navScope,
        matching: find.byType(AnimatedContainer),
      );
      expect(container, findsWidgets);
      for (final widget in tester.widgetList<AnimatedContainer>(container)) {
        expect(widget.duration, AppMotion.standard, reason: name);
      }
      if (name != 'bottom') {
        final materials = find.descendant(
          of: navScope,
          matching: find.byType(Material),
        );
        for (final material in tester.widgetList<Material>(materials)) {
          expect(material.animationDuration, AppMotion.standard, reason: name);
        }
      }
    }

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: Scaffold(body: SurfaceCard(onTap: () {}, child: const Text('卡片'))),
      ),
    );
    final card = find.descendant(
      of: find.byType(SurfaceCard),
      matching: find.byType(AnimatedContainer),
    );
    expect(tester.widget<AnimatedContainer>(card).duration, AppMotion.standard);
  });

  testWidgets('reduced motion zeroes navigation and shared transitions', (
    tester,
  ) async {
    for (final (name, size) in modes) {
      final c = FrameworkTestController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: size, disableAnimations: true);

      final navScope = name == 'bottom'
          ? find.byKey(const ValueKey('bottom-navigation-bar'))
          : find.byKey(const ValueKey('nav-home'));
      final container = find.descendant(
        of: navScope,
        matching: find.byType(AnimatedContainer),
      );
      expect(container, findsWidgets);
      for (final widget in tester.widgetList<AnimatedContainer>(container)) {
        expect(widget.duration, Duration.zero, reason: name);
      }
      if (name != 'bottom') {
        final materials = find.descendant(
          of: navScope,
          matching: find.byType(Material),
        );
        for (final material in tester.widgetList<Material>(materials)) {
          expect(material.animationDuration, Duration.zero, reason: name);
        }
      }
    }

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: child!,
        ),
        home: Scaffold(body: SurfaceCard(onTap: () {}, child: const Text('卡片'))),
      ),
    );
    final card = find.descendant(
      of: find.byType(SurfaceCard),
      matching: find.byType(AnimatedContainer),
    );
    expect(tester.widget<AnimatedContainer>(card).duration, Duration.zero);
  });

  testWidgets('truncated framework labels keep the full text in tooltips', (
    tester,
  ) async {
    final longName = List.filled(8, '超长设备名称').join();
    final c = FrameworkTestController()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: longName,
        rssi: -40,
        isD3200: true,
      );
    addTearDown(c.dispose);
    await _pumpShell(tester, c, size: const Size(1180, 760));

    final headerName = find.descendant(
      of: find.byKey(const ValueKey('workbench-header')),
      matching: find.text(longName),
    );
    expect(headerName, findsOneWidget);
    expect(
      tester.renderObject<RenderParagraph>(headerName).didExceedMaxLines,
      isTrue,
    );
    final headerTooltip = find.ancestor(
      of: headerName,
      matching: find.byType(Tooltip),
    );
    expect(headerTooltip, findsOneWidget);
    expect(tester.widget<Tooltip>(headerTooltip).message, longName);

    final sidebarName = find.descendant(
      of: find.byKey(const ValueKey('app-sidebar')),
      matching: find.text(longName),
    );
    expect(sidebarName, findsOneWidget);
    expect(
      tester.renderObject<RenderParagraph>(sidebarName).didExceedMaxLines,
      isTrue,
    );
    final sidebarTooltip = find.ancestor(
      of: sidebarName,
      matching: find.byType(Tooltip),
    );
    expect(sidebarTooltip, findsOneWidget);
    expect(tester.widget<Tooltip>(sidebarTooltip).message, longName);
  });

  testWidgets('the compact player shows its full title as a tooltip', (
    tester,
  ) async {
    final longTitle = List.filled(8, '超长中文录音文件名').join();
    final path = '/tmp/1783917051_$longTitle.opus';
    final c = FrameworkTestController()..playingPath = path;
    addTearDown(c.dispose);
    await _pumpShell(tester, c, size: const Size(390, 844));

    final player = find.byKey(const ValueKey('compact-player'));
    expect(player, findsOneWidget);
    final title = find.descendant(of: player, matching: find.text(longTitle));
    expect(title, findsOneWidget);
    final text = tester.widget<Text>(title);
    expect(text.maxLines, 1);
    expect(text.overflow, TextOverflow.ellipsis);
    expect(tester.renderObject<RenderParagraph>(title).didExceedMaxLines, isTrue);

    final tooltip = find.ancestor(of: title, matching: find.byType(Tooltip));
    expect(tooltip, findsOneWidget);
    expect(tester.widget<Tooltip>(tooltip).message, longTitle);
  });

  testWidgets('the status line only adds a tooltip when it truncates', (
    tester,
  ) async {
    final c = FrameworkTestController()..connected = true;
    addTearDown(c.dispose);
    final longStatus = List.filled(14, '设备连接状态说明很长').join();

    await _pumpHeader(tester, c, longStatus);
    final status = find.text(longStatus);
    expect(status, findsOneWidget);
    expect(tester.renderObject<RenderParagraph>(status).didExceedMaxLines, isTrue);
    final statusTooltip = find.ancestor(
      of: status,
      matching: find.byType(Tooltip),
    );
    expect(statusTooltip, findsOneWidget);
    expect(tester.widget<Tooltip>(statusTooltip).message, longStatus);

    final dotTooltip = find.byWidgetPredicate(
      (widget) => widget is Tooltip && widget.message == '已连接',
    );
    expect(dotTooltip, findsOneWidget);
    expect(tester.widget<Tooltip>(dotTooltip).excludeFromSemantics, isTrue);
    expect(tester.widget<Tooltip>(dotTooltip).message, isNot(longStatus));
  });

  testWidgets('short or matching status labels do not duplicate tooltips', (
    tester,
  ) async {
    final c = FrameworkTestController()..connected = true;
    addTearDown(c.dispose);

    await _pumpHeader(tester, c, '已连接');
    final connectedTooltip = find.byWidgetPredicate(
      (widget) => widget is Tooltip && widget.message == '已连接',
    );
    expect(connectedTooltip, findsOneWidget);
    expect(tester.widget<Tooltip>(connectedTooltip).excludeFromSemantics, isTrue);
    expect(
      find.ancestor(
        of: find.text('已连接'),
        matching: find.byType(Tooltip),
      ),
      findsNothing,
    );

    c.takeMayBeOpen = true;
    await _pumpHeader(tester, c, '录音状态待确认');
    final unknownTooltip = find.byWidgetPredicate(
      (widget) => widget is Tooltip && widget.message == '录音状态待确认',
    );
    expect(unknownTooltip, findsOneWidget);
    expect(tester.widget<Tooltip>(unknownTooltip).excludeFromSemantics, isTrue);
    expect(
      find.ancestor(
        of: find.text('录音状态待确认'),
        matching: find.byType(Tooltip),
      ),
      findsNothing,
    );

    c
      ..connected = false
      ..takeMayBeOpen = false
      ..phase = AppPhase.connecting;
    await _pumpHeader(tester, c, '正在连接…');
    expect(
      find.ancestor(
        of: find.text('正在连接…'),
        matching: find.byType(Tooltip),
      ),
      findsNothing,
    );
    expect(
      find.byWidgetPredicate(
        (widget) => widget is Tooltip && widget.message == '正在连接…',
      ),
      findsNothing,
    );
  });

  testWidgets('the stop button resolves a muted disabled foreground', (
    tester,
  ) async {
    final c = FrameworkTestController()
      ..connected = true
      ..stopAllowed = false
      ..showTake(live: true);
    addTearDown(c.dispose);
    await _pumpShell(tester, c, size: const Size(390, 844));

    final stop = find.byKey(const ValueKey('active-recording-bar-stop'));
    expect(stop, findsOneWidget);
    final icon = find.descendant(of: stop, matching: find.byType(Icon));
    final disabledButton = tester.widget<IconButton>(stop);
    expect(disabledButton.onPressed, isNull);
    expect(disabledButton.tooltip, '结束录音');
    expect(IconTheme.of(tester.element(icon)).color, AppColors.textMuted);
    expect(
      disabledButton.style,
      isNotNull,
      reason: 'the stop control must declare its disabled foreground',
    );
    expect(
      disabledButton.style!.foregroundColor!.resolve(<WidgetState>{
        WidgetState.disabled,
      }),
      AppColors.textMuted,
    );
    expect(
      disabledButton.style!.foregroundColor!.resolve(<WidgetState>{}),
      AppColors.record,
    );

    c
      ..stopAllowed = true
      ..notifyListeners();
    await tester.pumpAndSettle();
    expect(tester.widget<IconButton>(stop).onPressed, isNotNull);
    expect(IconTheme.of(tester.element(icon)).color, AppColors.record);
  });

  testWidgets('framework icon buttons all carry a non-empty tooltip', (
    tester,
  ) async {
    void expectTooltips(Finder scope) {
      final buttons = find.descendant(
        of: scope,
        matching: find.byType(IconButton),
      );
      for (final widget in tester.widgetList<IconButton>(buttons)) {
        expect(
          widget.tooltip,
          isNotNull,
          reason: 'every icon-only framework button needs a tooltip',
        );
        expect(widget.tooltip!.trim(), isNotEmpty);
      }
    }

    for (final (name, size) in modes) {
      final c = FrameworkTestController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: size);
      final navContainer = switch (name) {
        'sidebar' => find.byKey(const ValueKey('app-sidebar')),
        'rail' => find.byKey(const ValueKey('app-navigation-rail')),
        _ => find.byKey(const ValueKey('bottom-navigation-bar')),
      };
      expectTooltips(navContainer);
    }

    final c = FrameworkTestController()
      ..connected = true
      ..showTake(live: true)
      ..playingPath = '/tmp/1783917051_音频.opus';
    addTearDown(c.dispose);
    await _pumpShell(tester, c, size: const Size(390, 844));
    expectTooltips(find.byKey(const ValueKey('active-recording-bar')));
    expectTooltips(find.byKey(const ValueKey('compact-player')));

    final offline = FrameworkTestController();
    addTearDown(offline.dispose);
    await _pumpShell(tester, offline, size: const Size(320, 740));
    expectTooltips(find.byKey(const ValueKey('workbench-header')));

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: Scaffold(
          body: InlineBanner(message: '提示', onDismiss: () {}),
        ),
      ),
    );
    expectTooltips(find.byType(InlineBanner));
  });

  testWidgets('AppFocusRing default keeps the outside 2 px ring', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: const Scaffold(
          body: Center(
            child: SizedBox(
              width: 200,
              height: 80,
              child: AppFocusRing(
                focused: true,
                borderRadius: AppRadius.controlBorder,
                child: SizedBox.expand(),
              ),
            ),
          ),
        ),
      ),
    );
    final ring = _paintedFocusRing(find.byType(AppFocusRing));
    expect(ring, findsOneWidget);
    final anchor = tester.getRect(find.byType(AppFocusRing));
    final rect = tester.getRect(ring);
    expect(rect.left, anchor.left - 4);
    expect(rect.top, anchor.top - 4);
    expect(rect.right, anchor.right + 4);
    expect(rect.bottom, anchor.bottom + 4);
  });
}
