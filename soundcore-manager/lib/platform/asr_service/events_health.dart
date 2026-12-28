part of '../asr_service.dart';

extension _AsrServiceEventsHealth on AsrService {
  void _setHealth(AsrServiceHealth next) {
    if (_health.value == next) return;
    _health.value = next;
  }

  void _setDetail(String? detail) {
    final safe = detail == null ? null : _redactSensitive(detail);
    if (_healthDetail.value == safe) return;
    _healthDetail.value = safe;
  }

  /// Formats a failed-health detail with both the reason and an actionable
  /// next step (blueprint §7.1).
  String _failedHealthDetail(String reason) {
    final l = AppL10n.current;
    // Strip trailing sentence punctuation so joining with the English
    // `{reason}. Next: ...` template never produces `..`.
    final trimmed = reason
        .trim()
        .replaceFirst(RegExp(r'[.。!！?？;；:：]+$'), '')
        .trim();
    if (trimmed.isEmpty) return l.asrHealthFailedNextStep;
    return l.asrHealthFailedWithNextStep(trimmed, l.asrHealthFailedNextStep);
  }

  void _setFailedHealth(String reason) {
    _setHealth(AsrServiceHealth.failed);
    _setDetail(_failedHealthDetail(reason));
  }

  void _restoreProbeFailure(AsrServiceHealth health, String? detail) {
    if (_events.isClosed || _started) return;
    if (health != AsrServiceHealth.failed &&
        health != AsrServiceHealth.unavailable) {
      return;
    }
    _setHealth(health);
    _setDetail(detail);
  }

  void _clearFailedHealthForProfile(String profileId) {
    if (_events.isClosed || _shuttingDown) return;
    if (_profileUnsupportedSchema ||
        _profileCorrupt ||
        _profileBlocked ||
        _secretSavePending) {
      return;
    }
    final active = _runtimeActiveProfile;
    if (active == null || active.id != profileId) return;
    final current = _health.value;
    if (current != AsrServiceHealth.failed &&
        current != AsrServiceHealth.unavailable) {
      return;
    }
    _autoDowngradeToBatch = false;
    _setHealth(AsrServiceHealth.stopped);
    final l = AppL10n.current;
    if (AsrLocalEngineProfile.matches(active)) {
      _setDetail(l.asrHealthAvailable(l.asrConfigModeBatch));
    } else {
      _setDetail(l.asrHealthNotEnabled);
    }
  }

  // ── Session callbacks (called from _TakeSession) ─────────────────────

  void _sessionReady(_TakeSessionHandle session) {
    if (!_started || _shuttingDown || session.isStopping) return;
    _setHealth(AsrServiceHealth.ready);
    _setDetail(
      _withTransportNote(
        AppL10n.current.asrHealthReady(session.transportLabel),
      ),
    );
    _flushPendingTakes();
  }

  /// Restores ready health after a local-engine take that was stopped before
  /// the engine was ready completed successfully through the stop-wait path.
  /// [_sessionReady] stays gated by `session.isStopping`, so a stopping take
  /// never raises health while it waits; only its successful completion
  /// reports the engine is healthy again and clears a stale failure detail.
  /// Queued takes are not flushed here.
  void _sessionStopWaitReady(_TakeSessionHandle session) {
    if (!_started || _shuttingDown) return;
    _setHealth(AsrServiceHealth.ready);
    _setDetail(
      _withTransportNote(
        AppL10n.current.asrHealthReady(session.transportLabel),
      ),
    );
  }

  void _sessionRecovering(_TakeSessionHandle session, String detail) {
    if (!_started || _shuttingDown || session.isStopping) return;
    // The external enum stays at six values; "recovering" is represented as
    // starting plus a detail line, so the controller never sees a failed edge
    // for a reconnect attempt.
    _setHealth(AsrServiceHealth.starting);
    _setDetail(detail);
  }

  void _sessionLost(_TakeSessionHandle session, String reason) {
    if (!_started || _shuttingDown) return;
    if (_settings.mode == AsrMode.auto) _autoDowngradeToBatch = true;
    _setFailedHealth(reason);
    _emitError(session, 'session_lost');
  }

  void _sessionAuthFailed(_TakeSessionHandle session, String reason) {
    if (!_started || _shuttingDown) return;
    _setFailedHealth(reason);
    _emitError(session, 'auth_failed');
  }

  void _sessionBatchFailed(_TakeSessionHandle session, String reason) {
    // Stop-phase batch failures (for example LFASR finalization timing out
    // while the take is stopping) must still reach health instead of being
    // swallowed as if the session had already finished cleanly.
    if (!_started || _shuttingDown) return;
    _setFailedHealth(reason);
  }

  void _noteAutoDowngrade(String reason) {
    _autoDowngradeToBatch = true;
    _transport = _Transport.batch;
    _transportPrepared = true;
    _log('[ASR] auto: 流式握手失败，本 take 起降级为批量：$reason');
    if (!_started || _shuttingDown) return;
    _setHealth(AsrServiceHealth.ready);
    _setDetail(AppL10n.current.asrHealthStreamFallbackBatch);
    _flushPendingTakes();
  }

  void _emitPartial(
    _TakeSessionHandle session,
    String text, {
    List<TranscriptSegment>? segments,
    String? draftText,
    bool resultPartial = false,
  }) {
    _emit(
      AsrEvent(
        type: 'partial',
        takeToken: session.token,
        fileId: session.fileId,
        text: text,
        segments: segments,
        draftText: draftText,
        resultPartial: resultPartial,
      ),
    );
  }

  void _emitFinal(
    _TakeSessionHandle session,
    String text, {
    List<TranscriptSegment>? segments,
    bool resultPartial = false,
  }) {
    _emit(
      AsrEvent(
        type: 'final',
        takeToken: session.token,
        fileId: session.fileId,
        text: text,
        segments: segments,
        resultPartial: resultPartial,
      ),
    );
  }

  void _emitError(
    _TakeSessionHandle session,
    String code, {
    bool resultPartial = false,
  }) {
    _emit(
      AsrEvent(
        type: 'error',
        takeToken: session.token,
        fileId: session.fileId,
        code: code,
        resultPartial: resultPartial,
      ),
    );
  }

  /// Service-level failure without a live take session (probe/start). The
  /// controller ignores `takeToken: 0` for transcript gating but still records
  /// the error, so a failed probe is observable rather than silent.
  void _emitServiceError(String code) {
    _emit(AsrEvent(type: 'error', takeToken: 0, code: code));
  }

  /// Fails takes queued while health was `starting` and clears them so a
  /// later ready transition cannot start them late (and leak a PcmTap client
  /// plus a keep-ready reference).
  void _failPendingTakes(String code) {
    if (_pending.isEmpty) return;
    final queued = _pending.toList(growable: false);
    _pending.clear();
    for (final item in queued) {
      _emit(
        AsrEvent(
          type: 'error',
          takeToken: item.token,
          fileId: item.fileId,
          code: code,
        ),
      );
      _fileIds.remove(item.token);
    }
  }

  void _emit(AsrEvent event) {
    if (_events.isClosed) return;
    _events.add(event);
  }
}
