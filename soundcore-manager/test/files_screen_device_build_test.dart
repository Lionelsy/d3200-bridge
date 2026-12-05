// P1: the device tab's build must not repeat inventory scans, must not probe
// the disk once per row through a by-id rescan, and must not build
// selection-only collections outside selection mode.
//
// The widget is the production [FilesBody] with a real [RecorderController];
// only the seams that used to be hit repeatedly are counted:
//   * `unexportedFiles` / `selectedUnexportedFiles` getter calls
//   * `recordingView` calls (selection qualification + per-row lock)
//   * `hasLocalExportCopy` calls (the old per-row O(N) inventory rescan)
//   * `localFileFactsProbeCountForTesting` (candidate paths that reached the
//     stat / WAV-header probe)
//
// Counts are taken on one `notifyListeners()` + `pump()` after the device tab
// has settled, so the first build and the tab transition cannot pollute them.
// They are deltas / per-rebuild values, never absolute process totals.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:provider/provider.dart';

import 'support/wav_cleanup_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpFiles(
    WidgetTester tester,
    RecorderController controller,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: controller,
        child: const MaterialApp(home: Scaffold(body: FilesBody())),
      ),
    );
    await tester.pump();
  }

  Future<void> showDeviceTab(WidgetTester tester, int fileCount) async {
    await tester.tap(
      find.text(fileCount > 0 ? '设备端 ($fileCount)' : '设备端'),
    );
    await tester.pumpAndSettle();
  }

  /// Rows the list actually built this frame (including the cache-extent rows
  /// that are laid out offstage). The production list is lazy, so this is far
  /// below the inventory size on a 390×844 viewport.
  int builtDeviceRows() => find
      .byWidgetPredicate((widget) {
        final key = widget.key;
        return key is ValueKey<String> &&
            RegExp(r'^device-recording-row-\d+$').hasMatch(key.value);
      }, skipOffstage: false)
      .evaluate()
      .length;

  Directory tempDir() {
    final dir = Directory.systemTemp.createTempSync('p1_device_build_');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
    return dir;
  }

  testWidgets('one non-selecting build scans the unexported inventory once', (
    tester,
  ) async {
    final c = _CountingController()
      ..connected = true
      ..files = [
        OfflineFileEntry(fileId: 1700000001, sizeBytes: 160),
        OfflineFileEntry(fileId: 1700000002, sizeBytes: 320),
        OfflineFileEntry(fileId: 1700000003, sizeBytes: 160),
      ];
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await showDeviceTab(tester, 3);

    c.resetCounts();
    c.notifyListeners();
    await tester.pump();

    expect(
      c.unexportedReads,
      1,
      reason: 'the download count, the lock reason and the row markers must '
          'share one full scan per build',
    );
    expect(
      c.selectedUnexportedReads,
      0,
      reason: 'non-selecting builds must not run the selection-only exact scan',
    );
    expect(
      c.hasLocalExportCopyCalls,
      0,
      reason: 'row markers must come from the build-local map, not the by-id '
          'O(N) rescan',
    );
  });

  testWidgets('one selecting build also scans the inventory once', (
    tester,
  ) async {
    final c = _CountingController()
      ..connected = true
      ..files = [
        OfflineFileEntry(fileId: 1700000011, sizeBytes: 160),
        OfflineFileEntry(fileId: 1700000012, sizeBytes: 320),
      ]
      ..selecting = true;
    c.selectedFileIds.addAll(const [1700000011, 1700000012]);
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await showDeviceTab(tester, 2);

    c.resetCounts();
    c.notifyListeners();
    await tester.pump();

    expect(c.unexportedReads, 1);
    expect(
      c.selectedUnexportedReads,
      0,
      reason: 'the selection save count is a filter of the same single scan',
    );
    expect(c.hasLocalExportCopyCalls, 0);
    // The selection toolbar is still live: it consumes the same scan.
    expect(
      find.byKey(const ValueKey('recording-selection-toolbar')),
      findsOneWidget,
    );
  });

  testWidgets(
    'a non-selecting build qualifies only the rows it builds, never the full '
    'inventory',
    (tester) async {
      final dir = tempDir();
      final c = _CountingController()..connected = true;
      final files = <OfflineFileEntry>[];
      for (var i = 0; i < 40; i++) {
        final id = 1783900000 + i;
        final path = File('${dir.path}/$id.opus')
          ..writeAsBytesSync(opusPayload(8));
        files.add(OfflineFileEntry(fileId: id, sizeBytes: 160));
        // The catalogue index alone supplies the candidates; keeping
        // `exportedPaths` empty leaves the local tab with no rows to rebuild.
        c.localPathsByFileId[id] = path.path;
      }
      c.files = files;
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await showDeviceTab(tester, 40);

      c.resetCounts();
      final probeBefore = c.localFileFactsProbeCountForTesting;
      c.notifyListeners();
      await tester.pump();
      final probes = c.localFileFactsProbeCountForTesting - probeBefore;

      final rows = builtDeviceRows();
      expect(rows, greaterThan(0));
      expect(
        rows,
        lessThan(40),
        reason: 'the list is lazy on a 390×844 viewport',
      );
      expect(
        c.recordingViews,
        rows,
        reason: 'recordingView is paid once per built row, not once per '
            'inventory entry for selectableIds',
      );
      expect(c.unexportedReads, 1);
      expect(c.selectedUnexportedReads, 0);
      expect(c.hasLocalExportCopyCalls, 0);
      expect(
        probes,
        40,
        reason: 'one canonical <id>.opus candidate per file, probed exactly '
            'once in the single inventory scan; the old build probed the '
            'inventory twice and then re-probed every visible row',
      );
    },
  );

  testWidgets('a row marker costs one probe per path per build', (
    tester,
  ) async {
    final dir = tempDir();
    const id = 1783917001;
    final path = File('${dir.path}/$id.opus')
      ..writeAsBytesSync(opusPayload(8));
    final c = _CountingController()
      ..connected = true
      ..files = [OfflineFileEntry(fileId: id, sizeBytes: 160)]
      ..localPathsByFileId[id] = path.path;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await showDeviceTab(tester, 1);

    expect(find.textContaining('· 已下载'), findsOneWidget);

    for (var build = 0; build < 2; build++) {
      c.resetCounts();
      final before = c.localFileFactsProbeCountForTesting;
      c.notifyListeners();
      await tester.pump();
      expect(
        c.localFileFactsProbeCountForTesting - before,
        1,
        reason: 'build ${build + 1}: the exact-copy candidate is probed once; '
            'a second full scan or a by-id row rescan would add more probes',
      );
      expect(c.hasLocalExportCopyCalls, 0);
      expect(c.unexportedReads, 1);
      expect(find.textContaining('· 已下载'), findsOneWidget);
    }
  });

  testWidgets('a WAV row probes each candidate path once per build', (
    tester,
  ) async {
    final dir = tempDir();
    const id = 1783917011;
    final valid = wavForOpus(8 * opusFrameBytes);
    final path = File('${dir.path}/$id.wav')
      ..writeAsBytesSync(valid)
      ..setLastModifiedSync(DateTime(2026, 1, 1, 12));
    final c = _CountingController()
      ..connected = true
      ..files = [OfflineFileEntry(fileId: id, sizeBytes: 160)]
      ..localPathsByFileId[id] = path.path;
    addTearDown(c.dispose);
    await pumpFiles(tester, c);
    await showDeviceTab(tester, 1);

    expect(find.textContaining('· 已下载'), findsOneWidget);

    // An exact WAV short-circuits the scan after its own candidate; the
    // header itself keeps its 2 s TTL.
    c.resetCounts();
    var before = c.localFileFactsProbeCountForTesting;
    c.notifyListeners();
    await tester.pump();
    expect(c.localFileFactsProbeCountForTesting - before, 1);
    expect(c.hasLocalExportCopyCalls, 0);
    expect(c.unexportedReads, 1);

    // `_localCopyCandidates` probes the catalogue `.wav` first, then the
    // canonical `<id>.opus` beside it (which does not exist). Once the
    // manifest says 320 units the WAV no longer matches, so one build probes
    // both candidates — still within the one inventory scan and never per row
    // twice.
    c.files = [OfflineFileEntry(fileId: id, sizeBytes: 320)];
    c.resetCounts();
    before = c.localFileFactsProbeCountForTesting;
    c.notifyListeners();
    await tester.pump();
    expect(c.localFileFactsProbeCountForTesting - before, 2);
    expect(c.hasLocalExportCopyCalls, 0);
    expect(c.unexportedReads, 1);
    expect(find.textContaining('· 已下载'), findsNothing);
  });

  testWidgets('duplicate ids keep the first-wins marker the by-id API answers', (
    tester,
  ) async {
    final dir = tempDir();
    const id = 1783917101;
    final path = File('${dir.path}/$id.opus')
      ..writeAsBytesSync(opusPayload(8));

    Future<void> expectRows(
      int firstUnits,
      int secondUnits,
      bool expected,
    ) async {
      final c = _CountingController()
        ..connected = true
        ..files = [
          OfflineFileEntry(fileId: id, sizeBytes: firstUnits),
          OfflineFileEntry(fileId: id, sizeBytes: secondUnits),
        ]
        ..localPathsByFileId[id] = path.path;
      addTearDown(c.dispose);
      expect(
        c.hasLocalExportCopy(id),
        expected,
        reason: 'the by-id API judges the first matching inventory entry',
      );
      await pumpFiles(tester, c);
      await showDeviceTab(tester, 2);

      expect(
        find.textContaining('· 已下载'),
        expected ? findsNWidgets(2) : findsNothing,
        reason: 'both rows read the same first-wins marker as the by-id API; '
            'an identity Set would disagree when the duplicate carries a '
            'different size',
      );
      // The non-exact duplicate still counts as a download candidate; only
      // the row marker is first-wins.
      expect(
        find.text('通过 Wi-Fi 下载全部'),
        findsOneWidget,
        reason: 'one of the two entries still needs a download',
      );
    }

    // First entry exact, second truncated: both rows read the first entry.
    await expectRows(160, 320, true);
    // First entry truncated, second exact: first-wins says not downloaded.
    await expectRows(320, 160, false);
  });

  testWidgets('position ticks never rescan the device tab', (tester) async {
    final sources = _PlaybackSources();
    final c = _CountingController(playbackStreams: sources.streams)
      ..connected = true
      ..files = [
        OfflineFileEntry(fileId: 1700000021, sizeBytes: 160),
        OfflineFileEntry(fileId: 1700000022, sizeBytes: 320),
        OfflineFileEntry(fileId: 1700000023, sizeBytes: 160),
      ];
    // Give every entry a canonical candidate path so the positive control has
    // a stat probe to count; the files deliberately do not exist (the probe
    // still runs, exactly like a missing local copy).
    for (final id in const [1700000021, 1700000022, 1700000023]) {
      c.localPathsByFileId[id] = '/nonexistent/p2/$id.opus';
    }
    addTearDown(c.dispose);
    addTearDown(sources.close);
    await pumpFiles(tester, c);
    await showDeviceTab(tester, 3);

    c.resetCounts();
    final probesBefore = c.localFileFactsProbeCountForTesting;
    for (var i = 1; i <= 10; i++) {
      sources.position.add(Duration(milliseconds: 120 * i));
      // First pump delivers the stream event, second rebuilds if anything was
      // marked dirty (nothing should be, for a position-only update).
      await tester.pump();
      await tester.pump();
    }
    expect(
      c.unexportedReads,
      0,
      reason:
          'a position tick must not rebuild FilesBody; every rebuild scans '
          'the whole inventory and probes each candidate',
    );
    expect(c.recordingViews, 0);
    expect(
      c.localFileFactsProbeCountForTesting - probesBefore,
      0,
      reason: 'no per-file stat/WAV probe may run for a transport repaint',
    );

    // Positive control: a real controller notify still rebuilds and rescans;
    // otherwise the zero deltas above would also pass on a broken counter.
    c.resetCounts();
    final probesBeforeEdge = c.localFileFactsProbeCountForTesting;
    c.notifyListeners();
    await tester.pump();
    expect(c.unexportedReads, greaterThanOrEqualTo(1));
    expect(c.recordingViews, greaterThanOrEqualTo(1));
    expect(
      c.localFileFactsProbeCountForTesting - probesBeforeEdge,
      greaterThanOrEqualTo(1),
      reason: 'the edge rebuild must reach the exact-copy scan again',
    );
  });
}

class _CountingController extends RecorderController {
  _CountingController({super.playbackStreams})
    : super(loadPersistedState: false);

  int unexportedReads = 0;
  int selectedUnexportedReads = 0;
  int recordingViews = 0;
  int hasLocalExportCopyCalls = 0;

  void resetCounts() {
    unexportedReads = 0;
    selectedUnexportedReads = 0;
    recordingViews = 0;
    hasLocalExportCopyCalls = 0;
  }

  @override
  List<OfflineFileEntry> get unexportedFiles {
    unexportedReads++;
    return super.unexportedFiles;
  }

  @override
  List<OfflineFileEntry> get selectedUnexportedFiles {
    selectedUnexportedReads++;
    return super.selectedUnexportedFiles;
  }

  @override
  RecordingViewData recordingView(RecordingReference ref) {
    recordingViews++;
    return super.recordingView(ref);
  }

  @override
  bool hasLocalExportCopy(int fileId) {
    hasLocalExportCopyCalls++;
    return super.hasLocalExportCopy(fileId);
  }
}

/// Four broadcast streams wired through the production `_wirePlayer` seam, so
/// the device-tab counts above react to the same position listener production
/// installs, not to a test-only field.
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
