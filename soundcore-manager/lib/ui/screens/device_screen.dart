import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_l10n.dart';
import '../../protocol/firmware_compat.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_tokens.dart';
import '../widgets/app_page_scaffold.dart';
import '../widgets/scan_sheet.dart';
import '../widgets/section_group.dart';
import '../widgets/widgets.dart';

/// Device tab (visual spec §6.2).
///
/// A flat page: fixed 「设备」 title, one 64 pt identity block (product image +
/// name + status pill) and five [SectionGroup]s — battery / recording /
/// pairing / info / danger. The device name appears exactly once, and the page
/// never wraps content in a [SurfaceCard].
class DeviceScreen extends StatelessWidget {
  const DeviceScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final l = context.l10n;
    if (!c.connected) {
      return _OfflineDeviceView(controller: c);
    }

    // Identity and battery are owner-scoped: only the device this link belongs
    // to may contribute a name/product/info. `info` alone can be a late packet
    // from a previous device, so the owner id is the whole correlation.
    final device = c.activeDevice ?? c.lastKnownDevice;
    final info = c.infoForDevice(device?.id);
    final productCode = device?.productCode;
    final productLabel = productCode != null && productCode.isNotEmpty
        ? productCode
        : (device?.isD3200 == true ? 'D3200' : '—');
    final title = device?.displayName ?? l.menuStateConnected;
    final error = c.errorMessage;
    // Passive firmware compatibility notice (never dismissible): it explains a
    // suspected 0B/8B binding-key gate or a firmware newer than the verified
    // baseline without claiming the link is broken. An error that already
    // carries the same advice owns the sentence instead.
    final firmwareNotice =
        FirmwareCompat.errorCarriesFailureAdvice(
          error,
          c.currentFirmwareVersion,
          l10n: l,
        )
        ? null
        : c.firmwareCompatibilityNotice;
    final actionMessage = c.currentDeviceActionMessage;
    final actionFailed = c.currentDeviceActionFailed;
    // The device may still hold an App-started take. Start probes first and
    // stop closes it out, so only surface this while no take is visibly open.
    final takeUnknown =
        c.deviceTakeMayBeOpen && !c.recording && !c.recordingPaused;
    // Bind/unbind share the controller guard's inputs. Keeping this derived
    // from the same facts means the buttons cannot look live while
    // `bindDevice()`/`unbindDevice()` would reject them.
    final pairingBlocked = _pairingBlockedReason(c, l);
    final canDisconnect = _canDisconnect(c);
    // The reset button is disabled by several independent guards; keep the
    // reason it actually failed on instead of one generic sentence.
    final resetBlockedReason = c.canResetDevice
        ? null
        : _resetBlockedReason(c, l);
    return AppPageScaffold(
      title: l.navDevice,
      actions: [
        IconButton(
          tooltip: c.phase == AppPhase.busy
              ? l.deviceCommandBusy
              : l.libraryRefresh,
          onPressed: c.phase == AppPhase.busy ? null : c.refreshInfo,
          icon: const Icon(Icons.refresh_rounded),
        ),
        IconButton(
          // The controller refuses this while a take is open; disable the
          // button too so the guard is visible instead of a silent no-op.
          tooltip: c.recording || c.recordingPaused
              ? l.deviceDisconnectBlockedRecording
              : c.deviceTakeMayBeOpen
              ? l.deviceTakeOpenHint
              : l.menuDisconnectDevice,
          onPressed: canDisconnect ? c.disconnectDevice : null,
          // An explicit colour overrides the theme's disabled foreground, so
          // a disabled link must fade here too instead of staying full red.
          icon: Icon(
            Icons.link_off_rounded,
            color: canDisconnect ? context.appColors.danger : context.appColors.textMuted,
          ),
        ),
      ],
      maxContentWidth: AppLayout.contentMaxWidth,
      contentPadding: AppSpacing.xl,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Reset/sync feedback is scoped by device + link epoch in the
          // controller; keep it outside the ListView so a result that
          // arrives while the page is scrolled to the bottom stays visible.
          if (actionMessage != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.xl,
                AppSpacing.sm,
                AppSpacing.xl,
                0,
              ),
              child: InlineBanner(
                message: actionMessage,
                color: actionFailed ? context.appColors.coral : context.appColors.mint,
                icon: actionFailed
                    ? Icons.error_outline_rounded
                    : Icons.check_circle_outline_rounded,
                onDismiss: c.clearDeviceActionMessage,
              ),
            ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.xl,
                AppSpacing.sm,
                AppSpacing.xl,
                AppSpacing.xl,
              ),
              children: [
                _DeviceIdentity(title: title),
                const SizedBox(height: AppSpacing.lg),
                // Menu-bar/controller guards surface here: without this banner a
                // rejected 绑定/解绑/断开 only changed `errorMessage`, which this
                // page never rendered.
                if (error != null) ...[
                  InlineBanner(
                    message: error,
                    // This banner lives in the scrolling page, so show the
                    // whole failure reason instead of ending in an ellipsis.
                    maxLines: null,
                    onDismiss: () => c.clearError(error),
                  ),
                  const SizedBox(height: AppSpacing.md),
                ],
                if (c.startCancelNotice) ...[
                  InlineBanner(
                    key: const ValueKey('device-start-cancel-notice'),
                    message: l.homeAutoStartCancelled,
                    color: context.appColors.mint,
                    icon: Icons.check_circle_outline_rounded,
                    onDismiss: c.clearStartCancelNotice,
                  ),
                  const SizedBox(height: AppSpacing.md),
                ],
                if (takeUnknown) ...[
                  InlineBanner(
                    message: l.deviceTakeUnknownHint,
                    color: context.appColors.amber,
                    icon: Icons.help_outline_rounded,
                  ),
                  const SizedBox(height: AppSpacing.md),
                ],
                if (firmwareNotice != null) ...[
                  InlineBanner(
                    key: const ValueKey('device-firmware-notice'),
                    message: firmwareNotice,
                    // This page scrolls, so keep the whole explanation readable.
                    maxLines: null,
                    color: context.appColors.amber,
                    icon: Icons.info_outline_rounded,
                    liveRegion: false,
                  ),
                  const SizedBox(height: AppSpacing.md),
                ],
                SectionLabel(l.commonBattery),
                SectionGroup(
                  key: const ValueKey('device-battery-section'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.lg,
                    vertical: AppSpacing.md,
                  ),
                  child: Column(
                    children: [
                      _BatteryReadout(
                        micPercent: info?.battery,
                        micCharging: info?.charging ?? false,
                        boxPercent: info?.boxBattery,
                        boxCharging: info?.boxCharging ?? false,
                      ),
                      // `info == null` means no snapshot has arrived for this
                      // device yet; the rings stay 「—」 instead of inventing 0 %.
                      if (info == null)
                        Padding(
                          padding: const EdgeInsets.only(top: AppSpacing.sm),
                          child: Text(
                            l.deviceBatteryReading,
                            style: TextStyle(
                              color: context.appColors.textMuted,
                              fontSize: 12,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.lg),
                SectionLabel(l.commonRecordingTitle),
                SectionGroup(
                  key: const ValueKey('device-recording-section'),
                  child: _RecordingControls(controller: c),
                ),
                const SizedBox(height: AppSpacing.lg),
                SectionLabel(l.deviceSectionPairing),
                SectionGroup(
                  key: const ValueKey('device-pairing-section'),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: AccentButton(
                              label: c.bound ? l.deviceBound : l.deviceBind,
                              icon: Icons.link_rounded,
                              height: AppLayout.controlMd,
                              // Mirror the controller guard: no bind while a take
                              // is open (including a dropped take the device may
                              // still hold), so the button cannot look clickable
                              // and then do nothing.
                              tooltip: c.bound
                                  ? l.deviceBoundTooltip
                                  : pairingBlocked,
                              onPressed: c.bound || pairingBlocked != null
                                  ? null
                                  : () => _runPairingAction(
                                      context,
                                      c,
                                      c.bindDevice,
                                    ),
                            ),
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            child: AccentButton(
                              label: l.menuUnbind,
                              icon: Icons.link_off_rounded,
                              filled: false,
                              color: context.appColors.textSecondary,
                              height: AppLayout.controlMd,
                              tooltip: !c.bound
                                  ? l.deviceUnboundTooltip
                                  : pairingBlocked,
                              onPressed: !c.bound || pairingBlocked != null
                                  ? null
                                  : () async {
                                      final ok = await showDialog<bool>(
                                        context: context,
                                        builder: (ctx) => AlertDialog(
                                          backgroundColor: context.appColors.bgCard,
                                          scrollable: true,
                                          title: Text(l.menuUnbindTitle),
                                          // The four sentences the menu bar
                                          // shows for the same action
                                          // (AppDelegate.makeUnbindAlert,
                                          // technical spec §6.2).
                                          content: Text(
                                            '${l.menuUnbindBody1}\n'
                                            '${l.menuUnbindBody2}\n'
                                            '${l.menuUnbindBody3}\n'
                                            '${l.menuUnbindBody4}',
                                            style: TextStyle(
                                              color: context.appColors.textSecondary,
                                              height: 1.4,
                                            ),
                                          ),
                                          actions: [
                                            TextButton(
                                              onPressed: () =>
                                                  Navigator.pop(ctx, false),
                                              child: Text(l.commonCancel),
                                            ),
                                            TextButton(
                                              onPressed: () =>
                                                  Navigator.pop(ctx, true),
                                              child: Text(
                                                l.menuUnbind,
                                                style: TextStyle(
                                                  color: context.appColors.danger,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      );
                                      if (!context.mounted || ok != true) {
                                        return;
                                      }
                                      // The take may have started or dropped while
                                      // the dialog was open. Surface the reason
                                      // where the action was taken instead of
                                      // relying on the top-of-list banner.
                                      final blocked = _pairingBlockedReason(
                                        c,
                                        context.l10n,
                                      );
                                      if (blocked != null) {
                                        ScaffoldMessenger.of(context)
                                            .showSnackBar(
                                              SnackBar(content: Text(blocked)),
                                            );
                                        return;
                                      }
                                      await _runPairingAction(
                                        context,
                                        c,
                                        c.unbindDevice,
                                      );
                                    },
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.lg),
                SectionLabel(l.deviceSectionInfo),
                SectionGroup(
                  key: const ValueKey('device-info-section'),
                  child: Column(
                    children: [
                      InfoRow(label: l.deviceInfoProduct, value: productLabel),
                      const Divider(),
                      InfoRow(
                        label: l.deviceInfoSerial,
                        value: info?.serialNumber.isNotEmpty == true
                            ? info!.serialNumber
                            : '—',
                      ),
                      const Divider(),
                      InfoRow(
                        label: l.deviceInfoFirmware,
                        value: info?.firmwareVersion.isNotEmpty == true
                            ? info!.firmwareVersion
                            : '—',
                      ),
                      const Divider(),
                      InfoRow(
                        label: l.deviceInfoStorage,
                        value: info?.storageLabel ?? '—',
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.lg),
                SectionLabel(l.deviceSectionDanger),
                // Give the red frame breathing room under the label and
                // match the inset the flat groups use above.
                const SizedBox(height: AppSpacing.md),
                // Local red-outlined box instead of the flat SectionGroup: the
                // consequence has to be readable before the dialog opens, and a
                // 25 % hairline made this group look like every other one.
                Container(
                  key: const ValueKey('device-danger-section'),
                  padding: const EdgeInsets.all(AppSpacing.md),
                  decoration: BoxDecoration(
                    borderRadius: AppRadius.panelBorder,
                    border: Border.all(color: context.appColors.danger),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(l.deviceFactoryResetWarning, style: AppType.body.copyWith(color: context.appColors.textPrimary)),
                      const SizedBox(height: AppSpacing.md),
                      AccentButton(
                        label: l.deviceFactoryReset,
                        icon: Icons.restart_alt_rounded,
                        color: context.appColors.danger,
                        filled: false,
                        height: AppLayout.controlMd,
                        tooltip: resetBlockedReason,
                        onPressed: c.canResetDevice
                            ? () async {
                                final ok = await showDialog<bool>(
                                  context: context,
                                  builder: (ctx) => AlertDialog(
                                    backgroundColor: context.appColors.bgCard,
                                    scrollable: true,
                                    title: Text(
                                      l.deviceFactoryResetConfirmTitle,
                                    ),
                                    content: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          l.deviceFactoryResetConfirmBody1,
                                          style: TextStyle(
                                            color: context.appColors.textSecondary,
                                            height: 1.4,
                                          ),
                                        ),
                                        const SizedBox(height: AppSpacing.sm),
                                        Text(
                                          l.deviceFactoryResetConfirmBody2,
                                          style: TextStyle(
                                            color: context.appColors.textSecondary,
                                            height: 1.4,
                                          ),
                                        ),
                                      ],
                                    ),
                                    actions: [
                                      TextButton(
                                        onPressed: () =>
                                            Navigator.pop(ctx, false),
                                        child: Text(l.commonCancel),
                                      ),
                                      TextButton(
                                        onPressed: () =>
                                            Navigator.pop(ctx, true),
                                        child: Text(
                                          l.deviceFactoryResetConfirmAction,
                                          style: TextStyle(
                                            color: context.appColors.danger,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                );
                                // The take may have started/finalized while the
                                // dialog was open; re-check the capability
                                // before sending. A page unmounted while the
                                // dialog stayed on the navigator must not act.
                                if (!context.mounted || ok != true) return;
                                if (c.canResetDevice) {
                                  await c.resetDevice();
                                }
                              }
                            : null,
                      ),
                    ],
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

/// Recording actions (visual spec §6.2): the primary start/pause pair on the
/// first row at the large control height (44), and the secondary end/sync pair
/// on the second at the medium height (32), each cell the same width. The
/// hierarchy comes from size and fill/colour, not from a wider secondary row.
///
/// At 1.5× the half-width cell can no longer hold 「同步设备时钟」 without an
/// ellipsis, so the whole group stacks full width instead.
class _RecordingControls extends StatelessWidget {
  const _RecordingControls({required this.controller});

  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final l = context.l10n;
    final start = AccentButton(
      label: c.recording
          ? l.deviceRecordingActive
          : (c.recordingPaused ? l.commonPaused : l.menuStartRecording),
      icon: Icons.mic_rounded,
      color: context.appColors.record,
      // `canStartRecording` allows the unknown-take state: the controller
      // probes the device first and only starts on a fresh "idle" answer.
      onPressed: c.canStartRecording ? c.startRecord : null,
    );
    // Pause and resume are one control: a paused take can only be resumed
    // (`canPauseRecording` is false then) and a live take can only be paused.
    // While paused this cell becomes the primary action, so it takes the
    // record fill; pausing stays an outline.
    final resuming = c.recordingPaused;
    final pause = AccentButton(
      label: resuming ? l.commonResume : l.detailPause,
      icon: resuming ? Icons.play_arrow_rounded : Icons.pause_rounded,
      filled: resuming,
      color: resuming ? context.appColors.record : context.appColors.amber,
      onPressed: resuming
          ? (c.canResumeRecording ? c.resumeRecord : null)
          : (c.canPauseRecording ? c.pauseRecord : null),
    );
    final stop = AccentButton(
      key: const ValueKey('stop-recording-device'),
      // A queued start has no take to end: the same command only cancels the
      // parked 0x18/82 01.
      label: c.startQueued ? l.menuCancelQueuedStart : l.menuStopRecording,
      icon: Icons.stop_rounded,
      filled: false,
      color: context.appColors.record,
      height: AppLayout.controlMd,
      // Enabled for an unknown take: stopping closes it out.
      onPressed: c.canStopRecording ? c.stopRecord : null,
    );
    final sync = AccentButton(
      label: l.deviceSyncClock,
      icon: Icons.schedule_rounded,
      filled: false,
      height: AppLayout.controlMd,
      onPressed: c.phase == AppPhase.busy ? null : c.syncTime,
    );

    if (MediaQuery.textScalerOf(context).scale(1) >= 1.5) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          start,
          const SizedBox(height: AppSpacing.sm),
          pause,
          const SizedBox(height: AppSpacing.sm),
          stop,
          const SizedBox(height: AppSpacing.sm),
          sync,
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: start),
            const SizedBox(width: AppSpacing.sm),
            Expanded(child: pause),
          ],
        ),
        const SizedBox(height: AppSpacing.sm),
        Row(
          children: [
            Expanded(child: stop),
            const SizedBox(width: AppSpacing.sm),
            Expanded(child: sync),
          ],
        ),
      ],
    );
  }
}

/// Top identity: 64 pt product image, the device name at 22 pt and a link pill.
class _DeviceIdentity extends StatelessWidget {
  const _DeviceIdentity({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        SizedBox(
          width: 64,
          height: 64,
          child: Image.asset(
            'assets/product/d3200_device_connected_white.webp',
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) => Image.asset(
              'assets/product/hero_connected_white.png',
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) => Icon(
                Icons.headphones_rounded,
                size: 32,
                color: context.appColors.textMuted,
              ),
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.lg),
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              // The pill stays a non-flex child right after the name (its
              // position is pinned by layout tests), but bounding it lets the
              // label ellipsize instead of overflowing a narrow header. Leave
              // room for the 8 pt gap so the row can never exceed its width.
              final pillMaxWidth = constraints.maxWidth > AppSpacing.sm
                  ? constraints.maxWidth - AppSpacing.sm
                  : 0.0;
              return Row(
                children: [
                  Flexible(
                    child: Tooltip(
                      message: title,
                      excludeFromSemantics: true,
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppType.pageTitle.copyWith(color: context.appColors.textPrimary),
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: pillMaxWidth),
                    child: StatusPill(
                      label: context.l10n.menuStateConnected,
                      color: context.appColors.success,
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }
}

/// Both battery packs.
///
/// At 1.3× the ring's inner text would be scaled back down by its FittedBox, so
/// the readout switches to the horizontal [BatteryGauge]. Gauges are wider than
/// half of a 320 pt page at 2×, so a [Wrap] moves the second pack to its own
/// line instead of overflowing; the ring row keeps its historical divider.
class _BatteryReadout extends StatelessWidget {
  const _BatteryReadout({
    this.micPercent,
    this.boxPercent,
    this.micCharging = false,
    this.boxCharging = false,
  });

  final int? micPercent;
  final int? boxPercent;
  final bool micCharging;
  final bool boxCharging;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final gauge = MediaQuery.textScalerOf(context).scale(1) >= 1.3;
    final mic = _BatteryColumn(
      label: l.deviceMicLabel,
      percent: micPercent,
      charging: micCharging,
      gauge: gauge,
    );
    final box = _BatteryColumn(
      label: l.deviceBoxLabel,
      percent: boxPercent,
      charging: boxCharging,
      gauge: gauge,
    );
    if (gauge) {
      return SizedBox(
        width: double.infinity,
        child: Wrap(
          alignment: WrapAlignment.spaceEvenly,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: AppSpacing.lg,
          runSpacing: AppSpacing.md,
          children: [mic, box],
        ),
      );
    }
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [
        mic,
        Container(width: 1, height: 80, color: context.appColors.border),
        box,
      ],
    );
  }
}

/// One battery readout plus its fixed label (麦克风 / 充电盒).
class _BatteryColumn extends StatelessWidget {
  const _BatteryColumn({
    required this.label,
    required this.percent,
    required this.charging,
    required this.gauge,
  });

  final String label;
  final int? percent;
  final bool charging;

  /// Horizontal gauge from 1.3× text scaling; the 64 pt ring otherwise.
  final bool gauge;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (gauge)
          BatteryGauge(percent: percent, charging: charging)
        else
          BatteryRing(percent: percent, charging: charging, size: 64),
        const SizedBox(height: AppSpacing.xs),
        Text(
          label,
          style: TextStyle(
            color: context.appColors.textSecondary,
            fontWeight: FontWeight.w600,
            fontSize: 12,
          ),
        ),
      ],
    );
  }
}

/// Same gate as the 「断开连接」 action.
///
/// The button passes an explicit icon colour, which would otherwise override
/// the theme's disabled foreground and keep the link looking live.
bool _canDisconnect(RecorderController c) =>
    !c.recording &&
    !c.recordingPaused &&
    !c.deviceTakeMayBeOpen &&
    c.phase != AppPhase.busy;

/// Why 「恢复出厂设置」 is currently refused, mirroring
/// [RecorderController.canResetDevice].
///
/// Each guard keeps its own wording: a busy control channel or an in-flight
/// start must not be reported as an unresolved take.
String _resetBlockedReason(RecorderController c, AppLocalizations l) {
  if (!c.connected) return l.libraryBlockedNotConnected;
  if (c.autoTransferActive) return l.deviceResetBlockedTransfer;
  if (c.deviceTakeMayBeOpen) return l.deviceTakeOpenHint;
  if (c.fileProcessingBusy) return l.deviceResetBlockedProcessing;
  if (c.blocksRecordingControl) {
    return c.phase == AppPhase.busy
        ? l.deviceCommandBusy
        : l.deviceResetBlockedStarting;
  }
  if (c.busyKind == BusyKind.saving) return l.deviceResetBlockedSaving;
  return l.deviceResetBlockedGeneric;
}

/// Why binding/unbinding is currently refused.
///
/// Mirrors the controller guard in `bindDevice()`/`unbindDevice()`: a live or
/// paused take, a dropped take the device may still hold, and a busy device
/// command all reject the write. The page uses the same list for disablement,
/// tooltips and the post-dialog SnackBar.
String? _pairingBlockedReason(RecorderController c, AppLocalizations l) {
  if (!c.connected) return l.libraryBlockedNotConnected;
  if (c.recording || c.recordingPaused) {
    return l.devicePairBlockedRecording;
  }
  if (c.deviceTakeMayBeOpen) {
    return l.devicePairBlockedTakeUnknown;
  }
  if (c.phase == AppPhase.busy) return l.deviceCommandBusy;
  return null;
}

/// Run a pairing action and surface a new controller error as a SnackBar.
///
/// The page banner sits at the top of the ListView; after a confirm dialog the
/// user may be scrolled past it. A SnackBar keeps the rejection visible where
/// the action happened without duplicating the controller's message logic.
Future<void> _runPairingAction(
  BuildContext context,
  RecorderController c,
  Future<void> Function() action,
) async {
  final previous = c.errorMessage;
  await action();
  if (!context.mounted) return;
  final message = c.errorMessage;
  if (message == null || message == previous) return;
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
}

/// Disconnected Device tab: still show last known / bound unit.
class _OfflineDeviceView extends StatelessWidget {
  const _OfflineDeviceView({required this.controller});

  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final l = context.l10n;
    final d = c.displayDevice;
    final connecting = c.phase == AppPhase.connecting;
    final scanning = c.phase == AppPhase.scanning;
    final error = c.errorMessage;
    final actionMessage = c.currentDeviceActionMessage;
    final actionFailed = c.currentDeviceActionFailed;
    // The offline view has no firmware InfoRow; this passive banner (driven by
    // the owner-scoped lastKnownInfo) is its only firmware surface. An error
    // that already carries the same advice keeps the sentence instead.
    final firmwareNotice =
        FirmwareCompat.errorCarriesFailureAdvice(
          error,
          c.currentFirmwareVersion,
          l10n: l,
        )
        ? null
        : c.firmwareCompatibilityNotice;
    final canScan = !connecting;
    final statusText = connecting
        ? l.deviceConnectingDevice
        : scanning
        ? l.homeScanningNearby
        : l.deviceOfflineHint;
    final scanLabel = connecting
        ? l.menuStateConnecting
        : scanning
        ? l.deviceScanning
        : c.bound
        ? l.deviceReconnectBound
        : l.deviceScanAndConnect;

    return AppPageScaffold(
      title: l.navDevice,
      maxContentWidth: AppLayout.contentMaxWidth,
      contentPadding: AppSpacing.xl,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.xl,
          AppSpacing.lg,
          AppSpacing.xl,
          AppSpacing.xl,
        ),
        children: [
          if (error != null) ...[
            InlineBanner(
              message: error,
              // The list scrolls, so keep the whole failure reason readable.
              maxLines: null,
              onDismiss: () => c.clearError(error),
            ),
            const SizedBox(height: AppSpacing.md),
          ],
          // A reset may have succeeded right before the expected reboot
          // drop; the scoped banner is owned by this device, not by the
          // connected view, so keep showing it offline.
          if (actionMessage != null) ...[
            InlineBanner(
              message: actionMessage,
              color: actionFailed ? context.appColors.coral : context.appColors.mint,
              icon: actionFailed
                  ? Icons.error_outline_rounded
                  : Icons.check_circle_outline_rounded,
              onDismiss: c.clearDeviceActionMessage,
            ),
            const SizedBox(height: AppSpacing.md),
          ],
          if (firmwareNotice != null) ...[
            InlineBanner(
              key: const ValueKey('device-firmware-notice'),
              message: firmwareNotice,
              // The list scrolls, so keep the whole explanation readable.
              maxLines: null,
              color: context.appColors.amber,
              icon: Icons.info_outline_rounded,
              liveRegion: false,
            ),
            const SizedBox(height: AppSpacing.md),
          ],
          if (d != null)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Center(child: _OfflineProductImage()),
                const SizedBox(height: AppSpacing.md),
                Tooltip(
                  message: d.displayName,
                  excludeFromSemantics: true,
                  child: Text(
                    d.displayName,
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: AppType.pageTitle.copyWith(color: context.appColors.textPrimary),
                  ),
                ),
                if (c.bound || d.isBoundAdvertised) ...[
                  const SizedBox(height: AppSpacing.md),
                  Center(
                    child: StatusPill(
                      // `boundAdvertised` is the device's own flag, not this
                      // Mac's binding, so it must not read as 「已绑定」 here.
                      label: c.bound ? l.deviceBound : l.deviceBoundOnDevice,
                      color: context.appColors.accent,
                    ),
                  ),
                ],
                if (d.macAddress != null && d.macAddress!.isNotEmpty) ...[
                  const SizedBox(height: AppSpacing.md),
                  Text(
                    d.macAddress!,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: context.appColors.textMuted,
                      fontSize: 12,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
                const SizedBox(height: AppSpacing.lg),
                Text(
                  statusText,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: context.appColors.textSecondary,
                    fontSize: 13,
                    height: 1.35,
                  ),
                ),
                const SizedBox(height: AppSpacing.lg),
                AccentButton(
                  key: c.bound
                      ? const ValueKey('device-offline-reconnect')
                      : null,
                  label: scanLabel,
                  icon: Icons.radar_rounded,
                  tooltip: c.bound ? l.deviceReconnectBound : null,
                  onPressed: canScan
                      ? () => showScanDevicesSheet(context)
                      : null,
                ),
              ],
            )
          else
            Column(
              children: [
                const SizedBox(height: AppSpacing.xxl),
                Icon(
                  Icons.devices_other_rounded,
                  size: 28,
                  color: context.appColors.iconMuted,
                ),
                const SizedBox(height: AppSpacing.md),
                Text(
                  l.deviceNoDeviceTitle,
                  textAlign: TextAlign.center,
                  style: AppType.sectionTitle.copyWith(color: context.appColors.textPrimary),
                ),
                const SizedBox(height: AppSpacing.sm),
                Text(
                  connecting || scanning ? statusText : l.deviceScanHint,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: context.appColors.textMuted,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: AppSpacing.lg),
                AccentButton(
                  key: c.bound
                      ? const ValueKey('device-offline-reconnect')
                      : null,
                  label: c.bound
                      ? l.deviceReconnectBound
                      : l.libraryScanDevices,
                  icon: Icons.radar_rounded,
                  tooltip: c.bound ? l.deviceReconnectBound : null,
                  onPressed: canScan
                      ? () => showScanDevicesSheet(context)
                      : null,
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _OfflineProductImage extends StatelessWidget {
  const _OfflineProductImage();

  @override
  Widget build(BuildContext context) {
    return Semantics(
      image: true,
      label: context.l10n.deviceOfflineSemantics,
      child: SizedBox(
        width: 220,
        height: 142,
        child: Stack(
          alignment: Alignment.center,
          children: [
            Opacity(
              opacity: 0.62,
              child: ColorFiltered(
                colorFilter: const ColorFilter.matrix([
                  0.2126,
                  0.7152,
                  0.0722,
                  0,
                  0,
                  0.2126,
                  0.7152,
                  0.0722,
                  0,
                  0,
                  0.2126,
                  0.7152,
                  0.0722,
                  0,
                  0,
                  0,
                  0,
                  0,
                  1,
                  0,
                ]),
                child: Image.asset(
                  'assets/product/d3200_device_connected_white.webp',
                  height: 132,
                  fit: BoxFit.contain,
                  excludeFromSemantics: true,
                  errorBuilder: (_, _, _) => Icon(
                    Icons.headphones_rounded,
                    size: 64,
                    color: context.appColors.textMuted,
                  ),
                ),
              ),
            ),
            Positioned(
              top: 7,
              right: 27,
              child: Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: context.appColors.coral.withValues(alpha: 0.08),
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: context.appColors.coral.withValues(alpha: 0.24),
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: context.appColors.coral.withValues(alpha: 0.12),
                      blurRadius: 14,
                      offset: const Offset(0, 5),
                    ),
                  ],
                ),
                child: Icon(
                  Icons.bluetooth_disabled_rounded,
                  size: 24,
                  color: context.appColors.coral,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
