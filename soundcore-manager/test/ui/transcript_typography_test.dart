import 'dart:ui' as ui;

import 'package:anker_recorder/state/recording.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  final segments = [
    TranscriptSegment(startMs: 3599000, endMs: 3600000, text: 'Part A'),
    TranscriptSegment(startMs: 3930000, endMs: 3935000, text: 'Part B'),
  ];
  for (final (mode, theme, colors) in [
    ('light', AppTheme.light, AppThemeColors.light),
    ('dark', AppTheme.dark, AppThemeColors.dark),
  ]) {
    for (final scale in [1.0, 2.0]) {
      testWidgets(
        '$mode at ${scale}x aligns timestamps and paints reading states',
        (tester) async {
          final position = ValueNotifier(const Duration(seconds: 3599));
          addTearDown(position.dispose);
          Future<void> show(RecordingTextReader reader) async {
            await tester.pumpWidget(
              MaterialApp(
                theme: theme,
                home: Scaffold(
                  body: MediaQuery(
                    data: MediaQueryData(textScaler: TextScaler.linear(scale)),
                    child: SizedBox(width: 480, child: reader),
                  ),
                ),
              ),
            );
            await tester.pumpAndSettle();
          }

          RenderParagraph paragraph(String text) => tester.renderObject(
            find.descendant(
              of: find.text(text),
              matching: find.byType(RichText),
            ),
          );
          TextStyle ink(String text) => paragraph(text).text.style!;
          void checkBody(String text) {
            final style = ink(text);
            expect(style.fontSize, 16);
            expect(style.height, 26 / 16);
            expect(style.fontWeight, FontWeight.w400);
            expect(style.color, colors.textBody);
          }

          Finder row(int i) => find.byKey(ValueKey('transcript-segment-$i'));
          Color? background(int i) =>
              (tester.widget<Container>(row(i)).decoration as BoxDecoration?)
                  ?.color;
          final stamps = ['59:59', '1:05:30'];
          await show(
            RecordingTextReader(
              text: 'Part A\nPart B',
              live: false,
              segments: segments,
              playbackPosition: position,
              onSegmentTap: (segment) =>
                  position.value = Duration(milliseconds: segment.startMs),
            ),
          );
          checkBody('Part A');
          checkBody('Part B');
          expect(background(0), colors.readingHighlight);
          expect(background(1), isNull);
          expect(ink(stamps.first).color, colors.accent);
          expect(ink(stamps.last).color, colors.textSecondary);
          for (final (i, stamp) in stamps.indexed) {
            final target = find.byKey(
              ValueKey('transcript-segment-timestamp-$i'),
            );
            final button = tester.widget<TextButton>(target);
            expect(
              button.style!.backgroundColor!.resolve({}),
              Colors.transparent,
            );
            expect(tester.getSize(target).width, greaterThanOrEqualTo(64));
            expect(
              ink(stamp).fontFeatures,
              contains(const ui.FontFeature.tabularFigures()),
            );
            expect(ink(stamp).fontSize, 12);
            expect(paragraph(stamp).maxLines, 1);
            expect(paragraph(stamp).didExceedMaxLines, isFalse);
          }
          expect(
            tester.getTopLeft(find.text(stamps.first)).dx -
                tester.getTopLeft(row(0)).dx,
            AppSpacing.sm,
          );
          final left = tester.getTopLeft(find.text('Part A')).dx;
          expect(tester.getTopLeft(find.text('Part B')).dx, left);
          expect(
            tester.getTopLeft(row(1)).dy - tester.getBottomLeft(row(0)).dy,
            8,
          );
          final mouse = await tester.createGesture(
            kind: ui.PointerDeviceKind.mouse,
          );
          await mouse.addPointer();
          await mouse.moveTo(tester.getCenter(find.text('Part B')));
          await tester.pumpAndSettle();
          expect(ink(stamps.last).color, colors.accent);
          expect(tester.getTopLeft(find.text('Part B')).dx, left);
          await mouse.removePointer();
          await tester.pumpAndSettle();
          expect(ink(stamps.last).color, colors.textSecondary);
          await tester.tap(find.text(stamps.last));
          await tester.pumpAndSettle();
          expect(background(0), isNull);
          expect(background(1), colors.readingHighlight);
          expect(ink(stamps.last).color, colors.accent);

          await show(
            const RecordingTextReader(
              text: '',
              live: true,
              liveDraftText: 'Draft',
            ),
          );
          checkBody('Draft');
          expect(ink('Draft').fontStyle, FontStyle.italic);
          await show(const RecordingTextReader(text: 'Plain', live: false));
          checkBody('Plain');
          expect(tester.takeException(), isNull);
        },
      );
    }
  }
}
