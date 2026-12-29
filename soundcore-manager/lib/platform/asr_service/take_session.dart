part of '../asr_service.dart';

/// Common handle used by the service for legacy and profile take sessions.
abstract interface class _TakeSessionHandle {
  int get token;
  int? get fileId;
  set fileId(int? value);
  bool get isStopping;
  String get transportLabel;
  Future<void> start();
  Future<void> stop();
  Future<void> abort();
}

/// One WebSocket or batch session per App take.
///
/// Owns a fresh TCP connection to the PcmTap loopback port. The connection is
/// drained before `stop` is sent so the device's last buffered frames reach the
/// service; the session then waits for the server final (stream) or flushes the
/// remaining WAV chunk (batch), with a bounded local-final fallback.
class _TakeSession implements _TakeSessionHandle {
  _TakeSession({
    required this.service,
    required this.token,
    required this.fileId,
    required this.mode,
    required this.endpoint,
    required this.apiKey,
    required this.settings,
    required this.pcmPort,
    required this.tailDrain,
    required this.finalTimeout,
    required this.maxBatchPendingChunks,
    required this.connectTimeout,
    required this.retryPolicy,
    required this.maxStreamBufferBytes,
    required this.log,
  }) {
    _stream = Pcm16StreamBuffer(
      maxBytes: maxStreamBufferBytes,
      onOverflow: (_) =>
          log('[ASR] 流式缓冲超过 $maxStreamBufferBytes 字节，丢弃旧音频'),
    );
  }

  final AsrService service;
  @override
  final int token;
  @override
  int? fileId;
  _Transport mode;
  final AsrEndpoint endpoint;
  final String? apiKey;
  final AsrSettings settings;
  final int pcmPort;
  final Duration tailDrain;
  final Duration finalTimeout;

  /// Bound on chunks that are queued but not uploading yet (one chunk may be
  /// in flight on top of the queue).
  final int maxBatchPendingChunks;
  final Duration connectTimeout;
  final AsrRetryPolicy retryPolicy;
  final int maxStreamBufferBytes;
  final void Function(String message) log;

  bool _stopping = false;
  bool _finished = false;
  bool _aborted = false;
  Future<void>? _stopFuture;

  // Audio (PcmTap loopback).
  Socket? _audio;
  Timer? _audioReconnect;
  int _audioAttempts = 0;

  // Stream transport.
  AsrWebSocketConnection? _ws;
  StreamSubscription<Object?>? _wsSub;
  Timer? _reconnectTimer;
  int _reconnectAttempts = 0;
  static const int _maxReconnectAttempts = 3;
  late final Pcm16StreamBuffer _stream;
  String _textPrefix = '';
  String _lastPartial = '';
  String? _finalText;
  bool _finalEmitted = false;
  Completer<String?>? _finalCompleter;

  // Batch transport.
  Timer? _chunkTimer;
  final BytesBuilder _batchBuffer = BytesBuilder(copy: false);
  final AsrDownsampler48to16 _downsampler = AsrDownsampler48to16();
  String _batchText = '';

  /// Chunks waiting to upload, oldest first.
  ///
  /// Bounded by [maxBatchPendingChunks]: at most that many chunks are queued,
  /// plus the one already uploading. A slow service must not let 48 kHz PCM
  /// chunks accumulate for the whole recording; when the bound is reached the
  /// oldest queued chunk is dropped (and logged) so the newest audio keeps its
  /// place, including the stop-time tail.
  final Queue<List<int>> _pendingPosts = Queue<List<int>>();
  bool _postLoopActive = false;
  Future<void> _postChain = Future<void>.value();
  AsrRequestAbort? _batchAbort;

  @override
  bool get isStopping => _stopping || _finished || _aborted;

  @override
  String get transportLabel {
    final l = AppL10n.current;
    return mode == _Transport.stream
        ? l.asrConfigModeStream
        : l.asrConfigModeBatch;
  }

  @override
  Future<void> start() async {
    unawaited(_connectAudio());
    if (mode == _Transport.stream) {
      final connected = await _connectStream(initial: true);
      if (!connected && mode == _Transport.batch && !_finished) {
        _startBatch();
      }
      return;
    }
    _startBatch();
  }

  // ── PcmTap loopback ──────────────────────────────────────────────────

  Future<void> _connectAudio() async {
    if (_finished || _stopping) return;
    if (!PcmTap.clientMayConnect(pcmPort)) {
      // Never reach a foreign listener on the default port; keep the
      // reconnect ladder while this instance's own listener is not bound.
      _audioAttempts++;
      if (_audioAttempts == 1) {
        log('[ASR] app PCM listener not bound; waiting');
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
      if (_finished || _stopping) {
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
        log('[ASR] PcmTap 127.0.0.1:$pcmPort 暂不可用：$error');
      }
      _scheduleAudioReconnect();
    }
  }

  void _onAudioGone(Object? error) {
    try {
      _audio?.destroy();
    } catch (_) {}
    _audio = null;
    if (error != null) log('[ASR] PcmTap 读取中断：$error');
    _scheduleAudioReconnect();
  }

  void _scheduleAudioReconnect() {
    _audioReconnect?.cancel();
    if (_finished || _stopping) return;
    final shift = _audioAttempts > 4 ? 4 : _audioAttempts;
    final delay = Duration(milliseconds: 200 * (1 << shift));
    _audioReconnect = Timer(delay, () => unawaited(_connectAudio()));
  }

  void _onAudioData(Uint8List data) {
    if (_finished || data.isEmpty) return;
    if (mode == _Transport.batch) {
      _batchBuffer.add(data);
      return;
    }
    final ws = _ws;
    if (ws != null && ws.isOpen) {
      Object? sendError;
      final sent = _stream.sendOrdered((bytes) {
        try {
          ws.sendBytes(bytes);
        } catch (error) {
          sendError = error;
          rethrow;
        }
      }, data);
      if (!sent) {
        log('[ASR] 流式发送失败：${sendError ?? 'unknown'}');
      }
      return;
    }
    _stream.add(data);
  }

  // ── Stream ───────────────────────────────────────────────────────────

  Future<bool> _connectStream({required bool initial}) async {
    if (_finished || _stopping) return false;
    final uri = endpoint.streamUri(
      model: settings.model,
      language: settings.language,
    );
    try {
      final ws = await AsrWebSocketConnection.connect(
        uri,
        bearer: apiKey,
        timeout: settings.timeout,
      );
      if (_finished || _stopping) {
        await ws.close();
        return false;
      }
      _ws = ws;
      _wsSub = ws.messages.listen(
        _onWsData,
        onError: _onWsError,
        onDone: _onWsDone,
        cancelOnError: false,
      );
      ws.sendText(<String, Object?>{
        'type': 'start',
        'token': token,
        if (fileId != null) 'fileId': fileId,
      });
      final pending = _stream.takeWithDangling();
      if (pending.isNotEmpty) {
        try {
          ws.sendBytes(pending);
        } catch (error) {
          log('[ASR] 补发流式缓冲失败：$error');
          _stream.add(pending);
        }
      }
      _reconnectAttempts = 0;
      service._sessionReady(this);
      return true;
    } on AsrTransportException catch (error) {
      if (error.isAuth) {
        service._sessionAuthFailed(this, error.message);
        await _finishWithoutFinal();
        return false;
      }
      if (initial && settings.mode == AsrMode.auto) {
        _downgradeToBatch(error.message);
        return false;
      }
      _scheduleReconnect(error.message);
      return false;
    } catch (error) {
      if (initial && settings.mode == AsrMode.auto) {
        _downgradeToBatch('$error');
        return false;
      }
      _scheduleReconnect('$error');
      return false;
    }
  }

  /// Auto-mode fallback at the take start. Audio buffered while the WS
  /// handshake was in flight is replayed into the first batch window.
  void _downgradeToBatch(String reason) {
    mode = _Transport.batch;
    final buffered = _stream.takeWithDangling();
    if (buffered.isNotEmpty) _batchBuffer.add(buffered);
    service._noteAutoDowngrade(reason);
  }

  void _onWsData(Object? data) {
    if (_finished) return;
    if (data is! String) {
      log('[ASR] 忽略非文本帧');
      return;
    }
    AsrServerMessage? message;
    try {
      message = AsrServerMessage.tryParse(jsonDecode(data));
    } on FormatException {
      message = null;
    }
    if (message == null) {
      log('[ASR] 忽略无法解析的服务端消息');
      return;
    }
    if (message.token != null && message.token != token) {
      log('[ASR] 忽略 token 不匹配的消息');
      return;
    }
    switch (message.type) {
      case 'ready':
        service._sessionReady(this);
        break;
      case 'partial':
        _handlePartial(message);
        break;
      case 'final':
        _handleFinal(message);
        break;
      case 'error':
        _handleServerError(message);
        break;
      default:
        log('[ASR] 忽略未知消息类型 ${message.type}');
    }
  }

  void _handlePartial(AsrServerMessage message) {
    final segment = (message.text ?? '').trim();
    if (segment.isEmpty) return;
    final combined = _joinText(_textPrefix, segment);
    _lastPartial = combined;
    service._emitPartial(this, combined);
  }

  void _handleFinal(AsrServerMessage message) {
    final text = _joinText(_textPrefix, (message.text ?? '').trim());
    if (!_stopping) {
      // A final before the App asked to stop is a protocol anomaly. Keep the
      // text as a prefix and let the reconnect path continue the same take
      // rather than publishing a premature final.
      _textPrefix = text;
      _lastPartial = text;
      log('[ASR] 收到提前 final，作为重连前缀保留');
      return;
    }
    _finalText = text;
    final completer = _finalCompleter;
    if (completer != null && !completer.isCompleted) completer.complete(text);
    _emitFinalOnce(text);
  }

  void _handleServerError(AsrServerMessage message) {
    final code = message.code ?? 'asr_error';
    if (code == 'auth_failed' ||
        code == 'unauthorized' ||
        code == 'forbidden') {
      service._sessionAuthFailed(
        this,
        AppL10n.current.asrHealthAuthFailedCode(code),
      );
      unawaited(_finishWithoutFinal());
      return;
    }
    service._emitError(this, code);
  }

  void _onWsError(Object error) {
    log('[ASR] WebSocket 错误：$error');
    // `onDone` follows on every WebSocket failure and owns the reconnect path.
  }

  void _onWsDone() {
    if (_finished) return;
    _ws = null;
    _wsSub?.cancel();
    _wsSub = null;
    if (_stopping) {
      final completer = _finalCompleter;
      if (completer != null && !completer.isCompleted) completer.complete(null);
      return;
    }
    if (_lastPartial.isNotEmpty) _textPrefix = _lastPartial;
    _scheduleReconnect('WebSocket 关闭');
  }

  void _scheduleReconnect(String reason) {
    if (_stopping || _finished) return;
    _reconnectAttempts++;
    if (_reconnectAttempts > _maxReconnectAttempts) {
      service._sessionLost(
        this,
        AppL10n.current.asrHealthReconnectExhausted(_maxReconnectAttempts),
      );
      unawaited(_finishWithoutFinal());
      return;
    }
    service._sessionRecovering(
      this,
      AppL10n.current.asrHealthReconnectingAttempt(
        _reconnectAttempts,
        _maxReconnectAttempts,
      ),
    );
    final delay = Duration(milliseconds: 250 * (1 << (_reconnectAttempts - 1)));
    log('[ASR] 连接中断（$reason），${delay.inMilliseconds}ms 后重连');
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(delay, () {
      if (_stopping || _finished || _ws != null) return;
      unawaited(_connectStream(initial: false));
    });
  }

  // ── Batch ────────────────────────────────────────────────────────────

  void _startBatch() {
    if (_finished || _stopping) return;
    _chunkTimer?.cancel();
    final seconds = settings.chunkSeconds.clamp(
      AsrSettings.minChunkSeconds,
      AsrSettings.maxChunkSeconds,
    );
    _chunkTimer = Timer.periodic(Duration(seconds: seconds), (_) {
      _dispatchChunk();
    });
    service._sessionReady(this);
  }

  void _dispatchChunk() {
    if (_finished) return;
    final raw = _batchBuffer.takeBytes();
    if (raw.isEmpty) return;
    _enqueuePost(raw);
  }

  void _enqueuePost(List<int> raw) {
    if (_aborted || _finalEmitted) return;
    if (_pendingPosts.length >= maxBatchPendingChunks) {
      // Keep the queue bounded: drop the oldest chunk that has not started
      // uploading. The in-flight chunk was already taken off the queue and is
      // never withdrawn; the log line explains the missing text from a field
      // report.
      final dropped = _pendingPosts.removeFirst();
      log(
        '[ASR] 批量待发队列已满（上限 $maxBatchPendingChunks 块），'
        '丢弃最旧未发分块（${dropped.length} 字节）',
      );
    }
    _pendingPosts.add(raw);
    _pumpPostQueue();
  }

  /// Starts one sequential upload loop if none is running.
  ///
  /// The loop stays active while chunks are queued, so at most one request is
  /// ever in flight and the upload order matches the audio order.
  void _pumpPostQueue() {
    if (_postLoopActive) return;
    _postLoopActive = true;
    final next = _postChain.then((_) => _drainPostQueue());
    _postChain = next.catchError((Object _) {});
  }

  Future<void> _drainPostQueue() async {
    try {
      while (_pendingPosts.isNotEmpty) {
        // An aborted session must not upload anything else, including a tail
        // that was still queued when the stop began.
        if (_aborted || _finalEmitted) return;
        final raw = _pendingPosts.removeFirst();
        try {
          await _postChunk(raw);
        } catch (error) {
          // _postChunk contains network errors itself; this keeps a
          // processing error from stranding the rest of the queue.
          log('[ASR] 批量分块中断：$error');
        }
      }
    } finally {
      _postLoopActive = false;
    }
  }

  Future<void> _sleepForRetry(Duration delay, AsrRequestAbort abort) {
    if (abort.isAborted || delay <= Duration.zero) {
      return Future<void>.value();
    }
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
    return completer.future;
  }

  Future<void> _postChunk(List<int> raw) async {
    if (_finished || _aborted || _finalEmitted) return;
    final pcm16 = _downsampler.process(raw);
    if (pcm16.isEmpty) return;
    final wav = buildWav16k(pcm16);
    final abort = AsrRequestAbort();
    _batchAbort = abort;
    bool stopped() => _aborted || _finished || _finalEmitted || abort.isAborted;
    try {
      final text = await retryPolicy.run<String>(
        () {
          if (stopped()) throw const AsrRequestCancelledException();
          if (settings.protocol == AsrApiProtocol.inference) {
            return service._httpClient.transcribeInferenceWav(
              endpoint.inferenceUri,
              wavBytes: wav,
              bearer: apiKey,
              language: settings.language,
              timeout: settings.timeout,
              abort: abort,
            );
          }
          return service._httpClient.transcribeWav(
            endpoint.transcriptionsUri,
            wavBytes: wav,
            bearer: apiKey,
            model: settings.model,
            language: settings.language,
            timeout: settings.timeout,
            abort: abort,
          );
        },
        shouldStop: stopped,
        onRetry: (error, nextAttempt, delay) {
          final status = error.statusCode;
          log(
            '[ASR] 批量分块第 $nextAttempt 次尝试（${error.kind.name}'
            '${status == null ? '' : ' $status'}，等待 ${delay.inMilliseconds}ms）',
          );
        },
        sleep: (delay) => _sleepForRetry(delay, abort),
      );
      // The stop may have escalated to abort() or emitted the final while
      // this upload was in flight. The result then belongs to a dead session:
      // no partial, no health callback, no final.
      if (stopped()) return;
      if (text.isNotEmpty) {
        _batchText = _joinText(_batchText, text);
        service._emitPartial(this, _batchText);
      }
      service._onBatchUploadVerified();
      service._sessionReady(this);
    } on AsrRequestCancelledException {
      return;
    } on AsrTransportException catch (error) {
      if (stopped()) return;
      log('[ASR] 批量分块失败：${error.message}');
      if (error.isAuth) {
        service._sessionAuthFailed(this, error.message);
        await _finishWithoutFinal();
      } else {
        service._sessionBatchFailed(this, error.message);
        service._emitError(this, 'batch_failed');
      }
    } catch (error) {
      if (stopped()) return;
      log('[ASR] 批量分块异常：$error');
      service._sessionBatchFailed(this, '$error');
      service._emitError(this, 'batch_failed');
    } finally {
      if (identical(_batchAbort, abort)) _batchAbort = null;
    }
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
      _finished = true;
      service._onSessionDone(token);
      return;
    }
    _stopping = true;
    _chunkTimer?.cancel();
    _chunkTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;

    // Drain the PcmTap loopback tail before telling the service to stop. The
    // bridge/tap path is already ~1.5 s behind the device, so the last frames
    // are typically still queued here when the transport ends.
    if (tailDrain > Duration.zero) {
      await Future<void>.delayed(tailDrain);
    }
    _audioReconnect?.cancel();
    _audioReconnect = null;
    final audio = _audio;
    _audio = null;
    try {
      audio?.destroy();
    } catch (_) {}

    if (_aborted) {
      _finished = true;
      service._onSessionDone(token);
      return;
    }

    if (mode == _Transport.stream) {
      await _stopStream();
    } else {
      await _stopBatch();
    }
    _finished = true;
    service._onSessionDone(token);
  }

  Future<void> _stopStream() async {
    final ws = _ws;
    String text;
    if (ws != null && ws.isOpen) {
      final completer = _finalCompleter ??= Completer<String?>();
      try {
        ws.sendText(<String, Object?>{'type': 'stop', 'token': token});
      } catch (error) {
        log('[ASR] 发送 stop 失败：$error');
      }
      String? received;
      try {
        received = await completer.future.timeout(finalTimeout);
      } on TimeoutException {
        log(
          '[ASR] final 超时（${finalTimeout.inMilliseconds}ms），'
          '使用本地草稿兜底',
        );
        received = null;
      }
      _wsSub?.cancel();
      _wsSub = null;
      _ws = null;
      await ws.close();
      // abort() completed the final wait; the take is gone and must not get
      // the local fallback final either.
      if (_aborted) return;
      text = received ?? _finalText ?? _lastPartial;
    } else {
      text = _finalText ?? _lastPartial;
    }
    _emitFinalOnce(text);
  }

  Future<void> _stopBatch() async {
    _chunkTimer?.cancel();
    _chunkTimer = null;
    try {
      await _postChain.timeout(finalTimeout);
    } on TimeoutException {
      log('[ASR] 等待批量分块超时，继续发送尾块');
    } catch (_) {}
    if (_aborted) return;
    final tail = _batchBuffer.takeBytes();
    if (tail.isNotEmpty) {
      _enqueuePost(tail);
      try {
        await _postChain.timeout(finalTimeout);
      } on TimeoutException {
        log('[ASR] 尾块转写超时，使用已累积文本兜底');
      } catch (_) {}
      if (_aborted) return;
    }
    _emitFinalOnce(_batchText);
  }

  Future<void> _finishWithoutFinal() async {
    if (_finished) return;
    await abort();
  }

  /// Tears the session down without emitting a final (setting off, shutdown,
  /// auth failure, or reconnect exhaustion).
  @override
  Future<void> abort() async {
    if (_finished) return;
    _aborted = true;
    _stopping = true;
    _finished = true;
    _batchAbort?.abort();
    _chunkTimer?.cancel();
    _chunkTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _audioReconnect?.cancel();
    _audioReconnect = null;
    // Wake a stop() that is already waiting for the server's final: abort is
    // the end of that wait, not a reason to sit out the full fallback timeout.
    final finalCompleter = _finalCompleter;
    if (finalCompleter != null && !finalCompleter.isCompleted) {
      finalCompleter.complete(null);
    }
    final audio = _audio;
    _audio = null;
    try {
      audio?.destroy();
    } catch (_) {}
    final sub = _wsSub;
    _wsSub = null;
    try {
      await sub?.cancel();
    } catch (_) {}
    final ws = _ws;
    _ws = null;
    if (ws != null) {
      try {
        await ws.close();
      } catch (_) {}
    }
    service._onSessionDone(token);
  }

  void _emitFinalOnce(String text) {
    if (_finalEmitted) return;
    // An aborted session has already been reported as gone (setting off,
    // shutdown, auth failure); the local fallback final must not arrive late.
    if (_aborted) return;
    _finalEmitted = true;
    // A chunk still uploading or backing off belongs to a finished take; abort
    // it and release any retry timer before publishing the final.
    _batchAbort?.abort();
    service._emitFinal(this, text);
  }

  /// Joins stream segments without injecting spaces inside CJK runs.
  ///
  /// Delegates to [joinAsrText] so the live batch path and the local-file path
  /// share one stitching rule.
  static String _joinText(String prefix, String next) =>
      joinAsrText(prefix, next);
}
