// A width-clamped workbench split must not overwrite the saved list pane
// preference with the layout-clamped value. At a 900 pt window the rail takes
// 64 pt and the detail pane keeps a 480 pt floor, so an 836 pt split row can
// show at most 348 pt of list pane. A saved preference of 440 renders as 348;
// arrow-key steps further into the clamp, dragging into it, dragging away and
// back to it, and semantic increases must leave the preference at 440 so
// widening the window restores 440.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/home/workbench_split.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/settings_surface_isolation.dart';

const _listKey = ValueKey('confirm-list-pane');
const _detailKey = ValueKey('confirm-detail-pane');
const _handleKey = ValueKey('workbench-pane-handle');
const _shellListKey = ValueKey('workbench-list-pane');
const _shellDetailKey = ValueKey('workbench-detail-pane');

late AppTestRoot _root;
late File _settingsFile;

double _listWidth(WidgetTester tester, [Key key = _listKey]) =>
    tester.getSize(find.byKey(key)).width;

double _detailWidth(WidgetTester tester, [Key key = _detailKey]) =>
    tester.getSize(find.byKey(key)).width;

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
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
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

class _SplitHarness extends StatelessWidget {
  const _SplitHarness({
    required this.width,
    required this.rowWidth,
    required this.committed,
  });

  final ValueNotifier<double> width;
  final ValueNotifier<double> rowWidth;
  final List<double> committed;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: ValueListenableBuilder<double>(
            valueListenable: rowWidth,
            builder: (context, available, _) => SizedBox(
              width: available,
              height: 400,
              child: WorkbenchSplit(
                width: width,
                onWidthCommitted: committed.add,
                listPane: Container(
                  key: _listKey,
                  color: const Color(0xFF101010),
                ),
                detailPane: Container(
                  key: _detailKey,
                  color: const Color(0xFF202020),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

void _useLargeSurface(WidgetTester tester) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = const Size(1400, 900);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

class _ResizeController extends RecorderController {
  _ResizeController()
    : super(
        loadPersistedState: false,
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);
  setUpAll(() async {
    _root = await installAppTestRoot('anker_workbench_pane_clamp_');
    _settingsFile = _root.settingsFile;
  });
  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });
  setUp(() async {
    await _deleteSettingsArtifacts();
  });

  group('WorkbenchSplit at the 900 rail clamp (836 pt row, max 348)', () {
    testWidgets(
      'an arrow-right step into the clamp keeps the saved 440 preference',
      (tester) async {
        _useLargeSurface(tester);
        final width = ValueNotifier<double>(440);
        final rowWidth = ValueNotifier<double>(836);
        addTearDown(width.dispose);
        addTearDown(rowWidth.dispose);
        final committed = <double>[];

        await tester.pumpWidget(
          _SplitHarness(width: width, rowWidth: rowWidth, committed: committed),
        );
        expect(_listWidth(tester), closeTo(348, 0.5));
        expect(_detailWidth(tester), closeTo(AppLayout.detailMinWidth, 0.5));

        await tester.tap(find.byKey(_handleKey));
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();

        expect(committed, isEmpty);
        expect(_listWidth(tester), closeTo(348, 0.5));
        expect(
          width.value,
          440,
          reason:
              'a clamped no-op arrow step must not overwrite the saved preference',
        );

        rowWidth.value = 980;
        await tester.pump();
        expect(
          _listWidth(tester),
          closeTo(440, 0.5),
          reason: 'widening the row must restore the saved 440 preference',
        );
      },
    );

    testWidgets(
      'dragging further into the clamp keeps the saved 440 preference',
      (tester) async {
        _useLargeSurface(tester);
        final width = ValueNotifier<double>(440);
        final rowWidth = ValueNotifier<double>(836);
        addTearDown(width.dispose);
        addTearDown(rowWidth.dispose);
        final committed = <double>[];

        await tester.pumpWidget(
          _SplitHarness(width: width, rowWidth: rowWidth, committed: committed),
        );
        expect(_listWidth(tester), closeTo(348, 0.5));

        final gesture = await tester.startGesture(
          tester.getCenter(find.byKey(_handleKey)),
        );
        await gesture.moveBy(const Offset(30, 0));
        await tester.pump();
        expect(_listWidth(tester), closeTo(348, 0.5));
        await gesture.up();
        await tester.pump();

        expect(committed, isEmpty);
        expect(
          width.value,
          440,
          reason:
              'a drag that never leaves the clamped boundary must not rewrite '
              'the saved preference',
        );

        rowWidth.value = 980;
        await tester.pump();
        expect(
          _listWidth(tester),
          closeTo(440, 0.5),
          reason: 'widening the row must restore the saved 440 preference',
        );
      },
    );

    testWidgets(
      'dragging away from the clamp and back to its boundary keeps the saved 440 preference',
      (tester) async {
        _useLargeSurface(tester);
        final width = ValueNotifier<double>(440);
        final rowWidth = ValueNotifier<double>(836);
        addTearDown(width.dispose);
        addTearDown(rowWidth.dispose);
        final committed = <double>[];

        await tester.pumpWidget(
          _SplitHarness(width: width, rowWidth: rowWidth, committed: committed),
        );
        expect(_listWidth(tester), closeTo(348, 0.5));

        final gesture = await tester.startGesture(
          tester.getCenter(find.byKey(_handleKey)),
        );
        await gesture.moveBy(const Offset(-30, 0));
        await tester.pump();
        expect(_listWidth(tester), lessThan(348));
        await gesture.moveBy(const Offset(30, 0));
        await tester.pump();
        expect(_listWidth(tester), closeTo(348, 0.5));
        await gesture.up();
        await tester.pump();

        expect(committed, isEmpty);
        expect(
          width.value,
          440,
          reason:
              'returning to the clamped start on release must not rewrite the '
              'saved preference',
        );

        rowWidth.value = 980;
        await tester.pump();
        expect(
          _listWidth(tester),
          closeTo(440, 0.5),
          reason: 'widening the row must restore the saved 440 preference',
        );
      },
    );

    testWidgets(
      'a semantics increase on the clamped boundary keeps the saved 440 preference',
      (tester) async {
        _useLargeSurface(tester);
        final semantics = tester.ensureSemantics();
        final width = ValueNotifier<double>(440);
        final rowWidth = ValueNotifier<double>(836);
        addTearDown(width.dispose);
        addTearDown(rowWidth.dispose);
        final committed = <double>[];

        try {
          await tester.pumpWidget(
            _SplitHarness(
              width: width,
              rowWidth: rowWidth,
              committed: committed,
            ),
          );
          expect(_listWidth(tester), closeTo(348, 0.5));

          final slider = tester.widget<Semantics>(
            find.byWidgetPredicate(
              (w) => w is Semantics && w.properties.slider == true,
            ),
          );
          slider.properties.onIncrease!();
          await tester.pump();

          expect(committed, isEmpty);
          expect(
            width.value,
            440,
            reason:
                'a clamped semantic increase must not overwrite the saved preference',
          );

          rowWidth.value = 980;
          await tester.pump();
          expect(
            _listWidth(tester),
            closeTo(440, 0.5),
            reason: 'widening the row must restore the saved 440 preference',
          );
        } finally {
          semantics.dispose();
        }
      },
    );
  });

  group('AppShell at 900 with saved listPaneWidth 440', () {
    Future<_ResizeController> pumpShell(WidgetTester tester) async {
      tester.view.physicalSize = const Size(900, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final c = _ResizeController();
      addTearDown(c.dispose);
      await tester.pumpWidget(
        ChangeNotifierProvider<RecorderController>.value(
          value: c,
          child: MaterialApp(
            theme: AppTheme.light,
            home: const AppShell(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _waitUntil(
        tester,
        () => (_listWidth(tester, _shellListKey) - 348).abs() < 0.5,
        reason: 'saved 440 preference clamped to the 900 rail maximum',
      );
      return c;
    }

    testWidgets(
      'arrow-right at 900 keeps the saved 440 preference and restores it at 1180',
      (tester) async {
        await _writeSettings(tester, <String, Object?>{'listPaneWidth': 440});
        await pumpShell(tester);

        expect(_detailWidth(tester, _shellDetailKey), closeTo(480, 0.5));
        expect((await _readSettings(tester))['listPaneWidth'], 440);

        await tester.tap(find.byKey(_handleKey));
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();

        expect(_listWidth(tester, _shellListKey), closeTo(348, 0.5));
        expect(
          (await _readSettings(tester))['listPaneWidth'],
          440,
          reason: 'the settings file must not be rewritten by a clamped no-op',
        );

        tester.view.physicalSize = const Size(1180, 760);
        await tester.pumpAndSettle();
        expect(
          _listWidth(tester, _shellListKey),
          closeTo(440, 0.5),
          reason:
              'widening back to the 1180 sidebar must restore the saved 440 '
              'preference, not stay stuck at the 900 clamp value',
        );
        expect(_detailWidth(tester, _shellDetailKey), closeTo(532, 0.5));
        expect(
          (await _readSettings(tester))['listPaneWidth'],
          440,
          reason: 'the saved preference must stay 440 on disk',
        );
      },
    );

    testWidgets(
      'dragging into the 900 clamp keeps the saved 440 preference and restores it at 1180',
      (tester) async {
        await _writeSettings(tester, <String, Object?>{'listPaneWidth': 440});
        await pumpShell(tester);

        final gesture = await tester.startGesture(
          tester.getCenter(find.byKey(_handleKey)),
        );
        await gesture.moveBy(const Offset(30, 0));
        await tester.pump();
        expect(_listWidth(tester, _shellListKey), closeTo(348, 0.5));
        await gesture.up();
        await tester.pump();

        expect(
          (await _readSettings(tester))['listPaneWidth'],
          440,
          reason: 'the settings file must not be rewritten by a clamped drag',
        );

        tester.view.physicalSize = const Size(1180, 760);
        await tester.pumpAndSettle();
        expect(
          _listWidth(tester, _shellListKey),
          closeTo(440, 0.5),
          reason:
              'widening back to the 1180 sidebar must restore the saved 440 '
              'preference, not stay stuck at the 900 clamp value',
        );
        expect(_detailWidth(tester, _shellDetailKey), closeTo(532, 0.5));
        expect((await _readSettings(tester))['listPaneWidth'], 440);
      },
    );
  });
}
