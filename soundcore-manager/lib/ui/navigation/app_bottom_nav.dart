import 'package:material_ui/material_ui.dart';

import '../../l10n/app_l10n.dart';
import '../../theme/app_theme.dart';
import '../../theme/app_tokens.dart';
import '../widgets/widgets.dart';

/// Narrow-window navigation.
///
/// The `bottom-navigation-bar` shape is a test contract: a full-width
/// [Container] with a top border and **no** `borderRadius`. The shared dock
/// (background + safe area) lives in the shell; this widget only paints the
/// bar itself. The `active-tab-indicator` must stay below the "首页" label.
class AppBottomNav extends StatelessWidget {
  const AppBottomNav({super.key, required this.index, required this.onSelect});

  final int index;
  final ValueChanged<int> onSelect;

  /// Hairline top border. A [BoxDecoration] border reserves its stroke inside
  /// the container's layout box, so the top inset subtracts it to keep the
  /// visible geometry on the 4 pt rhythm.
  static const double _topBorderWidth = 1;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Container(
      key: const ValueKey('bottom-navigation-bar'),
      constraints: const BoxConstraints(minHeight: AppLayout.bottomNavHeight),
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.md,
        AppSpacing.xs - _topBorderWidth,
        AppSpacing.md,
        AppSpacing.xs,
      ),
      decoration: const BoxDecoration(
        border: Border(
          top: BorderSide(color: AppColors.border, width: _topBorderWidth),
        ),
      ),
      child: Row(
        children: [
          _BottomNavItem(
            key: const ValueKey('nav-home'),
            icon: Icons.home_rounded,
            label: l.navHome,
            selected: index == 0,
            onTap: () => onSelect(0),
          ),
          _BottomNavItem(
            key: const ValueKey('nav-device'),
            icon: Icons.devices_rounded,
            label: l.navDevice,
            selected: index == 1,
            onTap: () => onSelect(1),
          ),
          _BottomNavItem(
            key: const ValueKey('nav-settings'),
            icon: Icons.settings_rounded,
            label: l.navSettings,
            selected: index == 2,
            onTap: () => onSelect(2),
          ),
        ],
      ),
    );
  }
}

class _BottomNavItem extends StatefulWidget {
  const _BottomNavItem({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_BottomNavItem> createState() => _BottomNavItemState();
}

class _BottomNavItemState extends State<_BottomNavItem> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final selected = widget.selected;
    final color = selected ? AppColors.accent : AppColors.textSecondary;
    final duration = MediaQuery.of(context).disableAnimations
        ? Duration.zero
        : AppMotion.standard;
    return Expanded(
      child: Semantics(
        button: true,
        selected: selected,
        label: widget.label,
        child: AppFocusRing(
          focused: _focused,
          borderRadius: AppRadius.controlBorder,
          child: InkWell(
            onTap: widget.onTap,
            onFocusChange: (focused) {
              if (focused != _focused) setState(() => _focused = focused);
            },
            child: AnimatedContainer(
              duration: duration,
              curve: AppMotion.curve,
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(widget.icon, color: color, size: 20),
                  const SizedBox(height: AppSpacing.xs),
                  // The outer Semantics owns the button label; keep the
                  // visible copy out of the computed node.
                  ExcludeSemantics(
                    child: Text(
                      widget.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppType.meta.copyWith(
                        color: color,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w500,
                      ),
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  AnimatedContainer(
                    key: selected
                        ? const ValueKey('active-tab-indicator')
                        : null,
                    duration: duration,
                    curve: AppMotion.curve,
                    width: selected ? 22 : 0,
                    height: 2,
                    color: selected ? AppColors.accent : Colors.transparent,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
