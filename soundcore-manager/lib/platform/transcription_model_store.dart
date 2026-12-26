// Download, verify, resume and delete multi-file local transcription models.
//
// ignore_for_file: prefer_initializing_formals
//
// Layout (owned by AppPaths):
//   <support>/AnkerRecorder/transcription-models/<modelId>/model/<relPath>
//   <support>/AnkerRecorder/transcription-models/<modelId>/manifest.json
//   <support>/AnkerRecorder/transcription-models/<modelId>/.staging/<relPath>.part
//   <support>/AnkerRecorder/transcription-models/<modelId>/.trash/<stamp>
//
// State machine: notDownloaded -> downloading -> verifying -> ready | failed.
// Every file is pinned to the catalog's exact byte size and SHA-256; a custom
// mirror root URL is only a transport override and never weakens those checks.
// Staging is deterministic per model: cancellation and transient network
// failures keep valid `.part` and verified staged files so a later download or
// app launch can resume across processes; only size / SHA-256 / invalid-range
// mismatches discard the affected `.part`. Previously committed `model/`
// directories stay untouched until an atomic commit.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:pointycastle/digests/sha256.dart';

import 'app_paths.dart';
import 'model_transfer.dart';
import 'transcription_model_catalog.dart';

/// Lifecycle status of one model directory.
enum TranscriptionModelStatus {
  notDownloaded,
  downloading,
  verifying,
  ready,
  failed,
}

/// Immutable snapshot of one model's state.
@immutable
class TranscriptionModelState {
  const TranscriptionModelState({
    required this.modelId,
    required this.status,
    this.downloadedBytes = 0,
    this.totalBytes = 0,
    this.error,
  });

  final String modelId;
  final TranscriptionModelStatus status;
  final int downloadedBytes;
  final int totalBytes;

  /// Stable ASCII failure code, or null. User-facing copy is mapped by the UI.
  final String? error;

  bool get isReady => status == TranscriptionModelStatus.ready;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TranscriptionModelState &&
          other.modelId == modelId &&
          other.status == status &&
          other.downloadedBytes == downloadedBytes &&
          other.totalBytes == totalBytes &&
          other.error == error;

  @override
  int get hashCode =>
      Object.hash(modelId, status, downloadedBytes, totalBytes, error);

  @override
  String toString() =>
      'TranscriptionModelState($modelId, $status, '
      '$downloadedBytes/$totalBytes, error: $error)';
}

/// Stable ASCII error codes recorded in [TranscriptionModelState.error].
abstract final class TranscriptionModelErrors {
  static const String invalidModel = 'invalid-model';
  static const String invalidSource = 'invalid-source';
  static const String invalidMirrorUrl = 'mirror-url-invalid';
  static const String noSource = 'no-source';
  static const String diskCheckFailed = 'disk-check-failed';
  static const String insufficientDiskSpace = 'insufficient-disk-space';
  static const String networkFailed = 'network-failed';
  static const String ioFailed = 'io-failed';
  static const String httpStatusPrefix = 'http-status-';
  static const String contentLengthMismatch = 'content-length-mismatch';
  static const String sizeMismatch = 'size-mismatch';
  static const String checksumMismatch = 'checksum-mismatch';
  static const String invalidModelDir = 'invalid-model-dir';
  static const String missingFile = 'missing-file';
  static const String manifestWriteFailed = 'manifest-write-failed';
  static const String proxyUnsupported = 'proxy-unsupported';
  static const String deleteFailed = 'delete-failed';
}

/// Semantic classification of [TranscriptionModelState.error] for UI copy.
enum TranscriptionModelErrorKind {
  generic,
  invalidModel,
  invalidSource,
  invalidMirrorUrl,
  noSource,
  diskCheckFailed,
  insufficientDiskSpace,
  networkFailed,
  ioFailed,
  httpStatus,
  contentLengthMismatch,
  sizeMismatch,
  checksumMismatch,
  invalidFile,
  manifestWriteFailed,
  proxyUnsupported,
  deleteFailed,
}

/// Decoded error code plus parsed HTTP status (for [httpStatus]).
@immutable
class TranscriptionModelErrorInfo {
  const TranscriptionModelErrorInfo(this.kind, {this.httpStatus});

  final TranscriptionModelErrorKind kind;
  final int? httpStatus;
}

/// Classifies a stable error code without exposing markup/format details to
/// the settings UI.
TranscriptionModelErrorInfo describeTranscriptionModelError(String? error) {
  if (error == null || error.isEmpty) {
    return const TranscriptionModelErrorInfo(
      TranscriptionModelErrorKind.generic,
    );
  }
  if (error.startsWith(TranscriptionModelErrors.httpStatusPrefix)) {
    final code = int.tryParse(
      error.substring(TranscriptionModelErrors.httpStatusPrefix.length),
    );
    if (code != null) {
      return TranscriptionModelErrorInfo(
        TranscriptionModelErrorKind.httpStatus,
        httpStatus: code,
      );
    }
    return const TranscriptionModelErrorInfo(
      TranscriptionModelErrorKind.generic,
    );
  }
  final kind = switch (error) {
    TranscriptionModelErrors.invalidModel =>
      TranscriptionModelErrorKind.invalidModel,
    TranscriptionModelErrors.invalidSource =>
      TranscriptionModelErrorKind.invalidSource,
    TranscriptionModelErrors.invalidMirrorUrl =>
      TranscriptionModelErrorKind.invalidMirrorUrl,
    TranscriptionModelErrors.noSource => TranscriptionModelErrorKind.noSource,
    TranscriptionModelErrors.diskCheckFailed =>
      TranscriptionModelErrorKind.diskCheckFailed,
    TranscriptionModelErrors.insufficientDiskSpace =>
      TranscriptionModelErrorKind.insufficientDiskSpace,
    TranscriptionModelErrors.networkFailed =>
      TranscriptionModelErrorKind.networkFailed,
    TranscriptionModelErrors.ioFailed => TranscriptionModelErrorKind.ioFailed,
    TranscriptionModelErrors.contentLengthMismatch =>
      TranscriptionModelErrorKind.contentLengthMismatch,
    TranscriptionModelErrors.sizeMismatch =>
      TranscriptionModelErrorKind.sizeMismatch,
    TranscriptionModelErrors.checksumMismatch =>
      TranscriptionModelErrorKind.checksumMismatch,
    TranscriptionModelErrors.invalidModelDir ||
    TranscriptionModelErrors.missingFile =>
      TranscriptionModelErrorKind.invalidFile,
    TranscriptionModelErrors.manifestWriteFailed =>
      TranscriptionModelErrorKind.manifestWriteFailed,
    TranscriptionModelErrors.proxyUnsupported =>
      TranscriptionModelErrorKind.proxyUnsupported,
    TranscriptionModelErrors.deleteFailed =>
      TranscriptionModelErrorKind.deleteFailed,
    _ => TranscriptionModelErrorKind.generic,
  };
  return TranscriptionModelErrorInfo(kind);
}

/// Shared multi-file model download/verification store.
///
/// [rootOverride] replaces the `<support>/AnkerRecorder/transcription-models`
/// root directory (model directories live in `<rootOverride>/<modelId>/...`)
/// and is intended for tests. Normal path resolution, validation and layout
/// stay in `AppPaths`.
class TranscriptionModelStore extends ChangeNotifier {
  @visibleForTesting
  TranscriptionModelStore({
    ModelTransferPlatform? platform,
    HttpClient Function()? httpClientFactory,
    Directory? rootOverride,
    DateTime Function()? now,
    Duration bodyIdleTimeout = const Duration(seconds: 30),
    Duration responseHeaderTimeout = const Duration(seconds: 30),
    Duration fileRetryBaseDelay = const Duration(milliseconds: 100),
  }) : _platform = platform,
       _httpClientFactory = httpClientFactory,
       _rootOverride = rootOverride,
       _now = now,
       _bodyIdleTimeout = bodyIdleTimeout,
       _responseHeaderTimeout = responseHeaderTimeout,
       _fileRetryBaseDelay = fileRetryBaseDelay;

  /// Process-wide store used by the app.
  static TranscriptionModelStore get instance =>
      _debugInstance ?? _defaultInstance;

  static final TranscriptionModelStore _defaultInstance =
      TranscriptionModelStore();
  static TranscriptionModelStore? _debugInstance;

  /// Replaces [instance] for tests; null restores the default store.
  @visibleForTesting
  static set debugInstance(TranscriptionModelStore? value) {
    _debugInstance = value;
  }

  static final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');
  static const Duration _progressNotifyInterval = Duration(milliseconds: 100);
  static const int _manifestSchema = 2;
  static const int _maxConcurrentFileDownloads = 3;
  static const int _maxFileAttempts = 3;
  static const int _maxRedirects = 5;
  static const String _manifestConfigPath = 'config.json';
  static const String _modelWeightsName = 'model.safetensors';
  static const String _modelIndexName = 'model.safetensors.index.json';
  static const String _partSuffix = '.part';

  static const Set<String> _allowedModelTypes = <String>{
    'qwen3_asr',
    'whisper',
  };
  static const Set<String> _allowedSourceLabels = <String>{
    'huggingface',
    'modelscope',
    'mirror',
  };
  static const Map<String, List<String>> _requiredFilesByFamily =
      <String, List<String>>{
        'qwen3_asr': <String>[
          'config.json',
          'tokenizer_config.json',
          'vocab.json',
          'merges.txt',
        ],
        'whisper': <String>[
          'config.json',
          'tokenizer.json',
          'tokenizer_config.json',
          'vocab.json',
          'merges.txt',
          'normalizer.json',
          'added_tokens.json',
          'special_tokens_map.json',
        ],
      };

  final ModelTransferPlatform? _platform;
  final HttpClient Function()? _httpClientFactory;
  final Directory? _rootOverride;
  final DateTime Function()? _now;
  final Duration _bodyIdleTimeout;
  final Duration _responseHeaderTimeout;
  final Duration _fileRetryBaseDelay;

  final Map<String, TranscriptionModelState> _states =
      <String, TranscriptionModelState>{};
  final Map<String, _ActiveDownload> _active = <String, _ActiveDownload>{};
  final Map<String, TranscriptionModel> _knownModels =
      <String, TranscriptionModel>{
        for (final model in TranscriptionModelCatalog.models) model.id: model,
      };

  bool _disposed = false;
  int _generation = 0;

  ModelTransferPlatform get _platformOrInstance =>
      _platform ?? ModelTransferPlatform.instance;

  // ── State queries ───────────────────────────────────────────────────

  /// Current state for a catalog model id; unknown ids report notDownloaded.
  TranscriptionModelState stateFor(String modelId) {
    final existing = _states[modelId];
    if (existing != null) return existing;
    final model =
        _knownModels[modelId] ?? TranscriptionModelCatalog.byId(modelId);
    return TranscriptionModelState(
      modelId: modelId,
      status: TranscriptionModelStatus.notDownloaded,
      downloadedBytes: 0,
      totalBytes: model?.bytes ?? 0,
    );
  }

  /// Current state for [model], registering it so [refresh] can scan it.
  TranscriptionModelState stateOf(TranscriptionModel model) {
    _knownModels[model.id] = model;
    return stateFor(model.id);
  }

  /// True while the in-memory state is [TranscriptionModelStatus.ready].
  bool isReady(String modelId) => stateFor(modelId).isReady;

  /// Minimum free bytes required before downloading a model of [modelBytes]:
  /// `ceil(modelBytes * 1.2)`.
  static int requiredDiskBytesFor(int modelBytes) => (modelBytes * 6 + 4) ~/ 5;

  // ── Disk manifest / lookup ──────────────────────────────────────────

  /// Reads `<modelId>/manifest.json`, or returns null when missing/corrupt.
  Future<Map<String, Object?>?> readManifest(String modelId) async {
    try {
      final file = await _manifestFileForId(modelId);
      return await _readManifestMap(file);
    } catch (_) {
      return null;
    }
  }

  /// Returns the verified model directory `<modelId>/model`, or null when the
  /// manifest does not match the catalog entry, is not schema-2/catalogVersion
  /// 2, or any pinned file is missing or has a different byte size.
  ///
  /// Full SHA-256 digests are verified while downloading; callers trust the
  /// verified record written after the download-time streaming hash.
  Future<Directory?> readyDirectory(TranscriptionModel model) async {
    _knownModels[model.id] = model;
    try {
      if (!_modelFilesAreValid(model)) return null;
      final manifestFile = await _manifestFileForId(model.id);
      final manifest = await _readManifestMap(manifestFile);
      if (manifest == null || !_manifestMatches(model, manifest)) return null;
      final modelDir = await _readyDirectoryFor(model.id);
      final dirType = await FileSystemEntity.type(
        modelDir.path,
        followLinks: false,
      );
      if (dirType != FileSystemEntityType.directory) return null;
      for (final file in model.files) {
        final contentFile = await _contentFileFor(model.id, file.path);
        if (!await _isRegularFile(contentFile.path)) return null;
        if (await contentFile.length() != file.bytes) return null;
      }
      return modelDir;
    } catch (_) {
      return null;
    }
  }

  /// Re-scans disk for every known model and refreshes idle states.
  ///
  /// Models with an in-flight download or verification keep their live state.
  /// Before scanning, legacy single-file manifests/directories and stale
  /// staging, partial and trash remnants are migrated and cleaned up.
  Future<void> refresh() async {
    final generation = ++_generation;
    await _migrateAndCleanup();
    if (_disposed || generation != _generation) return;
    var changed = false;
    for (final model in _knownModels.values.toList(growable: false)) {
      if (_active.containsKey(model.id)) continue;
      final TranscriptionModelState next;
      final ready = await readyDirectory(model);
      if (_disposed || generation != _generation) return;
      if (_active.containsKey(model.id)) continue;
      if (ready != null) {
        next = TranscriptionModelState(
          modelId: model.id,
          status: TranscriptionModelStatus.ready,
          downloadedBytes: model.bytes,
          totalBytes: model.bytes,
        );
      } else {
        int stagedBytes = 0;
        try {
          final stagingDir = await _stagingRootFor(model.id);
          if (_disposed || generation != _generation) return;
          if (_active.containsKey(model.id)) continue;
          stagedBytes = await _stagedBytesFor(model, stagingDir);
        } catch (_) {
          stagedBytes = 0;
        }
        if (_disposed || generation != _generation) return;
        if (_active.containsKey(model.id)) continue;
        if (stagedBytes > model.bytes) stagedBytes = model.bytes;
        next = TranscriptionModelState(
          modelId: model.id,
          status: TranscriptionModelStatus.notDownloaded,
          downloadedBytes: stagedBytes,
          totalBytes: model.bytes,
        );
      }
      if (_states[model.id] != next) changed = true;
      _states[model.id] = next;
    }
    if (changed && !_disposed) notifyListeners();
  }

  // ── Download / cancel / delete ──────────────────────────────────────

  /// Downloads [model], resuming existing staged `.part` files when possible.
  ///
  /// Source precedence:
  /// - [TranscriptionModelDownloadSource.customMirror] requires a valid
  ///   complete `http`/`https` [mirrorUrl] root URL.
  /// - [TranscriptionModelDownloadSource.modelScope] and
  ///   [TranscriptionModelDownloadSource.huggingFace] use only that catalog
  ///   transport source (ignoring any leftover [mirrorUrl]).
  /// - [TranscriptionModelDownloadSource.auto] uses a non-empty [mirrorUrl]
  ///   when explicitly provided for backward compatibility, and otherwise tries
  ///   catalog sources ordered by [preferModelScope] (`[modelScope,
  ///   huggingFace]` when true, `[huggingFace, modelScope]` when false).
  ///
  /// All sources enforce the pinned per-file byte size and SHA-256. Calling
  /// download while the same model is already active joins the in-flight
  /// operation. The returned future never throws; failures are recorded in
  /// state.
  Future<void> download(
    TranscriptionModel model, {
    String? mirrorUrl,
    TranscriptionModelDownloadSource downloadSource =
        TranscriptionModelDownloadSource.auto,
    bool preferModelScope = false,
  }) {
    final active = _active[model.id];
    if (active != null) return active.future;
    _knownModels[model.id] = model;
    _generation++;
    final task = _ActiveDownload(model);
    final completer = Completer<void>();
    task.future = completer.future;
    _active[model.id] = task;
    _runDownloadGuarded(
      task,
      model,
      mirrorUrl,
      downloadSource,
      preferModelScope,
      completer,
    );
    return completer.future;
  }

  /// Cancels an active download or verification, keeps valid staged bytes for
  /// a later resume and preserves any previously committed `model/` directory.
  ///
  /// Does nothing when the model is idle and never throws.
  Future<void> cancel(String modelId) async {
    final task = _active[modelId];
    if (task == null) return;
    task.cancelRequested = true;
    task.stopRequested = true;
    _abortTask(task);
    try {
      await task.future;
    } catch (_) {
      // Cancellation must never surface as an exception.
    }
  }

  /// Cancels any active transfer, removes the model directory, and resets
  /// state to notDownloaded. Also clears root-level trash entries for the
  /// model left by migrations.
  Future<void> deleteModel(String modelId) async {
    if (_active.containsKey(modelId)) {
      await cancel(modelId);
    }
    _generation++;
    final model =
        _knownModels[modelId] ?? TranscriptionModelCatalog.byId(modelId);
    try {
      final dir = await _directoryForId(modelId);
      if (await dir.exists()) await dir.delete(recursive: true);
      await _cleanupRootTrash();
      _setState(
        TranscriptionModelState(
          modelId: modelId,
          status: TranscriptionModelStatus.notDownloaded,
          downloadedBytes: 0,
          totalBytes: model?.bytes ?? 0,
        ),
      );
    } catch (_) {
      _setState(
        TranscriptionModelState(
          modelId: modelId,
          status: TranscriptionModelStatus.failed,
          downloadedBytes: 0,
          totalBytes: model?.bytes ?? 0,
          error: TranscriptionModelErrors.deleteFailed,
        ),
      );
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    for (final task in _active.values.toList(growable: false)) {
      task.cancelRequested = true;
      task.stopRequested = true;
      _abortTask(task);
    }
    super.dispose();
  }

  // ── Download pipeline ───────────────────────────────────────────────

  void _runDownloadGuarded(
    _ActiveDownload task,
    TranscriptionModel model,
    String? mirrorUrl,
    TranscriptionModelDownloadSource downloadSource,
    bool preferModelScope,
    Completer<void> completer,
  ) {
    () async {
      try {
        await _runDownload(
          task,
          model,
          mirrorUrl,
          downloadSource: downloadSource,
          preferModelScope: preferModelScope,
        );
      } catch (_) {
        if (task.cancelRequested) {
          await _finishCancelled(task, model);
        } else {
          await _fail(task, model, TranscriptionModelErrors.ioFailed);
        }
      } finally {
        if (identical(_active[model.id], task)) {
          _active.remove(model.id);
        }
        if (!completer.isCompleted) completer.complete();
      }
    }();
  }

  Future<void> _runDownload(
    _ActiveDownload task,
    TranscriptionModel model,
    String? mirrorUrl, {
    TranscriptionModelDownloadSource downloadSource =
        TranscriptionModelDownloadSource.auto,
    bool preferModelScope = false,
  }) async {
    if (!_modelFilesAreValid(model)) {
      _setState(
        TranscriptionModelState(
          modelId: model.id,
          status: TranscriptionModelStatus.downloading,
          downloadedBytes: 0,
          totalBytes: model.bytes,
        ),
      );
      await _fail(task, model, TranscriptionModelErrors.invalidModel);
      return;
    }

    final File manifestFile;
    final Directory modelDir;
    try {
      manifestFile = await _manifestFileForId(model.id);
      modelDir = await _directoryForId(model.id);
    } catch (_) {
      _setState(
        TranscriptionModelState(
          modelId: model.id,
          status: TranscriptionModelStatus.downloading,
          downloadedBytes: 0,
          totalBytes: model.bytes,
        ),
      );
      await _fail(task, model, TranscriptionModelErrors.invalidModel);
      return;
    }

    // Already complete and valid: report ready without touching the network.
    final existingManifest = await _readManifestMap(manifestFile);
    if (existingManifest != null && _manifestMatches(model, existingManifest)) {
      final ready = await readyDirectory(model);
      if (ready != null) {
        _setState(
          TranscriptionModelState(
            modelId: model.id,
            status: TranscriptionModelStatus.ready,
            downloadedBytes: model.bytes,
            totalBytes: model.bytes,
          ),
        );
        return;
      }
    }

    if (task.cancelRequested) {
      await _finishCancelled(task, model);
      return;
    }

    final List<TranscriptionModelSource> candidates;
    final String? trimmedMirror = mirrorUrl?.trim();
    final useCustomMirror =
        downloadSource == TranscriptionModelDownloadSource.customMirror ||
        (downloadSource == TranscriptionModelDownloadSource.auto &&
            trimmedMirror != null &&
            trimmedMirror.isNotEmpty);
    if (useCustomMirror) {
      final validated = trimmedMirror == null
          ? null
          : _validateMirrorUrl(trimmedMirror);
      if (validated == null) {
        _setState(
          TranscriptionModelState(
            modelId: model.id,
            status: TranscriptionModelStatus.downloading,
            downloadedBytes: 0,
            totalBytes: model.bytes,
          ),
        );
        await _fail(task, model, TranscriptionModelErrors.invalidMirrorUrl);
        return;
      }
      candidates = <TranscriptionModelSource>[
        TranscriptionModelSource.custom(url: validated),
      ];
    } else {
      candidates = model.sourcesFor(
        preference: downloadSource,
        preferModelScope: preferModelScope,
      );
      if (candidates.isEmpty) {
        _setState(
          TranscriptionModelState(
            modelId: model.id,
            status: TranscriptionModelStatus.downloading,
            downloadedBytes: 0,
            totalBytes: model.bytes,
          ),
        );
        await _fail(task, model, TranscriptionModelErrors.noSource);
        return;
      }
    }

    _setState(
      TranscriptionModelState(
        modelId: model.id,
        status: TranscriptionModelStatus.downloading,
        downloadedBytes: 0,
        totalBytes: model.bytes,
      ),
    );
    if (task.cancelRequested) {
      await _finishCancelled(task, model);
      return;
    }

    try {
      if (!await modelDir.exists()) await modelDir.create(recursive: true);
    } catch (_) {
      await _fail(task, model, TranscriptionModelErrors.ioFailed);
      return;
    }

    final Directory stagingDir;
    try {
      stagingDir = await _stagingRootFor(model.id);
    } catch (_) {
      await _fail(task, model, TranscriptionModelErrors.ioFailed);
      return;
    }
    task.stagingDir = stagingDir;

    final int available;
    try {
      available = await _platformOrInstance.availableDiskBytes(modelDir.path);
    } catch (_) {
      await _fail(task, model, TranscriptionModelErrors.diskCheckFailed);
      return;
    }
    if (task.cancelRequested) {
      await _finishCancelled(task, model);
      return;
    }
    final int stagedBytes = await _stagedBytesFor(model, stagingDir);
    final int remainingBytes = model.bytes - stagedBytes;
    if (available < requiredDiskBytesFor(remainingBytes)) {
      await _fail(task, model, TranscriptionModelErrors.insufficientDiskSpace);
      return;
    }

    try {
      if (!await stagingDir.exists()) {
        await stagingDir.create(recursive: true);
      }
    } catch (_) {
      await _fail(task, model, TranscriptionModelErrors.ioFailed);
      return;
    }
    task.progress.clear();
    for (final file in model.files) {
      task.progress[file.path] = await _stagedFileBytesFor(stagingDir, file);
    }
    if (task.cancelRequested) {
      await _finishCancelled(task, model);
      return;
    }

    final outcome = await _downloadAllFiles(task, model, candidates);
    if (task.cancelRequested) {
      await _finishCancelled(task, model);
      return;
    }
    if (outcome.kind != _OutcomeKind.success || task.failureError != null) {
      if (outcome.kind == _OutcomeKind.cancelled && task.failureError == null) {
        await _finishCancelled(task, model);
        return;
      }
      await _fail(
        task,
        model,
        outcome.failure ??
            task.failureError ??
            TranscriptionModelErrors.networkFailed,
      );
      return;
    }

    _setState(
      TranscriptionModelState(
        modelId: model.id,
        status: TranscriptionModelStatus.verifying,
        downloadedBytes: model.bytes,
        totalBytes: model.bytes,
      ),
    );
    if (task.cancelRequested) {
      await _finishCancelled(task, model);
      return;
    }

    final String? validationError = await _validateModelDirectory(
      task,
      model,
      stagingDir,
    );
    if (task.cancelRequested) {
      await _finishCancelled(task, model);
      return;
    }
    if (validationError != null) {
      await _fail(task, model, validationError);
      return;
    }

    final sourceLabel = _resolvedSourceLabel(task, model, candidates);
    final String? commitError = await _commitStagedModel(
      task,
      model,
      stagingDir,
      manifestFile,
      sourceLabel,
    );
    if (commitError != null) {
      await _fail(task, model, commitError);
      return;
    }

    _setState(
      TranscriptionModelState(
        modelId: model.id,
        status: TranscriptionModelStatus.ready,
        downloadedBytes: model.bytes,
        totalBytes: model.bytes,
      ),
    );
  }

  Future<_DownloadOutcome> _downloadAllFiles(
    _ActiveDownload task,
    TranscriptionModel model,
    List<TranscriptionModelSource> candidates,
  ) async {
    var nextIndex = 0;
    final workerCount = model.files.length < _maxConcurrentFileDownloads
        ? model.files.length
        : _maxConcurrentFileDownloads;

    Future<void> worker() async {
      while (true) {
        if (_taskStopped(task)) return;
        final index = nextIndex++;
        if (index >= model.files.length) return;
        final file = model.files[index];
        _DownloadOutcome outcome;
        try {
          outcome = await _downloadSingleFile(task, model, file, candidates);
        } catch (_) {
          outcome = const _DownloadOutcome(
            kind: _OutcomeKind.failure,
            failure: TranscriptionModelErrors.ioFailed,
          );
        }
        if (_taskStopped(task)) {
          if (task.failureError == null &&
              !task.cancelRequested &&
              outcome.kind == _OutcomeKind.failure) {
            task.failureError =
                outcome.failure ?? TranscriptionModelErrors.ioFailed;
          }
          return;
        }
        if (outcome.kind == _OutcomeKind.cancelled) return;
        if (outcome.kind == _OutcomeKind.failure) {
          if (task.failureError == null && !task.cancelRequested) {
            task.failureError =
                outcome.failure ?? TranscriptionModelErrors.networkFailed;
            task.stopRequested = true;
            _abortTask(task);
          }
          return;
        }
      }
    }

    await Future.wait(<Future<void>>[
      for (var i = 0; i < workerCount; i++) worker(),
    ]);

    if (task.cancelRequested) {
      return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
    }
    if (task.failureError != null) {
      return _DownloadOutcome(
        kind: _OutcomeKind.failure,
        failure: task.failureError,
      );
    }
    return const _DownloadOutcome(kind: _OutcomeKind.success);
  }

  Future<_DownloadOutcome> _downloadSingleFile(
    _ActiveDownload task,
    TranscriptionModel model,
    TranscriptionModelFile file,
    List<TranscriptionModelSource> candidates,
  ) async {
    final File partFile;
    final File stagedFile;
    try {
      partFile = await _stagingPartFileFor(model.id, file.path);
      stagedFile = await _stagingFileFor(model.id, file.path);
    } catch (_) {
      return const _DownloadOutcome(
        kind: _OutcomeKind.failure,
        failure: TranscriptionModelErrors.invalidModel,
      );
    }
    try {
      await partFile.parent.create(recursive: true);
    } catch (_) {
      return const _DownloadOutcome(
        kind: _OutcomeKind.failure,
        failure: TranscriptionModelErrors.ioFailed,
      );
    }
    if (_taskStopped(task)) {
      return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
    }

    var existing = await _partBytesForAttempt(partFile, file.bytes);
    task.progress[file.path] = existing;
    _pushProgress(task, model);

    if (_taskStopped(task)) {
      return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
    }
    try {
      if (await _isRegularFile(stagedFile.path)) {
        final stagedLength = await stagedFile.length();
        var stagedDigestValid = false;
        if (stagedLength == file.bytes) {
          final stagedDigest = await _computeSha256(task, stagedFile);
          if (_taskStopped(task)) {
            return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
          }
          stagedDigestValid =
              stagedDigest != null && stagedDigest == file.sha256;
        }
        if (stagedDigestValid) {
          task.progress[file.path] = file.bytes;
          _pushProgress(task, model);
          return const _DownloadOutcome(kind: _OutcomeKind.success);
        }
        await stagedFile.delete();
      }
    } catch (_) {}

    if (existing == file.bytes) {
      String? digest;
      try {
        digest = await _computeSha256(task, partFile);
      } catch (_) {
        return const _DownloadOutcome(
          kind: _OutcomeKind.failure,
          failure: TranscriptionModelErrors.ioFailed,
        );
      }
      if (_taskStopped(task)) {
        return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
      }
      if (digest != null && digest == file.sha256) {
        try {
          if (await stagedFile.exists()) await stagedFile.delete();
          await partFile.rename(stagedFile.path);
        } catch (_) {
          return const _DownloadOutcome(
            kind: _OutcomeKind.failure,
            failure: TranscriptionModelErrors.ioFailed,
          );
        }
        task.progress[file.path] = file.bytes;
        _pushProgress(task, model);
        return const _DownloadOutcome(kind: _OutcomeKind.success);
      }
      await _deletePartIfExists(partFile);
      existing = 0;
      task.progress[file.path] = 0;
      _pushProgress(task, model);
    }

    if (existing < file.bytes) {
      final outcome = await _downloadFileCandidates(
        task,
        model,
        file,
        candidates,
        partFile,
      );
      if (outcome.kind != _OutcomeKind.success) return outcome;
      if (outcome.sourceKind != null) {
        task.fileSourceKinds[file.path] = outcome.sourceKind!;
      }
    }
    if (_taskStopped(task)) {
      return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
    }

    final int actualLength;
    try {
      actualLength = await partFile.length();
    } catch (_) {
      return const _DownloadOutcome(
        kind: _OutcomeKind.failure,
        failure: TranscriptionModelErrors.ioFailed,
      );
    }
    if (actualLength != file.bytes) {
      await _deletePartIfExists(partFile);
      return const _DownloadOutcome(
        kind: _OutcomeKind.failure,
        failure: TranscriptionModelErrors.sizeMismatch,
      );
    }

    String? digest;
    try {
      digest = await _computeSha256(task, partFile);
    } catch (_) {
      return const _DownloadOutcome(
        kind: _OutcomeKind.failure,
        failure: TranscriptionModelErrors.ioFailed,
      );
    }
    if (_taskStopped(task)) {
      return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
    }
    if (digest == null || digest != file.sha256) {
      await _deletePartIfExists(partFile);
      task.progress[file.path] = 0;
      _pushProgress(task, model);
      return const _DownloadOutcome(
        kind: _OutcomeKind.failure,
        failure: TranscriptionModelErrors.checksumMismatch,
      );
    }

    try {
      if (await stagedFile.exists()) await stagedFile.delete();
      await partFile.rename(stagedFile.path);
    } catch (_) {
      return const _DownloadOutcome(
        kind: _OutcomeKind.failure,
        failure: TranscriptionModelErrors.ioFailed,
      );
    }
    task.progress[file.path] = file.bytes;
    _pushProgress(task, model);
    return const _DownloadOutcome(kind: _OutcomeKind.success);
  }

  Future<_DownloadOutcome> _downloadFileCandidates(
    _ActiveDownload task,
    TranscriptionModel model,
    TranscriptionModelFile file,
    List<TranscriptionModelSource> candidates,
    File partFile,
  ) async {
    var lastFailure = TranscriptionModelErrors.networkFailed;
    for (var attempt = 0; attempt < _maxFileAttempts; attempt++) {
      if (attempt > 0) {
        final delayMs =
            _fileRetryBaseDelay.inMilliseconds * (1 << (attempt - 1));
        if (delayMs > 0) {
          await Future<void>.delayed(Duration(milliseconds: delayMs));
        }
        if (_taskStopped(task)) {
          return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
        }
      }
      var retryable = false;
      var sawProxyUnsupported = false;
      var allNetworkFailures = candidates.isNotEmpty;
      for (final source in candidates) {
        if (_taskStopped(task)) {
          return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
        }
        final Uri? uri = _parseHttpUri(source.urlFor(file.path));
        if (uri == null) {
          lastFailure = TranscriptionModelErrors.invalidSource;
          allNetworkFailures = false;
          continue;
        }
        var existing = await _partBytesForAttempt(partFile, file.bytes);
        task.progress[file.path] = existing;
        _pushProgress(task, model);
        var direct = await _attemptTransfer(
          task,
          model,
          file,
          source,
          uri,
          partFile,
          existingBytes: existing,
        );
        if (direct.kind == _OutcomeKind.cancelled) return direct;
        if (direct.kind == _OutcomeKind.success) return direct;
        var directFailure = direct.failure ?? lastFailure;
        if (_shouldDiscardPartial(directFailure)) {
          await _deletePartIfExists(partFile);
          task.progress[file.path] = 0;
          _pushProgress(task, model);
          if (existing > 0) {
            // A resumed partial triggered a range/length/integrity failure
            // (for example HTTP 416 or Content-Range mismatch): retry once
            // cleanly from byte 0 before failing or moving on.
            existing = 0;
            direct = await _attemptTransfer(
              task,
              model,
              file,
              source,
              uri,
              partFile,
              existingBytes: 0,
            );
            if (direct.kind == _OutcomeKind.cancelled) return direct;
            if (direct.kind == _OutcomeKind.success) return direct;
            directFailure = direct.failure ?? directFailure;
            if (_shouldDiscardPartial(directFailure)) {
              await _deletePartIfExists(partFile);
              task.progress[file.path] = 0;
              _pushProgress(task, model);
            }
          }
        }
        lastFailure = directFailure;
        final isNetworkFailure =
            directFailure == TranscriptionModelErrors.networkFailed;
        if (!isNetworkFailure) {
          allNetworkFailures = false;
          if (_isTransientFailure(direct)) retryable = true;
          continue;
        }

        if (!direct.fatal &&
            (source.kind == TranscriptionModelSourceKind.huggingFace ||
                source.kind == TranscriptionModelSourceKind.modelScope)) {
          final proxy = await _resolveProxyFor(task, uri);
          if (_taskStopped(task)) {
            return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
          }
          if (proxy.unsupported) {
            sawProxyUnsupported = true;
          } else if (proxy.directive != null) {
            var retryExisting = await _partBytesForAttempt(
              partFile,
              file.bytes,
            );
            task.progress[file.path] = retryExisting;
            _pushProgress(task, model);
            var retried = await _attemptTransfer(
              task,
              model,
              file,
              source,
              uri,
              partFile,
              existingBytes: retryExisting,
              proxyDirective: proxy.directive,
            );
            if (retried.kind == _OutcomeKind.cancelled) return retried;
            if (retried.kind == _OutcomeKind.success) return retried;
            var retriedFailure = retried.failure ?? lastFailure;
            if (_shouldDiscardPartial(retriedFailure)) {
              await _deletePartIfExists(partFile);
              task.progress[file.path] = 0;
              _pushProgress(task, model);
              if (retryExisting > 0) {
                retryExisting = 0;
                retried = await _attemptTransfer(
                  task,
                  model,
                  file,
                  source,
                  uri,
                  partFile,
                  existingBytes: 0,
                  proxyDirective: proxy.directive,
                );
                if (retried.kind == _OutcomeKind.cancelled) return retried;
                if (retried.kind == _OutcomeKind.success) return retried;
                retriedFailure = retried.failure ?? retriedFailure;
                if (_shouldDiscardPartial(retriedFailure)) {
                  await _deletePartIfExists(partFile);
                  task.progress[file.path] = 0;
                  _pushProgress(task, model);
                }
              }
            }
            lastFailure = retriedFailure;
            if (retriedFailure != TranscriptionModelErrors.networkFailed) {
              allNetworkFailures = false;
            }
            if (_isTransientFailure(retried)) retryable = true;
          } else {
            if (_isTransientFailure(direct)) retryable = true;
          }
        } else {
          if (_isTransientFailure(direct)) retryable = true;
        }
      }
      if (sawProxyUnsupported && allNetworkFailures) {
        lastFailure = TranscriptionModelErrors.proxyUnsupported;
      }
      if (!retryable) break;
    }
    return _DownloadOutcome(kind: _OutcomeKind.failure, failure: lastFailure);
  }

  bool _isTransientFailure(_DownloadOutcome outcome) {
    if (outcome.fatal) return false;
    final failure = outcome.failure;
    if (failure == TranscriptionModelErrors.networkFailed) return true;
    if (failure == null) return false;
    if (failure.startsWith(TranscriptionModelErrors.httpStatusPrefix)) {
      final code = int.tryParse(
        failure.substring(TranscriptionModelErrors.httpStatusPrefix.length),
      );
      if (code == null) return false;
      return code == 408 || code == 429 || code >= 500;
    }
    return false;
  }

  Future<_DownloadOutcome> _attemptTransfer(
    _ActiveDownload task,
    TranscriptionModel model,
    TranscriptionModelFile file,
    TranscriptionModelSource source,
    Uri uri,
    File partFile, {
    required int existingBytes,
    String? proxyDirective,
  }) async {
    HttpClient? client;
    HttpClientRequest? request;
    RandomAccessFile? handle;
    File? rewriteFile;
    var rewriteCommitted = false;
    try {
      client = _createHttpClient(proxyDirective);
      task.clients.add(client);
      HttpClientResponse? responseOrNull;
      var currentUri = uri;
      var redirectsFollowed = 0;
      while (true) {
        request = await client.getUrl(currentUri);
        task.requests.add(request);
        request.followRedirects = false;
        // Dart's automatic redirect follower drops this header on the next
        // hop; Hugging Face then serves gzip/chunked JSON instead of the
        // pinned bytes. Re-apply identity and Range on every explicit hop.
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        if (existingBytes > 0) {
          request.headers.set(HttpHeaders.rangeHeader, 'bytes=$existingBytes-');
        }
        final candidate = await request.close().timeout(
          _responseHeaderTimeout,
        );
        if (_taskStopped(task)) {
          return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
        }
        if (!_isRedirectStatus(candidate.statusCode)) {
          responseOrNull = candidate;
          break;
        }
        final nextUri = _resolveRedirectUri(
          currentUri,
          candidate.headers.value(HttpHeaders.locationHeader),
        );
        if (nextUri == null || redirectsFollowed >= _maxRedirects) {
          return const _DownloadOutcome(
            kind: _OutcomeKind.failure,
            failure: TranscriptionModelErrors.invalidSource,
            fatal: true,
          );
        }
        try {
          await candidate.drain<void>().timeout(_bodyIdleTimeout);
        } catch (_) {
          if (_taskStopped(task)) {
            return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
          }
          return const _DownloadOutcome(
            kind: _OutcomeKind.failure,
            failure: TranscriptionModelErrors.networkFailed,
          );
        }
        task.requests.remove(request);
        request = null;
        if (_taskStopped(task)) {
          return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
        }
        currentUri = nextUri;
        redirectsFollowed++;
      }
      final response = responseOrNull;
      if (_taskStopped(task)) {
        return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
      }

      final int expectedBodyLength;
      final bool append;
      // ModelScope's CDN may reply HTTP 200 (instead of 206) with a valid
      // Content-Range and remaining Content-Length when Range is sent.
      final bool partialOkWithContentRange =
          existingBytes > 0 &&
          response.statusCode == HttpStatus.ok &&
          _contentRangeMatches(
            response.headers.value(HttpHeaders.contentRangeHeader),
            existingBytes,
            file.bytes,
          );
      if ((existingBytes > 0 &&
              response.statusCode == HttpStatus.partialContent) ||
          partialOkWithContentRange) {
        append = true;
        expectedBodyLength = file.bytes - existingBytes;
      } else if (response.statusCode == HttpStatus.ok) {
        append = false;
        expectedBodyLength = file.bytes;
      } else if (response.statusCode == HttpStatus.partialContent) {
        _closeClient(client);
        return const _DownloadOutcome(
          kind: _OutcomeKind.failure,
          failure: 'http-status-206',
          fatal: true,
        );
      } else {
        final code = response.statusCode;
        _closeClient(client);
        return _DownloadOutcome(
          kind: _OutcomeKind.failure,
          failure: '${TranscriptionModelErrors.httpStatusPrefix}$code',
        );
      }

      final contentEncoding =
          response.headers
              .value(HttpHeaders.contentEncodingHeader)
              ?.trim()
              .toLowerCase() ??
          '';
      final bool gzipEncoded;
      if (append) {
        // A partial response must be the exact remaining identity bytes.
        if (contentEncoding.isNotEmpty && contentEncoding != 'identity') {
          _closeClient(client);
          return const _DownloadOutcome(
            kind: _OutcomeKind.failure,
            failure: TranscriptionModelErrors.contentLengthMismatch,
            fatal: true,
          );
        }
        final contentLength = response.contentLength;
        if (contentLength < 0 || contentLength != expectedBodyLength) {
          _closeClient(client);
          return const _DownloadOutcome(
            kind: _OutcomeKind.failure,
            failure: TranscriptionModelErrors.contentLengthMismatch,
            fatal: true,
          );
        }
        if (!_contentRangeMatches(
          response.headers.value(HttpHeaders.contentRangeHeader),
          existingBytes,
          file.bytes,
        )) {
          _closeClient(client);
          return const _DownloadOutcome(
            kind: _OutcomeKind.failure,
            failure: TranscriptionModelErrors.contentLengthMismatch,
            fatal: true,
          );
        }
        gzipEncoded = false;
      } else if (contentEncoding.isEmpty || contentEncoding == 'identity') {
        final contentLength = response.contentLength;
        if (contentLength >= 0 && contentLength != expectedBodyLength) {
          _closeClient(client);
          return const _DownloadOutcome(
            kind: _OutcomeKind.failure,
            failure: TranscriptionModelErrors.contentLengthMismatch,
            fatal: true,
          );
        }
        // A negative length is a chunked response; the byte bound and exact
        // total below still enforce the pinned size.
        gzipEncoded = false;
      } else if (contentEncoding == 'gzip') {
        // A compressed length describes the wire payload, not the pinned
        // uncompressed size; decode with the exact uncompressed bound below.
        gzipEncoded = true;
      } else {
        _closeClient(client);
        return const _DownloadOutcome(
          kind: _OutcomeKind.failure,
          failure: TranscriptionModelErrors.contentLengthMismatch,
          fatal: true,
        );
      }
      if (_taskStopped(task)) {
        return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
      }

      final File targetFile;
      if (!append && existingBytes > 0) {
        // A 200 response rewrites the partial file. Write into a sibling
        // scratch file so a cancellation racing the open/write never
        // truncates the resumable .part file.
        rewriteFile = File('${partFile.path}.rewrite');
        try {
          if (await rewriteFile.exists()) await rewriteFile.delete();
        } catch (_) {}
        targetFile = rewriteFile;
      } else {
        targetFile = partFile;
      }
      final opened = await targetFile.open(
        mode: append ? FileMode.append : FileMode.write,
      );
      handle = opened;
      task.partHandles.add(opened);
      if (_taskStopped(task)) {
        return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
      }
      if (!append && existingBytes > 0) {
        task.progress[file.path] = 0;
        _pushProgress(task, model, forceNotify: true);
      }

      final Stream<List<int>> bodyStream = gzipEncoded
          ? response.timeout(_bodyIdleTimeout).transform(gzip.decoder)
          : response.timeout(_bodyIdleTimeout);
      var received = 0;
      var totalWritten = append ? existingBytes : 0;
      try {
        await for (final chunk in bodyStream) {
          if (_taskStopped(task)) {
            return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
          }
          if (chunk.isEmpty) continue;
          if (received + chunk.length > expectedBodyLength) {
            return const _DownloadOutcome(
              kind: _OutcomeKind.failure,
              failure: TranscriptionModelErrors.sizeMismatch,
              fatal: true,
            );
          }
          await opened.writeFrom(chunk);
          received += chunk.length;
          totalWritten += chunk.length;
          task.progress[file.path] = totalWritten;
          _pushProgress(task, model);
        }
      } on FormatException {
        if (_taskStopped(task)) {
          return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
        }
        return const _DownloadOutcome(
          kind: _OutcomeKind.failure,
          failure: TranscriptionModelErrors.networkFailed,
        );
      }
      await opened.flush();
      await _closeHandle(task, opened);
      handle = null;
      if (_taskStopped(task)) {
        return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
      }
      if (received != expectedBodyLength) {
        return const _DownloadOutcome(
          kind: _OutcomeKind.failure,
          failure: TranscriptionModelErrors.sizeMismatch,
          fatal: true,
        );
      }
      final scratch = rewriteFile;
      if (scratch != null) {
        try {
          await scratch.rename(partFile.path);
          rewriteCommitted = true;
        } on FileSystemException {
          return const _DownloadOutcome(
            kind: _OutcomeKind.failure,
            failure: TranscriptionModelErrors.ioFailed,
            fatal: true,
          );
        }
      }
      return _DownloadOutcome(
        kind: _OutcomeKind.success,
        sourceUrl: source.urlFor(file.path),
        sourceKind: source.kind,
      );
    } on FileSystemException {
      if (_taskStopped(task)) {
        return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
      }
      return const _DownloadOutcome(
        kind: _OutcomeKind.failure,
        failure: TranscriptionModelErrors.ioFailed,
        fatal: true,
      );
    } catch (_) {
      if (_taskStopped(task)) {
        return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
      }
      return const _DownloadOutcome(
        kind: _OutcomeKind.failure,
        failure: TranscriptionModelErrors.networkFailed,
      );
    } finally {
      if (handle != null) {
        await _closeHandle(task, handle);
      }
      final scratch = rewriteFile;
      if (scratch != null && !rewriteCommitted) {
        try {
          if (await scratch.exists()) await scratch.delete();
        } catch (_) {}
      }
      if (request != null) task.requests.remove(request);
      _closeClient(client);
      if (client != null) task.clients.remove(client);
    }
  }

  bool _isRedirectStatus(int statusCode) =>
      statusCode == HttpStatus.movedPermanently ||
      statusCode == HttpStatus.found ||
      statusCode == HttpStatus.seeOther ||
      statusCode == HttpStatus.temporaryRedirect ||
      statusCode == HttpStatus.permanentRedirect;

  Uri? _resolveRedirectUri(Uri current, String? rawLocation) {
    if (rawLocation == null) return null;
    final trimmed = rawLocation.trim();
    if (trimmed.isEmpty) return null;
    final Uri parsed;
    try {
      parsed = Uri.parse(trimmed);
    } catch (_) {
      return null;
    }
    final Uri resolved;
    try {
      resolved = current.resolveUri(parsed);
    } catch (_) {
      return null;
    }
    final currentScheme = current.scheme.toLowerCase();
    final nextScheme = resolved.scheme.toLowerCase();
    if (nextScheme != 'http' && nextScheme != 'https') return null;
    if (!resolved.hasAuthority || resolved.host.isEmpty) return null;
    if (resolved.userInfo.isNotEmpty) return null;
    if (currentScheme == 'https' && nextScheme == 'http') return null;
    return resolved;
  }

  bool _contentRangeMatches(String? header, int offset, int totalBytes) {
    if (header == null) return false;
    final match = RegExp(r'^bytes (\d+)-(\d+)/(\d+|\*)$')
        .firstMatch(header.trim());
    if (match == null) return false;
    final start = int.tryParse(match.group(1)!);
    final end = int.tryParse(match.group(2)!);
    final totalRaw = match.group(3)!;
    final total = totalRaw == '*' ? null : int.tryParse(totalRaw);
    if (start != offset) return false;
    if (end == null || end != totalBytes - 1) return false;
    if (total != null && total != totalBytes) return false;
    return true;
  }

  HttpClient _createHttpClient(String? proxyDirective) {
    final factory = _httpClientFactory;
    final client = factory != null ? factory() : HttpClient();
    client.findProxy = (_) => proxyDirective ?? 'DIRECT';
    client.autoUncompress = false;
    client.connectionTimeout = const Duration(seconds: 15);
    return client;
  }

  Future<_ProxyDecision> _resolveProxyFor(_ActiveDownload task, Uri uri) async {
    final Map<String, Object?> settings;
    try {
      settings = await _platformOrInstance.systemProxySettings();
    } catch (_) {
      return const _ProxyDecision.none();
    }
    if (_taskStopped(task)) return const _ProxyDecision.none();
    if (settings.isEmpty) return const _ProxyDecision.none();
    final directive = _proxyDirectiveForUri(uri, settings);
    if (directive != null) return _ProxyDecision.proxy(directive);
    // SOCKS-only settings and the native PAC-only marker (`proxyAutoConfig`)
    // have no HTTP/HTTPS endpoint; both report the generic unsupported-proxy
    // hint without retrying.
    return const _ProxyDecision.unsupported();
  }

  String? _proxyDirectiveForUri(Uri uri, Map<String, Object?> settings) {
    String? build(String hostKey, String portKey) {
      final host = settings[hostKey];
      final port = settings[portKey];
      if (host is! String || port is! int) return null;
      final trimmed = host.trim();
      if (trimmed.isEmpty) return null;
      if (!RegExp(r'^[A-Za-z0-9._:\-\[\]]+$').hasMatch(trimmed)) return null;
      if (port <= 0 || port > 65535) return null;
      final formattedHost = trimmed.contains(':') && !trimmed.startsWith('[')
          ? '[$trimmed]'
          : trimmed;
      return 'PROXY $formattedHost:$port';
    }

    if (uri.scheme == 'https') {
      return build('httpsProxy', 'httpsPort') ?? build('httpProxy', 'httpPort');
    }
    return build('httpProxy', 'httpPort');
  }

  Future<String?> _computeSha256(_ActiveDownload task, File file) async {
    final digest = SHA256Digest();
    await for (final chunk in file.openRead()) {
      if (_taskStopped(task)) return null;
      final bytes = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
      digest.update(bytes, 0, bytes.length);
    }
    if (_taskStopped(task)) return null;
    final output = Uint8List(32);
    digest.doFinal(output, 0);
    final buffer = StringBuffer();
    for (final byte in output) {
      buffer.write(byte.toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  Future<void> _finishCancelled(
    _ActiveDownload task,
    TranscriptionModel model,
  ) async {
    await _cleanupTask(task);
    final stagedBytes = await _stagedBytesFor(
      model,
      await _stagingRootFor(model.id),
    );
    _setState(
      TranscriptionModelState(
        modelId: model.id,
        status: TranscriptionModelStatus.notDownloaded,
        downloadedBytes: stagedBytes,
        totalBytes: model.bytes,
      ),
    );
  }

  bool _shouldDiscardPartial(String error) =>
      error == TranscriptionModelErrors.sizeMismatch ||
      error == TranscriptionModelErrors.checksumMismatch ||
      error == TranscriptionModelErrors.contentLengthMismatch ||
      error == '${TranscriptionModelErrors.httpStatusPrefix}206' ||
      error == '${TranscriptionModelErrors.httpStatusPrefix}416';

  // A single-file integrity mismatch deletes only that file's `.part` in
  // `_downloadFileCandidates` / `_downloadSingleFile`; verified sibling staged
  // files stay on disk so the next download can resume. Structural failures
  // invalidate the whole staged directory.
  bool _shouldDiscardStagingOnFailure(String error) =>
      error == TranscriptionModelErrors.invalidModel ||
      error == TranscriptionModelErrors.invalidModelDir ||
      error == TranscriptionModelErrors.missingFile ||
      error == TranscriptionModelErrors.manifestWriteFailed;

  Future<void> _fail(
    _ActiveDownload task,
    TranscriptionModel model,
    String error,
  ) async {
    final discardStaging = _shouldDiscardStagingOnFailure(error);
    await _cleanupTask(task, discardStaging: discardStaging);
    final stagedBytes = discardStaging
        ? 0
        : await _stagedBytesFor(model, await _stagingRootFor(model.id));
    _setState(
      TranscriptionModelState(
        modelId: model.id,
        status: TranscriptionModelStatus.failed,
        downloadedBytes: stagedBytes,
        totalBytes: model.bytes,
        error: error,
      ),
    );
  }

  Future<void> _cleanupTask(
    _ActiveDownload task, {
    bool discardStaging = false,
  }) async {
    await _closeTaskHandles(task);
    final stagingDir = task.stagingDir;
    if (stagingDir == null) return;
    if (discardStaging) {
      task.stagingDir = null;
      try {
        if (await stagingDir.exists()) {
          await stagingDir.delete(recursive: true);
        }
      } catch (_) {}
      return;
    }
    await _cleanupEmptyDirectory(stagingDir);
  }

  Future<void> _closeTaskHandles(_ActiveDownload task) async {
    final handles = task.partHandles.toList(growable: false);
    task.partHandles.clear();
    for (final handle in handles) {
      try {
        await handle.close();
      } catch (_) {}
    }
  }

  Future<void> _closeHandle(
    _ActiveDownload task,
    RandomAccessFile handle,
  ) async {
    task.partHandles.remove(handle);
    try {
      await handle.close();
    } catch (_) {}
  }

  void _abortTask(_ActiveDownload task) {
    for (final request in task.requests.toList(growable: false)) {
      try {
        request.abort();
      } catch (_) {}
    }
    for (final client in task.clients.toList(growable: false)) {
      _closeClient(client);
    }
  }

  void _closeClient(HttpClient? client) {
    if (client == null) return;
    try {
      client.close(force: true);
    } catch (_) {}
  }

  Future<void> _deletePartIfExists(File partFile) async {
    try {
      if (await partFile.exists()) await partFile.delete();
    } catch (_) {}
  }

  Future<void> _deleteFileIfExists(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  Future<void> _deleteDirectoryIfExists(Directory dir) async {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  Future<void> _cleanupEmptyDirectory(Directory dir) async {
    try {
      if (!await dir.exists()) return;
      final entries = await dir.list(followLinks: false).toList();
      if (entries.isEmpty) await dir.delete();
    } catch (_) {}
  }

  Future<int> _partBytesForAttempt(File partFile, int totalBytes) async {
    try {
      if (!await _isRegularFile(partFile.path)) {
        if (await FileSystemEntity.type(partFile.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          await _deletePartIfExists(partFile);
        }
        return 0;
      }
      final length = await partFile.length();
      if (length <= 0) {
        await _deletePartIfExists(partFile);
        return 0;
      }
      if (length <= totalBytes) return length;
      await _deletePartIfExists(partFile);
      return 0;
    } catch (_) {
      return 0;
    }
  }

  Future<int> _stagedFileBytesFor(
    Directory stagingDir,
    TranscriptionModelFile file,
  ) async {
    try {
      final staged = File(
        p.joinAll(<String>[stagingDir.path, ...file.path.split('/')]),
      );
      if (await _isRegularFile(staged.path)) {
        final length = await staged.length();
        if (length > 0 && length <= file.bytes) return length;
      }
      final part = File('${staged.path}$_partSuffix');
      if (await _isRegularFile(part.path)) {
        final length = await part.length();
        if (length > 0 && length <= file.bytes) return length;
      }
    } catch (_) {}
    return 0;
  }

  Future<int> _stagedBytesFor(
    TranscriptionModel model,
    Directory stagingDir,
  ) async {
    try {
      if (!await stagingDir.exists()) return 0;
    } catch (_) {
      return 0;
    }
    var total = 0;
    for (final file in model.files) {
      total += await _stagedFileBytesFor(stagingDir, file);
    }
    if (total > model.bytes) return model.bytes;
    return total;
  }

  void _pushProgress(
    _ActiveDownload task,
    TranscriptionModel model, {
    bool forceNotify = false,
  }) {
    var downloaded = 0;
    for (final value in task.progress.values) {
      if (value > 0) downloaded += value;
    }
    if (downloaded > model.bytes) downloaded = model.bytes;
    _states[model.id] = TranscriptionModelState(
      modelId: model.id,
      status: TranscriptionModelStatus.downloading,
      downloadedBytes: downloaded,
      totalBytes: model.bytes,
    );
    if (_disposed) return;
    final elapsed = task.progressClock.elapsed;
    final last = task.lastProgressNotify;
    if (!forceNotify &&
        last != null &&
        elapsed - last < _progressNotifyInterval) {
      return;
    }
    task.lastProgressNotify = elapsed;
    notifyListeners();
  }

  void _setState(TranscriptionModelState state) {
    _states[state.modelId] = state;
    if (!_disposed) notifyListeners();
  }

  bool _taskStopped(_ActiveDownload task) =>
      task.cancelRequested || task.stopRequested;

  // ── Structural validation ───────────────────────────────────────────

  Future<String?> _validateModelDirectory(
    _ActiveDownload task,
    TranscriptionModel model,
    Directory dir,
  ) async {
    try {
      final dirType = await FileSystemEntity.type(dir.path, followLinks: false);
      if (dirType != FileSystemEntityType.directory) {
        return TranscriptionModelErrors.invalidModelDir;
      }
      final String configPath = _joinSafe(dir.path, _manifestConfigPath);
      if (!await _isRegularFile(configPath)) {
        return TranscriptionModelErrors.invalidModelDir;
      }
      final Object? decoded;
      try {
        decoded = jsonDecode(await File(configPath).readAsString());
      } catch (_) {
        return TranscriptionModelErrors.invalidModelDir;
      }
      if (decoded is! Map) {
        return TranscriptionModelErrors.invalidModelDir;
      }
      final modelTypeRaw = decoded['model_type'];
      if (modelTypeRaw is! String) {
        return TranscriptionModelErrors.invalidModelDir;
      }
      final modelType = modelTypeRaw.trim().toLowerCase();
      if (!_allowedModelTypes.contains(modelType)) {
        return TranscriptionModelErrors.invalidModelDir;
      }
      if (_allowedModelTypes.contains(model.family) &&
          model.family != modelType) {
        return TranscriptionModelErrors.invalidModelDir;
      }

      final String indexPath = _joinSafe(dir.path, _modelIndexName);
      if (await _isRegularFile(indexPath)) {
        final Object? indexDecoded;
        try {
          indexDecoded = jsonDecode(await File(indexPath).readAsString());
        } catch (_) {
          return TranscriptionModelErrors.invalidModelDir;
        }
        if (indexDecoded is! Map) {
          return TranscriptionModelErrors.invalidModelDir;
        }
        final weightMap = indexDecoded['weight_map'];
        if (weightMap is! Map || weightMap.isEmpty) {
          return TranscriptionModelErrors.invalidModelDir;
        }
        final shards = <String>{};
        for (final value in weightMap.values) {
          if (value is! String || value.isEmpty) {
            return TranscriptionModelErrors.invalidModelDir;
          }
          if (!AppPaths.isSafeTranscriptionModelRelativePath(value)) {
            return TranscriptionModelErrors.invalidModelDir;
          }
          shards.add(value);
        }
        for (final shard in shards) {
          if (!await _isRegularFile(_joinSafe(dir.path, shard))) {
            return TranscriptionModelErrors.missingFile;
          }
        }
      } else if (!await _isRegularFile(
        _joinSafe(dir.path, _modelWeightsName),
      )) {
        return TranscriptionModelErrors.missingFile;
      }

      final required = _requiredFilesByFamily[modelType];
      if (required != null) {
        for (final relativePath in required) {
          if (!await _isRegularFile(_joinSafe(dir.path, relativePath))) {
            return TranscriptionModelErrors.missingFile;
          }
        }
      }
      // Derived files (for example a loader-generated tokenizer.json) may
      // appear inside `model/` after commit; they are not part of the pin,
      // are skipped by directory checks and are removed with `model/`.
      if (_taskStopped(task)) return null;
      return null;
    } catch (_) {
      return TranscriptionModelErrors.invalidModelDir;
    }
  }

  String _joinSafe(String base, String relativePath) {
    AppPaths.validateTranscriptionModelRelativePath(relativePath);
    return p.joinAll(<String>[base, ...relativePath.split('/')]);
  }

  Future<bool> _isRegularFile(String path) async {
    try {
      final type = await FileSystemEntity.type(path, followLinks: false);
      return type == FileSystemEntityType.file;
    } catch (_) {
      return false;
    }
  }

  // ── Atomic commit / rollback ────────────────────────────────────────

  Future<String?> _commitStagedModel(
    _ActiveDownload task,
    TranscriptionModel model,
    Directory stagingDir,
    File manifestFile,
    String sourceLabel,
  ) async {
    final timestamp = _now?.call() ?? DateTime.now();
    final manifest = <String, Object?>{
      'schema': _manifestSchema,
      'modelId': model.id,
      'catalogVersion': TranscriptionModelCatalog.catalogVersion,
      'repo': model.repo,
      'revision': model.revision,
      'license': model.license,
      'source': sourceLabel,
      'downloadedAt': timestamp.toUtc().toIso8601String(),
      'fileCount': model.files.length,
      'bytes': model.bytes,
      'files': <Map<String, Object?>>[
        for (final file in model.files)
          <String, Object?>{
            'path': file.path,
            'bytes': file.bytes,
            'sha256': file.sha256,
          },
      ],
      'entry': <String, Object?>{
        'family': model.family,
        'config': _manifestConfigPath,
      },
    };

    final tempManifest = File('${manifestFile.path}.tmp');
    try {
      if (!await manifestFile.parent.exists()) {
        await manifestFile.parent.create(recursive: true);
      }
      if (await tempManifest.exists()) await tempManifest.delete();
      final encoded = jsonEncode(manifest);
      await tempManifest.writeAsString(encoded, flush: true);
      final verified = await _readManifestMap(tempManifest);
      if (verified == null || !_manifestMatches(model, verified)) {
        await _deleteFileIfExists(tempManifest);
        return TranscriptionModelErrors.manifestWriteFailed;
      }
    } catch (_) {
      await _deleteFileIfExists(tempManifest);
      return TranscriptionModelErrors.manifestWriteFailed;
    }

    final Directory modelDir;
    try {
      modelDir = await _readyDirectoryFor(model.id);
    } catch (_) {
      await _deleteFileIfExists(tempManifest);
      return TranscriptionModelErrors.ioFailed;
    }

    Directory? oldModelTrash;
    final modelDirType = await FileSystemEntity.type(
      modelDir.path,
      followLinks: false,
    );
    if (modelDirType == FileSystemEntityType.directory) {
      try {
        final stamp = await _uniqueTrashStamp(model.id);
        final trashDir = await _trashDirectoryFor(model.id, stamp);
        await trashDir.parent.create(recursive: true);
        await modelDir.rename(trashDir.path);
        oldModelTrash = trashDir;
      } catch (_) {
        await _deleteFileIfExists(tempManifest);
        return TranscriptionModelErrors.ioFailed;
      }
    } else if (modelDirType != FileSystemEntityType.notFound) {
      try {
        if (modelDirType == FileSystemEntityType.link) {
          await Link(modelDir.path).delete();
        } else {
          await File(modelDir.path).delete();
        }
      } catch (_) {
        await _deleteFileIfExists(tempManifest);
        return TranscriptionModelErrors.ioFailed;
      }
    }

    try {
      await stagingDir.rename(modelDir.path);
    } catch (_) {
      if (oldModelTrash != null) {
        try {
          await oldModelTrash.rename(modelDir.path);
        } catch (_) {}
      }
      await _deleteFileIfExists(tempManifest);
      return TranscriptionModelErrors.ioFailed;
    }

    try {
      await tempManifest.rename(manifestFile.path);
    } catch (_) {
      try {
        if (await modelDir.exists()) await modelDir.delete(recursive: true);
      } catch (_) {}
      if (oldModelTrash != null) {
        try {
          await oldModelTrash.rename(modelDir.path);
        } catch (_) {}
      }
      await _deleteFileIfExists(tempManifest);
      await _cleanupTrashParents(model.id);
      return TranscriptionModelErrors.manifestWriteFailed;
    }

    if (oldModelTrash != null) {
      try {
        if (await oldModelTrash.exists()) {
          await oldModelTrash.delete(recursive: true);
        }
      } catch (_) {}
      await _cleanupTrashParents(model.id);
    }
    await _cleanupEmptyDirectory(stagingDir.parent);
    if (_taskStopped(task)) {
      // The commit already succeeded atomically; keep the new model and
      // manifest consistent rather than rolling back a completed swap.
    }
    return null;
  }

  Future<String> _uniqueTrashStamp(String modelId) async {
    final now = _now?.call() ?? DateTime.now();
    final base = now.toUtc().millisecondsSinceEpoch.toString();
    var stamp = base;
    var suffix = 0;
    while (await (await _trashDirectoryFor(modelId, stamp)).exists()) {
      suffix++;
      stamp = '$base-$suffix';
    }
    return stamp;
  }

  Future<void> _cleanupTrashParents(String modelId) async {
    try {
      await _cleanupEmptyDirectory(await _trashRootFor(modelId));
    } catch (_) {}
  }

  // ── Legacy migration / cleanup ──────────────────────────────────────

  Future<void> _migrateAndCleanup() async {
    final Directory modelsRoot;
    try {
      modelsRoot = await _modelsRootDirectory();
    } catch (_) {
      return;
    }
    if (!await modelsRoot.exists()) return;
    final Directory rootTrash;
    try {
      rootTrash = await _rootTrashDirectory();
    } catch (_) {
      return;
    }
    await _deleteDirectoryIfExists(rootTrash);
    List<FileSystemEntity> entries;
    try {
      entries = await modelsRoot.list(followLinks: false).toList();
    } catch (_) {
      return;
    }
    for (final entity in entries) {
      if (p.equals(entity.path, rootTrash.path)) continue;
      if (entity is! Directory) {
        if (entity is File && p.basename(entity.path).endsWith(_partSuffix)) {
          try {
            await entity.delete();
          } catch (_) {}
        }
        continue;
      }
      final modelId = p.basename(entity.path);
      try {
        await AppPaths.transcriptionModelDirectory(modelId);
      } catch (_) {
        continue;
      }
      if (_active.containsKey(modelId)) continue;
      await _cleanupModelDirectory(modelId, entity);
    }
    await _deleteDirectoryIfExists(rootTrash);
  }

  Future<void> _cleanupModelDirectory(String modelId, Directory entity) async {
    final File manifestFile;
    final Directory modelDir;
    try {
      manifestFile = await _manifestFileForId(modelId);
      modelDir = await _readyDirectoryFor(modelId);
    } catch (_) {
      return;
    }
    final manifest = await _readManifestMap(manifestFile);
    if (manifest != null) {
      final schema = manifest['schema'];
      final version = manifest['catalogVersion'];
      if (schema != _manifestSchema ||
          version != TranscriptionModelCatalog.catalogVersion) {
        await _trashLegacyModelDirectory(modelId, entity);
        return;
      }
      final model =
          _knownModels[modelId] ?? TranscriptionModelCatalog.byId(modelId);
      if (model == null) {
        // Retired catalog model (for example `whisper-large-v3-turbo-asr-8bit`
        // after upgrading from v1.6.0 to v1.7.0): reclaim its disk space.
        await _trashLegacyModelDirectory(modelId, entity);
        return;
      }
      // A crash between moving the old model into `.trash/` and moving the
      // new staging directory into `model/` leaves `model/` missing while the
      // last good model still sits in `.trash/`. Recover it before cleanup
      // deletes trash residuals.
      await _recoverTrashIfModelMissing(modelId, modelDir);
      var ready = false;
      if (_manifestMatches(model, manifest)) {
        ready = await readyDirectory(model) != null;
      }
      await _cleanInternalResiduals(
        modelId,
        entity,
        manifestFile,
        cleanStaging: ready,
        cleanTrash: true,
      );
      return;
    }
    final modelDirType = await FileSystemEntity.type(
      modelDir.path,
      followLinks: false,
    );
    if (modelDirType == FileSystemEntityType.notFound) {
      final stagingRoot = await _stagingRootFor(modelId);
      var stagingHasEntries = false;
      try {
        if (await stagingRoot.exists()) {
          stagingHasEntries =
              (await stagingRoot.list(followLinks: false).toList()).isNotEmpty;
        }
      } catch (_) {
        stagingHasEntries = false;
      }
      if (stagingHasEntries) {
        // A first download interrupted before a manifest was written keeps
        // its deterministic staging directory for cross-run resume.
        await _cleanInternalResiduals(
          modelId,
          entity,
          manifestFile,
          cleanStaging: false,
          cleanTrash: true,
        );
        return;
      }
      var hasEntries = false;
      try {
        hasEntries =
            (await entity.list(followLinks: false).toList()).isNotEmpty;
      } catch (_) {
        hasEntries = false;
      }
      if (hasEntries) {
        await _trashLegacyModelDirectory(modelId, entity);
      }
      return;
    }
    // A model directory without a readable manifest is left intact (it is
    // not ready and may be a tampered manifest); remove only transient junk.
    // Keep any deterministic staging tree so a failed attempt can resume.
    await _cleanInternalResiduals(
      modelId,
      entity,
      manifestFile,
      cleanStaging: false,
      cleanTrash: true,
    );
  }

  Future<void> _recoverTrashIfModelMissing(
    String modelId,
    Directory modelDir,
  ) async {
    try {
      final modelDirType = await FileSystemEntity.type(
        modelDir.path,
        followLinks: false,
      );
      if (modelDirType != FileSystemEntityType.notFound) return;
      final trashRoot = await _trashRootFor(modelId);
      final rootType = await FileSystemEntity.type(
        trashRoot.path,
        followLinks: false,
      );
      if (rootType != FileSystemEntityType.directory) return;
      final entries = await trashRoot.list(followLinks: false).toList();
      final directories = entries.whereType<Directory>().toList(growable: false)
        ..sort((a, b) => a.path.compareTo(b.path));
      if (directories.isEmpty) return;
      await directories.last.rename(modelDir.path);
    } catch (_) {}
  }

  Future<void> _cleanInternalResiduals(
    String modelId,
    Directory entity,
    File manifestFile, {
    required bool cleanStaging,
    bool cleanTrash = true,
  }) async {
    if (cleanStaging) {
      try {
        await _deleteDirectoryIfExists(await _stagingRootFor(modelId));
      } catch (_) {}
    }
    if (cleanTrash) {
      try {
        await _deleteDirectoryIfExists(await _trashRootFor(modelId));
      } catch (_) {}
    }
    try {
      final children = await entity.list(followLinks: false).toList();
      for (final child in children) {
        if (child is File) {
          if (p.equals(child.path, manifestFile.path)) continue;
          try {
            await child.delete();
          } catch (_) {}
        } else if (child is Link) {
          try {
            await child.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
    try {
      final modelDir = await _readyDirectoryFor(modelId);
      final type = await FileSystemEntity.type(
        modelDir.path,
        followLinks: false,
      );
      if (type == FileSystemEntityType.directory) {
        final nested = await modelDir
            .list(recursive: true, followLinks: false)
            .toList();
        for (final child in nested) {
          if (child is File && child.path.endsWith(_partSuffix)) {
            try {
              await child.delete();
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
  }

  Future<void> _trashLegacyModelDirectory(
    String modelId,
    Directory entity,
  ) async {
    try {
      final now = _now?.call() ?? DateTime.now();
      final stampBase = now.toUtc().microsecondsSinceEpoch;
      var entryName = '$modelId-$stampBase';
      var suffix = 0;
      Directory entry;
      while (true) {
        entry = await _rootTrashEntryDirectory(entryName);
        if (!await entry.exists()) break;
        suffix++;
        entryName = '$modelId-$stampBase-$suffix';
      }
      await entry.parent.create(recursive: true);
      await entity.rename(entry.path);
      await _deleteDirectoryIfExists(entry);
      await _cleanupEmptyDirectory(entry.parent);
    } catch (_) {
      try {
        if (await entity.exists()) await entity.delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<void> _cleanupRootTrash() async {
    try {
      await _deleteDirectoryIfExists(await _rootTrashDirectory());
    } catch (_) {}
  }

  // ── Paths (all resolved/validated by AppPaths) ──────────────────────

  String? _rebaseUnder(
    Directory root,
    String canonicalPath,
    String canonicalBase,
  ) {
    final relative = p.relative(canonicalPath, from: canonicalBase);
    if (relative.isEmpty ||
        relative == '.' ||
        relative.startsWith('..') ||
        p.isAbsolute(relative)) {
      return null;
    }
    return p.join(root.path, relative);
  }

  Future<String> _rebasePath(String canonicalPath) async {
    final override = _rootOverride;
    if (override == null) return canonicalPath;
    final base = await AppPaths.transcriptionModelsDirectory();
    final rebased = _rebaseUnder(override, canonicalPath, base.path);
    if (rebased == null) throw ArgumentError('invalid model path');
    return rebased;
  }

  Future<Directory> _modelsRootDirectory() async {
    final override = _rootOverride;
    if (override != null) return override;
    return AppPaths.transcriptionModelsDirectory();
  }

  Future<File> _manifestFileForId(String modelId) async {
    final canonical = await AppPaths.transcriptionModelManifestFile(modelId);
    return File(await _rebasePath(canonical.path));
  }

  Future<Directory> _directoryForId(String modelId) async {
    final canonical = await AppPaths.transcriptionModelDirectory(modelId);
    return Directory(await _rebasePath(canonical.path));
  }

  Future<Directory> _readyDirectoryFor(String modelId) async {
    final canonical = await AppPaths.transcriptionModelReadyDirectory(modelId);
    return Directory(await _rebasePath(canonical.path));
  }

  Future<File> _contentFileFor(String modelId, String relativePath) async {
    final canonical = await AppPaths.transcriptionModelContentFile(
      modelId,
      relativePath,
    );
    return File(await _rebasePath(canonical.path));
  }

  Future<Directory> _stagingRootFor(String modelId) async {
    final canonical = await AppPaths.transcriptionModelStagingRootDirectory(
      modelId,
    );
    return Directory(await _rebasePath(canonical.path));
  }

  Future<File> _stagingFileFor(String modelId, String relativePath) async {
    final root = await _stagingRootFor(modelId);
    AppPaths.validateTranscriptionModelRelativePath(relativePath);
    return File(p.joinAll(<String>[root.path, ...relativePath.split('/')]));
  }

  Future<File> _stagingPartFileFor(String modelId, String relativePath) async {
    final staged = await _stagingFileFor(modelId, relativePath);
    return File('${staged.path}$_partSuffix');
  }

  Future<Directory> _trashRootFor(String modelId) async {
    final canonical = await AppPaths.transcriptionModelTrashRootDirectory(
      modelId,
    );
    return Directory(await _rebasePath(canonical.path));
  }

  Future<Directory> _trashDirectoryFor(String modelId, String stamp) async {
    final canonical = await AppPaths.transcriptionModelTrashDirectory(
      modelId,
      stamp,
    );
    return Directory(await _rebasePath(canonical.path));
  }

  Future<Directory> _rootTrashDirectory() async {
    final canonical = await AppPaths.transcriptionModelsTrashDirectory();
    return Directory(await _rebasePath(canonical.path));
  }

  Future<Directory> _rootTrashEntryDirectory(String entryName) async {
    final canonical = await AppPaths.transcriptionModelsTrashEntryDirectory(
      entryName,
    );
    return Directory(await _rebasePath(canonical.path));
  }

  // ── Manifest helpers ────────────────────────────────────────────────

  Future<Map<String, Object?>?> _readManifestMap(File file) async {
    try {
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type != FileSystemEntityType.file) return null;
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final result = <String, Object?>{};
      for (final entry in decoded.entries) {
        if (entry.key is! String) return null;
        result[entry.key as String] = entry.value;
      }
      return result;
    } catch (_) {
      return null;
    }
  }

  bool _modelFilesAreValid(TranscriptionModel model) {
    if (model.id.isEmpty) return false;
    if (model.repo.trim().isEmpty || model.revision.trim().isEmpty) {
      return false;
    }
    if (model.files.isEmpty) return false;
    final seen = <String>{};
    var total = 0;
    for (final file in model.files) {
      if (!AppPaths.isSafeTranscriptionModelRelativePath(file.path)) {
        return false;
      }
      if (!seen.add(file.path)) return false;
      if (file.bytes <= 0) return false;
      if (!_sha256Pattern.hasMatch(file.sha256)) return false;
      total += file.bytes;
    }
    return model.bytes == total;
  }

  bool _manifestMatches(
    TranscriptionModel model,
    Map<String, Object?> manifest,
  ) {
    if (manifest['schema'] != _manifestSchema) return false;
    final catalogVersion = manifest['catalogVersion'];
    if (catalogVersion != '2' ||
        catalogVersion != TranscriptionModelCatalog.catalogVersion) {
      return false;
    }
    if (manifest['modelId'] != model.id) return false;
    if (manifest['repo'] != model.repo) return false;
    if (manifest['revision'] != model.revision) return false;
    if (manifest['license'] != model.license) return false;
    final source = manifest['source'];
    if (source is! String || !_allowedSourceLabels.contains(source)) {
      return false;
    }
    final downloadedAt = manifest['downloadedAt'];
    if (downloadedAt is! String || downloadedAt.isEmpty) return false;
    if (manifest['fileCount'] != model.files.length) return false;
    if (manifest['bytes'] != model.bytes) return false;
    final files = manifest['files'];
    if (files is! List || files.length != model.files.length) return false;
    for (var i = 0; i < files.length; i++) {
      final raw = files[i];
      if (raw is! Map) return false;
      final file = model.files[i];
      if (raw['path'] != file.path ||
          raw['bytes'] != file.bytes ||
          raw['sha256'] != file.sha256) {
        return false;
      }
      if (!AppPaths.isSafeTranscriptionModelRelativePath(file.path)) {
        return false;
      }
    }
    final entry = manifest['entry'];
    if (entry is! Map) return false;
    if (entry['family'] != model.family) return false;
    if (entry['config'] != _manifestConfigPath) return false;
    return true;
  }

  // ── URL helpers ─────────────────────────────────────────────────────

  String _resolvedSourceLabel(
    _ActiveDownload task,
    TranscriptionModel model,
    List<TranscriptionModelSource> candidates,
  ) {
    if (task.fileSourceKinds.isEmpty) {
      return _sourceLabelFor(candidates.first.kind);
    }
    final bytesByKind = <TranscriptionModelSourceKind, int>{};
    for (final file in model.files) {
      final kind = task.fileSourceKinds[file.path];
      if (kind == null) continue;
      bytesByKind[kind] = (bytesByKind[kind] ?? 0) + file.bytes;
    }
    if (bytesByKind.isEmpty) {
      return _sourceLabelFor(candidates.first.kind);
    }
    TranscriptionModelSourceKind? winner;
    var winnerBytes = -1;
    for (final file in model.files) {
      final kind = task.fileSourceKinds[file.path];
      if (kind == null) continue;
      final total = bytesByKind[kind] ?? 0;
      if (total > winnerBytes) {
        winner = kind;
        winnerBytes = total;
      }
    }
    return _sourceLabelFor(winner ?? candidates.first.kind);
  }

  String _sourceLabelFor(TranscriptionModelSourceKind kind) {
    switch (kind) {
      case TranscriptionModelSourceKind.huggingFace:
        return 'huggingface';
      case TranscriptionModelSourceKind.modelScope:
        return 'modelscope';
      case TranscriptionModelSourceKind.customMirror:
        return 'mirror';
    }
  }

  String? _validateMirrorUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    if (RegExp(r'\s').hasMatch(trimmed)) return null;
    final uri = _parseHttpUri(trimmed);
    if (uri == null) return null;
    if (!uri.hasAuthority || uri.host.isEmpty) return null;
    if (uri.userInfo.isNotEmpty) return null;
    return trimmed;
  }

  Uri? _parseHttpUri(String raw) {
    final uri = Uri.tryParse(raw);
    if (uri == null) return null;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return null;
    if (!uri.hasAuthority || uri.host.isEmpty) return null;
    if (uri.userInfo.isNotEmpty) return null;
    return uri;
  }
}

final class _ActiveDownload {
  _ActiveDownload(this.model);

  final TranscriptionModel model;
  late Future<void> future;
  bool cancelRequested = false;
  bool stopRequested = false;
  String? failureError;
  Directory? stagingDir;
  final Set<HttpClient> clients = <HttpClient>{};
  final Set<HttpClientRequest> requests = <HttpClientRequest>{};
  final Set<RandomAccessFile> partHandles = <RandomAccessFile>{};
  final Map<String, int> progress = <String, int>{};
  final Map<String, TranscriptionModelSourceKind> fileSourceKinds =
      <String, TranscriptionModelSourceKind>{};
  final Stopwatch progressClock = Stopwatch()..start();
  Duration? lastProgressNotify;
}

enum _OutcomeKind { success, cancelled, failure }

final class _DownloadOutcome {
  const _DownloadOutcome({
    required this.kind,
    this.failure,
    this.sourceUrl,
    this.sourceKind,
    this.fatal = false,
  });

  final _OutcomeKind kind;
  final String? failure;
  final String? sourceUrl;
  final TranscriptionModelSourceKind? sourceKind;
  final bool fatal;
}

final class _ProxyDecision {
  const _ProxyDecision.none() : directive = null, unsupported = false;
  const _ProxyDecision.proxy(this.directive) : unsupported = false;
  const _ProxyDecision.unsupported() : directive = null, unsupported = true;

  final String? directive;
  final bool unsupported;
}
