part of '../recorder_controller.dart';

/// Device setup timeout error with the firmware compatibility clause appended
/// in the active locale.
///
/// The raw firmware string is captured when the timeout fires; the localized
/// base copy and the firmware clause are both re-rendered on locale changes.
UserMessage _devicePrepareTimeoutMessage(String firmwareRaw) => UserMessage(
  key: M.devicePrepareTimeout.key,
  args: <String, Object>{'firmware': firmwareRaw},
  includesAction: true,
  build: (l, args) => FirmwareCompat.appendClause(
    l.statusDevicePrepareTimeout,
    FirmwareCompat.failureClause(
      args['firmware'] as String,
      unknownClause: false,
      l10n: l,
    ),
    l10n: l,
  ),
);

extension _RecorderControllerConnectionLifecycle on RecorderController {
  Future<void> _loadPersistedDevice() async {
    final saved = await _persistedDeviceLoader();
    if (saved.device == null && !saved.bound) return;
    lastKnownDevice = saved.device;
    lastKnownInfo = saved.info;
    // DeviceStore only returns info whose infoDeviceId matched the saved
    // device; the owner keeps the strict `infoForDevice` lookup honest.
    _lastKnownInfoDeviceId = saved.info == null ? null : saved.device?.id;
    if (saved.bound) bound = true;
    // Surface on Device tab even before this session connects.
    _rememberKnownMac(saved.device);
    activeDevice ??= lastKnownDevice;
    await _migratePersistedOwnership(saved.device);
    if (_disposed) return;
    notifyListeners();
    if (saved.bound && saved.device != null) {
      unawaited(_startBoundDeviceReconnect());
    }
  }

  /// Startup ownership migration from the persisted device's raw id to
  /// its canonical MAC owner. Runs inside [_loadPersistedDevice] before
  /// `_persistedDeviceLoaded` settles; errors never fail startup.
  Future<void> _migratePersistedOwnership(ScannedDevice? device) async {
    try {
      await _exportProvenanceLoaded;
      await _takeIdentityLoaded;
      if (!_disposed) {
        await _migrateOwnershipForDevice(device?.id, device, notify: false);
      }
    } catch (_) {}
  }

  /// Moves provenance, take rows and the Wi-Fi journal of [fromRawId] to
  /// the canonical ownership id of [target]. Idempotent and
  /// all-or-nothing.
  Future<bool> _migrateOwnershipForDevice(
    String? fromRawId,
    ScannedDevice? target, {
    required bool notify,
  }) async {
    if (fromRawId == null || fromRawId.isEmpty || target == null) {
      return false;
    }
    final to = _ownershipIdFor(target);
    if (to == null || !to.startsWith(canonicalMacPrefix) || to == fromRawId) {
      return false;
    }
    if (_disposed || !_ownershipMigrationsStarted.add('$fromRawId>$to')) {
      return false;
    }
    // All or nothing: a store whose load failed is never written, and the
    // other stores do not move without it. The key stays taken: a failed
    // load does not recover inside this session.
    if (_exportProvenance.loadFailed || _takeIdentity.loadFailed) {
      return false;
    }
    final prov = _exportProvenance.migrateDeviceOwner(from: fromRawId, to: to);
    if (prov > 0) _invalidateOwnershipAfterMigration(fromRawId);
    final takes = _takeIdentity.migrateDeviceSerial(from: fromRawId, to: to);
    final r = _restoredTake;
    if (takes > 0 && r != null && r.deviceSerial == fromRawId) {
      _restoredTake = r.copyWith(deviceSerial: to);
    }
    if (notify && !_disposed && (prov > 0 || takes > 0)) {
      notifyListeners();
    }
    var journal = false;
    try {
      journal = await _wifi.migrateJournalDeviceId(from: fromRawId, to: to);
    } catch (_) {}
    if (journal && !_disposed) unawaited(_refreshPendingWifiExport());
    final changed = prov > 0 || takes > 0 || journal;
    if (!changed) _ownershipMigrationsStarted.remove('$fromRawId>$to');
    return changed;
  }

  /// Starts an in-session ownership migration once the stores are loaded
  /// and the persisted device has settled; tracked for
  /// [RecorderController.settleOwnershipMigrationsForTesting].
  void _startOwnershipMigration(String? fromRawId, ScannedDevice target) {
    final f = () async {
      try {
        await _exportProvenanceLoaded;
        await _takeIdentityLoaded;
        await _persistedDeviceLoaded;
      } catch (_) {
        return;
      }
      if (!_disposed) {
        await _migrateOwnershipForDevice(fromRawId, target, notify: true);
      }
    }();
    _ownershipMigrationFutures.add(f);
    unawaited(f.whenComplete(() => _ownershipMigrationFutures.remove(f)));
  }

  /// The saved device_info serial of [saved] (trimmed) when non-empty,
  /// else null. Shared by the scan match and `connect()` so both decide
  /// "is a saved serial armed?" identically.
  String? _savedSerialFor(ScannedDevice? saved) {
    if (saved == null) return null;
    final info =
        infoForDevice(saved.id) ??
        (_lastKnownInfoDeviceId == saved.id ? lastKnownInfo : null);
    final sn = info?.serialNumber.trim() ?? '';
    return sn.isEmpty ? null : sn;
  }

  Future<void> _startBoundDeviceReconnect() async {
    if (connected ||
        phase == AppPhase.scanning ||
        phase == AppPhase.connecting ||
        _ble.isConnecting) {
      return;
    }
    _setStatus(M.autoConnectingBound);
    await startScan();
  }

  /// Record the target recorder identity captured for the pending shortcut
  /// request. An unknown target (neither id nor MAC yet) stays unknown so a
  /// concurrent connect may claim the request until persisted state resolves.
  void _captureRecordingShortcutTarget(ScannedDevice? target) {
    if (target == null) return;
    final id = target.id.isEmpty ? null : target.id;
    final mac = target.macAddress;
    if (id == null && mac == null) return;
    _recordingShortcutTargetId = id;
    _recordingShortcutTargetMac = mac;
    _recordingShortcutTargetKnown = true;
  }

  bool _deviceMatchesRecordingShortcutTarget(ScannedDevice d) {
    if (!_recordingShortcutTargetKnown) return true;
    final targetId = _recordingShortcutTargetId;
    final targetMac = _recordingShortcutTargetMac;
    if (targetId != null && d.id == targetId) return true;
    if (targetMac != null &&
        d.macAddress != null &&
        d.macAddress == targetMac) {
      return true;
    }
    return false;
  }

  /// Whether a resolved target identity still matches the device the bound
  /// connect attempt claimed. Missing claim identity cannot prove a mismatch.
  bool _shortcutTargetMatchesClaimedDevice() {
    if (!_recordingShortcutTargetKnown) return true;
    final claimedId = _recordingShortcutConnectDeviceId;
    final claimedMac = _recordingShortcutConnectDeviceMac;
    if (claimedId == null && claimedMac == null) return true;
    final targetId = _recordingShortcutTargetId;
    final targetMac = _recordingShortcutTargetMac;
    if (claimedId != null && targetId != null && claimedId == targetId) {
      return true;
    }
    if (claimedMac != null && targetMac != null && claimedMac == targetMac) {
      return true;
    }
    return false;
  }

  /// Bind a pending shortcut request to the connect attempt that just started.
  /// A request already owned by another attempt, or whose known target is a
  /// different recorder, is discarded instead of riding along.
  void _claimRecordingShortcutForConnect(
    int attemptEpoch,
    ScannedDevice device,
  ) {
    if (!_recordingShortcutPending) return;
    final boundEpoch = _recordingShortcutConnectEpoch;
    if (boundEpoch != null && boundEpoch != attemptEpoch) {
      _finishRecordingShortcut();
      return;
    }
    if (_recordingShortcutTargetKnown &&
        !_deviceMatchesRecordingShortcutTarget(device)) {
      _finishRecordingShortcut();
      return;
    }
    _recordingShortcutConnecting = true;
    _recordingShortcutConnectEpoch = attemptEpoch;
    _recordingShortcutConnectDeviceId = device.id;
    _recordingShortcutConnectDeviceMac = device.macAddress;
    _recordingShortcutTimer?.cancel();
    _recordingShortcutTimer = null;
  }

  /// Called when a connect attempt leaves its async chain. The attempt stops
  /// owning the request; if it still owns the controller state and a dead link
  /// ended the attempt, the pending shortcut fails once with disconnect copy.
  void _releaseRecordingShortcutForConnect(int attemptEpoch) {
    final stillActive = _activeConnectAttemptEpoch == attemptEpoch;
    if (stillActive) _activeConnectAttemptEpoch = null;
    final boundToAttempt =
        _recordingShortcutPending &&
        _recordingShortcutConnectEpoch == attemptEpoch;
    if (boundToAttempt) {
      _finishRecordingShortcut();
    }
    if (!stillActive ||
        _disposed ||
        _explicitDisconnect ||
        attemptEpoch != _connectAttemptEpoch) {
      return;
    }
    final deadLink = !connected || !_ble.isConnected;
    if (deadLink) {
      // A silent `isConnected` drop emits no connectionState event, so this
      // release is the only place that can retire the dead link. Keeping
      // `connected = true` makes offline paths (`_tryAutoConnectBoundDevice`,
      // `_canRetryBoundConnection`, `canStartRecording`) treat it as live.
      connected = false;
      _acceptDeviceInfo = false;
      if (phase == AppPhase.connecting ||
          phase == AppPhase.ready ||
          phase == AppPhase.busy) {
        phase = AppPhase.idle;
      }
    } else if (phase == AppPhase.connecting) {
      phase = AppPhase.idle;
    }
    if (!boundToAttempt) return;
    _setStatus(M.shortcutNotStarted);
    _setError(M.disconnectedReconnect);
    notifyListeners();
  }

  bool _isRecordingShortcutCurrent(int epoch) =>
      !_disposed &&
      _recordingShortcutPending &&
      epoch == _recordingShortcutEpoch;

  void _startRecordingShortcutScanTimeout(int requestEpoch) {
    _recordingShortcutTimer?.cancel();
    _recordingShortcutTimer = Timer(recordingShortcutScanTimeout, () {
      if (!_isRecordingShortcutCurrent(requestEpoch) ||
          _recordingShortcutConnecting) {
        return;
      }
      _failRecordingShortcut(M.shortcutScanTimeout);
    });
  }

  void _finishRecordingShortcut() {
    _recordingShortcutEpoch++;
    _recordingShortcutPending = false;
    _recordingShortcutConnecting = false;
    _recordingShortcutConnectEpoch = null;
    _recordingShortcutConnectDeviceId = null;
    _recordingShortcutConnectDeviceMac = null;
    _recordingShortcutTargetId = null;
    _recordingShortcutTargetMac = null;
    _recordingShortcutTargetKnown = false;
    _recordingShortcutTimer?.cancel();
    _recordingShortcutTimer = null;
  }

  /// Fails the pending shortcut request with [message] as the error copy.
  ///
  /// [message] is either a catalog [UserMessage] (re-rendered on locale
  /// changes), a [UserFacingException], or an already-localized legacy string.
  void _failRecordingShortcut(Object message) {
    _finishRecordingShortcut();
    _setStatus(M.shortcutNotStarted);
    if (message is UserMessage) {
      _setError(message);
    } else if (message is UserFacingException) {
      _setError(message.message);
    } else {
      _setErrorText(message as String);
    }
    notifyListeners();
  }

  /// Returns null when there was no shortcut request, true for success/no-op,
  /// and false when the BLE start command failed.
  Future<bool?> _runPendingRecordingShortcutIfReady() async {
    if (!_recordingShortcutPending || _recordingShortcutStarting) return null;
    if (recording) {
      _finishRecordingShortcut();
      _setStatus(M.recording);
      notifyListeners();
      return true;
    }
    if (!connected || !_ble.isConnected) return null;
    if (_wifiExportBlocksRecording) {
      _failRecordingShortcut(M.exportingCannotStart);
      return false;
    }
    if (blocksNewTake) {
      _failRecordingShortcut(
        _finalizingInProgress ? M.savingTryAgainButton : M.deviceBusyPressAgain,
      );
      return false;
    }

    _finishRecordingShortcut();
    _recordingShortcutStarting = true;
    try {
      final started = await _startRecordChecked();
      if (!started && !_disposed && !_explicitDisconnect) {
        _setStatus(M.shortcutNotStarted);
        notifyListeners();
      }
      return started;
    } finally {
      _recordingShortcutStarting = false;
    }
  }

  Future<void> _tryAutoConnectBoundDevice(List<ScannedDevice> scanned) async {
    if (!bound ||
        connected ||
        phase == AppPhase.connecting ||
        _ble.isConnecting ||
        // The user disconnected on purpose. `forceDisconnect` stops the scan,
        // but a result batch already in flight on the stream still lands here;
        // it must not reconnect (and, once the link is up, clear) that window.
        _explicitDisconnect) {
      return;
    }
    final saved = lastKnownDevice;
    if (saved == null) return;

    ScannedDevice? target;
    for (final candidate in scanned) {
      if (sameRecorderDevice(candidate, saved)) {
        target = candidate;
        break;
      }
    }
    if (target == null) return;

    await connect(target);
  }

  /// Snapshots the current device state and queues it for serial persistence.
  ///
  /// Every persistence trigger goes through this one entry point. The snapshot
  /// is taken now, not when the write runs; the queue coalesces superseded
  /// snapshots and writes in order, so a fast A→B switch always ends with B on
  /// disk even if A's write is still in flight.
  void _scheduleDevicePersist() {
    if (_disposed) return;
    final d = activeDevice ?? lastKnownDevice;
    // Only persist battery/info that provably belongs to the saved device;
    // DeviceStore rejects a mismatched `infoDeviceId` as a second guard.
    final model = infoForDevice(d?.id);
    _devicePersist.schedule((
      bound: bound,
      device: d,
      info: d == null ? null : model,
      infoDeviceId: d != null && model != null ? d.id : null,
    ));
  }

  Future<void> _writeDeviceSnapshot(_DeviceSnapshot snapshot) async {
    if (_disposed) return;
    final d = snapshot.device;
    if (d == null && !snapshot.bound) {
      await DeviceStore.clear();
      return;
    }
    await DeviceStore.save(
      bound: snapshot.bound,
      device: d,
      info: snapshot.info,
      infoDeviceId: snapshot.infoDeviceId,
    );
  }

  /// True when the chain that captured [epoch] no longer owns the state.
  bool _connectChainSuperseded(int epoch) =>
      _disposed ||
      epoch != _connectAttemptEpoch ||
      !connected ||
      !_ble.isConnected;

  /// True while the handshake that captured [epoch] still belongs to a live
  /// link. A finished handshake on a dead link must publish nothing.
  bool _handshakeSessionAlive(int epoch) =>
      !_disposed &&
      epoch == _connectAttemptEpoch &&
      connected &&
      _ble.isConnected;

  /// True while [epoch] still owns the current connect generation on a live
  /// controller state. Unlike [_handshakeSessionAlive], a wire deadline that
  /// disconnects the underlying link does not supersede the epoch: that
  /// failure belongs to this link and must still be reported. A teardown, a
  /// drop, a new connect attempt or dispose must publish nothing late.
  bool _handshakeEpochCurrent(int epoch) =>
      !_disposed && epoch == _connectAttemptEpoch && connected;

  void _restoreReadyAfterHandshake(int epoch) {
    if (_handshakeSessionAlive(epoch) && phase == AppPhase.busy) {
      phase = AppPhase.ready;
    }
  }

  String _firmwareVersionFor(String? deviceId) {
    if (deviceId == null) return '';
    return infoForDevice(deviceId)?.firmwareVersion ?? '';
  }

  /// Firmware clause for an error about [deviceId] (null = current owner).
  ///
  /// Connect passes the attempt target explicitly: its catch resets
  /// `activeDevice` to `lastKnownDevice`, and a failed *new* device must never
  /// borrow the previous device's firmware.
  String? _firmwareClauseFor({
    String? deviceId,
    bool includeUnknown = true,
    AppLocalizations? l10n,
  }) => FirmwareCompat.failureClause(
    _firmwareVersionFor(deviceId ?? _currentDeviceId),
    unknownClause: includeUnknown,
    l10n: l10n ?? AppL10n.current,
  );

  /// Clear the possibly-open take only for the current device (and any
  /// unknown-owner wildcard). A fresh proof for device B must not clear A's
  /// unresolved take.
  void _clearDeviceTakeMayBeOpenForCurrentDevice() {
    _clearTakeLatchForCurrentDevice(_deviceTakeMayBeOpenDevices);
    // The same proof also ends this App's ownership of the current take.
    _appTakeStarted = false;
  }

  Future<void> _finishTimedOutScan() async {
    if (_recordingShortcutPending && _recordingShortcutConnectEpoch == null) {
      _failRecordingShortcut(M.shortcutScanTimeout);
    }
    await stopScan();
    _scheduleBoundReconnect();
  }

  void _onAdapterOn(bool on) {
    if (_disposed || !on) return;
    // Reuse the one fail-closed gate that already encodes the user's explicit
    // disconnect, busy export, Wi-Fi session, connect-in-flight and idle-phase
    // requirements. This path must never bypass `_explicitDisconnect`.
    if (!_canRetryBoundConnection) return;
    _resetBoundReconnectBackoff();
    unawaited(startScan());
  }

  void _scheduleBoundReconnect({Object? retryReason}) {
    // startScan awaits the BLE stack before this point; the controller can be
    // disposed in the meantime, and a timer must not outlive it.
    if (_disposed) return;
    if (!_canRetryBoundConnection || _boundReconnectTimer != null) return;
    final index = _boundReconnectAttempt < RecorderController._boundReconnectDelays.length
        ? _boundReconnectAttempt
        : RecorderController._boundReconnectDelays.length - 1;
    final delay = RecorderController._boundReconnectDelays[index];
    _boundReconnectAttempt++;
    final String reasonKey;
    if (retryReason == null) {
      reasonKey = M.retryReasonDeviceNotFound.key;
    } else if (retryReason is UserMessage) {
      reasonKey = retryReason.key;
    } else if (retryReason is UserFacingException) {
      reasonKey = retryReason.message.key;
    } else {
      reasonKey = '$retryReason';
    }
    _setStatus(M.autoRetry(reasonKey, delay.inSeconds));
    notifyListeners();
    _boundReconnectTimer = Timer(delay, () {
      _boundReconnectTimer = null;
      if (_canRetryBoundConnection) {
        unawaited(startScan());
      }
    });
  }

  void _resetBoundReconnectBackoff() {
    _boundReconnectTimer?.cancel();
    _boundReconnectTimer = null;
    _boundReconnectAttempt = 0;
  }

  /// Scope reset/sync feedback to the device being connected.
  ///
  /// Connecting to the same device keeps a reset success notice (the expected
  /// reboot/reconnect path); switching to another device drops A's pending
  /// action and message so a late A ACK can never appear under B. A device
  /// switch also drops A's finalize-tail claims and pending deletes: both are
  /// addressed by `fileId` alone, which is only unique per recorder.
  void _beginDeviceActionScope(ScannedDevice? target) {
    final targetId = target?.id;
    final targetOwner = _ownershipIdFor(target);
    if (targetOwner != _currentOwnershipId) {
      _retireAppTakeOnDeviceSwitch(targetId);
      _dropDeviceDeleteStateForOtherDevice(targetId);
    }
    if (_deviceActionMessage != null &&
        _ownershipIdForRawId(_deviceActionMessageDeviceId) != targetOwner) {
      _clearDeviceActionState();
    }
    final pending = _pendingDeviceAction;
    if (pending != null &&
        (_ownershipIdForRawId(pending.deviceId) != targetOwner ||
            pending.kind != _DeviceActionKind.reset)) {
      _pendingDeviceAction = null;
    }
  }

  /// Retires in-memory App take state when [connect] targets another recorder.
  ///
  /// A passive link drop keeps the old device's owner-scoped stop latch so a
  /// reconnect to that same recorder can still stop its open take. Switching
  /// to a different recorder is a hard boundary for the in-memory take: its
  /// journal row becomes interrupted, and its token/paused memo must never
  /// leak into the new device's device-key take or make exit send `00` there.
  void _retireAppTakeOnDeviceSwitch(String? targetId) {
    if (_ownershipIdForRawId(targetId) == _currentOwnershipId) return;
    final take = _appTake;
    if (take != null) {
      _dropAppTake(
        reason: 'device switched to ${targetId ?? "-"}',
        phase: TakePhase.interrupted,
        fileId: take.fileId ?? _deviceReportedFileId,
      );
    }
    final memo = _pausedAppTakeMemo;
    if (memo != null) {
      _journalTake(
        token: memo.token,
        owner: TakeOwner.app,
        phase: TakePhase.interrupted,
        fileId: memo.fileId,
        startedAt: memo.startedAt,
        preStartIds: memo.preStartIds,
        fileIdWasPreExisting: memo.fileIdWasPreExisting,
        identityUnproven: memo.identityUnproven,
      );
      if (_takeToken == memo.token) {
        _rememberRetiredPreStartIds(memo.token, take: memo);
        _takeToken = null;
      }
      _pausedAppTakeMemo = null;
    }
    final token = _takeToken;
    if (token != null) {
      if (token > 0) {
        _finishOrphanToken(
          token,
          phase: TakePhase.interrupted,
          fileId: _deviceReportedFileId,
        );
      } else {
        _finishNonAppToken(token);
      }
    }
    _appTakeStarted = false;
    _resumeHint = null;
    _resumePendingTake = null;
    _restoredTake = null;
    _clearAttemptBackgroundSink();
  }

  /// Forget delete intents that belong to the recorder being left behind.
  ///
  /// The device file is never deleted from the new device and the local copy
  /// is kept; only the in-memory claim/candidate is dropped.
  void _dropDeviceDeleteStateForOtherDevice(String? targetId) {
    if (_offlineDeleteClaims.isEmpty &&
        _pendingDeviceDeletes.isEmpty &&
        _deviceDeleteStatuses.isEmpty) {
      return;
    }
    final droppedClaims = _offlineDeleteClaims.length;
    final droppedCandidates = _pendingDeviceDeletes.length;
    _offlineDeleteClaims.clear();
    _pendingDeviceDeletes.clear();
    // File ids are only unique per recorder, so a decision recorded for the
    // previous device must never be shown for the next one.
    _clearDeviceDeleteStatuses();
    _deviceDeleteRetryTimer?.cancel();
    _deviceDeleteRetryTimer = null;
    _deviceDeleteFlushTimer?.cancel();
    _deviceDeleteFlushTimer = null;
    _deviceDeleteRetryAttempts = 0;
    _deviceDeleteDirty = false;
    stderr.writeln(
      '[MicMode] drop $droppedClaims claim(s) and $droppedCandidates '
      'delete candidate(s): switching to device ${targetId ?? "-"}',
    );
    unawaited(_persistSettings());
  }

  void _clearDeviceActionState() {
    _deviceActionMessage = null;
    _deviceActionMessageDeviceId = null;
    deviceActionFailed = false;
  }

  _PendingDeviceAction _recordPendingDeviceAction(_DeviceActionKind kind) {
    final action = _PendingDeviceAction(
      kind: kind,
      deviceId: _currentDeviceId,
      epoch: _connectionEpoch,
      startedAt: _deleteClock.elapsed,
      allowDrop: kind == _DeviceActionKind.reset,
    );
    _pendingDeviceAction = action;
    return action;
  }

  /// Consume a reset/sync ACK only when it matches the action in flight.
  ///
  /// Both commands answer with an id-only ACK and no device identity, so the
  /// captured device + link epoch are the whole correlation. Reset additionally
  /// tolerates the expected reboot drop for a bounded window; sync never does.
  void _handleDeviceActionAck(_DeviceActionKind kind, bool success) {
    final pending = _pendingDeviceAction;
    if (pending == null || pending.kind != kind) return;
    if (_ownershipIdForRawId(pending.deviceId) != _currentOwnershipId) {
      return;
    }
    final elapsed = _deleteClock.elapsed - pending.startedAt;
    final dropWindowOpen =
        pending.allowDrop && elapsed <= RecorderController._resetActionDropWindow;
    final accepted = kind == _DeviceActionKind.reset
        ? (connected && pending.epoch == _connectionEpoch) || dropWindowOpen
        : connected && pending.epoch == _connectionEpoch;
    if (!accepted) return;
    _pendingDeviceAction = null;
    final l10n = AppL10n.current;
    _deviceActionMessage = switch (kind) {
      _DeviceActionKind.reset =>
        success ? l10n.statusDeviceResetDone : l10n.errorDeviceResetFailed,
      _DeviceActionKind.syncTime =>
        success ? l10n.statusClockSynced : l10n.errorClockSyncFailed,
    };
    _deviceActionMessageDeviceId = pending.deviceId ?? _currentDeviceId;
    deviceActionFailed = !success;
    notifyListeners();
  }

  /// Why a connect request must be refused, or null when it may proceed.
  ///
  /// Runs before any state change so a refused request never steals the
  /// active slot or flips the phase. `blocksRecordingControl` deliberately
  /// excludes the interruptible auto-transfer.
  UserMessage? _connectBlockedReason(ScannedDevice? target) =>
      _connectBlockedReasonForId(target?.id, target: target);

  UserMessage? _connectBlockedReasonForId(
    String? targetId, {
    ScannedDevice? target,
  }) {
    if (isWifiExportSession || isExporting) {
      return M.exportingCannotConnect;
    }
    if (blocksRecordingControl) {
      return M.deviceBusyLater;
    }
    // A live take owns the current link. Switching or tearing it down while
    // recording would drop the active stream, so reconnect waits for stop.
    if (recording) {
      return M.connectBlockedRecording;
    }
    // A paused take is still open on the device. Switching to a different
    // device would abandon it; reconnecting the same device is allowed.
    final targetOwner = target != null
        ? _ownershipIdFor(target)
        : _ownershipIdForRawId(targetId);
    if (recordingPaused && targetOwner != _currentOwnershipId) {
      return M.pausedResumeOrStop;
    }
    return null;
  }

  /// Clears every per-link encryption artifact before a new link or after a
  /// teardown. A pending handshake settles `false` immediately so its callers
  /// never wait for the old link's timeout; the ECDH keypair is discarded so
  /// the next link derives a fresh one.
  void _resetEncryptSessionForNewLink() {
    encryptReady = false;
    final handshake = _encryptCompleter;
    if (handshake != null && !handshake.isCompleted) {
      handshake.complete(false);
    }
    _encryptCompleter = null;
    _encryptHandshakeEpoch = null;
    _encryptInFlight = null;
    _crypto.resetSession();
  }

  /// Finalizes the live BLE export before the link is torn down.
  ///
  /// Idempotent: concurrent callers share the same in-flight stop, and a
  /// completed stop simply runs again (a no-op once the stream detached). The
  /// finalize reason is `stop`, which is not a 1A0A `done`, so it can never
  /// queue a device delete.
  Future<void> _stopRealtimeBeforeDisconnect() {
    final inFlight = _realtimeStopInFlight;
    if (inFlight != null) return inFlight;
    late final Future<void> future;
    future = _realtime
        .stop()
        .then<void>((_) {})
        .catchError((Object error) {
          debugPrint('[Realtime] stop before disconnect failed: $error');
        })
        .whenComplete(() {
          if (identical(_realtimeStopInFlight, future)) {
            _realtimeStopInFlight = null;
          }
        });
    _realtimeStopInFlight = future;
    return future;
  }

  Future<bool> _establishEncryptSessionOnce({required Duration timeout}) async {
    if (!_ble.isConnected) return false;
    if (encryptReady && _crypto.hasSession) return true;

    // The link generation this handshake belongs to. A handshake that settles
    // after a teardown or a drop must publish nothing.
    final handshakeEpoch = _connectAttemptEpoch;
    if (!_handshakeEpochCurrent(handshakeEpoch)) return false;

    final mac =
        activeDevice?.macAddress ??
        info?.boxMac ??
        activeDevice?.id ??
        'unknown';
    _setStatus(M.preparingDevice);
    phase = AppPhase.busy;
    notifyListeners();

    final completer = _encryptCompleter = Completer<bool>();
    _encryptHandshakeEpoch = handshakeEpoch;
    try {
      final pub = _crypto.ensureKeyPair();
      // Feishu stores MAC on EncryptMessageDispatch for session storage key.
      logs = [
        'ENCRYPT TX pub ${pub.length}B mac=$mac',
        ...logs,
      ].take(80).toList();
      await _writeWire(DeviceCommands.notifyEncryptPublicKey(pub));
      // The field may be cleared by a teardown while the write is in flight;
      // the local reference still resolves the handshake instead of throwing.
      final ok = await completer.future.timeout(timeout);
      if (!_handshakeSessionAlive(handshakeEpoch)) {
        // The link/epoch this handshake belonged to is gone. Publish nothing:
        // the drop path already reset encryptReady/phase and armed a scan.
        return false;
      }
      encryptReady = ok;
      _setStatus(ok ? M.deviceReady : M.devicePrepareFailed);
      phase = AppPhase.ready;
      notifyListeners();
      return ok;
    } on TimeoutException {
      // A teardown, a newer connect attempt or dispose superseded this
      // handshake while the timeout fired: do not publish an error on a link
      // the controller no longer owns.
      if (!_handshakeEpochCurrent(handshakeEpoch)) return false;
      encryptReady = false;
      _setError(
        _devicePrepareTimeoutMessage(_firmwareVersionFor(_currentDeviceId)),
      );
      _setStatus(M.devicePrepareTimeout);
      _restoreReadyAfterHandshake(handshakeEpoch);
      notifyListeners();
      return false;
    } catch (e) {
      // A forced teardown fails the in-flight write synchronously; a newer
      // connect attempt abandons it the same way. Never surface that stale
      // failure as an error or notify after the link is gone / disposed.
      if (!_handshakeEpochCurrent(handshakeEpoch)) return false;
      logAppError('encrypt session', e);
      encryptReady = false;
      final l10n = AppL10n.current;
      _setErrorText(
        FirmwareCompat.appendClause(
          bleErrorText(e),
          _firmwareClauseFor(includeUnknown: false, l10n: l10n),
          l10n: l10n,
        ),
      );
      // The optimistic 「正在准备设备…」 label must not outlive the failure,
      // but a newer status from a concurrent packet/flow must win.
      if (_statusSource == M.preparingDevice ||
          (_statusSource == null && statusMessage == '正在准备设备…')) {
        _setStatus(null);
      }
      _restoreReadyAfterHandshake(handshakeEpoch);
      notifyListeners();
      return false;
    } finally {
      if (identical(_encryptCompleter, completer)) {
        _encryptCompleter = null;
        if (_encryptHandshakeEpoch == handshakeEpoch) {
          _encryptHandshakeEpoch = null;
        }
      }
    }
  }

  /// Poll device info while connected so mic/case battery stay fresh.
  /// Live 0x01/0x03 pushes are also handled, but many firmwares only update on query.
  void _startBatteryPoll() {
    _batteryPollTimer?.cancel();
    if (!connected) return;
    _batteryPollTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (!connected || !_ble.isConnected) return;
      if (phase == AppPhase.busy || phase == AppPhase.connecting) return;
      if (isWifiExportSession || isExporting) return;
      unawaited(refreshInfo(silent: true));
    });
  }

  void _stopBatteryPoll() {
    _batteryPollTimer?.cancel();
    _batteryPollTimer = null;
  }

  /// The self-test's start: the same flow, tagged with its attempt id.
  ///
  /// The tag is what lets the controller inject the minted take token for
  /// *this* press only (a normal start never injects one), so a queued
  /// self-test that a normal start takes over can never adopt — and stop —
  /// the take the user just started.
  Future<bool> _startRecordForSelfTest(int attempt) async {
    if (_startCancelNotice) clearStartCancelNotice();
    try {
      return await _startRecordChecked(attempt);
    } finally {
      _cancelledSelfTestAttempts.remove(attempt);
    }
  }

  /// The self-test start window closed without a token: remember [attempt] so
  /// its late continuation cannot send `01`, mint a token, or start ASR.
  /// Attempt ids are monotonic; a newer retry never clears this marker.
  void _onSelfTestStartTimeout(int attempt) {
    _cancelledSelfTestAttempts.add(attempt);
    if (_startQueued && _startQueuedAttemptId == attempt) {
      _cancelQueuedSelfTestStart(attempt);
    }
  }

  /// Stops the self-test's take — but only while it is still *this* take.
  ///
  /// The token guard is the ownership proof: a superseded or queued run never
  /// stops a take it does not own, and the "当前没有录音" path is never hit.
  Future<void> _stopSelfTestTake(int _, int takeToken) async {
    if (_disposed) return;
    if (_takeToken != takeToken || !(recording || recordingPaused)) return;
    await stopRecord();
  }

  /// Drops a queued self-test start that still belongs to [attempt].
  bool _cancelQueuedSelfTestStart(int attempt) {
    if (!_startQueued || _startQueuedAttemptId != attempt) return false;
    // Detach the ownership first: `_clearQueuedStart` must not report this
    // attempt as abandoned (the runner finishes it as cancelled instead).
    _startQueuedAttemptId = null;
    _clearQueuedStart();
    return true;
  }

  bool _selfTestAttemptCancelled(int? attempt) =>
      attempt != null && _cancelledSelfTestAttempts.contains(attempt);

  void _schedulePostBindFileRefresh() {
    _postBindFileRefreshTimer?.cancel();
    _postBindFileRefreshTimer = Timer(const Duration(milliseconds: 700), () {
      if (!connected || !bound || isExporting || needsWifiJoin) return;
      unawaited(listFiles());
    });
  }

  void _observeBatteryPercent(int? percent, String? deviceId) {
    if (deviceId != _lowBatteryLatchDeviceId) {
      _lowBatteryLatchDeviceId = deviceId;
      _lowBatteryLatched = false;
    }
    if (percent == null) return;
    if (percent > RecorderController.lowBatteryPercent) {
      _lowBatteryLatched = false;
      return;
    }
    if (_lowBatteryLatched) return;
    _lowBatteryLatched = true;
    unawaited(SystemNotifications.instance.notify(AppNotificationKind.lowBattery));
  }

  void _onEncryptResponse(DecodedPacket p) {
    // Feishu EncryptMessageDispatch: need full frame ≥ 106
    // device pubkey @9 (65B), shared @74 (32B)
    final raw = p.raw;
    logs = [
      'ENCRYPT RX ok=${p.isSuccess} len=${raw.length}',
      ...logs,
    ].take(80).toList();
    final completer = _encryptCompleter;
    if (completer == null || completer.isCompleted) return;
    // A reply from a dead/previous link must not complete a newer handshake or
    // recreate session state after teardown.
    if (_encryptHandshakeEpoch != _connectAttemptEpoch ||
        !connected ||
        !_ble.isConnected) {
      return;
    }
    if (raw.length < 106) {
      completer.complete(false);
      return;
    }
    final devPub = Uint8List.fromList(raw.sublist(9, 74));
    final devShared = Uint8List.fromList(raw.sublist(74, 106));
    final ok = _crypto.completeHandshake(
      devicePublicKey: devPub,
      deviceSharedKey: devShared,
    );
    if (!identical(_encryptCompleter, completer) ||
        completer.isCompleted ||
        _encryptHandshakeEpoch != _connectAttemptEpoch) {
      return;
    }
    encryptReady = ok;
    completer.complete(ok);
  }
}
