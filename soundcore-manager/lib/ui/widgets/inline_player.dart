import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_l10n.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_tokens.dart';

/// Play/pause a local exported file and report a *new* playback failure.
///
/// Shared by the inline transport and the detail page keyboard shortcuts so
/// both entry points keep the same toggle and error-surfacing semantics. The
/// controller's missing/empty branches stop the player and clear
/// `playingPath`, so a deleted file reports on both the "playing" and
/// "paused" tap. A normal same-track toggle leaves this path loaded and
/// playing, so an error string left over from earlier must not pop up.
Future<void> toggleLocalPlayback(
  BuildContext context,
  RecorderController c, {
  required String path,
  int? fileId,
}) async {
  final before = c.errorMessage;
  await c.playExported(path, fileId: fileId);
  if (!context.mounted) return;
  final error = c.errorMessage;
  if (error == null || error == before) return;
  if (c.playingPath == path && c.isPlaying) return;
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error)));
}

/// Compact play controls for a **local** exported file.
class InlinePlayer extends StatelessWidget {
  const InlinePlayer({super.key, required this.path, this.fileId});

  final String path;
  final int? fileId;

  static String _fmt(Duration d) {
    final total = d.inSeconds.abs();
    final m = (total ~/ 60).toString().padLeft(2, '0');
    final s = (total % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  static String _speedLabel(double s) {
    if (s == s.roundToDouble()) return '${s.toInt()}×';
    return '$s×';
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final c = context.watch<RecorderController>();
    final loaded = c.playingPath == path;
    final playing = loaded && c.isPlaying;
    // The library row already knows the file's duration before playback; the
    // detail transport should not hide it until the player loads.
    final total = loaded ? c.duration : c.localDurationForPath(path);
    final duration = c.duration;

    Widget timeText(String value) => Text(value, style: AppType.meta.copyWith(color: context.appColors.textMuted));

    // Position ticks are a narrow signal: only this transport repaints for
    // them, while the library/shell trees that watch the controller do not.
    // The builder must read its `position` argument (never a value captured
    // outside), otherwise seek/ticks would render a stale time and slider.
    return ValueListenableBuilder<Duration>(
      valueListenable: c.playbackPosition,
      builder: (context, position, _) {
        double progress = 0;
        if (loaded && duration.inMilliseconds > 0) {
          progress = (position.inMilliseconds / duration.inMilliseconds).clamp(
            0.0,
            1.0,
          );
        }
        final canSeek =
            loaded && (duration > Duration.zero || position > Duration.zero);
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                timeText(loaded ? _fmt(position) : _fmt(Duration.zero)),
                Expanded(
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 3,
                      thumbShape: const RoundSliderThumbShape(
                        enabledThumbRadius: 6,
                      ),
                      overlayShape: const RoundSliderOverlayShape(
                        overlayRadius: 10,
                      ),
                      activeTrackColor: context.appColors.accent,
                      inactiveTrackColor: context.appColors.borderStrong,
                      thumbColor: context.appColors.accent,
                      overlayColor: context.appColors.accent.withValues(alpha: 0.12),
                    ),
                    // Merge the slider with its gesture overlay so the progress
                    // node keeps the label, value, and slider flag together.
                    child: MergeSemantics(
                      child: Slider(
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppSpacing.md,
                          vertical: AppSpacing.xs,
                        ),
                        label: l.playerProgressLabel,
                        showValueIndicator: ShowValueIndicator.never,
                        semanticFormatterCallback: (value) {
                          final totalMs = c.duration.inMilliseconds > 0
                              ? c.duration.inMilliseconds
                              : 0;
                          final position = Duration(
                            milliseconds: (value * totalMs).round(),
                          );
                          final knownTotal = c.playingPath == path
                              ? c.duration
                              : c.localDurationForPath(path);
                          return '${_fmt(position)} / '
                              '${knownTotal == null ? '--:--' : _fmt(knownTotal)}';
                        },
                        value: progress,
                        onChanged: canSeek
                            ? (v) {
                                final totalMs = c.duration.inMilliseconds > 0
                                    ? c.duration.inMilliseconds
                                    : 1;
                                c.seekTo(
                                  Duration(milliseconds: (v * totalMs).round()),
                                );
                              }
                            : null,
                      ),
                    ),
                  ),
                ),
                timeText(total == null ? '--:--' : _fmt(total)),
              ],
            ),
            // §6.4 transport order: the primary play control starts at the
            // content column's left edge; the secondary rate chip ends at its
            // right edge.
            const SizedBox(height: AppSpacing.sm),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.xs,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Material(
                      color: context.appColors.accent,
                      shape: const CircleBorder(),
                      child: InkWell(
                        customBorder: const CircleBorder(),
                        onTap: () => toggleLocalPlayback(
                          context,
                          c,
                          path: path,
                          fileId: fileId,
                        ),
                        child: SizedBox(
                          width: 40,
                          height: 40,
                          child: Tooltip(
                            message: playing
                                ? l.playerPauseTooltip
                                : l.playerPlayTooltip,
                            child: Icon(
                              playing
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded,
                              color: context.appColors.onAccent,
                              size: 24,
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    _IconBtn(
                      icon: Icons.replay_5_rounded,
                      tooltip: l.playerBack5Tooltip,
                      onPressed: canSeek
                          ? () => c.seekBy(const Duration(seconds: -5))
                          : null,
                    ),
                    const SizedBox(width: AppSpacing.xs),
                    _IconBtn(
                      icon: Icons.forward_5_rounded,
                      tooltip: l.playerForward5Tooltip,
                      onPressed: canSeek
                          ? () => c.seekBy(const Duration(seconds: 5))
                          : null,
                    ),
                  ],
                ),
                PopupMenuButton<double>(
                  tooltip: l.playerSpeedTooltip,
                  initialValue: c.playbackSpeed,
                  onSelected: c.setPlaybackSpeed,
                  itemBuilder: (_) => [
                    for (final speed in RecorderController.playbackSpeeds)
                      PopupMenuItem(
                        value: speed,
                        child: Text(_speedLabel(speed)),
                      ),
                  ],
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 32),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: AppSpacing.xs,
                    ),
                    decoration: BoxDecoration(
                      color: context.appColors.surfaceAlt,
                      borderRadius: AppRadius.controlBorder,
                      border: Border.all(color: context.appColors.border),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _speedLabel(c.playbackSpeed),
                          style: AppType.rowTitle.copyWith(color: context.appColors.textPrimary),
                        ),
                        const SizedBox(width: AppSpacing.xxs),
                        Icon(
                          Icons.expand_more_rounded,
                          size: 18,
                          color: context.appColors.textSecondary,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}

class _IconBtn extends StatelessWidget {
  const _IconBtn({required this.icon, required this.tooltip, this.onPressed});

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: IconButton(
        onPressed: onPressed,
        icon: Icon(icon, size: 20),
        color: onPressed == null ? context.appColors.textMuted : context.appColors.textPrimary,
        style: IconButton.styleFrom(
          minimumSize: const Size.square(32),
          maximumSize: const Size.square(32),
          padding: EdgeInsets.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          shape: const RoundedRectangleBorder(
            borderRadius: AppRadius.controlBorder,
          ),
        ),
      ),
    );
  }
}
