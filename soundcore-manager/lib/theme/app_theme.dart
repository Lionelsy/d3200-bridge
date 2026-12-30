import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';

import 'app_tokens.dart';

/// Light design system for D3200 Bridge.
///
/// Visual-spec values live in [AppPalette]; this class keeps the symbol
/// names (100+ call sites) and adds semantic aliases. Do not rename the old
/// symbols — only their values change.
///
/// These are the frozen **light** values kept for source compatibility and
/// existing light-theme tests. Theme-aware UI must read
/// `context.appColors` ([AppThemeColors]) instead so dark mode works.
class AppColors {
  AppColors._();

  // Window / surfaces.
  static const bgWindow = AppPalette.bgWindow;
  static const bgSidebar = AppPalette.bgSidebar;
  static const bgList = AppPalette.bgList;
  static const surface = AppPalette.surface;
  static const surfaceAlt = AppPalette.surfaceAlt;
  static const segmentTrack = AppPalette.segmentTrack;
  static const segmentThumb = AppPalette.segmentThumb;
  static const readingHighlight = AppPalette.readingHighlight;
  static const textBody = AppPalette.textBody;
  static const stopAction = AppPalette.stopAction;
  static const surfaceRaised = AppPalette.surfaceRaised;
  static const reader = AppPalette.reader;
  static const accentStrong = AppPalette.accentStrong;
  static const onAccent = AppPalette.onAccent;
  static const onRecord = AppPalette.onRecord;
  static const hover = AppPalette.hover;
  static const selected = AppPalette.selected;

  // Legacy surface symbols.
  static const bg = bgWindow;
  static const bgElevated = surface;
  static const bgCard = surface;
  static const bgCardHover = hover;
  static const gradientTop = bgWindow;
  static const gradientBottom = AppPalette.gradientBottom;

  // Lines.
  static const border = AppPalette.border;
  static const borderStrong = AppPalette.borderStrong;
  static const borderInput = AppPalette.borderInput;

  // Text and icons.
  static const textPrimary = AppPalette.textPrimary;
  static const textSecondary = AppPalette.textSecondary;
  static const textMuted = AppPalette.textMuted;
  static const iconMuted = AppPalette.iconMuted;

  // Brand / interaction.
  static const accent = AppPalette.accent;
  static const accentHover = AppPalette.accentHover;
  static const accentSoft = AppPalette.accentSoft;
  static const borderFocus = AppPalette.focus;
  static const focus = AppPalette.focus;

  // Semantics.
  static const record = AppPalette.record;
  static const recordText = stopAction;
  static const dangerText = stopAction;
  static const recordFill = AppPalette.recordFill;
  static const success = AppPalette.success;
  static const successFill = AppPalette.successFill;
  static const warning = AppPalette.warning;
  static const warningFill = AppPalette.warningFill;
  static const danger = AppPalette.danger;
  static const dangerFill = AppPalette.dangerFill;

  // Audio.
  static const live = AppPalette.live;
  static const waveIdle = AppPalette.waveIdle;
  static const wavePlayed = AppPalette.wavePlayed;
  static const grid = AppPalette.grid;

  // Hero (live).
  static const hero = AppPalette.hero;
  static const onHero = AppPalette.onHero;
  static const onHeroMuted = AppPalette.onHeroMuted;
  static const waveOnHero = AppPalette.waveOnHero;

  // Legacy semantic names map onto visual-spec values.
  static const mint = success;
  static const amber = warning;
  static const coral = danger;
  static const violet = accent;

  // Legacy "text/fill" aliases kept for source compatibility. The accent,
  // success and warning can be used directly. Small red labels use stopAction.
  static const accentFill = accent;
  static const accentText = accent;
  static const mintText = success;
  static const amberText = warning;
  static const coralText = stopAction;

  /// Window panels have no shadow in the visual spec. The symbol stays so
  /// `SurfaceCard` and other call sites keep compiling.
  static const List<BoxShadow> cardShadow = <BoxShadow>[];
}

class AppTheme {
  AppTheme._();

  static ButtonStyle _buttonStyle({
    required Color foreground,
    required Color overlayBase,
    Color? background,
    Color? hoverBackground,
    Color? side,
    double height = AppLayout.controlMd,
  }) {
    return ButtonStyle(
      minimumSize: WidgetStatePropertyAll(Size(0, height)),
      // macOS defaults to VisualDensity.compact (-8 pt), which would shrink
      // every themed button below its token height; pin the declared height.
      visualDensity: VisualDensity.standard,
      padding: const WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: AppSpacing.md),
      ),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      textStyle: const WidgetStatePropertyAll(AppType.button),
      foregroundColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.disabled)
            ? foreground.withValues(alpha: AppOpacity.disabled)
            : foreground,
      ),
      backgroundColor: background == null
          ? null
          : WidgetStateProperty.resolveWith((states) {
              if (states.contains(WidgetState.disabled)) {
                return background.withValues(alpha: AppOpacity.disabled);
              }
              if (hoverBackground != null &&
                  states.contains(WidgetState.hovered)) {
                return hoverBackground;
              }
              return background;
            }),
      overlayColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.pressed)) {
          return overlayBase.withValues(alpha: AppOpacity.pressed);
        }
        if (states.contains(WidgetState.hovered)) {
          return overlayBase.withValues(alpha: AppOpacity.hover);
        }
        return null;
      }),
      side: side == null
          ? null
          : WidgetStateProperty.resolveWith(
              (states) => BorderSide(
                color: states.contains(WidgetState.disabled)
                    ? side.withValues(alpha: AppOpacity.disabled)
                    : side,
              ),
            ),
      shape: const WidgetStatePropertyAll(
        RoundedRectangleBorder(borderRadius: AppRadius.controlBorder),
      ),
    );
  }

  static ThemeData _build({
    required AppThemeColors colors,
    required Brightness brightness,
  }) {
    final isDark = brightness == Brightness.dark;
    final colorScheme =
        (isDark ? const ColorScheme.dark() : const ColorScheme.light())
            .copyWith(
              primary: colors.accent,
              onPrimary: colors.onAccent,
              secondary: colors.success,
              onSecondary: colors.onAccent,
              error: colors.danger,
              onError: colors.onRecord,
              errorContainer: colors.dangerFill,
              onErrorContainer: colors.dangerText,
              surface: colors.surface,
              onSurface: colors.textPrimary,
              primaryContainer: colors.accentSoft,
              onPrimaryContainer: colors.accent,
              secondaryContainer: colors.accentSoft,
              onSecondaryContainer: colors.accent,
              surfaceContainerLowest: colors.bgWindow,
              surfaceContainerLow: colors.bgList,
              surfaceContainer: colors.surface,
              surfaceContainerHigh: colors.segmentThumb,
              surfaceContainerHighest: colors.surfaceRaised,
              onSurfaceVariant: colors.textSecondary,
              outline: colors.border,
              outlineVariant: colors.borderStrong,
              surfaceTint: Colors.transparent,
              shadow: Colors.transparent,
            );

    final mac = defaultTargetPlatform == TargetPlatform.macOS;
    final base = ThemeData(
      fontFamily: mac ? AppType.macFamily : null,
      fontFamilyFallback: mac ? AppType.fallbacks : null,
      useMaterial3: true,
      brightness: brightness,
      scaffoldBackgroundColor: colors.bgWindow,
      // macOS supplies VisualDensity.compact as the platform default, which
      // would shrink every Material control that reads it (ListTile,
      // CheckboxListTile, SegmentedButton, TextField) by 8 pt relative to the
      // design measurements and to widget tests. The themed buttons below pin
      // their own explicit heights, so only the controls that derive their
      // size from the theme are affected.
      visualDensity: VisualDensity.standard,
      colorScheme: colorScheme,
      canvasColor: colors.surface,
    );

    final inputBorder = OutlineInputBorder(
      borderRadius: AppRadius.controlBorder,
      borderSide: BorderSide(color: colors.border),
    );
    final focusedBorder = OutlineInputBorder(
      borderRadius: AppRadius.controlBorder,
      borderSide: BorderSide(color: colors.focus, width: 2),
    );
    final errorBorder = OutlineInputBorder(
      borderRadius: AppRadius.controlBorder,
      borderSide: BorderSide(color: colors.danger),
    );
    final focusedErrorBorder = OutlineInputBorder(
      borderRadius: AppRadius.controlBorder,
      borderSide: BorderSide(color: colors.danger, width: 2),
    );
    final popupShape = RoundedRectangleBorder(
      borderRadius: AppRadius.popoverBorder,
      side: BorderSide(color: colors.border),
    );

    return base.copyWith(
      extensions: <ThemeExtension<dynamic>>[colors],
      appBarTheme: AppBarTheme(
        backgroundColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: AppType.pageTitle.copyWith(color: colors.textPrimary),
        iconTheme: IconThemeData(color: colors.textPrimary, size: 18),
      ),
      textTheme: TextTheme(
        displayLarge: AppType.display.copyWith(color: colors.textPrimary),
        headlineMedium: AppType.pageTitle.copyWith(color: colors.textPrimary),
        titleMedium: AppType.sectionTitle.copyWith(color: colors.textPrimary),
        titleLarge: AppType.pageTitle.copyWith(color: colors.textPrimary),
        titleSmall: AppType.rowTitle.copyWith(color: colors.textPrimary),
        bodyLarge: AppType.body.copyWith(color: colors.textBody),
        bodyMedium: AppType.body.copyWith(color: colors.textBody),
        bodySmall: AppType.secondary.copyWith(color: colors.textSecondary),
        labelLarge: AppType.button.copyWith(color: colors.textPrimary),
        labelMedium: AppType.metaAction.copyWith(color: colors.textSecondary),
        labelSmall: AppType.meta.copyWith(color: colors.textMuted),
      ).apply(
        fontFamily: mac ? AppType.macFamily : null,
        fontFamilyFallback: mac ? AppType.fallbacks : null,
      ),
      iconTheme: IconThemeData(color: colors.textPrimary, size: 18),
      cardTheme: CardThemeData(
        color: colors.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: AppRadius.panelBorder,
          side: BorderSide(color: colors.border),
        ),
      ),
      inputDecorationTheme: InputDecorationThemeData(
        filled: true,
        fillColor: colors.segmentThumb,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.sm,
        ),
        hintStyle: AppType.body.copyWith(color: colors.textMuted),
        errorStyle: AppType.secondary.copyWith(color: colors.dangerText),
        labelStyle: AppType.body.copyWith(color: colors.textPrimary),
        border: inputBorder,
        enabledBorder: inputBorder,
        disabledBorder: inputBorder,
        focusedBorder: focusedBorder,
        errorBorder: errorBorder,
        focusedErrorBorder: focusedErrorBorder,
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: _buttonStyle(
          foreground: colors.onAccent,
          overlayBase: colors.onAccent,
          background: colors.accent,
          hoverBackground: colors.accentHover,
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: _buttonStyle(
          foreground: colors.textPrimary,
          overlayBase: colors.textPrimary,
          background: colors.surface,
          hoverBackground: colors.hover,
          side: colors.borderStrong,
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: _buttonStyle(
          foreground: colors.accent,
          overlayBase: colors.accent,
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: ButtonStyle(
          minimumSize: const WidgetStatePropertyAll(Size(40, 40)),
          padding: const WidgetStatePropertyAll(EdgeInsets.all(AppSpacing.sm)),
          iconSize: const WidgetStatePropertyAll(18),
          foregroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.disabled)
                ? colors.textMuted
                : colors.textPrimary,
          ),
          overlayColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.pressed)) {
              return colors.textPrimary.withValues(alpha: AppOpacity.pressed);
            }
            if (states.contains(WidgetState.hovered)) {
              return colors.textPrimary.withValues(alpha: AppOpacity.hover);
            }
            return null;
          }),
          shape: const WidgetStatePropertyAll(
            RoundedRectangleBorder(borderRadius: AppRadius.controlBorder),
          ),
        ),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          minimumSize: const WidgetStatePropertyAll(Size(0, 28)),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          textStyle: const WidgetStatePropertyAll(AppType.button),
          side: const WidgetStatePropertyAll(BorderSide.none),
          shape: const WidgetStatePropertyAll(
            RoundedRectangleBorder(borderRadius: AppRadius.segmentThumbBorder),
          ),
          backgroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.selected)
                ? colors.segmentThumb
                : Colors.transparent,
          ),
          foregroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.selected)
                ? colors.textPrimary
                : colors.textSecondary,
          ),
        ),
      ),
      switchTheme: SwitchThemeData(
        // Apple macOS pill toggle: smooth filled track (accent ON /
        // borderStrong OFF), pure white thumb, zero outline.
        // AppSwitch scales the switch down; zero padding + shrinkWrap keeps
        // the Material layout box at 52 × 40 (the padded default is 60 × 48).
        padding: EdgeInsets.zero,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        trackOutlineWidth: const WidgetStatePropertyAll<double>(0.0),
        trackOutlineColor: const WidgetStatePropertyAll<Color>(
          Colors.transparent,
        ),
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return const Color(0xFFFFFFFF).withValues(alpha: 0.72);
          }
          return const Color(0xFFFFFFFF);
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return states.contains(WidgetState.selected)
                ? colors.accent.withValues(alpha: AppOpacity.disabled)
                : colors.border;
          }
          return states.contains(WidgetState.selected)
              ? colors.accent
              : colors.borderStrong;
        }),
      ),
      scrollbarTheme: ScrollbarThemeData(
        thickness: const WidgetStatePropertyAll(AppSpacing.sm),
        radius: const Radius.circular(AppRadius.chip),
        crossAxisMargin: AppSpacing.xxs,
        thumbColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.dragged)
              ? colors.textSecondary
              : colors.textMuted,
        ),
        trackColor: WidgetStatePropertyAll(colors.surfaceAlt),
      ),
      tooltipTheme: TooltipThemeData(
        waitDuration: const Duration(milliseconds: 500),
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: AppSpacing.xs,
        ),
        decoration: BoxDecoration(
          color: isDark ? colors.surfaceAlt : colors.textPrimary,
          borderRadius: AppRadius.controlBorder,
        ),
        textStyle: AppType.secondary.copyWith(
          color: isDark ? colors.textPrimary : colors.bgWindow,
        ),
      ),
      dividerTheme: DividerThemeData(
        color: colors.border,
        thickness: 1,
        space: 1,
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: colors.surface,
        contentTextStyle: AppType.body.copyWith(color: colors.textPrimary),
        shape: RoundedRectangleBorder(
          borderRadius: AppRadius.panelBorder,
          side: BorderSide(color: colors.border),
        ),
        behavior: SnackBarBehavior.floating,
        elevation: 0,
      ),
      dropdownMenuTheme: DropdownMenuThemeData(
        textStyle: AppType.body.copyWith(color: colors.textBody),
        menuStyle: MenuStyle(
          backgroundColor: WidgetStatePropertyAll(colors.segmentThumb),
          surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
          shadowColor: WidgetStatePropertyAll(AppShadows.popover.color),
          shape: WidgetStatePropertyAll(popupShape),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: colors.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 8,
        shadowColor: AppShadows.popover.color,
        labelTextStyle: WidgetStatePropertyAll(
          AppType.body.copyWith(color: colors.textPrimary),
        ),
        shape: popupShape,
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: colors.surface,
        surfaceTintColor: Colors.transparent,
        titleTextStyle: AppType.sectionTitle.copyWith(
          color: colors.textPrimary,
        ),
        contentTextStyle: AppType.body.copyWith(color: colors.textSecondary),
        // 280 is Material's default AlertDialog minWidth; keep it explicit
        // because setting any constraints replaces that default.
        constraints: const BoxConstraints(
          minWidth: 280,
          maxWidth: AppLayout.dialogMaxWidth,
        ),
        shape: popupShape,
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: colors.surface,
        modalBackgroundColor: colors.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        modalElevation: 0,
      ),
    );
  }

  static ThemeData get light =>
      _build(colors: AppThemeColors.light, brightness: Brightness.light);

  static ThemeData get dark =>
      _build(colors: AppThemeColors.dark, brightness: Brightness.dark);
}
