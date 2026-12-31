part of '../recorder_controller.dart';

extension _RecorderControllerRecordingLive on RecorderController {
  void _onRealtimeState(RealtimeStreamState s) {
    final previous = realtimeState;
    if (!s.active && s.finalizeReason != null && identical(s, previous)) {
      // `resumeRecord` delivers `_realtime.state` synchronously after
      // `finalizeForResume()` so `realtimeState.active` is cleared before
      // `_applyRecordStatus(1, ...)`; skip the duplicate async broadcast copy.
      return;
    }
    // Narrow-signal hooks must see every transport edge, including the early
    // returns below (take superseded / owner mismatch): the self-test and the
    // live level are not owned by a session projection.
    _selfTest.onRealtimeState(s);
    if (s.active) {
      _liveLevelTakeToken = s.takeToken;
    } else if (previous.active) {
      // Only this take's transport end clears the level; another take's final
      // says nothing about the audio that was just shown.
      final ended = s.takeToken;
      if (ended == null ||
          _liveLevelTakeToken == null ||
          ended == _liveLevelTakeToken) {
        _liveLevelMeter.reset();
      }
    }
    final stateChanged =
        s.active != previous.active ||
        s.fileId != previous.fileId ||
        s.path != previous.path ||
        s.finalizeReason != previous.finalizeReason ||
        s.sequenceGaps != previous.sequenceGaps ||
        s.resumedSession != previous.resumedSession ||
        s.messageKey != previous.messageKey ||
        s.integritySuspect != previous.integritySuspect ||
        s.identityUnproven != previous.identityUnproven ||
        s.takeToken != previous.takeToken ||
        s.quarantinedPath != previous.quarantinedPath;
    _rstateLogTicks++;
    if (stateChanged || _rstateLogTicks % 100 == 1) {
      stderr.writeln(
        '[RState] active=${s.active} file=${s.fileId} '
        'bytes=${s.bytesReceived} msg=${s.message}',
      );
    }
    // A byte increase from *this* take is live evidence even when the start
    // completed asynchronously after the pause frame. Bytes carried over from
    // the previous take (`_received = offset` on resume, or a final state) do
    // not count.
    if (s.bytesReceived > previous.bytesReceived &&
        _realtimeStateBelongsToCurrentTake(s)) {
      _takeLiveEvidenceEpoch = _takeEpoch;
    }
    // A non-App status 2 is only a short-lived claim; new bytes, a stream edge,
    // or a finalize proves the take moved on, so drop the pending claim. A
    // trailing delivery that only catches up to the synchronous arm-time
    // baseline is pre-pause audio and must not cancel the claim.
    final changedBytes = s.bytesReceived != previous.bytesReceived;
    final catchUp =
        s.bytesReceived > previous.bytesReceived &&
        s.bytesReceived <= _pauseClaimBytes;
    if ((changedBytes && !catchUp) ||
        s.active != previous.active ||
        s.finalizeReason != null) {
      _cancelPauseClaim();
    }
    if (!s.active &&
        s.finalizeReason == RealtimeStreamState.takeSupersededFinalizeReason) {
      // The stream replaced a live session for this file id with a newer take.
      // The old bytes are quarantined by the fresh open that follows and are
      // never published, so nothing about them may drive a device delete or
      // stay in the local catalog as if it still described the new take.
      realtimeState = s;
      _currentRecording?.finalizing = false;
      // 被顶掉的 take 的音频流到此为止：先给 ASR 服务发 stop（先吐尾窗再整段
      // 精修），并把该 token 的实时 partial 清掉（token 边沿立即通知）。
      final supersededToken = s.takeToken;
      if (asrEnabled && supersededToken != null && supersededToken != 0) {
        _requestAsrStop(
          supersededToken,
          fileId: s.fileId,
          path: s.path,
          sessionId: _sessionForReference(
            RecordingReference(fileId: s.fileId, path: s.path),
          )?.id,
        );
      } else if (supersededToken != null && supersededToken != 0) {
        _preservedTakeTranscriptByToken.remove(supersededToken);
        _asrResumePrefixByToken.remove(supersededToken);
      }
      if (supersededToken != null && _livePartialTakeToken == supersededToken) {
        _clearLivePartial(immediate: true);
      }
      final supersededId = s.fileId;
      if (supersededId != null) {
        _invalidateReusedFilePresentation(supersededId);
        final oldTake =
            _takeIdentity.identityForToken(s.takeToken ?? -1) ??
            _takeIdentity.identityForFile(supersededId);
        _retireDeleteStateForReusedFile(supersededId);
        final candidateNewToken = _appTake?.token ?? _takeToken;
        _retireAsrOwnershipForReusedFile(
          supersededId,
          oldToken: supersededToken ?? oldTake?.token,
          newToken:
              candidateNewToken != null &&
                  candidateNewToken != supersededToken
              ? candidateNewToken
              : null,
        );
        unawaited(
          _retireLocalSidecarsForReusedFile(supersededId, oldTake: oldTake),
        );
      }
      _scheduleQueuedStartFlush();
      notifyListeners();
      return;
    }
    final reusedId = s.fileId;
    if (reusedId != null &&
        s.quarantinedPath != null &&
        (previous.quarantinedPath != s.quarantinedPath ||
            previous.fileId != reusedId)) {
      // A fresh open moved an older take's export. The catalogue projection
      // must stop presenting the old derived files under this id even when the
      // new session is not proven to target it: the stream already quarantined
      // them, so the rows are pure stale presentation.
      _invalidateReusedFilePresentation(reusedId);
      // The fresh open moved the older take's exports into quarantine; records
      // of the paths that no longer exist must not outlive them.
      _exportProvenance.forgetMissingForFileId(reusedId);
      // quarantine 边沿：旧音频已退役，还挂在界面上的实时 partial 同样是
      // 陈旧展示，一并清掉（节流语义内通知）。
      _clearLivePartial();
      // Only retire the old delete intent/sidecars when the new session is
      // *proven* to target this id: a device/background session picked from the
      // newest-file fallback (no 1A06/current-transport report) must not
      // consume a previous take's pending delete.
      final provenReuse = _streamFreshReuseIsProven(s, reusedId);
      if (!provenReuse) {
        stderr.writeln(
          '[MicMode] keep delete state for $reusedId: fresh open has no '
          'current-transport proof',
        );
      } else {
        final oldTake =
            _takeIdentity.identityForToken(previous.takeToken ?? -1) ??
            _takeIdentity.identityForFile(reusedId);
        _retireDeleteStateForReusedFile(reusedId);
        final candidateOldToken = previous.takeToken ?? oldTake?.token;
        final newStreamToken = s.takeToken;
        _retireAsrOwnershipForReusedFile(
          reusedId,
          oldToken:
              candidateOldToken != null &&
                  (newStreamToken == null ||
                      candidateOldToken != newStreamToken)
              ? candidateOldToken
              : null,
          newToken: newStreamToken,
        );
        if (playingFileId == reusedId ||
            (playingPath != null &&
                ExportCatalog.fileIdFromPath(playingPath!) == reusedId)) {
          unawaited(stopPlayback());
        }
        unawaited(
          _retireLocalSidecarsForReusedFile(reusedId, oldTake: oldTake),
        );
      }
    }
    // Live provenance: create/adopt the record for an active take before any
    // path registration or WAV conversion below can consult its rank, and
    // checkpoint it on the inactive edge.
    _syncLiveExportRecord(s);
    // A resumed take that appends frames advances its source version at once,
    // so WAVs from the pre-resume source leave the preferred slot immediately.
    _advanceResumedLiveSourceVersion(s);
    if (!s.active && s.finalizeReason != null) {
      if (s.finalizeReason == 'done') {
        // The adopted device take finished. Only *its* done may end the
        // App-stop wait: the old App take's done arrives just as often and
        // clearing on it would put a following device status 1 back on the
        // no-op path the fallback then kills.
        if (s.takeToken != null && s.takeToken == _stopDeviceTakeToken) {
          _clearAppStopWait();
        }
        _handleRealtimeDoneForDeviceDelete(s);
      } else {
        _invalidateAppTakeOnUnfinishedFinal(s);
      }
      final finalToken = s.takeToken;
      if (finalToken != null && finalToken < 0) {
        // Device/background sessions have no delete ownership; record the
        // terminal identity so a later same-id start cannot resume them. A
        // device-confirmed pause settle is not a boundary: `paused` stays
        // resumable (the policy still requires proof), while a real stop or
        // any other final is terminal. Status 0 has already written
        // `finalized` for the same token and the store's phase rank keeps it.
        final pauseFinal = s.finalizeReason == 'recording_paused';
        _journalTake(
          token: finalToken,
          owner: _ownerForToken(finalToken),
          phase: s.finalizeReason == 'done'
              ? TakePhase.finalized
              : pauseFinal
              ? TakePhase.paused
              : TakePhase.superseded,
          fileId: s.fileId,
          exactPath: s.path,
          identityUnproven: s.identityUnproven,
        );
        _sessionTokenOwners.remove(finalToken);
      }
    }
    // Device-key takes (negative token) and restored takes are not started by
    // an App `01` acknowledgement, so their live edge opens the ASR session.
    // `_notifyAsrTakeStart` dedupes per token; the service is idempotent too.
    final activeLiveToken = s.takeToken;
    if (s.active &&
        activeLiveToken != null &&
        activeLiveToken != 0 &&
        asrEnabled) {
      _notifyAsrTakeStart(activeLiveToken, fileId: s.fileId);
      if (s.fileId != null) {
        _notifyAsrFileBound(activeLiveToken, s.fileId!);
      }
    }
    if (s.active && s.fileId != null) {
      if (activeLiveToken != null && activeLiveToken != 0) {
        _flushPreservedTranscriptForFile(
          activeLiveToken,
          s.fileId!,
          path: s.path,
        );
      }
      // A live file that names a pending delete candidate during the pre-start
      // drain proves the device is using that file (or reused the id); the
      // delete intent can never be safe under the new take.
      _discardDeleteCandidateReusedByTake(s.fileId);
      // Only a session this App take opened may claim the take's file id. A
      // non-null stream token for another take (a device-key/older take that
      // still reports live for a reused id) must not bind it.
      final expectedToken = _appTake?.token ?? _takeToken;
      if (s.takeToken == null ||
          expectedToken == null ||
          s.takeToken == expectedToken) {
        _bindAppTakeOnRealtimeActive(s.fileId!);
      } else {
        stderr.writeln(
          '[MicMode] keep live file ${s.fileId}: stream token ${s.takeToken} '
          'is not App take $expectedToken',
        );
      }
      final liveToken = s.takeToken;
      if (liveToken != null) {
        final take = _appTake;
        final known = _takeIdentity.identityForToken(liveToken);
        final isAppTake = take != null && liveToken == take.token;
        if (!isAppTake && liveToken == _takeToken) {
          // A device/background take has no `_AppTake` to bind it: its first
          // live edge is the in-process binding. An inventory requested before
          // this instant belongs to the previous transport and cannot supply
          // this take's duration.
          _takeBoundAtElapsed ??= _deleteClock.elapsed;
        }
        final takeOwner = isAppTake ? TakeOwner.app : _ownerForToken(liveToken);
        _journalTake(
          token: liveToken,
          owner: takeOwner,
          phase: TakePhase.live,
          fileId: s.fileId,
          startedAt: isAppTake ? take.startedAt : known?.startedAt,
          preStartIds: isAppTake ? take.preStartIds : const <int>{},
          exactPath: s.path,
          fileIdWasPreExisting: isAppTake ? take.fileIdWasPreExisting : false,
          identityUnproven: s.identityUnproven,
        );
        if ((takeOwner == TakeOwner.app ||
                takeOwner == TakeOwner.device) &&
            s.fileId != null) {
          _claimAsrFileOwner(s.fileId!, liveToken);
        }
      }
    }
    if (s.fileId != null || s.path != null) {
      final owner = _sessionForReference(
        RecordingReference(fileId: s.fileId, path: s.path),
      );
      if (owner != null && owner.id != _currentSessionId) {
        if (s.path != null && s.bytesReceived > 0 && !s.active) {
          _registerExportedPaths([s.path!]);
          final key = _recordingKey(path: s.path);
          _holdFinalizingRecording(key);
          unawaited(
            _autoConvertExportToWav(
              s.path!,
              takeToken: s.takeToken,
            ).whenComplete(() {
              _releaseFinalizingRecording(key);
              notifyListeners();
            }),
          );
        }
        notifyListeners();
        return;
      }
    }
    final wasActive = realtimeState.active;
    final transportEnded = wasActive && !s.active;
    realtimeState = s;
    if (s.active && s.path != null && s.bytesReceived > 0) {
      final livePath = s.path!;
      if (_liveStoragePath != livePath) {
        _liveStoragePath = livePath;
        _liveStorageLength = null;
      }
    } else if (transportEnded) {
      _liveStoragePath = null;
      _liveStorageLength = null;
    }
    _bindCurrentRecording(fileId: s.fileId, path: s.path);
    if (s.path != null && s.bytesReceived > 0) {
      final path = s.path!;
      if (_registeredLivePath != path) {
        _registeredLivePath = path;
        _registerExportedPaths([path]);
        if (s.takeToken != null && s.takeToken != 0 && s.fileId != null) {
          _flushPreservedTranscriptForFile(
            s.takeToken!,
            s.fileId!,
            path: path,
          );
        }
      } else {
        // Keep the leading + trailing refresh scheduling of every slice: the
        // recount throttle lives in `_scheduleLocalStorageRefresh`, not in the
        // catalog rebuild.
        _scheduleLocalStorageRefresh();
      }
    }
    if (transportEnded) {
      // `finalizing` means exactly one thing: status 0 arrived while this live
      // transport was still up. It must end with the transport, never with the
      // local WAV conversion — that conversion can take 6–15 s and is tracked
      // by `_finalizingRecordings` instead. Clearing it here is what makes a
      // new start possible (or queued) the moment the stream is over.
      _currentRecording?.finalizing = false;
      // 传输结束边界：给 ASR 服务发 stop（暂停的 settle 不算结束，session
      // 继续挂着等待恢复），并清掉实时 partial（token/final 边沿之外，
      // transport 边沿按设计立即结束草稿展示，等 final 落库后由 stored 接管）。
      final endedToken = s.takeToken;
      final pausedFinalize = s.finalizeReason == 'recording_paused';
      if (endedToken != null && endedToken != 0 && !pausedFinalize) {
        if (s.fileId != null) {
          _flushPreservedTranscriptForFile(
            endedToken,
            s.fileId!,
            path: s.path,
          );
        }
        if (asrEnabled) {
          _requestAsrStop(
            endedToken,
            fileId: s.fileId,
            path: s.path,
            sessionId: _sessionForReference(
              RecordingReference(fileId: s.fileId, path: s.path),
            )?.id,
          );
        } else {
          _preservedTakeTranscriptByToken.remove(endedToken);
          _asrResumePrefixByToken.remove(endedToken);
        }
      }
      if (!pausedFinalize) {
        _clearLivePartial();
      } else if (recording && !recordingPaused && connected && _ble.isConnected) {
        unawaited(
          _maybeStartAutoRealtime(reason: 'paused_finalize_while_recording'),
        );
      }
      _scheduleQueuedStartFlush();
    }
    // Any finalize — including a path-less suspect finalize that arrives after
    // the disconnect handler already reset realtimeState (so wasActive is
    // false) — must recount once now. Otherwise the storage strip can stay at
    // the pre-disconnect value until an unrelated later event. This stays after
    // `_registerExportedPaths` so it cancels the trailing timer that a normal
    // take-end registration just armed.
    if (transportEnded || (!s.active && s.finalizeReason != null)) {
      _scheduleLocalStorageRefresh(immediate: true);
    }
    // When a session finishes with data, keep the path listed for playback.
    if (!s.active && s.path != null && s.bytesReceived > 0) {
      final finishedPath = s.path!;
      final finishedKey = _recordingKey(path: finishedPath);
      _holdFinalizingRecording(finishedKey);
      unawaited(
        _autoConvertExportToWav(
          finishedPath,
          takeToken: s.takeToken,
        ).whenComplete(() {
          _releaseFinalizingRecording(finishedKey);
          notifyListeners();
        }),
      );
      _setStatus(
        M.liveRecordingSaved(
          s.path!.split('/').last,
          (s.bytesReceived / 1024).toStringAsFixed(1),
        ),
      );
    } else if (transportEnded) {
      // A stream that ends without data never produces a WAV finalize step.
      _scheduleAutoTransferMissing();
    }
    final now = _now();
    final lastNotify = _lastRealtimeNotifyAt;
    if (stateChanged ||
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

  /// Schedules the single trailing notify for progress-only updates.
  ///
  /// This is deliberately not cancel + re-arm: with a 50 Hz producer the tail
  /// would be pushed out forever. Only one timer may exist; the callback
  /// verifies its own identity first, then clears the slot before touching
  /// state so a cancelled/replaced timer can never publish.
  void _scheduleRealtimeNotifyTail(DateTime now) {
    if (_disposed || _realtimeNotifyTail != null) return;
    final last = _lastRealtimeNotifyAt;
    if (last == null) return;
    var delay = RecorderController._realtimeNotifyInterval - now.difference(last);
    // `_now` is wall-clock injectable. A clock that moved backwards would
    // stretch the delay by the rollback amount; clamp it so the latest progress
    // lands at most one interval late, never an hour late.
    if (delay > RecorderController._realtimeNotifyInterval) {
      delay = RecorderController._realtimeNotifyInterval;
    } else if (delay.isNegative) {
      delay = Duration.zero;
    }
    late final Timer timer;
    timer = Timer(delay, () {
      if (!identical(_realtimeNotifyTail, timer)) return;
      _realtimeNotifyTail = null;
      if (_disposed) return;
      _lastRealtimeNotifyAt = _now();
      notifyListeners();
    });
    _realtimeNotifyTail ??= timer;
  }

  /// Cancels a pending trailing notify and forgets the throttle baseline.
  ///
  /// Called when the live state is reset wholesale (disconnect, explicit
  /// disconnect, dispose): the next state must notify immediately instead of
  /// inheriting an old window. The live partial belongs to the same wholesale
  /// reset — a draft from the previous link must never survive into the next
  /// one (跨边界状态清零的同类规则).
  void _resetRealtimeNotifyThrottle() {
    _realtimeNotifyTail?.cancel();
    _realtimeNotifyTail = null;
    _lastRealtimeNotifyAt = null;
    _livePartialTakeToken = null;
    _livePartialText = '';
    _livePartialSegments = null;
    _livePartialDraftText = '';
    _livePartialResultPartial = false;
  }

  void _showStartCancelNotice() {
    _startCancelNotice = true;
    _startCancelNoticeTimer?.cancel();
    _startCancelNoticeTimer = Timer(const Duration(seconds: 6), () {
      _startCancelNoticeTimer = null;
      if (!_startCancelNotice || _disposed) return;
      _startCancelNotice = false;
      notifyListeners();
    });
  }

  /// Verify a non-App `status 2` before letting it pause the current take.
  ///
  /// The frame carries no file id, so a duplicate pause from the previous take
  /// arrives looking exactly like a real one. A real pause is followed by a
  /// silent transport (no new slices); any byte progress cancels the claim
  /// (see [_onRealtimeState]). The timer is also bound to the take epoch so a
  /// new take started within the window is never paused by the old frame.
  /// "Live evidence" means bytes from this take, never merely a requested live
  /// start: an autoRealtime page can kick while the sink is still empty, and
  /// that is exactly the stale-`02` case this claim must ignore.
  void _armPauseClaim() {
    final epoch = _takeEpoch;
    // Snapshot at arm time: a `1A06` that arrives inside the settle window
    // must not retroactively authorize this `02`. `_currentRecording`
    // is already bound by the cold autoRealtime kick, so the named marker is
    // the only proof that this take had a file when the pause was received.
    final takeAlreadyHasFile =
        _takeToken != null &&
        _currentRecording?.fileId != null &&
        _takeStatusNamedToken == _takeToken &&
        _takeStatusNamedFileId != null;
    _cancelPauseClaim();
    final sync = _realtime.state;
    _pauseClaimBytes = _realtimeStateBelongsToCurrentTake(sync)
        ? sync.bytesReceived
        : 0;
    _pauseClaimTimer?.cancel();
    _pauseClaimTimer = Timer(pauseClaimSettle, () {
      _pauseClaimTimer = null;
      if (_disposed || epoch != _takeEpoch) return;
      if (!recording || recordingPaused) return;
      if (realtimeState.bytesReceived > _pauseClaimBytes) return;
      // A status 2 with no live evidence for this take is only a late
      // duplicate (cold start with no live stream, or an inventory-rejected
      // start). Ignore it and wait for 1A0A/status 0 instead of latching
      // `paused`, which would permanently drop the auto-delete candidate.
      //
      // Exception: a *device* take may be paused between its 1A/06 file
      // announcement and the completion of this App's 1A/07 live start (a
      // held/slow file-key session). In that window the target is still in
      // flight for this take and no sink was ever published; that pause is
      // real and must be journaled as paused/unproven, otherwise the next
      // continue would append a same-id export. A start that already
      // completed (active sink, still zero bytes) keeps the rule above, and App
      // takes keep it too: their 0-byte take must never inherit a stale `02`
      // from the previous take. A cold take that was only bound by the
      // autoRealtime kick has no 1A06 naming and therefore never qualifies.
      final pauseClaimHasPendingStart =
          takeAlreadyHasFile &&
          _takeToken != null &&
          _ownerForToken(_takeToken!) == TakeOwner.device &&
          _liveStartInFlightFileId != null &&
          _liveStartInFlightToken == _takeToken &&
          !realtimeState.active;
      if (_takeLiveEvidenceEpoch != _takeEpoch &&
          !pauseClaimHasPendingStart) {
        return;
      }
      _applyRecordStatus(2, source: 'pause_claim');
    });
  }

  void _cancelPauseClaim() {
    _pauseClaimTimer?.cancel();
    _pauseClaimTimer = null;
    _pauseClaimBytes = 0;
  }

  /// Resolve current recording file id and start BLE realtime stream.
  /// Not gated by `autoRealtime` — the current recording always streams live so
  /// the PCM tap and the device-delete guard see every frame, regardless of the
  /// backlog-transfer setting.
  Future<void> _maybeStartAutoRealtime({required String reason}) async {
    if (!connected || !_ble.isConnected) return;
    if (isWifiExportSession) return;
    final recordingNow = recording || info?.recording == true;
    if (recordingNow) await _yieldAutoTransfer();

    if (!encryptReady) {
      final ok = await establishEncryptSession();
      if (!ok) {
        _setStatus(M.decryptFailedReconnect);
        _setError(M.deviceNotReadyLive);
        notifyListeners();
        return;
      }
    }

    // Prefer list-with-end-time: includes currentTransportTimestamp. A
    // non-coalescing generation guarantees the timestamp is not read from a
    // list that predates this recording.
    try {
      await _requestFileList('autoRealtime', coalesce: false);
    } catch (e) {
      debugPrint('[Realtime] listFiles failed: $e');
    }
    // The list request above reports its own progress (StatusKind.listingFiles).
    // Only claim the status while that progress — or the recording state this
    // arm belongs to — is still what the user sees: a bind/unbind/delete ACK
    // that landed while the request was in flight must not be overwritten by
    // a late hint from a take that has since been superseded.
    final stillArming =
        statusKind == StatusKind.listingFiles ||
        statusKind == StatusKind.recording;
    if (stillArming) {
      // Packet handler will call _kickRealtimeFromFileList when list arrives.
      _setStatus(recordingNow ? M.liveWaitingForFile : M.checkingUnexported);
      notifyListeners();
    }
    debugPrint('[Realtime] arm auto stream ($reason)');
  }

  void _kickRealtimeFromFileList(OfflineFileList list, {_FileListRun? run}) {
    if (!connected) return;
    if (isWifiExportSession) return;
    if (!recording && info?.recording != true) return;

    final curr = list.currentTransportTimestamp;
    final observedAt = _deleteClock.elapsed;
    final guardBefore = _currentTakeKickGuardId();
    if (curr != null && curr > 0 && guardBefore != null && curr < guardBefore) {
      // The page names an older file than the one this take already owns or
      // is starting. Do not even record it as an observation: the raw cache
      // must not be pointed back at the previous take's file.
      stderr.writeln(
        '[MicMode] skip stale transport page $curr: current take guard '
        '$guardBefore',
      );
      return;
    }
    if (curr != null &&
        curr > 0 &&
        run == null &&
        !_coldTakePageMayKick(curr)) {
      // A generation-less page naming a file from before this cold take (or
      // the App take it replaced) must not be started: it would consume the
      // one-shot cold arm and open a sink for a background file.
      stderr.writeln(
        '[MicMode] skip cold-start page $curr: not plausible for this take',
      );
      return;
    }
    if (curr != null && curr > 0) {
      // A requested list is stamped with its request generation; its
      // *execution* time is the binding boundary: an autoRealtime request
      // issued at app_start may wait behind the previous generation and its
      // response arrives after this take's live edge. Token/epoch gates below
      // keep a page requested for a previous take out. An unsolicited `1A/0E`
      // page has no request, so it is judged at handling time.
      _recordTransportObservation(
        fileId: curr,
        duration: list.currentTransportDuration,
        startedAtElapsed: run?.startedAtElapsed ?? observedAt,
        transportEpoch: run?.transportEpoch ?? _transportReportEpoch,
        connectionEpoch: run?.connectionEpoch ?? _connectionEpoch,
        deviceId: run?.deviceId ?? _currentOwnershipId,
      );
    }
    if (run != null && !_fileListRunMayKick(run, list)) {
      // A generation issued before this take was bound, or one that belongs
      // to the previous take/link, may name the old file. Starting it would
      // supersede the new take's live sink.
      stderr.writeln(
        '[MicMode] skip live start from stale list ${run.generation}: '
        'epoch ${run.transportEpoch}/$_transportReportEpoch',
      );
      return;
    }
    int? fileId;
    if (curr != null && curr > 0) {
      fileId = curr;
    } else if (recording || info?.recording == true) {
      // Fall back to newest offline entry (often the live file once listed).
      if (list.files.isNotEmpty) {
        final newest = list.files.first.fileId;
        if (_pendingDeviceDeletes.containsKey(newest)) {
          // No current-transport field: the newest row may be the previous
          // take's file that still has a pending delete. Opening it fresh
          // would quarantine the very local copy the delete proof needs.
          stderr.writeln(
            '[MicMode] skip fallback live start for $newest: pending delete',
          );
          return;
        }
        fileId = newest;
      }
    }

    if (fileId == null || fileId <= 0) {
      if (recording || info?.recording == true) {
        _setStatus(M.waitingForRecordingStart);
        notifyListeners();
      }
      return;
    }

    // The `files.first` fallback has no trailer, so it needs the same
    // cold-start gate as an unsolicited page: a requested generation was
    // already judged by `_fileListRunMayKick` above.
    if (run == null && !_coldTakePageMayKick(fileId)) {
      stderr.writeln(
        '[MicMode] skip cold-start fallback $fileId: not plausible for this '
        'take',
      );
      return;
    }

    // A page may still name a background/pre-start file after the App take
    // exists (the D3200 can resume that file before its own 1A06). Kicking it
    // would open a fresh background session and supersede the App take's live
    // sink, so only a file this take can own may be started here. A plausible
    // new file still kicks, which keeps the lost-1A06 fallback.
    final take = _appTake;
    if (take != null &&
        !take.appStopRequested &&
        fileId != take.fileId &&
        fileId != take.announcedFileId &&
        _isBackgroundTakeFile(take, fileId)) {
      stderr.writeln(
        '[MicMode] skip live start for background $fileId: App take owns '
        '${take.fileId ?? take.announcedFileId ?? "-"}',
      );
      return;
    }

    // A single 1A/0E page has no generation. Once this take already owns
    // or is starting a file, an older id may never replace it; the current
    // live/queued id is a no-op, and only a newer id may switch (unless it is
    // already a delete candidate/claim). A journal-only equal id stays
    // startable so a paused take can still be resumed.
    final guard = _currentTakeKickGuardId();
    if (guard != null && fileId < guard) {
      stderr.writeln(
        '[MicMode] skip live switch to $fileId: current take guard $guard',
      );
      return;
    }
    if (realtimeState.active &&
        realtimeState.fileId == fileId &&
        (realtimeState.takeToken == _takeToken ||
            (_takeToken == null &&
                _attemptBackgroundSink?.token == realtimeState.takeToken &&
                _attemptBackgroundSink?.fileId == fileId))) {
      return;
    }
    // An equal id already queued or in flight *for this attempt* is a no-op;
    // queueing it again would re-open (and possibly quarantine) the same sink.
    // A target from a previous take must not swallow this take's request: the
    // device can reuse a file id across takes.
    //
    // The in-flight attempt may have retired its unproven App token after the
    // request was captured and now owns a background token (`_takeToken` is
    // null). A page arriving in that window is still for the same attempt and
    // must not queue a second start that would supersede and quarantine the
    // sink this one is already opening.
    final inFlightOwnedByAttempt =
        _liveStartInFlightFileId == fileId &&
        (_liveStartInFlightToken == _takeToken ||
            (_takeToken == null &&
                _attemptBackgroundSink?.fileId == fileId));
    if (_liveStartRunning != null &&
        ((_liveStartQueuedFileId == fileId &&
                _liveStartQueuedToken == _takeToken) ||
            inFlightOwnedByAttempt)) {
      return;
    }
    if (guard != null &&
        fileId > guard &&
        (_pendingDeviceDeletes.containsKey(fileId) ||
            _offlineDeleteClaims.containsKey(fileId))) {
      stderr.writeln(
        '[MicMode] skip live switch to $fileId: pending delete/claim',
      );
      return;
    }

    // Fire-and-forget: [_requestLiveStart] contains every failure and keeps a
    // single runner, so a burst of 1A/06/list updates cannot interleave two
    // starts (or two `1A/11` takeovers) on the wire.
    _requestLiveStart(fileId);
    _setStatus(M.receivingRecording);
    notifyListeners();
  }

  /// Requests a live transfer for [fileId]; latest request wins.
  ///
  /// Only one start may own the wire at a time ([_liveStartRunning]). A newer
  /// request replaces any queued one, and the runner picks it up after the
  /// current attempt settles. `stopRecord` and a disconnect bump
  /// [_liveStartGeneration] and clear the queued id, so a superseded start can
  /// never open a session afterwards.
  void _requestLiveStart(int fileId) {
    // The cold-start inventory arm has done its job (or is no longer safe)
    // once any file is requested. The live-evidence latch is deliberately not
    // set here: a request is transport intent, not proof that this take has
    // received audio. An autoRealtime page can kick while the sink is still at
    // zero slices, and a stale `02` from the previous take must not be
    // confirmed on that basis; only a byte increase attributed to this take by
    // `_onRealtimeState` writes the latch.
    _deviceColdKickArm = null;
    _liveStartQueuedFileId = fileId;
    _liveStartQueuedToken = _takeToken;
    if (_liveStartRunning != null) return;
    final run = _drainLiveStarts();
    _liveStartRunning = run;
    unawaited(run);
  }

  Future<void> _drainLiveStarts() async {
    try {
      while (true) {
        final fileId = _liveStartQueuedFileId;
        final queuedToken = _liveStartQueuedToken;
        if (fileId == null) break;
        _liveStartQueuedFileId = null;
        _liveStartQueuedToken = null;
        if (!connected || !_ble.isConnected) break;
        // From here until the attempt settles, the queued id is gone. Record
        // the target (and the take that requested it) so the kick guard and
        // the duplicate check still see this in-flight start.
        // The identity is the token captured when the request was made; a
        // take that replaced it while this attempt waited must not supply the
        // session token written by the 1A/07. No fallback to the current
        // `_takeToken`: that is exactly the cross-token leak.
        final attemptToken = queuedToken;
        _liveStartInFlightFileId = fileId;
        _liveStartInFlightToken = attemptToken;
        try {
          await _startCurrentRecordingTransfer(
            fileId,
            attemptToken: attemptToken,
          );
        } catch (error) {
          // Every failure is contained here: call sites are fire-and-forget
          // and must not surface an unhandled async error.
          debugPrint('[Realtime] start $fileId failed: $error');
        } finally {
          // Only clear the pair this attempt recorded: a newer target that
          // replaced it must keep its own in-flight evidence.
          if (_liveStartInFlightFileId == fileId &&
              _liveStartInFlightToken == attemptToken) {
            _liveStartInFlightFileId = null;
            _liveStartInFlightToken = null;
          }
        }
      }
    } finally {
      _liveStartRunning = null;
      // A failed/tombstoned attempt must never keep the guard alive after the
      // runner settled: the next file still has to be able to self-rescue.
      // Clear before re-requesting, which starts a new in-flight attempt.
      _liveStartInFlightFileId = null;
      _liveStartInFlightToken = null;
      // A request that arrived while the loop was between its last read and
      // this finally must not be lost.
      final queued = _liveStartQueuedFileId;
      if (queued != null && connected && _ble.isConnected) {
        _requestLiveStart(queued);
      }
    }
  }

  /// Chooses how the next live start for [fileId] opens its local export.
  ///
  /// Append is only returned when the same take can be proven: the stream's
  /// live sink still carries this token, a device identity already recorded a
  /// live edge and the device still reports this exact file, a proved journal
  /// identity is backed by a current-file report plus a non-backwards
  /// duration, or (for App takes) the user explicitly resumed this exact
  /// take/file. A background/pre-start file, a missing token, a reused id or
  /// any unprovable boundary opens fresh (the old bytes are quarantined), and
  /// an unprovable App token is retired first.
  ({RealtimeStartMode mode, int? takeToken, bool identityUnproven})
  _liveStartIdentity(int fileId, {required int? attemptToken}) {
    // The take token is fixed when the attempt is requested. Stream/journal
    // evidence is still read as late as possible, but the identity written to
    // the 1A/07/session belongs to this attempt, never to a take that replaced
    // it while the start waited.
    final token = attemptToken;
    final hint = _resumeHint;
    final explicitResume =
        hint != null && hint.fileId == fileId && hint.takeToken == token;
    if (hint != null && hint.fileId == fileId && hint.takeToken == token) {
      // One-shot: the hint is consumed only by the attempt it was issued for.
      // A stale attempt must not eat the new take's hint. It is only one
      // piece of evidence for the policy below; it never bypasses the
      // current-file/duration gates.
      _resumeHint = null;
    }
    // Scope the App take to this attempt: a take minted/swapped while the
    // start was queued must not supply this attempt's identity.
    final currentAppTake = _appTake;
    final take = currentAppTake != null && currentAppTake.token == token
        ? currentAppTake
        : null;
    if (take != null && _isBackgroundTakeFile(take, fileId)) {
      // The device resumed an older/backlog file. It is not this App take's
      // file; a fresh open keeps its bytes in quarantine and starts a new
      // local export under a background identity.
      final backgroundToken = _mintBackgroundTokenForAttempt(fileId);
      stderr.writeln(
        '[MicMode] background file $fileId opens fresh '
        '(background token $backgroundToken)',
      );
      return (
        mode: RealtimeStartMode.fresh,
        takeToken: backgroundToken,
        identityUnproven: true,
      );
    }

    final currentRestored = _restoredTake;
    final restored = currentRestored != null && currentRestored.token == token
        ? currentRestored
        : null;
    // A held App take (positive token, no `_AppTake`) belongs to one file. A
    // live start for another file is the take that superseded it: adopt it as
    // a device take here as well, so a start no frame named cannot open it
    // under the held token.
    if (take == null && token != null && token > 0 && token == _takeToken) {
      final heldFileId = _heldTakeFileFor(token);
      if (heldFileId != null && heldFileId != fileId) {
        _adoptDeviceTakeOverHeldTake(fileId: fileId, heldFileId: heldFileId);
        return _liveStartIdentity(fileId, attemptToken: _takeToken);
      }
    }
    // Caller selection is scoped to the attempt take: the file-id disjuncts
    // used to re-attribute a stale attempt to a newer take.
    final int? callerToken = take != null ? take.token : token;
    final TakeOwner callerOwner = take != null
        ? TakeOwner.app
        : token == null
            ? TakeOwner.background
            : _ownerForToken(token);
    if (callerToken == null) {
      // No identity at all (device-key/foreign take, or a token cleared by a
      // reconnect). Never echo the stream's token — that was the cold-resume
      // `null == null` append bug. Fail closed under a background token.
      final backgroundToken = _mintBackgroundTokenForAttempt(fileId);
      final unproven =
          _realtime.hasTakeTokenForFile(fileId) ||
          _takeIdentity.identityForFile(fileId) != null;
      stderr.writeln(
        '[MicMode] no take identity for $fileId; fresh '
        '(background token $backgroundToken, unproven=$unproven)',
      );
      return (
        mode: RealtimeStartMode.fresh,
        takeToken: backgroundToken,
        identityUnproven: unproven,
      );
    }

    final identity =
        _takeIdentity.identityForFile(fileId) ??
        ((restored != null && restored.fileId == fileId) ? restored : null);
    final streamToken = _realtime.takeTokenForFile(fileId);
    // "The stream still writes this file under *this* token" is the only
    // in-process proof that a paused take never finalized. `hasTakeTokenForFile`
    // cannot serve: it stays true after a finalize.
    final streamLive =
        _realtime.isFileLive(fileId) && streamToken == callerToken;
    // Only an observation for *this* file in the current take generation is
    // evidence. A cache from another id, an earlier take, or a list that
    // predates this take's binding could otherwise veto/confirm the wrong take.
    final currentDuration = _advisoryDurationFor(fileId);
    final plan = RecorderController._takeIdentityPolicy.decideTakeOpen(
      TakeOpenFacts(
        fileId: fileId,
        callerToken: callerToken,
        callerOwner: callerOwner,
        identity: identity,
        deviceSerial: _currentOwnershipId,
        transportDurationMs: currentDuration == null || currentDuration <= 0
            ? null
            : currentDuration,
        deviceReportsSameFile: _deviceReportsFile(fileId),
        fileWasPreExisting:
            (take != null && take.preStartIds.contains(fileId)) ||
            (identity != null && identity.preStartIds.contains(fileId)) ||
            _takeIdentity.wasPreStartId(fileId),
        terminal: take?.appStopRequested == true,
        streamHasToken: _realtime.hasTakeTokenForFile(fileId),
        streamToken: streamToken,
        streamLive: streamLive,
        explicitResume: explicitResume,
      ),
    );
    if (plan.mode == TakeOpenMode.fresh &&
        plan.identityUnproven &&
        plan.token != null &&
        plan.token! > 0 &&
        // Retire only the token that is still current. An orphan attempt
        // (attempt take already gone) must still retire its own journal row
        // below, so this must not additionally require a non-null take.
        plan.token == _takeToken) {
      // The start cannot prove it continues this App take. Never let the old
      // App token flow into a fresh session: retire it (so the journal cannot
      // offer it again on a later cold start) and open under a background
      // token. Nothing here can create delete ownership.
      final retiredFileId = identity?.fileId ?? fileId;
      final retiredStartedAt = identity?.startedAt ?? restored?.startedAt;
      if (take != null) {
        _dropAppTake(
          reason: 'fresh ${plan.reason}; identity unproven',
          phase: TakePhase.superseded,
          fileId: retiredFileId,
        );
      } else {
        _journalTake(
          token: plan.token!,
          owner: TakeOwner.app,
          phase: TakePhase.superseded,
          startedAt: retiredStartedAt,
          fileId: retiredFileId,
          preStartIds: identity?.preStartIds ?? const <int>{},
        );
        if (_takeToken == plan.token) {
          _rememberRetiredPreStartIds(
            plan.token,
            startedAt: retiredStartedAt,
          );
          _takeToken = null;
          // The retired App token ended any previous attempt's background
          // sink; the mint below records this attempt's own sink.
          _clearAttemptBackgroundSink();
        }
      }
      // A newer take's restored identity must survive a stale attempt.
      if (currentRestored != null && currentRestored.token == token) {
        _restoredTake = null;
      }
      _resumeHint = null;
      // Mint first, then record: the helper sets this attempt's background
      // sink only after `_mintDeviceToken` cleared the previous one.
      final backgroundToken = _mintBackgroundTokenForAttempt(fileId);
      stderr.writeln(
        '[MicMode] fresh $fileId (${plan.reason}); retired unproven App '
        'identity -> background token $backgroundToken',
      );
      return (
        mode: RealtimeStartMode.fresh,
        takeToken: backgroundToken,
        identityUnproven: true,
      );
    }
    if (plan.mode == TakeOpenMode.resume && plan.token != null) {
      if (!_realtime.hasTakeTokenForFile(fileId)) {
        // Cold resume: seed the journal identity so `_openSession` can prove
        // the append instead of quarantining the old export.
        _realtime.seedTakeTokenForFile(fileId, plan.token);
      } else if (streamToken != plan.token) {
        return (
          mode: RealtimeStartMode.fresh,
          takeToken: plan.token,
          identityUnproven: plan.identityUnproven,
        );
      }
      if (take != null && take.token == plan.token) take.controlProven = true;
      final memo = _pausedAppTakeMemo;
      if (memo != null && memo.token == plan.token) memo.controlProven = true;
      if (restored != null && restored.token == plan.token) {
        _restoredTakeControlProven = true;
      }
      stderr.writeln(
        '[MicMode] resume $fileId token=${plan.token} (${plan.reason})',
      );
      return (
        mode: RealtimeStartMode.resume,
        takeToken: plan.token,
        identityUnproven: plan.identityUnproven,
      );
    }
    final freshToken =
        plan.token ?? _mintBackgroundTokenForAttempt(fileId);
    stderr.writeln(
      '[MicMode] fresh $fileId token=$freshToken (${plan.reason})',
    );
    return (
      mode: RealtimeStartMode.fresh,
      takeToken: freshToken,
      identityUnproven: plan.identityUnproven,
    );
  }

  Future<void> _startCurrentRecordingTransfer(
    int fileId, {
    required int? attemptToken,
  }) async {
    _bindCurrentRecording(fileId: fileId);
    final generation = _liveStartGeneration;

    // Set once [RealtimeBleStream.beginTransportTakeover] has armed a head
    // barrier. It is handed to `startForFileWithMode` (which consumes it) or
    // released in the `finally` below on every abort path, so a failed attempt
    // can never leave a barrier behind for an unrelated start.
    int? takeoverToken;

    try {
      await _yieldAutoTransfer();
      if (!connected || !_ble.isConnected) return;
      if (!recording && info?.recording != true) return;
      if (generation != _liveStartGeneration) return;

      // A pull may own the transport, or may be about to claim it. Cancel and
      // await it *before* deciding the takeover path: a manual pull blocked in
      // `_exportDir`/part-open has not reached `onTransportStart` yet, so the
      // sticky flag alone cannot see it. Bumping the generation first makes
      // the pull's pre-write check and its queued `1A/07` guard false, so the
      // released pull can never write its start after the live one.
      final pullGeneration = ++_pullTransportGeneration;
      final pullWasInFlight = _pullInFlight != null;
      _blePull.cancel();
      final abandonedPull = _pullInFlight;
      if (abandonedPull != null) {
        try {
          await abandonedPull.timeout(
            const Duration(seconds: 2),
            onTimeout: () {},
          );
        } catch (_) {}
      }
      if (!connected || !_ble.isConnected) return;
      if (!recording && info?.recording != true) return;
      if (generation != _liveStartGeneration) return;

      // Sticky is set only after the pull actually put its `1A/07` on the
      // wire; a pull that was still preparing never did, so there is nothing
      // to stop. But it *was* in flight when this live start was requested and
      // its tail could already be on the way: take the conservative takeover
      // path (stop+drain, head barrier, suspect finalize) for it too.
      final takeover = _pullTransportMayBeLive || pullWasInFlight;

      if (takeover) {
        // Arm the barrier before the stop: from this point a `1A/06` is
        // ignored and no slice is buffered, and the barrier is bound to the
        // start that will consume this token.
        final token = _realtime.beginTransportTakeover();
        takeoverToken = token;
        try {
          // Stop the abandoned transport before a live one starts; the drain
          // window lets the device's queued tail arrive with no live sink open.
          // The generation guard tombstone-cancels a `1A/11` that was overtaken
          // by stop/disconnect while it waited behind another write.
          await _writeWire(
            DeviceCommands.stopBtTransport(),
            wireClass: WireClass.transport,
            stillValid: () => generation == _liveStartGeneration,
          );
        } catch (error) {
          // A cancelled/failed stop must *not* fall through to `startForFile`:
          // opening a live session on top of the old transport would append the
          // device's stale tail to the new file. Keep the sticky flag so the
          // next attempt retries the takeover.
          debugPrint('[Realtime] stopBtTransport failed: $error');
          return;
        }
        if (generation != _liveStartGeneration) return;
        await Future<void>.delayed(const Duration(milliseconds: 500));
        if (!connected || !_ble.isConnected) return;
        if (!recording && info?.recording != true) return;
        if (generation != _liveStartGeneration) return;
        // The stop and its drain are complete, so the slice-drop scope can end.
        // The head barrier stays bound to `token` until the start consumes it.
        _realtime.endTransportTakeover(token);
        if (pullGeneration == _pullTransportGeneration) {
          // The abandoned transport is stopped and drained; a later live take
          // must not repeat the takeover for it.
          _pullTransportMayBeLive = false;
        }
      }

      if (generation != _liveStartGeneration) return;
      // Never open a live session without the file-key session: without it the
      // ciphertext slices are decoded as Opus and become loud noise.
      if (!encryptReady) {
        final ok = await establishEncryptSession();
        if (!ok) {
          _setStatus(M.decryptFailedReconnect);
          _setError(M.deviceNotReadyLive);
          notifyListeners();
          return;
        }
        if (generation != _liveStartGeneration) return;
        if (!connected || !_ble.isConnected) return;
        if (!recording && info?.recording != true) return;
      }
      try {
        // Hand ownership of the token to the stream. From here on the stream
        // either consumes it (matching `1A/07` head becomes mandatory) or
        // keeps it in its pending-start slot; it must not be cancelled here.
        // The identity is decided as late as possible for the stream/hint
        // evidence, but the take token is the one this attempt captured when
        // it was requested: a newer take must not be written into this
        // attempt's 1A/07/session.
        final identity = _liveStartIdentity(
          fileId,
          attemptToken: attemptToken,
        );
        // Reusing a file id must never rename/quarantine a file the player
        // still holds: stop playback before the fresh open touches the path.
        if (identity.mode == RealtimeStartMode.fresh &&
            (playingFileId == fileId ||
                (playingPath != null &&
                    ExportCatalog.fileIdFromPath(playingPath!) == fileId))) {
          await stopPlayback();
        }
        final token = takeoverToken;
        takeoverToken = null;
        await _realtime.startForFileWithMode(
          fileId,
          mode: identity.mode,
          takeToken: identity.takeToken,
          takeoverToken: token,
          identityUnproven: identity.identityUnproven,
        );
      } catch (error) {
        // The stream reports `start_failed`; the controller seam only needs to
        // avoid an unhandled async error from its unawaited call sites.
        debugPrint('[Realtime] start $fileId failed: $error');
      }
    } finally {
      final pending = takeoverToken;
      if (pending != null) _realtime.cancelTransportTakeover(pending);
    }
  }

  Future<void> _yieldAutoTransfer() async {
    final done = _autoTransferDone;
    if (done == null) return;
    _autoTransferYieldRequested = true;
    // Invalidate the pull's transport generation *before* cancelling: a `1A/07`
    // that is still queued must be tombstoned by the arbiter rather than
    // written after the caller takes the transport. This is what keeps the
    // 2 s wait from having to cover a queued frame.
    _pullTransportGeneration++;
    _blePull.cancel();
    // Wait for the old sink and packet subscription to close before another
    // caller takes ownership of the shared BLE puller.
    await done.future;
  }
}
