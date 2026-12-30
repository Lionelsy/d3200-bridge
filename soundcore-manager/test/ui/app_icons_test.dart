import 'package:anker_recorder/ui/widgets/app_icons.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('desktop glyphs use a shared 24-unit grid and rounded strokes', (
    tester,
  ) async {
    for (final glyph in AppGlyph.values) {
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: IconTheme(
              data: const IconThemeData(color: Colors.blue, opacity: .5),
              child: AppIcon(glyph, size: 24, semanticLabel: glyph.name),
            ),
          ),
        ),
      );
      expect(find.bySemanticsLabel(glyph.name), findsOneWidget);
      final image = find.descendant(
        of: find.byType(AppIcon),
        matching: find.byType(CustomPaint),
      );
      expect(tester.getSize(image), const Size.square(24));
      final canvas = TestRecordingCanvas();
      tester
          .widget<CustomPaint>(image)
          .painter!
          .paint(canvas, const Size.square(24));
      final args = canvas.invocations
          .singleWhere((c) => c.invocation.memberName == #drawPath)
          .invocation
          .positionalArguments;
      // Path.getBounds includes the off-curve control points of arcs.
      // Check the drawn centerline, including the clearance for its stroke.
      final contours = (args[0] as Path).computeMetrics().toList();
      expect(contours, isNotEmpty, reason: glyph.name);
      final paint = args[1] as Paint;
      final grid = const Rect.fromLTWH(
        0,
        0,
        24,
        24,
      ).deflate(paint.style == PaintingStyle.fill ? 0 : paint.strokeWidth / 2);
      for (final contour in contours) {
        for (int sample = 0; sample <= 32; sample++) {
          final point = contour
              .getTangentForOffset(contour.length * sample / 32)!
              .position;
          expect(grid.contains(point), isTrue, reason: '$glyph at $point');
        }
      }
      expect(
        paint.color.toARGB32(),
        Colors.blue.withValues(alpha: .5).toARGB32(),
      );
      const solid = {
        AppGlyph.more,
        AppGlyph.play,
        AppGlyph.pause,
        AppGlyph.stop,
        AppGlyph.record,
      };
      expect(
        paint.style,
        solid.contains(glyph) ? PaintingStyle.fill : PaintingStyle.stroke,
      );
      expect(
        paint.strokeWidth,
        closeTo(glyph == AppGlyph.wave ? 2.25 : 1.8, .0001),
      );
      expect(paint.strokeCap, StrokeCap.round);
      expect(paint.strokeJoin, StrokeJoin.round);
    }
  });
}
