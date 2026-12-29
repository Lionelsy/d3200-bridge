part of '../recorder_controller.dart';

/// Why a BLE batch must stop before its next item, if anything.
enum _BleBatchStop { disconnected, recordingInUse }

/// Why a BLE batch may not start at all.
enum _BleBatchBlock {
  transferBusy,
  wavCleanupRunning,
  recordingInUse,
  takeUnconfirmed,
  notConnected,
}

/// Memoised result of one Wi-Fi verification pass for a transfer run.
class _WifiVerification {
  const _WifiVerification({
    required this.run,
    required this.rawPaths,
    required this.failures,
  });

  final int run;
  final List<String> rawPaths;

  /// Failures keyed by raw path; an absent entry is a verified exact copy
  /// owned by the bound device.
  final Map<String, WifiExportFileStatus> failures;
}

extension _RecorderControllerWifiExport on RecorderController {
  /// Shared, fail-closed guard for the whole batch.
  ///
  /// This intentionally duplicates the single-file checks instead of calling
  /// [downloadFileOverBle] once per id: the UI's `busy` is not a security
  /// boundary, and a batch must refuse before any pull (not midway).
  _BleBatchBlock? _bleBatchDownloadBlockedReason(List<int> ids) {
    if (_bleBatchDownloadRunning) return _BleBatchBlock.transferBusy;
    if (_wavCleanupRunning) return _BleBatchBlock.wavCleanupRunning;
    if (_liveProcessing ||
        realtimeState.active ||
        _liveStartRunning != null ||
        _finalizingRecordings.isNotEmpty ||
        ids.any((id) => _isRecordingAudioLocked(id, localPathFor(id)))) {
      return _BleBatchBlock.recordingInUse;
    }
    if (deviceTakeMayBeOpen) return _BleBatchBlock.takeUnconfirmed;
    if (!connected || !_ble.isConnected) return _BleBatchBlock.notConnected;
    if (autoTransferActive ||
        activeBleDownloadFileId != null ||
        deletingDeviceFileIds.isNotEmpty ||
        !canDownloadOverBle) {
      return _BleBatchBlock.transferBusy;
    }
    return null;
  }

  UserMessage _bleBatchBlockMessage(_BleBatchBlock block) {
    return switch (block) {
      _BleBatchBlock.transferBusy => M.blockedTransferBusy,
      _BleBatchBlock.wavCleanupRunning => M.wavCleanupRunning,
      _BleBatchBlock.recordingInUse => M.blockedWaitForSave,
      _BleBatchBlock.takeUnconfirmed => M.blockedTakeUnknown,
      _BleBatchBlock.notConnected => M.connectBleFirst,
    };
  }

  /// Why the batch must not start its next item, if anything.
  ///
  /// [canDownloadOverBle] cannot be used here: it is false while this batch
  /// owns the pull by design.
  _BleBatchStop? _bleBatchStopReason() {
    if (!connected || !_ble.isConnected) return _BleBatchStop.disconnected;
    if (_liveProcessing ||
        realtimeState.active ||
        _liveStartRunning != null ||
        _finalizingRecordings.isNotEmpty ||
        deviceTakeMayBeOpen) {
      return _BleBatchStop.recordingInUse;
    }
    return null;
  }

  UserMessage _bleBatchStopMessage(_BleBatchStop stop) {
    return switch (stop) {
      _BleBatchStop.disconnected => M.connectionLost,
      _BleBatchStop.recordingInUse => M.recordingInUse,
    };
  }

  /// The single-item pull + convert + register body.
  ///
  /// Guards are the caller's job (the public single-file entry point and the
  /// batch loop both run them). Global cleanup (`downloadingFileId`, busy
  /// release, auto-transfer scheduling) stays with the caller so a batch does
  /// not release the transport or schedule a background pass between items.
  Future<_BleDownloadResult> _downloadFileOverBleCore(
    OfflineFileEntry file,
  ) async {
    if (_disposed) return _BleDownloadResult.cancelled;
    downloadingFileId = file.fileId;
    phase = AppPhase.busy;
    _setError(null);
    _setStatus(M.downloadingFile(file.title));
    _bleDownloadProgress = BleDownloadProgress(
      fileId: file.fileId,
      received: 0,
      expected: file.payloadBytes,
    );
    notifyListeners();
    var lastProgressAt = DateTime.fromMillisecondsSinceEpoch(0);
    try {
      await _yieldAutoTransfer();
      if (_disposed) return _BleDownloadResult.cancelled;
      // The auto transfer may have finished this file while yielding.
      if ((await _completeLocalExportIds([file])).contains(file.fileId)) {
        _setStatus(M.downloadedFile(file.title));
        return _BleDownloadResult.skipped;
      }
      if (_manualPullCancelRequested || _bleBatchCancelRequested) {
        _setStatus(M.downloadCancelled);
        return _BleDownloadResult.cancelled;
      }
      if (!encryptReady) await establishEncryptSession();
      if (!connected || !_ble.isConnected) {
        return _BleDownloadResult.disconnected;
      }
      if (_liveProcessing) return _BleDownloadResult.recordingInUse;
      // A live start owns the transport from the moment it is requested (it
      // has not published `realtimeState.active` until its `1A/07` completes).
      // Starting a manual pull in that window would put the pull's `1A/07`
      // right behind the live one and let its tail pollute the live export.
      if (realtimeState.active || _liveStartRunning != null) {
        _setStatus(M.blockedWaitForSave);
        return _BleDownloadResult.recordingInUse;
      }
      // Last cancellation checkpoint: `BleFilePull.pullFile` resets its own
      // `_cancelled` at entry, so a cancel that arrived during the yield or
      // the encrypt handshake would otherwise be lost.
      if (_manualPullCancelRequested || _bleBatchCancelRequested) {
        _setStatus(M.downloadCancelled);
        return _BleDownloadResult.cancelled;
      }

      phase = AppPhase.busy;
      notifyListeners();
      final pulled = await _pullDeviceFile(
        file,
        // `cancelBleBatchDownload` stops between items: the in-flight pull
        // (already on the wire, `1A/07` sent) must finish and be converted,
        // otherwise stopping would truncate the current item's `.part`.
        // Manual `cancelBleDownload` still aborts the pull immediately through
        // `_manualPullCancelRequested`.
        stillValid: () => !_manualPullCancelRequested,
        onProgress: (received, expected) {
          final now = DateTime.now();
          if (now.difference(lastProgressAt) <
              const Duration(milliseconds: 250)) {
            return;
          }
          lastProgressAt = now;
          _bleDownloadProgress = BleDownloadProgress(
            fileId: file.fileId,
            received: received,
            expected: expected,
          );
          _setStatus(_downloadProgressStatus(received, expected, file.title));
          notifyListeners();
        },
      );
      final rawPath = pulled.path;
      // The pull returned a verified file: record its provenance before any
      // conversion can register a derivative for it, still bound to the
      // device that owned the pull.
      _recordVerifiedDownload(
        rawPath,
        ExportOrigin.ble,
        expectedBytes: file.payloadBytes,
        device: (id: pulled.deviceId),
      );
      final path = await _autoConvertExportToWav(rawPath, register: false);
      // Same rule as the auto transfer: "已下载" must point at a real local
      // copy. A target removed while the pull was still writing stays missing.
      if (!await _isUsableLocalExport(path)) {
        logs = [
          'DOWNLOAD ${file.fileId} missing after conversion: $path',
          ...logs,
        ].take(80).toList();
        _setError(M.downloadFailed);
        _setStatus(M.downloadFailedStatus);
        return _BleDownloadResult.failed;
      }
      _registerExportedPaths([path]);
      _forgetFailedBackgroundWavConversion(file.fileId);
      _setStatus(M.downloadedFile(file.title));
      return _BleDownloadResult.downloaded;
    } on BleFilePullCancelled {
      _setStatus(M.downloadCancelled);
      return _BleDownloadResult.cancelled;
    } catch (e) {
      _setError(M.downloadFailed);
      _setStatus(M.downloadFailedStatus);
      return _BleDownloadResult.failed;
    }
  }

  Future<Set<int>> _completeLocalExportIds(
    Iterable<OfflineFileEntry> deviceFiles,
  ) async {
    final complete = <int>{};
    // `deviceFiles` is normally the controller's live `files` list, and the
    // awaits below let a delete or a new list page remove entries in place
    // (`files.removeWhere`). Iterating the live list threw
    // ConcurrentModificationError mid-pass; snapshot it so the pass answers
    // for the inventory it started with.
    for (final file in deviceFiles.toList()) {
      // Any exact candidate counts: a bad derived WAV (a finalize tail frame
      // that libopus could not decode) must not hide a byte-exact `.opus` of
      // the same id from the completion set.
      if (await _resolveCompleteOfflineCopy(file) != null) {
        complete.add(file.fileId);
      }
    }
    return complete;
  }

  Future<void> _refreshPendingWifiExport() async {
    if (_disposed) return;
    final seq = ++_pendingWifiRefreshSeq;
    final done = Completer<void>();
    _pendingWifiRefreshDone = done;
    try {
      // A device-bound resume record is only resumable by its own recorder, so
      // the probe waits until the persisted device is known.
      try {
        await _persistedDeviceLoaded;
      } catch (_) {
        // A failed persisted-device load settles the probe to "no device".
      }
      if (!await _stillCurrentPendingWifiRefresh(seq)) return;
      _syncWifiDeviceId();
      var next = false;
      try {
        final plan = await _wifi.pendingBatch();
        if (!await _stillCurrentPendingWifiRefresh(seq)) return;
        next = plan != null;
      } catch (e) {
        logAppError('pending Wi-Fi export probe', e);
        if (!await _stillCurrentPendingWifiRefresh(seq)) return;
      }
      if (next == _hasPendingWifiExport) return;
      _hasPendingWifiExport = next;
      notifyListeners();
    } finally {
      if (identical(_pendingWifiRefreshDone, done)) {
        _pendingWifiRefreshDone = null;
      }
      if (!done.isCompleted) done.complete();
    }
  }

  /// A newer probe (persisted-device settle, device switch) supersedes [seq]:
  /// wait for the newest one so callers of this refresh observe its outcome
  /// instead of the pre-probe state. Returns whether [seq] is still current.
  Future<bool> _stillCurrentPendingWifiRefresh(int seq) async {
    while (!_disposed && seq != _pendingWifiRefreshSeq) {
      final newer = _pendingWifiRefreshDone;
      if (newer == null) break;
      await newer.future;
    }
    return !_disposed && seq == _pendingWifiRefreshSeq;
  }

  /// Restores a cancelled/discarded outcome after the shared handshake it was
  /// waiting for publishes its late success/failure.
  ///
  /// The handshake is shared and session-scoped, so cancelling a pending
  /// resume cannot abort it. Only a still-current run with no newer Wi-Fi
  /// outcome owner may be restored.
  void _scheduleSupersededHandshakeUndo({
    required Future<bool> handshake,
    required int run,
    _StatusSnapshot? status,
    _ErrorSnapshot? error,
  }) {
    final epoch = ++_wifiOutcomeEpoch;
    void restore() {
      if (_disposed ||
          run != _wifiExportRun ||
          epoch != _wifiOutcomeEpoch ||
          isWifiExportSession ||
          isExporting ||
          needsWifiJoin ||
          _wifiResumeTransferRunning) {
        return;
      }
      final currentStatus = _captureStatus();
      final currentError = _captureError();
      final statusChanged = status == null
          ? currentStatus.source != null || currentStatus.text != null
          : !_sameStatusSnapshot(currentStatus, status);
      final errorChanged = error == null
          ? currentError.source != null || currentError.text != null
          : !_sameErrorSnapshot(currentError, error);
      if (!statusChanged && !errorChanged) return;
      if (statusChanged) {
        if (status == null) {
          _setStatus(null);
        } else {
          _restoreStatus(status);
        }
      }
      if (errorChanged) {
        if (error == null) {
          _setError(null);
        } else {
          _restoreError(error);
        }
      }
      notifyListeners();
    }

    unawaited(
      handshake.then<void>(
        (_) => restore(),
        onError: (Object _) => restore(),
      ),
    );
  }

  /// Publishes one Wi‑Fi export progress event.
  ///
  /// The service emits one event per WebSocket slice (~50 Hz) while a file
  /// transfers, and [exportProgress] is read synchronously by the next UI
  /// build. Only the byte counters are progress: they are coalesced into one
  /// leading + one trailing notify per 150 ms window. Everything that changes
  /// what the UI shows (phase, file, message, credentials, endpoint, saved
  /// paths, error) is an edge and publishes immediately — a cancel or a phase
  /// switch may never wait for the window.
  void _onWifiProgress(ExportProgress p) {
    if (_disposed) return;
    final previous = exportProgress;
    // A raw `done` with no network stage while the pre-teardown verification
    // has not published yet is the verifying snapshot: its message must not be
    // repeated as detail under the verifying headline.
    final next =
        p.phase == ExportPhase.done &&
            p.autoJoinStage == null &&
            !wifiExportVerified
        ? p.copyWith(verifyingIntegrity: true)
        : p;
    exportProgress = next;
    if (next.phase != ExportPhase.idle && _wifiHotspotRecoveryNotice != null) {
      _wifiHotspotRecoveryNotice = null;
    }
    if (next.autoJoinStage == WifiAutoJoinStage.attention) {
      _wifiHotspotAttention = true;
    } else if (next.autoJoinStage == WifiAutoJoinStage.restored ||
        next.autoJoinStage == WifiAutoJoinStage.left) {
      _wifiHotspotAttention = false;
    }
    final now = _now();
    final last = _lastWifiProgressNotifyAt;
    if (last == null) {
      // First event after a reset: publish it now and hold the window open
      // with one trailing tick, so a following coalesced progress update is
      // never dropped.
      _notifyWifiProgressNow(now, armTail: true);
      return;
    }
    if (_wifiProgressIsEdge(previous, next)) {
      // The edge supersedes the pending tick: the state it would have
      // published is already included in this notify.
      _notifyWifiProgressNow(now);
      return;
    }
    if (now.difference(last) >= RecorderController._wifiProgressNotifyInterval) {
      // The leading edge of the next window opens a trailing tick as well.
      _notifyWifiProgressNow(now, armTail: true);
      return;
    }
    _scheduleWifiProgressNotifyTail(now);
  }

  /// Republishes the latest progress immediately, superseding any pending
  /// tail. [armTail] keeps the window open with one trailing tick.
  void _notifyWifiProgressNow(DateTime now, {bool armTail = false}) {
    _wifiProgressNotifyTail?.cancel();
    _wifiProgressNotifyTail = null;
    _lastWifiProgressNotifyAt = now;
    notifyListeners();
    if (armTail) _scheduleWifiProgressNotifyTail(now);
  }

  /// True when [b] changes something the Wi‑Fi export UI renders.
  ///
  /// The byte counters are deliberately excluded: they are the progress that
  /// the throttle exists for. New [ExportProgress] fields must be added here,
  /// or a real edge would be delayed to the window end.
  bool _wifiProgressIsEdge(ExportProgress a, ExportProgress b) {
    final ae = a.endpoint;
    final be = b.endpoint;
    final sameEndpoint = ae == null || be == null
        ? ae == null && be == null
        : ae.ssid == be.ssid &&
              ae.password == be.password &&
              ae.ip == be.ip &&
              ae.port == be.port;
    return a.phase != b.phase ||
        a.message != b.message ||
        a.ssid != b.ssid ||
        a.password != b.password ||
        !sameEndpoint ||
        a.currentFileId != b.currentFileId ||
        a.currentFileIndex != b.currentFileIndex ||
        a.totalFiles != b.totalFiles ||
        !listEquals(a.savedPaths, b.savedPaths) ||
        a.error != b.error ||
        a.autoJoinStage != b.autoJoinStage ||
        a.verifyingIntegrity != b.verifyingIntegrity;
  }

  /// Schedules the single trailing notify for a progress-only update.
  ///
  /// Same shape as [_scheduleRealtimeNotifyTail]: not cancel + re-arm (a 50 Hz
  /// producer would push the window out forever), one timer only, and the
  /// callback verifies its own identity and clears the slot before publishing.
  void _scheduleWifiProgressNotifyTail(DateTime now) {
    if (_disposed || _wifiProgressNotifyTail != null) return;
    final last = _lastWifiProgressNotifyAt;
    if (last == null) return;
    var delay = RecorderController._wifiProgressNotifyInterval - now.difference(last);
    // `_now` is wall-clock injectable. A clock that moved backwards would
    // stretch the delay by the rollback amount; clamp it so the latest progress
    // lands at most one interval late.
    if (delay > RecorderController._wifiProgressNotifyInterval) {
      delay = RecorderController._wifiProgressNotifyInterval;
    } else if (delay.isNegative) {
      delay = Duration.zero;
    }
    late final Timer timer;
    timer = Timer(delay, () {
      if (!identical(_wifiProgressNotifyTail, timer)) return;
      _wifiProgressNotifyTail = null;
      if (_disposed) return;
      _lastWifiProgressNotifyAt = _now();
      notifyListeners();
    });
    _wifiProgressNotifyTail = timer;
  }

  /// Cancels a pending trailing notify and forgets the throttle baseline.
  ///
  /// Called when a run is replaced, cancelled, cleared or disposed: the next
  /// progress event must publish immediately instead of inheriting the window
  /// (or the timer) of a run that is gone.
  void _resetWifiProgressThrottle() {
    _wifiProgressNotifyTail?.cancel();
    _wifiProgressNotifyTail = null;
    _lastWifiProgressNotifyAt = null;
  }

  Future<void> _continuePendingWifiExport({required int run}) async {
    bool current() => !_disposed && run == _wifiExportRun;

    _syncWifiDeviceId();
    final plan = await _wifi.pendingBatch();
    if (!current()) return;
    if (plan == null) {
      await _refreshPendingWifiExport();
      return;
    }
    try {
      _wifi.autoJoinHotspot =
          (await AppSettingsStore.load()).wifiJoinMode == WifiJoinMode.auto;
    } catch (_) {
      _wifi.autoJoinHotspot = false;
    }
    if (!current()) return;
    _resetWifiExportResult();
    _resetWifiProgressThrottle();
    _pendingExportTargets = [for (final item in plan.items) item.entry];
    _setError(null);
    _wifiContinueBusyRun = run;
    phase = AppPhase.busy;
    _setStatus(M.continuingExport);
    notifyListeners();
    try {
      if (!encryptReady) {
        final handshake = establishEncryptSession();
        _wifiContinueHandshake = handshake;
        bool ok;
        try {
          ok = await handshake;
        } finally {
          if (identical(_wifiContinueHandshake, handshake)) {
            _wifiContinueHandshake = null;
          }
        }
        if (!current()) return;
        // Even if the shared handshake published `ready` (or failed), the
        // pending resume still owns the busy preparation window until its
        // SoftAP/join/transfer finishes.
        phase = AppPhase.busy;
        if (!ok) {
          _setStatus(M.decryptFailedReconnect);
          notifyListeners();
        }
      }
      if (_liveProcessing ||
          recording ||
          recordingPaused ||
          deviceTakeMayBeOpen ||
          downloadingFileId != null ||
          _bleBatchDownloadRunning ||
          !_ble.isConnected) {
        _pendingExportTargets = [];
        _setError(
          (_liveProcessing || recording || recordingPaused)
              ? M.saveBeforeExport
              : deviceTakeMayBeOpen
              ? M.blockedTakeUnknown
              : !_ble.isConnected
              ? M.connectBleFirst
              : M.blockedTransferBusy,
        );
        phase = connected ? AppPhase.ready : AppPhase.idle;
        notifyListeners();
        return;
      }
      _syncWifiDeviceId();
      final ep = await _wifi.openSoftAp(
        onConfigured: () async {
          if (!current()) return;
          _stopBatteryPoll();
          await _ble.disconnect();
        },
      );
      if (!current()) return;
      _wifiResumePlan = plan;
      _setStatus(M.connectWifiHotspot(ep.ssid));
      notifyListeners();
      final ready = await _wifi.waitForSoftApNetwork(endpoint: ep);
      if (!current()) return;
      if (!ready) {
        // A manual continue may have started (or already completed) the
        // resume transfer while this wait was pending; its wait failure is
        // then stale and must not rewind the transfer's phase or copy.
        if (_wifiResumeTransferRunning || _wifiResumePlan == null) return;
        _setStatus(M.autoJoinHotspotFailed);
        exportProgress = exportProgress.copyWith(
          phase: ExportPhase.awaitJoin,
          endpoint: exportProgress.endpoint ?? ep,
          ssid: exportProgress.ssid ?? ep.ssid,
          password: exportProgress.password ?? ep.password,
          clearAutoJoinStage: true,
          verifyingIntegrity: false,
        );
        notifyListeners();
        return;
      }
      await _runWifiResumeTransfer(run: run);
    } catch (e) {
      if (!current()) return;
      _wifiResumePlan = null;
      _pendingExportTargets = [];
      logAppError('Wi-Fi export transfer', e);
      final message = wifiExportErrorText(e);
      _resetWifiExportResult();
      exportProgress = exportProgress.copyWith(
        phase: ExportPhase.error,
        message: AppL10n.current.statusExportFailed,
        savedPaths: const [],
        error: message,
        clearAutoJoinStage: true,
        verifyingIntegrity: false,
      );
      _setErrorText(message);
      phase = connected ? AppPhase.ready : AppPhase.idle;
      _setStatus(M.exportFailed);
      notifyListeners();
    } finally {
      if (_wifiContinueBusyRun == run) _wifiContinueBusyRun = null;
      if (!_disposed && run == _wifiExportRun) {
        _reconnectBleAfterWifiExport();
        await _refreshPendingWifiExport();
        if (!_disposed && run == _wifiExportRun) {
          if (!isWifiExportSession && !needsWifiJoin) _releaseBusyIfIdle();
          notifyListeners();
        }
      }
    }
  }

  Future<({bool ran, List<String> paths})> _runWifiResumeTransfer({
    required int run,
  }) async {
    if (_wifiResumeTransferRunning) {
      return (ran: false, paths: const <String>[]);
    }
    final plan = _wifiResumePlan;
    if (plan == null) return (ran: false, paths: const <String>[]);
    _wifiResumeTransferRunning = true;
    _wifiResumeTransferRun = run;
    final targets = [for (final item in plan.items) item.entry];
    try {
      if (_disposed || run != _wifiExportRun) {
        return (ran: true, paths: const <String>[]);
      }
      _resetWifiExportResult();
      _syncWifiDeviceId();
      final boundDevice = (id: _wifi.deviceId);
      final hookToken = ++_wifiVerifyToken;
      Future<void> beforeTeardown(List<String> committedPaths) async {
        try {
          if (_disposed ||
              run != _wifiExportRun ||
              _wifiVerification?.run == run) {
            return;
          }
          await _verifyAndPublishWifiTransfer(
            run: run,
            token: hookToken,
            targets: targets,
            rawPaths: committedPaths,
            device: boundDevice,
          );
        } catch (e) {
          logAppError('Wi-Fi export verification', e);
          if (run == _wifiExportRun && hookToken == _wifiVerifyToken) {
            _wifiVerification = null;
          }
        }
      }

      final rawPaths = await _wifi.continuePendingBatch(
        beforeTeardown: beforeTeardown,
      );
      if (_disposed || run != _wifiExportRun) {
        return (ran: true, paths: const <String>[]);
      }
      final paths = await _applyWifiTransferResult(
        run: run,
        targets: targets,
        rawPaths: rawPaths,
        device: boundDevice,
      );
      if (_disposed || run != _wifiExportRun) {
        return (ran: true, paths: const <String>[]);
      }
      _wifiResumePlan = null;
      _pendingExportTargets = [];
      notifyListeners();
      return (ran: true, paths: paths);
    } catch (e) {
      if (_disposed || run != _wifiExportRun) {
        return (ran: true, paths: const <String>[]);
      }
      _wifiResumePlan = null;
      _pendingExportTargets = [];
      logAppError('Wi-Fi export transfer', e);
      final message = wifiExportErrorText(e);
      _resetWifiExportResult();
      exportProgress = exportProgress.copyWith(
        phase: ExportPhase.error,
        message: AppL10n.current.statusExportFailed,
        savedPaths: const [],
        error: message,
        clearAutoJoinStage: true,
        verifyingIntegrity: false,
      );
      _setErrorText(message);
      phase = connected ? AppPhase.ready : AppPhase.idle;
      _setStatus(M.exportFailed);
      notifyListeners();
      return (ran: true, paths: const <String>[]);
    } finally {
      if (_wifiResumeTransferRun == run) {
        _wifiResumeTransferRunning = false;
        _wifiResumeTransferRun = null;
      }
    }
  }

  /// Clears the structured Wi-Fi export result fields.
  void _resetWifiExportResult({bool verified = false}) {
    wifiExportVerified = verified;
    wifiExportSavedPaths = const [];
    wifiExportRejectedPaths = const [];
    wifiExportFileOutcomes = const [];
    _wifiExportAttemptedCount = 0;
    _wifiVerification = null;
    _wifiVerifyToken++;
  }

  /// Verifies [rawPaths] against the bound [device] once for a transfer run.
  Future<_WifiVerification> _verifyWifiTransfer({
    required int run,
    required int token,
    required List<OfflineFileEntry> targets,
    required List<String> rawPaths,
    required ({String? id})? device,
  }) async {
    _wifiVerificationPasses++;
    final byId = {for (final f in targets) f.fileId: f};
    final failures = <String, WifiExportFileStatus>{};
    for (final path in rawPaths) {
      if (_disposed || run != _wifiExportRun || token != _wifiVerifyToken) {
        break;
      }
      final target = byId[fileIdFromPath(path)];
      if (target == null) {
        failures[path] = await _unmatchedRawPathStatus(path);
        continue;
      }
      // Record the verified download for the device that owned the transfer
      // before a derived WAV is registered; the length check inside rejects
      // truncated bytes.
      _recordVerifiedDownload(
        path,
        ExportOrigin.wifi,
        expectedBytes: target.payloadBytes,
        device: device,
      );
      final problem = await _localExportCopyProblem(
        target,
        path,
        device: device,
      );
      if (problem != null) failures[path] = problem;
    }
    return _WifiVerification(
      run: run,
      rawPaths: List<String>.of(rawPaths),
      failures: failures,
    );
  }

  /// Status of a raw path that matches no export target.
  ///
  /// An unmatched path is never recorded or saved. When its id still names a
  /// current device file, that manifest entry decides whether the bytes or WAV
  /// duration are corrupt; every other outcome is `missingOrUnusable`.
  Future<WifiExportFileStatus> _unmatchedRawPathStatus(String path) async {
    final id = fileIdFromPath(path);
    if (id != null) {
      for (final file in files) {
        if (file.fileId != id) continue;
        // Ownership is not judged for an unmatched path; `(id: null)` keeps
        // the copy-problem check to the manifest/bytes rows only.
        final problem = await _localExportCopyProblem(
          file,
          path,
          device: (id: null),
        );
        if (problem == WifiExportFileStatus.integrityFailed) {
          return WifiExportFileStatus.integrityFailed;
        }
        break;
      }
    }
    return WifiExportFileStatus.missingOrUnusable;
  }

  /// Runs the pre-teardown verification pass and publishes its result.
  Future<void> _verifyAndPublishWifiTransfer({
    required int run,
    required int token,
    required List<OfflineFileEntry> targets,
    required List<String> rawPaths,
    required ({String? id})? device,
  }) async {
    final existing = _wifiVerification;
    if (existing != null &&
        existing.run == run &&
        listEquals(existing.rawPaths, rawPaths)) {
      return;
    }
    final v = await _verifyWifiTransfer(
      run: run,
      token: token,
      targets: targets,
      rawPaths: rawPaths,
      device: device,
    );
    if (_disposed || run != _wifiExportRun || token != _wifiVerifyToken) {
      return;
    }
    _wifiVerification = v;
    _publishWifiVerification(v, targets.length);
    notifyListeners();
  }

  /// Publishes the verified saved paths and structured per-file outcomes.
  void _publishWifiVerification(_WifiVerification v, int attemptedCount) {
    final saved = <String>[];
    final seen = <String>{};
    final outcomes = <WifiExportFileOutcome>[];
    for (final path in v.rawPaths) {
      final status = v.failures[path];
      if (status == null) {
        saved.add(path);
        continue;
      }
      final name = p.basename(path);
      if (seen.add(name)) {
        outcomes.add(WifiExportFileOutcome(fileName: name, status: status));
      }
    }
    wifiExportSavedPaths = List.unmodifiable(saved);
    wifiExportFileOutcomes = List.unmodifiable(outcomes);
    wifiExportRejectedPaths = List.unmodifiable([
      for (final o in outcomes) o.fileName,
    ]);
    _wifiExportAttemptedCount = attemptedCount;
    wifiExportVerified = true;
  }

  Future<List<String>> _applyWifiTransferResult({
    required int run,
    required List<OfflineFileEntry> targets,
    required List<String> rawPaths,
    ({String? id})? device,
  }) async {
    if (_disposed || run != _wifiExportRun) return const [];
    // Reuse the result the beforeTeardown hook verified for this exact list;
    // otherwise (no hook, throwing hook, mismatched list) verify once here and
    // supersede any hook still pending.
    final memo = _wifiVerification;
    _WifiVerification verification;
    if (memo != null &&
        memo.run == run &&
        listEquals(memo.rawPaths, rawPaths)) {
      verification = memo;
    } else {
      final token = ++_wifiVerifyToken;
      verification = await _verifyWifiTransfer(
        run: run,
        token: token,
        targets: targets,
        rawPaths: rawPaths,
        device: device,
      );
      if (_disposed || run != _wifiExportRun) return const [];
      _wifiVerification = verification;
      if (token == _wifiVerifyToken) {
        _publishWifiVerification(verification, targets.length);
        notifyListeners();
      }
    }
    if (_disposed || run != _wifiExportRun) return const [];
    final targetsById = {for (final f in targets) f.fileId: f};
    final statusByRawPath = Map<String, WifiExportFileStatus>.of(
      verification.failures,
    );
    final paths = <String>[];
    for (final path in rawPaths) {
      if (statusByRawPath.containsKey(path)) continue;
      final rawId = fileIdFromPath(path);
      final target = rawId == null ? null : targetsById[rawId];
      if (target == null) {
        statusByRawPath[path] = WifiExportFileStatus.missingOrUnusable;
        continue;
      }
      final conv = <String>[];
      final converted = await _autoConvertExportToWav(
        path,
        register: false,
        conversionFailures: conv,
      );
      if (converted != path) {
        if (await _localExportCopyProblem(target, converted, device: device) ==
            null) {
          paths.add(converted);
          continue;
        }
        // The derived WAV cannot prove the recording. Keep it out of the
        // catalogue so it cannot outrank the verified raw `.opus`; the raw
        // file remains the complete local copy.
        _exportProvenance.forget(converted);
        await _deleteQuietly(File(converted));
        statusByRawPath[path] = WifiExportFileStatus.wavConversionFailed;
        paths.add(path);
      } else {
        if (conv.isNotEmpty) {
          statusByRawPath[path] = WifiExportFileStatus.wavConversionFailed;
        }
        paths.add(path);
      }
    }
    if (_disposed || run != _wifiExportRun) return const [];
    // Outcomes in raw-path order, one per basename (first seen wins).
    final outcomes = <WifiExportFileOutcome>[];
    final seen = <String>{};
    for (final path in rawPaths) {
      final s = statusByRawPath[path];
      if (s == null) continue;
      final name = p.basename(path);
      if (seen.add(name)) {
        outcomes.add(WifiExportFileOutcome(fileName: name, status: s));
      }
    }
    // Only these verified paths may be shown as saved. The raw service
    // `savedPaths` may still contain an unregistered/partial file.
    wifiExportSavedPaths = List.unmodifiable(paths);
    wifiExportFileOutcomes = List.unmodifiable(outcomes);
    // File names only: this list answers "which files failed", never "why".
    // The raw exception stays in the app log (see _convertExportToWav).
    wifiExportRejectedPaths = List.unmodifiable([
      for (final o in outcomes) o.fileName,
    ]);
    _wifiExportAttemptedCount = targets.length;
    wifiExportVerified = true;
    final summary = summarizeWifiExportResult(
      verified: true,
      attemptedCount: targets.length,
      savedPaths: wifiExportSavedPaths,
      rejectedPaths: wifiExportRejectedPaths,
      outcomes: wifiExportFileOutcomes,
      progress: exportProgress,
      restoreUnconfirmed: wifiHotspotRestoreUnconfirmed,
    );
    // One fixed reason plus one action. Failing names belong in
    // wifiExportRejectedPaths and raw exceptions in the log; neither may be
    // spliced back into this banner/sheet/SnackBar/menu-bar copy.
    final exportErrorToken = summary.errorToken;
    final l = AppL10n.current;
    final exportError = exportErrorToken?.text(l);
    _registerExportedPaths(paths);
    // The export just wrote whole files: show their size now rather than
    // waiting out the throttle window.
    _scheduleLocalStorageRefresh(immediate: true);
    _pendingExportTargets = [];
    phase = connected ? AppPhase.ready : AppPhase.idle;
    _setStatus(
      paths.isEmpty
          ? M.exportDoneNoFiles
          : encryptReady
          ? M.exportedFilesDecrypted(paths.length)
          : M.exportedFiles(paths.length),
    );
    // WAV conversion runs per file after the transfer; surface failures and
    // rejected partial files instead of silently registering them.
    _setError(exportErrorToken);
    final hotspotStage = exportProgress.autoJoinStage;
    exportProgress = exportProgress.copyWith(
      phase: summary.resultPhase,
      message: paths.isEmpty
          ? l.statusExportDoneNoFiles
          : l.statusExportedFiles(paths.length),
      // Override the service's raw list: UI must consume the verified one.
      savedPaths: List.unmodifiable(paths),
      error: exportError,
      clearError: exportError == null,
      autoJoinStage: hotspotStage,
      clearAutoJoinStage: hotspotStage == null,
      verifyingIntegrity: false,
    );
    selecting = false;
    selectedFileIds.clear();
    notifyListeners();
    return paths;
  }

  void _reconnectBleAfterWifiExport() {
    if (!connected && bound && !_explicitDisconnect && !_ble.isConnecting) {
      _preserveOutcomeOnScan = true;
      unawaited(startScan());
    }
  }

  Future<bool> _reconnectBleForHotspotClose() async {
    if (_disposed) return false;
    if (_ble.isConnected) {
      if (encryptReady) return true;
      return establishEncryptSession(timeout: const Duration(seconds: 5));
    }
    if (!bound || _explicitDisconnect) return false;
    if (!_ble.isConnecting) {
      _preserveOutcomeOnScan = true;
      unawaited(startScan());
    }
    final deadline = DateTime.now().add(const Duration(milliseconds: 7000));
    while (!_disposed && DateTime.now().isBefore(deadline)) {
      if (_ble.isConnected) {
        if (encryptReady) return true;
        final ok = await establishEncryptSession(
          timeout: const Duration(seconds: 4),
        );
        if (ok) return true;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return false;
  }

  Future<void> _recoverWifiHotspotSession() async {
    if (_disposed) return;
    try {
      final result = await _wifi.recoverHotspotSession();
      if (_disposed) return;
      switch (result.outcome) {
        case WifiRecoveryOutcome.restored:
          _wifiHotspotAttention = false;
          _wifiHotspotRecoveryNotice = WifiHotspotRecoveryNotice.restored;
          notifyListeners();
        case WifiRecoveryOutcome.left:
          _wifiHotspotAttention = false;
          _wifiHotspotRecoveryNotice = WifiHotspotRecoveryNotice.left;
          notifyListeners();
        case WifiRecoveryOutcome.corruptDisconnected:
          _wifiHotspotAttention = false;
          _wifiHotspotRecoveryNotice = WifiHotspotRecoveryNotice.left;
          notifyListeners();
        case WifiRecoveryOutcome.notOnHotspot ||
            WifiRecoveryOutcome.none:
          _wifiHotspotAttention = false;
          _wifiHotspotRecoveryNotice = null;
        case WifiRecoveryOutcome.attention:
          _wifiHotspotAttention = true;
          _wifiHotspotRecoveryNotice = null;
          notifyListeners();
        case WifiRecoveryOutcome.unknown:
          break;
      }
    } catch (e) {
      logAppError('Wi-Fi hotspot recovery', e);
    }
  }

}
