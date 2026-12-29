// Per-segment transcript copy button: clipboard payload, timing, layout
// stability, keyboard/pointer affordances, selection interplay, reset rules,
// semantics and contrast.

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/legacy_stt_provider.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/widgets/pointer_shield.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show kPrimaryButton, kSecondaryButton;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

const _zhCopySegment = '复制此段';
const _zhCopied = '已复制';
const _zhCopyFailed = '复制失败，请重试';
const _enCopyFailed = 'Copy failed. Try again.';

class _ClipboardProbe {
  final calls = <MethodCall>[];
  final copies = <String>[];
  bool fail = false;
  Completer<void>? gate;

  int get setDataCalls =>
      calls.where((call) => call.method == 'Clipboard.setData').length;
}

_ClipboardProbe _mockClipboard(WidgetTester tester) {
  final probe = _ClipboardProbe();
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      probe.calls.add(call);
      if (call.method == 'Clipboard.setData') {
        final gate = probe.gate;
        if (gate != null) await gate.future;
        if (probe.fail) {
          throw PlatformException(
            code: 'ClipboardWriteFailed',
            message: 'denied',
          );
        }
        probe.copies.add((call.arguments as Map)['text'] as String);
      }
      return null;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
  return probe;
}

Finder _row(int index) => find.byKey(ValueKey('transcript-segment-$index'));

Finder _copyButton(int index) =>
    find.byKey(ValueKey('transcript-segment-copy-$index'));

Finder _timestamp(int index) =>
    find.byKey(ValueKey('transcript-segment-timestamp-$index'));

IconButton _copyButtonWidget(WidgetTester tester, int index) =>
    tester.widget<IconButton>(_copyButton(index));

Icon _copyIcon(WidgetTester tester, int index) => tester.widget<Icon>(
  find.descendant(of: _row(index), matching: find.byType(Icon)),
);

AnimatedOpacity _fade(WidgetTester tester, int index) =>
    tester.widget<AnimatedOpacity>(
      find.descendant(of: _row(index), matching: find.byType(AnimatedOpacity)),
    );

double _renderedOpacity(WidgetTester tester, int index) {
  final fade = find.descendant(
    of: find.descendant(
      of: _row(index),
      matching: find.byType(AnimatedOpacity),
    ),
    matching: find.byType(FadeTransition),
  );
  return tester.widget<FadeTransition>(fade).opacity.value;
}

PointerShield _shield(WidgetTester tester, int index) =>
    tester.widget<PointerShield>(
      find.descendant(of: _row(index), matching: find.byType(PointerShield)),
    );

RoundedRectangleBorder _buttonShape(WidgetTester tester, int index) {
  final material = tester.widget<Material>(
    find
        .descendant(of: _copyButton(index), matching: find.byType(Material))
        .first,
  );
  return material.shape! as RoundedRectangleBorder;
}

/// Whether a pointer at [globalPosition] reaches the copy button's render
/// object (the hit path contains it or one of its descendants).
bool _hitTestsCopyButton(
  WidgetTester tester,
  int index,
  Offset globalPosition,
) {
  final button = tester.renderObject(_copyButton(index));
  bool inside(RenderObject node) {
    for (RenderObject? cursor = node; cursor != null; cursor = cursor.parent) {
      if (identical(cursor, button)) return true;
    }
    return false;
  }

  return tester
      .hitTestOnBinding(globalPosition)
      .path
      .any(
        (entry) =>
            entry.target is RenderObject &&
            inside(entry.target as RenderObject),
      );
}

Color? _rowFill(WidgetTester tester, int index) {
  final decoration = tester.widget<Container>(_row(index)).decoration;
  if (decoration is! BoxDecoration) return null;
  return decoration.color;
}

Future<TestGesture> _createMouse(WidgetTester tester) async {
  final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
  await mouse.addPointer(location: Offset.zero);
  addTearDown(mouse.removePointer);
  return mouse;
}

/// A second physical mouse ([device] 2 or 3, [pointer] 20 + [device]): the
/// framework tracks mouse state per device, so another pointer on the same
/// device is not another mouse.
Future<TestGesture> _createOtherMouse(
  WidgetTester tester, {
  required int device,
  int buttons = kPrimaryButton,
}) async {
  final mouse = TestGesture(
    dispatcher: tester.sendEventToBinding,
    pointer: 20 + device,
    kind: ui.PointerDeviceKind.mouse,
    device: device,
    buttons: buttons,
  );
  await mouse.addPointer(location: Offset.zero);
  addTearDown(mouse.removePointer);
  return mouse;
}

/// Measures one rendered line with the style and scaler of [textFinder].
///
/// The engine rounds the scaled line box (for example 33.8 -> 34.0 at 1.3x),
/// so layout assertions compare against this value rather than the raw formula.
double _singleLineTextHeight(WidgetTester tester, Finder textFinder) {
  final text = tester.widget<Text>(textFinder);
  final context = tester.element(textFinder);
  final style = DefaultTextStyle.of(context).style.merge(text.style);
  final painter = TextPainter(
    text: TextSpan(text: 'Ag', style: style),
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
    locale: Localizations.maybeLocaleOf(context),
    maxLines: 1,
  )..layout();
  final height = painter.height;
  painter.dispose();
  return height;
}

List<TranscriptSegment> _segments(List<(int, int, String)> raw) => [
  for (final (start, end, text) in raw)
    TranscriptSegment(startMs: start, endMs: end, text: text),
];

Future<void> _pumpReaderHost(
  WidgetTester tester,
  Widget Function(StateSetter setState) build, {
  ThemeData? theme,
  double scale = 1,
  Size size = const Size(480, 400),
  bool disableAnimations = true,
  AppLocale locale = AppLocale.zh,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final resolved = AppLocaleResolver.resolve(
    locale,
    AppLocaleResolver.systemLocales,
  );
  addTearDown(() => AppL10n.apply(const Locale('zh')));
  AppL10n.apply(resolved);
  await tester.pumpWidget(
    MaterialApp(
      theme: theme ?? AppTheme.light,
      themeAnimationDuration: Duration.zero,
      locale: resolved,
      supportedLocales: AppL10n.supportedLocales,
      localizationsDelegates: AppL10n.delegates,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(scale),
          disableAnimations: disableAnimations,
        ),
        child: child!,
      ),
      home: Scaffold(
        body: StatefulBuilder(builder: (context, setState) => build(setState)),
      ),
    ),
  );
  await tester.pump();
  AppL10n.apply(resolved);
  await tester.pump();
}

Future<void> _pumpReader(
  WidgetTester tester,
  RecordingTextReader reader, {
  ThemeData? theme,
  double scale = 1,
  Size size = const Size(480, 400),
  bool disableAnimations = true,
  AppLocale locale = AppLocale.zh,
}) => _pumpReaderHost(
  tester,
  (_) => reader,
  theme: theme,
  scale: scale,
  size: size,
  disableAnimations: disableAnimations,
  locale: locale,
);

class _CopyController extends RecorderController {
  _CopyController() : super(loadPersistedState: false);

  final views = <String, RecordingViewData>{};
  final playCalls = <String>[];

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);

  @override
  Duration? localDurationForPath(String path) => null;

  @override
  Future<void> playExported(String path, {int? fileId}) async {
    playCalls.add(path);
    if (playingPath == path) {
      isPlaying = !isPlaying;
    } else {
      playingPath = path;
      isPlaying = true;
      position = Duration.zero;
      duration = const Duration(minutes: 1);
    }
    notifyListeners();
  }

  @override
  Future<void> seekBy(Duration delta) async {}

  @override
  Future<void> seekTo(Duration target) async {}
}

Future<void> _pumpDetail(
  WidgetTester tester,
  RecorderController controller,
  Widget Function(StateSetter setState) build, {
  Size size = const Size(700, 600),
  double scale = 1,
  ThemeData? theme,
  bool disableAnimations = true,
  AppLocale locale = AppLocale.zh,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final resolved = AppLocaleResolver.resolve(
    locale,
    AppLocaleResolver.systemLocales,
  );
  addTearDown(() => AppL10n.apply(const Locale('zh')));
  AppL10n.apply(resolved);
  await tester.pumpWidget(
    ChangeNotifierProvider<RecorderController>.value(
      value: controller,
      child: MaterialApp(
        theme: theme ?? AppTheme.light,
        locale: resolved,
        supportedLocales: AppL10n.supportedLocales,
        localizationsDelegates: AppL10n.delegates,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(scale),
            disableAnimations: disableAnimations,
          ),
          child: child!,
        ),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => build(setState),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  AppL10n.apply(resolved);
  await tester.pump();
}

FocusNode _detailFocus(WidgetTester tester, RecordingReference reference) =>
    Focus.of(
      tester.element(find.byKey(ValueKey('recording-detail-${reference.key}'))),
    );

double _relativeLuminance(Color color) {
  double linear(double channel) => channel <= 0.04045
      ? channel / 12.92
      : math.pow((channel + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * linear(color.r) +
      0.7152 * linear(color.g) +
      0.0722 * linear(color.b);
}

double _contrastRatio(Color a, Color b) {
  final la = _relativeLuminance(a);
  final lb = _relativeLuminance(b);
  final lighter = la > lb ? la : lb;
  final darker = la > lb ? lb : la;
  return (lighter + 0.05) / (darker + 0.05);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'each confirmed segment reserves a 32 pt column with a 28 pt copy button at first-line centre',
    (tester) async {
      const longText =
          'Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do '
          'eiusmod tempor incididunt ut labore.';
      final segments = _segments([(0, 1000, 'Short'), (1000, 2000, longText)]);
      for (final scale in const [1.0, 1.3, 2.0]) {
        await _pumpReader(
          tester,
          RecordingTextReader(
            text: 'Short\n$longText',
            live: false,
            segments: segments,
          ),
          scale: scale,
          size: const Size(480, 500),
        );
        final lineHeight = 16 * scale * 26 / 16;
        for (final index in [0, 1]) {
          final rowRect = tester.getRect(_row(index));
          final textRect = tester.getRect(find.text(segments[index].text));
          final buttonRect = tester.getRect(_copyButton(index));
          final cell = find
              .ancestor(
                of: _copyButton(index),
                matching: find.byType(OverflowBox),
              )
              .first;
          expect(
            tester.getSize(cell),
            Size(32, math.max(lineHeight, 28)),
            reason: 'scale $scale row $index copy cell',
          );
          // The button is excluded from the surrounding text selection.
          final containers = tester.widgetList<SelectionContainer>(
            find.ancestor(
              of: _copyButton(index),
              matching: find.byType(SelectionContainer),
            ),
          );
          expect(containers, isNotEmpty);
          expect(
            containers.first.delegate,
            isNull,
            reason:
                'scale $scale row $index nearest selection container is '
                'SelectionContainer.disabled',
          );
          expect(
            tester.getSize(_copyButton(index)),
            const Size(28, 28),
            reason: 'scale $scale row $index copy button',
          );
          expect(
            textRect.top,
            closeTo(rowRect.top + 4, 0.01),
            reason: 'scale $scale row $index text top',
          );
          expect(
            textRect.right,
            closeTo(rowRect.right - 48, 0.01),
            reason: 'scale $scale row $index reserved column',
          );
          expect(
            buttonRect.center.dx,
            closeTo(rowRect.right - 24, 0.01),
            reason: 'scale $scale row $index button centre x',
          );
          expect(
            buttonRect.center.dy,
            closeTo(rowRect.top + 4 + lineHeight / 2, 0.01),
            reason: 'scale $scale row $index button centre y',
          );
          expect(buttonRect.width, closeTo(28, 0.01));
          expect(buttonRect.height, closeTo(28, 0.01));
          expect(buttonRect.left, closeTo(rowRect.right - 38, 0.01));
          expect(
            buttonRect.top,
            closeTo(rowRect.top + 4 + (lineHeight - 28) / 2, 0.01),
          );
          expect(_fade(tester, index).opacity, 0);
          expect(_shield(tester, index).blocking, isTrue);
        }
        final row0 = tester.getRect(_row(0));
        final row1 = tester.getRect(_row(1));
        // The engine rounds the scaled line box, so the text height can differ
        // from the formula by a fraction while the 32 pt cell uses it exactly.
        final renderedLineHeight = _singleLineTextHeight(
          tester,
          find.text('Short'),
        );
        expect(row0.height, closeTo(renderedLineHeight + 8, 0.01));
        final text1 = tester.getRect(find.text(longText));
        final lines = (text1.height / renderedLineHeight).round();
        expect(lines, greaterThanOrEqualTo(2), reason: 'scale $scale wraps');
        expect(
          text1.height,
          closeTo(lines * renderedLineHeight, 0.01),
          reason: 'scale $scale line height',
        );
        expect(row1.height, closeTo(text1.height + 8, 0.01));
        expect(
          tester.getRect(_copyButton(1)).center.dy,
          closeTo(text1.top + lineHeight / 2, 0.01),
          reason: 'scale $scale copy button stays on the first line',
        );
        expect(tester.takeException(), isNull, reason: 'scale $scale');
      }
    },
  );

  testWidgets('tapping copy writes only segment text and resets after 1.2 s', (
    tester,
  ) async {
    final probe = _mockClipboard(tester);
    final mouse = await _createMouse(tester);
    const first = '第一段，保留标点。\n换行仍在！';
    const second = '第二段。';
    final segments = _segments([
      (3599000, 3600000, first),
      (4000, 5000, second),
    ]);
    await _pumpReader(
      tester,
      RecordingTextReader(
        text: '$first\n\n$second',
        live: false,
        segments: segments,
      ),
    );
    await mouse.moveTo(tester.getCenter(_copyButton(0)));
    await tester.pumpAndSettle();
    expect(_fade(tester, 0).opacity, 1);
    await tester.tap(_copyButton(0));
    await tester.pump();
    await tester.pump();
    expect(probe.copies, [first]);
    expect(
      probe.calls
          .where((call) => call.method.startsWith('Clipboard.'))
          .map((call) => call.method),
      ['Clipboard.setData'],
    );
    expect(_copyIcon(tester, 0).icon, Icons.check_rounded);
    expect(_copyIcon(tester, 0).color, AppThemeColors.light.success);
    expect(_copyButtonWidget(tester, 0).tooltip, _zhCopied);
    expect(_copyIcon(tester, 1).icon, Icons.copy_outlined);
    expect(_copyButtonWidget(tester, 1).tooltip, _zhCopySegment);
    expect(_fade(tester, 0).opacity, 1);
    await mouse.moveTo(const Offset(2, 2));
    await tester.pump();
    expect(
      _fade(tester, 0).opacity,
      1,
      reason: 'the copied check stays visible without hover',
    );
    expect(_rowFill(tester, 0), isNull);
    await tester.pump(const Duration(milliseconds: 1199));
    expect(_copyIcon(tester, 0).icon, Icons.check_rounded);
    expect(_copyButtonWidget(tester, 0).tooltip, _zhCopied);
    await tester.pump(const Duration(milliseconds: 1));
    expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
    expect(_copyIcon(tester, 0).color, isNull);
    expect(_copyButtonWidget(tester, 0).tooltip, _zhCopySegment);
    expect(_fade(tester, 0).opacity, 0);
    expect(_shield(tester, 0).blocking, isTrue);

    // The success check appears only once the clipboard write completes.
    final gate = Completer<void>();
    probe.gate = gate;
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    await mouse.moveTo(tester.getCenter(_copyButton(1)));
    await tester.pumpAndSettle();
    await tester.tap(_copyButton(1));
    await tester.pump();
    await tester.pump();
    expect(_copyIcon(tester, 1).icon, Icons.copy_outlined);
    expect(probe.copies, [first]);
    gate.complete();
    probe.gate = null;
    await tester.pump();
    await tester.pump();
    expect(probe.copies, [first, second]);
    expect(_copyIcon(tester, 1).icon, Icons.check_rounded);
    expect(_copyButtonWidget(tester, 1).tooltip, _zhCopied);
    await tester.pump(const Duration(milliseconds: 1200));
    expect(_copyIcon(tester, 1).icon, Icons.copy_outlined);
    expect(tester.takeException(), isNull);
  });

  testWidgets('copied state only rebuilds its own row', (tester) async {
    final probe = _mockClipboard(tester);
    final mouse = await _createMouse(tester);
    final segments = _segments([
      (0, 1000, '第一段。'),
      (1000, 2000, '第二段。'),
      (2000, 3000, '第三段。'),
    ]);
    await _pumpReader(
      tester,
      RecordingTextReader(
        text: '第一段。\n第二段。\n第三段。',
        live: false,
        segments: segments,
      ),
    );
    await mouse.moveTo(tester.getCenter(_copyButton(0)));
    await tester.pumpAndSettle();
    // Hold the clipboard write open so the pointer-down/up rebuilds (which
    // legitimately reach every row through hoverSuppressed) happen before the
    // copied-state rebuild that this test isolates.
    final gate = Completer<void>();
    probe.gate = gate;
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    await tester.tap(_copyButton(0));
    await tester.pump();
    await tester.pump();
    final text0Before = tester.widget<Text>(find.text('第一段。'));
    final text1Before = tester.widget<Text>(find.text('第二段。'));
    final row1Before = tester.widget<Container>(_row(1));
    final icon1Before = _copyIcon(tester, 1);
    gate.complete();
    probe.gate = null;
    await tester.pump();
    await tester.pump();
    expect(probe.copies, ['第一段。']);
    final text0After = tester.widget<Text>(find.text('第一段。'));
    final text1After = tester.widget<Text>(find.text('第二段。'));
    final row1After = tester.widget<Container>(_row(1));
    final icon1After = _copyIcon(tester, 1);
    expect(
      identical(text0Before, text0After),
      isFalse,
      reason: 'the copied row rebuilt itself',
    );
    expect(
      identical(text1Before, text1After),
      isTrue,
      reason: 'sibling row 1 did not rebuild',
    );
    expect(identical(row1Before, row1After), isTrue);
    expect(identical(icon1Before, icon1After), isTrue);
    await tester.pump(const Duration(milliseconds: 1200));
    expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
    final text1AfterTimer = tester.widget<Text>(find.text('第二段。'));
    expect(
      identical(text1After, text1AfterTimer),
      isTrue,
      reason: 'timer expiry rebuilds only the copied row',
    );
    expect(
      identical(tester.widget<Text>(find.text('第一段。')), text0After),
      isFalse,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'hover reveals without changing text width wrapping row height or scroll offset',
    (tester) async {
      final probe = _mockClipboard(tester);
      final mouse = await _createMouse(tester);
      final texts = [
        for (var i = 0; i < 8; i++)
          '第 $i 段：这是一段足够长的文字，用来确认悬停显现不会改变正文宽度、换行行高或滚动位置。',
      ];
      final segments = [
        for (var i = 0; i < texts.length; i++)
          TranscriptSegment(
            startMs: i * 1000,
            endMs: (i + 1) * 1000,
            text: texts[i],
          ),
      ];
      await _pumpReader(
        tester,
        RecordingTextReader(
          text: texts.join('\n'),
          live: false,
          segments: segments,
        ),
        size: const Size(480, 320),
        disableAnimations: false,
      );
      final scrollable = tester.state<ScrollableState>(
        find.descendant(
          of: find.byType(RecordingTextReader),
          matching: find.byType(Scrollable),
        ),
      );
      await tester.drag(find.byType(ListView), const Offset(0, -120));
      await tester.pumpAndSettle();
      final pixels = scrollable.position.pixels;
      expect(pixels, greaterThan(0));
      const target = 2;
      final rowRectBefore = tester.getRect(_row(target));
      final textRectBefore = tester.getRect(find.text(texts[target]));
      final buttonRectBefore = tester.getRect(_copyButton(target));
      expect(rowRectBefore.top, greaterThanOrEqualTo(0));
      expect(rowRectBefore.bottom, lessThanOrEqualTo(320));
      expect((textRectBefore.height / 26).round(), greaterThanOrEqualTo(2));
      await mouse.moveTo(tester.getCenter(_row(target)));
      await tester.pump();
      expect(_fade(tester, target).opacity, 1);
      expect(_fade(tester, target).duration, AppMotion.quick);
      expect(_fade(tester, target).alwaysIncludeSemantics, isTrue);
      expect(_shield(tester, target).blocking, isFalse);
      expect(_renderedOpacity(tester, target), 0);
      for (final other in [0, 1, 3]) {
        expect(
          _fade(tester, other).opacity,
          0,
          reason: 'row $other stays hidden for row $target hover',
        );
      }
      await tester.pump(const Duration(milliseconds: 40));
      final fadeInMid = _renderedOpacity(tester, target);
      expect(fadeInMid, greaterThan(0));
      expect(fadeInMid, lessThan(1));
      await tester.pump(const Duration(milliseconds: 40));
      expect(_renderedOpacity(tester, target), closeTo(1, 1e-6));
      expect(tester.getRect(_row(target)), rowRectBefore);
      expect(tester.getRect(find.text(texts[target])), textRectBefore);
      expect(tester.getRect(_copyButton(target)), buttonRectBefore);
      expect(scrollable.position.pixels, pixels);
      // Leaving the rows fades out over 120 ms.
      await mouse.moveTo(const Offset(2, 2));
      await tester.pump();
      expect(_fade(tester, target).opacity, 0);
      expect(_fade(tester, target).duration, AppMotion.standard);
      expect(_shield(tester, target).blocking, isTrue);
      expect(_renderedOpacity(tester, target), closeTo(1, 1e-6));
      await tester.pump(const Duration(milliseconds: 60));
      final fadeOutMid = _renderedOpacity(tester, target);
      expect(fadeOutMid, greaterThan(0));
      expect(fadeOutMid, lessThan(1));
      await tester.pump(const Duration(milliseconds: 60));
      expect(_renderedOpacity(tester, target), 0);
      expect(tester.getRect(_row(target)), rowRectBefore);
      expect(tester.getRect(find.text(texts[target])), textRectBefore);
      expect(tester.getRect(_copyButton(target)), buttonRectBefore);
      expect(scrollable.position.pixels, pixels);
      // A pointer tap on the hidden copy button does not copy.
      await tester.tapAt(tester.getCenter(_copyButton(target)));
      await tester.pump();
      await tester.pump();
      expect(probe.copies, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'keyboard focus does not change text width wrapping row height or scroll offset',
    (tester) async {
      final texts = [
        for (var i = 0; i < 6; i++)
          '第 $i 段：这是一段足够长的文字，用来确认键盘聚焦不会改变正文宽度、换行行高或滚动位置。',
      ];
      final segments = [
        for (var i = 0; i < texts.length; i++)
          TranscriptSegment(
            startMs: i * 1000,
            endMs: (i + 1) * 1000,
            text: texts[i],
          ),
      ];
      await _pumpReader(
        tester,
        RecordingTextReader(
          text: texts.join('\n'),
          live: false,
          segments: segments,
        ),
        size: const Size(480, 320),
      );
      final scrollable = tester.state<ScrollableState>(
        find.descendant(
          of: find.byType(RecordingTextReader),
          matching: find.byType(Scrollable),
        ),
      );
      await tester.drag(find.byType(ListView), const Offset(0, -68));
      await tester.pumpAndSettle();
      final pixels = scrollable.position.pixels;
      expect(pixels, greaterThan(0));
      const target = 2;
      final rowRectBefore = tester.getRect(_row(target));
      final textRectBefore = tester.getRect(find.text(texts[target]));
      final buttonRectBefore = tester.getRect(_copyButton(target));
      expect(rowRectBefore.top, greaterThanOrEqualTo(0));
      expect(rowRectBefore.bottom, lessThanOrEqualTo(320));
      expect(_buttonShape(tester, target).side, BorderSide.none);
      final focus = _copyButtonWidget(tester, target).focusNode!;
      focus.requestFocus();
      await tester.pump();
      await tester.pump();
      expect(FocusManager.instance.primaryFocus, same(focus));
      expect(_fade(tester, target).opacity, 1);
      expect(_shield(tester, target).blocking, isFalse);
      final shape = _buttonShape(tester, target);
      expect(
        shape.side,
        BorderSide(color: AppThemeColors.light.focus, width: 2),
      );
      expect(shape.borderRadius, AppRadius.chipBorder);
      expect(tester.getSize(_copyButton(target)), const Size(28, 28));
      expect(tester.getRect(_row(target)), rowRectBefore);
      expect(tester.getRect(find.text(texts[target])), textRectBefore);
      expect(tester.getRect(_copyButton(target)), buttonRectBefore);
      expect(scrollable.position.pixels, pixels);
      focus.unfocus();
      await tester.pump();
      await tester.pump();
      expect(_fade(tester, target).opacity, 0);
      expect(_buttonShape(tester, target).side, BorderSide.none);
      // Tab traversal reaches the hidden copy button and reveals it.
      final tabFocus = _copyButtonWidget(tester, 0).focusNode!;
      var reached = false;
      for (var i = 0; i < 24; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        if (FocusManager.instance.primaryFocus == tabFocus) {
          reached = true;
          break;
        }
      }
      await tester.pump();
      expect(reached, isTrue, reason: 'Tab must reach the hidden copy button');
      expect(_fade(tester, 0).opacity, 1);
      expect(_shield(tester, 0).blocking, isFalse);
      expect(
        _buttonShape(tester, 0).side,
        BorderSide(color: AppThemeColors.light.focus, width: 2),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'keyboard focus reveals draws a 2 pt ring and Space and Enter copy without toggling playback',
    (tester) async {
      const path = '/tmp/901.opus';
      const reference = RecordingReference(fileId: 901, path: path);
      final c = _CopyController();
      addTearDown(c.dispose);
      final segments = _segments([
        (0, 1000, '第一段。'),
        (1000, 2000, '第二段。'),
        (2000, 3000, '第三段。'),
      ]);
      c.views[reference.key] = RecordingViewData(
        reference: reference,
        path: path,
        title: '焦点测试',
        text: '第一段。\n\n第二段。\n\n第三段。',
        segments: segments,
      );
      final probe = _mockClipboard(tester);
      await _pumpDetail(
        tester,
        c,
        (_) =>
            const RecordingDetailScreen(reference: reference, embedded: true),
      );
      final detailFocus = _detailFocus(tester, reference);
      detailFocus.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(c.playCalls, [
        path,
      ], reason: 'baseline: Space on the detail toggles playback');
      expect(c.isPlaying, isTrue);

      final focus0 = _copyButtonWidget(tester, 0).focusNode!;
      focus0.requestFocus();
      await tester.pump();
      await tester.pump();
      expect(FocusManager.instance.primaryFocus, same(focus0));
      expect(_fade(tester, 0).opacity, 1);
      expect(_shield(tester, 0).blocking, isFalse);
      expect(
        _buttonShape(tester, 0).side,
        BorderSide(color: AppThemeColors.light.focus, width: 2),
      );
      expect(_buttonShape(tester, 0).borderRadius, AppRadius.chipBorder);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(probe.copies, ['第一段。']);
      expect(c.playCalls, [
        path,
      ], reason: 'Space on the copy button must not toggle playback');
      expect(c.isPlaying, isTrue);
      expect(_copyIcon(tester, 0).icon, Icons.check_rounded);
      expect(_copyButtonWidget(tester, 0).tooltip, _zhCopied);
      expect(find.text('已复制原文'), findsNothing);

      final focus1 = _copyButtonWidget(tester, 1).focusNode!;
      focus1.requestFocus();
      await tester.pump();
      await tester.pump();
      expect(
        _buttonShape(tester, 1).side,
        BorderSide(color: AppThemeColors.light.focus, width: 2),
      );
      expect(_buttonShape(tester, 0).side, BorderSide.none);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(probe.copies, ['第一段。', '第二段。']);
      expect(c.playCalls, [
        path,
      ], reason: 'Enter on the copy button must not toggle playback');
      expect(c.isPlaying, isTrue);
      expect(_copyIcon(tester, 1).icon, Icons.check_rounded);
      await tester.pump(const Duration(milliseconds: 1300));
      expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
      expect(_copyIcon(tester, 1).icon, Icons.copy_outlined);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'clipboard failure shows the failure notice and keeps the copy icon',
    (tester) async {
      final probe = _mockClipboard(tester)..fail = true;
      final mouse = await _createMouse(tester);
      final segments = _segments([(0, 1000, '第一段。'), (1000, 2000, '第二段。')]);
      await _pumpReader(
        tester,
        RecordingTextReader(
          text: '第一段。\n第二段。',
          live: false,
          segments: segments,
        ),
      );
      await mouse.moveTo(tester.getCenter(_copyButton(0)));
      await tester.pumpAndSettle();
      await tester.tap(_copyButton(0));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(probe.setDataCalls, 1);
      expect(probe.copies, isEmpty);
      expect(find.text(_zhCopyFailed), findsOneWidget);
      expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
      expect(_copyIcon(tester, 0).color, isNull);
      expect(_copyButtonWidget(tester, 0).tooltip, _zhCopySegment);
      expect(find.byIcon(Icons.check_rounded), findsNothing);
      // The failure never arms the copied timer.
      await tester.pump(const Duration(milliseconds: 1300));
      expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
      expect(find.byIcon(Icons.check_rounded), findsNothing);
      // Let the first notice dismiss before showing the localised one.
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      // The failure notice is localised too.
      await _pumpReader(
        tester,
        RecordingTextReader(
          text: 'First.\nSecond.',
          live: false,
          segments: _segments([(0, 1000, 'First.'), (1000, 2000, 'Second.')]),
        ),
        locale: AppLocale.en,
      );
      await mouse.moveTo(const Offset(2, 2));
      await tester.pump();
      await mouse.moveTo(tester.getCenter(_copyButton(0)));
      await tester.pumpAndSettle();
      await tester.tap(_copyButton(0));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(probe.setDataCalls, 2);
      expect(probe.copies, isEmpty);
      expect(find.text(_enCopyFailed), findsOneWidget);
      expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('timestamps hidden keeps the per-segment copy button', (
    tester,
  ) async {
    const path = '/tmp/902.opus';
    const reference = RecordingReference(fileId: 902, path: path);
    final c = _CopyController();
    addTearDown(c.dispose);
    final segments = _segments([(0, 1000, '甲段。'), (4000, 5000, '乙段。')]);
    c.views[reference.key] = RecordingViewData(
      reference: reference,
      path: path,
      title: '时间戳开关',
      text: '甲段。\n\n乙段。',
      segments: segments,
    );
    final probe = _mockClipboard(tester);
    await _pumpDetail(
      tester,
      c,
      (_) => const RecordingDetailScreen(reference: reference, embedded: true),
    );
    final mouse = await _createMouse(tester);
    expect(_timestamp(0), findsOneWidget);
    expect(_copyButton(0), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('detail-timestamp-toggle')));
    await tester.pumpAndSettle();
    expect(_timestamp(0), findsNothing);
    expect(_timestamp(1), findsNothing);
    expect(_copyButton(0), findsOneWidget);
    expect(_copyButton(1), findsOneWidget);
    final rowRect = tester.getRect(_row(0));
    final textRect = tester.getRect(find.text('甲段。'));
    expect(textRect.left, closeTo(rowRect.left + 8, 0.01));
    expect(textRect.right, closeTo(rowRect.right - 48, 0.01));
    await mouse.moveTo(tester.getCenter(_copyButton(0)));
    await tester.pumpAndSettle();
    await tester.tap(_copyButton(0));
    await tester.pump();
    await tester.pump();
    expect(probe.copies, ['甲段。']);
    expect(_copyIcon(tester, 0).icon, Icons.check_rounded);
    await tester.pump(const Duration(milliseconds: 1300));
    expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'live confirmed segments are copyable while the draft row has none',
    (tester) async {
      final probe = _mockClipboard(tester);
      final mouse = await _createMouse(tester);
      final segments = _segments([(0, 1200, '已完成句。')]);
      await _pumpReader(
        tester,
        RecordingTextReader(
          text: '已完成句。草稿片段',
          live: true,
          segments: segments,
          liveDraftText: '草稿片段',
        ),
      );
      expect(_copyButton(0), findsOneWidget);
      expect(_copyButton(1), findsNothing);
      final draft = find.byKey(const ValueKey('transcript-live-draft'));
      expect(draft, findsOneWidget);
      expect(
        find.descendant(of: draft, matching: find.byType(IconButton)),
        findsNothing,
      );
      expect(
        find.descendant(of: draft, matching: find.byType(AnimatedOpacity)),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('transcript-segment-1')), findsNothing);
      await mouse.moveTo(tester.getCenter(_copyButton(0)));
      await tester.pumpAndSettle();
      await tester.tap(_copyButton(0));
      await tester.pump();
      await tester.pump();
      expect(probe.copies, ['已完成句。']);
      expect(_copyIcon(tester, 0).icon, Icons.check_rounded);
      await tester.pump(const Duration(milliseconds: 1300));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('new segments text or index reset the copied state and timer', (
    tester,
  ) async {
    final probe = _mockClipboard(tester);
    final mouse = await _createMouse(tester);
    var text = '第一段。\n\n第二段。';
    var segments = _segments([(0, 1000, '第一段。'), (4000, 5000, '第二段。')]);
    late StateSetter setHostState;
    await _pumpReaderHost(tester, (setState) {
      setHostState = setState;
      return RecordingTextReader(
        key: const ValueKey('reader'),
        text: text,
        live: false,
        segments: segments,
      );
    });

    // (a) A re-transcription publishes equal-valued but new segment instances.
    await mouse.moveTo(tester.getCenter(_copyButton(0)));
    await tester.pumpAndSettle();
    await tester.tap(_copyButton(0));
    await tester.pump();
    await tester.pump();
    expect(probe.copies, ['第一段。']);
    expect(_copyIcon(tester, 0).icon, Icons.check_rounded);
    expect(_copyButtonWidget(tester, 0).tooltip, _zhCopied);
    setHostState(() {
      segments = _segments([(0, 1000, '第一段。'), (4000, 5000, '第二段。')]);
    });
    await tester.pump();
    expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
    expect(_copyButtonWidget(tester, 0).tooltip, _zhCopySegment);
    expect(find.byIcon(Icons.check_rounded), findsNothing);
    await tester.pump(const Duration(milliseconds: 1300));
    expect(find.byIcon(Icons.check_rounded), findsNothing);

    // (b) A text change bumps the reader epoch even though the segment list
    // stays the same instance.
    await tester.tap(_copyButton(0));
    await tester.pump();
    await tester.pump();
    expect(probe.copies, ['第一段。', '第一段。']);
    expect(_copyIcon(tester, 0).icon, Icons.check_rounded);
    setHostState(() {
      text = '第一段。\n\n第二段。\n\n补充的第三段。';
    });
    await tester.pump();
    expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
    expect(_copyButtonWidget(tester, 0).tooltip, _zhCopySegment);
    await tester.pump(const Duration(milliseconds: 1300));

    // (c) An index change alone resets the reused row state: adding a header
    // shifts the second row (same segment instance) from index 1 to index 0.
    final repeated = TranscriptSegment(startMs: 0, endMs: 1000, text: '重复。');
    text = '重复。\n\n重复。';
    segments = [repeated, repeated];
    Widget? header;
    await _pumpReaderHost(tester, (setState) {
      setHostState = setState;
      return RecordingTextReader(
        key: const ValueKey('reader'),
        text: text,
        live: false,
        segments: segments,
        header: header,
      );
    });
    await mouse.moveTo(tester.getCenter(_copyButton(1)));
    await tester.pumpAndSettle();
    await tester.tap(_copyButton(1));
    await tester.pump();
    await tester.pump();
    expect(probe.copies.last, '重复。');
    expect(_copyIcon(tester, 1).icon, Icons.check_rounded);
    setHostState(() {
      header = const Text('头部');
    });
    await tester.pump();
    expect(_copyButton(0), findsOneWidget);
    expect(_copyButton(1), findsOneWidget);
    expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
    expect(_copyIcon(tester, 1).icon, Icons.copy_outlined);
    expect(_copyButtonWidget(tester, 0).tooltip, _zhCopySegment);
    expect(find.byIcon(Icons.check_rounded), findsNothing);
    await tester.pump(const Duration(milliseconds: 1300));
    expect(find.byIcon(Icons.check_rounded), findsNothing);

    // (d) Resetting cancels the pending timer: an expired old timer must not
    // clear a fresh copied state.
    text = '甲。';
    segments = _segments([(0, 1000, '甲。')]);
    await _pumpReaderHost(tester, (setState) {
      setHostState = setState;
      return RecordingTextReader(
        key: const ValueKey('reader'),
        text: text,
        live: false,
        segments: segments,
      );
    });
    await mouse.moveTo(tester.getCenter(_copyButton(0)));
    await tester.pumpAndSettle();
    await tester.tap(_copyButton(0));
    await tester.pump();
    await tester.pump();
    expect(_copyIcon(tester, 0).icon, Icons.check_rounded);
    await tester.pump(const Duration(milliseconds: 600));
    setHostState(() {
      text = '甲。\n\n乙。';
    });
    await tester.pump();
    expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
    await tester.tap(_copyButton(0));
    await tester.pump();
    await tester.pump();
    expect(_copyIcon(tester, 0).icon, Icons.check_rounded);
    await tester.pump(const Duration(milliseconds: 600));
    expect(
      _copyIcon(tester, 0).icon,
      Icons.check_rounded,
      reason: 'the cancelled timer from the earlier copy must not clear the new check',
    );
    expect(_copyButtonWidget(tester, 0).tooltip, _zhCopied);
    await tester.pump(const Duration(milliseconds: 600));
    expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
    expect(_copyButtonWidget(tester, 0).tooltip, _zhCopySegment);
    expect(tester.takeException(), isNull);
  });

  testWidgets('switching recordings resets the copied state', (tester) async {
    final probe = _mockClipboard(tester);
    final mouse = await _createMouse(tester);
    final segments = _segments([(0, 1000, '第一段。'), (1000, 2000, '第二段。')]);
    const text = '第一段。\n\n第二段。';
    const refA = RecordingReference(fileId: 401, path: '/tmp/401.opus');
    const refB = RecordingReference(fileId: 402, path: '/tmp/402.opus');
    final c = _CopyController();
    addTearDown(c.dispose);
    c.views[refA.key] = RecordingViewData(
      reference: refA,
      path: '/tmp/401.opus',
      title: 'A',
      text: text,
      segments: segments,
    );
    c.views[refB.key] = RecordingViewData(
      reference: refB,
      path: '/tmp/402.opus',
      title: 'B',
      text: text,
      segments: segments,
    );
    var current = refA;
    late StateSetter setHostState;
    await _pumpDetail(tester, c, (setState) {
      setHostState = setState;
      return RecordingDetailScreen(reference: current, embedded: true);
    });
    final translationReader = find.byKey(
      const ValueKey('translation-reader'),
      skipOffstage: false,
    );
    expect(
      tester
          .widget<RecordingTextReader>(
            find.byKey(const ValueKey('source-reader')),
          )
          .resetToken,
      0,
    );
    expect(tester.widget<RecordingTextReader>(translationReader).resetToken, 0);
    await mouse.moveTo(tester.getCenter(_copyButton(0)));
    await tester.pumpAndSettle();
    await tester.tap(_copyButton(0));
    await tester.pump();
    await tester.pump();
    expect(probe.copies, ['第一段。']);
    expect(_copyIcon(tester, 0).icon, Icons.check_rounded);
    expect(_copyButtonWidget(tester, 0).tooltip, _zhCopied);
    setHostState(() {
      current = refB;
    });
    await tester.pump();
    await tester.pump();
    expect(
      find.byKey(ValueKey('recording-detail-${refB.key}')),
      findsOneWidget,
    );
    expect(find.byIcon(Icons.check_rounded), findsNothing);
    expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
    expect(_copyButtonWidget(tester, 0).tooltip, _zhCopySegment);
    expect(
      tester
          .widget<RecordingTextReader>(
            find.byKey(const ValueKey('source-reader')),
          )
          .resetToken,
      1,
    );
    expect(tester.widget<RecordingTextReader>(translationReader).resetToken, 1);
    await tester.pump(const Duration(milliseconds: 1300));
    expect(find.byIcon(Icons.check_rounded), findsNothing);

    // The reader's resetToken also resets an unchanged row whose text and
    // segment list instance are identical, without recreating the row state.
    final readerProbe = _mockClipboard(tester);
    var resetToken = 0;
    final sharedSegments = _segments([(0, 1000, '甲段。'), (1000, 2000, '乙段。')]);
    late StateSetter setReaderState;
    await _pumpReaderHost(tester, (setState) {
      setReaderState = setState;
      return RecordingTextReader(
        key: const ValueKey('reader'),
        text: '甲段。\n\n乙段。',
        live: false,
        segments: sharedSegments,
        resetToken: resetToken,
      );
    });
    await mouse.moveTo(const Offset(2, 2));
    await tester.pump();
    await mouse.moveTo(tester.getCenter(_copyButton(0)));
    await tester.pumpAndSettle();
    await tester.tap(_copyButton(0));
    await tester.pump();
    await tester.pump();
    expect(readerProbe.copies, ['甲段。']);
    expect(_copyIcon(tester, 0).icon, Icons.check_rounded);
    expect(_copyButtonWidget(tester, 0).tooltip, _zhCopied);
    final focusBefore = _copyButtonWidget(tester, 0).focusNode;
    setReaderState(() {
      resetToken = 1;
    });
    await tester.pump();
    expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
    expect(_copyButtonWidget(tester, 0).tooltip, _zhCopySegment);
    expect(find.byIcon(Icons.check_rounded), findsNothing);
    expect(
      identical(_copyButtonWidget(tester, 0).focusNode, focusBefore),
      isTrue,
      reason: 'the row state was reused; the reset came from the copy epoch',
    );
    await tester.pump(const Duration(milliseconds: 1300));
    expect(find.byIcon(Icons.check_rounded), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'cross-row drag selects body text only suppresses hover and copies with Cmd+C',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final probe = _mockClipboard(tester);
      final segments = _segments([
        (0, 1000, '第一段。'),
        (1000, 2000, '第二段。'),
        (2000, 3000, '第三段。'),
      ]);
      await _pumpReader(
        tester,
        RecordingTextReader(
          text: '第一段。\n第二段。\n第三段。',
          live: false,
          segments: segments,
        ),
        size: const Size(480, 400),
      );
      final mouse = await _createMouse(tester);
      final start = tester.getTopLeft(find.text('第一段。')) + const Offset(2, 13);
      final mid = tester.getCenter(find.text('第二段。'));
      final end =
          tester.getBottomRight(find.text('第三段。')) + const Offset(-2, -13);
      await mouse.moveTo(start);
      await tester.pumpAndSettle();
      expect(
        _fade(tester, 0).opacity,
        1,
        reason: 'hover reveals before any press',
      );
      expect(_shield(tester, 0).blocking, isFalse);
      await mouse.down(start);
      await tester.pump();
      expect(
        _fade(tester, 0).opacity,
        0,
        reason: 'a primary pointer down suppresses the hover reveal',
      );
      expect(_shield(tester, 0).blocking, isTrue);
      await mouse.moveTo(mid);
      await tester.pump();
      await mouse.moveTo(end);
      await tester.pump();
      await mouse.up();
      await tester.pump();
      for (var i = 0; i < 3; i++) {
        expect(
          _fade(tester, i).opacity,
          0,
          reason: 'row $i stays hidden while text is selected',
        );
        expect(_renderedOpacity(tester, i), 0);
        expect(_shield(tester, i).blocking, isTrue);
      }
      expect(
        _rowFill(tester, 2),
        isNull,
        reason: 'selection suppresses the row hover fill',
      );
      expect(probe.copies, isEmpty);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pump();
      await tester.pump();
      expect(probe.copies, ['第一段。第二段。第三段。']);
      final selected = probe.copies.single;
      expect(selected, isNot(contains('00:0')));
      expect(selected, isNot(contains('复制')));
      // While the selection exists, hovering another row never reveals it.
      await mouse.moveTo(mid);
      await tester.pump();
      for (var i = 0; i < 3; i++) {
        expect(_fade(tester, i).opacity, 0);
        expect(_shield(tester, i).blocking, isTrue);
      }
      // A click on the hidden copy button falls through and does not copy.
      await mouse.moveTo(tester.getCenter(_copyButton(2)));
      await tester.pump();
      await mouse.down(tester.getCenter(_copyButton(2)));
      await tester.pump();
      await mouse.up();
      await tester.pump();
      expect(probe.copies, ['第一段。第二段。第三段。']);
      // Clearing the selection restores hover reveal.
      final region = tester.state<SelectionAreaState>(
        find.descendant(
          of: find.byType(RecordingTextReader),
          matching: find.byType(SelectionArea),
        ),
      );
      region.selectableRegion.clearSelection();
      await tester.pump();
      await mouse.moveTo(tester.getCenter(find.text('第一段。')));
      await tester.pump();
      expect(_fade(tester, 0).opacity, 1);
      expect(_shield(tester, 0).blocking, isFalse);
      expect(_fade(tester, 1).opacity, 0);
      expect(_fade(tester, 2).opacity, 0);
      expect(_rowFill(tester, 0), AppThemeColors.light.hover);
      await mouse.moveTo(tester.getCenter(_copyButton(0)));
      await tester.pump();
      await tester.tap(_copyButton(0));
      await tester.pump();
      await tester.pump();
      expect(probe.copies, ['第一段。第二段。第三段。', '第一段。']);
      expect(_copyIcon(tester, 0).icon, Icons.check_rounded);
      await tester.pump(const Duration(milliseconds: 1300));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'hidden copy button keeps its label and semantics tap but ignores pointer taps',
    (tester) async {
      final probe = _mockClipboard(tester);
      final mouse = await _createMouse(tester);
      final segments = _segments([
        (0, 1000, '第一段。'),
        (1000, 2000, '第二段。'),
        (237000, 238000, '第三段。'),
      ]);
      await _pumpReader(
        tester,
        RecordingTextReader(
          text: '第一段。\n第二段。\n第三段。',
          live: false,
          segments: segments,
        ),
      );
      final handle = tester.ensureSemantics();
      await tester.pump();
      SemanticsData data() =>
          tester.getSemantics(_copyButton(2)).getSemanticsData();
      expect(data().label, '复制第 3 段，时间 03:57');
      expect(data().tooltip, _zhCopySegment);
      expect(data().flagsCollection.isButton, isTrue);
      expect(data().flagsCollection.isEnabled, ui.Tristate.isTrue);
      expect(
        data().hasAction(SemanticsAction.tap),
        isTrue,
        reason:
            'a control that is only invisible to the pointer stays activatable '
            'from assistive technology',
      );
      expect(find.bySemanticsLabel('复制第 3 段，时间 03:57'), findsOneWidget);
      expect(_shield(tester, 2).blocking, isTrue);
      await tester.tapAt(tester.getCenter(_copyButton(2)));
      await tester.pump();
      await tester.pump();
      expect(
        probe.copies,
        isEmpty,
        reason: 'a pointer tap on the hidden button does not copy',
      );

      // Assistive technology activation: a semantics tap on the hidden node
      // copies the segment, and the success check is shown.
      tester.semantics.tap(find.semantics.byLabel('复制第 3 段，时间 03:57'));
      await tester.pump();
      await tester.pump();
      expect(probe.copies, ['第三段。']);
      expect(_copyIcon(tester, 2).icon, Icons.check_rounded);
      expect(data().tooltip, _zhCopied);
      expect(data().label, '复制第 3 段，时间 03:57');
      // The row is not hovered: once the success state ends the button hides
      // again and is back to blocking the pointer only.
      await tester.pump(const Duration(milliseconds: 1300));
      expect(_shield(tester, 2).blocking, isTrue);
      expect(data().hasAction(SemanticsAction.tap), isTrue);
      expect(data().tooltip, _zhCopySegment);

      // Pointer reveal: a hovered button is also hit-testable for the pointer.
      await mouse.moveTo(tester.getCenter(_copyButton(2)));
      await tester.pumpAndSettle();
      expect(_shield(tester, 2).blocking, isFalse);
      expect(data().label, '复制第 3 段，时间 03:57');
      tester.semantics.tap(find.semantics.byLabel('复制第 3 段，时间 03:57'));
      await tester.pump();
      await tester.pump();
      expect(probe.copies, ['第三段。', '第三段。']);
      expect(_copyIcon(tester, 2).icon, Icons.check_rounded);
      expect(data().tooltip, _zhCopied);
      expect(data().label, '复制第 3 段，时间 03:57');
      expect(data().hasAction(SemanticsAction.tap), isTrue);
      await tester.pump(const Duration(milliseconds: 1300));
      expect(_copyButtonWidget(tester, 2).tooltip, _zhCopySegment);
      expect(data().tooltip, _zhCopySegment);
      handle.dispose();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('plain text and translation readers have no copy buttons', (
    tester,
  ) async {
    Finder copyKeys() => find.byWidgetPredicate(
      (widget) =>
          widget.key is ValueKey<String> &&
          (widget.key! as ValueKey<String>).value.startsWith(
            'transcript-segment-copy-',
          ),
    );
    await _pumpReader(
      tester,
      const RecordingTextReader(
        text: 'Plain paragraph one.\n\nPlain paragraph two.',
        live: false,
      ),
    );
    expect(find.text('Plain paragraph one.'), findsOneWidget);
    expect(find.text('Plain paragraph two.'), findsOneWidget);
    expect(copyKeys(), findsNothing);
    expect(find.byType(OverflowBox), findsNothing);
    expect(find.byType(AnimatedOpacity), findsNothing);
    expect(find.byIcon(Icons.copy_outlined), findsNothing);
    expect(find.byType(IconButton), findsNothing);

    const path = '/tmp/903.opus';
    const reference = RecordingReference(fileId: 903, path: path);
    final c = _CopyController();
    addTearDown(c.dispose);
    c.views[reference.key] = RecordingViewData(
      reference: reference,
      path: path,
      title: '翻译测试',
      text: '甲段。\n\n乙段。',
      segments: _segments([(0, 1000, '甲段。'), (1000, 2000, '乙段。')]),
      translation: const RecordingTranslation(
        text: 'Translated paragraph one.\n\nTranslated paragraph two.',
        sourceLanguage: 'zh',
        targetLanguage: 'en',
        provider: SttProvider.apple,
        sourceRevision: 1,
      ),
    );
    await _pumpDetail(
      tester,
      c,
      (_) => const RecordingDetailScreen(reference: reference, embedded: true),
    );
    expect(
      _copyButton(0),
      findsOneWidget,
      reason: 'source segments keep their copy buttons',
    );
    expect(_copyButton(1), findsOneWidget);
    await tester.tap(find.text('译文'));
    await tester.pumpAndSettle();
    final translationReader = find.byKey(const ValueKey('translation-reader'));
    expect(translationReader, findsOneWidget);
    expect(copyKeys(), findsNothing);
    expect(
      find.descendant(of: translationReader, matching: find.byType(IconButton)),
      findsNothing,
    );
    expect(
      find.descendant(
        of: translationReader,
        matching: find.byType(OverflowBox),
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: translationReader,
        matching: find.byType(AnimatedOpacity),
      ),
      findsNothing,
    );
    expect(find.text('Translated paragraph one.'), findsOneWidget);
    await tester.tap(find.text('原文'));
    await tester.pumpAndSettle();
    expect(_copyButton(0), findsOneWidget);
    expect(_copyButton(1), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('reduce motion switches copy state without animation', (
    tester,
  ) async {
    final probe = _mockClipboard(tester);
    final mouse = await _createMouse(tester);
    final segments = _segments([(0, 1000, '第一段。'), (1000, 2000, '第二段。')]);
    await _pumpReader(
      tester,
      RecordingTextReader(text: '第一段。\n第二段。', live: false, segments: segments),
      disableAnimations: true,
    );
    await mouse.moveTo(tester.getCenter(_row(0)));
    await tester.pump();
    expect(_fade(tester, 0).duration, Duration.zero);
    expect(_fade(tester, 0).alwaysIncludeSemantics, isTrue);
    expect(_fade(tester, 0).opacity, 1);
    expect(_renderedOpacity(tester, 0), 1);
    await mouse.moveTo(const Offset(2, 2));
    await tester.pump();
    expect(_fade(tester, 0).duration, Duration.zero);
    expect(_fade(tester, 0).opacity, 0);
    expect(_renderedOpacity(tester, 0), 0);
    await mouse.moveTo(tester.getCenter(_copyButton(0)));
    await tester.pump();
    await tester.tap(_copyButton(0));
    await tester.pump();
    await tester.pump();
    expect(probe.copies, ['第一段。']);
    expect(_fade(tester, 0).opacity, 1);
    expect(_renderedOpacity(tester, 0), 1);
    await mouse.moveTo(const Offset(2, 2));
    await tester.pump();
    expect(
      _fade(tester, 0).opacity,
      1,
      reason: 'the copied state keeps the button visible without hover',
    );
    expect(_renderedOpacity(tester, 0), 1);
    await tester.pump(const Duration(milliseconds: 1200));
    expect(_fade(tester, 0).opacity, 0);
    expect(_fade(tester, 0).duration, Duration.zero);
    expect(_renderedOpacity(tester, 0), 0);
    expect(_shield(tester, 0).blocking, isTrue);
    // With motion enabled the reveal and hide use the 80 ms / 120 ms tokens.
    await _pumpReader(
      tester,
      RecordingTextReader(text: '第一段。\n第二段。', live: false, segments: segments),
      disableAnimations: false,
    );
    await mouse.moveTo(tester.getCenter(_row(0)));
    await tester.pump();
    expect(_fade(tester, 0).opacity, 1);
    expect(_fade(tester, 0).duration, AppMotion.quick);
    await tester.pump(const Duration(milliseconds: 80));
    await mouse.moveTo(const Offset(2, 2));
    await tester.pump();
    expect(_fade(tester, 0).opacity, 0);
    expect(_fade(tester, 0).duration, AppMotion.standard);
    await tester.pump(const Duration(milliseconds: 120));
    expect(_renderedOpacity(tester, 0), 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'semantics labels carry the ordinal and timestamp in both locales',
    (tester) async {
      final probe = _mockClipboard(tester);
      final mouse = await _createMouse(tester);
      final segments = _segments([
        (0, 1000, '第一段。'),
        (1000, 2000, '第二段。'),
        (237000, 238000, '第三段。'),
      ]);
      final handle = tester.ensureSemantics();
      for (final (locale, label, copyTip, copiedTip) in const [
        (AppLocale.zh, '复制第 3 段，时间 03:57', '复制此段', '已复制'),
        (
          AppLocale.en,
          'Copy segment 3, time 03:57',
          'Copy this segment',
          'Copied',
        ),
      ]) {
        await _pumpReader(
          tester,
          RecordingTextReader(
            text: '第一段。\n第二段。\n第三段。',
            live: false,
            segments: segments,
          ),
          locale: locale,
        );
        await tester.pump();
        final data = tester.getSemantics(_copyButton(2)).getSemanticsData();
        expect(data.label, label, reason: '${locale.persistedName} label');
        expect(data.tooltip, copyTip);
        expect(find.bySemanticsLabel(label), findsOneWidget);
        await mouse.moveTo(tester.getCenter(_copyButton(2)));
        await tester.pumpAndSettle();
        await tester.tap(_copyButton(2));
        await tester.pump();
        await tester.pump();
        expect(probe.copies.last, '第三段。');
        expect(_copyButtonWidget(tester, 2).tooltip, copiedTip);
        final copiedData = tester
            .getSemantics(_copyButton(2))
            .getSemanticsData();
        expect(copiedData.label, label);
        expect(copiedData.tooltip, copiedTip);
        await tester.pump(const Duration(milliseconds: 1300));
        expect(_copyButtonWidget(tester, 2).tooltip, copyTip);
      }
      handle.dispose();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'zh and en light and dark at 1.0 1.3 2.0 scales overflow nothing at 320 pt',
    (tester) async {
      const zhLong = '这是一段很长的文字稿内容，用来检查窄窗口和大字号下正文换行不会溢出，也不会把复制按钮挤出分段行。';
      const enLong =
          'This is a long transcript segment used to check that wrapping '
          'never overflows at narrow widths and large text scales.';
      late TestGesture mouse;
      var firstHover = true;
      for (final locale in const [AppLocale.zh, AppLocale.en]) {
        for (final theme in [AppTheme.light, AppTheme.dark]) {
          for (final scale in const [1.0, 1.3, 2.0]) {
            for (final reduceMotion in const [false, true]) {
              final longText = locale == AppLocale.zh ? zhLong : enLong;
              final shortText = locale == AppLocale.zh ? '短句。' : 'Hi.';
              final segments = _segments([
                (0, 1000, shortText),
                (3930000, 3935000, longText),
              ]);
              await _pumpReader(
                tester,
                RecordingTextReader(
                  text: '$shortText\n$longText',
                  live: false,
                  segments: segments,
                ),
                theme: theme,
                scale: scale,
                size: const Size(320, 400),
                disableAnimations: reduceMotion,
                locale: locale,
              );
              final reason =
                  '${locale.persistedName} ${theme.brightness.name} '
                  '${scale}x reduceMotion=$reduceMotion';
              final lineHeight = 16 * scale * 26 / 16;
              final renderedLineHeight = _singleLineTextHeight(
                tester,
                find.text(shortText),
              );
              expect(
                renderedLineHeight,
                closeTo(lineHeight, 0.5),
                reason: reason,
              );
              for (final index in [0, 1]) {
                expect(
                  tester.getSize(_copyButton(index)),
                  const Size(28, 28),
                  reason: reason,
                );
                final rowRect = tester.getRect(_row(index));
                final textRect = tester.getRect(
                  find.text(segments[index].text),
                );
                expect(
                  textRect.right,
                  closeTo(rowRect.right - 48, 0.01),
                  reason: reason,
                );
                expect(textRect.width, greaterThan(0), reason: reason);
                final lines = (textRect.height / renderedLineHeight).round();
                expect(lines, greaterThanOrEqualTo(1), reason: reason);
                expect(
                  textRect.height,
                  closeTo(lines * renderedLineHeight, 0.01),
                  reason: reason,
                );
              }
              final longRect = tester.getRect(find.text(longText));
              expect(
                longRect.height,
                greaterThan(renderedLineHeight),
                reason: '$reason long row wraps',
              );
              if (firstHover) {
                firstHover = false;
                mouse = await _createMouse(tester);
              }
              await mouse.moveTo(tester.getCenter(_row(0)));
              await tester.pump();
              if (!reduceMotion) {
                await tester.pumpAndSettle();
              }
              expect(
                _renderedOpacity(tester, 0),
                1,
                reason: '$reason hover reveals the button',
              );
              expect(
                tester.getSize(_copyButton(0)),
                const Size(28, 28),
                reason: reason,
              );
              _copyButtonWidget(tester, 0).focusNode!.requestFocus();
              await tester.pump();
              await tester.pump();
              await mouse.moveTo(const Offset(2, 2));
              await tester.pump();
              if (!reduceMotion) {
                await tester.pump(const Duration(milliseconds: 150));
              }
              expect(
                _renderedOpacity(tester, 0),
                1,
                reason: '$reason focus keeps the button visible without hover',
              );
              expect(
                _shield(tester, 0).blocking,
                isFalse,
                reason: '$reason focused button stays interactive',
              );
              _copyButtonWidget(tester, 0).focusNode!.unfocus();
              await tester.pump();
              await tester.pump();
              if (!reduceMotion) {
                await tester.pump(const Duration(milliseconds: 150));
              }
              expect(
                _renderedOpacity(tester, 0),
                0,
                reason: '$reason unfocused and unhovered button hides',
              );
              expect(tester.takeException(), isNull, reason: reason);
            }
          }
        }
      }
    },
  );

  testWidgets(
    'copy icon success check focus ring and body text meet contrast thresholds',
    (tester) async {
      late TestGesture mouse;
      var firstTheme = true;
      for (final (label, theme, colors) in [
        ('light', AppTheme.light, AppThemeColors.light),
        ('dark', AppTheme.dark, AppThemeColors.dark),
      ]) {
        final position = ValueNotifier(const Duration(milliseconds: 500));
        addTearDown(position.dispose);
        final segments = _segments([
          (0, 1000, '第一段。'),
          (1000, 2000, '第二段。'),
          (2000, 3000, '第三段。'),
        ]);
        final probe = _mockClipboard(tester);
        await _pumpReader(
          tester,
          RecordingTextReader(
            text: '第一段。\n第二段。\n第三段。',
            live: false,
            segments: segments,
            playbackPosition: position,
          ),
          theme: theme,
        );
        // Settle the ButtonStyleButton's inner AnimatedTheme so its IconTheme
        // reflects the active theme before colors are inspected.
        await tester.pumpAndSettle();
        if (firstTheme) {
          firstTheme = false;
          mouse = await _createMouse(tester);
        }
        // Token pairs on the painted row backgrounds.
        expect(
          _contrastRatio(colors.textSecondary, colors.bgWindow),
          greaterThanOrEqualTo(4.5),
          reason: '$label default icon on bgWindow',
        );
        expect(
          _contrastRatio(colors.textSecondary, colors.hover),
          greaterThanOrEqualTo(4.5),
          reason: '$label default icon on hover',
        );
        expect(
          _contrastRatio(colors.textSecondary, colors.readingHighlight),
          greaterThanOrEqualTo(4.5),
          reason: '$label default icon on readingHighlight',
        );
        expect(
          _contrastRatio(colors.success, colors.bgWindow),
          greaterThanOrEqualTo(4.5),
          reason: '$label success check on bgWindow',
        );
        expect(
          _contrastRatio(colors.success, colors.readingHighlight),
          greaterThanOrEqualTo(4.5),
          reason: '$label success check on readingHighlight',
        );
        expect(
          _contrastRatio(colors.focus, colors.bgWindow),
          greaterThanOrEqualTo(3),
          reason: '$label focus ring on bgWindow',
        );
        expect(
          _contrastRatio(colors.focus, colors.hover),
          greaterThanOrEqualTo(3),
          reason: '$label focus ring on hover',
        );
        expect(
          _contrastRatio(colors.focus, colors.readingHighlight),
          greaterThanOrEqualTo(3),
          reason: '$label focus ring on readingHighlight',
        );
        expect(
          _contrastRatio(colors.textBody, colors.bgWindow),
          greaterThanOrEqualTo(4.5),
          reason: '$label body on bgWindow',
        );
        expect(
          _contrastRatio(colors.textBody, colors.hover),
          greaterThanOrEqualTo(4.5),
          reason: '$label body on hover',
        );
        expect(_rowFill(tester, 0), colors.readingHighlight, reason: label);
        expect(_rowFill(tester, 1), isNull, reason: label);
        final bodyColor = tester.widget<Text>(find.text('第二段。')).style!.color;
        expect(bodyColor, colors.textBody, reason: label);
        final inkFinder = find.descendant(
          of: _row(1),
          matching: find.byType(Icon),
        );
        final defaultInk = IconTheme.of(tester.element(inkFinder)).color;
        expect(defaultInk, colors.textSecondary, reason: label);
        expect(
          _contrastRatio(defaultInk!, colors.bgWindow),
          greaterThanOrEqualTo(4.5),
          reason: label,
        );
        expect(
          _contrastRatio(bodyColor!, colors.bgWindow),
          greaterThanOrEqualTo(4.5),
          reason: label,
        );
        expect(
          _contrastRatio(bodyColor, colors.hover),
          greaterThanOrEqualTo(4.5),
          reason: label,
        );
        // Hovering row 1 paints the hover fill; the icon still clears 4.5.
        await mouse.moveTo(tester.getCenter(_row(1)));
        await tester.pumpAndSettle();
        expect(_rowFill(tester, 1), colors.hover, reason: label);
        final hoverInk = IconTheme.of(tester.element(inkFinder)).color;
        expect(hoverInk, colors.textSecondary, reason: label);
        expect(
          _contrastRatio(hoverInk!, colors.hover),
          greaterThanOrEqualTo(4.5),
          reason: label,
        );
        final button = _copyButtonWidget(tester, 1);
        expect(
          button.style!.overlayColor!.resolve({WidgetState.hovered}),
          Colors.transparent,
          reason: '$label hover overlay must stay transparent',
        );
        expect(
          button.style!.overlayColor!.resolve({WidgetState.pressed}),
          Colors.transparent,
          reason: '$label pressed overlay must stay transparent',
        );
        expect(
          button.style!.overlayColor!.resolve({WidgetState.focused}),
          Colors.transparent,
          reason: '$label focus overlay must stay transparent',
        );
        expect(
          button.style!.foregroundColor!.resolve({WidgetState.hovered}),
          colors.textSecondary,
          reason: label,
        );
        // A copied row drops the hover fill so the success check paints on
        // bgWindow; the active row keeps readingHighlight under the check.
        await tester.tap(_copyButton(1));
        await tester.pump();
        await tester.pump();
        expect(probe.copies, ['第二段。']);
        expect(
          _rowFill(tester, 1),
          isNull,
          reason: '$label copied hovered row drops the hover fill',
        );
        final check = tester.widget<Icon>(
          find.descendant(of: _row(1), matching: find.byType(Icon)),
        );
        expect(check.icon, Icons.check_rounded, reason: label);
        expect(check.color, colors.success, reason: label);
        expect(
          _contrastRatio(check.color!, colors.bgWindow),
          greaterThanOrEqualTo(4.5),
          reason: label,
        );
        await mouse.moveTo(tester.getCenter(_copyButton(0)));
        await tester.pumpAndSettle();
        await tester.tap(_copyButton(0));
        await tester.pump();
        await tester.pump();
        expect(probe.copies, ['第二段。', '第一段。']);
        expect(_rowFill(tester, 0), colors.readingHighlight, reason: label);
        final activeCheck = tester.widget<Icon>(
          find.descendant(of: _row(0), matching: find.byType(Icon)),
        );
        expect(activeCheck.icon, Icons.check_rounded, reason: label);
        expect(activeCheck.color, colors.success, reason: label);
        expect(
          _contrastRatio(activeCheck.color!, colors.readingHighlight),
          greaterThanOrEqualTo(4.5),
          reason: label,
        );
        // The focus ring keeps 3:1 on every row background.
        final focused = _copyButtonWidget(tester, 2).focusNode!;
        focused.requestFocus();
        await tester.pump();
        await tester.pump();
        final ring = _buttonShape(tester, 2).side;
        expect(ring.color, colors.focus, reason: label);
        expect(ring.width, 2, reason: label);
        expect(
          _contrastRatio(ring.color, colors.bgWindow),
          greaterThanOrEqualTo(3),
          reason: label,
        );
        expect(
          _contrastRatio(ring.color, colors.hover),
          greaterThanOrEqualTo(3),
          reason: label,
        );
        expect(
          _contrastRatio(ring.color, colors.readingHighlight),
          greaterThanOrEqualTo(3),
          reason: label,
        );
        await tester.pump(const Duration(milliseconds: 1300));
        focused.unfocus();
        await tester.pump();
        await tester.pump();
        expect(tester.takeException(), isNull, reason: label);
      }
    },
  );

  testWidgets(
    'pressing the copy button keeps it and the row hover visible until release',
    (tester) async {
      final probe = _mockClipboard(tester);
      final mouse = await _createMouse(tester);
      final segments = _segments([(0, 1000, '第一段。'), (1000, 2000, '第二段。')]);

      Future<void> check(bool reduceMotion) async {
        await _pumpReader(
          tester,
          RecordingTextReader(
            text: '第一段。\n第二段。',
            live: false,
            segments: segments,
          ),
          disableAnimations: reduceMotion,
        );
        final reason = 'reduceMotion $reduceMotion';
        probe.copies.clear();
        await mouse.moveTo(const Offset(2, 2));
        await tester.pump();
        await mouse.moveTo(tester.getCenter(_copyButton(0)));
        await tester.pumpAndSettle();
        expect(_renderedOpacity(tester, 0), closeTo(1, 1e-6), reason: reason);
        final fill = _rowFill(tester, 0);
        expect(fill, AppThemeColors.light.hover, reason: reason);
        final textRect = tester.getRect(find.text('第一段。'));

        // Pointer down on the button: the reader suppresses hover for every
        // primary press, but a press on the button must not hide the button
        // or drop the row fill while it is held.
        await mouse.down(tester.getCenter(_copyButton(0)));
        await tester.pump();
        expect(_fade(tester, 0).opacity, 1, reason: '$reason: stays revealed');
        expect(_shield(tester, 0).blocking, isFalse, reason: reason);
        expect(_rowFill(tester, 0), fill, reason: '$reason: hover fill stays');
        await tester.pump(const Duration(milliseconds: 60));
        expect(
          _renderedOpacity(tester, 0),
          closeTo(1, 1e-6),
          reason: '$reason: no fade during the press',
        );
        expect(probe.copies, isEmpty, reason: '$reason: release copies');
        expect(
          _fade(tester, 1).opacity,
          0,
          reason: '$reason: other row hidden',
        );
        expect(tester.getRect(find.text('第一段。')), textRect, reason: reason);

        // Release copies; the success check keeps the row visible.
        await mouse.up();
        await tester.pump();
        await tester.pump();
        expect(probe.copies, ['第一段。'], reason: reason);
        expect(_copyIcon(tester, 0).icon, Icons.check_rounded, reason: reason);
        expect(_renderedOpacity(tester, 0), closeTo(1, 1e-6), reason: reason);
        expect(tester.getRect(find.text('第一段。')), textRect, reason: reason);

        await mouse.moveTo(const Offset(2, 2));
        await tester.pump(const Duration(milliseconds: 1300));
        expect(_copyIcon(tester, 0).icon, Icons.copy_outlined, reason: reason);
        expect(tester.takeException(), isNull, reason: reason);
      }

      await check(false);
      await check(true);
    },
  );

  testWidgets(
    'the whole 28 pt button is clickable at every text scale and rows keep their height',
    (tester) async {
      final probe = _mockClipboard(tester);
      final mouse = await _createMouse(tester);
      const short = '第一段。';
      const long = '第二段比较长，在窄窗口里会折成多行，用来确认首行对齐与整行高度都不受复制按钮影响。';
      final segments = _segments([(0, 1000, short), (1000, 9000, long)]);
      for (final scale in const [1.0, 1.05, 1.3, 2.0]) {
        await _pumpReader(
          tester,
          RecordingTextReader(
            text: '$short\n$long',
            live: false,
            segments: segments,
          ),
          scale: scale,
          size: const Size(320, 400),
        );
        final lineHeight = 16 * scale * 26 / 16;
        final lineBox = _singleLineTextHeight(tester, find.text(short));
        await mouse.moveTo(const Offset(1, 1));
        await tester.pump();
        for (final index in [0, 1]) {
          final text = index == 0 ? short : long;
          final rowRect = tester.getRect(_row(index));
          final textRect = tester.getRect(find.text(text));
          final lines = (textRect.height / lineBox).round();
          final reason = 'scale $scale row $index';
          // The row keeps the height it had before the button's hit box was
          // enlarged: its text plus the vertical padding, or the unrounded
          // line box of the reserved cell when the engine rounds a scaled
          // line box down. The 2 pt the button needs beyond a short line box
          // comes out of the padding, never out of the row.
          expect(
            rowRect.height,
            closeTo(math.max(lines * lineBox, lineHeight) + 8, 0.01),
            reason: '$reason row height',
          );
          expect(textRect.top, closeTo(rowRect.top + 4, 0.01), reason: reason);
          _expectRowAgainstBefore(rowRect.height, true, lines, lineBox, reason);

          // Every painted pixel of the button hit-tests to it, and a real
          // click on the very top edge copies.
          await _expectWholeButtonClickable(
            tester,
            mouse,
            probe,
            index,
            text: text,
            textTop: 4,
            lineHeight: lineHeight,
            reason: reason,
          );
        }
        expect(tester.takeException(), isNull, reason: 'scale $scale');
      }
      expect(probe.copies, [
        short,
        long,
        short,
        long,
        short,
        long,
        short,
        long,
      ]);
    },
  );

  testWidgets(
    'a failed press while the check shows replaces it with the failure notice',
    (tester) async {
      final probe = _mockClipboard(tester);
      final mouse = await _createMouse(tester);
      final segments = _segments([(0, 1000, '第一段。')]);
      await _pumpReader(
        tester,
        RecordingTextReader(text: '第一段。', live: false, segments: segments),
      );
      await mouse.moveTo(tester.getCenter(_copyButton(0)));
      await tester.pumpAndSettle();
      await tester.tap(_copyButton(0));
      await tester.pump();
      await tester.pump();
      expect(probe.copies, ['第一段。']);
      expect(_copyIcon(tester, 0).icon, Icons.check_rounded);
      expect(_copyButtonWidget(tester, 0).tooltip, _zhCopied);

      // The next press fails inside the 1.2 s window.
      probe.fail = true;
      await tester.tap(_copyButton(0));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(probe.setDataCalls, 2);
      expect(probe.copies, ['第一段。'], reason: 'the failed write copies nothing');
      expect(
        _copyIcon(tester, 0).icon,
        Icons.copy_outlined,
        reason: 'a failed press must not keep the success check',
      );
      expect(_copyIcon(tester, 0).color, isNull);
      expect(_copyButtonWidget(tester, 0).tooltip, _zhCopySegment);
      expect(find.text(_zhCopyFailed), findsOneWidget);
      expect(find.text(_zhCopied), findsNothing);
      // The original timer would have reverted the icon here anyway; nothing
      // brings the check back.
      await tester.pump(const Duration(milliseconds: 1300));
      expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
      expect(_copyButtonWidget(tester, 0).tooltip, _zhCopySegment);
      expect(find.byIcon(Icons.check_rounded), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a malformed clipboard reply reports the failure instead of throwing',
    (tester) async {
      final mouse = await _createMouse(tester);
      final segments = _segments([(0, 1000, '第一段。')]);
      await _pumpReader(
        tester,
        RecordingTextReader(text: '第一段。', live: false, segments: segments),
      );
      await mouse.moveTo(tester.getCenter(_copyButton(0)));
      await tester.pumpAndSettle();
      // The platform channel is optional: a missing plugin answers null and
      // counts as success. What can still fail is a reply that is not a valid
      // envelope: that surfaces as a FormatException, not a PlatformException.
      // Installed after the app is up so only the copy call sees it.
      const codec = JSONMethodCodec();
      tester.binding.defaultBinaryMessenger.setMockMessageHandler(
        SystemChannels.platform.name,
        (ByteData? message) async =>
            codec.decodeMethodCall(message!).method == 'Clipboard.setData'
            ? ByteData.sublistView(Uint8List.fromList(const [0x5B, 0x5D]))
            : codec.encodeSuccessEnvelope(null),
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMessageHandler(
          SystemChannels.platform.name,
          null,
        ),
      );
      await tester.tap(_copyButton(0));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(_zhCopyFailed), findsOneWidget);
      expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
      expect(find.byIcon(Icons.check_rounded), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a clipboard failure is logged with its cause', (tester) async {
    final probe = _mockClipboard(tester);
    final mouse = await _createMouse(tester);
    final segments = _segments([(0, 1000, '第一段。')]);
    await _pumpReader(
      tester,
      RecordingTextReader(text: '第一段。', live: false, segments: segments),
    );
    final original = debugPrint;
    final lines = <String>[];
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) lines.add(message);
    };
    addTearDown(() => debugPrint = original);
    await mouse.moveTo(tester.getCenter(_copyButton(0)));
    await tester.pumpAndSettle();
    probe.fail = true;
    await tester.tap(_copyButton(0));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final logged = lines.where(
      (line) => line.startsWith('[App] copy transcript segment: '),
    );
    expect(logged, hasLength(1));
    expect(logged.single, contains('ClipboardWriteFailed'));
    expect(find.text(_zhCopyFailed), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'releasing a press after its reader or rows went away raises nothing',
    (tester) async {
      final probe = _mockClipboard(tester);
      final mouse = await _createMouse(tester);
      const text = '第一段。\n第二段。';
      var segments = _segments([(0, 1000, '第一段。'), (1000, 2000, '第二段。')]);
      var showReader = true;
      late StateSetter setHostState;
      for (final held in const ['copy button', 'row text']) {
        for (final gone in const ['reader', 'rows']) {
          final reason = 'held $held, $gone gone';
          segments = _segments([(0, 1000, '第一段。'), (1000, 2000, '第二段。')]);
          showReader = true;
          await _pumpReaderHost(tester, (setState) {
            setHostState = setState;
            return showReader
                ? RecordingTextReader(
                    key: const ValueKey('reader'),
                    text: text,
                    live: false,
                    segments: segments,
                  )
                : const SizedBox();
          });
          await mouse.moveTo(const Offset(2, 2));
          await tester.pump();
          final target = held == 'copy button'
              ? tester.getCenter(_copyButton(0))
              : tester.getCenter(find.text('第一段。'));
          await mouse.moveTo(target);
          await tester.pumpAndSettle();
          await mouse.down(target);
          await tester.pump();
          expect(probe.copies, isEmpty, reason: '$reason: a press copies');

          // The press is still held while what it started in disappears: the
          // rows are replaced, or the whole reader leaves the tree.
          setHostState(() {
            if (gone == 'reader') {
              showReader = false;
            } else {
              segments = <TranscriptSegment>[];
            }
          });
          await tester.pump();
          await tester.pump();
          expect(_row(0), findsNothing, reason: '$reason: the row is gone');

          // The release still travels down the press's old hit path.
          await mouse.up();
          await tester.pump();
          await tester.pump();
          expect(tester.takeException(), isNull, reason: reason);
          expect(probe.copies, isEmpty, reason: '$reason: no copy');
          await mouse.moveTo(const Offset(2, 2));
          await tester.pump();
        }
      }

      // The same inside the detail screen: holding the copy button while the
      // recording switches, which remounts the reader and its rows.
      const detailText = '第一段。\n\n第二段。';
      const refA = RecordingReference(fileId: 401, path: '/tmp/401.opus');
      const refB = RecordingReference(fileId: 402, path: '/tmp/402.opus');
      final c = _CopyController();
      addTearDown(c.dispose);
      for (final ref in const [refA, refB]) {
        c.views[ref.key] = RecordingViewData(
          reference: ref,
          path: ref.path,
          title: 'title',
          text: detailText,
          segments: _segments([(0, 1000, '第一段。'), (4000, 5000, '第二段。')]),
        );
      }
      var current = refA;
      await _pumpDetail(tester, c, (setState) {
        setHostState = setState;
        return RecordingDetailScreen(reference: current, embedded: true);
      });
      final button = tester.getCenter(_copyButton(0));
      await mouse.moveTo(button);
      await tester.pumpAndSettle();
      await mouse.down(button);
      await tester.pump();
      setHostState(() {
        current = refB;
      });
      await tester.pump();
      await tester.pump();
      expect(
        find.byKey(ValueKey('recording-detail-${refB.key}')),
        findsOneWidget,
      );
      await mouse.up();
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(probe.copies, isEmpty);
      expect(find.byIcon(Icons.check_rounded), findsNothing);
    },
  );

  testWidgets(
    'a clipboard failure that lands after a recording switch still shows its notice',
    (tester) async {
      final probe = _mockClipboard(tester);
      final mouse = await _createMouse(tester);
      const text = '第一段。\n\n第二段。';
      const refA = RecordingReference(fileId: 401, path: '/tmp/401.opus');
      const refB = RecordingReference(fileId: 402, path: '/tmp/402.opus');
      final c = _CopyController();
      addTearDown(c.dispose);
      for (final ref in const [refA, refB]) {
        c.views[ref.key] = RecordingViewData(
          reference: ref,
          path: ref.path,
          title: 'title',
          text: text,
          segments: _segments([(0, 1000, '第一段。'), (4000, 5000, '第二段。')]),
        );
      }
      var current = refA;
      late StateSetter setHostState;
      await _pumpDetail(tester, c, (setState) {
        setHostState = setState;
        return RecordingDetailScreen(reference: current, embedded: true);
      });
      final messenger = tester.state<ScaffoldMessengerState>(
        find.byType(ScaffoldMessenger),
      );

      for (final copiedAgain in const [false, true]) {
        final reason = 'copied again $copiedAgain';
        probe.fail = false;
        final gate = Completer<void>();
        probe.gate = gate;
        var calls = probe.setDataCalls;

        // The copy of the first segment is in flight and will fail.
        await mouse.moveTo(const Offset(2, 2));
        await tester.pump();
        await mouse.moveTo(tester.getCenter(_copyButton(0)));
        await tester.pumpAndSettle();
        await tester.tap(_copyButton(0));
        await tester.pump();
        expect(probe.setDataCalls, calls + 1, reason: reason);
        expect(find.byIcon(Icons.check_rounded), findsNothing);

        // The recording switches before the platform answers.
        setHostState(() {
          current = current == refA ? refB : refA;
        });
        await tester.pump();
        await tester.pump();

        // The other recording's first segment may be copied meanwhile.
        probe.gate = null;
        if (copiedAgain) {
          await mouse.moveTo(const Offset(2, 2));
          await tester.pump();
          await mouse.moveTo(tester.getCenter(_copyButton(0)));
          await tester.pumpAndSettle();
          await tester.tap(_copyButton(0));
          await tester.pump();
          await tester.pump();
          calls++;
          expect(
            _copyIcon(tester, 0).icon,
            Icons.check_rounded,
            reason: reason,
          );
        }

        // The first write fails now: its row is gone, the press was real.
        probe.fail = true;
        gate.complete();
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(probe.setDataCalls, calls + 1, reason: reason);
        expect(find.text(_zhCopyFailed), findsOneWidget, reason: reason);
        expect(
          _copyIcon(tester, 0).icon,
          copiedAgain ? Icons.check_rounded : Icons.copy_outlined,
          reason: '$reason: the other recording\'s row is untouched',
        );
        expect(
          _copyButtonWidget(tester, 0).tooltip,
          copiedAgain ? _zhCopied : _zhCopySegment,
          reason: '$reason: the other recording\'s row is untouched',
        );
        expect(tester.takeException(), isNull, reason: reason);

        messenger.clearSnackBars();
        await tester.pumpAndSettle();
        await mouse.moveTo(const Offset(2, 2));
        await tester.pump();
      }
      expect(probe.copies, ['第一段。']);
    },
  );

  testWidgets(
    'a failure that lands after the app left the tree is logged and raises nothing',
    (tester) async {
      final probe = _mockClipboard(tester);
      final mouse = await _createMouse(tester);
      const text = '第一段。\n\n第二段。';
      const ref = RecordingReference(fileId: 401, path: '/tmp/401.opus');
      final c = _CopyController();
      addTearDown(c.dispose);
      c.views[ref.key] = RecordingViewData(
        reference: ref,
        path: ref.path,
        title: 'title',
        text: text,
        segments: _segments([(0, 1000, '第一段。'), (4000, 5000, '第二段。')]),
      );
      await _pumpDetail(
        tester,
        c,
        (_) => RecordingDetailScreen(reference: ref, embedded: true),
      );
      final original = debugPrint;
      final lines = <String>[];
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) lines.add(message);
      };
      addTearDown(() => debugPrint = original);
      final gate = Completer<void>();
      probe
        ..gate = gate
        ..fail = false;
      await mouse.moveTo(tester.getCenter(_copyButton(0)));
      await tester.pumpAndSettle();
      await tester.tap(_copyButton(0));
      await tester.pump();
      expect(probe.setDataCalls, 1);

      // The whole app goes away before the platform answers: there is no
      // messenger left to present the notice to.
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      probe.fail = true;
      gate.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        lines.where(
          (line) => line.startsWith('[App] copy transcript segment: '),
        ),
        hasLength(1),
        reason: 'the failure is still logged',
      );
      expect(find.text(_zhCopyFailed), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a superseded press neither changes the row nor reports its outcome',
    (tester) async {
      final probe = _mockClipboard(tester);
      final mouse = await _createMouse(tester);
      final segments = _segments([(0, 1000, '第一段。')]);
      await _pumpReader(
        tester,
        RecordingTextReader(text: '第一段。', live: false, segments: segments),
      );
      await mouse.moveTo(tester.getCenter(_copyButton(0)));
      await tester.pumpAndSettle();

      // The first press is in flight and will fail; the second one succeeds
      // before it.
      probe.fail = false;
      final failing = Completer<void>();
      probe.gate = failing;
      await tester.tap(_copyButton(0));
      await tester.pump();
      expect(probe.setDataCalls, 1);
      probe.gate = null;
      await tester.tap(_copyButton(0));
      await tester.pump();
      await tester.pump();
      expect(probe.copies, ['第一段。']);
      expect(_copyIcon(tester, 0).icon, Icons.check_rounded);
      expect(_copyButtonWidget(tester, 0).tooltip, _zhCopied);
      // The older press fails now: it must not undo the newer success.
      probe.fail = true;
      failing.complete();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        _copyIcon(tester, 0).icon,
        Icons.check_rounded,
        reason: 'the older failure does not clear the newer check',
      );
      expect(_copyButtonWidget(tester, 0).tooltip, _zhCopied);
      expect(find.text(_zhCopyFailed), findsNothing);
      await tester.pump(const Duration(milliseconds: 1300));
      expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);

      // The reverse: the first press is in flight and will succeed; the
      // second one fails before it.
      probe.fail = false;
      final succeeding = Completer<void>();
      probe.gate = succeeding;
      await tester.tap(_copyButton(0));
      await tester.pump();
      expect(probe.setDataCalls, 3);
      probe.gate = null;
      probe.fail = true;
      await tester.tap(_copyButton(0));
      await tester.pump();
      await tester.pump();
      expect(find.text(_zhCopyFailed), findsOneWidget);
      expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
      // The older press succeeds now: it must not claim the copy next to the
      // failure notice of the newer press.
      probe.fail = false;
      succeeding.complete();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byIcon(Icons.check_rounded), findsNothing);
      expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
      expect(_copyButtonWidget(tester, 0).tooltip, _zhCopySegment);
      expect(find.text(_zhCopyFailed), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a successful copy that lands after its row went away raises nothing',
    (tester) async {
      final probe = _mockClipboard(tester);
      final mouse = await _createMouse(tester);
      const text = '第一段。\n第二段。';
      var segments = _segments([(0, 1000, '第一段。'), (1000, 2000, '第二段。')]);
      var showReader = true;
      late StateSetter setHostState;
      for (final gone in const ['reader', 'rows']) {
        segments = _segments([(0, 1000, '第一段。'), (1000, 2000, '第二段。')]);
        showReader = true;
        await _pumpReaderHost(tester, (setState) {
          setHostState = setState;
          return showReader
              ? RecordingTextReader(
                  key: const ValueKey('reader'),
                  text: text,
                  live: false,
                  segments: segments,
                )
              : const SizedBox();
        });
        await mouse.moveTo(const Offset(2, 2));
        await tester.pump();
        await mouse.moveTo(tester.getCenter(_copyButton(0)));
        await tester.pumpAndSettle();
        final gate = Completer<void>();
        probe.gate = gate;
        await tester.tap(_copyButton(0));
        await tester.pump();
        setHostState(() {
          if (gone == 'reader') {
            showReader = false;
          } else {
            segments = <TranscriptSegment>[];
          }
        });
        await tester.pump();
        await tester.pump();

        // The write succeeds now. Its row cannot show the check any more and
        // must not be touched.
        gate.complete();
        await tester.pump();
        await tester.pump();
        expect(probe.copies, hasLength(gone == 'reader' ? 1 : 2));
        expect(find.byIcon(Icons.check_rounded), findsNothing);
        expect(tester.takeException(), isNull, reason: '$gone gone');
        await mouse.moveTo(const Offset(2, 2));
        await tester.pump();
      }

      // The same with the whole app gone.
      const detailText = '第一段。\n\n第二段。';
      const ref = RecordingReference(fileId: 401, path: '/tmp/401.opus');
      final c = _CopyController();
      addTearDown(c.dispose);
      c.views[ref.key] = RecordingViewData(
        reference: ref,
        path: ref.path,
        title: 'title',
        text: detailText,
        segments: _segments([(0, 1000, '第一段。'), (4000, 5000, '第二段。')]),
      );
      await _pumpDetail(
        tester,
        c,
        (_) => RecordingDetailScreen(reference: ref, embedded: true),
      );
      final gate = Completer<void>();
      probe.gate = gate;
      await mouse.moveTo(tester.getCenter(_copyButton(0)));
      await tester.pumpAndSettle();
      await tester.tap(_copyButton(0));
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      gate.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(probe.copies, hasLength(3));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a success or a showing check never lands on text that was replaced meanwhile',
    (tester) async {
      final probe = _mockClipboard(tester);
      final mouse = await _createMouse(tester);
      var segments = <TranscriptSegment>[
        TranscriptSegment(startMs: 0, endMs: 1000, text: '第一段。'),
      ];
      var resetToken = 0;
      Widget? header;
      late StateSetter setHostState;
      Future<void> pumpHost() => _pumpReaderHost(tester, (setState) {
        setHostState = setState;
        return RecordingTextReader(
          key: const ValueKey('reader'),
          text: '第一段。',
          live: false,
          segments: segments,
          resetToken: resetToken,
          header: header,
        );
      });
      Future<Completer<void>> startGatedCopy(int index) async {
        await mouse.moveTo(const Offset(2, 2));
        await tester.pump();
        await mouse.moveTo(tester.getCenter(_copyButton(index)));
        await tester.pumpAndSettle();
        final gate = Completer<void>();
        probe.gate = gate;
        await tester.tap(_copyButton(index));
        await tester.pump();
        return gate;
      }

      // (a) The segment is replaced in place inside the same list instance:
      // same text, same index, so only the segment instance differs.
      await pumpHost();
      var gate = await startGatedCopy(0);
      segments[0] = TranscriptSegment(
        startMs: 0,
        endMs: 1000,
        text: '改写后的第一段。',
      );
      setHostState(() {});
      await tester.pump();
      expect(find.text('改写后的第一段。'), findsOneWidget);
      gate.complete();
      await tester.pump();
      await tester.pump();
      expect(probe.copies, ['第一段。']);
      expect(find.byIcon(Icons.check_rounded), findsNothing);
      expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
      expect(_copyButtonWidget(tester, 0).tooltip, _zhCopySegment);

      // (b) A check that is already showing goes the same way.
      probe.gate = null;
      await tester.tap(_copyButton(0));
      await tester.pump();
      await tester.pump();
      expect(_copyIcon(tester, 0).icon, Icons.check_rounded);
      segments[0] = TranscriptSegment(startMs: 0, endMs: 1000, text: '再次改写。');
      setHostState(() {});
      await tester.pump();
      expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
      expect(find.byIcon(Icons.check_rounded), findsNothing);
      expect(_copyButtonWidget(tester, 0).tooltip, _zhCopySegment);

      // (c) A header inserted in front shifts the row's index while it still
      // shows the same segment instance.
      final repeated = TranscriptSegment(startMs: 0, endMs: 1000, text: '重复。');
      segments = <TranscriptSegment>[repeated, repeated];
      header = null;
      await pumpHost();
      gate = await startGatedCopy(1);
      setHostState(() {
        header = const Text('头部');
      });
      await tester.pump();
      expect(find.text('头部'), findsOneWidget);
      gate.complete();
      await tester.pump();
      await tester.pump();
      expect(find.byIcon(Icons.check_rounded), findsNothing);
      expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
      expect(_copyIcon(tester, 1).icon, Icons.copy_outlined);

      // (d) The recording switched (the detail page bumps resetToken) while
      // the text and the segment list stayed the same.
      gate = await startGatedCopy(0);
      setHostState(() {
        resetToken = 1;
      });
      await tester.pump();
      gate.complete();
      await tester.pump();
      await tester.pump();
      expect(find.byIcon(Icons.check_rounded), findsNothing);
      expect(_copyButtonWidget(tester, 0).tooltip, _zhCopySegment);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a copy that lands after its segment was replaced shows no check',
    (tester) async {
      final probe = _mockClipboard(tester);
      final mouse = await _createMouse(tester);
      var segments = _segments([(0, 1000, '第一段。')]);
      late StateSetter setHostState;
      await _pumpReaderHost(tester, (setState) {
        setHostState = setState;
        return RecordingTextReader(
          key: const ValueKey('reader'),
          text: '第一段。',
          live: false,
          segments: segments,
        );
      });
      await mouse.moveTo(tester.getCenter(_copyButton(0)));
      await tester.pumpAndSettle();
      final gate = Completer<void>();
      probe.gate = gate;
      await tester.tap(_copyButton(0));
      await tester.pump();

      // The row stays, its text is replaced while the write is in flight.
      setHostState(() {
        segments = _segments([(0, 1000, '改写后的第一段。')]);
      });
      await tester.pump();
      expect(find.text('改写后的第一段。'), findsOneWidget);
      expect(_copyButtonWidget(tester, 0).focusNode, isNotNull);

      // The write of the old text succeeds: it says nothing about the new one.
      gate.complete();
      await tester.pump();
      await tester.pump();
      expect(probe.copies, ['第一段。']);
      expect(find.byIcon(Icons.check_rounded), findsNothing);
      expect(_copyIcon(tester, 0).icon, Icons.copy_outlined);
      expect(_copyButtonWidget(tester, 0).tooltip, _zhCopySegment);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'another pointer or button does not end hover suppression under a held press',
    (tester) async {
      final probe = _mockClipboard(tester);
      final first = await _createMouse(tester);
      final second = await _createOtherMouse(tester, device: 2);
      final secondary = await _createOtherMouse(
        tester,
        device: 3,
        buttons: kSecondaryButton,
      );
      final segments = _segments([
        (0, 1000, '第一段。'),
        (1000, 2000, '第二段。'),
        (2000, 3000, '第三段。'),
      ]);
      await _pumpReader(
        tester,
        RecordingTextReader(
          text: '第一段。\n第二段。\n第三段。',
          live: false,
          segments: segments,
        ),
      );
      final button = tester.getCenter(_copyButton(0));
      final stamp1 = tester.getCenter(_timestamp(1));
      final stamp2 = tester.getCenter(_timestamp(2));
      await first.moveTo(const Offset(2, 2));
      await second.moveTo(const Offset(2, 2));
      await tester.pump();

      // One mouse presses the copy button; a second mouse presses and drags
      // another row. The timestamps are outside the selectable text, so the
      // drag selects nothing.
      await first.moveTo(button);
      await tester.pumpAndSettle();
      await first.down(button);
      await tester.pump();
      await second.moveTo(stamp1);
      await tester.pump();
      expect(
        _rowFill(tester, 1),
        isNull,
        reason: 'hover is suppressed from the press on the button',
      );
      await second.down(stamp1);
      await tester.pump();

      // The first mouse is released first: its click copies, and the row the
      // second mouse still holds shows no hover feedback.
      await first.up();
      await tester.pump();
      await tester.pump();
      expect(probe.copies, ['第一段。']);
      expect(
        _rowFill(tester, 1),
        isNull,
        reason: 'the second mouse is still pressed',
      );
      await second.moveTo(stamp2);
      await tester.pump();
      expect(
        _rowFill(tester, 2),
        isNull,
        reason: 'a drag still in progress shows no hover',
      );
      // The last release lifts the suppression.
      await second.up();
      await tester.pump();
      expect(_rowFill(tester, 2), AppThemeColors.light.hover);
      await second.moveTo(const Offset(2, 2));
      await tester.pump();

      // A secondary press of its own is a click, not a drag: it never
      // suppresses hover.
      await secondary.moveTo(stamp1);
      await tester.pump();
      expect(_rowFill(tester, 1), AppThemeColors.light.hover);
      await secondary.down(stamp1);
      await tester.pump();
      expect(
        _rowFill(tester, 1),
        AppThemeColors.light.hover,
        reason: 'a secondary press alone does not suppress hover',
      );
      await secondary.up();
      await tester.pump();

      // A secondary click is no release of the primary press on the button.
      await first.down(button);
      await tester.pump();
      await secondary.down(stamp1);
      await secondary.up();
      await tester.pump();
      await secondary.moveTo(stamp2);
      await tester.pump();
      expect(
        _rowFill(tester, 2),
        isNull,
        reason: 'the primary press on the button is still held',
      );
      await first.up();
      await tester.pump();
      await tester.pump();
      expect(_rowFill(tester, 2), AppThemeColors.light.hover);

      // A second mouse entering and then leaving the row of a held button
      // ends neither that row's hover nor the button's reveal.
      await secondary.moveTo(const Offset(2, 2));
      await second.moveTo(const Offset(2, 2));
      await tester.pump(const Duration(milliseconds: 1300));
      final copies = probe.copies.length;
      await first.moveTo(const Offset(2, 2));
      await tester.pump();
      await first.moveTo(button);
      await tester.pumpAndSettle();

      // Before any press: a second mouse entering and leaving the row another
      // mouse rests on hides nothing.
      await second.moveTo(tester.getCenter(find.text('第一段。')));
      await tester.pump();
      await second.moveTo(const Offset(2, 2));
      await tester.pump();
      expect(
        _fade(tester, 0).opacity,
        1,
        reason: 'the first mouse is still in the row',
      );
      expect(_shield(tester, 0).blocking, isFalse);

      // The other way round: the resting mouse leaves while the second one is
      // still in the row, then the second one leaves too.
      await second.moveTo(tester.getCenter(find.text('第一段。')));
      await tester.pump();
      await first.moveTo(const Offset(2, 2));
      await tester.pump();
      expect(
        _fade(tester, 0).opacity,
        1,
        reason: 'the second mouse is still in the row',
      );
      expect(_shield(tester, 0).blocking, isFalse);
      await second.moveTo(const Offset(2, 2));
      await tester.pump();
      expect(
        _fade(tester, 0).opacity,
        0,
        reason: 'no mouse is left in the row',
      );

      await first.moveTo(button);
      await tester.pumpAndSettle();

      await first.down(button);
      await tester.pump();
      await second.moveTo(tester.getCenter(find.text('第一段。')));
      await tester.pump();
      await second.moveTo(stamp1);
      await tester.pump();
      expect(
        _fade(tester, 0).opacity,
        1,
        reason: 'the mouse holding the button is still in the row',
      );
      expect(_shield(tester, 0).blocking, isFalse);
      expect(
        _rowFill(tester, 0),
        AppThemeColors.light.hover,
        reason: "one mouse leaving does not end the other one's hover",
      );
      expect(probe.copies, hasLength(copies), reason: 'no copy yet');
      await first.up();
      await tester.pump();
      await tester.pump();
      expect(probe.copies, hasLength(copies + 1));

      // The pressing mouse itself drags out of the row: the row's hover goes
      // with it, the button stays revealed until the release, and a release
      // outside the button is no click.
      await tester.pump(const Duration(milliseconds: 1300));
      await first.moveTo(const Offset(2, 2));
      await tester.pump();
      await first.moveTo(button);
      await tester.pumpAndSettle();
      await first.down(button);
      await tester.pump();
      expect(_rowFill(tester, 0), AppThemeColors.light.hover);
      await first.moveTo(stamp1);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(_rowFill(tester, 0), isNull, reason: 'the pointer left the row');
      expect(
        _fade(tester, 0).opacity,
        1,
        reason: 'a press keeps the button revealed until its release',
      );
      expect(_renderedOpacity(tester, 0), 1);
      await first.up();
      await tester.pump();
      expect(_fade(tester, 0).opacity, 0, reason: 'released');
      expect(probe.copies, hasLength(copies + 1), reason: 'no copy');
      await tester.pumpAndSettle();
      expect(_renderedOpacity(tester, 0), 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a cancelled or foreign press on the copy button ends only its own keep-visible',
    (tester) async {
      final probe = _mockClipboard(tester);
      final first = await _createMouse(tester);
      final second = await _createOtherMouse(tester, device: 2);
      final secondary = await _createOtherMouse(
        tester,
        device: 3,
        buttons: kSecondaryButton,
      );
      final segments = _segments([(0, 1000, '第一段。'), (1000, 2000, '第二段。')]);
      await _pumpReader(
        tester,
        RecordingTextReader(
          text: '第一段。\n第二段。',
          live: false,
          segments: segments,
        ),
      );
      final button = tester.getCenter(_copyButton(0));
      final stamp1 = tester.getCenter(_timestamp(1));
      await first.moveTo(const Offset(2, 2));
      await second.moveTo(const Offset(2, 2));
      await tester.pump();
      // A primary press elsewhere keeps the reader's suppression up, so from
      // here the button's own press is the only thing keeping it revealed.
      await second.moveTo(stamp1);
      await second.down(stamp1);
      await tester.pump();
      expect(
        _fade(tester, 0).opacity,
        0,
        reason: 'hidden under the press elsewhere',
      );

      // A secondary press on the held button neither takes it over nor ends
      // it; the primary release does.
      await second.up();
      await tester.pump();
      await first.moveTo(button);
      await tester.pumpAndSettle();
      final copies = probe.copies.length;
      await first.down(button);
      await tester.pump();
      await secondary.moveTo(button);
      await secondary.down(button);
      await tester.pump();
      await secondary.up();
      await tester.pump();
      expect(
        _fade(tester, 0).opacity,
        1,
        reason: 'still revealed under the primary press',
      );
      await second.down(stamp1);
      await tester.pump();
      await first.up();
      await tester.pump();
      expect(
        _fade(tester, 0).opacity,
        0,
        reason: 'its primary press ended; the other one is still held',
      );
      await second.up();
      await tester.pump();

      // A cancelled press (a system gesture taking the pointer) ends the
      // same way, without copying.
      await first.moveTo(const Offset(2, 2));
      await tester.pumpAndSettle();
      await first.moveTo(button);
      await tester.pumpAndSettle();
      await first.down(button);
      await second.down(stamp1);
      await tester.pump();
      expect(_fade(tester, 0).opacity, 1);
      await first.cancel();
      await tester.pump();
      expect(
        _fade(tester, 0).opacity,
        0,
        reason: 'the cancel ended the keep-visible of the cancelled press',
      );
      await tester.pumpAndSettle();
      expect(_renderedOpacity(tester, 0), 0);
      await second.up();
      await tester.pump();
      await first.moveTo(const Offset(2, 2));
      await tester.pump();
      await first.moveTo(button);
      await tester.pumpAndSettle();
      expect(_renderedOpacity(tester, 0), 1, reason: 'hover works again');
      expect(probe.copies, hasLength(copies));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'below scale 1.0 rows keep their height and the whole button stays clickable',
    (tester) async {
      final probe = _mockClipboard(tester);
      final mouse = await _createMouse(tester);
      const short = '第一段。';
      const long = '第二段比较长，在窄窗口里会折成多行，用来确认首行对齐与整行高度都不受复制按钮影响。';
      final segments = _segments([(0, 1000, short), (1000, 9000, long)]);
      for (final showTimestamps in const [true, false]) {
        for (final scale in const [0.95, 0.9, 0.8, 0.7, 0.5]) {
          await _pumpReader(
            tester,
            RecordingTextReader(
              text: '$short\n$long',
              live: false,
              segments: segments,
              showTimestamps: showTimestamps,
            ),
            scale: scale,
            size: const Size(320, 400),
          );
          final lineHeight = 16 * scale * 26 / 16;
          final lineBox = _singleLineTextHeight(tester, find.text(short));
          // How far the button reaches beyond the line box above and below.
          final over = math.max(0.0, (28 - lineHeight) / 2);
          await mouse.moveTo(const Offset(1, 1));
          await tester.pump();
          for (final index in [0, 1]) {
            final text = index == 0 ? short : long;
            final rowRect = tester.getRect(_row(index));
            final textRect = tester.getRect(find.text(text));
            final buttonRect = tester.getRect(_copyButton(index));
            final lines = (textRect.height / lineBox).round();
            final reason = 'timestamps $showTimestamps scale $scale row $index';
            // The row keeps the height it had without the copy column: the
            // taller of the timestamp button and the text, plus its padding.
            // Below a 20 pt line box the padding cannot give the shift back,
            // and the row grows by exactly what the button still needs.
            expect(
              rowRect.height,
              closeTo(
                math.max(
                      showTimestamps ? 26.0 : 0.0,
                      math.max(lines * lineBox, lineHeight),
                    ) +
                    2 * math.max(over, 4),
                0.01,
              ),
              reason: '$reason row height',
            );
            expect(
              textRect.top,
              closeTo(rowRect.top + math.max(over, 4), 0.01),
              reason: '$reason text top',
            );
            if (scale >= 0.77) {
              _expectRowAgainstBefore(
                rowRect.height,
                showTimestamps,
                lines,
                lineBox,
                reason,
              );
            }
            if (showTimestamps) {
              // The timestamp button keeps its place relative to the line.
              expect(
                tester.getRect(_timestamp(index)).top,
                closeTo(textRect.top, 0.01),
                reason: '$reason timestamp on the first line',
              );
            }
            expect(
              buttonRect.top,
              greaterThanOrEqualTo(rowRect.top),
              reason: '$reason button inside the row',
            );
            expect(
              buttonRect.bottom,
              lessThanOrEqualTo(rowRect.bottom),
              reason: '$reason button inside the row',
            );
            await _expectWholeButtonClickable(
              tester,
              mouse,
              probe,
              index,
              text: text,
              textTop: math.max(over, 4),
              lineHeight: lineHeight,
              reason: reason,
            );
          }
          expect(
            tester.takeException(),
            isNull,
            reason: 'timestamps $showTimestamps scale $scale',
          );
        }
      }
      // Two rows per scale, shown and hidden.
      expect(probe.copies, hasLength(2 * 5 * 2));
    },
  );
}

/// Before the copy column existed a row was as tall as the taller of the
/// timestamp button and its text, plus 8 pt of padding. The copy column never
/// makes a row shorter than that. It can be up to 1 pt taller where the engine
/// rounds a scaled line box down and the 28 pt button becomes the tallest
/// column (timestamps hidden); the cell is sized from the unrounded line box.
void _expectRowAgainstBefore(
  double rowHeight,
  bool showTimestamps,
  int lines,
  double lineBox,
  String reason,
) {
  final before = math.max(showTimestamps ? 26.0 : 0.0, lines * lineBox) + 8;
  expect(
    rowHeight,
    greaterThanOrEqualTo(before - 0.01),
    reason: '$reason vs before',
  );
  expect(rowHeight, lessThan(before + 1), reason: '$reason vs before');
}

/// Hovers the first line of the row at [index], whose top sits [textTop] below
/// the row top, then checks that every painted pixel of its copy button
/// hit-tests to it and that a click on the very top edge copies [text]. Leaves
/// the mouse outside the reader with the success check expired.
Future<void> _expectWholeButtonClickable(
  WidgetTester tester,
  TestGesture mouse,
  _ClipboardProbe probe,
  int index, {
  required String text,
  required double textTop,
  required double lineHeight,
  required String reason,
}) async {
  final rowRect = tester.getRect(_row(index));
  final buttonRect = tester.getRect(_copyButton(index));
  // Hover the first line: the centre of a tall row can be scrolled out of
  // the viewport.
  final firstLineCentre = Offset(
    rowRect.center.dx,
    rowRect.top + textTop + lineHeight / 2,
  );
  await mouse.moveTo(firstLineCentre);
  await tester.pump();
  expect(_shield(tester, index).blocking, isFalse, reason: reason);
  expect(buttonRect.width, closeTo(28, 0.01), reason: reason);
  expect(buttonRect.height, closeTo(28, 0.01), reason: reason);
  expect(
    buttonRect.center.dy,
    closeTo(firstLineCentre.dy, 0.01),
    reason: '$reason centred on the first line',
  );
  // Every painted pixel of the button hit-tests to it: half a point inside
  // each corner and each edge.
  final points = <Offset>[
    buttonRect.center,
    Offset(buttonRect.left + 0.5, buttonRect.top + 0.5),
    Offset(buttonRect.right - 0.5, buttonRect.top + 0.5),
    Offset(buttonRect.left + 0.5, buttonRect.bottom - 0.5),
    Offset(buttonRect.right - 0.5, buttonRect.bottom - 0.5),
    Offset(buttonRect.center.dx, buttonRect.top + 0.5),
    Offset(buttonRect.center.dx, buttonRect.bottom - 0.5),
    Offset(buttonRect.left + 0.5, buttonRect.center.dy),
    Offset(buttonRect.right - 0.5, buttonRect.center.dy),
  ];
  for (final point in points) {
    expect(
      _hitTestsCopyButton(tester, index, point),
      isTrue,
      reason: '$reason hit box at $point',
    );
  }
  // A real click on the very top edge of the button copies.
  final copiesBefore = probe.copies.length;
  await tester.tapAt(Offset(buttonRect.center.dx, buttonRect.top + 0.5));
  await tester.pump();
  await tester.pump();
  expect(
    probe.copies.length,
    copiesBefore + 1,
    reason: '$reason top-edge click copies',
  );
  expect(probe.copies.last, text, reason: reason);
  await mouse.moveTo(const Offset(1, 1));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 1300));
}
