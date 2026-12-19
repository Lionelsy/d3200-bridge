// Recording detail interaction walkthrough: live hero control sizing, share
// failure copy, scrollable name dialog, editing-key priority, and status/tooltip
// accessibility.

import 'dart:async';

import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/theme/app_tokens.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:flutter/foundation.dart'
    show ValueListenable, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/settings_surface_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  Future<void> pumpDetail(
    WidgetTester tester,
    RecorderController controller,
    Widget child, {
    Size size = const Size(390, 844),
    double scale = 1,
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
          home: child,
        ),
      ),
    );
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      await tester.pump();
    }
  }

  Future<void> openRenameDialog(WidgetTester tester) async {
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重命名'));
    await tester.pumpAndSettle();
    expect(find.text('重命名录音'), findsOneWidget);
  }

  Finder dialogTextField() => find.descendant(
    of: find.byType(AlertDialog),
    matching: find.byType(TextField),
  );

  testWidgets('live hero pause and stop actions use the 32 pt control box', (
    tester,
  ) async {
    const reference = RecordingReference(sessionId: 'walkthrough-live');
    const longTitle =
        '1783917051_这是一段非常长的中文录音文件名用于检查实时标题的最小宽度与按钮尺寸.wav';
    final c = _DetailWalkthroughController()
      ..connected = true
      ..recording = true
      ..elapsedValue = const Duration(hours: 1, minutes: 2, seconds: 3);
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      title: longTitle,
      text: '实时文字',
      live: true,
    );
    addTearDown(c.dispose);
    await pumpDetail(
      tester,
      c,
      const Scaffold(
        body: RecordingDetailScreen(reference: reference, embedded: true),
      ),
      size: const Size(480, 700),
      scale: 2,
    );

    final hero = find.byKey(const ValueKey('recording-detail-live-hero'));
    expect(hero, findsOneWidget);
    expect(
      tester.getSize(hero).height,
      greaterThanOrEqualTo(AppLayout.liveHeroHeight),
    );
    final pause = find.byKey(const ValueKey('pause-recording'));
    final stop = find.byKey(const ValueKey('stop-recording'));
    expect(find.descendant(of: hero, matching: pause), findsOneWidget);
    expect(find.descendant(of: hero, matching: stop), findsOneWidget);
    for (final action in [pause, stop]) {
      expect(
        tester.getSize(action),
        const Size.square(AppLayout.controlMd),
        reason: 'live hero actions keep the 32 pt control box',
      );
      final icon = tester.widget<Icon>(
        find.descendant(of: action, matching: find.byType(Icon)),
      );
      expect(icon.size, 18);
    }
    expect(
      tester.widget<IconButton>(pause).tooltip,
      '暂停',
    );
    expect(
      tester.widget<IconButton>(stop).tooltip,
      '结束',
    );
    expect(
      find.descendant(of: hero, matching: find.byTooltip('暂停')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: hero, matching: find.byTooltip('结束')),
      findsOneWidget,
    );

    final titleWidth = tester.getSize(find.text(longTitle)).width;
    expect(
      titleWidth,
      greaterThanOrEqualTo(120.0),
      reason: 'the title keeps a readable minimum width beside the clock',
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('share preparation failure uses actionable copy', (
    tester,
  ) async {
    const path = '/tmp/1783921001_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783921001, path: path);
    final actionable = _DetailWalkthroughController()
      ..shareError = const LocalSharePreparationException(['a', 'b']);
    actionable.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '访谈记录',
      text: '文字稿',
    );
    addTearDown(actionable.dispose);
    await pumpDetail(
      tester,
      actionable,
      const RecordingDetailScreen(reference: reference),
    );
    final shareButton = find.ancestor(
      of: find.byTooltip('分享录音'),
      matching: find.byType(IconButton),
    );
    expect(shareButton, findsOneWidget);
    await tester.tap(shareButton);
    await tester.pumpAndSettle();
    expect(
      find.text('无法分享：2 个文件无法导出，请检查文件后重试'),
      findsOneWidget,
    );
    expect(actionable.shareCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('generic share failures keep the existing fallback copy', (
    tester,
  ) async {
    const path = '/tmp/1783921001_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783921001, path: path);
    final generic = _DetailWalkthroughController()
      ..shareError = StateError('boom');
    generic.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '访谈记录',
      text: '文字稿',
    );
    addTearDown(generic.dispose);
    await pumpDetail(
      tester,
      generic,
      const RecordingDetailScreen(reference: reference),
    );
    await tester.tap(
      find.ancestor(
        of: find.byTooltip('分享录音'),
        matching: find.byType(IconButton),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('无法分享，请重试'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('rename dialog is scrollable and keeps Esc cancel and save submit', (
    tester,
  ) async {
    const path = '/tmp/1783921011_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783921011, path: path);
    final c = _DetailWalkthroughController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '访谈记录',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pumpDetail(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
      size: const Size(390, 260),
    );

    await openRenameDialog(tester);
    final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
    expect(dialog.scrollable, isTrue);
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(SingleChildScrollView),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);

    await tester.enterText(dialogTextField(), '取消的名字');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('重命名录音'), findsNothing);
    expect(c.renameCalls, 0);

    await openRenameDialog(tester);
    await tester.enterText(dialogTextField(), '新的名字');
    await tester.pump();
    final save = find.widgetWithText(FilledButton, '保存');
    expect(save, findsOneWidget);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(find.text('重命名录音'), findsNothing);
    expect(c.renameCalls, 1);
    expect(c.renameLabels, ['新的名字']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('editing keys inside the rename field never seek the detail transport', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    const path = '/tmp/1783921021_访谈记录.opus';
    const reference = RecordingReference(fileId: 1783921021, path: path);
    final c = _DetailWalkthroughController()
      ..playingPath = path
      ..isPlaying = true
      ..position = const Duration(seconds: 10)
      ..duration = const Duration(seconds: 60);
    c.localDurations[path] = const Duration(seconds: 60);
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '访谈记录',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pumpDetail(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
    );

    // Positive control: with the detail scope focused the arrows seek.
    final detailFocus = Focus.of(
      tester.element(
        find.byKey(ValueKey('recording-detail-${reference.key}')),
      ),
    );
    detailFocus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(c.seeks, const [Duration(seconds: -5)]);
    c.seeks.clear();

    await openRenameDialog(tester);
    final fieldFinder = dialogTextField();
    await tester.enterText(fieldFinder, 'abc');
    await tester.pump();
    final controller = tester.widget<TextField>(fieldFinder).controller!;

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(controller.selection.baseOffset, 2);
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pump();
    expect(controller.text, 'ac');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    expect(controller.selection.start, 0);
    expect(controller.selection.end, 2);
    expect(c.seeks, isEmpty);
    expect(c.renameCalls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('device delete status line exposes its full text through a tooltip', (
    tester,
  ) async {
    const path = '/tmp/1783921031_设备录音.opus';
    const reference = RecordingReference(fileId: 1783921031, path: path);
    const label = '本地副本已确认 · 设备文件与本地不一致，已保留';
    final c = _DetailWalkthroughController()
      ..deleteStatus = const DeviceDeleteStatus(
        stage: DeviceDeleteStage.kept,
        reason: DeviceDeleteReason.manifestMismatch,
        localCopyConfirmed: true,
      );
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '设备录音',
      text: '文字稿',
    );
    addTearDown(c.dispose);
    await pumpDetail(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
      size: const Size(320, 740),
      scale: 2,
    );

    final status = find.byKey(const ValueKey('device-delete-status'));
    expect(status, findsOneWidget);
    final textFinder = find.descendant(
      of: status,
      matching: find.text(label),
    );
    expect(textFinder, findsOneWidget);
    final textWidget = tester.widget<Text>(textFinder);
    expect(textWidget.maxLines, 2);
    expect(textWidget.overflow, TextOverflow.ellipsis);
    final tooltipFinder = find.ancestor(
      of: textFinder,
      matching: find.byType(Tooltip),
    );
    expect(tooltipFinder, findsOneWidget);
    final tooltip = tester.widget<Tooltip>(tooltipFinder);
    expect(tooltip.message, label);
    expect(tooltip.excludeFromSemantics, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('local transcription label exposes its full text in normal and cancelling states', (
    tester,
  ) async {
    const path = '/tmp/1783921041_录音.opus';
    const reference = RecordingReference(fileId: 1783921041, path: path);
    final c = _DetailWalkthroughController();
    c.views[reference.key] = const RecordingViewData(
      reference: reference,
      path: path,
      title: '录音',
      text: '文字稿',
    );
    c.transcription.value = const LocalTranscriptionProgress(
      fileId: 1783921041,
      path: path,
      fraction: 0.42,
      uploadedChunks: 1,
    );
    addTearDown(c.dispose);
    await pumpDetail(
      tester,
      c,
      const RecordingDetailScreen(reference: reference),
      size: const Size(320, 740),
      scale: 2,
    );

    final progress = find.byKey(
      const ValueKey('local-transcription-progress'),
    );
    expect(progress, findsOneWidget);
    var labelFinder = find.descendant(
      of: progress,
      matching: find.text('转写中 42%'),
    );
    expect(labelFinder, findsOneWidget);
    var textWidget = tester.widget<Text>(labelFinder);
    expect(textWidget.maxLines, 1);
    expect(textWidget.overflow, TextOverflow.ellipsis);
    var tooltipFinder = find.ancestor(
      of: labelFinder,
      matching: find.byType(Tooltip),
    );
    expect(tooltipFinder, findsOneWidget);
    var tooltip = tester.widget<Tooltip>(tooltipFinder);
    expect(tooltip.message, '转写中 42%');
    expect(tooltip.excludeFromSemantics, isTrue);

    c.transcription.value = const LocalTranscriptionProgress(
      fileId: 1783921041,
      path: path,
      fraction: 0.42,
      uploadedChunks: 1,
      cancelling: true,
    );
    await tester.pump();
    labelFinder = find.descendant(
      of: progress,
      matching: find.text('正在取消转写…'),
    );
    expect(labelFinder, findsOneWidget);
    textWidget = tester.widget<Text>(labelFinder);
    expect(textWidget.maxLines, 1);
    expect(textWidget.overflow, TextOverflow.ellipsis);
    tooltipFinder = find.ancestor(
      of: labelFinder,
      matching: find.byType(Tooltip),
    );
    expect(tooltipFinder, findsOneWidget);
    tooltip = tester.widget<Tooltip>(tooltipFinder);
    expect(tooltip.message, '正在取消转写…');
    expect(tooltip.excludeFromSemantics, isTrue);
    expect(tester.takeException(), isNull);
  });
}

class _DetailWalkthroughController extends RecorderController {
  _DetailWalkthroughController() : super(loadPersistedState: false);

  final views = <String, RecordingViewData>{};
  final localDurations = <String, Duration?>{};
  Duration? elapsedValue;
  final playCalls = <String>[];
  final playFileIds = <int?>[];
  final seeks = <Duration>[];
  final seeksTo = <Duration>[];
  final shareCallsList = <List<String>>[];
  int shareCalls = 0;
  Completer<List<String>>? shareGate;
  Object? shareError;
  final renameCallsList = <({String path, String label})>[];
  Object? renameError;
  DeviceDeleteStatus? deleteStatus;
  int cancelTranscriptionCalls = 0;
  final ValueNotifier<LocalTranscriptionProgress?> transcription =
      ValueNotifier<LocalTranscriptionProgress?>(null);

  int get renameCalls => renameCallsList.length;
  List<String> get renameLabels => [
    for (final call in renameCallsList) call.label,
  ];

  @override
  RecordingViewData recordingView(RecordingReference ref) =>
      views[ref.key] ?? super.recordingView(ref);

  @override
  Duration? get activeTakeElapsed => elapsedValue;

  @override
  Duration? localDurationForPath(String path) => localDurations[path];

  @override
  Future<void> playExported(String path, {int? fileId}) async {
    playCalls.add(path);
    playFileIds.add(fileId);
    if (playingPath == path) {
      isPlaying = !isPlaying;
    } else {
      playingPath = path;
      isPlaying = true;
      position = Duration.zero;
      duration = const Duration(minutes: 1);
    }
    notifyListeners();
  }

  @override
  Future<void> seekBy(Duration delta) async {
    seeks.add(delta);
  }

  @override
  Future<void> seekTo(Duration target) async {
    seeksTo.add(target);
  }

  @override
  Future<List<String>> prepareLocalSharePaths(Iterable<String> paths) {
    shareCalls++;
    final selected = paths.toList(growable: false);
    shareCallsList.add(selected);
    final gate = shareGate;
    if (gate != null) return gate.future;
    final error = shareError;
    if (error != null) return Future.error(error);
    return Future.value(selected);
  }

  @override
  Future<String> renameLocalExport(String path, String label) async {
    renameCallsList.add((path: path, label: label));
    final error = renameError;
    if (error != null) throw error;
    return path;
  }

  @override
  DeviceDeleteStatus? deviceDeleteStatusForFileId(int? fileId) =>
      deleteStatus;

  @override
  ValueListenable<LocalTranscriptionProgress?> get localTranscription =>
      transcription;

  @override
  void cancelLocalTranscription() {
    cancelTranscriptionCalls++;
    final job = transcription.value;
    if (job != null) {
      transcription.value = job.copyWith(cancelling: true);
    }
  }
}
