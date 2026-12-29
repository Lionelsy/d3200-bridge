// Stage 3 UI tests:
//   * Detail screen empty-state transcribe CTA + offline model caption;
//   * Detail screen reader-toolbar quick re-transcribe button;
//   * Detail screen device-only "Download & transcribe" secondary CTA;
//   * Local library multi-select batch transcribe toolbar button, mixed/all
//     dialog, progress strip + stop action, and retry-unfinished SnackBar;
//   * Device tab context menu "Download & transcribe" / "Transcribe".

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/notification_isolation.dart';
import '../support/settings_surface_isolation.dart';
import '../support/wav_cleanup_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installNotificationIsolation();
    installSettingsSurfaceIsolation();
  });
  tearDown(() {
    clearSettingsSurfaceIsolation();
    clearNotificationIsolation();
  });

  Future<void> pumpHost(
    WidgetTester tester,
    RecorderController controller,
    Widget child, {
    Size size = const Size(520, 844),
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
          builder: (context, inner) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale),
              disableAnimations: true,
            ),
            child: inner!,
          ),
          home: child,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  group('RecordingDetailScreen offline ASR entries', () {
    testWidgets(
      'empty state shows primary transcribe CTA and active offline model caption',
      (tester) async {
        const path = '/tmp/1783917051_采访.wav';
        const reference = RecordingReference(fileId: 1783917051, path: path);
        final c = _Stage3UiController()
          ..asrConfiguredFlag = true
          ..offlineAsrLabelValue = '离线模型：Qwen3-ASR-1.7B';
        c.views[reference.key] = const RecordingViewData(
          reference: reference,
          path: path,
          title: '采访',
          text: '',
        );
        addTearDown(c.dispose);

        await pumpHost(
          tester,
          c,
          const RecordingDetailScreen(reference: reference),
        );

        final cta = find.byKey(const ValueKey('detail-empty-transcribe'));
        expect(cta, findsOneWidget);
        expect(find.text('转写这段录音'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('detail-empty-offline-model')),
          findsOneWidget,
        );
        expect(find.text('离线模型：Qwen3-ASR-1.7B'), findsOneWidget);

        await tester.tap(cta);
        await tester.pumpAndSettle();
        expect(c.singleTranscribeCalls, [path]);
        expect(find.text('已转写文字稿'), findsOneWidget);

        // When a local transcription is running on this file, the CTA hides.
        c.transcription.value = const LocalTranscriptionProgress(
          fileId: 1783917051,
          path: path,
          fraction: 0.35,
          uploadedChunks: 1,
        );
        await tester.pump();
        expect(cta, findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'empty transcribe CTA stays hidden when ASR is not configured or encrypted',
      (tester) async {
        const path = '/tmp/1783917052_测试.wav';
        const reference = RecordingReference(fileId: 1783917052, path: path);
        final c = _Stage3UiController()..asrConfiguredFlag = false;
        c.views[reference.key] = const RecordingViewData(
          reference: reference,
          path: path,
          title: '测试',
          text: '',
        );
        addTearDown(c.dispose);

        await pumpHost(
          tester,
          c,
          const RecordingDetailScreen(reference: reference),
        );
        expect(
          find.byKey(const ValueKey('detail-empty-transcribe')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('detail-toolbar-retranscribe')),
          findsNothing,
        );
      },
    );

    testWidgets(
      'reader toolbar exposes quick re-transcribe button with confirmation',
      (tester) async {
        const path = '/tmp/1783917053_会议.wav';
        const reference = RecordingReference(fileId: 1783917053, path: path);
        final c = _Stage3UiController()..asrConfiguredFlag = true;
        c.views[reference.key] = const RecordingViewData(
          reference: reference,
          path: path,
          title: '会议',
          text: '已有初稿内容',
        );
        addTearDown(c.dispose);

        await pumpHost(
          tester,
          c,
          const RecordingDetailScreen(reference: reference),
        );

        final button = find.byKey(
          const ValueKey('detail-toolbar-retranscribe'),
        );
        expect(button, findsOneWidget);
        expect(tester.widget<IconButton>(button).tooltip, '重新转写');

        // Tapping opens the shared overwrite confirmation dialog.
        await tester.tap(button);
        await tester.pumpAndSettle();
        expect(find.text('重新转写？'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('transcribe-confirm')));
        await tester.pumpAndSettle();
        expect(c.singleTranscribeCalls, [path]);
        expect(find.text('已转写文字稿'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'device-only detail shows Download & transcribe button and invokes controller',
      (tester) async {
        const fileId = 1783917054;
        const reference = RecordingReference(fileId: fileId);
        final file = OfflineFileEntry(fileId: fileId, sizeBytes: 160);
        final c = _Stage3UiController()
          ..connected = true
          ..asrConfiguredFlag = true
          ..canDownloadFlag = true
          ..files = [file];
        c.views[reference.key] = const RecordingViewData(
          reference: reference,
          title: '设备端录音',
          text: '',
        );
        addTearDown(c.dispose);

        await pumpHost(
          tester,
          c,
          const RecordingDetailScreen(reference: reference),
        );

        final btn = find.byKey(
          const ValueKey('detail-device-download-and-transcribe'),
        );
        expect(btn, findsOneWidget);
        expect(find.text('下载录音'), findsOneWidget);
        expect(find.text('下载并转写'), findsOneWidget);

        await tester.tap(btn);
        await tester.pumpAndSettle();
        expect(c.downloadAndTranscribeCalls.map((f) => f.fileId), [fileId]);
        expect(find.text('已转写文字稿'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'device-only detail still shows completion/error/cancel SnackBar after _DeviceDownload unmounts during download',
      (tester) async {
        const fileId = 1783917055;
        const reference = RecordingReference(fileId: fileId);
        const localPath = '/tmp/1783917055_下载完成.opus';
        final file = OfflineFileEntry(fileId: fileId, sizeBytes: 160);

        for (final outcome in <LocalTranscriptionOutcome>[
          const LocalTranscriptionOutcome(
            status: LocalTranscriptionStatus.done,
            message: '下载并转写完成',
            text: '下载并转写完成',
          ),
          const LocalTranscriptionOutcome.failed('转写服务异常'),
          const LocalTranscriptionOutcome(
            status: LocalTranscriptionStatus.cancelled,
            message: '',
          ),
        ]) {
          final gate = Completer<LocalTranscriptionOutcome>();
          final c = _Stage3UiController()
            ..connected = true
            ..asrConfiguredFlag = true
            ..canDownloadFlag = true
            ..files = [file]
            ..downloadAndTranscribeGate = gate;
          c.views[reference.key] = const RecordingViewData(
            reference: reference,
            title: '设备端录音',
            text: '',
          );
          addTearDown(c.dispose);

          await pumpHost(
            tester,
            c,
            const RecordingDetailScreen(reference: reference),
          );

          await tester.tap(
            find.byKey(const ValueKey('detail-device-download-and-transcribe')),
          );
          await tester.pump();

          // Simulate BLE download finishing & transitioning the view to a local
          // file so `_DeviceDownload` completely unmounts BEFORE the await ends!
          c.views[reference.key] = const RecordingViewData(
            reference: reference,
            path: localPath,
            title: '设备端录音',
            text: '',
          );
          c.notifyListeners();
          await tester.pump();
          expect(
            find.byKey(const ValueKey('detail-device-download-and-transcribe')),
            findsNothing,
            reason: '_DeviceDownload unmounted once local path appeared',
          );

          gate.complete(outcome);
          await tester.pumpAndSettle();

          final expectedText = outcome.message.isNotEmpty
              ? outcome.message
              : '已取消转写';
          expect(find.text(expectedText), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      },
    );
  });

  group('Local library multi-select batch transcription', () {
    Finder row(String path) => find.byKey(ValueKey('recording-row-$path'));
    Finder selectToggle(String tab) =>
        find.byKey(ValueKey('$tab-select-toggle'));

    testWidgets(
      'toolbar button starts directly when all selected items lack transcripts and handles narrow 320px/2x layout',
      (tester) async {
        const alpha = '/tmp/1783917101_Alpha.wav';
        const beta = '/tmp/1783917102_Beta.wav';
        final c = _Stage3UiController()
          ..asrConfiguredFlag = true
          ..exportedPaths = [beta, alpha];
        addTearDown(c.dispose);

        await pumpHost(
          tester,
          c,
          const Scaffold(body: FilesBody()),
          size: const Size(320, 740),
          scale: 2.0,
        );

        await tester.tap(selectToggle('local'));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('local-transcribe-selected')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        await tester.tap(row(beta));
        await tester.tap(row(alpha));
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const ValueKey('local-transcribe-selected')),
        );
        await tester.pumpAndSettle();

        // Direct start (no confirmation dialog because none have transcripts).
        expect(
          find.byKey(const ValueKey('local-batch-transcribe-dialog')),
          findsNothing,
        );
        expect(c.batchCalls, hasLength(1));
        expect(c.batchCalls.single.paths, [beta, alpha]);
        expect(c.batchCalls.single.overwrite, isFalse);
        expect(find.text('已转写 2 条'), findsOneWidget);
        // Full success exits selection mode.
        expect(
          find.byKey(const ValueKey('recording-selection-toolbar')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'mixed selection shows dialog with untranscribed-only and overwrite-all choices',
      (tester) async {
        const existing = '/tmp/1783917111_Existing.wav';
        const missing = '/tmp/1783917112_Missing.wav';
        final c = _Stage3UiController()
          ..asrConfiguredFlag = true
          ..exportedPaths = [missing, existing]
          ..transcriptsByPath[existing] = '已有文字稿';
        addTearDown(c.dispose);

        await pumpHost(tester, c, const Scaffold(body: FilesBody()));

        await tester.tap(selectToggle('local'));
        await tester.pumpAndSettle();
        await tester.tap(row(missing));
        await tester.tap(row(existing));
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const ValueKey('local-transcribe-selected')),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('local-batch-transcribe-dialog')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('local-batch-transcribe-missing-only')),
          findsOneWidget,
        );
        expect(find.text('仅转写未转写项 (1)'), findsOneWidget);
        expect(find.text('全部重新转写 (2)'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('local-batch-transcribe-missing-only')),
        );
        await tester.pumpAndSettle();

        expect(c.batchCalls, hasLength(1));
        expect(c.batchCalls.single.overwrite, isFalse);
        expect(find.text('已转写 1 条；跳过 1 条已有文字稿'), findsOneWidget);

        // Now all selected have transcripts: only overwrite-all is offered.
        c.transcriptsByPath[missing] = '新文字稿';
        await tester.tap(selectToggle('local'));
        await tester.pumpAndSettle();
        await tester.tap(row(missing));
        await tester.tap(row(existing));
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const ValueKey('local-transcribe-selected')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('local-batch-transcribe-missing-only')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('local-batch-transcribe-overwrite')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const ValueKey('local-batch-transcribe-overwrite')),
        );
        await tester.pumpAndSettle();
        expect(c.batchCalls, hasLength(2));
        expect(c.batchCalls[1].overwrite, isTrue);
      },
    );

    testWidgets(
      'batch progress strip shows active item, stop action works, and partial failure offers retry',
      (tester) async {
        const first = '/tmp/1783917121_First.wav';
        const second = '/tmp/1783917122_Second.wav';
        final gate = Completer<BatchTranscriptionOutcome>();
        final c = _Stage3UiController()
          ..asrConfiguredFlag = true
          ..exportedPaths = [second, first]
          ..batchGate = gate;
        addTearDown(c.dispose);

        await pumpHost(tester, c, const Scaffold(body: FilesBody()));

        await tester.tap(selectToggle('local'));
        await tester.pumpAndSettle();
        await tester.tap(row(second));
        await tester.tap(row(first));
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const ValueKey('local-transcribe-selected')),
        );
        await tester.pump();

        c.setBatchRunning(
          active: true,
          progress: const BatchProgress(
            kind: BatchProgressKind.localTranscribe,
            index: 1,
            total: 2,
            label: 'Second',
            canCancel: true,
          ),
        );
        await tester.pump();

        expect(
          find.byKey(const ValueKey('local-transcribe-progress')),
          findsOneWidget,
        );
        expect(find.text('正在转写… Second'), findsOneWidget);
        expect(find.text('1 / 2'), findsOneWidget);

        // Destructive toolbar buttons are disabled while batch transcription runs.
        expect(
          tester
              .widget<IconButton>(
                find.byKey(const ValueKey('local-rename-selected')),
              )
              .onPressed,
          isNull,
        );
        expect(
          tester
              .widget<IconButton>(
                find.byWidgetPredicate(
                  (w) => w is IconButton && w.tooltip == '删除所选',
                ),
              )
              .onPressed,
          isNull,
        );

        await tester.tap(find.byKey(const ValueKey('local-transcribe-stop')));
        await tester.pump();
        expect(c.cancelBatchCalls, 1);

        // Complete as partial failure (not cancelled) to verify retry action.
        c.setBatchRunning(active: false, progress: null);
        c.batchGate = null;
        gate.complete(
          const BatchTranscriptionOutcome(
            transcribed: 1,
            skipped: 0,
            failed: [(path: first, reason: '服务超时')],
            remainingPaths: [first],
            cancelled: false,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('已转写 1 条；1 条未完成'), findsOneWidget);
        expect(find.text('重试未完成'), findsOneWidget);
        expect(find.text('已选 1 项'), findsOneWidget);

        await tester.tap(find.text('重试未完成'));
        await tester.pumpAndSettle();
        expect(c.batchCalls, hasLength(2));
        expect(c.batchCalls[1].paths, [first]);
        expect(find.text('已转写 1 条'), findsOneWidget);
      },
    );
  });

  group('Device tab context menu Download & transcribe', () {
    Finder deviceRow(int id) => find.byKey(ValueKey('device-recording-row-$id'));

    testWidgets(
      'hides transcribe menu item when ASR is unconfigured and shows Download & transcribe when configured',
      (tester) async {
        final file = OfflineFileEntry(fileId: 1783917201, sizeBytes: 160);
        final c = _Stage3UiController()
          ..connected = true
          ..canDownloadFlag = true
          ..asrConfiguredFlag = false
          ..files = [file];
        addTearDown(c.dispose);

        await pumpHost(tester, c, const Scaffold(body: FilesBody()));
        await tester.tap(find.text('设备端 (1)'));
        await tester.pumpAndSettle();

        await tester.tap(
          deviceRow(file.fileId),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(ValueKey('device-row-menu-${file.fileId}-transcribe')),
          findsNothing,
        );
        // Dismiss menu.
        await tester.tapAt(const Offset(5, 5));
        await tester.pumpAndSettle();

        // Enable ASR and re-open context menu.
        c.asrConfiguredFlag = true;
        c.notifyListeners();
        await tester.pump();

        await tester.tap(
          deviceRow(file.fileId),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        final item = find.byKey(
          ValueKey('device-row-menu-${file.fileId}-transcribe'),
        );
        expect(item, findsOneWidget);
        expect(find.text('下载并转写'), findsOneWidget);

        await tester.tap(item);
        await tester.pumpAndSettle();
        expect(c.downloadAndTranscribeCalls.map((f) => f.fileId), [
          file.fileId,
        ]);
        expect(find.text('已转写文字稿'), findsOneWidget);
      },
    );

    testWidgets(
      'device row with existing local copy and transcript labels Transcribe and confirms overwrite',
      (tester) async {
        final dir = Directory.systemTemp.createTempSync('stage3_device_menu_');
        addTearDown(() {
          try {
            dir.deleteSync(recursive: true);
          } catch (_) {}
        });
        const fileId = 1783917202;
        final file = OfflineFileEntry(fileId: fileId, sizeBytes: 160);
        final localPath = writeWavOnly(dir, fileId, frames: 8);
        final c = _Stage3UiController()
          ..connected = true
          ..canDownloadFlag = true
          ..asrConfiguredFlag = true
          ..files = [file]
          ..exportedPaths = [localPath]
          ..localPathsByFileId[fileId] = localPath
          ..transcriptsByPath[localPath] = '已有设备转写稿'
          ..transcriptsByFileId[fileId] = '已有设备转写稿';
        addTearDown(c.dispose);

        await pumpHost(tester, c, const Scaffold(body: FilesBody()));
        await tester.tap(find.text('设备端 (1)'));
        await tester.pumpAndSettle();

        await tester.tap(deviceRow(fileId), buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();

        final item = find.byKey(ValueKey('device-row-menu-$fileId-transcribe'));
        expect(item, findsOneWidget);
        expect(find.text('转写'), findsOneWidget);

        await tester.tap(item);
        await tester.pumpAndSettle();
        // Existing transcript asks confirmation first.
        expect(find.text('重新转写？'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('transcribe-confirm')));
        await tester.pumpAndSettle();

        expect(c.downloadAndTranscribeCalls.map((f) => f.fileId), [fileId]);
        expect(find.text('已转写文字稿'), findsOneWidget);
      },
    );

    testWidgets(
      'batch transcription SnackBar surfaces unpersisted count and firstNotice warnings',
      (tester) async {
        const alpha = '/tmp/1783917211_Alpha.wav';
        const beta = '/tmp/1783917212_Beta.wav';
        final c = _Stage3UiController()
          ..asrConfiguredFlag = true
          ..exportedPaths = [beta, alpha]
          ..batchResultOverride = const BatchTranscriptionOutcome(
            transcribed: 2,
            skipped: 0,
            failed: <BatchTranscriptionFailure>[],
            remainingPaths: <String>[],
            cancelled: false,
            unpersisted: 1,
            partialNoticeCount: 1,
            firstNotice: '部分片段未识别',
          );
        addTearDown(c.dispose);

        await pumpHost(tester, c, const Scaffold(body: FilesBody()));
        await tester.tap(find.byKey(const ValueKey('local-select-toggle')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('recording-row-$beta')));
        await tester.tap(find.byKey(const ValueKey('recording-row-$alpha')));
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const ValueKey('local-transcribe-selected')),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('1 条写入本地失败'), findsOneWidget);
        expect(find.textContaining('注意：部分片段未识别'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'device row shows local transcription progress with cancel controls and keeps SnackBar after switching tabs',
      (tester) async {
        final dir = Directory.systemTemp.createTempSync('stage3_device_tab_');
        addTearDown(() {
          try {
            dir.deleteSync(recursive: true);
          } catch (_) {}
        });
        const fileId = 1783917222;
        final file = OfflineFileEntry(fileId: fileId, sizeBytes: 160);
        final localPath = writeWavOnly(dir, fileId, frames: 8);
        final gate = Completer<LocalTranscriptionOutcome>();
        final c = _Stage3UiController()
          ..connected = true
          ..canDownloadFlag = true
          ..asrConfiguredFlag = true
          ..files = [file]
          ..exportedPaths = [localPath]
          ..localPathsByFileId[fileId] = localPath
          ..downloadAndTranscribeGate = gate;
        addTearDown(c.dispose);

        await pumpHost(tester, c, const Scaffold(body: FilesBody()));
        await tester.tap(find.text('设备端 (1)'));
        await tester.pumpAndSettle();

        // While transcribing, the device row displays progress and a cancel button.
        c.transcription.value = LocalTranscriptionProgress(
          fileId: fileId,
          path: localPath,
          fraction: 0.45,
          uploadedChunks: 2,
        );
        await tester.pump();
        expect(find.textContaining('45%'), findsOneWidget);
        final cancelBtn = find.byKey(
          const ValueKey('device-cancel-transcribe-$fileId'),
        );
        expect(cancelBtn, findsOneWidget);
        await tester.tap(cancelBtn);
        await tester.pump();
        expect(c.cancelLocalCalls, 1);

        // Context menu also offers cancel while transcribing.
        await tester.tap(deviceRow(fileId), buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        final cancelMenu = find.byKey(
          const ValueKey('device-row-menu-$fileId-cancel-transcribe'),
        );
        expect(cancelMenu, findsOneWidget);
        await tester.tap(cancelMenu);
        await tester.pumpAndSettle();
        expect(c.cancelLocalCalls, 2);

        // Clear progress, start Download & transcribe from context menu, then
        // immediately switch to Local tab before the future completes.
        c.transcription.value = null;
        await tester.pump();
        await tester.tap(deviceRow(fileId), buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('device-row-menu-$fileId-transcribe')),
        );
        await tester.pump();

        // Switch away to the Local tab while still awaiting completion.
        await tester.tap(find.text('本地 (1)'));
        await tester.pumpAndSettle();

        gate.complete(
          const LocalTranscriptionOutcome(
            status: LocalTranscriptionStatus.done,
            message: '设备转写已完成',
            text: '设备转写已完成',
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('设备转写已完成'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });
}

class _Stage3UiController extends RecorderController {
  _Stage3UiController() : super(loadPersistedState: false);

  final Map<String, RecordingViewData> views = <String, RecordingViewData>{};
  bool asrConfiguredFlag = false;
  bool canDownloadFlag = false;
  String? offlineAsrLabelValue;

  final List<String> singleTranscribeCalls = <String>[];
  final List<OfflineFileEntry> downloadAndTranscribeCalls =
      <OfflineFileEntry>[];
  final List<({List<String> paths, bool overwrite})> batchCalls =
      <({List<String> paths, bool overwrite})>[];

  Completer<BatchTranscriptionOutcome>? batchGate;
  BatchTranscriptionOutcome? batchResultOverride;
  Completer<LocalTranscriptionOutcome>? downloadAndTranscribeGate;
  bool _batchActive = false;
  bool _batchCancelRequested = false;
  BatchProgress? _progress;
  int cancelBatchCalls = 0;
  int cancelLocalCalls = 0;

  final ValueNotifier<LocalTranscriptionProgress?> transcription =
      ValueNotifier<LocalTranscriptionProgress?>(null);

  void setBatchRunning({required bool active, BatchProgress? progress}) {
    _batchActive = active;
    _progress = progress;
    if (!active) _batchCancelRequested = false;
    notifyListeners();
  }

  @override
  bool get asrConfigured => asrConfiguredFlag;

  @override
  String? get activeOfflineAsrLabel =>
      asrConfiguredFlag ? offlineAsrLabelValue : null;

  @override
  bool get canDownloadOverBle => canDownloadFlag;

  @override
  ValueListenable<LocalTranscriptionProgress?> get localTranscription =>
      transcription;

  @override
  bool get batchTranscriptionActive => _batchActive;

  @override
  bool get batchTranscriptionCancelRequested => _batchCancelRequested;

  @override
  BatchProgress? get batchProgress => _progress;

  @override
  void cancelBatchTranscription() {
    cancelBatchCalls++;
    _batchCancelRequested = true;
    notifyListeners();
  }

  @override
  void cancelLocalTranscription() {
    cancelLocalCalls++;
  }

  @override
  Future<LocalTranscriptionOutcome> transcribeLocalExport(String path) async {
    singleTranscribeCalls.add(path);
    return LocalTranscriptionOutcome.done('已转写文字稿');
  }

  @override
  Future<LocalTranscriptionOutcome> downloadAndTranscribeDeviceFile(
    OfflineFileEntry file,
  ) async {
    downloadAndTranscribeCalls.add(file);
    final gate = downloadAndTranscribeGate;
    if (gate != null) return gate.future;
    return LocalTranscriptionOutcome.done('已转写文字稿');
  }

  @override
  Future<BatchTranscriptionOutcome> transcribeLocalExports(
    Iterable<String> paths, {
    bool overwriteExisting = false,
  }) async {
    final list = paths.toList(growable: false);
    batchCalls.add((paths: list, overwrite: overwriteExisting));
    final gate = batchGate;
    if (gate != null) return gate.future;
    final override = batchResultOverride;
    if (override != null) return override;
    var transcribed = 0;
    var skipped = 0;
    for (final path in list) {
      if (!overwriteExisting &&
          (transcriptForPath(path) ?? '').trim().isNotEmpty) {
        skipped++;
      } else {
        transcribed++;
      }
    }
    return BatchTranscriptionOutcome(
      transcribed: transcribed,
      skipped: skipped,
      failed: const <BatchTranscriptionFailure>[],
      remainingPaths: const <String>[],
      cancelled: false,
    );
  }

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);

  @override
  void dispose() {
    transcription.dispose();
    super.dispose();
  }
}
