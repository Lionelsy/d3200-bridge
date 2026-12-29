part of '../recorder_controller.dart';

extension _RecorderControllerDeviceDeleteFlush on RecorderController {
  /// Deletes device-side files left by live microphone sessions. Runs after the
  /// realtime stream finalizes, or on the next connection if the device was
  /// already gone. The Mac-local export is intentionally kept.
  Future<void> _flushPendingDeviceDeletes() async {
    if (!autoDeleteDeviceRecordings ||
        _pendingDeviceDeletes.isEmpty ||
        !_ble.isConnected) {
      return;
    }
    if (_deviceDeleteFlushRunning) {
      // A candidate enqueued (or unblocked by a list) while the running flush
      // iterates its snapshot must get its own pass; the running flush cannot
      // see it. The running flush re-schedules exactly once when it ends.
      _deviceDeleteDirty = true;
      return;
    }
    _deviceDeleteFlushRunning = true;
    final settled = Completer<void>();
    _deviceDeleteFlushSettled = settled;
    try {
      // Serialise with manual deletes: a delete ACK carries no fileId, so two
      // writers must never share the wire. The auto-delete decision/order and
      // retry ladder below are unchanged; this only delays them.
      await _withDeviceDeleteLock(_flushPendingDeviceDeletesLocked);
    } finally {
      _deviceDeleteFlushRunning = false;
      if (identical(_deviceDeleteFlushSettled, settled)) {
        _deviceDeleteFlushSettled = null;
      }
      if (!settled.isCompleted) settled.complete();
      if (_deviceDeleteDirty && !_disposed) {
        _deviceDeleteDirty = false;
        _scheduleDeviceDeleteFlush();
      }
    }
  }

  Future<void> _flushPendingDeviceDeletesLocked() async {
    var retryNeeded = false;
    var changed = false;
    try {
      for (final candidate in _pendingDeviceDeletes.values.toList()) {
        if (_disposed || !autoDeleteDeviceRecordings) break;
        final id = candidate.fileId;
        // A new take may have superseded this candidate while an earlier
        // await was in flight.
        if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
        // File ids are only unique per recorder. A candidate from another
        // device must never send a delete on this link: the same id there may
        // be an unrelated take. Drop it; the local copy stays.
        if (!_ownershipMatchesCurrent(candidate.deviceId)) {
          _pendingDeviceDeletes.remove(id);
          changed = true;
          stderr.writeln(
            '[MicMode] keep device file $id: candidate belongs to another '
            'device (${candidate.deviceId ?? "-"})',
          );
          continue;
        }
        if (!_candidateIdentityStillValid(candidate)) {
          // The journal must still name this exact finalized take/path right
          // before a delete write. A missing journal, another take's token, a
          // changed path or an unpersisted identity retires the candidate.
          _pendingDeviceDeletes.remove(id);
          changed = true;
          _recordDeviceDeleteStatus(
            fileId: id,
            stage: DeviceDeleteStage.kept,
            reason: DeviceDeleteReason.fileIdReused,
            localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
            deviceId: candidate.deviceId,
          );
          stderr.writeln(
            '[MicMode] keep device file $id: take identity no longer matches '
            'the journal',
          );
          continue;
        }
        // Re-measure everything right before deciding: the candidate only
        // stores verified facts, never a promise that they still hold.
        var opusExists = false;
        var opusLength = -1;
        try {
          final file = File(candidate.opusPath);
          opusExists = file.existsSync();
          if (opusExists) opusLength = file.lengthSync();
        } catch (_) {}
        // The device manifest comes from the one verified source every
        // automatic delete shares. `files` is display state — a generation-less
        // `1A/0E` page rewrites it at any time — and is never consulted.
        final manifest = _verifiedManifestFor(
          id,
          notBefore: candidate.finalizedAtElapsed,
        );
        final facts = DeviceDeleteFacts(
          autoDeleteEnabled: autoDeleteDeviceRecordings,
          // A candidate only exists for an App-started, App-stopped take, so
          // the ownership gates are facts of the candidate itself.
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
          devicePayloadBytes: manifest?.payloadBytes,
          // A start's drain window is as blocking as a live take: no delete
          // may be *decided* while the new take's `01` is about to go out.
          currentlyRecording:
              recording ||
              recordingPaused ||
              _takeStartInProgress ||
              _startRecordInFlight ||
              _startAckGate != null,
          realtimeActive: realtimeState.active,
          fileIdWasPreExisting: candidate.fileIdWasPreExisting,
          identityUnproven: candidate.identityUnproven,
          localCopyOwned: _autoDeleteLocalCopyOwned(candidate.exactPath),
        );
        // A delete write already went out, but the device has not proven the
        // deletion. Settle it with one fresh non-publishing inventory
        // generation instead: a non-empty list omitting the id (or two empty
        // lists) confirms the deletion; a still-listed id is either the very
        // same file (its write state is reset for a retry) or a different file
        // under the reused id (the intent is revoked); a missing write
        // completion timestamp retires the candidate fail-closed without ever
        // claiming a deletion. Local completeness is re-verified before the
        // candidate is marked confirmed. Whatever `files` still shows is not
        // consulted: it may be a stale row from before the write.
        if (candidate.deleteWritten &&
            !facts.currentlyRecording &&
            !facts.realtimeActive) {
          if (candidate.writeCompletedElapsed == null) {
            _pendingDeviceDeletes.remove(id);
            changed = true;
            _recordDeviceDeleteStatus(
              fileId: id,
              stage: DeviceDeleteStage.kept,
              reason: DeviceDeleteReason.listTimeout,
              localCopyConfirmed: _factsLocalCopyConfirmed(facts),
              deviceId: candidate.deviceId,
              facts: facts,
              finalizedAtElapsed: candidate.finalizedAtElapsed,
              takeToken: candidate.takeToken,
              exactPath: candidate.exactPath,
            );
            stderr.writeln(
              '[MicMode] retire device file $id: written delete has no '
              'write completion timestamp',
            );
            continue;
          }
          final evidence = await _confirmAutoDeleteWithList(candidate);
          if (_disposed) break;
          if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
          final busyNow =
              recording ||
              recordingPaused ||
              _takeStartInProgress ||
              _startRecordInFlight ||
              _startAckGate != null ||
              realtimeState.active;
          if (busyNow) {
            retryNeeded = true;
            _recordDeviceDeleteStatus(
              fileId: id,
              stage: DeviceDeleteStage.pending,
              reason: DeviceDeleteReason.deviceBusy,
              localCopyConfirmed: _factsLocalCopyConfirmed(facts),
              deviceId: candidate.deviceId,
              facts: facts,
              finalizedAtElapsed: candidate.finalizedAtElapsed,
              takeToken: candidate.takeToken,
              exactPath: candidate.exactPath,
            );
            continue;
          }
          if (!_candidateIdentityStillValid(candidate)) {
            _pendingDeviceDeletes.remove(id);
            changed = true;
            _recordDeviceDeleteStatus(
              fileId: id,
              stage: DeviceDeleteStage.kept,
              reason: DeviceDeleteReason.fileIdReused,
              localCopyConfirmed: _factsLocalCopyConfirmed(facts),
              deviceId: candidate.deviceId,
              facts: facts,
              finalizedAtElapsed: candidate.finalizedAtElapsed,
              takeToken: candidate.takeToken,
              exactPath: candidate.exactPath,
            );
            continue;
          }
          switch (evidence) {
            case _AutoDeleteEvidence.confirmed:
              var localComplete = _factsLocalCopyConfirmed(facts);
              if (localComplete) {
                try {
                  final file = File(candidate.opusPath);
                  localComplete =
                      file.existsSync() &&
                      file.lengthSync() == candidate.bytesReceived;
                } catch (_) {
                  localComplete = false;
                }
              }
              _pendingDeviceDeletes.remove(id);
              changed = true;
              if (localComplete) {
                files.removeWhere((f) => f.fileId == id);
                selectedFileIds.remove(id);
                _recordDeviceDeleteStatus(
                  fileId: id,
                  stage: DeviceDeleteStage.deleted,
                  reason: DeviceDeleteReason.confirmed,
                  localCopyConfirmed: true,
                  deviceId: candidate.deviceId,
                  facts: facts,
                  finalizedAtElapsed: candidate.finalizedAtElapsed,
                  takeToken: candidate.takeToken,
                  exactPath: candidate.exactPath,
                );
                stderr.writeln('[MicMode] deleted device file $id (written)');
                _setStatus(M.deviceRecordingDeleted);
                notifyListeners();
              } else {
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
                  '[MicMode] keep device file $id: local copy incomplete '
                  'after written-delete confirmation',
                );
              }
              break;
            case _AutoDeleteEvidence.present:
              candidate.deleteWritten = false;
              candidate.writeCompletedElapsed = null;
              candidate.emptyListConfirmations = 0;
              retryNeeded = true;
              changed = true;
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.kept,
                reason: DeviceDeleteReason.stillPresent,
                localCopyConfirmed: _factsLocalCopyConfirmed(facts),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              stderr.writeln(
                '[MicMode] device file $id still present (written): reset '
                'write state for retry',
              );
              unawaited(_requestFileList('deleteResync', coalesce: false));
              break;
            case _AutoDeleteEvidence.contradicted:
              _revokeContradictedAutoDelete(candidate, facts: facts);
              break;
            case _AutoDeleteEvidence.retryList:
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.unknown,
                reason: DeviceDeleteReason.awaitingConfirmation,
                localCopyConfirmed: _factsLocalCopyConfirmed(facts),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              _scheduleDeviceDeleteFlush();
              break;
            case _AutoDeleteEvidence.unusable:
              retryNeeded = true;
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.unknown,
                reason: DeviceDeleteReason.listTimeout,
                localCopyConfirmed: _factsLocalCopyConfirmed(facts),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              break;
          }
          continue;
        }
        final decision = RecorderController._deletePolicy.decide(facts);
        if (decision == DeleteDecision.drop) {
          _pendingDeviceDeletes.remove(id);
          changed = true;
          if (RecorderController._deletePolicy.needsOfflineCompletion(facts)) {
            // The live mirror is byte-exact for everything the realtime stream
            // delivered; the device just appended its finalize tail. Fetch the
            // exact file through the background pull path, then decide again
            // with the full local copy as the candidate. This pull is also
            // allowed when automatic transfer is off: it is restricted to the
            // claimed id and exists only to finish the delete.
            _offlineDeleteClaims.putIfAbsent(
              id,
              () => _OfflineDeleteClaim(
                deviceId: candidate.deviceId,
                fileId: id,
                opusPath: candidate.opusPath,
                manifestBytes: facts.devicePayloadBytes!,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              ),
            );
            _recordDeviceDeleteStatus(
              fileId: id,
              stage: DeviceDeleteStage.pending,
              reason: DeviceDeleteReason.awaitingConfirmation,
              localCopyConfirmed: _factsLocalCopyConfirmed(facts),
              deviceId: candidate.deviceId,
              facts: facts,
              finalizedAtElapsed: candidate.finalizedAtElapsed,
              takeToken: candidate.takeToken,
              exactPath: candidate.exactPath,
            );
            stderr.writeln(
              '[MicMode] defer device file $id: pull finalize tail '
              '(local=$opusLength manifest=${facts.devicePayloadBytes})',
            );
            _scheduleAutoTransferMissing();
          } else {
            // Keep the device file; the candidate can never become deletable.
            _recordDeviceDeleteStatus(
              fileId: id,
              stage: DeviceDeleteStage.kept,
              reason: _keptReasonForFacts(facts),
              localCopyConfirmed: _factsLocalCopyConfirmed(facts),
              deviceId: candidate.deviceId,
              facts: facts,
              finalizedAtElapsed: candidate.finalizedAtElapsed,
              takeToken: candidate.takeToken,
              exactPath: candidate.exactPath,
            );
            stderr.writeln('[MicMode] keep device file $id: policy drop');
          }
          continue;
        }
        if (decision == DeleteDecision.hold) {
          retryNeeded = true;
          _recordDeviceDeleteStatus(
            fileId: id,
            stage: DeviceDeleteStage.pending,
            reason: _pendingReasonForFacts(facts),
            localCopyConfirmed: _factsLocalCopyConfirmed(facts),
            deviceId: candidate.deviceId,
            facts: facts,
            finalizedAtElapsed: candidate.finalizedAtElapsed,
            takeToken: candidate.takeToken,
            exactPath: candidate.exactPath,
          );
          stderr.writeln('[MicMode] hold device file $id: retry later');
          // Held for its manifest while the device is idle: ask the device for
          // an inventory generation that can supply it. Nothing here trusts a
          // row `files` may already show.
          if (manifest == null &&
              !facts.currentlyRecording &&
              !facts.realtimeActive) {
            _requestDeleteEvidenceInventory();
          }
          continue;
        }
        // A bounded Opus sample probe gates the destructive write. It runs
        // once per unwritten candidate; a written delete only needs the
        // inventory confirmation below.
        _AutoDeletePermit? permit;
        if (!candidate.deleteWritten) {
          final verdict = await _probeOpusSamples(
            candidate.exactPath,
            fileId: id,
            force: candidate.forceProbe,
          );
          if (_disposed || !autoDeleteDeviceRecordings) break;
          if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
          if (verdict != OpusSampleVerdict.ok) {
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
              '${verdict.name}',
            );
            continue;
          }
          // The probe verified this exact file. Fingerprint it now, while
          // nothing else has run: the wire guard re-checks the fingerprint
          // right before the write, after the ACK quiet window and the queue.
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
          permit = _AutoDeletePermit(
            candidate: candidate,
            deviceId: _currentOwnershipId,
            connectionEpoch: _connectionEpoch,
            manifestBytes: manifest!.payloadBytes,
            manifestGeneration: manifest.generation,
            localCopy: verifiedCopy,
          );
        }
        // The write and its evidence share one manual-delete window: the
        // ACK carries no fileId, so the generic "文件已删除" handler and its
        // follow-up list must stay suppressed until the inventory answers.
        _deviceDeleteConfirmationDepth++;
        try {
          if (!candidate.deleteWritten) {
            // Never arm the next waiter inside the previous write's ACK quiet
            // window (a late ACK is indistinguishable from this one).
            await _waitDeleteAckQuietWindow();
            if (_disposed) break;
            if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
            final write = await _deleteDeviceFileLocked(
              id,
              autoDeletePermit: permit!,
            );
            if (write == null) {
              final refused = permit.rejection;
              if (refused != null) {
                // The wire guard re-checked the permit and refused the write.
                // What that means for the candidate depends on why.
                final settled = _settleRejectedAutoDelete(permit, facts: facts);
                if (!settled) retryNeeded = true;
                continue;
              }
              retryNeeded = true;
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
            if (_disposed) break;
            if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
            if (ack.status == _DeleteAckStatus.rejected) {
              // Explicit refusal: the file stays and this candidate retries.
              retryNeeded = true;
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
              stderr.writeln('[MicMode] delete device file $id rejected');
              continue;
            }
            if (ack.status == _DeleteAckStatus.aborted) {
              // The link went away. Reconnect re-arms the flush; the ladder
              // must not be spent while nothing can be tried.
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
            // A completed write (even with an ACK timeout) is still not a
            // deletion: only the following inventory may confirm it.
            candidate.deleteWritten = true;
            candidate.writeCompletedElapsed = write.writeCompletedElapsed;
            candidate.emptyListConfirmations = 0;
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
          }
          final evidence = await _confirmAutoDeleteWithList(candidate);
          if (_disposed) break;
          if (!identical(_pendingDeviceDeletes[id], candidate)) continue;
          switch (evidence) {
            case _AutoDeleteEvidence.confirmed:
              // The only place an auto delete removes the candidate and row.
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
              stderr.writeln('[MicMode] deleted device file $id');
              _setStatus(M.deviceRecordingDeleted);
              notifyListeners();
              break;
            case _AutoDeleteEvidence.present:
              // The device still lists the file, with the verified bytes:
              // write again on the retry.
              candidate.deleteWritten = false;
              candidate.emptyListConfirmations = 0;
              retryNeeded = true;
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.kept,
                reason: DeviceDeleteReason.stillPresent,
                localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              stderr.writeln(
                '[MicMode] device file $id still present: retry later',
              );
              break;
            case _AutoDeleteEvidence.contradicted:
              _revokeContradictedAutoDelete(candidate, facts: facts);
              break;
            case _AutoDeleteEvidence.retryList:
              // One complete empty inventory is weaker evidence than a
              // non-empty list omitting the id; require a second generation.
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
              _scheduleDeviceDeleteFlush();
              break;
            case _AutoDeleteEvidence.unusable:
              retryNeeded = true;
              _recordDeviceDeleteStatus(
                fileId: id,
                stage: DeviceDeleteStage.unknown,
                reason: DeviceDeleteReason.listTimeout,
                localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
                deviceId: candidate.deviceId,
                facts: facts,
                finalizedAtElapsed: candidate.finalizedAtElapsed,
                takeToken: candidate.takeToken,
                exactPath: candidate.exactPath,
              );
              break;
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
      if (changed) await _persistSettings();
      if (_pendingDeviceDeletes.isEmpty) {
        _deviceDeleteRetryAttempts = 0;
        _deviceDeleteRetryTimer?.cancel();
        _deviceDeleteRetryTimer = null;
      } else if (!_disposed && retryNeeded) {
        _scheduleDeviceDeleteRetry();
      }
    } finally {
      // The caller owns `_deviceDeleteFlushRunning`.
    }
  }

  /// One non-publishing inventory generation after an auto-delete write.
  ///
  /// A non-empty list omitting the id is immediate evidence; an empty list is
  /// only trusted twice (a device that is still committing/rebooting can
  /// return an empty page that proves nothing). Returns [_AutoDeleteEvidence]
  /// so the caller never treats "not yet provable" as a deletion.
  ///
  /// The generation must belong to the recorder and link the write went out
  /// on, like every other manifest an automatic delete relies on.
  Future<_AutoDeleteEvidence> _confirmAutoDeleteWithList(
    _DeleteCandidate candidate,
  ) async {
    final wroteAt = candidate.writeCompletedElapsed;
    if (wroteAt == null) return _AutoDeleteEvidence.unusable;
    final snapshot = await _startFileListRun(
      'deleteConfirmAuto',
      coalesce: false,
      after: wroteAt,
      bypassBusyGuard: true,
    );
    if (_disposed ||
        !identical(_pendingDeviceDeletes[candidate.fileId], candidate)) {
      return _AutoDeleteEvidence.unusable;
    }
    if (!connected ||
        !_ble.isConnected ||
        snapshot.result != _FileListResult.complete ||
        snapshot.suspect ||
        snapshot.startedAtElapsed <= wroteAt ||
        !_ownershipMatchesCurrent(snapshot.deviceId) ||
        snapshot.connectionEpoch != _connectionEpoch ||
        // Superseded while we waited: this snapshot describes an older
        // inventory and cannot prove anything about this id.
        snapshot.generation != _fileListGeneration) {
      return _AutoDeleteEvidence.unusable;
    }
    if (snapshot.files.isEmpty) {
      candidate.emptyListConfirmations++;
      if (candidate.emptyListConfirmations >= 2) {
        return _AutoDeleteEvidence.confirmed;
      }
      return _AutoDeleteEvidence.retryList;
    }
    candidate.emptyListConfirmations = 0;
    for (final entry in snapshot.files) {
      if (entry.fileId != candidate.fileId) continue;
      // The write was authorised for a device file of exactly the bytes the
      // Mac holds. The same size means the same file survived the write. Any
      // other size means the id now names something else — the device reused
      // or extended it — which a second write could only destroy.
      return entry.payloadBytes == candidate.bytesReceived
          ? _AutoDeleteEvidence.present
          : _AutoDeleteEvidence.contradicted;
    }
    return _AutoDeleteEvidence.confirmed;
  }

  /// Settle timer between a realtime `done` final and the first delete flush.
  void _scheduleDeviceDeleteFlush() {
    if (_disposed) return;
    // Every trigger that can re-arm the flush restarts the hold ladder: the
    // candidate may have burned all retries while its blocking fact was still
    // true (live take, missing manifest, disconnected link).
    _deviceDeleteRetryTimer?.cancel();
    _deviceDeleteRetryTimer = null;
    _deviceDeleteRetryAttempts = 0;
    if (_deviceDeleteFlushRunning) {
      _deviceDeleteDirty = true;
      return;
    }
    _deviceDeleteFlushTimer?.cancel();
    _deviceDeleteFlushTimer = Timer(deviceDeleteFlushDelay, () {
      _deviceDeleteFlushTimer = null;
      unawaited(_flushPendingDeviceDeletes());
    });
  }

  void _scheduleDeviceDeleteRetry() {
    if (_disposed) return;
    if (_deviceDeleteRetryAttempts >= deviceDeleteRetryDelays.length) return;
    if (_deviceDeleteRetryTimer?.isActive ?? false) return;
    final delay = deviceDeleteRetryDelays[_deviceDeleteRetryAttempts];
    _deviceDeleteRetryAttempts++;
    _deviceDeleteRetryTimer = Timer(delay, () {
      _deviceDeleteRetryTimer = null;
      if (!connected || !_ble.isConnected) {
        // The armed attempt could not run; refund it instead of consuming the
        // ladder while a link is gone. Reconnect re-arms the flush.
        if (_deviceDeleteRetryAttempts > 0) _deviceDeleteRetryAttempts--;
        return;
      }
      unawaited(_flushPendingDeviceDeletes());
    });
  }

  /// Serialises every device-delete write (auto flush + manual). A delete ACK
  /// has no fileId, so concurrent writers make it impossible to attribute.
  Future<T> _withDeviceDeleteLock<T>(Future<T> Function() action) {
    final previous = _deviceDeleteLock;
    final gate = Completer<void>();
    _deviceDeleteLock = gate.future;
    return previous.then((_) => action()).whenComplete(() {
      if (!gate.isCompleted) gate.complete();
    });
  }

  /// Quiet window since the last delete write/ACK. Runs before the waiter is
  /// armed so a late ACK from the previous write is dropped, while this
  /// delete's own (post-write) ACK is still accepted.
  Future<void> _waitDeleteAckQuietWindow() async {
    var last = _lastDeleteWriteElapsed;
    final lastAck = _lastDeleteAckElapsed;
    if (lastAck != null && (last == null || lastAck > last)) last = lastAck;
    if (last == null) return;
    final remaining =
        deviceDeleteAckQuietWindow - (_deleteClock.elapsed - last);
    if (remaining > Duration.zero) {
      await Future<void>.delayed(remaining);
    }
  }

  /// Sends one `1A/10` under an already-held delete lock and returns the ACK
  /// future plus the write completion time. Callers must never wrap this in
  /// [_withDeviceDeleteLock] again (the batch holds the lock once).
  ///
  /// The write is tombstoned by the arbiter when a start's drain window opened
  /// before it reached the wire (or a take began meanwhile), so a delete
  /// enqueued before `0x18/82 01` can never be written after it. The drain
  /// itself passes [allowDuringTakeStart] because it is the lock-holding owner
  /// of that window and must write before `01`.
  ///
  /// An automatic delete also passes its [autoDeletePermit]. The arbiter
  /// evaluates [_deleteWriteStillValid] synchronously when the queued frame
  /// reaches the head of the wire: that guard is the single commit point of
  /// every fact the decision relied on. A refused write never reaches the
  /// device and this returns null with the permit's `rejection` set.
  Future<_DeleteWriteResult?> _deleteDeviceFileLocked(
    int fileId, {
    bool allowDuringTakeStart = false,
    bool Function()? stillValid,
    _AutoDeletePermit? autoDeletePermit,
  }) async {
    final waiter = Completer<_DeleteAck>();
    _deviceDeleteAckWaiter = waiter;
    _deviceDeleteAckArmedElapsed = _deleteClock.elapsed;
    try {
      await _writeWire(
        DeviceCommands.deleteFile(fileId),
        stillValid: () => _deleteWriteStillValid(
          fileId,
          allowDuringTakeStart: allowDuringTakeStart,
          stillValid: stillValid,
          permit: autoDeletePermit,
        ),
      );
    } catch (error) {
      stderr.writeln('[Delete] write $fileId failed: $error');
      if (identical(_deviceDeleteAckWaiter, waiter)) {
        _deviceDeleteAckWaiter = null;
        _deviceDeleteAckArmedElapsed = null;
      }
      if (!waiter.isCompleted) waiter.complete(_DeleteAck.aborted);
      return null;
    }
    final completedAt = _deleteClock.elapsed;
    _lastDeleteWriteElapsed = completedAt;
    return _DeleteWriteResult(
      ack: waiter.future.timeout(
        RecorderController._deleteAckTimeout,
        onTimeout: () => _DeleteAck.timeout,
      ),
      writeCompletedElapsed: completedAt,
    );
  }

  /// Builds a failed manual-delete outcome and publishes its status/error.
  ///
  /// [statusToken]/[errorToken] are catalog messages (re-translated on locale
  /// switch). The plain [status]/[error] strings remain for legacy callers
  /// whose copy has not moved to the catalog yet.
  DeviceDeleteOutcome _deleteFailure(
    int fileId,
    DeviceDeleteFailure failure, {
    String? status,
    String? error,
    UserMessage? statusToken,
    UserMessage? errorToken,
  }) {
    if (statusToken != null) {
      _setStatus(statusToken);
    } else if (status != null) {
      _setStatusText(status);
    }
    if (errorToken != null) {
      _setError(errorToken);
    } else if (error != null) {
      _setErrorText(error);
    }
    notifyListeners();
    return DeviceDeleteOutcome(
      fileId: fileId,
      deleted: false,
      failure: failure,
    );
  }

  Future<DeviceDeleteOutcome> _confirmDeviceDeleteLocked(int fileId) async {
    // A concurrent exit may have released this id while we queued.
    if (!deletingDeviceFileIds.contains(fileId)) {
      return DeviceDeleteOutcome(
        fileId: fileId,
        deleted: false,
        failure: DeviceDeleteFailure.busy,
      );
    }
    if (!connected || !_ble.isConnected) {
      return _deleteFailure(
        fileId,
        DeviceDeleteFailure.notConnected,
        errorToken: M.notConnected,
      );
    }

    // Drain a previous write's late ACK before arming.
    await _waitDeleteAckQuietWindow();
    if (!connected || !_ble.isConnected) {
      return _deleteFailure(
        fileId,
        DeviceDeleteFailure.notConnected,
        errorToken: M.notConnected,
      );
    }

    // Arm, write, wait up to 1500 ms.
    final write = await _deleteDeviceFileLocked(fileId);
    if (write == null) {
      return _deleteFailure(
        fileId,
        DeviceDeleteFailure.disconnected,
        statusToken: M.deleteUnconfirmed,
        errorToken: M.deleteUnconfirmedReconnect,
      );
    }
    final ack = await write.ack;
    if (ack.status == _DeleteAckStatus.rejected) {
      // No list query on an explicit refusal; the file stays.
      return _deleteFailure(
        fileId,
        DeviceDeleteFailure.ackRejected,
        statusToken: M.deleteFailed,
        errorToken: M.deviceRejectedDelete,
      );
    }
    if (ack.status == _DeleteAckStatus.aborted) {
      return _deleteFailure(
        fileId,
        DeviceDeleteFailure.disconnected,
        statusToken: M.deleteUnconfirmed,
        errorToken: M.deleteUnconfirmedReconnect,
      );
    }

    // One fresh, non-publishing list generation. The hard freshness rule
    // is the run start time, not a debug assert.
    final snapshot = await _startFileListRun(
      'deleteConfirm',
      coalesce: false,
      after: write.writeCompletedElapsed,
      bypassBusyGuard: true,
    );
    if (!connected ||
        !_ble.isConnected ||
        snapshot.result != _FileListResult.complete ||
        snapshot.suspect ||
        snapshot.startedAtElapsed <= write.writeCompletedElapsed ||
        // Superseded while we waited: that snapshot describes an older
        // inventory, so it cannot prove this id is gone.
        snapshot.generation != _fileListGeneration) {
      return _deleteFailure(
        fileId,
        DeviceDeleteFailure.disconnected,
        statusToken: M.deleteUnconfirmed,
        errorToken: M.deleteUnconfirmedReconnect,
      );
    }
    if (snapshot.files.any((f) => f.fileId == fileId)) {
      return _deleteFailure(
        fileId,
        DeviceDeleteFailure.notConfirmed,
        statusToken: M.deleteResultUnconfirmed,
        errorToken: M.deleteUnconfirmedRetry,
      );
    }

    // The only place a confirmed manual delete removes the row.
    files.removeWhere((f) => f.fileId == fileId);
    selectedFileIds.remove(fileId);
    _pendingDeviceDeletes.remove(fileId);
    // The device file is gone, so a claim for the same id can never be
    // satisfied and would only leak (re-arm claim-only pulls and block WAV
    // cleanup forever). Priority is explicit: a manual confirmed delete beats
    // an automatic claim, which beats a pending auto candidate. Read the old
    // local-copy verdict first, then revoke *only* this id's claim; never write
    // a `kept` status (that would overwrite the `deleted/confirmed` decision
    // recorded below). This runs inside `_withDeviceDeleteLock`, the same lock
    // that creates claims.
    final localCopyConfirmed = _storedLocalCopyConfirmed(fileId);
    if (_offlineDeleteClaims.remove(fileId) != null) {
      stderr.writeln(
        '[MicMode] revoke claim for $fileId: device file deleted manually',
      );
    }
    _recordDeviceDeleteStatus(
      fileId: fileId,
      stage: DeviceDeleteStage.deleted,
      reason: DeviceDeleteReason.confirmed,
      localCopyConfirmed: localCopyConfirmed,
    );
    await _persistSettings();
    if (_pendingDeviceDeletes.isEmpty) {
      _deviceDeleteRetryAttempts = 0;
      _deviceDeleteRetryTimer?.cancel();
      _deviceDeleteRetryTimer = null;
    }
    _setStatus(M.fileDeleted);
    _setError(null);
    notifyListeners();
    return DeviceDeleteOutcome(fileId: fileId, deleted: true);
  }
}
