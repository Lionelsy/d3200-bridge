import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../protocol/models.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';
import '../../theme/app_tokens.dart';
import 'connect_onboarding.dart';
import 'widgets.dart';

/// Feishu-style connect sheet: scan nearby D3200 devices and let the user pick
/// one. Persisted bound devices may still reconnect through the controller.
Future<void> showScanDevicesSheet(BuildContext context) {
  final c = context.read<RecorderController>();
  // Opening the sheet is an explicit "try now": restart the reconnect ladder
  // even when a scan is already running, so a failure schedules 2 s, not 5 min.
  c.resetScanBackoff();
  if (c.phase != AppPhase.scanning && c.phase != AppPhase.connecting) {
    unawaited(c.startScan());
  }
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: AppColors.bgElevated,
    shape: const RoundedRectangleBorder(
      // Sheets use the shared 12 pt popover/sheet radius (visual spec §4.4).
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(AppRadius.popover),
      ),
    ),
    builder: (ctx) => const ScanDevicesSheet(),
  );
}

class ScanDevicesSheet extends StatefulWidget {
  const ScanDevicesSheet({super.key});

  @override
  State<ScanDevicesSheet> createState() => _ScanDevicesSheetState();
}

class _ScanDevicesSheetState extends State<ScanDevicesSheet> {
  String? _connectingId;

  /// After GATT success, show Feishu success + tips carousel.
  bool _showOnboarding = false;

  // A previously bound device should just reconnect — only an unrecognized
  // device needs the user to pick it and go through bind onboarding.
  bool _autoConnectTried = false;

  @override
  void initState() {
    super.initState();
    // Retry scan if list stays empty (device may only advertise after case button).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final c = context.read<RecorderController>();
      // Covers a sheet mounted directly (not through [showScanDevicesSheet]).
      c.resetScanBackoff();
      if (c.phase != AppPhase.scanning && c.phase != AppPhase.connecting) {
        unawaited(c.startScan());
      }
    });
  }

  void _enterOnboarding() {
    // Pull a fresh battery snapshot for the success screen.
    final c = context.read<RecorderController>();
    unawaited(c.refreshInfo(silent: true));
    setState(() => _showOnboarding = true);
  }

  bool _isBoundMatch(RecorderController c, ScannedDevice d) {
    if (d.isBoundAdvertised) return true;
    if (!c.bound) return false;
    final saved = c.lastKnownDevice;
    if (saved == null) return false;
    if (d.id == saved.id) return true;
    return saved.macAddress != null && d.macAddress == saved.macAddress;
  }

  Future<void> _connectDevice(ScannedDevice d, {bool auto = false}) async {
    final c = context.read<RecorderController>();
    // Capture before connect: a successful first bind updates bound/device
    // state, and that must not turn the bind onboarding into a reconnect.
    final wasBound = _isBoundMatch(c, d);
    // A manual pick is an explicit attempt; the sheet's own auto-reconnect is
    // not, so it keeps whatever step of the ladder the controller is on.
    if (!auto) c.resetScanBackoff();
    _connectingId = d.id;
    setState(() {});
    await c.connect(d);
    if (!mounted) return;
    if (c.connected) {
      if (auto || wasBound) {
        // Reconnecting an already-bound device needs no bind/tips carousel.
        Navigator.of(context).pop();
        return;
      }
      _enterOnboarding();
    } else {
      _connectingId = null;
      setState(() {});
    }
  }

  void _maybeAutoConnectBound(RecorderController c) {
    if (_autoConnectTried || _showOnboarding) return;
    if (c.connected || c.phase == AppPhase.connecting) return;
    for (final d in c.devices) {
      if (_isBoundMatch(c, d)) {
        _autoConnectTried = true;
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => unawaited(_connectDevice(d, auto: true)),
        );
        return;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final scanning = c.phase == AppPhase.scanning;
    final connecting = c.phase == AppPhase.connecting;
    final maxHeight = MediaQuery.sizeOf(context).height * 0.82;
    final error = c.errorMessage;

    final showDeviceList = c.devices.isNotEmpty || connecting;
    _maybeAutoConnectBound(c);

    void dismissError() {
      final message = c.errorMessage;
      if (message != null) c.clearError(message);
    }

    final body = _showOnboarding
        ? ConnectOnboarding(
            onDone: () {
              if (context.mounted) Navigator.of(context).pop();
            },
            onClose: () {
              if (context.mounted) Navigator.of(context).pop();
            },
          )
        : showDeviceList
        ? _FoundDevicesPanel(
            devices: c.devices,
            connecting: connecting,
            connectingId: _connectingId ?? c.activeDevice?.id,
            busy: connecting || c.phase == AppPhase.busy,
            scanning: scanning,
            error: error,
            onDismissError: dismissError,
            onRescan: () {
              _connectingId = null;
              c.resetScanBackoff();
              unawaited(c.startScan());
            },
            onTapDevice: _connectDevice,
          )
        : _ConnectGuidePanel(
            scanning: scanning,
            connecting: connecting,
            error: error,
            onDismissError: dismissError,
            onRescan: () {
              c.resetScanBackoff();
              unawaited(c.startScan());
            },
          );

    // The guide and the onboarding are centred pages and keep the fixed
    // 82%-height sheet. A real device list is content-driven: one row must
    // not leave the rescan action stranded at the bottom of the sheet.
    // Onboarding wins even if scan results keep arriving behind it.
    final fixedHeight = _showOnboarding || !showDeviceList;

    final content = Column(
      mainAxisSize: fixedHeight ? MainAxisSize.max : MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: AppSpacing.sm),
        Center(
          child: Container(
            width: 40,
            height: 4,
            decoration: const BoxDecoration(
              color: AppColors.border,
              borderRadius: AppRadius.pillBorder,
            ),
          ),
        ),
        if (!_showOnboarding) _header(context),
        // A non-flex child would hand the device list unbounded height; the
        // loose flex keeps the sheet content-driven while still letting the
        // list size itself and scroll under the 82% cap.
        if (fixedHeight)
          Expanded(child: body)
        else
          Flexible(fit: FlexFit.loose, child: body),
      ],
    );

    return fixedHeight
        ? SizedBox(height: maxHeight, child: content)
        : ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxHeight),
            child: content,
          );
  }

  /// Title and close share one row so the sheet top does not start with an
  /// empty line; the 40 pt icon box ends on the 24 pt content edge.
  Widget _header(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(
      AppSpacing.xl,
      AppSpacing.sm,
      AppSpacing.xl,
      0,
    ),
    child: Row(
      children: [
        const Expanded(child: Text('扫描设备', style: AppType.sectionTitle)),
        IconButton(
          tooltip: '关闭',
          padding: EdgeInsets.zero,
          // The 40 pt icon box is the hit target; keep it from growing to the
          // padded 48 pt Material default so it ends on the 24 pt edge.
          style: IconButton.styleFrom(
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          onPressed: () => Navigator.pop(context),
          icon: const Icon(Icons.close_rounded),
        ),
      ],
    ),
  );
}

/// Feishu-style guide: seat mic in case, short-press bottom button.
class _ConnectGuidePanel extends StatefulWidget {
  const _ConnectGuidePanel({
    required this.scanning,
    required this.connecting,
    required this.onRescan,
    this.error,
    this.onDismissError,
  });

  final bool scanning;
  final bool connecting;
  final VoidCallback onRescan;
  final String? error;
  final VoidCallback? onDismissError;

  @override
  State<_ConnectGuidePanel> createState() => _ConnectGuidePanelState();
}

class _ConnectGuidePanelState extends State<_ConnectGuidePanel>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse;

  /// [RecorderController.adsSeen] advances per raw advertisement, but the
  /// controller only notifies when the parsed device list changes (C7 dedup).
  /// With no matching D3200 the list is always empty, so this diagnostic
  /// counter would stay frozen at the sheet-open value. Sample it locally at
  /// 1 Hz instead of waking every controller listener per scan batch.
  Timer? _adsSeenTick;

  @override
  void initState() {
    super.initState();
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    )..repeat(reverse: true);
    _adsSeenTick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || !widget.scanning) return;
      setState(() {});
    });
  }

  @override
  void dispose() {
    _adsSeenTick?.cancel();
    _adsSeenTick = null;
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Read the live counter: a constructor snapshot would never refresh here.
    final adsSeen = context.read<RecorderController>().adsSeen;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.xl,
        AppSpacing.md,
        AppSpacing.xl,
        AppSpacing.xxl,
      ),
      child: Column(
        children: [
          const SizedBox(height: 12),
          // Product + soft pulse (Feishu points at case button).
          SizedBox(
            height: 220,
            child: Stack(
              alignment: Alignment.center,
              children: [
                AnimatedBuilder(
                  animation: _pulse,
                  builder: (context, child) {
                    final t = Curves.easeInOut.transform(_pulse.value);
                    return Container(
                      width: 120 + 40 * t,
                      height: 120 + 40 * t,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: AppColors.accent.withValues(
                          alpha: 0.08 + 0.06 * t,
                        ),
                      ),
                    );
                  },
                ),
                Image.asset(
                  'assets/product/guide_connect_case.webp',
                  height: 180,
                  fit: BoxFit.contain,
                  errorBuilder: (_, _, _) => Image.asset(
                    'assets/product/d3200_chargebox_white.webp',
                    height: 180,
                    fit: BoxFit.contain,
                    errorBuilder: (_, _, _) => const Icon(
                      Icons.headphones_battery_rounded,
                      size: 96,
                      color: AppColors.textMuted,
                    ),
                  ),
                ),
                // Hint ring near case button area (bottom-left of product).
                Positioned(
                  left: 48,
                  bottom: 36,
                  child: AnimatedBuilder(
                    animation: _pulse,
                    builder: (context, child) {
                      final t = Curves.easeInOut.transform(_pulse.value);
                      return Container(
                        width: 18 + 6 * t,
                        height: 18 + 6 * t,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: AppColors.accent.withValues(
                            alpha: 0.35 + 0.25 * t,
                          ),
                          border: Border.all(
                            color: AppColors.accent.withValues(alpha: 0.6),
                            width: 2,
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.xl),
          const Text(
            '将麦克风放入充电盒',
            textAlign: TextAlign.center,
            style: AppType.sectionTitle,
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            '短按充电盒下方按钮完成连接',
            textAlign: TextAlign.center,
            style: AppType.body.copyWith(color: AppColors.textSecondary),
          ),
          const SizedBox(height: AppSpacing.lg),
          if (widget.scanning || widget.connecting)
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: widget.connecting
                        ? AppColors.mint
                        : AppColors.accent,
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Text(
                  widget.connecting ? '正在连接设备…' : '正在等待设备广播…',
                  style: AppType.secondary.copyWith(
                    color: widget.connecting
                        ? AppColors.mint
                        : AppColors.textMuted,
                  ),
                ),
              ],
            )
          else
            TextButton.icon(
              onPressed: widget.onRescan,
              icon: const Icon(
                Icons.radar_rounded,
                size: 22,
                color: AppColors.accent,
              ),
              label: const Text('重新扫描'),
            ),
          if (adsSeen > 0) ...[
            const SizedBox(height: AppSpacing.sm),
            Text('已见 $adsSeen 条 BLE 广播', style: AppType.meta),
          ],
          if (widget.error != null) ...[
            const SizedBox(height: 12),
            // This panel already scrolls, so the full BLE failure reason stays
            // readable without a line cap; the banner also carries the dismiss
            // action the bare text never had.
            InlineBanner(
              key: const ValueKey('scan-guide-error'),
              message: widget.error!,
              maxLines: null,
              onDismiss: widget.onDismissError,
            ),
          ],
        ],
      ),
    );
  }
}

class _FoundDevicesPanel extends StatelessWidget {
  const _FoundDevicesPanel({
    required this.devices,
    required this.connecting,
    required this.busy,
    required this.scanning,
    required this.onTapDevice,
    required this.onRescan,
    this.connectingId,
    this.error,
    this.onDismissError,
  });

  final List<ScannedDevice> devices;
  final bool connecting;
  final bool busy;
  final bool scanning;
  final String? connectingId;
  final ValueChanged<ScannedDevice> onTapDevice;
  final VoidCallback onRescan;
  final String? error;
  final VoidCallback? onDismissError;

  /// Full text for the capped error banner: a long BLE failure must stay
  /// readable even though the banner itself may only use three lines.
  Future<void> _showErrorDetails(BuildContext context) {
    final message = error;
    if (message == null) return Future<void>.value();
    return showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('错误详情'),
        content: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(dialogContext).height * 0.4,
          ),
          child: SingleChildScrollView(
            key: const ValueKey('scan-error-details-scroll'),
            child: SelectableText(
              message,
              key: const ValueKey('scan-error-details'),
              style: const TextStyle(fontSize: 13, height: 1.5),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.xl,
            AppSpacing.xs,
            AppSpacing.xl,
            AppSpacing.sm,
          ),
          child: Column(
            children: [
              Image.asset(
                'assets/product/white_03_device_connect.webp',
                height: 100,
                fit: BoxFit.contain,
                errorBuilder: (_, _, _) => Image.asset(
                  'assets/product/d3200_device_white.webp',
                  height: 72,
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                connecting ? '正在连接…' : '发现设备，点选连接',
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 14,
                  color: connecting ? AppColors.accent : AppColors.textPrimary,
                ),
              ),
              if (scanning)
                const Padding(
                  padding: EdgeInsets.only(top: AppSpacing.xs),
                  child: Text(
                    '继续扫描中…',
                    style: TextStyle(fontSize: 12, color: AppColors.textMuted),
                  ),
                ),
            ],
          ),
        ),
        if (error != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xl),
            child: InlineBanner(
              key: const ValueKey('scan-found-devices-error'),
              message: error!,
              // This panel sits above a non-scrolling list; keep the row from
              // pushing the devices away, and keep the full reason reachable
              // through the 「详情」 dialog.
              maxLines: 3,
              onDismiss: onDismissError,
              onDetails: () => _showErrorDetails(context),
            ),
          ),
        Flexible(
          fit: FlexFit.loose,
          child: ListView.separated(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.xl,
              AppSpacing.sm,
              AppSpacing.xl,
              AppSpacing.sm,
            ),
            itemCount: devices.length,
            separatorBuilder: (_, _) => const SizedBox(height: AppSpacing.sm),
            itemBuilder: (context, i) {
              final d = devices[i];
              final isConnecting = connecting && connectingId == d.id;
              return _SheetDeviceTile(
                device: d,
                connecting: isConnecting,
                busy: busy,
                onTap: () => onTapDevice(d),
              );
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.xl,
            0,
            AppSpacing.xl,
            AppSpacing.lg,
          ),
          child: TextButton(
            onPressed: busy ? null : onRescan,
            child: const Text('重新扫描'),
          ),
        ),
      ],
    );
  }
}

class _SheetDeviceTile extends StatelessWidget {
  const _SheetDeviceTile({
    required this.device,
    required this.onTap,
    required this.busy,
    this.connecting = false,
  });

  final ScannedDevice device;
  final VoidCallback onTap;
  final bool busy;
  final bool connecting;

  @override
  Widget build(BuildContext context) {
    // Product image / accent border mark the actual scan target. A generic
    // soundcore-branded advertisement (productCode SOUNDCORE or "work" in the
    // name) must not look like the D3200; its product code still shows in the
    // subtitle.
    final match = device.isD3200;
    final status = connecting
        ? const StatusPill(label: '连接中', color: AppColors.accent)
        // RSSI is the only signal-strength cue; the D3200 product code is
        // already in the subtitle, so every row can be compared by signal.
        : StatusPill(label: '${device.rssi} dBm', color: AppColors.textMuted);
    // At 2x text the RSSI pill alone is ~200 pt wide. Keeping it beside the
    // name would squeeze the name to zero (320 pt sheet); stack it under the
    // subtitle instead so both stay readable.
    final stackStatus = MediaQuery.textScalerOf(context).scale(1) > 1.3;
    return SurfaceCard(
      onTap: busy ? null : onTap,
      borderColor: connecting
          ? AppColors.accent.withValues(alpha: 0.7)
          : match
          ? AppColors.accent.withValues(alpha: 0.3)
          : null,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: match
                  ? AppColors.accent.withValues(alpha: 0.12)
                  : AppColors.bg,
              borderRadius: BorderRadius.circular(12),
            ),
            clipBehavior: Clip.antiAlias,
            child: connecting
                ? const Padding(
                    padding: EdgeInsets.all(11),
                    child: CircularProgressIndicator(
                      strokeWidth: 2.2,
                      color: AppColors.accent,
                    ),
                  )
                : match
                ? Image.asset(
                    'assets/product/d3200_device_white.webp',
                    fit: BoxFit.contain,
                    errorBuilder: (_, _, _) => const Icon(
                      Icons.mic_external_on_rounded,
                      color: AppColors.accent,
                    ),
                  )
                : const Icon(
                    Icons.bluetooth_rounded,
                    color: AppColors.textMuted,
                  ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  device.displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 15,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  connecting ? '正在连接…' : device.subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    color: connecting ? AppColors.accent : AppColors.textMuted,
                  ),
                ),
                if (stackStatus) ...[
                  const SizedBox(height: AppSpacing.xs),
                  Align(
                    alignment: Alignment.centerLeft,
                    // 320 pt at 2x leaves 196 pt for the column: the pill is
                    // ~203 pt, so scale it down a hair instead of overflowing.
                    child: FittedBox(fit: BoxFit.scaleDown, child: status),
                  ),
                ],
              ],
            ),
          ),
          if (!stackStatus) status,
        ],
      ),
    );
  }
}
