import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../l10n/app_l10n.dart';
import '../../theme/app_tokens.dart';

class GradientScaffold extends StatelessWidget {
  const GradientScaffold({
    super.key,
    required this.child,
    this.appBar,
    this.bottom,
  });

  final Widget child;
  final PreferredSizeWidget? appBar;
  final Widget? bottom;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [context.appColors.gradientTop, context.appColors.gradientBottom],
        ),
      ),
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: appBar,
        body: child,
        bottomNavigationBar: bottom,
      ),
    );
  }
}

/// Rounded surface shared by sheet/onboarding content.
///
/// The opaque background lives on the [Material] so ink splashes, hover and
/// focus stay visible above it (a white child would cover them). The card
/// itself is flat in-window; [shadow] only forwards [context.appColors.cardShadow],
/// which is empty for the visual spec.
class SurfaceCard extends StatefulWidget {
  const SurfaceCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(AppSpacing.lg),
    this.onTap,
    this.borderColor,
    this.shadow = true,
  });

  final Widget child;
  final EdgeInsets padding;
  final VoidCallback? onTap;
  final Color? borderColor;
  final bool shadow;

  @override
  State<SurfaceCard> createState() => _SurfaceCardState();
}

class _SurfaceCardState extends State<SurfaceCard> {
  final FocusNode _focusNode = FocusNode(debugLabel: 'SurfaceCard');
  bool _focused = false;

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final duration = MediaQuery.of(context).disableAnimations
        ? Duration.zero
        : AppMotion.standard;
    final onTap = widget.onTap;
    final content = Padding(padding: widget.padding, child: widget.child);

    final surface = Material(
      color: context.appColors.bgCard,
      shape: RoundedRectangleBorder(
        borderRadius: AppRadius.panelBorder,
        side: BorderSide(color: widget.borderColor ?? context.appColors.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: onTap == null
          ? content
          : InkWell(
              onTap: onTap,
              borderRadius: AppRadius.panelBorder,
              focusNode: _focusNode,
              onFocusChange: (focused) => setState(() => _focused = focused),
              splashColor: context.appColors.accent.withValues(alpha: 0.08),
              highlightColor: context.appColors.accent.withValues(alpha: 0.04),
              child: content,
            ),
    );

    return AppFocusRing(
      focused: onTap != null && _focused,
      borderRadius: AppRadius.panelBorder,
      offset: AppSpacing.xxs,
      child: AnimatedContainer(
        duration: duration,
        curve: AppMotion.curve,
        decoration: BoxDecoration(
          borderRadius: AppRadius.panelBorder,
          boxShadow: widget.shadow ? context.appColors.cardShadow : const [],
        ),
        child: surface,
      ),
    );
  }
}

/// 2 px [context.appColors.focus] ring drawn outside a rounded surface.
///
/// Kept outside the card (via [Stack] with [Clip.none]) so the Material clip
/// never cuts it; [offset] is the gap between the surface edge and the ring.
/// Pass [drawInside] for edge-to-edge items (the navigation rail) whose
/// outside ring would extend past the window edge and be clipped.
class AppFocusRing extends StatelessWidget {
  const AppFocusRing({
    super.key,
    required this.focused,
    required this.borderRadius,
    required this.child,
    this.offset = AppSpacing.xxs,
    this.drawInside = false,
  });

  static const double _ringWidth = 2;

  final bool focused;
  final BorderRadius borderRadius;
  final double offset;
  final bool drawInside;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final inset = focused ? (drawInside ? 0.0 : offset + _ringWidth) : 0.0;
    final ringRadius = !focused || drawInside
        ? borderRadius
        : BorderRadius.only(
            topLeft: borderRadius.topLeft + Radius.circular(inset),
            topRight: borderRadius.topRight + Radius.circular(inset),
            bottomLeft: borderRadius.bottomLeft + Radius.circular(inset),
            bottomRight: borderRadius.bottomRight + Radius.circular(inset),
          );
    // Always keep the child in the same Stack slot so toggling focus never
    // remounts the subtree (which would drop the focused InkWell's node).
    // `passthrough` preserves the exact constraints the child had before.
    return Stack(
      fit: StackFit.passthrough,
      clipBehavior: Clip.none,
      children: [
        child,
        if (focused)
          Positioned(
            left: -inset,
            top: -inset,
            right: -inset,
            bottom: -inset,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: ringRadius,
                  border: Border.all(color: context.appColors.focus, width: _ringWidth),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class StatusPill extends StatelessWidget {
  const StatusPill({
    super.key,
    required this.label,
    required this.color,
    this.fillColor,
    this.textColor,
    this.icon,
  });

  final String label;

  /// Dot/icon and border colour; the identity of the state.
  final Color color;

  /// Opaque pill background. When null, maps [color] to the matching semantic
  /// fill token ([AppThemeColors.successFill], [AppThemeColors.warningFill],
  /// [AppThemeColors.accentSoft], [AppThemeColors.dangerFill],
  /// [AppThemeColors.recordFill], or [AppThemeColors.surfaceAlt]) so the
  /// 12 pt label clears WCAG AA 4.5:1 in both Light and Dark themes.
  final Color? fillColor;

  /// Label colour; null keeps [color]. Does not change the dot or border, so
  /// the state keeps its colour semantics.
  final Color? textColor;

  final IconData? icon;

  Color _resolvedFillColor(AppThemeColors colors) {
    final explicit = fillColor;
    if (explicit != null) return explicit;
    if (color == colors.success) return colors.successFill;
    if (color == colors.warning) return colors.warningFill;
    if (color == colors.accent) return colors.accentSoft;
    if (color == colors.danger) return colors.dangerFill;
    if (color == colors.record) return colors.recordFill;
    if (color == colors.textMuted || color == colors.iconMuted) {
      return colors.surfaceAlt;
    }
    return color.withValues(alpha: 0.14);
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: _resolvedFillColor(colors),
        borderRadius: AppRadius.pillBorder,
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final labelText = Text(
            label,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
            style: AppType.metaAction.copyWith(
              color: textColor ?? (color == colors.danger || color == colors.record
                  ? colors.dangerText
                  : color == colors.iconMuted ? colors.textMuted : color),
            ),
          );
          return Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 13, color: color),
                const SizedBox(width: 5),
              ] else ...[
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: color,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 6),
              ],
              // A bounded parent lets the label ellipsize instead of pushing
              // a non-flex row past its edge. Callers that measure the pill
              // intrinsically (scan sheet FittedBox) stay unbounded and keep
              // the plain Text so no flex child is laid out without room.
              if (constraints.hasBoundedWidth)
                Flexible(child: labelText)
              else
                labelText,
            ],
          );
        },
      ),
    );
  }
}

/// Inline, dismissible message card shared by Files/Device/Scan surfaces.
///
/// Errors are announced to assistive tech (`liveRegion`) and long messages are
/// clamped; the full text stays reachable through [onDetails] instead of
/// forcing an unbounded card into a narrow window. A caller may pass a null
/// [maxLines] for a persistent disclosure whose parent already scrolls (for
/// example the Files header), where the whole text must stay readable.
class InlineBanner extends StatelessWidget {
  const InlineBanner({
    super.key,
    required this.message,
    this.title,
    this.color,
    this.icon = Icons.error_outline_rounded,
    this.maxLines = 3,
    this.onDismiss,
    this.onDetails,
    this.detailsLabel,
    this.liveRegion = true,
  });

  final String message;
  final String? title;
  final Color? color;
  final IconData icon;

  /// Maximum rendered lines; null renders the full message and requires the
  /// caller to provide a bounded, scrollable parent.
  final int? maxLines;
  final VoidCallback? onDismiss;
  final VoidCallback? onDetails;

  /// Details action label; null falls back to the localized common copy at
  /// build time so the default can follow the active locale.
  final String? detailsLabel;
  final bool liveRegion;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final tint = color ?? context.appColors.coral;
    return Semantics(
      liveRegion: liveRegion,
      container: true,
      child: Container(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.md,
          AppSpacing.md,
          AppSpacing.sm,
          AppSpacing.md,
        ),
        decoration: BoxDecoration(
          color: tint.withValues(alpha: 0.08),
          borderRadius: AppRadius.panelBorder,
          border: Border.all(color: tint.withValues(alpha: 0.28)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 18, color: tint),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (title != null && title!.trim().isNotEmpty) ...[
                    Text(
                      title!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      // Static headings read as text, not links; [color] stays
                      // on the icon, border, fill and the details action.
                      style: AppType.rowTitle.copyWith(color: context.appColors.textPrimary),
                    ),
                    const SizedBox(height: AppSpacing.xxs),
                  ],
                  Text(
                    message,
                    maxLines: maxLines,
                    // `ellipsis` with a null maxLines collapses the paragraph
                    // to one ellipsized line on this Flutter build, hiding the
                    // rest of a disclosure/error reason. Only clip when the
                    // caller asked for a bounded number of lines.
                    overflow: maxLines == null ? null : TextOverflow.ellipsis,
                    style: AppType.body.copyWith(color: context.appColors.textPrimary),
                  ),
                  if (onDetails != null)
                    Padding(
                      padding: const EdgeInsets.only(top: AppSpacing.xs),
                      child: TextButton(
                        onPressed: onDetails,
                        style: TextButton.styleFrom(
                          foregroundColor: tint == context.appColors.danger
                              ? context.appColors.dangerText
                              : tint,
                          minimumSize: const Size(0, AppLayout.controlMd),
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.sm,
                          ),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: Text(detailsLabel ?? l.commonDetails),
                      ),
                    ),
                ],
              ),
            ),
            if (onDismiss != null)
              IconButton(
                tooltip: l.commonClose,
                visualDensity: VisualDensity.compact,
                onPressed: onDismiss,
                icon: const Icon(Icons.close_rounded, size: 18),
              ),
          ],
        ),
      ),
    );
  }
}

/// Shared battery threshold colour (bar / ring / text accent).
///
/// One definition keeps the device page, workbench header and onboarding
/// success cards on the same 50 / 20 thresholds.
Color batteryColorFor(int? percent, AppThemeColors colors) {
  if (percent == null) return colors.textMuted;
  if (percent > 50) return colors.success;
  if (percent > 20) return colors.warning;
  return colors.danger;
}

class BatteryRing extends StatelessWidget {
  const BatteryRing({
    super.key,
    required this.percent,
    this.size = 88,
    this.charging = false,
  });

  /// Null means the device has not reported this battery yet; the ring stays
  /// empty and renders 「—」 instead of inventing a 0 % reading.
  final int? percent;
  final double size;
  final bool charging;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final colors = context.appColors;
    final value = percent;
    final p = value == null ? 0.0 : value.clamp(0, 100) / 100.0;
    final color = batteryColorFor(value, colors);
    final label = value == null
        ? l.commonBatteryUnknown
        : charging
        ? l.commonBatteryChargingLabel('$value%')
        : '$value%';

    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _RingPainter(
          progress: p,
          color: color,
          trackColor: colors.border,
        ),
        child: Padding(
          padding: EdgeInsets.all(size * 0.14),
          // 13/12 pt inside a 64 pt ring fits at 1.3x; the box only absorbs
          // larger accessibility scales instead of shrinking them.
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Semantics(
              container: true,
              label: label,
              child: ExcludeSemantics(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (charging) ...[
                          Icon(
                            Icons.bolt_rounded,
                            color: context.appColors.amber,
                            size: 14,
                          ),
                          const SizedBox(width: AppSpacing.xxs),
                        ],
                        Text(
                          value == null ? '—' : '$value%',
                          style: AppType.rowTitle.copyWith(
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      charging ? l.commonCharging : l.commonBattery,
                      style: AppType.meta.copyWith(color: context.appColors.textMuted),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Horizontal battery readout (icon + percent + 3 pt bar).
///
/// Used from 1.3x text scaling, where the ring's inner label would be
/// squeezed; a null [percent] shows 「—」 and an empty bar, never a fake 0 %.
class BatteryGauge extends StatelessWidget {
  const BatteryGauge({super.key, required this.percent, this.charging = false});

  final int? percent;
  final bool charging;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final value = percent;
    final color = batteryColorFor(value, context.appColors);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          charging
              ? Icons.battery_charging_full_rounded
              : Icons.battery_std_rounded,
          size: 16,
          color: color,
        ),
        const SizedBox(width: AppSpacing.xs),
        Text(
          value == null ? '—' : '$value%',
          style: AppType.rowTitle.copyWith(
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        SizedBox(
          width: AppLayout.gaugeWidth,
          child: LinearProgressIndicator(
            value: value == null ? 0 : value.clamp(0, 100) / 100,
            minHeight: AppLayout.gaugeThickness,
            color: color,
            backgroundColor: context.appColors.surfaceAlt,
            semanticsLabel: l.commonBattery,
          ),
        ),
      ],
    );
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter({
    required this.progress,
    required this.color,
    required this.trackColor,
  });

  final double progress;
  final Color color;
  final Color trackColor;

  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    final r = size.width / 2 - 6;
    final bg = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 7
      ..strokeCap = StrokeCap.round;
    final fg = Paint()
      ..shader = SweepGradient(
        startAngle: -math.pi / 2,
        colors: [color.withValues(alpha: 0.4), color],
      ).createShader(Rect.fromCircle(center: c, radius: r))
      ..style = PaintingStyle.stroke
      ..strokeWidth = 7
      ..strokeCap = StrokeCap.round;

    canvas.drawCircle(c, r, bg);
    canvas.drawArc(
      Rect.fromCircle(center: c, radius: r),
      -math.pi / 2,
      2 * math.pi * progress,
      false,
      fg,
    );
  }

  @override
  bool shouldRepaint(covariant _RingPainter old) =>
      old.progress != progress ||
      old.color != color ||
      old.trackColor != trackColor;
}

class AccentButton extends StatelessWidget {
  const AccentButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.filled = true,
    this.color,
    this.expand = true,
    this.tooltip,
    this.height = AppLayout.controlLg,
    this.wrapLabel = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final bool filled;
  final Color? color;
  final bool expand;

  /// Minimum height; the button grows with its label when text scaling needs
  /// more room. Defaults to the primary [AppLayout.controlLg]; secondary
  /// actions pass [AppLayout.controlMd].
  final double height;

  /// Optional explanation, mostly for a disabled action (e.g. why a recording
  /// command is unavailable). Rendered as a [Tooltip] around the button.
  final String? tooltip;

  /// Whether a long label may wrap onto multiple lines inside the button.
  ///
  /// Keeps the default single-line ellipsis for compact controls; sheets with
  /// full-width primary actions opt in so translated labels stay complete.
  final bool wrapLabel;

  @override
  Widget build(BuildContext context) {
    final c = color ?? context.appColors.accent;
    final enabled = onPressed != null;
    final foreground = filled
        ? (c == context.appColors.record
              ? context.appColors.onRecord
              : context.appColors.onAccent)
        : c == context.appColors.record || c == context.appColors.danger
        ? context.appColors.dangerText
        : c;
    final compact = height <= AppLayout.controlMd;
    final child = Row(
      mainAxisAlignment: MainAxisAlignment.center,
      mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
      children: [
        if (icon != null) ...[
          Icon(icon, size: compact ? 16 : 18, color: foreground),
          SizedBox(width: compact ? AppSpacing.xs : AppSpacing.sm),
        ],
        Flexible(
          child: wrapLabel
              ? Text(
                  label,
                  softWrap: true,
                  style: AppType.button.copyWith(color: foreground),
                )
              : Text(
                  label,
                  overflow: TextOverflow.ellipsis,
                  style: AppType.button.copyWith(color: foreground),
                ),
        ),
      ],
    );

    final button = Opacity(
      opacity: enabled ? 1 : AppOpacity.disabled,
      child: Material(
        color: filled ? c : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: AppRadius.controlBorder,
          side: filled ? BorderSide.none : BorderSide(color: c),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed,
          borderRadius: AppRadius.controlBorder,
          hoverColor: (filled ? foreground : c).withValues(
            alpha: AppOpacity.hover,
          ),
          highlightColor: (filled ? foreground : c).withValues(
            alpha: AppOpacity.pressed,
          ),
          child: SizedBox(
            width: expand ? double.infinity : null,
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: height),
              child: Center(
                widthFactor: expand ? null : 1,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.md,
                  ),
                  child: child,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final message = tooltip;
    return message == null ? button : Tooltip(message: message, child: button);
  }
}

class InfoRow extends StatelessWidget {
  const InfoRow({
    super.key,
    required this.label,
    required this.value,
    this.padding = const EdgeInsets.symmetric(vertical: AppSpacing.sm),
  });

  final String label;
  final String value;

  /// Defaults to the historical 8 pt top/bottom rhythm. A group's first row
  /// passes [EdgeInsets.only] without the top so the SectionGroup's own top
  /// padding is not doubled.
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: padding,
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: AppType.body.copyWith(color: context.appColors.textSecondary),
            ),
          ),
          Expanded(
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: AppType.rowTitle.copyWith(
                color: context.appColors.textPrimary,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Compact switch used instead of a bare Material [Switch].
///
/// Material 3 lays a switch out in a 52 × 40 box whose track is 52 × 32. The
/// app draws it in a 40 × 24 slot: [FittedBox] scales the 52 × 32 track by
/// 0.75, so the visible track is 39 × 24, the thumb 18 and the 1 pt outline
/// 0.75 — close to a macOS System Settings toggle. The slot stays 40 × 24 as
/// the hit target and right-aligns the track with the content column.
class AppSwitch extends StatelessWidget {
  const AppSwitch({super.key, required this.value, required this.onChanged});

  /// Material 3 track size (`trackWidth` / `trackHeight` defaults).
  static const double _trackWidth = 52;
  static const double _trackHeight = 32;

  /// Material switch layout box under shrinkWrap + zero padding: the 32 pt
  /// track plus 4 pt of vertical tap padding above and below.
  static const double _layoutHeight = 40;

  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: AppLayout.switchSlotWidth,
      height: AppLayout.switchSlotHeight,
      child: FittedBox(
        fit: BoxFit.contain,
        alignment: Alignment.centerRight,
        clipBehavior: Clip.hardEdge,
        child: SizedBox(
          width: _trackWidth,
          height: _trackHeight,
          // The switch is 40 pt tall; let it overflow the 32 pt track box
          // symmetrically so only the track itself is scaled to fit.
          child: OverflowBox(
            minWidth: _trackWidth,
            maxWidth: _trackWidth,
            minHeight: _layoutHeight,
            maxHeight: _layoutHeight,
            child: Switch(value: value, onChanged: onChanged),
          ),
        ),
      ),
    );
  }
}

class SectionLabel extends StatelessWidget {
  const SectionLabel(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      // Tight left inset matching macOS System Settings grouped headers.
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.xs,
        0,
        0,
        AppSpacing.sm,
      ),
      child: Text(
        text,
        style: AppType.overline.copyWith(color: context.appColors.textPrimary),
      ),
    );
  }
}
