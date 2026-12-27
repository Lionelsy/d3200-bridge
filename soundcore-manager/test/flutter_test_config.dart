import 'dart:async';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/platform/bridge_service.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// Per-test-file isolation root.
///
/// `flutter test` runs test files concurrently. Before this hook every store
/// and service that could not reach path_provider fell back to the shared
/// `systemTemp/AnkerRecorder` tree, so one file could append to / delete
/// another file's `<fileId>.opus`, settings, transcripts and file keys.
///
/// Each test file now gets a unique fallback root. It is only consulted when
/// path_provider throws, so suites that mock path_provider keep their own
/// directory and files that never touch app paths are unaffected.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  // Pin "follow system" to Simplified Chinese for every test file. The
  // flutter_test binding reports `en_US` by default, so production roots that
  // resolve the `system` preference would otherwise switch to English and
  // break the existing Chinese UI expectations.
  AppLocaleResolver.debugSystemLocalesOverride = const <Locale>[
    Locale('zh', 'CN'),
  ];
  final root = await Directory.systemTemp.createTemp('anker_test_');
  AppPaths.debugFallbackRoot = root;
  // `BridgeService` resolves its profile file from `$HOME`, which
  // `AppPaths` cannot redirect. Without this seam every test that constructs
  // `RecorderController(loadPersistedState: true)` writes the developer's real
  // `~/Library/Application Support/AnkerRecorder/audio_profile.json`.
  // Point it at this file's unique root; the production default stays null.
  BridgeService.debugProfileFileOverride = File(
    '${root.path}/${AppPaths.appDirName}/audio_profile.json',
  );

  tearDownAll(() async {
    // A queued save must not recreate the root after we delete it. The drain
    // is bounded: a widget test can leave `_pendingSave` chained inside a
    // FakeAsync zone that is never pumped again, and awaiting that forever
    // would hang the whole file. A late write can only recreate this file's
    // own unique root, never the shared AnkerRecorder tree.
    await _drain(AppSettingsStore.debugDrainPendingWrites());
    await _drain(TranscriptStore.debugDrainPendingWrites());
    await _drain(ExportProvenanceIndex.debugDrainPendingWrites());
    await _drain(BridgeService.instance.debugProfileWritesIdle);
    AppPaths.debugFallbackRoot = null;
    // The override deliberately stays installed: a late profile write would
    // only recreate this deleted per-file root, never the real HOME. Clearing
    // it here could let such a write fall back to production and leak.
    try {
      if (await root.exists()) await root.delete(recursive: true);
    } catch (_) {
      // Best effort: a leftover temp directory must never fail a suite.
    }
  });

  await testMain();
}

Future<void> _drain(Future<void> pending) async {
  try {
    await pending.timeout(const Duration(seconds: 2));
  } catch (_) {
    // Timed out or failed: deletion is still safe (unique root).
  }
}
