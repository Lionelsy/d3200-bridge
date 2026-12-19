// Header notice layout contract for the Home list pane.
//
// The bridge and default-input notices render inside `FilesBody.headerNotice`
// within the bounded `files-header-scroll` (45 % cap minus `listReserve`),
// below the fixed 68 pt `workbench-header`, in both the single-column and the
// three-pane list-pane mounts. These tests pin that layout behaviour:
//
// 1. The notice renders inside the bounded `files-header-scroll` (45 % cap
//    minus `listReserve`), below the fixed 68 pt `workbench-header`, in both
//    the single-column and the three-pane list-pane mounts.
// 2. The `WorkbenchHeader` text clamp covers only its fixed 68 pt chrome;
//    the notice sits outside that subtree and keeps the system text scale.
// 3. 720x560 at 2.0x keeps at least two full 72 pt local rows while the
//    notice shares the header budget, including the production longest cause
//    from `lib/platform/bridge_health.dart:407`.

import 'dart:math' as math;

import 'package:anker_recorder/platform/audio_input_service.dart';
import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/screens/home_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import '../support/settings_surface_isolation.dart';

/// The production longest bridge cause (`bridge_health.dart:407`). The parser
/// test below keeps this literal tied to the stderr line, so a copy edit on
/// one side cannot silently shrink the 720x560 fixture.
const _longestReason = '无法连接 App 的音频通道，请检查端口是否被占用';
const _longestNextStep = '释放 17890 端口再试';

const _headerKey = ValueKey('workbench-header');
const _noticeKey = ValueKey('workbench-bridge-notice');
const _headerScrollKey = ValueKey('files-header-scroll');
const _filesKey = ValueKey('files');

/// Connected controller with a bridge that is ready-but-unproven, i.e. one
/// axis up and two unknown, which is what shows the bridge notice. The library
/// rows are plain paths: this suite measures layout, never disk state.
class _NoticeController extends RecorderController {
  _NoticeController() : super(loadPersistedState: false) {
    connected = true;
    exportedPaths = [
      for (var i = 0; i < 20; i++) '/tmp/${1783917051 + i}_会议${i + 1}.wav',
    ];
    bridgeHealth = const BridgeHealth.starting();
  }

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  bool get shouldShowAutoDeleteNotice => false;
}

/// Worst-case library header used by the 720x560 row contract: long error,
/// export banner, auto-delete disclosure and the bridge notice all share the
/// same bounded header.
class _WorstCaseController extends RecorderController {
  _WorstCaseController() : super(loadPersistedState: false) {
    connected = true;
    exportedPaths = [
      for (var i = 0; i < 20; i++) '/tmp/${1783917051 + i}_会议${i + 1}.wav',
    ];
    errorMessage = List.filled(30, '后端返回了很长的错误信息。').join();
    exportProgress = ExportProgress(phase: ExportPhase.transferring);
    bridgeHealth = const BridgeHealth.starting();
  }

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  bool get shouldShowAutoDeleteNotice => true;
}

/// A partial bridge: engine up, TCP and readback unknown, so the notice is
/// 「音频引擎未就绪 / 等待桥接启动后重试」.
BridgeHealth _partialHealth() {
  var health = const BridgeHealth.starting();
  for (final line in const [
    '[Bridge] audio profile=shirt',
    'pcm2blackhole ready: soundcore Work id=42 out=48000Hz/2ch',
  ]) {
    health = nextBridgeHealth(health, line);
  }
  return health;
}

Future<void> _pumpShell(
  WidgetTester tester,
  RecorderController controller, {
  Size size = const Size(720, 560),
  double scale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider.value(
      value: controller,
      child: MaterialApp(
        theme: AppTheme.light,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: const AppShell(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _pumpHome(
  WidgetTester tester,
  RecorderController controller, {
  Size size = const Size(720, 560),
  double scale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider.value(
      value: controller,
      child: MaterialApp(
        theme: AppTheme.light,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: const HomeScreen(),
      ),
    ),
  );
  await tester.pump();
}

/// The 45 % / `listReserve` cap from `files_screen.dart:199-209`, restated so
/// removing or relaxing either term breaks this test. [files] is the outer
/// [FilesBody] box; the production LayoutBuilder sees it after the 8 pt top
/// padding (`AppSpacing.sm`), which is what `constraints.maxHeight` holds.
double _headerCap(WidgetTester tester, Finder files, double scale) {
  final bodyHeight = tester.getSize(files).height - AppSpacing.sm;
  final scaler = TextScaler.linear(scale);
  final largeText = scaler.scale(13) > 18;
  final tabBarReserve = largeText
      ? scaler.scale(18) + 12
      : AppLayout.tabBarHeight;
  final rowReserve =
      AppLayout.localRowHeight +
      (scaler.scale(13) - 13).clamp(0.0, double.infinity);
  final searchRow = math.max(
    40.0,
    scaler.scale(13) * 19 / 13 + AppLayout.searchFieldVerticalPadding * 2,
  );
  final searchStripReserve = math.max(56.0, searchRow + AppSpacing.lg);
  final listReserve =
      tabBarReserve + AppSpacing.sm + searchStripReserve + rowReserve * 2;
  return bodyHeight * 0.45 < bodyHeight - listReserve
      ? bodyHeight * 0.45
      : bodyHeight - listReserve;
}

/// Counts 72 pt local rows fully inside the library viewport (same contract
/// as `files_screen_test.dart`).
int _fullyVisibleLocalRows(WidgetTester tester) {
  final viewport = tester.getRect(find.byType(TabBarView));
  final rows = find.byWidgetPredicate((widget) {
    final key = widget.key;
    if (key is! ValueKey<String>) return false;
    return key.value.startsWith('recording-row-') &&
        !key.value.startsWith('recording-row-selection-bar-');
  });
  var full = 0;
  for (final element in rows.evaluate()) {
    final rect = tester.getRect(
      find.byElementPredicate((candidate) => candidate == element),
    );
    if (rect.top >= viewport.top - 0.5 &&
        rect.bottom <= viewport.bottom + 0.5) {
      full++;
    }
  }
  return full;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  test('the 720x560 fixture uses the production longest bridge cause', () {
    // The layout fixture pins `bridge_health.dart:407` by literal. Parse the real stderr
    // line so the literal, the parser and this fixture cannot drift apart.
    final health = nextBridgeHealth(
      const BridgeHealth.starting(),
      '[Bridge] could not connect to 127.0.0.1:17890',
    );
    expect(health.isFailed, isTrue);
    expect(health.reason, _longestReason);
    expect(health.nextStep, _longestNextStep);
    expect(health.endToEndReady, isFalse);
  });

  for (final size in const [Size(720, 560), Size(900, 560)]) {
    testWidgets(
      'the notice stays inside the bounded header below the 68 pt chrome '
      'at ${size.width.toInt()}x${size.height.toInt()}',
      (tester) async {
        final c = _NoticeController()..updateBridgeHealth(_partialHealth());
        addTearDown(c.dispose);
        await _pumpShell(tester, c, size: size);

        final header = find.byKey(_headerKey);
        final notice = find.byKey(_noticeKey);
        final scroll = find.byKey(_headerScrollKey);
        final files = find.byKey(_filesKey);
        expect(header, findsOneWidget);
        expect(notice, findsOneWidget);
        expect(scroll, findsOneWidget);
        expect(files, findsOneWidget);

        // Exemption 1 mounts the notice through the public seam, not as a
        // second stack above the library. The keyed finder pins the library
        // body's mount point; the widget is looked up by type so the key may
        // live on a wrapper that keeps the body alive across layouts.
        final body = tester.widget<FilesBody>(find.byType(FilesBody));
        expect(body.headerNotice, isNotNull);
        expect(
          find.descendant(of: scroll, matching: notice),
          findsOneWidget,
          reason: 'the notice must render inside files-header-scroll',
        );
        expect(
          find.descendant(of: header, matching: notice),
          findsNothing,
          reason: 'the notice must not be folded into the 68 pt chrome',
        );

        // Position: under the fixed chrome, inside the 45 % / listReserve cap.
        expect(tester.getSize(header).height, 68);
        expect(
          tester.getTopLeft(notice).dy,
          greaterThanOrEqualTo(tester.getBottomLeft(header).dy),
        );
        final cap = _headerCap(tester, files, 1);
        expect(tester.getSize(scroll).height, lessThanOrEqualTo(cap + 0.5));
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'at 2.0x the 1.14 clamp covers the 68 pt chrome only, not the notice',
    (tester) async {
      final c = _NoticeController()..updateBridgeHealth(_partialHealth());
      addTearDown(c.dispose);
      await _pumpHome(tester, c, size: const Size(720, 560), scale: 2);

      final header = find.byKey(_headerKey);
      final notice = find.byKey(_noticeKey);
      expect(header, findsOneWidget);
      expect(notice, findsOneWidget);

      // Fixed chrome: 68 pt and text capped at 1.14x (13 -> 14.82).
      expect(tester.getSize(header).height, 68);
      expect(
        MediaQuery.textScalerOf(tester.element(header)).scale(13),
        closeTo(13 * 1.14, 0.01),
        reason:
            'the 1.14 clamp is the header-chrome exemption (symbols '
            'workbench_header.dart:107-112)',
      );

      // The notice is outside the clamp subtree: it keeps the user's 2.0x.
      expect(
        MediaQuery.textScalerOf(tester.element(notice)).scale(13),
        closeTo(26, 0.01),
        reason:
            'the notice must keep the system text scale (>=2 full rows '
            'are carried by the bounded header, not by shrinking the notice)',
      );

      // The compact-control decision still follows the pre-clamp system
      // scale (`workbench_header.dart:41`): at 2.0x the primary action is the
      // 32 pt icon, even though its text is clamped.
      expect(
        tester.widget(find.byKey(const ValueKey('workbench-record-control'))),
        isA<IconButton>(),
      );
      expect(find.byTooltip('开始录音'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '720x560 at 2.0x keeps two full rows with the longest bridge cause',
    (tester) async {
      final c = _WorstCaseController();
      addTearDown(c.dispose);
      c.updateBridgeHealth(
        nextBridgeHealth(
          const BridgeHealth.starting(),
          '[Bridge] could not connect to 127.0.0.1:17890',
        ),
      );
      await _pumpShell(tester, c, size: const Size(720, 560), scale: 2);

      final header = find.byKey(_headerKey);
      final notice = find.byKey(_noticeKey);
      final scroll = find.byKey(_headerScrollKey);
      final files = find.byKey(_filesKey);
      expect(notice, findsOneWidget);
      expect(
        find.descendant(of: notice, matching: find.text(_longestReason)),
        findsOneWidget,
      );
      expect(tester.getSize(header).height, 68);
      expect(find.descendant(of: scroll, matching: notice), findsOneWidget);
      final cap = _headerCap(tester, files, 2);
      expect(tester.getSize(scroll).height, lessThanOrEqualTo(cap + 0.5));
      // The worst-case content must overflow the budget, so the viewport
      // lands exactly on the cap. This pins `headerMaxHeight`/`listReserve`
      // (removing either would either grow the header past 45 % or let the
      // content expand), not merely "the header is short today".
      expect(tester.getSize(scroll).height, closeTo(cap, 0.5));
      expect(
        tester.widget<SingleChildScrollView>(scroll).physics,
        isNot(isA<NeverScrollableScrollPhysics>()),
        reason: 'the clamped header must stay a scrollable viewport',
      );
      expect(_fullyVisibleLocalRows(tester), greaterThanOrEqualTo(2));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '720x560 at 2.0x keeps two full rows with the default-input notice',
    (tester) async {
      // Default-input detection adds a second possible notice to the same bounded header. It
      // carries a 32 pt TextButton (设为默认输入), so it must pass the same
      // 45 % / listReserve budget as the bridge notice.
      final c = _NoticeController();
      addTearDown(c.dispose);
      c.updateBridgeHealth(
        const BridgeHealth.ready(
          engineAxis: BridgeAxisState.up,
          tcpAxis: BridgeAxisState.up,
          readbackAxis: BridgeAxisState.up,
        ),
      );
      c.updateAudioInputStatus(
        const AudioInputStatus(
          supported: true,
          pluginInstalled: true,
          deviceId: 42,
          isDefault: false,
          defaultInputName: 'MacBook Pro 麦克风',
        ),
      );
      await _pumpShell(tester, c, size: const Size(720, 560), scale: 2);

      final notice = find.byKey(
        const ValueKey('workbench-default-input-notice'),
      );
      final scroll = find.byKey(_headerScrollKey);
      final files = find.byKey(_filesKey);
      expect(notice, findsOneWidget);
      expect(find.byKey(_noticeKey), findsNothing);
      expect(
        find.descendant(of: scroll, matching: notice),
        findsOneWidget,
        reason: 'the input notice must share the bounded header, not add a '
            'second stack above the library',
      );
      final cap = _headerCap(tester, files, 2);
      expect(tester.getSize(scroll).height, lessThanOrEqualTo(cap + 0.5));
      expect(_fullyVisibleLocalRows(tester), greaterThanOrEqualTo(2));
      expect(tester.takeException(), isNull);
    },
  );
}
