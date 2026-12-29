// Select / done capsule beside the library search bar: geometry, colours,
// focus ring, tooltips, narrow-viewport fit and contrast.

import 'dart:async';
import 'dart:ui' show PointerDeviceKind;

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() => AppL10n.apply(const Locale('zh')));

  const localPath = '/tmp/1783917051_Alpha.wav';

  Finder selectToggle(String tab) => find.byKey(ValueKey('$tab-select-toggle'));

  Finder toggleLabel(String tab, String label) =>
      find.descendant(of: selectToggle(tab), matching: find.text(label));

  Finder sortControl(String tab) => find.byKey(ValueKey('$tab-recording-sort'));

  Finder pill() => find.byKey(const ValueKey('select-capsule-pill'));

  Finder ring() => find.byKey(const ValueKey('select-capsule-focus-ring'));

  Finder toggleTooltip(String tab, String message) => find.ancestor(
    of: selectToggle(tab),
    matching: find.byWidgetPredicate(
      (widget) => widget is Tooltip && widget.message == message,
    ),
  );

  BoxDecoration pillDecoration(WidgetTester tester) =>
      tester.widget<DecoratedBox>(pill()).decoration as BoxDecoration;

  BoxDecoration ringDecoration(WidgetTester tester) =>
      tester.widget<DecoratedBox>(ring()).decoration as BoxDecoration;

  Color labelColor(WidgetTester tester, String tab, String label) {
    final paragraph = tester.renderObject<RenderParagraph>(
      find.descendant(of: selectToggle(tab), matching: find.text(label)),
    );
    return paragraph.text.style!.color!;
  }

  double contrastRatio(Color a, Color b) {
    final la = a.computeLuminance();
    final lb = b.computeLuminance();
    final hi = la > lb ? la : lb;
    final lo = la > lb ? lb : la;
    return (hi + 0.05) / (lo + 0.05);
  }

  Future<void> pumpFiles(
    WidgetTester tester,
    RecorderController controller, {
    Size size = const Size(390, 844),
    double scale = 1,
    ThemeData? theme,
    Key? filesKey,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
        child: MaterialApp(
          theme: theme ?? AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: Scaffold(body: FilesBody(key: filesKey)),
        ),
      ),
    );
    await tester.pump();
  }

  RecorderController localController() {
    final c = RecorderController(loadPersistedState: false)
      ..exportedPaths = [localPath];
    addTearDown(c.dispose);
    return c;
  }

  RecorderController deviceController() {
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..files = [OfflineFileEntry(fileId: 1700000000, sizeBytes: 160)];
    addTearDown(c.dispose);
    return c;
  }

  Future<void> openDeviceTab(WidgetTester tester) async {
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'idle select is an accent button with the select tooltip and keeps the TextButton key',
    (tester) async {
      final c = localController();
      await pumpFiles(tester, c);

      final toggle = selectToggle('local');
      expect(toggle, findsOneWidget);
      // The key stays on the TextButton itself so callers can cast it.
      final button = tester.widget<TextButton>(toggle);
      final style = button.style!;
      expect(button.onPressed, isNotNull);

      final rest = style.textStyle!.resolve(<WidgetState>{});
      expect(rest, AppType.button);
      expect(rest!.fontSize, 13);
      expect(rest.height, closeTo(18 / 13, 0.0001));
      expect(rest.fontWeight, FontWeight.w500);
      expect(style.minimumSize!.resolve(<WidgetState>{}), const Size(52, 40));
      expect(
        style.maximumSize!.resolve(<WidgetState>{}),
        const Size(double.infinity, 40),
      );
      expect(style.padding!.resolve(<WidgetState>{}), EdgeInsets.zero);
      expect(style.tapTargetSize, MaterialTapTargetSize.shrinkWrap);
      expect(style.visualDensity, VisualDensity.standard);
      expect(style.alignment, Alignment.center);
      expect(
        style.shape!.resolve(<WidgetState>{}),
        const RoundedRectangleBorder(
          borderRadius: AppRadius.selectCapsuleBorder,
        ),
      );

      final colors = AppThemeColors.light;
      expect(style.foregroundColor!.resolve(<WidgetState>{}), colors.accent);
      expect(
        style.foregroundColor!.resolve(<WidgetState>{WidgetState.hovered}),
        colors.accentHover,
      );
      expect(
        style.foregroundColor!.resolve(<WidgetState>{WidgetState.pressed}),
        colors.accentHover,
      );
      expect(
        style.foregroundColor!.resolve(<WidgetState>{WidgetState.disabled}),
        colors.textSecondary,
      );
      expect(
        style.overlayColor!.resolve(<WidgetState>{WidgetState.hovered}),
        colors.accentHover.withValues(alpha: AppOpacity.hover),
      );
      expect(
        style.overlayColor!.resolve(<WidgetState>{WidgetState.pressed}),
        colors.accentHover.withValues(alpha: AppOpacity.pressed),
      );
      expect(style.overlayColor!.resolve(<WidgetState>{}), Colors.transparent);

      // Idle has no fill: the Material background stays transparent.
      final materialFinder = find.descendant(
        of: toggle,
        matching: find.byType(Material),
      );
      expect(materialFinder, findsOneWidget);
      final materialColor = tester.widget<Material>(materialFinder).color;
      expect(materialColor == null || materialColor.a == 0, isTrue);

      expect(toggleTooltip('local', '选择'), findsOneWidget);
      expect(toggleLabel('local', '选择'), findsOneWidget);
      expect(labelColor(tester, 'local', '选择'), colors.accent);
      expect(tester.getSize(toggle), const Size(52, 40));

      expect(ring(), findsOneWidget);
      expect(pill(), findsNothing);
      final idleRing = ringDecoration(tester);
      expect(idleRing.borderRadius, AppRadius.selectCapsuleBorder);
      expect(idleRing.border, isNull);
      expect(idleRing.color, isNull);
      expect(tester.getSize(ring()), const Size(52, 28));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'selecting done is an accentSoft capsule of 28 pt pill inside a 40 pt hit target',
    (tester) async {
      final c = localController();
      await pumpFiles(tester, c);

      await tester.tap(selectToggle('local'));
      await tester.pumpAndSettle();

      expect(toggleLabel('local', '完成'), findsOneWidget);
      expect(pill(), findsOneWidget);
      expect(ring(), findsNothing);

      final colors = AppThemeColors.light;
      final pillBox = tester.getRect(pill());
      expect(pillBox.size, const Size(52, 28));
      final hitBox = tester.getRect(selectToggle('local'));
      expect(hitBox.size, const Size(52, 40));
      // The 28 pt pill sits centred inside the 40 pt hit target.
      expect(pillBox.center.dx, closeTo(hitBox.center.dx, 0.01));
      expect(pillBox.center.dy, closeTo(hitBox.center.dy, 0.01));
      expect(pillBox.top - hitBox.top, 6);
      expect(hitBox.bottom - pillBox.bottom, 6);

      final decoration = pillDecoration(tester);
      expect(decoration.color, colors.accentSoft);
      expect(decoration.borderRadius, AppRadius.selectCapsuleBorder);
      expect(decoration.border, isNull);
      expect(labelColor(tester, 'local', '完成'), colors.accent);

      // The Material clip follows the radius-7 capsule shape.
      final material = tester.widget<Material>(
        find.descendant(
          of: selectToggle('local'),
          matching: find.byType(Material),
        ),
      );
      expect(
        material.shape,
        const RoundedRectangleBorder(
          borderRadius: AppRadius.selectCapsuleBorder,
        ),
      );
      expect(material.clipBehavior, Clip.antiAlias);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('pill min width padding and radius match the spec', (
    tester,
  ) async {
    expect(AppRadius.selectCapsule, 7);
    expect(
      AppRadius.selectCapsuleBorder,
      const BorderRadius.all(Radius.circular(7)),
    );

    // 1.0x: both states keep the 52 pt minimum width and the 28 pt pill.
    final c = localController();
    await pumpFiles(tester, c);
    final idleLabel = tester.getSize(toggleLabel('local', '选择'));
    expect(idleLabel.width + 12, lessThan(52));
    expect(tester.getSize(ring()), const Size(52, 28));
    expect(tester.getSize(selectToggle('local')), const Size(52, 40));

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    expect(tester.getSize(pill()), const Size(52, 28));
    expect(tester.getSize(selectToggle('local')), const Size(52, 40));

    // 1.3x: the pill grows to lineHeight + 8 while the hit target stays 40.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    final c13 = localController();
    await pumpFiles(tester, c13, scale: 1.3);
    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    final expected13 =
        TextScaler.linear(1.3).scale(13) * 18 / 13 + 8; // > 28 at 1.3x
    expect(tester.getSize(pill()).height, closeTo(expected13, 0.01));
    expect(tester.getSize(pill()).height, greaterThan(28));
    expect(tester.getSize(selectToggle('local')).height, 40);

    // 2.0x: side padding 10 in selecting and 6 idle; the pill height follows
    // lineHeight + 8 and the hit target follows the pill.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    final c20 = localController();
    await pumpFiles(tester, c20, scale: 2.0);

    final idleLabel20 = tester.getRect(toggleLabel('local', '选择'));
    final idleRing20 = tester.getRect(ring());
    expect(idleRing20.width, closeTo(idleLabel20.width + 12, 0.01));
    expect(idleRing20.width, greaterThan(52));
    expect(idleLabel20.left - idleRing20.left, closeTo(6, 0.01));
    expect(tester.getSize(selectToggle('local')).height, 44);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    final doneLabel20 = tester.getRect(toggleLabel('local', '完成'));
    final pill20 = tester.getRect(pill());
    final lineHeight20 = TextScaler.linear(2.0).scale(13) * 18 / 13;
    expect(pill20.height, closeTo(lineHeight20 + 8, 0.01));
    expect(pill20.height, 44);
    expect(pill20.width, closeTo(doneLabel20.width + 20, 0.01));
    expect(doneLabel20.left - pill20.left, closeTo(10, 0.01));
    expect(pill20.right - doneLabel20.right, closeTo(10, 0.01));
    expect(tester.getSize(selectToggle('local')).height, 44);
    expect(selectToggle('local'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'hover and pressed darken the pill and switch the label to accentHover',
    (tester) async {
      final c = localController();
      await pumpFiles(tester, c);
      await tester.tap(selectToggle('local'));
      await tester.pumpAndSettle();

      final colors = AppThemeColors.light;
      expect(pillDecoration(tester).color, colors.accentSoft);
      expect(labelColor(tester, 'local', '完成'), colors.accent);

      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: Offset.zero);
      final center = tester.getCenter(selectToggle('local'));
      await gesture.moveTo(center);
      await tester.pump();
      // The pill fill switches immediately; the label colour runs through
      // Material's 200 ms text-style transition.
      await tester.pump(const Duration(milliseconds: 250));

      final hoverFill = Color.alphaBlend(
        colors.accentHover.withValues(alpha: AppOpacity.hover),
        colors.accentSoft,
      );
      expect(pillDecoration(tester).color, hoverFill);
      expect(pillDecoration(tester).color, isNot(colors.accentSoft));
      expect(labelColor(tester, 'local', '完成'), colors.accentHover);

      await gesture.down(center);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      final pressedFill = Color.alphaBlend(
        colors.accentHover.withValues(alpha: AppOpacity.pressed),
        colors.accentSoft,
      );
      expect(pillDecoration(tester).color, pressedFill);
      expect(labelColor(tester, 'local', '完成'), colors.accentHover);

      await gesture.cancel();
      await tester.pump();
      await gesture.moveTo(const Offset(1, 1));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(pillDecoration(tester).color, colors.accentSoft);
      expect(labelColor(tester, 'local', '完成'), colors.accent);
      // Releasing the pointer far away must not have toggled selection.
      expect(toggleLabel('local', '完成'), findsOneWidget);
      await gesture.removePointer();
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'keyboard focus draws a 2 pt ring without changing size in both states',
    (tester) async {
      final c = localController();
      await pumpFiles(tester, c);
      final colors = AppThemeColors.light;

      final idleHit = tester.getRect(selectToggle('local'));
      final idleRingBox = tester.getRect(ring());
      final idleFocus = Focus.of(tester.element(toggleLabel('local', '选择')));
      idleFocus.requestFocus();
      // Focus changes apply in a microtask; the second pump paints the ring.
      await tester.pump();
      await tester.pump();
      expect(idleFocus.hasFocus, isTrue);
      final focusedIdleRing = ringDecoration(tester);
      expect(focusedIdleRing.border, Border.all(color: colors.focus, width: 2));
      expect(tester.getRect(selectToggle('local')), idleHit);
      expect(tester.getRect(ring()), idleRingBox);
      expect(ring(), findsOneWidget);
      expect(pill(), findsNothing);

      idleFocus.unfocus();
      await tester.pump();
      await tester.pump();
      expect(ringDecoration(tester).border, isNull);
      expect(tester.getRect(selectToggle('local')), idleHit);
      expect(tester.getRect(ring()), idleRingBox);

      await tester.tap(selectToggle('local'));
      await tester.pumpAndSettle();
      final pillBox = tester.getRect(pill());
      final hitBox = tester.getRect(selectToggle('local'));
      final doneFocus = Focus.of(tester.element(toggleLabel('local', '完成')));
      doneFocus.requestFocus();
      await tester.pump();
      await tester.pump();
      expect(doneFocus.hasFocus, isTrue);
      final focusedPill = pillDecoration(tester);
      expect(focusedPill.border, Border.all(color: colors.focus, width: 2));
      expect(tester.getRect(pill()), pillBox);
      expect(tester.getRect(selectToggle('local')), hitBox);

      doneFocus.unfocus();
      await tester.pump();
      await tester.pump();
      expect(pillDecoration(tester).border, isNull);
      expect(tester.getRect(pill()), pillBox);
      expect(tester.getRect(selectToggle('local')), hitBox);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('tooltips switch between select and exit selection', (
    tester,
  ) async {
    final c = localController();
    await pumpFiles(tester, c);

    expect(toggleTooltip('local', '选择'), findsOneWidget);
    expect(toggleTooltip('local', '退出选择'), findsNothing);
    expect(toggleTooltip('local', '退出选择，任务将继续'), findsNothing);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    expect(toggleTooltip('local', '退出选择'), findsOneWidget);
    expect(toggleTooltip('local', '选择'), findsNothing);

    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    expect(toggleTooltip('local', '选择'), findsOneWidget);
    expect(toggleTooltip('local', '退出选择'), findsNothing);

    final d = deviceController();
    await pumpFiles(tester, d, filesKey: const ValueKey('device'));
    await openDeviceTab(tester);
    expect(toggleTooltip('device', '选择'), findsOneWidget);
    await tester.tap(selectToggle('device'));
    await tester.pumpAndSettle();
    expect(toggleTooltip('device', '退出选择'), findsOneWidget);
    expect(toggleTooltip('device', '退出选择，任务将继续'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('entering selection does not move the search field', (
    tester,
  ) async {
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..exportedPaths = [localPath]
      ..files = [OfflineFileEntry(fileId: 1700000000, sizeBytes: 160)];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    final localBox = find.byKey(const ValueKey('local-recording-search-box'));
    final localBefore = tester.getRect(localBox);
    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    expect(tester.getRect(localBox), localBefore);
    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    expect(tester.getRect(localBox), localBefore);

    await openDeviceTab(tester);
    final deviceBox = find.byKey(const ValueKey('device-recording-search-box'));
    final deviceBefore = tester.getRect(deviceBox);
    await tester.tap(selectToggle('device'));
    await tester.pumpAndSettle();
    expect(tester.getRect(deviceBox), deviceBefore);
    await tester.tap(selectToggle('device'));
    await tester.pumpAndSettle();
    expect(tester.getRect(deviceBox), deviceBefore);
    expect(tester.takeException(), isNull);
  });

  testWidgets('capsule sits 8 pt after the sort control', (tester) async {
    final c = localController();
    await pumpFiles(tester, c);

    double gap() =>
        tester.getTopLeft(selectToggle('local')).dx -
        tester.getTopRight(sortControl('local')).dx;

    expect(gap(), AppSpacing.sm);
    expect(
      tester.getCenter(selectToggle('local')).dy,
      closeTo(tester.getCenter(sortControl('local')).dy, 0.01),
    );
    await tester.tap(selectToggle('local'));
    await tester.pumpAndSettle();
    expect(gap(), AppSpacing.sm);
    expect(
      tester.getCenter(selectToggle('local')).dy,
      closeTo(tester.getCenter(sortControl('local')).dy, 0.01),
    );

    // Wide layout: the sort control shows its status label, gap stays 8 pt.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    final wide = localController();
    await pumpFiles(tester, wide, size: const Size(640, 700));
    expect(find.text('按时间 · 新→旧'), findsOneWidget);
    expect(gap(), AppSpacing.sm);
    expect(tester.takeException(), isNull);
  });

  testWidgets('select and done fit 320 pt at 2.0 in both locales', (
    tester,
  ) async {
    for (final locale in const [Locale('zh'), Locale('en')]) {
      AppL10n.apply(locale);
      final zh = locale.languageCode == 'zh';
      final c = localController();
      await pumpFiles(
        tester,
        c,
        size: const Size(320, 740),
        scale: 2.0,
        filesKey: ValueKey('fit-$locale'),
      );

      expect(toggleLabel('local', zh ? '选择' : 'Select'), findsOneWidget);
      final idleHit = tester.getRect(selectToggle('local'));
      expect(idleHit.height, 44);
      // The capsule stays flush with the 20 pt content edge.
      expect(idleHit.right, closeTo(300, 0.5));
      expect(tester.takeException(), isNull);

      await tester.tap(selectToggle('local'));
      await tester.pumpAndSettle();
      expect(toggleLabel('local', zh ? '完成' : 'Done'), findsOneWidget);
      final doneHit = tester.getRect(selectToggle('local'));
      expect(doneHit.height, 44);
      expect(doneHit.right, closeTo(300, 0.5));
      expect(
        tester
            .getSize(find.byKey(const ValueKey('local-recording-search-box')))
            .width,
        greaterThan(0),
      );
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets(
    'capsule label contrast is at least 4.5 in every state and theme',
    (tester) async {
      for (final dark in const [false, true]) {
        final theme = dark ? AppTheme.dark : AppTheme.light;
        final colors = dark ? AppThemeColors.dark : AppThemeColors.light;
        final bg = colors.bgWindow;

        // Idle, rest and hover/pressed on the pill.
        final c = localController();
        await pumpFiles(
          tester,
          c,
          theme: theme,
          filesKey: ValueKey('contrast-$dark'),
        );

        expect(labelColor(tester, 'local', '选择'), colors.accent);
        final idleRatio = contrastRatio(colors.accent, bg);
        expect(idleRatio, greaterThanOrEqualTo(4.5));
        expect(idleRatio, closeTo(dark ? 7.40 : 5.39, 0.05));
        // The idle focus ring sits on the page background.
        expect(contrastRatio(colors.focus, bg), greaterThanOrEqualTo(3.0));

        // Idle hover/pressed: the label switches to accentHover over the
        // accentHover ink overlay composited on the page background.
        final idleGesture = await tester.createGesture(
          kind: PointerDeviceKind.mouse,
        );
        await idleGesture.addPointer(location: Offset.zero);
        final idleCenter = tester.getCenter(selectToggle('local'));
        await idleGesture.moveTo(idleCenter);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(labelColor(tester, 'local', '选择'), colors.accentHover);
        final idleHoverBg = Color.alphaBlend(
          colors.accentHover.withValues(alpha: AppOpacity.hover),
          bg,
        );
        final idleHoverRatio = contrastRatio(colors.accentHover, idleHoverBg);
        expect(idleHoverRatio, greaterThanOrEqualTo(4.5));
        expect(idleHoverRatio, closeTo(dark ? 8.02 : 5.75, 0.05));
        await idleGesture.down(idleCenter);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(labelColor(tester, 'local', '选择'), colors.accentHover);
        final idlePressedBg = Color.alphaBlend(
          colors.accentHover.withValues(alpha: AppOpacity.pressed),
          bg,
        );
        final idlePressedRatio = contrastRatio(
          colors.accentHover,
          idlePressedBg,
        );
        expect(idlePressedRatio, greaterThanOrEqualTo(4.5));
        expect(idlePressedRatio, closeTo(dark ? 7.35 : 5.41, 0.05));
        await idleGesture.cancel();
        await tester.pump();
        await idleGesture.moveTo(const Offset(1, 1));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await idleGesture.removePointer();
        await tester.pump();
        expect(labelColor(tester, 'local', '选择'), colors.accent);

        await tester.tap(selectToggle('local'));
        await tester.pumpAndSettle();

        expect(pillDecoration(tester).color, colors.accentSoft);
        expect(labelColor(tester, 'local', '完成'), colors.accent);
        final restRatio = contrastRatio(
          labelColor(tester, 'local', '完成'),
          pillDecoration(tester).color!,
        );
        expect(restRatio, greaterThanOrEqualTo(4.5));
        expect(restRatio, closeTo(dark ? 4.81 : 4.62, 0.05));

        // Focus ring on the rest pill.
        final doneFocus = Focus.of(tester.element(toggleLabel('local', '完成')));
        doneFocus.requestFocus();
        await tester.pump();
        await tester.pump();
        final restBorder = pillDecoration(tester).border! as Border;
        expect(restBorder.top.color, colors.focus);
        expect(restBorder.top.width, 2);
        final ringRest = contrastRatio(colors.focus, colors.accentSoft);
        expect(ringRest, greaterThanOrEqualTo(3.0));
        expect(ringRest, closeTo(dark ? 4.81 : 4.62, 0.05));
        doneFocus.unfocus();
        await tester.pump();
        await tester.pump();

        final gesture = await tester.createGesture(
          kind: PointerDeviceKind.mouse,
        );
        await gesture.addPointer(location: Offset.zero);
        final center = tester.getCenter(selectToggle('local'));
        await gesture.moveTo(center);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        final hoverFill = Color.alphaBlend(
          colors.accentHover.withValues(alpha: AppOpacity.hover),
          colors.accentSoft,
        );
        expect(pillDecoration(tester).color, hoverFill);
        expect(labelColor(tester, 'local', '完成'), colors.accentHover);
        final hoverRatio = contrastRatio(colors.accentHover, hoverFill);
        expect(hoverRatio, greaterThanOrEqualTo(4.5));
        expect(hoverRatio, closeTo(dark ? 5.15 : 4.96, 0.1));
        final ringHover = contrastRatio(colors.focus, hoverFill);
        expect(ringHover, greaterThanOrEqualTo(3.0));
        expect(ringHover, closeTo(dark ? 4.09 : 4.13, 0.05));

        await gesture.down(center);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        final pressedFill = Color.alphaBlend(
          colors.accentHover.withValues(alpha: AppOpacity.pressed),
          colors.accentSoft,
        );
        expect(pillDecoration(tester).color, pressedFill);
        expect(labelColor(tester, 'local', '完成'), colors.accentHover);
        final pressedRatio = contrastRatio(colors.accentHover, pressedFill);
        expect(pressedRatio, greaterThanOrEqualTo(4.5));
        expect(pressedRatio, closeTo(dark ? 4.75 : 4.69, 0.1));
        final ringPressed = contrastRatio(colors.focus, pressedFill);
        expect(ringPressed, greaterThanOrEqualTo(3.0));
        expect(ringPressed, closeTo(dark ? 3.77 : 3.90, 0.05));

        await gesture.cancel();
        await tester.pump();
        await gesture.moveTo(const Offset(1, 1));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await gesture.removePointer();
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();

        // Idle disabled: a busy device tab closes the entry; label drops to
        // textSecondary on the page background.
        final busy = RecorderController(loadPersistedState: false)
          ..connected = true
          ..phase = AppPhase.busy
          ..files = [OfflineFileEntry(fileId: 1700000000, sizeBytes: 160)];
        addTearDown(busy.dispose);
        await pumpFiles(
          tester,
          busy,
          theme: theme,
          filesKey: ValueKey('busy-$dark'),
        );
        await openDeviceTab(tester);
        expect(
          tester.widget<TextButton>(selectToggle('device')).onPressed,
          isNull,
        );
        expect(labelColor(tester, 'device', '选择'), colors.textSecondary);
        final idleDisabledRatio = contrastRatio(colors.textSecondary, bg);
        expect(idleDisabledRatio, greaterThanOrEqualTo(4.5));
        expect(idleDisabledRatio, closeTo(dark ? 6.52 : 5.66, 0.05));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();

        // Selecting during a batch transcription: the capsule stays enabled
        // because leaving selection never cancels the running task, and the
        // tooltip says so. The label stays accent on the accentSoft pill.
        final transcribing = _ToggleableTranscribingController()
          ..exportedPaths = [localPath];
        addTearDown(transcribing.dispose);
        await pumpFiles(
          tester,
          transcribing,
          theme: theme,
          filesKey: ValueKey('transcribing-$dark'),
        );
        await tester.tap(selectToggle('local'));
        await tester.pumpAndSettle();
        transcribing.transcribing = true;
        transcribing.notifyListeners();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(
          tester.widget<TextButton>(selectToggle('local')).onPressed,
          isNotNull,
          reason: 'leaving selection during a batch task stays available',
        );
        expect(toggleTooltip('local', '退出选择，任务将继续'), findsOneWidget);
        expect(pillDecoration(tester).color, colors.accentSoft);
        expect(labelColor(tester, 'local', '完成'), colors.accent);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();

        // Selecting disabled: the local tab disables the capsule while it
        // prepares the selected share (toolbar save tapped, preparation pending);
        // the label drops to textBody on accentSoft.
        final saving = _HeldShareController()..exportedPaths = [localPath];
        addTearDown(saving.dispose);
        addTearDown(() {
          if (!saving.gate.isCompleted) {
            saving.gate.complete(const <String>[]);
          }
        });
        await pumpFiles(
          tester,
          saving,
          theme: theme,
          filesKey: ValueKey('saving-$dark'),
        );
        await tester.tap(selectToggle('local'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('recording-row-$localPath')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('保存所选'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(saving.calls, [
          [localPath],
        ]);
        expect(
          tester.widget<TextButton>(selectToggle('local')).onPressed,
          isNull,
          reason: 'the capsule is disabled while the share is prepared',
        );
        expect(pillDecoration(tester).color, colors.accentSoft);
        expect(labelColor(tester, 'local', '完成'), colors.textBody);
        final selectingDisabledRatio = contrastRatio(
          colors.textBody,
          colors.accentSoft,
        );
        expect(selectingDisabledRatio, greaterThanOrEqualTo(4.5));
        expect(selectingDisabledRatio, closeTo(dark ? 7.99 : 9.42, 0.05));
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }
    },
  );
}

class _ToggleableTranscribingController extends RecorderController {
  _ToggleableTranscribingController() : super(loadPersistedState: false);

  bool transcribing = false;

  @override
  bool get batchTranscriptionActive => transcribing;
}

/// Holds the local share preparation open so the tab stays in its saving state
/// while the test inspects the disabled capsule.
class _HeldShareController extends RecorderController {
  _HeldShareController() : super(loadPersistedState: false);

  final List<List<String>> calls = [];
  final Completer<List<String>> gate = Completer<List<String>>();

  @override
  Future<List<String>> prepareLocalSharePaths(Iterable<String> paths) {
    calls.add(paths.toList(growable: false));
    return gate.future;
  }
}
