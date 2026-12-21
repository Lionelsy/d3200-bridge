part of '../wifi_export_service.dart';

extension _WifiExportAutoJoin on WifiExportService {
  Future<({String message, WifiAutoJoinStage? autoJoinStage})>
  _autoJoinSoftAp(
    String ssid,
    String password,
    int runEpoch,
    int sessionToken,
  ) async {
    final manual = AppL10n.current.wifiProgressJoinHotspot(ssid);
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

    Future<WifiAutoJoinStatus> joinFuture;
    try {
      joinFuture = joiner.joinHidden(ssid: ssid, password: password);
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
        unawaited(_restorePreviousNow('late join'));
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
        message: AppL10n.current.wifiProgressAutoJoinFailed(ssid),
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
    await _restorePreviousNow('teardown');
  }

  Future<void> _restorePreviousNow(String reason) async {
    final joiner = autoJoiner;
    if (joiner == null) return;
    try {
      await joiner.restorePrevious().timeout(autoJoinRestoreTimeout);
    } catch (e) {
      _log(
        'Wi-Fi restore previous network failed ($reason): '
        '${e.runtimeType}',
      );
    }
  }
}
