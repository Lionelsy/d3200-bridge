part of '../asr_service.dart';

extension _AsrServiceTransportSession on AsrService {
  Future<void> _startInternal() async {
    try {
      if (!_settingsLoaded) {
        // A direct start() may run before the first explicit load; read the
        // persisted settings without overriding the starting health state.
        if (profilesEnabled) {
          await loadProfiles(publishHealth: false);
          await _syncLegacySettingsFromProfiles(publishHealth: false);
        } else {
          await _loadSettings(publishHealth: false);
        }
      }
      if (!_started || _shuttingDown) return;
      // Reuse the transport decision probe() just made; a forced re-prepare
      // here would open a second WebSocket on every enable.
      final prepared = await _prepareTransport();
      if (!_started || _shuttingDown) return;
      if (!prepared.ok) {
        final failed = !prepared.configError;
        if (failed) {
          _setFailedHealth(prepared.reason);
          _emitServiceError('start_failed');
        } else {
          _setHealth(AsrServiceHealth.unavailable);
          _setDetail(prepared.reason);
        }
        _failPendingTakes('start_failed');
        return;
      }
      _setHealth(AsrServiceHealth.ready);
      _setDetail(
        _withTransportNote(
          AppL10n.current.asrHealthReady(_transportLabel()),
        ),
      );
      _flushPendingTakes();
    } catch (error) {
      if (!_started || _shuttingDown) return;
      final safe = redactAsrSecretText('$error', secret: _apiKey);
      _log('[ASR] start failed: $safe');
      _setFailedHealth(AppL10n.current.asrErrorConnectFailed(safe));
      _emitServiceError('start_failed');
      _failPendingTakes('start_failed');
    }
  }

  Future<void> _stop(Duration grace) async {
    _shuttingDown = true;
    _started = false;
    _pending.clear();
    final sessions = _sessions.values.toList(growable: false);
    _sessions.clear();
    _fileIds.clear();
    try {
      await Future.wait(sessions.map((session) => session.abort()))
          .timeout(grace);
    } catch (_) {
      // Shutdown must not wait forever on a dead socket.
    }
    _transportPrepared = false;
    _transport = _Transport.none;
    final l = AppL10n.current;
    final active = profilesEnabled && _profilesLoaded
        ? _runtimeActiveProfile
        : null;
    final wasLocalActive =
        _localRuntimeProfile != null ||
        (active != null && AsrLocalEngineProfile.matches(active));
    _localRuntimeProfile = null;
    if (wasLocalActive) {
      try {
        await _localEngineService.stop().timeout(grace);
      } catch (_) {
        // Stopping the helper must never block service shutdown.
      }
    }
    final activeAdapter = active == null
        ? null
        : AsrProviderRegistry.byId(active.provider);
    if (active != null && AsrLocalEngineProfile.matches(active)) {
      _endpoint = null;
      _setHealth(AsrServiceHealth.stopped);
      _setDetail(l.asrHealthAvailable(l.asrConfigModeBatch));
    } else if (active != null &&
        activeAdapter?.plan(active) == AsrPreparationPlan.none) {
      _setHealth(AsrServiceHealth.stopped);
      _setDetail(l.asrHealthNotEnabled);
    } else if (_endpoint == null) {
      _setHealth(AsrServiceHealth.unavailable);
      _setDetail(
        _settings.baseUrl.trim().isEmpty
            ? l.asrHealthNotConfigured
            : l.asrHealthInvalidUrl,
      );
    } else {
      _setHealth(AsrServiceHealth.stopped);
      _setDetail(l.asrHealthStopped);
    }
    _shuttingDown = false;
  }

  Future<void> _restartForNewSettings() async {
    final sessions = _sessions.values.toList(growable: false);
    _sessions.clear();
    _fileIds.clear();
    _pending.clear();
    try {
      await Future.wait(sessions.map((session) => session.abort()))
          .timeout(const Duration(seconds: 2));
    } catch (_) {}
    _transportPrepared = false;
    _transport = _Transport.none;
    _localRuntimeProfile = null;
    final active = profilesEnabled && _profilesLoaded
        ? _runtimeActiveProfile
        : null;
    final activeAdapter = active == null
        ? null
        : AsrProviderRegistry.byId(active.provider);
    final localEngineActive =
        active != null && AsrLocalEngineProfile.matches(active);
    final planNone =
        active != null && activeAdapter?.plan(active) == AsrPreparationPlan.none;
    if (!_settings.enabled ||
        (_endpoint == null && !planNone && !localEngineActive)) {
      _started = false;
      _applyConfiguredHealth();
      return;
    }
    if (localEngineActive) {
      // On-demand local engine: re-arm instead of preparing/spawning here.
      _localRuntimeProfile = null;
      _endpoint = null;
      _transport = _Transport.batch;
      _transportPrepared = true;
      _transportNote = null;
      _started = true;
      _setHealth(AsrServiceHealth.stopped);
      _setDetail(
        AppL10n.current.asrHealthAvailable(AppL10n.current.asrConfigModeBatch),
      );
      return;
    }
    _started = true;
    _setHealth(AsrServiceHealth.starting);
    _setDetail(AppL10n.current.asrHealthReconnecting);
    unawaited(_startInternal());
  }

  void _flushPendingTakes() {
    if (!_started || _health.value != AsrServiceHealth.ready) return;
    if (_pending.isEmpty) return;
    final queued = _pending.toList(growable: false);
    _pending.clear();
    for (final item in queued) {
      _beginTake(item.token);
    }
  }

  void _beginTake(int takeToken) {
    if (!_started || _shuttingDown) return;
    // Also checked here because queued takes are flushed from session/probe
    // callbacks that can race a settings save failure.
    if (_secretSavePending) return;
    if (profilesEnabled && _profilesLoaded && _profileBlocked) return;
    if (_sessions.containsKey(takeToken)) return;
    final activeProfile = profilesEnabled && _profilesLoaded && !_profileBlocked
        ? _runtimeActiveProfile
        : null;
    // Plain inference profiles (provider inference without the built-in local
    // engine option) also use the profile adapter session, so their live
    // batch chunks share the structured reply parse.
    if (activeProfile != null &&
        (_usesProfileAdapterProvider(activeProfile.provider) ||
            activeProfile.provider == AsrProviderIds.inference ||
            AsrLocalEngineProfile.matches(activeProfile))) {
      final adapter = AsrProviderRegistry.byId(activeProfile.provider);
      if (adapter != null) {
        final localEngine = AsrLocalEngineProfile.matches(activeProfile);
        final preludeBytes =
            localEngine &&
                _maxStreamBufferBytes < AsrService.localEnginePreludeBufferBytes
            ? AsrService.localEnginePreludeBufferBytes
            : _maxStreamBufferBytes;
        final profileSession = _ProfileTakeSession(
          service: this,
          token: takeToken,
          fileId: _fileIds[takeToken],
          profile: activeProfile,
          adapter: adapter,
          pcmPort: _pcmPort,
          tailDrain: _tailDrain,
          finalTimeout: _finalTimeout,
          connectTimeout: _connectTimeout,
          maxStreamBufferBytes: preludeBytes,
          log: (message) => _log(redactAsrSecretText(message)),
        );
        _sessions[takeToken] = profileSession;
        unawaited(profileSession.start());
        return;
      }
    }
    final endpoint = _endpoint;
    if (endpoint == null || _transport == _Transport.none) return;
    final session = _TakeSession(
      service: this,
      token: takeToken,
      fileId: _fileIds[takeToken],
      mode: _transport,
      endpoint: endpoint,
      apiKey: _apiKey,
      settings: _settings,
      pcmPort: _pcmPort,
      tailDrain: _tailDrain,
      finalTimeout: _finalTimeout,
      maxBatchPendingChunks: _maxBatchPendingChunks,
      connectTimeout: _connectTimeout,
      retryPolicy: _retryPolicy,
      maxStreamBufferBytes: _maxStreamBufferBytes,
      log: (message) => _log(redactAsrSecretText(message, secret: _apiKey)),
    );
    _sessions[takeToken] = session;
    unawaited(session.start());
  }

  void _onSessionDone(int takeToken) {
    _sessions.remove(takeToken);
    _fileIds.remove(takeToken);
  }

  /// Auto mode may fall back to batch on a non-auth WebSocket failure; stream
  /// mode must fail closed. Returns null when the caller should switch to
  /// batch.
  _Preparation? _streamProbeFallback(
    AsrTransportException? error,
    String message,
  ) {
    if (_settings.mode == AsrMode.auto) {
      _autoDowngradeToBatch = true;
      final wsKind = error?.wsFailureKind;
      final kind = switch (wsKind) {
        AsrWebSocketFailureKind.httpStatus
            when error?.statusCode != null =>
          _TransportNoteKind.streamDowngradedHttp,
        AsrWebSocketFailureKind.timeout =>
          _TransportNoteKind.streamDowngradedTimeout,
        AsrWebSocketFailureKind.cannotConnect =>
          _TransportNoteKind.streamDowngradedCannotConnect,
        AsrWebSocketFailureKind.handshakeFailed =>
          _TransportNoteKind.streamDowngradedHandshakeFailed,
        AsrWebSocketFailureKind.invalidKeyFormat =>
          _TransportNoteKind.streamDowngradedInvalidKey,
        _ => _TransportNoteKind.streamDowngradedRaw,
      };
      _transportNote = (
        kind: kind,
        statusCode: error?.statusCode ?? 0,
        detail: error?.wsFailureDetail ?? message,
      );
      return null;
    }
    return _Preparation.fail(
      AppL10n.current.asrHealthWsHandshakeFallback(message),
    );
  }

  _Transport _selectTransport({required bool healthy}) {
    // The native protocol is batch-only: no WebSocket handshake or downgrade
    // logic applies, whichever mode the form carries.
    if (_settings.protocol == AsrApiProtocol.inference) return _Transport.batch;
    if (_settings.mode == AsrMode.batch) return _Transport.batch;
    if (_settings.mode == AsrMode.stream) return _Transport.stream;
    if (_autoDowngradeToBatch) return _Transport.batch;
    return healthy ? _Transport.stream : _Transport.batch;
  }

  void _applyConfiguredHealth() {
    if (_started) return;
    if (profilesEnabled && _profilesLoaded) {
      final l = AppL10n.current;
      if (_profileUnsupportedSchema) {
        _setHealth(AsrServiceHealth.unavailable);
        _setDetail(l.settingsAsrProfileUnsupportedSchema);
        return;
      }
      if (_profileCorrupt) {
        _setHealth(AsrServiceHealth.unavailable);
        _setDetail(l.settingsAsrProfileCorrupt);
        return;
      }
      if (_profileBlocked) {
        _setHealth(AsrServiceHealth.unavailable);
        _setDetail(l.settingsAsrProfileBlocked);
        return;
      }
      final profile = _runtimeActiveProfile;
      if (profile == null) {
        if (_settings.hasBaseUrl && _endpoint != null) {
          // Legacy save compatibility: a legacy `saveAsrSettings` may commit
          // `_settings` just before its compat profile is written. Fall
          // through to the endpoint check instead of forcing unavailable.
        } else {
          _setHealth(AsrServiceHealth.unavailable);
          _setDetail(
            _profilesDocument.profiles.isEmpty
                ? l.asrHealthNotConfigured
                : l.settingsAsrErrorNotConfigured,
          );
          return;
        }
      }
      if (profile != null && AsrLocalEngineProfile.matches(profile)) {
        // The local engine profile has no persisted base URL. Without a live
        // runtime endpoint it is configured but idle (it starts on demand);
        // never fall through to baseUrl-based health or the plain :8080
        // inference default.
        final runtimeEndpoint = _runtimeLocalEngineEndpointFor(profile);
        _endpoint = runtimeEndpoint;
        _setHealth(AsrServiceHealth.stopped);
        _setDetail(l.asrHealthAvailable(l.asrConfigModeBatch));
        return;
      }
      if (profile != null &&
          _endpoint == null &&
          profile.provider != AsrProviderIds.openAi &&
          profile.provider != AsrProviderIds.inference) {
        final adapter = AsrProviderRegistry.byId(profile.provider);
        if (adapter?.plan(profile) == AsrPreparationPlan.none) {
          _transport = _profileTransportFor(profile, adapter!);
          // Not prepared until probe/start validates the credential bundle.
          _transportPrepared = false;
          _setHealth(AsrServiceHealth.stopped);
          _setDetail(l.asrHealthNotEnabled);
          return;
        }
      }
    }
    if (_endpoint == null) {
      final l = AppL10n.current;
      _setHealth(AsrServiceHealth.unavailable);
      _setDetail(
        _settings.baseUrl.trim().isEmpty
            ? l.asrHealthNotConfigured
            : l.asrHealthInvalidUrl,
      );
    } else {
      _setHealth(AsrServiceHealth.stopped);
      _setDetail(AppL10n.current.asrHealthNotEnabled);
    }
  }

  String _transportLabel() {
    final l = AppL10n.current;
    return switch (_transport) {
      _Transport.stream => l.asrConfigModeStream,
      _Transport.batch => l.asrConfigModeBatch,
      _Transport.none => l.menuStateDisconnected,
    };
  }

  /// Appends the preparation caveat (WS skipped/downgraded, batch upload not
  /// verified) so the settings page never overstates what was checked.
  String _withTransportNote(String base) {
    final note = _transportNote;
    if (note == null) return base;
    final l = AppL10n.current;
    final text = switch (note.kind) {
      _TransportNoteKind.batch => l.asrHealthBatchNote,
      _TransportNoteKind.streamProbeSkipped => l.asrHealthStreamProbeSkipped,
      _TransportNoteKind.streamDowngradedHttp => l.asrHealthStreamDowngraded(
        l.asrErrorWsHandshakeHttp(note.statusCode),
      ),
      _TransportNoteKind.streamDowngradedTimeout => l.asrHealthStreamDowngraded(
        l.asrErrorWsHandshakeTimeout,
      ),
      _TransportNoteKind.streamDowngradedCannotConnect =>
        l.asrHealthStreamDowngraded(
          l.asrErrorWsCannotConnect(note.detail),
        ),
      _TransportNoteKind.streamDowngradedHandshakeFailed =>
        l.asrHealthStreamDowngraded(
          l.asrErrorWsHandshakeFailed(note.detail),
        ),
      _TransportNoteKind.streamDowngradedInvalidKey =>
        l.asrHealthStreamDowngraded(l.asrSecretInvalidKeyFormat),
      _TransportNoteKind.streamDowngradedRaw => l.asrHealthStreamDowngraded(
        note.detail,
      ),
    };
    if (text.isEmpty) return base;
    return l.asrHealthReasonsJoin(base, text);
  }

  /// The first successful batch upload proves the POST leg; drop the
  /// "upload not verified" caveat from subsequent status lines.
  void _onBatchUploadVerified() {
    _transportNote = null;
  }
}
