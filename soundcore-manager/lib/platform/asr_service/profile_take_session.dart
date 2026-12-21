part of '../asr_service.dart';

/// Live take session backed by a Track D cloud provider adapter.
///
/// It owns the same PcmTap loopback input and stop/final lifecycle as
/// [_TakeSession], but forwards 16 kHz PCM into `adapter.openStream` (or, for
/// an LFASR profile without an IAT key, uploads the accumulated take on stop).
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
  final AsrProfile profile;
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

  bool _stopping = false;
  bool _finished = false;
  bool _aborted = false;
  bool _finalEmitted = false;
  bool _doneReported = false;
  bool _streamReady = false;
  String _textPrefix = '';
  String _lastPartial = '';
  String? _finalText;
  Future<void>? _stopFuture;
  Future<void>? _lfasrStopFuture;

  // Audio (PcmTap loopback).
  Socket? _audio;
  Timer? _audioReconnect;
  int _audioAttempts = 0;

  // Adapter stream.
  AsrStreamSession? _session;
  int _sessionGeneration = 0;
  Timer? _reconnectTimer;
  int _reconnectAttempts = 0;
  static const int _maxReconnectAttempts = 3;

  @override
  bool get isStopping => _stopping || _finished || _aborted;

  @override
  String get transportLabel {
    final l = AppL10n.current;
    return _lfasrBatchMode && _streamAdapter == null
        ? l.asrConfigModeBatch
        : l.asrConfigModeStream;
  }

  @override
  Future<void> start() async {
    unawaited(_connectAudio());
    try {
      final resolved = await service._readBundleForProfile(
        profile,
        useCache: true,
      );
      if (_finished || _stopping || _aborted) return;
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
      } else {
        _streamAdapter = adapter;
        _streamProfile = profile;
      }
      _openStreamSession();
    } catch (error) {
      final safe = redactAsrSecretText('$error');
      log('[ASR] profile take start failed: $safe');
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

  void _openStreamSession() {
    if (_finished || _stopping || _aborted) return;
    final streamAdapter = _streamAdapter;
    final streamProfile = _streamProfile;
    final secret = _secret;
    if (streamAdapter == null || streamProfile == null || secret == null) {
      return;
    }
    final generation = ++_sessionGeneration;
    _streamReady = false;
    try {
      final session = streamAdapter.openStream(
        streamProfile,
        secret,
        AsrStreamOutput(
          onReady: () => _onStreamReady(generation),
          onPartial: (text) => _onStreamPartial(generation, text),
          onFinal: (text) => _onStreamFinal(generation, text),
          onError: (error) => _onStreamError(generation, error),
        ),
      );
      _session = session;
    } on AsrProviderException catch (error) {
      _handleProviderError(generation, error.error);
    } catch (error) {
      _handleProviderError(
        generation,
        AsrProviderError(
          kind: AsrProviderErrorKind.network,
          userMessageKey: AsrErrorKeys.network,
          retryable: true,
        ),
      );
    }
  }

  void _onStreamReady(int generation) {
    if (generation != _sessionGeneration ||
        _finished ||
        _aborted ||
        _stopping) {
      return;
    }
    _streamReady = true;
    _reconnectAttempts = 0;
    service._sessionReady(this);
    _flushBufferedAudio();
  }

  void _flushBufferedAudio() {
    final session = _session;
    if (session == null || !_streamReady) return;
    final pending = _stream.takeWithDangling();
    if (pending.isEmpty) return;
    try {
      session.sendPcm16(pending);
    } catch (error) {
      log('[ASR] 补发云适配器流式缓冲失败：$error');
      _stream.add(pending);
      _scheduleReconnect('send flush failed');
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
    final combined = joinAsrText(_textPrefix, segment);
    if (combined == _lastPartial) return;
    _lastPartial = combined;
    service._emitPartial(this, combined);
  }

  void _onStreamFinal(int generation, String raw) {
    if (generation != _sessionGeneration || _finished || _aborted) return;
    final text = joinAsrText(_textPrefix, raw.trim());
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
    log(
      '[ASR] profile stream error kind=${error.kind.name} '
      'code=${error.providerCode ?? "-"} message=$safeMessage',
    );
    if (error.kind == AsrProviderErrorKind.auth) {
      service._sessionAuthFailed(this, safeMessage);
      _cleanupSession();
      unawaited(abort());
      return;
    }
    if (error.kind == AsrProviderErrorKind.notEnabled ||
        error.kind == AsrProviderErrorKind.quota ||
        error.kind == AsrProviderErrorKind.invalidRequest ||
        error.kind == AsrProviderErrorKind.emptyAudio) {
      service._sessionBatchFailed(this, safeMessage);
      service._emitError(this, error.userMessageKey);
      _cleanupSession();
      unawaited(abort());
      return;
    }
    if (error.retryable && !_stopping) {
      _scheduleReconnect(safeMessage);
      return;
    }
    service._sessionLost(this, safeMessage);
    _cleanupSession();
    unawaited(abort());
  }

  void _scheduleReconnect(String reason) {
    if (_stopping || _finished || _aborted) return;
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
    log('[ASR] 云适配器连接中断（$reason），${delay.inMilliseconds}ms 后重连');
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(delay, () {
      if (_stopping || _finished || _aborted) return;
      _openStreamSession();
    });
  }

  void _cleanupSession() {
    _sessionGeneration++;
    _streamReady = false;
    final session = _session;
    _session = null;
    if (session != null) {
      unawaited(session.close().catchError((Object _) {}));
    }
  }

  // ── PcmTap loopback ──────────────────────────────────────────────────

  Future<void> _connectAudio() async {
    if (_finished || _stopping || _aborted) return;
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
    if (_finished || _stopping || _aborted) return;
    final shift = _audioAttempts > 4 ? 4 : _audioAttempts;
    final delay = Duration(milliseconds: 200 * (1 << shift));
    _audioReconnect = Timer(delay, () => unawaited(_connectAudio()));
  }

  void _onAudioData(Uint8List data) {
    if (_finished || _aborted || data.isEmpty) return;
    final pcm16 = _downsampler.process(data);
    if (pcm16.isEmpty) return;
    if (_lfasrBatchMode) {
      _lfasrPcm.add(pcm16);
      return;
    }
    final session = _session;
    if (session != null && _streamReady) {
      try {
        session.sendPcm16(pcm16);
      } catch (error) {
        log('[ASR] 云适配器发送失败：$error');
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
      _finished = true;
      _reportDone();
      return;
    }
    _stopping = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;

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
      _reportDone();
      return;
    }

    if (_lfasrBatchMode && _streamAdapter == null) {
      await _stopLfasrBatch();
    } else {
      await _stopStream();
    }
    _finished = true;
    _reportDone();
  }

  Future<void> _stopStream() async {
    final session = _session;
    if (session != null) {
      try {
        await session.close().timeout(finalTimeout);
      } on TimeoutException {
        log(
          '[ASR] final 超时（${finalTimeout.inMilliseconds}ms），'
          '使用本地草稿兜底',
        );
      } catch (error) {
        log('[ASR] 云适配器关闭异常：$error');
      }
      _session = null;
      _sessionGeneration++;
      _streamReady = false;
    }
    if (_aborted) return;
    final text = _finalText ?? _lastPartial;
    _emitFinalOnce(text);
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
    var settled = false;
    final operation = () async {
      try {
        final result = await lfasr.transcribeFile(
          batchProfile,
          secret,
          buildWav16k(pcm),
          client: service._httpClient,
        );
        if (_aborted || settled) return;
        _finalText = result.text;
      } on AsrProviderException catch (error) {
        if (_aborted || settled) return;
        final l = AppL10n.current;
        final message = service._renderAsrErrorKey(error.error.userMessageKey);
        service._sessionBatchFailed(
          this,
          message.isEmpty ? l.settingsAsrErrorUnknown : message,
        );
        service._emitError(this, error.error.userMessageKey);
      } on AsrTransportException catch (error) {
        if (_aborted || settled) return;
        service._sessionBatchFailed(
          this,
          redactAsrSecretText(error.message, secrets: secret.values),
        );
        service._emitError(this, 'batch_failed');
      } catch (error) {
        if (_aborted || settled) return;
        service._sessionBatchFailed(
          this,
          redactAsrSecretText('$error', secrets: secret.values),
        );
        service._emitError(this, 'batch_failed');
      }
    }();
    _lfasrStopFuture = operation;
    try {
      await operation.timeout(finalTimeout);
      settled = true;
    } on TimeoutException {
      settled = true;
      log(
        '[ASR] 文件转写 final 超时（${finalTimeout.inMilliseconds}ms），'
        '使用本地草稿兜底',
      );
    }
    if (_aborted) return;
    _emitFinalOnce(_finalText ?? '');
  }

  @override
  Future<void> abort() async {
    if (_finished) {
      _reportDone();
      return;
    }
    _aborted = true;
    _stopping = true;
    _finished = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _audioReconnect?.cancel();
    _audioReconnect = null;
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
        await session.close().timeout(finalTimeout);
      } catch (_) {}
    }
    final lfasrFuture = _lfasrStopFuture;
    if (lfasrFuture != null) {
      // The upload/poll future may not support cancellation; just let it
      // finish in the background. Its result is ignored once aborted.
      unawaited(lfasrFuture.catchError((Object _) {}));
    }
    _reportDone();
  }

  void _emitFinalOnce(String text) {
    if (_finalEmitted || _aborted) return;
    _finalEmitted = true;
    service._emitFinal(this, text);
  }

  void _reportDone() {
    if (_doneReported) return;
    _doneReported = true;
    service._onSessionDone(token);
  }
}
