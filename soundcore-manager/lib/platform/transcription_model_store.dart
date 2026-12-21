// Download, verify, resume and delete local transcription model files.
//
// ignore_for_file: prefer_initializing_formals
//
// Layout (owned by AppPaths):
//   <support>/AnkerRecorder/transcription-models/<modelId>/<fileName>
//   <support>/AnkerRecorder/transcription-models/<modelId>/<fileName>.part
//   <support>/AnkerRecorder/transcription-models/<modelId>/manifest.json
//
// State machine: notDownloaded -> downloading -> verifying -> ready | failed.
// Every download is pinned to the catalog's exact byte size and SHA-256; a
// custom mirror URL is only a transport override and never weakens those
// checks. Cancellation and recoverable/validation failures keep the `.part`
// file for resume; only a corrupt partial (size/checksum/GGUF-magic mismatch)
// is deleted.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:pointycastle/digests/sha256.dart';

import 'app_paths.dart';
import 'model_transfer.dart';
import 'transcription_model_catalog.dart';

/// Lifecycle status of one model file.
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
  static const String invalidGguf = 'invalid-gguf';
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
    return const TranscriptionModelErrorInfo(TranscriptionModelErrorKind.generic);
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
    return const TranscriptionModelErrorInfo(TranscriptionModelErrorKind.generic);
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
    TranscriptionModelErrors.invalidGguf =>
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

/// Shared model download/verification store.
///
/// [rootOverride] replaces the `<support>/AnkerRecorder/transcription-models`
/// root directory (model files live in `<rootOverride>/<modelId>/...`) and is
/// intended for tests. Normal path resolution, validation and layout stay in
/// `AppPaths`.
class TranscriptionModelStore extends ChangeNotifier {
  @visibleForTesting
  TranscriptionModelStore({
    ModelTransferPlatform? platform,
    HttpClient Function()? httpClientFactory,
    Directory? rootOverride,
    DateTime Function()? now,
    Duration bodyIdleTimeout = const Duration(seconds: 30),
    Duration responseHeaderTimeout = const Duration(seconds: 30),
  }) : _platform = platform,
       _httpClientFactory = httpClientFactory,
       _rootOverride = rootOverride,
       _now = now,
       _bodyIdleTimeout = bodyIdleTimeout,
       _responseHeaderTimeout = responseHeaderTimeout;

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

  final ModelTransferPlatform? _platform;
  final HttpClient Function()? _httpClientFactory;
  final Directory? _rootOverride;
  final DateTime Function()? _now;
  final Duration _bodyIdleTimeout;
  final Duration _responseHeaderTimeout;

  final Map<String, TranscriptionModelState> _states =
      <String, TranscriptionModelState>{};
  final Map<String, _ActiveDownload> _active = <String, _ActiveDownload>{};
  final Map<String, TranscriptionModel> _knownModels =
      <String, TranscriptionModel>{
        for (final model in TranscriptionModelCatalog.models) model.id: model,
      };

  bool _disposed = false;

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

  /// Minimum free bytes required before downloading a file of [modelBytes]:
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

  /// Returns the verified model file, or null when the manifest mismatches,
  /// the file is missing, or its length differs from the pinned size.
  ///
  /// The full SHA-256 is intentionally not recomputed here; callers trust the
  /// verified record written after the download-time streaming hash.
  Future<File?> readyFile(TranscriptionModel model) async {
    _knownModels[model.id] = model;
    File? manifestFile;
    File? finalFile;
    try {
      manifestFile = await _manifestFileForId(model.id);
      finalFile = await _finalFileFor(model);
    } catch (_) {
      return null;
    }
    final manifest = await _readManifestMap(manifestFile);
    if (manifest == null || !_manifestMatches(model, manifest)) return null;
    try {
      if (!await finalFile.exists()) return null;
      if (await finalFile.length() != model.bytes) return null;
      return finalFile;
    } catch (_) {
      return null;
    }
  }

  /// Re-scans disk for every known model and refreshes idle states.
  ///
  /// Models with an in-flight download or verification keep their live state.
  Future<void> refresh() async {
    var changed = false;
    for (final model in _knownModels.values.toList(growable: false)) {
      if (_active.containsKey(model.id)) continue;
      final TranscriptionModelState next;
      final ready = await readyFile(model);
      if (ready != null) {
        next = TranscriptionModelState(
          modelId: model.id,
          status: TranscriptionModelStatus.ready,
          downloadedBytes: model.bytes,
          totalBytes: model.bytes,
        );
      } else {
        var partial = 0;
        try {
          final part = await _partFileFor(model);
          if (await part.exists()) {
            final length = await part.length();
            if (length > 0 && length <= model.bytes) partial = length;
          }
        } catch (_) {
          partial = 0;
        }
        next = TranscriptionModelState(
          modelId: model.id,
          status: TranscriptionModelStatus.notDownloaded,
          downloadedBytes: partial,
          totalBytes: model.bytes,
        );
      }
      if (_states[model.id] != next) changed = true;
      _states[model.id] = next;
    }
    if (changed && !_disposed) notifyListeners();
  }

  // ── Download / cancel / delete ──────────────────────────────────────

  /// Downloads [model], resuming an existing `.part` file when possible.
  ///
  /// A non-empty [mirrorUrl] must be a complete `http`/`https` URL and
  /// overrides the catalog transport sources for this download; the pinned
  /// size, SHA-256 and GGUF magic are still enforced. Calling download while
  /// the same model is already active joins the in-flight operation. The
  /// returned future never throws; failures are recorded in state.
  Future<void> download(TranscriptionModel model, {String? mirrorUrl}) {
    final active = _active[model.id];
    if (active != null) return active.future;
    _knownModels[model.id] = model;
    final task = _ActiveDownload(model);
    final completer = Completer<void>();
    task.future = completer.future;
    _active[model.id] = task;
    _runDownloadGuarded(task, model, mirrorUrl, completer);
    return completer.future;
  }

  /// Cancels an active download or verification and keeps `.part` for resume.
  ///
  /// Does nothing when the model is idle and never throws.
  Future<void> cancel(String modelId) async {
    final task = _active[modelId];
    if (task == null) return;
    task.cancelRequested = true;
    _abortTask(task);
    try {
      await task.future;
    } catch (_) {
      // Cancellation must never surface as an exception.
    }
  }

  /// Cancels any active transfer, removes the model directory, and resets
  /// state to notDownloaded.
  Future<void> deleteModel(String modelId) async {
    if (_active.containsKey(modelId)) {
      await cancel(modelId);
    }
    final model =
        _knownModels[modelId] ?? TranscriptionModelCatalog.byId(modelId);
    try {
      final dir = await _directoryForId(modelId);
      if (await dir.exists()) await dir.delete(recursive: true);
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
    for (final task in _active.values.toList(growable: false)) {
      task.cancelRequested = true;
      _abortTask(task);
    }
    super.dispose();
  }

  // ── Download pipeline ───────────────────────────────────────────────

  void _runDownloadGuarded(
    _ActiveDownload task,
    TranscriptionModel model,
    String? mirrorUrl,
    Completer<void> completer,
  ) {
    () async {
      try {
        await _runDownload(task, model, mirrorUrl);
      } catch (_) {
        if (task.cancelRequested) {
          await _finishCancelled(task, model, task.partFile);
        } else {
          await _fail(
            task,
            model,
            TranscriptionModelErrors.ioFailed,
            partFile: task.partFile,
          );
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
    String? mirrorUrl,
  ) async {
    if (model.bytes <= 0 || !_sha256Pattern.hasMatch(model.sha256)) {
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

    final File finalFile;
    final File partFile;
    final File manifestFile;
    final Directory modelDir;
    try {
      finalFile = await _finalFileFor(model);
      partFile = await _partFileFor(model);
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
    task.partFile = partFile;

    // Already complete and valid: report ready without touching the network.
    final existingManifest = await _readManifestMap(manifestFile);
    if (existingManifest != null && _manifestMatches(model, existingManifest)) {
      if (await finalFile.exists() && await finalFile.length() == model.bytes) {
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

    var partLength = 0;
    try {
      if (await partFile.exists()) {
        final length = await partFile.length();
        if (length > model.bytes) {
          try {
            await partFile.delete();
          } catch (_) {}
          partLength = 0;
        } else if (length > 0) {
          partLength = length;
        }
      }
    } catch (_) {
      partLength = 0;
    }

    _setState(
      TranscriptionModelState(
        modelId: model.id,
        status: TranscriptionModelStatus.downloading,
        downloadedBytes: partLength,
        totalBytes: model.bytes,
      ),
    );
    if (task.cancelRequested) {
      await _finishCancelled(task, model, partFile);
      return;
    }

    final List<TranscriptionModelSource> candidates;
    final String? trimmedMirror = mirrorUrl?.trim();
    if (trimmedMirror != null && trimmedMirror.isNotEmpty) {
      final validated = _validateMirrorUrl(trimmedMirror);
      if (validated == null) {
        await _fail(
          task,
          model,
          TranscriptionModelErrors.invalidMirrorUrl,
          partFile: partFile,
        );
        return;
      }
      candidates = <TranscriptionModelSource>[
        TranscriptionModelSource.custom(url: validated),
      ];
    } else {
      candidates = List<TranscriptionModelSource>.of(model.sources);
    }
    if (candidates.isEmpty) {
      await _fail(
        task,
        model,
        TranscriptionModelErrors.noSource,
        partFile: partFile,
      );
      return;
    }

    try {
      if (!await modelDir.exists()) await modelDir.create(recursive: true);
    } catch (_) {
      await _fail(
        task,
        model,
        TranscriptionModelErrors.ioFailed,
        partFile: partFile,
      );
      return;
    }

    final int available;
    try {
      available = await _platformOrInstance.availableDiskBytes(modelDir.path);
    } catch (_) {
      await _fail(
        task,
        model,
        TranscriptionModelErrors.diskCheckFailed,
        partFile: partFile,
      );
      return;
    }
    if (task.cancelRequested) {
      await _finishCancelled(task, model, partFile);
      return;
    }
    final remainingBytes = model.bytes - partLength;
    if (available < requiredDiskBytesFor(remainingBytes)) {
      await _fail(
        task,
        model,
        TranscriptionModelErrors.insufficientDiskSpace,
        partFile: partFile,
      );
      return;
    }

    var sourceUrl = candidates.first.url;
    if (partLength < model.bytes) {
      final outcome = await _downloadCandidates(
        task,
        model,
        candidates,
        partFile,
      );
      if (task.cancelRequested || outcome.kind == _OutcomeKind.cancelled) {
        await _finishCancelled(task, model, partFile);
        return;
      }
      if (outcome.kind == _OutcomeKind.failure) {
        await _fail(
          task,
          model,
          outcome.failure ?? TranscriptionModelErrors.networkFailed,
          partFile: partFile,
        );
        return;
      }
      sourceUrl = outcome.sourceUrl ?? sourceUrl;
    }

    if (task.cancelRequested) {
      await _finishCancelled(task, model, partFile);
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
      await _finishCancelled(task, model, partFile);
      return;
    }

    final int actualLength;
    try {
      actualLength = await partFile.length();
    } catch (_) {
      await _fail(
        task,
        model,
        TranscriptionModelErrors.ioFailed,
        partFile: partFile,
      );
      return;
    }
    if (actualLength != model.bytes) {
      await _fail(
        task,
        model,
        TranscriptionModelErrors.sizeMismatch,
        partFile: partFile,
      );
      return;
    }

    final bool magicOk;
    try {
      magicOk = await _hasGgufMagic(task, partFile);
    } catch (_) {
      await _fail(
        task,
        model,
        TranscriptionModelErrors.ioFailed,
        partFile: partFile,
      );
      return;
    }
    if (task.cancelRequested) {
      await _finishCancelled(task, model, partFile);
      return;
    }
    if (!magicOk) {
      await _fail(
        task,
        model,
        TranscriptionModelErrors.invalidGguf,
        partFile: partFile,
      );
      return;
    }

    final String? digest;
    try {
      digest = await _computeSha256(task, partFile);
    } catch (_) {
      await _fail(
        task,
        model,
        TranscriptionModelErrors.ioFailed,
        partFile: partFile,
      );
      return;
    }
    if (task.cancelRequested) {
      await _finishCancelled(task, model, partFile);
      return;
    }
    if (digest == null || digest != model.sha256) {
      await _fail(
        task,
        model,
        TranscriptionModelErrors.checksumMismatch,
        partFile: partFile,
      );
      return;
    }

    // Commit atomically: rename the verified partial file into place.
    try {
      await partFile.rename(finalFile.path);
    } catch (_) {
      await _fail(
        task,
        model,
        TranscriptionModelErrors.ioFailed,
        partFile: partFile,
      );
      return;
    }

    try {
      final timestamp = _now?.call() ?? DateTime.now();
      await _writeManifestAtomic(manifestFile, <String, Object?>{
        'modelId': model.id,
        'sha256': model.sha256,
        'bytes': model.bytes,
        'source': sourceUrl,
        'license': model.license,
        'downloadedAt': timestamp.toUtc().toIso8601String(),
        'catalogVersion': TranscriptionModelCatalog.catalogVersion,
      });
    } catch (_) {
      try {
        if (await finalFile.exists()) await finalFile.delete();
      } catch (_) {}
      _setState(
        TranscriptionModelState(
          modelId: model.id,
          status: TranscriptionModelStatus.failed,
          downloadedBytes: 0,
          totalBytes: model.bytes,
          error: TranscriptionModelErrors.manifestWriteFailed,
        ),
      );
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

  Future<_DownloadOutcome> _downloadCandidates(
    _ActiveDownload task,
    TranscriptionModel model,
    List<TranscriptionModelSource> candidates,
    File partFile,
  ) async {
    var lastFailure = TranscriptionModelErrors.networkFailed;
    for (final source in candidates) {
      final Uri? uri = _parseHttpUri(source.url);
      if (uri == null) {
        lastFailure = TranscriptionModelErrors.invalidSource;
        continue;
      }
      final existing = await _partBytesForAttempt(partFile, model.bytes);
      final direct = await _attemptTransfer(
        task,
        model,
        source,
        uri,
        partFile,
        existingBytes: existing,
      );
      if (direct.kind == _OutcomeKind.cancelled) return direct;
      if (direct.kind == _OutcomeKind.success) return direct;
      lastFailure = direct.failure ?? lastFailure;
      if (_shouldDiscardPartial(lastFailure)) {
        await _deletePartIfExists(partFile);
      }

      if (!direct.fatal &&
          source.kind == TranscriptionModelSourceKind.huggingFace) {
        final proxy = await _resolveProxyFor(task, uri);
        if (task.cancelRequested) {
          return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
        }
        if (proxy.unsupported) {
          lastFailure = TranscriptionModelErrors.proxyUnsupported;
        } else if (proxy.directive != null) {
          final retryExisting = await _partBytesForAttempt(
            partFile,
            model.bytes,
          );
          final retried = await _attemptTransfer(
            task,
            model,
            source,
            uri,
            partFile,
            existingBytes: retryExisting,
            proxyDirective: proxy.directive,
          );
          if (retried.kind == _OutcomeKind.cancelled) return retried;
          if (retried.kind == _OutcomeKind.success) return retried;
          lastFailure = retried.failure ?? lastFailure;
          if (_shouldDiscardPartial(lastFailure)) {
            await _deletePartIfExists(partFile);
          }
        }
      }
    }
    return _DownloadOutcome(kind: _OutcomeKind.failure, failure: lastFailure);
  }

  Future<_DownloadOutcome> _attemptTransfer(
    _ActiveDownload task,
    TranscriptionModel model,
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
      task.client = client;
      request = await client.getUrl(uri);
      task.request = request;
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (existingBytes > 0) {
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=$existingBytes-');
      }
      final response = await request.close().timeout(_responseHeaderTimeout);
      if (task.cancelRequested) {
        return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
      }

      final int expectedBodyLength;
      final bool append;
      if (existingBytes > 0 &&
          response.statusCode == HttpStatus.partialContent) {
        append = true;
        expectedBodyLength = model.bytes - existingBytes;
      } else if (response.statusCode == HttpStatus.ok) {
        append = false;
        expectedBodyLength = model.bytes;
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

      final contentLength = response.contentLength;
      if (contentLength < 0 || contentLength != expectedBodyLength) {
        _closeClient(client);
        return const _DownloadOutcome(
          kind: _OutcomeKind.failure,
          failure: TranscriptionModelErrors.contentLengthMismatch,
          fatal: true,
        );
      }
      if (append &&
          !_contentRangeMatches(
            response.headers.value(HttpHeaders.contentRangeHeader),
            existingBytes,
            model.bytes,
          )) {
        _closeClient(client);
        return const _DownloadOutcome(
          kind: _OutcomeKind.failure,
          failure: TranscriptionModelErrors.contentLengthMismatch,
          fatal: true,
        );
      }
      if (task.cancelRequested) {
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
      handle = await targetFile.open(
        mode: append ? FileMode.append : FileMode.write,
      );
      task.partHandle = handle;
      if (task.cancelRequested) {
        return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
      }
      if (!append && existingBytes > 0) {
        _updateProgress(task, model, 0, model.bytes, forceNotify: true);
        task.lastProgressNotify = null;
      }

      var received = 0;
      var totalWritten = append ? existingBytes : 0;
      await for (final chunk in response.timeout(_bodyIdleTimeout)) {
        if (task.cancelRequested) {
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
        await handle.writeFrom(chunk);
        received += chunk.length;
        totalWritten += chunk.length;
        _updateProgress(task, model, totalWritten, model.bytes);
      }
      await handle.flush();
      await _closeTaskHandle(task);
      handle = null;
      if (task.cancelRequested) {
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
        sourceUrl: source.url,
      );
    } on FileSystemException {
      if (task.cancelRequested) {
        return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
      }
      return const _DownloadOutcome(
        kind: _OutcomeKind.failure,
        failure: TranscriptionModelErrors.ioFailed,
        fatal: true,
      );
    } catch (_) {
      if (task.cancelRequested) {
        return const _DownloadOutcome(kind: _OutcomeKind.cancelled);
      }
      return const _DownloadOutcome(
        kind: _OutcomeKind.failure,
        failure: TranscriptionModelErrors.networkFailed,
      );
    } finally {
      if (handle != null) {
        try {
          await handle.close();
        } catch (_) {}
      }
      if (identical(task.partHandle, handle)) {
        task.partHandle = null;
      }
      final scratch = rewriteFile;
      if (scratch != null && !rewriteCommitted) {
        try {
          if (await scratch.exists()) await scratch.delete();
        } catch (_) {}
      }
      if (identical(task.request, request)) {
        task.request = null;
      }
      _closeClient(client);
      if (identical(task.client, client)) {
        task.client = null;
      }
    }
  }

  bool _contentRangeMatches(String? header, int offset, int totalBytes) {
    if (header == null) return false;
    final match = RegExp(
      r'^bytes (\d+)-(\d+)/(\d+|\*)$',
    ).firstMatch(header.trim());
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
    if (task.cancelRequested) return const _ProxyDecision.none();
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

  Future<bool> _hasGgufMagic(_ActiveDownload task, File partFile) async {
    if (task.cancelRequested) return false;
    RandomAccessFile? handle;
    try {
      handle = await partFile.open(mode: FileMode.read);
      final header = await handle.read(4);
      if (task.cancelRequested) return false;
      return header.length == 4 &&
          header[0] == 0x47 &&
          header[1] == 0x47 &&
          header[2] == 0x55 &&
          header[3] == 0x46;
    } finally {
      try {
        await handle?.close();
      } catch (_) {}
    }
  }

  Future<String?> _computeSha256(_ActiveDownload task, File partFile) async {
    final digest = SHA256Digest();
    await for (final chunk in partFile.openRead()) {
      if (task.cancelRequested) return null;
      final bytes = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
      digest.update(bytes, 0, bytes.length);
    }
    if (task.cancelRequested) return null;
    final output = Uint8List(32);
    digest.doFinal(output, 0);
    final buffer = StringBuffer();
    for (final byte in output) {
      buffer.write(byte.toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  Future<void> _writeManifestAtomic(
    File manifestFile,
    Map<String, Object?> manifest,
  ) async {
    final dir = manifestFile.parent;
    if (!await dir.exists()) await dir.create(recursive: true);
    final temp = File('${manifestFile.path}.tmp');
    try {
      await temp.writeAsString(jsonEncode(manifest), flush: true);
      await temp.rename(manifestFile.path);
    } catch (_) {
      try {
        if (await temp.exists()) await temp.delete();
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> _finishCancelled(
    _ActiveDownload task,
    TranscriptionModel model,
    File? partFile,
  ) async {
    await _closeTaskHandle(task);
    var downloaded = 0;
    if (partFile != null) {
      try {
        if (await partFile.exists()) {
          final length = await partFile.length();
          if (length > 0 && length <= model.bytes) downloaded = length;
        }
      } catch (_) {}
    }
    _setState(
      TranscriptionModelState(
        modelId: model.id,
        status: TranscriptionModelStatus.notDownloaded,
        downloadedBytes: downloaded,
        totalBytes: model.bytes,
      ),
    );
  }

  bool _shouldDiscardPartial(String error) =>
      error == TranscriptionModelErrors.sizeMismatch ||
      error == TranscriptionModelErrors.checksumMismatch ||
      error == TranscriptionModelErrors.invalidGguf;

  Future<void> _fail(
    _ActiveDownload task,
    TranscriptionModel model,
    String error, {
    File? partFile,
  }) async {
    await _closeTaskHandle(task);
    final file = partFile ?? task.partFile;
    final discardPartial = _shouldDiscardPartial(error);
    if (file != null && discardPartial) {
      await _deletePartIfExists(file);
    }
    var retained = 0;
    if (file != null && !discardPartial) {
      try {
        if (await file.exists()) {
          final length = await file.length();
          if (length > 0 && length <= model.bytes) retained = length;
        }
      } catch (_) {
        retained = 0;
      }
    }
    _setState(
      TranscriptionModelState(
        modelId: model.id,
        status: TranscriptionModelStatus.failed,
        downloadedBytes: retained,
        totalBytes: model.bytes,
        error: error,
      ),
    );
  }

  Future<void> _closeTaskHandle(_ActiveDownload task) async {
    final handle = task.partHandle;
    task.partHandle = null;
    if (handle != null) {
      try {
        await handle.close();
      } catch (_) {}
    }
  }

  void _abortTask(_ActiveDownload task) {
    final request = task.request;
    if (request != null) {
      try {
        request.abort();
      } catch (_) {}
    }
    _closeClient(task.client);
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

  Future<int> _partBytesForAttempt(File partFile, int totalBytes) async {
    try {
      if (!await partFile.exists()) return 0;
      final length = await partFile.length();
      if (length <= 0) return 0;
      if (length <= totalBytes) return length;
      await _deletePartIfExists(partFile);
      return 0;
    } catch (_) {
      return 0;
    }
  }

  void _updateProgress(
    _ActiveDownload task,
    TranscriptionModel model,
    int downloadedBytes,
    int totalBytes, {
    bool forceNotify = false,
  }) {
    _states[model.id] = TranscriptionModelState(
      modelId: model.id,
      status: TranscriptionModelStatus.downloading,
      downloadedBytes: downloadedBytes,
      totalBytes: totalBytes,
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

  Future<File> _finalFileFor(TranscriptionModel model) async {
    final canonical = await AppPaths.transcriptionModelFile(
      model.id,
      model.fileName,
    );
    final override = _rootOverride;
    if (override == null) return canonical;
    final base = await AppPaths.transcriptionModelsDirectory();
    final rebased = _rebaseUnder(override, canonical.path, base.path);
    if (rebased == null) throw ArgumentError('invalid model file path');
    return File(rebased);
  }

  Future<File> _partFileFor(TranscriptionModel model) async {
    final canonical = await AppPaths.transcriptionModelPartFile(
      model.id,
      model.fileName,
    );
    final override = _rootOverride;
    if (override == null) return canonical;
    final base = await AppPaths.transcriptionModelsDirectory();
    final rebased = _rebaseUnder(override, canonical.path, base.path);
    if (rebased == null) throw ArgumentError('invalid model part path');
    return File(rebased);
  }

  Future<File> _manifestFileForId(String modelId) async {
    final canonical = await AppPaths.transcriptionModelManifestFile(modelId);
    final override = _rootOverride;
    if (override == null) return canonical;
    final base = await AppPaths.transcriptionModelsDirectory();
    final rebased = _rebaseUnder(override, canonical.path, base.path);
    if (rebased == null) throw ArgumentError('invalid model manifest path');
    return File(rebased);
  }

  Future<Directory> _directoryForId(String modelId) async {
    final canonical = await AppPaths.transcriptionModelDirectory(modelId);
    final override = _rootOverride;
    if (override == null) return canonical;
    final base = await AppPaths.transcriptionModelsDirectory();
    final rebased = _rebaseUnder(override, canonical.path, base.path);
    if (rebased == null) throw ArgumentError('invalid model directory path');
    return Directory(rebased);
  }

  // ── Manifest helpers ────────────────────────────────────────────────

  Future<Map<String, Object?>?> _readManifestMap(File file) async {
    try {
      if (!await file.exists()) return null;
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

  bool _manifestMatches(
    TranscriptionModel model,
    Map<String, Object?> manifest,
  ) {
    if (manifest['modelId'] != model.id) return false;
    if (manifest['sha256'] != model.sha256) return false;
    if (manifest['bytes'] != model.bytes) return false;
    if (manifest['license'] != model.license) return false;
    final source = manifest['source'];
    if (source is! String || source.isEmpty) return false;
    final downloadedAt = manifest['downloadedAt'];
    if (downloadedAt is! String || downloadedAt.isEmpty) return false;
    final version = manifest['catalogVersion'];
    if (version is! String || version.isEmpty) return false;
    return true;
  }

  // ── URL helpers ─────────────────────────────────────────────────────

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
    return uri;
  }
}

final class _ActiveDownload {
  _ActiveDownload(this.model);

  final TranscriptionModel model;
  late Future<void> future;
  bool cancelRequested = false;
  HttpClient? client;
  HttpClientRequest? request;
  RandomAccessFile? partHandle;
  File? partFile;
  final Stopwatch progressClock = Stopwatch()..start();
  Duration? lastProgressNotify;
}

enum _OutcomeKind { success, cancelled, failure }

final class _DownloadOutcome {
  const _DownloadOutcome({
    required this.kind,
    this.failure,
    this.sourceUrl,
    this.fatal = false,
  });

  final _OutcomeKind kind;
  final String? failure;
  final String? sourceUrl;
  final bool fatal;
}

final class _ProxyDecision {
  const _ProxyDecision.none() : directive = null, unsupported = false;
  const _ProxyDecision.proxy(this.directive) : unsupported = false;
  const _ProxyDecision.unsupported() : directive = null, unsupported = true;

  final String? directive;
  final bool unsupported;
}
