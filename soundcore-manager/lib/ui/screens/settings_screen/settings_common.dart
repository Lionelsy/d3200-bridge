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

/// Use the field's available width, independent of the window and its rails.
/// A 480 pt card has two 16 pt insets. Resizing or scaling text moves the
/// label above the control so that the full line remains available to it.
class _SettingsFieldRow extends StatelessWidget {
  const _SettingsFieldRow({
    required this.label,
    required this.child,
    this.menu = false,
  });

  final bool menu;

  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final title = Text(
      label,
      style: AppType.rowTitle.copyWith(color: context.appColors.textPrimary),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = AppType.body.fontSize!;
        final stack =
            constraints.maxWidth < 480 - 2 * AppSpacing.lg ||
            MediaQuery.textScalerOf(context).scale(size) > size;
        // Keep the element path stable across resize so an active edit
        // retains its focus, selection and composing range.
        return Flex(
          direction: stack ? Axis.vertical : Axis.horizontal,
          crossAxisAlignment: stack
              ? CrossAxisAlignment.stretch
              : CrossAxisAlignment.center,
          children: [
            SizedBox(
              width: stack ? null : 144,
              child: ExcludeSemantics(child: title),
            ),
            SizedBox(
              width: stack ? 0 : AppSpacing.lg,
              height: stack ? AppSpacing.xs : 0,
            ),
            Expanded(
              flex: stack ? 0 : 1,
              child: Semantics(
                label: label,
                child: menu && !stack
                    ? Align(
                        alignment: Alignment.centerRight,
                        child: SizedBox(width: 225, height: 30, child: child),
                      )
                    : child,
              ),
            ),
          ],
        );
      },
    );
  }
}

class _SettingsMenuSurface extends StatelessWidget {
  const _SettingsMenuSurface({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return Material(
      color: colors.segmentThumb,
      shape: RoundedRectangleBorder(
        borderRadius: AppRadius.chipBorder,
        side: BorderSide(color: colors.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }
}

/// Keep the button and the overlay on the same body style. DropdownButton
/// would otherwise fall back to Material's heavier titleMedium style.
class _SettingsDropdown<T> extends StatelessWidget {
  const _SettingsDropdown({
    required this.controlKey,
    required this.label,
    required this.value,
    required this.items,
    required this.onChanged,
    this.hint,
  });

  final Key controlKey;
  final String label;
  final T? value;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T?>? onChanged;
  final String? hint;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final style = AppType.body.copyWith(color: colors.textBody);
    return _SettingsFieldRow(
      menu: true,
      label: label,
      child: _SettingsMenuSurface(
        child: DropdownButtonHideUnderline(
          child: Opacity(
            opacity: onChanged == null ? AppOpacity.disabled : 1,
            child: DropdownButton<T>(
              key: controlKey,
              value: value,
              hint: hint == null
                  ? null
                  : Text(hint!, overflow: TextOverflow.ellipsis),
              style: style,
              dropdownColor: colors.segmentThumb,
              borderRadius: AppRadius.chipBorder,
              isExpanded: true,
              isDense: true,
              padding: const EdgeInsets.symmetric(
                horizontal: 10,
                vertical: AppSpacing.xs,
              ),
              icon: const AppIcon(AppGlyph.updown, size: 16),
              iconSize: 16,
              iconEnabledColor: colors.textSecondary,
              items: items,
              onChanged: onChanged,
            ),
          ),
        ),
      ),
    );
  }
}

DropdownMenuItem<T> _settingsOption<T>(
  BuildContext context,
  T value,
  String label, {
  Key? key,
  Color? color,
}) {
  return DropdownMenuItem<T>(
    value: value,
    child: Text(
      label,
      key: key,
      style: AppType.body.copyWith(color: color ?? context.appColors.textBody),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    ),
  );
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
          style: AppType.secondary.copyWith(
            color: context.appColors.textSecondary,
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
    final colors = context.appColors;
    final style = AppType.body.copyWith(color: colors.textBody);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingsFieldRow(
          menu: true,
          label: l.settingsLanguageTitle,
          child: _SettingsMenuSurface(
            child: PopupMenuButton<AppLocale>(
              key: const ValueKey('settings-app-locale'),
              tooltip: l.settingsLanguageTitle,
              initialValue: value,
              color: colors.segmentThumb,
              padding: EdgeInsets.zero,
              onSelected: (next) async {
                final result = await onChanged(next);
                if (!context.mounted || result.ok) return;
                _showSettingsToast(context, result.message);
              },
              itemBuilder: (context) => [
                for (final option in AppLocale.values)
                  PopupMenuItem<AppLocale>(
                    key: ValueKey(
                      'settings-app-locale-${option.persistedName}',
                    ),
                    value: option,
                    child: Text(_labelFor(context, option), style: style),
                  ),
              ],
              child: Container(
                constraints: const BoxConstraints(minHeight: AppLayout.controlMd),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: AppSpacing.xs,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(_labelFor(context, value), style: style),
                    ),
                    const SizedBox(width: AppSpacing.xs),
                    AppIcon(
                      AppGlyph.updown,
                      size: 16,
                      color: colors.textSecondary,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          l.settingsLanguageSubtitle,
          style: AppType.secondary.copyWith(color: colors.textSecondary),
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
                  style: AppType.secondary.copyWith(
                    color: subtitleColor ?? context.appColors.textSecondary,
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

/// Minimum width the text column keeps in a side-by-side action row.
const double _settingsActionRowMinTextWidth = 200;

/// Width of the row-action button that renders [label]: the one-line label
/// in the button's effective text style plus [_rowActionStyle]'s horizontal
/// padding, never below its minimum width. [_SettingsActionRow] measures
/// with it.
@visibleForTesting
double settingsActionButtonWidth(BuildContext context, String label) {
  final theme = Theme.of(context);
  final resolved =
      theme.textButtonTheme.style?.textStyle?.resolve(<WidgetState>{}) ??
      theme.textTheme.labelLarge;
  final style = DefaultTextStyle.of(context).style.merge(resolved);
  final painter = TextPainter(
    text: TextSpan(text: label, style: style),
    maxLines: 1,
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
    locale: Localizations.maybeLocaleOf(context),
  )..layout(maxWidth: double.infinity);
  final labelWidth = painter.width;
  painter.dispose();
  final padding = _rowActionStyle.padding!.resolve(<WidgetState>{})!;
  final minWidth = _rowActionStyle.minimumSize!.resolve(<WidgetState>{})!.width;
  final width = labelWidth + padding.horizontal;
  return width < minWidth ? minWidth : width;
}

/// One text action in a [_SettingsActionRow].
class _SettingsAction {
  const _SettingsAction({
    required this.key,
    required this.label,
    required this.onPressed,
  });
  final Key key;
  final String label;
  final VoidCallback? onPressed;
}

/// Settings row: title + secondary subtitle, trailing text actions. At the
/// default text size actions sit at the row end level with the title block;
/// enlarged text, or a row narrower than the measured actions plus a readable
/// text column, stacks them right-aligned below the text.
class _SettingsActionRow extends StatelessWidget {
  const _SettingsActionRow({
    super.key,
    required this.title,
    required this.subtitle,
    required this.actions,
  });
  final String title;
  final String subtitle;
  final List<_SettingsAction> actions;
  @override
  Widget build(BuildContext context) {
    final textColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: AppType.rowTitle.copyWith(
            color: context.appColors.textPrimary,
          ),
        ),
        const SizedBox(height: AppSpacing.xxs),
        Text(
          subtitle,
          style: AppType.secondary.copyWith(
            color: context.appColors.textSecondary,
          ),
        ),
      ],
    );
    final actionWrap = Wrap(
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: AppSpacing.xs,
      runSpacing: AppSpacing.sm,
      children: [
        for (final action in actions)
          TextButton(
            key: action.key,
            style: _rowActionStyle,
            onPressed: action.onPressed,
            child: Text(action.label),
          ),
      ],
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        var actionsWidth = 0.0;
        for (var i = 0; i < actions.length; i++) {
          if (i > 0) actionsWidth += AppSpacing.xs;
          actionsWidth += settingsActionButtonWidth(context, actions[i].label);
        }
        final stack =
            MediaQuery.textScalerOf(context).scale(14) > 18 ||
            constraints.maxWidth <
                actionsWidth + AppSpacing.sm + _settingsActionRowMinTextWidth;
        // Stable element path across resize keeps focus and semantics.
        return Flex(
          direction: stack ? Axis.vertical : Axis.horizontal,
          crossAxisAlignment: stack
              ? CrossAxisAlignment.stretch
              : CrossAxisAlignment.start,
          children: [
            Expanded(flex: stack ? 0 : 1, child: textColumn),
            SizedBox(
              width: stack ? 0 : AppSpacing.sm,
              height: stack ? AppSpacing.xs : 0,
            ),
            actionWrap,
          ],
        );
      },
    );
  }
}
