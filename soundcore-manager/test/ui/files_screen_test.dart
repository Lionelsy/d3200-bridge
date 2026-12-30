import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/wifi_export_outcome.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/recording_presentation.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';
import '../support/wav_cleanup_fixtures.dart';
import '../support/notification_isolation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    installNotificationIsolation();
  });
  tearDown(clearNotificationIsolation);

  Finder iconButton(String tooltip) => find.byWidgetPredicate(
    (widget) => widget is IconButton && widget.tooltip == tooltip,
  );
  Finder row(String path) => find.byKey(ValueKey('recording-row-$path'));
  Finder deviceRow(int id) => find.byKey(ValueKey('device-recording-row-$id'));

  Future<void> pumpFiles(
    WidgetTester tester,
    RecorderController controller, {
    Size size = const Size(390, 844),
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
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: const Scaffold(body: FilesBody()),
        ),
      ),
    );
    await tester.pump();
  }

  /// Places the real workbench shell (68 pt header + bottom nav) around the
  /// library, so header/row budgets are measured against the shipping layout.
  Future<void> pumpShell(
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

  /// Counts local 72 pt rows fully inside the library viewport.
  int fullyVisibleLocalRows(WidgetTester tester) {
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

  /// The bounded header must stay scrollable: a `NeverScrollableScrollPhysics`
  /// header passes the "TabBar still visible" checks while making the error
  /// card / storage / WAV action unreachable below the 45 % clamp.
  void expectHeaderScrollable(WidgetTester tester) {
    final header = find.byKey(const ValueKey('files-header-scroll'));
    expect(header, findsOneWidget);
    expect(
      tester.widget<SingleChildScrollView>(header).physics,
      isNot(isA<NeverScrollableScrollPhysics>()),
      reason: 'the clamped header must remain a scrollable viewport',
    );
  }

  testWidgets('compact rows open a detail page without expanding the library', (
    tester,
  ) async {
    const path = '/tmp/1783917051.wav';
    final controller = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path]
      ..transcriptsByPath[path] = List.generate(
        100,
        (i) => '第 $i 段转写文本',
      ).join('\n');
    addTearDown(controller.dispose);
    await pumpFiles(tester, controller);
    final preview = tester.widget<Text>(
      find.byKey(const ValueKey('recording-preview-$path')),
    );
    expect(preview.maxLines, 1);
    expect(find.byTooltip('更多操作'), findsNothing);
    expect(find.byType(SurfaceCard), findsNothing);
    await tester.tap(find.byKey(const ValueKey('recording-row-$path')));
    await tester.pumpAndSettle();
    expect(find.byTooltip('更多操作'), findsOneWidget);
    expect(find.byTooltip('复制原文'), findsOneWidget);
    expect(find.text('第 0 段转写文本'), findsOneWidget);
    expect(find.text('第 99 段转写文本'), findsNothing);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('recording-preview-$path')),
      findsOneWidget,
    );
  });

  testWidgets('position ticks never recompute the local library', (
    tester,
  ) async {
    const first = '/tmp/p2_1783917101.wav';
    const second = '/tmp/p2_1783917102.wav';
    final sources = _PlaybackSources();
    final c = _PositionCountingController(playbackStreams: sources.streams)
      ..exportedPaths = [first, second]
      ..transcriptsByPath[first] = '第一段的转写文本'
      ..transcriptsByPath[second] = '第二段的转写文本';
    addTearDown(c.dispose);
    addTearDown(sources.close);
    await pumpFiles(tester, c);
    expect(row(first), findsOneWidget);
    expect(row(second), findsOneWidget);

    // Count only the ticks: the initial row build has already happened.
    c.recordingViews = 0;
    for (var i = 1; i <= 10; i++) {
      sources.position.add(Duration(milliseconds: 120 * i));
      // First pump delivers the stream event, second rebuilds if anything was
      // marked dirty (nothing should be, for a position-only update).
      await tester.pump();
      await tester.pump();
    }
    expect(
      c.recordingViews,
      0,
      reason:
          'a position tick must not rebuild the local list: each build '
          're-filters/sorts the catalogue and re-renders every visible row',
    );

    // Positive control: a real controller notify still rebuilds the rows.
    c.recordingViews = 0;
    c.notifyListeners();
    await tester.pump();
    expect(
      c.recordingViews,
      greaterThanOrEqualTo(1),
      reason: 'the counter must still see ordinary state edges',
    );
  });

  testWidgets(
    'device download stays available while another file auto transfers',
    (tester) async {
      final c = _AutoTransferController();
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await tester.tap(find.text('设备端 (2)'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(find.byTooltip('正在下载'), findsOneWidget);
      final download = iconButton('通过蓝牙下载');
      expect(tester.widget<IconButton>(download).onPressed, isNotNull);
      await tester.tap(download);
      await tester.pump();
      expect(c.downloadingFileId, 102);
    },
  );

  testWidgets(
    'auto-transfer startup window disables every delete entry point',
    (tester) async {
      final c = _AutoTransferStartupController();
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await tester.tap(find.text('设备端 (2)'));
      await tester.pumpAndSettle();

      // `autoTransferActive` is true while `phase` is not busy yet: the same
      // window the controller guard covers. No delete may be offered there.
      final wifi = find.widgetWithText(OutlinedButton, '通过 Wi-Fi 下载全部');
      expect(wifi, findsOneWidget);
      expect(tester.widget<OutlinedButton>(wifi).onPressed, isNull);
      expect(
        tester
            .widgetList<IconButton>(iconButton('在设备上删除'))
            .every((button) => button.onPressed == null),
        isTrue,
        reason: 'every row stays disabled during the startup window',
      );
      for (final id in const [201, 202]) {
        final row = tester.widget<InkWell>(
          find.byKey(ValueKey('device-recording-row-$id')),
        );
        expect(row.onLongPress, isNull);
      }

      // The rows cannot be tapped, so open selection mode directly.
      c.selecting = true;
      c.selectedFileIds.add(201);
      c.notifyListeners();
      await tester.pump();

      expect(
        find.byKey(const ValueKey('recording-selection-toolbar')),
        findsOneWidget,
      );
      for (final tooltip in const ['删除所选', '下载所选', '取消选择']) {
        expect(
          tester.widget<IconButton>(iconButton(tooltip)).onPressed,
          isNull,
          reason: '$tooltip must stay disabled',
        );
      }
      for (final label in const ['全选', '清空']) {
        expect(
          tester
              .widget<TextButton>(find.widgetWithText(TextButton, label))
              .onPressed,
          isNull,
          reason: '$label must stay disabled',
        );
      }
    },
  );

  testWidgets(
    'detail download shows progress and enables sharing while backlog continues',
    (tester) async {
      final c = _AutoTransferController();
      addTearDown(c.dispose);
      await tester.pumpWidget(
        ChangeNotifierProvider<RecorderController>.value(
          value: c,
          child: const MaterialApp(
            home: RecordingDetailScreen(
              reference: RecordingReference(fileId: 102),
            ),
          ),
        ),
      );
      expect(tester.widget<IconButton>(iconButton('分享录音')).onPressed, isNull);
      await tester.tap(find.text('下载录音'));
      await tester.pump();
      expect(c.downloadingFileId, 102);
      expect(find.text('下载中…'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      c.finishDownload();
      await tester.pump();
      expect(c.autoTransferActive, isTrue);
      expect(find.text('下载中…'), findsNothing);
      expect(
        tester.widget<IconButton>(iconButton('分享录音')).onPressed,
        isNotNull,
      );
      await tester.tap(find.byTooltip('更多操作'));
      await tester.pump();
      expect(
        tester
            .widget<PopupMenuItem<String>>(
              find.ancestor(
                of: find.text('保存录音'),
                matching: find.byType(PopupMenuItem<String>),
              ),
            )
            .enabled,
        isTrue,
      );
    },
  );

  for (final device in [false, true]) {
    for (final populated in [false, true]) {
      testWidgets(
        'pull refreshes ${device ? 'device' : 'local'} ${populated ? 'short' : 'empty'} list',
        (tester) async {
          final c = _RefreshRecorderController()..connected = true;
          if (populated) {
            c.exportedPaths = ['/tmp/1783917051.wav'];
            c.files = [OfflineFileEntry(fileId: 1783917051, sizeBytes: 160)];
          }
          addTearDown(c.dispose);
          await pumpFiles(tester, c);
          if (device) {
            await tester.tap(find.text(populated ? '设备端 (1)' : '设备端'));
            await tester.pumpAndSettle();
          }
          expect(find.byTooltip('刷新'), findsNothing);
          expect(find.text('获取列表'), findsNothing);
          final refresh = find.byKey(
            ValueKey(
              device ? 'device-recordings-refresh' : 'local-recordings-refresh',
            ),
          );
          await tester.drag(refresh, const Offset(0, 350));
          await tester.pump();
          await tester.pump(const Duration(seconds: 1));
          expect(c.deviceRefreshes, device ? 1 : 0);
          expect(c.localRefreshes, device ? 0 : 1);
          expect(find.byType(RefreshProgressIndicator), findsOneWidget);
          c.finished.complete();
          await tester.pumpAndSettle();
          expect(find.byType(RefreshProgressIndicator), findsNothing);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets(
    'download-all action is absent when every device recording is local',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync(
        'files_download_all_',
      );
      addTearDown(() {
        try {
          directory.deleteSync(recursive: true);
        } catch (_) {}
      });
      // `sizeBytes: 160` is 8 frames = 160 ms. A merely non-empty file is no
      // longer a local copy; only a duration-exact WAV is.
      final path = writeWavOnly(directory, 1783917051, frames: 8);
      final c = RecorderController(loadPersistedState: false)
        ..connected = true
        ..exportedPaths = [path]
        ..files = [OfflineFileEntry(fileId: 1783917051, sizeBytes: 160)]
        ..localPathsByFileId[1783917051] = path;
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await tester.tap(find.text('设备端 (1)'));
      await tester.pumpAndSettle();
      expect(find.text('全部已下载'), findsNothing);
      expect(find.text('通过 Wi-Fi 下载全部'), findsNothing);
      expect(find.byTooltip('刷新'), findsNothing);
    },
  );

  testWidgets(
    'only a raw .opus.bin still offers both device download entry points',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync('files_opus_bin_');
      addTearDown(() {
        try {
          directory.deleteSync(recursive: true);
        } catch (_) {}
      });
      // Length-equal on purpose: even 1280 bytes of raw ciphertext must not
      // pass for the 160 list units the device reports.
      final path = (File(
        '${directory.path}/1783917051.opus.bin',
      )..writeAsBytesSync(opusPayload(8))).path;
      final c = RecorderController(loadPersistedState: false)
        ..connected = true
        ..exportedPaths = [path]
        ..files = [OfflineFileEntry(fileId: 1783917051, sizeBytes: 160)]
        ..localPathsByFileId[1783917051] = path;
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await tester.tap(find.text('设备端 (1)'));
      await tester.pumpAndSettle();

      // A raw fallback must not count as a saved local copy: the user still
      // needs a decrypted/playable download, so both entries stay available.
      final wifi = find.widgetWithText(OutlinedButton, '通过 Wi-Fi 下载全部');
      expect(wifi, findsOneWidget);
      expect(tester.widget<OutlinedButton>(wifi).onPressed, isNotNull);
      final download = iconButton('通过蓝牙下载');
      expect(download, findsOneWidget);
      expect(tester.widget<IconButton>(download).onPressed, isNotNull);
      expect(find.textContaining('· 已下载'), findsNothing);
    },
  );

  testWidgets('an exact .opus marks the device row downloaded and locks its '
      'download', (tester) async {
    final directory = Directory.systemTemp.createTempSync('files_exact_opus_');
    addTearDown(() {
      try {
        directory.deleteSync(recursive: true);
      } catch (_) {}
    });
    const id = 1783917061;
    // `sizeBytes: 160` = 8 frames = 1280 payload bytes.
    final path = (File(
      '${directory.path}/$id.opus',
    )..writeAsBytesSync(opusPayload(8))).path;
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..exportedPaths = [path]
      ..files = [OfflineFileEntry(fileId: id, sizeBytes: 160)]
      ..localPathsByFileId[id] = path;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();

    expect(find.textContaining('· 已下载'), findsOneWidget);
    final done = iconButton('已下载');
    expect(done, findsOneWidget);
    expect(tester.widget<IconButton>(done).onPressed, isNull);
    expect(iconButton('通过蓝牙下载'), findsNothing);
    // Nothing is missing, so the Wi-Fi batch entry is absent.
    expect(find.text('通过 Wi-Fi 下载全部'), findsNothing);

    // The same exact check backs the delete dialog.
    await tester.tap(find.byTooltip('在设备上删除'));
    await tester.pumpAndSettle();
    expect(find.textContaining('本地已保存副本'), findsOneWidget);
    expect(find.textContaining('尚未保存到本地'), findsNothing);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  testWidgets('truncated .opus and 20-byte WAV keep download and Wi-Fi entry '
      'points', (tester) async {
    final directory = Directory.systemTemp.createTempSync('files_partial_');
    addTearDown(() {
      try {
        directory.deleteSync(recursive: true);
      } catch (_) {}
    });
    const truncatedId = 1783917071;
    const stubId = 1783917072;
    final truncated = File('${directory.path}/$truncatedId.opus')
      ..writeAsBytesSync(opusPayload(8).sublist(0, 1279));
    final stub = File('${directory.path}/$stubId.wav')
      ..writeAsBytesSync(_wavStubBytes(20));
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..exportedPaths = [truncated.path, stub.path]
      ..files = [
        OfflineFileEntry(fileId: truncatedId, sizeBytes: 160),
        OfflineFileEntry(fileId: stubId, sizeBytes: 160),
      ]
      ..localPathsByFileId[truncatedId] = truncated.path
      ..localPathsByFileId[stubId] = stub.path;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (2)'));
    await tester.pumpAndSettle();

    expect(find.textContaining('· 已下载'), findsNothing);
    final downloads = tester
        .widgetList<IconButton>(iconButton('通过蓝牙下载'))
        .toList();
    expect(downloads, hasLength(2));
    expect(downloads.every((button) => button.onPressed != null), isTrue);
    final wifi = find.widgetWithText(OutlinedButton, '通过 Wi-Fi 下载全部');
    expect(wifi, findsOneWidget);
    expect(tester.widget<OutlinedButton>(wifi).onPressed, isNotNull);
    expect(c.unexportedFiles.map((file) => file.fileId).toSet(), {
      truncatedId,
      stubId,
    });
  });

  testWidgets('the 已下载 marker follows file deletion and list refresh', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('files_cache_');
    addTearDown(() {
      try {
        directory.deleteSync(recursive: true);
      } catch (_) {}
    });
    const id = 1783917081;
    final path = File('${directory.path}/$id.opus')
      ..writeAsBytesSync(opusPayload(8));
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..exportedPaths = [path.path]
      ..files = [OfflineFileEntry(fileId: id, sizeBytes: 160)]
      ..localPathsByFileId[id] = path.path;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();

    expect(find.textContaining('· 已下载'), findsOneWidget);
    expect(find.text('通过 Wi-Fi 下载全部'), findsNothing);

    // Removed outside the app: the stale registry entry must stop promising a
    // copy, and the download entries return.
    path.deleteSync();
    c.notifyListeners();
    await tester.pump();
    expect(find.textContaining('· 已下载'), findsNothing);
    expect(
      tester.widget<IconButton>(iconButton('通过蓝牙下载')).onPressed,
      isNotNull,
    );
    expect(find.text('通过 Wi-Fi 下载全部'), findsOneWidget);

    // A later refresh sees the exact file again.
    path.writeAsBytesSync(opusPayload(8));
    path.setLastModifiedSync(DateTime(2026, 1, 1, 12));
    c.notifyListeners();
    await tester.pump();
    expect(find.textContaining('· 已下载'), findsOneWidget);
    expect(find.text('通过 Wi-Fi 下载全部'), findsNothing);

    // The list refresh reports 40 ms (320 B) while the local file is 160 B.
    c.files = [OfflineFileEntry(fileId: id, sizeBytes: 320)];
    c.notifyListeners();
    await tester.pump();
    expect(find.textContaining('· 已下载'), findsNothing);
    expect(find.text('通过 Wi-Fi 下载全部'), findsOneWidget);

    // The mirror catches up; the label returns without a restart.
    path.writeAsBytesSync(opusPayload(16));
    path.setLastModifiedSync(DateTime(2026, 1, 2));
    c.notifyListeners();
    await tester.pump();
    expect(find.textContaining('· 已下载'), findsOneWidget);
  });

  testWidgets('a finished WAV conversion flips the device row to 已下载', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('files_convert_');
    addTearDown(() {
      try {
        directory.deleteSync(recursive: true);
      } catch (_) {}
    });
    const id = 1783917101;
    final valid = wavForOpus(8 * opusFrameBytes); // 160 ms, matching 160 units
    final path = File('${directory.path}/$id.wav')
      ..writeAsBytesSync(List<int>.filled(valid.length, 0))
      ..setLastModifiedSync(DateTime(2026, 1, 1, 12));
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..exportedPaths = [path.path]
      ..files = [OfflineFileEntry(fileId: id, sizeBytes: 160)]
      ..localPathsByFileId[id] = path.path;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();

    expect(find.textContaining('· 已下载'), findsNothing);
    expect(find.text('通过 Wi-Fi 下载全部'), findsOneWidget);

    // The conversion writes a readable header; the length stays the same and
    // only the mtime moves, so a length-only cache would miss it.
    path
      ..writeAsBytesSync(valid)
      ..setLastModifiedSync(DateTime(2026, 1, 1, 12, 0, 5));
    c.notifyListeners();
    await tester.pump();

    expect(find.textContaining('· 已下载'), findsOneWidget);
    expect(tester.widget<IconButton>(iconButton('已下载')).onPressed, isNull);
    expect(find.text('通过 Wi-Fi 下载全部'), findsNothing);
  });

  testWidgets('batch device delete counts exact and incomplete copies '
      'separately', (tester) async {
    final directory = Directory.systemTemp.createTempSync('files_batch_exact_');
    addTearDown(() {
      try {
        directory.deleteSync(recursive: true);
      } catch (_) {}
    });
    const exactId = 1783917091;
    const truncatedId = 1783917092;
    final exact = File('${directory.path}/$exactId.opus')
      ..writeAsBytesSync(opusPayload(8));
    final truncated = File('${directory.path}/$truncatedId.opus')
      ..writeAsBytesSync(opusPayload(8).sublist(0, 1279));
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..files = [
        OfflineFileEntry(fileId: exactId, sizeBytes: 160),
        OfflineFileEntry(fileId: truncatedId, sizeBytes: 160),
      ]
      ..selecting = true;
    c.selectedFileIds.addAll([exactId, truncatedId]);
    c.localPathsByFileId[exactId] = exact.path;
    c.localPathsByFileId[truncatedId] = truncated.path;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (2)'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('删除所选'));
    await tester.pumpAndSettle();
    expect(find.text('删除设备端录音？'), findsOneWidget);
    expect(find.textContaining('其中 1 个尚未保存到本地，删除后无法恢复'), findsOneWidget);
    expect(find.textContaining('本地已保存的 1 个不受影响'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('删除设备端录音？'), findsNothing);
    expect(c.files, hasLength(2));
  });

  testWidgets('speaker names use one menu action and update the recording', (
    tester,
  ) async {
    const path = '/tmp/1783917051.wav';
    final controller = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path]
      ..transcriptsByPath[path] = '说话人 1：第一句话\n说话人 2：第二句话';
    addTearDown(controller.dispose);
    await pumpFiles(tester, controller);
    await tester.tap(find.byKey(const ValueKey('recording-row-$path')));
    await tester.pumpAndSettle();
    expect(find.byType(ActionChip), findsNothing);
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('说话人姓名'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('说话人 1'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('speaker-name-input')),
      '张三：',
    );
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(controller.transcriptForPath(path), startsWith('张三：第一句话'));
    expect(find.text('张三：第一句话'), findsOneWidget);
  });

  for (final variant in [
    (const Size(393, 852), 1.0),
    (const Size(320, 740), 2.0),
  ]) {
    testWidgets(
      'long press selects rows and keeps batch actions inline at ${variant.$2}x',
      (tester) async {
        const path = '/tmp/1783917051.wav';
        final c = RecorderController(loadPersistedState: false)
          ..connected = true
          ..exportedPaths = [path]
          ..files = [
            OfflineFileEntry(fileId: 1783917051, sizeBytes: 160),
            OfflineFileEntry(fileId: 1783917052, sizeBytes: 160),
          ];
        addTearDown(c.dispose);
        await pumpFiles(tester, c, size: variant.$1, scale: variant.$2);
        expect(find.text('批量管理'), findsNothing);
        await tester.longPress(
          find.byKey(const ValueKey('recording-row-$path')),
        );
        await tester.pumpAndSettle();
        expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isTrue);
        expect(find.byTooltip('更多操作'), findsNothing);
        expect(find.text('保存所选'), findsNothing);
        expect(find.text('删除所选'), findsNothing);
        final save = find.byTooltip('保存所选');
        final delete = find.byTooltip('删除所选');
        final cancel = find.byTooltip('取消选择');
        expect(tester.getCenter(save).dy, tester.getCenter(cancel).dy);
        expect(tester.getCenter(delete).dy, tester.getCenter(cancel).dy);
        expect(
          tester.getSize(save).width,
          greaterThanOrEqualTo(variant.$2 > 1 ? 40 : 48),
        );
        expect(tester.getSize(save).height, greaterThanOrEqualTo(48));
        expect(tester.takeException(), isNull);
        // Repeating the gesture retains the selected row; it never opens detail.
        await tester.longPress(
          find.byKey(const ValueKey('recording-row-$path')),
        );
        await tester.pumpAndSettle();
        expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isTrue);
        final compact = variant.$2 > 1;
        await tester.tap(compact ? find.byTooltip('清空') : find.text('清空'));
        await tester.pumpAndSettle();
        expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isFalse);
        expect(
          tester
              .widget<IconButton>(
                find.widgetWithIcon(IconButton, Icons.save_alt_rounded),
              )
              .onPressed,
          isNull,
        );
        await tester.tap(compact ? find.byTooltip('全选') : find.text('全选'));
        await tester.pumpAndSettle();
        expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isTrue);
        await tester.tap(cancel);
        await tester.tap(find.text('设备端 (2)'));
        await tester.pumpAndSettle();
        expect(find.text('批量管理'), findsNothing);
        await tester.longPress(
          find.byKey(const ValueKey('device-recording-row-1783917051')),
        );
        await tester.pumpAndSettle();
        expect(c.selectedFileIds, {1783917051});
        await tester.tap(compact ? find.byTooltip('全选') : find.text('全选'));
        await tester.pumpAndSettle();
        expect(c.selectedFileIds, {1783917051, 1783917052});
        expect(
          tester.getCenter(find.byTooltip('下载所选')).dy,
          tester.getCenter(find.byTooltip('删除所选')).dy,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'historical transcript without audio stays readable and copyable',
    (tester) async {
      const path = '/tmp/1783917051.wav';
      final controller = RecorderController(loadPersistedState: false)
        ..exportedPaths = [path]
        ..transcriptsByPath[path] = '说话人 1：你好<end>说话人 2：欢迎'
        ..speakerAliasesByPath[path] = {'1': '张三'};
      addTearDown(controller.dispose);
      await pumpFiles(tester, controller);
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      final preview = tester.widget<Text>(
        find.byKey(const ValueKey('recording-preview-$path')),
      );
      expect(preview.data, '张三：你好\n说话人 2：欢迎');
      expect(find.text('--:--'), findsOneWidget);
      expect(find.text(AppL10n.current.recordingRowHasTranscript), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('recording-row-$path')));
      await tester.pumpAndSettle();
      expect(find.textContaining('张三：你好'), findsOneWidget);
      expect(find.byTooltip('复制原文'), findsOneWidget);
      await tester.tap(find.byTooltip('复制原文'));
      await tester.pumpAndSettle();
      expect(copied, '张三：你好\n说话人 2：欢迎');
      expect(find.text('已复制原文'), findsOneWidget);

      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      expect(find.text('重新转写'), findsNothing);
      expect(find.text('翻译'), findsNothing);
      expect(find.text('重命名'), findsOneWidget);
      expect(find.text('保存录音'), findsOneWidget);
    },
  );

  testWidgets('an unlocked recording shows a saving status then clears', (
    tester,
  ) async {
    const path = '/tmp/1783917052.wav';
    final controller = RecorderController(loadPersistedState: false)
      ..recording = true
      ..realtimeState = const RealtimeStreamState(
        active: true,
        fileId: 1783917052,
      )
      ..exportedPaths = [path];
    addTearDown(controller.dispose);
    await pumpFiles(tester, controller);

    expect(find.text('--:--'), findsOneWidget);
    expect(find.text(AppL10n.current.commonSaving), findsOneWidget);

    controller
      ..recording = false
      ..realtimeState = const RealtimeStreamState()
      ..notifyListeners();
    await tester.pump();
    expect(find.text(AppL10n.current.commonSaving), findsNothing);
    expect(find.text('--:--'), findsOneWidget);
  });

  test(
    'share payload always includes audio and includes transcript when set',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'anker-recorder-share-test-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final stem = DateTime.now().microsecondsSinceEpoch;
      final audio = File('${directory.path}/$stem.wav');
      await audio.writeAsBytes([1, 2, 3]);

      final controller = RecorderController(loadPersistedState: false)
        ..transcriptsByPath[audio.path] = '说话人 1：第一行<end>说话人 1：第二行'
        ..speakerAliasesByPath[audio.path] = {'1': '张三'};
      addTearDown(controller.dispose);

      final paths = await controller.prepareLocalSharePaths([audio.path]);
      addTearDown(() => File(paths.last).delete());

      expect(paths.first, audio.path);
      expect(paths, hasLength(2));
      expect(await File(paths.last).readAsString(), '张三：第一行\n张三：第二行');
      // The transcript sidecar belongs to this test file's isolated root,
      // never to a shared systemTemp/AnkerRecorder/share.
      expect(
        isInsideAppTestRoot(paths.last),
        isTrue,
        reason: 'share sidecars must stay inside the per-file test root',
      );
      expect(
        File(paths.last).parent.path,
        (await appTestShareDir()).path,
        reason: 'sidecars are written to AppPaths.shareDirectory()',
      );
    },
  );

  testWidgets('local list loading/failure never replaces existing rows', (
    tester,
  ) async {
    const path = '/tmp/1783917051_保留.wav';
    final c = _LifecycleController()
      ..connected = true
      ..exportedPaths = [path]
      ..localLibraryLoaded = false
      ..localLibraryLoadFailed = true;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    // Non-empty data wins over the lifecycle hint: no spinner wipes the list.
    expect(row(path), findsOneWidget);
    expect(find.byKey(const ValueKey('local-list-loading')), findsNothing);
    expect(find.text('无法读取本地录音'), findsNothing);

    c
      ..exportedPaths.clear()
      ..notifyListeners();
    await tester.pump();
    expect(find.byKey(const ValueKey('local-list-loading')), findsOneWidget);
    expect(find.text('正在读取本地录音…'), findsOneWidget);

    c
      ..localLibraryLoaded = true
      ..localLibraryLoadFailed = true
      ..notifyListeners();
    await tester.pump();
    expect(find.text('无法读取本地录音'), findsOneWidget);
    expect(find.text('本地目录暂时不可用，请重试。'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('retry-local-list')));
    expect(c.localRefreshes, 1);

    c
      ..localLibraryLoadFailed = false
      ..notifyListeners();
    await tester.pump();
    expect(find.text('暂无本地录音'), findsOneWidget);
    expect(find.text('用设备开始录音，或在「设备端」下载已有录音。'), findsOneWidget);
  });

  testWidgets('device list loading/failure never replaces existing rows', (
    tester,
  ) async {
    final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final c = _LifecycleController()
      ..connected = true
      ..files = [file]
      ..deviceLibraryLoaded = false
      ..deviceLibraryLoadFailed = true;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();

    expect(deviceRow(file.fileId), findsOneWidget);
    expect(find.byKey(const ValueKey('device-list-loading')), findsNothing);
    expect(find.text('无法获取录音列表'), findsNothing);

    c
      ..files.clear()
      ..notifyListeners();
    await tester.pump();
    expect(find.byKey(const ValueKey('device-list-loading')), findsOneWidget);
    expect(find.text('正在获取录音列表…'), findsOneWidget);

    c
      ..deviceLibraryLoaded = true
      ..notifyListeners();
    await tester.pump();
    expect(find.text('无法获取录音列表'), findsOneWidget);
    expect(find.text('请检查设备连接后重试，或下拉刷新。'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('retry-device-list')));
    expect(c.deviceRefreshes, 1);

    c
      ..deviceLibraryLoadFailed = false
      ..notifyListeners();
    await tester.pump();
    expect(find.text('设备上暂无录音'), findsOneWidget);
    expect(find.text('下拉刷新录音列表。'), findsOneWidget);
  });

  testWidgets('a dropped take keeps its local mirror locked and its session', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync(
      'unknown_mirror_',
    );
    addTearDown(() => directory.deleteSync(recursive: true));
    final ble = _DropBle();
    addTearDown(ble.dispose);
    final c =
        RecorderController(
            loadPersistedState: false,
            ble: ble,
            deviceStartProbeTimeout: const Duration(milliseconds: 40),
          )
          ..encryptReady = true
          ..connected = true;
    addTearDown(c.dispose);
    final fileId =
        DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
        1000;
    final path = '${directory.path}/$fileId.opus';
    File(path).writeAsBytesSync(List<int>.filled(320, 0xab));

    await tester.runAsync(() async {
      await c.startRecord();
      c.handleRealtimeStateForTesting(
        RealtimeStreamState(
          active: true,
          fileId: fileId,
          path: path,
          bytesReceived: 320,
        ),
      );
      await _until(
        () => c.currentRecordingReference?.path == path,
        reason: 'the mirror is bound to the current take',
      );
      expect(c.exportedPaths, contains(path));

      ble.emitConnection(false);
      await _until(
        () => !c.connected && c.deviceTakeMayBeOpen,
        reason: 'the live take dropped into the unknown state',
      );
      expect(c.currentRecordingReference, isNotNull);
    });

    await pumpFiles(tester, c);
    expect(find.textContaining('录音状态待确认'), findsOneWidget);

    // Long-press must not enter selection/delete for the unresolved mirror.
    await tester.longPress(row(path));
    await tester.pump();
    expect(find.text('删除所选录音？'), findsNothing);

    final result = await tester.runAsync(() => c.deleteLocalExports([path]));
    expect(result, isNotNull);
    expect(result!.deleted, 0);
    expect(result.failed.single, contains('录音状态待确认'));
    expect(File(path).existsSync(), isTrue);
    expect(c.exportedPaths, contains(path));

    // The session survives, so the shell's activity bar entry remains.
    final current = c.currentRecordingReference;
    expect(current, isNotNull);
    expect(
      shouldShowActiveRecordingBar(
        c.recordingView(current!),
        unknown: c.deviceTakeMayBeOpen,
      ),
      isTrue,
    );
  });

  testWidgets('unknown device take closes every download/delete entry', (
    tester,
  ) async {
    final first = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final second = OfflineFileEntry(fileId: 1700000100, sizeBytes: 160);
    final c = _UnknownTakeController()
      ..connected = true
      ..unknownTake = true
      ..files = [first, second];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (2)'));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('device-unknown-take-banner')),
      findsOneWidget,
    );
    expect(find.text('录音状态待确认：请先结束录音，确认设备状态后再下载或删除设备端录音。'), findsOneWidget);
    expect(
      tester
          .widget<OutlinedButton>(
            find.widgetWithText(OutlinedButton, '通过 Wi-Fi 下载全部'),
          )
          .onPressed,
      isNull,
    );
    for (final tooltip in const ['在设备上删除', '通过蓝牙下载']) {
      final buttons = tester
          .widgetList<IconButton>(iconButton(tooltip))
          .toList();
      expect(buttons, hasLength(2));
      expect(
        buttons.every((button) => button.onPressed == null),
        isTrue,
        reason: '$tooltip must stay closed while the take is unresolved',
      );
    }
    // Row selection is non-destructive, but every destructive/download entry
    // (including the batch toolbar) stays closed until the take is resolved.
    c
      ..selecting = true
      ..selectedFileIds.addAll([first.fileId, second.fileId])
      ..notifyListeners();
    await tester.pump();
    expect(tester.widget<IconButton>(iconButton('下载所选')).onPressed, isNull);
    expect(tester.widget<IconButton>(iconButton('删除所选')).onPressed, isNull);
  });

  testWidgets(
    'fileProcessingBusy blocks batch actions but not one row delete',
    (tester) async {
      final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
      final c = RecorderController(loadPersistedState: false)
        ..connected = true
        ..files = [file]
        // A live/finalizing local take for a different file:
        // `fileProcessingBusy`, no busy phase.
        ..realtimeState = const RealtimeStreamState(
          active: true,
          fileId: 1700000001,
        );
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await tester.tap(find.text('设备端 (1)'));
      await tester.pumpAndSettle();

      expect(c.fileProcessingBusy, isTrue);
      expect(
        tester
            .widget<OutlinedButton>(
              find.widgetWithText(OutlinedButton, '通过 Wi-Fi 下载全部'),
            )
            .onPressed,
        isNull,
      );
      // The row itself is not part of the in-flight take: its single-row
      // delete stays open (keeping the existing single-row behaviour).
      final delete = tester.widget<IconButton>(iconButton('在设备上删除'));
      expect(delete.onPressed, isNotNull);

      c
        ..selecting = true
        ..selectedFileIds.add(file.fileId)
        ..notifyListeners();
      await tester.pump();
      expect(tester.widget<IconButton>(iconButton('下载所选')).onPressed, isNull);
      expect(
        tester.widget<IconButton>(iconButton('删除所选')).onPressed,
        isNull,
        reason: 'every device batch write is closed during local processing',
      );
    },
  );

  testWidgets('recording closes device batch delete but keeps the row delete', (
    tester,
  ) async {
    final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
    final c = RecorderController(loadPersistedState: false)
      ..connected = true
      ..files = [file]
      ..recording = true;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();

    expect(c.fileProcessingBusy, isTrue);
    // A single row that is not bound to the active take keeps its own
    // delete; only the batch write is closed.
    expect(
      tester.widget<IconButton>(iconButton('在设备上删除')).onPressed,
      isNotNull,
    );

    c
      ..selecting = true
      ..selectedFileIds.add(file.fileId)
      ..notifyListeners();
    await tester.pump();
    expect(tester.widget<IconButton>(iconButton('删除所选')).onPressed, isNull);
  });

  test(
    'device batch delete refuses the whole batch during local processing',
    () async {
      final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
      final c = RecorderController(loadPersistedState: false)
        ..connected = true
        ..files = [file]
        ..recording = true;
      addTearDown(c.dispose);

      final outcome = await c.deleteDeviceFilesConfirmed([file.fileId]);

      expect(outcome.deleted, 0);
      expect(outcome.failed, [file.fileId]);
      expect(outcome.results.single.failure, DeviceDeleteFailure.locked);
      expect(c.files.map((entry) => entry.fileId), [file.fileId]);
      expect(c.errorMessage, '录音保存后再删除');
    },
  );

  testWidgets('export banner only reports verified paths, never raw saves', (
    tester,
  ) async {
    final c = RecorderController(loadPersistedState: false);
    addTearDown(c.dispose);
    c.exportProgress = ExportProgress(
      phase: ExportPhase.done,
      message: '导出完成但没有完整文件',
      savedPaths: const ['/tmp/1700000000.opus.bin'],
    );
    await pumpFiles(tester, c);

    expect(find.byKey(const ValueKey('files-export-banner')), findsOneWidget);
    expect(find.text('正在校验文件完整性…'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('files-export-saved-paths')),
      findsNothing,
    );
    expect(find.textContaining('1700000000.opus.bin'), findsNothing);

    c
      ..wifiExportVerified = true
      ..wifiExportSavedPaths = const [
        '/tmp/a.wav',
        '/tmp/b.wav',
        '/tmp/c.wav',
        '/tmp/d.wav',
      ]
      ..notifyListeners();
    await tester.pump();
    expect(
      find.byKey(const ValueKey('files-export-saved-paths')),
      findsOneWidget,
    );
    expect(find.textContaining('a.wav, b.wav, c.wav 等 4 个'), findsOneWidget);
    expect(find.text('正在校验文件完整性…'), findsNothing);

    // An all-rejected transfer is an error, never a completion word.
    c.exportProgress = ExportProgress(
      phase: ExportPhase.error,
      message: '导出完成但没有完整文件',
      error: '没有可用的导出文件，请重试',
      savedPaths: const ['/tmp/e.opus.bin'],
    );
    c.notifyListeners();
    await tester.pump();
    expect(find.text('导出未完成'), findsOneWidget);
    expect(find.text('导出完成但没有完整文件'), findsNothing);
    expect(find.text('没有可用的导出文件，请重试'), findsOneWidget);

    await tester.tap(find.byTooltip('关闭'));
    await tester.pump();
    expect(find.byKey(const ValueKey('files-export-banner')), findsNothing);
  });

  testWidgets('Wi-Fi sheet closes with a verified saved count', (tester) async {
    final c = _WifiExportController()
      ..connected = true
      ..files = [OfflineFileEntry(fileId: 1700000000, sizeBytes: 160)];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('通过 Wi-Fi 下载全部'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Wi‑Fi 导出'), findsOneWidget);
    expect(find.byKey(const ValueKey('wifi-export-primary')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('wifi-export-primary')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(c.continueCalls, 1);
    expect(find.text('已保存 1 个文件'), findsOneWidget);
    expect(find.text('Wi‑Fi 导出'), findsNothing);
    // The Files banner now uses the verified list from the controller.
    expect(find.textContaining('1700000000.wav'), findsOneWidget);
  });

  testWidgets('copying one hotspot field confirms the copy', (tester) async {
    final c = _WifiExportController()
      ..connected = true
      ..files = [OfflineFileEntry(fileId: 1700000000, sizeBytes: 160)];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('通过 Wi-Fi 下载全部'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Wi‑Fi 导出'), findsOneWidget);

    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    // The sheet offers one copy button per credential row; the first one is
    // the SSID.
    expect(find.byType(SnackBar), findsNothing);
    await tester.tap(find.byTooltip('复制 SSID'));
    await tester.pump();
    expect(copied, ['WiFi-test']);
    expect(
      find.byType(SnackBar),
      findsOneWidget,
      reason: 'a single-field copy must confirm itself, unlike a silent write',
    );
    expect(find.text('已复制 SSID 与密码'), findsNothing);

    // The password row copies its own value and confirms again.
    await tester.tap(find.byTooltip('复制密码'));
    await tester.pump();
    expect(copied, ['WiFi-test', '12345678']);
    expect(find.byType(SnackBar), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Wi-Fi sheet keeps an all-rejected transfer open with details', (
    tester,
  ) async {
    final c = _WifiExportController()
      ..rejectAll = true
      ..connected = true
      ..files = [OfflineFileEntry(fileId: 1700000000, sizeBytes: 160)];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await tester.tap(find.text('设备端 (1)'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('通过 Wi-Fi 下载全部'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const ValueKey('wifi-export-primary')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byKey(const ValueKey('wifi-result-title')), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.text('导出未完成'),
      ),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('wifi-export-error')), findsOneWidget);
    expect(find.text('本次导出没有保存任何文件。'), findsOneWidget);
    expect(find.text('1 个文件没有保存到本机。'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    expect(find.text('文件未能保存到本机，请重新导出。'), findsWidgets);
    expect(find.textContaining('未通过完整性校验：'), findsNothing);
    expect(find.text('查看详细信息（1）'), findsOneWidget);
    expect(find.text('1700000000.opus.bin'), findsNothing);
    expect(find.text('已保存 1 个文件'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('wifi-result-details-toggle')));
    await tester.pump();
    expect(find.text('1700000000.opus.bin'), findsOneWidget);
    expect(find.text('未保存到本机'), findsOneWidget);
    expect(find.text('已保存 1 个文件'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('wifi-export-close')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.text('导出未完成'), findsNothing);
    expect(c.exportProgress.phase, ExportPhase.idle);
  });

  testWidgets('the error banner is the first card in the library header', (
    tester,
  ) async {
    final c = _NoticeAndErrorController();
    addTearDown(c.dispose);
    await pumpFiles(tester, c);

    final error = find.byKey(const ValueKey('files-error-banner'));
    final notice = find.byKey(const ValueKey('auto-delete-notice'));
    final storage = find.byKey(const ValueKey('storage-overview'));
    expect(error, findsOneWidget);
    expect(notice, findsOneWidget);
    // The one-time disclosure can be ~200 pt tall; a real failure must not be
    // pushed below it.
    expect(tester.getTopLeft(error).dy, lessThan(tester.getTopLeft(notice).dy));
    expect(
      tester.getTopLeft(notice).dy,
      lessThan(tester.getTopLeft(storage).dy),
    );

    // Even on a short window the error card is on screen without scrolling.
    await pumpFiles(tester, c, size: const Size(900, 600));
    expect(
      tester.getBottomLeft(find.byKey(const ValueKey('files-error-banner'))).dy,
      lessThan(600),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'device row actions stay visible without hover and keep their space',
    (tester) async {
      final file = OfflineFileEntry(fileId: 1700000000, sizeBytes: 160);
      final c = RecorderController(loadPersistedState: false)
        ..connected = true
        ..files = [file];
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await tester.tap(find.text('设备端 (1)'));
      await tester.pumpAndSettle();

      // No opacity layer may hide the hit target: an invisible but clickable
      // button is exactly what the fix removed.
      expect(
        find.descendant(
          of: deviceRow(file.fileId),
          matching: find.byType(AnimatedOpacity),
        ),
        findsNothing,
      );
      expect(iconButton('通过蓝牙下载'), findsOneWidget);
      expect(iconButton('在设备上删除'), findsOneWidget);
      expect(
        tester.widget<IconButton>(iconButton('通过蓝牙下载')).onPressed,
        isNotNull,
      );
      expect(
        tester.widget<IconButton>(iconButton('在设备上删除')).onPressed,
        isNotNull,
      );
      final rowSize = tester.getSize(deviceRow(file.fileId));

      // The actions were already laid out at every opacity; showing them must
      // not reflow the row (the pointer stay is kept so the mouse path still
      // exercises the row's Material/InkWell).
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(deviceRow(file.fileId)));
      await tester.pumpAndSettle();
      expect(tester.getSize(deviceRow(file.fileId)), rowSize);
      expect(tester.takeException(), isNull);
    },
  );

  for (final variant in [
    (const Size(320, 740), 2.0),
    (const Size(1024, 900), 1.0),
  ]) {
    testWidgets(
      'library with 30 paths and a long error fits ${variant.$1} at ${variant.$2}x',
      (tester) async {
        final paths = [
          for (var i = 0; i < 30; i++)
            '/tmp/${1783917051 + i}_一段很长很长的录音名称用于检查布局.wav',
        ];
        final files = [
          for (var i = 0; i < 2; i++)
            OfflineFileEntry(fileId: 1700000000 + i, sizeBytes: 160),
        ];
        final c = RecorderController(loadPersistedState: false)
          ..connected = true
          ..exportedPaths = paths
          ..files = files
          ..errorMessage = List.filled(30, '后端返回了很长的错误信息。').join();
        addTearDown(c.dispose);
        await pumpFiles(tester, c, size: variant.$1, scale: variant.$2);

        expect(tester.takeException(), isNull);
        expect(find.byType(TabBar), findsOneWidget);
        expectHeaderScrollable(tester);
        // The header can scroll independently; the TabBar never leaves.
        await tester.drag(
          find.byKey(const ValueKey('files-header-scroll')),
          const Offset(0, -240),
        );
        await tester.pump();
        expect(find.byType(TabBar), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.tap(find.text('设备端 (2)'));
        await tester.pumpAndSettle();
        expect(deviceRow(1700000000), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('the worst-case header keeps two full library rows at 720x560', (
    tester,
  ) async {
    final c = _WorstHeaderController();
    addTearDown(c.dispose);
    await pumpShell(tester, c, size: const Size(720, 560));

    final files = find.byKey(const ValueKey('files'));
    final header = find.byKey(const ValueKey('files-header-scroll'));
    expect(files, findsOneWidget);
    expect(header, findsOneWidget);
    expectHeaderScrollable(tester);
    // Error + export + auto-delete notice + storage together may not take
    // more than 45 % of the library body, and the TabBar stays on screen.
    expect(
      tester.getSize(header).height,
      lessThanOrEqualTo(tester.getSize(files).height * 0.45 + 0.5),
    );
    expect(
      tester.getBottomLeft(find.byType(TabBar)).dy,
      lessThanOrEqualTo(560),
    );
    expect(fullyVisibleLocalRows(tester), greaterThanOrEqualTo(2));
    expect(find.byKey(const ValueKey('files-error-banner')), findsOneWidget);
    expect(find.byKey(const ValueKey('auto-delete-notice')), findsOneWidget);
    expect(find.byKey(const ValueKey('storage-overview')), findsOneWidget);
    // Keep the bridge banner out of this measurement: the budget is for the
    // library header, not for a second notice stacked above the library.
    expect(find.byKey(const ValueKey('workbench-bridge-notice')), findsNothing);
    // The default-input notice shares the same slot; measuring it here
    // would silently move the 45 % budget.
    expect(
      find.byKey(const ValueKey('workbench-default-input-notice')),
      findsNothing,
    );

    await tester.drag(header, const Offset(0, -240));
    await tester.pump();
    expect(find.byType(TabBar), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Adding the persistent local stale strip may cost one row (measured
    // 2 → 1) but the library must still show a full row and stay scrollable.
    c
      ..localLibraryLoadFailed = true
      ..notifyListeners();
    await tester.pump();
    expect(find.byKey(const ValueKey('local-list-stale')), findsOneWidget);
    expect(fullyVisibleLocalRows(tester), greaterThanOrEqualTo(1));
    final firstRow = find.byKey(
      ValueKey('recording-row-${c.exportedPaths.last}'),
    );
    expect(firstRow.hitTestable(), findsOneWidget);

    final scrollable = tester.state<ScrollableState>(
      find
          .descendant(
            of: find.byKey(const ValueKey('local-recordings-refresh')),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    final before = scrollable.position.pixels;
    scrollable.position.jumpTo(before + 120);
    await tester.pump();
    expect(scrollable.position.pixels, greaterThan(before));
    expect(tester.takeException(), isNull);
  });

  testWidgets('the worst-case header keeps three full rows at 1180x760', (
    tester,
  ) async {
    final c = _WorstHeaderController();
    addTearDown(c.dispose);
    await pumpShell(tester, c, size: const Size(1180, 760));

    expect(
      tester.getSize(find.byKey(const ValueKey('files'))).height,
      greaterThan(600),
    );
    expectHeaderScrollable(tester);
    expect(fullyVisibleLocalRows(tester), greaterThanOrEqualTo(3));
    expect(tester.takeException(), isNull);
  });

  testWidgets('the worst-case header is overflow-free at 720x560 with 2x', (
    tester,
  ) async {
    final c = _WorstHeaderController();
    addTearDown(c.dispose);
    await pumpShell(tester, c, size: const Size(720, 560), scale: 2);

    expect(tester.takeException(), isNull);
    expect(find.byType(TabBar), findsOneWidget);
    expectHeaderScrollable(tester);
    expect(
      tester.getBottomLeft(find.byType(TabBar)).dy,
      lessThanOrEqualTo(560),
    );
    expect(tester.getSize(find.byType(TabBarView)).height, greaterThan(0));
    expect(find.byKey(const ValueKey('files-error-banner')), findsOneWidget);
  });

  testWidgets(
    'bridge notice + worst-case header keep two full rows at 720x560 with 2x',
    (tester) async {
      final c = _WorstHeaderController();
      addTearDown(c.dispose);
      await pumpShell(tester, c, size: const Size(720, 560), scale: 2);

      // Starting keeps Home silent; switch to a ready-but-partial bridge so
      // The bridge notice shares the same 45 % header budget as the error/export
      // cards. The banner must not push the library below two full rows.
      c.bridgeHealth = const BridgeHealth.ready(
        engineAxis: BridgeAxisState.up,
      );
      c.notifyListeners();
      await tester.pump();

      expect(
        find.byKey(const ValueKey('workbench-bridge-notice')),
        findsOneWidget,
      );
      final files = find.byKey(const ValueKey('files'));
      final header = find.byKey(const ValueKey('files-header-scroll'));
      expect(
        tester.getSize(header).height,
        lessThanOrEqualTo(tester.getSize(files).height * 0.45 + 0.5),
      );
      expect(fullyVisibleLocalRows(tester), greaterThanOrEqualTo(2));
      expect(tester.takeException(), isNull);
    },
  );
}

class _WorstHeaderController extends RecorderController {
  _WorstHeaderController() : super(loadPersistedState: false) {
    connected = true;
    // Fixed starting health keeps the baseline measurement free of the bridge
    // notice; the combined-state test below switches it on inside the same
    // 45 % header budget.
    bridgeHealth = const BridgeHealth.starting();
    exportedPaths = [
      for (var i = 0; i < 20; i++)
        '/tmp/${1783917051 + i}_会议${i + 1}.wav',
    ];
    errorMessage = List.filled(30, '后端返回了很长的错误信息。').join();
    exportProgress = ExportProgress(phase: ExportPhase.transferring);
  }

  @override
  bool get shouldShowAutoDeleteNotice => true;

  /// HomeScreen asks on mount; never touch BLE from a layout fixture.
  @override
  Future<void> refreshFilesOnTabEnter() async {}
}

class _NoticeAndErrorController extends RecorderController {
  _NoticeAndErrorController() : super(loadPersistedState: false) {
    exportedPaths = ['/tmp/1783917051_会议.wav'];
    errorMessage = List.filled(8, '后端返回了很长的错误信息。').join();
  }

  @override
  bool get shouldShowAutoDeleteNotice => true;
}

class _AutoTransferController extends RecorderController {
  _AutoTransferController() : super(loadPersistedState: false) {
    connected = true;
    phase = AppPhase.busy;
    files = [
      OfflineFileEntry(fileId: 103, sizeBytes: 160),
      OfflineFileEntry(fileId: 102, sizeBytes: 160),
    ];
  }

  @override
  bool get autoTransferActive => true;
  @override
  int? get activeBleDownloadFileId => downloadingFileId ?? 103;
  @override
  Future<void> downloadFileOverBle(OfflineFileEntry file) async {
    downloadingFileId = file.fileId;
    notifyListeners();
  }

  void finishDownload() {
    final id = downloadingFileId!;
    final path = '/tmp/$id.wav';
    exportedPaths.add(path);
    localPathsByFileId[id] = path;
    downloadingFileId = null;
    notifyListeners();
  }
}

class _AutoTransferStartupController extends RecorderController {
  _AutoTransferStartupController() : super(loadPersistedState: false) {
    connected = true;
    // The startup window: autoTransferActive is already true, but the
    // controller has not raised phase=busy for the transfer yet.
    phase = AppPhase.ready;
    files = [
      OfflineFileEntry(fileId: 201, sizeBytes: 160),
      OfflineFileEntry(fileId: 202, sizeBytes: 160),
    ];
  }

  @override
  bool get autoTransferActive => true;
}

class _RefreshRecorderController extends RecorderController {
  _RefreshRecorderController() : super(loadPersistedState: false);
  final finished = Completer<void>();
  int localRefreshes = 0;
  int deviceRefreshes = 0;

  @override
  Future<void> refreshLocalFiles() {
    localRefreshes++;
    return finished.future;
  }

  @override
  Future<void> refreshDeviceFiles() {
    deviceRefreshes++;
    return finished.future;
  }
}

/// List lifecycle: the flags are observable and retries are wired.
class _LifecycleController extends RecorderController {
  _LifecycleController() : super(loadPersistedState: false);

  int localRefreshes = 0;
  int deviceRefreshes = 0;

  @override
  Future<void> refreshLocalFiles() async {
    localRefreshes++;
  }

  @override
  Future<void> refreshDeviceFiles() async {
    deviceRefreshes++;
  }
}

class _UnknownTakeController extends RecorderController {
  _UnknownTakeController() : super(loadPersistedState: false);

  bool unknownTake = false;

  @override
  bool get deviceTakeMayBeOpen => unknownTake;
}

/// Wi-Fi sheet: begin returns an endpoint, continue resolves verified or
/// all-rejected. No socket is opened; the network probe always says "not
/// joined" so the test drives the manual start button.
class _WifiExportController extends RecorderController {
  _WifiExportController() : super(loadPersistedState: false);

  final endpoint = WifiEndpoint(
    ssid: 'WiFi-test',
    password: '12345678',
    ip: '192.168.4.1',
    port: 4433,
  );
  bool rejectAll = false;
  int continueCalls = 0;

  @override
  Future<WifiEndpoint?> beginWifiExport() async {
    exportProgress = ExportProgress(
      phase: ExportPhase.awaitJoin,
      message: '请连接 Wi-Fi「${endpoint.ssid}」，然后点「继续导出」',
      ssid: endpoint.ssid,
      password: endpoint.password,
      endpoint: endpoint,
    );
    notifyListeners();
    return endpoint;
  }

  @override
  Future<bool> awaitSoftApNetwork() async => false;

  @override
  Future<List<String>> continueWifiExport() async {
    continueCalls++;
    wifiExportVerified = true;
    if (rejectAll) {
      wifiExportSavedPaths = const [];
      wifiExportFileOutcomes = const [
        WifiExportFileOutcome(
          fileName: '1700000000.opus.bin',
          status: WifiExportFileStatus.missingOrUnusable,
        ),
      ];
      wifiExportRejectedPaths = const ['1700000000.opus.bin'];
      exportProgress = exportProgress.copyWith(
        phase: ExportPhase.error,
        message: '导出完成但没有完整文件',
        savedPaths: const [],
        error: '文件未能保存到本机，请重新导出。',
      );
      notifyListeners();
      return const [];
    }
    wifiExportSavedPaths = const ['/tmp/1700000000.wav'];
    wifiExportRejectedPaths = const [];
    exportProgress = exportProgress.copyWith(
      phase: ExportPhase.done,
      message: '已导出 1 个完整文件',
      savedPaths: wifiExportSavedPaths,
      clearError: true,
    );
    notifyListeners();
    return wifiExportSavedPaths;
  }
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 3),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// A plausible RIFF/WAVE prefix too short to carry a duration.
List<int> _wavStubBytes(int length) {
  final bytes = List<int>.filled(length, 0);
  if (length >= 12) {
    bytes[0] = 0x52; // R
    bytes[1] = 0x49; // I
    bytes[2] = 0x46; // F
    bytes[3] = 0x46; // F
    bytes[8] = 0x57; // W
    bytes[9] = 0x41; // A
    bytes[10] = 0x56; // V
    bytes[11] = 0x45; // E
  }
  return bytes;
}

/// Minimal BleService stand-in for the real-controller unknown-take test.
class _DropBle extends FakeBleServiceBase {
  final List<List<int>> writes = [];
  bool? deviceInfoRecording = false;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    if (frame.length >= 7 && frame[5] == 0x01 && frame[6] == 0x01) {
      final recording = deviceInfoRecording;
      if (recording != null) Timer.run(() => emitDeviceInfo(recording));
    }
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }

  void emitDeviceInfo(bool recording) {
    final raw = Uint8List(66);
    raw[9] = 0;
    raw[10] = 8;
    raw[11] = 1;
    raw[59] = recording ? 1 : 0;
    packetController.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: 0x01,
        cmdId: 0x01,
        payload: Uint8List(0),
      ),
    );
  }
}

/// Local-library build counter for the position-tick test.
///
/// Every visible local row calls `recordingView`; the counter sees that work
/// without touching production code.
class _PositionCountingController extends RecorderController {
  _PositionCountingController({super.playbackStreams})
    : super(loadPersistedState: false);

  int recordingViews = 0;

  @override
  RecordingViewData recordingView(RecordingReference reference) {
    recordingViews++;
    return super.recordingView(reference);
  }
}

/// Four broadcast streams wired through the production `_wirePlayer` seam, so
/// the library counts react to the same position listener production installs,
/// never to a test-only field.
class _PlaybackSources {
  final playerState = StreamController<PlayerState>.broadcast();
  final position = StreamController<Duration>.broadcast();
  final duration = StreamController<Duration?>.broadcast();
  final processingState = StreamController<ProcessingState>.broadcast();

  PlaybackStreams get streams => PlaybackStreams(
    playerState: playerState.stream,
    position: position.stream,
    duration: duration.stream,
    processingState: processingState.stream,
  );

  Future<void> close() async {
    await playerState.close();
    await position.close();
    await duration.close();
    await processingState.close();
  }
}
