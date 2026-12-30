import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../audio/live_level_meter.dart';
import '../../theme/app_tokens.dart';

// Re-export the palette for callers that only build bars.
export '../../theme/app_theme.dart' show AppColors;

/// Five instantaneous level bars for the self-test.
///
/// A leaf driven only by the narrow [LiveLevel] notifier: it owns no
/// controller, no timer and no global notification. With no data it keeps the
/// static five-bar baseline, and with
/// Reduce Motion it *ignores* level data and stays static instead of animating
/// a 10 Hz meter (visual spec §9.1).
class LiveLevelBars extends StatelessWidget {
  const LiveLevelBars({
    super.key,
    required this.level,
    required this.activeColor,
    required this.idleColor,
    this.enabled = true,
    this.barWidth = 3,
    this.barHeight = 12,
    this.spacing = AppSpacing.xs,
  });

  /// Narrow level signal; the hero and the self-test dialog share it.
  final ValueListenable<LiveLevel> level;

  /// Colour of a lit bar.
  final Color activeColor;

  /// Colour of an unlit bar.
  final Color idleColor;

  final bool enabled;
  final double barWidth;
  final double barHeight;
  final double spacing;

  static const int _barCount = 5;

  // 100 ms linear is the documented level animation (visual spec §9.1). The
  // shared AppMotion tokens only carry 80/120/160 ms, so this stays a local
  // constant instead of a new token.
  static const Duration _duration = Duration(milliseconds: 100);

  @override
  Widget build(BuildContext context) {
    if (!enabled || MediaQuery.disableAnimationsOf(context)) {
      // Reduce Motion: keep the static baseline and do not even subscribe to
      // the level signal.
      return _row(LiveLevel.silent);
    }
    return ValueListenableBuilder<LiveLevel>(
      valueListenable: level,
      builder: (context, value, _) => _row(value),
    );
  }

  Widget _row(LiveLevel value) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < _barCount; i++) ...[
          if (i > 0) SizedBox(width: spacing),
          AnimatedContainer(
            key: ValueKey('live-level-bar-$i'),
            duration: _duration,
            curve: Curves.linear,
            width: barWidth,
            height: barHeight,
            color: i < value.litBars ? activeColor : idleColor,
          ),
        ],
      ],
    );
  }
}

/// The last eight seconds of complete 100 ms RMS windows, oldest first.
/// Only the plot listens to this ring; no PCM, timers or page rebuilds.
class LiveLevelHistory extends ChangeNotifier {
  static const windowsPerSecond = 10;
  static const seconds = 8;
  static const length = windowsPerSecond * seconds;

  final _windows = List<double>.filled(length, LiveLevel.floorDb);
  int _oldest = 0;

  double rmsDbAt(int index) => _windows[(_oldest + index) % length];

  void push(LiveLevel level) {
    if (level.hasSamples) {
      _windows[_oldest] = level.rmsDb;
      _oldest = (_oldest + 1) % length;
    } else {
      _windows.fillRange(0, length, LiveLevel.floorDb);
      _oldest = 0;
    }
    notifyListeners();
  }
}

/// Keeps the 10 Hz signal attached only when the plot is visible and motion
/// is allowed. A take switch or a hidden interval starts a fresh history.
class LiveLevelChart extends StatefulWidget {
  const LiveLevelChart({super.key, required this.level, required this.enabled});

  final ValueListenable<LiveLevel> level;
  final bool enabled;

  @override
  State<LiveLevelChart> createState() => _LiveLevelChartState();
}

class _LiveLevelChartState extends State<LiveLevelChart> {
  final _history = LiveLevelHistory();
  ValueListenable<LiveLevel>? _source;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(LiveLevelChart oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync() {
    final listen = widget.enabled && !MediaQuery.disableAnimationsOf(context);
    final source = listen ? widget.level : null;
    if (_source == source) return;
    _source?.removeListener(_sample);
    _history.push(LiveLevel.silent);
    _source = source;
    _source?.addListener(_sample);
  }

  void _sample() => _history.push(_source!.value);

  @override
  void dispose() {
    _source?.removeListener(_sample);
    _history.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: CustomPaint(
        key: const ValueKey('live-level-history'),
        painter: LiveLevelPainter(_history, context.appColors.accent),
        size: Size.infinite,
      ),
    );
  }
}

class LiveLevelPainter extends CustomPainter {
  LiveLevelPainter(this.history, this.color) : super(repaint: history);

  final LiveLevelHistory history;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    // Adapt the bar count to the available width, always using a whole
    // number per second. Each bar preserves the loudest RMS window it spans.
    const seconds = LiveLevelHistory.seconds;
    const hz = LiveLevelHistory.windowsPerSecond;
    final perSecond = (size.width / (4 * seconds)).floor().clamp(1, 6);
    final count = seconds * perSecond;
    final slot = size.width / count;
    final maxWidth = math.min(7.0, math.min(slot * .70, size.height));
    final past = color.withValues(alpha: .42);
    final paint = Paint();
    for (int i = 0; i < count; i++) {
      double db = LiveLevel.floorDb;
      final end = (i + 1) * hz ~/ perSecond;
      for (int j = i * hz ~/ perSecond; j < end; j++) {
        db = math.max(db, history.rmsDbAt(j));
      }
      // The display range is -60 .. 0 dBFS. Silence draws a baseline dot.
      final level = ((db + 60) / 60).clamp(0.0, 1.0);
      final width = level == 0 ? math.min(3.0, maxWidth) : maxWidth;
      final radius = Radius.circular(width / 2);
      final height = width + level * (size.height - width);
      final x = (i + .5) * slot - width / 2;
      final rect = Rect.fromLTWH(x, size.height - height, width, height);
      paint.color = i < count - perSecond ? past : color;
      canvas.drawRRect(RRect.fromRectAndRadius(rect, radius), paint);
    }
  }

  @override
  bool shouldRepaint(LiveLevelPainter oldDelegate) =>
      history != oldDelegate.history || color != oldDelegate.color;
}
