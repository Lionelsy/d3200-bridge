import 'dart:io';

import 'package:anker_recorder/platform/app_paths.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/export_provenance.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:path/path.dart' as p;

/// Explicit per-file test root for suites that touch the app's disk layout.
///
/// `test/flutter_test_config.dart` already installs a fallback root for every
/// test file. Suites that used to resolve `systemTemp/AnkerRecorder` on their
/// own install this explicit root instead, so the intent is local and visible:
///
/// ```dart
/// late AppTestRoot root;
/// setUpAll(() async => root = await installAppTestRoot('anker_foo_'));
/// tearDownAll(() async => removeAppTestRoot(root));
/// ```
///
/// Call [installAppTestRoot] before constructing any stream/controller/store:
/// [AppPaths.debugRootOverride] is process-global and `RealtimeFileKeyStore`
/// caches the first resolved file. Never switch roots in the middle of a file.
class AppTestRoot {
  AppTestRoot._(this.root);

  /// The isolated root. Every [AppPaths] base directory resolves to it while
  /// it is installed.
  final Directory root;

  /// `<root>/AnkerRecorder/exports`, not created.
  Directory get exportsDir =>
      Directory(p.join(root.path, AppPaths.appDirName, 'exports'));

  /// `<root>/AnkerRecorder/exports/<fileId>.opus`.
  String exportPath(int fileId) => p.join(exportsDir.path, '$fileId.opus');

  /// `<root>/AnkerRecorder/share`, not created.
  Directory get shareDir =>
      Directory(p.join(root.path, AppPaths.appDirName, 'share'));

  /// `<root>/AnkerRecorder/app_settings.json`.
  File get settingsFile =>
      File(p.join(root.path, AppPaths.appDirName, 'app_settings.json'));

  /// `<root>/AnkerRecorder/bound_device.json`.
  File get deviceFile =>
      File(p.join(root.path, AppPaths.appDirName, 'bound_device.json'));

  /// `<root>/AnkerRecorder/transcripts.json`.
  File get transcriptsFile =>
      File(p.join(root.path, AppPaths.appDirName, 'transcripts.json'));

  /// `<root>/AnkerRecorder/realtime_file_keys.json` (Support collapses onto
  /// the override root).
  File get fileKeysFile =>
      File(p.join(root.path, AppPaths.appDirName, 'realtime_file_keys.json'));
}

/// Creates an isolated root and installs it as [AppPaths.debugRootOverride].
Future<AppTestRoot> installAppTestRoot([
  String prefix = 'anker_test_file_',
]) async {
  final root = await Directory.systemTemp.createTemp(prefix);
  AppPaths.debugRootOverride = root;
  return AppTestRoot._(root);
}

/// Clears the override, drains queued saves, then deletes the root.
Future<void> removeAppTestRoot(AppTestRoot? testRoot) async {
  if (testRoot == null) return;
  if (p.equals(AppPaths.debugRootOverride?.path ?? '', testRoot.root.path)) {
    AppPaths.debugRootOverride = null;
  }
  // Bounded: a widget test can leave a save chained inside a FakeAsync zone
  // that is no longer pumped. A late write can only recreate this root.
  await _drain(AppSettingsStore.debugDrainPendingWrites());
  await _drain(TranscriptStore.debugDrainPendingWrites());
  await _drain(ExportProvenanceIndex.debugDrainPendingWrites());
  try {
    if (await testRoot.root.exists()) {
      await testRoot.root.delete(recursive: true);
    }
  } catch (_) {
    // Best effort: a leftover temp directory must never fail a suite.
  }
}

Future<void> _drain(Future<void> pending) async {
  try {
    await pending.timeout(const Duration(seconds: 2));
  } catch (_) {}
}

/// True when [path] lives under the installed explicit or per-file root.
///
/// Used by path-sensitive tests (share sidecars, transcripts) to prove they
/// never write to the shared `systemTemp/AnkerRecorder` tree.
bool isInsideAppTestRoot(String path) {
  final root = AppPaths.debugRootOverride ?? AppPaths.debugFallbackRoot;
  if (root == null) return false;
  final absolute = p.absolute(path);
  final absoluteRoot = p.absolute(root.path);
  return p.equals(absolute, absoluteRoot) || p.isWithin(absoluteRoot, absolute);
}

/// `AppPaths.exportsDirectory()` under the current test root.
Future<Directory> appTestExportsDir() => AppPaths.exportsDirectory();

/// `AppPaths.exportsDirectory()/<fileId>.opus` under the current test root.
Future<String> appTestExportPath(int fileId) async =>
    p.join((await AppPaths.exportsDirectory()).path, '$fileId.opus');

/// `AppPaths.shareDirectory()` under the current test root.
Future<Directory> appTestShareDir() => AppPaths.shareDirectory();

/// `AppPaths.documentsFile('app_settings.json')` under the current test root.
Future<File> appTestSettingsFile() =>
    AppPaths.documentsFile('app_settings.json');

/// `AppPaths.documentsFile('transcripts.json')` under the current test root.
Future<File> appTestTranscriptsFile() =>
    AppPaths.documentsFile('transcripts.json');

/// `AppPaths.supportFile('realtime_file_keys.json')` under the current root.
Future<File> appTestFileKeysFile() =>
    AppPaths.supportFile('realtime_file_keys.json');
