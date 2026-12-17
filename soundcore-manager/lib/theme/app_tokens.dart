import 'package:material_ui/material_ui.dart';

/// Visual-spec palette — the single source of truth for colour values.
///
/// [AppColors] in `app_theme.dart` exposes these values (plus legacy aliases)
/// so the rest of the app keeps its existing symbol names.
abstract final class AppPalette {
  AppPalette._();

  static const bgWindow = Color(0xFFF6F4EF);
  static const bgSidebar = Color(0xFFEDEAE3);
  static const bgList = Color(0xFFFBFAF7);
  static const surface = Color(0xFFFFFFFF);
  static const surfaceAlt = Color(0xFFF4F2EC);
  static const hover = Color(0xFFF0EEE7);
  static const selected = Color(0xFFE3EFED);

  static const border = Color(0xFFE2DED4);
  static const borderStrong = Color(0xFFCFC9BC);
  static const borderInput = Color(0xFF928D80);

  static const textPrimary = Color(0xFF1A1B18);
  static const textSecondary = Color(0xFF565A52);
  static const textMuted = Color(0xFF64685F);
  static const iconMuted = Color(0xFF928D80);

  static const accent = Color(0xFF1A6E76);
  static const accentHover = Color(0xFF135A61);
  static const accentSoft = Color(0xFFE2F0EF);

  static const record = Color(0xFFC43C3F);
  static const recordFill = Color(0xFFFBE9E8);
  static const success = Color(0xFF2C7355);
  static const successFill = Color(0xFFE6F2EC);
  static const warning = Color(0xFF8F5A12);
  static const warningFill = Color(0xFFFBF0DF);
  static const danger = Color(0xFFB03338);
  static const dangerFill = Color(0xFFF9E7E7);

  static const live = Color(0xFF169B9B);
  static const waveIdle = Color(0xFF928D80);
  static const wavePlayed = accent;

  static const focus = Color(0xFF1A6E76);
  static const hero = Color(0xFF15565C);
  static const onHero = Color(0xFFF5FAF9);
  static const onHeroMuted = Color(0xFFC3DAD8);
  static const waveOnHero = Color(0xFF7FD8D2);
  static const grid = Color(0xFFD8D3C7);
}

/// The only permitted spacing values: 2 / 4 / 8 / 12 / 16 / 24 / 32.
///
/// Never introduce 5 / 6 / 10 / 14 / 18 / 20 / 28 as spacing (font sizes and
/// line heights are a different scale and are exempt).
abstract final class AppSpacing {
  AppSpacing._();

  static const double xxs = 2;
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;
  static const double xxl = 32;

  // Numeric aliases, useful when scanning measurements against the spec.
  static const double s2 = 2;
  static const double s4 = 4;
  static const double s8 = 8;
  static const double s12 = 12;
  static const double s16 = 16;
  static const double s24 = 24;
  static const double s32 = 32;
}

/// The only permitted corner radii: 4 / 6 / 10 / 12 / 999.
abstract final class AppRadius {
  AppRadius._();

  static const double chip = 4;
  static const double control = 6;
  static const double row = 6;
  static const double panel = 10;
  static const double popover = 12;
  static const double pill = 999;

  static const double r4 = 4;
  static const double r6 = 6;
  static const double r10 = 10;
  static const double r12 = 12;

  static const BorderRadius chipBorder = BorderRadius.all(
    Radius.circular(chip),
  );
  static const BorderRadius controlBorder = BorderRadius.all(
    Radius.circular(control),
  );
  static const BorderRadius rowBorder = BorderRadius.all(Radius.circular(row));
  static const BorderRadius panelBorder = BorderRadius.all(
    Radius.circular(panel),
  );
  static const BorderRadius popoverBorder = BorderRadius.all(
    Radius.circular(popover),
  );
  static const BorderRadius pillBorder = BorderRadius.all(
    Radius.circular(pill),
  );
}

/// Visual-spec type ramp. Sizes are logical points; `height` is the ratio.
abstract final class AppType {
  AppType._();

  static const TextStyle pageTitle = TextStyle(
    fontSize: 22,
    height: 28 / 22,
    fontWeight: FontWeight.w600,
    color: AppPalette.textPrimary,
    // The AppBar passes this style directly, so it does not inherit the
    // theme's font family. Keep a CJK fallback for hosts/headless renders
    // whose primary font lacks Chinese glyphs; macOS' default font already
    // covers CJK, so this is a no-op in the shipped app.
    fontFamilyFallback: ['PingFang SC'],
  );

  static const TextStyle sectionTitle = TextStyle(
    fontSize: 15,
    height: 20 / 15,
    fontWeight: FontWeight.w600,
    color: AppPalette.textPrimary,
  );

  static const TextStyle rowTitle = TextStyle(
    fontSize: 13,
    height: 18 / 13,
    fontWeight: FontWeight.w600,
    color: AppPalette.textPrimary,
  );

  static const TextStyle body = TextStyle(
    fontSize: 13,
    height: 19 / 13,
    fontWeight: FontWeight.w400,
    color: AppPalette.textPrimary,
  );

  static const TextStyle secondary = TextStyle(
    fontSize: 12,
    height: 16 / 12,
    fontWeight: FontWeight.w400,
    color: AppPalette.textSecondary,
  );

  static const TextStyle meta = TextStyle(
    fontSize: 11,
    height: 14 / 11,
    fontWeight: FontWeight.w500,
    color: AppPalette.textMuted,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  static const TextStyle overline = TextStyle(
    fontSize: 11,
    height: 14 / 11,
    fontWeight: FontWeight.w600,
    letterSpacing: 0.4,
    color: AppPalette.textSecondary,
  );

  static const TextStyle transcript = TextStyle(
    fontSize: 18,
    height: 29 / 18,
    fontWeight: FontWeight.w400,
    color: AppPalette.textPrimary,
  );

  static const TextStyle timer = TextStyle(
    fontSize: 28,
    height: 32 / 28,
    fontWeight: FontWeight.w600,
    color: AppPalette.textPrimary,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  static const TextStyle display = TextStyle(
    fontSize: 26,
    height: 32 / 26,
    fontWeight: FontWeight.w600,
    color: AppPalette.textPrimary,
  );

  static const TextStyle button = TextStyle(
    fontSize: 13,
    height: 18 / 13,
    fontWeight: FontWeight.w600,
    color: AppPalette.textPrimary,
  );
}

/// Elevation tokens. Window panels stay flat; shadows are reserved for
/// floating surfaces (popover, sheet, HUD) — visual spec §4.4.
abstract final class AppShadows {
  AppShadows._();

  /// `0 8 24 rgba(16,24,40,.16)` from the popover shadow token.
  static const BoxShadow popover = BoxShadow(
    offset: Offset(0, 8),
    blurRadius: 24,
    color: Color(0x29101828),
  );
}

/// Motion tokens: only 80 / 120 / 160 ms, always easeOut.
abstract final class AppMotion {
  AppMotion._();

  static const Duration quick = Duration(milliseconds: 80);
  static const Duration standard = Duration(milliseconds: 120);
  static const Duration slow = Duration(milliseconds: 160);

  static const Duration fast = quick;
  static const Duration base = standard;

  static const Curve curve = Curves.easeOut;
  static const Curve easeOut = Curves.easeOut;
}

/// Shared opacity values (avoid scattering magic alphas).
abstract final class AppOpacity {
  AppOpacity._();

  /// Disabled controls keep their tooltip and shape; only the content fades.
  static const double disabled = 0.4;
  static const double muted = 0.6;

  /// Static level bars without live data.
  static const double idleWave = 0.35;

  static const double hover = 0.08;
  static const double pressed = 0.12;
}

/// Layout breakpoints. Wide >= 1120, medium 900–1119, narrow < 900.
abstract final class AppBreakpoints {
  AppBreakpoints._();

  static const double wide = 1120;
  static const double medium = 900;

  /// The selection toolbar switches from icon buttons to text at this width.
  static const double selectionBarText = 480;

  static AppNavigationMode navigationModeFor(double width) {
    if (width >= wide) return AppNavigationMode.sidebar;
    if (width >= medium) return AppNavigationMode.rail;
    return AppNavigationMode.bottom;
  }
}

enum AppNavigationMode { sidebar, rail, bottom }

/// Fixed layout measurements from the visual spec.
abstract final class AppLayout {
  AppLayout._();

  static const double sidebarWidth = 200;
  static const double railWidth = 64;
  static const double listWidth = 320;
  static const double detailMinWidth = 480;
  static const double contentMaxWidth = 720;

  /// Alert dialogs stay inside the content column (visual spec §8.4).
  static const double dialogMaxWidth = 440;

  static const double bottomNavHeight = 56;
  static const double navItemHeight = 32;

  /// Large control height (primary / record buttons) from the visual spec.
  static const double controlLg = 44;

  /// Medium control height: secondary actions and row-trailing buttons.
  static const double controlMd = 32;

  /// Selection toolbar keeps its 48 pt hit area (spec §8.2's 40 is legacy).
  static const double selectionBarHeight = 48;

  static const double pagePaddingWide = 24;
  static const double pagePaddingCompact = 16;

  /// Compact switch slot. The Material switch is scaled down inside it; these
  /// are slot measurements, not the 52 × 32 track.
  static const double switchSlotWidth = 40;
  static const double switchSlotHeight = 24;

  /// Library rows (local rows carry a one-line preview).
  static const double localRowHeight = 72;
  static const double deviceRowHeight = 56;

  /// Horizontal battery gauge: bar width and stroke from spec §9.3.
  static const double gaugeWidth = 48;
  static const double gaugeThickness = 3;

  /// Square box reserved for a status dot or a small leading icon.
  static const double statusDotBox = 20;

  /// Live hero heights: 88 (list + detail), 208 (detail hero variant).
  static const double liveHeroHeight = 88;
  static const double b2HeroHeight = 208;

  /// Menu bar popover (v1): 360 wide, 320–520 high.
  static const double popoverWidth = 360;
  static const double popoverMinHeight = 320;
  static const double popoverMaxHeight = 520;
  static const double popoverPadding = 16;
  static const double popoverHeaderHeight = 44;
  static const double popoverDeviceRowHeight = 32;
  static const double popoverStateHeight = 40;
  static const double popoverTransportHeight = 48;
  static const double popoverSoundFieldHeight = 32;
  static const double popoverConnectionCollapsedHeight = 32;
  static const double popoverFooterHeight = 40;
  static const double popoverConnectionRowHeight = 28;
  static const int popoverConnectionRows = 8;

  /// Collapsed section sum, including the 16 pt outer padding top/bottom.
  static const double popoverCollapsedHeight =
      popoverHeaderHeight +
      popoverDeviceRowHeight +
      popoverStateHeight +
      popoverTransportHeight +
      popoverSoundFieldHeight +
      popoverConnectionCollapsedHeight +
      popoverFooterHeight +
      popoverPadding * 2;

  /// Extra height when the connection list expands (8 candidates + header).
  static const double popoverConnectionExpandedExtra =
      popoverConnectionRows * popoverConnectionRowHeight + 32;

  /// Minimum height of a compact template token chip; grows with text scale.
  static const double tokenChipMinHeight = 24;

  /// Dialog text-field content padding from the visual spec (vertical 8 /
  /// horizontal 12); matches the global inputDecorationTheme.
  static const double fieldPaddingV = AppSpacing.sm;
  static const double fieldPaddingH = AppSpacing.md;

  /// Gap between a dialog text field and its error or rename-preview caption.
  static const double fieldCaptionGap = AppSpacing.xs;

  /// Bottom padding inside the embedded detail header.
  static const double detailHeaderBottomGap = 6;

  /// Library tab bar height at normal text scale.
  static const double tabBarHeight = 36;

  /// Minimum height of the library search field.
  static const double searchFieldMinHeight = 34;

  /// Vertical content padding inside the library search field.
  static const double searchFieldVerticalPadding = 6;

  /// Minimum width of the multi-select count badge; two-digit counts expand
  /// horizontally without clipping.
  static const double selectionBadgeMinWidth = 16;

  /// Minimum height of a sidebar navigation item; [navItemHeight] keeps its
  /// historical 32 pt value.
  static const double navItemMinHeight = 36;

  /// Draggable workspace list pane width limits and divider handle width.
  static const double listPaneMinWidth = 300;
  static const double listPaneMaxWidth = 440;
  static const double listPaneHandleWidth = 8;

  /// Vertical padding inside the shell's active recording bar.
  static const double activeRecordingBarVerticalPadding = 6;

  /// Maximum height of a scrollable result or error list panel.
  static const double resultScrollMaxHeight = 160;

  /// Maximum fraction of the window height used by error-detail dialog
  /// content.
  static const double dialogContentMaxHeightFactor = 0.4;
}
