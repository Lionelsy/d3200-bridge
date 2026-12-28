// Detail-page hint for a live transcription that did not finish.
//
// A recording whose live transcription never produced a transcript carries a
// per-recording issue key on its view data. While that key is non-null the
// detail page renders one generic hint line (`live-transcription-issue`) with
// the localized saved-recording copy next to the transcriber status:
//
//   * the hint is shown in both the Chinese and the English locale through
//     the ARB catalog, and the raw key itself is never printed;
//   * the transcribe action stays available next to the hint and reaches the
//     controller, and the hint stays until the issue is cleared;
//   * a view without an issue key renders no hint line;
//   * once a transcription stores its transcript and clears the issue, the
//     hint line disappears and the transcript is shown;
//   * the hint line and the partial-transcript notice are independent lines:
//     either can be shown or cleared without affecting the other.
//
// Offline widget tests: a scripted controller subclass drives the real
// RecordingDetailScreen; no BLE, audio, file, network or notification backend
// is touched.

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/localized_app.dart';
import '../support/notification_isolation.dart';
import '../support/settings_surface_isolation.dart';

final AppLocalizations _zh = lookupAppLocalizations(const Locale('zh'));
final AppLocalizations _en = lookupAppLocalizations(const Locale('en'));

const ValueKey<String> _issueLineKey = ValueKey<String>(
  'live-transcription-issue',
);
const ValueKey<String> _partialLineKey = ValueKey<String>(
  'transcript-partial-notice',
);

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

/// Asserts the detail page shows exactly one generic issue hint line with the
/// localized saved-recording copy and never prints the raw issue key.
void _expectIssueHint(
  WidgetTester tester,
  AppLocalizations l, {
  required String issueKey,
}) {
  final line = find.byKey(_issueLineKey);
  expect(
    line,
    findsOneWidget,
    reason: 'the detail page must render one live transcription issue line',
  );
  expect(
    _textsUnder(tester, line),
    contains(l.detailLiveTranscriptionIssueHint),
    reason: 'the issue line must render the localized saved-recording hint',
  );
  expect(
    find.text(l.detailLiveTranscriptionIssueHint),
    findsOneWidget,
    reason: 'exactly one issue hint line is rendered',
  );
  expect(
    find.text(issueKey),
    findsNothing,
    reason: 'the issue key itself must never be rendered; the hint is generic',
  );
  expect(
    find.textContaining('settingsAsrError'),
    findsNothing,
    reason: 'no raw error key may leak into the detail page',
  );
}

void _expectNoIssueHint(WidgetTester tester, AppLocalizations l) {
  expect(find.byKey(_issueLineKey), findsNothing);
  expect(find.text(l.detailLiveTranscriptionIssueHint), findsNothing);
  expect(find.textContaining('settingsAsrError'), findsNothing);
}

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

  Future<void> pumpDetail(
    WidgetTester tester,
    _DetailController controller,
    RecordingReference reference, {
    AppLocale locale = AppLocale.zh,
  }) => pumpLocalized(
    tester,
    RecordingDetailScreen(reference: reference),
    locale: locale,
    controller: controller,
    theme: AppTheme.light,
    size: const Size(600, 900),
  );

  RecordingViewData viewFor(
    RecordingReference reference, {
    String text = '',
    String? issueKey,
    bool partial = false,
  }) => RecordingViewData(
    reference: reference,
    path: reference.path,
    title: 'Recording',
    text: text,
    partial: partial,
    liveTranscriptionIssueKey: issueKey,
  );

  group('detail live transcription issue hint', () {
    const String path = '/tmp/1783917901_ShortTake.wav';
    const RecordingReference reference = RecordingReference(
      fileId: 1783917901,
      path: path,
    );

    testWidgets(
      'a view with an issue key shows the chinese hint line and keeps the transcribe action',
      (tester) async {
        final c = _DetailController();
        c.setView(
          viewFor(reference, issueKey: AsrErrorKeys.localEngineNotReady),
        );
        addTearDown(c.dispose);

        await pumpDetail(tester, c, reference);

        _expectIssueHint(
          tester,
          _zh,
          issueKey: AsrErrorKeys.localEngineNotReady,
        );

        final cta = find.byKey(const ValueKey('detail-empty-transcribe'));
        expect(
          cta,
          findsOneWidget,
          reason: 'the transcribe action must stay available next to the hint',
        );
        expect(find.text(_zh.detailEmptyTranscribe), findsOneWidget);

        await tester.tap(cta);
        await tester.pumpAndSettle();
        expect(
          c.singleCalls,
          <String>[path],
          reason: 'the transcribe action reaches the controller for this file',
        );
        // The page keeps the hint until the controller clears the issue.
        _expectIssueHint(
          tester,
          _zh,
          issueKey: AsrErrorKeys.localEngineNotReady,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'a view with an issue key shows the english hint line and keeps the transcribe action',
      (tester) async {
        expect(
          _en.detailLiveTranscriptionIssueHint,
          isNot(_zh.detailLiveTranscriptionIssueHint),
        );
        final c = _DetailController();
        c.setView(
          viewFor(reference, issueKey: AsrErrorKeys.localEngineNotReady),
        );
        addTearDown(c.dispose);

        await pumpDetail(tester, c, reference, locale: AppLocale.en);

        _expectIssueHint(
          tester,
          _en,
          issueKey: AsrErrorKeys.localEngineNotReady,
        );
        expect(find.text(_zh.detailLiveTranscriptionIssueHint), findsNothing);
        expect(
          find.byKey(const ValueKey('detail-empty-transcribe')),
          findsOneWidget,
        );
        expect(find.text(_en.detailEmptyTranscribe), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'every local engine issue key renders the same generic hint line',
      (tester) async {
        final c = _DetailController();
        c.setView(
          viewFor(reference, issueKey: AsrErrorKeys.localEngineStartFailed),
        );
        addTearDown(c.dispose);

        await pumpDetail(tester, c, reference);

        _expectIssueHint(
          tester,
          _zh,
          issueKey: AsrErrorKeys.localEngineStartFailed,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'a view without an issue key hides the hint line',
      (tester) async {
        final c = _DetailController();
        c.setView(viewFor(reference));
        addTearDown(c.dispose);

        await pumpDetail(tester, c, reference);

        _expectNoIssueHint(tester, _zh);
        expect(
          find.byKey(const ValueKey('detail-empty-transcribe')),
          findsOneWidget,
          reason: 'the transcribe action is present in the clean empty state',
        );
        expect(tester.takeException(), isNull);

        // A stored transcript without an issue keeps the page free of hints.
        c.setView(viewFor(reference, text: 'stored transcript words'));
        await tester.pump();
        _expectNoIssueHint(tester, _zh);
        expect(find.textContaining('stored transcript words'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('detail-toolbar-retranscribe')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'clearing the issue key after a transcription hides the hint line',
      (tester) async {
        final c = _DetailController();
        c.setView(
          viewFor(reference, issueKey: AsrErrorKeys.localEngineNotReady),
        );
        c.onSingleTranscribe = (String _) {
          c.setView(viewFor(reference, text: 'transcribed words'));
        };
        addTearDown(c.dispose);

        await pumpDetail(tester, c, reference);
        _expectIssueHint(
          tester,
          _zh,
          issueKey: AsrErrorKeys.localEngineNotReady,
        );

        await tester.tap(
          find.byKey(const ValueKey('detail-empty-transcribe')),
        );
        await tester.pumpAndSettle();

        expect(c.singleCalls, <String>[path]);
        _expectNoIssueHint(tester, _zh);
        expect(find.textContaining('transcribed words'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('detail-toolbar-retranscribe')),
          findsOneWidget,
          reason: 'the transcribed view offers the re-transcribe action',
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'the issue hint and the partial transcript notice are independent lines',
      (tester) async {
        final c = _DetailController();
        c.setView(
          viewFor(
            reference,
            text: 'stored partial text',
            issueKey: AsrErrorKeys.localEngineNotReady,
            partial: true,
          ),
        );
        addTearDown(c.dispose);

        await pumpDetail(tester, c, reference);

        _expectIssueHint(
          tester,
          _zh,
          issueKey: AsrErrorKeys.localEngineNotReady,
        );
        expect(find.byKey(_partialLineKey), findsOneWidget);
        expect(find.text(_zh.detailTranscriptPartialNotice), findsOneWidget);
        expect(
          find.byKey(const ValueKey('detail-toolbar-retranscribe')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        // Clearing only the issue keeps the partial notice.
        c.setView(
          viewFor(reference, text: 'stored partial text', partial: true),
        );
        await tester.pump();
        _expectNoIssueHint(tester, _zh);
        expect(find.byKey(_partialLineKey), findsOneWidget);
        expect(find.text(_zh.detailTranscriptPartialNotice), findsOneWidget);

        // Clearing only the partial mark keeps the issue hint.
        c.setView(
          viewFor(
            reference,
            text: 'stored partial text',
            issueKey: AsrErrorKeys.localEngineNotReady,
          ),
        );
        await tester.pump();
        _expectIssueHint(
          tester,
          _zh,
          issueKey: AsrErrorKeys.localEngineNotReady,
        );
        expect(find.byKey(_partialLineKey), findsNothing);
        expect(find.text(_zh.detailTranscriptPartialNotice), findsNothing);

        // Clearing both leaves neither.
        c.setView(viewFor(reference, text: 'stored partial text'));
        await tester.pump();
        _expectNoIssueHint(tester, _zh);
        expect(find.byKey(_partialLineKey), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });
}

/// Scripted controller for the detail issue hint cases.
class _DetailController extends RecorderController {
  _DetailController() : super(loadPersistedState: false);

  final Map<String, RecordingViewData> views = <String, RecordingViewData>{};
  bool asrConfiguredFlag = true;
  final List<String> singleCalls = <String>[];

  /// Invoked inside [transcribeLocalExport] before the outcome is returned;
  /// tests publish the post-transcription view (issue cleared, transcript
  /// stored) through it.
  void Function(String path)? onSingleTranscribe;

  @override
  bool get asrConfigured => asrConfiguredFlag;

  @override
  Duration? localDurationForPath(String path) => null;

  @override
  Future<LocalTranscriptionOutcome> transcribeLocalExport(String path) async {
    singleCalls.add(path);
    onSingleTranscribe?.call(path);
    return LocalTranscriptionOutcome.done('transcribed words');
  }

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      views[reference.key] ?? super.recordingView(reference);

  void setView(RecordingViewData view) {
    views[view.reference.key] = view;
    notifyListeners();
  }
}
