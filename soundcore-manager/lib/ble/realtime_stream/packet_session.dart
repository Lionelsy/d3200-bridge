part of '../realtime_stream.dart';

extension _RealtimeStreamPackets on RealtimeBleStream {
  void _onSlice(DecodedPacket pkt, int rxSeq) {
    final owned = _fileId != null && _sink != null;
    if (!owned || !_transportOwned) {
      // The sink for the announced file may still be opening, or its 1A/07
      // start may not be on the wire yet. Only a slice with a provable owner
      // may be held for replay; a stale pull tail must be dropped here.
      if (_admitPendingSlice(rxSeq)) {
        final target = _pendingSliceTarget!;
        if (_pendingSlices.length < RealtimeBleStream._maxPendingSlices) {
          _pendingSlices.add(
            _PendingSlice(
              target,
              pkt.raw,
              _pendingSliceStartEpoch,
              _pendingSliceTakeToken,
            ),
          );
          // The bytes are received but may not be written until this stream's
          // own `1A/07` proves the transport belongs to the session. Report
          // them as received anyway: a start that is still in flight must not
          // look like it lost the device's first burst.
          _publishPendingBytes(target);
        } else {
          _log('pending slice buffer full; dropping slice');
        }
      } else if (owned && _requireHeadBoundary) {
        // A slice before the head of a takeover-started session is stale
        // tail: it can never become part of a trusted export.
        _integritySuspect = true;
        _log('drop slice before the 1A07 head boundary');
      }
      return;
    }

    if (_requireHeadBoundary) {
      _integritySuspect = true;
      _log('drop slice before the 1A07 head boundary');
      return;
    }

    final n = _writeSlices(pkt.raw);
    if (n > 0) {
      _received += n;
      // A takeover-started session ignores its 1A0A (it may be the abandoned
      // pull's tail), so the stop/settle timer is its only finalize path. Tail
      // slices arriving after status 0 must therefore reset that timer instead
      // of cancelling it, or the session stays active forever.
      if (_takeoverSession && _idleFinalizeTimer != null) {
        onRecordingStopped();
      } else {
        _disarmPauseFinalize();
      }
      _publishReceiving();
    }
  }

  /// Decide whether a slice (which carries no file id) belongs to the file
  /// whose sink is being opened or whose `1A/07` start is in flight.
  bool _admitPendingSlice(int rxSeq) {
    _pendingSliceTarget = null;
    _pendingSliceStartEpoch = null;
    _pendingSliceTakeToken = null;
    final target = _startingFileId ?? _fileId;
    if (target == null) return false;
    final startingEpoch = _startingEpoch;
    if (startingEpoch == null || startingEpoch != _startEpoch) return false;
    // A stop that landed after the start request invalidates the admission
    // even while the aborted start is still awaiting its directory probe.
    if (_startingStopRequests != _stopRequests) return false;
    if (_takeoverDepth != 0 || _pendingTakeoverBarrier != null) return false;
    if (_requireHeadBoundary) return false;
    if (_pendingStartFileId != null && _pendingStartFileId == target) {
      return false;
    }
    // While a different file's sink is still open this burst belongs to the
    // old transport, not the announced one.
    if (_fileId != null && _fileId != target) return false;

    final announced = _announcedFileId;
    if (announced != null && announced != target) return false;
    if (announced == target) {
      final announcedRx = _announcedRxSeq;
      if (announcedRx != null && rxSeq <= announcedRx) return false;
    } else {
      // An explicit start without a fresh 1A06: only slices received after
      // the start request can belong to it.
      final startingRx = _startingRxSeq;
      if (startingRx != null && rxSeq <= startingRx) return false;
    }
    // A fresh take that reuses an id this process already streamed can race
    // the previous transport's tail. Until the device announces this exact id
    // *after* the start request, a slice in the opening window cannot be
    // attributed to the new take (the old tail and the new first burst look
    // identical). Drop it; the device retransmits or the new transport's own
    // post-open slices arrive immediately.
    if (_freshTake && _fileTakeTokens.containsKey(target)) {
      final announcedRx = _announcedRxSeq;
      final startingRx = _startingRxSeq;
      final postStartAnnouncement =
          announced == target &&
          announcedRx != null &&
          startingRx != null &&
          announcedRx > startingRx;
      if (!postStartAnnouncement) {
        _log('drop slice in fresh-reuse window (no post-start announcement)');
        return false;
      }
    }
    _pendingSliceTarget = target;
    _pendingSliceStartEpoch = startingEpoch;
    _pendingSliceTakeToken = _startingTakeToken ?? _fileTakeTokens[target];
    return true;
  }

  void _clearHeadBoundary(String why) {
    if (!_requireHeadBoundary) return;
    _requireHeadBoundary = false;
    _headBoundaryTimer?.cancel();
    _headBoundaryTimer = null;
    _log('head boundary cleared ($why)');
    final fileId = _fileId;
    if (fileId != null && _transportOwned) {
      final replayed = _replayPendingSlices(fileId, epoch: _startingEpoch);
      if (replayed > 0) {
        _disarmPauseFinalize();
        _publishReceiving();
      }
    }
  }

  void _armHeadBoundaryTimer(int epoch) {
    if (!_requireHeadBoundary) return;
    _headBoundaryTimer?.cancel();
    _headBoundaryTimer = Timer(headBoundaryTimeout, () {
      _headBoundaryTimer = null;
      if (!_requireHeadBoundary || epoch != _sessionEpoch || _sink == null) {
        return;
      }
      _integritySuspect = true;
      if (!_decryptOn && !_keyedHeadRejected) {
        // Plaintext live mic: dropping forever would mean silence. Accept
        // 0xbc slices again, but never publish the take as complete.
        _requireHeadBoundary = false;
        _log(
          'no 1A07 head within $headBoundaryTimeout; '
          'plaintext fallback (suspect)',
        );
        final fileId = _fileId;
        if (fileId != null && _transportOwned) {
          final replayed = _replayPendingSlices(fileId, epoch: _startingEpoch);
          if (replayed > 0) {
            _disarmPauseFinalize();
            _publishReceiving();
          }
        }
      } else {
        // Keyed session without a fresh head: the key may be a restored one,
        // but the transport boundary is unproven. Keep dropping (the device
        // file remains the authoritative copy).
        _log(
          'no 1A07 head within $headBoundaryTimeout; '
          'keyed session keeps dropping slices',
        );
      }
    });
  }

  void _onDone() {
    if (_takeoverSession) {
      // A done frame carries no file id. In a takeover-started session it is
      // indistinguishable from the tail of the transport that was stopped and
      // drained, so it must never finalize the take. The controller's
      // stop/status path owns the finalize.
      _integritySuspect = true;
      _log('ignore 1A0A done for a takeover-started session');
      return;
    }
    // Only this stream's own, already written start command proves the
    // transport belongs to this session; without that (and without any
    // bytes) the frame may be the tail of an abandoned offline pull and must
    // be ignored.
    if (!_transportOwned || _received <= 0) {
      _log('ignore 1A0A done without an owned live session');
      return;
    }
    _log('file done for $_fileId');
    unawaited(_finalize(keepActive: false, reason: 'done'));
  }

  /// Decide whether a validated slice may be appended at [seq].
  ///
  /// Anchor semantics:
  ///  * [seq] below the expected value: only the immediate predecessor is a
  ///    legal tail retransmit and is dropped silently; anything older is an
  ///    out-of-order slice, marks the take suspect and counts a gap;
  ///  * [seq] at/above the expected value is accepted (gaps are counted when
  ///    the sequence is recorded).
  bool _checkSequenceForWrite(int seq) {
    final expected = _expectedSeq;
    if (expected == null) return true; // legacy unanchored baseline
    if (seq >= expected) return true;
    if (seq == expected - 1) {
      _log('ignore tail retransmit seq=$seq (expected=$expected)');
      return false;
    }
    _integritySuspect = true;
    _sequenceGaps++;
    _log(
      'drop out-of-order slice seq=$seq (expected=$expected, '
      'gaps=$_sequenceGaps)',
    );
    return false;
  }

  /// Track slice ordering inside the exported file.
  ///
  /// Missing/out-of-order slices break continuity. A slice dropped while it
  /// was still expected (no key / undecryptable) is recorded by
  /// [_noteDroppedSlice] and blocks complete publication until the same
  /// sequence is recovered. Duplicates and legal tail retransmits never reach
  /// this method.
  void _noteSliceSequence(int seq) {
    // A retransmitted plaintext slice of a previously dropped sequence
    // recovers that gap.
    if (_unresolvedDroppedSeqs.remove(seq)) {
      if (_sequenceGaps > 0) _sequenceGaps--;
      _log('recovered dropped slice seq=$seq (gaps=$_sequenceGaps)');
    }
    final expected = _expectedSeq;
    if (expected == null) {
      // Legacy unanchored resume: the first written slice is the baseline.
      _expectedSeq = seq + 1;
      _acceptedAnySliceThisSession = true;
      return;
    }
    if (seq > expected) {
      var missing = seq - expected;
      var coveredByDropped = 0;
      for (final dropped in _unresolvedDroppedSeqs) {
        if (dropped >= expected && dropped < seq) coveredByDropped++;
      }
      final extra = missing - coveredByDropped;
      if (extra > 0) _sequenceGaps += extra;
      if (!_acceptedAnySliceThisSession) {
        // The very first written slice skipped the anchored sequence: the
        // stream start is incomplete and cannot be published as complete.
        _integritySuspect = true;
      }
      _log(
        'slice sequence break: expected $expected got $seq '
        '(gaps=$_sequenceGaps)',
      );
    }
    _expectedSeq = seq + 1;
    _acceptedAnySliceThisSession = true;
  }

  /// Record a slice that was dropped before validation (no key / decryption
  /// failure / plaintext heuristic rejected it).
  void _noteDroppedSlice(int seq) {
    final expected = _expectedSeq;
    if (expected == null || seq < expected) return;
    if (!_unresolvedDroppedSeqs.add(seq)) return;
    _sequenceGaps++;
    _log('dropped slice seq=$seq (gaps=$_sequenceGaps)');
  }

  void _publishReceiving() {
    _emit(
      _state.copyWith(
        active: true,
        fileId: _fileId,
        path: _path,
        bytesReceived: _received,
        message: AppL10n.current.realtimeReceiving(
          (_received / 1024).toStringAsFixed(1),
        ),
        messageKey: RealtimeStreamState.progressMessageKey,
        sequenceGaps: _sequenceGaps,
        resumedSession: _resumedSession,
        integritySuspect: _integritySuspect,
        identityUnproven: _identityUnproven,
        takeToken: _currentTakeToken,
        quarantinedPath: _quarantinedPath,
        clearFinalizeReason: true,
        clearTakeToken: _currentTakeToken == null,
        clearQuarantinedPath: _quarantinedPath == null,
      ),
    );
  }
}
