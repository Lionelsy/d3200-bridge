// Workbench list/detail split: default 320 pt, draggable 300-440 pt with a
// 900 pt detail floor, keyboard/semantics adjustments, persisted listPaneWidth
// and state preservation across drags and the 900 pt layout breakpoint.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:just_audio/just_audio.dart';
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/settings_surface_isolation.dart';
import '../support/settings_write_settle.dart';

const _listPaneKey = ValueKey('workbench-list-pane');
const _detailPaneKey = ValueKey('workbench-detail-pane');
const _handleKey = ValueKey('workbench-pane-handle');
const _dividerKey = ValueKey('workbench-pane-divider');
const _searchKey = ValueKey('local-recording-search');
const _sortKey = ValueKey('local-recording-sort');
const _selectKey = ValueKey('local-select-toggle');

late AppTestRoot _root;
late File _settingsFile;

Future<void> _deleteSettingsArtifacts() async {
  for (final path in <String>[
    _settingsFile.path,
    '${_settingsFile.path}.tmp',
    '${_settingsFile.path}.legacy.bak',
    '${_settingsFile.path}.corrupt.bak',
  ]) {
    final file = File(path);
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }
}

Future<void> _writeSettings(
  WidgetTester tester,
  Map<String, Object?> json,
) async {
  await tester.runAsync(() async {
    await _settingsFile.parent.create(recursive: true);
    await _settingsFile.writeAsString(jsonEncode(json));
  });
}

Future<Map<String, dynamic>> _readSettings(WidgetTester tester) async {
  final raw = await tester.runAsync(() async {
    if (!await _settingsFile.exists()) return <String, dynamic>{};
    return jsonDecode(await _settingsFile.readAsString())
        as Map<String, dynamic>;
  });
  return raw ?? <String, dynamic>{};
}

Future<void> _waitUntil(
  WidgetTester tester,
  bool Function() done, {
  required String reason,
  Duration timeout = const Duration(seconds: 3),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump();
  }
  await tester.pump();
}

Future<void> _settleIo(WidgetTester tester, {int rounds = 20}) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump();
  }
  await tester.pump();
}

double _listWidth(WidgetTester tester) =>
    tester.getSize(find.byKey(_listPaneKey)).width;

double _detailWidth(WidgetTester tester) =>
    tester.getSize(find.byKey(_detailPaneKey)).width;

class _ResizeController extends RecorderController {
  _ResizeController()
    : super(
        loadPersistedState: false,
        // An inert player state keeps the playback flag under test control.
        playbackStreams: PlaybackStreams(
          playerState: Stream<PlayerState>.empty(),
          position: Stream<Duration>.empty(),
          duration: Stream<Duration?>.empty(),
          processingState: Stream<ProcessingState>.empty(),
        ),
      );

  final Map<String, RecordingViewData> views = {};
  RecordingReference? current;
  int refreshCalls = 0;
  int infoRefreshCalls = 0;

  void addLocal({
    required int fileId,
    required String path,
    required String title,
    String text = '',
  }) {
    exportedPaths.add(path);
    views['file:$fileId'] = RecordingViewData(
      reference: RecordingReference(fileId: fileId, path: path),
      path: path,
      title: title,
      text: text,
    );
  }

  @override
  RecordingReference? get currentRecordingReference => current;

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);

  @override
  bool get deviceTakeMayBeOpen => false;

  @override
  Future<void> refreshFilesOnTabEnter() async {
    refreshCalls++;
  }

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {
    infoRefreshCalls++;
  }
}

Future<void> _pumpShell(
  WidgetTester tester,
  _ResizeController controller, {
  required Size size,
  double scale = 1,
  Key? shellKey,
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
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: AppShell(key: shellKey),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);
  setUpAll(() async {
    _root = await installAppTestRoot('anker_workbench_pane_');
    _settingsFile = _root.settingsFile;
  });
  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });
  setUp(() async {
    await _deleteSettingsArtifacts();
  });

  for (final scenario in <(String, Size, double)>[
    ('1180x760 sidebar', const Size(1180, 760), 652),
    ('900x600 rail', const Size(900, 600), 508),
  ]) {
    testWidgets('${scenario.$1} shows the 320 list, 8 pt handle and detail >= 480', (
      tester,
    ) async {
      final c = _ResizeController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: scenario.$2);

      final handle = find.byKey(_handleKey);
      expect(handle, findsOneWidget);
      expect(
        tester.getSize(handle).width,
        AppLayout.listPaneHandleWidth,
      );
      final divider = find.byKey(_dividerKey);
      expect(divider, findsOneWidget);
      expect(
        find.descendant(of: handle, matching: divider),
        findsOneWidget,
        reason: 'the divider lives inside the draggable handle',
      );
      expect(tester.getSize(divider).width, 1);
      expect(_listWidth(tester), AppLayout.listWidth);
      expect(_detailWidth(tester), closeTo(scenario.$3, 0.5));
      expect(
        _detailWidth(tester),
        greaterThanOrEqualTo(AppLayout.detailMinWidth),
      );
      expect(tester.takeException(), isNull);
    });
  }

  for (final width in <double>[899, 720]) {
    testWidgets('${width.toInt()} keeps the single column without a handle', (
      tester,
    ) async {
      final c = _ResizeController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: Size(width, 600));

      expect(find.byKey(_handleKey), findsNothing);
      expect(find.byKey(_dividerKey), findsNothing);
      expect(find.byKey(_listPaneKey), findsNothing);
      expect(find.byKey(_detailPaneKey), findsNothing);
      final title = find.descendant(
        of: find.byKey(const ValueKey('workbench-header')),
        matching: find.text('录音库'),
      );
      expect(tester.getTopLeft(title).dx, AppSpacing.lg);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('dragging clamps the pane to 300-440 at 1180', (tester) async {
    final c = _ResizeController();
    addTearDown(c.dispose);
    await _pumpShell(tester, c, size: const Size(1180, 760));
    try {
      await tester.drag(find.byKey(_handleKey), const Offset(200, 0));
      await tester.pump();
      expect(_listWidth(tester), closeTo(AppLayout.listPaneMaxWidth, 0.5));
      expect(_detailWidth(tester), closeTo(532, 0.5));

      await tester.drag(find.byKey(_handleKey), const Offset(60, 0));
      await tester.pump();
      expect(_listWidth(tester), closeTo(AppLayout.listPaneMaxWidth, 0.5));

      await tester.drag(find.byKey(_handleKey), const Offset(-400, 0));
      await tester.pump();
      expect(_listWidth(tester), closeTo(AppLayout.listPaneMinWidth, 0.5));
      expect(_detailWidth(tester), closeTo(672, 0.5));

      await tester.drag(find.byKey(_handleKey), const Offset(-60, 0));
      await tester.pump();
      expect(_listWidth(tester), closeTo(AppLayout.listPaneMinWidth, 0.5));
      expect(tester.takeException(), isNull);
    } finally {
      await settleAndReanchorSettingsWrites(tester);
    }
  });

  testWidgets('the 900 rail clamps the pane to keep 480 pt for the detail', (
    tester,
  ) async {
    final c = _ResizeController();
    addTearDown(c.dispose);
    await _pumpShell(tester, c, size: const Size(900, 600));
    try {
      await tester.drag(find.byKey(_handleKey), const Offset(200, 0));
      await tester.pump();
      expect(_listWidth(tester), closeTo(348, 0.5));
      expect(_detailWidth(tester), closeTo(AppLayout.detailMinWidth, 0.5));
      expect(tester.takeException(), isNull);
    } finally {
      await settleAndReanchorSettingsWrites(tester);
    }
  });

  testWidgets('the 1120 sidebar clamps the pane to 432 and keeps 480 detail', (
    tester,
  ) async {
    final c = _ResizeController();
    addTearDown(c.dispose);
    await _pumpShell(tester, c, size: const Size(1120, 760));
    try {
      await tester.drag(find.byKey(_handleKey), const Offset(200, 0));
      await tester.pump();
      expect(_listWidth(tester), closeTo(432, 0.5));
      expect(_detailWidth(tester), closeTo(AppLayout.detailMinWidth, 0.5));
      expect(tester.takeException(), isNull);
    } finally {
      await settleAndReanchorSettingsWrites(tester);
    }
  });

  testWidgets(
    'a saved 440 width renders 348 at 900 and 440 again at 1180 without writing back',
    (tester) async {
      await _writeSettings(tester, {'listPaneWidth': 440});
      final c = _ResizeController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(900, 600));

      await _waitUntil(
        tester,
        () => (_listWidth(tester) - 348).abs() < 0.5,
        reason: 'saved width clamped to the 900 rail maximum',
      );
      expect(_detailWidth(tester), closeTo(480, 0.5));
      expect((await _readSettings(tester))['listPaneWidth'], 440);

      tester.view.physicalSize = const Size(1180, 760);
      await tester.pumpAndSettle();
      expect(_listWidth(tester), closeTo(440, 0.5));
      expect(_detailWidth(tester), closeTo(532, 0.5));
      await tester.pump();
      expect(
        (await _readSettings(tester))['listPaneWidth'],
        440,
        reason: 'rendering a clamped width must not overwrite the preference',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'drag and resize preserve FilesBody state, selection, filter, sort and playback without notifying the controller',
    (tester) async {
      const alphaPath = '/tmp/1783917051_会议 Alpha.wav';
      const betaPath = '/tmp/1783917052_会议 Beta.wav';
      final c = _ResizeController()
        ..connected = true
        ..playingPath = betaPath
        ..isPlaying = true
        ..files = [
          OfflineFileEntry(fileId: 1700000000, sizeBytes: 160),
          OfflineFileEntry(fileId: 1700100000, sizeBytes: 160),
        ]
        ..addLocal(
          fileId: 1783917052,
          path: betaPath,
          title: '会议 Beta',
          text: '贝塔',
        )
        ..addLocal(
          fileId: 1783917051,
          path: alphaPath,
          title: '会议 Alpha',
          text: '阿尔法',
        );
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(1180, 760));

      expect(_listWidth(tester), closeTo(320, 0.5));
      expect(_detailWidth(tester), closeTo(652, 0.5));

      Finder localRow(String path) => find.byKey(ValueKey('recording-row-$path'));
      Finder selectedOne() => find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == '已选 1 项',
      );
      String searchText() =>
          tester.widget<TextField>(find.byKey(_searchKey)).controller!.text;

      await tester.enterText(find.byKey(_searchKey), '会议');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(_sortKey));
      await tester.pumpAndSettle();
      await tester.tap(find.text('名称'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(_selectKey));
      await tester.pumpAndSettle();
      await tester.tap(localRow(alphaPath));
      await tester.pumpAndSettle();
      expect(selectedOne(), findsOneWidget);

      final filesState = tester.state(find.byType(FilesBody));
      final shellState = tester.state(find.byType(AppShell));
      final exportedBefore = List<String>.of(c.exportedPaths);
      final filesBefore = c.files
          .map((f) => '${f.fileId}:${f.sizeBytes}')
          .toList(growable: false);
      var notifies = 0;
      void listener() => notifies++;
      c.addListener(listener);
      addTearDown(() => c.removeListener(listener));
      c.refreshCalls = 0;
      c.infoRefreshCalls = 0;

      void expectStatePreserved() {
        expect(searchText(), '会议');
        expect(localRow(alphaPath), findsOneWidget);
        expect(localRow(betaPath), findsOneWidget);
        expect(
          tester.getTopLeft(localRow(alphaPath)).dy,
          lessThan(tester.getTopLeft(localRow(betaPath)).dy),
          reason: 'name sort puts Alpha before Beta',
        );
        expect(selectedOne(), findsOneWidget);
        expect(c.playingPath, betaPath);
        expect(c.isPlaying, isTrue);
        expect(tester.state(find.byType(FilesBody)), same(filesState));
        expect(tester.state(find.byType(AppShell)), same(shellState));
        expect(notifies, 0);
        expect(c.refreshCalls, 0);
        expect(c.infoRefreshCalls, 0);
        expect(c.exportedPaths, exportedBefore);
        expect(
          c.files
              .map((f) => '${f.fileId}:${f.sizeBytes}')
              .toList(growable: false),
          filesBefore,
        );
      }

      try {
        final gesture = await tester.startGesture(
          tester.getCenter(find.byKey(_handleKey)),
        );
        await gesture.moveBy(const Offset(25, 0));
        await tester.pump();
        expect(_listWidth(tester), closeTo(345, 0.5));
        expect(_detailWidth(tester), closeTo(627, 0.5));
        expectStatePreserved();

        await gesture.moveBy(const Offset(55, 0));
        await tester.pump();
        expect(_listWidth(tester), closeTo(400, 0.5));
        expect(_detailWidth(tester), closeTo(572, 0.5));
        expectStatePreserved();

        await gesture.up();
        await tester.pump();
        await settleSettingsWrites(tester);
        await tester.pump();
        expect(_listWidth(tester), closeTo(400, 0.5));
        expect((await _readSettings(tester))['listPaneWidth'], 400);
        expectStatePreserved();

        // 900 rail: the rendered width clamps to 348 while the preference 400
        // stays untouched; the same FilesBody state moves with the GlobalKey.
        tester.view.physicalSize = const Size(900, 760);
        await tester.pumpAndSettle();
        expect(find.byKey(_handleKey), findsOneWidget);
        expect(_listWidth(tester), closeTo(348, 0.5));
        expect(_detailWidth(tester), closeTo(480, 0.5));
        expectStatePreserved();

        // Narrow single column: no handle or panes, state still shared.
        tester.view.physicalSize = const Size(760, 760);
        await tester.pumpAndSettle();
        expect(find.byKey(_handleKey), findsNothing);
        expect(find.byKey(_listPaneKey), findsNothing);
        expect(find.byKey(_detailPaneKey), findsNothing);
        expectStatePreserved();

        // Back to 1180 sidebar: the saved preference restores 400, not 348.
        tester.view.physicalSize = const Size(1180, 760);
        await tester.pumpAndSettle();
        expect(_listWidth(tester), closeTo(400, 0.5));
        expect(_detailWidth(tester), closeTo(572, 0.5));
        expectStatePreserved();
        await tester.pump();
        expect(
          (await _readSettings(tester))['listPaneWidth'],
          400,
          reason: 'window resizes must not overwrite the pane preference',
        );
        expect(tester.takeException(), isNull);
      } finally {
        await settleAndReanchorSettingsWrites(tester);
      }
    },
  );

  testWidgets(
    'the handle exposes slider semantics, tooltip, keyboard steps and a focus ring',
    (tester) async {
      final semanticsHandle = tester.ensureSemantics();
      final c = _ResizeController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(1180, 760));
      try {
        expect(
          find.byTooltip('拖动调整录音库宽度，方向键左右微调'),
          findsOneWidget,
        );
        Finder sliderSemantics() => find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.slider == true,
        );
        expect(sliderSemantics(), findsOneWidget);
        expect(
          find.descendant(
            of: sliderSemantics(),
            matching: find.byKey(_handleKey),
          ),
          findsOneWidget,
        );

        final props = tester.widget<Semantics>(sliderSemantics()).properties;
        expect(props.slider, isTrue);
        expect(props.label, '调整录音库宽度');
        expect(props.value, '320');
        expect(props.hint, '左右拖动或用方向键微调');
        expect(props.increasedValue, '328');
        expect(props.decreasedValue, '312');
        expect(props.onIncrease, isNotNull);
        expect(props.onDecrease, isNotNull);

        Finder ringFinder() => find.ancestor(
          of: find.byKey(_handleKey),
          matching: find.byType(AppFocusRing),
        );
        expect(ringFinder(), findsOneWidget);
        expect(tester.widget<AppFocusRing>(ringFinder()).focused, isFalse);

        // Unfocused arrows do nothing.
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(_listWidth(tester), closeTo(320, 0.5));

        // Tapping the handle focuses it and paints the 2 px focus ring.
        await tester.tap(find.byKey(_handleKey));
        await tester.pump();
        expect(tester.widget<AppFocusRing>(ringFinder()).focused, isTrue);
        final paintedRings = tester
            .widgetList<DecoratedBox>(
              find.descendant(
                of: ringFinder(),
                matching: find.byType(DecoratedBox),
              ),
            )
            .where((box) {
              final decoration = box.decoration;
              if (decoration is! BoxDecoration) return false;
              final border = decoration.border;
              return border is Border &&
                  border.top.width == 2 &&
                  border.top.color == AppColors.focus;
            });
        expect(paintedRings, hasLength(1));

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(_listWidth(tester), closeTo(328, 0.5));
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pump();
        expect(_listWidth(tester), closeTo(320, 0.5));

        // Four left steps reach 288, clamped to the 300 minimum.
        for (var i = 0; i < 4; i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
          await tester.pump();
        }
        expect(_listWidth(tester), closeTo(AppLayout.listPaneMinWidth, 0.5));
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pump();
        expect(_listWidth(tester), closeTo(AppLayout.listPaneMinWidth, 0.5));

        // Stepping right from the minimum eventually clamps at 440.
        for (var i = 0; i < 18; i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
          await tester.pump();
        }
        expect(_listWidth(tester), closeTo(AppLayout.listPaneMaxWidth, 0.5));
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(_listWidth(tester), closeTo(AppLayout.listPaneMaxWidth, 0.5));

        await settleSettingsWrites(tester);
        await tester.pump();
        expect((await _readSettings(tester))['listPaneWidth'], 440);
        expect(tester.takeException(), isNull);
      } finally {
        semanticsHandle.dispose();
        await settleAndReanchorSettingsWrites(tester);
      }
    },
  );

  testWidgets('semantics increase/decrease step by 8 and commit the width', (
    tester,
  ) async {
    final semanticsHandle = tester.ensureSemantics();
    final c = _ResizeController();
    addTearDown(c.dispose);
    await _pumpShell(tester, c, size: const Size(1180, 760));
    try {
      Finder sliderSemantics() => find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.slider == true,
      );
      SemanticsProperties props() =>
          tester.widget<Semantics>(sliderSemantics()).properties;

      props().onIncrease!.call();
      await tester.pump();
      expect(_listWidth(tester), closeTo(328, 0.5));
      expect(props().value, '328');
      expect(props().increasedValue, '336');
      expect(props().decreasedValue, '320');
      await settleSettingsWrites(tester);
      await tester.pump();
      expect((await _readSettings(tester))['listPaneWidth'], 328);

      props().onDecrease!.call();
      await tester.pump();
      expect(_listWidth(tester), closeTo(320, 0.5));
      await settleSettingsWrites(tester);
      await tester.pump();
      expect((await _readSettings(tester))['listPaneWidth'], 320);
      expect(tester.takeException(), isNull);
    } finally {
      semanticsHandle.dispose();
      await settleAndReanchorSettingsWrites(tester);
    }
  });

  testWidgets(
    'saved width restores, drag commits only on release and keyboard steps persist only their key',
    (tester) async {
      const preset = <String, Object?>{
        'autoRealtime': false,
        'audioProfile': 'far',
        'autoDeleteDeviceRecordings': true,
        'listPaneWidth': 360,
      };
      await _writeSettings(tester, preset);
      final c = _ResizeController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(1180, 760));
      await _waitUntil(
        tester,
        () => (_listWidth(tester) - 360).abs() < 0.5,
        reason: 'saved 360 pane width restored',
      );
      expect(_detailWidth(tester), closeTo(612, 0.5));
      try {
        final handle = find.byKey(_handleKey);
        final gesture = await tester.startGesture(tester.getCenter(handle));
        await gesture.moveBy(const Offset(40, 0));
        await tester.pump();
        expect(_listWidth(tester), closeTo(400, 0.5));
        expect(_detailWidth(tester), closeTo(572, 0.5));
        final duringDrag = await _readSettings(tester);
        expect(
          duringDrag['listPaneWidth'],
          360,
          reason: 'dragging updates only the local layout until release',
        );

        await gesture.up();
        await tester.pump();
        await settleSettingsWrites(tester);
        await tester.pump();
        final saved = await _readSettings(tester);
        expect(saved['listPaneWidth'], 400);
        final restSaved = Map<String, dynamic>.of(saved)
          ..remove('listPaneWidth');
        final restPreset = Map<String, dynamic>.of(preset)
          ..remove('listPaneWidth');
        expect(restSaved, restPreset);

        await tester.tap(handle);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(_listWidth(tester), closeTo(408, 0.5));
        await settleSettingsWrites(tester);
        await tester.pump();
        final savedAgain = await _readSettings(tester);
        expect(savedAgain['listPaneWidth'], 408);
        final restAgain = Map<String, dynamic>.of(savedAgain)
          ..remove('listPaneWidth');
        expect(restAgain, restPreset);
        expect(tester.takeException(), isNull);
      } finally {
        await settleAndReanchorSettingsWrites(tester);
      }
    },
  );

  testWidgets('out-of-range and invalid saved widths clamp or fall back to 320', (
    tester,
  ) async {
    final cases = <(String, Map<String, Object?>?, double)>[
      ('9999 clamps to 440', <String, Object?>{'listPaneWidth': 9999}, 440),
      ('100 clamps to 300', <String, Object?>{'listPaneWidth': 100}, 300),
      ('negative falls back to 320', <String, Object?>{
        'listPaneWidth': -5,
      }, 320),
      ('string falls back to 320', <String, Object?>{
        'listPaneWidth': 'wide',
      }, 320),
      ('missing falls back to 320', null, 320),
    ];

    for (var i = 0; i < cases.length; i++) {
      final (name, json, expected) = cases[i];
      await tester.runAsync(_deleteSettingsArtifacts);
      if (json != null) await _writeSettings(tester, json);
      final c = _ResizeController();
      addTearDown(c.dispose);
      await _pumpShell(
        tester,
        c,
        size: const Size(1180, 760),
        shellKey: ValueKey('shell-$i'),
      );
      if (expected == AppLayout.listWidth) {
        await _settleIo(tester);
      } else {
        await _waitUntil(
          tester,
          () => (_listWidth(tester) - expected).abs() < 0.5,
          reason: name,
        );
      }
      expect(_listWidth(tester), closeTo(expected, 0.5), reason: name);
      expect(find.byKey(_handleKey), findsOneWidget, reason: name);
      expect(tester.takeException(), isNull, reason: name);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });

  for (final scenario in <(String, Size)>[
    ('900x560@2x', const Size(900, 560)),
    ('1180x760@2x', const Size(1180, 760)),
  ]) {
    testWidgets(
      '${scenario.$1} keeps the handle reachable and the detail at least 480 without overflow',
      (tester) async {
        final c = _ResizeController();
        addTearDown(c.dispose);
        await _pumpShell(tester, c, size: scenario.$2, scale: 2);
        expect(tester.takeException(), isNull);
        expect(
          tester.getSize(find.byKey(const ValueKey('workbench-header'))).height,
          68,
        );
        final handle = find.byKey(_handleKey);
        expect(handle, findsOneWidget);
        expect(handle.hitTestable(), findsOneWidget);
        expect(
          tester.getSize(handle).width,
          AppLayout.listPaneHandleWidth,
        );
        expect(_listWidth(tester), AppLayout.listWidth);
        expect(
          _detailWidth(tester),
          greaterThanOrEqualTo(AppLayout.detailMinWidth),
        );
        await tester.tap(handle);
        await tester.pump();
        final ring = find.ancestor(
          of: handle,
          matching: find.byType(AppFocusRing),
        );
        expect(tester.widget<AppFocusRing>(ring).focused, isTrue);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('320x740@2x keeps the single column without a handle or overflow', (
    tester,
  ) async {
    final c = _ResizeController();
    addTearDown(c.dispose);
    await _pumpShell(tester, c, size: const Size(320, 740), scale: 2);
    expect(find.byKey(_handleKey), findsNothing);
    expect(find.byKey(_dividerKey), findsNothing);
    expect(find.byKey(_listPaneKey), findsNothing);
    expect(
      tester.getSize(find.byKey(const ValueKey('workbench-header'))).height,
      68,
    );
    expect(tester.takeException(), isNull);
  });
}
