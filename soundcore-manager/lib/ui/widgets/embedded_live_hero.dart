import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_l10n.dart';
import '../../platform/main_window_visibility.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_tokens.dart';
import '../recording_presentation.dart';
import 'app_icons.dart';
import 'live_level_bars.dart';

/// Restrained breathing record dot for the live hero.
///
/// The pulse only runs while a take is actually live and the platform has
/// not asked for reduced motion; otherwise the dot renders static.
class _BreathingDot extends StatefulWidget {
  const _BreathingDot({
    required this.active,
    required this.color,
    required this.diameter,
  });

  final bool active;
  final Color color;
  final double diameter;

  @override
  State<_BreathingDot> createState() => _BreathingDotState();
}

class _BreathingDotState extends State<_BreathingDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  );
  late final Animation<double> _opacity = Tween<double>(
    begin: 0.5,
    end: 1.0,
  ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeInOut));
  late final Animation<double> _scale = Tween<double>(
    begin: 0.86,
    end: 1.12,
  ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeInOut));

  bool get _reduceMotion => MediaQuery.disableAnimationsOf(context);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnimation();
  }

  @override
  void didUpdateWidget(covariant _BreathingDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncAnimation();
  }

  void _syncAnimation() {
    if (widget.active && !_reduceMotion) {
      if (!_controller.isAnimating) {
        _controller.repeat(reverse: true);
      }
    } else {
      _controller.stop();
      _controller.value = 1;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dot = Container(
      key: const ValueKey('recording-detail-live-dot'),
      width: widget.diameter,
      height: widget.diameter,
      decoration: BoxDecoration(color: widget.color, shape: BoxShape.circle),
    );
    if (!widget.active || _reduceMotion) return dot;
    return FadeTransition(
      opacity: _opacity,
      child: ScaleTransition(scale: _scale, child: dot),
    );
  }
}

/// Live hero shown while an embedded detail pane owns a live take.
///
/// A leaf-only 1 Hz clock: the timer runs only while the controller reports a
/// non-null `activeTakeElapsed` (App-started takes), and each tick rebuilds
/// just this subtree without calling controller methods or `notifyListeners()`.
/// Device-button takes (null elapsed) show no clock but keep the live label.
class EmbeddedLiveHero extends StatefulWidget {
  const EmbeddedLiveHero({super.key, required this.recording});

  final RecordingViewData recording;

  @override
  State<EmbeddedLiveHero> createState() => _EmbeddedLiveHeroState();
}

class _EmbeddedLiveHeroState extends State<EmbeddedLiveHero>
    with WidgetsBindingObserver {
  Timer? _clock;
  late final MainWindowVisibility _windowVisibility;
  bool? _nativeVisible;
  bool _lifecycleVisible = true;

  static bool _isVisible(AppLifecycleState? state) {
    if (state == null) return true;
    return state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
  }

  bool get _windowVisible => _lifecycleVisible && _nativeVisible != false;

  @override
  void initState() {
    super.initState();
    _lifecycleVisible = _isVisible(WidgetsBinding.instance.lifecycleState);
    _windowVisibility = MainWindowVisibility.instance;
    _windowVisibility.attach();
    _nativeVisible = _windowVisibility.visibility.value;
    _windowVisibility.visibility.addListener(_onNativeVisibilityChanged);
    WidgetsBinding.instance.addObserver(this);
    unawaited(_readInitialVisibility());
  }

  Future<void> _readInitialVisibility() async {
    final value = await _windowVisibility.read();
    if (!mounted || value == null) return;
    _applyNativeVisibility(value);
  }

  void _onNativeVisibilityChanged() {
    _applyNativeVisibility(_windowVisibility.visibility.value);
  }

  void _applyNativeVisibility(bool? value) {
    if (!mounted) return;
    final wasVisible = _windowVisible;
    _nativeVisible = value;
    if (wasVisible != _windowVisible) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasVisible = _windowVisible;
    _lifecycleVisible = _isVisible(state);
    if (wasVisible != _windowVisible && mounted) setState(() {});
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _windowVisibility.visibility.removeListener(_onNativeVisibilityChanged);
    _windowVisibility.detach();
    _clock?.cancel();
    super.dispose();
  }

  void _syncClock(bool running) {
    if (running) {
      _clock ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else {
      _clock?.cancel();
      _clock = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final elapsed = c.activeTakeElapsed;
    // Both a hidden macOS window and an offstage workbench tab can leave
    // the subtree mounted. Do not keep the clock or PCM decoder awake.
    final visible = Visibility.of(context) && _windowVisible;
    _syncClock(elapsed != null && visible);
    final active = visible && c.recording && !c.recordingPaused;
    final colors = context.appColors;
    final scale = MediaQuery.textScalerOf(context).scale(13) / 13;
    final short = MediaQuery.sizeOf(context).height < 540;
    final compact = short || scale > 1.4;
    return Center(
      heightFactor: 1,
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          maxWidth: AppLayout.contentMaxWidth + 40,
        ),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            20,
            compact ? 8 : 18,
            20,
            compact ? 0 : 4,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Tooltip(
                message: widget.recording.title,
                child: Text(
                  widget.recording.title,
                  style: compact ? AppType.rowTitle : AppType.pageTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              SizedBox(height: compact ? 6 : 16),
              Container(
                key: const ValueKey('recording-detail-live-hero'),
                decoration: BoxDecoration(
                  color: colors.surface,
                  borderRadius: AppRadius.panelBorder,
                ),
                height: compact
                    ? (scale > 1.4 ? 144 : 124)
                    : AppLayout.liveHeroHeight,
                padding: compact
                    ? const EdgeInsets.symmetric(horizontal: 12, vertical: 8)
                    : const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final gap = compact ? 12.0 : 20.0;
                    final width = math.min(
                      constraints.maxWidth * .5,
                      170.0 + (scale - 1).clamp(0.0, 1.0) * 60,
                    );
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(
                          width: width,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              border: Border(
                                right: BorderSide(color: colors.border),
                              ),
                            ),
                            child: Padding(
                              padding: EdgeInsets.only(
                                right: gap,
                                top: 4,
                                bottom: 4,
                              ),
                              child: _console(c, active, elapsed),
                            ),
                          ),
                        ),
                        SizedBox(width: gap),
                        Expanded(child: _levels(c, active, compact, scale)),
                      ],
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // Keep the same eight positions while crossing the one-hour mark.
  String _timecode(Duration elapsed) {
    final value = formatRecordedDuration(elapsed);
    return elapsed.inHours < 1 ? '00:$value' : value.padLeft(8, '0');
  }

  Widget _console(RecorderController c, bool active, Duration? elapsed) {
    final l = context.l10n;
    final colors = context.appColors;
    final busy = c.phase == AppPhase.busy;
    final pause = c.recording;
    final stop = c.connected && (c.recording || c.recordingPaused);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            _BreathingDot(active: active, color: colors.record, diameter: 8),
            const SizedBox(width: 7),
            Expanded(
              child: Text(
                recordingTakeLabel(RecordingTakeState.live, l10n: l),
                style: AppType.rowTitle.copyWith(color: colors.textPrimary),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        Expanded(
          child: elapsed == null
              ? const SizedBox.shrink()
              : Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.topLeft,
                    child: Text(
                      _timecode(elapsed),
                      key: const ValueKey('recording-detail-live-timer'),
                      maxLines: 1,
                      softWrap: false,
                      style: AppType.timer.copyWith(color: colors.textPrimary),
                    ),
                  ),
                ),
        ),
        if (pause || stop)
          Row(
            children: [
              if (pause)
                IconButton(
                  key: const ValueKey('pause-recording'),
                  tooltip: l.detailPause,
                  icon: const AppIcon(AppGlyph.pause, size: 16),
                  onPressed: busy ? null : c.pauseRecord,
                  style: IconButton.styleFrom(
                    minimumSize: const Size.square(34),
                    maximumSize: const Size.square(34),
                    padding: EdgeInsets.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    backgroundColor: colors.accent,
                    foregroundColor: colors.onAccent,
                    disabledForegroundColor: colors.textMuted,
                    shape: const RoundedRectangleBorder(
                      borderRadius: AppRadius.controlBorder,
                    ),
                  ),
                ),
              if (pause && stop) const SizedBox(width: AppSpacing.sm),
              if (stop)
                Expanded(
                  child: Tooltip(
                    message: l.menuStopRecording,
                    excludeFromSemantics: true,
                    child: TextButton(
                      key: const ValueKey('stop-recording'),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 34),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        backgroundColor: colors.bgWindow,
                        foregroundColor: colors.stopAction,
                        textStyle: AppType.button,
                        shape: const RoundedRectangleBorder(
                          borderRadius: AppRadius.controlBorder,
                        ),
                      ),
                      onPressed: busy ? null : c.stopRecord,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const AppIcon(AppGlyph.stop, size: 13),
                          const SizedBox(width: 4),
                          Flexible(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(l.menuStopRecording, maxLines: 1),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
      ],
    );
  }

  Widget _levels(
    RecorderController c,
    bool active,
    bool compact,
    double scale,
  ) {
    final colors = context.appColors;
    final l = context.l10n;
    final meta = AppType.meta.copyWith(color: colors.textSecondary);
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth / scale;
        final full = !compact && width >= 214;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    l.detailInputLevel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppType.overline.copyWith(color: colors.textPrimary),
                  ),
                ),
                if (full) ...[
                  const SizedBox(width: AppSpacing.sm),
                  Flexible(
                    child: Align(
                      alignment: Alignment.centerRight,
                      heightFactor: 1,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: colors.surfaceRaised,
                          borderRadius: AppRadius.pillBorder,
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 3,
                          ),
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              l.detailInputFormat,
                              style: meta,
                              maxLines: 1,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
            if (compact)
              const SizedBox(height: 6)
            else
              Divider(height: 21, thickness: 1, color: colors.border),
            Expanded(
              child: LiveLevelChart(level: c.liveInputLevel, enabled: active),
            ),
            if (!compact || width >= 140) ...[
              const SizedBox(height: AppSpacing.sm),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      l.detailSecondsAgo(8),
                      style: meta,
                      maxLines: 1,
                    ),
                  ),
                  if (width > 175)
                    Expanded(
                      child: Text(
                        l.detailSecondsAgo(4),
                        textAlign: TextAlign.center,
                        style: meta,
                        maxLines: 1,
                      ),
                    ),
                  Expanded(
                    child: Text(
                      l.detailNow,
                      textAlign: TextAlign.end,
                      maxLines: 1,
                      style: AppType.metaAction.copyWith(
                        color: colors.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ],
        );
      },
    );
  }
}
