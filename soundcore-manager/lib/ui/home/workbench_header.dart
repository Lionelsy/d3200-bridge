import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_l10n.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_tokens.dart';
import '../recording_presentation.dart';
import '../widgets/app_icons.dart';
import '../widgets/widgets.dart';
import '../widgets/window_drag_area.dart';

/// Controller slice rendered by [WorkbenchHeader].
///
/// Progress-only recording ticks and live transcript drafts do not change any
/// of these values, so the header stays idle while the take is typing.
class _WorkbenchHeaderSnapshot {
  const _WorkbenchHeaderSnapshot({
    required this.state,
    required this.online,
    required this.hasDevice,
    required this.deviceName,
    required this.battery,
    required this.micBattery,
    required this.charging,
    required this.phase,
    required this.canStartRecording,
  });

  final RecordingTakeState state;
  final bool online;
  final bool hasDevice;
  final String deviceName;
  final int? battery;
  final bool micBattery;
  final bool charging;
  final AppPhase phase;
  final bool canStartRecording;

  @override
  bool operator ==(Object other) =>
      other is _WorkbenchHeaderSnapshot &&
      other.state == state &&
      other.online == online &&
      other.hasDevice == hasDevice &&
      other.deviceName == deviceName &&
      other.battery == battery &&
      other.micBattery == micBattery &&
      other.charging == charging &&
      other.phase == phase &&
      other.canStartRecording == canStartRecording;

  @override
  int get hashCode => Object.hash(
    state,
    online,
    hasDevice,
    deviceName,
    battery,
    micBattery,
    charging,
    phase,
    canStartRecording,
  );
}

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

  /// Current-locale page title. Kept as a static getter for callers and tests
  /// that read it without a build context; prefer [titleFor] inside widgets.
  static String get title => titleFor(AppL10n.current);

  static String titleFor(AppLocalizations l) => l.homeWorkbenchTitle;

  _WorkbenchHeaderSnapshot _snapshotOf(RecorderController c) {
    final reference = c.currentRecordingReference;
    final view = reference == null ? null : c.recordingView(reference);
    final state = recordingTakeState(view, unknown: c.deviceTakeMayBeOpen);
    final online = c.connected;
    final info = online ? c.infoForDevice(c.displayDevice?.id) : null;
    final battery =
        info == null || (info.battery == null && info.boxBattery == null)
        ? null
        : info.displayBatteryPercent;
    final charging =
        info != null &&
        (info.battery != null ? info.charging : info.boxCharging);
    final micBattery = battery != null && info != null && info.battery != null;
    final hasDevice = c.displayDevice != null;
    return _WorkbenchHeaderSnapshot(
      state: state,
      online: online,
      hasDevice: hasDevice,
      deviceName: hasDevice ? c.displayDeviceName : '',
      battery: battery,
      micBattery: micBattery,
      charging: charging,
      phase: c.phase,
      canStartRecording: c.canStartRecording,
    );
  }

  @override
  Widget build(BuildContext context) {
    // Capture the system scale before the fixed-height header clamps it. The
    // compact control choice must still follow the user's setting; only the
    // text inside the 68 pt chrome is clamped.
    final systemTextScaler = MediaQuery.textScalerOf(context);
    final l = context.l10n;
    return Selector<RecorderController, _WorkbenchHeaderSnapshot>(
      selector: (_, c) => _snapshotOf(c),
      builder: (context, s, _) =>
          _buildHeader(context, l, s, systemTextScaler: systemTextScaler),
    );
  }

  Widget _buildHeader(
    BuildContext context,
    AppLocalizations l,
    _WorkbenchHeaderSnapshot s, {
    required TextScaler systemTextScaler,
  }) {
    final c = context.read<RecorderController>();
    final state = s.state;
    final online = s.online;
    final name = online
        ? s.deviceName
        : (s.hasDevice ? s.deviceName : l.commonNoDeviceConnected);
    final pillLabel = switch (state) {
      RecordingTakeState.live => l.statusRecording,
      RecordingTakeState.paused => l.commonPaused,
      RecordingTakeState.finalizing => l.commonSaving,
      _ => null,
    };
    final pillColor = switch (state) {
      // Red marks the activity. Use the higher-contrast text tone below.
      RecordingTakeState.live => context.appColors.record,
      RecordingTakeState.paused => context.appColors.warning,
      RecordingTakeState.finalizing => context.appColors.accent,
      _ => context.appColors.textMuted,
    };
    final pillTextColor = state == RecordingTakeState.live
        ? context.appColors.recordText
        : null;
    final pillFillColor = state == RecordingTakeState.live
        ? context.appColors.recordFill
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
    final battery = s.battery;
    final charging = s.charging;
    // `displayBatteryPercent` falls back to the charge case; say which one the
    // number belongs to instead of showing a bare percentage.
    final micBattery = s.micBattery;
    final statusLabel = _statusLabel(
      state,
      online: online,
      phase: s.phase,
      l: l,
    );
    final dotColor = _statusDotColor(
      state,
      online: online,
      phase: s.phase,
      colors: context.appColors,
    );

    final action = pillLabel == null
        ? _RecordControl(controller: c)
        : StatusPill(
            key: const ValueKey('workbench-take-pill'),
            label: pillLabel,
            color: pillColor,
            fillColor: pillFillColor,
            textColor: pillTextColor,
            icon: pillIcon,
          );
    return MediaQuery.withClampedTextScaling(
      // 20 pt pageTitle × 1.14 stays under the 36 pt control row; 12 pt
      // secondary × 1.14 stays under the 20 pt status row. The header is
      // fixed chrome (visual spec: 68 pt), so larger system scales must not
      // turn it into 104 pt and steal the library's rows.
      maxScaleFactor: 1.14,
      child: WindowDragArea(
        key: const ValueKey('window-drag-workbench-header'),
        child: Padding(
          key: const ValueKey('workbench-header'),
          padding: EdgeInsets.fromLTRB(
            horizontalPadding,
            6,
            horizontalPadding,
            6,
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final clampedTextScaler = MediaQuery.textScalerOf(context);
              final titleText = titleFor(l);
              final title = Tooltip(
                message: titleText,
                child: Text(
                  titleText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppType.pageTitle.copyWith(
                    color: context.appColors.textPrimary,
                  ),
                ),
              );
              // Give the idle device the entire second line. Keep higher-priority
              // notices (scan, playback, export and errors) readable at full width.
              if (online &&
                  name.isNotEmpty &&
                  (connectionLine == l.menuStateConnected ||
                      (connectionLine == null && pillLabel != null))) {
                final meta = AppType.meta.copyWith(
                  color: context.appColors.textSecondary,
                );
                return SizedBox(
                  height: 56,
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            title,
                            const SizedBox(height: 2),
                            Row(
                              children: [
                                if (pillLabel == null) ...[
                                  _StatusDot(
                                    color: dotColor,
                                    label: statusLabel,
                                  ),
                                  const SizedBox(width: AppSpacing.xxs),
                                ],
                                Flexible(
                                  child: Tooltip(
                                    message: name,
                                    child: Text(
                                      name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: meta,
                                    ),
                                  ),
                                ),
                                if (battery != null) ...[
                                  Text(' · ', style: meta),
                                  _BatteryLabel(
                                    percent: battery,
                                    mic: micBattery,
                                    charging: charging,
                                  ),
                                ],
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: constraints.maxWidth * .42,
                        ),
                        child: action,
                      ),
                    ],
                  ),
                );
              }
              // Both the title and the take pill are bounded so long copy
              // ellipsizes instead of pushing the row past its edge. They stay
              // non-flex so the device-name Expanded absorbs the remaining
              // width and the trailing action stays on the row's right edge.
              final titleMaxWidth = constraints.maxWidth * 0.5;
              final titleWidth = math.min(
                titleMaxWidth,
                _singleLineWidth(
                  context,
                  titleText,
                  style: AppType.pageTitle.copyWith(
                    color: context.appColors.textPrimary,
                  ),
                  textScaler: clampedTextScaler,
                ),
              );
              // A labelled scan needs its icon, gap and padding, plus room
              // for the device, the record disc and three gaps between them.
              const scanReserve =
                  16 + AppSpacing.sm * 3 + 48 + 36 + AppSpacing.sm * 3;
              final compact =
                  !online &&
                  onScan != null &&
                  (constraints.maxWidth + horizontalPadding * 2 <
                          360 * systemTextScaler.scale(13) / 13 ||
                      systemTextScaler.scale(13) > 18 ||
                      constraints.maxWidth <
                          scanReserve +
                              titleWidth +
                              _singleLineWidth(
                                context,
                                l.commonScan,
                                style: AppType.button,
                                textScaler: clampedTextScaler,
                              ));
              final batteryReserve = battery == null
                  ? 0.0
                  : AppSpacing.sm +
                        14 +
                        AppSpacing.xxs +
                        _singleLineWidth(
                          context,
                          '100%',
                          style: AppType.meta.copyWith(
                            color: context.appColors.textMuted,
                          ),
                          textScaler: clampedTextScaler,
                        );
              final pillMaxWidth = math.max(
                0.0,
                constraints.maxWidth -
                    titleWidth -
                    AppSpacing.sm -
                    batteryReserve -
                    AppSpacing.sm -
                    AppSpacing.xxs,
              );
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
                  SizedBox(
                    height: 36,
                    child: Row(
                      children: [
                        ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: titleMaxWidth),
                          child: title,
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        Expanded(
                          child: Tooltip(
                            message: name,
                            child: Text(
                              name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppType.rowTitle.copyWith(
                                color: context.appColors.textPrimary,
                              ),
                            ),
                          ),
                        ),
                        if (battery != null) ...[
                          const SizedBox(width: AppSpacing.sm),
                          _BatteryLabel(
                            percent: battery,
                            mic: micBattery,
                            charging: charging,
                          ),
                        ],
                        if (!online && onScan != null) ...[
                          const SizedBox(width: AppSpacing.sm),
                          if (compact)
                            IconButton(
                              key: const ValueKey('workbench-scan'),
                              tooltip: l.commonScan,
                              onPressed: onScan,
                              icon: const Icon(Icons.radar_rounded, size: 16),
                              style: IconButton.styleFrom(
                                minimumSize: const Size.square(
                                  AppLayout.controlMd,
                                ),
                                maximumSize: const Size.square(
                                  AppLayout.controlMd,
                                ),
                                padding: EdgeInsets.zero,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                            )
                          else
                            Tooltip(
                              message: l.commonScan,
                              child: TextButton.icon(
                                key: const ValueKey('workbench-scan'),
                                onPressed: onScan,
                                style: TextButton.styleFrom(
                                  minimumSize: const Size(
                                    0,
                                    AppLayout.controlMd,
                                  ),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: AppSpacing.sm,
                                  ),
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  textStyle: AppType.button,
                                ),
                                icon: const Icon(Icons.radar_rounded, size: 16),
                                label: Text(l.commonScan),
                              ),
                            ),
                        ],
                        const SizedBox(width: AppSpacing.sm),
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: pillLabel == null ? 36 : pillMaxWidth,
                          ),
                          child: action,
                        ),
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
                                child:
                                    connectionLine != statusLabel &&
                                        statusTruncated
                                    ? Tooltip(
                                        message: connectionLine,
                                        child: Text(
                                          connectionLine,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: AppType.meta.copyWith(
                                            color:
                                                context.appColors.textSecondary,
                                          ),
                                        ),
                                      )
                                    : Text(
                                        connectionLine,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: AppType.meta.copyWith(
                                          color:
                                              context.appColors.textSecondary,
                                        ),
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
      ),
    );
  }
}

/// Whether [text] exceeds one line of [AppType.meta] at [maxWidth].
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
  final style = DefaultTextStyle.of(context).style
      .merge(AppType.meta.copyWith(color: context.appColors.textSecondary));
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

/// Intrinsic one-line width of [text] in [style] at [textScaler].
double _singleLineWidth(
  BuildContext context,
  String text, {
  required TextStyle style,
  required TextScaler textScaler,
}) {
  if (text.isEmpty) return 0;
  final resolved = DefaultTextStyle.of(context).style.merge(style);
  final painter = TextPainter(
    text: TextSpan(text: text, style: resolved),
    maxLines: 1,
    textDirection: Directionality.of(context),
    textScaler: textScaler,
  )..layout();
  final width = painter.width;
  painter.dispose();
  return width;
}

class _RecordControl extends StatelessWidget {
  const _RecordControl({required this.controller});
  final RecorderController controller;
  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return IconButton(
      key: const ValueKey('workbench-record-control'),
      tooltip: context.l10n.menuStartRecording,
      onPressed: controller.canStartRecording ? controller.startRecord : null,
      icon: const AppIcon(AppGlyph.record, size: 16),
      style: IconButton.styleFrom(
        fixedSize: const Size.square(36),
        minimumSize: const Size.square(36),
        maximumSize: const Size.square(36),
        padding: EdgeInsets.zero,
        visualDensity: VisualDensity.standard,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        backgroundColor: colors.record,
        foregroundColor: Colors.white,
        disabledBackgroundColor: colors.surfaceAlt,
        disabledForegroundColor: colors.textMuted,
        shape: const CircleBorder(),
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
  required AppLocalizations l,
}) {
  return switch (state) {
    RecordingTakeState.live => l.statusRecording,
    RecordingTakeState.paused => l.commonPaused,
    RecordingTakeState.finalizing => l.commonSaving,
    RecordingTakeState.unknown => l.menuStateTakeUnknown,
    RecordingTakeState.none =>
      online
          ? l.menuStateConnected
          : phase == AppPhase.connecting
          ? l.commonConnecting
          : phase == AppPhase.scanning
          ? l.commonScanning
          : l.menuStateDisconnected,
  };
}

Color _statusDotColor(
  RecordingTakeState state, {
  required bool online,
  required AppPhase phase,
  required AppThemeColors colors,
}) {
  return switch (state) {
    RecordingTakeState.live => colors.record,
    RecordingTakeState.paused => colors.warning,
    RecordingTakeState.finalizing => colors.accent,
    // An unresolved take is not a healthy state: never the success colour.
    RecordingTakeState.unknown => colors.warning,
    RecordingTakeState.none =>
      online
          ? colors.success
          : phase == AppPhase.connecting || phase == AppPhase.scanning
          ? colors.warning
          : colors.iconMuted,
  };
}

class _BatteryLabel extends StatelessWidget {
  const _BatteryLabel({
    required this.percent,
    required this.mic,
    this.charging = false,
  });

  final int percent;

  /// Whether [percent] belongs to the microphone pack (true) or the charge
  /// case (false). Kept as a structured flag so the tooltip picks a whole
  /// localized template instead of concatenating a translated fragment.
  final bool mic;

  final bool charging;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final value = percent.clamp(0, 100);
    final valueText = '$value%';
    return Tooltip(
      message: mic
          ? l.menuMicBatteryTooltip(valueText)
          : l.menuBoxBatteryTooltip(valueText),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (charging)
            Icon(Icons.bolt_rounded, size: 14, color: context.appColors.accent),
          Text(
            valueText,
            style: AppType.meta.copyWith(
              color: context.appColors.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
}
