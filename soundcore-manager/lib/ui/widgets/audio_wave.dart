import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

/// Decorative recording identity, never an input level or decoded waveform.
/// Stable across rebuilds and sessions without opening files on the UI thread.
class AudioEnvelope {
  AudioEnvelope(String identity, {int durationMs = 0, int count = 128})
    : heights = _samples(identity, durationMs, count);

  final List<double> heights;

  static List<double> _samples(String identity, int durationMs, int count) {
    var seed = durationMs;
    for (final unit in identity.codeUnits) {
      seed = (seed * 31 + unit) & 0x7fffffff;
    }
    final phase = (seed % 997) * math.pi / 997;
    return List.generate(count, (i) {
      final t = i / count;
      // A short badge needs a wider range than the playback timeline.
      if (count == 10) {
        final peak = math.sin(i * 2.8 + phase * 12 + i * i * .29).abs();
        return .12 + .82 * (.4 + .6 * math.sin(t * math.pi)) * peak;
      }
      final envelope =
          (.6 * math.sin(t * 18 + phase) +
                  .23 * math.sin(t * 41 - phase) +
                  .16 * math.sin(t * 92 + phase))
              .abs();
      final grain = .44 + .56 * math.sin(i * 137.81 + phase).abs();
      return .08 + .92 * math.sqrt(envelope) * grain;
    }, growable: false);
  }
}

/// Shared painter for the 10-bar badge and the playback timeline.
class AudioWavePainter extends CustomPainter {
  const AudioWavePainter(
    this.envelope, {
    required this.idle,
    this.played,
    this.progress = 0,
    this.rtl = false,
  });
  final AudioEnvelope envelope;
  final Color idle;
  final Color? played;
  final double progress;
  final bool rtl;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final samples = envelope.heights;
    final badge = samples.length == 10;
    final count = badge ? 10 : (size.width / 4).round().clamp(96, 128);
    final slot = size.width / count;
    final width = math.min(slot * .7, badge ? 1.65 : 2.5);
    final radius = Radius.circular(width / 2);
    final paint = Paint();
    for (var i = 0; i < count; i++) {
      final t = (i + .5) / count;
      final height = math.max(
        width,
        samples[(t * samples.length).floor()] * size.height,
      );
      paint.color = t <= progress ? played ?? idle : idle;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(
            center: Offset((rtl ? 1 - t : t) * size.width, size.height / 2),
            width: width,
            height: height,
          ),
          radius,
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(AudioWavePainter oldDelegate) =>
      oldDelegate.envelope != envelope ||
      oldDelegate.idle != idle ||
      oldDelegate.played != played ||
      oldDelegate.progress != progress ||
      oldDelegate.rtl != rtl;
}
