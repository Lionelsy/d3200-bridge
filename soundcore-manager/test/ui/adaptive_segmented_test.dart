import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/widgets/adaptive_segmented.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _control = ValueKey('segmented-control');
const _labels = ['Off', 'Local', 'Cloud'];
const _width = 641.0; // A non-integral slot in a three-way control.

Future<void> _pump(
  WidgetTester tester, {
  SegmentWidth mode = SegmentWidth.fit,
  List<String> labels = _labels,
  double width = _width,
  double scale = 1,
  bool dark = false,
  bool reduceMotion = false,
  int? disabled,
}) async {
  var active = 0;
  await tester.pumpWidget(
    MaterialApp(
      theme: dark ? AppTheme.dark : AppTheme.light,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          devicePixelRatio: 2,
          textScaler: TextScaler.linear(scale),
          disableAnimations: reduceMotion,
        ),
        child: child!,
      ),
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: width,
            child: StatefulBuilder(
              builder: (context, setState) => AdaptiveSegmented<int>(
                controlKey: _control,
                widthMode: mode,
                segments: [
                  for (var i = 0; i < labels.length; i++)
                    ButtonSegment(
                      value: i,
                      label: Text(labels[i]),
                      enabled: disabled != i,
                    ),
                ],
                selected: {active},
                onSelectionChanged: (value) =>
                    setState(() => active = value.single),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _decoration(Color color) => find.byWidgetPredicate(
  (widget) =>
      widget is DecoratedBox &&
      widget.decoration is BoxDecoration &&
      (widget.decoration as BoxDecoration).color == color,
);

BoxDecoration _box(WidgetTester tester, Color color) =>
    tester.widget<DecoratedBox>(_decoration(color)).decoration as BoxDecoration;

int _selection(WidgetTester tester) =>
    tester.widget<SegmentedButton<int>>(find.byKey(_control)).selected.single;

void main() {
  for (final mode in SegmentWidth.values) {
    for (final dark in [false, true]) {
      testWidgets(
        '$mode, dark=$dark: thumb, glyphs and hit boxes share slots',
        (tester) async {
          final colors = dark ? AppThemeColors.dark : AppThemeColors.light;
          await _pump(tester, mode: mode, dark: dark);
          final track = tester.getRect(_decoration(colors.segmentTrack));
          final parent = tester.getRect(find.byType(AdaptiveSegmented<int>));
          final thumb = _decoration(colors.segmentThumb);
          final buttons = find.descendant(
            of: find.byKey(_control),
            matching: find.byType(TextButton),
          );
          expect(buttons, findsNWidgets(_labels.length));
          expect(track.height, 36);
          expect(track.left, parent.left);
          expect(
            track.width,
            mode == SegmentWidth.fill ? _width : lessThan(_width),
          );
          final slot = (track.width - 4) / _labels.length;
          if (mode == SegmentWidth.fit) {
            expect(
              slot,
              closeTo(tester.getSize(find.text('Local')).width + 24, 1),
            );
          }

          final trackStyle = _box(tester, colors.segmentTrack);
          final thumbStyle = _box(tester, colors.segmentThumb);
          expect((thumbStyle.border! as Border).top.width, dark ? .75 : .5);
          expect(trackStyle.borderRadius, BorderRadius.circular(8));
          expect(thumbStyle.borderRadius, BorderRadius.circular(6));
          expect(
            thumbStyle.border!.top.color.a,
            closeTo(dark ? 0.09 : 0.05, 0.001),
          );
          expect(
            thumbStyle.boxShadow,
            [dark ? AppShadows.segmentThumbDark : AppShadows.segmentThumb],
          );
          expect(
            colors.segmentThumb.computeLuminance(),
            greaterThan(colors.segmentTrack.computeLuminance()),
          );

          // Hit each slot at both edges and at its center, always entering
          // from another selection. Use track coordinates, not button centers.
          for (final fraction in [0.02, 0.5, 0.98]) {
            for (final i in [1, 2, 0]) {
              final center = Offset(
                track.left + 2 + slot * (i + fraction),
                track.center.dy,
              );
              await tester.tapAt(center);
              await tester.pumpAndSettle();
              expect(_selection(tester), i);
              final hit = tester.getRect(buttons.at(i));
              final indicator = tester.getRect(thumb);
              expect(hit.width, closeTo(slot, 1));
              expect(hit.height, 32);
              expect(indicator.width, closeTo(hit.width, 1));
              expect(indicator.height, 32);
              expect(
                (indicator.center - hit.center).distance,
                lessThanOrEqualTo(1),
              );
              for (var j = 0; j < _labels.length; j++) {
                final text = find.text(_labels[j]);
                final label = tester.renderObject<RenderParagraph>(text);
                final button = tester.getRect(buttons.at(j));
                expect(button.width, closeTo(hit.width, 1));
                expect(label.didExceedMaxLines, isFalse);
                expect(label.text.style!.fontSize, 13);
                expect(label.text.style!.height, 18 / 13);
                expect(
                  label.text.style!.fontWeight,
                  i == j ? FontWeight.w500 : FontWeight.w400,
                );
                expect(
                  label.text.style!.color,
                  i == j ? colors.textPrimary : colors.textBody,
                );
                expect(
                  (tester.getCenter(text) - button.center).distance,
                  lessThanOrEqualTo(1),
                );
              }
            }
          }
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets(
    'only adjacent inactive slots have a one-device-pixel separator',
    (tester) async {
      await _pump(
        tester,
        mode: SegmentWidth.fill,
        labels: ['Far', 'Clip', 'Near', 'Raw'],
      );
      final lines = find.byWidgetPredicate(
        (widget) =>
            widget is Container &&
            widget.constraints ==
                const BoxConstraints.tightFor(width: 0.5, height: 16),
      );
      expect(lines, findsNWidgets(2));
      await tester.tap(find.text('Near'));
      await tester.pumpAndSettle();
      expect(lines, findsOneWidget);
      final track = tester.getRect(find.byType(SegmentTrack));
      final x = track.left + 2 + (track.width - 4) / 4;
      expect(tester.getCenter(lines), Offset(x, track.center.dy));
    },
  );

  for (final reduced in [false, true]) {
    testWidgets('thumb motion (reduce motion=$reduced)', (tester) async {
      await _pump(tester, reduceMotion: reduced);
      final thumb = _decoration(AppThemeColors.light.segmentThumb);
      final start = tester.getCenter(thumb).dx;
      final target = tester.getCenter(find.text('Local')).dx;
      final align = tester.widget<AnimatedAlign>(find.byType(AnimatedAlign));
      expect(
        align.duration,
        reduced ? Duration.zero : const Duration(milliseconds: 120),
      );
      expect(align.curve, Curves.easeOut);
      await tester.tap(find.text('Local'));
      await tester.pump();
      if (!reduced) {
        await tester.pump(const Duration(milliseconds: 60));
        expect(
          tester.getCenter(thumb).dx,
          inExclusiveRange((start + target) / 2, target),
        );
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(tester.getCenter(thumb).dx, closeTo(target, 1));
    });
  }

  testWidgets(
    'keyboard focus ring preserves geometry and skips disabled segments',
    (tester) async {
      await _pump(tester, disabled: 1);
      final colors = AppThemeColors.light;
      final track = _decoration(colors.segmentTrack);
      final original = tester.getRect(track);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      final ring = _box(tester, colors.segmentTrack).border!.top;
      expect(ring.color, colors.focus);
      expect(ring.width, 2);
      expect(tester.getRect(track), original);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(_selection(tester), 2);
      await tester.tap(find.text('Local'));
      await tester.pumpAndSettle();
      expect(_selection(tester), 2);
    },
  );

  testWidgets(
    'fit uses the widest measured English label to pick menu or segments',
    (tester) async {
      const labels = ['Automatic (recommended)', 'Manual'];
      await _pump(tester, width: 760, labels: labels);
      final naturalWidth = tester.getSize(find.byType(SegmentTrack)).width;
      expect(_selection(tester), 0);
      await _pump(tester, width: naturalWidth, labels: labels);
      expect(_selection(tester), 0);
      for (final (width, scale) in [
        (naturalWidth - 1, 1.0),
        (760.0, 2.0),
        (240.0, 2.0),
      ]) {
        await _pump(tester, width: width, scale: scale, labels: labels);
        final menu = tester.widget<PopupMenuButton<int>>(find.byKey(_control));
        expect(menu.tooltip, labels.first);
        expect(menu.initialValue, 0);
        expect(
          tester.getSize(find.byKey(_control)).height,
          greaterThanOrEqualTo(40),
        );
        await tester.tap(find.byKey(_control));
        await tester.pumpAndSettle();
        await tester.tap(find.text(labels.last));
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<PopupMenuButton<int>>(find.byKey(_control))
              .initialValue,
          1,
        );
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets('short labels grow vertically instead of clipping at 2x', (
    tester,
  ) async {
    await _pump(tester, scale: 2, mode: SegmentWidth.fill);
    final track = tester.getRect(find.byType(SegmentTrack));
    expect(track.height, greaterThanOrEqualTo(48));
    for (final label in _labels) {
      final text = tester.getRect(find.text(label));
      expect(text.height, 36);
      expect(text.center.dy, closeTo(track.center.dy, 1));
    }
    expect(tester.takeException(), isNull);
  });
}
