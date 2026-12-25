import 'package:material_ui/material_ui.dart';

import '../../theme/app_tokens.dart';

/// A segmented control that falls back to a dropdown menu when its labels do
/// not fit the available width.
///
/// With enough room it renders a [SegmentedButton] unchanged. When the
/// estimated segment row is wider than the incoming constraint (narrow
/// windows or large text scales), it renders a [PopupMenuButton] shaped like
/// the settings language row: the current selection, a dropdown arrow, and
/// the full selection in the tooltip and menu items.
class AdaptiveSegmented<T> extends StatelessWidget {
  const AdaptiveSegmented({
    super.key,
    this.controlKey,
    required this.segments,
    required this.selected,
    required this.onSelectionChanged,
    this.showSelectedIcon = false,
    this.tooltip,
    this.icon,
  });

  /// Key handed to the rendered [SegmentedButton] or [PopupMenuButton].
  ///
  /// It is never placed on the wrapper, so callers and tests that look the
  /// control up by key keep finding the actual interactive widget.
  final Key? controlKey;

  final List<ButtonSegment<T>> segments;

  final Set<T> selected;

  final ValueChanged<Set<T>>? onSelectionChanged;

  final bool showSelectedIcon;

  /// Tooltip for the dropdown fallback; defaults to the selected label.
  final String? tooltip;

  /// Optional leading icon for the dropdown fallback trigger.
  final Widget? icon;

  /// Horizontal chrome per segment (button padding and divider).
  static const double _segmentChrome = 24;

  /// Outer track padding added by the recessed macOS segmented container.
  static const double _border = 4;

  /// Average Latin glyph advance at the control font size.
  static const double _latinGlyph = 7;

  /// Full-width glyph advance (CJK, full-width punctuation).
  static const double _wideGlyph = 13;

  /// Dropdown trigger height, matching the settings language row.
  static const double _menuTriggerHeight = 40;

  static String _labelText(Widget? label) {
    if (label is Text) {
      return label.data ?? label.textSpan?.toPlainText() ?? '';
    }
    return '';
  }

  /// Estimated intrinsic width of the segmented row at [scale].
  ///
  /// Calibrated against the 13 pt control font: full-width runes advance
  /// 13 pt, other runes 7 pt, each segment carries its horizontal chrome and
  /// the container adds its border.
  double _estimatedWidth(double scale) {
    var width = _border;
    for (final segment in segments) {
      width += _segmentChrome;
      for (final rune in _labelText(segment.label).runes) {
        width += (rune >= 0x2E80 ? _wideGlyph : _latinGlyph) * scale;
      }
    }
    return width;
  }

  ButtonSegment<T>? _selectedSegment() {
    for (final segment in segments) {
      if (selected.contains(segment.value)) return segment;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final scale = MediaQuery.textScalerOf(context).scale(13) / 13;
        final required = _estimatedWidth(scale);
        final fits =
            !constraints.hasBoundedWidth || required <= constraints.maxWidth;
        if (fits) {
          final colors = context.appColors;
          final isDark = Theme.of(context).brightness == Brightness.dark;
          final reduceMotion = MediaQuery.disableAnimationsOf(context);
          final selectedIndex = segments.indexWhere(
            (segment) => selected.contains(segment.value),
          );
          final thumbAlignment = segments.length <= 1
              ? AlignmentDirectional.center
              : AlignmentDirectional(
                  -1.0 + 2.0 * selectedIndex / (segments.length - 1),
                  0,
                );
          return Container(
            padding: const EdgeInsets.all(AppSpacing.xxs),
            decoration: BoxDecoration(
              color: colors.surfaceAlt,
              borderRadius: AppRadius.controlBorder,
            ),
            child: Stack(
              children: [
                if (selectedIndex >= 0 && segments.isNotEmpty)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: AnimatedAlign(
                        duration: reduceMotion
                            ? Duration.zero
                            : AppMotion.standard,
                        curve: AppMotion.curve,
                        alignment: thumbAlignment,
                        child: FractionallySizedBox(
                          widthFactor: 1 / segments.length,
                          heightFactor: 1,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: colors.surface,
                              borderRadius: AppRadius.segmentThumbBorder,
                              boxShadow: isDark
                                  ? null
                                  : const [AppShadows.segmentThumb],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                SegmentedButton<T>(
                  key: controlKey,
                  segments: segments,
                  selected: selected,
                  showSelectedIcon: showSelectedIcon,
                  onSelectionChanged: onSelectionChanged,
                  style: ButtonStyle(
                    backgroundColor: const WidgetStatePropertyAll(
                      Colors.transparent,
                    ),
                    side: const WidgetStatePropertyAll(BorderSide.none),
                    minimumSize: const WidgetStatePropertyAll(Size(0, 28)),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    shape: const WidgetStatePropertyAll(
                      RoundedRectangleBorder(
                        borderRadius: AppRadius.segmentThumbBorder,
                      ),
                    ),
                    foregroundColor: WidgetStateProperty.resolveWith((states) {
                      if (states.contains(WidgetState.disabled)) {
                        return colors.textMuted;
                      }
                      return states.contains(WidgetState.selected)
                          ? colors.textPrimary
                          : colors.textSecondary;
                    }),
                    textStyle: WidgetStateProperty.resolveWith(
                      (states) => AppType.button.copyWith(
                        fontWeight: states.contains(WidgetState.selected)
                            ? FontWeight.w600
                            : FontWeight.w500,
                      ),
                    ),
                    overlayColor: WidgetStateProperty.resolveWith((states) {
                      if (states.contains(WidgetState.selected)) {
                        return Colors.transparent;
                      }
                      if (states.contains(WidgetState.pressed)) {
                        return colors.textPrimary.withValues(
                          alpha: AppOpacity.pressed,
                        );
                      }
                      if (states.contains(WidgetState.hovered)) {
                        return colors.textPrimary.withValues(
                          alpha: AppOpacity.hover,
                        );
                      }
                      return null;
                    }),
                  ),
                ),
              ],
            ),
          );
        }
        final selectedSegment = _selectedSegment();
        final display =
            selectedSegment ?? (segments.isEmpty ? null : segments.first);
        final selectedLabel = display == null ? '' : _labelText(display.label);
        final enabled = onSelectionChanged != null;
        return SizedBox(
          height: _menuTriggerHeight,
          child: PopupMenuButton<T>(
            key: controlKey,
            enabled: enabled,
            tooltip: tooltip ?? (selectedLabel.isEmpty ? null : selectedLabel),
            initialValue: selectedSegment?.value,
            onSelected: enabled
                ? (value) => onSelectionChanged!({value})
                : null,
            itemBuilder: (context) => [
              for (final segment in segments)
                PopupMenuItem<T>(
                  value: segment.value,
                  enabled: enabled && segment.enabled,
                  child: segment.label ?? const SizedBox.shrink(),
                ),
            ],
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (icon != null) ...[
                    icon!,
                    const SizedBox(width: AppSpacing.xs),
                  ],
                  Flexible(
                    child: Text(
                      selectedLabel,
                      style: AppType.secondary.copyWith(color: context.appColors.textSecondary),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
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
        );
      },
    );
  }
}
