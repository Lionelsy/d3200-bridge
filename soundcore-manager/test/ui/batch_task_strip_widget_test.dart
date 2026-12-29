// Widget tests for the inline batch task strip.
//
// Pins the rows (active, succeeded, partial, failed), the measured height
// contract, timings (dwell, fade, reduce motion), semantics, contrast and
// narrow / large-scale robustness of [BatchTaskStrip].

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/files_screen/batch_task_strip.dart';
import 'package:anker_recorder/ui/screens/files_screen/batch_task_view.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/timer_probe.dart';

const _titleKey = ValueKey('batch-task-strip-title');
const _counterKey = ValueKey('batch-task-strip-counter');
const _barKey = ValueKey('batch-task-strip-bar');
const _retryKey = ValueKey('batch-task-strip-retry');
const _dismissKey = ValueKey('batch-task-strip-dismiss');
const _deviceStopKey = ValueKey('device-download-stop');
const _localStopKey = ValueKey('local-transcribe-stop');

BatchTaskView _view(
  BatchTaskKind kind,
  BatchTaskPhase phase, {
  int runEpoch = 0,
  int index = 0,
  int total = 0,
  String? label,
  bool cancelRequested = false,
  int deleted = 0,
  int failed = 0,
  DeviceDeleteFailure? failure,
  bool canRetry = false,
}) => BatchTaskView(
  kind: kind,
  phase: phase,
  runEpoch: runEpoch,
  index: index,
  total: total,
  label: label,
  cancelRequested: cancelRequested,
  deleted: deleted,
  failed: failed,
  failure: failure,
  canRetry: canRetry,
);

Widget _hostApp(
  Widget child, {
  ThemeData? theme,
  Locale locale = const Locale('zh'),
  double scale = 1.0,
  bool reduceMotion = false,
  bool scroll = false,
  Size? viewSize,
}) {
  return MaterialApp(
    theme: theme ?? AppTheme.light,
    locale: locale,
    supportedLocales: AppL10n.supportedLocales,
    localizationsDelegates: AppL10n.delegates,
    builder: (context, child) {
      final media = MediaQuery.of(context);
      return MediaQuery(
        data: media.copyWith(
          size: viewSize ?? media.size,
          textScaler: TextScaler.linear(scale),
          disableAnimations: reduceMotion,
        ),
        child: child!,
      );
    },
    home: Scaffold(
      body: scroll
          ? SingleChildScrollView(
              child: Align(alignment: Alignment.topLeft, child: child),
            )
          : Align(alignment: Alignment.topLeft, child: child),
    ),
  );
}

Future<BuildContext> _pumpStrip(
  WidgetTester tester, {
  required BatchTaskView view,
  VoidCallback? onStop,
  VoidCallback? onRetry,
  VoidCallback? onDismiss,
  VoidCallback? onAutoDismiss,
  double? width = 480,
  double scale = 1.0,
  String locale = 'zh',
  Brightness brightness = Brightness.light,
  bool reduceMotion = false,
  bool scroll = false,
  Key? stripKey,
}) async {
  const size = Size(800, 600);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final strip = BatchTaskStrip(
    key: stripKey,
    view: view,
    onStop: onStop,
    onRetry: onRetry,
    onDismiss: onDismiss ?? () {},
    onAutoDismiss: onAutoDismiss,
  );
  final content = width == null ? strip : SizedBox(width: width, child: strip);
  await tester.pumpWidget(
    _hostApp(
      content,
      theme: brightness == Brightness.dark ? AppTheme.dark : AppTheme.light,
      locale: Locale(locale),
      scale: scale,
      reduceMotion: reduceMotion,
      scroll: scroll,
      viewSize: size,
    ),
  );
  await tester.pump();
  return tester.element(find.byType(BatchTaskStrip));
}

Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

Color _textColor(WidgetTester tester, Key key) =>
    tester.widget<Text>(find.byKey(key)).style!.color!;

Color _renderedLabelColor(WidgetTester tester, Key buttonKey) {
  final paragraph = tester.renderObject<RenderParagraph>(
    find.descendant(of: find.byKey(buttonKey), matching: find.byType(RichText)),
  );
  return paragraph.text.style!.color!;
}

double _effectiveOpacity(WidgetTester tester) {
  final finder = find.descendant(
    of: find.byType(BatchTaskStrip),
    matching: find.byType(AnimatedOpacity),
  );
  expect(finder, findsOneWidget);
  return tester.renderObject<RenderAnimatedOpacity>(finder).opacity.value;
}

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

void _expectActionButtonContrast(
  TextButton button,
  AppThemeColors colors,
  ThemeData theme,
  String label,
) {
  final style = button.style!;
  final foreground = style.foregroundColor!.resolve({});
  expect(foreground, colors.accentHover, reason: '$label foreground');
  expect(
    _contrastRatio(foreground!, colors.surface),
    greaterThanOrEqualTo(4.5),
    reason: '$label rest contrast',
  );
  final themeOverlay = theme.textButtonTheme.style!.overlayColor!;
  Color wash(Set<WidgetState> states) =>
      (style.overlayColor?.resolve(states) ?? themeOverlay.resolve(states)) ??
      Colors.transparent;
  final hoverInk = wash({WidgetState.hovered});
  final pressedInk = wash({WidgetState.pressed});
  expect(hoverInk.a, greaterThan(0), reason: '$label theme hover ink');
  expect(
    _contrastRatio(foreground, Color.alphaBlend(hoverInk, colors.surface)),
    greaterThanOrEqualTo(4.5),
    reason: '$label hover contrast',
  );
  expect(
    _contrastRatio(foreground, Color.alphaBlend(pressedInk, colors.surface)),
    greaterThanOrEqualTo(4.5),
    reason: '$label press contrast',
  );
}

void main() {
  testWidgets(
    'active delete strip renders title counter and fraction bar at 48 pt',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      const colors = AppThemeColors.light;
      final running = _view(
        BatchTaskKind.deviceDelete,
        BatchTaskPhase.running,
        index: 2,
        total: 5,
      );
      await _pumpStrip(tester, view: running, width: 480);

      expect(tester.getSize(find.byType(BatchTaskStrip)).height, 48);
      final title = tester.widget<Text>(find.byKey(_titleKey));
      expect(title.data, l.batchTaskDeviceDeleteRunning);
      expect(find.text(l.batchTaskDeviceDeleteRunning), findsOneWidget);
      expect(title.maxLines, 2);
      expect(title.overflow, TextOverflow.ellipsis);
      expect(title.style!.fontSize, 13);
      expect(title.style!.height, closeTo(18 / 13, 1e-9));
      expect(title.style!.fontWeight, FontWeight.w500);
      expect(title.style!.color, colors.textPrimary);

      // The in-flight item never counts as deleted.
      expect(find.text(l.batchTaskDeviceDeleteSucceeded(2)), findsNothing);
      expect(find.text(l.libraryDeletedCount(2)), findsNothing);

      final counter = tester.widget<Text>(find.byKey(_counterKey));
      expect(counter.data, '2 / 5');
      expect(counter.maxLines, 1);
      expect(counter.style!.fontSize, 13);
      expect(counter.style!.fontWeight, FontWeight.w500);
      expect(counter.style!.height, closeTo(18 / 13, 1e-9));
      expect(counter.style!.color, colors.textSecondary);
      expect(
        counter.style!.fontFeatures,
        contains(const ui.FontFeature.tabularFigures()),
      );

      final bar = tester.widget<LinearProgressIndicator>(find.byKey(_barKey));
      expect(bar.value, closeTo((2 - 1) / 5, 1e-9));
      expect(bar.minHeight, 4);
      expect(bar.backgroundColor, colors.border);
      expect(bar.color, colors.accent);
      expect(tester.getSize(find.byKey(_barKey)).height, 4);
      final clip = tester.widget<ClipRRect>(
        find
            .ancestor(of: find.byKey(_barKey), matching: find.byType(ClipRRect))
            .first,
      );
      expect(clip.borderRadius, const BorderRadius.all(Radius.circular(2)));

      // 6 pt gap between the title row and the 4 pt bar.
      expect(
        tester.getTopLeft(find.byKey(_barKey)).dy -
            tester.getBottomLeft(find.byKey(_titleKey)).dy,
        closeTo(6, 0.01),
      );

      final stripRect = tester.getRect(find.byType(BatchTaskStrip));
      expect(
        stripRect.right - tester.getRect(find.byKey(_counterKey)).right,
        closeTo(12, 0.01),
      );

      final container = tester.widget<Container>(
        find
            .descendant(
              of: find.byType(BatchTaskStrip),
              matching: find.byWidgetPredicate(
                (widget) =>
                    widget is Container &&
                    widget.decoration is BoxDecoration &&
                    (widget.decoration! as BoxDecoration).color ==
                        colors.surface,
              ),
            )
            .first,
      );
      expect(container.constraints, const BoxConstraints(minHeight: 48));
      expect(
        container.padding,
        const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.sm,
        ),
      );
      final decoration = container.decoration! as BoxDecoration;
      expect(decoration.color, colors.surface);
      expect(decoration.borderRadius, AppRadius.controlBorder);
      final foreground = container.foregroundDecoration! as BoxDecoration;
      expect(foreground.borderRadius, AppRadius.controlBorder);
      final border = foreground.border! as Border;
      expect(border.top.color, colors.border);
      expect(border.top.width, 1);

      expect(find.byKey(_retryKey), findsNothing);
      expect(find.byKey(_dismissKey), findsNothing);
      expect(find.byKey(_deviceStopKey), findsNothing);
      expect(find.byKey(_localStopKey), findsNothing);

      // Same phase progress update: the bar advances to (index - 1) / total.
      await _pumpStrip(
        tester,
        view: _view(
          BatchTaskKind.deviceDelete,
          BatchTaskPhase.running,
          index: 5,
          total: 5,
        ),
        width: 480,
      );
      expect(tester.widget<Text>(find.byKey(_counterKey)).data, '5 / 5');
      expect(
        tester.widget<LinearProgressIndicator>(find.byKey(_barKey)).value,
        closeTo(4 / 5, 1e-9),
      );
      expect(find.byKey(_titleKey), findsOneWidget);
      expect(tester.getSize(find.byType(BatchTaskStrip)).height, 48);
      await _unmount(tester);
    },
  );

  testWidgets(
    'preparing and verifying show an indeterminate bar and static under reduce motion',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      const colors = AppThemeColors.light;
      final preparing = _view(
        BatchTaskKind.deviceDelete,
        BatchTaskPhase.preparing,
      );
      await _pumpStrip(tester, view: preparing, width: 480);
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        l.batchTaskDeviceDeletePreparing,
      );
      expect(find.byKey(_counterKey), findsNothing);
      expect(
        tester.widget<LinearProgressIndicator>(find.byKey(_barKey)).value,
        isNull,
      );
      expect(tester.getSize(find.byKey(_barKey)).height, 4);
      expect(tester.getSize(find.byType(BatchTaskStrip)).height, 48);

      final verifying = _view(
        BatchTaskKind.deviceDelete,
        BatchTaskPhase.verifying,
      );
      await _pumpStrip(tester, view: verifying, width: 480);
      await tester.pump(const Duration(milliseconds: 140));
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        l.batchTaskDeviceDeleteVerifying,
      );
      expect(find.byKey(_titleKey), findsOneWidget);
      expect(find.byKey(_counterKey), findsNothing);
      expect(
        tester.widget<LinearProgressIndicator>(find.byKey(_barKey)).value,
        isNull,
      );
      expect(tester.getSize(find.byType(BatchTaskStrip)).height, 48);

      // Reduce motion: static 30 % fill instead of an animated indeterminate bar.
      await _unmount(tester);
      await _pumpStrip(tester, view: preparing, width: 480, reduceMotion: true);
      expect(
        find.descendant(
          of: find.byType(BatchTaskStrip),
          matching: find.byType(LinearProgressIndicator),
        ),
        findsNothing,
      );
      expect(find.byKey(_barKey), findsOneWidget);
      expect(tester.getSize(find.byKey(_barKey)).height, 4);
      final staticBar = tester.widget<Container>(find.byKey(_barKey));
      expect(staticBar.color, colors.border);
      expect(
        tester
            .widget<ClipRRect>(
              find
                  .ancestor(
                    of: find.byKey(_barKey),
                    matching: find.byType(ClipRRect),
                  )
                  .first,
            )
            .borderRadius,
        const BorderRadius.all(Radius.circular(2)),
      );
      final fraction = tester.widget<FractionallySizedBox>(
        find.descendant(
          of: find.byKey(_barKey),
          matching: find.byType(FractionallySizedBox),
        ),
      );
      expect(fraction.widthFactor, 0.3);
      expect(fraction.alignment, Alignment.centerLeft);
      // The bar's own Container paints a ColoredBox with the track colour; the
      // 30 % fill is the nested ColoredBox using the accent colour.
      final fill = tester.widget<ColoredBox>(
        find.descendant(
          of: find.byKey(_barKey),
          matching: find.byWidgetPredicate(
            (widget) => widget is ColoredBox && widget.color == colors.accent,
          ),
        ),
      );
      expect(fill.color, colors.accent);
      expect(
        find.descendant(
          of: find.byKey(_barKey),
          matching: find.byWidgetPredicate(
            (widget) => widget is ColoredBox && widget.color == colors.border,
          ),
        ),
        findsOneWidget,
      );

      // The static bar never moves as time advances.
      final before = tester.getRect(find.byKey(_barKey));
      await tester.pump(const Duration(seconds: 2));
      expect(tester.getRect(find.byKey(_barKey)), before);
      expect(tester.takeException(), isNull);

      // Verifying under reduce motion swaps in place without the outgoing body.
      await _pumpStrip(tester, view: verifying, width: 480, reduceMotion: true);
      await tester.pump();
      expect(find.text(l.batchTaskDeviceDeletePreparing), findsNothing);
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        l.batchTaskDeviceDeleteVerifying,
      );
      expect(find.byKey(_barKey), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(BatchTaskStrip),
          matching: find.byType(LinearProgressIndicator),
        ),
        findsNothing,
      );
      await _unmount(tester);
    },
  );

  testWidgets(
    'succeeded check title dwells 4 s then fades and auto dismisses once',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      const colors = AppThemeColors.light;
      var autoDismiss = 0;
      var dismissed = 0;
      final view = _view(
        BatchTaskKind.deviceDelete,
        BatchTaskPhase.succeeded,
        deleted: 3,
      );
      await _pumpStrip(
        tester,
        view: view,
        width: 480,
        onDismiss: () => dismissed++,
        onAutoDismiss: () => autoDismiss++,
      );

      final title = tester.widget<Text>(find.byKey(_titleKey));
      expect(title.data, l.batchTaskDeviceDeleteSucceeded(3));
      expect(title.style!.color, colors.textPrimary);
      expect(find.byKey(_counterKey), findsNothing);
      expect(find.byKey(_barKey), findsNothing);
      expect(find.byKey(_retryKey), findsNothing);
      expect(find.byKey(_deviceStopKey), findsNothing);
      expect(find.byKey(_dismissKey), findsOneWidget);

      final check = tester.widget<Icon>(find.byIcon(Icons.check_rounded));
      expect(check.size, 16);
      expect(check.color, colors.success);
      expect(
        find.ancestor(
          of: find.byIcon(Icons.check_rounded),
          matching: find.byType(ExcludeSemantics),
        ),
        findsWidgets,
      );
      expect(tester.getSize(find.byType(BatchTaskStrip)).height, 48);
      expect(_effectiveOpacity(tester), 1.0);

      await tester.pump(const Duration(milliseconds: 3999));
      expect(autoDismiss, 0);
      expect(_effectiveOpacity(tester), 1.0);

      await tester.pump(const Duration(milliseconds: 1));
      expect(autoDismiss, 0);
      expect(_effectiveOpacity(tester), 1.0);
      expect(
        tester
            .widget<AnimatedOpacity>(
              find.descendant(
                of: find.byType(BatchTaskStrip),
                matching: find.byType(AnimatedOpacity),
              ),
            )
            .opacity,
        0.0,
      );

      await tester.pump(const Duration(milliseconds: 60));
      expect(autoDismiss, 0);
      expect(
        _effectiveOpacity(tester),
        closeTo(1 - AppMotion.curve.transform(0.5), 0.02),
      );

      await tester.pump(const Duration(milliseconds: 60));
      expect(autoDismiss, 0);
      expect(_effectiveOpacity(tester), closeTo(0.0, 0.001));
      // AnimationController reports completion on the first tick past 120 ms.
      await tester.pump(const Duration(milliseconds: 1));
      expect(autoDismiss, 1);
      expect(_effectiveOpacity(tester), closeTo(0.0, 0.001));
      expect(dismissed, 0);

      await tester.pump(const Duration(seconds: 2));
      expect(autoDismiss, 1);
      expect(dismissed, 0);
      await _unmount(tester);
    },
  );

  testWidgets('reduce motion auto dismisses at four seconds without fading', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    var autoDismiss = 0;
    var dismissed = 0;
    final view = _view(
      BatchTaskKind.deviceDelete,
      BatchTaskPhase.succeeded,
      deleted: 1,
    );
    await _pumpStrip(
      tester,
      view: view,
      width: 480,
      reduceMotion: true,
      onDismiss: () => dismissed++,
      onAutoDismiss: () => autoDismiss++,
    );
    expect(find.text(l.batchTaskDeviceDeleteSucceeded(1)), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 3999));
    expect(autoDismiss, 0);
    expect(_effectiveOpacity(tester), 1.0);
    await tester.pump(const Duration(milliseconds: 1));
    expect(autoDismiss, 1);
    expect(dismissed, 0);
    expect(_effectiveOpacity(tester), 1.0);
    final opacity = tester.widget<AnimatedOpacity>(
      find.descendant(
        of: find.byType(BatchTaskStrip),
        matching: find.byType(AnimatedOpacity),
      ),
    );
    expect(opacity.opacity, 1.0);
    expect(opacity.duration, Duration.zero);
    await tester.pump(const Duration(seconds: 2));
    expect(autoDismiss, 1);
    await _unmount(tester);
  });

  testWidgets(
    'succeeded dwell without an auto dismiss callback leaves the strip visible',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      await _pumpStrip(
        tester,
        view: _view(
          BatchTaskKind.deviceDelete,
          BatchTaskPhase.succeeded,
          deleted: 2,
        ),
        width: 480,
      );
      await tester.pump(const Duration(seconds: 5));
      expect(_effectiveOpacity(tester), 1.0);
      expect(find.text(l.batchTaskDeviceDeleteSucceeded(2)), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _unmount(tester);
    },
  );

  testWidgets(
    'leaving succeeded during the fade never auto dismisses the newer task',
    (tester) async {
      var autoDismiss = 0;
      await _pumpStrip(
        tester,
        view: _view(
          BatchTaskKind.deviceDelete,
          BatchTaskPhase.succeeded,
          deleted: 2,
        ),
        width: 480,
        onAutoDismiss: () => autoDismiss++,
      );
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(milliseconds: 30));
      expect(_effectiveOpacity(tester), lessThan(1.0));

      // A newer task replaces the succeeded view mid-fade.
      await _pumpStrip(
        tester,
        view: _view(BatchTaskKind.deviceDelete, BatchTaskPhase.preparing),
        width: 480,
        onAutoDismiss: () => autoDismiss++,
      );
      await tester.pump(const Duration(milliseconds: 30));
      await tester.pump(const Duration(milliseconds: 200));
      expect(autoDismiss, 0);
      expect(_effectiveOpacity(tester), closeTo(1.0, 0.001));
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 2));
      expect(autoDismiss, 0);
      await _unmount(tester);
    },
  );

  testWidgets('a new succeeded run restarts the four second dwell', (
    tester,
  ) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    var autoDismiss = 0;
    await _pumpStrip(
      tester,
      view: _view(
        BatchTaskKind.deviceDelete,
        BatchTaskPhase.succeeded,
        runEpoch: 1,
        deleted: 1,
      ),
      width: 480,
      onAutoDismiss: () => autoDismiss++,
    );
    await tester.pump(const Duration(milliseconds: 3000));
    expect(autoDismiss, 0);
    await _pumpStrip(
      tester,
      view: _view(
        BatchTaskKind.deviceDelete,
        BatchTaskPhase.succeeded,
        runEpoch: 2,
        deleted: 2,
      ),
      width: 480,
      onAutoDismiss: () => autoDismiss++,
    );
    expect(
      tester.widget<Text>(find.byKey(_titleKey)).data,
      l.batchTaskDeviceDeleteSucceeded(2),
    );
    await tester.pump(const Duration(milliseconds: 3999));
    expect(autoDismiss, 0);
    await tester.pump(const Duration(milliseconds: 1));
    expect(autoDismiss, 0);
    await tester.pump(const Duration(milliseconds: 120));
    expect(autoDismiss, 0);
    await tester.pump(const Duration(milliseconds: 1));
    expect(autoDismiss, 1);
    await _unmount(tester);
  });

  testWidgets(
    'partial failure shows warning hint retry and stays until dismissed',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      const colors = AppThemeColors.light;
      var retries = 0;
      var dismisses = 0;
      final view = _view(
        BatchTaskKind.deviceDelete,
        BatchTaskPhase.partial,
        deleted: 27,
        failed: 2,
        canRetry: true,
      );
      final context = await _pumpStrip(
        tester,
        view: view,
        width: 480,
        onRetry: () => retries++,
        onDismiss: () => dismisses++,
      );

      final title = tester.widget<Text>(find.byKey(_titleKey));
      expect(title.data, l.batchTaskDeviceDeletePartial(27, 2));
      expect(title.style!.color, colors.textPrimary);
      expect(find.byKey(_counterKey), findsNothing);
      expect(find.byKey(_barKey), findsNothing);

      final hintFinder = find.text(l.batchTaskDeviceDeletePartialHint);
      expect(hintFinder, findsOneWidget);
      final hint = tester.widget<Text>(hintFinder);
      expect(hint.style!.fontSize, 12);
      expect(hint.style!.height, closeTo(17 / 12, 1e-9));
      expect(hint.style!.fontWeight, FontWeight.w400);
      expect(hint.style!.color, colors.textSecondary);
      expect(hint.maxLines, 3);
      expect(hint.overflow, TextOverflow.ellipsis);

      final warning = tester.widget<Icon>(
        find.byIcon(Icons.warning_amber_rounded),
      );
      expect(warning.size, 16);
      expect(warning.color, colors.warning);
      expect(find.byIcon(Icons.check_rounded), findsNothing);
      expect(find.byIcon(Icons.error_outline_rounded), findsNothing);

      final retryFinder = find.byKey(_retryKey);
      final retry = tester.widget<TextButton>(retryFinder);
      expect(
        find.descendant(
          of: retryFinder,
          matching: find.text(l.libraryRetryUnconfirmed),
        ),
        findsOneWidget,
      );
      final retryStyle = retry.style!;
      expect(retryStyle.minimumSize!.resolve({}), const Size(44, 32));
      expect(
        retryStyle.padding!.resolve({}),
        const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
      );
      expect(retryStyle.tapTargetSize, MaterialTapTargetSize.shrinkWrap);
      expect(retryStyle.visualDensity, VisualDensity.standard);
      expect(retryStyle.textStyle!.resolve({}), AppType.button);
      expect(retryStyle.foregroundColor!.resolve({}), colors.accentHover);
      expect(
        retryStyle.foregroundColor!.resolve({WidgetState.disabled}),
        colors.textSecondary,
      );
      expect(tester.getSize(retryFinder).height, 32);

      final dismissFinder = find.byKey(_dismissKey);
      final dismiss = tester.widget<IconButton>(dismissFinder);
      expect(dismiss.tooltip, l.commonClose);
      final closeIcon = dismiss.icon as Icon;
      expect(closeIcon.icon, Icons.close_rounded);
      expect(closeIcon.size, 16);
      expect(closeIcon.color, colors.textSecondary);
      expect(tester.getSize(dismissFinder), const Size(32, 32));

      final expectedHeight = BatchTaskStrip.heightFor(
        context,
        view,
        maxWidth: 480,
      );
      expect(expectedHeight, closeTo(80, 0.01));
      expect(
        tester.getSize(find.byType(BatchTaskStrip)).height,
        closeTo(expectedHeight, 0.5),
      );

      final stripRight = tester.getRect(find.byType(BatchTaskStrip)).right;
      expect(
        stripRight - tester.getTopRight(retryFinder).dx,
        closeTo(12, 0.01),
      );
      expect(
        tester.getTopLeft(retryFinder).dx - tester.getTopRight(hintFinder).dx,
        closeTo(8, 0.01),
      );

      // Partial strips never dwell; they stay until retried or dismissed.
      await tester.pump(const Duration(seconds: 10));
      expect(find.byKey(_titleKey), findsOneWidget);
      expect(find.text(l.batchTaskDeviceDeletePartial(27, 2)), findsOneWidget);
      await tester.tap(retryFinder);
      await tester.pump();
      expect(retries, 1);
      await tester.tap(dismissFinder);
      await tester.pump();
      expect(dismisses, 1);
      await _unmount(tester);
    },
  );

  testWidgets('failed strip maps every dominant failure hint', (tester) async {
    final l = lookupAppLocalizations(const Locale('zh'));
    const colors = AppThemeColors.light;
    final hints = <DeviceDeleteFailure, String>{
      DeviceDeleteFailure.notConnected: l.batchTaskDeviceDeleteFailedLink,
      DeviceDeleteFailure.disconnected: l.batchTaskDeviceDeleteFailedLink,
      DeviceDeleteFailure.locked: l.batchTaskDeviceDeleteFailedLocked,
      DeviceDeleteFailure.notConfirmed:
          l.batchTaskDeviceDeleteFailedUnconfirmed,
      DeviceDeleteFailure.ackRejected: l.batchTaskDeviceDeleteFailedUnconfirmed,
      DeviceDeleteFailure.busy: l.batchTaskDeviceDeleteFailedBusy,
    };
    for (final entry in hints.entries) {
      await _unmount(tester);
      final view = _view(
        BatchTaskKind.deviceDelete,
        BatchTaskPhase.failed,
        failed: 2,
        failure: entry.key,
        canRetry: true,
      );
      final context = await _pumpStrip(
        tester,
        view: view,
        width: 480,
        onRetry: () {},
      );
      final title = tester.widget<Text>(find.byKey(_titleKey));
      expect(title.data, l.batchTaskDeviceDeleteFailed, reason: '${entry.key}');
      expect(title.style!.color, colors.dangerText, reason: '${entry.key}');
      expect(find.text(entry.value), findsOneWidget, reason: '${entry.key}');
      final hint = tester.widget<Text>(find.text(entry.value));
      expect(hint.style!.color, colors.textSecondary, reason: '${entry.key}');
      final icon = tester.widget<Icon>(
        find.byIcon(Icons.error_outline_rounded),
      );
      expect(icon.size, 16);
      expect(icon.color, colors.danger);
      expect(find.byIcon(Icons.warning_amber_rounded), findsNothing);
      expect(find.byKey(_retryKey), findsOneWidget, reason: '${entry.key}');
      expect(
        find.descendant(
          of: find.byKey(_retryKey),
          matching: find.text(l.libraryRetry),
        ),
        findsOneWidget,
        reason: '${entry.key}',
      );
      expect(find.byKey(_dismissKey), findsOneWidget);
      expect(
        tester.getSize(find.byType(BatchTaskStrip)).height,
        closeTo(BatchTaskStrip.heightFor(context, view, maxWidth: 480), 0.5),
        reason: '${entry.key}',
      );
      expect(tester.takeException(), isNull, reason: '${entry.key}');
    }

    // Mixed failure: no dominant reason means no hint, yet Retry still
    // renders as its own row.
    await _unmount(tester);
    var retries = 0;
    final mixed = _view(
      BatchTaskKind.deviceDelete,
      BatchTaskPhase.failed,
      failed: 3,
      failure: null,
      canRetry: true,
    );
    final mixedContext = await _pumpStrip(
      tester,
      view: mixed,
      width: 480,
      onRetry: () => retries++,
    );
    expect(
      tester.widget<Text>(find.byKey(_titleKey)).data,
      l.batchTaskDeviceDeleteFailed,
    );
    for (final hint in hints.values.toSet()) {
      expect(find.text(hint), findsNothing);
    }
    expect(find.byKey(_retryKey), findsOneWidget);
    expect(find.byKey(_dismissKey), findsOneWidget);
    final mixedHeight = BatchTaskStrip.heightFor(
      mixedContext,
      mixed,
      maxWidth: 480,
    );
    expect(mixedHeight, closeTo(80, 0.01));
    expect(
      tester.getSize(find.byType(BatchTaskStrip)).height,
      closeTo(mixedHeight, 0.5),
    );
    await tester.tap(find.byKey(_retryKey));
    await tester.pump();
    expect(retries, 1);

    // Without retry permission a mixed failure keeps only the title row.
    await _unmount(tester);
    final noRetry = _view(
      BatchTaskKind.deviceDelete,
      BatchTaskPhase.failed,
      failed: 3,
      failure: null,
      canRetry: false,
    );
    final noRetryContext = await _pumpStrip(tester, view: noRetry, width: 480);
    expect(find.byKey(_retryKey), findsNothing);
    expect(find.byKey(_dismissKey), findsOneWidget);
    expect(tester.getSize(find.byType(BatchTaskStrip)).height, 48);
    expect(
      BatchTaskStrip.heightFor(noRetryContext, noRetry, maxWidth: 480),
      48,
    );
    await _unmount(tester);
  });

  testWidgets(
    'delete kinds assert without a stop action and never render one',
    (tester) async {
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1;

      // Passing a stop callback for a delete kind fails the build assertion.
      for (final kind in [
        BatchTaskKind.deviceDelete,
        BatchTaskKind.localDelete,
      ]) {
        await _unmount(tester);
        await tester.pumpWidget(
          _hostApp(
            BatchTaskStrip(
              view: _view(kind, BatchTaskPhase.running, index: 1, total: 2),
              onStop: () {},
              onDismiss: () {},
            ),
          ),
        );
        final error = tester.takeException();
        expect(error, isNotNull, reason: '$kind must reject onStop');
        expect(error.toString(), contains('delete tasks have no stop action'));
      }

      // Retry is only valid on terminal delete kinds.
      for (final view in [
        _view(
          BatchTaskKind.deviceDelete,
          BatchTaskPhase.running,
          index: 1,
          total: 2,
        ),
        _view(BatchTaskKind.localDelete, BatchTaskPhase.preparing),
        _view(BatchTaskKind.bleDownload, BatchTaskPhase.failed),
        _view(BatchTaskKind.localTranscribe, BatchTaskPhase.succeeded),
      ]) {
        await _unmount(tester);
        await tester.pumpWidget(
          _hostApp(
            BatchTaskStrip(view: view, onRetry: () {}, onDismiss: () {}),
          ),
        );
        expect(
          tester.takeException(),
          isNotNull,
          reason: '${view.kind} ${view.phase} must reject onRetry',
        );
      }

      // No delete kind or phase renders a stop key or the stop label.
      final l = lookupAppLocalizations(const Locale('zh'));
      for (final kind in [
        BatchTaskKind.deviceDelete,
        BatchTaskKind.localDelete,
      ]) {
        for (final view in [
          _view(kind, BatchTaskPhase.preparing),
          _view(kind, BatchTaskPhase.running, index: 1, total: 2),
          _view(kind, BatchTaskPhase.verifying),
          _view(kind, BatchTaskPhase.succeeded, deleted: 2),
          _view(
            kind,
            BatchTaskPhase.partial,
            deleted: 1,
            failed: 1,
            canRetry: true,
          ),
          _view(
            kind,
            BatchTaskPhase.failed,
            failed: 2,
            failure: DeviceDeleteFailure.locked,
            canRetry: true,
          ),
        ]) {
          await _unmount(tester);
          final retryAllowed =
              view.isTerminal && kind == BatchTaskKind.deviceDelete;
          await _pumpStrip(
            tester,
            view: view,
            width: 480,
            onRetry: retryAllowed ? () {} : null,
          );
          expect(
            find.byKey(_deviceStopKey),
            findsNothing,
            reason: '$kind ${view.phase}',
          );
          expect(
            find.byKey(_localStopKey),
            findsNothing,
            reason: '$kind ${view.phase}',
          );
          expect(
            find.text(l.libraryStop),
            findsNothing,
            reason: '$kind ${view.phase}',
          );
          expect(tester.takeException(), isNull);
        }
      }
      await _unmount(tester);
    },
  );

  testWidgets(
    'download and transcribe show stop progress and cancel-request labels',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      const colors = AppThemeColors.light;
      var stops = 0;

      Future<void> show(BatchTaskView view, {VoidCallback? onStop}) async {
        await _unmount(tester);
        await _pumpStrip(tester, view: view, width: 480, onStop: onStop);
      }

      // Download preparing.
      await show(
        _view(BatchTaskKind.bleDownload, BatchTaskPhase.preparing),
        onStop: () => stops++,
      );
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        l.libraryBatchPreparing,
      );
      expect(find.byKey(_counterKey), findsNothing);
      expect(
        tester.widget<LinearProgressIndicator>(find.byKey(_barKey)).value,
        isNull,
      );
      final preparingStop = tester.widget<TextButton>(
        find.byKey(_deviceStopKey),
      );
      expect(preparingStop.onPressed, isNotNull);
      expect(
        find.descendant(
          of: find.byKey(_deviceStopKey),
          matching: find.text(l.libraryStop),
        ),
        findsOneWidget,
      );
      expect(find.byKey(_localStopKey), findsNothing);
      expect(
        preparingStop.style!.foregroundColor!.resolve({}),
        colors.accentHover,
      );
      expect(
        preparingStop.style!.foregroundColor!.resolve({WidgetState.disabled}),
        colors.textSecondary,
      );
      await tester.tap(find.byKey(_deviceStopKey));
      await tester.pump();
      expect(stops, 1);

      // Running download: label, counter, index / total fraction, live stop.
      await _pumpStrip(
        tester,
        view: _view(
          BatchTaskKind.bleDownload,
          BatchTaskPhase.running,
          index: 2,
          total: 5,
          label: 'take-1.opus',
        ),
        width: 480,
        onStop: () => stops++,
      );
      await tester.pump(const Duration(milliseconds: 140));
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        l.batchTaskDownloadingLabel('take-1.opus'),
      );
      expect(tester.widget<Text>(find.byKey(_counterKey)).data, '2 / 5');
      expect(
        tester.widget<LinearProgressIndicator>(find.byKey(_barKey)).value,
        closeTo(2 / 5, 1e-9),
      );
      expect(
        tester.widget<TextButton>(find.byKey(_deviceStopKey)).onPressed,
        isNotNull,
      );

      // Cancel requested: stopping title, counter stays, stop disabled.
      await _pumpStrip(
        tester,
        view: _view(
          BatchTaskKind.bleDownload,
          BatchTaskPhase.running,
          index: 2,
          total: 5,
          label: 'take-1.opus',
          cancelRequested: true,
        ),
        width: 480,
        onStop: () => stops++,
      );
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        l.libraryBatchStoppingCurrentItem,
      );
      expect(tester.widget<Text>(find.byKey(_counterKey)).data, '2 / 5');
      final cancelStop = tester.widget<TextButton>(find.byKey(_deviceStopKey));
      expect(cancelStop.onPressed, isNull);
      expect(
        cancelStop.style!.foregroundColor!.resolve({WidgetState.disabled}),
        colors.textSecondary,
      );

      // Cancel requested before the first item: plain stopping label, no counter.
      await _pumpStrip(
        tester,
        view: _view(
          BatchTaskKind.bleDownload,
          BatchTaskPhase.running,
          cancelRequested: true,
        ),
        width: 480,
        onStop: () => stops++,
      );
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        l.libraryBatchStopping,
      );
      expect(find.byKey(_counterKey), findsNothing);
      expect(
        tester.widget<LinearProgressIndicator>(find.byKey(_barKey)).value,
        isNull,
      );
      expect(
        tester.widget<TextButton>(find.byKey(_deviceStopKey)).onPressed,
        isNull,
      );

      // Preparing plus cancel requested switches to the stopping label.
      await show(
        _view(
          BatchTaskKind.bleDownload,
          BatchTaskPhase.preparing,
          cancelRequested: true,
        ),
        onStop: () => stops++,
      );
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        l.libraryBatchStopping,
      );
      expect(
        tester.widget<TextButton>(find.byKey(_deviceStopKey)).onPressed,
        isNull,
      );

      // Missing callback keeps the stop button rendered but disabled.
      await show(
        _view(
          BatchTaskKind.bleDownload,
          BatchTaskPhase.running,
          index: 1,
          total: 2,
          label: 'x.opus',
        ),
      );
      expect(find.byKey(_deviceStopKey), findsOneWidget);
      expect(
        tester.widget<TextButton>(find.byKey(_deviceStopKey)).onPressed,
        isNull,
      );

      // Batch transcription mirrors the download contract under its own key.
      await show(
        _view(BatchTaskKind.localTranscribe, BatchTaskPhase.preparing),
        onStop: () => stops++,
      );
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        l.libraryBatchTranscribePreparing,
      );
      expect(find.byKey(_localStopKey), findsOneWidget);
      expect(find.byKey(_deviceStopKey), findsNothing);
      expect(find.byKey(_barKey), findsOneWidget);

      await _pumpStrip(
        tester,
        view: _view(
          BatchTaskKind.localTranscribe,
          BatchTaskPhase.running,
          index: 1,
          total: 2,
          label: 'Second.opus',
        ),
        width: 480,
        onStop: () => stops++,
      );
      await tester.pump(const Duration(milliseconds: 140));
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        l.batchTaskTranscribingLabel('Second.opus'),
      );
      expect(tester.widget<Text>(find.byKey(_counterKey)).data, '1 / 2');
      expect(
        tester.widget<LinearProgressIndicator>(find.byKey(_barKey)).value,
        closeTo(0.5, 1e-9),
      );
      await tester.tap(find.byKey(_localStopKey));
      await tester.pump();
      expect(stops, 2);

      await _pumpStrip(
        tester,
        view: _view(
          BatchTaskKind.localTranscribe,
          BatchTaskPhase.running,
          index: 2,
          total: 5,
          label: 'Second.opus',
          cancelRequested: true,
        ),
        width: 480,
        onStop: () => stops++,
      );
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        l.libraryBatchTranscribeStoppingCurrentItem,
      );
      expect(tester.widget<Text>(find.byKey(_counterKey)).data, '2 / 5');
      expect(
        tester.widget<TextButton>(find.byKey(_localStopKey)).onPressed,
        isNull,
      );

      await show(
        _view(
          BatchTaskKind.localTranscribe,
          BatchTaskPhase.running,
          cancelRequested: true,
        ),
        onStop: () => stops++,
      );
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        l.libraryBatchTranscribeStopping,
      );
      expect(find.byKey(_counterKey), findsNothing);
      expect(
        tester.widget<TextButton>(find.byKey(_localStopKey)).onPressed,
        isNull,
      );

      // Terminal fallbacks keep the preparing copy and never show a stop.
      await show(
        _view(BatchTaskKind.localTranscribe, BatchTaskPhase.partial),
        onStop: () => stops++,
      );
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        l.libraryBatchTranscribePreparing,
      );
      expect(find.byKey(_localStopKey), findsNothing);
      expect(find.byKey(_dismissKey), findsOneWidget);
      await _unmount(tester);
    },
  );

  testWidgets(
    'local delete rows cover preparing running succeeded partial and failed copy',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      const colors = AppThemeColors.light;

      await _pumpStrip(
        tester,
        view: _view(BatchTaskKind.localDelete, BatchTaskPhase.preparing),
        width: 480,
      );
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        l.batchTaskLocalDeletePreparing,
      );
      expect(find.byKey(_counterKey), findsNothing);
      expect(
        tester.widget<LinearProgressIndicator>(find.byKey(_barKey)).value,
        isNull,
      );
      expect(find.byKey(_deviceStopKey), findsNothing);
      expect(find.byKey(_localStopKey), findsNothing);

      await _pumpStrip(
        tester,
        view: _view(
          BatchTaskKind.localDelete,
          BatchTaskPhase.running,
          index: 2,
          total: 4,
        ),
        width: 480,
      );
      await tester.pump(const Duration(milliseconds: 140));
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        l.batchTaskLocalDeleteRunning,
      );
      expect(tester.widget<Text>(find.byKey(_counterKey)).data, '2 / 4');
      expect(
        tester.widget<LinearProgressIndicator>(find.byKey(_barKey)).value,
        closeTo(1 / 4, 1e-9),
      );

      // Unreachable verifying falls back to the preparing copy.
      await _pumpStrip(
        tester,
        view: _view(BatchTaskKind.localDelete, BatchTaskPhase.verifying),
        width: 480,
      );
      await tester.pump(const Duration(milliseconds: 140));
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        l.batchTaskLocalDeletePreparing,
      );
      expect(find.byKey(_counterKey), findsNothing);
      expect(
        tester.widget<LinearProgressIndicator>(find.byKey(_barKey)).value,
        isNull,
      );

      // Succeeded reuses the library count copy with the check icon.
      await _unmount(tester);
      await _pumpStrip(
        tester,
        view: _view(
          BatchTaskKind.localDelete,
          BatchTaskPhase.succeeded,
          deleted: 2,
        ),
        width: 480,
      );
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        l.libraryDeletedCount(2),
      );
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).style!.color,
        colors.textPrimary,
      );
      expect(
        tester.widget<Icon>(find.byIcon(Icons.check_rounded)).color,
        colors.success,
      );
      expect(find.byKey(_retryKey), findsNothing);

      // Partial reuses the with-failures copy, warning icon and plain Retry.
      await _unmount(tester);
      var retries = 0;
      await _pumpStrip(
        tester,
        view: _view(
          BatchTaskKind.localDelete,
          BatchTaskPhase.partial,
          deleted: 1,
          failed: 1,
          canRetry: true,
        ),
        width: 480,
        onRetry: () => retries++,
      );
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        l.libraryDeletedWithFailures(1, 1),
      );
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).style!.color,
        colors.textPrimary,
      );
      expect(
        tester.widget<Icon>(find.byIcon(Icons.warning_amber_rounded)).color,
        colors.warning,
      );
      expect(
        find.descendant(
          of: find.byKey(_retryKey),
          matching: find.text(l.libraryRetry),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(_retryKey));
      await tester.pump();
      expect(retries, 1);

      // Failed uses the failed-count copy, danger icon, dangerText and Retry.
      await _unmount(tester);
      await _pumpStrip(
        tester,
        view: _view(
          BatchTaskKind.localDelete,
          BatchTaskPhase.failed,
          failed: 2,
          canRetry: true,
        ),
        width: 480,
        onRetry: () {},
      );
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        l.batchTaskLocalDeleteFailed(2),
      );
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).style!.color,
        colors.dangerText,
      );
      expect(
        tester.widget<Icon>(find.byIcon(Icons.error_outline_rounded)).color,
        colors.danger,
      );
      expect(
        find.descendant(
          of: find.byKey(_retryKey),
          matching: find.text(l.libraryRetry),
        ),
        findsOneWidget,
      );
      await _unmount(tester);
    },
  );

  testWidgets(
    'English plural and semantics copy resolves through the app localizations',
    (tester) async {
      final en = lookupAppLocalizations(const Locale('en'));
      await _pumpStrip(
        tester,
        view: _view(
          BatchTaskKind.deviceDelete,
          BatchTaskPhase.succeeded,
          deleted: 1,
        ),
        width: 480,
        locale: 'en',
      );
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        'Deleted 1 device recording',
      );
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        en.batchTaskDeviceDeleteSucceeded(1),
      );
      await _unmount(tester);
      await _pumpStrip(
        tester,
        view: _view(
          BatchTaskKind.deviceDelete,
          BatchTaskPhase.succeeded,
          deleted: 3,
        ),
        width: 480,
        locale: 'en',
      );
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        'Deleted 3 device recordings',
      );
      await _unmount(tester);
      await _pumpStrip(
        tester,
        view: _view(
          BatchTaskKind.localDelete,
          BatchTaskPhase.failed,
          failed: 2,
          canRetry: true,
        ),
        width: 480,
        locale: 'en',
        onRetry: () {},
      );
      expect(
        tester.widget<Text>(find.byKey(_titleKey)).data,
        en.batchTaskLocalDeleteFailed(2),
      );
      expect(
        find.descendant(
          of: find.byKey(_retryKey),
          matching: find.text(en.libraryRetry),
        ),
        findsOneWidget,
      );
      await _unmount(tester);
      await _pumpStrip(
        tester,
        view: _view(
          BatchTaskKind.deviceDelete,
          BatchTaskPhase.running,
          index: 2,
          total: 5,
        ),
        width: 480,
        locale: 'en',
      );
      final semantics = tester.ensureSemantics();
      try {
        final wrapper = find.byWidgetPredicate(
          (widget) =>
              widget is Semantics &&
              widget.properties.label == en.batchTaskItemSemantics(2, 5),
        );
        expect(wrapper, findsOneWidget);
        expect(
          tester.getSemantics(wrapper).getSemanticsData().label,
          'Processing item 2 of 5',
        );
      } finally {
        semantics.dispose();
      }
      await _unmount(tester);
    },
  );

  testWidgets(
    'heightFor matches the painted height at 1.0 1.3 and 2.0 scales',
    (tester) async {
      final views = <String, BatchTaskView>{
        'device preparing': _view(
          BatchTaskKind.deviceDelete,
          BatchTaskPhase.preparing,
        ),
        'device running': _view(
          BatchTaskKind.deviceDelete,
          BatchTaskPhase.running,
          index: 2,
          total: 5,
        ),
        'device verifying': _view(
          BatchTaskKind.deviceDelete,
          BatchTaskPhase.verifying,
        ),
        'device succeeded': _view(
          BatchTaskKind.deviceDelete,
          BatchTaskPhase.succeeded,
          deleted: 3,
        ),
        'device partial retry': _view(
          BatchTaskKind.deviceDelete,
          BatchTaskPhase.partial,
          deleted: 2,
          failed: 1,
          canRetry: true,
        ),
        'device partial hint only': _view(
          BatchTaskKind.deviceDelete,
          BatchTaskPhase.partial,
          deleted: 2,
          failed: 1,
        ),
        'device failed locked': _view(
          BatchTaskKind.deviceDelete,
          BatchTaskPhase.failed,
          failed: 1,
          failure: DeviceDeleteFailure.locked,
          canRetry: true,
        ),
        'device failed mixed': _view(
          BatchTaskKind.deviceDelete,
          BatchTaskPhase.failed,
          failed: 2,
          canRetry: true,
        ),
        'device failed link': _view(
          BatchTaskKind.deviceDelete,
          BatchTaskPhase.failed,
          failed: 1,
          failure: DeviceDeleteFailure.notConnected,
        ),
        'local running': _view(
          BatchTaskKind.localDelete,
          BatchTaskPhase.running,
          index: 1,
          total: 4,
        ),
        'local failed': _view(
          BatchTaskKind.localDelete,
          BatchTaskPhase.failed,
          failed: 2,
          canRetry: true,
        ),
        'download running stop': _view(
          BatchTaskKind.bleDownload,
          BatchTaskPhase.running,
          index: 2,
          total: 5,
          label: 'take-1.opus',
        ),
        'download stopping': _view(
          BatchTaskKind.bleDownload,
          BatchTaskPhase.running,
          cancelRequested: true,
        ),
        'transcribe running stop': _view(
          BatchTaskKind.localTranscribe,
          BatchTaskPhase.running,
          index: 3,
          total: 12,
          label: '1783917052_review.opus',
        ),
        'transcribe preparing': _view(
          BatchTaskKind.localTranscribe,
          BatchTaskPhase.preparing,
        ),
      };
      for (final locale in const ['zh', 'en']) {
        for (final scale in const [1.0, 1.3, 2.0]) {
          for (final width in const [320.0, 480.0]) {
            for (final entry in views.entries) {
              await _unmount(tester);
              final view = entry.value;
              final context = await _pumpStrip(
                tester,
                view: view,
                width: width,
                scale: scale,
                locale: locale,
                onRetry:
                    view.isTerminal &&
                        (view.kind == BatchTaskKind.deviceDelete ||
                            view.kind == BatchTaskKind.localDelete)
                    ? () {}
                    : null,
                onStop: view.isActive && view.isStopCapable ? () {} : null,
              );
              final painted = tester
                  .getSize(find.byType(BatchTaskStrip))
                  .height;
              final expected = BatchTaskStrip.heightFor(
                context,
                view,
                maxWidth: width,
              );
              final reason = '${entry.key} $locale ${scale}x w=$width';
              expect(painted, closeTo(expected, 0.5), reason: reason);
              expect(tester.takeException(), isNull, reason: reason);
            }
          }
        }
      }
      await _unmount(tester);
    },
  );

  testWidgets(
    'title counter and hint expose live-region semantics and buttons stay actionable',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final semantics = tester.ensureSemantics();
      try {
        // Running announces the generic item sentence instead of the title.
        await _pumpStrip(
          tester,
          view: _view(
            BatchTaskKind.deviceDelete,
            BatchTaskPhase.running,
            index: 2,
            total: 5,
          ),
          width: 480,
        );
        final runningLabel = l.batchTaskItemSemantics(2, 5);
        final runningWrapper = find.byWidgetPredicate(
          (widget) =>
              widget is Semantics &&
              widget.properties.label == runningLabel &&
              widget.properties.liveRegion == true,
        );
        expect(runningWrapper, findsOneWidget);
        final runningData = tester
            .getSemantics(runningWrapper)
            .getSemanticsData();
        expect(runningData.label, runningLabel);
        expect(runningData.flagsCollection.isLiveRegion, isTrue);
        expect(find.text(l.batchTaskDeviceDeleteRunning), findsOneWidget);
        expect(find.byKey(_counterKey), findsOneWidget);

        // Preparing announces the visible title.
        await _unmount(tester);
        await _pumpStrip(
          tester,
          view: _view(BatchTaskKind.deviceDelete, BatchTaskPhase.preparing),
          width: 480,
        );
        final prepWrapper = find.byWidgetPredicate(
          (widget) =>
              widget is Semantics &&
              widget.properties.label == l.batchTaskDeviceDeletePreparing &&
              widget.properties.liveRegion == true,
        );
        expect(prepWrapper, findsOneWidget);
        final prepData = tester.getSemantics(prepWrapper).getSemanticsData();
        expect(prepData.label, l.batchTaskDeviceDeletePreparing);
        expect(prepData.flagsCollection.isLiveRegion, isTrue);

        // Running without a total falls back to the title label.
        await _unmount(tester);
        await _pumpStrip(
          tester,
          view: _view(BatchTaskKind.deviceDelete, BatchTaskPhase.running),
          width: 480,
        );
        final noTotalWrapper = find.byWidgetPredicate(
          (widget) =>
              widget is Semantics &&
              widget.properties.label == l.batchTaskDeviceDeleteRunning &&
              widget.properties.liveRegion == true,
        );
        expect(noTotalWrapper, findsOneWidget);
        expect(find.byKey(_counterKey), findsNothing);

        // Partial: title is the live region, the hint is a sibling node, and
        // retry and close stay actionable buttons.
        await _unmount(tester);
        await _pumpStrip(
          tester,
          view: _view(
            BatchTaskKind.deviceDelete,
            BatchTaskPhase.partial,
            deleted: 27,
            failed: 2,
            canRetry: true,
          ),
          width: 480,
          onRetry: () {},
          onDismiss: () {},
        );
        final partialTitle = l.batchTaskDeviceDeletePartial(27, 2);
        final titleWrapper = find.byWidgetPredicate(
          (widget) =>
              widget is Semantics &&
              widget.properties.label == partialTitle &&
              widget.properties.liveRegion == true,
        );
        expect(titleWrapper, findsOneWidget);
        expect(
          tester.getSemantics(titleWrapper).getSemanticsData().label,
          partialTitle,
        );
        expect(find.text(l.batchTaskDeviceDeletePartialHint), findsOneWidget);
        final hintNode = tester.getSemantics(
          find.text(l.batchTaskDeviceDeletePartialHint),
        );
        expect(
          hintNode.getSemanticsData().label,
          l.batchTaskDeviceDeletePartialHint,
        );

        final retryData = tester
            .getSemantics(find.byKey(_retryKey))
            .getSemanticsData();
        expect(retryData.flagsCollection.isButton, isTrue);
        expect(retryData.flagsCollection.isEnabled, ui.Tristate.isTrue);
        expect(retryData.label, contains(l.libraryRetryUnconfirmed));
        expect(retryData.hasAction(ui.SemanticsAction.tap), isTrue);

        final dismissData = tester
            .getSemantics(find.byTooltip(l.commonClose))
            .getSemanticsData();
        expect(dismissData.flagsCollection.isButton, isTrue);
        expect(dismissData.flagsCollection.isEnabled, ui.Tristate.isTrue);
        expect(dismissData.tooltip, l.commonClose);
        expect(dismissData.hasAction(ui.SemanticsAction.tap), isTrue);
        expect(
          find.ancestor(
            of: find.byIcon(Icons.warning_amber_rounded),
            matching: find.byType(ExcludeSemantics),
          ),
          findsWidgets,
        );

        // The active download stop button is an enabled button with its label.
        await _unmount(tester);
        await _pumpStrip(
          tester,
          view: _view(
            BatchTaskKind.bleDownload,
            BatchTaskPhase.running,
            index: 1,
            total: 3,
            label: 'x.opus',
          ),
          width: 480,
          onStop: () {},
        );
        final stopData = tester
            .getSemantics(find.byKey(_deviceStopKey))
            .getSemanticsData();
        expect(stopData.flagsCollection.isButton, isTrue);
        expect(stopData.flagsCollection.isEnabled, ui.Tristate.isTrue);
        expect(stopData.label, contains(l.libraryStop));
        expect(stopData.hasAction(ui.SemanticsAction.tap), isTrue);
      } finally {
        semantics.dispose();
      }
      await _unmount(tester);
    },
  );

  testWidgets(
    'strip texts and enabled retry and stop labels meet 4.5 contrast in light and dark including hover and press',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      for (final brightness in Brightness.values) {
        final theme = brightness == Brightness.dark
            ? AppTheme.dark
            : AppTheme.light;
        final colors = brightness == Brightness.dark
            ? AppThemeColors.dark
            : AppThemeColors.light;
        final label = brightness.name;
        for (final ink in [
          colors.textPrimary,
          colors.textSecondary,
          colors.success,
          colors.warning,
          colors.dangerText,
        ]) {
          expect(
            _contrastRatio(ink, colors.surface),
            greaterThanOrEqualTo(4.5),
            reason: '$label semantic strip ink',
          );
        }
        if (brightness == Brightness.light) {
          expect(
            _contrastRatio(colors.danger, colors.surface),
            lessThan(4.5),
            reason: 'plain danger is too weak for text on the light strip',
          );
        }

        // Active download: title, counter and enabled / disabled stop labels.
        await _unmount(tester);
        await _pumpStrip(
          tester,
          view: _view(
            BatchTaskKind.bleDownload,
            BatchTaskPhase.running,
            index: 2,
            total: 5,
            label: 'x.opus',
          ),
          width: 480,
          brightness: brightness,
          onStop: () {},
        );
        expect(_textColor(tester, _titleKey), colors.textPrimary);
        expect(
          _contrastRatio(_textColor(tester, _titleKey), colors.surface),
          greaterThanOrEqualTo(4.5),
          reason: '$label active title',
        );
        expect(_textColor(tester, _counterKey), colors.textSecondary);
        expect(
          _contrastRatio(_textColor(tester, _counterKey), colors.surface),
          greaterThanOrEqualTo(4.5),
          reason: '$label active counter',
        );
        final stopButton = tester.widget<TextButton>(
          find.byKey(_deviceStopKey),
        );
        _expectActionButtonContrast(stopButton, colors, theme, '$label stop');
        expect(_renderedLabelColor(tester, _deviceStopKey), colors.accentHover);

        await _unmount(tester);
        await _pumpStrip(
          tester,
          view: _view(
            BatchTaskKind.bleDownload,
            BatchTaskPhase.running,
            index: 2,
            total: 5,
            label: 'x.opus',
            cancelRequested: true,
          ),
          width: 480,
          brightness: brightness,
          onStop: () {},
        );
        final disabledStop = tester.widget<TextButton>(
          find.byKey(_deviceStopKey),
        );
        final disabledStopInk = disabledStop.style!.foregroundColor!.resolve({
          WidgetState.disabled,
        })!;
        expect(disabledStopInk, colors.textSecondary);
        expect(
          _contrastRatio(disabledStopInk, colors.surface),
          greaterThanOrEqualTo(4.5),
          reason: '$label disabled stop label',
        );
        expect(
          _renderedLabelColor(tester, _deviceStopKey),
          colors.textSecondary,
        );

        // Partial device: title, hint and enabled retry; hover and press keep
        // the label on accentHover above the theme ink.
        await _unmount(tester);
        await _pumpStrip(
          tester,
          view: _view(
            BatchTaskKind.deviceDelete,
            BatchTaskPhase.partial,
            deleted: 27,
            failed: 2,
            canRetry: true,
          ),
          width: 480,
          brightness: brightness,
          onRetry: () {},
          onDismiss: () {},
        );
        expect(_textColor(tester, _titleKey), colors.textPrimary);
        expect(
          _contrastRatio(_textColor(tester, _titleKey), colors.surface),
          greaterThanOrEqualTo(4.5),
          reason: '$label partial title',
        );
        final hint = tester.widget<Text>(
          find.text(l.batchTaskDeviceDeletePartialHint),
        );
        expect(hint.style!.color, colors.textSecondary);
        expect(
          _contrastRatio(hint.style!.color!, colors.surface),
          greaterThanOrEqualTo(4.5),
          reason: '$label partial hint',
        );
        final retry = tester.widget<TextButton>(find.byKey(_retryKey));
        _expectActionButtonContrast(retry, colors, theme, '$label retry');
        expect(_renderedLabelColor(tester, _retryKey), colors.accentHover);

        final mouse = await tester.createGesture(
          kind: ui.PointerDeviceKind.mouse,
        );
        await mouse.addPointer();
        await mouse.moveTo(tester.getCenter(find.byKey(_retryKey)));
        await tester.pump();
        expect(_renderedLabelColor(tester, _retryKey), colors.accentHover);
        final press = await tester.startGesture(
          tester.getCenter(find.byKey(_retryKey)),
        );
        await tester.pump();
        expect(_renderedLabelColor(tester, _retryKey), colors.accentHover);
        await press.up();
        await mouse.removePointer();
        await tester.pump();

        // Disabled retry falls back to textSecondary.
        await _unmount(tester);
        await _pumpStrip(
          tester,
          view: _view(
            BatchTaskKind.deviceDelete,
            BatchTaskPhase.partial,
            deleted: 27,
            failed: 2,
            canRetry: true,
          ),
          width: 480,
          brightness: brightness,
        );
        final disabledRetry = tester.widget<TextButton>(find.byKey(_retryKey));
        expect(disabledRetry.onPressed, isNull);
        final disabledRetryInk = disabledRetry.style!.foregroundColor!.resolve({
          WidgetState.disabled,
        })!;
        expect(disabledRetryInk, colors.textSecondary);
        expect(
          _contrastRatio(disabledRetryInk, colors.surface),
          greaterThanOrEqualTo(4.5),
          reason: '$label disabled retry label',
        );

        // Icons and the failed title / hint text colour.
        await _unmount(tester);
        await _pumpStrip(
          tester,
          view: _view(
            BatchTaskKind.deviceDelete,
            BatchTaskPhase.succeeded,
            deleted: 3,
          ),
          width: 480,
          brightness: brightness,
        );
        final check = tester.widget<Icon>(find.byIcon(Icons.check_rounded));
        expect(check.color, colors.success);
        expect(
          _contrastRatio(check.color!, colors.surface),
          greaterThanOrEqualTo(3.0),
        );

        await _unmount(tester);
        await _pumpStrip(
          tester,
          view: _view(
            BatchTaskKind.deviceDelete,
            BatchTaskPhase.partial,
            deleted: 1,
            failed: 1,
            canRetry: false,
          ),
          width: 480,
          brightness: brightness,
        );
        final warning = tester.widget<Icon>(
          find.byIcon(Icons.warning_amber_rounded),
        );
        expect(warning.color, colors.warning);
        expect(
          _contrastRatio(warning.color!, colors.surface),
          greaterThanOrEqualTo(3.0),
        );

        await _unmount(tester);
        await _pumpStrip(
          tester,
          view: _view(
            BatchTaskKind.deviceDelete,
            BatchTaskPhase.failed,
            failed: 1,
            failure: DeviceDeleteFailure.locked,
            canRetry: true,
          ),
          width: 480,
          brightness: brightness,
          onRetry: () {},
          onDismiss: () {},
        );
        final errorIcon = tester.widget<Icon>(
          find.byIcon(Icons.error_outline_rounded),
        );
        expect(errorIcon.color, colors.danger);
        expect(
          _contrastRatio(errorIcon.color!, colors.surface),
          greaterThanOrEqualTo(3.0),
        );
        final failedTitle = _textColor(tester, _titleKey);
        expect(failedTitle, colors.dangerText);
        expect(failedTitle, isNot(colors.danger));
        expect(
          _contrastRatio(failedTitle, colors.surface),
          greaterThanOrEqualTo(4.5),
          reason: '$label failed title',
        );
        final failedHint = tester
            .widget<Text>(find.text(l.batchTaskDeviceDeleteFailedLocked))
            .style!
            .color!;
        expect(failedHint, colors.textSecondary);
        expect(
          _contrastRatio(failedHint, colors.surface),
          greaterThanOrEqualTo(4.5),
          reason: '$label failed hint',
        );
      }
      await _unmount(tester);
    },
  );

  testWidgets('dispose during dwell leaves no pending timer or callback', (
    tester,
  ) async {
    var autoDismiss = 0;
    final probe = TimerProbe();
    await probe.run(() async {
      await _pumpStrip(
        tester,
        view: _view(
          BatchTaskKind.deviceDelete,
          BatchTaskPhase.succeeded,
          deleted: 2,
        ),
        width: 480,
        onAutoDismiss: () => autoDismiss++,
      );
      expect(probe.activeTimers, isNotEmpty, reason: 'dwell timer is armed');
      await _unmount(tester);
      expect(
        probe.activeTimers,
        isEmpty,
        reason: 'dispose cancels the dwell timer',
      );
    });
    probe.cancelAll();
    await tester.pump(const Duration(seconds: 6));
    expect(autoDismiss, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'tapping succeeded dismisses immediately while partial ignores the root tap',
    (tester) async {
      var dismisses = 0;
      var autoDismiss = 0;
      var retries = 0;
      await _pumpStrip(
        tester,
        view: _view(
          BatchTaskKind.deviceDelete,
          BatchTaskPhase.succeeded,
          deleted: 2,
        ),
        width: 480,
        onDismiss: () => dismisses++,
        onAutoDismiss: () => autoDismiss++,
      );
      await tester.tap(find.byKey(_titleKey));
      await tester.pump();
      expect(dismisses, 1);
      expect(autoDismiss, 0);
      await tester.pump(const Duration(seconds: 5));
      expect(
        autoDismiss,
        0,
        reason: 'manual dismissal cancels the dwell timer',
      );
      expect(dismisses, 1);

      // The close button is a single dismiss, never a double callback.
      await tester.tap(find.byKey(_dismissKey));
      await tester.pump();
      expect(dismisses, 2);
      expect(autoDismiss, 0);

      // Partial ignores root taps and reacts only to its own controls.
      await _unmount(tester);
      final l = lookupAppLocalizations(const Locale('zh'));
      await _pumpStrip(
        tester,
        view: _view(
          BatchTaskKind.deviceDelete,
          BatchTaskPhase.partial,
          deleted: 1,
          failed: 1,
          canRetry: true,
        ),
        width: 480,
        onDismiss: () => dismisses++,
        onRetry: () => retries++,
      );
      final before = dismisses;
      await tester.tap(find.byKey(_titleKey));
      await tester.pump();
      await tester.tap(find.text(l.batchTaskDeviceDeletePartialHint));
      await tester.pump();
      expect(dismisses, before);
      expect(retries, 0);
      await tester.tap(find.byKey(_retryKey));
      await tester.pump();
      expect(retries, 1);
      expect(dismisses, before);
      await tester.tap(find.byKey(_dismissKey));
      await tester.pump();
      expect(dismisses, before + 1);
      await _unmount(tester);
    },
  );

  testWidgets(
    'phase changes cross-fade for 120 ms and switch instantly under reduce motion',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final preparing = _view(
        BatchTaskKind.deviceDelete,
        BatchTaskPhase.preparing,
      );
      final running = _view(
        BatchTaskKind.deviceDelete,
        BatchTaskPhase.running,
        index: 1,
        total: 3,
      );
      await _pumpStrip(tester, view: preparing, width: 480);
      expect(find.byKey(_titleKey), findsOneWidget);
      await _pumpStrip(tester, view: running, width: 480);
      await tester.pump(const Duration(milliseconds: 60));
      expect(
        find.byKey(_titleKey),
        findsNWidgets(2),
        reason: 'both phase bodies coexist during the fade',
      );
      expect(find.text(l.batchTaskDeviceDeletePreparing), findsOneWidget);
      expect(find.text(l.batchTaskDeviceDeleteRunning), findsOneWidget);
      expect(find.byKey(_barKey), findsNWidgets(2));
      await tester.pump(const Duration(milliseconds: 70));
      expect(find.byKey(_titleKey), findsOneWidget);
      expect(find.text(l.batchTaskDeviceDeletePreparing), findsNothing);
      expect(find.text(l.batchTaskDeviceDeleteRunning), findsOneWidget);
      expect(find.byKey(_barKey), findsOneWidget);
      expect(find.byKey(_counterKey), findsOneWidget);

      // Reduce motion replaces the outgoing body immediately.
      await _unmount(tester);
      await _pumpStrip(tester, view: preparing, width: 480, reduceMotion: true);
      await _pumpStrip(tester, view: running, width: 480, reduceMotion: true);
      await tester.pump();
      expect(find.text(l.batchTaskDeviceDeletePreparing), findsNothing);
      expect(find.text(l.batchTaskDeviceDeleteRunning), findsOneWidget);
      expect(find.byKey(_titleKey), findsOneWidget);
      expect(find.byKey(_barKey), findsOneWidget);
      await _unmount(tester);
    },
  );

  testWidgets('zh and en at 320 pt with 2.0 scale overflow nothing', (
    tester,
  ) async {
    final views = <String, BatchTaskView>{
      'device partial': _view(
        BatchTaskKind.deviceDelete,
        BatchTaskPhase.partial,
        deleted: 27,
        failed: 2,
        canRetry: true,
      ),
      'device failed locked': _view(
        BatchTaskKind.deviceDelete,
        BatchTaskPhase.failed,
        failed: 2,
        failure: DeviceDeleteFailure.locked,
        canRetry: true,
      ),
      'device failed link': _view(
        BatchTaskKind.deviceDelete,
        BatchTaskPhase.failed,
        failed: 2,
        failure: DeviceDeleteFailure.notConnected,
        canRetry: true,
      ),
      'device failed mixed': _view(
        BatchTaskKind.deviceDelete,
        BatchTaskPhase.failed,
        failed: 2,
        canRetry: true,
      ),
      'device running': _view(
        BatchTaskKind.deviceDelete,
        BatchTaskPhase.running,
        index: 12,
        total: 29,
      ),
      'local partial': _view(
        BatchTaskKind.localDelete,
        BatchTaskPhase.partial,
        deleted: 1,
        failed: 1,
        canRetry: true,
      ),
      'local failed': _view(
        BatchTaskKind.localDelete,
        BatchTaskPhase.failed,
        failed: 2,
        canRetry: true,
      ),
      'download running': _view(
        BatchTaskKind.bleDownload,
        BatchTaskPhase.running,
        index: 3,
        total: 12,
        label: '1783917052_review.opus',
      ),
      'download stopping': _view(
        BatchTaskKind.bleDownload,
        BatchTaskPhase.running,
        index: 3,
        total: 12,
        label: '1783917052_review.opus',
        cancelRequested: true,
      ),
      'transcribe running': _view(
        BatchTaskKind.localTranscribe,
        BatchTaskPhase.running,
        index: 3,
        total: 12,
        label: '1783917052_review.opus',
      ),
      'transcribe stopping': _view(
        BatchTaskKind.localTranscribe,
        BatchTaskPhase.running,
        cancelRequested: true,
      ),
    };
    for (final locale in const ['zh', 'en']) {
      for (final entry in views.entries) {
        await _unmount(tester);
        final view = entry.value;
        final context = await _pumpStrip(
          tester,
          view: view,
          width: 320,
          scale: 2.0,
          locale: locale,
          scroll: true,
          onRetry:
              view.isTerminal &&
                  (view.kind == BatchTaskKind.deviceDelete ||
                      view.kind == BatchTaskKind.localDelete)
              ? () {}
              : null,
          onStop: view.isActive && view.isStopCapable ? () {} : null,
          onDismiss: () {},
        );
        final reason = '${entry.key} $locale';
        expect(tester.takeException(), isNull, reason: reason);
        final stripRect = tester.getRect(find.byType(BatchTaskStrip));
        expect(stripRect.width, closeTo(320, 0.01), reason: reason);
        final painted = stripRect.height;
        final expected = BatchTaskStrip.heightFor(context, view, maxWidth: 320);
        expect(painted, closeTo(expected, 0.5), reason: reason);
        final keyed = <Finder>[
          find.byKey(_titleKey),
          if (view.phase == BatchTaskPhase.running && view.total > 0)
            find.byKey(_counterKey),
          if (view.isActive) find.byKey(_barKey),
          if (view.isTerminal) find.byKey(_dismissKey),
          if (view.canRetry && view.isTerminal) find.byKey(_retryKey),
          if (view.isActive && view.isStopCapable)
            find.byKey(
              view.kind == BatchTaskKind.bleDownload
                  ? _deviceStopKey
                  : _localStopKey,
            ),
        ];
        for (final finder in keyed) {
          expect(finder, findsOneWidget, reason: reason);
          final rect = tester.getRect(finder);
          expect(
            rect.left,
            greaterThanOrEqualTo(stripRect.left - 0.01),
            reason: reason,
          );
          expect(
            rect.right,
            lessThanOrEqualTo(stripRect.right + 0.01),
            reason: reason,
          );
        }
        if (view.isTerminal) {
          final title = tester.widget<Text>(find.byKey(_titleKey));
          expect(title.overflow, TextOverflow.ellipsis, reason: reason);
        }
      }
    }
    await _unmount(tester);
  });

  testWidgets(
    'unbounded width falls back to the viewport width without overflow',
    (tester) async {
      const size = Size(800, 600);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final view = _view(
        BatchTaskKind.deviceDelete,
        BatchTaskPhase.partial,
        deleted: 2,
        failed: 1,
        canRetry: true,
      );
      await tester.pumpWidget(
        _hostApp(
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: BatchTaskStrip(view: view, onDismiss: () {}, onRetry: () {}),
          ),
          viewSize: size,
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      final strip = find.byType(BatchTaskStrip);
      final rect = tester.getRect(strip);
      expect(rect.left, 0);
      expect(rect.width, closeTo(800, 0.01));
      final context = tester.element(strip);
      expect(
        rect.height,
        closeTo(BatchTaskStrip.heightFor(context, view, maxWidth: 800), 0.5),
      );
      for (final key in [_titleKey, _retryKey, _dismissKey]) {
        final item = tester.getRect(find.byKey(key));
        expect(item.left, greaterThanOrEqualTo(rect.left - 0.01));
        expect(item.right, lessThanOrEqualTo(rect.right + 0.01));
      }
      expect(find.byKey(_retryKey), findsOneWidget);
      expect(find.byKey(_dismissKey), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _unmount(tester);
    },
  );
}
