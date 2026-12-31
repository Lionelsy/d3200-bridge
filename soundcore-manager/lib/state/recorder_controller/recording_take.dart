part of '../recorder_controller.dart';

extension _RecorderControllerRecordingTake on RecorderController {
  /// Remembers a start pressed during the previous take's finishing transport.
  ///
  /// The queue is a delay only: it creates no session and no App take, and it
  /// never sends `0x18/82 01`. The full [_startRecordChecked] flow (including
  /// the idle probe) runs when the stream reports its final inactive state, so
  /// a take the device opened in the meantime is still refused.
  ///
  /// [selfTestAttemptId] is null for a normal press. The queue remembers which
  /// press it belongs to: a takeover must tell the self-test that its attempt
  /// was abandoned instead of letting it adopt the new take's token.
  bool _queueStartAfterPreviousTake(int? selfTestAttemptId) {
    if (_startQueued) {
      if (_startQueuedAttemptId == selfTestAttemptId) {
        // A repeated press must not extend the wait: the first request keeps
        // its own [startQueueTimeout] bound.
        notifyListeners();
        return true;
      }
      if (selfTestAttemptId != null) {
        // A self-test press never takes over a queued normal start.
        return false;
      }
      // A normal press takes the queue over from a queued self-test. That run
      // owns no take yet, so it ends as superseded without any stop.
      final abandoned = _startQueuedAttemptId;
      _startQueuedAttemptId = null;
      if (abandoned != null && !_disposed) {
        _selfTest.onAttemptAbandoned(abandoned);
      }
      _startQueueTimer?.cancel();
      _startQueueTimer = null;
      _startQueued = false;
    }
    _startQueued = true;
    _startQueuedAttemptId = selfTestAttemptId;
    _startQueueTimer?.cancel();
    _startQueueTimer = Timer(startQueueTimeout, () {
      _startQueueTimer = null;
      if (!_startQueued) return;
      final abandoned = _startQueuedAttemptId;
      _startQueuedAttemptId = null;
      _startQueued = false;
      if (abandoned != null && !_disposed) {
        _selfTest.onAttemptAbandoned(abandoned);
      }
      _setStatus(M.autoStartTimedOut);
      _setError(M.previousSaveTimeout);
      notifyListeners();
    });
    _setStatus(M.savingPreviousTake);
    _setError(null);
    notifyListeners();
    return true;
  }

  /// Drops a queued start without touching the current take.
  void _clearQueuedStart() {
    _startQueueTimer?.cancel();
    _startQueueTimer = null;
    _startQueued = false;
    final abandoned = _startQueuedAttemptId;
    _startQueuedAttemptId = null;
    if (abandoned != null && !_disposed) {
      _selfTest.onAttemptAbandoned(abandoned);
    }
  }

  /// Runs the queued start once the previous live transport is gone.
  ///
  /// Deferred through [Timer.run]: [_onRealtimeState] runs synchronously in
  /// the realtime stream's listener, and the start flow (settings awaits,
  /// device probe, BLE writes) must never re-enter it.
  void _scheduleQueuedStartFlush() {
    if (!_startQueued || _startQueueFlushScheduled || _disposed) return;
    _startQueueFlushScheduled = true;
    Timer.run(() async {
      _startQueueFlushScheduled = false;
      if (_disposed || !_startQueued) return;
      // An explicit teardown or a dropped link is not a window to wait in:
      // `forceDisconnect` clears the queue at entry, but a link that vanishes
      // on its own may reach this timer first.
      if (!connected || _explicitDisconnect) {
        _clearQueuedStart();
        return;
      }
      // A still-finalizing transport is a newer window; its own inactive edge
      // schedules the next attempt.
      if (_liveTransportFinalizing) return;
      // The realtime final that released this queue may also have armed the
      // previous take's auto-delete pass for `deviceDeleteFlushDelay` later.
      // Let that pass decide before the start below clears its candidate.
      await _awaitDueDeviceDeleteFlush();
      if (_disposed || !_startQueued) return;
      if (!connected || _explicitDisconnect) {
        _clearQueuedStart();
        return;
      }
      if (_liveTransportFinalizing) return;
      // Detach the queue's attempt before clearing it: the flush is the one
      // path where a queued press continues, so it must never be reported as
      // abandoned. Everything else that drops the queue (stop, takeover,
      // disconnect, timeout) abandons it through [_clearQueuedStart].
      final attempt = _startQueuedAttemptId;
      _startQueuedAttemptId = null;
      _clearQueuedStart();
      _setStatus(M.startingRecording);
      notifyListeners();
      unawaited(
        _startRecordChecked(attempt).then((ok) {
          if (!ok && attempt != null && !_disposed) {
            _selfTest.onStartFailed(attempt);
          }
        }),
      );
    });
  }

  Future<bool> _startRecordChecked([int? selfTestAttemptId]) async {
    if (_startRecordInFlight) return false;
    _startRecordInFlight = true;
    var started = false;
    try {
      started = await _startRecordCheckedInner(selfTestAttemptId);
      return started;
    } finally {
      _startRecordInFlight = false;
      // Any early return/failure before a take is committed may have swallowed
      // a delete reschedule while the start window was open (including a
      // self-test cancelled during settings load or after `01`). Re-arm it
      // once both start-in-flight flags are down.
      if (!started && !_disposed) {
        _resumeAutoDeletesAfterStartAbort();
      }
    }
  }

  Future<bool> _startRecordCheckedInner([int? selfTestAttemptId]) async {
    bool selfTestCancelled() => _selfTestAttemptCancelled(selfTestAttemptId);
    await _settingsLoaded;
    if (_disposed) return false;
    if (selfTestCancelled()) return false;
    await _yieldAutoTransfer();
    // An explicit teardown that started while this flow was awaiting must not
    // be overtaken by the probe/write below.
    if (_disposed || _explicitDisconnect) return false;
    if (selfTestCancelled()) return false;
    if (_wifiExportBlocksRecording) {
      _setStatus(M.exportingRecording);
      _setError(M.exportingCannotStart);
      notifyListeners();
      return false;
    }
    // Never start a second take on top of a running/paused one.
    if (recording || recordingPaused) {
      _setStatus(M.deviceAlreadyRecording);
      _setError(M.deviceAlreadyRecordingError);
      notifyListeners();
      return false;
    }
    // A previous take may still own the live transport (status 0 arrived while
    // its realtime stream is alive, or the status frame was lost). On a live
    // link that press is queued instead of refused: the parked request runs
    // this whole flow (probe included) once the transport is gone. Offline or
    // on a dead link there is nothing to wait for, so the old refusal stands.
    if (_liveTransportFinalizing) {
      if (_canQueueStart) {
        return _queueStartAfterPreviousTake(selfTestAttemptId);
      }
      _setStatus(M.recordingSaving);
      _setError(M.previousRecordingSaving);
      notifyListeners();
      return false;
    }
    // This start satisfies any queued request: the queue only defers the
    // command, it never owns a second one.
    _clearQueuedStart();
    // Local clock saved before the probe so the §2.3 fileId timestamp gate can
    // never reject a file the device created a moment later.
    final startedAt = _now();
    // The start window opens before the idle probe: while the probe, drain,
    // journal or `01` is in flight the device may already belong to this new
    // take. Only the bounded pre-start drain may write deletes here; every
    // other concurrent delete pass is held fail-closed.
    _takeStartInProgress = true;
    try {
      // Probe once more right before starting: a take the user started on the
      // device (or another host) is not ours to delete.
      final deviceRecording = await _probeDeviceRecording();
      if (_disposed) return false;
      if (selfTestCancelled()) {
        _resumeAutoDeletesAfterStartAbort();
        return false;
      }
      if (deviceRecording == true) {
        _setStatus(M.deviceAlreadyRecording);
        _setError(M.deviceAlreadyRecordingError);
        notifyListeners();
        _resumeAutoDeletesAfterStartAbort();
        return false;
      }
      // Fail closed only when an earlier App take may still be open on this
      // device: an unanswered probe is not proof that a second take is safe.
      if (deviceRecording == null && deviceTakeMayBeOpen) {
        _setStatus(M.deviceRecordingUnknown);
        _setError(M.deviceMayStillRecord);
        notifyListeners();
        _resumeAutoDeletesAfterStartAbort();
        return false;
      }
      // §2.2.5: a new take never inherits the previous take's delete intent.
      //
      // Before the session token is reset, give a still-pending candidate a
      // bounded chance to finish on a device the probe just proved idle. A
      // manual start used to drop every candidate here, so a deletion the
      // finished take had already scheduled was silently skipped. The drain
      // only *uses* the existing guards (policy + fresh manifest + local-copy
      // checks); it never relaxes one.

      // Snapshot the idle evidence right after the probe. The delete drain and
      // the journal flush are the two awaits between `01` and this proof; a
      // device-key take (or a resumed device transport) that appears in either
      // window must never receive our start command on top of it.
      final idleEpoch = _connectionEpoch;
      final idleDeviceId = _currentOwnershipId;
      final idleReportedFileId = _deviceReportedFileId;
      final idleTakeMayBeOpen = deviceTakeMayBeOpen;
      final takeStartWindow = deviceRecording == false;
      if (takeStartWindow) {
        // A drain failure must never block the microphone; it only means the
        // candidates are left for the post-take flush / retirement.
        try {
          await _drainPendingDeviceDeletesBeforeStart(deviceDeletePreStartWait);
        } catch (error) {
          stderr.writeln('[MicMode] pre-start delete drain failed: $error');
        }
        if (_disposed) return false;
        if (selfTestCancelled()) {
          _resumeAutoDeletesAfterStartAbort();
          return false;
        }
        if (_abortIfStartLostIdle(
          startedAt: startedAt,
          preStartIds: files.map((entry) => entry.fileId).toSet(),
          idleEpoch: idleEpoch,
          idleDeviceId: idleDeviceId,
          idleReportedFileId: idleReportedFileId,
          idleTakeMayBeOpen: idleTakeMayBeOpen,
        )) {
          return false;
        }
      }
      await _resetDeviceDeleteSession();
      if (selfTestCancelled()) {
        _resumeAutoDeletesAfterStartAbort();
        return false;
      }
      final preStartIds = <int>{
        ...files.map((entry) => entry.fileId),
        // A take that finalized without a new token covered only part of its
        // pre-start inventory; the next take must still treat those ids as
        // pre-start.
        ..._lastStoppedPreStartIds,
      };
      // Write-ahead: if the process dies between this write and the live
      // session, the restart sees a `preparing` identity that can never be
      // resumed (fail closed). It carries no usable token.
      await _journalTakeNow(
        token: 0,
        owner: TakeOwner.app,
        phase: TakePhase.preparing,
        startedAt: startedAt,
        preStartIds: preStartIds,
      );
      // The preparing flush is the last await before `01`; re-check the same
      // idle evidence after it instead of trusting the one captured before it.
      if (_abortIfStartLostIdle(
        startedAt: startedAt,
        preStartIds: preStartIds,
        idleEpoch: idleEpoch,
        idleDeviceId: idleDeviceId,
        idleReportedFileId: idleReportedFileId,
        idleTakeMayBeOpen: idleTakeMayBeOpen,
      )) {
        return false;
      }
      if (selfTestCancelled()) {
        _journalTake(
          token: 0,
          owner: TakeOwner.app,
          phase: TakePhase.superseded,
          startedAt: startedAt,
          preStartIds: preStartIds,
        );
        _resumeAutoDeletesAfterStartAbort();
        return false;
      }
      // Pin the receive-order boundary immediately before 0x18/82 goes out: any
      // device_info received earlier belongs to the idle state before this take.
      _sampleTakeBaseline();
      final gate = _openStartAckGate(isResume: false);
      final sent = await _sendChecked(
        DeviceCommands.startRecord(),
        label: M.startingRecording,
        onWireStarted: () => gate.wireStarted = true,
      );
      if (!sent) {
        // The start never happened: the preparation is not a take identity.
        _journalTake(
          token: 0,
          owner: TakeOwner.app,
          phase: TakePhase.superseded,
          startedAt: startedAt,
          preStartIds: preStartIds,
        );
        // If the frame was already on the wire when a passive link drop
        // abandoned the wait, the device may still have started the take.
        _preserveUncertainAppStartOnWire(gate, sent: false);
        // The drain cancelled the settle/retry timers, so re-arm them
        // explicitly; a failed start keeps every candidate.
        _resumeAutoDeletesAfterStartAbort();
        // Frames deferred while `01` was in flight are not App-owned after a
        // failed write; replay them as device/background frames.
        _closeStartAckGateAndReplay(gate);
        return false;
      }
      if (!_startAckGateLive(gate)) {
        // A teardown or passive link drop superseded this start while `01` was
        // on the wire: never register a take or revive recording from it.
        // Unless this was an explicit teardown, keep the device-side latch so
        // exit/stop can still send `00` when that recorder is reachable.
        _preserveUncertainAppStartOnWire(gate, sent: true);
        _journalTake(
          token: 0,
          owner: TakeOwner.app,
          phase: TakePhase.superseded,
          startedAt: startedAt,
          preStartIds: preStartIds,
        );
        _resumeAutoDeletesAfterStartAbort();
        if (identical(_startAckGate, gate)) _discardStartAckGate();
        return false;
      }
      // Record that this take is App-owned before any status frame can arrive.
      _appTakeStarted = true;
      _markAppDeviceTakeOpen(deviceId: gate.deviceId);
      _pausedAppTakeMemo = null;
      // This successful `01` is the new take's transport generation: a list
      // request that was already in flight for the previous take keeps its old
      // stamp and may not rewrite this take's duration. The bump happens here,
      // after `_sendChecked` returned true, so a failed write never clears the
      // previous take's observation.
      _transportReportEpoch++;
      // Every successful App start mints a fresh take identity, even when the
      // probe timed out and no `_AppTake` (delete token) is created. The
      // realtime stream uses it to keep this take's bytes apart from a reused
      // file id.
      final takeToken = _mintTakeToken();
      _takeToken = takeToken;
      _resumeHint = null;
      _restoredTake = null;
      // A new take is a hard boundary: any previous non-terminal App identity
      // is superseded and can never be resumed or used as delete proof.
      _takeIdentity.supersedeOtherAppTakes(exceptToken: takeToken);
      _journalTake(
        token: takeToken,
        owner: TakeOwner.app,
        phase: TakePhase.starting,
        startedAt: startedAt,
        preStartIds: preStartIds,
      );
      // Only a confirmed-idle device gets an App take. A failed/timed-out probe
      // still starts (never block the user) but marks the take unverifiable.
      _appTake = deviceRecording == false
          ? _AppTake(
              startedAt: startedAt,
              preStartIds: preStartIds,
              token: takeToken,
            )
          : null;
      // A new take supersedes any still-pending stop fallback, the previous
      // take's cold-start arm, its last stopped file and any App-stop wait.
      _stopFallbackGeneration++;
      _disarmColdKick();
      _lastStoppedFileId = null;
      _clearAppStopWait();
      // This take's pre-start inventory is evidence for any later device take
      // that replaces it: the arm is one-shot, the ledger is not.
      _setColdTakePreStartIds(takeToken, preStartIds);
      // `01` is out: a candidate whose `1A/10` never went out can no longer be
      // proven to belong to the previous take (the device may reuse the id),
      // so it is retired fail closed. A written candidate keeps its
      // confirmation across the new take and is resolved by the next pass.
      _retireUnwrittenDeleteCandidatesForNewTake();
      // Optimistic; device will confirm via 0x18/0x82 or 1A06.
      _applyRecordStatus(1, source: 'app_start');
      if (selfTestCancelled()) {
        // The timed-out self-test already failed: keep the take identity
        // fail-closed (never auto-deletable), stop the device take right away,
        // and neither inject its token nor start an ASR session.
        final cancelledTake = _appTake;
        if (cancelledTake != null) {
          cancelledTake.identityUnproven = true;
        }
        _discardStartAckGate();
        await stopRecord();
        return false;
      }
      // Replay ACKs/announcements deferred while `01` was on the wire against
      // the App identity registered above (1A06 binds the file and starts the
      // live stream; a bare status-1 is a no-op after app_start).
      _closeStartAckGateAndReplay(gate);
      // The take is fully registered now (its own take boundary has already
      // fired), so the self-test can adopt this token for its own attempt.
      // A normal start (`selfTestAttemptId == null`) injects nothing.
      if (selfTestAttemptId != null) {
        _selfTest.onTakeToken(takeToken, attempt: selfTestAttemptId);
      }
      // 实时转写会话跟随本次 take 开启（fire-and-forget，绝不阻塞录音）。
      _notifyAsrTakeStart(takeToken);
      return true;
    } finally {
      _takeStartInProgress = false;
    }
  }

  /// Re-checks the idle evidence captured right after the start probe.
  ///
  /// The initial probe, the delete drain and the `preparing` journal flush are
  /// separated by awaits. Only the probe actually proved the device idle, so a
  /// take (or a teardown/link change) that appears in either window must abort
  /// the start instead of receiving `0x18/82 01` on top of it. The cleanup is
  /// exactly the failed-`01` path: the preparation never became a take and a
  /// still-pending delete candidate keeps its retry ladder.
  ///
  /// Returns true when the start was aborted.
  bool _abortIfStartLostIdle({
    required DateTime startedAt,
    required Set<int> preStartIds,
    required int idleEpoch,
    required String? idleDeviceId,
    required int? idleReportedFileId,
    required bool idleTakeMayBeOpen,
  }) {
    final deviceBusy =
        recording ||
        recordingPaused ||
        realtimeState.active ||
        _liveTransportFinalizing;
    final wifiExportBlocked = _wifiExportBlocksRecording;
    final lostIdle =
        _disposed ||
        _explicitDisconnect ||
        !connected ||
        !_ble.isConnected ||
        _connectionEpoch != idleEpoch ||
        // The owner key of the same unit can move from its raw id to its MAC
        // while the drain or the journal flush awaited; that is not a switch.
        !_ownershipIdsMatch(idleDeviceId, _currentOwnershipId) ||
        _deviceReportedFileId != idleReportedFileId ||
        (!idleTakeMayBeOpen && deviceTakeMayBeOpen);
    if (!deviceBusy && !wifiExportBlocked && !lostIdle) return false;
    _journalTake(
      token: 0,
      owner: TakeOwner.app,
      phase: TakePhase.superseded,
      startedAt: startedAt,
      preStartIds: preStartIds,
    );
    _deviceDeleteRetryAttempts = 0;
    if (_pendingDeviceDeletes.isNotEmpty) _scheduleDeviceDeleteFlush();
    if (!_disposed) {
      if (deviceBusy) {
        _setStatus(M.deviceAlreadyRecording);
        _setError(M.deviceAlreadyRecordingError);
      } else if (wifiExportBlocked) {
        _setStatus(M.exportingRecording);
        _setError(M.exportingCannotStart);
      } else {
        _setStatus(M.deviceIdleUnconfirmed);
        _setError(M.deviceMayBeRecording);
      }
      notifyListeners();
    }
    stderr.writeln(
      '[MicMode] start aborted before 01: '
      '${deviceBusy ? "device busy" : wifiExportBlocked ? "wifi export" : "idle proof lost"}',
    );
    return true;
  }

  /// Whether a realtime `done` for [take] may still retire it.
  ///
  /// An active stream is still running and will deliver its own final. A
  /// projection overwritten by another token's final may hide this take's
  /// stream, so a foreign token cannot prove this take is over. A long-paused
  /// take ended its stream with its own token (or never had one), so status 0
  /// is its terminal proof and no later `done` can retire it.
  bool _appTakeAwaitsRealtimeDone(_AppTake take) {
    if (realtimeState.active) return true;
    final token = realtimeState.takeToken;
    return token != null && token != take.token;
  }

  /// Ends the App-stop wait and its adoption latch.
  void _clearAppStopWait() {
    _appStopRequestedAt = null;
    _stopDeviceTakeToken = null;
  }

  void _markAppDeviceTakeOpen({String? deviceId}) {
    _appDeviceTakeOpenDevices.add(
      _ownershipIdForRawId(deviceId ?? _currentOwnershipId),
    );
  }

  void _clearAppDeviceTakeOpen() {
    _appDeviceTakeOpenDevices.clear();
  }

  /// A stop proof from another device must not clear this device's latch.
  void _clearAppDeviceTakeOpenForCurrentDevice() {
    _clearTakeLatchForCurrentDevice(_appDeviceTakeOpenDevices);
  }

  _StartAckGate _openStartAckGate({required bool isResume}) {
    final gate = _StartAckGate(
      isResume: isResume,
      generation: ++_startAckGeneration,
      deviceId: _currentOwnershipId,
    );
    _startAckGate = gate;
    return gate;
  }

  bool _startAckGateLive(_StartAckGate gate) =>
      identical(_startAckGate, gate) && !gate.tombstoned;

  /// Whether an App `01` that was on the wire or returned success may have
  /// opened a device take even though its gate is no longer live.
  ///
  /// A write that failed while still connected never reached the device and
  /// stays unlatchable. A successful write, or one that was already on the
  /// wire when the link dropped, is treated fail-closed: the device may hold
  /// the take, so exit/stop must still be able to send `00` after reconnect.
  /// Explicit teardown/dispose stays authoritative and does not re-arm it.
  void _preserveUncertainAppStartOnWire(
    _StartAckGate gate, {
    required bool sent,
  }) {
    if (_disposed || gate.tornDown) return;
    final mayHaveReachedDevice =
        sent ||
        (gate.wireStarted && (gate.linkDropped || _wireBroken));
    if (!mayHaveReachedDevice) return;
    _markAppDeviceTakeOpen(deviceId: gate.deviceId ?? _currentOwnershipId);
  }

  /// Closes the gate after a constraining status-0 for a start.
  void _clearDeferredRecordingFrames(_StartAckGate gate) {
    gate.deferred.removeWhere((frame) => frame.status == 1);
  }

  void _closeStartAckGateAndReplay(_StartAckGate gate) {
    if (!identical(_startAckGate, gate)) return;
    _startAckGate = null;
    if (gate.tombstoned || _disposed) return;
    final deferred = List<_DeferredRecordStatus>.of(gate.deferred);
    gate.deferred.clear();
    for (final frame in deferred) {
      if (_disposed) return;
      _applyRecordStatus(
        frame.status,
        fileId: frame.fileId,
        durationSec: frame.durationSec,
        source: frame.source,
        isResume: frame.isResume,
        rxSeq: frame.rxSeq,
      );
    }
  }

  void _tombstoneStartAckGate() {
    final gate = _startAckGate;
    if (gate == null) return;
    gate.tombstoned = true;
    gate.deferred.clear();
    _startAckGeneration++;
  }

  void _discardStartAckGate({bool linkDropped = false, bool tornDown = false}) {
    final gate = _startAckGate;
    if (gate != null) {
      if (linkDropped) gate.linkDropped = true;
      if (tornDown) gate.tornDown = true;
      gate.tombstoned = true;
      gate.deferred.clear();
    }
    _startAckGate = null;
    _startAckGeneration++;
  }

  /// Rebuilds the paused App take for resume/stop when the long-pause final or
  /// an idle poll already dropped the in-memory `_AppTake`.
  _AppTake? _pinPausedAppTake(int? fileIdHint) {
    final existing = _appTake;
    if (existing != null) return existing;
    final token = _takeToken;
    if (token == null || token <= 0) return null;
    final memo = _pausedAppTakeMemo;
    if (memo != null && memo.token == token) {
      if (memo.fileId == null && fileIdHint != null && fileIdHint > 0) {
        memo.fileId = fileIdHint;
      }
      if (memo.announcedFileId == null && memo.fileId != null) {
        memo.announcedFileId = memo.fileId;
      }
      return memo;
    }
    final stored = _takeIdentity.identityForToken(token);
    if (stored != null && stored.owner == TakeOwner.app && stored.token == token) {
      final take = _AppTake(
        startedAt: stored.startedAt,
        preStartIds: Set<int>.of(stored.preStartIds),
        token: token,
      );
      final hint =
          stored.fileId ?? ((fileIdHint != null && fileIdHint > 0) ? fileIdHint : null);
      take.fileId = hint;
      take.announcedFileId = hint;
      take.fileIdWasPreExisting = stored.fileIdWasPreExisting;
      take.identityUnproven = stored.identityUnproven;
      take.paused = true;
      return take;
    }
    return null;
  }

  void _applyRecordStatus(
    int status, {
    int? fileId,
    int? durationSec,
    String source = '',
    bool isResume = false,
    int? rxSeq,
  }) {
    final gate = _startAckGate;
    if (gate != null && source != 'app_start' && source != 'app_resume') {
      if (status == 1) {
        if (!gate.tombstoned) {
          gate.deferred.add(
            _DeferredRecordStatus(
              status: status,
              fileId: fileId,
              durationSec: durationSec,
              source: source,
              isResume: isResume,
              rxSeq: rxSeq,
            ),
          );
        }
        return;
      }
      if (status == 0) {
        if (gate.isResume) {
          // A resume must never be revived by a late ACK after a stop proof.
          _tombstoneStartAckGate();
        } else {
          // A start `01` already on the wire may still open the take after an
          // older stop proof. Drop recording frames queued before that proof
          // but keep the gate live so a successful write still registers the
          // App take and its stoppable latch.
          _clearDeferredRecordingFrames(gate);
        }
      }
    }
    if (!_settingsReady) {
      unawaited(
        _settingsLoaded.then((_) {
          if (!_disposed) {
            _applyRecordStatus(
              status,
              fileId: fileId,
              durationSec: durationSec,
              source: source,
              isResume: isResume,
              rxSeq: rxSeq,
            );
          }
        }),
      );
      return;
    }
    // Any stop proof clears the unresolved take before the duplicate-duration
    // early return below can swallow it. Owner-checked: a stop for device B
    // must not clear device A's flag. It also ends every cold-start arm and
    // pending App-stop wait from the take that just stopped.
    if (status == 0) {
      final appTakeOwnerMatches =
          _appDeviceTakeOpenDevices.isEmpty ||
          _takeLatchHoldsForCurrentDevice(_appDeviceTakeOpenDevices);
      _clearAppDeviceTakeOpenForCurrentDevice();
      if (appTakeOwnerMatches) _pausedAppTakeMemo = null;
      _clearDeviceTakeMayBeOpenForCurrentDevice();
      _disarmColdKick();
      _clearAppStopWait();
      // A stop proof ends any background sink this attempt opened.
      _clearAttemptBackgroundSink();
    }
    // A recording report for a file id that still has a delete candidate
    // during the pre-start drain means the device is using that file (or
    // reused the id). Drop the intent fail closed.
    if (status == 1) _discardDeleteCandidateReusedByTake(fileId);
    final wasRecording = recording;
    final prevWire = _recordWireStatus;
    final active = status == 1;
    final retargetFile = active && fileId != null && fileId > 0;
    // Set when the status-1 frame below mints a new device-boundary take.
    // That take is real even when the generic wire-status no-op return would
    // swallow it, so the return must still request its inventory.
    var deviceBoundaryTake = false;

    // ── status 2: App pause vs a late pause from the previous take ──────
    // `0x18/82` carries no file id. A pause this App did not request (or its
    // own echo, recorded in `_appPauseEpoch`) is only a *claim*: confirm it
    // after a settle beat with no audio arriving. Otherwise a duplicate pause
    // from take A would latch `paused` on the freshly started take B.
    if (status == 2) {
      final appOwnedPause =
          source == 'app_pause' ||
          source == 'pause_claim' ||
          _appPauseEpoch == _takeEpoch;
      if (!appOwnedPause) {
        if (!recording || recordingPaused) return;
        _armPauseClaim();
        return;
      }
    } else {
      _cancelPauseClaim();
      if (status == 1) _appPauseEpoch = -1;
    }

    // A take that cannot be this App's current take supersedes the 2 s stop
    // fallback armed by `stopRecord()` (its generation captures the old take).
    final boundTakeId = _appTake?.fileId;
    final currentFileId = _currentRecording?.fileId;
    final newTake =
        active &&
        source != 'app_resume' &&
        ((source == 'app_start') ||
            (_appTake != null && _appTake!.appStopRequested) ||
            (fileId != null &&
                fileId > 0 &&
                ((boundTakeId != null && boundTakeId != fileId) ||
                    (currentFileId != null && currentFileId != fileId))));

    // The short command ACK can arrive before the full stop-status frame.
    // Keep the late duration without repeating stop side effects.
    if (status == 0 &&
        durationSec != null &&
        durationSec > 0 &&
        !recording &&
        prevWire == 0) {
      // A duplicate duration frame is still a stop proof: a cold-start arm
      // from this take must not survive it, and the file it stopped must be
      // pre-start for the next take.
      _disarmColdKick();
      _takeLiveEvidenceEpoch = -1;
      _lastStoppedFileId =
          fileId ??
          _appTake?.fileId ??
          _deviceReportedFileId ??
          realtimeState.fileId ??
          _currentRecording?.fileId ??
          _lastStoppedFileId;
      // The duplicate UI beat is suppressed, but the take bookkeeping is not:
      // a paused session (or a device-key stop) must still be cleared here,
      // otherwise the paused lock and the menu stay stuck forever.
      _stopAsrForInactiveStatusZero(fileId: fileId);
      final take = _appTake;
      if (take != null && !take.appStopRequested) {
        // Device-key stop: the take was not ended by this App, keep the file.
        _dropAppTakeForDeviceBoundary(
          reason: 'device-key stop',
          fileId: fileId ?? take.fileId,
        );
      } else if (take != null && !_appTakeAwaitsRealtimeDone(take)) {
        // A long-paused take whose stream already ended has no later `done`
        // to retire it; status 0 is the terminal proof.
        _dropAppTake(
          reason: 'status 0 for App stop without an active stream',
          phase: TakePhase.finalized,
          fileId: fileId ?? take.fileId,
        );
      } else if (take == null && _takeToken != null) {
        _finishOrphanToken(_takeToken!);
      }
      _currentRecording?.paused = false;
      _currentRecording?.finalizing = realtimeState.active;
      if (info != null && info!.recording) {
        info = info!.copyWith(recording: false);
        lastKnownInfo = info;
        _lastKnownInfoDeviceId = _infoDeviceId;
      }
      if (realtimeState.active) _realtime.onRecordingStopped();
      // The finalized take must become visible to the Files tab and to
      // `_autoTransferMissingFiles`; this duplicate-duration path used to
      // return before the sibling stop branch's inventory/state sync.
      if (connected) {
        unawaited(_requestFileList('status0', coalesce: false));
      }
      // A candidate held by `currentlyRecording` is now unblocked; the device
      // never sends another trigger for it.
      _reschedulePendingDeviceDeletes();
      _setStatus(M.recordingStoppedWithDuration(durationSec));
      notifyListeners();
      return;
    }
    // App-take bookkeeping is monotonic: pause/interruption are never cleared,
    // and a stop the App did not request discards the token outright.
    if (status == 2) {
      _appTake?.paused = true;
      final pausedTake = _appTake;
      final pausedToken = pausedTake?.token ?? _takeToken;
      if (pausedToken != null && pausedToken != 0) {
        final pausedOwner = pausedTake != null
            ? TakeOwner.app
            : _ownerForToken(pausedToken);
        final storedPaused = _takeIdentity.identityForToken(pausedToken);
        // An App take names its *own* file. `_deviceReportedFileId` is the
        // device's transport observation and a late list page may still point
        // it at the previous take's file; binding this token to that id would
        // poison the journal (unproven file conflict) and let the pause inherit
        // the old file's advisory duration. A device/background session (no
        // App take) binds the file its own journal row already named, which the
        // raw report may have overwritten. An orphan App token keeps the
        // historical raw fallback: App semantics are unchanged.
        final fallbackFileId = pausedOwner == TakeOwner.app
            ? _deviceReportedFileId
            : (storedPaused?.fileId ?? _deviceReportedFileId);
        _journalTake(
          token: pausedToken,
          owner: pausedOwner,
          phase: TakePhase.paused,
          fileId: pausedTake == null
              ? fallbackFileId
              : (pausedTake.fileId ?? pausedTake.announcedFileId),
          startedAt: pausedTake?.startedAt ?? storedPaused?.startedAt,
          preStartIds: pausedTake?.preStartIds ?? const <int>{},
          fileIdWasPreExisting: pausedTake?.fileIdWasPreExisting ?? false,
          identityUnproven: pausedTake?.identityUnproven ?? false,
        );
        _asr.pauseTake(pausedToken);
      }
    } else if (status == 0) {
      // Capture the file this stop proof names before the raw cache is
      // cleared: the next cold/device take must treat it as pre-start even
      // when its RTC timestamp is still inside the clock-skew tolerance.
      _lastStoppedFileId =
          fileId ??
          _appTake?.fileId ??
          _deviceReportedFileId ??
          realtimeState.fileId ??
          _currentRecording?.fileId ??
          _lastStoppedFileId;
      _stopAsrForInactiveStatusZero(fileId: fileId);
      final take = _appTake;
      if (take != null && !take.appStopRequested) {
        // Device-key stop: the take was not ended by this App, keep the file.
        _dropAppTakeForDeviceBoundary(
          reason: 'device-key stop',
          fileId: fileId ?? take.fileId,
        );
      } else if (take != null) {
        // The App asked to stop. This is a terminal proof even if the 1A0A
        // done is lost, but only a later `done` may queue a delete candidate.
        // A long-paused take already ended its stream, so no `done` will
        // retire it: drop its identity/token here. An active stop keeps the
        // take for `_handleRealtimeDoneForDeviceDelete`.
        if (_appTakeAwaitsRealtimeDone(take)) {
          _journalTake(
            token: take.token,
            owner: TakeOwner.app,
            phase: TakePhase.finalized,
            fileId: fileId ?? take.fileId,
            startedAt: take.startedAt,
            preStartIds: take.preStartIds,
            fileIdWasPreExisting: take.fileIdWasPreExisting,
            identityUnproven: take.identityUnproven,
          );
        } else {
          _dropAppTake(
            reason: 'status 0 for App stop without an active stream',
            phase: TakePhase.finalized,
            fileId: fileId ?? take.fileId,
          );
        }
      } else if (_takeToken != null) {
        _finishOrphanToken(_takeToken!);
      }
      _deviceReportedFileId = null;
      // The duration was observed for that file only; it must not survive as
      // a candidate for the next take (see [_resetDeviceDeleteSession]). The
      // identity file id and any binding time end with the take.
      _clearTransportObservation();
    } else if (active && source != 'app_start') {
      // A recording that starts without this App's start command is a new,
      // device-key/other-host take. If it reports a different file than the
      // one already pinned to the App take, that token can never belong to it
      // (a lost 1A0A must not let this take inherit `appStopRequested`).
      // An *unbound* token is left alone: the App's own 1A06 also arrives with
      // source != app_start, and only the realtime `active` state may bind it.
      final take = _appTake;
      if (take != null) {
        // The 1A06 after app_start names the file this start created. Record
        // it before any stale resumed stream becomes live, so a background
        // pre-start file cannot retire the take (see
        // `_bindAppTakeOnRealtimeActive`).
        if (source == '1A06') {
          _recordAnnouncedFileForAppTake(fileId, rxSeq: rxSeq);
        }
        final boundId = take.fileId;
        if (boundId != null &&
            fileId != null &&
            fileId > 0 &&
            fileId != boundId) {
          // Snapshot before the App take is dropped: its pre-start inventory
          // and current file are pre-start ids of the device take replacing
          // it. The one-shot arm is unnecessary here (this frame names the
          // new file), but the ledger keeps them for a later page.
          final preStartIds = _coldPreStartSnapshot();
          _dropAppTakeForDeviceBoundary(
            reason: 'new device take $fileId (App take $boundId)',
            fileId: fileId,
          );
          // A new take is a new transport observation; the previous take's
          // duration must never become this token's high-water mark.
          _clearTransportObservation();
          _takeToken = _mintDeviceToken(
            owner: TakeOwner.device,
            preStartIds: preStartIds,
          );
          _journalTake(
            token: _takeToken!,
            owner: TakeOwner.device,
            phase: TakePhase.starting,
            fileId: fileId,
          );
          // The mint above is a real new take: the previous take's pause
          // claim, live-evidence latch and App-stop fallback end with it.
          _resetTakeScopedLatches();
        } else if (take.appStopRequested) {
          // Snapshot before the App take is dropped. The arm is one-shot, so
          // the same set is also written to the per-token ledger.
          final preStartIds = _coldPreStartSnapshot(
            extra: <int?>[boundId, take.announcedFileId],
          );
          _dropAppTakeForDeviceBoundary(
            reason: 'new device take after App stop',
            fileId: fileId ?? boundId,
          );
          _clearTransportObservation();
          _takeToken = _mintDeviceToken(
            owner: TakeOwner.device,
            preStartIds: preStartIds,
          );
          final deviceToken = _takeToken!;
          _journalTake(
            token: deviceToken,
            owner: TakeOwner.device,
            phase: TakePhase.starting,
            fileId: fileId ?? boundId,
          );
          // This branch replaces the App take with a new device take. The
          // previous take's pause claim, live-evidence latch and 2 s App-stop
          // fallback must not survive it (the early return below would skip
          // the shared new-take reset).
          _resetTakeScopedLatches();
          // The generic no-op return below would also skip the normal request
          // path. Arm exactly this take's autoRealtime inventory, and treat
          // every id known before the new take as pre-start: the device may
          // still name the old file while its RTC timestamp is inside the
          // skew tolerance.
          _deviceColdKickArm = _DeviceColdKickArm(
            token: deviceToken,
            owner: TakeOwner.device,
            armedAt: _deleteClock.elapsed,
            takeStartedAt: _now(),
            preStartIds: preStartIds,
          );
          deviceBoundaryTake = true;
        }
      } else {
        // A token held by the long-pause memo or the journal-restored take is
        // bound to `heldFileId`; a frame naming another file while no stop of
        // the held take was observed is the device's own new take.
        final heldFileId = prevWire != 0 && _takeToken != null
            ? _heldTakeFileFor(_takeToken!)
            : null;
        // 1A06-first: the device take may announce its file before the
        // `0x18/82` status 1. The same adoption applies, but a file this App
        // already knew (its just-stopped file, the old session's file, or the
        // current report) is not proof of a new take; the RTC gate uses the
        // stop request time, the earliest possible start of this take.
        final stopRequestedAt = _appStopRequestedAt;
        if (heldFileId != null &&
            fileId != null &&
            fileId > 0 &&
            fileId != heldFileId) {
          _adoptDeviceTakeOverHeldTake(fileId: fileId, heldFileId: heldFileId);
        } else if (fileId != null &&
            fileId > 0 &&
            stopRequestedAt != null &&
            _takeToken != _stopDeviceTakeToken &&
            !isResume &&
            !_appClaimsFile(fileId) &&
            fileId != _lastStoppedFileId &&
            fileId != _currentRecording?.fileId &&
            fileId != _deviceReportedFileId &&
            RecorderController._fileIdFitsTakeStart(fileId, stopRequestedAt)) {
          _adoptDeviceTakeAfterAppStop(
            fileId: fileId,
            startedAt: stopRequestedAt,
          );
          deviceBoundaryTake = true;
        }
      }
    }
    // A device take starts while this App's stop is still awaiting its
    // status 0. A probe-timeout App start has no `_AppTake`, so the ordinary
    // `appStopRequested` boundary above cannot classify this frame; it would
    // no-op below and the 2 s fallback armed by `stopRecord()` would stop the
    // new take. `0x18/82 01` carries no file id, so only this independent wait
    // marker (plus `prevWire != 0`, which keeps a genuine cold start on the
    // `startsNewSession` path) can tell it apart from a duplicate ACK.
    final stopRequestedAt = _appStopRequestedAt;
    if (!deviceBoundaryTake &&
        active &&
        status == 1 &&
        fileId == null &&
        source == '0x18/0x82' &&
        _appTake == null &&
        _appStopAwaitingStatus0 &&
        stopRequestedAt != null &&
        prevWire != 0 &&
        !isResume &&
        _takeToken != _stopDeviceTakeToken) {
      _adoptDeviceTakeAfterAppStop(fileId: null, startedAt: stopRequestedAt);
      deviceBoundaryTake = true;
    }
    // Skip no-ops; still apply when a new live file id must retarget realtime,
    // when the cached device-info recording bit is stale, or when a status-0
    // must clear a paused take. After a reconnect `_recordWireStatus` is 0, so
    // a duration-less stop frame (`00`, or the App's lost-notification
    // fallback) would otherwise be indistinguishable from a no-op and leave
    // `recordingPaused` stuck forever.
    final needsStopSync =
        status == 0 &&
        ((_currentRecording?.paused ?? false) || (info?.recording ?? false));
    if (recording == active &&
        !retargetFile &&
        status == prevWire &&
        !needsStopSync) {
      if (deviceBoundaryTake) {
        // The frame minted a new device take above, but this no-op return
        // would skip the normal request path below. The arm set with the mint
        // gates the response, so an old/background file can never kick it.
        unawaited(
          _maybeStartAutoRealtime(reason: 'device_start_after_app_stop'),
        );
      }
      return;
    }
    recording = active;
    if (active && status == 1) {
      final resumeToken = _appTake?.token ?? _takeToken;
      if (resumeToken != null && resumeToken != 0) {
        _asr.resumeTake(resumeToken);
      }
    }
    _recordWireStatus = status;
    // A take that is already open — device key, another host, or our own start
    // — satisfies the user's intent and supersedes a queued start.
    if (active || status == 2) _clearQueuedStart();
    // Keep DeviceInfoModel bit aligned so later device-info packets don't re-stick UI.
    if (info != null && info!.recording != active) {
      info = info!.copyWith(recording: active);
      lastKnownInfo = info;
      _lastKnownInfoDeviceId = _infoDeviceId;
    }

    if (active) {
      // New take after a full stop (not pause→resume): start a new session.
      // `isResume` is explicit because a reconnect resets `_recordWireStatus`
      // to 0 while the take stays open (paused) on the device; a resume then
      // must not be mistaken for a fresh take.
      //
      // A status-1 frame that races our own resume (arriving while
      // `resumeRecord` still awaits the BLE write/re-arm) is caught by the
      // pinned take: after the bookkeeping above, the App take is either still
      // the one being resumed, or it was dropped because the frame described a
      // different file (a real new take — that one still opens a session).
      final resumingOwnTake =
          _resumePendingTake != null && identical(_resumePendingTake, _appTake);
      final startsNewSession =
          (prevWire == 0 && !isResume && !resumingOwnTake) ||
          source == 'app_start';
      // A device-key take that starts while the App's stop is still awaiting
      // its status 0 (`prevWire == 1`) must still invalidate that stop's 2 s
      // fallback; otherwise the fallback would stop this newer take.
      if (newTake && !startsNewSession) _stopFallbackGeneration++;
      if (startsNewSession) {
        if (source != 'app_start') {
          if (_appClaimsFile(fileId)) {
            // The frame belongs to this App take (or a restored one): keep the
            // App token instead of minting a device identity.
            final take = _appTake;
            final restored = _restoredTake;
            if (take != null) {
              _takeToken = take.token;
            } else if (restored != null && _takeToken == restored.token) {
              _takeToken = restored.token;
            }
            _resumeHint = null;
            // This is an App/restored take, not the device-key cold path.
            _deviceColdKickArm = null;
          } else {
            // A take this App did not start (device key, another host, or a
            // reconnect without an explicit resume) has no App take identity.
            // A negative device token makes the next live start `fresh`
            // instead of appending to a previous take's local file.
            // Snapshot first: the mint clears the previous cold arm.
            final preStartIds = _coldPreStartSnapshot();
            _clearTransportObservation();
            _takeToken = _mintDeviceToken(
              owner: TakeOwner.device,
              preStartIds: preStartIds,
            );
            _resumeHint = null;
            _restoredTake = null;
            _journalTake(
              token: _takeToken!,
              owner: TakeOwner.device,
              phase: TakePhase.starting,
              fileId: fileId,
            );
            // A device key start carries no file id. Arm exactly this take's
            // autoRealtime inventory to supply the first file; a start that
            // already named a file has its own live entry and needs no
            // fallback. Both orders use the same pre-start snapshot.
            _deviceColdKickArm = fileId == null
                ? _DeviceColdKickArm(
                    token: _takeToken!,
                    owner: TakeOwner.device,
                    armedAt: _deleteClock.elapsed,
                    takeStartedAt: _now(),
                    preStartIds: preStartIds,
                  )
                : null;
            stderr.writeln(
              '[MicMode] new device take ${fileId ?? "-"}: mint token '
              '${_takeToken!}',
            );
          }
        }
        _beginNewLiveSession();
      }
      if (fileId != null && fileId > 0) {
        // The advisory duration is paired with the file it was reported for.
        // A report that names a different file starts a new observation; the
        // next list refreshes the duration. Keeping the old value would make
        // this new take inherit the previous take's duration. The gated
        // identity and binding time belong to the same observation.
        // A frame that names the file also ends the cold-start fallback: the
        // take no longer needs an inventory to supply its first file.
        _disarmColdKick();
        if (_deviceReportedFileId != fileId) _clearTransportObservation();
        _deviceReportedFileId = fileId;
        // Only the device's own `1A06` proves this take already has a file
        // before its first live edge. The cold autoRealtime kick binds
        // `_currentRecording` earlier, so it must not set this marker.
        final namedToken = _takeToken;
        if (source == '1A06' &&
            namedToken != null &&
            _ownerForToken(namedToken) == TakeOwner.device) {
          _takeStatusNamedToken = namedToken;
          _takeStatusNamedFileId = fileId;
        }
        // A status frame naming a file this take owns is the device's current
        // report for this take. A replayed/foreign id (not owned) must not
        // become identity evidence, so it cannot veto the take's own resume.
        if (_takeOwnsTransportFile(fileId)) {
          _setIdentityReportedFile(fileId);
        }
      }
      _bindCurrentRecording(fileId: fileId);
      _currentRecording?.paused = false;
      _setStatus(
        fileId != null && fileId > 0
            ? M.recordingFile(fileId)
            : M.recording,
      );
      // The current recording always streams live over BLE — the PCM tap and
      // the device-delete guard need it. `autoRealtime` ("自动传输") only gates
      // catching up on already-finished, un-exported recordings (see
      // _autoTransferMissingFiles).
      if (!isWifiExportSession) {
        if (fileId != null && fileId > 0) {
          _requestLiveStart(fileId);
        } else {
          unawaited(
            _maybeStartAutoRealtime(
              reason: source.isEmpty ? 'record_status' : source,
            ),
          );
        }
      }
    } else {
      _currentRecording?.paused = status == 2;
      _currentRecording?.finalizing = status == 0 && realtimeState.active;
      if (durationSec != null && durationSec > 0) {
        _setStatus(
          status == 2
              ? M.pausedWithDuration(durationSec)
              : M.recordingStoppedWithDuration(durationSec),
        );
      } else {
        _setStatus(status == 2 ? M.paused : M.recordingStopped);
      }
      // Deliberately no delete enqueue here: auto-delete only trusts the realtime
      // `done` final. Status 0 alone (key stop, lost 1A0A, pause) never
      // deletes, and `_handleRealtimeDoneForDeviceDelete` owns the single
      // enqueue path.
      if (wasRecording || realtimeState.active) {
        // status 2 is a device-confirmed pause: its settle must not be
        // journaled as a superseded take. status 0 stays a real stop.
        _realtime.onRecordingStopped(paused: status == 2);
      }
      // Refresh inventory after hardware/app stop so Files tab shows the clip.
      // A non-coalescing generation is required: the stop may have created a
      // file that an already-running list cannot contain.
      if (status == 0 && connected) {
        unawaited(_requestFileList('status0', coalesce: false));
        // A candidate held while the take looked live is now re-evaluated;
        // waiting for the inventory is not required by the policy (a missing
        // manifest only holds it again) and the next trigger may never come.
        _reschedulePendingDeviceDeletes();
      }
    }
    debugPrint(
      '[Record] status=$status active=$active src=$source '
      'fileId=$fileId was=$wasRecording',
    );
    notifyListeners();
  }
}
