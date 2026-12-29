part of '../asr_service.dart';

/// Outcome of one live take's local-engine cold start.
///
/// [_ProfileTakeSession.start] completes the take's init completer once with
/// one of these values so a stop that arrives while the engine is still
/// resolving can wait for it within a bounded budget instead of aborting the
/// initialisation.
enum _LocalInitOutcome { ready, failed, aborted }

/// Live take session backed by a cloud provider adapter.
///
/// It owns the same PcmTap loopback input and stop/final lifecycle as
/// [_TakeSession], but forwards audio into `adapter.openStream` (streaming
/// profiles), chunks batch uploads for OpenAI-compatible profiles in batch
/// mode, or uploads the accumulated take on stop for an LFASR-only profile.
class _ProfileTakeSession implements _TakeSessionHandle {
  _ProfileTakeSession({
    required this.service,
    required this.token,
    required this.fileId,
    required this.profile,
    required this.adapter,
    required this.pcmPort,
    required this.tailDrain,
    required this.finalTimeout,
    required this.connectTimeout,
    required this.maxStreamBufferBytes,
    required this.log,
  }) : _stream = Pcm16StreamBuffer(
         maxBytes: maxStreamBufferBytes,
         onOverflow: (dropped) => log(
           '[ASR] 流式缓冲超过 $maxStreamBufferBytes 字节，丢弃旧音频（$dropped 字节）',
         ),
       );

  final AsrService service;
  @override
  final int token;
  @override
  int? fileId;
  AsrProfile profile;
  final AsrProviderAdapter adapter;
  final int pcmPort;
  final Duration tailDrain;
  final Duration finalTimeout;
  final Duration connectTimeout;
  final int maxStreamBufferBytes;
  final void Function(String message) log;

  final AsrDownsampler48to16 _downsampler = AsrDownsampler48to16();
  late final Pcm16StreamBuffer _stream;
  final BytesBuilder _lfasrPcm = BytesBuilder(copy: false);

  AsrSecretBundle? _secret;
  AsrProviderAdapter? _streamAdapter;
  AsrProfile? _streamProfile;
  bool _lfasrBatchMode = false;
  bool _batchMode = false;
  bool _streamNeeds48k = false;
  bool _paused = false;

  bool _stopping = false;
  bool _finished = false;
  bool _aborted = false;
  bool _finalEmitted = false;
  bool _doneReported = false;
  bool _streamReady = false;

  // Local-engine cold start: stopping audio intake is decoupled from aborting
  // the engine initialisation, so a stop that arrives before the engine is
  // ready waits for the init outcome within a bounded budget.
  bool _localEngineColdStart = false;
  Completer<_LocalInitOutcome>? _localInitCompleter;
  _LocalInitOutcome? _localInitOutcome;

  /// Stop-time terminal latch: once set, no final or second error is emitted
  /// for this take and a late engine resolution never starts the stream.
  bool _terminalReported = false;
  String _textPrefix = '';
  String _lastPartial = '';
  String? _finalText;
  Future<void>? _stopFuture;
  Future<void>? _lfasrStopFuture;
  AsrRequestAbort? _lfasrAbort;

  // Batch mode (OpenAI-compatible live takes).
  Timer? _chunkTimer;
  final BytesBuilder _batchBuffer = BytesBuilder(copy: false);
  final ListQueue<Uint8List> _batchQueue = ListQueue<Uint8List>();
  bool _batchLoopActive = false;
  Future<void> _batchChain = Future<void>.value();
  AsrRequestAbort? _batchAbort;
  String _batchText = '';
  AsrProfile? _localEngineSourceProfile;
  bool _batchIncomplete = false;
  bool _batchTruncated = false;
  static const int _maxBatchPendingChunks = 8;

  // Local streaming mode (16 kHz PCM16 fed to a VAD segmenter).
  bool _localStreamMode = false;
  LocalStreamSegmenter? _localSegmenter;
  bool _localStreamIncomplete = false;
  bool _localStreamTruncated = false;
  String _localCommittedText = '';
  String _localDraftText = '';
  String _lastLocalPreview = '';
  bool _lastLocalPreviewPartial = false;
  List<TranscriptSegment> _localCommittedSegments = <TranscriptSegment>[];
  int _lastLocalSegmentCount = 0;
  final ListQueue<({Uint8List pcm16, int startMs, int endMs})>
  _localSegmentQueue =
      ListQueue<({Uint8List pcm16, int startMs, int endMs})>();
  bool _localSegmentLoopActive = false;
  Future<void> _localSegmentChain = Future<void>.value();
  AsrRequestAbort? _localLiveAbort;
  AsrRequestAbort? _localDraftAbort;
  int _localDraftGeneration = 0;
  int _localDraftInFlightId = 0;
  Uint8List? _pendingDraftPcm;

  // Audio (PcmTap loopback).
  Socket? _audio;
  Timer? _audioReconnect;
  int _audioAttempts = 0;
  int _audioBytesReceived = 0;

  // Adapter stream.
  AsrStreamSession? _session;
  int _sessionGeneration = 0;
  Timer? _reconnectTimer;
  int _reconnectAttempts = 0;
  static const int _maxReconnectAttempts = 3;

  void _log(String message, {Iterable<String> extra = const <String>[]}) {
    final secrets = <String>{
      ...?_secret?.values,
      ...extra,
    };
    log(redactAsrSecretText(message, secrets: secrets));
  }

  @override
  bool get isStopping => _stopping || _finished || _aborted;

  @override
  String get transportLabel {
    final l = AppL10n.current;
    return _lfasrBatchMode && _streamAdapter == null
        ? l.asrConfigModeBatch
        : _batchMode
        ? l.asrConfigModeBatch
        : l.asrConfigModeStream;
  }

  /// Whether the local-engine profile this take started with is no longer the
  /// service's active local-engine profile.
  ///
  /// Profile switches, launch-parameter edits and deletions stop the engine
  /// supervisor, which rejects a pending engine start; that stop cancels the
  /// take silently like an explicit service stop instead of reporting an
  /// engine failure. A genuine engine failure keeps the active profile and
  /// still reports its error.
  bool _localEngineProfileSwitchedAway() {
    final original = _localEngineSourceProfile;
    if (original == null) return false;
    final active = service._runtimeActiveProfile;
    if (active == null || !AsrLocalEngineProfile.matches(active)) return true;
    if (active.id != original.id) return true;
    return !AsrLocalEngineProfile.sameLaunchParams(active, original);
  }

  @override
  Future<void> start() async {
    if (service._profileBlocked || service._secretSavePending) {
      service._sessionAuthFailed(
        this,
        service._profileBlocked
            ? AppL10n.current.settingsAsrProfileBlocked
            : AppL10n.current.asrSecretKeyStateUnconfirmed,
      );
      await abort();
      return;
    }
    final localEngineProfile = AsrLocalEngineProfile.matches(profile);
    if (localEngineProfile) {
      _localEngineColdStart = true;
      _localInitCompleter = Completer<_LocalInitOutcome>();
      _localEngineSourceProfile = profile;
      service._retainLocalEngineKeepReady();
    }
    unawaited(_connectAudio());
    try {
      final originalProfile = _localEngineSourceProfile ?? profile;
      if (localEngineProfile) {
        final resolution = await service._resolveLocalEngineProfile(profile);
        if (_aborted || _terminalReported || _finished) {
          _completeLocalInit(
            _aborted ? _LocalInitOutcome.aborted : _LocalInitOutcome.failed,
          );
          return;
        }
        if (!resolution.ok) {
          final key = resolution.failureKey!;
          if (_aborted) {
            _completeLocalInit(_LocalInitOutcome.aborted);
            return;
          }
          if (_terminalReported || _finished) {
            _completeLocalInit(_LocalInitOutcome.failed);
            return;
          }
          if (_localEngineProfileSwitchedAway()) {
            // The engine stop came from a profile mutation that cancels this
            // take; finish the local init as aborted and stay silent.
            _completeLocalInit(_LocalInitOutcome.aborted);
            await abort();
            return;
          }
          _terminalReported = true;
          _completeLocalInit(_LocalInitOutcome.failed);
          final l = AppL10n.current;
          final rendered = service._renderAsrErrorKey(key);
          final safe = rendered.isEmpty ? l.settingsAsrErrorUnknown : rendered;
          service._sessionBatchFailed(this, safe);
          service._emitError(this, key);
          await abort();
          return;
        }
        if (_localEngineProfileSwitchedAway()) {
          // The profile changed while the engine resolved; cancel the take
          // silently instead of streaming to the old engine configuration.
          _completeLocalInit(_LocalInitOutcome.aborted);
          await abort();
          return;
        }
        profile = resolution.profile!;
        service._adoptLocalEngineRuntime(originalProfile, profile);
      }
      final resolved = await service._readBundleForProfile(
        profile,
        useCache: true,
      );
      if (_localEngineColdStart
          ? (_aborted || _terminalReported || _finished)
          : (_finished || _stopping || _aborted)) {
        _completeLocalInit(
          _aborted ? _LocalInitOutcome.aborted : _LocalInitOutcome.failed,
        );
        return;
      }
      if (resolved.error != null) {
        service._sessionAuthFailed(this, resolved.error!);
        await abort();
        return;
      }
      final secret = resolved.bundle;
      if (!adapter.secretSchema.isComplete(profile, secret)) {
        service._sessionAuthFailed(
          this,
          AppL10n.current.settingsAsrProfileCredentialMissing,
        );
        await abort();
        return;
      }
      _secret = secret;
      service._rememberSecrets(secret.values);
      if (profile.provider == AsrProviderIds.xfyunLfasr) {
        if (secret.apiKey.trim().isNotEmpty) {
          _streamProfile = profile.copyWith(
            provider: AsrProviderIds.xfyunIat,
            baseUrl: profile.optionString('iatBaseUrl') ?? '',
            model: '',
            mode: AsrMode.stream,
            options: const <String, Object?>{},
          );
          _streamAdapter = const AsrXfyunIatAdapter();
        } else {
          _startLfasrBatch();
          return;
        }
      } else if (AsrLocalEngineProfile.matches(profile)) {
        await HotwordStore.ensureLoaded();
        if (_aborted || _terminalReported || _finished) {
          _completeLocalInit(
            _aborted ? _LocalInitOutcome.aborted : _LocalInitOutcome.failed,
          );
          return;
        }
        _startLocalStream();
        return;
      } else if (adapter.capabilities.supportsBatch &&
          (profile.mode == AsrMode.batch ||
              service._transport == _Transport.batch ||
              !adapter.capabilities.supportsStream)) {
        _startBatch();
        return;
      } else {
        _streamAdapter = adapter;
        _streamProfile = profile;
        _streamNeeds48k = adapter is AsrOpenAiAdapter;
      }
      _openStreamSession();
    } catch (error) {
      final safe = service._redactSensitive('$error');
      _log('[ASR] profile take start failed: $safe');
      service._sessionLost(this, AppL10n.current.asrHealthCheckFailed(safe));
      await abort();
    }
  }

  void _startLfasrBatch() {
    if (_finished || _stopping || _aborted) return;
    _lfasrBatchMode = true;
    final pending = _stream.takeWithDangling();
    if (pending.isNotEmpty) _lfasrPcm.add(pending);
    service._sessionReady(this);
  }

  void _startBatch() {
    if (_finished || _stopping || _aborted) return;
    _batchMode = true;
    // Audio that arrived while credentials were being resolved must become the
    // first batch chunk instead of being dropped (mirrors _startLfasrBatch).
    final pending = _stream.takeWithDangling();
    if (pending.isNotEmpty) _batchBuffer.add(pending);
    _startChunkTimer();
    service._sessionReady(this);
  }

  void _startLocalStream() {
    if (_finished || _aborted || _terminalReported) {
      _completeLocalInit(
        _aborted ? _LocalInitOutcome.aborted : _LocalInitOutcome.failed,
      );
      return;
    }
    try {
      // Keep _batchMode for transportLabel/health compatibility (batch helper
      // surface), while local streaming bypasses the fixed chunk timer.
      _batchMode = true;
      _localStreamMode = true;
      final pending = _stream.takeWithDangling();
      final segmenter = LocalStreamSegmenter(
        onTimedSegment: _enqueueLocalSegment,
        onDraft: _onLocalDraft,
      );
      _localSegmenter = segmenter;
      if (pending.isNotEmpty) {
        segmenter.addPcm16(pending);
        if (_paused) segmenter.flush();
      }
      service._sessionReady(this);
      _completeLocalInit(_LocalInitOutcome.ready);
    } finally {
      final completer = _localInitCompleter;
      if (completer != null && !completer.isCompleted) {
        _completeLocalInit(
          _aborted ? _LocalInitOutcome.aborted : _LocalInitOutcome.failed,
        );
      }
    }
  }

  /// Updates non-launch local engine options (such as per-request context,
  /// `offlineModelId`, `downloadSource`, or timeouts) in place without
  /// aborting the live session or discarding buffered speech.
  void updateLocalNonLaunchProfile(AsrProfile updated) {
    final source = _localEngineSourceProfile;
    if (source == null || source.id != updated.id) return;
    _localEngineSourceProfile = updated;
    final token = AsrLocalEngineProfile.tokenOf(profile);
    final mergedOptions = Map<String, Object?>.from(updated.options);
    if (token != null && token.isNotEmpty) {
      mergedOptions[AsrLocalEngineOptions.optionLocalEngineToken] = token;
    }
    profile = updated.copyWith(
      baseUrl: profile.baseUrl,
      options: mergedOptions,
    );
  }

  void _onLocalDraft(Uint8List pcm16) {
    if (_finished ||
        _aborted ||
        _stopping ||
        _paused ||
        _localStreamIncomplete ||
        pcm16.isEmpty) {
      return;
    }
    if (!_canStartLocalDraft()) return;
    if (_localDraftInFlightId != 0) {
      _pendingDraftPcm = pcm16;
      _localDraftGeneration++;
      final abort = _localDraftAbort;
      _localDraftAbort = null;
      abort?.abort();
      return;
    }
    unawaited(_startLocalDraft(pcm16));
  }

  bool _canStartLocalDraft() {
    if (_finished || _aborted || _stopping || _paused) return false;
    if (_localStreamIncomplete || _secret == null) return false;
    if (_localSegmentLoopActive || _localSegmentQueue.isNotEmpty) {
      return false;
    }
    if (_localSegmenter?.isBackpressured ?? false) return false;
    return true;
  }

  Future<void> _startLocalDraft(Uint8List pcm16) async {
    if (!_canStartLocalDraft()) return;
    final secret = _secret!;
    final generation = ++_localDraftGeneration;
    _localDraftInFlightId = generation;
    final abort = AsrRequestAbort();
    _localDraftAbort = abort;
    bool isCurrent() =>
        generation == _localDraftGeneration &&
        identical(_localDraftAbort, abort) &&
        !abort.isAborted &&
        !_finished &&
        !_aborted &&
        !_stopping;
    try {
      final wav = buildWav16k(normalizePcm16ForLocalEngine(pcm16));
      final request = _buildLocalRequest(
        secret,
        wav,
        priority: AsrRequestPriority.draft,
      );
      final stopwatch = Stopwatch()..start();
      Future<AsrHttpResult> sendDraft() => service._httpClient.send(
        request,
        timeout: Duration(milliseconds: profile.timeoutMs),
        abort: abort,
      );
      final response = await service._localEngineService.trackRequest(
        sendDraft,
      );
      stopwatch.stop();
      if (!isCurrent()) return;
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return;
      }
      final reply = _parseAsrReply(adapter, response);
      if (!isCurrent()) return;
      _observeLocalInference(stopwatch.elapsedMilliseconds, pcm16.length);
      if (!isCurrent()) return;
      if (reply.truncated || (_localSegmenter?.isBackpressured ?? false)) {
        // A truncated draft is incomplete and never surfaced unmarked, and it
        // must not arm the sticky partial flag for committed segments.
        if (_localDraftText.isNotEmpty) {
          _localDraftText = '';
          _emitLocalPreview();
        }
        return;
      }
      _localDraftText = reply.text;
      _emitLocalPreview();
    } on AsrRequestCancelledException {
      return;
    } on AsrProviderException {
      return;
    } on AsrTransportException {
      return;
    } catch (_) {
      return;
    } finally {
      // If a newer draft took over the slot, it owns the abort removed above.
      if (identical(_localDraftAbort, abort)) {
        _localDraftAbort = null;
      }
      if (_localDraftInFlightId == generation) {
        _localDraftInFlightId = 0;
        final pending = _pendingDraftPcm;
        _pendingDraftPcm = null;
        if (pending != null && _canStartLocalDraft()) {
          unawaited(_startLocalDraft(pending));
        }
      }
    }
  }

  void _dropLocalDraft({required bool emitCommitted}) {
    _localDraftGeneration++;
    _pendingDraftPcm = null;
    final abort = _localDraftAbort;
    _localDraftAbort = null;
    abort?.abort();
    final hadDraft = _localDraftText.isNotEmpty;
    _localDraftText = '';
    if (emitCommitted && hadDraft) _emitLocalPreview();
  }

  void _emitLocalPreview() {
    if (_finished || _aborted || _finalEmitted) return;
    final combined = joinAsrText(_localCommittedText, _localDraftText);
    if (combined == _lastLocalPreview &&
        _localCommittedSegments.length == _lastLocalSegmentCount &&
        _localStreamTruncated == _lastLocalPreviewPartial) {
      return;
    }
    _lastLocalPreview = combined;
    _lastLocalSegmentCount = _localCommittedSegments.length;
    _lastLocalPreviewPartial = _localStreamTruncated;
    if (combined.isNotEmpty) {
      service._emitPartial(
        this,
        combined,
        segments: _localCommittedSegments.isEmpty
            ? null
            : List<TranscriptSegment>.unmodifiable(_localCommittedSegments),
        draftText: _localDraftText.isEmpty ? null : _localDraftText,
        resultPartial: _localStreamTruncated,
      );
    }
  }

  String _localRequestContext() {
    if (!AsrLocalEngineProfile.supportsContext(profile)) return '';
    final base = AsrLocalEngineProfile.contextOf(profile);
    return buildLocalStreamContext(
      hotwords: base,
      previousText: _localCommittedText,
      maxBytes: AsrLocalEngineOptions.maxContextBytes,
    );
  }

  AsrBatchRequest _buildLocalRequest(
    AsrSecretBundle secret,
    Uint8List wav16k, {
    required AsrRequestPriority priority,
  }) {
    var effectiveProfile = profile;
    if (AsrLocalEngineProfile.supportsContext(profile)) {
      final context = _localRequestContext();
      effectiveProfile = profile.copyWith(
        options: <String, Object?>{
          ...profile.options,
          AsrLocalEngineOptions.optionRuntimeRequestContext: context,
        },
      );
    }
    return adapter.buildBatch(
      effectiveProfile,
      secret,
      wav16k: wav16k,
      priority: priority,
    );
  }

  void _observeLocalInference(int inferenceMs, int pcmBytes) {
    final audioMs = pcmBytes ~/ 32;
    if (audioMs <= 0) return;
    _localSegmenter?.observeInference(
      inferenceMs: inferenceMs,
      audioMs: audioMs,
    );
  }

  void _enqueueLocalSegment(Uint8List pcm16, int startMs, int endMs) {
    if (_finished ||
        _aborted ||
        _finalEmitted ||
        _localStreamIncomplete ||
        pcm16.isEmpty) {
      return;
    }
    _dropLocalDraft(emitCommitted: true);
    _localSegmentQueue.add((pcm16: pcm16, startMs: startMs, endMs: endMs));
    _pumpLocalSegmentQueue();
  }

  void _pumpLocalSegmentQueue() {
    if (_localSegmentLoopActive) return;
    _localSegmentLoopActive = true;
    final next = _localSegmentChain.then((_) => _drainLocalSegmentQueue());
    _localSegmentChain = next.catchError((Object _) {});
  }

  Future<void> _drainLocalSegmentQueue() async {
    try {
      while (_localSegmentQueue.isNotEmpty) {
        if (_aborted || _finalEmitted) return;
        final job = _localSegmentQueue.removeFirst();
        try {
          await _postLocalSegment(job);
        } catch (error) {
          _log('[ASR] local segment interrupted: $error');
        }
      }
    } finally {
      _localSegmentLoopActive = false;
    }
  }

  Future<void> _postLocalSegment(
    ({Uint8List pcm16, int startMs, int endMs}) job,
  ) async {
    if (_finished || _aborted || _finalEmitted) return;
    final secret = _secret;
    if (secret == null) return;
    final pcm16 = job.pcm16;
    final wav = buildWav16k(normalizePcm16ForLocalEngine(pcm16));
    var retriedLocal = false;
    while (true) {
      if (_finished || _aborted || _finalEmitted) return;
      final requestAbort = AsrRequestAbort();
      _localLiveAbort = requestAbort;
      bool stopped() =>
          _aborted || _finished || _finalEmitted || requestAbort.isAborted;
      try {
        final request = _buildLocalRequest(
          secret,
          wav,
          priority: AsrRequestPriority.live,
        );
        final stopwatch = Stopwatch()..start();
        Future<AsrHttpResult> sendChunk() =>
            service._httpClient.sendWithRetry(
              request,
              policy: retriedLocal
                  ? const AsrRetryPolicy(maxAttempts: 1)
                  : service._retryPolicy,
              timeout: Duration(milliseconds: profile.timeoutMs),
              abort: requestAbort,
              shouldStop: stopped,
              onRetry: (error, nextAttempt, delay) {
                _log(
                  '[ASR] 本地流式分段第 $nextAttempt 次尝试（${error.kind.name}'
                  '${error.statusCode == null ? '' : ' ${error.statusCode}'}，'
                  '等待 ${delay.inMilliseconds}ms）',
                );
              },
              sleep: (delay) => _sleepUnlessAborted(delay, requestAbort),
            );
        final response = await service._localEngineService.trackRequest(
          sendChunk,
        );
        stopwatch.stop();
        final reply = _parseAsrReply(adapter, response);
        if (stopped()) return;
        if (reply.truncated) _localStreamTruncated = true;
        _observeLocalInference(stopwatch.elapsedMilliseconds, pcm16.length);
        final text = reply.text;
        if (text.isNotEmpty) {
          _localCommittedText = joinAsrText(_localCommittedText, text);
          _localCommittedSegments = <TranscriptSegment>[
            ..._localCommittedSegments,
            TranscriptSegment(
              startMs: job.startMs < 0 ? 0 : job.startMs,
              endMs: job.endMs < job.startMs ? job.startMs : job.endMs,
              text: text,
            ),
          ];
        }
        _localDraftText = '';
        _emitLocalPreview();
        service._sessionReady(this);
        return;
      } on AsrRequestCancelledException {
        return;
      } on AsrProviderException catch (error) {
        if (stopped()) return;
        final l = AppL10n.current;
        final message = service._renderAsrErrorKey(error.error.userMessageKey);
        final safe = message.isEmpty ? l.settingsAsrErrorUnknown : message;
        _log(
          '[ASR] 本地流式分段失败 kind=${error.error.kind.name} '
          'code=${sanitizeAsrProviderCode(error.error.providerCode) ?? "-"} '
          'message=$safe',
        );
        if (!retriedLocal && _isRetryableLocalProviderError(error.error)) {
          retriedLocal = true;
          if (await _retryLocalEngineChunk()) continue;
          if (stopped()) return;
        }
        _localStreamIncomplete = true;
        if (error.error.kind == AsrProviderErrorKind.auth) {
          service._sessionAuthFailed(this, safe);
          unawaited(abort());
        } else if (error.error.kind == AsrProviderErrorKind.notEnabled ||
            error.error.kind == AsrProviderErrorKind.quota ||
            error.error.kind == AsrProviderErrorKind.invalidRequest ||
            error.error.kind == AsrProviderErrorKind.emptyAudio) {
          service._sessionBatchFailed(this, safe);
          service._emitError(this, error.error.userMessageKey);
          unawaited(abort());
        } else {
          service._sessionBatchFailed(this, safe);
          service._emitError(this, error.error.userMessageKey);
        }
        return;
      } on AsrTransportException catch (error) {
        if (stopped()) return;
        final safe = service._redactSensitive(error.message);
        _log('[ASR] 本地流式分段失败：$safe');
        if (!retriedLocal && !error.isAuth && error.isRetryable) {
          retriedLocal = true;
          if (await _retryLocalEngineChunk()) continue;
          if (stopped()) return;
        }
        _localStreamIncomplete = true;
        if (error.isAuth) {
          service._sessionAuthFailed(this, safe);
          unawaited(abort());
        } else {
          service._sessionBatchFailed(this, safe);
          service._emitError(this, 'batch_failed');
        }
        return;
      } catch (error) {
        if (stopped()) return;
        final safe = service._redactSensitive('$error');
        _log('[ASR] 本地流式分段异常：$safe');
        _localStreamIncomplete = true;
        service._sessionBatchFailed(this, safe);
        service._emitError(this, 'batch_failed');
        return;
      } finally {
        if (identical(_localLiveAbort, requestAbort)) _localLiveAbort = null;
      }
    }
  }

  void _startChunkTimer() {
    _chunkTimer?.cancel();
    final seconds = profile.chunkSeconds.clamp(
      AsrSettings.minChunkSeconds,
      AsrSettings.maxChunkSeconds,
    );
    _chunkTimer = Timer.periodic(Duration(seconds: seconds), (_) {
      _dispatchBatchChunk();
    });
  }

  void _dispatchBatchChunk() {
    if (_finished || _aborted || _finalEmitted) return;
    final raw = _batchBuffer.takeBytes();
    if (raw.isEmpty) return;
    if (_batchQueue.length >= _maxBatchPendingChunks) {
      final dropped = _batchQueue.removeFirst();
      if (_localEngineSourceProfile != null) _batchIncomplete = true;
      _log(
        '[ASR] 批量待发队列已满（上限 $_maxBatchPendingChunks 块），'
        '丢弃最旧未发分块（${dropped.length} 字节）',
      );
    }
    _batchQueue.add(raw);
    _pumpBatchQueue();
  }

  void _pumpBatchQueue() {
    if (_batchLoopActive) return;
    _batchLoopActive = true;
    final next = _batchChain.then((_) => _drainBatchQueue());
    _batchChain = next.catchError((Object _) {});
  }

  Future<void> _drainBatchQueue() async {
    try {
      while (_batchQueue.isNotEmpty) {
        if (_aborted || _finalEmitted) return;
        final raw = _batchQueue.removeFirst();
        try {
          await _postBatchChunk(raw);
        } catch (error) {
          _log('[ASR] 批量分块中断：$error');
        }
      }
    } finally {
      _batchLoopActive = false;
    }
  }

  Future<void> _sleepUnlessAborted(
    Duration delay,
    AsrRequestAbort abort,
  ) async {
    if (abort.isAborted || delay <= Duration.zero) return;
    final completer = Completer<void>();
    Timer? timer;
    var settled = false;
    void finish() {
      if (settled) return;
      settled = true;
      timer?.cancel();
      if (!completer.isCompleted) completer.complete();
    }

    timer = Timer(delay, finish);
    abort.whenAborted.then((_) => finish());
    await completer.future;
  }

  bool _isRetryableLocalProviderError(AsrProviderError error) {
    switch (error.kind) {
      case AsrProviderErrorKind.auth:
      case AsrProviderErrorKind.notEnabled:
      case AsrProviderErrorKind.quota:
      case AsrProviderErrorKind.invalidRequest:
      case AsrProviderErrorKind.emptyAudio:
        return false;
      case AsrProviderErrorKind.network:
      case AsrProviderErrorKind.timeout:
      case AsrProviderErrorKind.server:
      case AsrProviderErrorKind.unknown:
        return error.retryable ||
            error.kind == AsrProviderErrorKind.network ||
            error.kind == AsrProviderErrorKind.timeout ||
            error.kind == AsrProviderErrorKind.server ||
            error.kind == AsrProviderErrorKind.unknown;
    }
  }

  bool _localEngineRetryAllowed() {
    final source = _localEngineSourceProfile;
    if (source == null || _finished || _aborted || _finalEmitted) {
      return false;
    }
    // Service shutdown (not a take stop: the stop-phase flush still needs its
    // one retry) must never resurrect the helper. A profile switch or delete
    // changes the active profile before/while stopping the runtime.
    if (!service._started ||
        service._shuttingDown ||
        service._stopping != null) {
      return false;
    }
    final active = service._runtimeActiveProfile;
    if (active == null ||
        active.id != source.id ||
        !AsrLocalEngineProfile.matches(active)) {
      return false;
    }
    return AsrLocalEngineProfile.modelIdOf(active) ==
            AsrLocalEngineProfile.modelIdOf(source) &&
        AsrLocalEngineProfile.idleTimeoutSecondsOf(active) ==
            AsrLocalEngineProfile.idleTimeoutSecondsOf(source) &&
        active.language == source.language;
  }

  Future<bool> _retryLocalEngineChunk() async {
    final source = _localEngineSourceProfile;
    if (source == null || !_localEngineRetryAllowed()) return false;
    _log('[ASR] 本地引擎分块失败，重新解析端点后重试当前分块');
    final resolution = await service._resolveLocalEngineProfile(source);
    if (!_localEngineRetryAllowed()) return false;
    if (!resolution.ok) {
      _log('[ASR] 本地引擎重新解析失败：${resolution.failureKey}');
      return false;
    }
    profile = resolution.profile!;
    service._adoptLocalEngineRuntime(source, profile);
    return true;
  }

  Future<void> _postBatchChunk(Uint8List pcm16) async {
    if (_finished || _aborted || _finalEmitted) return;
    final secret = _secret;
    if (secret == null) return;
    final wav = buildWav16k(pcm16);
    var retriedLocal = false;
    while (true) {
      if (_finished || _aborted || _finalEmitted) return;
      final requestAbort = AsrRequestAbort();
      _batchAbort = requestAbort;
      bool stopped() =>
          _aborted || _finished || _finalEmitted || requestAbort.isAborted;
      try {
        final request = adapter.buildBatch(profile, secret, wav16k: wav);
        Future<AsrHttpResult> sendChunk() => service._httpClient.sendWithRetry(
          request,
          policy: retriedLocal
              ? const AsrRetryPolicy(maxAttempts: 1)
              : service._retryPolicy,
          timeout: Duration(milliseconds: profile.timeoutMs),
          abort: requestAbort,
          shouldStop: stopped,
          onRetry: (error, nextAttempt, delay) {
            _log(
              '[ASR] 批量分块第 $nextAttempt 次尝试（${error.kind.name}'
              '${error.statusCode == null ? '' : ' ${error.statusCode}'}，'
              '等待 ${delay.inMilliseconds}ms）',
            );
          },
          sleep: (delay) => _sleepUnlessAborted(delay, requestAbort),
        );
        final response = _localEngineSourceProfile != null
            ? await service._localEngineService.trackRequest(sendChunk)
            : await sendChunk();
        final reply = _parseAsrReply(adapter, response);
        if (stopped()) return;
        if (reply.truncated) _batchTruncated = true;
        if (reply.text.isNotEmpty) {
          _batchText = joinAsrText(_batchText, reply.text);
          service._emitPartial(
            this,
            _batchText,
            resultPartial: _batchTruncated,
          );
        }
        service._sessionReady(this);
        return;
      } on AsrRequestCancelledException {
        return;
      } on AsrProviderException catch (error) {
        if (stopped()) return;
        final l = AppL10n.current;
        final message = service._renderAsrErrorKey(error.error.userMessageKey);
        final safe = message.isEmpty ? l.settingsAsrErrorUnknown : message;
        _log(
          '[ASR] 批量分块失败 kind=${error.error.kind.name} '
          'code=${sanitizeAsrProviderCode(error.error.providerCode) ?? "-"} '
          'message=$safe',
        );
        if (_localEngineSourceProfile != null &&
            !retriedLocal &&
            _isRetryableLocalProviderError(error.error)) {
          retriedLocal = true;
          if (await _retryLocalEngineChunk()) continue;
          if (stopped()) return;
        }
        _batchIncomplete = true;
        if (error.error.kind == AsrProviderErrorKind.auth) {
          service._sessionAuthFailed(this, safe);
          unawaited(abort());
        } else if (error.error.kind == AsrProviderErrorKind.notEnabled ||
            error.error.kind == AsrProviderErrorKind.quota ||
            error.error.kind == AsrProviderErrorKind.invalidRequest ||
            error.error.kind == AsrProviderErrorKind.emptyAudio) {
          // Terminal provider rejection: stop uploading further chunks.
          service._sessionBatchFailed(this, safe);
          service._emitError(this, error.error.userMessageKey);
          unawaited(abort());
        } else {
          service._sessionBatchFailed(this, safe);
          service._emitError(this, error.error.userMessageKey);
        }
        return;
      } on AsrTransportException catch (error) {
        if (stopped()) return;
        final safe = service._redactSensitive(error.message);
        _log('[ASR] 批量分块失败：$safe');
        if (_localEngineSourceProfile != null &&
            !retriedLocal &&
            !error.isAuth &&
            error.isRetryable) {
          retriedLocal = true;
          if (await _retryLocalEngineChunk()) continue;
          if (stopped()) return;
        }
        _batchIncomplete = true;
        if (error.isAuth) {
          service._sessionAuthFailed(this, safe);
          unawaited(abort());
        } else {
          service._sessionBatchFailed(this, safe);
          service._emitError(this, 'batch_failed');
        }
        return;
      } catch (error) {
        if (stopped()) return;
        final safe = service._redactSensitive('$error');
        _log('[ASR] 批量分块异常：$safe');
        _batchIncomplete = true;
        service._sessionBatchFailed(this, safe);
        service._emitError(this, 'batch_failed');
        return;
      } finally {
        if (identical(_batchAbort, requestAbort)) _batchAbort = null;
      }
    }
  }

  void _openStreamSession({bool ignoreStopping = false}) {
    if (_finished || _aborted || _paused) return;
    if (_stopping && !ignoreStopping) return;
    final streamAdapter = _streamAdapter;
    final streamProfile = _streamProfile;
    final secret = _secret;
    if (streamAdapter == null || streamProfile == null || secret == null) {
      return;
    }
    final generation = ++_sessionGeneration;
    _streamReady = false;
    try {
      final out = AsrStreamOutput(
        onReady: () => _onStreamReady(generation),
        onPartial: (text) => _onStreamPartial(generation, text),
        onFinal: (text) => _onStreamFinal(generation, text),
        onError: (error) => _onStreamError(generation, error),
      );
      final AsrStreamSession session;
      if (streamAdapter is AsrOpenAiAdapter) {
        session = streamAdapter.openStreamWithContext(
          streamProfile,
          secret,
          out,
          token: token,
          fileId: fileId,
        );
      } else {
        session = streamAdapter.openStream(streamProfile, secret, out);
      }
      _session = session;
    } on AsrProviderException catch (error) {
      if (_stopping) {
        _log('[ASR] profile stream open failed while stopping');
        return;
      }
      _handleProviderError(generation, error.error);
    } catch (error) {
      final safe = service._redactSensitive('$error');
      _log('[ASR] profile stream open failed: $safe');
      if (_stopping) return;
      _handleProviderError(
        generation,
        const AsrProviderError(
          kind: AsrProviderErrorKind.network,
          userMessageKey: AsrErrorKeys.network,
          retryable: true,
        ),
      );
    }
  }

  void _onStreamReady(int generation) {
    if (generation != _sessionGeneration || _finished || _aborted) return;
    _streamReady = true;
    if (!_stopping) service._sessionReady(this);
    // Even while stopping, flush whatever PcmTap audio is still buffered so
    // the adapter's close() can include the tail (P1-4).
    final pending = _stream.takeWithDangling();
    if (pending.isEmpty) return;
    final session = _session;
    if (session == null) {
      _stream.add(pending);
      return;
    }
    try {
      session.sendPcm16(pending);
    } catch (error) {
      _log('[ASR] 补发云适配器流式缓冲失败：$error');
      _stream.add(pending);
      if (!_stopping) _scheduleReconnect('send flush failed');
    }
  }

  void _onStreamPartial(int generation, String raw) {
    if (generation != _sessionGeneration ||
        _finished ||
        _aborted ||
        _stopping) {
      return;
    }
    final segment = raw.trim();
    if (segment.isEmpty) return;
    // A valid server partial proves the connection works end to end; only
    // now reset the reconnect ladder so repeated handshake-then-error cycles
    // still exhaust after the bounded attempts.
    _reconnectAttempts = 0;
    final combined = joinAsrText(_textPrefix, segment);
    if (combined == _lastPartial) return;
    _lastPartial = combined;
    service._emitPartial(this, combined);
  }

  void _onStreamFinal(int generation, String raw) {
    if (generation != _sessionGeneration || _finished || _aborted) return;
    final trimmed = raw.trim();
    // Only a non-empty provider final proves the session worked end to end;
    // an empty final must not reset the reconnect ladder.
    if (trimmed.isNotEmpty) _reconnectAttempts = 0;
    final text = joinAsrText(_textPrefix, trimmed);
    if (_stopping) {
      _finalText = text;
      return;
    }
    // A provider final before the App asked to stop ends this provider
    // session; keep it as a prefix and continue the take on a fresh session.
    _textPrefix = text;
    _lastPartial = text;
    _scheduleReconnect('provider final');
  }

  void _onStreamError(int generation, AsrProviderError error) {
    if (generation != _sessionGeneration || _finished || _aborted) return;
    if (_stopping) return;
    _handleProviderError(generation, error);
  }

  void _handleProviderError(int generation, AsrProviderError error) {
    if (generation != _sessionGeneration || _finished || _aborted) return;
    final l = AppL10n.current;
    final message = service._renderAsrErrorKey(error.userMessageKey);
    final safeMessage = message.isEmpty ? l.settingsAsrErrorUnknown : message;
    final status = error.httpStatus;
    final handshakeDetail = status != null && status >= 100 && status <= 599
        ? l.asrErrorWsHandshakeHttp(status)
        : safeMessage;
    _log(
      '[ASR] profile stream error kind=${error.kind.name} '
      'http=${status ?? "-"} '
      'code=${sanitizeAsrProviderCode(error.providerCode) ?? "-"} '
      'message=$safeMessage detail=${service._redactSensitive(handshakeDetail)}',
    );
    if (error.kind == AsrProviderErrorKind.auth) {
      service._sessionAuthFailed(this, safeMessage);
      _cleanupSession();
      unawaited(abort());
      return;
    }
    if (error.kind == AsrProviderErrorKind.notEnabled ||
        (error.kind == AsrProviderErrorKind.quota && !error.retryable) ||
        error.kind == AsrProviderErrorKind.invalidRequest ||
        error.kind == AsrProviderErrorKind.emptyAudio) {
      service._sessionBatchFailed(this, safeMessage);
      service._emitError(this, error.userMessageKey);
      _cleanupSession();
      unawaited(abort());
      return;
    }
    if (error.retryable && !_stopping && !_paused) {
      _scheduleReconnect(safeMessage);
      return;
    }
    service._sessionLost(this, safeMessage);
    _cleanupSession();
    unawaited(abort());
  }

  void _scheduleReconnect(String reason) {
    if (_stopping || _finished || _aborted || _paused) return;
    // Keep the last confirmed partial as the prefix for the next provider
    // session so the reconnect never drops text that was already shown.
    if (_lastPartial.isNotEmpty) _textPrefix = _lastPartial;
    _cleanupSession();
    _streamReady = false;
    _reconnectAttempts++;
    if (_reconnectAttempts > _maxReconnectAttempts) {
      service._sessionLost(
        this,
        AppL10n.current.asrHealthReconnectExhausted(_maxReconnectAttempts),
      );
      unawaited(abort());
      return;
    }
    service._sessionRecovering(
      this,
      AppL10n.current.asrHealthReconnectingAttempt(
        _reconnectAttempts,
        _maxReconnectAttempts,
      ),
    );
    final delay = Duration(
      milliseconds: 250 * (1 << (_reconnectAttempts - 1)),
    );
    _log(
      '[ASR] 云适配器连接中断（$reason），${delay.inMilliseconds}ms 后重连',
    );
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(delay, () {
      if (_stopping || _finished || _aborted || _paused) return;
      _openStreamSession();
    });
  }

  void _cleanupSession() {
    _sessionGeneration++;
    _streamReady = false;
    final session = _session;
    _session = null;
    if (session != null) {
      if (session is AsrCancellableStreamSession) {
        unawaited(session.cancel().catchError((Object _) {}));
      } else {
        unawaited(session.close().catchError((Object _) {}));
      }
    }
  }

  /// Pause: close the provider stream so the idle socket/charge stops while
  /// keeping the take, accumulated prefix and buffered audio alive.
  void pause() {
    if (_finished || _aborted || _stopping || _paused) return;
    _paused = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    if (_localStreamMode) {
      _dropLocalDraft(emitCommitted: true);
      _localSegmenter?.flush();
      return;
    }
    if (!_lfasrBatchMode && !_batchMode) {
      _cleanupSession();
    } else if (_batchMode) {
      _chunkTimer?.cancel();
      _chunkTimer = null;
    }
  }

  /// Resume: reopen the provider stream for the same take. The reconnect
  /// ladder restarts from zero so a pause cannot permanently exhaust it.
  void resume() {
    if (_finished || _aborted || _stopping || !_paused) return;
    _paused = false;
    if (_localStreamMode) return;
    if (_lfasrBatchMode) return;
    if (_batchMode) {
      _startChunkTimer();
      return;
    }
    _reconnectAttempts = 0;
    if (_lastPartial.isNotEmpty) _textPrefix = _lastPartial;
    _cleanupSession();
    _openStreamSession();
  }

  // ── PcmTap loopback ──────────────────────────────────────────────────

  Future<void> _connectAudio() async {
    if (_finished || _stopping || _aborted) return;
    if (!PcmTap.clientMayConnect(pcmPort)) {
      // Never reach a foreign listener on the default port; keep the
      // reconnect ladder while this instance's own listener is not bound.
      _audioAttempts++;
      if (_audioAttempts == 1) {
        _log('[ASR] app PCM listener not bound; waiting');
      }
      _scheduleAudioReconnect();
      return;
    }
    try {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        pcmPort,
        timeout: connectTimeout,
      );
      if (_finished || _stopping || _aborted) {
        socket.destroy();
        return;
      }
      socket.setOption(SocketOption.tcpNoDelay, true);
      _audio = socket;
      _audioAttempts = 0;
      socket.listen(
        _onAudioData,
        onError: (Object error) => _onAudioGone(error),
        onDone: () => _onAudioGone(null),
        cancelOnError: false,
      );
    } catch (error) {
      _audioAttempts++;
      if (_audioAttempts == 1) {
        _log('[ASR] PcmTap 127.0.0.1:$pcmPort 暂不可用：$error');
      }
      _scheduleAudioReconnect();
    }
  }

  void _onAudioGone(Object? error) {
    try {
      _audio?.destroy();
    } catch (_) {}
    _audio = null;
    if (error != null) _log('[ASR] PcmTap 读取中断：$error');
    _scheduleAudioReconnect();
  }

  void _scheduleAudioReconnect() {
    _audioReconnect?.cancel();
    if (_finished || _stopping || _aborted) return;
    final shift = _audioAttempts > 4 ? 4 : _audioAttempts;
    final delay = Duration(milliseconds: 200 * (1 << shift));
    _audioReconnect = Timer(delay, () => unawaited(_connectAudio()));
  }

  /// Yields event-loop turns until no new loopback audio arrived for two
  /// consecutive turns (bounded), so audio the tap already wrote is read
  /// before the stop path destroys the socket.
  Future<void> _drainQueuedAudio() async {
    var lastBytes = _audioBytesReceived;
    var quietTurns = 0;
    for (var turn = 0; turn < 8; turn++) {
      await Future<void>.delayed(Duration.zero);
      if (_audioBytesReceived == lastBytes) {
        quietTurns++;
        if (quietTurns >= 2) return;
      } else {
        lastBytes = _audioBytesReceived;
        quietTurns = 0;
      }
    }
  }

  void _onAudioData(Uint8List data) {
    if (_finished || _aborted || data.isEmpty || _paused) return;
    _audioBytesReceived += data.length;
    if (_localStreamMode) {
      final segmenter = _localSegmenter;
      if (segmenter == null) return;
      final pcm16 = _downsampler.process(data);
      if (pcm16.isEmpty) return;
      segmenter.addPcm16(pcm16);
      return;
    }
    if (_lfasrBatchMode) {
      final pcm16 = _downsampler.process(data);
      if (pcm16.isEmpty) return;
      _lfasrPcm.add(pcm16);
      return;
    }
    if (_batchMode) {
      final pcm16 = _downsampler.process(data);
      if (pcm16.isEmpty) return;
      _batchBuffer.add(pcm16);
      return;
    }
    if (_streamNeeds48k) {
      // The local `/v1/stream` protocol consumes 48 kHz PCM16 directly.
      final session = _session;
      if (session != null && _streamReady) {
        try {
          session.sendPcm16(data);
        } catch (error) {
          _log('[ASR] 云适配器发送失败：$error');
          _stream.add(data);
          _scheduleReconnect('send failed');
        }
        return;
      }
      _stream.add(data);
      return;
    }
    final pcm16 = _downsampler.process(data);
    if (pcm16.isEmpty) return;
    final session = _session;
    if (session != null && _streamReady) {
      try {
        session.sendPcm16(pcm16);
      } catch (error) {
        _log('[ASR] 云适配器发送失败：$error');
        _stream.add(pcm16);
        _scheduleReconnect('send failed');
      }
      return;
    }
    _stream.add(pcm16);
  }

  // ── Stop / abort ─────────────────────────────────────────────────────

  @override
  Future<void> stop() {
    final existing = _stopFuture;
    if (existing != null) return existing;
    final operation = _stopInternal().whenComplete(() => _finished = true);
    _stopFuture = operation;
    return operation;
  }

  Future<void> _stopInternal() async {
    if (_aborted) {
      _completeLocalInit(_LocalInitOutcome.aborted);
      _finished = true;
      _reportDone();
      return;
    }
    _stopping = true;
    // Whether the local engine cold start had not finished when this stop
    // arrived. Such a take only reaches ready health if it completes with a
    // final through the stop-wait path below.
    final stoppedBeforeLocalReady = _localEngineColdStart && !_localStreamMode;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _chunkTimer?.cancel();
    _chunkTimer = null;

    if (tailDrain > Duration.zero) {
      await Future<void>.delayed(tailDrain);
    }
    // Let bytes already queued on the loopback socket reach _onAudioData
    // before the socket is destroyed (also when no tail-drain delay is set).
    await _drainQueuedAudio();
    _audioReconnect?.cancel();
    _audioReconnect = null;
    final audio = _audio;
    _audio = null;
    try {
      audio?.destroy();
    } catch (_) {}

    if (_aborted) {
      _completeLocalInit(_LocalInitOutcome.aborted);
      _finished = true;
      _reportDone();
      return;
    }

    if (_localEngineColdStart && !_terminalReported && !_localStreamMode) {
      // Audio intake is stopped (the socket is gone and cached audio is
      // frozen), but the local engine cold start may still be resolving. Wait
      // for it within the bounded stop-wait budget instead of aborting the
      // initialisation, then let the cached audio reach inference normally.
      final completer = _localInitCompleter;
      _LocalInitOutcome? outcome = _localInitOutcome;
      if (completer != null && !completer.isCompleted) {
        try {
          outcome = await completer.future.timeout(
            service._localEngineStopWaitTimeout,
          );
        } on TimeoutException {
          outcome = null;
        }
      }
      if (_aborted) {
        _completeLocalInit(_LocalInitOutcome.aborted);
        _finished = true;
        _reportDone();
        return;
      }
      if (!_localStreamMode) {
        if (outcome == _LocalInitOutcome.failed ||
            outcome == _LocalInitOutcome.aborted) {
          // A resolution failure already emitted its error and an aborted
          // initialisation emits nothing; never emit an empty final.
          _finished = true;
          _reportDone();
          return;
        }
        // An expired budget (outcome null) or a ready init without a wired
        // stream reports the bounded stop-wait failure exactly once.
        _failLocalEngineStopWait();
        _finished = true;
        _reportDone();
        return;
      }
      // The local stream became ready inside the budget: fall through to the
      // normal local stream stop below and transcribe the cached audio.
    }

    if (_lfasrBatchMode && _streamAdapter == null) {
      await _stopLfasrBatch();
    } else if (_localStreamMode) {
      await _stopLocalStream();
      if (stoppedBeforeLocalReady &&
          _finalEmitted &&
          !_aborted &&
          !_terminalReported) {
        // The cached audio was transcribed successfully after the stop: the
        // engine is healthy again and the previous failure detail is stale.
        service._sessionStopWaitReady(this);
      }
    } else if (_batchMode) {
      await _stopBatch();
    } else {
      await _stopStream();
    }
    _finished = true;
    _reportDone();
  }

  Future<void> _stopStream() async {
    final hasPending =
        _stream.bufferedBytes > 0 || _stream.danglingByte != null;
    if (_session == null && hasPending && !_paused && !_aborted) {
      // Stop arrived during reconnect backoff: open one fresh session now so
      // the residual audio is flushed instead of dropped.
      _reconnectTimer?.cancel();
      _reconnectTimer = null;
      _openStreamSession(ignoreStopping: true);
    }
    final session = _session;
    if (session != null) {
      // Flush the adapter-outer buffer before close so audio buffered during
      // handshake/reconnect is still sent as the final tail.
      final pending = _stream.takeWithDangling();
      if (pending.isNotEmpty) {
        try {
          session.sendPcm16(pending);
        } catch (error) {
          _log('[ASR] 停止前补发尾部音频失败：$error');
        }
      }
      try {
        await session.close().timeout(finalTimeout);
      } on TimeoutException {
        _log(
          '[ASR] final 超时（${finalTimeout.inMilliseconds}ms），'
          '使用本地草稿兜底',
        );
      } catch (error) {
        _log('[ASR] 云适配器关闭异常：$error');
      }
      _session = null;
      _sessionGeneration++;
      _streamReady = false;
    }
    if (_aborted) return;
    final text = _finalText ?? _lastPartial;
    _emitFinalOnce(text);
  }

  Future<void> _stopLocalStream() async {
    _dropLocalDraft(emitCommitted: false);
    _localSegmenter?.flush();
    try {
      await _localSegmentChain.timeout(finalTimeout);
    } on TimeoutException {
      _log('[ASR] 等待本地流式分段超时，标记转写不完整');
      _localStreamIncomplete = true;
    } catch (_) {}
    if (_terminalReported || _aborted) return;
    if (_localStreamIncomplete) {
      _localLiveAbort?.abort();
      final l = AppL10n.current;
      service._sessionBatchFailed(
        this,
        l.settingsAsrErrorLocalTranscriptionIncomplete,
      );
      _emitErrorOnce(AsrErrorKeys.localTranscriptionIncomplete);
      return;
    }
    _emitFinalOnce(
      _localCommittedText,
      segments: _localCommittedSegments.isEmpty
          ? null
          : List<TranscriptSegment>.unmodifiable(_localCommittedSegments),
      resultPartial: _localStreamTruncated,
    );
  }

  Future<void> _stopBatch() async {
    _chunkTimer?.cancel();
    _chunkTimer = null;
    try {
      await _batchChain.timeout(finalTimeout);
    } on TimeoutException {
      _log('[ASR] 等待批量分块超时，继续发送尾块');
      if (_localEngineSourceProfile != null) _batchIncomplete = true;
    } catch (_) {}
    if (_aborted) return;
    final tail = _batchBuffer.takeBytes();
    if (tail.isNotEmpty) {
      _dispatchBatchChunkForTail(tail);
      try {
        await _batchChain.timeout(finalTimeout);
      } on TimeoutException {
        _log('[ASR] 尾块转写超时，标记转写不完整');
        if (_localEngineSourceProfile != null) _batchIncomplete = true;
      } catch (_) {}
      if (_aborted) return;
    }
    if (_localEngineSourceProfile != null && _batchIncomplete) {
      _batchAbort?.abort();
      final l = AppL10n.current;
      service._sessionBatchFailed(
        this,
        l.settingsAsrErrorLocalTranscriptionIncomplete,
      );
      service._emitError(this, AsrErrorKeys.localTranscriptionIncomplete);
      return;
    }
    _emitFinalOnce(_batchText, resultPartial: _batchTruncated);
  }

  void _dispatchBatchChunkForTail(Uint8List raw) {
    _batchQueue.add(raw);
    _pumpBatchQueue();
  }

  Duration _lfasrFinalBudget(Uint8List pcm) {
    final audioMs = (pcm.length ~/ 2) * 1000 ~/ 16000;
    final audioDuration = Duration(milliseconds: audioMs);
    final processingFloor = audioDuration ~/ 4;
    final processing = processingFloor > const Duration(seconds: 60)
        ? processingFloor
        : const Duration(seconds: 60);
    // Polling budget: 100 polls × 2 s + two request timeouts + scheduling
    // overhead (matches AsrXfyunLfasrAdapter's own total budget).
    const pollBudget = Duration(seconds: 235);
    return processing + pollBudget;
  }

  Future<void> _stopLfasrBatch() async {
    final secret = _secret;
    if (secret == null) {
      _emitFinalOnce('');
      return;
    }
    final pcm = _lfasrPcm.takeBytes();
    if (pcm.isEmpty) {
      _emitFinalOnce('');
      return;
    }
    final AsrXfyunLfasrAdapter lfasr = adapter is AsrXfyunLfasrAdapter
        ? adapter as AsrXfyunLfasrAdapter
        : const AsrXfyunLfasrAdapter();
    // A live take always uses the LFASR batch endpoint when no IAT key is
    // available; `fileMode: auto` would otherwise reject a short take because
    // the IAT path requires `apiKey`.
    final batchProfile = profile.copyWith(
      options: <String, Object?>{
        ...profile.options,
        'fileMode': AsrXfyunLfasrAdapter.fileModeLfasr,
      },
    );
    final abort = AsrRequestAbort();
    _lfasrAbort = abort;
    final budget = _lfasrFinalBudget(pcm);
    // Hand the outer budget to the adapter and derive the poll count from the
    // remaining time after two per-request timeouts and scheduling slack.
    final perRequest = Duration(milliseconds: profile.timeoutMs);
    final fixedOverhead = perRequest * 2 + const Duration(seconds: 5);
    final pollBudget = budget > fixedOverhead
        ? budget - fixedOverhead
        : Duration.zero;
    const pollInterval = Duration(seconds: 2);
    final derivedMaxPolls =
        pollBudget.inMilliseconds ~/ pollInterval.inMilliseconds;
    final maxPollCount = derivedMaxPolls < 1 ? 1 : derivedMaxPolls;
    var settled = false;
    var failed = false;
    final operation = () async {
      try {
        final result = await lfasr.transcribeFile(
          batchProfile,
          secret,
          buildWav16k(pcm),
          client: service._httpClient,
          pollInterval: pollInterval,
          maxPollCount: maxPollCount,
          abort: abort,
          retryPolicy: service._retryPolicy,
          totalTimeout: budget,
        );
        if (_aborted || settled) return;
        _finalText = result.text;
      } on AsrRequestCancelledException {
        if (_aborted || settled) return;
        final l = AppL10n.current;
        settled = true;
        failed = true;
        service._sessionBatchFailed(this, l.settingsAsrErrorTimeout);
        service._emitError(this, AsrErrorKeys.timeout);
      } on AsrProviderException catch (error) {
        if (_aborted || settled) return;
        final l = AppL10n.current;
        final message = service._renderAsrErrorKey(error.error.userMessageKey);
        final safe = message.isEmpty ? l.settingsAsrErrorUnknown : message;
        _log(
          '[ASR] LFASR final failed kind=${error.error.kind.name} '
          'code=${sanitizeAsrProviderCode(error.error.providerCode) ?? "-"} '
          'message=$safe',
        );
        settled = true;
        failed = true;
        service._sessionBatchFailed(this, safe);
        service._emitError(this, error.error.userMessageKey);
      } on AsrTransportException catch (error) {
        if (_aborted || settled) return;
        final safe = service._redactSensitive(error.message);
        _log('[ASR] LFASR final transport failed: $safe');
        settled = true;
        failed = true;
        service._sessionBatchFailed(this, safe);
        service._emitError(this, 'batch_failed');
      } catch (error) {
        if (_aborted || settled) return;
        final safe = service._redactSensitive('$error');
        _log('[ASR] LFASR final failed: $safe');
        settled = true;
        failed = true;
        service._sessionBatchFailed(this, safe);
        service._emitError(this, 'batch_failed');
      }
    }();
    _lfasrStopFuture = operation;
    try {
      await operation.timeout(budget);
      settled = true;
    } on TimeoutException {
      settled = true;
      failed = true;
      abort.abort();
      _log(
        '[ASR] 文件转写 final 超时（${budget.inMilliseconds}ms），'
        '报告超时错误',
      );
      final l = AppL10n.current;
      service._sessionBatchFailed(this, l.settingsAsrErrorTimeout);
      service._emitError(this, AsrErrorKeys.timeout);
    }
    if (_aborted || failed) return;
    _emitFinalOnce(_finalText ?? '');
  }

  @override
  Future<void> abort() async {
    if (_finished) {
      _completeLocalInit(_LocalInitOutcome.aborted);
      _reportDone();
      return;
    }
    _aborted = true;
    _stopping = true;
    _finished = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _chunkTimer?.cancel();
    _chunkTimer = null;
    _audioReconnect?.cancel();
    _audioReconnect = null;
    _batchAbort?.abort();
    _lfasrAbort?.abort();
    _localLiveAbort?.abort();
    _localDraftGeneration++;
    _pendingDraftPcm = null;
    _localDraftAbort?.abort();
    _localDraftAbort = null;
    _localSegmenter = null;
    _localSegmentQueue.clear();
    _localCommittedSegments = <TranscriptSegment>[];
    final audio = _audio;
    _audio = null;
    try {
      audio?.destroy();
    } catch (_) {}
    _sessionGeneration++;
    final session = _session;
    _session = null;
    if (session != null) {
      try {
        if (session is AsrCancellableStreamSession) {
          await session.cancel().timeout(finalTimeout);
        } else {
          await session.close().timeout(finalTimeout);
        }
      } catch (_) {}
    }
    final lfasrFuture = _lfasrStopFuture;
    if (lfasrFuture != null) {
      // The upload/poll future may not support cancellation; just let it
      // finish in the background. Its result is ignored once aborted.
      unawaited(lfasrFuture.catchError((Object _) {}));
    }
    // Wake a stop that is waiting for the local engine cold start.
    _completeLocalInit(_LocalInitOutcome.aborted);
    _reportDone();
  }

  void _emitFinalOnce(
    String text, {
    List<TranscriptSegment>? segments,
    bool resultPartial = false,
  }) {
    if (_finalEmitted || _aborted || _terminalReported) return;
    _finalEmitted = true;
    _batchAbort?.abort();
    _localLiveAbort?.abort();
    _localDraftGeneration++;
    _pendingDraftPcm = null;
    _localDraftAbort?.abort();
    _localDraftAbort = null;
    service._emitFinal(
      this,
      text,
      segments: segments,
      resultPartial: resultPartial,
    );
  }

  /// Emits one stop-time terminal error for this take, at most once.
  void _emitErrorOnce(String code) {
    if (_terminalReported || _aborted || _finalEmitted) return;
    _terminalReported = true;
    service._emitError(this, code);
  }

  /// Reports that the bounded stop wait expired before the local engine was
  /// ready. The cached audio is not uploaded; the recording file is kept and
  /// the user can transcribe it again from its detail page.
  void _failLocalEngineStopWait() {
    final l = AppL10n.current;
    service._sessionBatchFailed(this, l.settingsAsrErrorLocalEngineNotReady);
    _emitErrorOnce(AsrErrorKeys.localEngineNotReady);
    _localStreamIncomplete = true;
    _finished = true;
    _completeLocalInit(_LocalInitOutcome.failed);
  }

  void _completeLocalInit(_LocalInitOutcome outcome) {
    final completer = _localInitCompleter;
    if (completer == null || completer.isCompleted) return;
    _localInitOutcome = outcome;
    completer.complete(outcome);
  }

  void _reportDone() {
    if (_doneReported) return;
    _doneReported = true;
    if (_localEngineSourceProfile != null) {
      service._releaseLocalEngineKeepReady();
    }
    service._onSessionDone(token);
  }
}
