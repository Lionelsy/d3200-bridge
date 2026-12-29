part of '../recorder_controller.dart';

extension _RecorderControllerFileTransport on RecorderController {
  /// Whether an inventory generation may start a live session.
  ///
  /// Normal takes keep the original generation gates: the request must belong
  /// to this transport/link/device and must have been issued after the take was
  /// bound. A `status0` or delete-confirmation inventory can name the previous
  /// take's file even after the new take exists and is never allowed to kick.
  /// Device-key cold starts have no binding yet; only the one `autoRealtime`
  /// request armed at the device-token mint may supply the first file, and only
  /// while the take is still file-less and not live. The list trailer must name
  /// a file whose RTC timestamp is compatible with the take start; the
  /// `files.first` fallback is never used on this path.
  bool _fileListRunMayKick(_FileListRun run, OfflineFileList list) {
    if (run.suspect) return false;
    if (run.origin == 'status0' || run.origin.startsWith('deleteConfirm')) {
      return false;
    }
    if (run.transportEpoch != _transportReportEpoch) return false;
    if (run.connectionEpoch != _connectionEpoch) return false;
    if (!_ownershipMatchesCurrent(run.deviceId)) return false;
    if (run.requestedToken != _takeToken) return false;

    // Only a sink owned by *this* take may fast-path a page: a sink left
    // active by a replaced take must fall through to the pre-start/arm
    // gates.
    final liveFileId =
        _liveSinkOwnedByCurrentTake ? realtimeState.fileId : null;
    final curr = list.currentTransportTimestamp;
    if (liveFileId != null) {
      // A completed inventory may only target the file the live sink already
      // owns. A late page from the previous take must not supersede it; a
      // genuinely newer file has its own `1A06` path.
      return curr != null && curr > 0 && curr == liveFileId;
    }

    final boundAt = _takeBoundAtElapsed;
    if (boundAt != null) {
      return run.requestedAtElapsed >= boundAt;
    }

    if (run.origin != 'autoRealtime') return false;
    final arm = _deviceColdKickArm;
    if (arm == null) return false;
    if (arm.owner != TakeOwner.device) return false;
    if (arm.token != _takeToken) return false;
    if (_ownerForToken(arm.token) != TakeOwner.device) return false;
    if (_appTake != null) return false;
    if (_liveSinkOwnedByCurrentTake) return false;
    if (run.requestedToken != arm.token) return false;
    if (run.requestedAtElapsed < arm.armedAt) return false;
    if (curr == null || curr <= 0) return false;
    // A file that existed before this take (App pre-start inventory, or the
    // App take this device boundary replaced) is never its first live file,
    // even when its RTC timestamp is still inside the clock-skew tolerance.
    // This is checked before the RTC gate and against the ledger as well: the
    // one-shot arm may already have been consumed by an earlier request.
    if (_coldPreStartIdsFor(arm.token).contains(curr)) return false;
    if (!RecorderController._fileIdFitsTakeStart(curr, arm.takeStartedAt)) return false;
    final guard = _currentTakeKickGuardId();
    if (guard != null && curr < guard) return false;
    return true;
  }

  /// Lowest file id the current take may still switch to.
  ///
  /// The live sink, an in-flight live-start request, the queued request and
  /// the current token's non-terminal journal row are all evidence that this
  /// take already owns a file. A page naming an older id is therefore a
  /// stale/background page. The queued and in-flight targets are scoped to
  /// the token that requested them: a target from the previous take must not
  /// block a newer take's lower file id.
  int? _currentTakeKickGuardId() {
    int? guard;
    final live = _liveSinkOwnedByCurrentTake ? realtimeState.fileId : null;
    if (live != null && live > 0) guard = live;
    final queued = _liveStartQueuedFileId;
    if (queued != null &&
        queued > 0 &&
        _liveStartQueuedToken == _takeToken &&
        (guard == null || queued > guard)) {
      guard = queued;
    }
    // The queued id is cleared before the drain awaits the start, so the
    // in-flight target is the only guard evidence during the write. It is
    // scoped to the token that requested it: a start still settling from a
    // previous take must not block a newer take's (lower) file id.
    final inFlight = _liveStartInFlightFileId;
    if (inFlight != null &&
        inFlight > 0 &&
        _liveStartInFlightToken == _takeToken &&
        (guard == null || inFlight > guard)) {
      guard = inFlight;
    }
    final token = _takeToken;
    if (token != null) {
      final known = _takeIdentity.identityForToken(token);
      final fileId = known?.fileId;
      if (known != null &&
          !known.isTerminal &&
          fileId != null &&
          fileId > 0 &&
          (guard == null || fileId > guard)) {
        guard = fileId;
      }
    }
    return guard;
  }

  /// Whether a requested inventory page still belongs to the current take.
  ///
  /// Runs are stamped at request enqueue time. A request issued before a new
  /// take/link minted must not overwrite the new take's `lastList` or identity
  /// afterwards. While live, the trailer must name the live file; before live,
  /// an old id below the current-take guard is rejected. Pages that fail this
  /// check are still merged into the inventory but mark the run suspect.
  bool _pageFitsCurrentTake(_FileListRun run, OfflineFileList list) {
    if (run.connectionEpoch != _connectionEpoch) return false;
    if (!_ownershipMatchesCurrent(run.deviceId)) return false;
    if (run.transportEpoch != _transportReportEpoch) return false;
    if (run.requestedToken != _takeToken) return false;
    final live = _liveSinkOwnedByCurrentTake ? realtimeState.fileId : null;
    final curr = list.currentTransportTimestamp;
    if (live != null) {
      return curr != null && curr > 0 && curr == live;
    }
    final guard = _currentTakeKickGuardId();
    if (guard != null && curr != null && curr > 0 && curr < guard) {
      return false;
    }
    return true;
  }

  /// Whether a generation-less page may name the first file of a cold take.
  ///
  /// A `1A/0E` single page carries no request generation, so
  /// [_fileListRunMayKick] never judges it. For a cold-start device token
  /// (status 1 without a file id) the only safe first file is one whose RTC id
  /// is compatible with the take start and that was not already part of the
  /// pre-start/previous App inventory. Without this gate a background file
  /// would be started and would consume the one-shot cold arm before the real
  /// take's file is known.
  ///
  /// The pre-start set is the arm/ledger union for this token, so a page that
  /// arrives after the arm was consumed by a failed request is still rejected.
  /// A pre-start hit is rejected regardless of its RTC timestamp.
  ///
  /// One exception precedes the live fast path: after an unproven App-take
  /// retirement, a page naming an id carried from that retired take is
  /// rejected even while this attempt's own background sink is live. The live
  /// fast path would otherwise accept the page and open the carried file as a
  /// second sink (P); the sink's own file id is exempt so its refresh page
  /// still reaches the same-file no-op.
  ///
  /// Returns true when the gate does not apply (a live file, an App take or a
  /// bound take already exists), and fail-closed when no take start can be
  /// established.
  bool _coldTakePageMayKick(int fileId) {
    // The record is the only durable carry holder while `_takeToken` is null:
    // [_coldPreStartIdsFor] needs the retired token, which is already gone.
    // The check must precede the live fast path; the attempt's own sink file
    // is exempt so an X refresh page is not pushed into the cold fallthrough.
    final attempt = _attemptBackgroundSink;
    if (attempt != null &&
        _takeToken == null &&
        realtimeState.takeToken == attempt.token &&
        fileId != realtimeState.fileId &&
        attempt.preStartIds.contains(fileId)) {
      return false;
    }
    if (_liveSinkOwnedByCurrentTake) return true;
    if (_appTake != null) return true;
    if (_takeBoundAtElapsed != null) return true;
    final token = _takeToken;
    final arm = _deviceColdKickArm;
    DateTime? startAt;
    Set<int> preStartIds = const <int>{};
    if (arm != null &&
        arm.token == token &&
        arm.owner == TakeOwner.device &&
        _ownerForToken(arm.token) == TakeOwner.device) {
      startAt = arm.takeStartedAt;
      preStartIds = _coldPreStartIdsFor(arm.token);
    } else {
      final known = token == null
          ? null
          : _takeIdentity.identityForToken(token);
      if (known != null && !known.isTerminal) {
        startAt = known.startedAt;
        preStartIds = known.preStartIds;
        // The journal row for a device token deliberately carries no
        // pre-start ids (they must not change `fileWasPreExisting`), so the
        // ledger is the durable copy when the arm was already consumed.
        if (_coldTakePreStartToken == token) {
          preStartIds = <int>{...preStartIds, ..._coldTakePreStartLedger};
        }
      }
    }
    if (startAt == null) return false;
    if (preStartIds.contains(fileId)) return false;
    return RecorderController._fileIdFitsTakeStart(fileId, startAt);
  }

  /// One serial BLE write through the shared [WireArbiter].
  ///
  /// Every write — controller command, delete, inventory, `1A/11` takeover and
  /// the streaming services' `1A/07` — uses this one strict FIFO, so queue
  /// order *is* wire order. There is no outer `.timeout` any more: the arbiter
  /// owns the deadline for every class (interactive 2 s, transport 5 s,
  /// streaming 10 s) and removes a frame whose deadline expires while it is
  /// still queued. A timeout on the wire tears the link down (see
  /// [_onWireFatal]): the platform write cannot be cancelled, so a later
  /// command must never be allowed to overlap it.
  ///
  /// [stillValid] is evaluated by the arbiter right before the platform write;
  /// a false result cancels the queued frame with [WireWriteCancelled] instead
  /// of writing it. That is how a superseded `1A/07`/`1A/11` is tombstoned.
  Future<void> _writeWire(
    List<int> frame, {
    WireClass wireClass = WireClass.transport,
    bool Function()? stillValid,
    void Function()? onWireStarted,
    void Function()? onWireCompleted,
  }) {
    if (_wireBroken || !_ble.isConnected) {
      return Future<void>.error(
        StateError(AppL10n.current.menuStateDisconnected),
      );
    }
    return _wire.write(
      frame,
      wireClass: wireClass,
      stillValid: stillValid,
      onWireStarted: onWireStarted,
      onWireCompleted: onWireCompleted,
    );
  }

  /// Streaming writer shared by the realtime stream, the offline pull and the
  /// Wi-Fi export service. Long transport writes still obey the same FIFO, so
  /// they can never overtake a control frame that was enqueued first.
  Future<void> _writeStreaming(List<int> frame) {
    if (_wireBroken || !_ble.isConnected) {
      return Future<void>.error(
        StateError(AppL10n.current.menuStateDisconnected),
      );
    }
    return _wire.write(frame, wireClass: WireClass.streaming);
  }

  Future<void> _writeStreamingGuarded(
    List<int> frame,
    bool Function() stillValid,
  ) {
    if (_wireBroken || !_ble.isConnected) {
      return Future<void>.error(
        StateError(AppL10n.current.menuStateDisconnected),
      );
    }
    return _wire.write(
      frame,
      wireClass: WireClass.streaming,
      stillValid: stillValid,
    );
  }

  /// A wire deadline expired or the arbiter otherwise declared the link dead.
  ///
  /// [WireArbiter] already failed every queued job. Mirroring the old
  /// `_writeWire` contract, drop the link so the still-pending platform write
  /// can never overlap the next command. `_wireBroken` is set synchronously so
  /// commands enqueued before the disconnect event fail fast.
  Future<void> _onWireFatal() async {
    _wireBroken = true;
    debugPrint('[Wire] write deadline exceeded — dropping link');
    try {
      await _ble.disconnect();
    } catch (error) {
      debugPrint('[Wire] disconnect after timeout failed: $error');
    }
  }

  /// Error message for [base] with the current device's firmware advice.
  ///
  /// The raw firmware version is captured when the error is raised; the base
  /// sentence and the firmware clause are rendered together in the active
  /// locale so a locale switch re-translates both.
  UserMessage _firmwareAdvisedError(UserMessage base) {
    final version = _firmwareVersionFor(_currentDeviceId);
    return UserMessage(
      key: base.key,
      args: base.args,
      statusKind: base.statusKind,
      includesAction: base.includesAction,
      build: (l, args) => FirmwareCompat.appendClause(
        base.build(l, args),
        FirmwareCompat.failureClause(version, l10n: l),
      ),
    );
  }

  Future<bool> _sendChecked(
    List<int> frame, {
    UserMessage? label,
    void Function()? onWireStarted,
    void Function()? onWireCompleted,
  }) {
    return _sendCheckedWithLabel(
      frame,
      label: label,
      onWireStarted: onWireStarted,
      onWireCompleted: onWireCompleted,
    );
  }

  Future<bool> _sendCheckedWithLabel(
    List<int> frame, {
    UserMessage? label,
    String? legacyLabel,
    void Function()? onWireStarted,
    void Function()? onWireCompleted,
  }) async {
    if (!_ble.isConnected) {
      _setError(M.notConnected);
      notifyListeners();
      return false;
    }
    final previousStatus = _captureStatus();
    final expectedStatus = label != null
        ? _statusSnapshotFor(label)
        : legacyLabel != null
        ? (
            source: null,
            kind: RecorderController._legacyStatusKind(legacyLabel),
            text: legacyLabel,
          )
        : null;
    if (_interactiveWriteDepth == 0) phase = AppPhase.busy;
    _interactiveWriteDepth++;
    if (label != null) {
      _setStatus(label);
    } else if (legacyLabel != null) {
      _setStatusText(legacyLabel);
    }
    notifyListeners();
    try {
      await _writeWire(
        frame,
        wireClass: WireClass.interactive,
        onWireStarted: onWireStarted,
        onWireCompleted: onWireCompleted,
      );
      // A command just went through — any earlier error (e.g. a stale
      // "未连接" from a command that raced a disconnect) is no longer true.
      _setErrorText(null);
      return true;
    } on TimeoutException {
      if (expectedStatus != null &&
          _sameStatusSnapshot(_captureStatus(), expectedStatus)) {
        _restoreStatus(previousStatus);
      }
      _setError(M.deviceNoResponse);
      return false;
    } catch (e) {
      // Only roll back the optimistic label we set; a newer status from a
      // concurrent packet/flow must win.
      if (expectedStatus != null &&
          _sameStatusSnapshot(_captureStatus(), expectedStatus)) {
        _restoreStatus(previousStatus);
      }
      logAppError('wire write', e);
      _setErrorText(bleErrorText(e));
      return false;
    } finally {
      _interactiveWriteDepth--;
      if (_interactiveWriteDepth <= 0) {
        _interactiveWriteDepth = 0;
        _releaseBusyIfIdle();
      }
      notifyListeners();
    }
  }

  /// Background command: never owns the interactive phase, status or error.
  ///
  /// Deliberately *not* queued behind user commands. The 15 s battery poll is
  /// the lowest-priority traffic on the link: if the device never answers it, a
  /// user's start/pause/stop must still reach the wire. The arbiter's
  /// [WireArbiter.tryBackground] only starts it when the wire is completely
  /// idle, uses the 1 s background deadline and never tears the link down.
  /// Dropped entirely while a user command, delete, pull or transfer owns the
  /// wire. A pending inventory run does *not* block it: the run is only
  /// waiting for pages to arrive, and a device_info query cannot be mistaken
  /// for one of them. Holding the poll for the whole run timeout is what used
  /// to starve the battery display (and every caller that shares this gate).
  Future<bool> _sendSilent(List<int> frame) async {
    if (!_ble.isConnected ||
        _wireBroken ||
        _interactiveWriteDepth > 0 ||
        _silentWriteInFlight ||
        _encryptInFlight != null ||
        _pullInFlight != null ||
        _autoTransferRunning ||
        _deviceDeleteFlushRunning ||
        _deviceDeleteConfirmationDepth > 0) {
      return false;
    }
    _silentWriteInFlight = true;
    try {
      return await _wire.tryBackground(frame);
    } finally {
      _silentWriteInFlight = false;
    }
  }

  /// Restore `ready`/`idle` only when no other owner still needs `busy`.
  ///
  /// Interactive writes, the auto transfer, a manual/auto delete confirmation
  /// and a download each own their own busy period; whichever finishes first
  /// must not release another owner's busy state.
  void _releaseBusyIfIdle() {
    if (_interactiveWriteDepth > 0 ||
        _autoTransferRunning ||
        downloadingFileId != null ||
        _bleBatchDownloadRunning ||
        _deviceDeleteConfirmationDepth > 0 ||
        phase == AppPhase.connecting ||
        _wifiPrepareToken != null ||
        // A pending resume owns busy only once `_wifiContinueBusyRun` is set;
        // `_wifiContinuePendingRun` alone keeps the phase at ready (recording
        // stays blocked through `_wifiExportBlocksRecording`), so an unrelated
        // write finishing during the early journal await must still restore
        // ready.
        _wifiContinueBusyRun != null ||
        isWifiExportSession ||
        isExporting ||
        needsWifiJoin ||
        _wifiResumeTransferRunning) {
      return;
    }
    phase = connected ? AppPhase.ready : AppPhase.idle;
  }

  Future<void> _send(List<int> frame, {UserMessage? label}) async {
    await _sendChecked(frame, label: label);
  }

  /// Sends a command with a legacy plain-text status label.
  /// Starts (or joins) a list generation and waits until its first write has
  /// been issued. Used by call sites that only need the request on the wire.
  Future<void> _requestFileList(
    String origin, {
    required bool coalesce,
    Duration? after,
    bool bypassBusyGuard = false,
  }) async {
    final run = await _beginFileListRun(
      origin,
      coalesce: coalesce,
      after: after,
      bypassBusyGuard: bypassBusyGuard,
    );
    if (run == null) return;
    await run.firstWrite;
  }

  /// Starts (or joins) a list generation and returns its completed snapshot.
  Future<_FileListSnapshot> _startFileListRun(
    String origin, {
    required bool coalesce,
    Duration? after,
    bool bypassBusyGuard = false,
  }) async {
    final run = await _beginFileListRun(
      origin,
      coalesce: coalesce,
      after: after,
      bypassBusyGuard: bypassBusyGuard,
    );
    if (run == null) {
      deviceLibraryLoaded = true;
      deviceLibraryLoadFailed = false;
      notifyListeners();
      return _FileListSnapshot(
        result: _FileListResult.skipped,
        files: List<OfflineFileEntry>.from(files),
        generation: _fileListGeneration,
        startedAtElapsed: _deleteClock.elapsed,
        suspect: true,
        deviceId: _currentOwnershipId,
        connectionEpoch: _connectionEpoch,
      );
    }
    return run.completer.future;
  }

  Future<_FileListRun?> _beginFileListRun(
    String origin, {
    required bool coalesce,
    Duration? after,
    bool bypassBusyGuard = false,
  }) async {
    if (!connected || !_ble.isConnected) return null;
    if (!bypassBusyGuard) {
      if (isExporting ||
          _wifiPrepareToken != null ||
          needsWifiJoin ||
          downloadingFileId != null ||
          _bleBatchDownloadRunning ||
          phase == AppPhase.connecting) {
        return null;
      }
    }
    // Capture the request's own boundary before any await. A non-coalescing
    // request may wait for the previous generation and a quiet window; stamping
    // the run only afterwards would let a status0 request issued before a new
    // take look like a page requested after it.
    final requestedAtElapsed = _deleteClock.elapsed;
    final requestedToken = _takeToken;
    final requestedTransportEpoch = _transportReportEpoch;
    final requestedConnectionEpoch = _connectionEpoch;
    final requestedDeviceId = _currentOwnershipId;
    // Serialise generation starts: two non-coalescing callers must each get
    // their own generation, not race into one or create two active runs.
    final previousStart = _fileListStartGate;
    final gate = Completer<void>();
    _fileListStartGate = gate.future;
    try {
      await previousStart;
      if (coalesce) {
        final active = _activeFileListRun;
        if (active != null && !active.done) return active;
      } else {
        // Freshness hard rule: wait for an in-flight generation to end, then
        // leave a quiet window so its late pages cannot be mistaken for ours.
        final active = _activeFileListRun;
        if (active != null && !active.done) {
          await active.completer.future;
          if (!connected || !_ble.isConnected) return null;
        }
        await _waitFileListQuietWindow(after);
      }
      if (!connected || !_ble.isConnected) return null;
      final run = _FileListRun(
        generation: ++_fileListGeneration,
        origin: origin,
        startedAtElapsed: _deleteClock.elapsed,
        requestedAtElapsed: requestedAtElapsed,
        publish: !origin.startsWith('deleteConfirm'),
        deviceId: requestedDeviceId,
        connectionEpoch: requestedConnectionEpoch,
        transportEpoch: requestedTransportEpoch,
        requestedToken: requestedToken,
      );
      _activeFileListRun = run;
      if (run.publish) {
        // Keep the old rows visible while the page is in flight; the UI only
        // consumes these flags when `files` is empty.
        deviceLibraryLoaded = false;
        deviceLibraryLoadFailed = false;
      }
      _fileListRunTimeout = Timer(fileListRunTimeout, () {
        if (!identical(_activeFileListRun, run) || run.done) return;
        _finishFileListRun(run, _FileListResult.timeout, suspect: true);
      });
      run.firstWrite = _writeFirstFileListPage(run);
      return run;
    } finally {
      if (!gate.isCompleted) gate.complete();
    }
  }

  Future<void> _waitFileListQuietWindow(Duration? boundary) async {
    // Both the caller's boundary (e.g. the delete write completing) and the
    // last observed page/run activity must be quiet: a previous generation can
    // still be draining a late page after the write finished, and using only
    // the boundary would let that page seed the confirmation run.
    var base = boundary;
    final lastActivity = _fileListLastActivityElapsed;
    if (lastActivity != null && (base == null || lastActivity > base)) {
      base = lastActivity;
    }
    if (base == null) return;
    final remaining = fileListQuietWindow - (_deleteClock.elapsed - base);
    if (remaining > Duration.zero) {
      await Future<void>.delayed(remaining);
    }
  }

  static const Set<String> _backgroundFileListOrigins = <String>{
    'status0',
    'autoRealtime',
    'deleteReconnect',
    'deleteResync',
  };

  Future<void> _writeFirstFileListPage(_FileListRun run) async {
    void markOnWire() => run.firstWriteDone = true;
    final background =
        !run.publish || _backgroundFileListOrigins.contains(run.origin);
    try {
      if (!background) {
        final sent = await _sendChecked(
          DeviceCommands.listFilesWithEndTime(page: 0),
          label: M.listingFiles,
          onWireCompleted: markOnWire,
        );
        if (!sent) {
          // The request never reached the wire. This is a failed load, not a
          // successful "device has no recordings" answer.
          _finishFileListRun(run, _FileListResult.writeFailed, suspect: true);
        }
      } else {
        // Confirmation and automatic background runs (`status0`,
        // `autoRealtime`, `deleteReconnect`, `deleteResync`) must not claim
        // `AppPhase.busy` or `_interactiveWriteDepth`: a fire-and-forget
        // inventory refresh must never block an explicit `connect()`,
        // `startRecord()` or `resumeRecord()`, nor make recording controls
        // flicker busy while a take is active. They still use the serial wire
        // (`WireClass.transport`) so the page cannot overtake a queued
        // delete/list/control command.
        await _writeWire(
          DeviceCommands.listFilesWithEndTime(page: 0),
          onWireCompleted: markOnWire,
        );
      }
    } catch (error) {
      debugPrint('[Files] list request failed: $error');
      if (run.publish && !run.done) {
        _setError(M.listFilesFailed);
      }
      _finishFileListRun(run, _FileListResult.writeFailed, suspect: true);
    } finally {
      // `onWireCompleted` already flipped this at the platform write's
      // completion, before the run's own future could resume; a page handled
      // after that boundary is this generation's response. This is only the
      // failure/fallback path (`_writeWire` threw before the job completed).
      run.firstWriteDone = true;
    }
  }

  /// Forgets cancellation suppressions for ids the device no longer lists.
  ///
  /// Only a complete, non-suspect, non-empty inventory is evidence that an id
  /// is gone: a generation-less `1A/0E` page may be one page of a larger list,
  /// and an empty page proves nothing. A plain refresh that still contains the
  /// id must not resurrect background retry: that would make the user's cancel
  /// meaningless.
  void _pruneUserCancelledExportIds() {
    if (_userCancelledExportIds.isEmpty) return;
    final present = files.map((file) => file.fileId).toSet();
    _userCancelledExportIds.removeWhere((id) => !present.contains(id));
  }

  void _finishFileListRun(
    _FileListRun? run,
    _FileListResult result, {
    bool suspect = false,
  }) {
    if (run != null) {
      if (run.done) return;
      run.done = true;
      if (identical(_activeFileListRun, run)) _activeFileListRun = null;
    } else if (_activeFileListRun != null) {
      return;
    }
    _fileListPageTimeout?.cancel();
    _fileListPageTimeout = null;
    _fileListRunTimeout?.cancel();
    _fileListRunTimeout = null;
    _fileListLastActivityElapsed = _deleteClock.elapsed;
    if (run != null) {
      // A page rejected by `_pageFitsCurrentTake` already marked the run
      // suspect. That fact is sticky: its rows are still merged into the
      // snapshot, so a later complete page must not publish them as fresh
      // inventory/delete evidence.
      run.suspect =
          run.suspect || suspect || result != _FileListResult.complete;
      final snapshot = _FileListSnapshot(
        result: result,
        files: _sortFilesNewestFirst(run.pages.values),
        generation: run.generation,
        startedAtElapsed: run.startedAtElapsed,
        suspect: run.suspect,
        deviceId: run.deviceId,
        connectionEpoch: run.connectionEpoch,
      );
      if (run.publish) {
        // Every terminal result ends the loading state. Only results that mean
        // "we could not get a trustworthy list" are failures; a disconnect or
        // an explicit skip is not an empty inventory.
        deviceLibraryLoaded = true;
        deviceLibraryLoadFailed =
            result == _FileListResult.timeout ||
            result == _FileListResult.rejected ||
            result == _FileListResult.incomplete ||
            result == _FileListResult.writeFailed;
        if (result == _FileListResult.complete) {
          files = _sortFilesNewestFirst(run.pages.values);
          _scheduleLocalFactsReconcile();
          // Only a complete, non-suspect, non-empty inventory may retire a
          // cancellation suppression; an empty page is not evidence that the
          // device dropped the id.
          if (!run.suspect && files.isNotEmpty) _pruneUserCancelledExportIds();
          _setStatus(M.recordingCount(files.length));
          final lastList = run.lastList;
          if (lastList != null) {
            _kickRealtimeFromFileList(lastList, run: run);
            _scheduleAutoTransferMissing();
          }
        } else if (result == _FileListResult.timeout) {
          _setError(M.refreshTimeout);
        } else if (result == _FileListResult.incomplete) {
          if (errorMessage == null) _setError(M.loadAllRecordingsFailed);
        } else if (result == _FileListResult.writeFailed) {
          if (errorMessage == null) _setError(M.listFilesFailed);
        }
      }
      // Only a complete, non-suspect generation may later supply a manifest to
      // an automatic delete. It is stamped with the recorder/link it was issued
      // on; `_verifiedManifestFor` re-checks both plus `startedAtElapsed`.
      if (result == _FileListResult.complete && !run.suspect) {
        _lastFreshInventory = _FreshInventory(
          snapshot: snapshot,
          deviceId: run.deviceId,
          connectionEpoch: run.connectionEpoch,
        );
      }
      // A completed inventory can supply the manifest a held auto-delete
      // candidate was waiting for. Confirmation generations must not re-arm
      // themselves (that would bypass their own retry ladder).
      if (result == _FileListResult.complete &&
          !run.origin.startsWith('deleteConfirm')) {
        _reschedulePendingDeviceDeletes();
      } else if (result == _FileListResult.complete &&
          !run.suspect &&
          run.origin == _deleteEvidenceOrigin) {
        // The evidence generation a held candidate asked for is the one
        // exception, and only when it delivered: it re-arms the flush exactly
        // once per completed generation, and only for a candidate it actually
        // supplies a verified manifest to. A failed or unusable generation
        // leaves the candidate on its own bounded retry ladder.
        final unblocked = _pendingDeviceDeletes.values.any(
          (candidate) =>
              !candidate.deleteWritten &&
              _ownershipMatchesCurrent(candidate.deviceId) &&
              _verifiedManifestFor(
                candidate.fileId,
                notBefore: candidate.finalizedAtElapsed,
              ) !=
              null,
        );
        if (unblocked) _reschedulePendingDeviceDeletes();
      }
      // A finalize-tail claim cannot pull while an inventory generation owns
      // the wire; once it settles, retry (the generation may also have just
      // supplied the manifest the claim needs). A failed pull is not
      // re-scheduled here, so this cannot spin on a file the device cannot
      // deliver.
      if (_offlineDeleteClaims.isNotEmpty &&
          !run.origin.startsWith('deleteConfirm')) {
        _scheduleAutoTransferMissing();
      }
      if (!run.completer.isCompleted) {
        run.completer.complete(snapshot);
      }
    }
    notifyListeners();
  }

  void _handleFileListPage(OfflineFileList list) {
    final run = _activeFileListRun;
    if (run == null || run.done) {
      // A late page from a previous generation: never let it rewrite `files`.
      return;
    }
    // Evidence/inventory pages are accepted only after this generation's
    // request write completed. A page that arrives while the write is still in
    // flight may be the previous generation's tail: treating it as evidence
    // would let a pre-delete inventory confirm a deletion, and a truncated
    // page could overwrite `files`.
    if (!run.firstWriteDone) {
      return;
    }
    _fileListPageTimeout?.cancel();
    _fileListPageTimeout = null;
    final fits = _pageFitsCurrentTake(run, list);
    if (fits) {
      run.lastList = list;
      run.currentTransportTimestamp = list.currentTransportTimestamp;
      final currentTransport = list.currentTransportTimestamp;
      if (currentTransport != null && currentTransport > 0) {
        _recordTransportObservation(
          fileId: currentTransport,
          duration: list.currentTransportDuration,
          // Request generation gates the page; its execution time is the
          // binding boundary. An autoRealtime request issued at app_start may
          // be created before the live edge but its page arrives after it.
          startedAtElapsed: run.startedAtElapsed,
          transportEpoch: run.transportEpoch,
          connectionEpoch: run.connectionEpoch,
          deviceId: run.deviceId,
        );
      }
    } else {
      // Keep the inventory rows (the Files tab may still show them), but the
      // page may never become `lastList`, identity evidence or a kick. Marking
      // the run suspect also keeps it out of `_lastFreshInventory`.
      run.suspect = true;
      stderr.writeln(
        '[MicMode] stale list page ${run.generation} (${run.origin}): '
        'requested token ${run.requestedToken ?? "-"} / current '
        '${_takeToken ?? "-"}, live ${realtimeState.fileId ?? "-"}',
      );
    }
    for (final file in list.files) {
      run.pages[file.fileId] = file;
    }
    _fileListLastActivityElapsed = _deleteClock.elapsed;
    if (run.publish) {
      files = _sortFilesNewestFirst(run.pages.values);
      _scheduleLocalFactsReconcile();
    }

    if (list.fileCount == 10) {
      run.page++;
      final requestedPage = run.page;
      if (run.publish) {
        _setStatus(M.listingFilesCount(files.length));
        notifyListeners();
      }
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 50), () async {
          if (!identical(_activeFileListRun, run) || run.done) return;
          if (!connected || !_ble.isConnected) return;
          try {
            await _writeWire(
              DeviceCommands.listFilesWithEndTime(page: run.page),
            );
            // The device may silently never answer this page (BLE hiccup,
            // busy firmware) — without a timeout the run would stay active
            // forever and this partial list would never finalize.
            _fileListPageTimeout = Timer(fileListPageTimeout, () {
              if (!identical(_activeFileListRun, run) ||
                  run.done ||
                  run.page != requestedPage) {
                return;
              }
              if (run.publish) {
                _setStatus(
                  M.recordingsPageTimeout(files.length, requestedPage + 1),
                );
              }
              _finishFileListRun(
                run,
                _FileListResult.incomplete,
                suspect: true,
              );
            });
          } catch (error) {
            debugPrint('[Files] list page request failed: $error');
            if (run.publish && !run.done) {
              _setError(M.loadAllRecordingsFailed);
            }
            _finishFileListRun(run, _FileListResult.incomplete, suspect: true);
          }
        }),
      );
      return;
    }

    _finishFileListRun(run, _FileListResult.complete);
  }

  void _scheduleAutoTransferMissing() {
    // A corrupt / unreadable provenance index makes every file look missing:
    // never start a background pass that would re-download the whole library.
    if (_autoTransferBlockedByProvenanceLoadFailure()) return;
    // A paused take is still open on the device: its local mirror must not be
    // touched by a background pull. Resume/stop reschedules on their own. The
    // same applies while a dropped App take may still be open.
    if (_disposed ||
        _autoTransferRunning ||
        _downloadAndTranscribeRunning ||
        _batchTranscriptionRunning ||
        _wifiPrepareToken != null ||
        _wifiContinuePendingRun != null ||
        _wifiContinueBusyRun != null ||
        _wifiResumeTransferRunning ||
        recordingPaused ||
        deviceTakeMayBeOpen) {
      return;
    }
    // "Delete when done" must still finish with automatic transfer off. The
    // one pull allowed in that state is the exact file a finalize-tail claim
    // is waiting for; with no claim this is a no-op, so no unrelated file is
    // ever downloaded behind the user's back.
    if (!autoRealtime && _offlineDeleteClaims.isEmpty) return;
    final forAutoDelete = !autoRealtime;
    unawaited(
      Future<void>.delayed(
        const Duration(milliseconds: 200),
        () => _autoTransferMissingFiles(forAutoDelete: forAutoDelete),
      ),
    );
  }

  /// The offline pull's transport-claim bookkeeping.
  ///
  /// The pull's `1A/07` is submitted through [BleFilePull.writeGuarded] with a
  /// generation guard, and [onTransportStart] fires immediately before that
  /// frame is handed to the arbiter — the first moment the pull can possibly
  /// leave a device-side transport behind. A frame tombstoned later (generation
  /// changed while queued) keeps the sticky flag set: the takeover path still
  /// writes `1A/11` + drain, which is harmless and conservative.
  Future<({String path, String? deviceId})> _pullDeviceFile(
    OfflineFileEntry file, {
    required void Function(int received, int expected) onProgress,
    bool Function()? stillValid,
  }) {
    // Bind the pull's publish record and its verified-download record to the
    // device that owned this link: the active recorder can switch while a
    // background pass is in flight. The captured key is resolved again when
    // the pull finishes and by the publisher, so a same-raw-id MAC learn
    // during the pull moves the record to the recorder's canonical key.
    final deviceId = _currentOwnershipId;
    _blePull.deviceId = deviceId;
    final generation = ++_pullTransportGeneration;
    final future = _blePull.pullFile(
      file,
      onProgress: onProgress,
      onTransportStart: () {
        if (generation == _pullTransportGeneration) {
          _pullTransportMayBeLive = true;
        }
      },
      // A pull is only valid while it still owns the transport *and* the link
      // exists. The connection listener also cancels it, but keeping the
      // link state here makes the pull fail closed even if that event is late
      // or missed: `BleFilePull` re-checks this while waiting for slices, so
      // a disconnect ends the pull immediately instead of after its 90 s
      // inactivity timeout.
      stillValid: () =>
          generation == _pullTransportGeneration &&
          connected &&
          _ble.isConnected &&
          (stillValid?.call() ?? true),
    );
    final tracked = future.then<void>(
      (_) {
        if (generation == _pullTransportGeneration) {
          _pullTransportMayBeLive = false;
        }
      },
      onError: (Object _) {
        // Cancelled/failed: the 1A/07 may already be on the wire, so the next
        // live start must still stop the abandoned transport.
      },
    );
    _pullInFlight = tracked;
    tracked.whenComplete(() {
      if (identical(_pullInFlight, tracked)) _pullInFlight = null;
    });
    return future.then(
      (path) => (path: path, deviceId: _ownershipIdForRawId(deviceId)),
    );
  }

  /// Catch up completed recordings over BLE without interrupting the current
  /// recording/realtime stream. Device and local lists remain newest-first.
  ///
  /// [forAutoDelete] marks the one pass allowed while [autoRealtime] is off:
  /// it may only pull files a pending finalize-tail delete claim still owns.
  /// Other unexported device files are left untouched for the user.
  Future<void> _autoTransferMissingFiles({bool forAutoDelete = false}) async {
    if (_autoTransferBlockedByProvenanceLoadFailure()) return;
    if (_disposed || _autoTransferRunning) return;
    if (_downloadAndTranscribeRunning || _batchTranscriptionRunning) return;
    if (_wavCleanupRunning) return;
    if (!autoRealtime && !forAutoDelete) return;
    if (_loadingFileListPages || downloadingFileId != null) return;
    if (!connected || !_ble.isConnected || files.isEmpty) return;
    if (_bleBatchDownloadRunning) return;
    if (recording ||
        recordingPaused ||
        info?.recording == true ||
        realtimeState.active) {
      return;
    }
    if (isWifiExportSession ||
        isExporting ||
        _wifiPrepareToken != null ||
        _wifiContinuePendingRun != null ||
        _wifiContinueBusyRun != null ||
        _wifiResumeTransferRunning) {
      return;
    }
    if (phase == AppPhase.connecting || phase == AppPhase.busy) return;

    _autoTransferRunning = true;
    final done = _autoTransferDone = Completer<void>();
    _autoTransferYieldRequested = false;
    notifyListeners();
    var exported = 0;
    final failed = <int>[];
    // Filled as transfers finish so the delete-claim check in `finally` only
    // trusts files this pass actually produced a locally readable copy for
    // (a pull that failed or a file that vanished is never in here).
    final completeIds = <int>{};
    // A finalize-tail claim created while this pass is already running cannot
    // be in the `missing` snapshot below. Remember the ids that were already
    // present so `finally` can ask for exactly one extra pass for the new one.
    final claimsAtStart = _offlineDeleteClaims.keys.toSet();
    try {
      await _loadLocalExports(notify: false);
      completeIds.addAll(await _completeLocalExportIds(files));
      // A local `.opus` longer than the pinned manifest is corruption, not a
      // finalize tail. Drop that delete intent before any transfer: a normal
      // pass may still re-download the file as an ordinary missing export, but
      // the repaired copy must never turn the old claim into a delete.
      _dropCorruptOfflineDeleteClaims();
      final List<OfflineFileEntry> missing;
      if (forAutoDelete) {
        missing = _offlineDeleteClaimTargets(completeIds);
      } else {
        missing = ExportCatalog.unexportedNewestFirst(files, completeIds)
          // A manifest with no payload bytes cannot be verified after the pull
          // and would be re-downloaded forever; leave it to an explicit refresh.
          ..removeWhere((file) => file.payloadBytes <= 0)
          // A cancelled user download must not be re-pulled by the background
          // pass. This is intentionally only the normal (non-claim) branch:
          // a finalize-tail claim's exact copy is never suppressed here.
          ..removeWhere(
            (file) => _userCancelledExportIds.contains(file.fileId),
          );
      }
      if (_shouldYieldAutoTransfer(forAutoDelete: forAutoDelete)) return;
      if (missing.isEmpty) {
        // A claim-only pass has nothing to say to the user when the device
        // inventory has not (re)listed its file yet; keep the status quiet.
        if (!forAutoDelete) _setStatus(M.exportsUpToDate);
        return;
      }

      if (!encryptReady) await establishEncryptSession();
      if (_shouldYieldAutoTransfer(forAutoDelete: forAutoDelete)) return;
      phase = AppPhase.busy;

      for (final file in missing) {
        if (_shouldYieldAutoTransfer(forAutoDelete: forAutoDelete)) break;
        _autoDownloadingFileId = file.fileId;
        _bleDownloadProgress = BleDownloadProgress(
          fileId: file.fileId,
          received: 0,
          expected: file.payloadBytes,
        );
        UserMessage progressMessage({int? received, int? expected}) {
          final deviceIds = files.map((file) => file.fileId).toSet();
          final completed = deviceIds.intersection(completeIds).length;
          final total = deviceIds.length;
          if (received != null && expected != null) {
            final receivedText = StorageSummary.formatBytes(received);
            if (expected > 0) {
              final percent = (received * 100 / expected).clamp(0, 100).floor();
              return M.autoTransferProgress(
                completed,
                total,
                percent,
                receivedText,
                StorageSummary.formatBytes(expected),
                file.title,
              );
            }
            return M.autoTransferUnknownSize(
              completed,
              total,
              receivedText,
              file.title,
            );
          }
          return M.autoTransfer(completed, total, file.title);
        }

        var lastProgressAt = DateTime.fromMillisecondsSinceEpoch(0);
        try {
          _setStatus(progressMessage());
          notifyListeners();
          final pulled = await _pullDeviceFile(
            file,
            onProgress: (received, expected) {
              if (_shouldYieldAutoTransfer(forAutoDelete: forAutoDelete)) {
                return;
              }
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
              _setStatus(
                progressMessage(received: received, expected: expected),
              );
              notifyListeners();
            },
          );
          final rawPath = pulled.path;
          // The pull returned a verified file: record its provenance before
          // any conversion can register a derivative for it, still bound to
          // the device that owned the pull.
          _recordVerifiedDownload(
            rawPath,
            ExportOrigin.ble,
            expectedBytes: file.payloadBytes,
            device: (id: pulled.deviceId),
          );
          final path = await _autoConvertExportToWav(rawPath, register: false);
          // A "downloaded" entry must point at a real local copy. A pull that
          // finished after its target was removed (or a conversion that
          // produced nothing) must stay missing and be retried, never be
          // registered as complete.
          if (!await _isUsableLocalExport(path)) {
            failed.add(file.fileId);
            logs = [
              'AUTO EXPORT ${file.fileId} missing after conversion: $path',
              ...logs,
            ].take(80).toList();
            continue;
          }
          _registerExportedPaths([path]);
          _forgetFailedBackgroundWavConversion(file.fileId);
          completeIds.add(file.fileId);
          exported++;
          if (!_shouldYieldAutoTransfer(forAutoDelete: forAutoDelete)) {
            _setStatus(progressMessage());
          }
          notifyListeners();
        } on BleFilePullCancelled {
          break;
        } catch (error) {
          failed.add(file.fileId);
          logs = [
            'AUTO EXPORT ${file.fileId} failed: $error',
            ...logs,
          ].take(80).toList();
          if (!connected || !_ble.isConnected) break;
        }
      }

      if (failed.isNotEmpty) {
        _setError(M.autoTransferFailed(failed.length));
      }
      if (!_autoTransferYieldRequested) {
        if (exported > 0) {
          _setStatus(M.autoTransferDone(exported));
        } else if (failed.isNotEmpty) {
          _setStatus(M.autoTransferIncomplete);
        }
      }
    } finally {
      _autoDownloadingFileId = null;
      _bleDownloadProgress = null;
      _autoTransferRunning = false;
      _autoTransferDone = null;
      // Read before `_completeOfflineDeleteClaims`: a successful completion may
      // consume the claim, but the cancelled pass still owes one retry if the
      // claim survived (e.g. it was never pulled at all).
      final restartForClaims = _autoTransferRestartForClaims;
      _autoTransferRestartForClaims = false;
      // Only after the transfer pass is over may a finalize-tail claim become
      // a delete candidate; the pull owns the BLE transport until here.
      await _completeOfflineDeleteClaims(completeIds);
      // A claim that appeared during this pass was not in its `missing`
      // snapshot. Run one more pass now that the transport is free; a claim
      // that survives a failed pull is not re-scheduled here, so this cannot
      // loop on a file the device cannot deliver. `restartForClaims` is the
      // exception: it is requested once by `setAutoRealtime(false)` when a
      // normal pass was cancelled, and is consumed by this `finally`.
      if (!_disposed &&
          (restartForClaims ||
              _offlineDeleteClaims.keys.any(
                (id) => !claimsAtStart.contains(id),
              ))) {
        _scheduleAutoTransferMissing();
      }
      // Never clear a user command's or a delete's busy phase: whichever owner
      // finishes first must leave the other owner's busy intact.
      _releaseBusyIfIdle();
      done.complete();
      notifyListeners();
    }
  }

  /// Download progress message for [received]/[expected] bytes of [title].
  ///
  /// Whole-sentence templates: the percentage and byte pair (or the
  /// unknown-size wording) are part of the localized message, never
  /// concatenated fragments.
  UserMessage _downloadProgressStatus(
    int received,
    int expected,
    String title,
  ) {
    final receivedText = StorageSummary.formatBytes(received);
    if (expected > 0) {
      final percent = (received * 100 / expected).clamp(0, 100).floor();
      return M.downloadingProgress(
        percent,
        receivedText,
        StorageSummary.formatBytes(expected),
        title,
      );
    }
    return M.downloadingUnknownSize(receivedText, title);
  }

  /// Whether this pass must stop touching the BLE transport.
  ///
  /// [forAutoDelete] is true only for the claim-only pass that may run with
  /// automatic transfer off, so `!autoRealtime` is not a yield reason there.
  bool _shouldYieldAutoTransfer({bool forAutoDelete = false}) =>
      _disposed ||
      _autoTransferYieldRequested ||
      _downloadAndTranscribeRunning ||
      _batchTranscriptionRunning ||
      _wifiPrepareToken != null ||
      _wifiContinuePendingRun != null ||
      _wifiContinueBusyRun != null ||
      _wifiResumeTransferRunning ||
      (!autoRealtime && !forAutoDelete) ||
      (forAutoDelete && !autoDeleteDeviceRecordings) ||
      !connected ||
      !_ble.isConnected ||
      downloadingFileId != null ||
      recording ||
      recordingPaused ||
      deviceTakeMayBeOpen ||
      info?.recording == true ||
      realtimeState.active;

  /// Newest first. Prefer [OfflineFileEntry.endTime], else [fileId] (unix ts).
  List<OfflineFileEntry> _sortFilesNewestFirst(
    Iterable<OfflineFileEntry> list,
  ) {
    final copy = List<OfflineFileEntry>.from(list);
    copy.sort((a, b) {
      final ta = a.endTime ?? a.fileId;
      final tb = b.endTime ?? b.fileId;
      return tb.compareTo(ta);
    });
    return copy;
  }

  /// A reconnect of the saved unit reported another serial number.
  ///
  /// Tear the link down without letting the peripheral overwrite the saved
  /// device identity/info, restore the pre-connect saved snapshot and surface a
  /// localized error. The explicit-disconnect flag stops the reconnect ladder
  /// from retrying the mismatched peripheral in a loop.
  void _handleReconnectSerialMismatch(
    DeviceInfoModel parsed,
    String expectedSerial,
  ) {
    debugPrint(
      '[Device] serial mismatch on reconnect: expected=$expectedSerial '
      'got=${parsed.serialNumber}',
    );
    logs = [
      'SN MISMATCH expected=$expectedSerial got=${parsed.serialNumber}',
      ...logs,
    ].take(80).toList();
    _acceptDeviceInfo = false;
    _awaitingReconnectSerialVerification = false;
    _expectedReconnectSerial = null;
    connected = false;
    final verify = _reconnectSerialVerificationCompleter;
    _reconnectSerialVerificationCompleter = null;
    if (verify != null && !verify.isCompleted) verify.complete(false);
    final savedDevice = _connectSavedDeviceBackup;
    if (savedDevice != null) {
      lastKnownDevice = savedDevice;
      activeDevice = savedDevice;
      unawaited(_refreshPendingWifiExport());
    }
    lastKnownInfo = _connectSavedInfoBackup;
    _lastKnownInfoDeviceId = _connectSavedInfoDeviceIdBackup;
    final savedBound = _connectSavedBoundBackup;
    if (savedBound != null) bound = savedBound;
    _connectSavedDeviceBackup = null;
    _connectSavedInfoBackup = null;
    _connectSavedInfoDeviceIdBackup = null;
    _connectSavedBoundBackup = null;
    info = null;
    _infoDeviceId = null;
    _setError(M.deviceSerialMismatch);
    _scheduleDevicePersist();
    final teardown = _teardownMismatchedLink();
    _serialMismatchTeardown = teardown;
    unawaited(teardown);
    notifyListeners();
  }

  Future<void> _teardownMismatchedLink() async {
    try {
      await forceDisconnect();
      if (_disposed) return;
      // The in-flight refreshInfo/_send command that delivered the mismatched
      // device_info may complete during teardown and clear the error on its
      // success path; re-assert the mismatch error once the link is down so it
      // is the message the user sees.
      _setError(M.deviceSerialMismatch);
      notifyListeners();
    } finally {
      _serialMismatchTeardown = null;
    }
  }

  void _onPacket(DecodedPacket p) {
    // Set when this packet is a device_info that was received before the
    // current take began. The recording-bit sync lives at the end of this
    // method (outside the device-info branch), so the flag has to survive it.
    var staleDeviceInfo = false;
    // True only when a branch below changed state that a watcher renders.
    // Pure live-transport frames (1A/07 head, 1A/08|1A/12 slices, 1A/0A done)
    // are consumed by `_realtime`/`BleFilePull` and reach the UI through the
    // 150 ms pipeline in [_onRealtimeState]; a frame no branch recognises
    // changed nothing. Neither may rebuild every `context.watch` subtree from
    // here at packet rate.
    var stateTouched = false;
    // Device info family (type 0x01)
    if (p.cmdType == RxCmd.deviceInfoType) {
      // Every info-bearing subtype shares one connection generation. A late
      // device_info/battery/charging frame from the previous link must not be
      // stamped with the new device's id (the battery/charging handlers below
      // inherit `_infoDeviceId` from the current device).
      final infoFamily =
          p.cmdId == RxCmd.deviceInfoId ||
          p.cmdId == RxCmd.batteryId ||
          p.cmdId == RxCmd.chargingId;
      // Gate before consuming the silent-poll marker: a frame from the
      // previous link/device may not become this device's info, answer the
      // probe, or swallow the next silent answer. `connected` + accept are
      // both explicit; the rxSeq baseline rejects packets received during
      // the connect handshake.
      final rxSeq = p.rxSeq;
      final verifyingReconnectInfo =
          _awaitingReconnectSerialVerification &&
          p.cmdId == RxCmd.deviceInfoId;
      if (infoFamily &&
          ((!connected && !verifyingReconnectInfo) ||
              !_acceptDeviceInfo ||
              (rxSeq != null && rxSeq <= _deviceInfoRxBaseline))) {
        return;
      }
      if (p.cmdId == RxCmd.deviceInfoId) {
        stateTouched = true;
        final infoIndex = _deviceInfoPackets;
        _deviceInfoPackets++;
        // A silent battery poll is background traffic: its answer must not
        // overwrite the user-visible status line. Every device_info consumes
        // the flag, so a later live push updates the status again.
        final silentAnswer = _silentDeviceInfoAwaiting;
        _silentDeviceInfoAwaiting = false;
        // A fresh inventory answers any pending post-delete storage refresh;
        // the packet handler's own notify delivers the updated label.
        _clearDeviceStorageRefreshing();
        final takeCurrent = recording || _appTake != null;
        staleDeviceInfo =
            takeCurrent &&
            (rxSeq != null
                ? rxSeq <= _takeRxBaseline
                : infoIndex <= _takeInfoBaseline);
        var parsed = DeviceInfoModel.parsePacket(p.raw);
        if (staleDeviceInfo) {
          // The frame describes the idle device from before this take. Keep the
          // live take's recording bit so the stale answer cannot stop it.
          parsed = parsed.copyWith(recording: recording);
        }
        final expectedSerial = _expectedReconnectSerial;
        if (expectedSerial != null &&
            parsed.serialNumber.trim().isNotEmpty &&
            parsed.serialNumber.trim().toLowerCase() !=
                expectedSerial.trim().toLowerCase()) {
          _handleReconnectSerialMismatch(parsed, expectedSerial);
          return;
        }
        if (verifyingReconnectInfo) {
          // Verification passed (matching or empty reported serial). Record
          // the parsed snapshot and wake `connect()`, which publishes
          // `connected = true`, updates `lastKnownDevice` and persists
          // `bound_device.json` atomically before continuing post-connect work.
          _awaitingReconnectSerialVerification = false;
          _expectedReconnectSerial = null;
          info = parsed;
          _infoDeviceId = _currentDeviceId;
          final hex = info?.rawHex ?? '';
          if (hex.isNotEmpty) {
            logs = [
              'DEVINFO ${hex.length > 120 ? '${hex.substring(0, 120)}…' : hex}',
              ...logs,
            ].take(80).toList();
          }
          final verify = _reconnectSerialVerificationCompleter;
          _reconnectSerialVerificationCompleter = null;
          if (verify != null && !verify.isCompleted) verify.complete(true);
          return;
        }
        info = parsed;
        _infoDeviceId = _currentDeviceId;
        lastKnownInfo = info;
        _lastKnownInfoDeviceId = _infoDeviceId;
        _observeBatteryPercent(
          p.raw.length < 20 ? null : parsed.battery,
          _currentDeviceId,
        );
        final probe = _startProbe;
        if (probe != null && !probe.isCompleted) {
          // A packet received before the probe request has rxSeq <= baseline.
          // Its stream delivery may still happen after the write completes, so
          // the receive order — not the processing order — decides freshness.
          final fresh = rxSeq != null
              ? rxSeq > _startProbeRxBaseline
              : _startProbeFallbackArmed &&
                    _deviceInfoPackets > _startProbeFallbackBaseline;
          if (fresh && info != null && info!.recordingKnown) {
            // Only a response that actually carried the recording byte may
            // answer it. A short ACK/truncated frame parses as recording=false
            // by default; treating that as "device idle" would let the App
            // claim a take it does not own.
            probe.complete(info!.recording);
          }
        }
        if (activeDevice != null) lastKnownDevice = activeDevice;
        _scheduleDevicePersist();
        if (!silentAnswer) {
          _setStatus(
            M.micBoxBattery(
              '${info?.battery ?? "—"}',
              '${info?.boxBattery ?? "—"}',
            ),
          );
        }
        final hex = info?.rawHex ?? '';
        if (hex.isNotEmpty) {
          logs = [
            'DEVINFO ${hex.length > 120 ? '${hex.substring(0, 120)}…' : hex}',
            ...logs,
          ].take(80).toList();
        }
      } else if (p.cmdId == RxCmd.batteryId && p.payload.length >= 2) {
        stateTouched = true;
        // Convert D3200's 0–9 battery buckets to display percentages.
        final micRaw = p.payload[0] & 0xFF;
        final boxRaw = p.payload[1] & 0xFF;
        final mic = DeviceInfoModel.batteryRemaining(micRaw) ?? 0;
        final box = DeviceInfoModel.batteryRemaining(boxRaw) ?? 0;
        info = (info ?? DeviceInfoModel()).copyWith(
          battery: mic,
          boxBattery: box,
        );
        _infoDeviceId = _currentDeviceId;
        lastKnownInfo = info;
        _lastKnownInfoDeviceId = _infoDeviceId;
        _observeBatteryPercent(
          DeviceInfoModel.batteryRemaining(micRaw),
          _currentDeviceId,
        );
        _setStatus(M.micBoxBattery('$mic', '$box'));
        logs = [
          'BATT mic=$mic% (raw $micRaw) box=$box% (raw $boxRaw)',
          ...logs,
        ].take(80).toList();
        debugPrint('[Battery] mic=$mic% raw=$micRaw box=$box% raw=$boxRaw');
      } else if (p.cmdId == RxCmd.chargingId && p.payload.length >= 2) {
        stateTouched = true;
        final micChg = (p.payload[0] & 0xFF) == 1;
        final boxChg = (p.payload[1] & 0xFF) == 1;
        info = (info ?? DeviceInfoModel()).copyWith(
          charging: micChg,
          boxCharging: boxChg,
        );
        _infoDeviceId = _currentDeviceId;
        lastKnownInfo = info;
        _lastKnownInfoDeviceId = _infoDeviceId;
        _setStatus(micChg || boxChg ? M.charging : M.notCharging);
        // Charging transitions often don't include % — refresh full device info.
        unawaited(
          Future<void>.delayed(
            const Duration(milliseconds: 400),
            () => refreshInfo(silent: true),
          ),
        );
      } else if (p.cmdId == RxCmd.resetId) {
        stateTouched = true;
        _handleDeviceActionAck(_DeviceActionKind.reset, p.isSuccess);
      } else if (p.cmdId == RxCmd.syncTimeId) {
        stateTouched = true;
        _handleDeviceActionAck(_DeviceActionKind.syncTime, p.isSuccess);
      }
    }

    // File list (newest first — fileId is a unix timestamp for D3200).
    final isFileList =
        (p.cmdType == RxCmd.transportType ||
            p.cmdType == RxCmd.transportTypeAlt) &&
        p.cmdId == RxCmd.fileListId;
    if (isFileList && p.isRejected) {
      final run = _activeFileListRun;
      // A stale single-page (1A/0E) refusal is not evidence about the
      // generation that is currently being confirmed.
      final staleSinglePage =
          p.cmdType == RxCmd.transportType &&
          (run != null || _deviceDeleteConfirmationActive);
      if (!staleSinglePage) {
        stateTouched = true;
        if (run == null || run.publish) {
          _setStatus(M.fileListRejected);
          _setError(M.fileListRejectedFirmware);
        }
        _finishFileListRun(run, _FileListResult.rejected, suspect: true);
        if (run == null) notifyListeners();
      }
    } else if (p.cmdType == RxCmd.transportType &&
        p.cmdId == RxCmd.fileListId) {
      // 1A/0E is a single-page response that belongs to no generation. While a
      // generation is running or a manual delete is being confirmed it must
      // not overwrite `files`: a stale page is not delete evidence.
      //
      // It also never updates `_lastFreshInventory`: the frame carries no
      // request time, so it cannot prove the inventory postdates a candidate's
      // `done`. No automatic delete therefore ever trusts what it wrote into
      // `files` (the re-armed flush only holds until a requested inventory
      // supplies a verified manifest). For the same reason this generation-less
      // page never prunes the cancellation suppression: it may be one page of a
      // larger list.
      if (_activeFileListRun == null && !_deviceDeleteConfirmationActive) {
        stateTouched = true;
        final list = OfflineFileList.parse(p.payload);
        files = _sortFilesNewestFirst(list.files);
        _scheduleLocalFactsReconcile();
        _setStatus(M.recordingCount(files.length));
        _kickRealtimeFromFileList(list);
        _scheduleAutoTransferMissing();
        _reschedulePendingDeviceDeletes();
      }
    }
    if (!p.isRejected &&
        p.cmdType == RxCmd.transportTypeAlt &&
        p.cmdId == RxCmd.fileListId) {
      // A page changes state only when it belongs to an open request generation
      // whose write already landed; anything else is a late tail that
      // `_handleFileListPage` drops without touching state.
      final run = _activeFileListRun;
      final acceptsPage = run != null && !run.done && run.firstWriteDone;
      final list = OfflineFileList.parse(p.payload, withEndTime: true);
      _handleFileListPage(list);
      if (acceptsPage) stateTouched = true;
    }

    // 1A06 — new file while recording (Feishu: always status=recording + fileId LE @payload[0]).
    if (p.cmdType == RxCmd.transportType && p.cmdId == RxCmd.recordStatusId) {
      if (p.payload.length >= 4) {
        final fileId = readU32Le(p.payload, 0);
        if (fileId > 0) {
          stateTouched = true;
          _applyRecordStatus(1, fileId: fileId, source: '1A06', rxSeq: p.rxSeq);
        }
      }
    }

    // Delete
    if (p.cmdType == RxCmd.transportType && p.cmdId == RxCmd.deleteId) {
      stateTouched = true;
      final waiter = _deviceDeleteAckWaiter;
      final armed = _deviceDeleteAckArmedElapsed;
      _lastDeleteAckElapsed = _deleteClock.elapsed;
      if (waiter != null &&
          !waiter.isCompleted &&
          (armed == null || _deleteClock.elapsed >= armed)) {
        waiter.complete(p.isSuccess ? _DeleteAck.ok : _DeleteAck.rejected);
      }
      // During a manual delete the flow owns the messaging: a generic
      // "文件已删除" must not appear before the list confirms it.
      if (!_deviceDeleteConfirmationActive) {
        _setStatus(p.isSuccess ? M.fileDeleted : M.deleteFailed);
        if (p.isSuccess) unawaited(listFiles());
      }
    }

    // 0x18/0x82 — Feishu onReceiveAudioStatusChanged (not cmdId 6 path):
    // payload[0]: 0=stop, 1=resume/record, 2=pause.
    // Observed stop status on firmware 04.92:
    //   00 01 <duration u32 LE> 00 00 00 00
    if (p.cmdType == RxCmd.audioType && p.cmdId == RxCmd.audioControlId) {
      if (p.payload.isNotEmpty) {
        final status = p.payload[0] & 0xFF;
        final durationSec = status == 0
            ? parseRecordStopDurationSec(p.payload)
            : null;
        // Only apply known statuses; ignore empty ACKs without a status byte meaning.
        if (status == 0 || status == 1 || status == 2) {
          stateTouched = true;
          _applyRecordStatus(
            status,
            durationSec: durationSec,
            source: '0x18/0x82',
          );
        }
      }
    }

    // Device info recording bit (0/1/2; we store bool as status==1 only).
    // Always sync UI so hardware mic-off clears the sticky 「录音中」 pill, but
    // only from a frame that actually carried the recording byte: a short ACK
    // parses as `false` and must not look like a hardware stop.
    if (p.cmdType == RxCmd.deviceInfoType &&
        p.cmdId == RxCmd.deviceInfoId &&
        info?.recordingKnown == true &&
        !staleDeviceInfo) {
      stateTouched = true;
      final deviceRecording = info?.recording == true;
      // A fresh "not recording" answer is proof this device no longer holds the
      // previous App take, so the next start may probe normally again.
      if (!deviceRecording) _clearDeviceTakeMayBeOpenForCurrentDevice();
      if (deviceRecording != recording) {
        _applyRecordStatus(deviceRecording ? 1 : 0, source: 'device_info');
      } else if (deviceRecording &&
          !realtimeState.active &&
          !isWifiExportSession) {
        unawaited(_maybeStartAutoRealtime(reason: 'device_info_recording'));
      }
    }

    // Binding — Feishu BindingMessageDispatch:
    //  0x87 = bind/unbind command result (successFlag low nibble of status)
    //  0x88 = device confirm after bind (not used for unbind)
    if (p.cmdType == RxCmd.bindType) {
      if (p.cmdId == RxCmd.bindResultId) {
        stateTouched = true;
        final ok = p.isSuccess;
        // A lone FF payload under a success status byte is the 03.56+ answer
        // whose meaning is not captured: `ok` stays false so `bound` never
        // flips on it, but the user must read 「结果未确认」, not 「失败」.
        final unconfirmed = p.isRejected && p.successFlag == 1;
        if (_pendingBindRequest == false) {
          // Unbind ACK
          if (ok) {
            bound = false;
            _setStatus(M.unbound);
            _scheduleDevicePersist();
            // Match Feishu: drop link after successful unbind — but never
            // force a disconnect mid-take. The status above stays visible; the
            // user disconnects after ending the recording.
            unawaited(
              Future<void>.delayed(const Duration(milliseconds: 400), () async {
                if (_disposed) return;
                if (recording || recordingPaused) {
                  notifyListeners();
                  return;
                }
                await forceDisconnect();
              }),
            );
          } else if (unconfirmed) {
            _setStatus(M.unbindUnconfirmed);
            _setError(_firmwareAdvisedError(M.unbindUnconfirmedReconnect));
          } else {
            _setStatus(M.unbindFailed);
            _setError(_firmwareAdvisedError(M.unbindFailedReconnect));
          }
        } else {
          // Bind ACK (or unknown — treat as bind)
          if (ok) {
            bound = true;
            if (activeDevice != null) lastKnownDevice = activeDevice;
            _scheduleDevicePersist();
            _setStatus(M.binding);
            _schedulePostBindFileRefresh();
          } else if (unconfirmed) {
            _setStatus(M.bindUnconfirmed);
            _setError(_firmwareAdvisedError(M.bindUnconfirmedReconnect));
          } else {
            _setStatus(M.bindFailed);
            _setError(_firmwareAdvisedError(M.bindFailedReconnect));
          }
        }
      } else if (p.cmdId == RxCmd.bindConfirmId) {
        stateTouched = true;
        final unconfirmed = p.isRejected && p.successFlag == 1;
        if (p.isSuccess) {
          bound = true;
          if (activeDevice != null) lastKnownDevice = activeDevice;
          _scheduleDevicePersist();
          _setStatus(M.bound);
          _schedulePostBindFileRefresh();
        } else if (unconfirmed) {
          _setStatus(M.bindConfirmUnconfirmed);
          _setError(_firmwareAdvisedError(M.bindConfirmUnconfirmedReconnect));
        } else {
          _setStatus(M.bindConfirmFailed);
          _setError(_firmwareAdvisedError(M.bindFailedReconnect));
        }
      }
    }

    // Encrypt handshake RX (type 0x2E id 0x01)
    if (p.cmdType == RxCmd.encryptType && p.cmdId == RxCmd.encryptHandshakeId) {
      // `_onEncryptResponse` logs the frame and may flip `encryptReady`.
      stateTouched = true;
      _onEncryptResponse(p);
    }

    if (stateTouched) notifyListeners();
  }
}
