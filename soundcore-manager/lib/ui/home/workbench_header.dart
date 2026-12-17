import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';
import '../../theme/app_tokens.dart';
import '../recording_presentation.dart';
import '../widgets/widgets.dart';

/// Library (Home) header: page title, live take state, device identity and the
/// one primary record action.
///
/// Recording/paused/finalizing takes only get a read-only status pill here —
/// pause/stop stay in the shared activity bar and detail page, and every start
/// attempt still goes through [RecorderController.startRecord] with
/// [RecorderController.canStartRecording] as the only enablement gate.
class WorkbenchHeader extends StatelessWidget {
  const WorkbenchHeader({
    super.key,
    required this.subtitle,
    required this.horizontalPadding,
    this.onScan,
  });

  /// One connection/playback line computed by the Home screen with the
  /// historical priority rules (take state first, then link/scan state).
  final String? subtitle;

  final double horizontalPadding;

  /// Secondary entry for an offline link; falls back to the shared scan sheet.
  final VoidCallback? onScan;

  static const String title = '录音库';

  @override
  Widget build(BuildContext context) {
    // Capture the system scale before the fixed-height header clamps it. The
    // compact control choice must still follow the user's setting; only the
    // text inside the 68 pt chrome is clamped.
    final systemTextScaler = MediaQuery.textScalerOf(context);
    final c = context.watch<RecorderController>();
    final reference = c.currentRecordingReference;
    final view = reference == null ? null : c.recordingView(reference);
    final state = recordingTakeState(view, unknown: c.deviceTakeMayBeOpen);
    final online = c.connected;
    final name = online
        ? c.displayDeviceName
        : (c.displayDevice != null ? c.displayDeviceName : '未连接设备');
    final pillLabel = switch (state) {
      RecordingTakeState.live => '录音中',
      RecordingTakeState.paused => '已暂停',
      RecordingTakeState.finalizing => '正在保存',
      _ => null,
    };
    final pillColor = switch (state) {
      // Recording is an activity, not a destructive failure. The shared record
      // red carries the dot/border here, in the activity bar and in the detail
      // hero; only this live pill's text borrows `danger` so it clears 4.5:1
      // on the opaque `recordFill` (record itself is 4.41:1 there). Outside
      // this pill, `danger` still owns the delete/error surfaces.
      RecordingTakeState.live => AppColors.record,
      RecordingTakeState.paused => AppColors.warning,
      RecordingTakeState.finalizing => AppColors.accent,
      _ => AppColors.textMuted,
    };
    // Only the live pill changes: its 14% record tint over the window bg is
    // 3.86:1 for 12 pt text. The other states keep the shared tint.
    final pillTextColor = state == RecordingTakeState.live
        ? AppColors.danger
        : null;
    final pillFillColor = state == RecordingTakeState.live
        ? AppColors.recordFill
        : null;
    final pillIcon = switch (state) {
      RecordingTakeState.live => Icons.fiber_manual_record_rounded,
      RecordingTakeState.paused => Icons.pause_rounded,
      RecordingTakeState.finalizing => Icons.save_rounded,
      _ => null,
    };
    // The subtitle keeps its own priority logic; when the pill already spells
    // the same take state, render the line only once.
    final connectionLine = subtitle == pillLabel ? null : subtitle;
    // Battery data only comes through the ownership-checked lookup: a stale
    // packet from another device must not surface next to this device's name.
    // `infoForDevice` already falls back to the owner-scoped `lastKnownInfo`;
    // an extra `?? lastKnownInfo` here would reintroduce the cross-device leak.
    // `displayBatteryPercent` also covers the charge-case battery.
    final info = online ? c.infoForDevice(c.displayDevice?.id) : null;
    final battery =
        info == null || (info.battery == null && info.boxBattery == null)
        ? null
        : info.displayBatteryPercent;
    final charging =
        info != null &&
        (info.battery != null ? info.charging : info.boxCharging);
    // `displayBatteryPercent` falls back to the charge case; say which one the
    // number belongs to instead of showing a bare percentage.
    final batterySource = battery == null
        ? null
        : info!.battery != null
        ? '麦克风'
        : '充电盒';
    final statusLabel = _statusLabel(state, online: online, phase: c.phase);
    final dotColor = _statusDotColor(state, online: online, phase: c.phase);

    return MediaQuery.withClampedTextScaling(
      // 22 pt pageTitle × 1.14 stays under the 32 pt control row; 12 pt
      // secondary × 1.14 stays under the 20 pt status row. The header is
      // fixed chrome (visual spec: 68 pt), so larger system scales must not
      // turn it into 104 pt and steal the library's rows.
      maxScaleFactor: 1.14,
      child: Padding(
        key: const ValueKey('workbench-header'),
        padding: EdgeInsets.fromLTRB(
          horizontalPadding,
          AppSpacing.sm,
          horizontalPadding,
          AppSpacing.sm,
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            // Collapse by pane width or when large text would otherwise squeeze
            // the device name; the icon controls keep the same 32 pt footprint.
            final compact =
                constraints.maxWidth + horizontalPadding * 2 < 360 ||
                systemTextScaler.scale(13) > 18;
            // The status line only gets its own tooltip when the single-line
            // text actually truncates and differs from the dot's state word;
            // an untruncated or identical short line is already fully covered
            // by the dot's tooltip and semantic label.
            final statusTruncated =
                connectionLine != null &&
                _exceedsSingleLine(
                  context,
                  connectionLine,
                  maxWidth:
                      constraints.maxWidth -
                      AppLayout.statusDotBox -
                      AppSpacing.sm,
                );
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              // One identity/action row: title, device name, battery, scan and
              // the single record action. 32 pt is the tallest control, so the
              // header no longer spends a separate 32 pt row on the name.
              ConstrainedBox(
                constraints: const BoxConstraints(
                  minHeight: AppLayout.controlMd,
                ),
                child: Row(
                  children: [
                    const Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppType.pageTitle,
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Expanded(
                      child: Tooltip(
                        message: name,
                        child: Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppType.secondary.copyWith(
                            fontWeight: FontWeight.w600,
                            color: AppColors.textPrimary,
                          ),
                        ),
                      ),
                    ),
                    if (battery != null) ...[
                      const SizedBox(width: AppSpacing.sm),
                      _BatteryLabel(
                        percent: battery,
                        source: batterySource!,
                        charging: charging,
                      ),
                    ],
                    if (!online && onScan != null) ...[
                      const SizedBox(width: AppSpacing.sm),
                      if (compact)
                        IconButton(
                          key: const ValueKey('workbench-scan'),
                          tooltip: '扫描',
                          onPressed: onScan,
                          icon: const Icon(Icons.radar_rounded, size: 16),
                          style: IconButton.styleFrom(
                            minimumSize: const Size.square(AppLayout.controlMd),
                            maximumSize: const Size.square(AppLayout.controlMd),
                            padding: EdgeInsets.zero,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                        )
                      else
                        Tooltip(
                          message: '扫描',
                          child: TextButton.icon(
                            key: const ValueKey('workbench-scan'),
                            onPressed: onScan,
                            style: TextButton.styleFrom(
                              minimumSize: const Size(0, AppLayout.controlMd),
                              padding: const EdgeInsets.symmetric(
                                horizontal: AppSpacing.sm,
                              ),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              textStyle: AppType.button,
                            ),
                            icon: const Icon(Icons.radar_rounded, size: 16),
                            label: const Text('扫描'),
                          ),
                        ),
                    ],
                    const SizedBox(width: AppSpacing.sm),
                    if (pillLabel != null)
                      StatusPill(
                        key: const ValueKey('workbench-take-pill'),
                        label: pillLabel,
                        color: pillColor,
                        fillColor: pillFillColor,
                        textColor: pillTextColor,
                        icon: pillIcon,
                      )
                    else
                      _RecordControl(compact: compact, controller: c),
                  ],
                ),
              ),
              // Status line: a 20 pt row keeps the dot's hit target and the
              // connection text on one baseline. It stays allocated when the
              // take pill already spells the state, so starting/stopping a
              // recording never makes the library jump by 20 pt.
              ConstrainedBox(
                constraints: const BoxConstraints(
                  minHeight: AppLayout.statusDotBox,
                ),
                child: connectionLine == null
                    ? const SizedBox.shrink()
                    : Row(
                        children: [
                          _StatusDot(color: dotColor, label: statusLabel),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            child: connectionLine != statusLabel &&
                                    statusTruncated
                                ? Tooltip(
                                    message: connectionLine,
                                    child: Text(
                                      connectionLine,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: AppType.secondary,
                                    ),
                                  )
                                : Text(
                                    connectionLine,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: AppType.secondary,
                                  ),
                          ),
                        ],
                      ),
              ),
            ],
          );
          },
        ),
      ),
    );
  }
}

/// Whether [text] exceeds one line of [AppType.secondary] at [maxWidth].
///
/// Uses the same merged style, text scaler and direction as the rendered
/// [Text] so the tooltip decision matches `RenderParagraph.didExceedMaxLines`.
bool _exceedsSingleLine(
  BuildContext context,
  String text, {
  required double maxWidth,
}) {
  if (text.isEmpty) return false;
  if (maxWidth <= 0) return true;
  final style = DefaultTextStyle.of(context).style.merge(AppType.secondary);
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    maxLines: 1,
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
  )..layout(maxWidth: maxWidth);
  final exceeded = painter.didExceedMaxLines;
  painter.dispose();
  return exceeded;
}

class _RecordControl extends StatelessWidget {
  const _RecordControl({required this.compact, required this.controller});

  final bool compact;
  final RecorderController controller;

  static const _shape = RoundedRectangleBorder(
    borderRadius: AppRadius.controlBorder,
  );

  @override
  Widget build(BuildContext context) {
    final enabled = controller.canStartRecording;
    final onPressed = enabled ? controller.startRecord : null;

    if (compact) {
      return IconButton(
        key: const ValueKey('workbench-record-control'),
        tooltip: '开始录音',
        onPressed: onPressed,
        icon: const Icon(Icons.fiber_manual_record_rounded, size: 14),
        style: IconButton.styleFrom(
          minimumSize: const Size.square(AppLayout.controlMd),
          maximumSize: const Size.square(AppLayout.controlMd),
          padding: EdgeInsets.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          backgroundColor: AppColors.record,
          foregroundColor: Colors.white,
          disabledBackgroundColor: AppColors.surfaceAlt,
          disabledForegroundColor: AppColors.textMuted,
          shape: _shape,
        ),
      );
    }

    return Tooltip(
      message: '开始录音',
      child: FilledButton.icon(
        key: const ValueKey('workbench-record-control'),
        onPressed: onPressed,
        icon: const Icon(Icons.fiber_manual_record_rounded, size: 14),
        label: const Text('开始录音'),
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, AppLayout.controlMd),
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          backgroundColor: AppColors.record,
          foregroundColor: Colors.white,
          disabledBackgroundColor: AppColors.surfaceAlt,
          disabledForegroundColor: AppColors.textMuted,
          textStyle: AppType.button.copyWith(color: Colors.white),
          shape: _shape,
        ),
      ),
    );
  }
}

class _StatusDot extends StatelessWidget {
  const _StatusDot({required this.color, required this.label});

  final Color color;

  /// Spelled-out state for the tooltip and assistive tech: a bare 6 pt dot is
  /// colour-only, which the visual spec forbids (§9.6).
  final String label;

  @override
  Widget build(BuildContext context) {
    // The mark stays 6 pt (visual spec §4.4) inside a larger hover target so
    // the state tooltip is reachable.
    return Semantics(
      label: label,
      container: true,
      child: Tooltip(
        message: label,
        excludeFromSemantics: true,
        child: SizedBox(
          width: AppLayout.statusDotBox,
          height: AppLayout.statusDotBox,
          child: Center(
            child: Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
          ),
        ),
      ),
    );
  }
}

/// Header state word for the dot's tooltip/semantics.
String _statusLabel(
  RecordingTakeState state, {
  required bool online,
  required AppPhase phase,
}) {
  return switch (state) {
    RecordingTakeState.live => '录音中',
    RecordingTakeState.paused => '已暂停',
    RecordingTakeState.finalizing => '正在保存',
    RecordingTakeState.unknown => '录音状态待确认',
    RecordingTakeState.none =>
      online
          ? '已连接'
          : phase == AppPhase.connecting
          ? '正在连接'
          : phase == AppPhase.scanning
          ? '正在扫描'
          : '未连接',
  };
}

Color _statusDotColor(
  RecordingTakeState state, {
  required bool online,
  required AppPhase phase,
}) {
  return switch (state) {
    RecordingTakeState.live => AppColors.record,
    RecordingTakeState.paused => AppColors.warning,
    RecordingTakeState.finalizing => AppColors.accent,
    // An unresolved take is not a healthy state: never the success colour.
    RecordingTakeState.unknown => AppColors.warning,
    RecordingTakeState.none =>
      online
          ? AppColors.success
          : phase == AppPhase.connecting || phase == AppPhase.scanning
          ? AppColors.warning
          : AppColors.iconMuted,
  };
}

class _BatteryLabel extends StatelessWidget {
  const _BatteryLabel({
    required this.percent,
    required this.source,
    this.charging = false,
  });

  final int percent;

  /// 麦克风 / 充电盒 — which pack [percent] belongs to.
  final String source;

  final bool charging;

  @override
  Widget build(BuildContext context) {
    final value = percent.clamp(0, 100);
    final color = value > 20 ? AppColors.success : AppColors.warning;
    return Tooltip(
      message: '$source电量 $value%',
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            charging ? Icons.bolt_rounded : Icons.battery_5_bar_rounded,
            size: 14,
            color: charging ? AppColors.accent : color,
          ),
          const SizedBox(width: AppSpacing.xxs),
          Text(
            '$value%',
            style: AppType.meta.copyWith(color: AppColors.textSecondary),
          ),
        ],
      ),
    );
  }
}
