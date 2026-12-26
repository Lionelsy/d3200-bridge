// On-demand supervisor for the bundled local transcription engine helper
// (`Contents/Resources/pcm2text`).
//
// Mirrors BridgeService's supervision pattern: the helper is spawned lazily,
// reports its dynamically assigned loopback port over a stable single-line
// stderr marker (`pcm2text ready {"port":N}`), and the supervisor injects the
// runtime endpoint plus a per-spawn 256-bit token. The token exists only in
// memory; it is written to the helper's stdin (never argv), never written to disk and never logged.
//
// The supervisor performs no network I/O and has no cloud fallback: a crashed
// or failed engine backs off with a bounded restart budget and finally reports
// `failed` with a reason and next step.
//
// Public named parameters stay readable while the fields stay private, so
// initializing formals (`this._field`) cannot be used for the test constructor.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'asr_provider_adapter.dart' show AsrLocalEngineOptions;
import 'model_transfer.dart';

/// Lifecycle state of the local transcription engine helper.
enum TranscriptionEngineState { stopped, starting, ready, failed }

/// Metadata reported by the helper through
/// `pcm2text model-loaded {"load_ms":M,"family":"…","quant":"…","source":"mlx","context":true|false}`.
///
/// The parser also tolerates the legacy payload keys (`ms`, `backend`,
/// `caps_ok`) so an older helper build still yields usable metadata without
/// changing the supervisor contract.
@immutable
class TranscriptionEngineModelInfo {
  const TranscriptionEngineModelInfo({
    this.loadMs = 0,
    this.family = '',
    this.quant = '',
    this.source = 'mlx',
    bool? contextSupported,
    bool? context,
  }) : contextSupported = contextSupported ?? context ?? false;

  /// Model load duration in milliseconds (`load_ms`, legacy `ms`).
  final int loadMs;

  /// Model family reported by `config.json` `model_type`, legacy `backend`.
  final String family;

  /// Quantization label reported by the helper, e.g. `8bit` or `4bit`.
  final String quant;

  /// Backend source; the MLX helper reports `mlx`.
  final String source;

  /// Whether the loaded model accepts request/CLI context (Qwen3-ASR only).
  final bool contextSupported;

  /// Alias matching the catalog capability name.
  bool get supportsContext => contextSupported;

  /// Alias matching the `model-loaded` payload key.
  bool get context => contextSupported;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TranscriptionEngineModelInfo &&
          loadMs == other.loadMs &&
          family == other.family &&
          quant == other.quant &&
          source == other.source &&
          contextSupported == other.contextSupported;

  @override
  int get hashCode =>
      Object.hash(loadMs, family, quant, source, contextSupported);

  @override
  String toString() =>
      'TranscriptionEngineModelInfo(family: $family, quant: $quant, '
      'source: $source, context: $contextSupported, loadMs: $loadMs)';
}

/// Legacy-friendly alias for [TranscriptionEngineModelInfo].
typedef TranscriptionEngineModel = TranscriptionEngineModelInfo;

/// Immutable health snapshot exposed through
/// [TranscriptionEngineService.health].
@immutable
class TranscriptionEngineHealth {
  const TranscriptionEngineHealth({
    required this.state,
    this.reason,
    this.nextStep,
    this.port,
    this.retrying = false,
    this.model,
  });

  final TranscriptionEngineState state;

  /// Stable ASCII failure code, or the sanitized reason reported by the
  /// helper (`pcm2text failed {"reason":"…"}`).
  final String? reason;

  /// Stable ASCII next-step code while the supervisor is explaining a
  /// failure; null when healthy/idle.
  final String? nextStep;

  /// The dynamically assigned loopback port while [state] is ready.
  final int? port;

  /// True while an automatic backoff restart is scheduled or starting.
  final bool retrying;

  /// Model metadata parsed from `pcm2text model-loaded` for the current run.
  final TranscriptionEngineModelInfo? model;

  /// Convenience projections of [model] (null while no metadata was parsed).
  String? get modelFamily => model?.family;
  String? get modelQuant => model?.quant;
  String? get modelSource => model?.source;
  int? get modelLoadMs => model?.loadMs;
  bool? get modelSupportsContext => model?.contextSupported;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TranscriptionEngineHealth &&
          state == other.state &&
          reason == other.reason &&
          nextStep == other.nextStep &&
          port == other.port &&
          retrying == other.retrying &&
          model == other.model;

  @override
  int get hashCode =>
      Object.hash(state, reason, nextStep, port, retrying, model);

  @override
  String toString() =>
      'TranscriptionEngineHealth(${state.name}'
      '${port == null ? '' : ', port: $port'}'
      '${reason == null ? '' : ', reason: $reason'}'
      '${nextStep == null ? '' : ', nextStep: $nextStep'}'
      '${retrying ? ', retrying: true' : ''}'
      '${model == null ? '' : ', model: $model'})';
}

/// Runtime endpoint for one ready helper process.
///
/// [token] is the per-spawn secret passed to the helper via `--token-stdin`
/// (stdin pipe); it is kept in memory only and [toString] deliberately omits it.
@immutable
class TranscriptionEngineEndpoint {
  const TranscriptionEngineEndpoint({
    required this.baseUrl,
    required this.token,
  });

  final Uri baseUrl;
  final String token;

  /// Request header carrying the per-spawn token.
  Map<String, String> get headers => <String, String>{'X-D3200-Token': token};

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TranscriptionEngineEndpoint &&
          baseUrl == other.baseUrl &&
          token == other.token;

  @override
  int get hashCode => Object.hash(baseUrl, token);

  @override
  String toString() => 'TranscriptionEngineEndpoint($baseUrl)';
}

/// Failure raised by [TranscriptionEngineService.ensureReady].
///
/// [reason] is a stable ASCII code or the sanitized helper failure reason;
/// [key] is an ARB key the caller can map to localized copy.
class TranscriptionEngineException implements Exception {
  const TranscriptionEngineException(this.reason, {this.key, this.nextStep});

  final String reason;

  /// ARB key (`settingsAsrErrorLocalEngine*`), or null.
  final String? key;

  /// Stable ASCII next-step code, or null.
  final String? nextStep;

  @override
  String toString() =>
      'TranscriptionEngineException($reason, key: $key, nextStep: $nextStep)';
}

/// ARB keys the supervisor can attach to a failure.
abstract final class TranscriptionEngineErrorKeys {
  static const String unavailable = 'settingsAsrErrorLocalEngineUnavailable';
  static const String startFailed = 'settingsAsrErrorLocalEngineStartFailed';
  static const String modelMissing = 'settingsAsrErrorLocalModelMissing';
}

/// Stable ASCII failure codes used in health snapshots and exceptions.
abstract final class TranscriptionEngineReasons {
  static const String notBundled = 'engine-not-bundled';
  static const String spawnFailed = 'engine-spawn-failed';
  static const String exited = 'engine-exited';
  static const String failed = 'engine-failed';
  static const String readyTimeout = 'ready-timeout';
  static const String stopped = 'engine-stopped';
  static const String superseded = 'engine-superseded';
  static const String disposed = 'engine-disposed';
  static const String invalidModelId = 'invalid-model-id';
  static const String invalidModelPath = 'invalid-model-path';
  static const String invalidLanguage = 'invalid-language';
  static const String invalidIdleTimeout = 'invalid-idle-timeout';
  static const String invalidContext = 'invalid-context';
  static const String invalidMaxSeconds = 'invalid-max-seconds';
  static const String tokenGenerationFailed = 'token-generation-failed';

  /// Helper-reported failure reason when `config.json` `model_type` is not
  /// one the MLX helper implements.
  static const String unsupportedModelType = 'unsupported-model-type';

  /// Helper-reported failure reason when the post-load warmup inference fails.
  static const String warmupFailed = 'warmup-failed';
}

/// Stable ASCII next-step codes carried by health snapshots and exceptions.
abstract final class TranscriptionEngineNextSteps {
  static const String retrying = 'retrying';
  static const String retryLater = 'retry-later';
  static const String reinstallApp = 'reinstall-app';
}

/// The helper argv contract, in the exact order the engine documents.
///
/// `Process.start` does not go through a shell, so [modelPath] (a verified
/// model directory) is passed verbatim even when it contains spaces. The
/// per-spawn token is never placed in argv: it is written to the helper's
/// stdin and the stream is closed (`--token-stdin`). [token] is retained as an
/// unused compatibility parameter so existing callers/tests keep compiling
/// without ever exposing the secret through `ps`.
///
/// `--threads`, `--lib-dir` and `--context` are no longer part of the helper
/// launch contract: hotword context is sent per request in the multipart
/// `context` field so editing hotwords never restarts the helper or exposes
/// them in `ps`. `--max-seconds` (per-request audio limit) is appended only
/// when supplied. The helper accepts the flags in any order; the pinned order
/// below keeps argv assertions stable.
@visibleForTesting
List<String> buildTranscriptionEngineArgs({
  required int parentPid,
  required String modelPath,
  required String language,
  required int idleTimeoutSeconds,
  int? maxSeconds,
  String? token,
  String host = '127.0.0.1',
  int port = 0,
}) {
  return <String>[
    '--parent-pid',
    '$parentPid',
    '--host',
    host,
    '--port',
    '$port',
    '--token-stdin',
    '--model',
    modelPath,
    '--language',
    language,
    '--idle-timeout',
    '$idleTimeoutSeconds',
    if (maxSeconds != null) ...<String>['--max-seconds', '$maxSeconds'],
  ];
}

/// Starts, supervises and stops the bundled local transcription helper.
///
/// Lifecycle:
///  * [ensureReady] starts the helper on demand for one model/parameter set,
///    waits up to 60 s for `pcm2text ready {"port":N}`, and returns a loopback
///    endpoint plus the per-spawn token.
///  * An `idle-exit` marker is a normal stop: state returns to `stopped` and
///    no restart is attempted.
///  * An unexpected exit or start failure retries with exponential backoff
///    (`retryBase * 2^min(failures, 5)`), at most five restarts inside a
///    rolling ten-minute window; beyond that the state becomes `failed` with
///    a reason and next step. There is no cloud fallback.
///  * [stop], [releaseNow] and [dispose] send SIGTERM, wait for the grace
///    period (300 ms by default), then SIGKILL; they end the anti-sleep
///    activity and are idempotent.
class TranscriptionEngineService {
  TranscriptionEngineService._()
    : _testLauncher = null,
      _helperPathOverride = null,
      _modelRootOverride = null,
      _platformOverride = null,
      _retryBase = const Duration(seconds: 1),
      _readyTimeout = const Duration(seconds: 60),
      _stableRun = const Duration(seconds: 10),
      _restartWindow = const Duration(minutes: 10),
      _maxRestartAttempts = 5,
      _logSink = null,
      _now = DateTime.now,
      _tokenFactory = null,
      _idleReclaimDelay = null,
      _inFlightSwitchGrace = defaultInFlightSwitchGrace;

  /// Bounded grace window waited before preempting in-flight local requests
  /// (for example an offline transcription on a dedicated `offlineModelId`)
  /// when a different model/configuration is requested (such as a live take).
  static const Duration defaultInFlightSwitchGrace = Duration(seconds: 10);

  /// Test seam with injectable process launcher, platform, clock and timers.
  ///
  /// [launcher] receives the exact helper argv (including `--parent-pid`,
  /// `--port 0` and `--token-stdin`, never the token itself) and returns the
  /// process to supervise; [helperPath] replaces the bundled path when [launcher] is
  /// null; [modelRootOverride] resolves a relative `modelPath`; [platform]
  /// replaces [ModelTransferPlatform.instance] for the anti-sleep activity.
  @visibleForTesting
  TranscriptionEngineService.forTesting({
    Future<Process> Function(List<String> args)? launcher,
    String? helperPath,
    String? modelRootOverride,
    ModelTransferPlatform? platform,
    Duration retryBase = const Duration(seconds: 1),
    Duration readyTimeout = const Duration(seconds: 60),
    Duration stableRun = const Duration(seconds: 10),
    Duration restartWindow = const Duration(minutes: 10),
    int maxRestartAttempts = 5,
    void Function(String message)? logSink,
    DateTime Function()? now,
    String Function()? tokenFactory,
    Duration Function(int seconds)? idleReclaimDelay,
    Duration inFlightSwitchGrace = defaultInFlightSwitchGrace,
  }) : _testLauncher = launcher,
       _helperPathOverride = helperPath,
       _modelRootOverride = modelRootOverride,
       _platformOverride = platform,
       _retryBase = retryBase,
       _readyTimeout = readyTimeout,
       _stableRun = stableRun,
       _restartWindow = restartWindow,
       _maxRestartAttempts = maxRestartAttempts,
       _logSink = logSink,
       _now = now ?? DateTime.now,
       _tokenFactory = tokenFactory,
       _idleReclaimDelay = idleReclaimDelay,
       _inFlightSwitchGrace = inFlightSwitchGrace;

  /// Process-wide instance used by the app.
  static final TranscriptionEngineService instance =
      TranscriptionEngineService._();

  static const String _activityReason = 'Local transcription';
  static final RegExp _languagePattern = RegExp(r'^[A-Za-z0-9_-]{1,32}$');
  static final RegExp _controlPattern = RegExp(r'[\u0000-\u001F\u007F]');

  final ValueNotifier<TranscriptionEngineHealth> _health =
      ValueNotifier<TranscriptionEngineHealth>(
        const TranscriptionEngineHealth(
          state: TranscriptionEngineState.stopped,
        ),
      );

  /// Observable health of the supervised helper.
  ValueListenable<TranscriptionEngineHealth> get health => _health;

  final Future<Process> Function(List<String> args)? _testLauncher;
  final String? _helperPathOverride;
  final String? _modelRootOverride;
  final ModelTransferPlatform? _platformOverride;
  final Duration _retryBase;
  final Duration _readyTimeout;
  final Duration _stableRun;
  final Duration _restartWindow;
  final int _maxRestartAttempts;
  final void Function(String message)? _logSink;
  final DateTime Function() _now;
  final String Function()? _tokenFactory;
  final Duration Function(int seconds)? _idleReclaimDelay;
  final Duration _inFlightSwitchGrace;

  _EngineConfig? _activeConfig;
  _EngineConfig? _failureConfig;
  _PendingStart? _pendingStart;
  _EngineRun? _currentRun;
  TranscriptionEngineEndpoint? _endpoint;

  Timer? _retryTimer;
  Timer? _idleReclaimTimer;
  Future<void>? _stopFuture;
  Future<void>? _disposeFuture;
  Future<void> _transition = Future<void>.value();

  final List<DateTime> _failureTimes = <DateTime>[];
  int _consecutiveFailures = 0;

  bool _disposed = false;
  bool _keepReadyDuringRecording = false;
  bool _keepAliveSwitchDeferred = false;
  int _inFlightRequests = 0;
  Completer<void>? _inFlightIdleCompleter;
  final Set<VoidCallback> _preemptCallbacks = <VoidCallback>{};

  int _activityEpoch = 0;
  int? _activityId;

  /// Every token generated in this session, used to redact helper output
  /// before it reaches any log sink.
  final Set<String> _knownTokens = <String>{};

  /// Keeps the helper loaded while a recording is in progress (off by
  /// default). When enabled, newly spawned helpers receive `--idle-timeout 0`
  /// so the engine does not idle-exit mid-recording; an already-ready helper
  /// spawned with a nonzero idle timeout is restarted once with `idle=0`.
  /// When released, a helper spawned with `idle=0` gets a supervisor-side
  /// reclaim timer matching the configured idle timeout so the model does not
  /// stay resident forever after one take.
  void setKeepReadyDuringRecording(bool keep) {
    if (_keepReadyDuringRecording == keep) return;
    _keepReadyDuringRecording = keep;
    if (keep) {
      _cancelIdleReclaim();
      _switchReadyRunToKeepAlive();
    } else {
      _keepAliveSwitchDeferred = false;
      _scheduleIdleReclaimForCurrentRun();
    }
  }

  /// Number of local transcription requests currently in flight.
  int get inFlightRequests => _inFlightRequests;

  /// Marks the start of one local transcription request.
  ///
  /// While any request is in flight the idle reclaim timer is cancelled and
  /// enabling keep-ready defers its idle=0 restart instead of terminating the
  /// helper mid-request.
  void beginRequest() {
    _inFlightRequests++;
    _cancelIdleReclaim();
  }

  /// Marks one local transcription request complete.
  void endRequest() {
    if (_inFlightRequests == 0) return;
    _inFlightRequests--;
    if (_inFlightRequests > 0) return;
    final idle = _inFlightIdleCompleter;
    _inFlightIdleCompleter = null;
    if (idle != null && !idle.isCompleted) idle.complete();
    if (_keepReadyDuringRecording) {
      if (_keepAliveSwitchDeferred) {
        _keepAliveSwitchDeferred = false;
        _switchReadyRunToKeepAlive();
      }
      return;
    }
    _scheduleIdleReclaimForCurrentRun();
  }

  /// Runs [action] while tracking one in-flight local transcription request.
  ///
  /// When [onPreempt] is supplied and a higher-priority model/parameter switch
  /// must stop the helper after the bounded grace window expires, [onPreempt]
  /// is invoked before terminating the helper so the caller can unwind as a
  /// clean cancellation instead of a transport error.
  Future<T> trackRequest<T>(
    Future<T> Function() action, {
    VoidCallback? onPreempt,
  }) async {
    beginRequest();
    if (onPreempt != null) _preemptCallbacks.add(onPreempt);
    try {
      return await action();
    } finally {
      if (onPreempt != null) _preemptCallbacks.remove(onPreempt);
      endRequest();
    }
  }

  void _cancelIdleReclaim() {
    _idleReclaimTimer?.cancel();
    _idleReclaimTimer = null;
  }

  void _switchReadyRunToKeepAlive() {
    if (_disposed) return;
    final run = _currentRun;
    final config = _activeConfig;
    if (run == null || config == null) {
      _keepAliveSwitchDeferred = false;
      return;
    }
    if (run.cancelled || run.idleExit || run.failedReason != null) {
      _keepAliveSwitchDeferred = false;
      return;
    }
    if (config.idleTimeoutSeconds <= 0 || run.idleTimeoutSeconds == 0) {
      _keepAliveSwitchDeferred = false;
      return;
    }
    if (_inFlightRequests > 0) {
      _keepAliveSwitchDeferred = true;
      _log(
        '[Engine] keep-ready enabled; deferring idle=0s restart while '
        '$_inFlightRequests request(s) are in flight',
      );
      return;
    }
    _keepAliveSwitchDeferred = false;
    _log(
      '[Engine] keep-ready enabled; restarting helper with idle=0s '
      '(was ${run.idleTimeoutSeconds}s)',
    );
    run.cancelled = true;
    _cancelRunReadyTimer(run);
    _endpoint = null;
    var pending = _pendingStart;
    if (pending == null || pending.isCompleted || pending.config != config) {
      pending = _PendingStart(config);
      _pendingStart = pending;
    }
    final targetPending = pending;
    targetPending.armTimeout(
      _readyTimeout,
      () => _onPendingTimeout(targetPending),
    );
    _setHealth(
      const TranscriptionEngineHealth(state: TranscriptionEngineState.starting),
    );
    _enqueueTransition(() async {
      await _stopRun(run);
      if (identical(_currentRun, run)) _currentRun = null;
      if (_disposed ||
          !identical(_pendingStart, targetPending) ||
          _activeConfig != config) {
        return;
      }
      _dispatchLaunch(config);
    });
  }

  void _scheduleIdleReclaimForCurrentRun() {
    _cancelIdleReclaim();
    if (_disposed || _keepReadyDuringRecording || _inFlightRequests > 0) {
      return;
    }
    final run = _currentRun;
    final config = _activeConfig;
    if (run == null || config == null) return;
    if (!run.ready ||
        run.cancelled ||
        run.idleExit ||
        run.failedReason != null) {
      return;
    }
    if (run.idleTimeoutSeconds != 0 || config.idleTimeoutSeconds <= 0) return;
    final seconds = config.idleTimeoutSeconds;
    final delay =
        _idleReclaimDelay?.call(seconds) ?? Duration(seconds: seconds);
    _idleReclaimTimer = Timer(delay, () {
      _idleReclaimTimer = null;
      if (_disposed || _keepReadyDuringRecording) return;
      if (_inFlightRequests > 0) return;
      if (!identical(_currentRun, run) || run.cancelled || !run.ready) return;
      _log('[Engine] idle reclaim after ${seconds}s; stopping helper');
      unawaited(stop());
    });
  }

  /// Current keep-ready preference.
  bool get keepReadyDuringRecording => _keepReadyDuringRecording;

  /// Ensures a helper is running for [modelId] at [modelPath].
  ///
  /// [modelPath] is a verified model directory (passed to `--model`).
  /// A ready helper with identical parameters is reused; concurrent calls for
  /// the same parameters share one start future. Changing the model or any
  /// launch parameter (language, idle timeout, max-seconds) stops the old
  /// helper before starting the new one, so switching models is a helper
  /// restart. Waiting for `ready` is bounded by the ready timeout (60 s in
  /// production); a timeout fails with [TranscriptionEngineException] and a
  /// `ready-timeout` reason.
  ///
  /// [context] is accepted only for backward-compatible validation (control
  /// characters and the 2048-byte cap): hotword context is request-scoped via
  /// multipart `context` and is never placed in argv or launch identity.
  /// [maxSeconds] is the optional per-request audio limit (`--max-seconds`,
  /// `0` disables); it is omitted from argv when not supplied.
  Future<TranscriptionEngineEndpoint> ensureReady({
    required String modelId,
    required String modelPath,
    String language = 'auto',
    int idleTimeoutSeconds = 120,
    String? context,
    int? maxSeconds,
  }) async {
    if (_disposed) {
      throw const TranscriptionEngineException(
        TranscriptionEngineReasons.disposed,
        key: TranscriptionEngineErrorKeys.unavailable,
      );
    }
    final config = _validateRequest(
      modelId: modelId,
      modelPath: modelPath,
      language: language,
      idleTimeoutSeconds: idleTimeoutSeconds,
      context: context,
      maxSeconds: maxSeconds,
    );
    final stopping = _stopFuture;
    if (stopping != null) {
      try {
        await stopping;
      } catch (_) {
        // Stop never throws; a completed stop still lets the request proceed.
      }
      if (_disposed) {
        throw const TranscriptionEngineException(
          TranscriptionEngineReasons.disposed,
          key: TranscriptionEngineErrorKeys.unavailable,
        );
      }
    }
    return _requestStart(config);
  }

  /// Immediately stops the helper and ends the anti-sleep activity.
  ///
  /// Health returns to `stopped`; a subsequent [ensureReady] starts fresh.
  Future<void> releaseNow() async {
    if (_disposed) return;
    _log('[Engine] releaseNow requested');
    await stop();
  }

  /// Stops the helper: SIGTERM, wait [grace], then SIGKILL; idempotent.
  ///
  /// Pending [ensureReady] waiters fail with an `engine-stopped` exception
  /// and the anti-sleep activity is always released.
  Future<void> stop({Duration grace = const Duration(milliseconds: 300)}) {
    final existing = _stopFuture;
    if (existing != null) return existing;
    final future = _performStop(grace);
    _stopFuture = future;
    unawaited(
      future.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
        if (identical(_stopFuture, future)) _stopFuture = null;
      }),
    );
    return future;
  }

  /// Permanently stops supervising and disposes this service.
  ///
  /// Idempotent; later [ensureReady] calls fail with `engine-disposed`.
  Future<void> dispose() {
    final existing = _disposeFuture;
    if (existing != null) return existing;
    final future = _doDispose();
    _disposeFuture = future;
    return future;
  }

  Future<void> _doDispose() async {
    _disposed = true;
    _cancelIdleReclaim();
    await stop();
  }

  // ── Request handling ────────────────────────────────────────────────

  _EngineConfig _validateRequest({
    required String modelId,
    required String modelPath,
    required String language,
    required int idleTimeoutSeconds,
    required String? context,
    required int? maxSeconds,
  }) {
    final trimmedId = modelId.trim();
    if (trimmedId.isEmpty || _controlPattern.hasMatch(trimmedId)) {
      throw const TranscriptionEngineException(
        TranscriptionEngineReasons.invalidModelId,
        key: TranscriptionEngineErrorKeys.startFailed,
      );
    }
    if (modelPath.trim().isEmpty || modelPath.contains('\u0000')) {
      throw const TranscriptionEngineException(
        TranscriptionEngineReasons.invalidModelPath,
        key: TranscriptionEngineErrorKeys.startFailed,
      );
    }
    final trimmedLanguage = language.trim();
    final normalizedLanguage = trimmedLanguage.isEmpty
        ? 'auto'
        : trimmedLanguage;
    if (!_languagePattern.hasMatch(normalizedLanguage)) {
      throw const TranscriptionEngineException(
        TranscriptionEngineReasons.invalidLanguage,
        key: TranscriptionEngineErrorKeys.startFailed,
      );
    }
    if (idleTimeoutSeconds < 0 || idleTimeoutSeconds > 86400) {
      throw const TranscriptionEngineException(
        TranscriptionEngineReasons.invalidIdleTimeout,
        key: TranscriptionEngineErrorKeys.startFailed,
      );
    }
    final trimmedContext = context?.trim() ?? '';
    if (trimmedContext.isNotEmpty &&
        (_controlPattern.hasMatch(trimmedContext) ||
            utf8.encode(trimmedContext).length >
                AsrLocalEngineOptions.maxContextBytes)) {
      throw const TranscriptionEngineException(
        TranscriptionEngineReasons.invalidContext,
        key: TranscriptionEngineErrorKeys.startFailed,
      );
    }
    if (maxSeconds != null && (maxSeconds < 0 || maxSeconds > 86400)) {
      throw const TranscriptionEngineException(
        TranscriptionEngineReasons.invalidMaxSeconds,
        key: TranscriptionEngineErrorKeys.startFailed,
      );
    }
    return _EngineConfig(
      modelId: trimmedId,
      modelPath: _resolveModelPath(modelPath),
      language: normalizedLanguage,
      idleTimeoutSeconds: idleTimeoutSeconds,
      maxSeconds: maxSeconds,
    );
  }

  String _resolveModelPath(String modelPath) {
    final root = _modelRootOverride;
    if (root == null || p.isAbsolute(modelPath)) return modelPath;
    return p.join(root, modelPath);
  }

  Future<TranscriptionEngineEndpoint> _requestStart(_EngineConfig config) {
    final readyRun = _currentRun;
    if (readyRun != null &&
        readyRun.ready &&
        !readyRun.cancelled &&
        readyRun.config == config &&
        _endpoint != null &&
        _health.value.state == TranscriptionEngineState.ready) {
      // A hot reuse is new activity: restart the keep-ready release timer
      // from now (or cancel it while requests are in flight) so a newly
      // started request is not killed at the previous release deadline.
      _scheduleIdleReclaimForCurrentRun();
      return Future<TranscriptionEngineEndpoint>.value(_endpoint);
    }

    final existingPending = _pendingStart;
    if (existingPending != null &&
        existingPending.config == config &&
        !existingPending.isCompleted) {
      return existingPending.future;
    }

    // Same supervision cycle already starting or backing off: attach a waiter
    // instead of spawning a second helper.
    if (_activeConfig == config && existingPending == null) {
      final pending = _PendingStart(config);
      _pendingStart = pending;
      pending.armTimeout(_readyTimeout, () => _onPendingTimeout(pending));
      return pending.future;
    }

    // New explicit request (config change, or fresh cycle after stop/fatal):
    // stop the old run, reset the failure budget and spawn a new helper.
    final previousPending = existingPending;
    final oldRun = _currentRun;
    final pending = _PendingStart(config);
    _pendingStart = pending;
    _activeConfig = config;
    _cancelIdleReclaim();
    _retryTimer?.cancel();
    _retryTimer = null;
    _endpoint = null;
    _resetFailureHistory();
    final waitForInFlight =
        oldRun != null &&
        oldRun.ready &&
        !oldRun.cancelled &&
        oldRun.config != config &&
        _inFlightRequests > 0;
    if (oldRun != null) {
      oldRun.cancelled = true;
      _cancelRunReadyTimer(oldRun);
    }
    if (previousPending != null && !previousPending.isCompleted) {
      previousPending.completeError(
        const TranscriptionEngineException(
          TranscriptionEngineReasons.superseded,
          key: TranscriptionEngineErrorKeys.unavailable,
        ),
      );
    }
    pending.armTimeout(_readyTimeout, () => _onPendingTimeout(pending));
    _setHealth(
      const TranscriptionEngineHealth(state: TranscriptionEngineState.starting),
    );
    _enqueueTransition(() async {
      if (oldRun != null) {
        if (waitForInFlight) {
          await _waitOrPreemptInFlight(pending, config);
        }
        await _stopRun(oldRun);
        if (identical(_currentRun, oldRun)) _currentRun = null;
      }
      if (_disposed ||
          !identical(_pendingStart, pending) ||
          _activeConfig != config) {
        return;
      }
      _dispatchLaunch(config);
    });
    return pending.future;
  }

  Future<void> _waitOrPreemptInFlight(
    _PendingStart pending,
    _EngineConfig config,
  ) async {
    if (_inFlightRequests <= 0) return;
    if (_inFlightSwitchGrace > Duration.zero) {
      _log(
        '[Engine] waiting up to ${_inFlightSwitchGrace.inMilliseconds}ms for '
        '$_inFlightRequests in-flight request(s) before switching to '
        '${config.modelId}',
      );
      final idle = _inFlightIdleCompleter ??= Completer<void>();
      final aborted = pending.future.then<void>((_) {}, onError: (_) {});
      try {
        await Future.any<void>(<Future<void>>[
          idle.future,
          aborted,
        ]).timeout(_inFlightSwitchGrace);
      } on TimeoutException {
        // Bounded grace elapsed; preempt any still-running offline request
        // cleanly before terminating the old helper.
      }
    }
    if (_disposed ||
        !identical(_pendingStart, pending) ||
        _activeConfig != config) {
      return;
    }
    if (_inFlightRequests > 0 && _preemptCallbacks.isNotEmpty) {
      _log(
        '[Engine] preempting ${_preemptCallbacks.length} in-flight request(s) '
        'before model switch to ${config.modelId}',
      );
      for (final callback in _preemptCallbacks.toList(growable: false)) {
        try {
          callback();
        } catch (_) {}
      }
      await Future<void>.delayed(Duration.zero);
    }
  }

  void _dispatchLaunch(_EngineConfig config) {
    if (_disposed || _activeConfig != config) return;
    unawaited(
      _launchRunFor(config).catchError((Object error) {
        _log('[Engine] launch failed: ${error.runtimeType}');
      }),
    );
  }

  void _enqueueTransition(Future<void> Function() action) {
    final next = _transition.then((_) async {
      try {
        await action();
      } catch (error) {
        _log('[Engine] transition failed: ${error.runtimeType}');
      }
    });
    _transition = next;
  }

  // ── Spawn and supervision ───────────────────────────────────────────

  String? _resolveHelperPath() {
    final override = _helperPathOverride;
    // .../Contents/MacOS/D3200 Bridge -> .../Contents/Resources/pcm2text
    final contents = File(Platform.resolvedExecutable).parent.parent.path;
    final path = override ?? '$contents/Resources/pcm2text';
    return File(path).existsSync() ? path : null;
  }

  String _newToken() {
    final factory = _tokenFactory;
    if (factory != null) return factory();
    final random = Random.secure();
    final buffer = StringBuffer();
    for (var i = 0; i < 32; i++) {
      buffer.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  Future<void> _launchRunFor(_EngineConfig config) async {
    if (_disposed || _activeConfig != config) return;
    final launcher = _testLauncher;
    String? helperPath;
    if (launcher == null) {
      helperPath = _resolveHelperPath();
      if (helperPath == null) {
        _log('[Engine] helper not bundled; auto-start skipped');
        _failRunFatal(
          TranscriptionEngineReasons.notBundled,
          nextStep: TranscriptionEngineNextSteps.reinstallApp,
          config: config,
        );
        return;
      }
    }
    final String token;
    try {
      token = _newToken();
    } catch (error) {
      _log('[Engine] token generation failed: ${error.runtimeType}');
      _failRunFatal(
        TranscriptionEngineReasons.tokenGenerationFailed,
        nextStep: TranscriptionEngineNextSteps.retryLater,
        config: config,
      );
      return;
    }
    _knownTokens.add(token);
    final effectiveIdleTimeout = _keepReadyDuringRecording
        ? 0
        : config.idleTimeoutSeconds;
    _cancelIdleReclaim();
    final run = _EngineRun(
      config: config,
      token: token,
      idleTimeoutSeconds: effectiveIdleTimeout,
    );
    _currentRun = run;
    _armRunReadyTimer(run);
    _setHealth(
      const TranscriptionEngineHealth(state: TranscriptionEngineState.starting),
    );
    final args = buildTranscriptionEngineArgs(
      parentPid: pid,
      modelPath: config.modelPath,
      language: config.language,
      idleTimeoutSeconds: effectiveIdleTimeout,
      maxSeconds: config.maxSeconds,
    );
    _log(
      '[Engine] spawn model=${config.modelId} language=${config.language} '
      'idle=${effectiveIdleTimeout}s '
      'max-seconds=${config.maxSeconds ?? 'helper-default'} '
      'parent-pid=$pid port=0',
    );
    try {
      final future = launcher != null
          ? launcher(args)
          : Process.start(helperPath!, args);
      run.spawnFuture = future;
      final process = await future;
      run.spawnFuture = null;
      if (_disposed || run.cancelled || !identical(_currentRun, run)) {
        _log('[Engine] helper started after cancellation; terminating');
        unawaited(_terminateLateProcess(process));
        return;
      }
      run.process = process;
      _drainStdout(process);
      final stderrDone = Completer<void>();
      _decodeStderr(process.stderr).listen(
        (line) => _onStderrLine(run, line),
        onError: (Object error, StackTrace _) {
          _log('[Engine] stderr decode error: ${error.runtimeType}');
        },
        onDone: () {
          if (!stderrDone.isCompleted) stderrDone.complete();
        },
      );
      unawaited(
        process.exitCode.then(
          (code) async {
            // The final stderr line (`failed` / `idle-exit`) can arrive after
            // the exit future completes; drain briefly before classifying.
            try {
              await stderrDone.future.timeout(const Duration(milliseconds: 50));
            } catch (_) {
              // A stream that never closes must not block exit handling.
            }
            _handleExit(run, code);
          },
          onError: (Object error) {
            _log('[Engine] exit code error: ${error.runtimeType}');
            _handleExit(run, -1);
          },
        ),
      );
      try {
        process.stdin.write('$token\n');
        await process.stdin.close().timeout(const Duration(seconds: 2));
      } catch (error) {
        _log('[Engine] token stdin write failed: ${error.runtimeType}');
        try {
          process.kill(ProcessSignal.sigterm);
        } catch (_) {}
        if (!_disposed && !run.cancelled && identical(_currentRun, run)) {
          _handleRunFailure(run, TranscriptionEngineReasons.spawnFailed);
        }
        return;
      }
    } catch (error) {
      run.spawnFuture = null;
      if (_disposed || run.cancelled || !identical(_currentRun, run)) return;
      _log('[Engine] spawn failed: ${error.runtimeType}');
      _handleRunFailure(run, TranscriptionEngineReasons.spawnFailed);
    }
  }

  void _armRunReadyTimer(_EngineRun run) {
    run.readyTimer?.cancel();
    run.readyTimer = Timer(_readyTimeout, () {
      run.readyTimer = null;
      if (!identical(_currentRun, run) ||
          run.cancelled ||
          run.ready ||
          run.idleExit ||
          run.failedReason != null) {
        return;
      }
      _log(
        '[Engine] run ready timeout after ${_readyTimeout.inMilliseconds}ms',
      );
      final process = run.process;
      if (process != null) {
        unawaited(_terminateFailedHelper(process));
      }
      _handleRunFailure(run, TranscriptionEngineReasons.readyTimeout);
    });
  }

  void _cancelRunReadyTimer(_EngineRun run) {
    run.readyTimer?.cancel();
    run.readyTimer = null;
  }

  void _drainStdout(Process process) {
    try {
      process.stdout.listen((_) {}, onError: (Object _, StackTrace _) {});
    } catch (_) {
      // The launcher seam may hand back a process whose streams are closed.
    }
  }

  Stream<String> _decodeStderr(Stream<List<int>> bytes) => bytes
      .transform(const Utf8Decoder(allowMalformed: true))
      .transform(const LineSplitter());

  // ── stderr markers ──────────────────────────────────────────────────
  //
  // The helper protocol is documented in engine/README.md. Every stderr line
  // is prefixed with `pcm2text `. The supervisor consumes `model-loaded`,
  // `ready`, `idle-exit` and `failed`; the remaining markers are stable log
  // lines that must never alter health or restart state:
  //
  //   starting | listening | model-loading | model-loaded {...} | ready {...}
  //   inference {...} | inference-error {...} | vad {...} | idle-exit
  //   parent-exit | signal-exit {...} | failed {...}

  static const String _markerStarting = 'pcm2text starting';
  static const String _markerListening = 'pcm2text listening';
  static const String _markerModelLoading = 'pcm2text model-loading';
  static const String _markerModelLoaded = 'pcm2text model-loaded';
  static const String _markerReady = 'pcm2text ready';
  static const String _markerInference = 'pcm2text inference';
  static const String _markerInferenceError = 'pcm2text inference-error';
  static const String _markerVad = 'pcm2text vad';
  static const String _markerIdleExit = 'pcm2text idle-exit';
  static const String _markerParentExit = 'pcm2text parent-exit';
  static const String _markerSignalExit = 'pcm2text signal-exit';
  static const String _markerFailed = 'pcm2text failed';

  void _onStderrLine(_EngineRun run, String line) {
    if (!identical(_currentRun, run) || run.cancelled) return;
    _log(line);
    if (run.idleExit) return;
    if (_isMarker(line, _markerModelLoaded)) {
      _handleModelLoadedLine(run, line);
      return;
    }
    if (_isMarker(line, _markerReady)) {
      _handleReadyLine(run, line);
      return;
    }
    if (_isMarker(line, _markerIdleExit)) {
      _handleIdleExit(run);
      return;
    }
    if (_isMarker(line, _markerFailed)) {
      _handleFailedLine(run, line);
      return;
    }
    if (_isReadOnlyMarker(line)) return;
  }

  bool _isReadOnlyMarker(String line) =>
      _isMarker(line, _markerStarting) ||
      _isMarker(line, _markerListening) ||
      _isMarker(line, _markerModelLoading) ||
      _isMarker(line, _markerInference) ||
      _isMarker(line, _markerInferenceError) ||
      _isMarker(line, _markerVad) ||
      _isMarker(line, _markerParentExit) ||
      _isMarker(line, _markerSignalExit);

  bool _isMarker(String line, String marker) =>
      line == marker ||
      line.startsWith('$marker ') ||
      line.startsWith('$marker{');

  void _handleModelLoadedLine(_EngineRun run, String line) {
    final info = _parseModelLoadedInfo(line);
    if (info == null) {
      _log('[Engine] ignored malformed model-loaded line');
      return;
    }
    run.modelInfo = info;
    final current = _health.value;
    if (!identical(_currentRun, run) || run.cancelled) return;
    if (current.state == TranscriptionEngineState.starting ||
        current.state == TranscriptionEngineState.ready) {
      _setHealth(
        TranscriptionEngineHealth(
          state: current.state,
          reason: current.reason,
          nextStep: current.nextStep,
          port: current.port,
          retrying: current.retrying,
          model: info,
        ),
      );
    }
  }

  TranscriptionEngineModelInfo? _parseModelLoadedInfo(String line) {
    final json = _parseJsonObject(line);
    if (json == null) return null;
    final loadMs =
        _parseIntField(json['load_ms']) ?? _parseIntField(json['ms']) ?? 0;
    // New payloads report `family`; legacy payloads reported `backend`. Both
    // map onto the same field.
    final family =
        _parseStringField(json['family']) ??
        _parseStringField(json['backend']) ??
        '';
    final quant = _parseStringField(json['quant']) ?? '';
    final source = _parseStringField(json['source']) ?? 'mlx';
    final rawContext = json['context'];
    final rawCapsOk = json['caps_ok'];
    final contextSupported = rawContext is bool
        ? rawContext
        : (rawCapsOk is bool ? rawCapsOk : false);
    return TranscriptionEngineModelInfo(
      loadMs: loadMs < 0 ? 0 : loadMs,
      family: family,
      quant: quant,
      source: source,
      contextSupported: contextSupported,
    );
  }

  int? _parseIntField(Object? value) {
    if (value is int) return value;
    if (value is num) return value.isFinite ? value.round() : null;
    if (value is String) return int.tryParse(value.trim());
    return null;
  }

  String? _parseStringField(Object? value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  void _handleReadyLine(_EngineRun run, String line) {
    if (run.ready) return;
    final port = _parseReadyPort(line);
    if (port == null) {
      _log('[Engine] ignored malformed ready line');
      return;
    }
    run.ready = true;
    run.readyAt = _now();
    _cancelRunReadyTimer(run);
    final endpoint = TranscriptionEngineEndpoint(
      baseUrl: Uri.parse('http://127.0.0.1:$port'),
      token: run.token,
    );
    _endpoint = endpoint;
    _setHealth(
      TranscriptionEngineHealth(
        state: TranscriptionEngineState.ready,
        port: port,
        model: run.modelInfo,
      ),
    );
    final pending = _pendingStart;
    if (pending != null &&
        pending.config == run.config &&
        !pending.isCompleted) {
      _pendingStart = null;
      pending.complete(endpoint);
    }
    unawaited(_beginActivity(run));
    if (run.idleTimeoutSeconds == 0 &&
        !_keepReadyDuringRecording &&
        run.config.idleTimeoutSeconds > 0) {
      _scheduleIdleReclaimForCurrentRun();
    }
  }

  void _handleFailedLine(_EngineRun run, String line) {
    if (run.failedReason != null) return;
    _cancelRunReadyTimer(run);
    final reason = _parseFailedReason(line);
    run.failedReason = reason;
    _endpoint = null;
    unawaited(_endActivity());
    _setHealth(
      TranscriptionEngineHealth(
        state: TranscriptionEngineState.failed,
        reason: reason,
        model: run.modelInfo,
      ),
    );
    _log('[Engine] helper reported failure: $reason');
    // A helper that reports `failed` and stays alive would otherwise leave
    // ensureReady waiting for the full ready timeout. Terminate it promptly so
    // the exit path can classify the failure and enter backoff/failed instead.
    final process = run.process;
    if (process != null) {
      unawaited(_terminateFailedHelper(process));
    }
  }

  Future<void> _terminateFailedHelper(Process process) async {
    try {
      process.kill(ProcessSignal.sigterm);
    } catch (_) {
      return;
    }
    try {
      await process.exitCode.timeout(const Duration(milliseconds: 300));
    } on TimeoutException {
      try {
        process.kill(ProcessSignal.sigkill);
      } catch (_) {
        // Already gone.
      }
    } catch (_) {
      // Exit observation is best effort; the exit handler owns classification.
    }
  }

  void _handleIdleExit(_EngineRun run) {
    if (run.idleExit) return;
    _cancelRunReadyTimer(run);
    _cancelIdleReclaim();
    _keepAliveSwitchDeferred = false;
    run.idleExit = true;
    _endpoint = null;
    _activeConfig = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    final pending = _pendingStart;
    _pendingStart = null;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(
        const TranscriptionEngineException(
          TranscriptionEngineReasons.stopped,
          key: TranscriptionEngineErrorKeys.unavailable,
        ),
      );
    }
    unawaited(_endActivity());
    _setHealth(
      const TranscriptionEngineHealth(state: TranscriptionEngineState.stopped),
    );
    _log('[Engine] idle-exit; stopping supervisor');
  }

  int? _parseReadyPort(String line) {
    final json = _parseJsonObject(line);
    final value = json?['port'];
    if (value is int && value > 0 && value <= 65535) return value;
    return null;
  }

  String _parseFailedReason(String line) {
    final json = _parseJsonObject(line);
    final raw = json?['reason'];
    final text = raw is String && raw.trim().isNotEmpty
        ? raw.trim()
        : TranscriptionEngineReasons.failed;
    return _capReason(_sanitize(text));
  }

  Map<String, Object?>? _parseJsonObject(String text) {
    final start = text.indexOf('{');
    final end = text.lastIndexOf('}');
    if (start < 0 || end <= start) return null;
    try {
      final decoded = jsonDecode(text.substring(start, end + 1));
      if (decoded is! Map) return null;
      return <String, Object?>{
        for (final entry in decoded.entries)
          if (entry.key is String) entry.key as String: entry.value,
      };
    } catch (_) {
      return null;
    }
  }

  String _capReason(String text) {
    const maxLength = 1024;
    return text.length <= maxLength ? text : '${text.substring(0, maxLength)}…';
  }

  // ── Exit / failure / restart budget ─────────────────────────────────

  void _handleExit(_EngineRun run, int code) {
    _cancelRunReadyTimer(run);
    final wasCurrent = identical(_currentRun, run);
    if (wasCurrent) {
      _currentRun = null;
      _cancelIdleReclaim();
    }
    if (run.cancelled || !wasCurrent) return;
    if (run.idleExit) {
      unawaited(_endActivity());
      return;
    }
    final reason = run.failedReason ?? TranscriptionEngineReasons.exited;
    if (run.failedReason == null) {
      _log('[Engine] helper exited unexpectedly (code $code)');
    } else {
      _log('[Engine] helper exited after failure (code $code); reason=$reason');
    }
    _endpoint = null;
    unawaited(_endActivity());
    _handleRunFailure(run, reason);
  }

  void _handleRunFailure(_EngineRun run, String reason) {
    _cancelRunReadyTimer(run);
    if (identical(_currentRun, run)) _currentRun = null;
    if (run.cancelled || _disposed) return;
    final config = run.config;
    if (_activeConfig != config) return;
    final now = _now();
    final readyAt = run.readyAt;
    if (run.ready && readyAt != null && now.difference(readyAt) >= _stableRun) {
      _resetFailureHistory();
    }
    if (_failureConfig != config) {
      _failureConfig = config;
      _failureTimes.clear();
      _consecutiveFailures = 0;
    }
    _pruneFailureTimes(now);
    if (_failureTimes.isEmpty) _consecutiveFailures = 0;
    if (_failureTimes.length >= _maxRestartAttempts) {
      _log(
        '[Engine] restart limit reached (${_failureTimes.length} in '
        '${_restartWindow.inMinutes} min); entering failed',
      );
      _enterFailed(reason, nextStep: TranscriptionEngineNextSteps.retryLater);
      return;
    }
    final shift = _consecutiveFailures > 5 ? 5 : _consecutiveFailures;
    _consecutiveFailures++;
    _failureTimes.add(now);
    final delay = _retryBase * (1 << shift);
    _setHealth(
      TranscriptionEngineHealth(
        state: TranscriptionEngineState.failed,
        reason: reason,
        nextStep: TranscriptionEngineNextSteps.retrying,
        retrying: true,
        model: run.modelInfo,
      ),
    );
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      if (_disposed || _activeConfig != config) return;
      _enqueueTransition(() async {
        if (_disposed || _activeConfig != config) return;
        _dispatchLaunch(config);
      });
    });
  }

  void _pruneFailureTimes(DateTime now) {
    while (_failureTimes.isNotEmpty &&
        now.difference(_failureTimes.first) > _restartWindow) {
      _failureTimes.removeAt(0);
    }
  }

  void _enterFailed(String reason, {required String nextStep}) {
    _cancelIdleReclaim();
    _keepAliveSwitchDeferred = false;
    final idle = _inFlightIdleCompleter;
    _inFlightIdleCompleter = null;
    if (idle != null && !idle.isCompleted) idle.complete();
    _retryTimer?.cancel();
    _retryTimer = null;
    _activeConfig = null;
    _endpoint = null;
    final pending = _pendingStart;
    _pendingStart = null;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(
        TranscriptionEngineException(
          reason,
          key: TranscriptionEngineErrorKeys.startFailed,
          nextStep: nextStep,
        ),
      );
    }
    _setHealth(
      TranscriptionEngineHealth(
        state: TranscriptionEngineState.failed,
        reason: reason,
        nextStep: nextStep,
      ),
    );
  }

  void _failRunFatal(
    String reason, {
    required String nextStep,
    required _EngineConfig config,
  }) {
    if (_activeConfig != config) return;
    _enterFailed(reason, nextStep: nextStep);
  }

  void _onPendingTimeout(_PendingStart pending) {
    if (!identical(_pendingStart, pending) || pending.isCompleted) return;
    _pendingStart = null;
    _activeConfig = null;
    _cancelIdleReclaim();
    _retryTimer?.cancel();
    _retryTimer = null;
    final run = _currentRun;
    if (run != null) {
      run.cancelled = true;
      _enqueueTransition(() async {
        await _stopRun(run);
        if (identical(_currentRun, run)) _currentRun = null;
      });
    }
    _endpoint = null;
    unawaited(_endActivity());
    pending.completeError(
      const TranscriptionEngineException(
        TranscriptionEngineReasons.readyTimeout,
        key: TranscriptionEngineErrorKeys.startFailed,
        nextStep: TranscriptionEngineNextSteps.retryLater,
      ),
    );
    _setHealth(
      TranscriptionEngineHealth(
        state: TranscriptionEngineState.failed,
        reason: TranscriptionEngineReasons.readyTimeout,
        nextStep: TranscriptionEngineNextSteps.retryLater,
        model: run?.modelInfo,
      ),
    );
    _log('[Engine] ready timeout after ${_readyTimeout.inMilliseconds}ms');
  }

  // ── Stop / termination ──────────────────────────────────────────────

  Future<void> _performStop(Duration grace) async {
    _cancelIdleReclaim();
    _keepAliveSwitchDeferred = false;
    final idle = _inFlightIdleCompleter;
    _inFlightIdleCompleter = null;
    if (idle != null && !idle.isCompleted) idle.complete();
    _retryTimer?.cancel();
    _retryTimer = null;
    final pending = _pendingStart;
    _pendingStart = null;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(
        const TranscriptionEngineException(
          TranscriptionEngineReasons.stopped,
          key: TranscriptionEngineErrorKeys.unavailable,
        ),
      );
    }
    _activeConfig = null;
    _endpoint = null;
    _resetFailureHistory();
    _setHealth(
      const TranscriptionEngineHealth(state: TranscriptionEngineState.stopped),
    );
    final run = _currentRun;
    if (run != null) {
      _cancelRunReadyTimer(run);
      await _stopRun(run, grace: grace);
      if (identical(_currentRun, run)) _currentRun = null;
    }
    await _endActivity();
    _setHealth(
      const TranscriptionEngineHealth(state: TranscriptionEngineState.stopped),
    );
    _log('[Engine] stop: ${run == null ? 'idle' : 'helper stopped'}');
  }

  Future<void> _stopRun(
    _EngineRun run, {
    Duration grace = const Duration(milliseconds: 300),
  }) {
    run.cancelled = true;
    _cancelRunReadyTimer(run);
    return run.stopFuture ??= _performStopRun(run, grace);
  }

  Future<void> _performStopRun(_EngineRun run, Duration grace) async {
    final clock = Stopwatch()..start();
    Duration left() {
      final remaining = grace - clock.elapsed;
      return remaining.isNegative ? Duration.zero : remaining;
    }

    final spawning = run.spawnFuture;
    if (spawning != null) {
      try {
        await spawning.timeout(left());
      } on TimeoutException {
        // A late spawn notices cancellation and terminates itself.
      } catch (_) {
        // Spawn failures are handled by the launcher path.
      }
    }

    final process = run.process;
    final activityEnded = _endActivity();
    if (process == null) {
      await activityEnded;
      return;
    }
    try {
      process.kill(ProcessSignal.sigterm);
    } catch (error) {
      _log('[Engine] stop: SIGTERM failed: ${error.runtimeType}');
    }
    try {
      await process.exitCode.timeout(left());
      _log('[Engine] stop: helper exited');
    } on TimeoutException {
      _log('[Engine] stop: SIGKILL after ${grace.inMilliseconds}ms');
      try {
        process.kill(ProcessSignal.sigkill);
      } catch (_) {
        // Already gone.
      }
      try {
        await process.exitCode.timeout(grace);
      } on TimeoutException {
        // The kernel owns the process now; never block shutdown on it.
      } catch (error) {
        _log('[Engine] stop: exit wait failed: ${error.runtimeType}');
      }
    } catch (error) {
      _log('[Engine] stop failed: ${error.runtimeType}');
    }
    await activityEnded;
  }

  Future<void> _terminateLateProcess(Process process) async {
    try {
      process.stdout.listen((_) {}, onError: (Object _, StackTrace _) {});
    } catch (_) {}
    try {
      process.stderr.listen((_) {}, onError: (Object _, StackTrace _) {});
    } catch (_) {}
    try {
      process.kill(ProcessSignal.sigterm);
    } catch (_) {}
    try {
      await process.exitCode.timeout(const Duration(milliseconds: 300));
    } on TimeoutException {
      try {
        process.kill(ProcessSignal.sigkill);
      } catch (_) {}
      try {
        await process.exitCode.timeout(const Duration(milliseconds: 300));
      } catch (_) {}
    } catch (_) {}
  }

  // ── Anti-sleep activity ─────────────────────────────────────────────

  ModelTransferPlatform get _platform =>
      _platformOverride ?? ModelTransferPlatform.instance;

  Future<void> _beginActivity(_EngineRun run) async {
    if (_activityId != null) return;
    final epoch = ++_activityEpoch;
    try {
      final id = await _platform.beginActivity(_activityReason);
      if (_disposed ||
          epoch != _activityEpoch ||
          !identical(_currentRun, run) ||
          run.cancelled ||
          _health.value.state != TranscriptionEngineState.ready) {
        try {
          await _platform.endActivity(id);
        } catch (error) {
          _log('[Engine] activity end failed: ${error.runtimeType}');
        }
      } else {
        _activityId = id;
      }
    } catch (error) {
      _log('[Engine] activity begin failed: ${error.runtimeType}');
    }
  }

  Future<void> _endActivity() async {
    _activityEpoch++;
    final id = _activityId;
    _activityId = null;
    if (id == null) return;
    try {
      await _platform.endActivity(id);
    } catch (error) {
      _log('[Engine] activity end failed: ${error.runtimeType}');
    }
  }

  // ── Logging and health ──────────────────────────────────────────────

  /// Removes every known token and token-shaped argument/value from [message].
  String _sanitize(String message) {
    var out = message;
    for (final token in _knownTokens) {
      if (token.isNotEmpty && out.contains(token)) {
        out = out.replaceAll(token, '[redacted]');
      }
    }
    out = out.replaceAll(RegExp(r'(--token\s+)\S+'), r'$1[redacted]');
    out = out.replaceAll(
      RegExp(r'(X-D3200-Token\s*:\s*)\S+', caseSensitive: false),
      r'$1[redacted]',
    );
    return out;
  }

  void _log(String message) {
    final line = _sanitize(message);
    final sink = _logSink;
    if (sink != null) {
      try {
        sink(line);
      } catch (_) {
        // Logging must never take supervision down.
      }
      return;
    }
    debugPrint(line);
  }

  void _setHealth(TranscriptionEngineHealth next) {
    if (_health.value == next) return;
    _health.value = next;
  }

  void _resetFailureHistory() {
    _failureTimes.clear();
    _failureConfig = null;
    _consecutiveFailures = 0;
  }
}

@immutable
class _EngineConfig {
  const _EngineConfig({
    required this.modelId,
    required this.modelPath,
    required this.language,
    required this.idleTimeoutSeconds,
    required this.maxSeconds,
  });

  final String modelId;
  final String modelPath;
  final String language;
  final int idleTimeoutSeconds;
  final int? maxSeconds;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _EngineConfig &&
          modelId == other.modelId &&
          modelPath == other.modelPath &&
          language == other.language &&
          idleTimeoutSeconds == other.idleTimeoutSeconds &&
          maxSeconds == other.maxSeconds;

  @override
  int get hashCode =>
      Object.hash(modelId, modelPath, language, idleTimeoutSeconds, maxSeconds);
}

class _PendingStart {
  _PendingStart(this.config) {
    _completer.future.ignore();
  }

  final _EngineConfig config;
  final Completer<TranscriptionEngineEndpoint> _completer =
      Completer<TranscriptionEngineEndpoint>();
  Timer? _timeout;

  Future<TranscriptionEngineEndpoint> get future => _completer.future;

  bool get isCompleted => _completer.isCompleted;

  void armTimeout(Duration duration, void Function() onTimeout) {
    _timeout?.cancel();
    _timeout = Timer(duration, onTimeout);
  }

  void complete(TranscriptionEngineEndpoint endpoint) {
    _timeout?.cancel();
    _timeout = null;
    if (!_completer.isCompleted) _completer.complete(endpoint);
  }

  void completeError(Object error) {
    _timeout?.cancel();
    _timeout = null;
    if (!_completer.isCompleted) _completer.completeError(error);
  }
}

class _EngineRun {
  _EngineRun({
    required this.config,
    required this.token,
    required this.idleTimeoutSeconds,
  });

  final _EngineConfig config;
  final String token;

  /// The `--idle-timeout` value this process was actually spawned with.
  final int idleTimeoutSeconds;

  Process? process;
  Future<Process>? spawnFuture;
  Future<void>? stopFuture;
  bool cancelled = false;
  bool ready = false;
  bool idleExit = false;
  String? failedReason;
  TranscriptionEngineModelInfo? modelInfo;
  DateTime? readyAt;
  Timer? readyTimer;
}
