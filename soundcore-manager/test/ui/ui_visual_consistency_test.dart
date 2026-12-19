// 全局断点与视觉一致性：640 / 800 / 900 / 1120。
//
// 只断言呈现层契约：导航形态、三栏/单栏结构、长文本截断、仅图标控件的
// tooltip 与语义。控制器状态通过测试子类与公开字段注入，不触碰 BLE、
// 录音状态机或存储策略。

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/device_screen.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import '../support/settings_surface_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  final longDeviceName = List.filled(14, '很长的设备名称').join();
  final longStatus = List.filled(12, '设备连接状态说明很长').join();
  final longLabel = List.filled(10, '超长的本地录音文件名').join();
  final longPath = '/tmp/1783917051_$longLabel.wav';
  final longTranscript = List.filled(40, '这是一段很长的中文转写文本。').join();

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

  _UiController seeded() {
    final c = _UiController()
      ..connected = true
      ..activeDevice = ScannedDevice(
        id: 'A',
        name: longDeviceName,
        rssi: -42,
        isD3200: true,
      )
      ..infoOwner = 'A'
      ..info = DeviceInfoModel(battery: 82)
      ..statusMessage = longStatus
      ..exportedPaths = [longPath]
      ..transcriptsByPath[longPath] = longTranscript;
    addTearDown(c.dispose);
    return c;
  }

  /// All matching [Text]s must clamp to [maxLines] with an ellipsis, and the
  /// first one must actually have been truncated (not silently clipped).
  void expectTruncated(WidgetTester tester, Finder finder, {int maxLines = 1}) {
    final texts = tester.widgetList<Text>(finder).toList();
    expect(texts, isNotEmpty, reason: 'missing text $finder');
    for (final text in texts) {
      expect(text.maxLines, maxLines, reason: 'maxLines for $finder');
      expect(text.overflow, TextOverflow.ellipsis, reason: 'overflow');
    }
    final paragraph = tester.renderObject<RenderParagraph>(finder.first);
    expect(paragraph.didExceedMaxLines, isTrue, reason: '$finder is clipped');
  }

  const sidebarKey = ValueKey('app-sidebar');
  const railKey = ValueKey('app-navigation-rail');
  const bottomKey = ValueKey('bottom-navigation-bar');
  const headerKey = ValueKey('workbench-header');
  const listPaneKey = ValueKey('workbench-list-pane');
  const detailPaneKey = ValueKey('workbench-detail-pane');

  for (final width in <double>[640, 800]) {
    testWidgets(
      '${width.toInt()} wide: bottom nav, long device text stays inside the page',
      (tester) async {
        final c = seeded();
        await pumpUi(tester, c, const AppShell(), size: Size(width, 720));

        expect(tester.takeException(), isNull);
        expect(find.byKey(bottomKey), findsOneWidget);
        expect(find.byKey(sidebarKey), findsNothing);
        expect(find.byKey(railKey), findsNothing);
        expect(
          tester.getSize(find.byKey(bottomKey)).height,
          greaterThanOrEqualTo(AppLayout.bottomNavHeight),
        );
        for (final key in const ['nav-home', 'nav-device', 'nav-settings']) {
          expect(find.byKey(ValueKey(key)), findsOneWidget);
        }

        // Long link identity and status are clamped to one line each; they
        // must not widen the header or push the primary action away.
        expectTruncated(tester, find.text(longDeviceName));
        expectTruncated(tester, find.text(longStatus));
        expectTruncated(tester, find.text(longLabel));
        expect(
          tester.getTopRight(find.text(longDeviceName)).dx,
          lessThanOrEqualTo(width),
        );

        // Narrow widths keep the labelled primary action.
        expect(
          find.byKey(const ValueKey('workbench-record-control')),
          findsOneWidget,
        );
        expect(
          tester.widget(find.byKey(const ValueKey('workbench-record-control'))),
          isA<FilledButton>(),
        );
        expect(
          find.descendant(
            of: find.byKey(headerKey),
            matching: find.byTooltip('开始录音'),
          ),
          findsOneWidget,
        );
      },
    );
  }

  for (final width in <double>[900, 1120]) {
    testWidgets(
      '${width.toInt()} wide: ${width == 1120 ? 'sidebar' : 'rail'} and three panes keep long text clamped',
      (tester) async {
        final c = seeded();
        await pumpUi(tester, c, const AppShell(), size: Size(width, 760));

        expect(tester.takeException(), isNull);
        if (width == 1120) {
          expect(find.byKey(sidebarKey), findsOneWidget);
          expect(
            tester.getSize(find.byKey(sidebarKey)).width,
            AppLayout.sidebarWidth,
          );
          expect(find.byKey(railKey), findsNothing);
        } else {
          expect(find.byKey(railKey), findsOneWidget);
          expect(
            tester.getSize(find.byKey(railKey)).width,
            AppLayout.railWidth,
          );
          expect(find.byKey(sidebarKey), findsNothing);
        }
        expect(find.byKey(bottomKey), findsNothing);

        // 320 list pane + 1 divider + >=480 detail pane (visual spec §4.4).
        expect(
          tester.getSize(find.byKey(listPaneKey)).width,
          AppLayout.listWidth,
        );
        expect(
          tester.getSize(find.byKey(detailPaneKey)).width,
          greaterThanOrEqualTo(AppLayout.detailMinWidth),
        );
        expect(
          find.byKey(const ValueKey('workbench-pane-divider')),
          findsOneWidget,
        );

        // The 320 pane collapses the record action to an icon-only button
        // that still carries its tooltip.
        final record = find.byKey(const ValueKey('workbench-record-control'));
        expect(tester.widget(record), isA<IconButton>());
        expect(tester.getSize(record).height, 32);
        expect(
          find.descendant(of: find.byKey(headerKey), matching: record),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(headerKey),
            matching: find.byTooltip('开始录音'),
          ),
          findsOneWidget,
        );

        // Sidebar device card and header both clamp the long name.
        expectTruncated(tester, find.text(longDeviceName));
        expectTruncated(tester, find.text(longStatus));
        // The long file name is clamped in both the list row and the pane
        // header (1 line at 1.0x).
        expectTruncated(tester, find.text(longLabel));

        // The pane previews the newest recording and the list marks it as the
        // current detail row without entering multi-select.
        expect(
          find.byKey(const ValueKey('workbench-detail-file:1783917051')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('recording-detail-pane-header')),
          findsOneWidget,
        );
        final marker = tester.widget<Container>(
          find.byKey(ValueKey('recording-row-selection-bar-$longPath')),
        );
        final decoration = marker.foregroundDecoration! as BoxDecoration;
        final border = decoration.border! as Border;
        expect(border.left.color, AppColors.accent);

        // Compact detail actions remain labelled for pointer and screen
        // readers.
        expect(find.byTooltip('分享录音'), findsOneWidget);
        expect(find.byTooltip('更多操作'), findsOneWidget);
      },
    );
  }

  testWidgets('icon-only record entries keep their labels in every mode', (
    tester,
  ) async {
    final c = seeded();
    await pumpUi(tester, c, const AppShell(), size: const Size(640, 720));
    expect(
      tester.widget(find.byKey(const ValueKey('workbench-record-control'))),
      isA<FilledButton>(),
    );
    expect(
      find.descendant(
        of: find.byKey(headerKey),
        matching: find.byTooltip('开始录音'),
      ),
      findsOneWidget,
    );

    await pumpUi(tester, c, const AppShell(), size: const Size(900, 760));
    final railRecord = find.byKey(const ValueKey('rail-record-control'));
    expect(tester.widget(railRecord), isA<IconButton>());
    expect(tester.widget<IconButton>(railRecord).tooltip, '开始录音');
    expect(tester.getSize(railRecord), const Size.square(36));

    await pumpUi(tester, c, const AppShell(), size: const Size(1120, 760));
    expect(
      tester.widget(find.byKey(const ValueKey('workbench-record-control'))),
      isA<IconButton>(),
    );
    expect(
      tester
          .widget<IconButton>(
            find.byKey(const ValueKey('workbench-record-control')),
          )
          .tooltip,
      '开始录音',
    );
    expect(find.byKey(const ValueKey('rail-record-control')), findsNothing);
  });

  testWidgets('empty three-pane detail states what will appear', (
    tester,
  ) async {
    for (final width in const <double>[900, 1120]) {
      final c = _UiController();
      addTearDown(c.dispose);
      await pumpUi(tester, c, const AppShell(), size: Size(width, 760));

      expect(tester.takeException(), isNull);
      final empty = find.byKey(const ValueKey('workbench-detail-empty'));
      expect(empty, findsOneWidget);
      expect(
        tester.getSize(empty).width,
        lessThanOrEqualTo(300),
        reason: 'the empty state keeps its 300 pt measure',
      );
      expect(find.text('暂无可预览的录音'), findsOneWidget);
      expect(find.text('用「开始录音」录制，或在「设备端」下载后，会在这里预览。'), findsOneWidget);
      // The old copy asked for an action that cannot be performed here.
      expect(find.text('选择一条录音查看详情'), findsNothing);
    }
  });

  testWidgets(
    'device app bar keeps icon-only actions labelled and fades a disabled link',
    (tester) async {
      final c = _DeviceController()
        ..connected = true
        ..activeDevice = ScannedDevice(
          id: 'A',
          name: longDeviceName,
          rssi: -40,
          productCode: 'D3200',
          isD3200: true,
        );
      addTearDown(c.dispose);

      for (final width in const <double>[640, 900, 1120]) {
        await pumpUi(tester, c, const DeviceScreen(), size: Size(width, 900));
        expect(tester.takeException(), isNull);
        expectTruncated(tester, find.text(longDeviceName));

        final refresh = tester.widget<IconButton>(
          find.widgetWithIcon(IconButton, Icons.refresh_rounded),
        );
        final disconnect = tester.widget<IconButton>(
          find.widgetWithIcon(IconButton, Icons.link_off_rounded),
        );
        expect(refresh.tooltip, '刷新');
        expect(disconnect.tooltip, '断开连接');
        expect(disconnect.onPressed, isNotNull);
        expect(
          tester
              .widget<Icon>(
                find.descendant(
                  of: find.widgetWithIcon(IconButton, Icons.link_off_rounded),
                  matching: find.byIcon(Icons.link_off_rounded),
                ),
              )
              .color,
          AppColors.danger,
        );
      }

      // A live take closes the disconnect guard: the action is disabled and
      // the explicit icon colour must follow, not stay full red.
      c.recording = true;
      c.notifyListeners();
      await tester.pump();
      final disabled = tester.widget<IconButton>(
        find.widgetWithIcon(IconButton, Icons.link_off_rounded),
      );
      expect(disabled.onPressed, isNull);
      expect(disabled.tooltip, '录音中不能断开连接');
      expect(
        tester
            .widget<Icon>(
              find.descendant(
                of: find.widgetWithIcon(IconButton, Icons.link_off_rounded),
                matching: find.byIcon(Icons.link_off_rounded),
              ),
            )
            .color,
        AppColors.textMuted,
      );
    },
  );

  testWidgets('narrow detail truncates a long title and keeps its actions', (
    tester,
  ) async {
    final reference = RecordingReference(fileId: 1783917051, path: longPath);
    final c = _UiController();
    c.views[reference.key] = RecordingViewData(
      reference: reference,
      path: longPath,
      title: longLabel,
      text: longTranscript,
    );
    addTearDown(c.dispose);

    await pumpUi(
      tester,
      c,
      RecordingDetailScreen(reference: reference),
      size: const Size(640, 900),
    );

    expect(tester.takeException(), isNull);
    final title = find.descendant(
      of: find.byType(AppBar),
      matching: find.text(longLabel),
    );
    expectTruncated(tester, title);
    expect(find.textContaining('D3200'), findsOneWidget);
    expect(find.byTooltip('分享录音'), findsOneWidget);
    expect(find.byTooltip('更多操作'), findsOneWidget);
    expect(find.byTooltip('复制原文'), findsOneWidget);
  });

  testWidgets(
    'embedded detail header clamps the title and keeps 28 pt actions',
    (tester) async {
      final reference = RecordingReference(fileId: 1783917051, path: longPath);
      final c = _UiController();
      c.views[reference.key] = RecordingViewData(
        reference: reference,
        path: longPath,
        title: longLabel,
        text: longTranscript,
      );
      addTearDown(c.dispose);

      await pumpUi(
        tester,
        c,
        Scaffold(
          body: Center(
            child: SizedBox(
              width: 515,
              height: 760,
              child: RecordingDetailScreen(
                reference: reference,
                embedded: true,
              ),
            ),
          ),
        ),
        size: const Size(900, 800),
      );

      expect(tester.takeException(), isNull);
      final header = find.byKey(const ValueKey('recording-detail-pane-header'));
      expect(header, findsOneWidget);
      expectTruncated(
        tester,
        find.descendant(of: header, matching: find.text(longLabel)),
      );
      expect(find.byTooltip('分享录音'), findsOneWidget);
      expect(find.byTooltip('更多操作'), findsOneWidget);
      // Compact actions keep a 28 pt visual box; the padded tap target adds
      // the ≥40 pt hit area around it (spec §4.6 + §10.4).
      expect(
        tester.getSize(find.byTooltip('分享录音')),
        const Size.square(28),
      );
      expect(
        tester.getSize(find.byTooltip('更多操作')),
        const Size.square(28),
      );
      final share = tester.widget<IconButton>(
        find.widgetWithIcon(IconButton, Icons.ios_share_rounded),
      );
      expect(share.style?.minimumSize?.resolve({}), const Size.square(28));
      expect(share.style?.maximumSize?.resolve({}), const Size.square(28));
      expect(share.style?.tapTargetSize, MaterialTapTargetSize.padded);
      final more = tester.widget<IconButton>(
        find
            .descendant(
              of: find.byType(PopupMenuButton<String>),
              matching: find.byType(IconButton),
            )
            .first,
      );
      expect(more.style?.minimumSize?.resolve({}), const Size.square(28));
      expect(more.style?.maximumSize?.resolve({}), const Size.square(28));
      expect(more.style?.padding?.resolve({}), EdgeInsets.zero);
      expect(more.style?.tapTargetSize, MaterialTapTargetSize.padded);
    },
  );

  testWidgets(
    '320 list pane keeps selection controls labelled and lock reasons visible',
    (tester) async {
      final lockedPath = '/tmp/1783917060_正在保存的录音.wav';
      final unlockedPath = '/tmp/1783917051_可选择的录音.wav';
      final c = _UiController()..exportedPaths = [unlockedPath, lockedPath];
      final lockedReference = RecordingReference(
        fileId: 1783917060,
        path: lockedPath,
      );
      c.views[lockedReference.key] = RecordingViewData(
        reference: lockedReference,
        path: lockedPath,
        title: '正在保存的录音',
        text: '录音仍在写入',
        audioLocked: true,
      );
      addTearDown(c.dispose);

      await pumpUi(
        tester,
        c,
        Scaffold(
          body: Center(
            child: SizedBox(
              width: 320,
              height: 800,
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
        ),
        size: const Size(900, 900),
      );
      await tester.ensureVisible(
        find.byKey(ValueKey('recording-row-$unlockedPath')),
      );
      await tester.longPress(
        find.byKey(ValueKey('recording-row-$unlockedPath')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const ValueKey('recording-selection-toolbar')),
        findsOneWidget,
      );
      // The 288 pt content collapses 全选/清空 to icon-only buttons; the one
      // selectable row is already checked, so the first entry reads 清空.
      for (final tooltip in const ['清空', '删除所选', '取消选择']) {
        final finder = find.byTooltip(tooltip);
        expect(finder, findsOneWidget, reason: tooltip);
        expect(
          tester.widget<IconButton>(
            find.ancestor(of: finder, matching: find.byType(IconButton)),
          ),
          isA<IconButton>(),
        );
      }
      expect(find.widgetWithText(TextButton, '全选'), findsNothing);

      // A locked row cannot be checked, but the 12 pt lock keeps explaining why
      // while the checkbox is disabled.
      final lockedRow = find.byKey(ValueKey('recording-row-$lockedPath'));
      expect(
        find.descendant(of: lockedRow, matching: find.byTooltip('录音保存后可选择')),
        findsOneWidget,
      );
      final checkbox = tester.widget<Checkbox>(
        find.descendant(of: lockedRow, matching: find.byType(Checkbox)),
      );
      expect(checkbox.onChanged, isNull);
    },
  );

  testWidgets('navigation destinations expose semantic labels and selection', (
    tester,
  ) async {
    final c = seeded();
    for (final width in const <double>[640, 900, 1120]) {
      await pumpUi(tester, c, const AppShell(), size: Size(width, 760));
      expect(tester.takeException(), isNull);

      SemanticsProperties propertiesFor(String key) {
        final finder = find
            .descendant(
              of: find.byKey(ValueKey(key)),
              matching: find.byType(Semantics),
            )
            .first;
        return tester.widget<Semantics>(finder).properties;
      }

      final home = propertiesFor('nav-home');
      expect(home.label, '首页', reason: 'width $width');
      expect(home.button, isTrue, reason: 'width $width');
      expect(home.selected, isTrue, reason: 'width $width');
      final device = propertiesFor('nav-device');
      expect(device.label, '设备', reason: 'width $width');
      expect(device.selected, isFalse, reason: 'width $width');
      final settings = propertiesFor('nav-settings');
      expect(settings.label, '设置', reason: 'width $width');
      expect(settings.selected, isFalse, reason: 'width $width');

      // The header status mark is colour-free for assistive tech, and the
      // battery tooltip names the pack it belongs to.
      expect(
        find.byWidgetPredicate(
          (widget) => widget is Semantics && widget.properties.label == '已连接',
        ),
        findsOneWidget,
        reason: 'width $width',
      );
      expect(find.byTooltip('麦克风电量 82%'), findsOneWidget);
      expect(find.byTooltip('充电盒电量 82%'), findsNothing);
    }
  });
}

/// Controller with owner-scoped device info and injectable recording views.
/// Network/scan entry points are inert so a widget test never starts a scan.
class _UiController extends RecorderController {
  _UiController() : super(loadPersistedState: false);

  final Map<String, RecordingViewData> views = {};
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
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);
}

/// Device page stand-in: only the getters the page reads are overridden; all
/// actions are counted no-ops so no BLE command leaves the test.
class _DeviceController extends _UiController {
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
