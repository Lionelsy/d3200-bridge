import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_l10n.dart';
import '../../protocol/models.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_tokens.dart';
import 'connect_onboarding.dart';
import 'widgets.dart';

/// Only this Mac's saved binding counts as a local bound device. A device's
/// own `isBoundAdvertised` flag says it is bound to *some* host, not this one.
bool _isLocalBoundDevice(RecorderController c, ScannedDevice d) {
  if (!c.bound) return false;
  final saved = c.lastKnownDevice;
  if (saved == null) return false;
  if (d.id == saved.id) return true;
  return saved.macAddress != null &&
      saved.macAddress!.isNotEmpty &&
      d.macAddress == saved.macAddress;
}

/// Last four MAC digits, falling back to the last four device-id characters.
String _deviceTail(ScannedDevice d) {
  final mac = d.macAddress;
  if (mac != null && mac.isNotEmpty) {
    final cleaned = mac.replaceAll(RegExp(r'[^0-9A-Fa-f]'), '').toUpperCase();
    if (cleaned.isNotEmpty) {
      return cleaned.length <= 4
          ? cleaned
          : cleaned.substring(cleaned.length - 4);
    }
  }
  final id = d.id;
  if (id.isEmpty) return '';
  return id.length <= 4 ? id : id.substring(id.length - 4);
}

/// Saved device first, then strongest signal first.
List<ScannedDevice> _sortDevicesForSheet(RecorderController c) {
  final list = List<ScannedDevice>.from(c.devices);
  list.sort((a, b) {
    final aBound = _isLocalBoundDevice(c, a);
    final bBound = _isLocalBoundDevice(c, b);
    if (aBound != bBound) return aBound ? -1 : 1;
    final byRssi = b.rssi.compareTo(a.rssi);
    if (byRssi != 0) return byRssi;
    return a.id.compareTo(b.id);
  });
  return list;
}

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
    backgroundColor: context.appColors.bgElevated,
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
      if (!mounted) return;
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

  bool _isBoundMatch(RecorderController c, ScannedDevice d) =>
      _isLocalBoundDevice(c, d);

  Future<bool> _confirmBoundElsewhere(ScannedDevice d) async {
    final l = context.l10n;
    final tail = _deviceTail(d);
    final tailLabel = tail.isEmpty
        ? ''
        : d.macAddress != null && d.macAddress!.isNotEmpty
        ? l.scanDeviceMacTail(tail)
        : l.scanDeviceIdTail(tail);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const ValueKey('scan-bound-elsewhere-dialog'),
        title: Text(l.scanBoundElsewhereTitle),
        content: Text(l.scanBoundElsewhereBody(d.displayName, tailLabel)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l.commonCancel),
          ),
          TextButton(
            key: const ValueKey('scan-bound-elsewhere-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l.scanBoundElsewhereConfirm),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  Future<void> _onTapDevice(ScannedDevice d) async {
    if (!mounted) return;
    final c = context.read<RecorderController>();
    if (!_isBoundMatch(c, d) && d.isBoundAdvertised) {
      final confirmed = await _confirmBoundElsewhere(d);
      if (!mounted || !confirmed) return;
    }
    await _connectDevice(d);
  }

  Future<void> _connectDevice(ScannedDevice d, {bool auto = false}) async {
    if (!mounted) return;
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
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          final latest = context.read<RecorderController>();
          // The frame may have raced a manual pick, an active link, an
          // in-flight attempt or the onboarding screen; never start a second
          // connect from the deferred callback.
          if (latest.connected ||
              latest.phase == AppPhase.connecting ||
              _showOnboarding ||
              _connectingId != null) {
            return;
          }
          unawaited(_connectDevice(d, auto: true));
        });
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
            devices: _sortDevicesForSheet(c),
            isLocalBound: (d) => _isLocalBoundDevice(c, d),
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
            onTapDevice: _onTapDevice,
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
            decoration: BoxDecoration(
              color: context.appColors.border,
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
  Widget _header(BuildContext context) {
    final l = context.l10n;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.xl,
        AppSpacing.sm,
        AppSpacing.xl,
        0,
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(l.libraryScanDevices, style: AppType.sectionTitle.copyWith(color: context.appColors.textPrimary)),
          ),
          IconButton(
            tooltip: l.commonClose,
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

  @override
  void initState() {
    super.initState();
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Reduce Motion: the glow and the hint ring stay at their base size and
    // the repeating controller stops scheduling frames.
    if (MediaQuery.disableAnimationsOf(context)) {
      _pulse.stop();
    } else if (!_pulse.isAnimating) {
      _pulse.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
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
                        color: context.appColors.accent.withValues(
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
                    errorBuilder: (_, _, _) => Icon(
                      Icons.headphones_battery_rounded,
                      size: 96,
                      color: context.appColors.textMuted,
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
                          color: context.appColors.accent.withValues(
                            alpha: 0.35 + 0.25 * t,
                          ),
                          border: Border.all(
                            color: context.appColors.accent.withValues(alpha: 0.6),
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
          Text(
            l.scanGuideTitle,
            textAlign: TextAlign.center,
            style: AppType.sectionTitle.copyWith(color: context.appColors.textPrimary),
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            l.scanGuideBody,
            textAlign: TextAlign.center,
            style: AppType.body.copyWith(color: context.appColors.textSecondary),
          ),
          const SizedBox(height: AppSpacing.lg),
          if (widget.scanning || widget.connecting)
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                SizedBox(
                  width: 16,
                  height: 16,
                  child: TickerMode(
                    enabled: !MediaQuery.disableAnimationsOf(context),
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: widget.connecting
                          ? context.appColors.mint
                          : context.appColors.accent,
                    ),
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Flexible(
                  child: Text(
                    widget.connecting
                        ? l.deviceConnectingDevice
                        : l.scanWaitingBroadcast,
                    textAlign: TextAlign.center,
                    style: AppType.secondary.copyWith(
                      color: widget.connecting
                          ? context.appColors.mint
                          : context.appColors.textMuted,
                    ),
                  ),
                ),
              ],
            )
          else
            TextButton.icon(
              onPressed: widget.onRescan,
              icon: Icon(
                Icons.radar_rounded,
                size: 22,
                color: context.appColors.accent,
              ),
              label: Text(l.wavCleanupRescan),
            ),
          _AdsSeenLine(scanning: widget.scanning),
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

/// Diagnostic counter line for the connect guide.
///
/// [RecorderController.adsSeen] counts each peripheral (by remote id) once per
/// scan round, while the controller only notifies when the parsed device list
/// changes. With no matching D3200 the list is always empty, so this counter
/// would stay frozen at the sheet-open value. Sample it locally at 1 Hz in
/// this leaf and rebuild only when the displayed value actually changes,
/// instead of rebuilding the whole guide panel every second.
class _AdsSeenLine extends StatefulWidget {
  const _AdsSeenLine({required this.scanning});

  final bool scanning;

  @override
  State<_AdsSeenLine> createState() => _AdsSeenLineState();
}

class _AdsSeenLineState extends State<_AdsSeenLine> {
  Timer? _tick;
  int _shown = 0;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || !widget.scanning) return;
      final next = context.read<RecorderController>().adsSeen;
      if (next == _shown) return;
      setState(() => _shown = next);
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    _tick = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final adsSeen = context.read<RecorderController>().adsSeen;
    _shown = adsSeen;
    if (adsSeen <= 0) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.sm),
      child: Text(
        context.l10n.scanAdsSeen(adsSeen),
        style: AppType.meta.copyWith(color: context.appColors.textMuted),
      ),
    );
  }
}

class _FoundDevicesPanel extends StatelessWidget {
  const _FoundDevicesPanel({
    required this.devices,
    required this.isLocalBound,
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
  final bool Function(ScannedDevice device) isLocalBound;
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
    final l = context.l10n;
    return showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(l.libraryErrorDetailsTitle),
        content: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight:
                MediaQuery.sizeOf(dialogContext).height *
                AppLayout.dialogContentMaxHeightFactor,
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
            child: Text(l.commonClose),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    // The whole panel scrolls as one list: at the smallest supported window
    // with 2x text, the header, a three-line error banner and the rescan row
    // can otherwise consume the entire 82% sheet height and leave the device
    // rows clipped with no scrollable space. Keeping every section in the one
    // list preserves the content-driven height for short lists while letting
    // the user scroll to a device row and the rescan action at the cap.
    return ListView(
      shrinkWrap: true,
      padding: EdgeInsets.zero,
      children: [
        Column(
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
                    connecting ? l.menuStateConnecting : l.scanFoundDevices,
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: 14,
                      color: connecting
                          ? context.appColors.accent
                          : context.appColors.textPrimary,
                    ),
                  ),
                  if (scanning)
                    Padding(
                      padding: const EdgeInsets.only(top: AppSpacing.xs),
                      child: Text(
                        l.scanScanningMore,
                        style: TextStyle(
                          fontSize: 12,
                          color: context.appColors.textMuted,
                        ),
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
                  // Keep the banner from pushing the devices away; the full
                  // reason stays reachable through the 「详情」 dialog.
                  maxLines: 3,
                  onDismiss: onDismissError,
                  onDetails: () => _showErrorDetails(context),
                ),
              ),
            const SizedBox(height: AppSpacing.sm),
            for (var i = 0; i < devices.length; i++) ...[
              if (i > 0) const SizedBox(height: AppSpacing.sm),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xl),
                child: _SheetDeviceTile(
                  device: devices[i],
                  localBound: isLocalBound(devices[i]),
                  connecting: connecting && connectingId == devices[i].id,
                  busy: busy,
                  onTap: () => onTapDevice(devices[i]),
                ),
              ),
            ],
            const SizedBox(height: AppSpacing.sm),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.xl,
                0,
                AppSpacing.xl,
                AppSpacing.lg,
              ),
              child: TextButton(
                onPressed: busy ? null : onRescan,
                child: Text(l.wavCleanupRescan),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _SheetDeviceTile extends StatelessWidget {
  const _SheetDeviceTile({
    required this.device,
    required this.localBound,
    required this.onTap,
    required this.busy,
    this.connecting = false,
  });

  final ScannedDevice device;
  final bool localBound;
  final VoidCallback onTap;
  final bool busy;
  final bool connecting;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    // Product image / accent border mark the actual scan target. A generic
    // soundcore-branded advertisement (productCode SOUNDCORE or "work" in the
    // name) must not look like the D3200; its product code still shows in the
    // subtitle.
    final match = device.isD3200;
    final status = connecting
        ? StatusPill(label: l.scanConnectingPill, color: context.appColors.accent)
        // RSSI is the only signal-strength cue; the D3200 product code is
        // already in the subtitle, so every row can be compared by signal.
        : StatusPill(label: '${device.rssi} dBm', color: context.appColors.textMuted);
    // At 2x text the RSSI pill alone is ~200 pt wide. Keeping it beside the
    // name would squeeze the name to zero (320 pt sheet); stack it under the
    // subtitle instead so both stay readable.
    final boundElsewhere = device.isBoundAdvertised && !localBound;
    final statusText = localBound
        ? l.scanStatusBound
        : boundElsewhere
        ? l.scanStatusBoundElsewhere
        : l.scanStatusUnpaired;
    final statusColor = localBound
        ? context.appColors.accent
        : boundElsewhere
        ? context.appColors.warning
        : context.appColors.textMuted;
    final stackStatus = MediaQuery.textScalerOf(context).scale(1) > 1.3;
    final subtitleText = connecting ? l.menuStateConnecting : device.identitySubtitle;
    final tail = _deviceTail(device);
    final tailText = tail.isEmpty
        ? null
        : device.macAddress != null && device.macAddress!.isNotEmpty
        ? l.scanDeviceMacTail(tail)
        : l.scanDeviceIdTail(tail);
    return SurfaceCard(
      onTap: busy ? null : onTap,
      borderColor: connecting
          ? context.appColors.accent.withValues(alpha: 0.7)
          : match
          ? context.appColors.accent.withValues(alpha: 0.3)
          : null,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: match
                  ? context.appColors.accent.withValues(alpha: 0.12)
                  : context.appColors.bg,
              borderRadius: BorderRadius.circular(12),
            ),
            clipBehavior: Clip.antiAlias,
            child: connecting
                ? Padding(
                    padding: const EdgeInsets.all(11),
                    child: TickerMode(
                      enabled: !MediaQuery.disableAnimationsOf(context),
                      child: CircularProgressIndicator(
                        strokeWidth: 2.2,
                        color: context.appColors.accent,
                      ),
                    ),
                  )
                : match
                ? Image.asset(
                    'assets/product/d3200_device_white.webp',
                    fit: BoxFit.contain,
                    errorBuilder: (_, _, _) => Icon(
                      Icons.mic_external_on_rounded,
                      color: context.appColors.accent,
                    ),
                  )
                : Icon(
                    Icons.bluetooth_rounded,
                    color: context.appColors.textMuted,
                  ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Tooltip(
                  message: device.displayName,
                  excludeFromSemantics: true,
                  child: Text(
                    device.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: 15,
                    ),
                  ),
                ),
                const SizedBox(height: 3),
                Tooltip(
                  message: subtitleText,
                  excludeFromSemantics: true,
                  child: Text(
                    subtitleText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      color: connecting
                          ? context.appColors.accent
                          : context.appColors.textMuted,
                    ),
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                Wrap(
                  spacing: AppSpacing.sm,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (tailText != null)
                      Text(
                        tailText,
                        key: ValueKey('scan-device-tail-${device.id}'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w500,
                          color: context.appColors.textSecondary,
                        ),
                      ),
                    Text(
                      statusText,
                      key: ValueKey('scan-device-binding-${device.id}'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: statusColor,
                      ),
                    ),
                  ],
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
