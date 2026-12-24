// Shell navigation for live recordings:
//  - a single detail route stack (depth <= 1) even across consecutive takes;
//  - wide windows return to the three-pane Home on any tab instead of pushing;
//  - narrow auto-opened live detail returns home once saved and not
//    transcribing/playing, while manual detail pages stay put.

import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/device_screen.dart';
import 'package:anker_recorder/ui/screens/home_screen.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/settings_surface_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installSettingsSurfaceIsolation);
  tearDown(clearSettingsSurfaceIsolation);

  Future<void> pumpShell(
    WidgetTester tester,
    _LiveNavController controller, {
    Size size = const Size(390, 844),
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

  _LiveNavController controller() {
    final c = _LiveNavController();
    addTearDown(c.dispose);
    return c;
  }

  testWidgets('consecutive live takes keep the detail stack at depth one', (
    tester,
  ) async {
    final c = controller();
    await pumpShell(tester, c);

    c.startLive(text: '第一段');
    await tester.pumpAndSettle();
    expect(find.byType(RecordingDetailScreen), findsOneWidget);

    c.startLive(text: '第二段');
    await tester.pumpAndSettle();
    expect(
      find.byType(RecordingDetailScreen, skipOffstage: false),
      findsOneWidget,
    );
    expect(find.text('第二段'), findsWidgets);

    c.startLive(text: '第三段');
    await tester.pumpAndSettle();
    expect(
      find.byType(RecordingDetailScreen, skipOffstage: false),
      findsOneWidget,
    );
    expect(find.text('第三段'), findsWidgets);
    expect(find.text('第一段'), findsNothing);

    // One back press reaches Home: no stale detail pages are stacked below.
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(
      find.byType(RecordingDetailScreen, skipOffstage: false),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('bottom-navigation-bar')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('narrow auto-opened live detail stays active through '
      'paused/finalizing then returns home when saved', (tester) async {
    const path = '/tmp/1783917052.opus';
    final c = controller();
    await pumpShell(tester, c);

    final ref = c.startLive(text: '实时文字', path: path, fileId: 1783917052);
    await tester.pumpAndSettle();
    expect(find.byType(RecordingDetailScreen), findsOneWidget);

    c.updateLive(paused: true, path: path, fileId: 1783917052);
    await tester.pumpAndSettle();
    expect(find.byType(RecordingDetailScreen), findsOneWidget);

    c.updateLive(finalizing: true, path: path, fileId: 1783917052);
    await tester.pumpAndSettle();
    expect(find.byType(RecordingDetailScreen), findsOneWidget);

    c.updateLive(path: path, fileId: 1783917052);
    await tester.pumpAndSettle();
    expect(find.byType(RecordingDetailScreen), findsNothing);
    expect(find.byKey(const ValueKey('bottom-navigation-bar')), findsOneWidget);
    expect(find.byType(HomeScreen), findsOneWidget);
    expect(
      tester
          .widget<HomeScreen>(find.byType(HomeScreen))
          .selectedReference
          ?.sessionId,
      ref.sessionId,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('narrow auto-opened page waits for transcription to finish', (
    tester,
  ) async {
    const path = '/tmp/1783917053.opus';
    final c = controller();
    await pumpShell(tester, c);

    final ref = c.startLive(text: '转写文字', path: path, fileId: 1783917053);
    await tester.pumpAndSettle();
    expect(find.byType(RecordingDetailScreen), findsOneWidget);

    c.updateLive(path: path, fileId: 1783917053);
    c.transcription.value = const LocalTranscriptionProgress(
      fileId: 1783917053,
      path: path,
      fraction: 0.42,
    );
    await tester.pumpAndSettle();
    expect(
      find.byType(RecordingDetailScreen),
      findsOneWidget,
      reason: 'transcription in flight keeps the auto-opened detail visible',
    );

    c.transcription.value = null;
    await tester.pumpAndSettle();
    expect(find.byType(RecordingDetailScreen), findsNothing);
    expect(
      tester
          .widget<HomeScreen>(find.byType(HomeScreen))
          .selectedReference
          ?.sessionId,
      ref.sessionId,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('narrow auto-opened page waits while audio is playing', (
    tester,
  ) async {
    const path = '/tmp/1783917054.opus';
    final c = controller();
    await pumpShell(tester, c);

    final ref = c.startLive(text: '播放文字', path: path, fileId: 1783917054);
    await tester.pumpAndSettle();

    c.updateLive(path: path, fileId: 1783917054);
    c.setPlaying(path: path, playing: true);
    await tester.pumpAndSettle();
    expect(find.byType(RecordingDetailScreen), findsOneWidget);

    c.setPlaying(path: path, playing: false);
    await tester.pumpAndSettle();
    expect(find.byType(RecordingDetailScreen), findsNothing);
    expect(
      tester
          .widget<HomeScreen>(find.byType(HomeScreen))
          .selectedReference
          ?.sessionId,
      ref.sessionId,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a manually opened detail page never auto-returns', (
    tester,
  ) async {
    const path = '/tmp/1783917060.wav';
    final c = controller();
    c.addLocal(fileId: 1783917060, path: path, title: '历史录音', text: '历史文字');
    await pumpShell(tester, c);

    await tester.tap(find.byKey(const ValueKey('recording-row-$path')));
    await tester.pumpAndSettle();
    expect(find.byType(RecordingDetailScreen), findsOneWidget);

    // A later controller edge must not pop a user-opened detail page.
    c.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byType(RecordingDetailScreen), findsOneWidget);
    expect(find.text('历史文字'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('wide new live session returns to Home from another tab without '
      'pushing a route', (tester) async {
    final c = controller();
    await pumpShell(tester, c, size: const Size(1180, 760));

    await tester.tap(find.byKey(const ValueKey('nav-settings')));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsScreen), findsOneWidget);

    final ref = c.startLive(text: '宽屏实时');
    await tester.pumpAndSettle();

    expect(find.byType(SettingsScreen), findsNothing);
    expect(find.byType(HomeScreen), findsOneWidget);
    expect(find.byKey(const ValueKey('workbench-detail-pane')), findsOneWidget);
    expect(find.text('宽屏实时'), findsWidgets);
    final detail = find.byType(RecordingDetailScreen);
    expect(detail, findsOneWidget);
    expect(tester.widget<RecordingDetailScreen>(detail).embedded, isTrue);
    expect(find.byType(AppBar), findsNothing);
    expect(
      tester
          .widget<HomeScreen>(find.byType(HomeScreen))
          .selectedReference
          ?.sessionId,
      ref.sessionId,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('wide external start from another tab returns to the workbench '
      'with the active take selected', (tester) async {
    final c = controller();
    await pumpShell(tester, c, size: const Size(1180, 760));

    final ref = c.startLive(text: '外部开始');
    await tester.pumpAndSettle();
    expect(find.text('外部开始'), findsWidgets);

    await tester.tap(find.byKey(const ValueKey('nav-device')));
    await tester.pumpAndSettle();
    expect(find.byType(DeviceScreen), findsOneWidget);
    expect(find.byKey(const ValueKey('workbench-detail-pane')), findsNothing);

    c.requestExternalStart();
    await tester.pumpAndSettle();

    expect(find.byType(DeviceScreen), findsNothing);
    expect(find.byType(HomeScreen), findsOneWidget);
    expect(find.byKey(const ValueKey('workbench-detail-pane')), findsOneWidget);
    expect(find.text('外部开始'), findsWidgets);
    expect(
      tester
          .widget<HomeScreen>(find.byType(HomeScreen))
          .selectedReference
          ?.sessionId,
      ref.sessionId,
    );
    expect(tester.takeException(), isNull);
  });
}

class _LiveNavController extends RecorderController {
  _LiveNavController() : super(loadPersistedState: false);

  final views = <String, RecordingViewData>{};
  RecordingReference? _current;
  int _sessionSeq = 0;
  bool _fakePaused = false;

  final ValueNotifier<LocalTranscriptionProgress?> transcription =
      ValueNotifier<LocalTranscriptionProgress?>(null);

  @override
  ValueListenable<LocalTranscriptionProgress?> get localTranscription =>
      transcription;

  @override
  RecordingReference? get currentRecordingReference => _current;

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);

  @override
  bool get recordingPaused => _fakePaused;

  @override
  bool get isLiveSession => recording || recordingPaused;

  @override
  bool get deviceTakeMayBeOpen => false;

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {}

  @override
  Future<void> startScan() async {}

  @override
  Future<void> stopRecord() async {}

  RecordingReference startLive({
    String text = '实时文字',
    String? path,
    int? fileId,
  }) {
    final sessionId = 'live-${++_sessionSeq}';
    final reference = RecordingReference(
      sessionId: sessionId,
      fileId: fileId,
      path: path,
    );
    _current = reference;
    recording = true;
    _fakePaused = false;
    views[reference.key] = RecordingViewData(
      reference: reference,
      path: path,
      title: '当前录音',
      text: text,
      live: true,
      audioLocked: true,
    );
    liveSessionRevision++;
    notifyListeners();
    return reference;
  }

  void updateLive({
    bool paused = false,
    bool finalizing = false,
    String? path,
    int? fileId,
    String? text,
  }) {
    final reference = _current;
    if (reference == null) return;
    final previous = views[reference.key];
    final viewPath = path ?? previous?.path ?? reference.path;
    final viewFileId = fileId ?? previous?.reference.fileId ?? reference.fileId;
    final resolved = RecordingReference(
      sessionId: reference.sessionId,
      fileId: viewFileId,
      path: viewPath,
    );
    views[reference.key] = RecordingViewData(
      reference: resolved,
      path: viewPath,
      title: previous?.title ?? '当前录音',
      text: text ?? previous?.text ?? '',
      paused: paused,
      finalizing: finalizing,
      audioLocked: paused || finalizing,
    );
    recording = false;
    _fakePaused = paused;
    notifyListeners();
  }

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

  void setPlaying({required String? path, required bool playing}) {
    playingPath = path;
    isPlaying = playing;
    notifyListeners();
  }

  void requestExternalStart() {
    shortcutNavigationRevision++;
    notifyListeners();
  }

  @override
  void dispose() {
    transcription.dispose();
    super.dispose();
  }
}
