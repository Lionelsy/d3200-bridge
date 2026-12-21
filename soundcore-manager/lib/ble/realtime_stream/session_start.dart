part of '../realtime_stream.dart';

extension _RealtimeStreamStart on RealtimeBleStream {
  /// Hands a deferred start request to [startForFileWithMode] after the
  /// in-flight attempt (or resume re-arm) settled.
  ///
  /// Returns whether a pending request was drained. When one was, the newer
  /// file owns the session and a failure of the older attempt is not reported:
  /// the handoff already replaced it.
  Future<bool> _drainPendingStart() async {
    final next = _pendingStartFileId;
    if (next == null) return false;
    final nextToken = _pendingStartTakeoverToken;
    final nextMode = _pendingStartMode ?? RealtimeStartMode.legacy;
    final nextTakeToken = _pendingStartTakeToken;
    final nextIdentityUnproven = _pendingStartIdentityUnproven;
    _pendingStartFileId = null;
    _pendingStartMode = null;
    _pendingStartTakeToken = null;
    _pendingStartTakeoverToken = null;
    _pendingStartIdentityUnproven = false;
    await startForFileWithMode(
      next,
      mode: nextMode,
      takeToken: nextTakeToken,
      takeoverToken: nextToken,
      identityUnproven: nextIdentityUnproven,
    );
    return true;
  }

  /// Whether [mode]/[takeToken] may continue the session that currently owns
  /// [fileId].
  ///
  /// Legacy always may (historical append semantics). Resume may only when the
  /// stream recorded an identity for this file *and* it equals the caller's.
  /// A missing key is never a match — the old `null == null` comparison let a
  /// cold process append to a file it had never opened. Fresh never may: it
  /// always quarantines and starts at offset 0.
  bool _sessionCompatible(int fileId, RealtimeStartMode mode, int? takeToken) {
    switch (mode) {
      case RealtimeStartMode.legacy:
        return true;
      case RealtimeStartMode.fresh:
        return false;
      case RealtimeStartMode.resume:
        return _fileTakeTokens.containsKey(fileId) &&
            _fileTakeTokens[fileId] == takeToken;
    }
  }

  /// True while [fileId]'s freshly opened sink is still the live session and
  /// no stop/newer start has invalidated this attempt.
  bool _startStillOurs({
    required int fileId,
    required IOSink? sink,
    required int? epoch,
    required int stopRequests,
  }) {
    return sink != null &&
        stopRequests == _stopRequests &&
        _sessionEpoch == epoch &&
        _sink != null &&
        identical(_sink, sink) &&
        _fileId == fileId;
  }

  /// Write a `1A/07` start, letting a queued guarded write cancel itself.
  Future<void> _writeStartFrame(List<int> frame, bool Function() stillValid) {
    final guarded = writeGuarded;
    if (guarded != null) return guarded(frame, stillValid);
    if (!stillValid()) throw const _StartAbandoned();
    return write(frame);
  }

  /// Detach and close a sink opened by an attempt that never went live.
  ///
  /// Only closes the sink while this attempt still owns it; a finalize or a
  /// newer start that already detached it is left alone.
  Future<void> _abandonOpenSink(IOSink sink, int fileId, int? epoch) async {
    if (!identical(_sink, sink) ||
        _sessionEpoch != epoch ||
        _fileId != fileId) {
      return;
    }
    final path = _path;
    _sink = null;
    _path = null;
    _fileId = null;
    _received = 0;
    _transportOwned = false;
    _requireHeadBoundary = false;
    _takeoverSession = false;
    _integritySuspect = false;
    _writeFailed = false;
    _identityUnproven = false;
    _freshTake = false;
    _keyedHeadRejected = false;
    _expectedSeq = null;
    _acceptedAnySliceThisSession = false;
    _unresolvedDroppedSeqs.clear();
    _quarantinedPath = null;
    _quarantinedFileId = null;
    _headBoundaryTimer?.cancel();
    _headBoundaryTimer = null;
    // Invalidate any finalize tail that captured this sink, and remember the
    // generation that owns the empty-file cleanup below.
    final guardEpoch = ++_sessionEpoch;
    try {
      await sink.flush();
      await sink.close();
    } catch (_) {}
    if (path != null) await _deleteIfEmpty(path, epoch: guardEpoch);
  }

  /// Moves every local export of [fileId] into `exports/.quarantine`.
  ///
  /// The canonical `.opus` keeps its extension
  /// (`ID.quarantined-TOKEN-MICROS.opus`) and its key material is written next
  /// to it as `QUARANTINED.opus.key.json`. Any rename failure is rolled back
  /// and thrown so the start fails closed instead of appending to a partially
  /// quarantined state. The one exception is a sidecar that vanished between
  /// the directory scan and its rename (the WAV conversion's `.part`): there
  /// is nothing left to protect at that path, so it is skipped; a vanished
  /// canonical `.opus` is still caught by the caller's post-scan check.
  Future<
    ({String directoryPath, bool movedAny, String? canonicalPath, int micros})
  >
  _quarantineExportsForFreshTake({
    required int fileId,
    required Directory dir,
    required int? takeToken,
    required FileDecryptMaterial? keyMaterial,
  }) async {
    final quarantineDir = Directory(p.join(dir.path, '.quarantine'));
    await quarantineDir.create(recursive: true);
    final micros = DateTime.now().microsecondsSinceEpoch;
    final moved = <({File source, File target})>[];
    String? canonicalPath;
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (ExportCatalog.fileIdFromPath(name) != fileId) continue;
        final target = File(
          p.join(
            quarantineDir.path,
            quarantinedExportFileName(name, takeToken, micros),
          ),
        );
        if (await target.exists()) {
          throw FileSystemException(
            AppL10n.current.realtimeQuarantineTargetExists,
            target.path,
          );
        }
        final source = File(entity.path);
        try {
          await source.rename(target.path);
        } on FileSystemException {
          // A concurrent best-effort writer (the WAV conversion's
          // `.wav.part`) may remove its file between the scan and this
          // rename. Nothing remains at the source path, so skipping cannot
          // splice the new take onto old bytes; the caller re-checks the
          // canonical name after the scan. Any other rename failure still
          // rolls back and fails closed.
          if (await source.exists()) rethrow;
          _log('quarantine skipped vanished ${p.basename(source.path)}');
          continue;
        }
        moved.add((source: source, target: target));
        if (name == '$fileId.opus') canonicalPath = target.path;
      }
      if (canonicalPath != null && keyMaterial != null) {
        final keyFile = File('$canonicalPath.key.json');
        await keyFile.writeAsString(
          jsonEncode(<String, dynamic>{
            'fileId': fileId,
            'key': _bytesToHex(keyMaterial.key),
            'nonce': _bytesToHex(keyMaterial.nonce),
            'savedAt': DateTime.now().toIso8601String(),
          }),
          flush: true,
        );
      }
    } catch (e) {
      // Roll back so the caller can fail without losing the old take's bytes
      // from their canonical names.
      for (final entry in moved.reversed) {
        try {
          await entry.target.rename(entry.source.path);
        } catch (_) {
          _log(
            'quarantine rollback failed: ${entry.target.path} -> '
            '${entry.source.path}',
          );
        }
      }
      rethrow;
    }
    return (
      directoryPath: quarantineDir.path,
      movedAny: moved.isNotEmpty,
      canonicalPath: canonicalPath,
      micros: micros,
    );
  }

  /// Forget the current `1A06` announcement. Announcement state is scoped to
  /// one session and must not admit a previous take's tail into the next one.
  void _clearAnnouncement() {
    _announcedFileId = null;
    _announcedRxSeq = null;
  }

  /// Clear an announcement received at or before the current start request,
  /// keeping one received after the request (the new take's own burst).
  void _clearStaleAnnouncement() {
    if (_announcedFileId == null) return;
    final announcedRx = _announcedRxSeq;
    final startingRx = _startingRxSeq;
    if (startingRx == null || announcedRx == null || announcedRx <= startingRx) {
      _clearAnnouncement();
    }
  }

  int _stampRxSeq(DecodedPacket pkt) {
    final stamped = pkt.rxSeq;
    if (stamped != null) {
      if (stamped > _arrivalSeq) _arrivalSeq = stamped;
      _lastRxSeq = stamped;
      return stamped;
    }
    final seq = ++_arrivalSeq;
    _lastRxSeq = seq;
    return seq;
  }

  /// Write the slices buffered while [fileId]'s sink was opening or its
  /// `1A/07` start was not on the wire yet.
  ///
  /// [epoch] restricts the replay to the start attempt that admitted the
  /// slices; entries from an older attempt for the same file id are discarded
  /// instead of leaking a previous take's burst into this one.
  ///
  /// Returns the number of payload bytes appended. Buffered frames are
  /// discarded when the session did not open for that file (stop/reject) or
  /// while a takeover head barrier is still waiting for its head.
  int _replayPendingSlices(int fileId, {int? epoch}) {
    if (_pendingSlices.isEmpty) return 0;
    if (_fileId != fileId || _sink == null) return 0;
    if (!_transportOwned) return 0;
    final buffered = <Uint8List>[];
    _pendingSlices.removeWhere((pending) {
      if (pending.fileId != fileId) return false;
      if (epoch != null && pending.startEpoch != epoch) return true;
      buffered.add(pending.raw);
      return true;
    });
    if (buffered.isEmpty) return 0;
    if (_requireHeadBoundary) {
      // Pre-head bursts can only be stale tail; never replay them into the
      // new take.
      _integritySuspect = true;
      _log('dropped ${buffered.length} buffered slices at the head boundary');
      return 0;
    }
    var written = 0;
    for (final raw in buffered) {
      written += _writeSlices(raw);
    }
    if (written > 0) {
      _received += written;
      _disarmPauseFinalize();
    }
    return written;
  }

  /// Report slices held for [target] as received-but-not-yet-written.
  ///
  /// They are excluded from [_received] (the export offset) until the guarded
  /// replay, so a start that never goes live cannot leave the counter ahead of
  /// the file on disk. Only the state shown while the session is still
  /// opening reflects them.
  void _publishPendingBytes(int target) {
    if (_fileId != target) return;
    final bytes = _received + _pendingBytesFor(target);
    if (bytes == _state.bytesReceived) return;
    if (_state.active) {
      _emit(_state.copyWith(bytesReceived: bytes));
      return;
    }
    _emit(
      RealtimeStreamState(
        fileId: target,
        // No path: the session is not active yet. Publishing a path here would
        // make the controller treat the buffered bytes as a finished export.
        bytesReceived: bytes,
        message: _state.message,
        sequenceGaps: _sequenceGaps,
        resumedSession: _resumedSession,
        integritySuspect: _integritySuspect,
        identityUnproven: _identityUnproven,
        takeToken: _currentTakeToken,
        quarantinedPath: _quarantinedPath,
      ),
    );
  }

  /// Payload bytes carried by the slices buffered for [fileId].
  int _pendingBytesFor(int fileId) {
    var bytes = 0;
    for (final pending in _pendingSlices) {
      if (pending.fileId == fileId) {
        bytes += RealtimeBleStream._payloadBytesOf(pending.raw);
      }
    }
    return bytes;
  }
}
