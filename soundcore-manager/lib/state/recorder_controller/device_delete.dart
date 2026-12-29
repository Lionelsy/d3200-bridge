part of '../recorder_controller.dart';

extension _RecorderControllerDeviceDelete on RecorderController {
  void _handleRealtimeDoneForDeviceDelete(RealtimeStreamState s) {
    final take = _appTake;
    if (take == null) {
      // Device-key start/stop, or a start whose probe timed out: the App never
      // owned this take, so it is never auto-deleted (deliberate policy choice).
      return;
    }
    // The final must name the same take that the stream opened for this file.
    // A `done` for another take (reused file id, a background stream, or a
    // legacy session with no identity) can never justify deleting this take's
    // device file, and it must not consume the App take token.
    final finalToken = s.takeToken;
    if (finalToken == null || finalToken != take.token) {
      stderr.writeln(
        '[MicMode] keep device file ${s.fileId ?? "-"}: realtime done for '
        'token ${finalToken ?? "-"} (App take ${take.token})',
      );
      return;
    }
    final id = s.fileId;
    final path = s.path;
    final bound =
        id != null &&
        id > 0 &&
        path != null &&
        take.fileId == id &&
        _isBoundTakeFile(take, id);
    if (!bound) {
      if (id != null && _isBackgroundTakeFile(take, id)) {
        // The resumed pre-start file finished (or switched) before the App's
        // own 1A06/file arrived. Keep the token for the announced file.
        stderr.writeln(
          '[MicMode] keep App take after background done $id'
          '${take.announcedFileId == null ? "" : " (announced ${take.announcedFileId})"}',
        );
        return;
      }
      _dropAppTake(
        reason: 'done for an unbound file',
        phase: TakePhase.superseded,
        fileId: id,
      );
      return;
    }
    // 1A0A for the bound App take is definitive proof that the take is over:
    // it also clears a drop-era "may still be open" flag.
    _appTakeStarted = false;
    _clearAppDeviceTakeOpenForCurrentDevice();
    _pausedAppTakeMemo = null;
    _clearDeviceTakeMayBeOpenForCurrentDevice();
    // Persist the terminal identity *before* the candidate exists: the delete
    // gate requires `/finalized + exactPath + token` to agree with the
    // journal immediately before `1A/10`.
    _journalTake(
      token: take.token,
      owner: TakeOwner.app,
      phase: TakePhase.finalized,
      fileId: id,
      startedAt: take.startedAt,
      preStartIds: take.preStartIds,
      exactPath: path,
      fileIdWasPreExisting: take.fileIdWasPreExisting,
      identityUnproven: take.identityUnproven || s.identityUnproven,
    );
    _queueDeviceDeleteCandidate(
      fileId: id,
      opusPath: path,
      bytesReceived: s.bytesReceived,
      sequenceGaps: s.sequenceGaps,
      resumedSession: s.resumedSession,
      integritySuspect: s.integritySuspect,
      identityUnproven: s.identityUnproven,
      appTake: take,
    );
    // One file per App take; the token never outlives its `done` final.
    _dropAppTake(
      reason: '1A0A done',
      phase: TakePhase.finalized,
      fileId: id,
      exactPath: path,
    );
  }

  /// Drops an App take whose realtime stream ended without 1A0A `done`.
  ///
  /// A `switch`/`stop`/`rejected`/`recording_stopped` final can never be
  /// followed by a `done` for the same stream (the stream detaches its file),
  /// so keeping the token would let a *later* device-key take bind to it and
  /// inherit `appStopRequested`. The identity rules require the opposite: retain the file.
  void _invalidateAppTakeOnUnfinishedFinal(RealtimeStreamState s) {
    final take = _appTake;
    if (take == null) return;
    // While disconnected the token stays with `interrupted = true`, which is
    // the stronger guard for a take whose boundary is unknown.
    if (!connected) return;
    // A final that cannot prove it belongs to this App take must not retire
    // the token: another take may still own the file id (or the stream may
    // have no identity at all). The token is dropped only by a final that is
    // explicitly attributed to it.
    final finalToken = s.takeToken;
    if (finalToken == null || finalToken != take.token) {
      stderr.writeln(
        '[MicMode] keep App take after final ${s.finalizeReason}: stream token '
        '${finalToken ?? "-"} is not App take ${take.token}',
      );
      return;
    }
    if (s.finalizeReason == 'recording_paused' &&
        ((_resumeInFlight && _resumePendingTake?.token == take.token) ||
            (recording && !recordingPaused))) {
      // `resumeRecord` is explicitly finalizing the stale paused stream in
      // order to reopen it via `listFiles` + `startForFile`; keep `_appTake`
      // and `_resumeHint` intact for that live resume.
      return;
    }
    final id = s.fileId;
    // A final for a background/backlog stream (pre-start resume, or an older
    // file the device replayed before its 1A06) does not end this take.
    if (id != null && _isBackgroundTakeFile(take, id)) {
      stderr.writeln(
        '[MicMode] keep App take after background final $id '
        '(${s.finalizeReason})',
      );
      return;
    }
    _appTakeStarted = false;
    // A pause final still belongs to the same take and may be resumed. The
    // stream reports `recording_paused` for a device-confirmed pause settle
    // and keeps the historical `recording_stopped` for generic settles (older
    // callers/takeover recovery); an App take accepts both as a pause. Any
    // other unfinished final is a hard boundary. Both drop the delete
    // ownership (a paused/failed take is never deletable), but the journal
    // distinguishes them so a real pause can still append.
    final pauseFinal =
        s.finalizeReason == 'recording_stopped' ||
        s.finalizeReason == 'recording_paused';
    if (pauseFinal) {
      if (take.fileId == null && id != null && id > 0) take.fileId = id;
      if (take.announcedFileId == null && take.fileId != null) {
        take.announcedFileId = take.fileId;
      }
      _pausedAppTakeMemo = take;
    } else {
      _pausedAppTakeMemo = null;
    }
    _dropAppTake(
      reason: 'take ended without 1A0A (${s.finalizeReason})',
      phase: pauseFinal ? TakePhase.paused : TakePhase.superseded,
      fileId: id,
      exactPath: s.path,
      clearToken: !pauseFinal,
    );
    stderr.writeln(
      '[MicMode] keep device file ${id ?? "-"}: take ended without 1A0A '
      '(${s.finalizeReason})',
    );
  }

  /// The one and only place a device-delete candidate can be created.
  ///
  /// Everything here has already been bound to an App take; the policy decides
  /// whether the candidate is kept (`hold`) or rejected (`drop`).
  void _queueDeviceDeleteCandidate({
    required int fileId,
    required String opusPath,
    required int bytesReceived,
    required int sequenceGaps,
    required bool resumedSession,
    required bool integritySuspect,
    required bool identityUnproven,
    required _AppTake appTake,
  }) {
    // The candidate must delete the device file whose bytes the local copy
    // mirrors. A path that names another recording (or no recording id) is not
    // proof of a local copy for [fileId], so the device file is kept.
    if (ExportCatalog.fileIdFromPath(opusPath) != fileId) {
      stderr.writeln(
        '[MicMode] keep device file $fileId: local path '
        '${p.basename(opusPath)} does not name that file',
      );
      return;
    }
    final deviceId = _currentOwnershipId;
    final finalizedAt = _deleteClock.elapsed;
    var opusExists = false;
    var opusLength = -1;
    try {
      final file = File(opusPath);
      opusExists = file.existsSync();
      if (opusExists) opusLength = file.lengthSync();
    } catch (_) {}
    // The pre-check may only *reject* on trustworthy data, never authorise:
    // it reads the most recent verified inventory, whatever its age, so a
    // file the device is known to hold with other bytes is never queued. The
    // manifest that authorises the delete must still come from an inventory
    // generation that starts after this instant, which none can have yet.
    final facts = DeviceDeleteFacts(
      autoDeleteEnabled: autoDeleteDeviceRecordings,
      hasAppTake: true,
      appStopRequested: appTake.appStopRequested,
      takePaused: appTake.paused,
      takeInterrupted: appTake.interrupted,
      takeFileId: appTake.fileId,
      finalFileId: fileId,
      bytesReceived: bytesReceived,
      sequenceGaps: sequenceGaps,
      resumedSession: resumedSession,
      integritySuspect: integritySuspect,
      opusExists: opusExists,
      opusLength: opusLength,
      devicePayloadBytes: _verifiedManifestFor(fileId)?.payloadBytes,
      currentlyRecording: recording || recordingPaused,
      realtimeActive: realtimeState.active,
      fileIdWasPreExisting: appTake.fileIdWasPreExisting,
      identityUnproven: appTake.identityUnproven || identityUnproven,
      localCopyOwned: _autoDeleteLocalCopyOwned(opusPath),
    );
    if (!RecorderController._deletePolicy.shouldEnqueue(facts)) {
      stderr.writeln('[MicMode] keep device file $fileId: failed pre-check');
      _recordDeviceDeleteStatus(
        fileId: fileId,
        stage: DeviceDeleteStage.kept,
        reason: _keptReasonForFacts(facts),
        localCopyConfirmed: _factsLocalCopyConfirmed(facts),
        deviceId: deviceId,
        facts: facts,
        finalizedAtElapsed: finalizedAt,
        takeToken: appTake.token,
        exactPath: opusPath,
      );
      return;
    }
    final candidate = _DeleteCandidate(
      deviceId: deviceId,
      fileId: fileId,
      opusPath: opusPath,
      exactPath: opusPath,
      takeToken: appTake.token,
      bytesReceived: bytesReceived,
      sequenceGaps: sequenceGaps,
      resumedSession: resumedSession,
      integritySuspect: integritySuspect,
      identityUnproven: appTake.identityUnproven || identityUnproven,
      fileIdWasPreExisting: appTake.fileIdWasPreExisting,
      finalizedAtElapsed: finalizedAt,
    );
    final existing = _pendingDeviceDeletes.putIfAbsent(fileId, () => candidate);
    if (identical(existing, candidate)) _deviceDeleteRetryAttempts = 0;
    _recordDeviceDeleteStatus(
      fileId: fileId,
      stage: DeviceDeleteStage.pending,
      reason: _pendingReasonForFacts(facts),
      localCopyConfirmed: _factsLocalCopyConfirmed(facts),
      deviceId: deviceId,
      facts: facts,
      finalizedAtElapsed: candidate.finalizedAtElapsed,
      takeToken: candidate.takeToken,
      exactPath: candidate.exactPath,
    );
    unawaited(_persistSettings());
    // `realtimeState` is assigned after this callback, so leave a settle beat
    // before the flush reads it; otherwise the old active stream would hold.
    _scheduleDeviceDeleteFlush();
  }

  /// The policy's local-completeness verdict, computed from the same facts
  /// ([DeviceDeletePolicy.decide]'s local gate) and never from
  /// [hasLocalExportCopy].
  bool _factsLocalCopyConfirmed(DeviceDeleteFacts facts) =>
      facts.localCopyOwned &&
      facts.bytesReceived > 0 &&
      facts.sequenceGaps == 0 &&
      !facts.resumedSession &&
      !facts.integritySuspect &&
      facts.opusExists &&
      facts.opusLength == facts.bytesReceived;

  /// A candidate only exists after the local gate passed, so its stored facts
  /// are the whole verdict; the file is not re-read for a display-only status
  /// except for the provenance ownership check below.
  bool _candidateLocalCopyConfirmed(_DeleteCandidate candidate) =>
      candidate.bytesReceived > 0 &&
      candidate.sequenceGaps == 0 &&
      !candidate.resumedSession &&
      !candidate.integritySuspect &&
      _autoDeleteLocalCopyOwned(candidate.exactPath);

  /// Whether the provenance index lets the local copy at [path] authorize a
  /// device delete for the current recorder.
  ///
  /// A path without a record keeps the existing candidate behaviour. An
  /// existing record must resolve to the current recorder (with a bound
  /// recorder an unowned record never matches) and still match the disk
  /// facts; another recorder's copy keeps the device file and writes no
  /// delete frame.
  bool _autoDeleteLocalCopyOwned(String path) {
    final record = _exportProvenance.recordFor(path);
    if (record == null) return true;
    // An unowned record (deviceId null) only matches when no recorder is
    // known at all; with a bound recorder it never proves this recorder's
    // copy. Another recorder's record never matches.
    if (!_ownershipMatchesCurrent(record.deviceId)) return false;
    final facts = _localFileFactsFor(path);
    if (facts == null) return false;
    return _provenanceRecordMatchesDisk(record, path, facts);
  }

  /// Re-checks the journal immediately before `1A/10`.
  ///
  /// The candidate must still be the *same* finalized App take, pointing at the
  /// exact same local path, on the same device. A missing/other/failed entry
  /// retires the candidate fail closed. When persistence is disabled (tests),
  /// there is no journal to consult and the in-memory candidate is the proof.
  bool _candidateIdentityStillValid(_DeleteCandidate candidate) {
    if (!_takeIdentity.enabled) return true;
    if (_takeIdentity.loadFailed) return false;
    if (candidate.takeToken <= 0) return false;
    if (candidate.fileIdWasPreExisting || candidate.identityUnproven) {
      return false;
    }
    if (_takeIdentity.hasUnpersistedToken(candidate.takeToken)) return false;
    final identity = _takeIdentity.identityForFile(candidate.fileId);
    if (identity == null) return false;
    if (identity.owner != TakeOwner.app) return false;
    if (identity.token != candidate.takeToken) return false;
    if (identity.phase != TakePhase.finalized) return false;
    if (identity.fileIdWasPreExisting || identity.identityUnproven) {
      return false;
    }
    if (!_ownershipIdsMatch(identity.deviceSerial, candidate.deviceId)) {
      return false;
    }
    final exactPath = identity.exactPath;
    if (exactPath == null) return false;
    return p.equals(p.absolute(exactPath), p.absolute(candidate.exactPath));
  }

  /// Why a `drop` happened, in the policy's own gate order.
  DeviceDeleteReason _keptReasonForFacts(DeviceDeleteFacts facts) {
    if (!facts.autoDeleteEnabled) return DeviceDeleteReason.autoDeleteDisabled;
    if (facts.takePaused) return DeviceDeleteReason.pausedTake;
    if (facts.takeInterrupted) return DeviceDeleteReason.interruptedTake;
    if (facts.fileIdWasPreExisting) return DeviceDeleteReason.fileIdReused;
    if (facts.identityUnproven) return DeviceDeleteReason.interruptedTake;
    if (!facts.hasAppTake || !facts.appStopRequested) {
      return DeviceDeleteReason.deviceKeyTake;
    }
    final takeFileId = facts.takeFileId;
    final finalFileId = facts.finalFileId;
    if (takeFileId == null ||
        finalFileId == null ||
        takeFileId <= 0 ||
        finalFileId <= 0 ||
        takeFileId != finalFileId) {
      return DeviceDeleteReason.fileIdReused;
    }
    if (!_factsLocalCopyConfirmed(facts)) {
      return DeviceDeleteReason.localIncomplete;
    }
    return DeviceDeleteReason.manifestMismatch;
  }

  /// Why a `hold` happened: a busy device or an inventory that has not listed
  /// the file yet.
  DeviceDeleteReason _pendingReasonForFacts(DeviceDeleteFacts facts) =>
      facts.currentlyRecording || facts.realtimeActive
      ? DeviceDeleteReason.deviceBusy
      : DeviceDeleteReason.manifestPending;

  /// Records one decision snapshot, at most once per change.
  ///
  /// Display-only: callers must already have made the decision. [deviceId]
  /// defaults to the current recorder so a late write for a device being left
  /// behind cannot attach its status to the next device.
  bool _sameDeviceDeleteFacts(DeviceDeleteFacts a, DeviceDeleteFacts b) =>
      a.autoDeleteEnabled == b.autoDeleteEnabled &&
      a.hasAppTake == b.hasAppTake &&
      a.appStopRequested == b.appStopRequested &&
      a.takePaused == b.takePaused &&
      a.takeInterrupted == b.takeInterrupted &&
      a.takeFileId == b.takeFileId &&
      a.finalFileId == b.finalFileId &&
      a.bytesReceived == b.bytesReceived &&
      a.sequenceGaps == b.sequenceGaps &&
      a.resumedSession == b.resumedSession &&
      a.integritySuspect == b.integritySuspect &&
      a.opusExists == b.opusExists &&
      a.opusLength == b.opusLength &&
      a.devicePayloadBytes == b.devicePayloadBytes &&
      a.currentlyRecording == b.currentlyRecording &&
      a.realtimeActive == b.realtimeActive &&
      a.fileIdWasPreExisting == b.fileIdWasPreExisting &&
      a.identityUnproven == b.identityUnproven &&
      a.localCopyOwned == b.localCopyOwned;

  bool _sameDeviceDeleteSnapshot(
    _DeviceDeleteStatusEntry entry,
    DeviceDeleteFacts? facts,
    Duration? finalizedAtElapsed,
    int? takeToken,
    String? exactPath,
  ) {
    if (facts == null &&
        finalizedAtElapsed == null &&
        takeToken == null &&
        exactPath == null) {
      return entry.facts == null &&
          entry.finalizedAtElapsed == null &&
          entry.takeToken == null &&
          entry.exactPath == null;
    }
    return entry.facts != null &&
        _sameDeviceDeleteFacts(entry.facts!, facts!) &&
        entry.finalizedAtElapsed == finalizedAtElapsed &&
        entry.takeToken == takeToken &&
        entry.exactPath == exactPath;
  }

  void _recordDeviceDeleteStatus({
    required int fileId,
    required DeviceDeleteStage stage,
    required DeviceDeleteReason reason,
    required bool localCopyConfirmed,
    String? deviceId,
    bool notify = true,
    DeviceDeleteFacts? facts,
    Duration? finalizedAtElapsed,
    int? takeToken,
    String? exactPath,
  }) {
    if (_disposed) return;
    final owner = deviceId ?? _currentOwnershipId;
    // The snapshot is only meaningful as a whole; a partial record is stored
    // without one so recheck sees it as display-only.
    final hasSnapshot =
        facts != null &&
        finalizedAtElapsed != null &&
        takeToken != null &&
        exactPath != null;
    final snapFacts = hasSnapshot ? facts : null;
    final snapAt = hasSnapshot ? finalizedAtElapsed : null;
    final snapToken = hasSnapshot ? takeToken : null;
    final snapPath = hasSnapshot ? exactPath : null;
    final existing = _deviceDeleteStatuses[fileId];
    final samePublic =
        existing != null &&
        _ownershipIdsMatch(existing.deviceId, owner) &&
        existing.status.stage == stage &&
        existing.status.reason == reason &&
        existing.status.localCopyConfirmed == localCopyConfirmed;
    if (samePublic) {
      if (_sameDeviceDeleteSnapshot(
        existing,
        snapFacts,
        snapAt,
        snapToken,
        snapPath,
      )) {
        return;
      }
      // Same visible decision: swap the snapshot only, without a rebuild.
      _deviceDeleteStatuses[fileId] = _DeviceDeleteStatusEntry(
        deviceId: owner,
        status: existing.status,
        facts: snapFacts,
        finalizedAtElapsed: snapAt,
        takeToken: snapToken,
        exactPath: snapPath,
      );
      return;
    }
    _deviceDeleteStatuses[fileId] = _DeviceDeleteStatusEntry(
      deviceId: owner,
      status: DeviceDeleteStatus(
        stage: stage,
        reason: reason,
        localCopyConfirmed: localCopyConfirmed,
      ),
      facts: snapFacts,
      finalizedAtElapsed: snapAt,
      takeToken: snapToken,
      exactPath: snapPath,
    );
    while (_deviceDeleteStatuses.length > RecorderController._deviceDeleteStatusMaxEntries) {
      _deviceDeleteStatuses.remove(_deviceDeleteStatuses.keys.first);
    }
    if (notify) notifyListeners();
  }

  /// Drops every status record. Used when the decision scope itself ends
  /// (setting off, another recorder) — callers notify.
  void _clearDeviceDeleteStatuses() {
    _deviceDeleteStatuses.clear();
  }

  /// A previously recorded completeness verdict for the same recorder, used
  /// when a manual delete confirms a file that also had an auto intent.
  bool _storedLocalCopyConfirmed(int fileId) {
    final entry = _deviceDeleteStatuses[fileId];
    if (entry == null || !_ownershipMatchesCurrent(entry.deviceId)) {
      return false;
    }
    return entry.status.localCopyConfirmed;
  }

  Future<DeviceDeleteRecheckResult> _recheckUnknownDeviceDelete(
    int fileId,
    _DeviceDeleteStatusEntry entry,
  ) async {
    final candidate = _pendingDeviceDeletes[fileId];
    if (candidate != null &&
        _ownershipMatchesCurrent(candidate.deviceId) &&
        candidate.deleteWritten &&
        candidate.writeCompletedElapsed != null) {
      final evidence = await _confirmAutoDeleteWithList(candidate);
      if (_disposed) return const DeviceDeleteRecheckResult.unavailable();
      if (evidence == _AutoDeleteEvidence.contradicted) {
        // The device lists a different file under this id than the one whose
        // delete was written: the intent is revoked, never written again.
        _revokeContradictedAutoDelete(candidate);
        return const DeviceDeleteRecheckResult.kept(
          DeviceDeleteReason.manifestMismatch,
        );
      }
      if (evidence != _AutoDeleteEvidence.confirmed) {
        return const DeviceDeleteRecheckResult.unavailable();
      }
      return _confirmRecheckDeleted(fileId, entry);
    }
    final snapshot = await _startFileListRun(
      'deleteConfirmRecheck',
      coalesce: false,
      bypassBusyGuard: true,
    );
    if (_disposed) return const DeviceDeleteRecheckResult.unavailable();
    if (!connected ||
        !_ble.isConnected ||
        snapshot.result != _FileListResult.complete ||
        snapshot.suspect ||
        snapshot.generation != _fileListGeneration) {
      return const DeviceDeleteRecheckResult.unavailable();
    }
    if (snapshot.files.isEmpty) {
      return const DeviceDeleteRecheckResult.unavailable();
    }
    if (snapshot.files.any((f) => f.fileId == fileId)) {
      return const DeviceDeleteRecheckResult.unavailable();
    }
    return _confirmRecheckDeleted(fileId, entry);
  }

  Future<DeviceDeleteRecheckResult> _confirmRecheckDeleted(
    int fileId,
    _DeviceDeleteStatusEntry entry,
  ) async {
    _pendingDeviceDeletes.remove(fileId);
    files.removeWhere((f) => f.fileId == fileId);
    selectedFileIds.remove(fileId);
    _recordDeviceDeleteStatus(
      fileId: fileId,
      stage: DeviceDeleteStage.deleted,
      reason: DeviceDeleteReason.confirmed,
      localCopyConfirmed: entry.status.localCopyConfirmed,
      deviceId: entry.deviceId,
      facts: entry.facts,
      finalizedAtElapsed: entry.finalizedAtElapsed,
      takeToken: entry.takeToken,
      exactPath: entry.exactPath,
    );
    await _persistSettings();
    if (_pendingDeviceDeletes.isEmpty) {
      _deviceDeleteRetryAttempts = 0;
      _deviceDeleteRetryTimer?.cancel();
      _deviceDeleteRetryTimer = null;
    }
    return const DeviceDeleteRecheckResult.deleted();
  }

  /// Re-arms auto-delete after a start attempt early-returned while its
  /// `_takeStartInProgress` window was open and swallowed delete triggers.
  void _resumeAutoDeletesAfterStartAbort() {
    _deviceDeleteRetryAttempts = 0;
    if (_pendingDeviceDeletes.isNotEmpty) _scheduleDeviceDeleteFlush();
  }

  /// Bounded, fail-closed drain of pending auto-delete candidates before a new
  /// take. Only called after `_probeDeviceRecording()` returned `false`.
  ///
  /// A manual start used to clear every candidate, so a deletion the
  /// finished take had already scheduled was silently skipped. The drain gives
  /// those candidates one bounded chance on a device that was just proven
  /// idle, then stops. It never relaxes a delete guard: the normal policy,
  /// a verified manifest, the complete-local-copy checks and the wire guard
  /// (`_AutoDeletePermit`) are still the only way to reach a `1A/10`, and
  /// nothing is deleted without the Mac-local copy.
  ///
  /// The manifest comes from the same verified source as the post-take flush
  /// (`_verifiedManifestFor`): a complete, non-suspect inventory generation
  /// that *started after* the candidate's `done`, on the same recorder and
  /// link. The `1A/0E` single-page path carries no request time, so it can
  /// never prove that and only holds here.
  Future<void> _drainPendingDeviceDeletesBeforeStart(Duration budget) async {
    if (!autoDeleteDeviceRecordings || _pendingDeviceDeletes.isEmpty) return;
    // Another delete pass already owns the serial lane. Waiting for it would
    // make the start unbounded; its own guards see `_takeStartInProgress`
    // (facts hold, `1A/10` tombstone), and whatever it leaves behind is either
    // retired after `01` or finished by the post-take flush.
    if (_deviceDeleteFlushRunning || _deviceDeleteConfirmationActive) {
      stderr.writeln(
        '[MicMode] pre-start delete drain skipped: another delete pass is '
        'running',
      );
      return;
    }
    // This pass owns the candidates until `01`: no settle/retry timer may race
    // it. Only a failed start re-arms the ladder.
    _deviceDeleteFlushTimer?.cancel();
    _deviceDeleteFlushTimer = null;
    _deviceDeleteRetryTimer?.cancel();
    _deviceDeleteRetryTimer = null;
    _deviceDeleteRetryAttempts = 0;

    final startedAt = _deleteClock.elapsed;
    final takeEpoch = _takeEpoch;
    bool timedOut() => _deleteClock.elapsed - startedAt >= budget;
    bool aborted() =>
        _disposed ||
        !connected ||
        !_ble.isConnected ||
        _explicitDisconnect ||
        recording ||
        recordingPaused ||
        realtimeState.active ||
        deviceTakeMayBeOpen ||
        _takeEpoch != takeEpoch;

    var candidates = _drainableDeleteCandidates();
    if (candidates.isEmpty) return;

    bool evidenceMissing() => candidates.any(
      (c) =>
          _verifiedManifestFor(c.fileId, notBefore: c.finalizedAtElapsed) ==
          null,
    );
    if (evidenceMissing()) {
      await _requestPreStartInventory(
        startedAt: startedAt,
        budget: budget,
        aborted: aborted,
      );
      if (aborted()) return;
      candidates = _drainableDeleteCandidates();
      if (candidates.isEmpty) return;
    }
    // A manual delete may have started while the inventory was in flight. Its
    // flow is user-initiated and owns the ACK window; waiting behind it would
    // make this start unbounded, so the drain gives up (fail closed) and the
    // candidate is retired or resolved after the take.
    if (_deviceDeleteFlushRunning || _deviceDeleteConfirmationActive) return;

    var changed = false;
    await _withDeviceDeleteLock(() async {
      try {
        for (final candidate in candidates) {
          if (aborted() || timedOut()) break;
          final id = candidate.fileId;
          if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
          if (candidate.deleteWritten) continue;
          if (!_ownershipMatchesCurrent(candidate.deviceId)) continue;
          if (!_candidateIdentityStillValid(candidate)) {
            // The journal no longer proves this is the same finalized take at
            // the same exact path (or its write was never persisted).
            _pendingDeviceDeletes.remove(id);
            changed = true;
            _recordDeviceDeleteStatus(
              fileId: id,
              stage: DeviceDeleteStage.kept,
              reason: DeviceDeleteReason.fileIdReused,
              localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
              deviceId: candidate.deviceId,
            );
            continue;
          }
          final manifest = _verifiedManifestFor(
            id,
            notBefore: candidate.finalizedAtElapsed,
          );
          // No trustworthy inventory started after this candidate's `done`:
          // hold. The candidate is retired once `01` succeeds (fail closed:
          // the device file stays and no delete is written).
          if (manifest == null) break;

          var opusExists = false;
          var opusLength = -1;
          try {
            final file = File(candidate.opusPath);
            opusExists = file.existsSync();
            if (opusExists) opusLength = file.lengthSync();
          } catch (_) {}
          final facts = DeviceDeleteFacts(
            autoDeleteEnabled: autoDeleteDeviceRecordings,
            hasAppTake: true,
            appStopRequested: true,
            takePaused: false,
            takeInterrupted: false,
            takeFileId: id,
            finalFileId: id,
            bytesReceived: candidate.bytesReceived,
            sequenceGaps: candidate.sequenceGaps,
            resumedSession: candidate.resumedSession,
            integritySuspect: candidate.integritySuspect,
            opusExists: opusExists,
            opusLength: opusLength,
            devicePayloadBytes: manifest.payloadBytes,
            // This drain is the `_takeStartInProgress` holder itself; only a
            // real take can block it here.
            currentlyRecording: recording || recordingPaused,
            realtimeActive: realtimeState.active,
            fileIdWasPreExisting: candidate.fileIdWasPreExisting,
            identityUnproven: candidate.identityUnproven,
            localCopyOwned: _autoDeleteLocalCopyOwned(candidate.exactPath),
          );
          // hold/drop: leave the candidate untouched. A successful `01`
          // retires it; a failed `01` lets the normal flush re-decide.
          if (RecorderController._deletePolicy.decide(facts) !=
              DeleteDecision.delete) {
            break;
          }
          final probeVerdict = await _probeOpusSamples(
            candidate.exactPath,
            fileId: id,
            force: candidate.forceProbe,
          );
          if (aborted() || timedOut()) break;
          if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
          if (probeVerdict != OpusSampleVerdict.ok) {
            _pendingDeviceDeletes.remove(id);
            changed = true;
            _recordDeviceDeleteStatus(
              fileId: id,
              stage: DeviceDeleteStage.kept,
              reason: DeviceDeleteReason.localIncomplete,
              localCopyConfirmed: false,
              deviceId: candidate.deviceId,
              facts: facts,
              finalizedAtElapsed: candidate.finalizedAtElapsed,
              takeToken: candidate.takeToken,
              exactPath: candidate.exactPath,
            );
            stderr.writeln(
              '[MicMode] keep device file $id: opus sample probe '
              '${probeVerdict.name}',
            );
            continue;
          }
          // The probe verified this exact file. Fingerprint it now; the wire
          // guard re-checks the fingerprint right before the write.
          final verifiedCopy = LocalFileFingerprint.capture(
            candidate.exactPath,
            expectedLength: candidate.bytesReceived,
          );
          if (verifiedCopy == null) {
            _keepDeviceFileWithoutVerifiedCopy(
              candidate,
              facts: facts,
              why:
                  'the local copy could not be identified after the probe '
                  '(expected ${candidate.bytesReceived} B)',
            );
            continue;
          }
          final permit = _AutoDeletePermit(
            candidate: candidate,
            deviceId: _currentOwnershipId,
            connectionEpoch: _connectionEpoch,
            manifestBytes: manifest.payloadBytes,
            manifestGeneration: manifest.generation,
            localCopy: verifiedCopy,
          );

          _deviceDeleteConfirmationDepth++;
          try {
            await _waitDeleteAckQuietWindow();
            if (aborted() || timedOut()) break;
            if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
            final write = await _deleteDeviceFileLocked(
              id,
              allowDuringTakeStart: true,
              autoDeletePermit: permit,
            );
            if (write == null) {
              final refused = permit.rejection;
              if (refused != null) {
                // The wire guard refused the write. A refusal that settles
                // this candidate is its verdict and the drain moves on; a
                // changed link or a live take ends the drain.
                final settled = _settleRejectedAutoDelete(
                  permit,
                  facts: facts,
                );
                if (settled) continue;
                break;
              }
              // A replaced candidate (discarded/reused while queued) must not
              // inherit this write's pending status: keep draining the rest.
              if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.pending,
                reason: DeviceDeleteReason.disconnected,
                localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              break;
            }
            final ack = await write.ack;
            if (aborted()) break;
            if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
            // Refused/aborted: no delete was applied; keep the intent.
            if (ack.status == _DeleteAckStatus.rejected) {
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.kept,
                reason: DeviceDeleteReason.ackRejected,
                localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              break;
            }
            if (ack.status == _DeleteAckStatus.aborted) {
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.unknown,
                reason: DeviceDeleteReason.disconnected,
                localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              break;
            }
            // A completed write (even with a lost ACK) is not a deletion. It
            // survives this take and is confirmed by a later pass.
            candidate.deleteWritten = true;
            candidate.writeCompletedElapsed = write.writeCompletedElapsed;
            candidate.emptyListConfirmations = 0;
            changed = true;
            _recordDeviceDeleteStatus(
              fileId: id,
              stage: DeviceDeleteStage.unknown,
              reason: DeviceDeleteReason.awaitingConfirmation,
              localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
              deviceId: candidate.deviceId,
              facts: facts,
              finalizedAtElapsed: candidate.finalizedAtElapsed,
              takeToken: candidate.takeToken,
              exactPath: candidate.exactPath,
            );
            if (timedOut()) break;
            final evidence = await _boundedPreStartConfirmation(
              candidate,
              timedOut: timedOut,
              aborted: aborted,
            );
            if (_disposed) break;
            if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
            if (evidence == _AutoDeleteEvidence.confirmed) {
              _pendingDeviceDeletes.remove(id);
              files.removeWhere((f) => f.fileId == id);
              selectedFileIds.remove(id);
              changed = true;
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.deleted,
                reason: DeviceDeleteReason.confirmed,
                localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              stderr.writeln('[MicMode] deleted device file $id before start');
            } else if (evidence == _AutoDeleteEvidence.contradicted) {
              // The device lists a different file under this id than the one
              // the write was authorised for. The intent is revoked here too:
              // leaving `deleteWritten` set would only retry the write later.
              _revokeContradictedAutoDelete(candidate, facts: facts);
            } else {
              // Anything else: `deleteWritten` stays set, so the candidate
              // crosses the new take and a later pass re-confirms or re-writes.
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: evidence == _AutoDeleteEvidence.present
                    ? DeviceDeleteStage.kept
                    : DeviceDeleteStage.unknown,
                reason: switch (evidence) {
                  _AutoDeleteEvidence.present =>
                    DeviceDeleteReason.stillPresent,
                  _AutoDeleteEvidence.retryList =>
                    DeviceDeleteReason.awaitingConfirmation,
                  _AutoDeleteEvidence.unusable =>
                    DeviceDeleteReason.listTimeout,
                  _AutoDeleteEvidence.confirmed => DeviceDeleteReason.confirmed,
                  _AutoDeleteEvidence.contradicted =>
                    DeviceDeleteReason.manifestMismatch,
                },
                localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
            }
          } finally {
            if (_deviceDeleteConfirmationDepth > 0) {
              _deviceDeleteConfirmationDepth--;
            }
            if (_deviceDeleteConfirmationDepth == 0) {
              _deviceDeleteAckWaiter = null;
              _deviceDeleteAckArmedElapsed = null;
            }
          }
        }
      } finally {
        if (changed) await _persistSettings();
      }
    });
    if (aborted()) return;
    if (_pendingDeviceDeletes.isEmpty) {
      _deviceDeleteRetryAttempts = 0;
      _deviceDeleteRetryTimer?.cancel();
      _deviceDeleteRetryTimer = null;
    }
  }

  /// Candidates this drain may write: unwritten, current recorder, still
  /// pending. A candidate whose `1A/10` already went out needs confirmation,
  /// not a second write, and is left to the normal flush.
  List<_DeleteCandidate> _drainableDeleteCandidates() => _pendingDeviceDeletes
      .values
      .where(
        (c) =>
            _ownershipMatchesCurrent(c.deviceId) &&
            !c.deleteWritten &&
            _candidateIdentityStillValid(c),
      )
      .toList(growable: false);

  /// One non-publishing inventory generation for the pre-start drain, bounded
  /// by the caller's remaining budget.
  Future<void> _requestPreStartInventory({
    required Duration startedAt,
    required Duration budget,
    required bool Function() aborted,
  }) async {
    bool timedOut() => _deleteClock.elapsed - startedAt >= budget;
    bool evidenceMissing(List<_DeleteCandidate> pending) => pending.any(
      (c) =>
          _verifiedManifestFor(c.fileId, notBefore: c.finalizedAtElapsed) ==
          null,
    );
    // An in-flight generation might already be the fresh one; wait for it
    // within the budget instead of starting behind it (a non-coalescing start
    // would otherwise wait for that run's full timeout).
    final active = _activeFileListRun;
    if (active != null && !active.done) {
      while (!active.done && !timedOut() && !aborted()) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      if (!active.done || aborted() || timedOut()) return;
      // That generation may already be the fresh manifest we needed.
      if (!evidenceMissing(_drainableDeleteCandidates())) {
        return;
      }
    }
    final run = await _beginFileListRun(
      // The `deleteConfirm` prefix keeps this generation non-publishing: it
      // must never rewrite `files` or re-arm the delete ladder by itself.
      'deleteConfirmPreStart',
      coalesce: false,
      bypassBusyGuard: true,
    );
    if (run == null) return;
    while (!run.done && !timedOut() && !aborted()) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    if (!run.done) {
      // Abort our own generation so a later non-coalescing list does not wait
      // for its full page/run timeout. It never publishes, so `files` is safe.
      _finishFileListRun(run, _FileListResult.timeout, suspect: true);
    }
  }

  /// [_confirmAutoDeleteWithList] bounded by the pre-start drain budget.
  ///
  /// Abandoning the wait never discards the write: the caller keeps
  /// `deleteWritten` and the post-take flush confirms or rewrites it.
  Future<_AutoDeleteEvidence> _boundedPreStartConfirmation(
    _DeleteCandidate candidate, {
    required bool Function() timedOut,
    required bool Function() aborted,
  }) async {
    _AutoDeleteEvidence? evidence;
    var done = false;
    var failed = false;
    unawaited(
      _confirmAutoDeleteWithList(candidate).then(
        (value) {
          evidence = value;
          done = true;
        },
        onError: (Object _) {
          failed = true;
          done = true;
        },
      ),
    );
    while (!done && !timedOut() && !aborted()) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    if (!done) {
      // Abort our own confirmation generation so it does not delay the next
      // list request; the candidate keeps `deleteWritten`.
      final run = _activeFileListRun;
      if (run != null && run.origin == 'deleteConfirmAuto' && !run.done) {
        _finishFileListRun(run, _FileListResult.timeout, suspect: true);
      }
      return _AutoDeleteEvidence.unusable;
    }
    if (failed || evidence == null) return _AutoDeleteEvidence.unusable;
    return evidence!;
  }

  /// Retires delete intents whose `1A/10` never went out, after `01` succeeded.
  ///
  /// The device may reuse a file id for the new take; an unwritten candidate
  /// carries no proof that the id still names the previous (finished) file, so
  /// replaying it later could delete audio the App did not record. The device
  /// file is kept and no local copy is touched (fail closed).
  void _retireUnwrittenDeleteCandidatesForNewTake() {
    final retired = <_DeleteCandidate>[];
    _pendingDeviceDeletes.removeWhere((id, candidate) {
      if (candidate.deleteWritten) return false;
      retired.add(candidate);
      return true;
    });
    if (retired.isEmpty) return;
    for (final candidate in retired) {
      _recordDeviceDeleteStatus(
        fileId: candidate.fileId,
        stage: DeviceDeleteStage.kept,
        reason: DeviceDeleteReason.supersededByNewTake,
        localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
        deviceId: candidate.deviceId,
      );
    }
    stderr.writeln(
      '[MicMode] retire ${retired.length} unwritten delete candidate(s) after '
      'start: ${retired.map((candidate) => candidate.fileId).join(",")}',
    );
    if (_pendingDeviceDeletes.isEmpty) {
      _deviceDeleteRetryAttempts = 0;
      _deviceDeleteRetryTimer?.cancel();
      _deviceDeleteRetryTimer = null;
    }
    unawaited(_persistSettings());
  }

  /// Drops a candidate whose file id a take reported while a start owns the
  /// drain window.
  ///
  /// The device reopening/reporting the same id means the file is live (or the
  /// id was reused). A pending delete for it — written or not — would target
  /// audio this App did not finish, so the intent is dropped fail closed.
  void _discardDeleteCandidateReusedByTake(int? fileId) {
    if (!_takeStartInProgress || fileId == null || fileId <= 0) return;
    final candidate = _pendingDeviceDeletes.remove(fileId);
    if (candidate == null) return;
    _recordDeviceDeleteStatus(
      fileId: fileId,
      stage: DeviceDeleteStage.kept,
      reason: DeviceDeleteReason.fileIdReused,
      localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
      deviceId: candidate.deviceId,
    );
    stderr.writeln(
      '[MicMode] keep device file $fileId: a take reported it during the '
      'pre-start drain',
    );
    unawaited(_persistSettings());
  }

  /// Drops every device-delete intent for [fileId] after its id was reused.
  ///
  /// Both structures are fail-closed inputs: a candidate may already carry a
  /// written `1A/10` intent, and a claim may be waiting for a background pull.
  /// Neither can prove it still names the bytes the App recorded once the
  /// stream reports the id for a new take, so both are retired and the device
  /// file is kept.
  void _retireDeleteStateForReusedFile(int fileId) {
    final candidate = _pendingDeviceDeletes.remove(fileId);
    final claim = _offlineDeleteClaims.remove(fileId);
    final existing = _deviceDeleteStatuses[fileId];
    if (candidate == null && claim == null && existing == null) return;
    _recordDeviceDeleteStatus(
      fileId: fileId,
      stage: DeviceDeleteStage.kept,
      reason: DeviceDeleteReason.fileIdReused,
      localCopyConfirmed: candidate == null
          ? false
          : _candidateLocalCopyConfirmed(candidate),
      deviceId: candidate?.deviceId ?? claim?.deviceId ?? existing?.deviceId,
    );
    if (candidate != null || claim != null) {
      stderr.writeln(
        '[MicMode] keep device file $fileId: the stream reported the id for a '
        'new take',
      );
      if (_pendingDeviceDeletes.isEmpty) {
        _deviceDeleteRetryAttempts = 0;
        _deviceDeleteRetryTimer?.cancel();
        _deviceDeleteRetryTimer = null;
      }
      unawaited(_persistSettings());
    }
  }

  /// Drops catalogue rows that still present a reused id's old derived bytes.
  ///
  /// The stream has just moved (or is about to move) every same-id export of
  /// the previous take into `exports/.quarantine`, but a `.wav` row that won
  /// the old catalogue order would still name a file the new take does not own
  /// and could point playback at it. This is pure catalogue bookkeeping, so it
  /// runs on both fresh-open edges regardless of whether the reuse was proven:
  /// losing a row never loses audio. The canonical `<id>.opus` row is the new
  /// take's own file and is always kept. Delete state, transcripts, aliases and
  /// playback are deliberately untouched here (they stay on the proven path).
  void _invalidateReusedFilePresentation(int fileId) {
    final canonical = '$fileId.opus';
    final remaining = <String>[
      for (final path in exportedPaths)
        if (!(ExportCatalog.fileIdFromPath(path) == fileId &&
            p.basename(path) != canonical))
          path,
    ];
    if (remaining.length == exportedPaths.length) return;
    _replaceExportedPaths(remaining);
  }

  /// Lets the auto-delete pass that the previous take's final already
  /// scheduled decide before a queued start resets the previous take token.
  ///
  /// The queue waits for that already-armed pass so a deletion the finished
  /// take scheduled is not cancelled by a start. Candidates that pass could
  /// not finish are then handled by the pre-start drain (bounded) and, only
  /// after `0x18/82 01`, retired or kept by
  /// [_retireUnwrittenDeleteCandidatesForNewTake].
  Future<void> _awaitDueDeviceDeleteFlush() async {
    if (!autoDeleteDeviceRecordings || _pendingDeviceDeletes.isEmpty) return;
    final deadline = DateTime.now().add(
      deviceDeleteFlushDelay + const Duration(seconds: 2),
    );
    while (!_disposed &&
        DateTime.now().isBefore(deadline) &&
        (_deviceDeleteFlushTimer != null || _deviceDeleteFlushRunning)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// Drops the previous take token but keeps its finalize-tail claims.
  ///
  /// Pending delete candidates are deliberately **not** dropped here. The
  /// pre-start drain may already have sent `1A/10` for one of them, and that
  /// deletion still has to be confirmed. Unwritten candidates are retired only
  /// once `0x18/82 01` actually succeeded
  /// ([_retireUnwrittenDeleteCandidatesForNewTake]); a failed start keeps them
  /// so the normal flush can still finish the previous take's delete.
  ///
  /// Finalize-tail claims are kept as well: a quick stop→start used to
  /// retire every claim here while its `1A0A done` confirmation was still in
  /// flight, so "delete when done" silently skipped the file. A claim is not
  /// inherited take state — it pins the recorder id, take token, exact path
  /// and manifest bytes, and the completion path re-verifies each of them.
  /// The fail-closed exits are unchanged: a new take reusing the file id
  /// retires the claim ([_retireDeleteStateForReusedFile]), another recorder
  /// drops it ([_beginDeviceActionScope]), and a manifest that changed after
  /// final can never satisfy it.
  Future<void> _resetDeviceDeleteSession() async {
    // The previous take retires here (including a failed/cancelled `01`); its
    // pre-start ids must survive into the next arm/ledger.
    _rememberRetiredPreStartIds(_takeToken, take: _appTake);
    _appTake = null;
    // `currentTransportDuration` belongs to the file the *previous* take was
    // streaming. A stale list page can write it again after that take's
    // status 0 (the `status0` inventory may still name the old current
    // transport), so clearing the file id alone is not enough. The store
    // merges durations by max, so one inherited value would otherwise shadow
    // the new take's real duration and veto its explicit resume. The identity
    // file id and binding time are part of the same observation and go with
    // it; the epoch advances only once `01` actually succeeded.
    _clearTransportObservation();
    // An App start is an explicit take boundary: no previous cold arm may
    // survive it.
    _disarmColdKick();
    // A new take neither inherits the previous take's stream identity nor a
    // pending resume hint. The new token is minted once `01` succeeded.
    _takeToken = null;
    _clearAttemptBackgroundSink();
    _resumeHint = null;
    // Finalize-tail claims survive the token reset: they still name the
    // previous take's file through their own pinned identity (device, token,
    // exact path, manifest bytes), and only the completion path — never a new
    // take — may turn one into a delete candidate. See the method docs.
  }

  /// Re-arm the auto-delete flush from an external transition that may have
  /// unblocked a held candidate (idle status, completed inventory, reconnect,
  /// manual retry). A held candidate's own retry ladder may already be
  /// exhausted, so these transitions must reset it — otherwise the candidate
  /// is parked forever with no timer.
  void _reschedulePendingDeviceDeletes() {
    if (_disposed ||
        !autoDeleteDeviceRecordings ||
        _pendingDeviceDeletes.isEmpty ||
        !connected ||
        !_ble.isConnected ||
        recording ||
        recordingPaused ||
        // The pre-start drain owns the candidates for this window; a timer
        // here would race its own fresh-manifest decision.
        _takeStartInProgress ||
        _startRecordInFlight ||
        _startAckGate != null) {
      return;
    }
    _scheduleDeviceDeleteFlush();
  }

  /// Drops claims whose local `.opus` already grew past the pinned manifest.
  ///
  /// Such a copy is corruption, not a finalize tail. The claim-only path
  /// refuses to pull it; a normal auto-transfer pass may still replace it with
  /// the exact device file as an ordinary missing export, but this method
  /// removes the delete intent first so the repaired copy cannot be deleted
  /// under the stale claim.
  void _dropCorruptOfflineDeleteClaims() {
    if (_offlineDeleteClaims.isEmpty) return;
    for (final claim in _offlineDeleteClaims.values.toList()) {
      final id = claim.fileId;
      if (!identical(_offlineDeleteClaims[id], claim)) continue;
      var opusLength = -1;
      try {
        final file = File(claim.opusPath);
        if (file.existsSync()) opusLength = file.lengthSync();
      } catch (_) {}
      if (opusLength <= claim.manifestBytes) continue;
      _offlineDeleteClaims.remove(id);
      _recordDeviceDeleteStatus(
        fileId: id,
        stage: DeviceDeleteStage.kept,
        reason: DeviceDeleteReason.localIncomplete,
        localCopyConfirmed: false,
        deviceId: claim.deviceId,
      );
      stderr.writeln(
        '[MicMode] keep device file $id: local copy longer than manifest '
        '($opusLength > ${claim.manifestBytes}); drop claim',
      );
    }
  }

  /// Device entries a pending finalize-tail claim may still pull.
  ///
  /// Used only for the claim-only pass (automatic transfer off). The list is
  /// restricted to ids that still have a claim whose manifest bytes did not
  /// change since final: a changed file may contain a later device-key take,
  /// so it must never be downloaded (nor deleted) under the old claim. Such a
  /// claim is dropped with the same rule `_completeOfflineDeleteClaims` uses.
  /// An id already backed by a complete local export needs no pull; the
  /// `finally` of the pass turns it into a delete candidate.
  List<OfflineFileEntry> _offlineDeleteClaimTargets(Set<int> completeIds) {
    final targets = <OfflineFileEntry>[];
    for (final claim in _offlineDeleteClaims.values.toList()) {
      final id = claim.fileId;
      if (!identical(_offlineDeleteClaims[id], claim)) continue;
      // A claim is bound to the recorder that produced it. Another device can
      // report the same (second-resolution) fileId and byte count; pulling it
      // here would overwrite the App take's local copy and then delete an
      // unrelated recording. Drop the intent instead of following it.
      if (!_ownershipMatchesCurrent(claim.deviceId)) {
        _offlineDeleteClaims.remove(id);
        stderr.writeln(
          '[MicMode] keep device file $id: claim belongs to another device '
          '(${claim.deviceId ?? "-"})',
        );
        continue;
      }
      OfflineFileEntry? entry;
      for (final file in files) {
        if (file.fileId == id) {
          entry = file;
          break;
        }
      }
      // The inventory has not (re)listed this id yet. Keep the claim and wait
      // for the next completed list; pulling without a fresh manifest cannot
      // prove the local copy byte-exact.
      if (entry == null) continue;
      final manifestBytes = entry.payloadBytes;
      if (manifestBytes <= 0) continue;
      if (manifestBytes != claim.manifestBytes) {
        _offlineDeleteClaims.remove(id);
        _recordDeviceDeleteStatus(
          fileId: id,
          stage: DeviceDeleteStage.kept,
          reason: DeviceDeleteReason.manifestStale,
          localCopyConfirmed: true,
          deviceId: claim.deviceId,
        );
        stderr.writeln(
          '[MicMode] keep device file $id: manifest changed after final '
          '(${claim.manifestBytes} -> $manifestBytes)',
        );
        continue;
      }
      var opusLength = -1;
      try {
        final file = File(claim.opusPath);
        if (file.existsSync()) opusLength = file.lengthSync();
      } catch (_) {}
      if (opusLength > manifestBytes) {
        // A local mirror longer than the manifest is corruption, not a
        // finalize tail; the post-pull verification would refuse it anyway.
        // This path never "repairs" it into a deletion, and a normal transfer
        // drops the claim before re-downloading the file as a missing export.
        _offlineDeleteClaims.remove(id);
        _recordDeviceDeleteStatus(
          fileId: id,
          stage: DeviceDeleteStage.kept,
          reason: DeviceDeleteReason.localIncomplete,
          localCopyConfirmed: false,
          deviceId: claim.deviceId,
        );
        stderr.writeln(
          '[MicMode] keep device file $id: local copy longer than manifest '
          '($opusLength > $manifestBytes)',
        );
        continue;
      }
      if (completeIds.contains(id)) continue;
      targets.add(entry);
    }
    return targets;
  }

  /// Turns a finalize-tail claim into a delete candidate once the background
  /// transfer produced a byte-exact local `.opus`.
  ///
  /// Only called from `_autoTransferMissingFiles`'s `finally`, after the pull
  /// has released the BLE transport. `completeIds` contains the files that
  /// this pass finished with a locally readable export (pull plus WAV
  /// conversion or its playable `.opus` fallback), so a failed or vanished
  /// pull can never be mistaken for a complete local copy. An incomplete
  /// claim stays for a later pass; a claim whose local copy grew past the
  /// manifest — or whose exact copy vanished outright — can never become true
  /// and is dropped to keep the device file.
  Future<void> _completeOfflineDeleteClaims(Set<int> completeIds) async {
    if (_offlineDeleteClaims.isEmpty) return;
    if (_disposed || _autoTransferYieldRequested) return;
    if (!autoDeleteDeviceRecordings) {
      _offlineDeleteClaims.clear();
      return;
    }
    for (final claim in _offlineDeleteClaims.values.toList()) {
      final id = claim.fileId;
      if (!identical(_offlineDeleteClaims[id], claim)) continue;
      if (!_ownershipMatchesCurrent(claim.deviceId)) {
        // The same fileId/byte count on another recorder is a different take.
        // Never turn this claim into a delete candidate there.
        _offlineDeleteClaims.remove(id);
        stderr.writeln(
          '[MicMode] keep device file $id: claim belongs to another device '
          '(${claim.deviceId ?? "-"})',
        );
        continue;
      }
      if (!completeIds.contains(id)) continue;
      OfflineFileEntry? entry;
      for (final file in files) {
        if (file.fileId == id) {
          entry = file;
          break;
        }
      }
      if (entry == null) continue;
      final manifestBytes = entry.payloadBytes;
      if (manifestBytes <= 0) continue;
      if (manifestBytes != claim.manifestBytes) {
        // The file changed after the App stop (for example a later device-key
        // take resumed it). The pull would fetch someone else's audio too, so
        // this claim can never justify deleting the file.
        _offlineDeleteClaims.remove(id);
        _recordDeviceDeleteStatus(
          fileId: id,
          stage: DeviceDeleteStage.kept,
          reason: DeviceDeleteReason.manifestStale,
          localCopyConfirmed: true,
          deviceId: claim.deviceId,
        );
        stderr.writeln(
          '[MicMode] keep device file $id: manifest changed after final '
          '(${claim.manifestBytes} -> $manifestBytes)',
        );
        continue;
      }
      var opusExists = false;
      var opusLength = -1;
      try {
        final file = File(claim.opusPath);
        opusExists = file.existsSync();
        if (opusExists) opusLength = file.lengthSync();
      } catch (_) {}
      if (!opusExists) {
        // The claim's exact local copy is gone (deleted locally, quarantined
        // by a same-id reuse, or consumed by a conversion that registered a
        // different path). The claim can never prove byte-exactness again,
        // and left parked it would re-arm claim-only pulls forever. Retire
        // the intent — the device file stays and whatever local copy this
        // pass produced is untouched (fail closed).
        _offlineDeleteClaims.remove(id);
        _recordDeviceDeleteStatus(
          fileId: id,
          stage: DeviceDeleteStage.kept,
          reason: DeviceDeleteReason.localIncomplete,
          localCopyConfirmed: false,
          deviceId: claim.deviceId,
        );
        stderr.writeln(
          '[MicMode] keep device file $id: local copy missing after '
          'completion; retire claim',
        );
        continue;
      }
      if (opusLength > manifestBytes) {
        _offlineDeleteClaims.remove(id);
        _recordDeviceDeleteStatus(
          fileId: id,
          stage: DeviceDeleteStage.kept,
          reason: DeviceDeleteReason.localIncomplete,
          localCopyConfirmed: false,
          deviceId: claim.deviceId,
        );
        stderr.writeln(
          '[MicMode] keep device file $id: local copy longer than manifest '
          '($opusLength > $manifestBytes)',
        );
        continue;
      }
      if (opusLength != manifestBytes) continue;
      // `completeIds` says this pass registered a usable export; re-check the
      // exact completeness the delete policy relies on rather than trusting a
      // stale path left over from the realtime mirror.
      //
      // The catalogue exposes one path per id and prefers `.wav`, so a derived
      // WAV whose finalize tail lost a frame used to hide a byte-exact
      // `<id>.opus` forever (and re-armed the pull on every pass). Resolve
      // every candidate the claim/catalogue can name and accept the first
      // exact one. Deletion additionally requires a byte-exact `.opus` and the
      // claim's own path: a WAV duration is not payload evidence, and the
      // journal gate compares `identity.exactPath` with the candidate path.
      final resolved = await _resolveCompleteOfflineCopy(
        entry,
        claim: claim,
        requireExactOpus: true,
      );
      if (resolved == null) continue;
      if (!p.equals(p.absolute(resolved), p.absolute(claim.exactPath))) {
        // A different local file proved the bytes, but the delete candidate
        // (and the journal) is bound to `exactPath`. Never retarget it to a
        // path the take did not produce; retire the claim and keep the device
        // file, which is the fail-closed outcome.
        _offlineDeleteClaims.remove(id);
        _recordDeviceDeleteStatus(
          fileId: id,
          stage: DeviceDeleteStage.kept,
          reason: DeviceDeleteReason.localIncomplete,
          localCopyConfirmed: false,
          deviceId: claim.deviceId,
        );
        stderr.writeln(
          '[MicMode] keep device file $id: exact copy '
          '${p.basename(resolved)} is not the claimed path; retire claim',
        );
        continue;
      }
      var resolvedLength = -1;
      try {
        resolvedLength = File(resolved).lengthSync();
      } catch (_) {}
      if (resolvedLength != manifestBytes) continue;
      // The length is byte-exact, but an equal-length corrupted copy (for
      // example ciphertext decoded as Opus) would still authorize `1A/10`.
      // Probe a bounded sample (first/middle/last frame) and fail closed: the
      // claim stays so a repaired or re-pulled file is retried once its
      // length/mtime key changes.
      final verdict = await _probeOpusSamples(resolved, fileId: id);
      if (verdict != OpusSampleVerdict.ok) {
        _recordDeviceDeleteStatus(
          fileId: id,
          stage: DeviceDeleteStage.kept,
          reason: DeviceDeleteReason.localIncomplete,
          localCopyConfirmed: false,
          deviceId: claim.deviceId,
        );
        stderr.writeln(
          '[MicMode] keep device file $id: opus sample probe '
          '${verdict.name}',
        );
        continue;
      }
      if (_disposed) return;
      if (!autoDeleteDeviceRecordings) {
        _offlineDeleteClaims.clear();
        break;
      }
      if (!_ownershipMatchesCurrent(claim.deviceId)) {
        _offlineDeleteClaims.remove(id);
        stderr.writeln(
          '[MicMode] keep device file $id: device changed during completion',
        );
        continue;
      }
      if (!identical(_offlineDeleteClaims[id], claim)) continue;
      _offlineDeleteClaims.remove(id);
      stderr.writeln(
        '[MicMode] offline completion verified $id '
        '($resolvedLength bytes); queue delete',
      );
      // The claim carries the original take token and exact path; never
      // substitute the *current* `_takeToken` (a later take with the same id
      // would inherit the delete intent).
      final take =
          _AppTake(
              startedAt: _now(),
              preStartIds: const <int>{},
              token: claim.takeToken,
            )
            ..fileId = id
            ..appStopRequested = true;
      _queueDeviceDeleteCandidate(
        fileId: id,
        opusPath: claim.exactPath,
        bytesReceived: resolvedLength,
        sequenceGaps: 0,
        resumedSession: false,
        integritySuspect: false,
        identityUnproven: false,
        appTake: take,
      );
    }
  }
}
