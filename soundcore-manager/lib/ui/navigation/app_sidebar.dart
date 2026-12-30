import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_l10n.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_tokens.dart';
import '../widgets/app_icons.dart';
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
/// clearance on top and a device card and a live bridge status at the bottom.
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
          border: Border(right: BorderSide(color: context.appColors.border)),
        ),
        child: SafeArea(
          child: LayoutBuilder(
            builder: (context, constraints) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const _SidebarHeader(),
                const SizedBox(height: 22),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.sm,
                    ),
                    children: [
                      _SidebarItem(
                        key: const ValueKey('nav-home'),
                        icon: AppGlyph.home,
                        label: l.navHome,
                        selected: index == 0,
                        onTap: () => onSelect(0),
                        count: s.homeCount,
                        countKey: const ValueKey('sidebar-count-home'),
                      ),
                      _SidebarItem(
                        key: const ValueKey('nav-device'),
                        icon: AppGlyph.mic,
                        label: l.navDevice,
                        selected: index == 1,
                        onTap: () => onSelect(1),
                        count: s.deviceCount,
                        countKey: const ValueKey('sidebar-count-device'),
                      ),
                      _SidebarItem(
                        key: const ValueKey('nav-settings'),
                        icon: AppGlyph.gear,
                        label: l.navSettings,
                        selected: index == 2,
                        onTap: () => onSelect(2),
                      ),
                    ],
                  ),
                ),
                _SidebarDeviceCard(
                  showProduct:
                      constraints.maxHeight >=
                      500 + MediaQuery.textScalerOf(context).scale(32),
                  connected: s.connected,
                  hasDevice: s.hasDevice,
                  name: s.hasDevice ? s.deviceName : l.commonNoDeviceConnected,
                  battery: s.battery,
                  boxBattery: s.boxBattery,
                  onTap: () => onSelect(1),
                ),
                const _BridgeFooter(),
              ],
            ),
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
          AppLayout.titlebarClearance + 14,
          AppSpacing.lg,
          0,
        ),
        child: Row(
          children: [
            Container(
              key: const ValueKey('sidebar-brand'),
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                color: context.appColors.accent,
                borderRadius: BorderRadius.circular(8),
              ),
              child: const AppIcon(
                AppGlyph.wave,
                size: 20,
                color: Colors.white,
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            Flexible(
              child: Tooltip(
                message: l.navBrand,
                child: Text(
                  'D3200 Bridge',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppType.sectionTitle.copyWith(
                    letterSpacing: -.25,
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

  final AppGlyph icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  /// Trailing 12 pt count; zero renders nothing (an empty library is quiet).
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
    final color = selected
        ? context.appColors.accent
        : context.appColors.textSecondary;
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
                color: selected
                    ? context.appColors.selected
                    : Colors.transparent,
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
                        AppIcon(widget.icon, size: 18, color: color),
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
                              style:
                                  (selected ? AppType.rowTitle : AppType.body)
                                      .copyWith(
                                        color: selected
                                            ? context.appColors.accentHover
                                            : context.appColors.textBody,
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
    required this.showProduct,
    required this.connected,
    required this.hasDevice,
    required this.name,
    required this.battery,
    required this.boxBattery,
    required this.onTap,
  });

  final bool connected;
  final bool hasDevice;
  final bool showProduct;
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
        color: Colors.transparent,
        shape: const RoundedRectangleBorder(
          borderRadius: AppRadius.panelBorder,
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          hoverColor: colors.hover,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              vertical: AppSpacing.sm,
              horizontal: AppSpacing.xs,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (showProduct) ...[
                  Stack(
                    alignment: Alignment.bottomCenter,
                    children: [
                      Positioned(
                        bottom: 3,
                        child: Transform.scale(
                          scaleX: 5,
                          child: const DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: RadialGradient(
                                colors: [Color(0x26000000), Color(0x00000000)],
                              ),
                            ),
                            child: SizedBox.square(dimension: 16),
                          ),
                        ),
                      ),
                      // The source has transparent margins on all four sides.
                      Transform.scale(
                        scale: 1.5,
                        child: Image.asset(
                          'assets/product/d3200_device_white.webp',
                          key: const ValueKey('sidebar-product'),
                          width: 108,
                          height: 108,
                          fit: BoxFit.contain,
                          excludeFromSemantics: true,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.sm),
                ],
                Tooltip(
                  message: name,
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppType.overline.copyWith(color: colors.textPrimary),
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                Tooltip(
                  message: batteryLine,
                  child: DefaultTextStyle(
                    style: AppType.meta.copyWith(color: colors.textSecondary),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: connected
                                ? colors.success
                                : colors.iconMuted,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            connected && battery != null
                                ? l.menuStateConnected
                                : batteryLine,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (connected && battery != null) ...[
                          const SizedBox(width: 6),
                          CustomPaint(
                            size: const Size(18, 10),
                            painter: _BatteryPainter(
                              battery!,
                              colors.textSecondary,
                              battery! > 20 ? colors.success : colors.warning,
                            ),
                          ),
                          const SizedBox(width: 4),
                          Text('$battery%'),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _BatteryPainter extends CustomPainter {
  const _BatteryPainter(this.percent, this.color, this.fill);
  final Color fill;
  final int percent;
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    canvas.drawRRect(
      RRect.fromLTRBR(.5, .5, 15.5, 9.5, const Radius.circular(2)),
      paint,
    );
    paint.style = PaintingStyle.fill;
    canvas.drawRRect(
      RRect.fromLTRBR(17, 3, 18, 7, const Radius.circular(.5)),
      paint,
    );
    canvas.drawRRect(
      RRect.fromLTRBR(
        2,
        2,
        2 + 12 * percent.clamp(0, 100) / 100,
        8,
        const Radius.circular(1),
      ),
      paint..color = fill,
    );
  }

  @override
  bool shouldRepaint(_BatteryPainter oldDelegate) =>
      percent != oldDelegate.percent ||
      color != oldDelegate.color ||
      fill != oldDelegate.fill;
}

class _BridgeFooter extends StatelessWidget {
  const _BridgeFooter();
  @override
  Widget build(BuildContext context) {
    final (health, input) = context.select(
      (RecorderController c) => (c.bridgeHealth, c.audioInput),
    );
    final l = context.l10n;
    final colors = context.appColors;
    final warning = input.supported && !input.pluginInstalled
        ? l.connectionDriverNotInstalled
        : input.supported && input.deviceId == null
        ? l.healthLabelNotReady
        : health.endToEndReady && input.needsAttention
        ? l.menuDefaultInputNotDefault
        : null;
    final status = warning ?? health.label;
    final tone = warning == null && health.endToEndReady
        ? colors.success
        : warning != null || health.needsExplanation
        ? colors.warning
        : colors.textSecondary;
    return Tooltip(
      message: [
        l.settingsAudioPipelineMicLabel,
        status,
        ?health.reason,
        ?health.nextStep,
      ].join(' · '),
      child: Container(
        key: const ValueKey('sidebar-bridge'),
        constraints: const BoxConstraints(minHeight: 46),
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.xs,
        ),
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: colors.border)),
        ),
        child: Row(
          children: [
            AppIcon(AppGlyph.headphones, size: 16, color: colors.textSecondary),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                l.settingsAudioPipelineMicLabel,
                style: AppType.meta.copyWith(color: colors.textSecondary),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 4),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 80),
              child: Text(
                status,
                key: const ValueKey('sidebar-bridge-status'),
                textAlign: TextAlign.end,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: AppType.meta.copyWith(color: tone),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
