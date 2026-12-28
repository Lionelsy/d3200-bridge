// Destination-change and settings-change prompts for a running batch
// transcription.
//
// A batch that was started against one authorized destination must pause
// instead of sending later recordings elsewhere. When it pauses, the library
// shows a non-dismissible prompt that names the previous and the new
// destination by label and host only (never credential material):
//
//   * a destination switch (local engine to cloud, cloud to transcription
//     off, or an unavailable placeholder as the previous service);
//   * a model edit, a credential edit, and both at once reuse the same
//     profile and show the settings-changed copy with the changed fragments;
//   * Continue closes the dialog before awaiting approval, re-prompts when
//     approval pauses again, and shows the standard summary when approval
//     returns a non-paused outcome (normal and busy/blocked alike);
//   * Cancel calls the controller cancel, clears the selection and shows the
//     stopped summary;
//   * a paused task offers neither a summary SnackBar nor the unfinished
//     retry action;
//   * Escape, a barrier tap and system back do not dismiss the dialog, and a
//     forced null dialog result is treated as cancel;
//   * the English locale renders the English catalog strings;
//   * the detail screen and the device tab show the paused outcome message.
//
// Offline widget tests: a scripted controller subclass drives the real
// FilesBody / RecordingDetailScreen; destinations come from the production
// profile builder over loopback addresses on unbound ephemeral ports and no
// network request is ever issued.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_destination.dart';
import 'package:anker_recorder/platform/asr_local_transcription.dart';
import 'package:anker_recorder/platform/asr_profile.dart';
import 'package:anker_recorder/platform/asr_provider_adapter.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/localized_app.dart';
import '../support/notification_isolation.dart';
import '../support/settings_surface_isolation.dart';

const String _alpha = '/tmp/1783917501_Alpha.wav';
const String _beta = '/tmp/1783917502_Beta.wav';
const String _localLabel = 'Local MLX';
const String _cloudLabel = 'Cloud service';
const String _cloudBLabel = 'Cloud service B';
const String _modelA = 'model-a';
const String _modelB = 'model-b';
const String _localModel = 'qwen-local';

const ValueKey<String> _dialogKey = ValueKey<String>(
  'asr-destination-changed-dialog',
);
const ValueKey<String> _continueKey = ValueKey<String>(
  'asr-destination-continue',
);
const ValueKey<String> _cancelKey = ValueKey<String>(
  'asr-destination-cancel-remaining',
);

final AppLocalizations _zh = lookupAppLocalizations(const Locale('zh'));
final AppLocalizations _en = lookupAppLocalizations(const Locale('en'));

late int _portA;
late int _portB;

String _host(int port) => '127.0.0.1:$port';

String _withHost(
  AppLocalizations l,
  String label,
  String host,
) => l.libraryAsrDestinationWithHost(label, host);

String _localDescription(AppLocalizations l) =>
    _withHost(l, _localLabel, l.libraryAsrDestinationLocalHost);

String _cloudDescription(AppLocalizations l, int port, {String? label}) =>
    _withHost(l, label ?? _cloudLabel, _host(port));

AsrProfile _localProfile() => AsrProfile(
  id: AsrLocalEngineOptions.profileId,
  label: _localLabel,
  provider: AsrProviderIds.inference,
  mode: AsrMode.batch,
  options: <String, Object?>{
    AsrLocalEngineOptions.optionEngine: AsrLocalEngineOptions.enginePcm2text,
    AsrLocalEngineOptions.optionModelId: _localModel,
  },
);

AsrProfile _cloudProfile({
  String id = 'p_cloud',
  String label = _cloudLabel,
  required int port,
  String model = _modelA,
}) => AsrProfile(
  id: id,
  label: label,
  provider: AsrProviderIds.openAi,
  baseUrl: 'http://${_host(port)}/v1',
  model: model,
  mode: AsrMode.batch,
  secretRef: AsrSecretRefs.memory(id),
);

TranscriptionDestination _destinationFor(
  AsrProfile profile, {
  int credentialVersion = 0,
}) {
  final destination = transcriptionDestinationForProfile(
    profile,
    credentialVersion: credentialVersion,
  );
  if (destination == null) {
    fail('profile ${profile.id} did not resolve to a destination');
  }
  return destination;
}

PendingTranscriptionApproval _pendingApproval({
  required List<String> remaining,
  required TranscriptionDestination? previous,
  required TranscriptionDestination? next,
  bool off = false,
  bool overwriteExisting = false,
}) => PendingTranscriptionApproval(
  remainingPaths: List<String>.unmodifiable(remaining),
  overwriteExisting: overwriteExisting,
  previousDestination: previous,
  newDestination: next,
  destinationOff: off,
);

BatchTranscriptionOutcome _pausedOutcome({
  required int transcribed,
  required List<String> remaining,
  required TranscriptionDestination? previous,
  required TranscriptionDestination? next,
  bool off = false,
}) => BatchTranscriptionOutcome(
  transcribed: transcribed,
  skipped: 0,
  failed: const <BatchTranscriptionFailure>[],
  remainingPaths: remaining,
  cancelled: false,
  destinationChanged: true,
  destinationOff: off,
  previousDestination: previous,
  newDestination: next,
);

Future<void> _pumpFiles(
  WidgetTester tester,
  _PromptController controller, {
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

/// Paths whose local row is currently decorated as selected. Empty when the
/// tab left selection mode.
Set<String> _checkedPaths(WidgetTester tester) {
  final selected = <String>{};
  for (final path in const <String>[_beta, _alpha]) {
    if (find
        .byKey(ValueKey<String>('recording-row-selection-fill-$path'))
        .evaluate()
        .isNotEmpty) {
      selected.add(path);
    }
  }
  return selected;
}

/// All text rendered inside the destination-change dialog.
List<String> _dialogTexts(WidgetTester tester) {
  final texts = <String>[];
  for (final element in find
      .descendant(of: find.byKey(_dialogKey), matching: find.byType(Text))
      .evaluate()) {
    final widget = element.widget as Text;
    final value = widget.data ?? widget.textSpan?.toPlainText() ?? '';
    if (value.isNotEmpty) texts.add(value);
  }
  return texts;
}

void _expectPausedDialog(
  WidgetTester tester,
  AppLocalizations l, {
  required String title,
  required String body,
}) {
  final dialog = find.byKey(_dialogKey);
  expect(dialog, findsOneWidget);
  expect(tester.widget(dialog), isA<AlertDialog>());
  expect(
    find.descendant(of: dialog, matching: find.text(title)),
    findsOneWidget,
  );
  expect(
    find.descendant(of: dialog, matching: find.text(body)),
    findsOneWidget,
  );
  expect(
    find.descendant(
      of: find.byKey(_continueKey),
      matching: find.text(l.libraryAsrDestinationContinue),
    ),
    findsOneWidget,
  );
  expect(
    find.descendant(
      of: find.byKey(_cancelKey),
      matching: find.text(l.libraryAsrDestinationCancelRemaining),
    ),
    findsOneWidget,
  );
  expect(
    find.byType(SnackBar),
    findsNothing,
    reason: 'a paused task must not show a summary SnackBar',
  );
  expect(
    find.text(l.libraryRetryUnfinished),
    findsNothing,
    reason: 'a paused task must not offer the unfinished retry action',
  );
  // The cloud profile carries credentialScope `p_cloud|memory:p_cloud`; the
  // prompt must show only the label and host, never the scope or the profile
  // id or the secret reference.
  final rendered = _dialogTexts(tester).join('\n');
  expect(rendered, isNot(contains('p_cloud|memory:p_cloud')));
  expect(rendered, isNot(contains('memory:p_cloud')));
  expect(rendered, isNot(contains('p_cloud')));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    final probeA = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _portA = probeA.port;
    await probeA.close();
    final probeB = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _portB = probeB.port;
    await probeB.close();
    expect(_portA, isNot(80));
    expect(_portB, isNot(80));
    expect(_portA, isNot(_portB));
  });

  setUp(() {
    installNotificationIsolation();
    installSettingsSurfaceIsolation();
  });

  tearDown(() {
    clearSettingsSurfaceIsolation();
    clearNotificationIsolation();
  });

  group('destination changed dialog (zh)', () {
    testWidgets(
      'local engine to cloud switch prompts with zh title, body and label plus host only',
      (tester) async {
        final previous = _destinationFor(_localProfile());
        final next = _destinationFor(_cloudProfile(port: _portA));
        final controller = _PromptController()..exportedPaths = [_beta, _alpha];
        controller.transcribeSteps.add(
          _TranscribeStep(
            _pausedOutcome(
              transcribed: 1,
              remaining: const <String>[_beta],
              previous: previous,
              next: next,
            ),
            pending: _pendingApproval(
              remaining: const <String>[_beta],
              previous: previous,
              next: next,
            ),
          ),
        );
        addTearDown(controller.dispose);

        await _pumpFiles(tester, controller);
        await _selectAndTranscribe(tester);

        expect(controller.batchCalls, hasLength(1));
        expect(controller.batchCalls.single.paths, [_beta, _alpha]);
        expect(controller.batchCalls.single.overwrite, isFalse);

        _expectPausedDialog(
          tester,
          _zh,
          title: _zh.libraryAsrDestinationChangedTitle,
          body: _zh.libraryAsrDestinationChangedBody(
            _localDescription(_zh),
            _cloudDescription(_zh, _portA),
            1,
          ),
        );
        expect(
          find.text(_zh.libraryAsrDestinationSettingsChangedTitle),
          findsNothing,
        );
        final rendered = _dialogTexts(tester).join('\n');
        expect(rendered, contains(_localLabel));
        expect(rendered, contains(_zh.libraryAsrDestinationLocalHost));
        expect(rendered, contains(_cloudLabel));
        expect(rendered, contains(_host(_portA)));
        expect(rendered, isNot(contains(_host(_portB))));
        expect(_checkedPaths(tester), {_beta});

        await tester.tap(find.byKey(_cancelKey));
        await tester.pumpAndSettle();
        expect(find.byKey(_dialogKey), findsNothing);
      },
    );

    testWidgets('cloud to disabled transition names the transcription off state', (
      tester,
    ) async {
      final previous = _destinationFor(_cloudProfile(port: _portA));
      final controller = _PromptController()..exportedPaths = [_beta, _alpha];
      controller.transcribeSteps.add(
        _TranscribeStep(
          _pausedOutcome(
            transcribed: 1,
            remaining: const <String>[_beta],
            previous: previous,
            next: null,
            off: true,
          ),
          pending: _pendingApproval(
            remaining: const <String>[_beta],
            previous: previous,
            next: null,
            off: true,
          ),
        ),
      );
      addTearDown(controller.dispose);

      await _pumpFiles(tester, controller);
      await _selectAndTranscribe(tester);

      _expectPausedDialog(
        tester,
        _zh,
        title: _zh.libraryAsrDestinationChangedTitle,
        body: _zh.libraryAsrDestinationChangedBody(
          _cloudDescription(_zh, _portA),
          _zh.libraryAsrDestinationOff,
          1,
        ),
      );
      expect(
        find.text(_zh.libraryAsrDestinationSettingsChangedTitle),
        findsNothing,
      );
      expect(find.textContaining(_zh.libraryAsrDestinationOff), findsWidgets);
      expect(_checkedPaths(tester), {_beta});

      await tester.tap(find.byKey(_cancelKey));
      await tester.pumpAndSettle();
    });

    testWidgets('unavailable previous destination uses the placeholder copy', (
      tester,
    ) async {
      final next = _destinationFor(_cloudProfile(port: _portA));
      final controller = _PromptController()..exportedPaths = [_beta, _alpha];
      controller.transcribeSteps.add(
        _TranscribeStep(
          _pausedOutcome(
            transcribed: 0,
            remaining: const <String>[_beta, _alpha],
            previous: null,
            next: next,
          ),
          pending: _pendingApproval(
            remaining: const <String>[_beta, _alpha],
            previous: null,
            next: next,
          ),
        ),
      );
      addTearDown(controller.dispose);

      await _pumpFiles(tester, controller);
      await _selectAndTranscribe(tester);

      _expectPausedDialog(
        tester,
        _zh,
        title: _zh.libraryAsrDestinationChangedTitle,
        body: _zh.libraryAsrDestinationChangedBody(
          _zh.libraryAsrDestinationUnavailable,
          _cloudDescription(_zh, _portA),
          2,
        ),
      );
      expect(_checkedPaths(tester), {_beta, _alpha});

      await tester.tap(find.byKey(_cancelKey));
      await tester.pumpAndSettle();
    });

    testWidgets(
      'model edit variant uses the settings changed title, body and model fragment',
      (tester) async {
        final previous = _destinationFor(
          _cloudProfile(port: _portA, model: _modelA),
        );
        final next = _destinationFor(
          _cloudProfile(port: _portA, model: _modelB),
        );
        final controller = _PromptController()..exportedPaths = [_beta, _alpha];
        controller.transcribeSteps.add(
          _TranscribeStep(
            _pausedOutcome(
              transcribed: 0,
              remaining: const <String>[_beta, _alpha],
              previous: previous,
              next: next,
            ),
            pending: _pendingApproval(
              remaining: const <String>[_beta, _alpha],
              previous: previous,
              next: next,
            ),
          ),
        );
        addTearDown(controller.dispose);

        await _pumpFiles(tester, controller);
        await _selectAndTranscribe(tester);

        final body = _zh.libraryAsrDestinationSettingsChangedBody(
          _cloudDescription(_zh, _portA),
          _zh.libraryAsrDestinationChangeModel,
          2,
        );
        _expectPausedDialog(
          tester,
          _zh,
          title: _zh.libraryAsrDestinationSettingsChangedTitle,
          body: body,
        );
        expect(find.text(_zh.libraryAsrDestinationChangedTitle), findsNothing);
        expect(body, isNot(contains(_zh.libraryAsrDestinationChangeCredentials)));
        expect(body, isNot(contains(_zh.libraryAsrDestinationChangeMode)));
        expect(body, isNot(contains(_zh.libraryAsrDestinationChangeSettings)));
        expect(_checkedPaths(tester), {_beta, _alpha});

        await tester.tap(find.byKey(_cancelKey));
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'credential edit variant uses the settings changed title, body and credentials fragment',
      (tester) async {
        final profile = _cloudProfile(port: _portA, model: _modelA);
        final previous = _destinationFor(profile);
        final next = _destinationFor(profile, credentialVersion: 1);
        final controller = _PromptController()..exportedPaths = [_beta, _alpha];
        controller.transcribeSteps.add(
          _TranscribeStep(
            _pausedOutcome(
              transcribed: 0,
              remaining: const <String>[_beta],
              previous: previous,
              next: next,
            ),
            pending: _pendingApproval(
              remaining: const <String>[_beta],
              previous: previous,
              next: next,
            ),
          ),
        );
        addTearDown(controller.dispose);

        await _pumpFiles(tester, controller);
        await _selectAndTranscribe(tester);

        final body = _zh.libraryAsrDestinationSettingsChangedBody(
          _cloudDescription(_zh, _portA),
          _zh.libraryAsrDestinationChangeCredentials,
          1,
        );
        _expectPausedDialog(
          tester,
          _zh,
          title: _zh.libraryAsrDestinationSettingsChangedTitle,
          body: body,
        );
        expect(find.text(_zh.libraryAsrDestinationChangedTitle), findsNothing);
        expect(body, isNot(contains(_zh.libraryAsrDestinationChangeModel)));
        expect(body, isNot(contains(_zh.libraryAsrDestinationChangeMode)));
        expect(body, isNot(contains(_zh.libraryAsrDestinationChangeSettings)));
        expect(_checkedPaths(tester), {_beta});

        await tester.tap(find.byKey(_cancelKey));
        await tester.pumpAndSettle();
      },
    );

    testWidgets('model and credential edit joins the model then credentials fragments', (
      tester,
    ) async {
      final previous = _destinationFor(
        _cloudProfile(port: _portA, model: _modelA),
      );
      final next = _destinationFor(
        _cloudProfile(port: _portA, model: _modelB),
        credentialVersion: 1,
      );
      final controller = _PromptController()..exportedPaths = [_beta, _alpha];
      controller.transcribeSteps.add(
        _TranscribeStep(
          _pausedOutcome(
            transcribed: 0,
            remaining: const <String>[_beta],
            previous: previous,
            next: next,
          ),
          pending: _pendingApproval(
            remaining: const <String>[_beta],
            previous: previous,
            next: next,
          ),
        ),
      );
      addTearDown(controller.dispose);

      await _pumpFiles(tester, controller);
      await _selectAndTranscribe(tester);

      _expectPausedDialog(
        tester,
        _zh,
        title: _zh.libraryAsrDestinationSettingsChangedTitle,
        body: _zh.libraryAsrDestinationSettingsChangedBody(
          _cloudDescription(_zh, _portA),
          _zh.libraryAsrDestinationChangeJoin(
            _zh.libraryAsrDestinationChangeModel,
            _zh.libraryAsrDestinationChangeCredentials,
          ),
          1,
        ),
      );
      expect(find.text(_zh.libraryAsrDestinationChangedTitle), findsNothing);

      await tester.tap(find.byKey(_cancelKey));
      await tester.pumpAndSettle();
    });
  });

  group('destination changed dialog actions', () {
    testWidgets(
      'continue closes the dialog before awaiting approval, re-prompts on a second pause and shows the standard summary',
      (tester) async {
        final previous = _destinationFor(_localProfile());
        final nextA = _destinationFor(_cloudProfile(port: _portA));
        final nextB = _destinationFor(
          _cloudProfile(
            id: 'p_cloud_b',
            label: _cloudBLabel,
            port: _portB,
            model: _modelB,
          ),
        );
        final gate = Completer<void>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        final controller = _PromptController()..exportedPaths = [_beta, _alpha];
        controller.transcribeSteps.add(
          _TranscribeStep(
            _pausedOutcome(
              transcribed: 1,
              remaining: const <String>[_beta],
              previous: previous,
              next: nextA,
            ),
            pending: _pendingApproval(
              remaining: const <String>[_beta],
              previous: previous,
              next: nextA,
            ),
          ),
        );
        controller.approveSteps.add(
          _ApproveStep(
            _pausedOutcome(
              transcribed: 0,
              remaining: const <String>[_beta],
              previous: previous,
              next: nextB,
            ),
            gate: gate,
            pending: _pendingApproval(
              remaining: const <String>[_beta],
              previous: previous,
              next: nextB,
            ),
          ),
        );
        controller.approveSteps.add(
          _ApproveStep(
            const BatchTranscriptionOutcome(
              transcribed: 1,
              skipped: 0,
              failed: <BatchTranscriptionFailure>[],
              remainingPaths: <String>[],
              cancelled: false,
            ),
          ),
        );
        addTearDown(controller.dispose);

        await _pumpFiles(tester, controller);
        await _selectAndTranscribe(tester);
        _expectPausedDialog(
          tester,
          _zh,
          title: _zh.libraryAsrDestinationChangedTitle,
          body: _zh.libraryAsrDestinationChangedBody(
            _localDescription(_zh),
            _cloudDescription(_zh, _portA),
            1,
          ),
        );
        expect(controller.approveCalls, 0);

        await tester.tap(find.byKey(_continueKey));
        await tester.pumpAndSettle();

        expect(controller.approveCalls, 1);
        expect(gate.isCompleted, isFalse);
        expect(
          find.byKey(_dialogKey),
          findsNothing,
          reason: 'the dialog must close before approval is awaited',
        );
        expect(find.byType(SnackBar), findsNothing);

        gate.complete();
        await tester.pumpAndSettle();

        expect(
          find.byKey(_dialogKey),
          findsOneWidget,
          reason: 'approval returning a paused outcome must prompt again',
        );
        expect(controller.approveCalls, 1);
        _expectPausedDialog(
          tester,
          _zh,
          title: _zh.libraryAsrDestinationChangedTitle,
          body: _zh.libraryAsrDestinationChangedBody(
            _localDescription(_zh),
            _cloudDescription(_zh, _portB, label: _cloudBLabel),
            1,
          ),
        );
        expect(_checkedPaths(tester), {_beta});

        await tester.tap(find.byKey(_continueKey));
        await tester.pumpAndSettle();

        expect(controller.approveCalls, 2);
        expect(find.byKey(_dialogKey), findsNothing);
        expect(find.text(_zh.libraryBatchTranscribedCount(1)), findsOneWidget);
        expect(find.text(_zh.libraryRetryUnfinished), findsNothing);
        expect(_checkedPaths(tester), isEmpty);
      },
    );

    testWidgets(
      'approval returning a busy failure with remaining items shows the standard pending summary',
      (tester) async {
        final previous = _destinationFor(_localProfile());
        final next = _destinationFor(_cloudProfile(port: _portA));
        final controller = _PromptController()..exportedPaths = [_beta, _alpha];
        controller.transcribeSteps.add(
          _TranscribeStep(
            _pausedOutcome(
              transcribed: 1,
              remaining: const <String>[_beta],
              previous: previous,
              next: next,
            ),
            pending: _pendingApproval(
              remaining: const <String>[_beta],
              previous: previous,
              next: next,
            ),
          ),
        );
        controller.approveSteps.add(
          _ApproveStep(
            BatchTranscriptionOutcome(
              transcribed: 0,
              skipped: 0,
              failed: <BatchTranscriptionFailure>[
                (path: _beta, reason: _zh.errorTranscriptionBusy),
              ],
              remainingPaths: const <String>[_beta],
              cancelled: false,
            ),
          ),
        );
        addTearDown(controller.dispose);

        await _pumpFiles(tester, controller);
        await _selectAndTranscribe(tester);
        expect(find.byKey(_dialogKey), findsOneWidget);

        await tester.tap(find.byKey(_continueKey));
        await tester.pumpAndSettle();

        expect(controller.approveCalls, 1);
        expect(find.byKey(_dialogKey), findsNothing);
        expect(
          find.text(_zh.libraryBatchTranscribedPending(0, 1)),
          findsOneWidget,
        );
        expect(_checkedPaths(tester), {_beta});
      },
    );

    testWidgets(
      'cancel calls cancel, clears the selection and shows the stopped summary without a retry action',
      (tester) async {
        final previous = _destinationFor(_localProfile());
        final next = _destinationFor(_cloudProfile(port: _portA));
        final controller = _PromptController()..exportedPaths = [_beta, _alpha];
        controller.transcribeSteps.add(
          _TranscribeStep(
            _pausedOutcome(
              transcribed: 1,
              remaining: const <String>[_beta],
              previous: previous,
              next: next,
            ),
            pending: _pendingApproval(
              remaining: const <String>[_beta],
              previous: previous,
              next: next,
            ),
          ),
        );
        addTearDown(controller.dispose);

        await _pumpFiles(tester, controller);
        await _selectAndTranscribe(tester);
        expect(find.byKey(_dialogKey), findsOneWidget);
        expect(controller.cancelCalls, 0);

        await tester.tap(find.byKey(_cancelKey));
        await tester.pumpAndSettle();

        expect(find.byKey(_dialogKey), findsNothing);
        expect(controller.cancelCalls, 1);
        expect(controller.approveCalls, 0);
        expect(controller.pendingTranscriptionApproval, isNull);
        expect(
          find.text(_zh.libraryBatchTranscribeStoppedSummary(1)),
          findsOneWidget,
        );
        expect(find.byType(SnackBarAction), findsNothing);
        expect(find.text(_zh.libraryRetryUnfinished), findsNothing);
        expect(_checkedPaths(tester), isEmpty);
      },
    );

    testWidgets('escape, a barrier tap and system back do not dismiss the dialog', (
      tester,
    ) async {
      final previous = _destinationFor(_localProfile());
      final next = _destinationFor(_cloudProfile(port: _portA));
      final controller = _PromptController()..exportedPaths = [_beta, _alpha];
      controller.transcribeSteps.add(
        _TranscribeStep(
          _pausedOutcome(
            transcribed: 0,
            remaining: const <String>[_beta, _alpha],
            previous: previous,
            next: next,
          ),
          pending: _pendingApproval(
            remaining: const <String>[_beta, _alpha],
            previous: previous,
            next: next,
          ),
        ),
      );
      addTearDown(controller.dispose);

      await _pumpFiles(tester, controller);
      await _selectAndTranscribe(tester);
      expect(find.byKey(_dialogKey), findsOneWidget);

      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();
      expect(
        find.byKey(_dialogKey),
        findsOneWidget,
        reason: 'a barrier tap must not dismiss the prompt',
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(
        find.byKey(_dialogKey),
        findsOneWidget,
        reason: 'Escape must not dismiss the prompt',
      );

      final navigator = Navigator.of(tester.element(find.byKey(_dialogKey)));
      final handled = await navigator.maybePop();
      await tester.pumpAndSettle();
      expect(handled, isTrue);
      expect(
        find.byKey(_dialogKey),
        findsOneWidget,
        reason: 'system back must not dismiss the prompt',
      );
      expect(controller.approveCalls, 0);
      expect(controller.cancelCalls, 0);
      expect(controller.pendingTranscriptionApproval, isNotNull);

      await tester.tap(find.byKey(_cancelKey));
      await tester.pumpAndSettle();
      expect(find.byKey(_dialogKey), findsNothing);
      expect(controller.cancelCalls, 1);
    });

    testWidgets('a forced null dialog result is treated as cancel', (tester) async {
      final previous = _destinationFor(_localProfile());
      final next = _destinationFor(_cloudProfile(port: _portA));
      final controller = _PromptController()..exportedPaths = [_beta, _alpha];
      controller.transcribeSteps.add(
        _TranscribeStep(
          _pausedOutcome(
            transcribed: 1,
            remaining: const <String>[_beta],
            previous: previous,
            next: next,
          ),
          pending: _pendingApproval(
            remaining: const <String>[_beta],
            previous: previous,
            next: next,
          ),
        ),
      );
      addTearDown(controller.dispose);

      await _pumpFiles(tester, controller);
      await _selectAndTranscribe(tester);
      expect(find.byKey(_dialogKey), findsOneWidget);

      final navigator = Navigator.of(tester.element(find.byKey(_dialogKey)));
      navigator.pop();
      await tester.pumpAndSettle();

      expect(find.byKey(_dialogKey), findsNothing);
      expect(controller.cancelCalls, 1);
      expect(controller.approveCalls, 0);
      expect(controller.pendingTranscriptionApproval, isNull);
      expect(
        find.text(_zh.libraryBatchTranscribeStoppedSummary(1)),
        findsOneWidget,
      );
      expect(_checkedPaths(tester), isEmpty);
    });
  });

  group('destination changed dialog (en)', () {
    testWidgets('destination switch dialog renders english catalog text', (
      tester,
    ) async {
      final previous = _destinationFor(_localProfile());
      final next = _destinationFor(_cloudProfile(port: _portA));
      final controller = _PromptController()..exportedPaths = [_beta, _alpha];
      controller.transcribeSteps.add(
        _TranscribeStep(
          _pausedOutcome(
            transcribed: 1,
            remaining: const <String>[_beta],
            previous: previous,
            next: next,
          ),
          pending: _pendingApproval(
            remaining: const <String>[_beta],
            previous: previous,
            next: next,
          ),
        ),
      );
      addTearDown(controller.dispose);

      await _pumpFiles(tester, controller, locale: AppLocale.en);
      await _selectAndTranscribe(tester);

      _expectPausedDialog(
        tester,
        _en,
        title: _en.libraryAsrDestinationChangedTitle,
        body: _en.libraryAsrDestinationChangedBody(
          _withHost(_en, _localLabel, _en.libraryAsrDestinationLocalHost),
          _withHost(_en, _cloudLabel, _host(_portA)),
          1,
        ),
      );
      expect(find.text(_zh.libraryAsrDestinationChangedTitle), findsNothing);
      expect(
        find.text(_en.libraryAsrDestinationSettingsChangedTitle),
        findsNothing,
      );
      final rendered = _dialogTexts(tester).join('\n');
      expect(rendered, contains(_localLabel));
      expect(rendered, contains(_en.libraryAsrDestinationLocalHost));
      expect(rendered, contains(_cloudLabel));
      expect(rendered, contains(_host(_portA)));
      expect(find.text(_zh.libraryRetryUnfinished), findsNothing);
      expect(_checkedPaths(tester), {_beta});

      await tester.tap(find.byKey(_cancelKey));
      await tester.pumpAndSettle();
    });

    testWidgets('settings changed dialog renders english fragments and join', (
      tester,
    ) async {
      final previous = _destinationFor(
        _cloudProfile(port: _portA, model: _modelA),
      );
      final next = _destinationFor(
        _cloudProfile(port: _portA, model: _modelB),
        credentialVersion: 1,
      );
      final controller = _PromptController()..exportedPaths = [_beta, _alpha];
      controller.transcribeSteps.add(
        _TranscribeStep(
          _pausedOutcome(
            transcribed: 0,
            remaining: const <String>[_beta],
            previous: previous,
            next: next,
          ),
          pending: _pendingApproval(
            remaining: const <String>[_beta],
            previous: previous,
            next: next,
          ),
        ),
      );
      addTearDown(controller.dispose);

      await _pumpFiles(tester, controller, locale: AppLocale.en);
      await _selectAndTranscribe(tester);

      final changed = _en.libraryAsrDestinationChangeJoin(
        _en.libraryAsrDestinationChangeModel,
        _en.libraryAsrDestinationChangeCredentials,
      );
      _expectPausedDialog(
        tester,
        _en,
        title: _en.libraryAsrDestinationSettingsChangedTitle,
        body: _en.libraryAsrDestinationSettingsChangedBody(
          _withHost(_en, _cloudLabel, _host(_portA)),
          changed,
          1,
        ),
      );
      expect(find.text(_en.libraryAsrDestinationChangedTitle), findsNothing);
      expect(
        find.text(_zh.libraryAsrDestinationSettingsChangedTitle),
        findsNothing,
      );

      await tester.tap(find.byKey(_cancelKey));
      await tester.pumpAndSettle();
    });
  });

  group('paused outcome message in detail and device snackbars', () {
    String pausedMessage() => _zh.detailTranscribePausedDestination(
      _localDescription(_zh),
      _cloudDescription(_zh, _portA),
    );

    testWidgets('detail single transcribe snackbar shows the paused outcome message', (
      tester,
    ) async {
      const path = _alpha;
      const reference = RecordingReference(fileId: 1783917501, path: path);
      final message = pausedMessage();
      final controller = _PromptController()
        ..asrConfiguredFlag = true
        ..singleOutcome = LocalTranscriptionOutcome(
          status: LocalTranscriptionStatus.destinationChanged,
          message: message,
          destinationChanged: true,
          destinationOff: false,
          previousDestination: _destinationFor(_localProfile()),
          newDestination: _destinationFor(_cloudProfile(port: _portA)),
          remainingPaths: const <String>[path],
        );
      controller.views[reference.key] = const RecordingViewData(
        reference: reference,
        path: path,
        title: 'Take',
        text: '',
      );
      addTearDown(controller.dispose);

      await pumpLocalized(
        tester,
        const RecordingDetailScreen(reference: reference),
        locale: AppLocale.zh,
        controller: controller,
        theme: AppTheme.light,
        size: const Size(600, 900),
      );
      await tester.tap(find.byKey(const ValueKey('detail-empty-transcribe')));
      await tester.pumpAndSettle();

      expect(controller.singleCalls, [path]);
      expect(find.text(message), findsOneWidget);
      expect(find.text(_zh.detailTranscribeCancelled), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'detail download and transcribe snackbar shows the paused outcome message',
      (tester) async {
        const fileId = 1783917503;
        const reference = RecordingReference(fileId: fileId);
        final file = OfflineFileEntry(fileId: fileId, sizeBytes: 160);
        final message = pausedMessage();
        final controller = _PromptController()
          ..connected = true
          ..canDownloadFlag = true
          ..asrConfiguredFlag = true
          ..files = <OfflineFileEntry>[file]
          ..downloadOutcome = LocalTranscriptionOutcome(
            status: LocalTranscriptionStatus.destinationChanged,
            message: message,
            destinationChanged: true,
            destinationOff: false,
            previousDestination: _destinationFor(_localProfile()),
            newDestination: _destinationFor(_cloudProfile(port: _portA)),
            remainingPaths: const <String>[
              '/tmp/1783917503_Downloaded.opus',
            ],
          );
        controller.views[reference.key] = const RecordingViewData(
          reference: reference,
          title: 'Device take',
          text: '',
        );
        addTearDown(controller.dispose);

        await pumpLocalized(
          tester,
          const RecordingDetailScreen(reference: reference),
          locale: AppLocale.zh,
          controller: controller,
          theme: AppTheme.light,
          size: const Size(600, 900),
        );
        await tester.tap(
          find.byKey(const ValueKey('detail-device-download-and-transcribe')),
        );
        await tester.pumpAndSettle();

        expect(controller.downloadCalls.map((f) => f.fileId), [fileId]);
        expect(find.text(message), findsOneWidget);
        expect(find.text(_zh.detailTranscribeCancelled), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'device tab download and transcribe snackbar shows the paused outcome message',
      (tester) async {
        const fileId = 1783917504;
        final file = OfflineFileEntry(fileId: fileId, sizeBytes: 160);
        final message = pausedMessage();
        final controller = _PromptController()
          ..connected = true
          ..canDownloadFlag = true
          ..asrConfiguredFlag = true
          ..files = <OfflineFileEntry>[file]
          ..downloadOutcome = LocalTranscriptionOutcome(
            status: LocalTranscriptionStatus.destinationChanged,
            message: message,
            destinationChanged: true,
            destinationOff: false,
            previousDestination: _destinationFor(_localProfile()),
            newDestination: _destinationFor(_cloudProfile(port: _portA)),
            remainingPaths: const <String>[
              '/tmp/1783917504_Downloaded.opus',
            ],
          );
        addTearDown(controller.dispose);

        await _pumpFiles(tester, controller);
        await tester.tap(find.text(_zh.libraryTabDeviceCount(1)));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey<String>('device-recording-row-$fileId')),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey<String>('device-row-menu-$fileId-transcribe')),
        );
        await tester.pumpAndSettle();

        expect(controller.downloadCalls.map((f) => f.fileId), [fileId]);
        expect(find.text(message), findsOneWidget);
        expect(find.text(_zh.detailTranscribeCancelled), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });
}

class _TranscribeStep {
  _TranscribeStep(this.outcome, {this.pending});

  final BatchTranscriptionOutcome outcome;
  final PendingTranscriptionApproval? pending;
}

class _ApproveStep {
  _ApproveStep(this.outcome, {this.gate, this.pending});

  final BatchTranscriptionOutcome outcome;
  final Completer<void>? gate;
  final PendingTranscriptionApproval? pending;
}

/// Scripted controller for the destination-change prompt UI.
class _PromptController extends RecorderController {
  _PromptController() : super(loadPersistedState: false);

  final Map<String, RecordingViewData> views = <String, RecordingViewData>{};
  bool asrConfiguredFlag = true;
  bool canDownloadFlag = true;

  final ValueNotifier<LocalTranscriptionProgress?> transcription =
      ValueNotifier<LocalTranscriptionProgress?>(null);

  final List<_TranscribeStep> transcribeSteps = <_TranscribeStep>[];
  final List<_ApproveStep> approveSteps = <_ApproveStep>[];
  final List<({List<String> paths, bool overwrite})> batchCalls =
      <({List<String> paths, bool overwrite})>[];
  final List<String> singleCalls = <String>[];
  final List<OfflineFileEntry> downloadCalls = <OfflineFileEntry>[];

  LocalTranscriptionOutcome singleOutcome =
      const LocalTranscriptionOutcome.failed('');
  LocalTranscriptionOutcome downloadOutcome =
      const LocalTranscriptionOutcome.failed('');

  int approveCalls = 0;
  int cancelCalls = 0;
  PendingTranscriptionApproval? _pending;

  @override
  bool get asrConfigured => asrConfiguredFlag;

  @override
  bool get canDownloadOverBle => canDownloadFlag;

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
  PendingTranscriptionApproval? get pendingTranscriptionApproval => _pending;

  @override
  Future<BatchTranscriptionOutcome> transcribeLocalExports(
    Iterable<String> paths, {
    bool overwriteExisting = false,
  }) async {
    final list = paths.toList(growable: false);
    batchCalls.add((paths: list, overwrite: overwriteExisting));
    if (transcribeSteps.isEmpty) {
      return BatchTranscriptionOutcome(
        transcribed: list.length,
        skipped: 0,
        failed: const <BatchTranscriptionFailure>[],
        remainingPaths: const <String>[],
        cancelled: false,
      );
    }
    final step = transcribeSteps.removeAt(0);
    _pending = step.pending;
    return step.outcome;
  }

  @override
  Future<BatchTranscriptionOutcome?> approvePendingTranscriptionDestination() async {
    approveCalls++;
    final step = approveSteps.removeAt(0);
    final gate = step.gate;
    if (gate != null) await gate.future;
    _pending = step.pending;
    return step.outcome;
  }

  @override
  List<String> cancelPendingTranscriptionDestination() {
    cancelCalls++;
    final pending = _pending;
    _pending = null;
    return pending?.remainingPaths ?? const <String>[];
  }

  @override
  Future<LocalTranscriptionOutcome> transcribeLocalExport(String path) async {
    singleCalls.add(path);
    return singleOutcome;
  }

  @override
  Future<LocalTranscriptionOutcome> downloadAndTranscribeDeviceFile(
    OfflineFileEntry file,
  ) async {
    downloadCalls.add(file);
    return downloadOutcome;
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
