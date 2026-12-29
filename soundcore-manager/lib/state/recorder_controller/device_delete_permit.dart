part of '../recorder_controller.dart';

/// Inventory origin of the non-publishing generation a held candidate asks the
/// device for.
///
/// The `deleteConfirm` prefix keeps it out of `files`: evidence must never
/// rewrite the UI inventory, and this generation does not re-arm the delete
/// ladder the way a publishing inventory does. Whether it re-arms at all is
/// decided in `_finishFileListRun`, from whether it actually supplied the
/// manifest a held candidate was waiting for.
const String _deleteEvidenceOrigin = 'deleteConfirmEvidence';

/// Why the wire guard refused to put an automatic `1A/10` on the wire.
enum _AutoDeleteWriteRejection {
  /// "Delete when done" was switched off while the write was queued.
  settingOff,

  /// The link is gone.
  linkLost,

  /// Another recorder, or a new link to the same one, is current.
  linkChanged,

  /// The device is recording or paused, may still hold an open take, or its
  /// realtime stream is active.
  takeActive,

  /// A start owns the pre-start window; only the drain may write in it.
  takeStarting,

  /// The candidate was replaced, retired or removed while the write waited.
  candidateReplaced,

  /// The journal no longer names this finalized take at this exact path.
  identityChanged,

  /// The newest trustworthy inventory no longer lists the verified bytes.
  manifestChanged,

  /// The local `.opus` is no longer the file the probe verified.
  localCopyChanged,
}

/// Everything an automatic `1A/10` was authorised by, captured when its
/// decision passed and re-read by the wire guard.
///
/// The decision, the Opus probe, the ACK quiet window and the arbiter queue
/// are separated by awaits, during which any of these can change. The arbiter
/// evaluates its guard synchronously right before the platform write, so that
/// is the one commit point; this permit is what it commits.
class _AutoDeletePermit {
  _AutoDeletePermit({
    required this.candidate,
    required this.deviceId,
    required this.connectionEpoch,
    required this.manifestBytes,
    required this.manifestGeneration,
    required this.localCopy,
  });

  final _DeleteCandidate candidate;

  /// Recorder and link the decision was made on.
  final String? deviceId;
  final int connectionEpoch;

  /// Device manifest the decision was based on, and the inventory generation
  /// that listed it.
  final int manifestBytes;
  final int manifestGeneration;

  /// The local `.opus` right after the probe verified it.
  final LocalFileFingerprint localCopy;

  /// Set by the guard right before it refuses the write.
  _AutoDeleteWriteRejection? rejection;
}

extension _RecorderControllerDeletePermit on RecorderController {
  /// The only source of a device file manifest for an automatic delete.
  ///
  /// Returns what one *verified* inventory generation lists for [fileId], or
  /// null when there is none. Verified means the generation completed and is
  /// not suspect, was requested on the current recorder and the current link,
  /// and — when [notBefore] is given, the candidate's `done` — started strictly
  /// after that instant, so it cannot describe the file before the device
  /// finalised it or another take that used the id earlier.
  ///
  /// `files` is display state and never consulted here: a generation-less
  /// `1A/0E` page rewrites it at any time, and it carries no request time,
  /// recorder or link. The post-take flush, the pre-start drain and the recheck
  /// all decide through this one function; the confirmation of a written delete
  /// applies the same rule to the snapshot it requested itself.
  _VerifiedManifest? _verifiedManifestFor(int fileId, {Duration? notBefore}) {
    final evidence = _lastFreshInventory;
    if (evidence == null) return null;
    final snapshot = evidence.snapshot;
    if (snapshot.result != _FileListResult.complete || snapshot.suspect) {
      return null;
    }
    if (!_ownershipMatchesCurrent(evidence.deviceId)) return null;
    if (evidence.connectionEpoch != _connectionEpoch) return null;
    if (notBefore != null && snapshot.startedAtElapsed <= notBefore) {
      return null;
    }
    for (final entry in snapshot.files) {
      if (entry.fileId == fileId) {
        return _VerifiedManifest(
          generation: snapshot.generation,
          payloadBytes: entry.payloadBytes,
        );
      }
    }
    return null;
  }

  /// Whether an unwritten candidate on the current recorder is held because
  /// no verified inventory lists its file.
  bool get _heldForDeleteEvidence => _pendingDeviceDeletes.values.any(
    (candidate) =>
        !candidate.deleteWritten &&
        _ownershipMatchesCurrent(candidate.deviceId) &&
        _verifiedManifestFor(
              candidate.fileId,
              notBefore: candidate.finalizedAtElapsed,
            ) ==
            null,
  );

  /// Asks the device for one inventory generation that can serve as delete
  /// evidence for a held candidate.
  ///
  /// Non-publishing and non-coalescing: it leaves `files` alone, claims no
  /// busy phase and status, and waits for an in-flight generation and the
  /// quiet window instead of joining a possibly stale one. At most one is in
  /// flight, so a candidate that stays held cannot spin the link: the flush
  /// retries on its own bounded ladder, and only a generation that completed
  /// as usable evidence re-arms it early.
  void _requestDeleteEvidenceInventory() {
    if (_disposed || _deleteEvidenceInventoryInFlight != null) return;
    if (!connected || !_ble.isConnected) return;
    if (recording || recordingPaused || realtimeState.active) return;
    _deleteEvidenceInventoryInFlight =
        _startFileListRun(
          _deleteEvidenceOrigin,
          coalesce: false,
        ).then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
          _deleteEvidenceInventoryInFlight = null;
        });
  }

  /// Waits for the device inventory a held candidate is waiting for: the
  /// evidence generation already in flight, or a new one.
  ///
  /// Bounded by the inventory's own timeouts. It never throws and guarantees
  /// nothing by itself: the caller must still read
  /// [_verifiedManifestFor] afterwards.
  Future<void> _awaitDeleteEvidenceInventory() async {
    final inFlight = _deleteEvidenceInventoryInFlight;
    try {
      if (inFlight != null) {
        await inFlight;
        return;
      }
      if (_disposed || !connected || !_ble.isConnected) return;
      await _startFileListRun(_deleteEvidenceOrigin, coalesce: false);
    } catch (_) {
      // A failed generation is no evidence; the caller decides without it.
    }
  }

  /// The arbiter guard of one `1A/10`, evaluated synchronously when the queued
  /// frame reaches the head of the wire, right before the platform write.
  ///
  /// A live or paused take is never exempt — not for the pre-start drain
  /// either, whose [allowDuringTakeStart] only covers the start window it owns
  /// itself (`_takeStartInProgress`, `_startRecordInFlight`, `_startAckGate`):
  /// a delete queued before the device began recording could otherwise land
  /// in the new take's file. An automatic delete then re-checks its permit.
  /// A manual delete has no permit and keeps exactly its take-state guard.
  bool _deleteWriteStillValid(
    int fileId, {
    required bool allowDuringTakeStart,
    bool Function()? stillValid,
    _AutoDeletePermit? permit,
  }) {
    if (recording || recordingPaused) {
      permit?.rejection = _AutoDeleteWriteRejection.takeActive;
      return false;
    }
    if (!allowDuringTakeStart &&
        (_takeStartInProgress ||
            _startRecordInFlight ||
            _startAckGate != null)) {
      permit?.rejection = _AutoDeleteWriteRejection.takeStarting;
      return false;
    }
    if (permit != null && !_autoDeletePermitStillValid(permit)) return false;
    return stillValid?.call() ?? true;
  }

  /// The wire guard of an automatic delete: may this `1A/10` still go out?
  ///
  /// Synchronous by contract — the arbiter calls it when the queued frame
  /// becomes head of the queue, immediately before the platform write, and
  /// nothing may yield in between. Every fact the decision relied on is read
  /// again from its owner, and any doubt refuses the write.
  bool _autoDeletePermitStillValid(_AutoDeletePermit permit) {
    final candidate = permit.candidate;
    if (!autoDeleteDeviceRecordings) {
      permit.rejection = _AutoDeleteWriteRejection.settingOff;
      return false;
    }
    if (!connected || !_ble.isConnected) {
      permit.rejection = _AutoDeleteWriteRejection.linkLost;
      return false;
    }
    if (!_ownershipMatchesCurrent(permit.deviceId) ||
        permit.connectionEpoch != _connectionEpoch) {
      permit.rejection = _AutoDeleteWriteRejection.linkChanged;
      return false;
    }
    if (realtimeState.active || deviceTakeMayBeOpen) {
      permit.rejection = _AutoDeleteWriteRejection.takeActive;
      return false;
    }
    if (!identical(_pendingDeviceDeletes[candidate.fileId], candidate)) {
      permit.rejection = _AutoDeleteWriteRejection.candidateReplaced;
      return false;
    }
    if (!_candidateIdentityStillValid(candidate)) {
      permit.rejection = _AutoDeleteWriteRejection.identityChanged;
      return false;
    }
    // The manifest must still be the one the decision was based on. A newer
    // trustworthy inventory that agrees does not contradict it; one that lists
    // other bytes, no longer lists the id, or belongs to another recorder or
    // link does.
    final manifest = _verifiedManifestFor(
      candidate.fileId,
      notBefore: candidate.finalizedAtElapsed,
    );
    if (manifest == null || manifest.payloadBytes != permit.manifestBytes) {
      permit.rejection = _AutoDeleteWriteRejection.manifestChanged;
      return false;
    }
    // The provenance record for this exact copy (when one exists) must still
    // name this recorder and match the disk: a copy that became another
    // recorder's is never deleted.
    if (!_autoDeleteLocalCopyOwned(candidate.exactPath)) {
      permit.rejection = _AutoDeleteWriteRejection.localCopyChanged;
      return false;
    }
    // Length, type and identity of the local copy, by content and stat. Any
    // error is a refusal.
    if (!permit.localCopy.stillMatches(candidate.exactPath)) {
      permit.rejection = _AutoDeleteWriteRejection.localCopyChanged;
      return false;
    }
    return true;
  }

  /// Applies the consequence of a refused automatic `1A/10` to its candidate.
  ///
  /// Returns true when the refusal settled this candidate for good (it was
  /// retired, or it is no longer ours), and false when the candidate stays and
  /// only the moment was wrong (link gone or changed, a live take): its status
  /// is recorded either way.
  bool _settleRejectedAutoDelete(
    _AutoDeletePermit permit, {
    required DeviceDeleteFacts facts,
  }) {
    final rejection = permit.rejection;
    if (rejection == null) return false;
    final candidate = permit.candidate;
    final id = candidate.fileId;
    final stillOurs = identical(_pendingDeviceDeletes[id], candidate);
    switch (rejection) {
      case _AutoDeleteWriteRejection.settingOff:
      case _AutoDeleteWriteRejection.candidateReplaced:
        // The setting dropped every candidate, or another decision owns this
        // one. Nothing is left to record for it here.
        return true;
      case _AutoDeleteWriteRejection.identityChanged:
        if (stillOurs) {
          _pendingDeviceDeletes.remove(id);
          _recordDeviceDeleteStatus(
            fileId: id,
            stage: DeviceDeleteStage.kept,
            reason: DeviceDeleteReason.fileIdReused,
            localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
            deviceId: candidate.deviceId,
            facts: facts,
            finalizedAtElapsed: candidate.finalizedAtElapsed,
            takeToken: candidate.takeToken,
            exactPath: candidate.exactPath,
          );
          stderr.writeln(
            '[MicMode] keep device file $id: take identity changed while the '
            'delete was queued',
          );
          _retireDeviceDeleteCandidateBookkeeping();
        }
        return true;
      case _AutoDeleteWriteRejection.manifestChanged:
        if (stillOurs) {
          _pendingDeviceDeletes.remove(id);
          _recordDeviceDeleteStatus(
            fileId: id,
            stage: DeviceDeleteStage.kept,
            reason: DeviceDeleteReason.manifestMismatch,
            localCopyConfirmed: _factsLocalCopyConfirmed(facts),
            deviceId: candidate.deviceId,
            facts: facts,
            finalizedAtElapsed: candidate.finalizedAtElapsed,
            takeToken: candidate.takeToken,
            exactPath: candidate.exactPath,
          );
          stderr.writeln(
            '[MicMode] keep device file $id: the device manifest changed while '
            'the delete was queued',
          );
          _retireDeviceDeleteCandidateBookkeeping();
        }
        return true;
      case _AutoDeleteWriteRejection.localCopyChanged:
        if (stillOurs) {
          _keepDeviceFileWithoutVerifiedCopy(
            candidate,
            facts: facts,
            why: 'the local copy changed while the delete was queued',
          );
        }
        return true;
      case _AutoDeleteWriteRejection.linkLost:
      case _AutoDeleteWriteRejection.linkChanged:
        if (stillOurs) {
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
          stderr.writeln(
            '[MicMode] hold device file $id: the link changed while the delete '
            'was queued',
          );
        }
        return false;
      case _AutoDeleteWriteRejection.takeActive:
      case _AutoDeleteWriteRejection.takeStarting:
        if (stillOurs) {
          _recordDeviceDeleteStatus(
            fileId: id,
            stage: DeviceDeleteStage.pending,
            reason: DeviceDeleteReason.deviceBusy,
            localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
            deviceId: candidate.deviceId,
            facts: facts,
            finalizedAtElapsed: candidate.finalizedAtElapsed,
            takeToken: candidate.takeToken,
            exactPath: candidate.exactPath,
          );
          stderr.writeln(
            '[MicMode] hold device file $id: a take is active while the delete '
            'was queued',
          );
        }
        return false;
    }
  }

  /// Retires a candidate whose written `1A/10` is contradicted by its own
  /// confirmation: the device still lists the id, with other bytes than the
  /// file the write was authorised for.
  ///
  /// The id no longer names the verified file, so the intent must not be
  /// retried — a second write could only hit audio the App did not record.
  /// The device file is left alone and the local copy untouched.
  void _revokeContradictedAutoDelete(
    _DeleteCandidate candidate, {
    DeviceDeleteFacts? facts,
  }) {
    final id = candidate.fileId;
    if (!identical(_pendingDeviceDeletes[id], candidate)) return;
    _pendingDeviceDeletes.remove(id);
    _recordDeviceDeleteStatus(
      fileId: id,
      stage: DeviceDeleteStage.kept,
      reason: DeviceDeleteReason.manifestMismatch,
      localCopyConfirmed: _candidateLocalCopyConfirmed(candidate),
      deviceId: candidate.deviceId,
      facts: facts,
      finalizedAtElapsed: candidate.finalizedAtElapsed,
      takeToken: candidate.takeToken,
      exactPath: candidate.exactPath,
    );
    stderr.writeln(
      '[MicMode] revoke device delete $id: the confirmation lists a different '
      'file under this id (verified ${candidate.bytesReceived} B)',
    );
    _retireDeviceDeleteCandidateBookkeeping();
    unawaited(_persistSettings());
  }

  /// Retires a candidate whose device file cannot be proven mirrored any more.
  void _keepDeviceFileWithoutVerifiedCopy(
    _DeleteCandidate candidate, {
    required DeviceDeleteFacts facts,
    required String why,
  }) {
    final id = candidate.fileId;
    if (!identical(_pendingDeviceDeletes[id], candidate)) return;
    _pendingDeviceDeletes.remove(id);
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
    stderr.writeln('[MicMode] keep device file $id: $why');
    _retireDeviceDeleteCandidateBookkeeping();
    unawaited(_persistSettings());
  }

  /// Ends the hold ladder once the last candidate is gone.
  void _retireDeviceDeleteCandidateBookkeeping() {
    if (_pendingDeviceDeletes.isEmpty) {
      _deviceDeleteRetryAttempts = 0;
      _deviceDeleteRetryTimer?.cancel();
      _deviceDeleteRetryTimer = null;
    }
  }
}
