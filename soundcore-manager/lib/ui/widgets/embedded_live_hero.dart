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
    final readOnly = c.activeTakeReadOnly;
    final reason = takeReadOnlyReason(c, l);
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
          child: elapsed != null
              ? Padding(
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
                )
              : readOnly
              ? _TakeReadOnlyNote(
                  title: takeReadOnlyTitle(c, l),
                  hint: l.detailDeviceTakeHint,
                )
              : const SizedBox.shrink(),
        ),
        if (pause || stop)
          Row(
            children: [
              if (pause)
                IconButton(
                  key: const ValueKey('pause-recording'),
                  tooltip: reason ?? l.detailPause,
                  icon: const AppIcon(AppGlyph.pause, size: 16),
                  onPressed: (busy || readOnly) ? null : c.pauseRecord,
                  style: IconButton.styleFrom(
                    minimumSize: const Size.square(34),
                    maximumSize: const Size.square(34),
                    padding: EdgeInsets.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    backgroundColor: colors.accent,
                    foregroundColor: colors.onAccent,
                    disabledForegroundColor: colors.textMuted,
                    disabledBackgroundColor: colors.surfaceAlt,
                    shape: const RoundedRectangleBorder(
                      borderRadius: AppRadius.controlBorder,
                    ),
                  ),
                ),
              if (pause && stop) const SizedBox(width: AppSpacing.sm),
              if (stop)
                Expanded(
                  child: Tooltip(
                    message: reason ?? l.menuStopRecording,
                    // The read-only reason explains the disabled button, so it
                    // must reach assistive tech; the plain action name only
                    // repeats the visible label and stays excluded.
                    excludeFromSemantics: reason == null,
                    child: TextButton(
                      key: const ValueKey('stop-recording'),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 34),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        backgroundColor: colors.bgWindow,
                        foregroundColor: colors.stopAction,
                        disabledForegroundColor: colors.textMuted,
                        textStyle: AppType.button,
                        shape: const RoundedRectangleBorder(
                          borderRadius: AppRadius.controlBorder,
                        ),
                      ),
                      onPressed: (busy || readOnly) ? null : c.stopRecord,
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

/// Layout of the read-only note in the live hero (see [planReadOnlyNote]).
@immutable
class ReadOnlyNoteLayout {
  const ReadOnlyNoteLayout({
    required this.factor,
    required this.lines,
    required this.fitted,
  });

  /// Part of the ambient text scale the note is laid out at (1 = unscaled).
  final double factor;

  /// Hint line limit; null wraps the hint to its natural line count.
  final int? lines;

  /// Whether the laid-out note is additionally scaled down as a whole.
  final bool fitted;
}

/// Scales by [factor] on top of the ambient [base] scaler.
class _NoteTextScaler extends TextScaler {
  const _NoteTextScaler(this.base, this.factor);

  final TextScaler base;
  final double factor;

  @override
  double scale(double fontSize) => base.scale(fontSize) * factor;

  @override
  // The deprecated estimate is still part of the TextScaler API this adapter
  // forwards.
  // ignore: deprecated_member_use
  double get textScaleFactor => base.textScaleFactor * factor;

  @override
  bool operator ==(Object other) =>
      other is _NoteTextScaler && other.base == base && other.factor == factor;

  @override
  int get hashCode => Object.hash(base, factor);
}

/// The style a note [Text] widget paints with.
///
/// [style] is already merged onto the ambient [DefaultTextStyle]. A [Text]
/// then merges the system bold-text setting and any platform text-spacing
/// overrides onto it; each override replaces that metric of the style rather
/// than multiplying it.
TextStyle _resolveReadOnlyNoteStyle(
  TextStyle style, {
  required bool boldText,
  required double? lineHeightScaleFactor,
  required double? letterSpacing,
  required double? wordSpacing,
}) {
  var resolved = style;
  if (boldText) {
    resolved = resolved.merge(const TextStyle(fontWeight: FontWeight.bold));
  }
  if (lineHeightScaleFactor != null ||
      letterSpacing != null ||
      wordSpacing != null) {
    resolved = resolved.merge(
      TextStyle(
        height: lineHeightScaleFactor,
        letterSpacing: letterSpacing,
        wordSpacing: wordSpacing,
      ),
    );
  }
  return resolved;
}

/// How often [planReadOnlyNote] has measured in this process. Tests use it to
/// pin that a rebuild whose inputs did not change does not measure again.
@visibleForTesting
var debugReadOnlyNotePlanCalls = 0;

/// Chooses how the read-only note fits a slot of [maxWidth] × [maxHeight].
///
/// The note is measured with the same inputs its [Text] widgets paint with:
/// [titleStyle] and [hintStyle] are the styles the widgets resolve to after
/// the ambient [DefaultTextStyle], the system bold-text setting and the
/// platform text-spacing overrides (line-height scale, letter spacing, word
/// spacing) are applied, together with the scaler, locale, direction and
/// height behavior they receive:
///
/// 1. Unscaled, the title stays on one line and the hint takes the largest of
///    three, two or one lines such that neither paragraph exceeds its line
///    limit and the title, the 2 pt gap and the hint fit the slot height.
/// 2. Otherwise the note is laid out at 0.95, 0.90, … [minFactor] of the
///    ambient scale and wrapped again at every step; the first step whose
///    hint fits in one, two, three or four lines together with the title
///    wins. That step is then refined upward in tenth-steps of [step], so
///    the note keeps the largest text the slot holds (line heights round to
///    whole pixels, which can leave most of a step unused).
/// 3. If nothing fits down to [minFactor], the plan is fitted: the note is
///    laid out at [minFactor] with the hint's natural line count and scaled
///    down as a whole.
@visibleForTesting
ReadOnlyNoteLayout planReadOnlyNote({
  required String title,
  required String hint,
  required TextStyle titleStyle,
  required TextStyle hintStyle,
  required TextScaler textScaler,
  required TextDirection textDirection,
  required double maxWidth,
  required double maxHeight,
  Locale? locale,
  TextHeightBehavior? textHeightBehavior,
  double step = 0.05,
  double minFactor = 0.40,
}) {
  debugReadOnlyNotePlanCalls++;
  const gap = 2.0;
  // RenderParagraph maps TextOverflow.ellipsis to this ellipsis string.
  const ellipsis = '\u2026';
  bool fits(double factor, int lines) {
    final scaler = _NoteTextScaler(textScaler, factor);
    final titlePainter = TextPainter(
      text: TextSpan(text: title, style: titleStyle),
      textScaler: scaler,
      textDirection: textDirection,
      locale: locale,
      textHeightBehavior: textHeightBehavior,
      maxLines: 1,
      ellipsis: ellipsis,
    )..layout(maxWidth: maxWidth);
    final hintPainter = TextPainter(
      text: TextSpan(text: hint, style: hintStyle),
      textScaler: scaler,
      textDirection: textDirection,
      locale: locale,
      textHeightBehavior: textHeightBehavior,
      maxLines: lines,
      ellipsis: ellipsis,
    )..layout(maxWidth: maxWidth);
    final ok =
        !titlePainter.didExceedMaxLines &&
        !hintPainter.didExceedMaxLines &&
        titlePainter.height + gap + hintPainter.height <= maxHeight + 0.01;
    titlePainter.dispose();
    hintPainter.dispose();
    return ok;
  }

  // The smaller limits are not redundant. For a hint that ends with a line
  // break, TextPainter drops the empty last line without reporting an
  // exceeded limit only when the limit excludes it; a limit that allows it
  // lays the empty line out, so it takes a line's height. Such a hint can
  // fit unscaled on fewer lines than three.
  for (final lines in const [3, 2, 1]) {
    if (fits(1, lines)) {
      return ReadOnlyNoteLayout(factor: 1, lines: lines, fitted: false);
    }
  }
  // Factors are kept in thousandths so every step is an exact value.
  int? fittingLines(int factorMilli) {
    for (final lines in const [1, 2, 3, 4]) {
      if (fits(factorMilli / 1000, lines)) return lines;
    }
    return null;
  }

  final stepMilli = (step * 1000).round();
  final minMilli = (minFactor * 1000).round();
  final fine = math.max(1, stepMilli ~/ 10);
  ReadOnlyNoteLayout refined(int milli, int lines) {
    var bestMilli = milli;
    var bestLines = lines;
    for (var extra = fine; extra < stepMilli; extra += fine) {
      final fitting = fittingLines(milli + extra);
      if (fitting == null) break;
      bestMilli = milli + extra;
      bestLines = fitting;
    }
    return ReadOnlyNoteLayout(
      factor: bestMilli / 1000,
      lines: bestLines,
      fitted: false,
    );
  }

  for (var milli = 1000 - stepMilli; milli >= minMilli; milli -= stepMilli) {
    final fitting = fittingLines(milli);
    if (fitting != null) return refined(milli, fitting);
  }
  return ReadOnlyNoteLayout(factor: minFactor, lines: null, fitted: true);
}

/// Read-only take note shown in the live hero where the elapsed timer sits.
///
/// The title stays on one line and the hint is never cut: the plan measures
/// the slot and either wraps the hint into it or scales the note down until
/// the whole sentence fits. The plan is memoized on the inputs it measures —
/// the text, the scaler, the slot, the locale and direction, the resolved
/// styles the [Text] widgets paint with (ambient style, system bold-text
/// setting and platform text-spacing overrides included) and the text height
/// behavior — so a rebuild that leaves them unchanged does not measure again
/// and a change to any of them does. Equal note scalers keep the paragraphs
/// from being laid out again.
class _TakeReadOnlyNote extends StatefulWidget {
  const _TakeReadOnlyNote({required this.title, required this.hint});

  final String title;
  final String hint;

  @override
  State<_TakeReadOnlyNote> createState() => _TakeReadOnlyNoteState();
}

class _TakeReadOnlyNoteState extends State<_TakeReadOnlyNote> {
  static const double _gap = 2;

  Object? _planKey;
  ReadOnlyNoteLayout? _plan;
  double _fittedWidth = 0;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final scaler = MediaQuery.textScalerOf(context);
    final locale = Localizations.maybeLocaleOf(context);
    final textDirection = Directionality.of(context);
    final defaultTextStyle = DefaultTextStyle.of(context);
    // Text uses the ambient style's behavior first and the default widget
    // second.
    final textHeightBehavior =
        defaultTextStyle.textHeightBehavior ??
        DefaultTextHeightBehavior.maybeOf(context);
    final boldText = MediaQuery.boldTextOf(context);
    final lineHeightScaleFactor =
        MediaQuery.maybeLineHeightScaleFactorOverrideOf(context);
    final letterSpacing = MediaQuery.maybeLetterSpacingOverrideOf(context);
    final wordSpacing = MediaQuery.maybeWordSpacingOverrideOf(context);
    final titleStyle = defaultTextStyle.style.merge(
      AppType.metaAction.copyWith(color: colors.textPrimary),
    );
    final hintStyle = defaultTextStyle.style.merge(
      AppType.meta.copyWith(color: colors.textSecondary),
    );
    // The styles the Text widgets paint with; the planner measures with them.
    final paintedTitleStyle = _resolveReadOnlyNoteStyle(
      titleStyle,
      boldText: boldText,
      lineHeightScaleFactor: lineHeightScaleFactor,
      letterSpacing: letterSpacing,
      wordSpacing: wordSpacing,
    );
    final paintedHintStyle = _resolveReadOnlyNoteStyle(
      hintStyle,
      boldText: boldText,
      lineHeightScaleFactor: lineHeightScaleFactor,
      letterSpacing: letterSpacing,
      wordSpacing: wordSpacing,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final key = (
          widget.title,
          widget.hint,
          scaler,
          constraints.maxWidth,
          constraints.maxHeight,
          locale,
          textDirection,
          paintedTitleStyle,
          paintedHintStyle,
          textHeightBehavior,
        );
        if (_plan == null || key != _planKey) {
          _planKey = key;
          final plan = planReadOnlyNote(
            title: widget.title,
            hint: widget.hint,
            titleStyle: paintedTitleStyle,
            hintStyle: paintedHintStyle,
            textScaler: scaler,
            textDirection: textDirection,
            maxWidth: constraints.maxWidth,
            maxHeight: constraints.maxHeight,
            locale: locale,
            textHeightBehavior: textHeightBehavior,
          );
          _plan = plan;
          _fittedWidth = constraints.maxWidth;
          if (plan.fitted) {
            // Keep the title on its single line in the fallback: a title
            // wider than the slot at the fallback scale widens the block so
            // the fitted box shrinks it instead of ellipsizing it.
            final titlePainter = TextPainter(
              text: TextSpan(text: widget.title, style: paintedTitleStyle),
              textScaler: _NoteTextScaler(scaler, plan.factor),
              textDirection: textDirection,
              locale: locale,
              textHeightBehavior: textHeightBehavior,
              maxLines: 1,
            )..layout();
            _fittedWidth = math.max(
              _fittedWidth,
              titlePainter.width.ceilToDouble(),
            );
            titlePainter.dispose();
          }
        }
        final plan = _plan!;
        final noteScaler = _NoteTextScaler(scaler, plan.factor);
        final column = Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.title,
              key: const ValueKey('recording-detail-live-note-title'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textScaler: noteScaler,
              style: titleStyle,
            ),
            const SizedBox(height: _gap),
            Text(
              widget.hint,
              key: const ValueKey('recording-detail-live-note-hint'),
              maxLines: plan.lines,
              // With no line limit the hint wraps to its natural line count
              // and the fitted box scales the block; an ellipsis overflow
              // would cut the sentence to one line instead.
              overflow: plan.lines == null
                  ? TextOverflow.visible
                  : TextOverflow.ellipsis,
              textScaler: noteScaler,
              style: hintStyle,
            ),
          ],
        );
        if (!plan.fitted) return column;
        return FittedBox(
          key: const ValueKey('recording-detail-live-note-fitted'),
          fit: BoxFit.scaleDown,
          alignment: Alignment.topLeft,
          child: SizedBox(width: _fittedWidth, child: column),
        );
      },
    );
  }
}
