import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Single owner of the app's on-disk locations.
///
/// Before this class every store/service resolved its own directory with a
/// local `catch (_) => Directory.systemTemp` fallback. Under `flutter test`
/// path_provider has no plugin, so all of them collapsed onto one shared
/// `systemTemp/AnkerRecorder` tree: parallel test files appended to, and
/// deleted, each other's exports, settings and file keys (D13).
///
/// Production layout is unchanged and deliberately split by base directory:
///  * Documents/AnkerRecorder: settings, bound device, transcripts, exports;
///  * Support/AnkerRecorder: realtime file keys (must stay in Support, not
///    Documents, or an upgrade cannot find keys written by earlier builds);
///  * Temp/AnkerRecorder: share sidecars. `getTemporaryDirectory()` is the
///    same TMPDIR that `Directory.systemTemp` resolves for the app, so this
///    keeps the old location without hardcoding a non-sandboxed path.
///
/// Resolution order (highest first):
///  1. file-level overrides such as `AppSettingsStore.debugFileOverride`
///     (checked by the caller before calling into this class);
///  2. [debugRootOverride] — an explicit test root, covers every base;
///  3. a successful path_provider lookup, including a mocked one;
///  4. [debugFallbackRoot] — only when path_provider throws, so tests keep
///     their own mocked directories;
///  5. under `FLUTTER_TEST`, a cached unique `anker_test_unconfigured_*` root
///     instead of the shared `systemTemp/AnkerRecorder`;
///  6. the real app's `Directory.systemTemp` (path_provider failure only).
class AppPaths {
  AppPaths._();

  /// App-owned folder name under every base directory.
  static const String appDirName = 'AnkerRecorder';

  static const String _exportsDirName = 'exports';
  static const String _shareDirName = 'share';
  static const String _asrSecretsDirName = 'asr_secrets';
  static const String _transcriptionModelsDirName = 'transcription-models';
  static const String _transcriptionModelManifestName = 'manifest.json';
  static const String _transcriptionModelManifestTempName = 'manifest.json.tmp';
  static const String _transcriptionModelContentDirName = 'model';
  static const String _transcriptionModelStagingDirName = '.staging';
  static const String _transcriptionModelTrashDirName = '.trash';
  static const String _hotspotSessionJournalName = 'wifi_hotspot_session.json';
  static final RegExp _profileIdPattern = RegExp(r'^p_[a-z0-9_]{1,32}$');
  static final RegExp _transcriptionModelSegmentPattern = RegExp(
    r'^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$',
  );
  static final RegExp _transcriptionModelTrashEntryPattern = RegExp(
    r'^[A-Za-z0-9][A-Za-z0-9._-]{0,255}$',
  );
  static final RegExp _transcriptionModelControlCharPattern = RegExp(
    r'[\x00-\x1f\x7f-\x9f]',
  );

  /// Explicit per-test root. Set by `installAppTestRoot()` from
  /// `test/support/app_test_root.dart`. Null in production.
  ///
  /// It wins over path_provider for every base directory, so a test that both
  /// installs a root and mocks path_provider still writes under this root.
  @visibleForTesting
  static Directory? debugRootOverride;

  /// Per-test-file fallback root, set by `test/flutter_test_config.dart`.
  /// Used only when path_provider throws; never overrides a mocked provider.
  @visibleForTesting
  static Directory? debugFallbackRoot;

  /// Cached fallback for a `flutter test` process that configured nothing.
  /// Never points at the shared `systemTemp/AnkerRecorder` tree.
  static Future<Directory>? _unconfiguredTestRoot;

  static bool get isFlutterTest =>
      Platform.environment['FLUTTER_TEST'] == 'true';

  /// Stable test-root identity used by in-memory caches to drop stale state
  /// when a suite switches roots. Null outside test overrides.
  static String? get testRootKey =>
      (debugRootOverride ?? debugFallbackRoot)?.path;

  // ── Base directories ────────────────────────────────────────────────

  /// The platform Documents directory (no app folder appended).
  static Future<Directory> documentsDirectory() =>
      _baseDirectory(_Base.documents);

  /// The platform Application Support directory (no app folder appended).
  static Future<Directory> supportDirectory() => _baseDirectory(_Base.support);

  /// The platform temporary directory (no app folder appended).
  static Future<Directory> temporaryDirectory() => _baseDirectory(_Base.temp);

  /// `<documents>/AnkerRecorder`, not created.
  static Future<Directory> appDocumentsDirectory() async =>
      Directory(p.join((await documentsDirectory()).path, appDirName));

  /// `<support>/AnkerRecorder`, not created.
  static Future<Directory> appSupportDirectory() async =>
      Directory(p.join((await supportDirectory()).path, appDirName));

  /// `<temp>/AnkerRecorder`, not created.
  static Future<Directory> appTemporaryDirectory() async =>
      Directory(p.join((await temporaryDirectory()).path, appDirName));

  // ── Files ───────────────────────────────────────────────────────────

  /// A file directly under `<documents>/AnkerRecorder`.
  ///
  /// The app folder is created when it does not exist; the base directory is
  /// assumed to exist (path_provider creates it).
  static Future<File> documentsFile(String fileName) async {
    final dir = await appDocumentsDirectory();
    await _ensureDirectory(dir);
    return File(p.join(dir.path, fileName));
  }

  /// A file directly under `<support>/AnkerRecorder`.
  static Future<File> supportFile(String fileName) async {
    final dir = await appSupportDirectory();
    await _ensureDirectory(dir);
    return File(p.join(dir.path, fileName));
  }

  /// `<support>/AnkerRecorder/wifi_hotspot_session.json`, created directory.
  ///
  /// Journal of an interrupted one-click hotspot export. Never contains a
  /// password; a corrupt file is treated as an interrupted session.
  static Future<File> hotspotSessionJournalFile() =>
      supportFile(_hotspotSessionJournalName);

  /// A diagnostic log path under `<base>/Library/Logs`.
  ///
  /// Inside the App Sandbox `HOME` is the container's `Data` directory, so
  /// this resolves to the same `Library/Logs` folder the bridge helper uses.
  /// Tests that install [debugRootOverride] or [debugFallbackRoot] keep their
  /// logs inside that root. The system-temp path is only the production last
  /// resort when `HOME` is missing.
  static String logsPath(String fileName) {
    final testRoot = debugRootOverride ?? debugFallbackRoot;
    final home = Platform.environment['HOME'];
    final base = testRoot?.path ?? ((home == null || home.isEmpty) ? null : home);
    if (base != null) return p.join(base, 'Library', 'Logs', fileName);
    return p.join(Directory.systemTemp.path, fileName);
  }

  // ── ASR profile secrets ────────────────────────────────────────────

  /// `<support>/AnkerRecorder/asr_secrets`, never created.
  ///
  /// Holds one 0600 JSON file per profile when the Keychain is unavailable.
  static Future<Directory> asrSecretsDirectory() async => Directory(
    p.join(
      (await appSupportDirectory()).path,
      _asrSecretsDirName,
    ),
  );

  /// `<support>/AnkerRecorder/asr_secrets/<profileId>.json`, created directory.
  ///
  /// [profileId] is restricted to the profile id alphabet (no path
  /// separators), so the file can never escape the App container.
  static Future<File> asrSecretBundleFile(String profileId) async {
    if (!_profileIdPattern.hasMatch(profileId)) {
      throw ArgumentError.value(profileId, 'profileId', 'invalid profile id');
    }
    final dir = await asrSecretsDirectory();
    await _ensureDirectory(dir);
    return File(p.join(dir.path, '$profileId.json'));
  }

  // ── Local transcription models ────────────────────────────────────

  /// `<support>/AnkerRecorder/transcription-models`, never created.
  ///
  /// Each model owns a subdirectory holding `model/` (the committed,
  /// read-only model directory), `manifest.json`, a deterministic
  /// `.staging/<relativePath>.part` tree for in-flight downloads and `.trash/`
  /// for atomic swap rollback (legacy runId staging helpers remain below).
  static Future<Directory> transcriptionModelsDirectory() async => Directory(
    p.join((await appSupportDirectory()).path, _transcriptionModelsDirName),
  );

  /// `<support>/AnkerRecorder/transcription-models/<modelId>`, never created.
  ///
  /// [modelId] is restricted to a safe single path segment so it can never
  /// escape the models directory.
  static Future<Directory> transcriptionModelDirectory(String modelId) async {
    _validateTranscriptionModelId(modelId);
    final models = await transcriptionModelsDirectory();
    return Directory(p.join(models.path, modelId));
  }

  /// `<support>/AnkerRecorder/transcription-models/<modelId>/model`,
  /// never created.
  ///
  /// This is the atomically committed model directory passed to the local
  /// engine helper; relative file paths mirror the upstream repository.
  static Future<Directory> transcriptionModelReadyDirectory(
    String modelId,
  ) async {
    _validateTranscriptionModelId(modelId);
    final dir = await transcriptionModelDirectory(modelId);
    return Directory(p.join(dir.path, _transcriptionModelContentDirName));
  }

  /// `<support>/AnkerRecorder/transcription-models/<modelId>/model/<path>`,
  /// never created.
  ///
  /// [relativePath] must be a safe `/`-separated relative path (no `..`,
  /// absolute path, empty segment, backslash or control character).
  static Future<File> transcriptionModelContentFile(
    String modelId,
    String relativePath,
  ) async {
    _validateTranscriptionModelId(modelId);
    validateTranscriptionModelRelativePath(relativePath);
    final dir = await transcriptionModelReadyDirectory(modelId);
    return File(
      p.joinAll(<String>[dir.path, ...relativePath.split('/')]),
    );
  }

  /// `<support>/AnkerRecorder/transcription-models/<modelId>/<fileName>`,
  /// never created.
  ///
  /// Legacy single-file layout helper kept for path validation and cleanup;
  /// multi-file model downloads never write here. Both segments are validated
  /// as single safe path segments.
  static Future<File> transcriptionModelFile(
    String modelId,
    String fileName,
  ) async {
    _validateTranscriptionModelId(modelId);
    _validateTranscriptionModelFileName(fileName);
    final dir = await transcriptionModelDirectory(modelId);
    return File(p.join(dir.path, fileName));
  }

  /// `<support>/AnkerRecorder/transcription-models/<modelId>/<fileName>.part`,
  /// never created.
  ///
  /// Legacy single-file partial download helper; kept for validation tests.
  static Future<File> transcriptionModelPartFile(
    String modelId,
    String fileName,
  ) async {
    final file = await transcriptionModelFile(modelId, fileName);
    return File('${file.path}.part');
  }

  /// `<support>/AnkerRecorder/transcription-models/<modelId>/manifest.json`,
  /// never created.
  static Future<File> transcriptionModelManifestFile(String modelId) async {
    _validateTranscriptionModelId(modelId);
    final dir = await transcriptionModelDirectory(modelId);
    return File(p.join(dir.path, _transcriptionModelManifestName));
  }

  /// `<support>/AnkerRecorder/transcription-models/<modelId>/.staging`,
  /// never created.
  static Future<Directory> transcriptionModelStagingRootDirectory(
    String modelId,
  ) async {
    _validateTranscriptionModelId(modelId);
    final dir = await transcriptionModelDirectory(modelId);
    return Directory(p.join(dir.path, _transcriptionModelStagingDirName));
  }

  /// `<support>/AnkerRecorder/transcription-models/<modelId>/.staging/<runId>`,
  /// never created.
  static Future<Directory> transcriptionModelStagingDirectory(
    String modelId,
    String runId,
  ) async {
    _validateTranscriptionModelId(modelId);
    _validateTranscriptionModelRunId(runId);
    final root = await transcriptionModelStagingRootDirectory(modelId);
    return Directory(p.join(root.path, runId));
  }

  /// `<modelId>/.staging/<runId>/<relativePath>`, never created.
  static Future<File> transcriptionModelStagingFile(
    String modelId,
    String runId,
    String relativePath,
  ) async {
    final dir = await transcriptionModelStagingDirectory(modelId, runId);
    validateTranscriptionModelRelativePath(relativePath);
    return File(
      p.joinAll(<String>[dir.path, ...relativePath.split('/')]),
    );
  }

  /// `<modelId>/.staging/<runId>/<relativePath>.part`, never created.
  static Future<File> transcriptionModelStagingPartFile(
    String modelId,
    String runId,
    String relativePath,
  ) async {
    final file = await transcriptionModelStagingFile(
      modelId,
      runId,
      relativePath,
    );
    return File('${file.path}.part');
  }

  /// `<support>/AnkerRecorder/transcription-models/<modelId>/.trash`,
  /// never created. Holds the previous `model/` during an atomic commit.
  static Future<Directory> transcriptionModelTrashRootDirectory(
    String modelId,
  ) async {
    _validateTranscriptionModelId(modelId);
    final dir = await transcriptionModelDirectory(modelId);
    return Directory(p.join(dir.path, _transcriptionModelTrashDirName));
  }

  /// `<support>/AnkerRecorder/transcription-models/<modelId>/.trash/<stamp>`,
  /// never created.
  static Future<Directory> transcriptionModelTrashDirectory(
    String modelId,
    String stamp,
  ) async {
    _validateTranscriptionModelId(modelId);
    _validateTranscriptionModelRunId(stamp);
    final root = await transcriptionModelTrashRootDirectory(modelId);
    return Directory(p.join(root.path, stamp));
  }

  /// `<support>/AnkerRecorder/transcription-models/.trash`, never created.
  ///
  /// Root-level trash for migrating or removing whole legacy model
  /// directories; cleaned on refresh and delete.
  static Future<Directory> transcriptionModelsTrashDirectory() async =>
      Directory(
        p.join(
          (await transcriptionModelsDirectory()).path,
          _transcriptionModelTrashDirName,
        ),
      );

  /// `<support>/AnkerRecorder/transcription-models/.trash/<entryName>`,
  /// never created.
  static Future<Directory> transcriptionModelsTrashEntryDirectory(
    String entryName,
  ) async {
    if (!_transcriptionModelTrashEntryPattern.hasMatch(entryName) ||
        entryName == _transcriptionModelManifestName ||
        entryName == _transcriptionModelManifestTempName) {
      throw ArgumentError.value(entryName, 'entryName', 'invalid trash name');
    }
    final root = await transcriptionModelsTrashDirectory();
    return Directory(p.join(root.path, entryName));
  }

  /// Whether [relativePath] is a safe `/`-separated relative model path.
  ///
  /// Rejects empty paths and empty segments, `.` and `..` segments, leading
  /// or trailing separators, absolute paths, backslashes, control characters
  /// and segment characters outside `[A-Za-z0-9._-]`.
  static bool isSafeTranscriptionModelRelativePath(String relativePath) {
    if (relativePath.isEmpty || relativePath.length > 1024) return false;
    if (relativePath.startsWith('/') || relativePath.endsWith('/')) {
      return false;
    }
    if (relativePath.contains(r'\')) return false;
    if (_transcriptionModelControlCharPattern.hasMatch(relativePath)) {
      return false;
    }
    if (p.isAbsolute(relativePath)) return false;
    final segments = relativePath.split('/');
    if (segments.isEmpty) return false;
    for (final segment in segments) {
      if (segment.isEmpty || segment == '.' || segment == '..') return false;
      if (!_transcriptionModelSegmentPattern.hasMatch(segment)) return false;
    }
    return true;
  }

  /// Throws [ArgumentError] when [relativePath] is not a safe relative path.
  static void validateTranscriptionModelRelativePath(String relativePath) {
    if (!isSafeTranscriptionModelRelativePath(relativePath)) {
      throw ArgumentError.value(
        relativePath,
        'relativePath',
        'invalid model relative path',
      );
    }
  }

  // ── Exports ─────────────────────────────────────────────────────────

  /// `<documents>/AnkerRecorder/exports`, never created.
  ///
  /// Callers that treat "no directory" as "no local exports" (the local
  /// library loader) must keep using this variant.
  static Future<Directory> exportsDirectory() async => Directory(
    p.join((await documentsDirectory()).path, appDirName, _exportsDirName),
  );

  /// `<documents>/AnkerRecorder/exports`, created recursively.
  static Future<Directory> ensureExportsDirectory() async {
    final dir = await exportsDirectory();
    await _ensureDirectory(dir);
    return dir;
  }

  // ── Share sidecars ──────────────────────────────────────────────────

  /// `<temp>/AnkerRecorder/share`, never created.
  static Future<Directory> shareDirectory() async => Directory(
    p.join((await temporaryDirectory()).path, appDirName, _shareDirName),
  );

  /// `<temp>/AnkerRecorder/share`, created recursively.
  static Future<Directory> ensureShareDirectory() async {
    final dir = await shareDirectory();
    await _ensureDirectory(dir);
    return dir;
  }

  // ── Internals ───────────────────────────────────────────────────────

  static void _validateTranscriptionModelId(String modelId) {
    if (!_transcriptionModelSegmentPattern.hasMatch(modelId) ||
        modelId == _transcriptionModelManifestName ||
        modelId == _transcriptionModelManifestTempName) {
      throw ArgumentError.value(modelId, 'modelId', 'invalid model id');
    }
  }

  static void _validateTranscriptionModelFileName(String fileName) {
    if (!_transcriptionModelSegmentPattern.hasMatch(fileName) ||
        fileName == _transcriptionModelManifestName ||
        fileName == _transcriptionModelManifestTempName) {
      throw ArgumentError.value(fileName, 'fileName', 'invalid file name');
    }
  }

  static void _validateTranscriptionModelRunId(String runId) {
    if (!_transcriptionModelSegmentPattern.hasMatch(runId) ||
        runId == _transcriptionModelManifestName ||
        runId == _transcriptionModelManifestTempName) {
      throw ArgumentError.value(runId, 'runId', 'invalid run id');
    }
  }

  static Future<Directory> _baseDirectory(_Base base) async {
    final override = debugRootOverride;
    if (override != null) return override;
    try {
      return await base.resolve();
    } catch (error) {
      final fallback = debugFallbackRoot;
      if (fallback != null) return fallback;
      if (isFlutterTest) {
        return _unconfiguredTestRoot ??= Directory.systemTemp.createTemp(
          'anker_test_unconfigured_',
        );
      }
      // Production-only last resort: path_provider failed (e.g. a plugin
      // registration problem). Keep the historical system temp location.
      debugPrint('[AppPaths] ${base.name} unavailable ($error); using temp');
      return Directory.systemTemp;
    }
  }

  static Future<void> _ensureDirectory(Directory dir) async {
    if (!await dir.exists()) await dir.create(recursive: true);
  }
}

enum _Base {
  documents,
  support,
  temp;

  Future<Directory> resolve() => switch (this) {
    _Base.documents => getApplicationDocumentsDirectory(),
    _Base.support => getApplicationSupportDirectory(),
    _Base.temp => getTemporaryDirectory(),
  };
}
