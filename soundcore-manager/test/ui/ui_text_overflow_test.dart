// 文本韧性：长中文、长文件名、长错误原因、按钮换行与大字号。
//
// 断言只落在呈现层：截断行数/省略号、详情入口、按钮排列与可读性。
// 所有状态通过控制器公开字段/测试子类注入，不碰 BLE、录音或存储策略。

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/device_screen.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/widgets/connect_onboarding.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final longLabel = List.filled(12, '超长的本地录音文件名').join();
  final longPath = '/tmp/1783917051_$longLabel.wav';
  final longTranscript = List.filled(40, '这是一段很长的中文转写文本。').join();
  final longError = List.filled(30, '连接失败：设备没有响应，请确认设备在附近并重试。').join();

  Future<void> pumpUi(
    WidgetTester tester,
    RecorderController controller,
    Widget home, {
    required Size size,
    double scale = 1,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
        child: MaterialApp(
          theme: AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: home,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  Widget filesInPane({double width = 320, double height = 800}) {
    return Scaffold(
      body: Center(
        child: SizedBox(
          width: width,
          height: height,
          child: const FilesBody(
            padding: EdgeInsets.fromLTRB(
              AppSpacing.lg,
              AppSpacing.sm,
              AppSpacing.lg,
              0,
            ),
          ),
        ),
      ),
    );
  }

  _TextController filesController() {
    final c = _TextController()
      ..exportedPaths = [longPath]
      ..transcriptsByPath[longPath] = longTranscript;
    addTearDown(c.dispose);
    return c;
  }

  Finder rowTitle() => find.text(longLabel);

  void expectClamped(
    WidgetTester tester,
    Finder finder, {
    required int? maxLines,
    required bool truncated,
  }) {
    final texts = tester.widgetList<Text>(finder).toList();
    expect(texts, isNotEmpty, reason: 'missing $finder');
    for (final text in texts) {
      expect(text.maxLines, maxLines, reason: 'maxLines for $finder');
      expect(text.overflow, TextOverflow.ellipsis, reason: 'overflow');
    }
    final paragraph = tester.renderObject<RenderParagraph>(finder.first);
    expect(
      paragraph.didExceedMaxLines,
      truncated,
      reason: '$finder truncation state',
    );
  }

  /// An unclamped banner must lay out more than the 3-line default.
  ///
  /// The device page passes `maxLines: null` so the whole reason stays
  /// readable. If this paragraph is only one line high, the shared
  /// [InlineBanner] is still applying `TextOverflow.ellipsis`, which collapses
  /// a null-maxLines paragraph to a single ellipsized line.
  void expectFullText(WidgetTester tester, Finder finder) {
    final texts = tester.widgetList<Text>(finder).toList();
    expect(texts, hasLength(1), reason: 'missing $finder');
    expect(texts.single.maxLines, isNull);
    final paragraph = tester.renderObject<RenderParagraph>(finder);
    expect(
      paragraph.size.height,
      greaterThan(3 * 12 * 1.4),
      reason: 'the reason is laid out beyond the 3-line clamp',
    );
  }

  testWidgets(
    'a long local file name keeps 1 title line at 1x and 2 at 2x in a 320 pane',
    (tester) async {
      final c = filesController();
      await pumpUi(tester, c, filesInPane(), size: const Size(640, 900));

      expect(tester.takeException(), isNull);
      expectClamped(tester, rowTitle(), maxLines: 1, truncated: true);
      // The status/duration keeps the flexible half and the date is now an
      // intrinsic-width trailing column: at 1x the full date fits, flush with
      // the row end (left of the 24 pt chevron slot). At 2x it shares the row
      // and truncates instead of pushing the row wider.
      final date = find.byKey(ValueKey('recording-date-$longPath'));
      expect(date, findsOneWidget);
      expectClamped(tester, date, maxLines: 1, truncated: false);
      final chevron = find.descendant(
        of: find.byKey(ValueKey('recording-row-$longPath')),
        matching: find.byIcon(Icons.chevron_right_rounded),
      );
      expect(
        tester.getTopRight(date).dx,
        closeTo(tester.getTopLeft(chevron).dx - AppSpacing.sm, 0.5),
      );
      expect(
        tester.getTopRight(find.textContaining('--:--').first).dx,
        lessThanOrEqualTo(tester.getTopLeft(date).dx),
      );
      expectClamped(
        tester,
        find.byKey(ValueKey('recording-preview-$longPath')),
        maxLines: 1,
        truncated: true,
      );
      expect(
        tester.getSize(find.byKey(ValueKey('recording-row-$longPath'))).width,
        lessThanOrEqualTo(320),
      );

      await pumpUi(
        tester,
        c,
        filesInPane(height: 900),
        size: const Size(640, 900),
        scale: 2,
      );
      expect(tester.takeException(), isNull);
      expectClamped(tester, rowTitle(), maxLines: 2, truncated: true);
      expectClamped(
        tester,
        find.byKey(ValueKey('recording-date-$longPath')),
        maxLines: 1,
        truncated: true,
      );
    },
  );

  testWidgets(
    'a long error clamps to 3 lines and 详情 shows the complete reason',
    (tester) async {
      final c = _TextController()..errorMessage = longError;
      addTearDown(c.dispose);
      await pumpUi(
        tester,
        c,
        Scaffold(
          body: FilesBody(padding: const EdgeInsets.fromLTRB(20, 8, 20, 0)),
        ),
        size: const Size(640, 800),
      );

      expect(tester.takeException(), isNull);
      final banner = find.byKey(const ValueKey('files-error-banner'));
      expect(banner, findsOneWidget);
      final message = find.descendant(
        of: banner,
        matching: find.text(longError),
      );
      expect(message, findsOneWidget);
      final text = tester.widget<Text>(message);
      expect(text.maxLines, 3);
      expect(text.overflow, TextOverflow.ellipsis);
      final paragraph = tester.renderObject<RenderParagraph>(message);
      expect(paragraph.didExceedMaxLines, isTrue);

      await tester.tap(find.text('详情'));
      await tester.pumpAndSettle();
      expect(find.text('错误详情'), findsOneWidget);
      final details = tester.widget<SelectableText>(
        find.byKey(const ValueKey('files-error-details')),
      );
      expect(details.data, longError);
      expect(
        find.byKey(const ValueKey('files-error-details-scroll')),
        findsOneWidget,
      );
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(find.text('错误详情'), findsNothing);
    },
  );

  // 设备页把 banner 设为 maxLines: null，想完整显示失败原因；共享
  // InlineBanner 在 maxLines 为 null 时不再使用 ellipsis，否则 Flutter 会把
  // 这样的段落折成一行（见 expectFullText）。
  testWidgets(
    'device error banners show a long Chinese reason in full (connected and offline)',
    (tester) async {
      final connected = _TextController()
        ..connected = true
        ..activeDevice = ScannedDevice(
          id: 'A',
          name: 'soundcore Work',
          rssi: -40,
          isD3200: true,
        )
        ..errorMessage = longError;
      addTearDown(connected.dispose);
      await pumpUi(
        tester,
        connected,
        const DeviceScreen(),
        size: const Size(640, 800),
      );

      expect(tester.takeException(), isNull);
      expectFullText(tester, find.text(longError));

      final offline = _TextController()
        ..connected = false
        ..lastKnownDevice = ScannedDevice(
          id: 'A',
          name: List.filled(10, '离线设备名称很长').join(),
          rssi: -70,
        )
        ..errorMessage = longError;
      addTearDown(offline.dispose);
      await pumpUi(
        tester,
        offline,
        const DeviceScreen(),
        size: const Size(640, 800),
      );
      expect(tester.takeException(), isNull);
      expectFullText(tester, find.text(longError));
      await tester.drag(find.byType(ListView), const Offset(0, -300));
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('device recording buttons pair at 1x and stack from 1.5x', (
    tester,
  ) async {
    final c = _TextController()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: 'soundcore Work',
        rssi: -40,
        isD3200: true,
      );
    addTearDown(c.dispose);

    Finder button(String label) => find.ancestor(
      of: find.text(label),
      matching: find.byType(AccentButton),
    );

    Future<void> pumpAt(double scale) => pumpUi(
      tester,
      c,
      const DeviceScreen(),
      size: const Size(640, 900),
      scale: scale,
    );

    await pumpAt(1);
    expect(tester.takeException(), isNull);
    for (final label in const ['开始录音', '暂停', '结束录音', '同步设备时钟']) {
      expect(button(label), findsOneWidget, reason: label);
    }
    final start = tester.getTopLeft(button('开始录音'));
    final pause = tester.getTopLeft(button('暂停'));
    final stop = tester.getTopLeft(button('结束录音'));
    final sync = tester.getTopLeft(button('同步设备时钟'));
    expect(start.dy, pause.dy, reason: 'start/pause share the first row');
    expect(stop.dy, sync.dy, reason: 'stop/sync share the second row');
    expect(stop.dy, greaterThan(start.dy));
    expect(
      tester.getSize(button('开始录音')).width,
      tester.getSize(button('暂停')).width,
    );
    expect(
      tester.getSize(button('结束录音')).width,
      tester.getSize(button('同步设备时钟')).width,
    );
    // At half width the six-character sync label still fits on one line.
    expectClamped(
      tester,
      find.descendant(of: button('同步设备时钟'), matching: find.text('同步设备时钟')),
      maxLines: null,
      truncated: false,
    );

    for (final scale in const <double>[1.5, 2]) {
      await pumpAt(scale);
      expect(tester.takeException(), isNull, reason: 'scale $scale');
      final tops = <double>[
        for (final label in const ['开始录音', '暂停', '结束录音', '同步设备时钟'])
          tester.getTopLeft(button(label)).dy,
      ];
      expect(
        tops.toSet().length,
        4,
        reason: 'scale $scale stacks all four buttons',
      );
      expect(
        tops,
        orderedEquals([...tops]..sort()),
        reason: 'scale $scale keeps source order',
      );
      final widths = <double>[
        for (final label in const ['开始录音', '暂停', '结束录音', '同步设备时钟'])
          tester.getSize(button(label)).width,
      ];
      expect(widths.toSet().length, 1, reason: 'scale $scale full-width cells');
      expect(
        tester
            .renderObject<RenderParagraph>(
              find.descendant(
                of: button('同步设备时钟'),
                matching: find.text('同步设备时钟'),
              ),
            )
            .didExceedMaxLines,
        isFalse,
        reason: 'scale $scale keeps the sync label readable',
      );
    }
  });

  // _TipStep 在矮窗口（720x560 的 82% sheet）+ 2x 下内容可滚动，
  // 不再用固定 200 pt 插画把底部顶出。
  testWidgets(
    'connect onboarding keeps long Chinese copy reachable at the 720x560 minimum window with 2x',
    (tester) async {
      final c = _TextController()
        ..connected = true
        ..activeDevice = ScannedDevice(
          id: 'A',
          name: 'soundcore Work',
          rssi: -40,
          isD3200: true,
        )
        ..info = DeviceInfoModel(
          battery: 80,
          charging: true,
          boxBattery: 64,
          boxCharging: false,
        );
      addTearDown(c.dispose);

      // 82 % of the 560 pt minimum window (scan_sheet.dart height rule).
      await pumpUi(
        tester,
        c,
        Scaffold(
          body: Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              width: 720,
              height: 560 * 0.82,
              child: ConnectOnboarding(onDone: () {}, onClose: () {}),
            ),
          ),
        ),
        size: const Size(720, 560),
        scale: 2,
      );
      expect(tester.takeException(), isNull, reason: 'success step');
      expect(find.text('连接成功'), findsOneWidget);
      expect(find.textContaining('🎉'), findsNothing);
      expect(find.byTooltip('关闭引导'), findsOneWidget);

      await tester.tap(find.text('继续'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(tester.takeException(), isNull, reason: 'first tip');
      expect(find.text('开始录音'), findsOneWidget);
      expect(find.text('下一步'), findsOneWidget);
      expect(find.byTooltip('关闭引导'), findsOneWidget);

      // 「标记重点」 no longer exists as a carousel step; 开始录音 is followed
      // directly by 佩戴麦克风.
      for (final title in const ['佩戴麦克风', '下载录音']) {
        await tester.tap(find.text('下一步'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump();
        expect(tester.takeException(), isNull, reason: title);
        expect(find.text(title), findsOneWidget);
      }
      expect(find.text('我知道了'), findsOneWidget);
      expect(find.byTooltip('关闭引导'), findsOneWidget);
    },
  );
}

/// Inert controller: no scan, BLE or file-system refresh is triggered by the
/// pages under test.
class _TextController extends RecorderController {
  _TextController() : super(loadPersistedState: false);

  String? infoOwner;

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {}

  @override
  bool get deviceTakeMayBeOpen => false;

  @override
  DeviceInfoModel? infoForDevice(String? deviceId) {
    final model = info;
    if (model == null) return null;
    final owner = infoOwner;
    return owner == null || owner == deviceId ? model : null;
  }

  @override
  bool get canResetDevice => connected;

  @override
  Future<void> refreshInfo({bool silent = false}) async {}

  @override
  Future<void> disconnectDevice() async {}

  @override
  Future<void> resetDevice() async {}

  @override
  Future<void> syncTime({bool showFeedback = true}) async {}

  @override
  Future<bool> startRecord() async => true;

  @override
  Future<void> pauseRecord() async {}

  @override
  Future<void> resumeRecord() async {}

  @override
  Future<void> stopRecord() async {}
}
