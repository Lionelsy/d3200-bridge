import 'package:material_ui/material_ui.dart';

/// Linen Cobalt. The light values also back the legacy AppColors API.
abstract final class AppPalette {
  AppPalette._();

  static const bgWindow = Color(0xFFFBF4EC);
  static const bgSidebar = Color(0xFFF1E7DE);
  static const bgList = Color(0xFFF7EEE5);
  static const surface = Color(0xFFF1E7DE);
  static const surfaceAlt = Color(0xFFE9DFD5);
  static const segmentTrack = Color(0xFFE6DBD0);
  static const segmentThumb = Color(0xFFFFFBF6);
  static const hover = surfaceAlt;
  static const selected = Color(0xFFDFE4F1);
  static const readingHighlight = Color(0xFFEDEBF0);

  static const border = Color(0xFFE2D7CB);
  static const borderStrong = Color(0xFFD5C8BA);
  static const borderInput = Color(0xFFC7B8A8);

  static const textPrimary = Color(0xFF1E1C19);
  static const textBody = Color(0xFF3A3631);
  static const textSecondary = Color(0xFF686057);
  static const textMuted = textSecondary;
  static const iconMuted = Color(0xFFB8ADA2);

  static const accent = Color(0xFF2E5AD8);
  static const accentHover = Color(0xFF254FC1);
  static const accentSoft = selected;
  static const focus = accent;
  static const onAccent = Color(0xFFFFFFFF);

  static const record = Color(0xFFC54635);
  static const onRecord = Color(0xFFFFFFFF);
  static const recordFill = Color(0xFFFBEAE7);
  static const stopAction = Color(0xFFB53729);
  static const success = Color(0xFF23734B);
  static const successFill = Color(0xFFE5F2EB);
  static const warning = Color(0xFF92520E);
  static const warningFill = Color(0xFFFDF0DE);
  static const danger = record;
  static const dangerFill = recordFill;

  static const live = accent;
  static const waveIdle = iconMuted;
  static const wavePlayed = accent;
  static const grid = border;
  static const hero = surface;
  static const onHero = textPrimary;
  static const onHeroMuted = textSecondary;
  static const waveOnHero = accent;
  static const gradientBottom = bgWindow;
  static const liveHeroBg = surface;
  static const liveHeroBorder = border;
  static const onLiveHero = textPrimary;
  static const onLiveHeroMuted = textSecondary;
  static const waveOnLiveHero = accent;
  static const waveIdleOnLiveHero = waveIdle;
  static const liveHeroActionBg = bgWindow;
  static const liveHeroActionFg = stopAction;
  static const surfaceRaised = surfaceAlt;
  static const accentStrong = accentHover;
  static const reader = bgWindow;
}

/// Theme-aware surfaces and foregrounds exposed through [BuildContext.appColors].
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
    Color? segmentTrack,
    Color? segmentThumb,
    Color? readingHighlight,
    Color? textBody,
    Color? stopAction,
  }) : segmentTrack = segmentTrack ?? surfaceAlt,
       segmentThumb = segmentThumb ?? surface,
       readingHighlight = readingHighlight ?? selected,
       textBody = textBody ?? textPrimary,
       stopAction = stopAction ?? record;

  // Window / surfaces.
  final Color bgWindow;
  final Color bgSidebar;
  final Color bgList;
  final Color surface;
  final Color segmentThumb;
  final Color surfaceAlt;
  final Color segmentTrack;
  final Color hover;
  final Color selected;
  final Color readingHighlight;
  final Color gradientBottom;

  // Lines.
  final Color border;
  final Color borderStrong;
  final Color borderInput;

  // Text and icons.
  final Color textPrimary;
  final Color textBody;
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
  final Color stopAction;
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

  // Legacy hero names share the same flat surface as the live panel.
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

  Color get reader => bgWindow;
  Color get surfaceRaised => surfaceAlt;
  Color get accentStrong => accentHover;

  // The recording LED red is too light for small text on sand.
  Color get recordText => stopAction;
  Color get dangerText => stopAction;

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
  Color get coralText => dangerText;
  List<BoxShadow> get cardShadow => const <BoxShadow>[];

  static const AppThemeColors light = AppThemeColors(
    bgWindow: AppPalette.bgWindow,
    bgSidebar: AppPalette.bgSidebar,
    bgList: AppPalette.bgList,
    surface: AppPalette.surface,
    surfaceAlt: AppPalette.surfaceAlt,
    segmentTrack: AppPalette.segmentTrack,
    segmentThumb: AppPalette.segmentThumb,
    hover: AppPalette.hover,
    selected: AppPalette.selected,
    readingHighlight: AppPalette.readingHighlight,
    border: AppPalette.border,
    borderStrong: AppPalette.borderStrong,
    borderInput: AppPalette.borderInput,
    textPrimary: AppPalette.textPrimary,
    textBody: AppPalette.textBody,
    textSecondary: AppPalette.textSecondary,
    textMuted: AppPalette.textMuted,
    iconMuted: AppPalette.iconMuted,
    accent: AppPalette.accent,
    accentHover: AppPalette.accentHover,
    accentSoft: AppPalette.accentSoft,
    focus: AppPalette.focus,
    onAccent: AppPalette.onAccent,
    record: AppPalette.record,
    onRecord: AppPalette.onRecord,
    recordFill: AppPalette.recordFill,
    stopAction: AppPalette.stopAction,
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
    gradientBottom: AppPalette.gradientBottom,
    liveHeroBg: AppPalette.liveHeroBg,
    liveHeroBorder: AppPalette.liveHeroBorder,
    onLiveHero: AppPalette.onLiveHero,
    onLiveHeroMuted: AppPalette.onLiveHeroMuted,
    waveOnLiveHero: AppPalette.waveOnLiveHero,
    waveIdleOnLiveHero: AppPalette.waveIdleOnLiveHero,
    liveHeroActionBg: AppPalette.liveHeroActionBg,
    liveHeroActionFg: AppPalette.liveHeroActionFg,
  );

  static const AppThemeColors dark = AppThemeColors(
    bgWindow: Color(0xFF1A1815),
    bgSidebar: Color(0xFF26231F),
    bgList: Color(0xFF211E1A),
    surface: Color(0xFF26231F),
    surfaceAlt: Color(0xFF312D28),
    segmentTrack: Color(0xFF191714),
    segmentThumb: Color(0xFF453F39),
    hover: Color(0xFF312D28),
    selected: Color(0xFF30394F),
    readingHighlight: Color(0xFF25293A),
    border: Color(0xFF3A352F),
    borderStrong: Color(0xFF4A443D),
    borderInput: Color(0xFF5A534B),
    textPrimary: Color(0xFFF3EDE4),
    textBody: Color(0xFFDDD6CC),
    textSecondary: Color(0xFFA39C92),
    textMuted: Color(0xFFA39C92),
    iconMuted: Color(0xFF655E56),
    accent: Color(0xFF86A4FF),
    accentHover: Color(0xFFA2BAFF),
    accentSoft: Color(0xFF30394F),
    focus: Color(0xFF86A4FF),
    onAccent: Color(0xFF10182D),
    record: Color(0xFFFF7060),
    onRecord: Color(0xFF1F0505),
    recordFill: Color(0xFF3B211E),
    stopAction: Color(0xFFFF8273),
    success: Color(0xFF75D4A2),
    successFill: Color(0xFF193526),
    warning: Color(0xFFFFC479),
    warningFill: Color(0xFF3A2B16),
    danger: Color(0xFFFF7060),
    dangerFill: Color(0xFF3B211E),
    live: Color(0xFF86A4FF),
    waveIdle: Color(0xFF655E56),
    wavePlayed: Color(0xFF86A4FF),
    grid: Color(0xFF3A352F),
    hero: Color(0xFF26231F),
    onHero: Color(0xFFF3EDE4),
    onHeroMuted: Color(0xFFA39C92),
    waveOnHero: Color(0xFF86A4FF),
    gradientBottom: Color(0xFF1A1815),
    liveHeroBg: Color(0xFF26231F),
    liveHeroBorder: Color(0xFF3A352F),
    onLiveHero: Color(0xFFF3EDE4),
    onLiveHeroMuted: Color(0xFFA39C92),
    waveOnLiveHero: Color(0xFF86A4FF),
    waveIdleOnLiveHero: Color(0xFF655E56),
    liveHeroActionBg: Color(0xFF1A1815),
    liveHeroActionFg: Color(0xFFFF8273),
  );

  @override
  AppThemeColors copyWith({
    Color? bgWindow,
    Color? bgSidebar,
    Color? bgList,
    Color? segmentThumb,
    Color? surface,
    Color? segmentTrack,
    Color? surfaceAlt,
    Color? hover,
    Color? readingHighlight,
    Color? selected,
    Color? border,
    Color? borderStrong,
    Color? borderInput,
    Color? textBody,
    Color? textPrimary,
    Color? textSecondary,
    Color? textMuted,
    Color? iconMuted,
    Color? accent,
    Color? accentHover,
    Color? accentSoft,
    Color? focus,
    Color? onAccent,
    Color? stopAction,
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
      segmentThumb: segmentThumb ?? this.segmentThumb,
      surfaceAlt: surfaceAlt ?? this.surfaceAlt,
      segmentTrack: segmentTrack ?? this.segmentTrack,
      hover: hover ?? this.hover,
      selected: selected ?? this.selected,
      readingHighlight: readingHighlight ?? this.readingHighlight,
      border: border ?? this.border,
      borderStrong: borderStrong ?? this.borderStrong,
      borderInput: borderInput ?? this.borderInput,
      textPrimary: textPrimary ?? this.textPrimary,
      textBody: textBody ?? this.textBody,
      textSecondary: textSecondary ?? this.textSecondary,
      textMuted: textMuted ?? this.textMuted,
      iconMuted: iconMuted ?? this.iconMuted,
      accent: accent ?? this.accent,
      accentHover: accentHover ?? this.accentHover,
      accentSoft: accentSoft ?? this.accentSoft,
      focus: focus ?? this.focus,
      onAccent: onAccent ?? this.onAccent,
      record: record ?? this.record,
      stopAction: stopAction ?? this.stopAction,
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
  AppThemeColors lerp(
    covariant ThemeExtension<AppThemeColors>? other,
    double t,
  ) {
    if (other is! AppThemeColors || identical(this, other)) return this;
    Color mix(Color a, Color b) => Color.lerp(a, b, t)!;
    return AppThemeColors(
      bgWindow: mix(bgWindow, other.bgWindow),
      bgSidebar: mix(bgSidebar, other.bgSidebar),
      bgList: mix(bgList, other.bgList),
      surface: mix(surface, other.surface),
      segmentThumb: mix(segmentThumb, other.segmentThumb),
      surfaceAlt: mix(surfaceAlt, other.surfaceAlt),
      segmentTrack: mix(segmentTrack, other.segmentTrack),
      hover: mix(hover, other.hover),
      selected: mix(selected, other.selected),
      readingHighlight: mix(readingHighlight, other.readingHighlight),
      border: mix(border, other.border),
      borderStrong: mix(borderStrong, other.borderStrong),
      borderInput: mix(borderInput, other.borderInput),
      textPrimary: mix(textPrimary, other.textPrimary),
      textBody: mix(textBody, other.textBody),
      textSecondary: mix(textSecondary, other.textSecondary),
      textMuted: mix(textMuted, other.textMuted),
      iconMuted: mix(iconMuted, other.iconMuted),
      accent: mix(accent, other.accent),
      accentHover: mix(accentHover, other.accentHover),
      accentSoft: mix(accentSoft, other.accentSoft),
      focus: mix(focus, other.focus),
      onAccent: mix(onAccent, other.onAccent),
      record: mix(record, other.record),
      stopAction: mix(stopAction, other.stopAction),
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

/// Standard spacing plus a dedicated gap between settings groups.
abstract final class AppSpacing {
  AppSpacing._();

  static const double xxs = 2;
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double sectionGap = 20;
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
  static const double selectCapsule = 7;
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
  static const BorderRadius selectCapsuleBorder = BorderRadius.all(
    Radius.circular(selectCapsule),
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

  // Some controls (e.g. button labels and standalone DefaultTextStyle)
  // receive these constants directly, bypassing ThemeData.textTheme.
  static const macFamily = '.AppleSystemUIFont';
  static const fallbacks = ['SF Pro Text', 'PingFang SC', 'Hiragino Sans GB'];

  static const TextStyle display = TextStyle(
    fontFamily: macFamily,
    fontFamilyFallback: fallbacks,
    fontSize: 24,
    height: 30 / 24,
    fontWeight: FontWeight.w600,
    letterSpacing: -0.20,
  );

  static const TextStyle pageTitle = TextStyle(
    fontFamily: macFamily,
    fontFamilyFallback: fallbacks,
    fontSize: 20,
    fontFeatures: [FontFeature.tabularFigures()],
    height: 26 / 20,
    fontWeight: FontWeight.w600,
    letterSpacing: -0.20,
  );

  // Compact modal heading, one step below a page title.
  static const TextStyle resultTitle = TextStyle(
    fontFamily: macFamily,
    fontFamilyFallback: fallbacks,
    fontSize: 17,
    height: 22 / 17,
    fontWeight: FontWeight.w600,
    letterSpacing: -0.20,
  );

  static const TextStyle sectionTitle = TextStyle(
    fontFamily: macFamily,
    fontFamilyFallback: fallbacks,
    fontSize: 15,
    height: 20 / 15,
    fontWeight: FontWeight.w600,
    letterSpacing: 0,
  );

  static const TextStyle overline = TextStyle(
    fontFamily: macFamily,
    fontFamilyFallback: fallbacks,
    fontSize: 13,
    height: 18 / 13,
    fontWeight: FontWeight.w600,
    letterSpacing: 0,
  );

  static const TextStyle rowTitle = TextStyle(
    fontFamily: macFamily,
    fontFamilyFallback: fallbacks,
    fontSize: 13,
    height: 18 / 13,
    fontWeight: FontWeight.w500,
    letterSpacing: 0,
  );

  static const TextStyle button = rowTitle;

  static const TextStyle body = TextStyle(
    fontFamily: macFamily,
    fontFamilyFallback: fallbacks,
    fontSize: 13,
    height: 19 / 13,
    fontWeight: FontWeight.w400,
    letterSpacing: 0,
  );

  static const TextStyle secondary = TextStyle(
    fontFamily: macFamily,
    fontFamilyFallback: fallbacks,
    fontSize: 12,
    height: 17 / 12,
    fontWeight: FontWeight.w400,
    letterSpacing: 0,
  );

  static const TextStyle meta = TextStyle(
    fontFamily: macFamily,
    fontFamilyFallback: fallbacks,
    fontSize: 12,
    height: 16 / 12,
    fontWeight: FontWeight.w400,
    letterSpacing: 0,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  static const TextStyle caption = TextStyle(
    fontFamily: macFamily,
    fontFamilyFallback: fallbacks,
    fontSize: 11,
    height: 14 / 11,
    fontWeight: FontWeight.w500,
    letterSpacing: 0,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  static const TextStyle transcript = TextStyle(
    fontFamily: macFamily,
    fontFamilyFallback: fallbacks,
    fontSize: 16,
    height: 26 / 16,
    fontWeight: FontWeight.w400,
    letterSpacing: 0,
  );

  static const TextStyle timer = TextStyle(
    fontFamily: macFamily,
    fontFamilyFallback: fallbacks,
    fontSize: 28,
    height: 32 / 28,
    fontWeight: FontWeight.w500,
    letterSpacing: 0,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  static const TextStyle metaAction = TextStyle(
    fontFamily: macFamily,
    fontFamilyFallback: fallbacks,
    fontSize: 12,
    height: 16 / 12,
    fontWeight: FontWeight.w500,
    letterSpacing: 0,
    fontFeatures: [FontFeature.tabularFigures()],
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

  static const BoxShadow segmentThumb = BoxShadow(
    offset: Offset(0, 1),
    blurRadius: 3,
    color: Color(0x1F000000),
  );
  static const BoxShadow segmentThumbDark = BoxShadow(
    offset: Offset(0, 1),
    blurRadius: 3,
    color: Color(0x38000000),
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
  static const double railWidth = 80;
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
  static const double localRowHeight = 62;
  static const double deviceRowHeight = 56;
  static const double audioIconSize = 34;

  /// Horizontal battery gauge: bar width and stroke from spec §9.3.
  static const double gaugeWidth = 48;
  static const double gaugeThickness = 3;

  /// Square box reserved for a status dot or a small leading icon.
  static const double statusDotBox = 20;

  /// Live hero heights: 174 (list + detail), 208 (detail hero variant).
  static const double liveHeroHeight = 174;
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
