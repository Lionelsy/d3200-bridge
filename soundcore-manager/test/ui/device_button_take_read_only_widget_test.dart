// 设备按键 take 只读的界面表现：内嵌 live hero 的只读说明与尺寸自适应、
// 窄幅详情底部控件、外壳活动录音条与设备页录音控件的禁用与原因提示。
//
// 只经真实 RecorderController（配 DeviceTakeAuthority 混入）驱动的公开 UI
// 断言；不覆写 can*Recording，让真实能力 getter 决定按钮是否可用。
// 覆盖：
//   - 内嵌 live hero 在六个视口 × 五档文字缩放 × 中英文 × 明暗主题下：设备按键
//     take 无已录时长时显示「设备按键发起」与完整说明（先按槽位换行，放不下整句
//     时逐步缩小，到 0.40 仍放不下才整体适配——所有 3.0× 单元与测试字体里英文的
//     2.0× 单元都会走到；句子永不被省略号截断），暂停与结束禁用并以只读原因作为
//     tooltip；带已录时长时计时器优先、不显示说明；无控制证明的 take 用「录音状
//     态待确认」标题与待确认原因；
//   - 内嵌 live hero 的只读说明重新测量：槽位不变时系统字间距覆盖、粗体开启或
//     祖先 DefaultTextStyle 的字段变化各重新测量一次且说明完整落在槽位内，行高
//     倍率覆盖同时改变槽位高度后重新测量并完整落在新槽位内；整体适配的说明
//     按绘制出来的标题宽度加宽，系统字距把标题撑宽时标题仍完整；同一说明的重建
//     不重新布局两个段落（缩放器等值，真实改变缩放时才重新布局）；窗口变窄恰重新
//     测量一次；只改槽位宽度或只改文字缩放各恰重新测量一次，其后的不变重建不再
//     测量；
//   - 窄幅详情的底部控件：直播/暂停的设备按键 take 显示原因行并禁用继续与结束，
//     暂停的未确认 take 用待确认原因，离线暂停仍保留「连接设备」入口；
//   - 外壳活动录音条：直播与暂停只读 take 的 tooltip 与禁用、不新增说明行；
//     可控 take 保持默认 tooltip 与可用按钮；
//   - 设备页录音控件：直播、暂停、待确认只读 take 的禁用与原因 tooltip，
//     可控 App take 的暂停、继续、结束保持可用。

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/device_screen.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/ui/widgets/embedded_live_hero.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/device_take_authority.dart';
import '../support/localized_app.dart';
import '../support/settings_surface_isolation.dart';

const String _zhDeviceTakeTitle = '设备按键发起';
const String _zhDeviceTakeHint = '请在录音豆上按键结束，设备原文件自动保留';
const String _zhDeviceTakeReadOnly = '本次录音由设备按键发起，请在录音豆上操作';
const String _zhTakeUnknownTitle = '录音状态待确认';
const String _zhTakeUnconfirmedReadOnly = '录音状态待确认，请在录音豆上操作';
const String _enDeviceTakeTitle = 'Device-started';
const String _enDeviceTakeHint =
    'End it on the recorder. The device recording is kept.';
const String _enDeviceTakeReadOnly =
    'This recording was started with the device button. '
    'Control it on the recorder.';

const _noteTitleKey = ValueKey('recording-detail-live-note-title');
const _noteHintKey = ValueKey('recording-detail-live-note-hint');
const _noteFittedKey = ValueKey('recording-detail-live-note-fitted');
const _liveHeroKey = ValueKey('recording-detail-live-hero');
const _timerKey = ValueKey('recording-detail-live-timer');
const _pauseKey = ValueKey('pause-recording');
const _resumeKey = ValueKey('resume-recording');
const _stopKey = ValueKey('stop-recording');
const _reasonKey = ValueKey('live-controls-readonly-reason');
const _connectKey = ValueKey('connect-device');
const _barKey = ValueKey('active-recording-bar');
const _barPauseKey = ValueKey('active-recording-bar-pause');
const _barResumeKey = ValueKey('active-recording-bar-resume');
const _barStopKey = ValueKey('active-recording-bar-stop');
const _barReasonKey = ValueKey('active-recording-bar-readonly-reason');
const _deviceStopKey = ValueKey('stop-recording-device');

VoidCallback? _onPressed(WidgetTester tester, Finder finder) {
  final widget = tester.widget(finder);
  if (widget is IconButton) return widget.onPressed;
  if (widget is ButtonStyleButton) return widget.onPressed;
  if (widget is AccentButton) return widget.onPressed;
  fail('unexpected button widget: ${widget.runtimeType}');
}

String? _tooltipMessage(WidgetTester tester, Finder finder) {
  final tooltip = find.ancestor(of: finder, matching: find.byType(Tooltip));
  expect(tooltip, findsOneWidget);
  return tester.widget<Tooltip>(tooltip).message;
}

/// Painted font size of a note paragraph: its own scaled font size times the
/// scale a fitted note's wrapper paints it with (1 when the note is not
/// fitted).
double _paintedFontSize(WidgetTester tester, Finder finder, double fontSize) {
  final paragraph = tester.renderObject<RenderParagraph>(finder);
  final layoutHeight = tester.getSize(finder).height;
  final paintedHeight = tester.getRect(finder).height;
  final wrapperScale = layoutHeight == 0 ? 1.0 : paintedHeight / layoutHeight;
  return paragraph.textScaler.scale(fontSize) * wrapperScale;
}

/// Asserts the painted title and hint stay inside the slot the console gives
/// the note: the console's content width across the height reserved for the
/// note. A fitted note may be narrower than the slot, never taller.
void _expectNoteInsideSlot(
  WidgetTester tester,
  Finder titleFinder,
  Finder hintFinder,
  String tag,
) {
  final noteFinder = find
      .ancestor(of: titleFinder, matching: find.byType(LayoutBuilder))
      .first;
  final footprint = tester.getRect(noteFinder);
  final consoleFinder = find
      .ancestor(of: noteFinder, matching: find.byType(Column))
      .first;
  final console = tester.getRect(consoleFinder);
  final slot = Rect.fromLTWH(
    console.left,
    footprint.top,
    console.width,
    footprint.height,
  );
  for (final rect in [
    footprint,
    tester.getRect(titleFinder),
    tester.getRect(hintFinder),
  ]) {
    expect(rect.width, greaterThan(0), reason: tag);
    expect(rect.height, greaterThan(0), reason: tag);
    expect(rect.left, greaterThanOrEqualTo(slot.left - 0.01), reason: tag);
    expect(rect.top, greaterThanOrEqualTo(slot.top - 0.01), reason: tag);
    expect(rect.right, lessThanOrEqualTo(slot.right + 0.01), reason: tag);
    expect(rect.bottom, lessThanOrEqualTo(slot.bottom + 0.01), reason: tag);
  }
}

/// Outcomes pinned for the four hero matrix cells: whether the note is
/// fitted, the hint's line limit (null wraps to the natural line count) and
/// the painted hint font size in points.
({bool fitted, int? hintLines, double? painted})? _pinnedHeroCell(
  AppLocale locale,
  Size size,
  double scale,
) {
  final zh = locale == AppLocale.zh;
  if (size == const Size(720, 560) && scale == 1.0) {
    return zh
        ? (fitted: false, hintLines: 3, painted: 12.0)
        : (fitted: false, hintLines: 4, painted: 9.36);
  }
  if (size == const Size(480, 400) && scale == 1.0) {
    return zh
        ? (fitted: false, hintLines: 2, painted: 11.58)
        : (fitted: false, hintLines: 3, painted: 7.86);
  }
  if (size == const Size(480, 700) && scale == 2.0) {
    return zh
        ? (fitted: false, hintLines: 2, painted: 11.52)
        : (fitted: true, hintLines: null, painted: null);
  }
  if (size == const Size(390, 844) && scale == 2.0) {
    return zh
        ? (fitted: false, hintLines: 2, painted: 12.36)
        : (fitted: true, hintLines: null, painted: null);
  }
  return null;
}

Finder _noteTitleFinder() => find.descendant(
  of: find.byKey(_liveHeroKey),
  matching: find.byKey(_noteTitleKey),
);

Finder _noteHintFinder() => find.descendant(
  of: find.byKey(_liveHeroKey),
  matching: find.byKey(_noteHintKey),
);

/// Slot the console gives the read-only note: the console's content width
/// across the height reserved for the note.
Size _noteSlot(WidgetTester tester, Finder titleFinder) {
  final noteFinder = find
      .ancestor(of: titleFinder, matching: find.byType(LayoutBuilder))
      .first;
  final footprint = tester.getRect(noteFinder);
  final consoleFinder = find
      .ancestor(of: noteFinder, matching: find.byType(Column))
      .first;
  final console = tester.getRect(consoleFinder);
  return Size(console.width, footprint.height);
}

/// Style the note's [Text] widget resolves and paints its paragraph with.
TextStyle _paintedNoteStyle(WidgetTester tester, Finder finder) {
  final paragraph = tester.renderObject<RenderParagraph>(finder);
  final span = paragraph.text;
  expect(span, isA<TextSpan>());
  return (span as TextSpan).style!;
}

/// Counts the `scale()` calls a text layout makes, per requested font size.
///
/// The live hero probes the ambient scaler at 13 pt on every build to size
/// its layout; the note's title and hint are 12 pt, so [callsFor] isolates
/// the note paragraphs (and the planner) from that ambient probe.
class _CountingTextScaler extends TextScaler {
  _CountingTextScaler(this.inner);

  final TextScaler inner;
  final Map<double, int> _calls = <double, int>{};

  int callsFor(double fontSize) => _calls[fontSize] ?? 0;

  @override
  double scale(double fontSize) {
    _calls[fontSize] = (_calls[fontSize] ?? 0) + 1;
    return inner.scale(fontSize);
  }

  @override
  // The deprecated estimate is still part of the TextScaler API this adapter
  // forwards.
  // ignore: deprecated_member_use
  double get textScaleFactor => inner.textScaleFactor;
}

/// Read-only device take controller whose view shows the live hero note.
_AuthorityController _noteController(RecordingReference reference) {
  final c = _AuthorityController()
    ..connected = true
    ..recording = true
    ..controllable = false
    ..deviceTake = true;
  c.views[reference.key] = RecordingViewData(
    reference: reference,
    title: '设备按键录音',
    text: '实时文字',
    live: true,
    audioLocked: true,
  );
  addTearDown(c.dispose);
  return c;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);
  setUp(() => AppL10n.apply(const Locale('zh')));

  Future<void> pumpHero(
    WidgetTester tester,
    _AuthorityController c,
    RecordingReference reference, {
    required AppLocale locale,
    Size size = const Size(720, 560),
    double scale = 1,
    bool dark = false,
  }) async {
    await pumpLocalized(
      tester,
      Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      locale: locale,
      size: size,
      scale: scale,
      theme: dark ? AppTheme.dark : AppTheme.light,
      controller: c,
    );
  }

  Future<void> pumpNarrowDetail(
    WidgetTester tester,
    _AuthorityController c,
    RecordingReference reference,
  ) async {
    await pumpLocalized(
      tester,
      RecordingDetailScreen(reference: reference),
      locale: AppLocale.zh,
      size: const Size(390, 844),
      theme: AppTheme.light,
      controller: c,
    );
  }

  Future<void> pumpShell(WidgetTester tester, _AuthorityController c) async {
    await pumpLocalized(
      tester,
      const AppShell(),
      locale: AppLocale.zh,
      size: const Size(390, 844),
      theme: AppTheme.light,
      controller: c,
    );
    await tester.pump();
  }

  Future<void> pumpDeviceScreen(
    WidgetTester tester,
    _AuthorityController c,
  ) async {
    await pumpLocalized(
      tester,
      const DeviceScreen(),
      locale: AppLocale.zh,
      size: const Size(390, 1600),
      theme: AppTheme.light,
      controller: c,
    );
    await tester.pump();
  }

  _AuthorityController online() {
    final c = _AuthorityController()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        productCode: 'D3200',
        macAddress: 'AA:BB:CC:DD:EE:FF',
        isD3200: true,
      );
    addTearDown(c.dispose);
    return c;
  }

  AccentButton accent(WidgetTester tester, String label) =>
      tester.widget<AccentButton>(
        find.ancestor(
          of: find.text(label),
          matching: find.byType(AccentButton),
        ),
      );

  // ── 内嵌 live hero ───────────────────────────────────────────────

  const heroSizes = <Size>[
    Size(720, 560),
    Size(480, 400),
    Size(480, 700),
    Size(390, 844),
    Size(1180, 760),
    Size(900, 560),
  ];
  const heroScales = <double>[1.0, 1.3, 1.5, 2.0, 3.0];

  for (final locale in const [AppLocale.zh, AppLocale.en]) {
    for (final dark in const [false, true]) {
      testWidgets(
        'live hero read-only note shows the whole sentence at every viewport '
        'size and text scale (${locale.name}, ${dark ? 'dark' : 'light'})',
        (tester) async {
          const reference = RecordingReference(sessionId: 'hero-device-take');
          final c = _AuthorityController()
            ..connected = true
            ..recording = true
            ..controllable = false
            ..deviceTake = true;
          c.views[reference.key] = const RecordingViewData(
            reference: reference,
            title: '设备按键录音',
            text: '实时文字',
            live: true,
            audioLocked: true,
          );
          addTearDown(c.dispose);
          expect(c.isDeviceButtonTake, isTrue);
          expect(c.canControlActiveTake, isFalse);
          expect(c.activeTakeReadOnly, isTrue);
          final isZh = locale == AppLocale.zh;
          final l = lookupAppLocalizations(
            isZh ? const Locale('zh') : const Locale('en'),
          );
          final expectedTitle = isZh ? _zhDeviceTakeTitle : _enDeviceTakeTitle;
          final expectedHint = isZh ? _zhDeviceTakeHint : _enDeviceTakeHint;
          final expectedReason = isZh
              ? _zhDeviceTakeReadOnly
              : _enDeviceTakeReadOnly;
          expect(l.detailDeviceTakeTitle, expectedTitle);
          expect(l.detailDeviceTakeHint, expectedHint);
          expect(l.deviceTakeReadOnly, expectedReason);
          for (final size in heroSizes) {
            for (final scale in heroScales) {
              await pumpHero(
                tester,
                c,
                reference,
                locale: locale,
                size: size,
                scale: scale,
                dark: dark,
              );
              final tag =
                  '${locale.name} ${dark ? 'dark' : 'light'} '
                  '$size @${scale}x';
              expect(tester.takeException(), isNull, reason: tag);
              final hero = find.byKey(_liveHeroKey);
              expect(hero, findsOneWidget, reason: tag);
              final titleFinder = find.descendant(
                of: hero,
                matching: find.byKey(_noteTitleKey),
              );
              final hintFinder = find.descendant(
                of: hero,
                matching: find.byKey(_noteHintKey),
              );
              expect(titleFinder, findsOneWidget, reason: tag);
              expect(hintFinder, findsOneWidget, reason: tag);
              final title = tester.widget<Text>(titleFinder);
              expect(title.data, expectedTitle, reason: tag);
              expect(title.maxLines, 1, reason: tag);
              expect(title.overflow, TextOverflow.ellipsis, reason: tag);
              final hint = tester.widget<Text>(hintFinder);
              expect(hint.data, expectedHint, reason: tag);
              final titleParagraph = tester.renderObject<RenderParagraph>(
                titleFinder,
              );
              final hintParagraph = tester.renderObject<RenderParagraph>(
                hintFinder,
              );
              expect(titleParagraph.didExceedMaxLines, isFalse, reason: tag);
              expect(hintParagraph.didExceedMaxLines, isFalse, reason: tag);
              final fittedFinder = find.descendant(
                of: hero,
                matching: find.byKey(_noteFittedKey),
              );
              final pinned = _pinnedHeroCell(locale, size, scale);
              if (pinned != null) {
                expect(
                  fittedFinder,
                  pinned.fitted ? findsOneWidget : findsNothing,
                  reason: tag,
                );
              } else if (scale == 3.0) {
                expect(fittedFinder, findsOneWidget, reason: tag);
              } else if (isZh) {
                expect(fittedFinder, findsNothing, reason: tag);
              }
              final fitted = fittedFinder.evaluate().isNotEmpty;
              expect(
                hint.overflow,
                fitted ? TextOverflow.visible : TextOverflow.ellipsis,
                reason: tag,
              );
              if (pinned != null) {
                expect(hint.maxLines, pinned.hintLines, reason: tag);
              } else if (fitted) {
                expect(hint.maxLines, isNull, reason: tag);
              } else {
                expect(hint.maxLines, inInclusiveRange(1, 4), reason: tag);
              }
              _expectNoteInsideSlot(tester, titleFinder, hintFinder, tag);
              final paintedHint = _paintedFontSize(tester, hintFinder, 12);
              if (pinned?.painted != null) {
                expect(
                  paintedHint,
                  closeTo(pinned!.painted!, 0.01),
                  reason: tag,
                );
              }
              if (isZh && scale <= 2.0) {
                // Chinese metrics are real in the test font: up to 2.0x the
                // whole sentence is never painted smaller than 10 pt.
                expect(paintedHint, greaterThanOrEqualTo(10.0), reason: tag);
              }
              final pauseFinder = find.byKey(_pauseKey);
              final stopFinder = find.byKey(_stopKey);
              expect(pauseFinder, findsOneWidget, reason: tag);
              expect(stopFinder, findsOneWidget, reason: tag);
              expect(_onPressed(tester, pauseFinder), isNull, reason: tag);
              expect(_onPressed(tester, stopFinder), isNull, reason: tag);
              expect(
                tester.widget<IconButton>(pauseFinder).tooltip,
                expectedReason,
                reason: tag,
              );
              expect(
                _tooltipMessage(tester, stopFinder),
                expectedReason,
                reason: tag,
              );
              expect(
                find.byTooltip(expectedReason),
                findsNWidgets(2),
                reason: tag,
              );
              expect(find.byTooltip(l.detailPause), findsNothing, reason: tag);
              expect(
                find.byTooltip(l.menuStopRecording),
                findsNothing,
                reason: tag,
              );
            }
          }
          await tester.pumpWidget(const SizedBox.shrink());
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets(
    'live hero measures the read-only note again only when its inputs change',
    (tester) async {
      const reference = RecordingReference(sessionId: 'hero-note-measure');
      final c = _AuthorityController()
        ..connected = true
        ..recording = true
        ..controllable = false
        ..deviceTake = true;
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        title: '设备按键录音',
        text: '实时文字',
        live: true,
        audioLocked: true,
      );
      addTearDown(c.dispose);
      late StateSetter rebuildScreen;
      await pumpLocalized(
        tester,
        StatefulBuilder(
          builder: (context, setState) {
            rebuildScreen = setState;
            return Scaffold(
              body: RecordingDetailScreen(reference: reference, embedded: true),
            );
          },
        ),
        locale: AppLocale.zh,
        size: const Size(720, 560),
        theme: AppTheme.light,
        controller: c,
      );
      expect(find.byKey(_noteHintKey), findsOneWidget);
      final measured = debugReadOnlyNotePlanCalls;
      expect(measured, greaterThan(0));

      // 同一说明的重建（状态刷新与界面重建）：槽位、文案与缩放都没变，
      // 不重新测量。
      for (var i = 0; i < 3; i++) {
        c.notifyListeners();
        rebuildScreen(() {});
        await tester.pump();
      }
      expect(find.byKey(_noteHintKey), findsOneWidget);
      expect(debugReadOnlyNotePlanCalls, measured);

      // 窗口变窄：槽位变了，重新测量一次，句子仍然完整。
      tester.view.physicalSize = const Size(480, 400);
      await tester.pump();
      final remarkasured = debugReadOnlyNotePlanCalls;
      expect(remarkasured - measured, 1);
      final hint = tester.renderObject<RenderParagraph>(
        find.byKey(_noteHintKey),
      );
      expect(hint.didExceedMaxLines, isFalse);
      for (var i = 0; i < 3; i++) {
        c.notifyListeners();
        rebuildScreen(() {});
        await tester.pump();
      }
      expect(debugReadOnlyNotePlanCalls, remarkasured);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'live hero read-only note re-measures when a word spacing override arrives',
    (tester) async {
      const reference = RecordingReference(sessionId: 'hero-note-word-spacing');
      final c = _noteController(reference);
      double? wordSpacing;
      late StateSetter rebuildScreen;
      await pumpLocalized(
        tester,
        StatefulBuilder(
          builder: (context, setState) {
            rebuildScreen = setState;
            return MediaQuery(
              data: MediaQuery.of(context).applyTextStyleOverrides(
                lineHeightScaleFactorOverride: null,
                letterSpacingOverride: null,
                wordSpacingOverride: wordSpacing,
                paragraphSpacingOverride: null,
              ),
              child: Scaffold(
                body: RecordingDetailScreen(
                  reference: reference,
                  embedded: true,
                ),
              ),
            );
          },
        ),
        locale: AppLocale.en,
        size: const Size(720, 560),
        theme: AppTheme.light,
        controller: c,
      );
      final titleFinder = _noteTitleFinder();
      final hintFinder = _noteHintFinder();
      expect(titleFinder, findsOneWidget);
      expect(hintFinder, findsOneWidget);
      expect(_noteSlot(tester, titleFinder), const Size(150, 78));
      expect(tester.widget<Text>(hintFinder).maxLines, 4);
      expect(_paintedNoteStyle(tester, hintFinder).wordSpacing, isNull);
      final measured = debugReadOnlyNotePlanCalls;
      expect(measured, greaterThan(0));

      // 系统字间距覆盖到达，槽位没有变：重新测量一次，说明完整落在槽位内。
      rebuildScreen(() => wordSpacing = 6);
      await tester.pump();
      expect(_paintedNoteStyle(tester, hintFinder).wordSpacing, 6.0);
      expect(_noteSlot(tester, titleFinder), const Size(150, 78));
      expect(debugReadOnlyNotePlanCalls - measured, 1);
      final hint = tester.renderObject<RenderParagraph>(hintFinder);
      expect(hint.didExceedMaxLines, isFalse);
      _expectNoteInsideSlot(tester, titleFinder, hintFinder, 'word spacing');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'live hero read-only note re-measures when a line height override arrives',
    (tester) async {
      const reference = RecordingReference(sessionId: 'hero-note-line-height');
      final c = _noteController(reference);
      double? lineHeightScaleFactor;
      late StateSetter rebuildScreen;
      await pumpLocalized(
        tester,
        StatefulBuilder(
          builder: (context, setState) {
            rebuildScreen = setState;
            return MediaQuery(
              data: MediaQuery.of(context).applyTextStyleOverrides(
                lineHeightScaleFactorOverride: lineHeightScaleFactor,
                letterSpacingOverride: null,
                wordSpacingOverride: null,
                paragraphSpacingOverride: null,
              ),
              child: Scaffold(
                body: RecordingDetailScreen(
                  reference: reference,
                  embedded: true,
                ),
              ),
            );
          },
        ),
        locale: AppLocale.en,
        size: const Size(720, 560),
        theme: AppTheme.light,
        controller: c,
      );
      final titleFinder = _noteTitleFinder();
      final hintFinder = _noteHintFinder();
      expect(titleFinder, findsOneWidget);
      expect(hintFinder, findsOneWidget);
      expect(_noteSlot(tester, titleFinder), const Size(150, 78));
      expect(tester.widget<Text>(hintFinder).maxLines, 4);
      final measured = debugReadOnlyNotePlanCalls;
      expect(measured, greaterThan(0));

      // 系统行高倍率覆盖到达（替换样式自身的 16/12，而不是相乘）：说明的
      // 行高变大，hero 的标签行也随之变高，槽位从 150x78 收到 150x70。重新
      // 测量一次，说明完整落在槽位内。
      rebuildScreen(() => lineHeightScaleFactor = 2.0);
      await tester.pump();
      expect(_paintedNoteStyle(tester, hintFinder).height, 2.0);
      expect(_noteSlot(tester, titleFinder), const Size(150, 70));
      expect(debugReadOnlyNotePlanCalls - measured, 1);
      // 按替换后的行高 2.0 测得的计划是 0.625、三行；若把覆盖当作与样式自身
      // 的 16/12 相乘，计划会是 0.545。
      expect(tester.widget<Text>(hintFinder).maxLines, 3);
      expect(_paintedFontSize(tester, hintFinder, 12), closeTo(7.5, 0.01));
      final hint = tester.renderObject<RenderParagraph>(hintFinder);
      expect(hint.didExceedMaxLines, isFalse);
      _expectNoteInsideSlot(tester, titleFinder, hintFinder, 'line height');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'live hero read-only note re-measures when bold text is turned on',
    (tester) async {
      const reference = RecordingReference(sessionId: 'hero-note-bold-text');
      final c = _noteController(reference);
      var boldText = false;
      late StateSetter rebuildScreen;
      await pumpLocalized(
        tester,
        StatefulBuilder(
          builder: (context, setState) {
            rebuildScreen = setState;
            return MediaQuery(
              data: MediaQuery.of(context).copyWith(boldText: boldText),
              child: Scaffold(
                body: RecordingDetailScreen(
                  reference: reference,
                  embedded: true,
                ),
              ),
            );
          },
        ),
        locale: AppLocale.en,
        size: const Size(720, 560),
        theme: AppTheme.light,
        controller: c,
      );
      final titleFinder = _noteTitleFinder();
      final hintFinder = _noteHintFinder();
      expect(titleFinder, findsOneWidget);
      expect(hintFinder, findsOneWidget);
      expect(_noteSlot(tester, titleFinder), const Size(150, 78));
      expect(
        _paintedNoteStyle(tester, hintFinder).fontWeight,
        isNot(FontWeight.bold),
      );
      final measured = debugReadOnlyNotePlanCalls;
      expect(measured, greaterThan(0));

      // 系统粗体开启：测试字体没有粗体字宽，不锁定计划结果，但计划要把粗体
      // 并入测量的样式，所以重新测量一次。
      rebuildScreen(() => boldText = true);
      await tester.pump();
      expect(_paintedNoteStyle(tester, hintFinder).fontWeight, FontWeight.bold);
      expect(_noteSlot(tester, titleFinder), const Size(150, 78));
      expect(debugReadOnlyNotePlanCalls - measured, 1);
      final hint = tester.renderObject<RenderParagraph>(hintFinder);
      expect(hint.didExceedMaxLines, isFalse);
      _expectNoteInsideSlot(tester, titleFinder, hintFinder, 'bold text');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'live hero read-only note re-measures when an ancestor text style metric changes',
    (tester) async {
      const reference = RecordingReference(sessionId: 'hero-note-ancestor');
      final c = _noteController(reference);
      double? ancestorWordSpacing;
      late StateSetter rebuildScreen;
      await pumpLocalized(
        tester,
        StatefulBuilder(
          builder: (context, setState) {
            rebuildScreen = setState;
            return Scaffold(
              body: DefaultTextStyle(
                style: DefaultTextStyle.of(context).style
                    .copyWith(wordSpacing: ancestorWordSpacing),
                child: RecordingDetailScreen(
                  reference: reference,
                  embedded: true,
                ),
              ),
            );
          },
        ),
        locale: AppLocale.en,
        size: const Size(720, 560),
        theme: AppTheme.light,
        controller: c,
      );
      final titleFinder = _noteTitleFinder();
      final hintFinder = _noteHintFinder();
      expect(titleFinder, findsOneWidget);
      expect(hintFinder, findsOneWidget);
      expect(_noteSlot(tester, titleFinder), const Size(150, 78));
      expect(tester.widget<Text>(hintFinder).maxLines, 4);
      expect(_paintedNoteStyle(tester, hintFinder).wordSpacing, isNull);
      final measured = debugReadOnlyNotePlanCalls;
      expect(measured, greaterThan(0));

      // 祖先 DefaultTextStyle 的字间距换成 6（AppType.meta 留空的字段），
      // 槽位没有变：重新测量一次，说明完整落在槽位内。
      rebuildScreen(() => ancestorWordSpacing = 6);
      await tester.pump();
      expect(_paintedNoteStyle(tester, hintFinder).wordSpacing, 6.0);
      expect(_noteSlot(tester, titleFinder), const Size(150, 78));
      expect(debugReadOnlyNotePlanCalls - measured, 1);
      final hint = tester.renderObject<RenderParagraph>(hintFinder);
      expect(hint.didExceedMaxLines, isFalse);
      _expectNoteInsideSlot(
        tester,
        titleFinder,
        hintFinder,
        'ancestor text style',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'live hero read-only fitted note keeps its whole title when letter '
    'spacing is widened',
    (tester) async {
      const reference = RecordingReference(sessionId: 'hero-note-fitted-title');
      final c = _noteController(reference);
      await pumpLocalized(
        tester,
        Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).applyTextStyleOverrides(
              lineHeightScaleFactorOverride: null,
              letterSpacingOverride: 2.5,
              wordSpacingOverride: null,
              paragraphSpacingOverride: null,
            ),
            child: Scaffold(
              body: RecordingDetailScreen(reference: reference, embedded: true),
            ),
          ),
        ),
        locale: AppLocale.en,
        size: const Size(390, 844),
        scale: 3.0,
        theme: AppTheme.light,
        controller: c,
      );
      final titleFinder = _noteTitleFinder();
      final hintFinder = _noteHintFinder();
      expect(titleFinder, findsOneWidget);
      expect(hintFinder, findsOneWidget);
      // 3.0×：槽位放不下整句，说明整体适配。
      final fittedFinder = find.descendant(
        of: find.byKey(_liveHeroKey),
        matching: find.byKey(_noteFittedKey),
      );
      expect(fittedFinder, findsOneWidget);
      // 系统字距确实到达了说明的两个段落：绘制出来的标题与说明都带 2.5 pt 字距。
      expect(_paintedNoteStyle(tester, titleFinder).letterSpacing, 2.5);
      expect(_paintedNoteStyle(tester, hintFinder).letterSpacing, 2.5);
      // 系统字距把标题撑宽：适配块按绘制出来的标题宽度加宽，标题保持完整，
      // 不被省略号截断。
      final title = tester.renderObject<RenderParagraph>(titleFinder);
      expect(title.didExceedMaxLines, isFalse);
      final hint = tester.renderObject<RenderParagraph>(hintFinder);
      expect(hint.didExceedMaxLines, isFalse);
      _expectNoteInsideSlot(tester, titleFinder, hintFinder, 'fitted title');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'live hero read-only note does not lay its paragraphs out again when the plan is reused',
    (tester) async {
      const reference = RecordingReference(sessionId: 'hero-note-scaler');
      final c = _noteController(reference);
      final counting = _CountingTextScaler(TextScaler.linear(1.0));
      var scaler = counting;
      late StateSetter rebuildScreen;
      await pumpLocalized(
        tester,
        StatefulBuilder(
          builder: (context, setState) {
            rebuildScreen = setState;
            return MediaQuery(
              data: MediaQuery.of(context).copyWith(textScaler: scaler),
              child: Scaffold(
                body: RecordingDetailScreen(
                  reference: reference,
                  embedded: true,
                ),
              ),
            );
          },
        ),
        locale: AppLocale.en,
        size: const Size(720, 560),
        theme: AppTheme.light,
        controller: c,
      );
      expect(_noteHintFinder(), findsOneWidget);
      // 首帧的段落布局确实通过这个缩放器量字号，计数器不为零。
      expect(counting.callsFor(12), greaterThan(0));
      final measured = debugReadOnlyNotePlanCalls;
      final noteCalls = counting.callsFor(12);
      final probeCalls = counting.callsFor(13);

      // 同一说明的重建（状态刷新与界面重建）：计划本身走缓存，两个段落
      // 拿到等值的缩放器，不重新布局，12 pt 的布局计数不动。
      c.notifyListeners();
      rebuildScreen(() {});
      await tester.pump();
      expect(counting.callsFor(13), greaterThan(probeCalls));
      expect(debugReadOnlyNotePlanCalls, measured);
      expect(counting.callsFor(12), noteCalls);

      // 真正改变文字缩放时两个段落重新布局，计数器随之上升。
      final zoomed = _CountingTextScaler(TextScaler.linear(1.3));
      rebuildScreen(() => scaler = zoomed);
      await tester.pump();
      expect(debugReadOnlyNotePlanCalls - measured, 1);
      expect(zoomed.callsFor(12), greaterThan(0));
      expect(zoomed.callsFor(13), greaterThan(0));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'live hero read-only note re-measures once for a width-only and a scale-only change',
    (tester) async {
      const reference = RecordingReference(sessionId: 'hero-note-single-input');
      final c = _noteController(reference);
      var scale = 2.0;
      late StateSetter rebuildScreen;
      await pumpLocalized(
        tester,
        StatefulBuilder(
          builder: (context, setState) {
            rebuildScreen = setState;
            return MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(scale)),
              child: Scaffold(
                body: RecordingDetailScreen(
                  reference: reference,
                  embedded: true,
                ),
              ),
            );
          },
        ),
        locale: AppLocale.zh,
        size: const Size(720, 560),
        theme: AppTheme.light,
        controller: c,
      );
      final titleFinder = _noteTitleFinder();
      final hintFinder = _noteHintFinder();
      expect(titleFinder, findsOneWidget);
      expect(hintFinder, findsOneWidget);
      // 720x560 @2.0x：槽位 218x48。
      expect(_noteSlot(tester, titleFinder), const Size(218, 48));
      final wide = debugReadOnlyNotePlanCalls;
      expect(wide, greaterThan(0));

      // 只改视图宽度：槽位从 218x48 变为 196x48，重新测量一次。
      tester.view.physicalSize = const Size(480, 700);
      await tester.pump();
      expect(_noteSlot(tester, titleFinder), const Size(196, 48));
      final narrow = debugReadOnlyNotePlanCalls;
      expect(narrow - wide, 1);
      c.notifyListeners();
      rebuildScreen(() {});
      await tester.pump();
      expect(debugReadOnlyNotePlanCalls, narrow);

      // 只改文字缩放（2.0x -> 2.02x）：槽位仍是 196x48，重新测量一次。
      rebuildScreen(() => scale = 2.02);
      await tester.pump();
      expect(_noteSlot(tester, titleFinder), const Size(196, 48));
      final rescaled = debugReadOnlyNotePlanCalls;
      expect(rescaled - narrow, 1);
      final hint = tester.renderObject<RenderParagraph>(hintFinder);
      expect(hint.didExceedMaxLines, isFalse);
      _expectNoteInsideSlot(tester, titleFinder, hintFinder, 'single input');
      c.notifyListeners();
      rebuildScreen(() {});
      await tester.pump();
      expect(debugReadOnlyNotePlanCalls, rescaled);
      expect(tester.takeException(), isNull);
    },
  );

  test('the controller fake has no controllable take while idle', () {
    final c = _AuthorityController();
    addTearDown(c.dispose);
    expect(c.recording, isFalse);
    expect(c.recordingPaused, isFalse);
    expect(c.canControlActiveTake, isFalse);
    expect(c.activeTakeReadOnly, isFalse);
  });

  testWidgets(
    'live hero shows the elapsed timer instead of the note for a read-only take',
    (tester) async {
      const reference = RecordingReference(sessionId: 'hero-readonly-elapsed');
      final c = _AuthorityController()
        ..connected = true
        ..recording = true
        ..controllable = false
        ..deviceTake = true
        ..elapsedValue = const Duration(seconds: 1);
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        title: '设备按键录音',
        text: '实时文字',
        live: true,
        audioLocked: true,
      );
      addTearDown(c.dispose);
      expect(c.activeTakeReadOnly, isTrue);
      await pumpHero(tester, c, reference, locale: AppLocale.zh);
      final timerFinder = find.byKey(_timerKey);
      expect(timerFinder, findsOneWidget);
      expect(tester.widget<Text>(timerFinder).data, '00:00:01');
      expect(find.byKey(_noteTitleKey), findsNothing);
      expect(find.byKey(_noteHintKey), findsNothing);
      expect(find.byKey(_noteFittedKey), findsNothing);
      final pauseFinder = find.byKey(_pauseKey);
      final stopFinder = find.byKey(_stopKey);
      expect(_onPressed(tester, pauseFinder), isNull);
      expect(_onPressed(tester, stopFinder), isNull);
      expect(
        tester.widget<IconButton>(pauseFinder).tooltip,
        _zhDeviceTakeReadOnly,
      );
      expect(_tooltipMessage(tester, stopFinder), _zhDeviceTakeReadOnly);
      expect(find.byTooltip(_zhDeviceTakeReadOnly), findsNWidgets(2));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'live hero read-only note uses the unconfirmed title without proven control',
    (tester) async {
      const reference = RecordingReference(sessionId: 'hero-unproven-take');
      final c = _AuthorityController()
        ..connected = true
        ..recording = true
        ..controllable = false;
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        title: '待确认录音',
        text: '实时文字',
        live: true,
        audioLocked: true,
      );
      addTearDown(c.dispose);
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.activeTakeReadOnly, isTrue);
      final l = lookupAppLocalizations(const Locale('zh'));
      expect(l.menuStateTakeUnknown, _zhTakeUnknownTitle);
      expect(l.takeUnconfirmedReadOnly, _zhTakeUnconfirmedReadOnly);
      await pumpHero(tester, c, reference, locale: AppLocale.zh);
      final hero = find.byKey(_liveHeroKey);
      expect(hero, findsOneWidget);
      final titleFinder = find.descendant(
        of: hero,
        matching: find.byKey(_noteTitleKey),
      );
      final hintFinder = find.descendant(
        of: hero,
        matching: find.byKey(_noteHintKey),
      );
      expect(titleFinder, findsOneWidget);
      expect(hintFinder, findsOneWidget);
      final title = tester.widget<Text>(titleFinder);
      expect(title.data, _zhTakeUnknownTitle);
      expect(title.maxLines, 1);
      expect(title.overflow, TextOverflow.ellipsis);
      expect(tester.widget<Text>(hintFinder).data, _zhDeviceTakeHint);
      expect(find.byKey(_noteFittedKey), findsNothing);
      final pauseFinder = find.byKey(_pauseKey);
      final stopFinder = find.byKey(_stopKey);
      expect(_onPressed(tester, pauseFinder), isNull);
      expect(_onPressed(tester, stopFinder), isNull);
      expect(
        tester.widget<IconButton>(pauseFinder).tooltip,
        _zhTakeUnconfirmedReadOnly,
      );
      expect(_tooltipMessage(tester, stopFinder), _zhTakeUnconfirmedReadOnly);
      expect(find.byTooltip(_zhTakeUnconfirmedReadOnly), findsNWidgets(2));
      expect(find.byTooltip(_zhDeviceTakeReadOnly), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    },
  );

  // ── 窄幅详情底部控件 ─────────────────────────────────────────────

  testWidgets(
    'narrow live controls disable pause and stop and show the read-only reason for a device take',
    (tester) async {
      const reference = RecordingReference(sessionId: 'narrow-live-device');
      final c = _AuthorityController()
        ..connected = true
        ..recording = true
        ..controllable = false
        ..deviceTake = true;
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        title: '设备按键录音',
        text: '实时文字',
        live: true,
        audioLocked: true,
      );
      addTearDown(c.dispose);
      expect(c.isDeviceButtonTake, isTrue);
      expect(c.activeTakeReadOnly, isTrue);
      final l = lookupAppLocalizations(const Locale('zh'));
      expect(l.deviceTakeReadOnly, _zhDeviceTakeReadOnly);
      await pumpNarrowDetail(tester, c, reference);
      final reasonFinder = find.byKey(_reasonKey);
      expect(reasonFinder, findsOneWidget);
      expect(tester.widget<Text>(reasonFinder).data, _zhDeviceTakeReadOnly);
      expect(find.text(_zhDeviceTakeReadOnly), findsOneWidget);
      final pauseFinder = find.byKey(_pauseKey);
      final stopFinder = find.byKey(_stopKey);
      expect(pauseFinder, findsOneWidget);
      expect(stopFinder, findsOneWidget);
      expect(_onPressed(tester, pauseFinder), isNull);
      expect(_onPressed(tester, stopFinder), isNull);
      expect(_tooltipMessage(tester, pauseFinder), _zhDeviceTakeReadOnly);
      expect(_tooltipMessage(tester, stopFinder), _zhDeviceTakeReadOnly);
      expect(find.byTooltip(_zhDeviceTakeReadOnly), findsNWidgets(2));
      expect(find.byTooltip(l.detailPause), findsNothing);
      expect(find.byTooltip(l.menuStopRecording), findsNothing);
      expect(find.byKey(_liveHeroKey), findsNothing);
      expect(find.byKey(_noteTitleKey), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'narrow live controls keep a paused device take read-only and explain why',
    (tester) async {
      const reference = RecordingReference(sessionId: 'narrow-paused-device');
      final c = _AuthorityController()
        ..connected = true
        ..pausedTake = true
        ..controllable = false
        ..deviceTake = true;
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        title: '暂停的设备按键录音',
        text: '已经写下的内容',
        paused: true,
        audioLocked: true,
      );
      addTearDown(c.dispose);
      expect(c.isDeviceButtonTake, isTrue);
      expect(c.activeTakeReadOnly, isTrue);
      final l = lookupAppLocalizations(const Locale('zh'));
      await pumpNarrowDetail(tester, c, reference);
      final reasonFinder = find.byKey(_reasonKey);
      expect(reasonFinder, findsOneWidget);
      expect(tester.widget<Text>(reasonFinder).data, _zhDeviceTakeReadOnly);
      expect(find.text(_zhDeviceTakeReadOnly), findsOneWidget);
      final resumeFinder = find.byKey(_resumeKey);
      final stopFinder = find.byKey(_stopKey);
      expect(find.byKey(_pauseKey), findsNothing);
      expect(resumeFinder, findsOneWidget);
      expect(stopFinder, findsOneWidget);
      expect(_onPressed(tester, resumeFinder), isNull);
      expect(_onPressed(tester, stopFinder), isNull);
      expect(_tooltipMessage(tester, resumeFinder), _zhDeviceTakeReadOnly);
      expect(_tooltipMessage(tester, stopFinder), _zhDeviceTakeReadOnly);
      expect(find.byTooltip(_zhDeviceTakeReadOnly), findsNWidgets(2));
      expect(find.byTooltip(l.menuStopRecording), findsNothing);
      expect(find.byKey(_liveHeroKey), findsNothing);
      expect(find.byKey(_noteTitleKey), findsNothing);
      expect(find.byKey(_noteHintKey), findsNothing);
      expect(find.byKey(_noteFittedKey), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'narrow live controls use the unconfirmed reason for a paused take that is not a device take',
    (tester) async {
      const reference = RecordingReference(sessionId: 'narrow-paused-unproven');
      final c = _AuthorityController()
        ..connected = true
        ..pausedTake = true
        ..controllable = false;
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        title: '暂停的待确认录音',
        text: '已经写下的内容',
        paused: true,
        audioLocked: true,
      );
      addTearDown(c.dispose);
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.activeTakeReadOnly, isTrue);
      await pumpNarrowDetail(tester, c, reference);
      final reasonFinder = find.byKey(_reasonKey);
      expect(reasonFinder, findsOneWidget);
      expect(
        tester.widget<Text>(reasonFinder).data,
        _zhTakeUnconfirmedReadOnly,
      );
      expect(find.text(_zhTakeUnconfirmedReadOnly), findsOneWidget);
      final resumeFinder = find.byKey(_resumeKey);
      final stopFinder = find.byKey(_stopKey);
      expect(resumeFinder, findsOneWidget);
      expect(stopFinder, findsOneWidget);
      expect(_onPressed(tester, resumeFinder), isNull);
      expect(_onPressed(tester, stopFinder), isNull);
      expect(_tooltipMessage(tester, resumeFinder), _zhTakeUnconfirmedReadOnly);
      expect(_tooltipMessage(tester, stopFinder), _zhTakeUnconfirmedReadOnly);
      expect(find.byTooltip(_zhTakeUnconfirmedReadOnly), findsNWidgets(2));
      expect(find.byTooltip(_zhDeviceTakeReadOnly), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'narrow live controls keep connect available for an offline paused device take',
    (tester) async {
      const reference = RecordingReference(sessionId: 'narrow-offline-paused');
      final c = _AuthorityController()
        ..connected = false
        ..pausedTake = true
        ..controllable = false
        ..deviceTake = true;
      c.views[reference.key] = const RecordingViewData(
        reference: reference,
        title: '离线暂停的设备按键录音',
        text: '文字稿仍在',
        paused: true,
        audioLocked: true,
      );
      addTearDown(c.dispose);
      expect(c.activeTakeReadOnly, isTrue);
      await pumpNarrowDetail(tester, c, reference);
      final connectFinder = find.byKey(_connectKey);
      expect(connectFinder, findsOneWidget);
      expect(_onPressed(tester, connectFinder), isNotNull);
      expect(find.byKey(_resumeKey), findsNothing);
      expect(find.byKey(_stopKey), findsNothing);
      expect(find.byKey(_pauseKey), findsNothing);
      final reasonFinder = find.byKey(_reasonKey);
      expect(reasonFinder, findsOneWidget);
      expect(tester.widget<Text>(reasonFinder).data, _zhDeviceTakeReadOnly);
      expect(find.byTooltip(_zhDeviceTakeReadOnly), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  // ── 外壳活动录音条 ───────────────────────────────────────────────

  testWidgets(
    'active recording bar disables pause and stop and explains a live device take',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final c = _AuthorityController()
        ..connected = true
        ..controllable = false
        ..deviceTake = true
        ..showTake(live: true);
      addTearDown(c.dispose);
      expect(c.isDeviceButtonTake, isTrue);
      expect(c.activeTakeReadOnly, isTrue);
      await pumpShell(tester, c);
      expect(find.byKey(_barKey), findsOneWidget);
      final pauseFinder = find.byKey(_barPauseKey);
      final stopFinder = find.byKey(_barStopKey);
      expect(pauseFinder, findsOneWidget);
      expect(stopFinder, findsOneWidget);
      expect(_onPressed(tester, pauseFinder), isNull);
      expect(_onPressed(tester, stopFinder), isNull);
      expect(
        tester.widget<IconButton>(pauseFinder).tooltip,
        _zhDeviceTakeReadOnly,
      );
      expect(
        tester.widget<IconButton>(stopFinder).tooltip,
        _zhDeviceTakeReadOnly,
      );
      expect(find.byTooltip(_zhDeviceTakeReadOnly), findsNWidgets(2));
      expect(find.byTooltip(l.menuPauseRecording), findsNothing);
      expect(find.byTooltip(l.menuStopRecording), findsNothing);
      expect(find.byKey(_barResumeKey), findsNothing);
      expect(find.byKey(_barReasonKey), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'active recording bar disables resume and stop and wraps resume in the reason tooltip for a paused device take',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final c = _AuthorityController()
        ..connected = true
        ..controllable = false
        ..deviceTake = true
        ..showTake(paused: true);
      addTearDown(c.dispose);
      expect(c.isDeviceButtonTake, isTrue);
      expect(c.activeTakeReadOnly, isTrue);
      await pumpShell(tester, c);
      final resumeFinder = find.byKey(_barResumeKey);
      final stopFinder = find.byKey(_barStopKey);
      expect(find.byKey(_barPauseKey), findsNothing);
      expect(resumeFinder, findsOneWidget);
      expect(stopFinder, findsOneWidget);
      expect(_onPressed(tester, resumeFinder), isNull);
      expect(_onPressed(tester, stopFinder), isNull);
      expect(_tooltipMessage(tester, resumeFinder), _zhDeviceTakeReadOnly);
      expect(
        tester.widget<IconButton>(stopFinder).tooltip,
        _zhDeviceTakeReadOnly,
      );
      expect(find.byTooltip(_zhDeviceTakeReadOnly), findsNWidgets(2));
      expect(find.byTooltip(l.menuStopRecording), findsNothing);
      expect(find.byKey(_barReasonKey), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'active recording bar keeps the default tooltips and enabled controls for a controllable take',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final c = _AuthorityController()
        ..connected = true
        ..showTake(live: true);
      addTearDown(c.dispose);
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.activeTakeReadOnly, isFalse);
      await pumpShell(tester, c);
      final pauseFinder = find.byKey(_barPauseKey);
      final stopFinder = find.byKey(_barStopKey);
      expect(pauseFinder, findsOneWidget);
      expect(stopFinder, findsOneWidget);
      expect(_onPressed(tester, pauseFinder), isNotNull);
      expect(_onPressed(tester, stopFinder), isNotNull);
      expect(
        tester.widget<IconButton>(pauseFinder).tooltip,
        l.menuPauseRecording,
      );
      expect(
        tester.widget<IconButton>(stopFinder).tooltip,
        l.menuStopRecording,
      );
      expect(find.byTooltip(l.menuPauseRecording), findsOneWidget);
      expect(find.byTooltip(l.menuStopRecording), findsOneWidget);
      expect(find.byTooltip(_zhDeviceTakeReadOnly), findsNothing);
      expect(find.byTooltip(_zhTakeUnconfirmedReadOnly), findsNothing);
      await tester.tap(pauseFinder);
      await tester.tap(stopFinder);
      expect(c.pauseCalls, 1);
      expect(c.stopCalls, 1);

      c.showTake(paused: true);
      await tester.pump();
      expect(c.activeTakeReadOnly, isFalse);
      final resumeFinder = find.byKey(_barResumeKey);
      final pausedStopFinder = find.byKey(_barStopKey);
      expect(find.byKey(_barPauseKey), findsNothing);
      expect(resumeFinder, findsOneWidget);
      expect(pausedStopFinder, findsOneWidget);
      expect(_onPressed(tester, resumeFinder), isNotNull);
      expect(_onPressed(tester, pausedStopFinder), isNotNull);
      expect(
        find.ancestor(of: resumeFinder, matching: find.byType(Tooltip)),
        findsNothing,
      );
      expect(
        tester.widget<IconButton>(pausedStopFinder).tooltip,
        l.menuStopRecording,
      );
      expect(find.byTooltip(_zhDeviceTakeReadOnly), findsNothing);
      expect(find.byTooltip(_zhTakeUnconfirmedReadOnly), findsNothing);
      await tester.tap(resumeFinder);
      await tester.tap(pausedStopFinder);
      expect(c.resumeCalls, 1);
      expect(c.stopCalls, 2);
      expect(tester.takeException(), isNull);
    },
  );

  // ── 设备页录音控件 ───────────────────────────────────────────────

  testWidgets(
    'device screen disables start, pause and stop and explains a live device take',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      expect(l.deviceRecordingActive, '录音中…');
      expect(l.detailPause, '暂停');
      expect(l.menuStopRecording, '结束录音');
      final c = online()
        ..recording = true
        ..controllable = false
        ..deviceTake = true;
      expect(c.isDeviceButtonTake, isTrue);
      expect(c.activeTakeReadOnly, isTrue);
      await pumpDeviceScreen(tester, c);
      final startButton = accent(tester, '录音中…');
      expect(startButton.label, l.deviceRecordingActive);
      expect(startButton.onPressed, isNull);
      expect(startButton.tooltip, isNull);
      final pauseButton = accent(tester, '暂停');
      expect(pauseButton.onPressed, isNull);
      expect(pauseButton.tooltip, _zhDeviceTakeReadOnly);
      final stopButton = tester.widget<AccentButton>(
        find.byKey(_deviceStopKey),
      );
      expect(stopButton.label, l.menuStopRecording);
      expect(stopButton.onPressed, isNull);
      expect(stopButton.tooltip, _zhDeviceTakeReadOnly);
      expect(find.byTooltip(_zhDeviceTakeReadOnly), findsNWidgets(2));
      expect(find.byTooltip(l.detailPause), findsNothing);
      expect(find.byTooltip(l.menuStopRecording), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'device screen disables resume and stop and explains a paused device take',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      expect(l.commonPaused, '已暂停');
      expect(l.commonResume, '继续');
      final c = online()
        ..pausedTake = true
        ..controllable = false
        ..deviceTake = true;
      expect(c.isDeviceButtonTake, isTrue);
      expect(c.activeTakeReadOnly, isTrue);
      await pumpDeviceScreen(tester, c);
      final startButton = accent(tester, '已暂停');
      expect(startButton.label, l.commonPaused);
      expect(startButton.onPressed, isNull);
      expect(startButton.tooltip, isNull);
      final resumeButton = accent(tester, '继续');
      expect(resumeButton.label, l.commonResume);
      expect(resumeButton.onPressed, isNull);
      expect(resumeButton.tooltip, _zhDeviceTakeReadOnly);
      final stopButton = tester.widget<AccentButton>(
        find.byKey(_deviceStopKey),
      );
      expect(stopButton.onPressed, isNull);
      expect(stopButton.tooltip, _zhDeviceTakeReadOnly);
      expect(find.byTooltip(_zhDeviceTakeReadOnly), findsNWidgets(2));
      expect(find.byTooltip(l.menuStopRecording), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'device screen explains an unproven read-only take with the unconfirmed reason',
    (tester) async {
      final c = online()
        ..recording = true
        ..controllable = false;
      expect(c.isDeviceButtonTake, isFalse);
      expect(c.activeTakeReadOnly, isTrue);
      await pumpDeviceScreen(tester, c);
      expect(accent(tester, '录音中…').onPressed, isNull);
      final pauseButton = accent(tester, '暂停');
      expect(pauseButton.onPressed, isNull);
      expect(pauseButton.tooltip, _zhTakeUnconfirmedReadOnly);
      final stopButton = tester.widget<AccentButton>(
        find.byKey(_deviceStopKey),
      );
      expect(stopButton.onPressed, isNull);
      expect(stopButton.tooltip, _zhTakeUnconfirmedReadOnly);
      expect(find.byTooltip(_zhTakeUnconfirmedReadOnly), findsNWidgets(2));
      expect(find.byTooltip(_zhDeviceTakeReadOnly), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'device screen keeps start, pause, resume and stop enabled for a controllable take',
    (tester) async {
      final l = lookupAppLocalizations(const Locale('zh'));
      final c = online();
      await pumpDeviceScreen(tester, c);
      expect(c.activeTakeReadOnly, isFalse);
      expect(accent(tester, l.menuStartRecording).onPressed, isNotNull);
      expect(accent(tester, l.detailPause).onPressed, isNull);
      expect(
        tester.widget<AccentButton>(find.byKey(_deviceStopKey)).onPressed,
        isNull,
      );

      c
        ..recording = true
        ..controllable = true
        ..deviceTake = false;
      c.notifyListeners();
      await tester.pump();
      expect(c.activeTakeReadOnly, isFalse);
      final pauseButton = accent(tester, l.detailPause);
      expect(pauseButton.onPressed, isNotNull);
      expect(pauseButton.tooltip, isNull);
      final stopButton = tester.widget<AccentButton>(
        find.byKey(_deviceStopKey),
      );
      expect(stopButton.onPressed, isNotNull);
      expect(stopButton.tooltip, isNull);
      expect(find.byTooltip(_zhDeviceTakeReadOnly), findsNothing);
      expect(find.byTooltip(_zhTakeUnconfirmedReadOnly), findsNothing);
      await tester.tap(find.text(l.detailPause));
      await tester.tap(find.byKey(_deviceStopKey));
      expect(c.pauseCalls, 1);
      expect(c.stopCalls, 1);

      c
        ..recording = false
        ..pausedTake = true;
      c.notifyListeners();
      await tester.pump();
      expect(c.recordingPaused, isTrue);
      expect(c.activeTakeReadOnly, isFalse);
      expect(accent(tester, l.commonPaused).onPressed, isNull);
      final resumeButton = accent(tester, l.commonResume);
      expect(resumeButton.onPressed, isNotNull);
      expect(resumeButton.tooltip, isNull);
      final pausedStop = tester.widget<AccentButton>(
        find.byKey(_deviceStopKey),
      );
      expect(pausedStop.onPressed, isNotNull);
      expect(pausedStop.tooltip, isNull);
      expect(find.byTooltip(_zhDeviceTakeReadOnly), findsNothing);
      expect(find.byTooltip(_zhTakeUnconfirmedReadOnly), findsNothing);
      await tester.tap(find.text(l.commonResume));
      await tester.tap(find.byKey(_deviceStopKey));
      expect(c.resumeCalls, 1);
      expect(c.stopCalls, 2);
      expect(tester.takeException(), isNull);
    },
  );
}

/// 只暴露状态与计数的控制器：真实权限 getter（canPause/Resume/StopRecording）
/// 在 DeviceTakeAuthority 混入之上生效，界面据此决定按钮是否可用。
class _AuthorityController extends RecorderController with DeviceTakeAuthority {
  _AuthorityController() : super(loadPersistedState: false) {
    connected = true;
    phase = AppPhase.ready;
  }

  final Map<String, RecordingViewData> views = <String, RecordingViewData>{};
  RecordingReference? current;
  Duration? elapsedValue;
  bool liveSession = false;

  int pauseCalls = 0;
  int resumeCalls = 0;
  int stopCalls = 0;

  @override
  RecordingReference? get currentRecordingReference => current;

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);

  @override
  bool get isLiveSession => liveSession;

  @override
  Duration? get activeTakeElapsed => elapsedValue;

  void showTake({bool live = false, bool paused = false}) {
    final reference = RecordingReference(sessionId: 'take-${views.length}');
    current = reference;
    liveSession = live;
    recording = live;
    pausedTake = paused;
    views[reference.key] = RecordingViewData(
      reference: reference,
      title: '当前录音',
      text: '实时文字',
      live: live,
      paused: paused,
      audioLocked: live || paused,
    );
    notifyListeners();
  }

  @override
  Future<void> refreshLocalStorageUsage() async {}

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {}

  @override
  Future<void> refreshInfo({bool silent = false}) async {}

  @override
  Future<void> startScan() async {}

  @override
  Future<void> syncTime({bool showFeedback = true}) async {}

  @override
  Future<bool> startRecord() async => true;

  @override
  Future<void> pauseRecord() async {
    pauseCalls++;
  }

  @override
  Future<void> resumeRecord() async {
    resumeCalls++;
  }

  @override
  Future<void> stopRecord() async {
    stopCalls++;
  }
}
