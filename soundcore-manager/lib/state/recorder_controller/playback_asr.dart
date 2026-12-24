part of '../recorder_controller.dart';

extension _RecorderControllerPlaybackAsr on RecorderController {
  /// Monotonic positive sequence for a nonzero take token, independent of
  /// token sign (App tokens are positive, device tokens negative).
  int _asrOrderOf(int token) {
    if (token == 0) return 0;
    final existing = _asrTokenOrder[token];
    if (existing != null) return existing;
    final order = ++_asrTokenOrderSeq;
    _asrTokenOrder[token] = order;
    while (_asrTokenOrder.length > RecorderController._asrTokenOrderMaxEntries) {
      _asrTokenOrder.remove(_asrTokenOrder.keys.first);
    }
    return order;
  }

  void _noteAsrTokenOrder(int token) {
    if (token == 0) return;
    _asrOrderOf(token);
  }

  void _claimAsrFileOwner(int fileId, int token) {
    if (fileId <= 0 || token == 0) return;
    final order = _asrOrderOf(token);
    final floor = _asrFileReuseFloorOrderByFileId[fileId];
    if (floor != null && order <= floor) return;
    final existing = _asrFileOwnerTokenByFileId[fileId];
    if (existing != null) {
      if (existing == token) return;
      if (_asrOrderOf(existing) >= order) return;
    }
    _asrFileOwnerTokenByFileId[fileId] = token;
    while (_asrFileOwnerTokenByFileId.length > RecorderController._asrFinalTokenMaxEntries) {
      _asrFileOwnerTokenByFileId.remove(_asrFileOwnerTokenByFileId.keys.first);
    }
  }

  /// Retires the per-file ASR ownership when [fileId] now names new bytes.
  ///
  /// The old take's final (at or below the recorded floor order) must be
  /// rejected, while a new App or device take may claim the reused file again.
  void _retireAsrOwnershipForReusedFile(
    int fileId, {
    int? oldToken,
    int? newToken,
  }) {
    final retainedToken = (newToken != null && newToken != 0) ? newToken : null;
    var priorOrder = 0;
    void consider(int? token) {
      if (token == null || token == 0 || token == retainedToken) return;
      final order = _asrOrderOf(token);
      if (order > priorOrder) priorOrder = order;
    }

    consider(oldToken);
    consider(_asrFileOwnerTokenByFileId[fileId]);
    consider(_asrFinalTokenByFileId[fileId]);
    if (priorOrder > 0) {
      final existing = _asrFileReuseFloorOrderByFileId[fileId] ?? 0;
      if (priorOrder > existing) {
        _asrFileReuseFloorOrderByFileId[fileId] = priorOrder;
      }
      while (_asrFileReuseFloorOrderByFileId.length > RecorderController._asrFinalTokenMaxEntries) {
        _asrFileReuseFloorOrderByFileId.remove(
          _asrFileReuseFloorOrderByFileId.keys.first,
        );
      }
    }
    if (_asrFileOwnerTokenByFileId[fileId] != retainedToken) {
      _asrFileOwnerTokenByFileId.remove(fileId);
    }
    if (_asrFinalTokenByFileId[fileId] != retainedToken) {
      _asrFinalTokenByFileId.remove(fileId);
    }
    if (retainedToken != null) {
      _claimAsrFileOwner(fileId, retainedToken);
    }
  }

  /// Live partial / final 的通知复用既有 150 ms leading+trailing 节流；
  /// [immediate] 用于 token 边沿与 final 边沿（立即通知并顶掉尾随定时器）。
  void _notifyLivePartialUpdate({required bool immediate}) {
    if (_disposed) return;
    final now = _now();
    final lastNotify = _lastRealtimeNotifyAt;
    if (immediate ||
        lastNotify == null ||
        now.difference(lastNotify) >= RecorderController._realtimeNotifyInterval) {
      // An immediate edge supersedes a pending tail: the state it would have
      // published is already included in this notify.
      _realtimeNotifyTail?.cancel();
      _realtimeNotifyTail = null;
      _lastRealtimeNotifyAt = now;
      notifyListeners();
    } else {
      _scheduleRealtimeNotifyTail(now);
    }
  }

  /// 清空实时初稿。有草稿时按节流语义补一次通知；调用方多在状态边沿
  /// （自身已立即 notify），此时节流窗口只是补位，不会重复刷。
  void _clearLivePartial({bool immediate = false}) {
    final had =
        _livePartialTakeToken != null ||
        _livePartialText.isNotEmpty ||
        _livePartialSegments != null ||
        _livePartialDraftText.isNotEmpty;
    _livePartialTakeToken = null;
    _livePartialText = '';
    _livePartialSegments = null;
    _livePartialDraftText = '';
    if (had) _notifyLivePartialUpdate(immediate: immediate);
  }

  /// Ask the ASR service to stop [takeToken] and remember that its final is
  /// still in flight, so the shell keeps an auto-opened live detail page until
  /// the transcript lands (or the service fails/closes the take).
  void _requestAsrStop(
    int takeToken, {
    int? fileId,
    String? path,
    String? sessionId,
  }) {
    if (!asrEnabled || takeToken == 0) return;
    // Only expect a final when a take was started and the service is in a
    // state that can actually own a session. A take still queued while the
    // service is starting is dropped silently by stopTake, and unavailable or
    // failed services never emit a final; waiting on those would strand the
    // narrow auto-opened detail page.
    final health = _asr.health.value;
    final mayEmitFinal =
        health == AsrServiceHealth.ready ||
        health == AsrServiceHealth.stopped ||
        health == AsrServiceHealth.unknown;
    if (_asrNotifiedTakeTokens.contains(takeToken) && mayEmitFinal) {
      _pendingAsrFinals[takeToken] = (
        fileId: fileId,
        path: path,
        sessionId: sessionId,
      );
    }
    _asr.stopTake(takeToken);
  }

  void _handleAsrEvent(AsrEvent event) {
    if (_disposed || !asrEnabled) return;
    if (event.isError) {
      // ASR 服务的运行错误只记日志：转写失败绝不打扰录音主流程。
      stderr.writeln(
        '[Asr] error token=${event.takeToken} code=${event.code ?? "unknown"}',
      );
      if (_pendingAsrFinals.remove(event.takeToken) != null) notifyListeners();
      return;
    }
    // App 只消费当前 App take 的事件；旧 token（含 ASR 服务精修期间的慢
    // final 走 partial 路径）一律静默丢弃，防止跨 take 污染。
    final expectedToken = _appTake?.token ?? _takeToken;
    if (event.isPartial) {
      if (expectedToken == null || event.takeToken != expectedToken) return;
      final text = event.text?.trim() ?? '';
      if (text.isEmpty) return;
      final tokenEdge = _livePartialTakeToken != event.takeToken;
      _livePartialTakeToken = event.takeToken;
      _livePartialText = text;
      final segments = event.segments;
      _livePartialSegments =
          segments == null || segments.isEmpty
              ? null
              : List<TranscriptSegment>.unmodifiable(segments);
      _livePartialDraftText = event.draftText?.trim() ?? '';
      _notifyLivePartialUpdate(immediate: tokenEdge);
      return;
    }
    if (event.isFinal) {
      final pendingRemoved = _pendingAsrFinals.remove(event.takeToken) != null;
      _handleAsrFinal(event);
      if (pendingRemoved) notifyListeners();
    }
  }

  /// final 落库：只读门禁消费 take identity（不写 journal、不触删除
  /// 策略），byPath+byFileId 双 key，经 [_persistTranscripts] 单入口写盘。
  void _handleAsrFinal(AsrEvent event) {
    // 门禁：只有身份台账里登记过的 App / device take 才允许落库（含精修完成
    // 晚于下一个 take 开始的旧 token——台账里仍有身份即放行；同时放行设备
    // 按键 take，旧身份不提供删除所有权）。未知身份与 background take 丢弃。
    final identity = _takeIdentity.identityForToken(event.takeToken);
    if (event.takeToken == 0 ||
        identity == null ||
        (identity.owner != TakeOwner.app && identity.owner != TakeOwner.device)) {
      stderr.writeln(
        '[Asr] final token=${event.takeToken} dropped: no App/device take identity',
      );
      return;
    }
    final text = event.text?.trim() ?? '';
    final shownToken = _livePartialTakeToken;
    if (shownToken == event.takeToken) {
      _clearLivePartial(immediate: true);
    }
    if (text.isEmpty) {
      // 无有效文本（过短/静音）：没有可落库的内容，到此为止。
      return;
    }
    final fileId = event.fileId ?? identity.fileId;
    if (fileId == null) {
      // 没有 fileId 就没有可靠的落库键（路径只信 localPathsByFileId），
      // fail-closed：放弃这一份 final，不写任何 only-path 的悬空记录。
      stderr.writeln(
        '[Asr] final token=${event.takeToken} dropped: no fileId to bind',
      );
      return;
    }
    // 归属按「fileId 当前由哪个 App take 写入」判定，绝不回退到滞后的全局
    // realtimeState/_currentRecording：新 take 尚未绑定文件时旧 take 的合法
    // final 必须落自己的文件；同一个 fileId 被新 take 复用后，旧 token 的
    // 迟到 final 不得覆盖新转写（跨 take 隔离）。
    final eventOrder = _asrOrderOf(event.takeToken);
    final reuseFloor = _asrFileReuseFloorOrderByFileId[fileId];
    if (reuseFloor != null && eventOrder <= reuseFloor) {
      stderr.writeln(
        '[Asr] final token=${event.takeToken} dropped: file $fileId was '
        'reused (floor order $reuseFloor)',
      );
      return;
    }
    var ownerOrder = 0;
    var ownerToken = 0;
    void considerOwner(int? token) {
      if (token == null || token == 0) return;
      final order = _asrOrderOf(token);
      if (order > ownerOrder) {
        ownerOrder = order;
        ownerToken = token;
      }
    }

    considerOwner(_asrFileOwnerTokenByFileId[fileId]);
    considerOwner(_asrFinalTokenByFileId[fileId]);
    final stored = _takeIdentity.identityForFile(fileId);
    if (stored != null &&
        (stored.owner == TakeOwner.app || stored.owner == TakeOwner.device)) {
      considerOwner(stored.token);
    }
    final currentTake = _appTake;
    if (currentTake != null &&
        (currentTake.fileId == fileId ||
            currentTake.announcedFileId == fileId)) {
      considerOwner(currentTake.token);
    }
    if (ownerOrder > 0 && eventOrder < ownerOrder) {
      stderr.writeln(
        '[Asr] final token=${event.takeToken} dropped: file $fileId belongs '
        'to newer take $ownerToken',
      );
      return;
    }
    final path = localPathsByFileId[fileId];
    // 不同 token 的 final 绝不拼接：同一 fileId 只能是新 take 复用了旧 id，
    // 旧文本不属于本段。App 的暂停/恢复始终复用同一个 token，跨 token 只
    // 可能是另一个 take；同一 token 的重放/重连 final 也整体覆盖。
    transcriptsByFileId[fileId] = text;
    if (path != null) transcriptsByPath[path] = text;
    final eventSegments = event.segments;
    final segments = eventSegments == null || eventSegments.isEmpty
        ? null
        : List<TranscriptSegment>.unmodifiable(eventSegments);
    if (segments != null) {
      transcriptSegmentsByFileId[fileId] = segments;
      if (path != null) transcriptSegmentsByPath[path] = segments;
    } else {
      transcriptSegmentsByFileId.remove(fileId);
      if (path != null) transcriptSegmentsByPath.remove(path);
    }
    _asrFinalTokenByFileId[fileId] = event.takeToken;
    while (_asrFinalTokenByFileId.length > RecorderController._asrFinalTokenMaxEntries) {
      _asrFinalTokenByFileId.remove(_asrFinalTokenByFileId.keys.first);
    }
    _claimAsrFileOwner(fileId, event.takeToken);
    final metadataKey = _recordingKey(fileId: fileId, path: path);
    final existingMeta = _transcriptMetadata[metadataKey];
    _transcriptMetadata[metadataKey] = TranscriptMetadata(
      provider: _activeAsrProviderId(),
      sourceLanguage: existingMeta?.sourceLanguage,
      revision: existingMeta?.revision ?? 0,
    );
    stderr.writeln(
      '[Asr] final stored file=$fileId path=${path == null ? "-" : "yes"} '
      'len=${text.length} token=${event.takeToken}',
    );
    unawaited(_persistTranscripts());
    _notifyLivePartialUpdate(immediate: true);
  }

  /// 双 key 落库（与 [_handleAsrFinal] 同形态）；只在已有 `file:<id>`
  /// metadata 时 revision+1，让旧译文因 sourceRevision 不匹配不再显示
  /// （译文数据保留）。不写也不删 `_asrFinalTokenByFileId`——provenance 只
  /// 属于 App take。持久化失败保留内存文本并返回 doneUnpersisted。
  Future<LocalTranscriptionOutcome> _applyLocalTranscript({
    required int fileId,
    required String path,
    required String text,
    List<TranscriptSegment>? segments,
    String? notice,
    String? noticeKey,
  }) async {
    transcriptsByFileId[fileId] = text;
    transcriptsByPath[path] = text;
    if (segments == null || segments.isEmpty) {
      transcriptSegmentsByFileId.remove(fileId);
      transcriptSegmentsByPath.remove(path);
    } else {
      final stored = List<TranscriptSegment>.unmodifiable(segments);
      transcriptSegmentsByFileId[fileId] = stored;
      transcriptSegmentsByPath[path] = stored;
    }
    final key = _recordingKey(fileId: fileId, path: path);
    final metadata = _transcriptMetadata[key];
    _transcriptMetadata[key] = TranscriptMetadata(
      provider: _activeAsrProviderId(),
      sourceLanguage: metadata?.sourceLanguage,
      revision: metadata == null ? 0 : metadata.revision + 1,
    );
    try {
      await _persistTranscripts(strict: true);
      return LocalTranscriptionOutcome.done(
        text,
        notice: notice,
        noticeKey: noticeKey,
      );
    } catch (error) {
      stderr.writeln('[Asr] local transcript persist failed: $error');
      final base = AppL10n.current.statusTranscriptionUnpersisted;
      return LocalTranscriptionOutcome(
        status: LocalTranscriptionStatus.doneUnpersisted,
        message: notice == null ? base : '$base\n$notice',
        text: text,
        notice: notice,
        noticeKey: noticeKey,
      );
    }
  }

  /// ASR 服务会话丢失（未按 stop 关停）= session-lost 信号：清实时 partial、
  /// 放弃 in-flight final（fail-closed），绝不影响录音状态机。
  void _onAsrHealthChanged() {
    if (_disposed || !asrEnabled) return;
    if (_asr.health.value == AsrServiceHealth.failed) {
      stderr.writeln('[Asr] session lost; live partial cleared');
      final hadPending = _pendingAsrFinals.isNotEmpty;
      _pendingAsrFinals.clear();
      _clearLivePartial(immediate: true);
      if (hadPending) notifyListeners();
    }
  }

  /// Serializes ASR configuration actions (toggle, save, startup restore) so a
  /// toggle pressed while a save is in flight runs strictly after it and the
  /// final runtime state matches the last user intent.
  Future<T> _enqueueAsrOp<T>(Future<T> Function() op) {
    final previous = _asrOpTail;
    final done = Completer<void>();
    _asrOpTail = done.future;
    return () async {
      await previous;
      try {
        return await op();
      } finally {
        if (!done.isCompleted) done.complete();
      }
    }();
  }

  /// App take 开始（`0x18/82 01` 成功）即开服务会话；发送失败只记日志。
  void _notifyAsrTakeStart(int takeToken) {
    if (!asrEnabled || takeToken == 0) return;
    _noteAsrTokenOrder(takeToken);
    if (!_asrNotifiedTakeTokens.add(takeToken)) return;
    while (_asrNotifiedTakeTokens.length >
        RecorderController._asrFinalTokenMaxEntries) {
      _asrNotifiedTakeTokens.remove(_asrNotifiedTakeTokens.first);
    }
    _asr.startTake(takeToken);
  }

  /// Take 钉住设备文件后补发 fileId（本地映射；服务端无中途 bind 消息）。
  void _notifyAsrFileBound(int takeToken, int fileId) {
    if (!asrEnabled || takeToken == 0 || fileId <= 0) return;
    _asr.bindFile(takeToken, fileId);
  }

  String? _rawTranscriptForPath(String path) {
    final direct = transcriptsByPath[path];
    if (direct != null && direct.isNotEmpty) return direct;
    final id = fileIdFromPath(path);
    if (id != null) {
      final byId = transcriptsByFileId[id];
      if (byId != null && byId.isNotEmpty) return byId;
    }
    return null;
  }

  void _wirePlayer() {
    _subs.add(
      (playbackStreams?.playerState ?? _player.playerStateStream).listen((s) {
        final wasPlaying = isPlaying;
        isPlaying = s.playing;
        // Clear sticky "正在播放" header once audio is no longer playing.
        if (!s.playing) {
          _clearPlayingStatus();
        }
        if (wasPlaying != s.playing) notifyListeners();
      }),
    );
    // Position is a narrow signal (see [_playbackPosition]): a tick repaints
    // only the transport and never notifies ChangeNotifier watchers, so the
    // library/shell/detail trees cannot rescan per 16–200 ms position event.
    _subs.add(
      (playbackStreams?.position ?? _player.positionStream).listen((pos) {
        position = pos;
      }),
    );
    _subs.add(
      (playbackStreams?.duration ?? _player.durationStream).listen((d) {
        // null or non-positive means unknown; never wipe a loaded duration.
        if (d == null || d <= Duration.zero) return;
        if (d == duration) return;
        duration = d;
        notifyListeners();
      }),
    );
    _subs.add(
      (playbackStreams?.processingState ?? _player.processingStateStream)
          .listen((state) {
            if (state == ProcessingState.completed) {
              isPlaying = false;
              // Leave file loaded so user can scrub / replay from start.
              position = Duration.zero;
              _clearPlayingStatus();
              unawaited(_player.seek(Duration.zero));
              unawaited(_player.pause());
              notifyListeners();
            }
          }),
    );
  }

  /// Drop playback-only status so Home header does not stick on "正在播放".
  void _clearPlayingStatus() {
    if (statusKind == StatusKind.playing ||
        statusKind == StatusKind.preparingPlayback) {
      _setStatus(null);
    }
  }

  void _clearAttemptBackgroundSink() {
    _attemptBackgroundSink = null;
  }

  bool _isPlaybackControlCurrent(int gen) =>
      !_disposed && gen == _playbackGeneration;

  /// Refusal copy when the running job owns [fileId]/[path]; null otherwise.
  ///
  /// Scoped to the one target on purpose: a long transcription must not block
  /// rename/delete/cleanup of every other recording.
  String? _localTranscriptionBlockedReason({int? fileId, String? path}) {
    final job = localTranscription.value;
    if (job == null) return null;
    return job.matches(fileId: fileId, path: path)
        ? AppL10n.current.errorTranscriptionInProgress
        : null;
  }

  /// Forget a playback selection whose file no longer exists.
  ///
  /// The same-row tap path relies on this: without clearing the loaded path,
  /// tapping a deleted track that is still "playing" would take the
  /// same-track toggle branch and never surface the missing-file error.
  ///
  /// Returns the generation it installed. A caller that awaited the player stop
  /// must compare it with [_playbackGeneration]: a newer request (or a stop)
  /// may have taken over while this one was suspended, and this call's writes
  /// are then stale.
  Future<int> _clearStalePlayback() async {
    final gen = ++_playbackGeneration;
    try {
      await _player.stop();
    } catch (_) {}
    if (_disposed || gen != _playbackGeneration) return gen;
    playingPath = null;
    playingFileId = null;
    isPlaying = false;
    position = Duration.zero;
    duration = Duration.zero;
    return gen;
  }

  /// Play/pause shared by the public [togglePlayPause] entry (refused while a
  /// new track is being prepared) and the same-track tap inside [playExported].
  ///
  /// The generation is captured, not bumped: a control action must not
  /// invalidate the load it belongs to. Every await re-checks it so a
  /// stop/track switch/dispose that overtakes the call wins silently.
  Future<void> _togglePlayPauseGuarded() async {
    final gen = _playbackGeneration;
    try {
      if (isPlaying) {
        await _player.pause();
        if (!_isPlaybackControlCurrent(gen)) return;
        _clearPlayingStatus();
      } else {
        // Restart if finished.
        if (duration > Duration.zero &&
            position >= duration - const Duration(milliseconds: 200)) {
          await _player.seek(Duration.zero);
          if (!_isPlaybackControlCurrent(gen)) return;
        }
        await _player.play();
        if (!_isPlaybackControlCurrent(gen)) return;
        final sec = duration.inMilliseconds / 1000.0;
        _setStatus(
          duration > Duration.zero
              ? M.playingAt(sec.toStringAsFixed(1))
              : M.playing,
        );
      }
      notifyListeners();
    } catch (e) {
      if (!_isPlaybackControlCurrent(gen)) return;
      _setError(M.playbackControlFailed);
      notifyListeners();
    }
  }
}
