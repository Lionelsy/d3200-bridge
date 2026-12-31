// The storage cleanup sheet while a recording blocks cleanup, and the same
// sheet over an idle library.
//
// Opening the sheet during a recording must still tell the user cleanup is
// unavailable until the take ends: the in-use sentence shows under
// `wav-cleanup-blocked`, the reclaimable summary is absent and the confirm
// button is disabled. Over an idle library the blocked banner is absent, the
// summary is shown, and the confirm button starts disabled because the sheet
// never preselects a WAV; once a candidate is selected it becomes enabled.

import 'dart:io';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/widgets/wav_cleanup_sheet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/app_test_root.dart';
import '../support/localized_app.dart';
import '../support/wav_cleanup_fixtures.dart';

const _blockedKey = ValueKey('wav-cleanup-blocked');
const _confirmKey = ValueKey('wav-cleanup-confirm');
const _summaryKey = ValueKey('wav-cleanup-summary');

late AppTestRoot _root;
late Directory _exports;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('wav_cleanup_sheet_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() async {
    _exports = _root.exportsDir;
    if (await _exports.exists()) {
      await _exports.delete(recursive: true);
    }
    await _exports.create(recursive: true);
  });

  RecorderController controller() {
    final c = RecorderController(
      loadPersistedState: false,
      // The host test runner has no libopus; the cleanup dry-run only reads
      // the WAV/Opus headers, but keep the probe deterministic regardless.
      opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    );
    addTearDown(c.dispose);
    return c;
  }

  Future<void> pumpSheet(WidgetTester tester, RecorderController c) async {
    await pumpLocalized(
      tester,
      Scaffold(body: WavCleanupSheet(controller: c)),
      locale: AppLocale.zh,
      size: const Size(800, 900),
    );
  }

  /// Pumps real file I/O of the sheet's initial scan to completion.
  Future<void> pumpUntil(
    WidgetTester tester,
    Finder finder, {
    int maxRounds = 400,
  }) async {
    for (var i = 0; i < maxRounds; i++) {
      if (finder.evaluate().isNotEmpty) {
        await tester.pump();
        return;
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.pump(const Duration(milliseconds: 1));
    }
    fail('timed out waiting for $finder');
  }

  FilledButton confirmButton(WidgetTester tester) =>
      tester.widget<FilledButton>(find.byKey(_confirmKey));

  testWidgets(
    'cleanup sheet during a recording shows the in-use banner and disables confirm',
    (tester) async {
      final zh = lookupAppLocalizations(const Locale('zh'));
      final pair = writeWavPair(_exports, 4401, frames: 2);
      final c = controller();
      c.exportedPaths = [pair.wavPath];
      c.localPathsByFileId[4401] = pair.wavPath;
      c.recording = true;

      await pumpSheet(tester, c);
      await pumpUntil(tester, find.byKey(_blockedKey));

      expect(find.byKey(_blockedKey), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(_blockedKey)).data,
        zh.wavCleanupStateRecordingInUse,
      );
      expect(
        find.descendant(
          of: find.byKey(_confirmKey),
          matching: find.text(zh.wavCleanupConfirm),
        ),
        findsOneWidget,
      );
      expect(confirmButton(tester).onPressed, isNull);
      expect(find.byKey(_summaryKey), findsNothing);
      expect(
        find.byKey(const ValueKey('wav-cleanup-candidate-4401')),
        findsNothing,
        reason: 'a blocked plan carries no candidate rows to select',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'cleanup sheet over an idle library has no blocked banner and enables confirm after selecting a WAV',
    (tester) async {
      final zh = lookupAppLocalizations(const Locale('zh'));
      final pair = writeWavPair(_exports, 4411, frames: 2);
      final c = controller();
      c.exportedPaths = [pair.wavPath];
      c.localPathsByFileId[4411] = pair.wavPath;

      await pumpSheet(tester, c);
      await pumpUntil(tester, find.byKey(_summaryKey));

      expect(find.byKey(_blockedKey), findsNothing);
      expect(find.byKey(_summaryKey), findsOneWidget);
      final candidate = find.byKey(
        const ValueKey('wav-cleanup-candidate-4411'),
      );
      expect(candidate, findsOneWidget);
      // The sheet never preselects a WAV, so confirm starts disabled.
      expect(confirmButton(tester).onPressed, isNull);

      await tester.ensureVisible(candidate);
      await tester.pump();
      await tester.tap(candidate);
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(_confirmKey),
          matching: find.text(zh.wavCleanupConfirm),
        ),
        findsOneWidget,
      );
      expect(confirmButton(tester).onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    },
  );
}
