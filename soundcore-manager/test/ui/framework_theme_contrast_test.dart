import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/framework_test_controller.dart';
import '../support/settings_surface_isolation.dart';

/// WCAG 2.1 contrast ratio for opaque colours.
double _contrast(Color foreground, Color background) {
  final a = foreground.computeLuminance();
  final b = background.computeLuminance();
  final lighter = a > b ? a : b;
  final darker = a > b ? b : a;
  return (lighter + 0.05) / (darker + 0.05);
}

Future<void> _pumpShell(
  WidgetTester tester,
  FrameworkTestController controller, {
  Size size = const Size(390, 844),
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

  test('framework text and non-text tokens keep their contrast floors', () {
    const surfaces = <String, Color>{
      'bgWindow': AppColors.bgWindow,
      'bgSidebar': AppColors.bgSidebar,
      'bgList': AppColors.bgList,
      'surface': AppColors.surface,
      'surfaceAlt': AppColors.surfaceAlt,
      'selected': AppColors.selected,
      'accentSoft': AppColors.accentSoft,
    };
    const texts = <String, Color>{
      'textPrimary': AppColors.textPrimary,
      'textSecondary': AppColors.textSecondary,
      'textMuted': AppColors.textMuted,
    };
    for (final surface in surfaces.entries) {
      for (final text in texts.entries) {
        final ratio = _contrast(text.value, surface.value);
        expect(
          ratio,
          greaterThanOrEqualTo(4.5),
          reason:
              '${text.key} on ${surface.key} is ${ratio.toStringAsFixed(2)}:1',
        );
      }
    }

    // Navigation selection and focus states.
    for (final state in <(String, Color, Color)>[
      ('sidebar selected', AppColors.accent, AppColors.selected),
      ('rail selected', AppColors.accent, AppColors.accentSoft),
      ('dock selected', AppColors.accent, AppColors.surface),
      ('sidebar idle', AppColors.textSecondary, AppColors.bgSidebar),
      ('dock idle', AppColors.textSecondary, AppColors.surface),
      ('hero primary text', AppColors.onHero, AppColors.hero),
      ('hero muted text', AppColors.onHeroMuted, AppColors.hero),
      // The tooltip theme paints onHero text on the textPrimary surface, not
      // on the hero surface; this pair is the tooltip, not a hero pairing.
      ('tooltip text on tooltip surface', AppColors.onHero, AppColors.textPrimary),
    ]) {
      final ratio = _contrast(state.$2, state.$3);
      expect(
        ratio,
        greaterThanOrEqualTo(4.5),
        reason: '${state.$1} is ${ratio.toStringAsFixed(2)}:1',
      );
    }

    // Non-text boundaries: focus ring, input borders and icon-only glyphs.
    for (final state in <(String, Color, Color)>[
      ('focus on surface', AppColors.focus, AppColors.surface),
      ('focus on sidebar', AppColors.focus, AppColors.bgSidebar),
      ('focus on list', AppColors.focus, AppColors.bgList),
      ('input border on window', AppColors.borderInput, AppColors.bgWindow),
      ('input border on list', AppColors.borderInput, AppColors.bgList),
      ('iconMuted on window', AppColors.iconMuted, AppColors.bgWindow),
      ('iconMuted on list', AppColors.iconMuted, AppColors.bgList),
      ('iconMuted on surface', AppColors.iconMuted, AppColors.surface),
      ('hero waveform on hero', AppColors.waveOnHero, AppColors.hero),
    ]) {
      final ratio = _contrast(state.$2, state.$3);
      expect(
        ratio,
        greaterThanOrEqualTo(3),
        reason: '${state.$1} is ${ratio.toStringAsFixed(2)}:1',
      );
    }

    // `AppColors.border` is a decorative hairline (not information) and is
    // intentionally not held to 3:1. The shared 14% StatusPill tint keeps its
    // frozen contrast contract; the live take pill is the one AA exception.
    expect(AppColors.border, AppPalette.border);
  });

  test('the dark appearance still resolves to the complete light palette', () {
    expect(AppTheme.light.brightness, Brightness.light);
    expect(AppTheme.dark.brightness, Brightness.light);
    expect(AppTheme.dark.colorScheme.primary, AppColors.accent);
    expect(AppTheme.dark.scaffoldBackgroundColor, AppColors.bg);
    expect(AppTheme.light.visualDensity, VisualDensity.standard);
    expect(AppTheme.dark.visualDensity, VisualDensity.standard);
  });

  testWidgets('ThemeMode.dark and system dark keep the light palette', (
    tester,
  ) async {
    ThemeData? captured;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        darkTheme: AppTheme.dark,
        themeMode: ThemeMode.dark,
        home: Builder(
          builder: (context) {
            captured = Theme.of(context);
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    expect(captured!.brightness, Brightness.light);
    expect(captured!.colorScheme.primary, AppColors.accent);
    expect(captured!.visualDensity, VisualDensity.standard);

    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    captured = null;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        darkTheme: AppTheme.dark,
        themeMode: ThemeMode.system,
        home: Builder(
          builder: (context) {
            captured = Theme.of(context);
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.pump();
    expect(captured!.brightness, Brightness.light);
    expect(captured!.colorScheme.primary, AppColors.accent);
  });

  testWidgets('StatusPill uses the shared pill radius token', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: const Scaffold(
          body: Center(
            child: StatusPill(label: '已连接', color: AppColors.success),
          ),
        ),
      ),
    );
    final container = tester.widget<Container>(
      find
          .descendant(of: find.byType(StatusPill), matching: find.byType(Container))
          .first,
    );
    final decoration = container.decoration! as BoxDecoration;
    expect(decoration.borderRadius, AppRadius.pillBorder);
    expect(decoration.borderRadius, BorderRadius.all(Radius.circular(999)));
  });

  testWidgets('the shell active bar keeps its token padding and spacing', (
    tester,
  ) async {
    expect(AppLayout.activeRecordingBarVerticalPadding, 6);
    final c = FrameworkTestController()
      ..connected = true
      ..showTake(live: true);
    addTearDown(c.dispose);
    await _pumpShell(tester, c);

    final barFinder = find.byKey(const ValueKey('active-recording-bar'));
    expect(barFinder, findsOneWidget);
    final bar = tester.widget<Container>(barFinder);
    expect(
      bar.padding,
      const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppLayout.activeRecordingBarVerticalPadding,
      ),
    );

    // Stacked at 2x: the action Wrap uses the shared 8/4 rhythm.
    await _pumpShell(tester, c, scale: 2);
    final wrapFinder = find.descendant(
      of: barFinder,
      matching: find.byType(Wrap),
    );
    expect(wrapFinder, findsOneWidget);
    final wrap = tester.widget<Wrap>(wrapFinder);
    expect(wrap.spacing, AppSpacing.sm);
    expect(wrap.runSpacing, AppSpacing.xs);
  });

  testWidgets('the compact player keeps its token insets', (tester) async {
    final c = FrameworkTestController()
      ..playingPath = '/tmp/1783917051_音频.opus';
    addTearDown(c.dispose);
    await _pumpShell(tester, c);

    final player = find.byKey(const ValueKey('compact-player'));
    expect(player, findsOneWidget);
    final row = tester.widget<Row>(player);
    final leading = row.children.first;
    expect(leading, isA<SizedBox>());
    expect((leading as SizedBox).width, AppSpacing.md);

    final titlePadding = find.descendant(
      of: player,
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is Padding &&
            widget.padding ==
                const EdgeInsets.symmetric(vertical: AppSpacing.lg),
      ),
    );
    expect(titlePadding, findsOneWidget);
  });
}
