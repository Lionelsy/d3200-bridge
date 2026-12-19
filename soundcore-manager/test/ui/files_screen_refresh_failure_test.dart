// Local list pull-to-refresh failure feedback.
//
// When a user pull fails, the controller keeps the previous rows (a scan never
// replaces the catalog on error) and bumps `localLibraryRefreshFailureSeq`, so
// the Files tab can tell「这次下拉失败了」apart from a successful refresh.
// These tests pin the three user-visible branches and the suppression contract
// that the pull must stay a no-op while recording/exporting/cleaning WAV:
//
//   1. non-empty list  → retryable SnackBar, old rows kept;
//   2. the SnackBar retry reruns `refreshLocalFiles`;
//   3. empty list      → the existing「无法读取本地录音」retry hint instead;
//   4. success         → no failure feedback at all;
//   5. recording/export/WAV cleanup → the refresh is suppressed.
//
// The widget tests use a controller stub that mirrors the controller's
// failure contract (flag + seq + notify, rows untouched). The suppression
// tests drive the real `RecorderController`: the guard lives there, and the
// WAV-cleanup window is only reachable while `executeWavCleanup` is held open
// by `TranscriptStore.debugLoadGate`. No BLE link, device or audio is used.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../support/app_test_root.dart';
import '../support/wav_cleanup_fixtures.dart';

const String _failureText = '刷新本地列表失败，列表可能不是最新';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppTestRoot root;

  setUpAll(() async {
    root = await installAppTestRoot('files_refresh_failure_');
  });

  tearDownAll(() async {
    TranscriptStore.debugLoadGate = null;
    await removeAppTestRoot(root);
  });

  setUp(() async {
    TranscriptStore.debugLoadGate = null;
    final exports = root.exportsDir;
    if (await exports.exists()) {
      await exports.delete(recursive: true);
    }
    await exports.create(recursive: true);
  });

  Finder row(String path) => find.byKey(ValueKey('recording-row-$path'));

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

  /// Same pull gesture as `files_screen_test.dart` (drag past the trigger,
  /// then let the indicator settle). The fake refresh completes immediately;
  /// `pumpAndSettle` also finishes the SnackBar entrance so its action is
  /// hit-testable.
  Future<void> pullToRefresh(WidgetTester tester) async {
    await tester.drag(
      find.byKey(const ValueKey('local-recordings-refresh')),
      const Offset(0, 350),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
  }

  group('local list pull-to-refresh feedback', () {
    testWidgets('a failed pull keeps the old rows and offers a retry', (
      tester,
    ) async {
      const path = '/tmp/1783917051.wav';
      final c = _RefreshFailureController()..exportedPaths = [path];
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      expect(row(path), findsOneWidget);

      await pullToRefresh(tester);

      expect(c.localRefreshes, 1);
      expect(
        row(path),
        findsOneWidget,
        reason: 'a failed refresh must not clear the rows already listed',
      );
      expect(find.text(_failureText), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      // The failure belongs to the non-empty branch only; the empty-state
      // hint must not double up next to the SnackBar.
      expect(find.text('无法读取本地录音'), findsNothing);
    });

    testWidgets('the feedback retry calls refreshLocalFiles again', (
      tester,
    ) async {
      const path = '/tmp/1783917051.wav';
      final c = _RefreshFailureController()..exportedPaths = [path];
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await pullToRefresh(tester);
      expect(c.localRefreshes, 1);
      expect(find.text(_failureText), findsOneWidget);

      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();

      expect(c.localRefreshes, 2, reason: 'the action reruns the same pull');
      expect(find.text(_failureText), findsOneWidget);
      expect(row(path), findsOneWidget);
    });

    testWidgets('an empty list keeps the retryable failure hint', (
      tester,
    ) async {
      final c = _RefreshFailureController();
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      expect(find.text('暂无本地录音'), findsOneWidget);

      await pullToRefresh(tester);

      expect(c.localRefreshes, 1);
      expect(find.text('无法读取本地录音'), findsOneWidget);
      expect(find.text('本地目录暂时不可用，请重试。'), findsOneWidget);
      expect(find.byKey(const ValueKey('retry-local-list')), findsOneWidget);
      // The empty state owns the feedback; the non-empty SnackBar must not
      // appear on top of it.
      expect(find.text(_failureText), findsNothing);
      expect(find.byType(SnackBar), findsNothing);

      // That hint's retry still calls the same refresh entry point.
      await tester.tap(find.byKey(const ValueKey('retry-local-list')));
      await tester.pump();
      expect(c.localRefreshes, 2);
    });

    testWidgets('a successful pull shows no failure feedback', (tester) async {
      const path = '/tmp/1783917051.wav';
      final c = _RefreshFailureController()
        ..failRefresh = false
        ..exportedPaths = [path];
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      expect(row(path), findsOneWidget);

      await pullToRefresh(tester);

      expect(c.localRefreshes, 1);
      expect(c.localLibraryRefreshFailureSeq, 0);
      expect(row(path), findsOneWidget);
      expect(find.text(_failureText), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(find.text('无法读取本地录音'), findsNothing);
    });

    testWidgets(
      'the stale-strip retry keeps a full-height target for its label',
      (tester) async {
        const path = '/tmp/1783917051.wav';
        final c = _RefreshFailureController()..exportedPaths = [path];
        addTearDown(c.dispose);
        await pumpFiles(tester, c);
        await pullToRefresh(tester);

        final strip = find.byKey(const ValueKey('local-list-stale'));
        final retry = find.byKey(const ValueKey('retry-local-list-stale'));
        expect(strip, findsOneWidget);
        expect(retry, findsOneWidget);

        // A 16 pt button squeezed the 14 pt CJK label; the strip action now
        // uses the normal secondary-action height and standard density.
        final button = tester.widget<TextButton>(retry);
        expect(button.style?.visualDensity, VisualDensity.standard);
        expect(
          button.style?.minimumSize?.resolve(<WidgetState>{}),
          const Size(44, 32),
        );
        final retryRect = tester.getRect(retry);
        expect(retryRect.height, 32);
        expect(retryRect.width, greaterThanOrEqualTo(44));
        // The label is not clipped inside the taller button.
        final label = find.descendant(of: retry, matching: find.text('重试'));
        expect(
          tester.renderObject<RenderParagraph>(label).didExceedMaxLines,
          isFalse,
        );
        // The strip keeps comfortable vertical padding instead of collapsing
        // around the button.
        final container = tester.widget<Container>(strip);
        final padding = container.padding! as EdgeInsets;
        expect(padding.top, greaterThanOrEqualTo(4));
        expect(padding.bottom, greaterThanOrEqualTo(4));
        expect(tester.getSize(strip).height, greaterThanOrEqualTo(40));
        expect(retryRect.top, greaterThanOrEqualTo(tester.getRect(strip).top));
        expect(
          retryRect.bottom,
          lessThanOrEqualTo(tester.getRect(strip).bottom),
        );
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('refresh suppression', () {
    for (final (name, apply) in <(String, void Function(RecorderController))>[
      ('recording', (c) => c.recording = true),
      (
        'exporting',
        (c) =>
            c.exportProgress = ExportProgress(phase: ExportPhase.transferring),
      ),
      (
        'waiting for the Wi-Fi join',
        (c) => c.exportProgress = ExportProgress(phase: ExportPhase.awaitJoin),
      ),
    ]) {
      testWidgets('the pull is not accepted while $name', (tester) async {
        final c = _RefreshFailureController()
          ..connected = true
          ..exportedPaths = ['/tmp/1783917051.wav'];
        apply(c);
        addTearDown(c.dispose);
        await pumpFiles(tester, c);

        await pullToRefresh(tester);

        expect(
          c.localRefreshes,
          0,
          reason: 'the UI must not start a refresh while $name',
        );
        expect(find.byType(RefreshProgressIndicator), findsNothing);
        expect(find.text(_failureText), findsNothing);
      });
    }

    test(
      'a real failed scan keeps the old rows and bumps the pull seq',
      () async {
        if (_skipWithoutUnixPermissions()) return;
        final exports = root.exportsDir;
        final kept = File(p.join(exports.path, '1700000011.opus'))
          ..writeAsBytesSync([1, 2, 3]);
        final c = RecorderController(loadPersistedState: false);
        addTearDown(c.dispose);

        await c.refreshLocalFiles();
        expect(c.exportedPaths, [kept.path]);
        expect(c.localLibraryRefreshFailureSeq, 0);

        Process.runSync('chmod', ['300', exports.path]);
        try {
          await expectLater(
            exports.list().toList(),
            throwsA(isA<FileSystemException>()),
            reason: 'premise: readdir must fail in this mode',
          );
          await c.refreshLocalFiles();
        } finally {
          Process.runSync('chmod', ['700', exports.path]);
        }

        expect(c.localLibraryLoadFailed, isTrue);
        expect(c.localLibraryRefreshFailureSeq, 1);
        expect(c.exportedPaths, [
          kept.path,
        ], reason: 'a failed scan must leave the previous rows untouched');

        // Retry once the directory is readable again: the failure clears and
        // the pull counter stays where it was — no false「失败」.
        await c.refreshLocalFiles();
        expect(c.localLibraryLoadFailed, isFalse);
        expect(c.localLibraryRefreshFailureSeq, 1);
        expect(c.exportedPaths, [kept.path]);
      },
    );

    test('a pull is a no-op while recording or exporting', () async {
      final exports = root.exportsDir;
      final first = File(p.join(exports.path, '1700000021.opus'))
        ..writeAsBytesSync([1]);
      final c = RecorderController(loadPersistedState: false);
      addTearDown(c.dispose);
      await c.refreshLocalFiles();
      expect(c.exportedPaths, [first.path]);

      // A new export appears on disk; only an actually executed scan may
      // list it. The refresh must stay suppressed in each state below.
      final second = File(p.join(exports.path, '1700000022.opus'))
        ..writeAsBytesSync([2]);

      c.recording = true;
      await c.refreshLocalFiles();
      expect(c.exportedPaths, [
        first.path,
      ], reason: 'recording suppresses the scan');
      expect(c.localLibraryRefreshFailureSeq, 0);
      c.recording = false;

      c.exportProgress = ExportProgress(phase: ExportPhase.transferring);
      await c.refreshLocalFiles();
      expect(c.exportedPaths, [
        first.path,
      ], reason: 'an active export suppresses the scan');
      expect(c.localLibraryRefreshFailureSeq, 0);

      c.exportProgress = ExportProgress(phase: ExportPhase.awaitJoin);
      await c.refreshLocalFiles();
      expect(c.exportedPaths, [
        first.path,
      ], reason: 'waiting for the Wi-Fi join suppresses the scan');
      expect(c.localLibraryRefreshFailureSeq, 0);

      // Control: with every guard cleared the very next pull scans normally.
      c.exportProgress = ExportProgress();
      await c.refreshLocalFiles();
      expect(c.exportedPaths, contains(second.path));
      expect(c.localLibraryRefreshFailureSeq, 0);
    });

    test('a pull is a no-op while a WAV cleanup runs', () async {
      const fileId = 1700000031;
      final pair = writeWavPair(
        root.exportsDir,
        fileId,
        frames: 2,
        label: '周会',
      );
      // Hold the cleanup on the startup transcript load: `executeWavCleanup`
      // sets the running flag and then parks on `_transcriptsLoaded`, giving a
      // deterministic window in which the catalog is owned by the cleanup.
      final gate = Completer<void>();
      TranscriptStore.debugLoadGate = gate;
      final c = RecorderController(
        loadPersistedState: true,
        // The host runner has no libopus; the production probe would be
        // `unavailable` and fail the cleanup closed.
        opusSampleProbe: (_) async => OpusSampleVerdict.ok,
      );
      addTearDown(c.dispose);
      // Registered after `dispose`, so LIFO releases the parked cleanup
      // before the controller is disposed if an assertion fails early.
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
        TranscriptStore.debugLoadGate = null;
      });

      await c.refreshLocalFiles();
      // The catalogue keeps one row per id and prefers the WAV, which is the
      // file the cleanup deletes.
      expect(c.exportedPaths, contains(pair.wavPath));
      final plan = await c.prepareWavCleanup();
      expect(
        plan.candidates.map((candidate) => candidate.fileId),
        contains(fileId),
      );

      final outcome = c.executeWavCleanup(plan);
      // The new export must not be picked up while the cleanup owns the
      // catalog, even though a pull is otherwise allowed.
      final extra = File(p.join(root.exportsDir.path, '1700000032.opus'))
        ..writeAsBytesSync([9]);
      final before = List<String>.of(c.exportedPaths);
      await c.refreshLocalFiles();
      expect(
        c.exportedPaths,
        before,
        reason: 'a WAV cleanup suppresses the scan',
      );
      expect(c.localLibraryRefreshFailureSeq, 0);

      gate.complete();
      final result = await outcome;
      expect(result.refusedReason, isNull);
      expect(result.deleted, 1);

      // The guard is released with the cleanup: the next pull lists the file
      // that appeared in between, and the deleted WAV is really gone.
      await c.refreshLocalFiles();
      expect(c.exportedPaths, contains(extra.path));
      expect(c.localLibraryRefreshFailureSeq, 0);
      expect(File(pair.wavPath).existsSync(), isFalse);
      expect(File(pair.opusPath).existsSync(), isTrue);
    });
  });
}

/// Root and Windows cannot reproduce directory permission denials.
bool _skipWithoutUnixPermissions() {
  if (Platform.isWindows) {
    markTestSkipped('needs Unix directory permissions');
    return true;
  }
  final uid = Process.runSync('id', ['-u']).stdout.toString().trim();
  if (uid == '0') {
    markTestSkipped('root bypasses directory permissions');
    return true;
  }
  return false;
}

/// Mirrors the controller's pull contract: a failed load keeps the rows,
/// flags the library and bumps the pull-only failure counter; a successful
/// load clears the flag and leaves the counter alone.
class _RefreshFailureController extends RecorderController {
  _RefreshFailureController() : super(loadPersistedState: false);

  int localRefreshes = 0;
  bool failRefresh = true;

  @override
  Future<void> refreshLocalFiles() async {
    localRefreshes++;
    localLibraryLoaded = true;
    localLibraryLoadFailed = failRefresh;
    if (failRefresh) localLibraryRefreshFailureSeq++;
    notifyListeners();
  }
}
