import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../audio/live_level_meter.dart';
import '../../theme/app_tokens.dart';

// The bars are always painted with the app palette (`context.appColors.waveOnHero` on
// the hero, `context.appColors.live` in the self-test dialog); re-export the palette
// so a caller that only builds bars does not need a second import.
export '../../theme/app_theme.dart' show AppColors;

/// The five 3×12 level bars of the live hero (visual spec §6.5 / §9.1).
///
/// A leaf driven only by the narrow [LiveLevel] notifier: it owns no
/// controller, no timer and no global notification. With no data it keeps the
/// historical static five-bar baseline (`AppOpacity.idleWave`, 35%), and with
/// Reduce Motion it *ignores* level data and stays static instead of animating
/// a 10 Hz meter (visual spec §9.1).
class LiveLevelBars extends StatelessWidget {
  const LiveLevelBars({
    super.key,
    required this.level,
    required this.activeColor,
    required this.idleColor,
    this.barWidth = 3,
    this.barHeight = 12,
    this.spacing = AppSpacing.xs,
  });

  /// Narrow level signal; the hero and the self-test dialog share it.
  final ValueListenable<LiveLevel> level;

  /// Colour of a lit bar (hero: `context.appColors.waveOnHero`; light dialogs:
  /// `context.appColors.live`).
  final Color activeColor;

  /// Colour of an unlit bar (35% white on the hero).
  final Color idleColor;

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
    if (MediaQuery.maybeOf(context)?.disableAnimations ?? false) {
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
