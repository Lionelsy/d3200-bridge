import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_l10n.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_tokens.dart';
import '../widgets/widgets.dart';

/// Controller slice rendered by [AppSidebar].
///
/// Live recording progress and transcript drafts notify the controller every
/// ~150 ms; the sidebar only depends on link, battery and list counts.
class _AppSidebarSnapshot {
  const _AppSidebarSnapshot({
    required this.connected,
    required this.headerBattery,
    required this.homeCount,
    required this.deviceCount,
    required this.hasDevice,
    required this.deviceName,
    required this.battery,
    required this.boxBattery,
  });

  final bool connected;
  final String? headerBattery;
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
      other.headerBattery == headerBattery &&
      other.homeCount == homeCount &&
      other.deviceCount == deviceCount &&
      other.hasDevice == hasDevice &&
      other.deviceName == deviceName &&
      other.battery == battery &&
      other.boxBattery == boxBattery;

  @override
  int get hashCode => Object.hash(
    connected,
    headerBattery,
    homeCount,
    deviceCount,
    hasDevice,
    deviceName,
    battery,
    boxBattery,
  );
}

/// Wide-window navigation: a 200 pt sidebar with device status on top and a
/// compact device card at the bottom.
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
      headerBattery: info == null ? null : '${info.displayBatteryPercent}%',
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
        child: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _SidebarHeader(
                connected: s.connected,
                battery: s.headerBattery,
              ),
              const SizedBox(height: AppSpacing.lg),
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
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SidebarHeader extends StatelessWidget {
  const _SidebarHeader({required this.connected, required this.battery});

  final bool connected;
  final String? battery;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final batteryText = battery;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.lg,
        AppSpacing.xl,
        AppSpacing.lg,
        0,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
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
                    style: AppType.sectionTitle.copyWith(color: context.appColors.textPrimary),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          Container(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.sm,
              vertical: AppSpacing.xs,
            ),
            decoration: BoxDecoration(
              color: context.appColors.surface,
              borderRadius: AppRadius.pillBorder,
              border: Border.all(color: context.appColors.border),
            ),
            // 2x text cannot fit status + battery on one 150 pt line, so the
            // pill wraps instead of overflowing its row.
            child: Wrap(
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.xxs,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: connected ? context.appColors.success : context.appColors.textMuted,
                  ),
                ),
                Text(
                  connected ? l.menuStateConnected : l.menuStateDisconnected,
                  style: AppType.meta.copyWith(color: context.appColors.textSecondary),
                ),
                if (connected && batteryText != null)
                  Text(
                    batteryText,
                    style: AppType.meta.copyWith(
                      color: context.appColors.textSecondary,
                    ),
                  ),
              ],
            ),
          ),
        ],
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
                  onTap: widget.onTap,
                  onFocusChange: (focused) {
                    if (focused != _focused) {
                      setState(() => _focused = focused);
                    }
                  },
                  child: AnimatedContainer(
                    duration: duration,
                    curve: AppMotion.curve,
                    decoration: BoxDecoration(
                      border: Border(
                        left: BorderSide(
                          width: 3,
                          color: selected
                              ? context.appColors.accent
                              : Colors.transparent,
                        ),
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        vertical: AppSpacing.xs,
                      ),
                      child: Row(
                        children: [
                          const SizedBox(width: AppSpacing.sm),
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
                                color: context.appColors.textMuted,
                              ),
                            ),
                            const SizedBox(width: AppSpacing.sm),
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
  });

  final bool connected;
  final bool hasDevice;
  final String name;
  final int? battery;
  final int? boxBattery;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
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

    return Container(
      constraints: const BoxConstraints(minHeight: 56),
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.sm,
      ),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: context.appColors.border)),
      ),
      child: Row(
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: context.appColors.surface,
              borderRadius: AppRadius.controlBorder,
              border: Border.all(color: context.appColors.border),
            ),
            child: Icon(
              hasDevice ? Icons.headphones_rounded : Icons.link_off_rounded,
              size: 18,
              color: hasDevice ? context.appColors.iconMuted : context.appColors.textMuted,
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
                      color: context.appColors.textPrimary,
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
                    style: AppType.meta.copyWith(color: context.appColors.textMuted),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
