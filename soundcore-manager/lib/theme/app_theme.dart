import 'package:material_ui/material_ui.dart';

import 'app_tokens.dart';

/// Light design system for D3200 Bridge.
///
/// Visual-spec values live in [AppPalette]; this class keeps the symbol
/// names (100+ call sites) and adds semantic aliases. Do not rename the old
/// symbols — only their values change.
class AppColors {
  AppColors._();

  // Window / surfaces.
  static const bgWindow = AppPalette.bgWindow;
  static const bgSidebar = AppPalette.bgSidebar;
  static const bgList = AppPalette.bgList;
  static const surface = AppPalette.surface;
  static const surfaceAlt = AppPalette.surfaceAlt;
  static const hover = AppPalette.hover;
  static const selected = AppPalette.selected;

  // Legacy surface symbols.
  static const bg = bgWindow;
  static const bgElevated = surface;
  static const bgCard = surface;
  static const bgCardHover = hover;
  static const gradientTop = bgWindow;
  static const gradientBottom = Color(0xFFF2F0EA);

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
  // success, warning and danger already meet 4.5:1 on their backgrounds.
  static const accentFill = accent;
  static const accentText = accent;
  static const mintText = success;
  static const amberText = warning;
  static const coralText = danger;

  /// Window panels have no shadow in the visual spec. The symbol stays so
  /// `SurfaceCard` and other call sites keep compiling.
  static const List<BoxShadow> cardShadow = <BoxShadow>[];
}

class AppTheme {
  AppTheme._();

  static const _colorScheme = ColorScheme.light(
    primary: AppColors.accent,
    onPrimary: Colors.white,
    secondary: AppColors.success,
    onSecondary: Colors.white,
    error: AppColors.danger,
    onError: Colors.white,
    surface: AppColors.surface,
    onSurface: AppColors.textPrimary,
  );

  static ButtonStyle _buttonStyle({
    required Color foreground,
    Color? background,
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
          : WidgetStateProperty.resolveWith(
              (states) => states.contains(WidgetState.disabled)
                  ? background.withValues(alpha: AppOpacity.disabled)
                  : background,
            ),
      side: side == null
          ? null
          : WidgetStatePropertyAll(BorderSide(color: side)),
      shape: const WidgetStatePropertyAll(
        RoundedRectangleBorder(borderRadius: AppRadius.controlBorder),
      ),
    );
  }

  static ThemeData get light {
    final base = ThemeData(
      useMaterial3: true,
      brightness: Brightness.light,
      scaffoldBackgroundColor: AppColors.bg,
      // macOS supplies VisualDensity.compact as the platform default, which
      // would shrink every Material control that reads it (ListTile,
      // CheckboxListTile, SegmentedButton, TextField) by 8 pt relative to the
      // design measurements and to widget tests. The themed buttons below pin
      // their own explicit heights, so only the controls that derive their
      // size from the theme are affected.
      visualDensity: VisualDensity.standard,
      colorScheme: _colorScheme.copyWith(
        primaryContainer: AppColors.accentSoft,
        onPrimaryContainer: AppColors.accent,
        secondaryContainer: AppColors.accentSoft,
        onSecondaryContainer: AppColors.accent,
        surfaceContainerHighest: AppColors.surfaceAlt,
        outline: AppColors.border,
        outlineVariant: AppColors.borderStrong,
        surfaceTint: Colors.transparent,
        shadow: Colors.transparent,
      ),
    );

    const inputBorder = OutlineInputBorder(
      borderRadius: AppRadius.controlBorder,
      borderSide: BorderSide(color: AppColors.borderInput),
    );

    return base.copyWith(
      appBarTheme: const AppBarTheme(
        backgroundColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: AppType.pageTitle,
        iconTheme: IconThemeData(color: AppColors.textPrimary, size: 18),
      ),
      textTheme: const TextTheme(
        displayLarge: AppType.display,
        headlineMedium: AppType.pageTitle,
        titleMedium: AppType.sectionTitle,
        bodyLarge: AppType.body,
        bodyMedium: AppType.secondary,
        labelLarge: AppType.rowTitle,
        labelSmall: AppType.meta,
      ),
      cardTheme: const CardThemeData(
        color: AppColors.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: AppRadius.panelBorder,
          side: BorderSide(color: AppColors.border),
        ),
      ),
      inputDecorationTheme: const InputDecorationThemeData(
        filled: true,
        fillColor: AppColors.surface,
        isDense: true,
        contentPadding: EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.sm,
        ),
        hintStyle: TextStyle(color: AppColors.textMuted),
        labelStyle: AppType.body,
        border: inputBorder,
        enabledBorder: inputBorder,
        disabledBorder: inputBorder,
        focusedBorder: OutlineInputBorder(
          borderRadius: AppRadius.controlBorder,
          borderSide: BorderSide(color: AppColors.focus, width: 2),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: AppRadius.controlBorder,
          borderSide: BorderSide(color: AppColors.danger),
        ),
        focusedErrorBorder: OutlineInputBorder(
          borderRadius: AppRadius.controlBorder,
          borderSide: BorderSide(color: AppColors.danger, width: 2),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: _buttonStyle(
          foreground: Colors.white,
          background: AppColors.accent,
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: _buttonStyle(
          foreground: AppColors.textPrimary,
          side: AppColors.borderInput,
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: _buttonStyle(foreground: AppColors.accent),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: ButtonStyle(
          minimumSize: const WidgetStatePropertyAll(Size(40, 40)),
          padding: const WidgetStatePropertyAll(EdgeInsets.all(AppSpacing.sm)),
          iconSize: const WidgetStatePropertyAll(18),
          foregroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.disabled)
                ? AppColors.textMuted
                : AppColors.textPrimary,
          ),
          overlayColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.pressed)) {
              return AppColors.textPrimary.withValues(
                alpha: AppOpacity.pressed,
              );
            }
            if (states.contains(WidgetState.hovered)) {
              return AppColors.textPrimary.withValues(alpha: AppOpacity.hover);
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
          minimumSize: const WidgetStatePropertyAll(Size(0, 32)),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          textStyle: const WidgetStatePropertyAll(AppType.button),
          side: const WidgetStatePropertyAll(
            BorderSide(color: AppColors.borderInput),
          ),
          shape: const WidgetStatePropertyAll(
            RoundedRectangleBorder(borderRadius: AppRadius.controlBorder),
          ),
          backgroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.selected)
                ? AppColors.accentSoft
                : AppColors.surface,
          ),
          foregroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.selected)
                ? AppColors.accent
                : AppColors.textSecondary,
          ),
        ),
      ),
      switchTheme: SwitchThemeData(
        // AppSwitch scales the switch down; zero padding + shrinkWrap keeps
        // the Material layout box at 52 × 40 (the padded default is 60 × 48).
        padding: EdgeInsets.zero,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        trackOutlineWidth: const WidgetStatePropertyAll<double>(1.0),
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return states.contains(WidgetState.selected)
                ? AppColors.surface
                : AppColors.borderStrong;
          }
          return states.contains(WidgetState.selected)
              ? AppColors.accent
              : AppColors.iconMuted;
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return states.contains(WidgetState.selected)
                ? AppColors.border
                : AppColors.surfaceAlt;
          }
          return states.contains(WidgetState.selected)
              ? AppColors.accentSoft
              : AppColors.surface;
        }),
        trackOutlineColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled)
              ? AppColors.border
              : AppColors.borderInput,
        ),
      ),
      scrollbarTheme: ScrollbarThemeData(
        thickness: const WidgetStatePropertyAll(AppSpacing.sm),
        radius: const Radius.circular(AppRadius.chip),
        crossAxisMargin: AppSpacing.xxs,
        thumbColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.dragged)
              ? AppColors.textSecondary
              : AppColors.textMuted,
        ),
        trackColor: const WidgetStatePropertyAll(AppColors.surfaceAlt),
      ),
      tooltipTheme: const TooltipThemeData(
        waitDuration: Duration(milliseconds: 500),
        padding: EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: AppSpacing.xs,
        ),
        decoration: BoxDecoration(
          color: AppColors.textPrimary,
          borderRadius: AppRadius.controlBorder,
        ),
        textStyle: TextStyle(
          fontSize: 12,
          height: 16 / 12,
          color: AppColors.onHero,
        ),
      ),
      dividerTheme: const DividerThemeData(
        color: AppColors.border,
        thickness: 1,
        space: 1,
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: AppColors.surface,
        contentTextStyle: AppType.body,
        shape: const RoundedRectangleBorder(
          borderRadius: AppRadius.panelBorder,
          side: BorderSide(color: AppColors.border),
        ),
        behavior: SnackBarBehavior.floating,
        elevation: 0,
      ),
      dropdownMenuTheme: const DropdownMenuThemeData(
        menuStyle: MenuStyle(
          backgroundColor: WidgetStatePropertyAll(AppColors.surface),
          surfaceTintColor: WidgetStatePropertyAll(Colors.transparent),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: AppColors.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 8,
        shadowColor: AppShadows.popover.color,
        shape: const RoundedRectangleBorder(
          borderRadius: AppRadius.popoverBorder,
          side: BorderSide(color: AppColors.border),
        ),
      ),
      dialogTheme: const DialogThemeData(
        backgroundColor: AppColors.surface,
        surfaceTintColor: Colors.transparent,
        titleTextStyle: AppType.sectionTitle,
        // 280 is Material's default AlertDialog minWidth; keep it explicit
        // because setting any constraints replaces that default.
        constraints: BoxConstraints(
          minWidth: 280,
          maxWidth: AppLayout.dialogMaxWidth,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: AppRadius.popoverBorder,
          side: BorderSide(color: AppColors.border),
        ),
      ),
    );
  }

  /// The visual spec has no dark variant yet; `dark` intentionally stays light.
  static ThemeData get dark => light;
}
