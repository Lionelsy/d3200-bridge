import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_l10n.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_tokens.dart';
import '../widgets/widgets.dart';

/// Medium-window navigation: a 64 pt icon rail.
///
/// Selected items get a 3 px accent bar on the leading edge and an
/// `accentSoft` background. The navigation keys are the same as the bottom
/// bar, so tests can drive either form. The bottom of the rail owns the single
/// recording entry (`rail-record-control`, 36 pt); pause/stop stay in the
/// shared activity bar / detail player and are not duplicated here.
class AppNavigationRail extends StatelessWidget {
  const AppNavigationRail({
    super.key,
    required this.index,
    required this.onSelect,
  });

  final int index;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Selector<RecorderController, bool>(
      selector: (_, controller) => controller.canStartRecording,
      builder: (context, canStart, _) => Container(
        key: const ValueKey('app-navigation-rail'),
        width: AppLayout.railWidth,
        color: context.appColors.bgSidebar,
        child: SafeArea(
          child: Column(
            children: [
              const SizedBox(height: AppSpacing.sm),
              _RailItem(
                key: const ValueKey('nav-home'),
                icon: Icons.home_rounded,
                label: l.navHome,
                selected: index == 0,
                onTap: () => onSelect(0),
              ),
              const SizedBox(height: AppSpacing.xs),
              _RailItem(
                key: const ValueKey('nav-device'),
                icon: Icons.devices_rounded,
                label: l.navDevice,
                selected: index == 1,
                onTap: () => onSelect(1),
              ),
              const SizedBox(height: AppSpacing.xs),
              _RailItem(
                key: const ValueKey('nav-settings'),
                icon: Icons.settings_rounded,
                label: l.navSettings,
                selected: index == 2,
                onTap: () => onSelect(2),
              ),
              const Spacer(),
              _RailRecordControl(
                controller: context.read<RecorderController>(),
                enabled: canStart,
              ),
              const SizedBox(height: AppSpacing.lg),
            ],
          ),
        ),
      ),
    );
  }
}

/// The rail's single record entry: a 36 pt circular button.
class _RailRecordControl extends StatelessWidget {
  const _RailRecordControl({required this.controller, required this.enabled});

  final RecorderController controller;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return IconButton(
      key: const ValueKey('rail-record-control'),
      tooltip: l.menuStartRecording,
      onPressed: enabled ? controller.startRecord : null,
      icon: const Icon(Icons.fiber_manual_record_rounded, size: 16),
      style: IconButton.styleFrom(
        minimumSize: const Size.square(36),
        maximumSize: const Size.square(36),
        padding: EdgeInsets.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        backgroundColor: context.appColors.record,
        foregroundColor: context.appColors.onRecord,
        disabledBackgroundColor: context.appColors.surfaceAlt,
        disabledForegroundColor: context.appColors.textMuted,
        shape: const CircleBorder(),
      ),
    );
  }
}

class _RailItem extends StatefulWidget {
  const _RailItem({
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
  State<_RailItem> createState() => _RailItemState();
}

class _RailItemState extends State<_RailItem> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final selected = widget.selected;
    final color = selected ? context.appColors.accent : context.appColors.textSecondary;
    final duration = MediaQuery.of(context).disableAnimations
        ? Duration.zero
        : AppMotion.standard;
    return Semantics(
      button: true,
      selected: selected,
      label: widget.label,
      child: AppFocusRing(
        focused: _focused,
        borderRadius: AppRadius.controlBorder,
        drawInside: true,
        child: SizedBox(
          // Stretch to the full 64 pt rail. A centred intrinsic-width item
          // left the selected fill and 3 pt accent bar floating ~19 pt inside
          // the rail and made the tap target only ~26 pt wide.
          width: double.infinity,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 56),
            child: Material(
              color: selected ? context.appColors.accentSoft : Colors.transparent,
              animationDuration: duration,
              child: InkWell(
                onTap: widget.onTap,
                onFocusChange: (focused) {
                  if (focused != _focused) setState(() => _focused = focused);
                },
                child: AnimatedContainer(
                  duration: duration,
                  curve: AppMotion.curve,
                  decoration: BoxDecoration(
                    border: Border(
                      left: BorderSide(
                        color: selected ? context.appColors.accent : Colors.transparent,
                        width: 3,
                      ),
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(widget.icon, color: color, size: 20),
                      const SizedBox(height: AppSpacing.xs),
                      // The outer Semantics owns the button label; keep the
                      // visible copy out of the computed node. The 64 pt rail
                      // can truncate a long label, so the full text stays in a
                      // pointer tooltip.
                      Tooltip(
                        message: widget.label,
                        excludeFromSemantics: true,
                        child: ExcludeSemantics(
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
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
