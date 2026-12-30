import 'package:material_ui/material_ui.dart';

import '../../theme/app_tokens.dart';

/// macOS System Settings grouped inset card used by Device and Settings.
///
/// Renders a crisp `surface` container with `10 pt` corners (`AppRadius.panel`)
/// and an optional hairline border, separating groups against the window
/// background. Callers keep their `device-*-section` / `settings-*-group` keys
/// on this widget.
class SectionGroup extends StatelessWidget {
  const SectionGroup({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.symmetric(
      horizontal: AppSpacing.lg,
      vertical: AppSpacing.md,
    ),
    this.borderColor,
  });

  final Widget child;

  /// Inner card padding (`16 pt` horizontal, `12 pt` vertical by default).
  final EdgeInsetsGeometry padding;

  /// Hairline colour; null leaves the edge unpainted.
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return Material(
      color: colors.surface,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: AppRadius.panelBorder,
        side: BorderSide(color: borderColor ?? Colors.transparent),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(padding: padding, child: child),
    );
  }
}
