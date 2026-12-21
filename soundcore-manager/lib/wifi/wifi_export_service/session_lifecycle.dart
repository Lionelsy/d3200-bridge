part of '../wifi_export_service.dart';

extension _WifiExportSession on WifiExportService {
  /// Starts a new session, invalidates the previous cancel signal and detaches
  /// resources owned by the previous session so its late teardown cannot touch
  /// the new one. Runs synchronously before any await in [openSoftAp] or a
  /// direct transfer.
  int _beginSession() {
    _cancelBleCloseRetry();
    final previousSignal = _cancelSignal;
    _cancelSignal = Completer<void>();
    if (!previousSignal.isCompleted) previousSignal.complete();
    // Wake a previous session waiting for 1A05 immediately instead of letting
    // it linger until its own timeout; its waiter observes the superseded
    // token and aborts without publishing progress or running onConfigured.
    final previousConfig = _wifiConfigCompleter;
    _wifiConfigCompleter = null;
    if (previousConfig != null && !previousConfig.isCompleted) {
      previousConfig.completeError(
        WifiExportStateError(
          WifiExportErrorKind.cancelled,
          AppL10n.current.wifiErrorExportCancelled,
        ),
      );
    }
    final token = ++_sessionSeq;
    _activeSessionToken = token;
    _openSoftApTransferToken = null;
    _acceptingSlices = false;
    _detachPreviousSessionResources(token);
    return token;
  }

  void _detachPreviousSessionResources(int newToken) {
    if (_linkOwnerToken != null && _linkOwnerToken != newToken) {
      final oldTimer = _udpTimer;
      _udpTimer = null;
      final oldUdp = _udp;
      _udp = null;
      final oldWsSub = _wsSub;
      _wsSub = null;
      final oldWs = _ws;
      _ws = null;
      final oldClient = _wsClient;
      _wsClient = null;
      _linkOwnerToken = null;
      oldTimer?.cancel();
      try {
        oldUdp?.close();
      } catch (_) {}
      oldClient?.close(force: true);
      if (oldWsSub != null) {
        unawaited(
          oldWsSub
              .cancel()
              .timeout(const Duration(seconds: 1))
              .catchError((Object e) {
                _log('detach wsSub failed: ${e.runtimeType}');
              }),
        );
      }
      if (oldWs != null) {
        unawaited(
          oldWs.sink
              .close()
              .timeout(const Duration(seconds: 1))
              .catchError((Object e) {
                _log('detach ws sink failed: ${e.runtimeType}');
              }),
        );
      }
    }
    if (_bleSubOwnerToken != null && _bleSubOwnerToken != newToken) {
      final oldSub = _bleSub;
      _bleSub = null;
      _bleSubOwnerToken = null;
      if (oldSub != null) {
        unawaited(
          oldSub.cancel().catchError((Object e) {
            _log('detach bleSub failed: ${e.runtimeType}');
          }),
        );
      }
    }
    final done = _fileDone;
    if (done != null && !done.isCompleted) done.complete();
  }

  /// Whether [token]'s attempt still owns the per-attempt instance fields.
  ///
  /// Value equality on `_requestedFileId` cannot distinguish a newer attempt
  /// for the same fileId; the monotonic token can.
  bool _ownsAttempt(int token) => _activeAttemptToken == token;

  Future<Directory> _exportDir() => AppPaths.ensureExportsDirectory();

  Future<void> _teardownLink({
    required bool closeDeviceWifi,
    int? sessionToken,
  }) async {
    final token = sessionToken ?? _activeSessionToken;
    Timer? ownedUdpTimer;
    RawDatagramSocket? ownedUdp;
    StreamSubscription? ownedWsSub;
    WebSocketChannel? ownedWs;
    HttpClient? ownedWsClient;
    if (_linkOwnerToken == token) {
      ownedUdpTimer = _udpTimer;
      _udpTimer = null;
      ownedUdp = _udp;
      _udp = null;
      ownedWsSub = _wsSub;
      _wsSub = null;
      ownedWs = _ws;
      _ws = null;
      ownedWsClient = _wsClient;
      _wsClient = null;
      _linkOwnerToken = null;
    }
    StreamSubscription<DecodedPacket>? ownedBleSub;
    if (_bleSubOwnerToken == token) {
      ownedBleSub = _bleSub;
      _bleSub = null;
      _bleSubOwnerToken = null;
    }
    var issueClose = false;
    if (closeDeviceWifi &&
        token == _activeSessionToken &&
        _deviceWifiCloseIssuedFor != token) {
      _deviceWifiCloseIssuedFor = token;
      issueClose = true;
    }

    ownedUdpTimer?.cancel();
    try {
      ownedUdp?.close();
    } catch (_) {}
    // Force-closing the client interrupts a pending DNS/TCP/TLS handshake.
    ownedWsClient?.close(force: true);
    try {
      await ownedWsSub?.cancel().timeout(const Duration(seconds: 1));
    } catch (_) {}
    try {
      await ownedWs?.sink.close().timeout(const Duration(seconds: 1));
    } catch (_) {}

    if (issueClose) {
      try {
        // No outer timeout: the deadline belongs to the single writer
        // (wire arbiter / `_writeStreaming`) so a timed-out frame is removed
        // from its queue instead of being written later by a racing future.
        await bleWrite(DeviceCommands.closeWifiMode());
      } catch (e) {
        _log('closeWifiMode: $e');
      }
    }

    try {
      await ownedBleSub?.cancel();
    } catch (e) {
      _log('bleSub cancel failed: ${e.runtimeType}');
    }
  }

  Future<int?> _lengthOrNull(String path) async {
    try {
      return await File(path).length();
    } catch (_) {
      return null;
    }
  }
}
