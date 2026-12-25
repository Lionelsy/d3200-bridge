import 'package:material_ui/material_ui.dart';

/// Visual-spec palette — Apple macOS Neutral Light + System Blue.
///
/// [AppColors] in `app_theme.dart` exposes these values (plus legacy aliases)
/// so the rest of the app keeps its existing symbol names.
abstract final class AppPalette {
  AppPalette._();

  static const bgWindow = Color(0xFFF5F5F7);
  static const bgSidebar = Color(0xFFECECEF);
  static const bgList = Color(0xFFFAFAFC);
  static const surface = Color(0xFFFFFFFF);
  static const surfaceAlt = Color(0xFFEFEFF2);
  static const hover = Color(0xFFE8E8ED);
  static const selected = Color(0xFFE5F0FF);

  static const border = Color(0xFFE5E5EA);
  static const borderStrong = Color(0xFFD1D1D6);
  static const borderInput = Color(0xFFC7C7CC);

  static const textPrimary = Color(0xFF1D1D1F);
  static const textSecondary = Color(0xFF515154);
  static const textMuted = Color(0xFF6E6E73);
  static const iconMuted = Color(0xFF8E8E93);

  static const accent = Color(0xFF0066CC);
  static const accentHover = Color(0xFF0055B3);
  static const accentSoft = Color(0xFFE5F0FF);

  static const record = Color(0xFFD70015);
  static const recordFill = Color(0xFFFDECEC);
  static const success = Color(0xFF1E7E3E);
  static const successFill = Color(0xFFE8F7ED);
  static const warning = Color(0xFF9A5B00);
  static const warningFill = Color(0xFFFFF4E0);
  static const danger = Color(0xFFC91C24);
  static const dangerFill = Color(0xFFFDECEC);

  static const live = Color(0xFF0066CC);
  static const waveIdle = Color(0xFFAEAEB2);
  static const wavePlayed = accent;

  static const focus = Color(0xFF0066CC);
  static const hero = Color(0xFF1D1D1F);
  static const onHero = Color(0xFFF5F5F7);
  static const onHeroMuted = Color(0xFFAEAEB2);
  static const waveOnHero = Color(0xFF52A9FF);
  static const grid = Color(0xFFE5E5EA);
}

/// Theme-aware palette exposed through [BuildContext.appColors].
///
/// [AppThemeColors.light] carries the Apple macOS Neutral Light values of
/// [AppPalette]; [AppThemeColors.dark] is the Apple macOS Dark Aqua palette
/// (no pure black). Widgets should read colours from `context.appColors`
/// rather than the legacy light-only [AppColors] snapshot.
class AppThemeColors extends ThemeExtension<AppThemeColors> {
  const AppThemeColors({
    required this.bgWindow,
    required this.bgSidebar,
    required this.bgList,
    required this.surface,
    required this.surfaceAlt,
    required this.hover,
    required this.selected,
    required this.border,
    required this.borderStrong,
    required this.borderInput,
    required this.textPrimary,
    required this.textSecondary,
    required this.textMuted,
    required this.iconMuted,
    required this.accent,
    required this.accentHover,
    required this.accentSoft,
    required this.focus,
    required this.onAccent,
    required this.record,
    required this.onRecord,
    required this.recordFill,
    required this.success,
    required this.successFill,
    required this.warning,
    required this.warningFill,
    required this.danger,
    required this.dangerFill,
    required this.live,
    required this.waveIdle,
    required this.wavePlayed,
    required this.grid,
    required this.hero,
    required this.onHero,
    required this.onHeroMuted,
    required this.waveOnHero,
    required this.gradientBottom,
    required this.liveHeroBg,
    required this.liveHeroBorder,
    required this.onLiveHero,
    required this.onLiveHeroMuted,
    required this.waveOnLiveHero,
    required this.waveIdleOnLiveHero,
    required this.liveHeroActionBg,
    required this.liveHeroActionFg,
  });

  // Window / surfaces.
  final Color bgWindow;
  final Color bgSidebar;
  final Color bgList;
  final Color surface;
  final Color surfaceAlt;
  final Color hover;
  final Color selected;
  final Color gradientBottom;

  // Lines.
  final Color border;
  final Color borderStrong;
  final Color borderInput;

  // Text and icons.
  final Color textPrimary;
  final Color textSecondary;
  final Color textMuted;
  final Color iconMuted;

  // Brand / interaction.
  final Color accent;
  final Color accentHover;
  final Color accentSoft;
  final Color focus;
  final Color onAccent;

  // Semantics.
  final Color record;
  final Color onRecord;
  final Color recordFill;
  final Color success;
  final Color successFill;
  final Color warning;
  final Color warningFill;
  final Color danger;
  final Color dangerFill;

  // Audio.
  final Color live;
  final Color waveIdle;
  final Color wavePlayed;
  final Color grid;

  // Legacy hero (dark live band).
  final Color hero;
  final Color onHero;
  final Color onHeroMuted;
  final Color waveOnHero;

  // Live-record hero material (theme-aware, softened in light mode).
  final Color liveHeroBg;
  final Color liveHeroBorder;
  final Color onLiveHero;
  final Color onLiveHeroMuted;
  final Color waveOnLiveHero;
  final Color waveIdleOnLiveHero;
  final Color liveHeroActionBg;
  final Color liveHeroActionFg;

  // Legacy surface / semantic aliases kept for source compatibility.
  Color get bg => bgWindow;
  Color get bgElevated => surface;
  Color get bgCard => surface;
  Color get bgCardHover => hover;
  Color get gradientTop => bgWindow;
  Color get borderFocus => focus;
  Color get mint => success;
  Color get amber => warning;
  Color get coral => danger;
  Color get violet => accent;
  Color get accentFill => accent;
  Color get accentText => accent;
  Color get mintText => success;
  Color get amberText => warning;
  Color get coralText => danger;
  List<BoxShadow> get cardShadow => const <BoxShadow>[];

  static const AppThemeColors light = AppThemeColors(
    bgWindow: AppPalette.bgWindow,
    bgSidebar: AppPalette.bgSidebar,
    bgList: AppPalette.bgList,
    surface: AppPalette.surface,
    surfaceAlt: AppPalette.surfaceAlt,
    hover: AppPalette.hover,
    selected: AppPalette.selected,
    border: AppPalette.border,
    borderStrong: AppPalette.borderStrong,
    borderInput: AppPalette.borderInput,
    textPrimary: AppPalette.textPrimary,
    textSecondary: AppPalette.textSecondary,
    textMuted: AppPalette.textMuted,
    iconMuted: AppPalette.iconMuted,
    accent: AppPalette.accent,
    accentHover: AppPalette.accentHover,
    accentSoft: AppPalette.accentSoft,
    focus: AppPalette.focus,
    onAccent: Color(0xFFFFFFFF),
    record: AppPalette.record,
    onRecord: Color(0xFFFFFFFF),
    recordFill: AppPalette.recordFill,
    success: AppPalette.success,
    successFill: AppPalette.successFill,
    warning: AppPalette.warning,
    warningFill: AppPalette.warningFill,
    danger: AppPalette.danger,
    dangerFill: AppPalette.dangerFill,
    live: AppPalette.live,
    waveIdle: AppPalette.waveIdle,
    wavePlayed: AppPalette.wavePlayed,
    grid: AppPalette.grid,
    hero: AppPalette.hero,
    onHero: AppPalette.onHero,
    onHeroMuted: AppPalette.onHeroMuted,
    waveOnHero: AppPalette.waveOnHero,
    gradientBottom: Color(0xFFF0F0F4),
    liveHeroBg: Color(0xFFF2F4F8),
    liveHeroBorder: Color(0xFFDDE3EC),
    onLiveHero: Color(0xFF1D1D1F),
    onLiveHeroMuted: Color(0xFF515154),
    waveOnLiveHero: Color(0xFF0066CC),
    waveIdleOnLiveHero: Color(0xFFC7C7CC),
    liveHeroActionBg: Color(0xFFE5E5EA),
    liveHeroActionFg: Color(0xFF1D1D1F),
  );

  /// Apple macOS Dark Aqua — neutral dark surfaces with System Blue (no pure black).
  static const AppThemeColors dark = AppThemeColors(
    bgWindow: Color(0xFF1C1C1E),
    bgSidebar: Color(0xFF242426),
    bgList: Color(0xFF1F1F21),
    surface: Color(0xFF2C2C2E),
    surfaceAlt: Color(0xFF3A3A3C),
    hover: Color(0xFF38383A),
    selected: Color(0xFF1B3554),
    border: Color(0xFF38383A),
    borderStrong: Color(0xFF48484A),
    borderInput: Color(0xFF636366),
    textPrimary: Color(0xFFF5F5F7),
    textSecondary: Color(0xFFAEAEB2),
    textMuted: Color(0xFF98989D),
    iconMuted: Color(0xFF8E8E93),
    accent: Color(0xFF52A9FF),
    accentHover: Color(0xFF70B8FF),
    accentSoft: Color(0xFF1A324D),
    focus: Color(0xFF52A9FF),
    onAccent: Color(0xFF08192E),
    record: Color(0xFFFF5E57),
    onRecord: Color(0xFF1F0505),
    recordFill: Color(0xFF3D1C1E),
    success: Color(0xFF32D74B),
    successFill: Color(0xFF173822),
    warning: Color(0xFFFF9F0A),
    warningFill: Color(0xFF3D2C10),
    danger: Color(0xFFFF6961),
    dangerFill: Color(0xFF3D1C1E),
    live: Color(0xFF52A9FF),
    waveIdle: Color(0xFF636366),
    wavePlayed: Color(0xFF52A9FF),
    grid: Color(0xFF38383A),
    hero: Color(0xFF25272B),
    onHero: Color(0xFFF5F5F7),
    onHeroMuted: Color(0xFFAEAEB2),
    waveOnHero: Color(0xFF52A9FF),
    gradientBottom: Color(0xFF1E1E20),
    liveHeroBg: Color(0xFF25272B),
    liveHeroBorder: Color(0xFF383A40),
    onLiveHero: Color(0xFFF5F5F7),
    onLiveHeroMuted: Color(0xFFAEAEB2),
    waveOnLiveHero: Color(0xFF52A9FF),
    waveIdleOnLiveHero: Color(0xFF636366),
    liveHeroActionBg: Color(0xFF3A3A3C),
    liveHeroActionFg: Color(0xFFF5F5F7),
  );

  @override
  AppThemeColors copyWith({
    Color? bgWindow,
    Color? bgSidebar,
    Color? bgList,
    Color? surface,
    Color? surfaceAlt,
    Color? hover,
    Color? selected,
    Color? border,
    Color? borderStrong,
    Color? borderInput,
    Color? textPrimary,
    Color? textSecondary,
    Color? textMuted,
    Color? iconMuted,
    Color? accent,
    Color? accentHover,
    Color? accentSoft,
    Color? focus,
    Color? onAccent,
    Color? record,
    Color? onRecord,
    Color? recordFill,
    Color? success,
    Color? successFill,
    Color? warning,
    Color? warningFill,
    Color? danger,
    Color? dangerFill,
    Color? live,
    Color? waveIdle,
    Color? wavePlayed,
    Color? grid,
    Color? hero,
    Color? onHero,
    Color? onHeroMuted,
    Color? waveOnHero,
    Color? gradientBottom,
    Color? liveHeroBg,
    Color? liveHeroBorder,
    Color? onLiveHero,
    Color? onLiveHeroMuted,
    Color? waveOnLiveHero,
    Color? waveIdleOnLiveHero,
    Color? liveHeroActionBg,
    Color? liveHeroActionFg,
  }) {
    return AppThemeColors(
      bgWindow: bgWindow ?? this.bgWindow,
      bgSidebar: bgSidebar ?? this.bgSidebar,
      bgList: bgList ?? this.bgList,
      surface: surface ?? this.surface,
      surfaceAlt: surfaceAlt ?? this.surfaceAlt,
      hover: hover ?? this.hover,
      selected: selected ?? this.selected,
      border: border ?? this.border,
      borderStrong: borderStrong ?? this.borderStrong,
      borderInput: borderInput ?? this.borderInput,
      textPrimary: textPrimary ?? this.textPrimary,
      textSecondary: textSecondary ?? this.textSecondary,
      textMuted: textMuted ?? this.textMuted,
      iconMuted: iconMuted ?? this.iconMuted,
      accent: accent ?? this.accent,
      accentHover: accentHover ?? this.accentHover,
      accentSoft: accentSoft ?? this.accentSoft,
      focus: focus ?? this.focus,
      onAccent: onAccent ?? this.onAccent,
      record: record ?? this.record,
      onRecord: onRecord ?? this.onRecord,
      recordFill: recordFill ?? this.recordFill,
      success: success ?? this.success,
      successFill: successFill ?? this.successFill,
      warning: warning ?? this.warning,
      warningFill: warningFill ?? this.warningFill,
      danger: danger ?? this.danger,
      dangerFill: dangerFill ?? this.dangerFill,
      live: live ?? this.live,
      waveIdle: waveIdle ?? this.waveIdle,
      wavePlayed: wavePlayed ?? this.wavePlayed,
      grid: grid ?? this.grid,
      hero: hero ?? this.hero,
      onHero: onHero ?? this.onHero,
      onHeroMuted: onHeroMuted ?? this.onHeroMuted,
      waveOnHero: waveOnHero ?? this.waveOnHero,
      gradientBottom: gradientBottom ?? this.gradientBottom,
      liveHeroBg: liveHeroBg ?? this.liveHeroBg,
      liveHeroBorder: liveHeroBorder ?? this.liveHeroBorder,
      onLiveHero: onLiveHero ?? this.onLiveHero,
      onLiveHeroMuted: onLiveHeroMuted ?? this.onLiveHeroMuted,
      waveOnLiveHero: waveOnLiveHero ?? this.waveOnLiveHero,
      waveIdleOnLiveHero: waveIdleOnLiveHero ?? this.waveIdleOnLiveHero,
      liveHeroActionBg: liveHeroActionBg ?? this.liveHeroActionBg,
      liveHeroActionFg: liveHeroActionFg ?? this.liveHeroActionFg,
    );
  }

  @override
  AppThemeColors lerp(covariant ThemeExtension<AppThemeColors>? other, double t) {
    if (other is! AppThemeColors || identical(this, other)) return this;
    Color mix(Color a, Color b) => Color.lerp(a, b, t)!;
    return AppThemeColors(
      bgWindow: mix(bgWindow, other.bgWindow),
      bgSidebar: mix(bgSidebar, other.bgSidebar),
      bgList: mix(bgList, other.bgList),
      surface: mix(surface, other.surface),
      surfaceAlt: mix(surfaceAlt, other.surfaceAlt),
      hover: mix(hover, other.hover),
      selected: mix(selected, other.selected),
      border: mix(border, other.border),
      borderStrong: mix(borderStrong, other.borderStrong),
      borderInput: mix(borderInput, other.borderInput),
      textPrimary: mix(textPrimary, other.textPrimary),
      textSecondary: mix(textSecondary, other.textSecondary),
      textMuted: mix(textMuted, other.textMuted),
      iconMuted: mix(iconMuted, other.iconMuted),
      accent: mix(accent, other.accent),
      accentHover: mix(accentHover, other.accentHover),
      accentSoft: mix(accentSoft, other.accentSoft),
      focus: mix(focus, other.focus),
      onAccent: mix(onAccent, other.onAccent),
      record: mix(record, other.record),
      onRecord: mix(onRecord, other.onRecord),
      recordFill: mix(recordFill, other.recordFill),
      success: mix(success, other.success),
      successFill: mix(successFill, other.successFill),
      warning: mix(warning, other.warning),
      warningFill: mix(warningFill, other.warningFill),
      danger: mix(danger, other.danger),
      dangerFill: mix(dangerFill, other.dangerFill),
      live: mix(live, other.live),
      waveIdle: mix(waveIdle, other.waveIdle),
      wavePlayed: mix(wavePlayed, other.wavePlayed),
      grid: mix(grid, other.grid),
      hero: mix(hero, other.hero),
      onHero: mix(onHero, other.onHero),
      onHeroMuted: mix(onHeroMuted, other.onHeroMuted),
      waveOnHero: mix(waveOnHero, other.waveOnHero),
      gradientBottom: mix(gradientBottom, other.gradientBottom),
      liveHeroBg: mix(liveHeroBg, other.liveHeroBg),
      liveHeroBorder: mix(liveHeroBorder, other.liveHeroBorder),
      onLiveHero: mix(onLiveHero, other.onLiveHero),
      onLiveHeroMuted: mix(onLiveHeroMuted, other.onLiveHeroMuted),
      waveOnLiveHero: mix(waveOnLiveHero, other.waveOnLiveHero),
      waveIdleOnLiveHero: mix(waveIdleOnLiveHero, other.waveIdleOnLiveHero),
      liveHeroActionBg: mix(liveHeroActionBg, other.liveHeroActionBg),
      liveHeroActionFg: mix(liveHeroActionFg, other.liveHeroActionFg),
    );
  }
}

/// Reads the active [AppThemeColors] extension, falling back to the light
/// palette for bare test MaterialApps that did not install [AppTheme.light].
extension AppThemeColorsContext on BuildContext {
  AppThemeColors get appColors {
    final theme = Theme.of(this);
    return theme.extension<AppThemeColors>() ??
        (theme.brightness == Brightness.dark
            ? AppThemeColors.dark
            : AppThemeColors.light);
  }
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

/// Apple macOS corner radii: 6 / 8 / 10 / 12 / 999 (plus 4 for fine chrome).
abstract final class AppRadius {
  AppRadius._();

  static const double chip = 6;
  static const double segmentThumb = 6;
  static const double control = 8;
  static const double row = 8;
  static const double panel = 10;
  static const double popover = 12;
  static const double pill = 999;

  static const double r4 = 4;
  static const double r6 = 6;
  static const double r8 = 8;
  static const double r10 = 10;
  static const double r12 = 12;

  static const BorderRadius chipBorder = BorderRadius.all(
    Radius.circular(chip),
  );
  static const BorderRadius segmentThumbBorder = BorderRadius.all(
    Radius.circular(segmentThumb),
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
///
/// Text styles intentionally carry no `color`: they inherit the ambient
/// [DefaultTextStyle] (which [AppTheme] colours from [AppThemeColors]), so the
/// same [AppType] token renders correctly in both light and dark themes.
abstract final class AppType {
  AppType._();

  static const TextStyle pageTitle = TextStyle(
    fontSize: 22,
    height: 28 / 22,
    fontWeight: FontWeight.w600,
    letterSpacing: -0.35,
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
    letterSpacing: -0.15,
  );

  static const TextStyle rowTitle = TextStyle(
    fontSize: 13,
    height: 18 / 13,
    fontWeight: FontWeight.w600,
  );

  static const TextStyle body = TextStyle(
    fontSize: 13,
    height: 19 / 13,
    fontWeight: FontWeight.w400,
  );

  static const TextStyle secondary = TextStyle(
    fontSize: 12,
    height: 16 / 12,
    fontWeight: FontWeight.w400,
  );

  static const TextStyle meta = TextStyle(
    fontSize: 11,
    height: 14 / 11,
    fontWeight: FontWeight.w500,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  static const TextStyle overline = TextStyle(
    fontSize: 11,
    height: 14 / 11,
    fontWeight: FontWeight.w600,
    letterSpacing: 0.4,
  );

  static const TextStyle transcript = TextStyle(
    fontSize: 18,
    height: 29 / 18,
    fontWeight: FontWeight.w400,
  );

  static const TextStyle timer = TextStyle(
    fontSize: 28,
    height: 32 / 28,
    fontWeight: FontWeight.w600,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  static const TextStyle display = TextStyle(
    fontSize: 26,
    height: 32 / 26,
    fontWeight: FontWeight.w600,
  );

  static const TextStyle button = TextStyle(
    fontSize: 13,
    height: 18 / 13,
    fontWeight: FontWeight.w600,
  );
}

/// Elevation tokens. Window panels stay flat; shadows are reserved for
/// floating surfaces (popover, sheet, HUD) and light-mode segmented thumbs.
abstract final class AppShadows {
  AppShadows._();

  /// `0 8 24 rgba(16,24,40,.16)` from the popover shadow token.
  static const BoxShadow popover = BoxShadow(
    offset: Offset(0, 8),
    blurRadius: 24,
    color: Color(0x29101828),
  );

  /// `0 1 2 rgba(0,0,0,.08)` for the elevated macOS segmented control thumb
  /// in light mode.
  static const BoxShadow segmentThumb = BoxShadow(
    offset: Offset(0, 1),
    blurRadius: 2,
    color: Color(0x14000000),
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

  /// Top clearance below macOS unified titlebar traffic lights inside the
  /// sidebar and navigation rail.
  static const double titlebarClearance = 36;

  /// Top clearance above the narrow-window Home header (combined with the
  /// header's own 8 pt top padding, keeps the title clear of the 28 pt
  /// macOS titlebar without crowding the 720×560 minimum window).
  static const double narrowTitlebarClearance = 22;

  /// Top clearance above narrow-window AppBars when no sidebar/rail owns
  /// the macOS traffic-light zone.
  static const double narrowAppBarClearance = 24;
}
