import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../theme/app_tokens.dart';
import 'app_icons.dart';

enum SegmentWidth { fill, fit }

/// Shared desktop chrome for a [SegmentedButton] or the library [TabBar].
/// Keep the focus ring inside the track so that focus never moves a label.
class SegmentTrack extends StatelessWidget {
  const SegmentTrack({super.key, required this.child});

  final Widget child;

  static TextStyle get unselectedStyle =>
      AppType.button.copyWith(fontWeight: FontWeight.w400);

  static BoxDecoration thumb(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return BoxDecoration(
      color: context.appColors.segmentThumb,
      borderRadius: AppRadius.segmentThumbBorder,
      border: Border.all(
        width: dark ? 0.75 : 0.5,
        color: dark
            ? Colors.white.withValues(alpha: 0.09)
            : Colors.black.withValues(alpha: 0.05),
      ),
      boxShadow: [dark ? AppShadows.segmentThumbDark : AppShadows.segmentThumb],
    );
  }

  static WidgetStateProperty<Color?> overlay(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final ink = dark ? Colors.white : Colors.black;
    final focus = context.appColors.accent.withValues(alpha: AppOpacity.hover);
    return WidgetStateProperty.resolveWith((states) {
      if (states.contains(WidgetState.focused)) {
        return focus;
      }
      if (states.contains(WidgetState.pressed)) {
        return ink.withValues(alpha: dark ? 0.10 : 0.08);
      }
      if (states.contains(WidgetState.hovered) &&
          !states.contains(WidgetState.selected)) {
        return ink.withValues(alpha: dark ? 0.06 : 0.04);
      }
      return Colors.transparent;
    });
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return Focus(
      canRequestFocus: false,
      includeSemantics: false,
      child: Builder(
        builder: (context) => DecoratedBox(
          decoration: BoxDecoration(
            color: colors.segmentTrack,
            borderRadius: AppRadius.controlBorder,
            border: Focus.of(context).hasFocus
                ? Border.all(color: colors.focus, width: AppSpacing.xxs)
                : null,
          ),
          child: child,
        ),
      ),
    );
  }
}

/// Equal-width desktop segments, with a menu when the widest label won't fit.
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
    this.widthMode = SegmentWidth.fit,
  });

  /// Key of the interactive [SegmentedButton] or [PopupMenuButton].
  final Key? controlKey;
  final List<ButtonSegment<T>> segments;
  final Set<T> selected;
  final ValueChanged<Set<T>>? onSelectionChanged;
  final bool showSelectedIcon;
  final String? tooltip;
  final Widget? icon;
  final SegmentWidth widthMode;

  static const double _iconSize = 16;
  static const double _minSlot = 64;
  static const double _inset = AppSpacing.xxs;
  static const double _horizontalPad = AppSpacing.md;
  static const double _menuTriggerHeight = 40;

  static String _labelText(Widget? label) {
    if (label is Text) {
      return label.data ?? label.textSpan?.toPlainText() ?? '';
    }
    return '';
  }

  // Both weights matter: changing the selection must never change the width
  // or cause the control to switch between its menu and segmented forms.
  double _requiredWidth(BuildContext context) {
    final direction = Directionality.of(context);
    final scale = MediaQuery.textScalerOf(context);
    final locale = Localizations.maybeLocaleOf(context);
    final defaults = DefaultTextStyle.of(context).style;
    final styles = [
      defaults.merge(AppType.button),
      defaults.merge(SegmentTrack.unselectedStyle),
    ];
    final painter = TextPainter(maxLines: 1, textDirection: direction);
    var slot = _minSlot;
    for (final segment in segments) {
      final label = segment.label;
      var width = 0.0;
      if (label is Text) {
        painter
          ..textDirection = label.textDirection ?? direction
          ..textScaler = label.textScaler ?? scale
          ..locale = label.locale ?? locale;
        for (final style in styles) {
          painter
            ..text = TextSpan(
              text: label.data,
              style: style.merge(label.style),
              children: label.textSpan == null ? null : [label.textSpan!],
            )
            ..layout();
          width = math.max(width, painter.width);
        }
      }
      if (showSelectedIcon || segment.icon != null) {
        final leading = segment.icon;
        width += leading is Icon ? leading.size ?? _iconSize : _iconSize;
        // TextButton.icon uses a gap and an extra 4 pt trailing inset.
        if (label != null) width += AppSpacing.sm + AppSpacing.xs;
      }
      slot = math.max(slot, width.ceilToDouble() + _horizontalPad * 2);
    }
    painter.dispose();
    return slot * segments.length + _inset * 2;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final index = segments.indexWhere((s) => selected.contains(s.value));
        final requiredWidth = _requiredWidth(context);
        if (requiredWidth > constraints.maxWidth) {
          return _menu(context, index);
        }
        final fill =
            widthMode == SegmentWidth.fill && constraints.hasBoundedWidth;
        final width = fill ? constraints.maxWidth : requiredWidth;
        final slot = (width - _inset * 2) / segments.length;
        final dark = Theme.of(context).brightness == Brightness.dark;
        final line = 1 / MediaQuery.devicePixelRatioOf(context);
        final reduced = MediaQuery.disableAnimationsOf(context);
        return Align(
          alignment: AlignmentDirectional.centerStart,
          widthFactor: 1,
          heightFactor: 1,
          child: SizedBox(
            width: width,
            child: SegmentTrack(
              child: Padding(
                padding: const EdgeInsets.all(_inset),
                child: Stack(
                  children: [
                    for (var i = 1; i < segments.length; i++)
                      if (index != i && index != i - 1)
                        PositionedDirectional(
                          start: slot * i - line / 2,
                          top: 0,
                          bottom: 0,
                          child: Center(
                            child: Container(
                              width: line,
                              height: 16,
                              color: dark
                                  ? Colors.white.withValues(alpha: 0.12)
                                  : Colors.black.withValues(alpha: 0.10),
                            ),
                          ),
                        ),
                    if (index >= 0)
                      Positioned.fill(
                        child: AnimatedAlign(
                          duration: reduced
                              ? Duration.zero
                              : AppMotion.standard,
                          curve: AppMotion.curve,
                          alignment: AlignmentDirectional(
                            segments.length == 1
                                ? 0
                                : -1 + 2 * index / (segments.length - 1),
                            0,
                          ),
                          child: SizedBox(
                            width: slot,
                            height: double.infinity,
                            child: DecoratedBox(
                              decoration: SegmentTrack.thumb(context),
                            ),
                          ),
                        ),
                      ),
                    SegmentedButton<T>(
                      key: controlKey,
                      // The buttons divide exactly the same bounded width as
                      // the track. Intrinsic layout would ignore the extra space.
                      expandedInsets: EdgeInsets.zero,
                      segments: segments,
                      selected: selected,
                      showSelectedIcon: showSelectedIcon,
                      onSelectionChanged: onSelectionChanged,
                      style: _style(context, reduced),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  ButtonStyle _style(BuildContext context, bool reduced) {
    final colors = context.appColors;
    return ButtonStyle(
      // SegmentedButton forwards density and padding, but not minimumSize,
      // to each TextButton. -2 takes 8 pt off its 40 pt M3 minimum and off
      // each vertical inset. A scaled label can still grow beyond 32 pt.
      visualDensity: const VisualDensity(vertical: -2),
      padding: const WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: _horizontalPad, vertical: 12),
      ),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      alignment: Alignment.center,
      iconSize: const WidgetStatePropertyAll(_iconSize),
      animationDuration: reduced ? Duration.zero : AppMotion.quick,
      splashFactory: NoSplash.splashFactory,
      backgroundColor: const WidgetStatePropertyAll(Colors.transparent),
      side: const WidgetStatePropertyAll(BorderSide.none),
      shape: const WidgetStatePropertyAll(
        RoundedRectangleBorder(borderRadius: AppRadius.segmentThumbBorder),
      ),
      foregroundColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return colors.textMuted;
        return states.contains(WidgetState.selected)
            ? colors.textPrimary
            : colors.textBody;
      }),
      textStyle: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? AppType.button
            : SegmentTrack.unselectedStyle,
      ),
      overlayColor: SegmentTrack.overlay(context),
    );
  }

  Widget _menu(BuildContext context, int index) {
    final colors = context.appColors;
    final current = index >= 0 ? segments[index] : null;
    final label = _labelText((current ?? segments.first).label);
    final enabled = onSelectionChanged != null;
    final style = AppType.body.copyWith(
      color: enabled ? colors.textBody : colors.textMuted,
    );
    return Align(
      alignment: AlignmentDirectional.centerStart,
      widthFactor: 1,
      heightFactor: 1,
      child: PopupMenuButton<T>(
        key: controlKey,
        enabled: enabled,
        tooltip: tooltip ?? (label.isEmpty ? null : label),
        initialValue: current?.value,
        onSelected: enabled ? (value) => onSelectionChanged!({value}) : null,
        itemBuilder: (context) => [
          for (final segment in segments)
            PopupMenuItem<T>(
              value: segment.value,
              enabled: enabled && segment.enabled,
              textStyle: segment.enabled
                  ? style
                  : style.copyWith(color: colors.textMuted),
              child: segment.label ?? segment.icon ?? const SizedBox.shrink(),
            ),
        ],
        child: Container(
          constraints: const BoxConstraints(minHeight: _menuTriggerHeight),
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.sm,
            vertical: AppSpacing.xs,
          ),
          decoration: BoxDecoration(
            color: colors.segmentThumb,
            borderRadius: AppRadius.controlBorder,
            border: Border.all(color: colors.border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                icon!,
                const SizedBox(width: AppSpacing.xs),
              ],
              Flexible(
                child: Text(
                  label,
                  style: style,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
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
    );
  }
}
