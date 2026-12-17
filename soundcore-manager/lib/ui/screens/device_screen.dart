import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../protocol/firmware_compat.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';
import '../../theme/app_tokens.dart';
import '../widgets/app_page_scaffold.dart';
import '../widgets/scan_sheet.dart';
import '../widgets/section_group.dart';
import '../widgets/widgets.dart';

/// True when [error] already carries the same firmware advice the passive
/// banner would state.
///
/// A failure message gets the advice appended once; showing the banner on top
/// would repeat the same sentence. Only the matching firmware clause counts:
/// an unrelated failure keeps the banner.
bool _errorCarriesFirmwareAdvice(String? error, String firmwareVersion) {
  if (error == null) return false;
  final clause = FirmwareCompat.failureClause(firmwareVersion);
  if (clause == null) return false;
  final advice = clause.startsWith('；') ? clause.substring(1) : clause;
  return error.contains(advice);
}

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
    final title = device?.displayName ?? '已连接';
    final error = c.errorMessage;
    // Passive firmware compatibility notice (never dismissible): it explains a
    // suspected 0B/8B binding-key gate or a firmware newer than the verified
    // baseline without claiming the link is broken. An error that already
    // carries the same advice owns the sentence instead.
    final firmwareNotice =
        _errorCarriesFirmwareAdvice(error, c.currentFirmwareVersion)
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
    final pairingBlocked = _pairingBlockedReason(c);
    final canDisconnect = _canDisconnect(c);
    // The reset button is disabled by several independent guards; keep the
    // reason it actually failed on instead of one generic sentence.
    final resetBlockedReason = c.canResetDevice ? null : _resetBlockedReason(c);
    return AppPageScaffold(
      title: '设备',
      actions: [
        IconButton(
          tooltip: c.phase == AppPhase.busy ? '正在处理设备指令，请稍候' : '刷新',
          onPressed: c.phase == AppPhase.busy ? null : c.refreshInfo,
          icon: const Icon(Icons.refresh_rounded),
        ),
        IconButton(
          // The controller refuses this while a take is open; disable the
          // button too so the guard is visible instead of a silent no-op.
          tooltip: c.recording || c.recordingPaused
              ? '录音中不能断开连接'
              : c.deviceTakeMayBeOpen
              ? '设备可能仍在录音，请先结束录音'
              : '断开连接',
          onPressed: canDisconnect ? c.disconnectDevice : null,
          // An explicit colour overrides the theme's disabled foreground, so
          // a disabled link must fade here too instead of staying full red.
          icon: Icon(
            Icons.link_off_rounded,
            color: canDisconnect ? AppColors.danger : AppColors.textMuted,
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
                color: actionFailed ? AppColors.coral : AppColors.mint,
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
                    message: '已取消自动开始',
                    color: AppColors.mint,
                    icon: Icons.check_circle_outline_rounded,
                    onDismiss: c.clearStartCancelNotice,
                  ),
                  const SizedBox(height: AppSpacing.md),
                ],
                if (takeUnknown) ...[
                  const InlineBanner(
                    message: '录音状态待确认；点「开始录音」会先检查设备是否仍在录音，或点「结束录音」收尾。',
                    color: AppColors.amber,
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
                    color: AppColors.amber,
                    icon: Icons.info_outline_rounded,
                    liveRegion: false,
                  ),
                  const SizedBox(height: AppSpacing.md),
                ],
                const SectionLabel('电量'),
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
                        const Padding(
                          padding: EdgeInsets.only(top: AppSpacing.sm),
                          child: Text(
                            '电量读取中…',
                            style: TextStyle(
                              color: AppColors.textMuted,
                              fontSize: 12,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.lg),
                const SectionLabel('录音'),
                SectionGroup(
                  key: const ValueKey('device-recording-section'),
                  child: _RecordingControls(controller: c),
                ),
                const SizedBox(height: AppSpacing.lg),
                const SectionLabel('配对绑定'),
                SectionGroup(
                  key: const ValueKey('device-pairing-section'),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: AccentButton(
                              label: c.bound ? '已绑定' : '绑定',
                              icon: Icons.link_rounded,
                              height: AppLayout.controlMd,
                              // Mirror the controller guard: no bind while a take
                              // is open (including a dropped take the device may
                              // still hold), so the button cannot look clickable
                              // and then do nothing.
                              tooltip: c.bound ? '当前设备已绑定' : pairingBlocked,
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
                              label: '解绑',
                              icon: Icons.link_off_rounded,
                              filled: false,
                              color: AppColors.textSecondary,
                              height: AppLayout.controlMd,
                              tooltip: !c.bound ? '当前设备未绑定' : pairingBlocked,
                              onPressed: !c.bound || pairingBlocked != null
                                  ? null
                                  : () async {
                                      final ok = await showDialog<bool>(
                                        context: context,
                                        builder: (ctx) => AlertDialog(
                                          backgroundColor: AppColors.bgCard,
                                          scrollable: true,
                                          title: const Text('确认解绑？'),
                                          // The four sentences the menu bar
                                          // shows for the same action
                                          // (AppDelegate.makeUnbindAlert,
                                          // technical spec §6.2).
                                          content: const Text(
                                            '解绑命令与飞书相同，payload 00。\n'
                                            '解绑不会清空录音或恢复出厂。\n'
                                            '成功后会断开连接。\n'
                                            '解绑只移除本机的绑定记录，设备上的录音仍会保留。',
                                            style: TextStyle(
                                              color: AppColors.textSecondary,
                                              height: 1.4,
                                            ),
                                          ),
                                          actions: [
                                            TextButton(
                                              onPressed: () =>
                                                  Navigator.pop(ctx, false),
                                              child: const Text('取消'),
                                            ),
                                            TextButton(
                                              onPressed: () =>
                                                  Navigator.pop(ctx, true),
                                              child: const Text(
                                                '解绑',
                                                style: TextStyle(
                                                  color: AppColors.danger,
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
                                      final blocked = _pairingBlockedReason(c);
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
                const SectionLabel('设备信息'),
                SectionGroup(
                  key: const ValueKey('device-info-section'),
                  child: Column(
                    children: [
                      InfoRow(label: '产品', value: productLabel),
                      const Divider(),
                      InfoRow(
                        label: '序列号',
                        value: info?.serialNumber.isNotEmpty == true
                            ? info!.serialNumber
                            : '—',
                      ),
                      const Divider(),
                      InfoRow(
                        label: '固件版本',
                        value: info?.firmwareVersion.isNotEmpty == true
                            ? info!.firmwareVersion
                            : '—',
                      ),
                      const Divider(),
                      InfoRow(label: '存储', value: info?.storageLabel ?? '—'),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.lg),
                const SectionLabel('危险操作'),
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
                    border: Border.all(color: AppColors.danger),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Text(
                        '恢复出厂会清除设备设置；设备端录音不会自动备份，请先在「录音库」的设备端下载需要保留的录音。',
                        style: AppType.body,
                      ),
                      const SizedBox(height: AppSpacing.md),
                      AccentButton(
                        label: '恢复出厂设置',
                        icon: Icons.restart_alt_rounded,
                        color: AppColors.danger,
                        filled: false,
                        height: AppLayout.controlMd,
                        tooltip: resetBlockedReason,
                        onPressed: c.canResetDevice
                            ? () async {
                                final ok = await showDialog<bool>(
                                  context: context,
                                  builder: (ctx) => AlertDialog(
                                    backgroundColor: AppColors.bgCard,
                                    scrollable: true,
                                    title: const Text('确定恢复出厂设置？'),
                                    content: const Column(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          '将发送重置指令，设备将恢复默认设置。',
                                          style: TextStyle(
                                            color: AppColors.textSecondary,
                                            height: 1.4,
                                          ),
                                        ),
                                        SizedBox(height: AppSpacing.sm),
                                        Text(
                                          '本操作不会自动备份设备端录音，请先在「录音库」的设备端下载需要保留的录音。',
                                          style: TextStyle(
                                            color: AppColors.textSecondary,
                                            height: 1.4,
                                          ),
                                        ),
                                      ],
                                    ),
                                    actions: [
                                      TextButton(
                                        onPressed: () =>
                                            Navigator.pop(ctx, false),
                                        child: const Text('取消'),
                                      ),
                                      TextButton(
                                        onPressed: () =>
                                            Navigator.pop(ctx, true),
                                        child: const Text(
                                          '确认恢复出厂设置',
                                          style: TextStyle(
                                            color: AppColors.danger,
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
    final start = AccentButton(
      label: c.recording ? '录音中…' : (c.recordingPaused ? '已暂停' : '开始录音'),
      icon: Icons.mic_rounded,
      color: AppColors.record,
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
      label: resuming ? '继续' : '暂停',
      icon: resuming ? Icons.play_arrow_rounded : Icons.pause_rounded,
      filled: resuming,
      color: resuming ? AppColors.record : AppColors.amber,
      onPressed: resuming
          ? (c.canResumeRecording ? c.resumeRecord : null)
          : (c.canPauseRecording ? c.pauseRecord : null),
    );
    final stop = AccentButton(
      key: const ValueKey('stop-recording-device'),
      // A queued start has no take to end: the same command only cancels the
      // parked 0x18/82 01.
      label: c.startQueued ? '取消自动开始' : '结束录音',
      icon: Icons.stop_rounded,
      filled: false,
      color: AppColors.record,
      height: AppLayout.controlMd,
      // Enabled for an unknown take: stopping closes it out.
      onPressed: c.canStopRecording ? c.stopRecord : null,
    );
    final sync = AccentButton(
      label: '同步设备时钟',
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
              errorBuilder: (_, _, _) => const Icon(
                Icons.headphones_rounded,
                size: 32,
                color: AppColors.textMuted,
              ),
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.lg),
        Expanded(
          child: Row(
            children: [
              Flexible(
                child: Tooltip(
                  message: title,
                  excludeFromSemantics: true,
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppType.pageTitle,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              const StatusPill(label: '已连接', color: AppColors.success),
            ],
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
    final gauge = MediaQuery.textScalerOf(context).scale(1) >= 1.3;
    final mic = _BatteryColumn(
      label: '麦克风',
      percent: micPercent,
      charging: micCharging,
      gauge: gauge,
    );
    final box = _BatteryColumn(
      label: '充电盒',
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
        Container(width: 1, height: 80, color: AppColors.border),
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
          style: const TextStyle(
            color: AppColors.textSecondary,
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
String _resetBlockedReason(RecorderController c) {
  if (!c.connected) return '请先连接设备';
  if (c.autoTransferActive) return '正在传输录音，请稍候';
  if (c.deviceTakeMayBeOpen) return '设备可能仍在录音，请先结束录音';
  if (c.fileProcessingBusy) return '正在处理录音，请稍候';
  if (c.blocksRecordingControl) {
    return c.phase == AppPhase.busy ? '正在处理设备指令，请稍候' : '正在开始录音，请稍候';
  }
  if (c.busyKind == BusyKind.saving) return '正在保存录音，请稍候';
  return '当前无法恢复出厂设置';
}

/// Why binding/unbinding is currently refused.
///
/// Mirrors the controller guard in `bindDevice()`/`unbindDevice()`: a live or
/// paused take, a dropped take the device may still hold, and a busy device
/// command all reject the write. The page uses the same list for disablement,
/// tooltips and the post-dialog SnackBar.
String? _pairingBlockedReason(RecorderController c) {
  if (!c.connected) return '请先连接设备';
  if (c.recording || c.recordingPaused) {
    return '录音中不能绑定或解绑，请先结束录音';
  }
  if (c.deviceTakeMayBeOpen) {
    return '录音状态待确认，请先结束录音再绑定或解绑';
  }
  if (c.phase == AppPhase.busy) return '正在处理设备指令，请稍候';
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
        _errorCarriesFirmwareAdvice(error, c.currentFirmwareVersion)
        ? null
        : c.firmwareCompatibilityNotice;
    final canScan = !connecting;
    final statusText = connecting
        ? '正在连接设备…'
        : scanning
        ? '正在扫描附近设备…'
        : '设备已断开。点下方按钮扫描并重新连接。';
    final scanLabel = connecting
        ? '正在连接…'
        : scanning
        ? '正在扫描…'
        : c.bound
        ? '重新连接已绑定设备'
        : '扫描并连接';

    return AppPageScaffold(
      title: '设备',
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
              color: actionFailed ? AppColors.coral : AppColors.mint,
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
              color: AppColors.amber,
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
                    style: AppType.pageTitle,
                  ),
                ),
                if (c.bound || d.isBoundAdvertised) ...[
                  const SizedBox(height: AppSpacing.md),
                  Center(
                    child: StatusPill(
                      // `boundAdvertised` is the device's own flag, not this
                      // Mac's binding, so it must not read as 「已绑定」 here.
                      label: c.bound ? '已绑定' : '设备端已绑定',
                      color: AppColors.accent,
                    ),
                  ),
                ],
                if (d.macAddress != null && d.macAddress!.isNotEmpty) ...[
                  const SizedBox(height: AppSpacing.md),
                  Text(
                    d.macAddress!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: AppColors.textMuted,
                      fontSize: 12,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
                const SizedBox(height: AppSpacing.lg),
                Text(
                  statusText,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: AppColors.textSecondary,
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
                  tooltip: c.bound ? '重新连接已绑定设备' : null,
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
                const Icon(
                  Icons.devices_other_rounded,
                  size: 28,
                  color: AppColors.iconMuted,
                ),
                const SizedBox(height: AppSpacing.md),
                Text(
                  '尚未连接设备',
                  textAlign: TextAlign.center,
                  style: AppType.sectionTitle,
                ),
                const SizedBox(height: AppSpacing.sm),
                Text(
                  connecting || scanning
                      ? statusText
                      : '扫描附近的 soundcore Work（D3200）并连接。',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: AppColors.textMuted,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: AppSpacing.lg),
                AccentButton(
                  key: c.bound
                      ? const ValueKey('device-offline-reconnect')
                      : null,
                  label: c.bound ? '重新连接已绑定设备' : '扫描设备',
                  icon: Icons.radar_rounded,
                  tooltip: c.bound ? '重新连接已绑定设备' : null,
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
      label: '设备离线，蓝牙连接已断开',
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
                  errorBuilder: (_, _, _) => const Icon(
                    Icons.headphones_rounded,
                    size: 64,
                    color: AppColors.textMuted,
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
                  color: AppColors.coral.withValues(alpha: 0.08),
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: AppColors.coral.withValues(alpha: 0.24),
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: AppColors.coral.withValues(alpha: 0.12),
                      blurRadius: 14,
                      offset: const Offset(0, 5),
                    ),
                  ],
                ),
                child: const Icon(
                  Icons.bluetooth_disabled_rounded,
                  size: 24,
                  color: AppColors.coral,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
