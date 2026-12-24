import 'package:material_ui/material_ui.dart';

import '../../theme/app_tokens.dart';

/// Flat grouping used by Device and Settings (visual spec §6.2 / §6.3).
///
/// A [SectionGroup] is only a bottom hairline plus vertical padding — it is
/// deliberately **not** a [SurfaceCard]: the visual-spec pages stay flat,
/// with the 16 pt page-level gap separating groups. Callers keep their
/// `device-*-section` / `settings-*-group` keys on this widget.
class SectionGroup extends StatelessWidget {
  const SectionGroup({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.fromLTRB(
      0,
      AppSpacing.md,
      0,
      AppSpacing.lg,
    ),
    this.borderColor,
  });

  final Widget child;

  /// Inner padding; the default keeps the historical 12 / 16 rhythm.
  final EdgeInsetsGeometry padding;

  /// Hairline colour; null uses the theme border. The danger group passes a
  /// translucent red.
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(
            color: borderColor ?? context.appColors.border,
          ),
        ),
      ),
      child: Padding(padding: padding, child: child),
    );
  }
}
