import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

/// A single 24-unit drawing grid for desktop toolbar and navigation glyphs.
enum AppGlyph {
  wave,
  home,
  mic,
  gear,
  headphones,
  search,
  list,
  share,
  more,
  clock,
  refresh,
  copy,
  check,
  play,
  pause,
  stop,
  back5,
  forward5,
  down,
  updown,
  tune,
  doc,
  volume,
  folder,
  record,
  speech,
  close,
}

class AppIcon extends StatelessWidget {
  const AppIcon(
    this.icon, {
    super.key,
    this.size = 18,
    this.color,
    this.semanticLabel,
  });

  final AppGlyph icon;
  final double size;
  final Color? color;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final theme = IconTheme.of(context);
    final base =
        color ?? theme.color ?? Theme.of(context).colorScheme.onSurface;
    final ink = base.withValues(alpha: base.a * (theme.opacity ?? 1));
    return Semantics(
      label: semanticLabel,
      child: SizedBox.square(
        dimension: size,
        child: Center(
          child: CustomPaint(
            size: Size.square(size),
            painter: _GlyphPainter(icon, ink),
          ),
        ),
      ),
    );
  }
}

class _GlyphPainter extends CustomPainter {
  _GlyphPainter(this.icon, this.color);
  final AppGlyph icon;
  final Color color;

  // Paths are only constructed once. The canvas applies the actual icon size.
  static final _paths = <AppGlyph, Path>{};

  static Path _path(AppGlyph icon) {
    final p = Path();
    void circle(double x, double y, double r) =>
        p.addOval(Rect.fromCircle(center: Offset(x, y), radius: r));
    void line(double x, double y, double x2, double y2) => p
      ..moveTo(x, y)
      ..lineTo(x2, y2);
    switch (icon) {
      case AppGlyph.wave:
        const heights = [2, 10, 18, 12, 6, 4];
        for (final (i, h) in heights.indexed) {
          final x = 2.0 + 4 * i;
          line(x, 12 - h / 2, x, 12 + h / 2);
        }
      case AppGlyph.home:
        p
          ..moveTo(3, 11)
          ..lineTo(12, 3)
          ..lineTo(21, 11)
          ..moveTo(5, 10)
          ..lineTo(5, 20)
          ..lineTo(10, 20)
          ..lineTo(10, 14)
          ..lineTo(14, 14)
          ..lineTo(14, 20)
          ..lineTo(19, 20)
          ..lineTo(19, 10);
      case AppGlyph.mic:
        p
          ..addRRect(
            RRect.fromRectAndRadius(
              const Rect.fromLTRB(9, 2, 15, 15),
              const Radius.circular(3),
            ),
          )
          ..moveTo(5, 10)
          ..lineTo(5, 12)
          ..arcToPoint(
            const Offset(19, 12),
            radius: const Radius.circular(7),
            clockwise: false,
          )
          ..lineTo(19, 10);
        line(12, 19, 12, 22);
        line(8, 22, 16, 22);
      case AppGlyph.gear:
        p
          ..moveTo(9.6, 3.8)
          ..lineTo(10.5, 2)
          ..lineTo(13.5, 2)
          ..lineTo(14.4, 3.8)
          ..lineTo(16.4, 4.7)
          ..lineTo(18.4, 4)
          ..lineTo(20.4, 6.1)
          ..lineTo(19.7, 8.1)
          ..lineTo(20.7, 10.2)
          ..lineTo(22.2, 11)
          ..lineTo(22.2, 13.4)
          ..lineTo(20.4, 14.4)
          ..lineTo(19.4, 16.4)
          ..lineTo(20.2, 18.4)
          ..lineTo(18.2, 20.4)
          ..lineTo(16.2, 19.7)
          ..lineTo(14.2, 20.6)
          ..lineTo(13.4, 22.3)
          ..lineTo(10.4, 22.3)
          ..lineTo(9.4, 20.5)
          ..lineTo(7.4, 19.6)
          ..lineTo(5.4, 20.3)
          ..lineTo(3.4, 18.3)
          ..lineTo(4.1, 16.3)
          ..lineTo(3.1, 14.3)
          ..lineTo(1.5, 13.4)
          ..lineTo(1.5, 10.6)
          ..lineTo(3.3, 9.7)
          ..lineTo(4.2, 7.7)
          ..lineTo(3.5, 5.7)
          ..lineTo(5.5, 3.7)
          ..lineTo(7.5, 4.5)
          ..close();
        circle(12, 12, 3.7);
      case AppGlyph.headphones:
        p
          ..moveTo(3, 17)
          ..lineTo(3, 12)
          ..arcToPoint(const Offset(21, 12), radius: const Radius.circular(9))
          ..lineTo(21, 17)
          ..moveTo(3, 14)
          ..lineTo(7, 14)
          ..lineTo(7, 20)
          ..lineTo(4, 20)
          ..lineTo(3, 18)
          ..close()
          ..moveTo(21, 14)
          ..lineTo(17, 14)
          ..lineTo(17, 20)
          ..lineTo(20, 20)
          ..lineTo(21, 18)
          ..close();
      case AppGlyph.search:
        circle(10, 10, 7);
        line(15, 15, 21, 21);
      case AppGlyph.list:
        for (final y in [6.0, 12.0, 18.0]) {
          line(3, y, 4, y);
          line(8, y, 21, y);
        }
      case AppGlyph.share:
        line(12, 14, 12, 2);
        p
          ..moveTo(8, 6)
          ..lineTo(12, 2)
          ..lineTo(16, 6)
          ..moveTo(8, 10)
          ..lineTo(4, 10)
          ..lineTo(4, 21)
          ..lineTo(20, 21)
          ..lineTo(20, 10)
          ..lineTo(16, 10);
      case AppGlyph.more:
        for (final x in [5.0, 12.0, 19.0]) {
          circle(x, 12, 2);
        }
      case AppGlyph.clock:
        circle(12, 12, 9);
        p
          ..moveTo(12, 6)
          ..lineTo(12, 12)
          ..lineTo(16, 14);
      case AppGlyph.refresh:
        p
          ..moveTo(20.5, 10)
          ..arcToPoint(
            const Offset(20, 16),
            radius: const Radius.circular(8.5),
            largeArc: true,
            clockwise: false,
          )
          ..moveTo(20.5, 4)
          ..lineTo(20.5, 10)
          ..lineTo(14.5, 10);
      case AppGlyph.copy:
        p
          ..moveTo(8, 7)
          ..lineTo(19, 7)
          ..quadraticBezierTo(21, 7, 21, 9)
          ..lineTo(21, 20)
          ..quadraticBezierTo(21, 22, 19, 22)
          ..lineTo(10, 22)
          ..quadraticBezierTo(8, 22, 8, 20)
          ..close()
          ..moveTo(4, 17)
          ..lineTo(3, 17)
          ..lineTo(3, 4)
          ..quadraticBezierTo(3, 2, 5, 2)
          ..lineTo(15, 2)
          ..lineTo(15, 3);
      case AppGlyph.check:
        p
          ..moveTo(4, 12)
          ..lineTo(9, 17)
          ..lineTo(20, 6);
      case AppGlyph.play:
        p
          ..moveTo(6, 3.8)
          ..quadraticBezierTo(6, 2, 7.8, 3)
          ..lineTo(21, 11)
          ..quadraticBezierTo(22.5, 12, 21, 13)
          ..lineTo(7.8, 21)
          ..quadraticBezierTo(6, 22, 6, 20)
          ..close();
      case AppGlyph.pause:
        p
          ..addRect(const Rect.fromLTWH(5, 4, 5, 16))
          ..addRect(const Rect.fromLTWH(14, 4, 5, 16));
      case AppGlyph.stop:
        p.addRRect(
          RRect.fromRectAndRadius(
            const Rect.fromLTWH(4, 4, 16, 16),
            const Radius.circular(2),
          ),
        );
      case AppGlyph.record:
        circle(12, 12, 11.25);
      case AppGlyph.back5:
      case AppGlyph.forward5:
        final back = icon == AppGlyph.back5;
        double x(double v) => back ? 24 - v : v;
        p
          ..moveTo(x(16), 1)
          ..lineTo(x(20), 5)
          ..lineTo(x(16), 9)
          ..moveTo(x(20), 5)
          ..lineTo(12, 5)
          ..arcToPoint(
            Offset(x(20.5), 14),
            radius: const Radius.circular(8.5),
            largeArc: true,
            clockwise: back,
          )
          ..moveTo(14, 10)
          ..lineTo(10.4, 10)
          ..lineTo(10, 13.2)
          ..cubicTo(15.5, 11.7, 15.5, 19.2, 9.8, 16.9);
      case AppGlyph.down:
        p
          ..moveTo(6, 9)
          ..lineTo(12, 15)
          ..lineTo(18, 9);
      case AppGlyph.updown:
        p
          ..moveTo(7, 9)
          ..lineTo(12, 4)
          ..lineTo(17, 9)
          ..moveTo(7, 15)
          ..lineTo(12, 20)
          ..lineTo(17, 15);
      case AppGlyph.tune:
        line(3, 7, 13.6, 7);
        line(18, 7, 21, 7);
        line(3, 17, 6, 17);
        line(10.4, 17, 21, 17);
        circle(15.8, 7, 2.2);
        circle(8.2, 17, 2.2);
      case AppGlyph.doc:
        p.addRect(const Rect.fromLTRB(5, 3, 19, 21));
        for (final y in [8.0, 12.0, 16.0]) {
          line(9, y, y == 16 ? 13 : 15, y);
        }
      case AppGlyph.volume:
        p
          ..moveTo(3, 9)
          ..lineTo(7, 9)
          ..lineTo(12, 5)
          ..lineTo(12, 19)
          ..lineTo(7, 15)
          ..lineTo(3, 15)
          ..close()
          ..moveTo(16, 8)
          ..quadraticBezierTo(19, 12, 16, 16)
          ..moveTo(19, 5)
          ..quadraticBezierTo(24, 12, 19, 19);
      case AppGlyph.folder:
        p
          ..moveTo(3, 5)
          ..lineTo(10, 5)
          ..lineTo(12, 8)
          ..lineTo(21, 8)
          ..lineTo(21, 20)
          ..lineTo(3, 20)
          ..close();
      case AppGlyph.speech:
        p
          ..moveTo(4, 4)
          ..lineTo(20, 4)
          ..lineTo(20, 17)
          ..lineTo(11, 17)
          ..lineTo(6, 21)
          ..lineTo(6, 17)
          ..lineTo(4, 17)
          ..close();
        line(8, 9, 16, 9);
        line(8, 12, 13, 12);
      case AppGlyph.close:
        line(6, 6, 18, 18);
        line(18, 6, 6, 18);
    }
    return p;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final extent = math.min(size.width, size.height);
    final fill = switch (icon) {
      AppGlyph.play ||
      AppGlyph.pause ||
      AppGlyph.stop ||
      AppGlyph.more ||
      AppGlyph.record => true,
      _ => false,
    };
    canvas.save();
    canvas.translate((size.width - extent) / 2, (size.height - extent) / 2);
    canvas.scale(extent / 24);
    canvas.drawPath(
      _paths.putIfAbsent(icon, () => _path(icon)),
      Paint()
        ..color = color
        ..style = fill ? PaintingStyle.fill : PaintingStyle.stroke
        ..strokeWidth = icon == AppGlyph.wave ? 2.25 : 1.8
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_GlyphPainter oldDelegate) =>
      icon != oldDelegate.icon || color != oldDelegate.color;
}
