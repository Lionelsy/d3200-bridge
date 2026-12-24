part of '../settings_screen.dart';

/// Row-end secondary text action: 32 pt tall, with the label flush to the
/// content column's right edge.
///
/// The shared [TextButton] theme pads 12 pt on both sides, which leaves the
/// visible label short of the switches and hairlines in the same column. The
/// 8 pt left padding keeps the tap target clear of the text it follows.
const ButtonStyle _rowActionStyle = ButtonStyle(
  minimumSize: WidgetStatePropertyAll(Size(0, AppLayout.controlMd)),
  padding: WidgetStatePropertyAll(
    EdgeInsets.only(left: AppSpacing.sm, right: 0),
  ),
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
);

void _showSettingsToast(BuildContext context, String text) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  messenger
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));
}

class _ThemeRow extends StatelessWidget {
  const _ThemeRow({required this.value, required this.onChanged});

  final AppThemeMode value;
  final Future<SettingsApplyResult> Function(AppThemeMode) onChanged;

  static String _labelFor(BuildContext context, AppThemeMode mode) {
    final l = context.l10n;
    return switch (mode) {
      AppThemeMode.system => l.settingsThemeSystem,
      AppThemeMode.light => l.settingsThemeLight,
      AppThemeMode.dark => l.settingsThemeDark,
    };
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          l.settingsThemeTitle,
          style: AppType.rowTitle.copyWith(color: context.appColors.textPrimary),
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          l.settingsThemeSubtitle,
          style: TextStyle(
            color: context.appColors.textSecondary,
            fontSize: 12,
            height: 1.3,
          ),
        ),
        const SizedBox(height: AppSpacing.sm),
        Align(
          alignment: Alignment.centerLeft,
          child: AdaptiveSegmented<AppThemeMode>(
            controlKey: const ValueKey('settings-app-theme'),
            segments: [
              for (final mode in AppThemeMode.values)
                ButtonSegment(
                  value: mode,
                  label: Text(_labelFor(context, mode)),
                ),
            ],
            selected: {value},
            showSelectedIcon: false,
            onSelectionChanged: (selection) async {
              if (selection.isEmpty) return;
              final next = selection.first;
              final result = await onChanged(next);
              if (!context.mounted || result.ok) return;
              _showSettingsToast(context, result.message);
            },
          ),
        ),
      ],
    );
  }
}

class _LanguageRow extends StatelessWidget {
  const _LanguageRow({required this.value, required this.onChanged});

  final AppLocale value;
  final Future<SettingsApplyResult> Function(AppLocale) onChanged;

  static String _labelFor(BuildContext context, AppLocale locale) {
    final l = context.l10n;
    return switch (locale) {
      AppLocale.system => l.settingsLanguageSystem,
      AppLocale.zh => l.settingsLanguageZh,
      AppLocale.en => l.settingsLanguageEn,
    };
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l.settingsLanguageTitle, style: AppType.rowTitle.copyWith(color: context.appColors.textPrimary)),
              const SizedBox(height: AppSpacing.xs),
              Text(
                l.settingsLanguageSubtitle,
                style: TextStyle(
                  color: context.appColors.textSecondary,
                  fontSize: 12,
                  height: 1.3,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: AppSpacing.md),
        SizedBox(
          height: 40,
          child: PopupMenuButton<AppLocale>(
            key: const ValueKey('settings-app-locale'),
            tooltip: l.settingsLanguageTitle,
            initialValue: value,
            padding: EdgeInsets.zero,
            onSelected: (next) async {
              final result = await onChanged(next);
              if (!context.mounted || result.ok) return;
              _showSettingsToast(context, result.message);
            },
            itemBuilder: (context) => [
              for (final option in AppLocale.values)
                PopupMenuItem<AppLocale>(
                  key: ValueKey('settings-app-locale-${option.persistedName}'),
                  value: option,
                  child: Text(_labelFor(context, option)),
                ),
            ],
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(_labelFor(context, value), style: AppType.secondary.copyWith(color: context.appColors.textSecondary)),
                  const SizedBox(width: AppSpacing.xs),
                  Icon(
                    Icons.arrow_drop_down,
                    size: 18,
                    color: context.appColors.textSecondary,
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _SettingsSwitch extends StatelessWidget {
  const _SettingsSwitch({
    super.key,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
    this.subtitleColor,
  });

  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  /// Usually the theme's secondary text; a row whose subtitle carries a
  /// degraded/failed reason passes warning or danger.
  final Color? subtitleColor;

  @override
  Widget build(BuildContext context) {
    // Merge the title/subtitle with the Switch's own `toggled` semantics so a
    // screen reader announces "自动传输 … 开关，开" instead of a bare toggle.
    return MergeSemantics(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: AppType.rowTitle.copyWith(color: context.appColors.textPrimary)),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  subtitle,
                  style: TextStyle(
                    color: subtitleColor ?? context.appColors.textSecondary,
                    fontSize: 12,
                    height: 1.3,
                  ),
                ),
              ],
            ),
          ),
          // A 40×24 slot keeps the 24 pt track level with the title's first
          // line instead of stretching the row to the Material switch's 48 pt
          // tap target. [AppSwitch] keeps a real Material `Switch` so the
          // shared switchTheme colours and the type the settings tests tap
          // stay in place.
          const SizedBox(width: AppSpacing.md),
          AppSwitch(value: value, onChanged: onChanged),
        ],
      ),
    );
  }
}
