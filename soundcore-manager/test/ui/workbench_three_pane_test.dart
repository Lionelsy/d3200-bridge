import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/screens/home_screen.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/ui/widgets/inline_player.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import '../support/device_take_authority.dart';
import '../support/settings_surface_isolation.dart';

import 'app_icon_finder.dart';

/// Wide/medium Home is a real three-pane workbench; narrow keeps the
/// single column + route push.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  const newestPath = '/tmp/1783917052_newest.wav';
  const olderPath = '/tmp/1783917051_older.wav';
  const newestTitle = '最近会议';
  const olderTitle = '较早灵感';
  const listPane = ValueKey('workbench-list-pane');
  const detailPane = ValueKey('workbench-detail-pane');
  const detailEmpty = ValueKey('workbench-detail-empty');

  Future<void> pumpShell(
    WidgetTester tester,
    RecorderController controller, {
    required Size size,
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
            // The live hero's breathing dot repeats forever; reduced motion
            // keeps pumpAndSettle deterministic in layout tests.
            data: MediaQuery.of(
              context,
            ).copyWith(disableAnimations: true),
            child: child!,
          ),
          home: const AppShell(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder row(String path) => find.byKey(ValueKey('recording-row-$path'));

  Finder inDetail(String text) =>
      find.descendant(of: find.byKey(detailPane), matching: find.text(text));

  _ThreePaneController controller() {
    final c = _ThreePaneController()
      ..addLocal(
        fileId: 1783917052,
        path: newestPath,
        title: newestTitle,
        text: '最近会议的文字稿',
      )
      ..addLocal(
        fileId: 1783917051,
        path: olderPath,
        title: olderTitle,
        text: '较早灵感的文字稿',
      );
    addTearDown(c.dispose);
    return c;
  }

  for (final scenario in <(String, Size, String)>[
    ('1180x760', const Size(1180, 760), 'app-sidebar'),
    ('900x600', const Size(900, 600), 'app-navigation-rail'),
  ]) {
    testWidgets(
      '${scenario.$1} shows nav, the 320 list and the newest local detail',
      (tester) async {
        final c = controller();
        await pumpShell(tester, c, size: scenario.$2);

        expect(find.byKey(ValueKey(scenario.$3)), findsOneWidget);
        expect(find.byKey(listPane), findsOneWidget);
        expect(tester.getSize(find.byKey(listPane)).width, AppLayout.listWidth);
        expect(find.byKey(detailPane), findsOneWidget);
        expect(
          tester.getSize(find.byKey(detailPane)).width,
          greaterThanOrEqualTo(480),
        );
        expect(find.byKey(detailEmpty), findsNothing);
        expect(find.byType(RecordingDetailScreen), findsOneWidget);
        expect(inDetail(newestTitle), findsOneWidget);
        expect(inDetail(olderTitle), findsNothing);
        expect(
          find.descendant(
            of: find.byKey(detailPane),
            matching: find.byType(AppBar),
          ),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('the 320 pt list header keeps the dot-led status line', (
    tester,
  ) async {
    final c = controller();
    await pumpShell(tester, c, size: const Size(900, 600));

    final header = find.byKey(const ValueKey('workbench-header'));
    final pane = tester.getRect(find.byKey(listPane));
    expect(tester.getSize(header).width, AppLayout.listWidth);

    final title = find.descendant(of: header, matching: find.text('录音库'));
    final name = find.descendant(of: header, matching: find.text('未连接设备'));
    final subtitle = find.descendant(
      of: header,
      matching: find.text('点「扫描」查找 soundcore Work'),
    );
    expect(tester.getRect(name).left, greaterThan(tester.getRect(title).right));
    expect(
      tester.getRect(subtitle).left,
      closeTo(
        pane.left + AppSpacing.lg + AppLayout.statusDotBox + AppSpacing.sm,
        0.5,
      ),
    );
    expect(
      tester.getRect(subtitle).right,
      closeTo(pane.right - AppSpacing.lg, 0.5),
    );

    final dotTooltip = find.descendant(
      of: header,
      matching: find.byWidgetPredicate(
        (w) => w is Tooltip && w.message == '未连接',
      ),
    );
    expect(dotTooltip, findsOneWidget);
    final dot = find
        .descendant(of: dotTooltip, matching: find.byType(SizedBox))
        .first;
    expect(tester.getRect(dot).left, closeTo(pane.left + AppSpacing.lg, 0.5));
    expect(
      tester.getCenter(dot).dy,
      closeTo(tester.getCenter(subtitle).dy, 0.5),
    );

    // The secondary scan action is 32 pt tall and sits before the primary
    // record control; the record control keeps the pane's right edge.
    final scan = find.byKey(const ValueKey('workbench-scan'));
    expect(tester.getSize(scan).height, AppLayout.controlMd);
    expect(
      tester.getRect(scan).right,
      lessThan(
        tester
            .getRect(find.byKey(const ValueKey('workbench-record-control')))
            .left,
      ),
    );
    expect(
      tester
          .getRect(find.byKey(const ValueKey('workbench-record-control')))
          .right,
      closeTo(pane.right - AppSpacing.lg, 0.5),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a long local filename keeps the 62 pt row and a full tooltip', (
    tester,
  ) async {
    const path = '/tmp/1783917059_long.wav';
    const longTitle = '这是一个非常长的会议录音标题，用于检查列表行省略号与完整悬停提示';
    final c = _ThreePaneController()
      ..addLocal(fileId: 1783917059, path: path, title: longTitle);
    addTearDown(c.dispose);
    await pumpShell(tester, c, size: const Size(900, 600));

    final row = find.byKey(const ValueKey('recording-row-$path'));
    expect(row, findsOneWidget);
    // The one-line title never stretches the fixed 62 pt row.
    expect(tester.getSize(row).height, equals(62));
    final title = find.descendant(of: row, matching: find.text(longTitle));
    expect(
      tester.renderObject<RenderParagraph>(title).didExceedMaxLines,
      isTrue,
    );

    // The full name stays reachable from the hover tooltip, and the manual
    // trigger leaves the long-press selection gesture alone.
    final tooltip = find.ancestor(of: title, matching: find.byType(Tooltip));
    expect(tooltip, findsOneWidget);
    expect(tester.widget<Tooltip>(tooltip).message, longTitle);
    expect(
      tester.widget<Tooltip>(tooltip).triggerMode,
      TooltipTriggerMode.manual,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'row tap updates the embedded detail without a route or playback',
    (tester) async {
      final c = controller();
      await pumpShell(tester, c, size: const Size(1180, 760));
      expect(c.playingPath, isNull);

      await tester.tap(row(olderPath));
      await tester.pumpAndSettle();

      // Home stays mounted and the detail is still confined to the third pane.
      expect(find.byType(HomeScreen), findsOneWidget);
      expect(find.byKey(detailPane), findsOneWidget);
      expect(find.byType(RecordingDetailScreen), findsOneWidget);
      expect(inDetail(olderTitle), findsOneWidget);
      expect(inDetail(newestTitle), findsNothing);
      expect(c.playingPath, isNull);
      expect(row(newestPath), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('selection mode toggles checkboxes without changing the detail', (
    tester,
  ) async {
    final c = controller();
    await pumpShell(tester, c, size: const Size(1180, 760));

    await tester.longPress(row(newestPath));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsOneWidget,
    );

    final olderRow = row(olderPath);
    Checkbox checkbox() => tester.widget<Checkbox>(
      find.descendant(of: olderRow, matching: find.byType(Checkbox)),
    );
    expect(checkbox().value, isFalse);

    await tester.tap(olderRow);
    await tester.pumpAndSettle();
    expect(checkbox().value, isTrue);
    expect(inDetail(newestTitle), findsOneWidget);
    expect(inDetail(olderTitle), findsNothing);
    expect(c.playingPath, isNull);

    // The checkbox itself is a target, not only the row.
    await tester.tap(
      find.descendant(of: olderRow, matching: find.byType(Checkbox)),
    );
    await tester.pumpAndSettle();
    expect(checkbox().value, isFalse);
    expect(inDetail(newestTitle), findsOneWidget);
    expect(inDetail(olderTitle), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('rename relocates the selected detail by file id', (
    tester,
  ) async {
    final c = controller();
    await pumpShell(tester, c, size: const Size(1180, 760));
    await tester.tap(row(olderPath));
    await tester.pumpAndSettle();
    expect(inDetail(olderTitle), findsOneWidget);

    final renamed = await c.renameLocalExport(olderPath, '改名后');
    await tester.pumpAndSettle();

    expect(find.byKey(ValueKey('recording-row-$olderPath')), findsNothing);
    expect(find.byKey(ValueKey('recording-row-$renamed')), findsOneWidget);
    expect(inDetail(olderTitle), findsOneWidget);
    expect(inDetail(newestTitle), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'deleting the selected recording falls back to the newest local',
    (tester) async {
      final c = controller();
      await pumpShell(tester, c, size: const Size(1180, 760));
      await tester.tap(row(olderPath));
      await tester.pumpAndSettle();
      expect(inDetail(olderTitle), findsOneWidget);

      await c.deleteLocalExports({olderPath});
      await tester.pumpAndSettle();

      expect(find.byKey(ValueKey('recording-row-$olderPath')), findsNothing);
      expect(inDetail(newestTitle), findsOneWidget);
      expect(inDetail(olderTitle), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'empty local library shows the pane empty state, not a device fallback',
    (tester) async {
      // The device still lists an old recording; the pane must stay empty
      // rather than turn a device row into the default preview.
      final c = _ThreePaneController()
        ..files = [OfflineFileEntry(fileId: 1783917052, sizeBytes: 160)];
      addTearDown(c.dispose);
      await pumpShell(tester, c, size: const Size(1180, 760));

      expect(find.byKey(detailPane), findsOneWidget);
      expect(find.byKey(detailEmpty), findsOneWidget);
      expect(find.byType(RecordingDetailScreen), findsNothing);
      expect(find.text('下载录音'), findsNothing);
      // The empty pane states what will appear here and how to get there; a
      // 「选择一条录音」 instruction would be impossible to follow with no rows.
      final empty = find.byKey(detailEmpty);
      expect(
        find.descendant(of: empty, matching: find.text('暂无可预览的录音')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: empty,
          matching: find.text('用「开始录音」录制，或在「设备端」下载后，会在这里预览。'),
        ),
        findsOneWidget,
      );
      expect(find.text('选择一条录音查看详情'), findsNothing);
      // The list pane already owns the two real entries; this pane adds no
      // competing button.
      expect(
        find.descendant(
          of: empty,
          matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
        ),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('the list marks the recording the detail pane previews', (
    tester,
  ) async {
    final c = controller();
    await pumpShell(tester, c, size: const Size(1180, 760));

    FilesBody files() => tester.widget<FilesBody>(find.byType(FilesBody));
    // The default detail is the newest local recording; the list must know so
    // it can mark that row even before the user picks one.
    expect(files().highlightReference?.path, newestPath);
    expect(files().highlightReference?.fileId, 1783917052);

    await tester.tap(row(olderPath));
    await tester.pumpAndSettle();
    expect(inDetail(olderTitle), findsOneWidget);
    expect(files().highlightReference?.path, olderPath);
    expect(files().highlightReference?.fileId, 1783917051);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the single column passes no highlight reference', (
    tester,
  ) async {
    // Below the workbench breakpoint there is no detail pane, so no row is
    // "current".
    final c = controller();
    await pumpShell(tester, c, size: const Size(899, 600));

    expect(
      tester.widget<FilesBody>(find.byType(FilesBody)).highlightReference,
      isNull,
    );
    expect(tester.takeException(), isNull);
  });

  for (final size in [const Size(720, 560), const Size(899, 600)]) {
    testWidgets('${size.width.toInt()} keeps the single column and pushes', (
      tester,
    ) async {
      final c = controller();
      await pumpShell(tester, c, size: size);

      expect(find.byKey(listPane), findsNothing);
      expect(find.byKey(detailPane), findsNothing);
      await tester.tap(row(olderPath));
      await tester.pumpAndSettle();
      expect(find.byType(RecordingDetailScreen), findsOneWidget);
      expect(find.byKey(const ValueKey('bottom-navigation-bar')), findsNothing);

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('bottom-navigation-bar')),
        findsOneWidget,
      );
      expect(row(newestPath), findsOneWidget);
      expect(find.byType(HomeScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('wide live take renders inline and never pushes a route', (
    tester,
  ) async {
    final c = controller()..connected = true;
    await pumpShell(tester, c, size: const Size(1180, 760));

    c.startLive('live-wide', '实时文字');
    await tester.pumpAndSettle();

    expect(find.byType(HomeScreen), findsOneWidget);
    expect(find.byKey(detailPane), findsOneWidget);
    expect(find.byType(RecordingDetailScreen), findsOneWidget);
    expect(
      find.byKey(const ValueKey('recording-detail-session:live-wide')),
      findsOneWidget,
    );
    expect(inDetail('实时文字'), findsOneWidget);
    // One transport only: the embedded detail owns pause/stop, no dock bar.
    expect(find.byKey(const ValueKey('active-recording-bar')), findsNothing);
    expect(find.byKey(const ValueKey('pause-recording')), findsOneWidget);
    expect(find.byKey(const ValueKey('stop-recording')), findsOneWidget);
    expect(find.byKey(const ValueKey('compact-player')), findsNothing);
    // §6.5: the live pane uses the 174 pt hero in place of the idle 52 pt header.
    final hero = find.byKey(const ValueKey('recording-detail-live-hero'));
    expect(hero, findsOneWidget);
    expect(
      tester.getSize(hero).height,
      greaterThanOrEqualTo(AppLayout.liveHeroHeight),
    );
    expect(
      find.descendant(of: hero, matching: appIcon(AppGlyph.pause)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: hero, matching: appIcon(AppGlyph.stop)),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('recording-detail-pane-header')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('wide paused take keeps its only controls in the detail pane', (
    tester,
  ) async {
    final c = controller()..connected = true;
    await pumpShell(tester, c, size: const Size(1180, 760));

    c.startLive('live-paused-wide', '暂停中的文字');
    await tester.pumpAndSettle();
    c.pauseLiveTake();
    await tester.pumpAndSettle();

    expect(find.byKey(detailPane), findsOneWidget);
    expect(find.byType(RecordingDetailScreen), findsOneWidget);
    expect(find.byKey(const ValueKey('active-recording-bar')), findsNothing);
    expect(find.byKey(const ValueKey('resume-recording')), findsOneWidget);
    expect(find.byKey(const ValueKey('stop-recording')), findsOneWidget);
    expect(find.byKey(const ValueKey('pause-recording')), findsNothing);
    // Paused keeps the pane header + bottom controls; the 88 hero is live-only.
    expect(
      find.byKey(const ValueKey('recording-detail-live-hero')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('wide finalizing take keeps its only status in the detail pane', (
    tester,
  ) async {
    final c = controller()..connected = true;
    await pumpShell(tester, c, size: const Size(1180, 760));

    c.startLive('live-finalizing-wide', '保存中的文字');
    await tester.pumpAndSettle();
    c.finalizeLiveTake();
    await tester.pumpAndSettle();

    expect(find.byType(RecordingDetailScreen), findsOneWidget);
    expect(find.byKey(const ValueKey('active-recording-bar')), findsNothing);
    expect(inDetail('正在保存录音'), findsOneWidget);
    expect(find.byKey(const ValueKey('stop-recording')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('wide playback uses the detail transport, not a second dock', (
    tester,
  ) async {
    final c = controller();
    await pumpShell(tester, c, size: const Size(1180, 760));

    c.playingPath = newestPath;
    c.isPlaying = true;
    c.notifyListeners();
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('compact-player')), findsNothing);
    expect(find.byType(InlinePlayer), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(detailPane),
        matching: find.byType(InlinePlayer),
      ),
      findsOneWidget,
    );

    // Selecting the other recording moves the playing track out of the pane,
    // so the shell's compact player becomes that track's only transport.
    await tester.tap(row(olderPath));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('compact-player')), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(detailPane),
        matching: find.byType(InlinePlayer),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a vanished local selection never falls back to a device-only pane',
    (tester) async {
      // The device still lists the same file id; the pane must fall back to the
      // newest local recording instead of switching to a download prompt.
      final c = controller()
        ..files = [OfflineFileEntry(fileId: 1783917051, sizeBytes: 160)];
      await pumpShell(tester, c, size: const Size(1180, 760));
      await tester.tap(row(olderPath));
      await tester.pumpAndSettle();
      expect(inDetail(olderTitle), findsOneWidget);

      await c.deleteLocalExports({olderPath});
      await tester.pumpAndSettle();

      expect(inDetail(newestTitle), findsOneWidget);
      expect(inDetail(olderTitle), findsNothing);
      expect(find.text('下载录音'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('an explicit device row keeps the device download pane', (
    tester,
  ) async {
    const deviceId = 1783900000;
    final c = controller()
      ..connected = true
      ..files = [OfflineFileEntry(fileId: deviceId, sizeBytes: 160)];
    await pumpShell(tester, c, size: const Size(1180, 760));

    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('device-recording-row-$deviceId')),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(detailPane), findsOneWidget);
    expect(find.byType(RecordingDetailScreen), findsOneWidget);
    expect(inDetail('下载录音'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('narrow live take still opens the detail route', (tester) async {
    final c = controller();
    await pumpShell(tester, c, size: const Size(720, 560));

    c.startLive('live-narrow', '窄窗实时文字');
    await tester.pumpAndSettle();

    expect(find.byType(RecordingDetailScreen), findsOneWidget);
    expect(find.byKey(detailPane), findsNothing);
    expect(find.byType(AppBar), findsOneWidget);
    expect(find.text('窄窗实时文字'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

class _ThreePaneController extends RecorderController with DeviceTakeAuthority {
  _ThreePaneController() : super(loadPersistedState: false);

  final views = <String, RecordingViewData>{};
  RecordingReference? current;
  int requestCalls = 0;
  int stopCalls = 0;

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

  void startLive(String sessionId, String text) {
    final reference = RecordingReference(sessionId: sessionId);
    current = reference;
    recording = true;
    pausedTake = false;
    views[reference.key] = RecordingViewData(
      reference: reference,
      title: '当前录音',
      text: text,
      live: true,
      audioLocked: true,
    );
    liveSessionRevision++;
    notifyListeners();
  }

  void pauseLiveTake() {
    pausedTake = true;
    _replaceCurrentTake(paused: true);
  }
  void finalizeLiveTake() => _replaceCurrentTake(finalizing: true);

  void _replaceCurrentTake({bool paused = false, bool finalizing = false}) {
    final reference = current;
    if (reference == null) return;
    final view = views[reference.key];
    if (view == null) return;
    recording = false;
    views[reference.key] = RecordingViewData(
      reference: reference,
      path: view.path,
      title: view.title,
      text: view.text,
      translation: view.translation,
      sourceLanguage: view.sourceLanguage,
      paused: paused,
      finalizing: finalizing,
      audioLocked: paused || finalizing,
    );
    notifyListeners();
  }

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {}

  @override
  Future<void> requestRecordingFromShortcut() async {
    requestCalls++;
  }

  @override
  Future<void> stopRecord() async {
    stopCalls++;
  }

  /// Mirrors the controller's post-rename catalog update without touching the
  /// filesystem; Home's job here is the file-id relocation.
  @override
  Future<String> renameLocalExport(String path, String label) async {
    final id = fileIdFromPath(path);
    if (id == null) return path;
    final suffix = path.endsWith('.opus.bin')
        ? '.opus.bin'
        : path.endsWith('.opus')
        ? '.opus'
        : '.wav';
    final target =
        '${path.substring(0, path.lastIndexOf('/') + 1)}'
        '${id}_$label$suffix';
    exportedPaths = exportedPaths
        .map((item) => item == path ? target : item)
        .toList();
    final view = views['file:$id'];
    if (view != null) {
      views['file:$id'] = RecordingViewData(
        reference: RecordingReference(fileId: id, path: target),
        path: target,
        title: view.title,
        text: view.text,
        translation: view.translation,
        sourceLanguage: view.sourceLanguage,
        live: view.live,
        paused: view.paused,
        audioLocked: view.audioLocked,
        finalizing: view.finalizing,
      );
    }
    notifyListeners();
    return target;
  }

  /// Mirrors a successful local deletion for the pane fallback contract.
  @override
  Future<({int deleted, List<String> failed})> deleteLocalExports(
    Iterable<String> selected,
  ) async {
    for (final path in selected) {
      final id = fileIdFromPath(path);
      if (id != null) views.remove('file:$id');
    }
    exportedPaths = exportedPaths
        .where((path) => !selected.contains(path))
        .toList();
    notifyListeners();
    return (deleted: selected.length, failed: const <String>[]);
  }

  @override
  RecordingReference? get currentRecordingReference => current;

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);

  @override
  bool get deviceTakeMayBeOpen => false;
}
