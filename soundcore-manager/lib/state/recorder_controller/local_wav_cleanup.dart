part of '../recorder_controller.dart';

extension _RecorderControllerLocalWavCleanup on RecorderController {
  /// Throttles the per-slice calls from the live stream.
  ///
  /// [refreshLocalStorageUsage] stats every export, which must not run at the
  /// realtime state rate (50 Hz). This is a leading + trailing throttle, not a
  /// debounce: the first call outside [localStorageRefreshMinInterval] (or any
  /// [immediate] call) refreshes now, and calls inside the window coalesce into
  /// a single trailing refresh that fires when the window ends — while the
  /// burst is still running. A debounce would be starved for the whole take.
  ///
  /// [immediate] is for one-shot user actions and the end of a take: it also
  /// cancels a pending trailing refresh so the action is reflected at once and
  /// counted only once. The generation guard inside
  /// [refreshLocalStorageUsage] keeps its existing "last starter wins" meaning;
  /// this scheduler changes only *when* refreshes start, never that rule.
  void _scheduleLocalStorageRefresh({bool immediate = false}) {
    if (_disposed) return;
    final now = _now();
    final last = _lastLocalStorageRefreshAt;
    if (immediate ||
        last == null ||
        now.difference(last) >= localStorageRefreshMinInterval) {
      _localStorageRefreshTimer?.cancel();
      _localStorageRefreshTimer = null;
      _lastLocalStorageRefreshAt = now;
      if (immediate) _forceWavScanOnNextRefresh = true;
      unawaited(refreshLocalStorageUsage());
      return;
    }
    // Inside the window: keep exactly one trailing refresh. Never cancel and
    // rebuild it here — a 50 Hz caller would push it out forever.
    var delay = localStorageRefreshMinInterval - now.difference(last);
    // `_now` is wall-clock injectable. A clock that moved backwards would make
    // `now - last` negative and stretch the delay by the rollback amount; clamp
    // it so the strip updates at most one interval late, never an hour late.
    if (delay > localStorageRefreshMinInterval) {
      delay = localStorageRefreshMinInterval;
    } else if (delay.isNegative) {
      delay = Duration.zero;
    }
    _localStorageRefreshTimer ??= Timer(delay, () {
      _localStorageRefreshTimer = null;
      if (_disposed) return;
      _lastLocalStorageRefreshAt = _now();
      unawaited(refreshLocalStorageUsage());
    });
  }

  /// Everything that makes a whole WAV cleanup unsafe. Candidate-level
  /// play/lock checks live in [_verifyWavCandidateForDelete].
  ///
  /// [includeRunning] is false only for the re-checks inside
  /// [executeWavCleanup], which own `_wavCleanupRunning` themselves.
  String? _wavCleanupBlockedReason({bool includeRunning = true}) {
    if (includeRunning && _wavCleanupRunning) {
      return '正在清理 WAV，请稍后重试';
    }
    if (_liveProcessing) return '录音正在使用，请结束后再清理';
    if (recordingPaused) return '录音已暂停，请结束后再清理';
    if (realtimeState.active) return '正在接收录音，请结束后再清理';
    if (deviceTakeMayBeOpen) return '录音状态待确认，请先结束录音';
    if (_liveStartRunning != null) return '正在开始录音，请稍后重试';
    final deviceId = activeDevice?.id ?? lastKnownDevice?.id;
    if (infoForDevice(deviceId)?.recording == true) {
      return '设备正在录音，请结束后再清理';
    }
    final transfer = _transferMutationBlockedReason;
    if (transfer != null) return transfer;
    if (_wavConversions.isNotEmpty) {
      return '正在准备播放文件，请稍后重试';
    }
    if (_finalizingRecordings.isNotEmpty) return '录音正在保存，请稍后重试';
    return null;
  }

  Future<WavCleanupMarkerStore> _wavMarkerStore() async =>
      WavCleanupMarkerStore(await _localExportDirectory());

  /// Lists the exports directory and re-evaluates the cleanup rules.
  ///
  /// The 10 s cache only serves the storage strip; [prepareWavCleanup] and
  /// every delete step force a fresh scan.
  Future<WavCleanupPlan> _scanWavCleanup({
    bool force = false,
    bool includeRunning = true,
  }) async {
    final now = _now();
    final last = _lastWavStorageScanAt;
    if (!force &&
        last != null &&
        !now.isBefore(last) &&
        now.difference(last) < RecorderController.wavStorageScanMinInterval) {
      final cached = _wavCleanupPlan;
      if (cached != null) return cached;
    }
    WavCleanupPlan plan;
    try {
      plan = await WavCleanup.scan(
        exportsDirectory: await _localExportDirectory(),
        catalogPaths: Map<int, String>.of(localPathsByFileId),
        blockedReason: _wavCleanupBlockedReason(includeRunning: includeRunning),
        isLocked: (id, wavPath, opusPath) =>
            _isRecordingAudioLocked(id, wavPath) ||
            _isRecordingAudioLocked(id, opusPath) ||
            // The dry-run must already hide a file whose bytes are being
            // transcribed; the execute path re-checks per candidate.
            _localTranscriptionBlockedReason(fileId: id, path: wavPath) !=
                null ||
            _localTranscriptionBlockedReason(fileId: id, path: opusPath) !=
                null,
        isPlaying: (id, path) => playingPath == path || playingFileId == id,
        // A finalize-tail claim may still need the exact local copy; its
        // device delete must resolve before this WAV may go.
        isClaimed: (id) => _offlineDeleteClaims.containsKey(id),
        now: now,
      );
    } catch (error) {
      debugPrint('[WavCleanup] scan failed: $error');
      plan = const WavCleanupPlan(blockedReason: '无法读取本地录音目录，请稍后重试');
    }
    _lastWavStorageScanAt = now;
    _wavCleanupPlan = plan;
    return plan;
  }

  void _applyWavPlan(WavCleanupPlan plan) {
    _wavStorage = WavStorageBreakdown(
      count: plan.wavCount,
      bytes: plan.wavBytes,
      reclaimableCount: plan.reclaimableCount,
      reclaimableBytes: plan.reclaimableBytes,
      opusCount: plan.opusCount,
      opusBytes: plan.opusBytes,
      incompleteCount: plan.incompleteCount,
      incompleteBytes: plan.incompleteBytes,
      partialWavCount: plan.partialWavCount,
      partialWavBytes: plan.partialWavBytes,
    );
  }

  Future<void> _refreshWavStorage({
    bool force = false,
    bool includeRunning = true,
  }) async {
    final plan = await _scanWavCleanup(
      force: force,
      includeRunning: includeRunning,
    );
    if (_disposed) return;
    _applyWavPlan(plan);
  }

  /// Maps the sheet's id selection onto [plan].
  ///
  /// Returns an empty list when any selected id is no longer a candidate: the
  /// dry-run the user saw is stale, so the whole request is refused rather
  /// than silently deleting a different subset.
  List<WavCleanupCandidate> _selectedCandidates(
    WavCleanupPlan plan,
    Set<int> selection,
  ) {
    final byId = <int, WavCleanupCandidate>{
      for (final candidate in plan.candidates) candidate.fileId: candidate,
    };
    if (selection.any((id) => !byId.containsKey(id))) return const [];
    return [
      for (final candidate in plan.candidates)
        if (selection.contains(candidate.fileId)) candidate,
    ];
  }

  /// Whether [id] currently has a WAV conversion or download of its own.
  bool _partialCleanupBusyForId(int? id) {
    if (id == null) return false;
    if (downloadingFileId == id || _autoDownloadingFileId == id) return true;
    for (final path in _wavConversions.keys) {
      if (ExportCatalog.fileIdFromPath(path) == id) return true;
    }
    return false;
  }

  /// Controller-owned gates + filesystem re-proof for one candidate.
  ///
  /// Returns the refreshed candidate (with the exact proof just read) or a
  /// user-facing reason. Never deletes anything.
  Future<({WavCleanupCandidate? candidate, String? failure})>
  _verifyWavCandidateForDelete(WavCleanupCandidate candidate) async {
    final blocked = _wavCleanupBlockedReason(includeRunning: false);
    if (blocked != null) return (candidate: null, failure: blocked);
    // A long transcription can be running while the user starts a cleanup
    // from a stale preview; never unlink bytes that are being uploaded.
    final transcribing =
        _localTranscriptionBlockedReason(
          fileId: candidate.fileId,
          path: candidate.wavPath,
        ) ??
        _localTranscriptionBlockedReason(
          fileId: candidate.fileId,
          path: candidate.opusPath,
        );
    if (transcribing != null) {
      return (candidate: null, failure: transcribing);
    }
    if (_isRecordingAudioLocked(candidate.fileId, candidate.wavPath) ||
        _isRecordingAudioLocked(candidate.fileId, candidate.opusPath)) {
      return (candidate: null, failure: '录音正在使用');
    }
    if (playingPath == candidate.wavPath ||
        playingPath == candidate.opusPath ||
        playingFileId == candidate.fileId) {
      return (candidate: null, failure: '正在播放');
    }
    if (_offlineDeleteClaims.containsKey(candidate.fileId)) {
      return (candidate: null, failure: '设备端删除待确认，暂不清理');
    }
    final check = await WavCleanup.verifyCandidate(candidate);
    if (!check.passed) {
      return (candidate: null, failure: _wavSkipReasonText(check.skip!.reason));
    }
    // The WAV proof above only compares headers/sizes; it cannot see an
    // equal-length corrupted `.opus`. Keep the WAV when the bounded Opus probe
    // fails: the derived WAV is then the only locally readable copy.
    final verdict = await _probeOpusSamples(
      candidate.opusPath,
      fileId: candidate.fileId,
    );
    if (verdict != OpusSampleVerdict.ok) {
      return (candidate: null, failure: 'Opus 抽检失败，WAV 已保留');
    }
    // A claim can appear while the proof is being read; the WAV must survive
    // that window too. (This closes the verify window only — the unlink in
    // [executeWavCleanup] re-checks under [_withDeviceDeleteLock], which is
    // the only writer of the claim map.)
    if (_offlineDeleteClaims.containsKey(candidate.fileId)) {
      return (candidate: null, failure: '设备端删除待确认，暂不清理');
    }
    return (candidate: check.candidate, failure: null);
  }

  String _wavSkipReasonText(WavCleanupSkipReason reason) {
    switch (reason) {
      case WavCleanupSkipReason.blocked:
        return '当前状态不允许清理';
      case WavCleanupSkipReason.missingId:
      case WavCleanupSkipReason.missingOpus:
      case WavCleanupSkipReason.duplicateOpus:
      case WavCleanupSkipReason.duplicateWav:
        return '不是唯一的 WAV + Opus 组合';
      case WavCleanupSkipReason.notCatalogPath:
        return '不是当前本地录音路径';
      case WavCleanupSkipReason.opusEmpty:
      case WavCleanupSkipReason.opusNotFrameAligned:
      case WavCleanupSkipReason.opusIsOgg:
      case WavCleanupSkipReason.unreadable:
        return 'Opus 无法验证';
      case WavCleanupSkipReason.wavTooSmall:
      case WavCleanupSkipReason.wavHeaderMismatch:
        return 'WAV 头与 Opus 不匹配';
      case WavCleanupSkipReason.sizeMismatch:
        return 'WAV 与 Opus 大小不匹配';
      case WavCleanupSkipReason.opusNewerThanWav:
        return 'Opus 比 WAV 新';
      case WavCleanupSkipReason.recordingLocked:
        return '录音正在使用';
      case WavCleanupSkipReason.playing:
        return '正在播放';
      case WavCleanupSkipReason.changedWhileChecking:
        return '文件已变化';
      case WavCleanupSkipReason.deviceDeleteClaimed:
        return '设备端删除待确认，暂不清理';
    }
  }
}
