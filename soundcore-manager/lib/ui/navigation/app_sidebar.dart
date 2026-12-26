import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_l10n.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_tokens.dart';
import '../widgets/widgets.dart';
import '../widgets/window_drag_area.dart';

/// Controller slice rendered by [AppSidebar].
///
/// Live recording progress and transcript drafts notify the controller every
/// ~150 ms; the sidebar only depends on link, battery and list counts.
class _AppSidebarSnapshot {
  const _AppSidebarSnapshot({
    required this.connected,
    required this.homeCount,
    required this.deviceCount,
    required this.hasDevice,
    required this.deviceName,
    required this.battery,
    required this.boxBattery,
  });

  final bool connected;
  final int homeCount;
  final int deviceCount;
  final bool hasDevice;
  final String deviceName;
  final int? battery;
  final int? boxBattery;

  @override
  bool operator ==(Object other) =>
      other is _AppSidebarSnapshot &&
      other.connected == connected &&
      other.homeCount == homeCount &&
      other.deviceCount == deviceCount &&
      other.hasDevice == hasDevice &&
      other.deviceName == deviceName &&
      other.battery == battery &&
      other.boxBattery == boxBattery;

  @override
  int get hashCode => Object.hash(
    connected,
    homeCount,
    deviceCount,
    hasDevice,
    deviceName,
    battery,
    boxBattery,
  );
}

/// Wide-window navigation: a 200 pt macOS source list sidebar with traffic-light
/// clearance on top and a clickable grouped device footer pill at the bottom.
///
/// Navigation keys match the bottom bar / rail (`nav-home`, `nav-device`,
/// `nav-settings`) so the shell contract stays stable across breakpoints.
class AppSidebar extends StatelessWidget {
  const AppSidebar({super.key, required this.index, required this.onSelect});

  final int index;
  final ValueChanged<int> onSelect;

  _AppSidebarSnapshot _snapshotOf(RecorderController controller) {
    final device = controller.activeDevice ?? controller.lastKnownDevice;
    // Owner-scoped: never fall back to `lastKnownInfo` without a device id or
    // another device's battery would be shown under the current name.
    final info = controller.infoForDevice(device?.id);
    final hasDevice = controller.displayDevice != null;
    return _AppSidebarSnapshot(
      connected: controller.connected,
      homeCount: controller.exportedPaths.length,
      deviceCount: controller.files.length,
      hasDevice: hasDevice,
      deviceName: hasDevice ? controller.displayDeviceName : '',
      battery: info?.battery,
      boxBattery: info?.boxBattery,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Selector<RecorderController, _AppSidebarSnapshot>(
      selector: (_, controller) => _snapshotOf(controller),
      builder: (context, s, _) => Container(
        key: const ValueKey('app-sidebar'),
        width: AppLayout.sidebarWidth,
        color: context.appColors.bgSidebar,
        foregroundDecoration: BoxDecoration(
          border: Border(
            right: BorderSide(color: context.appColors.border),
          ),
        ),
        child: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const _SidebarHeader(),
              const SizedBox(height: AppSpacing.md),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.sm,
                  ),
                  children: [
                    _SidebarItem(
                      key: const ValueKey('nav-home'),
                      icon: Icons.home_rounded,
                      label: l.navHome,
                      selected: index == 0,
                      onTap: () => onSelect(0),
                      count: s.homeCount,
                      countKey: const ValueKey('sidebar-count-home'),
                    ),
                    _SidebarItem(
                      key: const ValueKey('nav-device'),
                      icon: Icons.devices_rounded,
                      label: l.navDevice,
                      selected: index == 1,
                      onTap: () => onSelect(1),
                      count: s.deviceCount,
                      countKey: const ValueKey('sidebar-count-device'),
                    ),
                    _SidebarItem(
                      key: const ValueKey('nav-settings'),
                      icon: Icons.settings_rounded,
                      label: l.navSettings,
                      selected: index == 2,
                      onTap: () => onSelect(2),
                    ),
                  ],
                ),
              ),
              _SidebarDeviceCard(
                connected: s.connected,
                hasDevice: s.hasDevice,
                name: s.hasDevice ? s.deviceName : l.commonNoDeviceConnected,
                battery: s.battery,
                boxBattery: s.boxBattery,
                onTap: () => onSelect(1),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SidebarHeader extends StatelessWidget {
  const _SidebarHeader();

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return WindowDragArea(
      key: const ValueKey('window-drag-sidebar'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.lg,
          AppLayout.titlebarClearance,
          AppSpacing.lg,
          0,
        ),
        child: Row(
          children: [
            Icon(
              Icons.graphic_eq_rounded,
              size: 18,
              color: context.appColors.accent,
            ),
            const SizedBox(width: AppSpacing.sm),
            Flexible(
              child: Tooltip(
                message: l.navBrand,
                child: Text(
                  l.navBrand,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppType.sectionTitle.copyWith(
                    color: context.appColors.textPrimary,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SidebarItem extends StatefulWidget {
  const _SidebarItem({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.count = 0,
    this.countKey,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  /// Trailing 11 pt count; zero renders nothing (an empty library is quiet).
  final int count;

  /// Key placed on the count text, only mounted when [count] > 0.
  final Key? countKey;

  @override
  State<_SidebarItem> createState() => _SidebarItemState();
}

class _SidebarItemState extends State<_SidebarItem> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final selected = widget.selected;
    final color = selected ? context.appColors.accent : context.appColors.textSecondary;
    final duration = MediaQuery.of(context).disableAnimations
        ? Duration.zero
        : AppMotion.standard;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.xs),
      child: Semantics(
        button: true,
        selected: selected,
        label: widget.label,
        child: AppFocusRing(
          focused: _focused,
          borderRadius: AppRadius.controlBorder,
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minHeight: AppLayout.navItemMinHeight,
            ),
            child: ClipRRect(
              borderRadius: AppRadius.controlBorder,
              child: Material(
                color: selected ? context.appColors.selected : Colors.transparent,
                animationDuration: duration,
                borderRadius: AppRadius.controlBorder,
                child: InkWell(
                  borderRadius: AppRadius.controlBorder,
                  hoverColor: context.appColors.hover,
                  onTap: widget.onTap,
                  onFocusChange: (focused) {
                    if (focused != _focused) {
                      setState(() => _focused = focused);
                    }
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.sm,
                      vertical: AppSpacing.xs,
                    ),
                    child: Row(
                      children: [
                        Icon(widget.icon, size: 18, color: color),
                        const SizedBox(width: AppSpacing.sm),
                        Expanded(
                          // The outer Semantics already names the button;
                          // excluding the visible copy keeps the computed
                          // label from reading 「首页 首页」.
                          child: ExcludeSemantics(
                            child: Text(
                              widget.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppType.rowTitle.copyWith(
                                color: color,
                                fontWeight: selected
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                              ),
                            ),
                          ),
                        ),
                        if (widget.count > 0) ...[
                          const SizedBox(width: AppSpacing.xs),
                          Text(
                            '${widget.count}',
                            key: widget.countKey,
                            maxLines: 1,
                            style: AppType.meta.copyWith(
                              color: selected
                                  ? context.appColors.accent
                                  : context.appColors.textMuted,
                            ),
                          ),
                        ],
                      ],
                    ),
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

class _SidebarDeviceCard extends StatelessWidget {
  const _SidebarDeviceCard({
    required this.connected,
    required this.hasDevice,
    required this.name,
    required this.battery,
    required this.boxBattery,
    required this.onTap,
  });

  final bool connected;
  final bool hasDevice;
  final String name;
  final int? battery;
  final int? boxBattery;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final colors = context.appColors;
    final parts = <String>[];
    if (battery != null) {
      parts.add(l.menuMicBatteryShort('$battery%'));
    }
    if (boxBattery != null) {
      parts.add(l.menuBoxBatteryShort('$boxBattery%'));
    }
    final batteryLine = connected
        ? (parts.isEmpty ? l.menuBatteryReading : parts.join(' · '))
        : (hasDevice ? l.commonLastConnected : l.menuStateDisconnected);

    return Padding(
      padding: const EdgeInsets.all(AppSpacing.sm),
      child: Material(
        key: const ValueKey('sidebar-device-card'),
        color: colors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: AppRadius.panelBorder,
          side: BorderSide(color: colors.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          hoverColor: colors.hover,
          borderRadius: AppRadius.panelBorder,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 52),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.md,
                vertical: AppSpacing.sm,
              ),
              child: Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: connected ? colors.success : colors.iconMuted,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Tooltip(
                          message: name,
                          child: Text(
                            name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppType.secondary.copyWith(
                              color: colors.textPrimary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(height: AppSpacing.xs),
                        Tooltip(
                          message: batteryLine,
                          child: Text(
                            batteryLine,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppType.meta.copyWith(
                              color: colors.textMuted,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 14,
                    color: colors.iconMuted,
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
