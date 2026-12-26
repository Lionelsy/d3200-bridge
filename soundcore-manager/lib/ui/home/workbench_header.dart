import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_l10n.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_tokens.dart';
import '../recording_presentation.dart';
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
      builder: (context, s, _) => _buildHeader(context, l, s,
          systemTextScaler: systemTextScaler),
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
      // Recording is an activity, not a destructive failure. The shared record
      // red carries the dot/border here, in the activity bar and in the detail
      // hero; only this live pill's text borrows `danger` so it clears 4.5:1
      // on the opaque `recordFill` (record itself is 4.41:1 there). Outside
      // this pill, `danger` still owns the delete/error surfaces.
      RecordingTakeState.live => context.appColors.record,
      RecordingTakeState.paused => context.appColors.warning,
      RecordingTakeState.finalizing => context.appColors.accent,
      _ => context.appColors.textMuted,
    };
    // Only the live pill changes: its 14% record tint over the window bg is
    // 3.86:1 for 12 pt text. The other states keep the shared tint.
    final pillTextColor = state == RecordingTakeState.live
        ? context.appColors.danger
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

    return MediaQuery.withClampedTextScaling(
      // 22 pt pageTitle × 1.14 stays under the 32 pt control row; 12 pt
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
            AppSpacing.sm,
            horizontalPadding,
            AppSpacing.sm,
          ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final clampedTextScaler = MediaQuery.textScalerOf(context);
            final textScale = _scaleFactor(systemTextScaler, 13);
            final fixedRowWidth = _fixedRowWidth(
              context,
              l: l,
              title: titleFor(l),
              pillLabel: pillLabel,
              hasBattery: battery != null,
              showScan: !online && onScan != null,
              textScaler: clampedTextScaler,
            );
            // Collapse by pane width, by a large system text scale, or when
            // the measured fixed row content (title, scan label, record label,
            // battery/pill plus a minimum name slot) no longer fit; the icon
            // controls keep the same 32 pt footprint.
            final compact =
                constraints.maxWidth + horizontalPadding * 2 <
                    360 * textScale ||
                systemTextScaler.scale(13) > 18 ||
                fixedRowWidth + 48 * textScale > constraints.maxWidth;
            // Both the title and the take pill are bounded so long copy
            // ellipsizes instead of pushing the row past its edge. They stay
            // non-flex so the device-name Expanded absorbs the remaining
            // width and the trailing action stays on the row's right edge.
            final titleText = titleFor(l);
            final titleMaxWidth = constraints.maxWidth * 0.5;
            final titleWidth = math.min(
              titleMaxWidth,
              _singleLineWidth(
                context,
                titleText,
                style: AppType.pageTitle.copyWith(color: context.appColors.textPrimary),
                textScaler: clampedTextScaler,
              ),
            );
            final batteryReserve = battery == null
                ? 0.0
                : AppSpacing.sm +
                      14 +
                      AppSpacing.xxs +
                      _singleLineWidth(
                        context,
                        '100%',
                        style: AppType.meta.copyWith(color: context.appColors.textMuted),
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
              // One identity/action row: title, device name, battery, scan and
              // the single record action. 32 pt is the tallest control, so the
              // header no longer spends a separate 32 pt row on the name.
              ConstrainedBox(
                constraints: const BoxConstraints(
                  minHeight: AppLayout.controlMd,
                ),
                child: Row(
                  children: [
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: titleMaxWidth),
                      child: Tooltip(
                        message: titleText,
                        child: Text(
                          titleText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppType.pageTitle.copyWith(color: context.appColors.textPrimary),
                        ),
                      ),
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
                            minimumSize: const Size.square(AppLayout.controlMd),
                            maximumSize: const Size.square(AppLayout.controlMd),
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
                              minimumSize: const Size(0, AppLayout.controlMd),
                              padding: const EdgeInsets.symmetric(
                                horizontal: AppSpacing.sm,
                              ),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              textStyle: AppType.button,
                            ),
                            icon: const Icon(Icons.radar_rounded, size: 16),
                            label: Text(l.commonScan),
                          ),
                        ),
                    ],
                    const SizedBox(width: AppSpacing.sm),
                    if (pillLabel != null)
                      ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: pillMaxWidth),
                        child: StatusPill(
                          key: const ValueKey('workbench-take-pill'),
                          label: pillLabel,
                          color: pillColor,
                          fillColor: pillFillColor,
                          textColor: pillTextColor,
                          icon: pillIcon,
                        ),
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
                                      style: AppType.secondary.copyWith(color: context.appColors.textSecondary),
                                    ),
                                  )
                                : Text(
                                    connectionLine,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: AppType.secondary.copyWith(color: context.appColors.textSecondary),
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
  final style = DefaultTextStyle.of(context).style.merge(AppType.secondary.copyWith(color: context.appColors.textSecondary));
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

/// Text scale multiplier relative to the base font size.
double _scaleFactor(TextScaler scaler, double fontSize) {
  if (fontSize <= 0) return 1;
  return scaler.scale(fontSize) / fontSize;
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

/// Fixed (non-flex) width of the header's identity/action row when the
/// labelled controls are shown. The device-name slot is reserved separately
/// so a long name always keeps room to ellipsize.
double _fixedRowWidth(
  BuildContext context, {
  required AppLocalizations l,
  required String title,
  required String? pillLabel,
  required bool hasBattery,
  required bool showScan,
  required TextScaler textScaler,
}) {
  var width =
      _singleLineWidth(
        context,
        title,
        style: AppType.pageTitle.copyWith(color: context.appColors.textPrimary),
        textScaler: textScaler,
      ) +
      AppSpacing.sm;
  if (hasBattery) {
    // 14 pt icon + 2 pt gap + the widest three-digit percentage readout.
    width +=
        AppSpacing.sm +
        14 +
        AppSpacing.xxs +
        _singleLineWidth(
          context,
          '100%',
          style: AppType.meta.copyWith(color: context.appColors.textMuted),
          textScaler: textScaler,
        );
  }
  if (showScan) {
    width +=
        AppSpacing.sm +
        16 +
        AppSpacing.sm +
        _singleLineWidth(
          context,
          l.commonScan,
          style: AppType.button,
          textScaler: textScaler,
        ) +
        AppSpacing.sm * 2;
  }
  // Fixed gap before the pill/record action.
  width += AppSpacing.sm;
  if (pillLabel != null) {
    width +=
        10 * 2 +
        13 +
        5 +
        _singleLineWidth(
          context,
          pillLabel,
          style: const TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.2,
          ),
          textScaler: textScaler,
        );
  } else {
    // 12 pt horizontal padding each side + 14 pt icon + 8 pt icon gap.
    width +=
        AppSpacing.md * 2 +
        14 +
        AppSpacing.sm +
        _singleLineWidth(
          context,
          l.menuStartRecording,
          style: AppType.button,
          textScaler: textScaler,
        );
  }
  return width;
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
    final l = context.l10n;

    if (compact) {
      return IconButton(
        key: const ValueKey('workbench-record-control'),
        tooltip: l.menuStartRecording,
        onPressed: onPressed,
        icon: const Icon(Icons.fiber_manual_record_rounded, size: 14),
        style: IconButton.styleFrom(
          minimumSize: const Size.square(AppLayout.controlMd),
          maximumSize: const Size.square(AppLayout.controlMd),
          padding: EdgeInsets.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          backgroundColor: context.appColors.record,
          foregroundColor: context.appColors.onRecord,
          disabledBackgroundColor: context.appColors.surfaceAlt,
          disabledForegroundColor: context.appColors.textMuted,
          shape: _shape,
        ),
      );
    }

    return Tooltip(
      message: l.menuStartRecording,
      child: FilledButton.icon(
        key: const ValueKey('workbench-record-control'),
        onPressed: onPressed,
        icon: const Icon(Icons.fiber_manual_record_rounded, size: 14),
        label: Text(
          l.menuStartRecording,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, AppLayout.controlMd),
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          backgroundColor: context.appColors.record,
          foregroundColor: context.appColors.onRecord,
          disabledBackgroundColor: context.appColors.surfaceAlt,
          disabledForegroundColor: context.appColors.textMuted,
          textStyle: AppType.button.copyWith(
            color: context.appColors.onRecord,
          ),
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
    final color = value > 20 ? context.appColors.success : context.appColors.warning;
    return Tooltip(
      message: mic
          ? l.menuMicBatteryTooltip(valueText)
          : l.menuBoxBatteryTooltip(valueText),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            charging ? Icons.bolt_rounded : Icons.battery_5_bar_rounded,
            size: 14,
            color: charging ? context.appColors.accent : color,
          ),
          const SizedBox(width: AppSpacing.xxs),
          Text(
            valueText,
            style: AppType.meta.copyWith(color: context.appColors.textSecondary),
          ),
        ],
      ),
    );
  }
}
