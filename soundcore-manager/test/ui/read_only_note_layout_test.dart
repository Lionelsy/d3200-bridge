// Pure layout tests for the live hero's read-only note planner.
//
// `planReadOnlyNote` decides how the note fits the console slot it is given:
// first unscaled with up to three hint lines, then from 0.95 down to 0.40 of
// the ambient scale in 5 % steps with one to four hint lines (the first
// fitting 5 % step is refined upward in 0.5 % steps), and finally as a fitted
// layout wrapped to the hint's natural line count. The reference slot sizes
// below, apart from the synthetic slots of the line-count tests, are the
// console slots the live hero gives the note at the named viewports and text
// scales. The widget test font draws one em per glyph, which matches Chinese
// metrics and makes English wider than real fonts.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/widgets/embedded_live_hero.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

ReadOnlyNoteLayout _plan({
  required String title,
  required String hint,
  required double scale,
  required double maxWidth,
  required double maxHeight,
  required Locale locale,
}) {
  return planReadOnlyNote(
    title: title,
    hint: hint,
    titleStyle: AppType.metaAction,
    hintStyle: AppType.meta,
    textScaler: TextScaler.linear(scale),
    textDirection: TextDirection.ltr,
    maxWidth: maxWidth,
    maxHeight: maxHeight,
    locale: locale,
  );
}

double _paintedFontSize(ReadOnlyNoteLayout layout, double scale) =>
    TextScaler.linear(scale).scale(12) * layout.factor;

void main() {
  final zh = lookupAppLocalizations(const Locale('zh'));
  final en = lookupAppLocalizations(const Locale('en'));
  final zhTitle = zh.detailDeviceTakeTitle;
  final zhHint = zh.detailDeviceTakeHint;
  final enTitle = en.detailDeviceTakeTitle;
  final enHint = en.detailDeviceTakeHint;

  test('reference slots wrap or scale the Chinese note to fit', () {
    // 720x560 at 1.0x: the unscaled note takes the three-line limit.
    final wide = _plan(
      title: zhTitle,
      hint: zhHint,
      scale: 1.0,
      maxWidth: 150,
      maxHeight: 78,
      locale: const Locale('zh'),
    );
    expect(wide.factor, 1.0);
    expect(wide.lines, 3);
    expect(wide.fitted, isFalse);
    expect(_paintedFontSize(wide, 1.0), closeTo(12.0, 0.001));

    // 480x400 at 1.0x: one step down (refined to 0.965) lets the hint wrap
    // in two lines.
    final short = _plan(
      title: zhTitle,
      hint: zhHint,
      scale: 1.0,
      maxWidth: 158,
      maxHeight: 48,
      locale: const Locale('zh'),
    );
    expect(short.factor, 0.965);
    expect(short.lines, 2);
    expect(short.fitted, isFalse);
    expect(_paintedFontSize(short, 1.0), closeTo(11.58, 0.001));

    // 480x700 at 2.0x: the 48 pt slot holds two lines at 0.48 (11.52 pt).
    final tall = _plan(
      title: zhTitle,
      hint: zhHint,
      scale: 2.0,
      maxWidth: 196,
      maxHeight: 48,
      locale: const Locale('zh'),
    );
    expect(tall.factor, 0.48);
    expect(tall.lines, 2);
    expect(tall.fitted, isFalse);
    expect(_paintedFontSize(tall, 2.0), closeTo(11.52, 0.001));

    // 390x844 at 2.0x: the shortened control row leaves a 50 pt slot, so
    // two lines and the title fit at 0.515 (12.36 pt).
    final narrow = _plan(
      title: zhTitle,
      hint: zhHint,
      scale: 2.0,
      maxWidth: 151,
      maxHeight: 50,
      locale: const Locale('zh'),
    );
    expect(narrow.factor, 0.515);
    expect(narrow.lines, 2);
    expect(narrow.fitted, isFalse);
    expect(_paintedFontSize(narrow, 2.0), closeTo(12.36, 0.001));
  });

  test('a step is refined upward to the largest text the slot holds', () {
    // 480x400 at 1.3x: the 43 pt slot. Line heights round to whole pixels,
    // so at 0.65 the two-line note is 44 pt tall and does not fit; 0.60, the
    // next 5 % step, fits but leaves a 9.36 pt hint. The refinement finds
    // 0.645, the largest factor whose 13 pt lines fit (a 10.062 pt hint).
    final refined = _plan(
      title: zhTitle,
      hint: zhHint,
      scale: 1.3,
      maxWidth: 176,
      maxHeight: 43,
      locale: const Locale('zh'),
    );
    expect(refined.factor, 0.645);
    expect(refined.lines, 2);
    expect(refined.fitted, isFalse);
    expect(_paintedFontSize(refined, 1.3), closeTo(10.062, 0.001));

    // In a 40 pt slot the 13 pt lines of 0.645 no longer fit: the plan drops
    // to 0.60, the step whose 12 pt lines do.
    final tighter = _plan(
      title: zhTitle,
      hint: zhHint,
      scale: 1.3,
      maxWidth: 176,
      maxHeight: 40,
      locale: const Locale('zh'),
    );
    expect(tighter.factor, 0.6);
    expect(tighter.lines, 2);
    expect(tighter.fitted, isFalse);
  });

  test('a step down takes the line count the scaled hint wraps to', () {
    // Slots no real console gives (none is 100 pt wide or 34 pt tall), chosen
    // so that one, two and three hint lines each fit at a different step.
    // Line heights round to whole pixels.

    // 34 pt holds the title, the gap and one hint line: the hint stays on one
    // line at 0.83.
    final oneLine = _plan(
      title: zhTitle,
      hint: zhHint,
      scale: 1.0,
      maxWidth: 200,
      maxHeight: 34,
      locale: const Locale('zh'),
    );
    expect(oneLine.factor, 0.83);
    expect(oneLine.lines, 1);
    expect(oneLine.fitted, isFalse);

    // 100 pt: the first step that fits (0.655) wraps the hint to two lines.
    // One line would only fit at 0.40, which the search never reaches.
    final twoLines = _plan(
      title: zhTitle,
      hint: zhHint,
      scale: 1.0,
      maxWidth: 100,
      maxHeight: 34,
      locale: const Locale('zh'),
    );
    expect(twoLines.factor, 0.655);
    expect(twoLines.lines, 2);
    expect(twoLines.fitted, isFalse);

    // 50 pt holds three lines at 0.78.
    final threeLines = _plan(
      title: zhTitle,
      hint: zhHint,
      scale: 1.0,
      maxWidth: 100,
      maxHeight: 50,
      locale: const Locale('zh'),
    );
    expect(threeLines.factor, 0.78);
    expect(threeLines.lines, 3);
    expect(threeLines.fitted, isFalse);
  });

  test('a hint that ends with a line break fits unscaled on fewer lines', () {
    // TextPainter drops the empty last line of 'x\n' without reporting an
    // exceeded limit only when the line limit excludes it. With three lines
    // allowed that empty line is laid out and takes a line's height, so the
    // 18 pt slot holds the note only once the hint is limited to one line.
    // The unscaled pass therefore tries the smaller limits as well.
    final layout = _plan(
      title: 'T',
      hint: 'x\n',
      scale: 0.5,
      maxWidth: 40,
      maxHeight: 18,
      locale: const Locale('en'),
    );
    expect(layout.factor, 1.0);
    expect(layout.lines, 1);
    expect(layout.fitted, isFalse);
  });

  test('falls back to a fitted layout when no step down to 0.40 fits', () {
    final fitted = _plan(
      title: zhTitle,
      hint: zhHint,
      scale: 3.0,
      maxWidth: 218,
      maxHeight: 15,
      locale: const Locale('zh'),
    );
    expect(fitted.factor, 0.40);
    expect(fitted.lines, isNull);
    expect(fitted.fitted, isTrue);
  });

  test('English note at the same reference slots scales or fits', () {
    final wide = _plan(
      title: enTitle,
      hint: enHint,
      scale: 1.0,
      maxWidth: 150,
      maxHeight: 78,
      locale: const Locale('en'),
    );
    expect(wide.factor, 0.78);
    expect(wide.lines, 4);
    expect(wide.fitted, isFalse);

    final short = _plan(
      title: enTitle,
      hint: enHint,
      scale: 1.0,
      maxWidth: 158,
      maxHeight: 48,
      locale: const Locale('en'),
    );
    expect(short.factor, 0.655);
    expect(short.lines, 3);
    expect(short.fitted, isFalse);

    final tall = _plan(
      title: enTitle,
      hint: enHint,
      scale: 2.0,
      maxWidth: 196,
      maxHeight: 50,
      locale: const Locale('en'),
    );
    expect(tall.factor, 0.40);
    expect(tall.lines, isNull);
    expect(tall.fitted, isTrue);
  });
}
