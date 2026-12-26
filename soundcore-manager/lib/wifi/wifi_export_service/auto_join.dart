part of '../wifi_export_service.dart';

extension _WifiExportAutoJoin on WifiExportService {
  Future<void> _prepareHotspotSession({
    required String ssid,
    required String deviceIp,
    required int runEpoch,
    required int sessionToken,
    required Completer<void> signal,
  }) async {
    final joiner = autoJoiner;
    if (joiner == null) return;
    final outcome = await _waitCancelable<WifiPrepareResult>(
      work: () => joiner.prepareSession(
        targetSsid: ssid,
        deviceIp: deviceIp,
      ),
      cap: autoJoinCapabilityTimeout,
      signal: signal,
      runEpoch: runEpoch,
    );
    if (outcome.kind == _WaitKind.cancelled ||
        _sessionEnded(runEpoch, sessionToken)) {
      throw WifiExportStateError(
        WifiExportErrorKind.cancelled,
        AppL10n.current.wifiErrorExportCancelled,
      );
    }
    if (outcome.kind == _WaitKind.value) {
      _hotspotSessionPrepared = true;
      _preparedAdminRequired = outcome.value!.adminRequiredForAssociation;
      _log(
        'Hotspot session prepared: admitted=${outcome.value!.admitted} '
        'previous=${outcome.value!.previous.kind.name}',
      );
    } else if (outcome.kind == _WaitKind.timeout) {
      // The platform prepare may still complete late; mark it prepared so
      // teardown still runs L + R and clears any journal it eventually wrote.
      _hotspotSessionPrepared = true;
      _log('Hotspot session prepare timed out');
    } else {
      _log(
        'Hotspot session prepare failed: '
        '${outcome.error?.runtimeType}',
      );
    }
  }

  Future<({String message, WifiAutoJoinStage? autoJoinStage})>
  _autoJoinSoftAp(
    String ssid,
    String password,
    int runEpoch,
    int sessionToken,
  ) async {
    final manual = AppL10n.current.wifiProgressJoinHotspot(ssid);
    String failureMessage([WifiAutoJoinStatus? status]) {
      final l = AppL10n.current;
      return switch (status) {
        WifiAutoJoinStatus.adminRequired => l.wifiProgressAutoJoinAdminRequired,
        WifiAutoJoinStatus.wifiOff => l.wifiProgressAutoJoinWifiOff,
        _ => l.wifiProgressAutoJoinFailed(ssid),
      };
    }

    final signal = _cancelSignal;

    void throwIfCancelled() {
      if (_sessionEnded(runEpoch, sessionToken)) {
        throw WifiExportStateError(
          WifiExportErrorKind.cancelled,
          AppL10n.current.wifiErrorExportCancelled,
        );
      }
    }

    if (_autoJoinActive) {
      final restoreOutcome = await _waitCancelable<bool>(
        work: () async {
          await _restoreAutoJoin(sessionToken: sessionToken);
          return true;
        },
        cap: autoJoinRestoreTimeout,
        signal: signal,
        runEpoch: runEpoch,
      );
      if (restoreOutcome.kind == _WaitKind.cancelled ||
          _sessionEnded(runEpoch, sessionToken)) {
        throw WifiExportStateError(
          WifiExportErrorKind.cancelled,
          AppL10n.current.wifiErrorExportCancelled,
        );
      }
    }
    throwIfCancelled();
    final joiner = autoJoiner;
    if (joiner == null || !autoJoinHotspot) {
      throwIfCancelled();
      return (message: manual, autoJoinStage: null);
    }

    final capability = await _waitCancelable<bool>(
      work: () => joiner.canAutoJoin,
      cap: autoJoinCapabilityTimeout,
      signal: signal,
      runEpoch: runEpoch,
    );
    if (capability.kind == _WaitKind.cancelled ||
        _sessionEnded(runEpoch, sessionToken)) {
      throw WifiExportStateError(
        WifiExportErrorKind.cancelled,
        AppL10n.current.wifiErrorExportCancelled,
      );
    }
    if (capability.kind == _WaitKind.error) {
      _log(
        'Wi-Fi auto-join capability failed: '
        '${capability.error.runtimeType}',
      );
    }
    if (capability.kind != _WaitKind.value || capability.value != true) {
      throwIfCancelled();
      return (message: manual, autoJoinStage: null);
    }
    if (_preparedAdminRequired) {
      throwIfCancelled();
      _log('Wi-Fi auto-join requires administrator authorization');
      return (
        message: failureMessage(WifiAutoJoinStatus.adminRequired),
        autoJoinStage: null,
      );
    }

    throwIfCancelled();
    _autoJoinActive = true;
    _autoJoinOwnerToken = sessionToken;
    final attempt = ++_autoJoinAttempt;
    throwIfCancelled();
    _emitForSession(
      sessionToken,
      _progress.copyWith(
        message: AppL10n.current.wifiProgressAutoJoining(ssid),
        autoJoinStage: WifiAutoJoinStage.joining,
        verifyingIntegrity: false,
      ),
    );

    final joinEndpoint = _progress.endpoint;
    Future<bool> Function()? confirmOnHotspot;
    if (joinEndpoint != null) {
      final endpoint = joinEndpoint;
      confirmOnHotspot = () => WifiExportService.isOnSoftApNetwork(endpoint);
    }
    Future<WifiAutoJoinStatus> joinFuture;
    try {
      joinFuture = joiner.joinHidden(
        ssid: ssid,
        password: password,
        confirmOnHotspot: confirmOnHotspot,
      );
    } catch (e) {
      _log('Wi-Fi auto-join rejected synchronously: ${e.runtimeType}');
      if (_autoJoinOwnerToken == sessionToken) {
        _autoJoinActive = false;
        _autoJoinOwnerToken = null;
      }
      throwIfCancelled();
      return (
        message: AppL10n.current.wifiProgressAutoJoinFailed(ssid),
        autoJoinStage: null,
      );
    }

    var joinSettled = false;
    WifiAutoJoinStatus? joinStatus;
    var lateRestoreStarted = false;
    var gaveUp = false;
    final outcomeCompleter = Completer<_JoinOutcome>();

    void finishOutcome(_JoinOutcome outcome) {
      if (!outcomeCompleter.isCompleted) outcomeCompleter.complete(outcome);
    }

    void restoreLateIfNeeded() {
      if (!_isLatestSession(sessionToken)) return;
      if (!lateRestoreStarted &&
          attempt == _autoJoinAttempt &&
          joinSettled &&
          joinStatus == WifiAutoJoinStatus.joined) {
        lateRestoreStarted = true;
        unawaited(_restorePreviousNow('late join', sessionToken: sessionToken));
      }
    }

    unawaited(
      joinFuture.then<void>(
        (status) {
          joinSettled = true;
          joinStatus = status;
          if (status == WifiAutoJoinStatus.joined &&
              gaveUp &&
              !lateRestoreStarted) {
            restoreLateIfNeeded();
          }
          finishOutcome(_JoinOutcome.status(status));
        },
        onError: (Object error, StackTrace stack) {
          _log('Wi-Fi auto-join failed: ${error.runtimeType}');
          joinSettled = true;
          joinStatus = WifiAutoJoinStatus.failed;
          finishOutcome(const _JoinOutcome.failed());
        },
      ),
    );
    unawaited(
      signal.future.then<void>(
        (_) => finishOutcome(const _JoinOutcome.cancelled()),
        onError: (Object _) => finishOutcome(const _JoinOutcome.cancelled()),
      ),
    );
    final timer = Timer(autoJoinTimeout, () {
      finishOutcome(const _JoinOutcome.timeout());
    });

    _JoinOutcome outcome;
    try {
      outcome = await outcomeCompleter.future;
    } finally {
      timer.cancel();
    }

    if (outcome.cancelled || _sessionEnded(runEpoch, sessionToken)) {
      gaveUp = true;
      restoreLateIfNeeded();
      throw WifiExportStateError(
        WifiExportErrorKind.cancelled,
        AppL10n.current.wifiErrorExportCancelled,
      );
    }
    if (outcome.timedOut) {
      gaveUp = true;
      restoreLateIfNeeded();
      throwIfCancelled();
      return (
        message: AppL10n.current.wifiProgressAutoJoinFailed(ssid),
        autoJoinStage: null,
      );
    }
    if (outcome.failed) {
      gaveUp = true;
      restoreLateIfNeeded();
      throwIfCancelled();
      _log('Wi-Fi auto-join status: ${WifiAutoJoinStatus.failed.name}');
      return (
        message: AppL10n.current.wifiProgressAutoJoinFailed(ssid),
        autoJoinStage: null,
      );
    }
    final status = outcome.status!;
    if (status != WifiAutoJoinStatus.joined) {
      gaveUp = true;
      restoreLateIfNeeded();
      throwIfCancelled();
      _log('Wi-Fi auto-join status: ${status.name}');
      return (
        message: failureMessage(status),
        autoJoinStage: null,
      );
    }
    throwIfCancelled();
    _log('Wi-Fi auto-join status: ${status.name}');
    return (
      message: AppL10n.current.wifiProgressAutoJoined(ssid),
      autoJoinStage: WifiAutoJoinStage.connected,
    );
  }

  Future<_WaitOutcome<T>> _waitCancelable<T>({
    required Future<T> Function() work,
    required Duration cap,
    required Completer<void> signal,
    required int runEpoch,
    Zone? listenerZone,
  }) {
    final completer = Completer<_WaitOutcome<T>>();
    var done = false;
    Timer? timer;
    void finish(_WaitOutcome<T> outcome) {
      if (done) return;
      done = true;
      timer?.cancel();
      timer = null;
      if (!completer.isCompleted) completer.complete(outcome);
    }

    unawaited(
      signal.future.then<void>(
        (_) => finish(_WaitOutcome<T>.cancelled()),
        onError: (Object _) => finish(_WaitOutcome<T>.cancelled()),
      ),
    );
    if (_cancelledSince(runEpoch)) {
      finish(_WaitOutcome<T>.cancelled());
      return completer.future;
    }
    timer = Timer(cap, () => finish(_WaitOutcome<T>.timeout()));
    Future<T> future;
    try {
      future = work();
    } catch (error) {
      finish(_WaitOutcome<T>.error(error));
      return completer.future;
    }
    void attach() {
      unawaited(
        future.then<void>(
          (value) => finish(_WaitOutcome<T>.value(value)),
          onError: (Object error, StackTrace stack) =>
              finish(_WaitOutcome<T>.error(error)),
        ),
      );
    }

    final zone = listenerZone;
    if (zone == null) {
      attach();
    } else {
      zone.run(attach);
    }
    return completer.future;
  }

  /// Error zone for listening to a caller-supplied probe future.
  ///
  /// A guarded child zone has a different error zone from futures created by
  /// its caller; errors cannot cross that boundary and would be reported as
  /// uncaught in the caller's zone instead of reaching our handler. When the
  /// current zone is itself an error zone, listen from its parent so a probe
  /// future passed in from the surrounding code stays in the same error zone.
  Zone _probeListenerZone() {
    final current = Zone.current;
    if (current.errorZone != current) return current;
    return current.parent ?? current;
  }

  Future<bool> _waitInterval(Duration duration, Completer<void> signal) {
    final completer = Completer<bool>();
    var done = false;
    Timer? timer;
    void finish(bool elapsed) {
      if (done) return;
      done = true;
      timer?.cancel();
      timer = null;
      if (!completer.isCompleted) completer.complete(elapsed);
    }

    unawaited(
      signal.future.then<void>(
        (_) => finish(false),
        onError: (Object _) => finish(false),
      ),
    );
    timer = Timer(duration, () => finish(true));
    return completer.future;
  }

  Future<void> _restoreAutoJoin({int? sessionToken}) async {
    if (sessionToken != null && !_isLatestSession(sessionToken)) return;
    if (!_autoJoinActive) return;
    _autoJoinActive = false;
    _autoJoinOwnerToken = null;
    await _leaveAndRestoreNow(
      'entry restore',
      endpoint: _progress.endpoint,
      sendBleClose: false,
      sessionToken: sessionToken,
    );
  }

  Future<void> _restorePreviousNow(String reason, {int? sessionToken}) async {
    await _leaveAndRestoreNow(
      reason,
      endpoint: _progress.endpoint,
      sendBleClose: true,
      sessionToken: sessionToken,
    );
  }

  /// Runs L then R through [autoJoiner] (without link teardown / BLE close).
  ///
  /// Returns the final UI stage. Never throws.
  Future<WifiAutoJoinStage?> _leaveAndRestoreNow(
    String reason, {
    WifiEndpoint? endpoint,
    required bool sendBleClose,
    int? sessionToken,
  }) async {
    final joiner = autoJoiner;
    if (joiner == null) {
      _autoJoinActive = false;
      _autoJoinOwnerToken = null;
      return null;
    }
    _autoJoinActive = false;
    _autoJoinOwnerToken = null;
    if (sendBleClose) {
      await _closeDeviceWifiWithReconnect();
    }
    Future<bool> Function()? probe;
    if (endpoint != null) {
      final ep = endpoint;
      probe = () => WifiExportService.isOnSoftApNetwork(ep);
    }
    WifiLeaveResult leaveResult = WifiLeaveResult.left;
    try {
      leaveResult = await joiner
          .leave(isOnHotspot: probe)
          .timeout(autoJoinLeaveTimeout);
    } catch (e) {
      _log(
        'Wi-Fi leave hotspot failed ($reason): ${e.runtimeType}',
      );
      leaveResult = WifiLeaveResult.failed;
    }
    _lastLeaveOutcome = leaveResult;
    WifiRestoreResult restoreResult = WifiRestoreResult.failed;
    if (leaveResult == WifiLeaveResult.left) {
      try {
        restoreResult = await joiner
            .restorePrevious(isOnHotspot: probe)
            .timeout(autoJoinRestoreTimeout);
      } catch (e) {
        _log(
          'Wi-Fi restore previous network failed ($reason): '
          '${e.runtimeType}',
        );
        restoreResult = WifiRestoreResult.failed;
      }
    }
    _lastRestoreOutcome = restoreResult;
    final stage = _hotspotStageFor(leaveResult, restoreResult);
    final attention = stage == WifiAutoJoinStage.attention;
    final tokenIsCurrent =
        sessionToken == null ||
        sessionToken <= 0 ||
        _isLatestSession(sessionToken);
    if (attention) {
      if (tokenIsCurrent) {
        _reportAttention(true);
        _startBleCloseRetry(sessionToken: sessionToken);
      }
    } else if (tokenIsCurrent) {
      _reportAttention(false);
      _cancelBleCloseRetry();
    }
    if (leaveResult != WifiLeaveResult.left ||
        restoreResult != WifiRestoreResult.restored &&
            restoreResult != WifiRestoreResult.left &&
            restoreResult != WifiRestoreResult.notOnDeviceHotspot) {
      _log(
        'Wi-Fi hotspot cleanup attention ($reason): '
        'leave=${leaveResult.name} restore=${restoreResult.name}',
      );
    } else {
      _log(
        'Wi-Fi hotspot cleanup done ($reason): '
        'leave=${leaveResult.name} restore=${restoreResult.name}',
      );
    }
    return stage;
  }

  WifiAutoJoinStage _hotspotStageFor(
    WifiLeaveResult leave,
    WifiRestoreResult restore,
  ) {
    if (leave != WifiLeaveResult.left) return WifiAutoJoinStage.attention;
    return switch (restore) {
      WifiRestoreResult.restored => WifiAutoJoinStage.restored,
      WifiRestoreResult.left ||
      WifiRestoreResult.notOnDeviceHotspot => WifiAutoJoinStage.left,
      WifiRestoreResult.noPreviousNetwork => WifiAutoJoinStage.left,
      WifiRestoreResult.failed ||
      WifiRestoreResult.ssidUnknown => WifiAutoJoinStage.attention,
    };
  }

  Future<void> _closeDeviceWifiWithReconnect() async {
    final reconnect = reconnectBleForClose;
    if (reconnect != null) {
      var connected = false;
      try {
        connected = await reconnect().timeout(bleReconnectBudget);
      } catch (e) {
        _log('BLE reconnect before close failed: ${e.runtimeType}');
        connected = false;
      }
      if (!connected) {
        _log('BLE reconnect budget exhausted; closeWifiMode skipped');
        return;
      }
    }
    try {
      // No outer timeout: the writer's own deadline arbitrates this frame.
      await bleWrite(DeviceCommands.closeWifiMode());
    } catch (e) {
      _log('closeWifiMode: $e');
    }
  }

  /// Full L + R cleanup for a transfer session (success, error or cancel).
  ///
  /// Idempotent per session token; a retry uses [forceRetry] to run again.
  Future<void> _cleanupHotspotForSession({
    required int sessionToken,
    WifiEndpoint? endpoint,
    required int runEpoch,
    required String reason,
    bool forceRetry = false,
  }) {
    if (!forceRetry &&
        _hotspotCleanupToken == sessionToken &&
        _hotspotCleanupFuture != null &&
        _hotspotCleanupFutureToken == sessionToken) {
      return _hotspotCleanupFuture!;
    }
    if (forceRetry) {
      // A user-initiated retry repeats all L steps, including BLE close.
      _deviceWifiCloseIssuedFor = null;
    }
    final future = _runCleanupHotspotForSession(
      sessionToken: sessionToken,
      endpoint: endpoint,
      runEpoch: runEpoch,
      reason: reason,
    );
    _hotspotCleanupToken = sessionToken;
    _hotspotCleanupFutureToken = sessionToken;
    _hotspotCleanupFuture = future;
    return future;
  }

  Future<void> _runCleanupHotspotForSession({
    required int sessionToken,
    WifiEndpoint? endpoint,
    required int runEpoch,
    required String reason,
  }) async {
    // A default (no auto-join) service may still cancel an idle transfer and
    // issue one closeWifiMode; with the platform joiner, token 0 means no
    // export session ever touched the device and cleanup must not reconnect
    // BLE or send anything.
    if (sessionToken <= 0 && autoJoiner != null) return;
    final latestAtStart = _isLatestSession(sessionToken);
    if (!latestAtStart) {
      // A newer session already owns the network and progress. Only release
      // link resources that still belong to this stale session; never close
      // the device Wi-Fi, leave/restore the network or clear newer state.
      await _teardownLink(
        closeDeviceWifi: false,
        sessionToken: sessionToken,
      );
      return;
    }
    final previous = _progress;
    final wasDone = previous.phase == ExportPhase.done;
    final canPublish =
        !_disposed &&
        reason != 'cancel' &&
        latestAtStart &&
        !_sessionEnded(runEpoch, sessionToken);
    final joiner = autoJoiner;
    final shouldLeave = joiner != null &&
        (_hotspotSessionPrepared || _autoJoinActive || reason == 'retry');

    if (canPublish && wasDone && joiner != null) {
      _emitForSession(
        sessionToken,
        previous.copyWith(
          phase: ExportPhase.leaving,
          message: AppL10n.current.wifiSheetLeavingHotspot,
          autoJoinStage: WifiAutoJoinStage.leaving,
          verifyingIntegrity: false,
        ),
      );
    }

    // L step 1: stop WebSocket / UDP without closing the device hotspot yet.
    await _teardownLink(
      closeDeviceWifi: false,
      sessionToken: sessionToken,
    );

    // L step 2: close the device hotspot over BLE (reconnect within budget).
    final issueClose = sessionToken == _activeSessionToken &&
        _deviceWifiCloseIssuedFor != sessionToken;
    if (issueClose) {
      _deviceWifiCloseIssuedFor = sessionToken;
      await _closeDeviceWifiWithReconnect();
    }

    if (!shouldLeave) {
      _hotspotSessionPrepared = false;
      _cancelBleCloseRetry();
      _reportAttention(false);
      return;
    }

    _autoJoinActive = false;
    _autoJoinOwnerToken = null;
    Future<bool> Function()? probe;
    if (endpoint != null) {
      final ep = endpoint;
      probe = () => WifiExportService.isOnSoftApNetwork(ep);
    }
    WifiLeaveResult leaveResult = WifiLeaveResult.left;
    try {
      leaveResult = await joiner
          .leave(isOnHotspot: probe)
          .timeout(autoJoinLeaveTimeout);
    } catch (e) {
      _log('Wi-Fi leave hotspot failed ($reason): ${e.runtimeType}');
      leaveResult = WifiLeaveResult.failed;
    }
    _lastLeaveOutcome = leaveResult;

    final stillLatestAfterLeave =
        latestAtStart && _isLatestSession(sessionToken);
    if (canPublish &&
        stillLatestAfterLeave &&
        wasDone &&
        leaveResult == WifiLeaveResult.left) {
      _emitForSession(
        sessionToken,
        previous.copyWith(
          phase: ExportPhase.leaving,
          message: AppL10n.current.wifiSheetLeavingHotspot,
          autoJoinStage: WifiAutoJoinStage.restoring,
          verifyingIntegrity: false,
        ),
      );
    }

    WifiRestoreResult restoreResult = WifiRestoreResult.failed;
    if (leaveResult == WifiLeaveResult.left) {
      try {
        restoreResult = await joiner
            .restorePrevious(isOnHotspot: probe)
            .timeout(autoJoinRestoreTimeout);
      } catch (e) {
        _log(
          'Wi-Fi restore previous network failed ($reason): '
          '${e.runtimeType}',
        );
        restoreResult = WifiRestoreResult.failed;
      }
    }
    _lastRestoreOutcome = restoreResult;
    _hotspotSessionPrepared = false;
    final stage = _hotspotStageFor(leaveResult, restoreResult);
    if (stage == WifiAutoJoinStage.attention) {
      _reportAttention(true);
      _startBleCloseRetry(sessionToken: sessionToken);
    } else {
      _reportAttention(false);
      _cancelBleCloseRetry();
    }
    _log(
      'Wi-Fi hotspot cleanup ($reason): leave=${leaveResult.name} '
      'restore=${restoreResult.name} stage=${stage.name}',
    );
    if (canPublish &&
        latestAtStart &&
        _isLatestSession(sessionToken) &&
        !_sessionEnded(runEpoch, sessionToken) &&
        wasDone) {
      _emitForSession(
        sessionToken,
        previous.copyWith(
          phase: ExportPhase.done,
          message: previous.message,
          autoJoinStage: stage,
          verifyingIntegrity: false,
        ),
      );
    }
  }

  void _cancelBleCloseRetry() {
    _bleCloseRetryGeneration++;
    _bleCloseRetryTimer?.cancel();
    _bleCloseRetryTimer = null;
  }

  void _startBleCloseRetry({int? sessionToken}) {
    _cancelBleCloseRetry();
    if (_disposed) return;
    final generation = _bleCloseRetryGeneration;
    final deadline = DateTime.now().add(bleCloseRetryWindow);
    void schedule() {
      if (generation != _bleCloseRetryGeneration || _disposed) return;
      if (!DateTime.now().isBefore(deadline)) {
        _bleCloseRetryTimer = null;
        return;
      }
      _bleCloseRetryTimer = Timer(bleCloseRetryInterval, () async {
        if (generation != _bleCloseRetryGeneration || _disposed) return;
        _bleCloseRetryTimer = null;
        if (sessionToken != null &&
            sessionToken > 0 &&
            !_isLatestSession(sessionToken)) {
          return;
        }
        await _closeDeviceWifiWithReconnect();
        if (generation != _bleCloseRetryGeneration || _disposed) return;
        schedule();
      });
    }

    schedule();
  }
}
