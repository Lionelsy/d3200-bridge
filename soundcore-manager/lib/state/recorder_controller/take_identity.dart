part of '../recorder_controller.dart';

extension _RecorderControllerTakeIdentity on RecorderController {
  Future<void> _loadTakeIdentity() async {
    if (!_takeIdentity.enabled) return;
    await _takeIdentity.load();
    if (_takeIdentity.loadFailed) {
      stderr.writeln(
        '[MicMode] take identity journal failed to load; resume/delete '
        'disabled for this run',
      );
      return;
    }
    final restored = _takeIdentity.latestResumableAppTake();
    if (restored == null) return;
    _restoredTakeControlProven = false;
    _restoredTake = restored;
    // The restored identity already exists in the journal; a cold-start
    // inventory may supply its duration. `Duration.zero` keeps the
    // binding-time gate from rejecting every run before the first live edge.
    _takeBoundAtElapsed ??= Duration.zero;
    // Do not clear a token this process already minted (it cannot happen on
    // the startup path, but a test seam may inject a loaded store late).
    _takeToken ??= restored.token;
    if (restored.token > _lastTakeToken) _lastTakeToken = restored.token;
    stderr.writeln(
      '[MicMode] restored take ${restored.token} file=${restored.fileId} '
      'phase=${restored.phase.name} device=${restored.deviceSerial ?? "-"}',
    );
  }

  String _recordingKey({int? fileId, String? path}) {
    final id = fileId ?? (path == null ? null : fileIdFromPath(path));
    return id == null ? 'path:$path' : 'file:$id';
  }

  _RecordingSession? _sessionForReference(RecordingReference ref) {
    if (ref.sessionId != null) return _recordingSessions[ref.sessionId];
    final id =
        ref.fileId ?? (ref.path == null ? null : fileIdFromPath(ref.path!));
    for (final session in _recordingSessions.values.toList().reversed) {
      if (id != null && session.fileId == id ||
          ref.path != null && session.path == ref.path) {
        return session;
      }
    }
    return null;
  }

  String _recordingDateTitle(int id) {
    final date = DateTime.fromMillisecondsSinceEpoch(id * 1000);
    String pad(int value) => value.toString().padLeft(2, '0');
    return '${date.year}/${pad(date.month)}/${pad(date.day)} ${pad(date.hour)}:${pad(date.minute)}';
  }

  /// Whether the local/device file behind [id]/[path] is still owned by an
  /// active take. A paused take counts as active: the device still holds it
  /// open, so delete/download/export/playback must stay refused. A dropped
  /// App take counts too: until a probe/stop confirms the device state, its
  /// local mirror is the only copy and must stay locked like a paused take.
  bool _isRecordingAudioLocked(int? id, String? path) {
    final current = _currentRecording;
    final matches =
        current != null &&
        ((id != null && current.fileId == id) ||
            (path != null && current.path == path));
    final unknownTake = deviceTakeMayBeOpen && matches;
    return matches &&
            (recording ||
                recordingPaused ||
                realtimeState.active ||
                current.finalizing ||
                unknownTake) ||
        (id != null && recording && realtimeState.fileId == id) ||
        _finalizingRecordings.containsKey(_recordingKey(fileId: id, path: path));
  }

  void _requireFinishedRecording(String path) {
    if (_isRecordingAudioLocked(fileIdFromPath(path), path)) {
      throw StateError(M.errorSaveThenRetry.text(AppL10n.current));
    }
  }

  void _bindCurrentRecording({int? fileId, String? path}) {
    final session = _currentRecording;
    if (session == null) return;
    final take = _appTake;
    // A stale resumed pre-start file can become live before this start's own
    // file (the device left the previous take open). Never let it claim the
    // new session; the announced App file will bind when its stream starts.
    if (session.fileId == null) {
      if (fileId != null && take != null && !_isBoundTakeFile(take, fileId)) {
        return;
      }
      session.fileId = fileId ?? (path == null ? null : fileIdFromPath(path));
    } else if (fileId != null && fileId != session.fileId) {
      // A previous take can finish asynchronously after the next one starts.
      // The one exception is a session that was bound to a background file
      // before the real App file became live: retarget it exactly once.
      final retarget =
          take != null &&
          !_isBoundTakeFile(take, session.fileId!) &&
          _isBoundTakeFile(take, fileId);
      if (!retarget) return;
      session.fileId = fileId;
    }
    if (path != null) session.path = path;
  }

  /// Pins the App take to the first live file the realtime stream reports.
  ///
  /// Binding only at `done` was too late: when a take's 1A0A was lost, a later
  /// device-key take could be claimed by the stale token (and inherit its
  /// `appStopRequested`). A different live file therefore retires the token
  /// immediately; it must never be re-bound to another take.
  void _bindAppTakeOnRealtimeActive(int fileId) {
    final take = _appTake;
    if (take == null) return;
    final boundId = take.fileId;
    if (boundId == fileId) {
      // A reconnect clears the binding time but leaves the App take pinned to
      // its file. This live edge is the new in-process binding: an inventory
      // requested before it must not supply this take's duration.
      _takeBoundAtElapsed ??= _deleteClock.elapsed;
      return;
    }
    if (boundId != null) {
      _dropAppTake(
        reason: 'App take was bound to $boundId',
        phase: TakePhase.superseded,
        fileId: fileId,
      );
      return;
    }
    // A file this App take cannot have created (pre-start snapshot or an id
    // dated before the App start) is a background/backlog stream. It never
    // consumes the token: the D3200 can resume that stale file *before* its
    // post-start `1A06` names the file this App created, so the token must
    // wait for the announcement instead of retiring on the first background
    // frame. Once a background file was seen, only an announced file may bind
    // (a merely plausible later file could be a device-key take).
    if (_isBackgroundTakeFile(take, fileId)) {
      take.sawBackgroundFile = true;
      stderr.writeln(
        take.announcedFileId != null
            ? '[MicMode] keep App take for announced file '
                  '${take.announcedFileId}: background $fileId'
            : '[MicMode] keep App take: waiting for 1A06 after background '
                  '$fileId',
      );
      return;
    }
    if (!_isBoundTakeFile(take, fileId)) {
      final announced = take.announcedFileId;
      _dropAppTake(
        reason: announced != null
            ? 'not announced App file $announced'
            : take.sawBackgroundFile
            ? 'not announced after background'
            : 'not plausible for App take',
        phase: TakePhase.superseded,
        fileId: fileId,
      );
      return;
    }
    take.fileId = fileId;
    take.fileIdWasPreExisting = take.preExistingAnnouncedIds.contains(fileId);
    _takeBoundAtElapsed ??= _deleteClock.elapsed;
    _claimAsrFileOwner(fileId, take.token);
    stderr.writeln('[MicMode] App take bound to live file $fileId');
    _flushPreservedTranscriptForFile(take.token, fileId);
    // fileId 在这里钉住后补发给 AsrService（仅本地标注；协议无中途 bind），
    // final 才能按 file 落库。
    _notifyAsrFileBound(take.token, fileId);
  }

  /// Records the file id announced by `1A06` after this App's start.
  ///
  /// Only a plausible file (newer than the start, not in the pre-start
  /// inventory) can become the App take's candidate. A stale resumed file is
  /// never recorded here; it must not consume the token.
  void _recordAnnouncedFileForAppTake(int? fileId, {int? rxSeq}) {
    final take = _appTake;
    if (take == null || fileId == null || fileId <= 0) return;
    // Only the first announcement after `01` may bind. A replayed pre-start
    // 1A06 that was received before the start command is rejected by rxSeq; a
    // fake/test without receive order relies on this being the first call.
    if (take.announcedFileId != null) return;
    if (rxSeq != null && rxSeq <= _takeRxBaseline) return;
    if (!_isAnnouncedTakeCandidate(take, fileId)) return;
    if (take.preStartIds.contains(fileId)) {
      // The id existed before the start. The device may be replaying the old
      // background file or reusing the id; the announcement alone cannot prove
      // which. Record it as pre-existing (never resumable/deletable) but do not
      // consume the one post-start announcement slot: the real new file's 1A06
      // may still follow.
      take.preExistingAnnouncedIds.add(fileId);
      stderr.writeln(
        '[MicMode] post-start 1A06 names pre-start file $fileId; '
        'ownership stays unproven',
      );
      return;
    }
    take.announcedFileId ??= fileId;
    _claimAsrFileOwner(fileId, take.token);
    // The post-start `1A06` is the device's own statement that this is the
    // take's file; an inventory requested before it belongs to the previous
    // take's transport and must not supply this take's duration.
    _takeBoundAtElapsed ??= _deleteClock.elapsed;
  }

  /// Whether [fileId] can be pinned to this App take.
  ///
  /// A file named by the post-start `1A06` is accepted by identity even when
  /// its device-clock timestamp is slightly before `startedAt`, because the
  /// D3200 RTC runs behind the Mac (observed ~2 s) and file ids are whole
  /// seconds. After a background resume was seen, only that announcement may
  /// bind: an unannounced later file could belong to a device-key take.
  bool _isBoundTakeFile(_AppTake take, int fileId) {
    if (take.announcedFileId == fileId) return true;
    if (take.sawBackgroundFile) return false;
    return _isPlausibleTakeFile(take, fileId);
  }

  /// Whether [fileId] is an older/background stream rather than this take.
  ///
  /// Covers both the pre-start inventory and files whose device timestamp
  /// predates the App start. The announced file is never background even if
  /// its RTC-derived id looks slightly old.
  bool _isBackgroundTakeFile(_AppTake take, int fileId) {
    if (fileId <= 0) return false;
    if (take.announcedFileId == fileId) return false;
    if (take.preStartIds.contains(fileId)) return true;
    final fileDate = OfflineFileEntry(
      fileId: fileId,
      sizeBytes: 0,
    ).fileIdAsDate;
    if (fileDate == null) return false;
    final startSecond = DateTime.fromMillisecondsSinceEpoch(
      (take.startedAt.millisecondsSinceEpoch ~/ 1000) * 1000,
    );
    return fileDate.isBefore(startSecond);
  }

  /// Admission window for the `1A06` that follows this App's start command.
  ///
  /// The announcement itself proves ownership; this only rejects a clearly
  /// older file that happened to be announced/replayed after the start. The
  /// window covers the measured device RTC lag plus second truncation without
  /// letting a long-finished backlog take claim the new session.
  bool _isAnnouncedTakeCandidate(_AppTake take, int fileId) {
    if (fileId <= 0) return false;
    // A pre-start id is no longer rejected outright: the post-start 1A06 is
    // the device's statement that this id is the current transport. It is
    // accepted only as the first announcement and is flagged
    // `fileIdWasPreExisting`, which drops resume/delete ownership.
    final fileDate = OfflineFileEntry(
      fileId: fileId,
      sizeBytes: 0,
    ).fileIdAsDate;
    if (fileDate == null) return false;
    const deviceClockSkewAllowance = Duration(seconds: 5);
    return !fileDate.isBefore(
      take.startedAt.subtract(deviceClockSkewAllowance),
    );
  }

  /// Whether [fileId] could be the device file this App take created.
  ///
  /// A device `fileId` is a whole-second timestamp while [take.startedAt]
  /// keeps milliseconds, so both are compared at second granularity (a file
  /// created at 12:00:00 belongs to a take started at 12:00:00.900). There is
  /// deliberately no multi-second tolerance: older files are background takes.
  bool _isPlausibleTakeFile(_AppTake take, int fileId) {
    if (fileId <= 0) return false;
    if (take.preStartIds.contains(fileId)) return false;
    final fileDate = OfflineFileEntry(
      fileId: fileId,
      sizeBytes: 0,
    ).fileIdAsDate;
    if (fileDate == null) return false;
    final startSecond = DateTime.fromMillisecondsSinceEpoch(
      (take.startedAt.millisecondsSinceEpoch ~/ 1000) * 1000,
    );
    return !fileDate.isBefore(startSecond);
  }

  /// Retires the in-memory App take and records why.
  ///
  /// A token that still belongs to this take is cleared together with the
  /// resume hint, so a later live start cannot echo a stale identity. When
  /// [clearToken] is false (a normal pause final) the token stays for the
  /// pause→resume path while the journal records `paused`.
  void _dropAppTake({
    required String reason,
    required TakePhase phase,
    int? fileId,
    String? exactPath,
    bool clearToken = true,
  }) {
    final take = _appTake;
    if (take == null) return;
    _appTake = null;
    _appTakeStarted = false;
    _resumeHint = null;
    if (_takeToken == take.token && clearToken) {
      _rememberRetiredPreStartIds(take.token, take: take);
      _takeToken = null;
      _clearAttemptBackgroundSink();
    }
    if (clearToken && _pausedAppTakeMemo?.token == take.token) {
      _pausedAppTakeMemo = null;
    }
    _journalTake(
      token: take.token,
      owner: TakeOwner.app,
      phase: phase,
      fileId: fileId ?? take.fileId,
      startedAt: take.startedAt,
      preStartIds: take.preStartIds,
      exactPath: exactPath,
      fileIdWasPreExisting: take.fileIdWasPreExisting,
      identityUnproven: take.identityUnproven,
    );
    stderr.writeln('[MicMode] drop App take ${take.token}: $reason');
  }

  /// Replaces every `_appTake = null` discard branch.
  void _dropAppTakeForDeviceBoundary({
    required String reason,
    int? fileId,
    bool clearToken = true,
  }) {
    final take = _appTake;
    _pausedAppTakeMemo = null;
    _clearAppDeviceTakeOpenForCurrentDevice();
    if (take == null) return;
    _dropAppTake(
      reason: reason,
      phase: TakePhase.superseded,
      fileId: fileId,
      clearToken: clearToken,
    );
  }

  /// Ends a device/background session token.
  void _finishNonAppToken(int token) {
    if (token >= 0) return;
    _journalTake(
      token: token,
      owner: _ownerForToken(token),
      phase: TakePhase.finalized,
      fileId: _deviceReportedFileId,
      startedAt: _takeIdentity.identityForToken(token)?.startedAt,
    );
    _sessionTokenOwners.remove(token);
    // Retire the attempt's background sink record only when it is *this*
    // token: a newer attempt may already have minted and recorded its own.
    if (_attemptBackgroundSink?.token == token) _clearAttemptBackgroundSink();
    if (_takeToken == token) {
      _rememberRetiredPreStartIds(token);
      _takeToken = null;
    }
  }

  /// Ends whatever session token is current when no `_AppTake` owns it.
  ///
  /// A positive token is a probe-timeout App start: it still becomes a
  /// terminal App identity (resume/delete stay impossible without `_AppTake`).
  /// A device take that starts over an App stop still waiting for its status 0
  /// passes [phase] `superseded`: that stop was never confirmed, so the orphan
  /// did not reach a final proof and must not look like one.
  void _finishOrphanToken(
    int token, {
    TakePhase phase = TakePhase.finalized,
    int? fileId,
  }) {
    if (token < 0) {
      _finishNonAppToken(token);
      return;
    }
    _journalTake(
      token: token,
      owner: TakeOwner.app,
      phase: phase,
      fileId: fileId ?? _deviceReportedFileId,
      startedAt: _takeIdentity.identityForToken(token)?.startedAt,
    );
    _sessionTokenOwners.remove(token);
    if (_takeToken == token) {
      _rememberRetiredPreStartIds(
        token,
        startedAt: _takeIdentity.identityForToken(token)?.startedAt,
      );
      _takeToken = null;
      _clearAttemptBackgroundSink();
    }
  }

  /// Adopts a device take that started while an App stop was still awaiting
  /// its status 0.
  ///
  /// A probe-timeout App start has no `_AppTake`, so the ordinary
  /// `appStopRequested` boundary cannot classify that take. The App stop's
  /// 2 s fallback captured the old token, so this mints the device token and
  /// calls [_resetTakeScopedLatches], which bumps `_stopFallbackGeneration`
  /// and makes that timer a no-op. The App token never had delete ownership on
  /// this path, and the new device token inherits none; the orphan is journaled
  /// as `superseded` and can never create a delete candidate.
  ///
  /// [fileId] is the `1A06` file when that frame arrives first; a `0x18/82`
  /// status 1 carries none, so the cold arm is created for that order.
  /// [startedAt] is the stop request time, the earliest possible start of the
  /// new take; the RTC gate therefore cannot reject a file the new take
  /// created, while the pre-start snapshot rejects the file that just stopped.
  void _adoptDeviceTakeAfterAppStop({
    required int? fileId,
    required DateTime startedAt,
  }) {
    final orphanToken = _takeToken;
    // Snapshot before the orphan is dropped: its file, the App take's
    // pre-start inventory and the current observation all predate this take.
    final preStartIds = _coldPreStartSnapshot();
    if (orphanToken != null) {
      _finishOrphanToken(
        orphanToken,
        phase: TakePhase.superseded,
        fileId: fileId ?? _lastStoppedFileId,
      );
    }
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
      fileId: fileId,
      startedAt: startedAt,
    );
    // The previous take's pause claim, live-evidence latch, App pause
    // epoch and 2 s stop fallback all end here.
    _resetTakeScopedLatches();
    // `_resetTakeScopedLatches` clears the App-stop wait; the idempotency
    // latch is re-established for the take that now owns the device.
    _stopDeviceTakeToken = deviceToken;
    if (fileId == null) {
      _deviceColdKickArm = _DeviceColdKickArm(
        token: deviceToken,
        owner: TakeOwner.device,
        armedAt: _deleteClock.elapsed,
        takeStartedAt: startedAt,
        preStartIds: preStartIds,
      );
    }
    stderr.writeln(
      '[MicMode] adopt device take after App stop: token $deviceToken '
      'file ${fileId ?? "-"}',
    );
  }

  /// File the positive [token] is held for when no in-memory App take owns it.
  ///
  /// Only the long-pause memo and the journal-restored take hold such a token,
  /// and both name the file they belong to. A probe-timeout start holds nothing
  /// and yields null: its first file cannot be told from a device-button take.
  int? _heldTakeFileFor(int token) {
    if (token <= 0) return null;
    final memo = _pausedAppTakeMemo;
    if (memo != null && memo.token == token) return memo.fileId;
    final restored = _restoredTake;
    if (restored != null && restored.token == token) return restored.fileId;
    return null;
  }

  /// Replaces a held App take (positive token, no `_AppTake`) with the device
  /// take that superseded it while its stop was not observed.
  ///
  /// This is a take boundary: every live-start attempt bound to the held token
  /// is invalidated, and a queued request for that token is dropped, so a stale
  /// attempt parked on an await cannot resume afterwards and open the held file
  /// fresh under the superseded token. The held take ends as `superseded` (so
  /// the journal cannot offer it again and nothing here can create delete
  /// ownership) and the new take gets a device token: no control proven for the
  /// held take can reach it. The adopting file is never in the new take's
  /// pre-start ledger (it is this take's own first live file); the held file is
  /// recorded explicitly as pre-start.
  void _adoptDeviceTakeOverHeldTake({
    required int fileId,
    required int heldFileId,
  }) {
    final heldToken = _takeToken;
    _liveStartGeneration++;
    if (_liveStartQueuedToken == heldToken) {
      _liveStartQueuedFileId = null;
      _liveStartQueuedToken = null;
    }
    // Snapshot before the held take is retired: its file and the current
    // observation predate the take replacing it. The adopting file is this
    // take's own first live file even when a page or the in-flight start
    // already recorded it, so it never joins the new take's ledger; the held
    // file is added explicitly for a holder without an in-memory recording.
    final preStartIds = _coldPreStartSnapshot(extra: <int?>[heldFileId])
      ..remove(fileId);
    if (heldToken != null) {
      _finishOrphanToken(
        heldToken,
        phase: TakePhase.superseded,
        fileId: heldFileId,
      );
    }
    if (_pausedAppTakeMemo?.token == heldToken) _pausedAppTakeMemo = null;
    if (heldToken != null && _restoredTake?.token == heldToken) {
      _restoredTake = null;
    }
    _invalidateControlProof();
    _clearAppDeviceTakeOpenForCurrentDevice();
    _resumeHint = null;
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
      fileId: fileId,
    );
    // The held take's pause claim, live-evidence latch, App pause epoch and
    // stop fallback end with it.
    _resetTakeScopedLatches();
    stderr.writeln(
      '[MicMode] device take $fileId replaces held take $heldFileId: '
      'token $deviceToken',
    );
  }

  /// Whether this App take (or a restored one) can own [fileId].
  ///
  /// A restored identity is weaker proof: it needs a paused phase or a device
  /// report of the same file with a compatible transport duration. Otherwise
  /// the caller mints a device/background token and opens fresh.
  bool _appClaimsFile(int? fileId) {
    final take = _appTake;
    if (take != null &&
        !take.appStopRequested &&
        (fileId == null ||
            take.fileId == fileId ||
            take.announcedFileId == fileId ||
            _isBoundTakeFile(take, fileId))) {
      return true;
    }
    final restored = _restoredTake;
    if (restored == null || fileId == null) return false;
    if (_takeToken != restored.token) return false;
    if (restored.fileId != fileId) return false;
    if (!restored.canResume) return false;
    // The advisory duration must have been observed for *this* file in the
    // current transport generation; a value inherited from the previous take
    // (or left in the cache by a late page) is not evidence about this file.
    final currentDuration = _advisoryDurationFor(fileId);
    if (restored.phase == TakePhase.paused) {
      // A restored pause needs current evidence: the device must still report
      // this exact file, and a known duration may not have moved backwards
      // (growth across the pause is expected).
      return _deviceReportsFile(fileId) == true &&
          !RecorderController._transportDurationMovedBackwards(
            restored.transportDurationMs,
            currentDuration,
          );
    }
    final durationMatches =
        restored.transportDurationMs == null ||
        currentDuration == null ||
        restored.transportDurationMs == currentDuration;
    return _deviceReportsFile(fileId) == true && durationMatches;
  }

  /// Device report of the current transport file, or null when unknown.
  ///
  /// Reads only the gated identity file id. A page/status that was rejected
  /// (old transport generation, before the take was bound, or naming a file
  /// this take does not own) leaves this null instead of the raw device id:
  /// it may not veto an explicit resume of the file the take really owns,
  /// while an in-generation report of another file still answers `false`
  /// (fail closed).
  bool? _deviceReportsFile(int fileId) {
    final reported = _identityReportedFileId;
    if (reported == null) return null;
    return reported == fileId;
  }

  /// Advisory duration observed for [fileId] in the current take generation.
  ///
  /// Only a value written together with this file's identity in the current
  /// [_transportReportEpoch] is evidence. A cache left over from another file
  /// or an earlier take returns null (unknown), never a wrong value.
  int? _advisoryDurationFor(int? fileId) {
    if (fileId == null || fileId <= 0) return null;
    if (fileId != _identityReportedFileId) return null;
    if (_currentTransportDurationEpoch != _transportReportEpoch) return null;
    return _currentTransportDuration;
  }

  /// Whether [fileId] can be the device file of the current take.
  ///
  /// Only this take's own bindings count: the App take's bound/announced file,
  /// an explicitly restored identity, or the live sink's current file/token.
  /// The raw [_deviceReportedFileId] is deliberately not proof — it can be
  /// overwritten by a late page from the previous take.
  bool _takeOwnsTransportFile(int? fileId) {
    if (fileId == null || fileId <= 0) return false;
    final take = _appTake;
    if (take != null &&
        !take.appStopRequested &&
        (take.fileId == fileId || take.announcedFileId == fileId)) {
      return true;
    }
    final restored = _restoredTake;
    if (restored != null &&
        _takeToken == restored.token &&
        restored.fileId == fileId) {
      return true;
    }
    // A paused App take keeps its token but loses `_AppTake` (the stream's
    // pause settle drops delete ownership). The journal row for the *current*
    // token is still this take's own identity, so an observation of its file
    // belongs to it. A terminal row never owns anything.
    final token = _takeToken;
    if (token != null) {
      final known = _takeIdentity.identityForToken(token);
      if (known != null && !known.isTerminal && known.fileId == fileId) {
        return true;
      }
    }
    return _takeToken != null &&
        realtimeState.active &&
        realtimeState.fileId == fileId &&
        realtimeState.takeToken == _takeToken;
  }

  /// Records one current-transport observation for the raw device cache and,
  /// when it belongs to this take generation, for the identity/duration pair.
  ///
  /// The raw id is always written (it drives liveness/new-take detection), but
  /// only a generation that started after the take was bound may supply
  /// identity evidence. Duration is additionally limited to a file this take
  /// owns. A list requested for the previous take (its `status0` inventory) is
  /// stamped with the old generation and can therefore never rewrite the new
  /// take's duration; it also cannot veto an explicit resume.
  void _recordTransportObservation({
    required int fileId,
    required int? duration,
    required Duration startedAtElapsed,
    required int transportEpoch,
    required int connectionEpoch,
    required String? deviceId,
  }) {
    if (fileId <= 0) return;
    _deviceReportedFileId = fileId;
    if (transportEpoch != _transportReportEpoch) return;
    if (connectionEpoch != _connectionEpoch) return;
    if (!_ownershipMatchesCurrent(deviceId)) return;
    final boundAt = _takeBoundAtElapsed;
    if (boundAt == null || startedAtElapsed < boundAt) return;
    _setIdentityReportedFile(fileId);
    if (!_takeOwnsTransportFile(fileId)) return;
    _currentTransportDuration = duration;
    _currentTransportDurationEpoch = _transportReportEpoch;
  }

  /// Points the gated identity at [fileId], dropping the old duration pair.
  ///
  /// The duration belongs to the file named by [_identityReportedFileId]; when
  /// the identity moves to another file the old observation must not follow
  /// it (the next list refreshes it).
  void _setIdentityReportedFile(int fileId) {
    if (_identityReportedFileId == fileId) return;
    _identityReportedFileId = fileId;
    _currentTransportDuration = null;
    _currentTransportDurationEpoch = null;
  }

  /// Drops the current take's identity/duration observation.
  ///
  /// [advanceEpoch] is for a real take/link boundary: an in-flight inventory
  /// from the previous take must not be able to write its values afterwards.
  /// The cold-start arm is *not* part of this observation: it is take identity
  /// evidence and is cleared only by [_disarmColdKick] at explicit boundaries.
  void _clearTransportObservation({bool advanceEpoch = false}) {
    if (advanceEpoch) _transportReportEpoch++;
    _currentTransportDuration = null;
    _currentTransportDurationEpoch = null;
    _identityReportedFileId = null;
    _takeBoundAtElapsed = null;
  }

  /// Ends the one-shot cold-start inventory arm.
  ///
  /// A status frame or a rejected page must not disarm the only fallback a
  /// cold take has. Only explicit boundaries (status 0, a successful App stop,
  /// a link change, unbind, dispose, an App start or a new device-token mint)
  /// call this.
  void _disarmColdKick() {
    _deviceColdKickArm = null;
  }

  /// File ids that may never be the first live file of the current take.
  ///
  /// The arm is one-shot; [_coldTakePreStartLedger] is its durable per-token
  /// copy and is unioned with every id already known to predate this take.
  /// The snapshot is taken *before* a new file id is recorded for the take, so
  /// a legitimate new file is never excluded (excluding it would block the
  /// only self-rescue path after a failed live start).
  Set<int> _coldPreStartSnapshot({Iterable<int?> extra = const <int?>[]}) {
    // Ids carried from a take that finalized without ever reaching this mint:
    // the per-token ledger below may already be scoped to a token that is
    // gone, so the carry is the only durable copy.
    final ids = <int>{..._lastStoppedPreStartIds};
    final token = _takeToken;
    if (token != null && _coldTakePreStartToken == token) {
      ids.addAll(_coldTakePreStartLedger);
    }
    final arm = _deviceColdKickArm;
    if (arm != null) ids.addAll(arm.preStartIds);
    final take = _appTake;
    if (take != null) {
      ids.addAll(take.preStartIds);
      final takeFileId = take.fileId;
      if (takeFileId != null) ids.add(takeFileId);
      final announced = take.announcedFileId;
      if (announced != null) ids.add(announced);
    }
    void add(int? id) {
      if (id != null && id > 0) ids.add(id);
    }

    add(_currentRecording?.fileId);
    add(_deviceReportedFileId);
    add(_lastStoppedFileId);
    add(_liveStartQueuedFileId);
    add(_liveStartInFlightFileId);
    for (final id in extra) {
      add(id);
    }
    return ids;
  }

  /// Replaces (new token) or unions (same token) the cold pre-start ledger.
  ///
  /// A same-token call never overwrites the ledger with a smaller/empty set:
  /// the arm may already have been consumed, and losing an id would let that
  /// file kick on the next page.
  void _setColdTakePreStartIds(int token, Set<int> ids) {
    if (_coldTakePreStartToken == token) {
      _coldTakePreStartLedger = <int>{..._coldTakePreStartLedger, ...ids};
    } else {
      _coldTakePreStartToken = token;
      _coldTakePreStartLedger = <int>{...ids};
      // Every caller feeds this from a snapshot / App-start set, so the new
      // ledger owns the carried ids; keeping the carry alive would let them
      // outlive the window in which a same-id reuse is still plausible.
      _lastStoppedPreStartIds = const <int>{};
    }
  }

  /// Carries the pre-start ids of a retiring take until the next token's
  /// ledger/arm is established.
  ///
  /// Called immediately *before* a token is cleared (finalize, App start
  /// reset, unproven-App retirement), so the per-token ledger and one-shot arm
  /// are still readable. The take's own files (`take.fileId` /
  /// `take.announcedFileId`) are removed by identity: the next take must be
  /// able to reuse them. Every other id inside the device clock-skew window
  /// before the retired start is kept. There is deliberately no Mac-start
  /// upper bound: the device RTC may lead the Mac's, so a real pre-start id
  /// can be at or after the App start second (ADV④). The `start - skew` lower
  /// bound only drops ids that every later take's RTC gate would reject
  /// anyway; the carry is single-hop and is cleared when the next per-token
  /// ledger is established.
  void _rememberRetiredPreStartIds(
    int? token, {
    _AppTake? take,
    DateTime? startedAt,
    Iterable<int?> extra = const <int?>[],
  }) {
    final ids = <int>{};
    if (token != null) {
      ids.addAll(_coldPreStartIdsFor(token));
      final row = _takeIdentity.identityForToken(token);
      if (row != null) {
        ids.addAll(row.preStartIds);
        startedAt ??= row.startedAt;
      }
    }
    if (take != null) {
      ids.addAll(take.preStartIds);
      startedAt ??= take.startedAt;
    }
    for (final id in extra) {
      if (id != null && id > 0) ids.add(id);
    }
    // The retiring take's own files are the only ids a later take may
    // legitimately reuse in the same device second; remove them by identity.
    // There is no Mac-start upper bound: the device RTC may lead the Mac's,
    // so a real pre-start id can be >= the App start second (ADV④).
    if (take != null) {
      if (take.fileId != null) ids.remove(take.fileId);
      if (take.announcedFileId != null) ids.remove(take.announcedFileId);
    }
    if (ids.isEmpty) return;
    // A token without a journal row (identity store disabled) has no start
    // time; now is a safe substitute for the lower cutoff.
    final started = startedAt ?? _now();
    final cutoffSecond = (started
                .subtract(TakeIdentityPolicy.deviceClockSkewAllowance)
                .millisecondsSinceEpoch) ~/
            1000;
    final carried = <int>{
      for (final id in ids)
        // Lower bound only: an id older than the device clock-skew window
        // fails every later take's RTC gate anyway, and dropping it bounds
        // the carry.
        if (id >= cutoffSecond) id,
    };
    if (carried.isEmpty) return;
    _lastStoppedPreStartIds = <int>{
      ..._lastStoppedPreStartIds,
      ...carried,
    };
  }

  /// Arm/ledger union for [token] (empty when the token owns neither).
  ///
  /// The gate reads this instead of only the arm, so a page delivered after
  /// the one-shot arm was consumed still sees every pre-start id.
  Set<int> _coldPreStartIdsFor(int token) {
    final ids = <int>{};
    if (_coldTakePreStartToken == token) ids.addAll(_coldTakePreStartLedger);
    final arm = _deviceColdKickArm;
    if (arm != null && arm.token == token) ids.addAll(arm.preStartIds);
    return ids;
  }

  /// Whether a live stream state belongs to the current take.
  ///
  /// Used only for the pause-claim live-evidence latch: a late byte update
  /// from the previous take must not make a new take look live.
  bool _realtimeStateBelongsToCurrentTake(RealtimeStreamState s) {
    final token = s.takeToken;
    if (token != null) {
      if (token == _takeToken) return true;
      final take = _appTake;
      return take != null && token == take.token;
    }
    final fileId = s.fileId;
    if (fileId == null) return false;
    return fileId == _currentRecording?.fileId;
  }

  /// Whether a fresh open of [fileId] is proven to be a *new* take for that id
  /// (1A06/current transport, this App take, or a restored App token).
  ///
  /// The newest-file fallback list has no current-transport field; without
  /// this proof a fresh open must not retire the previous take's delete state.
  bool _streamFreshReuseIsProven(RealtimeStreamState s, int fileId) {
    final token = s.takeToken;
    if (token == null) return false;
    final take = _appTake;
    if (take != null && token == take.token) return true;
    if (_deviceReportedFileId == fileId) return true;
    if (token == _takeToken && token > 0) return true;
    return false;
  }

  /// Starts the live-session marker for the take that just began. Historical
  /// transcripts are read-only, so a session only tracks path/pause/finalize.
  void _beginNewLiveSession() {
    final previous = _currentRecording;
    if (previous != null) previous.finalizing = false;
    // A new take invalidates every ownership token that was scoped to the
    // previous one: the status-2 pause claim, the App's own pause marker, the
    // live-evidence latch and the 2 s stop fallback.
    _resetTakeScopedLatches();
    _sampleTakeBaseline();
    _currentSessionId =
        '${DateTime.now().microsecondsSinceEpoch}-${++liveSessionRevision}';
    _recordingSessions[_currentSessionId!] = _RecordingSession(
      _currentSessionId!,
    );
    notifyListeners();
  }

  /// Ends every latch/timer that was scoped to the previous take.
  ///
  /// A device-boundary token mint (a device-key start, or a device take that
  /// starts while the App's stop is still awaiting its status 0) is a new take
  /// even though it does not open a `_RecordingSession` through
  /// [_beginNewLiveSession]. Without this reset the previous take's confirmed
  /// pause epoch, live-evidence latch and 2 s App-stop fallback could authorize
  /// or end the new take.
  void _resetTakeScopedLatches() {
    _takeEpoch++;
    _takeLiveEvidenceEpoch = -1;
    _appPauseEpoch = -1;
    _takeStatusNamedToken = null;
    _takeStatusNamedFileId = null;
    _cancelPauseClaim();
    _stopFallbackGeneration++;
    // An App stop belongs to the take this reset ends: the next take owns the
    // device now, so its later status 0 must not be attributed to that stop.
    _clearAppStopWait();
    // A new take also ends the previous attempt's own background sink record.
    _clearAttemptBackgroundSink();
    // A take boundary is a level boundary: the hero must not keep showing the
    // previous take's window. The self-test treats a *different* take's
    // boundary as an interruption; its own boundary arrives before its token
    // is injected and is ignored there.
    _selfTest.onTakeBoundary(_takeToken);
    _liveLevelMeter.reset();
    _liveLevelTakeToken = null;
  }

  /// Snapshot the receive order for a new take.
  ///
  /// Both baselines are taken before the take's start command goes out, so a
  /// `device_info`/status frame received earlier but delivered later cannot be
  /// mistaken for the new take's state. `rxSeq` is the real ordering; the
  /// counter is the fallback for fake BLE implementations without it.
  void _sampleTakeBaseline() {
    _takeRxBaseline = _ble.rxSeq;
    _takeInfoBaseline = _deviceInfoPackets;
  }

  /// Monotonic, process-local take identity.
  ///
  /// Wall-clock milliseconds are the natural base (they keep logs readable and
  /// distinct across takes), but a clock rollback must never reuse an id: the
  /// previous value and the persisted `lastIssuedToken` are the lower bounds.
  int _mintTakeToken() {
    // A new App take owns the stream from here on: any background sink this
    // controller remembered for the previous attempt is no longer current.
    _clearAttemptBackgroundSink();
    final candidate = _now().millisecondsSinceEpoch;
    final floor = _takeIdentity.lastIssuedToken;
    final lower = floor > _lastTakeToken ? floor : _lastTakeToken;
    _lastTakeToken = candidate > lower ? candidate : lower + 1;
    _takeIdentity.noteIssuedToken(_lastTakeToken);
    _noteAsrTokenOrder(_lastTakeToken);
    return _lastTakeToken;
  }

  /// Negative token for a device-key or background session.
  ///
  /// A separate namespace keeps `null` reserved for "legacy/unknown" and makes
  /// `containsKey`/equality meaningful. Background and device tokens share the
  /// namespace; [_sessionTokenOwners] remembers which one minted it.
  ///
  /// A device token is a hard take boundary (a device-key/foreign take, or a
  /// new file for an existing App take): it advances the transport generation,
  /// ends the previous cold-start arm and records this take's pre-start ids in
  /// the per-token ledger. [preStartIds] must be snapshotted by the caller
  /// before it drops the identity this take replaces; when omitted, the
  /// current state is snapshotted here. A background token is not a new take —
  /// it only opens the old file locally while the App take is still waiting
  /// for its own file — so it must not invalidate an in-flight list or touch
  /// the cold ledger.
  int _mintDeviceToken({required TakeOwner owner, Set<int>? preStartIds}) {
    // Every new device/background token supersedes the previous attempt's
    // remembered background sink; [_mintBackgroundTokenForAttempt] records the
    // token it mints *after* this clear.
    _clearAttemptBackgroundSink();
    Set<int>? coldPreStartIds;
    if (owner == TakeOwner.device) {
      coldPreStartIds = preStartIds ?? _coldPreStartSnapshot();
      _clearTransportObservation(advanceEpoch: true);
      _disarmColdKick();
    }
    final next = _takeIdentity.lastDeviceToken - 1;
    final token = next < 0 ? next : -1;
    _takeIdentity.noteDeviceToken(token);
    _noteAsrTokenOrder(token);
    _sessionTokenOwners[token] = owner;
    while (_sessionTokenOwners.length > 16) {
      _sessionTokenOwners.remove(_sessionTokenOwners.keys.first);
    }
    if (coldPreStartIds != null) {
      _setColdTakePreStartIds(token, coldPreStartIds);
    }
    return token;
  }

  /// Mints the background token for [fileId] and, while no take token owns the
  /// stream, remembers it as this attempt's own sink together with the
  /// pre-start carry ([_lastStoppedPreStartIds]).
  ///
  /// The record is set after the mint because [_mintDeviceToken] clears it on
  /// entry. Every background mint during the same retired-take window inherits
  /// the carry (the unproven `1A06` sink and any later fresh open), so a
  /// carried id cannot be kicked by any of this window's sinks; a non-carried
  /// id — the attempt's next real file — still can. A later take token makes
  /// the record inert (the getter requires `_takeToken == null`), and every
  /// mint/clear boundary retires it.
  int _mintBackgroundTokenForAttempt(int fileId) {
    final token = _mintDeviceToken(owner: TakeOwner.background);
    if (_takeToken == null) {
      _attemptBackgroundSink = (
        token: token,
        fileId: fileId,
        preStartIds: <int>{..._lastStoppedPreStartIds},
      );
    }
    return token;
  }

  TakeOwner _ownerForToken(int token) {
    if (token > 0) return TakeOwner.app;
    return _sessionTokenOwners[token] ??
        _takeIdentity.identityForToken(token)?.owner ??
        TakeOwner.device;
  }

  TakeIdentity _takeIdentityFor({
    required int token,
    required TakeOwner owner,
    required TakePhase phase,
    int? fileId,
    DateTime? startedAt,
    Set<int> preStartIds = const <int>{},
    String? exactPath,
    bool fileIdWasPreExisting = false,
    bool identityUnproven = false,
    int? transportDurationMs,
  }) {
    // `currentTransportDuration` is advisory and a missing list field parses
    // as 0; only a positive value is a real observation. `0` and `null` both
    // mean "unknown" and are persisted as `null` (never as a zero duration).
    //
    // Boundary writes (`preparing`/`starting`) never inherit the cache: it can
    // still name the previous take's file after a late list page, and a take
    // that has only just begun has no current transport yet. Other phases may
    // use it only when it was observed for the file being journaled in the
    // current transport generation; a value from another file id, another
    // take epoch, or before the take was bound is not this identity's own
    // observation. An identity without a file id (a pause that arrived before
    // any binding) has no proof either. All of them stay unknown.
    final boundaryWrite =
        phase == TakePhase.preparing || phase == TakePhase.starting;
    final inheritedDuration = boundaryWrite
        ? null
        : _advisoryDurationFor(fileId);
    final rawDuration = transportDurationMs ?? inheritedDuration;
    final duration = rawDuration == null || rawDuration <= 0
        ? null
        : rawDuration;
    // A non-App identity is never proof of App ownership. A device take may
    // keep its own `paused` row proven only when the journal for this token
    // already recorded that the take reached a live edge; a pause before the
    // first live edge, a missing/damaged row or an owner mismatch stays
    // fail-closed. Background takes never become resumable, and App writes are
    // unchanged.
    var unproven = identityUnproven;
    if (owner == TakeOwner.background &&
        (phase == TakePhase.starting || phase == TakePhase.paused)) {
      unproven = true;
    } else if (owner == TakeOwner.device && phase == TakePhase.paused) {
      // Only read the journal on this rare phase; the 50 Hz live write must
      // not pay for an extra scan.
      final stored = _takeIdentity.identityForToken(token);
      unproven =
          unproven ||
          _takeIdentity.loadFailed ||
          stored?.owner != TakeOwner.device ||
          stored?.liveObserved != true;
    }
    return TakeIdentity(
      token: token,
      fileId: fileId,
      owner: owner,
      phase: phase,
      startedAt: startedAt ?? _now(),
      updatedAt: _now(),
      deviceSerial: _currentOwnershipId,
      transportDurationMs: duration,
      preStartIds: preStartIds,
      exactPath: exactPath,
      fileIdWasPreExisting: fileIdWasPreExisting,
      liveObserved: phase == TakePhase.live,
      identityUnproven: unproven,
    );
  }

  void _journalTake({
    required int token,
    required TakeOwner owner,
    required TakePhase phase,
    int? fileId,
    DateTime? startedAt,
    Set<int> preStartIds = const <int>{},
    String? exactPath,
    bool fileIdWasPreExisting = false,
    bool identityUnproven = false,
    int? transportDurationMs,
    bool rollbackFailedStop = false,
  }) {
    if (!_takeIdentity.enabled) return;
    final identity = _takeIdentityFor(
      token: token,
      owner: owner,
      phase: phase,
      fileId: fileId,
      startedAt: startedAt,
      preStartIds: preStartIds,
      exactPath: exactPath,
      fileIdWasPreExisting: fileIdWasPreExisting,
      identityUnproven: identityUnproven,
      transportDurationMs: transportDurationMs,
    );
    final changed = rollbackFailedStop
        ? _takeIdentity.rollbackFailedStop(identity)
        : _takeIdentity.record(identity);
    // Edge-only: the store drops repeated facts, so a 50 Hz live write does
    // not schedule a disk write/flush per slice.
    if (changed) unawaited(_drainTakeIdentity());
  }

  Future<void> _journalTakeNow({
    required int token,
    required TakeOwner owner,
    required TakePhase phase,
    int? fileId,
    DateTime? startedAt,
    Set<int> preStartIds = const <int>{},
    String? exactPath,
    bool fileIdWasPreExisting = false,
    bool identityUnproven = false,
    int? transportDurationMs,
  }) async {
    if (!_takeIdentity.enabled) return;
    _takeIdentity.record(
      _takeIdentityFor(
        token: token,
        owner: owner,
        phase: phase,
        fileId: fileId,
        startedAt: startedAt,
        preStartIds: preStartIds,
        exactPath: exactPath,
        fileIdWasPreExisting: fileIdWasPreExisting,
        identityUnproven: identityUnproven,
        transportDurationMs: transportDurationMs,
      ),
    );
    await _drainTakeIdentity();
  }

  Future<void> _drainTakeIdentity() async {
    if (!_takeIdentity.enabled) return;
    try {
      await _takeIdentity.flush().timeout(RecorderController._takeIdentityWriteBudget);
      _identityWriteFailures = 0;
    } catch (error) {
      _identityWriteFailures++;
      logAppError('take identity journal flush failed', error);
    }
  }

  /// Ask the device whether it is already recording.
  ///
  /// Returns `true`/`false` when a `device_info` that arrived after the request
  /// answered, and `null` when the write failed, the packet never came or the
  /// answer was unusable. Only `false` creates an `_AppTake`.
  Future<bool?> _probeDeviceRecording() async {
    if (!_ble.isConnected) return null;
    final probe = Completer<bool?>();
    try {
      // Capture the BLE receive order *before* the request goes out. A
      // `device_info` that was already received (even if its stream event is
      // processed later) has `rxSeq <= baseline` and can never answer this
      // probe. A response received after the request has a larger sequence.
      _startProbeRxBaseline = _ble.rxSeq;
      // The counter fallback only serves BLE implementations/fakes that do not
      // stamp `rxSeq` (production `BleService` always does). It must be armed
      // *before* the write: the shared wire arbiter completes the write future
      // a microtask later than the old future chain did, so a packet delivered
      // while that future is completing would otherwise be processed before
      // this method could arm the fallback. The rxSeq check above remains the
      // real freshness guard.
      _startProbeFallbackBaseline = _deviceInfoPackets;
      _startProbeFallbackArmed = true;
      _startProbe = probe;
      final sent = await _sendChecked(DeviceCommands.getDeviceInfo());
      if (!sent) return null;
      // From here on, only a newly processed no-rxSeq packet may answer it. A
      // packet that already answered during the write completed the probe.
      _startProbeFallbackBaseline = _deviceInfoPackets;
      final result = await probe.future.timeout(
        deviceStartProbeTimeout,
        onTimeout: () => null,
      );
      // A fresh "not recording" answer is proof the device is idle again.
      if (result == false) _clearDeviceTakeMayBeOpenForCurrentDevice();
      return result;
    } catch (_) {
      return null;
    } finally {
      _startProbeFallbackArmed = false;
      if (identical(_startProbe, probe)) _startProbe = null;
    }
  }
}
