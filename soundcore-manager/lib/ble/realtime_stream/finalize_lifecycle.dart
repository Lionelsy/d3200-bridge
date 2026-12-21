part of '../realtime_stream.dart';

extension _RealtimeStreamFinalize on RealtimeBleStream {
  /// Invalidate and cancel the pause-settle timer (a re-arm/recovery happened).
  void _disarmPauseFinalize() {
    _pauseArmToken++;
    _idleFinalizeTimer?.cancel();
    _idleFinalizeTimer = null;
  }

  Future<String?> _finalize({
    required bool keepActive,
    required String reason,
    String emptyMessage = '',
    bool clearPending = true,
  }) {
    // stop()/finalize invalidates a queued next start synchronously, before
    // any await. A switch finalize keeps it: the pending file is exactly what
    // is starting next (and its buffered first slices must survive too).
    if (clearPending) {
      _pendingStartFileId = null;
      _pendingStartMode = null;
      _pendingStartTakeToken = null;
      _pendingStartTakeoverToken = null;
      _pendingStartIdentityUnproven = false;
      _pendingSlices.clear();
      // A stop already moved `_stopRequests` (which invalidates admission via
      // `_startingStopRequests`); other finalizes must not invalidate a
      // still-valid start that is opening its sink.
    }
    final inFlight = _finalizeInFlight;
    if (inFlight != null) return inFlight;

    final future = _finalizeOnce(
      keepActive: keepActive,
      reason: reason,
      emptyMessage: emptyMessage,
    );
    _finalizeInFlight = future;
    return future.whenComplete(() {
      if (identical(_finalizeInFlight, future)) {
        _finalizeInFlight = null;
      }
    });
  }

  Future<String?> _finalizeOnce({
    required bool keepActive,
    required String reason,
    required String emptyMessage,
  }) async {
    final epoch = ++_sessionEpoch;
    _disarmPauseFinalize();
    // A withheld progress copy belongs to the session that is detaching: drop
    // it here so the sink flush/close wait cannot deliver a stale active state.
    _progressThrottle.reset();
    _headBoundaryTimer?.cancel();
    _headBoundaryTimer = null;
    _transportOwned = false;
    // Snapshot the suspect inputs before the reset below; a sink failure that
    // only surfaces during flush/close is folded in after the try block.
    final integritySuspectAtDetach = _integritySuspect;
    final droppedAtDetach = _unresolvedDroppedSeqs.isNotEmpty;
    final suspectAtDetach =
        integritySuspectAtDetach ||
        _takeoverSession ||
        _writeFailed ||
        droppedAtDetach;
    final writeFailedAtDetach = _writeFailed;
    final identityUnproven = _identityUnproven;
    final path = _path;
    // A fresh open that quarantined the old bytes and then failed before
    // assigning `_fileId` still has to name the file id in its final state.
    final id = _fileId ?? _quarantinedFileId;
    final takeToken = id == null ? null : _fileTakeTokens[id];
    final quarantinedPath = _quarantinedPath;
    final bytes = _received;
    final gaps = _sequenceGaps;
    final resumed = _resumedSession;
    final sink = _sink;
    // Detach synchronously so late BLE slices cannot write to a sink while it
    // is being flushed/closed. The stop timer and file-done packet can race.
    _sink = null;
    _fileId = null;
    _path = null;
    _received = 0;
    _integritySuspect = false;
    _writeFailed = false;
    _identityUnproven = false;
    _requireHeadBoundary = false;
    _takeoverSession = false;
    _freshTake = false;
    _quarantinedPath = null;
    _quarantinedFileId = null;
    _keyedHeadRejected = false;
    // Keep `_expectedSeq` for a same-file pause/resume: the next session's
    // anchor must continue from the last accepted sequence, not reset to an
    // unanchored baseline. A fresh open or a different-file open re-anchors in
    // `_openSession`.
    _acceptedAnySliceThisSession = false;
    _unresolvedDroppedSeqs.clear();
    // Announcement state belongs to this session. Keep an announcement that
    // arrived after a new start request (switch); clear any older one.
    if (_announcedFileId != null) {
      final announcedRx = _announcedRxSeq;
      final startingRx = _startingRxSeq;
      if (startingRx == null ||
          announcedRx == null ||
          announcedRx <= startingRx) {
        _clearAnnouncement();
      }
    }
    // Test seam: lets a test hold the finalize wait open between detach and
    // sink flush/close. Production leaves it null (no extra await).
    final barrier = debugFinalizeBarrier;
    if (barrier != null) await barrier();
    // A failed flush/close means the bytes on disk are not proven complete.
    // Kept in a local so it dies with this finalize tail: a superseding
    // session must not inherit the failure.
    var finalizeWriteFailed = false;
    try {
      if (writeFailedAtDetach) {
        // The sink's open/write already errored and `done` consumed that
        // failure (the listener above set the flag): dart:io's
        // _StreamSinkImpl completes its internal `_controllerCompleter` only
        // when the error can be forwarded to an in-flight flush, so on this
        // path `flush()` would await a completer nobody will ever complete
        // and park this finalize forever. Record the failure and take the
        // suspect branch; the bytes on disk stay unproven either way.
        finalizeWriteFailed = true;
        _log('finalize flush skipped: sink already write-failed');
      } else {
        await sink?.flush();
      }
      // close() returns `done`, which has already completed with the error on
      // this path — it throws immediately into the catch instead of hanging.
      await sink?.close();
    } catch (e) {
      finalizeWriteFailed = true;
      _log('finalize flush/close failed: $e');
    }
    // Suspect inputs from detach time plus any sink failure that surfaced
    // while flushing/closing. A write failure must take the suspect branch:
    // no published path, no WAV conversion, no device-delete candidate.
    final suspect = suspectAtDetach || finalizeWriteFailed;

    _log('finalize reason=$reason path=$path bytes=$bytes suspect=$suspect');
    if (epoch != _sessionEpoch) {
      // A newer session opened (and bumped the generation) while this sink
      // was closing. Its state and its file key must survive; this tail is
      // stale and must not overwrite them.
      _log('finalize tail discarded (session superseded)');
      return path;
    }

    // A pause finalize drops the in-memory decryptor, but the persisted key
    // must already be on disk: the resume receives no new 1A07 head and can
    // only continue if `_openSession` can restore it.
    final keyWrite = _fileKeyWrite;
    if (keyWrite != null) {
      try {
        await keyWrite;
      } catch (_) {}
      if (epoch != _sessionEpoch) {
        // A newer session opened while the key store was being flushed; its
        // decryptor must not be cleared by this stale finalize.
        _log('finalize tail discarded (session superseded during key write)');
        return path;
      }
    }
    if (id != null) crypto.clearFile('$id');

    final suppressPublish =
        reason == RealtimeStreamState.takeSupersededFinalizeReason;
    if (path != null && bytes > 0) {
      if (suspect) {
        // Never leave a suspect take under the .opus name: it is not a
        // complete recording. Keep it only as a diagnostic file and publish
        // no path, so it is not registered, converted to WAV, or used as
        // proof for device-file deletion.
        final incomplete = await _renameIncomplete(path);
        if (epoch != _sessionEpoch) {
          _log('suspect finalize tail discarded (session superseded)');
          return null;
        }
        _emit(
          RealtimeStreamState(
            active: keepActive,
            fileId: id,
            path: null,
            bytesReceived: bytes,
            message: AppL10n.current.realtimeFileIncomplete,
            finalizeReason: reason,
            sequenceGaps: gaps,
            resumedSession: resumed,
            integritySuspect: true,
            identityUnproven: identityUnproven,
            takeToken: takeToken,
            quarantinedPath: quarantinedPath,
          ),
        );
        _log('suspect export kept as diagnostic $incomplete');
        return null;
      }
      if (suppressPublish) {
        // The session was replaced by a new take for the same file id. Its
        // bytes belong to the previous take and must never be published /
        // registered / converted as the new take's result.
        _emit(
          RealtimeStreamState(
            active: keepActive,
            fileId: id,
            path: null,
            bytesReceived: bytes,
            message: AppL10n.current.realtimeTakeSuperseded,
            finalizeReason: reason,
            sequenceGaps: gaps,
            resumedSession: resumed,
            identityUnproven: identityUnproven,
            takeToken: takeToken,
            quarantinedPath: quarantinedPath,
          ),
        );
        return null;
      }
      _emit(
        RealtimeStreamState(
          active: keepActive,
          fileId: id,
          path: path,
          bytesReceived: bytes,
          message: keepActive
              ? AppL10n.current.realtimeReceivePaused
              : AppL10n.current.realtimeFileSaved,
          finalizeReason: reason,
          sequenceGaps: gaps,
          resumedSession: resumed,
          identityUnproven: identityUnproven,
          takeToken: takeToken,
          quarantinedPath: quarantinedPath,
        ),
      );
      return path;
    }
    if (path != null) await _deleteIfEmpty(path, epoch: epoch);
    if (epoch != _sessionEpoch) {
      _log('empty finalize tail discarded (session superseded)');
      return null;
    }
    _emit(
      RealtimeStreamState(
        active: false,
        // A normal empty final names no file (the caller's switch/stop already
        // owns the transition). The file id is only published when a fresh
        // open quarantined the reused id and then failed before assigning
        // `_fileId`: the controller needs it to retire that id's old state.
        fileId: quarantinedPath == null ? null : id,
        message: emptyMessage,
        finalizeReason: reason,
        sequenceGaps: gaps,
        resumedSession: resumed,
        integritySuspect: integritySuspectAtDetach || droppedAtDetach,
        identityUnproven: quarantinedPath == null ? false : identityUnproven,
        takeToken: quarantinedPath == null ? null : takeToken,
        quarantinedPath: quarantinedPath,
      ),
    );
    return null;
  }

  /// Rename a suspect export to `<path>.incomplete` (not a playable take).
  ///
  /// The invariant is that a suspect take never keeps the `.opus` name: if the
  /// rename fails, copy to the diagnostic name and remove the `.opus`. The
  /// device file remains the authoritative copy either way.
  Future<String?> _renameIncomplete(String path) async {
    final target = '$path.incomplete';
    try {
      final incomplete = File(target);
      if (await incomplete.exists()) await incomplete.delete();
      await File(path).rename(target);
      return target;
    } catch (e) {
      _log('could not rename $path incomplete: $e');
    }
    // A canonical name that is itself a symlink (an unopenable export leaves
    // the broken link behind) cannot be moved through File: every dart:io
    // File op follows the link and reports ENOENT. Move the link itself so
    // the complete `.opus` name does not survive the finalize.
    try {
      if (FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.link) {
        await Link(path).rename(target);
        return target;
      }
    } catch (e) {
      _log('could not rename $path link incomplete: $e');
    }
    try {
      final source = File(path);
      await source.copy(target);
      await source.delete();
      return target;
    } catch (e) {
      _log('could not preserve $path as $target: $e');
    }
    try {
      // Last resort: never leave a suspect take under the complete `.opus`
      // name. The device still holds the original recording.
      await File(path).delete();
      _log('removed suspect .opus $path (device copy is authoritative)');
    } catch (e) {
      _log('could not remove suspect .opus $path: $e');
    }
    return null;
  }

  /// A session that never received audio must not leave a 0-byte export
  /// behind; it would show up as an unplayable recording.
  ///
  /// [epoch] guards a newer session that may have opened the same file while
  /// this finalize was closing: never unlink a path another sink now owns.
  Future<void> _deleteIfEmpty(String path, {int? epoch}) async {
    try {
      if (epoch != null && epoch != _sessionEpoch) return;
      final file = File(path);
      if (await file.exists() && await file.length() == 0) {
        if (epoch != null && epoch != _sessionEpoch) return;
        await file.delete();
        _log('removed empty $path');
      }
    } catch (e) {
      _log('could not remove empty $path: $e');
    }
  }

  Future<Directory> _exportDir() => AppPaths.ensureExportsDirectory();
}
