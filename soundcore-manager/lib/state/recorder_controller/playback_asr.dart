part of '../recorder_controller.dart';

extension _RecorderControllerPlaybackAsr on RecorderController {
  /// Monotonic positive sequence for a nonzero take token, independent of
  /// token sign (App tokens are positive, device tokens negative).
  int _asrOrderOf(int token) {
    if (token == 0) return 0;
    // A revoked token never receives an order and never re-enters the map.
    if (_revokedAsrTokens.contains(token)) return 0;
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
    if (_revokedAsrTokens.contains(token)) return;
    _asrOrderOf(token);
  }

  void _claimAsrFileOwner(int fileId, int token) {
    if (fileId <= 0 || token == 0) return;
    // A revoked token must not claim ownership again (fail-closed).
    if (_revokedAsrTokens.contains(token)) return;
    final order = _asrOrderOf(token);
    final floor = _asrFileReuseFloorOrderByFileId[fileId];
    if (floor != null && order <= floor) return;
    final existing = _asrFileOwnerTokenByFileId[fileId];
    if (existing != null) {
      if (existing == token) return;
      if (_asrOrderOf(existing) >= order) return;
    }
    final issueEntry = _liveAsrIssueByFileId[fileId];
    if (issueEntry != null && issueEntry.token != token) {
      _liveAsrIssueByFileId.remove(fileId);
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
    if (oldToken != null && oldToken != 0 && oldToken != retainedToken) {
      _preservedTakeTranscriptByToken.remove(oldToken);
      _asrResumePrefixByToken.remove(oldToken);
      _asrFinalizedTokens.remove(oldToken);
    }
    // A reused file id names new bytes: an issue hint recorded for the old
    // take (any token other than the retained new one) no longer applies.
    final issueEntry = _liveAsrIssueByFileId[fileId];
    if (issueEntry != null && issueEntry.token != retainedToken) {
      _liveAsrIssueByFileId.remove(fileId);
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
        _livePartialDraftText.isNotEmpty ||
        _livePartialResultPartial;
    _livePartialTakeToken = null;
    _livePartialText = '';
    _livePartialSegments = null;
    _livePartialDraftText = '';
    _livePartialResultPartial = false;
    if (had) _notifyLivePartialUpdate(immediate: immediate);
  }

  /// Audio-timeline position in milliseconds for [takeToken].
  ///
  /// D3200 live frames are fixed 160 B / 20 ms (= 8 B/ms), so when the live
  /// stream belongs to [takeToken] and has received audio bytes, `bytesReceived
  /// ~/ 8` tracks the actual recorded audio duration (immune to hardware-button
  /// takes where `activeTakeElapsed` is null and pause wall-clock gaps). Falls
  /// back to [activeTakeElapsed] only when `bytesReceived == 0`.
  int? _asrAudioElapsedMs(int takeToken) {
    if (takeToken != 0 &&
        realtimeState.takeToken == takeToken &&
        realtimeState.bytesReceived > 0) {
      return realtimeState.bytesReceived ~/ 8;
    }
    return activeTakeElapsed?.inMilliseconds;
  }

  /// Stops a live ASR session and flushes any preserved transcript when a
  /// `status == 0` stop arrives after the realtime transport already ended
  /// (for example after a pause >2 s whose `recording_paused` final kept the
  /// ASR session open).
  void _stopAsrForInactiveStatusZero({int? fileId}) {
    if (realtimeState.active) return;
    final endedToken = _appTake?.token ?? _takeToken;
    if (endedToken == null || endedToken == 0) return;
    final endedFileId =
        fileId ??
        _resolveFileIdForTakeToken(endedToken) ??
        _deviceReportedFileId ??
        realtimeState.fileId ??
        _currentRecording?.fileId;
    final endedPath =
        (endedFileId != null ? localPathsByFileId[endedFileId] : null) ??
        realtimeState.path ??
        _currentRecording?.path;
    if (endedFileId != null && endedFileId > 0) {
      _flushPreservedTranscriptForFile(
        endedToken,
        endedFileId,
        path: endedPath,
      );
    }
    if (asrEnabled) {
      _requestAsrStop(
        endedToken,
        fileId: endedFileId,
        path: endedPath,
        sessionId: _sessionForReference(
          RecordingReference(fileId: endedFileId, path: endedPath),
        )?.id,
      );
    } else {
      _preservedTakeTranscriptByToken.remove(endedToken);
      _asrResumePrefixByToken.remove(endedToken);
    }
    if (_livePartialTakeToken == endedToken) {
      _clearLivePartial(immediate: true);
    }
  }

  /// Terminates any live/paused ASR session before a BLE disconnect or
  /// teardown clears `realtimeState` and `_livePartial*`, ensuring transcripts
  /// are flushed/committed and local-engine keep-ready counts are released.
  void _stopAsrForDisconnectedLink({
    required int? takeToken,
    required int? fileId,
    required String? path,
  }) {
    final token = takeToken;
    if (token == null || token == 0) return;
    final resolvedFileId =
        (fileId != null && fileId > 0)
            ? fileId
            : _resolveFileIdForTakeToken(token);
    final resolvedPath =
        path ??
        (resolvedFileId != null ? localPathsByFileId[resolvedFileId] : null) ??
        _currentRecording?.path;
    if (resolvedFileId != null && resolvedFileId > 0) {
      _flushPreservedTranscriptForFile(
        token,
        resolvedFileId,
        path: resolvedPath,
      );
    }
    if (asrEnabled) {
      _requestAsrStop(
        token,
        fileId: resolvedFileId,
        path: resolvedPath,
        sessionId: _sessionForReference(
          RecordingReference(fileId: resolvedFileId, path: resolvedPath),
        )?.id,
      );
      _asrNotifiedTakeTokens.remove(token);
    } else {
      if (_livePartialTakeToken == token) {
        _commitLivePartialBeforeAsrStop();
      }
      _preservedTakeTranscriptByToken.remove(token);
      _asrResumePrefixByToken.remove(token);
    }
  }

  /// Captures live and pending partial transcripts synchronously before an
  /// async ASR disable or profile switch so nothing is lost if the runtime
  /// emits an error or clears live state during the await.
  _AsrStopSnapshot _captureAsrStopSnapshot() {
    final token = _livePartialTakeToken;
    final hasLive =
        token != null &&
        token != 0 &&
        (_livePartialText.isNotEmpty ||
            (_livePartialSegments != null &&
                _livePartialSegments!.isNotEmpty) ||
            _livePartialDraftText.isNotEmpty);
    final live = hasLive
        ? (
            takeToken: token,
            fileId: _resolveFileIdForTakeToken(token),
            text: _livePartialText,
            segments: _livePartialSegments == null
                ? null
                : List<TranscriptSegment>.unmodifiable(_livePartialSegments!),
            draftText: _livePartialDraftText,
            elapsedMs: _asrAudioElapsedMs(token),
            resultPartial: _livePartialResultPartial,
          )
        : null;
    final pending = Map<int, _PendingAsrFinalEntry>.from(_pendingAsrFinals);
    return (live: live, pending: pending);
  }

  /// Resolves the best known device file id for [takeToken] without leaking
  /// across different takes.
  int? _resolveFileIdForTakeToken(int takeToken) {
    if (takeToken == 0) return null;
    final appTake = _appTake;
    if (appTake != null && appTake.token == takeToken) {
      final id = appTake.fileId ?? appTake.announcedFileId;
      if (id != null && id > 0) return id;
    }
    if (realtimeState.takeToken == takeToken &&
        realtimeState.fileId != null &&
        realtimeState.fileId! > 0) {
      return realtimeState.fileId;
    }
    final pending = _pendingAsrFinals[takeToken];
    if (pending != null) {
      if (pending.fileId != null && pending.fileId! > 0) {
        return pending.fileId;
      }
      if (pending.path != null) {
        final fromPath = fileIdFromPath(pending.path!);
        if (fromPath != null && fromPath > 0) return fromPath;
      }
    }
    final identityFileId = _takeIdentity.identityForToken(takeToken)?.fileId;
    if (identityFileId != null && identityFileId > 0) {
      return identityFileId;
    }
    final preservedFileId = _preservedTakeTranscriptByToken[takeToken]?.fileId;
    if (preservedFileId != null && preservedFileId > 0) {
      return preservedFileId;
    }
    final currentToken = _appTake?.token ?? _takeToken;
    if (currentToken == takeToken) {
      final currentId = _currentRecording?.fileId;
      if (currentId != null && currentId > 0) return currentId;
    }
    return null;
  }

  /// Commits any accumulated live partial text/segments (and any pending
  /// stop-phase partial text/segments) to storage and preserves them by take
  /// token BEFORE stopping or switching the ASR runtime.
  void _commitLivePartialBeforeAsrStop({_AsrStopSnapshot? snapshot}) {
    final committedTokens = <int>{};

    // 1. Active live partial (prefer freshest live state; fall back to the
    //    pre-await snapshot only when no real final arrived in the meantime).
    final liveToken = _livePartialTakeToken;
    final hasCurrentLive =
        liveToken != null &&
        liveToken != 0 &&
        (_livePartialText.isNotEmpty ||
            (_livePartialSegments != null &&
                _livePartialSegments!.isNotEmpty) ||
            _livePartialDraftText.isNotEmpty);
    if (hasCurrentLive) {
      if (_commitCapturedTakeTranscript(
        takeToken: liveToken,
        explicitFileId: _resolveFileIdForTakeToken(liveToken),
        rawText: _livePartialText,
        rawSegments: _livePartialSegments,
        draftText: _livePartialDraftText,
        elapsedMs: _asrAudioElapsedMs(liveToken),
        resultPartial: _livePartialResultPartial,
      )) {
        committedTokens.add(liveToken);
      }
    } else {
      final snapLive = snapshot?.live;
      if (snapLive != null && !_asrFinalizedTokens.contains(snapLive.takeToken)) {
        if (_commitCapturedTakeTranscript(
          takeToken: snapLive.takeToken,
          explicitFileId:
              snapLive.fileId ?? _resolveFileIdForTakeToken(snapLive.takeToken),
          rawText: snapLive.text,
          rawSegments: snapLive.segments,
          draftText: snapLive.draftText,
          elapsedMs: snapLive.elapsedMs,
          resultPartial: snapLive.resultPartial,
        )) {
          committedTokens.add(snapLive.takeToken);
        }
      }
    }

    // 2. Pending finals whose transport already ended before ASR was turned off.
    final pendingEntries = <int, _PendingAsrFinalEntry>{
      if (snapshot != null) ...snapshot.pending,
      ..._pendingAsrFinals,
    };
    for (final entry in pendingEntries.entries) {
      final token = entry.key;
      if (token == 0 ||
          committedTokens.contains(token) ||
          _asrFinalizedTokens.contains(token)) {
        continue;
      }
      final pending = entry.value;
      final fallbackFileId =
          pending.fileId ??
          (pending.path == null ? null : fileIdFromPath(pending.path!)) ??
          _resolveFileIdForTakeToken(token);
      if (pending.text.isNotEmpty ||
          (pending.segments != null && pending.segments!.isNotEmpty) ||
          pending.draftText.isNotEmpty) {
        if (_commitCapturedTakeTranscript(
          takeToken: token,
          explicitFileId: fallbackFileId,
          rawText: pending.text,
          rawSegments: pending.segments,
          draftText: pending.draftText,
          elapsedMs: pending.elapsedMs,
          resultPartial: pending.resultPartial,
        )) {
          committedTokens.add(token);
        }
      } else if (fallbackFileId != null && fallbackFileId > 0) {
        _flushPreservedTranscriptForFile(
          token,
          fallbackFileId,
          path: pending.path,
        );
      }
    }
  }

  bool _commitCapturedTakeTranscript({
    required int takeToken,
    required int? explicitFileId,
    required String rawText,
    required List<TranscriptSegment>? rawSegments,
    required String draftText,
    required int? elapsedMs,
    required bool resultPartial,
  }) {
    if (takeToken == 0) return false;
    final trimmedDraft = draftText.trim();
    final segments = rawSegments == null || rawSegments.isEmpty
        ? null
        : List<TranscriptSegment>.from(rawSegments);
    var text = rawText.trim();
    if (text.isEmpty && segments != null && segments.isNotEmpty) {
      text = joinSegmentsToPlainText(segments);
    }
    if (text.isEmpty && trimmedDraft.isNotEmpty) {
      text = trimmedDraft;
    }
    if (text.isEmpty) return false;
    if (segments != null && segments.isNotEmpty && trimmedDraft.isNotEmpty) {
      final segmentsCombined = segments.fold<String>(
        '',
        (acc, seg) => joinAsrText(acc, seg.text),
      );
      if (segmentsCombined != text) {
        final startMs = segments.last.endMs;
        final endMs = (elapsedMs != null && elapsedMs > startMs)
            ? elapsedMs
            : startMs;
        segments.add(
          TranscriptSegment(startMs: startMs, endMs: endMs, text: trimmedDraft),
        );
      }
    }
    final finalSegments = segments == null || segments.isEmpty
        ? null
        : List<TranscriptSegment>.unmodifiable(segments);
    final lastEndMs = finalSegments != null && finalSegments.isNotEmpty
        ? finalSegments.last.endMs
        : (elapsedMs != null && elapsedMs > 0 ? elapsedMs : 0);
    final fileId = explicitFileId ?? _resolveFileIdForTakeToken(takeToken);
    if (!_transcriptWriteAllowed(
      takeToken: takeToken,
      fileId: fileId,
      source: 'preserved_commit',
    )) {
      return false;
    }

    _preservedTakeTranscriptByToken[takeToken] = (
      text: text,
      segments: finalSegments,
      lastEndMs: lastEndMs,
      fileId: fileId,
      resultPartial: resultPartial,
    );
    while (_preservedTakeTranscriptByToken.length >
        RecorderController._asrFinalTokenMaxEntries) {
      _preservedTakeTranscriptByToken.remove(
        _preservedTakeTranscriptByToken.keys.first,
      );
    }

    if (fileId != null && fileId > 0) {
      _writePreservedTranscriptToFile(
        takeToken: takeToken,
        fileId: fileId,
        text: text,
        segments: finalSegments,
      );
    }
    return true;
  }

  /// Writes a preserved or committed take transcript to `transcriptsByFileId` /
  /// `transcriptsByPath` while preserving the same take-ownership & file-reuse
  /// invariants as [_handleAsrFinal].
  bool _writePreservedTranscriptToFile({
    required int takeToken,
    required int fileId,
    required String text,
    required List<TranscriptSegment>? segments,
    String? explicitPath,
  }) {
    if (takeToken == 0 || fileId <= 0 || text.isEmpty) return false;
    final path = localPathsByFileId[fileId] ?? explicitPath;
    if (!_transcriptWriteAllowed(
      takeToken: takeToken,
      fileId: fileId,
      path: path,
      source: 'preserved_write',
    )) {
      return false;
    }
    final identity = _takeIdentity.identityForToken(takeToken);
    final currentToken = _appTake?.token ?? _takeToken;
    final isCurrentAppOrDeviceTake =
        takeToken == currentToken &&
        (_appTake?.token == takeToken ||
            _ownerForToken(takeToken) != TakeOwner.background);
    final hasValidIdentity =
        (identity != null &&
            (identity.owner == TakeOwner.app ||
                identity.owner == TakeOwner.device)) ||
        isCurrentAppOrDeviceTake;
    if (!hasValidIdentity) return false;

    final eventOrder = _asrOrderOf(takeToken);
    final reuseFloor = _asrFileReuseFloorOrderByFileId[fileId];
    if (reuseFloor != null && eventOrder <= reuseFloor) return false;

    var ownerOrder = 0;
    void considerOwner(int? token) {
      if (token == null || token == 0) return;
      final order = _asrOrderOf(token);
      if (order > ownerOrder) ownerOrder = order;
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
    if (ownerOrder > 0 && eventOrder < ownerOrder) return false;

    transcriptsByFileId[fileId] = text;
    if (path != null) transcriptsByPath[path] = text;
    if (segments != null && segments.isNotEmpty) {
      final frozen = List<TranscriptSegment>.unmodifiable(segments);
      transcriptSegmentsByFileId[fileId] = frozen;
      if (path != null) transcriptSegmentsByPath[path] = frozen;
    } else {
      transcriptSegmentsByFileId.remove(fileId);
      if (path != null) transcriptSegmentsByPath.remove(path);
    }
    _asrFinalTokenByFileId[fileId] = takeToken;
    while (_asrFinalTokenByFileId.length >
        RecorderController._asrFinalTokenMaxEntries) {
      _asrFinalTokenByFileId.remove(_asrFinalTokenByFileId.keys.first);
    }
    _claimAsrFileOwner(fileId, takeToken);
    final metadataKey = _recordingKey(fileId: fileId, path: path);
    final existingMeta = _transcriptMetadata[metadataKey];
    _transcriptMetadata[metadataKey] = TranscriptMetadata(
      provider: _activeAsrProviderId(),
      sourceLanguage: existingMeta?.sourceLanguage,
      revision: existingMeta?.revision ?? 0,
      // A preserved snapshot is always an unfinished pre-final write.
      partial: true,
    );
    _noteIdTranscriptWrite(
      fileId: fileId,
      authorToken: takeToken,
      path: path,
    );
    stderr.writeln(
      '[Asr] partial committed before stop file=$fileId '
      'path=${path == null ? "-" : "yes"} len=${text.length} token=$takeToken',
    );
    unawaited(_persistTranscripts());
    return true;
  }

  /// Flushes a preserved mid-take transcript once `fileId` or its local `path`
  /// becomes available later in the same take.
  void _flushPreservedTranscriptForFile(
    int takeToken,
    int fileId, {
    String? path,
  }) {
    if (takeToken == 0 || fileId <= 0) return;
    if (!_transcriptWriteAllowed(
      takeToken: takeToken,
      fileId: fileId,
      source: 'preserved_flush',
    )) {
      return;
    }
    final preserved = _preservedTakeTranscriptByToken[takeToken];
    if (preserved == null || preserved.text.isEmpty) return;
    if (preserved.fileId == null) {
      if (_writePreservedTranscriptToFile(
        takeToken: takeToken,
        fileId: fileId,
        text: preserved.text,
        segments: preserved.segments,
        explicitPath: path,
      )) {
        _preservedTakeTranscriptByToken[takeToken] = (
          text: preserved.text,
          segments: preserved.segments,
          lastEndMs: preserved.lastEndMs,
          fileId: fileId,
          resultPartial: preserved.resultPartial,
        );
      }
      return;
    }
    if (preserved.fileId != fileId) return;
    final resolvedPath = path ?? localPathsByFileId[fileId];
    if (resolvedPath == null) return;
    if (!_transcriptWriteAllowed(
      takeToken: takeToken,
      fileId: fileId,
      path: resolvedPath,
      source: 'preserved_flush',
    )) {
      return;
    }
    if (_asrFinalTokenByFileId[fileId] == takeToken &&
        transcriptsByFileId[fileId] == preserved.text &&
        transcriptsByPath[resolvedPath] != preserved.text) {
      transcriptsByPath[resolvedPath] = preserved.text;
      final segments = preserved.segments;
      if (segments != null && segments.isNotEmpty) {
        transcriptSegmentsByPath[resolvedPath] = segments;
      }
      _noteIdTranscriptWrite(
        fileId: fileId,
        authorToken: takeToken,
        path: resolvedPath,
      );
      unawaited(_persistTranscripts());
    }
  }

  /// Arms a resume prefix when starting a fresh ASR session for an already
  /// running take that previously committed/preserved text.
  void _armAsrResumePrefixIfPreserved(int takeToken, {int? fileId}) {
    if (takeToken == 0) return;
    final guardFileId = fileId ?? _resolveFileIdForTakeToken(takeToken);
    if (!_transcriptWriteAllowed(
      takeToken: takeToken,
      fileId: guardFileId,
      source: 'resume_prefix',
    )) {
      return;
    }
    final preserved = _preservedTakeTranscriptByToken[takeToken];
    String? prefixText;
    List<TranscriptSegment>? prefixSegments;
    var lastSegEnd = 0;
    var prefixPartial = false;
    if (preserved != null && preserved.text.isNotEmpty) {
      prefixText = preserved.text;
      prefixSegments = preserved.segments;
      lastSegEnd = preserved.segments != null && preserved.segments!.isNotEmpty
          ? preserved.segments!.last.endMs
          : preserved.lastEndMs;
      // Preserved branch: the snapshot carries the live partial mark.
      prefixPartial = preserved.resultPartial;
    } else {
      final resolvedFileId = fileId ?? _resolveFileIdForTakeToken(takeToken);
      if (resolvedFileId != null &&
          resolvedFileId > 0 &&
          _asrFinalTokenByFileId[resolvedFileId] == takeToken) {
        final path = localPathsByFileId[resolvedFileId];
        final stored =
            (path != null ? transcriptsByPath[path] : null) ??
            transcriptsByFileId[resolvedFileId];
        if (stored != null && stored.trim().isNotEmpty) {
          prefixText = stored.trim();
          final storedSegs =
              (path != null ? transcriptSegmentsByPath[path] : null) ??
              transcriptSegmentsByFileId[resolvedFileId];
          prefixSegments = storedSegs == null || storedSegs.isEmpty
              ? null
              : List<TranscriptSegment>.unmodifiable(storedSegs);
          lastSegEnd =
              prefixSegments != null && prefixSegments.isNotEmpty
                  ? prefixSegments.last.endMs
                  : 0;
          // Stored branch: read the persisted partial mark (`file:<id>`).
          prefixPartial =
              _transcriptMetadata[_recordingKey(
                    fileId: resolvedFileId,
                    path: path,
                  )]?.partial ==
                  true;
        }
      }
    }
    if (prefixText == null || prefixText.isEmpty) return;
    final elapsedMs = _asrAudioElapsedMs(takeToken);
    final rawOffset = elapsedMs ?? lastSegEnd;
    final offsetMs = rawOffset < lastSegEnd ? lastSegEnd : rawOffset;
    _asrResumePrefixByToken[takeToken] = (
      text: prefixText,
      segments: prefixSegments,
      offsetMs: offsetMs < 0 ? 0 : offsetMs,
      resultPartial: prefixPartial,
    );
    while (_asrResumePrefixByToken.length >
        RecorderController._asrFinalTokenMaxEntries) {
      _asrResumePrefixByToken.remove(_asrResumePrefixByToken.keys.first);
    }
  }

  List<TranscriptSegment> _shiftResumeSegments(
    List<TranscriptSegment> incoming, {
    required int offsetMs,
    required int floorMs,
  }) {
    final result = <TranscriptSegment>[];
    var cursor = floorMs < 0 ? 0 : floorMs;
    final shift = offsetMs < 0 ? 0 : offsetMs;
    for (final seg in incoming) {
      var start = seg.startMs + shift;
      if (start < cursor) start = cursor;
      var end = seg.endMs + shift;
      if (end < start) end = start;
      result.add(TranscriptSegment(startMs: start, endMs: end, text: seg.text));
      cursor = end;
    }
    return result;
  }

  List<TranscriptSegment>? _mergeResumeSegments({
    required int takeToken,
    required _AsrResumePrefix prefix,
    required List<TranscriptSegment>? incomingSegments,
    required String incomingText,
    required String incomingDraftText,
    required bool isFinal,
  }) {
    final prefixSegs = prefix.segments;
    final hasPrefixSegs = prefixSegs != null && prefixSegs.isNotEmpty;
    final hasIncomingSegs =
        incomingSegments != null && incomingSegments.isNotEmpty;
    if (hasPrefixSegs && hasIncomingSegs) {
      final shifted = _shiftResumeSegments(
        incomingSegments,
        offsetMs: prefix.offsetMs,
        floorMs: prefixSegs.last.endMs,
      );
      return List<TranscriptSegment>.unmodifiable(<TranscriptSegment>[
        ...prefixSegs,
        ...shifted,
      ]);
    }
    if (hasPrefixSegs && !hasIncomingSegs) {
      if (!isFinal &&
          incomingDraftText.isNotEmpty &&
          incomingText == incomingDraftText) {
        return List<TranscriptSegment>.unmodifiable(prefixSegs);
      }
      if (incomingText.isEmpty) {
        return List<TranscriptSegment>.unmodifiable(prefixSegs);
      }
      final floorMs = prefixSegs.last.endMs;
      final startMs = prefix.offsetMs < floorMs ? floorMs : prefix.offsetMs;
      final elapsedMs = _asrAudioElapsedMs(takeToken);
      final endMs = (elapsedMs != null && elapsedMs > startMs)
          ? elapsedMs
          : startMs;
      return List<TranscriptSegment>.unmodifiable(<TranscriptSegment>[
        ...prefixSegs,
        TranscriptSegment(
          startMs: startMs,
          endMs: endMs,
          text: incomingText,
        ),
      ]);
    }
    if (!hasPrefixSegs && hasIncomingSegs) {
      final prefixEndMs = prefix.offsetMs < 0 ? 0 : prefix.offsetMs;
      final prefixSeg = TranscriptSegment(
        startMs: 0,
        endMs: prefixEndMs,
        text: prefix.text,
      );
      final shifted = _shiftResumeSegments(
        incomingSegments,
        offsetMs: prefix.offsetMs,
        floorMs: prefixEndMs,
      );
      return List<TranscriptSegment>.unmodifiable(<TranscriptSegment>[
        prefixSeg,
        ...shifted,
      ]);
    }
    return null;
  }

  /// Attaches an active, unpaused recording to the ASR service right after ASR
  /// is enabled or switched to an active profile.
  void _attachLiveTakeToAsrIfRecording() {
    if (!asrEnabled) return;
    final currentToken = _appTake?.token ?? _takeToken;
    if ((recording || realtimeState.active) &&
        !recordingPaused &&
        currentToken != null &&
        currentToken != 0) {
      final fileId = _resolveFileIdForTakeToken(currentToken);
      _notifyAsrTakeStart(currentToken, fileId: fileId);
      if (fileId != null && fileId > 0) {
        _notifyAsrFileBound(currentToken, fileId);
      }
    }
  }

  /// Arms the active local engine on demand or probes and starts a cloud
  /// profile, then attaches any live unpaused recording.
  Future<void> _armOrStartActiveProfile() async {
    final switched = _asr.activeProfile;
    if (switched != null && AsrLocalEngineProfile.matches(switched)) {
      final availability = await _asr.checkLocalEngineModelReady(
        publishUnavailable: true,
      );
      if (!availability.available) {
        asrEnabled = false;
        _asrNotifiedTakeTokens.clear();
        _pendingAsrFinals.clear();
        _asrResumePrefixByToken.clear();
        _clearLivePartial(immediate: true);
        return;
      }
      asrEnabled = true;
      _asr.startLocalEngineOnDemand();
      _asrNotifiedTakeTokens.clear();
      _attachLiveTakeToAsrIfRecording();
      return;
    }
    try {
      final availability = await _asr.probe();
      if (availability.available) {
        asrEnabled = true;
        _asr.start();
        _asrNotifiedTakeTokens.clear();
        _attachLiveTakeToAsrIfRecording();
      } else {
        final failedHealth = _asr.health.value;
        final failedDetail = _asr.healthDetail.value;
        asrEnabled = false;
        _asrNotifiedTakeTokens.clear();
        _pendingAsrFinals.clear();
        _asrResumePrefixByToken.clear();
        _clearLivePartial(immediate: true);
        if (_asr.isStarted) {
          try {
            await _asr.stop();
          } catch (_) {}
          _asr.restoreProbeFailure(failedHealth, failedDetail);
        }
      }
    } catch (error) {
      final failedHealth = _asr.health.value;
      final failedDetail = _asr.healthDetail.value;
      asrEnabled = false;
      _asrNotifiedTakeTokens.clear();
      _pendingAsrFinals.clear();
      _asrResumePrefixByToken.clear();
      _clearLivePartial(immediate: true);
      if (_asr.isStarted) {
        try {
          await _asr.stop();
        } catch (_) {}
        _asr.restoreProbeFailure(failedHealth, failedDetail);
      }
      stderr.writeln(
        '[Asr] profile switch restart failed: '
        '${redactAsrSecretText('$error')}',
      );
    }
  }

  /// Ask the ASR service to stop [takeToken] and remember that its final is
  /// still in flight, so the shell keeps an auto-opened live detail page until
  /// the transcript lands (or the service fails/closes the take). Also captures
  /// any accumulated live partial text/segments before `_clearLivePartial`
  /// clears the UI so disabling ASR while the final is pending never loses it.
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
    if (_asrNotifiedTakeTokens.contains(takeToken) &&
        mayEmitFinal &&
        !_pendingAsrFinals.containsKey(takeToken) &&
        !_asrFinalizedTokens.contains(takeToken)) {
      var capturedText = '';
      List<TranscriptSegment>? capturedSegments;
      var capturedDraft = '';
      var capturedPartial = false;
      if (_livePartialTakeToken == takeToken &&
          (_livePartialText.isNotEmpty ||
              (_livePartialSegments != null &&
                  _livePartialSegments!.isNotEmpty) ||
              _livePartialDraftText.isNotEmpty)) {
        capturedText = _livePartialText;
        capturedSegments = _livePartialSegments == null
            ? null
            : List<TranscriptSegment>.unmodifiable(_livePartialSegments!);
        capturedDraft = _livePartialDraftText;
        capturedPartial = _livePartialResultPartial;
      } else {
        final resumePrefix = _asrResumePrefixByToken[takeToken];
        if (resumePrefix != null && resumePrefix.text.isNotEmpty) {
          capturedText = resumePrefix.text;
          capturedSegments = resumePrefix.segments;
          capturedPartial = resumePrefix.resultPartial;
        } else {
          final preserved = _preservedTakeTranscriptByToken[takeToken];
          if (preserved != null && preserved.text.isNotEmpty) {
            capturedText = preserved.text;
            capturedSegments = preserved.segments;
            capturedPartial = preserved.resultPartial;
          }
        }
      }
      _pendingAsrFinals[takeToken] = (
        fileId: fileId,
        path: path,
        sessionId: sessionId,
        text: capturedText,
        segments: capturedSegments,
        draftText: capturedDraft,
        elapsedMs: _asrAudioElapsedMs(takeToken),
        resultPartial: capturedPartial,
      );
    }
    _asr.stopTake(takeToken);
  }

  static const Set<String> _localEngineLiveIssueCodes = <String>{
    AsrErrorKeys.localEngineNotReady,
    AsrErrorKeys.localEngineStartFailed,
    AsrErrorKeys.localEngineUnavailable,
    AsrErrorKeys.localModelMissing,
  };

  /// Records the generic saved-recording hint for a local-engine error that
  /// ended a live take without a transcript. Returns true when the view
  /// changed.
  ///
  /// Fail-closed: only a non-revoked token above the file's reuse floor (raw
  /// order only; never minted here) that is currently attributable to the
  /// recording id is accepted.
  bool _recordLiveAsrIssue(AsrEvent event) {
    final token = event.takeToken;
    final code = event.code;
    if (token == 0 || code == null) return false;
    if (!_localEngineLiveIssueCodes.contains(code)) return false;
    if (_revokedAsrTokens.contains(token)) return false;
    final id = event.fileId ?? _resolveFileIdForTakeToken(token);
    if (id == null || id <= 0) return false;
    final floor = _asrFileReuseFloorOrderByFileId[id];
    if (floor != null) {
      final rawOrder = _asrTokenOrder[token] ?? 0;
      if (rawOrder == 0 || rawOrder <= floor) return false;
    }
    final attributable =
        _appTake?.token == token ||
        _takeToken == token ||
        _asrFileOwnerTokenByFileId[id] == token ||
        _asrFinalTokenByFileId[id] == token ||
        _takeIdentity.identityForToken(token)?.fileId == id;
    if (!attributable) return false;
    _liveAsrIssueByFileId[id] = (key: code, token: token);
    while (_liveAsrIssueByFileId.length >
        RecorderController._liveAsrIssueMaxEntries) {
      _liveAsrIssueByFileId.remove(_liveAsrIssueByFileId.keys.first);
    }
    return true;
  }

  void _handleAsrEvent(AsrEvent event) {
    if (_disposed || !asrEnabled) return;
    if (event.isError) {
      // ASR 服务的运行错误只记日志：转写失败绝不打扰录音主流程。
      stderr.writeln(
        '[Asr] error token=${event.takeToken} code=${event.code ?? "unknown"}',
      );
      final pendingRemoved = _pendingAsrFinals.remove(event.takeToken) != null;
      final issueRecorded = _recordLiveAsrIssue(event);
      if (pendingRemoved || issueRecorded) notifyListeners();
      return;
    }
    // App 只消费当前 App take 的事件；旧 token（含 ASR 服务精修期间的慢
    // final 走 partial 路径）一律静默丢弃，防止跨 take 污染。
    final expectedToken = _appTake?.token ?? _takeToken;
    if (event.isPartial) {
      if (expectedToken == null || event.takeToken != expectedToken) return;
      final incomingText = event.text?.trim() ?? '';
      if (incomingText.isEmpty) return;
      final resolvedFileId =
          event.fileId ?? _resolveFileIdForTakeToken(event.takeToken);
      if (!_transcriptWriteAllowed(
        takeToken: event.takeToken,
        fileId: resolvedFileId,
        source: 'asr_partial',
      )) {
        return;
      }
      final incomingDraft = event.draftText?.trim() ?? '';
      final prefix = _asrResumePrefixByToken[event.takeToken];
      final String combinedText;
      final List<TranscriptSegment>? combinedSegments;
      if (prefix != null && prefix.text.isNotEmpty) {
        combinedText = joinAsrText(prefix.text, incomingText);
        combinedSegments = _mergeResumeSegments(
          takeToken: event.takeToken,
          prefix: prefix,
          incomingSegments: event.segments,
          incomingText: incomingText,
          incomingDraftText: incomingDraft,
          isFinal: false,
        );
      } else {
        combinedText = incomingText;
        final segments = event.segments;
        combinedSegments = segments == null || segments.isEmpty
            ? null
            : List<TranscriptSegment>.unmodifiable(segments);
      }
      final tokenEdge = _livePartialTakeToken != event.takeToken;
      final priorPartial = tokenEdge ? false : _livePartialResultPartial;
      _livePartialTakeToken = event.takeToken;
      _livePartialText = combinedText;
      _livePartialSegments = combinedSegments;
      _livePartialDraftText = incomingDraft;
      // Sticky within one take token: a truncated event or a partial resume
      // prefix marks every later live partial of the same token.
      _livePartialResultPartial =
          priorPartial ||
          event.resultPartial ||
          (prefix?.resultPartial ?? false);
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
    if (!_transcriptWriteAllowed(
      takeToken: event.takeToken,
      fileId: event.fileId,
      source: 'asr_final',
    )) {
      return;
    }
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
    final incomingText = event.text?.trim() ?? '';
    final shownToken = _livePartialTakeToken;
    if (shownToken == event.takeToken) {
      _clearLivePartial(immediate: true);
    }
    final prefix = _asrResumePrefixByToken[event.takeToken];
    final String text;
    final List<TranscriptSegment>? segments;
    if (prefix != null && prefix.text.isNotEmpty) {
      if (incomingText.isEmpty) {
        text = prefix.text;
        segments = prefix.segments;
      } else {
        text = joinAsrText(prefix.text, incomingText);
        segments = _mergeResumeSegments(
          takeToken: event.takeToken,
          prefix: prefix,
          incomingSegments: event.segments,
          incomingText: incomingText,
          incomingDraftText: '',
          isFinal: true,
        );
      }
    } else {
      text = incomingText;
      final eventSegments = event.segments;
      segments = eventSegments == null || eventSegments.isEmpty
          ? null
          : List<TranscriptSegment>.unmodifiable(eventSegments);
    }
    if (text.isEmpty) {
      // 无有效文本（过短/静音）：没有可落库的内容，到此为止。
      _asrResumePrefixByToken.remove(event.takeToken);
      _preservedTakeTranscriptByToken.remove(event.takeToken);
      return;
    }
    final fileId =
        event.fileId ??
        identity.fileId ??
        _preservedTakeTranscriptByToken[event.takeToken]?.fileId;
    if (fileId == null) {
      // 没有 fileId 就没有可靠的落库键（路径只信 localPathsByFileId），
      // fail-closed：放弃这一份 final，不写任何 only-path 的悬空记录。
      stderr.writeln(
        '[Asr] final token=${event.takeToken} dropped: no fileId to bind',
      );
      return;
    }
    if (!_transcriptWriteAllowed(
      takeToken: event.takeToken,
      fileId: fileId,
      path: localPathsByFileId[fileId],
      source: 'asr_final',
    )) {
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
    _asrResumePrefixByToken.remove(event.takeToken);
    _preservedTakeTranscriptByToken.remove(event.takeToken);
    _asrFinalizedTokens.add(event.takeToken);
    while (_asrFinalizedTokens.length >
        RecorderController._asrFinalTokenMaxEntries) {
      _asrFinalizedTokens.remove(_asrFinalizedTokens.first);
    }
    final path = localPathsByFileId[fileId];
    // 不同 token 的 final 绝不拼接：同一 fileId 只能是新 take 复用了旧 id，
    // 旧文本不属于本段。App 的暂停/恢复始终复用同一个 token，跨 token 只
    // 可能是另一个 take；同一 token 的重放/重连 final 也整体覆盖。
    transcriptsByFileId[fileId] = text;
    if (path != null) transcriptsByPath[path] = text;
    if (segments != null) {
      transcriptSegmentsByFileId[fileId] = segments;
      if (path != null) transcriptSegmentsByPath[path] = segments;
    } else {
      transcriptSegmentsByFileId.remove(fileId);
      if (path != null) transcriptSegmentsByPath.remove(path);
    }
    _liveAsrIssueByFileId.remove(fileId);
    _asrFinalTokenByFileId[fileId] = event.takeToken;
    while (_asrFinalTokenByFileId.length > RecorderController._asrFinalTokenMaxEntries) {
      _asrFinalTokenByFileId.remove(_asrFinalTokenByFileId.keys.first);
    }
    _claimAsrFileOwner(fileId, event.takeToken);
    final resultPartial =
        event.resultPartial || (prefix?.resultPartial ?? false);
    final metadataKey = _recordingKey(fileId: fileId, path: path);
    final existingMeta = _transcriptMetadata[metadataKey];
    _transcriptMetadata[metadataKey] = TranscriptMetadata(
      provider: _activeAsrProviderId(),
      sourceLanguage: existingMeta?.sourceLanguage,
      revision: existingMeta?.revision ?? 0,
      partial: resultPartial,
    );
    _noteIdTranscriptWrite(
      fileId: fileId,
      authorToken: event.takeToken,
      path: path,
    );
    stderr.writeln(
      '[Asr] final stored file=$fileId path=${path == null ? "-" : "yes"} '
      'len=${text.length} token=${event.takeToken}',
    );
    unawaited(_persistTranscripts());
    _notifyLivePartialUpdate(immediate: true);
  }

  /// True when [fileId]/[path] currently holds a non-empty transcript whose
  /// metadata is absent (legacy complete) or not marked partial.
  ///
  /// Negative controls: an existing partial transcript or an empty/absent one
  /// is not protected and may be replaced.
  bool _hasCompleteExistingTranscript({
    required int fileId,
    required String path,
  }) {
    final pathText = transcriptsByPath[path];
    final idText = transcriptsByFileId[fileId];
    final existing = pathText != null && pathText.trim().isNotEmpty
        ? pathText
        : idText;
    if (existing == null || existing.trim().isEmpty) return false;
    final metadata = _transcriptMetadata[_recordingKey(
      fileId: fileId,
      path: path,
    )];
    return metadata == null || !metadata.partial;
  }

  /// 双 key 落库（与 [_handleAsrFinal] 同形态）；只在已有 `file:<id>`
  /// metadata 时 revision+1，让旧译文因 sourceRevision 不匹配不再显示
  /// （译文数据保留）。不写也不删 `_asrFinalTokenByFileId`——provenance 只
  /// 属于 App take。持久化失败保留内存文本并返回 doneUnpersisted。
  ///
  /// When [partial] is true and an existing complete transcript is present,
  /// the existing text, segments, metadata, revision and translation are left
  /// untouched and [LocalTranscriptionStatus.keptExisting] is returned.
  Future<LocalTranscriptionOutcome> _applyLocalTranscript({
    required int fileId,
    required String path,
    required String text,
    List<TranscriptSegment>? segments,
    String? notice,
    String? noticeKey,
    int deleteSeqFloor = -1,
    bool partial = false,
  }) async {
    if (!_transcriptWriteAllowed(
      fileId: fileId,
      path: path,
      deleteSeqFloor: deleteSeqFloor,
      source: 'offline',
    )) {
      return LocalTranscriptionOutcome.failed(
        AppL10n.current.errorRecordingNotFoundRefresh,
      );
    }
    if (partial &&
        _hasCompleteExistingTranscript(fileId: fileId, path: path)) {
      _liveAsrIssueByFileId.remove(fileId);
      final l = AppL10n.current;
      return LocalTranscriptionOutcome(
        status: LocalTranscriptionStatus.keptExisting,
        message: notice == null
            ? l.asrLocalKeptExistingTranscript
            : '${l.asrLocalKeptExistingTranscript}\n$notice',
        notice: notice,
        noticeKey: noticeKey,
        partial: true,
      );
    }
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
      partial: partial,
    );
    _noteIdTranscriptWrite(fileId: fileId, authorToken: 0, path: path);
    _liveAsrIssueByFileId.remove(fileId);
    try {
      await _persistTranscripts(strict: true);
      return LocalTranscriptionOutcome.done(
        text,
        notice: notice,
        noticeKey: noticeKey,
        partial: partial,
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
        partial: partial,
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
  void _notifyAsrTakeStart(int takeToken, {int? fileId}) {
    if (!asrEnabled || takeToken == 0) return;
    _noteAsrTokenOrder(takeToken);
    if (!_asrNotifiedTakeTokens.add(takeToken)) return;
    while (_asrNotifiedTakeTokens.length >
        RecorderController._asrFinalTokenMaxEntries) {
      _asrNotifiedTakeTokens.remove(_asrNotifiedTakeTokens.first);
    }
    _asrFinalizedTokens.remove(takeToken);
    _armAsrResumePrefixIfPreserved(takeToken, fileId: fileId);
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
