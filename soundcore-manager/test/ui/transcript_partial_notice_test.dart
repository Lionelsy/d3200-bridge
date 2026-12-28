// Partial-transcript notices in the detail screen and the local library batch
// summary.
//
// A transcript produced from a partial (truncated) result carries a mark:
//
//   * the detail status column shows `transcript-partial-notice` with the
//     localized partial-result hint for stored, live and translation views,
//     and hides it when the transcript is complete;
//   * the local batch SnackBar joins the kept-existing count and the notice
//     into the success, cancelled and pending summaries, and omits the
//     kept-existing fragment when nothing was kept;
//   * when the controller is disposed right after the first item was accepted
//     as kept-existing, that item is not left in `remainingPaths`; only the
//     rest is, and the menu-bar snapshot is untouched.
//
// Offline tests: the UI cases drive the real FilesBody and
// RecordingDetailScreen through a scripted controller; the dispose case runs
// a real controller against a loopback fake transcription endpoint and a
// temporary app root.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/legacy_stt_provider.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';
import '../support/local_engine_stub.dart';
import '../support/localized_app.dart';
import '../support/notification_isolation.dart';
import '../support/settings_surface_isolation.dart';
import '../support/wav_cleanup_fixtures.dart';

const String _alpha = '/tmp/1783917601_Alpha.wav';
const String _beta = '/tmp/1783917602_Beta.wav';
const int _alphaId = 1783917601;
const int _betaId = 1783917602;

final AppLocalizations _zh = lookupAppLocalizations(const Locale('zh'));
final AppLocalizations _en = lookupAppLocalizations(const Locale('en'));

late AppTestRoot _testRoot;
late Directory _settingsDir;

/// All non-empty [Text] strings in the subtree of [root] (the root widget
/// itself included when it is a [Text]).
List<String> _textsUnder(WidgetTester tester, Finder root) {
  final texts = <String>[];
  for (final element in find
      .descendant(of: root, matching: find.byType(Text), matchRoot: true)
      .evaluate()) {
    final widget = element.widget as Text;
    final value = widget.data ?? widget.textSpan?.toPlainText() ?? '';
    if (value.isNotEmpty) texts.add(value);
  }
  return texts;
}

void _expectPartialNotice(WidgetTester tester, AppLocalizations l) {
  final notice = find.byKey(const ValueKey('transcript-partial-notice'));
  expect(notice, findsOneWidget);
  expect(
    _textsUnder(tester, notice),
    contains(l.detailTranscriptPartialNotice),
    reason: 'the partial notice line must render the localized partial hint',
  );
  expect(
    find.text(l.detailTranscriptPartialNotice),
    findsOneWidget,
    reason: 'exactly one partial notice line is rendered',
  );
}

void _expectNoPartialNotice(WidgetTester tester, AppLocalizations l) {
  expect(
    find.byKey(const ValueKey('transcript-partial-notice')),
    findsNothing,
  );
  expect(find.text(l.detailTranscriptPartialNotice), findsNothing);
}

String _joinSummary(AppLocalizations l, List<String> parts) =>
    parts.reduce(l.libraryBatchTranscribedSummaryJoin);

/// Asserts the batch SnackBar content is the localized summary formed from
/// [base] plus the optional kept-existing count and partial notice.
void _expectSnackSummary(
  WidgetTester tester,
  AppLocalizations l, {
  required String base,
  int keptExisting = 0,
  String? notice,
}) {
  final snackBar = find.byType(SnackBar);
  expect(snackBar, findsOneWidget);
  final content = tester.widget<SnackBar>(snackBar).content;
  expect(content, isA<Text>());
  final textWidget = content as Text;
  final text = textWidget.data ?? textWidget.textSpan?.toPlainText() ?? '';

  final extras = <String>[
    if (keptExisting > 0) l.libraryBatchTranscribedKeptExisting(keptExisting),
    if (notice != null && notice.trim().isNotEmpty)
      l.libraryBatchTranscribedPartialNotice(notice.trim()),
  ];
  final accepted = <String>{
    _joinSummary(l, <String>[base, ...extras]),
    if (extras.length == 2)
      _joinSummary(l, <String>[base, extras[1], extras[0]]),
  };
  expect(
    accepted,
    contains(text),
    reason: 'the batch summary must join the base line with the kept-existing '
        'count and the partial notice',
  );
  expect(find.text(text), findsOneWidget);
  if (keptExisting > 0) {
    expect(
      text,
      contains(l.libraryBatchTranscribedKeptExisting(keptExisting)),
    );
  }
  final trimmedNotice = notice?.trim() ?? '';
  if (trimmedNotice.isNotEmpty) {
    expect(
      text,
      contains(l.libraryBatchTranscribedPartialNotice(trimmedNotice)),
    );
  }
}

Future<void> _pumpLocalFiles(
  WidgetTester tester,
  _BatchUiController controller, {
  AppLocale locale = AppLocale.zh,
}) async {
  await pumpLocalized(
    tester,
    const Scaffold(body: FilesBody()),
    locale: locale,
    controller: controller,
    theme: AppTheme.light,
    size: const Size(600, 900),
  );
}

Future<void> _selectAndTranscribe(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('local-select-toggle')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('recording-row-$_beta')));
  await tester.tap(find.byKey(const ValueKey('recording-row-$_alpha')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('local-transcribe-selected')));
  await tester.pumpAndSettle();
}

Future<void> _until(
  bool Function() condition, {
  String? reason,
  Duration timeout = const Duration(seconds: 10),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Real loopback HTTP to the fake transcription endpoint (the widget-test
  // binding replaces the global HttpClient with a mock that never reaches a
  // server).
  HttpOverrides.global = null;

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_partial_notice_ui_');
    _settingsDir = await Directory.systemTemp.createTemp(
      'anker_partial_notice_ui_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'app_settings.json'),
    );
    DeviceStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'bound_device.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    DeviceStore.debugFileOverride = null;
    try {
      await _settingsDir.delete(recursive: true);
    } catch (_) {}
    await removeAppTestRoot(_testRoot);
  });

  setUp(() async {
    installNotificationIsolation();
    installSettingsSurfaceIsolation();
    await AppSettingsStore.save(
      const AppSettings(autoDeleteDeviceRecordings: false),
    );
    await TranscriptStore.debugDrainPendingWrites();
    final exports = _testRoot.exportsDir;
    if (await exports.exists()) await exports.delete(recursive: true);
    await exports.create(recursive: true);
    final transcripts = _testRoot.transcriptsFile;
    if (await transcripts.exists()) await transcripts.delete();
    final temporary = File('${transcripts.path}.tmp');
    if (await temporary.exists()) await temporary.delete();
    final provenance = File(
      p.join(_testRoot.root.path, 'AnkerRecorder', 'export_provenance.json'),
    );
    if (await provenance.exists()) await provenance.delete();
  });

  tearDown(() {
    clearSettingsSurfaceIsolation();
    clearNotificationIsolation();
  });

  group('detail transcript partial notice', () {
    testWidgets(
      'stored partial transcript shows the localized notice and a complete transcript shows none',
      (tester) async {
        const path = '/tmp/1783917301_Partial.wav';
        const reference = RecordingReference(
          fileId: 1783917301,
          path: path,
        );
        final c = _DetailController();
        c.setView(
          const RecordingViewData(
            reference: reference,
            path: path,
            title: 'Partial recording',
            text: 'stored partial text',
            partial: true,
          ),
        );
        addTearDown(c.dispose);

        await pumpLocalized(
          tester,
          const RecordingDetailScreen(reference: reference),
          locale: AppLocale.zh,
          theme: AppTheme.light,
          controller: c,
          size: const Size(390, 844),
        );

        _expectPartialNotice(tester, _zh);
        expect(find.textContaining('stored partial text'), findsOneWidget);

        c.setView(
          const RecordingViewData(
            reference: reference,
            path: path,
            title: 'Complete recording',
            text: 'stored complete text',
          ),
        );
        await tester.pump();

        _expectNoPartialNotice(tester, _zh);
        expect(find.textContaining('stored complete text'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'live partial view shows the notice when the mark appears and clears it when the mark drops',
      (tester) async {
        const reference = RecordingReference(sessionId: 'partial-live');
        final c = _DetailController();
        RecordingViewData live({required bool partial}) => RecordingViewData(
          reference: reference,
          title: 'Live recording',
          text: 'live words so far',
          live: true,
          audioLocked: true,
          partial: partial,
        );
        c.setView(live(partial: false));
        addTearDown(c.dispose);

        await pumpLocalized(
          tester,
          const RecordingDetailScreen(reference: reference),
          locale: AppLocale.zh,
          theme: AppTheme.light,
          controller: c,
          size: const Size(390, 844),
        );
        _expectNoPartialNotice(tester, _zh);

        c.setView(live(partial: true));
        await tester.pump();
        _expectPartialNotice(tester, _zh);

        c.setView(live(partial: false));
        await tester.pump();
        _expectNoPartialNotice(tester, _zh);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'translation view keeps the partial notice and hides it for a complete transcript',
      (tester) async {
        const path = '/tmp/1783917303_Bilingual.wav';
        const reference = RecordingReference(
          fileId: 1783917303,
          path: path,
        );
        final c = _DetailController();
        RecordingViewData bilingual({required bool partial}) =>
            RecordingViewData(
              reference: reference,
              path: path,
              title: 'Bilingual recording',
              text: 'source words',
              translation: const RecordingTranslation(
                text: 'translated words',
                sourceLanguage: 'en',
                targetLanguage: 'zh',
                provider: SttProvider.apple,
                sourceRevision: 1,
              ),
              partial: partial,
            );
        c.setView(bilingual(partial: true));
        addTearDown(c.dispose);

        await pumpLocalized(
          tester,
          const RecordingDetailScreen(reference: reference),
          locale: AppLocale.zh,
          theme: AppTheme.light,
          controller: c,
          size: const Size(390, 844),
        );
        _expectPartialNotice(tester, _zh);
        expect(find.textContaining('source words'), findsOneWidget);

        await tester.tap(find.text(_zh.detailTranslationLabel));
        await tester.pumpAndSettle();
        expect(find.textContaining('translated words'), findsOneWidget);
        _expectPartialNotice(tester, _zh);

        c.setView(bilingual(partial: false));
        await tester.pump();
        _expectNoPartialNotice(tester, _zh);
        expect(find.textContaining('translated words'), findsOneWidget);

        await tester.tap(find.text(_zh.detailOriginalLabel));
        await tester.pumpAndSettle();
        expect(find.textContaining('source words'), findsOneWidget);
        _expectNoPartialNotice(tester, _zh);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'english locale renders the english partial notice text',
      (tester) async {
        const path = '/tmp/1783917305_English.wav';
        const reference = RecordingReference(
          fileId: 1783917305,
          path: path,
        );
        final c = _DetailController();
        c.setView(
          const RecordingViewData(
            reference: reference,
            path: path,
            title: 'English recording',
            text: 'stored partial text',
            partial: true,
          ),
        );
        addTearDown(c.dispose);

        expect(
          _en.detailTranscriptPartialNotice,
          isNot(_zh.detailTranscriptPartialNotice),
        );
        await pumpLocalized(
          tester,
          const RecordingDetailScreen(reference: reference),
          locale: AppLocale.en,
          theme: AppTheme.light,
          controller: c,
          size: const Size(390, 844),
        );

        _expectPartialNotice(tester, _en);
        expect(
          find.text(_zh.detailTranscriptPartialNotice),
          findsNothing,
        );

        c.setView(
          const RecordingViewData(
            reference: reference,
            path: path,
            title: 'English recording',
            text: 'stored complete text',
          ),
        );
        await tester.pump();
        _expectNoPartialNotice(tester, _en);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('local batch summary snackbars', () {
    testWidgets(
      'success snackbar joins the kept-existing count and the partial notice',
      (tester) async {
        final controller = _BatchUiController()
          ..exportedPaths = <String>[_beta, _alpha]
          ..nextOutcome = BatchTranscriptionOutcome(
            transcribed: 1,
            skipped: 0,
            failed: const <BatchTranscriptionFailure>[],
            remainingPaths: const <String>[],
            cancelled: false,
            keptExisting: 1,
            partialNoticeCount: 1,
            firstNotice: _zh.settingsAsrLocalTruncatedNotice,
          );
        addTearDown(controller.dispose);

        await _pumpLocalFiles(tester, controller);
        await _selectAndTranscribe(tester);

        expect(controller.batchCalls, hasLength(1));
        expect(controller.batchCalls.single.paths.toSet(), <String>{
          _alpha,
          _beta,
        });
        expect(controller.batchCalls.single.overwriteExisting, isFalse);
        _expectSnackSummary(
          tester,
          _zh,
          base: _zh.libraryBatchTranscribedCount(1),
          keptExisting: 1,
          notice: _zh.settingsAsrLocalTruncatedNotice,
        );
        expect(find.text(_zh.libraryRetryUnfinished), findsNothing);
        expect(find.byType(SnackBarAction), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'success snackbar omits the kept-existing fragment when nothing was kept',
      (tester) async {
        final controller = _BatchUiController()
          ..exportedPaths = <String>[_beta, _alpha]
          ..nextOutcome = BatchTranscriptionOutcome(
            transcribed: 2,
            skipped: 0,
            failed: const <BatchTranscriptionFailure>[],
            remainingPaths: const <String>[],
            cancelled: false,
            partialNoticeCount: 1,
            firstNotice: _zh.settingsAsrLocalTruncatedNotice,
          );
        addTearDown(controller.dispose);

        await _pumpLocalFiles(tester, controller);
        await _selectAndTranscribe(tester);

        expect(controller.batchCalls, hasLength(1));
        _expectSnackSummary(
          tester,
          _zh,
          base: _zh.libraryBatchTranscribedCount(2),
          notice: _zh.settingsAsrLocalTruncatedNotice,
        );
        expect(
          find.textContaining(_zh.libraryBatchTranscribedKeptExisting(0)),
          findsNothing,
        );
        expect(
          find.textContaining(_zh.libraryBatchTranscribedKeptExisting(1)),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'cancelled snackbar includes the kept-existing segment and the notice',
      (tester) async {
        final controller = _BatchUiController()
          ..exportedPaths = <String>[_beta, _alpha]
          ..nextOutcome = BatchTranscriptionOutcome(
            transcribed: 1,
            skipped: 0,
            failed: const <BatchTranscriptionFailure>[],
            remainingPaths: const <String>[],
            cancelled: true,
            keptExisting: 1,
            partialNoticeCount: 1,
            firstNotice: _zh.settingsAsrLocalTruncatedNotice,
          );
        addTearDown(controller.dispose);

        await _pumpLocalFiles(tester, controller);
        await _selectAndTranscribe(tester);

        expect(controller.batchCalls, hasLength(1));
        _expectSnackSummary(
          tester,
          _zh,
          base: _zh.libraryBatchTranscribeStoppedSummary(1),
          keptExisting: 1,
          notice: _zh.settingsAsrLocalTruncatedNotice,
        );
        expect(find.byType(SnackBarAction), findsNothing);
        expect(find.text(_zh.libraryRetryUnfinished), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'pending snackbar includes the kept-existing segment in english and keeps the retry action',
      (tester) async {
        final controller = _BatchUiController()
          ..exportedPaths = <String>[_beta, _alpha]
          ..nextOutcome = BatchTranscriptionOutcome(
            transcribed: 1,
            skipped: 0,
            failed: <BatchTranscriptionFailure>[
              (path: _beta, reason: _en.errorTranscriptionBusy),
            ],
            remainingPaths: const <String>[_beta],
            cancelled: false,
            keptExisting: 1,
            partialNoticeCount: 1,
            firstNotice: _en.settingsAsrLocalTruncatedNotice,
          );
        addTearDown(controller.dispose);

        await _pumpLocalFiles(tester, controller, locale: AppLocale.en);
        await _selectAndTranscribe(tester);

        expect(controller.batchCalls, hasLength(1));
        _expectSnackSummary(
          tester,
          _en,
          base: _en.libraryBatchTranscribedPending(1, 1),
          keptExisting: 1,
          notice: _en.settingsAsrLocalTruncatedNotice,
        );
        expect(find.byType(SnackBarAction), findsOneWidget);
        expect(find.text(_en.libraryRetryUnfinished), findsOneWidget);
        expect(
          find.byKey(const ValueKey('recording-row-selection-fill-$_beta')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('recording-row-selection-fill-$_alpha')),
          findsNothing,
        );

        // Retrying the unfinished item runs the same summary helper; a clean
        // result must not keep the previous kept-existing fragment.
        controller.nextOutcome = const BatchTranscriptionOutcome(
          transcribed: 1,
          skipped: 0,
          failed: <BatchTranscriptionFailure>[],
          remainingPaths: <String>[],
          cancelled: false,
        );
        await tester.tap(find.text(_en.libraryRetryUnfinished));
        await tester.pumpAndSettle();

        expect(controller.batchCalls, hasLength(2));
        expect(controller.batchCalls[1].paths, <String>[_beta]);
        expect(controller.batchCalls[1].overwriteExisting, isFalse);
        _expectSnackSummary(
          tester,
          _en,
          base: _en.libraryBatchTranscribedCount(1),
        );
        expect(
          find.textContaining(_en.libraryBatchTranscribedKeptExisting(1)),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('batch dispose with a kept-existing item', () {
    test(
      'disposing after the kept-existing first item leaves only the rest in remainingPaths and the snapshot untouched',
      () async {
        final env = await LocalEngineHarness.boot();
        addTearDown(env.dispose);
        final server = env.server;
        final gate = Completer<void>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        server.transcriptionGate = (_) => gate.future;
        server.transcriptionJson = (_) => <String, Object?>{
          'text': 'truncated replacement',
          'truncated': true,
        };

        final exports = _testRoot.exportsDir;
        await exports.create(recursive: true);
        final pathA = writeWavOnly(exports, _alphaId, frames: 8);
        final pathB = writeWavOnly(exports, _betaId, frames: 8);

        final controller = RecorderController(
          ble: _MinimalBle(),
          loadPersistedState: false,
          asrService: env.service,
          persistedDeviceLoader: () async =>
              (bound: false, device: null, info: null),
          audioProfileSink: (_) async {},
          opusSampleProbe: (_) async => OpusSampleVerdict.ok,
        );
        addTearDown(controller.dispose);

        // Existing complete transcript for the first item; an absent metadata
        // record reads as a complete transcript.
        controller.transcriptsByPath[pathA] =
            'existing complete transcript for alpha';
        controller.transcriptsByFileId[_alphaId] =
            'existing complete transcript for alpha';
        controller.exportedPaths = <String>[pathA, pathB];
        await controller.loadAsrProfiles();

        final snapshotBefore = MenuBarSnapshot.fromController(
          controller,
        ).toJson();
        final statusBefore = controller.statusMessage;
        expect(snapshotBefore.keys.length, 25);

        // The first item's response is served after the gate is released. Its
        // end edge (the progress value returns to null) schedules the dispose
        // in a microtask: the batch loop yields before the next item, so the
        // dispose lands between the two items without cancelling the first.
        var sawJob = false;
        var disposeScheduled = false;
        var disposeRan = false;
        void onTranscriptionChanged() {
          final job = controller.localTranscription.value;
          if (job != null) {
            sawJob = true;
            return;
          }
          if (!sawJob || disposeScheduled) return;
          disposeScheduled = true;
          scheduleMicrotask(() {
            disposeRan = true;
            controller.dispose();
          });
        }

        controller.localTranscription.addListener(onTranscriptionChanged);

        final batch = controller.transcribeLocalExports(
          <String>[pathA, pathB],
          overwriteExisting: true,
        );
        await _until(
          () => server.inferenceRequests == 1,
          reason: 'the gated first request reaches the fake endpoint',
        );
        expect(disposeScheduled, isFalse);
        gate.complete();
        final outcome = await batch;

        expect(disposeScheduled, isTrue);
        expect(disposeRan, isTrue);
        expect(
          outcome.keptExisting,
          1,
          reason: 'the first item kept its existing complete transcript',
        );
        expect(outcome.transcribed, 0);
        expect(outcome.failed, isEmpty);
        expect(
          outcome.remainingPaths,
          <String>[pathB],
          reason: 'a kept-existing item is complete and must not be retried',
        );
        expect(
          controller.transcriptForPath(pathA),
          'existing complete transcript for alpha',
        );
        expect(
          controller.transcriptForFileId(_alphaId),
          'existing complete transcript for alpha',
        );
        expect(controller.transcriptForPath(pathB), isNull);
        expect(controller.transcriptForFileId(_betaId), isNull);
        expect(
          controller.transcriptsByPath.values,
          isNot(contains('truncated replacement')),
        );
        expect(_testRoot.transcriptsFile.existsSync(), isFalse);

        final snapshotAfter = MenuBarSnapshot.fromController(
          controller,
        ).toJson();
        expect(snapshotAfter.keys.length, 25);
        expect(snapshotAfter, snapshotBefore);
        expect(controller.statusMessage, statusBefore);
      },
    );
  });
}

/// Scripted controller for the detail notice cases.
class _DetailController extends RecorderController {
  _DetailController() : super(loadPersistedState: false);

  final Map<String, RecordingViewData> views = <String, RecordingViewData>{};

  @override
  bool get asrConfigured => false;

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);

  @override
  Duration? localDurationForPath(String path) => null;

  void setView(RecordingViewData view) {
    views[view.reference.key] = view;
    notifyListeners();
  }
}

/// Scripted controller for the local batch summary SnackBar cases.
class _BatchUiController extends RecorderController {
  _BatchUiController() : super(loadPersistedState: false);

  final Map<String, RecordingViewData> views = <String, RecordingViewData>{};
  bool asrConfiguredFlag = true;

  final List<({List<String> paths, bool overwriteExisting})> batchCalls =
      <({List<String> paths, bool overwriteExisting})>[];
  BatchTranscriptionOutcome? nextOutcome;

  final ValueNotifier<LocalTranscriptionProgress?> transcription =
      ValueNotifier<LocalTranscriptionProgress?>(null);

  @override
  bool get asrConfigured => asrConfiguredFlag;

  @override
  bool get canDownloadOverBle => false;

  @override
  ValueListenable<LocalTranscriptionProgress?> get localTranscription =>
      transcription;

  @override
  bool get batchTranscriptionActive => false;

  @override
  bool get batchTranscriptionCancelRequested => false;

  @override
  BatchProgress? get batchProgress => null;

  @override
  void cancelBatchTranscription() {}

  @override
  void cancelLocalTranscription() {}

  @override
  Future<BatchTranscriptionOutcome> transcribeLocalExports(
    Iterable<String> paths, {
    bool overwriteExisting = false,
  }) async {
    final list = paths.toList(growable: false);
    batchCalls.add((paths: list, overwriteExisting: overwriteExisting));
    final override = nextOutcome;
    if (override != null) return override;
    return BatchTranscriptionOutcome(
      transcribed: list.length,
      skipped: 0,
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

/// Minimal BLE stand-in: answers the device-info command and keeps the two
/// broadcast streams inert.
class _MinimalBle extends FakeBleServiceBase {
  _MinimalBle() : super(connectedFlag: true);

  @override
  Future<void> writeCommand(List<int> frame) async {
    final getInfo = DeviceCommands.getDeviceInfo();
    if (frame.length == getInfo.length) {
      var same = true;
      for (var i = 0; i < frame.length; i++) {
        if (frame[i] != getInfo[i]) {
          same = false;
          break;
        }
      }
      if (same) {
        Timer.run(() {
          if (packetController.isClosed) return;
          final raw = Uint8List(66);
          raw[10] = 8;
          raw[59] = 0; // idle
          packetController.add(
            DecodedPacket(
              raw: raw,
              statusByte: 1,
              cmdType: RxCmd.deviceInfoType,
              cmdId: RxCmd.deviceInfoId,
              payload: Uint8List(0),
            ),
          );
        });
      }
    }
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }
}
