// Light palette resolution and component-theme tokens.
//
// Pins every AppColors token / legacy alias to the shared AppPalette, the
// complete light ColorScheme and density, the state-colour resolvers of the
// shared component themes, and the WCAG contrast floors of the real hero
// surface pairs (next to the tooltip text pair they are often confused with).

import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// WCAG 2.1 contrast ratio for opaque colours.
double _contrast(Color foreground, Color background) {
  final a = foreground.computeLuminance();
  final b = background.computeLuminance();
  final lighter = a > b ? a : b;
  final darker = a > b ? b : a;
  return (lighter + 0.05) / (darker + 0.05);
}

Future<ThemeData> _pumpLightTheme(WidgetTester tester) async {
  late ThemeData captured;
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light,
      home: Builder(
        builder: (context) {
          captured = Theme.of(context);
          return const SizedBox.shrink();
        },
      ),
    ),
  );
  return captured;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('AppColors exposes every AppPalette token and legacy alias', () {
    expect(AppColors.bgWindow, AppPalette.bgWindow);
    expect(AppColors.bgSidebar, AppPalette.bgSidebar);
    expect(AppColors.bgList, AppPalette.bgList);
    expect(AppColors.surface, AppPalette.surface);
    expect(AppColors.surfaceAlt, AppPalette.surfaceAlt);
    expect(AppColors.hover, AppPalette.hover);
    expect(AppColors.selected, AppPalette.selected);

    expect(AppColors.border, AppPalette.border);
    expect(AppColors.borderStrong, AppPalette.borderStrong);
    expect(AppColors.borderInput, AppPalette.borderInput);

    expect(AppColors.textPrimary, AppPalette.textPrimary);
    expect(AppColors.textSecondary, AppPalette.textSecondary);
    expect(AppColors.textMuted, AppPalette.textMuted);
    expect(AppColors.iconMuted, AppPalette.iconMuted);

    expect(AppColors.accent, AppPalette.accent);
    expect(AppColors.accentHover, AppPalette.accentHover);
    expect(AppColors.accentSoft, AppPalette.accentSoft);
    expect(AppColors.focus, AppPalette.focus);

    expect(AppColors.record, AppPalette.record);
    expect(AppColors.recordFill, AppPalette.recordFill);
    expect(AppColors.success, AppPalette.success);
    expect(AppColors.successFill, AppPalette.successFill);
    expect(AppColors.warning, AppPalette.warning);
    expect(AppColors.warningFill, AppPalette.warningFill);
    expect(AppColors.danger, AppPalette.danger);
    expect(AppColors.dangerFill, AppPalette.dangerFill);

    expect(AppColors.live, AppPalette.live);
    expect(AppColors.waveIdle, AppPalette.waveIdle);
    expect(AppColors.wavePlayed, AppPalette.wavePlayed);
    expect(AppColors.grid, AppPalette.grid);

    expect(AppColors.hero, AppPalette.hero);
    expect(AppColors.onHero, AppPalette.onHero);
    expect(AppColors.onHeroMuted, AppPalette.onHeroMuted);
    expect(AppColors.waveOnHero, AppPalette.waveOnHero);

    // The played-wave colour is the accent token, not a separate swatch.
    expect(AppPalette.wavePlayed, AppPalette.accent);

    // Legacy surface symbols resolve onto the visual-spec tokens.
    expect(AppColors.bg, AppColors.bgWindow);
    expect(AppColors.bgElevated, AppColors.surface);
    expect(AppColors.bgCard, AppColors.surface);
    expect(AppColors.bgCardHover, AppColors.hover);
    expect(AppColors.gradientTop, AppColors.bgWindow);
    expect(AppColors.gradientBottom, const Color(0xFFF2F0EA));

    // Legacy focus and semantic aliases.
    expect(AppColors.borderFocus, AppColors.focus);
    expect(AppColors.borderFocus, AppPalette.focus);
    expect(AppColors.mint, AppColors.success);
    expect(AppColors.amber, AppColors.warning);
    expect(AppColors.coral, AppColors.danger);
    expect(AppColors.violet, AppColors.accent);
    expect(AppColors.accentFill, AppColors.accent);
    expect(AppColors.accentText, AppColors.accent);
    expect(AppColors.mintText, AppColors.success);
    expect(AppColors.amberText, AppColors.warning);
    expect(AppColors.coralText, AppColors.danger);

    // Window panels carry no shadow in the visual spec.
    expect(AppColors.cardShadow, isEmpty);
  });

  testWidgets(
    'AppTheme.light resolves the complete light ColorScheme and density',
    (tester) async {
      final theme = await _pumpLightTheme(tester);
      expect(theme.brightness, Brightness.light);
      expect(theme.visualDensity, VisualDensity.standard);
      expect(theme.scaffoldBackgroundColor, AppColors.bg);

      final scheme = theme.colorScheme;
      expect(scheme.brightness, Brightness.light);

      // Base ColorScheme.light slots.
      expect(scheme.primary, AppColors.accent);
      expect(scheme.onPrimary, Colors.white);
      expect(scheme.secondary, AppColors.success);
      expect(scheme.onSecondary, Colors.white);
      expect(scheme.error, AppColors.danger);
      expect(scheme.onError, Colors.white);
      expect(scheme.surface, AppColors.surface);
      expect(scheme.onSurface, AppColors.textPrimary);

      // Extended slots mapped onto the light palette.
      expect(scheme.primaryContainer, AppColors.accentSoft);
      expect(scheme.onPrimaryContainer, AppColors.accent);
      expect(scheme.secondaryContainer, AppColors.accentSoft);
      expect(scheme.onSecondaryContainer, AppColors.accent);
      expect(scheme.surfaceContainerHighest, AppColors.surfaceAlt);
      expect(scheme.outline, AppColors.border);
      expect(scheme.outlineVariant, AppColors.borderStrong);
      expect(scheme.surfaceTint, Colors.transparent);
      expect(scheme.shadow, Colors.transparent);
    },
  );

  testWidgets(
    'component themes resolve state colours and surfaces from the light palette',
    (tester) async {
      final theme = await _pumpLightTheme(tester);

      // Icon buttons: 40x40 hit box, 18 pt glyph, state foreground/overlay.
      final iconButton = theme.iconButtonTheme.style!;
      expect(
        iconButton.minimumSize!.resolve(<WidgetState>{}),
        const Size(40, 40),
      );
      expect(
        iconButton.padding!.resolve(<WidgetState>{}),
        const EdgeInsets.all(AppSpacing.sm),
      );
      expect(iconButton.iconSize!.resolve(<WidgetState>{}), 18.0);
      expect(
        iconButton.foregroundColor!.resolve(<WidgetState>{WidgetState.disabled}),
        AppColors.textMuted,
      );
      expect(
        iconButton.foregroundColor!.resolve(<WidgetState>{}),
        AppColors.textPrimary,
      );
      expect(
        iconButton.overlayColor!.resolve(<WidgetState>{WidgetState.pressed}),
        AppColors.textPrimary.withValues(alpha: AppOpacity.pressed),
      );
      expect(
        iconButton.overlayColor!.resolve(<WidgetState>{WidgetState.hovered}),
        AppColors.textPrimary.withValues(alpha: AppOpacity.hover),
      );
      expect(iconButton.overlayColor!.resolve(<WidgetState>{}), isNull);
      expect(
        iconButton.overlayColor!.resolve(<WidgetState>{
          WidgetState.pressed,
          WidgetState.hovered,
        }),
        AppColors.textPrimary.withValues(alpha: AppOpacity.pressed),
      );
      final iconShape =
          iconButton.shape!.resolve(<WidgetState>{})! as RoundedRectangleBorder;
      expect(iconShape.borderRadius, AppRadius.controlBorder);

      // Switches: thumb, track and outline resolution per state combination.
      final switchTheme = theme.switchTheme;
      final thumb = switchTheme.thumbColor!;
      expect(
        thumb.resolve(<WidgetState>{
          WidgetState.disabled,
          WidgetState.selected,
        }),
        AppColors.surface,
      );
      expect(
        thumb.resolve(<WidgetState>{WidgetState.disabled}),
        AppColors.borderStrong,
      );
      expect(
        thumb.resolve(<WidgetState>{WidgetState.selected}),
        AppColors.accent,
      );
      expect(thumb.resolve(<WidgetState>{}), AppColors.iconMuted);

      final track = switchTheme.trackColor!;
      expect(
        track.resolve(<WidgetState>{
          WidgetState.disabled,
          WidgetState.selected,
        }),
        AppColors.border,
      );
      expect(
        track.resolve(<WidgetState>{WidgetState.disabled}),
        AppColors.surfaceAlt,
      );
      expect(
        track.resolve(<WidgetState>{WidgetState.selected}),
        AppColors.accentSoft,
      );
      expect(track.resolve(<WidgetState>{}), AppColors.surface);

      final outline = switchTheme.trackOutlineColor!;
      expect(
        outline.resolve(<WidgetState>{WidgetState.disabled}),
        AppColors.border,
      );
      expect(outline.resolve(<WidgetState>{}), AppColors.borderInput);

      // Tooltips: dark textPrimary surface with onHero text.
      final tooltip = theme.tooltipTheme;
      expect(tooltip.waitDuration, const Duration(milliseconds: 500));
      expect(
        tooltip.padding,
        const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: AppSpacing.xs,
        ),
      );
      final tooltipDecoration = tooltip.decoration! as BoxDecoration;
      expect(tooltipDecoration.color, AppColors.textPrimary);
      expect(tooltipDecoration.borderRadius, AppRadius.controlBorder);
      final tooltipText = tooltip.textStyle!;
      expect(tooltipText.fontSize, 12);
      expect(tooltipText.height, closeTo(16 / 12, 1e-9));
      expect(tooltipText.color, AppColors.onHero);

      // Dialogs: surface fill, popover radius and hairline border.
      final dialog = theme.dialogTheme;
      expect(dialog.backgroundColor, AppColors.surface);
      expect(dialog.surfaceTintColor, Colors.transparent);
      expect(dialog.titleTextStyle, AppType.sectionTitle);
      expect(dialog.constraints?.minWidth, 280);
      expect(dialog.constraints?.maxWidth, AppLayout.dialogMaxWidth);
      final dialogShape = dialog.shape! as RoundedRectangleBorder;
      expect(dialogShape.borderRadius, AppRadius.popoverBorder);
      expect(dialogShape.side, const BorderSide(color: AppColors.border));

      // Popup menus: elevated floating surface with the popover shadow.
      final popup = theme.popupMenuTheme;
      expect(popup.color, AppColors.surface);
      expect(popup.surfaceTintColor, Colors.transparent);
      expect(popup.elevation, 8);
      expect(popup.shadowColor, AppShadows.popover.color);
      final popupShape = popup.shape! as RoundedRectangleBorder;
      expect(popupShape.borderRadius, AppRadius.popoverBorder);
      expect(popupShape.side, const BorderSide(color: AppColors.border));

      // Snack bars: flat floating surface with the panel radius.
      final snackBar = theme.snackBarTheme;
      expect(snackBar.backgroundColor, AppColors.surface);
      expect(snackBar.contentTextStyle, AppType.body);
      final snackBarShape = snackBar.shape! as RoundedRectangleBorder;
      expect(snackBarShape.borderRadius, AppRadius.panelBorder);
      expect(snackBarShape.side, const BorderSide(color: AppColors.border));
      expect(snackBar.behavior, SnackBarBehavior.floating);
      expect(snackBar.elevation, 0);
    },
  );

  test('hero surface pairs and tooltip pairing keep their WCAG contrast floors', () {
    expect(
      _contrast(AppColors.onHero, AppColors.hero),
      greaterThanOrEqualTo(4.5),
      reason: 'onHero on hero must stay readable',
    );
    expect(
      _contrast(AppColors.onHeroMuted, AppColors.hero),
      greaterThanOrEqualTo(4.5),
      reason: 'onHeroMuted on hero must stay readable',
    );
    expect(
      _contrast(AppColors.waveOnHero, AppColors.hero),
      greaterThanOrEqualTo(3.0),
      reason: 'waveOnHero is a non-text graphic on hero',
    );
    // The tooltip theme paints onHero text on the textPrimary surface; this is
    // a tooltip pairing, not a hero surface pairing.
    expect(
      _contrast(AppColors.onHero, AppColors.textPrimary),
      greaterThanOrEqualTo(4.5),
      reason: 'onHero on textPrimary (tooltip) must stay readable',
    );
  });
}
