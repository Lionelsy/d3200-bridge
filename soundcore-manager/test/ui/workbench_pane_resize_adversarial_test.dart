// Adversarial cases for the resizable workbench pane and its breakpoints.
//
// The standard suite exercises each rule in isolation. This file drives the
// timings and inputs a naive implementation gets wrong: rapid window width
// jumps across the 900 and 1120 boundaries, drags interrupted by the handle
// disappearing, back-to-back drags whose writes overlap, sub-slop pointer
// jitter, keyboard auto-repeat bursts arriving before a frame, mixed pointer
// and keyboard edits, repeated semantics adjustments, hostile persisted
// widths, unmounting before the async load resolves, and a 150 ms controller
// notification storm while a drag is active.

import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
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
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/settings_surface_isolation.dart';
import '../support/settings_write_settle.dart';

const _listPaneKey = ValueKey('workbench-list-pane');
const _detailPaneKey = ValueKey('workbench-detail-pane');
const _handleKey = ValueKey('workbench-pane-handle');
const _dividerKey = ValueKey('workbench-pane-divider');
const _searchKey = ValueKey('local-recording-search');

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

class _AdversarialController extends RecorderController {
  _AdversarialController()
    : super(
        loadPersistedState: false,
        persistedDeviceLoader: () async =>
            (bound: false, device: null, info: null),
      );

  // AppShell mounts SettingsScreen offstage in its IndexedStack, so the ASR
  // section starts `loadAsrSettings`/`loadAsrProfiles` at pump time. The real
  // loaders await disk IO and `loadAsrProfiles` then calls `notifyListeners()`;
  // under slow IO that unrelated boot notification can land while this test is
  // settling settings writes, breaking the exact notification counts below.
  // Keep the mount-time load deterministic and silent.
  @override
  Future<AsrSettings> loadAsrSettings() async => const AsrSettings();

  @override
  Future<AsrProfilesDocument> loadAsrProfiles() async {
    asrProfilesLoaded = true;
    return AsrProfilesDocument.empty;
  }

  // The startup section also fires a mount-time platform read that notifies
  // twice asynchronously; this test only counts the notifications it sends.
  @override
  Future<void> refreshLoginItemStatus() async {}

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
  _AdversarialController controller, {
  required Size size,
  double scale = 1,
  Key? shellKey,
  bool settle = true,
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
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);
  setUpAll(() async {
    _root = await installAppTestRoot('anker_workbench_pane_adversarial_');
    _settingsFile = _root.settingsFile;
  });
  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });
  setUp(() async {
    await _deleteSettingsArtifacts();
  });

  testWidgets(
    'window width jumps switch navigation and pane geometry exactly at 900 and 1120',
    (tester) async {
      final c = _AdversarialController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(1180, 760));

      expect(find.byKey(_handleKey), findsOneWidget);
      expect(_listWidth(tester), AppLayout.listWidth);
      expect(_detailWidth(tester), closeTo(652, 0.5));
      final filesState = tester.state(find.byType(FilesBody));

      Future<void> resizeTo(double width) async {
        tester.view.physicalSize = Size(width, 760);
        await tester.pump();
      }

      // 1119 is still the 64 pt rail; the detail pane is 1119 - 64 - 320 - 8.
      await resizeTo(1119);
      expect(find.byKey(const ValueKey('app-navigation-rail')), findsOneWidget);
      expect(find.byKey(_handleKey), findsOneWidget);
      expect(_listWidth(tester), AppLayout.listWidth);
      expect(_detailWidth(tester), closeTo(727, 0.5));
      expect(tester.state(find.byType(FilesBody)), same(filesState));

      // 1120 switches to the 200 pt sidebar; 1120 - 200 - 320 - 8 = 592.
      await resizeTo(1120);
      expect(find.byKey(const ValueKey('app-sidebar')), findsOneWidget);
      expect(_listWidth(tester), AppLayout.listWidth);
      expect(_detailWidth(tester), closeTo(592, 0.5));
      expect(tester.state(find.byType(FilesBody)), same(filesState));

      // 900 is the last three-pane width: 900 - 64 - 320 - 8 = 508.
      await resizeTo(900);
      expect(find.byKey(const ValueKey('app-navigation-rail')), findsOneWidget);
      expect(find.byKey(_handleKey), findsOneWidget);
      expect(_detailWidth(tester), closeTo(508, 0.5));

      // 899.9 drops to the single column with no handle or panes.
      await resizeTo(899.9);
      expect(find.byKey(_handleKey), findsNothing);
      expect(find.byKey(_dividerKey), findsNothing);
      expect(find.byKey(_listPaneKey), findsNothing);
      expect(find.byKey(_detailPaneKey), findsNothing);
      final title = find.descendant(
        of: find.byKey(const ValueKey('workbench-header')),
        matching: find.text('录音库'),
      );
      expect(tester.getTopLeft(title).dx, AppSpacing.lg);
      expect(tester.state(find.byType(FilesBody)), same(filesState));

      // Flicker across the boundary: the same FilesBody state survives.
      await resizeTo(900);
      expect(find.byKey(_handleKey), findsOneWidget);
      expect(_detailWidth(tester), closeTo(508, 0.5));
      await resizeTo(899);
      expect(find.byKey(_handleKey), findsNothing);
      await resizeTo(1180);
      expect(find.byKey(_handleKey), findsOneWidget);
      expect(_listWidth(tester), AppLayout.listWidth);
      expect(_detailWidth(tester), closeTo(652, 0.5));
      expect(tester.state(find.byType(FilesBody)), same(filesState));

      await tester.pump();
      expect(
        (await _readSettings(tester))['listPaneWidth'],
        isNull,
        reason: 'window resizes must not write the pane preference',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'rapid breakpoint resizes keep the saved width preference while clamping the render',
    (tester) async {
      await _writeSettings(tester, <String, Object?>{
        'listPaneWidth': 400,
        'audioProfile': 'far',
      });
      final c = _AdversarialController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(1180, 760));
      await _waitUntil(
        tester,
        () => (_listWidth(tester) - 400).abs() < 0.5,
        reason: 'saved 400 pane width restored',
      );
      expect(_detailWidth(tester), closeTo(572, 0.5));

      await tester.enterText(find.byKey(_searchKey), '会议');
      await tester.pump();
      final filesState = tester.state(find.byType(FilesBody));

      Future<void> resizeTo(double width) async {
        tester.view.physicalSize = Size(width, 760);
        await tester.pump();
      }

      // 900 rail clamps 400 to 348 and shows the 480 detail floor.
      await resizeTo(900);
      expect(_listWidth(tester), closeTo(348, 0.5));
      expect(_detailWidth(tester), closeTo(480, 0.5));
      expect(tester.state(find.byType(FilesBody)), same(filesState));

      // 1119 rail has room for the full 400 again: 1055 - 400 - 8 = 647.
      await resizeTo(1119);
      expect(_listWidth(tester), closeTo(400, 0.5));
      expect(_detailWidth(tester), closeTo(647, 0.5));

      // 1120 sidebar has 920 available: 920 - 400 - 8 = 512.
      await resizeTo(1120);
      expect(_listWidth(tester), closeTo(400, 0.5));
      expect(_detailWidth(tester), closeTo(512, 0.5));

      await resizeTo(760);
      expect(find.byKey(_handleKey), findsNothing);
      expect(find.byKey(_listPaneKey), findsNothing);
      expect(tester.state(find.byType(FilesBody)), same(filesState));

      await resizeTo(1180);
      expect(_listWidth(tester), closeTo(400, 0.5));
      expect(_detailWidth(tester), closeTo(572, 0.5));
      expect(tester.state(find.byType(FilesBody)), same(filesState));
      expect(
        tester.widget<TextField>(find.byKey(_searchKey)).controller!.text,
        '会议',
      );

      await tester.pump();
      final saved = await _readSettings(tester);
      expect(saved['listPaneWidth'], 400);
      expect(saved['audioProfile'], 'far');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a drag interrupted by dropping below 900 releases cleanly and still responds later',
    (tester) async {
      final c = _AdversarialController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(1180, 760));

      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(_handleKey)),
      );
      await gesture.moveBy(const Offset(40, 0));
      await tester.pump();
      expect(_listWidth(tester), closeTo(360, 0.5));
      expect(_detailWidth(tester), closeTo(612, 0.5));

      // The handle is removed while the pointer is still down.
      tester.view.physicalSize = const Size(899, 760);
      await tester.pump();
      expect(find.byKey(_handleKey), findsNothing);
      expect(find.byKey(_listPaneKey), findsNothing);
      await gesture.cancel();
      await tester.pump();
      expect(tester.takeException(), isNull);

      tester.view.physicalSize = const Size(1180, 760);
      await tester.pumpAndSettle();
      expect(find.byKey(_handleKey), findsOneWidget);
      final widthAfterReturn = _listWidth(tester);
      expect(
        widthAfterReturn,
        inInclusiveRange(
          AppLayout.listPaneMinWidth,
          AppLayout.listPaneMaxWidth,
        ),
      );
      expect(
        _detailWidth(tester),
        closeTo(980 - widthAfterReturn - AppLayout.listPaneHandleWidth, 0.5),
      );

      try {
        await tester.drag(find.byKey(_handleKey), const Offset(-20, 0));
        await tester.pump();
        final expected = (widthAfterReturn - 20)
            .clamp(AppLayout.listPaneMinWidth, AppLayout.listPaneMaxWidth)
            .toDouble();
        expect(_listWidth(tester), closeTo(expected, 0.5));
        await settleSettingsWrites(tester);
        await tester.pump();
        expect((await _readSettings(tester))['listPaneWidth'], expected);
        expect(tester.takeException(), isNull);
      } finally {
        await settleAndReanchorSettingsWrites(tester);
      }
    },
  );

  testWidgets('back-to-back drags settle the disk on the last released width', (
    tester,
  ) async {
    final c = _AdversarialController();
    addTearDown(c.dispose);
    await _pumpShell(tester, c, size: const Size(1180, 760));
    try {
      final handle = find.byKey(_handleKey);
      await tester.drag(handle, const Offset(120, 0));
      await tester.pump();
      expect(_listWidth(tester), closeTo(AppLayout.listPaneMaxWidth, 0.5));

      await tester.drag(handle, const Offset(-50, 0));
      await tester.pump();
      expect(_listWidth(tester), closeTo(390, 0.5));

      await tester.drag(handle, const Offset(20, 0));
      await tester.pump();
      expect(_listWidth(tester), closeTo(410, 0.5));
      expect(_detailWidth(tester), closeTo(562, 0.5));

      await settleSettingsWrites(tester);
      await tester.pump();
      expect((await _readSettings(tester))['listPaneWidth'], 410);
      expect(tester.takeException(), isNull);
    } finally {
      await settleAndReanchorSettingsWrites(tester);
    }
  });

  testWidgets(
    'a 150 ms notification storm during a drag keeps the gesture and defers the write',
    (tester) async {
      const alphaPath = '/tmp/1783917051_会议 Alpha.wav';
      const betaPath = '/tmp/1783917052_会议 Beta.wav';
      final c = _AdversarialController()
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
      c.notifyListeners();
      await _pumpShell(tester, c, size: const Size(1180, 760));
      await tester.enterText(find.byKey(_searchKey), '会议');
      await tester.pump();
      final filesState = tester.state(find.byType(FilesBody));

      var notifies = 0;
      void listener() => notifies++;
      c.addListener(listener);
      addTearDown(() => c.removeListener(listener));

      try {
        final gesture = await tester.startGesture(
          tester.getCenter(find.byKey(_handleKey)),
        );
        await gesture.moveBy(const Offset(30, 0));
        await tester.pump();
        expect(_listWidth(tester), closeTo(350, 0.5));
        expect(_detailWidth(tester), closeTo(622, 0.5));

        for (var i = 0; i < 10; i++) {
          c.notifyListeners();
          await tester.pump(const Duration(milliseconds: 150));
          expect(_listWidth(tester), closeTo(350, 0.5));
          expect(_detailWidth(tester), closeTo(622, 0.5));
          expect(tester.state(find.byType(FilesBody)), same(filesState));
        }
        expect((await _readSettings(tester))['listPaneWidth'], isNull);

        await gesture.moveBy(const Offset(25, 0));
        await tester.pump();
        expect(_listWidth(tester), closeTo(375, 0.5));
        expect(_detailWidth(tester), closeTo(597, 0.5));
        expect((await _readSettings(tester))['listPaneWidth'], isNull);

        await gesture.up();
        await tester.pump();
        expect(_listWidth(tester), closeTo(375, 0.5));
        expect(notifies, 10);
        await settleSettingsWrites(tester);
        await tester.pump();
        expect((await _readSettings(tester))['listPaneWidth'], 375);

        c.notifyListeners();
        await tester.pump();
        expect(notifies, 11);
        expect(
          tester.widget<TextField>(find.byKey(_searchKey)).controller!.text,
          '会议',
        );
        expect(tester.state(find.byType(FilesBody)), same(filesState));
        expect(tester.takeException(), isNull);
      } finally {
        await settleAndReanchorSettingsWrites(tester);
      }
    },
  );

  testWidgets(
    'sub-slop jitter and vertical drags do not change or persist the width',
    (tester) async {
      final c = _AdversarialController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(1180, 760));
      try {
        final handle = find.byKey(_handleKey);
        await tester.drag(handle, const Offset(12, 0));
        await tester.pump();
        expect(_listWidth(tester), AppLayout.listWidth);

        await tester.drag(handle, const Offset(0, 60));
        await tester.pump();
        expect(_listWidth(tester), AppLayout.listWidth);

        await tester.drag(handle, const Offset(-10, 10));
        await tester.pump();
        expect(_listWidth(tester), AppLayout.listWidth);

        await settleSettingsWrites(tester);
        await tester.pump();
        expect((await _readSettings(tester))['listPaneWidth'], isNull);

        // The handle still answers a real horizontal drag afterwards.
        await tester.drag(handle, const Offset(30, 0));
        await tester.pump();
        expect(_listWidth(tester), closeTo(350, 0.5));
        await settleSettingsWrites(tester);
        await tester.pump();
        expect((await _readSettings(tester))['listPaneWidth'], 350);
        expect(tester.takeException(), isNull);
      } finally {
        await settleAndReanchorSettingsWrites(tester);
      }
    },
  );

  testWidgets(
    'keyboard auto-repeat bursts apply every press and clamp before the next frame',
    (tester) async {
      final c = _AdversarialController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(1180, 760));
      try {
        await tester.tap(find.byKey(_handleKey));
        await tester.pump();

        // Two key presses land before any rebuild of the handle.
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(_listWidth(tester), closeTo(336, 0.5));

        // Thirteen more presses reach 440, the rest clamp.
        for (var i = 0; i < 15; i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        }
        await tester.pump();
        expect(_listWidth(tester), closeTo(AppLayout.listPaneMaxWidth, 0.5));
        expect(_detailWidth(tester), closeTo(532, 0.5));

        // Eighteen left presses reach 296, clamped to the 300 minimum.
        for (var i = 0; i < 18; i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        }
        await tester.pump();
        expect(_listWidth(tester), closeTo(AppLayout.listPaneMinWidth, 0.5));
        expect(_detailWidth(tester), closeTo(672, 0.5));

        await settleSettingsWrites(tester);
        await tester.pump();
        expect((await _readSettings(tester))['listPaneWidth'], 300);
        expect(tester.takeException(), isNull);
      } finally {
        await settleAndReanchorSettingsWrites(tester);
      }
    },
  );

  testWidgets(
    'pointer drags and keyboard steps share the live width and lose focus cleanly',
    (tester) async {
      final c = _AdversarialController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(1180, 760));
      try {
        final handle = find.byKey(_handleKey);
        await tester.tap(handle);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(_listWidth(tester), closeTo(328, 0.5));

        final gesture = await tester.startGesture(tester.getCenter(handle));
        await gesture.moveBy(const Offset(22, 0));
        await tester.pump();
        expect(_listWidth(tester), closeTo(350, 0.5));
        await gesture.up();
        await tester.pump();

        // Focus stays on the handle after the drag; the next arrow steps from 350.
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pump();
        expect(_listWidth(tester), closeTo(342, 0.5));

        // Moving focus to the library search field disables the pane arrows.
        await tester.tap(find.byKey(_searchKey));
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(_listWidth(tester), closeTo(342, 0.5));

        await settleSettingsWrites(tester);
        await tester.pump();
        expect((await _readSettings(tester))['listPaneWidth'], 342);
        expect(tester.takeException(), isNull);
      } finally {
        await settleAndReanchorSettingsWrites(tester);
      }
    },
  );

  testWidgets(
    'repeated semantics adjustments step and clamp even when invoked before a frame',
    (tester) async {
      final semanticsHandle = tester.ensureSemantics();
      final c = _AdversarialController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(1180, 760));
      try {
        Finder sliderSemantics() => find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.slider == true,
        );
        expect(sliderSemantics(), findsOneWidget);
        SemanticsProperties props() =>
            tester.widget<Semantics>(sliderSemantics()).properties;

        final firstIncrease = props().onIncrease!;
        firstIncrease();
        firstIncrease();
        await tester.pump();
        expect(_listWidth(tester), closeTo(336, 0.5));
        expect(props().value, '336');

        for (var i = 0; i < 13; i++) {
          props().onIncrease!.call();
          await tester.pump();
        }
        expect(_listWidth(tester), closeTo(AppLayout.listPaneMaxWidth, 0.5));
        expect(props().value, '440');
        expect(props().increasedValue, '440');
        expect(props().decreasedValue, '432');

        final firstDecrease = props().onDecrease!;
        firstDecrease();
        firstDecrease();
        await tester.pump();
        expect(_listWidth(tester), closeTo(424, 0.5));
        expect(props().value, '424');

        for (var i = 0; i < 16; i++) {
          props().onDecrease!.call();
          await tester.pump();
        }
        expect(_listWidth(tester), closeTo(AppLayout.listPaneMinWidth, 0.5));
        expect(props().value, '300');
        expect(props().decreasedValue, '300');
        expect(props().increasedValue, '308');

        await settleSettingsWrites(tester);
        await tester.pump();
        expect((await _readSettings(tester))['listPaneWidth'], 300);
        expect(tester.takeException(), isNull);
      } finally {
        semanticsHandle.dispose();
        await settleAndReanchorSettingsWrites(tester);
      }
    },
  );

  testWidgets('hostile saved widths fall back to 320 or clamp into 300-440', (
    tester,
  ) async {
    final cases = <(String, Map<String, Object?>, double)>[
      ('zero is rejected', <String, Object?>{'listPaneWidth': 0}, 320),
      ('boolean is rejected', <String, Object?>{'listPaneWidth': true}, 320),
      (
        'list is rejected',
        <String, Object?>{
          'listPaneWidth': <Object?>[],
        },
        320,
      ),
      ('null is rejected', <String, Object?>{'listPaneWidth': null}, 320),
      ('tiny positive clamps to 300', <String, Object?>{
        'listPaneWidth': 1e-9,
      }, 300),
      ('huge finite clamps to 440', <String, Object?>{
        'listPaneWidth': 1e308,
      }, 440),
      ('lower boundary stays 300', <String, Object?>{
        'listPaneWidth': 300,
      }, 300),
      ('upper boundary stays 440', <String, Object?>{
        'listPaneWidth': 440,
      }, 440),
      ('fractional in range is kept', <String, Object?>{
        'listPaneWidth': 300.5,
      }, 300.5),
    ];

    for (var i = 0; i < cases.length; i++) {
      final (name, json, expected) = cases[i];
      await tester.runAsync(_deleteSettingsArtifacts);
      await _writeSettings(tester, json);
      final c = _AdversarialController();
      addTearDown(c.dispose);
      await _pumpShell(
        tester,
        c,
        size: const Size(1180, 760),
        shellKey: ValueKey('hostile-$i'),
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
      expect(
        _detailWidth(tester),
        closeTo(980 - expected - AppLayout.listPaneHandleWidth, 0.5),
        reason: name,
      );
      final saved = await _readSettings(tester);
      expect(saved['listPaneWidth'], json['listPaneWidth'], reason: name);
      expect(tester.takeException(), isNull, reason: name);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });

  testWidgets(
    'unmounting before the saved width load completes leaves no late error or write',
    (tester) async {
      await _writeSettings(tester, <String, Object?>{
        'listPaneWidth': 420,
        'audioProfile': 'close',
      });
      final c = _AdversarialController();
      addTearDown(c.dispose);
      await _pumpShell(
        tester,
        c,
        size: const Size(1180, 760),
        settle: false,
      );
      // Unmount before the real file I/O can finish.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await _settleIo(tester);

      expect(tester.takeException(), isNull);
      final saved = await _readSettings(tester);
      expect(saved['listPaneWidth'], 420);
      expect(saved['audioProfile'], 'close');
    },
  );

  for (final scenario in <(String, Size, double)>[
    ('900x560@2x', const Size(900, 560), 348),
    ('1180x760@2x', const Size(1180, 760), 440),
  ]) {
    testWidgets(
      '${scenario.$1} restores a wide saved pane, accepts keyboard and drag edits without overflow',
      (tester) async {
        await _writeSettings(tester, <String, Object?>{'listPaneWidth': 440});
        final c = _AdversarialController();
        addTearDown(c.dispose);
        await _pumpShell(tester, c, size: scenario.$2, scale: 2);
        await _waitUntil(
          tester,
          () => (_listWidth(tester) - scenario.$3).abs() < 0.5,
          reason: 'saved 440 clamped for ${scenario.$1}',
        );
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

        try {
          await tester.tap(handle);
          await tester.pump();
          final ring = find.ancestor(
            of: handle,
            matching: find.byType(AppFocusRing),
          );
          expect(tester.widget<AppFocusRing>(ring).focused, isTrue);

          await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
          await tester.pump();
          final afterKey = scenario.$3 - AppSpacing.sm;
          expect(_listWidth(tester), closeTo(afterKey, 0.5));
          expect(
            _detailWidth(tester),
            closeTo(
              scenario.$2.width -
                  (scenario.$2.width >= 1120 ? 200 : 64) -
                  afterKey -
                  AppLayout.listPaneHandleWidth,
              0.5,
            ),
          );

          await tester.drag(handle, const Offset(-60, 0));
          await tester.pump();
          final afterDrag = (afterKey - 60)
              .clamp(AppLayout.listPaneMinWidth, AppLayout.listPaneMaxWidth)
              .toDouble();
          expect(_listWidth(tester), closeTo(afterDrag, 0.5));
          expect(tester.takeException(), isNull);

          await settleSettingsWrites(tester);
          await tester.pump();
          expect((await _readSettings(tester))['listPaneWidth'], afterDrag);
        } finally {
          await settleAndReanchorSettingsWrites(tester);
        }
      },
    );
  }

  testWidgets(
    '1024x760@2x keeps the rail items full width, four points apart and unclipped',
    (tester) async {
      final c = _AdversarialController();
      addTearDown(c.dispose);
      await _pumpShell(tester, c, size: const Size(1024, 760), scale: 2);

      final rail = find.byKey(const ValueKey('app-navigation-rail'));
      expect(rail, findsOneWidget);
      expect(tester.getSize(rail).width, AppLayout.railWidth);
      final home = tester.getRect(find.byKey(const ValueKey('nav-home')));
      final device = tester.getRect(find.byKey(const ValueKey('nav-device')));
      final settings = tester.getRect(
        find.byKey(const ValueKey('nav-settings')),
      );
      for (final rect in <Rect>[home, device, settings]) {
        expect(rect.left, 0);
        expect(rect.width, AppLayout.railWidth);
        expect(rect.height, greaterThanOrEqualTo(56));
      }
      expect(device.top - home.bottom, AppSpacing.xs);
      expect(settings.top - device.bottom, AppSpacing.xs);
      for (final label in const ['首页', '设备', '设置']) {
        final finder = find.descendant(of: rail, matching: find.text(label));
        expect(finder, findsOneWidget);
        final paragraph = tester.renderObject<RenderParagraph>(finder);
        expect(paragraph.didExceedMaxLines, isFalse);
      }
      final record = find.byKey(const ValueKey('rail-record-control'));
      expect(tester.getSize(record), const Size.square(36));
      expect(
        tester.getBottomLeft(record).dy,
        closeTo(760 - AppSpacing.lg, 0.5),
      );
      expect(tester.takeException(), isNull);
    },
  );
}
